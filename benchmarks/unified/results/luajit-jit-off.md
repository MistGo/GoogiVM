# Unified benchmark — luajit-jit-off

- Host: **LuaJIT 2.1.1720049189**
- JIT: **off**
- Samples: 5 (median), warm-up: 2
- Times: execution in milliseconds, compile in microseconds
- OS: Windows_NT  Arch: AMD64
- Date: 2026-11-29 19:34

| Workload | Category | Native (LuaJIT 2.1.1720049189) ms | GoogiVM ms | FiOne ms | GoogiVM/Native | FiOne/Native |
|---|---|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 26.000 | 513.000 | 343.000 | 19.73x | 13.19x |
| arith_float | float math | 18.000 | 1023.000 | 593.000 | 56.83x | 32.94x |
| nbody_lite | float arrays | 8.000 | 308.000 | 219.000 | 38.50x | 27.38x |
| memory_array | memory load/store | 13.000 | 186.000 | 229.000 | 14.31x | 17.62x |
| branchy_collatz | branchy control flow | 10.000 | 201.000 | 231.000 | 20.10x | 23.10x |
| calls_2arg | function calls | 8.000 | 81.000 | 1142.000 | 10.13x | 142.75x |
| calls_method | OOP / methods | 8.000 | 172.000 | 292.000 | 21.50x | 36.50x |
| recursion_fib | recursion | 1.750 | 76.000 | 179.000 | 43.43x | 102.29x |
| tail_recursion | tail calls | 11.000 | 441.000 | err | 40.09x | n/a |
| closures_upvalue | closures / upvalues | 3.500 | 74.000 | 91.000 | 21.14x | 26.00x |
| table_construct | table constructors | 13.000 | 186.000 | 162.000 | 14.31x | 12.46x |
| table_hash | hash tables | 8.000 | 38.000 | 30.000 | 4.75x | 3.75x |
| ipairs_loop | ipairs | 5.000 | 114.000 | 127.000 | 22.80x | 25.40x |
| pairs_loop | pairs / next | 1.750 | 46.000 | 53.000 | 26.29x | 30.29x |
| string_concat | string building | 3.500 | 25.000 | 25.000 | 7.14x | 7.14x |
| string_ops | string library | 7.000 | 26.000 | 24.000 | 3.71x | 3.43x |
| metatable_add | metatables | 3.000 | 85.000 | 59.000 | 28.33x | 19.67x |
| varargs | varargs | 19.000 | 820.000 | 953.000 | 43.16x | 50.16x |
| sort_comparator | table.sort | 12.000 | 406.000 | 287.000 | 33.83x | 23.92x |
| sieve | sieve | 4.250 | 142.000 | 83.000 | 33.41x | 19.53x |
| matmul | matrix multiply | 3.750 | 69.000 | 82.000 | 18.40x | 21.87x |
| quicksort | recursive sort | 15.000 | 311.000 | 378.000 | 20.73x | 25.20x |
| json_encode | string serialisation | 2.750 | 20.000 | 11.000 | 7.27x | 4.00x |
| binary_trees | allocation | 36.000 | 775.000 | 1651.000 | 21.53x | 45.86x |

## Totals

| | | 241.250 ms | 6138.000 ms | 7244.000 ms | | |
| Geometric mean ratio | | | | | 19.48x | 21.06x |

## Compile time

| Workload | Native (LuaJIT 2.1.1720049189) µs | GoogiVM µs | FiOne µs |
|---|---:|---:|---:|
| arith_int | 0.0 | 0.0 | 19000.0 |
| arith_float | 0.0 | 0.0 | 19000.0 |
| nbody_lite | 0.0 | 0.0 | 20000.0 |
| memory_array | 0.0 | 0.0 | 22000.0 |
| branchy_collatz | 0.0 | 0.0 | 19000.0 |
| calls_2arg | 0.0 | 0.0 | 19000.0 |
| calls_method | 0.0 | 0.0 | 19000.0 |
| recursion_fib | 0.0 | 0.0 | 19000.0 |
| tail_recursion | 0.0 | 0.0 | 19000.0 |
| closures_upvalue | 0.0 | 0.0 | 19000.0 |
| table_construct | 0.0 | 0.0 | 18000.0 |
| table_hash | 0.0 | 0.0 | 19000.0 |
| ipairs_loop | 0.0 | 0.0 | 19000.0 |
| pairs_loop | 0.0 | 0.0 | 19000.0 |
| string_concat | 0.0 | 0.0 | 19000.0 |
| string_ops | 0.0 | 0.0 | 18000.0 |
| metatable_add | 0.0 | 0.0 | 18000.0 |
| varargs | 0.0 | 0.0 | 19000.0 |
| sort_comparator | 0.0 | 0.0 | 19000.0 |
| sieve | 0.0 | 0.0 | 20000.0 |
| matmul | 0.0 | 0.0 | 21000.0 |
| quicksort | 0.0 | 0.0 | 19000.0 |
| json_encode | 0.0 | 0.0 | 19000.0 |
| binary_trees | 0.0 | 0.0 | 20000.0 |

## Correctness

All engines returned matching results for every workload.

**Engine errors:**

- tail_recursion / fione: run: C:\Users\Googi\AppData\Local\Temp\FiOne\source.lua:555: bad argument #3 to 'format' (number expected, got nil)
