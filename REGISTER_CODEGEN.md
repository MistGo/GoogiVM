# Register-based code generation — design note

Status: **proposal**, not implemented. Nothing in this document changes the
current behaviour; it describes the next structural step and how to get there
without a cliff-edge rewrite.

## 1. Why

Expressions are compiled for a stack machine. Every operand is pushed with
`GETLOCAL`/`LOADK`/`GETUPVAL` and popped by the consumer, and the peephole
optimizer then tries to recover register form by fusing the sequences it
recognises (187 fused opcodes today).

Measured on the corpus suite (`benchmarks/corpus`) and the compiler's own
source:

| Measurement | Value |
|---|---:|
| Local access (`GETLOCAL`+`SETLOCAL`) share of dispatches | **21.9%** |
| Instructions GoogiVM emits for `custom_loadstring_full.lua` | **52,846** |
| Instructions PUC Lua 5.1 (`luac51 -l`) emits for the same file | **28,776** |
| Ratio | **1.84x** |

The second row is the honest ceiling: a real register machine expresses the
same program in ~54% of the instructions. Some of the difference is absorbed
by fusion (one fused instruction does the work of several base ones), and
some of PUC's instructions are heavier. Even so, the headroom is real but it
is **not 2x** — a full rewrite should be budgeted at roughly **20-30%** on
general code, with numeric kernels improving little because they are already
fused into straight-line handlers.

Two facts shape the plan:

* **Calls are where we look worst.** `dispatch_vm` (32x), `records_oop`
  (26x) and `json_walk` (23x) are the slowest corpus rows; they are
  call-heavy, and they pay `GETLOCAL` per argument plus `PUSH_CALL_FN` plus
  `CALLD`.
* **Cheap pair fusions do not pay.** Fusing adjacent `GETLOCAL`/`SETLOCAL`
  into one opcode measured **+0.24%** (i.e. nothing): a branchy handler costs
  as much as the dispatch it removes. Only straight-line, multi-operation
  handlers (the matmul/nbody superblocks) win. The design must therefore
  remove *stack traffic*, not merely merge dispatches.

## 2. Current model

* `fc.nextreg` is the first free local slot; expression temporaries live
  above it on the shared array `S`, addressed through `top`.
* `compile_expr` leaves exactly one value on the stack (or marks a call that
  returns a variable number of values).
* Statement compilers then pop into locals, or hand values to calls.
* `optimize_code` rewrites the resulting stream into fused opcodes. It never
  shifts code: it overwrites the first slot and marks the rest dead.

## 3. Target model

Compilation returns a **value descriptor** instead of "value on the stack":

```text
{ kind = "reg",   r = <register> }      -- materialised in S[base+r-1]
{ kind = "const", k = <constant index> }
{ kind = "multi", n = <fixed count or -1> }  -- call/vararg expansion
```

Rules:

1. **Registers are S slots below `top`.** No new memory model: `base + r - 1`
   is exactly what `GETLOCAL` already computes. The VM only needs
   destination-register opcodes.
2. **Temporaries are allocated above the locals** and released at statement
   end (classic `freereg`). Locals keep their slots for the whole scope.
3. **Statements write straight into their destination.** `local x = a + b`
   becomes one `ASSIGN_RR`-style instruction, `t[k] = a + b` one indexed
   store. The existing `ASSIGN_*` / `SETLOCAL_*` family already has the right
   semantics; the emitter emits it directly instead of letting the peephole
   rediscover it.
4. **Calls consume a contiguous register window.** Arguments are evaluated
   into consecutive slots and the call instruction names
   `(callee, first_arg, nargs, nresults)` — no pushes, no `MARK`/`POP`
   round-trip.
5. **Stack only where Lua is genuinely multi-valued:** the last argument of a
   call, the last expression of a `return`, `...`, and table-constructor
   tails. Those keep the current `MARK`/`VARARG`/`SETLISTMULTI` machinery.

## 4. Invariants that must not move

Any phase must keep all of these; they are the project's contract:

* Public API: `custom_loadstring(source, env, options)`; `nil, err` on
  compile failure; runtime errors keep `sourceName:line` and the interpreted
  trace.
* Pure Lua; no `load`, `loadstring`, FFI, `debug`, `io`, `os`; no new
  dependencies; empty default environment.
* Lua 5.1 grammar and semantics.
* Evaluation order, including `__index`/`__newindex`/arithmetic metamethods,
  and the left-to-right order of operands.
* Captured locals are heap cells (`GETCELL`/`SETCELL`); loop variables may
  get a fresh cell per iteration.
* Tail calls, varargs, explicit frames, frame pooling, and every execution
  limit (`maxInstructions`, `maxCodeSlots`, ...).
* Traceback line numbers for errors inside an expression.

## 5. Phases

Each phase is a separate branch, merged only if it clears the corpus gate
(see §7). Order is by value per unit of risk.

### Phase 1 — value descriptors, statement destinations

* Introduce the descriptor type and `compile_expr_to(dest)`; keep
  `compile_expr` as a thin wrapper that materialises into a temporary.
* Cover *simple* expressions only: constants, locals, unary, binary
  arithmetic, comparisons, `t[k]`, `t.f`. Anything else falls back to the
  stack path, so the phase is always correct.
* Emit `ASSIGN_*`/`SETLOCAL_*`/`INDEX_*` directly at statement level.
* **Exit:** no semantic change, corpus geomean ≥3% better, all suites green,
  the peephole pass count unchanged (it simply matches less).

### Phase 2 — call ABI

* New call opcode taking `(callee descriptor, first arg register, nargs,
  nresults)`; arguments evaluated into a contiguous window.
* Keep `CALLD` for the multi-value/vararg tail and for native fallbacks.
* Tail calls reuse the same window.
* **Exit:** ≥5% on `dispatch_vm`, `records_oop`, `json_walk`; no regression
  on `varargs` or the tail-call tests.

### Phase 3 — returns from registers

* `return a, b` from registers without `GETLOCAL`+`RET` pairs; multi-value
  tails keep the stack form.
* **Exit:** ≥2% corpus geomean.

### Phase 4 — conditions and short-circuit

* Materialise `and`/`or` and comparison results into registers; branch
  directly on a register.
* **Exit:** ≥2% corpus geomean, no change to truthiness edge cases
  (`0`/`""` are truthy, `nil`/`false` are not).

### Phase 5 — prune

* Delete stack opcodes and fusion rules that the new emitter makes
  unreachable; measure compile time and code size.
* **Exit:** no perf change, smaller optimizer, same coverage table.

## 6. Risks

| Risk | Mitigation |
|---|---|
| Register allocation bugs (clobbered temporaries, wrong `freereg`) | Descriptor API owns allocation; a debug assertion checks `freereg` at every statement boundary under a compile-time flag |
| Multi-value semantics (`f(g())`, `return f()`) | Phase 1 never touches those paths; Phase 2 keeps the stack form for tails |
| Metamethod/evaluation order | Differential tests on every corpus program plus the existing superinstruction tests; add `__index`/`__newindex` logging cases |
| Traceback lines | Fused instructions keep the line of their first slot; add explicit tests for error lines inside expressions |
| Cell semantics | Descriptors carry `is_cell`; captured locals always route through `GETCELL`/`SETCELL` |
| Big-bang regressions | Every phase behind a fallback; the old path stays until the phase proves itself |

## 7. How success is measured

The corpus suite is the gate (`benchmarks/corpus/runner.lua`), in both
`-joff` and `-jon` modes, compared against the previous commit with the
interleaved A/B method (single runs are noisy at ±2%).

* Keep a change only if it improves the corpus geomean by **≥2%** and does
  not regress any workload by more than 2%.
* Numeric suites (`benchmarks/unified`, `benchmarks/pipeline`) are regression
  checks, not targets.
* Instruction count is reported as a ratio to `luac51 -l`; it should fall
  toward 1.0 as phases land.

## 8. Open questions

1. Do we keep the whole `ASSIGN_*`/superblock family as the emitted form, or
   introduce a cleaner register opcode set and retire the fused numbers?
2. Is ~20-30% enough to justify the rewrite, or should the effort go into
   features/correctness instead?
3. Should Phase 1 ship as a refactor (no speed change, simpler optimizer)
   even if the 3% target is not met?

## 9. Measured outcome — the idea did not pay

Before committing to the rewrite, the cheapest concrete slice of Phase 1 was
implemented and measured: `GETLOCAL r` folded straight into `UNM`/`NOT`/`LEN`
(one instruction, no stack round-trip). It covers the exact mechanism a
register emitter would use to remove local traffic.

| Change | `-joff` geomean | `-jon` geomean |
|---|---:|---:|
| `LOCAL_UNARY` (unary on a local) | **+0.5%** | **+0.4%** |
| `PAIR_LOAD` (adjacent local loads/stores) | **+0.2%** | not measured |

Both are inside the noise floor and were reverted. Together with the earlier
result for pair fusion this is three independent null results for the same
kind of change, so the conclusion is not measurement noise:

* **Dispatch is not where the time goes.** Removing 2–6% of the cheapest
  instructions (loads, stores, unary folding) does not move the corpus at
  all. If it did, a 6% instruction reduction would show up as several
  percent.
* **Handler work dominates.** A corpus instruction spends most of its time
  in the table access, arithmetic or string operation itself, not in the
  dispatch tree. A register emitter removes loads and stores — precisely the
  instructions whose handler work is trivial — so it removes the cheap part.
* **The 1.84x instruction-count ratio does not translate.** Many GoogiVM
  instructions are fused and do more work than a PUC instruction; the extra
  ones are the cheapest. Executing 84% more instructions therefore costs far
  less than 84% more time.

Revised expectation: a full register rewrite would remove on the order of
20% of the instruction stream, of which most is cheap, so the realistic gain
is **~5–8%**, not 20–30%. That is a poor return for rewriting the expression
compiler, the call ABI and the peephole set, and it carries real regression
risk in metamethod order, multi-value semantics and tracebacks.

Status: **paused.** The design is kept for the record; the measured evidence
says the effort belongs elsewhere. The same data suggests that the remaining
levers are not bytecode shape but:

* per-instruction *handler* cost on the operations that dominate real code
  (table access, string work, comparisons), which is host-operator work and
  largely outside the VM's control in pure Lua;
* the JIT-on profile, where LuaJIT compiles the dispatch loop and trace shape
  matters more than instruction count;
* call-heavy workloads, which are the worst relative rows (8–9x under `-jon`),
  but where the argument pushes measured above only account for ~3% of local
  traffic.

