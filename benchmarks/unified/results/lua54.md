# Unified benchmark — lua54

- Host: **Lua 5.4**
- JIT: **not available**
- Samples: 5 (median), warm-up: 2
- Times: execution in milliseconds, compile in microseconds
- OS: Windows_NT  Arch: AMD64
- Date: 2026-11-29 20:17

| Workload | Category | Native (Lua 5.4) ms | GoogiVM ms | GoogiVM/Native |
|---|---|---:|---:|---:|
| arith_int | integer arithmetic | 17.000 | 334.000 | 19.65x |
| arith_float | float math | 25.000 | 665.000 | 26.60x |
| nbody_lite | float arrays | 10.000 | 264.000 | 26.40x |
| memory_array | memory load/store | 19.000 | 297.000 | 15.63x |
| branchy_collatz | branchy control flow | 19.000 | 281.000 | 14.79x |
| calls_2arg | function calls | 17.000 | 156.000 | 9.18x |
| calls_method | OOP / methods | 18.000 | 276.000 | 15.33x |
| recursion_fib | recursion | 2.500 | 117.000 | 46.80x |
| tail_recursion | tail calls | 15.000 | 655.000 | 43.67x |
| closures_upvalue | closures / upvalues | 10.000 | 123.000 | 12.30x |
| table_construct | table constructors | 33.000 | 307.000 | 9.30x |
| table_hash | hash tables | 17.000 | 55.000 | 3.24x |
| ipairs_loop | ipairs | 15.000 | 151.000 | 10.07x |
| pairs_loop | pairs / next | 7.000 | 65.000 | 9.29x |
| string_concat | string building | 8.000 | 36.000 | 4.50x |
| string_ops | string library | 10.000 | 34.000 | 3.40x |
| metatable_add | metatables | 6.000 | 75.000 | 12.50x |
| varargs | varargs | 37.000 | 1176.000 | 31.78x |
| sort_comparator | table.sort | 11.000 | 310.000 | 28.18x |
| sieve | sieve | 6.000 | 95.000 | 15.83x |
| matmul | matrix multiply | 4.000 | 94.000 | 23.50x |
| quicksort | recursive sort | 18.000 | 479.000 | 26.61x |
| json_encode | string serialisation | 6.000 | 21.000 | 3.50x |
| binary_trees | allocation | 79.000 | 1127.000 | 14.27x |

## Totals

| | | 409.500 ms | 7193.000 ms | |
| Geometric mean ratio | | | | 13.90x |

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
