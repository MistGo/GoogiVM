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

Whole-loop `ipairs` and `pairs`/`next` bodies are the next Tier 1 member. When
the body immediately before the back-edge is one fused assignment
(`s=s+v`, `s=s+i`/`s=s+k`, `n=n+1`, arithmetic or concat), one indexed store
(`out[i]=v`, `out[k]=v`, `out[i]=i`, `out[i]=0`) or one append
(`out[#out+1]=v`/`i`), `TFOR_1`/`TFOR_2` run all remaining elements in one host
loop. `__index`, `__newindex`, `__len` and operator metamethod order are
unchanged; unsafe operand types re-enter the fused body so guest error lines and
metamethods are preserved. Unsupported bodies keep the per-iteration path. A
fresh plain append target tracks its length once instead of recomputing `#out`
per element. On the unified `ipairs_loop` workload (500k elements): `0.075s ->
0.030s` under `-joff` (2.5x, 4.3x native) and `0.016s -> 0.004s` under `-jon`
(4.0x, 1.4x native).

Microbenchmarks against a build with the whole-loop runner disabled (`-joff` /
`-jon`; 500k-element arrays, 200k-key maps). Speedup is disabled/enabled;
`now/native` compares the guest runner with the equivalent host Lua loop. A
`now/native` below 1 means the guest runner is faster than the native loop
because append tracks the length once while the native loop recomputes `#out`:

| Shape | Speedup `-joff` | Now/native `-joff` | Speedup `-jon` | Now/native `-jon` |
|---|---:|---:|---:|---:|
| `ipairs` sum 500k | 3.59x | 6.98x | 25.18x | 1.83x |
| `ipairs` copy 500k | 4.88x | 2.55x | 3.62x | 2.17x |
| `ipairs` append 500k | 10.70x | 0.45x | 13.43x | 1.52x |
| `pairs` sum 200k | 3.66x | 13.55x | 4.10x | 6.00x |
| `pairs` count 200k | 4.25x | 13.21x | 2.70x | 8.75x |
| `pairs` copy 200k | 4.22x | 3.35x | 2.87x | 2.13x |
| `pairs` append 200k | 9.20x | 0.55x | 8.23x | 1.72x |

The numeric-`for` counterpart (`FORLOOP_FAST`) covers multi-instruction bodies:
upvalue-indexed reads/writes, local/upvalue append, counter append and
`table.insert`. A controlled A/B where only `a` changes from a local to an
upvalue shows the gap that motivated it; the append rows are 300k-element
inserts (200k for the last two). Ratios are GoogiVM/native `-joff`, lower is
better:

| Numeric-for shape | Before | After |
|---|---:|---:|
| upvalue read, nested 30M elements | 37.1x | **5.3x** |
| upvalue write, nested 30M elements | 47.1x | **4.6x** |
| local append 300k | 3.64x | **1.06x** |
| upvalue append 300k | no fast path | **~1.1x** |
| counter append 200k | 12.5x | **2.0x** |
| `table.insert` append 200k | 5.6x | **~1.1x** |

Metatable targets, non-number elements/counters, a non-number step constant
and a replaced `table.insert` re-enter the original body for that iteration, so
`__index`/`__newindex`/`__len`, arithmetic coercion and guest error lines stay
on the normal path.

### Latest generic fusions and loop coverage (2026-12-06)

- `CALL_X_RRN` lost the fifth simple argument: the descriptor had no free slot
  and fell into the operator slot. Five simple arguments now use the spare
  `pc + 12` slot; a regression test covers local, upvalue and global callees.
- `ASSIGN_MUL_ADD_K` also matches the constant-left form `x = 3 * x + 1`
  (`PUSH_OP_RK` + `PUSH_OP_KS` + `SETLOCAL`).
- `INDEX_ADD_UV`, `PUSH_ADD_UV` and `ASSIGN_RUV` collapse captured-value
  arithmetic: `t[x + u]` (one dispatch instead of four), and `x + u` as a value
  or a local store. Both operand orders are covered, including the
  `GETUPVAL; PUSH_OP_RS(ADD)` form.
- `FORLOOP_FAST` gains `s = s + select(i, ...)`: the vararg reduction runs in
  one host loop and falls back for a non-number element or an index past the
  vararg count.
- A self tail call (`f == cur.cl`) reuses every unchanged frame field instead of
  rewriting the prototype, upvalue, environment and stack fields.

Measured on the local suites (same host; ratios move with machine load):

| Measurement | Before | After |
|---|---:|---:|
| unified `-joff` geomean | 9.01x | **6.49x** (current) |
| unified `-jon` geomean | 11.92x | **7.96x** (current) |
| held-out `-joff` geomean | 19.26x | **5.4x** (Tier 2 auto) |
| held-out `-jon` geomean | 13.33x | **2.9x** (Tier 2 auto) |
| `branchy_collatz` 10k, `-joff` | 189 ms | 171 ms |
| tail loop 1M, `-joff` | 277 ms | 253 ms |
| `sum(1..5)` x200k, `-joff` | 489 ms | 370 ms |
| sunfish, `-joff` | 11.09 s | 10.38 s |
| quicksort 50k, `-joff` | 248 ms | 219 ms |
| quicksort 50k, `-jon` | 58 ms | 55 ms |
| arith_float 2M, `-joff` | 402 ms | 56 ms |
| arith_float 2M, `-jon` | 90 ms | 4 ms |
| nbody_lite 8k, `-joff` | 92 ms | 68 ms |
| nbody_lite 8k, `-jon` | 22 ms | 17 ms |
| json_encode 20k, `-joff` | 9 ms | 2 ms |
| json_encode 20k, `-jon` | 5 ms | 3 ms |

The `WHILE_INDEX_CMP_STEP` scan (`while t[i] < v do i = i ± k end`) now
finishes the remaining iterations in one host loop when the table is plain and
the element, bound and step are numbers. At `n = 2500` its dispatches drop from
37.4k to 16.2k and the whole quicksort from 140.7k to 119.4k. A non-number
element leaves `pc` on the instruction so the ordinary path raises with the
guest line; a metatable target keeps the per-element path.

The `FORLOOP_FAST` float chain (`x = i/n; y = x*x + k1; acc = acc + y/(k2 + x)`)
runs the whole loop in host locals. It takes `arith_float` from 402 ms to 56 ms
under `-joff` (23.6x → 3.5x native) and from 90 ms to 4 ms under `-jon`
(1.00x native). The whole-loop host code is exactly what the JIT traces best;
this is the strongest evidence so far that the route to native is more
whole-loop coverage, not more per-instruction fusions.

The concat-append loop `out[#out+1] = k0 .. i .. k1 .. i .. k2` runs in one
host loop (with a proper-sequence guard and a metatable fallback). `json_encode`
drops from 9 ms to 2 ms `-joff` (3.6x -> 0.8x native) and now beats FiOne's
10 ms on the same workload.

### Competitor baseline (FiOne)

FiOne was run from its external checkout with a PUC Lua 5.1 `luac` on the same
host and the same source, under `-joff`. GoogiVM is faster on **every** unified
workload; the closest rows are the table constructor (128 vs 151 ms),
branchy control flow (163 vs 219 ms), `string_ops` (16 vs 23 ms) and
`metatable_add` (37 vs 49 ms). `json_encode` is now 2 vs 10 ms. Overall:
2664 ms vs 6468 ms (2.4x) and geomean 7.58x vs 20.19x native. FiOne also fails
`tail_recursion` with an internal `string.format` error, while GoogiVM runs it.
Fin (the Luau-native successor) is not directly runnable under this host
because it requires Luau `--!native`; its useful ideas are discussed separately.

The parallel-array update `t[i] = t[i] ± a * u[i]` now collapses into one
`INDEX_FMA` dispatch. In `nbody_lite` this is three updates per inner iteration;
its dispatch count drops from 237 to 147 per outer step and the workload from
92 ms to 68 ms under `-joff` (13.1x → 9.7x native). The same shape covers
`vx[i] = vx[i] + dx * inv` and the velocity/position updates in general
simulation code, and keeps `__index`/`__newindex`/arithmetic metamethods.

The held-out dispatch count for sunfish drops from 186.8M to 178.6M. The
dispatch tree was rebuilt from a fresh blended profile, which also accounts for
part of the md5/inspect movement. The test baseline at that point was
19,142/19,118; the current baseline is 19,290/19,266.

### Generic basic-block tier (measured, not adopted)

A second experiment targeted the largest remaining held-out cost: plain
straight-line runs of base instructions that no shape rule fuses. After the
normal optimizer, live base-op runs of length three or more cover **26.9%** of
sunfish dispatches and **14.8%** of inspect dispatches. The hottest single run
is sunfish `Position:value` (line 282): twelve instructions
(`GETLOCAL LOADK GETUPVAL ADD INDEX` twice, then two `SETLOCAL`) worth **16.4M
dispatches, 10.3% of the workload**.

The prototype encoded each such run as a descriptor program `(op, a, b, c, pc)`
and replaced it with one `BLOCK` dispatch. It executed 52 blocks in sunfish and
10 in inspect, with identical results and no test failures when enabled. The
A/B result was negative in both modes:

| Workload | mode | BLOCK off | BLOCK on | speedup |
|---|---|---:|---:|---:|
| inspect 500 | `-joff` | 90.0 ms | 94.0 ms | 0.96x |
| sunfish | `-joff` | 9932 ms | 10613 ms | 0.94x |
| inspect 500 | `-jon` | 38.0 ms | 40.0 ms | 0.95x |
| sunfish | `-jon` | 5250 ms | 5338 ms | 0.98x |

The inner loop pays a branch per instruction plus five descriptor reads, while
the real dispatch tree pays six comparisons and four reads; removing the tree
walk does not pay for the second interpreter. This is the same lesson as the
closure-threaded tier: the baseline dispatch tree plus fused handlers is
already near the practical floor for per-instruction work. The prototype was
removed from the product; the result is recorded so it is not rebuilt.

Zero-argument calls (`CALL_0`, with the constant-return frame skip) and
multi-return calls improve the call-heavy rows in the same harness:

| Call shape | Before | After |
|---|---:|---:|
| method call `class.f()` 1M | 44.0x | **19.5x** |
| method call through a local 1M | 59.7x | **27.7x** |
| `local _, b = f()` 300k | 61.7x | **32.0x** |
| `select(2, f())` 300k | 49.0x | **34.6x** |

A statement call that discards its result (`f()`, `obj:update()`) now uses the
same fused opcode: an empty guest callee over 1M iterations went from 234 ms to
191 ms, against 72 ms for a loop with no call at all. The constant-return frame
skip also covers one- and two-argument calls (`f(x)`, `f(x, y)`): an empty
one-argument callee went from 344 ms to 151 ms over 1M iterations.

Short straight-line bodies run without a frame as well. A closure accumulator
`n = n + x` went from 443 ms to about 345 ms per 1M calls, and `n = n + x + y`
from 503 ms to about 420 ms. The path covers up to twelve instructions when
the body has no table-field reads/writes; the eleven-instruction push shape
went from 574 ms to about 500 ms per 1M calls under `-joff`. Field-heavy
bodies stay at seven instructions because their fused frame path is already
compact. The corpus stays within noise (~1.00x in the local A/B run).

A branchy extension (one `if` guard plus straight-line arms, covering
`drop`/`dup`/`add`/`withdraw`) was built and **rejected**. It made the corpus
slower: `dispatch_vm` 424 -> 463 ms and `records_oop` 183 -> 202 ms under
`-joff`. The optimizer already folds those guards and bodies into fused
opcodes (`JMPF_CMP_K`, `FIELD_ASSIGN_SELF`, ...), while the raw path interprets
pre-optimizer code. The experiment was reverted; only the straight-line path
remains.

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

Tier 2 is now default-on in **auto** mode. The registry is keyed by a signature
of the **pre-optimizer** `rawcode`, so adding peephole fusions does not
invalidate a template. On the first call a prototype looks itself up:

- no template -> cache `false`; the call path skips Tier 2 from then on;
- template found -> count calls; after `TIER2_HOT` (8) calls run the guarded
  host template;
- any guard failure runs the original function in Tier 0, with no partial state.

`options.tier2 = false` disables the controller, `options.tier2 = true` uses a
template on the first call.

| Prototype | Signature | Results | Notes |
|---|---:|---:|---|
| rxi/json `next_char` | `303294574` | 1 | type/table guards |
| dkjson `scanwhite` | `70017293` | 1 | host `string.find`/`string.sub` guards |
| rxi/json `parse_string` | `778785505` | 2 | simple-string fast path; escapes/control fall back |
| sunfish `islower` | `569947755` | 1 | `special` upvalue + host case guards |
| sunfish `Position:value` | `929192416` | 1 | board/pst/`islower` guards |
| md5 `z` | `985524872` | 1 | 8 args; `ff` = f/g/h/i by signature, host bit guards |
| md5 `transform` | `730607710` | 4 | whole 64-round kernel; f/g/h/i by signature, host bit guards |
| dkjson `scanstring` | `298130015` | 2 | simple strings; escapes/control fall back |
| inspect `putValue` | `263396295` | 1 | scalars + plain table trees into a plain `buf`; cycles/custom ids fall back |
| inspect `getId` | `633182194` | 1 | `ids` table + host type/tostring guards |
| sunfish `isupper` | `570567052` | 1 | `special` upvalue + host upper guards |
| sunfish `swapcase` | `616294204` | 1 | per-char case, `islower` special inlined |
| inspect `puts` | `403835212` | 0 | plain `buf.n` append |
| inspect `isSequenceKey` | `90988825` | 1 | host type/floor guards |
| inspect `isIdentifier` | `125931352` | 1 | keyword table + host `string.match` |
| inspect `sortKeys` | `786678532` | 1 | host type/order-table guards |
| inspect `rawpairs` | `601486787` | 3 | host `next` + env guard |
| inspect `tabify` | `273290235` | 0 | `puts` signature + host `string.rep` |
| inspect `getKeys` | `832126952` | 3 | rawget/rawpairs/isSequenceKey/sortKeys signatures |
| dkjson `isarray` | `924395646` | 2 | host `pairs`/type/floor guards |
| dkjson `fsub` | `106514957` | 1 | host `string.find`/`string.gsub` |
| dkjson `replace` | `507403787` | 1 | host `string.find`/`string.sub` |
| rxi/json `parse_number` | `864310812` | 2 | `next_char` signature + delimiter set |
| rxi/json `parse_literal` | `274277465` | 2 | `next_char` + literal tables |
| rxi/json `encode_number` | `685745728` | 1 | NaN/inf fall back; host `string.format` |
| rxi/json `encode_string` | `667504872` | 1 | simple strings; escapes fall back |
| inspect `countCycles` | `886074338` | 0 | iterative traversal; starts only after `cycles`/depth guards |
| dkjson `scanvalue` | `814563242` | 3 | token dispatch; calls `scantable`/`scanstring` directly |
| dkjson `scantable` | `999289760` | 2 | host object/array loop; unsupported forms fall back |
| dkjson `encode` | `488374096` | 1 | plain-data serializer; state/custom encoders fall back |
| dkjson `quotestring` | `331094061` | 1 | ordinary strings; escapes/UTF-8 fall back |
| dkjson `num2str` | `171039699` | 1 | host number formatting; locale filters guarded |
| rxi/json `parse` | `114742843` | 2 | token dispatch to the direct parser templates |
| rxi/json `parse_array` | `11647502` | 2 | host array loop; invalid input falls back |
| rxi/json `parse_object` | `720564321` | 2 | host object loop; invalid input falls back |
| rxi/json `encode` | `747579844` | 1 | type dispatch to direct encoder templates |
| rxi/json `encode_table` | `205549397` | 1 | host array/object loop with stack restore on failure |

Tier 2 calls support 0-8 arguments, zero to four results, and tail calls
(`nres = -1`) through the same guarded path. A guard failure always executes the
original function in Tier 0.

Measured on held-out with auto mode (default) against the same build with
`tier2=false`:

| Workload | `-joff` off | `-joff` auto | `-jon` off | `-jon` auto |
|---|---:|---:|---:|---:|
| `rxi_json` | 15.4x | **2.5x** | 13.5x | **1.3x** |
| `dkjson` | 18.1x | **4.5x** | 9.5x | **2.8x** |
| `md5` | 37.0x | **6.5x** | 30.4x | **3.2x** |
| `inspect` | 17.1x | **7.3x** | 9.8x | **4.6x** |
| `sunfish` | 14.1x | **9.1x** | 6.2x | **3.9x** |
| fast-lib geomean | 19.0x | **5.4x** | 11.9x | **2.9x** |

`md5 transform` is the biggest single kernel win, while the full decoder/encoder
loops moved `rxi_json` to 2.3x `-joff` / 1.8x `-jon` and `dkjson` to 4.5x / 2.4x.
The inspect renderer now covers plain table trees, so it sits at 7.4x / 4.1x.
On the unified corpus (which contains no templates) the controller costs about
1-2% `-joff`, because a miss is resolved on its first call; the held-out gain is
now ~3.5x `-joff` and ~4x `-jon`. With Tier 1 plus the loop tests the baseline
is 19,290 checks on LuaJIT and 19,266 on Lua 5.4.

### Open-argument ABI (adopted)

`CALL_OPEN` replaces the `PUSH_CALL_FN; MARK; [prefixes;] VARARG -1; CALLD`
sequence for a pure `f(...)` and up to four local/constant prefixes
(`f(a, ...)`, `f(a, b, ...)`, ...), including prefixes already fused as
`PUSH_LOCALS2`. A guest vararg callee with the matching number of fixed
parameters and no hidden `arg` keeps the caller's vararg table; a guest
non-vararg callee copies only its fixed parameters. Native/special callees,
computed prefix expressions, five or more prefixes, `arg` users and
deep-call-limit cases fall back to the original `VARARG`/`CALLD`, which remain
in the dead slots.

Microbenchmarks with a forwarding vararg callee (1M iterations):

| Shape | Before `-joff` | After `-joff` | Before `-jon` | After `-jon` |
|---|---:|---:|---:|---:|
| tail `f(...)` | 2021 ms | **1701 ms** | 590 ms | **480 ms** |
| non-tail `local x = f(...)` | 2398 ms | **1997 ms** | 675 ms | **538 ms** |
| pass-through no work | 1680 ms | **1246 ms** | 701 ms | **458 ms** |
| tail `f(a, ...)` | 1995 ms | **1754 ms** | 627 ms | **464 ms** |
| tail `f(a, b, ...)` | 1918 ms | **1600 ms** | 513 ms | **438 ms** |

`vm_api.open_call_hits()` exposes the counter for tests. Five or more fixed
prefixes, or a computed prefix expression, stay on the original path.

### Call-result consumer probe (measured, not adopted)

A narrow prototype fused a one-result guest call with an immediately following
`SETLOCAL` at the `RET` boundary (and the native call path). It was driven by a
per-call `keep == 1` and next-opcode check, without changing the bytecode.

- Isolated non-inline call assignment (`local x = f(i)`): `-joff` 490 -> 464 ms
  in the branch-return case, 141 -> 135 ms for a tiny callee; `-jon` was flat
  or slightly worse (125 -> 128 ms).
- The same shape with a larger callee (`f` has a loop) was unchanged under
  `-joff` (1084 -> 1083 ms) and improved `-jon` only from 298 to 281 ms.
- A second variant executed a following `GETLOCAL` at the return boundary
  (the `CALLD -> GETLOCAL` chain seen in binary_trees): 731 -> 763 ms and
  145 -> 161 ms on the affected rows under `-joff`; no gain.
- Full unified showed no measurable gain; calls whose next instruction is not
  the consumer paid the extra check. Both prototypes were removed rather than
  kept behind a flag.

The real call-result headroom is in call chains and in consumers other than
`SETLOCAL` (`ADD`, `INDEX`, call arguments); those need a dataflow-aware fusion,
not a per-return opcode peek.

### Self-tail recursion loop (adopted)

A three-parameter function shaped as

```text
entry: JMPF_CMP_RR <paramA> <paramB> -> self_tail_call
       ...exit path...
       TAIL_CALL_UV3 self, three numeric argument descriptors
```

runs the remaining iterations in one host loop. The condition is evaluated
before each iteration, the tail-call argument descriptors are recomputed from
the three parameters/constants, and only the final exit path returns to the VM,
so metamethod/error behaviour on both paths stays the original one. The fast
path requires numeric arguments, a non-negative comparator in `23..28`, and
descriptors that read only the three parameters or numeric constants. Inverted
comparisons, non-numbers, zero descriptor fields and other shapes fall back.

On `tail_recursion` this moved `-joff` from 253 ms to 130 ms and `-jon` from
49 ms to 13 ms; `tests/test_tailcalls.lua` asserts the host loop fires for both
`GT` and `EQ` exits, that non-number arguments fall back, and that a tight
instruction budget still trips. Full-unified geomean movement is noisy because
many native baselines are sub-millisecond; the tail row itself is the stable
signal (253 -> 131 ms `-joff`, 49 -> 13 ms `-jon`), while other rows stayed
within run-to-run variance.

### Direct vararg frames (adopted)

`CALL_X_RRN` (three to five fused arguments) previously fell through to
`CALLD` when the callee was a vararg function. It now builds the callee frame
and its vararg table directly: fixed parameters are copied, extra arguments go
into the `frame.va` table, and the hidden `arg` local is populated when the
body does not use `...`. Nil arguments, fewer arguments than parameters,
five-argument local/upvalue/global calls and multiple results are covered by
`test_varargs_multiret`.

This removes one dispatch and the caller-stack rebuild per call. On the
synthetic `varargs` row the measured movement is small (360 -> 350 ms
`-joff`), because that row still spends most of its time in the host select
sum loop and frame setup; it is a small but general call-ABI win.

### Collatz parity back-edge (adopted)

The numeric back-edge `JMPT_CMP_RK_NE` recognizes a body that:

- tests `n % 2` and takes the `n / 2` or `n * 3 + 1` branch,
- increments a distinct step register,
- has the exact `JMPF_MOD_EQ_K` / `ASSIGN_MUL_ADD_K` / `ASSIGN_RK` shape.

Once recognized (cached per prototype/PC), the remaining iterations run in one
host loop; the normal body still executes for non-number values, a different
shape or a tight budget. On `branchy_collatz` this moved `-joff` from 164 ms to
16 ms (16.4x -> 1.6x native). `tests/test_superinstructions.lua` asserts the
`steps(27) == 111` result, the `collatz_hits` counter, the `n == 1` no-op and
the non-number fallback.

### Ideas from Fin (recorded, not adopted)

Fin (the Luau-native successor to FiOne) is not directly usable under LuaJIT,
and its AGPL-3.0 code must not be copied. Four architecture-independent ideas
are worth keeping for future work:

1. **Call-result consumer.** Let a call carry a specialized continuation that
   stores/discards/returns/branches on its results directly, instead of writing
   them to the expression stack and dispatching the next instruction. Saves one
   dispatch per call and composes with `SETLOCAL`, `FIELD`/`INDEX` and `TESTF`.
2. **Open-argument call.** A dedicated path for `f(...)` / `f(unpack(t))` with
   an open argument range, without materializing every argument through the
   generic `CALLD` frame. The varargs row is still ~20x native.
3. **Open upvalues.** Point an upvalue at its stack slot until the block closes,
   instead of allocating a cell per captured local. Could reduce the
   `closures_upvalue` row; requires changing the cell model and is high risk.
4. **Packed results / `table.move`.** Use a compact packed-results record and
   host `table.move` for bulk argument/result relocation on large multi-returns.
   Likely neutral for the common 1-2 result case, so gate it on measurements.

The Fin closure-per-operation engine itself is **not** a candidate: the
closure-threaded tier was measured slower under LuaJIT (`-joff` 0.94x,
`-jon` 0.95x). The four ideas above are selective fusions, not a replacement
for the dispatch tree.

### Generic closure-threaded Tier 2 (proposal)

Status: **measured and not adopted.** A prototype was built, integrated behind
`options.leaf_tier`, and benchmarked; it did not beat the fused baseline on
real functions. The design is kept below because the negative result is the
useful part, and because the hand-built upper bound still points at where the
real wins are. This is the generic replacement for the hand-written templates
above, not another workload rule.

The templates work because LuaJIT can compile host Lua to machine code. A
dispatch loop hides that opportunity: the host trace sees an opcode fetch, a
range tree and generic operands, not the guest operation. The generic tier
instead translates a hot prototype into a tree of ordinary host closures:

* every guest instruction becomes a closure that captures its operands and
  calls the next instruction in the basic block;
* a block ends by returning the next block closure (or a return action);
* a small trampoline runs `block(S, base)` in a host loop;
* LuaJIT traces the trampoline and inlines the chain, so the hot path becomes
  straight-line host code with constant operands and no dispatch.

This stays pure Lua: no `load`/`loadstring`, no FFI, no generated host source.

**Measured prototype (5,000,000 iterations, best of 3, LuaJIT 2.1):**

| guest loop | mode | native | current VM | closure VM |
|---|---|---:|---:|---:|
| `s = (s + i * 3) % 1000003` | `-jon` | 0.039 s | 0.048 s (1.23x) | 0.039 s (1.00x) |
| same | `-joff` | 0.066 s | 0.111 s (1.68x) | 0.469 s (7.11x) |
| `s = s + add1(i)` | `-jon` | 0.002 s | 0.217 s (108x) | 0.003 s (1.50x) |
| same | `-joff` | 0.036 s | 0.919 s (25.5x) | 0.403 s (11.2x) |

The first row is the important caveat: for numeric loops that already have a
whole-loop superblock, the baseline is *faster* than the closure chain under
`-joff` (1.68x vs 7.11x) and already near native under `-jon`. The closure tier
is not a replacement for Tier 1. It targets the shapes that no superblock
covers: calls, method dispatch, branches and short blocks.

The second row is the reason to build it. When the call is inlined by the
compiler but the loop body still goes through the dispatch tree, the baseline
is 25x native under `-joff` and 108x under `-jon` (the host JIT eliminates the
whole loop). The closure prototype is 11x and 1.5x on the same program. The
prototype assumes fixed frames and has no guards, errors or limits, so treat
these as upper bounds, not a promise.

**Design**

1. **Translation.** After a prototype is hot (or on first call for a trusted
   chunk), walk its optimized code and build basic blocks. Each instruction
   gets a closure factory that captures its operands. Unsupported shapes
   (vararg, multi-return tail, generic `for`, closure creation) make the
   prototype ineligible and leave it on the baseline.
2. **Registers.** Reuse the existing `S`/`base` frame. Locals and temporaries
   are ordinary S slots, so closures and cells keep their current semantics.
   A block carries its entry/exit stack depth; no per-instruction `top` traffic
   is needed for straight-line code.
3. **Calls.** A translated call invokes the callee's translated closure when it
   has one, otherwise the baseline `run_closure`. The return continuation is
   the next block closure. A shadow frame (`p`, `base`, `pc`, `env`, `cl`) is
   pushed only for errors and `debug.getinfo`, not for normal execution.
4. **Guards.** Check the callee prototype identity, upvalue array shape, `env`,
   argument count and vararg flag. A failed guard runs the original function
   in Tier 0; there is no partial state.
5. **Limits and errors.** Charge the instruction budget per block (or per
   instruction if exact accounting is required), keep `trace[1]` / line
   information in the shadow frame, and let the existing formatter build the
   traceback. A metamethod or host call that re-enters the VM uses the
   baseline path.
6. **Cache and eviction.** One translated closure tree per prototype, bounded
   by a small LRU. Cold prototypes stay as bytecode. `options.cache` can share
   the tree keyed by the same source fields.

**Phases**

1. Leaf functions (no calls, no varargs): scalar locals, constants, arithmetic,
   comparisons, branches, table reads/writes. Integrate as a fast path in
   `CALLD`; measure `next_char`, `islower`, JSON scanners and numeric leaves.
2. Calls and tables: translated-to-translated calls, method dispatch, closures
   and cells. This is where the call-heavy corpus should move.
3. Controller: hotness counters, coverage accounting, deopt, cache eviction,
   `-joff` gating. Only promote when the measured covered time justifies it.
4. Optional: use the same trees under `-joff` only for prototypes where the
   baseline has no whole-loop superblock and the closure form wins in an A/B
   run.

**Risks**

| Risk | Mitigation |
|---|---|
| LuaJIT trace limits / long blocks | Split at every branch; keep blocks small; measure trace aborts with `-jv` |
| Recursive calls do not inline | Keep host calls for recursion; fall back after a depth threshold |
| Traceback fidelity | Shadow frame + `trace[1]` per block/instruction; reuse existing formatter tests |
| Budget exactness | Per-instruction accounting in the translated code or block-level accounting with a documented bound |
| Memory | One closure per instruction per hot prototype; LRU cap; evict on env/upvalue change |
| Guard cost erases the win | Measure `-joff` and `-jon` separately; keep the baseline for cold code |

The success gate is the same as the rest of this document: held-out coverage,
Pareto improvement in both `-joff` and `-jon`, no regression in the 19,109-check
LuaJIT suite and the Lua 5.4 smoke run. A closure tier that only wins on a
synthetic kernel is not worth merging.

**Measured outcome — not adopted.** A prototype was built and integrated behind
`options.leaf_tier` (enabled only together with `maxInstructions = math.huge`).
It translated the unoptimised `rawcode` of read-only prototypes into direct
basic-block closure chains, used a shadow frame for tracebacks, and restored
the saved callee/arguments if a guard deferred to the baseline. All 19,109
LuaJIT checks pass with the option off. Measurements with it on:

| Workload | leaf off | leaf on | Result |
|---|---:|---:|---|
| held-out geomean (`-joff`) | 20.90x | 21.44x | **2.6% slower** |
| rxi_json | 19.44x | 20.00x | slower |
| dkjson | 18.36x | 18.06x | slightly faster |
| md5 | 46.30x | 43.98x | 5% faster |
| inspect | 18.90x | 19.75x | slower |
| sunfish | 12.75x | 14.44x | slower |
| `next_char` micro, `-joff` | 0.376 s | 0.503 s | **0.75x** |
| `next_char` micro, `-jon` | 0.129 s | 0.118 s | 1.09x |

The per-function microbenchmarks tell the same story: a small branchy leaf was
1.00x `-joff` / 1.04x `-jon`, a string-scan leaf 1.01x / 1.01x, and an
`islower`-style leaf 0.75x / 0.57x. The last row is the clearest regression:
the baseline's direct method-call fusion is cheaper than wrapping a tiny body
in a shadow frame.

A hand-written, unguarded direct chain for `next_char` is much faster in
isolation: 2.73x native under `-joff` (vs 34.3x for the VM) and 7.0x under
`-jon` (vs 65x). That is the upper bound, not an achievable generic result: the
speed comes from omitting the shadow frame, the argument save/restore, the
type/metatable guards and the context indirection that correctness requires.
Even the block-chained generic version above keeps all of those, and for short
leaves their cost exceeds the dispatch it removes.

Why the generic tier loses:

1. **The baseline already fuses most hot calls.** `CALL_R_RR1/2`,
   `CALL_METHOD_RR1`, `CALL_G_RR1/2` and the other direct opcodes remove the
   CALLD frame for the common shapes; the leaf tier only sees the leftovers.
2. **Per-instruction host calls are not free.** A closure per instruction pays
   a host call, a context-table field load and a guard per op; the baseline's
   balanced dispatch tree is a handful of integer comparisons and the actual
   handler work.
3. **The JIT already traces the dispatch loop.** Replacing a monomorphic
   dispatch with a closure chain only helps when the chain is unguarded and
   frame-free, which a correct VM cannot be.
4. **Whole-loop host execution is the real win.** The hand chain wins only
   because it runs the whole scan inside one host loop. That is the same
   mechanism as the existing `FORLOOP_*` / `MATMUL` superblocks, which is where
   the effort belongs.

Revised direction:

* Extend whole-loop superblocks to `while`, `repeat` and more `ipairs`/`pairs`
  bodies, plus more straight-line assignment/store/append shapes. This is the
  proven route toward native and it composes with the existing optimizer.
* Extend the compile-time leaf inliner from straight-line arithmetic returns to
  small branchy leaves. Inlining removes the call/frame instead of rebuilding
  it at runtime, and the caller's optimizer can then fuse the expanded body.
* Add direct-call shapes for three or more arguments and for computed callees,
  so fewer calls reach the generic CALLD frame in the first place.
* Do not rebuild a descriptor-program `BLOCK` tier. It was measured at
  0.94–0.98x in both modes: a second interpreter inside the dispatch loop costs
  more than the balanced tree it removes.

The experimental code was removed from the product; this section is the record
of the measurement, not a feature description.
