# Unified benchmark — luajit-jit-on

- Host: **LuaJIT 2.1.1720049189**
- JIT: **on**
- Samples: 5 (median), warm-up: 2
- Times: execution in milliseconds, compile in microseconds
- OS: Windows_NT  Arch: AMD64
- Date: 2026-11-29 19:32

| Workload | Category | Native (LuaJIT 2.1.1720049189) ms | GoogiVM ms | FiOne ms | GoogiVM/Native | FiOne/Native |
|---|---|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 117.000 | 84.000 | 7.31x | 5.25x |
| arith_float | float math | 4.000 | 252.000 | 158.000 | 63.00x | 39.50x |
| nbody_lite | float arrays | 0.812 | 91.000 | 66.000 | 112.00x | 81.23x |
| memory_array | memory load/store | 5.000 | 44.000 | 64.000 | 8.80x | 12.80x |
| branchy_collatz | branchy control flow | 3.000 | 65.000 | 70.000 | 21.67x | 23.33x |
| calls_2arg | function calls | 0.500 | 17.000 | 780.000 | 34.00x | 1560.00x |
| calls_method | OOP / methods | 0.156 | 96.000 | 197.000 | 614.40x | 1260.80x |
| recursion_fib | recursion | 0.375 | 42.000 | 133.000 | 112.00x | 354.67x |
| tail_recursion | tail calls | 0.500 | 232.000 | err | 464.00x | n/a |
| closures_upvalue | closures / upvalues | 3.250 | 56.000 | 70.000 | 17.23x | 21.54x |
| table_construct | table constructors | 0.312 | 86.000 | 84.000 | 275.20x | 268.80x |
| table_hash | hash tables | 5.000 | 18.000 | 14.000 | 3.60x | 2.80x |
| ipairs_loop | ipairs | 1.687 | 32.000 | 62.000 | 18.96x | 36.74x |
| pairs_loop | pairs / next | 0.750 | 14.000 | 25.000 | 18.67x | 33.33x |
| string_concat | string building | 2.250 | 15.000 | 17.000 | 6.67x | 7.56x |
| string_ops | string library | 6.000 | 19.000 | 19.000 | 3.17x | 3.17x |
| metatable_add | metatables | 0.027 | 67.000 | 39.000 | 2450.29x | 1426.29x |
| varargs | varargs | 3.750 | 495.000 | 599.000 | 132.00x | 159.73x |
| sort_comparator | table.sort | 12.000 | 415.000 | 241.000 | 34.58x | 20.08x |
| sieve | sieve | 1.250 | 42.000 | 31.000 | 33.60x | 24.80x |
| matmul | matrix multiply | 0.437 | 17.000 | 32.000 | 38.86x | 73.14x |
| quicksort | recursive sort | 7.000 | 92.000 | 164.000 | 13.14x | 23.43x |
| json_encode | string serialisation | 1.062 | 9.000 | 5.000 | 8.47x | 4.71x |
| binary_trees | allocation | 28.000 | 485.000 | 1318.000 | 17.32x | 47.07x |

## Totals

| | | 103.121 ms | 2818.000 ms | 4272.000 ms | | |
| Geometric mean ratio | | | | | 36.81x | 44.25x |

## Compile time

| Workload | Native (LuaJIT 2.1.1720049189) µs | GoogiVM µs | FiOne µs |
|---|---:|---:|---:|
| arith_int | 0.0 | 0.0 | 19000.0 |
| arith_float | 0.0 | 1000.0 | 20000.0 |
| nbody_lite | 0.0 | 1000.0 | 20000.0 |
| memory_array | 0.0 | 0.0 | 18000.0 |
| branchy_collatz | 0.0 | 0.0 | 18000.0 |
| calls_2arg | 0.0 | 0.0 | 19000.0 |
| calls_method | 0.0 | 1000.0 | 20000.0 |
| recursion_fib | 0.0 | 0.0 | 19000.0 |
| tail_recursion | 0.0 | 1000.0 | 20000.0 |
| closures_upvalue | 0.0 | 0.0 | 18000.0 |
| table_construct | 0.0 | 0.0 | 18000.0 |
| table_hash | 0.0 | 1000.0 | 19000.0 |
| ipairs_loop | 0.0 | 0.0 | 19000.0 |
| pairs_loop | 0.0 | 0.0 | 19000.0 |
| string_concat | 0.0 | 0.0 | 19000.0 |
| string_ops | 0.0 | 0.0 | 19000.0 |
| metatable_add | 0.0 | 0.0 | 19000.0 |
| varargs | 0.0 | 0.0 | 18000.0 |
| sort_comparator | 0.0 | 1000.0 | 18000.0 |
| sieve | 0.0 | 1000.0 | 20000.0 |
| matmul | 0.0 | 1000.0 | 20000.0 |
| quicksort | 0.0 | 1000.0 | 20000.0 |
| json_encode | 0.0 | 0.0 | 19000.0 |
| binary_trees | 0.0 | 1000.0 | 19000.0 |

## Correctness

All engines returned matching results for every workload.

**Engine errors:**

- tail_recursion / fione: run: C:\Users\Googi\AppData\Local\Temp\FiOne\source.lua:555: bad argument #3 to 'format' (number expected, got nil)
