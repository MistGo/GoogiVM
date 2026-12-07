# Test Suite (`tests/`)

This directory contains the automated verification suite for **GoogiVM** (`custom_loadstring_full.lua`).

## Running the Tests

From the repository root:

```bash
luajit run_all_tests.lua
lua run_all_tests.lua
```

- **LuaJIT 2.1.1720049189 (primary target):** `19,473 checks, 0 failed`
- **Lua 5.4.6 (compatibility target):** `19,449 checks, 0 failed` (24 checks that depend on Lua 5.1 `getfenv`/`setfenv` or LuaJIT `__len` table semantics are skipped automatically when those features are absent).

Last refreshed: 2026-12-07 on LuaJIT 2.1.1720049189 and Lua 5.4.6, with the JIT
enabled and disabled (`luajit -jon run_all_tests.lua` also reports
`19,473 / 0 failed`).

Of the 19,473 LuaJIT checks, **18,000 (92.4%) are differential fuzz
generations** from `test_fuzz.lua` (15,000 expressions + 3,000 programs); the
remaining ~1,473 are hand-written assertions across the other 17 modules. The
headline number therefore measures fuzz volume, not 19k independent claims
about behaviour.

For a deeper local pass (not part of the tracked gate), `test_fuzz.lua` and
`test_stress.lua` were also run as scaled copies: 150,000 expressions +
30,000 programs (180,000 differential programs, 0 failed, ~93 s, in both JIT
modes) and stress sizes multiplied by roughly 10-40x (9,000-deep recursion,
190 locals, 10,000-element constructors, 20,000 statements, a 2,000,000-step
VM loop, 500 KB strings, 190-deep nesting, 20,000 loop closures, 5,000 keyed
fields), also 0 failed. The held-out real-library corpus (rxi/json, dkjson,
md5, inspect, sunfish) matches native Lua bit for bit.

---

## Test Modules (18 Suites)

| Module | Checks (LuaJIT) | Coverage |
|---|---:|---|
| `test_lexer.lua` | 90 | Decimal/hex/scientific numbers, malformed numbers (`1..2`, `0x1..2`), short/long strings, escapes, comments, operators, line tracking |
| `test_syntax.lua` | 155 | Valid and invalid Lua 5.1/LuaJIT-dialect grammar (`goto`/labels accepted), rejection of unsupported 5.2+ forms (`//`, `<const>`, unknown labels) |
| `test_expressions.lua` | 83 | Arithmetic, relational, logical short-circuit (`and`/`or`), concatenation, unary ops, precedence |
| `test_statements.lua` | 212 | Locals, globals, multiple assignment, `if`/`elseif`/`else`, `while`, `repeat`/`until`, numeric & generic `for`, whole-loop `ipairs`/`pairs`/numeric bodies (assignments, indexed stores, appends, upvalue tables, counters, `table.insert`, vararg `select` sums), zero-argument calls (with and without results), `break`, `do`, `return` |
| `test_functions.lua` | 33 | Parameters, recursion, closures, mutable shared upvalues, method definitions & calls (`:`) |
| `test_tables.lua` | 41 | List, hash, and mixed table constructors, nested tables, multi-return tail expansion (`{1, f()}`) |
| `test_varargs_multiret.lua` | 94 | `...`, `select`, multi-return adjustment, `(f())` truncation, varargs in calls/returns/tables, direct vararg frames for five-argument local/upvalue/global calls, the open-argument `CALL_OPEN` ABI (pure and up to four local/constant prefixes, tail/non-tail, fixed/vararg callees, native/special/`arg` fallbacks) and the hidden `arg` table |
| `test_metatables.lua` | 23 | `__index`, `__newindex`, `__add`..`__pow`, `__unm`, `__concat`, `__eq`, `__lt`, `__le`, `__call`, `__len`, `__tostring` |
| `test_environment.lua` | 28 | Sandbox isolation, empty default `env`, `env` metatables, `getfenv`/`setfenv` across stack levels and closures |
| `test_errors.lua` | 66 | API argument validation, syntax errors with line numbers, runtime error propagation through `pcall`/`xpcall`, sandbox-formatted errors caught by guest `pcall` (no host paths), errors in host-called closures and their metamethods |
| `test_host_interop.lua` | 17 | Interop with host `pcall`, `table.sort`, `string.gsub`, `coroutine.create`/`resume`/`wrap`, and C callbacks |
| `test_regressions.lua` | 24 | Edge cases: `false` iterator keys, per-iteration captured loop cells, upvalue backpatching, evaluation order, 100 upvalues, five-argument calls through local/upvalue/global callees, deferred writes in short and expanded straight-line calls |
| `test_superinstructions.lua` | 442 | Peephole fusions and leaf inlining: arithmetic/compound assignments (including constant-left multiply-add), table reads/writes, captured-value index/add shapes, parallel-array FMA (`INDEX_FMA`), sieve/nbody/mandelbrot kernels, indexed and nested-table comparisons, whole-loop index scans (negative step, non-number fallback, metatable target), whole-loop float chains and concat-append serialisers, call+index chains, inline constant division, `while`/`for` branches, `ipairs` cells, metamethod preservation, and the guarded host tiers: constant-expression callees, self-recursion `fib`, the accumulator tail loop, binary-tree `make`/`count`, the quicksort partition body, the value-object method chain, loop-invariant vararg sums, the nbody pair kernel, `out[i] = g(i)`, the matrix inner loop and the prepared host entry |
| `test_tier2.lua` | 99 | Tier-2 host templates: inspect `puts`/`rawpairs`/`isSequenceKey`/`isIdentifier`/`sortKeys`/`tabify`/`getKeys`/`countCycles`, dkjson `isarray`/`fsub`/`replace`/`quotestring`/`num2str`, rxi/json `parse_number`/`parse_literal`/`encode_number`/`encode_string`; each snippet asserts behavior and that the guarded template actually fired. The larger decoder/encoder loops are verified against the held-out libraries with local differential runs. |
| `test_fuzz.lua` | 18,000 | Differential fuzzing against native `loadstring`/`load`: 15,000 random expressions + 3,000 random multi-statement programs |
| `test_stress.lua` | 14 | 5,000-deep recursion, 150 locals, 1,000-element table constructors, 120 parameters, 100 return values, 100 KB strings (the sizes are multiplied for the local deep pass described above) |
| `test_limits.lua` | 24 | `maxSourceBytes`, `maxCodeSlots`, `maxInstructions`, `maxCallDepth`, `maxStack`, `maxArgs`, `maxReturns`, native `getfenv`/`setfenv` rejection, source-line tracebacks |
| `test_tailcalls.lua` | 28 | Frame-reusing tail calls (`return f(...)`), 600,000-step tail recursion under `maxCallDepth = 10` and the default `maxStack` (constant stack footprint), the three-parameter entry-compare host loop (`tail_loop_hits`), its EQ/GT exits, non-number fallback and instruction budget, argument-order preservation, vararg/method/native tail calls |
| **Total** | **19,473** | **All modules pass with 0 failures** |
