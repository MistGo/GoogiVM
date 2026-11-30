# In-game benchmarks (Scrap Mechanic)

Raw results and comparison tables from running the language benchmarks **inside
Scrap Mechanic**, on the same world and the same source programs, against two
competitor VMs:

| Key | Engine |
|---|---|
| `GVM` | GoogiVM (this repository) |
| `SCVM` | ScrapComputers VM (older competitor build) |
| `SCOMP` | SComputers VM (newer competitor build) |

Each engine was run with the host **JIT on** and **JIT off**, `SCALE=1`,
`samples=2`, minimum sample time `0.01 s`.

## Files

| Path | Role |
|---|---|
| `raw/real-world.txt` | Raw log: 16 workloads (nbody, spectral-norm, ... hanoi) |
| `raw/50-case.txt` | Raw log: 50 microbenchmarks (loops, calls, closures, tables, strings, ...) |
| `parse.lua` | Parses both raw logs and regenerates `RESULTS.md` |
| `RESULTS.md` | Three-engine tables for both suites, JIT on/off, totals, geomeans, wins |
| `bench50.lua` | Host-side 50-case harness (native LuaJIT vs GoogiVM vs FiOne) |

## What the suites are

- **Real-world suite** — the 16 `CASES` in
  [`../pipeline/benchreal.lua`](../pipeline/benchreal.lua): the Benchmarks Game
  set plus `sieve`, `queens`, `matmul`, `quicksort`, `wordfreq`, `oop`,
  `jsonencode`, `hanoi`.
- **50-case suite** — the 50 small programs defined in `bench50.lua` (loops,
  branches, calls, recursion, closures, tables, strings, math, varargs,
  multiple returns, methods, metatables, primes).

The in-game harness itself lives in the Scrap Mechanic world/mod because it
needs the game API (`sm.*`) and the competitor VMs; the raw logs are the source
of truth. `bench50.lua` is the host-side version of the same 50 case sources.

## Reproduce the tables

```bash
luajit benchmarks/ingame/parse.lua
# or
lua51  benchmarks/ingame/parse.lua
```

It rewrites [`RESULTS.md`](RESULTS.md). The parser accepts both log prefixes
(`[SC]:` and plain `[Lua]`) and both modes.

## Host-side 50-case run

```bash
luajit benchmarks/ingame/bench50.lua [fione_path] [luac_dir] [work_dir]
```

This compiles the same 50 programs natively (LuaJIT), with GoogiVM, and with
FiOne (when `fione_path` / `luac_dir` are given) and writes its own report. It
is not the in-game comparison: the in-game tables above use the actual
ScrapComputers/SComputers VMs.

## Caveats

- In-game timings use the game clock (1 ms resolution), two samples per case,
  and a single run per mode. Treat differences below ~10% as noise.
- `oop` (real-world) is shown but excluded from totals: SComputers returns 0 in
  0.000/0.001 s. `metatable_add_100k` (50-case) is excluded for the same reason:
  SComputers raises `attempt to perform arithmetic on local 'lhs'`.
- ScrapComputers' `wordfreq` returns `20050000` instead of `19050000`; the
  timing is kept but marked `!`.
- `recursion_fact_10` is below the 1 ms timer (0.0000 for every engine), so it
  is excluded from win counts.
- GoogiVM results were collected with `main` at `e10ab96`. They therefore
  predate the loop/native-call superinstructions added afterwards, so the
  GoogiVM columns in `RESULTS.md` are conservative: re-running the in-game
  harness on a newer build should only improve them.
