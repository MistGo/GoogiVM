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
local custom_loadstring = assert(dofile(VM_PATH))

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
  env.string = string
  env.table = table
  if not string.gfind then string.gfind = string.gmatch end
  if not math.mod then math.mod = math.fmod end
  env.os = os
  env.io = io
  env.debug = debug
  env.coroutine = coroutine
  env.package = package
  env._G = env
  env.arg = arg
  env.gcinfo = function() return collectgarbage("count") end

  local function host_chunk(f)
    if f and setfenv then setfenv(f, env) end
    return f
  end

  env.loadstring = function(s, name)
    if type(s) == "function" then
      local parts = {}
      while true do
        local piece = s()
        if piece == nil or piece == "" then break end
        if type(piece) ~= "string" then
          return nil, "reader function must return a string"
        end
        parts[#parts + 1] = piece
      end
      s = table.concat(parts)
    end
    if type(s) ~= "string" then
      return nil, "bad argument #1 to 'loadstring' (string expected)"
    end
    if s:sub(1, 1) == "\27" then
      return host_chunk(HOST_LOADSTRING(s, name))
    end
    return custom_loadstring(s, env, {
      sourceName = name or "=(loadstring)",
      maxInstructions = MAX_INSTRUCTIONS,
    })
  end
  env.load = env.loadstring

  env.loadfile = function(name)
    local src, err = read_file(name)
    if not src then return nil, err end
    if src:sub(1, 1) == "\27" then
      return host_chunk(HOST_LOADFILE(name))
    end
    return custom_loadstring(src, env, {
      sourceName = name,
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
    local chunk, err = custom_loadstring(src, env, {
      sourceName = found, maxInstructions = MAX_INSTRUCTIONS,
      maxReturns = math.huge, maxArgs = math.huge,
    })
    if not chunk then error(err, 0) end
    local res = chunk()
    if res == nil then res = true end
    package.loaded[name] = res
    return res
  end

  return env
end

-- The suite's own all.lua is an orchestrator (dump/undump, coroutine.wrap of a
-- loader, debug hooks); run the individual modules instead.
local FILES = {
  "main.lua", "gc.lua", "db.lua", "calls.lua", "strings.lua",
  "literals.lua", "attrib.lua", "locals.lua", "constructs.lua", "code.lua",
  "nextvar.lua", "pm.lua", "api.lua", "events.lua", "vararg.lua",
  "closure.lua", "errors.lua", "math.lua", "sort.lua", "verybig.lua",
  "files.lua",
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
        sourceName = file,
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
