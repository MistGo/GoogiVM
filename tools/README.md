# Tools

Development tools for GoogiVM. None of these ship with the product: the runtime
is `custom_loadstring_full.lua` only. Test infrastructure may use `load`/
`loadstring`, `dofile`, `io`, and `os`; the interpreter never does.

## Maintained

| Tool | Purpose |
|---|---|
| `dispatch.lua` | Regenerates the `run_closure` dispatch tree in place. Run `luajit tools/dispatch.lua` after editing handlers; run `luajit tools/dispatch.lua --check` to verify the tree matches the tool's output. |
| `dispatch_weights.lua` | **Generated** weight table read by `dispatch.lua`, produced by the local-only opcode profiler. It blends the unified workload suite and the real libraries under `benchmarks/heldout/libs` 50/50, each workload normalised, so one heavy script cannot dominate. Do not edit. |

## Not tracked

Benchmark suites, benchmark reports, and the opcode profiler are development
artifacts and are intentionally kept outside this repository. If a local copy
exists, `.gitignore` keeps it out of commits. Performance changes should be
measured against a saved local baseline, not against a historical number.
