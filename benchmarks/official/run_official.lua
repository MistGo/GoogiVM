-- Run the official PUC-Rio Lua 5.1 test suite through GoogiVM.
--
-- Usage:
--   luajit benchmarks/official/run_official.lua <suite-dir>
--   LUA_TEST_DIR=... luajit benchmarks/official/run_official.lua
--
-- Each test file is compiled with custom_loadstring and executed with a rich
-- host environment. loadstring/load/loadfile/dofile are shimmed so dynamically
-- loaded source also runs through the VM; binary chunks (string.dump) fall back
-- to the host loader and are reported separately.
--
-- This is test infrastructure: it may use load/loadstring, io, os, debug.

local function dirname(p)
  return (p:match("^(.*)[/\\][^/\\]*$")) or "."
end

local HERE = dirname(arg and arg[0] or ".")
local VM_PATH = HERE .. "/../../custom_loadstring_full.lua"
local custom_loadstring, vm = dofile(VM_PATH)
assert(type(custom_loadstring) == "function" and type(vm) == "table")

local SUITE = os.getenv("LUA_TEST_DIR") or (arg and arg[1])
if not SUITE then
  io.stderr:write("usage: luajit run_official.lua <suite-dir>\n")
  os.exit(1)
end

local HOST_LOADSTRING = loadstring or load
local HOST_LOADFILE = loadfile

local function read_file(path)
  local fh = io.open(path, "rb")
  if not fh then return nil, "cannot open " .. path end
  local src = fh:read("*a")
  fh:close()
  return src
end

local MAX_INSTRUCTIONS = tonumber(os.getenv("MAX_INSTRUCTIONS")) or 50000000

local function make_env()
  local env = {}
  local names = {
    "assert", "error", "ipairs", "pairs", "next", "select", "tostring",
    "tonumber", "type", "pcall", "xpcall", "unpack", "rawget", "rawset",
    "rawequal", "setmetatable", "getmetatable", "collectgarbage", "newproxy",
    "getfenv", "setfenv", "gcinfo", "print",
  }
  for _, n in ipairs(names) do env[n] = _G[n] end
  env.math = math
  -- string.dump of a guest closure cannot produce PUC bytecode; use an
  -- in-process token that env.loadstring understands.
  local string_shim = setmetatable({}, { __index = string })
  string_shim.dump = function(f)
    if vm.guest_info(f) then
      return vm.dump(f)
    end
    return string.dump(f)
  end
  env.string = string_shim
  env.table = table
  if not string.gfind then string.gfind = string.gmatch end
  if not math.mod then math.mod = math.fmod end
  env.os = os
  env.io = io
  -- Guest-aware debug.getinfo: guest functions and stack levels report their
  -- interpreted prototype; host functions still use the host library.
  local debug_shim = setmetatable({}, { __index = debug })
  debug_shim.getinfo = function(f, what)
    if type(f) == "number" or type(f) == "function" then
      local info = vm.guest_info(f)
      if info then
        return info
      end
    end
    return debug.getinfo(f, what)
  end
  debug_shim.getupvalue = function(f, i)
    if vm.guest_info(f) then
      return vm.getupvalue(f, i)
    end
    return debug.getupvalue(f, i)
  end
  debug_shim.setupvalue = function(f, i, v)
    if vm.guest_info(f) then
      return vm.setupvalue(f, i, v)
    end
    return debug.setupvalue(f, i, v)
  end
  debug_shim.traceback = function(msg, level)
    local tb = vm.traceback(msg, level)
    if tb ~= nil then
      return tb
    end
    return debug.traceback(msg, level)
  end
  env.debug = debug_shim
  env.coroutine = coroutine
  env.package = package
  env._G = env
  env.arg = arg
  env.gcinfo = function() return collectgarbage("count") end

  local function host_chunk(f)
    if f and setfenv then setfenv(f, env) end
    return f
  end

  -- Chunks loaded from guest code inherit the thread's global environment,
  -- which guest `setfenv(0, t)` can replace.
  local function base_env()
    return vm.current_env() or env
  end

  local function load_reader(reader, name)
    local parts = {}
    local acc = ""
    while true do
      local ok, piece = pcall(reader)
      if not ok then
        return nil, tostring(piece)
      end
      if piece == nil or piece == "" then break end
      if type(piece) ~= "string" then
        return nil, "reader function must return a string"
      end
      parts[#parts + 1] = piece
      acc = table.concat(parts)
      -- PUC's parser reports a syntax error without draining the rest of the
      -- reader when the very first token cannot start a chunk. Mirror that
      -- (and the extra read) so reader-call counts match.
      local first = acc:match("^%s*(.)")
      if first and first:find("^[%*%%%^&|~@%$%?]") then
        pcall(reader)
        local _, err = custom_loadstring(acc, base_env(), {
          sourceName = name, maxInstructions = MAX_INSTRUCTIONS,
        })
        return nil, err
      end
    end
    local s = table.concat(parts)
    if s:sub(1, 4) == "\27GVM" then
      local f = vm.undump(s, base_env())
      if not f then return nil, "bad binary format" end
      return f
    end
    if s:sub(1, 1) == "\27" then
      return host_chunk(HOST_LOADSTRING(s, name))
    end
    return custom_loadstring(s, base_env(), {
      sourceName = name, maxInstructions = MAX_INSTRUCTIONS,
    })
  end

  env.loadstring = function(s, name)
    if type(s) == "function" then
      return load_reader(s, name)
    end
    if type(s) ~= "string" then
      return nil, "bad argument #1 to 'loadstring' (string expected)"
    end
    if s:sub(1, 4) == "\27GVM" then
      local f = vm.undump(s, base_env())
      if not f then return nil, "bad binary format" end
      return f
    end
    if s:sub(1, 1) == "\27" then
      return host_chunk(HOST_LOADSTRING(s, name))
    end
    return custom_loadstring(s, base_env(), {
      sourceName = name,
      maxInstructions = MAX_INSTRUCTIONS,
    })
  end
  env.load = function(s, name)
    if type(s) == "function" then
      return load_reader(s, name or "=(load)")
    end
    return env.loadstring(s, name)
  end

  env.loadfile = function(name)
    local src, err = read_file(name)
    if not src then return nil, err end
    if src:sub(1, 1) == "\27" then
      return host_chunk(HOST_LOADFILE(name))
    end
    return custom_loadstring(src, base_env(), {
      sourceName = "@" .. name,
      maxInstructions = MAX_INSTRUCTIONS,
    })
  end

  env.dofile = function(name)
    local chunk, err = env.loadfile(name)
    if not chunk then error(err, 0) end
    return chunk()
  end

  -- Load Lua source modules through the VM; fall back to the host loader for
  -- standard libraries and C modules.
  local host_require = require
  env.require = function(name)
    -- Standard libraries resolve to the guest-visible tables (notably the
    -- guest-aware debug shim).
    local std = name:match("^[%w_]+$") and env[name]
    if std ~= nil and (name == "debug" or name == "string" or name == "math" or
                       name == "table" or name == "io" or name == "os" or
                       name == "coroutine" or name == "package") then
      return std
    end
    local loaded = package.loaded[name]
    if loaded ~= nil then return loaded end
    local rel = name:gsub("%.", "/")
    local found, src
    for pat in package.path:gmatch("[^;]+") do
      local path = pat:gsub("%?", rel)
      src = read_file(path)
      if src then found = path; break end
    end
    if not src then
      return host_require(name)
    end
    local chunk, err = custom_loadstring(src, base_env(), {
      sourceName = "@" .. found, maxInstructions = MAX_INSTRUCTIONS,
      maxReturns = math.huge, maxArgs = math.huge,
    })
    if not chunk then error(err, 0) end
    local res = chunk(name)
    if res == nil then res = true end
    package.loaded[name] = res
    return res
  end

  return env
end

-- The suite's own all.lua is an orchestrator (dump/undump, coroutine.wrap of a
-- loader, debug hooks); run the individual modules instead.
--
-- Host-only modules are excluded on purpose: main.lua (standalone interpreter,
-- os.execute, argv), db.lua (debug hooks/getlocal/traceback), attrib.lua
-- (package/require/C modules), api.lua (C API), files.lua (io/os file system).
-- GoogiVM targets restricted hosts where those facilities are absent.
local FILES = {
  "gc.lua", "calls.lua", "strings.lua",
  "literals.lua", "locals.lua", "constructs.lua", "code.lua",
  "nextvar.lua", "pm.lua", "events.lua", "vararg.lua",
  "closure.lua", "errors.lua", "math.lua", "sort.lua", "verybig.lua",
}

local only = os.getenv("ONLY_FILE")

local results = {}
local total_pass, total_fail = 0, 0
for _, file in ipairs(FILES) do
  if not only or only == file then
    local path = SUITE .. "/" .. file
    local src, rerr = read_file(path)
    if not src then
      results[#results + 1] = { file = file, status = "MISSING", msg = rerr }
      total_fail = total_fail + 1
    else
      local env = make_env()
      local chunk, cerr = custom_loadstring(src, env, {
        sourceName = "@" .. file,
        maxInstructions = MAX_INSTRUCTIONS, maxReturns = math.huge, maxArgs = math.huge,
      })
      if not chunk then
        results[#results + 1] = { file = file, status = "COMPILE", msg = tostring(cerr) }
        total_fail = total_fail + 1
      else
        local ok, err = pcall(chunk)
        if ok then
          results[#results + 1] = { file = file, status = "PASS" }
          total_pass = total_pass + 1
        else
          results[#results + 1] = { file = file, status = "FAIL", msg = tostring(err) }
          total_fail = total_fail + 1
        end
      end
    end
  end
end

for _, r in ipairs(results) do
  if r.status == "PASS" then
    print(string.format("[PASS] %-16s", r.file))
  else
    local msg = (r.msg or ""):gsub("\r", "")
    print(string.format("[%s] %-16s %s", r.status, r.file, (msg:gsub("\n.*", ""))))
  end
end
print(string.rep("-", 72))
print(string.format("TOTAL: %d passed, %d failed, %d files", total_pass, total_fail, #FILES))
