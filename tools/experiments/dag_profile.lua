-- PGO profile used by the DAG-cover work (and the Phase-0 architecture
-- simulation).
--
--   luajit -joff tools/experiments/dag_profile.lua [--no-game] [VM.lua]
--
-- Instruments the dispatch loop, runs the corpus (and the game script when
-- present), and reports:
--   * dispatches and ns/dispatch per workload;
--   * the opcode mix and the dispatch-weighted frame width (maxreg);
--   * a projection of the dispatch count under the single-window R design
--     where operand loads become direct R[] reads and calls are direct.
--
-- Writes tools/experiments/dag_weights.lua (per-opcode counts, corpus and game separately).
-- Test infrastructure: uses io/os/dofile, never the shipped interpreter.

local VM = arg and arg[1] or "custom_loadstring_full.lua"
local with_game = not (arg and arg[1] == "--no-game") and
    not (os.getenv("NO_GAME") and os.getenv("NO_GAME") ~= "")
if arg and arg[1] == "--no-game" then VM = "custom_loadstring_full.lua" end

local function instrument()
    local f = assert(io.open(VM, "rb"), "run from the repository root")
    local s = f:read("*a"); f:close()
    local marker = "        local op = C[pc]\n"
    local at = assert(s:find(marker, 1, true), "dispatch marker not found")
    local patched = s:sub(1, at + #marker - 1) ..
        "        if __H then __H[op] = (__H[op] or 0) + 1 end\n" ..
        "        if __P then __P[p] = (__P[p] or 0) + 1 end\n" ..
        s:sub(at + #marker)
    local tmp = (os.getenv("TEMP") or ".") .. "/opencode/dag_profile_vm.lua"
    local g = assert(io.open(tmp, "wb")); g:write(patched); g:close()
    return assert(dofile(tmp))
end

local custom = instrument()

local function env()
    return { assert = assert, error = error, ipairs = ipairs, next = next,
        pairs = pairs, pcall = pcall, rawequal = rawequal, rawget = rawget,
        rawset = rawset, select = select, setmetatable = setmetatable,
        getmetatable = getmetatable, tonumber = tonumber, tostring = tostring,
        type = type, unpack = unpack or table.unpack, string = string,
        table = table, math = math }
end

-- Opcode names for 1..51; fused names come from the FOP table in the bundle.
local N = { "LOADK", "LOADBOOL", "LOADNIL", "GETLOCAL", "SETLOCAL", "GETCELL",
    "SETCELL", "CELL", "GETUPVAL", "SETUPVAL", "GETGLOBAL", "SETGLOBAL",
    "ADD", "SUB", "MUL", "DIV", "MOD", "POW", "CONCAT", "UNM", "NOT", "LEN",
    "EQ", "NE", "LT", "LE", "GT", "GE", "TESTF", "TESTT", "JMPF", "JMP",
    "CALLD", "RET", "VARARG", "NEWTABLE", "FIELD", "INDEX", "SETFIELD",
    "SETINDEX", "SELF", "SETLIST", "SETLISTMULTI", "MARK", "POP", "FORPREP",
    "FORLOOP", "CLOSURE", "PEEK", "NOP", "JMPNIL" }
local function load_fop(text)
    local lines = {}
    local started = false
    for line in text:gmatch("[^\n]+") do
        if not started and line:match("^local FOP = {") then started = true end
        if started then
            lines[#lines + 1] = line
            if line:match("^}%s*$") then break end
        end
    end
    return assert((loadstring or load)(table.concat(lines, "\n") .. "\nreturn FOP"))()
end
local f = assert(io.open(VM, "rb")); local text = f:read("*a"); f:close()
local FOP = load_fop(text)
local ID = {}
for i, name in ipairs(N) do ID[i] = name end
for k, v in pairs(FOP) do ID[v] = k end

-- Opcodes that the R window makes unnecessary: operand reads that become
-- direct R[] references. Values are still produced; only the dispatch goes.
local R_REMOVED = {}
-- Opcodes that a destination-driven register emitter removes outright: every
-- operand load, every local store (the value is written to its destination),
-- and the scope clears (a per-frame window handles them).
R_REMOVED[1] = true   -- LOADK
R_REMOVED[2] = true   -- LOADBOOL
R_REMOVED[3] = true   -- LOADNIL
R_REMOVED[4] = true   -- GETLOCAL
R_REMOVED[5] = true   -- SETLOCAL
R_REMOVED[6] = true   -- GETCELL
R_REMOVED[9] = true   -- GETUPVAL
R_REMOVED[44] = true  -- MARK
R_REMOVED[40] = true  -- SELF
R_REMOVED[45] = true  -- POP
R_REMOVED[48] = true  -- PEEK
R_REMOVED[50] = true  -- NOP
if FOP.CLEARREG then R_REMOVED[FOP.CLEARREG] = true end
if FOP.CLEARREG_KEEP then R_REMOVED[FOP.CLEARREG_KEEP] = true end
for _, k in ipairs({ "MOVLOCAL", "MOVLOCAL_NOP", "MOVLOCAL_CELL",
                     "PUSH_CALL_FN", "METHOD_PREP", "CALL_INDEX_PREP",
                     "INDEX_TARGET_PREP", "SETLOCAL_K", "SETLOCAL_INDEX",
                     "SETLOCAL_FIELD", "SETLOCAL_BOOL", "SETLOCAL_MUL_ADD_K" }) do
    if FOP[k] then R_REMOVED[FOP[k]] = true end
end

local function pct(a, b) return b > 0 and (a * 100 / b) or 0 end

local report = {}
local function emit(s) report[#report + 1] = s end

local totals = { corpus = {}, game = {} }
local kinds = {}

local function classify(prefix)
    local h, p, time = {}, {}, nil
    return {
        begin = function() h, p = {}, {}; __H, __P = h, p; time = os.clock() end,
        finish = function()
            local t = os.clock() - time
            __H, __P = nil, nil
            local sum, protos, width = 0, 0, 0
            for op, n in pairs(h) do
                totals[prefix][op] = (totals[prefix][op] or 0) + n
                sum = sum + n
            end
            local widths = {}
            for proto, n in pairs(p) do
                protos = protos + 1
                widths[#widths + 1] = { n = n, maxreg = proto.maxreg,
                                        ncode = math.floor(#proto.code / 4) }
            end
            table.sort(widths, function(a, b) return a.n > b.n end)
            local wide = 0
            for _, w in ipairs(widths) do
                if w.maxreg > 8 then wide = wide + w.n end
            end
            return { dispatch = sum, time = t, protos = protos,
                     wide_share = pct(wide, sum), widths = widths }
        end,
    }
end

local corpus = assert(dofile("benchmarks/corpus/programs.lua"))
emit("# DAG profile")
emit("")
emit("| Workload | Dispatches | ms | ns/dispatch | Protos | Dispatch share in maxreg>8 |")
emit("|---|---:|---:|---:|---:|---:|")
local corpus_total, corpus_time = 0, 0
for _, pr in ipairs(corpus) do
    local chunk = assert(custom(pr.source, env(), { maxInstructions = math.huge }))
    local work = chunk()
    local c = classify("corpus")
    c.begin(); work(pr.scale); local st = c.finish()
    corpus_total = corpus_total + st.dispatch
    corpus_time = corpus_time + st.time
    emit(string.format("| %s | %d | %.1f | %.1f | %d | %.1f%% |",
        pr.id, st.dispatch, st.time * 1000,
        st.time * 1e9 / st.dispatch, st.protos, st.wide_share))
end

if with_game then
    local D = os.getenv("SUNFISH_DIR") or
        ((os.getenv("TEMP") or ".") .. "/opencode/lua-game-bench")
    local gf = io.open(D .. "/sunfish_headless.lua", "rb")
    if gf then
        local src = gf:read("*a"); gf:close()
        local chunk = assert(custom(src, {
            math = math, string = string, table = table, ipairs = ipairs,
            pairs = pairs, next = next, assert = assert, error = error,
            type = type, tostring = tostring, tonumber = tonumber,
            select = select, unpack = unpack or table.unpack,
            pcall = pcall, xpcall = xpcall,
        }, { maxInstructions = math.huge }))
        local c = classify("game")
        c.begin(); chunk(); local st = c.finish()
        emit(string.format("| sunfish | %d | %.1f | %.1f | %d | %.1f%% |",
            st.dispatch, st.time * 1000, st.time * 1e9 / st.dispatch,
            st.protos, st.wide_share))
    else
        emit("| sunfish | (source not found) | | | | |")
    end
end

-- Aggregate opcode mix.
local function mix(prefix)
    local h = totals[prefix]
    local sum = 0
    for _, n in pairs(h) do sum = sum + n end
    local ops = {}
    for op, n in pairs(h) do ops[#ops + 1] = { op = op, n = n } end
    table.sort(ops, function(a, b) return a.n > b.n end)
    local removed, calls = 0, 0
    for op, n in pairs(h) do
        if R_REMOVED[op] then removed = removed + n end
        if op == 32 or (op >= 181 and op <= 184) or op == 96 then calls = calls + n end
    end
    return sum, ops, removed, calls
end

emit("")
for _, prefix in ipairs({ "corpus", "game" }) do
    if next(totals[prefix]) then
        local sum, ops, removed, calls = mix(prefix)
        emit("## " .. prefix .. " opcode mix")
        emit("")
        emit(string.format("Total %d dispatches; operand-load share %.1f%%; call discharge %.1f%%",
            sum, pct(removed, sum), pct(calls, sum)))
        emit("")
        emit("| Opcode | Name | Count | Share |")
        emit("|---|---|---:|---:|")
        for i = 1, math.min(20, #ops) do
            local o = ops[i]
            emit(string.format("| %d | %s | %d | %.1f%% |",
                o.op, ID[o.op] or "?", o.n, pct(o.n, sum)))
        end
        emit(string.format("\n**Projected R-window dispatch count: %d (%.2fx fewer; %.2f dispatches/operator at 4.2 today).**",
            sum - removed, sum / (sum - removed),
            4.2 * (sum - removed) / sum))
        emit("")
    end
end

print(table.concat(report, "\n"))

-- Machine-readable weights for the dispatch tree and DAG cover.
local out = { "-- Generated by tools/experiments/dag_profile.lua. Do not edit.",
              "return {" }
for _, prefix in ipairs({ "corpus", "game" }) do
    out[#out + 1] = "  " .. prefix .. " = {"
    local ops = {}
    for op, n in pairs(totals[prefix]) do ops[#ops + 1] = op end
    table.sort(ops)
    for _, op in ipairs(ops) do
        out[#out + 1] = string.format("    [%d] = %d,", op, totals[prefix][op])
    end
    out[#out + 1] = "  },"
end
out[#out + 1] = "}"
local g = assert(io.open("tools/experiments/dag_weights.lua", "wb"))
g:write(table.concat(out, "\n") .. "\n"); g:close()
print("\nwrote tools/experiments/dag_weights.lua")