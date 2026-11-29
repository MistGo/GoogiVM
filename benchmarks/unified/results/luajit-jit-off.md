# Unified benchmark — luajit-jit-off

- Host: **LuaJIT 2.1.1720049189**
- JIT: **off**
- Samples: 5 (median), warm-up: 2
- Times: execution in milliseconds, compile in microseconds
- OS: Windows_NT  Arch: AMD64
- Date: 2026-11-29 20:48

| Workload | Category | Native (LuaJIT 2.1.1720049189) ms | GoogiVM ms | FiOne ms | GoogiVM/Native | FiOne/Native |
|---|---|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 26.000 | 253.000 | 329.000 | 9.73x | 12.65x |
| arith_float | float math | 17.000 | 482.000 | 572.000 | 28.35x | 33.65x |
| nbody_lite | float arrays | 7.000 | 186.000 | 196.000 | 26.57x | 28.00x |
| memory_array | memory load/store | 12.000 | 216.000 | 210.000 | 18.00x | 17.50x |
| branchy_collatz | branchy control flow | 10.000 | 191.000 | 215.000 | 19.10x | 21.50x |
| calls_2arg | function calls | 7.000 | 108.000 | 1069.000 | 15.43x | 152.71x |
| calls_method | OOP / methods | 8.000 | 171.000 | 261.000 | 21.37x | 32.62x |
| recursion_fib | recursion | 1.750 | 80.000 | 165.000 | 45.71x | 94.29x |
| tail_recursion | tail calls | 11.000 | 438.000 | err | 39.82x | n/a |
| closures_upvalue | closures / upvalues | 3.500 | 69.000 | 110.000 | 19.71x | 31.43x |
| table_construct | table constructors | 32.000 | 147.000 | 152.000 | 4.59x | 4.75x |
| table_hash | hash tables | 7.000 | 25.000 | 29.000 | 3.57x | 4.14x |
| ipairs_loop | ipairs | 5.000 | 106.000 | 119.000 | 21.20x | 23.80x |
| pairs_loop | pairs / next | 1.750 | 44.000 | 48.000 | 25.14x | 27.43x |
| string_concat | string building | 3.000 | 18.000 | 20.000 | 6.00x | 6.67x |
| string_ops | string library | 7.000 | 23.000 | 23.000 | 3.29x | 3.29x |
| metatable_add | metatables | 2.750 | 50.000 | 54.000 | 18.18x | 19.64x |
| varargs | varargs | 18.000 | 780.000 | 908.000 | 43.33x | 50.44x |
| sort_comparator | table.sort | 12.000 | 215.000 | 261.000 | 17.92x | 21.75x |
| sieve | sieve | 4.250 | 71.000 | 77.000 | 16.71x | 18.12x |
| matmul | matrix multiply | 3.500 | 63.000 | 74.000 | 18.00x | 21.14x |
| quicksort | recursive sort | 15.000 | 289.000 | 333.000 | 19.27x | 22.20x |
| json_encode | string serialisation | 3.000 | 10.000 | 10.000 | 3.33x | 3.33x |
| binary_trees | allocation | 32.000 | 719.000 | 1468.000 | 22.47x | 45.87x |

## Totals

| | | 249.500 ms | 4754.000 ms | 6703.000 ms | | |
| Geometric mean ratio | | | | | 15.40x | 19.59x |

## Compile time

| Workload | Native (LuaJIT 2.1.1720049189) µs | GoogiVM µs | FiOne µs |
|---|---:|---:|---:|
| arith_int | 0.0 | 0.0 | 19000.0 |
| arith_float | 0.0 | 0.0 | 20000.0 |
| nbody_lite | 0.0 | 0.0 | 18000.0 |
| memory_array | 0.0 | 0.0 | 19000.0 |
| branchy_collatz | 0.0 | 0.0 | 19000.0 |
| calls_2arg | 0.0 | 0.0 | 18000.0 |
| calls_method | 0.0 | 0.0 | 20000.0 |
| recursion_fib | 0.0 | 0.0 | 20000.0 |
| tail_recursion | 0.0 | 0.0 | 21000.0 |
| closures_upvalue | 0.0 | 0.0 | 18000.0 |
| table_construct | 0.0 | 0.0 | 19000.0 |
| table_hash | 0.0 | 0.0 | 18000.0 |
| ipairs_loop | 0.0 | 0.0 | 20000.0 |
| pairs_loop | 0.0 | 1000.0 | 19000.0 |
| string_concat | 0.0 | 0.0 | 19000.0 |
| string_ops | 0.0 | 0.0 | 19000.0 |
| metatable_add | 0.0 | 0.0 | 17000.0 |
| varargs | 0.0 | 0.0 | 19000.0 |
| sort_comparator | 0.0 | 0.0 | 21000.0 |
| sieve | 0.0 | 0.0 | 19000.0 |
| matmul | 0.0 | 0.0 | 18000.0 |
| quicksort | 0.0 | 0.0 | 18000.0 |
| json_encode | 0.0 | 0.0 | 18000.0 |
| binary_trees | 0.0 | 0.0 | 19000.0 |

## Correctness

All engines returned matching results for every workload.

**Engine errors:**

- tail_recursion / fione: run: C:\Users\Googi\AppData\Local\Temp\FiOne\source.lua:555: bad argument #3 to 'format' (number expected, got nil)
