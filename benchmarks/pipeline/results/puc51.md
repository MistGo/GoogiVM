# Benchmark pipeline — puc51

- Host: **Lua 5.1**
- JIT: **n/a**
- SCALE: 1, samples: 3, warm-up: 1
- Times: ms. KB: allocated during the run (measured before a final collection).
- The Benchmarks Game cases share one compile of benchreal.lua.

| Workload | Native compile | GoogiVM compile | Native exec | GoogiVM exec | Ratio | Native KB | GoogiVM KB |
|---|---:|---:|---:|---:|---:|---:|---:|
| nbody | 0.000 | 21.000 | 110.000 | 2932.000 | 26.65x | 0.0 | 0.0 |
| spectral-norm | 0.000 | 21.000 | 203.000 | 3341.000 | 16.46x | 0.0 | 0.0 |
| mandelbrot | 0.000 | 21.000 | 41.000 | 1420.000 | 34.63x | 0.0 | 0.0 |
| binary-trees | 0.000 | 21.000 | 26.000 | 677.000 | 26.04x | 1.5 | 2.0 |
| fannkuch-redux | 0.000 | 21.000 | 3.000 | 115.000 | 38.33x | 0.0 | 0.0 |
| pidigits | 0.000 | 21.000 | 2.000 | 91.000 | 45.50x | 0.0 | 0.0 |
| fasta | 0.000 | 21.000 | 18.000 | 699.000 | 38.83x | 2.5 | 2.5 |
| k-nucleotide | 0.000 | 21.000 | 3.000 | 73.000 | 24.33x | 0.6 | 0.6 |
| reverse-complement | 0.000 | 2.000 | 3.000 | 78.000 | 26.00x | 0.6 | 0.6 |
| regex-redux | 0.000 | 0.000 | 2.000 | 9.000 | 4.50x | 0.1 | 0.1 |
| micro-sieve-100k | 0.000 | 0.000 | 4.000 | 100.000 | 25.00x | 2.0 | 2.0 |
| micro-fib-30 | 0.000 | 1.000 | 67.000 | 5050.000 | 75.37x | 0.0 | 0.0 |
| micro-closures-1m | 0.000 | 0.000 | 24.000 | 1845.000 | 76.88x | 0.0 | 0.0 |
| micro-float-5m | 0.000 | 1.000 | 65.000 | 3707.000 | 57.03x | 0.0 | 0.0 |

Total: native 571.000 ms, GoogiVM 20137.000 ms, **35.27x**

