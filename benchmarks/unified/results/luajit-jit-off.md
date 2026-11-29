# Unified benchmark — luajit-jit-off

- Host: **LuaJIT 2.1.1720049189**
- JIT: **off**
- Samples: 5 (median), warm-up: 2
- Times: execution in milliseconds, compile in microseconds
- OS: Windows_NT  Arch: AMD64
- Date: 2026-11-29 20:16

| Workload | Category | Native (LuaJIT 2.1.1720049189) ms | GoogiVM ms | FiOne ms | GoogiVM/Native | FiOne/Native |
|---|---|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 26.000 | 240.000 | 309.000 | 9.23x | 11.88x |
| arith_float | float math | 17.000 | 464.000 | 546.000 | 27.29x | 32.12x |
| nbody_lite | float arrays | 7.000 | 186.000 | 192.000 | 26.57x | 27.43x |
| memory_array | memory load/store | 12.000 | 221.000 | 206.000 | 18.42x | 17.17x |
| branchy_collatz | branchy control flow | 10.000 | 187.000 | 211.000 | 18.70x | 21.10x |
| calls_2arg | function calls | 8.000 | 105.000 | 1051.000 | 13.13x | 131.38x |
| calls_method | OOP / methods | 9.000 | 161.000 | 248.000 | 17.89x | 27.56x |
| recursion_fib | recursion | 1.750 | 72.000 | 161.000 | 41.14x | 92.00x |
| tail_recursion | tail calls | 11.000 | 412.000 | err | 37.45x | n/a |
| closures_upvalue | closures / upvalues | 3.250 | 65.000 | 106.000 | 20.00x | 32.62x |
| table_construct | table constructors | 29.000 | 168.000 | 150.000 | 5.79x | 5.17x |
| table_hash | hash tables | 7.000 | 35.000 | 28.000 | 5.00x | 4.00x |
| ipairs_loop | ipairs | 5.000 | 107.000 | 116.000 | 21.40x | 23.20x |
| pairs_loop | pairs / next | 1.750 | 44.000 | 48.000 | 25.14x | 27.43x |
| string_concat | string building | 2.750 | 23.000 | 19.000 | 8.36x | 6.91x |
| string_ops | string library | 7.000 | 23.000 | 22.000 | 3.29x | 3.14x |
| metatable_add | metatables | 2.750 | 50.000 | 52.000 | 18.18x | 18.91x |
| varargs | varargs | 17.000 | 753.000 | 844.000 | 44.29x | 49.65x |
| sort_comparator | table.sort | 12.000 | 216.000 | 259.000 | 18.00x | 21.58x |
| sieve | sieve | 4.250 | 71.000 | 77.000 | 16.71x | 18.12x |
| matmul | matrix multiply | 3.500 | 63.000 | 73.000 | 18.00x | 20.86x |
| quicksort | recursive sort | 14.000 | 287.000 | 326.000 | 20.50x | 23.29x |
| json_encode | string serialisation | 2.500 | 10.000 | 9.000 | 4.00x | 3.60x |
| binary_trees | allocation | 32.000 | 720.000 | 1427.000 | 22.50x | 44.59x |

## Totals

| | | 245.500 ms | 4683.000 ms | 6480.000 ms | | |
| Geometric mean ratio | | | | | 15.79x | 19.22x |

## Compile time

| Workload | Native (LuaJIT 2.1.1720049189) µs | GoogiVM µs | FiOne µs |
|---|---:|---:|---:|
| arith_int | 0.0 | 0.0 | 19000.0 |
| arith_float | 0.0 | 0.0 | 18000.0 |
| nbody_lite | 0.0 | 0.0 | 18000.0 |
| memory_array | 0.0 | 0.0 | 19000.0 |
| branchy_collatz | 0.0 | 0.0 | 19000.0 |
| calls_2arg | 0.0 | 0.0 | 18000.0 |
| calls_method | 0.0 | 0.0 | 19000.0 |
| recursion_fib | 0.0 | 0.0 | 19000.0 |
| tail_recursion | 0.0 | 0.0 | 19000.0 |
| closures_upvalue | 0.0 | 0.0 | 19000.0 |
| table_construct | 0.0 | 0.0 | 19000.0 |
| table_hash | 0.0 | 0.0 | 17000.0 |
| ipairs_loop | 0.0 | 0.0 | 19000.0 |
| pairs_loop | 0.0 | 1000.0 | 19000.0 |
| string_concat | 0.0 | 0.0 | 19000.0 |
| string_ops | 0.0 | 0.0 | 19000.0 |
| metatable_add | 0.0 | 0.0 | 18000.0 |
| varargs | 0.0 | 0.0 | 19000.0 |
| sort_comparator | 0.0 | 0.0 | 20000.0 |
| sieve | 0.0 | 0.0 | 19000.0 |
| matmul | 0.0 | 0.0 | 18000.0 |
| quicksort | 0.0 | 0.0 | 19000.0 |
| json_encode | 0.0 | 0.0 | 18000.0 |
| binary_trees | 0.0 | 0.0 | 18000.0 |

## Correctness

All engines returned matching results for every workload.

**Engine errors:**

- tail_recursion / fione: run: C:\Users\Googi\AppData\Local\Temp\FiOne\source.lua:555: bad argument #3 to 'format' (number expected, got nil)
