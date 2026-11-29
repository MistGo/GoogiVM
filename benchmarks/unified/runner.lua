-- Unified benchmark runner for GoogiVM.
--
-- Usage:
--   luajit benchmarks/unified/runner.lua <label>
--   luajit -joff benchmarks/unified/runner.lua <label>
--   lua benchmarks/unified/runner.lua <label>
--
-- Environment:
--   QUICK=1        reduce scales and samples for a smoke run
--   SAMPLES=N      timed samples per workload (default 5)
--   WARMUP=N       warm-up runs per workload (default 2)
--   OUT=<dir>      output directory (default benchmarks/unified/results)
--
-- The runner is test infrastructure: it may use load/loadstring, os.clock,
-- io and os.getenv. The interpreter under test never does.

local function dirname(p)
  return (p:match("^(.*)[/\\][^/\\]*$")) or "."
end

local HERE = dirname(arg and arg[0] or ".")
local ROOT = HERE .. "/../.."
local VM_PATH = os.getenv("GVM_VM") or (ROOT .. "/custom_loadstring_full.lua")

local function getenv(k) return os.getenv(k) end
local function now() return os.clock() end

local IS_WINDOWS = package.config:sub(1, 1) == "\\"

local function ensure_dir(path)
  if IS_WINDOWS then
    os.execute('mkdir "' .. path:gsub("/", "\\") .. '" 2>nul')
  else
    os.execute('mkdir -p "' .. path .. '" 2>/dev/null')
  end
end

local function median(t)
  local c = {}
  for i = 1, #t do c[i] = t[i] end
  table.sort(c)
  local n = #c
  if n == 0 then return 0 end
  if n % 2 == 1 then return c[(n + 1) / 2] end
  return (c[n / 2] + c[n / 2 + 1]) / 2
end

local function fmt(x, digits)
  if x == nil then return "n/a" end
  if x ~= x then return "n/a" end
  return string.format("%." .. (digits or 3) .. "f", x)
end

local function close_enough(a, b, mode)
  if type(a) ~= "number" or type(b) ~= "number" then
    return a == b
  end
  if a == b then return true end
  if mode == "float" then
    local scale = math.max(1, math.abs(a), math.abs(b))
    return math.abs(a - b) <= 1e-9 * scale
  end
  return false
end

--------------------------------------------------------------------------------
-- Environment handed to guest code
--------------------------------------------------------------------------------

local function make_env()
  return {
    assert = assert,
    error = error,
    ipairs = ipairs,
    pairs = pairs,
    next = next,
    select = select,
    tostring = tostring,
    tonumber = tonumber,
    type = type,
    pcall = pcall,
    xpcall = xpcall,
    unpack = unpack or table.unpack,
    rawget = rawget,
    rawset = rawset,
    rawequal = rawequal,
    setmetatable = setmetatable,
    getmetatable = getmetatable,
    math = math,
    string = string,
    table = table,
  }
end

--------------------------------------------------------------------------------
-- Engines
--------------------------------------------------------------------------------

local HAS_JIT = type(jit) == "table"
local HOST = HAS_JIT and jit.version or _VERSION
local JIT_ON = HAS_JIT and jit.status() and true or false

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

local custom_loadstring = assert(dofile(VM_PATH))

local function compile_googi(src, name, env)
  return custom_loadstring(src, env, { sourceName = name })
end

-- Optional FiOne competitor. FiOne consumes luac5.1 bytecode, so it needs both
-- the FiOne source and a Lua 5.1 compiler. Set FIONE_PATH and LUAC51 to enable.
-- FiOne is GPL-3.0 and is referenced externally, never vendored here.
local function make_fione_engine()
  local fione_path = getenv("FIONE_PATH")
  local luac = getenv("LUAC51")
  if not fione_path or not luac then
    return nil, "FiOne not configured (set FIONE_PATH and LUAC51)"
  end
  if type(rawget(_G, "bit")) ~= "table" then
    return nil, "FiOne needs the bit library; run it under LuaJIT"
  end
  local ok, fio = pcall(dofile, fione_path)
  if not ok or type(fio) ~= "table" or type(fio.bc_to_state) ~= "function"
     or type(fio.wrap_state) ~= "function" then
    return nil, "FiOne failed to load from " .. tostring(fione_path)
  end
  local tmp = getenv("TEMP") or getenv("TMPDIR") or "."
  local sep = IS_WINDOWS and "\\" or "/"
  local function q(s) return '"' .. s .. '"' end
  return {
    key = "fione",
    label = "FiOne",
    compile = function(src, name, env)
      local src_path = tmp .. sep .. "gvm_" .. name .. ".lua"
      local bc_path = tmp .. sep .. "gvm_" .. name .. ".luac"
      local fh = assert(io.open(src_path, "wb"))
      fh:write(src)
      fh:close()
      local cmd = q(luac) .. " -s -o " .. q(bc_path) .. " " .. q(src_path)
      -- cmd.exe mishandles a leading quoted path; wrapping the whole command
      -- is the documented workaround and also survives spaces in TEMP.
      local rc = os.execute(IS_WINDOWS and q(cmd) or cmd)
      if rc ~= 0 and rc ~= true then
        return nil, "luac5.1 failed (rc=" .. tostring(rc) .. ")"
      end
      local bf = io.open(bc_path, "rb")
      if not bf then return nil, "luac5.1 produced no output" end
      local bytecode = bf:read("*a")
      bf:close()
      os.remove(src_path)
      os.remove(bc_path)
      local ok_state, state = pcall(fio.bc_to_state, bytecode)
      if not ok_state or not state then return nil, tostring(state) end
      local ok_wrap, chunk = pcall(fio.wrap_state, state, env)
      if not ok_wrap or type(chunk) ~= "function" then return nil, tostring(chunk) end
      return chunk
    end,
  }, nil
end

--------------------------------------------------------------------------------
-- Measurement
--------------------------------------------------------------------------------

local QUICK = getenv("QUICK") == "1"
local SAMPLES = tonumber(getenv("SAMPLES")) or (QUICK and 2 or 5)
local WARMUP = tonumber(getenv("WARMUP")) or (QUICK and 1 or 2)
local OUT_DIR = getenv("OUT") or (HERE .. "/results")

local function run_timed(work, n, warmup, samples)
  for _ = 1, warmup do work(n) end

  -- The host clock may only resolve ~1 ms (Windows). Calibrate a repetition
  -- count until one batch is clearly measurable, then divide by it.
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
  local med = median(times)
  local best = times[1]
  for i = 2, #times do if times[i] < best then best = times[i] end end
  return med, best, result
end

local function measure_compile(engine, src, name, env)
  local best = nil
  local chunk, err
  for _ = 1, 3 do
    local t0 = now()
    chunk, err = engine.compile(src, name, env)
    local dt = now() - t0
    if not best or dt < best then best = dt end
    if not chunk then break end
  end
  return best, chunk, err
end

--------------------------------------------------------------------------------
-- Main
--------------------------------------------------------------------------------

local label = (arg and arg[1]) or (HAS_JIT and (JIT_ON and "luajit-jit-on" or "luajit-jit-off") or "lua")
local workloads = assert(dofile(HERE .. "/workloads.lua"))

local ONLY = getenv("ONLY")
if ONLY then
  local wanted = {}
  for id in ONLY:gmatch("[^,]+") do wanted[id:gsub("%s", "")] = true end
  local filtered = {}
  for _, w in ipairs(workloads) do
    if wanted[w.id] then filtered[#filtered + 1] = w end
  end
  workloads = filtered
end

local engines = {
  { key = "native", label = "Native (" .. HOST .. ")", compile = compile_native },
  { key = "googi", label = "GoogiVM", compile = compile_googi },
}

local fione, fione_err = make_fione_engine()
if fione then engines[#engines + 1] = fione end

ensure_dir(OUT_DIR)

local rows = {}
local correctness_failures = {}
local engine_problems = {}

for _, w in ipairs(workloads) do
  local n = w.scale
  if QUICK then n = math.max(1, math.floor(n / 20)) end
  local row = { id = w.id, category = w.category, n = n, engines = {}, compile = {} }
  local reference = nil

  for _, eng in ipairs(engines) do
    local env = make_env()
    local name = w.id
    local ctime, chunk, cerr = measure_compile(eng, w.source, name, env)
    row.compile[eng.key] = ctime

    if not chunk then
      row.engines[eng.key] = { error = tostring(cerr), ok = false }
      engine_problems[#engine_problems + 1] =
        w.id .. " / " .. eng.key .. ": compile: " .. tostring(cerr)
    else
      local ok, work = pcall(chunk)
      if not ok or type(work) ~= "function" then
        row.engines[eng.key] = { error = "chunk() failed: " .. tostring(work), ok = false }
        engine_problems[#engine_problems + 1] =
          w.id .. " / " .. eng.key .. ": chunk: " .. tostring(work)
      else
        local ok2, med, best, result = pcall(run_timed, work, n, WARMUP, SAMPLES)
        if not ok2 then
          row.engines[eng.key] = { error = tostring(med), ok = false }
          engine_problems[#engine_problems + 1] =
            w.id .. " / " .. eng.key .. ": run: " .. tostring(med)
        else
          if eng.key == "native" then
            reference = result
          end
          local ok3 = reference ~= nil and close_enough(result, reference, w.check)
          if not ok3 then
            correctness_failures[#correctness_failures + 1] =
              w.id .. " / " .. eng.key .. ": got " .. tostring(result) ..
              " expected " .. tostring(reference)
          end
          row.engines[eng.key] = {
            ok = ok3,
            median = med,
            best = best,
            result = result,
          }
        end
      end
    end
  end
  rows[#rows + 1] = row
end

--------------------------------------------------------------------------------
-- Report
--------------------------------------------------------------------------------

local out = {}
local csv = {}
local function emit(line) out[#out + 1] = line end

emit("# Unified benchmark — " .. label)
emit("")
emit("- Host: **" .. HOST .. "**")
emit("- JIT: **" .. (HAS_JIT and (JIT_ON and "on" or "off") or "not available") .. "**")
emit("- Samples: " .. SAMPLES .. " (median), warm-up: " .. WARMUP)
emit("- Times: execution in milliseconds, compile in microseconds")
emit("- OS: " .. (getenv("OS") or "?") .. "  Arch: " .. (getenv("PROCESSOR_ARCHITECTURE") or "?"))
emit("- Date: " .. os.date("%Y-%m-%d %H:%M") .. (QUICK and " **(QUICK mode)**" or ""))
emit("")

local header = { "| Workload | Category |" }
local sep = { "|---|---|" }
for _, eng in ipairs(engines) do
  header[#header + 1] = " " .. eng.label .. " ms |"
  sep[#sep + 1] = "---:|"
end
for i = 2, #engines do
  header[#header + 1] = " " .. engines[i].label .. "/Native |"
  sep[#sep + 1] = "---:|"
end

emit(table.concat(header))
emit(table.concat(sep))

csv[#csv + 1] = "label,host,jit,engine,workload,category,n,ms,compile_us,ratio,ok"

local sums = {}
local ratios = {}
for _, eng in ipairs(engines) do sums[eng.key] = 0 end

for _, row in ipairs(rows) do
  local line = { "| " .. row.id .. " | " .. row.category .. " |" }
  local native = row.engines.native
  local native_ok = native and native.ok and native.median
  local ratio_of = {}
  for _, eng in ipairs(engines) do
    local e = row.engines[eng.key]
    if e and e.median then
      sums[eng.key] = sums[eng.key] + e.median
      line[#line + 1] = " " .. fmt(e.median * 1000, 3) .. " |"
      if eng.key ~= "native" and native_ok and native_ok > 0 then
        ratio_of[eng.key] = e.median / native_ok
      end
    else
      line[#line + 1] = " " .. (e and e.error and "err" or "n/a") .. " |"
    end
  end
  for i = 2, #engines do
    local r = ratio_of[engines[i].key]
    if r then
      ratios[engines[i].key] = ratios[engines[i].key] or {}
      ratios[engines[i].key][#ratios[engines[i].key] + 1] = r
      line[#line + 1] = " " .. fmt(r, 2) .. "x |"
    else
      line[#line + 1] = " n/a |"
    end
  end
  emit(table.concat(line))

  for _, eng in ipairs(engines) do
    local e = row.engines[eng.key]
    local ms = (e and e.median and e.median * 1000) or -1
    local comp = (row.compile[eng.key] and row.compile[eng.key] * 1e6) or -1
    local ratio = ratio_of[eng.key] or -1
    csv[#csv + 1] = string.format("%s,%s,%s,%s,%s,%s,%d,%.6f,%.3f,%.4f,%s",
      label, HOST:gsub(",", " "), tostring(JIT_ON), eng.key, row.id, row.category,
      row.n, ms, comp, ratio, tostring(e and e.ok or false))
  end
end

emit("")
emit("## Totals")
emit("")
local total_line = { "| | |" }
for _, eng in ipairs(engines) do total_line[#total_line + 1] = " " .. fmt(sums[eng.key] * 1000, 3) .. " ms |" end
for i = 2, #engines do total_line[#total_line + 1] = " |" end
emit(table.concat(total_line))

local gm_line = { "| Geometric mean ratio | |" }
for i = 1, #engines do gm_line[#gm_line + 1] = " |" end
for i = 2, #engines do
  local rs = ratios[engines[i].key] or {}
  local sumlog, count = 0, 0
  for _, r in ipairs(rs) do
    if r > 0 then sumlog = sumlog + math.log(r); count = count + 1 end
  end
  gm_line[#gm_line + 1] = " " .. (count > 0 and fmt(math.exp(sumlog / count), 2) .. "x" or "n/a") .. " |"
end
emit(table.concat(gm_line))

emit("")
emit("## Compile time")
emit("")
local cheader = { "| Workload |" }
local csep = { "|---|" }
for _, eng in ipairs(engines) do cheader[#cheader + 1] = " " .. eng.label .. " µs |"; csep[#csep + 1] = "---:|" end
emit(table.concat(cheader))
emit(table.concat(csep))
for _, row in ipairs(rows) do
  local line = { "| " .. row.id .. " |" }
  for _, eng in ipairs(engines) do
    line[#line + 1] = " " .. fmt(row.compile[eng.key] * 1e6, 1) .. " |"
  end
  emit(table.concat(line))
end

emit("")
emit("## Correctness")
emit("")
if #correctness_failures == 0 then
  emit("All engines returned matching results for every workload.")
else
  emit("**Mismatches:**")
  emit("")
  for _, f in ipairs(correctness_failures) do emit("- " .. f) end
end
if #engine_problems > 0 then
  emit("")
  emit("**Engine errors:**")
  emit("")
  for _, p in ipairs(engine_problems) do emit("- " .. p) end
end
if not fione then
  emit("")
  emit("_" .. fione_err .. "; competitor column skipped._")
end

local text = table.concat(out, "\n") .. "\n"
local md_path = OUT_DIR .. "/" .. label .. ".md"
local csv_path = OUT_DIR .. "/" .. label .. ".csv"
local fh = assert(io.open(md_path, "wb")); fh:write(text); fh:close()
fh = assert(io.open(csv_path, "wb")); fh:write(table.concat(csv, "\n") .. "\n"); fh:close()

io.write(text)
io.write("\nwrote " .. md_path .. "\n")
io.write("wrote " .. csv_path .. "\n")
