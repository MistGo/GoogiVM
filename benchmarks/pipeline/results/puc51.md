# Benchmark pipeline тАФ puc51

- Host: **Lua 5.1**
- JIT: **n/a**
- SCALE: 1, samples: 2, warm-up: 1
- Times: ms. KB: allocated during the run (measured before a final collection).
- The Benchmarks Game cases share one compile of benchreal.lua.

| Workload | Native compile | GoogiVM compile | Native exec | GoogiVM exec | Ratio | Native KB | GoogiVM KB |
|---|---:|---:|---:|---:|---:|---:|---:|
| nbody | 0.000 | 20.000 | 105.000 | 2769.000 | 26.37x | 0.0 | 0.0 |
| spectral-norm | 0.000 | 20.000 | 199.000 | 3239.000 | 16.28x | 0.0 | 0.0 |
| mandelbrot | 0.000 | 20.000 | 41.000 | 1400.000 | 34.15x | 0.0 | 0.0 |
| binary-trees | 0.000 | 20.000 | 31.000 | 589.000 | 19.00x | 0.6 | 0.8 |
| fannkuch-redux | 0.000 | 20.000 | 3.000 | 100.000 | 33.33x | 0.0 | 0.0 |
| pidigits | 0.000 | 20.000 | 1.000 | 94.000 | 94.00x | 0.0 | 0.0 |
| fasta | 0.000 | 20.000 | 18.000 | 682.000 | 37.89x | 2.5 | 2.5 |
| k-nucleotide | 0.000 | 20.000 | 3.000 | 71.000 | 23.67x | 0.6 | 0.6 |
| reverse-complement | 0.000 | 1.000 | 2.000 | 73.000 | 36.50x | 0.6 | 0.6 |
| regex-redux | 0.000 | 1.000 | 2.000 | 9.000 | 4.50x | 0.1 | 0.1 |
| micro-sieve-100k | 0.000 | 0.000 | 4.000 | 101.000 | 25.25x | 2.0 | 2.0 |
| micro-fib-30 | 0.000 | 1.000 | 64.000 | 4304.000 | 67.25x | 0.0 | 0.0 |
| micro-closures-1m | 0.000 | 0.000 | 24.000 | 1572.000 | 65.50x | 0.0 | 0.0 |
| micro-float-5m | 0.000 | 0.000 | 63.000 | 3629.000 | 57.60x | 0.0 | 0.0 |

Total: native 560.000 ms, GoogiVM 18632.000 ms, **33.27x**

