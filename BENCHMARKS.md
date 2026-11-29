# GoogiVM benchmarks

Generated 2026-11-29 21:32. Times in milliseconds (lower is better); the parenthesised value is the
ratio to the native host on the same row. Raw data: `benchmarks/unified/results/*.csv`.

## Native vs GoogiVM vs FiOne (LuaJIT 2.1)

| Workload | Category | Native on | GoogiVM on | FiOne on | Native off | GoogiVM off | FiOne off |
|---|---|---:|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 45.000 (2.81x) | 80.000 (5.00x) | 26.000 | 246.000 (9.46x) | 316.000 (12.15x) |
| arith_float | float math | 4.000 | 102.000 (25.50x) | 144.000 (36.00x) | 17.000 | 468.000 (27.53x) | 550.000 (32.35x) |
| nbody_lite | float arrays | 0.750 | 46.000 (61.33x) | 66.000 (88.00x) | 7.000 | 188.000 (26.86x) | 196.000 (28.00x) |
| memory_array | memory load/store | 5.000 | 47.000 (9.40x) | 62.000 (12.40x) | 12.000 | 220.000 (18.33x) | 212.000 (17.67x) |
| branchy_collatz | branchy control flow | 3.500 | 55.000 (15.71x) | 63.000 (18.00x) | 10.000 | 191.000 (19.10x) | 216.000 (21.60x) |
| calls_2arg | function calls | 0.563 | 23.000 (40.89x) | 784.000 (1393.78x) | 7.000 | 108.000 (15.43x) | 1033.000 (147.57x) |
| calls_method | OOP / methods | 0.141 | 58.000 (412.44x) | 188.000 (1336.89x) | 8.000 | 164.000 (20.50x) | 248.000 (31.00x) |
| recursion_fib | recursion | 0.375 | 27.000 (72.00x) | 137.000 (365.33x) | 1.750 | 73.000 (41.71x) | 173.000 (98.86x) |
| tail_recursion | tail calls | 0.500 | 103.000 (206.00x) | n/a | 11.000 | 438.000 (39.82x) | n/a |
| closures_upvalue | closures / upvalues | 3.000 | 70.000 (23.33x) | 106.000 (35.33x) | 3.750 | 92.000 (24.53x) | 124.000 (33.07x) |
| table_construct | table constructors | 0.297 | 55.000 (185.26x) | 76.000 (256.00x) | 49.000 | 147.000 (3.00x) | 155.000 (3.16x) |
| table_hash | hash tables | 6.250 | 10.000 (1.60x) | 13.000 (2.08x) | 8.000 | 21.000 (2.63x) | 30.000 (3.75x) |
| ipairs_loop | ipairs | 1.563 | 27.000 (17.28x) | 59.000 (37.76x) | 5.000 | 108.000 (21.60x) | 119.000 (23.80x) |
| pairs_loop | pairs / next | 0.938 | 12.000 (12.80x) | 24.000 (25.60x) | 1.750 | 44.000 (25.14x) | 50.000 (28.57x) |
| string_concat | string building | 2.000 | 8.000 (4.00x) | 14.000 (7.00x) | 3.000 | 24.000 (8.00x) | 19.000 (6.33x) |
| string_ops | string library | 7.000 | 13.000 (1.86x) | 19.000 (2.71x) | 7.000 | 23.000 (3.29x) | 23.000 (3.29x) |
| metatable_add | metatables | 0.027 | 25.000 (914.29x) | 35.000 (1280.00x) | 2.750 | 51.000 (18.55x) | 56.000 (20.36x) |
| varargs | varargs | 3.750 | 228.000 (60.80x) | 575.000 (153.33x) | 18.000 | 777.000 (43.17x) | 888.000 (49.33x) |
| sort_comparator | table.sort | 12.000 | 196.000 (16.33x) | 231.000 (19.25x) | 12.000 | 223.000 (18.58x) | 271.000 (22.58x) |
| sieve | sieve | 1.500 | 20.000 (13.33x) | 27.000 (18.00x) | 4.000 | 72.000 (18.00x) | 80.000 (20.00x) |
| matmul | matrix multiply | 0.375 | 17.000 (45.33x) | 33.000 (88.00x) | 3.500 | 66.000 (18.86x) | 77.000 (22.00x) |
| quicksort | recursive sort | 7.000 | 72.000 (10.29x) | 158.000 (22.57x) | 15.000 | 296.000 (19.73x) | 333.000 (22.20x) |
| json_encode | string serialisation | 1.000 | 6.000 (6.00x) | 4.500 (4.50x) | 2.750 | 11.000 (4.00x) | 10.000 (3.64x) |
| binary_trees | allocation | 29.000 | 300.000 (10.34x) | 1215.000 (41.90x) | 35.000 | 736.000 (21.03x) | 1449.000 (41.40x) |

## Lua 5.4 (portability reference)

| Workload | Category | Native | GoogiVM | Googi/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 337.000 (21.06x) | 21.06x |
| arith_float | float math | 25.000 | 671.000 (26.84x) | 26.84x |
| nbody_lite | float arrays | 10.000 | 275.000 (27.50x) | 27.50x |
| memory_array | memory load/store | 20.000 | 346.000 (17.30x) | 17.30x |
| branchy_collatz | branchy control flow | 20.000 | 290.000 (14.50x) | 14.50x |
| calls_2arg | function calls | 17.000 | 161.000 (9.47x) | 9.47x |
| calls_method | OOP / methods | 19.000 | 289.000 (15.21x) | 15.21x |
| recursion_fib | recursion | 2.750 | 120.000 (43.64x) | 43.64x |
| tail_recursion | tail calls | 15.000 | 692.000 (46.13x) | 46.13x |
| closures_upvalue | closures / upvalues | 11.000 | 131.000 (11.91x) | 11.91x |
| table_construct | table constructors | 36.000 | 265.000 (7.36x) | 7.36x |
| table_hash | hash tables | 21.000 | 40.000 (1.90x) | 1.90x |
| ipairs_loop | ipairs | 16.000 | 156.000 (9.75x) | 9.75x |
| pairs_loop | pairs / next | 8.000 | 65.000 (8.13x) | 8.13x |
| string_concat | string building | 8.000 | 36.000 (4.50x) | 4.50x |
| string_ops | string library | 11.000 | 38.000 (3.45x) | 3.45x |
| metatable_add | metatables | 7.000 | 79.000 (11.29x) | 11.29x |
| varargs | varargs | 37.000 | 1262.000 (34.11x) | 34.11x |
| sort_comparator | table.sort | 12.000 | 336.000 (28.00x) | 28.00x |
| sieve | sieve | 7.000 | 98.000 (14.00x) | 14.00x |
| matmul | matrix multiply | 4.000 | 95.000 (23.75x) | 23.75x |
| quicksort | recursive sort | 18.000 | 507.000 (28.17x) | 28.17x |
| json_encode | string serialisation | 6.000 | 25.000 (4.17x) | 4.17x |
| binary_trees | allocation | 73.000 | 1188.000 (16.27x) | 16.27x |

## Totals

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | native | 106.527 | - | - |
| luajit-jit-on | googi | 1565.000 | 23.29x | 914.29x (metatable_add) |
| luajit-jit-on | fione | 4113.500 | 41.96x | 1393.78x (calls_2arg) |
| luajit-jit-off | native | 270.250 | - | - |
| luajit-jit-off | googi | 4787.000 | 15.36x | 43.17x (varargs) |
| luajit-jit-off | fione | 6628.000 | 19.26x | 147.57x (calls_2arg) |
| lua54 | native | 419.750 | - | - |
| lua54 | googi | 7502.000 | 13.60x | 46.13x (tail_recursion) |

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

