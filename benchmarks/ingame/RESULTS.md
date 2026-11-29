# In-game benchmark results

Generated from `raw/real-world.txt` and `raw/50-case.txt` by `parse.lua`.

Three engines, two host-JIT modes, `SCALE=1`. Times in seconds, lower is
better. `GVM/SCVM` and `GVM/SComp` are time ratios: below 1 means GoogiVM
is faster. `!` marks a wrong result; `ERR` marks a failed or zero-length run.

`oop` (real-world) and `metatable_add_100k` (50-case) are shown but excluded
from totals, geomeans and win counts because the SComputers VM fails them.

## Real-world suite (16 workloads)

### JIT On

| Workload | GVM | SCVM | SComp | GVM/SCVM | GVM/SComp | Best |
|---|---:|---:|---:|---:|---:|---|
| nbody | 0.3370 | 0.6780 | 0.4670 | 0.50 | 0.72 | GVM |
| spectral-norm | 0.2540 | 6.4700 | 4.0870 | 0.04 | 0.06 | GVM |
| mandelbrot | 0.1750 | 0.2250 | 0.1250 | 0.78 | 1.40 | SCOMP |
| binary-trees | 0.1090 | 0.5780 | 0.4370 | 0.19 | 0.25 | GVM |
| fannkuch-redux | 0.0180 | 0.0140 | 0.0100 | 1.29 | 1.80 | SCOMP |
| pidigits | 0.0160 | 0.0110 | 0.0090 | 1.45 | 1.78 | SCOMP |
| fasta | 0.1300 | 0.2660 | 0.1240 | 0.49 | 1.05 | SCOMP |
| k-nucleotide | 0.0160 | 0.0160 | 0.0100 | 1.00 | 1.60 | SCOMP |
| sieve | 0.0840 | 0.1030 | 0.0740 | 0.82 | 1.14 | SCOMP |
| queens | 0.0040 | 0.0120 | 0.0120 | 0.33 | 0.33 | GVM |
| matmul | 0.0350 | 0.0790 | 0.0630 | 0.44 | 0.56 | GVM |
| quicksort | 0.1250 | 0.1530 | 0.1030 | 0.82 | 1.21 | SCOMP |
| wordfreq | 0.0130 | 0.0140! | 0.0090 | 0.93 | 1.44 | SCOMP |
| oop | 0.3210 | 0.7100 | ERR | 0.45 | - | GVM |
| jsonencode | 0.1960 | 0.4280 | 0.3380 | 0.46 | 0.58 | GVM |
| hanoi | 0.0440 | 0.2730 | 0.1680 | 0.16 | 0.26 | GVM |

### JIT Off

| Workload | GVM | SCVM | SComp | GVM/SCVM | GVM/SComp | Best |
|---|---:|---:|---:|---:|---:|---|
| nbody | 0.9790 | 1.2960 | 1.2610 | 0.76 | 0.78 | GVM |
| spectral-norm | 1.1240 | 8.7260 | 5.9670 | 0.13 | 0.19 | GVM |
| mandelbrot | 0.4850 | 0.5360 | 0.4500 | 0.90 | 1.08 | SCOMP |
| binary-trees | 0.2250 | 0.8060 | 0.4790 | 0.28 | 0.47 | GVM |
| fannkuch-redux | 0.0390 | 0.0340 | 0.0290 | 1.15 | 1.34 | SCOMP |
| pidigits | 0.0360 | 0.0260 | 0.0200 | 1.38 | 1.80 | SCOMP |
| fasta | 0.2350 | 0.3740 | 0.2330 | 0.63 | 1.01 | SCOMP |
| k-nucleotide | 0.0240 | 0.0260 | 0.0180 | 0.92 | 1.33 | SCOMP |
| sieve | 0.1260 | 0.1560 | 0.1330 | 0.81 | 0.95 | GVM |
| queens | 0.0100 | 0.0160 | 0.0130 | 0.63 | 0.77 | GVM |
| matmul | 0.1210 | 0.1530 | 0.1530 | 0.79 | 0.79 | GVM |
| quicksort | 0.3250 | 0.2780 | 0.2460 | 1.17 | 1.32 | SCOMP |
| wordfreq | 0.0360 | 0.0270! | 0.0240 | 1.33 | 1.50 | SCOMP |
| oop | 0.4270 | 0.7770 | ERR | 0.55 | - | GVM |
| jsonencode | 0.2860 | 0.5320 | 0.3300 | 0.54 | 0.87 | GVM |
| hanoi | 0.0960 | 0.3170 | 0.1980 | 0.30 | 0.48 | GVM |

## Summary

| Mode | GVM | SCVM | SComp | GVM/SCVM | GVM/SComp | Geomean GVM/SCVM | Geomean GVM/SComp | Wins GVM/SCVM/SComp |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| JIT On | 1.5560 | 9.3200 | 6.0360 | 0.17 | 0.26 | 0.48 | 0.70 | 7 / 0 / 8 |
| JIT Off | 4.1470 | 13.3030 | 9.5540 | 0.31 | 0.43 | 0.67 | 0.87 | 8 / 0 / 7 |

## 50-case suite

### JIT On

| # | Case | GVM | SCVM | SComp | GVM/SCVM | GVM/SComp | Best |
|---:|---|---:|---:|---:|---:|---:|---|
| 1 | loop_sum_100k | 0.0024 | 0.0022 | 0.0024 | 1.09 | 1.00 | SCVM |
| 2 | loop_sum_1m | 0.0240 | 0.0215 | 0.0265 | 1.12 | 0.91 | SCVM |
| 3 | loop_add_const_1m | 0.0255 | 0.0195 | 0.0300 | 1.31 | 0.85 | SCVM |
| 4 | loop_sub_1m | 0.0255 | 0.0250 | 0.0250 | 1.02 | 1.02 | SCVM |
| 5 | loop_mul_100k | 0.0021 | 0.0023 | 0.0026 | 0.91 | 0.81 | GVM |
| 6 | loop_mod_100k | 0.0023 | 0.0048 | 0.0036 | 0.48 | 0.64 | GVM |
| 7 | nested_loop_100x100 | 0.0002 | 0.0002 | 0.0003 | 1.00 | 0.67 | GVM |
| 8 | while_sum_100k | 0.0087 | 0.0053 | 0.0043 | 1.64 | 2.02 | SCOMP |
| 9 | repeat_sum_100k | 0.0070 | 0.0049 | 0.0035 | 1.43 | 2.00 | SCOMP |
| 10 | loop_break_100k | 0.0019 | 0.0027 | 0.0024 | 0.70 | 0.79 | GVM |
| 11 | branch_if_1m | 0.0400 | 0.0785 | 0.0670 | 0.51 | 0.60 | GVM |
| 12 | branch_and_or_100k | 0.0175 | 0.0085 | 0.0055 | 2.06 | 3.18 | SCOMP |
| 13 | branch_mod3_100k | 0.0043 | 0.0115 | 0.0095 | 0.37 | 0.45 | GVM |
| 14 | branch_nested_100k | 0.0047 | 0.0105 | 0.0087 | 0.45 | 0.54 | GVM |
| 15 | calls_simple_1m | 0.0230 | 1.7005 | 1.2730 | 0.01 | 0.02 | GVM |
| 16 | calls_twoarg_1m | 0.0225 | 2.0675 | 1.3695 | 0.01 | 0.02 | GVM |
| 17 | calls_threearg_500k | 0.0225 | 1.0065 | 0.6725 | 0.02 | 0.03 | GVM |
| 18 | recursion_fib_20 | 0.0060 | 0.0390 | 0.0630 | 0.15 | 0.10 | GVM |
| 19 | recursion_fact_10 | ERR | ERR | ERR | - | - | - |
| 20 | mutual_recursion_1000 | 0.0002 | 0.0014 | 0.0023 | 0.14 | 0.09 | GVM |
| 21 | tail_recursion_1000 | 0.0002 | 0.0016 | 0.0006 | 0.13 | 0.33 | GVM |
| 22 | closures_create_100k | 0.0545 | 0.0715 | 0.0360 | 0.76 | 1.51 | SCOMP |
| 23 | closure_upvalue_1m | 0.3825 | 1.7520 | 1.1650 | 0.22 | 0.33 | GVM |
| 24 | closure_factory_100k | 0.1485 | 0.4305 | 0.3780 | 0.34 | 0.39 | GVM |
| 25 | closure_loop_capture_100k | 0.0800 | 0.0785 | 0.0925 | 1.02 | 0.86 | SCVM |
| 26 | table_write_200k | 0.0185 | 0.0080 | 0.0063 | 2.31 | 2.94 | SCOMP |
| 27 | table_read_200k | 0.0395 | 0.0170 | 0.0135 | 2.32 | 2.93 | SCOMP |
| 28 | table_mixed_100k | 0.0145 | 0.0072 | 0.0055 | 2.01 | 2.64 | SCOMP |
| 29 | table_string_keys_50k | 0.0030 | 0.0029 | 0.0017 | 1.03 | 1.76 | SCOMP |
| 30 | table_constructor_100k | 0.0210 | 0.0355 | 0.0200 | 0.59 | 1.05 | SCOMP |
| 31 | table_nested_50k | 0.0145 | 0.0170 | 0.0077 | 0.85 | 1.88 | SCOMP |
| 32 | ipairs_100k | 0.0150 | 0.0180 | 0.0205 | 0.83 | 0.73 | GVM |
| 33 | pairs_20k | 0.0034 | 0.0036 | 0.0041 | 0.94 | 0.83 | GVM |
| 34 | generic_next_100k | 0.0370 | 0.0480 | 0.0255 | 0.77 | 1.45 | SCOMP |
| 35 | generic_ipairs_50k | 0.0067 | 0.0095 | 0.0060 | 0.71 | 1.12 | SCOMP |
| 36 | string_concat_10k | 0.0145 | 0.0140 | 0.0105 | 1.04 | 1.38 | SCOMP |
| 37 | string_sub_50k | 0.0105 | 0.0180 | 0.0150 | 0.58 | 0.70 | GVM |
| 38 | string_byte_100k | 0.0150 | 0.0235 | 0.0135 | 0.64 | 1.11 | SCOMP |
| 39 | string_format_50k | 0.0130 | 0.0205 | 0.0110 | 0.63 | 1.18 | SCOMP |
| 40 | string_gsub_10k | 0.0031 | 0.0043 | 0.0029 | 0.72 | 1.07 | SCOMP |
| 41 | math_sqrt_100k | 0.0150 | 0.0235 | 0.0195 | 0.64 | 0.77 | GVM |
| 42 | math_sin_100k | 0.0175 | 0.0250 | 0.0265 | 0.70 | 0.66 | GVM |
| 43 | math_floor_100k | 0.0150 | 0.0235 | 0.0135 | 0.64 | 1.11 | SCOMP |
| 44 | varargs_count_100k | 0.0765 | 0.2060 | 0.1385 | 0.37 | 0.55 | GVM |
| 45 | varargs_sum_100k | 0.0630 | 0.1955 | 0.1405 | 0.32 | 0.45 | GVM |
| 46 | multiret_100k | 0.0475 | 0.2060 | 0.1345 | 0.23 | 0.35 | GVM |
| 47 | multi_assign_100k | 0.0060 | 0.0055 | 0.0085 | 1.09 | 0.71 | SCVM |
| 48 | method_call_100k | 0.0430 | 0.1945 | 0.1405 | 0.22 | 0.31 | GVM |
| 49 | metatable_add_100k | 0.0585 | 0.1675 | ERR | 0.35 | - | GVM |
| 50 | prime_count_10k | 0.0130 | 0.0175 | 0.0105 | 0.74 | 1.24 | SCOMP |

### JIT Off

| # | Case | GVM | SCVM | SComp | GVM/SCVM | GVM/SComp | Best |
|---:|---|---:|---:|---:|---:|---:|---|
| 1 | loop_sum_100k | 0.0170 | 0.0090 | 0.0100 | 1.89 | 1.70 | SCVM |
| 2 | loop_sum_1m | 0.1020 | 0.0765 | 0.1050 | 1.33 | 0.97 | SCVM |
| 3 | loop_add_const_1m | 0.0950 | 0.0855 | 0.1055 | 1.11 | 0.90 | SCVM |
| 4 | loop_sub_1m | 0.0965 | 0.0850 | 0.1010 | 1.14 | 0.96 | SCVM |
| 5 | loop_mul_100k | 0.0098 | 0.0092 | 0.0090 | 1.07 | 1.09 | SCOMP |
| 6 | loop_mod_100k | 0.0105 | 0.0140 | 0.0135 | 0.75 | 0.78 | GVM |
| 7 | nested_loop_100x100 | 0.0010 | 0.0008 | 0.0011 | 1.25 | 0.91 | SCVM |
| 8 | while_sum_100k | 0.0165 | 0.0170 | 0.0130 | 0.97 | 1.27 | SCOMP |
| 9 | repeat_sum_100k | 0.0180 | 0.0155 | 0.0125 | 1.16 | 1.44 | SCOMP |
| 10 | loop_break_100k | 0.0078 | 0.0083 | 0.0080 | 0.94 | 0.97 | GVM |
| 11 | branch_if_1m | 0.1555 | 0.2480 | 0.2015 | 0.63 | 0.77 | GVM |
| 12 | branch_and_or_100k | 0.0345 | 0.0325 | 0.0265 | 1.06 | 1.30 | SCOMP |
| 13 | branch_mod3_100k | 0.0185 | 0.0335 | 0.0290 | 0.55 | 0.64 | GVM |
| 14 | branch_nested_100k | 0.0190 | 0.0330 | 0.0250 | 0.58 | 0.76 | GVM |
| 15 | calls_simple_1m | 0.0960 | 2.1620 | 1.5115 | 0.04 | 0.06 | GVM |
| 16 | calls_twoarg_1m | 0.0955 | 2.3915 | 1.5800 | 0.04 | 0.06 | GVM |
| 17 | calls_threearg_500k | 0.0805 | 1.2390 | 0.8620 | 0.06 | 0.09 | GVM |
| 18 | recursion_fib_20 | 0.0125 | 0.0520 | 0.0200 | 0.24 | 0.63 | GVM |
| 19 | recursion_fact_10 | ERR | ERR | ERR | - | - | - |
| 20 | mutual_recursion_1000 | 0.0003 | 0.0019 | 0.0015 | 0.16 | 0.20 | GVM |
| 21 | tail_recursion_1000 | 0.0004 | 0.0022 | 0.0024 | 0.18 | 0.17 | GVM |
| 22 | closures_create_100k | 0.0570 | 0.1020 | 0.0765 | 0.56 | 0.75 | GVM |
| 23 | closure_upvalue_1m | 0.5845 | 2.1475 | 1.6400 | 0.27 | 0.36 | GVM |
| 24 | closure_factory_100k | 0.1805 | 0.5755 | 0.4270 | 0.31 | 0.42 | GVM |
| 25 | closure_loop_capture_100k | 0.0625 | 0.1140 | 0.1055 | 0.55 | 0.59 | GVM |
| 26 | table_write_200k | 0.0210 | 0.0200 | 0.0215 | 1.05 | 0.98 | SCVM |
| 27 | table_read_200k | 0.0430 | 0.0420 | 0.0490 | 1.02 | 0.88 | SCVM |
| 28 | table_mixed_100k | 0.0155 | 0.0170 | 0.0215 | 0.91 | 0.72 | GVM |
| 29 | table_string_keys_50k | 0.0055 | 0.0080 | 0.0077 | 0.69 | 0.71 | GVM |
| 30 | table_constructor_100k | 0.0440 | 0.0560 | 0.0415 | 0.79 | 1.06 | SCOMP |
| 31 | table_nested_50k | 0.0300 | 0.0270 | 0.0275 | 1.11 | 1.09 | SCVM |
| 32 | ipairs_100k | 0.0210 | 0.0355 | 0.0340 | 0.59 | 0.62 | GVM |
| 33 | pairs_20k | 0.0042 | 0.0070 | 0.0170 | 0.60 | 0.25 | GVM |
| 34 | generic_next_100k | 0.0735 | 0.0700 | 0.0530 | 1.05 | 1.39 | SCOMP |
| 35 | generic_ipairs_50k | 0.0100 | 0.0180 | 0.0120 | 0.56 | 0.83 | GVM |
| 36 | string_concat_10k | 0.0155 | 0.0215 | 0.0085 | 0.72 | 1.82 | SCOMP |
| 37 | string_sub_50k | 0.0240 | 0.0270 | 0.0295 | 0.89 | 0.81 | GVM |
| 38 | string_byte_100k | 0.0390 | 0.0410 | 0.0655 | 0.95 | 0.60 | GVM |
| 39 | string_format_50k | 0.0250 | 0.0340 | 0.0265 | 0.74 | 0.94 | GVM |
| 40 | string_gsub_10k | 0.0055 | 0.0065 | 0.0053 | 0.85 | 1.04 | SCOMP |
| 41 | math_sqrt_100k | 0.0400 | 0.0385 | 0.0320 | 1.04 | 1.25 | SCOMP |
| 42 | math_sin_100k | 0.0410 | 0.0385 | 0.0460 | 1.06 | 0.89 | SCVM |
| 43 | math_floor_100k | 0.0405 | 0.0390 | 0.0725 | 1.04 | 0.56 | SCVM |
| 44 | varargs_count_100k | 0.1170 | 0.2425 | 0.1760 | 0.48 | 0.66 | GVM |
| 45 | varargs_sum_100k | 0.1005 | 0.2410 | 0.1975 | 0.42 | 0.51 | GVM |
| 46 | multiret_100k | 0.0835 | 0.2325 | 0.1740 | 0.36 | 0.48 | GVM |
| 47 | multi_assign_100k | 0.0185 | 0.0160 | 0.0210 | 1.16 | 0.88 | SCVM |
| 48 | method_call_100k | 0.0750 | 0.2305 | 0.1690 | 0.33 | 0.44 | GVM |
| 49 | metatable_add_100k | 0.0805 | 0.1920 | ERR | 0.42 | - | GVM |
| 50 | prime_count_10k | 0.0240 | 0.0320 | 0.0300 | 0.75 | 0.80 | GVM |

## Summary

| Mode | GVM | SCVM | SComp | GVM/SCVM | GVM/SComp | Geomean GVM/SCVM | Geomean GVM/SComp | Wins GVM/SCVM/SComp |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| JIT On | 1.4317 | 8.4904 | 6.0399 | 0.17 | 0.24 | 0.53 | 0.66 | 24 / 6 / 18 |
| JIT Off | 2.6880 | 10.9964 | 8.2250 | 0.24 | 0.33 | 0.60 | 0.65 | 28 / 11 / 9 |

## Correctness notes

- GoogiVM: 0 mismatches in both suites and both JIT modes.
- ScrapComputers VM: `wordfreq` returns 20050000 instead of 19050000 (both modes);
  its `oop` is valid (0.7100 / 0.7770).
- SComputers VM: `oop` returns 0 in 0.000/0.001 s (both modes), and
  `metatable_add_100k` raises `attempt to perform arithmetic on local 'lhs'` on
  both modes. These are competitor bugs, not GoogiVM regressions.
- `recursion_fact_10` is below the 1 ms game timer (0.0000 for every engine).

