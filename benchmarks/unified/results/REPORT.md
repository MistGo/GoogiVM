# GoogiVM unified benchmark report

Generated 2026-11-29 19:35. Times in milliseconds; lower is better.
`X/Native` is the ratio of medians (1.00x = parity).

## Summary

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | Native (LuaJIT 2.1.1720049189) | 103.121 | - | - |
| luajit-jit-on | GoogiVM | 2818.000 | 36.81x | 2450.29x (metatable_add) |
| luajit-jit-on | FiOne | 4272.000 | 44.25x | 1560.00x (calls_2arg) |
| luajit-jit-off | Native (LuaJIT 2.1.1720049189) | 241.250 | - | - |
| luajit-jit-off | GoogiVM | 6138.000 | 19.48x | 56.83x (arith_float) |
| luajit-jit-off | FiOne | 7244.000 | 21.06x | 142.75x (calls_2arg) |
| lua54 | Native (Lua 5.4) | 441.750 | - | - |
| lua54 | GoogiVM | 9682.000 | 16.35x | 64.25x (sort_comparator) |

## luajit-jit-on

Host: **LuaJIT 2.1.1720049189**  JIT: **true**

| Workload | Category | Native (LuaJIT 2.1.1720049189) ms | GoogiVM ms | FiOne ms | GoogiVM/Native | FiOne/Native |
|---|---|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 117.000 | 84.000 | 7.31x | 5.25x |
| arith_float | float math | 4.000 | 252.000 | 158.000 | 63.00x | 39.50x |
| nbody_lite | float arrays | 0.813 | 91.000 | 66.000 | 112.00x | 81.23x |
| memory_array | memory load/store | 5.000 | 44.000 | 64.000 | 8.80x | 12.80x |
| branchy_collatz | branchy control flow | 3.000 | 65.000 | 70.000 | 21.67x | 23.33x |
| calls_2arg | function calls | 0.500 | 17.000 | 780.000 | 34.00x | 1560.00x |
| calls_method | OOP / methods | 0.156 | 96.000 | 197.000 | 614.40x | 1260.80x |
| recursion_fib | recursion | 0.375 | 42.000 | 133.000 | 112.00x | 354.67x |
| tail_recursion | tail calls | 0.500 | 232.000 | n/a | 464.00x | n/a |
| closures_upvalue | closures / upvalues | 3.250 | 56.000 | 70.000 | 17.23x | 21.54x |
| table_construct | table constructors | 0.313 | 86.000 | 84.000 | 275.20x | 268.80x |
| table_hash | hash tables | 5.000 | 18.000 | 14.000 | 3.60x | 2.80x |
| ipairs_loop | ipairs | 1.688 | 32.000 | 62.000 | 18.96x | 36.74x |
| pairs_loop | pairs / next | 0.750 | 14.000 | 25.000 | 18.67x | 33.33x |
| string_concat | string building | 2.250 | 15.000 | 17.000 | 6.67x | 7.56x |
| string_ops | string library | 6.000 | 19.000 | 19.000 | 3.17x | 3.17x |
| metatable_add | metatables | 0.027 | 67.000 | 39.000 | 2450.29x | 1426.29x |
| varargs | varargs | 3.750 | 495.000 | 599.000 | 132.00x | 159.73x |
| sort_comparator | table.sort | 12.000 | 415.000 | 241.000 | 34.58x | 20.08x |
| sieve | sieve | 1.250 | 42.000 | 31.000 | 33.60x | 24.80x |
| matmul | matrix multiply | 0.438 | 17.000 | 32.000 | 38.86x | 73.14x |
| quicksort | recursive sort | 7.000 | 92.000 | 164.000 | 13.14x | 23.43x |
| json_encode | string serialisation | 1.063 | 9.000 | 5.000 | 8.47x | 4.71x |
| binary_trees | allocation | 28.000 | 485.000 | 1318.000 | 17.32x | 47.07x |

Worst five Googi/Native ratios:

| Workload | Ratio |
|---|---:|
| metatable_add | 2450.29x |
| calls_method | 614.40x |
| tail_recursion | 464.00x |
| table_construct | 275.20x |
| varargs | 132.00x |

## luajit-jit-off

Host: **LuaJIT 2.1.1720049189**  JIT: **false**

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
| tail_recursion | tail calls | 11.000 | 441.000 | n/a | 40.09x | n/a |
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

Worst five Googi/Native ratios:

| Workload | Ratio |
|---|---:|
| arith_float | 56.83x |
| recursion_fib | 43.43x |
| varargs | 43.16x |
| tail_recursion | 40.09x |
| nbody_lite | 38.50x |

## lua54

Host: **Lua 5.4**  JIT: **false**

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

Worst five Googi/Native ratios:

| Workload | Ratio |
|---|---:|
| sort_comparator | 64.25x |
| arith_float | 54.15x |
| recursion_fib | 47.64x |
| tail_recursion | 42.29x |
| arith_int | 39.39x |

