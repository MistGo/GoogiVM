# Changelog

All notable changes to GoogiVM are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[semantic versioning](https://semver.org/spec/v2.0.0.html). Releases before
`1.0.0` may still change the public API; check `vm_api.version` to assert the
build you loaded.

## [Unreleased]

## [0.1.0] - 2026-12-07

First tagged release. `custom_loadstring_full.lua` remains a single
dependency-free file; only that file is needed at runtime.

### Added

- Pure-Lua Lua 5.1 compiler and bytecode interpreter with `custom_loadstring(source, env, options) -> chunk | nil, err`, a per-chunk environment and resource
  limits (`maxSourceBytes`, `maxCodeSlots`, `maxInstructions`, `maxCallDepth`,
  `maxStack`, `maxArgs`, `maxReturns`), `sourceName`, an opt-out `noFuse`
  diagnostic mode and a bounded prototype cache.
- LuaJIT-dialect surface accepted by the target build: `goto`/labels, `\z`
  string escape, hex float and hex integer literals; `//`, bitwise operators,
  `<const>`/`<close>`, `_ENV`, `table.pack`/`unpack`, `math.type` and `utf8`
  stay rejected exactly as LuaJIT rejects them.
- Sandbox contract: no `load`, `loadstring`, FFI, `debug`, `io` or `os`;
  `nil` environment means a fresh empty table, never `_G`; sandbox-formatted
  errors with guest source lines and interpreted tracebacks.
- Compatibility: explicit call frames with a frame pool (no host C-stack
  recursion), frame-reusing tail calls, closures over loop variables, varargs
  (`select`, `arg`, open-argument calls), metamethods, `getfenv`/`setfenv`,
  `pcall`/`xpcall` inside the guest, and `coroutine` interop.
- Peephole superinstructions (195 fused opcodes in slots 52-248), inline leaf
  calls, and a generated balanced dispatch tree.
- Guarded host fast paths for whole loops and hot call shapes, each falling
  back to the baseline on any mismatch: numeric-for bodies (`ipairs`/`pairs`/
  numeric accumulators, indexed stores, appends, counter appends,
  `table.insert`, vararg sums, float chains, sieve/nbody/mandelbrot kernels),
  `while`/`repeat` assignment chains, constant-expression callees, self
  recursion (`fib`), the accumulator tail loop, binary-tree `make`/`count`, the
  quicksort partition body, value-object method chains, the nbody pair kernel,
  the matrix inner loop, `out[i] = g(i)`, loop-invariant vararg sums, and a
  prepared host entry for `table.sort` comparators and metamethod bodies.
- `vm_api` diagnostics: `version`, `prototype`, `dump`/`undump`,
  `traceback`, and the per-path `*_hits()` counters.

### Changed

- Performance pass on the development corpus (saved local baseline): total
  `2448 -> 496 ms` and geomean speedup `1.36x -> 3.59x` with the JIT
  interpreter disabled; `833 -> 216 ms` with it enabled. Individual rows such
  as `varargs` (82 -> 1.3 ms), `sort_comparator` (68 -> 28 ms), `matmul`
  (32 -> 15 ms), `nbody_lite` (74 -> 52 ms), `quicksort` (243 -> 30 ms),
  `binary_trees` (747 -> 45 ms) and `calls_method` (160 -> 7 ms) no longer sit
  at 15-25x native.
- Numeric fast loops keep their body values in host locals and write guest
  registers once, on exit or on the bail path.

### Notes

- Verification gates: `19,473` checks on LuaJIT 2.1.1720049189 (identical with
  the JIT enabled) and `19,449` on Lua 5.4.6, 0 failed; the dispatch tree check
  passes. Release-level runs use scaled copies of the fuzz and stress modules
  (180,000 differential fuzz programs, roughly 10-40x stress sizes) and the
  held-out real-library corpus (rxi/json, dkjson, md5, inspect, sunfish), which
  matches native Lua bit for bit.
- Every fast path is shape-matched and falls back, with regression tests for
  its bail paths (metatables, replaced globals, non-number values, limits).
- AI-generated, partially reviewed, and not security-audited.

[Unreleased]: https://github.com/MistGo/GoogiVM/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/MistGo/GoogiVM/releases/tag/v0.1.0
