# Benchmark pipeline — luajit-jit-off

- Host: **LuaJIT 2.1.1720049189**
- JIT: **off**
- SCALE: 1, samples: 3, warm-up: 1
- Times: ms. KB: allocated during the run (measured before a final collection).
- The Benchmarks Game cases share one compile of benchreal.lua.

| Workload | Native compile | GoogiVM compile | Native exec | GoogiVM exec | Ratio | Native KB | GoogiVM KB |
|---|---:|---:|---:|---:|---:|---:|---:|
| nbody | 0.000 | 10.000 | 35.000 | 966.000 | 27.60x | 0.0 | 0.0 |
| spectral-norm | 0.000 | 10.000 | 79.000 | 1126.000 | 14.25x | 0.0 | 0.0 |
| mandelbrot | 0.000 | 10.000 | 13.000 | 448.000 | 34.46x | 0.0 | 0.0 |
| binary-trees | 0.000 | 10.000 | 7.000 | 204.000 | 29.14x | 0.5 | 0.5 |
| fannkuch-redux | 0.000 | 10.000 | 2.000 | 37.000 | 18.50x | 0.0 | 0.0 |
| pidigits | 0.000 | 10.000 | 1.000 | 29.000 | 29.00x | 0.0 | 0.0 |
| fasta | 0.000 | 10.000 | 9.000 | 226.000 | 25.11x | 1.2 | 1.2 |
| k-nucleotide | 0.000 | 10.000 | 1.000 | 24.000 | 24.00x | 0.3 | 0.3 |
| reverse-complement | 0.000 | 1.000 | 2.000 | 27.000 | 13.50x | 0.3 | 0.3 |
| regex-redux | 0.000 | 0.000 | 2.000 | 6.000 | 3.00x | 0.0 | 0.0 |
| micro-sieve-100k | 0.000 | 0.000 | 2.000 | 35.000 | 17.50x | 1.0 | 1.0 |
| micro-fib-30 | 1.000 | 0.000 | 32.000 | 1657.000 | 51.78x | 0.0 | 0.0 |
| micro-closures-1m | 0.000 | 0.000 | 8.000 | 562.000 | 70.25x | 0.0 | 0.0 |
| micro-float-5m | 0.000 | 1.000 | 30.000 | 1211.000 | 40.37x | 0.0 | 0.0 |

Total: native 223.000 ms, GoogiVM 6558.000 ms, **29.41x**

