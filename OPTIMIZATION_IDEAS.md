# GoogiVM: план кратного ускорения — implementation handbook

**Назначение:** самодостаточная инструкция для агента-реализатора. Не требует
контекста переписки. Каждая идея имеет статус, точные якоря в коде, первый
срез, acceptance gates и подводные камни.

**Продукт:** `custom_loadstring_full.lua` (единственный файл, ~15k строк).
Все якоря ниже — имена функций + grep-паттерны; номера строк приблизительны
и плывут после каждого edit. Всегда проверяй актуальную позицию через grep.

---

## 0. Как работать с этим документом

### Жёсткие ограничения (НЕ нарушать)

- Pure Lua, без зависимостей. **Запрещены** в продукте: `load`, `loadstring`,
  FFI, `debug`, `io`, `os`. Это продукт, не стиль: гостевой код не должен
  порождать/загружать хостовый код.
- Дефолтный env пустой: `nil` env = свежая пустая table, НЕ `_G`.
- Не ослаблять тесты. Тесты — единственная гарантия PUC-совместимой семантики.
- API: `custom_loadstring(source, env, options) -> fn | nil, err`. Второй
  return — `vm_api` (тестовый хук). Сохранять документированный вызов.
- Семантика Lua 5.1 + LuaJIT 2.1 диалект (goto, `\z`, hex float). НЕ добавлять
  `//`, bitwise, `<const>`, `_ENV`, `table.pack` и т.д. (LuaJIT их отвергает).
- Evaluation order, `__index`/`__newindex`/арифметические метаметоды,
  left-to-right operands — неизменны.
- Captured locals = heap cells (`GETCELL`/`SETCELL`). Loop var может получать
  свежую cell на итерацию.
- Все execution limits (`maxInstructions`, `maxStack`, `maxCallDepth`,
  `maxArgs`, `maxReturns`, `maxCodeSlots`) сохраняются.
- Traceback: `sourceName:line` + interpreted trace. Inlined код сохраняет
  строки callee через `inline_sites`.

### Workflow (из AGENTS.md)

1. Воспроизвести на минимальном скрипте.
2. Добавить focused regression test.
3. Менять наименьшую релевантную секцию.
4. `luajit run_all_tests.lua` + `lua run_all_tests.lua` (5.4 smoke).
5. `luajit tools/dispatch.lua` после edit handler body; `--check` для verify.
6. Обновить README/TECHNICAL для user-facing изменений.

### Definition of done

- [ ] API compatible.
- [ ] Regression test добавлен/обновлён.
- [ ] `luajit run_all_tests.lua` passes (baseline **19,295** checks).
- [ ] `lua run_all_tests.lua` passes (baseline **19,271** checks).
- [ ] No new dependencies / forbidden host calls.
- [ ] Peephole jump targets, dead slots, skip lengths correct.
- [ ] `luajit tools/dispatch.lua --check` passes.
- [ ] README/TECHNICAL updated if behavior changed.

### Протокол измерений (обязателен для каждого изменения)

- Benchmark suites **local-only** (не tracked). Мерить против saved local
  baseline на ТОМ ЖЕ хосте, не против исторических чисел.
- Interleaved A/B, best-of-3. Single runs шумят ±2% (-joff) и гораздо больше
  (-jon, JIT warmup). Под -jon разброс между процессами может быть 20-60% —
  не доверять одному прогону, сравнивать затронутую строку, не geomean.
- Gate: улучшение ≥2% geomean ИЛИ ≥2x на затронутой строке; no regression >2%
  на остальных (-joff). Под -jon — Pareto, не regression на covered shapes.
- Dispatch count: `vm_api.numeric_fast_hits()`, `whole_loop_hits()`,
  `collatz_hits()`, `tail_loop_hits()`, `open_call_hits()`, `tier2_hits()`.
  Тест должен assert'ить, что fast path FIRES, не только что результат верен.
- Coverage math: `speedup ≈ 1 / ((1-c) + c/s)`, c = доля dynamic time в
  specialized code, s = speedup там. 10x при 5% coverage ≈ ничего.

### Ключевые якоря в продукте (grep anchors)

| Что | Anchor | ~Строка |
|---|---|---|
| Dispatch loop head | `while true do` + `trace[1] = pc` | 4095 |
| CALLD handler | `op == 33` | 4421 |
| FORLOOP_MOV handler | `if op == 110 then` | 5714 |
| FORLOOP_FAST handler | `op == 120` | 6423 |
| ASSIGN_RR handler | `op == 154` | 7214 |
| JMPF_MOD_EQ_K handler | `op == 119` | 5959 |
| `try_numeric_fast` (shapes 1-9) | `local function try_numeric_fast` | 2495 |
| `try_whole_loop` (TFOR) | `local function try_whole_loop` | 2251 |
| `collatz_info` (cache pattern) | `local function collatz_info` | 3912 |
| `branchy_parity_info` (NEW) | `local function branchy_parity_info` | 3955 |
| `tail_loop_info` | `local function tail_loop_info` | 3861 |
| `make_closure` wrapper (host entry) | `local function make_closure` | 3324 |
| `const_return_info` | `local function const_return_info` | 3487 |
| `raw_call_info` | `local function raw_call_info` | 3552 |
| `try_raw_call` | `local function try_raw_call` | 3627 |
| `tier2_try` / `hybrid_match` | `local function tier2_try` | 1761 |
| `TIER2_HOT` (=8) | `local TIER2_HOT` | 66 |
| `special_native` | `local special_native` | 1822 |
| `protected_call` | `local function protected_call` | 3198 |
| `optimize_code` | `local function optimize_code` | 10747 |
| Inliner expansion loop | `for p = 1, proto.rawncode - 11, 4 do` | 14116 |
| `inline_sites` insertion | `fc.inline_sites[#fc.inline_sites` | 14149 |
| `simple` leaf detection | `local simple = false` | 14597 |
| FOP table | `CALL_OPEN = 129` / `TAIL_CALL_UV3 = 234` | 1999/2084 |
| `vm_api` counters | `whole_loop_hits = function()` | ~15680 |

---

## 1. Текущее состояние и свежий baseline

После реализации branchy-parity runner (см. §2). Замер: LuaJIT 2.1.1720049189,
Windows, best-of-3 interleaved, дефолтные лимиты, tier2=auto.

| Workload | -joff ratio | -jon ratio | Доминирующая стоимость | Статус |
|---|---:|---:|---|---|
| `arith_int` | 1.69x | 1.19x | superblock покрыт | ✅ почти натив |
| `branchy_parity` | **2.67x** | **1.40x** | whole-loop runner | ✅ IMPLEMENTED (§2) |
| `calls_2arg` | 2.43x | ~1x | leaf inline покрыт | ✅ почти натив |
| `call_loop_branchy` | **39.9x** | **51.7x** | frame push/pop + dispatch тела | 🔴 idea 1a/2 |
| `calls_method` | **18.8x** | ∞ | frame + alloc + dispatch | 🔴 idea 1b/2 |
| `metatable_add` | **13.0x** | ∞ | host-entry re-entry на каждую op | 🔴 idea 4 |
| `table_construct` | **12.3x** | ∞ | alloc + dispatch (JIT sinks) | 🔴 idea 2 |
| `tail_recursion` | 11.9x | ∞ | self-tail runner есть | 🟡 натив JIT сворачивает |
| `recursion_fib` | **36.3x** | **41x** | frame на каждый вызов | 🔴 idea 1b/2 |
| `closures_upvalue` | 11.5x | 39x | alloc closure + frame | 🔴 idea 2 |
| `varargs` | **~4.5x** | **~5x** | frame + select dispatch | 🟢 sum fold (idea 5) |
| `quicksort` | **15.9x** | 8.1x | frame + while scan dispatch | 🔴 idea 1b/3 |
| `binary_trees` | **24.8x** | 10.9x | frame + alloc | 🔴 idea 1b/2 |
| `pairs_loop` | 6.0x | 2.0x | TFOR runner покрыт | ✅ почти натив |
| `sort_comparator` | **11.3x** | 9.5x | host-entry re-entry на сравнение | 🔴 idea 4 |

∞ = натив JIT полностью свернул цикл (allocation sinking / constant folding).
Это **структурный** разрыв: закрывается только превращением гостевого кода в
хостовый (idea 2 closure tier / templates / whole-loop runners), НЕ
микрооптимизацией dispatch.

### Подтверждённые экспериментальные факты

1. **Per-instruction фиксированные издержки малы.** Удаление `trace[1]=pc` +
   budget check даёт 2–5% в обоих режимах. Tier-3 «убрать лимиты» сам по себе
   НЕ 2–4x. Узкое место: dispatch tree + handler work + frame management.
2. **JIT trace audit (idea 6): runtime aborts НЕТ на call-heavy.** `-jv` на
   `call_loop_branchy` и `quicksort`: dispatch loop (line 4095) успешно
   трассируется; NYI `FNEW`/`UCLO` только в КОМПИЛЯТОРЕ. Разрыв 40-50x под
   -jon структурный (JIT компилирует интерпретатор, не гостевую программу).
   Idea 6 НЕ рычаг для топ-разрывов. Остаточный audit: string/pcall-heavy.
3. **Whole-loop runner = доказанный кратный путь.** branchy_parity: 298→32ms
   (-joff, 9.3x), 67→7ms (-jon, 9.6x). Реализовано (§2).

---

## 2. REFERENCE PATTERN: реализованный branchy-parity runner

**Статус: ✅ IMPLEMENTED.** Это шаблон для добавления новых whole-loop shapes
(idea 3). Изучи его перед тем, как добавлять другие runners.

### Что распознаётся

`for i = start, limit, step do if i % k == c then acc = acc <op1> i else acc = acc <op2> i end end`

Скомпилированный shape (offsets от body start `b = C[pc+3]`):

```
b:      JMPF_MOD_EQ_K (119)  A=loopvar_reg, B=K_idx(modulus), C=K_idx(cmp)
        true → b+24, false → C[b+14]
b+24:   ASSIGN_RR (154)      then-arm: dest=C[b+25], src=C[b+26], op=C[b+28]
b+40:   JMP (32)             target=C[b+41] == pc (back-edge)
b+44:   ASSIGN_RR (154)      else-arm: dest=C[b+45], src=C[b+46], op=C[b+48]
b+60:   == pc                FORLOOP_MOV (110) back-edge
```

ASSIGN_RR operand layout: `C[pc+1]`=dest reg, `C[pc+2]`=src reg,
`C[pc+4]`=operator kind (13=ADD,14=SUB,15=MUL,16=DIV,17=MOD,18=POW,19=CONCAT).
Fused op покрывает 4 slots → `pc += 16`.

JMPF_MOD_EQ_K layout: `C[pc+1]`=reg, `C[pc+2]`=K idx modulus, `C[pc+3]`=K idx
cmp, `C[pc+14]`=else target, true → `pc+24` (6 slots).

### Реализация (3 части)

1. **`branchy_parity_info(p, pc)`** (~3955): single-entry cache на прототипе
   (`p.branchy_pc`, `p.branchy`), паттерн как `collatz_info`. Проверяет shape
   (~10 сравнений), кэширует `false` для non-matching. Возвращает
   `{acc, op1, op2, mk, mc, b}` или nil. Guards: ops 13-18 (numeric),
   modulus/cmp numeric, mk≠0, src==loopvar, mod-reg==loopvar, same dest/src
   в обоих arms, JMP target==pc, else target==b+44.

2. **FORLOOP_MOV handler (op 110)**: inline cache check (НЕ function call на
   каждой итерации!):
   ```lua
   local bi
   if p.branchy_pc == pc then bi = p.branchy or nil
   else bi = branchy_parity_info(p, pc) end
   if bi then
       -- guard: type(acc)=="number", acc/var не alias control regs (r..r+2),
       --        acc ~= var
       -- host loop: while j<=limit (step>0) / j>=limit (step<0)
       --   budget-1 per iteration; if j%mk==mc then op1 else op2; S[varreg]=j
       -- S[accreg]=acc; S[r]=last; pc=pc+4
       -- guard fail → S[r]=idx; S[varreg]=idx; trace[1]=bi.b; pc=bi.b
   else
       -- normal path: S[r]=idx; S[base+C[pc+2]]=idx; pc=C[pc+3]
   end
   ```
   **Критично:** inline cache check. Function call на каждой итерации дал
   +18% регрессию на `closures_upvalue` под -joff. Inline = 1 comparison +
   1 table read для cached path.

3. **Regression tests** (`tests/test_superinstructions.lua`, +5 checks):
   correctness (s=50 для 1..100), variant (i%3==1, mul/add), negative step,
   budget trip (maxInstructions=50), `numeric_fast_hits()` fires.

### Шаблон для добавления НОВОГО whole-loop shape

1. Скомпилировать целевой цикл, dump через `vm_api.prototype(fn).code`
   (см. temp `dump_shape.lua`). Определить LIVE opcodes и offsets (dead slots
   пропускать: fused op покрывает N slots, следующий live = pc + 4*N).
2. Написать `<shape>_info(p, pc)` с single-entry cache (паттерн collatz/
   branchy). Recognizer проверяет opcodes + operand consistency + register
   non-aliasing. Кэшировать false для non-matching.
3. В соответствующем FORLOOP/TFOR handler: inline cache check + host loop.
   Host loop: operands в locals, budget-1 per iteration, S writes для control
   var + dest, `trace[1]=body`, `numeric_fast_hits++`. Guard fail → re-enter
   body для ТЕКУЩЕЙ итерации (guest error line + metamethod order preserved).
4. `luajit tools/dispatch.lua` (regenerate tree). `--check`.
5. Regression test: correctness + variant + fallback + budget + hit counter.
6. A/B замер: затронутая строка ≥2x, остальные -joff ±2%.

### Инварианты whole-loop runners (НЕ нарушать)

- Guard на plain table (`getmetatable(t)==nil`), numeric operands. Non-number
  / metatable → re-enter original body для текущей итерации, НЕ пропускать.
- Register collision: acc/dest не должны alias control regs (r, r+1, r+2)
  друг друга. Проверять ДО входа в host loop.
- Budget: charge per iteration. `maxInstructions` должен trip внутри host loop.
- `trace[1]` = body start перед host loop (error line fidelity).
- Control var write: `S[r]=last` после loop (last valid index, не exited).
- Loop var dest: `S[varreg]=j` внутри loop (для чтения после цикла).
- Metamethod order: host operators в runner те же, что в guest body. Numeric
  ops на numbers не вызывают метаметоды (Lua 5.1: table+number НЕ зовёт __add).

---

## 3. IDEA 4: host-entry fast path для метаметодов/callbacks

**Статус: ✅ IMPLEMENTED (первый срез + fixed expression templates).**
**Замер: `metatable_add` 37→16 мс (2.3x -joff), `sort_comparator` 130→63 мс
(2.1x -joff); -jon: 13→4.75 мс и 118→30 мс. Реализация: `host_fast` в
wrapper'е `make_closure` (const-return → shape template → raw scratch body),
шаблоны `host_shape_info`/`host_shape_run`, счётчик `vm_api.host_fast_hits()`.
Формат ошибок и лимиты сохранены: shape guard фейлится до side effects, budget
и return-limit фолбэчатся в run_closure.**
**Ожидаемый прирост: 2–4x на `metatable_add`, `sort_comparator`.**

### Корневая причина (подтверждено чтением кода)

`make_closure` wrapper (~3326) — это host entry. Когда гостевое closure
вызывается ИЗ ХОСТА (метаметод `__add`, компаратор `table.sort`, native
callback), wrapper делает:
```lua
if info[4] and active_trace then
    return run_closure(closure, nil, ...)   -- полный VM entry
end
local result = pack(pcall(run_closure, closure, trace, ...))
```
**Wrapper МИНУЕТ все CALLD fast paths** (`const_return_info`, `try_raw_call`,
`tier2_try`). Они существуют только в guest CALLD handler (op 33). Поэтому
тривиальное тело (`return a<b`, `return {v=a.v+b.v}`) платит полный context
pool + frame setup + dispatch tree + RET на КАЖДЫЙ вызов из хоста.

`metatable_add`: каждый `x+y` → host `+` → `__add` guest closure → wrapper →
полный run_closure entry. `sort_comparator`: каждое сравнение → wrapper →
entry (345ns по HYBRID.md против ~20ns native call = 17x голова).

### Первый срез (bounded, дешёвый)

Добавить fast-path checks в wrapper (или общий entry helper, который используют
и CALLD, и wrapper):

1. **`const_return_info(proto)`**: тело = только константы + RET → ответить
   без frame. Уже существует, вызывается в CALLD.Reuse в wrapper.
2. **`raw_call_info` / `try_raw_call`**: straight-line тело ≤12 instructions
   (≤7 field-heavy) → исполнить без frame. Проверить покрытие: компаратор
   `return a<b` = GETLOCAL,GETLOCAL,LT,RET — покрывает ли raw_call LT? Если
   нет — расширить `raw_call_info` на comparison+RET. `__add={v=a.v+b.v}` =
   FIELD reads + NEWTABLE + arithmetic + RET — может превышать 7; проверить.
3. **`tier2_try`**: guarded template, если есть. Reuse hotness controller.

### Подводные камни

- **Error semantics:** wrapper форматирует ошибки сам на host boundary
  (`sandbox_error`), или bubbling к outer pcall если `active_trace`. Fast path
  должен сохранить это. `try_raw_call` aborts ДО commit на unsupported op →
  fallback на run_closure. const_return не может error. tier2 guard fail →
  fallback.
- **Budget:** limits per-prototype. Wrapper entry сейчас читает их через
  run_closure. Fast path должен charge budget (const_return.cost,
  raw_call per-instruction, tier2 used).
- **Multi-return:** wrapper возвращает `unpack(result, 2, result.n)`. Fast
  path должен вернуть правильное число значений (nres semantics).
- **`info[4]` fast flag:** только inner closures (не root chunk). Fast path
  применять когда `info[4]` true.
- **`try_raw_call` контекст:** он рассчитан на CALLD (S, fpos, ret_sp).
  Для wrapper нужен минимальный S/frame context или адаптация. Это основная
  работа среза. Альтернатива: вынести общий `fast_call_body(cp, fci, args...)`
  helper, используемый обоими.

### Acceptance gate

- `metatable_add`, `sort_comparator`: ≥2x -joff, no regression others.
- Regression test: guest closure вызванный из хоста (метаметод, sort) даёт
  тот же результат + error line, что и через CALLD. Hit counter (новый
  `vm_api.host_fast_hits()` или reuse).
- All suites green.

### Якоря

`make_closure` (3324), `const_return_info` (3487), `raw_call_info` (3552),
`try_raw_call` (3627), `tier2_try` (1761), CALLD fast paths (`op == 33`,
4444-4607), `sandbox_error` (3184), `protected_call` (3198).

---

## 4. IDEA 1a: расширить compile-time inliner на branchy leaves

**Статус: ✅ IMPLEMENTED (первый срез, canonical if/else).**
**Замер: branchy_mod 346→137 мс (-joff), 74→36 мс (-jon); branchy_cmp
283→128 / 69→31 мс. Реализация: `simple` + `branchy` детект canonical shape
(1 JMPF + 1 interior RET 1 + 1 JMP на exit, ≤24 raw instructions), pc-map и
ремаппинг JMP/JMPF в `try_inline_call`; interior RET 1 → JMP на общий
continuation, финальный RET 1 fallthrough, trailing RET 0 опускается.
Остальные CFG (goto, nested/partial branches, calls, tables, locals) фолбэчатся
в обычный CALLD. Тесты: `tests/test_superinstructions.lua` (branchy block).**
**Ожидаемый прирост: 2–4x на `call_loop_branchy` (39.9x/51.7x).**

### Корневая причина

Compile-time inliner покрывает ТОЛЬКО straight-line arithmetic leaves
(`simple` detection ~14597): нет ветвлений, вызовов, table-доступов, locals;
тело = `return <arith expr>`. `call_loop_branchy`'s `f(x) = if x%2==0 then
x/2 else x*3+1 end` НЕ инлайнится (есть if) → полный frame на каждый вызов.

Evidence: `calls_2arg` (leaf inline покрыт) = 2.43x против
`call_loop_branchy` (не покрыт) = 39.9x. Разница 16x только от inline.

### Первый срез

Расширить `simple` + expansion loop на **single if-then-else с arithmetic
arms** (без вызовов, table, locals, cycles):

1. **`simple` detection (~14597):** разрешить `JMPF`/`JMP`/`TESTF`/`TESTT`/
   `JMPF_CMP_*` opcodes, если arms ограничены арифметикой на params/constants
   и тело заканчивается RET 1. Ограничить размер (fuel, например ≤20 raw
   instructions). Сохранить остальные guards (no vararg, upvals capture
   enclosing local).
2. **Expansion loop (~14116):** сейчас эмитит линейно, jump targets НЕ
   remap'ятся (simple исключает branches). Добавить:
   - pc-map: `map[rawcode_p] = emitted_pc` для каждого slot (NOP skipped).
   - Handle JMP/JMPF/TESTF/TESTT/JMPF_CMP_*: remap target operand через map.
   - Two-pass: сначала emit все instructions (запоминая map), потом patch
     jump targets. ИЛИ emit с placeholder + patch после.
3. **`inline_sites` (~14149):** range должен покрывать ВСЁ expanded body
   (start..finish) для traceback. Callee lines сохраняются.
4. **`has_inline` / CALLD C=2:** caller с inline помечается `has_inline`;
   вызовы к нему компилируются с C=2 (frame retained для error trace).
   Сохранить.

### Подводные камни

- Jump target remapping: fused ops в callee rawcode? Нет — inliner работает
  с RAWCODE (pre-optimizer), там base opcodes. Targets = rawcode pc. Map
  rawcode pc → caller emitted pc. NOP slots skipped → map не линейный.
- Evaluation order: arms исполняются в исходном порядке. Short-circuit
  and/or внутри leaf — пока НЕ поддерживать (только if).
- Register allocation: args remap'ятся в caller registers/constants.
  Temporaries callee — выше caller maxreg. `freereg` на statement boundary.
- Traceback: error внутри inlined arm должен дать callee line. inline_sites
  + synthetic frame (уже есть механизм).
- Recursion: leaf по определению не рекурсивен. fib НЕ leaf (есть call) —
  idea 1a его не покроет. Не пытаться.

### Acceptance gate

- `call_loop_branchy`: ≥2x -joff. Differential test: branchy leaves
  (if с arithmetic arms) против native на корпусе inputs.
- Regression: error line внутри inlined arm; upvalue capture; nested if
  (если поддерживается); fuel cap.
- No regression на `calls_2arg`, `arith_*`, corpus geomean.
- All suites green.

### Якоря

`simple` detection (14597), expansion loop (14116), `inline_sites` (14149),
`inline_upval_local`, `emit_local_get`/`emit_local_set`, `addk`, `has_inline`
usage в parse_call (~14079 pre-edit, grep `has_inline`).

---

## 5. IDEA 1b: runtime monomorphic call-site specialization

**Статус: 🟡 OPEN, два дешёвых варианта измерены и ОТВЕРГНУТЫ (2026-12-07).**
**Приоритет 4 (после 1a). Сложнее, generic.**
**Ожидаемый прирост: 2–4x на call-heavy (fib, binary_trees, quicksort, OOP).**

### Отрицательные результаты (не повторять)

1. **Frame-free branchy leaf через rawcode-интерпретатор.** Расширение
   `raw_call_info`/`try_raw_call` на `JMP`/`JMPF` + несколько `RET` для
   `if ... then return a else return b end`. Замер (`n=200000`, 3 тела:
   `max`, `clamp`, `isodd`, компиляторные inliner'ы IDEA 1a не покрывают эти
   формы): `-joff` 0.90x / 0.97x / 1.13x, `-jon` 1.00x / 1.05x / 1.25x
   (регрессия). Причина: rawcode-интерпретатор платит expression-stack и
   ветвление на каждую инструкцию, тогда как frame-путь после `CALLD` уже
   идёт по fused-хендлерам. Не возвращать.
2. **Monomorphic inline cache на `CALLD`** (`p.ccf[pc]`/`p.cci[pc]`, guard по
   identity вместо `closure_info[f]`). Замер на `mono1`/`mono3`/`method`:
   1.00–1.05x и 0.92x под `-jon`. Слабая таблица в LuaJIT достаточно дешёвая;
   два array-lookup'а + ветка не выигрывают. Инфраструктуру счётчика hotness
   вводить только вместе с реальным inlining'ом, не отдельно.

**Вывод:** 1b не выигрывает от ускорения самого вызова. Выигрыш даёт только
удаление call boundary — встраивание тела callee в caller (и, как следствие,
превращение тела цикла с вызовом в recognisable whole-loop shape). Это
следующий слайс и он требует клонирования кода и remap операндов.

### Clone-inline: ЗАКРЫТО ЗАМЕРОМ (2026-12-07)

Полный механизм был реализован и проверен (клон как прототип функции целиком,
guard+fallback в байткоде, пролог, remap регистров/констант/jump-целей,
подмена `fci[1]`, откат при промахе guard'а; корректность на повторных
вызовах, поли-сайтах, multi-res, ошибках, бюджете). На обычных `CALLD` он
давал регрессию (1.2x/1.13x, под `-jon` до 2.2x): кадр уже дешёвый, guard и
пролог съедают выигрыш.

**Потолок механизма (решающий замер).** Ручное одноуровневое встраивание тела
`fib` в оба рекурсивных операнда — это ровно то, что дал бы clone-inline без
guard/пролога/сборки:

| fib(24) | plain | inline один уровень | ratio |
|---|---:|---:|---:|
| -joff | 60 ms | 56 ms | 0.93x |
| -jon | 16 ms | 15 ms | 0.94x |

7% — оптимистичный потолок. С реальными guard+прологом и ценой сборки клона
результат будет хуже. Для `quicksort`/`binary_trees`/`calls_method` тот же
вывод: их время — это **диспатч тела**, а не стоимость кадра.

**Вывод:** clone-inline не может закрыть разрыв; направление закрыто.
Разрыв в call-heavy workload'ах — это ~50 ns на инструкцию диспатча
(`arith only`: 34 ms/100k для ~6 операций против ~1 ms у натива), то есть
рычаг — IDEA 2 (closure-tier / плотность fused-операций / host-циклы), а не
встраивание вызовов. Whole-loop раннеры дают 5–10x именно потому, что убирают
диспатч, а не кадр.
### Механизм

Когда call-site мономорфен (один closure/prototype N раз), клонировать
ОПТИМИЗИРОВАННЫЙ bytecode caller'а, встроить тело callee (remap регистров,
upvalue→cell/baked ref, констант), повторно прогнать `optimize_code` +
whole-loop recognizer, патчить call-site. Guard = closure identity (одно
сравнение); mismatch → fallback на оригинал.

Это generic-аналог Tier-2 templates БЕЗ написания хостового кода: «хостовый
код» = существующие fused handlers + whole-loop runners. После встраивания
тело цикла становится recognizable shape → runner → почти натив.

### Дизайн

1. Hotness counter per call-site: в CALLD/fused call хранить `last_callee` +
   `hit_count` в per-prototype table keyed by pc. После `SPECIALIZE_HOT`
   (например 16) — specialization.
2. Clone caller prototype: copy code/consts/lines/updesc/maxreg. Оригинал =
   fallback.
3. Inline callee OPTIMIZED code: remap регистров в window выше caller maxreg;
   GETUPVAL/SETUPVAL → GETCELL/SETCELL (если callee local caller'а) или baked
   upvalue ref (guard closure identity). LOADK → merge consts. RET → omit/jump
   to continuation. Branches → remap targets. Calls внутри → recursive
   specialization с fuel.
4. Re-run `optimize_code` на merged code. Whole-loop recognizer видит тело
   без call boundary.
5. Patch call-site: JMP в clone или новый opcode `CALL_SPECIALIZED` с guard.
   Оригинал в dead slots = fallback.
6. Guard: `f == expected_closure`. Env/upvalue change → invalidate clone.
7. Traceback: reuse `inline_sites`. Budget: per-instruction как обычно.
8. Cache: bounded LRU per prototype.

### Подводные камни

- Рекурсия (fib, qsort): fuel limit, depth cap, fallback.
- Register clobber: descriptor API owns allocation; assertion на boundary.
- Metamethod/eval order: differential tests + __index/__newindex logging.
- Code size explosion: cap clone size, eviction, только hot sites.
- Vararg/multi-ret callee: не specialize для tails; keep stack form.
- Optimized code remap сложнее rawcode (fused ops, dead slots, skip lengths).
  Альтернатива: inline RAWCODE callee (как compile-time inliner) в clone,
  потом re-optimize. Проще и reuse'ит существующий expansion loop.

### Acceptance gate

- `recursion_fib`, `binary_trees`, `quicksort`, `calls_method`: ≥2x -joff.
- Guard fallback test: смена callee → оригинальный код, корректный результат.
- Dispatch count drop. All suites green. No regression >2%.

### Якоря

CALLD (4421), `optimize_code` (10747), inliner expansion (14116) как
reference для remap, `closure_info` weak map, `make_closure` (3324).

---

## 6. IDEA 2: lean closure-tier (block/fused-op granularity)

**Статус: 🔴 OPEN. Приоритет 5. Самый большой потенциал, самый сложный.**
**Ожидаемый прирост: 2–5x call/branch-heavy, 10x+ под -jon на сворачиваемых.**

### Жёсткое ограничение (честно)

Без `loadstring` НЕЛЬЗЯ синтезировать новый straight-line хостовый код.
Динамическая трансляция = либо data-driven интерпретация (BLOCK tier,
измерено 0.94-0.98x, ОТВЕРГНУТ), либо closure calls. Closure tier =
**per-fused-op closures с baked operands**, не «один closure с произвольным
straight-line телом». Выигрыш от:
(a) baked upvalues (no C[pc+k] fetch), host locals для temporaries (no S
    traffic), no dispatch tree;
(b) под -jon: JIT inlines monomorphic closure chain → straight-line machine
    code с baked constants;
(c) translated-to-translated calls: no VM frame, native varargs/multiret.

### Почему прежний прототип проиграл (НЕ повторять)

Прежний (HYBRID.md «Generic closure-threaded Tier 2»):
- транслировал **rawcode** → потерял все 195 фьюжнов и runners;
- **per-instruction** closures → 1 хостовый вызов на каждую base op;
- **shadow frame writes** на каждой инструкции;
- **argument save/restore** на каждом вызове;
- **per-instruction guards**;
- trampoline loop на каждой инструкции.

Upper bound (unguarded hand chain `next_char`): 2.73x натива -joff против 34x
VM (12x голова). Closure VM на call-loop: 1.5x натива -jon против 108x baseline
(72x). Концепция работает, когда overhead снят.

### Lean-дизайн (адресует каждый failure mode)

1. Транслировать **OPTIMIZED code**: fused op → 1 closure на 3-9 base ops.
   Whole-loop runner → closure с хостовым циклом внутри.
2. **Baked operands** as upvalues (constants, register indices). Registers =
   pooled array per prototype ИЛИ host locals для short-lived temporaries.
3. **Entry-only guards**: callee identity (call-site cache), arg count,
   upvalue cell shape. Metamethods работают через host operators naturally.
   Re-entry в VM для metamethod на guest closure = baseline path.
4. **Lazy trace**: `pc` upvalue обновляется на block boundary + перед raising
   op (upvalue write дешевле table write). Shadow frame только для error /
   debug.getinfo.
5. **No trampoline**: blocks chain via direct tail call `return next(S, base)`
   (LuaJIT TCO).
6. **Translated-to-translated calls**: прямой хостовый вызов, monomorphic →
   JIT inlines. Recursion: depth guard → baseline после K. Non-translated
   callee → run_closure.
7. **Native vararg/multiret**: host `...`, multiple returns. Baseline
   materializes через S/MARK/POP — translated просто возвращает.
8. **Budget**: per-op upvalue decrement (дешевле dispatch) или per-block с
   documented bound.
9. **Promotion gate**: hotness (reuse TIER2_HOT controller) + shape criteria
   (has calls/branches, NO whole-loop superblock coverage). НЕ промотировать
   covered shapes (baseline faster под -joff). Опционально A/B self-measure.
10. **Cache**: bounded LRU per prototype; eviction при env/upvalue change.

### Первый срез

Транслировать ОДИН hot leaf shape (branchy callee `f` из call_loop_branchy)
в closure chain за option flag. Замерить против baseline. Затем генерализовать.
Reuse tier2 registry (`hybrid_match`, `proto_sig`, `tier2_try`) для promotion.

### Подводные камни

- LuaJIT trace limits: split at every branch, keep blocks small, `-jv` audit.
- Per-op closure call overhead под -joff: fused-op granularity amortizes;
  measure. На covered superblocks baseline faster — gate.
- Traceback fidelity: pc upvalue + shadow frame on error; reuse formatter tests.
- Memory: 1 closure per fused-op per hot proto; LRU cap.
- Guard cost: entry-only; measure -joff/-jon separately.
- AGPL: Fin code НЕ копировать (идеи архитектурно-независимы).

### Acceptance gate

- Pareto improvement в обоих режимах на uncovered call/branch-heavy.
- No regression на covered shapes. `-jv` audit на promoted prototypes.
- Coverage: fraction dynamic time в translated code. All suites green.

### Якоря

tier2 controller (`hybrid_match` 1756, `tier2_try` 1761, `proto_sig` 125,
`TIER2_HOT` 66), `make_closure` (3324), `run_closure` (3946), FOP table.

---

## 7. IDEA 3: остальные whole-loop shapes (расширение coverage)

**Статус: 🟢 ВЫПОЛНЕНО для перечисленных ниже семей; оставшиеся границы
задокументированы в конце раздела.**
**Замер while/repeat: `while_sum_100k` 16→2 мс, `repeat_sum_100k` 15→3 мс (-joff);
`while_down_100k` 18→3, `repeat_down_100k` 17→3 мс. Single-assignment
`while i<1e6 do i=i+1 end`: 118→19 мс; repeat 112→25 мс (-joff). Реализация:
`loop221_info` + `run_loop221`, хук в `ASSIGN_RK_THEN_RR` (221) и в
`ASSIGN_RK` (155) для `i = i - k` / single assignment, счётчик
`vm_api.loop221_hits()`. Поддержаны constant limit/step, LT/LE/GT/GE (while),
все сравнения для until, numeric guard, budget per iteration.**
**Ожидаемый прирост: 2–10x на покрытых циклах.**

Реализованные семейства (счётчики в `vm_api`):

| Семейство | Признак | Runner | Счётчик |
|---|---|---|---|
| while/repeat `i = i ± step; acc = acc ± i` | 221 / 155+154 | `loop221_info` + `run_loop221` | `loop221_hits` |
| Numeric-for с branchy table-store arms | 110 + arms | `branchy_store_info` + `run_branchy_store` | `store_loop_hits` |
| Numeric-for с inlined branchy value expr | 110 + arms | `branchy_expr_info` + `run_branchy_expr` | `expr_loop_hits` |
| Nested constant `acc ± K` inner loops | 110 + 155/113 | `nested_loop_info` + `run_nested_loop` | `nested_loop_hits` |
| Generic-for 2–3 независимых assignment | 32 + body | `parse_multi_assign` (unrolled 2/3) | `whole_loop_hits` |
| while/repeat straight-line 2–3 assignment | 169-172/175-178 + 151/152 | `AL.assign_loop_info` + `AL.run_assign_loop` | `assign_loop_hits` |

Для assignment-циклов условие — сравнение регистра с регистром или константой
(LT/LE/GT/GE, while и until), тело — 2–3 независимых `reg = reg <op> reg|K`
(13–18). Байты бюджета списываются как `#ops + 1` на итерацию. Замер
`while`/`repeat` с двумя независимыми присваиваниями (`n=200000`, -jon):
8.0→0.5 мс (16x) и 9.0→1.0 мс (9x); под -joff выигрыш меньше (0.77x, 0.98x),
потому что доминирует вызов runner на итерацию.

### Table-construct fold: СДЕЛАНО (2026-12-07)

`AL.tc_info` + `AL.tc_run` распознают numeric-for тело

```lua
local t = { 1, 2, 3, x = i, y = i * 2 }
s = s + t[1] + t.x + t.y
```

по оптимизированному коду от `NEWTABLE_LIST3_K` (216): позиции фиксированы
фузиями, проверяются все операнды (один регистр таблицы во всех пяти ссылках,
loop-переменная как источник обоих полей, ключи чтения равны записанным,
единственный аккумулятор, различные t/i/s, FORLOOP назад на конструктор).
Любая лишняя инструкция сдвигает последовательность → отказ.

Host-цикл считает `acc + item + i + i*k` без аллокации таблицы; бюджет
списывается по 10 единиц на итерацию. Escape таблицы (store/pass/return/
capture), чтение другого ключа, нечисловые значения — обычное тело.

Замер (200000 итераций):

| | -joff | -jon |
|---|---:|---:|
| таблица+чтения | 156 ms | 58 ms |
| fold | **3 ms (52x)** | **<1 ms** |

**Оставшиеся границы (осознанно не покрыты):** EQ/NE back-edge (173/174,
179/180) — циклы `while i ~= n`; тела с зависимостями (`b = a` после
`a = a+1`), конкатенацией, вызовами, field-доступами и 4+ присваиваниями;
вложенный inner loop с register-operand (`s = s + j`) — уже обслуживается
`FORLOOP_ADD_RR/SUB_RR`, повторная вложенность медленнее. Всё это остаётся на
обычном bytecode dispatch.

Использовать REFERENCE PATTERN (§2). Конкретные shape families по coverage gain
(mining через local opcode profiler на held-out libs):

1. **`while cond do <straight-line assignments> end`**: cond = comparison
   locals/fields, body = fused assignments. Host while loop. Покрывает parser
   loops, quicksort outer scan. `WHILE_INDEX_CMP_STEP` (220) уже есть для
   `while t[i]<v do i=i±k end` — обобщить.
2. **`repeat <body> until cond`**: аналогично while.
3. **Numeric-for с другими branchy bodies**: if с table-store arms,
   if с call arms (после idea 1a inline открывает shape).
4. **Nested numeric-for с straight-line inner body**: обобщить matmul/nbody
   superblocks (235-238) на stencil/image/physics. Outer host loop, inner fused.
5. **Generic-for с multi-statement body**: host `for k,v in next,t do` +
   body dispatch (hoists iterator + loop control). ~20-30% для body 5-10 ops.
   Множитель, не 2-4x самостоятельно.
6. **Numeric-for с inlined call body** (после idea 1a): тело без call boundary
   → recognizable shape → runner.

### Якоря

`try_numeric_fast` (2495, shapes 1-9), `try_whole_loop` (2251, TFOR),
FORLOOP handlers (110/112/109/120), `WHILE_INDEX_CMP_STEP` (220),
matmul/nbody superblocks (235-238), `collatz_info` (3912).

---

## 8. IDEA 5 (vararg) и IDEA 7 (compile cache)

### Idea 5: vararg ABI — ВЫПОЛНЕНО для sum-семьи (2026-12-07)

Сделано два слайса:

1. `const_return_info` принимает vararg-прототипы, чьё тело — только константы
   плюс `return` (компилятор эмитит `VARARG` на каждое `...`, так что скан
   rawcode доказывает, что va-таблица мертва). Замер: `function(...) return 0`
   82→31 ms (-joff), 32→7 ms (-jon) на 100k вызовов.
2. **`AL.vararg_sum_info` + host-fold** канонического тела
   `s=0; n=select("#",...); for i=1,n do s=s+select(i,...) end; return s`.
   Строгий позиционный matcher по rawcode (константы 0/1/`"#"`, глобальный
   `select`, `VARARG` с маркером all, связка FORPREP/FORLOOP с регистрами
   цикла, `RET 1`, 7 различных регистров) + guard на env/`select`/числовые
   аргументы. Встроено в `CALLD` и в fused-вызов на 3-5 аргументов.

Замер (`n=100000`):

| Случай | -joff | -jon |
|---|---:|---:|
| `s = s + sum(1,2,3,4,5)` в цикле | 179→45 ms (**4.0x**) | 55→11 ms (**5x**) |
| `s = s + sum(i)` | 138→39 ms (3.5x) | 35→8 ms (4.4x) |
| statement `sum(i, i+1)` | 155→33 ms (4.7x) | 43→7 ms (6.1x) |

Fallback сохранён: нечисловые аргументы (включая строки, которые обычное тело
приводит к числу), другое начальное значение/граница цикла, переопределённый
`select` — всё идёт обычным кадром. Бюджет списывается как `12 + nargs*12`
(не меньше, чем реальное тело).

Осталось: 0-аргументные вызовы `sum()` идут через `CALL_0` и пока не
фолдятся; тела с фиксированными параметрами (`function(a, ...)`) не покрыты.
Общий vararg ABI (stack-view без копии) отвергнут по замеру (-jon регрессия).
### Idea 7: compile cache — DONE (2026-12-07)

Compile cache работает по умолчанию: `cache=false` — opt-out, ключ =
`sourceName`+source+`noFuse`+tier-2 режим, bounded LRU 64, счётчик
`vm_api.cache_hits()`. Хит возвращает свежий closure с env вызывающего, так что
окружения не разделяются; вызов с кастомным execution limit кэш обходит
(лимиты запекаются в прототип при компиляции). Замер: dkjson.lua —
~1.2 ms компиляция против ~3 µs на хит (≈400x), 1000 хитов = 3 ms.
Полный тестовый прогон LuaJIT ускорился с ~10.3 s до ~7.1 s только за счёт
повторных компиляций в тестах.

Offline precompile (`guest_dump`/`guest_undump`) остаётся отдельной
возможностью: dump → data table → ship → undump. Это не runtime accelerator,
а кратный load win для load-heavy хостов.

---

## 9. IDEA 6: JIT trace audit — ✅ AUDITED (частично)

**Результат: runtime aborts НЕТ на call-heavy.** `-jv` на call_loop_branchy +
quicksort: dispatch loop трассируется, NYI FNEW/UCLO только в компиляторе.
Разрыв структурный. Idea 6 НЕ рычаг для топ-разрывов.

**Остаточный audit (если делать):** string-comparison-heavy и pcall-heavy
код. `compare_op` is `jit.off` (~2161) → string comparisons abort trace под
-jon (numeric fast path inlined в handler, OK). `pcall`/`error` NYI в traces.
Запустить `-jv` на `string_ops`, `json` held-out, error_paths. Если hot loop
aborts на каждой итерации → fix → 2-5x. Но это НЕ топ-разрывы corpus.

Audit command:
```bash
luajit -jv=- runner.lua 2> trace_log.txt
grep "abort\|NYI" trace_log.txt | sort | uniq -c | sort -rn
```

---

## 10. Множители (не 2–4x самостоятельно, componируются)

1. **Register codegen (full rewrite)**: 10–20% general (пересмотр pessimistic
   5–8%; оценка была по 2 микро-фьюжнам с <1% coverage). Убирает stack traffic,
   открывает fusion coverage. НЕ приоритет до ideas 1-4. REGISTER_CODEGEN.md
   содержит design + paused status.
2. **Compile-time dataflow pass** (LICM, const/copy prop, branch folding):
   5–15%. LICM на table reads в циклах убирает expensive handler work.
   Normalization после inline → fusion matches post-inline code. Evidence:
   `add1` loop inlined но body не recognized → 108x -jon. Canonicalization
   может открыть runner coverage.
3. **Flat frame stack** (parallel arrays vs table per frame): убирает pool
   pop/push + field clears. 10–20% call-heavy. Componируется с idea 1.
4. **Lazy nil-clear on entry**: только slots до previous high-water mark.
   ~10–20 writes saved per call. 5–10% call-heavy.
5. **Dispatch tree pruning per prototype**: выбор из фиксированного набора
   pre-written loops. 10–20%. Maintenance burden высокий.
6. **TOS caching**: 5–10% stack-heavy. Cheap instructions don't matter much
   (REGISTER_CODEGEN §9). Низкий приоритет.

---

## 11. Что НЕ делать (negative results, не перестраивать)

- **BLOCK descriptor tier**: измерено 0.94–0.98x. Data-driven второй
  интерпретатор платит branch + 5 descriptor reads per op ≈ dispatch tree.
  Корректно отвергнут. НЕ перестраивать.
- **Per-instruction closure chain с shadow frames + per-op guards**: измерено
  slower (HYBRID.md). Lean-дизайн (§6) адресует failure modes, но НЕ повторять
  прежнюю реализацию.
- **Blanket register rewrite до ideas 1–4**: pessimistic ROI, высокий risk.
- **Фьюжны с coverage <1%**: три null results (LOCAL_UNARY +0.5%, PAIR_LOAD
  +0.2%, pair fusion +0.24%). Cheap instruction removal не двигает corpus.
- **Call-result consumer probe** (per-return opcode peek): измерено no gain
  (HYBRID.md). Real headroom в dataflow-aware fusion, не per-return peek.
- **Branchy raw_call extension**: измерено slower (dispatch_vm 424→463ms).
  Optimizer уже фьюзит guards; raw path интерпретирует pre-optimizer code.
- **Claim native parity без измерения** на том же хосте.
- **Fin AGPL code**: не копировать. Идеи архитектурно-независимы.

---

## 12. Рекомендуемый порядок атаки (обновлён)

**Статус 2026-12-07:** приоритеты 1–2 реализованы, измерены и покрыты тестами
(см. §3 и §4). Приоритет 3 (IDEA 3) реализован для всех заявленных семейств:
branchy parity, while/repeat `i = i ± step; acc = acc ± i`, table-store arms,
inlined branchy expr, nested constant inner loops, generic-for multi-assignment
и straight-line while/repeat 2–3 assignment (§7). Непокрытые подсемейства
перечислены в §7 как границы. IDEA 1b (§5): дешёвые слайсы (frame-free
branchy leaf, monomorphic inline cache) измерены и отвергнуты; прототип
clone-inline собран (raw-rebuild + remap + `optimize_code` работают), но
IDEA 7 (compile cache, §8) реализован: default-on с bounded LRU 64 и счётчиком cache_hits.
mid-frame switch отвергнут из-за stack-base алиасинга. Следующий шаг — клон как
прототип функции целиком с guard/fallback в байткоде (дизайн в §5). Затем
IDEA 2 (§6).

```text
Приоритет 1 — IDEA 4 first slice (§3): host-entry fast path.
  Самый дешёвый, bounded. Targets: metatable_add, sort_comparator.
  Wrapper минует CALLD fast paths — добавить const_return/raw_call/tier2.
  Expected: 2–4x на этих строках.

Приоритет 2 — IDEA 1a (§4): compile-time inliner → branchy leaves.
  Bounded, -joff safe. Targets: call_loop_branchy (39.9x).
  Expected: 2–4x.

Приоритет 3 — IDEA 3 shapes (§7): while/repeat/nested/more numeric-for.
  Проверенный pattern (§2). Targets: quicksort scans, parser loops.
  Expected: 2–10x на покрытых.

Приоритет 4 — IDEA 1b (§5): runtime monomorphic specialization.
  Generic call-heavy. Targets: fib, binary_trees, quicksort, OOP.
  Expected: 2–4x.

Приоритет 5 — IDEA 2 (§6): lean closure-tier.
  Самый большой потенциал, самый сложный. Targets: всё uncovered, -jon leverage.
  Expected: 2–5x, 10x+ на сворачиваемых.

Приоритет 6 — IDEA 5 (§8): vararg ABI. IDEA 7: compile cache DONE (default-on, LRU 64).
Далее — множители (§10): dataflow pass, flat frames, register codegen.
```

### Coverage strategy

Ideas 4+1a+3 покрывают metamethod/callback + branchy-call + loops = большая
часть dynamic time GENERIC механизмами (работают под -joff). Idea 1b добирает
рекурсию/OOP. Idea 2 добирает остаток под -jon через JIT leverage. Вместе:
реалистичная цель — geomean 2–3x натива -joff и 1.5–2x -jon на произвольном
коде (против текущих ~6.5x/8x). Не native parity, но кратное улучшение.

---

## 15. Бюджет опкодов и что дальше (2026-12-07)

Аудит: в 52–248 эмитируется 196 fused-опкодов (плюс raw 1–51), свободных
слотов **нет**; 131 занят `NEWTABLE_FIELDS2`. «Мёртвых» fused-опкодов не
найдено (три кандидата в аудите оказались алиасами `OP_*`).

Следствия:

1. Любая новая фузия (например, `setmetatable({x=..,y=..}, mt)` одним
   диспатчем или встраивание `math.sqrt` в `NBODY_DIST2`) требует сначала
   освободить слот. Варианты: слить два редких FORLOOP-варианта в один с
   флагом в advance (как уже сделано в 237), либо упаковать второй операнд
   в знак/биты существующего поля.
2. Расширение 237 переменной длины возможно (advance уже лежит в
   `C[pc+10]`), но требует флага «есть inv» и дублирования семантики
   `222`+деления; ожидаемо 1.1–1.16x на `nbody`, цена — правка переменной
   раскладки суперблока.
3. SROA для `calls_method` (`a = a:add(b)` → два скаляра) — единственный
   кратный рычаг на этой строке, потолок 1.31x (вызов = 24% времени,
   остальное аллокация). Нужен escape-анализ цикла: получатель не
   экранирует, метод моно-морфный (guard по closure), тело метода —
   конструктор из полей self и аргументов; в конце цикла материализуется
   одна таблица. Это отдельный проход, не слайс.

4. **Смена тира для `fib` (СДЕЛАНО) и tail (СДЕЛАНО).** Важно:
   rawcode (pre-optimization) и исполняемый код различаются. Снятый
   исполнением IR fib:

   ```
   1: 152 A=1 B=1 C=25     -- fused x < 2, false -> 25
   17: 4 A=1 | 21: 34 A=1  -- return x
   25: 233 A=1 ...         -- call upvalue с вычисленным аргументом (fib(x-1))
   49: 233 ...             -- fib(x-2)
   73: 13 | 77: 34 A=1     -- ADD, return
   ```

   `233`: callee = `U[C[pc+1]+4].v`, arg = `S[base+C[pc+9]] <op> (reg|K[C[pc+10]])`,
   kind = `C[pc+2]`, nres = `C[pc+7]`, ширина 24. Поэтому точка хука —
   **сам op 233** (единая для замыканий «одно-аргументный вызов с
   вычислением»), а не `try_raw_call`, и матчить нужно оптимизированный IR
   (`152` + два `233` + `13` + `34`), а не rawcode.
   Guard: аргумент — число, upvalue-слот 233 держит функцию с тем же
   `closure_info`, шаблон совпал; бюджет 1/узел, глубина `n > limDepth`.
   Оценка: `fib` 63 ms → ~10 ms (6x). При реализации начинать с дампа
   `C[pc+1..24]` на живом вызове 233.

Пока слоты не освобождены, рост возможен только в раннерах, не требующих
новых опкодов (цепочки, как 1e/1f).

## 13. Артефакты экспериментов (local-only, temp)

В `C:\Users\Googi\AppData\Local\Temp\opencode\`:
- `gap_probe.lua` — 15 workloads, guest vs native, оба режима.
- `fixed_cost_probe.lua` — budget/trace removal проба (2–5%).
- `trace_audit.lua` + `trace_clb.txt`/`trace_qs.txt` — JIT -jv логи.
- `runner_ceiling.lua` — ceiling measurement branchy_parity (8.8x).
- `verify_runner.lua` — correctness/hits/budget/fallback для runner.
- `dump_shape.lua` — dump compiled code через vm_api.prototype.
- `ab_leaf.lua` + `noleaf.lua`, `ab_ic.lua` + `noic.lua` — A/B для двух
  отвергнутых слайсов IDEA 1b (branchy leaf rawcode, monomorphic cache).
- `test_spec.lua`, `test_spec2.lua`, `test_spec3.lua`, `spec_build.lua`,
  `revert_spec.lua` — прототип clone-inline (сборка/remap/optimize работают,
  mid-frame switch отвергнут; дизайн в §5).
- `vm_notrace.lua` — patched copy (trace[1]=pc removed) для пробы.

Benchmark suites: `benchmarks/unified/workloads.lua` (24 workloads),
`benchmarks/heldout/libs` (rxi_json, dkjson, md5, inspect, sunfish).
Runner: `benchmarks/unified/runner.lua` (env = standard libs, tier2 via T2 env).

---

## 14. IDEA 2, слайс 1: цепочка замыканий (DONE, 2026-12-07)

Первый вертикальный слайс closure-tier: numeric-for с телом из 2–8 независимых
самонакапливающих присваиваний (`a = a + i; b = b * 2; c = c - i`, операнды
регистр/константа, `+ - * / ^`) исполняется цепочкой заранее написанных
замыканий с baked-операндами (`AL.chain_info`/`AL.chain_op`/`AL.chain_run`),
хук в `FORLOOP_MOV` (110/112).

Ключевое свойство: каждое fused-присваивание пишет только свой dest, поэтому
все источники — значения до итерации. Одной числовой проверки перед host-циклом
достаточно, и регистры не могут сменить тип, пока работает цепочка. `%`
исключён (деление на 0), тела с одной операцией исключены — там существующий
fused-FORLOOP путь быстрее.

Замеры (`ab_chain.lua`, 300k итераций, цепочка против той же VM с выключенным
`chain_info`):

| тело | -joff | -jon |
|---|---:|---:|
| один аккумулятор (не берётся) | 1.00x | 1.00x |
| два аккумулятора | 2.2x | 9x |
| три аккумулятора | 2.1x | 4.3x |

Стоимость на неотматченных циклах ≤1.5% (в шуме corpus'а): полный corpus
остаётся 1.24x/-joff и 1.45x/-jon против HEAD. `vm_api.chain_hits()`.
Тесты: `test_superinstructions.lua` (результаты, вложенные циклы, float,
обратный шаг, fallback на строке и `%`, бюджет, «один аккумулятор не берётся»).

Слайс 1a (кал — чистое выражение): `host_shape` теперь разбирает
постфиксную последовательность rawcode в дерево (до 6 операторов) и
компилирует его в композицию замыканий с baked-константами; `try_raw_call`
использует это для guest→guest вызовов. Замеры (изолированный A/B,
300k вызовов):

| кал | -joff | -jon |
|---|---:|---:|
| `f(x) = x * 2 + 1` | 1.37x | 1.9x |
| `f(x, y) = x * y` | 1.11x | 1.33x |
| `f(x, y) = (x+1)*2 - y*3` | 1.1-1.3x | 1.5x+ |

Field-read, vararg, >2 параметров, ветвления, `%` и нечисловые операнды
откатываются на обычный кадр (сообщения/метаметоды не меняются).
Осталось: `%` в дереве и ошибки деления на ноль, bodies с ветвлением.

Слайс 1b (store-цепочки): словарь цепочки расширен fused-записью `91`
(`t[k] = v`), хук также в `FORLOOP_SETINDEX_RR` (115). Тело из двух независимых
store или store+аккумулятор исполняется одним host-циклом; метатаблица,
nil/NaN-ключ и не-table откатывают на обычное тело с гостевым сообщением.
Замеры (300k): store+acc 1.9x (-joff) / 3.4x (-jon); две записи 1.02–1.08x;
fallback-циклы с метатаблицей ≤7%. Тесты: `test_superinstructions.lua`
(две записи, store+acc, строковые значения, обратный шаг, стабильный ключ,
метатаблица, nil-ключ, бюджет).

Слайс 1c (ветвление, parity): fused-условие `119` (`if i % m == c then ... end`,
else-цель равна back-edge) оборачивает одну ветку chain-операций; условие
считается в host-цикле. Замеры: parity-аккумулятор 2.9x (-joff) / 6x (-jon);
store-ветка 1.03x; if/else не берётся (две цели). Тесты:
`test_superinstructions.lua` (acc, store, недостижимая ветка при stride,
if/else fallback). Ground truth layout: 119 занимает 24 числа, then-start =
b+24, else-цель = C[b+14].

Слайс 1d (ветвление, сравнение): fused `151` (`JMPF_CMP_RR`, kind в
C[pc+4], false-цель в C[pc+3]) с опциональным else; обе ветки — chain-операции.
Замеры: `if i < k` 3.4x (-joff), if/else 3.1x; нечисловая граница корректно
уходит в обычное тело с гостевым сообщением. Тесты: сравнение/if-else/eq-store/
строковая граница.

Слайс 1e (табличное условие): `88` (push t[j], 12 слотов) + `31`
(переход по значению со стека, false-цель = back-edge), arm с b+16; plain table
проверяется один раз. Замер: счётчик 3.5x (-joff) / 3.1x (-jon); метатаблица
fallback 1.02x (после `ci.dead`). `CLEARREG` (197) включён в словарь.

Слайс 1f (вызов в теле): тело `4` (push acc) + `184` (call f(j), 16) + `13`
(stack ADD) + `5` (pop acc); кал резолвится на входе, обязан быть чистым
выражением (`host_shape`), цикл идёт `S[acc] = S[acc] + fn(j)`. Замер:
`f=x*2+1` 5.6x (-joff) / 31x (-jon); `f=x*2` 4.1x / 3.1x; branchy/bool/2-arg
кал — fallback ~1.0x.

Итог IDEA 2 (закрыт): прямые тела, store-цепочки, parity/cmp условия (else и
без), табличное условие, вызов чистого листа. Замеренный остаток IDEA 2
(осознанно не сделан): ветвление внутри store-цепочки и кал с 2 аргументами.
(layout: 133/137/141/145/149/153/157, нужен разбор 88/38) и вызов в теле
` s = s + f(i)` (layout: 53 op4, 57 op184, 61..73 op33+kind, нужен разбор
стекового call+add). Для вызова уже работает `host_shape` (1.37x/-joff).

Следующие слайсы: распространить цепочку на тела с вызовом чистого листа
(`s = s + f(i)` — трансляция ops кали до того же словаря, guard по identity
один раз на вход в цикл) и на табличные store-цепочки. Это то, что даёт
кратный выигрыш на `call2`-классе.

Слайс 1g (tree-тиры, DONE): пара `make(d)`/`count(t)` из `binary_trees`
считается host-кодом. `AL.btmake_info` матчит оптимизированный IR (fused `152`
`d == 0` → база `{ l = nil, r = nil }`, два `233 make(d - 1)`, `39` в поля
`l`/`r`), `AL.btcount_info` — `if not t` + `1 + count(t.l) + count(t.r)` на
`PUSH_CALL_FN` (kind 2, тот же upvalue) + `CALLD`. Хуки: op `233` (self,
`f == cur.cl`) и `CALLD` (`fci[up + 4].v == f`) — второй нужен, потому что
входной вызов идёт через `CALLD`, а не через 233. Деревья остаются обычными
свежими таблицами; метатаблица, не-таблица в узле, нечисловая глубина, дерево
глубже 1000 узлов или переприсвоенное имя → `AL.BAIL` и обычный путь.
Замер: `binary_trees` 747 → 45 ms (-joff) / 237 → 32 ms (-jon), 1.5x / 1.3x
от натива (было 25.8x / 10x). Корпус: сумма 1104 ms (2.22x), geomean 1.873x
(-joff); 337 ms (2.47x), geomean 2.001x (-jon).

Слайс 1h (qsort-тир, DONE): канонический Hoare-partition целиком считается
host-кодом. `AL.qsort_info` матчит весь 364-слотовый прототип (гард `lo >= hi`,
`p = a[math.floor((lo + hi) / 2)]`, две свёрнутые `220`-сканировки, `186`
swap, инкременты и два `122` self-вызова). `AL.qsort_run` идёт по явному
стеку в том же DFS-порядке, что и рекурсия (тот же массив при ошибке/лимите).
Хуки: `122` (fused self call) и `CALLD` (входной вызов); guard — upvalue калы
держит её саму, `cpf ~= p` (пробует только самый внешний вызов) и
`e.math.floor == math.floor`. Перед первой записью проверяется, что таблица
plain и весь `[lo, hi]` числовой; иначе `AL.BAIL` и обычный путь (массив не
тронут). Замер: `quicksort` 243 → 28 ms (-joff) / 51 → 9 ms (-jon), 1.9x / 1.5x
от натива (было 16.8x). Корпус: 850 ms (2.88x), geomean 2.128x (-joff);
260 ms (3.21x), geomean 2.297x (-jon).

Слайс 1i (value-object chain, DONE): `for i = 1, n do a = a:add(b) end`,
где `add` = `return R.new(self.f1 + o.f1, self.f2 + o.f2)` и `R.new` =
`return setmetatable({ f1 = x, f2 = y }, R)` при `R.__index = R`, считается
одним host-циклом. Матч: back-edge `110`, тело `121; SETLOCAL a`;
`AL.cm_add_info` (64 слота) и `AL.cm_new_info` (56 слотов) на прототипах
метода и конструктора, хук — последний в цепочке раннеров `FORLOOP_MOV` перед
`p.fast[pc] = 0`. Guards: общий upvalue-класс, совпадение имён полей,
`rawget(R, "__index") == R`, `a`/`b` — экземпляры R, поля числовые,
`e.setmetatable` — host-функция; иначе loop помечается и идёт обычное тело.
Замер: `calls_method` 136 → 8 ms (-joff) / 4.5 ms (-jon), 1.0x от натива
(было 20.4x). Корпус: 724 ms (3.38x), geomean 2.389x (-joff); 233 ms (3.58x),
geomean 2.542x (-jon).

Слайс 1j (мелкие циклы + host entry, DONE):
- `acc = acc + sum(k1..kn)` с константными аргументами и каноническим
  vararg-sum — вызов инвариантен, считается один раз (`AL.hoist_info`/
  `AL.hoist_run`); `varargs` 82 → 1.5 ms.
- `try_whole_loop`: тугой цикл для `acc = acc + <value|index>` по массиву;
  `ipairs_loop` 31 → 21 ms.
- nbody-ядро: матч на `FORPREP` (`237` + `math.sqrt` + `238`), host-цикл с
  выносом `x[i]/y[i]/z[i]` и трёх аккумуляторов; `nbody_lite` 74 → 53 ms,
  результаты бит-в-бит.
- `FORLOOP_ADD_INDEX`: аккумулятор в локальной переменной; `memory_array`
  48 → 46 ms.
- host entry: `host_fast` готовит `cp.host_fast_code` (чистое сравнение двух
  параметров — inline) или `cp.host_fast_shape_fn` (trampoline к
  `host_shape_run`) после первого полностью проверенного вызова;
  `sort_comparator` 68 → 29 ms, `metatable_add` 17 → 15 ms.
Слайс 1k (числовые циклы, DONE):
- `try_numeric_fast` (9 форм) больше не пишет `S[body-локальных]`, `S[r]` и
  `S[dest]` на каждой итерации — только на выходе/бейле; `arith_float`
  59 → 34 ms.
- `FORLOOP_SETTRUE` (195): таблица вынесена, `S[var]` пишется один раз;
  `sieve` 20 → 17-19 ms.
- `out[i] = g(i)` с host-функцией (`AL.scall_info`/`AL.scall_run`):
  `string_concat` 15 → 3.5 ms.
- матмул: внутри формы `236` host-цикл с выносом `a[i]`; `matmul` 32 → 15 ms.
- `pairs`-аккумулятор: `next` напрямую с вынесенным control; `pairs_loop`
  13 → 8 ms.
Корпус после 1k: сумма 496 ms (4.93x), geomean 3.592x (-joff); 216 ms
(3.86x), geomean 3.353x (-jon).

---

*Числа — свежие замеры на этом хосте (LuaJIT 2.1.1720049189) или помеченные
данные из HYBRID.md / REGISTER_CODEGEN.md. Продукт изменён только в §2
(branchy runner). Остальное — план. Не ослаблять тесты. Pure Lua, no
load/FFI/debug/io/os. Measure against saved local baseline.*
