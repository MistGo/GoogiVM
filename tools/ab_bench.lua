-- Interleaved A/B benchmark over the corpus workloads.
--
--   luajit -joff tools/ab_bench.lua BEFORE.lua AFTER.lua [ROUNDS] [ONLY]
--   luajit -jon  tools/ab_bench.lua BEFORE.lua AFTER.lua [ROUNDS] [ONLY]
--
-- Both engines run the same workload with the same scale, alternating
-- batches round by round so host clock noise affects them equally. The
-- reported ratio is median(after) / median(before): < 1.0 is faster.
--
-- This is test infrastructure: it may use load/loadstring, os.clock and io.
-- The interpreter under test never does.

local HERE = (arg and arg[0] or "."):match("^(.*)[/\\][^/\\]*$") or "."
local ROOT = HERE .. "/.."

local before_path = assert(arg[1], "usage: ab_bench.lua BEFORE.lua AFTER.lua [ROUNDS] [ONLY]")
local after_path = assert(arg[2], "missing AFTER.lua")
local ROUNDS = tonumber(arg[3]) or 7
local ONLY = arg[4]

local function load_vm(path)
    return assert(dofile(path))
end

local before = load_vm(before_path)
local after = load_vm(after_path)

local function make_env()
    return {
        assert = assert, error = error, ipairs = ipairs, next = next,
        pairs = pairs, pcall = pcall, rawequal = rawequal, rawget = rawget,
        rawset = rawset, select = select, setmetatable = setmetatable,
        getmetatable = getmetatable, tonumber = tonumber, tostring = tostring,
        type = type, unpack = unpack or table.unpack,
        string = string, table = table, math = math,
    }
end

local function median(t)
    local s = {}
    for i = 1, #t do s[i] = t[i] end
    table.sort(s)
    local m = math.floor((#s + 1) / 2)
    if #s % 2 == 0 then return (s[m] + s[m + 1]) / 2 end
    return s[m]
end

-- Compile the workload once per engine and keep the returned worker.
local function prepare(loader, p)
    local env = make_env()
    local chunk, err = loader(p.source, env, { sourceName = p.id })
    assert(chunk, err)
    -- Compilation is part of the product; keep it out of the timing.
    local work = chunk()
    return work, chunk
end

local programs = assert(dofile(ROOT .. "/benchmarks/corpus/programs.lua"))
local wanted = nil
if ONLY then
    wanted = {}
    for id in ONLY:gmatch("[^,]+") do wanted[id:gsub("%s", "")] = true end
end

local function now() return os.clock() end

local rows = {}
for _, p in ipairs(programs) do
    if not wanted or wanted[p.id] then
        local wa = prepare(before, p)
        local wb = prepare(after, p)
        local n = p.scale

        -- Warm both engines, then calibrate a repetition count on `before`
        -- so one batch is comfortably above the clock resolution.
        wa(n); wb(n)
        local reps = 1
        local function batch(work)
            local t0 = now()
            local r
            for _ = 1, reps do r = work(n) end
            return now() - t0, r
        end
        local dt = batch(wa)
        while dt < 0.004 and reps < 4096 do
            reps = reps * 2
            dt = batch(wa)
        end

        local ta, tb = {}, {}
        local rra, rrb
        for round = 1, ROUNDS do
            -- Alternate which engine goes first to cancel drift.
            if round % 2 == 1 then
                ta[#ta + 1], rra = batch(wa)
                tb[#tb + 1], rrb = batch(wb)
            else
                tb[#tb + 1], rrb = batch(wb)
                ta[#ta + 1], rra = batch(wa)
            end
        end

        local ma = median(ta) / reps
        local mb = median(tb) / reps
        rows[#rows + 1] = {
            id = p.id,
            before = ma * 1000,
            after = mb * 1000,
            ratio = mb / ma,
            same = tostring(rra) == tostring(rrb),
        }
    end
end

print("| Workload | Before ms | After ms | After/Before | Result |")
print("|---|---:|---:|---:|---:|")
local logsum, count = 0, 0
for _, r in ipairs(rows) do
    print(string.format("| %s | %.3f | %.3f | %.3fx | %s |",
        r.id, r.before, r.after, r.ratio, r.same and "ok" or "MISMATCH"))
    if r.ratio > 0 then
        logsum = logsum + math.log(r.ratio)
        count = count + 1
    end
end
if count > 0 then
    local gm = math.exp(logsum / count)
    print(string.format("| **geomean** | | | **%.3fx** | |", gm))
    print(string.format("\ngeomean speedup: %.2f%% (after/before = %.4f)",
        (1 - gm) * 100, gm))
end