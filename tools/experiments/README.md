# Historical experiment tools

These scripts are preserved for reference only. They are **not maintained**,
are not wired into the test or benchmark suites, and may assume an older VM
layout or an old baseline. Do not use their output as a current baseline.

| Tool | Original purpose | Caveat |
|---|---|---|
| `dag_profile.lua` | Instrumented opcode/DAG profile for the abandoned Phase-0 architecture study. | Writes `dag_weights.lua` (generated, gitignored). |
| `block_floor.lua` | Counts executed basic-block entries to estimate the ceiling of block fusion. | Depends on the current dispatch-tree marker. |
| `marginal_dispatch.lua` | Measures the marginal cost of one extra dispatch in a hot loop. | Instrumented one-off. |
| `mkvariant.lua` | Builds throwaway VM variants for ceiling measurements. | Contains hard-coded source patches; stops matching after refactors. |
| `cell_stress.lua` | Differential stress for captured-local (cell) assignment shapes. | One-off; not part of `run_all_tests.lua`. |
| `tierc_model.lua` | Feasibility model for a statement-closure tier-C backend. | Model only; no tier-C implementation exists. |

For maintained tools, see [`../README.md`](../README.md). The product and its
current tests are in the repository root and `tests/`.
