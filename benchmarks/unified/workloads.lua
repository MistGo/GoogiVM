-- Unified benchmark workloads for GoogiVM.
--
-- Every entry is a Lua 5.1-compatible chunk that returns a function `work(n)`.
-- The chunk is compiled once per engine; `work(n)` is what gets timed.
-- `scale` is the default `n`; `check` is a per-workload correctness hint:
--   "exact"  -- results must match bit-for-bit (integers / checksums)
--   "float"  -- results compared with a relative tolerance
--
-- The suite deliberately covers different cost centres, not just numeric loops:
-- dispatch, memory, allocation, strings, host calls, OOP, varargs.

return {
  {
    id = "arith_int",
    category = "integer arithmetic",
    scale = 2000000,
    check = "exact",
    source = [[
      return function(n)
        local s = 0
        for i = 1, n do
          s = (s + i * 3) % 1000003
        end
        return s
      end
    ]],
  },
  {
    id = "arith_float",
    category = "float math",
    scale = 2000000,
    check = "float",
    source = [[
      return function(n)
        local sum = 0.0
        for i = 1, n do
          local x = i / n
          local y = x * x + 0.5
          sum = sum + y / (1.0 + x)
        end
        return sum
      end
    ]],
  },
  {
    id = "nbody_lite",
    category = "float arrays",
    scale = 8000,
    check = "float",
    source = [[
      return function(n)
        local N = 5
        local x, y, z = {}, {}, {}
        local vx, vy, vz = {}, {}, {}
        for i = 1, N do
          x[i], y[i], z[i] = i, -i, i * 0.5
          vx[i], vy[i], vz[i] = 0.0, 0.0, 0.0
        end
        local dt = 0.001
        for step = 1, n do
          for i = 1, N do
            for j = i + 1, N do
              local dx = x[j] - x[i]
              local dy = y[j] - y[i]
              local dz = z[j] - z[i]
              local d2 = dx * dx + dy * dy + dz * dz
              local inv = dt / (d2 * math.sqrt(d2))
              vx[i] = vx[i] + dx * inv
              vy[i] = vy[i] + dy * inv
              vz[i] = vz[i] + dz * inv
              vx[j] = vx[j] - dx * inv
              vy[j] = vy[j] - dy * inv
              vz[j] = vz[j] - dz * inv
            end
          end
          for i = 1, N do
            x[i] = x[i] + dt * vx[i]
            y[i] = y[i] + dt * vy[i]
            z[i] = z[i] + dt * vz[i]
          end
        end
        return x[1] + y[2] + z[3]
      end
    ]],
  },
  {
    id = "memory_array",
    category = "memory load/store",
    scale = 1000000,
    check = "exact",
    source = [[
      return function(n)
        local t = {}
        for i = 1, n do t[i] = i end
        local s = 0
        for i = 1, n do s = s + t[i] end
        return s
      end
    ]],
  },
  {
    id = "branchy_collatz",
    category = "branchy control flow",
    scale = 10000,
    check = "exact",
    source = [[
      return function(n)
        local total = 0
        for i = 1, n do
          local x = i
          while x ~= 1 do
            if x % 2 == 0 then x = x / 2 else x = 3 * x + 1 end
            total = total + 1
          end
        end
        return total
      end
    ]],
  },
  {
    id = "calls_2arg",
    category = "function calls",
    scale = 1000000,
    check = "exact",
    source = [[
      local function add(a, b) return a + b end
      return function(n)
        local s = 0
        for i = 1, n do s = add(s, i) end
        return s
      end
    ]],
  },
  {
    id = "calls_method",
    category = "OOP / methods",
    scale = 100000,
    check = "float",
    source = [[
      local Vec = {}
      Vec.__index = Vec
      function Vec.new(x, y) return setmetatable({ x = x, y = y }, Vec) end
      function Vec:add(o) return Vec.new(self.x + o.x, self.y + o.y) end
      return function(n)
        local a = Vec.new(0, 0)
        local b = Vec.new(1, 2)
        for i = 1, n do a = a:add(b) end
        return a.x + a.y
      end
    ]],
  },
  {
    id = "recursion_fib",
    category = "recursion",
    scale = 24,
    check = "exact",
    source = [[
      local function fib(n)
        if n < 2 then return n end
        return fib(n - 1) + fib(n - 2)
      end
      return function(n) return fib(n) end
    ]],
  },
  {
    id = "tail_recursion",
    category = "tail calls",
    scale = 1000000,
    check = "exact",
    source = [[
      local function loop(i, n, acc)
        if i > n then return acc end
        return loop(i + 1, n, acc + i)
      end
      return function(n) return loop(1, n, 0) end
    ]],
  },
  {
    id = "closures_upvalue",
    category = "closures / upvalues",
    scale = 50000,
    check = "exact",
    source = [[
      return function(n)
        local fns = {}
        for i = 1, n do
          local j = i
          fns[i] = function() return j end
        end
        local s = 0
        for i = 1, n do s = s + fns[i]() end
        return s
      end
    ]],
  },
  {
    id = "table_construct",
    category = "table constructors",
    scale = 200000,
    check = "exact",
    source = [[
      return function(n)
        local s = 0
        for i = 1, n do
          local t = { 1, 2, 3, x = i, y = i * 2 }
          s = s + t[1] + t.x + t.y
        end
        return s
      end
    ]],
  },
  {
    id = "table_hash",
    category = "hash tables",
    scale = 50000,
    check = "exact",
    source = [[
      return function(n)
        local t = {}
        for i = 1, n do t["k" .. i] = i end
        local s = 0
        for i = 1, n do s = s + t["k" .. i] end
        return s
      end
    ]],
  },
  {
    id = "ipairs_loop",
    category = "ipairs",
    scale = 500000,
    check = "exact",
    source = [[
      return function(n)
        local t = {}
        for i = 1, n do t[i] = i end
        local s = 0
        for _, v in ipairs(t) do s = s + v end
        return s
      end
    ]],
  },
  {
    id = "pairs_loop",
    category = "pairs / next",
    scale = 200000,
    check = "exact",
    source = [[
      return function(n)
        local t = {}
        for i = 1, n do t[i] = i end
        local s = 0
        for k, v in pairs(t) do s = s + k end
        return s
      end
    ]],
  },
  {
    id = "string_concat",
    category = "string building",
    scale = 50000,
    check = "exact",
    source = [[
      return function(n)
        local parts = {}
        for i = 1, n do parts[i] = tostring(i) end
        local s = table.concat(parts, ",")
        return #s
      end
    ]],
  },
  {
    id = "string_ops",
    category = "string library",
    scale = 20000,
    check = "exact",
    source = [[
      return function(n)
        local s = "the quick brown fox jumps over the lazy dog"
        local total = 0
        for i = 1, n do
          local a = string.find(s, "fox")
          local b = string.gsub(s, "o", "0")
          total = total + a + #b
        end
        return total
      end
    ]],
  },
  {
    id = "metatable_add",
    category = "metatables",
    scale = 50000,
    check = "exact",
    source = [[
      local mt = {}
      mt.__add = function(a, b) return { v = a.v + b.v } end
      return function(n)
        local x = setmetatable({ v = 0 }, mt)
        local y = setmetatable({ v = 1 }, mt)
        for i = 1, n do x = x + y end
        return x.v
      end
    ]],
  },
  {
    id = "varargs",
    category = "varargs",
    scale = 200000,
    check = "exact",
    source = [[
      local function sum(...)
        local s = 0
        local n = select("#", ...)
        for i = 1, n do s = s + select(i, ...) end
        return s
      end
      return function(n)
        local s = 0
        for i = 1, n do s = s + sum(1, 2, 3, 4, 5) end
        return s
      end
    ]],
  },
  {
    id = "sort_comparator",
    category = "table.sort",
    scale = 20000,
    check = "exact",
    source = [[
      return function(n)
        local t = {}
        for i = 1, n do t[i] = (i * 7919) % 100003 end
        table.sort(t, function(a, b) return a < b end)
        return t[1] + t[n]
      end
    ]],
  },
  {
    id = "sieve",
    category = "sieve",
    scale = 200000,
    check = "exact",
    source = [[
      return function(n)
        local is = {}
        for i = 2, n do is[i] = true end
        for i = 2, math.floor(math.sqrt(n)) do
          if is[i] then
            for j = i * i, n, i do is[j] = false end
          end
        end
        local c = 0
        for i = 2, n do if is[i] then c = c + 1 end end
        return c
      end
    ]],
  },
  {
    id = "matmul",
    category = "matrix multiply",
    scale = 64,
    check = "exact",
    source = [[
      return function(n)
        local N = n
        local a, b, c = {}, {}, {}
        for i = 1, N do
          a[i], b[i], c[i] = {}, {}, {}
          for j = 1, N do
            a[i][j] = i + j
            b[i][j] = i - j
            c[i][j] = 0
          end
        end
        for i = 1, N do
          for j = 1, N do
            local s = 0
            for k = 1, N do s = s + a[i][k] * b[k][j] end
            c[i][j] = s
          end
        end
        return c[1][1] + c[N][N]
      end
    ]],
  },
  {
    id = "quicksort",
    category = "recursive sort",
    scale = 50000,
    check = "exact",
    source = [[
      local function qsort(a, lo, hi)
        if lo >= hi then return end
        local p = a[math.floor((lo + hi) / 2)]
        local i, j = lo, hi
        while i <= j do
          while a[i] < p do i = i + 1 end
          while a[j] > p do j = j - 1 end
          if i <= j then
            a[i], a[j] = a[j], a[i]
            i, j = i + 1, j - 1
          end
        end
        qsort(a, lo, j)
        qsort(a, i, hi)
      end
      return function(n)
        local a = {}
        for i = 1, n do a[i] = (i * 7919) % 100003 end
        qsort(a, 1, n)
        return a[1] + a[n]
      end
    ]],
  },
  {
    id = "json_encode",
    category = "string serialisation",
    scale = 20000,
    check = "exact",
    source = [[
      return function(n)
        local out = {}
        for i = 1, n do
          out[#out + 1] = '{"id":' .. i .. ',"name":"item' .. i .. '"}'
        end
        return #table.concat(out, ",")
      end
    ]],
  },
  {
    id = "binary_trees",
    category = "allocation",
    scale = 200,
    check = "exact",
    source = [[
      local function make(d)
        if d == 0 then return { l = nil, r = nil } end
        return { l = make(d - 1), r = make(d - 1) }
      end
      local function count(t)
        if not t then return 0 end
        return 1 + count(t.l) + count(t.r)
      end
      return function(n)
        local total = 0
        for i = 1, n do total = total + count(make(10)) end
        return total
      end
    ]],
  },
}
