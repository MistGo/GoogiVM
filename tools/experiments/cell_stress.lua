-- Differential stress: captured locals (cells) assigned through every shape
-- the peephole fuses. If a fused store writes the register slot instead of the
-- cell, a reader sees the old (nil) value.
--
--   luajit tools/experiments/cell_stress.lua [rounds]
local rounds = tonumber(arg and arg[1]) or 1

local function native_env()
  return { select = select, type = type, tostring = tostring,
           tonumber = tonumber, setmetatable = setmetatable,
           getmetatable = getmetatable }
end

local CUSTOM = assert(dofile("custom_loadstring_full.lua"))

local CASES = {
  -- plain assignment after capture
  [[ local x
     local f = function() return x end
     x = 1
     return f() + 1 ]],
  [[ local x = 0
     local f = function() return x end
     x = 2
     return f() + 1 ]],
  -- copy from another local (MOVLOCAL shape)
  [[ local y = 7
     local x
     local f = function() return x end
     x = y
     return f() + 1 ]],
  -- compound assignment (ASSIGN_RR / ASSIGN_RK)
  [[ local x = 1
     local f = function() return x end
     x = x + 2
     return f() + 1 ]],
  [[ local x = 1
     local f = function() return x end
     x = x + 1
     x = x + 1
     return f() ]],
  -- loop accumulators (FORLOOP_ASSIGN family)
  [[ local x = 0
     local f = function() return x end
     for i = 1, 5 do x = x + i end
     return f() ]],
  [[ local x = 0
     local f = function() return x end
     for i = 1, 5 do x = x - i end
     return f() ]],
  [[ local x = 1
     local f = function() return x end
     for i = 1, 5 do x = x * 2 end
     return f() ]],
  -- upvalue assignment from a nested function
  [[ local x = 0
     local function set(v) x = v end
     local function get() return x end
     set(9)
     return get() + 1 ]],
  -- cell assigned in a loop through a nested function
  [[ local x = 0
     local function add(v) x = x + v end
     for i = 1, 4 do add(i) end
     return x ]],
  -- captured in a numeric-for variable
  [[ local fs = {}
     for i = 1, 3 do fs[i] = function() return i end end
     return fs[1]() + fs[2]() * 10 + fs[3]() * 100 ]],
  -- captured, assigned nil then value
  [[ local x = 1
     local f = function() return x end
     x = nil
     x = 5
     return f() ]],
  -- table field through upvalue
  [[ local t = { n = 0 }
     local function get() return t.n end
     for i = 1, 5 do t.n = t.n + i end
     return get() ]],
  -- method-style with self captured
  [[ local self = { v = 0 }
     local function bump() self.v = self.v + 1 end
     for i = 1, 5 do bump() end
     return self.v ]],
  -- multiple captured locals assigned together
  [[ local a, b = 0, 1
     local function g() return a + b end
     a, b = b, a + b
     a, b = b, a + b
     return g() ]],
  -- a captured local declared inside a block that then closes
  [[ local f
     do
       local x = 1
       f = function() return x end
     end
     return f() + 1 ]],
  [[ local f
     do
       local x = 1
       f = function() return x end
       x = 2
     end
     return f() + 1 ]],
  -- a cell reused by a later block in the same function
  [[ local f, g
     do local x = 1; f = function() return x end end
     do local y = 2; g = function() return y end end
     return f() * 10 + g() ]],
  -- a captured loop-body local, closure escapes
  [[ local fs = {}
     for i = 1, 3 do
       local x = i * 2
       fs[i] = function() return x end
     end
     return fs[1]() + fs[2]() + fs[3]() ]],
  -- repeat/until with a captured local
  [[ local x = 0
     local f = function() return x end
     repeat
       x = x + 1
     until x >= 3
     return f() ]],
  -- while with a captured local
  [[ local x = 0
     local f = function() return x end
     while x < 3 do x = x + 1 end
     return f() ]],
  -- goto backward over a captured local
  [[ local x = 0
     local f = function() return x end
     ::again::
     x = x + 1
     if x < 3 then goto again end
     return f() ]],
  -- many locals, the captured one last
  [[ local a1,a2,a3,a4,a5,a6,a7,a8,a9,a10 = 1,2,3,4,5,6,7,8,9,10
     local b1,b2,b3,b4,b5,b6,b7,b8,b9,b10 = 1,2,3,4,5,6,7,8,9,10
     local fpos
     local f = function() return fpos end
     fpos = a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 + a10
     return f() ]],
  -- captured local assigned through a compound op after a nested scope
  [[ local x = 1
     local f = function() return x end
     do local y = 2; x = x + y end
     return f() ]],
  -- captured table field compound assignment in a loop
  [[ local t = { n = 0 }
     local function get() return t.n end
     for i = 1, 4 do t.n = t.n + i * 2 end
     return get() ]],
  -- method call on a captured object
  [[ local obj = { n = 0 }
     function obj:add(v) self.n = self.n + v end
     local function get() return obj.n end
     for i = 1, 4 do obj:add(i) end
     return get() ]],
  -- upvalue written by one closure, read by another in a loop
  [[ local x = 0
     local function inc() x = x + 1 end
     local function get() return x end
     for i = 1, 5 do inc() end
     return get() ]],
  -- vararg function with a captured local
  [[ local x = 0
     local function f(...) x = x + select("#", ...) return x end
     f(1, 2)
     f(3)
     return x ]],
  -- captured local shadowed by a block-local with the same name
  [[ local x = 1
     local f = function() return x end
     do
       local x = 2
       f = function() return x end
     end
     return f() ]],
}

local function run_native(src)
  local f = assert(loadstring(src, "=native"))
  setfenv(f, native_env())
  return pcall(f)
end

local function run_custom(src)
  local f, err = CUSTOM(src, native_env(), { sourceName = "guest" })
  if not f then return false, "compile: " .. tostring(err) end
  return pcall(f)
end

local fails = 0
for round = 1, rounds do
  for i, src in ipairs(CASES) do
    local nok, nv = run_native(src)
    local gok, gv = run_custom(src)
    if nok ~= gok or tostring(nv) ~= tostring(gv) then
      fails = fails + 1
      print(string.format("MISMATCH case %d (round %d)", i, round))
      print("  src: " .. src:gsub("%s+", " "))
      print("  native: " .. tostring(nok) .. " " .. tostring(nv))
      print("  guest : " .. tostring(gok) .. " " .. tostring(gv))
    end
  end
end
print(("%d cases, %d mismatches"):format(#CASES * rounds, fails))