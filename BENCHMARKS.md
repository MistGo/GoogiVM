# GoogiVM benchmarks

Generated 2026-11-30 20:45. Times in milliseconds (lower is better); the parenthesised value is the
ratio to the native host on the same row. Raw data: `benchmarks/unified/results/*.csv`.

## Native vs GoogiVM vs FiOne (LuaJIT 2.1)

| Workload | Category | Native on | GoogiVM on | FiOne on | Native off | GoogiVM off | FiOne off |
|---|---|---:|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 47.000 (2.94x) | 94.000 (5.88x) | 26.000 | 253.000 (9.73x) | 318.000 (12.23x) |
| arith_float | float math | 4.000 | 102.000 (25.50x) | 164.000 (41.00x) | 16.000 | 475.000 (29.69x) | 562.000 (35.13x) |
| nbody_lite | float arrays | 0.813 | 46.000 (56.62x) | 69.000 (84.92x) | 7.000 | 186.000 (26.57x) | 200.000 (28.57x) |
| memory_array | memory load/store | 4.000 | 42.000 (10.50x) | 71.000 (17.75x) | 12.000 | 180.000 (15.00x) | 211.000 (17.58x) |
| branchy_collatz | branchy control flow | 3.000 | 57.000 (19.00x) | 65.000 (21.67x) | 10.000 | 192.000 (19.20x) | 214.000 (21.40x) |
| calls_2arg | function calls | 0.500 | 16.000 (32.00x) | 803.000 (1606.00x) | 8.000 | 77.000 (9.63x) | 1089.000 (136.13x) |
| calls_method | OOP / methods | 0.250 | 51.000 (204.00x) | 200.000 (800.00x) | 8.000 | 189.000 (23.63x) | 270.000 (33.75x) |
| recursion_fib | recursion | 0.375 | 18.000 (48.00x) | 132.000 (352.00x) | 1.750 | 72.000 (41.14x) | 171.000 (97.71x) |
| tail_recursion | tail calls | 0.500 | 119.000 (238.00x) | n/a | 11.000 | 462.000 (42.00x) | n/a |
| closures_upvalue | closures / upvalues | 3.250 | 38.000 (11.69x) | 69.000 (21.23x) | 3.500 | 66.000 (18.86x) | 80.000 (22.86x) |
| table_construct | table constructors | 0.313 | 56.000 (179.20x) | 90.000 (288.00x) | 10.000 | 152.000 (15.20x) | 155.000 (15.50x) |
| table_hash | hash tables | 5.750 | 10.000 (1.74x) | 14.000 (2.43x) | 8.000 | 21.000 (2.63x) | 28.000 (3.50x) |
| ipairs_loop | ipairs | 1.750 | 28.000 (16.00x) | 61.000 (34.86x) | 5.500 | 111.000 (20.18x) | 122.000 (22.18x) |
| pairs_loop | pairs / next | 1.063 | 10.000 (9.41x) | 12.000 (11.29x) | 1.750 | 46.000 (26.29x) | 48.000 (27.43x) |
| string_concat | string building | 2.000 | 7.000 (3.50x) | 20.000 (10.00x) | 3.000 | 19.000 (6.33x) | 23.000 (7.67x) |
| string_ops | string library | 6.000 | 10.000 (1.67x) | 17.000 (2.83x) | 7.000 | 17.000 (2.43x) | 23.000 (3.29x) |
| metatable_add | metatables | 0.027 | 18.000 (658.29x) | 35.000 (1280.00x) | 2.750 | 46.000 (16.73x) | 49.000 (17.82x) |
| varargs | varargs | 3.750 | 197.000 (52.53x) | 642.000 (171.20x) | 19.000 | 555.000 (29.21x) | 857.000 (45.11x) |
| sort_comparator | table.sort | 11.000 | 156.000 (14.18x) | 245.000 (22.27x) | 12.000 | 188.000 (15.67x) | 253.000 (21.08x) |
| sieve | sieve | 1.375 | 17.000 (12.36x) | 26.000 (18.91x) | 4.250 | 73.000 (17.18x) | 79.000 (18.59x) |
| matmul | matrix multiply | 0.375 | 17.000 (45.33x) | 34.000 (90.67x) | 3.750 | 65.000 (17.33x) | 75.000 (20.00x) |
| quicksort | recursive sort | 8.000 | 77.000 (9.63x) | 167.000 (20.88x) | 15.000 | 302.000 (20.13x) | 335.000 (22.33x) |
| json_encode | string serialisation | 1.000 | 6.000 (6.00x) | 5.000 (5.00x) | 2.750 | 12.000 (4.36x) | 10.000 (3.64x) |
| binary_trees | allocation | 23.000 | 240.000 (10.43x) | 1153.000 (50.13x) | 30.000 | 822.000 (27.40x) | 1522.000 (50.73x) |

## Lua 5.4 (portability reference)

| Workload | Category | Native | GoogiVM | Googi/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 17.000 | 379.000 (22.29x) | 22.29x |
| arith_float | float math | 27.000 | 724.000 (26.81x) | 26.81x |
| nbody_lite | float arrays | 10.000 | 283.000 (28.30x) | 28.30x |
| memory_array | memory load/store | 18.000 | 243.000 (13.50x) | 13.50x |
| branchy_collatz | branchy control flow | 20.000 | 314.000 (15.70x) | 15.70x |
| calls_2arg | function calls | 19.000 | 100.000 (5.26x) | 5.26x |
| calls_method | OOP / methods | 19.000 | 322.000 (16.95x) | 16.95x |
| recursion_fib | recursion | 2.750 | 125.000 (45.45x) | 45.45x |
| tail_recursion | tail calls | 16.000 | 723.000 (45.19x) | 45.19x |
| closures_upvalue | closures / upvalues | 9.000 | 131.000 (14.56x) | 14.56x |
| table_construct | table constructors | 34.000 | 280.000 (8.24x) | 8.24x |
| table_hash | hash tables | 23.000 | 44.000 (1.91x) | 1.91x |
| ipairs_loop | ipairs | 17.000 | 165.000 (9.71x) | 9.71x |
| pairs_loop | pairs / next | 7.000 | 69.000 (9.86x) | 9.86x |
| string_concat | string building | 9.000 | 35.000 (3.89x) | 3.89x |
| string_ops | string library | 12.000 | 29.000 (2.42x) | 2.42x |
| metatable_add | metatables | 7.000 | 89.000 (12.71x) | 12.71x |
| varargs | varargs | 39.000 | 980.000 (25.13x) | 25.13x |
| sort_comparator | table.sort | 11.000 | 351.000 (31.91x) | 31.91x |
| sieve | sieve | 6.000 | 103.000 (17.17x) | 17.17x |
| matmul | matrix multiply | 4.000 | 97.000 (24.25x) | 24.25x |
| quicksort | recursive sort | 19.000 | 543.000 (28.58x) | 28.58x |
| json_encode | string serialisation | 6.000 | 28.000 (4.67x) | 4.67x |
| binary_trees | allocation | 84.000 | 1431.000 (17.04x) | 17.04x |

## Totals

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | native | 98.090 | - | - |
| luajit-jit-on | googi | 1385.000 | 20.58x | 658.29x (metatable_add) |
| luajit-jit-on | fione | 4188.000 | 42.33x | 1606.00x (calls_2arg) |
| luajit-jit-off | native | 228.000 | - | - |
| luajit-jit-off | googi | 4581.000 | 15.35x | 42.00x (tail_recursion) |
| luajit-jit-off | fione | 6694.000 | 20.17x | 136.13x (calls_2arg) |
| lua54 | native | 435.750 | - | - |
| lua54 | googi | 7588.000 | 13.48x | 45.45x (recursion_fib) |

## Method

- Same source, compiled natively (`load`/`loadstring`) or with
  `custom_loadstring`; compilation is measured separately and excluded
  from the execution timer.
- Warm-up, then the median of the timed samples; the harness calibrates a
  repetition count until one batch is at least ~5 ms.
- Every engine must return the same result before a timing is accepted.
- FiOne consumes `luac5.1` bytecode and needs `FIONE_PATH` + `LUAC51`; it
  runs under LuaJIT only (`bit` library). `tail_recursion` is not supported
  by FiOne and is reported as `n/a`.

Reproduce:

```powershell
luajit -jon  benchmarks/unified/runner.lua luajit-jit-on
luajit -joff benchmarks/unified/runner.lua luajit-jit-off
lua          benchmarks/unified/runner.lua lua54
luajit       benchmarks/unified/report.lua luajit-jit-on luajit-jit-off lua54
```

