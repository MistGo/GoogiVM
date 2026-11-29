-- Opcode profiler and MIPS estimate for GoogiVM.
--
-- Builds an instrumented copy of the VM at runtime (no temporary files) that
-- counts dispatched opcodes, then reports the hot opcodes and an approximate
-- MIPS figure (guest dispatches per second) using the uninstrumented time.
--
-- Usage:
--   lua51 benchmarks/pipeline/profile.lua
--   luajit -joff benchmarks/pipeline/profile.lua

local function dirname(p)
  return (p:match("^(.*)[/\\][^/\\]*$")) or "."
end

local HERE = dirname(arg and arg[0] or ".")
local ROOT = HERE .. "/../.."
local VM_PATH = os.getenv("GVM_VM") or (ROOT .. "/custom_loadstring_full.lua")

local function read_file(path)
  local fh = assert(io.open(path, "rb"))
  local s = fh:read("*a")
  fh:close()
  return s
end

local clean_src = read_file(VM_PATH)
local custom_loadstring = assert(loadstring(clean_src))()

-- Instrument the dispatch loop in a copy of the source.
local marker = "        local op = C[pc]\n"
local at = assert(clean_src:find(marker, 1, true), "dispatch marker not found")
local prof_src = clean_src:sub(1, at + #marker - 1) ..
  "        if __GVM_PROF then __GVM_PROF[op] = (__GVM_PROF[op] or 0) + 1 end\n" ..
  clean_src:sub(at + #marker)
local prof_loadstring = assert(loadstring(prof_src))()

local NAMES = {
  [1] = "LOADK", [4] = "GETLOCAL", [5] = "SETLOCAL", [9] = "GETUPVAL",
  [11] = "GETGLOBAL",
  [13] = "ADD", [14] = "SUB", [15] = "MUL", [16] = "DIV", [17] = "MOD",
  [19] = "CONCAT", [29] = "TESTF", [31] = "JMPF", [33] = "CALLD",
  [34] = "RET", [38] = "INDEX", [39] = "SETFIELD", [40] = "SETINDEX",
  [44] = "MARK", [46] = "FORPREP", [47] = "FORLOOP", [50] = "NOP",
  [52] = "MOVLOCAL", [55] = "MOVLOCAL_CONST", [61] = "SUB_RK",
  [62] = "MUL_RR",
  [63] = "MUL_RK", [88] = "INDEX_RR", [89] = "INDEX_RK", [90] = "FIELD_R",
  [91] = "SETINDEX_RR", [110] = "FORLOOP_MOV", [152] = "JMPF_CMP_RK",
  [154] = "ASSIGN_RR",
  [155] = "ASSIGN_RK", [156] = "ASSIGN_INDEX", [164] = "PUSH_OP_RK",
  [166] = "PUSH_OP_KS", [167] = "ASSIGN_TO_RR", [168] = "ASSIGN_TO_RK",
  [190] = "DIV_RET", [195] = "FORLOOP_SETTRUE", [197] = "CLEARREG",
  [209] = "MOD_ADD_MUL", [210] = "MUL_ADD_K",
  [211] = "ADD_DIV_KPLUS", [212] = "CONCAT_N", [213] = "APPEND",
  [214] = "SETIDX_ADD_MUL", [215] = "SETLIST3_K", [216] = "NEWTABLE_LIST3_K",
  [217] = "ADD_IDX_CONCAT", [218] = "SETIDX_CONCAT", [219] = "LOOP_SETIDX2",
  [220] = "LOOP_ADD_IDX2",
}

local function make_env()
  return {
    assert = assert, error = error, ipairs = ipairs, pairs = pairs,
    next = next, select = select, tostring = tostring, tonumber = tonumber,
    type = type, pcall = pcall, xpcall = xpcall,
    unpack = unpack or table.unpack,
    math = math, string = string, table = table,
    print = function() end,
  }
end

local MICRO = {
  { id = "micro-sieve-100k", n = 100000, source = [[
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
    ]] },
  { id = "micro-fib-30", n = 30, source = [[
      local function fib(n)
        if n < 2 then return n end
        return fib(n - 1) + fib(n - 2)
      end
      return function(n) return fib(n) end
    ]] },
  { id = "micro-closures-1m", n = 1000000, source = [[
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
    ]] },
  { id = "micro-float-5m", n = 5000000, source = [[
      return function(n)
        local x = 1.0
        for i = 1, n do
          x = x * 1.0000001 + 0.5
          if x > 1e9 then x = x - 1e9 end
        end
        return x
      end
    ]] },
}

print("# GoogiVM opcode profile")
print("")
print(string.format("%-20s %10s %10s %10s %8s", "workload", "dispatches", "prof ms", "clean ms", "Mdisp/s"))
print(string.format("%s", string.rep("-", 64)))

for _, w in ipairs(MICRO) do
  local env = make_env()
  __GVM_PROF = {}
  local chunk = assert(prof_loadstring(w.source, env, {
    sourceName = w.id, maxInstructions = math.huge,
    maxReturns = math.huge, maxArgs = math.huge,
  }))
  local work = assert(chunk())
  local t0 = os.clock()
  work(w.n)
  local prof_dt = os.clock() - t0
  local total = 0
  for _, c in pairs(__GVM_PROF) do total = total + c end

  local rows = {}
  for op, c in pairs(__GVM_PROF) do rows[#rows + 1] = { op = op, c = c } end
  table.sort(rows, function(a, b) return a.c > b.c end)
  __GVM_PROF = nil

  local cenv = make_env()
  local cchunk = assert(custom_loadstring(w.source, cenv, {
    sourceName = w.id, maxInstructions = math.huge,
    maxReturns = math.huge, maxArgs = math.huge,
  }))
  local cwork = assert(cchunk())
  local ct0 = os.clock()
  cwork(w.n)
  local clean_dt = os.clock() - ct0

  print(string.format("%-20s %10d %10.1f %10.1f %8.1f",
    w.id, total, prof_dt * 1000, clean_dt * 1000,
    (clean_dt > 0) and (total / clean_dt / 1e6) or 0))
  for i = 1, math.min(6, #rows) do
    local op = rows[i].op
    print(string.format("    %-22s %3d  %6.1f%%",
      NAMES[op] or ("op " .. op), op, 100 * rows[i].c / total))
  end
end
