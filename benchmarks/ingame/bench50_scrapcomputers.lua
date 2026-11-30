local print = debug   -- ScrapComputers: debug() writes to the [SC]: log channel

--[[
  bench50 for ScrapComputers (runs *inside* the computer, not on the host).

  Paste this into a ScrapComputers computer (or a harddrive script) and run it.
  Every line is emitted through `debug`, so the game log carries the `[SC]:`
  prefix that benchmarks/ingame/parse.lua understands:

      [SC]: == GoogiVM JIT off ==
      [SC]: 01 loop_sum_100k 0.412000 s
      ...

  For the three-engine comparison, run the same file once per installed VM and
  change ENGINE/JIT below each time, then paste the log into
  benchmarks/ingame/raw/50-case.txt and run `luajit benchmarks/ingame/parse.lua`.

  Only the guest environment is used: `loadstring` (the installed VM),
  `os.clock`, `math`, `string`, `table`, `bit`, `ipairs`, `pairs`, `next`,
  `select`, `setmetatable`, `unpack`, `type`, `tonumber`, `tostring`,
  `error`, `assert`, `pcall`. No io/os.file access, no host APIs.

  Tuning
  ------
  ENGINE / JIT   the label written into the section header
  MIN_SAMPLE     seconds a timed batch must cover before the sample is kept
  SAMPLES        timed samples per case (the best one is reported)
  QUICK          halve the case sizes by editing the CASE_SCALE below
]]

local ENGINE = "GoogiVM"     -- "GoogiVM" | "ScrapComputers" | "SComputers"
local JIT = "off"            -- "on" | "off"
local MIN_SAMPLE = 0.01
local SAMPLES = 2

-- A case can be scaled down without touching the sources: the `n` marker in a
-- source is replaced by this factor. 1 = the original in-game sizes.
local CASE_SCALE = 1

local clock = os.clock
local fmt = string.format

-- Environment handed to each compiled case. The ScrapComputers sandbox has no
-- `getfenv`, so the table is built explicitly from the visible globals.
local case_env = {
  math = math, string = string, table = table, bit = bit, os = os,
  ipairs = ipairs, pairs = pairs, next = next, select = select,
  setmetatable = setmetatable, unpack = unpack,
  type = type, tonumber = tonumber, tostring = tostring,
  error = error, assert = assert, pcall = pcall,
}

-- The list is built incrementally on purpose: the ScrapComputers VM
-- miscompiles one 50-entry constructor of nested tables (`cases[i]` reads a
-- number), so the natural `{ {"name","src"}, ... }` form cannot be used here.
local cases = {}
local function add_case(name, body)
  local k = #cases + 1
  cases[k] = { name, body }
end

add_case("loop_sum_100k", "local s=0; for i=1,100000 do s=s+i end; return s")
add_case("loop_sum_1m", "local s=0; for i=1,1000000 do s=s+i end; return s")
add_case("loop_add_const_1m", "local s=0; for i=1,1000000 do s=s+2 end; return s")
add_case("loop_sub_1m", "local s=0; for i=1,1000000 do s=s-1 end; return s")
add_case("loop_mul_100k", "local s=1; for i=1,100000 do s=s*1.000001 end; return s")
add_case("loop_mod_100k", "local s=0; for i=1,100000 do s=(s+i)%7 end; return s")
add_case("nested_loop_100x100", "local s=0; for i=1,100 do for j=1,100 do s=s+1 end end; return s")
add_case("while_sum_100k", "local s=0; local i=0; while i<100000 do i=i+1; s=s+i end; return s")
add_case("repeat_sum_100k", "local s=0; local i=0; repeat i=i+1; s=s+i until i>=100000; return s")
add_case("loop_break_100k", "local s=0; for i=1,100000 do if i==50000 then break end; s=s+i end; return s")
add_case("branch_if_1m", "local s=0; for i=1,1000000 do if i%2==0 then s=s+i else s=s-1 end end; return s")
add_case("branch_and_or_100k", "local s=0; for i=1,100000 do if i>10 and i<50 or i>90 then s=s+1 end end; return s")
add_case("branch_mod3_100k", "local s=0; for i=1,100000 do if i%3==0 then s=s+i elseif i%3==1 then s=s-1 else s=s+2 end end; return s")
add_case("branch_nested_100k", "local s=0; for i=1,100000 do if i%2==0 then if i%4==0 then s=s+2 else s=s+1 end else s=s-1 end end; return s")
add_case("calls_simple_1m", "local function f(x) return x+1 end; local s=0; for i=1,1000000 do s=f(s) end; return s")
add_case("calls_twoarg_1m", "local function f(a,b) return a+b end; local s=0; for i=1,1000000 do s=f(s,1) end; return s")
add_case("calls_threearg_500k", "local function f(a,b,c) return a+b+c end; local s=0; for i=1,500000 do s=f(s,1,2) end; return s")
add_case("recursion_fib_20", "local function f(n) if n<2 then return n end return f(n-1)+f(n-2) end; return f(20)")
add_case("recursion_fact_10", "local function f(n) if n<=1 then return 1 end return n*f(n-1) end; return f(10)")
add_case("mutual_recursion_1000", "local even, odd; even=function(n) if n==0 then return true end return odd(n-1) end; odd=function(n) if n==0 then return false end return even(n-1) end; return even(1000)")
add_case("tail_recursion_1000", "local function f(n,a) if n==0 then return a end return f(n-1,a+n) end; return f(1000,0)")
add_case("closures_create_100k", "local t=0; for i=1,100000 do local f=function() return i end; t=t+1 end; return t")
add_case("closure_upvalue_1m", "local n=0; local function f() n=n+1; return n end; local s=0; for i=1,1000000 do s=f() end; return s")
add_case("closure_factory_100k", "local function make(x) return function(y) return x+y end end; local s=0; for i=1,100000 do local f=make(i); s=s+f(1) end; return s")
add_case("closure_loop_capture_100k", "local fs={}; for i=1,100000 do fs[i]=function() return i end end; return fs[100000]()")
add_case("table_write_200k", "local t={}; for i=1,200000 do t[i]=i end; return t[200000]")
add_case("table_read_200k", "local t={}; for i=1,200000 do t[i]=i end; local s=0; for i=1,200000 do s=s+t[i] end; return s")
add_case("table_mixed_100k", "local t={}; local s=0; for i=1,100000 do t[i]=i; s=s+t[i] end; return s")
add_case("table_string_keys_50k", "local t={}; local s=0; for i=1,50000 do t[i%100]=i end; for i=1,100 do s=s+(t[i] or 0) end; return s")
add_case("table_constructor_100k", "local s=0; for i=1,100000 do local t={i,i+1,i+2}; s=s+t[1] end; return s")
add_case("table_nested_50k", "local t={}; for i=1,50000 do t[i]={x=i} end; local s=0; for i=1,50000 do s=s+t[i].x end; return s")
add_case("ipairs_100k", "local t={}; for i=1,100000 do t[i]=i end; local s=0; for i,v in ipairs(t) do s=s+v end; return s")
add_case("pairs_20k", "local t={}; for i=1,20000 do t[i]=i end; local s=0; for k,v in pairs(t) do s=s+v end; return s")
add_case("generic_next_100k", "local t={}; for i=1,100000 do t[i]=i end; local s=0; local k=nil; while true do k=next(t,k); if k==nil then break end; s=s+t[k] end; return s")
add_case("generic_ipairs_50k", "local t={}; for i=1,50000 do t[i]=i end; local s=0; for i,v in ipairs(t) do s=s+v end; return s")
add_case("string_concat_10k", "local s=''; for i=1,10000 do s=s..'x' end; return #s")
add_case("string_sub_50k", "local s='abcdef'; local n=0; for i=1,50000 do n=n+#string.sub(s,2,4) end; return n")
add_case("string_byte_100k", "local s=0; for i=1,100000 do s=s+string.byte('a') end; return s")
add_case("string_format_50k", "local s=0; for i=1,50000 do s=s+#string.format('%d',i) end; return s")
add_case("string_gsub_10k", "local s=0; for i=1,10000 do s=s+#string.gsub('aaa','a','b') end; return s")
add_case("math_sqrt_100k", "local s=0; for i=1,100000 do s=s+math.sqrt(i) end; return s")
add_case("math_sin_100k", "local s=0; for i=1,100000 do s=s+math.sin(i) end; return s")
add_case("math_floor_100k", "local s=0; for i=1,100000 do s=s+math.floor(i/3) end; return s")
add_case("varargs_count_100k", "local function f(...) return select('#',...) end; local s=0; for i=1,100000 do s=s+f(i,i+1) end; return s")
add_case("varargs_sum_100k", "local function f(...) local a,b=...; return a+b end; local s=0; for i=1,100000 do s=s+f(i,i+1) end; return s")
add_case("multiret_100k", "local function f(i) return i,i+1,i+2 end; local s=0; for i=1,100000 do local a,b,c=f(i); s=s+a+b+c end; return s")
add_case("multi_assign_100k", "local a,b=0,0; for i=1,100000 do a,b=b,a; a=a+1; b=b+2 end; return a+b")
add_case("method_call_100k", "local t={n=0}; function t:inc(x) self.n=self.n+x; return self.n end; local s=0; for i=1,100000 do s=t:inc(1) end; return s")
add_case("metatable_add_100k", "local mt={__add=function(a,b) return a.n+b.n end}; local a=setmetatable({n=1},mt); local b=setmetatable({n=2},mt); local s=0; for i=1,100000 do s=s+(a+b) end; return s")
add_case("prime_count_10k", "local n=0; for x=2,10000 do local p=true; for d=2,math.floor(math.sqrt(x)) do if x%d==0 then p=false; break end end; if p then n=n+1 end end; return n")


local function scale_source(src)
  if CASE_SCALE == 1 then return src end
  return (src:gsub("1(%d%d%d%d%d%d)", function(digits)
    local n = tonumber("1" .. digits)
    return tostring(math.max(1000, math.floor(n / CASE_SCALE)))
  end))
end

local function batch_time(fn, reps)
  local t0 = clock()
  for _ = 1, reps do fn() end
  return clock() - t0
end

local function measure(fn)
  fn()                              -- warm-up, also a compile-error smoke test
  local reps = 1
  local elapsed = batch_time(fn, 1)
  while elapsed < MIN_SAMPLE and reps < 1048576 do
    reps = reps * 4
    elapsed = batch_time(fn, reps)
  end
  local best = elapsed / reps
  for _ = 2, SAMPLES do
    local d = batch_time(fn, reps) / reps
    if d < best then best = d end
  end
  return best
end

print("== " .. ENGINE .. " JIT " .. JIT .. " ==")

local failures = 0
for i = 1, #cases do
  local name, src = cases[i][1], cases[i][2]
  local fn, err = loadstring(scale_source(src), case_env)
  if type(fn) ~= "function" then
    failures = failures + 1
    print(fmt("%02d %s RUNTIME ERROR %s", i, name, tostring(err)))
  else
    local ok, result = pcall(measure, fn)
    if not ok then
      failures = failures + 1
      print(fmt("%02d %s RUNTIME ERROR %s", i, name, tostring(result)))
    else
      print(fmt("%02d %s %.6f s", i, name, result))
    end
  end
end

print("== bench50 done: " .. #cases .. " cases, " .. failures .. " failures ==")
