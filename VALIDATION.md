# GoogiVM validation report

Two independent stages: the official PUC-Rio Lua 5.1 test suite (correctness)
and a performance pipeline (compile/load, execution, memory, MIPS).

Environment: LuaJIT 2.1.1720049189, PUC Lua 5.1.5, Lua 5.4.6, Windows x64.
Harness code: `benchmarks/official/`, `benchmarks/pipeline/`.

---

## 1. Official Lua 5.1 test suite

Run per module from the suite directory, each in its own process with a timeout:

```powershell
powershell -ExecutionPolicy Bypass -File benchmarks/official/run_all.ps1 `
    -Suite C:\path\to\lua5.1-tests -TimeoutSeconds 45
```

`main.lua` is skipped: it launches subprocesses through `os.execute` and needs a
standalone interpreter. `loadstring`/`load`/`loadfile`/`dofile`/`require` are
shimmed so dynamically loaded source runs through the VM; binary `string.dump`
chunks fall back to the host.

### Result

**8 passed, 12 failed, 0 timed out** (after the fixes below).

Passed: `code`, `nextvar`, `pm`, `api`, `events`, `math`, `sort`, `verybig`.

### Bugs found and fixed during this validation

| Test | Root cause | Fix |
|---|---|---|
| `main.lua` (compile) | a leading `#!` line was parsed as Lua | skip the shebang line, preserving line numbers (`custom_loadstring`) |
| `events.lua:294`, `locals.lua:79` | `getfenv(0)` returned the current frame's env; `setfenv(1, ...)` then made it differ from the thread env | store `frames.root_env` at entry and return it for level 0 |
| `nextvar.lua:392` (generic `for` with 5 variables) | a captured local (a heap cell) was used as a table register by the direct-slot index optimization; the loop iterator's table stayed empty | reverted the direct-slot fast path; always copy the base through `GETLOCAL`/`GETCELL` into a temp. This also fixed every `t[i] = v` where `t` is captured later |
| `calls.lua` (hang) | the harness `load(reader)` waited for `nil`; the official reader returns `""` at EOF | treat an empty chunk as EOF, as the C reader does |

The captured-local bug was the most serious: it silently produced an **empty
table** for code such as

```lua
local t = {}
for i = 1, 3 do t[i] = i * 10 end
local g = function() return t end   -- captures t, turning it into a cell
```

The fix restored correctness; the regular regression suite (18,745 checks on
LuaJIT, 18,721 on Lua 5.4) is green.

### Remaining failures, by category

| Test | Failure | Category | Suggested fix |
|---|---|---|---|
| `gc.lua:197` | one extra entry survives in a weak table | **GC rooting** | clear dead registers at scope/loop exit, or track a per-frame register top (see below) |
| `closure.lua:26` | waits for a weak value that is never collected | **GC rooting** | same |
| `db.lua:30`, `literals.lua:117`, `constructs.lua:189`, `calls.lua:241` | `debug.getinfo` sees the host wrapper, not the guest prototype | host integration | guest-aware `debug.getinfo` using `closure_info`/`proto.lines`; or document `debug` as unsupported |
| `strings.lua:105` | `string.format("%q", "\0")` is `"\0"` vs PUC's `"\000"` | host library | host-dependent; not a VM bug |
| `attrib.lua:68` | `require"C"` / C modules | harness/`package` | use `package.path` + `package.loadlib`; C libraries are not present in the tarball |
| `locals.lua:81` | `setfenv(0, ...)` is rejected | sandbox policy | deliberate: changing the thread env would expose host globals. Document it, or allow it only when the embedder opts in |
| `vararg.lua:6` | legacy `arg` table is missing in vararg functions | Lua 5.1 compat feature | create a per-call `arg` table (`{n=..., ...}`) in the function prologue for vararg functions |
| `errors.lua:20` | syntax errors say `sourceName:line: ...`, PUC says `[string "..."]:line: ...` | message format | format `loadstring` chunks as `[string "..."]` when the source name is the default |
| `files.lua:59` | `os.rename` of an open file fails | Windows host | OS-specific; the suite README warns about this |

### The GC/weak-table issue in detail

GoogiVM keeps registers and temporaries in one Lua table `S`. The host GC treats
**every entry** of that table as a root, including registers that are dead at
the bytecode level. PUC Lua traverses only up to the current stack top, so a
dead `local t` does not keep the last table alive.

In `gc.lua` this leaves one extra weak-table entry, and in `closure.lua` the
weak value is never collected, so the loop runs until the instruction limit.

Fix options, in order of effort:

1. **Emit a `CLEAR` for registers that a scope frees.** In `leave_scope`, and
   before a loop back-edge, emit one opcode that nils `S[base+r .. base+maxreg-1]`.
   Cheap to implement, costs one dispatch per block/iteration.
2. **Track a per-frame register top** (`regtop`) updated by the compiler at
   scope boundaries, and have the host GC see only `S[1..abs_top]`. This needs
   a runtime stack top distinct from `maxreg`; closer to PUC semantics.
3. Accept it and document that weak-table collection is not guaranteed for
   objects held only by dead registers.

Option 1 is the smallest change and would make both tests pass.

### Opcode-level notes

- Generic `for` with more than two variables uses the base path:
  `CALLD` → `PEEK` → `SETLOCAL` × N → `JMPNIL`. It is correct now; the TFOR
  fusions only cover 1–2 variables.
- The captured-local bug lived in the compiler's index-target fast path, not in
  an opcode handler: it used the local's slot directly instead of the temp that
  `GETLOCAL`/`GETCELL` produced.
- Legacy `arg` would live in the vararg function prologue; the VM already
  packs varargs into `va`, so `arg` can be the same table.

---

## 2. Performance pipeline

```powershell
lua51 benchmarks/pipeline/runner.lua puc51              # native PUC 5.1 vs VM
luajit -joff benchmarks/pipeline/runner.lua luajit-jit-off
```

`SCALE=1`, two samples after one warm-up. Compile/load time is measured
separately; memory is the `collectgarbage("count")` growth across the run
(allocation pressure, including garbage).

### Native PUC Lua 5.1 vs GoogiVM

| Workload | Native compile | VM compile | Native exec | VM exec | Ratio | Native KB | VM KB |
|---|---:|---:|---:|---:|---:|---:|---:|
| nbody | 0.0 | 20.0 | 105 | 2769 | 26.4x | 0.0 | 0.0 |
| spectral-norm | 0.0 | 20.0 | 199 | 3239 | 16.3x | 0.0 | 0.0 |
| mandelbrot | 0.0 | 20.0 | 41 | 1400 | 34.2x | 0.0 | 0.0 |
| binary-trees | 0.0 | 20.0 | 31 | 589 | 19.0x | 0.6 | 0.8 |
| fannkuch-redux | 0.0 | 20.0 | 3 | 100 | 33.3x | 0.0 | 0.0 |
| pidigits | 0.0 | 20.0 | 1 | 94 | 94.0x | 0.0 | 0.0 |
| fasta | 0.0 | 20.0 | 18 | 682 | 37.9x | 2.5 | 2.5 |
| k-nucleotide | 0.0 | 20.0 | 3 | 71 | 23.7x | 0.6 | 0.6 |
| reverse-complement | 0.0 | 1.0 | 2 | 73 | 36.5x | 0.6 | 0.6 |
| regex-redux | 0.0 | 1.0 | 2 | 9 | 4.5x | 0.1 | 0.1 |
| micro-sieve-100k | 0.0 | 0.0 | 4 | 101 | 25.3x | 2.0 | 2.0 |
| micro-fib-30 | 0.0 | 1.0 | 64 | 4304 | 67.3x | 0.0 | 0.0 |
| micro-closures-1m | 0.0 | 0.0 | 24 | 1572 | 65.5x | 0.0 | 0.0 |
| micro-float-5m | 0.0 | 0.0 | 63 | 3629 | 57.6x | 0.0 | 0.0 |

Total: native **560 ms**, GoogiVM **18,632 ms** — **33.3x**.
The Benchmarks Game cases share one `benchreal.lua` compile (20 ms).

### LuaJIT, JIT off (game profile)

| Workload | Native exec | VM exec | Ratio |
|---|---:|---:|---:|
| nbody | 34 | 909 | 26.7x |
| spectral-norm | 77 | 1080 | 14.0x |
| mandelbrot | 13 | 429 | 33.0x |
| binary-trees | 7 | 177 | 25.3x |
| fannkuch-redux | 1 | 31 | 31.0x |
| pidigits | 1 | 27 | 27.0x |
| fasta | 8 | 209 | 26.1x |
| k-nucleotide | 1 | 22 | 22.0x |
| reverse-complement | 2 | 24 | 12.0x |
| regex-redux | 1 | 4 | 4.0x |
| micro-sieve-100k | 2 | 34 | 17.0x |
| micro-fib-30 | 32 | 1293 | 40.4x |
| micro-closures-1m | 8 | 497 | 62.1x |
| micro-float-5m | 30 | 1185 | 39.5x |

Total: native **217 ms**, GoogiVM **5921 ms** — **27.3x**.
The VM compile time is 9 ms for `benchreal.lua` and ≤1 ms per microbenchmark.

### MIPS (guest dispatches per second)

From `benchmarks/pipeline/profile.lua` under LuaJIT `-joff` (dispatch count from
an instrumented VM, divided by the uninstrumented time):

| Microbenchmark | Dispatches | Clean ms | Mdispatches/s |
|---|---:|---:|---:|
| sieve 100k | 604,296 | 36 | 16.8 |
| `fib(30)` | 18,847,766 | 1365 | 13.8 |
| 1M closure upvalues | 9,000,021 | 539 | 16.7 |
| 5M float iterations | 25,000,010 | 1203 | 20.8 |

So the VM currently runs at roughly **14–21 million guest dispatches per
second** under LuaJIT with the JIT off, or about **50–70 ns per dispatch**.

---

## 3. Top three bottlenecks and proposed superinstructions

### 1. Call/return path (`fib(30)`, closures)

Profile: `RET`, `CALLD`, `MARK`, `GETUPVAL` and the compare branch each take
~14% of `fib`; closures show `GETUPVAL` at 22% and `RET`/`CALLD`/`MARK` at 11%
each. The per-call frame setup dominates, not arithmetic.

- `CALL_U_RR1`/`CALL_R_RR1` exist but do not fire for the recursive `fib`
  pattern (the callee is an upvalue reached through a `GETUPVAL`). Add a
  `GETUPVAL`-aware call fusion (`CALL_UV_R1`) that skips `GETUPVAL` + `MARK`.
- Skip `MARK` when the call site already has a fixed result count (a normal
  expression position), keeping it only for multi-return contexts.
- Expected: 1.3–1.5x on call-heavy code.

### 2. Loop compare / back-edge (`sieve`, float math)

Profile: sieve is 48.5% `FORLOOP_SETTRUE`; float is five dispatches per
iteration (`MUL_RK`, `PUSH_OP_KS`, `SETLOCAL`, `JMPF_CMP_RK`, `FORLOOP_MOV`).

- Fold `JMPF_CMP_RK` into the numeric-for back-edge: one `FORLOOP_CMP_RK`
  that performs the step, the comparison and the branch.
- Add `MUL_ADD_SETLOCAL_K` for `dest = a * k + c` (the float inner update),
  replacing `MUL_RK` + `PUSH_OP_KS` + `SETLOCAL`.
- Expected: 10–20% on sieve and float loops.

### 3. Varargs and table access

The unified suite still shows `varargs` at ~44x native; the `select(...)`
fast path is in place, but `...` expansion copies every argument per use.
`binary-trees` and table-heavy code pay for `GETTABLE`/`SETTABLE`/`SELF`.

- Add a `VARARG` fast path for the common `select(k, ...)` shape that reads
  directly from `va` without pushing all arguments.
- Monomorphic inline caches for `GETGLOBAL`/`SELF`/`GETFIELD`: one
  `(table, key) -> value` check per site.
- Expected: 1.3–2x on OOP/table-heavy workloads.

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
