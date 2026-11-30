# GoogiVM benchmarks

Generated 2026-11-30 19:47. Times in milliseconds (lower is better); the parenthesised value is the
ratio to the native host on the same row. Raw data: `benchmarks/unified/results/*.csv`.

## Native vs GoogiVM vs FiOne (LuaJIT 2.1)

| Workload | Category | Native on | GoogiVM on | FiOne on | Native off | GoogiVM off | FiOne off |
|---|---|---:|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 45.000 (2.81x) | 79.000 (4.94x) | 26.000 | 257.000 (9.88x) | 328.000 (12.62x) |
| arith_float | float math | 4.000 | 110.000 (27.50x) | 146.000 (36.50x) | 17.000 | 486.000 (28.59x) | 581.000 (34.18x) |
| nbody_lite | float arrays | 0.750 | 48.000 (64.00x) | 61.000 (81.33x) | 7.000 | 187.000 (26.71x) | 210.000 (30.00x) |
| memory_array | memory load/store | 5.000 | 42.000 (8.40x) | 62.000 (12.40x) | 12.000 | 190.000 (15.83x) | 233.000 (19.42x) |
| branchy_collatz | branchy control flow | 3.000 | 60.000 (20.00x) | 63.000 (21.00x) | 11.000 | 204.000 (18.55x) | 234.000 (21.27x) |
| calls_2arg | function calls | 0.500 | 16.000 (32.00x) | 830.000 (1660.00x) | 8.000 | 82.000 (10.25x) | 1153.000 (144.13x) |
| calls_method | OOP / methods | 0.156 | 56.000 (358.40x) | 195.000 (1248.00x) | 8.000 | 193.000 (24.13x) | 266.000 (33.25x) |
| recursion_fib | recursion | 0.375 | 24.000 (64.00x) | 129.000 (344.00x) | 1.750 | 84.000 (48.00x) | 171.000 (97.71x) |
| tail_recursion | tail calls | 0.500 | 136.000 (272.00x) | n/a | 11.000 | 527.000 (47.91x) | n/a |
| closures_upvalue | closures / upvalues | 3.250 | 37.000 (11.38x) | 65.000 (20.00x) | 3.500 | 72.000 (20.57x) | 81.000 (23.14x) |
| table_construct | table constructors | 0.313 | 54.000 (172.80x) | 71.000 (227.20x) | 10.000 | 153.000 (15.30x) | 154.000 (15.40x) |
| table_hash | hash tables | 5.500 | 9.000 (1.64x) | 13.000 (2.36x) | 8.000 | 21.000 (2.63x) | 30.000 (3.75x) |
| ipairs_loop | ipairs | 1.563 | 26.000 (16.64x) | 31.000 (19.84x) | 5.000 | 111.000 (22.20x) | 122.000 (24.40x) |
| pairs_loop | pairs / next | 0.938 | 9.000 (9.60x) | 13.000 (13.87x) | 1.750 | 48.000 (27.43x) | 52.000 (29.71x) |
| string_concat | string building | 2.250 | 7.000 (3.11x) | 14.000 (6.22x) | 3.500 | 18.000 (5.14x) | 22.000 (6.29x) |
| string_ops | string library | 6.000 | 9.000 (1.50x) | 18.000 (3.00x) | 7.000 | 22.000 (3.14x) | 24.000 (3.43x) |
| metatable_add | metatables | 0.023 | 18.000 (768.00x) | 35.000 (1493.33x) | 2.500 | 47.000 (18.80x) | 49.000 (19.60x) |
| varargs | varargs | 3.750 | 299.000 (79.73x) | 563.000 (150.13x) | 18.000 | 885.000 (49.17x) | 901.000 (50.06x) |
| sort_comparator | table.sort | 12.000 | 155.000 (12.92x) | 214.000 (17.83x) | 12.000 | 189.000 (15.75x) | 262.000 (21.83x) |
| sieve | sieve | 1.500 | 20.000 (13.33x) | 27.000 (18.00x) | 4.500 | 75.000 (16.67x) | 81.000 (18.00x) |
| matmul | matrix multiply | 0.438 | 17.000 (38.86x) | 26.000 (59.43x) | 3.500 | 65.000 (18.57x) | 78.000 (22.29x) |
| quicksort | recursive sort | 7.000 | 69.000 (9.86x) | 164.000 (23.43x) | 15.000 | 305.000 (20.33x) | 336.000 (22.40x) |
| json_encode | string serialisation | 1.000 | 5.000 (5.00x) | 5.000 (5.00x) | 2.750 | 11.000 (4.00x) | 10.000 (3.64x) |
| binary_trees | allocation | 24.000 | 263.000 (10.96x) | 1168.000 (48.67x) | 31.000 | 882.000 (28.45x) | 1472.000 (47.48x) |

## Lua 5.4 (portability reference)

| Workload | Category | Native | GoogiVM | Googi/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 366.000 (22.88x) | 22.88x |
| arith_float | float math | 25.000 | 723.000 (28.92x) | 28.92x |
| nbody_lite | float arrays | 10.000 | 278.000 (27.80x) | 27.80x |
| memory_array | memory load/store | 20.000 | 231.000 (11.55x) | 11.55x |
| branchy_collatz | branchy control flow | 20.000 | 293.000 (14.65x) | 14.65x |
| calls_2arg | function calls | 17.000 | 100.000 (5.88x) | 5.88x |
| calls_method | OOP / methods | 21.000 | 325.000 (15.48x) | 15.48x |
| recursion_fib | recursion | 2.500 | 149.000 (59.60x) | 59.60x |
| tail_recursion | tail calls | 16.000 | 759.000 (47.44x) | 47.44x |
| closures_upvalue | closures / upvalues | 8.000 | 132.000 (16.50x) | 16.50x |
| table_construct | table constructors | 32.000 | 274.000 (8.56x) | 8.56x |
| table_hash | hash tables | 24.000 | 48.000 (2.00x) | 2.00x |
| ipairs_loop | ipairs | 16.000 | 158.000 (9.88x) | 9.88x |
| pairs_loop | pairs / next | 7.000 | 66.000 (9.43x) | 9.43x |
| string_concat | string building | 10.000 | 36.000 (3.60x) | 3.60x |
| string_ops | string library | 10.000 | 27.000 (2.70x) | 2.70x |
| metatable_add | metatables | 6.000 | 86.000 (14.33x) | 14.33x |
| varargs | varargs | 39.000 | 1450.000 (37.18x) | 37.18x |
| sort_comparator | table.sort | 12.000 | 356.000 (29.67x) | 29.67x |
| sieve | sieve | 7.000 | 101.000 (14.43x) | 14.43x |
| matmul | matrix multiply | 4.000 | 99.000 (24.75x) | 24.75x |
| quicksort | recursive sort | 19.000 | 521.000 (27.42x) | 27.42x |
| json_encode | string serialisation | 7.000 | 27.000 (3.86x) | 3.86x |
| binary_trees | allocation | 75.000 | 1464.000 (19.52x) | 19.52x |

## Totals

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | native | 99.805 | - | - |
| luajit-jit-on | googi | 1534.000 | 21.43x | 768.00x (metatable_add) |
| luajit-jit-on | fione | 3992.000 | 38.88x | 1660.00x (calls_2arg) |
| luajit-jit-off | native | 229.750 | - | - |
| luajit-jit-off | googi | 5114.000 | 16.20x | 49.17x (varargs) |
| luajit-jit-off | fione | 6850.000 | 20.64x | 144.13x (calls_2arg) |
| lua54 | native | 423.500 | - | - |
| lua54 | googi | 8069.000 | 13.83x | 59.60x (recursion_fib) |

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

