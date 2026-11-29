-- Parse the raw in-game benchmark logs in raw/ and regenerate RESULTS.md.
--
--   luajit benchmarks/ingame/parse.lua
--   lua51  benchmarks/ingame/parse.lua
--
-- The logs come from Scrap Mechanic, where each suite was run twice: with the
-- host JIT on and off. Three engines were compared:
--   GVM   GoogiVM
--   SCVM  ScrapComputers VM (older competitor build)
--   SCOMP SComputers VM (newer competitor build)

local function dirname(p)
  return (p:match("^(.*)[/\\][^/\\]*$")) or "."
end

local HERE = dirname(arg and arg[0] or ".")
local RAW = HERE .. "/raw"
local OUT = HERE .. "/RESULTS.md"

local function read_file(path)
  local fh = io.open(path, "rb")
  if not fh then return nil end
  local s = fh:read("*a")
  fh:close()
  return s
end

local REAL_ORDER = {
  "nbody", "spectral-norm", "mandelbrot", "binary-trees",
  "fannkuch-redux", "pidigits", "fasta", "k-nucleotide",
  "sieve", "queens", "matmul", "quicksort", "wordfreq", "oop",
  "jsonencode", "hanoi",
}

local EXCLUDED = {
  real = { oop = true },
  ["50"] = { metatable_add_100k = true },
}

local runs = { real = { On = {}, Off = {} }, ["50"] = { On = {}, Off = {} } }
local order50 = {}

local function detect_engine(s)
  local l = s:lower()
  if l:find("googivm", 1, true) or l:find("gvm", 1, true) then
    return "GVM"
  end
  if l:find("scrapcomputers", 1, true) then
    return "SCVM"
  end
  if l:find("scomputers", 1, true) then
    return "SCOMP"
  end
  return nil
end

local function parse(path, suite)
  local text = read_file(path)
  if not text then
    error("missing " .. path)
  end
  local current = nil
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local header = line:match("==%s*(.-)%s*==%s*$")
    if header then
      local mode = header:match("JIT%s+(%a+)")
      local engine = detect_engine(header)
      if mode and engine then
        mode = (mode:lower() == "on") and "On" or "Off"
        runs[suite][mode][engine] = {}
        current = runs[suite][mode][engine]
      else
        current = nil
      end
    elseif current then
      if suite == "50" then
        local num, name, t = line:match("(%d+)%s+([%w_]+)%s+([%d%.]+)%s+s")
        if num then
          order50[tonumber(num)] = name
          current[name] = { t = tonumber(t), ok = true }
        else
          local errnum, errname = line:match("(%d+)%s+([%w_]+)%s+RUNTIME ERROR")
          if errnum then
            order50[tonumber(errnum)] = errname
            current[errname] = { t = nil, ok = false }
          end
        end
      else
        local name, t, _, res = line:match(
          "([%w%-_]+)%s+([%d%.]+)%s+s%s+([-%d]+)%s+(%a+)")
        if name then
          current[name] = { t = tonumber(t), ok = (res == "OK") }
        end
      end
    end
  end
end

parse(RAW .. "/real-world.txt", "real")
parse(RAW .. "/50-case.txt", "50")

local function fmt4(x)
  if x == nil then return "ERR" end
  return string.format("%.4f", x)
end

local function fmt2(x)
  return string.format("%.2f", x)
end

-- A failed run with a near-zero time is a broken workload (the engine
-- returned 0 without executing it), not a fast result.
local function broken(rec)
  return not rec or rec.t == nil or rec.t == 0 or
         (rec.ok == false and rec.t < 0.01)
end

local function cell(rec)
  if broken(rec) then
    return "ERR"
  end
  local s = fmt4(rec.t)
  if rec.ok == false then
    s = s .. "!"
  end
  return s
end

local function ratio(a, b)
  if broken(a) or broken(b) then
    return "-"
  end
  return fmt2(a.t / b.t)
end

local out = {}
local function emit(s)
  out[#out + 1] = s
end

local function stats(suite, mode)
  local g = runs[suite][mode].GVM
  local c = runs[suite][mode].SCVM
  local s = runs[suite][mode].SCOMP
  local order = (suite == "real") and REAL_ORDER or order50
  local excluded = EXCLUDED[suite]
  local sum = { GVM = 0, SCVM = 0, SCOMP = 0 }
  local wins = { GVM = 0, SCVM = 0, SCOMP = 0 }
  local log_gc, log_gs, ngeo = 0, 0, 0
  local count = 0
  for _, name in ipairs(order) do
    if not excluded[name] then
      local gr, cr, sr = g[name], c[name], s[name]
      if gr and gr.t then sum.GVM = sum.GVM + gr.t end
      if cr and cr.t then sum.SCVM = sum.SCVM + cr.t end
      if sr and sr.t then sum.SCOMP = sum.SCOMP + sr.t end
      local best, bv = nil, math.huge
      for _, e in ipairs({ "GVM", "SCVM", "SCOMP" }) do
        local r = ({ GVM = gr, SCVM = cr, SCOMP = sr })[e]
        if not broken(r) and r.t < bv then
          best, bv = e, r.t
        end
      end
      if best then wins[best] = wins[best] + 1 end
      if gr and cr and sr and gr.t and cr.t and sr.t and
         gr.t > 0 and cr.t > 0 and sr.t > 0 then
        log_gc = log_gc + math.log(gr.t / cr.t)
        log_gs = log_gs + math.log(gr.t / sr.t)
        ngeo = ngeo + 1
      end
      count = count + 1
    end
  end
  local gc = (sum.SCVM > 0) and (sum.GVM / sum.SCVM) or 0
  local gs = (sum.SCOMP > 0) and (sum.GVM / sum.SCOMP) or 0
  local geo_gc = (ngeo > 0) and math.exp(log_gc / ngeo) or 0
  local geo_gs = (ngeo > 0) and math.exp(log_gs / ngeo) or 0
  return sum, gc, gs, geo_gc, geo_gs, wins
end

local function emit_summary(suite)
  emit("## Summary")
  emit("")
  emit("| Mode | GVM | SCVM | SComp | GVM/SCVM | GVM/SComp | Geomean GVM/SCVM | Geomean GVM/SComp | Wins GVM/SCVM/SComp |")
  emit("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
  for _, mode in ipairs({ "On", "Off" }) do
    local sum, gc, gs, ggc, ggs, wins, count = stats(suite, mode)
    emit(string.format(
      "| JIT %s | %.4f | %.4f | %.4f | %.2f | %.2f | %.2f | %.2f | %d / %d / %d |",
      mode, sum.GVM, sum.SCVM, sum.SCOMP, gc, gs, ggc, ggs,
      wins.GVM, wins.SCVM, wins.SCOMP))
  end
  emit("")
end

local function emit_table(suite, mode, title)
  local g = runs[suite][mode].GVM
  local c = runs[suite][mode].SCVM
  local s = runs[suite][mode].SCOMP
  local order = (suite == "real") and REAL_ORDER or order50
  local excluded = EXCLUDED[suite]
  emit("### " .. title)
  emit("")
  if suite == "real" then
    emit("| Workload | GVM | SCVM | SComp | GVM/SCVM | GVM/SComp | Best |")
    emit("|---|---:|---:|---:|---:|---:|---|")
  else
    emit("| # | Case | GVM | SCVM | SComp | GVM/SCVM | GVM/SComp | Best |")
    emit("|---:|---|---:|---:|---:|---:|---:|---|")
  end
  for i, name in ipairs(order) do
    local gr, cr, sr = g[name], c[name], s[name]
    local best = "-"
    local bv = math.huge
    for _, e in ipairs({ "GVM", "SCVM", "SCOMP" }) do
      local r = ({ GVM = gr, SCVM = cr, SCOMP = sr })[e]
      if not broken(r) and r.t < bv then
        best, bv = e, r.t
      end
    end
    local row
    if suite == "real" then
      row = string.format("| %s | %s | %s | %s | %s | %s | %s |",
        name, cell(gr), cell(cr), cell(sr), ratio(gr, cr), ratio(gr, sr), best)
    else
      row = string.format("| %d | %s | %s | %s | %s | %s | %s | %s |",
        i, name, cell(gr), cell(cr), cell(sr),
        ratio(gr, cr), ratio(gr, sr), best)
    end
    emit(row)
  end
  emit("")
end

emit("# In-game benchmark results")
emit("")
emit("Generated from `raw/real-world.txt` and `raw/50-case.txt` by `parse.lua`.")
emit("")
emit("Three engines, two host-JIT modes, `SCALE=1`. Times in seconds, lower is")
emit("better. `GVM/SCVM` and `GVM/SComp` are time ratios: below 1 means GoogiVM")
emit("is faster. `!` marks a wrong result; `ERR` marks a failed or zero-length run.")
emit("")
emit("`oop` (real-world) and `metatable_add_100k` (50-case) are shown but excluded")
emit("from totals, geomeans and win counts because the SComputers VM fails them.")
emit("")
emit("## Real-world suite (16 workloads)")
emit("")
emit_table("real", "On", "JIT On")
emit_table("real", "Off", "JIT Off")
emit_summary("real")
emit("## 50-case suite")
emit("")
emit_table("50", "On", "JIT On")
emit_table("50", "Off", "JIT Off")
emit_summary("50")
emit("## Correctness notes")
emit("")
emit("- GoogiVM: 0 mismatches in both suites and both JIT modes.")
emit("- ScrapComputers VM: `wordfreq` returns 20050000 instead of 19050000 (both modes);")
emit("  its `oop` is valid (0.7100 / 0.7770).")
emit("- SComputers VM: `oop` returns 0 in 0.000/0.001 s (both modes), and")
emit("  `metatable_add_100k` raises `attempt to perform arithmetic on local 'lhs'` on")
emit("  both modes. These are competitor bugs, not GoogiVM regressions.")
emit("- `recursion_fact_10` is below the 1 ms game timer (0.0000 for every engine).")
emit("")

local text = table.concat(out, "\n") .. "\n"
local fh = assert(io.open(OUT, "wb"))
fh:write(text)
fh:close()
io.write("wrote " .. OUT .. "\n")
