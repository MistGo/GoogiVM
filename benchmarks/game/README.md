# Game benchmark: GoogiVM vs FiOne

A real third-party game, run headlessly through both interpreters. Unlike
`benchmarks/corpus` (written here) this measures code the project did not
choose, which is the point: it is a check against benchmark-shaped wins.

## Sources

Neither file is vendored (FiOne is GPL-3.0, sunfish is BSD):

- FiOne — <https://github.com/SovereignSatellite/FiOne> (formerly
  `Rerumu/FiOne`). The SComputers mod ships an adapted copy of the same file.
- sunfish.lua — <https://github.com/soumith/sunfish.lua>, a pure-Lua 5.1 port
  of Sunfish (a small chess engine), BSD licensed.

The FiOne repository has no sample game, only the interpreter, an example and
the code generator.

## Setup

```
mkdir game
curl -L -o game/fione_source.lua https://raw.githubusercontent.com/SovereignSatellite/FiOne/trunk/source.lua
curl -L -o game/sunfish.lua https://raw.githubusercontent.com/soumith/sunfish.lua/master/sunfish.lua
```

Replace the interactive `main()` at the end of `sunfish.lua` with a
deterministic driver, then save it as `game/game.lua`:

```lua
local PLIES = 4
local BUDGET = 1500

local pos = Position.new(initial, 0, {true, true}, {true, true}, 0, 0)
local digest = 0
for ply = 1, PLIES do
   local move, score = search(pos, BUDGET)
   assert(move and score)
   digest = (digest * 31 + score + move[1] * 7 + move[2] * 13) % 1000000007
   pos = pos:move(move)
end
return digest, pos.score
```

Compile the bytecode FiOne needs with PUC Lua 5.1 and run:

```
luac5.1 -s -o game/game.luac game/game.lua
luajit -joff benchmarks/game/runner.lua game 3
```

`-s` (strip) matters. FiOne's binary-chunk parser fails on the debug tables of
this chunk ("attempt to index upvalue 'proto' (a boolean value)"); stripped
bytecode executes identically. The official FiOne targets Luau/Roblox and
calls `table.pack`/`table.move`/`table.create`, so the runner installs those
shims before loading it. The SComputers copy exports a global `FiOne_lua`
instead of returning the module; the runner accepts either.

Both engines run the same source; GoogiVM compiles it itself, FiOne receives
`luac5.1` bytecode. Compilation is outside the timed loop.

## Result

Host: LuaJIT 2.1, sunfish at four plies and 1 500 nodes per search, best of
3. Every run returns the same digest, `49002863`, with final score `0`.

| JIT | GoogiVM | FiOne (official) | FiOne (SComputers copy) | GoogiVM / FiOne |
|---|---:|---:|---:|---:|
| off | **12.90 s** | 17.77 s | 17.33 s | **1.35x-1.38x faster** |
| on | **5.30 s** | 13.05 s | — | **2.46x faster** |

Logs: `raw/sunfish-jitoff.txt`, `raw/sunfish-jiton.txt`,
`raw/sunfish-scrapcomputers-jitoff.txt`.

FiOne runs stripped `luac5.1` bytecode; GoogiVM compiles the same source
itself. Compilation is outside the timed loop for both, so the numbers are
execution time only. The SComputers copy (an author-tuned variant of the same
interpreter) lands within noise of the official one on this game.

Sunfish is string-heavy: the board is a 120-character string, moves are
generated with `sub`/`upper`/`lower` and ordered with a comparator closure, so
the run exercises closures, string calls, `table.sort` and recursion rather
than the numeric kernels of the corpus. GoogiVM wins despite FiOne's cheaper
per-instruction dispatch because the fused call/closure/short-circuit paths
matter more here.
