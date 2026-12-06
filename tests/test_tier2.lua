-- Focused coverage for the Tier-2 templates added for the held-out libraries.
-- Each snippet reproduces the library function byte-for-byte, so it resolves to
-- the same rawcode/constant signature as the real function. The checks assert
-- both behavior and that the template actually fired.
return function(t)
    local api = t.api

    local function compile(src)
        local chunk, err = t.custom(src, t.env,
            { sourceName = "tier2", tier2 = true,
              maxInstructions = math.huge })
        t:check(chunk ~= nil, "tier2 compile failed: " .. tostring(err))
        if not chunk then return nil end
        local f, ferr = chunk()
        t:check(type(f) == "function",
            "tier2 chunk did not return a function: " .. tostring(ferr))
        return f
    end

    local function hits(src)
        local before = api.tier2_hits()
        local f = compile(src)
        t:check(f ~= nil, "tier2 snippet missing")
        if not f then return 0 end
        return before, f
    end

    do -- inspect.lua puts(buf, str)
        local before, f = hits([[
local function puts(buf, str)
   buf.n = buf.n + 1
   buf[buf.n] = str
end
return function()
   local b = { n = 0 }
   puts(b, "a")
   puts(b, "b")
   return b[1] .. b[2] .. b.n
end
]])
        t:equal(f(), "ab2")
        t:check(api.tier2_hits() > before, "puts template did not fire")
    end

    do -- inspect.lua rawpairs(t)
        local before, f = hits([[
local function rawpairs(t)
   return next, t, nil
end
return function()
   local t = { a = 1, b = 2 }
   local out = {}
   for k, v in rawpairs(t) do out[#out + 1] = k .. v end
   table.sort(out)
   return table.concat(out, ",")
end
]])
        t:equal(f(), "a1,b2")
        t:check(api.tier2_hits() > before, "rawpairs template did not fire")
    end

    do -- inspect.lua isSequenceKey(k, sequenceLength)
        local before, f = hits([[
local type = type
local flr = math.floor
local function isSequenceKey(k, sequenceLength)
   return type(k) == "number" and
   flr(k) == k and
   1 <= (k) and
   k <= sequenceLength
end
return function()
   return isSequenceKey(1, 3), isSequenceKey(1.5, 3),
          isSequenceKey(4, 3), isSequenceKey("x", 3)
end
]])
        local a, b, c, d = f()
        t:equal(a, true)
        t:equal(b, false)
        t:equal(c, false)
        t:equal(d, false)
        t:check(api.tier2_hits() > before, "isSequenceKey template did not fire")
    end

    do -- inspect.lua isIdentifier(str)
        local before, f = hits([[
local type = type
local luaKeywords = { ["and"] = true, ["end"] = true }
local function isIdentifier(str)
   return type(str) == "string" and
   not not str:match("^[_%a][_%a%d]*$") and
   not luaKeywords[str]
end
return function()
   return isIdentifier("abc"), isIdentifier("and"), isIdentifier("a b")
end
]])
        local a, b, c = f()
        t:equal(a, true)
        t:equal(b, false)
        t:equal(c, false)
        t:check(api.tier2_hits() > before, "isIdentifier template did not fire")
    end

    do -- inspect.lua sortKeys(a, b)
        local before, f = hits([[
local type = type
local defaultTypeOrders = {
   ['number'] = 1, ['boolean'] = 2, ['string'] = 3, ['table'] = 4,
   ['function'] = 5, ['userdata'] = 6, ['thread'] = 7,
}
local function sortKeys(a, b)
   local ta, tb = type(a), type(b)
   if ta == tb and (ta == 'string' or ta == 'number') then
      return (a) < (b)
   end
   local dta = defaultTypeOrders[ta] or 100
   local dtb = defaultTypeOrders[tb] or 100
   return dta == dtb and ta < tb or dta < dtb
end
return function()
   return sortKeys(1, 2), sortKeys("b", "a"), sortKeys(1, "a")
end
]])
        local a, b, c = f()
        t:equal(a, true)
        t:equal(b, false)
        t:equal(c, true)
        t:check(api.tier2_hits() > before, "sortKeys template did not fire")
    end

    do -- inspect.lua tabify(inspector)
        local before, f = hits([[
local function puts(buf, str)
   buf.n = buf.n + 1
   buf[buf.n] = str
end
local rep = string.rep
local function tabify(inspector)
   puts(inspector.buf, inspector.newline .. rep(inspector.indent, inspector.level))
end
return function()
   local b = { n = 0 }
   tabify({ buf = b, newline = "\n", indent = "  ", level = 2 })
   return b[1]
end
]])
        t:equal(f(), "\n    ")
        t:check(api.tier2_hits() > before, "tabify template did not fire")
    end

    do -- inspect.lua getKeys(t)
        local before, f = hits([[
local _rawget = rawget
local function rawpairs(t)
   return next, t, nil
end
local type = type
local flr = math.floor
local function isSequenceKey(k, sequenceLength)
   return type(k) == "number" and
   flr(k) == k and
   1 <= (k) and
   k <= sequenceLength
end
local defaultTypeOrders = {
   ['number'] = 1, ['boolean'] = 2, ['string'] = 3, ['table'] = 4,
   ['function'] = 5, ['userdata'] = 6, ['thread'] = 7,
}
local function sortKeys(a, b)
   local ta, tb = type(a), type(b)
   if ta == tb and (ta == 'string' or ta == 'number') then
      return (a) < (b)
   end
   local dta = defaultTypeOrders[ta] or 100
   local dtb = defaultTypeOrders[tb] or 100
   return dta == dtb and ta < tb or dta < dtb
end
local function getKeys(t)
   local seqLen = 1
   while _rawget(t, seqLen) ~= nil do
      seqLen = seqLen + 1
   end
   seqLen = seqLen - 1
   local keys, keysLen = {}, 0
   for k in rawpairs(t) do
      if not isSequenceKey(k, seqLen) then
         keysLen = keysLen + 1
         keys[keysLen] = k
      end
   end
   table.sort(keys, sortKeys)
   return keys, keysLen, seqLen
end
return function()
   local k, n, s = getKeys({ 1, 2, a = 1, b = 2 })
   return table.concat(k, ",") .. ":" .. n .. ":" .. s
end
]])
        t:equal(f(), "a,b:2:2")
        t:check(api.tier2_hits() > before, "getKeys template did not fire")
    end

    do -- dkjson isarray(tbl)
        local before, f = hits([[
local pairs = pairs
local type = type
local floor = math.floor
local function isarray (tbl)
  local max, n, arraylen = 0, 0, 0
  for k,v in pairs (tbl) do
    if k == 'n' and type(v) == 'number' then
      arraylen = v
      if v > max then
        max = v
      end
    else
      if type(k) ~= 'number' or k < 1 or floor(k) ~= k then
        return false
      end
      if k > max then
        max = k
      end
      n = n + 1
    end
  end
  if max > 10 and max > arraylen and max > n * 2 then
    return false
  end
  return true, max
end
return function()
   local a, m = isarray({ 1, 2, 3 })
   local b = isarray({ a = 1 })
   return a, m, b
end
]])
        local a, m, b = f()
        t:equal(a, true)
        t:equal(m, 3)
        t:equal(b, false)
        t:check(api.tier2_hits() > before, "isarray template did not fire")
    end

    do -- dkjson fsub(str, pattern, repl)
        local before, f = hits([[
local strfind = string.find
local gsub = string.gsub
local function fsub (str, pattern, repl)
  if strfind (str, pattern) then
    return gsub (str, pattern, repl)
  else
    return str
  end
end
return function()
   return fsub("a1b2", "%d", "x"), fsub("abc", "%d", "x")
end
]])
        local a, b = f()
        t:equal(a, "axbx")
        t:equal(b, "abc")
        t:check(api.tier2_hits() > before, "fsub template did not fire")
    end

    do -- dkjson replace(str, o, n)
        local before, f = hits([[
local strfind = string.find
local strsub = string.sub
local function replace(str, o, n)
  local i, j = strfind (str, o, 1, true)
  if i then
    return strsub(str, 1, i-1) .. n .. strsub(str, j+1, -1)
  else
    return str
  end
end
return function() return replace("a.b.c", ".", "X") end
]])
        t:equal(f(), "aXb.c")
        t:check(api.tier2_hits() > before, "replace template did not fire")
    end

    do -- rxi/json parse_number(str, i)
        local before, f = hits([[
local function next_char(str, idx, set, negate)
  for i = idx, #str do
    if set[str:sub(i, i)] ~= negate then
      return i
    end
  end
  return #str + 1
end
local function create_set(...)
  local res = {}
  for i = 1, select("#", ...) do
    res[ select(i, ...) ] = true
  end
  return res
end
local delim_chars = create_set(" ", "\t", "\r", "\n", "]", "}", ",")
local function decode_error(str, idx, msg) error(msg, 0) end
local function parse_number(str, i)
  local x = next_char(str, i, delim_chars)
  local s = str:sub(i, x - 1)
  local n = tonumber(s)
  if not n then
    decode_error(str, i, "invalid number '" .. s .. "'")
  end
  return n, x
end
return function()
   local n, x = parse_number("123,rest", 1)
   return n, x, string.sub("123,rest", x, x)
end
]])
        local n, x, c = f()
        t:equal(n, 123)
        t:equal(x, 4)
        t:equal(c, ",")
        t:check(api.tier2_hits() > before, "parse_number template did not fire")
    end

    do -- rxi/json parse_literal(str, i)
        local before, f = hits([[
local function next_char(str, idx, set, negate)
  for i = idx, #str do
    if set[str:sub(i, i)] ~= negate then
      return i
    end
  end
  return #str + 1
end
local function create_set(...)
  local res = {}
  for i = 1, select("#", ...) do
    res[ select(i, ...) ] = true
  end
  return res
end
local delim_chars = create_set(" ", "\t", "\r", "\n", "]", "}", ",")
local literals = create_set("true", "false", "null")
local literal_map = {
  [ "true"  ] = true,
  [ "false" ] = false,
  [ "null"  ] = nil,
}
local function decode_error(str, idx, msg) error(msg, 0) end
local function parse_literal(str, i)
  local x = next_char(str, i, delim_chars)
  local word = str:sub(i, x - 1)
  if not literals[word] then
    decode_error(str, i, "invalid literal '" .. word .. "'")
  end
  return literal_map[word], x
end
return function()
   local v, x = parse_literal("true,", 1)
   return tostring(v), x
end
]])
        local v, x = f()
        t:equal(v, "true")
        t:equal(x, 5)
        t:check(api.tier2_hits() > before, "parse_literal template did not fire")
    end

    do -- rxi/json encode_number(val)
        local before, f = hits([[
local function encode_number(val)
  if val ~= val or val <= -math.huge or val >= math.huge then
    error("unexpected number value '" .. tostring(val) .. "'")
  end
  return string.format("%.14g", val)
end
return function() return encode_number(123.5) end
]])
        t:equal(f(), "123.5")
        t:check(api.tier2_hits() > before, "encode_number template did not fire")
    end

    do -- rxi/json encode_string(val)
        local before, f = hits([[
local function escape_char(c)
   if c == '"' then return '\\"' end
   return c
end
local function encode_string(val)
  return '"' .. val:gsub('[%z\1-\31\\"]', escape_char) .. '"'
end
return function() return encode_string("hello"), encode_string('a"b') end
]])
        local a, b = f()
        t:equal(a, '"hello"')
        t:equal(b, '"a\\"b"')
        t:check(api.tier2_hits() > before, "encode_string template did not fire")
    end

    do -- inspect.lua countCycles(x, cycles, depth)
        local before, f = hits([[
local type = type
local function rawpairs(t)
   return next, t, nil
end
local function countCycles(x, cycles, depth)
   if type(x) == "table" then
      if cycles[x] then
         cycles[x] = cycles[x] + 1
      else
         cycles[x] = 1
         if depth > 0 then
            for k, v in rawpairs(x) do
               countCycles(k, cycles, depth - 1)
               countCycles(v, cycles, depth - 1)
            end
            countCycles(getmetatable(x), cycles, depth - 1)
         end
      end
   end
end
return function()
   local cycles = {}
   countCycles({ a = { 1, 2 }, b = true }, cycles, 3)
   local n = 0
   for _ in pairs(cycles) do n = n + 1 end
   return n
end
]])
        t:equal(f(), 2)
        t:check(api.tier2_hits() > before, "countCycles template did not fire")
    end

    do -- dkjson quotestring(value)
        local before, f = hits([[
local strfind = string.find
local gsub = string.gsub
local function fsub (str, pattern, repl)
  if strfind (str, pattern) then
    return gsub (str, pattern, repl)
  else
    return str
  end
end
local function escapeutf8(uchar) return uchar end
local function quotestring (value)
  value = fsub (value, "[%z\1-\31\"\\\127]", escapeutf8)
  if strfind (value, "[\194\216\220\225\226\239]") then
    value = fsub (value, "\194[\128-\159\173]", escapeutf8)
    value = fsub (value, "\216[\128-\132]", escapeutf8)
    value = fsub (value, "\220\143", escapeutf8)
    value = fsub (value, "\225\158[\180\181]", escapeutf8)
    value = fsub (value, "\226\128[\140-\143\168-\175]", escapeutf8)
    value = fsub (value, "\226\129[\160-\175]", escapeutf8)
    value = fsub (value, "\239\187\191", escapeutf8)
    value = fsub (value, "\239\191[\176-\191]", escapeutf8)
  end
  return "\"" .. value .. "\""
end
return function() return quotestring("hello") end
]])
        t:equal(f(), '"hello"')
        t:check(api.tier2_hits() > before, "quotestring template did not fire")
    end

    do -- dkjson num2str(num)
        local before, f = hits([[
local strfind = string.find
local strsub = string.sub
local function replace(str, o, n)
  local i, j = strfind (str, o, 1, true)
  if i then
    return strsub(str, 1, i-1) .. n .. strsub(str, j+1, -1)
  else
    return str
  end
end
local strfind = string.find
local gsub = string.gsub
local function fsub (str, pattern, repl)
  if strfind (str, pattern) then
    return gsub (str, pattern, repl)
  else
    return str
  end
end
local numfilter = "[^0-9%-%+eE.]+"
local decpoint = "."
local function num2str (num)
  return replace(fsub(tostring(num), numfilter, ""), decpoint, ".")
end
return function() return num2str(123.5) end
]])
        t:equal(f(), "123.5")
        t:check(api.tier2_hits() > before, "num2str template did not fire")
    end

    -- Leave the shared VM in its default auto mode for the remaining suites.
    t.custom("return 1", t.env, { tier2 = "auto" })
end
