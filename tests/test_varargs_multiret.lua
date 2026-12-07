return function(t)
    local P = t.P

    t:expect("return 1, 2, 3", P(1, 2, 3))
    t:expect("return", P())
    t:expect("local function f() return 1, 2, 3 end return f()", P(1, 2, 3))
    t:expect("local function f() return 1, 2, 3 end return (f())", P(1))
    t:expect("local function f() return 1, 2, 3 end return f(), 9", P(1, 9))
    t:expect("local function f() return 1, 2, 3 end return 0, f()", P(0, 1, 2, 3))

    t:expect("local function f() return 1, 2, 3 end local a, b, c = f() return a, b, c", P(1, 2, 3))
    t:expect("local function f() return 1, 2, 3 end local a, b = f() return a, b", P(1, 2))
    t:expect("local function f() return 1, 2, 3 end local a = f() return a", P(1))
    t:expect("local function f() return 1, 2, 3 end local a, b, c = f(), 9 return a, b, c", P(1, 9, nil))
    t:expect("local function f() return 1, 2, 3 end local a, b = f(), 9 return a, b", P(1, 9))
    t:expect("local function f() return 1, 2, 3 end local a, b, c = 0, f() return a, b, c", P(0, 1, 2))

    t:expect("local function f() return 1, 2, 3 end local t = {f()} return t[1], t[2], t[3]", P(1, 2, 3))
    t:expect("local function f() return 1, 2, 3 end local t = {0, f()} return t[1], t[2], t[4]", P(0, 1, 3))
    t:expect("local function f() return 1, 2, 3 end local t = {f(), 0} return t[1], t[2]", P(1, 0))

    t:expect([[
local function f() return 2, 3 end
local function g(a, b, c) return a * 100 + b * 10 + c end
return g(1, f())
]], P(123))

    t:expect([[
local function f() return 2, 3 end
local function g(a, b, c) return a * 100 + b * 10 + (c or 0) end
return g(f(), 1)
]], P(210))

    t:expect([[
local function f() return end
local function g(...) return select('#', ...) end
return g(f())
]], P(0))

    t:expect([[
local function f() return nil, 2, 3 end
local a, b, c = f()
return a, b, c
]], P(nil, 2, 3))

    -- Varargs.
    t:expect("local function f(...) return ... end return f(1, 2, 3)", P(1, 2, 3))
    t:expect("local function f(a, ...) return a, ... end return f(1, 2, 3)", P(1, 2, 3))
    t:expect("local function f(a, b, ...) return a, b, select('#', ...), ... end return f(1, 2, 3, 4)", P(1, 2, 2, 3, 4))
    t:expect("local function f(...) return select('#', ...) end return f()", P(0))
    t:expect("local function f(...) return select('#', ...) end return f(nil, nil)", P(2))
    t:expect("local function f(...) return select(2, ...) end return f(1, 2, 3)", P(2, 3))
    t:expect("local function f(...) return {...} end local t = f(1, 2, 3) return #t, t[1], t[3]", P(3, 1, 3))
    t:expect("local function f(...) return {0, ...} end local t = f(1, 2, 3) return #t, t[1], t[4]", P(4, 0, 3))
    t:expect("local function f(...) local a, b, c = ... return a, b, c end return f(1, 2, 3)", P(1, 2, 3))
    t:expect("local function f(...) local a, b, c = 0, ... return a, b, c end return f(1, 2)", P(0, 1, 2))
    t:expect("local function f(...) local function g(...) return ... end return g(...) end return f(1, 2, 3)", P(1, 2, 3))
    t:expect("local function f(a, ...) return function(...) return a, ... end end local g = f(1, 2, 3) return g(4, 5)", P(1, 4, 5))
    t:expect("local function f(...) return ... end return f()", P())
    t:expect("local function f(...) return ... end local a, b, c = f(1, 2) return a, b, c", P(1, 2, nil))
    t:expect("local function f(...) return ... end local t = {f(1, 2)} return #t, t[2]", P(2, 2))
    t:expect("local function f(...) return ... end local function g(...) return select('#', ...), ... end return g(f(1, 2, 3))", P(3, 1, 2, 3))
    t:expect("local function f(...) return select('#', ...), ... end return f(1, nil, 3)", P(3, 1, nil, 3))

    -- Direct fused vararg frames: five-argument local/upvalue/global calls.
    t:expect([[
local function f(a, b, c, ...)
    return a, b, c, select('#', ...), ...
end
local f2 = f
local a, b, c, n, x, y = f2(1, 2, 3, 4, 5)
return a, b, c, n, x, y
]], P(1, 2, 3, 2, 4, 5))
    t:expect([[
local function f(a, b, ...)
    return a, b, select('#', ...), ...
end
local function g(...)
    return f(1, 2, 3, 4)
end
return g()
]], P(1, 2, 2, 3, 4))
    t:expect([[
f = function(a, b, ...)
    return a, b, select('#', ...), ...
end
return f(1, 2, 3, 4, 5)
]], P(1, 2, 3, 3, 4, 5))
    t:expect([[
local function f(a, ...)
    return arg[1], arg[2], arg.n
end
return f(0, 7, 8)
]], P(7, 8, 2))

    -- Top-level chunk is vararg.
    t:expect("return ...", P(7, 8, 9), t.env, 7, 8, 9)
    t:expect("return select('#', ...)", P(2), t.env, nil, nil)

    -- select() fast path and edge cases.
    t:compare("local function f(...) return select(-1, ...) end return f(1, 2, 3)")
    t:compare("local function f(...) return select(-2, ...) end return f(1, 2, 3)")
    t:compare("local function f(...) return select(4, ...) end return f(1, 2, 3)")
    t:compare("local function f(...) return select(9, ...) end return f(1, 2, 3)")
    t:compare("local function f(...) return select('#') end return f(1, 2, 3)")
    t:compare("local function f(...) local a, b, c = select(2, ...) return a, b, c end return f(1, 2, 3)")
    t:compare("local function f(...) return select(2, ...), 9 end return f(1, 2, 3)")
    t:runtime_error("local function f(...) return select(-4, ...) end return f(1, 2, 3)")

    -- Non-vararg function cannot use ...
    t:compile_error("local function f() return ... end")
    t:compile_error("local f = function() return ... end")
    t:compile_error("function f() return ... end")
    t:compile_error("local function f() local g = function() return ... end end")

    -- Native and custom multi-return interop.
    t:expect("return string.find('hello', 'll')", P(3, 4), t.env)
    t:compare("local function f() return 1, 2, 3 end local function g(...) return select('#', ...), ... end return g(f())")
    t:compare("local function f() return 1, 2, 3 end return f(), f()")
    t:compare("local function f() return end local a, b = 1, 2 a, b = f() return a, b")
    t:compare("local function f() return end local t = {0, f()} return #t, t[1]")

    -- Open-argument ABI: a pure f(...) passes the caller's vararg table
    -- through to the callee (tail and non-tail), with fixed-parameter
    -- callees and non-guest callees still falling back to the ordinary path.
    t:compare([[
local function f(...)
  local s = 0
  local n = select('#', ...)
  for i = 1, n do s = s + select(i, ...) end
  return s
end
local function g(...) return f(...) end
return g(1, 2, 3)
]])
    t:compare([[
local function f(...) return select('#', ...), ... end
local function g(...) local a, b, c = f(...); return a, b, c end
return g(4, 5)
]])
    t:compare([[
local function f(a, b) return a + b end
local function g(...) return f(...) end
return g(4, 5, 99)
]])
    t:compare([[
local function f(a, ...) return a + select('#', ...) end
local function g(...) return f(...) end
return g(4, 5, 6)
]])
    t:compare([[
local function f(...) return select('#', ...), ... end
local function g(...) return f(...) end
return g(false, nil, 0)
]])
    t:compare([[
local function f(...) return select('#', ...) end
local function g(...) return math.max(...) end
return g(1, 9, 2)
]])
    t:compare([[
local function f(...) return arg and arg.n or select('#', ...) end
local function g(...) return f(...) end
return g(1, 2, 3)
]])
    t:compare([[
local function f(...) end
local function g(...) f(...) end
return g(1, 2, 3)
]])
    t:compare([[
local function f(...) return select('#', ...) end
local function g(...) local h = f; return h(...) end
return g(1, 2, 3)
]])
    t:compare([[
f = function(...) return select('#', ...) end
local function g(...) return f(...) end
return g(1, 2, 3)
]])
    t:compare([[
local function f(...) return ... end
local function g(...) local t = {f(...)}; return #t, t[1], t[3] end
return g(1, 2, 3)
]])
    t:compare([[
local function f(...) return select('#', ...) end
local function h(a, b) return a + b end
local function g(...) return h(f(...), 10) end
return g(1, 2, 3)
]])
    t:compare([[
local function f(a, ...) return a + select('#', ...) end
local function g(x, ...) return f(x, ...) end
return g(4, 5, 6)
]])
    t:compare([[
local function f(a, ...) return a + select('#', ...) end
local function g(x, ...) local r = f(x, ...); return r end
return g(4, 5, 6)
]])
    t:compare([[
local function f(a, ...) return a + select('#', ...) end
local function g(...) return f(7, ...) end
return g(5, 6)
]])
    t:compare([[
local function f(a, b) return a * 100 + b end
local function g(x, ...) return f(x, ...) end
return g(4, 5, 6)
]])
    t:compare([[
local function f(a, b, ...) return a * 100 + b + select('#', ...) end
local function g(x, ...) return f(x, ...) end
return g(4, 5, 6)
]])
    t:compare([[
local function f(a, b, ...) return a * 100 + b + select('#', ...) end
local function g(x, y, ...) return f(x, y, ...) end
return g(4, 5, 6)
]])
    t:compare([[
local function f(a, b, c) return a * 100 + b * 10 + c end
local function g(x, y, z, ...) return f(x, y, z, ...) end
return g(4, 5, 6, 7, 8)
]])
    t:compare([[
local function f(a, b, ...) return a * 100 + b + select('#', ...) end
local function g(x, y, z, ...) return f(x, y, z, ...) end
return g(4, 5, 6)
]])
    t:compare([[
local function f(a, ...) return a + select('#', ...) end
local function g(x, y, ...) return f(x, y, ...) end
return g(4, 5, 6)
]])
    t:compare([[
local function f(a, b, ...) return tostring(a) .. ':' .. tostring(b) .. ':' .. tostring(select(1, ...)) end
local function g(x, y, ...) return f(x, y, ...) end
return g(false, nil, 7)
]])
    t:compare([[
local function f(a, b, c, d, e, ...) return a + b + c + d + e + select('#', ...) end
local function g(x, ...) return f(x, 2, 3, 4, 5, ...) end
return g(1, 6)
]])
    t:compare([[
local function g(x, ...) return select(2, ...) end
return g(1, 2, 3)
]])
    t:compare([[
local function f(a, ...) return tostring(a) .. ':' .. tostring(select(1, ...)) end
local function g(x, ...) return f(x, ...) end
return g(false, false)
]])
    t:compare([[
local function g(x, ...) return math.max(x, ...) end
return g(4, 5, 6)
]])
    t:compare([[
local function f(a, ...) return a + (arg and arg.n or select('#', ...)) end
local function g(x, ...) return f(x, ...) end
return g(4, 5, 6)
]])
    t:compare([[
local f = nil
local function g(...) return f(...) end
local ok, err = pcall(g, 1)
return ok, type(err)
]])
    t:compare([[
local function f(...) return select('#', ...) end
local function g(...) return f(...) end
return g(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20)
]])

    do
        local before = t.api.open_call_hits()
        local f = assert(t.custom([[
local function f(...) return select('#', ...) end
local function g(...) return f(...) end
return function(n)
  local s = 0
  for i = 1, n do s = s + g(1, 2, 3) end
  return s
end
]], t.env, { maxInstructions = math.huge }))
        local work = f()
        t:equal(work(1000), 3000)
        t:check(t.api.open_call_hits() > before,
            "open-argument fast path did not fire")
    end

    do
        local before = t.api.open_call_hits()
        local f = assert(t.custom([[
local function f(a, ...) return a + select('#', ...) end
local function g(x, ...) return f(x, ...) end
return function(n)
  local s = 0
  for i = 1, n do s = s + g(4, 5, 6) end
  return s
end
]], t.env, { maxInstructions = math.huge }))
        local work = f()
        t:equal(work(1000), 6000)
        t:check(t.api.open_call_hits() > before,
            "prefixed open-argument fast path did not fire")
    end

    do
        local before = t.api.open_call_hits()
        local f = assert(t.custom([[
local function f(a, b, ...) return a * 100 + b + select('#', ...) end
local function g(x, y, ...) return f(x, y, ...) end
return function(n)
  local s = 0
  for i = 1, n do s = s + g(4, 5, 6) end
  return s
end
]], t.env, { maxInstructions = math.huge }))
        local work = f()
        t:equal(work(1000), 406000)
        t:check(t.api.open_call_hits() > before,
            "multi-prefix open-argument fast path did not fire")
    end
end
