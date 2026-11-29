# Unified benchmark — luajit-jit-on

- Host: **LuaJIT 2.1.1720049189**
- JIT: **on**
- Samples: 5 (median), warm-up: 2
- Times: execution in milliseconds, compile in microseconds
- OS: Windows_NT  Arch: AMD64
- Date: 2026-11-29 20:47

| Workload | Category | Native (LuaJIT 2.1.1720049189) ms | GoogiVM ms | FiOne ms | GoogiVM/Native | FiOne/Native |
|---|---|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 45.000 | 80.000 | 2.81x | 5.00x |
| arith_float | float math | 4.250 | 96.000 | 142.000 | 22.59x | 33.41x |
| nbody_lite | float arrays | 0.750 | 45.000 | 61.000 | 60.00x | 81.33x |
| memory_array | memory load/store | 5.000 | 50.000 | 62.000 | 10.00x | 12.40x |
| branchy_collatz | branchy control flow | 3.750 | 57.000 | 63.000 | 15.20x | 16.80x |
| calls_2arg | function calls | 0.500 | 20.000 | 795.000 | 40.00x | 1590.00x |
| calls_method | OOP / methods | 0.141 | 54.000 | 185.000 | 384.00x | 1315.56x |
| recursion_fib | recursion | 0.375 | 27.000 | 129.000 | 72.00x | 344.00x |
| tail_recursion | tail calls | 0.500 | 99.000 | err | 198.00x | n/a |
| closures_upvalue | closures / upvalues | 3.000 | 45.000 | 115.000 | 15.00x | 38.33x |
| table_construct | table constructors | 0.297 | 56.000 | 83.000 | 188.63x | 279.58x |
| table_hash | hash tables | 6.000 | 11.000 | 13.000 | 1.83x | 2.17x |
| ipairs_loop | ipairs | 1.562 | 25.000 | 29.000 | 16.00x | 18.56x |
| pairs_loop | pairs / next | 0.938 | 11.000 | 12.000 | 11.73x | 12.80x |
| string_concat | string building | 2.000 | 7.000 | 16.000 | 3.50x | 8.00x |
| string_ops | string library | 7.000 | 13.000 | 19.000 | 1.86x | 2.71x |
| metatable_add | metatables | 0.027 | 26.000 | 37.000 | 950.86x | 1353.14x |
| varargs | varargs | 3.500 | 289.000 | 588.000 | 82.57x | 168.00x |
| sort_comparator | table.sort | 12.000 | 188.000 | 222.000 | 15.67x | 18.50x |
| sieve | sieve | 1.375 | 21.000 | 25.000 | 15.27x | 18.18x |
| matmul | matrix multiply | 0.375 | 15.000 | 27.000 | 40.00x | 72.00x |
| quicksort | recursive sort | 6.000 | 68.000 | 154.000 | 11.33x | 25.67x |
| json_encode | string serialisation | 1.000 | 5.000 | 4.500 | 5.00x | 4.50x |
| binary_trees | allocation | 27.000 | 318.000 | 1298.000 | 11.78x | 48.07x |

## Totals

| | | 103.340 ms | 1591.000 ms | 4159.500 ms | | |
| Geometric mean ratio | | | | | 22.83x | 40.10x |

## Compile time

| Workload | Native (LuaJIT 2.1.1720049189) µs | GoogiVM µs | FiOne µs |
|---|---:|---:|---:|
| arith_int | 0.0 | 0.0 | 18000.0 |
| arith_float | 0.0 | 1000.0 | 20000.0 |
| nbody_lite | 0.0 | 1000.0 | 19000.0 |
| memory_array | 0.0 | 0.0 | 19000.0 |
| branchy_collatz | 0.0 | 0.0 | 20000.0 |
| calls_2arg | 0.0 | 0.0 | 18000.0 |
| calls_method | 0.0 | 0.0 | 19000.0 |
| recursion_fib | 0.0 | 0.0 | 18000.0 |
| tail_recursion | 0.0 | 1000.0 | 18000.0 |
| closures_upvalue | 0.0 | 0.0 | 18000.0 |
| table_construct | 0.0 | 0.0 | 18000.0 |
| table_hash | 0.0 | 0.0 | 18000.0 |
| ipairs_loop | 0.0 | 1000.0 | 18000.0 |
| pairs_loop | 0.0 | 1000.0 | 19000.0 |
| string_concat | 0.0 | 0.0 | 19000.0 |
| string_ops | 0.0 | 0.0 | 17000.0 |
| metatable_add | 0.0 | 0.0 | 18000.0 |
| varargs | 0.0 | 1000.0 | 18000.0 |
| sort_comparator | 0.0 | 1000.0 | 19000.0 |
| sieve | 0.0 | 1000.0 | 19000.0 |
| matmul | 0.0 | 1000.0 | 19000.0 |
| quicksort | 0.0 | 1000.0 | 19000.0 |
| json_encode | 0.0 | 0.0 | 19000.0 |
| binary_trees | 0.0 | 1000.0 | 19000.0 |

## Correctness

All engines returned matching results for every workload.

**Engine errors:**

- tail_recursion / fione: run: C:\Users\Googi\AppData\Local\Temp\FiOne\source.lua:555: bad argument #3 to 'format' (number expected, got nil)
