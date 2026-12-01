--[[
  GoogiVM (custom_loadstring_full.lua)
  Pure-Lua Lua 5.1 compiler and bytecode interpreter.
  Does not use load, loadstring, FFI, debug, io, or os.

  API:
    local custom_loadstring = dofile("custom_loadstring_full.lua")
    local chunk, err = custom_loadstring(source, env, options)

  Supported:
    - while, repeat/until, numeric for, generic for
    - varargs (...), nested functions, closures/upvalues, tail calls
    - table constructors (nested, named/keyed/list fields)
    - multiple assignment and multiple returns
    - method calls/definitions, local function
    - all Lua 5.1 operators and host metamethod semantics
    - syntax and runtime errors with source-line mapping

  Lua 5.1 does not include bitwise operators; expose a library such as
  `bit` through `env` if needed.
]]

local str_find = string.find
local str_match = string.match
local str_sub = string.sub
local str_byte = string.byte
local str_char = string.char
local str_gsub = string.gsub
local tconcat = table.concat
local tostring = tostring
local tonumber = tonumber
local type = type
local error = error
local pcall = pcall
local select = select
local setmetatable = setmetatable
local getfenv = getfenv
local setfenv = setfenv
local getmetatable = getmetatable
local next = next
local ipairs = ipairs
local ipairs_iter = ipairs and select(1, ipairs({}))
local unpack = unpack or table.unpack

local function pack(...)
    return { n = select("#", ...), ... }
end

-- Weak keys AND weak values: a live guest closure keeps its own record alive
-- through its host upvalue, while the registry must not keep a finalizer
-- closure's upvalues reachable during a userdata collection cycle (a
-- weak-key-only table would, and the finalizer would never run).
local closure_info = setmetatable({}, { __mode = "kv" })

-- Special host functions intercepted in CALLD (getfenv, setfenv, error,
-- pcall, xpcall, select). Checked with a single table lookup so ordinary C
-- calls (math.*, string.*, next, ...) skip the six-way branch chain.
local special_native = {}
if getfenv then special_native[getfenv] = 1 end
if setfenv then special_native[setfenv] = 2 end
if error then special_native[error] = 3 end
if pcall then special_native[pcall] = 4 end
if xpcall then special_native[xpcall] = 5 end
if select then special_native[select] = 6 end

-- The host's own global table. Guest `getfenv(0)` must not expose it, but a
-- coroutine whose environment was replaced by debug.setfenv(co, t) is allowed
-- to report that thread-local table.
local host_globals = getfenv and getfenv(0) or nil

-- Reusable records for host -> guest callbacks (table.sort comparators,
-- metamethods, gsub callbacks). Run_closure allocates a trace table, a value
-- stack, a frame list, a frame free list and a root frame on every entry; a
-- callback that runs once per element would otherwise allocate them hundreds
-- of thousands of times.
--
-- They are kept together in one context record: taking five separate pools
-- cost ~190 ns per callback (ten table operations and ten function calls),
-- while one context with the tables pre-attached costs two pool operations
-- plus four field reads. Measured: a host -> guest entry of an empty function
-- went from 500 ns to 345 ns, sort_records -21%.
local pool_ctx = {}
local function new_ctx()
    return { __S = {}, __frames = {}, __free = {}, __cur = {} }
end
-- Trace tables for protected calls: `pcall(guest)` used to allocate one per
-- call, which is pure GC pressure in a loop.
local pool_tr = {}
local function pool_put(pool, t)
    if #pool < 32 then pool[#pool + 1] = t end
end

-- Default execution policy. All limits can be overridden per chunk through
-- the optional third argument to custom_loadstring.
local DEFAULT_LIMITS = {
    maxSourceBytes = 4 * 1024 * 1024,
    maxCodeSlots = 8 * 1024 * 1024,
    maxInstructions = 50 * 1000 * 1000,
    maxCallDepth = 10000,
    maxStack = 1000000,
    maxArgs = 1000,
    maxReturns = 1000,
}

-- Fused ("super") opcodes produced by the post-compile peephole pass.
-- All are >= 52; normal opcodes remain 1..51.
local FOP = {
    MOVLOCAL = 52,
    MOVLOCAL_NOP = 53,
    MOVLOCAL_CELL = 54,
    SETLOCAL_K = 55,
    SETLOCAL_INDEX = 56,
    SETLOCAL_FIELD = 57,

    ADD_RR = 58, ADD_RK = 59,
    SUB_RR = 60, SUB_RK = 61,
    MUL_RR = 62, MUL_RK = 63,
    DIV_RR = 64, DIV_RK = 65,
    MOD_RR = 66, MOD_RK = 67,
    POW_RR = 68, POW_RK = 69,

    EQ_RR = 70, EQ_RK = 71,
    NE_RR = 72, NE_RK = 73,
    LT_RR = 74, LT_RK = 75,
    LE_RR = 76, LE_RK = 77,
    GT_RR = 78, GT_RK = 79,
    GE_RR = 80, GE_RK = 81,

    EQ_K = 82, NE_K = 83, LT_K = 84, LE_K = 85, GT_K = 86, GE_K = 87,
    INDEX_RR = 88, INDEX_RK = 89, FIELD_R = 90,

    SETINDEX_RR = 91, SETINDEX_RK = 92,
    SETFIELD_RV = 93, SETFIELD_RK = 94,

    -- 95-101 were folded into ASSIGN_RR/RK/INDEX (154-156).

    JMPF_LOCAL = 102, JMPNIL_LOCAL = 103,

    -- 104-109 and 120-131 were folded into JMPF_CMP_* (151-153).

    FORLOOP_MOV = 110, FORLOOP_CELL = 111,
    FORLOOP_ADD_RR = 112, FORLOOP_ADD_RK = 113,
    FORLOOP_ADD_INDEX = 114,
    FORLOOP_SETINDEX_RR = 115, FORLOOP_SETINDEX_RK = 116,
    FORLOOP_SUB_RR = 117, FORLOOP_SUB_RK = 118,
    JMPF_MOD_EQ_K = 119,

    TFOR_2 = 132,
    TFOR_1 = 133,
    NEWTABLE_LOCAL = 134,
    SETLIST_R = 135,
    SETLIST_K = 136,
    SETLIST_ADD_RK = 137,
    NEWTABLE_FIELD_R = 138,
    NEWTABLE_FIELD_K = 139,
    NEWTABLE_SETINDEX_R = 140,
    NEWTABLE_LIST3_ADD_RK = 141,
    JMPF_MOD_RR_EQ_K = 142,
    ADD_ASSIGN_BINOP_RR = 143,
    SETLOCAL_BOOL = 144,
    FORLOOP_MOD_RR_EQ_K = 145,
    FORLOOP_NEWTABLE_SETINDEX_R = 146,

    TESTF_CMP_RR = 147, TESTF_CMP_RK = 148,
    TESTT_CMP_RR = 149, TESTT_CMP_RK = 150,
    JMPF_CMP_RR = 151, JMPF_CMP_RK = 152, JMPF_CMP_K = 153,

    -- Compound assignment collapsed to one opcode per shape; the arithmetic
    -- operator travels in the dead slot at C[pc + 4] as the base opcode
    -- number (ADD=13 .. CONCAT=19).
    ASSIGN_RR = 154, ASSIGN_RK = 155, ASSIGN_INDEX = 156,

    -- `a, b = b, a`
    SWAP = 157,

    -- `x = (x + y) % k`, e.g. s = (s + i) % 7
    ASSIGN_MOD_ADD_RK = 158,

    -- `t[x % k] = v`
    SETINDEX_MOD_RK = 159,

    -- `local cell = { v = x }; local f = function() ... end`
    CLOSURE_CELL = 160,

    -- `t[cell.v] = function() ... end` (closure over a boxed loop variable)
    SETINDEX_CLOSURE_CELL = 161,

    -- `for ... do s = s <op> operand end` for ops other than + and -.
    -- The arithmetic kind is stored in the dead slot C[body + 16].
    FORLOOP_ASSIGN_RR = 162, FORLOOP_ASSIGN_RK = 163,

    -- Left-to-right arithmetic chains: `k <op> a`, `<stack> <op> a`, `<stack> <op> k`.
    -- The arithmetic kind (13..19) is stored in the dead slot C[pc + 4].
    PUSH_OP_RK = 164, PUSH_OP_RS = 165, PUSH_OP_KS = 166,

    -- `dest = a <op> b` where the destination is not the left operand.
    -- The arithmetic kind (13..19) is stored in the dead slot C[pc + 4].
    ASSIGN_TO_RR = 167, ASSIGN_TO_RK = 168,

    JMPT_CMP_RR_LT = 169, JMPT_CMP_RR_LE = 170,
    JMPT_CMP_RR_GT = 171, JMPT_CMP_RR_GE = 172,
    JMPT_CMP_RR_EQ = 173, JMPT_CMP_RR_NE = 174,
    JMPT_CMP_RK_LT = 175, JMPT_CMP_RK_LE = 176,
    JMPT_CMP_RK_GT = 177, JMPT_CMP_RK_GE = 178,
    JMPT_CMP_RK_EQ = 179, JMPT_CMP_RK_NE = 180,

    CALL_U_RR2 = 181, CALL_U_RR1 = 182,
    CALL_R_RR2 = 183, CALL_R_RR1 = 184,

    -- `{v, v + k1, v + k2}` built directly into an existing local.
    NEWTABLE_LIST3_RK = 185,
    -- `t[i], t[j] = t[j], t[i]`.
    SWAP_INDEX = 186,

    ADD_RR_ADD_K = 187, MUL_DIV_K = 188,
    ADD_R_ADD_K = 189, DIV_RET = 190,
    -- `env.name.field` pushed as one value (for `math.sqrt`, `string.sub`, ...).
    GETGLOBAL_FIELD = 191,
    -- `PUSH_OP_RS` immediately followed by `ADD`.
    PUSH_OP_RS_ADD = 192,

    -- Generic form: operands are encoded as +reg or -upvalue.
    SETINDEX_MUL3 = 193,
    -- `t[k] = t[k] +/- a * t[k2]`; a is +reg/-upvalue, k2 is +reg/-const.
    SETINDEX_MUL2 = 194,
    -- Numeric for whose body is `t[i] = true` (sieve).
    FORLOOP_SETTRUE = 195,
    -- dest = k * a * b + c (mandelbrot inner loop).
    ASSIGN_MUL3_ADD = 196,
    -- Nil A registers starting at operand 1. Used to drop dead locals so the
    -- host GC cannot see them as roots (the register file outlives a scope).
    CLEARREG = 197,

    -- `t[a + k]` and `dest = c + b * a` on the expression stack.
    INDEX_ADD_RK = 198, MUL_ADD_SETLOCAL = 199,
    -- Indexed comparison followed by JMPF: `t[k] <op> v` / `t[k] <op> k2`.
    INDEX_CMP_JMPF = 200,
    -- `dest = (a - b) + c` (mandelbrot's zr update).
    ASSIGN_SUB_ADD = 201,
    -- `(a + b) <op> k` followed by JMPF, and `t[a][b]`.
    ADD_JMPF_K = 202, INDEX_INDEX_RR = 203,
    -- `dest = c + b * a` immediately followed by the numeric-for back-edge.
    MUL_ADD_SETLOCAL_FORLOOP = 204,
    -- `v[j + k]` pushed immediately before a two-argument upvalue call.
    INDEX_ADD_RK_CALL_U_RR2 = 205,
    -- `acc = acc + v * (a / b)` at the end of a numeric for.
    DIV_MUL_ADD_SETLOCAL_FORLOOP = 206,
    -- `k / x` with the constant folded out of the inlined stack.
    DIV_K = 207,
    DIV_K_MUL_ADD_SETLOCAL_FORLOOP = 208,
    -- `s = (s + i * c) % k`: dest, src, kmod, kmul.
    ASSIGN_MOD_ADD_MUL_RK = 209,
    -- `dest = src * src + k`.
    SETLOCAL_MUL_ADD_K = 210,
    -- `dest = dest + num / (k + den)`: dest, num, den, kadd.
    ASSIGN_ADD_DIV_KPLUS = 211,
    -- Concatenate A stack values at once (A >= 3).
    CONCAT_N = 212,
    -- `t[#t + 1] = <stack value>`.
    APPEND = 213,
    -- `t[k] = t[k] +/- a * b`: t, k, a, b, kind.
    SETINDEX_ADD_MUL_RRR = 214,
    -- `t[i], t[i+1], t[i+2] = k1, k2, k3` (list constructor).
    SETLIST3_K = 215,
    -- `local t = {k1, k2, k3}`.
    NEWTABLE_LIST3_K = 216,
    -- `dest = dest + t[k .. idx]`.
    ASSIGN_ADD_INDEX_CONCAT = 217,
    -- `t[k .. idx] = v`.
    SETINDEX_CONCAT_R = 218,
    -- `dest1 = src1 * src1; dest2 = src2 * src2` and `while t[i] <op> v do i = i +/- k end`.
    SQUARE_PAIR = 219, WHILE_INDEX_CMP_STEP = 220,
    -- `x = x + k; y = y + x` (the common while/repeat body).
    ASSIGN_RK_THEN_RR = 221,
    -- `env.g.field(arg)` and `env.g.field(arg1, arg2)` (1 result).
    CALL_GF_1 = 222, CALL_GF_2 = 223,
    -- `zi = k * zr * zi + ci; zr = zr2 - zi2 + cr` (mandelbrot inner update).
    MANDEL_STEP = 224,
    -- `t[a], t[b] = t[b], t[a]; a = a + k1; b = b - k2` (fannkuch/quicksort).
    SWAP_INDEX_STEP = 225,
    -- `t[k].field` read, `s = s + t[k].field`, 3-argument global-field call,
    -- a global-field call whose argument is already on the stack, a `~= nil`
    -- branch, and direct global-function calls with 1-2 register arguments.
    INDEX_FIELD = 226, ASSIGN_INDEX_FIELD = 227,
    CALL_GF_3 = 228, CALL_GF_S1 = 229,
    JMPNNIL_LOCAL = 230,
    CALL_G_RR1 = 231, CALL_G_RR2 = 232,
    -- `f(<a op b>)` where `f` is an upvalue: the argument's arithmetic is
    -- folded into the call (the recursive `fib` shape).
    CALL_UV_S1 = 233,
    -- `return f(a, b, c)` for an upvalue `f`: the whole tail call, including
    -- the frame switch, in one dispatch.
    TAIL_CALL_UV3 = 234,
    -- `acc = acc + t1[k] * t2[k][j]` plus the numeric-for step (matmul inner
    -- loop), with the intermediate values kept in handler locals.
    ACC_MUL_INDEX2_FORLOOP = 235,
    -- `acc = acc + t1[i][k] * t2[k][j]`, the two-level-index form of the same
    -- inner loop, plus the numeric-for step.
    ACC_INDEX2_INDEX2_FORLOOP = 236,
    -- The nbody distance kernel: three coordinate differences, their squares
    -- and the sum, in one dispatch.
    NBODY_DIST2 = 237,
    -- The nbody velocity update: `v[i] += d * inv` and `v[j] -= d * inv` for
    -- the x, y and z axes, in one dispatch.
    NBODY_UPDATE6 = 238,
    -- `A and B` as one branch: two comparisons with short-circuit, jumping to
    -- the body only when both hold. Kind/length live in the dead slots.
    JMPF_AND2 = 239,
    -- Indexed-store target plumbing: `GETLOCAL t; MOVLOCAL kt,k; SETLOCAL bt`
    -- and `GETLOCAL v; CLEARREG; SETINDEX bt,kt`. Split from the value
    -- expression, so they cover table constructors, calls and arithmetic
    -- alike.
    INDEX_TARGET_PREP = 240,
    INDEX_STORE = 241,
    -- `target = target <op> t[constant]`.
    ASSIGN_INDEX_K = 242,
    -- `GETLOCAL r; CLEARREG; SETLOCAL r`: clear a scope without losing r.
    CLEARREG_KEEP = 243,
    -- `target = target <op> cell` for a captured local.
    ASSIGN_CELL = 244,
    FORLOOP_ADD_CELL = 245,
    ASSIGN_UV = 246,
    FORLOOP_ADD_UV = 247,
    -- `select(k, ...)` answered straight from the vararg table. Reuses the
    -- retired 95 slot so the dispatch tree needs no new top-level branch.
    CALL_SELECT_V = 95,
    -- Push a known callee and record the call register in one dispatch
    -- (`GETLOCAL`/`GETUPVAL`/`GETGLOBAL` + `MARK`), and the float-loop update
    -- `dest = src * k1 + k2` from `MUL_RK` + `PUSH_OP_KS` + `SETLOCAL`.
    PUSH_CALL_FN = 96, ASSIGN_MUL_ADD_K = 97,
    -- `t1[k1] <cmp> t2[k2]`: comparing one field of two records is the shape of
    -- every record comparator (`if a.score ~= b.score then ...`). The branch
    -- form replaces GETLOCAL/FIELD/GETLOCAL/FIELD/cmp/JMPF (six dispatches)
    -- with one; the value form replaces the first five. Both reuse retired
    -- slots so the dispatch tree keeps its shape.
    JMPF_CMP_FIELDS = 98, CMP_FIELDS = 99,
    -- `t[k] = (t[k] or k0) + k1` and its shorter form `t[k] or k0`: the
    -- histogram/accumulator idiom (`freq[w] = (freq[w] or 0) + 1`). The target
    -- staging, the self-read, the `or` test and the default all collapse into
    -- one dispatch; the store target is re-read from the staged registers
    -- exactly as the tail of the original sequence would.
    INDEX_ADD_OR_K = 100, INDEX_OR_K = 101,
    -- `a:m(...)` and `t[k](...)`: the callee lookup plus the call register in
    -- one dispatch. The argument list and CALLD stay as they are, so this
    -- covers computed arguments, multiple returns and tail calls alike.
    METHOD_PREP = 104, CALL_INDEX_PREP = 105,
    -- `self.f = self.f <op> x`: the staging copy, the field read, the
    -- arithmetic and the field write in one dispatch. B is +reg or -constant.
    FIELD_ASSIGN_SELF = 106,
    -- `u = u <op> k` for an upvalue: GETUPVAL + PUSH_OP_KS + SETUPVAL.
    ASSIGN_UV_K = 107,
    -- `t[k] <cmp> r` as one branch: the field-vs-value condition
    -- (`if self.balance >= x then`). Operand is +register or -constant.
    JMPF_CMP_FIELD_R = 108,

}

local run_closure
local active_trace = nil

-- LuaJIT 2.1 can intermittently miscompile the base comparison path inside
-- the large VM function. Keeping comparisons in a tiny, non-JIT function is
-- cheap compared to making the entire interpreter non-JIT.
local function compare_op(op, a, b)
    if op == 23 then
        return a == b
    elseif op == 24 then
        return a ~= b
    elseif op == 25 then
        return a < b
    elseif op == 26 then
        return a <= b
    elseif op == 27 then
        return a > b
    else
        return a >= b
    end
end
if type(jit) == "table" and jit.off then
    jit.off(compare_op)
end

-- Ordered comparisons on two numbers are the overwhelmingly common case inside
-- hot loops. The branch handlers below inline the numeric test (see the
-- `cop == 25` arms) so a loop iteration does not pay for a Lua call into
-- `compare_op`; keep those arms in sync with these helpers. Anything else
-- (strings, metamethods) still goes through compare_op unchanged.
local function cmp_lt(a, b)
    if type(a) == "number" and type(b) == "number" then
        return a < b
    end
    return compare_op(25, a, b)
end

local function cmp_le(a, b)
    if type(a) == "number" and type(b) == "number" then
        return a <= b
    end
    return compare_op(26, a, b)
end

local function cmp_gt(a, b)
    if type(a) == "number" and type(b) == "number" then
        return a > b
    end
    return compare_op(27, a, b)
end

local function cmp_ge(a, b)
    if type(a) == "number" and type(b) == "number" then
        return a >= b
    end
    return compare_op(28, a, b)
end

-- Generic form used by the fused compare+test opcodes, which carry the
-- comparison opcode as a separate operand.
local function cmp_value(op, a, b)
    if op == 23 then
        return a == b
    elseif op == 24 then
        return a ~= b
    elseif op == 25 then
        return cmp_lt(a, b)
    elseif op == 26 then
        return cmp_le(a, b)
    elseif op == 27 then
        return cmp_gt(a, b)
    else
        return cmp_ge(a, b)
    end
end

-- Messages already carrying a sandbox location are prefixed with this byte so
-- nested handlers do not re-prefix them. It is stripped at every boundary the
-- guest or the host can observe.
local LOCATION_MARK = "\1"

-- PUC's luaO_chunkid: turn a chunk name into the string shown in error
-- messages. "@file" is a path, "=name" is verbatim, anything else is source
-- text formatted as [string "first line..."].
local function chunk_id(name, src)
    if type(name) == "string" and name ~= "<string>" then
        local first = str_sub(name, 1, 1)
        if first == "=" then
            return str_sub(name, 2)
        elseif first == "@" then
            local path = str_sub(name, 2)
            if #path > 60 then
                path = "..." .. str_sub(path, #path - 56)
            end
            return path
        end
        src = name
    end
    local text = src or ""
    if text == "" then
        return '[string ""]'
    end
    local nl = str_find(text, "\n", 1, true)
    local line = nl and str_sub(text, 1, nl - 1) or text
    if line == "" then
        return '[string "..."]'
    end
    if nl then
        if #line > 45 then
            line = str_sub(line, 1, 45)
        end
        return '[string "' .. line .. '..."]'
    end
    if #line > 60 then
        line = str_sub(line, 1, 57) .. "..."
    end
    return '[string "' .. line .. '"]'
end

local function sandbox_message(err)
    if type(err) ~= "string" then
        return err
    end
    if str_sub(err, 1, 1) == LOCATION_MARK then
        return str_sub(err, 2)
    end
    -- Drop a host location prefix ("file.lua:12: " or "C:\...\vm.lua:12: ")
    -- without inventing a sandbox location.
    local body = str_match(err, "^.-:%d+: ([^\n]*)")
    return body or err
end

local last_native_fn = nil
local native_name_cache = setmetatable({}, { __mode = "k" })

local function native_name_of(fn, env)
    if type(fn) ~= "function" or type(env) ~= "table" then
        return nil
    end
    local name = native_name_cache[fn]
    if name then
        return name
    end
    for k, v in pairs(env) do
        if v == fn then
            if type(k) == "string" then
                name = k
                break
            end
        elseif type(v) == "table" then
            for k2, v2 in pairs(v) do
                if v2 == fn and type(k2) == "string" then
                    name = k2
                    break
                end
            end
            if name then
                break
            end
        end
    end
    if name then
        native_name_cache[fn] = name
    end
    return name
end

local function append_trace(out, trace)
    local frames = trace.frames
    local fi = trace.fi
    if not frames or not fi then
        return out
    end

    local function frame_line(fr)
        local fl = fr.line
        if not fl then
            local fpc = fr.pc or 1
            fl = fr.p.lines and fr.p.lines[fpc]
        end
        return fl
    end

    local function inline_site(fp, pc)
        local sites = fp.inline_sites
        if sites and pc then
            for i = #sites, 1, -1 do
                local site = sites[i]
                if pc >= site.start and pc <= site.finish then
                    return site
                end
            end
        end
        return nil
    end

    out = out .. "\nstack traceback:"

    -- `error` is a native function, so the native LuaJIT shape starts with
    -- a C frame.  Other runtime errors start at the innermost Lua frame.
    if last_native_fn == error then
        out = out .. "\n\t[C]: in function 'error'"
    end

    for i = fi, 1, -1 do
        local fr = frames[i]
        if fr then
            local fl
            if i == fi and trace[1] then
                fl = fr.p.lines and fr.p.lines[trace[1]]
            end
            fl = fl or frame_line(fr)
            if fl then
                local fp = fr.p
                local src = fp.displayName or fp.sourceName or "<string>"
                local site
                if i == fi and trace[1] then
                    site = inline_site(fp, trace[1])
                end
                if site then
                    local inline_name = site.name
                    if inline_name then
                        out = out .. "\n\t" .. src .. ":" .. fl ..
                            ": in function '" .. inline_name .. "'"
                    else
                        out = out .. "\n\t" .. src .. ":" .. fl ..
                            ": in function <" .. src .. ":" .. fl .. ">"
                    end
                    fl = site.call_line or fl
                end
                local label
                if i == 1 then
                    label = "in main chunk"
                elseif fp.name then
                    label = "in function '" .. fp.name .. "'"
                else
                    label = "in function <" .. src .. ":" .. fl .. ">"
                end
                out = out .. "\n\t" .. src .. ":" .. fl .. ": " .. label
            end
        end
    end
    return out
end

local function format_runtime_error(err, trace, with_trace)
    if type(err) ~= "string" then
        return err
    end
    if str_sub(err, 1, 1) == LOCATION_MARK then
        local out = str_sub(err, 2)
        if with_trace and trace and trace.cur then
            local head = str_match(out, "^([^\n]*):%d+: ")
            out = append_trace(out, trace, head)
        end
        return out
    end
    if not trace or not trace.cur then
        return err
    end
    local p = trace.cur.p
    local pc = trace[1] or 1
    local line = p.lines and p.lines[pc]
    if not line then
        return err
    end

    -- Host errors start with "file.lua:NN: " (possibly a Windows path such as
    -- "C:\mods\vm.lua:1771: ..."). Replace that with the interpreted source
    -- location so host paths never leak into the sandbox.
    local msg = str_match(err, "^.-:%d+: ([^\n]*)") or err

    -- Host argument errors name the dispatcher local `f` (or `?` when the
    -- function was called through pcall); restore the real name if known.
    if last_native_fn and
       (str_find(msg, "to 'f'", 1, true) or str_find(msg, "to '?'", 1, true)) then
        local name = native_name_of(last_native_fn, trace.cur.env)
        if name then
            msg = str_gsub(msg, "to 'f'", "to '" .. name .. "'", 1)
            msg = str_gsub(msg, "to '%?'", "to '" .. name .. "'", 1)
        end
    end

    -- Calling a non-function reports the dispatcher's local `f`. Recover the
    -- callee's source name from the call site annotation.
    local bad = str_match(msg, "^attempt to call local 'f' %((.-)%)$")
    if bad then
        local cp = trace.cur.p
        local pc0 = trace[1] or trace.cur.pc
        local nm = cp.callnames and cp.callnames[pc0]
        if nm then
            local nw = (cp.callnamewhat and cp.callnamewhat[pc0]) or "local"
            msg = "attempt to call " .. nw .. " '" .. nm .. "' (" .. bad .. ")"
        end
    end

    -- Indexing a non-table reports the dispatcher's temporary (`t`, `g`, ...).
    -- Use the base expression name recorded at the FIELD/INDEX/SELF site.
    local badidx = str_match(msg, "^attempt to index local '[%a_]+' %((.-)%)$")
    if badidx then
        local cp = trace.cur.p
        local pc0 = trace[1] or trace.cur.pc
        local nm = cp.indexnames and cp.indexnames[pc0]
        if nm then
            local nw = (cp.indexwhat and cp.indexwhat[pc0]) or "local"
            msg = "attempt to index " .. nw .. " '" .. nm .. "' (" .. badidx .. ")"
        end
    end

    -- Arithmetic errors name the VM's host temporaries (`a`/`b`, `x`/`y`, or
    -- the stack slot `?`). Recover the guest operand name from the annotation
    -- recorded by the compiler: a/x are the left operand, b/y the right one.
    local arith_local = str_match(msg, "^attempt to perform arithmetic on local '([%a_]+)' %((.-)%)$")
    local arith_field = str_match(msg, "^attempt to perform arithmetic on field '%?' %((.-)%)$")
    if arith_local or arith_field then
        local renamed = false
        local cp = trace.cur.p
        local pc0 = trace[1] or trace.cur.pc
        local an = cp.opnames and cp.opnames[pc0]
        if an then
            local ln, lw, rn, rw = an[1], an[2], an[3], an[4]
            -- ASSIGN_RK_THEN_RR keeps a second name quad for its second
            -- assignment, whose operands the host reports as x/y.
            if an[5] and (arith_local == "x" or arith_local == "y") then
                ln, lw, rn, rw = an[5], an[6], an[7], an[8]
            end
            local pick_name, pick_what
            if arith_local == "b" or arith_local == "y" then
                pick_name, pick_what = rn, rw
            else
                pick_name, pick_what = ln, lw
                if not pick_name then
                    pick_name, pick_what = rn, rw
                end
            end
            if pick_name then
                local val = arith_field or msg:match("%((.-)%)$")
                msg = "attempt to perform arithmetic on " ..
                      (pick_what or "local") .. " '" .. pick_name ..
                      "' (" .. val .. ")"
                renamed = true
            end
        end
        -- No guest operand name was recorded (for example the operand is a
        -- call result). The host's `a`/`b`/`x`/`y` are VM locals, so drop the
        -- bogus name and keep the value description PUC would print.
        if not renamed and
           (arith_local == "a" or arith_local == "b" or
            arith_local == "x" or arith_local == "y") then
            local val = msg:match("%((.-)%)$")
            if val then
                msg = "attempt to perform arithmetic on " .. val
            end
        end
    end

    local out = (p.displayName or p.sourceName or "<string>") .. ":" .. line .. ": " .. msg

    if with_trace ~= false then
        out = append_trace(out, trace, (p.displayName or p.sourceName or "<string>") .. ":" .. line)
    end
    return out
end

local function sandbox_error(err, trace, with_trace)
    local formatted = format_runtime_error(err, trace, with_trace)
    if formatted ~= err then
        return formatted
    end
    return sandbox_message(err)
end

-- Forward declarations: defined after get_closure_env/set_closure_env below.
local sandbox_getfenv, sandbox_setfenv

-- Kept outside run_closure so the dispatch loop stays small enough for the
-- LuaJIT trace compiler.
local function protected_call(is_xpcall, target, handler, tr, outer_trace,
                              S, fpos, top, caller_env, frames, fi)
    local target_info = closure_info[target]
    local te = target_info and tr or outer_trace
    local rs

    -- getfenv/setfenv must never reach the host implementation: the host would
    -- happily return a native function's environment, which is the host _G.
    local guarded, new_e
    if getfenv and target == getfenv then
        guarded = function(a)
            return sandbox_getfenv(a, caller_env, frames, fi)
        end
    elseif setfenv and target == setfenv then
        guarded = function(a, b)
            local r
            r, new_e = sandbox_setfenv(a, b, frames, fi)
            return r
        end
    end
    if guarded then
        -- pcall(target, ...) stores args from fpos+2; xpcall(target, handler, ...)
        -- shifts them by the handler slot.
        local first = is_xpcall and (fpos + 3) or (fpos + 2)
        local nargs = top - first + 1
        local a1, a2 = S[first], S[first + 1]
        if is_xpcall then
            local function finish(err)
                local msg = sandbox_error(err, te, false)
                if handler == nil then
                    return msg
                end
                if closure_info[handler] then
                    return run_closure(handler, {}, msg)
                end
                return handler(msg)
            end
            -- PUC Lua 5.1 xpcall(f, err) does not forward extra arguments.
            local function call_guarded()
                if nargs < 1 then return guarded()
                elseif nargs == 1 then return guarded(a1)
                else return guarded(a1, a2) end
            end
            rs = pack(xpcall(call_guarded, finish))
        else
            if nargs < 1 then
                rs = pack(pcall(guarded))
            elseif nargs == 1 then
                rs = pack(pcall(guarded, S[first]))
            else
                rs = pack(pcall(guarded, S[first], S[first + 1]))
            end
            if not rs[1] then
                rs[2] = sandbox_error(rs[2], te, false)
            end
        end
        rs.new_e = new_e
        return rs
    end

    if not is_xpcall then
        if target_info then
            local prev_active = active_trace
            local na = top - (fpos + 2) + 1
            if na == 0 then
                rs = pack(pcall(run_closure, target, tr))
            elseif na == 1 then
                rs = pack(pcall(run_closure, target, tr, S[fpos + 2]))
            elseif na == 2 then
                rs = pack(pcall(run_closure, target, tr,
                              S[fpos + 2], S[fpos + 3]))
            else
                rs = pack(pcall(run_closure, target, tr,
                                unpack(S, fpos + 2, top)))
            end
            active_trace = prev_active
        else
            last_native_fn = target
            rs = pack(pcall(target, unpack(S, fpos + 2, top)))
        end
        if not rs[1] then
            rs[2] = sandbox_error(rs[2], te, false)
        end
        return rs
    end

    local args = { n = 0 }
    local n = 0
    for j = fpos + 3, top do
        n = n + 1
        args[n] = S[j]
    end
    args.n = n

    local function finish(err)
        local msg = sandbox_error(err, te, false)
        if handler == nil then
            return msg
        end
        if closure_info[handler] then
            return run_closure(handler, {}, msg)
        end
        return handler(msg)
    end

    if target_info then
        local prev_active = active_trace
        rs = pack(xpcall(function()
            return run_closure(target, tr, unpack(args, 1, n))
        end, finish))
        active_trace = prev_active
    else
        last_native_fn = target
        rs = pack(xpcall(function()
            return target(unpack(args, 1, n))
        end, finish))
    end
    return rs
end

local function make_closure(proto, upvals, fenv, set_native_env)
    local info
    local function closure(...)
        if info[4] then
            return run_closure(closure, nil, ...)
        end
        local trace = {}
        local prev_active = active_trace
        local result = pack(pcall(run_closure, closure, trace, ...))
        active_trace = prev_active
        if result[1] then
            return unpack(result, 2, result.n)
        end
        error(sandbox_error(result[2], trace, true), 0)
    end
    local env = fenv or proto.env
    local native_env = false
    -- Only the root chunk needs a native Lua fenv for host getfenv/setfenv.
    -- Nested closures resolve getfenv/setfenv through closure_info instead.
    if set_native_env and setfenv then
        native_env = pcall(setfenv, closure, env)
    end
    info = upvals
    info[1] = proto
    info[2] = env
    info[3] = native_env
    info[4] = not set_native_env
    closure_info[closure] = info
    return closure
end

local function get_closure_env(fn)
    local info = closure_info[fn]
    if not info then
        return nil
    end
    if info[3] and getfenv then
        return getfenv(fn)
    end
    return info[2]
end

local function set_closure_env(fn, newenv)
    local info = closure_info[fn]
    if not info then
        return false
    end
    info[2] = newenv
    if info[3] and setfenv then
        info[3] = pcall(setfenv, fn, newenv)
    end
    return true
end

-- Sandbox-safe getfenv/setfenv. Both the CALLD special case and guest
-- pcall/xpcall route through these, so a native function environment (the
-- host _G) can never be reached from interpreted code.
sandbox_getfenv = function(arg, caller_env, frames, fi)
    if arg == nil then
        arg = 1
    end
    if type(arg) == "number" then
        if arg == 0 then
            if getfenv then
                local tenv = getfenv(0)
                if host_globals and tenv ~= host_globals then
                    return tenv
                end
            end
            if frames and frames.root_env then
                return frames.root_env
            end
            local root = frames and frames[1]
            return root and root.env or caller_env
        end
        if arg < 0 then
            error("bad argument #1 to 'getfenv' (invalid level)", 0)
        end
        local idx = fi - arg + 1
        if idx < 1 then
            error("bad argument #1 to 'getfenv' (invalid level)", 0)
        end
        return frames[idx].env
    elseif type(arg) == "function" then
        if closure_info[arg] then
            return get_closure_env(arg)
        end
        error("getfenv: native function environments are disabled", 0)
    end
    error("bad argument #1 to 'getfenv' (number or function expected)", 0)
end

sandbox_setfenv = function(target, newenv, frames, fi)
    if type(newenv) ~= "table" then
        error("bad argument #2 to 'setfenv' (table expected)", 0)
    end
    if type(target) == "number" then
        if target == 0 then
            -- Level 0 is the running thread's global environment: chunks
            -- loaded afterwards (without an explicit env) inherit it.
            if frames then
                frames.root_env = newenv
            end
            return nil, nil
        end
        if target < 0 then
            error("invalid level", 0)
        end
        local idx = fi - target + 1
        if idx < 1 then
            error("invalid level", 0)
        end
        local fr = frames[idx]
        set_closure_env(fr.cl, newenv)
        local new_e
        for j = 1, fi do
            if frames[j].cl == fr.cl then
                frames[j].env = newenv
                if j == fi then
                    new_e = newenv
                end
            end
        end
        return fr.cl, new_e
    elseif type(target) == "function" then
        if closure_info[target] then
            set_closure_env(target, newenv)
            local new_e
            for j = 1, fi do
                if frames[j].cl == target then
                    frames[j].env = newenv
                    if j == fi then
                        new_e = newenv
                    end
                end
            end
            return target, new_e
        end
        error("setfenv: native function environments are disabled", 0)
    end
    error("bad argument #1 to 'setfenv' (number or function expected)", 0)
end

-- The dispatch tree below compares raw opcode numbers. Adding an opcode means
-- extending exactly one leaf of that tree; keep the leaves at no more than five
-- exact tests so a hot instruction stays a few comparisons away.

run_closure = function(fn, trace, ...)
    -- Pool the per-VM tables even when the caller supplies a trace table.
    -- A protected call (`pcall(guest)`) re-enters here with its own trace, and
    -- the old `trace == nil` test made every such call allocate a fresh
    -- stack/frame set: error_paths ran 16% faster once that was gone.
    local pooled = true
    local ctx
    local nctx = #pool_ctx
    if nctx > 0 then
        ctx = pool_ctx[nctx]
        pool_ctx[nctx] = nil
    else
        ctx = new_ctx()
    end
    if trace == nil then
        trace = ctx
    else
        trace = trace or {}
    end
    local prev_trace = active_trace
    active_trace = trace
    local CELL, NOP = 8, 50

    local info = closure_info[fn]
    local p = info[1]
    local limits = info[1].limits or {}
    local maxInstructions = limits.maxInstructions
    local instructionBudget = maxInstructions
    if instructionBudget == math.huge then instructionBudget = nil end
    local args
    local a1, a2, a3, a4, a5, a6, a7, a8
    local fast_args = pooled and p.numparams <= 8
    local nargs
    if fast_args then
        nargs = select("#", ...)
        if nargs > 8 then fast_args = false end
    end
    if fast_args then
        a1, a2, a3, a4, a5, a6, a7, a8 = ...
    else
        args = pack(...)
        nargs = args.n
    end
    if limits.maxArgs and nargs > limits.maxArgs then
        error("too many arguments", 0)
    end

    local S = ctx.__S
    local top = 0
    local frames = ctx.__frames
    local fi = 1
    local free_frames = ctx.__free
    local free_frame_count = #free_frames

    -- `base` is the frame pointer minus one: register r lives at
    -- `S[base + r]`, so no operand access pays an extra `- 1` (one LuaJIT
    -- SUBVN per register operand). Frame records still store the real frame
    -- pointer in `base`/`frame.base`.
    local base = 0
    local maxreg = p.maxreg
    local va = nil

    if p.isvararg then
        local nv = nargs - p.numparams
        if nv > 0 then
            va = { n = nv }
            if fast_args then
                for i = 1, nv do va[i] = select(p.numparams + i, ...) end
            else
                for i = 1, nv do va[i] = args[p.numparams + i] end
            end
        end
    end

    if fast_args then
        local np = p.numparams
        if np >= 1 then S[1] = a1 end
        if np >= 2 then S[2] = a2 end
        if np >= 3 then S[3] = a3 end
        if np >= 4 then S[4] = a4 end
        if np >= 5 then S[5] = a5 end
        if np >= 6 then S[6] = a6 end
        if np >= 7 then S[7] = a7 end
        if np >= 8 then S[8] = a8 end
    else
        for i = 1, p.numparams do
            S[i] = args[i]
        end
    end
    for i = p.numparams + 1, maxreg do
        S[i] = nil
    end
    if p.vararg_arg then
        S[p.vararg_arg] = va or { n = 0 }
    end
    top = maxreg
    if limits.maxStack and top > limits.maxStack then
        error("stack limit exceeded", 0)
    end

    local cenv = info[2]
    if info[3] and getfenv then
        cenv = getfenv(fn)
    end

    local cur
    if pooled then
        cur = ctx.__cur
        cur.p = p
        cur.ups = info
        cur.base = base + 1
        cur.pc = 1
        cur.ret_sp = 0
        cur.wanted = -1
        cur.va = va
        cur.env = cenv
        cur.cl = fn
        cur.line = nil
    else
        cur = {
            p = p, ups = info, base = base + 1, pc = 1,
            ret_sp = 0, wanted = -1, va = va, env = cenv, cl = fn,
            line = nil,
        }
    end
    frames[1] = cur
    frames.root_env = cenv
    trace.p = p
    trace.cur = cur
    trace.frames = frames
    trace.fi = fi
    trace[1] = 1

    local C = p.code
    local K = p.consts
    local U = info
    local e = cenv
    local pc = p.entry or 1

    while true do
        if instructionBudget then
            instructionBudget = instructionBudget - 1
            if instructionBudget == 0 then
                error("instruction limit exceeded", 0)
            end
        end

        trace[1] = pc
        local op = C[pc]

        if op >= 52 then
            -- Fast-path ordering for the hottest fused opcodes.

            -- Balanced dispatch tree (generated): ~5 compares instead of ~90.
            if op < 140 then
                if op < 83 then
                    if op < 67 then
                        if op < 59 then
                            if op < 55 then
                                if op == 52 then
                                    S[base + C[pc + 1]] = S[base + C[pc + 2]]
                                    pc = pc + 8
                                elseif op == 53 then
                                    S[base + C[pc + 1]] = S[base + C[pc + 2]]
                                    pc = pc + 12
                                elseif op == 54 then
                                    S[base + C[pc + 1]] =
                                        { v = S[base + C[pc + 2]] }
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 55 then
                                    S[base + C[pc + 1]] = K[C[pc + 2]]
                                    pc = pc + 8
                                elseif op == 56 then
                                    local dest = base + C[pc + 1]
                                    local t = S[base + C[pc + 2]]
                                    local k = S[base + C[pc + 3]]
                                    S[dest] = t[k]
                                    pc = pc + 16
                                elseif op == 57 then
                                    local dest = base + C[pc + 1]
                                    local t = S[base + C[pc + 2]]
                                    S[dest] = t[K[C[pc + 3]]]
                                    pc = pc + 12
                                elseif op == 58 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] + S[base + C[pc + 2]]
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 62 then
                                if op == 59 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] + K[C[pc + 2]]
                                    pc = pc + 12
                                elseif op == 60 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] - S[base + C[pc + 2]]
                                    pc = pc + 12
                                elseif op == 61 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] - K[C[pc + 2]]
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 64 then
                                    if op == 62 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] * S[base + C[pc + 2]]
                                        pc = pc + 12
                                    elseif op == 63 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] * K[C[pc + 2]]
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 64 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] / S[base + C[pc + 2]]
                                        pc = pc + 12
                                    elseif op == 65 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] / K[C[pc + 2]]
                                        pc = pc + 12
                                    elseif op == 66 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] % S[base + C[pc + 2]]
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    else
                        if op < 74 then
                            if op < 70 then
                                if op == 67 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] % K[C[pc + 2]]
                                    pc = pc + 12
                                elseif op == 68 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] ^ S[base + C[pc + 2]]
                                    pc = pc + 12
                                elseif op == 69 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] ^ K[C[pc + 2]]
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 70 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] == S[base + C[pc + 2]])
                                    pc = pc + 12
                                elseif op == 71 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] == K[C[pc + 2]])
                                    pc = pc + 12
                                elseif op == 72 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] ~= S[base + C[pc + 2]])
                                    pc = pc + 12
                                elseif op == 73 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] ~= K[C[pc + 2]])
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 78 then
                                if op == 74 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] < S[base + C[pc + 2]])
                                    pc = pc + 12
                                elseif op == 75 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] < K[C[pc + 2]])
                                    pc = pc + 12
                                elseif op == 76 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] <= S[base + C[pc + 2]])
                                    pc = pc + 12
                                elseif op == 77 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] <= K[C[pc + 2]])
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 80 then
                                    if op == 78 then
                                        top = top + 1
                                        S[top] = (S[base + C[pc + 1]] > S[base + C[pc + 2]])
                                        pc = pc + 12
                                    elseif op == 79 then
                                        top = top + 1
                                        S[top] = (S[base + C[pc + 1]] > K[C[pc + 2]])
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 80 then
                                        top = top + 1
                                        S[top] = (S[base + C[pc + 1]] >= S[base + C[pc + 2]])
                                        pc = pc + 12
                                    elseif op == 81 then
                                        top = top + 1
                                        S[top] = (S[base + C[pc + 1]] >= K[C[pc + 2]])
                                        pc = pc + 12
                                    elseif op == 82 then
                                        S[top] = (S[top] == K[C[pc + 1]])
                                        pc = pc + 8
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    end
                else
                    if op < 111 then
                        if op < 90 then
                            if op < 86 then
                                if op == 83 then
                                    S[top] = (S[top] ~= K[C[pc + 1]])
                                    pc = pc + 8
                                elseif op == 84 then
                                    S[top] = (S[top] < K[C[pc + 1]])
                                    pc = pc + 8
                                elseif op == 85 then
                                    S[top] = (S[top] <= K[C[pc + 1]])
                                    pc = pc + 8
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 86 then
                                    S[top] = (S[top] > K[C[pc + 1]])
                                    pc = pc + 8
                                elseif op == 87 then
                                    S[top] = (S[top] >= K[C[pc + 1]])
                                    pc = pc + 8
                                elseif op == 88 then
                                    local t = S[base + C[pc + 1]]
                                    local k = S[base + C[pc + 2]]
                                    top = top + 1
                                    S[top] = t[k]
                                    pc = pc + 12
                                elseif op == 89 then
                                    local t = S[base + C[pc + 1]]
                                    top = top + 1
                                    S[top] = t[K[C[pc + 2]]]
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 93 then
                                if op == 90 then
                                    local t = S[base + C[pc + 1]]
                                    top = top + 1
                                    S[top] = t[K[C[pc + 2]]]
                                    pc = pc + 8
                                elseif op == 91 then
                                    local t = S[base + C[pc + 1]]
                                    local k = S[base + C[pc + 2]]
                                    t[k] = S[base + C[pc + 3]]
                                    pc = pc + 24
                                elseif op == 92 then
                                    local t = S[base + C[pc + 1]]
                                    local k = S[base + C[pc + 2]]
                                    t[k] = K[C[pc + 3]]
                                    pc = pc + 24
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 102 then
                                    if op == 93 then
                                        local t = S[base + C[pc + 1]]
                                        t[K[C[pc + 2]]] = S[base + C[pc + 3]]
                                        pc = pc + 16
                                    elseif op == 94 then
                                        local t = S[base + C[pc + 1]]
                                        t[K[C[pc + 2]]] = K[C[pc + 3]]
                                        pc = pc + 16
                                    elseif op == 95 then
                                        -- `select(k, ...)`: answer from the
                                        -- vararg table instead of expanding
                                        -- every argument onto the stack.
                                        local f = e[K[C[pc + 1]]]
                                        local kd = C[pc + 2]
                                        local k = (kd > 0) and S[base + kd] or K[-kd]
                                        local nres = C[pc + 3]
                                        local nv = va and va.n or 0
                                        if select and f == select then
                                            if k == "#" then
                                                if nres ~= 0 then
                                                    top = top + 1
                                                    S[top] = nv
                                                    for j = 2, nres do
                                                        top = top + 1
                                                        S[top] = nil
                                                    end
                                                end
                                            else
                                                local idx
                                                if type(k) == "number" then
                                                    local kk = (k < 0) and math.ceil(k) or math.floor(k)
                                                    if kk < 0 then idx = nv + kk + 1 else idx = kk end
                                                else
                                                    last_native_fn = f
                                                    error("bad argument #1 to 'select' (number expected, got " ..
                                                        type(k) .. ")", 0)
                                                end
                                                if idx < 1 then
                                                    last_native_fn = f
                                                    error("bad argument #1 to 'select' (index out of range)", 0)
                                                end
                                                if nres ~= 0 then
                                                    local count = nv - idx + 1
                                                    if count < 0 then count = 0 end
                                                    local want = nres
                                                    if nres < 0 then want = count end
                                                    for j = 1, want do
                                                        top = top + 1
                                                        if j <= count then
                                                            S[top] = va[idx + j - 1]
                                                        else
                                                            S[top] = nil
                                                        end
                                                    end
                                                end
                                            end
                                            pc = pc + 20
                                        else
                                            -- Not the host `select`: rebuild the
                                            -- original MARK/VARARG/CALLD stack.
                                            top = top + 1
                                            S[top] = f
                                            S[base + C[pc + 5]] = top
                                            top = top + 1
                                            S[top] = k
                                            for j = 1, nv do
                                                top = top + 1
                                                S[top] = va[j]
                                            end
                                            pc = pc + 16
                                        end
                                    elseif op == 96 then
                                        -- Push a known callee and record the
                                        -- call register, replacing
                                        -- GETLOCAL/GETUPVAL/GETGLOBAL + MARK.
                                        local kind = C[pc + 1]
                                        local f
                                        if kind == 1 then
                                            f = S[base + C[pc + 2]]
                                        elseif kind == 2 then
                                            f = U[C[pc + 2] + 4].v
                                        else
                                            f = e[K[C[pc + 2]]]
                                        end
                                        top = top + 1
                                        S[top] = f
                                        S[base + C[pc + 3]] = top
                                        pc = pc + 8
                                    elseif op == 97 then
                                        -- dest = src * k1 + k2 (float update).
                                        local src = base + C[pc + 2]
                                        S[base + C[pc + 1]] =
                                            S[src] * K[C[pc + 3]] + K[C[pc + 4]]
                                        pc = pc + 24
                                    elseif op == 98 then
                                        -- `t1[k1] <cmp> t2[k2]`, branch form.
                                        local a = S[base + C[pc + 1]]
                                        local b = S[base + C[pc + 4]]
                                        local va = a[K[C[pc + 2]]]
                                        local vb = b[K[C[pc + 5]]]
                                        local cop = C[pc + 6]
                                        local v
                                        if cop == 25 then if type(va) == "number" and type(vb) == "number" then v = va < vb else v = compare_op(25, va, vb) end
                                        elseif cop == 26 then if type(va) == "number" and type(vb) == "number" then v = va <= vb else v = compare_op(26, va, vb) end
                                        elseif cop == 27 then if type(va) == "number" and type(vb) == "number" then v = va > vb else v = compare_op(27, va, vb) end
                                        elseif cop == 28 then if type(va) == "number" and type(vb) == "number" then v = va >= vb else v = compare_op(28, va, vb) end
                                        elseif cop == 23 then v = va == vb
                                        else v = va ~= vb end
                                        if not v then
                                            pc = C[pc + 3]
                                        else
                                            pc = pc + 24
                                        end
                                    elseif op == 99 then
                                        -- `t1[k1] <cmp> t2[k2]`, value form.
                                        local a = S[base + C[pc + 1]]
                                        local b = S[base + C[pc + 4]]
                                        local va = a[K[C[pc + 2]]]
                                        local vb = b[K[C[pc + 5]]]
                                        local cop = C[pc + 6]
                                        local v
                                        if cop == 25 then if type(va) == "number" and type(vb) == "number" then v = va < vb else v = compare_op(25, va, vb) end
                                        elseif cop == 26 then if type(va) == "number" and type(vb) == "number" then v = va <= vb else v = compare_op(26, va, vb) end
                                        elseif cop == 27 then if type(va) == "number" and type(vb) == "number" then v = va > vb else v = compare_op(27, va, vb) end
                                        elseif cop == 28 then if type(va) == "number" and type(vb) == "number" then v = va >= vb else v = compare_op(28, va, vb) end
                                        elseif cop == 23 then v = va == vb
                                        else v = va ~= vb end
                                        top = top + 1
                                        S[top] = v
                                        pc = pc + 20
                                    elseif op == 100 then
                                        -- `t[k] = (t[k] or k0) + k1`
                                        local t = S[base + C[pc + 1]]
                                        S[base + C[pc + 3]] =
                                            S[base + C[pc + 2]]
                                        S[base + C[pc + 4]] = t
                                        local tt = S[base + C[pc + 4]]
                                        local kk = S[base + C[pc + 3]]
                                        local old = tt[kk]
                                        if not old then old = K[C[pc + 5]] end
                                        tt[kk] = old + K[C[pc + 6]]
                                        pc = pc + 48
                                    elseif op == 101 then
                                        -- `t[k] or k0`, staged for a store
                                        local t = S[base + C[pc + 1]]
                                        S[base + C[pc + 3]] =
                                            S[base + C[pc + 2]]
                                        S[base + C[pc + 4]] = t
                                        local tt = S[base + C[pc + 1]]
                                        local kk = S[base + C[pc + 2]]
                                        local v = tt[kk]
                                        if not v then v = K[C[pc + 5]] end
                                        top = top + 1
                                        S[top] = v
                                        pc = pc + 36
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 102 then
                                        if not S[base + C[pc + 1]] then
                                            pc = C[pc + 2]
                                        else
                                            pc = pc + 8
                                        end
                                    elseif op == 103 then
                                        if S[base + C[pc + 1]] == nil then
                                            pc = C[pc + 2]
                                        else
                                            pc = pc + (C[pc + 3] > 0 and C[pc + 3] or 8)
                                        end
                                    elseif op == 110 then
                                        local r = base + C[pc + 1]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 2]] = idx
                                            pc = C[pc + 3]
                                        else
                                            pc = pc + 4
                                        end
                                    elseif op == 104 then
                                        -- `a:m(...)`: push the method and the
                                        -- receiver, then record the call slot.
                                        local t = S[base + C[pc + 1]]
                                        top = top + 1
                                        S[top] = t[K[C[pc + 2]]]
                                        top = top + 1
                                        S[top] = t
                                        S[base + C[pc + 3]] = top - 1
                                        pc = pc + 12
                                    elseif op == 105 then
                                        -- `t[k](...)`: push t[k] and record the
                                        -- call slot. B is +reg or -constant.
                                        local t = S[base + C[pc + 1]]
                                        local kd = C[pc + 2]
                                        local k = (kd > 0) and S[base + kd]
                                                     or K[-kd]
                                        top = top + 1
                                        S[top] = t[k]
                                        S[base + C[pc + 3]] = top
                                        pc = pc + 16
                                    elseif op == 106 then
                                        -- `self.f = self.f <op> x`
                                        local t = S[base + C[pc + 1]]
                                        local k = K[C[pc + 2]]
                                        local v = t[k]
                                        local od = C[pc + 3]
                                        local y = (od > 0) and S[base + od]
                                                    or K[-od]
                                        local kind = C[pc + 4]
                                        if kind == 13 then v = v + y
                                        elseif kind == 14 then v = v - y
                                        elseif kind == 15 then v = v * y
                                        elseif kind == 16 then v = v / y
                                        elseif kind == 17 then v = v % y
                                        elseif kind == 18 then v = v ^ y
                                        else v = v .. y end
                                        t[k] = v
                                        pc = pc + 28
                                    elseif op == 107 then
                                        -- `u = u <op> k` for an upvalue
                                        local u = U[C[pc + 1] + 4]
                                        local v = u.v
                                        local kind = C[pc + 4]
                                        if kind == 13 then v = v + K[C[pc + 2]]
                                        elseif kind == 14 then v = v - K[C[pc + 2]]
                                        elseif kind == 15 then v = v * K[C[pc + 2]]
                                        elseif kind == 16 then v = v / K[C[pc + 2]]
                                        elseif kind == 17 then v = v % K[C[pc + 2]]
                                        elseif kind == 18 then v = v ^ K[C[pc + 2]]
                                        else v = v .. K[C[pc + 2]] end
                                        u.v = v
                                        pc = pc + 16
                                    elseif op == 108 then
                                        -- `t[k] <cmp> r`, branch form
                                        local t = S[base + C[pc + 1]]
                                        local a = t[K[C[pc + 2]]]
                                        local od = C[pc + 4]
                                        local b = (od > 0) and S[base + od]
                                                    or K[-od]
                                        local cop = C[pc + 5]
                                        local v
                                        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                        elseif cop == 23 then v = a == b
                                        else v = a ~= b end
                                        if not v then
                                            pc = C[pc + 3]
                                        else
                                            pc = pc + 20
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    else
                        if op < 119 then
                            if op < 114 then
                                if op == 111 then
                                    local r = base + C[pc + 1]
                                    local step = S[r + 2]
                                    local limit = S[r + 1]
                                    local idx = S[r] + step
                                    if (step > 0 and idx <= limit) or
                                       (step < 0 and idx >= limit) then
                                        S[r] = idx
                                        S[base + C[pc + 2]] = { v = idx }
                                        pc = C[pc + 3]
                                    else
                                        pc = pc + 4
                                    end
                                elseif op == 112 then
                                    local r = base + C[pc + 1]
                                    local step = S[r + 2]
                                    local limit = S[r + 1]
                                    local idx = S[r] + step
                                    if (step > 0 and idx <= limit) or
                                       (step < 0 and idx >= limit) then
                                        S[r] = idx
                                        S[base + C[pc + 2]] = idx
                                        local b = C[pc + 3]
                                        trace[1] = b
                                        local a = base + C[b + 1]
                                        local b2 = base + C[b + 2]
                                        S[a] = S[a] + S[b2]
                                        local nxt = b + 16
                                        if nxt ~= pc then pc = nxt end
                                    else
                                        pc = pc + 4
                                    end
                                elseif op == 113 then
                                    local r = base + C[pc + 1]
                                    local step = S[r + 2]
                                    local limit = S[r + 1]
                                    local idx = S[r] + step
                                    if (step > 0 and idx <= limit) or
                                       (step < 0 and idx >= limit) then
                                        S[r] = idx
                                        S[base + C[pc + 2]] = idx
                                        local b = C[pc + 3]
                                        trace[1] = b
                                        local a = base + C[b + 1]
                                        S[a] = S[a] + K[C[b + 2]]
                                        local nxt = b + 16
                                        if nxt ~= pc then pc = nxt end
                                    else
                                        pc = pc + 4
                                    end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 116 then
                                    if op == 114 then
                                        local r = base + C[pc + 1]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 2]] = idx
                                            local b = C[pc + 3]
                                            trace[1] = b
                                            local a = base + C[b + 1]
                                            local t = S[base + C[b + 2]]
                                            local k = S[base + C[b + 3]]
                                            S[a] = S[a] + t[k]
                                            local nxt = b + 24
                                            if nxt ~= pc then pc = nxt end
                                        else
                                            pc = pc + 4
                                        end
                                    elseif op == 115 then
                                        local r = base + C[pc + 1]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 2]] = idx
                                            local b = C[pc + 3]
                                            trace[1] = b
                                            local t = S[base + C[b + 1]]
                                            local k = S[base + C[b + 2]]
                                            t[k] = S[base + C[b + 3]]
                                            local nxt = b + 24
                                            if nxt ~= pc then pc = nxt end
                                        else
                                            pc = pc + 4
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 116 then
                                        local r = base + C[pc + 1]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 2]] = idx
                                            local b = C[pc + 3]
                                            trace[1] = b
                                            local t = S[base + C[b + 1]]
                                            local k = S[base + C[b + 2]]
                                            t[k] = K[C[b + 3]]
                                            local nxt = b + 24
                                            if nxt ~= pc then pc = nxt end
                                        else
                                            pc = pc + 4
                                        end
                                    elseif op == 117 then
                                        local r = base + C[pc + 1]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 2]] = idx
                                            local b = C[pc + 3]
                                            trace[1] = b
                                            local a = base + C[b + 1]
                                            local b2 = base + C[b + 2]
                                            S[a] = S[a] - S[b2]
                                            local nxt = b + 16
                                            if nxt ~= pc then pc = nxt end
                                        else
                                            pc = pc + 4
                                        end
                                    elseif op == 118 then
                                        local r = base + C[pc + 1]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 2]] = idx
                                            local b = C[pc + 3]
                                            trace[1] = b
                                            local a = base + C[b + 1]
                                            S[a] = S[a] - K[C[b + 2]]
                                            local nxt = b + 16
                                            if nxt ~= pc then pc = nxt end
                                        else
                                            pc = pc + 4
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        else
                            if op < 135 then
                                if op == 119 then
                                    local v = S[base + C[pc + 1]] % K[C[pc + 2]]
                                    if v == K[C[pc + 3]] then
                                        pc = pc + 24
                                    else
                                        pc = C[pc + 14]
                                    end
                                elseif op == 132 then
                                    local r = base + C[pc + 1]
                                    local f = S[r]
                                    if f == ipairs_iter then
                                        local idx = S[r + 2] + 1
                                        local val = S[r + 1][idx]
                                        if val ~= nil then
                                            S[r + 2] = idx
                                            if C[pc + 2] == 0 then
                                                S[r + 3] = idx
                                                S[r + 4] = val
                                            else
                                                S[r + 3] = C[pc + 36] == CELL and { v = idx } or idx
                                                S[r + 4] = C[pc + 28] == CELL and { v = val } or val
                                            end
                                            pc = pc + 56
                                        else
                                            pc = C[pc + 53]
                                        end
                                    elseif f == next then
                                        local k, val = next(S[r + 1], S[r + 2])
                                        if k ~= nil then
                                            S[r + 2] = k
                                            if C[pc + 2] == 0 then
                                                S[r + 3] = k
                                                S[r + 4] = val
                                            else
                                                S[r + 3] = C[pc + 36] == CELL and { v = k } or k
                                                S[r + 4] = C[pc + 28] == CELL and { v = val } or val
                                            end
                                            pc = pc + 56
                                        else
                                            pc = C[pc + 53]
                                        end
                                    elseif not closure_info[f] and f ~= getfenv and f ~= setfenv then
                                        local k, val = f(S[r + 1], S[r + 2])
                                        if k ~= nil then
                                            S[r + 2] = k
                                            if C[pc + 2] == 0 then
                                                S[r + 3] = k
                                                S[r + 4] = val
                                            else
                                                S[r + 3] = C[pc + 36] == CELL and { v = k } or k
                                                S[r + 4] = C[pc + 28] == CELL and { v = val } or val
                                            end
                                            pc = pc + 56
                                        else
                                            pc = C[pc + 53]
                                        end
                                    else
                                        top = top + 1
                                        S[top] = f
                                        pc = pc + 4
                                    end
                                elseif op == 133 then
                                    local r = base + C[pc + 1]
                                    local f = S[r]
                                    if f == ipairs_iter then
                                        local idx = S[r + 2] + 1
                                        local val = S[r + 1][idx]
                                        if val ~= nil then
                                            S[r + 2] = idx
                                            if C[pc + 2] == 0 then
                                                S[r + 3] = idx
                                            else
                                                S[r + 3] = { v = idx }
                                            end
                                            pc = pc + 48
                                        else
                                            pc = C[pc + 45]
                                        end
                                    elseif f == next then
                                        local k = next(S[r + 1], S[r + 2])
                                        if k ~= nil then
                                            S[r + 2] = k
                                            if C[pc + 2] == 0 then
                                                S[r + 3] = k
                                            else
                                                S[r + 3] = { v = k }
                                            end
                                            pc = pc + 48
                                        else
                                            pc = C[pc + 45]
                                        end
                                    elseif not closure_info[f] and f ~= getfenv and f ~= setfenv then
                                        local k = f(S[r + 1], S[r + 2])
                                        if k ~= nil then
                                            S[r + 2] = k
                                            if C[pc + 2] == 0 then
                                                S[r + 3] = k
                                            else
                                                S[r + 3] = { v = k }
                                            end
                                            pc = pc + 48
                                        else
                                            pc = C[pc + 45]
                                        end
                                    else
                                        top = top + 1
                                        S[top] = f
                                        pc = pc + 4
                                    end
                                elseif op == 134 then
                                    S[base + C[pc + 1]] = {}
                                    pc = pc + 8
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 137 then
                                    if op == 135 then
                                        local t = S[base + C[pc + 1]]
                                        t[C[pc + 2]] = S[base + C[pc + 3]]
                                        pc = pc + 12
                                    elseif op == 136 then
                                        local t = S[base + C[pc + 1]]
                                        t[C[pc + 2]] = K[C[pc + 3]]
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 137 then
                                        local t = S[base + C[pc + 1]]
                                        t[C[pc + 2]] = S[base + C[pc + 3]] + K[C[pc + 9]]
                                        pc = pc + 20
                                    elseif op == 138 then
                                        local t = { [K[C[pc + 1]]] = S[base + C[pc + 2]] }
                                        if C[pc + 3] > 0 then
                                            S[base + C[pc + 3]] = t
                                            pc = pc + 24
                                        else
                                            top = top + 1
                                            S[top] = t
                                            pc = pc + 20
                                        end
                                    elseif op == 139 then
                                        local t = { [K[C[pc + 1]]] = K[C[pc + 2]] }
                                        if C[pc + 3] > 0 then
                                            S[base + C[pc + 3]] = t
                                            pc = pc + 24
                                        else
                                            top = top + 1
                                            S[top] = t
                                            pc = pc + 20
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    end
                end
            else
                if op < 171 then
                    if op < 155 then
                        if op < 147 then
                            if op < 143 then
                                if op == 140 then
                                    local t = S[base + C[pc + 1]]
                                    local k = S[base + C[pc + 2]]
                                    t[k] = { [K[C[pc + 25]]] = S[base + C[pc + 3]] }
                                    local adv = C[pc + 4]
                                    if adv == 44 then
                                        local cs = base + C[pc + 37]
                                        for i = 0, C[pc + 38] - 1 do
                                            S[cs + i] = nil
                                        end
                                    end
                                    pc = pc + adv
                                elseif op == 141 then
                                    local v = S[base + C[pc + 2]]
                                    local t = {
                                        v,
                                        v + K[C[pc + 29]],
                                        v + K[C[pc + 49]],
                                    }
                                    local c = C[pc + 3]
                                    if c > 0 then
                                        local sreg = base + c
                                        S[sreg] = S[sreg] + t[K[C[pc + 77]]]
                                        pc = pc + 96
                                    else
                                        S[base + C[pc + 1]] = t
                                        pc = pc + 72
                                    end
                                elseif op == 142 then
                                    local v = S[base + C[pc + 1]] % S[base + C[pc + 2]]
                                    if v == K[C[pc + 3]] then
                                        pc = pc + 24
                                    else
                                        pc = C[pc + 14]
                                    end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 143 then
                                    local dest = base + C[pc + 1]
                                    local a = S[base + C[pc + 2]]
                                    local b = S[base + C[pc + 3]]
                                    local bop = C[pc + 12]
                                    if bop == 13 then
                                        if type(a) == "number" and type(b) == "number" then
                                            S[dest] = S[dest] + (a + b)
                                            pc = pc + 24
                                        elseif getmetatable then
                                            local mt = (type(a) == "table" and getmetatable(a)) or
                                                       (type(b) == "table" and getmetatable(b))
                                            local mm = type(mt) == "table" and mt.__add
                                            local mci = mm and closure_info[mm]
                                            if mci and not mci[1].isvararg then
                                                local cp = mci[1]
                                                if limits.maxCallDepth and fi >= limits.maxCallDepth then
                                                    error("stack overflow", 0)
                                                end
                                                top = top + 1
                                                S[top] = S[dest]
                                                local fpos = top + 1
                                                S[fpos] = a
                                                S[fpos + 1] = b
                                                local cmax = cp.maxreg
                                                for j = 3, cmax do
                                                    S[fpos + j - 1] = nil
                                                end
                                                cur.pc = pc + 16
                                                cur.line = p.lines and p.lines[pc]
                                                frames[fi] = cur
                                                local nfree = free_frame_count
                                                local frame
                                                if nfree > 0 then
                                                    frame = free_frames[nfree]
                                                    free_frames[nfree] = nil
                                                    free_frame_count = nfree - 1
                                                else
                                                    frame = {}
                                                end
                                                frame.p = cp
                                                frame.ups = mci
                                                frame.base = fpos
                                                frame.pc = 1
                                                frame.ret_sp = top
                                                frame.wanted = 1
                                                frame.va = nil
                                                frame.env = mci[2]
                                                frame.cl = mm
                                                frame.line = nil
                                                cur = frame
                                                fi = fi + 1
                                                frames[fi] = cur
                                                trace.cur = cur
                                                trace.fi = fi
                                                p = cp
                                                C = cp.code
                                                K = cp.consts
                                                U = mci
                                                e = mci[2]
                                                base = fpos - 1
                                                maxreg = cmax
                                                va = nil
                                                pc = cp.entry or 1
                                                top = fpos + cmax - 1
                                            else
                                                S[dest] = S[dest] + (a + b)
                                                pc = pc + 24
                                            end
                                        else
                                            S[dest] = S[dest] + (a + b)
                                            pc = pc + 24
                                        end
                                    elseif bop == 14 then
                                        S[dest] = S[dest] + (a - b)
                                        pc = pc + 24
                                    else
                                        S[dest] = S[dest] + (a * b)
                                        pc = pc + 24
                                    end
                                elseif op == 144 then
                                    S[base + C[pc + 1]] = (C[pc + 2] == 1)
                                    pc = pc + 8
                                elseif op == 145 then
                                    local r = base + C[pc + 1]
                                    local step = S[r + 2]
                                    local limit = S[r + 1]
                                    local idx = S[r] + step
                                    if (step > 0 and idx <= limit) or
                                       (step < 0 and idx >= limit) then
                                        S[r] = idx
                                        S[base + C[pc + 2]] = idx
                                        local b = C[pc + 3]
                                        trace[1] = b
                                        local v = S[base + C[b + 1]] % S[base + C[b + 2]]
                                        if v == K[C[b + 3]] then
                                            pc = b + 24
                                        else
                                            local nxt = C[b + 14]
                                            if nxt ~= pc then pc = nxt end
                                        end
                                    else
                                        pc = pc + 4
                                    end
                                elseif op == 146 then
                                    local r = base + C[pc + 1]
                                    local step = S[r + 2]
                                    local limit = S[r + 1]
                                    local idx = S[r] + step
                                    if (step > 0 and idx <= limit) or
                                       (step < 0 and idx >= limit) then
                                        S[r] = idx
                                        S[base + C[pc + 2]] = idx
                                        local b = C[pc + 3]
                                        trace[1] = b
                                        local t = S[base + C[b + 1]]
                                        local k = S[base + C[b + 2]]
                                        t[k] = { [K[C[b + 25]]] = S[base + C[b + 3]] }
                                        local adv = C[b + 4]
                                        if adv == 44 then
                                            local cs = base + C[b + 37]
                                            for i = 0, C[b + 38] - 1 do
                                                S[cs + i] = nil
                                            end
                                        end
                                        local nxt = b + adv
                                        if nxt ~= pc then pc = nxt end
                                    else
                                        pc = pc + 4
                                    end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 150 then
                                if op == 147 then
                                    local cop = C[pc + 4]
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    local v
                                    if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                    elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                    elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                    elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                    elseif cop == 23 then v = a == b
                                    else v = a ~= b end
                                    if v then
                                        pc = pc + 16
                                    else
                                        top = top + 1
                                        S[top] = v
                                        pc = C[pc + 3]
                                    end
                                elseif op == 148 then
                                    local cop = C[pc + 4]
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    local v
                                    if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                    elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                    elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                    elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                    elseif cop == 23 then v = a == b
                                    else v = a ~= b end
                                    if v then
                                        pc = pc + 16
                                    else
                                        top = top + 1
                                        S[top] = v
                                        pc = C[pc + 3]
                                    end
                                elseif op == 149 then
                                    local cop = C[pc + 4]
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    local v
                                    if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                    elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                    elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                    elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                    elseif cop == 23 then v = a == b
                                    else v = a ~= b end
                                    if v then
                                        top = top + 1
                                        S[top] = v
                                        pc = C[pc + 3]
                                    else
                                        pc = pc + 16
                                    end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 152 then
                                    if op == 150 then
                                        local cop = C[pc + 4]
                                        local a = S[base + C[pc + 1]]
                                        local b = K[C[pc + 2]]
                                        local v
                                        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                        elseif cop == 23 then v = a == b
                                        else v = a ~= b end
                                        if v then
                                            top = top + 1
                                            S[top] = v
                                            pc = C[pc + 3]
                                        else
                                            pc = pc + 16
                                        end
                                    elseif op == 151 then
                                        local cop = C[pc + 4]
                                        local inv = cop < 0
                                        if inv then cop = -cop end
                                        local a = S[base + C[pc + 1]]
                                        local b = S[base + C[pc + 2]]
                                        local v
                                        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                        elseif cop == 23 then v = a == b
                                        else v = a ~= b end
                                        if inv then v = not v end
                                        if not v then
                                            pc = C[pc + 3]
                                        else
                                            pc = pc + 16
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 152 then
                                        local cop = C[pc + 4]
                                        local inv = cop < 0
                                        if inv then cop = -cop end
                                        local a = S[base + C[pc + 1]]
                                        local b = K[C[pc + 2]]
                                        local v
                                        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                        elseif cop == 23 then v = a == b
                                        else v = a ~= b end
                                        if inv then v = not v end
                                        if not v then
                                            pc = C[pc + 3]
                                        else
                                            pc = pc + 16
                                        end
                                    elseif op == 153 then
                                        local cop = C[pc + 4]
                                        local a = S[top]
                                        S[top] = nil
                                        top = top - 1
                                        local b = K[C[pc + 1]]
                                        local v
                                        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                        elseif cop == 23 then v = a == b
                                        else v = a ~= b end
                                        if not v then
                                            pc = C[pc + 2]
                                        else
                                            pc = pc + 12
                                        end
                                    elseif op == 154 then
                                        local a = base + C[pc + 1]
                                        local b = S[base + C[pc + 2]]
                                        local v = S[a]
                                        local k = C[pc + 4]
                                        if k == 13 then v = v + b
                                        elseif k == 14 then v = v - b
                                        elseif k == 15 then v = v * b
                                        elseif k == 16 then v = v / b
                                        elseif k == 17 then v = v % b
                                        elseif k == 18 then v = v ^ b
                                        else v = v .. b end
                                        S[a] = v
                                        pc = pc + 16
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    else
                        if op < 162 then
                            if op < 158 then
                                if op == 155 then
                                    local a = base + C[pc + 1]
                                    local b = K[C[pc + 2]]
                                    local v = S[a]
                                    local k = C[pc + 4]
                                    if k == 13 then v = v + b
                                    elseif k == 14 then v = v - b
                                    elseif k == 15 then v = v * b
                                    elseif k == 16 then v = v / b
                                    elseif k == 17 then v = v % b
                                    elseif k == 18 then v = v ^ b
                                    else v = v .. b end
                                    S[a] = v
                                    pc = pc + 16
                                elseif op == 156 then
                                    local a = base + C[pc + 1]
                                    local b = S[base + C[pc + 2]][S[base + C[pc + 3]]]
                                    local v = S[a]
                                    local k = C[pc + 4]
                                    if k == 13 then v = v + b
                                    elseif k == 14 then v = v - b
                                    elseif k == 15 then v = v * b
                                    elseif k == 16 then v = v / b
                                    elseif k == 17 then v = v % b
                                    elseif k == 18 then v = v ^ b
                                    else v = v .. b end
                                    S[a] = v
                                    pc = pc + 24
                                elseif op == 157 then
                                    local a = base + C[pc + 1]
                                    local b = base + C[pc + 2]
                                    local t = S[a]
                                    S[a] = S[b]
                                    S[b] = t
                                    pc = pc + 16
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 158 then
                                    local a = base + C[pc + 1]
                                    local b = base + C[pc + 2]
                                    S[a] = (S[a] + S[b]) % K[C[pc + 3]]
                                    pc = pc + 24
                                elseif op == 159 then
                                    local t = S[base + C[pc + 1]]
                                    local k = S[base + C[pc + 2]] % K[C[pc + 3]]
                                    t[k] = S[base + C[pc + 4]]
                                    pc = pc + 32
                                elseif op == 160 then
                                    local cellreg = base + C[pc + 1]
                                    local cp = p.protos[C[pc + 4]]
                                    local ud = cp.updesc
                                    local nup = #ud
                                    local cell
                                    local d1 = ud[1]
                                    local merged = nup == 1 and d1.instack == 1 and
                                                   base + d1.idx == cellreg
                                    if merged then
                                        cell = { v = S[base + C[pc + 2]], cp, e, false, true }
                                        cell[5] = cell
                                    else
                                        cell = { v = S[base + C[pc + 2]] }
                                    end
                                    S[cellreg] = cell
                                    local ups
                                    if merged then
                                        ups = cell
                                    else
                                        ups = { cp, e, false, true }
                                        for j = 1, nup do
                                            local d = ud[j]
                                            if d.instack == 1 then
                                                ups[j + 4] = S[base + d.idx]
                                            else
                                                ups[j + 4] = U[d.idx + 4]
                                            end
                                        end
                                    end
                                    S[base + C[pc + 3]] = make_closure(cp, ups, e, false)
                                    pc = pc + 20
                                elseif op == 161 then
                                    local cellreg = base + C[pc + 1]
                                    local cp = p.protos[C[pc + 4]]
                                    local ud = cp.updesc
                                    local nup = #ud
                                    local cell
                                    local d1 = ud[1]
                                    local merged = nup == 1 and d1.instack == 1 and
                                                   base + d1.idx == cellreg
                                    if merged then
                                        -- The whole closure captures nothing but this very cell, so
                                        -- the closure record can double as the cell: one table
                                        -- instead of two, and the upvalue slot points back at it.
                                        cell = { v = S[base + C[pc + 2]], cp, e, false, true }
                                        cell[5] = cell
                                    else
                                        cell = { v = S[base + C[pc + 2]] }
                                    end
                                    S[cellreg] = cell
                                    local ups
                                    if merged then
                                        ups = cell
                                    else
                                        ups = { cp, e, false, true }
                                        for j = 1, nup do
                                            local d = ud[j]
                                            if d.instack == 1 then
                                                ups[j + 4] = S[base + d.idx]
                                            else
                                                ups[j + 4] = U[d.idx + 4]
                                            end
                                        end
                                    end
                                    local t = S[base + C[pc + 3]]
                                    t[cell.v] = make_closure(cp, ups, e, false)
                                    pc = pc + 36
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 166 then
                                if op == 162 then
                                    local r = base + C[pc + 1]
                                    local step = S[r + 2]
                                    local limit = S[r + 1]
                                    local idx = S[r] + step
                                    if (step > 0 and idx <= limit) or
                                       (step < 0 and idx >= limit) then
                                        S[r] = idx
                                        S[base + C[pc + 2]] = idx
                                        local b = C[pc + 3]
                                        trace[1] = b
                                        local a = base + C[b + 1]
                                        local b2 = base + C[b + 2]
                                        local kind = C[b + 4]
                                        if kind == 15 then
                                            S[a] = S[a] * S[b2]
                                        elseif kind == 16 then
                                            S[a] = S[a] / S[b2]
                                        elseif kind == 17 then
                                            S[a] = S[a] % S[b2]
                                        elseif kind == 18 then
                                            S[a] = S[a] ^ S[b2]
                                        else
                                            S[a] = S[a] .. S[b2]
                                        end
                                        local nxt = b + 16
                                        if nxt ~= pc then pc = nxt end
                                    else
                                        pc = pc + 4
                                    end
                                elseif op == 163 then
                                    local r = base + C[pc + 1]
                                    local step = S[r + 2]
                                    local limit = S[r + 1]
                                    local idx = S[r] + step
                                    if (step > 0 and idx <= limit) or
                                       (step < 0 and idx >= limit) then
                                        S[r] = idx
                                        S[base + C[pc + 2]] = idx
                                        local b = C[pc + 3]
                                        trace[1] = b
                                        local a = base + C[b + 1]
                                        local kind = C[b + 4]
                                        if kind == 15 then
                                            S[a] = S[a] * K[C[b + 2]]
                                        elseif kind == 16 then
                                            S[a] = S[a] / K[C[b + 2]]
                                        elseif kind == 17 then
                                            S[a] = S[a] % K[C[b + 2]]
                                        elseif kind == 18 then
                                            S[a] = S[a] ^ K[C[b + 2]]
                                        else
                                            S[a] = S[a] .. K[C[b + 2]]
                                        end
                                        local nxt = b + 16
                                        if nxt ~= pc then pc = nxt end
                                    else
                                        pc = pc + 4
                                    end
                                elseif op == 164 then
                                    local kind = C[pc + 4]
                                    local x = K[C[pc + 1]]
                                    local y = S[base + C[pc + 2]]
                                    top = top + 1
                                    if kind == 13 then S[top] = x + y                elseif kind == 14 then S[top] = x - y
                                    elseif kind == 15 then S[top] = x * y
                                    elseif kind == 16 then S[top] = x / y
                                    elseif kind == 17 then S[top] = x % y
                                    elseif kind == 18 then S[top] = x ^ y
                                    else S[top] = x .. y end
                                    pc = pc + 12
                                elseif op == 165 then
                                    local kind = C[pc + 4]
                                    local x = S[top]
                                    local y = S[base + C[pc + 1]]
                                    if kind == 13 then S[top] = x + y                elseif kind == 14 then S[top] = x - y
                                    elseif kind == 15 then S[top] = x * y
                                    elseif kind == 16 then S[top] = x / y
                                    elseif kind == 17 then S[top] = x % y
                                    elseif kind == 18 then S[top] = x ^ y
                                    else S[top] = x .. y end
                                    pc = pc + 8
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 168 then
                                    if op == 166 then
                                        local kind = C[pc + 4]
                                        local x = S[top]
                                        local y = K[C[pc + 1]]
                                        if kind == 13 then S[top] = x + y                elseif kind == 14 then S[top] = x - y
                                        elseif kind == 15 then S[top] = x * y
                                        elseif kind == 16 then S[top] = x / y
                                        elseif kind == 17 then S[top] = x % y
                                        elseif kind == 18 then S[top] = x ^ y
                                        else S[top] = x .. y end
                                        pc = pc + 8
                                    elseif op == 167 then
                                        local kind = C[pc + 4]
                                        local x = S[base + C[pc + 2]]
                                        local y = S[base + C[pc + 3]]
                                        local d = base + C[pc + 1]
                                        if kind == 13 then S[d] = x + y
                                        elseif kind == 14 then S[d] = x - y
                                        elseif kind == 15 then S[d] = x * y
                                        elseif kind == 16 then S[d] = x / y
                                        elseif kind == 17 then S[d] = x % y
                                        elseif kind == 18 then S[d] = x ^ y
                                        else S[d] = x .. y end
                                        pc = pc + 16
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 168 then
                                        local kind = C[pc + 4]
                                        local x = S[base + C[pc + 2]]
                                        local y = K[C[pc + 3]]
                                        local d = base + C[pc + 1]
                                        if kind == 13 then S[d] = x + y
                                        elseif kind == 14 then S[d] = x - y
                                        elseif kind == 15 then S[d] = x * y
                                        elseif kind == 16 then S[d] = x / y
                                        elseif kind == 17 then S[d] = x % y
                                        elseif kind == 18 then S[d] = x ^ y
                                        else S[d] = x .. y end
                                        pc = pc + 16
                                    elseif op == 169 then
                                        local a = S[base + C[pc + 1]]
                                        local b = S[base + C[pc + 2]]
                                        if cmp_lt(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                    elseif op == 170 then
                                        local a = S[base + C[pc + 1]]
                                        local b = S[base + C[pc + 2]]
                                        if cmp_le(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    end
                else
                    if op < 189 then
                        if op < 178 then
                            if op < 174 then
                                if op == 171 then
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    if cmp_gt(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 172 then
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    if cmp_ge(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 173 then
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    if a == b then pc = C[pc + 3] else pc = pc + 4 end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 174 then
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    if a ~= b then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 175 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if cmp_lt(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 176 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if cmp_le(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 177 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if cmp_gt(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 182 then
                                if op == 178 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if cmp_ge(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 179 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if a == b then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 180 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if a ~= b then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 181 then
                                    local u = C[pc + 1]
                                    local f = U[u + 4].v
                                    local a = S[base + C[pc + 2]]
                                    local b = S[base + C[pc + 3]]
                                    local nres = C[pc + 4]
                                    local fci = closure_info[f]
                                    if fci and not fci[1].isvararg and
                                       (not limits.maxCallDepth or fi < limits.maxCallDepth) then
                                        local cp = fci[1]
                                        local fpos = top + 1
                                        S[fpos] = a
                                        S[fpos + 1] = b
                                        local cmax = cp.maxreg
                                        for j = 3, cmax do S[fpos + j - 1] = nil end
                                        cur.pc = pc + 20
                                        cur.line = p.lines and p.lines[pc]
                                        frames[fi] = cur
                                        local nfree = free_frame_count
                                        local frame
                                        if nfree > 0 then
                                            frame = free_frames[nfree]
                                            free_frames[nfree] = nil
                                            free_frame_count = nfree - 1
                                        else
                                            frame = {}
                                        end
                                        local cenv = fci[2]
                                        if fci[3] and getfenv then cenv = getfenv(f) end
                                        frame.p = cp
                                        frame.ups = fci
                                        frame.base = fpos
                                        frame.pc = 1
                                        frame.ret_sp = top
                                        frame.wanted = nres
                                        frame.va = nil
                                        frame.env = cenv
                                        frame.cl = f
                                        frame.line = nil
                                        frame.callname = p.callnames and p.callnames[pc]
                                        frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
                                        cur = frame
                                        fi = fi + 1
                                        frames[fi] = cur
                                        trace.cur = cur
                                        trace.fi = fi
                                        p = cp
                                        C = cp.code
                                        K = cp.consts
                                        U = fci
                                        e = cenv
                                        base = fpos - 1
                                        maxreg = cmax
                                        va = nil
                                        pc = cp.entry or 1
                                        top = fpos + cmax - 1
                                    elseif not fci and not special_native[f] and type(f) == "function" then
                                        last_native_fn = f
                                        local r = f(a, b)
                                        if nres == 1 then top = top + 1; S[top] = r end
                                        pc = pc + 20
                                    else
                                        top = top + 1
                                        S[top] = f
                                        S[base + C[pc + 5]] = top
                                        top = top + 1
                                        S[top] = a
                                        top = top + 1
                                        S[top] = b
                                        pc = pc + 16
                                    end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 184 then
                                    if op == 182 then
                                        local u = C[pc + 1]
                                        local f = U[u + 4].v
                                        local a = S[base + C[pc + 2]]
                                        local nres = C[pc + 4]
                                        local fci = closure_info[f]
                                        if fci and not fci[1].isvararg and
                                           (not limits.maxCallDepth or fi < limits.maxCallDepth) then
                                            local cp = fci[1]
                                            local fpos = top + 1
                                            S[fpos] = a
                                            local cmax = cp.maxreg
                                            for j = 2, cmax do S[fpos + j - 1] = nil end
                                            cur.pc = pc + 16
                                            cur.line = p.lines and p.lines[pc]
                                            frames[fi] = cur
                                            local nfree = free_frame_count
                                            local frame
                                            if nfree > 0 then
                                                frame = free_frames[nfree]
                                                free_frames[nfree] = nil
                                                free_frame_count = nfree - 1
                                            else
                                                frame = {}
                                            end
                                            local cenv = fci[2]
                                            if fci[3] and getfenv then cenv = getfenv(f) end
                                            frame.p = cp
                                            frame.ups = fci
                                            frame.base = fpos
                                            frame.pc = 1
                                            frame.ret_sp = top
                                            frame.wanted = nres
                                            frame.va = nil
                                            frame.env = cenv
                                            frame.cl = f
                                            frame.line = nil
                                            frame.callname = p.callnames and p.callnames[pc]
                                            frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
                                            cur = frame
                                            fi = fi + 1
                                            frames[fi] = cur
                                            trace.cur = cur
                                            trace.fi = fi
                                            p = cp
                                            C = cp.code
                                            K = cp.consts
                                            U = fci
                                            e = cenv
                                            base = fpos - 1
                                            maxreg = cmax
                                            va = nil
                                            pc = cp.entry or 1
                                            top = fpos + cmax - 1
                                        elseif not fci and not special_native[f] and type(f) == "function" then
                                            last_native_fn = f
                                            local r = f(a)
                                            if nres == 1 then top = top + 1; S[top] = r end
                                            pc = pc + 16
                                        else
                                            top = top + 1
                                            S[top] = f
                                            S[base + C[pc + 5]] = top
                                            top = top + 1
                                            S[top] = a
                                            pc = pc + 12
                                        end
                                    elseif op == 183 then
                                        local f = S[base + C[pc + 1]]
                                        local a = S[base + C[pc + 2]]
                                        local b = S[base + C[pc + 3]]
                                        local nres = C[pc + 4]
                                        local fci = closure_info[f]
                                        if fci and not fci[1].isvararg and
                                           (not limits.maxCallDepth or fi < limits.maxCallDepth) then
                                            local cp = fci[1]
                                            local fpos = top + 1
                                            S[fpos] = a
                                            S[fpos + 1] = b
                                            local cmax = cp.maxreg
                                            for j = 3, cmax do S[fpos + j - 1] = nil end
                                            cur.pc = pc + 20
                                            cur.line = p.lines and p.lines[pc]
                                            frames[fi] = cur
                                            local nfree = free_frame_count
                                            local frame
                                            if nfree > 0 then
                                                frame = free_frames[nfree]
                                                free_frames[nfree] = nil
                                                free_frame_count = nfree - 1
                                            else
                                                frame = {}
                                            end
                                            local cenv = fci[2]
                                            if fci[3] and getfenv then cenv = getfenv(f) end
                                            frame.p = cp
                                            frame.ups = fci
                                            frame.base = fpos
                                            frame.pc = 1
                                            frame.ret_sp = top
                                            frame.wanted = nres
                                            frame.va = nil
                                            frame.env = cenv
                                            frame.cl = f
                                            frame.line = nil
                                            frame.callname = p.callnames and p.callnames[pc]
                                            frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
                                            cur = frame
                                            fi = fi + 1
                                            frames[fi] = cur
                                            trace.cur = cur
                                            trace.fi = fi
                                            p = cp
                                            C = cp.code
                                            K = cp.consts
                                            U = fci
                                            e = cenv
                                            base = fpos - 1
                                            maxreg = cmax
                                            va = nil
                                            pc = cp.entry or 1
                                            top = fpos + cmax - 1
                                        elseif not fci and not special_native[f] and type(f) == "function" then
                                            last_native_fn = f
                                            local r = f(a, b)
                                            if nres == 1 then top = top + 1; S[top] = r end
                                            pc = pc + 20
                                        else
                                            top = top + 1
                                            S[top] = f
                                            S[base + C[pc + 5]] = top
                                            top = top + 1
                                            S[top] = a
                                            top = top + 1
                                            S[top] = b
                                            pc = pc + 16
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 184 then
                                        local f = S[base + C[pc + 1]]
                                        local a = S[base + C[pc + 2]]
                                        local nres = C[pc + 4]
                                        local fci = closure_info[f]
                                        if fci and not fci[1].isvararg and
                                           (not limits.maxCallDepth or fi < limits.maxCallDepth) then
                                            local cp = fci[1]
                                            local fpos = top + 1
                                            S[fpos] = a
                                            local cmax = cp.maxreg
                                            for j = 2, cmax do S[fpos + j - 1] = nil end
                                            cur.pc = pc + 16
                                            cur.line = p.lines and p.lines[pc]
                                            frames[fi] = cur
                                            local nfree = free_frame_count
                                            local frame
                                            if nfree > 0 then
                                                frame = free_frames[nfree]
                                                free_frames[nfree] = nil
                                                free_frame_count = nfree - 1
                                            else
                                                frame = {}
                                            end
                                            local cenv = fci[2]
                                            if fci[3] and getfenv then cenv = getfenv(f) end
                                            frame.p = cp
                                            frame.ups = fci
                                            frame.base = fpos
                                            frame.pc = 1
                                            frame.ret_sp = top
                                            frame.wanted = nres
                                            frame.va = nil
                                            frame.env = cenv
                                            frame.cl = f
                                            frame.line = nil
                                            frame.callname = p.callnames and p.callnames[pc]
                                            frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
                                            cur = frame
                                            fi = fi + 1
                                            frames[fi] = cur
                                            trace.cur = cur
                                            trace.fi = fi
                                            p = cp
                                            C = cp.code
                                            K = cp.consts
                                            U = fci
                                            e = cenv
                                            base = fpos - 1
                                            maxreg = cmax
                                            va = nil
                                            pc = cp.entry or 1
                                            top = fpos + cmax - 1
                                        elseif not fci and not special_native[f] and type(f) == "function" then
                                            last_native_fn = f
                                            local r = f(a)
                                            if nres == 1 then top = top + 1; S[top] = r end
                                            pc = pc + 16
                                        else
                                            top = top + 1
                                            S[top] = f
                                            S[base + C[pc + 5]] = top
                                            top = top + 1
                                            S[top] = a
                                            pc = pc + 12
                                        end
                                    elseif op == 185 then
                                        local v = S[base + C[pc + 2]]
                                        S[base + C[pc + 1]] = {
                                            v,
                                            v + K[C[pc + 3]],
                                            v + K[C[pc + 4]],
                                        }
                                        pc = pc + 60
                                    elseif op == 186 then
                                        local t = S[base + C[pc + 1]]
                                        local i = S[base + C[pc + 2]]
                                        local j = S[base + C[pc + 3]]
                                        -- RHS is `t[j], t[i]`: the first value read
                                        -- is t[j]. Reads must keep that order so an
                                        -- `__index` sees the guest's access order.
                                        local a = t[j]
                                        local b = t[i]
                                        t[j] = b
                                        t[i] = a
                                        pc = pc + 64
                                    elseif op == 187 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] + S[base + C[pc + 2]] + K[C[pc + 3]]
                                        pc = pc + 20
                                    elseif op == 188 then
                                        local a = S[top - 1]
                                        local b = S[top]
                                        S[top] = nil
                                        top = top - 1
                                        S[top] = (a * b) / K[C[pc + 1]]
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    else
                        if op < 200 then
                            if op < 194 then
                                if op == 189 then
                                    S[top] = S[top] + S[base + C[pc + 1]] + K[C[pc + 2]]
                                    pc = pc + 16
                                elseif op == 190 then
                                    local res = S[top - 1] / S[top]
                                    S[top] = nil
                                    S[top - 1] = nil
                                    top = top - 2
                                    local dret = cur.ret_sp
                                    S[dret + 1] = res
                                    top = dret + 1
                                    local finished = cur
                                    frames[fi] = nil
                                    fi = fi - 1
                                    if fi == 0 then
                                        active_trace = nil
                                        return res
                                    end
                                    if free_frame_count < 64 then
                                        free_frame_count = free_frame_count + 1
                                        free_frames[free_frame_count] = finished
                                    end
                                    cur = frames[fi]
                                    trace.cur = cur
                                    trace.fi = fi
                                    p = cur.p
                                    C = p.code
                                    K = p.consts
                                    U = cur.ups
                                    e = cur.env
                                    base = cur.base - 1
                                    maxreg = p.maxreg
                                    va = cur.va
                                    pc = cur.pc
                                elseif op == 191 then
                                    local g = e[K[C[pc + 1]]]
                                    top = top + 1
                                    S[top] = g[K[C[pc + 2]]]
                                    pc = pc + 8
                                elseif op == 192 then
                                    local x = S[top]
                                    local y = S[base + C[pc + 1]]
                                    local kind = C[pc + 2]
                                    local v
                                    if kind == 13 then v = x + y
                                    elseif kind == 14 then v = x - y
                                    elseif kind == 15 then v = x * y
                                    elseif kind == 16 then v = x / y
                                    elseif kind == 17 then v = x % y
                                    elseif kind == 18 then v = x ^ y
                                    else v = x .. y end
                                    local prev = S[top - 1]
                                    S[top] = nil
                                    S[top - 1] = prev + v
                                    top = top - 1
                                    pc = pc + 12
                                elseif op == 193 then
                                    local t = S[base + C[pc + 1]]
                                    local k = S[base + C[pc + 2]]
                                    local xd = C[pc + 4]
                                    local yd = C[pc + 5]
                                    local zd = C[pc + 6]
                                    local x, y, z
                                    if xd > 0 then x = S[base + xd] else x = U[-xd + 4].v end
                                    if yd > 0 then y = S[base + yd] else y = U[-yd + 4].v end
                                    if zd > 0 then z = S[base + zd] else z = U[-zd + 4].v end
                                    local v = x * y * z
                                    if C[pc + 3] == 0 then
                                        t[k] = t[k] - v
                                    else
                                        t[k] = t[k] + v
                                    end
                                    pc = pc + 40
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 196 then
                                    if op == 194 then
                                        local t = S[base + C[pc + 1]]
                                        local k = S[base + C[pc + 2]]
                                        local ad = C[pc + 4]
                                        local kd = C[pc + 5]
                                        local a
                                        if ad > 0 then a = S[base + ad] else a = U[-ad + 4].v end
                                        local k2
                                        if kd > 0 then k2 = S[base + kd] else k2 = K[-kd] end
                                        local v = a * t[k2]
                                        if C[pc + 3] == 0 then
                                            t[k] = t[k] - v
                                        else
                                            t[k] = t[k] + v
                                        end
                                        pc = pc + 40
                                    elseif op == 195 then
                                        local r = base + C[pc + 1]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 2]] = idx
                                            local body = C[pc + 3]
                                            local t = S[base + C[body + 1]]
                                            t[idx] = C[body + 17] == 1
                                            -- The body is fused into this instruction: stay here so
                                            -- the next dispatch performs the next iteration.
                                        else
                                            pc = pc + 4
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 196 then
                                        local dest = base + C[pc + 1]
                                        local b = S[base + C[pc + 3]]
                                        local c = S[base + C[pc + 4]]
                                        local d = S[base + C[pc + 5]]
                                        S[dest] = K[C[pc + 2]] * b * c + d
                                        pc = pc + 32
                                    elseif op == 197 then
                                        local r = base + C[pc + 1]
                                        local n = C[pc + 2]
                                        for i = r, r + n - 1 do
                                            S[i] = nil
                                        end
                                        pc = pc + 4
                                    elseif op == 198 then
                                        local t = S[base + C[pc + 1]]
                                        local k = S[base + C[pc + 2]] + K[C[pc + 3]]
                                        top = top + 1
                                        S[top] = t[k]
                                        pc = pc + 20
                                    elseif op == 199 then
                                        local a = S[top]
                                        local b = S[top - 1]
                                        local c = S[top - 2]
                                        S[top] = nil
                                        S[top - 1] = nil
                                        S[top - 2] = nil
                                        S[base + C[pc + 1]] = c + (b * a)
                                        top = top - 3
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        else
                            if op < 204 then
                                if op == 200 then
                                    local td = C[pc + 1]
                                    local t
                                    if td > 0 then t = S[base + td] else t = U[-td + 4].v end
                                    local kd = C[pc + 2]
                                    local k
                                    if kd > 0 then k = S[base + kd] else k = K[-kd] end
                                    local vd = C[pc + 3]
                                    local v
                                    if vd > 0 then v = S[base + vd] else v = K[-vd] end
                                    local x = t[k]
                                    local kind = C[pc + 4]
                                    local res
                                    if kind == 23 then res = x == v
                                    elseif kind == 24 then res = x ~= v
                                    elseif kind == 25 then res = cmp_lt(x, v)
                                    elseif kind == 26 then res = cmp_le(x, v)
                                    elseif kind == 27 then res = cmp_gt(x, v)
                                    elseif kind == 28 then res = cmp_ge(x, v)
                                    else error("bad compare kind", 0) end
                                    if res then pc = pc + 24 else pc = C[pc + 5] end
                                elseif op == 201 then
                                    local dest = base + C[pc + 1]
                                    local a = S[base + C[pc + 2]]
                                    local b = S[base + C[pc + 3]]
                                    local c = S[base + C[pc + 4]]
                                    S[dest] = (a - b) + c
                                    pc = pc + 24
                                elseif op == 202 then
                                    local x = S[base + C[pc + 1]] + S[base + C[pc + 2]]
                                    local v = K[C[pc + 3]]
                                    local kind = C[pc + 4]
                                    local res
                                    if kind == 23 then res = x == v
                                    elseif kind == 24 then res = x ~= v
                                    elseif kind == 25 then res = cmp_lt(x, v)
                                    elseif kind == 26 then res = cmp_le(x, v)
                                    elseif kind == 27 then res = cmp_gt(x, v)
                                    elseif kind == 28 then res = cmp_ge(x, v)
                                    else error("bad compare kind", 0) end
                                    if res then pc = pc + 24 else pc = C[pc + 5] end
                                elseif op == 203 then
                                    local t = S[base + C[pc + 1]]
                                    local k1 = S[base + C[pc + 2]]
                                    local k2 = S[base + C[pc + 3]]
                                    top = top + 1
                                    S[top] = t[k1][k2]
                                    pc = pc + 20
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 206 then
                                    if op == 204 then
                                        local a = S[top]
                                        local b = S[top - 1]
                                        local c = S[top - 2]
                                        S[top] = nil
                                        S[top - 1] = nil
                                        S[top - 2] = nil
                                        S[base + C[pc + 1]] = c + (b * a)
                                        top = top - 3
                                        local r = base + C[pc + 2]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 3]] = idx
                                            pc = C[pc + 4]
                                        else
                                            pc = pc + 16
                                        end
                                    elseif op == 205 then
                                        local t = S[base + C[pc + 1]]
                                        local k = S[base + C[pc + 2]] + K[C[pc + 3]]
                                        top = top + 1
                                        S[top] = t[k]
                                        local u = C[pc + 4]
                                        local f = U[u + 4].v
                                        local a = S[base + C[pc + 5]]
                                        local b = S[base + C[pc + 6]]
                                        local nres = C[pc + 7]
                                        local fci = closure_info[f]
                                        if fci and not fci[1].isvararg then
                                            local cp = fci[1]
                                            local fpos = top + 1
                                            S[fpos] = a
                                            S[fpos + 1] = b
                                            local cmax = cp.maxreg
                                            for j = 3, cmax do S[fpos + j - 1] = nil end
                                            cur.pc = pc + 40
                                            cur.line = p.lines and p.lines[pc]
                                            frames[fi] = cur
                                            local nfree = free_frame_count
                                            local frame
                                            if nfree > 0 then
                                                frame = free_frames[nfree]
                                                free_frames[nfree] = nil
                                                free_frame_count = nfree - 1
                                            else
                                                frame = {}
                                            end
                                            frame.p = cp
                                            frame.ups = fci
                                            frame.base = fpos
                                            frame.pc = 1
                                            frame.ret_sp = top
                                            frame.wanted = nres
                                            frame.va = nil
                                            frame.env = fci[2]
                                            frame.cl = f
                                            frame.line = nil
                                            cur = frame
                                            fi = fi + 1
                                            frames[fi] = cur
                                            trace.cur = cur
                                            trace.fi = fi
                                            p = cp
                                            C = cp.code
                                            K = cp.consts
                                            U = fci
                                            e = fci[2]
                                            base = fpos - 1
                                            maxreg = cmax
                                            va = nil
                                            pc = cp.entry or 1
                                            top = fpos + cmax - 1
                                        else
                                            local r = f(a, b)
                                            if nres == 1 then top = top + 1; S[top] = r end
                                            pc = pc + 40
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op < 216 then
                                    if op == 206 then
                                        local denom = S[top]
                                        local num = S[top - 1]
                                        local q = num / denom
                                        local v = S[top - 2]
                                        local t = S[top - 3]
                                        S[top] = nil
                                        S[top - 1] = nil
                                        S[top - 2] = nil
                                        S[top - 3] = nil
                                        S[base + C[pc + 1]] = t + v * q
                                        top = top - 4
                                        local r = base + C[pc + 2]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 3]] = idx
                                            pc = C[pc + 4]
                                        else
                                            pc = pc + 20
                                        end
                                    elseif op == 207 then
                                        S[top] = K[C[pc + 1]] / S[top]
                                        pc = pc + 4
                                    elseif op == 208 then
                                        local q = K[C[pc + 1]] / S[top]
                                        local v = S[top - 1]
                                        local t = S[top - 2]
                                        S[top] = nil
                                        S[top - 1] = nil
                                        S[top - 2] = nil
                                        S[base + C[pc + 2]] = t + v * q
                                        top = top - 3
                                        local r = base + C[pc + 3]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 4]] = idx
                                            pc = C[pc + 5]
                                        else
                                            pc = pc + 20
                                        end
                                    elseif op == 209 then
                                        local a = base + C[pc + 1]
                                        local b = base + C[pc + 2]
                                        S[a] = (S[a] + S[b] * K[C[pc + 4]]) % K[C[pc + 3]]
                                        pc = pc + 32
                                    elseif op == 210 then
                                        local d = base + C[pc + 1]
                                        local s = base + C[pc + 2]
                                        local v = S[s]
                                        S[d] = v * v + K[C[pc + 3]]
                                        pc = pc + 24
                                    elseif op == 211 then
                                        local d = base + C[pc + 1]
                                        local n = base + C[pc + 2]
                                        local den = base + C[pc + 3]
                                        S[d] = S[d] + S[n] / (K[C[pc + 4]] + S[den])
                                        pc = pc + 32
                                    elseif op == 212 then
                                        local n = C[pc + 1]
                                        local start = top - n + 1
                                        local all = true
                                        for i = start, top do
                                            local tv = type(S[i])
                                            if tv ~= "string" and tv ~= "number" then
                                                all = false
                                                break
                                            end
                                        end
                                        if all then
                                            local v = tconcat(S, "", start, top)
                                            for i = start + 1, top do S[i] = nil end
                                            S[start] = v
                                            top = start
                                        else
                                            local i = top
                                            while i > start do
                                                local b = S[i]
                                                local a = S[i - 1]
                                                S[i - 1] = a .. b
                                                i = i - 1
                                            end
                                            top = start
                                        end
                                        pc = pc + 4
                                    elseif op == 213 then
                                        local t = S[base + C[pc + 1]]
                                        local v = S[top]
                                        S[top] = nil
                                        top = top - 1
                                        t[#t + 1] = v
                                        pc = pc + 4
                                    elseif op == 214 then
                                        local t = S[base + C[pc + 1]]
                                        local k = S[base + C[pc + 2]]
                                        local a = S[base + C[pc + 3]]
                                        local b = S[base + C[pc + 4]]
                                        if C[pc + 5] == 13 then
                                            t[k] = t[k] + a * b
                                        else
                                            t[k] = t[k] - a * b
                                        end
                                        pc = pc + 48
                                    elseif op == 215 then
                                        local t = S[base + C[pc + 1]]
                                        local idx = C[pc + 2]
                                        t[idx] = K[C[pc + 3]]
                                        t[idx + 1] = K[C[pc + 4]]
                                        t[idx + 2] = K[C[pc + 5]]
                                        pc = pc + 36
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                elseif op < 221 then
                                    if op < 219 then
                                        if op == 216 then
                                            S[base + C[pc + 1]] = {
                                                K[C[pc + 2]], K[C[pc + 3]], K[C[pc + 4]],
                                            }
                                            pc = pc + 44
                                        elseif op == 217 then
                                            local d = base + C[pc + 1]
                                            local t = S[base + C[pc + 2]]
                                            local idx = S[base + C[pc + 3]]
                                            S[d] = S[d] + t[K[C[pc + 4]] .. idx]
                                            pc = pc + 32
                                        elseif op == 218 then
                                            local t = S[base + C[pc + 1]]
                                            local v = S[base + C[pc + 2]]
                                            local idx = S[base + C[pc + 3]]
                                            t[K[C[pc + 4]] .. idx] = v
                                            pc = pc + 32
                                        else
                                            error("bad fused bytecode", 0)
                                        end
                                    else
                                        if op == 219 then
                                            local d1 = base + C[pc + 1]
                                            local d2 = base + C[pc + 2]
                                            local s1 = base + C[pc + 3]
                                            local s2 = base + C[pc + 4]
                                            local v1 = S[s1]
                                            local v2 = S[s2]
                                            S[d1] = v1 * v1
                                            S[d2] = v2 * v2
                                            pc = pc + 32
                                        elseif op == 220 then
                                            local td = C[pc + 1]
                                            local t
                                            if td > 0 then t = S[base + td] else t = U[-td + 4].v end
                                            local kd = C[pc + 2]
                                            local k = S[base + kd]
                                            local vd = C[pc + 3]
                                            local v = (vd > 0) and S[base + vd] or K[-vd]
                                            local x = t[k]
                                            local kind = C[pc + 4]
                                            local res
                                            if kind == 23 then res = x == v
                                            elseif kind == 24 then res = x ~= v
                                            elseif kind == 25 then res = cmp_lt(x, v)
                                            elseif kind == 26 then res = cmp_le(x, v)
                                            elseif kind == 27 then res = cmp_gt(x, v)
                                            else res = cmp_ge(x, v) end
                                            if res then
                                                local step = K[C[pc + 6]]
                                                if C[pc + 7] == 13 then
                                                    S[base + kd] = k + step
                                                else
                                                    S[base + kd] = k - step
                                                end
                                            else
                                                pc = C[pc + 5]
                                            end
                                        else
                                            error("bad fused bytecode", 0)
                                        end
                                    end
                                else
                                    if op < 224 then
                                        if op == 221 then
                                            -- `v`/`b` name the first assignment's
                                            -- operands, `x`/`y` the second one, so
                                            -- runtime errors keep the right guest
                                            -- name (see format_runtime_error).
                                            local a1 = base + C[pc + 1]
                                            local v = S[a1]
                                            local b = K[C[pc + 2]]
                                            S[a1] = v + b
                                            local a2 = base + C[pc + 3]
                                            local x = S[a2]
                                            local y = S[base + C[pc + 4]]
                                            S[a2] = x + y
                                            pc = pc + 32
                                        elseif op == 222 then
                                            local g = e[K[C[pc + 1]]]
                                            local f = g[K[C[pc + 2]]]
                                            local ad = C[pc + 3]
                                            local a = (ad > 0) and S[base + ad] or K[-ad]
                                            if type(f) == "function" and not closure_info[f] and not special_native[f] then
                                                last_native_fn = f
                                                local r = f(a)
                                                top = top + 1
                                                S[top] = r
                                                pc = pc + 20
                                            else
                                                top = top + 1
                                                S[top] = f
                                                S[base + C[pc + 9]] = top
                                                top = top + 1
                                                S[top] = a
                                                pc = pc + 16
                                            end
                                        elseif op == 223 then
                                            local g = e[K[C[pc + 1]]]
                                            local f = g[K[C[pc + 2]]]
                                            local ad1 = C[pc + 3]
                                            local ad2 = C[pc + 4]
                                            local a1 = (ad1 > 0) and S[base + ad1] or K[-ad1]
                                            local a2 = (ad2 > 0) and S[base + ad2] or K[-ad2]
                                            if type(f) == "function" and not closure_info[f] and not special_native[f] then
                                                last_native_fn = f
                                                local r = f(a1, a2)
                                                top = top + 1
                                                S[top] = r
                                                pc = pc + 24
                                            else
                                                top = top + 1
                                                S[top] = f
                                                S[base + C[pc + 9]] = top
                                                top = top + 1
                                                S[top] = a1
                                                top = top + 1
                                                S[top] = a2
                                                pc = pc + 20
                                            end
                                        else
                                            error("bad fused bytecode", 0)
                                        end
                                    else
                                        if op < 226 then
                                            if op == 224 then
                                                local zi = base + C[pc + 1]
                                                local k = K[C[pc + 2]]
                                                local b = S[base + C[pc + 3]]
                                                local c = S[base + C[pc + 4]]
                                                local d = S[base + C[pc + 5]]
                                                S[zi] = k * b * c + d
                                                local zr = base + C[pc + 6]
                                                local zr2 = S[base + C[pc + 7]]
                                                local zi2 = S[base + C[pc + 8]]
                                                local cr = S[base + C[pc + 9]]
                                                S[zr] = (zr2 - zi2) + cr
                                                pc = pc + 56
                                            else
                                                local t = S[base + C[pc + 1]]
                                                local ir = base + C[pc + 2]
                                                local jr = base + C[pc + 3]
                                                local i = S[ir]
                                                local j = S[jr]
                                                local a = t[j]
                                                local b = t[i]
                                                t[j] = b
                                                t[i] = a
                                                S[ir] = i + K[C[pc + 4]]
                                                S[jr] = j - K[C[pc + 5]]
                                                pc = pc + 96
                                            end
                                        elseif op < 230 then
                                            if op == 226 then
                                                local t = S[base + C[pc + 1]]
                                                local k = S[base + C[pc + 2]]
                                                top = top + 1
                                                S[top] = t[k][K[C[pc + 3]]]
                                                pc = pc + 16
                                            elseif op == 227 then
                                                local d = base + C[pc + 1]
                                                local t = S[base + C[pc + 2]]
                                                local k = S[base + C[pc + 3]]
                                                S[d] = S[d] + t[k][K[C[pc + 4]]]
                                                pc = pc + 28
                                            elseif op == 228 then
                                                local g = e[K[C[pc + 1]]]
                                                local f = g[K[C[pc + 2]]]
                                                local c1, c2, c3 = C[pc + 3], C[pc + 4], C[pc + 5]
                                                local a1 = (c1 > 0) and S[base + c1] or K[-c1]
                                                local a2 = (c2 > 0) and S[base + c2] or K[-c2]
                                                local a3 = (c3 > 0) and S[base + c3] or K[-c3]
                                                if type(f) == "function" and not closure_info[f] and not special_native[f] then
                                                    last_native_fn = f
                                                    local r = f(a1, a2, a3)
                                                    top = top + 1
                                                    S[top] = r
                                                    pc = pc + 28
                                                else
                                                    top = top + 1
                                                    S[top] = f
                                                    S[base + C[pc + 9]] = top
                                                    top = top + 1
                                                    S[top] = a1
                                                    top = top + 1
                                                    S[top] = a2
                                                    top = top + 1
                                                    S[top] = a3
                                                    pc = pc + 24
                                                end
                                            else
                                                local g = e[K[C[pc + 1]]]
                                                local f = g[K[C[pc + 2]]]
                                                local kind = C[pc + 4]
                                                local ld = C[pc + 5]
                                                local rd = C[pc + 6]
                                                local x = (ld > 0) and S[base + ld] or K[-ld]
                                                local y = (rd > 0) and S[base + rd] or K[-rd]
                                                local arg
                                                if kind == 13 then arg = x + y
                                                elseif kind == 14 then arg = x - y
                                                elseif kind == 15 then arg = x * y
                                                elseif kind == 16 then arg = x / y
                                                elseif kind == 17 then arg = x % y
                                                elseif kind == 18 then arg = x ^ y
                                                else arg = x .. y end
                                                if type(f) == "function" and not closure_info[f] and not special_native[f] then
                                                    last_native_fn = f
                                                    top = top + 1
                                                    S[top] = f(arg)
                                                    pc = pc + C[pc + 3]
                                                else
                                                    top = top + 1
                                                    S[top] = f
                                                    S[base + C[pc + 9]] = top
                                                    top = top + 1
                                                    S[top] = arg
                                                    pc = pc + C[pc + 3] - 4
                                                end
                                            end
                                        else
                                            if op == 230 then
                                                if S[base + C[pc + 1]] ~= nil then
                                                    pc = C[pc + 2]
                                                else
                                                    pc = pc + (C[pc + 3] > 0 and C[pc + 3] or 8)
                                                end
                                            elseif op == 231 then
                                                local f = e[K[C[pc + 1]]]
                                                local a = S[base + C[pc + 2]]
                                                local nres = C[pc + 4]
                                                local fci = closure_info[f]
                                                if fci and not fci[1].isvararg and
                                                   (not limits.maxCallDepth or fi < limits.maxCallDepth) then
                                                    local cp = fci[1]
                                                    local fpos = top + 1
                                                    S[fpos] = a
                                                    local cmax = cp.maxreg
                                                    for j = 2, cmax do S[fpos + j - 1] = nil end
                                                    cur.pc = pc + 16
                                                    cur.line = p.lines and p.lines[pc]
                                                    frames[fi] = cur
                                                    local nfree = free_frame_count
                                                    local frame
                                                    if nfree > 0 then
                                                        frame = free_frames[nfree]
                                                        free_frames[nfree] = nil
                                                        free_frame_count = nfree - 1
                                                    else
                                                        frame = {}
                                                    end
                                                    local cenv = fci[2]
                                                    if fci[3] and getfenv then cenv = getfenv(f) end
                                                    frame.p = cp
                                                    frame.ups = fci
                                                    frame.base = fpos
                                                    frame.pc = 1
                                                    frame.ret_sp = top
                                                    frame.wanted = nres
                                                    frame.va = nil
                                                    frame.env = cenv
                                                    frame.cl = f
                                                    frame.line = nil
                                                    frame.callname = p.callnames and p.callnames[pc]
                                                    frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
                                                    cur = frame
                                                    fi = fi + 1
                                                    frames[fi] = cur
                                                    trace.cur = cur
                                                    trace.fi = fi
                                                    p = cp
                                                    C = cp.code
                                                    K = cp.consts
                                                    U = fci
                                                    e = cenv
                                                    base = fpos - 1
                                                    maxreg = cmax
                                                    va = nil
                                                    pc = cp.entry or 1
                                                    top = fpos + cmax - 1
                                                elseif not fci and not special_native[f] and type(f) == "function" then
                                                    last_native_fn = f
                                                    local r = f(a)
                                                    if nres == 1 then top = top + 1; S[top] = r end
                                                    pc = pc + 16
                                                else
                                                    top = top + 1
                                                    S[top] = f
                                                    S[base + C[pc + 5]] = top
                                                    top = top + 1
                                                    S[top] = a
                                                    pc = pc + 12
                                                end
                                            elseif op == 232 then
                                                local f = e[K[C[pc + 1]]]
                                                local a = S[base + C[pc + 2]]
                                                local b = S[base + C[pc + 3]]
                                                local nres = C[pc + 4]
                                                local fci = closure_info[f]
                                                if fci and not fci[1].isvararg and
                                                   (not limits.maxCallDepth or fi < limits.maxCallDepth) then
                                                    local cp = fci[1]
                                                    local fpos = top + 1
                                                    S[fpos] = a
                                                    S[fpos + 1] = b
                                                    local cmax = cp.maxreg
                                                    for j = 3, cmax do S[fpos + j - 1] = nil end
                                                    cur.pc = pc + 20
                                                    cur.line = p.lines and p.lines[pc]
                                                    frames[fi] = cur
                                                    local nfree = free_frame_count
                                                    local frame
                                                    if nfree > 0 then
                                                        frame = free_frames[nfree]
                                                        free_frames[nfree] = nil
                                                        free_frame_count = nfree - 1
                                                    else
                                                        frame = {}
                                                    end
                                                    local cenv = fci[2]
                                                    if fci[3] and getfenv then cenv = getfenv(f) end
                                                    frame.p = cp
                                                    frame.ups = fci
                                                    frame.base = fpos
                                                    frame.pc = 1
                                                    frame.ret_sp = top
                                                    frame.wanted = nres
                                                    frame.va = nil
                                                    frame.env = cenv
                                                    frame.cl = f
                                                    frame.line = nil
                                                    frame.callname = p.callnames and p.callnames[pc]
                                                    frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
                                                    cur = frame
                                                    fi = fi + 1
                                                    frames[fi] = cur
                                                    trace.cur = cur
                                                    trace.fi = fi
                                                    p = cp
                                                    C = cp.code
                                                    K = cp.consts
                                                    U = fci
                                                    e = cenv
                                                    base = fpos - 1
                                                    maxreg = cmax
                                                    va = nil
                                                    pc = cp.entry or 1
                                                    top = fpos + cmax - 1
                                                elseif not fci and not special_native[f] and type(f) == "function" then
                                                    last_native_fn = f
                                                    local r = f(a, b)
                                                    if nres == 1 then top = top + 1; S[top] = r end
                                                    pc = pc + 20
                                                else
                                                    top = top + 1
                                                    S[top] = f
                                                    S[base + C[pc + 5]] = top
                                                    top = top + 1
                                                    S[top] = a
                                                    top = top + 1
                                                    S[top] = b
                                                    pc = pc + 16
                                                end
                                            elseif op == 233 then
                                                local kind = C[pc + 2]
                                                local rk = C[pc + 4]
                                                local x = S[base + C[pc + 9]]
                                                local y = (rk == 1) and K[C[pc + 10]]
                                                          or S[base + C[pc + 10]]
                                                local arg
                                                if kind == 13 then arg = x + y
                                                elseif kind == 14 then arg = x - y
                                                elseif kind == 15 then arg = x * y
                                                elseif kind == 16 then arg = x / y
                                                elseif kind == 17 then arg = x % y
                                                else arg = x ^ y end
                                                local f = U[C[pc + 1] + 4].v
                                                local nres = C[pc + 7]
                                                local fci = closure_info[f]
                                                if fci and not fci[1].isvararg and
                                                   (not limits.maxCallDepth or fi < limits.maxCallDepth) then
                                                    local cp = fci[1]
                                                    local fpos = top + 1
                                                    S[fpos] = arg
                                                    local cmax = cp.maxreg
                                                    for j = 2, cmax do S[fpos + j - 1] = nil end
                                                    cur.pc = pc + 24
                                                    cur.line = p.lines and p.lines[pc]
                                                    frames[fi] = cur
                                                    local nfree = free_frame_count
                                                    local frame
                                                    if nfree > 0 then
                                                        frame = free_frames[nfree]
                                                        free_frames[nfree] = nil
                                                        free_frame_count = nfree - 1
                                                    else
                                                        frame = {}
                                                    end
                                                    local cenv = fci[2]
                                                    if fci[3] and getfenv then cenv = getfenv(f) end
                                                    frame.p = cp
                                                    frame.ups = fci
                                                    frame.base = fpos
                                                    frame.pc = 1
                                                    frame.ret_sp = top
                                                    frame.wanted = nres
                                                    frame.va = nil
                                                    frame.env = cenv
                                                    frame.cl = f
                                                    frame.line = nil
                                                    frame.callname = p.callnames and p.callnames[pc]
                                                    frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
                                                    cur = frame
                                                    fi = fi + 1
                                                    frames[fi] = cur
                                                    trace.cur = cur
                                                    trace.fi = fi
                                                    p = cp
                                                    C = cp.code
                                                    K = cp.consts
                                                    U = fci
                                                    e = cenv
                                                    base = fpos - 1
                                                    maxreg = cmax
                                                    va = nil
                                                    pc = cp.entry or 1
                                                    top = fpos + cmax - 1
                                                elseif not fci and not special_native[f] and type(f) == "function" then
                                                    last_native_fn = f
                                                    local r = f(arg)
                                                    if nres == 1 then top = top + 1; S[top] = r end
                                                    pc = pc + 24
                                                else
                                                    top = top + 1
                                                    S[top] = f
                                                    S[base + C[pc + 5]] = top
                                                    top = top + 1
                                                    S[top] = arg
                                                    pc = pc + 20
                                                end
                                            elseif op == 234 then
                                                -- `return f(a, b, c)` for an
                                                -- upvalue f: evaluate the three
                                                -- arguments first, since the
                                                -- relocation overwrites their
                                                -- registers, then switch the
                                                -- frame in place.
                                                local a1, a2, a3
                                                for i = 1, 3 do
                                                    local at = pc + 8 + (i - 1) * 3
                                                    local kind = C[at]
                                                    local v
                                                    if kind == 0 then
                                                        v = S[base + C[at + 1]]
                                                    elseif kind == 1 then
                                                        v = K[C[at + 1]]
                                                    else
                                                        local d1, d2 = C[at + 1], C[at + 2]
                                                        local x = (d1 > 0) and S[base + d1] or K[-d1]
                                                        local y = (d2 > 0) and S[base + d2] or K[-d2]
                                                        if kind == 13 then v = x + y
                                                        elseif kind == 14 then v = x - y
                                                        elseif kind == 15 then v = x * y
                                                        elseif kind == 16 then v = x / y
                                                        elseif kind == 17 then v = x % y
                                                        elseif kind == 18 then v = x ^ y
                                                        else v = x .. y end
                                                    end
                                                    if i == 1 then a1 = v
                                                    elseif i == 2 then a2 = v
                                                    else a3 = v end
                                                end
                                                local f = U[C[pc + 1] + 4].v
                                                local fci = closure_info[f]
                                                if limits.maxArgs and limits.maxArgs < 3 then
                                                    error("too many arguments", 0)
                                                end
                                                if fci and not fci[1].isvararg and
                                                   (not limits.maxCallDepth or fi < limits.maxCallDepth) then
                                                    local cp = fci[1]
                                                    local cmax = cp.maxreg
                                                    S[base + 1] = a1
                                                    if cmax >= 2 then S[base + 2] = a2 end
                                                    if cmax >= 3 then S[base + 3] = a3 end
                                                    for j = 4, cmax do S[base + j] = nil end
                                                    local cenv = fci[2]
                                                    if fci[3] and getfenv then cenv = getfenv(f) end
                                                    cur.p = cp
                                                    cur.ups = fci
                                                    cur.base = base + 1
                                                    cur.pc = 1
                                                    cur.va = nil
                                                    cur.env = cenv
                                                    cur.cl = f
                                                    cur.line = nil
                                                    cur.callname = p.callnames and p.callnames[pc]
                                                    cur.callwhat = p.callnamewhat and p.callnamewhat[pc]
                                                    p = cp
                                                    C = cp.code
                                                    K = cp.consts
                                                    U = fci
                                                    e = cenv
                                                    maxreg = cmax
                                                    top = base + cmax
                                                    pc = cp.entry or 1
                                                else
                                                    top = top + 1
                                                    S[top] = f
                                                    S[base + C[pc + 3]] = top
                                                    top = top + 1
                                                    S[top] = a1
                                                    top = top + 1
                                                    S[top] = a2
                                                    top = top + 1
                                                    S[top] = a3
                                                    pc = pc + C[pc + 2] - 4
                                                end
                                            elseif op == 235 then
                                                -- `acc = acc + t1[k] * t2[k][j]`
                                                -- followed by the numeric-for
                                                -- step. The reads stay in
                                                -- source order; nothing touches
                                                -- the expression stack.
                                                local acc = base + C[pc + 1]
                                                local t1 = S[base + C[pc + 2]]
                                                local t2 = S[base + C[pc + 3]]
                                                local k = S[base + C[pc + 4]]
                                                local j = S[base + C[pc + 5]]
                                                local accv = S[acc]
                                                local a = t1[k]
                                                local v = t2[k][j]
                                                S[acc] = accv + a * v
                                                local r = base + C[pc + 6]
                                                local step = S[r + 2]
                                                local limit = S[r + 1]
                                                local idx = S[r] + step
                                                if (step > 0 and idx <= limit) or
                                                   (step < 0 and idx >= limit) then
                                                    S[r] = idx
                                                    S[base + C[pc + 7]] = idx
                                                    local nxt = C[pc + 8]
                                                    if nxt ~= pc then pc = nxt end
                                                else
                                                    pc = pc + C[pc + 9]
                                                end
                                            elseif op == 236 then
                                                -- `acc = acc + t1[i][k] *
                                                -- t2[k][j]` plus the numeric-for
                                                -- step. Both two-level reads
                                                -- happen in source order and
                                                -- never touch the expression
                                                -- stack.
                                                local acc = base + C[pc + 1]
                                                local t1 = S[base + C[pc + 2]]
                                                local t2 = S[base + C[pc + 3]]
                                                local i = S[base + C[pc + 4]]
                                                local k1 = S[base + C[pc + 5]]
                                                local k2 = S[base + C[pc + 6]]
                                                local j = S[base + C[pc + 7]]
                                                local accv = S[acc]
                                                local x = t1[i][k1]
                                                local y = t2[k2][j]
                                                S[acc] = accv + x * y
                                                local r = base + C[pc + 8]
                                                local step = S[r + 2]
                                                local limit = S[r + 1]
                                                local idx = S[r] + step
                                                if (step > 0 and idx <= limit) or
                                                   (step < 0 and idx >= limit) then
                                                    S[r] = idx
                                                    S[base + C[pc + 9]] = idx
                                                    local nxt = C[pc + 10]
                                                    if nxt ~= pc then pc = nxt end
                                                else
                                                    pc = pc + C[pc + 11]
                                                end
                                            elseif op == 237 then
                                                -- `dx = x[j] - x[i]`,
                                                -- `dy`, `dz`, and
                                                -- `d2 = dx*dx + dy*dy +
                                                -- dz*dz` in one dispatch.
                                                -- The reads stay in source
                                                -- order.
                                                local xr = base + C[pc + 1]
                                                local yr = base + C[pc + 2]
                                                local zr = base + C[pc + 3]
                                                local ii = S[base + C[pc + 4]]
                                                local jj = S[base + C[pc + 5]]
                                                local x = S[xr]
                                                local dx = x[jj] - x[ii]
                                                local y = S[yr]
                                                local dy = y[jj] - y[ii]
                                                local z = S[zr]
                                                local dz = z[jj] - z[ii]
                                                S[base + C[pc + 6]] = dx
                                                S[base + C[pc + 7]] = dy
                                                S[base + C[pc + 8]] = dz
                                                S[base + C[pc + 9]] =
                                                    dx * dx + dy * dy + dz * dz
                                                pc = pc + C[pc + 10]
                                            elseif op == 238 then
                                                -- `vx[i] += dx*inv`,
                                                -- `vy[i] += dy*inv`,
                                                -- `vz[i] += dz*inv`, then the
                                                -- same three subtractions at
                                                -- `j`, in one dispatch.
                                                local vx = S[base + C[pc + 1]]
                                                local vy = S[base + C[pc + 2]]
                                                local vz = S[base + C[pc + 3]]
                                                local ii = S[base + C[pc + 4]]
                                                local jj = S[base + C[pc + 5]]
                                                local dx = S[base + C[pc + 6]]
                                                local dy = S[base + C[pc + 7]]
                                                local dz = S[base + C[pc + 8]]
                                                local inv = S[base + C[pc + 9]]
                                                vx[ii] = vx[ii] + dx * inv
                                                vy[ii] = vy[ii] + dy * inv
                                                vz[ii] = vz[ii] + dz * inv
                                                vx[jj] = vx[jj] - dx * inv
                                                vy[jj] = vy[jj] - dy * inv
                                                vz[jj] = vz[jj] - dz * inv
                                                pc = pc + C[pc + 10]
                                            elseif op == 239 then
                                                -- `A and B`: evaluate the
                                                -- first comparison, then the
                                                -- second only if it holds, and
                                                -- jump once. A false result
                                                -- goes to the short-circuit
                                                -- target in one dispatch.
                                                local cop = C[pc + 3]
                                                local a = S[base + C[pc + 1]]
                                                local b
                                                if C[pc + 4] == 1 then
                                                    b = S[base + C[pc + 2]]
                                                else
                                                    b = K[C[pc + 2]]
                                                end
                                                local v
                                                if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                                elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                                elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                                elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                                elseif cop == 23 then v = a == b
                                                else v = a ~= b end
                                                if not v then
                                                    pc = C[pc + 10]
                                                else
                                                    cop = C[pc + 7]
                                                    a = S[base + C[pc + 5]]
                                                    if C[pc + 8] == 1 then
                                                        b = S[base + C[pc + 6]]
                                                    else
                                                        b = K[C[pc + 6]]
                                                    end
                                                    if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
                                                    elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
                                                    elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
                                                    elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
                                                    elseif cop == 23 then v = a == b
                                                    else v = a ~= b end
                                                    if v then
                                                        pc = C[pc + 9]
                                                    else
                                                        pc = C[pc + 10]
                                                    end
                                                end
                                            elseif op == 240 then
                                                -- `t[k] = ...`: stage the
                                                -- target table and key.
                                                local t = S[base + C[pc + 1]]
                                                S[base + C[pc + 3]] =
                                                    S[base + C[pc + 2]]
                                                S[base + C[pc + 4]] = t
                                                pc = pc + 16
                                            elseif op == 241 then
                                                -- `t[k] = value`, with an
                                                -- optional CLEARREG between
                                                -- the push and the store.
                                                local v = S[base + C[pc + 1]]
                                                local adv = C[pc + 4]
                                                if adv == 12 then
                                                    local cs = base + C[pc + 5]
                                                    for i = 0, C[pc + 6] - 1 do
                                                        S[cs + i] = nil
                                                    end
                                                end
                                                local t = S[base + C[pc + 2]]
                                                t[S[base + C[pc + 3]]] = v
                                                pc = pc + adv
                                            elseif op == 242 then
                                                -- `target = target <op> t[constant]`
                                                local a = base + C[pc + 1]
                                                local t = S[base + C[pc + 2]]
                                                local v = t[K[C[pc + 3]]]
                                                local s = S[a]
                                                local kind = C[pc + 4]
                                                if kind == 13 then s = s + v
                                                elseif kind == 14 then s = s - v
                                                elseif kind == 15 then s = s * v
                                                elseif kind == 16 then s = s / v
                                                elseif kind == 17 then s = s % v
                                                elseif kind == 18 then s = s ^ v
                                                else s = s .. v end
                                                S[a] = s
                                                pc = pc + 24
                                            elseif op == 243 then
                                                -- Clear a scope but keep r.
                                                local c = base + C[pc + 1]
                                                local n = C[pc + 2]
                                                local r = base + C[pc + 3]
                                                local keep = S[r]
                                                for i = 0, n - 1 do
                                                    S[c + i] = nil
                                                end
                                                if r >= c and r < c + n then
                                                    S[r] = keep
                                                end
                                                pc = pc + 12
                                            elseif op == 244 then
                                                -- `target = target <op> cell`
                                                local a = base + C[pc + 1]
                                                local cell = S[base + C[pc + 2]]
                                                local v = S[a]
                                                local kind = C[pc + 4]
                                                if kind == 13 then v = v + cell.v
                                                elseif kind == 14 then v = v - cell.v
                                                elseif kind == 15 then v = v * cell.v
                                                elseif kind == 16 then v = v / cell.v
                                                elseif kind == 17 then v = v % cell.v
                                                elseif kind == 18 then v = v ^ cell.v
                                                else v = v .. cell.v end
                                                S[a] = v
                                                pc = pc + 16
                                            elseif op == 245 then
                                                -- numeric `for` step plus
                                                -- `target = target + cell`
                                                local r = base + C[pc + 1]
                                                local step = S[r + 2]
                                                local limit = S[r + 1]
                                                local idx = S[r] + step
                                                if (step > 0 and idx <= limit) or
                                                   (step < 0 and idx >= limit) then
                                                    S[r] = idx
                                                    S[base + C[pc + 2]] = idx
                                                    local b = C[pc + 3]
                                                    trace[1] = b
                                                    local a = base + C[b + 1]
                                                    local cell = S[base + C[b + 2]]
                                                    S[a] = S[a] + cell.v
                                                    local nxt = b + 16
                                                    if nxt ~= pc then pc = nxt end
                                                else
                                                    pc = pc + 4
                                                end
                                            elseif op == 246 then
                                                -- `target = target <op> upvalue`
                                                local a = base + C[pc + 1]
                                                local uv = U[C[pc + 2] + 4]
                                                local v = S[a]
                                                local kind = C[pc + 4]
                                                if kind == 13 then v = v + uv.v
                                                elseif kind == 14 then v = v - uv.v
                                                elseif kind == 15 then v = v * uv.v
                                                elseif kind == 16 then v = v / uv.v
                                                elseif kind == 17 then v = v % uv.v
                                                elseif kind == 18 then v = v ^ uv.v
                                                else v = v .. uv.v end
                                                S[a] = v
                                                pc = pc + 16
                                            elseif op == 247 then
                                                -- numeric `for` step plus
                                                -- `target = target + upvalue`
                                                local r = base + C[pc + 1]
                                                local step = S[r + 2]
                                                local limit = S[r + 1]
                                                local idx = S[r] + step
                                                if (step > 0 and idx <= limit) or
                                                   (step < 0 and idx >= limit) then
                                                    S[r] = idx
                                                    S[base + C[pc + 2]] = idx
                                                    local b = C[pc + 3]
                                                    trace[1] = b
                                                    local a = base + C[b + 1]
                                                    S[a] = S[a] + U[C[b + 2] + 4].v
                                                    local nxt = b + 16
                                                    if nxt ~= pc then pc = nxt end
                                                else
                                                    pc = pc + 4
                                                end
                                            else
                                                error("bad fused bytecode", 0)
                                            end
                                        end
                                    end
                                end
                                end
                            end
                        end
                    end
                end
            end

        else
            if op < 26 then
                if op < 13 then
                    if op < 6 then
                        if op < 3 then
                            if op == 1 then
                            local k = K[C[pc + 1]]
                            top = top + 1
                            S[top] = k
                            pc = pc + 4
                            elseif op == 2 then
                            top = top + 1
                            S[top] = (C[pc + 1] == 1)
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 3 then
                            local n = C[pc + 1]
                            for i = 1, n do
                                top = top + 1
                                S[top] = nil
                            end
                            pc = pc + 4
                            elseif op == 4 then
                            top = top + 1
                            S[top] = S[base + C[pc + 1]]
                            pc = pc + 4
                            elseif op == 5 then
                            S[base + C[pc + 1]] = S[top]
                            S[top] = nil
                            top = top - 1
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    else
                        if op < 9 then
                            if op == 6 then
                            local cell = S[base + C[pc + 1]]
                            top = top + 1
                            S[top] = cell.v
                            pc = pc + 4
                            elseif op == 7 then
                            local cell = S[base + C[pc + 1]]
                            cell.v = S[top]
                            S[top] = nil
                            top = top - 1
                            pc = pc + 4
                            elseif op == 8 then
                            local i = base + C[pc + 1]
                            S[i] = { v = S[i] }
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 9 then
                            top = top + 1
                            S[top] = U[C[pc + 1] + 4].v
                            pc = pc + 4
                            elseif op == 10 then
                            U[C[pc + 1] + 4].v = S[top]
                            S[top] = nil
                            top = top - 1
                            pc = pc + 4
                            elseif op == 11 then
                            top = top + 1
                            S[top] = e[K[C[pc + 1]]]
                            pc = pc + 4
                            elseif op == 12 then
                            e[K[C[pc + 1]]] = S[top]
                            S[top] = nil
                            top = top - 1
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    end
                else
                    if op < 19 then
                        if op < 15 then
                            if op == 13 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a + b
                            pc = pc + 4
                            elseif op == 14 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a - b
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 15 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a * b
                            pc = pc + 4
                            elseif op == 16 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a / b
                            pc = pc + 4
                            elseif op == 17 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a % b
                            pc = pc + 4
                            elseif op == 18 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a ^ b
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    else
                        if op < 22 then
                            if op == 19 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a .. b
                            pc = pc + 4
                            elseif op == 20 then
                            S[top] = -S[top]
                            pc = pc + 4
                            elseif op == 21 then
                            S[top] = not S[top]
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 22 then
                            S[top] = #S[top]
                            pc = pc + 4
                            elseif op == 23 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = compare_op(op, a, b)
                            pc = pc + 4
                            elseif op == 24 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = compare_op(op, a, b)
                            pc = pc + 4
                            elseif op == 25 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = compare_op(op, a, b)
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    end
                end
            else
                if op < 38 then
                    if op < 31 then
                        if op < 28 then
                            if op == 26 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = compare_op(op, a, b)
                            pc = pc + 4
                            elseif op == 27 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = compare_op(op, a, b)
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 28 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = compare_op(op, a, b)
                            pc = pc + 4
                            elseif op == 29 then
                            if not S[top] then
                                pc = C[pc + 1]
                            else
                                S[top] = nil
                                top = top - 1
                                pc = pc + 4
                            end
                            elseif op == 30 then
                            if S[top] then
                                pc = C[pc + 1]
                            else
                                S[top] = nil
                                top = top - 1
                                pc = pc + 4
                            end
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    else
                        if op < 34 then
                            if op == 31 then
                            local v = S[top]
                            S[top] = nil
                            top = top - 1
                            if not v then
                                pc = C[pc + 1]
                            else
                                pc = pc + 4
                            end
                            elseif op == 32 then
                            pc = C[pc + 1]
                            elseif op == 33 then
                            local mreg = C[pc + 1]
                            local nres = C[pc + 2]
                            local tail = C[pc + 3] == 1
                            local fpos = S[base + mreg]
                            local f = S[fpos]
                            local nargs = top - fpos
                            local call_top = top
                            local ret_sp = fpos - 1
                            local fci = closure_info[f]
                            local cname = p.callnames and p.callnames[pc]
                            local cwhat = p.callnamewhat and p.callnamewhat[pc]

                            if limits.maxArgs and nargs > limits.maxArgs then
                                error("too many arguments", 0)
                            end
                            if limits.maxStack and top > limits.maxStack then
                                error("stack limit exceeded", 0)
                            end

                            if fci then
                                if not tail and limits.maxCallDepth and
                                   fi >= limits.maxCallDepth then
                                    error("stack overflow", 0)
                                end
                                local cp = fci[1]
                                local cpups = fci
                                local cva = nil
                                if cp.isvararg then
                                    local nv = nargs - cp.numparams
                                    if nv > 0 then
                                        cva = { n = nv }
                                        for j = 1, nv do
                                            cva[j] = S[fpos + cp.numparams + j]
                                        end
                                    end
                                end

                                -- A tail call reuses the frame, so it must also reuse the
                                -- frame's original stack region. Moving the function and its
                                -- arguments down to `base` keeps `top` bounded; otherwise the
                                -- base creeps upward on every iteration and deep tail
                                -- recursion eventually trips maxStack.
                                local np = cp.numparams
                                local cmax = cp.maxreg
                                if tail then
                                    -- Copy parameters straight to their final registers.
                                    -- S[fpos] held the callee and is dead once cur.cl is set,
                                    -- so there is no need to move it or copy args twice.
                                    if fpos ~= base + 1 then
                                        for j = 1, np do
                                            if j <= nargs then S[base + j] = S[fpos + j]
                                            else S[base + j] = nil end
                                        end
                                        fpos = base + 1
                                    else
                                        for j = 1, np do
                                            if j <= nargs then S[fpos + j - 1] = S[fpos + j]
                                            else S[fpos + j - 1] = nil end
                                        end
                                    end
                                else
                                    for j = 1, np do
                                        if j <= nargs then
                                            S[fpos + j - 1] = S[fpos + j]
                                        else
                                            S[fpos + j - 1] = nil
                                        end
                                    end
                                end
                                for j = np + 1, cmax do
                                    S[fpos + j - 1] = nil
                                end
                                if cp.vararg_arg then
                                    S[fpos + cp.vararg_arg - 1] = cva or { n = 0 }
                                end

                                local cenv = fci[2]
                                if fci[3] and getfenv then
                                    cenv = getfenv(f)
                                end

                                local call_ret_sp = tail and cur.ret_sp or ret_sp
                                local call_wanted = tail and cur.wanted or nres
                                if tail then
                                    -- Reuse the current frame table for a tail call.
                                    cur.p = cp
                                    cur.ups = cpups
                                    cur.base = fpos
                                    cur.pc = 1
                                    cur.ret_sp = call_ret_sp
                                    cur.wanted = call_wanted
                                    cur.va = cva
                                    cur.env = cenv
                                    cur.cl = f
                                    cur.line = nil
                                    cur.callname = cname
                                    cur.callwhat = cwhat
                                    frames[fi] = cur
                                else
                                    cur.pc = pc + 4
                                    cur.line = p.lines and p.lines[pc]
                                    frames[fi] = cur
                                    local nfree = free_frame_count
                                    local frame
                                    if nfree > 0 then
                                        frame = free_frames[nfree]
                                        free_frames[nfree] = nil
                                        free_frame_count = nfree - 1
                                    else
                                        frame = {}
                                    end
                                    frame.p = cp
                                    frame.ups = cpups
                                    frame.base = fpos
                                    frame.pc = 1
                                    frame.ret_sp = call_ret_sp
                                    frame.wanted = call_wanted
                                    frame.va = cva
                                    frame.env = cenv
                                    frame.cl = f
                                    frame.line = nil
                                    frame.callname = cname
                                    frame.callwhat = cwhat
                                    cur = frame
                                    fi = fi + 1
                                    frames[fi] = cur
                                end
                                trace.cur = cur
                                trace.fi = fi

                                p = cp
                                C = cp.code
                                K = cp.consts
                                U = cpups
                                e = cenv
                                base = fpos - 1
                                maxreg = cmax
                                va = cva
                                pc = cp.entry or 1
                                top = fpos + cmax - 1
                            else
                                local sp = special_native[f]
                                if not sp then
                                    last_native_fn = f
                                    if nres == 1 then
                                        local r
                                        if nargs == 1 then
                                            r = f(S[fpos + 1])
                                        elseif nargs == 2 then
                                            r = f(S[fpos + 1], S[fpos + 2])
                                        elseif nargs == 3 then
                                            r = f(S[fpos + 1], S[fpos + 2], S[fpos + 3])
                                        elseif nargs == 0 then
                                            r = f()
                                        else
                                            r = f(unpack(S, fpos + 1, top))
                                        end
                                        top = ret_sp + 1
                                        S[top] = r
                                    elseif nres == 0 then
                                        if nargs == 1 then
                                            f(S[fpos + 1])
                                        elseif nargs == 2 then
                                            f(S[fpos + 1], S[fpos + 2])
                                        elseif nargs == 3 then
                                            f(S[fpos + 1], S[fpos + 2], S[fpos + 3])
                                        elseif nargs == 0 then
                                            f()
                                        else
                                            f(unpack(S, fpos + 1, top))
                                        end
                                        top = ret_sp
                                    else
                                        local rs
                                        if nargs == 0 then
                                            rs = pack(f())
                                        elseif nargs == 1 then
                                            rs = pack(f(S[fpos + 1]))
                                        elseif nargs == 2 then
                                            rs = pack(f(S[fpos + 1], S[fpos + 2]))
                                        elseif nargs == 3 then
                                            rs = pack(f(S[fpos + 1], S[fpos + 2], S[fpos + 3]))
                                        else
                                            rs = pack(f(unpack(S, fpos + 1, top)))
                                        end
                                        if limits.maxReturns and rs.n > limits.maxReturns then
                                            error("too many return values", 0)
                                        end
                                        top = ret_sp
                                        if nres < 0 then
                                            for j = 1, rs.n do
                                                S[ret_sp + j] = rs[j]
                                            end
                                            top = ret_sp + rs.n
                                        else
                                            for j = 1, nres do
                                                S[ret_sp + j] = rs[j]
                                            end
                                            top = ret_sp + nres
                                        end
                                    end
                                elseif sp == 1 then
                                    local arg = (nargs == 0) and 1 or S[fpos + 1]
                                    local r = sandbox_getfenv(arg, e, frames, fi)
                                    top = ret_sp
                                    if nres ~= 0 then
                                        top = top + 1
                                        S[top] = r
                                        for j = 2, nres do
                                            top = top + 1
                                            S[top] = nil
                                        end
                                    end
                                elseif sp == 2 then
                                    if nargs < 2 then
                                        error("bad argument count to 'setfenv'", 0)
                                    end
                                    local r, new_e = sandbox_setfenv(S[fpos + 1], S[fpos + 2], frames, fi)
                                    if new_e then
                                        e = new_e
                                    end
                                    top = ret_sp
                                    if nres ~= 0 then
                                        top = top + 1
                                        S[top] = r
                                        for j = 2, nres do
                                            top = top + 1
                                            S[top] = nil
                                        end
                                    end
                                elseif sp == 3 then
                                    -- Reimplement `error(msg, level)` against interpreted
                                    -- frames so `level` selects the right sandbox location.
                                    last_native_fn = f
                                    local msg = S[fpos + 1]
                                    local level = S[fpos + 2]
                                    if type(msg) ~= "string" then
                                        error(msg, 0)
                                    end
                                    if type(level) ~= "number" then
                                        level = 1
                                    end
                                    if level == 0 then
                                        error(LOCATION_MARK .. msg, 0)
                                    end
                                    local idx = fi - level + 1
                                    local fr = (idx >= 1) and frames[idx] or nil
                                    local fl = fr and (idx == fi and p.lines and p.lines[pc] or fr.line)
                                    if fl then
                                        error(LOCATION_MARK ..
                                            (fr.p.displayName or fr.p.sourceName or "<string>") .. ":" .. fl ..
                                            ": " .. msg, 0)
                                    end
                                    error(LOCATION_MARK .. msg, 0)
                                elseif (sp == 4 or sp == 5) and nargs >= 1 then
                                    -- Guest pcall/xpcall must not leak host paths, whether the
                                    -- target is interpreted or a native function that calls
                                    -- back into interpreted callbacks (sort/gsub comparators).
                                    local target = S[fpos + 1]
                                    local n_tr = #pool_tr
                                    local tr
                                    if n_tr > 0 then
                                        tr = pool_tr[n_tr]
                                        pool_tr[n_tr] = nil
                                    else
                                        tr = {}
                                    end
                                    local rs = protected_call(sp == 5, target,
                                        S[fpos + 2], tr, active_trace, S, fpos, top, e, frames, fi)
                                    if #pool_tr < 8 then
                                        pool_tr[#pool_tr + 1] = tr
                                    end
                                    if rs.new_e then
                                        e = rs.new_e
                                    end
                                    top = ret_sp
                                    if nres == 0 then
                                        -- discard all results
                                    elseif nres == 1 then
                                        top = ret_sp + 1
                                        S[top] = rs[1]
                                    elseif nres < 0 then
                                        for j = 1, rs.n do
                                            S[ret_sp + j] = rs[j]
                                        end
                                        top = ret_sp + rs.n
                                    else
                                        for j = 1, nres do
                                            S[ret_sp + j] = rs[j]
                                        end
                                        top = ret_sp + nres
                                    end
                                elseif sp == 6 and nargs >= 1 then
                                    -- `select` is variadic and stack-shaped: handling it
                                    -- here avoids a host call plus unpack() per use.
                                    local k = S[fpos + 1]
                                    local nv = nargs - 1
                                    if k == "#" then
                                        if nres == 0 then
                                            top = ret_sp
                                        else
                                            S[ret_sp + 1] = nv
                                            for j = 2, nres do S[ret_sp + j] = nil end
                                            top = (nres < 0) and (ret_sp + 1) or (ret_sp + nres)
                                        end
                                    else
                                        local idx
                                        if type(k) == "number" then
                                            local kk = (k < 0) and math.ceil(k) or math.floor(k)
                                            if kk < 0 then idx = nv + kk + 1 else idx = kk end
                                        else
                                            last_native_fn = f
                                            error("bad argument #1 to 'select' (number expected, got " ..
                                                type(k) .. ")", 0)
                                        end
                                        if idx < 1 then
                                            last_native_fn = f
                                            error("bad argument #1 to 'select' (index out of range)", 0)
                                        end
                                        local count = nv - idx + 1
                                        if count < 0 then count = 0 end
                                        local first = fpos + 1 + idx
                                        if nres == 0 then
                                            top = ret_sp
                                        elseif nres == 1 then
                                            if count > 0 then S[ret_sp + 1] = S[first]
                                            else S[ret_sp + 1] = nil end
                                            top = ret_sp + 1
                                        else
                                            local want = nres
                                            if nres < 0 then
                                                want = count
                                                if limits.maxReturns and want > limits.maxReturns then
                                                    error("too many return values", 0)
                                                end
                                            end
                                            for j = 1, want do
                                                if j <= count then S[ret_sp + j] = S[first + j - 1]
                                                else S[ret_sp + j] = nil end
                                            end
                                            top = ret_sp + want
                                        end
                                    end
                                else
                                    last_native_fn = f
                                    f()
                                    top = ret_sp
                                end
                                if tail then
                                    local exprbase = base + maxreg + 1
                                    local n = top - ret_sp
                                    for j = 1, n do
                                        S[exprbase + j - 1] = S[ret_sp + j]
                                    end
                                    top = exprbase + n - 1
                                end
                                -- Function and arguments left above the results
                                -- are dead; clear them so they are not GC roots.
                                if top < call_top then
                                    for j = top + 1, call_top do
                                        S[j] = nil
                                    end
                                end
                                pc = pc + 4
                            end
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 34 then
                            local n = C[pc + 1]
                            local exprbase = base + maxreg + 1
                            local nret
                            if n < 0 then
                                nret = top - (exprbase - 1)
                            else
                                nret = n
                            end
                            if limits.maxReturns and nret > limits.maxReturns then
                                error("too many return values", 0)
                            end
                            local src = top - nret + 1
                            local dret = cur.ret_sp
                            for j = 1, nret do
                                S[dret + j] = S[src + j - 1]
                            end
                            local wanted = cur.wanted
                            local keep = nret
                            if wanted == 0 then
                                keep = 0
                            elseif wanted ~= -1 then
                                keep = wanted
                                for j = nret + 1, keep do
                                    S[dret + j] = nil
                                end
                            end
                            top = dret + keep

                            -- The callee's register window is dead after the
                            -- return. Clear it so host GC does not treat the
                            -- stale slots as roots (weak tables, pooled S).
                            local clear_to = base + maxreg
                            for j = top + 1, clear_to do
                                S[j] = nil
                            end

                            local finished = cur
                            frames[fi] = nil
                            fi = fi - 1
                            if fi == 0 then
                                active_trace = prev_trace
                                if pooled then
                                    -- Pooled records must not keep guest
                                    -- values reachable after the call returns
                                    -- (a retained upvalue array can hold a
                                    -- userdata finalizer cycle alive forever).
                                    cur.p = nil
                                    cur.ups = nil
                                    cur.env = nil
                                    cur.cl = nil
                                    cur.va = nil
                                    trace.cur = nil
                                    trace.frames = nil
                                    trace.p = nil
                                    pool_put(pool_ctx, ctx)
                                end
                                if top == 0 then
                                    return
                                end
                                if top == 1 then return S[1] end
                                if top == 2 then return S[1], S[2] end
                                if top == 3 then return S[1], S[2], S[3] end
                                return unpack(S, 1, top)
                            end
                            if free_frame_count < 64 then
                                free_frame_count = free_frame_count + 1
                                finished.p = nil
                                finished.ups = nil
                                finished.env = nil
                                finished.cl = nil
                                finished.va = nil
                                finished.callname = nil
                                finished.callwhat = nil
                                free_frames[free_frame_count] = finished
                            end

                            cur = frames[fi]
                            trace.cur = cur
                            trace.fi = fi
                            p = cur.p
                            C = p.code
                            K = p.consts
                            U = cur.ups
                            e = cur.env
                            base = cur.base - 1
                            maxreg = p.maxreg
                            va = cur.va
                            pc = cur.pc
                            elseif op == 35 then
                            local nres = C[pc + 1]
                            local n = va and va.n or 0
                            local varargCount = nres < 0 and n or nres
                            if limits.maxReturns and varargCount > limits.maxReturns then
                                error("too many return values", 0)
                            end
                            if limits.maxStack and top + varargCount > limits.maxStack then
                                error("stack limit exceeded", 0)
                            end
                            if nres < 0 then
                                for j = 1, n do
                                    top = top + 1
                                    S[top] = va[j]
                                end
                            else
                                for j = 1, nres do
                                    top = top + 1
                                    if j <= n then
                                        S[top] = va[j]
                                    else
                                        S[top] = nil
                                    end
                                end
                            end
                            pc = pc + 4
                            elseif op == 36 then
                            top = top + 1
                            S[top] = {}
                            pc = pc + 4
                            elseif op == 37 then
                            local t = S[top]
                            S[top] = t[K[C[pc + 1]]]
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    end
                else
                    if op < 44 then
                        if op < 40 then
                            if op == 38 then
                            local key = S[top]
                            S[top] = nil
                            top = top - 1
                            local t = S[top]
                            S[top] = t[key]
                            pc = pc + 4
                            elseif op == 39 then
                            local val = S[top]
                            S[top] = nil
                            top = top - 1
                            local t = S[base + C[pc + 1]]
                            t[K[C[pc + 2]]] = val
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 40 then
                            local val = S[top]
                            S[top] = nil
                            top = top - 1
                            local t = S[base + C[pc + 1]]
                            local key = S[base + C[pc + 2]]
                            t[key] = val
                            pc = pc + 4
                            elseif op == 41 then
                            local t = S[top]
                            S[top] = t[K[C[pc + 1]]]
                            top = top + 1
                            S[top] = t
                            pc = pc + 4
                            elseif op == 42 then
                            local val = S[top]
                            S[top] = nil
                            top = top - 1
                            local t = S[base + C[pc + 1]]
                            t[C[pc + 2]] = val
                            pc = pc + 4
                            elseif op == 43 then
                            local t = S[base + C[pc + 1]]
                            local idx = C[pc + 2]
                            local marker = S[base + C[pc + 3]]
                            local n = top - marker
                            for j = 1, n do
                                t[idx + j - 1] = S[marker + j]
                            end
                            for j = marker + 1, top do
                                S[j] = nil
                            end
                            top = marker
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    else
                        if op < 47 then
                            if op == 44 then
                            S[base + C[pc + 1]] = top - C[pc + 2]
                            pc = pc + 4
                            elseif op == 45 then
                            local n = C[pc + 1]
                            for j = 1, n do
                                S[top] = nil
                                top = top - 1
                            end
                            pc = pc + 4
                            elseif op == 46 then
                            local r = base + C[pc + 1]
                            local idx = tonumber(S[r])
                            local limit = tonumber(S[r + 1])
                            local step = tonumber(S[r + 2])
                            if not idx or not limit or not step then
                                error("'for' values must be numbers", 0)
                            end
                            S[r] = idx
                            S[r + 1] = limit
                            S[r + 2] = step
                            if step == 0 then
                                error("'for' step is zero", 0)
                            end
                            if (step > 0 and idx > limit) or
                               (step < 0 and idx < limit) then
                                pc = C[pc + 2]
                            else
                                pc = pc + 4
                            end
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op < 49 then
                                if op == 47 then
                                local r = base + C[pc + 1]
                                local step = S[r + 2]
                                local limit = S[r + 1]
                                local idx = S[r] + step
                                if (step > 0 and idx <= limit) or
                                   (step < 0 and idx >= limit) then
                                    S[r] = idx
                                    pc = C[pc + 2]
                                else
                                    pc = pc + 4
                                end
                                elseif op == 48 then
                                local cp = p.protos[C[pc + 1]]
                                local ud = cp.updesc
                                local ups = { cp, e, false, true }
                                for j = 1, #ud do
                                    local d = ud[j]
                                    if d.instack == 1 then
                                        ups[j + 4] = S[base + d.idx]
                                    else
                                        ups[j + 4] = U[d.idx + 4]
                                    end
                                end
                                top = top + 1
                                S[top] = make_closure(cp, ups, e, false)
                                pc = pc + 4
                                else
                                    error("bad bytecode", 0)
                                end
                            else
                                if op == 49 then
                                S[base + C[pc + 1]] = S[top - C[pc + 2]]
                                pc = pc + 4
                                elseif op == 50 then
                                -- `NOP` placeholders survive in functions with a
                                -- generic `for` (the TFOR peephole matches them)
                                -- and they cluster where several locals are
                                -- declared. Walk a whole run in one dispatch.
                                repeat pc = pc + 4 until C[pc] ~= 50
                                elseif op == 51 then
                                local v = S[top]
                                S[top] = nil
                                top = top - 1
                                if v == nil then
                                    pc = C[pc + 1]
                                else
                                    pc = pc + 4
                                end
                                else
                                    error("bad bytecode", 0)
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end

-- LuaJIT 2.1 has an intermittent miscompile in the fused comparison path
-- (observed as e.g. "0.5 > -1" returning false after a large fuzz run).
-- Keep comparisons on the base opcodes when a LuaJIT runtime is present;
-- plain Lua hosts can still use the fused forms.
local has_jit = type(jit) == "table" and (jit.status == nil or jit.status() == true)

local function custom_loadstring(source, env, opts)
    if type(source) ~= "string" then
        return nil, "script must be a string"
    end
    if env == nil then
        env = {}
    elseif type(env) ~= "table" then
        return nil, "environment must be a table"
    end
    if opts ~= nil and type(opts) ~= "table" then
        return nil, "options must be a table"
    end

    local limits = {}
    for k, v in pairs(DEFAULT_LIMITS) do
        limits[k] = v
    end
    if opts then
        for k, v in pairs(opts) do
            if DEFAULT_LIMITS[k] ~= nil then
                if type(v) ~= "number" or v <= 0 or v ~= v then
                    return nil, "option '" .. tostring(k) ..
                        "' must be a positive number"
                end
                limits[k] = v
            end
        end
    end
    if #source > limits.maxSourceBytes then
        return nil, "source exceeds maxSourceBytes"
    end

    local sourceName = "<string>"
    if opts and opts.sourceName ~= nil then
        if type(opts.sourceName) ~= "string" then
            return nil, "option 'sourceName' must be a string"
        end
        sourceName = opts.sourceName
    end

    local original_source = source
    -- Runtime locations keep the caller's sourceName verbatim (the documented
    -- API); "@file" / "=name" prefixes are stripped like luaO_chunkid does.
    local displayName = sourceName
    local first_name = str_sub(sourceName, 1, 1)
    if first_name == "@" or first_name == "=" then
        displayName = str_sub(sourceName, 2)
    end
    local syntaxName = chunk_id(sourceName, original_source)

    -- Like luaL_loadfile, ignore a leading `#` line (shebang), keeping the
    -- line numbering intact.
    if str_sub(source, 1, 1) == "#" then
        local nl = str_find(source, "\n", 1, true)
        if nl then
            source = "\n" .. str_sub(source, nl + 1)
        else
            source = "\n"
        end
    end

    local function compile()
        local len = #source
        local pos = 1
        local tk = ""
        local tv = nil
        local tp = 1
        local last_tp = 1

        -- PUC's inclinenumber treats CRLF and LFCR as a single line break.
        local function newline_len(p)
            local a = str_sub(source, p, p)
            local b = str_sub(source, p + 1, p + 1)
            if (a == "\r" and b == "\n") or (a == "\n" and b == "\r") then
                return 2
            end
            return 1
        end

        local line_starts = { 1 }
        local line_pos = 1
        while line_pos <= len do
            local nl = str_find(source, "[\r\n]", line_pos)
            if not nl then
                break
            end
            line_pos = nl + newline_len(nl)
            line_starts[#line_starts + 1] = line_pos
        end

        local LOADK, LOADBOOL, LOADNIL = 1, 2, 3
        local GETLOCAL, SETLOCAL, GETCELL, SETCELL, CELL = 4, 5, 6, 7, 8
        local GETUPVAL, SETUPVAL, GETGLOBAL, SETGLOBAL = 9, 10, 11, 12
        local ADD, SUB, MUL, DIV, MOD, POW = 13, 14, 15, 16, 17, 18
        local CONCAT, UNM, NOT, LEN = 19, 20, 21, 22
        local EQ, NE, LT, LE, GT, GE = 23, 24, 25, 26, 27, 28
        local TESTF, TESTT, JMPF, JMP, CALLD = 29, 30, 31, 32, 33
        local RET, VARARG, NEWTABLE, FIELD, INDEX = 34, 35, 36, 37, 38
        local SETFIELD, SETINDEX, SELF, SETLIST, SETLISTMULTI = 39, 40, 41, 42, 43
        local MARK, POP, FORPREP, FORLOOP, CLOSURE = 44, 45, 46, 47, 48
        local PEEK, NOP, JMPNIL = 49, 50, 51

        local KWS = {
            ["and"] = true, ["break"] = true, ["do"] = true,
            ["else"] = true, ["elseif"] = true, ["end"] = true,
            ["false"] = true, ["for"] = true, ["function"] = true,
            ["goto"] = true, ["if"] = true, ["in"] = true, ["local"] = true,
            ["nil"] = true, ["not"] = true, ["or"] = true,
            ["repeat"] = true, ["return"] = true, ["then"] = true,
            ["true"] = true, ["until"] = true, ["while"] = true,
        }

        local function line_of(p)
            local lo, hi = 1, #line_starts
            while lo < hi do
                local mid = math.floor((lo + hi + 1) / 2)
                if line_starts[mid] <= p then
                    lo = mid
                else
                    hi = mid - 1
                end
            end
            return lo
        end

        local function near()
            if tk == "eof" then
                return "<eof>"
            end
            -- PUC quotes the raw lexeme for strings and numbers ("'aa'",
            -- "1.000", "[[a]]"), not the decoded value.
            if tk == "string" or tk == "number" then
                local raw = str_sub(source, tp, pos - 1)
                if raw ~= "" then
                    if #raw > 40 then
                        raw = str_sub(raw, 1, 37) .. "..."
                    end
                    return raw
                end
            end
            local s = tostring(tv or tk)
            if #s > 40 then
                s = str_sub(s, 1, 37) .. "..."
            end
            return s
        end

        local function fail(msg)
            error(syntaxName .. ":" .. line_of(tp) .. ": syntax error: " .. msg ..
                  " near '" .. near() .. "'", 0)
        end

        -- PUC caps syntactic nesting at LUAI_MAXCCALLS (200) and reports
        -- "too many syntax levels" instead of overflowing the host stack.
        local syntax_level = 0
        local function enter_syntax_level()
            syntax_level = syntax_level + 1
            if syntax_level > 200 then
                fail("chunk has too many syntax levels")
            end
        end

        local function long_open(p)
            local eq = str_match(source, "^%[(=*)%[", p)
            if eq ~= nil then
                return p + #eq + 2, eq
            end
            return nil, nil
        end

        local function skip_space()
            while true do
                local p = str_find(source, "[^ \t\r\n\f\v]", pos)
                if not p then
                    pos = len + 1
                    return
                end
                pos = p
                if str_sub(source, p, p) == "-" and
                   str_sub(source, p + 1, p + 1) == "-" then
                    local q = p + 2
                    local content, eq = long_open(q)
                    if content then
                        local close = str_find(source, "]" .. eq .. "]", content, true)
                        if not close then
                            tp = p
                            tv = "--"
                            fail("unfinished long comment")
                        end
                        pos = close + #eq + 2
                    else
                        local nl = str_find(source, "[\r\n]", q)
                        if not nl then
                            pos = len + 1
                            return
                        end
                        pos = nl + newline_len(nl)
                    end
                else
                    return
                end
            end
        end

        local esc = {
            a = "\a", b = "\b", f = "\f", n = "\n",
            r = "\r", t = "\t", v = "\v",
            ["\\"] = "\\", ['"'] = '"', ["'"] = "'",
        }

        local function read_string()
            local quote = str_sub(source, pos, pos)
            local p = pos + 1
            local start = p
            local parts = nil
            local pat = quote == '"' and '[\\"\r\n]' or "[\\'\r\n]"
            while true do
                local f = str_find(source, pat, p)
                if not f then
                    tp = pos
                    tv = quote
                    fail("unfinished string")
                end
                local ch = str_sub(source, f, f)
                if ch == quote then
                    local piece = str_sub(source, start, f - 1)
                    if parts then
                        parts[#parts + 1] = piece
                        tv = tconcat(parts)
                    else
                        tv = piece
                    end
                    pos = f + 1
                    tk = "string"
                    return
                elseif ch == "\n" or ch == "\r" then
                    tp = pos
                    tv = quote
                    fail("unfinished string")
                end

                local piece = str_sub(source, start, f - 1)
                if not parts then
                    parts = { piece }
                else
                    parts[#parts + 1] = piece
                end

                local e = str_sub(source, f + 1, f + 1)
                local rep = esc[e]
                if rep ~= nil then
                    parts[#parts + 1] = rep
                    p = f + 2
                elseif e == "\n" or e == "\r" then
                    parts[#parts + 1] = "\n"
                    p = f + 1 + newline_len(f + 1)
                elseif e == "z" then
                    -- Lua 5.2 / LuaJIT: `\z` skips the following run of
                    -- whitespace, including newlines.
                    local _, stop = str_find(source, "^[ \t\r\n\v\f]*", f + 2)
                    p = stop + 1
                elseif e >= "0" and e <= "9" then
                    local ds = str_match(source, "^%d%d?%d?", f + 1)
                    local n = tonumber(ds)
                    if n > 255 then
                        tp = f + 1
                        tv = ds
                        fail("decimal escape too large")
                    end
                    parts[#parts + 1] = str_char(n)
                    p = f + 1 + #ds
                else
                    tp = f + 1
                    tv = e
                    fail("invalid escape sequence")
                end
                start = p
            end
        end

        local function normalize_newlines(s)
            if str_find(s, "\r", 1, true) then
                s = str_gsub(s, "\r\n", "\n")
                s = str_gsub(s, "\n\r", "\n")
                s = str_gsub(s, "\r", "\n")
            end
            return s
        end

        local function read_long_string()
            local start, eq = long_open(pos)
            local close = str_find(source, "]" .. eq .. "]", start, true)
            if not close then
                tp = pos
                tv = "["
                fail("unfinished long string")
            end
            -- Long strings normalize every newline sequence to "\n".
            local s = normalize_newlines(str_sub(source, start, close - 1))
            if str_sub(s, 1, 1) == "\n" then
                s = str_sub(s, 2)
            end
            pos = close + #eq + 2
            tk = "string"
            tv = s
        end

        -- Fallback for hosts whose `tonumber` does not read hex floats.
        local function hex_float(s)
            local body = str_sub(s, 3)
            local mp, ep = str_find(body, "[pP]")
            local mant, exp = body, 0
            if mp then
                mant = str_sub(body, 1, mp - 1)
                exp = tonumber(str_sub(body, ep + 1)) or 0
            end
            local dot = str_find(mant, ".", 1, true)
            local int, frac = mant, ""
            if dot then
                int = str_sub(mant, 1, dot - 1)
                frac = str_sub(mant, dot + 1)
                if str_find(frac, ".", 1, true) then return nil end
            end
            if int == "" and frac == "" then return nil end
            if int == "" then int = "0" end
            local v = tonumber(int, 16)
            if v == nil then return nil end
            if frac ~= "" then
                local fv = tonumber(frac, 16)
                if fv == nil then return nil end
                v = v + fv / 16 ^ #frac
            end
            return v * 2 ^ exp
        end

        local function read_number()
            local p = pos
            local c = str_sub(source, p, p)
            local q

            if c == "0" then
                local c2 = str_sub(source, p + 1, p + 1)
                if c2 == "x" or c2 == "X" then
                    q = str_find(source, "[^%x%.]", p + 2) or (len + 1)
                    if str_sub(source, q, q) == "." and
                       str_sub(source, q + 1, q + 1) == "." then
                        tp = p
                        tv = str_sub(source, p, q + 1)
                        fail("malformed number")
                    end
                    -- LuaJIT accepts hexadecimal floats: `0x1p4`,
                    -- `0x1.8p-1`, `0x.8`.
                    local ec = str_sub(source, q, q)
                    if ec == "p" or ec == "P" then
                        local ep = q + 1
                        local sign = str_sub(source, ep, ep)
                        if sign == "+" or sign == "-" then ep = ep + 1 end
                        local digits = str_match(source, "^%d+", ep)
                        if not digits then
                            tp = p
                            tv = str_sub(source, p, ep)
                            fail("malformed number")
                        end
                        q = ep + #digits
                    end
                    local s = str_sub(source, p, q - 1)
                    local n = tonumber(s)
                    if n == nil then
                        n = hex_float(s)
                    end
                    if not n then
                        tp = p
                        tv = s
                        fail("malformed number")
                    end
                    pos = q
                    tk = "number"
                    tv = n
                    return
                end
            end

            if c == "." then
                q = str_find(source, "[^%d]", p + 1) or (len + 1)
            else
                q = str_find(source, "[^%d]", p) or (len + 1)
                if str_sub(source, q, q) == "." then
                    q = str_find(source, "[^%d]", q + 1) or (len + 1)
                end
            end

            -- Lua's numeral reader is greedy: every following dot belongs to
            -- the numeral, so `4..5` and `4.5.` are malformed numbers rather
            -- than a number followed by concatenation/dot.
            while str_sub(source, q, q) == "." do
                q = str_find(source, "[^%d%.]", q + 1) or (len + 1)
            end

            local e = str_sub(source, q, q)
            if e == "e" or e == "E" then
                local ep = q + 1
                local sign = str_sub(source, ep, ep)
                if sign == "+" or sign == "-" then
                    ep = ep + 1
                end
                local d = str_sub(source, ep, ep)
                if d >= "0" and d <= "9" then
                    q = str_find(source, "[^%d]", ep) or (len + 1)
                end
            end

            local s = str_sub(source, p, q - 1)
            local n = tonumber(s)
            if not n and str_find(s, ".", 1, true) then
                -- The source always uses '.'; tonumber follows the current
                -- locale, which may expect a comma.
                n = tonumber((str_gsub(s, "%.", ",")))
            end
            if not n then
                tp = p
                tv = s
                fail("malformed number")
            end
            pos = q
            tk = "number"
            tv = n
        end

        local function advance()
            last_tp = tp
            skip_space()
            tp = pos
            if pos > len then
                tk = "eof"
                tv = nil
                return
            end

            local c = str_sub(source, pos, pos)

            if c == "_" or (c >= "a" and c <= "z") or
               (c >= "A" and c <= "Z") then
                local name = str_match(source, "^[%a_][%w_]*", pos)
                pos = pos + #name
                tv = name
                if KWS[name] then
                    tk = name
                else
                    tk = "name"
                end
                return
            end

            local b = str_byte(source, pos)
            if (b >= 48 and b <= 57) or
               (c == "." and str_sub(source, pos + 1, pos + 1) >= "0" and
                str_sub(source, pos + 1, pos + 1) <= "9") then
                read_number()
                return
            end

            if c == '"' or c == "'" then
                read_string()
                return
            end

            if c == "[" then
                local content = long_open(pos)
                if content then
                    read_long_string()
                    return
                end
            end

            local c2 = str_sub(source, pos + 1, pos + 1)
            local c3 = str_sub(source, pos + 2, pos + 2)
            if c == "." and c2 == "." and c3 == "." then
                tk = "..."
                tv = "..."
                pos = pos + 3
                return
            end
            if (c == "=" and c2 == "=") or
               (c == "~" and c2 == "=") or
               (c == "<" and c2 == "=") or
               (c == ">" and c2 == "=") or
               (c == "." and c2 == ".") or
               (c == ":" and c2 == ":") then
                tk = c .. c2
                tv = tk
                pos = pos + 2
                return
            end

            if c == "+" or c == "-" or c == "*" or c == "/" or c == "%" or
               c == "^" or c == "#" or c == "<" or c == ">" or c == "=" or
               c == "(" or c == ")" or c == "[" or c == "]" or c == "{" or
               c == "}" or c == ";" or c == ":" or c == "," or c == "." then
                tk = c
                tv = c
                pos = pos + 1
                return
            end

            tv = c
            fail("unexpected character")
        end

        local function accept(kind)
            if tk == kind then
                advance()
                return true
            end
            return false
        end

        local function expect(kind)
            if tk ~= kind then
                fail("'" .. kind .. "' expected")
            end
            advance()
        end

        local all_protos = {}
        local fc

        local function new_fc(parent, isvararg, numparams)
            return {
                parent = parent,
                code = {}, lines = {}, ncode = 0,
                consts = {}, cmap = {}, kcount = 0,
                locals = {}, nlocals = 0,
                upvals = {},
                nextreg = 0, maxreg = 0,
                isvararg = isvararg, numparams = numparams,
                loop_depth = 0, loop_breaks = {},
                blocks = {},
                has_inline = false,
                has_tfor = false,
                inline_sites = {},
                callnames = {}, callnamewhat = {},
                indexnames = {}, indexwhat = {},
                opnames = {},
            }
        end

        local function emit(op, a, b, c)
            local i = fc.ncode + 1
            local co = fc.code
            co[i] = op
            co[i + 1] = a or 0
            co[i + 2] = b or 0
            co[i + 3] = c or 0
            fc.lines[i] = line_of(last_tp)
            fc.ncode = i + 3
            return i
        end

        local function here()
            return fc.ncode + 1
        end

        local function patch_target(ins, target)
            fc.code[ins + 1] = target
        end

        local function patch_b(ins, target)
            fc.code[ins + 2] = target
        end

        -- Labels are block-scoped: a goto may target a label in its own block
        -- or an enclosing one, never inside a nested function (each function
        -- has its own `fc` and therefore its own block stack).
        local function block_open()
            local b = { labels = {}, gotos = {}, tail_label = nil }
            fc.blocks[#fc.blocks + 1] = b
            return b
        end

        -- Close the innermost block. A goto still pending for a label that
        -- ended the block is the `::continue::` shape: jumping there is the
        -- same as leaving the block, so it targets the block end and skips the
        -- scope rule. Everything else moves out to the enclosing block.
        local function block_close()
            local n = #fc.blocks
            local b = fc.blocks[n]
            fc.blocks[n] = nil
            local parent = fc.blocks[n - 1]
            for i = 1, #b.gotos do
                local g = b.gotos[i]
                if b.tail_label == g.name then
                    patch_target(g.pc, here())
                elseif parent then
                    parent.gotos[#parent.gotos + 1] = g
                else
                    error(syntaxName .. ":" .. g.line ..
                          ": syntax error: no visible label '" .. g.name ..
                          "' for <goto> at line " .. g.line, 0)
                end
            end
            return b
        end

        local function patch_nres(ins, nres)
            if fc.code[ins] == VARARG then
                fc.code[ins + 1] = nres
            else
                fc.code[ins + 2] = nres
            end
        end

        -- Drop registers that went out of scope. The VM keeps its register
        -- file in one Lua table, so a stale slot would otherwise be a GC root
        -- (weak tables would keep entries alive past their lexical lifetime).
        local function emit_clearreg(first, last)
            if last >= first then
                emit(FOP.CLEARREG, first, last - first + 1, 0)
            end
        end

        local function addk(v)
            local idx = fc.cmap[v]
            if idx then
                return idx
            end
            idx = fc.kcount + 1
            fc.kcount = idx
            fc.consts[idx] = v
            fc.cmap[v] = idx
            return idx
        end

        local function reserve_reg()
            local r = fc.nextreg + 1
            fc.nextreg = r
            if r > fc.maxreg then
                fc.maxreg = r
            end
            return r
        end

        local function find_local(f, name)
            for i = f.nlocals, 1, -1 do
                local d = f.locals[i]
                if d.name == name then
                    return d
                end
            end
            return nil
        end

        local function mark_captured(desc)
            if desc.captured then
                return
            end
            desc.captured = true
            local f = desc.fc
            local co = f.code
            if desc.cell_pc then
                co[desc.cell_pc] = CELL
            end
            local acc = desc.access
            for i = 1, #acc do
                local p = acc[i]
                local op = co[p]
                if op == GETLOCAL then
                    co[p] = GETCELL
                elseif op == SETLOCAL then
                    co[p] = SETCELL
                end
            end
        end

        local function new_local(name)
            if fc.nlocals >= 200 then
                fail("function at line " .. (fc.linedefined or 0) ..
                     " has more than 200 local variables")
            end
            local d = {
                name = name,
                slot = reserve_reg(),
                captured = false,
                cell_pc = nil,
                access = {},
                func_idx = nil,
                fc = fc,
            }
            fc.nlocals = fc.nlocals + 1
            fc.locals[fc.nlocals] = d
            return d
        end

        local function emit_cell(desc)
            local p = emit(NOP, desc.slot, 0, 0)
            desc.cell_pc = p
            return p
        end

        local function emit_local_get(desc)
            local p
            if desc.captured then
                p = emit(GETCELL, desc.slot, 0, 0)
            else
                p = emit(GETLOCAL, desc.slot, 0, 0)
            end
            desc.access[#desc.access + 1] = p
            return p
        end

        local function emit_local_set(desc)
            desc.func_idx = nil
            local p
            if desc.captured then
                p = emit(SETCELL, desc.slot, 0, 0)
            else
                p = emit(SETLOCAL, desc.slot, 0, 0)
            end
            desc.access[#desc.access + 1] = p
            return p
        end

        local function find_upval(f, name)
            for i = 1, #f.upvals do
                if f.upvals[i].name == name then
                    return i
                end
            end
            return nil
        end

        local function add_upval(f, name, instack, idx)
            local old = find_upval(f, name)
            if old then
                return old
            end
            if #f.upvals >= 60 then
                fail("function at line " .. (f.linedefined or 0) ..
                     " has more than 60 upvalues")
            end
            local n = #f.upvals + 1
            f.upvals[n] = { name = name, instack = instack, idx = idx }
            return n
        end

        local function resolve_upvalue(f, name)
            local parent = f.parent
            if not parent then
                return nil
            end
            local d = find_local(parent, name)
            if d then
                mark_captured(d)
                local ui = add_upval(f, name, 1, d.slot)
                f.upvals[ui].src = d
                return ui
            end
            local ui = find_upval(parent, name)
            if not ui then
                ui = resolve_upvalue(parent, name)
            end
            if ui then
                local nui = add_upval(f, name, 0, ui)
                f.upvals[nui].src = parent.upvals[ui].src
                return nui
            end
            return nil
        end

        local function resolve_var(name)
            local d = find_local(fc, name)
            if d then
                return "local", d
            end
            local ui = find_upval(fc, name)
            if not ui then
                ui = resolve_upvalue(fc, name)
            end
            if ui then
                return "upval", ui
            end
            return "global", addk(name)
        end

        local function emit_var_get(kind, ref)
            if kind == "local" then
                emit_local_get(ref)
            elseif kind == "upval" then
                emit(GETUPVAL, ref, 0, 0)
            else
                emit(GETGLOBAL, ref, 0, 0)
            end
        end

        local function enter_scope()
            return fc.nlocals, fc.nextreg
        end

        local function leave_scope(n, r)
            emit_clearreg(r + 1, fc.maxreg)
            fc.nlocals = n
            fc.nextreg = r
        end

        -- Ends a scope without emitting CLEARREG, for a loop body whose
        -- registers are wiped once at the loop exit instead of every
        -- iteration. The wipe still happens before any value can escape.
        local function leave_scope_quiet(n, r)
            fc.nlocals = n
            fc.nextreg = r
        end

        local top_multi = false
        local last_multi_pc = nil
        local no_tail_call = false

        local compile_expr
        local compile_table
        local parse_stmt
        local compile_funcbody
        local parse_block

        local function set_multi(pc)
            top_multi = true
            last_multi_pc = pc
        end

        local function clear_multi()
            top_multi = false
            last_multi_pc = nil
        end

        local function emit_loadnil(n)
            if n > 0 then
                emit(LOADNIL, n, 0, 0)
            end
        end

        local function emit_pop(n)
            if n > 0 then
                emit(POP, n, 0, 0)
            end
        end

        -- ========================================================
        -- Post-compile peephole optimizer: fuses frequent instruction
        -- sequences into superinstructions without shifting code.
        -- ========================================================
        -- Remove dead `NOP` placeholders (uncaptured locals) before the
        -- peephole pass. At this point every instruction is exactly four
        -- numbers, so jump targets can be remapped safely. The optimizer runs
        -- afterwards and still sees fixed 4-number instructions.
        local function compact_nops(fc)
            local co = fc.code
            local n = fc.ncode
            local newpos = {}
            local out = {}
            local w = 1
            for pc = 1, n, 4 do
                newpos[pc] = w
                if co[pc] ~= NOP then
                    out[w] = co[pc]
                    out[w + 1] = co[pc + 1]
                    out[w + 2] = co[pc + 2]
                    out[w + 3] = co[pc + 3]
                    w = w + 4
                end
            end
            if w - 1 == n then
                return
            end
            -- A removed NOP maps to the next kept instruction.
            local function remap(old)
                return newpos[old] or w
            end
            for pc = 1, w - 1, 4 do
                local op = out[pc]
                if op == JMP or op == JMPF or op == TESTF or
                   op == TESTT or op == JMPNIL then
                    out[pc + 1] = remap(out[pc + 1])
                elseif op == FORPREP or op == FORLOOP then
                    out[pc + 2] = remap(out[pc + 2])
                end
            end
            local newlines = {}
            for pc = 1, n, 4 do
                local np = newpos[pc]
                if np and co[pc] ~= NOP then
                    newlines[np] = fc.lines[pc]
                end
            end
            if fc.inline_sites then
                for i = 1, #fc.inline_sites do
                    local site = fc.inline_sites[i]
                    site.start = remap(site.start)
                    site.finish = remap(site.finish)
                end
            end
            if fc.callnames then
                local names, what = {}, {}
                for old, v in pairs(fc.callnames) do
                    names[remap(old)] = v
                end
                for old, v in pairs(fc.callnamewhat) do
                    what[remap(old)] = v
                end
                fc.callnames = names
                fc.callnamewhat = what
                local inames, iwhat = {}, {}
                for old, v in pairs(fc.indexnames) do
                    inames[remap(old)] = v
                end
                for old, v in pairs(fc.indexwhat) do
                    iwhat[remap(old)] = v
                end
                fc.indexnames = inames
                fc.indexwhat = iwhat
                local opn = {}
                for old, v in pairs(fc.opnames) do
                    opn[remap(old)] = v
                end
                fc.opnames = opn
            end
            fc.code = out
            fc.lines = newlines
            fc.ncode = w - 1
        end

        local function optimize_code(co, n, owner)
            local targets = {}
            local dead = {}

            for pc = 1, n, 4 do
                local op = co[pc]
                if op == JMP or op == JMPF or op == TESTF or
                   op == TESTT or op == JMPNIL then
                    targets[co[pc + 1]] = true
                elseif op == FORPREP or op == FORLOOP then
                    targets[co[pc + 2]] = true
                end
            end

            local function can(pos, len)
                for i = 1, len - 1 do
                    local p = pos + i * 4
                    if dead[p] or targets[p] then
                        return false
                    end
                end
                return true
            end

            -- Reject jump targets anywhere in a span, while allowing dead
            -- slots: patterns that fuse already-fused instructions have
            -- expected dead slots between their live opcodes.
            local function no_targets(pos, len)
                for i = 1, len - 1 do
                    if targets[pos + i * 4] then
                        return false
                    end
                end
                return true
            end

            -- Like can(), but tolerates a jump target on the final slot.
            -- The last instruction of a fused sequence stays in place and
            -- therefore remains valid for jumps that land on it; only the
            -- fall-through path skips it.
            local function can_tail(pos, len)
                local last = pos + (len - 1) * 4
                for i = 1, len - 1 do
                    local p = pos + i * 4
                    if dead[p] then
                        return false
                    end
                    if p ~= last and targets[p] then
                        return false
                    end
                end
                return true
            end
            -- Keep a fusion from changing behaviour when a destination
            -- register aliases one of its sources.
            local function all_differ(...)
                local v = { ... }
                for i = 1, #v do
                    for j = i + 1, #v do
                        if v[i] == v[j] then return false end
                    end
                end
                return true
            end
            local function put(pos, op, a, b, c, len)
                co[pos] = op
                co[pos + 1] = a or 0
                co[pos + 2] = b or 0
                co[pos + 3] = c or 0
                for i = 1, len - 1 do
                    dead[pos + i * 4] = true
                end
                -- Keep the operand-name annotation of an arithmetic op that
                -- was folded into this fused instruction.
                if owner and owner.opnames then
                    local on = owner.opnames[pos]
                    if not on then
                        for i = 1, len - 1 do
                            on = owner.opnames[pos + i * 4]
                            if on then break end
                        end
                    end
                    if on then
                        owner.opnames[pos] = on
                    end
                end
            end

            local rr = {
                [ADD] = FOP.ADD_RR, [SUB] = FOP.SUB_RR,
                [MUL] = FOP.MUL_RR, [DIV] = FOP.DIV_RR,
                [MOD] = FOP.MOD_RR, [POW] = FOP.POW_RR,
                [EQ] = FOP.EQ_RR, [NE] = FOP.NE_RR,
                [LT] = FOP.LT_RR, [LE] = FOP.LE_RR,
                [GT] = FOP.GT_RR, [GE] = FOP.GE_RR,
            }
            local rk = {
                [ADD] = FOP.ADD_RK, [SUB] = FOP.SUB_RK,
                [MUL] = FOP.MUL_RK, [DIV] = FOP.DIV_RK,
                [MOD] = FOP.MOD_RK, [POW] = FOP.POW_RK,
                [EQ] = FOP.EQ_RK, [NE] = FOP.NE_RK,
                [LT] = FOP.LT_RK, [LE] = FOP.LE_RK,
                [GT] = FOP.GT_RK, [GE] = FOP.GE_RK,
            }
            -- Compound assignment travels as one opcode per shape; the
            -- operator kind is the base arithmetic opcode number.
            local assign_kind = {
                [ADD] = 13, [SUB] = 14, [MUL] = 15,
                [DIV] = 16, [MOD] = 17, [POW] = 18, [CONCAT] = 19,
            }
            local kop = {
                [EQ] = FOP.EQ_K, [NE] = FOP.NE_K,
                [LT] = FOP.LT_K, [LE] = FOP.LE_K,
                [GT] = FOP.GT_K, [GE] = FOP.GE_K,
            }
            if has_jit then
                -- See the LuaJIT note near custom_loadstring. Equality
                -- fusions are safe; only ordering comparisons have the
                -- intermittent upstream miscompile.
                for _, op in ipairs({ LT, LE, GT, GE }) do
                    rr[op] = nil
                    rk[op] = nil
                    kop[op] = nil
                end
            end

            local function try_stmt(pos)
                -- dest = dest + t[k .. idx]
                if pos + 28 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == CONCAT and
                   co[pos + 20] == INDEX and
                   co[pos + 24] == ADD and
                   co[pos + 28] == SETLOCAL and co[pos + 29] == co[pos + 1] and
                   can(pos, 8) then
                    put(pos, FOP.ASSIGN_ADD_INDEX_CONCAT,
                        co[pos + 1], co[pos + 5], co[pos + 13], 8)
                    co[pos + 4] = co[pos + 9]
                    return pos + 32
                end

                -- t[k .. idx] = v
                if pos + 28 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == LOADK and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == CONCAT and
                   co[pos + 16] == SETLOCAL and
                   co[pos + 20] == SETLOCAL and
                   co[pos + 24] == GETLOCAL and
                   co[pos + 28] == SETINDEX and
                   co[pos + 29] == co[pos + 21] and
                   co[pos + 30] == co[pos + 17] and
                   can(pos, 8) then
                    put(pos, FOP.SETINDEX_CONCAT_R,
                        co[pos + 1], co[pos + 25], co[pos + 9], 8)
                    co[pos + 4] = co[pos + 5]
                    return pos + 32
                end

                -- t[k] = t[k] +/- a * b  ->  one fused store
                if pos + 44 <= n and
                   co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == SETLOCAL and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 16] == GETLOCAL and co[pos + 17] == co[pos + 1] and
                   co[pos + 20] == GETLOCAL and co[pos + 21] == co[pos + 5] and
                   co[pos + 24] == INDEX and
                   co[pos + 28] == GETLOCAL and
                   co[pos + 32] == GETLOCAL and
                   co[pos + 36] == MUL and
                   (co[pos + 40] == ADD or co[pos + 40] == SUB) and
                   co[pos + 44] == SETINDEX and
                   co[pos + 45] == co[pos + 13] and
                   co[pos + 46] == co[pos + 9] and
                   can(pos, 12) then
                    put(pos, FOP.SETINDEX_ADD_MUL_RRR,
                        co[pos + 1], co[pos + 5], co[pos + 29], 12)
                    co[pos + 4] = co[pos + 33]
                    co[pos + 5] = co[pos + 40]
                    return pos + 48
                end

                -- dest = dest + num / (k + den)  ->  one fused op
                if pos + 28 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == ADD and
                   co[pos + 20] == DIV and
                   co[pos + 24] == ADD and
                   co[pos + 28] == SETLOCAL and co[pos + 29] == co[pos + 1] and
                   can(pos, 8) then
                    put(pos, FOP.ASSIGN_ADD_DIV_KPLUS, co[pos + 1], co[pos + 5], co[pos + 13], 8)
                    co[pos + 4] = co[pos + 9]
                    return pos + 32
                end

                -- local y = x * x + k  ->  one fused store
                if pos + 20 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and co[pos + 1] == co[pos + 5] and
                   co[pos + 8] == MUL and
                   co[pos + 12] == LOADK and
                   co[pos + 16] == ADD and
                   co[pos + 20] == SETLOCAL and
                   can(pos, 6) then
                    put(pos, FOP.SETLOCAL_MUL_ADD_K, co[pos + 21], co[pos + 1], co[pos + 13], 6)
                    return pos + 24
                end

                -- t[i % k] = v
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and co[pos + 12] == MOD and
                   co[pos + 16] == SETLOCAL and co[pos + 20] == SETLOCAL and
                   co[pos + 24] == GETLOCAL and co[pos + 28] == SETINDEX and
                   can(pos, 8) then
                    local t = co[pos + 1]
                    local i = co[pos + 5]
                    local kmod = co[pos + 9]
                    local ktmp = co[pos + 17]
                    local ttmp = co[pos + 21]
                    local v = co[pos + 25]
                    if co[pos + 29] == ttmp and co[pos + 30] == ktmp and
                       t ~= ttmp and t ~= ktmp and v ~= ttmp and v ~= ktmp then
                        put(pos, FOP.SETINDEX_MOD_RK, t, i, kmod, 8)
                        co[pos + 4] = v
                        return pos + 32
                    end
                end

                -- t[K] = V / t[K] = constant
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == SETLOCAL and co[pos + 12] == SETLOCAL and
                   (co[pos + 16] == GETLOCAL or co[pos + 16] == LOADK) and
                   co[pos + 20] == SETINDEX and can(pos, 6) then
                    local t = co[pos + 1]
                    local k = co[pos + 5]
                    local keytemp = co[pos + 9]
                    local basetemp = co[pos + 13]
                    local v = co[pos + 17]
                    if co[pos + 21] == basetemp and
                       co[pos + 22] == keytemp and
                       t ~= keytemp and t ~= basetemp and
                       k ~= keytemp and k ~= basetemp and
                       v ~= keytemp and v ~= basetemp then
                        if co[pos + 16] == GETLOCAL then
                            put(pos, FOP.SETINDEX_RR, t, k, v, 6)
                        else
                            put(pos, FOP.SETINDEX_RK, t, k, v, 6)
                        end
                        return pos + 24
                    end
                end

                -- t.field = V / t.field = constant
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   (co[pos + 8] == GETLOCAL or co[pos + 8] == LOADK) and
                   co[pos + 12] == SETFIELD and can(pos, 4) then
                    local t = co[pos + 1]
                    local basetemp = co[pos + 5]
                    local v = co[pos + 9]
                    local key = co[pos + 14]
                    if co[pos + 13] == basetemp and
                       t ~= basetemp and v ~= basetemp then
                        if co[pos + 8] == GETLOCAL then
                            put(pos, FOP.SETFIELD_RV, t, key, v, 4)
                        else
                            put(pos, FOP.SETFIELD_RK, t, key, v, 4)
                        end
                        return pos + 16
                    end
                end

                -- target = target + (a op b)
                if pos + 20 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and co[pos + 8] == GETLOCAL and
                   (co[pos + 12] == ADD or co[pos + 12] == SUB or co[pos + 12] == MUL) and
                   co[pos + 16] == ADD and co[pos + 20] == SETLOCAL and
                   co[pos + 21] == co[pos + 1] and can(pos, 6) then
                    local dest = co[pos + 1]
                    local a = co[pos + 5]
                    local b = co[pos + 9]
                    if dest ~= a and dest ~= b then
                        put(pos, FOP.ADD_ASSIGN_BINOP_RR, dest, a, b, 6)
                        return pos + 24
                    end
                end

                -- target = target + table[key]
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == GETLOCAL and co[pos + 12] == INDEX and
                   co[pos + 16] == ADD and co[pos + 20] == SETLOCAL and
                   co[pos + 21] == co[pos + 1] and can(pos, 6) then
                    local a = co[pos + 1]
                    local t = co[pos + 5]
                    local k = co[pos + 9]
                    if a ~= t and a ~= k and t ~= k then
                        put(pos, FOP.ASSIGN_INDEX, a, t, k, 6)
                        co[pos + 4] = 13
                        return pos + 24
                    end
                end

                -- a, b = b, a  ->  one swap
                --   GETLOCAL B ; GETLOCAL A ; SETLOCAL B ; SETLOCAL A
                -- Matched on the raw sequence, before the GETLOCAL/SETLOCAL
                -- pairs below are folded into MOVLOCAL.
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == SETLOCAL and co[pos + 12] == SETLOCAL and
                   co[pos + 9] == co[pos + 1] and co[pos + 13] == co[pos + 5] and
                   co[pos + 1] ~= co[pos + 5] and
                   can(pos, 4) then
                    put(pos, FOP.SWAP, co[pos + 1], co[pos + 5], 0, 4)
                    return pos + 16
                end

                -- s = (s + i * c) % k  ->  one fused op
                if pos + 28 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and
                   co[pos + 12] == MUL and
                   co[pos + 16] == ADD and
                   co[pos + 20] == LOADK and
                   co[pos + 24] == MOD and
                   co[pos + 28] == SETLOCAL and co[pos + 29] == co[pos + 1] and
                   can(pos, 8) then
                    put(pos, FOP.ASSIGN_MOD_ADD_MUL_RK, co[pos + 1], co[pos + 5], co[pos + 21], 8)
                    co[pos + 4] = co[pos + 9]
                    return pos + 32
                end

                -- s = (s + i) % k  ->  one fused op
                if pos + 20 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and co[pos + 8] == ADD and
                   co[pos + 12] == LOADK and co[pos + 16] == MOD and
                   co[pos + 20] == SETLOCAL and co[pos + 21] == co[pos + 1] and
                   can(pos, 6) then
                    put(pos, FOP.ASSIGN_MOD_ADD_RK, co[pos + 1], co[pos + 5], co[pos + 13], 6)
                    return pos + 24
                end

                -- target = target op operand, operand = local/constant
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 13] == co[pos + 1] and can(pos, 4) then
                    local op = co[pos + 8]
                    local kind = assign_kind[op]
                    if kind then
                        if co[pos + 4] == GETLOCAL then
                            put(pos, FOP.ASSIGN_RR, co[pos + 1], co[pos + 5], 0, 4)
                        else
                            put(pos, FOP.ASSIGN_RK, co[pos + 1], co[pos + 5], 0, 4)
                        end
                        co[pos + 4] = kind
                        return pos + 16
                    end
                end

                -- target = target op cell (captured local)
                if co[pos] == GETLOCAL and co[pos + 4] == GETCELL and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 13] == co[pos + 1] and can(pos, 4) then
                    local kind = assign_kind[co[pos + 8]]
                    if kind then
                        put(pos, FOP.ASSIGN_CELL, co[pos + 1], co[pos + 5], 0, 4)
                        co[pos + 4] = kind
                        return pos + 16
                    end
                end

                -- target = target op upvalue
                if co[pos] == GETLOCAL and co[pos + 4] == GETUPVAL and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 13] == co[pos + 1] and can(pos, 4) then
                    local kind = assign_kind[co[pos + 8]]
                    if kind then
                        put(pos, FOP.ASSIGN_UV, co[pos + 1], co[pos + 5], 0, 4)
                        co[pos + 4] = kind
                        return pos + 16
                    end
                end

                -- dest = a op b  (destination differs from the left operand)
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 13] ~= co[pos + 1] and can(pos, 4) then
                    local aop = co[pos + 8]
                    local akind = assign_kind[aop]
                    if akind then
                        if co[pos + 4] == GETLOCAL then
                            put(pos, FOP.ASSIGN_TO_RR, co[pos + 13], co[pos + 1], co[pos + 5], 4)
                        else
                            put(pos, FOP.ASSIGN_TO_RK, co[pos + 13], co[pos + 1], co[pos + 5], 4)
                        end
                        co[pos + 4] = akind
                        return pos + 16
                    end
                end

                -- target = table[key]
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == INDEX and co[pos + 12] == SETLOCAL and
                   can(pos, 4) then
                    local dest = co[pos + 13]
                    local t = co[pos + 1]
                    local k = co[pos + 5]
                    if dest ~= t and dest ~= k and t ~= k then
                        put(pos, FOP.SETLOCAL_INDEX, dest, t, k, 4)
                        return pos + 16
                    end
                end

                -- target = table.field
                if co[pos] == GETLOCAL and co[pos + 4] == FIELD and
                   co[pos + 8] == SETLOCAL and can(pos, 3) then
                    local dest = co[pos + 9]
                    local t = co[pos + 1]
                    local key = co[pos + 5]
                    if dest ~= t then
                        put(pos, FOP.SETLOCAL_FIELD, dest, t, key, 3)
                        return pos + 12
                    end
                end

                -- target = constant
                if co[pos] == LOADK and co[pos + 4] == SETLOCAL and
                   can(pos, 2) then
                    put(pos, FOP.SETLOCAL_K, co[pos + 5], co[pos + 1], 0, 2)
                    return pos + 8
                end

                -- target = boolean
                if co[pos] == LOADBOOL and co[pos + 4] == SETLOCAL and
                   can(pos, 2) then
                    put(pos, FOP.SETLOCAL_BOOL, co[pos + 5], co[pos + 1], 0, 2)
                    return pos + 8
                end

                -- local cell = { v = x }; local f = function() ... end
                --   GETLOCAL src ; SETLOCAL cellreg ; CELL cellreg ; CLOSURE proto ; SETLOCAL dest
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   co[pos + 8] == CELL and co[pos + 12] == CLOSURE and
                   co[pos + 16] == SETLOCAL and
                   co[pos + 5] == co[pos + 9] and
                   co[pos + 1] ~= co[pos + 5] and
                   co[pos + 17] ~= co[pos + 5] and
                   co[pos + 17] ~= co[pos + 1] and
                   can(pos, 5) then
                    put(pos, FOP.CLOSURE_CELL, co[pos + 5], co[pos + 1], co[pos + 17], 5)
                    co[pos + 4] = co[pos + 13]
                    return pos + 20
                end

                -- t[cell.v] = function() ... end
                --   GETLOCAL src ; SETLOCAL cellreg ; CELL cellreg ; GETLOCAL t ;
                --   GETCELL cellreg ; SETLOCAL ktmp ; SETLOCAL ttmp ; CLOSURE proto ;
                --   SETINDEX ttmp ktmp
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   co[pos + 8] == CELL and co[pos + 12] == GETLOCAL and
                   co[pos + 16] == GETCELL and co[pos + 20] == SETLOCAL and
                   co[pos + 24] == SETLOCAL and co[pos + 28] == CLOSURE and
                   co[pos + 32] == SETINDEX and
                   co[pos + 5] == co[pos + 9] and co[pos + 5] == co[pos + 17] and
                   co[pos + 33] == co[pos + 25] and
                   co[pos + 34] == co[pos + 21] and
                   co[pos + 21] ~= co[pos + 13] and
                   co[pos + 25] ~= co[pos + 13] and
                   co[pos + 13] ~= co[pos + 5] and
                   co[pos + 13] ~= co[pos + 1] and
                   can(pos, 9) then
                    put(pos, FOP.SETINDEX_CLOSURE_CELL,
                        co[pos + 5], co[pos + 1], co[pos + 13], 9)
                    co[pos + 4] = co[pos + 29]
                    return pos + 36
                end

                -- loop variable: GETLOCAL; SETLOCAL raw; CELL/NOP
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   (co[pos + 8] == NOP or co[pos + 8] == CELL) and
                   can(pos, 3) then
                    local dest = co[pos + 5]
                    local src = co[pos + 1]
                    if dest ~= src then
                        if co[pos + 8] == CELL then
                            put(pos, FOP.MOVLOCAL_CELL, dest, src, 0, 3)
                        else
                            put(pos, FOP.MOVLOCAL_NOP, dest, src, 0, 3)
                        end
                        return pos + 12
                    end
                end

                -- target = source
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   can(pos, 2) then
                    local dest = co[pos + 5]
                    local src = co[pos + 1]
                    if dest ~= src then
                        put(pos, FOP.MOVLOCAL, dest, src, 0, 2)
                        return pos + 8
                    end
                end

                return nil
            end

            local function try_expr(pos)
                -- generic for (2 variables): GETLOCAL freg .. JMPNIL_LOCAL creg
                if pos + 52 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == MARK and co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and co[pos + 16] == CALLD and
                   co[pos + 18] == 2 and co[pos + 20] == PEEK and
                   co[pos + 24] == SETLOCAL and
                   (co[pos + 28] == NOP or co[pos + 28] == CELL) and
                   co[pos + 32] == SETLOCAL and
                   (co[pos + 36] == NOP or co[pos + 36] == CELL) and
                   co[pos + 40] == FOP.MOVLOCAL and
                   co[pos + 48] == GETLOCAL and co[pos + 52] == JMPNIL and
                   can(pos, 11) and not targets[pos + 48] and not targets[pos + 52] then
                    local freg = co[pos + 1]
                    if co[pos + 9] == freg + 1 and co[pos + 13] == freg + 2 and
                       co[pos + 33] == freg + 3 and co[pos + 25] == freg + 4 and
                       co[pos + 41] == freg + 2 and co[pos + 49] == freg + 2 then
                        put(pos + 48, FOP.JMPNIL_LOCAL, freg + 2, co[pos + 53], 0, 2)
                        co[pos] = FOP.TFOR_2
                        co[pos + 1] = freg
                        co[pos + 2] = (co[pos + 28] == CELL or co[pos + 36] == CELL) and 1 or 0
                        co[pos + 3] = 0
                        return pos + 56
                    end
                end

                -- generic for (1 variable): GETLOCAL freg .. JMPNIL_LOCAL creg
                if pos + 44 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == MARK and co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and co[pos + 16] == CALLD and
                   co[pos + 18] == 1 and co[pos + 20] == PEEK and
                   co[pos + 24] == SETLOCAL and
                   (co[pos + 28] == NOP or co[pos + 28] == CELL) and
                   co[pos + 32] == FOP.MOVLOCAL and
                   co[pos + 40] == GETLOCAL and co[pos + 44] == JMPNIL and
                   can(pos, 9) and not targets[pos + 40] and not targets[pos + 44] then
                    local freg = co[pos + 1]
                    if co[pos + 9] == freg + 1 and co[pos + 13] == freg + 2 and
                       co[pos + 25] == freg + 3 and
                       co[pos + 33] == freg + 2 and co[pos + 41] == freg + 2 then
                        put(pos + 40, FOP.JMPNIL_LOCAL, freg + 2, co[pos + 45], 0, 2)
                        co[pos] = FOP.TFOR_1
                        co[pos + 1] = freg
                        co[pos + 2] = (co[pos + 28] == CELL) and 1 or 0
                        co[pos + 3] = 0
                        return pos + 48
                    end
                end

                -- `t1[k1] <cmp> t2[k2]` immediately followed by JMPF. Record
                -- comparators test fields of two objects, which cost four
                -- dispatches per term (GETLOCAL/FIELD twice, cmp, JMPF).
                if pos + 20 <= n and co[pos] == GETLOCAL and co[pos + 4] == FIELD and
                   co[pos + 8] == GETLOCAL and co[pos + 12] == FIELD and
                   co[pos + 16] >= EQ and co[pos + 16] <= GE and
                   co[pos + 20] == JMPF and can_tail(pos, 6) then
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    put(pos, FOP.JMPF_CMP_FIELDS, co[pos + 1], co[pos + 5],
                        co[pos + 21], 6)
                    co[pos + 4] = co[pos + 9]
                    co[pos + 5] = co[pos + 13]
                    co[pos + 6] = co[pos + 16]
                    return pos + 24
                end

                -- The same field pair as a value (`return a.id < b.id`).
                if pos + 16 <= n and co[pos] == GETLOCAL and co[pos + 4] == FIELD and
                   co[pos + 8] == GETLOCAL and co[pos + 12] == FIELD and
                   co[pos + 16] >= EQ and co[pos + 16] <= GE and
                   can(pos, 5) then
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    put(pos, FOP.CMP_FIELDS, co[pos + 1], co[pos + 5], 0, 5)
                    co[pos + 4] = co[pos + 9]
                    co[pos + 5] = co[pos + 13]
                    co[pos + 6] = co[pos + 16]
                    return pos + 20
                end

                -- local/local and local/constant comparison directly followed by JMPF
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] >= EQ and co[pos + 8] <= GE and
                   co[pos + 12] == JMPF and
                   can_tail(pos, 4) then
                    local kind = co[pos + 8]
                    local fused
                    if co[pos + 4] == GETLOCAL then
                        fused = FOP.JMPF_CMP_RR
                    else
                        fused = FOP.JMPF_CMP_RK
                    end
                    put(pos, fused, co[pos + 1], co[pos + 5], co[pos + 13], 4)
                    co[pos + 4] = kind
                    return pos + 16
                end

                -- local/local and local/constant comparison directly followed by TESTF/TESTT
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] >= EQ and co[pos + 8] <= GE and
                   (co[pos + 12] == TESTF or co[pos + 12] == TESTT) and
                   can_tail(pos, 4) then
                    local cop = co[pos + 8]
                    local op2
                    if co[pos + 12] == TESTF then
                        op2 = (co[pos + 4] == GETLOCAL) and FOP.TESTF_CMP_RR or FOP.TESTF_CMP_RK
                    else
                        op2 = (co[pos + 4] == GETLOCAL) and FOP.TESTT_CMP_RR or FOP.TESTT_CMP_RK
                    end
                    put(pos, op2, co[pos + 1], co[pos + 5], co[pos + 13], 4)
                    co[pos + 4] = cop
                    return pos + 16
                end

                -- t[k] = { field = local }
                --
                -- The value must be a register; the constant form is not
                -- handled here. A CLEARREG can sit between the constructor
                -- and SETINDEX when the temporary local's scope ends first
                -- (the usual shape inside a loop body); the fused op then
                -- clears those registers itself.
                if pos + 36 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == FOP.MOVLOCAL and co[pos + 12] == SETLOCAL and
                   co[pos + 16] == NEWTABLE and co[pos + 20] == SETLOCAL and
                   co[pos + 24] == GETLOCAL and
                   co[pos + 28] == SETFIELD and co[pos + 29] == co[pos + 21] and
                   co[pos + 32] == GETLOCAL and co[pos + 33] == co[pos + 21] and
                   (co[pos + 36] == SETINDEX or
                    (co[pos + 36] == FOP.CLEARREG and pos + 44 <= n and
                     co[pos + 40] == SETINDEX and not targets[pos + 40])) and
                   not targets[pos + 4] and not targets[pos + 12] and
                   not targets[pos + 16] and not targets[pos + 20] and
                   not targets[pos + 24] and not targets[pos + 28] and
                   not targets[pos + 32] and not targets[pos + 36] then
                    local t = co[pos + 1]
                    local keytemp = co[pos + 5]
                    local k = co[pos + 6]
                    local basetemp = co[pos + 13]
                    local treg = co[pos + 21]
                    local v = co[pos + 25]
                    local fkey = co[pos + 30]
                    local adv = (co[pos + 36] == SETINDEX) and 40 or 44
                    local si = pos + adv - 4
                    if co[si + 1] == basetemp and co[si + 2] == keytemp and
                       t ~= keytemp and t ~= basetemp and
                       k ~= keytemp and k ~= basetemp and
                       v ~= keytemp and v ~= basetemp and v ~= treg then
                        co[pos + 25] = fkey
                        put(pos, FOP.NEWTABLE_SETINDEX_R, t, k, v, adv / 4)
                        co[pos + 4] = adv
                        return pos + adv
                    end
                end

                -- single-field table constructor: { field = local/const }
                if pos + 16 <= n and co[pos] == NEWTABLE and
                   co[pos + 4] == SETLOCAL and
                   (co[pos + 8] == GETLOCAL or co[pos + 8] == LOADK) and
                   co[pos + 12] == SETFIELD and co[pos + 13] == co[pos + 5] and
                   not targets[pos + 4] and not targets[pos + 8] and
                   not targets[pos + 12] and not targets[pos + 16] then
                    local treg = co[pos + 5]
                    local v = co[pos + 9]
                    local k = co[pos + 14]
                    if co[pos + 8] ~= GETLOCAL or v ~= treg then
                        local op = co[pos + 8] == GETLOCAL and FOP.NEWTABLE_FIELD_R or FOP.NEWTABLE_FIELD_K
                        if co[pos + 16] == FOP.MOVLOCAL and co[pos + 18] == treg and
                           pos + 20 <= n and not targets[pos + 20] then
                            put(pos, op, k, v, co[pos + 17], 6)
                            return pos + 24
                        elseif co[pos + 16] == GETLOCAL and co[pos + 17] == treg then
                            put(pos, op, k, v, 0, 5)
                            return pos + 20
                        end
                    end
                end

                -- t[k] = { field = local } when the constructor was already
                -- folded into NEWTABLE_FIELD_R (the usual order: the
                -- constructor pass runs before this one). The result is
                -- pushed, so C == 0 and the op spans five slots.
                if pos + 32 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == FOP.MOVLOCAL and co[pos + 12] == SETLOCAL and
                   co[pos + 16] == FOP.NEWTABLE_FIELD_R and co[pos + 19] == 0 and
                   (co[pos + 36] == SETINDEX or
                    (co[pos + 36] == FOP.CLEARREG and pos + 44 <= n and
                     co[pos + 40] == SETINDEX and not targets[pos + 40])) and
                   not targets[pos + 4] and not targets[pos + 12] and
                   not targets[pos + 16] and not targets[pos + 20] and
                   not targets[pos + 24] and not targets[pos + 28] and
                   not targets[pos + 32] and not targets[pos + 36] then
                    local t = co[pos + 1]
                    local keytemp = co[pos + 5]
                    local k = co[pos + 6]
                    local basetemp = co[pos + 13]
                    local fkey = co[pos + 17]
                    local v = co[pos + 18]
                    local adv = (co[pos + 36] == SETINDEX) and 40 or 44
                    local si = pos + adv - 4
                    if co[si + 1] == basetemp and co[si + 2] == keytemp and
                       t ~= keytemp and t ~= basetemp and
                       k ~= keytemp and k ~= basetemp and
                       v ~= keytemp and v ~= basetemp then
                        put(pos, FOP.NEWTABLE_SETINDEX_R, t, k, v, adv / 4)
                        co[pos + 4] = adv
                        co[pos + 25] = fkey
                        return pos + adv
                    end
                end

                -- `{v, v + k1, v + k2}` from the original constructor
                -- sequence, before the smaller SETLIST fusions split it up.
                if pos + 60 <= n and co[pos] == NEWTABLE and
                   co[pos + 4] == SETLOCAL and
                   co[pos + 8] == MARK and co[pos + 12] == GETLOCAL and
                   co[pos + 16] == SETLIST and co[pos + 18] == 1 and
                   co[pos + 20] == MARK and co[pos + 24] == GETLOCAL and
                   co[pos + 28] == LOADK and co[pos + 32] == ADD and
                   co[pos + 36] == SETLIST and co[pos + 38] == 2 and
                   co[pos + 40] == MARK and co[pos + 44] == GETLOCAL and
                   co[pos + 48] == LOADK and co[pos + 52] == ADD and
                   co[pos + 56] == SETLIST and co[pos + 58] == 3 and
                   no_targets(pos, 15) then
                    local treg = co[pos + 5]
                    local v = co[pos + 13]
                    local k1 = co[pos + 29]
                    local k2 = co[pos + 49]
                    if co[pos + 17] == treg and co[pos + 25] == v and
                       co[pos + 37] == treg and co[pos + 45] == v and
                       co[pos + 57] == treg then
                        put(pos, FOP.NEWTABLE_LIST3_RK, treg, v, k1, 15)
                        co[pos + 4] = k2
                        return pos + 60
                    end
                end

                -- table allocation directly into local register
                if pos + 68 <= n and co[pos] == NEWTABLE and
                   co[pos + 4] == SETLOCAL and
                   co[pos + 8] == MARK and co[pos + 12] == GETLOCAL and
                   co[pos + 16] == SETLIST and co[pos + 18] == 1 and
                   co[pos + 20] == MARK and co[pos + 24] == GETLOCAL and
                   co[pos + 28] == LOADK and co[pos + 32] == ADD and
                   co[pos + 36] == SETLIST and co[pos + 38] == 2 and
                   co[pos + 40] == MARK and co[pos + 44] == GETLOCAL and
                   co[pos + 48] == LOADK and co[pos + 52] == ADD and
                   co[pos + 56] == SETLIST and co[pos + 58] == 3 and
                   co[pos + 60] == FOP.MOVLOCAL_NOP and
                   co[pos + 62] == co[pos + 5] and
                   not targets[pos + 4] and not targets[pos + 8] and
                   not targets[pos + 12] and not targets[pos + 16] and
                   not targets[pos + 20] and not targets[pos + 24] and
                   not targets[pos + 28] and not targets[pos + 32] and
                   not targets[pos + 36] and not targets[pos + 40] and
                   not targets[pos + 44] and not targets[pos + 48] and
                   not targets[pos + 52] and not targets[pos + 56] and
                   not targets[pos + 60] then
                    local treg = co[pos + 5]
                    local mreg = co[pos + 9]
                    local v = co[pos + 13]
                    local dest = co[pos + 61]
                    if co[pos + 17] == treg and co[pos + 37] == treg and
                       co[pos + 57] == treg and co[pos + 25] == v and
                       co[pos + 45] == v and v ~= treg and v ~= mreg then
                        if pos + 92 <= n and co[pos + 72] == GETLOCAL and
                           co[pos + 76] == GETLOCAL and co[pos + 77] == dest and
                           co[pos + 80] == LOADK and co[pos + 84] == INDEX and
                           co[pos + 88] == ADD and co[pos + 92] == SETLOCAL and
                           co[pos + 93] == co[pos + 73] and
                           co[pos + 96] == FOP.FORLOOP_MOV and
                           co[pos + 73] ~= dest and
                           not targets[pos + 72] and not targets[pos + 76] and
                           not targets[pos + 80] and not targets[pos + 84] and
                           not targets[pos + 88] and not targets[pos + 92] then
                            co[pos + 77] = co[pos + 81]
                            put(pos, FOP.NEWTABLE_LIST3_ADD_RK, dest, v, co[pos + 73], 24)
                            return pos + 96
                        end
                        put(pos, FOP.NEWTABLE_LIST3_ADD_RK, dest, v, 0, 18)
                        return pos + 72
                    end
                end

                if co[pos] == NEWTABLE and co[pos + 4] == SETLOCAL and
                   can(pos, 2) then
                    put(pos, FOP.NEWTABLE_LOCAL, co[pos + 5], 0, 0, 2)
                    return pos + 8
                end

                -- list constructor elements: MARK + (GETLOCAL | LOADK) + SETLIST
                if pos + 8 <= n and co[pos] == MARK and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] == SETLIST and can(pos, 3) then
                    local mreg = co[pos + 1]
                    local treg = co[pos + 9]
                    local idx = co[pos + 10]
                    local v = co[pos + 5]
                    if co[pos + 4] == GETLOCAL then
                        if v ~= mreg then
                            put(pos, FOP.SETLIST_R, treg, idx, v, 3)
                            return pos + 12
                        end
                    else
                        put(pos, FOP.SETLIST_K, treg, idx, v, 3)
                        return pos + 12
                    end
                end

                -- list constructor elements: MARK + GETLOCAL + LOADK + ADD + SETLIST
                if pos + 16 <= n and co[pos] == MARK and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and
                   co[pos + 12] == ADD and co[pos + 16] == SETLIST and
                   can(pos, 5) then
                    local mreg = co[pos + 1]
                    local treg = co[pos + 17]
                    local idx = co[pos + 18]
                    local a = co[pos + 5]
                    if a ~= mreg then
                        put(pos, FOP.SETLIST_ADD_RK, treg, idx, a, 5)
                        return pos + 20
                    end
                end

                -- constant comparison directly followed by JMPF
                if co[pos] == LOADK and co[pos + 4] >= EQ and co[pos + 4] <= GE and
                   co[pos + 8] == JMPF and can(pos, 3) then
                    local kind = co[pos + 4]
                    put(pos, FOP.JMPF_CMP_K, co[pos + 1], co[pos + 9], 0, 3)
                    co[pos + 4] = kind
                    return pos + 12
                end

                -- local/global condition
                if co[pos] == GETLOCAL and co[pos + 4] == JMPF and
                   can(pos, 2) then
                    put(pos, FOP.JMPF_LOCAL, co[pos + 1], co[pos + 5], 0, 2)
                    return pos + 8
                end
                if co[pos] == GETLOCAL and co[pos + 4] == JMPNIL and
                   can(pos, 2) then
                    put(pos, FOP.JMPNIL_LOCAL, co[pos + 1], co[pos + 5], 0, 2)
                    return pos + 8
                end

                -- `a:m(...)`: the method lookup and the call register in one
                -- dispatch. Argument-agnostic, so it also covers computed
                -- arguments and tail calls.
                if pos + 8 <= n and co[pos] == GETLOCAL and co[pos + 4] == SELF and
                   co[pos + 6] == 0 and co[pos + 7] == 0 and
                   co[pos + 8] == MARK and co[pos + 10] == 1 and
                   can(pos, 3) then
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    put(pos, FOP.METHOD_PREP, co[pos + 1], co[pos + 5],
                        co[pos + 9], 3)
                    return pos + 12
                end

                -- `t[k](...)`: the same fold for a table dispatch.
                if pos + 12 <= n and co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] == INDEX and co[pos + 12] == MARK and
                   co[pos + 14] == 0 and can(pos, 4) then
                    local ad = (co[pos + 4] == GETLOCAL) and co[pos + 5]
                               or -co[pos + 5]
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 8]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 8]
                    end
                    put(pos, FOP.CALL_INDEX_PREP, co[pos + 1], ad,
                        co[pos + 13], 4)
                    return pos + 16
                end

                -- table[key]
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] == INDEX and can(pos, 3) then
                    if co[pos + 4] == GETLOCAL then
                        put(pos, FOP.INDEX_RR, co[pos + 1], co[pos + 5], 0, 3)
                    else
                        put(pos, FOP.INDEX_RK, co[pos + 1], co[pos + 5], 0, 3)
                    end
                    return pos + 12
                end

                -- table.field
                if co[pos] == GETLOCAL and co[pos + 4] == FIELD and
                   can(pos, 2) then
                    put(pos, FOP.FIELD_R, co[pos + 1], co[pos + 5], 0, 2)
                    return pos + 8
                end

                -- global.field(a, b, c) -> 1 result
                if pos + 24 <= n and co[pos] == GETGLOBAL and co[pos + 4] == FIELD and
                   co[pos + 8] == MARK and co[pos + 10] == 0 and
                   (co[pos + 12] == GETLOCAL or co[pos + 12] == LOADK) and
                   (co[pos + 16] == GETLOCAL or co[pos + 16] == LOADK) and
                   (co[pos + 20] == GETLOCAL or co[pos + 20] == LOADK) and
                   co[pos + 24] == CALLD and co[pos + 25] == co[pos + 9] and
                   co[pos + 26] == 1 and co[pos + 27] == 0 and
                   (pos + 28 > n or co[pos + 28] ~= PEEK) and
                   can(pos, 7) then
                    local ad1 = (co[pos + 12] == GETLOCAL) and co[pos + 13] or -co[pos + 13]
                    local ad2 = (co[pos + 16] == GETLOCAL) and co[pos + 17] or -co[pos + 17]
                    local ad3 = (co[pos + 20] == GETLOCAL) and co[pos + 21] or -co[pos + 21]
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 24]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 24]
                    end
                    put(pos, FOP.CALL_GF_3, co[pos + 1], co[pos + 5], ad1, 7)
                    co[pos + 4] = ad2
                    co[pos + 5] = ad3
                    return pos + 28
                end

                -- global.field(a, b) -> 1 result
                if pos + 20 <= n and co[pos] == GETGLOBAL and co[pos + 4] == FIELD and
                   co[pos + 8] == MARK and co[pos + 10] == 0 and
                   (co[pos + 12] == GETLOCAL or co[pos + 12] == LOADK) and
                   (co[pos + 16] == GETLOCAL or co[pos + 16] == LOADK) and
                   co[pos + 20] == CALLD and co[pos + 21] == co[pos + 9] and
                   co[pos + 22] == 1 and co[pos + 23] == 0 and
                   (pos + 24 > n or co[pos + 24] ~= PEEK) and
                   can(pos, 6) then
                    local g = co[pos + 1]
                    local fld = co[pos + 5]
                    local ad1 = (co[pos + 12] == GETLOCAL) and co[pos + 13] or -co[pos + 13]
                    local ad2 = (co[pos + 16] == GETLOCAL) and co[pos + 17] or -co[pos + 17]
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 20]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 20]
                    end
                    put(pos, FOP.CALL_GF_2, g, fld, ad1, 6)
                    co[pos + 4] = ad2
                    return pos + 24
                end

                -- global.field(a) -> 1 result
                if pos + 16 <= n and co[pos] == GETGLOBAL and co[pos + 4] == FIELD and
                   co[pos + 8] == MARK and co[pos + 10] == 0 and
                   (co[pos + 12] == GETLOCAL or co[pos + 12] == LOADK) and
                   co[pos + 16] == CALLD and co[pos + 17] == co[pos + 9] and
                   co[pos + 18] == 1 and co[pos + 19] == 0 and
                   (pos + 20 > n or co[pos + 20] ~= PEEK) and
                   can(pos, 5) then
                    local g = co[pos + 1]
                    local fld = co[pos + 5]
                    local ad1 = (co[pos + 12] == GETLOCAL) and co[pos + 13] or -co[pos + 13]
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 16]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 16]
                    end
                    put(pos, FOP.CALL_GF_1, g, fld, ad1, 5)
                    return pos + 20
                end

                -- global.field, e.g. math.sqrt or string.sub
                if co[pos] == GETGLOBAL and co[pos + 4] == FIELD and
                   can(pos, 2) then
                    put(pos, FOP.GETGLOBAL_FIELD, co[pos + 1], co[pos + 5], 0, 2)
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    return pos + 8
                end

                -- local/local and local/constant arithmetic/comparison
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   rr[co[pos + 8]] and can(pos, 3) then
                    if co[pos + 4] == GETLOCAL then
                        put(pos, rr[co[pos + 8]], co[pos + 1], co[pos + 5], 0, 3)
                    else
                        put(pos, rk[co[pos + 8]], co[pos + 1], co[pos + 5], 0, 3)
                    end
                    return pos + 12
                end

                -- stack value op constant
                if co[pos] == LOADK and kop[co[pos + 4]] and can(pos, 2) then
                    put(pos, kop[co[pos + 4]], co[pos + 1], 0, 0, 2)
                    return pos + 8
                end

                -- GETUPVAL + MARK + GETLOCAL + GETLOCAL + CALLD
                if pos + 16 <= n and co[pos] == GETUPVAL and
                   co[pos + 4] == MARK and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == CALLD and
                   co[pos + 17] == co[pos + 5] and
                   co[pos + 19] == 0 and
                   (pos + 20 > n or co[pos + 20] ~= PEEK) and
                   can(pos, 5) then
                    local u = co[pos + 1]
                    local a = co[pos + 9]
                    local b = co[pos + 13]
                    local nres = co[pos + 18]
                    put(pos, FOP.CALL_U_RR2, u, a, b, 5)
                    co[pos + 4] = nres
                    return pos + 20
                end

                -- GETUPVAL + MARK + GETLOCAL + CALLD
                if pos + 12 <= n and co[pos] == GETUPVAL and
                   co[pos + 4] == MARK and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == CALLD and
                   co[pos + 13] == co[pos + 5] and
                   co[pos + 15] == 0 and
                   (pos + 16 > n or co[pos + 16] ~= PEEK) and
                   can(pos, 4) then
                    local u = co[pos + 1]
                    local a = co[pos + 9]
                    local nres = co[pos + 14]
                    put(pos, FOP.CALL_U_RR1, u, a, 0, 4)
                    co[pos + 4] = nres
                    return pos + 16
                end

                -- GETLOCAL + MARK + GETLOCAL + GETLOCAL + CALLD
                if pos + 16 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == MARK and co[pos + 6] == 0 and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == CALLD and
                   co[pos + 17] == co[pos + 5] and
                   (co[pos + 18] == 0 or co[pos + 18] == 1) and
                   co[pos + 19] == 0 and
                   (pos + 20 > n or co[pos + 20] ~= PEEK) and
                   can(pos, 5) then
                    local fn = co[pos + 1]
                    local a = co[pos + 9]
                    local b = co[pos + 13]
                    local nres = co[pos + 18]
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 16]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 16]
                    end
                    put(pos, FOP.CALL_R_RR2, fn, a, b, 5)
                    co[pos + 4] = nres
                    return pos + 20
                end

                -- GETLOCAL + MARK + GETLOCAL + CALLD
                if pos + 12 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == MARK and co[pos + 6] == 0 and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == CALLD and
                   co[pos + 13] == co[pos + 5] and
                   (co[pos + 14] == 0 or co[pos + 14] == 1) and
                   co[pos + 15] == 0 and
                   (pos + 16 > n or co[pos + 16] ~= PEEK) and
                   can(pos, 4) then
                    local fn = co[pos + 1]
                    local a = co[pos + 9]
                    local nres = co[pos + 14]
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 12]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 12]
                    end
                    put(pos, FOP.CALL_R_RR1, fn, a, 0, 4)
                    co[pos + 4] = nres
                    return pos + 16
                end

                -- GETGLOBAL + MARK + GETLOCAL + GETLOCAL + CALLD
                if pos + 16 <= n and co[pos] == GETGLOBAL and
                   co[pos + 4] == MARK and co[pos + 6] == 0 and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == CALLD and
                   co[pos + 17] == co[pos + 5] and
                   (co[pos + 18] == 0 or co[pos + 18] == 1) and
                   co[pos + 19] == 0 and
                   (pos + 20 > n or co[pos + 20] ~= PEEK) and
                   can(pos, 5) then
                    local g = co[pos + 1]
                    local a = co[pos + 9]
                    local b = co[pos + 13]
                    put(pos, FOP.CALL_G_RR2, g, a, b, 5)
                    co[pos + 4] = co[pos + 18]
                    return pos + 20
                end

                -- GETGLOBAL + MARK + GETLOCAL + CALLD
                if pos + 12 <= n and co[pos] == GETGLOBAL and
                   co[pos + 4] == MARK and co[pos + 6] == 0 and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == CALLD and
                   co[pos + 13] == co[pos + 5] and
                   (co[pos + 14] == 0 or co[pos + 14] == 1) and
                   co[pos + 15] == 0 and
                   (pos + 16 > n or co[pos + 16] ~= PEEK) and
                   can(pos, 4) then
                    local g = co[pos + 1]
                    local a = co[pos + 9]
                    put(pos, FOP.CALL_G_RR1, g, a, 0, 4)
                    co[pos + 4] = co[pos + 14]
                    return pos + 16
                end

                return nil
            end

            local pos = 1
            while pos <= n do
                if dead[pos] then
                    pos = pos + 4
                else
                    local np = try_stmt(pos)
                    if np then pos = np else pos = pos + 4 end
                end
            end

            -- Fold the per-iteration loop-variable copy into FORLOOP.
            -- The first iteration still uses the MOV instruction after FORPREP;
            -- every following iteration is copied by FORLOOP itself.
            for pc = 1, n, 4 do
                if co[pc] == FORLOOP then
                    local ctrl = co[pc + 1]
                    local body = co[pc + 2]
                    if body >= 1 and body <= n and
                       body + 12 <= n and not dead[body] then
                        local mop = co[body]
                        if (mop == FOP.MOVLOCAL or
                            mop == FOP.MOVLOCAL_NOP or
                            mop == FOP.MOVLOCAL_CELL) and
                           co[body + 2] == ctrl then
                            local dest = co[body + 1]
                            local skip = (mop == FOP.MOVLOCAL) and 8 or 12
                            if mop == FOP.MOVLOCAL_CELL then
                                co[pc] = FOP.FORLOOP_CELL
                            else
                                co[pc] = FOP.FORLOOP_MOV
                            end
                            co[pc + 1] = ctrl
                            co[pc + 2] = dest
                            co[pc + 3] = body + skip
                            targets[body + skip] = true
                        end
                    end
                end
            end

            pos = 1
            while pos <= n do
                if dead[pos] then
                    pos = pos + 4
                else
                    local np = try_expr(pos)
                    if np then pos = np else pos = pos + 4 end
                end
            end

            -- `x == nil` / `x ~= nil` in a condition:
            -- GETLOCAL; LOADNIL 1; EQ|NE; JMPF
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 12 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == LOADNIL and co[pc + 5] == 1 and
                   (co[pc + 8] == EQ or co[pc + 8] == NE) and
                   not dead[pc + 12] and co[pc + 12] == JMPF and
                   no_targets(pc, 4) then
                    local reg = co[pc + 1]
                    local target = co[pc + 13]
                    -- `x == nil` jumps away when x is non-nil; `x ~= nil`
                    -- jumps away when x is nil.
                    if co[pc + 8] == EQ then
                        put(pc, FOP.JMPNNIL_LOCAL, reg, target, 16, 4)
                    else
                        put(pc, FOP.JMPNIL_LOCAL, reg, target, 16, 4)
                    end
                end
            end

            -- dest = dest + t[k].field
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 24 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == FOP.INDEX_RR and
                   not dead[pc + 16] and co[pc + 16] == FIELD and
                   not dead[pc + 20] and co[pc + 20] == ADD and
                   not dead[pc + 24] and co[pc + 24] == SETLOCAL and
                   co[pc + 25] == co[pc + 1] and
                   no_targets(pc, 7) then
                    local d = co[pc + 1]
                    local t = co[pc + 5]
                    local k = co[pc + 6]
                    if d ~= t and d ~= k then
                        put(pc, FOP.ASSIGN_INDEX_FIELD, d, t, k, 7)
                        co[pc + 4] = co[pc + 17]
                    end
                end
            end

            -- t[k].field pushed as one value
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 12 <= n and
                   co[pc] == FOP.INDEX_RR and
                   not dead[pc + 12] and co[pc + 12] == FIELD and
                   no_targets(pc, 4) then
                    put(pc, FOP.INDEX_FIELD, co[pc + 1], co[pc + 2], co[pc + 13], 4)
                end
            end

            -- `env.g.f(<a op b>)` -> one dispatch. The fused arithmetic that
            -- produced the argument is folded in too, so its operator and
            -- operands travel in the fused instruction's dead slots.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.GETGLOBAL_FIELD and
                   not dead[pc + 8] and co[pc + 8] == MARK and co[pc + 10] == 0 and
                   pc + 12 <= n and not dead[pc + 12] then
                    local aop = co[pc + 12]
                    if aop >= FOP.ADD_RR and aop <= FOP.POW_RK then
                        local call = pc + 24
                        local slots = 7
                        if call <= n and not dead[call] and co[call] == CALLD and
                           co[call + 1] == co[pc + 9] and
                           co[call + 2] == 1 and co[call + 3] == 0 and
                           (call + 4 > n or co[call + 4] ~= PEEK) and
                           no_targets(pc, slots) then
                            local kind = 13 + math.floor((aop - FOP.ADD_RR) / 2)
                            local ld = co[pc + 13]
                            local rd = co[pc + 14]
                            if aop % 2 == 1 then rd = -rd end
                            put(pc, FOP.CALL_GF_S1, co[pc + 1], co[pc + 2], slots * 4, slots)
                            co[pc + 4] = kind
                            co[pc + 5] = ld
                            co[pc + 6] = rd
                        end
                    end
                end
            end

            -- `f(<a op b>)` for an upvalue `f`: GETUPVAL; MARK; <arith>; CALLD.
            -- The arithmetic operands stay in their dead slots and are read by
            -- the handler; MARK's A field still holds the call's register.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == GETUPVAL and
                   not dead[pc + 4] and co[pc + 4] == MARK and co[pc + 6] == 0 and
                   pc + 20 <= n and not dead[pc + 8] then
                    local aop = co[pc + 8]
                    if aop >= FOP.ADD_RR and aop <= FOP.POW_RK then
                        local call = pc + 20
                        if not dead[call] and co[call] == CALLD and
                           co[call + 1] == co[pc + 5] and
                           (co[call + 2] == 0 or co[call + 2] == 1) and
                           co[call + 3] == 0 and
                           (call + 4 > n or co[call + 4] ~= PEEK) and
                           no_targets(pc, 6) then
                            local kind = 13 + math.floor((aop - FOP.ADD_RR) / 2)
                            local rk = (aop % 2 == 1) and 1 or 0
                            local nres = co[call + 2]
                            put(pc, FOP.CALL_UV_S1, co[pc + 1], kind, 24, 6)
                            co[pc + 4] = rk
                            co[pc + 7] = nres
                        end
                    end
                end
            end

            -- `select(k, ...)`: GETGLOBAL select; MARK; k; VARARG -1; CALLD
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == GETGLOBAL and
                   owner and owner.consts and owner.consts[co[pc + 1]] == "select" and
                   not dead[pc + 4] and co[pc + 4] == MARK and co[pc + 6] == 0 and
                   (co[pc + 8] == GETLOCAL or co[pc + 8] == LOADK) and
                   pc + 16 <= n and not dead[pc + 12] and
                   co[pc + 12] == VARARG and co[pc + 13] == -1 and
                   not dead[pc + 16] and co[pc + 16] == CALLD and
                   co[pc + 17] == co[pc + 5] and co[pc + 19] == 0 and
                   no_targets(pc, 5) then
                    local kd = (co[pc + 8] == GETLOCAL) and co[pc + 9] or -co[pc + 9]
                    put(pc, FOP.CALL_SELECT_V, co[pc + 1], kd, co[pc + 18], 5)
                end
            end

            -- Push a known callee and its call register in one dispatch:
            -- GETLOCAL/GETUPVAL/GETGLOBAL; MARK. Runs last so the specialised
            -- call fusions above still see the plain MARK shape.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 4 <= n and
                   (co[pc] == GETLOCAL or co[pc] == GETUPVAL or co[pc] == GETGLOBAL) and
                   not dead[pc + 4] and co[pc + 4] == MARK and co[pc + 6] == 0 and
                   no_targets(pc, 2) then
                    local kind = (co[pc] == GETLOCAL) and 1
                                 or ((co[pc] == GETUPVAL) and 2 or 3)
                    put(pc, FOP.PUSH_CALL_FN, kind, co[pc + 1], co[pc + 5], 2)
                end
            end

            -- `return f(a, b, c)` for an upvalue f: the callee push, the three
            -- register/arithmetic arguments and the tail call in one dispatch.
            -- Accepts both the raw `GETUPVAL; MARK` head and the already-fused
            -- `PUSH_CALL_FN` form, since that pass runs first.
            for pc = 1, n, 4 do
                local u, mreg
                if not dead[pc] and co[pc] == FOP.PUSH_CALL_FN and co[pc + 1] == 2 then
                    u, mreg = co[pc + 2], co[pc + 3]
                elseif not dead[pc] and co[pc] == GETUPVAL and
                       not dead[pc + 4] and co[pc + 4] == MARK and co[pc + 6] == 0 then
                    u, mreg = co[pc + 1], co[pc + 5]
                end
                if u then
                    local q = pc + 8
                    local kinds, d1s, d2s = {}, {}, {}
                    local ok = q <= n
                    for i = 1, 3 do
                        local op = ok and q <= n and co[q] or nil
                        if not op or dead[q] then
                            ok = false
                            break
                        end
                        if op == GETLOCAL then
                            kinds[i], d1s[i], d2s[i] = 0, co[q + 1], 0
                            q = q + 4
                        elseif op >= FOP.ADD_RR and op <= FOP.POW_RK then
                            -- The interior slots of an already-fused arithmetic
                            -- instruction are marked dead; the head is what
                            -- matters here.
                            local d2 = co[q + 2]
                            if op % 2 == 1 then d2 = -d2 end
                            kinds[i] = 13 + math.floor((op - FOP.ADD_RR) / 2)
                            d1s[i], d2s[i] = co[q + 1], d2
                            q = q + 12
                        else
                            ok = false
                            break
                        end
                    end
                    local slots = (q - pc) / 4 + 1
                    if ok and q <= n and not dead[q] and co[q] == CALLD and
                       co[q + 1] == mreg and co[q + 3] == 1 and
                       no_targets(pc, slots) then
                        put(pc, FOP.TAIL_CALL_UV3, u, q + 4 - pc, mreg, slots)
                        for i = 1, 3 do
                            local at = pc + 8 + (i - 1) * 3
                            co[at], co[at + 1], co[at + 2] = kinds[i], d1s[i], d2s[i]
                        end
                    end
                end
            end

            -- Three consecutive constant list elements -> one store.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.SETLIST_K then
                    local p2, p3 = pc + 12, pc + 24
                    if p3 <= n and
                       not dead[p2] and not dead[p3] and
                       co[p2] == FOP.SETLIST_K and co[p3] == FOP.SETLIST_K and
                       co[pc + 1] == co[p2 + 1] and co[pc + 1] == co[p3 + 1] and
                       co[pc + 2] + 1 == co[p2 + 2] and
                       co[pc + 2] + 2 == co[p3 + 2] and
                       no_targets(pc, 9) then
                        local treg = co[pc + 1]
                        local idx = co[pc + 2]
                        local k1, k2, k3 = co[pc + 3], co[p2 + 3], co[p3 + 3]
                        local nb = pc - 8
                        if idx == 1 and nb >= 1 and not dead[nb] and
                           co[nb] == FOP.NEWTABLE_LOCAL and
                           co[nb + 1] == treg and no_targets(nb, 11) then
                            put(nb, FOP.NEWTABLE_LIST3_K, treg, k1, k2, 11)
                            co[nb + 4] = k3
                        else
                            put(pc, FOP.SETLIST3_K, treg, idx, k1, 9)
                            co[pc + 4] = k2
                            co[pc + 5] = k3
                        end
                    end
                end
            end

            -- Left-to-right arithmetic chains: `k <op> a`, `<stack> <op> a`,
            -- `<stack> <op> k`. These run after the register/register and
            -- register/constant fusions, which cover the leftmost-operand cases.
            for pc = 1, n, 4 do
                if not dead[pc] then
                    local bop = co[pc + 8]
                    if pc + 8 <= n and co[pc] == LOADK and co[pc + 4] == GETLOCAL and
                       not dead[pc + 4] and not dead[pc + 8] and
                       bop >= ADD and bop <= CONCAT and can(pc, 3) then
                        local kind = bop
                        put(pc, FOP.PUSH_OP_RK, co[pc + 1], co[pc + 5], 0, 3)
                        co[pc + 4] = kind
                    else
                        local op2 = co[pc + 4]
                        if pc + 4 <= n and op2 >= ADD and op2 <= CONCAT and not dead[pc + 4] then
                            if co[pc] == GETLOCAL and can(pc, 2) then
                                local r = co[pc + 1]
                                put(pc, FOP.PUSH_OP_RS, r, 0, 0, 2)
                                co[pc + 4] = op2
                            elseif co[pc] == LOADK and can(pc, 2) then
                                local k = co[pc + 1]
                                put(pc, FOP.PUSH_OP_KS, k, 0, 0, 2)
                                co[pc + 4] = op2
                            end
                        end
                    end
                end
            end

            -- `v[j + k]`: GETLOCAL v; ADD_RK j k; INDEX.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 16 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == FOP.ADD_RK and
                   dead[pc + 8] and dead[pc + 12] and
                   not dead[pc + 16] and co[pc + 16] == INDEX and
                   no_targets(pc, 5) then
                    put(pc, FOP.INDEX_ADD_RK, co[pc + 1], co[pc + 5], co[pc + 6], 5)
                end
            end

            -- `dest = c + b * a` left on the expression stack by MUL; ADD; SETLOCAL.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 8 <= n and
                   co[pc] == MUL and
                   not dead[pc + 4] and co[pc + 4] == ADD and
                   not dead[pc + 8] and co[pc + 8] == SETLOCAL and
                   no_targets(pc, 3) then
                    put(pc, FOP.MUL_ADD_SETLOCAL, co[pc + 9], 0, 0, 3)
                end
            end

            -- `t[k] <op> v` followed by JMPF, with an upvalue/local table
            -- and a local/constant right operand.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   (co[pc] == GETUPVAL or co[pc] == GETLOCAL) and
                   co[pc + 4] == GETLOCAL and
                   co[pc + 8] == INDEX and
                   (co[pc + 12] == GETLOCAL or co[pc + 12] == LOADK) and
                   co[pc + 16] >= EQ and co[pc + 16] <= GE and
                   co[pc + 20] == JMPF and
                   no_targets(pc, 6) then
                    local td = co[pc] == GETUPVAL and -co[pc + 1] or co[pc + 1]
                    local kd = co[pc + 5]
                    local vd = co[pc + 12] == LOADK and -co[pc + 13] or co[pc + 13]
                    local kind = co[pc + 16]
                    local target = co[pc + 21]
                    put(pc, FOP.INDEX_CMP_JMPF, td, kd, vd, 6)
                    co[pc + 4] = kind
                    co[pc + 5] = target
                end
            end

            -- Same comparison when `GETLOCAL t; GETLOCAL k; INDEX` was already
            -- folded into INDEX_RR.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   co[pc] == FOP.INDEX_RR and
                   (co[pc + 12] == GETLOCAL or co[pc + 12] == LOADK) and
                   co[pc + 16] >= EQ and co[pc + 16] <= GE and
                   co[pc + 20] == JMPF and
                   no_targets(pc, 6) then
                    local td = co[pc + 1]
                    local kd = co[pc + 2]
                    local vd = co[pc + 12] == LOADK and -co[pc + 13] or co[pc + 13]
                    local kind = co[pc + 16]
                    local target = co[pc + 21]
                    put(pc, FOP.INDEX_CMP_JMPF, td, kd, vd, 6)
                    co[pc + 4] = kind
                    co[pc + 5] = target
                elseif not dead[pc] and pc + 20 <= n and
                       co[pc] == FOP.INDEX_RR and
                       not dead[pc + 12] and co[pc + 12] == FOP.JMPF_CMP_K and
                       no_targets(pc, 6) then
                    -- The constant comparison was already folded with its
                    -- JMPF, so the indexed value is on the stack and the
                    -- right operand is a constant.
                    local td = co[pc + 1]
                    local kd = co[pc + 2]
                    local vd = -co[pc + 13]
                    local kind = co[pc + 16]
                    local target = co[pc + 14]
                    put(pc, FOP.INDEX_CMP_JMPF, td, kd, vd, 6)
                    co[pc + 4] = kind
                    co[pc + 5] = target
                end
            end

            -- `v[j + k]` pushed immediately before a two-argument upvalue call.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   co[pc] == FOP.INDEX_ADD_RK and
                   not dead[pc + 20] and co[pc + 20] == FOP.CALL_U_RR2 and
                   co[pc + 24] == 1 and
                   no_targets(pc, 10) then
                    put(pc, FOP.INDEX_ADD_RK_CALL_U_RR2,
                        co[pc + 1], co[pc + 2], co[pc + 3], 10)
                    co[pc + 4] = co[pc + 21]
                    co[pc + 5] = co[pc + 22]
                    co[pc + 6] = co[pc + 23]
                    co[pc + 7] = 1
                end
            end

            -- `dest = c + b * a` immediately followed by the numeric-for back-edge.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 12 <= n and
                   co[pc] == FOP.MUL_ADD_SETLOCAL and
                   not dead[pc + 12] and co[pc + 12] == FOP.FORLOOP_MOV and
                   no_targets(pc, 4) then
                    put(pc, FOP.MUL_ADD_SETLOCAL_FORLOOP,
                        co[pc + 1], co[pc + 13], co[pc + 14], 4)
                    co[pc + 4] = co[pc + 15]
                end
            end

            -- `acc = acc + v * (a / b)` at the end of a numeric for.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 4 <= n and
                   co[pc] == DIV and
                   not dead[pc + 4] and
                   co[pc + 4] == FOP.MUL_ADD_SETLOCAL_FORLOOP and
                   no_targets(pc, 5) then
                    put(pc, FOP.DIV_MUL_ADD_SETLOCAL_FORLOOP,
                        co[pc + 5], co[pc + 6], co[pc + 7], 5)
                    co[pc + 4] = co[pc + 8]
                end
            end

            -- `k / x` followed by the loop-end multiply/add/store.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 4 <= n and
                   co[pc] == FOP.DIV_K and
                   not dead[pc + 4] and
                   co[pc + 4] == FOP.MUL_ADD_SETLOCAL_FORLOOP and
                   no_targets(pc, 5) then
                    put(pc, FOP.DIV_K_MUL_ADD_SETLOCAL_FORLOOP,
                        co[pc + 1], co[pc + 5], co[pc + 6], 5)
                    co[pc + 4] = co[pc + 7]
                    co[pc + 5] = co[pc + 8]
                end
            end

            -- `dest = (a - b) + c`: SUB_RR + PUSH_OP_RS(ADD) + SETLOCAL.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   co[pc] == FOP.SUB_RR and
                   not dead[pc + 12] and co[pc + 12] == FOP.PUSH_OP_RS and
                   co[pc + 16] == 13 and
                   not dead[pc + 20] and co[pc + 20] == SETLOCAL and
                   no_targets(pc, 6) then
                    put(pc, FOP.ASSIGN_SUB_ADD, co[pc + 21], co[pc + 1], co[pc + 2], 6)
                    co[pc + 4] = co[pc + 13]
                end
            end

            -- `(a + b) <op> k` followed by JMPF.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   co[pc] == FOP.ADD_RR and
                   not dead[pc + 12] and co[pc + 12] == FOP.JMPF_CMP_K and
                   co[pc + 16] >= EQ and co[pc + 16] <= GE and
                   no_targets(pc, 6) then
                    put(pc, FOP.ADD_JMPF_K, co[pc + 1], co[pc + 2], co[pc + 13], 6)
                    co[pc + 4] = co[pc + 16]
                    co[pc + 5] = co[pc + 14]
                end
            end

            -- `t[a][b]`: INDEX_RR then GETLOCAL key2 then INDEX.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 16 <= n and
                   co[pc] == FOP.INDEX_RR and
                   not dead[pc + 12] and co[pc + 12] == GETLOCAL and
                   not dead[pc + 16] and co[pc + 16] == INDEX and
                   no_targets(pc, 5) then
                    put(pc, FOP.INDEX_INDEX_RR, co[pc + 1], co[pc + 2], co[pc + 13], 5)
                end
            end

            -- Higher-order arithmetic fusions
            for pc = 1, n, 4 do
                if not dead[pc] then
                    -- PUSH_OP_RS + ADD -> PUSH_OP_RS_ADD
                    if pc + 8 <= n and co[pc] == FOP.PUSH_OP_RS and
                       not dead[pc + 8] and co[pc + 8] == ADD and
                       not targets[pc + 8] then
                        put(pc, FOP.PUSH_OP_RS_ADD, co[pc + 1], co[pc + 4], 0, 3)
                    -- ADD_RR + PUSH_OP_KS(ADD) -> ADD_RR_ADD_K
                    elseif pc + 16 <= n and co[pc] == FOP.ADD_RR and
                       not dead[pc + 12] and co[pc + 12] == FOP.PUSH_OP_KS and
                       co[pc + 16] == 13 and not targets[pc + 12] then
                        local r1 = co[pc + 1]
                        local r2 = co[pc + 2]
                        local k = co[pc + 13]
                        put(pc, FOP.ADD_RR_ADD_K, r1, r2, k, 5)
                    -- PUSH_OP_RS(ADD) + PUSH_OP_KS(ADD) -> ADD_R_ADD_K
                    elseif pc + 12 <= n and co[pc] == FOP.PUSH_OP_RS and co[pc + 4] == 13 and
                           not dead[pc + 8] and co[pc + 8] == FOP.PUSH_OP_KS and
                           co[pc + 12] == 13 and not targets[pc + 8] then
                        local r = co[pc + 1]
                        local k = co[pc + 9]
                        put(pc, FOP.ADD_R_ADD_K, r, k, 0, 4)
                    -- MUL + PUSH_OP_KS(DIV) -> MUL_DIV_K
                    elseif pc + 8 <= n and co[pc] == MUL and
                           not dead[pc + 4] and co[pc + 4] == FOP.PUSH_OP_KS and
                           co[pc + 8] == 16 and not targets[pc + 4] then
                        local k = co[pc + 5]
                        put(pc, FOP.MUL_DIV_K, k, 0, 0, 3)
                    -- DIV + RET 1 -> DIV_RET
                    elseif pc + 4 <= n and co[pc] == DIV and
                           not dead[pc + 4] and co[pc + 4] == RET and
                           co[pc + 5] == 1 and not targets[pc + 4] then
                        put(pc, FOP.DIV_RET, 1, 0, 0, 2)
                    end
                end
            end

            -- nbody-style indexed update with upvalues:
            -- GETUPVAL t; LOADK k; INDEX; GETUPVAL x; PUSH_OP_RS y(MUL);
            -- GETUPVAL z; MUL; SUB/ADD; SETINDEX.
            -- GETUPVAL t; LOADK k; INDEX; GETUPVAL x; PUSH_OP_RS y(MUL);
            -- GETUPVAL z; MUL; SUB/ADD; SETINDEX.
            for pc = 17, n, 4 do
                if not dead[pc] and pc + 36 <= n and
                   co[pc] == GETUPVAL and
                   co[pc + 4] == LOADK and
                   co[pc + 8] == INDEX and
                   co[pc + 12] == GETUPVAL and
                   not dead[pc + 16] and co[pc + 16] == FOP.PUSH_OP_RS and
                   co[pc + 20] == 15 and
                   co[pc + 24] == GETUPVAL and
                   co[pc + 28] == MUL and
                   not dead[pc + 32] and
                   (co[pc + 32] == SUB or co[pc + 32] == ADD) and
                   not dead[pc + 36] and co[pc + 36] == SETINDEX and
                   not dead[pc - 16] and co[pc - 16] == GETUPVAL and
                   co[pc - 15] == co[pc + 1] and
                   not dead[pc - 12] and co[pc - 12] == FOP.SETLOCAL_K and
                   co[pc - 11] == co[pc + 38] and
                   co[pc - 10] == co[pc + 5] and
                   dead[pc - 8] and
                   not dead[pc - 4] and co[pc - 4] == SETLOCAL and
                   co[pc - 3] == co[pc + 37] and
                   no_targets(pc - 16, 5) and
                   no_targets(pc, 10) then
                    local sign = co[pc + 32] == SUB and 0 or 1
                    local table_reg = co[pc + 37]
                    local key_reg = co[pc + 38]
                    local xd = -co[pc + 13]
                    local yd = co[pc + 17]
                    local zd = -co[pc + 25]
                    put(pc, FOP.SETINDEX_MUL3, table_reg, key_reg, sign, 10)
                    co[pc + 4] = xd
                    co[pc + 5] = yd
                    co[pc + 6] = zd
                end
            end

            -- Two-term indexed update: t[k] = t[k] +/- a * t[k2].
            for pc = 17, n, 4 do
                if not dead[pc] and pc + 36 <= n and
                   co[pc] == GETUPVAL and
                   co[pc + 4] == LOADK and
                   co[pc + 8] == INDEX and
                   co[pc + 12] == GETLOCAL and
                   co[pc + 16] == GETUPVAL and
                   co[pc + 20] == LOADK and
                   co[pc + 24] == INDEX and
                   co[pc + 28] == MUL and
                   not dead[pc + 32] and
                   (co[pc + 32] == SUB or co[pc + 32] == ADD) and
                   not dead[pc + 36] and co[pc + 36] == SETINDEX and
                   not dead[pc - 16] and co[pc - 16] == GETUPVAL and
                   co[pc - 15] == co[pc + 1] and
                   not dead[pc - 12] and co[pc - 12] == FOP.SETLOCAL_K and
                   co[pc - 11] == co[pc + 38] and
                   co[pc - 10] == co[pc + 5] and
                   dead[pc - 8] and
                   not dead[pc - 4] and co[pc - 4] == SETLOCAL and
                   co[pc - 3] == co[pc + 37] and
                   no_targets(pc - 16, 5) and
                   no_targets(pc, 10) then
                    local sign = co[pc + 32] == SUB and 0 or 1
                    local table_reg = co[pc + 37]
                    local key_reg = co[pc + 38]
                    local ad = co[pc + 13]
                    local kd = -co[pc + 21]
                    put(pc, FOP.SETINDEX_MUL2, table_reg, key_reg, sign, 10)
                    co[pc + 4] = ad
                    co[pc + 5] = kd
                end
            end

            -- `dest = k * a * b +/- c`, the mandelbrot inner assignment.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 28 <= n and
                   co[pc] == FOP.PUSH_OP_RK and co[pc + 4] == 15 and
                   not dead[pc + 12] and co[pc + 12] == FOP.PUSH_OP_RS and
                   co[pc + 16] == 15 and
                   not dead[pc + 20] and co[pc + 20] == FOP.PUSH_OP_RS and
                   co[pc + 24] == 13 and
                   not dead[pc + 28] and co[pc + 28] == SETLOCAL and
                   no_targets(pc, 8) then
                    local fused = FOP.ASSIGN_MUL3_ADD
                    local dest = co[pc + 29]
                    local k = co[pc + 1]
                    local b = co[pc + 2]
                    local c = co[pc + 13]
                    local d = co[pc + 21]
                    put(pc, fused, dest, k, b, 8)
                    co[pc + 4] = c
                    co[pc + 5] = d
                end
            end

            -- Fold `(value % K) == K2` and `(value % reg) == K2` + JMPF into one branch.
            for pc = 1, n, 4 do
                local jop = co[pc + 12]
                if (co[pc] == FOP.MOD_RK or co[pc] == FOP.MOD_RR) and
                   pc + 20 <= n and
                   (jop == FOP.JMPF_CMP_K and co[pc + 16] == EQ) and
                   not dead[pc] and not targets[pc + 4] and
                   not targets[pc + 8] and not targets[pc + 12] and
                   not targets[pc + 20] then
                    local r = co[pc + 1]
                    local kmod = co[pc + 2]
                    local keq = co[pc + 13]
                    co[pc] = co[pc] == FOP.MOD_RK and FOP.JMPF_MOD_EQ_K or FOP.JMPF_MOD_RR_EQ_K
                    co[pc + 1] = r
                    co[pc + 2] = kmod
                    co[pc + 3] = keq
                    for i = 1, 5 do
                        dead[pc + i * 4] = true
                    end
                end
            end

            -- Fold the first body operation into FORLOOP as well. This
            -- removes one dispatch per iteration for the hot numeric-loop
            -- patterns `sum = sum + i`, `t[i] = i`, and similar.
            -- `bt = co[pc + 3]` points directly at the first instruction
            -- after the loop-variable copy (`MOVLOCAL`, `MOVLOCAL_NOP`, or
            -- `MOVLOCAL_CELL`).
            for pc = 1, n, 4 do
                if co[pc] == FOP.FORLOOP_MOV then
                    local ctrl = co[pc + 1]
                    local dest = co[pc + 2]
                    local bt = co[pc + 3]
                    local mv2 = bt - 8
                    local mv3 = bt - 12
                    local valid_mv =
                        (mv2 >= 1 and co[mv2] == FOP.MOVLOCAL and
                         not dead[mv2] and co[mv2 + 2] == ctrl) or
                        (mv3 >= 1 and
                         (co[mv3] == FOP.MOVLOCAL_NOP or
                          co[mv3] == FOP.MOVLOCAL_CELL) and
                         not dead[mv3] and co[mv3 + 2] == ctrl)
                    if valid_mv and bt >= 1 and bt + 16 <= n and not dead[bt] then
                        local bop = co[bt]
                        local fused, nxt
                        if bop == FOP.ASSIGN_RR and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_RR, bt + 16
                        elseif bop == FOP.ASSIGN_CELL and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_CELL, bt + 16
                        elseif bop == FOP.ASSIGN_UV and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_UV, bt + 16
                        elseif bop == FOP.ASSIGN_RK and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_RK, bt + 16
                        elseif bop == FOP.ASSIGN_INDEX and co[bt + 4] == 13 and
                               bt + 24 <= n then
                            fused, nxt = FOP.FORLOOP_ADD_INDEX, bt + 24
                        elseif bop == FOP.SETINDEX_RR and
                               bt + 24 <= n then
                            fused, nxt = FOP.FORLOOP_SETINDEX_RR, bt + 24
                        elseif bop == FOP.SETINDEX_RK and
                               bt + 24 <= n then
                            fused, nxt = FOP.FORLOOP_SETINDEX_RK, bt + 24
                        elseif bop == FOP.ASSIGN_RR and co[bt + 4] == 14 then
                            fused, nxt = FOP.FORLOOP_SUB_RR, bt + 16
                        elseif bop == FOP.ASSIGN_RK and co[bt + 4] == 14 then
                            fused, nxt = FOP.FORLOOP_SUB_RK, bt + 16
                        elseif bop == FOP.ASSIGN_RR and co[bt + 4] >= 15 and
                               co[bt + 4] <= 19 then
                            fused, nxt = FOP.FORLOOP_ASSIGN_RR, bt + 16
                        elseif bop == FOP.ASSIGN_RK and co[bt + 4] >= 15 and
                               co[bt + 4] <= 19 then
                            fused, nxt = FOP.FORLOOP_ASSIGN_RK, bt + 16
                        elseif bop == FOP.JMPF_MOD_RR_EQ_K and
                               bt + 24 <= n then
                            fused, nxt = FOP.FORLOOP_MOD_RR_EQ_K, bt + 24
                        elseif bop == FOP.NEWTABLE_SETINDEX_R then
                            local adv = co[bt + 4] or 40
                            if adv == 44 then
                                if bt + 44 <= n then
                                    fused, nxt = FOP.FORLOOP_NEWTABLE_SETINDEX_R, bt + 44
                                end
                            elseif bt + 40 <= n then
                                fused, nxt = FOP.FORLOOP_NEWTABLE_SETINDEX_R, bt + 40
                            end
                        end
                        if fused then
                            co[pc] = fused
                            co[pc + 1] = ctrl
                            co[pc + 2] = dest
                            co[pc + 3] = bt
                            targets[nxt] = true
                        end
                    end
                end
            end

            -- Sieve-style numeric loop: `for i = ..., ... do t[i] = true end`.
            -- Body: GETLOCAL t; MOVLOCAL kc i; SETLOCAL tc; LOADBOOL 1; SETINDEX tc kc.
            for pc = 1, n, 4 do
                if co[pc] == FOP.FORLOOP_MOV and not dead[pc] then
                    local dest = co[pc + 2]
                    local body = co[pc + 3]
                    if body >= 1 and body + 24 == pc and body + 24 <= n and
                       not dead[body] and co[body] == GETLOCAL and
                       not dead[body + 4] and co[body + 4] == FOP.MOVLOCAL and
                       co[body + 5] == co[body + 22] and
                       co[body + 6] == dest and
                       dead[body + 8] and
                       not dead[body + 12] and co[body + 12] == SETLOCAL and
                       co[body + 13] == co[body + 21] and
                       co[body + 16] == LOADBOOL and
                       (co[body + 17] == 0 or co[body + 17] == 1) and
                       not dead[body + 20] and co[body + 20] == SETINDEX and
                       no_targets(body, 6) then
                        co[pc] = FOP.FORLOOP_SETTRUE
                    end
                end
            end

            -- `t[i], t[j] = t[j], t[i]` after the first pass has fused the
            -- indexed reads into INDEX_RR.  Keep this in a second pass: at
            -- the assignment's first instruction the future INDEX_RR pair
            -- does not exist yet.
            local spos = 1
            while spos <= n do
                if not dead[spos] and spos + 64 <= n and
                   co[spos] == GETLOCAL and
                   co[spos + 4] == FOP.MOVLOCAL and
                   co[spos + 12] == SETLOCAL and
                   co[spos + 16] == GETLOCAL and
                   co[spos + 20] == FOP.MOVLOCAL and
                   co[spos + 28] == SETLOCAL and
                   co[spos + 32] == FOP.INDEX_RR and
                   co[spos + 44] == FOP.INDEX_RR and
                   co[spos + 56] == SETINDEX and
                   co[spos + 60] == SETINDEX and
                   no_targets(spos, 16) then
                    local table_reg = co[spos + 1]
                    local k1_temp = co[spos + 5]
                    local k1_src = co[spos + 6]
                    local base1 = co[spos + 13]
                    local table2 = co[spos + 17]
                    local k2_temp = co[spos + 21]
                    local k2_src = co[spos + 22]
                    local base2 = co[spos + 29]
                    local idx1_table = co[spos + 33]
                    local idx1_key = co[spos + 34]
                    local idx2_table = co[spos + 45]
                    local idx2_key = co[spos + 46]
                    local set2_base = co[spos + 57]
                    local set2_key = co[spos + 58]
                    local set1_base = co[spos + 61]
                    local set1_key = co[spos + 62]
                    if table_reg == table2 and
                       idx1_table == table_reg and idx2_table == table_reg and
                       k1_temp == set1_key and k2_temp == set2_key and
                       base1 == set1_base and base2 == set2_base and
                       k1_src == idx2_key and k2_src == idx1_key then
                        put(spos, FOP.SWAP_INDEX, table_reg, k1_src, k2_src, 16)
                        spos = spos + 64
                    else
                        spos = spos + 4
                    end
                else
                    spos = spos + 4
                end
            end

            -- Fold `zi = k * zr * zi + ci; zr = zr2 - zi2 + cr` (mandelbrot).
            for pc = 1, n, 4 do
                if not dead[pc] and not dead[pc + 32] and
                   not targets[pc + 32] and pc + 52 <= n and
                   co[pc] == FOP.ASSIGN_MUL3_ADD and
                   co[pc + 32] == FOP.ASSIGN_SUB_ADD and
                   co[pc + 1] ~= co[pc + 34] and
                   co[pc + 1] ~= co[pc + 35] and
                   co[pc + 1] ~= co[pc + 36] then
                    co[pc] = FOP.MANDEL_STEP
                    co[pc + 6] = co[pc + 33]
                    co[pc + 7] = co[pc + 34]
                    co[pc + 8] = co[pc + 35]
                    co[pc + 9] = co[pc + 36]
                    for i = 8, 13 do
                        dead[pc + i * 4] = true
                    end
                end
            end

            -- Fold `t[i], t[j] = t[j], t[i]; i = i + k1; j = j - k2`
            -- (fannkuch-redux / quicksort partition loop).
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 92 <= n and
                   co[pc] == FOP.SWAP_INDEX and
                   not dead[pc + 64] and not targets[pc + 64] and
                   co[pc + 64] == FOP.ASSIGN_RK and co[pc + 68] == 13 and
                   co[pc + 65] == co[pc + 2] and
                   not dead[pc + 80] and not targets[pc + 80] and
                   co[pc + 80] == FOP.ASSIGN_RK and co[pc + 84] == 14 and
                   co[pc + 81] == co[pc + 3] and
                   co[pc + 2] ~= co[pc + 3] and
                   co[pc + 1] ~= co[pc + 2] and co[pc + 1] ~= co[pc + 3] then
                    co[pc] = FOP.SWAP_INDEX_STEP
                    co[pc + 4] = co[pc + 66]
                    co[pc + 5] = co[pc + 82]
                    for i = 16, 23 do
                        dead[pc + i * 4] = true
                    end
                end
            end

            -- Fold `dest1 = a * a; dest2 = b * b` (mandelbrot `zr2`, `zi2`)
            -- into one dispatch.
            for pc = 1, n, 4 do
                if not dead[pc] and not dead[pc + 16] and
                   not targets[pc + 16] and pc + 28 <= n and
                   co[pc] == FOP.ASSIGN_TO_RR and co[pc + 4] == 15 and
                   co[pc + 2] == co[pc + 3] and
                   co[pc + 16] == FOP.ASSIGN_TO_RR and co[pc + 20] == 15 and
                   co[pc + 18] == co[pc + 19] and
                   co[pc + 1] ~= co[pc + 18] then
                    local d1 = co[pc + 1]
                    local s1 = co[pc + 2]
                    local d2 = co[pc + 17]
                    local s2 = co[pc + 18]
                    put(pc, FOP.SQUARE_PAIR, d1, d2, s1, 8)
                    co[pc + 4] = s2
                end
            end

            -- Fold `while t[i] <op> v do i = i +/- k end` (quicksort scan).
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 40 <= n and
                   co[pc] == FOP.INDEX_CMP_JMPF and co[pc + 2] > 0 and
                   not dead[pc + 24] and not targets[pc + 24] and
                   co[pc + 24] == FOP.ASSIGN_RK and
                   (co[pc + 28] == 13 or co[pc + 28] == 14) and
                   co[pc + 25] == co[pc + 2] and
                   co[pc + 25] ~= co[pc + 1] and
                   co[pc + 25] ~= co[pc + 3] and
                   not dead[pc + 40] and not targets[pc + 40] and
                   co[pc + 40] == JMP and co[pc + 41] == pc and
                   co[pc + 5] == pc + 44 then
                    co[pc] = FOP.WHILE_INDEX_CMP_STEP
                    co[pc + 6] = co[pc + 26]
                    co[pc + 7] = co[pc + 28]
                    for i = 6, 10 do
                        dead[pc + i * 4] = true
                    end
                end
            end

            -- Fold `x = x + k; y = y + x` (the common while/repeat body)
            -- into one dispatch. The second assignment may read the updated
            -- first destination, so the order is preserved.
            for pc = 1, n, 4 do
                -- The two source ops are already fused, so their internal
                -- slots are marked dead; `can` would reject the range. Each
                -- was created with no jump targets inside, so only the second
                -- instruction's start must be checked.
                if not dead[pc] and not dead[pc + 16] and
                   not targets[pc + 16] and pc + 28 <= n and
                   co[pc] == FOP.ASSIGN_RK and co[pc + 4] == 13 and
                   co[pc + 16] == FOP.ASSIGN_RR and co[pc + 20] == 13 then
                    local dest1 = co[pc + 1]
                    local k1 = co[pc + 2]
                    local dest2 = co[pc + 17]
                    local src2 = co[pc + 18]
                    local on1 = owner and owner.opnames and owner.opnames[pc]
                    local on2 = owner and owner.opnames and owner.opnames[pc + 16]
                    put(pc, FOP.ASSIGN_RK_THEN_RR, dest1, k1, dest2, 8)
                    co[pc + 4] = src2
                    -- Keep both assignments' operand names: slots 1-4 are
                    -- used when the host reports `v`/`b`, slots 5-8 when it
                    -- reports the second assignment's `x`/`y`.
                    if on1 and on2 then
                        owner.opnames[pc] = {
                            on1[1], on1[2], on1[3], on1[4],
                            on2[1], on2[2], on2[3], on2[4],
                        }
                    end
                end
            end

            -- A comparison fused with a value test (`and`/`or` inside a longer
            -- chain) pushes its boolean, and the following TESTF/TESTT only
            -- re-tests that same value. When the comparison is the only jump
            -- into the test, jump past it instead and skip the push/pop. The
            -- test stays in place for any fall-through path.
            local function jump_targets(q)
                local o = co[q]
                if o == FOP.JMPF_AND2 then
                    return co[q + 9], co[q + 10]
                end
                local t
                if o == JMP or o == JMPF or o == TESTF or o == TESTT or o == JMPNIL then
                    t = co[q + 1]
                elseif o == FORPREP or o == FORLOOP then
                    t = co[q + 2]
                elseif o == FOP.JMPF_CMP_RR or o == FOP.JMPF_CMP_RK then
                    t = co[q + 3]
                elseif o == FOP.JMPF_CMP_K or o == FOP.JMPF_LOCAL or
                       o == FOP.JMPNIL_LOCAL or o == FOP.JMPNNIL_LOCAL then
                    t = co[q + 2]
                elseif o == FOP.JMPF_MOD_EQ_K or o == FOP.JMPF_MOD_RR_EQ_K then
                    t = co[q + 14]
                elseif o == FOP.INDEX_CMP_JMPF or o == FOP.ADD_JMPF_K then
                    t = co[q + 5]
                elseif o >= FOP.JMPT_CMP_RR_LT and o <= FOP.JMPT_CMP_RK_NE then
                    t = co[q + 3]
                elseif o == FOP.TFOR_2 then
                    t = co[q + 53]
                elseif o == FOP.TFOR_1 then
                    t = co[q + 45]
                end
                return t
            end

            local function jump_into_count(T, self_pc)
                local c = 0
                for q = 1, n, 4 do
                    if not dead[q] then
                        local t1, t2 = jump_targets(q)
                        if (t1 == T or t2 == T) and q ~= self_pc then
                            c = c + 1
                        end
                    end
                end
                return c
            end

            for pc = 1, n, 4 do
                if not dead[pc] then
                    local op = co[pc]
                    local t = co[pc + 3]
                    if t and t >= 1 and t <= n then
                        if op == FOP.TESTF_CMP_RR or op == FOP.TESTF_CMP_RK then
                            if co[t] == TESTT and jump_into_count(t, pc) == 0 then
                                co[pc] = (op == FOP.TESTF_CMP_RR) and FOP.JMPF_CMP_RR or FOP.JMPF_CMP_RK
                                co[pc + 3] = t + 4
                            end
                        elseif op == FOP.TESTT_CMP_RR or op == FOP.TESTT_CMP_RK then
                            if co[t] == TESTF and jump_into_count(t, pc) == 0 then
                                co[pc] = (op == FOP.TESTT_CMP_RR) and FOP.JMPF_CMP_RR or FOP.JMPF_CMP_RK
                                co[pc + 3] = t + 4
                                co[pc + 4] = -co[pc + 4]
                            end
                        end
                    end
                end
            end

            -- Short-circuit `and`/`or` in a condition (`if`, `while`, `until`):
            -- When a `TESTF_CMP_*` or `TESTT_CMP_*` jumps onto the condition's
            -- trailing `JMPF` (which sits in slot +12 of a fused `JMPF_CMP_*`),
            -- rewrite it into `JMPF_CMP_*` so it jumps straight to the branch
            -- destination without pushing/popping a boolean on the VM stack.
            -- A negated comparison kind (`-cop`) jumps when `v` is true.
            for _ = 1, 4 do
                local changed = false
                for pc = 1, n, 4 do
                    if not dead[pc] then
                        local op = co[pc]
                        if op == FOP.TESTF_CMP_RR or op == FOP.TESTF_CMP_RK then
                            local t = co[pc + 3]
                            local exit_pc
                            if t >= 1 and t <= n then
                                if co[t] == JMPF then
                                    exit_pc = co[t + 1]
                                elseif not dead[t] and
                                       (co[t] == FOP.JMPF_CMP_RR or co[t] == FOP.JMPF_CMP_RK) and
                                       co[t + 4] < 0 then
                                    -- `a and b` inside an `or` chain where `b` was
                                    -- rewritten into a jump-on-true `JMPF_CMP_*`:
                                    -- if `a` is false, skip `b` to `t + 16`.
                                    exit_pc = t + 16
                                end
                            end
                            if exit_pc then
                                co[pc] = (op == FOP.TESTF_CMP_RR) and FOP.JMPF_CMP_RR or FOP.JMPF_CMP_RK
                                co[pc + 3] = exit_pc
                                targets[exit_pc] = true
                                changed = true
                            end
                        elseif op == FOP.TESTT_CMP_RR or op == FOP.TESTT_CMP_RK then
                            local t = co[pc + 3]
                            if t >= 1 and t <= n and co[t] == JMPF then
                                local body_pc = t + 4
                                co[pc] = (op == FOP.TESTT_CMP_RR) and FOP.JMPF_CMP_RR or FOP.JMPF_CMP_RK
                                co[pc + 3] = body_pc
                                co[pc + 4] = -co[pc + 4]
                                targets[body_pc] = true
                                changed = true
                            end
                        end
                    end
                end
                if not changed then break end
            end

            -- Fold back-edge JMP into JMPT_CMP_* (while/repeat loop fusion)
            for pc = 1, n, 4 do
                if co[pc] == JMP then
                    local target = co[pc + 1]
                    if target >= 1 and target <= n and not dead[target] then
                        local top = co[target]
                        if top == FOP.JMPF_CMP_RR then
                            local r1 = co[target + 1]
                            local r2 = co[target + 2]
                            local exit_pc = co[target + 3]
                            local cop = co[target + 4]
                            local body_pc = target + 16
                            if exit_pc == pc + 4 and cop >= 23 and cop <= 28 then
                                local op_map = {
                                    [23] = FOP.JMPT_CMP_RR_EQ,
                                    [24] = FOP.JMPT_CMP_RR_NE,
                                    [25] = FOP.JMPT_CMP_RR_LT,
                                    [26] = FOP.JMPT_CMP_RR_LE,
                                    [27] = FOP.JMPT_CMP_RR_GT,
                                    [28] = FOP.JMPT_CMP_RR_GE,
                                }
                                co[pc] = op_map[cop]
                                co[pc + 1] = r1
                                co[pc + 2] = r2
                                co[pc + 3] = body_pc
                                targets[body_pc] = true
                            end
                        elseif top == FOP.JMPF_CMP_RK then
                            local r1 = co[target + 1]
                            local k = co[target + 2]
                            local exit_pc = co[target + 3]
                            local cop = co[target + 4]
                            local body_pc = target + 16
                            if exit_pc == pc + 4 and cop >= 23 and cop <= 28 then
                                local op_map = {
                                    [23] = FOP.JMPT_CMP_RK_EQ,
                                    [24] = FOP.JMPT_CMP_RK_NE,
                                    [25] = FOP.JMPT_CMP_RK_LT,
                                    [26] = FOP.JMPT_CMP_RK_LE,
                                    [27] = FOP.JMPT_CMP_RK_GT,
                                    [28] = FOP.JMPT_CMP_RK_GE,
                                }
                                co[pc] = op_map[cop]
                                co[pc + 1] = r1
                                co[pc + 2] = k
                                co[pc + 3] = body_pc
                                targets[body_pc] = true
                            end
                        end
                    end
                end
            end

            -- `acc = acc + t1[k] * t2[k][j]` + numeric-for step (matmul inner
            -- loop): GETLOCAL; INDEX_RR; INDEX_INDEX_RR; MUL_ADD_SETLOCAL_FORLOOP.
            -- Runs last: INDEX_INDEX_RR is created by a later pass than the
            -- arithmetic chain fusions.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 48 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == FOP.INDEX_RR and
                   not dead[pc + 16] and co[pc + 16] == FOP.INDEX_INDEX_RR and
                   not dead[pc + 36] and co[pc + 36] == FOP.MUL_ADD_SETLOCAL_FORLOOP and
                   co[pc + 37] == co[pc + 1] and
                   co[pc + 6] == co[pc + 18] and co[pc + 39] == co[pc + 6] and
                   no_targets(pc, 13) then
                    local acc = co[pc + 1]
                    local t1 = co[pc + 5]
                    local t2 = co[pc + 17]
                    local k = co[pc + 6]
                    local j = co[pc + 19]
                    local ctrl = co[pc + 38]
                    local var = co[pc + 39]
                    put(pc, FOP.ACC_MUL_INDEX2_FORLOOP, acc, t1, t2, 13)
                    co[pc + 4] = k
                    co[pc + 5] = j
                    co[pc + 6] = ctrl
                    co[pc + 7] = var
                    co[pc + 8] = co[pc + 40]
                    co[pc + 9] = 52
                end
            end

            -- `acc = acc + t1[i][k] * t2[k][j]` + numeric-for step (canonical
            -- matmul inner loop): GETLOCAL; INDEX_INDEX_RR; INDEX_INDEX_RR;
            -- MUL_ADD_SETLOCAL_FORLOOP.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 56 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == FOP.INDEX_INDEX_RR and
                   not dead[pc + 24] and co[pc + 24] == FOP.INDEX_INDEX_RR and
                   not dead[pc + 44] and co[pc + 44] == FOP.MUL_ADD_SETLOCAL_FORLOOP and
                   co[pc + 45] == co[pc + 1] and
                   no_targets(pc, 15) then
                    local acc = co[pc + 1]
                    local t1 = co[pc + 5]
                    local i = co[pc + 6]
                    local k1 = co[pc + 7]
                    local t2 = co[pc + 25]
                    local k2 = co[pc + 26]
                    local j = co[pc + 27]
                    local ctrl = co[pc + 46]
                    local var = co[pc + 47]
                    local nxt = co[pc + 48]
                    put(pc, FOP.ACC_INDEX2_INDEX2_FORLOOP, acc, t1, t2, 15)
                    co[pc + 4] = i
                    co[pc + 5] = k1
                    co[pc + 6] = k2
                    co[pc + 7] = j
                    co[pc + 8] = ctrl
                    co[pc + 9] = var
                    co[pc + 10] = nxt
                    co[pc + 11] = 60
                end
            end

            -- `dx = x[j] - x[i]; dy = y[j] - y[i]; dz = z[j] - z[i];
            -- d2 = dx*dx + dy*dy + dz*dz` (the nbody distance kernel):
            -- INDEX_RR x2; SUB; SETLOCAL; INDEX_RR x2; SUB; SETLOCAL;
            -- INDEX_RR x2; SUB; SETLOCAL; MUL_RR x2; ADD; MUL_RR; ADD;
            -- SETLOCAL.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 141 <= n and
                   co[pc] == FOP.INDEX_RR and
                   not dead[pc + 12] and co[pc + 12] == FOP.INDEX_RR and
                   not dead[pc + 24] and co[pc + 24] == SUB and
                   not dead[pc + 28] and co[pc + 28] == SETLOCAL and
                   not dead[pc + 32] and co[pc + 32] == FOP.INDEX_RR and
                   not dead[pc + 44] and co[pc + 44] == FOP.INDEX_RR and
                   not dead[pc + 56] and co[pc + 56] == SUB and
                   not dead[pc + 60] and co[pc + 60] == SETLOCAL and
                   not dead[pc + 64] and co[pc + 64] == FOP.INDEX_RR and
                   not dead[pc + 76] and co[pc + 76] == FOP.INDEX_RR and
                   not dead[pc + 88] and co[pc + 88] == SUB and
                   not dead[pc + 92] and co[pc + 92] == SETLOCAL and
                   not dead[pc + 96] and co[pc + 96] == FOP.MUL_RR and
                   not dead[pc + 108] and co[pc + 108] == FOP.MUL_RR and
                   not dead[pc + 120] and co[pc + 120] == ADD and
                   not dead[pc + 124] and co[pc + 124] == FOP.MUL_RR and
                   not dead[pc + 136] and co[pc + 136] == ADD and
                   not dead[pc + 140] and co[pc + 140] == SETLOCAL then
                    local xr = co[pc + 1]
                    local jr = co[pc + 2]
                    local ir = co[pc + 14]
                    local dxr = co[pc + 29]
                    local yr = co[pc + 33]
                    local dyr = co[pc + 61]
                    local zr = co[pc + 65]
                    local dzr = co[pc + 93]
                    local d2r = co[pc + 141]
                    if co[pc + 13] == xr and
                       co[pc + 34] == jr and co[pc + 66] == jr and
                       co[pc + 46] == ir and co[pc + 78] == ir and
                       co[pc + 45] == yr and co[pc + 77] == zr and
                       co[pc + 97] == dxr and co[pc + 98] == dxr and
                       co[pc + 109] == dyr and co[pc + 110] == dyr and
                       co[pc + 125] == dzr and co[pc + 126] == dzr and
                       all_differ(xr, yr, zr, ir, jr, dxr, dyr, dzr, d2r) and
                       no_targets(pc, 36) then
                        put(pc, FOP.NBODY_DIST2, xr, yr, zr, 36)
                        co[pc + 4] = ir
                        co[pc + 5] = jr
                        co[pc + 6] = dxr
                        co[pc + 7] = dyr
                        co[pc + 8] = dzr
                        co[pc + 9] = d2r
                        co[pc + 10] = 144
                    end
                end
            end

            -- The six velocity updates of the nbody inner loop
            -- (`v[i] += d*inv` and `v[j] -= d*inv` per axis) in one dispatch.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 245 <= n and
                   co[pc] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 48] and co[pc + 48] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 96] and co[pc + 96] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 144] and co[pc + 144] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 192] and co[pc + 192] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 240] and co[pc + 240] == FOP.SETINDEX_ADD_MUL_RRR then
                    local vx = co[pc + 1]
                    local ir = co[pc + 2]
                    local dxr = co[pc + 3]
                    local inv = co[pc + 4]
                    local vy = co[pc + 49]
                    local dyr = co[pc + 51]
                    local vz = co[pc + 97]
                    local dzr = co[pc + 99]
                    local jr = co[pc + 146]
                    if co[pc + 50] == ir and co[pc + 98] == ir and
                       co[pc + 52] == inv and co[pc + 100] == inv and
                       co[pc + 148] == inv and co[pc + 196] == inv and
                       co[pc + 244] == inv and
                       co[pc + 53] == ADD and co[pc + 101] == ADD and
                       co[pc + 5] == ADD and
                       co[pc + 149] == SUB and
                       co[pc + 197] == SUB and
                       co[pc + 245] == SUB and
                       co[pc + 145] == vx and co[pc + 147] == dxr and
                       co[pc + 193] == vy and co[pc + 195] == dyr and
                       co[pc + 241] == vz and co[pc + 243] == dzr and
                       co[pc + 194] == jr and co[pc + 242] == jr and
                       all_differ(vx, vy, vz, ir, jr, dxr, dyr, dzr, inv) and
                       no_targets(pc, 72) then
                        put(pc, FOP.NBODY_UPDATE6, vx, vy, vz, 72)
                        co[pc + 4] = ir
                        co[pc + 5] = jr
                        co[pc + 6] = dxr
                        co[pc + 7] = dyr
                        co[pc + 8] = dzr
                        co[pc + 9] = inv
                        co[pc + 10] = 288
                    end
                end
            end

            -- `dest = src * k1 + k2`: MUL_RK; PUSH_OP_KS (ADD); SETLOCAL.
            -- Last, because PUSH_OP_KS is itself produced by the arithmetic
            -- chain pass above.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.MUL_RK and
                   pc + 20 <= n and not dead[pc + 12] and
                   co[pc + 12] == FOP.PUSH_OP_KS and co[pc + 16] == 13 and
                   not dead[pc + 20] and co[pc + 20] == SETLOCAL and
                   no_targets(pc, 6) then
                    put(pc, FOP.ASSIGN_MUL_ADD_K, co[pc + 21], co[pc + 1], co[pc + 2], 6)
                    co[pc + 4] = co[pc + 13]
                end
            end

            -- `target = target <op> t[constant]`: the INDEX_RK rewrite runs
            -- in the expression pass, before this one, so match its output.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 24 <= n and
                   co[pc] == GETLOCAL and co[pc + 4] == FOP.INDEX_RK and
                   co[pc + 16] >= 13 and co[pc + 16] <= 19 and
                   co[pc + 20] == SETLOCAL and co[pc + 21] == co[pc + 1] and
                   no_targets(pc, 6) then
                    local a = co[pc + 1]
                    local t = co[pc + 5]
                    if a ~= t then
                        local kind = co[pc + 16]
                        put(pc, FOP.ASSIGN_INDEX_K, a, t, co[pc + 6], 6)
                        co[pc + 4] = kind
                    end
                end
            end

            -- `GETLOCAL r; CLEARREG; SETLOCAL r`: the push and pop only keep
            -- r alive across the scope clear.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 8 <= n and
                   co[pc] == GETLOCAL and co[pc + 4] == FOP.CLEARREG and
                   co[pc + 8] == SETLOCAL and co[pc + 9] == co[pc + 1] and
                   no_targets(pc, 3) then
                    put(pc, FOP.CLEARREG_KEEP,
                        co[pc + 5], co[pc + 6], co[pc + 1], 3)
                end
            end

            -- Indexed-store plumbing left over after the specific fusions.
            -- Runs late so the larger patterns (`t[k] = {field}`, swap,
            -- set-true loops) keep first claim on these instructions.
            --
            -- `GETLOCAL t; MOVLOCAL kt,k; SETLOCAL bt` stages the target;
            -- the value expression follows, so the fold is independent of
            -- the RHS. `GETLOCAL v; [CLEARREG;] SETINDEX bt,kt` stores it.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 12 <= n and
                   co[pc] == GETLOCAL and co[pc + 4] == FOP.MOVLOCAL and
                   co[pc + 12] == SETLOCAL and no_targets(pc, 4) then
                    put(pc, FOP.INDEX_TARGET_PREP,
                        co[pc + 1], co[pc + 6], co[pc + 5], 4)
                    co[pc + 4] = co[pc + 13]
                end
            end
            for pc = 1, n, 4 do
                if not dead[pc] then
                    if co[pc] == GETLOCAL and pc + 8 <= n and
                       co[pc + 4] == SETINDEX and no_targets(pc, 2) then
                        put(pc, FOP.INDEX_STORE,
                            co[pc + 1], co[pc + 5], co[pc + 6], 2)
                        co[pc + 4] = 8
                    elseif co[pc] == GETLOCAL and pc + 12 <= n and
                           co[pc + 4] == FOP.CLEARREG and
                           co[pc + 8] == SETINDEX and no_targets(pc, 3) then
                        put(pc, FOP.INDEX_STORE,
                            co[pc + 1], co[pc + 9], co[pc + 10], 3)
                        co[pc + 4] = 12
                    end
                end
            end

            -- `t[k] <cmp> r` immediately followed by JMPF: the field-vs-value
            -- condition of a guard (`if self.balance >= x then`).
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.FIELD_R and pc + 16 <= n and
                   not dead[pc + 8] and
                   (co[pc + 8] == GETLOCAL or co[pc + 8] == LOADK) and
                   not dead[pc + 12] and co[pc + 12] >= EQ and
                   co[pc + 12] <= GE and
                   not dead[pc + 16] and co[pc + 16] == JMPF and
                   no_targets(pc, 5) then
                    local od = (co[pc + 8] == GETLOCAL) and co[pc + 9]
                               or -co[pc + 9]
                    put(pc, FOP.JMPF_CMP_FIELD_R, co[pc + 1], co[pc + 2],
                        co[pc + 17], 5)
                    co[pc + 4] = od
                    co[pc + 5] = co[pc + 12]
                end
            end

            -- `u = u <op> k` for an upvalue: GETUPVAL pushes the cell value,
            -- PUSH_OP_KS applies the constant and SETUPVAL stores it back.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == GETUPVAL and pc + 12 <= n and
                   not dead[pc + 4] and co[pc + 4] == FOP.PUSH_OP_KS and
                   not dead[pc + 12] and co[pc + 12] == SETUPVAL and
                   co[pc + 13] == co[pc + 1] and no_targets(pc, 4) then
                    put(pc, FOP.ASSIGN_UV_K, co[pc + 1], co[pc + 5], 0, 4)
                    co[pc + 4] = co[pc + 8]
                end
            end

            -- `self.f = self.f <op> x`: MOVLOCAL staging, field read,
            -- arithmetic, field write. Runs after the main pass, so all four
            -- already exist as fused instructions.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.MOVLOCAL and pc + 28 <= n and
                   not dead[pc + 8] and co[pc + 8] == FOP.FIELD_R and
                   co[pc + 9] == co[pc + 2] and
                   not dead[pc + 16] and
                   (co[pc + 16] == FOP.PUSH_OP_RS or
                    co[pc + 16] == FOP.PUSH_OP_KS) and
                   not dead[pc + 24] and co[pc + 24] == SETFIELD and
                   co[pc + 25] == co[pc + 1] and co[pc + 26] == co[pc + 10] and
                   no_targets(pc, 7) then
                    local od = (co[pc + 16] == FOP.PUSH_OP_RS) and co[pc + 17]
                               or -co[pc + 17]
                    put(pc, FOP.FIELD_ASSIGN_SELF, co[pc + 2], co[pc + 10],
                        od, 7)
                    co[pc + 4] = co[pc + 20]
                end
            end

            -- `t[k] = (t[k] or k0) + k1`: the histogram/accumulator idiom
            -- (`freq[w] = (freq[w] or 0) + 1`). Runs after the target staging
            -- pass above, so INDEX_TARGET_PREP already exists here.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.INDEX_TARGET_PREP and
                   pc + 48 <= n and
                   co[pc + 16] == FOP.INDEX_RR and
                   co[pc + 17] == co[pc + 1] and co[pc + 18] == co[pc + 2] and
                   co[pc + 28] == TESTT and co[pc + 29] == pc + 36 and
                   co[pc + 32] == LOADK then
                    local ok = true
                    for i = 1, 11 do
                        local p = pc + i * 4
                        if p ~= pc + 36 and targets[p] then ok = false break end
                    end
                    if ok then
                        local bt, k0 = co[pc + 4], co[pc + 33]
                        if not dead[pc + 36] and co[pc + 36] == FOP.PUSH_OP_KS and
                           co[pc + 40] == 13 and
                           not dead[pc + 44] and co[pc + 44] == SETINDEX and
                           co[pc + 45] == bt and co[pc + 46] == co[pc + 3] then
                            put(pc, FOP.INDEX_ADD_OR_K, co[pc + 1],
                                co[pc + 2], co[pc + 3], 12)
                            co[pc + 4] = bt
                            co[pc + 5] = k0
                            co[pc + 6] = co[pc + 37]
                        else
                            put(pc, FOP.INDEX_OR_K, co[pc + 1],
                                co[pc + 2], co[pc + 3], 9)
                            co[pc + 4] = bt
                            co[pc + 5] = k0
                        end
                    end
                end
            end

            -- `A and B` as one branch. The compiler emits the pair as
            -- `JMPF(A) -> short` followed by an inverted `JMPF(not B) -> body`;
            -- when the second falls through to the first's target, the two
            -- comparisons can run in one dispatch.
            --
            -- `targets` is built from the pre-optimization code, so it can
            -- still name slots that earlier passes turned into dead filler.
            -- Ask the live code instead: every slot in the span except the
            -- second comparison itself (which is part of the fused op) must
            -- be dead, and no live instruction may jump into any of them.
            -- The live target set is collected once, on the first candidate;
            -- querying it per slot would make compilation quadratic on
            -- guard-heavy functions.
            local live_targets
            local function collect_live_targets()
                live_targets = {}
                for q = 1, n, 4 do
                    if not dead[q] then
                        local t1, t2 = jump_targets(q)
                        if t1 then live_targets[t1] = true end
                        if t2 then live_targets[t2] = true end
                    end
                end
            end

            local function span_clear(pos, len)
                if not live_targets then collect_live_targets() end
                for i = 1, len - 1 do
                    local p = pos + i * 4
                    if i ~= 4 and not dead[p] then
                        return false
                    end
                    if live_targets[p] then
                        return false
                    end
                end
                return true
            end
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 32 <= n and
                   (co[pc] == FOP.JMPF_CMP_RR or co[pc] == FOP.JMPF_CMP_RK) and
                   not dead[pc + 16] and
                   (co[pc + 16] == FOP.JMPF_CMP_RR or
                    co[pc + 16] == FOP.JMPF_CMP_RK) then
                    local k1 = co[pc + 4]
                    local k2 = co[pc + 20]
                    local t1 = co[pc + 3]
                    local t2 = co[pc + 19]
                    local tfalse, ttrue, kind2
                    if k1 > 0 and k2 > 0 and t1 == t2 then
                        -- `if A and B then`: both failures leave the guard and
                        -- a success falls through to the instruction after B.
                        tfalse = t1
                        ttrue = pc + 32
                        kind2 = k2
                    elseif k1 > 0 and k2 < 0 and t1 == pc + 32 then
                        -- `(A and B) or C`: a false A skips B and lands on C,
                        -- which is the first's target. B is stored inverted:
                        -- its own true branch jumps to the body.
                        tfalse = pc + 32
                        ttrue = t2
                        kind2 = -k2
                    end
                    if tfalse and tfalse >= 1 and tfalse <= n and
                       ttrue and ttrue >= 1 and ttrue <= n and
                       span_clear(pc, 8) then
                        local o1 = co[pc]
                        local o2 = co[pc + 16]
                        local a1 = co[pc + 1]
                        local b1 = co[pc + 2]
                        local a2 = co[pc + 17]
                        local b2 = co[pc + 18]
                        put(pc, FOP.JMPF_AND2, a1, b1, k1, 8)
                        co[pc + 4] = (o1 == FOP.JMPF_CMP_RR) and 1 or 0
                        co[pc + 5] = a2
                        co[pc + 6] = b2
                        co[pc + 7] = kind2
                        co[pc + 8] = (o2 == FOP.JMPF_CMP_RR) and 1 or 0
                        co[pc + 9] = ttrue
                        co[pc + 10] = tfalse
                    end
                end
            end
        end

        local function parse_call_args(offset, callname, callwhat)
            local oldreg = fc.nextreg
            local mreg = reserve_reg()
            emit(MARK, mreg, offset, 0)

            if tk == "(" then
                -- A call cannot start on a new line: `f\n(x)` is an
                -- assignment/expression followed by a new statement.
                if line_of(tp) ~= line_of(last_tp) then
                    fail("ambiguous syntax (function call x new statement)")
                end
                advance()
                if tk ~= ")" then
                    while true do
                        compile_expr()
                        if tk == "," then
                            advance()
                        else
                            if top_multi then
                                patch_nres(last_multi_pc, -1)
                            end
                            break
                        end
                    end
                end
                expect(")")
            elseif tk == "{" then
                compile_table()
            elseif tk == "string" then
                local k = addk(tv)
                advance()
                emit(LOADK, k, 0, 0)
            else
                fail("function arguments expected")
            end

            local callpc = emit(CALLD, mreg, 1, 0)
            if no_tail_call then fc.code[callpc + 3] = 2 end
            if callname then
                fc.callnames[callpc] = callname
                fc.callnamewhat[callpc] = callwhat or ""
            end
            fc.nextreg = oldreg
            set_multi(callpc)
            return callpc
        end

        local function compile_suffix(name, what)
            while true do
                if tk == "." then
                    advance()
                    if tk ~= "name" then
                        fail("field name expected")
                    end
                    local fld = tv
                    local k = addk(tv)
                    advance()
                    local fpc = emit(FIELD, k, 0, 0)
                    fc.indexnames[fpc] = name
                    fc.indexwhat[fpc] = what
                    clear_multi()
                    name, what = fld, "field"
                elseif tk == "[" then
                    advance()
                    compile_expr()
                    expect("]")
                    local ipc = emit(INDEX, 0, 0, 0)
                    fc.indexnames[ipc] = name
                    fc.indexwhat[ipc] = what
                    clear_multi()
                    name, what = nil, nil
                elseif tk == "(" or tk == "{" or tk == "string" then
                    parse_call_args(0, name, what)
                    name, what = nil, nil
                elseif tk == ":" then
                    advance()
                    if tk ~= "name" then
                        fail("method name expected")
                    end
                    local m = tv
                    local k = addk(tv)
                    advance()
                    local spc = emit(SELF, k, 0, 0)
                    fc.indexnames[spc] = name
                    fc.indexwhat[spc] = what
                    parse_call_args(1, m, "method")
                    name, what = nil, nil
                else
                    return name, what
                end
            end
        end

        -- Remember which source names produced an arithmetic instruction, so
        -- host errors ("attempt to perform arithmetic on local 'a'") can be
        -- rewritten to the guest expression name.
        local function annotate_op(pc, ln, lw, rn, rw)
            if ln or rn then
                fc.opnames[pc] = { ln, lw, rn, rw }
            end
        end

        local function function_proto(kind, ref)
            local idx
            if kind == "local" then
                idx = ref.func_idx
            elseif kind == "upval" then
                local u = fc.upvals[ref]
                idx = u and u.src and u.src.func_idx
            end
            if not idx then return nil end
            return all_protos[idx]
        end

        local function callable_proto(kind, ref)
            local p = function_proto(kind, ref)
            if p and p.simple then return p end
            return nil
        end

        -- An upvalue that captures a local of the *enclosing* function can be
        -- inlined as an ordinary access to that local (which is a cell by then).
        local function inline_upval_local(upvals, idx)
            local u = upvals and upvals[idx]
            if not u or u.instack ~= 1 then return nil end
            local d = u.src
            if not d or not d.captured then return nil end
            return d
        end

        local function try_inline_call(proto, allow_upvals)
            local sp, stk, stv, stp, slt = pos, tk, tv, tp, last_tp
            local function restore()
                pos, tk, tv, tp, last_tp = sp, stk, stv, stp, slt
            end
            if tk ~= "(" or line_of(tp) ~= line_of(last_tp) then
                return false
            end
            advance()
            local args = {}
            if tk ~= ")" then
                while true do
                    if tk == "name" then
                        local name = tv
                        advance()
                        local d = find_local(fc, name)
                        if not d then
                            restore()
                            return false
                        end
                        args[#args + 1] = { kind = "local", desc = d }
                    elseif tk == "number" or tk == "string" then
                        args[#args + 1] = { kind = "const", value = tv }
                        advance()
                    else
                        restore()
                        return false
                    end
                    if tk == "," then
                        advance()
                    elseif tk == ")" then
                        break
                    else
                        restore()
                        return false
                    end
                end
            end
            if tk ~= ")" then
                restore()
                return false
            end
            advance()
            if #args ~= proto.numparams then
                restore()
                return false
            end

            for p = 1, proto.rawncode - 11, 4 do
                local op = proto.rawcode[p]
                if op == NOP then
                elseif op == GETLOCAL then
                    local a = proto.rawcode[p + 1]
                    if a < 1 or a > proto.numparams then
                        restore()
                        return false
                    end
                elseif op == LOADK or op == LOADBOOL or op == LOADNIL then
                    if op == LOADBOOL and proto.rawcode[p + 3] ~= 0 then
                        restore()
                        return false
                    end
                elseif op == GETUPVAL or op == SETUPVAL then
                    if not allow_upvals or
                       not inline_upval_local(proto.updesc, proto.rawcode[p + 1]) then
                        restore()
                        return false
                    end
                elseif (op >= ADD and op <= POW) or
                       op == UNM or op == NOT or op == LEN then
                else
                    restore()
                    return false
                end
            end

            local divk, firstk, divk_idx = false, nil, nil
            local st = {}
            for p = 1, proto.rawncode - 11, 4 do
                local op = proto.rawcode[p]
                if op == NOP then
                elseif op == GETUPVAL then
                    st[#st + 1] = "V"
                elseif op == SETUPVAL then
                    table.remove(st)
                elseif op == GETLOCAL or op == LOADK or
                       op == LOADBOOL or op == LOADNIL then
                    local tag = "V"
                    if op == LOADK and not firstk then
                        firstk = p
                        tag = "K"
                    end
                    if op == LOADNIL then
                        for _ = 1, proto.rawcode[p + 1] do st[#st + 1] = "V" end
                    else
                        st[#st + 1] = tag
                    end
                elseif op == DIV then
                    local b = table.remove(st)
                    local a = table.remove(st)
                    if p == proto.rawncode - 11 and a == "K" then
                        divk = true
                        divk_idx = addk(proto.consts[proto.rawcode[firstk + 1]])
                    end
                    st[#st + 1] = "V"
                elseif op == UNM or op == NOT or op == LEN then
                    table.remove(st)
                    st[#st + 1] = "V"
                else
                    table.remove(st)
                    table.remove(st)
                    st[#st + 1] = "V"
                end
            end

            local function ins(op, a, b, c, line)
                local pc = emit(op, a, b, c)
                if line then fc.lines[pc] = line end
                return pc
            end

            local inline_start = fc.ncode + 1
            local inline_call_line = line_of(last_tp)

            for p = 1, proto.rawncode - 11, 4 do
                local op = proto.rawcode[p]
                local line = proto.lines and proto.lines[p]
                if op == NOP then
                elseif divk and p == firstk then
                elseif op == GETLOCAL then
                    local arg = args[proto.rawcode[p + 1]]
                    if arg.kind == "local" then
                        local pc = emit_local_get(arg.desc)
                        if line then fc.lines[pc] = line end
                    else
                        ins(LOADK, addk(arg.value), 0, 0, line)
                    end
                elseif op == LOADK then
                    ins(LOADK, addk(proto.consts[proto.rawcode[p + 1]]), 0, 0, line)
                elseif op == GETUPVAL then
                    local pc = emit_local_get(
                        inline_upval_local(proto.updesc, proto.rawcode[p + 1]))
                    if line then fc.lines[pc] = line end
                elseif op == SETUPVAL then
                    local pc = emit_local_set(
                        inline_upval_local(proto.updesc, proto.rawcode[p + 1]))
                    if line then fc.lines[pc] = line end
                elseif op == LOADBOOL then
                    ins(LOADBOOL, proto.rawcode[p + 1], 0, 0, line)
                elseif op == LOADNIL then
                    ins(LOADNIL, proto.rawcode[p + 1], 0, 0, line)
                elseif divk and p == proto.rawncode - 11 then
                    ins(FOP.DIV_K, divk_idx, 0, 0, line)
                else
                    ins(op, 0, 0, 0, line)
                end
            end
            fc.inline_sites[#fc.inline_sites + 1] = {
                start = inline_start,
                finish = fc.ncode,
                name = proto.name,
                call_line = inline_call_line,
            }
            clear_multi()
            fc.has_inline = true
            return true
        end

        local function compile_primary()
            if tk == "number" or tk == "string" then
                local k = addk(tv)
                advance()
                emit(LOADK, k, 0, 0)
                clear_multi()
            elseif tk == "nil" then
                advance()
                emit(LOADNIL, 1, 0, 0)
                clear_multi()
            elseif tk == "true" then
                advance()
                emit(LOADBOOL, 1, 0, 0)
                clear_multi()
            elseif tk == "false" then
                advance()
                emit(LOADBOOL, 0, 0, 0)
                clear_multi()
            elseif tk == "..." then
                if not fc.isvararg then
                    fail("cannot use '...' outside a vararg function")
                end
                -- Lua 5.1's compatibility `arg` local is left nil when the
                -- function actually uses `...`.
                fc.uses_vararg = true
                advance()
                local p = emit(VARARG, 1, 0, 0)
                set_multi(p)
            elseif tk == "function" then
                local defline = line_of(tp)
                advance()
                local idx = compile_funcbody(false, defline)
                emit(CLOSURE, idx, 0, 0)
                clear_multi()
            elseif tk == "{" then
                compile_table()
                clear_multi()
            elseif tk == "name" then
                local name = tv
                advance()
                local kind, ref = resolve_var(name)
                local what = (kind == "upval") and "upvalue" or kind
                local p = function_proto(kind, ref)
                local proto = p and p.simple and p or nil
                if tk == "(" and proto and try_inline_call(proto, kind == "local") then
                    return compile_suffix(nil, nil)
                else
                    local save_no_tail = no_tail_call
                    if p and p.has_inline then no_tail_call = true end
                    emit_var_get(kind, ref)
                    local an, aw = compile_suffix(name, what)
                    no_tail_call = save_no_tail
                    return an, aw
                end
            elseif tk == "(" then
                advance()
                compile_expr()
                expect(")")
                clear_multi()
                compile_suffix(nil, nil)
                return nil
            else
                fail("expression expected")
            end
        end

        local compile_unary

        -- Exponentiation is right-associative and recurses outside compile_expr,
        -- so it gets its own depth counter with the same 200-level cap.
        local pow_level = 0
        local function compile_pow()
            local ln, lw = compile_primary()
            if tk == "^" then
                pow_level = pow_level + 1
                if pow_level > 200 then
                    fail("chunk has too many syntax levels")
                end
                advance()
                local rn, rw = compile_unary()
                local pc = emit(POW, 0, 0, 0)
                annotate_op(pc, ln, lw, rn, rw)
                clear_multi()
                pow_level = pow_level - 1
                return nil
            end
            return ln, lw
        end

        compile_unary = function()
            if tk == "-" then
                advance()
                local on, ow = compile_unary()
                local pc = emit(UNM, 0, 0, 0)
                annotate_op(pc, on, ow, nil, nil)
                clear_multi()
                return nil
            elseif tk == "not" then
                advance()
                compile_unary()
                emit(NOT, 0, 0, 0)
                clear_multi()
                return nil
            elseif tk == "#" then
                advance()
                compile_unary()
                emit(LEN, 0, 0, 0)
                clear_multi()
                return nil
            else
                return compile_pow()
            end
        end

        local function compile_mul()
            local ln, lw = compile_unary()
            while tk == "*" or tk == "/" or tk == "%" do
                local op = tk
                advance()
                local rn, rw = compile_unary()
                local pc
                if op == "*" then
                    pc = emit(MUL, 0, 0, 0)
                elseif op == "/" then
                    pc = emit(DIV, 0, 0, 0)
                else
                    pc = emit(MOD, 0, 0, 0)
                end
                annotate_op(pc, ln, lw, rn, rw)
                clear_multi()
                ln, lw = nil, nil
            end
            return ln, lw
        end

        local function compile_add()
            local ln, lw = compile_mul()
            while tk == "+" or tk == "-" do
                local op = tk
                advance()
                local rn, rw = compile_mul()
                local pc
                if op == "+" then
                    pc = emit(ADD, 0, 0, 0)
                else
                    pc = emit(SUB, 0, 0, 0)
                end
                annotate_op(pc, ln, lw, rn, rw)
                clear_multi()
                ln, lw = nil, nil
            end
            return ln, lw
        end

        local function compile_concat()
            local ln, lw = compile_add()
            if tk ~= ".." then return ln, lw end
            local count = 1
            local fn, fw = ln, lw
            while tk == ".." do
                advance()
                count = count + 1
                if count > 200 then
                    fail("chunk has too many syntax levels")
                end
                local rn, rw = compile_add()
                if count == 2 then
                    -- Remember the last right operand for the two-way case.
                    ln, lw = rn, rw
                end
            end
            local pc
            if count == 2 then
                pc = emit(CONCAT, 0, 0, 0)
                annotate_op(pc, fn, fw, ln, lw)
            else
                pc = emit(FOP.CONCAT_N, count, 0, 0)
                annotate_op(pc, fn, fw, nil, nil)
            end
            clear_multi()
            return nil
        end

        local function compile_compare()
            compile_concat()
            while tk == "==" or tk == "~=" or tk == "<" or tk == "<=" or
                  tk == ">" or tk == ">=" do
                local op = tk
                advance()
                compile_concat()
                if op == "==" then
                    emit(EQ, 0, 0, 0)
                elseif op == "~=" then
                    emit(NE, 0, 0, 0)
                elseif op == "<" then
                    emit(LT, 0, 0, 0)
                elseif op == "<=" then
                    emit(LE, 0, 0, 0)
                elseif op == ">" then
                    emit(GT, 0, 0, 0)
                else
                    emit(GE, 0, 0, 0)
                end
                clear_multi()
            end
        end

        local function compile_and()
            compile_compare()
            local jumps = nil
            while tk == "and" do
                local j = emit(TESTF, 0, 0, 0)
                if not jumps then
                    jumps = {}
                end
                jumps[#jumps + 1] = j
                advance()
                compile_compare()
            end
            if jumps then
                local target = here()
                for i = 1, #jumps do
                    patch_target(jumps[i], target)
                end
                clear_multi()
            end
        end

        local function compile_or()
            compile_and()
            local jumps = nil
            while tk == "or" do
                local j = emit(TESTT, 0, 0, 0)
                if not jumps then
                    jumps = {}
                end
                jumps[#jumps + 1] = j
                advance()
                compile_and()
            end
            if jumps then
                local target = here()
                for i = 1, #jumps do
                    patch_target(jumps[i], target)
                end
                clear_multi()
            end
        end

        compile_expr = function()
            enter_syntax_level()
            clear_multi()
            compile_or()
            syntax_level = syntax_level - 1
        end

        -- ========================================================
        -- Table constructors
        -- ========================================================
        compile_table = function()
            local oldreg = fc.nextreg
            local treg = reserve_reg()
            local mreg = reserve_reg()
            emit(NEWTABLE, 0, 0, 0)
            emit(SETLOCAL, treg, 0, 0)

            expect("{")
            local idx = 0

            local function is_named_field()
                if tk ~= "name" then
                    return false
                end
                local sp = pos
                local stk = tk
                local stv = tv
                local stp = tp
                advance()
                local named = (tk == "=")
                pos = sp
                tk = stk
                tv = stv
                tp = stp
                return named
            end

            local function finish_separator()
                if tk == "," or tk == ";" then
                    advance()
                elseif tk ~= "}" then
                    fail("',' or '}' expected")
                end
            end

            while tk ~= "}" do
                if tk == "[" then
                    advance()
                    local keyold = fc.nextreg
                    local keyreg = reserve_reg()
                    compile_expr()
                    expect("]")
                    emit(SETLOCAL, keyreg, 0, 0)
                    expect("=")
                    compile_expr()
                    emit(SETINDEX, treg, keyreg, 0)
                    fc.nextreg = keyold
                    finish_separator()
                elseif is_named_field() then
                    local key = addk(tv)
                    advance()
                    expect("=")
                    compile_expr()
                    emit(SETFIELD, treg, key, 0)
                    finish_separator()
                else
                    emit(MARK, mreg, 0, 0)
                    compile_expr()
                    idx = idx + 1

                    local last = false
                    if tk == "}" then
                        last = true
                    elseif tk == "," or tk == ";" then
                        advance()
                        last = (tk == "}")
                    else
                        fail("',' or '}' expected")
                    end

                    if last then
                        if top_multi then
                            patch_nres(last_multi_pc, -1)
                            emit(SETLISTMULTI, treg, idx, mreg)
                        else
                            emit(SETLIST, treg, idx, 0)
                        end
                        break
                    else
                        emit(SETLIST, treg, idx, 0)
                    end
                end
            end

            expect("}")
            emit(GETLOCAL, treg, 0, 0)
            -- The constructor's temporary registers (table, list marker, key)
            -- are dead now; clear them so a nested table is not kept alive.
            emit_clearreg(oldreg + 1, fc.maxreg)
            fc.nextreg = oldreg
            clear_multi()
        end

        -- ========================================================
        -- Functions
        -- ========================================================
        compile_funcbody = function(implicit_self, defline)
            local parent_fc = fc
            local child = new_fc(parent_fc, false, 0)
            child.linedefined = defline or line_of(tp)
            fc = child

            local params = {}
            expect("(")
            if implicit_self then
                local d = new_local("self")
                child.numparams = 1
                params[#params + 1] = d
            end

            local vararg = false
            if tk ~= ")" then
                while true do
                    if tk == "..." then
                        vararg = true
                        advance()
                        break
                    elseif tk == "name" then
                        local d = new_local(tv)
                        child.numparams = child.numparams + 1
                        params[#params + 1] = d
                        advance()
                    else
                        fail("parameter name or '...' expected")
                    end
                    if tk == "," then
                        advance()
                        if tk == ")" then
                            fail("parameter expected after ','")
                        end
                    else
                        break
                    end
                end
            end
            expect(")")
            child.isvararg = vararg

            -- Lua 5.1 compatibility: a vararg function gets a hidden `arg`
            -- local holding the extra arguments, unless the body uses `...`
            -- (then the local stays nil, shadowing any global `arg`).
            local vargdesc = nil
            if vararg then
                vargdesc = new_local("arg")
            end

            for i = 1, #params do
                emit_cell(params[i])
            end
            if vargdesc then
                emit_cell(vargdesc)
            end

            parse_block("end")
            child.lastlinedefined = line_of(tp)
            expect("end")
            if vargdesc and not child.uses_vararg then
                child.vararg_arg = vargdesc.slot
            end
            emit(RET, 0, 0, 0)
            if not child.has_tfor then
                compact_nops(child)
            end
            local rawncode = child.ncode
            local rawcode = {}
            for i = 1, rawncode do
                rawcode[i] = child.code[i]
            end
            optimize_code(child.code, child.ncode, child)
            if child.ncode > limits.maxCodeSlots then
                error("code exceeds maxCodeSlots", 0)
            end

            -- A leaf that can be expanded at a caller's call site: no
            -- upvalues, no locals/cells, no branches or calls, and a single
            -- arithmetic `return expr`.
            local simple = false
            local upok = true
            for i = 1, #child.upvals do
                if not inline_upval_local(child.upvals, i) then
                    upok = false
                    break
                end
            end
            if not child.isvararg and upok and rawncode >= 12 then
                local lastret = rawncode - 3
                local prevret = rawncode - 7
                if rawcode[lastret] == RET and rawcode[lastret + 1] == 0 and
                   rawcode[prevret] == RET and rawcode[prevret + 1] == 1 then
                    simple = true
                    for p = 1, rawncode - 11, 4 do
                        local op = rawcode[p]
                        if op == NOP then
                        elseif op == GETLOCAL then
                            if rawcode[p + 1] < 1 or
                               rawcode[p + 1] > child.numparams then
                                simple = false
                                break
                            end
                        elseif op == LOADK or op == LOADBOOL or op == LOADNIL then
                            if op == LOADBOOL and rawcode[p + 3] ~= 0 then
                                simple = false
                                break
                            end
                        elseif op == GETUPVAL or op == SETUPVAL then
                            if not inline_upval_local(child.upvals,
                                                      rawcode[p + 1]) then
                                simple = false
                                break
                            end
                        elseif (op >= ADD and op <= POW) or
                               op == UNM or op == NOT or op == LEN then
                        else
                            simple = false
                            break
                        end
                    end
                end
            end

            -- Leading NOPs are `emit_cell` placeholders for parameters and
            -- locals that were never captured. They are pure no-ops, so the
            -- frame can start at the first real instruction.
            local entry = 1
            while entry <= child.ncode and child.code[entry] == NOP do
                entry = entry + 4
            end

            local proto = {
                code = child.code,
                lines = child.lines,
                consts = child.consts,
                updesc = child.upvals,
                numparams = child.numparams,
                isvararg = child.isvararg,
                vararg_arg = child.vararg_arg,
                maxreg = child.maxreg,
                entry = entry,
                rawcode = rawcode,
                rawncode = rawncode,
                simple = simple,
                has_inline = child.has_inline,
                inline_sites = child.inline_sites,
                env = env,
                sourceName = sourceName,
                displayName = displayName,
                shortSrc = syntaxName,
                linedefined = child.linedefined,
                lastlinedefined = child.lastlinedefined,
                name = nil,
                namewhat = nil,
                callnames = child.callnames,
                callnamewhat = child.callnamewhat,
                indexnames = child.indexnames,
                indexwhat = child.indexwhat,
                opnames = child.opnames,
                protos = all_protos,
                limits = limits,
            }
            all_protos[#all_protos + 1] = proto
            local idx = #all_protos

            fc = parent_fc
            return idx
        end

        -- ========================================================
        -- Expression lists
        -- ========================================================
        local function compile_exprlist_assign(n)
            clear_multi()
            local count = 0
            while true do
                compile_expr()
                count = count + 1
                if tk == "," then
                    advance()
                else
                    break
                end
            end

            if count <= n and top_multi then
                patch_nres(last_multi_pc, n - count + 1)
            elseif count < n then
                emit_loadnil(n - count)
            elseif count > n then
                emit_pop(count - n)
            end
            clear_multi()
        end

        local function compile_exprlist_all()
            clear_multi()
            local count = 0
            if tk == "eof" or tk == "end" or tk == "else" or
               tk == "elseif" or tk == "until" or tk == ";" then
                return 0
            end
            while true do
                compile_expr()
                count = count + 1
                if tk == "," then
                    advance()
                else
                    break
                end
            end
            if top_multi then
                local multi_pc = last_multi_pc
                patch_nres(multi_pc, -1)
                clear_multi()
                return -1, count, multi_pc
            end
            clear_multi()
            return count
        end

        -- ========================================================
        -- Statement-level expressions: assignment or call
        -- ========================================================
        local function make_field_target(base_reg, key)
            return { kind = "field", base = base_reg, key = key }
        end

        local function make_index_target(base_reg, key_reg)
            return { kind = "index", base = base_reg, key = key_reg }
        end

        local function parse_prefix_stmt()
            local final_call_pc = nil
            local call_name, call_what = nil, nil

            if tk == "name" then
                local name = tv
                advance()
                local kind, ref = resolve_var(name)
                if tk == "=" or tk == "," then
                    return "target", { kind = kind, ref = ref }
                end
                call_name = name
                call_what = (kind == "upval") and "upvalue" or kind
                emit_var_get(kind, ref)
            elseif tk == "(" then
                advance()
                compile_expr()
                expect(")")
                clear_multi()
            else
                fail("statement expected")
            end

            while true do
                if tk == "." then
                    advance()
                    if tk ~= "name" then
                        fail("field name expected")
                    end
                    local fld = tv
                    local key = addk(tv)
                    advance()
                    if tk == "=" or tk == "," then
                        local breg = reserve_reg()
                        emit(SETLOCAL, breg, 0, 0)
                        return "target", make_field_target(breg, key)
                    end
                    local fpc = emit(FIELD, key, 0, 0)
                    fc.indexnames[fpc] = call_name
                    fc.indexwhat[fpc] = call_what
                    clear_multi()
                    final_call_pc = nil
                    call_name, call_what = fld, "field"
                elseif tk == "[" then
                    advance()
                    local key_start = fc.ncode + 1
                    compile_expr()
                    expect("]")
                    if tk == "=" or tk == "," then
                        local breg = reserve_reg()
                        local kreg = reserve_reg()
                        local code = fc.code
                        local bpc = key_start - 4
                        local is_append =
                            bpc >= 1 and
                            code[bpc] == GETLOCAL and
                            code[key_start] == GETLOCAL and
                            code[bpc + 1] == code[key_start + 1] and
                            code[key_start + 4] == LEN and
                            code[key_start + 8] == LOADK and
                            fc.consts[code[key_start + 9]] == 1 and
                            code[key_start + 12] == ADD
                        local key_store = emit(SETLOCAL, kreg, 0, 0)
                        local base_store = emit(SETLOCAL, breg, 0, 0)
                        if is_append then
                            return "target", {
                                kind = "append", base = breg, key = kreg,
                                key_start = key_start, key_store = key_store,
                                base_store = base_store,
                            }
                        end
                        local target = make_index_target(breg, kreg)
                        target.base_store = base_store
                        target.key_store = key_store
                        return "target", target
                    end
                    local ipc = emit(INDEX, 0, 0, 0)
                    fc.indexnames[ipc] = call_name
                    fc.indexwhat[ipc] = call_what
                    clear_multi()
                    final_call_pc = nil
                    call_name, call_what = nil, nil
                elseif tk == "(" or tk == "{" or tk == "string" then
                    final_call_pc = parse_call_args(0, call_name, call_what)
                    call_name, call_what = nil, nil
                elseif tk == ":" then
                    advance()
                    if tk ~= "name" then
                        fail("method name expected")
                    end
                    local m = tv
                    local key = addk(tv)
                    advance()
                    local spc = emit(SELF, key, 0, 0)
                    fc.indexnames[spc] = call_name
                    fc.indexwhat[spc] = call_what
                    final_call_pc = parse_call_args(1, m, "method")
                    call_name, call_what = nil, nil
                else
                    break
                end
            end

            if final_call_pc then
                return "call", final_call_pc
            end
            fail("function call expected")
        end

        local function emit_store_target(target)
            local k = target.kind
            if k == "local" then
                emit_local_set(target.ref)
            elseif k == "upval" then
                local u = fc.upvals[target.ref]
                if u and u.src then u.src.func_idx = nil end
                emit(SETUPVAL, target.ref, 0, 0)
            elseif k == "global" then
                emit(SETGLOBAL, target.ref, 0, 0)
            elseif k == "field" then
                emit(SETFIELD, target.base, target.key, 0)
            elseif k == "index" or k == "index_fast" then
                emit(SETINDEX, target.base, target.key, 0)
            elseif k == "append" then
                local code = fc.code
                local pure = true
                for p = target.base_store + 4, fc.ncode, 4 do
                    local op = code[p]
                    if op == CALLD or op == SETINDEX or op == SETFIELD or
                       op == SETGLOBAL or op == SETUPVAL or
                       op == SETLIST or op == SETLISTMULTI then
                        pure = false
                        break
                    end
                end
                if pure then
                    for p = target.key_start, target.key_start + 12, 4 do
                        code[p] = NOP
                    end
                    code[target.key_store] = NOP
                    emit(FOP.APPEND, target.base, 0, 0)
                else
                    emit(SETINDEX, target.base, target.key, 0)
                end
            else
                error("bad lvalue", 0)
            end
        end

        local function parse_assignment_or_call()
            local oldreg = fc.nextreg
            local kind, data = parse_prefix_stmt()

            if kind == "call" then
                if tk == "=" or tk == "," then
                    fail("cannot assign to a function call")
                end
                patch_nres(data, 0)
                clear_multi()
                fc.nextreg = oldreg
                return
            end

            local targets = { data }
            while tk == "," do
                advance()
                local k2, d2 = parse_prefix_stmt()
                if k2 ~= "target" then
                    fail("variable expected")
                end
                targets[#targets + 1] = d2
            end

            expect("=")
            compile_exprlist_assign(#targets)
            for i = #targets, 1, -1 do
                emit_store_target(targets[i])
            end
            fc.nextreg = oldreg
            clear_multi()
        end

        -- ========================================================
        -- Blocks and statements
        -- ========================================================
        local function is_block_end()
            return tk == "eof" or tk == "end" or tk == "else" or
                   tk == "elseif" or tk == "until" or tk == ";"
        end

        local function check_goto_scope(g, lbl)
            if lbl.nlocals > g.nlocals then
                local d = fc.locals[g.nlocals + 1]
                error(syntaxName .. ":" .. g.line ..
                      ": syntax error: <goto> at line " .. g.line ..
                      " jumps into the scope of local '" ..
                      (d and d.name or "?") .. "'", 0)
            end
        end

        local function parse_label()
            advance() -- ::
            if tk ~= "name" then
                fail("label expected")
            end
            local name = tv
            advance()
            expect("::")
            local b = fc.blocks[#fc.blocks]
            if b.labels[name] then
                fail("label '" .. name .. "' already defined")
            end
            local lbl = { pc = here(), nlocals = fc.nlocals }
            b.labels[name] = lbl
            b.tail_label = name
            local keep = {}
            for i = 1, #b.gotos do
                local g = b.gotos[i]
                if g.name == name then
                    check_goto_scope(g, lbl)
                    patch_target(g.pc, lbl.pc)
                else
                    keep[#keep + 1] = g
                end
            end
            b.gotos = keep
        end

        local function parse_goto()
            advance() -- goto
            if tk ~= "name" then
                fail("label expected")
            end
            local name = tv
            local gline = line_of(tp)
            advance()
            local g = {
                name = name, pc = emit(JMP, 0, 0, 0),
                nlocals = fc.nlocals, line = gline,
            }
            -- A label already in scope is a backward jump: patch immediately.
            for i = #fc.blocks, 1, -1 do
                local lbl = fc.blocks[i].labels[name]
                if lbl then
                    check_goto_scope(g, lbl)
                    patch_target(g.pc, lbl.pc)
                    return
                end
            end
            local b = fc.blocks[#fc.blocks]
            b.gotos[#b.gotos + 1] = g
        end

        parse_block = function(stop1, stop2, stop3)
            enter_syntax_level()
            local blk = block_open()
            while tk ~= "eof" and tk ~= stop1 and
                  (not stop2 or tk ~= stop2) and
                  (not stop3 or tk ~= stop3) do
                local was_label = (tk == "::")
                local last = parse_stmt()
                if not was_label then
                    blk.tail_label = nil
                end
                -- PUC's chunk grammar allows one ';' after a statement and
                -- stops after return/break.
                accept(";")
                if last then
                    break
                end
            end
            block_close()
            syntax_level = syntax_level - 1
        end

        local function parse_local()
            advance() -- local
            if tk == "function" then
                local defline = line_of(tp)
                advance()
                if tk ~= "name" then
                    fail("local function name expected")
                end
                local fname = tv
                local desc = new_local(tv)
                advance()
                emit(LOADNIL, 1, 0, 0)
                emit(SETLOCAL, desc.slot, 0, 0)
                emit_cell(desc)
                local idx = compile_funcbody(false, defline)
                all_protos[idx].name = fname
                all_protos[idx].namewhat = "local"
                emit(CLOSURE, idx, 0, 0)
                emit_local_set(desc)
                desc.func_idx = idx
                clear_multi()
                return
            end

            local names = {}
            local n = 0
            while true do
                if tk ~= "name" then
                    fail("local variable name expected")
                end
                n = n + 1
                names[n] = tv
                advance()
                if not accept(",") then
                    break
                end
            end

            local has_init = accept("=")
            if has_init then
                compile_exprlist_assign(n)
            else
                emit_loadnil(n)
            end

            local descs = {}
            for i = 1, n do
                descs[i] = new_local(names[i])
            end
            for i = n, 1, -1 do
                emit(SETLOCAL, descs[i].slot, 0, 0)
            end
            for i = 1, n do
                emit_cell(descs[i])
            end
        end

        local function parse_return()
            advance()
            local n, count, multi_pc = compile_exprlist_all()
            if not is_block_end() then
                fail("'end' expected after return")
            end
            if n == -1 and count == 1 and multi_pc and
               fc.code[multi_pc] == CALLD and fc.code[multi_pc + 3] ~= 2 then
                -- Mark this CALLD as a tail call. The VM reuses the current
                -- frame for interpreted targets; native targets are called
                -- normally and fall through to the RET below. C = 2 marks a
                -- call that must keep its frame because the target contains
                -- inlined code whose errors need a traceback frame.
                fc.code[multi_pc + 3] = 1
            end
            emit(RET, n, 0, 0)
            return true
        end

        local function parse_break()
            advance()
            if fc.loop_depth == 0 then
                fail("break outside loop")
            end
            if not is_block_end() then
                fail("'end' expected after break")
            end
            local j = emit(JMP, 0, 0, 0)
            local br = fc.loop_breaks[fc.loop_depth]
            br[#br + 1] = j
            return true
        end

        local function parse_while()
            advance()
            local start = here()
            local jf
            if tk == "true" then
                -- `while true do` needs no test at the top of every iteration;
                -- `break` still leaves through the patched list below.
                advance()
            else
                compile_expr()
                jf = emit(JMPF, 0, 0, 0)
            end
            expect("do")
            local mn, mr = enter_scope()
            fc.loop_depth = fc.loop_depth + 1
            local br = {}
            fc.loop_breaks[fc.loop_depth] = br
            parse_block("end")
            fc.loop_breaks[fc.loop_depth] = nil
            fc.loop_depth = fc.loop_depth - 1
            leave_scope_quiet(mn, mr)
            emit(JMP, start, 0, 0)
            expect("end")
            local target = here()
            if jf then patch_target(jf, target) end
            for i = 1, #br do
                patch_target(br[i], target)
            end
            -- One wipe per loop, not per iteration: every exit path (fall
            -- through, `break`, or a failed condition) lands here.
            emit_clearreg(mr + 1, fc.maxreg)
        end

        local function parse_repeat()
            advance()
            local start = here()
            local mn, mr = enter_scope()
            fc.loop_depth = fc.loop_depth + 1
            local br = {}
            fc.loop_breaks[fc.loop_depth] = br
            parse_block("until")
            expect("until")
            compile_expr()
            emit(JMPF, start, 0, 0)
            fc.loop_breaks[fc.loop_depth] = nil
            fc.loop_depth = fc.loop_depth - 1
            local target = here()
            for i = 1, #br do
                patch_target(br[i], target)
            end
            leave_scope(mn, mr)
        end

        local function parse_numeric_for(name)
            expect("=")
            local mn, mr = enter_scope()
            local ctrl = reserve_reg()
            local limit = reserve_reg()
            local step = reserve_reg()

            compile_expr()
            emit(SETLOCAL, ctrl, 0, 0)
            expect(",")
            compile_expr()
            emit(SETLOCAL, limit, 0, 0)
            if accept(",") then
                compile_expr()
            else
                emit(LOADK, addk(1), 0, 0)
            end
            emit(SETLOCAL, step, 0, 0)

            local desc = new_local(name)
            expect("do")
            local prep = emit(FORPREP, ctrl, 0, 0)
            local body = here()

            emit(GETLOCAL, ctrl, 0, 0)
            emit(SETLOCAL, desc.slot, 0, 0)
            emit_cell(desc)

            fc.loop_depth = fc.loop_depth + 1
            local br = {}
            fc.loop_breaks[fc.loop_depth] = br
            parse_block("end")
            fc.loop_breaks[fc.loop_depth] = nil
            fc.loop_depth = fc.loop_depth - 1
            expect("end")

            emit(FORLOOP, ctrl, body, 0)
            local target = here()
            patch_b(prep, target)
            for i = 1, #br do
                patch_target(br[i], target)
            end
            leave_scope(mn, mr)
        end

        local function parse_generic_for(names, nnames)
            -- The TFOR peephole patterns intentionally look for the NOP/CELL
            -- placeholders, so functions containing a generic for keep them.
            fc.has_tfor = true
            expect("in")
            local mn, mr = enter_scope()
            local freg = reserve_reg()
            local sreg = reserve_reg()
            local creg = reserve_reg()

            compile_exprlist_assign(3)
            emit(SETLOCAL, creg, 0, 0)
            emit(SETLOCAL, sreg, 0, 0)
            emit(SETLOCAL, freg, 0, 0)

            local descs = {}
            for i = 1, nnames do
                descs[i] = new_local(names[i])
            end
            -- Runtime failures in the iterator call belong to the line of the
            -- last expression before `do`, not to `do`/the first statement.
            local exprpos = last_tp
            expect("do")
            local saved_tp = last_tp
            last_tp = exprpos

            local start = here()
            local mreg = reserve_reg()
            local preg = reserve_reg()

            emit(GETLOCAL, freg, 0, 0)
            emit(MARK, mreg, 0, 0)
            emit(GETLOCAL, sreg, 0, 0)
            emit(GETLOCAL, creg, 0, 0)
            emit(CALLD, mreg, nnames, 0)
            emit(PEEK, preg, nnames - 1, 0)
            for i = nnames, 1, -1 do
                emit(SETLOCAL, descs[i].slot, 0, 0)
                emit_cell(descs[i])
            end
            emit(GETLOCAL, preg, 0, 0)
            emit(SETLOCAL, creg, 0, 0)
            emit(GETLOCAL, creg, 0, 0)
            local jf = emit(JMPNIL, 0, 0, 0)
            last_tp = saved_tp

            fc.loop_depth = fc.loop_depth + 1
            local br = {}
            fc.loop_breaks[fc.loop_depth] = br
            parse_block("end")
            fc.loop_breaks[fc.loop_depth] = nil
            fc.loop_depth = fc.loop_depth - 1
            expect("end")

            emit(JMP, start, 0, 0)
            local target = here()
            patch_target(jf, target)
            for i = 1, #br do
                patch_target(br[i], target)
            end
            leave_scope(mn, mr)
        end

        local function parse_for()
            advance()
            if tk ~= "name" then
                fail("for variable name expected")
            end
            local first = tv
            advance()
            if tk == "=" then
                parse_numeric_for(first)
                return
            end

            local names = { first }
            local nnames = 1
            while tk == "," do
                advance()
                if tk ~= "name" then
                    fail("for variable name expected")
                end
                nnames = nnames + 1
                names[nnames] = tv
                advance()
            end
            parse_generic_for(names, nnames)
        end

        local function parse_if()
            advance()
            local endjumps = nil
            while true do
                compile_expr()
                expect("then")
                local jf = emit(JMPF, 0, 0, 0)
                local mn, mr = enter_scope()
                parse_block("end", "elseif", "else")
                leave_scope(mn, mr)

                if tk == "elseif" then
                    local j = emit(JMP, 0, 0, 0)
                    if not endjumps then endjumps = {} end
                    endjumps[#endjumps + 1] = j
                    patch_target(jf, here())
                    advance()
                elseif tk == "else" then
                    local j = emit(JMP, 0, 0, 0)
                    if not endjumps then endjumps = {} end
                    endjumps[#endjumps + 1] = j
                    patch_target(jf, here())
                    advance()
                    local mn2, mr2 = enter_scope()
                    parse_block("end")
                    leave_scope(mn2, mr2)
                    expect("end")
                    local target = here()
                    for i = 1, #endjumps do
                        patch_target(endjumps[i], target)
                    end
                    return
                else
                    expect("end")
                    local target = here()
                    patch_target(jf, target)
                    if endjumps then
                        for i = 1, #endjumps do
                            patch_target(endjumps[i], target)
                        end
                    end
                    return
                end
            end
        end

        local function parse_do()
            advance()
            local mn, mr = enter_scope()
            parse_block("end")
            expect("end")
            leave_scope(mn, mr)
        end

        local function parse_function_stmt()
            local defpos = tp
            local defline = line_of(defpos)
            advance()
            if tk ~= "name" then
                fail("function name expected")
            end
            local oldreg = fc.nextreg
            local name = tv
            local fname = name
            advance()
            local kind, ref = resolve_var(name)
            local namewhat = (kind == "upval") and "upvalue" or kind
            local target
            local method = false

            if tk == "." or tk == ":" then
                namewhat = (tk == ":") and "method" or "field"
                emit_var_get(kind, ref)
                while true do
                    if tk == "." then
                        advance()
                        if tk ~= "name" then
                            fail("field name expected")
                        end
                        fname = tv
                        local key = addk(tv)
                        advance()
                        if tk == "." or tk == ":" then
                            emit(FIELD, key, 0, 0)
                        elseif tk == "(" then
                            local breg = reserve_reg()
                            emit(SETLOCAL, breg, 0, 0)
                            target = make_field_target(breg, key)
                            break
                        else
                            fail("'(' expected")
                        end
                    elseif tk == ":" then
                        advance()
                        if tk ~= "name" then
                            fail("method name expected")
                        end
                        fname = tv
                        local key = addk(tv)
                        advance()
                        if tk ~= "(" then
                            fail("'(' expected")
                        end
                        local breg = reserve_reg()
                        emit(SETLOCAL, breg, 0, 0)
                        target = make_field_target(breg, key)
                        method = true
                        break
                    else
                        fail("'(' expected")
                    end
                end
            else
                target = { kind = kind, ref = ref }
            end

            local idx = compile_funcbody(method, defline)
            all_protos[idx].name = fname
            all_protos[idx].namewhat = namewhat
            -- The definition and its final store belong to the `function`
            -- line, even though the store is emitted after the body.
            local saved_tp = last_tp
            last_tp = defpos
            emit(CLOSURE, idx, 0, 0)
            emit_store_target(target)
            last_tp = saved_tp
            fc.nextreg = oldreg
            clear_multi()
        end

        parse_stmt = function()
            if tk == "local" then
                parse_local()
            elseif tk == "function" then
                parse_function_stmt()
            elseif tk == "if" then
                parse_if()
            elseif tk == "while" then
                parse_while()
            elseif tk == "repeat" then
                parse_repeat()
            elseif tk == "for" then
                parse_for()
            elseif tk == "do" then
                parse_do()
            elseif tk == "break" then
                return parse_break()
            elseif tk == "return" then
                return parse_return()
            elseif tk == "::" then
                parse_label()
            elseif tk == "goto" then
                parse_goto()
            elseif tk == "name" or tk == "(" then
                parse_assignment_or_call()
            else
                fail("statement expected")
            end
        end

        fc = new_fc(nil, true, 0)
        advance()
        local root_block = block_open()
        while tk ~= "eof" do
            local was_label = (tk == "::")
            local last = parse_stmt()
            if not was_label then
                root_block.tail_label = nil
            end
            accept(";")
            if last then
                break
            end
        end
        block_close()
        if tk ~= "eof" then
            fail("'<eof>' expected")
        end
        emit(RET, 0, 0, 0)
        if not fc.has_tfor then
            compact_nops(fc)
        end
        optimize_code(fc.code, fc.ncode, fc)
        if fc.ncode > limits.maxCodeSlots then
            error("code exceeds maxCodeSlots", 0)
        end

        local proto = {
            code = fc.code,
            lines = fc.lines,
            consts = fc.consts,
            updesc = fc.upvals,
            numparams = 0,
            isvararg = true,
            maxreg = fc.maxreg,
            env = env,
            sourceName = sourceName,
            displayName = displayName,
            shortSrc = syntaxName,
            linedefined = 0,
            lastlinedefined = 0,
            updesc = fc.upvals,
            callnames = fc.callnames,
            callnamewhat = fc.callnamewhat,
            indexnames = fc.indexnames,
            indexwhat = fc.indexwhat,
            opnames = fc.opnames,
            protos = all_protos,
            limits = limits,
        }
        all_protos[#all_protos + 1] = proto
        return proto
    end

    local ok, proto = pcall(compile)
    if not ok then
        return nil, tostring(proto)
    end
    return make_closure(proto, {}, env, true)
end

-- Optional second return value: the global environment of the innermost
-- running guest chunk. Host loaders (loadstring/loadfile/require shims) use it
-- so `setfenv(0, t)` affects chunks loaded from inside guest code, as it does
-- in PUC Lua 5.1. The main return value stays the loader function.
local function current_env()
    if getfenv then
        local tenv = getfenv(0)
        if host_globals and tenv ~= host_globals then
            return tenv
        end
    end
    local tr = active_trace
    local frames = tr and tr.frames
    return frames and frames.root_env or nil
end

-- In-process dump/undump. PUC serializes bytecode; GoogiVM has no serializer,
-- so a dump is an opaque token that keeps the prototype alive. Upvalue values
-- are deliberately dropped, matching Lua 5.1's undump semantics.
local dump_registry = {}
local dump_counter = 0
local DUMP_MARK = "\27GVM"

local function guest_dump(fn)
    local info = closure_info[fn]
    if not info then
        return nil
    end
    -- Tokens are only meaningful in this process. Cap the registry so a
    -- long-running host that dumps thousands of closures does not grow it
    -- without bound (old tokens simply stop loading).
    if dump_counter >= 4096 then
        dump_registry = {}
        dump_counter = 0
    end
    dump_counter = dump_counter + 1
    dump_registry[dump_counter] = info[1]
    return DUMP_MARK .. dump_counter
end

local function guest_undump(s, env)
    if type(s) ~= "string" or str_sub(s, 1, 4) ~= DUMP_MARK then
        return nil
    end
    local id = tonumber(str_sub(s, 5))
    local p = id and dump_registry[id]
    if not p then
        return nil
    end
    local e = env or p.env
    local ups = { p, e, false, true }
    for i = 1, #(p.updesc or {}) do
        ups[i + 4] = { v = nil }
    end
    return make_closure(p, ups, e, false)
end

local function guest_getupvalue(fn, i)
    local info = closure_info[fn]
    if not info then
        return nil
    end
    local p = info[1]
    local ud = p.updesc and p.updesc[i]
    if not ud then
        return nil
    end
    local cell = info[i + 4]
    if type(cell) ~= "table" then
        return nil
    end
    return ud.name, cell.v
end

local function guest_setupvalue(fn, i, v)
    local info = closure_info[fn]
    if not info then
        return nil
    end
    local p = info[1]
    local ud = p.updesc and p.updesc[i]
    if not ud then
        return nil
    end
    local cell = info[i + 4]
    if type(cell) ~= "table" then
        return nil
    end
    cell.v = v
    return ud.name
end

-- Guest-aware debug information. `arg` is a guest function or a stack level.
-- Host functions and out-of-range levels return nil so a `debug` shim can fall
-- back to the host implementation.
local function collect_activelines(p, acts)
    if p.lines then
        local lo = p.linedefined or 0
        local hi = p.lastlinedefined or 0
        for _, ln in pairs(p.lines) do
            -- PUC's line table starts after the `function` line and stops at
            -- `end`; a line is active only if it carries code.
            if ln > lo and ln <= hi then
                acts[ln] = true
            end
        end
    end
end

local function guest_info(arg)
    if type(arg) == "function" then
        local info = closure_info[arg]
        if not info then
            return nil
        end
        local p = info[1]
        local acts = {}
        collect_activelines(p, acts)
        return {
            what = (p.linedefined == 0) and "main" or "Lua",
            source = p.sourceName,
            short_src = p.shortSrc or p.sourceName,
            linedefined = p.linedefined or 0,
            lastlinedefined = p.lastlinedefined or 0,
            currentline = -1,
            nups = p.updesc and #p.updesc or 0,
            func = arg,
            name = nil,
            namewhat = "",
            activelines = acts,
        }
    elseif type(arg) == "number" then
        local tr = active_trace
        if not tr or not tr.frames or arg < 1 then
            return nil
        end
        local fi = tr.fi
        local idx = fi - arg + 1
        local fr = tr.frames[idx]
        if not fr then
            return nil
        end
        local p = fr.p
        local curline
        if idx == fi then
            curline = p.lines and p.lines[tr[1]]
        else
            curline = fr.line or (p.lines and p.lines[fr.pc])
        end
        local acts = {}
        collect_activelines(p, acts)
        return {
            what = (p.linedefined == 0) and "main" or "Lua",
            source = p.sourceName,
            short_src = p.shortSrc or p.sourceName,
            linedefined = p.linedefined or 0,
            lastlinedefined = p.lastlinedefined or 0,
            currentline = curline or -1,
            nups = p.updesc and #p.updesc or 0,
            func = fr.cl,
            name = fr.callname or p.name,
            namewhat = fr.callwhat or p.namewhat or "",
            activelines = acts,
        }
    end
    return nil
end

local function guest_traceback(msg, level)
    local tr = active_trace
    if not tr or not tr.frames then
        return nil
    end
    if msg ~= nil and type(msg) ~= "string" then
        return msg
    end
    local body = append_trace("", tr)
    if msg == nil then
        return str_sub(body, 2)
    end
    return msg .. body
end

-- Test/tooling hook: the compiled prototype behind a guest closure. Used by the
-- opcode-coverage tests so a fusion that stops matching cannot pass silently.
local function guest_prototype(fn)
    local info = closure_info[fn]
    return info and info[1] or nil
end

local vm_api = {
    current_env = current_env,
    guest_info = guest_info,
    prototype = guest_prototype,
    dump = guest_dump,
    undump = guest_undump,
    getupvalue = guest_getupvalue,
    setupvalue = guest_setupvalue,
    traceback = guest_traceback,
}

return custom_loadstring, vm_api
