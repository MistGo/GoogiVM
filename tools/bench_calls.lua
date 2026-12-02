-- Call-path microbenchmarks. Test infrastructure, not part of the shipped VM.
--
--   luajit -joff tools/bench_calls.lua [VM.lua]
--
-- Prints ns per call for the shapes the direct Call/Method ABI targets.

local VM = arg and arg[1] or "custom_loadstring_full.lua"
local custom = assert(dofile(VM))

local function env()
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

local CASES = {
    { id = "call0", n = 2000000, src = [[
        return function(n)
          local f = function() end
          local s = 0
          for i = 1, n do f() end
          return n
        end
    ]] },
    { id = "call0_wide", n = 1000000, src = [[
        return function(n)
          local f = function()
            local a1, a2, a3, a4, a5, a6, a7, a8
            local b1, b2, b3, b4, b5, b6, b7, b8
            local c1, c2, c3, c4, c5, c6, c7, c8
            local d1, d2, d3, d4, d5, d6, d7, d8
            a1 = 1
            return a1
          end
          for i = 1, n do f() end
          return n
        end
    ]] },
    { id = "call1", n = 2000000, src = [[
        return function(n)
          local f = function(a) return a + 1 end
          local s = 0
          for i = 1, n do s = f(i) end
          return s > 0 and n or 0
        end
    ]] },
    { id = "call3", n = 1000000, src = [[
        return function(n)
          local f = function(a, b, c) return a + b + c end
          local s = 0
          for i = 1, n do s = f(i, i, i) end
          return s > 0 and n or 0
        end
    ]] },
    { id = "method", n = 1000000, src = [[
        local C = {}
        C.__index = C
        function C:add(x) self.v = self.v + x end
        return function(n)
          local o = setmetatable({ v = 0 }, C)
          for i = 1, n do o:add(i) end
          return o.v > 0 and n or 0
        end
    ]] },
    { id = "fieldcall", n = 1000000, src = [[
        local t = { f = function(x) return x + 1 end }
        return function(n)
          local s = 0
          for i = 1, n do s = t.f(i) end
          return s > 0 and n or 0
        end
    ]] },
    { id = "native", n = 2000000, src = [[
        return function(n)
          local s = 0
          for i = 1, n do s = math.floor(i) end
          return s > 0 and n or 0
        end
    ]] },
    { id = "shadow", n = 2000000, src = [[
        return function(n)
          local f = function() end
          local s = 0
          for i = 1, n do f() end
          for i = 1, n do f() end
          for i = 1, n do f() end
          for i = 1, n do f() end
          return n
        end
    ]] },
}

print("VM: " .. VM)
print("| Case | ns/call |")
print("|---|---:|")
for _, c in ipairs(CASES) do
    local fn, err = custom(c.src, env(), { sourceName = c.id })
    assert(fn, err)
    local work = fn()
    local n = c.n
    work(n)
    local times = {}
    for round = 1, 5 do
        local t0 = os.clock()
        work(n)
        times[#times + 1] = os.clock() - t0
    end
    local dt = median(times)
    print(string.format("| %s | %.1f |", c.id, dt / n * 1e9))
end