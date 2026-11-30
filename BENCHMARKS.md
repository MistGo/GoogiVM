# GoogiVM benchmarks

Generated 2026-11-30 20:15. Times in milliseconds (lower is better); the parenthesised value is the
ratio to the native host on the same row. Raw data: `benchmarks/unified/results/*.csv`.

## Native vs GoogiVM vs FiOne (LuaJIT 2.1)

| Workload | Category | Native on | GoogiVM on | FiOne on | Native off | GoogiVM off | FiOne off |
|---|---|---:|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 49.000 (3.06x) | 81.000 (5.06x) | 26.000 | 250.000 (9.62x) | 323.000 (12.42x) |
| arith_float | float math | 4.000 | 105.000 (26.25x) | 164.000 (41.00x) | 17.000 | 477.000 (28.06x) | 554.000 (32.59x) |
| nbody_lite | float arrays | 0.813 | 45.000 (55.38x) | 62.000 (76.31x) | 7.000 | 187.000 (26.71x) | 200.000 (28.57x) |
| memory_array | memory load/store | 5.000 | 43.000 (8.60x) | 62.000 (12.40x) | 17.000 | 178.000 (10.47x) | 214.000 (12.59x) |
| branchy_collatz | branchy control flow | 3.000 | 55.000 (18.33x) | 67.000 (22.33x) | 10.000 | 192.000 (19.20x) | 215.000 (21.50x) |
| calls_2arg | function calls | 0.500 | 17.000 (34.00x) | 808.000 (1616.00x) | 7.000 | 76.000 (10.86x) | 1120.000 (160.00x) |
| calls_method | OOP / methods | 0.156 | 54.000 (345.60x) | 205.000 (1312.00x) | 8.000 | 189.000 (23.63x) | 263.000 (32.88x) |
| recursion_fib | recursion | 0.375 | 17.000 (45.33x) | 138.000 (368.00x) | 1.750 | 71.000 (40.57x) | 170.000 (97.14x) |
| tail_recursion | tail calls | 0.563 | 142.000 (252.44x) | n/a | 11.000 | 463.000 (42.09x) | n/a |
| closures_upvalue | closures / upvalues | 3.500 | 40.000 (11.43x) | 80.000 (22.86x) | 3.250 | 67.000 (20.62x) | 81.000 (24.92x) |
| table_construct | table constructors | 0.313 | 64.000 (204.80x) | 98.000 (313.60x) | 14.000 | 154.000 (11.00x) | 156.000 (11.14x) |
| table_hash | hash tables | 8.000 | 11.000 (1.38x) | 15.000 (1.88x) | 9.000 | 20.000 (2.22x) | 30.000 (3.33x) |
| ipairs_loop | ipairs | 1.750 | 28.000 (16.00x) | 67.000 (38.29x) | 6.000 | 111.000 (18.50x) | 120.000 (20.00x) |
| pairs_loop | pairs / next | 1.000 | 11.000 (11.00x) | 13.000 (13.00x) | 2.000 | 44.000 (22.00x) | 47.000 (23.50x) |
| string_concat | string building | 2.250 | 6.000 (2.67x) | 16.000 (7.11x) | 3.000 | 21.000 (7.00x) | 25.000 (8.33x) |
| string_ops | string library | 8.000 | 11.000 (1.38x) | 19.000 (2.38x) | 7.000 | 18.000 (2.57x) | 22.000 (3.14x) |
| metatable_add | metatables | 0.027 | 22.000 (804.57x) | 31.000 (1133.71x) | 2.750 | 47.000 (17.09x) | 51.000 (18.55x) |
| varargs | varargs | 4.000 | 292.000 (73.00x) | 534.000 (133.50x) | 18.000 | 882.000 (49.00x) | 851.000 (47.28x) |
| sort_comparator | table.sort | 12.000 | 156.000 (13.00x) | 213.000 (17.75x) | 12.000 | 195.000 (16.25x) | 258.000 (21.50x) |
| sieve | sieve | 1.250 | 21.000 (16.80x) | 29.000 (23.20x) | 4.750 | 75.000 (15.79x) | 79.000 (16.63x) |
| matmul | matrix multiply | 0.359 | 16.000 (44.52x) | 25.000 (69.57x) | 3.500 | 70.000 (20.00x) | 75.000 (21.43x) |
| quicksort | recursive sort | 6.000 | 65.000 (10.83x) | 149.000 (24.83x) | 15.000 | 313.000 (20.87x) | 332.000 (22.13x) |
| json_encode | string serialisation | 0.938 | 5.000 (5.33x) | 4.500 (4.80x) | 2.500 | 11.000 (4.40x) | 10.000 (4.00x) |
| binary_trees | allocation | 24.000 | 249.000 (10.38x) | 1132.000 (47.17x) | 30.000 | 821.000 (27.37x) | 1492.000 (49.73x) |

## Lua 5.4 (portability reference)

| Workload | Category | Native | GoogiVM | Googi/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 17.000 | 367.000 (21.59x) | 21.59x |
| arith_float | float math | 26.000 | 721.000 (27.73x) | 27.73x |
| nbody_lite | float arrays | 11.000 | 281.000 (25.55x) | 25.55x |
| memory_array | memory load/store | 19.000 | 239.000 (12.58x) | 12.58x |
| branchy_collatz | branchy control flow | 20.000 | 292.000 (14.60x) | 14.60x |
| calls_2arg | function calls | 18.000 | 99.000 (5.50x) | 5.50x |
| calls_method | OOP / methods | 25.000 | 345.000 (13.80x) | 13.80x |
| recursion_fib | recursion | 2.500 | 133.000 (53.20x) | 53.20x |
| tail_recursion | tail calls | 16.000 | 779.000 (48.69x) | 48.69x |
| closures_upvalue | closures / upvalues | 12.000 | 130.000 (10.83x) | 10.83x |
| table_construct | table constructors | 35.000 | 292.000 (8.34x) | 8.34x |
| table_hash | hash tables | 20.000 | 36.000 (1.80x) | 1.80x |
| ipairs_loop | ipairs | 16.000 | 156.000 (9.75x) | 9.75x |
| pairs_loop | pairs / next | 7.000 | 69.000 (9.86x) | 9.86x |
| string_concat | string building | 8.000 | 32.000 (4.00x) | 4.00x |
| string_ops | string library | 11.000 | 30.000 (2.73x) | 2.73x |
| metatable_add | metatables | 7.000 | 85.000 (12.14x) | 12.14x |
| varargs | varargs | 40.000 | 1452.000 (36.30x) | 36.30x |
| sort_comparator | table.sort | 12.000 | 361.000 (30.08x) | 30.08x |
| sieve | sieve | 7.000 | 104.000 (14.86x) | 14.86x |
| matmul | matrix multiply | 3.750 | 98.000 (26.13x) | 26.13x |
| quicksort | recursive sort | 19.000 | 531.000 (27.95x) | 27.95x |
| json_encode | string serialisation | 5.750 | 28.000 (4.87x) | 4.87x |
| binary_trees | allocation | 78.000 | 1424.000 (18.26x) | 18.26x |

## Totals

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | native | 103.793 | - | - |
| luajit-jit-on | googi | 1524.000 | 21.19x | 804.57x (metatable_add) |
| luajit-jit-on | fione | 4012.500 | 40.51x | 1616.00x (calls_2arg) |
| luajit-jit-off | native | 237.500 | - | - |
| luajit-jit-off | googi | 4932.000 | 15.26x | 49.00x (varargs) |
| luajit-jit-off | fione | 6688.000 | 19.62x | 160.00x (calls_2arg) |
| lua54 | native | 436.000 | - | - |
| lua54 | googi | 8084.000 | 13.44x | 53.20x (recursion_fib) |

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

