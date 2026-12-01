local function pack(...)
    return { n = select("#", ...), ... }
end

-- Weak keys AND weak values: a live guest closure keeps its own record alive
-- through its host upvalue, while the registry must not keep a finalizer
-- closure's upvalues reachable during a userdata collection cycle (a
-- weak-key-only table would, and the finalizer would never run).
local closure_info = setmetatable({}, { __mode = "kv" })

-- Special host functions intercepted in CALLD (getfenv, setfenv, error,
-- pcall, xpcall, select). Checked with a single table lookup so ordinary C
-- calls (math.*, string.*, next, ...) skip the six-way branch chain.
local special_native = {}
if getfenv then special_native[getfenv] = 1 end
if setfenv then special_native[setfenv] = 2 end
if error then special_native[error] = 3 end
if pcall then special_native[pcall] = 4 end
if xpcall then special_native[xpcall] = 5 end
if select then special_native[select] = 6 end

-- The host's own global table. Guest `getfenv(0)` must not expose it, but a
-- coroutine whose environment was replaced by debug.setfenv(co, t) is allowed
-- to report that thread-local table.
local host_globals = getfenv and getfenv(0) or nil

-- Reusable records for host -> guest callbacks (table.sort comparators,
-- metamethods, gsub callbacks). Run_closure allocates a trace table, a value
-- stack, a frame list, a frame free list and a root frame on every entry; a
-- callback that runs once per element would otherwise allocate them hundreds
-- of thousands of times.
--
-- They are kept together in one context record: taking five separate pools
-- cost ~190 ns per callback (ten table operations and ten function calls),
-- while one context with the tables pre-attached costs two pool operations
-- plus four field reads. Measured: a host -> guest entry of an empty function
-- went from 500 ns to 345 ns, sort_records -21%.
local pool_ctx = {}
local function new_ctx()
    return { __S = {}, __frames = {}, __free = {}, __cur = {} }
end
-- Trace tables for protected calls: `pcall(guest)` used to allocate one per
-- call, which is pure GC pressure in a loop.
local pool_tr = {}
local function pool_put(pool, t)
    if #pool < 32 then pool[#pool + 1] = t end
end

-- Default execution policy. All limits can be overridden per chunk through
-- the optional third argument to custom_loadstring.
local DEFAULT_LIMITS = {
    maxSourceBytes = 4 * 1024 * 1024,
    maxCodeSlots = 8 * 1024 * 1024,
    maxInstructions = 50 * 1000 * 1000,
    maxCallDepth = 10000,
    maxStack = 1000000,
    maxArgs = 1000,
    maxReturns = 1000,
}

-- Fused ("super") opcodes produced by the post-compile peephole pass.
-- All are >= 52; normal opcodes remain 1..51.
