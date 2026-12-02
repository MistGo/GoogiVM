# GoogiVM validation report

> **Historical snapshot.** The counts and timings below were measured when this
> report was written and are not re-generated automatically. The current suite
> is 18,932 checks on LuaJIT and 18,908 on Lua 5.4 (2026-12-02). Use
> `tools/ab_bench.lua` for current performance comparisons.

Two independent stages: the official PUC-Rio Lua 5.1 test suite (correctness)
and a performance pipeline (compile/load, execution, memory, MIPS).

Environment: LuaJIT 2.1.1720049189, PUC Lua 5.1.5, Lua 5.4.6, Windows x64.
Harness code: `benchmarks/official/`, `benchmarks/pipeline/`.

---

## 1. Official Lua 5.1 test suite

The suite is run on **PUC Lua 5.1**, the host it was written for, one module per
process with a timeout:

```powershell
powershell -ExecutionPolicy Bypass -File benchmarks/official/run_all.ps1 `
    -Suite C:\path\to\lua5.1-tests `
    -Lua C:\path\to\lua51.exe -TimeoutSeconds 120
```

`loadstring`/`load`/`loadfile`/`dofile`/`require` are shimmed so dynamically
loaded source runs through the VM. `string.dump` of a guest closure uses an
in-process token understood by the `loadstring` shim (upvalue values are
dropped, as in Lua 5.1's undump).

### Scope

Sixteen language modules are run. Five host-only modules are intentionally
excluded, because they test facilities that do not exist on GoogiVM's target
hosts and are not part of the language implementation:

| Excluded | Why |
|---|---|
| `main.lua` | standalone interpreter, `os.execute`, command-line `arg` |
| `db.lua` | full debug library: line/call/return/count hooks, `getlocal`/`setlocal`, coroutine tracebacks |
| `attrib.lua` | `package`/`require` search paths, `module`, C modules via `loadlib` |
| `api.lua` | the host C API (`lua_State`), not the VM |
| `files.lua` | `io`/`os` file-system semantics (and Windows `os.rename`) |

### Result

**16 passed, 0 failed, 0 timed out** on PUC Lua 5.1:

`gc`, `calls`, `strings`, `literals`, `locals`, `constructs`, `code`,
`nextvar`, `pm`, `events`, `vararg`, `closure`, `errors`, `math`, `sort`,
`verybig`.

LuaJIT is also run for information (12/16). Its four remaining failures are
host-library differences, not VM bugs: finalizer errors are reported to stderr
instead of raised (`gc`), LuaJIT's `%q` does not zero-pad (`strings`), the
locale decimal point handling differs (`literals`), and one error-message check
depends on PUC's exact wording (`errors`).

### Bugs found and fixed during this validation

| Test | Root cause | Fix |
|---|---|---|
| `main.lua` (compile) | a leading `#!` line was parsed as Lua | skip the shebang line, preserving line numbers |
| `events.lua:294`, `locals.lua:79` | `getfenv(0)` returned the current frame's env; `setfenv(1, ...)` then made it differ from the thread env | store `frames.root_env` at entry and return it for level 0 |
| `nextvar.lua:392` (generic `for` with 5 variables) | a captured local (a heap cell) was used as a table register by the direct-slot index optimization; the iterator's table stayed empty | reverted the direct-slot fast path; always copy the base through `GETLOCAL`/`GETCELL` |
| `calls.lua` (hang) | the harness `load(reader)` waited for `nil`; the official reader returns `""` at EOF | treat an empty chunk as EOF and stop on a hard syntax error |
| `gc.lua`, `closure.lua` | dead registers stayed in the register file and the host GC saw them as roots | added opcode 197 `CLEARREG`; emitted at scope exits, loop exits and table constructors; `RET` clears the callee window; pooled frames/traces are cleared |
| `gc.lua` (finalizers) | a weak-key-only `closure_info` kept a finalizer cycle reachable | `closure_info` now uses `__mode="kv"` (a live closure keeps its own record through its host upvalue) |
| `vararg.lua` | legacy `arg` table missing | hidden `arg` local for vararg functions; filled only when the body does not use `...` |
| `locals.lua`, `closure.lua` | `setfenv(0, t)` was rejected | level 0 now updates the thread's guest global environment; host loaders inherit it |
| `calls`, `literals`, `constructs`, `closure` | host `debug.getinfo` saw the wrapper, not the guest prototype | guest-aware `getinfo` (levels, `source`/`short_src`, line ranges, active lines, call-site `name`/`namewhat`), plus guest `getupvalue`/`setupvalue`, `traceback` and dump/undump |
| `errors.lua` | syntax/runtime messages had host wording | PUC chunk ids (`[string "..."]`, `@file`, `=name`), `near` uses the raw lexeme, callee/operand names recovered from call/index/operator annotations, "stack overflow" at the depth limit |
| `errors.lua` (grammar) | leading/duplicate `;` accepted, `f\n(x)` accepted | Lua 5.1 grammar: one `;` after a statement, `return`/`break` end the block, ambiguous call syntax rejected, 200-level syntax limit, 200 locals / 60 upvalues |

The captured-local bug was the most serious: it silently produced an **empty
table** for code such as

```lua
local t = {}
for i = 1, 3 do t[i] = i * 10 end
local g = function() return t end   -- captures t, turning it into a cell
```

At the time of this report the regular regression suite was green:
**18,818 checks on LuaJIT, 18,794 on Lua 5.4** (historical counts), and the
same 18,818 on PUC Lua 5.1. The current counts are in the banner above.

### GC/weak-table issue in detail

GoogiVM keeps registers and temporaries in one Lua table `S`. The host GC
treats every entry of that table as a root, including registers that are dead
at the bytecode level, while PUC traverses only up to the current stack top.

`CLEARREG` (opcode 197) nils a register range at the points where the compiler
knows the values are dead:

- `leave_scope` (block/`if`/`do` exits, and the `while` body end);
- numeric/generic `for` exits, after the back-edge;
- table constructors (the temporary table/list/key registers);
- function returns clear the callee's register window before pooling the frame.

Two further roots were removed: pooled frames/traces now drop `ups`/`env`/`cl`
references, and `closure_info` uses weak values so a finalizer closure's
upvalues do not keep a userdata cycle alive.

### Opcode-level notes

- Generic `for` with more than two variables uses the base path:
  `CALLD` → `PEEK` → `SETLOCAL` × N → `JMPNIL`; TFOR fusions only cover 1–2.
- The captured-local bug lived in the compiler's index-target fast path, not in
  an opcode handler: it used the local's slot directly instead of the temp that
  `GETLOCAL`/`GETCELL` produced.
- The compatibility `arg` local shares the `va` table already built for `...`.
- `CLEARREG` reuses the unused opcode 197 slot, so the generated dispatch tree
  does not need a new top-level comparison.

---

## 2. Performance pipeline

```powershell
lua51 benchmarks/pipeline/runner.lua puc51              # native PUC 5.1 vs VM
luajit -joff benchmarks/pipeline/runner.lua luajit-jit-off
```

`SCALE=1`, three samples after one warm-up. Compile/load time is measured
separately; memory is the `collectgarbage("count")` growth across the run
(allocation pressure, including garbage).

### Native PUC Lua 5.1 vs GoogiVM

| Workload | Native compile | VM compile | Native exec | VM exec | Ratio | Native KB | VM KB |
|---|---:|---:|---:|---:|---:|---:|---:|
| nbody | 0.0 | 24.0 | 106 | 2896 | 27.3x | 0.0 | 0.0 |
| spectral-norm | 0.0 | 24.0 | 200 | 3340 | 16.7x | 0.0 | 0.0 |
| mandelbrot | 0.0 | 24.0 | 41 | 1265 | 30.9x | 0.0 | 0.0 |
| binary-trees | 0.0 | 24.0 | 27 | 656 | 24.3x | 1.3 | 1.8 |
| fannkuch-redux | 0.0 | 24.0 | 3 | 100 | 33.3x | 0.0 | 0.0 |
| pidigits | 0.0 | 24.0 | 2 | 84 | 42.0x | 0.0 | 0.0 |
| fasta | 0.0 | 24.0 | 19 | 682 | 35.9x | 2.5 | 2.5 |
| k-nucleotide | 0.0 | 24.0 | 2 | 76 | 38.0x | 0.6 | 0.6 |
| reverse-complement | 0.0 | 2.0 | 4 | 78 | 19.5x | 0.6 | 0.6 |
| regex-redux | 0.0 | 1.0 | 2 | 9 | 4.5x | 0.1 | 0.1 |
| micro-sieve-100k | 0.0 | 1.0 | 7 | 107 | 15.3x | 2.0 | 2.0 |
| micro-fib-30 | 0.0 | 1.0 | 65 | 5002 | 77.0x | 0.0 | 0.0 |
| micro-closures-1m | 0.0 | 1.0 | 24 | 1817 | 75.7x | 0.0 | 0.0 |
| micro-float-5m | 0.0 | 0.0 | 66 | 3854 | 58.4x | 0.0 | 0.0 |

Total: native **568 ms**, GoogiVM **19,966 ms** — **35.2x**.
The Benchmarks Game cases share one `benchreal.lua` compile (24 ms).

### LuaJIT, JIT off (game profile)

| Workload | Native exec | VM exec | Ratio |
|---|---:|---:|---:|
| nbody | 38 | 977 | 25.7x |
| spectral-norm | 78 | 1103 | 14.1x |
| mandelbrot | 13 | 393 | 30.2x |
| binary-trees | 7 | 211 | 30.1x |
| fannkuch-redux | 1 | 33 | 33.0x |
| pidigits | 1 | 26 | 26.0x |
| fasta | 9 | 225 | 25.0x |
| k-nucleotide | 1 | 24 | 24.0x |
| reverse-complement | 2 | 25 | 12.5x |
| regex-redux | 2 | 6 | 3.0x |
| micro-sieve-100k | 3 | 37 | 12.3x |
| micro-fib-30 | 31 | 1291 | 41.7x |
| micro-closures-1m | 9 | 556 | 61.8x |
| micro-float-5m | 31 | 946 | 30.5x |

Total: native **226 ms**, GoogiVM **5,853 ms** — **25.9x**.
The VM compile time is 13 ms for `benchreal.lua` and ≤1 ms per microbenchmark.

### MIPS (guest dispatches per second)

From `benchmarks/pipeline/profile.lua` under LuaJIT `-joff` (dispatch count from
an instrumented VM, divided by the uninstrumented time):

| Microbenchmark | Dispatches | Clean ms | Mdispatches/s |
|---|---:|---:|---:|
| sieve 100k | 614,022 | 41 | 15.0 |
| `fib(30)` | 10,770,157 | 1479 | 7.3 |
| 1M closure upvalues | 8,000,021 | 586 | 13.7 |
| 5M float iterations | 15,000,011 | 956 | 15.7 |

`fib(30)` moves fewer but heavier dispatches after `CALL_UV_S1`: 18.8M simple
dispatches became 10.8M that each perform the argument's arithmetic and the
frame push, and the wall time fell from 1.5 s to 1.3 s. `PUSH_CALL_FN` removed
one dispatch per closure call (9M to 8M) and `ASSIGN_MUL_ADD_K` cut the float
loop from 25M to 15M dispatches and 1.25 s to 0.93 s. The remaining workloads
run at 8-17 million dispatches per second under LuaJIT with the JIT off.

FiOne is not part of this pipeline: it consumes `luac5.1` bytecode and needs
the `bit` library, so it cannot run on PUC 5.1, and its "compile" column would
measure spawning `luac51` rather than compiling. The side-by-side
native/GoogiVM/FiOne comparison is in [`BENCHMARKS.md`](BENCHMARKS.md).

---

## 3. Bottlenecks: what was fixed, what remains

Dispatches per loop iteration are the currency here. Everything below was
measured with `benchmarks/pipeline/profile.lua` on LuaJIT `-joff`.

### Fixed

| Pattern | Before | After | Change |
|---|---:|---:|---|
| `s = s + t[i]` (numeric `for`) | 6 | 2 | `FORLOOP_ADD_INDEX` now fires after `compact_nops` (2-slot `MOVLOCAL`) |
| `t[i] = i` (numeric `for`) | 6 | 2 | `FORLOOP_SETINDEX*` body fold |
| `s = s + t[i].x` | 8 | 5 | `INDEX_FIELD` / `ASSIGN_INDEX_FIELD` |
| `s = s + math.floor(i / 3)` | 8 | 5 | `CALL_GF_S1` folds the argument's arithmetic into the call |
| `#string.sub(s, 2, 4)` | 9 | 5 | `CALL_GF_3` |
| `k = next(t, k); if k == nil then break end` | 13 | 6 | `CALL_G_RR2`, `JMPNNIL_LOCAL`, one `CLEARREG` per loop instead of per iteration |
| `while true do ... end` | 2 extra per iteration | 0 | constant-true condition is no longer tested |
| `while i < j do t[i], t[j] = t[j], t[i]; i = i + 1; j = j - 1 end` | 8 | 1 | `SWAP_INDEX_STEP` |
| `fib(n - 1) + fib(n - 2)` | 6 per call | 3 per call | `CALL_UV_S1` folds `GETUPVAL` + `MARK` + the argument's arithmetic + `CALLD`; fib(30) drops from 18,847,766 dispatches to 10,770,158 |
| `for i = 1, n do s = s + select(i, ...) end` | O(n) argument expansion per call | one `va[i]` read | `CALL_SELECT_V` answers `select` from the vararg table; the varargs workload drops from 891 ms to 569 ms |
| `x = x * 1.0000001 + 0.5` | 5 | 3 | `ASSIGN_MUL_ADD_K` folds `MUL_RK` + `PUSH_OP_KS` + `SETLOCAL`; the 5M float loop drops from 1238 ms to 941 ms |
| `f(...)` for a known local/upvalue/global callee | +1 for `MARK` | +0 | `PUSH_CALL_FN` pushes the callee and records the call slot in one dispatch |
| `return f(i + 1, n, acc + i)` | 6 + the `CALLD` tail branch | 1 | `TAIL_CALL_UV3` evaluates the three arguments and switches the frame in place; the 1M-iteration tail loop drops from 450 ms to 335 ms |

`SWAP_INDEX` and `SWAP_INDEX_STEP` also had their two table reads in the wrong
order (`t[i]` before `t[j]`), which was observable through `__index`; both now
read in source order.

### Remaining

1. **Tail calls (`return f(i + 1, n, acc + i)`).** `TAIL_CALL_UV3` now performs
   the whole three-argument tail call, including the in-place frame switch, in
   one dispatch, which cut the 1M-iteration loop from 450 ms to 335 ms. Shapes
   it does not cover — other argument counts, a vararg or native callee — still
   pay the `CALLD` tail branch.
2. **Branchy loop bodies.** A numeric `for` whose body is `if <cmp> then ... end`
   cannot fold the comparison into the back-edge, so `branch_and_or` still costs
   five dispatches per iteration (three comparisons, the step, the store)
   against FiOne's four. A `FORLOOP` + compare fusion is the remaining lever.
3. **Varargs.** `select(k, ...)` is read straight from the vararg table now, but
   expanding `...` into a multi-return (`f(...)`, `{...}`) still copies every
   argument.
4. **Table access.** `binary-trees` and table-heavy code still pay for
   `FIELD`/`INDEX`/`SELF`; monomorphic inline caches (one `(table, key)` check
   per site) would help OOP-heavy workloads, and `table.sort` comparators still
   pay the host-to-guest entry cost.


---

## Reproduction

```powershell
# correctness
powershell -ExecutionPolicy Bypass -File benchmarks/official/run_all.ps1 -Suite <suite-dir>

# performance
lua51  benchmarks/pipeline/runner.lua puc51
luajit -joff benchmarks/pipeline/runner.lua luajit-jit-off
luajit -joff benchmarks/pipeline/profile.lua

# full regression suite
luajit run_all_tests.lua
lua    run_all_tests.lua
```
