# Tools

Development and measurement tools for GoogiVM. None of these ship with the
product: the runtime is `custom_loadstring_full.lua` only. Test infrastructure
may use `load`/`loadstring`, `dofile`, `io`, and `os`; the interpreter never
does.

## Maintained

| Tool | Purpose |
|---|---|
| `dispatch.lua` | Regenerates the `run_closure` dispatch tree in place. Run `luajit tools/dispatch.lua` after editing handlers; run `luajit tools/dispatch.lua --check` to verify the tree matches the tool's output. |
| `profile_opcodes.lua` | Instruments the VM, measures opcode frequencies, and writes `dispatch_weights.lua`. |
| `dispatch_weights.lua` | **Generated** by `profile_opcodes.lua`; read by `dispatch.lua`. Do not edit. |
| `ab_bench.lua` | Interleaved A/B benchmark over the corpus: `luajit -joff tools/ab_bench.lua BEFORE.lua AFTER.lua [rounds]`. |
| `bench_calls.lua` | Call-path microbenchmark: `luajit -joff tools/bench_calls.lua [VM.lua]`. |
| `sunfish_bench.lua` | Optional third-party game benchmark. Set `SUNFISH_DIR` (the source is not vendored): `luajit -joff tools/sunfish_bench.lua [VM.lua] [rounds]`. |

Use `ab_bench.lua` for change review. A single historical number, including the
ones in `BENCHMARKS.md`, is not a baseline: compare two files on the same host
in alternating rounds.

## Historical / one-off

`tools/experiments/` contains preserved measurement scripts from earlier
investigations. They are **not maintained**, may assume an older VM layout, and
must not be treated as current baselines or as part of the product. See
[`experiments/README.md`](experiments/README.md).
