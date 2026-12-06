return function(t)
    local P = t.P

    -- Locals, globals, multiple assignment.
    t:expect1("local x = 5; return x", 5)
    t:expect1("local a, b = 1, 2; a, b = b, a; return a * 10 + b", 21)
    t:expect1("local a, b = 1, 2, 3; return a * 10 + b", 12)
    t:expect1("local a, b = 1; return a * 10 + (b or 0)", 10)
    t:expect1("local a, b, c = 1, 2, 3; a, b, c = c, a, b; return a * 100 + b * 10 + c", 312)
    local env = {}
    local f = assert(t:compile("x = 42", env))
    local ok = pcall(f)
    t:check(ok and env.x == 42, "global assignment must write into env")
    t:expect1("return x", 9, { x = 9 })
    t:expect1("local x = 1; do local x = 2 end; return x", 1)
    t:expect1("local x = 1; local x = x + 1; local x = x + 1; return x", 3)

    -- goto / labels (LuaJIT extension). The `continue` shape, a backward
    -- loop, a forward jump over code, and a jump out of a nested block.
    t:expect([[
local out = {}
for i = 1, 6 do
    if i % 2 == 0 then goto continue end
    out[#out + 1] = i
    ::continue::
end
return table.concat(out, ",")
]], P("1,3,5"))

    t:expect([[
local i = 0
::again::
i = i + 1
if i < 3 then goto again end
return i
]], P(3))

    t:expect([[
local x = 0
goto skip
x = 99
::skip::
return x
]], P(0))

    t:expect([[
local n = 0
do
    n = 1
    goto done
end
n = 2
::done::
return n
]], P(1))

    t:expect([[
local t = {}
for i = 1, 3 do
    for j = 1, 3 do
        if j == 2 then goto next end
        t[#t + 1] = i .. ":" .. j
    end
    ::next::
end
return table.concat(t, " ")
]], P("1:1 2:1 3:1"))

    t:expect([[
local s = 0
local i = 0
while i < 6 do
    i = i + 1
    if i % 3 == 0 then goto cont end
    s = s + i
    ::cont::
end
return s
]], P(12))

    -- Invalid uses are rejected at compile time, like LuaJIT.
    t:compile_error("goto nowhere")
    t:compile_error("goto skip local a = 1 ::skip:: return a")
    t:compile_error("::a:: ::a:: return 1")
    t:compile_error("do ::x:: end return (function() goto x end)()")
    t:compile_error("return 1 ::x::")
    -- A label on its own is fine.
    t:expect1("::x:: return 1", 1)

    -- If/elseif/else and branch scopes.
    t:expect1("if true then return 1 else return 2 end", 1)
    t:expect1("if false then return 1 else return 2 end", 2)
    t:expect1("if nil then return 1 elseif 3 == 3 then return 3 else return 4 end", 3)
    t:expect1("if false then elseif false then elseif true then return 7 end return 8", 7)
    t:expect1("local x = 1; if false then local x = 2 else x = 3 end; return x", 3)
    t:expect1("local x = 1; if true then local x = 2 end; return x", 1)

    -- While.
    t:expect1("local i = 0; while i < 5 do i = i + 1 end; return i", 5)
    t:expect1("local i = 0; while true do i = i + 1; if i == 3 then break end end; return i", 3)
    t:expect1("local i = 0; while i < 3 do local x = i; i = x + 1 end; return i", 3)

    -- Repeat.
    t:expect1("local i = 0; repeat i = i + 1 until i == 3; return i", 3)
    t:expect1("local i = 0; repeat local x = i + 1; i = x until x == 4; return i", 4)
    t:expect1("local i = 0; repeat i = i + 1; if i == 2 then break end until false; return i", 2)
    t:expect1("local i = 0; repeat i = i + 1 until true; return i", 1)

    -- Numeric for.
    t:expect1("local s = 0; for i = 1, 5 do s = s + i end; return s", 15)
    t:expect1("local s = 0; for i = 5, 1, -2 do s = s + i end; return s", 9)
    t:expect1("local s = 0; for i = 1, 6, 2 do s = s + i end; return s", 9)
    t:expect1("local s = 0; for i = 1.5, 3.5, 0.5 do s = s + i end; return s", 12.5)
    t:expect1("local n = 0; for i = 1, 0 do n = n + 1 end; return n", 0)
    t:expect1("local n = 0; for i = 1, 3, 0.5 do n = n + 1 end; return n", 5)
    t:expect1("local s = 0; for i = '1', '3' do s = s + i end; return s", 6)
    t:expect1("local i = 99; for i = 1, 2 do end; return i", 99)
    t:expect1("local t = {}; for i = 1, 3 do t[#t + 1] = i; i = 100 end; return t[1] + t[2] + t[3]", 6)
    t:expect("local i = 5; local s = 0; for i = i, i + 1 do s = s + i end; return s, i", P(11, 5))

    -- Break and nested loops.
    t:expect1("local s = 0; for i = 1, 3 do for j = 1, 3 do if j == 2 then break end; s = s + 1 end end; return s", 3)
    t:expect1("local s = 0; for i = 1, 3 do if i == 2 then break end; s = s + i end; return s", 1)
    t:expect1("local n = 0; for i = 1, 2 do while true do n = n + 1; break end end; return n", 2)

    -- Generic for.
    t:expect1("local s = 0; for k, v in ipairs({10, 20, 30}) do s = s + v end; return s", 60)
    t:expect1("local s = 0; for k, v in pairs({a = 1, b = 2}) do s = s + v end; return s", 3)
    t:expect1("local s = 0; for k, v in next, {a = 1, b = 2} do s = s + v end; return s", 3)
    t:expect1([[
local function iter(state, ctrl)
    ctrl = ctrl + 1
    if ctrl <= state then return ctrl, ctrl * 2 end
end
local s = 0
for k, v in iter, 3, 0 do s = s + v end
return s
]], 12)
    t:expect1([[
local n = 0
local calls = 0
for k in function() calls = calls + 1; if calls == 1 then return false end; if calls == 2 then return 'x' end; return nil end do
    n = n + 1
end
return n
]], 2)
    t:expect([[
local t = {[false] = 'f', a = 1}
local count, ff, aa = 0, nil, nil
for k, v in pairs(t) do
    count = count + 1
    if k == false then ff = v else aa = v end
end
return count, ff, aa
]], P(2, "f", 1))
    t:expect1("local t = {}; for i = 1, 3 do t[i] = i end; local s = 0; for k, v in ipairs(t) do s = s + v end return s", 6)
    t:expect1("local n = 0; for k in function() return nil end do n = n + 1 end; return n", 0)

    -- Generic for evaluates the explist once.
    t:expect([[
local calls = 0
local function iterator()
    calls = calls + 1
    if calls == 1 then return 1 end
    return nil
end
local n = 0
for k in iterator do n = n + 1 end
return calls, n
]], P(2, 1))

    -- Scopes after loops and branches.
    t:expect1("local x = 1 for i = 1, 2 do local x = i end return x", 1)
    t:expect1("local x = 1 for k, v in ipairs({2, 3}) do local x = v end return x", 1)
    t:expect1("local x = 1 while x < 3 do local y = x; x = y + 1 end return x", 3)
    t:expect("local a, b = 1, 2 repeat local c = a + b; a = b; b = c until c > 10 return a, b, c", P(8, 13, nil))

    -- Generic for explist can expand the last call or vararg.
    t:expect([[
local function triple() return next, {a = 1, b = 2}, nil end
local s = 0
for k, v in triple() do s = s + v end
return s
]], P(3))

    t:expect([[
local function run(...)
    local s = 0
    for k, v in ... do s = s + v end
    return s
end
return run(next, {a = 1, b = 2}, nil)
]], P(3))

    -- Return from inside loops.
    t:expect([[
local function f()
    for i = 1, 5 do
        if i == 3 then return i end
    end
end
return f()
]], P(3))

    t:expect([[
local function f()
    while true do return 7 end
end
return f()
]], P(7))

    t:expect([[
local function f()
    repeat return 9 until true
end
return f()
]], P(9))

    -- Whole-loop ipairs fast path: one fused assignment as the loop body.
    local api = t.api
    local function hits()
        return (api and api.whole_loop_hits and api.whole_loop_hits()) or 0
    end
    local function ipairs_case(id, body, input, want, fast)
        local src = "return function(t) " .. body .. " end"
        local chunk = assert(t:compile(src, t.env))
        local work = chunk()
        local before = hits()
        local got = work(input)
        local used = hits() - before
        t:check(got == want, id .. ": got " .. tostring(got) ..
            ", want " .. tostring(want))
        if fast then
            t:check(used > 0, id .. ": fast path was not used")
        else
            t:check(used == 0, id .. ": fast path unexpectedly used")
        end
    end

    ipairs_case("ipairs sum",
        "local s=0; for i,v in ipairs(t) do s=s+v end; return s",
        { 1, 2, 3, 4 }, 10, true)
    ipairs_case("ipairs index sum",
        "local s=0; for i,v in ipairs(t) do s=s+i end; return s",
        { "a", "b", "c" }, 6, true)
    ipairs_case("ipairs count",
        "local n=0; for i,v in ipairs(t) do n=n+1 end; return n",
        { 10, 20, 30 }, 3, true)
    ipairs_case("ipairs one var sum",
        "local s=0; for i in ipairs(t) do s=s+i end; return s",
        { "a", "b", "c" }, 6, true)
    ipairs_case("ipairs one var count",
        "local n=0; for i in ipairs(t) do n=n+1 end; return n",
        { 1, 2, 3, 4 }, 4, true)
    ipairs_case("ipairs divide",
        "local s=64; for i,v in ipairs(t) do s=s/v end; return s",
        { 2, 4 }, 8, true)

    -- The loop frame is not at base 0 when a guest function calls another
    -- guest function; register checks must use absolute frame slots.
    local nested = assert(t:compile([[
return function(t)
    local function sum(t)
        local s = 0
        for i, v in ipairs(t) do s = s + v end
        return s
    end
    return sum(t)
end
]], t.env))()
    local before_nested = hits()
    t:check(nested({ 1, 2, 3, 4 }) == 10, "ipairs nested sum")
    t:check(hits() > before_nested, "ipairs nested fast path")
    ipairs_case("ipairs concat",
        [[local s=""; for i,v in ipairs(t) do s=s..v end; return s]],
        { "a", "b", "c" }, "abc", true)
    ipairs_case("ipairs nil hole",
        "local s=0; for i,v in ipairs(t) do s=s+v end; return s",
        { 1, 2, nil, 4 }, 3, true)
    ipairs_case("ipairs break",
        "local s=0; for i,v in ipairs(t) do if v==3 then break end; s=s+v end; return s",
        { 1, 2, 3, 4 }, 3, false)
    ipairs_case("ipairs two statements",
        "local s,c=0,0; for i,v in ipairs(t) do s=s+v; c=c+1 end; return s",
        { 1, 2, 3 }, 6, false)

    -- __index is still called in source order by the whole-loop path.
    local order = {}
    local mt = { __index = function(_, k)
        if k > 3 then return nil end
        order[#order + 1] = k
        return k
    end }
    local worker = assert(t:compile(
        "return function(t) local s=0; for i,v in ipairs(t) do s=s+v end; return s end",
        t.env))()
    local before_index = hits()
    t:check(worker(setmetatable({}, mt)) == 6, "ipairs __index sum")
    t:check(hits() > before_index, "ipairs __index fast path")
    t:check(table.concat(order, ",") == "1,2,3", "ipairs __index order")

    -- A guest-shadowed ipairs is not the host iterator and must not take it.
    local saved_ipairs = t.env.ipairs
    t.env.ipairs = function(tbl)
        local i = 0
        return function()
            i = i + 1
            if tbl[i] ~= nil then return i, tbl[i] end
        end
    end
    local before_custom = hits()
    local custom_result = worker({ 1, 2, 3 })
    t.env.ipairs = saved_ipairs
    t:check(custom_result == 6, "custom ipairs result")
    t:check(hits() == before_custom, "custom ipairs must not use fast path")

    -- The host loop still charges the instruction budget.
    local budget_worker = assert(t.custom(
        "return function(t) local s=0; for i,v in ipairs(t) do s=s+v end; return s end",
        t.env, { maxInstructions = 100 }))()
    local big = {}
    for i = 1, 1000 do big[i] = i end
    t:check(not pcall(budget_worker, big),
        "ipairs whole-loop respects maxInstructions")

    -- Whole-loop pairs: `next` takes the same host loop when the control
    -- starts nil and the body has one supported shape.
    ipairs_case("pairs sum",
        "local s=0; for k,v in pairs(t) do s=s+v end; return s",
        { a = 1, b = 2, c = 3 }, 6, true)
    ipairs_case("pairs key sum",
        "local s=0; for k,v in pairs(t) do s=s+k end; return s",
        { [1] = 10, [2] = 20, [3] = 30 }, 6, true)
    ipairs_case("pairs count",
        "local n=0; for k,v in pairs(t) do n=n+1 end; return n",
        { a = 1, b = 2, c = 3 }, 3, true)
    ipairs_case("pairs false values",
        "local n=0; for k,v in pairs(t) do n=n+1 end; return n",
        { a = false, b = 2 }, 2, true)
    ipairs_case("pairs empty",
        "local n=0; for k,v in pairs(t) do n=n+1 end; return n",
        {}, 0, true)
    ipairs_case("pairs one var count",
        "local n=0; for k in pairs(t) do n=n+1 end; return n",
        { a = 1, b = 2 }, 2, true)
    ipairs_case("pairs one var key sum",
        "local s=0; for k in pairs(t) do s=s+k end; return s",
        { [1] = 1, [2] = 2 }, 3, true)
    ipairs_case("pairs explicit control",
        "local n=0; for k,v in next, t, 'a' do n=n+1 end; return n",
        { a = 1 }, 0, false)

    local function loop_table_case(id, body, input, check, fast)
        local chunk = assert(t:compile(
            "return function(t) " .. body .. " end", t.env))
        local work = chunk()
        local before = hits()
        local got = work(input)
        local used = hits() - before
        t:check(check(got), id .. ": wrong result")
        if fast then
            t:check(used > 0, id .. ": fast path was not used")
        else
            t:check(used == 0, id .. ": fast path unexpectedly used")
        end
    end

    local function array_check(...)
        local want = { ... }
        return function(got)
            if type(got) ~= "table" or #got ~= #want then return false end
            for i = 1, #want do
                if got[i] ~= want[i] then return false end
            end
            return true
        end
    end

    loop_table_case("ipairs copy",
        "local o={}; for i,v in ipairs(t) do o[i]=v end; return o",
        { 4, 5, 6 }, array_check(4, 5, 6), true)
    loop_table_case("ipairs copy index",
        "local o={}; for i,v in ipairs(t) do o[i]=i end; return o",
        { 9, 9, 9 }, array_check(1, 2, 3), true)
    loop_table_case("ipairs const fill",
        "local o={}; for i,v in ipairs(t) do o[i]=0 end; return o",
        { 9, 9, 9 }, array_check(0, 0, 0), true)
    loop_table_case("ipairs store one var",
        "local o={}; for i in ipairs(t) do o[i]=i end; return o",
        { 9, 9 }, array_check(1, 2), true)
    loop_table_case("ipairs append one var",
        "local o={}; for i in ipairs(t) do o[#o+1]=i end; return o",
        { 9, 9 }, array_check(1, 2), true)
    loop_table_case("ipairs append",
        "local o={}; for i,v in ipairs(t) do o[#o+1]=v end; return o",
        { 4, 5, 6 }, array_check(4, 5, 6), true)
    loop_table_case("ipairs append index",
        "local o={}; for i,v in ipairs(t) do o[#o+1]=i end; return o",
        { 9, 9, 9 }, array_check(1, 2, 3), true)
    loop_table_case("ipairs copy hole",
        "local o={}; for i,v in ipairs(t) do o[i]=v end; return o",
        { 1, 2, nil, 4 }, array_check(1, 2), true)
    loop_table_case("ipairs append hole",
        "local o={}; for i,v in ipairs(t) do o[#o+1]=v end; return o",
        { 1, 2, nil, 4 }, array_check(1, 2), true)
    loop_table_case("ipairs append nonempty",
        "local o={9}; for i,v in ipairs(t) do o[#o+1]=v end; return o",
        { 1, 2, 3 }, array_check(9, 1, 2, 3), true)
    loop_table_case("ipairs store expression",
        "local o={}; for i,v in ipairs(t) do o[i]=v+1 end; return o",
        { 1, 2 }, array_check(2, 3), false)
    loop_table_case("ipairs append expression",
        "local o={}; for i,v in ipairs(t) do o[#o+1]=v+1 end; return o",
        { 1, 2 }, array_check(2, 3), false)

    loop_table_case("pairs copy",
        "local o={}; for k,v in pairs(t) do o[k]=v end; return o",
        { a = 1, b = 2, c = 3 },
        function(o)
            return type(o) == "table" and o.a == 1 and o.b == 2 and o.c == 3
        end, true)
    loop_table_case("pairs copy false",
        "local o={}; for k,v in pairs(t) do o[k]=v end; return o",
        { a = false, b = 2 },
        function(o)
            return type(o) == "table" and o.a == false and o.b == 2
        end, true)
    loop_table_case("pairs store key",
        "local o={}; for k,v in pairs(t) do o[k]=k end; return o",
        { [1] = 10, [2] = 20 },
        function(o)
            return type(o) == "table" and o[1] == 1 and o[2] == 2
        end, true)
    loop_table_case("pairs store value key",
        "local o={}; for k,v in pairs(t) do o[v]=k end; return o",
        { a = 1, b = 2 },
        function(o)
            return type(o) == "table" and o[1] == "a" and o[2] == "b"
        end, true)
    loop_table_case("pairs store value key false",
        "local o={}; for k,v in pairs(t) do o[v]=k end; return o",
        { a = false, b = 2 },
        function(o)
            return type(o) == "table" and o[false] == "a" and o[2] == "b"
        end, true)
    loop_table_case("pairs append",
        "local o={}; for k,v in pairs(t) do o[#o+1]=v end; return o",
        { a = 1, b = 2, c = 3 },
        function(o)
            if type(o) ~= "table" or #o ~= 3 then return false end
            return o[1] + o[2] + o[3] == 6
        end, true)
    loop_table_case("pairs append false",
        "local o={}; for k,v in pairs(t) do o[#o+1]=v end; return o",
        { a = false, b = 2 },
        function(o)
            if type(o) ~= "table" or #o ~= 2 then return false end
            return (o[1] == false and o[2] == 2)
                or (o[1] == 2 and o[2] == false)
        end, true)

    -- A __newindex target is still written in source order.
    local seen = {}
    local proxy = setmetatable({}, {
        __newindex = function(_, k, v)
            seen[#seen + 1] = tostring(k) .. "=" .. tostring(v)
        end,
    })
    local store_worker = assert(t:compile(
        "return function(t, o) for i,v in ipairs(t) do o[i]=v end; return o end",
        t.env))()
    local before_store = hits()
    local store_result = store_worker({ 7, 8 }, proxy)
    t:check(store_result == proxy, "ipairs store __newindex result")
    t:check(hits() > before_store, "ipairs store __newindex fast path")
    t:check(table.concat(seen, ",") == "1=7,2=8",
        "ipairs store __newindex order")

    -- Append targets with metatables keep the per-iteration length path.
    local append_seen = {}
    local append_proxy = setmetatable({}, {
        __newindex = function(tbl, k, v)
            append_seen[#append_seen + 1] = tostring(k) .. "=" .. tostring(v)
            rawset(tbl, k, v)
        end,
    })
    local append_worker = assert(t:compile(
        "return function(t, o) for i,v in ipairs(t) do o[#o+1]=v end; return o end",
        t.env))()
    local before_append_meta = hits()
    local append_meta_result = append_worker({ 5, 6 }, append_proxy)
    t:check(hits() > before_append_meta,
        "ipairs append metatable fast path")
    t:check(table.concat(append_seen, ",") == "1=5,2=6",
        "ipairs append metatable order")
    t:check(append_meta_result[1] == 5 and append_meta_result[2] == 6,
        "ipairs append metatable result")

    local indexed = setmetatable({}, {
        __index = function(_, k)
            if k <= 2 then return k * 10 end
        end,
    })
    local index_append = assert(t:compile(
        "return function(t) local o={}; for i,v in ipairs(t) do o[#o+1]=v end; return o end",
        t.env))()
    local before_index_append = hits()
    local index_append_out = index_append(indexed)
    t:check(hits() > before_index_append,
        "ipairs append __index fast path")
    t:check(index_append_out[1] == 10 and index_append_out[2] == 20
        and #index_append_out == 2, "ipairs append __index")

    -- Nested calls put the loop frame above base 0 for both shapes.
    local nested_copy = assert(t:compile([[
return function(t)
    local function copy(t)
        local o = {}
        for k, v in pairs(t) do o[k] = v end
        return o
    end
    return copy(t)
end
]], t.env))()
    local before_nested_copy = hits()
    local nested_copy_out = nested_copy({ a = 1, b = 2 })
    t:check(nested_copy_out.a == 1 and nested_copy_out.b == 2,
        "pairs nested copy")
    t:check(hits() > before_nested_copy, "pairs nested copy fast path")

    local nested_append = assert(t:compile([[
return function(t)
    local function collect(t)
        local o = {}
        for i, v in ipairs(t) do o[#o + 1] = v end
        return o
    end
    return collect(t)
end
]], t.env))()
    local before_nested_append = hits()
    local nested_append_out = nested_append({ 3, 4 })
    t:check(nested_append_out[1] == 3 and nested_append_out[2] == 4,
        "ipairs nested append")
    t:check(hits() > before_nested_append,
        "ipairs nested append fast path")

    -- A guest-shadowed pairs is a custom iterator; the fast path stays off.
    local saved_pairs = t.env.pairs
    local pairs_worker = assert(t:compile(
        "return function(t) local s=0; for k,v in pairs(t) do s=s+v end; return s end",
        t.env))()
    t.env.pairs = function(tbl)
        local keys = {}
        for k in next, tbl do keys[#keys + 1] = k end
        local i = 0
        return function()
            i = i + 1
            local k = keys[i]
            if k ~= nil then return k, tbl[k] end
        end
    end
    local before_custom_pairs = hits()
    local custom_pairs_result = pairs_worker({ a = 1, b = 2 })
    t.env.pairs = saved_pairs
    t:check(custom_pairs_result == 3, "custom pairs result")
    t:check(hits() == before_custom_pairs,
        "custom pairs must not use fast path")

    local pairs_budget = assert(t.custom(
        "return function(t) local s=0; for k,v in pairs(t) do s=s+v end; return s end",
        t.env, { maxInstructions = 100 }))()
    local pairs_big = {}
    for i = 1, 1000 do pairs_big["k" .. i] = i end
    t:check(not pcall(pairs_budget, pairs_big),
        "pairs whole-loop respects maxInstructions")

    -- A type the host loop cannot handle safely re-enters the fused body, so
    -- the guest line is kept and __index is not called twice.
    local mixed = assert(t:compile([[
return function(t)
    local order = {}
    local mt = { __index = function(_, k)
        order[#order + 1] = k
        if k == 1 then return 1 elseif k == 2 then return "x" end
    end }
    local tt = setmetatable({}, mt)
    local ok, err = pcall(function()
        local s = 0
        for i, v in ipairs(tt) do s = s + v end
        return s
    end)
    return ok, err, order
end
]], t.env))()
    local ok_mixed, err_mixed, order_mixed = mixed()
    t:check(ok_mixed == false and type(err_mixed) == "string"
        and err_mixed:find(":10:", 1, true) ~= nil
        and err_mixed:find("attempt to", 1, true) ~= nil
        and err_mixed:find("string", 1, true) ~= nil,
        "whole-loop fallback keeps guest line")
    t:check(table.concat(order_mixed, ",") == "1,2",
        "whole-loop fallback reads __index once")

    -- Numeric-for whole-loop: upvalue-indexed add/write and local/upvalue
    -- append, including negative steps and fallback through the fused body.
    local function numeric_hits()
        return (api and api.numeric_fast_hits and api.numeric_fast_hits()) or 0
    end
    local function work(src)
        return assert(t:compile(src, t.env))()
    end

    local up_read = work([[
local a = { 3, 4, 5, 6 }
return function(n)
    local s = 0
    for i = 1, n do s = s + a[i] end
    return s
end
]])
    local before_num = numeric_hits()
    t:check(up_read(4) == 18, "numeric upvalue read")
    t:check(numeric_hits() > before_num, "numeric upvalue read fast path")

    local up_write = work([[
local a = {}
return function(n)
    for i = 1, n do a[i] = i end
    return a[1], a[n], #a
end
]])
    before_num = numeric_hits()
    local uw1, uwn, uwlen = up_write(5)
    t:check(uw1 == 1 and uwn == 5 and uwlen == 5,
        "numeric upvalue write")
    t:check(numeric_hits() > before_num, "numeric upvalue write fast path")

    local local_append = work([[
return function(n)
    local a = {}
    for i = 1, n do a[#a + 1] = i end
    return a[1], a[n], #a
end
]])
    before_num = numeric_hits()
    local la1, lan, lalen = local_append(5)
    t:check(la1 == 1 and lan == 5 and lalen == 5,
        "numeric local append")
    t:check(numeric_hits() > before_num, "numeric local append fast path")

    local up_append = work([[
local a = {}
return function(n)
    for i = 1, n do a[#a + 1] = i end
    return a[1], a[n], #a
end
]])
    before_num = numeric_hits()
    local ua1, uan, ualen = up_append(5)
    t:check(ua1 == 1 and uan == 5 and ualen == 5,
        "numeric upvalue append")
    t:check(numeric_hits() > before_num, "numeric upvalue append fast path")

    local up_append_nonempty = work([[
local a = { 9, 8 }
return function(n)
    for i = 1, n do a[#a + 1] = i end
    return #a, a[1], a[3]
end
]])
    before_num = numeric_hits()
    local ne_len, ne_first, ne_third = up_append_nonempty(2)
    t:check(ne_len == 4 and ne_first == 9 and ne_third == 1,
        "numeric upvalue append nonempty")
    t:check(numeric_hits() > before_num,
        "numeric upvalue append nonempty fast path")

    local up_read_neg = work([[
local a = { 1, 2, 3, 4, 5 }
return function(n)
    local s = 0
    for i = n, 1, -1 do s = s + a[i] end
    return s
end
]])
    before_num = numeric_hits()
    t:check(up_read_neg(5) == 15, "numeric upvalue read negative step")
    t:check(numeric_hits() > before_num,
        "numeric upvalue read negative step fast path")

    local up_append_neg = work([[
local a = {}
return function(n)
    for i = n, 1, -1 do a[#a + 1] = i end
    return a[1], a[n], #a
end
]])
    before_num = numeric_hits()
    local na1, nan, nalen = up_append_neg(5)
    t:check(na1 == 5 and nan == 1 and nalen == 5,
        "numeric upvalue append negative step")
    t:check(numeric_hits() > before_num,
        "numeric upvalue append negative step fast path")

    local up_write_step = work([[
local a = {}
return function(n)
    for i = 1, n, 2 do a[i] = i end
    return a[1], a[3], a[5], a[2]
end
]])
    before_num = numeric_hits()
    local s1, s3, s5, s2 = up_write_step(5)
    t:check(s1 == 1 and s3 == 3 and s5 == 5 and s2 == nil,
        "numeric upvalue write stride")
    t:check(numeric_hits() > before_num,
        "numeric upvalue write stride fast path")

    local nested_num = work([[
local a = { 1, 2, 3 }
return function(n)
    local function sum(n)
        local s = 0
        for i = 1, n do s = s + a[i] end
        return s
    end
    return sum(n)
end
]])
    before_num = numeric_hits()
    t:check(nested_num(3) == 6, "numeric upvalue nested call")
    t:check(numeric_hits() > before_num,
        "numeric upvalue nested fast path")

    -- `s = s + select(i, ...)`: the whole vararg reduction runs in one
    -- dispatch; a non-number element re-enters the fused body.
    local vararg_sum = work([[
return function(...)
    local s = 0
    local n = select("#", ...)
    for i = 1, n do s = s + select(i, ...) end
    return s
end
]])
    before_num = numeric_hits()
    t:check(vararg_sum(1, 2, 3, 4, 5) == 15, "vararg select sum")
    t:check(numeric_hits() > before_num, "vararg select sum fast path")
    local okv, errv = pcall(vararg_sum, 1, "x")
    local emsg = tostring(errv)
    t:check(not okv and
        (emsg:find("arithmetic", 1, true) ~= nil or
         emsg:find("attempt to add", 1, true) ~= nil),
        "vararg select sum non-number fallback")

    -- Metatables force the ordinary body for the current iteration.
    local meta_read = work([[
local order = {}
local a = setmetatable({}, { __index = function(_, k)
    order[#order + 1] = k
    if k <= 3 then return k end
end })
return function(n)
    local s = 0
    for i = 1, n do s = s + a[i] end
    return s, order
end
]])
    before_num = numeric_hits()
    local mr_sum, mr_order = meta_read(3)
    t:check(mr_sum == 6 and table.concat(mr_order, ",") == "1,2,3",
        "numeric upvalue read metatable")
    t:check(numeric_hits() == before_num,
        "numeric metatable read uses fused body")

    local meta_write = work([[
local seen = {}
local a = setmetatable({}, { __newindex = function(t, k, v)
    seen[#seen + 1] = k
    rawset(t, k, v)
end })
return function(n)
    for i = 1, n do a[i] = i end
    return #a, seen
end
]])
    before_num = numeric_hits()
    local mw_len, mw_seen = meta_write(3)
    t:check(mw_len == 3 and table.concat(mw_seen, ",") == "1,2,3",
        "numeric upvalue write metatable")
    t:check(numeric_hits() == before_num,
        "numeric metatable write uses fused body")

    local meta_append = work([[
return function(n)
    local seen = {}
    local a = setmetatable({}, { __newindex = function(t, k, v)
        seen[#seen + 1] = k
        rawset(t, k, v)
    end })
    for i = 1, n do a[#a + 1] = i end
    return #a, seen
end
]])
    before_num = numeric_hits()
    local ma_len, ma_seen = meta_append(3)
    t:check(ma_len == 3 and table.concat(ma_seen, ",") == "1,2,3",
        "numeric local append metatable")
    t:check(numeric_hits() == before_num,
        "numeric metatable append uses fused body")

    local meta_up_append = work([[
local seen = {}
local a = setmetatable({}, { __newindex = function(t, k, v)
    seen[#seen + 1] = k
    rawset(t, k, v)
end })
return function(n)
    for i = 1, n do a[#a + 1] = i end
    return #a, seen
end
]])
    before_num = numeric_hits()
    local mua_len, mua_seen = meta_up_append(3)
    t:check(mua_len == 3 and table.concat(mua_seen, ",") == "1,2,3",
        "numeric upvalue append metatable")
    t:check(numeric_hits() == before_num,
        "numeric upvalue metatable append uses fused body")

    local mixed_num = work([[
local a = { 1, "x", 3 }
return function()
    local ok, err = pcall(function()
        local s = 0
        for i = 1, 3 do s = s + a[i] end
        return s
    end)
    return ok, err
end
]])
    local ok_num, err_num = mixed_num()
    t:check(ok_num == false and type(err_num) == "string"
        and err_num:find(":5:", 1, true) ~= nil
        and err_num:find("attempt to", 1, true) ~= nil,
        "numeric fallback keeps guest line")

    local non_table = work([[
local a = 5
return function()
    local ok, err = pcall(function()
        for i = 1, 3 do a[i] = i end
    end)
    return ok, err
end
]])
    local ok_nt, err_nt = non_table()
    t:check(ok_nt == false and type(err_nt) == "string"
        and err_nt:find("attempt to", 1, true) ~= nil,
        "numeric non-table fallback")

    local numeric_budget = assert(t.custom([[
local a = {}
return function(n)
    for i = 1, n do a[i] = i end
    return a[n]
end
]], t.env, { maxInstructions = 100 }))()
    t:check(not pcall(numeric_budget, 1000),
        "numeric whole-loop respects maxInstructions")

    -- Counter append (`c = c + 1; a[c] = i`) and `table.insert` append are
    -- whole-loop numeric bodies too.
    local counter_loop = work([[
return function(n)
    local a, c = {}, 0
    for i = 1, n do
        c = c + 1
        a[c] = i
    end
    return c, a[1], a[n]
end
]])
    before_num = numeric_hits()
    local cl_c, cl_first, cl_last = counter_loop(5)
    t:check(cl_c == 5 and cl_first == 1 and cl_last == 5,
        "numeric counter append")
    t:check(numeric_hits() > before_num, "numeric counter fast path")

    local counter_bad = work([[
return function()
    local a, c = {}, "x"
    local ok, err = pcall(function()
        for i = 1, 3 do
            c = c + 1
            a[c] = i
        end
    end)
    return ok, err
end
]])
    before_num = numeric_hits()
    local cb_ok, cb_err = counter_bad()
    t:check(cb_ok == false and type(cb_err) == "string" and
        cb_err:find(":5:", 1, true) ~= nil,
        "numeric counter fallback keeps error line")
    t:check(numeric_hits() == before_num,
        "numeric counter fallback does not enter host loop")

    local insert_loop = work([[
return function(n)
    local a = {}
    for i = 1, n do table.insert(a, i) end
    return #a, a[1], a[n]
end
]])
    before_num = numeric_hits()
    local il_len, il_first, il_last = insert_loop(5)
    t:check(il_len == 5 and il_first == 1 and il_last == 5,
        "numeric table.insert append")
    t:check(numeric_hits() > before_num, "numeric table.insert fast path")

    local insert_mt = work([[
return function(n)
    local seen = {}
    local a = setmetatable({}, { __newindex = function(tbl, k, v)
        seen[#seen + 1] = k
        rawset(tbl, k, v)
    end })
    for i = 1, n do table.insert(a, i) end
    return #a, seen
end
]])
    before_num = numeric_hits()
    local im_len = insert_mt(3)
    -- LuaJIT's table.insert bypasses __newindex; PUC 5.4 honors it. Both are
    -- native behavior, so only the length and the fallback are asserted.
    t:check(im_len == 3, "numeric table.insert metatable fallback")
    t:check(numeric_hits() == before_num,
        "numeric table.insert metatable uses calls")

    -- Zero-argument calls through upvalues and table fields use CALL_0; the
    -- original CALLD remains the fallback for nil, __call and special natives.
    local zero_up = work([[
local f = function() return 3 end
return function(n)
    local s = 0
    for i = 1, n do s = s + f() end
    return s
end
]])
    t:check(zero_up(4) == 12, "zero-arg upvalue call")

    local zero_field = work([[
local class = { f = function() return 3 end }
return function(n)
    local s = 0
    for i = 1, n do s = s + class.f() end
    return s
end
]])
    t:check(zero_field(4) == 12, "zero-arg field call")

    local zero_two = work([[
local f = function() return 1, 2 end
return function(n)
    local s = 0
    for i = 1, n do
        local _, b = f()
        s = s + b
    end
    return s
end
]])
    t:check(zero_two(4) == 8, "zero-arg multi-return call")

    local zero_callable = work([[
return function()
    local t = setmetatable({}, { __call = function() return 5 end })
    return t()
end
]])
    t:check(zero_callable() == 5, "zero-arg __call fallback")

    local zero_special = work([[
return function()
    local p = pcall
    local ok, err = pcall(p)
    return ok, err
end
]])
    local zs_ok, zs_err = zero_special()
    t:check(zs_ok == false and type(zs_err) == "string" and
        zs_err:find("bad argument", 1, true) ~= nil,
        "zero-arg special native falls back")

    local zero_stmt = work([[
local n = 0
local function bump() n = n + 1 end
return function(count)
    for i = 1, count do bump() end
    return n
end
]])
    t:check(zero_stmt(4) == 4, "zero-arg statement call")

    -- Constant-return callees with arguments skip the frame too, including
    -- the 1- and 2-argument fused call forms.
    local const_arg = work([[
local function make() return function(x) return 7 end end
local f = make()
return function(v) return f(v) end
]])
    t:check(const_arg(1) == 7, "const-return one-argument call")

    local const_arg2 = work([[
local function make() return function(a, b) return 8, 9 end end
local f = make()
return function(x, y)
    local a, b = f(x, y)
    return a, b
end
]])
    local ca1, ca2 = const_arg2(1, 2)
    t:check(ca1 == 8 and ca2 == 9, "const-return two-argument call")
end
