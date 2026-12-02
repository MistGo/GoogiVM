-- Tier-C viability model: how fast is a statement-shaped closure graph on the
-- real data layout (a register table with a base offset), with shadow frames?
--
--   luajit -joff tools/experiments/tierc_model.lua
--   luajit -jon  tools/experiments/tierc_model.lua
--
-- This is the cheap falsification test for the tier-C plan: it measures the
-- marginal ns/statement for 1..3 closures per statement and for a call with a
-- shadow frame, against the current VM's ~4.2 dispatches * 36 ns = 151 ns.

local N = 3000000
local ROUNDS = 5

local function median(t)
    local s = {}
    for i = 1, #t do s[i] = t[i] end
    table.sort(s)
    local m = math.floor((#s + 1) / 2)
    if #s % 2 == 0 then return (s[m] + s[m + 1]) / 2 end
    return s[m]
end

local function bench(fn)
    fn(1000)
    local times = {}
    for r = 1, ROUNDS do
        local t0 = os.clock()
        fn(N)
        times[#times + 1] = os.clock() - t0
    end
    return median(times) / N * 1e9
end

-- Realistic frame: base offset 1, 64 slots, numeric values and a table.
local S = {}
for i = 0, 63 do S[i] = i end
local T = {}
for i = 1, 64 do T[i] = i * 2 end
local base = 1

local a, b, c = 2, 3, 4
local k = 5

-- One closure, one statement: S[base+a] = S[base+b] + S[base+c]
local function stmt1(n)
    local s = S
    for i = 1, n do
        s[base + a] = s[base + b] + s[base + c]
    end
end

-- One closure, one statement with a table read: S[base+a] = T[S[base+k]]
local function stmt2(n)
    local s, t = S, T
    for i = 1, n do
        s[base + a] = t[s[base + k]]
    end
end

-- One closure with a branch.
local function stmt3(n)
    local s = S
    for i = 1, n do
        if s[base + a] < s[base + b] then
            s[base + c] = s[base + c] + 1
        end
    end
end

-- Two closures per statement (the plan assumes ~2.5).
local function part_a(s) s[base + b] = s[base + b] + 1 end
local function part_c(s) s[base + c] = s[base + c] + 1 end
local function stmt4(n)
    local s = S
    for i = 1, n do
        part_a(s)
        part_c(s)
    end
end

-- Three closures per statement.
local function p1(s) s[base + 1] = s[base + 1] + 1 end
local function p2(s) s[base + 2] = s[base + 2] + 1 end
local function p3(s) s[base + 3] = s[base + 3] + 1 end
local function stmt5(n)
    local s = S
    for i = 1, n do
        p1(s); p2(s); p3(s)
    end
end

-- A compiled->compiled call with a shadow-frame push/pop and a line store.
local frames = {}
local frame = { p = {}, pc = 0, line = 0, base = 0, ret_sp = 0 }
local function callee(s, b, x)
    local fi = 1
    local f = frame
    frames[fi] = f
    f.base = b
    f.line = 7
    s[b + a] = s[b + x] + 1
    frames[fi] = nil
    return s[b + a]
end
local function stmt6(n)
    local s = S
    for i = 1, n do
        callee(s, base, i % 32 + 1)
    end
end

print("Tier-C model (base=" .. base .. ", table layout)")
print("| Template | ns/statement | vs 151 ns (VM 4.2 x 36) |")
print("|---|---:|---:|")
local CASES = {
    { "1 closure: S[a]=S[b]+S[c]", stmt1 },
    { "1 closure: table read", stmt2 },
    { "1 closure: branch", stmt3 },
    { "2 closures", stmt4 },
    { "3 closures", stmt5 },
    { "call + shadow frame", stmt6 },
}
for _, c in ipairs(CASES) do
    local ns = bench(c[2])
    print(string.format("| %s | %.1f | %.2fx |", c[1], ns, 151 / ns))
end