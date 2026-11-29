-- Benchmark pipeline: native Lua vs GoogiVM.
--
-- For each workload it reports:
--   * source -> bytecode compile/load time (separate from execution)
--   * execution time (os.clock, median of SAMPLES after WARMUP)
--   * memory growth (collectgarbage("count") after a forced collection)
--   * guest instructions per second (MIPS) when GVM_PROF is available
--
-- Workloads: the Computer Language Benchmarks Game set (from benchreal.lua,
-- plus reverse-complement and regex-redux) and four isolated microbenchmarks.
--
-- Run:
--   lua51 benchmarks/pipeline/runner.lua            (PUC Lua 5.1.5)
--   luajit -joff benchmarks/pipeline/runner.lua     (game profile)
--   luajit benchmarks/pipeline/runner.lua
--
-- Environment: SCALE (default 1), SAMPLES (3), WARMUP (1), GVM_VM (VM path).

local function dirname(p)
  return (p:match("^(.*)[/\\][^/\\]*$")) or "."
end

local HERE = dirname(arg and arg[0] or ".")
local ROOT = HERE .. "/../.."
local VM_PATH = os.getenv("GVM_VM") or (ROOT .. "/custom_loadstring_full.lua")
local custom_loadstring = assert(dofile(VM_PATH))

local SCALE = tonumber(os.getenv("SCALE")) or 1
local SAMPLES = tonumber(os.getenv("SAMPLES")) or 3
local WARMUP = tonumber(os.getenv("WARMUP")) or 1
local LABEL = (arg and arg[1]) or (jit and (jit.status() and "luajit-jit-on" or "luajit-jit-off") or "puc-lua-5.1")
local HAS_JIT = type(jit) == "table"
local HOST = HAS_JIT and jit.version or _VERSION

local function read_file(path)
  local fh = io.open(path, "rb")
  if not fh then return nil end
  local s = fh:read("*a")
  fh:close()
  return s
end

local function make_env()
  return {
    assert = assert, error = error, ipairs = ipairs, pairs = pairs,
    next = next, select = select, tostring = tostring, tonumber = tonumber,
    type = type, pcall = pcall, xpcall = xpcall,
    unpack = unpack or table.unpack,
    rawget = rawget, rawset = rawset, rawequal = rawequal,
    setmetatable = setmetatable, getmetatable = getmetatable,
    math = math, string = string, table = table,
    print = function() end,
    os = { clock = os.clock },
  }
end

local function compile_native(src, name, env)
  local f, err
  if HAS_JIT or _VERSION == "Lua 5.1" then
    f, err = loadstring(src, name)
    if f then setfenv(f, env) end
  else
    f, err = load(src, name, "t", env)
  end
  return f, err
end

local function compile_guest(src, name, env)
  return custom_loadstring(src, env, {
    sourceName = name,
    maxInstructions = math.huge,
    maxReturns = math.huge,
    maxArgs = math.huge,
  })
end

local function median(t)
  local c = {}
  for i = 1, #t do c[i] = t[i] end
  table.sort(c)
  return c[math.floor((#c + 1) / 2)]
end

local function measure(fn)
  local r
  for _ = 1, WARMUP do r = fn() end
  local times = {}
  for i = 1, SAMPLES do
    local t0 = os.clock()
    r = fn()
    times[i] = os.clock() - t0
  end
  return median(times), r
end

local function memory_delta(fn)
  collectgarbage("collect"); collectgarbage("collect")
  local before = collectgarbage("count")
  local r = fn()
  local after = collectgarbage("count")
  return (after - before) / 1024, r
end

local function compile_time(compile, src, name, env)
  local t0 = os.clock()
  local chunk, err = compile(src, name, env)
  return os.clock() - t0, chunk, err
end

--------------------------------------------------------------------------------
-- Workload sources
--------------------------------------------------------------------------------

-- benchreal.lua is a guest chunk; cut its driver and return the CASES table.
local benchreal_src = assert(read_file(ROOT .. "/benchmarks/benchreal.lua"))
do
  local cut = benchreal_src:find("if type(print)", 1, true)
  assert(cut, "benchreal.lua driver marker not found")
  benchreal_src = benchreal_src:sub(1, cut - 1) .. "return CASES\n"
end

local BENCHREAL_CASES = {
  "nbody", "spectral-norm", "mandelbrot", "binary-trees",
  "fannkuch-redux", "pidigits", "fasta", "k-nucleotide",
}

local EXTRA = {
  {
    id = "reverse-complement",
    scale = 8,
    source = [[
      return function(n)
        local bases = { "A", "C", "G", "T" }
        local comp = { A = "T", C = "G", G = "C", T = "A" }
        local len = 4000
        local seq = {}
        local x = 42
        for i = 1, len do
          x = (x * 1103515245 + 12345) % 2147483648
          seq[i] = bases[(x % 4) + 1]
        end
        local s = table.concat(seq)
        local out
        for k = 1, n do
          local r = {}
          for i = #s, 1, -1 do
            r[#r + 1] = comp[s:sub(i, i)]
          end
          out = table.concat(r)
          s = out
        end
        return #s + s:byte(1)
      end
    ]],
  },
  {
    id = "regex-redux",
    scale = 10,
    source = [[
      return function(n)
        local s = string.rep(">one\nACGTACGTACGT\n>two\nTTTTGGGGCCCC\n", 500)
        local count = 0
        for i = 1, n do
          for m in s:gmatch("[ACGT]+") do count = count + #m end
        end
        return count
      end
    ]],
  },
}

local MICRO = {
  {
    id = "micro-sieve-100k",
    source = [[
      return function(n)
        local is = {}
        for i = 2, n do is[i] = true end
        for i = 2, math.floor(math.sqrt(n)) do
          if is[i] then
            for j = i * i, n, i do is[j] = false end
          end
        end
        local c = 0
        for i = 2, n do if is[i] then c = c + 1 end end
        return c
      end
    ]],
    scale = 100000,
  },
  {
    id = "micro-fib-30",
    source = [[
      local function fib(n)
        if n < 2 then return n end
        return fib(n - 1) + fib(n - 2)
      end
      return function(n) return fib(n) end
    ]],
    scale = 30,
  },
  {
    id = "micro-closures-1m",
    source = [[
      return function(n)
        local acc = 0
        local function make()
          return function()
            acc = acc + 1
            return acc
          end
        end
        local f = make()
        for i = 1, n do f() end
        return acc
      end
    ]],
    scale = 1000000,
  },
  {
    id = "micro-float-5m",
    source = [[
      return function(n)
        local x = 1.0
        for i = 1, n do
          x = x * 1.0000001 + 0.5
          if x > 1e9 then x = x - 1e9 end
        end
        return x
      end
    ]],
    scale = 5000000,
  },
}

--------------------------------------------------------------------------------
-- Execute
--------------------------------------------------------------------------------

local rows = {}
local problems = {}

local function run_case(id, src, n)
  local native_time, native_chunk, nerr = compile_time(compile_native, src, id, make_env())
  local guest_time, guest_chunk, gerr = compile_time(compile_guest, src, id, make_env())
  if not native_chunk or not guest_chunk then
    problems[#problems + 1] = id .. ": " .. tostring(nerr or gerr)
    return
  end
  local nenv = make_env()
  local genv = make_env()
  -- Recompile with the final envs (the timed compile used throwaway envs).
  native_chunk = compile_native(src, id, nenv)
  guest_chunk = compile_guest(src, id, genv)

  local native_work = assert(native_chunk)()
  local guest_work = assert(guest_chunk)()
  local function native_fn() return native_work(n) end
  local function guest_fn() return guest_work(n) end

  local nmem, nres = memory_delta(native_fn)
  local gmem, gres = memory_delta(guest_fn)
  local nms, nres2 = measure(native_fn)
  local gms, gres2 = measure(guest_fn)
  local ok = tostring(nres2) == tostring(gres2)
  if not ok then
    problems[#problems + 1] = id .. ": result " .. tostring(gres2) ..
      " vs native " .. tostring(nres2)
  end
  rows[#rows + 1] = {
    id = id, n = n,
    native_ms = nms * 1000, guest_ms = gms * 1000,
    native_compile_ms = native_time * 1000, guest_compile_ms = guest_time * 1000,
    native_mem_kb = nmem, guest_mem_kb = gmem,
    ratio = (nms > 0) and (gms / nms) or 0, ok = ok,
  }
end

-- Benchmarks Game cases: compile benchreal once per engine, call the chunk with
-- SCALE to get the CASES table.
do
  local nenv, genv = make_env(), make_env()
  local nctime, nchunk = compile_time(compile_native, benchreal_src, "benchreal", nenv)
  local gctime, gchunk = compile_time(compile_guest, benchreal_src, "benchreal", genv)
  assert(nchunk); assert(gchunk)
  local ncases = assert(nchunk(SCALE))
  local gcases = assert(gchunk(SCALE))
  local nmap, gmap = {}, {}
  for i = 1, #ncases do nmap[ncases[i][1]] = ncases[i][2] end
  for i = 1, #gcases do gmap[gcases[i][1]] = gcases[i][2] end
  for _, id in ipairs(BENCHREAL_CASES) do
    local nf, gf = nmap[id], gmap[id]
    if not nf or not gf then
      problems[#problems + 1] = id .. ": missing from benchreal CASES"
    else
      local nmem, nres = memory_delta(nf)
      local gmem, gres = memory_delta(gf)
      local nms, nres2 = measure(nf)
      local gms, gres2 = measure(gf)
      local ok = tostring(nres2) == tostring(gres2)
      if not ok then
        problems[#problems + 1] = id .. ": result " .. tostring(gres2) ..
          " vs native " .. tostring(nres2)
      end
      rows[#rows + 1] = {
        id = id, n = "scaled",
        native_ms = nms * 1000, guest_ms = gms * 1000,
        native_compile_ms = nctime * 1000, guest_compile_ms = gctime * 1000,
        native_mem_kb = nmem, guest_mem_kb = gmem,
        ratio = (nms > 0) and (gms / nms) or 0, ok = ok,
      }
    end
  end
end

for _, w in ipairs(EXTRA) do run_case(w.id, w.source, w.scale) end
for _, w in ipairs(MICRO) do run_case(w.id, w.source, w.scale) end

--------------------------------------------------------------------------------
-- Report
--------------------------------------------------------------------------------

local function fmt(x, d) return string.format("%." .. (d or 3) .. "f", x) end

print("# Benchmark pipeline — " .. LABEL)
print("")
print("- Host: **" .. HOST .. "**")
print("- JIT: **" .. (HAS_JIT and (jit.status() and "on" or "off") or "n/a") .. "**")
print("- SCALE: " .. SCALE .. ", samples: " .. SAMPLES .. ", warm-up: " .. WARMUP)
print("- Times: ms. KB: allocated during the run (measured before a final collection).")
print("- The Benchmarks Game cases share one compile of benchreal.lua.")
print("")
print("| Workload | Native compile | GoogiVM compile | Native exec | GoogiVM exec | Ratio | Native KB | GoogiVM KB |")
print("|---|---:|---:|---:|---:|---:|---:|---:|")
local tot_n, tot_g = 0, 0
for _, r in ipairs(rows) do
  tot_n = tot_n + r.native_ms
  tot_g = tot_g + r.guest_ms
  print(string.format("| %s | %.3f | %.3f | %.3f | %.3f | %.2fx | %.1f | %.1f |",
    r.id, r.native_compile_ms, r.guest_compile_ms, r.native_ms, r.guest_ms,
    r.ratio, r.native_mem_kb, r.guest_mem_kb))
end
print("")
print(string.format("Total: native %.3f ms, GoogiVM %.3f ms, **%.2fx**", tot_n, tot_g, tot_g / tot_n))
print("")
if #problems > 0 then
  print("Problems:")
  for _, p in ipairs(problems) do print("- " .. p) end
end
