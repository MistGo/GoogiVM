# Benchmark pipeline тАФ luajit-jit-off

- Host: **LuaJIT 2.1.1720049189**
- JIT: **off**
- SCALE: 1, samples: 2, warm-up: 1
- Times: ms. KB: allocated during the run (measured before a final collection).
- The Benchmarks Game cases share one compile of benchreal.lua.

| Workload | Native compile | GoogiVM compile | Native exec | GoogiVM exec | Ratio | Native KB | GoogiVM KB |
|---|---:|---:|---:|---:|---:|---:|---:|
| nbody | 1.000 | 9.000 | 34.000 | 909.000 | 26.74x | 0.0 | 0.0 |
| spectral-norm | 1.000 | 9.000 | 77.000 | 1080.000 | 14.03x | 0.0 | 0.0 |
| mandelbrot | 1.000 | 9.000 | 13.000 | 429.000 | 33.00x | 0.0 | 0.0 |
| binary-trees | 1.000 | 9.000 | 7.000 | 177.000 | 25.29x | 0.3 | 0.6 |
| fannkuch-redux | 1.000 | 9.000 | 1.000 | 31.000 | 31.00x | 0.0 | 0.0 |
| pidigits | 1.000 | 9.000 | 1.000 | 27.000 | 27.00x | 0.0 | 0.0 |
| fasta | 1.000 | 9.000 | 8.000 | 209.000 | 26.12x | 1.2 | 1.2 |
| k-nucleotide | 1.000 | 9.000 | 1.000 | 22.000 | 22.00x | 0.3 | 0.3 |
| reverse-complement | 1.000 | 0.000 | 2.000 | 24.000 | 12.00x | 0.3 | 0.3 |
| regex-redux | 0.000 | 1.000 | 1.000 | 4.000 | 4.00x | 0.0 | 0.0 |
| micro-sieve-100k | 0.000 | 0.000 | 2.000 | 34.000 | 17.00x | 1.0 | 1.0 |
| micro-fib-30 | 0.000 | 1.000 | 32.000 | 1293.000 | 40.41x | 0.0 | 0.0 |
| micro-closures-1m | 0.000 | 0.000 | 8.000 | 497.000 | 62.13x | 0.0 | 0.0 |
| micro-float-5m | 0.000 | 0.000 | 30.000 | 1185.000 | 39.50x | 0.0 | 0.0 |

Total: native 217.000 ms, GoogiVM 5921.000 ms, **27.29x**

