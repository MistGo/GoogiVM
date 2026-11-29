-- Merge several unified-benchmark runs into one REPORT.md.
--
-- Usage:
--   lua benchmarks/unified/report.lua luajit-jit-on luajit-jit-off lua54
--
-- Reads benchmarks/unified/results/<label>.csv (long format: one row per
-- engine and workload) and writes benchmarks/unified/results/REPORT.md.

local function dirname(p)
  return (p:match("^(.*)[/\\][^/\\]*$")) or "."
end

local HERE = dirname(arg and arg[0] or ".")
local RESULTS = HERE .. "/results"

local function split(line)
  local out = {}
  for field in (line .. ","):gmatch("([^,]*),") do
    out[#out + 1] = field
  end
  return out
end

local function engine_label(key, host)
  if key == "native" then return "Native (" .. host .. ")" end
  if key == "googi" then return "GoogiVM" end
  if key == "fione" then return "FiOne" end
  return key
end

local function read_csv(path)
  local fh = io.open(path, "rb")
  if not fh then return nil end
  local header
  local run = { engines = {}, engine_order = {}, rows = {}, row_order = {} }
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
          id = f.workload, category = f.category, n = tonumber(f.n) or 0, engines = {},
        }
        run.row_order[#run.row_order + 1] = f.workload
      end
      local e = run.rows[f.workload].engines
      e[f.engine] = {
        ms = tonumber(f.ms) or -1,
        compile = tonumber(f.compile_us) or -1,
        ratio = tonumber(f.ratio) or -1,
        ok = f.ok == "true",
      }
      if not run.engines[f.engine] then
        run.engines[f.engine] = true
        run.engine_order[#run.engine_order + 1] = f.engine
      end
    end
  end
  fh:close()
  -- native, then googi, then the rest
  local rank = { native = 1, googi = 2 }
  table.sort(run.engine_order, function(a, b)
    return (rank[a] or 10) < (rank[b] or 10)
  end)
  return run
end

local function fmt(x, digits)
  if x == nil or x < 0 then return "n/a" end
  return string.format("%." .. (digits or 3) .. "f", x)
end

local labels = {}
for i = 1, #arg do labels[#labels + 1] = arg[i] end
if #labels == 0 then
  labels = { "luajit-jit-on", "luajit-jit-off", "lua54" }
end

local runs = {}
for _, label in ipairs(labels) do
  local run = read_csv(RESULTS .. "/" .. label .. ".csv")
  if run then
    runs[#runs + 1] = run
  else
    io.stderr:write("missing " .. RESULTS .. "/" .. label .. ".csv\n")
  end
end
if #runs == 0 then
  io.stderr:write("no runs found\n")
  os.exit(1)
end

local out = {}
local function emit(s) out[#out + 1] = s end

emit("# GoogiVM unified benchmark report")
emit("")
emit("Generated " .. os.date("%Y-%m-%d %H:%M") .. ". Times in milliseconds; lower is better.")
emit("`X/Native` is the ratio of medians (1.00x = parity).")
emit("")

--------------------------------------------------------------------------------
-- Summary
--------------------------------------------------------------------------------

emit("## Summary")
emit("")
emit("| Run | Engine | Total ms | Geomean ratio | Worst ratio |")
emit("|---|---|---:|---:|---:|")
for _, run in ipairs(runs) do
  for _, key in ipairs(run.engine_order) do
    local total, sumlog, count = 0, 0, 0
    local worst, worst_id = -1, "-"
    for _, id in ipairs(run.row_order) do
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
    local worst_text = "-"
    if worst > 0 then worst_text = fmt(worst, 2) .. "x (" .. worst_id .. ")" end
    emit(string.format("| %s | %s | %.3f | %s | %s |",
      run.label, engine_label(key, run.host), total,
      (gm > 0) and (fmt(gm, 2) .. "x") or "-", worst_text))
  end
end
emit("")

--------------------------------------------------------------------------------
-- Per-run tables
--------------------------------------------------------------------------------

for _, run in ipairs(runs) do
  emit("## " .. run.label)
  emit("")
  emit("Host: **" .. run.host .. "**  JIT: **" .. run.jit .. "**")
  emit("")

  local head = { "| Workload | Category |" }
  local sep = { "|---|---|" }
  for _, key in ipairs(run.engine_order) do
    head[#head + 1] = " " .. engine_label(key, run.host) .. " ms |"
    sep[#sep + 1] = "---:|"
  end
  for i = 2, #run.engine_order do
    head[#head + 1] = " " .. engine_label(run.engine_order[i], run.host) .. "/Native |"
    sep[#sep + 1] = "---:|"
  end
  emit(table.concat(head))
  emit(table.concat(sep))

  for _, id in ipairs(run.row_order) do
    local row = run.rows[id]
    local line = { "| " .. row.id .. " | " .. row.category .. " |" }
    for _, key in ipairs(run.engine_order) do
      line[#line + 1] = " " .. fmt(row.engines[key] and row.engines[key].ms) .. " |"
    end
    for i = 2, #run.engine_order do
      local e = row.engines[run.engine_order[i]]
      line[#line + 1] = " " .. ((e and e.ratio > 0) and (fmt(e.ratio, 2) .. "x") or "n/a") .. " |"
    end
    emit(table.concat(line))
  end
  emit("")

  local sorted = {}
  for _, id in ipairs(run.row_order) do
    local e = run.rows[id].engines.googi
    if e and e.ratio > 0 then
      sorted[#sorted + 1] = { id = id, ratio = e.ratio }
    end
  end
  table.sort(sorted, function(a, b) return a.ratio > b.ratio end)
  emit("Worst five Googi/Native ratios:")
  emit("")
  emit("| Workload | Ratio |")
  emit("|---|---:|")
  for i = 1, math.min(5, #sorted) do
    emit(string.format("| %s | %s |", sorted[i].id, fmt(sorted[i].ratio, 2) .. "x"))
  end
  emit("")
end

local text = table.concat(out, "\n") .. "\n"
local path = RESULTS .. "/REPORT.md"
local fh = assert(io.open(path, "wb"))
fh:write(text)
fh:close()
io.write(text)
io.write("\nwrote " .. path .. "\n")
