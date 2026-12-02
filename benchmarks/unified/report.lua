-- Merge the unified-benchmark CSV runs into BENCHMARKS.md.
--
-- Usage:
--   luajit benchmarks/unified/report.lua luajit-jit-on luajit-jit-off lua54
--
-- The main table puts native, GoogiVM and FiOne side by side with LuaJIT JIT on
-- and off. A second table covers the Lua 5.4 portability reference. Raw data
-- stays in benchmarks/unified/results/*.csv.

local function dirname(p)
  return (p:match("^(.*)[/\\][^/\\]*$")) or "."
end

local HERE = dirname(arg and arg[0] or ".")
local ROOT = HERE .. "/../.."
local RESULTS = HERE .. "/results"

local function split(line)
  local out = {}
  for field in (line .. ","):gmatch("([^,]*),") do
    out[#out + 1] = field
  end
  return out
end

local function read_csv(path)
  local fh = io.open(path, "rb")
  if not fh then return nil end
  local header
  local run = { rows = {}, order = {}, engines = {} }
  for line in fh:lines() do
    if not header then
      header = split(line)
    elseif line ~= "" then
      local fields = split(line)
      local f = {}
      for i = 1, #header do f[header[i]] = fields[i] end
      run.label = f.label
      run.host = f.host
      run.jit = f.jit
      if not run.rows[f.workload] then
        run.rows[f.workload] = {
          id = f.workload, category = f.category, engines = {},
        }
        run.order[#run.order + 1] = f.workload
      end
      run.rows[f.workload].engines[f.engine] = {
        ms = tonumber(f.ms) or -1,
        ratio = tonumber(f.ratio) or -1,
      }
      run.engines[f.engine] = true
    end
  end
  fh:close()
  return run
end

local function fmt(x, digits)
  if x == nil or x < 0 then return "n/a" end
  return string.format("%." .. (digits or 3) .. "f", x)
end

local function cell(run, workload, engine)
  if not run then return "n/a" end
  local row = run.rows[workload]
  local e = row and row.engines[engine]
  if not e or e.ms < 0 then return "n/a" end
  if engine == "native" then return fmt(e.ms) end
  return fmt(e.ms) .. " (" .. fmt(e.ratio, 2) .. "x)"
end

local labels = {}
for i = 1, #arg do labels[#labels + 1] = arg[i] end
if #labels == 0 then
  labels = { "luajit-jit-on", "luajit-jit-off", "lua54" }
end

local by_label = {}
for _, label in ipairs(labels) do
  by_label[label] = read_csv(RESULTS .. "/" .. label .. ".csv")
end

local on = by_label["luajit-jit-on"]
local off = by_label["luajit-jit-off"]
local lua54 = by_label["lua54"]

local out = {}
local function emit(s) out[#out + 1] = s end

emit("# GoogiVM benchmarks")
emit("")
emit("Generated " .. os.date("%Y-%m-%d %H:%M") ..
  ". Times in milliseconds (lower is better); the parenthesised value is the")
emit("ratio to the native host on the same row. Raw data: `benchmarks/unified/results/*.csv`.")
emit("")
emit("> **Snapshot, not a current baseline.** Results are host- and build-dependent.")
emit("> For a change under review, use `tools/ab_bench.lua` against a saved local")
emit("> baseline instead of comparing to this file.")
emit("")
emit("## Native vs GoogiVM vs FiOne (LuaJIT 2.1)")
emit("")
emit("| Workload | Category | Native on | GoogiVM on | FiOne on | Native off | GoogiVM off | FiOne off |")
emit("|---|---|---:|---:|---:|---:|---:|---:|")
if on or off then
  local order, seen = {}, {}
  for _, run in ipairs({ on, off }) do
    if run then
      for _, id in ipairs(run.order) do
        if not seen[id] then
          seen[id] = true
          order[#order + 1] = id
        end
      end
    end
  end
  for _, id in ipairs(order) do
    local row = (on and on.rows[id]) or (off and off.rows[id])
    emit(string.format("| %s | %s | %s | %s | %s | %s | %s | %s |",
      id, row.category,
      cell(on, id, "native"), cell(on, id, "googi"), cell(on, id, "fione"),
      cell(off, id, "native"), cell(off, id, "googi"), cell(off, id, "fione")))
  end
end
emit("")

emit("## Lua 5.4 (portability reference)")
emit("")
emit("| Workload | Category | Native | GoogiVM | Googi/Native |")
emit("|---|---|---:|---:|---:|")
if lua54 then
  for _, id in ipairs(lua54.order) do
    local row = lua54.rows[id]
    emit(string.format("| %s | %s | %s | %s | %s |",
      id, row.category,
      cell(lua54, id, "native"), cell(lua54, id, "googi"),
      (row.engines.googi and row.engines.googi.ratio > 0)
        and (fmt(row.engines.googi.ratio, 2) .. "x") or "n/a"))
  end
end
emit("")

emit("## Totals")
emit("")
emit("| Run | Engine | Total ms | Geomean ratio | Worst ratio |")
emit("|---|---|---:|---:|---:|")
for _, label in ipairs(labels) do
  local run = by_label[label]
  if run then
    local engines = { "native", "googi", "fione" }
    for _, key in ipairs(engines) do
      if run.engines[key] then
        local total, sumlog, count = 0, 0, 0
        local worst, worst_id = -1, "-"
        for _, id in ipairs(run.order) do
          local e = run.rows[id].engines[key]
          if e and e.ms >= 0 then
            total = total + e.ms
            if key ~= "native" and e.ratio > 0 then
              sumlog = sumlog + math.log(e.ratio)
              count = count + 1
              if e.ratio > worst then worst, worst_id = e.ratio, id end
            end
          end
        end
        local gm = count > 0 and math.exp(sumlog / count) or -1
        emit(string.format("| %s | %s | %.3f | %s | %s |",
          label, key, total,
          (gm > 0) and (fmt(gm, 2) .. "x") or "-",
          (worst > 0) and (fmt(worst, 2) .. "x (" .. worst_id .. ")") or "-"))
      end
    end
  end
end
emit("")

emit("## Method")
emit("")
emit("- Same source, compiled natively (`load`/`loadstring`) or with")
emit("  `custom_loadstring`; compilation is measured separately and excluded")
emit("  from the execution timer.")
emit("- Warm-up, then the median of the timed samples; the harness calibrates a")
emit("  repetition count until one batch is at least ~5 ms.")
emit("- Every engine must return the same result before a timing is accepted.")
emit("- FiOne consumes `luac5.1` bytecode and needs `FIONE_PATH` + `LUAC51`; it")
emit("  runs under LuaJIT only (`bit` library). `tail_recursion` is not supported")
emit("  by FiOne and is reported as `n/a`.")
emit("")
emit("Reproduce:")
emit("")
emit("```powershell")
emit("luajit -jon  benchmarks/unified/runner.lua luajit-jit-on")
emit("luajit -joff benchmarks/unified/runner.lua luajit-jit-off")
emit("lua          benchmarks/unified/runner.lua lua54")
emit("luajit       benchmarks/unified/report.lua luajit-jit-on luajit-jit-off lua54")
emit("```")
emit("")

local text = table.concat(out, "\n") .. "\n"
local path = ROOT .. "/BENCHMARKS.md"
local fh = assert(io.open(path, "wb"))
fh:write(text)
fh:close()
io.write(text)
io.write("\nwrote " .. path .. "\n")
