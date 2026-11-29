# Validation and benchmark pipeline

Two independent stages:

1. **Official Lua 5.1 test suite** (`benchmarks/official/`) — correctness.
2. **Performance pipeline** (`benchmarks/pipeline/`) — compile/load time,
   execution time, memory growth, and opcode MIPS.

## 1. Official PUC-Rio Lua 5.1 suite

Download and unpack `https://www.lua.org/tests/lua5.1-tests.tar.gz`, then run
the tests from the suite directory (relative `dofile`/`io` paths matter):

```powershell
$env:LUA_TEST_DIR = "."
$env:MAX_INSTRUCTIONS = "200000000"
luajit -joff C:\path\to\benchmarks\official\run_official.lua
```

The runner compiles each test module with `custom_loadstring`. `loadstring`,
`load`, `loadfile`, `dofile` and `require` are shimmed so dynamically loaded
source also runs through the VM; binary `string.dump` chunks fall back to the
host loader. All standard libraries (`debug`, `io`, `os`, `coroutine`,
`package`) are provided by the host, because the goal is to test the language
implementation, not the sandbox restrictions.

The suite's own `all.lua` is not used: it dumps/undumps bytecode and wraps a
loader in a coroutine, which the VM does not implement.

## 2. Performance pipeline

```powershell
# Native PUC Lua 5.1 vs GoogiVM on the same host
lua51 benchmarks/pipeline/runner.lua puc51

# Game profile (LuaJIT with the JIT off)
luajit -joff benchmarks/pipeline/runner.lua luajit-jit-off

# JIT profile
luajit benchmarks/pipeline/runner.lua luajit-jit-on
```

Environment:

| Variable | Meaning |
|---|---|
| `SCALE` | multiplier for the Benchmarks Game sizes (default 1) |
| `SAMPLES` | timed samples per workload (default 3) |
| `WARMUP` | warm-up runs (default 1) |
| `GVM_VM` | alternate VM file |

The runner reports, per workload:

- **compile** — source → bytecode/closure time, measured separately;
- **exec** — `os.clock()` median after warm-up;
- **ratio** — GoogiVM / native;
- **KB** — `collectgarbage("count")` growth across the run, measured before a
  final collection (allocation pressure, including garbage).

The Benchmarks Game cases (n-body, spectral-norm, mandelbrot, binary-trees,
fannkuch-redux, pidigits, fasta, k-nucleotide, reverse-complement,
regex-redux) are compiled once per engine from `benchreal.lua`; their compile
column is therefore the shared file compile time. Four isolated microbenchmarks
(sieve 100k, `fib(30)`, 1M closure upvalue updates, 5M float iterations) are
compiled and measured individually.

### Opcode profile and MIPS

```powershell
luajit -joff benchmarks/pipeline/profile.lua
```

`profile.lua` builds an instrumented copy of the VM in memory (a counter in the
dispatch loop), reports the hot opcodes per microbenchmark, and estimates
millions of guest dispatches per second by dividing the dispatch count by the
uninstrumented execution time.
