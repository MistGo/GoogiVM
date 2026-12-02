# GoogiVM benchmarks

Generated 2026-11-30 20:59. Times in milliseconds (lower is better); the parenthesised value is the
ratio to the native host on the same row. Raw data: `benchmarks/unified/results/*.csv`.

> **Snapshot, not a current baseline.** Results are host- and build-dependent.
> For a change under review, use `tools/ab_bench.lua` against a saved local
> baseline instead of comparing to this file.

## Native vs GoogiVM vs FiOne (LuaJIT 2.1)

| Workload | Category | Native on | GoogiVM on | FiOne on | Native off | GoogiVM off | FiOne off |
|---|---|---:|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 48.000 (3.00x) | 82.000 (5.13x) | 26.000 | 288.000 (11.08x) | 354.000 (13.62x) |
| arith_float | float math | 4.250 | 108.000 (25.41x) | 159.000 (37.41x) | 21.000 | 489.000 (23.29x) | 564.000 (26.86x) |
| nbody_lite | float arrays | 0.750 | 47.000 (62.67x) | 69.000 (92.00x) | 8.000 | 187.000 (23.38x) | 202.000 (25.25x) |
| memory_array | memory load/store | 4.750 | 43.000 (9.05x) | 62.000 (13.05x) | 12.000 | 175.000 (14.58x) | 211.000 (17.58x) |
| branchy_collatz | branchy control flow | 3.500 | 57.000 (16.29x) | 70.000 (20.00x) | 10.000 | 194.000 (19.40x) | 228.000 (22.80x) |
| calls_2arg | function calls | 0.500 | 16.000 (32.00x) | 856.000 (1712.00x) | 8.000 | 77.000 (9.63x) | 1049.000 (131.13x) |
| calls_method | OOP / methods | 0.156 | 53.000 (339.20x) | 202.000 (1292.80x) | 9.000 | 186.000 (20.67x) | 267.000 (29.67x) |
| recursion_fib | recursion | 0.375 | 17.000 (45.33x) | 133.000 (354.67x) | 1.750 | 70.000 (40.00x) | 168.000 (96.00x) |
| tail_recursion | tail calls | 0.500 | 67.000 (134.00x) | n/a | 11.000 | 348.000 (31.64x) | n/a |
| closures_upvalue | closures / upvalues | 3.250 | 37.000 (11.38x) | 59.000 (18.15x) | 4.000 | 72.000 (18.00x) | 81.000 (20.25x) |
| table_construct | table constructors | 0.297 | 55.000 (185.26x) | 81.000 (272.84x) | 11.000 | 151.000 (13.73x) | 151.000 (13.73x) |
| table_hash | hash tables | 5.750 | 10.000 (1.74x) | 14.000 (2.43x) | 7.000 | 20.000 (2.86x) | 28.000 (4.00x) |
| ipairs_loop | ipairs | 1.625 | 26.000 (16.00x) | 28.000 (17.23x) | 5.500 | 110.000 (20.00x) | 119.000 (21.64x) |
| pairs_loop | pairs / next | 0.875 | 9.000 (10.29x) | 12.000 (13.71x) | 2.000 | 44.000 (22.00x) | 55.000 (27.50x) |
| string_concat | string building | 2.000 | 7.000 (3.50x) | 19.000 (9.50x) | 3.250 | 18.000 (5.54x) | 21.000 (6.46x) |
| string_ops | string library | 7.000 | 11.000 (1.57x) | 18.000 (2.57x) | 7.000 | 17.000 (2.43x) | 24.000 (3.43x) |
| metatable_add | metatables | 0.027 | 19.000 (694.86x) | 33.000 (1206.86x) | 2.750 | 47.000 (17.09x) | 50.000 (18.18x) |
| varargs | varargs | 4.000 | 188.000 (47.00x) | 548.000 (137.00x) | 18.000 | 552.000 (30.67x) | 862.000 (47.89x) |
| sort_comparator | table.sort | 12.000 | 158.000 (13.17x) | 214.000 (17.83x) | 12.000 | 187.000 (15.58x) | 255.000 (21.25x) |
| sieve | sieve | 1.500 | 16.000 (10.67x) | 25.000 (16.67x) | 4.000 | 73.000 (18.25x) | 79.000 (19.75x) |
| matmul | matrix multiply | 0.375 | 17.000 (45.33x) | 31.000 (82.67x) | 3.500 | 65.000 (18.57x) | 75.000 (21.43x) |
| quicksort | recursive sort | 7.000 | 73.000 (10.43x) | 151.000 (21.57x) | 15.000 | 296.000 (19.73x) | 332.000 (22.13x) |
| json_encode | string serialisation | 0.938 | 5.000 (5.33x) | 5.000 (5.33x) | 2.500 | 17.000 (6.80x) | 10.000 (4.00x) |
| binary_trees | allocation | 24.000 | 256.000 (10.67x) | 1170.000 (48.75x) | 30.000 | 797.000 (26.57x) | 1512.000 (50.40x) |

## Lua 5.4 (portability reference)

| Workload | Category | Native | GoogiVM | Googi/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 17.000 | 366.000 (21.53x) | 21.53x |
| arith_float | float math | 27.000 | 734.000 (27.19x) | 27.19x |
| nbody_lite | float arrays | 10.000 | 315.000 (31.50x) | 31.50x |
| memory_array | memory load/store | 20.000 | 229.000 (11.45x) | 11.45x |
| branchy_collatz | branchy control flow | 21.000 | 293.000 (13.95x) | 13.95x |
| calls_2arg | function calls | 18.000 | 99.000 (5.50x) | 5.50x |
| calls_method | OOP / methods | 19.000 | 320.000 (16.84x) | 16.84x |
| recursion_fib | recursion | 2.750 | 141.000 (51.27x) | 51.27x |
| tail_recursion | tail calls | 16.000 | 606.000 (37.88x) | 37.88x |
| closures_upvalue | closures / upvalues | 10.000 | 119.000 (11.90x) | 11.90x |
| table_construct | table constructors | 31.000 | 274.000 (8.84x) | 8.84x |
| table_hash | hash tables | 22.000 | 44.000 (2.00x) | 2.00x |
| ipairs_loop | ipairs | 16.000 | 159.000 (9.94x) | 9.94x |
| pairs_loop | pairs / next | 7.000 | 67.000 (9.57x) | 9.57x |
| string_concat | string building | 8.000 | 34.000 (4.25x) | 4.25x |
| string_ops | string library | 10.000 | 28.000 (2.80x) | 2.80x |
| metatable_add | metatables | 6.000 | 85.000 (14.17x) | 14.17x |
| varargs | varargs | 39.000 | 951.000 (24.38x) | 24.38x |
| sort_comparator | table.sort | 12.000 | 348.000 (29.00x) | 29.00x |
| sieve | sieve | 7.000 | 102.000 (14.57x) | 14.57x |
| matmul | matrix multiply | 3.750 | 103.000 (27.47x) | 27.47x |
| quicksort | recursive sort | 18.000 | 558.000 (31.00x) | 31.00x |
| json_encode | string serialisation | 6.000 | 28.000 (4.67x) | 4.67x |
| binary_trees | allocation | 88.000 | 1413.000 (16.06x) | 16.06x |

## Totals

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | native | 101.418 | - | - |
| luajit-jit-on | googi | 1343.000 | 20.10x | 694.86x (metatable_add) |
| luajit-jit-on | fione | 4041.000 | 39.65x | 1712.00x (calls_2arg) |
| luajit-jit-off | native | 234.250 | - | - |
| luajit-jit-off | googi | 4480.000 | 15.03x | 40.00x (recursion_fib) |
| luajit-jit-off | fione | 6697.000 | 19.85x | 131.13x (calls_2arg) |
| lua54 | native | 434.500 | - | - |
| lua54 | googi | 7416.000 | 13.43x | 51.27x (recursion_fib) |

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

