# Unified GoogiVM benchmark

A single, reproducible suite that measures GoogiVM against the host Lua VM on the
**same source**, across many different cost centres, with LuaJIT JIT **on** and
**off** reported as separate tables.

## What is compared

| Column | Meaning |
|---|---|
| `Native` | The same chunk executed directly by the host (`load` / `loadstring`). No GoogiVM layer. Under LuaJIT this is JIT-compiled Lua; under Lua 5.4 it is the PUC interpreter. |
| `GoogiVM` | The same chunk compiled with `custom_loadstring` and executed by the interpreter. |

`GoogiVM/Native` is the ratio of medians. `1.00x` means parity; `20x` means
GoogiVM is 20 times slower on that workload.

This is deliberately **not** a claim that GoogiVM can match a JIT. It measures
where the interpretive layer costs the most, which is what drives optimisation.

## Modes

Run each mode as a separate process and keep the results apart:

```bash
luajit -jon  benchmarks/unified/runner.lua luajit-jit-on
luajit -joff benchmarks/unified/runner.lua luajit-jit-off
lua          benchmarks/unified/runner.lua lua54
```

`-jon` / `-joff` are separate tables because they stress different things:
with the JIT on, LuaJIT can sink allocations and collapse pure loops, so the
ratios show the structural gap; with the JIT off, both sides are interpreted and
the numbers are the fair "game profile" comparison.

## Methodology

- Compilation is measured separately and never included in the execution timer.
- Each workload is warmed up, then a repetition count is calibrated until one
  batch is at least ~5 ms (the host clock can resolve only ~1 ms on Windows).
- Median of 5 samples is reported; `SAMPLES` and `WARMUP` override this.
- Every engine runs the same chunk and its result is checked against the native
  result before the timing is accepted.
- Execution time is reported in milliseconds, compile time in microseconds.

## Workloads

The suite covers the distinct cost centres rather than only numeric loops:

| Category | Example |
|---|---|
| integer / float arithmetic | modular sums, polynomial loops |
| memory load/store | array fill and sum |
| branchy control flow | Collatz |
| calls | two-argument calls, OOP method calls |
| recursion / tail calls | `fib`, 1M-iteration tail loop |
| closures / upvalues | per-iteration capture |
| tables | constructors, string-keyed hash tables |
| iteration | `ipairs`, `pairs` |
| strings | concatenation, `table.concat`, `find`/`gsub` |
| metatables | `__add` loop |
| varargs | `select`-heavy variadic calls |
| host callbacks | `table.sort` with a guest comparator |
| algorithms | sieve, matmul, quicksort, JSON encoding |
| allocation | binary trees |

## Files

```
workloads.lua     workload definitions (Lua 5.1 source + scale + check mode)
runner.lua        harness (compile, verify, time, emit .md + .csv)
report.lua        merge several runs into BENCHMARKS.md (repo root)
run_all.ps1       run all three modes sequentially on Windows
results/          generated .csv (raw data for report.lua)
```

## Adding a competitor

FiOne is supported behind two environment variables, because FiOne consumes
`luac5.1` bytecode and therefore needs a Lua 5.1 compiler:

```powershell
# FiOne is GPL-3.0 and is referenced externally, never vendored in this repo.
git clone --depth 1 https://github.com/SovereignSatellite/FiOne.git C:\tools\FiOne

# A Windows Lua 5.1 compiler (luac51.exe), e.g. from dyne/luabinaries:
# https://github.com/dyne/luabinaries/releases  ->  luac51.exe

$env:FIONE_PATH = "C:\tools\FiOne\source.lua"
$env:LUAC51     = "C:\tools\luabin\luac51.exe"
```

FiOne needs the `bit` library, so it runs under LuaJIT only; the PUC Lua 5.4
run simply omits the column. Without the variables the column is skipped and
the report says so.

Known FiOne limitation: `tail_recursion` fails inside FiOne with an internal
`string.format` error. It is reported under **Engine errors**, not counted as
a GoogiVM problem. FiOne's compile time includes spawning `luac51.exe`, so its
compile column is not comparable with in-process compilation.

The ScrapComputers and SComputers VMs run inside Scrap Mechanic and cannot be
executed from this harness; they need an in-game run.

## Interpreting GoogiVM vs FiOne

On the current breadth suite GoogiVM leads in almost every category:

- arithmetic loops, `sieve`, `nbody`, sorting (including `table.sort`
  callbacks), metatables, `ipairs`/`pairs`, recursion, allocation
  (`binary_trees`), `calls_2arg` (about 14-50x), varargs, hash-table access,
  memory-array loops, table constructors and string building.
- FiOne remains ahead only on `json_encode` (11 ms vs 12 ms JIT off; GoogiVM
  leads 4.0 ms vs 4.25 ms JIT on).

Aggregate totals favour GoogiVM (4616 ms vs 6679 ms JIT off, geomean 15.27x vs
19.85x), but the per-category table is the useful signal. Do not quote a single
aggregate as "faster than FiOne" without the category breakdown.


## Caveats

- There is no true C-native column: producing one needs a C compiler and a C
  implementation of every workload. `Native` here means "the host Lua VM",
  which is the reference the project itself uses.
- A JIT-on ratio can be dominated by allocation sinking (for example
  `metatable_add` and `table.sort` comparators). Treat those as "JIT removed
  the work", not as a fair per-operation cost.
- Absolute times move with machine load; compare ratios, not seconds, across
  sessions.
