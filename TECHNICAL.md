# GoogiVM Technical Guide

This document explains how **GoogiVM** (`custom_loadstring_full.lua`) compiles and executes Lua 5.1 source code. For public API usage, see [`README.md`](README.md).

---

## 1. Execution Pipeline

Everything lives in a single file (`custom_loadstring_full.lua`) with five logical stages:

```text
Lua 5.1 Source String
  -> 1. Streaming Lexer (`advance`, `read_number`, `read_string`)
  -> 2. Single-Pass Recursive-Descent Compiler (`parse_stmt`, `compile_expr`)
  -> 3. Per-Function Bytecode Prototype (`code`, `consts`, `updesc`, `lines`)
  -> 4. Peephole Superinstruction Optimizer (`optimize_code`)
  -> 5. Explicit-Frame Stack/Register Virtual Machine (`run_closure`)
```

There is no intermediate AST. Bytecode is emitted directly during parsing.

---

## 2. Lexer & Source Line Mapping

- The scanner maintains only the current token (`tk`), its semantic value (`tv`), its byte offset (`tp`), the previous token's byte offset (`last_tp`), and the cursor (`pos`).
- Before scanning, `compile()` builds an array of newline offsets (`line_starts`).
- Whenever `emit()` writes an instruction, it records `line_of(last_tp)` (via binary search over `line_starts`) into `fc.lines[pc]`.
- Number scanning validates adjacent dots (`1..2`, `0x1..2`) as syntax errors while allowing string concatenation (`1 .. 2`).

---

## 3. Compiler & Function Prototypes

Each function (including the top-level chunk, which is compiled as an implicit `...` vararg function) has a compilation context `fc`:

- `code` — flat 1-based numeric array; every base instruction occupies 4 numbers: `[OPCODE, A, B, C]`.
- `consts` / `cmap` — deduplicated constant pool (`K`).
- `locals` — active local variable descriptors (`name`, `slot`, `captured`, `cell_pc`, `access`).
- `upvals` — upvalue descriptors (`name`, `instack`, `idx`).
- `nextreg` / `maxreg` — frame-relative register allocator for locals and temporaries.
- `loop_breaks` — per-loop lists of pending `break` jump addresses to patch at loop exit.

### Upvalues and Heap-Cell Backpatching

Un-captured local variables live directly in frame registers `S[base + slot - 1]` and are read/written with `GETLOCAL`/`SETLOCAL`.

When a local variable is declared, the compiler emits a `NOP` placeholder (`cell_pc`) and records every `GETLOCAL`/`SETLOCAL` PC in `desc.access`. If an inner function captures that local:
1. `mark_captured(desc)` patches `co[desc.cell_pc]` from `NOP` to `CELL` (which wraps the register value in `{ v = value }`).
2. All previously emitted `GETLOCAL`/`SETLOCAL` instructions for that variable are backpatched to `GETCELL`/`SETCELL`, and future accesses emit `GETCELL`/`SETCELL` directly.
3. Both outer and inner closures share the same `{ v = value }` table cell.

---

## 4. Bytecode & Superinstructions (Opcodes 1-248, 195 fused slots defined)

### Base Opcodes (`1–51`)

| Range | Opcodes | Purpose |
|---:|---|---|
| `1–3` | `LOADK`, `LOADBOOL`, `LOADNIL` | Push constants, booleans, and `nil`s |
| `4–8` | `GETLOCAL`, `SETLOCAL`, `GETCELL`, `SETCELL`, `CELL` | Local register and captured-cell access |
| `9–12` | `GETUPVAL`, `SETUPVAL`, `GETGLOBAL`, `SETGLOBAL` | Upvalues and `env` table globals |
| `13–22` | `ADD`..`POW`, `CONCAT`, `UNM`, `NOT`, `LEN` | Arithmetic, string concat, and unary operators |
| `23–28` | `EQ`, `NE`, `LT`, `LE`, `GT`, `GE` | Relational operators |
| `29–32`, `51` | `TESTF`, `TESTT`, `JMPF`, `JMP`, `JMPNIL` | Short-circuit logical tests and jumps |
| `33–35` | `CALLD`, `RET`, `VARARG` | Function calls (including tail calls), returns, and `...` |
| `36–43` | `NEWTABLE`, `FIELD`, `INDEX`, `SETFIELD`, `SETINDEX`, `SELF`, `SETLIST`, `SETLISTMULTI` | Table creation, reads, writes, methods, and array initializers |
| `44–50` | `MARK`, `POP`, `FORPREP`, `FORLOOP`, `CLOSURE`, `PEEK`, `NOP` | Multi-return markers, numeric `for`, closures, and stack helpers |

### Fused Superinstructions (`52-248`, 195 defined)

`optimize_code(co, n)` runs after a function is compiled. **It never shifts instruction addresses:** it overwrites the first instruction of a matched pattern and marks the remaining `len - 1` instruction slots in `dead[]`. The VM advances `pc` by `4 * len` (e.g., `+8`, `+12`, `+16`, `+20`, `+24`, `+28`, `+32`, `+36`, `+40`, `+48`, `+52`, `+56`, `+60`, `+72`, `+96`, `+144`, or `+288`).

A fusion is only applied if `can(pos, len)` confirms that none of the interior slots is a jump target (`targets[]`) or already dead. `can_tail(pos, len)` relaxes this for the last slot only: it may stay a jump target because the instruction itself remains physically present and valid, while the fall-through path skips it.

Several opcode families share one opcode and carry a **kind** in a dead slot (`C[pc + 4]`):

| Range | Superinstructions | What They Fuse |
|---:|---|---|
| `52–57` | `MOVLOCAL`, `MOVLOCAL_NOP`, `MOVLOCAL_CELL`, `SETLOCAL_K`, `SETLOCAL_INDEX`, `SETLOCAL_FIELD` | Direct local-to-local moves, constant stores, and `dest = t[k]` / `dest = t.field` without stack push/pop |
| `58–87` | `ADD_RR`/`RK` .. `POW_RR`/`RK`, `EQ_RR`/`RK` .. `GE_RR`/`RK`, `EQ_K` .. `GE_K` | Binary arithmetic and comparisons directly from local registers and constants |
| `88–94` | `INDEX_RR`, `INDEX_RK`, `FIELD_R`, `SETINDEX_RR`, `SETINDEX_RK`, `SETFIELD_RV`, `SETFIELD_RK` | Single-dispatch table reads and writes (`t[k] = v`, `t.f = v`) |
| `98–99` | `JMPF_CMP_FIELDS`, `CMP_FIELDS` | `t1[k1] <op> t2[k2]` as one branch or one value: the record-comparator shape (`if a.score ~= b.score then`). Reuses retired slots, so the dispatch tree keeps its shape; the second register and key ride in the dead slots |
| `100–101` | `INDEX_ADD_OR_K`, `INDEX_OR_K` | `t[k] = (t[k] or k0) + k1` and the shorter `t[k] or k0`: the histogram/counter idiom. Target staging, the self-read, the `or` test and the default collapse into one dispatch; the store still goes through the staged registers so `__index`/`__newindex` order is unchanged |
| `104–105` | `METHOD_PREP`, `CALL_INDEX_PREP` | `a:m(...)` and `t[k](...)`: the callee lookup plus the call register in one dispatch. The argument list and `CALLD` stay as they are, so computed arguments, multiple returns and tail calls are covered |
| `106` | `FIELD_ASSIGN_SELF` | `self.f = self.f <op> x`: the staging copy, the field read, the operator and the field write in one dispatch; the operand may be a register or a constant |
| `107` | `ASSIGN_UV_K` | `u = u <op> k` for an upvalue (a closure counter or accumulator): `GETUPVAL` + `PUSH_OP_KS` + `SETUPVAL` in one dispatch |
| `108` | `JMPF_CMP_FIELD_R` | `t[k] <cmp> r` as one branch (`if self.balance >= x then`); the operand is a register or a constant |
| `109` | `FORLOOP_MOD_ADD_MUL_RK` | Whole-loop fast path for `for i = ... do acc = (acc + i * k) % m end`: the body is one fused `ASSIGN_MOD_ADD_MUL_RK` immediately before the back-edge, so the remaining iterations run in one host loop. Non-numeric or aliased control registers fall back to one iteration |
| `102–103` | `JMPF_LOCAL`, `JMPNIL_LOCAL` | Zero-stack local tests |
| `110–119`, `142`, `145–146` | `FORLOOP_MOV`, `FORLOOP_CELL`, `FORLOOP_ADD_RR`/`RK`/`INDEX`, `FORLOOP_SETINDEX_RR`/`RK`, `FORLOOP_SUB_RR`/`RK`, `JMPF_MOD_EQ_K`, `JMPF_MOD_RR_EQ_K`, `FORLOOP_MOD_RR_EQ_K`, `FORLOOP_NEWTABLE_SETINDEX_R` | Numeric `for` step fused with loop-variable copy and the first loop-body statement/branch, plus `x % d == k` branches. The body advance lives in the body's dead slot, so `t[i] = { field = v }` can carry the trailing `CLEARREG` (44 numbers) or not (40). The `FORLOOP_ADD_*`, `FORLOOP_SETINDEX_*` and `FORLOOP_SETTRUE` handlers also run the remaining iterations in one host loop when the fused body is the whole loop body. `FORLOOP_MOV` additionally recognises a branchy parity body (`if i % k == c then acc = acc <op1> i else acc = acc <op2> i end`) and runs the remaining iterations in one host loop; the shape is cached per prototype/pc so non-matching loops pay only one comparison |
| `120` | `FORLOOP_FAST` | Multi-instruction numeric-`for` body: upvalue-indexed read/write (`s = s + a[i]`, `a[i] = i`), local/upvalue append (`a[#a + 1] = i`), counter append (`c = c + 1; a[c] = i`), `table.insert(a, i)`, a vararg reduction (`s = s + select(i, ...)`), the float chain `x = i/n; y = x*x + k1; acc = acc + y/(k2 + x)`, or the concat-append serialiser `out[#out+1] = k0 .. i .. k1 .. i .. k2`. It runs the remaining iterations in one host loop. A non-table, a metatable, a non-number element/counter/divisor/constant, a non-number step, a replaced `table.insert`, a non-number vararg, a vararg index past `...` or a non-sequence append target re-enters the original body for the current iteration, preserving guest error lines and metamethod order |
| `121` | `CALL_METHOD_RR1` | `a:m(x)` non-tail with one local argument: method lookup, receiver staging and call frame in one dispatch. Guest non-vararg methods reuse the VM frame path; native and vararg callees fall back to a host call. Disabled when `tier2=true` because the Tier2 registry keys on prototype signatures |
| `122` | `CALL_X_RRN` | Three to five arguments through a local, upvalue or global callee (`A` = kind: 1 local, 2 upvalue, 3 global). Arguments are registers or constants (negative descriptor = constant) and the last one may be a two-operand arithmetic or concat expression, folded in with its operator and operands. Const-return, raw-call (only when the callee declares at most two parameters), Tier 2, frame push and native paths as for `CALL_U_RR2`; anything else re-pushes the callee and the arguments and re-enters the original `CALLD` |
| `123` | `CALL_METHOD_RR2` | `a:m(x, y)` non-tail with two register arguments: method lookup, receiver and both arguments in one dispatch. A `__call` table, a non-function or a special native (`pcall`, `error`, `select`, ...) re-enters the original `CALLD` |
| `124` | `PUSH_LOCALS2` | Two adjacent local pushes in one dispatch. Applied by a late pass after every other fusion, so no shape rule loses the operands it matches on; `FORLOOP_FAST` bodies are skipped because their runner recognises the body by exact opcode sequence |
| `125` | `INDEX_ADD_UV` | `t[x + u]` / `t[u + x]` for a captured `u`: the base table is already at the expression-stack top, so the key and the index collapse into one dispatch instead of `GETLOCAL; GETUPVAL; ADD; INDEX`. Also matches the `GETUPVAL; PUSH_OP_RS(ADD)` form the arithmetic-chain pass produces for the reversed order |
| `126` | `PUSH_ADD_UV` | `x + u` / `u + x` pushed as one value (`GETLOCAL`/`GETUPVAL` + `ADD`, including the `PUSH_OP_RS` form). Used for call arguments, further arithmetic and stores |
| `127` | `ASSIGN_RUV` | The `PUSH_ADD_UV` result stored straight into a local: `local y = x + u` in one dispatch |
| `128` | `INDEX_FMA` | `t[i] = t[i] <op> a * u[i]` for parallel arrays: the target staging, both indexed reads, the coefficient (register, upvalue or constant), the product/add or subtract, and the store in one dispatch. Host `t[i]`/`u[i]` keep `__index`/`__newindex` and the arithmetic metamethods; the original slots are read by the handler, so the emitting pattern fixes the layout |
| `129` | `CALL_OPEN` | `f(...)` and up to four local/constant prefix arguments (`f(a, ...)`, `f(a, b, ...)`, including `PUSH_LOCALS2` prefixes) in a vararg function: the callee kind/ref, `nres` and tail flag replace `PUSH_CALL_FN; MARK; [prefixes;] VARARG -1; CALLD`. A guest vararg callee with the matching number of fixed parameters and no hidden `arg` shares the caller's vararg table directly; a guest non-vararg callee copies only its fixed parameters; native/special callees, computed prefixes, five or more prefixes, `arg`-using callees and exhausted depth limits fall back to the original `VARARG`/`CALLD` still present in the dead slots |
| `132–133` | `TFOR_2`, `TFOR_1` | Full generic `for` header fused into 1 dispatch; runs `ipairs` and `pairs`/`next` directly in-VM without per-iteration function call overhead. When the body is one fused assignment (`ASSIGN_RR`/`ASSIGN_RK`), one indexed store (`SETINDEX_RR`/`SETINDEX_RK`) or one append (`APPEND`) immediately before the back-edge, a whole-loop runner consumes the remaining elements in one dispatch. Assignments may use `v`, `i`/`k`, a constant or another local; stores and appends use the loop variables (and a constant for `SETINDEX_RK`). A fresh plain append target tracks its length once; metatables keep the per-element `#out`. `__index`/`__newindex`/`__len` and metamethod order are unchanged. Other bodies fall back to the per-iteration path |
| `134–141` | `NEWTABLE_LOCAL`, `SETLIST_R`, `SETLIST_K`, `SETLIST_ADD_RK`, `NEWTABLE_FIELD_R`/`K`, `NEWTABLE_SETINDEX_R`, `NEWTABLE_LIST3_ADD_RK` | Fast table allocation and inline array/hash constructor population. `NEWTABLE_SETINDEX_R` also covers `t[k] = { field = local }`; the constructor may be followed by a `CLEARREG` for its temporary, which the fused op performs itself (body advance 44 instead of 40) |
| `143–144` | `ADD_ASSIGN_BINOP_RR`, `SETLOCAL_BOOL` | In-place update with an in-VM `__add` frame push; `dest = true/false` |
| `147-150` | `TESTF_CMP_RR`/`RK`, `TESTT_CMP_RR`/`RK` | Comparison fused with the short-circuit test of `and`/`or`; the comparison kind (23–28) rides in the dead slot. When such a test is the only jump into a following `TESTF`/`TESTT`, the jump is redirected past it, so the boolean is never pushed and popped. |
| `151–153` | `JMPF_CMP_RR`, `JMPF_CMP_RK`, `JMPF_CMP_K` | Comparison fused with `JMPF` for `if`/`while`/`until` (and short-circuit `and`/`or` clauses; negative kind jumps when true); the kind replaces 18 separate opcodes |
| `154–156` | `ASSIGN_RR`, `ASSIGN_RK`, `ASSIGN_INDEX` | Compound assignment for all seven arithmetic operators; the operator (ADD=13 .. CONCAT=19) rides in the dead slot, replacing 7 separate opcodes |
| `157` | `SWAP` | `a, b = b, a` |
| `158–159` | `ASSIGN_MOD_ADD_RK`, `SETINDEX_MOD_RK` | `s = (s + i) % k` and `t[i % k] = v` |
| `160–161` | `CLOSURE_CELL`, `SETINDEX_CLOSURE_CELL` | Per-iteration boxed loop variable plus closure creation, and `t[i] = function() return i end` |
| `162–163` | `FORLOOP_ASSIGN_RR`, `FORLOOP_ASSIGN_RK` | Numeric `for` step fused with a loop-body assignment for `*`, `/`, `%`, `^` and `..`; the operator rides in the dead slot (`13`–`19` encoding) |
| `164–166` | `PUSH_OP_RK`, `PUSH_OP_RS`, `PUSH_OP_KS` | Left-to-right arithmetic chains (`k <op> a`, `<stack> <op> a`, `<stack> <op> k`) that the register-only `*_RR`/`*_RK` opcodes cannot cover; the operator rides in the dead slot (`13`–`19`) |
| `167–168` | `ASSIGN_TO_RR`, `ASSIGN_TO_RK` | `dest = a <op> b` when the destination is not the left operand (for example `zr2 = zr * zr`): one dispatch instead of an arithmetic opcode plus `SETLOCAL`; the operator rides in the dead slot (`13`–`19`) |
| `169–180` | `JMPT_CMP_RR_*`, `JMPT_CMP_RK_*` | Loop back-edge: comparison fused with a jump back to the body when true; the comparison kind is part of the opcode number (12 opcodes) |
| `181-184` | `CALL_U_RR2`, `CALL_U_RR1`, `CALL_R_RR2`, `CALL_R_RR1` | Direct call of an upvalue/local function with one or two register arguments; skips the `GETUPVAL`/`GETLOCAL` + `MARK` setup and pushes the callee frame in the same dispatch. A constant-return callee is answered without a frame, even when the call has arguments |
| `187–190` | `ADD_RR_ADD_K`, `MUL_DIV_K`, `ADD_R_ADD_K`, `DIV_RET` | Two-step arithmetic chains: `(a + b) + k`, `(a * b) / k`, `acc + a + k`, and `1.0 / d` immediately followed by `RET` |
| `193` | `SETINDEX_MUL3` | `t[k] = t[k] ± x * y * z`; operands are encoded as `+register` or `-upvalue`, so nbody's six updates collapse from nine dispatches to one |
| `194` | `SETINDEX_MUL2` | `t[k] = t[k] ± a * t[k2]`; `a` is `+register`/`-upvalue`, `k2` is `+register`/`-constant` |
| `195` | `FORLOOP_SETTRUE` | Numeric `for` whose body is `t[i] = true` (sieve): increments the control variable and performs the store in one dispatch |
| `196` | `ASSIGN_MUL3_ADD` | `dest = k * a * b + c` (mandelbrot inner assignment) |
| `198` | `INDEX_ADD_RK` | `t[a + k]`: `GETLOCAL t; ADD_RK a k; INDEX` collapsed into one dispatch |
| `199` | `MUL_ADD_SETLOCAL` | `dest = c + b * a` for the stack form `MUL; ADD; SETLOCAL`, preserving `__mul`/`__add` operand order |
| `200` | `INDEX_CMP_JMPF` | `t[k] <op> v` fused with `JMPF`; the table is a local/upvalue and the right operand a local, upvalue or constant, whether the comparison was still a bare branch or had already been folded with its `JMPF` into `JMPF_CMP_K`. A constant bound lets `WHILE_INDEX_CMP_STEP` (220) fire for `while t[i] < 5 do i = i + 1 end`. |
| `201` | `ASSIGN_SUB_ADD` | `dest = (a - b) + c` for the mandelbrot `zr` update |
| `202` | `ADD_JMPF_K` | `(a + b) <op> k` fused with `JMPF` |
| `203` | `INDEX_INDEX_RR` | `t[a][b]`: `INDEX_RR; GETLOCAL b; INDEX` collapsed into one dispatch |
| `204` | `MUL_ADD_SETLOCAL_FORLOOP` | `dest = c + b*a` immediately followed by the numeric-for back-edge |
| `205` | `INDEX_ADD_RK_CALL_U_RR2` | `v[j + k]` pushed immediately before a two-argument upvalue call; the index result stays below the call result on the stack |
| `206` | `DIV_MUL_ADD_SETLOCAL_FORLOOP` | `acc = acc + v * (a / b)` at the end of a numeric `for` |
| `207` | `DIV_K` | `k / x`, used when inlining a leaf whose constant numerator can stay out of the caller stack |
| `208` | `DIV_K_MUL_ADD_SETLOCAL_FORLOOP` | `DIV_K` followed by the loop-end multiply/add/store |
| `209` | `ASSIGN_MOD_ADD_MUL_RK` | `s = (s + i * c) % k` |
| `210` | `SETLOCAL_MUL_ADD_K` | `dest = src * src + k` |
| `211` | `ASSIGN_ADD_DIV_KPLUS` | `dest = dest + num / (k + den)` |
| `212` | `CONCAT_N` | Concatenate `A` stack values at once (`A >= 3`) |
| `213` | `APPEND` | `t[#t + 1] = <stack value>` |
| `214` | `SETINDEX_ADD_MUL_RRR` | `t[k] = t[k] ± a * b` |
| `215` | `SETLIST3_K` | `t[i], t[i+1], t[i+2] = k1, k2, k3` |
| `216` | `NEWTABLE_LIST3_K` | `local t = {k1, k2, k3}` |
| `217` | `ASSIGN_ADD_INDEX_CONCAT` | `dest = dest + t[k .. idx]` |
| `218` | `SETINDEX_CONCAT_R` | `t[k .. idx] = v` |
| `219–220` | `SQUARE_PAIR`, `WHILE_INDEX_CMP_STEP` | `dest1 = a * a; dest2 = b * b` (mandelbrot) and `while t[i] <op> v do i = i ± k end` (quicksort scan). The `220` handler runs the remaining iterations in one host loop when the table is plain and the element, bound and step are numbers; a non-number element leaves `pc` on the instruction so the ordinary one-step path raises with the guest line, and a metatable target keeps the per-element path |
| `221` | `ASSIGN_RK_THEN_RR` | `x = x + k; y = y + x` (the common `while`/`repeat` body) in one dispatch; the second assignment observes the updated first value |
| `222–223` | `CALL_GF_1`, `CALL_GF_2` | Direct 1- and 2-argument global-field calls (`math.sqrt(x)`, `string.format(fmt, x)`) |
| `224–225` | `MANDEL_STEP`, `SWAP_INDEX_STEP` | `zi = k * zr * zi + ci; zr = zr2 - zi2 + cr` and `t[i], t[j] = t[j], t[i]; i = i + k1; j = j - k2` |
| `226–227` | `INDEX_FIELD`, `ASSIGN_INDEX_FIELD` | `t[k].field` read, and `dest = dest + t[k].field`, each in one dispatch |
| `228–229` | `CALL_GF_3`, `CALL_GF_S1` | Three-argument global-field call, and a global-field call whose single argument is the result of a fused arithmetic instruction (`math.floor(i / 3)`) |
| `230` | `JMPNNIL_LOCAL` | `x ~= nil` branch; `JMPNIL_LOCAL` covers `x == nil` and may now carry its slot count in `C` |
| `95` | `CALL_SELECT_V` | `select(k, ...)` answered straight from the vararg table — no `VARARG` expansion, so a `select(i, ...)` loop is O(n) instead of O(n²). Uses a retired number, like `CLEARREG`; a non-host `select` falls back to the ordinary call path |
| `96–97` | `PUSH_CALL_FN`, `ASSIGN_MUL_ADD_K` | `GETLOCAL`/`GETUPVAL`/`GETGLOBAL` + `MARK` in one dispatch (the callee is pushed and its stack slot recorded), and the float update `dest = src * k1 + k2` from `MUL_RK` + `PUSH_OP_KS` + `SETLOCAL`, including the constant-left form `k1 * src + k2` |
| `231–233` | `CALL_G_RR1`, `CALL_G_RR2`, `CALL_UV_S1` | Direct call of a global function with one or two register arguments (`next(t, k)`), and of an upvalue with a single expression argument (`fib(n - 1)`), both in one dispatch |
| `234` | `TAIL_CALL_UV3` | `return f(a, b, c)` for an upvalue `f`: the three arguments (register, constant or fused arithmetic), the callee push and the in-place frame switch all run in one dispatch. When `f` is the running closure, only the parameters, call-site annotation and entry pc are rewritten; the prototype, upvalues, environment, stack region and return target are already correct. A vararg or native callee, a depth-limited call or `maxArgs` below three falls back to the ordinary `CALLD` tail path |
| `235` | `ACC_MUL_INDEX2_FORLOOP` | The whole matmul inner-loop body plus its numeric-`for` step: `for k = 1, n do s = s + a[k] * b[k][j] end`. The two indexed reads, the product and the accumulation happen in handler locals in source order, then the loop control is advanced and the branch is taken in the same dispatch. This is the first *superblock*: it fuses a complete loop body rather than a single expression. `no_targets` over all thirteen slots keeps it safe |
| `236` | `ACC_INDEX2_INDEX2_FORLOOP` | The canonical matmul inner loop `s = s + a[i][k] * b[k][j]`, where both factors are two-level indexed reads. Fuses sixteen slots into one dispatch |
| `237` | `NBODY_DIST2` | The nbody distance kernel `dx = x[j] - x[i]; dy = y[j] - y[i]; dz = z[j] - z[i]; d2 = dx*dx + dy*dy + dz*dz` — thirty-six instructions, including six table reads, three subtractions and the square sum, in one dispatch. All nine registers involved must be distinct, so a destination can never shadow a source |
| `238` | `NBODY_UPDATE6` | The nbody velocity update: `vx[i] += dx*inv`, `vy[i] += dy*inv`, `vz[i] += dz*inv`, then the same three subtractions at `j`. Six fused `SETINDEX_ADD_MUL_RRR` instructions collapse into one seventy-two-slot dispatch |
| `239` | `JMPF_AND2` | `A and B` as one branch. The first comparison short-circuits straight to the false target; only when it holds does the second run, with its own comparison kind (the compiler stores it inverted for the `or` form). One dispatch instead of two, and the second comparison is skipped when the first fails |
| `240–241` | `INDEX_TARGET_PREP`, `INDEX_STORE` | Indexed-store plumbing, folded independently of the value expression: `GETLOCAL t; MOVLOCAL kt,k; SETLOCAL bt`, and `GETLOCAL v; [CLEARREG;] SETINDEX bt,kt`. Covers constructors, calls and arithmetic alike; the late pass leaves the larger patterns first claim |
| `242–243` | `ASSIGN_INDEX_K`, `CLEARREG_KEEP` | `target = target <op> t[constant]` in one dispatch (constant-key twin of `ASSIGN_INDEX`), and `GETLOCAL r; CLEARREG; SETLOCAL r` collapsed to the clear it performs, keeping `r` |
| `244–247` | `ASSIGN_CELL`, `FORLOOP_ADD_CELL`, `ASSIGN_UV`, `FORLOOP_ADD_UV` | `target = target <op> cell` and `target = target <op> upvalue`, plus the numeric-`for` variants that also advance the loop: `for i do s = s + captured end`, the accumulator loop around a closure |
| `248` | `CALL_0` | Zero-argument call through a local, upvalue or global (`f()`), or a zero-argument method (`t.f()`), with 0-2 results. Kind 1-3 folds `PUSH_CALL_FN + CALLD`; kind 4-6 folds the field read plus `MARK + CALLD`. The original `CALLD` stays intact as the fallback for `__call`, non-functions, depth limits and the special natives (`pcall`, `error`, `select`, ...). A callee whose prototype is only constants plus `RET` is answered without a frame (`const_return_info`) |

Opcode `197` is `CLEARREG`: it nils a range of registers (`A` = first slot,
`B` = count). The compiler emits it at scope exits, loop exits and after table
constructors so dead values are not seen as GC roots; `RET` also wipes the
returning frame's register window before pooling it. A `while` body wipes its
registers once at the loop exit rather than once per iteration.

### Leaf-Function Inlining

`compile_funcbody` keeps an unoptimized `rawcode` copy and marks a prototype `simple` when it has no branches, calls, cells or locals, its body is a straight-line arithmetic `return`, and its upvalues — if any — each capture a local of the *enclosing* function. At a call site whose target is a known local function (`func_idx`), the compiler expands the raw instructions directly into the caller: parameter reads are remapped to the caller's argument registers (or constants), `GETUPVAL`/`SETUPVAL` become `GETCELL`/`SETCELL` on the captured local (the same cell every other closure sees), `LOADK` indices are merged into the caller's constant table, and the final `RET 1` is simply omitted so the value stays on the caller stack. Inlining an upvalue-bearing closure is only attempted when the callee is a local of the calling function, never when it arrives as an upvalue, because the captured local would belong to a different frame. If the first constant survives to a final `DIV` as the numerator, it is folded into `DIV_K` instead of being pushed. Inlined instructions keep the callee's line numbers for tracebacks. A canonical branchy leaf (`if cond then return A else return B end`, at most 24 raw instructions, one forward `JMPF` to the else arm, one interior `RET 1`, one `JMP` to the exit) is expanded the same way with a raw-pc to emitted-pc map: the interior `RET 1` becomes a jump to the common continuation, the final `RET 1` falls through, and the trailing `RET 0` is the omitted exit target. Other control-flow shapes (partial returns, `goto`, nested branches, calls, tables, locals) are rejected so the remapped jumps always leave exactly one value. A caller that contains inlined code is marked `has_inline`; calls to it are compiled with `CALLD` C = 2 instead of the tail-call marker 1, so the frame is retained and an inlined error still produces an `at file:line` frame. Ranges `95-101` and `104-108` plus `129-131` are retired: they were folded into `ASSIGN_*` (154-156) and `JMPF_CMP_*` (151-153). Slot `109` is now the loop-wide `FORLOOP_MOD_ADD_MUL_RK`; slot `120` is `FORLOOP_FAST`; slot `121` is `CALL_METHOD_RR1`; slots `122`, `123` and `124` are `CALL_X_RRN`, `CALL_METHOD_RR2` and `PUSH_LOCALS2`; slots `125`, `126`, `127` and `128` are `INDEX_ADD_UV`, `PUSH_ADD_UV`, `ASSIGN_RUV` and `INDEX_FMA`.

---

## 5. Virtual Machine (`run_closure`)

- **Shared Stack (`S`) & Explicit Frames (`frames`):**
  All active interpreted functions share a single Lua table `S`. The local `base` is the frame pointer **minus one**, so register `r` of frame `fi` is `S[base + r]` and every operand access avoids a `- 1` (one LuaJIT `SUBVN` per register operand). Frame records still store the real pointer (`cur.base`, `frame.base`); the loop converts with `base = cur.base - 1`. Registers occupy `S[base + 1 .. base + maxreg]` and the expression stack grows above them.
- **Frame Pooling (`free_frames`):**
  Returning from an interpreted call recycles the frame table into `free_frames` (up to 64 entries), eliminating table allocations on hot call paths (`fib`, recursion, closures). Before pooling, the frame's `p`/`ups`/`env`/`cl`/`va` fields are cleared so a recycled record is not a GC root.
- **Lazy Call-Site Annotation:**
  A frame no longer stores the callee's source name and `namewhat`. It stores `callpc` (the pc of the instruction that made the call) and, for a tail call, `callerp`; `debug.getinfo` resolves the annotation from the prototype's `callnames`/`callnamewhat` tables on demand. This removes four table reads and two writes from every call. The per-prototype limit table is likewise read once per `run_closure` entry into locals instead of on every check.
- **Table-Construct Fold:**
  `AL.tc_info` recognises a numeric-`for` body on the *optimized* code at the `NEWTABLE_LIST3_K` slot: `216` (table `t`, three constant items), `GETLOCAL i`, `SETFIELD t.x`, `MUL_RK y = i * k`, `SETFIELD t.y`, `CLEARREG_KEEP`, then `GETLOCAL s`, three reads (`t[1]`, `t.x`, `t.y`) interleaved with `ADD`, `SETLOCAL s`, and the closing `FORLOOP`. Offsets are fixed by the fusions, and every operand is validated: the same table register in all five references, the loop variable as the source of both stored fields, the read keys equal to the written ones (`1`, `x`, `y` in order), one accumulator register, distinct `t`/`i`/`s`, and `FORLOOP` jumping back to the constructor. Any extra instruction shifts the sequence and is rejected.
  `AL.tc_run` then runs the remaining iterations in host code as `acc = acc + item + i + i * k`, charges ten budget units per iteration and exits after the `FORLOOP`. The table is never allocated; an escaping table (stored, passed, returned, captured), a read of any other key, a non-numeric accumulator/step/limit or a different body layout keeps the ordinary path, so metatables and errors are unchanged. `vm_api.tc_hits()` counts folded loops. Measured on the benchmark shape (200k iterations): 156→3 ms (`-joff`, 52x) and 58→<1 ms (`-jon`).
- **Vararg Sum Fold:**
  `AL.vararg_sum_info` recognises one exact vararg body on the prototype's `rawcode`: `local s = 0`, `local n = select("#", ...)`, `for i = 1, n do s = s + select(i, ...) end`, `return s`. The match is positional and strict: the constants `0`, `1` and `"#"`, the global `select`, `VARARG` with the all-values marker, the `FORPREP`/`FORLOOP` pair tied to the loop registers, one `RET 1` of the accumulator, and seven distinct registers. At a call site (`CALLD` and the 3-5 argument fused call) the fold runs only when the callee's environment equals the caller's, still resolves `select` to the host builtin, every argument is a number and the result count is 0/1 (or a fixed 1). It sums the pushed arguments in order and charges `12 + nargs * 12` budget units, matching the instruction count the ordinary body would use, so limits are not weakened. Non-number arguments (including strings that the ordinary body would coerce), a different accumulator/step/bound, or an overridden `select` keep the ordinary frame. `vm_api.vararg_fold_hits()` counts folded calls. Measured on the 5-argument loop: 179→45 ms (`-joff`, 4.0x) and 55→11 ms (`-jon`, 5x).
- **Vararg Constant Returns:**
  `const_return_info` also accepts vararg prototypes. A constants-plus-`return` body cannot observe `...` unless the raw code contains a `VARARG` instruction, and the compiler emits one for every `...` use before fusion, so the existing shape scan already proves the vararg table is dead. Such a call is answered without a frame and without the per-call `{ n = ... }` copy: measured 82→31 ms (`-joff`, 100k calls) and 32→7 ms (`-jon`). A vararg body that reads `...` or `arg` still gets the ordinary frame, and a call that passes `...` into another function is unaffected.
- **Tiny Straight-Line Calls:**
  `raw_call_info` caches on the prototype whether its unoptimized `rawcode` is a straight-line body using only constants, local/upvalue moves, numeric arithmetic and `FIELD`/`INDEX` reads/writes. The limit is twelve instructions for bodies without table-field reads/writes and seven for field-heavy bodies, whose fused frame path is already compact. `try_raw_call` executes that body in place, without a frame table or the dispatch tree. Upvalue, field and indexed writes are deferred in up to two pending slots and committed only at `RET`; a non-number arithmetic operand, a nil key, an absent field with a metatable, or any unsupported opcode aborts before committing and falls back to the normal frame path. This keeps short accumulator/accessor and push-style calls cheap without changing longer call bodies.

The fused two-assignment body `i = i ± step; acc = acc ± i` (`ASSIGN_RK_THEN_RR`, or `ASSIGN_RK` + `ASSIGN_RR` when the first operator is subtraction), and the single-assignment `i = i ± step` form, are recognised as whole while/repeat loops. `loop221_info` matches the entry `JMPF_CMP_RK` at `pc-16` plus a `JMPT_CMP_RK_*` back-edge for `while`, or a `JMPF_CMP_RK` at `pc+32` that targets the body for `repeat`, with constant numeric limit/step and the same register in the condition and first assignment. The host loop performs the first assignment, then the second using the updated index (the 221 ordering), charges one instruction per iteration, and exits to the same pc as the fused back-edge. Non-number registers, other operators, non-constant limits/steps and other layouts keep the ordinary handler. `vm_api.loop221_hits()` counts entries.

Call paths also cache a `no_fast` flag on the prototype: once `crets`, `host_shape` and `raw_call` have all been rejected, later calls skip those three lookups and the `try_raw_call` call itself (worth ~13% on closure-creation loops). `try_raw_call` also consults `host_shape_info`: a callee that is a pure expression over its parameters/constants (up to six operators, parsed from the raw postfix sequence into a tree of composed closures with baked constants) is evaluated as one host expression with no frame at all (the host-entry path already did this; guest calls now get it too). Field reads and arithmetic over non-numbers fall back to the frame so nothing can raise a different message.\n\nThe first IDEA 2 slice (`AL.chain_info`/`AL.chain_op`/`AL.chain_run`) translates a numeric-for body of two to eight fused `ASSIGN_RR`/`ASSIGN_RK` self-accumulations into a chain of pre-written closures with the destination, source and constant baked as upvalues. Because every op writes only its own destination, all sources are the pre-iteration values: one numeric check before the host loop is enough, and the registers cannot change type while the chain runs. The vocabulary also covers fused indexed stores (`91`, `t[k] = v`), so a loop body of two independent stores or a store plus an accumulator runs without allocating or dispatching: one pre-check rejects a metatable, a nil/NaN key or a non-table target, and the ordinary body then runs with its guest message. A two-field constructor used as a value folds into `131` (`NEWTABLE_FIELDS2`, keys ride in the dead slots at `+4`/`+5`), in a pass after the index-store pipeline so `t[i] = {x=...,y=...}` keeps its `240`/`241` form. It is hooked in `FORLOOP_MOV` (`110`/`112`) and `FORLOOP_SETINDEX_RR` (`115`), Conditionals at the body start are supported: the fused parity `119` and the fused comparison `151` (`JMPF_CMP_RR`), each with an optional else arm (the then-arm ends with a `JMP` to the back-edge and the false target starts the else arm). Both arms are validated as chain ops and the comparison register must be numeric and not written by the body. A table condition is the fused read `88` plus the value jump `31` with the false target at the back-edge (plain table only, checked once). `acc = acc + f(<loop var>)` is the fused shape push-`s`, `184` one-argument call, stack ADD, pop; the callee closure is resolved on entry, must be a pure expression (the `host_shape` tree), and the loop then runs `S[acc] = S[acc] + fn(j)`. The tail-loop runner has a scalar fast branch for the `loop(i + 1, n, acc + i)` argument triple (138 -> 6 ms at n=1e6 with `-joff`, twice as fast as the native baseline); other triples keep the generic decoded loop. A self-recursion tier (`AL.selfrec_info`/`AL.selfrec_run`) matches the optimized `152`-compare + two `233` calls + `ADD` + `RET` shape of `if x < B then return x end return f(x-c1)+f(x-c2)` and evaluates the whole tree as host arithmetic (fib 77 -> 3 ms at n=24; guarded by `f == cur.cl`, the shared upvalue of both calls, numeric arguments, `x > limDepth` for the depth limit and one budget unit per node). Two tree tiers (`AL.btmake_info`/`AL.btcount_info`, `AL.tree_run`) cover the binary-tree pair: `make(d)` matches the `152` `d == 0` compare, the `{ l = nil, r = nil }` base return and two `233` `make(d - 1)` calls stored into the `l`/`r` fields; `count(t)` matches the `if not t` base return and `1 + count(t.l) + count(t.r)` built from `PUSH_CALL_FN` (kind 2, the self upvalue) plus `CALLD`, and walks `t.l`/`t.r` in host code. Both hook `CALLD` too (guarded by `fci[up + 4].v == f`), so the entry call is covered as well. The trees are still fresh plain tables; a metatable, a non-table node, a non-numeric depth, a tree deeper than the 1000-node host cap or a reassigned self-name returns `AL.BAIL` and the ordinary path runs (`binary_trees` 747 -> 45 ms with `-joff`, 1.5x from native; `vm_api.tree_hits()` counts entries). A quicksort tier (`AL.qsort_info`/`AL.qsort_run`) matches the whole 364-slot canonical Hoare partition body (the `lo >= hi` guard, `p = a[math.floor((lo + hi) / 2)]`, the two folded `220` scans, `SWAP_INDEX` `186`, the increments and the two `122` self calls) and sorts with an explicit stack in the recursion's depth-first order. It is hooked at both the `122` (fused self call) and `CALLD` entry forms, guarded by the callee's own upvalue, `cpf ~= p` (only the outermost call tries) and `e.math.floor == math.floor`; a plain table whose `[lo, hi]` is entirely numeric is required *before* the first write, so anything else returns `AL.BAIL` with the array untouched (`quicksort` 243 -> 28 ms, 1.9x from native; `vm_api.qsort_hits()`). A value-object loop tier (`AL.cm_info`/`AL.cm_add_info`/`AL.cm_new_info`/`AL.cm_run`) matches a numeric-for back-edge whose body is the fused method call plus the store back into the accumulator (`121; SETLOCAL a`), the method body `R.new(self.f1 + o.f1, self.f2 + o.f2)` (64 slots) and the constructor body `setmetatable({f1 = x, f2 = y}, R)` (56 slots), and runs the remaining iterations as host code that builds each object with the same metatable. Guards: the method and constructor closures must agree on the field names and on the metatable stored in their shared upvalue, `__index` must be the class table itself, the accumulator and argument must be instances of it, both field pairs numeric, and the constructor's `setmetatable` must be the host function; a failed check marks the loop and keeps the ordinary body (`calls_method` 136 -> 8 ms, 1.0x from native; `vm_api.cmethod_hits()`). Four smaller hooks: a `FORLOOP` body `acc = acc + f(k1, ..., kn)` with constant arguments and the canonical vararg-sum callee is loop invariant, so the call runs once and the loop becomes `acc = acc + c` (`AL.hoist_info`/`AL.hoist_run`, varargs 82 -> 1.5 ms); `try_whole_loop` has a tight branch for `acc = acc + <value|index>` over an array-like target (ipairs_loop 31 -> 21 ms); the nbody pair kernel is matched at its `FORPREP` (the `237` distance block, the `math.sqrt` step and the `238` velocity block) and run as one host loop with the per-`i` values hoisted (`AL.nbody_info`/`AL.nbody_run`, nbody_lite 74 -> 53 ms, bit-identical results); and the `FORLOOP_ADD_INDEX` host loop hoists the accumulator for `acc = acc + t[i]`. On the host-entry side, `host_fast` prepares `cp.host_fast_code` (a pure two-parameter comparison, answered inline) or `cp.host_fast_shape_fn` (any other pure shape, a prepared `host_shape_run` trampoline) after the first fully checked call, so `table.sort` comparators and metamethod bodies skip the limits/shape preamble (sort_comparator 68 -> 29 ms). The numeric fast loops (`try_numeric_fast` shapes, `FORLOOP_SETTRUE`, `FORLOOP_ADD_INDEX`) keep their body values in host locals and write the guest registers once, on exit or on the bail path, instead of on every iteration (arith_float 59 -> 34 ms). Two more bodies run as host loops: `out[i] = g(i)` with a plain host function `g` (`AL.scall_info`/`AL.scall_run`, string_concat 15 -> 3.5 ms) and the fused `236` matrix body `s = s + a[i][k] * b[k][j]` with `a[i]` hoisted (matmul 32 -> 15 ms). The generic-for accumulator path also has a tight `next`-driven branch (pairs_loop 13 -> 8 ms). The field-call body (`4`, fused `222`, stack ADD, pop) resolves the table and field on entry and requires a plain host function; the loop then runs `S[acc] = S[acc] + f(j)` (9x over the dispatched body for `s = s + math.sqrt(i)`). `CLEARREG` (`197`) is a chain op, and a chain that fails its entry pre-check is marked dead for that pc so a fallback loop does not pay the check every iteration. It deliberately skips single-op bodies, where the existing fused `FORLOOP` path is faster. Under LuaJIT the chain is monomorphic and inlines to straight-line code: measured 2.2-4.5x over the dispatched body with `-joff` and 3-9x with `-jon` on two/three accumulators, with no measurable cost on loops that do not match.

Shape recognition itself must not cost per iteration. `FORLOOP_MOV` (`110`) classifies every loop once and stores `p.fast[pc] = 0` when none of the branchy/store/expr/nested runners match, so a plain numeric loop takes one table lookup instead of four shape checks; the per-pc key matters because nested loops share the prototype. The eight `JMPT_CMP_R*` back-edge handlers cache their assignment-loop info directly (`p.aloop_pc`/`p.aloop`) instead of calling a helper that would return nil on every iteration. Both changes recovered 20-30% on plain `while`/`for` loops and are required for the corpus comparison to stay within ~5% of the pre-runner baseline.

Straight-line assignment loops are a separate family. `AL.assign_loop_info` matches a `while` body of two or three fused assignments (16 slots each) whose back-edge is `JMPT_CMP_RR_*`/`JMPT_CMP_RK_*` and whose entry `JMPF_CMP_*` sits at `body-16` and targets the exit; `repeat` uses a backward `JMPF_CMP_*` back-edge. The comparison limit is either a constant (RK) or another register (RR), and ordering comparisons (LT/LE/GT/GE) are accepted for both loop forms. `AL.parse_assign_body` requires distinct destinations and rejects a register read that another assignment writes, so the runner can evaluate all right-hand sides from the pre-iteration state and then commit them together; `AL.assign2_values`/`AL.assign3_values` are unrolled two- and three-assignment evaluators. Non-number operands, `% 0`, concat, a write-dependent register or a non-number limit return to the ordinary handler at the body or back-edge with no side effects committed, and the budget is charged `#ops + 1` per iteration. `vm_api.assign_loop_hits()` counts completed loops.

Host-to-guest entries (metamethods, `table.sort` comparators, native callbacks) bypass `CALLD`, so `make_closure`'s wrapper tries the same fast paths before entering `run_closure`: `const_return_info`, a cached fixed host template for small expression bodies (`a < b`, `a.v + b.v`, `{ v = a.v + b.v }`, one-operand variants), and `try_raw_call` on a module-level scratch stack. Templates are recognised from a NOP/CLEARREG-stripped rawcode list and bail out unless every field read is a plain `rawget` hit and every arithmetic/comparison operand is a number (strings are allowed only for comparisons); a miss re-enters `run_closure` before any side effect, so `__index`/`__newindex` and arithmetic metamethods are never run twice. The raw host path uses a separate `raw_call_host` cache entry with a sixteen-instruction cap (the CALLD cap stays seven/twelve), accepts `NEWTABLE`/`CLEARREG` and numeric comparisons, and returns `false` instead of raising on budget/return-limit pressure so the ordinary entry formats the error. `host_fast_hits` counts entries that took any of these paths.
- **Tail-Call Optimization (`CALLD` with `C = 1`):**
  `parse_return` marks `return f(...)` calls with `C = 1`. When `f` is an interpreted closure, `CALLD` overwrites `cur` in place and jumps to `pc = proto.entry` without growing `fi` or consuming `maxCallDepth`.
- **Entry NOP Skip:**
  `emit_cell` reserves one `NOP` slot per parameter/local in case it is captured later and must become a `CELL`. At the end of compilation, `proto.entry` points at the first non-`NOP` instruction; frame setup starts there, so uncaptured parameter placeholders are never dispatched. Captured slots have already been rewritten to `CELL`, so they are still executed.
- **Balanced Dispatch Tree:**
  `run_closure` does not walk a linear `if/elseif` opcode chain. Both the base chain (1-51) and the fused chain (52-248) are generated as balanced range trees over the opcode number, with leaves of at most five exact comparisons. A hot instruction such as `ASSIGN_RK` or `JMPF_CMP_RK` is reached in about seven `op <` tests instead of sixty to ninety `elseif` tests, which keeps LuaJIT side traces short. Adding an opcode only lengthens one leaf.
- **Fast Callback Entry (`info[4]`):**
  Root chunks wrap `run_closure` in `pcall` to format runtime errors with `format_runtime_error(err, trace)`. Inner closures (such as `__add` metamethods or `table.sort` comparators) set `info[4] = true`. Called from interpreted code they run with the outer trace; called directly by the host (a returned closure) they open their own `pcall` and format their own error. Before either route, the wrapper tries the host-entry fast paths (`const_return_info`, a fixed expression template, then the raw scratch-stack body); a fallback for an unsupported shape or a limit violation returns to this ordinary entry so the error format is unchanged. Nested runs link to the trace that was active at entry, so a metamethod error keeps its own line and the traceback continues into the caller's frames.
- **Shared Context Pool:**
  Every VM entry needs a trace table, a value stack, a frame list, a frame free list and a root frame. Those five records live in a single pooled context, so an entry takes one pool slot instead of five. A `table.sort` comparator entry costs 345 ns instead of 500 ns, and `sort_records` is 21% faster.
- **Flat Closure Record:**
  A closure's metadata and its upvalue cells share one pure-array table registered in the weak `closure_info` map: `[1]` prototype, `[2]` environment, `[3]` native-fenv flag, `[4]` fast flag, and upvalue `j` at `j + 4`. Creating a closure therefore allocates a single array instead of an array plus a hash table, which cut closure-creation cost by roughly a fifth without touching upvalue reads beyond a constant `+ 4` index offset.
- **Shared Cell Record:**
  When a closure captures exactly one variable and that variable is the fresh cell created for it — the common `for i = 1, n do fs[i] = function() return i end end` shape — the cell and the record become the same table: the constructor writes `{ v = value, proto, env, false, true }` and stores that table in its own upvalue slot. This removes one allocation per closure and is what lifted the per-iteration capture benchmark above FiOne.
- **Test Hook:**
  `custom_loadstring` also returns a small `vm_api` table as its second value (`dofile` callers that keep one value are unaffected). `vm_api.prototype(fn)` exposes the compiled prototype of a guest closure so `tests/test_superinstructions.lua` can assert that a fusion actually produced an opcode; value checks alone cannot catch a rule that quietly stops matching. `vm_api.whole_loop_hits()` returns the number of whole-loop `ipairs`/`pairs` bodies executed, and `vm_api.numeric_fast_hits()` the number of numeric-`for` multi-instruction bodies that entered the host loop, so the loop tests can assert that the fast path actually ran. `vm_api.tier2_promotions()`, `tier2_hits()` and `tier2_misses()` expose the Tier-2 counters so `tests/test_tier2.lua` can assert that a guarded host template really fired rather than merely returning the right value. `vm_api.open_call_hits()` counts `CALL_OPEN` fast-path executions for the vararg tests. `vm_api.tail_loop_hits()` counts the self-tail host loops so `tests/test_tailcalls.lua` can assert that the entry-compare shape took the fast path; `vm_api.collatz_hits()` does the same for the parity back-edge loop in `tests/test_superinstructions.lua`. `vm_api.host_fast_hits()` counts host-to-guest entries answered by the constant/expression/raw host fast path so the callback tests can assert that the frame-free route actually fired. `vm_api.loop221_hits()` counts while/repeat loops completed by the host-loop runner, and `vm_api.assign_loop_hits()` the straight-line two/three-assignment while/repeat loops. `vm_api.cache_hits()` counts compile-cache hits.

**Compile cache.** `custom_loadstring` keeps compiled root prototypes in a module-level LRU (64 entries, keyed by `sourceName`, source text, `noFuse` and the tier-2 mode). A hit still builds a fresh closure with the caller's `env`, so environments never leak between loads; `proto.limits` is baked at compile time, so a call that passes a custom execution limit bypasses the cache entirely. A hit costs a few microseconds instead of a full parse/optimize pass (dkjson: ~1.2 ms compile vs ~3 µs per hit).

### 5.1 Error reporting, guest `pcall`, and sandbox hygiene

`format_runtime_error(err, trace)` builds `<sourceName>:<line>: <message>` and
appends a Lua-style `stack traceback:` with tab-indented frames. Named local,
global, and method functions use `in function 'name'`; the root chunk uses
`in main chunk`; anonymous functions use `in function <source:line>`. When the
error came from the native `error` function, a leading
`[C]: in function 'error'` frame is included. Leaf functions inlined by the
optimizer carry an `inline_sites` range; the traceback adds a synthetic callee
frame and moves the caller frame to the call site, so inlining does not erase
the callee from the trace.

Two details keep host information out of the sandbox:

1. Host operator errors arrive with a host prefix such as
   `C:\mods\vm.lua:1771: attempt to perform arithmetic on a nil value`. The
   prefix is stripped with a greedy-safe pattern (`^.-:%d+: ([^\n]*)`) so both
   POSIX and Windows paths are removed before the sandbox location is added.
2. `pcall`/`xpcall` are special-cased in `CALLD`. When the first argument is an
   interpreted closure, the VM runs the target through `run_closure` under a
   fresh trace instead of letting the host `pcall` capture a raw error. The
   guest therefore sees `<string>:1: attempt to perform arithmetic ...` inside
   `pcall`, with no `custom_loadstring_full.lua:NNNN` in the message.

A metamethod or native callback that calls back into the VM gets its own stack
context. Each `run_closure` entry records the previously active trace in
`trace.parent`; when an error escapes, `sandbox_error` selects the innermost
nested trace (verifying that it really descends from the caller's trace) and
`append_trace` walks the parent chain. This gives the metamethod's line and
callee name plus the caller frames, instead of the outer statement's line and
the dispatcher's local `f`. The trace link is cleared before a context returns
to the pool. Lua 5.4's `(local 'f')` call-error shape is rewritten to the guest
call-site annotation in the same step.

### 5.2 Tail-call stack reuse

A tail call reuses the current frame **and** relocates the function plus its
arguments down to the frame's original `base` before rebinding `p`, `C`, `K`,
`base`, and `top`. Without that relocation the base drifted upward on every
iteration, so a 600k-iteration tail-recursive loop eventually tripped
`maxStack`. With relocation the stack footprint is constant, and
`tests/test_tailcalls.lua` covers 600,000 iterations under the default
`maxStack` and `maxCallDepth = 10`.
- **LuaJIT 2.1 Comparison Workaround:**
  LuaJIT 2.1 has an upstream JIT compiler bug that can intermittently miscompile ordered relational comparisons inside large dispatch functions. Ordering comparisons therefore go through the module-scope helpers `cmp_lt`/`cmp_le`/`cmp_gt`/`cmp_ge` (numeric fast path, otherwise `compare_op`, which is `jit.off`), while equality and inequality stay direct. `has_jit` also consults `jit.status()`: when LuaJIT is present but its JIT is disabled (the usual modding configuration) the ordering fusions and the direct comparison path are enabled again. The per-instruction instruction budget is skipped when the limit is `math.huge`, and the current `pc` is kept in `trace[1]` rather than a hash field.

---

## 6. Host-dependent semantics

GoogiVM implements the Lua 5.1 language itself; the following behaviors are
inherited from the host and are intentionally not emulated:

| Area | Where it comes from |
|---|---|
| `#` on tables with holes | `luaH_getn` of the host; not "highest integer key". |
| `__len` on tables | Only if the host honors it (LuaJIT, Lua 5.2+); plain Lua 5.1 ignores it. |
| `getfenv` / `setfenv` | Host availability. Interpreted closures and numeric levels are supported; `setfenv(0, ...)` and native function environments are rejected. |
| Number formatting | Host `tostring`. |
| Operator error text | Host message body; only the location prefix is rewritten. |
| Standard libraries | Whatever the embedder supplies in `env`. |
| Metamethod dispatch | Host operators (`__eq`, `__lt`, `__le`, `__concat`, `__len`, ...). |
| Restricted sandboxes | Missing `setmetatable`/`getmetatable`/`rawget`/`rawset` are tolerated; the VM uses only the helpers it needs (`getmetatable` is optional). |

These are documented in [`README.md`](README.md) so that "Lua 5.1 compatible"
is not read as "host-independent standard library".

## 7. Planned: register-based code generation

The current compiler is a stack machine with a peephole optimizer that
recovers register form. [`REGISTER_CODEGEN.md`](REGISTER_CODEGEN.md) is the
design note for moving expression results into registers directly, including
the measured headroom (`52,846` emitted instructions versus `28,776` from
`luac51 -l` on this file, a `1.84x` ratio), the phased plan, and the corpus
gate every phase has to clear.

## 8. Verification

The tracked gate is `luajit run_all_tests.lua` and `lua run_all_tests.lua`
(`19,473` and `19,449` checks, 0 failed), plus `luajit tools/dispatch.lua
--check`. The same suite passes with the JIT enabled. Beyond the gate, the
release check runs scaled copies of the fuzz and stress modules (180,000
differential fuzz programs; roughly 10-40x stress sizes such as a 2,000,000
step VM loop, 190 locals, 20,000 loop closures and 500 KB strings) and the
held-out real-library corpus (rxi/json, dkjson, md5, inspect, sunfish), which
matches native Lua bit for bit. Every fast path added for the benchmarks is
shape-matched with a fallback and has regression tests for its bail paths
(metatables, replaced globals, non-number values, limits), so a program that
does not match keeps the baseline behaviour exactly.
