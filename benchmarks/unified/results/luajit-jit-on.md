# Unified benchmark — luajit-jit-on

- Host: **LuaJIT 2.1.1720049189**
- JIT: **on**
- Samples: 5 (median), warm-up: 2
- Times: execution in milliseconds, compile in microseconds
- OS: Windows_NT  Arch: AMD64
- Date: 2026-11-29 20:14

| Workload | Category | Native (LuaJIT 2.1.1720049189) ms | GoogiVM ms | FiOne ms | GoogiVM/Native | FiOne/Native |
|---|---|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 48.000 | 87.000 | 3.00x | 5.44x |
| arith_float | float math | 4.250 | 104.000 | 151.000 | 24.47x | 35.53x |
| nbody_lite | float arrays | 0.812 | 45.000 | 65.000 | 55.38x | 80.00x |
| memory_array | memory load/store | 4.500 | 52.000 | 63.000 | 11.56x | 14.00x |
| branchy_collatz | branchy control flow | 3.000 | 56.000 | 71.000 | 18.67x | 23.67x |
| calls_2arg | function calls | 0.500 | 23.000 | 765.000 | 46.00x | 1530.00x |
| calls_method | OOP / methods | 0.141 | 54.000 | 203.000 | 384.00x | 1443.56x |
| recursion_fib | recursion | 0.375 | 27.000 | 126.000 | 72.00x | 336.00x |
| tail_recursion | tail calls | 0.500 | 107.000 | err | 214.00x | n/a |
| closures_upvalue | closures / upvalues | 3.000 | 51.000 | 99.000 | 17.00x | 33.00x |
| table_construct | table constructors | 0.312 | 68.000 | 71.000 | 217.60x | 227.20x |
| table_hash | hash tables | 5.750 | 15.000 | 14.000 | 2.61x | 2.43x |
| ipairs_loop | ipairs | 1.563 | 27.000 | 29.000 | 17.28x | 18.56x |
| pairs_loop | pairs / next | 0.875 | 11.000 | 13.000 | 12.57x | 14.86x |
| string_concat | string building | 2.000 | 8.000 | 12.000 | 4.00x | 6.00x |
| string_ops | string library | 6.000 | 12.000 | 18.000 | 2.00x | 3.00x |
| metatable_add | metatables | 0.023 | 25.000 | 32.000 | 1066.67x | 1365.33x |
| varargs | varargs | 3.750 | 412.000 | 530.000 | 109.87x | 141.33x |
| sort_comparator | table.sort | 12.000 | 193.000 | 212.000 | 16.08x | 17.67x |
| sieve | sieve | 1.375 | 22.000 | 24.000 | 16.00x | 17.45x |
| matmul | matrix multiply | 0.375 | 17.000 | 29.000 | 45.33x | 77.33x |
| quicksort | recursive sort | 6.000 | 69.000 | 154.000 | 11.50x | 25.67x |
| json_encode | string serialisation | 1.000 | 5.250 | 4.500 | 5.25x | 4.50x |
| binary_trees | allocation | 27.000 | 293.000 | 1145.000 | 10.85x | 42.41x |

## Totals

| | | 101.102 ms | 1744.250 ms | 3917.500 ms | | |
| Geometric mean ratio | | | | | 25.01x | 40.17x |

## Compile time

| Workload | Native (LuaJIT 2.1.1720049189) µs | GoogiVM µs | FiOne µs |
|---|---:|---:|---:|
| arith_int | 0.0 | 0.0 | 19000.0 |
| arith_float | 0.0 | 0.0 | 18000.0 |
| nbody_lite | 0.0 | 2000.0 | 19000.0 |
| memory_array | 0.0 | 0.0 | 19000.0 |
| branchy_collatz | 0.0 | 0.0 | 19000.0 |
| calls_2arg | 0.0 | 0.0 | 20000.0 |
| calls_method | 0.0 | 0.0 | 20000.0 |
| recursion_fib | 0.0 | 1000.0 | 18000.0 |
| tail_recursion | 0.0 | 1000.0 | 18000.0 |
| closures_upvalue | 0.0 | 0.0 | 19000.0 |
| table_construct | 0.0 | 0.0 | 19000.0 |
| table_hash | 0.0 | 0.0 | 18000.0 |
| ipairs_loop | 0.0 | 0.0 | 20000.0 |
| pairs_loop | 0.0 | 0.0 | 18000.0 |
| string_concat | 0.0 | 0.0 | 18000.0 |
| string_ops | 0.0 | 0.0 | 18000.0 |
| metatable_add | 0.0 | 1000.0 | 18000.0 |
| varargs | 0.0 | 0.0 | 20000.0 |
| sort_comparator | 0.0 | 0.0 | 18000.0 |
| sieve | 0.0 | 1000.0 | 18000.0 |
| matmul | 0.0 | 1000.0 | 18000.0 |
| quicksort | 0.0 | 2000.0 | 18000.0 |
| json_encode | 0.0 | 0.0 | 18000.0 |
| binary_trees | 0.0 | 1000.0 | 18000.0 |

## Correctness

All engines returned matching results for every workload.

**Engine errors:**

- tail_recursion / fione: run: C:\Users\Googi\AppData\Local\Temp\FiOne\source.lua:555: bad argument #3 to 'format' (number expected, got nil)
