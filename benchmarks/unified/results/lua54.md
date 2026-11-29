# Unified benchmark — lua54

- Host: **Lua 5.4**
- JIT: **not available**
- Samples: 5 (median), warm-up: 2
- Times: execution in milliseconds, compile in microseconds
- OS: Windows_NT  Arch: AMD64
- Date: 2026-11-29 19:35

| Workload | Category | Native (Lua 5.4) ms | GoogiVM ms | GoogiVM/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 18.000 | 709.000 | 39.39x |
| arith_float | float math | 27.000 | 1462.000 | 54.15x |
| nbody_lite | float arrays | 11.000 | 421.000 | 38.27x |
| memory_array | memory load/store | 20.000 | 239.000 | 11.95x |
| branchy_collatz | branchy control flow | 20.000 | 303.000 | 15.15x |
| calls_2arg | function calls | 18.000 | 103.000 | 5.72x |
| calls_method | OOP / methods | 21.000 | 302.000 | 14.38x |
| recursion_fib | recursion | 2.750 | 131.000 | 47.64x |
| tail_recursion | tail calls | 17.000 | 719.000 | 42.29x |
| closures_upvalue | closures / upvalues | 11.000 | 145.000 | 13.18x |
| table_construct | table constructors | 34.000 | 350.000 | 10.29x |
| table_hash | hash tables | 26.000 | 75.000 | 2.88x |
| ipairs_loop | ipairs | 17.000 | 165.000 | 9.71x |
| pairs_loop | pairs / next | 8.000 | 70.000 | 8.75x |
| string_concat | string building | 9.000 | 41.000 | 4.56x |
| string_ops | string library | 11.000 | 38.000 | 3.45x |
| metatable_add | metatables | 7.000 | 166.000 | 23.71x |
| varargs | varargs | 40.000 | 1364.000 | 34.10x |
| sort_comparator | table.sort | 12.000 | 771.000 | 64.25x |
| sieve | sieve | 7.000 | 195.000 | 27.86x |
| matmul | matrix multiply | 4.000 | 104.000 | 26.00x |
| quicksort | recursive sort | 19.000 | 538.000 | 28.32x |
| json_encode | string serialisation | 6.000 | 36.000 | 6.00x |
| binary_trees | allocation | 76.000 | 1235.000 | 16.25x |

## Totals

| | | 441.750 ms | 9682.000 ms | |
| Geometric mean ratio | | | | 16.35x |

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
