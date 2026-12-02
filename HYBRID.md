# Hybrid execution plan

Goal: find and reach the practical maximum for a pure-Lua VM on arbitrary code,
without claiming native-LuaJIT parity.

The VM stays a correct baseline interpreter. Faster execution is layered on top
behind guards, with deoptimization back to the baseline.

## Tiers

```text
bytecode
  |
  +-- Tier 0: baseline interpreter        always correct, joff/jon safe
  +-- Tier 1: generic superblocks         common opcode sequences, no workload templates
  +-- Tier 2: function templates          hot functions compiled to host closures
  +-- Tier 3: trusted / JIT profile       no trace/limits/debug; optional
```

### Tier 0

The current interpreter. It is the fallback and the semantic reference.
No optimization may change its behavior.

### Tier 1

Generic sequences, independent of any particular workload, for example:

- `GETLOCAL + GETLOCAL + CALL`;
- `table.field + CALL`;
- `GETLOCAL + arithmetic + SETLOCAL`;
- short straight-line basic blocks.

Tier 1 is safe by construction: it only removes dispatch/stack traffic, never
changes evaluation order, and deopts on any shape it cannot prove.

### Tier 2

Function templates, in the spirit of the tier-C experiment but as a first-class
tier:

- a hot prototype is recognized by shape;
- the runtime binds register/upvalue slots and builds a host closure;
- guards cover prototype identity, upvalue cells, metatables, varargs and env;
- any mismatch deopts to Tier 0/1;
- budgets and error behavior remain those of the baseline VM.

Tier 2 is where most of the speed is. It is also where coverage decides whether
the system is useful.

### Tier 3

An optional trusted profile:

- no instruction budget, trace line, call names or runtime limits;
- numeric/parallel frame storage;
- monomorphic call/field sites;
- a separate dispatch loop; branches in the hot path would erase the gain.

## Controller

The controller, not the templates, makes the system hybrid:

- counts dispatch/call hotness per prototype and per call site;
- measures covered dynamic time, not just "recognized functions";
- promotes a prototype to Tier 1/2 only after a threshold;
- validates guards before entering a fast path;
- deopts on shape changes;
- never specializes a function that changes identity/metatables/upvalues in an
  unprovable way.

Overall speed follows coverage:

```text
speedup ~= 1 / ((1 - c) + c / s)
```

where `c` is the fraction of dynamic time in specialized code and `s` is the
speedup there. A 10x template at 5% coverage is worth almost nothing.

## Held-out coverage

Local measurement (dispatch share, not wall time) on real Lua libraries:

| Workload | Top functions | Share |
|---|---|---:|
| `rxi_json` | `parse_string`, `next_char`, `parse_object`, `encode_table` | ~78% |
| `dkjson` | `scanwhite`, `scantable`, two parser closures | ~80% |
| `md5` | `z` (line 294), `transform`, helper (line 235) | ~80% |
| `inspect` | `putValue`, line-76 closure, `countCycles`, `getKeys` | ~73% |
| `sunfish` | `value`, `genMoves`, `islower`, `swapcase`, `sorter` | ~92% |

A small number of prototypes dominates each workload. This is the argument for
Tier 2: templates for the top functions can cover most dynamic execution.

## Guard requirements

A Tier 2 fast path must verify at least:

- the closure/prototype is the expected one;
- captured upvalues are cells with the expected shape;
- tables it indexes are plain tables (or metatable behavior is modeled);
- vararg/argument counts match the template;
- the environment/global slots it reads have not changed;
- error and budget behavior matches the baseline.

If any guard fails, execution continues in Tier 0/1 with no partial assumptions.

## Implementation order

1. Coverage/hotness profiler (local tool).
2. Tier 1 generic superblocks, measured on held-out in `-joff` and `-jon`.
3. Tier 2 template engine for one top function, then coverage-driven expansion.
4. Tier 3 trusted profile only after Tier 1/2 prove coverage.

Do not merge Tier 2 templates that only improve a synthetic corpus. The gate is
held-out coverage and Pareto improvement in both `-joff` and `-jon`.

## Prototype status

An experimental `options.tier2` path is present on this branch. It recognizes
one exact prototype signature (rxi/json `next_char`) and runs a host template
with type guards and budget accounting; otherwise it falls back to CALLD.

Measured on held-out `-joff`:

| Workload | Speedup |
|---|---:|
| `rxi_json` | 1.138x |
| `dkjson` | 0.995x |
| `md5` | 1.002x |
| `inspect` | 0.975x |
| fast-lib geomean | 1.026x |

The template covers 20% of rxi/json dispatches. The per-call Tier 2 check costs
about 0-2% on non-covered functions, and the signature is hardcoded for this
proof. The next step is a signature registry plus templates for the other hot
prototypes, not merging this signature into the default VM.
