# GoogiVM validation report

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

The regular regression suite is green: **18,773 checks on LuaJIT, 18,749 on
Lua 5.4**, and the same 18,773 on PUC Lua 5.1.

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
| nbody | 0.0 | 21.0 | 110 | 2932 | 26.7x | 0.0 | 0.0 |
| spectral-norm | 0.0 | 21.0 | 203 | 3341 | 16.5x | 0.0 | 0.0 |
| mandelbrot | 0.0 | 21.0 | 41 | 1420 | 34.6x | 0.0 | 0.0 |
| binary-trees | 0.0 | 21.0 | 26 | 677 | 26.0x | 1.5 | 2.0 |
| fannkuch-redux | 0.0 | 21.0 | 3 | 115 | 38.3x | 0.0 | 0.0 |
| pidigits | 0.0 | 21.0 | 2 | 91 | 45.5x | 0.0 | 0.0 |
| fasta | 0.0 | 21.0 | 18 | 699 | 38.8x | 2.5 | 2.5 |
| k-nucleotide | 0.0 | 21.0 | 3 | 73 | 24.3x | 0.6 | 0.6 |
| reverse-complement | 0.0 | 2.0 | 3 | 78 | 26.0x | 0.6 | 0.6 |
| regex-redux | 0.0 | 0.0 | 2 | 9 | 4.5x | 0.1 | 0.1 |
| micro-sieve-100k | 0.0 | 0.0 | 4 | 100 | 25.0x | 2.0 | 2.0 |
| micro-fib-30 | 0.0 | 1.0 | 67 | 5050 | 75.4x | 0.0 | 0.0 |
| micro-closures-1m | 0.0 | 0.0 | 24 | 1845 | 76.9x | 0.0 | 0.0 |
| micro-float-5m | 0.0 | 1.0 | 65 | 3707 | 57.0x | 0.0 | 0.0 |

Total: native **571 ms**, GoogiVM **20,137 ms** — **35.3x**.
The Benchmarks Game cases share one `benchreal.lua` compile (21 ms).

### LuaJIT, JIT off (game profile)

| Workload | Native exec | VM exec | Ratio |
|---|---:|---:|---:|
| nbody | 35 | 966 | 27.6x |
| spectral-norm | 79 | 1126 | 14.3x |
| mandelbrot | 13 | 448 | 34.5x |
| binary-trees | 7 | 204 | 29.1x |
| fannkuch-redux | 2 | 37 | 18.5x |
| pidigits | 1 | 29 | 29.0x |
| fasta | 9 | 226 | 25.1x |
| k-nucleotide | 1 | 24 | 24.0x |
| reverse-complement | 2 | 27 | 13.5x |
| regex-redux | 2 | 6 | 3.0x |
| micro-sieve-100k | 2 | 35 | 17.5x |
| micro-fib-30 | 32 | 1657 | 51.8x |
| micro-closures-1m | 8 | 562 | 70.3x |
| micro-float-5m | 30 | 1211 | 40.4x |

Total: native **223 ms**, GoogiVM **6,558 ms** — **29.4x**.
The VM compile time is 10 ms for `benchreal.lua` and ≤1 ms per microbenchmark.

### MIPS (guest dispatches per second)

From `benchmarks/pipeline/profile.lua` under LuaJIT `-joff` (dispatch count from
an instrumented VM, divided by the uninstrumented time):

| Microbenchmark | Dispatches | Clean ms | Mdispatches/s |
|---|---:|---:|---:|
| sieve 100k | 614,022 | 35 | 17.5 |
| `fib(30)` | 18,847,766 | 1582 | 11.9 |
| 1M closure upvalues | 9,000,022 | 559 | 16.1 |
| 5M float iterations | 25,000,011 | 1195 | 20.9 |

So the VM currently runs at roughly **12–21 million guest dispatches per
second** under LuaJIT with the JIT off, or about **48–84 ns per dispatch**.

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

`SWAP_INDEX` and `SWAP_INDEX_STEP` also had their two table reads in the wrong
order (`t[i]` before `t[j]`), which was observable through `__index`; both now
read in source order.

### Remaining

1. **Call/return path (`fib`, closures).** `RET`, `CALLD`, `MARK` and
   `GETUPVAL` still each take ~14% of `fib`. `CALL_U_RR1` does not fire for the
   recursive `fib` shape because the callee arrives through `GETUPVAL`; a
   `GETUPVAL`-aware call fusion and skipping `MARK` for fixed-result calls are
   the next step. Expected 1.3-1.5x on call-heavy code.
2. **Condition chains (`(a and b) or c`).** `if i > 10 and i < 50 or i > 90`
   still costs three conditional dispatches per iteration because the `and`
   result is materialised as a boolean and re-tested by a plain `TESTT`.
   A `TESTT`-consuming fold would remove one dispatch.
3. **Numeric back-edge with a branch body.** A loop whose first body statement
   is an `if` cannot fold into `FORLOOP`, so the step still costs one dispatch.
   A `FORLOOP` + compare fusion would cover it.
4. **Varargs.** `...` expansion copies every argument per use; the `select`
   fast path is in place (`varargs` is ~49x native on JIT-off).
5. **Table access.** `binary-trees` and table-heavy code still pay for
   `FIELD`/`INDEX`/`SELF`; monomorphic inline caches (one `(table, key)` check
   per site) would help OOP-heavy workloads.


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
