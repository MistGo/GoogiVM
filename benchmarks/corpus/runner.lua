-- General-purpose corpus benchmark.
--
-- Unlike benchmarks/unified (numeric kernels) this suite measures the parts
-- of the language real programs use: strings, metatable objects, closures,
-- iterators, protected calls, table.sort and allocation. It is the primary
-- target for general VM work; the numeric suites stay as regression checks.
--
-- Environment:
--   GVM_VM=<path>   interpreter under test (default ../../custom_loadstring_full.lua)
--   SAMPLES=N       timed samples per workload (default 5)
--   WARMUP=N        warm-up runs per workload (default 2)
--   QUICK=1         smaller scales, fewer samples
--   ONLY=a,b        run only the listed workload ids
--
-- The runner is test infrastructure: it may use load/loadstring, os.clock,
-- io and os.getenv. The interpreter under test never does.

local function dirname(p)
  return (p:match("^(.*)[/\\][^/\\]*$")) or "."
end

local HERE = dirname(arg and arg[0] or ".")
local ROOT = HERE .. "/../.."
local getenv = os.getenv
local function now() return os.clock() end
local HAS_JIT = type(jit) == "table"
local HOST = HAS_JIT and jit.version or _VERSION
local JIT_ON = HAS_JIT and jit.status() and true or false

local QUICK = getenv("QUICK") and true or false
local SAMPLES = tonumber(getenv("SAMPLES")) or (QUICK and 3 or 5)
local WARMUP = tonumber(getenv("WARMUP")) or (QUICK and 1 or 2)
local VM_PATH = getenv("GVM_VM") or (ROOT .. "/custom_loadstring_full.lua")

local custom_loadstring = assert(dofile(VM_PATH))

local function make_env()
  return {
    assert = assert, error = error, ipairs = ipairs, next = next,
    pairs = pairs, pcall = pcall, rawequal = rawequal, rawget = rawget,
    rawset = rawset, select = select, setmetatable = setmetatable,
    getmetatable = getmetatable, tonumber = tonumber, tostring = tostring,
    type = type, unpack = unpack or table.unpack,
    string = string, table = table, math = math,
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

local function compile_googi(src, name, env)
  return custom_loadstring(src, env, { sourceName = name })
end

local function median(t)
  local s = {}
  for i = 1, #t do s[i] = t[i] end
  table.sort(s)
  local m = math.floor((#s + 1) / 2)
  if #s % 2 == 0 then return (s[m] + s[m + 1]) / 2 end
  return s[m]
end

-- Calibrate a repetition count so one batch is clearly measurable on a
-- ~1 ms host clock, then report per-run milliseconds.
local function run_timed(work, n, warmup, samples)
  for _ = 1, warmup do work(n) end

  local function batch(reps)
    local t0 = now()
    local r
    for _ = 1, reps do r = work(n) end
    return now() - t0, r
  end

  local reps = 1
  local dt = batch(reps)
  while dt < 0.005 and reps < 100000 do
    reps = reps * 4
    dt = batch(reps)
  end

  local times = {}
  local result
  for i = 1, samples do
    local d, r = batch(reps)
    times[i] = d / reps
    result = r
  end
  return median(times) * 1000, result
end

local label = (arg and arg[1]) or
  (HAS_JIT and (JIT_ON and "luajit-jit-on" or "luajit-jit-off") or "lua")
local programs = assert(dofile(HERE .. "/programs.lua"))

local only = getenv("ONLY")
if only then
  local wanted = {}
  for id in only:gmatch("[^,]+") do wanted[id:gsub("%s", "")] = true end
  local filtered = {}
  for _, p in ipairs(programs) do
    if wanted[p.id] then filtered[#filtered + 1] = p end
  end
  programs = filtered
end

local rows = {}
local failures = 0

for _, p in ipairs(programs) do
  local n = p.scale
  if QUICK then n = math.max(1, math.floor(n / 10)) end

  local ok_native, native_ms, native_result = pcall(function()
    local env = make_env()
    local chunk = assert(compile_native(p.source, p.id, env))
    local work = chunk()
    return run_timed(work, n, WARMUP, SAMPLES)
  end)

  local ok_googi, googi_ms, googi_result = pcall(function()
    local env = make_env()
    local chunk = assert(compile_googi(p.source, p.id, env))
    local work = chunk()
    return run_timed(work, n, WARMUP, SAMPLES)
  end)

  if not ok_native or not ok_googi then
    failures = failures + 1
    io.write(string.format("[FAIL] %s: native=%s googi=%s\n", p.id,
      ok_native and "ok" or tostring(native_ms),
      ok_googi and "ok" or tostring(googi_ms)))
  else
    local match = tostring(native_result) == tostring(googi_result)
    if not match then failures = failures + 1 end
    rows[#rows + 1] = {
      id = p.id, category = p.category, n = n,
      native_ms = native_ms, googi_ms = googi_ms,
      ratio = googi_ms / native_ms, ok = match,
    }
  end
end

local out = {}
local function emit(line) out[#out + 1] = line end

emit("# Corpus benchmark — " .. label)
emit("")
emit("- Host: **" .. HOST .. "**")
emit("- JIT: **" .. (JIT_ON and "on" or "off") .. "**")
emit("- Samples: " .. SAMPLES .. " (median), warm-up: " .. WARMUP)
emit("- Times: ms per run.")
emit("")
emit("| Workload | Category | Native | GoogiVM | Ratio |")
emit("|---|---:|---:|---:|---:|")

local sum_log, count = 0, 0
local total_native, total_googi = 0, 0
for _, r in ipairs(rows) do
  emit(string.format("| %s%s | %s | %.3f | %.3f | %.2fx |",
    r.id, r.ok and "" or " (result mismatch)", r.category,
    r.native_ms, r.googi_ms, r.ratio))
  if r.native_ms > 0 and r.ratio > 0 then
    sum_log = sum_log + math.log(r.ratio)
    count = count + 1
  end
  total_native = total_native + r.native_ms
  total_googi = total_googi + r.googi_ms
end

emit(string.format("| **total** | | **%.3f** | **%.3f** | **%.2fx** |",
  total_native, total_googi,
  (total_native > 0) and (total_googi / total_native) or 0))
if count > 0 then
  emit(string.format("| **geometric mean** | | | | **%.2fx** |",
    math.exp(sum_log / count)))
end
emit("")

if failures > 0 then
  emit(string.format("**%d workload(s) failed or returned mismatched results.**", failures))
else
  emit("All engines returned matching results for every workload.")
end

io.write(table.concat(out, "\n") .. "\n")
