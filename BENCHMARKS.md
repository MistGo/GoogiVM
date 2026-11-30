# GoogiVM benchmarks

Generated 2026-11-30 17:28. Times in milliseconds (lower is better); the parenthesised value is the
ratio to the native host on the same row. Raw data: `benchmarks/unified/results/*.csv`.

## Native vs GoogiVM vs FiOne (LuaJIT 2.1)

| Workload | Category | Native on | GoogiVM on | FiOne on | Native off | GoogiVM off | FiOne off |
|---|---|---:|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 47.000 (2.94x) | 83.000 (5.19x) | 26.000 | 251.000 (9.65x) | 319.000 (12.27x) |
| arith_float | float math | 4.250 | 103.000 (24.24x) | 184.000 (43.29x) | 17.000 | 480.000 (28.24x) | 558.000 (32.82x) |
| nbody_lite | float arrays | 1.000 | 47.000 (47.00x) | 67.000 (67.00x) | 7.000 | 190.000 (27.14x) | 205.000 (29.29x) |
| memory_array | memory load/store | 4.750 | 44.000 (9.26x) | 65.000 (13.68x) | 13.000 | 176.000 (13.54x) | 211.000 (16.23x) |
| branchy_collatz | branchy control flow | 3.750 | 58.000 (15.47x) | 75.000 (20.00x) | 10.000 | 192.000 (19.20x) | 217.000 (21.70x) |
| calls_2arg | function calls | 0.500 | 16.000 (32.00x) | 871.000 (1742.00x) | 8.000 | 75.000 (9.38x) | 1050.000 (131.25x) |
| calls_method | OOP / methods | 0.141 | 56.000 (398.22x) | 209.000 (1486.22x) | 11.000 | 195.000 (17.73x) | 279.000 (25.36x) |
| recursion_fib | recursion | 0.375 | 23.000 (61.33x) | 137.000 (365.33x) | 1.750 | 87.000 (49.71x) | 178.000 (101.71x) |
| tail_recursion | tail calls | 0.500 | 120.000 (240.00x) | n/a | 11.000 | 477.000 (43.36x) | n/a |
| closures_upvalue | closures / upvalues | 3.250 | 37.000 (11.38x) | 64.000 (19.69x) | 3.500 | 70.000 (20.00x) | 82.000 (23.43x) |
| table_construct | table constructors | 0.313 | 57.000 (182.40x) | 83.000 (265.60x) | 11.000 | 153.000 (13.91x) | 160.000 (14.55x) |
| table_hash | hash tables | 5.000 | 10.000 (2.00x) | 13.000 (2.60x) | 7.000 | 20.000 (2.86x) | 29.000 (4.14x) |
| ipairs_loop | ipairs | 1.688 | 28.000 (16.59x) | 61.000 (36.15x) | 5.000 | 111.000 (22.20x) | 120.000 (24.00x) |
| pairs_loop | pairs / next | 0.938 | 13.000 (13.87x) | 24.000 (25.60x) | 1.750 | 47.000 (26.86x) | 48.000 (27.43x) |
| string_concat | string building | 1.750 | 8.000 (4.57x) | 14.000 (8.00x) | 3.250 | 25.000 (7.69x) | 22.000 (6.77x) |
| string_ops | string library | 7.000 | 12.000 (1.71x) | 17.000 (2.43x) | 7.000 | 20.000 (2.86x) | 23.000 (3.29x) |
| metatable_add | metatables | 0.027 | 19.000 (694.86x) | 34.000 (1243.43x) | 2.750 | 48.000 (17.45x) | 50.000 (18.18x) |
| varargs | varargs | 3.750 | 307.000 (81.87x) | 542.000 (144.53x) | 18.000 | 891.000 (49.50x) | 898.000 (49.89x) |
| sort_comparator | table.sort | 12.000 | 152.000 (12.67x) | 217.000 (18.08x) | 12.000 | 190.000 (15.83x) | 265.000 (22.08x) |
| sieve | sieve | 1.438 | 20.000 (13.91x) | 25.000 (17.39x) | 4.250 | 77.000 (18.12x) | 79.000 (18.59x) |
| matmul | matrix multiply | 0.375 | 17.000 (45.33x) | 25.000 (66.67x) | 3.500 | 66.000 (18.86x) | 78.000 (22.29x) |
| quicksort | recursive sort | 7.000 | 74.000 (10.57x) | 162.000 (23.14x) | 15.000 | 319.000 (21.27x) | 355.000 (23.67x) |
| json_encode | string serialisation | 1.063 | 6.000 (5.65x) | 4.750 (4.47x) | 2.750 | 13.000 (4.73x) | 9.000 (3.27x) |
| binary_trees | allocation | 26.000 | 253.000 (9.73x) | 1150.000 (44.23x) | 32.000 | 900.000 (28.13x) | 1575.000 (49.22x) |

## Lua 5.4 (portability reference)

| Workload | Category | Native | GoogiVM | Googi/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 17.000 | 378.000 (22.24x) | 22.24x |
| arith_float | float math | 30.000 | 728.000 (24.27x) | 24.27x |
| nbody_lite | float arrays | 10.000 | 282.000 (28.20x) | 28.20x |
| memory_array | memory load/store | 18.000 | 232.000 (12.89x) | 12.89x |
| branchy_collatz | branchy control flow | 22.000 | 293.000 (13.32x) | 13.32x |
| calls_2arg | function calls | 17.000 | 103.000 (6.06x) | 6.06x |
| calls_method | OOP / methods | 21.000 | 327.000 (15.57x) | 15.57x |
| recursion_fib | recursion | 2.500 | 148.000 (59.20x) | 59.20x |
| tail_recursion | tail calls | 16.000 | 773.000 (48.31x) | 48.31x |
| closures_upvalue | closures / upvalues | 12.000 | 124.000 (10.33x) | 10.33x |
| table_construct | table constructors | 36.000 | 268.000 (7.44x) | 7.44x |
| table_hash | hash tables | 24.000 | 44.000 (1.83x) | 1.83x |
| ipairs_loop | ipairs | 18.000 | 159.000 (8.83x) | 8.83x |
| pairs_loop | pairs / next | 8.000 | 72.000 (9.00x) | 9.00x |
| string_concat | string building | 8.000 | 39.000 (4.88x) | 4.88x |
| string_ops | string library | 11.000 | 32.000 (2.91x) | 2.91x |
| metatable_add | metatables | 6.000 | 86.000 (14.33x) | 14.33x |
| varargs | varargs | 39.000 | 1446.000 (37.08x) | 37.08x |
| sort_comparator | table.sort | 12.000 | 350.000 (29.17x) | 29.17x |
| sieve | sieve | 7.000 | 111.000 (15.86x) | 15.86x |
| matmul | matrix multiply | 4.000 | 100.000 (25.00x) | 25.00x |
| quicksort | recursive sort | 19.000 | 555.000 (29.21x) | 29.21x |
| json_encode | string serialisation | 6.000 | 27.000 (4.50x) | 4.50x |
| binary_trees | allocation | 86.000 | 1471.000 (17.10x) | 17.10x |

## Totals

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | native | 102.855 | - | - |
| luajit-jit-on | googi | 1527.000 | 22.07x | 694.86x (metatable_add) |
| luajit-jit-on | fione | 4126.750 | 41.50x | 1742.00x (calls_2arg) |
| luajit-jit-off | native | 233.500 | - | - |
| luajit-jit-off | googi | 5073.000 | 16.12x | 49.71x (recursion_fib) |
| luajit-jit-off | fione | 6810.000 | 20.08x | 131.25x (calls_2arg) |
| lua54 | native | 449.500 | - | - |
| lua54 | googi | 8148.000 | 13.58x | 59.20x (recursion_fib) |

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

