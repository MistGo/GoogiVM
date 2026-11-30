-- General-purpose corpus workloads.
--
-- These are deliberately *not* numeric kernels. They exercise the parts of
-- the language that real programs lean on: string handling, metatable-based
-- objects, closures and dispatch tables, iterators, multiple returns,
-- protected calls, table.sort and allocation churn. Every program is
-- deterministic and returns a single value, so native Lua and GoogiVM can be
-- compared for correctness.
--
-- Each entry:
--   id       stable identifier
--   category short description
--   scale    the n passed to the program
--   source   a chunk returning `function(n) ... end`
return {
  {
    id = "text_words",
    category = "string scan",
    scale = 8000,
    source = [=[
      local phrase = "the quick brown fox jumps over the lazy dog and then the dog sleeps "
      return function(n)
        local text = string.rep(phrase, n)
        local freq = {}
        local words = 0
        for w in string.gmatch(text, "%a+") do
          words = words + 1
          freq[w] = (freq[w] or 0) + 1
        end
        local keys = {}
        for k in pairs(freq) do keys[#keys + 1] = k end
        table.sort(keys)
        local out = {}
        for i = 1, #keys do
          out[#out + 1] = keys[i] .. "=" .. freq[keys[i]]
        end
        return words .. ":" .. table.concat(out, ",")
      end
    ]=],
  },
  {
    id = "records_oop",
    category = "metatable objects",
    scale = 200000,
    source = [=[
      local Account = {}
      Account.__index = Account
      function Account.new(id, owner, balance)
        return setmetatable({ id = id, owner = owner, balance = balance }, Account)
      end
      function Account:deposit(x) self.balance = self.balance + x end
      function Account:withdraw(x)
        if self.balance >= x then
          self.balance = self.balance - x
          return true
        end
        return false
      end
      return function(n)
        local accounts = {}
        for i = 1, 200 do accounts[i] = Account.new(i, "owner" .. i, 1000) end
        local ok = 0
        for step = 1, n do
          local a = accounts[(step % 200) + 1]
          if step % 3 == 0 then
            a:deposit(step % 17)
          elseif a:withdraw(step % 13) then
            ok = ok + 1
          end
        end
        local total = 0
        for i = 1, 200 do total = total + accounts[i].balance end
        return total .. "/" .. ok
      end
    ]=],
  },
  {
    id = "linked_list",
    category = "allocation churn",
    scale = 200000,
    source = [=[
      return function(n)
        local head
        for i = 1, n do head = { value = i, next = head } end
        local sum = 0
        local node = head
        while node do
          sum = sum + node.value
          node = node.next
        end
        return sum
      end
    ]=],
  },
  {
    id = "dispatch_vm",
    category = "closure dispatch",
    scale = 300000,
    source = [=[
      return function(n)
        local stack = {}
        local sp = 0
        local handlers = {}
        handlers["push"] = function(v) sp = sp + 1; stack[sp] = v end
        handlers["drop"] = function()
          if sp > 0 then stack[sp] = nil; sp = sp - 1 end
        end
        handlers["dup"] = function()
          if sp > 0 then stack[sp + 1] = stack[sp]; sp = sp + 1 end
        end
        handlers["add"] = function()
          if sp >= 2 then
            stack[sp - 1] = stack[sp - 1] + stack[sp]
            stack[sp] = nil
            sp = sp - 1
          end
        end
        local program = { "push", "dup", "add", "push", "dup", "add", "drop" }
        local checksum = 0
        for step = 1, n do
          local name = program[(step % #program) + 1]
          handlers[name](step % 1000)
          if sp > 8 then handlers["drop"]() end
          checksum = checksum + sp
        end
        return checksum .. ":" .. sp
      end
    ]=],
  },
  {
    id = "json_walk",
    category = "recursion",
    scale = 4000,
    source = [=[
      local function encode(v, out)
        local tv = type(v)
        if tv == "table" then
          out[#out + 1] = "{"
          local n = #v
          for i = 1, n do
            if i > 1 then out[#out + 1] = "," end
            encode(v[i], out)
          end
          local keys = {}
          for k in pairs(v) do
            if type(k) == "string" then keys[#keys + 1] = k end
          end
          table.sort(keys)
          for i = 1, #keys do
            out[#out + 1] = ";"
            out[#out + 1] = keys[i]
            out[#out + 1] = "="
            encode(v[keys[i]], out)
          end
          out[#out + 1] = "}"
        elseif tv == "string" then
          out[#out + 1] = "'" .. v .. "'"
        else
          out[#out + 1] = tostring(v)
        end
      end
      return function(n)
        local doc = { 1, 2, 3, name = "root", child = { 4, 5, tag = "leaf" } }
        local total = 0
        for i = 1, n do
          local out = {}
          encode(doc, out)
          total = total + #out
        end
        return total
      end
    ]=],
  },
  {
    id = "graph_bfs",
    category = "queue traversal",
    scale = 1500,
    source = [=[
      return function(n)
        local nodes = 500
        local adj = {}
        for i = 1, nodes do adj[i] = {} end
        local seed = 12345
        for i = 1, nodes * 2 do
          seed = (seed * 1103515245 + 12345) % 2147483648
          local a = (seed % nodes) + 1
          seed = (seed * 1103515245 + 12345) % 2147483648
          local b = (seed % nodes) + 1
          local edges = adj[a]
          edges[#edges + 1] = b
        end
        local seen, queue = {}, {}
        local reached = 0
        for step = 1, n do
          local start = (step % nodes) + 1
          seen = {}
          local head, tail = 1, 1
          queue[1] = start
          while head <= tail do
            local node = queue[head]
            head = head + 1
            if not seen[node] then
              seen[node] = true
              reached = reached + 1
              local edges = adj[node]
              for i = 1, #edges do
                tail = tail + 1
                queue[tail] = edges[i]
              end
            end
          end
        end
        return reached
      end
    ]=],
  },
  {
    id = "sort_records",
    category = "table.sort",
    scale = 30000,
    source = [=[
      return function(n)
        local rows = {}
        local seed = 987654321
        for i = 1, n do
          seed = (seed * 1103515245 + 12345) % 2147483648
          rows[i] = { id = i, score = seed % 100000, name = "r" .. (i % 997) }
        end
        table.sort(rows, function(a, b)
          if a.score ~= b.score then return a.score < b.score end
          if a.name ~= b.name then return a.name < b.name end
          return a.id < b.id
        end)
        local checksum = 0
        for i = 1, n, 97 do checksum = checksum + rows[i].score * rows[i].id end
        return checksum
      end
    ]=],
  },
  {
    id = "error_paths",
    category = "protected calls",
    scale = 200000,
    source = [=[
      local function risky(v)
        if v % 7 == 0 then error({ code = v }) end
        if v % 5 == 0 then return nil, "soft" end
        return v * 2
      end
      return function(n)
        local good, soft, bad = 0, 0, 0
        for i = 1, n do
          local ok, value, why = pcall(risky, i)
          if not ok then
            bad = bad + 1
          elseif value == nil then
            soft = soft + 1
          else
            good = good + value
          end
        end
        return good .. "/" .. soft .. "/" .. bad
      end
    ]=],
  },
  {
    id = "string_build",
    category = "concat",
    scale = 60000,
    source = [=[
      return function(n)
        local parts = {}
        for i = 1, n do
          parts[#parts + 1] = string.format("%04d:%s", i % 10000, string.upper("x" .. (i % 26)))
        end
        local joined = table.concat(parts, "|")
        local count = 0
        for token in string.gmatch(joined, "[^|]+") do
          if #token > 5 then count = count + 1 end
        end
        return #joined .. ":" .. count
      end
    ]=],
  },
  {
    id = "sparse_matrix",
    category = "sparse tables",
    scale = 4000,
    source = [=[
      return function(n)
        local a, b = {}, {}
        local seed = 424242
        for i = 1, n do
          seed = (seed * 1103515245 + 12345) % 2147483648
          local r = (seed % 300) + 1
          seed = (seed * 1103515245 + 12345) % 2147483648
          local c = (seed % 300) + 1
          local row = a[r]
          if not row then row = {}; a[r] = row end
          row[c] = (row[c] or 0) + (seed % 9) + 1
        end
        for i = 1, n do
          seed = (seed * 1103515245 + 12345) % 2147483648
          local r = (seed % 300) + 1
          local row = b[r]
          if not row then row = {}; b[r] = row end
          row[r] = (row[r] or 0) + 1
        end
        local total, hits = 0, 0
        for r, row in pairs(a) do
          local brow = b[r]
          if brow then
            for c, v in pairs(row) do
              total = total + v
              if brow[c] then hits = hits + 1 end
            end
          end
        end
        return total .. "/" .. hits
      end
    ]=],
  },
}
