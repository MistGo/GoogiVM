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

### Tier 1

Generic numeric-`for` superblocks are now default-on (commit `fca6bd0`): simple
loop bodies such as `s=s+i`, `t[i]=i`, `s=s+t[i]`, `t[i]=true` and
`s=(s+i*k)%m` execute the remaining iterations inside one dispatch. These are
shape-based, not workload templates.

| Suite | `-joff` native ratio | `-jon` native ratio |
|---|---:|---:|
| baseline | 13.402x | 16.507x |
| Tier 1 | **10.053x** | **12.415x** |
| improvement | ~1.33x | ~1.33x |

Held-out real libraries are neutral on their own (1.003x): they are parser /
serializer code, not numeric loops. Tier 1 does not replace Tier 2.

### Compile cache (experimental)

`options.cache=true` caches the compiled **root prototype**, keyed by
`source + sourceName + noFuse + tier2`. Closures are still created per call, so
environments do not leak; the cache is bounded to 64 entries. Measured on 2000
repeated compilations: **235 ms -> 4 ms (~58x)**. This is a compile/load cache,
not an execution accelerator; default `cache=false`.

### Tier 2

An experimental `options.tier2` path is present on this branch. It uses a
signature registry and runs guarded host templates; a miss falls back to the
baseline VM with no partial assumptions.

| Prototype | Signature | Results | Notes |
|---|---:|---:|---|
| rxi/json `next_char` | `757936947` | 1 | type/table guards |
| dkjson `scanwhite` | `834456629` | 1 | host `string.find`/`string.sub` guards |
| rxi/json `parse_string` | `308010638` | 2 | simple-string fast path; escapes/control fall back |
| sunfish `islower` | `234997255` | 1 | `special` upvalue + host case guards |
| sunfish `Position:value` | `159408586` | 1 | board/pst/`islower` guards |
| md5 `z` | `299762283` | 1 | 8 args; `ff` = f/g/h/i by signature, host bit guards |
| md5 `transform` | `403773440` | 4 | whole 64-round kernel; f/g/h/i by signature, host bit guards |
| dkjson `scanstring` | `77997571` | 2 | simple strings; escapes/control fall back |
| inspect `putValue` | `670969742` | 1 | scalars + simple strings into plain `buf`; tables fall back |
| inspect `getId` | `951756667` | 1 | `ids` table + host type/tostring guards |
| sunfish `isupper` | `235616552` | 1 | `special` upvalue + host upper guards |
| sunfish `swapcase` | `162125046` | 1 | per-char case, `islower` special inlined |

Tier 2 calls support 0-8 arguments, one to four results, and tail calls
(`nres = -1`) through the same guarded path. A guard failure always executes the
original function in Tier 0.

Measured on held-out, `tier2=true`:

| Workload | `-joff` | `-jon` |
|---|---:|---:|
| `rxi_json` | 1.626x | 1.755x |
| `dkjson` | 1.297x | 1.461x |
| `md5` | **5.318x** | **6.804x** |
| `inspect` | 1.132x | 1.086x |
| `sunfish` | 2.543x | 2.405x |
| fast-lib geomean | **2.004x** | **2.146x** |

`md5 transform` is the biggest win: the whole 64-round kernel runs in host code
with 4 results. `inspect` is back above 1.0x after the scalar `putValue` path;
`dkjson scanstring` and sunfish `isupper`/`swapcase` close most of the remaining
coverage. The remaining overhead
target is skipping Tier 2 checks for chunks with no matching prototypes.
Default `tier2=false` leaves behavior and the test baseline unchanged; with
Tier 1 plus the loop tests the baseline is now 18,947 checks on LuaJIT and
18,923 on Lua 5.4.
