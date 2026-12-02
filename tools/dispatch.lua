-- Regenerate the VM dispatch tree from the tree that is already in the file.
--
--   luajit tools/dispatch.lua           # rewrite the tree in place
--   luajit tools/dispatch.lua --dry-run # print statistics only
--
-- Why: the dispatch tree is a binary search over opcode numbers, so its depth
-- is log2(236) ~ 5-6 comparisons. A comparison costs ~4.5 ns under -joff, so
-- the walk is a fifth of every dispatch. The opcode mix is very skewed: in the
-- corpus plus a real script, 30 opcodes cover 92% of all dispatches and 121
-- opcodes never run at all. This tool keeps every handler body byte-for-byte
-- but re-lays-out the tree so hot opcodes sit near the root (a weight-balanced
-- alphabetic tree, found by dynamic programming) and cold ones sink.
--
-- The handler bodies are extracted structurally, not by hand: the tool parses
-- the if/else block structure of the existing tree, so a handler is never
-- retyped. If the parse does not line up exactly, it refuses to write.
local SRC = os.getenv("DISPATCH_SRC") or "custom_loadstring_full.lua"
local WEIGHTS = "tools/dispatch_weights.lua"
local LEAF = tonumber(os.getenv("DISPATCH_LEAF")) or 4
-- Opcodes per equality chain. Four is the measured optimum, not a guess: with
-- 16-long chains the tree wins under -joff but *loses* under the JIT on a real
-- script (+4%), because a long chain of `op ==` guards traces poorly. At four
-- the corpus gains 7% / 10% (-joff / -jon) and sunfish 7% / 11%.
local FLOOR = nil       -- cold-opcode weight, set from the profile total

local dry_run = false
local check = false
for i = 1, (#arg or 0) do
    if arg[i] == "--dry-run" then dry_run = true end
    if arg[i] == "--check" then check = true; dry_run = true end
end

-- ---------------------------------------------------------------- tokenizer

local function tokenize(src, from)
    local toks = {}
    local i, n = from, #src
    local line = 1
    local function add(kind, s_, e_)
        toks[#toks + 1] = { kind = kind, text = src:sub(s_, e_),
                            line = line, s = s_, e = e_ }
    end
    while i <= n do
        local c = src:sub(i, i)
        if c == "\n" then
            line = line + 1; i = i + 1
        elseif c == " " or c == "\t" or c == "\r" then
            i = i + 1
        elseif c == "-" and src:sub(i + 1, i + 1) == "-" then
            local eq = src:match("^%[(=*)%[", i + 2)
            if eq then
                local close = "]" .. eq .. "]"
                local k = src:find(close, i + 2, true)
                if not k then error("unfinished long comment at line " .. line) end
                for _ in src:sub(i, k + #close - 1):gmatch("\n") do line = line + 1 end
                i = k + #close
            else
                local k = src:find("\n", i, true)
                if not k then break end
                i = k
            end
        elseif c == "[" and src:match("^%[(=*)%[", i) then
            local eq = src:match("^%[(=*)%[", i)
            local close = "]" .. eq .. "]"
            local k = src:find(close, i + #eq + 2, true)
            if not k then error("unfinished long string at line " .. line) end
            local e = k + #close - 1
            add("string", i, e)
            for _ in src:sub(i, e):gmatch("\n") do line = line + 1 end
            i = e + 1
        elseif c == '"' or c == "'" then
            local j = i + 1
            while j <= n do
                local d = src:sub(j, j)
                if d == "\\" then
                    j = j + 2
                elseif d == c then
                    break
                else
                    j = j + 1
                end
            end
            if j > n then error("unfinished string at line " .. line) end
            add("string", i, j)
            i = j + 1
        elseif c:match("%d") or (c == "." and src:sub(i + 1, i + 1):match("%d")) then
            local j = i
            while j <= n do
                local d = src:sub(j, j)
                if d:match("%w") or d == "." then
                    j = j + 1
                elseif (d == "+" or d == "-") and
                       (src:sub(j - 1, j - 1):match("[eEpP]")) then
                    j = j + 1
                else
                    break
                end
            end
            add("number", i, j - 1)
            i = j
        elseif c:match("[%a_]") then
            local j = i + 1
            while j <= n and src:sub(j, j):match("[%w_]") do j = j + 1 end
            add("name", i, j - 1)
            i = j
        else
            local three = src:sub(i, i + 2)
            local two = src:sub(i, i + 1)
            if three == "..." then
                add("sym", i, i + 2); i = i + 3
            elseif two == "==" or two == "~=" or two == "<=" or two == ">="
                   or two == ".." or two == "::" then
                add("sym", i, i + 1); i = i + 2
            else
                add("sym", i, i); i = i + 1
            end
        end
    end
    return toks
end

-- ------------------------------------------------------------------ parser
-- Only block structure matters: statements are opaque token runs. `if`,
-- `function`, `do` and `repeat` open a block; `end` and `until` close one;
-- `for`/`while` open a block at their `do`. `elseif`/`else` end a branch only
-- at the depth of the `if` we are scanning.

local function is_name(t, w)
    return t ~= nil and t.kind == "name" and t.text == w
end

local function skip_to_do(T, i)
    local d = 0
    while true do
        local t = T[i]
        if not t then error("eof while looking for 'do'") end
        if t.kind == "name" then
            if t.text == "function" then d = d + 1
            elseif t.text == "end" then d = d - 1
            elseif t.text == "do" and d == 0 then return i
            end
        end
        i = i + 1
    end
end

-- `repeat ... until <expr>`: the expression is opaque. A handler uses the
-- one-line form, so the expression ends where its line ends.
local function skip_until_expr(T, i)
    local line = T[i].line
    i = i + 1
    while T[i] and T[i].line == line do i = i + 1 end
    return i
end

local function scan_body(T, i)
    local depth = 1
    while true do
        local t = T[i]
        if not t then error("eof inside a block") end
        if t.kind == "name" then
            local w = t.text
            if w == "if" or w == "function" or w == "do" or w == "repeat" then
                depth = depth + 1
            elseif w == "for" or w == "while" then
                depth = depth + 1
                i = skip_to_do(T, i + 1)
            elseif w == "end" then
                depth = depth - 1
                if depth == 0 then return i, "end" end
            elseif w == "until" then
                depth = depth - 1
                if depth == 0 then
                    i = skip_until_expr(T, i)
                    return i - 1, "until"
                end
            elseif (w == "elseif" or w == "else") and depth == 1 then
                return i, w
            end
        end
        i = i + 1
    end
end

local function parse_if(T, i)
    if not is_name(T[i], "if") then error("expected 'if' at token " .. i) end
    local node = { branches = {} }
    local j = i + 1
    while not is_name(T[j], "then") do j = j + 1 end
    local b = { cond_a = i + 1, cond_b = j - 1, body_start = j + 1 }
    local term
    j, term = scan_body(T, b.body_start)
    b.body_stop = j - 1
    node.branches[1] = b
    while term == "elseif" do
        local k = j + 1
        while not is_name(T[k], "then") do k = k + 1 end
        local nb = { cond_a = j + 1, cond_b = k - 1, body_start = k + 1 }
        j, term = scan_body(T, nb.body_start)
        nb.body_stop = j - 1
        node.branches[#node.branches + 1] = nb
    end
    if term == "else" then
        local eb = { body_start = j + 1 }
        j, term = scan_body(T, eb.body_start)
        eb.body_stop = j - 1
        node.else_branch = eb
    end
    if term ~= "end" then error("expected 'end', got " .. tostring(term)) end
    node.stop = j
    return node, j + 1
end

local function cond_of(T, node, idx)
    local b = node.branches[idx or 1]
    local t1, t2, t3 = T[b.cond_a], T[b.cond_a + 1], T[b.cond_a + 2]
    if not is_name(t1, "op") or not t3 then
        error("unexpected condition at token " .. b.cond_a)
    end
    local v = tonumber(t3.text)
    if not v then error("unexpected condition value " .. t3.text) end
    if t2.text == "==" then return "eq", v end
    if t2.text == "<" then return "lt", v end
    if t2.text == ">=" then return "ge", v end
    error("unexpected condition operator " .. t2.text)
end

-- ------------------------------------------------------------------- main

local function read_all(path)
    local f = assert(io.open(path, "rb"), "cannot open " .. path)
    local s = f:read("*a"); f:close()
    return s
end

local src = read_all(SRC)
local MARK = "-- Dispatch tree (generated by tools/dispatch.lua"
local at = src:find(MARK, 1, true)
if at then
    while at > 1 and src:sub(at - 1, at - 1) ~= "\n" do at = at - 1 end
else
    at = src:find("if op >= 52 then", 1, true)
    assert(at, "dispatch entry not found in " .. SRC)
    assert(src:sub(at - 8, at - 1) == "        ",
        "unexpected indentation before the tree")
    at = at - 8
end

local T = tokenize(src, at)
local root, root_next = parse_if(T, 1)
local root_end_byte = T[root.stop].e
assert(root_next == root.stop + 1)

local bodies = {}

-- The opcodes the compiler can emit. A leaf may end with `else <body>` instead
-- of `elseif op == N then <body>` when the leaf's range guarantees N; that is
-- how shared handlers (e.g. 226/227/228/229) are written. Those opcodes are
-- recovered from the range, not guessed.
local function load_fop(text)
    local lines = {}
    local started = false
    for line in text:gmatch("[^\r\n]+") do
        if not started and line:match("^local FOP = {") then started = true end
        if started then
            lines[#lines + 1] = line
            if line:match("^}%s*$") then break end
        end
    end
    assert(#lines > 0, "FOP table not found in the bundle")
    return assert(loadstring(table.concat(lines, "\n") .. "\nreturn FOP"))()
end
local FOP = load_fop(src)
local valid_ops = {}
local valid_list = {}
for _, v in pairs(FOP) do
    if not valid_ops[v] then
        valid_ops[v] = true
        valid_list[#valid_list + 1] = v
    end
end
table.sort(valid_list)

local function is_error_body(t)
    return t:match("^%s*error%(") ~= nil
end

-- Body text starting at the beginning of its own line, so re-indenting is
-- stable across runs (a slice starting at the first token would hide the
-- first line's indentation and grow by one level on every regeneration).
local function body_text(first_i, last_i)
    local start = T[first_i].s
    local prev_end = T[first_i - 1].e
    local gap = src:sub(prev_end + 1, start - 1)
    local nl = gap:find("\n", 1, true)
    if nl then start = prev_end + nl + 1 end
    return src:sub(start, T[last_i].e)
end

local function walk(i, stop, lo, hi)
    local node, nxt = parse_if(T, i)
    if nxt - 1 ~= stop then
        error(string.format("branch closing at token %d, expected %d", nxt - 1, stop))
    end
    local kind = cond_of(T, node, 1)
    if kind == "eq" then
        for idx, b in ipairs(node.branches) do
            local _, op = cond_of(T, node, idx)
            if op < lo or op > hi then
                error(string.format("op %d outside its range [%d,%d]", op, lo, hi))
            end
            if bodies[op] then error("duplicate opcode " .. op) end
            if b.body_stop < b.body_start then error("empty body for op " .. op) end
            bodies[op] = body_text(b.body_start, b.body_stop)
        end
        local eb = node.else_branch
        local else_text = eb and body_text(eb.body_start, eb.body_stop) or nil
        if eb and not is_error_body(else_text) then
            -- Shared handler: every remaining opcode in the range uses it.
            local filled = 0
            for _, op in ipairs(valid_list) do
                if op >= lo and op <= hi and not bodies[op] then
                    bodies[op] = else_text
                    filled = filled + 1
                end
            end
            if filled == 0 then
                error(string.format(
                    "leaf [%d,%d] has a shared body but no opcode to give it to",
                    lo, hi))
            end
        end
    else
        -- Range chain: `if op < t1 then A elseif op < t2 then B ... else C`.
        local prev = lo
        for idx, b in ipairs(node.branches) do
            local k, v = cond_of(T, node, idx)
            if k == "eq" then error("mixed range and equality branches") end
            walk(b.body_start, b.body_stop, prev, v - 1)
            prev = v
        end
        if not node.else_branch then error("range node without else") end
        local eb = node.else_branch
        walk(eb.body_start, eb.body_stop, prev, hi)
    end
end

local root_kind = cond_of(T, root, 1)
if root_kind == "ge" then
    -- Old layout: `if op >= 52 then <fused tree> else <normal tree> end`.
    local _, v = cond_of(T, root, 1)
    walk(root.branches[1].body_start, root.branches[1].body_stop, v, 100000)
    local eb = root.else_branch
    walk(eb.body_start, eb.body_stop, 0, v - 1)
else
    -- Generated layout: the root is the tree itself.
    walk(1, root.stop, 0, 100000)
end

-- Every opcode the compiler can emit must have a handler now.
do
    local missing = {}
    for _, op in ipairs(valid_list) do
        if not bodies[op] then missing[#missing + 1] = op end
    end
    if #missing > 0 then
        error("no handler for opcodes: " .. table.concat(missing, " "))
    end
end

-- Sanity: every `op == N` in the region must have been consumed exactly once.
do
    local seen = 0
    local missing = {}
    for line in src:sub(at, root_end_byte):gmatch("[^\n]+") do
        local n = line:match("^%s*if op == (%d+)") or line:match("^%s*elseif op == (%d+)")
        if n then
            seen = seen + 1
            if not bodies[tonumber(n)] then missing[#missing + 1] = n end
        end
    end
    if #missing > 0 then
        error("handlers not parsed for opcodes: " .. table.concat(missing, " "))
    end

    local dump = os.getenv("DISPATCH_DUMP")
    if dump then
        local keys = {}
        for op in next, bodies do keys[#keys + 1] = op end
        table.sort(keys)
        local g = assert(io.open(dump, "wb"))
        for _, op in ipairs(keys) do
            g:write("-- >>> " .. op .. " (" .. #bodies[op] .. " bytes)\n")
            g:write((bodies[op]:gsub("\r", "")))
            g:write("\n")
        end
        g:close()
    end
    local got = 0
    for _ in next, bodies do got = got + 1 end
    if seen > got then
        error(string.format("%d explicit tests but only %d handlers", seen, got))
    end
end

-- ------------------------------------------------------------- reordering

local weights = dofile(WEIGHTS)
local ops = {}
for op in next, bodies do ops[#ops + 1] = op end
table.sort(ops)

local total = 0
for _, w in next, weights do total = total + w end
FLOOR = total * 2e-5

local n = #ops
local w = {}
for i = 1, n do
    w[i] = (weights[ops[i]] or 0) + FLOOR
end

-- Optimal alphabetic binary tree with linear leaves, by dynamic programming.
-- cost[i][j] = expected comparisons for opcodes i..j; a split adds one test to
-- the whole range, a leaf of m tests costs t-i+1 for the t-th opcode.
local cost, choice = {}, {}
for i = 1, n do cost[i] = {} ; choice[i] = {} end
local prefix = { [0] = 0 }
for i = 1, n do prefix[i] = prefix[i - 1] + w[i] end

for len = 1, n do
    for i = 1, n - len + 1 do
        local j = i + len - 1
        local best, bestk = math.huge, -1
        if len <= LEAF then
            -- Inside a leaf the equality tests can be ordered freely, so the
            -- heaviest opcode goes first.
            local sorted = {}
            for t = i, j do sorted[#sorted + 1] = w[t] end
            table.sort(sorted, function(a, b) return a > b end)
            local c = 0
            for t = 1, #sorted do c = c + sorted[t] * t end
            best, bestk = c, 0
        end
        local span = prefix[j] - prefix[i - 1]
        for k = i, j - 1 do
            local c = cost[i][k] + cost[k + 1][j] + span
            if c < best then best, bestk = c, k end
        end
        cost[i][j] = best
        choice[i][j] = bestk
    end
end

-- ---------------------------------------------------------------- emitting

local NL = src:find("\r\n", 1, true) and "\r\n" or "\n"
local BODY_INDENT = "        "  -- handler bodies keep one fixed base indent:
                                -- the tree can nest 15 levels, and indenting
                                -- bodies per level would add ~90 KB of spaces

local function reindent(text, indent)
    text = text:gsub("\r", "")
    local lines = {}
    for l in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end
    while lines[1] and lines[1]:match("^%s*$") do table.remove(lines, 1) end
    while #lines > 0 and lines[#lines]:match("^%s*$") do lines[#lines] = nil end
    local min
    for _, l in ipairs(lines) do
        if not l:match("^%s*$") then
            local lead = #(l:match("^(%s*)") or "")
            if not min or lead < min then min = lead end
        end
    end
    min = min or 0
    local out = {}
    for _, l in ipairs(lines) do
        out[#out + 1] = (l:match("^%s*$") and "" or (indent .. l:sub(min + 1)))
    end
    return table.concat(out, NL)
end

local function leaf_order(i, j)
    local idx = {}
    for t = i, j do idx[#idx + 1] = t end
    table.sort(idx, function(a, b) return w[a] > w[b] end)
    return idx
end

local function emit(i, j, indent, out)
    local k = choice[i][j]
    if k == 0 then
        local order = leaf_order(i, j)
        for t = 1, #order do
            local op = ops[order[t]]
            out[#out + 1] = indent .. (t == 1 and "if" or "elseif") ..
                " op == " .. op .. " then"
            out[#out + 1] = reindent(bodies[op], BODY_INDENT)
        end
        out[#out + 1] = indent .. "else"
        out[#out + 1] = indent ..
            '    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)'
        out[#out + 1] = indent .. "end"
    else
        out[#out + 1] = indent .. "if op < " .. ops[k + 1] .. " then"
        emit(i, k, indent .. "    ", out)
        out[#out + 1] = indent .. "else"
        emit(k + 1, j, indent .. "    ", out)
        out[#out + 1] = indent .. "end"
    end
end

-- Expected cost of the tree we just built, in comparisons per dispatch.
local function tree_cost(i, j, depth)
    local k = choice[i][j]
    if k == 0 then
        local c = 0
        local order = leaf_order(i, j)
        for t = 1, #order do
            c = c + w[order[t]] * (depth + t) / (prefix[n])
        end
        return c
    end
    return tree_cost(i, k, depth + 1) + tree_cost(k + 1, j, depth + 1)
end

-- Expected cost of the tree that is currently in the file.
local function old_cost()
    local function go(i, stop, depth)
        local node = parse_if(T, i)
        if cond_of(T, node, 1) == "eq" then
            local c = 0
            for idx, b in ipairs(node.branches) do
                local _, op = cond_of(T, node, idx)
                c = c + ((weights[op] or 0) + FLOOR) * (depth + idx) / total
            end
            return c
        end
        local c = 0
        for idx, b in ipairs(node.branches) do
            c = c + go(b.body_start, b.body_stop, depth + 1)
        end
        local eb = node.else_branch
        return c + go(eb.body_start, eb.body_stop, depth + 1)
    end
    return go(1, root.stop, 0)
end

print(string.format("handlers: %d", n))
print(string.format("old tree: %.3f comparisons/dispatch", old_cost()))
print(string.format("new tree: %.3f comparisons/dispatch", tree_cost(1, n, 0)))

local out = {
    "        -- Dispatch tree (generated by tools/dispatch.lua; do not edit by hand).",
    "        -- Opcodes are ordered by measured execution frequency: hot handlers sit",
    "        -- near the root, never-executed ones sink to the deepest leaves.",
}
emit(1, n, "        ", out)

local new_tree = table.concat(out, NL)
local new_src = src:sub(1, at - 1) .. new_tree .. src:sub(root_end_byte + 1)

if check then
    if new_src ~= src then
        io.stderr:write(SRC .. " is not the current output of tools/dispatch.lua\n")
        os.exit(1)
    end
    print("dispatch tree is up to date")
    return
end

if dry_run then
    print("dry run: " .. SRC .. " not written")
    return
end

local g = assert(io.open(SRC, "wb"))
g:write(new_src); g:close()
print("wrote " .. SRC)
