# Corpus benchmark

The general-purpose target for VM work.

`benchmarks/unified` and `benchmarks/pipeline` measure tight numeric kernels
(matrix multiply, nbody, sieve, ...). Real programs spend almost no time
there: in the compiler's own source and the official Lua 5.1 test suite,
local access, strings, calls, tables and metatables dominate, and arithmetic
is under 2% of instructions.

This suite measures those general paths. It is deliberately small, readable
and deterministic:

| Workload | What it exercises |
|---|---|
| `text_words` | `string.gmatch`, table keys, `table.sort`, `table.concat` |
| `records_oop` | metatable objects, `:` method calls, field reads/writes |
| `linked_list` | table allocation and pointer chasing |
| `dispatch_vm` | closures stored in a table and called through it |
| `json_walk` | recursion, `pairs`, sorted keys, string building |
| `graph_bfs` | queues, nested loops, integer arithmetic |
| `sort_records` | `table.sort` with a multi-key comparator |
| `error_paths` | `pcall`, `error` with a non-string object, multiple returns |
| `string_build` | `string.format`, `string.upper`, concatenation |
| `sparse_matrix` | sparse tables, `pairs` over hash parts |

Every program returns one deterministic value. The runner compares native
Lua and GoogiVM results and reports a mismatch as a failure, so an
optimisation cannot trade correctness for speed silently.

## Running

```bash
luajit -joff benchmarks/corpus/runner.lua luajit-jit-off
luajit -jon  benchmarks/corpus/runner.lua luajit-jit-on
```

Environment variables:

| Variable | Meaning |
|---|---|
| `GVM_VM` | interpreter under test (default `custom_loadstring_full.lua`) |
| `SAMPLES` | timed samples per workload (default 5, median) |
| `WARMUP` | warm-up runs (default 2) |
| `QUICK=1` | tenth scales, 3 samples |
| `ONLY=a,b` | run only the listed ids |

The runner calibrates a repetition count per workload so one batch is
measurable on a ~1 ms host clock, then divides by it.

## Using it for A/B comparisons

`GVM_VM` makes it easy to compare two builds:

```bash
git show HEAD:custom_loadstring_full.lua > /tmp/vm_before.lua
GVM_VM=/tmp/vm_before.lua luajit -joff benchmarks/corpus/runner.lua before
```

Because the host clock is coarse, a single run is noisy. For a decision,
interleave the two builds on the same machine and alternate them (see the
probe scripts used during development); treat anything under ~2% as noise.

## Baselines

LuaJIT 2.1 on the development machine, `SAMPLES=5`, `WARMUP=2`:

| Mode | Geometric mean vs native |
|---|---:|
| `-joff` | ~14.2x |
| `-jon` | ~8.7x |

The totals move a few percent between runs; use the geometric mean and the
per-workload rows together.
