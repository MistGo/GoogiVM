# GoogiVM unified benchmark report

Generated 2026-11-29 20:17. Times in milliseconds; lower is better.
`X/Native` is the ratio of medians (1.00x = parity).

## Summary

| Run | Engine | Total ms | Geomean ratio | Worst ratio |
|---|---|---:|---:|---:|
| luajit-jit-on | Native (LuaJIT 2.1.1720049189) | 101.102 | - | - |
| luajit-jit-on | GoogiVM | 1744.250 | 25.01x | 1066.67x (metatable_add) |
| luajit-jit-on | FiOne | 3917.500 | 40.17x | 1530.00x (calls_2arg) |
| luajit-jit-off | Native (LuaJIT 2.1.1720049189) | 245.500 | - | - |
| luajit-jit-off | GoogiVM | 4683.000 | 15.79x | 44.29x (varargs) |
| luajit-jit-off | FiOne | 6480.000 | 19.22x | 131.38x (calls_2arg) |
| lua54 | Native (Lua 5.4) | 409.500 | - | - |
| lua54 | GoogiVM | 7193.000 | 13.90x | 46.80x (recursion_fib) |

## luajit-jit-on

Host: **LuaJIT 2.1.1720049189**  JIT: **true**

| Workload | Category | Native (LuaJIT 2.1.1720049189) ms | GoogiVM ms | FiOne ms | GoogiVM/Native | FiOne/Native |
|---|---|---:|---:|---:|---:|---:|
| arith_int | integer arithmetic | 16.000 | 48.000 | 87.000 | 3.00x | 5.44x |
| arith_float | float math | 4.250 | 104.000 | 151.000 | 24.47x | 35.53x |
| nbody_lite | float arrays | 0.813 | 45.000 | 65.000 | 55.38x | 80.00x |
| memory_array | memory load/store | 4.500 | 52.000 | 63.000 | 11.56x | 14.00x |
| branchy_collatz | branchy control flow | 3.000 | 56.000 | 71.000 | 18.67x | 23.67x |
| calls_2arg | function calls | 0.500 | 23.000 | 765.000 | 46.00x | 1530.00x |
| calls_method | OOP / methods | 0.141 | 54.000 | 203.000 | 384.00x | 1443.56x |
| recursion_fib | recursion | 0.375 | 27.000 | 126.000 | 72.00x | 336.00x |
| tail_recursion | tail calls | 0.500 | 107.000 | n/a | 214.00x | n/a |
| closures_upvalue | closures / upvalues | 3.000 | 51.000 | 99.000 | 17.00x | 33.00x |
| table_construct | table constructors | 0.313 | 68.000 | 71.000 | 217.60x | 227.20x |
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

Worst five Googi/Native ratios:

| Workload | Ratio |
|---|---:|
| metatable_add | 1066.67x |
| calls_method | 384.00x |
| table_construct | 217.60x |
| tail_recursion | 214.00x |
| varargs | 109.87x |

## luajit-jit-off

Host: **LuaJIT 2.1.1720049189**  JIT: **false**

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
| tail_recursion | tail calls | 11.000 | 412.000 | n/a | 37.45x | n/a |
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

Worst five Googi/Native ratios:

| Workload | Ratio |
|---|---:|
| varargs | 44.29x |
| recursion_fib | 41.14x |
| tail_recursion | 37.45x |
| arith_float | 27.29x |
| nbody_lite | 26.57x |

## lua54

Host: **Lua 5.4**  JIT: **false**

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

Worst five Googi/Native ratios:

| Workload | Ratio |
|---|---:|
| recursion_fib | 46.80x |
| tail_recursion | 43.67x |
| varargs | 31.78x |
| sort_comparator | 28.18x |
| quicksort | 26.61x |

