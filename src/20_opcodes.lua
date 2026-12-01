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
