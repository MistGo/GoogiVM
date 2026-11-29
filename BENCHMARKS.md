# GoogiVM benchmarks

Generated 2026-11-29 22:38. Times in milliseconds (lower is better); the parenthesised value is the
ratio to the native host on the same row. Raw data: `benchmarks/unified/results/*.csv`.

## Native vs GoogiVM vs FiOne (LuaJIT 2.1)

| Workload | Category | Native on | GoogiVM on | FiOne on | Native off | GoogiVM off | FiOne off |
|---|---|---:|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 45.000 (2.81x) | 80.000 (5.00x) | 26.000 | 246.000 (9.46x) | 318.000 (12.23x) |
| arith_float | float math | 4.000 | 98.000 (24.50x) | 141.000 (35.25x) | 17.000 | 471.000 (27.71x) | 561.000 (33.00x) |
| nbody_lite | float arrays | 0.813 | 47.000 (57.85x) | 60.000 (73.85x) | 7.000 | 204.000 (29.14x) | 205.000 (29.29x) |
| memory_array | memory load/store | 4.750 | 50.000 (10.53x) | 62.000 (13.05x) | 13.000 | 228.000 (17.54x) | 221.000 (17.00x) |
| branchy_collatz | branchy control flow | 3.000 | 55.000 (18.33x) | 62.000 (20.67x) | 10.000 | 191.000 (19.10x) | 216.000 (21.60x) |
| calls_2arg | function calls | 0.500 | 20.000 (40.00x) | 824.000 (1648.00x) | 8.000 | 108.000 (13.50x) | 1093.000 (136.63x) |
| calls_method | OOP / methods | 0.141 | 63.000 (448.00x) | 194.000 (1379.56x) | 8.000 | 193.000 (24.13x) | 258.000 (32.25x) |
| recursion_fib | recursion | 0.375 | 19.000 (50.67x) | 134.000 (357.33x) | 1.750 | 86.000 (49.14x) | 171.000 (97.71x) |
| tail_recursion | tail calls | 0.500 | 103.000 (206.00x) | n/a | 11.000 | 455.000 (41.36x) | n/a |
| closures_upvalue | closures / upvalues | 3.250 | 39.000 (12.00x) | 66.000 (20.31x) | 3.500 | 71.000 (20.29x) | 79.000 (22.57x) |
| table_construct | table constructors | 0.313 | 54.000 (172.80x) | 70.000 (224.00x) | 10.000 | 155.000 (15.50x) | 157.000 (15.70x) |
| table_hash | hash tables | 5.000 | 9.000 (1.80x) | 14.000 (2.80x) | 7.000 | 20.000 (2.86x) | 28.000 (4.00x) |
| ipairs_loop | ipairs | 1.500 | 27.000 (18.00x) | 30.000 (20.00x) | 6.000 | 110.000 (18.33x) | 117.000 (19.50x) |
| pairs_loop | pairs / next | 0.938 | 12.000 (12.80x) | 13.000 (13.87x) | 2.000 | 44.000 (22.00x) | 47.000 (23.50x) |
| string_concat | string building | 2.000 | 9.000 (4.50x) | 16.000 (8.00x) | 3.000 | 25.000 (8.33x) | 20.000 (6.67x) |
| string_ops | string library | 6.000 | 13.000 (2.17x) | 17.000 (2.83x) | 7.000 | 24.000 (3.43x) | 22.000 (3.14x) |
| metatable_add | metatables | 0.027 | 18.000 (658.29x) | 34.000 (1243.43x) | 2.750 | 50.000 (18.18x) | 50.000 (18.18x) |
| varargs | varargs | 3.500 | 266.000 (76.00x) | 567.000 (162.00x) | 18.000 | 854.000 (47.44x) | 931.000 (51.72x) |
| sort_comparator | table.sort | 12.000 | 155.000 (12.92x) | 215.000 (17.92x) | 12.000 | 194.000 (16.17x) | 246.000 (20.50x) |
| sieve | sieve | 1.500 | 20.000 (13.33x) | 27.000 (18.00x) | 4.500 | 77.000 (17.11x) | 78.000 (17.33x) |
| matmul | matrix multiply | 0.375 | 17.000 (45.33x) | 26.000 (69.33x) | 3.500 | 64.000 (18.29x) | 80.000 (22.86x) |
| quicksort | recursive sort | 7.000 | 75.000 (10.71x) | 157.000 (22.43x) | 15.000 | 331.000 (22.07x) | 331.000 (22.07x) |
| json_encode | string serialisation | 1.000 | 6.000 (6.00x) | 5.000 (5.00x) | 2.750 | 11.000 (4.00x) | 10.000 (3.64x) |
| binary_trees | allocation | 23.000 | 244.000 (10.61x) | 1171.000 (50.91x) | 29.000 | 885.000 (30.52x) | 1405.000 (48.45x) |

## Lua 5.4 (portability reference)

| Workload | Category | Native | GoogiVM | Googi/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 336.000 (21.00x) | 21.00x |
| arith_float | float math | 24.000 | 676.000 (28.17x) | 28.17x |
| nbody_lite | float arrays | 10.000 | 279.000 (27.90x) | 27.90x |
| memory_array | memory load/store | 19.000 | 341.000 (17.95x) | 17.95x |
| branchy_collatz | branchy control flow | 20.000 | 288.000 (14.40x) | 14.40x |
| calls_2arg | function calls | 17.000 | 162.000 (9.53x) | 9.53x |
| calls_method | OOP / methods | 20.000 | 318.000 (15.90x) | 15.90x |
| recursion_fib | recursion | 2.250 | 142.000 (63.11x) | 63.11x |
| tail_recursion | tail calls | 16.000 | 720.000 (45.00x) | 45.00x |
| closures_upvalue | closures / upvalues | 11.000 | 124.000 (11.27x) | 11.27x |
| table_construct | table constructors | 43.000 | 274.000 (6.37x) | 6.37x |
| table_hash | hash tables | 19.000 | 42.000 (2.21x) | 2.21x |
| ipairs_loop | ipairs | 16.000 | 160.000 (10.00x) | 10.00x |
| pairs_loop | pairs / next | 8.000 | 66.000 (8.25x) | 8.25x |
| string_concat | string building | 8.000 | 41.000 (5.13x) | 5.13x |
| string_ops | string library | 10.000 | 37.000 (3.70x) | 3.70x |
| metatable_add | metatables | 6.000 | 83.000 (13.83x) | 13.83x |
| varargs | varargs | 38.000 | 1367.000 (35.97x) | 35.97x |
| sort_comparator | table.sort | 13.000 | 342.000 (26.31x) | 26.31x |
| sieve | sieve | 6.000 | 97.000 (16.17x) | 16.17x |
| matmul | matrix multiply | 3.750 | 95.000 (25.33x) | 25.33x |
| quicksort | recursive sort | 18.000 | 554.000 (30.78x) | 30.78x |
| json_encode | string serialisation | 6.000 | 23.000 (3.83x) | 3.83x |
| binary_trees | allocation | 86.000 | 1382.000 (16.07x) | 16.07x |

## Totals

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | native | 97.480 | - | - |
| luajit-jit-on | googi | 1464.000 | 22.62x | 658.29x (metatable_add) |
| luajit-jit-on | fione | 3985.000 | 39.69x | 1648.00x (calls_2arg) |
| luajit-jit-off | native | 227.750 | - | - |
| luajit-jit-off | googi | 5097.000 | 16.65x | 49.14x (recursion_fib) |
| luajit-jit-off | fione | 6644.000 | 19.91x | 136.63x (calls_2arg) |
| lua54 | native | 436.000 | - | - |
| lua54 | googi | 7949.000 | 14.22x | 63.11x (recursion_fib) |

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

