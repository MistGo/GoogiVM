# GoogiVM benchmarks

Generated 2026-11-30 20:31. Times in milliseconds (lower is better); the parenthesised value is the
ratio to the native host on the same row. Raw data: `benchmarks/unified/results/*.csv`.

## Native vs GoogiVM vs FiOne (LuaJIT 2.1)

| Workload | Category | Native on | GoogiVM on | FiOne on | Native off | GoogiVM off | FiOne off |
|---|---|---:|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 51.000 (3.19x) | 80.000 (5.00x) | 26.000 | 256.000 (9.85x) | 323.000 (12.42x) |
| arith_float | float math | 4.000 | 103.000 (25.75x) | 175.000 (43.75x) | 17.000 | 485.000 (28.53x) | 555.000 (32.65x) |
| nbody_lite | float arrays | 0.813 | 47.000 (57.85x) | 72.000 (88.62x) | 7.000 | 186.000 (26.57x) | 197.000 (28.14x) |
| memory_array | memory load/store | 4.750 | 44.000 (9.26x) | 63.000 (13.26x) | 13.000 | 175.000 (13.46x) | 216.000 (16.62x) |
| branchy_collatz | branchy control flow | 3.750 | 59.000 (15.73x) | 74.000 (19.73x) | 10.000 | 194.000 (19.40x) | 213.000 (21.30x) |
| calls_2arg | function calls | 0.563 | 18.000 (32.00x) | 853.000 (1516.44x) | 8.000 | 77.000 (9.63x) | 1080.000 (135.00x) |
| calls_method | OOP / methods | 0.141 | 49.000 (348.44x) | 203.000 (1443.56x) | 9.000 | 194.000 (21.56x) | 262.000 (29.11x) |
| recursion_fib | recursion | 0.375 | 17.000 (45.33x) | 126.000 (336.00x) | 1.750 | 72.000 (41.14x) | 171.000 (97.71x) |
| tail_recursion | tail calls | 0.500 | 117.000 (234.00x) | n/a | 11.000 | 469.000 (42.64x) | n/a |
| closures_upvalue | closures / upvalues | 3.250 | 40.000 (12.31x) | 67.000 (20.62x) | 3.250 | 77.000 (23.69x) | 84.000 (25.85x) |
| table_construct | table constructors | 0.313 | 55.000 (176.00x) | 77.000 (246.40x) | 12.000 | 152.000 (12.67x) | 153.000 (12.75x) |
| table_hash | hash tables | 5.500 | 10.000 (1.82x) | 13.000 (2.36x) | 7.000 | 22.000 (3.14x) | 28.000 (4.00x) |
| ipairs_loop | ipairs | 1.625 | 26.000 (16.00x) | 58.000 (35.69x) | 5.750 | 111.000 (19.30x) | 118.000 (20.52x) |
| pairs_loop | pairs / next | 0.938 | 10.000 (10.67x) | 11.000 (11.73x) | 2.000 | 44.000 (22.00x) | 48.000 (24.00x) |
| string_concat | string building | 2.000 | 6.000 (3.00x) | 16.000 (8.00x) | 3.250 | 18.000 (5.54x) | 20.000 (6.15x) |
| string_ops | string library | 7.000 | 10.000 (1.43x) | 21.000 (3.00x) | 7.000 | 17.000 (2.43x) | 22.000 (3.14x) |
| metatable_add | metatables | 0.027 | 19.000 (694.86x) | 37.000 (1353.14x) | 2.500 | 45.000 (18.00x) | 49.000 (19.60x) |
| varargs | varargs | 3.750 | 196.000 (52.27x) | 558.000 (148.80x) | 18.000 | 569.000 (31.61x) | 954.000 (53.00x) |
| sort_comparator | table.sort | 11.000 | 155.000 (14.09x) | 215.000 (19.55x) | 12.000 | 186.000 (15.50x) | 251.000 (20.92x) |
| sieve | sieve | 1.500 | 15.000 (10.00x) | 25.000 (16.67x) | 4.500 | 76.000 (16.89x) | 80.000 (17.78x) |
| matmul | matrix multiply | 0.375 | 16.000 (42.67x) | 32.000 (85.33x) | 3.500 | 67.000 (19.14x) | 76.000 (21.71x) |
| quicksort | recursive sort | 7.000 | 74.000 (10.57x) | 172.000 (24.57x) | 15.000 | 302.000 (20.13x) | 340.000 (22.67x) |
| json_encode | string serialisation | 1.000 | 4.000 (4.00x) | 4.250 (4.25x) | 2.750 | 12.000 (4.36x) | 11.000 (4.00x) |
| binary_trees | allocation | 23.000 | 281.000 (12.22x) | 1251.000 (54.39x) | 30.000 | 810.000 (27.00x) | 1428.000 (47.60x) |

## Lua 5.4 (portability reference)

| Workload | Category | Native | GoogiVM | Googi/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 17.000 | 360.000 (21.18x) | 21.18x |
| arith_float | float math | 26.000 | 718.000 (27.62x) | 27.62x |
| nbody_lite | float arrays | 10.000 | 273.000 (27.30x) | 27.30x |
| memory_array | memory load/store | 19.000 | 231.000 (12.16x) | 12.16x |
| branchy_collatz | branchy control flow | 20.000 | 296.000 (14.80x) | 14.80x |
| calls_2arg | function calls | 17.000 | 97.000 (5.71x) | 5.71x |
| calls_method | OOP / methods | 22.000 | 338.000 (15.36x) | 15.36x |
| recursion_fib | recursion | 2.500 | 124.000 (49.60x) | 49.60x |
| tail_recursion | tail calls | 16.000 | 757.000 (47.31x) | 47.31x |
| closures_upvalue | closures / upvalues | 12.000 | 135.000 (11.25x) | 11.25x |
| table_construct | table constructors | 40.000 | 278.000 (6.95x) | 6.95x |
| table_hash | hash tables | 21.000 | 52.000 (2.48x) | 2.48x |
| ipairs_loop | ipairs | 17.000 | 159.000 (9.35x) | 9.35x |
| pairs_loop | pairs / next | 7.000 | 68.000 (9.71x) | 9.71x |
| string_concat | string building | 8.000 | 33.000 (4.13x) | 4.13x |
| string_ops | string library | 10.000 | 28.000 (2.80x) | 2.80x |
| metatable_add | metatables | 6.000 | 84.000 (14.00x) | 14.00x |
| varargs | varargs | 38.000 | 938.000 (24.68x) | 24.68x |
| sort_comparator | table.sort | 12.000 | 378.000 (31.50x) | 31.50x |
| sieve | sieve | 6.000 | 98.000 (16.33x) | 16.33x |
| matmul | matrix multiply | 4.000 | 97.000 (24.25x) | 24.25x |
| quicksort | recursive sort | 19.000 | 519.000 (27.32x) | 27.32x |
| json_encode | string serialisation | 6.000 | 28.000 (4.67x) | 4.67x |
| binary_trees | allocation | 79.000 | 1352.000 (17.11x) | 17.11x |

## Totals

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | native | 99.168 | - | - |
| luajit-jit-on | googi | 1422.000 | 20.39x | 694.86x (metatable_add) |
| luajit-jit-on | fione | 4203.250 | 41.25x | 1516.44x (calls_2arg) |
| luajit-jit-off | native | 231.250 | - | - |
| luajit-jit-off | googi | 4616.000 | 15.27x | 42.64x (tail_recursion) |
| luajit-jit-off | fione | 6679.000 | 19.85x | 135.00x (calls_2arg) |
| lua54 | native | 434.500 | - | - |
| lua54 | googi | 7441.000 | 13.40x | 49.60x (recursion_fib) |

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

