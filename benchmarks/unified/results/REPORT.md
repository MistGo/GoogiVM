# GoogiVM unified benchmark report

Generated 2026-11-29 20:49. Times in milliseconds; lower is better.
`X/Native` is the ratio of medians (1.00x = parity).

## Summary

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | Native (LuaJIT 2.1.1720049189) | 103.340 | - | - |
| luajit-jit-on | GoogiVM | 1591.000 | 22.83x | 950.86x (metatable_add) |
| luajit-jit-on | FiOne | 4159.500 | 40.10x | 1590.00x (calls_2arg) |
| luajit-jit-off | Native (LuaJIT 2.1.1720049189) | 249.500 | - | - |
| luajit-jit-off | GoogiVM | 4754.000 | 15.40x | 45.71x (recursion_fib) |
| luajit-jit-off | FiOne | 6703.000 | 19.59x | 152.71x (calls_2arg) |
| lua54 | Native (Lua 5.4) | 409.250 | - | - |
| lua54 | GoogiVM | 7314.000 | 13.49x | 48.40x (recursion_fib) |

## luajit-jit-on

Host: **LuaJIT 2.1.1720049189**  JIT: **true**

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
| tail_recursion | tail calls | 0.500 | 99.000 | n/a | 198.00x | n/a |
| closures_upvalue | closures / upvalues | 3.000 | 45.000 | 115.000 | 15.00x | 38.33x |
| table_construct | table constructors | 0.297 | 56.000 | 83.000 | 188.63x | 279.58x |
| table_hash | hash tables | 6.000 | 11.000 | 13.000 | 1.83x | 2.17x |
| ipairs_loop | ipairs | 1.563 | 25.000 | 29.000 | 16.00x | 18.56x |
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

Worst five Googi/Native ratios:

| Workload | Ratio |
|---|---:|
| metatable_add | 950.86x |
| calls_method | 384.00x |
| tail_recursion | 198.00x |
| table_construct | 188.63x |
| varargs | 82.57x |

## luajit-jit-off

Host: **LuaJIT 2.1.1720049189**  JIT: **false**

| Workload | Category | Native (LuaJIT 2.1.1720049189) ms | GoogiVM ms | FiOne ms | GoogiVM/Native | FiOne/Native |
|---|---|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 26.000 | 253.000 | 329.000 | 9.73x | 12.65x |
| arith_float | float math | 17.000 | 482.000 | 572.000 | 28.35x | 33.65x |
| nbody_lite | float arrays | 7.000 | 186.000 | 196.000 | 26.57x | 28.00x |
| memory_array | memory load/store | 12.000 | 216.000 | 210.000 | 18.00x | 17.50x |
| branchy_collatz | branchy control flow | 10.000 | 191.000 | 215.000 | 19.10x | 21.50x |
| calls_2arg | function calls | 7.000 | 108.000 | 1069.000 | 15.43x | 152.71x |
| calls_method | OOP / methods | 8.000 | 171.000 | 261.000 | 21.38x | 32.63x |
| recursion_fib | recursion | 1.750 | 80.000 | 165.000 | 45.71x | 94.29x |
| tail_recursion | tail calls | 11.000 | 438.000 | n/a | 39.82x | n/a |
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
| binary_trees | allocation | 32.000 | 719.000 | 1468.000 | 22.47x | 45.88x |

Worst five Googi/Native ratios:

| Workload | Ratio |
|---|---:|
| recursion_fib | 45.71x |
| varargs | 43.33x |
| tail_recursion | 39.82x |
| arith_float | 28.35x |
| nbody_lite | 26.57x |

## lua54

Host: **Lua 5.4**  JIT: **false**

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
| string_concat | string building | 8.000 | 29.000 | 3.63x |
| string_ops | string library | 10.000 | 34.000 | 3.40x |
| metatable_add | metatables | 7.000 | 77.000 | 11.00x |
| varargs | varargs | 38.000 | 1249.000 | 32.87x |
| sort_comparator | table.sort | 11.000 | 311.000 | 28.27x |
| sieve | sieve | 7.000 | 97.000 | 13.86x |
| matmul | matrix multiply | 4.000 | 98.000 | 24.50x |
| quicksort | recursive sort | 18.000 | 492.000 | 27.33x |
| json_encode | string serialisation | 6.750 | 23.000 | 3.41x |
| binary_trees | allocation | 72.000 | 1144.000 | 15.89x |

Worst five Googi/Native ratios:

| Workload | Ratio |
|---|---:|
| recursion_fib | 48.40x |
| tail_recursion | 45.13x |
| varargs | 32.87x |
| sort_comparator | 28.27x |
| quicksort | 27.33x |

