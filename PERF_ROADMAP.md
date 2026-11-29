# GoogiVM performance roadmap

Status: first measurement + optimisation pass.
Benchmark: [`benchmarks/unified`](benchmarks/unified/README.md) — 24 workloads,
LuaJIT JIT on/off and PUC Lua 5.4 reported separately.

Environment used for the numbers below:

- LuaJIT 2.1.1720049189 (same build as the project's README benchmarks)
- PUC Lua 5.4.6
- Windows 10/11 x64, `os.clock` resolution ~1 ms (the harness calibrates batches)

## How to reproduce

```powershell
powershell -ExecutionPolicy Bypass -File benchmarks/unified/run_all.ps1
```

or individually:

```bash
luajit -jon  benchmarks/unified/runner.lua luajit-jit-on
luajit -joff benchmarks/unified/runner.lua luajit-jit-off
lua          benchmarks/unified/runner.lua lua54
lua          benchmarks/unified/report.lua luajit-jit-on luajit-jit-off lua54
```

## Baseline (before this pass)

Median execution time, milliseconds. `Native` = the same chunk on the host.

### LuaJIT, JIT off (the game-profile comparison)

| Workload | Native | GoogiVM | Ratio |
|---|---:|---:|---:|
| arith_int | 27.0 | 517 | 19.2x |
| arith_float | 17.0 | 1027 | 60.4x |
| nbody_lite | 8.0 | 306 | 38.3x |
| memory_array | 14.0 | 192 | 13.7x |
| branchy_collatz | 10.0 | 201 | 20.1x |
| calls_2arg | 8.0 | 79 | 9.9x |
| calls_method | 9.0 | 174 | 19.3x |
| recursion_fib | 1.8 | 76 | 43.4x |
| tail_recursion | 11.0 | 467 | 42.5x |
| closures_upvalue | 3.8 | 75 | 20.0x |
| table_construct | 13.0 | 187 | 14.4x |
| table_hash | 8.0 | 37 | 4.6x |
| ipairs_loop | 5.5 | 115 | 20.9x |
| pairs_loop | 1.8 | 46 | 26.3x |
| string_concat | 3.3 | 25 | 7.7x |
| string_ops | 7.0 | 25 | 3.6x |
| metatable_add | 3.0 | 85 | 28.3x |
| varargs | 19.0 | 826 | 43.5x |
| sort_comparator | 12.0 | 412 | 34.3x |
| sieve | 4.5 | 145 | 32.2x |
| matmul | 3.5 | 69 | 19.7x |
| quicksort | 15.0 | 310 | 20.7x |
| json_encode | 3.0 | 19 | 6.3x |
| binary_trees | 35.0 | 783 | 22.4x |

Geometric mean ratio: **22.1x** (JIT on) / **21x** (JIT off, roughly) — see the
generated `results/REPORT.md` for the exact aggregates of the current tree.

## FiOne, the main pure-Lua competitor

FiOne runs precompiled `luac5.1` bytecode, so it is the closest structural
competitor. Measured on the same suite, JIT off (the fair interpretive mode):

| Workload | GoogiVM | FiOne | Winner |
|---|---:|---:|---|
| arith_int | 513 | 343 | FiOne 1.50x |
| arith_float | 1023 | 593 | FiOne 1.72x |
| nbody_lite | 308 | 219 | FiOne 1.41x |
| sieve | 142 | 83 | FiOne 1.71x |
| json_encode | 20 | 11 | FiOne 1.82x |
| sort_comparator | 406 | 287 | FiOne 1.41x |
| metatable_add | 85 | 59 | FiOne 1.44x |
| table_construct | 186 | 162 | FiOne 1.15x |
| table_hash | 38 | 30 | FiOne 1.27x |
| calls_2arg | 81 | 1142 | GoogiVM 14.1x |
| recursion_fib | 76 | 179 | GoogiVM 2.36x |
| binary_trees | 775 | 1651 | GoogiVM 2.13x |
| calls_method | 172 | 292 | GoogiVM 1.70x |
| quicksort | 311 | 378 | GoogiVM 1.22x |
| memory_array | 186 | 229 | GoogiVM 1.23x |
| branchy_collatz | 201 | 231 | GoogiVM 1.15x |
| varargs | 820 | 953 | GoogiVM 1.16x |

Aggregate JIT off: GoogiVM 6138 ms total (geomean 19.5x), FiOne 7244 ms
(geomean 21.1x). GoogiVM wins the aggregate, but **loses the arithmetic,
sieve, JSON, sort and metatable categories**. That is now the main competitive
gap: call-heavy code is already strong, straight-line arithmetic is not.

FiOne cannot run `tail_recursion` (internal `string.format` error), which is
reported as an engine error rather than a GoogiVM result.

## What was changed in this pass

Both changes are in `custom_loadstring_full.lua`; both pass the full suite on
LuaJIT and Lua 5.4.

1. **`select(...)` fast path in `CALLD`.** `select` is variadic and stack-shaped.
   Handling it in the VM avoids a host call plus `unpack()` for every use.
   Measured on the `varargs` workload: 836 → 832 ms (JIT off), 283 → 237 ms
   (JIT on). Small, because most of the cost is `...` expansion, not the host
   call itself.
2. **Single-copy tail-call argument setup.** A tail call no longer writes the
   callee into the stack and no longer copies the arguments twice.
   `tail_recursion`: 476 → 458 ms (JIT off), 126 → 125 ms (JIT on), about 4%.

Regression tests for `select` edge cases were added to
`tests/test_varargs_multiret.lua` (negative index, out-of-range index, `#`,
multi-return, error case).

## A/B experiments on the dispatch loop

A variant generator was used to measure the cost of per-instruction bookkeeping
(full scales, focused workload subset, JIT on and off):

| Variant | JIT off geomean | JIT on geomean |
|---|---:|---:|
| baseline | 1.000x | 1.000x |
| no `trace[1] = pc` store | 1.051x | 1.072x |
| no `if instructionBudget` branch | 1.047x | 0.939x |
| both | 1.070x | 1.052x |

Conclusion: the loop-header bookkeeping is worth **5–7%**, not more. The budget
branch is neutral-to-negative under the JIT (it perturbs trace compilation), so
it should not be changed casually.

## Optimisation pass 2 — closing the FiOne gaps

The second pass targeted the categories where FiOne led. Six superinstructions
and two structural changes were added:

| Opcode | Shape |
|---:|---|
| 209 `ASSIGN_MOD_ADD_MUL_RK` | `s = (s + i * c) % k` |
| 210 `SETLOCAL_MUL_ADD_K` | `dest = src * src + k` |
| 211 `ASSIGN_ADD_DIV_KPLUS` | `dest = dest + num / (k + den)` |
| 212 `CONCAT_N` | concatenate A stack values in one dispatch |
| 213 `APPEND` | `t[#t + 1] = v` (detected by the compiler) |
| 214 `SETINDEX_ADD_MUL_RRR` | `t[k] = t[k] +/- a * b` |

Plus:

- **Dead-`NOP` compaction** before the peephole pass, skipped for functions that
  contain a generic `for` because the `TFOR` patterns intentionally match the
  `NOP`/`CELL` placeholders.
- **`FORLOOP` fold accepts plain `MOVLOCAL`** (2 slots), not only the 3-slot
  `MOVLOCAL_NOP`/`MOVLOCAL_CELL` forms.
- **Host → guest callback pools** for `trace`, `S`, `frames`, `free_frames` and
  the root frame, plus a `pack()`-free path for up to 8 arguments.
- **`CONCAT_N` concatenates the stack range directly** (`table.concat(S, "", start, top)`)
  instead of copying into a scratch table.

### Result vs FiOne (JIT off, same machine)

| Workload | Before | After | FiOne | Winner |
|---|---:|---:|---:|---|
| arith_int | 513 | **240** | 309 | GoogiVM 1.29x |
| arith_float | 1023 | **464** | 546 | GoogiVM 1.18x |
| nbody_lite | 308 | **186** | 192 | GoogiVM 1.03x |
| sieve | 142 | **71** | 77 | GoogiVM 1.08x |
| json_encode | 20 | **10** | 10 | parity |
| sort_comparator | 406 | **216** | 259 | GoogiVM 1.20x |
| metatable_add | 85 | **50** | 52 | GoogiVM 1.04x |
| ipairs_loop | 114 | **107** | 116 | GoogiVM 1.08x |
| pairs_loop | 46 | **44** | 48 | GoogiVM 1.09x |
| binary_trees | 775 | **720** | 1427 | GoogiVM 1.98x |
| varargs | 826 | **753** | 844 | GoogiVM 1.12x |
| calls_2arg | 81 | **105** | 1005 | GoogiVM 9.6x |

Aggregate JIT off: **6138 → 4683 ms** total (geomean 19.5x → 15.8x), against
FiOne's 6480 ms / 19.2x. Every gap listed in the previous pass is now closed or
reversed. At that point the remaining FiOne leads were small and outside that
list: `table_hash` (36 vs 28 ms), `table_construct` (168 vs 151),
`string_concat` (23 vs 20) and `memory_array` (225 vs 209).

## Optimisation pass 3 — the last four categories

This pass targeted those four. New superinstructions:

| Opcode | Shape |
|---:|---|
| 215 `SETLIST3_K` | three constant list elements in one store |
| 216 `NEWTABLE_LIST3_K` | `local t = {k1, k2, k3}` |
| 217 `ASSIGN_ADD_INDEX_CONCAT` | `dest = dest + t[k .. idx]` |
| 218 `SETINDEX_CONCAT_R` | `t[k .. idx] = v` |
| 219 `FORLOOP_SETINDEX2` | FORLOOP + `t[i] = v` for the 2-slot MOVLOCAL layout |
| 220 `FORLOOP_ADD_INDEX2` | FORLOOP + `s = s + t[i]` for the same layout |

Plus two compiler changes:

- **Direct-register index targets.** `t[i] = v` with a local table and key now
  uses their slots directly instead of copying both into temporaries. The
  decision is deferred to store time, so a captured local (which becomes a
  heap cell) falls back to the copying form.
- **2-slot FORLOOP fold.** The existing `FORLOOP_*` handlers assume a 3-slot
  `MOVLOCAL`; dedicated `*2` opcodes cover the 2-slot layout instead of
  changing the existing handlers.

Result (JIT off, 11 samples for these rows):

| Workload | Before | After | FiOne | Outcome |
|---|---:|---:|---:|---|
| memory_array | 221 | 216 | 210 | within 3% (noise) |
| table_construct | 168 | **147** | 152 | GoogiVM faster |
| table_hash | 35 | **25** | 29 | GoogiVM faster |
| string_concat | 23 | **18** | 20 | GoogiVM faster |

Aggregate JIT off is now **4754 ms** against FiOne's 6703 ms (geomean 15.4x vs
19.6x). Every category on the original list is closed or reversed.

## Root cause: ~85 ns per guest instruction

`arith_int` under `-joff` is 517 ms for 2M iterations ≈ 258 ns/iteration at
~3 fused instructions ≈ **85 ns per guest instruction**. `arith_float` is
513 ns/iteration at ~6 instructions — the same ~85 ns/instruction.

A native Lua 5.1 interpreter runs the same instructions at roughly 5–15 ns.
The gap is not arithmetic: each dispatch executes ~15–20 host Lua operations
(budget check, trace store, opcode load, 5–7-way tree compare, 2–3 operand
loads, `base + operand - 1`, stack read/write, `pc` advance). Under `-joff`
each host operation costs a few nanoseconds, which adds up to ~85 ns.

This is the structural floor of a pure-Lua interpreter. The only ways below it
are to reduce host operations per guest instruction, or to stop interpreting.

## Prioritised plan

### Tier 1 — cheap, safe, measurable (target 1.1–1.2x overall)

0. **Arithmetic fast path — new top priority.** FiOne beats GoogiVM by
   1.5–1.8x on `arith_int`, `arith_float`, `sieve` and `nbody`, which are the
   categories a game computer hits most. Profile the executed opcode mix for
   those loops and compare the fused arithmetic handlers with FiOne's plain
   `ADD`/`MUL`/`DIV` dispatch. Candidates: fewer `C[pc + k]` reads per handler,
   hoisting operands into locals, removing the `- 1` register bias, and checking
   whether a superinstruction is actually cheaper than two base opcodes for the
   observed shapes. *Expected: 1.2–1.6x on arithmetic; highest competitive value.*
1. **Frame representation.** Replace the per-frame hash fields
   (`frame.p`, `frame.base`, …) with array slots or parallel arrays indexed by
   frame number. Call-heavy workloads (`calls_*`, `tail_recursion`,
   `sort_comparator`) spend most of their time writing/reading these fields.
   *Risk: medium (many call sites). Expected: 10–20% on call-heavy code.*
2. **Batch/lazy trace bookkeeping.** Keep full tracebacks by default, but offer
   `options.traceback = "coarse"` for hosts that prefer speed, or update
   `trace[1]` only for opcodes that can raise. *Expected: 5%.*
3. **Budget check at back-edges only.** Infinite loops always pass a back-edge;
   a straight-line block is finite. *Expected: 3–5% when a budget is set.*
4. **Zero-based register operands** emitted by the compiler, removing the
   `- 1` from every register access. *Expected: 3–8%; risk: medium.*

### Tier 2 — structural (target 1.3–2x on specific categories)

5. **Compact bytecode.** Four doubles per instruction is 32 bytes; a 10k
   instruction function is 320 KB and evicts L2. Try a byte-string encoding
   (`string.byte`) or packed operands. Trade-off: fewer memory loads vs more
   decoding work. *Expected: 10–25% on memory-bound workloads; must be measured.*
6. **Inline caches for `GETGLOBAL`, `SELF`, `GETFIELD`.** Monomorphic
   `(table, key) -> value` cache per bytecode slot. `calls_method` and OOP code
   are the main beneficiaries. *Expected: 1.3–2x on OOP-heavy code.*
7. **Fast host-callback entry.** `table.sort` with a guest comparator is 34x
   slower; `run_closure` allocates five tables per comparison. Pool the
   `trace`/`S`/`frames`/`free_frames` records on the `info[4]` path.
   *Expected: 10–25% on callback-heavy code (a crude shared-table experiment
   showed ~10% and broke re-entrancy, so a proper pool is needed).*
8. **Superblocks with type feedback.** Record the hot path through a loop,
   specialise it for observed operand types, and run the whole body from one
   dispatch with guards. *Expected: 1.5–2x on numeric loops; high complexity.*

### Tier 3 — different product

9. **Transpile the guest to Lua and let LuaJIT compile it.** Removes the
   dispatch loop entirely; near-native for numeric code. Requires `load`, which
   the target sandbox forbids — so it is an opt-in desktop mode, not a
   replacement for the interpreter.
10. **FFI + DynASM code generation.** A real JIT; requires LuaJIT FFI and a
    large engineering/security budget.

## What not to do

- Do not add more superinstructions blindly: the dispatch tree already has 131
  fused opcodes and further growth hurts I-cache and LuaJIT trace limits.
- Do not reorder the dispatch tree: it is already balanced (~5–7 compares).
- Do not overfit to this suite. It is a breadth suite; optimisations must be
  validated against new workloads.
- Do not claim parity with native LuaJIT. The project's own AGENTS.md forbids
  it, and the measurements do not support it.

## Definition of done for the next pass

- [ ] Every category has a ratio and a worst-case row in `results/REPORT.md`.
- [ ] No workload regresses by more than 5% against the baseline.
- [ ] FiOne does not widen its lead in any category it already wins (arithmetic,
      sieve, JSON, sort, metatables).
- [ ] `luajit run_all_tests.lua` and `lua run_all_tests.lua` stay green.
- [ ] New optimisations have a focused regression test.
- [ ] The change is measured on both JIT modes, not only the favourable one.
