-- Compare while / repeat / goto / table-dispatch interpreter loops.
-- Run: luajit -jon this.lua   and   luajit -joff this.lua

local N = 4000000

-- Build a flat program: alternating OP_ADD (2 slots) and OP_NOP (1 slot).
local C = {}
local pc = 1
local added = 0
for i = 1, N do
    if i % 4 == 0 then
        C[pc], C[pc + 1], C[pc + 2], C[pc + 3] = 2, 0, 0, 0
        pc = pc + 4
    else
        C[pc], C[pc + 1], C[pc + 2], C[pc + 3] = 1, 1, 0, 0
        pc = pc + 8
        added = added + 1
    end
end
C[pc] = 0
local END_PC = pc

local function interp_while(C)
    local pc, acc = 1, 0
    while true do
        local op = C[pc]
        if op == 1 then
            acc = acc + C[pc + 1]
            pc = pc + 8
        elseif op == 2 then
            pc = pc + 4
        else
            return acc
        end
    end
end

local function interp_repeat(C)
    local pc, acc = 1, 0
    repeat
        local op = C[pc]
        if op == 1 then
            acc = acc + C[pc + 1]
            pc = pc + 8
        elseif op == 2 then
            pc = pc + 4
        else
            return acc
        end
    until false
end

local function interp_goto(C)
    local pc, acc = 1, 0
    ::top::
    local op = C[pc]
    if op == 1 then
        acc = acc + C[pc + 1]
        pc = pc + 8
        goto top
    elseif op == 2 then
        pc = pc + 4
        goto top
    end
    return acc
end

local D = {}
D[1] = function(C, pc)
    return pc + 8, C[pc + 1]
end
D[2] = function(C, pc)
    return pc + 4, 0
end

local function interp_table(C)
    local pc, acc = 1, 0
    while true do
        local h = D[C[pc]]
        if not h then return acc end
        local npc, add = h(C, pc)
        pc, acc = npc, acc + add
    end
end

local function bench(name, fn, C)
    local best = math.huge
    for _ = 1, 5 do
        local t0 = os.clock()
        local r = fn(C)
        local dt = os.clock() - t0
        if dt < best then best = dt end
        assert(r == added, name .. ": wrong result " .. tostring(r))
    end
    return best
end

local results = {
    { "while", interp_while },
    { "repeat", interp_repeat },
    { "goto", interp_goto },
    { "table", interp_table },
}

local base
for _, r in ipairs(results) do
    local t = bench(r[1], r[2], C)
    if not base then base = t end
    print(string.format("%-8s %8.3f ms   x%.2f", r[1], t * 1000, base / t))
end

