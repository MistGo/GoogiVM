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
| `bench50_scrapcomputers.lua` | 50-case harness that runs **inside** a ScrapComputers computer (guest script) |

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

## In-game 50-case run (ScrapComputers guest script)

[`bench50_scrapcomputers.lua`](bench50_scrapcomputers.lua) is a self-contained
script for a ScrapComputers computer. Paste it into a computer (or a harddrive
script) and run it; it uses only the sandbox API and emits every line through
`debug()`, which ScrapComputers writes to the game log with the `[SC]:` prefix
that `parse.lua` already understands:

```text
[SC]: == GoogiVM JIT off ==
[SC]: 01 loop_sum_100k 0.412000 s
...
```

Run the same file under each installed VM and paste the logs into
`raw/50-case.txt`. Set `ENGINE` and `JIT` at the top before each run so the
section header identifies the engine and mode.

Notes:

- The first executable line is `local print = debug`, so all output goes to the
  `[SC]:` channel instead of the chat.
- The case sources are compiled with the sandbox `loadstring(code, env)` and
  executed with that VM; the environment passed to them is built from the
  visible globals.
- `os.clock` is used for timing; `MIN_SAMPLE` and `SAMPLES` control how long a
  case runs before its best sample is reported.

## Caveats

- In-game timings use the game clock (1 ms resolution), two samples per case,
  and a single run per mode. Treat differences below ~10% as noise.
- `oop` (real-world) is shown but excluded from totals: SComputers returns 0 in
  0.000/0.001 s. `metatable_add_100k` (50-case) is excluded for the same reason:
  SComputers raises `attempt to perform arithmetic on local 'lhs'`.
- ScrapComputers' `wordfreq` returns `20050000` instead of `19050000`; the
  timing is kept but marked `!`.
- The ScrapComputers VM miscompiles a single large constructor of nested tables:
  a 50-entry `{ {"name","src"}, ... }` makes `cases[i]` read a number. The
  guest harness therefore builds its case list incrementally (`add_case`).
- `recursion_fact_10` is below the 1 ms timer (0.0000 for every engine), so it
  is excluded from win counts.
- GoogiVM results were collected with `main` at `e10ab96`. They therefore
  predate the loop/native-call superinstructions added afterwards, so the
  GoogiVM columns in `RESULTS.md` are conservative: re-running the in-game
  harness on a newer build should only improve them.
