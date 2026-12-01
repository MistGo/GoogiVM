        local function newline_len(p)
            local a = str_sub(source, p, p)
            local b = str_sub(source, p + 1, p + 1)
            if (a == "\r" and b == "\n") or (a == "\n" and b == "\r") then
                return 2
            end
            return 1
        end

        local line_starts = { 1 }
        local line_pos = 1
        while line_pos <= len do
            local nl = str_find(source, "[\r\n]", line_pos)
            if not nl then
                break
            end
            line_pos = nl + newline_len(nl)
            line_starts[#line_starts + 1] = line_pos
        end

        local LOADK, LOADBOOL, LOADNIL = 1, 2, 3
        local GETLOCAL, SETLOCAL, GETCELL, SETCELL, CELL = 4, 5, 6, 7, 8
        local GETUPVAL, SETUPVAL, GETGLOBAL, SETGLOBAL = 9, 10, 11, 12
        local ADD, SUB, MUL, DIV, MOD, POW = 13, 14, 15, 16, 17, 18
        local CONCAT, UNM, NOT, LEN = 19, 20, 21, 22
        local EQ, NE, LT, LE, GT, GE = 23, 24, 25, 26, 27, 28
        local TESTF, TESTT, JMPF, JMP, CALLD = 29, 30, 31, 32, 33
        local RET, VARARG, NEWTABLE, FIELD, INDEX = 34, 35, 36, 37, 38
        local SETFIELD, SETINDEX, SELF, SETLIST, SETLISTMULTI = 39, 40, 41, 42, 43
        local MARK, POP, FORPREP, FORLOOP, CLOSURE = 44, 45, 46, 47, 48
        local PEEK, NOP, JMPNIL = 49, 50, 51

        local KWS = {
            ["and"] = true, ["break"] = true, ["do"] = true,
            ["else"] = true, ["elseif"] = true, ["end"] = true,
            ["false"] = true, ["for"] = true, ["function"] = true,
            ["goto"] = true, ["if"] = true, ["in"] = true, ["local"] = true,
            ["nil"] = true, ["not"] = true, ["or"] = true,
            ["repeat"] = true, ["return"] = true, ["then"] = true,
            ["true"] = true, ["until"] = true, ["while"] = true,
        }

        local function line_of(p)
            local lo, hi = 1, #line_starts
            while lo < hi do
                local mid = math.floor((lo + hi + 1) / 2)
                if line_starts[mid] <= p then
                    lo = mid
                else
                    hi = mid - 1
                end
            end
            return lo
        end

        local function near()
            if tk == "eof" then
                return "<eof>"
            end
            -- PUC quotes the raw lexeme for strings and numbers ("'aa'",
            -- "1.000", "[[a]]"), not the decoded value.
            if tk == "string" or tk == "number" then
                local raw = str_sub(source, tp, pos - 1)
                if raw ~= "" then
                    if #raw > 40 then
                        raw = str_sub(raw, 1, 37) .. "..."
                    end
                    return raw
                end
            end
            local s = tostring(tv or tk)
            if #s > 40 then
                s = str_sub(s, 1, 37) .. "..."
            end
            return s
        end

        local function fail(msg)
            error(syntaxName .. ":" .. line_of(tp) .. ": syntax error: " .. msg ..
                  " near '" .. near() .. "'", 0)
        end

        -- PUC caps syntactic nesting at LUAI_MAXCCALLS (200) and reports
        -- "too many syntax levels" instead of overflowing the host stack.
        local syntax_level = 0
        local function enter_syntax_level()
            syntax_level = syntax_level + 1
            if syntax_level > 200 then
                fail("chunk has too many syntax levels")
            end
        end

        local function long_open(p)
            local eq = str_match(source, "^%[(=*)%[", p)
            if eq ~= nil then
                return p + #eq + 2, eq
            end
            return nil, nil
        end

        local function skip_space()
            while true do
                local p = str_find(source, "[^ \t\r\n\f\v]", pos)
                if not p then
                    pos = len + 1
                    return
                end
                pos = p
                if str_sub(source, p, p) == "-" and
                   str_sub(source, p + 1, p + 1) == "-" then
                    local q = p + 2
                    local content, eq = long_open(q)
                    if content then
                        local close = str_find(source, "]" .. eq .. "]", content, true)
                        if not close then
                            tp = p
                            tv = "--"
                            fail("unfinished long comment")
                        end
                        pos = close + #eq + 2
                    else
                        local nl = str_find(source, "[\r\n]", q)
                        if not nl then
                            pos = len + 1
                            return
                        end
                        pos = nl + newline_len(nl)
                    end
                else
                    return
                end
            end
        end

        local esc = {
            a = "\a", b = "\b", f = "\f", n = "\n",
            r = "\r", t = "\t", v = "\v",
            ["\\"] = "\\", ['"'] = '"', ["'"] = "'",
        }

        local function read_string()
            local quote = str_sub(source, pos, pos)
            local p = pos + 1
            local start = p
            local parts = nil
            local pat = quote == '"' and '[\\"\r\n]' or "[\\'\r\n]"
            while true do
                local f = str_find(source, pat, p)
                if not f then
                    tp = pos
                    tv = quote
                    fail("unfinished string")
                end
                local ch = str_sub(source, f, f)
                if ch == quote then
                    local piece = str_sub(source, start, f - 1)
                    if parts then
                        parts[#parts + 1] = piece
                        tv = tconcat(parts)
                    else
                        tv = piece
                    end
                    pos = f + 1
                    tk = "string"
                    return
                elseif ch == "\n" or ch == "\r" then
                    tp = pos
                    tv = quote
                    fail("unfinished string")
                end

                local piece = str_sub(source, start, f - 1)
                if not parts then
                    parts = { piece }
                else
                    parts[#parts + 1] = piece
                end

                local e = str_sub(source, f + 1, f + 1)
                local rep = esc[e]
                if rep ~= nil then
                    parts[#parts + 1] = rep
                    p = f + 2
                elseif e == "\n" or e == "\r" then
                    parts[#parts + 1] = "\n"
                    p = f + 1 + newline_len(f + 1)
                elseif e == "z" then
                    -- Lua 5.2 / LuaJIT: `\z` skips the following run of
                    -- whitespace, including newlines.
                    local _, stop = str_find(source, "^[ \t\r\n\v\f]*", f + 2)
                    p = stop + 1
                elseif e >= "0" and e <= "9" then
                    local ds = str_match(source, "^%d%d?%d?", f + 1)
                    local n = tonumber(ds)
                    if n > 255 then
                        tp = f + 1
                        tv = ds
                        fail("decimal escape too large")
                    end
                    parts[#parts + 1] = str_char(n)
                    p = f + 1 + #ds
                else
                    tp = f + 1
                    tv = e
                    fail("invalid escape sequence")
                end
                start = p
            end
        end

        local function normalize_newlines(s)
            if str_find(s, "\r", 1, true) then
                s = str_gsub(s, "\r\n", "\n")
                s = str_gsub(s, "\n\r", "\n")
                s = str_gsub(s, "\r", "\n")
            end
            return s
        end

        local function read_long_string()
            local start, eq = long_open(pos)
            local close = str_find(source, "]" .. eq .. "]", start, true)
            if not close then
                tp = pos
                tv = "["
                fail("unfinished long string")
            end
            -- Long strings normalize every newline sequence to "\n".
            local s = normalize_newlines(str_sub(source, start, close - 1))
            if str_sub(s, 1, 1) == "\n" then
                s = str_sub(s, 2)
            end
            pos = close + #eq + 2
            tk = "string"
            tv = s
        end

        -- Fallback for hosts whose `tonumber` does not read hex floats.
        local function hex_float(s)
            local body = str_sub(s, 3)
            local mp, ep = str_find(body, "[pP]")
            local mant, exp = body, 0
            if mp then
                mant = str_sub(body, 1, mp - 1)
                exp = tonumber(str_sub(body, ep + 1)) or 0
            end
            local dot = str_find(mant, ".", 1, true)
            local int, frac = mant, ""
            if dot then
                int = str_sub(mant, 1, dot - 1)
                frac = str_sub(mant, dot + 1)
                if str_find(frac, ".", 1, true) then return nil end
            end
            if int == "" and frac == "" then return nil end
            if int == "" then int = "0" end
            local v = tonumber(int, 16)
            if v == nil then return nil end
            if frac ~= "" then
                local fv = tonumber(frac, 16)
                if fv == nil then return nil end
                v = v + fv / 16 ^ #frac
            end
            return v * 2 ^ exp
        end

        local function read_number()
            local p = pos
            local c = str_sub(source, p, p)
            local q

            if c == "0" then
                local c2 = str_sub(source, p + 1, p + 1)
                if c2 == "x" or c2 == "X" then
                    q = str_find(source, "[^%x%.]", p + 2) or (len + 1)
                    if str_sub(source, q, q) == "." and
                       str_sub(source, q + 1, q + 1) == "." then
                        tp = p
                        tv = str_sub(source, p, q + 1)
                        fail("malformed number")
                    end
                    -- LuaJIT accepts hexadecimal floats: `0x1p4`,
                    -- `0x1.8p-1`, `0x.8`.
                    local ec = str_sub(source, q, q)
                    if ec == "p" or ec == "P" then
                        local ep = q + 1
                        local sign = str_sub(source, ep, ep)
                        if sign == "+" or sign == "-" then ep = ep + 1 end
                        local digits = str_match(source, "^%d+", ep)
                        if not digits then
                            tp = p
                            tv = str_sub(source, p, ep)
                            fail("malformed number")
                        end
                        q = ep + #digits
                    end
                    local s = str_sub(source, p, q - 1)
                    local n = tonumber(s)
                    if n == nil then
                        n = hex_float(s)
                    end
                    if not n then
                        tp = p
                        tv = s
                        fail("malformed number")
                    end
                    pos = q
                    tk = "number"
                    tv = n
                    return
                end
            end

            if c == "." then
                q = str_find(source, "[^%d]", p + 1) or (len + 1)
            else
                q = str_find(source, "[^%d]", p) or (len + 1)
                if str_sub(source, q, q) == "." then
                    q = str_find(source, "[^%d]", q + 1) or (len + 1)
                end
            end

            -- Lua's numeral reader is greedy: every following dot belongs to
            -- the numeral, so `4..5` and `4.5.` are malformed numbers rather
            -- than a number followed by concatenation/dot.
            while str_sub(source, q, q) == "." do
                q = str_find(source, "[^%d%.]", q + 1) or (len + 1)
            end

            local e = str_sub(source, q, q)
            if e == "e" or e == "E" then
                local ep = q + 1
                local sign = str_sub(source, ep, ep)
                if sign == "+" or sign == "-" then
                    ep = ep + 1
                end
                local d = str_sub(source, ep, ep)
                if d >= "0" and d <= "9" then
                    q = str_find(source, "[^%d]", ep) or (len + 1)
                end
            end

            local s = str_sub(source, p, q - 1)
            local n = tonumber(s)
            if not n and str_find(s, ".", 1, true) then
                -- The source always uses '.'; tonumber follows the current
                -- locale, which may expect a comma.
                n = tonumber((str_gsub(s, "%.", ",")))
            end
            if not n then
                tp = p
                tv = s
                fail("malformed number")
            end
            pos = q
            tk = "number"
            tv = n
        end

