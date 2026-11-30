# bench50: three engines, JIT off

Same guest script (`benchmarks/ingame/bench50_scrapcomputers.lua`), SAMPLES = 2,
timed after warm-up (compilation excluded). Lower is better; **bold** is the
fastest engine for that case.

| # | Case | GoogiVM | SComputers (FiOne) | ScrapComputers | SC/GVM | SComp/GVM |
|---:|---|---:|---:|---:|---:|---:|
| 1 | loop_sum_100k | 7.250 | 9.250 | **7.000** | 0.97x | 1.28x |
| 2 | loop_sum_1m | 74.000 | 96.000 | **72.000** | 0.97x | 1.30x |
| 3 | loop_add_const_1m | 75.000 | 92.000 | **72.000** | 0.96x | 1.23x |
| 4 | loop_sub_1m | **78.000** | 96.000 | 79.000 | 1.01x | 1.23x |
| 5 | loop_mul_100k | **7.500** | 9.500 | 8.500 | 1.13x | 1.27x |
| 6 | loop_mod_100k | **10.000** | 12.000 | 14.000 | 1.40x | 1.20x |
| 7 | nested_loop_100x100 | **0.750** | 0.937 | **0.750** | 1.00x | 1.25x |
| 8 | while_sum_100k | 14.000 | **13.000** | 17.000 | 1.21x | 0.93x |
| 9 | repeat_sum_100k | 16.000 | **12.000** | 14.000 | 0.88x | 0.75x |
| 10 | loop_break_100k | 8.250 | **7.000** | 7.500 | 0.91x | 0.85x |
| 11 | branch_if_1m | **161.000** | 188.000 | 235.000 | 1.46x | 1.17x |
| 12 | branch_and_or_100k | 35.000 | **23.000** | 29.000 | 0.83x | 0.66x |
| 13 | branch_mod3_100k | **19.000** | 25.000 | 34.000 | 1.79x | 1.32x |
| 14 | branch_nested_100k | **19.000** | 23.000 | 31.000 | 1.63x | 1.21x |
| 15 | calls_simple_1m | **75.000** | 1337.000 | 1942.000 | 25.89x | 17.83x |
| 16 | calls_twoarg_1m | **75.000** | 1449.000 | 2058.000 | 27.44x | 19.32x |
| 17 | calls_threearg_500k | **85.000** | 811.000 | 1052.000 | 12.38x | 9.54x |
| 18 | recursion_fib_20 | **11.000** | 37.000 | 40.000 | 3.64x | 3.36x |
| 19 | recursion_fact_10 | **0.006** | 0.027 | 0.019 | 3.17x | 4.50x |
| 20 | mutual_recursion_1000 | **0.328** | 0.500 | 1.625 | 4.95x | 1.52x |
| 21 | tail_recursion_1000 | **0.391** | 1.500 | 1.812 | 4.63x | 3.84x |
| 22 | closures_create_100k | 56.000 | **42.000** | 83.000 | 1.48x | 0.75x |
| 23 | closure_upvalue_1m | **234.000** | 1551.000 | 1782.000 | 7.62x | 6.63x |
| 24 | closure_factory_100k | **165.000** | 349.000 | 445.000 | 2.70x | 2.12x |
| 25 | closure_loop_capture_100k | **65.000** | 72.000 | 101.000 | 1.55x | 1.11x |
| 26 | table_write_200k | **18.000** | 21.000 | 20.000 | 1.11x | 1.17x |
| 27 | table_read_200k | **35.000** | 51.000 | 42.000 | 1.20x | 1.46x |
| 28 | table_mixed_100k | **14.000** | 17.000 | 16.000 | 1.14x | 1.21x |
| 29 | table_string_keys_50k | **5.750** | 7.500 | 7.500 | 1.30x | 1.30x |
| 30 | table_constructor_100k | 42.000 | **40.000** | 50.000 | 1.19x | 0.95x |
| 31 | table_nested_50k | **17.000** | 18.000 | 20.000 | 1.18x | 1.06x |
| 32 | ipairs_100k | **21.000** | 24.000 | 31.000 | 1.48x | 1.14x |
| 33 | pairs_20k | **4.250** | 6.250 | 6.000 | 1.41x | 1.47x |
| 34 | generic_next_100k | **35.000** | 78.000 | 62.000 | 1.77x | 2.23x |
| 35 | generic_ipairs_50k | **11.000** | **11.000** | 14.000 | 1.27x | 1.00x |
| 36 | string_concat_10k | 13.000 | **6.000** | 14.000 | 1.08x | 0.46x |
| 37 | string_sub_50k | **15.000** | 19.000 | 24.000 | 1.60x | 1.27x |
| 38 | string_byte_100k | **25.000** | 30.000 | 36.000 | 1.44x | 1.20x |
| 39 | string_format_50k | **17.000** | 29.000 | 28.000 | 1.65x | 1.71x |
| 40 | string_gsub_10k | **3.750** | 6.250 | 6.250 | 1.67x | 1.67x |
| 41 | math_sqrt_100k | **25.000** | 80.000 | 33.000 | 1.32x | 3.20x |
| 42 | math_sin_100k | **26.000** | 31.000 | 36.000 | 1.38x | 1.19x |
| 43 | math_floor_100k | **28.000** | 32.000 | 39.000 | 1.39x | 1.14x |
| 44 | varargs_count_100k | **110.000** | 162.000 | 234.000 | 2.13x | 1.47x |
| 45 | varargs_sum_100k | **99.000** | 107.000 | 216.000 | 2.18x | 1.08x |
| 46 | multiret_100k | **83.000** | 117.000 | 213.000 | 2.57x | 1.41x |
| 47 | multi_assign_100k | 17.000 | 19.000 | **16.000** | 0.94x | 1.12x |
| 48 | method_call_100k | **76.000** | 129.000 | 205.000 | 2.70x | 1.70x |
| 49 | metatable_add_100k | **75.000** | 103.000 | 175.000 | 2.33x | 1.37x |
| 50 | prime_count_10k | **19.000** | 25.000 | 32.000 | 1.68x | 1.32x |
| | **total** | **2126.225** | **7425.714** | **9702.956** | **4.56x** | **3.49x** |

Fastest engine by case: GoogiVM 39, SComputers 7, ScrapComputers 4 (pairwise
ties count for the first engine listed).

Times are milliseconds. Ratios above 1 mean the other engine is slower.
Runs happened minutes apart, so ratios carry roughly 10% drift.
