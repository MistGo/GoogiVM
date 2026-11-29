# Unified benchmark — lua54

- Host: **Lua 5.4**
- JIT: **not available**
- Samples: 5 (median), warm-up: 2
- Times: execution in milliseconds, compile in microseconds
- OS: Windows_NT  Arch: AMD64
- Date: 2026-11-29 20:49

| Workload | Category | Native (Lua 5.4) ms | GoogiVM ms | GoogiVM/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 340.000 | 21.25x |
| arith_float | float math | 25.000 | 669.000 | 26.76x |
| nbody_lite | float arrays | 10.000 | 265.000 | 26.50x |
| memory_array | memory load/store | 19.000 | 332.000 | 17.47x |
| branchy_collatz | branchy control flow | 19.000 | 286.000 | 15.05x |
| calls_2arg | function calls | 16.000 | 161.000 | 10.06x |
| calls_method | OOP / methods | 19.000 | 277.000 | 14.58x |
| recursion_fib | recursion | 2.500 | 121.000 | 48.40x |
| tail_recursion | tail calls | 15.000 | 677.000 | 45.13x |
| closures_upvalue | closures / upvalues | 12.000 | 114.000 | 9.50x |
| table_construct | table constructors | 33.000 | 255.000 | 7.73x |
| table_hash | hash tables | 19.000 | 45.000 | 2.37x |
| ipairs_loop | ipairs | 15.000 | 153.000 | 10.20x |
| pairs_loop | pairs / next | 7.000 | 65.000 | 9.29x |
| string_concat | string building | 8.000 | 29.000 | 3.62x |
| string_ops | string library | 10.000 | 34.000 | 3.40x |
| metatable_add | metatables | 7.000 | 77.000 | 11.00x |
| varargs | varargs | 38.000 | 1249.000 | 32.87x |
| sort_comparator | table.sort | 11.000 | 311.000 | 28.27x |
| sieve | sieve | 7.000 | 97.000 | 13.86x |
| matmul | matrix multiply | 4.000 | 98.000 | 24.50x |
| quicksort | recursive sort | 18.000 | 492.000 | 27.33x |
| json_encode | string serialisation | 6.750 | 23.000 | 3.41x |
| binary_trees | allocation | 72.000 | 1144.000 | 15.89x |

## Totals

| | | 409.250 ms | 7314.000 ms | |
| Geometric mean ratio | | | | 13.49x |

## Compile time

| Workload | Native (Lua 5.4) µs | GoogiVM µs |
|---|---:|---:|
| arith_int | 0.0 | 0.0 |
| arith_float | 0.0 | 0.0 |
| nbody_lite | 0.0 | 1000.0 |
| memory_array | 0.0 | 0.0 |
| branchy_collatz | 0.0 | 0.0 |
| calls_2arg | 0.0 | 0.0 |
| calls_method | 0.0 | 0.0 |
| recursion_fib | 0.0 | 0.0 |
| tail_recursion | 0.0 | 0.0 |
| closures_upvalue | 0.0 | 0.0 |
| table_construct | 0.0 | 0.0 |
| table_hash | 0.0 | 0.0 |
| ipairs_loop | 0.0 | 0.0 |
| pairs_loop | 0.0 | 0.0 |
| string_concat | 0.0 | 0.0 |
| string_ops | 0.0 | 0.0 |
| metatable_add | 0.0 | 0.0 |
| varargs | 0.0 | 0.0 |
| sort_comparator | 0.0 | 0.0 |
| sieve | 0.0 | 0.0 |
| matmul | 0.0 | 0.0 |
| quicksort | 0.0 | 0.0 |
| json_encode | 0.0 | 0.0 |
| binary_trees | 0.0 | 0.0 |

## Correctness

All engines returned matching results for every workload.

_FiOne needs the bit library; run it under LuaJIT; competitor column skipped._
