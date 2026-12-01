# AGENTS.md

Short operating guide for AI coding agents working on **GoogiVM**.

## What this project is

A single-file Lua 5.1 compiler and bytecode interpreter written in pure Lua. It exists for hosts where `load`, `loadstring`, FFI, `debug`, `io`, and `os` are unavailable.

Public API:

```lua
local custom_loadstring = dofile("custom_loadstring_full.lua")
local chunk, err = custom_loadstring(source, env, options)
```

- `source` must be a string.
- `env` is optional; `nil` means a fresh empty table, **not** `_G`.
- `options` is optional and may contain execution/compile limits and `sourceName`.
- Success returns a callable function.
- Compile failure returns `nil, error_string`.
- Runtime string errors propagate with `sourceName:line` and an interpreted trace; non-string error objects are preserved.

## Hard constraints

- Keep the implementation pure Lua and dependency-free. The sandbox in the target host has no C modules either.
- Do not use `load`, `loadstring`, FFI, `debug`, `io`, or `os` in the interpreter. This is the product, not a style rule: players drop untrusted scripts into a host where all of that has been stripped, and guest code must never be able to generate or load host code.
- Keep the default environment empty: a `nil` env means a fresh empty table, **not** `_G`.
- Do not weaken existing tests to make a change pass. The tests are the only guarantee of PUC-compatible semantics.
- The public API (`custom_loadstring(source, env, options) -> fn | nil, err`) may evolve: nothing outside this repository depends on it yet. Keep the documented call working unless a change pays for itself.

### Target grammar: the LuaJIT 2.1 dialect

Guest source is Lua 5.1 plus the extensions this LuaJIT build accepts. Verified against LuaJIT 2.1.1720049189:

| Feature | LuaJIT | GoogiVM now |
|---|---|---|
| `goto` / `::label::` | accepted | supported (`::continue::` idiom, forward and backward jumps) |
| `\z` string escape | accepted | supported |
| hex float literal (`0x1p4`) | accepted | supported |
| hex integer literal (`0x10`) | accepted | supported |

Not adopted, because this LuaJIT rejects or does not implement them: `//`, bitwise `& | ~ << >>`, `<const>`/`<close>` attributes, `_ENV`, `__len` on tables, `table.pack`/`table.unpack`, `math.type`, `utf8`.

### Speed policy

The goal is to close the gap to native LuaJIT, not to advertise it. Report measured ratios for every change (`benchmarks/corpus/runner.lua` plus the A/B harness), and never claim a win over native without a benchmark that shows it.

The test harness may use `loadstring`/`load`, `os.clock`, `print`, and `dofile`. That is test infrastructure, not the library.

## Files

| Path | Role |
|---|---|
| `custom_loadstring_full.lua` | **Generated** single-file bundle: compiler + VM. This is what ships and what tests load |
| `src/` | Source parts (`manifest.txt` fixes the order); edit here, then rebuild |
| `tools/build.lua` | Concatenates `src/` into the bundle; `--check` verifies it is up to date |
| `tools/split.lua` | One-off splitter that produced `src/` (kept for reference) |
| `run_all_tests.lua` | Test runner; `tests/test_bundle.lua` fails if the bundle is stale |
| `tests/helpers.lua` | Shared test harness |
| `tests/test_*.lua` | Test modules; `test_limits.lua` covers budgets and native-fenv rejection |
| `benchmarks/corpus/` | General-purpose workload suite (the primary optimisation target) |
| `benchmarks/unified/` | Numeric breadth suite; `benchmarks/pipeline/` is the Benchmarks Game |
| `README.md` | User docs |
| `TECHNICAL.md` | Short implementation guide |
| `REGISTER_CODEGEN.md` | Design note for the planned register-based emitter |
| `LICENSE` | MIT |

### Source parts

| Part | What |
|---|---|
| `00_header`, `10_prelude` | Header comment, host bindings, pools, limits |
| `20_opcodes` | The `FOP` opcode table |
| `30_compare` | Ordering/equality helpers |
| `40_errors` | Sandbox messages, tracebacks, error formatting |
| `50_calls` | Protected calls, closure creation, env helpers |
| `60_vm` | `run_closure`: prologue, dispatch tree, epilogue (largest part) |
| `70_compile`, `71_lexer`, `72_advance` | Compiler entry, tokenizer, token helpers |
| `73_emit` | Instruction emitter, registers, scopes, `compact_nops` |
| `74_optimizer` | `optimize_code` peephole passes (second largest) |
| `75_expr`, `76_targets`, `77_stmt` | Expression, assignment-target and statement compilers |
| `80_vmapi` | `vm_api` (`prototype`, `info`, `traceback`, …) |

Parts are concatenated with no separators, so `luajit tools/build.lua` reproduces the bundle byte for byte. `60_vm` and `74_optimizer` are single large functions: they were cut at statement boundaries, so each part is a fragment of one function body, not a standalone module.

## Commands

From the repository root:

```bash
luajit run_all_tests.lua
lua run_all_tests.lua
luajit tools/build.lua            # rebuild the bundle after editing src/
luajit tools/build.lua --check    # verify the bundle is current
luajit -joff benchmarks/corpus/runner.lua luajit-jit-off
```

LuaJIT is the runtime target; the PUC 5.1 and 5.4 runs are the semantic reference and are kept. Lua 5.4 is a compatibility smoke run; some `setfenv`/`getfenv`/`__len` checks are skipped.

Expected baseline:

- LuaJIT: 18,832 checks, 0 failed.
- PUC 5.1: 18,832 checks, 0 failed.
- Lua 5.4: 18,808 checks, 0 failed.

Corpus benchmark baseline (LuaJIT 2.1): ~14.2x native with `-joff`, ~8.7x with `-jon` (geometric mean). Optimisations are judged against it, not only against the numeric suites.

If `luajit` is unavailable in the environment, run the Lua suite and report that the primary host was not tested.

For a longer explanation, read `TECHNICAL.md`.

## Code search (XERJ)

The repo is indexed in a local XERJ node (`http://localhost:9200`, prefix `googivm`), and `opencode.json` registers it as the `xerj` MCP server. Tools are available through Code Mode under `tools.xerj`, for example `tools.xerj.xerj_search({ query: "...", prefix: "googivm" })` and `tools.xerj.xerj_def({ symbol: "run_closure" })`.

Use it before grepping and before reading whole files:

- Unknown location or "how does X work": `xerj_search` returns the matching passage with `file:line`.
- Exact symbol: `xerj_def` returns the definition site and signature.
- Field-level or structured questions: call `xerj_map` first to see the real field names.
- CLI fallback when the tools are unavailable: `xerj search --prefix googivm "<text>"` and `xerj def --prefix googivm <symbol>`.

Keep the index current after large edits with `xerj autoindex . --prefix googivm` (the data directory is `D:\xerj-data`, outside the repo). Start the node if it is not running: `xerj --detach --insecure --data-dir D:\xerj-data`.

Cite the `file:line` you used. Do not cite a hit you have not read.

## Architecture in one minute

```text
source
  -> integrated lexer/parser (no AST)
  -> per-function bytecode prototype
  -> linear peephole optimizer
  -> native Lua closure + VM
```

Important details:

- Instructions are stored as four numbers: `{OPCODE, A, B, C}`.
- Normal opcodes are 1-51; fused opcodes are 52-247 (95-101, 104-109 and 120-131 were folded into `ASSIGN_*` and `JMPF_CMP_*`; 95-108 and 197 reuse retired numbers).
- Fused instructions skip dead slots; the program counter can advance by 8, 12, 16, 20, 24, 32, 36, 40, 48, 52, 56, 60, 72, 96, 144, or 288 numbers.
- The dispatch loop is a generated balanced range tree over the opcode number (leaves of at most five exact tests), not a linear `if/elseif` chain.
- The optimizer does not shift code. It overwrites the first slot and marks the rest dead.
- Captured locals become heap cells (`GETCELL`/`SETCELL`); loop variables can get a fresh cell per iteration.
- Calls use `CALLD`; custom-to-custom calls push explicit VM frames instead of recursing through the host. `return f(...)` sets the `C` operand to mark a tail call; interpreted targets reuse the current frame, native targets fall through to `RET`.
- Multi-return uses `MARK`, `POP`, `PEEK`, `VARARG`, and `SETLISTMULTI`.
- Ordering comparisons go through `cmp_lt`/`cmp_le`/`cmp_gt`/`cmp_ge`: a numeric fast path, otherwise `compare_op`, which is `jit.off` for the intermittent upstream miscompile. The LT/LE/GT/GE expression fusions stay disabled under LuaJIT; branch (`JMPF_CMP_*`) and `and`/`or` (`TEST*_CMP_*`) comparisons stay fused.

## Invariants

Do not fuse across a jump target. `optimize_code` records targets for `JMP`, `JMPF`, `TESTF`, `TESTT`, `JMPNIL`, `FORPREP`, and `FORLOOP`; `can()` must guard every candidate.

The fused skip length must match `put()`:

- `MOVLOCAL` → 2 slots → `pc + 8`;
- `ADD_RR` → 3 slots → `pc + 12`;
- compound assignment → 4 slots → `pc + 16`;
- indexed writes/compound assignment → 6 slots → `pc + 24`.

Preserve register-collision checks. Do not treat captured locals as plain registers. Do not change `CALLD` result semantics without checking assignment, return, call arguments, table tails, and generic-for paths.

## Workflow

1. Reproduce the issue with a minimal script.
2. Add or update a focused test.
3. Change the smallest relevant section:
   - parser/lexer: `advance`, `parse_*`, `compile_*`;
   - emitter: `emit`, `new_fc`, `compile_funcbody`;
   - optimizer: `optimize_code`;
   - VM: `run_closure`;
   - API: `custom_loadstring`.
4. Run both test commands.
5. Update `README.md` for user-facing changes.
6. Do not change the license without the maintainer's decision.

## Definition of done

- [ ] API compatible.
- [ ] Regression test added or updated.
- [ ] `luajit run_all_tests.lua` passes.
- [ ] `lua run_all_tests.lua` passes on Lua 5.4.
- [ ] No new dependencies or forbidden host calls.
- [ ] Peephole jump targets, dead slots, and skip lengths are correct.
- [ ] `README.md` updated if behavior changed.

## License

MIT. See `LICENSE`. Do not relicense the project.
