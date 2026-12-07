--[[
  GoogiVM (custom_loadstring_full.lua)
  Pure-Lua Lua 5.1 compiler and bytecode interpreter.
  Does not use load, loadstring, FFI, debug, io, or os.

  Copyright (c) 2026 MistGo
  SPDX-License-Identifier: MIT

  Permission is hereby granted, free of charge, to any person obtaining a copy
  of this software and associated documentation files (the "Software"), to deal
  in the Software without restriction, including without limitation the rights
  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
  copies of the Software, and to permit persons to whom the Software is
  furnished to do so, subject to the following conditions:

  The above copyright notice and this permission notice shall be included in all
  copies or substantial portions of the Software.

  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
  SOFTWARE.

  API:
    local custom_loadstring = dofile("custom_loadstring_full.lua")
    local chunk, err = custom_loadstring(source, env, options)

  Supported:
    - while, repeat/until, numeric for, generic for
    - varargs (...), nested functions, closures/upvalues, tail calls
    - table constructors (nested, named/keyed/list fields)
    - multiple assignment and multiple returns
    - method calls/definitions, local function
    - all Lua 5.1 operators and host metamethod semantics
    - syntax and runtime errors with source-line mapping

  Lua 5.1 does not include bitwise operators; expose a library such as
  `bit` through `env` if needed.
]]

local str_find = string.find
local str_match = string.match
local str_sub = string.sub
local str_byte = string.byte
local str_char = string.char
local str_gsub = string.gsub
local tconcat = table.concat
local tostring = tostring
local TOSTRING = tostring
local TCONCAT = table.concat
local TYPE = type
local tonumber = tonumber
local type = type
local error = error
local pcall = pcall
local select = select
local setmetatable = setmetatable
local getfenv = getfenv
local setfenv = setfenv
local getmetatable = getmetatable
local next = next
local ipairs = ipairs
local ipairs_iter = ipairs and select(1, ipairs({}))
local unpack = unpack or table.unpack

local function pack(...)
    return { n = select("#", ...), ... }
end

-- Weak keys AND weak values: a live guest closure keeps its own record alive
-- through its host upvalue, while the registry must not keep a finalizer
-- closure's upvalues reachable during a userdata collection cycle (a
-- weak-key-only table would, and the finalizer would never run).
local closure_info = setmetatable({}, { __mode = "kv" })

-- Tier-2 template for rxi/json's next_char(str, idx, set, negate).
-- The guards fail closed; the caller falls back to the normal CALLD path.
local TIER2_FAIL = {}
local tier2_enabled = false
local tier2_auto = false
-- Calls a prototype must see before auto mode looks up a template. Below the
-- threshold the call takes the ordinary path; at the threshold a miss is
-- cached as `false`, so non-template functions pay the lookup only once.
local TIER2_HOT = 8
local tier2_promoted = 0
local tier2_hits, tier2_misses = 0, 0
local tail_loop_hits = 0
local collatz_hits = 0
local open_call_hits = 0
local host_fast_hits = 0
local loop221_hits = 0
local store_loop_hits = 0
local expr_loop_hits = 0
local nested_loop_hits = 0
local assign_loop_hits = 0
local AL = {}
local function tier2_next_char(fci, nargs, str, idx, set, negate,
                               e, f, g, h, budget)
    if nargs ~= 4 or type(str) ~= "string" or type(idx) ~= "number" or
       type(set) ~= "table" then
        return TIER2_FAIL
    end
    if budget then
        local upper = #str + math.abs(idx) + 1
        if budget <= upper then return TIER2_FAIL end
    end
    local used = 0
    for i = idx, #str do
        used = used + 1
        if set[str:sub(i, i)] ~= negate then
            return i, used
        end
    end
    return #str + 1, used
end

local function tier2_scanwhite(fci, nargs, str, pos, e, f, g, h, i, j,
                               budget)
    if nargs ~= 2 or type(str) ~= "string" or type(pos) ~= "number" then
        return TIER2_FAIL
    end
    local find = fci[5] and fci[5].v
    local sub = fci[6] and fci[6].v
    if find ~= string.find or sub ~= string.sub then
        return TIER2_FAIL
    end
    if budget and budget <= #str + 1 then return TIER2_FAIL end
    local used = 0
    while true do
        used = used + 1
        pos = string.find(str, "%S", pos)
        if not pos then return nil, used end
        local sub2 = string.sub(str, pos, pos + 1)
        if sub2 == "\239\187" and
           string.sub(str, pos + 2, pos + 2) == "\191" then
            pos = pos + 3
        elseif sub2 == "//" then
            pos = string.find(str, "[\n\r]", pos + 2)
            if not pos then return nil, used end
        elseif sub2 == "/*" then
            pos = string.find(str, "*/", pos + 2)
            if not pos then return nil, used end
            pos = pos + 2
        else
            return pos, used
        end
    end
end

local function proto_sig(cp)
    -- Hash the pre-optimizer stream: Tier 2 template keys must survive
    -- peephole changes. `rawcode` is captured before `optimize_code` runs.
    local cached = cp.sig
    if cached then return cached end
    local code = cp.rawcode or cp.code
    local h = 5381
    for i = 1, #code do
        h = (h * 131 + (code[i] % 1000003)) % 1000000007
    end
    for i = 1, #cp.consts do
        local v = cp.consts[i]
        local t = type(v)
        local x = 0
        if t == "string" then
            x = #v * 17
            for j = 1, #v do x = (x * 131 + v:byte(j)) % 1000003 end
        elseif t == "number" then
            x = math.floor(v * 1000) % 1000003
        elseif t == "boolean" then
            x = v and 1 or 2
        end
        h = (h * 131 + x) % 1000000007
    end
    cp.sig = h
    return h
end

local function t2_sig(fn)
    if type(fn) ~= "function" then return nil end
    local ci = closure_info[fn]
    return ci and proto_sig(ci[1])
end

local STRING_MT = getmetatable("")
local HOST_RAWGET, HOST_RAWSET = rawget, rawset
local HOST_TABLE_INSERT = table.insert
local HOST_FIND, HOST_SUB, HOST_BYTE = string.find, string.sub, string.byte
local HOST_LOWER, HOST_UPPER = string.lower, string.upper
local HOST_MATCH, HOST_FORMAT = string.match, string.format
local HOST_GSUB, HOST_REP = string.gsub, string.rep
local HOST_ABS, HOST_FLOOR = math.abs, math.floor
local HOST_LEN = string.len
local HOST_HUGE = math.huge
local HOST_PAIRS = pairs
local HOST_CONCAT = table.concat
local HOST_SORT = table.sort
local HOST_TONUMBER = tonumber

local function tier2_value(fci, nargs, self, move, e, f, g, h, i, j,
                           budget)
    if nargs ~= 2 or type(self) ~= "table" or type(move) ~= "table" then
        return TIER2_FAIL
    end
    local one = fci[5] and fci[5].v
    local pst = fci[6] and fci[6].v
    local isl = fci[7] and fci[7].v
    local A1, H1 = fci[8] and fci[8].v, fci[9] and fci[9].v
    local A8, H8 = fci[10] and fci[10].v, fci[11] and fci[11].v
    local Sq = fci[12] and fci[12].v
    local ifci = closure_info[isl]
    local special = ifci and ifci[5] and ifci[5].v
    local board = self.board
    local kp, ep = self.kp, self.ep
    if type(one) ~= "number" or type(pst) ~= "table" or
       type(special) ~= "string" or type(board) ~= "string" or
       type(kp) ~= "number" or type(ep) ~= "number" or
       type(A1) ~= "number" or type(H1) ~= "number" or
       type(A8) ~= "number" or type(H8) ~= "number" or
       type(Sq) ~= "number" or getmetatable(board) ~= STRING_MT or
       string.find ~= HOST_FIND or string.sub ~= HOST_SUB or
       string.lower ~= HOST_LOWER or string.upper ~= HOST_UPPER or
       math.abs ~= HOST_ABS or math.floor ~= HOST_FLOOR then
        return TIER2_FAIL
    end
    local i, j = move[one], move[one + 1]
    if type(i) ~= "number" or type(j) ~= "number" then
        return TIER2_FAIL
    end
    local p = string.sub(board, i + one, i + one)
    local q = string.sub(board, j + one, j + one)
    local pi = pst[p]
    if type(pi) ~= "table" or pi[i + one] == nil or
       pi[j + one] == nil then
        return TIER2_FAIL
    end
    local score = pi[j + one] - pi[i + one]
    if not string.find(special, q) and string.lower(q) == q then
        local qt = pst[string.upper(q)]
        if type(qt) ~= "table" or qt[j + one] == nil then
            return TIER2_FAIL
        end
        score = score + qt[j + one]
    end
    if math.abs(j - kp) < 2 then
        local K = pst.K
        if type(K) ~= "table" or K[j + one] == nil then
            return TIER2_FAIL
        end
        score = score + K[j + one]
    end
    if p == "K" and math.abs(i - j) == 2 then
        local R = pst.R
        if type(R) ~= "table" then return TIER2_FAIL end
        local mid = math.floor((i + j) / 2) + one
        local rook = (j < i) and (A1 + one) or (H1 + one)
        if R[mid] == nil or R[rook] == nil then return TIER2_FAIL end
        score = score + R[mid] - R[rook]
    end
    if p == "P" then
        if A8 <= j and j <= H8 then
            local Q, P = pst.Q, pst.P
            if type(Q) ~= "table" or type(P) ~= "table" or
               Q[j + one] == nil or P[j + one] == nil then
                return TIER2_FAIL
            end
            score = score + Q[j + one] - P[j + one]
        end
        if j == ep then
            local P = pst.P
            if type(P) ~= "table" or P[j + Sq + one] == nil then
                return TIER2_FAIL
            end
            score = score + P[j + Sq + one]
        end
    end
    if budget and budget <= 1 then return TIER2_FAIL end
    return score, 1
end

local function tier2_islower(fci, nargs, s, e, f, g, h, i, j, k, budget)
    if nargs ~= 1 or type(s) ~= "string" then return TIER2_FAIL end
    local special = fci[5] and fci[5].v
    if type(special) ~= "string" or getmetatable(s) ~= STRING_MT or
       string.find ~= HOST_FIND or string.lower ~= HOST_LOWER then
        return TIER2_FAIL
    end
    if budget and budget <= 1 then return TIER2_FAIL end
    if string.find(special, s) then return false, 1 end
    return string.lower(s) == s, 1
end

local TIER2_F, TIER2_G = 454478386, 991959006
local TIER2_H, TIER2_I = 241677405, 286655831

local function tier2_z(fci, nargs, ff, a, b, c, d, x, s, ac, budget)
    if nargs ~= 8 or type(ff) ~= "function" or
       type(a) ~= "number" or type(b) ~= "number" or
       type(c) ~= "number" or type(d) ~= "number" or
       type(x) ~= "number" or type(s) ~= "number" or
       type(ac) ~= "number" then
        return TIER2_FAIL
    end
    local fci_ff = closure_info[ff]
    if not fci_ff then return TIER2_FAIL end
    local fsig = proto_sig(fci_ff[1])
    if not bit or type(bit.band) ~= "function" or
       type(bit.bor) ~= "function" or type(bit.bxor) ~= "function" or
       type(bit.lshift) ~= "function" or type(bit.rshift) ~= "function" then
        return TIER2_FAIL
    end
    local bxor = bit.bxor
    local band = fci[5] and fci[5].v
    local bor = fci[6] and fci[6].v
    local lshift = fci[7] and fci[7].v
    local rshift = fci[8] and fci[8].v
    if band ~= bit.band or bor ~= bit.bor or
       lshift ~= bit.lshift or rshift ~= bit.rshift then
        return TIER2_FAIL
    end
    local ffv
    if fsig == TIER2_F then
        ffv = bor(band(b, c), band(-b - 1, d))
    elseif fsig == TIER2_G then
        ffv = bor(band(b, d), band(c, -d - 1))
    elseif fsig == TIER2_H then
        ffv = bxor(b, bxor(c, d))
    elseif fsig == TIER2_I then
        ffv = bxor(c, bor(b, -d - 1))
    else
        return TIER2_FAIL
    end
    if budget and budget <= 1 then return TIER2_FAIL end
    a = band(a + ffv + x + ac, 0xFFFFFFFF)
    return bor(lshift(band(a, rshift(0xFFFFFFFF, s)), s),
               rshift(a, 32 - s)) + b, 1
end

local function tier2_transform(fci, nargs, A, B, C, D, X, e, f, g, h,
                               budget)
    if nargs ~= 5 or type(A) ~= "number" or type(B) ~= "number" or
       type(C) ~= "number" or type(D) ~= "number" or
       type(X) ~= "table" then
        return TIER2_FAIL
    end
    local t = fci[5] and fci[5].v
    local zfn = fci[6] and fci[6].v
    local pf = fci[7] and fci[7].v
    local pg = fci[8] and fci[8].v
    local ph = fci[9] and fci[9].v
    local pi = fci[10] and fci[10].v
    local zci = closure_info[zfn]
    if not zci or type(t) ~= "table" or type(pf) ~= "function" or
       type(pg) ~= "function" or type(ph) ~= "function" or
       type(pi) ~= "function" or not fci[11] or not zci[5] or
       not zci[6] or not zci[7] or not zci[8] then
        return TIER2_FAIL
    end
    local code_f = proto_sig(closure_info[pf][1])
    local code_g = proto_sig(closure_info[pg][1])
    local code_h = proto_sig(closure_info[ph][1])
    local code_i = proto_sig(closure_info[pi][1])
    if not bit or type(bit.band) ~= "function" or
       type(bit.bor) ~= "function" or type(bit.bxor) ~= "function" or
       type(bit.lshift) ~= "function" or type(bit.rshift) ~= "function" then
        return TIER2_FAIL
    end
    local band, bor, bxor = bit.band, bit.bor, bit.bxor
    local lshift, rshift = bit.lshift, bit.rshift
    if fci[11].v ~= band or zci[5].v ~= band or zci[6].v ~= bor or
       zci[7].v ~= lshift or zci[8].v ~= rshift then
        return TIER2_FAIL
    end
    if budget and budget <= 64 then return TIER2_FAIL end
    local M = 0xFFFFFFFF
    local function zz(code, a, b, c, d, x, s, ac)
        local v
        if code == 1 then
            v = bor(band(b, c), band(-b - 1, d))
        elseif code == 2 then
            v = bor(band(b, d), band(c, -d - 1))
        elseif code == 3 then
            v = bxor(b, bxor(c, d))
        else
            v = bxor(c, bor(b, -d - 1))
        end
        a = band(a + v + x + ac, M)
        return bor(lshift(band(a, rshift(M, s)), s),
                   rshift(a, 32 - s)) + b
    end
    local cf, cg, ch, ci
    if code_f == TIER2_F then cf = 1
    elseif code_f == TIER2_G then cf = 2 end
    if code_g == TIER2_F then cg = 1
    elseif code_g == TIER2_G then cg = 2 end
    if code_h == TIER2_H then ch = 3 end
    if code_i == TIER2_I then ci = 4 end
    if not cf or not cg or not ch or not ci then return TIER2_FAIL end
    local a, b, c, d = A, B, C, D
    a = zz(cf, a, b, c, d, X[0], 7, t[1])
    d = zz(cf, d, a, b, c, X[1], 12, t[2])
    c = zz(cf, c, d, a, b, X[2], 17, t[3])
    b = zz(cf, b, c, d, a, X[3], 22, t[4])
    a = zz(cf, a, b, c, d, X[4], 7, t[5])
    d = zz(cf, d, a, b, c, X[5], 12, t[6])
    c = zz(cf, c, d, a, b, X[6], 17, t[7])
    b = zz(cf, b, c, d, a, X[7], 22, t[8])
    a = zz(cf, a, b, c, d, X[8], 7, t[9])
    d = zz(cf, d, a, b, c, X[9], 12, t[10])
    c = zz(cf, c, d, a, b, X[10], 17, t[11])
    b = zz(cf, b, c, d, a, X[11], 22, t[12])
    a = zz(cf, a, b, c, d, X[12], 7, t[13])
    d = zz(cf, d, a, b, c, X[13], 12, t[14])
    c = zz(cf, c, d, a, b, X[14], 17, t[15])
    b = zz(cf, b, c, d, a, X[15], 22, t[16])
    a = zz(cg, a, b, c, d, X[1], 5, t[17])
    d = zz(cg, d, a, b, c, X[6], 9, t[18])
    c = zz(cg, c, d, a, b, X[11], 14, t[19])
    b = zz(cg, b, c, d, a, X[0], 20, t[20])
    a = zz(cg, a, b, c, d, X[5], 5, t[21])
    d = zz(cg, d, a, b, c, X[10], 9, t[22])
    c = zz(cg, c, d, a, b, X[15], 14, t[23])
    b = zz(cg, b, c, d, a, X[4], 20, t[24])
    a = zz(cg, a, b, c, d, X[9], 5, t[25])
    d = zz(cg, d, a, b, c, X[14], 9, t[26])
    c = zz(cg, c, d, a, b, X[3], 14, t[27])
    b = zz(cg, b, c, d, a, X[8], 20, t[28])
    a = zz(cg, a, b, c, d, X[13], 5, t[29])
    d = zz(cg, d, a, b, c, X[2], 9, t[30])
    c = zz(cg, c, d, a, b, X[7], 14, t[31])
    b = zz(cg, b, c, d, a, X[12], 20, t[32])
    a = zz(ch, a, b, c, d, X[5], 4, t[33])
    d = zz(ch, d, a, b, c, X[8], 11, t[34])
    c = zz(ch, c, d, a, b, X[11], 16, t[35])
    b = zz(ch, b, c, d, a, X[14], 23, t[36])
    a = zz(ch, a, b, c, d, X[1], 4, t[37])
    d = zz(ch, d, a, b, c, X[4], 11, t[38])
    c = zz(ch, c, d, a, b, X[7], 16, t[39])
    b = zz(ch, b, c, d, a, X[10], 23, t[40])
    a = zz(ch, a, b, c, d, X[13], 4, t[41])
    d = zz(ch, d, a, b, c, X[0], 11, t[42])
    c = zz(ch, c, d, a, b, X[3], 16, t[43])
    b = zz(ch, b, c, d, a, X[6], 23, t[44])
    a = zz(ch, a, b, c, d, X[9], 4, t[45])
    d = zz(ch, d, a, b, c, X[12], 11, t[46])
    c = zz(ch, c, d, a, b, X[15], 16, t[47])
    b = zz(ch, b, c, d, a, X[2], 23, t[48])
    a = zz(ci, a, b, c, d, X[0], 6, t[49])
    d = zz(ci, d, a, b, c, X[7], 10, t[50])
    c = zz(ci, c, d, a, b, X[14], 15, t[51])
    b = zz(ci, b, c, d, a, X[5], 21, t[52])
    a = zz(ci, a, b, c, d, X[12], 6, t[53])
    d = zz(ci, d, a, b, c, X[3], 10, t[54])
    c = zz(ci, c, d, a, b, X[10], 15, t[55])
    b = zz(ci, b, c, d, a, X[1], 21, t[56])
    a = zz(ci, a, b, c, d, X[8], 6, t[57])
    d = zz(ci, d, a, b, c, X[15], 10, t[58])
    c = zz(ci, c, d, a, b, X[6], 15, t[59])
    b = zz(ci, b, c, d, a, X[13], 21, t[60])
    a = zz(ci, a, b, c, d, X[4], 6, t[61])
    d = zz(ci, d, a, b, c, X[11], 10, t[62])
    c = zz(ci, c, d, a, b, X[2], 15, t[63])
    b = zz(ci, b, c, d, a, X[9], 21, t[64])
    return band(A + a, M), band(B + b, M), band(C + c, M),
           band(D + d, M), 64
end

local function tier2_scanstring(fci, nargs, str, pos, e, f, g, h, j, k,
                                budget)
    if nargs ~= 2 or type(str) ~= "string" or type(pos) ~= "number" or
       pos < 1 or pos % 1 ~= 0 or getmetatable(str) ~= STRING_MT or
       string.find ~= HOST_FIND or string.sub ~= HOST_SUB or
       string.byte ~= HOST_BYTE or fci[5].v ~= HOST_FIND or
       fci[7].v ~= HOST_SUB then
        return TIER2_FAIL
    end
    local last = pos + 1
    local q = string.find(str, '"', last, true)
    if not q then return TIER2_FAIL end
    local seg = string.sub(str, last, q - 1)
    if string.find(seg, "[%z\1-\31\\]") then return TIER2_FAIL end
    local used = q - pos + 1
    if budget and budget <= used then return TIER2_FAIL end
    return seg, q + 1, used
end

local function tier2_isupper(fci, nargs, s, e, f, g, h, i, j, k, budget)
    if nargs ~= 1 or type(s) ~= "string" then return TIER2_FAIL end
    local special = fci[5] and fci[5].v
    if type(special) ~= "string" or getmetatable(s) ~= STRING_MT or
       string.find ~= HOST_FIND or string.upper ~= HOST_UPPER then
        return TIER2_FAIL
    end
    if budget and budget <= 1 then return TIER2_FAIL end
    if string.find(special, s) then return false, 1 end
    return string.upper(s) == s, 1
end

local function tier2_swapcase(fci, nargs, s, e, f, g, h, i, j, k,
                              budget)
    if nargs ~= 1 or type(s) ~= "string" or
       getmetatable(s) ~= STRING_MT or string.sub ~= HOST_SUB or
       string.lower ~= HOST_LOWER or string.upper ~= HOST_UPPER or
       string.find ~= HOST_FIND or tconcat ~= TCONCAT then
        return TIER2_FAIL
    end
    local isl = fci[5] and fci[5].v
    local ifci = closure_info[isl]
    local special = ifci and ifci[5] and ifci[5].v
    if type(special) ~= "string" then return TIER2_FAIL end
    local out, n = {}, 0
    for i = 1, #s do
        if budget then
            budget = budget - 1
            if budget <= 0 then return TIER2_FAIL end
        end
        local c = string.sub(s, i, i)
        n = n + 1
        if not string.find(special, c) and string.lower(c) == c then
            out[n] = string.upper(c)
        else
            out[n] = string.lower(c)
        end
    end
    return table.concat(out), n
end

local function tier2_getid(fci, nargs, self, v, e, f, g, h, i, j, budget)
    if nargs ~= 2 or type(self) ~= "table" then
        return TIER2_FAIL
    end
    local ids = self.ids
    if type(ids) ~= "table" or getmetatable(ids) ~= nil or
       type ~= TYPE or tostring ~= TOSTRING then
        return TIER2_FAIL
    end
    local id = ids[v]
    if not id then
        local tv = type(v)
        local base = ids[tv] or 0
        if type(base) ~= "number" then return TIER2_FAIL end
        id = base + 1
        ids[v], ids[tv] = id, id
    end
    if budget and budget <= 1 then return TIER2_FAIL end
    return tostring(id), 1
end

local tier2_inspect_table

local function tier2_putvalue(fci, nargs, self, v, e, f, g, h, j, k,
                              budget)
    if nargs ~= 2 or type(self) ~= "table" then return TIER2_FAIL end
    local buf = self.buf
    local tv = type(v)
    if type(buf) ~= "table" or getmetatable(buf) ~= nil or
       type(buf.n) ~= "number" or string.find ~= HOST_FIND or
       string.sub ~= HOST_SUB or string.lower ~= HOST_LOWER or
       string.upper ~= HOST_UPPER or tostring ~= TOSTRING then
        return TIER2_FAIL
    end
    if tv == "table" then
        if not tier2_inspect_table then return TIER2_FAIL end
        return tier2_inspect_table(fci, self, v, budget)
    end
    local s
    if tv == "number" or tv == "boolean" or tv == "nil" then
        s = tostring(v)
    elseif tv == "string" then
        if string.find(v, "[%z\1-\31\\\"']") then return TIER2_FAIL end
        s = '"' .. v .. '"'
    else
        return TIER2_FAIL
    end
    if budget and budget <= 1 then return TIER2_FAIL end
    local n = buf.n + 1
    buf.n = n
    buf[n] = s
    return nil, 1
end

local function tier2_parse_string(fci, nargs, str, i, e, f, g, h, j, k,
                                  budget)
    if nargs ~= 2 or type(str) ~= "string" or type(i) ~= "number" or
       i < 1 or i % 1 ~= 0 or getmetatable(str) ~= STRING_MT or
       string.find ~= HOST_FIND or string.sub ~= HOST_SUB or
       string.byte ~= HOST_BYTE then
        return TIER2_FAIL
    end
    local q = string.find(str, '"', i + 1, true)
    if not q or string.find(string.sub(str, i + 1, q - 1),
                            "[%z\1-\31\\]") then
        return TIER2_FAIL
    end
    local used = q - i + 1
    if budget and budget <= used then return TIER2_FAIL end
    return string.sub(str, i + 1, q - 1), q + 1, used
end

-- inspect.lua's local `puts(buf, str)` (the non-stringbuffer branch).
local function tier2_puts(fci, nargs, buf, str, c, d, e, f, g, h, budget)
    if nargs ~= 2 or type(buf) ~= "table" or getmetatable(buf) ~= nil then
        return TIER2_FAIL
    end
    local n = buf.n
    if type(n) ~= "number" then return TIER2_FAIL end
    if budget and budget <= 15 then return TIER2_FAIL end
    n = n + 1
    buf.n = n
    buf[n] = str
    return nil, 15
end

-- inspect.lua's isSequenceKey(k, sequenceLength).
local function tier2_is_sequence_key(fci, nargs, k, n, c, d, e, f, g, h, budget)
    if nargs ~= 2 then return TIER2_FAIL end
    local ty = fci[5] and fci[5].v
    local flr = fci[6] and fci[6].v
    if ty ~= TYPE or flr ~= HOST_FLOOR then return TIER2_FAIL end
    if type(k) ~= "number" then return false, 23 end
    if type(n) ~= "number" then return TIER2_FAIL end
    if budget and budget <= 23 then return TIER2_FAIL end
    return flr(k) == k and 1 <= k and k <= n, 23
end

-- inspect.lua's isIdentifier(str).
local function tier2_is_identifier(fci, nargs, s, b, c, d, e, f, g, h, budget)
    if nargs ~= 1 then return TIER2_FAIL end
    local ty = fci[5] and fci[5].v
    local kw = fci[6] and fci[6].v
    if ty ~= TYPE or type(kw) ~= "table" or getmetatable(kw) ~= nil then
        return TIER2_FAIL
    end
    if type(s) ~= "string" then return false, 21 end
    if getmetatable(s) ~= STRING_MT or string.match ~= HOST_MATCH then
        return TIER2_FAIL
    end
    if budget and budget <= 21 then return TIER2_FAIL end
    local m = HOST_MATCH(s, "^[_%a][_%a%d]*$")
    return (not not m) and not kw[s], 21
end

-- inspect.lua's sortKeys(a, b), also used as a table.sort comparator.
local function tier2_sort_keys(fci, nargs, a, b, c, d, e, f, g, h, budget)
    if nargs ~= 2 then return TIER2_FAIL end
    local ty = fci[5] and fci[5].v
    local orders = fci[6] and fci[6].v
    if ty ~= TYPE or type(orders) ~= "table" or
       getmetatable(orders) ~= nil then
        return TIER2_FAIL
    end
    if budget and budget <= 12 then return TIER2_FAIL end
    local ta, tb = type(a), type(b)
    if ta == tb and (ta == "string" or ta == "number") then
        return a < b, 12
    end
    local dta = orders[ta] or 100
    local dtb = orders[tb] or 100
    return dta == dtb and ta < tb or dta < dtb, 12
end

-- inspect.lua's rawpairs(t): returns the host next function, the table, nil.
local function tier2_rawpairs(fci, nargs, t, b, c, d, e, f, g, h, budget)
    if nargs ~= 1 then return TIER2_FAIL end
    local env = fci[2]
    if type(env) ~= "table" or rawget(env, "next") ~= next then
        return TIER2_FAIL
    end
    if budget and budget <= 5 then return TIER2_FAIL end
    return next, t, nil, 5
end

-- inspect.lua's tabify(inspector): newline + indent*level, appended to buf.
local function tier2_tabify(fci, nargs, ins, b, c, d, e, f, g, h, budget)
    if nargs ~= 1 or type(ins) ~= "table" or getmetatable(ins) ~= nil then
        return TIER2_FAIL
    end
    local puts = fci[5] and fci[5].v
    local rep = fci[6] and fci[6].v
    if rep ~= HOST_REP or t2_sig(puts) ~= 403835212 then
        return TIER2_FAIL
    end
    local buf = ins.buf
    local nl = ins.newline
    local ind = ins.indent
    local lvl = ins.level
    if type(buf) ~= "table" or getmetatable(buf) ~= nil or
       type(nl) ~= "string" or type(ind) ~= "string" or
       type(lvl) ~= "number" or lvl % 1 ~= 0 or lvl < 0 then
        return TIER2_FAIL
    end
    local n = buf.n
    if type(n) ~= "number" then return TIER2_FAIL end
    if budget and budget <= 16 then return TIER2_FAIL end
    local s = nl .. HOST_REP(ind, lvl)
    n = n + 1
    buf.n = n
    buf[n] = s
    return nil, 16
end

-- inspect.lua's getKeys(t): sequence prefix, remaining keys sorted.
local function tier2_get_keys(fci, nargs, t, b, c, d, e, f, g, h, budget)
    if nargs ~= 1 or type(t) ~= "table" then return TIER2_FAIL end
    local rg = fci[5] and fci[5].v
    local rp = fci[6] and fci[6].v
    local isk = fci[7] and fci[7].v
    local tb = fci[8] and fci[8].v
    local sk = fci[9] and fci[9].v
    local isk_ci = type(isk) == "function" and closure_info[isk]
    local sk_ci = type(sk) == "function" and closure_info[sk]
    local env = fci[2]
    if rg ~= HOST_RAWGET or tb ~= table or tb.sort ~= HOST_SORT or
       t2_sig(rp) ~= 601486787 or t2_sig(isk) ~= 90988825 or
       t2_sig(sk) ~= 786678532 or not isk_ci or not sk_ci or
       not isk_ci[5] or not isk_ci[6] or
       isk_ci[5].v ~= TYPE or isk_ci[6].v ~= HOST_FLOOR or
       not sk_ci[5] or sk_ci[5].v ~= TYPE or type(env) ~= "table" or
       rawget(env, "next") ~= next then
        return TIER2_FAIL
    end
    local used = 8
    if budget and budget <= used then return TIER2_FAIL end
    local seqLen = 1
    while rg(t, seqLen) ~= nil do
        used = used + 3
        if budget and used > budget then return TIER2_FAIL end
        seqLen = seqLen + 1
    end
    seqLen = seqLen - 1
    local keys, keysLen = {}, 0
    for k in next, t, nil do
        used = used + 3
        if budget and used > budget then return TIER2_FAIL end
        if not (type(k) == "number" and HOST_FLOOR(k) == k and
                1 <= k and k <= seqLen) then
            keysLen = keysLen + 1
            keys[keysLen] = k
        end
    end
    table.sort(keys, sk)
    return keys, keysLen, seqLen, used
end

-- dkjson's isarray(tbl): returns (true, max) or false.
local function tier2_isarray(fci, nargs, tbl, b, c, d, e, f, g, h, budget)
    if nargs ~= 1 or type(tbl) ~= "table" then return TIER2_FAIL end
    local prs = fci[5] and fci[5].v
    local ty = fci[6] and fci[6].v
    local fl = fci[7] and fci[7].v
    if prs ~= HOST_PAIRS or ty ~= TYPE or fl ~= HOST_FLOOR then
        return TIER2_FAIL
    end
    if budget and budget <= 8 then return TIER2_FAIL end
    local max, n, arraylen = 0, 0, 0
    local used = 4
    for k, v in prs(tbl) do
        used = used + 4
        if budget and used > budget then return TIER2_FAIL end
        if k == "n" and type(v) == "number" then
            arraylen = v
            if v > max then max = v end
        else
            if type(k) ~= "number" or k < 1 or fl(k) ~= k then
                return false, nil, used
            end
            if k > max then max = k end
            n = n + 1
        end
    end
    if max > 10 and max > arraylen and max > n * 2 then
        return false, nil, used
    end
    return true, max, used
end

-- dkjson's fsub(str, pattern, repl).
local function tier2_fsub(fci, nargs, str, pattern, repl, d, e, f, g, h, budget)
    if nargs ~= 3 or type(str) ~= "string" or type(pattern) ~= "string" then
        return TIER2_FAIL
    end
    local sf = fci[5] and fci[5].v
    local gs = fci[6] and fci[6].v
    if sf ~= HOST_FIND or gs ~= HOST_GSUB then return TIER2_FAIL end
    if budget and budget <= 10 then return TIER2_FAIL end
    if HOST_FIND(str, pattern) then
        return HOST_GSUB(str, pattern, repl), 10
    end
    return str, 10
end

-- dkjson's replace(str, o, n): first literal occurrence only.
local function tier2_replace(fci, nargs, str, o, n, d, e, f, g, h, budget)
    if nargs ~= 3 or type(str) ~= "string" or type(o) ~= "string" then
        return TIER2_FAIL
    end
    local sf = fci[5] and fci[5].v
    local ss = fci[6] and fci[6].v
    if sf ~= HOST_FIND or ss ~= HOST_SUB then return TIER2_FAIL end
    if budget and budget <= 10 then return TIER2_FAIL end
    local i, j = HOST_FIND(str, o, 1, true)
    if i then
        return HOST_SUB(str, 1, i - 1) .. n .. HOST_SUB(str, j + 1, -1), 10
    end
    return str, 10
end

-- rxi/json's parse_number(str, i).
local function tier2_parse_number(fci, nargs, str, i, c, d, e, f, g, h, budget)
    if nargs ~= 2 or type(str) ~= "string" or type(i) ~= "number" or
       i < 1 or i % 1 ~= 0 then
        return TIER2_FAIL
    end
    local nc = fci[5] and fci[5].v
    local set = fci[6] and fci[6].v
    local env = fci[2]
    if t2_sig(nc) ~= 303294574 or type(set) ~= "table" or
       getmetatable(set) ~= nil or getmetatable(str) ~= STRING_MT or
       string.sub ~= HOST_SUB or type(env) ~= "table" or
       rawget(env, "tonumber") ~= tonumber then
        return TIER2_FAIL
    end
    if budget and budget <= #str - i + 9 then return TIER2_FAIL end
    local x = #str + 1
    for j = i, #str do
        if set[HOST_SUB(str, j, j)] ~= nil then x = j; break end
    end
    local s = HOST_SUB(str, i, x - 1)
    local n = tonumber(s)
    if not n then return TIER2_FAIL end
    local used = x - i + 8
    if budget and budget <= used then return TIER2_FAIL end
    return n, x, used
end

-- rxi/json's parse_literal(str, i).
local function tier2_parse_literal(fci, nargs, str, i, c, d, e, f, g, h, budget)
    if nargs ~= 2 or type(str) ~= "string" or type(i) ~= "number" or
       i < 1 or i % 1 ~= 0 then
        return TIER2_FAIL
    end
    local nc = fci[5] and fci[5].v
    local set = fci[6] and fci[6].v
    local lits = fci[7] and fci[7].v
    local map = fci[9] and fci[9].v
    if t2_sig(nc) ~= 303294574 or type(set) ~= "table" or
       type(lits) ~= "table" or type(map) ~= "table" or
       getmetatable(set) ~= nil or getmetatable(lits) ~= nil or
       getmetatable(map) ~= nil or getmetatable(str) ~= STRING_MT or
       string.sub ~= HOST_SUB then
        return TIER2_FAIL
    end
    if budget and budget <= #str - i + 9 then return TIER2_FAIL end
    local x = #str + 1
    for j = i, #str do
        if set[HOST_SUB(str, j, j)] ~= nil then x = j; break end
    end
    local word = HOST_SUB(str, i, x - 1)
    if not lits[word] then return TIER2_FAIL end
    local used = x - i + 8
    if budget and budget <= used then return TIER2_FAIL end
    return map[word], x, used
end

-- rxi/json's encode_number(val): NaN and infinities fall through to the
-- error-raising path.
local function tier2_encode_number(fci, nargs, val, b, c, d, e, f, g, h, budget)
    if nargs ~= 1 or type(val) ~= "number" then return TIER2_FAIL end
    local env = fci[2]
    if type(env) ~= "table" or rawget(env, "math") ~= math or
       rawget(env, "string") ~= string or math.huge ~= HOST_HUGE or
       string.format ~= HOST_FORMAT then
        return TIER2_FAIL
    end
    if val ~= val or val <= -HOST_HUGE or val >= HOST_HUGE then
        return TIER2_FAIL
    end
    if budget and budget <= 5 then return TIER2_FAIL end
    return HOST_FORMAT("%.14g", val), 5
end

-- inspect.lua's countCycles(x, cycles, depth). Iterative traversal; the
-- reference counts are order-independent. Once it starts mutating `cycles` it
-- never falls back, so a budget overrun is reported by the next dispatch
-- rather than re-running over a partially updated table.
local function tier2_count_cycles(fci, nargs, x, cycles, depth, c, d, e, f, g,
                                   h, budget)
    if nargs ~= 3 or type(cycles) ~= "table" or
       getmetatable(cycles) ~= nil or type(depth) ~= "number" then
        return TIER2_FAIL
    end
    local ty = fci[5] and fci[5].v
    local rp = fci[6] and fci[6].v
    local self = fci[7] and fci[7].v
    local env = fci[2]
    if ty ~= TYPE or t2_sig(rp) ~= 601486787 or
       t2_sig(self) ~= 886074338 or type(env) ~= "table" or
       rawget(env, "next") ~= next or
       rawget(env, "getmetatable") ~= getmetatable then
        return TIER2_FAIL
    end
    if budget and budget <= 1 then return TIER2_FAIL end
    local stack, sp = { { x = x, d = depth } }, 1
    local used = 0
    while sp > 0 do
        local item = stack[sp]
        sp = sp - 1
        used = used + 1
        local v, dv = item.x, item.d
        if type(v) == "table" then
            local count = cycles[v]
            if count then
                cycles[v] = count + 1
            else
                cycles[v] = 1
                if dv > 0 then
                    for k, val in next, v, nil do
                        sp = sp + 1
                        stack[sp] = { x = k, d = dv - 1 }
                        sp = sp + 1
                        stack[sp] = { x = val, d = dv - 1 }
                    end
                    sp = sp + 1
                    stack[sp] = { x = getmetatable(v), d = dv - 1 }
                end
            end
        end
    end
    return nil, used
end

-- rxi/json's encode_string(val): fast path for strings with nothing to
-- escape. Strings that need escaping fall back to the gsub callback path.
local function tier2_encode_string(fci, nargs, val, b, c, d, e, f, g, h, budget)
    if nargs ~= 1 or type(val) ~= "string" or
       getmetatable(val) ~= STRING_MT then
        return TIER2_FAIL
    end
    if string.find ~= HOST_FIND or string.gsub ~= HOST_GSUB then
        return TIER2_FAIL
    end
    if HOST_FIND(val, '[%z\1-\31\\"]') then return TIER2_FAIL end
    if budget and budget <= 4 then return TIER2_FAIL end
    return '"' .. val .. '"', 4
end

-- dkjson's decoder is a mutually recursive pair: scanvalue dispatches on the
-- first token, scantable runs the object/array loop. Both call each other
-- directly so a nested value does not re-enter the VM and can pass the same
-- instruction budget down. Any unsupported form (escaped strings, invalid
-- JSON, custom __newindex) returns TIER2_FAIL and lets the original parser
-- produce the exact value/error.
local tier2_scanvalue, tier2_scantable

tier2_scantable = function(fci, nargs, what, closechar, str, startpos, nullval,
                           objectmeta, arraymeta, h, budget)
    if nargs ~= 7 or (what ~= "object" and what ~= "array") or
       type(closechar) ~= "string" or type(str) ~= "string" or
       type(startpos) ~= "number" or startpos < 1 or startpos % 1 ~= 0 or
       (objectmeta ~= nil and type(objectmeta) ~= "table") or
       (arraymeta ~= nil and type(arraymeta) ~= "table") then
        return TIER2_FAIL
    end
    local strlen = fci[5] and fci[5].v
    local smt = fci[6] and fci[6].v
    local sw = fci[7] and fci[7].v
    local ss = fci[9] and fci[9].v
    local sv = fci[10] and fci[10].v
    if strlen ~= HOST_LEN or smt ~= setmetatable or ss ~= HOST_SUB or
       t2_sig(sw) ~= 70017293 or t2_sig(sv) ~= 814563242 then
        return TIER2_FAIL
    end
    local mt = what == "object" and objectmeta or arraymeta
    if type(mt) == "table" and rawget(mt, "__newindex") ~= nil then
        return TIER2_FAIL
    end
    local sw_info = closure_info[sw]
    local sv_info = closure_info[sv]
    if not sw_info or not sv_info then return TIER2_FAIL end

    local tbl, n = {}, 0
    local pos = startpos + 1
    smt(tbl, mt)
    local used = 2
    if budget and budget <= used then return TIER2_FAIL end
    while true do
        local p, u = tier2_scanwhite(sw_info, 2, str, pos,
            nil, nil, nil, nil, nil, nil, budget)
        if p == TIER2_FAIL then return TIER2_FAIL end
        if not p then return TIER2_FAIL end
        used = used + (u or 1)
        if budget then
            budget = budget - (u or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        pos = p
        local char = HOST_SUB(str, pos, pos)
        if char == closechar then
            return tbl, pos + 1, used
        end
        local val1, np, err1, u2 = tier2_scanvalue(sv_info, 5, str, pos,
            nullval, objectmeta, arraymeta, nil, nil, nil, budget)
        if val1 == TIER2_FAIL then return TIER2_FAIL end
        used = used + (u2 or 1)
        if budget then
            budget = budget - (u2 or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        pos = np
        p, u = tier2_scanwhite(sw_info, 2, str, pos,
            nil, nil, nil, nil, nil, nil, budget)
        if p == TIER2_FAIL then return TIER2_FAIL end
        if not p then return TIER2_FAIL end
        used = used + (u or 1)
        if budget then
            budget = budget - (u or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        pos = p
        char = HOST_SUB(str, pos, pos)
        if char == ":" then
            if val1 == nil then return TIER2_FAIL end
            p, u = tier2_scanwhite(sw_info, 2, str, pos + 1,
                nil, nil, nil, nil, nil, nil, budget)
            if p == TIER2_FAIL then return TIER2_FAIL end
            if not p then return TIER2_FAIL end
            used = used + (u or 1)
            if budget then
                budget = budget - (u or 1)
                if budget <= 0 then return TIER2_FAIL end
            end
            local val2, np2, err2, u2 = tier2_scanvalue(sv_info, 5, str, p,
                nullval, objectmeta, arraymeta, nil, nil, nil, budget)
            pos = np2
            if val2 == TIER2_FAIL then return TIER2_FAIL end
            used = used + (u2 or 1)
            if budget then
                budget = budget - (u2 or 1)
                if budget <= 0 then return TIER2_FAIL end
            end
            tbl[val1] = val2
            p, u = tier2_scanwhite(sw_info, 2, str, pos,
                nil, nil, nil, nil, nil, nil, budget)
            if p == TIER2_FAIL then return TIER2_FAIL end
            if not p then return TIER2_FAIL end
            used = used + (u or 1)
            if budget then
                budget = budget - (u or 1)
                if budget <= 0 then return TIER2_FAIL end
            end
            pos = p
            char = HOST_SUB(str, pos, pos)
        else
            n = n + 1
            tbl[n] = val1
        end
        if char == "," then pos = pos + 1 end
        if budget and budget <= 0 then return TIER2_FAIL end
    end
end

tier2_scanvalue = function(fci, nargs, str, pos, nullval, objectmeta,
                           arraymeta, f, g, h, budget)
    if nargs ~= 5 or type(str) ~= "string" or
       (objectmeta ~= nil and type(objectmeta) ~= "table") or
       (arraymeta ~= nil and type(arraymeta) ~= "table") then
        return TIER2_FAIL
    end
    if pos == nil then pos = 1 end
    if type(pos) ~= "number" or pos < 1 or pos % 1 ~= 0 then
        return TIER2_FAIL
    end
    local sw = fci[5] and fci[5].v
    local strlen = fci[6] and fci[6].v
    local sub = fci[7] and fci[7].v
    local st = fci[8] and fci[8].v
    local sn = fci[9] and fci[9].v
    local find = fci[10] and fci[10].v
    local s2n = fci[11] and fci[11].v
    if strlen ~= HOST_LEN or sub ~= HOST_SUB or find ~= HOST_FIND or
       t2_sig(sw) ~= 70017293 or t2_sig(st) ~= 999289760 or
       t2_sig(sn) ~= 298130015 or t2_sig(s2n) ~= 361884822 then
        return TIER2_FAIL
    end
    local sw_info = closure_info[sw]
    local st_info = closure_info[st]
    local sn_info = closure_info[sn]
    if not sw_info or not st_info or not sn_info then return TIER2_FAIL end
    local used = 1
    local p, u = tier2_scanwhite(sw_info, 2, str, pos,
        nil, nil, nil, nil, nil, nil, budget)
    if p == TIER2_FAIL then return TIER2_FAIL end
    if not p then return TIER2_FAIL end
    used = used + (u or 1)
    if budget then
        budget = budget - (u or 1)
        if budget <= 0 then return TIER2_FAIL end
    end
    local char = HOST_SUB(str, p, p)
    if char == "{" then
        local v, np, u2 = tier2_scantable(st_info, 7, "object", "}", str, p,
            nullval, objectmeta, arraymeta, nil, budget)
        if v == TIER2_FAIL then return TIER2_FAIL end
        return v, np, nil, used + (u2 or 1)
    elseif char == "[" then
        local v, np, u2 = tier2_scantable(st_info, 7, "array", "]", str, p,
            nullval, objectmeta, arraymeta, nil, budget)
        if v == TIER2_FAIL then return TIER2_FAIL end
        return v, np, nil, used + (u2 or 1)
    elseif char == "\"" then
        local v, np, u2 = tier2_scanstring(sn_info, 2, str, p,
            nil, nil, nil, nil, nil, nil, budget)
        if v == TIER2_FAIL then return TIER2_FAIL end
        return v, np, nil, used + (u2 or 1)
    end
    local pstart, pend = find(str, "^%-?[%d%.]+[eE]?[%+%-]?%d*", p)
    if pstart then
        local number = s2n(HOST_SUB(str, pstart, pend))
        if number then
            return number, pend + 1, nil, used + 2
        end
    end
    pstart, pend = find(str, "^%a%w*", p)
    if pstart then
        local name = HOST_SUB(str, pstart, pend)
        if name == "true" then
            return true, pend + 1, nil, used + 2
        elseif name == "false" then
            return false, pend + 1, nil, used + 2
        elseif name == "null" then
            return nullval, pend + 1, nil, used + 2
        end
    end
    return TIER2_FAIL
end

-- rxi/json's decoder: parse() dispatches on the first character, and the
-- object/array loops call it directly. Like dkjson, the three functions share
-- the current budget and fall back to the original parser on any unsupported
-- form (escaped strings, invalid input, non-string keys).
local tier2_parse, tier2_parse_object, tier2_parse_array

tier2_parse_array = function(fci, nargs, str, i, e, f, g, h, j, k, budget)
    if nargs ~= 2 or type(str) ~= "string" or type(i) ~= "number" or
       i < 1 or i % 1 ~= 0 or getmetatable(str) ~= STRING_MT or
       string.sub ~= HOST_SUB then
        return TIER2_FAIL
    end
    local nc = fci[5] and fci[5].v
    local spaces = fci[6] and fci[6].v
    local parse = fci[7] and fci[7].v
    if t2_sig(nc) ~= 303294574 or t2_sig(parse) ~= 114742843 or
       type(spaces) ~= "table" or getmetatable(spaces) ~= nil then
        return TIER2_FAIL
    end
    local nc_info = closure_info[nc]
    local parse_info = closure_info[parse]
    if not nc_info or not parse_info then return TIER2_FAIL end
    local res, n = {}, 1
    i = i + 1
    local used = 1
    while true do
        local p, u = tier2_next_char(nc_info, 4, str, i, spaces, true,
            nil, nil, nil, nil, budget)
        if p == TIER2_FAIL then return TIER2_FAIL end
        used = used + (u or 1)
        if budget then
            budget = budget - (u or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        i = p
        if HOST_SUB(str, i, i) == "]" then return res, i + 1, used end
        local x, np, u2 = tier2_parse(parse_info, 2, str, i,
            nil, nil, nil, nil, nil, nil, budget)
        if x == TIER2_FAIL then return TIER2_FAIL end
        used = used + (u2 or 1)
        if budget then
            budget = budget - (u2 or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        res[n], n, i = x, n + 1, np
        p, u = tier2_next_char(nc_info, 4, str, i, spaces, true,
            nil, nil, nil, nil, budget)
        if p == TIER2_FAIL then return TIER2_FAIL end
        used = used + (u or 1)
        if budget then
            budget = budget - (u or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        i = p
        local chr = HOST_SUB(str, i, i)
        i = i + 1
        if chr == "]" then return res, i, used end
        if chr ~= "," then return TIER2_FAIL end
    end
end

tier2_parse_object = function(fci, nargs, str, i, e, f, g, h, j, k, budget)
    if nargs ~= 2 or type(str) ~= "string" or type(i) ~= "number" or
       i < 1 or i % 1 ~= 0 or getmetatable(str) ~= STRING_MT or
       string.sub ~= HOST_SUB then
        return TIER2_FAIL
    end
    local nc = fci[5] and fci[5].v
    local spaces = fci[6] and fci[6].v
    local parse = fci[8] and fci[8].v
    if t2_sig(nc) ~= 303294574 or t2_sig(parse) ~= 114742843 or
       type(spaces) ~= "table" or getmetatable(spaces) ~= nil then
        return TIER2_FAIL
    end
    local nc_info = closure_info[nc]
    local parse_info = closure_info[parse]
    if not nc_info or not parse_info then return TIER2_FAIL end
    local res = {}
    i = i + 1
    local used = 1
    while true do
        local p, u = tier2_next_char(nc_info, 4, str, i, spaces, true,
            nil, nil, nil, nil, budget)
        if p == TIER2_FAIL then return TIER2_FAIL end
        used = used + (u or 1)
        if budget then
            budget = budget - (u or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        i = p
        if HOST_SUB(str, i, i) == "}" then return res, i + 1, used end
        if HOST_SUB(str, i, i) ~= "\"" then return TIER2_FAIL end
        local key, np, u2 = tier2_parse(parse_info, 2, str, i,
            nil, nil, nil, nil, nil, nil, budget)
        if key == TIER2_FAIL or key == nil then return TIER2_FAIL end
        used = used + (u2 or 1)
        if budget then
            budget = budget - (u2 or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        i = np
        p, u = tier2_next_char(nc_info, 4, str, i, spaces, true,
            nil, nil, nil, nil, budget)
        if p == TIER2_FAIL then return TIER2_FAIL end
        used = used + (u or 1)
        if budget then
            budget = budget - (u or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        i = p
        if HOST_SUB(str, i, i) ~= ":" then return TIER2_FAIL end
        p, u = tier2_next_char(nc_info, 4, str, i + 1, spaces, true,
            nil, nil, nil, nil, budget)
        if p == TIER2_FAIL then return TIER2_FAIL end
        used = used + (u or 1)
        if budget then
            budget = budget - (u or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        local val, np2, u3 = tier2_parse(parse_info, 2, str, p,
            nil, nil, nil, nil, nil, nil, budget)
        if val == TIER2_FAIL then return TIER2_FAIL end
        used = used + (u3 or 1)
        if budget then
            budget = budget - (u3 or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        res[key] = val
        i = np2
        p, u = tier2_next_char(nc_info, 4, str, i, spaces, true,
            nil, nil, nil, nil, budget)
        if p == TIER2_FAIL then return TIER2_FAIL end
        used = used + (u or 1)
        if budget then
            budget = budget - (u or 1)
            if budget <= 0 then return TIER2_FAIL end
        end
        i = p
        local chr = HOST_SUB(str, i, i)
        i = i + 1
        if chr == "}" then return res, i, used end
        if chr ~= "," then return TIER2_FAIL end
    end
end

tier2_parse = function(fci, nargs, str, i, e, f, g, h, j, k, budget)
    if nargs ~= 2 or type(str) ~= "string" or type(i) ~= "number" or
       i < 1 or i % 1 ~= 0 or getmetatable(str) ~= STRING_MT or
       string.sub ~= HOST_SUB then
        return TIER2_FAIL
    end
    local map = fci[5] and fci[5].v
    if type(map) ~= "table" or getmetatable(map) ~= nil then
        return TIER2_FAIL
    end
    local f = map[HOST_SUB(str, i, i)]
    if type(f) ~= "function" then return TIER2_FAIL end
    local ci = closure_info[f]
    if not ci then return TIER2_FAIL end
    local sig = proto_sig(ci[1])
    if sig == 778785505 then
        return tier2_parse_string(ci, 2, str, i, nil, nil, nil, nil,
            nil, nil, budget)
    elseif sig == 864310812 then
        return tier2_parse_number(ci, 2, str, i, nil, nil, nil, nil,
            nil, nil, budget)
    elseif sig == 274277465 then
        return tier2_parse_literal(ci, 2, str, i, nil, nil, nil, nil,
            nil, nil, budget)
    elseif sig == 11647502 then
        return tier2_parse_array(ci, 2, str, i, nil, nil, nil, nil,
            nil, nil, budget)
    elseif sig == 720564321 then
        return tier2_parse_object(ci, 2, str, i, nil, nil, nil, nil,
            nil, nil, budget)
    end
    return TIER2_FAIL
end

-- rxi/json's encoder: encode() dispatches on type and encode_table() walks
-- arrays/objects. The pair is mutually recursive and passes the budget down.
-- The shared `stack` table is restored on every failure so the original
-- encoder never sees a partially marked table.
local tier2_encode, tier2_encode_table

tier2_encode_table = function(fci, nargs, val, stack, c, d, e, f, g, h, budget)
    if nargs ~= 2 or type(val) ~= "table" then return TIER2_FAIL end
    if stack == nil then stack = {} end
    if type(stack) ~= "table" or getmetatable(stack) ~= nil then
        return TIER2_FAIL
    end
    local encode = fci[5] and fci[5].v
    local env = fci[2]
    if t2_sig(encode) ~= 747579844 or type(env) ~= "table" or
       rawget(env, "rawget") ~= rawget or rawget(env, "next") ~= next or
       rawget(env, "pairs") ~= pairs or rawget(env, "ipairs") ~= ipairs or
       rawget(env, "type") ~= TYPE or rawget(env, "table") ~= table or
       table.insert ~= HOST_TABLE_INSERT or
       table.concat ~= HOST_CONCAT then
        return TIER2_FAIL
    end
    local encode_info = closure_info[encode]
    if not encode_info then return TIER2_FAIL end
    if stack[val] then return TIER2_FAIL end
    stack[val] = true
    local used = 2
    local res = {}
    if rawget(val, 1) ~= nil or next(val) == nil then
        local n = 0
        for k in pairs(val) do
            if type(k) ~= "number" then
                stack[val] = nil
                return TIER2_FAIL
            end
            n = n + 1
        end
        if n ~= #val then
            stack[val] = nil
            return TIER2_FAIL
        end
        for _, item in ipairs(val) do
            local s, u = tier2_encode(encode_info, 2, item, stack,
                nil, nil, nil, nil, nil, nil, budget)
            if s == TIER2_FAIL then
                stack[val] = nil
                return TIER2_FAIL
            end
            used = used + (u or 1)
            if budget then
                budget = budget - (u or 1)
                if budget <= 0 then
                    stack[val] = nil
                    return TIER2_FAIL
                end
            end
            HOST_TABLE_INSERT(res, s)
        end
        stack[val] = nil
        return "[" .. HOST_CONCAT(res, ",") .. "]", used
    end
    for k, item in pairs(val) do
        if type(k) ~= "string" then
            stack[val] = nil
            return TIER2_FAIL
        end
        local ks, u1 = tier2_encode(encode_info, 2, k, stack,
            nil, nil, nil, nil, nil, nil, budget)
        if ks == TIER2_FAIL then
            stack[val] = nil
            return TIER2_FAIL
        end
        used = used + (u1 or 1)
        if budget then
            budget = budget - (u1 or 1)
            if budget <= 0 then
                stack[val] = nil
                return TIER2_FAIL
            end
        end
        local vs, u2 = tier2_encode(encode_info, 2, item, stack,
            nil, nil, nil, nil, nil, nil, budget)
        if vs == TIER2_FAIL then
            stack[val] = nil
            return TIER2_FAIL
        end
        used = used + (u2 or 1)
        if budget then
            budget = budget - (u2 or 1)
            if budget <= 0 then
                stack[val] = nil
                return TIER2_FAIL
            end
        end
        HOST_TABLE_INSERT(res, ks .. ":" .. vs)
    end
    stack[val] = nil
    return "{" .. HOST_CONCAT(res, ",") .. "}", used
end

tier2_encode = function(fci, nargs, val, stack, c, d, e, f, g, h, budget)
    if nargs ~= 2 then return TIER2_FAIL end
    local map = fci[5] and fci[5].v
    local env = fci[2]
    if type(map) ~= "table" or getmetatable(map) ~= nil or
       type(env) ~= "table" or rawget(env, "type") ~= TYPE or
       rawget(env, "tostring") ~= TOSTRING then
        return TIER2_FAIL
    end
    local t = type(val)
    local f = map[t]
    if type(f) ~= "function" then return TIER2_FAIL end
    if t == "nil" then return "null", 2 end
    if t == "boolean" then
        if f ~= tostring then return TIER2_FAIL end
        return tostring(val), 2
    end
    local ci = closure_info[f]
    if not ci then return TIER2_FAIL end
    local sig = proto_sig(ci[1])
    if sig == 205549397 then
        return tier2_encode_table(ci, 2, val, stack,
            nil, nil, nil, nil, nil, nil, budget)
    elseif sig == 667504872 then
        return tier2_encode_string(ci, 1, val,
            nil, nil, nil, nil, nil, nil, nil, budget)
    elseif sig == 685745728 then
        return tier2_encode_number(ci, 1, val,
            nil, nil, nil, nil, nil, nil, nil, budget)
    end
    return TIER2_FAIL
end

-- dkjson's public json.encode(value) fast path for plain data. It never
-- touches the guest state/buffer: it builds a local string and returns it, or
-- fails closed for metatables, cycles, custom encoders and non-string keys.
local function tier2_dkjson_encode(fci, nargs, value, state, c, d, e, f, g,
                                     h, budget)
    if (nargs ~= 1 and nargs ~= 2) or state ~= nil then
        return TIER2_FAIL
    end
    local upd = fci[5] and fci[5].v
    local encode2 = fci[6] and fci[6].v
    local concat = fci[8] and fci[8].v
    if type(upd) ~= "function" or concat ~= HOST_CONCAT or
       t2_sig(encode2) ~= 262433219 then
        return TIER2_FAIL
    end
    local e2 = closure_info[encode2]
    if not e2 or not e2[5] or not e2[6] or not e2[9] or not e2[10] or
       not e2[11] or not e2[12] or not e2[15] then
        return TIER2_FAIL
    end
    local num2str = e2[10] and e2[10].v
    local quote = e2[11] and e2[11].v
    local isarr = e2[12] and e2[12].v
    if e2[5].v ~= TYPE or e2[6].v ~= getmetatable or
       e2[9].v ~= HOST_HUGE or e2[15].v ~= HOST_PAIRS or
       t2_sig(num2str) ~= 171039699 or t2_sig(quote) ~= 331094061 or
       t2_sig(isarr) ~= 924395646 then
        return TIER2_FAIL
    end
    local isarr_info = closure_info[isarr]
    if not isarr_info then return TIER2_FAIL end
    if budget and budget <= 8 then return TIER2_FAIL end
    upd()
    local seen = {}
    local ser
    ser = function(v)
        local tv = type(v)
        if tv == "nil" then return "null" end
        if tv == "boolean" then return v and "true" or "false" end
        if tv == "number" then
            if v ~= v or v >= HOST_HUGE or -v >= HOST_HUGE then
                return "null"
            end
            return num2str(v)
        end
        if tv == "string" then return quote(v) end
        if tv ~= "table" then return TIER2_FAIL end
        if getmetatable(v) ~= nil or seen[v] then return TIER2_FAIL end
        seen[v] = true
        local a, max = tier2_isarray(isarr_info, 1, v,
            nil, nil, nil, nil, nil, nil, nil, budget)
        if a == TIER2_FAIL then
            seen[v] = nil
            return TIER2_FAIL
        end
        local parts, n = {}, 0
        if a then
            for i = 1, max do
                local s = ser(v[i])
                if s == TIER2_FAIL then
                    seen[v] = nil
                    return TIER2_FAIL
                end
                n = n + 1
                parts[n] = s
            end
            seen[v] = nil
            return "[" .. HOST_CONCAT(parts, ",") .. "]"
        end
        for k, item in pairs(v) do
            if type(k) ~= "string" then
                seen[v] = nil
                return TIER2_FAIL
            end
            local ks = quote(k)
            local s = ser(item)
            if ks == TIER2_FAIL or s == TIER2_FAIL then
                seen[v] = nil
                return TIER2_FAIL
            end
            n = n + 1
            parts[n] = ks .. ":" .. s
        end
        seen[v] = nil
        return "{" .. HOST_CONCAT(parts, ",") .. "}"
    end
    local out = ser(value)
    if out == TIER2_FAIL then return TIER2_FAIL end
    return out, 1 + #out
end

tier2_inspect_table = function(fci, self, v, budget)
    local ty = fci[5] and fci[5].v
    local puts = fci[6] and fci[6].v
    local smart = fci[7] and fci[7].v
    local esc = fci[8] and fci[8].v
    local tostr = fci[9] and fci[9].v
    local insp = fci[10] and fci[10].v
    local getk = fci[12] and fci[12].v
    local tabify = fci[13] and fci[13].v
    local isid = fci[14] and fci[14].v
    local env = fci[2]
    if ty ~= TYPE or tostr ~= TOSTRING or type(smart) ~= "function" or
       type(esc) ~= "function" or type(insp) ~= "table" or
       t2_sig(puts) ~= 403835212 or t2_sig(getk) ~= 832126952 or
       t2_sig(tabify) ~= 273290235 or t2_sig(isid) ~= 125931352 or
       string.rep ~= HOST_REP or type(env) ~= "table" or
       rawget(env, "next") ~= next or
       rawget(env, "getmetatable") ~= getmetatable then
        return TIER2_FAIL
    end
    local buf, ids = self.buf, self.ids
    local cycles, depth, level = self.cycles, self.depth, self.level
    local nl, ind = self.newline, self.indent
    if type(buf) ~= "table" or getmetatable(buf) ~= nil or
       type(buf.n) ~= "number" or type(ids) ~= "table" or
       getmetatable(ids) ~= nil or type(cycles) ~= "table" or
       getmetatable(cycles) ~= nil or type(depth) ~= "number" or
       type(level) ~= "number" or type(nl) ~= "string" or
       type(ind) ~= "string" or t2_sig(self.putValue) ~= 263396295 then
        return TIER2_FAIL
    end
    local getk_info = closure_info[getk]
    local isid_info = closure_info[isid]
    if not getk_info or not isid_info or not isid_info[5] or
       not isid_info[6] or isid_info[5].v ~= TYPE or
       type(isid_info[6].v) ~= "table" or
       getmetatable(isid_info[6].v) ~= nil or
       string.match ~= HOST_MATCH then
        return TIER2_FAIL
    end
    local KEY, META = insp.KEY, insp.METATABLE

    local function valid(x, lvl, seen)
        local tx = type(x)
        if tx == "nil" or tx == "boolean" or tx == "number" or
           tx == "string" then
            return true
        end
        if tx ~= "table" then return false end
        if x == KEY or x == META then return false end
        if ids[x] ~= nil or (cycles[x] and cycles[x] > 1) then
            return false
        end
        if seen[x] then return false end
        if lvl >= depth then return true end
        seen[x] = true
        for k, val in next, x, nil do
            if not valid(k, lvl + 1, seen) or
               not valid(val, lvl + 1, seen) then
                seen[x] = nil
                return false
            end
        end
        local mt = getmetatable(x)
        if mt ~= nil then
            if type(mt) ~= "table" or not valid(mt, lvl + 1, seen) then
                seen[x] = nil
                return false
            end
        end
        seen[x] = nil
        return true
    end

    if not valid(v, level, {}) then return TIER2_FAIL end

    local used = 0
    local function out(s)
        used = used + 1
        local n = buf.n + 1
        buf.n = n
        buf[n] = s
    end
    local function tab()
        out(nl .. HOST_REP(ind, self.level))
    end
    local render
    local function render_table(t)
        if self.level >= depth then
            out("{...}")
            return
        end
        local keys, keysLen, seqLen = tier2_get_keys(getk_info, 1, t,
            nil, nil, nil, nil, nil, nil, nil, nil)
        if keys == TIER2_FAIL then
            -- Guards were checked above and the budget is nil, so this is
            -- only reachable for a malformed prototype; keep the output
            -- consistent rather than falling back after partial writes.
            error("tier2 inspect getKeys failed", 0)
        end
        out("{")
        self.level = self.level + 1
        local total = seqLen + keysLen
        for i = 1, total do
            if i > 1 then out(",") end
            if i <= seqLen then
                out(" ")
                render(t[i])
            else
                local k = keys[i - seqLen]
                tab()
                local ok = tier2_is_identifier(isid_info, 1, k,
                    nil, nil, nil, nil, nil, nil, nil, nil)
                if ok == TIER2_FAIL then
                    error("tier2 inspect isIdentifier failed", 0)
                end
                if ok then
                    out(k)
                else
                    out("[")
                    render(k)
                    out("]")
                end
                out(" = ")
                render(t[k])
            end
        end
        local mt = getmetatable(t)
        if type(mt) == "table" then
            if total > 0 then out(",") end
            tab()
            out("<metatable> = ")
            render(mt)
        end
        self.level = self.level - 1
        if keysLen > 0 or type(mt) == "table" then
            tab()
        elseif seqLen > 0 then
            out(" ")
        end
        out("}")
    end
    render = function(x)
        local tx = type(x)
        if tx == "string" then
            if not HOST_FIND(x, '["\\%c]') then
                out('"' .. x .. '"')
            else
                out(smart(esc(x)))
            end
        elseif tx == "number" or tx == "boolean" or tx == "nil" then
            out(tostr(x))
        else
            render_table(x)
        end
    end
    render_table(v)
    return nil, used
end

-- dkjson's quotestring and num2str. Both take a fast path for ordinary
-- strings/numbers and fall back to the original for escapes, UTF-8 quirks and
-- locale filters.
local function tier2_quotestring(fci, nargs, value, b, c, d, e, f, g, h,
                                  budget)
    if nargs ~= 1 or type(value) ~= "string" or
       getmetatable(value) ~= STRING_MT or
       t2_sig(fci[5] and fci[5].v) ~= 106514957 or
       type(fci[6] and fci[6].v) ~= "function" or
       (fci[7] and fci[7].v) ~= HOST_FIND then
        return TIER2_FAIL
    end
    if HOST_FIND(value, "[%z\1-\31\"\\\127]") or
       HOST_FIND(value, "[\194\216\220\225\226\239]") then
        return TIER2_FAIL
    end
    if budget and budget <= 2 then return TIER2_FAIL end
    return "\"" .. value .. "\"", 2
end

local function tier2_num2str(fci, nargs, num, b, c, d, e, f, g, h, budget)
    if nargs ~= 1 or type(num) ~= "number" then return TIER2_FAIL end
    local rep = fci[5] and fci[5].v
    local fs = fci[6] and fci[6].v
    local tostr = fci[7] and fci[7].v
    local filter = fci[8] and fci[8].v
    local point = fci[9] and fci[9].v
    if t2_sig(rep) ~= 507403787 or t2_sig(fs) ~= 106514957 or
       tostr ~= TOSTRING or type(filter) ~= "string" or
       type(point) ~= "string" then
        return TIER2_FAIL
    end
    local s = TOSTRING(num)
    if HOST_FIND(s, filter) then s = HOST_GSUB(s, filter, "") end
    local i, j = HOST_FIND(s, point, 1, true)
    if i then
        s = HOST_SUB(s, 1, i - 1) .. "." .. HOST_SUB(s, j + 1, -1)
    end
    if budget and budget <= 6 then return TIER2_FAIL end
    return s, 6
end

local TIER2_TEMPLATES = {
    [303294574] = { fn = tier2_next_char, nres = 1 },
    [70017293] = { fn = tier2_scanwhite, nres = 1 },
    [778785505] = { fn = tier2_parse_string, nres = 2 },
    [298130015] = { fn = tier2_scanstring, nres = 2 },
    [569947755] = { fn = tier2_islower, nres = 1 },
    [929192416] = { fn = tier2_value, nres = 1 },
    [985524872] = { fn = tier2_z, nres = 1 },
    [730607710] = { fn = tier2_transform, nres = 4 },
    [263396295] = { fn = tier2_putvalue, nres = 1 },
    [633182194] = { fn = tier2_getid, nres = 1 },
    [570567052] = { fn = tier2_isupper, nres = 1 },
    [616294204] = { fn = tier2_swapcase, nres = 1 },
    [403835212] = { fn = tier2_puts, nres = 0 },
    [90988825] = { fn = tier2_is_sequence_key, nres = 1 },
    [125931352] = { fn = tier2_is_identifier, nres = 1 },
    [786678532] = { fn = tier2_sort_keys, nres = 1 },
    [601486787] = { fn = tier2_rawpairs, nres = 3 },
    [273290235] = { fn = tier2_tabify, nres = 0 },
    [832126952] = { fn = tier2_get_keys, nres = 3 },
    [924395646] = { fn = tier2_isarray, nres = 2 },
    [106514957] = { fn = tier2_fsub, nres = 1 },
    [507403787] = { fn = tier2_replace, nres = 1 },
    [864310812] = { fn = tier2_parse_number, nres = 2 },
    [274277465] = { fn = tier2_parse_literal, nres = 2 },
    [685745728] = { fn = tier2_encode_number, nres = 1 },
    [667504872] = { fn = tier2_encode_string, nres = 1 },
    [886074338] = { fn = tier2_count_cycles, nres = 0 },
    [814563242] = { fn = tier2_scanvalue, nres = 3 },
    [999289760] = { fn = tier2_scantable, nres = 2 },
    [114742843] = { fn = tier2_parse, nres = 2 },
    [11647502] = { fn = tier2_parse_array, nres = 2 },
    [720564321] = { fn = tier2_parse_object, nres = 2 },
    [747579844] = { fn = tier2_encode, nres = 1 },
    [205549397] = { fn = tier2_encode_table, nres = 1 },
    [488374096] = { fn = tier2_dkjson_encode, nres = 1 },
    [331094061] = { fn = tier2_quotestring, nres = 1 },
    [171039699] = { fn = tier2_num2str, nres = 1 },
}

local function hybrid_match(cp)
    if cp.isvararg then return false end
    return TIER2_TEMPLATES[proto_sig(cp)] or false
end

local function tier2_try(cp, fci, nargs, nres, a, b, c, d, e, f, g, h,
                         budget)
    local t2 = cp.tier2
    if t2 == nil then
        -- Resolve the template once, even in auto mode: a miss is cached as
        -- `false`, so the call site stops paying the lookup after the first
        -- call. A match keeps its hotness counter and activates only after
        -- TIER2_HOT calls.
        t2 = hybrid_match(cp)
        cp.tier2 = t2
        if t2 then tier2_promoted = tier2_promoted + 1 end
    end
    if not t2 then return false end
    if tier2_auto then
        local hot = cp.hot or 0
        if hot < TIER2_HOT then
            cp.hot = hot + 1
            return false
        end
    end
    if nres ~= t2.nres and nres ~= 0 and nres ~= -1 then return false end
    if t2.nres == 4 then
        local r1, r2, r3, r4, used = t2.fn(fci, nargs, a, b, c, d, e, f,
            g, h, budget)
        if r1 == TIER2_FAIL then
            tier2_misses = tier2_misses + 1
            return false
        end
        tier2_hits = tier2_hits + 1
        return true, r1, r2, r3, r4, used
    elseif t2.nres == 3 then
        local r1, r2, r3, used = t2.fn(fci, nargs, a, b, c, d, e, f, g,
            h, budget)
        if r1 == TIER2_FAIL then
            tier2_misses = tier2_misses + 1
            return false
        end
        tier2_hits = tier2_hits + 1
        return true, r1, r2, r3, nil, used
    elseif t2.nres == 2 then
        local r1, r2, used = t2.fn(fci, nargs, a, b, c, d, e, f, g, h,
            budget)
        if r1 == TIER2_FAIL then
            tier2_misses = tier2_misses + 1
            return false
        end
        tier2_hits = tier2_hits + 1
        return true, r1, r2, nil, nil, used
    end
    local r, used = t2.fn(fci, nargs, a, b, c, d, e, f, g, h, budget)
    if r == TIER2_FAIL then
        tier2_misses = tier2_misses + 1
        return false
    end
    tier2_hits = tier2_hits + 1
    return true, r, nil, nil, nil, used
end

-- Special host functions intercepted in CALLD (getfenv, setfenv, error,
-- pcall, xpcall, select). Checked with a single table lookup so ordinary C
-- calls (math.*, string.*, next, ...) skip the six-way branch chain.
local special_native = {}
if getfenv then special_native[getfenv] = 1 end
if setfenv then special_native[setfenv] = 2 end
if error then special_native[error] = 3 end
if pcall then special_native[pcall] = 4 end
if xpcall then special_native[xpcall] = 5 end
if select then special_native[select] = 6 end


-- The host's own global table. Guest `getfenv(0)` must not expose it, but a
-- coroutine whose environment was replaced by debug.setfenv(co, t) is allowed
-- to report that thread-local table.
local host_globals = getfenv and getfenv(0) or nil

-- Reusable records for host -> guest callbacks (table.sort comparators,
-- metamethods, gsub callbacks). Run_closure allocates a trace table, a value
-- stack, a frame list, a frame free list and a root frame on every entry; a
-- callback that runs once per element would otherwise allocate them hundreds
-- of thousands of times.
--
-- They are kept together in one context record: taking five separate pools
-- cost ~190 ns per callback (ten table operations and ten function calls),
-- while one context with the tables pre-attached costs two pool operations
-- plus four field reads. Measured: a host -> guest entry of an empty function
-- went from 500 ns to 345 ns, sort_records -21%.
-- Compile cache: default-on, bounded LRU (see custom_loadstring). Shared
-- prototypes never share environments; every hit builds a fresh closure.
local proto_cache = { order = {} }
local cache_hits = 0
local PROTO_CACHE_MAX = 64

local pool_ctx = {}
local function new_ctx()
    return { __S = {}, __frames = {}, __free = {}, __cur = {} }
end
-- Trace tables for protected calls: `pcall(guest)` used to allocate one per
-- call, which is pure GC pressure in a loop.
local pool_tr = {}
local function pool_put(pool, t)
    if #pool < 32 then pool[#pool + 1] = t end
end

-- Default execution policy. All limits can be overridden per chunk through
-- the optional third argument to custom_loadstring.
local DEFAULT_LIMITS = {
    maxSourceBytes = 4 * 1024 * 1024,
    maxCodeSlots = 8 * 1024 * 1024,
    maxInstructions = 50 * 1000 * 1000,
    maxCallDepth = 10000,
    maxStack = 1000000,
    maxArgs = 1000,
    maxReturns = 1000,
}

-- Fused ("super") opcodes produced by the post-compile peephole pass.
-- All are >= 52; normal opcodes remain 1..51.
local FOP = {
    MOVLOCAL = 52,
    MOVLOCAL_NOP = 53,
    MOVLOCAL_CELL = 54,
    SETLOCAL_K = 55,
    SETLOCAL_INDEX = 56,
    SETLOCAL_FIELD = 57,

    ADD_RR = 58, ADD_RK = 59,
    SUB_RR = 60, SUB_RK = 61,
    MUL_RR = 62, MUL_RK = 63,
    DIV_RR = 64, DIV_RK = 65,
    MOD_RR = 66, MOD_RK = 67,
    POW_RR = 68, POW_RK = 69,

    EQ_RR = 70, EQ_RK = 71,
    NE_RR = 72, NE_RK = 73,
    LT_RR = 74, LT_RK = 75,
    LE_RR = 76, LE_RK = 77,
    GT_RR = 78, GT_RK = 79,
    GE_RR = 80, GE_RK = 81,

    EQ_K = 82, NE_K = 83, LT_K = 84, LE_K = 85, GT_K = 86, GE_K = 87,
    INDEX_RR = 88, INDEX_RK = 89, FIELD_R = 90,

    SETINDEX_RR = 91, SETINDEX_RK = 92,
    SETFIELD_RV = 93, SETFIELD_RK = 94,

    -- 95-101 were folded into ASSIGN_RR/RK/INDEX (154-156).

    JMPF_LOCAL = 102, JMPNIL_LOCAL = 103,

    -- 104-109 and 120-131 were folded into JMPF_CMP_* (151-153).

    FORLOOP_MOD_ADD_MUL_RK = 109,
    FORLOOP_MOV = 110, FORLOOP_CELL = 111,
    FORLOOP_ADD_RR = 112, FORLOOP_ADD_RK = 113,
    FORLOOP_ADD_INDEX = 114,
    FORLOOP_SETINDEX_RR = 115, FORLOOP_SETINDEX_RK = 116,
    FORLOOP_SUB_RR = 117, FORLOOP_SUB_RK = 118,
    -- Numeric-for body that is not a single fused op: an upvalue-indexed
    -- add/write, or a local/upvalue-table append. The body stays in place so
    -- a runtime type/metatable fallback can re-enter it.
    FORLOOP_FAST = 120,
    JMPF_MOD_EQ_K = 119,

    TFOR_2 = 132,
    TFOR_1 = 133,
    NEWTABLE_LOCAL = 134,
    SETLIST_R = 135,
    SETLIST_K = 136,
    SETLIST_ADD_RK = 137,
    NEWTABLE_FIELD_R = 138,
    NEWTABLE_FIELDS2 = 131,
    NEWTABLE_FIELD_K = 139,
    NEWTABLE_SETINDEX_R = 140,
    NEWTABLE_LIST3_ADD_RK = 141,
    JMPF_MOD_RR_EQ_K = 142,
    ADD_ASSIGN_BINOP_RR = 143,
    SETLOCAL_BOOL = 144,
    FORLOOP_MOD_RR_EQ_K = 145,
    FORLOOP_NEWTABLE_SETINDEX_R = 146,

    TESTF_CMP_RR = 147, TESTF_CMP_RK = 148,
    TESTT_CMP_RR = 149, TESTT_CMP_RK = 150,
    JMPF_CMP_RR = 151, JMPF_CMP_RK = 152, JMPF_CMP_K = 153,

    -- Compound assignment collapsed to one opcode per shape; the arithmetic
    -- operator travels in the dead slot at C[pc + 4] as the base opcode
    -- number (ADD=13 .. CONCAT=19).
    ASSIGN_RR = 154, ASSIGN_RK = 155, ASSIGN_INDEX = 156,

    -- `a, b = b, a`
    SWAP = 157,

    -- `x = (x + y) % k`, e.g. s = (s + i) % 7
    ASSIGN_MOD_ADD_RK = 158,

    -- `t[x % k] = v`
    SETINDEX_MOD_RK = 159,

    -- `local cell = { v = x }; local f = function() ... end`
    CLOSURE_CELL = 160,

    -- `t[cell.v] = function() ... end` (closure over a boxed loop variable)
    SETINDEX_CLOSURE_CELL = 161,

    -- `for ... do s = s <op> operand end` for ops other than + and -.
    -- The arithmetic kind is stored in the dead slot C[body + 16].
    FORLOOP_ASSIGN_RR = 162, FORLOOP_ASSIGN_RK = 163,

    -- Left-to-right arithmetic chains: `k <op> a`, `<stack> <op> a`, `<stack> <op> k`.
    -- The arithmetic kind (13..19) is stored in the dead slot C[pc + 4].
    PUSH_OP_RK = 164, PUSH_OP_RS = 165, PUSH_OP_KS = 166,

    -- `dest = a <op> b` where the destination is not the left operand.
    -- The arithmetic kind (13..19) is stored in the dead slot C[pc + 4].
    ASSIGN_TO_RR = 167, ASSIGN_TO_RK = 168,

    JMPT_CMP_RR_LT = 169, JMPT_CMP_RR_LE = 170,
    JMPT_CMP_RR_GT = 171, JMPT_CMP_RR_GE = 172,
    JMPT_CMP_RR_EQ = 173, JMPT_CMP_RR_NE = 174,
    JMPT_CMP_RK_LT = 175, JMPT_CMP_RK_LE = 176,
    JMPT_CMP_RK_GT = 177, JMPT_CMP_RK_GE = 178,
    JMPT_CMP_RK_EQ = 179, JMPT_CMP_RK_NE = 180,

    CALL_U_RR2 = 181, CALL_U_RR1 = 182,
    CALL_R_RR2 = 183, CALL_R_RR1 = 184,
    CALL_METHOD_RR1 = 121,
    -- Three register arguments through a local, upvalue or global callee,
    -- and a method call with two register arguments.
    CALL_X_RRN = 122, CALL_METHOD_RR2 = 123,
    -- Two adjacent local pushes in one dispatch (late pass).
    PUSH_LOCALS2 = 124,
    -- `t[x + upvalue]` / `t[upvalue + x]` where the table is already on the
    -- expression stack (the common `board:sub(i + 1, ...)` index shape).
    INDEX_ADD_UV = 125,
    -- `x + upvalue` / `upvalue + x` pushed as one value.
    PUSH_ADD_UV = 126,
    -- The same sum stored straight into a local.
    ASSIGN_RUV = 127,
    -- `t[i] = t[i] <op> a * u[i]`: parallel-array update.
    INDEX_FMA = 128,
    -- `f(...)` with a guest callee: pass the caller's vararg table straight
    -- into the callee frame instead of expanding it onto the stack.
    CALL_OPEN = 129,

    -- `{v, v + k1, v + k2}` built directly into an existing local.
    NEWTABLE_LIST3_RK = 185,
    -- `t[i], t[j] = t[j], t[i]`.
    SWAP_INDEX = 186,

    ADD_RR_ADD_K = 187, MUL_DIV_K = 188,
    ADD_R_ADD_K = 189, DIV_RET = 190,
    -- `env.name.field` pushed as one value (for `math.sqrt`, `string.sub`, ...).
    GETGLOBAL_FIELD = 191,
    -- `PUSH_OP_RS` immediately followed by `ADD`.
    PUSH_OP_RS_ADD = 192,

    -- Generic form: operands are encoded as +reg or -upvalue.
    SETINDEX_MUL3 = 193,
    -- `t[k] = t[k] +/- a * t[k2]`; a is +reg/-upvalue, k2 is +reg/-const.
    SETINDEX_MUL2 = 194,
    -- Numeric for whose body is `t[i] = true` (sieve).
    FORLOOP_SETTRUE = 195,
    -- dest = k * a * b + c (mandelbrot inner loop).
    ASSIGN_MUL3_ADD = 196,
    -- Nil A registers starting at operand 1. Used to drop dead locals so the
    -- host GC cannot see them as roots (the register file outlives a scope).
    CLEARREG = 197,

    -- `t[a + k]` and `dest = c + b * a` on the expression stack.
    INDEX_ADD_RK = 198, MUL_ADD_SETLOCAL = 199,
    -- Indexed comparison followed by JMPF: `t[k] <op> v` / `t[k] <op> k2`.
    INDEX_CMP_JMPF = 200,
    -- `dest = (a - b) + c` (mandelbrot's zr update).
    ASSIGN_SUB_ADD = 201,
    -- `(a + b) <op> k` followed by JMPF, and `t[a][b]`.
    ADD_JMPF_K = 202, INDEX_INDEX_RR = 203,
    -- `dest = c + b * a` immediately followed by the numeric-for back-edge.
    MUL_ADD_SETLOCAL_FORLOOP = 204,
    -- `v[j + k]` pushed immediately before a two-argument upvalue call.
    INDEX_ADD_RK_CALL_U_RR2 = 205,
    -- `acc = acc + v * (a / b)` at the end of a numeric for.
    DIV_MUL_ADD_SETLOCAL_FORLOOP = 206,
    -- `k / x` with the constant folded out of the inlined stack.
    DIV_K = 207,
    DIV_K_MUL_ADD_SETLOCAL_FORLOOP = 208,
    -- `s = (s + i * c) % k`: dest, src, kmod, kmul.
    ASSIGN_MOD_ADD_MUL_RK = 209,
    -- `dest = src * src + k`.
    SETLOCAL_MUL_ADD_K = 210,
    -- `dest = dest + num / (k + den)`: dest, num, den, kadd.
    ASSIGN_ADD_DIV_KPLUS = 211,
    -- Concatenate A stack values at once (A >= 3).
    CONCAT_N = 212,
    -- `t[#t + 1] = <stack value>`.
    APPEND = 213,
    -- `t[k] = t[k] +/- a * b`: t, k, a, b, kind.
    SETINDEX_ADD_MUL_RRR = 214,
    -- `t[i], t[i+1], t[i+2] = k1, k2, k3` (list constructor).
    SETLIST3_K = 215,
    -- `local t = {k1, k2, k3}`.
    NEWTABLE_LIST3_K = 216,
    -- `dest = dest + t[k .. idx]`.
    ASSIGN_ADD_INDEX_CONCAT = 217,
    -- `t[k .. idx] = v`.
    SETINDEX_CONCAT_R = 218,
    -- `dest1 = src1 * src1; dest2 = src2 * src2` and `while t[i] <op> v do i = i +/- k end`.
    SQUARE_PAIR = 219, WHILE_INDEX_CMP_STEP = 220,
    -- `x = x + k; y = y + x` (the common while/repeat body).
    ASSIGN_RK_THEN_RR = 221,
    -- `env.g.field(arg)` and `env.g.field(arg1, arg2)` (1 result).
    CALL_GF_1 = 222, CALL_GF_2 = 223,
    -- `zi = k * zr * zi + ci; zr = zr2 - zi2 + cr` (mandelbrot inner update).
    MANDEL_STEP = 224,
    -- `t[a], t[b] = t[b], t[a]; a = a + k1; b = b - k2` (fannkuch/quicksort).
    SWAP_INDEX_STEP = 225,
    -- `t[k].field` read, `s = s + t[k].field`, 3-argument global-field call,
    -- a global-field call whose argument is already on the stack, a `~= nil`
    -- branch, and direct global-function calls with 1-2 register arguments.
    INDEX_FIELD = 226, ASSIGN_INDEX_FIELD = 227,
    CALL_GF_3 = 228, CALL_GF_S1 = 229,
    JMPNNIL_LOCAL = 230,
    CALL_G_RR1 = 231, CALL_G_RR2 = 232,
    -- `f(<a op b>)` where `f` is an upvalue: the argument's arithmetic is
    -- folded into the call (the recursive `fib` shape).
    CALL_UV_S1 = 233,
    -- `return f(a, b, c)` for an upvalue `f`: the whole tail call, including
    -- the frame switch, in one dispatch.
    TAIL_CALL_UV3 = 234,
    -- `acc = acc + t1[k] * t2[k][j]` plus the numeric-for step (matmul inner
    -- loop), with the intermediate values kept in handler locals.
    ACC_MUL_INDEX2_FORLOOP = 235,
    -- `acc = acc + t1[i][k] * t2[k][j]`, the two-level-index form of the same
    -- inner loop, plus the numeric-for step.
    ACC_INDEX2_INDEX2_FORLOOP = 236,
    -- The nbody distance kernel: three coordinate differences, their squares
    -- and the sum, in one dispatch.
    NBODY_DIST2 = 237,
    -- The nbody velocity update: `v[i] += d * inv` and `v[j] -= d * inv` for
    -- the x, y and z axes, in one dispatch.
    NBODY_UPDATE6 = 238,
    -- `A and B` as one branch: two comparisons with short-circuit, jumping to
    -- the body only when both hold. Kind/length live in the dead slots.
    JMPF_AND2 = 239,
    -- Indexed-store target plumbing: `GETLOCAL t; MOVLOCAL kt,k; SETLOCAL bt`
    -- and `GETLOCAL v; CLEARREG; SETINDEX bt,kt`. Split from the value
    -- expression, so they cover table constructors, calls and arithmetic
    -- alike.
    INDEX_TARGET_PREP = 240,
    INDEX_STORE = 241,
    -- `target = target <op> t[constant]`.
    ASSIGN_INDEX_K = 242,
    -- `GETLOCAL r; CLEARREG; SETLOCAL r`: clear a scope without losing r.
    CLEARREG_KEEP = 243,
    -- `target = target <op> cell` for a captured local.
    ASSIGN_CELL = 244,
    FORLOOP_ADD_CELL = 245,
    ASSIGN_UV = 246,
    FORLOOP_ADD_UV = 247,
    -- `select(k, ...)` answered straight from the vararg table. Reuses the
    -- retired 95 slot so the dispatch tree needs no new top-level branch.
    CALL_SELECT_V = 95,
    -- Push a known callee and record the call register in one dispatch
    -- (`GETLOCAL`/`GETUPVAL`/`GETGLOBAL` + `MARK`), and the float-loop update
    -- `dest = src * k1 + k2` from `MUL_RK` + `PUSH_OP_KS` + `SETLOCAL`.
    PUSH_CALL_FN = 96, ASSIGN_MUL_ADD_K = 97,
    -- `t1[k1] <cmp> t2[k2]`: comparing one field of two records is the shape of
    -- every record comparator (`if a.score ~= b.score then ...`). The branch
    -- form replaces GETLOCAL/FIELD/GETLOCAL/FIELD/cmp/JMPF (six dispatches)
    -- with one; the value form replaces the first five. Both reuse retired
    -- slots so the dispatch tree keeps its shape.
    JMPF_CMP_FIELDS = 98, CMP_FIELDS = 99,
    -- `t[k] = (t[k] or k0) + k1` and its shorter form `t[k] or k0`: the
    -- histogram/accumulator idiom (`freq[w] = (freq[w] or 0) + 1`). The target
    -- staging, the self-read, the `or` test and the default all collapse into
    -- one dispatch; the store target is re-read from the staged registers
    -- exactly as the tail of the original sequence would.
    INDEX_ADD_OR_K = 100, INDEX_OR_K = 101,
    -- `a:m(...)` and `t[k](...)`: the callee lookup plus the call register in
    -- one dispatch. The argument list and CALLD stay as they are, so this
    -- covers computed arguments, multiple returns and tail calls alike.
    METHOD_PREP = 104, CALL_INDEX_PREP = 105,
    -- `self.f = self.f <op> x`: the staging copy, the field read, the
    -- arithmetic and the field write in one dispatch. B is +reg or -constant.
    FIELD_ASSIGN_SELF = 106,
    -- `u = u <op> k` for an upvalue: GETUPVAL + PUSH_OP_KS + SETUPVAL.
    ASSIGN_UV_K = 107,
    -- `t[k] <cmp> r` as one branch: the field-vs-value condition
    -- (`if self.balance >= x then`). Operand is +register or -constant.
    JMPF_CMP_FIELD_R = 108,

    -- Zero-argument call: `f()` / `t.f()` through a local, upvalue or global.
    -- Kind 1-3 fuses `PUSH_CALL_FN + CALLD`; kind 4-5 fuses
    -- `GETLOCAL/GETUPVAL + FIELD + MARK + CALLD`. The original CALLD stays
    -- intact and is the fallback for `__call`, non-functions and the special
    -- natives (`pcall`, `error`, ...).
    CALL_0 = 248,
}

local run_closure
local active_trace = nil

-- LuaJIT 2.1 can intermittently miscompile the base comparison path inside
-- the large VM function. Keeping comparisons in a tiny, non-JIT function is
-- cheap compared to making the entire interpreter non-JIT.
local function compare_op(op, a, b)
    if op == 23 then
        return a == b
    elseif op == 24 then
        return a ~= b
    elseif op == 25 then
        return a < b
    elseif op == 26 then
        return a <= b
    elseif op == 27 then
        return a > b
    else
        return a >= b
    end
end
if type(jit) == "table" and jit.off then
    jit.off(compare_op)
end

-- Ordered comparisons on two numbers are the overwhelmingly common case inside
-- hot loops. The branch handlers below inline the numeric test (see the
-- `cop == 25` arms) so a loop iteration does not pay for a Lua call into
-- `compare_op`; keep those arms in sync with these helpers. Anything else
-- (strings, metamethods) still goes through compare_op unchanged.
local function cmp_lt(a, b)
    if type(a) == "number" and type(b) == "number" then
        return a < b
    end
    return compare_op(25, a, b)
end

local function cmp_le(a, b)
    if type(a) == "number" and type(b) == "number" then
        return a <= b
    end
    return compare_op(26, a, b)
end

local function cmp_gt(a, b)
    if type(a) == "number" and type(b) == "number" then
        return a > b
    end
    return compare_op(27, a, b)
end

local function cmp_ge(a, b)
    if type(a) == "number" and type(b) == "number" then
        return a >= b
    end
    return compare_op(28, a, b)
end

-- Generic form used by the fused compare+test opcodes, which carry the
-- comparison opcode as a separate operand.
local function cmp_value(op, a, b)
    if op == 23 then
        return a == b
    elseif op == 24 then
        return a ~= b
    elseif op == 25 then
        return cmp_lt(a, b)
    elseif op == 26 then
        return cmp_le(a, b)
    elseif op == 27 then
        return cmp_gt(a, b)
    else
        return cmp_ge(a, b)
    end
end

-- Whole-loop fast path for `for ... in ipairs(t) / pairs(t) do <single
-- assignment> end`. The TFOR handler calls this on the first iteration.
--
-- Supported bodies, immediately before the back-edge:
--   acc = acc <op> v / i / k / other_local   (ASSIGN_RR/ASSIGN_RK)
--   out[i] = v, out[k] = v, out[i] = i, ...  (SETINDEX_RR)
--   out[i] = constant                        (SETINDEX_RK)
--   out[#out + 1] = v / i                    (APPEND)
--
-- The runner returns the updated instruction budget and the loop-exit pc. When
-- an operand type cannot be handled safely by the host loop it returns the
-- budget and the fused body pc instead, so the guest operation (and its error
-- location/metamethods) runs through the normal dispatch. A nil result means
-- the shape is not supported and the normal TFOR path stays the fallback.
local OP_ASSIGN_RR, OP_ASSIGN_RK = 154, 155
local OP_SETINDEX_RR, OP_SETINDEX_RK = 91, 92
local OP_APPEND, OP_JMP = 213, 32
local OP_GETLOCAL, OP_SETLOCAL, OP_NOP = 4, 5, 50

local whole_loop_hits = 0

-- Parse a multi-assignment generic-for body (`s = s + v; c = c + 1`). The
-- TFOR body is a straight-line sequence of two or more ASSIGN_RR/RK ops ending
-- in the back-edge JMP; anything else keeps the existing single-shape paths.
local function parse_multi_assign(C, K, body, pc, r0, nvar)
    if not body or body < 1 then return nil end
    local ops = {}
    local q = body
    local limit = body + 256
    while q <= limit do
        local op = C[q]
        while op == OP_NOP do
            q = q + 4
            op = C[q]
        end
        if op == 32 then
            if C[q + 1] ~= pc or #ops < 2 or #ops > 3 then return nil end
            for i = 1, #ops do
                for j = i + 1, #ops do
                    if ops[i].d == ops[j].d then return nil end
                end
            end
            for i = 1, #ops do
                if ops[i].mode == "reg" then
                    for j = 1, #ops do
                        if ops[i].operand == ops[j].d then return nil end
                    end
                end
            end
            return ops
        end
        if op ~= OP_ASSIGN_RR and op ~= OP_ASSIGN_RK then return nil end
        local d = C[q + 1]
        local kind = C[q + 4]
        if kind < 13 or kind > 18 then return nil end
        if d >= r0 and d <= r0 + 4 then return nil end
        local mode, operand
        if op == OP_ASSIGN_RK then
            mode, operand = "const", C[q + 2]
        else
            local s = C[q + 2]
            if s == r0 + 3 then
                mode = "index"
            elseif nvar == 2 and s == r0 + 4 then
                mode = "value"
            elseif s >= r0 and s <= r0 + 4 then
                return nil
            else
                mode, operand = "reg", s
            end
        end
        ops[#ops + 1] = {
            d = d, kind = kind, mode = mode, operand = operand,
        }
        q = q + 16
    end
    return nil
end

local function try_whole_loop(S, base, C, pc, r, nvar, K, trace, budget,
                              is_next) 
    if is_next then
        if S[r + 2] ~= nil then return nil end
    else
        if S[r + 2] ~= 0 then return nil end
    end
    if C[pc + 2] ~= 0 then return nil end
    local body = pc + (nvar == 2 and 56 or 48)
    local exit_pc = C[pc + (nvar == 2 and 53 or 45)]
    local op = C[body]
    local shape

    local a, b, kind, const
    local outreg, kreg, vreg, kval, has_const
    local key_is_value, val_is_value
    local mode
    local multi_ops = parse_multi_assign(C, K, body, pc, C[pc + 1], nvar)

    if multi_ops then
        shape = "multi"
    elseif op == OP_ASSIGN_RR or op == OP_ASSIGN_RK then
        shape = "acc"
        a, b, kind = C[body + 1], C[body + 2], C[body + 4]
        if kind < 13 or kind > 19 then return nil end
        if C[body + 16] ~= OP_JMP or C[body + 17] ~= pc then return nil end
        local dest = base + a
        if dest >= r and dest <= r + 4 then return nil end
        if op == OP_ASSIGN_RK then
            mode = "const"
            const = K[b]
        else
            local srcreg = base + b
            if srcreg == r + 4 and nvar == 2 then
                mode = "value"
            elseif srcreg == r + 3 then
                mode = "index"
            elseif srcreg >= r and srcreg <= r + 4 then
                return nil
            elseif srcreg == dest then
                return nil
            else
                mode = "local"
                const = S[srcreg]
            end
        end
    elseif op == OP_SETINDEX_RR or op == OP_SETINDEX_RK then
        shape = "store"
        outreg, kreg = C[body + 1], C[body + 2]
        if C[body + 24] ~= OP_JMP or C[body + 25] ~= pc then return nil end
        local outslot = base + outreg
        if outslot >= r and outslot <= r + 4 then return nil end
        local kslot = base + kreg
        if kslot ~= r + 3 and not (nvar == 2 and kslot == r + 4) then
            return nil
        end
        key_is_value = (kslot == r + 4)
        if op == OP_SETINDEX_RR then
            vreg = C[body + 3]
            local vslot = base + vreg
            if vslot ~= r + 3 and not (nvar == 2 and vslot == r + 4) then
                return nil
            end
            val_is_value = (vslot == r + 4)
        else
            kval = K[C[body + 3]]
            has_const = true
        end
    else
        -- The append body is a short non-fused staging sequence:
        --   GETLOCAL out; NOP*; SETLOCAL bt; NOP*; GETLOCAL v; APPEND bt;
        --   NOP*; JMP tfor
        local q = body
        local limit = body + 64
        while q <= limit and C[q] == OP_NOP do q = q + 4 end
        if C[q] ~= OP_GETLOCAL then return nil end
        outreg = C[q + 1]
        q = q + 4
        while q <= limit and C[q] == OP_NOP do q = q + 4 end
        if C[q] ~= OP_SETLOCAL then return nil end
        local bt = C[q + 1]
        local btslot = base + bt
        if btslot >= r and btslot <= r + 4 then return nil end
        q = q + 4
        while q <= limit and C[q] == OP_NOP do q = q + 4 end
        if C[q] ~= OP_GETLOCAL then return nil end
        vreg = C[q + 1]
        q = q + 4
        while q <= limit and C[q] == OP_NOP do q = q + 4 end
        if C[q] ~= OP_APPEND or C[q + 1] ~= bt then return nil end
        q = q + 4
        while q <= limit and C[q] == OP_NOP do q = q + 4 end
        if C[q] ~= OP_JMP or C[q + 1] ~= pc then return nil end
        local outslot = base + outreg
        if outslot >= r and outslot <= r + 4 then return nil end
        local vslot = base + vreg
        if vslot ~= r + 3 and not (nvar == 2 and vslot == r + 4) then
            return nil
        end
        val_is_value = (vslot == r + 4)
        shape = "append"
    end
    if shape == nil then return nil end

    local t = S[r + 1]
    if type(t) ~= "table" then return nil end
    local dest, acc, out, append_n
    if shape == "multi" then
        -- Each assignment is checked and applied per iteration below.
    elseif shape == "acc" then
        dest = base + a
        acc = S[dest]
    else
        out = S[base + outreg]
        if type(out) ~= "table" then return nil end
        if shape == "append" and next(out) == nil
                and getmetatable(out) == nil and getmetatable(t) == nil then
            -- A fresh plain target keeps growing as a sequence, so the length
            -- only has to be computed once. Metatables can observe or change
            -- either table, so those cases keep the per-iteration `#out`.
            append_n = 0
        end
    end

    -- Hoist everything that cannot change across iterations. Arithmetic keeps
    -- a number accumulator; concatenation keeps a string (a number becomes one
    -- after the first step). Dynamic values still get one cheap type check per
    -- iteration so an unsafe value can re-enter the fused body.
    local acc_ok, static_ok, dynamic_ok = true, true, false
    if shape == "acc" then
        local ta = type(acc)
        acc_ok = (ta == "number") or (kind == 19 and ta == "string")
        if acc_ok then
            if mode == "const" or mode == "local" then
                local ot = type(const)
                static_ok = (ot == "number") or (kind == 19 and ot == "string")
                if kind == 17 and const == 0 then static_ok = false end
            elseif mode == "index" and not is_next then
                static_ok = true
            else
                dynamic_ok = true
            end
        end
    end

    local idx = 0
    local control = S[r + 2]
    whole_loop_hits = whole_loop_hits + 1
    -- Tight path for `acc = acc + <value|index>` over an array-like target
    -- (the generic per-iteration shape dispatch is skipped). A non-number
    -- value leaves the pc on the body so the ordinary iteration runs.
    if shape == "acc" and kind == 13 and acc_ok and is_next and
       (mode == "value" or mode == "index") then
        local acc2 = acc
        local k, v = next(t, control)
        trace[1] = pc
        if mode == "index" then
            while k ~= nil do
                if type(k) ~= "number" then
                    S[dest] = acc2
                    S[r + 2] = k
                    S[r + 3] = k
                    if nvar == 2 then S[r + 4] = v end
                    trace[1] = body
                    return budget, nil, body
                end
                trace[1] = body
                acc2 = acc2 + k
                if budget then
                    budget = budget - 1
                    if budget <= 0 then
                        error("instruction limit exceeded", 0)
                    end
                end
                control = k
                trace[1] = pc
                k, v = next(t, control)
            end
        else
            while k ~= nil do
                if type(v) ~= "number" then
                    S[dest] = acc2
                    S[r + 2] = k
                    S[r + 3] = k
                    if nvar == 2 then S[r + 4] = v end
                    trace[1] = body
                    return budget, nil, body
                end
                trace[1] = body
                acc2 = acc2 + v
                if budget then
                    budget = budget - 1
                    if budget <= 0 then
                        error("instruction limit exceeded", 0)
                    end
                end
                control = k
                trace[1] = pc
                k, v = next(t, control)
            end
        end
        S[dest] = acc2
        S[r + 2] = control
        return budget, exit_pc
    end
    if shape == "acc" and kind == 13 and acc_ok and not is_next and
       (mode == "value" or mode == "index") then
        local acc2 = acc
        local v = t[1]
        trace[1] = pc
        if mode == "index" then
            local i = 0
            while v ~= nil do
                if type(v) ~= "number" then
                    S[dest] = acc2
                    S[r + 2] = i + 1
                    S[r + 3] = i + 1
                    S[r + 4] = v
                    trace[1] = body
                    return budget, nil, body
                end
                i = i + 1
                trace[1] = body
                acc2 = acc2 + i
                if budget then
                    budget = budget - 1
                    if budget <= 0 then
                        error("instruction limit exceeded", 0)
                    end
                end
                trace[1] = pc
                v = t[i + 1]
            end
            S[dest] = acc2
            S[r + 2] = i
            return budget, exit_pc
        end
        local i = 0
        while v ~= nil do
            if type(v) ~= "number" then
                S[dest] = acc2
                S[r + 2] = i + 1
                S[r + 3] = i + 1
                S[r + 4] = v
                trace[1] = body
                return budget, nil, body
            end
            trace[1] = body
            acc2 = acc2 + v
            i = i + 1
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            trace[1] = pc
            v = t[i + 1]
        end
        S[dest] = acc2
        S[r + 2] = i
        return budget, exit_pc
    end
    -- Tight path for `out[i] = <constant>` over an array-like target: one
    -- store per element, ending where the array does (this is the generic-for
    -- runner, so there is no step/limit).
    if shape == "store" and has_const and not is_next and not key_is_value then
        local out2 = out
        local v = kval
        local i = 0
        local x = t[1]
        while x ~= nil do
            i = i + 1
            out2[i] = v
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            x = t[i + 1]
        end
        S[r + 2] = i
        return budget, exit_pc
    end
    while true do
        if budget then
            budget = budget - 1
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
        local key, value
        if is_next then
            trace[1] = pc
            local k, v = next(t, control)
            if k == nil then break end
            control = k
            key, value = k, v
        else
            trace[1] = pc
            local v = t[idx + 1]
            if v == nil then break end
            idx = idx + 1
            key, value = idx, v
        end
        trace[1] = body
        if shape == "multi" and #multi_ops == 2 then
            local o1, o2 = multi_ops[1], multi_ops[2]
            local x1, x2 = S[base + o1.d], S[base + o2.d]
            local y1
            if o1.mode == "index" then y1 = key
            elseif o1.mode == "value" then y1 = value
            elseif o1.mode == "const" then y1 = K[o1.operand]
            else y1 = S[base + o1.operand] end
            local y2
            if o2.mode == "index" then y2 = key
            elseif o2.mode == "value" then y2 = value
            elseif o2.mode == "const" then y2 = K[o2.operand]
            else y2 = S[base + o2.operand] end
            if type(x1) ~= "number" or type(y1) ~= "number" or
               type(x2) ~= "number" or type(y2) ~= "number" or
               (o1.kind == 17 and y1 == 0) or
               (o2.kind == 17 and y2 == 0) then
                S[r + 2] = key
                S[r + 3] = key
                if nvar == 2 then S[r + 4] = value end
                trace[1] = body
                return budget, nil, body
            end
            local v1
            if o1.kind == 13 then v1 = x1 + y1
            elseif o1.kind == 14 then v1 = x1 - y1
            elseif o1.kind == 15 then v1 = x1 * y1
            elseif o1.kind == 16 then v1 = x1 / y1
            elseif o1.kind == 17 then v1 = x1 % y1
            else v1 = x1 ^ y1 end
            local v2
            if o2.kind == 13 then v2 = x2 + y2
            elseif o2.kind == 14 then v2 = x2 - y2
            elseif o2.kind == 15 then v2 = x2 * y2
            elseif o2.kind == 16 then v2 = x2 / y2
            elseif o2.kind == 17 then v2 = x2 % y2
            else v2 = x2 ^ y2 end
            S[base + o1.d] = v1
            S[base + o2.d] = v2
        elseif shape == "multi" then
            local o1, o2, o3 = multi_ops[1], multi_ops[2], multi_ops[3]
            local x1, x2, x3 = S[base + o1.d], S[base + o2.d], S[base + o3.d]
            local y1
            if o1.mode == "index" then y1 = key
            elseif o1.mode == "value" then y1 = value
            elseif o1.mode == "const" then y1 = K[o1.operand]
            else y1 = S[base + o1.operand] end
            local y2
            if o2.mode == "index" then y2 = key
            elseif o2.mode == "value" then y2 = value
            elseif o2.mode == "const" then y2 = K[o2.operand]
            else y2 = S[base + o2.operand] end
            local y3
            if o3.mode == "index" then y3 = key
            elseif o3.mode == "value" then y3 = value
            elseif o3.mode == "const" then y3 = K[o3.operand]
            else y3 = S[base + o3.operand] end
            if type(x1) ~= "number" or type(y1) ~= "number" or
               type(x2) ~= "number" or type(y2) ~= "number" or
               type(x3) ~= "number" or type(y3) ~= "number" or
               (o1.kind == 17 and y1 == 0) or
               (o2.kind == 17 and y2 == 0) or
               (o3.kind == 17 and y3 == 0) then
                S[r + 2] = key
                S[r + 3] = key
                if nvar == 2 then S[r + 4] = value end
                trace[1] = body
                return budget, nil, body
            end
            local v1
            if o1.kind == 13 then v1 = x1 + y1
            elseif o1.kind == 14 then v1 = x1 - y1
            elseif o1.kind == 15 then v1 = x1 * y1
            elseif o1.kind == 16 then v1 = x1 / y1
            elseif o1.kind == 17 then v1 = x1 % y1
            else v1 = x1 ^ y1 end
            local v2
            if o2.kind == 13 then v2 = x2 + y2
            elseif o2.kind == 14 then v2 = x2 - y2
            elseif o2.kind == 15 then v2 = x2 * y2
            elseif o2.kind == 16 then v2 = x2 / y2
            elseif o2.kind == 17 then v2 = x2 % y2
            else v2 = x2 ^ y2 end
            local v3
            if o3.kind == 13 then v3 = x3 + y3
            elseif o3.kind == 14 then v3 = x3 - y3
            elseif o3.kind == 15 then v3 = x3 * y3
            elseif o3.kind == 16 then v3 = x3 / y3
            elseif o3.kind == 17 then v3 = x3 % y3
            else v3 = x3 ^ y3 end
            S[base + o1.d] = v1
            S[base + o2.d] = v2
            S[base + o3.d] = v3
        elseif shape == "acc" then
            local operand
            if mode == "value" then
                operand = value
            elseif mode == "index" then
                operand = key
            else
                operand = const
            end
            -- Only take the unguarded operator when the VM can be sure it
            -- cannot raise inside this host function. Anything else runs the
            -- fused body itself so errors and metamethods keep the guest line.
            local safe = acc_ok and static_ok
            if safe and dynamic_ok then
                local ot = type(operand)
                safe = (ot == "number") or (kind == 19 and ot == "string")
                if safe and kind == 17 and operand == 0 then safe = false end
            end
            if not safe then
                S[r + 2] = key
                S[r + 3] = key
                if nvar == 2 then S[r + 4] = value end
                trace[1] = body
                return budget, nil, body
            end
            if kind == 13 then acc = acc + operand
            elseif kind == 14 then acc = acc - operand
            elseif kind == 15 then acc = acc * operand
            elseif kind == 16 then acc = acc / operand
            elseif kind == 17 then acc = acc % operand
            elseif kind == 18 then acc = acc ^ operand
            else acc = acc .. operand end
            S[dest] = acc
        elseif shape == "store" then
            local k
            if key_is_value then
                k = value
            else
                k = key
            end
            local v
            if has_const then
                v = kval
            elseif val_is_value then
                v = value
            else
                v = key
            end
            out[k] = v
        else
            local v
            if val_is_value then
                v = value
            else
                v = key
            end
            if append_n then
                append_n = append_n + 1
                out[append_n] = v
            else
                out[#out + 1] = v
            end
        end
    end
    if is_next then
        S[r + 2] = control
    else
        S[r + 2] = idx
    end
    return budget, exit_pc
end

local numeric_fast_hits = 0

-- Numeric-for counterpart of try_whole_loop. The compiler marks a FORLOOP
-- whose body is a simple upvalue-indexed add/write or a local append. The
-- body code is kept, so a non-table/metatable target or a non-number element
-- can fall back to the ordinary body for that iteration (including its guest
-- line and metamethod order).
local function try_numeric_fast(S, base, C, pc, r, b, trace, budget, U, K, e, va)
    local shape
    if C[b] == 4 and C[b + 4] == 9 and C[b + 8] == 4 and
       C[b + 12] == 38 and C[b + 16] == 13 and C[b + 20] == 5 and
       b + 24 == pc and C[b + 9] == C[pc + 2] and
       C[b + 21] == C[b + 1] then
        shape = 1
    elseif C[b] == 9 and C[b + 4] == 52 and C[b + 12] == 5 and
           C[b + 16] == 241 and b + 24 == pc and
           C[b + 6] == C[pc + 2] then
        shape = 2
    elseif C[b] == 52 and C[b + 4] == 5 and C[b + 8] == 4 and
           C[b + 12] == 213 and b + 16 == pc and
           C[b + 9] == C[pc + 2] then
        shape = 3
    elseif C[b] == 9 and C[b + 4] == 9 and C[b + 8] == 22 and
           C[b + 12] == 166 and C[b + 16] == 13 and
           C[b + 28] == 241 and b + 36 == pc and
           C[b + 5] == C[b + 1] then
        shape = 4
    elseif C[b] == 155 and C[b + 4] == 13 and
           C[b + 16] == 91 and b + 40 == pc and
           C[b + 18] == C[b + 1] and C[b + 19] == C[pc + 2] then
        -- `c = c + k; out[c] = i` (the counter-append loop).
        shape = 5
    elseif C[b] == 191 and C[b + 4] == 37 and C[b + 8] == 44 and
           C[b + 12] == 4 and C[b + 16] == 4 and C[b + 20] == 33 and
           b + 24 == pc and C[b + 17] == C[pc + 2] then
        -- `table.insert(out, i)` (the append loop).
        shape = 6
    elseif C[b] == 4 and C[b + 4] == 95 and C[b + 7] == 1 and
           C[b + 24] == 13 and C[b + 28] == 5 and
           b + 32 == pc and C[b + 5] == C[b + 1] and
           C[b + 6] == C[pc + 2] and C[b + 29] == C[b + 1] then
        -- `s = s + select(i, ...)`: sum a vararg list without expanding it.
        shape = 7
    elseif C[b] == 167 and C[b + 4] == 16 and
           C[b + 16] == 210 and C[b + 40] == 211 and
           b + 72 == pc and
           C[b + 2] == C[pc + 2] and
           C[b + 18] == C[b + 1] and
           C[b + 42] == C[b + 17] and C[b + 43] == C[b + 1] then
        -- `x = i/n; y = x*x + k1; acc = acc + y/(k2 + x)`.
        shape = 8
    elseif C[b] == 52 and C[b + 8] == 1 and C[b + 12] == 4 and
           C[b + 16] == 1 and C[b + 20] == 4 and C[b + 24] == 1 and
           C[b + 28] == 212 and C[b + 29] == 5 and
           C[b + 32] == 213 and b + 36 == pc and
           C[b + 1] == C[b + 33] and
           C[b + 13] == C[pc + 2] and C[b + 21] == C[pc + 2] then
        -- `out[#out+1] = k0 .. i .. k1 .. i .. k2`: build a record line in
        -- one host loop (JSON/CSV-style serialisation).
        shape = 9
    else
        return nil
    end

    local dest = base + C[pc + 2]
    local step = S[r + 2]
    local limit = S[r + 1]
    local j = S[r] + step
    local last = j - step

    if shape == 1 then
        local accreg = base + C[b + 1]
        local acc = S[accreg]
        local cell = U[C[b + 5] + 4]
        local tb = cell and cell.v
        if type(acc) ~= "number" or type(tb) ~= "table" or
           getmetatable(tb) ~= nil then
            return "body", j, budget
        end
        numeric_fast_hits = numeric_fast_hits + 1
        trace[1] = b
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            local v = tb[j]
            if type(v) ~= "number" then
                S[accreg] = acc
                return "body", j, budget
            end
            acc = acc + v
            last = j
            j = j + step
        end
        S[accreg] = acc
        S[r] = last
        S[dest] = last
    elseif shape == 2 then
        local cell = U[C[b + 1] + 4]
        local tb = cell and cell.v
        if type(tb) ~= "table" or getmetatable(tb) ~= nil then
            return "body", j, budget
        end
        numeric_fast_hits = numeric_fast_hits + 1
        trace[1] = b
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            tb[j] = j
            last = j
            j = j + step
        end
        S[r] = last
        S[dest] = last
    elseif shape == 3 then
        local tb = S[base + C[b + 2]]
        if type(tb) ~= "table" or getmetatable(tb) ~= nil then
            return "body", j, budget
        end
        numeric_fast_hits = numeric_fast_hits + 1
        trace[1] = b
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            tb[#tb + 1] = j
            S[r] = j
            S[dest] = j
            last = j
            j = j + step
        end
    elseif shape == 4 then
        local cell = U[C[b + 1] + 4]
        local tb = cell and cell.v
        if type(tb) ~= "table" or getmetatable(tb) ~= nil then
            return "body", j, budget
        end
        numeric_fast_hits = numeric_fast_hits + 1
        trace[1] = b
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            tb[#tb + 1] = j
            S[r] = j
            S[dest] = j
            last = j
            j = j + step
        end
    elseif shape == 5 then
        local creg = base + C[b + 1]
        local c = S[creg]
        local kv = K[C[b + 2]]
        local tb = S[base + C[b + 17]]
        if type(c) ~= "number" or c ~= c or
           type(kv) ~= "number" or kv ~= kv or
           type(tb) ~= "table" or getmetatable(tb) ~= nil then
            return "body", j, budget
        end
        numeric_fast_hits = numeric_fast_hits + 1
        trace[1] = b
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            c = c + kv
            tb[c] = j
            last = j
            j = j + step
        end
        S[creg] = c
        S[r] = last
        S[dest] = last
    elseif shape == 9 then
        -- `out[#out+1] = k0 .. i .. k1 .. i .. k2`: build record lines in a
        -- host loop. The target must be an empty plain table so `#out` can be
        -- tracked once; anything else re-enters the fused body.
        local out = S[base + C[b + 2]]
        local k0 = K[C[b + 9]]
        local k1 = K[C[b + 17]]
        local k2 = K[C[b + 25]]
        local t0, t1, t2 = type(k0), type(k1), type(k2)
        if type(out) ~= "table" or getmetatable(out) ~= nil or
           (t0 ~= "string" and t0 ~= "number") or
           (t1 ~= "string" and t1 ~= "number") or
           (t2 ~= "string" and t2 ~= "number") then
            return "body", j, budget
        end
        -- The first body iteration already appended one record. Only take the
        -- fast path for a proper sequence, so `#out + 1` cannot hit a hole.
        local n = #out
        for qi = 1, n do
            if out[qi] == nil then
                return "body", j, budget
            end
        end
        numeric_fast_hits = numeric_fast_hits + 1
        trace[1] = b
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            n = n + 1
            out[n] = k0 .. j .. k1 .. j .. k2
            last = j
            j = j + step
        end
        S[r] = last
        S[dest] = last
    elseif shape == 8 then
        -- `x = i/n; y = x*x + k1; acc = acc + y/(k2 + x)`: the float
        -- accumulation chain runs in host locals. All four values must be
        -- numbers before the loop starts; anything else re-enters the fused
        -- body so arithmetic errors keep the guest line.
        local xr = base + C[b + 1]
        local yr = base + C[b + 17]
        local nr = base + C[b + 3]
        local sumr = base + C[b + 41]
        local sum = S[sumr]
        local den = S[nr]
        local k1 = K[C[b + 19]]
        local k2 = K[C[b + 44]]
        if type(sum) ~= "number" or type(den) ~= "number" or
           type(k1) ~= "number" or type(k2) ~= "number" then
            return "body", j, budget
        end
        numeric_fast_hits = numeric_fast_hits + 1
        trace[1] = b
        local x, y
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            x = j / den
            y = x * x + k1
            sum = sum + y / (k2 + x)
            last = j
            j = j + step
        end
        -- The body locals and the loop registers are only read again by the
        -- ordinary body after a bail (the caller restores the loop registers
        -- there), so they are written once, outside the loop.
        S[xr] = x
        S[yr] = y
        S[sumr] = sum
        S[r] = last
        S[dest] = last
    elseif shape == 7 then
        -- `s = s + select(i, ...)`: sum the vararg table directly. Every
        -- element must be a number and the loop must step by one; a nil
        -- (index past the vararg count) or any other type re-enters the
        -- original body so `select` and the arithmetic keep their lines.
        local accreg = base + C[b + 1]
        local acc = S[accreg]
        if type(acc) ~= "number" or step ~= 1 or va == nil then
            return "body", j, budget
        end
        numeric_fast_hits = numeric_fast_hits + 1
        trace[1] = b
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            if j < 1 then
                return "body", j, budget
            end
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            local v = va[j]
            if type(v) ~= "number" then
                S[accreg] = acc
                return "body", j, budget
            end
            acc = acc + v
            last = j
            j = j + step
        end
        S[accreg] = acc
        S[r] = last
        S[dest] = last
    else
        -- `table.insert(out, i)` with the host function and plain tables is
        -- the same as an append; anything observable falls back to the call.
        if getmetatable(e) ~= nil then
            return "body", j, budget
        end
        local g = e[K[C[b + 1]]]
        local tb = S[base + C[b + 13]]
        if type(g) ~= "table" or getmetatable(g) ~= nil or
           g[K[C[b + 2]]] ~= HOST_TABLE_INSERT or
           type(tb) ~= "table" or getmetatable(tb) ~= nil then
            return "body", j, budget
        end
        numeric_fast_hits = numeric_fast_hits + 1
        trace[1] = b
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            tb[#tb + 1] = j
            S[r] = j
            S[dest] = j
            last = j
            j = j + step
        end
    end

    S[r] = last
    S[dest] = last
    return "done", nil, budget
end

-- Messages already carrying a sandbox location are prefixed with this byte so
-- nested handlers do not re-prefix them. It is stripped at every boundary the
-- guest or the host can observe.
local LOCATION_MARK = "\1"

-- PUC's luaO_chunkid: turn a chunk name into the string shown in error
-- messages. "@file" is a path, "=name" is verbatim, anything else is source
-- text formatted as [string "first line..."].
local function chunk_id(name, src)
    if type(name) == "string" and name ~= "<string>" then
        local first = str_sub(name, 1, 1)
        if first == "=" then
            return str_sub(name, 2)
        elseif first == "@" then
            local path = str_sub(name, 2)
            if #path > 60 then
                path = "..." .. str_sub(path, #path - 56)
            end
            return path
        end
        src = name
    end
    local text = src or ""
    if text == "" then
        return '[string ""]'
    end
    local nl = str_find(text, "\n", 1, true)
    local line = nl and str_sub(text, 1, nl - 1) or text
    if line == "" then
        return '[string "..."]'
    end
    if nl then
        if #line > 45 then
            line = str_sub(line, 1, 45)
        end
        return '[string "' .. line .. '..."]'
    end
    if #line > 60 then
        line = str_sub(line, 1, 57) .. "..."
    end
    return '[string "' .. line .. '"]'
end

local function sandbox_message(err)
    if type(err) ~= "string" then
        return err
    end
    if str_sub(err, 1, 1) == LOCATION_MARK then
        return str_sub(err, 2)
    end
    -- Drop a host location prefix ("file.lua:12: " or "C:\...\vm.lua:12: ")
    -- without inventing a sandbox location.
    local body = str_match(err, "^.-:%d+: ([^\n]*)")
    return body or err
end

local last_native_fn = nil
local native_name_cache = setmetatable({}, { __mode = "k" })

local function native_name_of(fn, env)
    if type(fn) ~= "function" or type(env) ~= "table" then
        return nil
    end
    local name = native_name_cache[fn]
    if name then
        return name
    end
    for k, v in pairs(env) do
        if v == fn then
            if type(k) == "string" then
                name = k
                break
            end
        elseif type(v) == "table" then
            for k2, v2 in pairs(v) do
                if v2 == fn and type(k2) == "string" then
                    name = k2
                    break
                end
            end
            if name then
                break
            end
        end
    end
    if name then
        native_name_cache[fn] = name
    end
    return name
end

local function anon_label(src, line)
    if str_sub(src, 1, 1) == "<" and str_sub(src, -1) == ">" then
        src = str_sub(src, 2, -2)
    end
    return "in function <" .. src .. ":" .. line .. ">"
end

local function append_trace(out, trace)
    local probe = trace
    while probe do
        if probe.frames and probe.fi then
            break
        end
        probe = probe.parent
    end
    if not probe then
        return out
    end

    out = out .. "\nstack traceback:"

    -- `error` is a native function, so the native LuaJIT shape starts with
    -- a C frame.  Other runtime errors start at the innermost Lua frame.
    if last_native_fn == error then
        out = out .. "\n\t[C]: in function 'error'"
    end

    local function frame_line(fr)
        local fl = fr.line
        if not fl then
            local fpc = fr.pc or 1
            fl = fr.p.lines and fr.p.lines[fpc]
        end
        return fl
    end

    local function inline_site(fp, pc)
        local sites = fp.inline_sites
        if sites and pc then
            for i = #sites, 1, -1 do
                local site = sites[i]
                if pc >= site.start and pc <= site.finish then
                    return site
                end
            end
        end
        return nil
    end

    -- A nested interpreted run (metamethod, native callback) has its own
    -- frames; follow `parent` so the traceback covers the whole guest stack.
    while trace do
        local frames = trace.frames
        local fi = trace.fi
        if frames and fi then
            for i = fi, 1, -1 do
                local fr = frames[i]
                if fr then
                    local fl
                    local top = (i == fi)
                    if top and trace[1] then
                        fl = fr.p.lines and fr.p.lines[trace[1]]
                    end
                    fl = fl or frame_line(fr)
                    if fl then
                        local fp = fr.p
                        local src = fp.displayName or fp.sourceName or "<string>"
                        local site
                        if top and trace[1] then
                            site = inline_site(fp, trace[1])
                        end
                        if site then
                            local inline_name = site.name
                            if inline_name then
                                out = out .. "\n\t" .. src .. ":" .. fl ..
                                    ": in function '" .. inline_name .. "'"
                            else
                                out = out .. "\n\t" .. src .. ":" .. fl ..
                                    ": " .. anon_label(src, fl)
                            end
                            fl = site.call_line or fl
                        end
                        local label
                        if i == 1 and trace.is_main then
                            label = "in main chunk"
                        elseif fp.name then
                            label = "in function '" .. fp.name .. "'"
                        else
                            local defline = fp.linedefined or fl
                            label = anon_label(src, defline)
                        end
                        out = out .. "\n\t" .. src .. ":" .. fl .. ": " .. label
                    end
                end
            end
        end
        trace = trace.parent
    end
    return out
end

local function format_runtime_error(err, trace, with_trace)
    if type(err) ~= "string" then
        return err
    end
    if str_sub(err, 1, 1) == LOCATION_MARK then
        local out = str_sub(err, 2)
        if with_trace and trace and trace.cur then
            local head = str_match(out, "^([^\n]*):%d+: ")
            out = append_trace(out, trace, head)
        end
        return out
    end
    if not trace or not trace.cur then
        return err
    end
    local p = trace.cur.p
    local pc = trace[1] or 1
    local line = p.lines and p.lines[pc]
    if not line then
        return err
    end

    -- Host errors start with "file.lua:NN: " (possibly a Windows path such as
    -- "C:\mods\vm.lua:1771: ..."). Replace that with the interpreted source
    -- location so host paths never leak into the sandbox.
    local msg = str_match(err, "^.-:%d+: ([^\n]*)") or err

    -- Host argument errors name the dispatcher local `f` (or `?` when the
    -- function was called through pcall); restore the real name if known.
    if last_native_fn and
       (str_find(msg, "to 'f'", 1, true) or str_find(msg, "to '?'", 1, true)) then
        local name = native_name_of(last_native_fn, trace.cur.env)
        if name then
            msg = str_gsub(msg, "to 'f'", "to '" .. name .. "'", 1)
            msg = str_gsub(msg, "to '%?'", "to '" .. name .. "'", 1)
        end
    end

    -- Calling a non-function reports the dispatcher's local `f`. Recover the
    -- callee's source name from the call site annotation.
    local bad = str_match(msg, "^attempt to call local 'f' %((.-)%)$")
    if bad then
        local cp = trace.cur.p
        local pc0 = trace[1] or trace.cur.pc
        local nm = cp.callnames and cp.callnames[pc0]
        if nm then
            local nw = (cp.callnamewhat and cp.callnamewhat[pc0]) or "local"
            msg = "attempt to call " .. nw .. " '" .. nm .. "' (" .. bad .. ")"
        end
    end

    -- Lua 5.4 puts the value description first and the host local name last:
    -- "attempt to call a nil value (local 'f')". Rebuild it with the guest
    -- call-site annotation in the 5.4 shape.
    local bad54 = str_match(msg, "^attempt to call a (.-) %(local 'f'%)$")
    if bad54 then
        local cp = trace.cur.p
        local pc0 = trace[1] or trace.cur.pc
        local nm = cp.callnames and cp.callnames[pc0]
        if nm then
            local nw = (cp.callnamewhat and cp.callnamewhat[pc0]) or "local"
            msg = "attempt to call a " .. bad54 .. " (" .. nw .. " '" .. nm .. "')"
        else
            msg = "attempt to call a " .. bad54
        end
    end

    -- Indexing a non-table reports the dispatcher's temporary (`t`, `g`, ...).
    -- Use the base expression name recorded at the FIELD/INDEX/SELF site.
    local badidx = str_match(msg, "^attempt to index local '[%a_]+' %((.-)%)$")
    if badidx then
        local cp = trace.cur.p
        local pc0 = trace[1] or trace.cur.pc
        local nm = cp.indexnames and cp.indexnames[pc0]
        if nm then
            local nw = (cp.indexwhat and cp.indexwhat[pc0]) or "local"
            msg = "attempt to index " .. nw .. " '" .. nm .. "' (" .. badidx .. ")"
        end
    end

    -- Lua 5.4 shape: "attempt to index a nil value (local 't')".
    local badidx54 = str_match(msg, "^attempt to index a (.-) %(local '[%a_]+'%)$")
    if badidx54 then
        local cp = trace.cur.p
        local pc0 = trace[1] or trace.cur.pc
        local nm = cp.indexnames and cp.indexnames[pc0]
        if nm then
            local nw = (cp.indexwhat and cp.indexwhat[pc0]) or "local"
            msg = "attempt to index a " .. badidx54 .. " (" .. nw .. " '" .. nm .. "')"
        else
            msg = "attempt to index a " .. badidx54
        end
    end

    -- Arithmetic errors name the VM's host temporaries (`a`/`b`, `x`/`y`, or
    -- the stack slot `?`). Recover the guest operand name from the annotation
    -- recorded by the compiler: a/x are the left operand, b/y the right one.
    local arith_local = str_match(msg, "^attempt to perform arithmetic on local '([%a_]+)' %((.-)%)$")
    local arith_field = str_match(msg, "^attempt to perform arithmetic on field '%?' %((.-)%)$")
    if arith_local or arith_field then
        local renamed = false
        local cp = trace.cur.p
        local pc0 = trace[1] or trace.cur.pc
        local an = cp.opnames and cp.opnames[pc0]
        if an then
            local ln, lw, rn, rw = an[1], an[2], an[3], an[4]
            -- ASSIGN_RK_THEN_RR keeps a second name quad for its second
            -- assignment, whose operands the host reports as x/y.
            if an[5] and (arith_local == "x" or arith_local == "y") then
                ln, lw, rn, rw = an[5], an[6], an[7], an[8]
            end
            local pick_name, pick_what
            if arith_local == "b" or arith_local == "y" then
                pick_name, pick_what = rn, rw
            else
                pick_name, pick_what = ln, lw
                if not pick_name then
                    pick_name, pick_what = rn, rw
                end
            end
            if pick_name then
                local val = arith_field or msg:match("%((.-)%)$")
                msg = "attempt to perform arithmetic on " ..
                      (pick_what or "local") .. " '" .. pick_name ..
                      "' (" .. val .. ")"
                renamed = true
            end
        end
        -- No guest operand name was recorded (for example the operand is a
        -- call result). The host's `a`/`b`/`x`/`y` are VM locals, so drop the
        -- bogus name and keep the value description PUC would print.
        if not renamed and
           (arith_local == "a" or arith_local == "b" or
            arith_local == "x" or arith_local == "y") then
            local val = msg:match("%((.-)%)$")
            if val then
                msg = "attempt to perform arithmetic on " .. val
            end
        end
    end

    local out = (p.displayName or p.sourceName or "<string>") .. ":" .. line .. ": " .. msg

    if with_trace ~= false then
        out = append_trace(out, trace, (p.displayName or p.sourceName or "<string>") .. ":" .. line)
    end
    return out
end

-- Pick the trace that was running when an error escaped. A nested
-- interpreted call (metamethod, native callback) leaves `active_trace`
-- pointing at its own trace even when the pcall that catches the error owns
-- an outer one. Only accept it if it really descends from `trace`, so a stale
-- trace from an unrelated call can never hijack the message.
local function error_trace(trace)
    local at = active_trace
    if not at or at == trace then
        return trace
    end
    local q = at
    while q do
        if q == trace then
            return at
        end
        q = q.parent
    end
    if not trace and at.cur then
        return at
    end
    return trace
end

local function sandbox_error(err, trace, with_trace)
    trace = error_trace(trace)
    local formatted = format_runtime_error(err, trace, with_trace)
    if formatted ~= err then
        return formatted
    end
    return sandbox_message(err)
end

-- Forward declarations: defined after get_closure_env/set_closure_env below.
local sandbox_getfenv, sandbox_setfenv

-- Kept outside run_closure so the dispatch loop stays small enough for the
-- LuaJIT trace compiler.
local function protected_call(is_xpcall, target, handler, tr, outer_trace,
                              S, fpos, top, caller_env, frames, fi)
    local target_info = closure_info[target]
    local te = target_info and tr or outer_trace
    local rs

    -- getfenv/setfenv must never reach the host implementation: the host would
    -- happily return a native function's environment, which is the host _G.
    local guarded, new_e
    if getfenv and target == getfenv then
        guarded = function(a)
            return sandbox_getfenv(a, caller_env, frames, fi)
        end
    elseif setfenv and target == setfenv then
        guarded = function(a, b)
            local r
            r, new_e = sandbox_setfenv(a, b, frames, fi)
            return r
        end
    end
    if guarded then
        -- pcall(target, ...) stores args from fpos+2; xpcall(target, handler, ...)
        -- shifts them by the handler slot.
        local first = is_xpcall and (fpos + 3) or (fpos + 2)
        local nargs = top - first + 1
        local a1, a2 = S[first], S[first + 1]
        if is_xpcall then
            local function finish(err)
                local msg = sandbox_error(err, te, false)
                if handler == nil then
                    return msg
                end
                if closure_info[handler] then
                    return run_closure(handler, {}, msg)
                end
                return handler(msg)
            end
            -- PUC Lua 5.1 xpcall(f, err) does not forward extra arguments.
            local function call_guarded()
                if nargs < 1 then return guarded()
                elseif nargs == 1 then return guarded(a1)
                else return guarded(a1, a2) end
            end
            rs = pack(xpcall(call_guarded, finish))
        else
            if nargs < 1 then
                rs = pack(pcall(guarded))
            elseif nargs == 1 then
                rs = pack(pcall(guarded, S[first]))
            else
                rs = pack(pcall(guarded, S[first], S[first + 1]))
            end
            if not rs[1] then
                rs[2] = sandbox_error(rs[2], te, false)
            end
        end
        rs.new_e = new_e
        return rs
    end

    if not is_xpcall then
        if target_info then
            local prev_active = active_trace
            local na = top - (fpos + 2) + 1
            if na == 0 then
                rs = pack(pcall(run_closure, target, tr))
            elseif na == 1 then
                rs = pack(pcall(run_closure, target, tr, S[fpos + 2]))
            elseif na == 2 then
                rs = pack(pcall(run_closure, target, tr,
                              S[fpos + 2], S[fpos + 3]))
            else
                rs = pack(pcall(run_closure, target, tr,
                                unpack(S, fpos + 2, top)))
            end
            -- The target may have errored inside a metamethod or other
            -- nested run; keep that innermost trace for the message.
            local caught = active_trace
            active_trace = prev_active
            if not rs[1] then
                rs[2] = sandbox_error(rs[2], caught or te, false)
            end
            return rs
        end
        last_native_fn = target
        rs = pack(pcall(target, unpack(S, fpos + 2, top)))
        if not rs[1] then
            rs[2] = sandbox_error(rs[2], te, false)
        end
        return rs
    end

    local args = { n = 0 }
    local n = 0
    for j = fpos + 3, top do
        n = n + 1
        args[n] = S[j]
    end
    args.n = n

    local function finish(err)
        local msg = sandbox_error(err, te, false)
        if handler == nil then
            return msg
        end
        if closure_info[handler] then
            return run_closure(handler, {}, msg)
        end
        return handler(msg)
    end

    if target_info then
        local prev_active = active_trace
        rs = pack(xpcall(function()
            return run_closure(target, tr, unpack(args, 1, n))
        end, finish))
        active_trace = prev_active
    else
        last_native_fn = target
        rs = pack(xpcall(function()
            return target(unpack(args, 1, n))
        end, finish))
    end
    return rs
end

-- Host -> guest entries (metamethods, table.sort comparators, native
-- callbacks) do not go through CALLD, so they used to pay a full run_closure
-- frame. `host_fast` (assigned after try_raw_call) recognises constant-return
-- and short straight-line bodies; results are staged in this scratch stack so
-- the wrapper can return them without allocating. The raw path is leaf-only
-- and never re-enters the VM, so one scratch stack is enough.
local host_fast
local host_S = {}
local function host_results(n)
    if n <= 0 then return end
    if n == 1 then
        local a = host_S[1]
        host_S[1] = nil
        return a
    end
    if n == 2 then
        local a, b = host_S[1], host_S[2]
        host_S[1], host_S[2] = nil, nil
        return a, b
    end
    if n == 3 then
        local a, b, c = host_S[1], host_S[2], host_S[3]
        host_S[1], host_S[2], host_S[3] = nil, nil, nil
        return a, b, c
    end
    if n == 4 then
        local a, b, c, d = host_S[1], host_S[2], host_S[3], host_S[4]
        host_S[1], host_S[2], host_S[3], host_S[4] = nil, nil, nil, nil
        return a, b, c, d
    end
    local t = {}
    for i = 1, n do
        t[i] = host_S[i]
        host_S[i] = nil
    end
    return unpack(t, 1, n)
end

local function make_closure(proto, upvals, fenv, set_native_env)
    local info
    local function closure(...)
        if info[4] then
            local cp = info[1]
            -- Prepared host entry for a pure two-parameter expression (the
            -- `table.sort` comparator, a metamethod body): the shape was
            -- verified once by host_fast, so the wrapper answers it directly
            -- instead of repeating the limits/shape preamble.
            local fc = cp.host_fast_code
            if fc then
                local nargs = select("#", ...)
                if nargs == 2 then
                    local a1, a2 = ...
                    if fc == 23 then
                        return a1 == a2
                    elseif fc == 24 then
                        return a1 ~= a2
                    elseif fc == 25 then
                        if type(a1) == "number" then
                            if type(a2) == "number" then return a1 < a2 end
                        elseif type(a1) == "string" and
                               type(a2) == "string" then
                            return a1 < a2
                        end
                    elseif fc == 26 then
                        if type(a1) == "number" then
                            if type(a2) == "number" then return a1 <= a2 end
                        elseif type(a1) == "string" and
                               type(a2) == "string" then
                            return a1 <= a2
                        end
                    elseif fc == 27 then
                        if type(a1) == "number" then
                            if type(a2) == "number" then return a1 > a2 end
                        elseif type(a1) == "string" and
                               type(a2) == "string" then
                            return a1 > a2
                        end
                    else
                        if type(a1) == "number" then
                            if type(a2) == "number" then return a1 >= a2 end
                        elseif type(a1) == "string" and
                               type(a2) == "string" then
                            return a1 >= a2
                        end
                    end
                end
            else
                local sf = cp.host_fast_shape_fn
                if sf then
                    local nargs = select("#", ...)
                    if nargs == 2 then
                        local a1, a2 = ...
                        local v, ok = sf(a1, a2)
                        if ok then return v end
                    end
                end
            end
            if host_fast and not cp.host_fast_off then
                local nargs = select("#", ...)
                local a1, a2 = ...
                local ok, n = host_fast(info, nargs, a1, a2)
                if ok then
                    return host_results(n)
                end
            end
            -- Interpreted code calls other guest closures through CALLD frames,
            -- so this branch is reached only from the host or a native
            -- callback. While an interpreted run is active the error bubbles
            -- to its pcall and gets formatted there with the full trace;
            -- otherwise this *is* the host boundary and it must format the
            -- error itself, or the host sees `custom_loadstring_full.lua:...`.
            if active_trace then
                return run_closure(closure, nil, ...)
            end
        end
        local trace = {}
        local prev_active = active_trace
        local result = pack(pcall(run_closure, closure, trace, ...))
        if result[1] then
            active_trace = prev_active
            return unpack(result, 2, result.n)
        end
        local msg = sandbox_error(result[2], trace, true)
        active_trace = prev_active
        error(msg, 0)
    end
    local env = fenv or proto.env
    local native_env = false
    -- Only the root chunk needs a native Lua fenv for host getfenv/setfenv.
    -- Nested closures resolve getfenv/setfenv through closure_info instead.
    if set_native_env and setfenv then
        native_env = pcall(setfenv, closure, env)
    end
    info = upvals
    info[1] = proto
    info[2] = env
    info[3] = native_env
    info[4] = not set_native_env
    closure_info[closure] = info
    return closure
end

local function get_closure_env(fn)
    local info = closure_info[fn]
    if not info then
        return nil
    end
    if info[3] and getfenv then
        return getfenv(fn)
    end
    return info[2]
end

local function set_closure_env(fn, newenv)
    local info = closure_info[fn]
    if not info then
        return false
    end
    info[2] = newenv
    if info[3] and setfenv then
        info[3] = pcall(setfenv, fn, newenv)
    end
    return true
end

-- Sandbox-safe getfenv/setfenv. Both the CALLD special case and guest
-- pcall/xpcall route through these, so a native function environment (the
-- host _G) can never be reached from interpreted code.
sandbox_getfenv = function(arg, caller_env, frames, fi)
    if arg == nil then
        arg = 1
    end
    if type(arg) == "number" then
        if arg == 0 then
            if getfenv then
                local tenv = getfenv(0)
                if host_globals and tenv ~= host_globals then
                    return tenv
                end
            end
            if frames and frames.root_env then
                return frames.root_env
            end
            local root = frames and frames[1]
            return root and root.env or caller_env
        end
        if arg < 0 then
            error("bad argument #1 to 'getfenv' (invalid level)", 0)
        end
        local idx = fi - arg + 1
        if idx < 1 then
            error("bad argument #1 to 'getfenv' (invalid level)", 0)
        end
        return frames[idx].env
    elseif type(arg) == "function" then
        if closure_info[arg] then
            return get_closure_env(arg)
        end
        error("getfenv: native function environments are disabled", 0)
    end
    error("bad argument #1 to 'getfenv' (number or function expected)", 0)
end

sandbox_setfenv = function(target, newenv, frames, fi)
    if type(newenv) ~= "table" then
        error("bad argument #2 to 'setfenv' (table expected)", 0)
    end
    if type(target) == "number" then
        if target == 0 then
            -- Level 0 is the running thread's global environment: chunks
            -- loaded afterwards (without an explicit env) inherit it.
            if frames then
                frames.root_env = newenv
            end
            return nil, nil
        end
        if target < 0 then
            error("invalid level", 0)
        end
        local idx = fi - target + 1
        if idx < 1 then
            error("invalid level", 0)
        end
        local fr = frames[idx]
        set_closure_env(fr.cl, newenv)
        local new_e
        for j = 1, fi do
            if frames[j].cl == fr.cl then
                frames[j].env = newenv
                if j == fi then
                    new_e = newenv
                end
            end
        end
        return fr.cl, new_e
    elseif type(target) == "function" then
        if closure_info[target] then
            set_closure_env(target, newenv)
            local new_e
            for j = 1, fi do
                if frames[j].cl == target then
                    frames[j].env = newenv
                    if j == fi then
                        new_e = newenv
                    end
                end
            end
            return target, new_e
        end
        error("setfenv: native function environments are disabled", 0)
    end
    error("bad argument #1 to 'setfenv' (number or function expected)", 0)
end

-- The dispatch tree below compares raw opcode numbers. Adding an opcode means
-- extending exactly one leaf of that tree; keep the leaves at no more than five
-- exact tests so a hot instruction stays a few comparisons away.

-- A prototype whose body is only constant pushes followed by `RET n` is pure:
-- no arguments, upvalues, calls or allocations. Cache that on the prototype so
-- a call can hand back the constants without building a frame. This covers the
-- very common `function() return 1 end` / `function() return 1, 2 end`
-- accessors, including calls through table fields and upvalues that the
-- compile-time leaf inliner cannot see.
local function const_return_info(cp)
    local cached = cp.crets
    if cached then
        return cached
    end
    if cached == false then
        cp.crets = false
        return nil
    end
    local C, K = cp.code, cp.consts
    local n = #C
    local vals, nv = {}, 0
    local pc = 1
    while pc <= n do
        local op = C[pc]
        if op == 1 then
            nv = nv + 1
            vals[nv] = K[C[pc + 1]]
        elseif op == 2 then
            if C[pc + 3] ~= 0 then
                cp.crets = false
                return nil
            end
            nv = nv + 1
            vals[nv] = C[pc + 1] == 1
        elseif op == 3 then
            local cnt = C[pc + 1]
            if cnt < 1 then
                cp.crets = false
                return nil
            end
            for _ = 1, cnt do
                nv = nv + 1
                vals[nv] = nil
            end
        elseif op == 34 then
            if C[pc + 1] ~= nv then
                cp.crets = false
                return nil
            end
            local q = pc + 4
            if q <= n and C[q] == 34 and C[q + 1] == 0 then
                q = q + 4
            end
            if q <= n then
                cp.crets = false
                return nil
            end
            local info = { n = nv, vals = vals, cost = nv + 1 }
            cp.crets = info
            return info
        else
            cp.crets = false
            return nil
        end
        pc = pc + 4
    end
    cp.crets = false
    return nil
end

-- Straight-line functions whose body is only constants, locals, upvalue
-- reads/writes and numeric arithmetic can run without a frame. Upvalue writes
-- are deferred until the whole body succeeds, so a guard failure (a non-number
-- operand) falls back to the ordinary call path with no side effects.
local function raw_call_info(cp, host_mode)
    local key = host_mode and "raw_call_host" or "raw_call"
    local cached = cp[key]
    if cached ~= nil then
        return cached or nil
    end
    local function reject()
        cp[key] = false
        if cp.crets == false and cp.raw_call == false then cp.no_fast = true end
        return nil
    end
    if cp.isvararg or cp.numparams > 2 or not HOST_RAWGET then
        return reject()
    end
    local C, n = cp.rawcode, cp.rawncode
    if not C or not n then
        return reject()
    end
    local writes = 0
    local field_ops = false
    local pc = 1
    while pc <= n do
        local op = C[pc]
        if op == 50 then -- NOP
        elseif host_mode and op == 197 then -- CLEARREG (GC-only)
        elseif op == 1 or op == 2 then -- LOADK / LOADBOOL
            if op == 2 and C[pc + 3] ~= 0 then
                return reject()
            end
        elseif op == 3 then -- LOADNIL
        elseif op == 4 or op == 5 or op == 9 then -- GETLOCAL/SETLOCAL/GETUPVAL
        elseif op == 10 then -- SETUPVAL
            writes = writes + 1
            if writes > 2 then
                return reject()
            end
        elseif host_mode and op == 36 then
            -- NEWTABLE: a fresh table has no observable identity until the
            -- body succeeds, so a later guard failure can discard it.
        elseif op == 37 or op == 39 or op == 38 or op == 40 then
            if op == 37 or op == 39 then
                field_ops = true
            end
            if op == 39 or op == 40 then
                writes = writes + 1
                if writes > 2 then
                    return reject()
                end
            end
        elseif op >= 13 and op <= 18 then -- numeric arithmetic
        elseif op >= 23 and op <= 28 and host_mode then
            -- Comparisons. The interpreter only takes them for numbers, so
            -- no __eq/__lt metamethod can run and then be repeated by a
            -- fallback; anything else fails closed to run_closure.
        elseif op == 34 then -- RET
            local q = pc + 4
            if q <= n and C[q] == 34 and C[q + 1] == 0 then
                q = q + 4
            end
            if q <= n then
                return reject()
            end
            local info = { cost = (pc - 1) / 4 + 1 }
            -- Table field reads/writes already have a compact fused frame
            -- path (e.g. FIELD_ASSIGN_SELF); interpreting their raw sequence
            -- is slower past the short-body range in CALLD. Host entries pay
            -- a full frame, so a longer raw body still wins there.
            local cap = host_mode and 16 or (field_ops and 7 or 12)
            if info.cost > cap then
                return reject()
            end
            cp[key] = info
            return info
        else
            return reject()
        end
        pc = pc + 4
    end
    return reject()
end

local host_shape_info, host_shape_run
local function try_raw_call(cp, fci, nres, S, fpos, ret_sp, a, b,
                            maxDepth, fi, budget, maxReturns, host_mode)
    -- A callee whose whole body is `return <expression over params/constants>`
    -- evaluates as one host expression: no frame, no register window. Field
    -- reads are excluded so no metamethod or nil access can escape.
    local sh = cp.host_shape
    if sh == nil then sh = host_shape_info(cp) end
    if sh and (sh.kind == "expr" or sh.kind == "tree") and
       not sh.expr.fl and (not maxDepth or fi < maxDepth) then
        -- An arithmetic expression over non-numbers must raise from the
        -- ordinary frame, so the guest message and line stay identical.
        local e = sh.expr
        local numeric_args = true
        if sh.kind == "tree" then
            if sh.has_mod then
                numeric_args = false
            elseif sh.arith then
                numeric_args = type(a) == "number" and
                    (not sh.uses_b or type(b) == "number")
            end
        elseif e.op and e.op <= 18 then
            local l, r = e.l, e.r
            if l.l then
                numeric_args = type(l.l == 1 and a or b) == "number"
            else
                numeric_args = type(l.k) == "number"
            end
            if numeric_args then
                if r.l then
                    numeric_args = type(r.l == 1 and a or b) == "number"
                else
                    numeric_args = type(r.k) == "number"
                end
            end
        end
        local ok, v
        if numeric_args then ok, v = host_shape_run(sh, a, b) end
        if ok then
            if budget then
                budget = budget - 3
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            if maxReturns and maxReturns < 1 then
                return false
            end
            if nres == 0 then
                return true, ret_sp, budget
            end
            S[ret_sp + 1] = v
            if nres < 0 then
                return true, ret_sp + 1, budget
            end
            for j = 2, nres do
                S[ret_sp + j] = nil
            end
            return true, ret_sp + nres, budget
        end
    end
    local info
    if host_mode then
        info = cp.raw_call_host
        if info == nil then info = raw_call_info(cp, true) end
    else
        info = cp.raw_call
        if info == nil then info = raw_call_info(cp) end
    end
    if not info then
        return false
    end
    if maxDepth and fi >= maxDepth then
        return false
    end
    local C, K = cp.rawcode, cp.consts
    local base = fpos - 1
    local top = fpos + cp.maxreg - 1
    local np = cp.numparams
    if np >= 1 then S[fpos] = a end
    if np >= 2 then S[fpos + 1] = b end
    local pc = 1
    local w1t, w1k, w1v = nil, nil, nil
    local w2t, w2k, w2v = nil, nil, nil
    local nw = 0
    local nret
    local failed = false
    while true do
        local op = C[pc]
        if op == 9 then
            local cell = fci[C[pc + 1] + 4]
            local v
            if nw >= 1 and w1t == cell and w1k == nil then v = w1v
            elseif nw >= 2 and w2t == cell and w2k == nil then v = w2v
            else v = cell.v end
            top = top + 1
            S[top] = v
            pc = pc + 4
        elseif op == 10 then
            local cell = fci[C[pc + 1] + 4]
            local v = S[top]
            S[top] = nil
            top = top - 1
            if nw >= 1 and w1t == cell and w1k == nil then
                w1v = v
            elseif nw >= 2 and w2t == cell and w2k == nil then
                w2v = v
            else
                nw = nw + 1
                if nw == 1 then
                    w1t, w1k, w1v = cell, nil, v
                elseif nw == 2 then
                    w2t, w2k, w2v = cell, nil, v
                else
                    failed = true; break
                end
            end
            pc = pc + 4
        elseif op == 4 then
            top = top + 1
            S[top] = S[base + C[pc + 1]]
            pc = pc + 4
        elseif op == 5 then
            S[base + C[pc + 1]] = S[top]
            S[top] = nil
            top = top - 1
            pc = pc + 4
        elseif op == 1 then
            top = top + 1
            S[top] = K[C[pc + 1]]
            pc = pc + 4
        elseif op >= 13 and op <= 18 then
            local y = S[top]
            local x = S[top - 1]
            if type(x) ~= "number" or type(y) ~= "number" then
                failed = true; break
            end
            S[top] = nil
            top = top - 1
            if op == 13 then S[top] = x + y
            elseif op == 14 then S[top] = x - y
            elseif op == 15 then S[top] = x * y
            elseif op == 16 then S[top] = x / y
            elseif op == 17 then S[top] = x % y
            else S[top] = x ^ y end
            pc = pc + 4
        elseif op >= 23 and op <= 28 then
            -- Host-entry comparisons: numbers only, so no metamethod can
            -- run and then be repeated by a fallback.
            local y = S[top]
            local x = S[top - 1]
            if type(x) ~= "number" or type(y) ~= "number" then
                failed = true; break
            end
            S[top] = nil
            top = top - 1
            if op == 23 then S[top] = x == y
            elseif op == 24 then S[top] = x ~= y
            elseif op == 25 then S[top] = x < y
            elseif op == 26 then S[top] = x <= y
            elseif op == 27 then S[top] = x > y
            else S[top] = x >= y end
            pc = pc + 4
        elseif op == 36 then
            top = top + 1
            S[top] = {}
            pc = pc + 4
        elseif op == 40 then
            local val = S[top]
            S[top] = nil
            top = top - 1
            local t = S[base + C[pc + 1]]
            local key = S[base + C[pc + 2]]
            if key == nil or key ~= key or type(t) ~= "table" then
                failed = true; break
            end
            if HOST_RAWGET(t, key) == nil and getmetatable(t) ~= nil then
                failed = true; break
            end
            if nw >= 1 and w1t == t and w1k == key then
                w1v = val
            elseif nw >= 2 and w2t == t and w2k == key then
                w2v = val
            else
                nw = nw + 1
                if nw == 1 then
                    w1t, w1k, w1v = t, key, val
                elseif nw == 2 then
                    w2t, w2k, w2v = t, key, val
                else
                    failed = true; break
                end
            end
            pc = pc + 4
        elseif op == 37 then
            local key = K[C[pc + 1]]
            local t = S[top]
            if type(t) ~= "table" then
                failed = true; break
            end
            local v
            if nw >= 1 and w1t == t and w1k == key then
                v = w1v
            elseif nw >= 2 and w2t == t and w2k == key then
                v = w2v
            else
                v = HOST_RAWGET(t, key)
                if v == nil then
                    failed = true; break
                end
            end
            S[top] = v
            pc = pc + 4
        elseif op == 39 then
            local key = K[C[pc + 2]]
            local t = S[base + C[pc + 1]]
            local v = S[top]
            S[top] = nil
            top = top - 1
            if type(t) ~= "table" then
                failed = true; break
            end
            if HOST_RAWGET(t, key) == nil and getmetatable(t) ~= nil then
                failed = true; break
            end
            if nw >= 1 and w1t == t and w1k == key then
                w1v = v
            elseif nw >= 2 and w2t == t and w2k == key then
                w2v = v
            else
                nw = nw + 1
                if nw == 1 then
                    w1t, w1k, w1v = t, key, v
                elseif nw == 2 then
                    w2t, w2k, w2v = t, key, v
                else
                    failed = true; break
                end
            end
            pc = pc + 4
        elseif op == 38 then
            local key = S[top]
            S[top] = nil
            top = top - 1
            local t = S[top]
            if key == nil or key ~= key or type(t) ~= "table" then
                failed = true; break
            end
            local v
            if nw >= 1 and w1t == t and w1k == key then
                v = w1v
            elseif nw >= 2 and w2t == t and w2k == key then
                v = w2v
            else
                v = HOST_RAWGET(t, key)
                if v == nil then
                    failed = true; break
                end
            end
            S[top] = v
            pc = pc + 4
        elseif op == 2 then
            top = top + 1
            S[top] = C[pc + 1] == 1
            pc = pc + 4
        elseif op == 3 then
            local cnt = C[pc + 1]
            for _ = 1, cnt do
                top = top + 1
                S[top] = nil
            end
            pc = pc + 4
        elseif op == 50 or op == 197 then
            pc = pc + 4
        elseif op == 34 then
            nret = C[pc + 1]
            break
        else
            failed = true; break
        end
    end
    if failed then
        return false
    end

    if budget then
        budget = budget - info.cost
        if budget <= 0 then
            if host_mode then return false end
            error("instruction limit exceeded", 0)
        end
    end
    if maxReturns and nret > maxReturns then
        if host_mode then return false end
        error("too many return values", 0)
    end
    if nw >= 1 then
        if w1k == nil then w1t.v = w1v else HOST_RAWSET(w1t, w1k, w1v) end
    end
    if nw >= 2 then
        if w2k == nil then w2t.v = w2v else HOST_RAWSET(w2t, w2k, w2v) end
    end
    local src = top - nret + 1
    if nres == 0 then
        top = ret_sp
    elseif nres < 0 then
        for j = 1, nret do S[ret_sp + j] = S[src + j - 1] end
        top = ret_sp + nret
    else
        for j = 1, nres do
            if j <= nret then S[ret_sp + j] = S[src + j - 1]
            else S[ret_sp + j] = nil end
        end
        top = ret_sp + nres
    end
    return true, top, budget
end

-- Fixed host-side templates for the tiny expression bodies that dominate
-- host -> guest callbacks (comparators, metamethods). The raw interpreter
-- below is generic but still pays a branch per raw instruction; a recognised
-- shape executes as one host expression. Anything the guards do not prove
-- side-effect-free falls back to run_closure, so metamethods are never run
-- twice.
function host_shape_info(cp)
    local cached = cp.host_shape
    if cached ~= nil then return cached or nil end
    cp.host_shape = false
    if cp.isvararg or cp.numparams > 2 then return nil end
    local C, K = cp.rawcode, cp.consts
    local n = cp.rawncode
    if not C or not n or n > 64 then return nil end
    local code, m = {}, 0
    for pc = 1, n, 4 do
        local op = C[pc]
        if op ~= 50 and op ~= 197 then
            m = m + 1
            code[m] = { op, C[pc + 1], C[pc + 2], C[pc + 3] }
        end
    end
    local function atom(i)
        local e = code[i]
        if not e then return nil end
        local base
        if e[1] == 4 then
            if e[2] < 1 or e[2] > cp.numparams then return nil end
            base = { l = e[2] }
        elseif e[1] == 1 then
            base = { k = K[e[2]] }
        elseif e[1] == 2 and e[4] == 0 then
            base = { k = e[2] == 1 }
        else
            return nil
        end
        local f = code[i + 1]
        if f and f[1] == 37 then
            if not base.l then return nil end
            return { fl = base.l, fk = K[f[2]] }, i + 2
        end
        return base, i + 1
    end
    local function binop(e)
        if not e then return nil end
        local op = e[1]
        if (op >= 13 and op <= 18) or (op >= 23 and op <= 28) then
            return op
        end
        return nil
    end
    local function value_expr(i)
        local l, j = atom(i)
        if not l then return nil end
        local r, k = atom(j)
        if not r then return l, j, nil end
        local op = binop(code[k])
        if not op then return nil end
        return { op = op, l = l, r = r }, k + 1, op
    end

    -- `{ field = <expr> }` constructor.
    if code[1] and code[1][1] == 36 and code[2] and code[2][1] == 5 then
        local treg = code[2][2]
        local expr, i = value_expr(3)
        if not expr then return nil end
        local sf = code[i]
        if not sf or sf[1] ~= 39 or sf[2] ~= treg then return nil end
        local gl = code[i + 1]
        if not gl or gl[1] ~= 4 or gl[2] ~= treg then return nil end
        local rt = code[i + 2]
        if not rt or rt[1] ~= 34 or rt[2] ~= 1 then return nil end
        local tail = code[i + 3]
        if tail and not (tail[1] == 34 and tail[2] == 0) then return nil end
        local info = { kind = "table1", key = K[sf[3]], expr = expr }
        cp.host_shape = info
        return info
    end

    local expr, i = value_expr(1)
    if expr then
        local rt = code[i]
        if rt and rt[1] == 34 and rt[2] == 1 then
            local tail = code[i + 1]
            if not tail or (tail[1] == 34 and tail[2] == 0) then
                local info = { kind = "expr", expr = expr }
                cp.host_shape = info
                return info
            end
        end
    end

    -- General postfix expression: the raw code pushes atoms and applies
    -- binary operators, so `x * 2 + 1` is `x 2 * 1 +`. Only parameters and
    -- numeric constants are allowed (no field reads, no calls), which keeps
    -- the evaluation total and side-effect free.
    local stack, at, ops = {}, 1, 0
    local arith, uses_b, ok, has_mod = false, false, true, false
    while true do
        local op = binop(code[at])
        if op then
            local r, l = stack[#stack], stack[#stack - 1]
            if not l or not r then ok = false break end
            if op <= 18 then arith = true end
            if op == 17 then has_mod = true end
            stack[#stack - 1] = { op = op, l = l, r = r }
            stack[#stack] = nil
            ops = ops + 1
            if ops > 6 then ok = false break end
            at = at + 1
        elseif code[at] and code[at][1] == 34 then
            break
        else
            local node, j = atom(at)
            if not node then ok = false break end
            if node.fl or (node.l and node.l > cp.numparams) then
                ok = false
                break
            end
            if node.l == 2 then uses_b = true end
            if node.k ~= nil then
                if arith and type(node.k) ~= "number" then
                    ok = false
                    break
                end
            end
            stack[#stack + 1] = node
            at = j
        end
    end
    if not ok or #stack ~= 1 or ops < 2 then return nil end
    local rt = code[at]
    if not rt or rt[1] ~= 34 or rt[2] ~= 1 then return nil end
    local tail = code[at + 1]
    if tail and not (tail[1] == 34 and tail[2] == 0) then return nil end
    local root = stack[1]
    if arith then
        local function constants_ok(e)
            if e.op then return constants_ok(e.l) and constants_ok(e.r) end
            return e.l ~= nil or type(e.k) == "number"
        end
        if not constants_ok(root) then return nil end
    end

    local function compile(e)
        if e.op then
            local l, r = compile(e.l), compile(e.r)
            local op = e.op
            if op == 13 then return function(a, b) return l(a, b) + r(a, b) end
            elseif op == 14 then return function(a, b) return l(a, b) - r(a, b) end
            elseif op == 15 then return function(a, b) return l(a, b) * r(a, b) end
            elseif op == 16 then return function(a, b) return l(a, b) / r(a, b) end
            elseif op == 17 then return function(a, b) return l(a, b) % r(a, b) end
            elseif op == 18 then return function(a, b) return l(a, b) ^ r(a, b) end
            elseif op == 23 then return function(a, b) return l(a, b) == r(a, b) end
            elseif op == 24 then return function(a, b) return l(a, b) ~= r(a, b) end
            elseif op == 25 then return function(a, b) return l(a, b) < r(a, b) end
            elseif op == 26 then return function(a, b) return l(a, b) <= r(a, b) end
            elseif op == 27 then return function(a, b) return l(a, b) > r(a, b) end
            else return function(a, b) return l(a, b) >= r(a, b) end end
        end
        if e.l then
            local p = e.l
            if p == 1 then return function(a) return a end end
            return function(a, b) return b end
        end
        local k = e.k
        return function() return k end
    end
    local info = { kind = "tree", expr = root, ops = ops, arith = arith,
                   uses_b = uses_b, has_mod = has_mod, fn = compile(root) }
    cp.host_shape = info
    return info
end

function host_shape_run(info, a, b)
    if info.fn then return true, info.fn(a, b) end
    local expr = info.expr
    if not expr.op then
        local o = expr
        local v
        if o.l then
            v = o.l == 1 and a or b
        elseif o.k ~= nil then
            v = o.k
        else
            local t = o.fl == 1 and a or b
            if type(t) ~= "table" then return false end
            v = HOST_RAWGET(t, o.fk)
            if v == nil then return false end
        end
        if info.kind == "table1" then
            return true, { [info.key] = v }
        end
        return true, v
    end
    local l, r = expr.l, expr.r
    local x, y
    if l.l then
        x = l.l == 1 and a or b
    elseif l.k ~= nil then
        x = l.k
    else
        local t = l.fl == 1 and a or b
        if type(t) ~= "table" then return false end
        x = HOST_RAWGET(t, l.fk)
        if x == nil then return false end
    end
    if r.l then
        y = r.l == 1 and a or b
    elseif r.k ~= nil then
        y = r.k
    else
        local t = r.fl == 1 and a or b
        if type(t) ~= "table" then return false end
        y = HOST_RAWGET(t, r.fk)
        if y == nil then return false end
    end
    local op = expr.op
    local v
    if op and type(x) == "number" and type(y) == "number" then
        if op == 13 then v = x + y
        elseif op == 14 then v = x - y
        elseif op == 15 then v = x * y
        elseif op == 16 then v = x / y
        elseif op == 17 then v = x % y
        elseif op == 18 then v = x ^ y
        elseif op == 23 then v = x == y
        elseif op == 24 then v = x ~= y
        elseif op == 25 then v = x < y
        elseif op == 26 then v = x <= y
        elseif op == 27 then v = x > y
        else v = x >= y end
    elseif op and op >= 23 and type(x) == "string" and type(y) == "string" then
        if op == 23 then v = x == y
        elseif op == 24 then v = x ~= y
        elseif op == 25 then v = x < y
        elseif op == 26 then v = x <= y
        elseif op == 27 then v = x > y
        else v = x >= y end
    else
        return false
    end
    if info.kind == "table1" then
        return true, { [info.key] = v }
    end
    return true, v
end

-- Host-entry fast path. The wrapper in make_closure calls this before taking
-- the ordinary run_closure route: a constant-return body needs no frame, a
-- recognised expression runs as host code, and other short straight-line
-- bodies use the scratch stack. Limits are checked before committing so a
-- violation falls back to run_closure, which raises it with the proper source
-- line. Results are staged in host_S; the caller returns exactly `n` values.
host_fast = function(info, nargs, a1, a2)
    local cp = info[1]
    if cp.host_fast_off then return false end
    local limits = cp.limits or {}
    if limits.maxArgs and nargs > limits.maxArgs then
        return false
    end
    local limRet = limits.maxReturns
    local limStack = limits.maxStack
    if limStack and cp.maxreg > limStack then
        return false
    end
    local budget = limits.maxInstructions
    if budget == math.huge then budget = nil end

    local cret = cp.crets
    if cret == nil then cret = const_return_info(cp) end
    if cret then
        if budget and cret.cost >= budget then
            return false
        end
        if limRet and cret.n > limRet then
            return false
        end
        for j = 1, cret.n do
            host_S[j] = cret.vals[j]
        end
        host_fast_hits = host_fast_hits + 1
        return true, cret.n
    end

    local sh = cp.host_shape
    if sh == nil then sh = host_shape_info(cp) end
    if sh and (not limRet or limRet >= 1) then
        local ok, v = host_shape_run(sh, a1, a2)
        if ok then
            -- Prepare the wrapper for the next host entry: a pure
            -- two-parameter comparison is answered inline, other shapes call
            -- host_shape_run directly. Both were fully checked above, so the
            -- limits and shape preamble are not repeated per call.
            if cp.host_fast_code == nil and cp.host_fast_shape_fn == nil then
                local e = sh.expr
                local l, r = e and e.l, e and e.r
                if l and r and l.l == 1 and r.l == 2 and e.op and
                   e.op >= 23 and e.op <= 28 then
                    cp.host_fast_code = e.op
                else
                    cp.host_fast_shape_fn = function(a, b)
                        local sok, sv = host_shape_run(sh, a, b)
                        if sok then return sv, true end
                        return nil, false
                    end
                end
            end
            host_S[1] = v
            host_fast_hits = host_fast_hits + 1
            return true, 1
        end
    end

    local ok, top = try_raw_call(cp, info, -1, host_S, 1, 0, a1, a2,
        nil, 1, budget, limRet, true)
    if ok then
        host_fast_hits = host_fast_hits + 1
        return true, top
    end
    if cp.crets == false and cp.host_shape == false and
       cp.raw_call_host == false then
        -- Every host fast path is statically impossible for this prototype;
        -- stop paying the wrapper checks on future host entries.
        cp.host_fast_off = true
    end
    return false
end

-- Some self tail recursion is a single compare at the entry plus a tail call
-- back to the same function; the loop body has no other side effects. Record
-- that shape once so the tail-call handler can run the remaining iterations
-- in host code and leave only the final exit path to the VM.
local function tail_loop_info(cp)
    local cached = cp.tail_loop
    if cached ~= nil then return cached or nil end
    cp.tail_loop = false
    if cp.isvararg or cp.numparams ~= 3 or cp.maxreg < 3 then
        return nil
    end
    local C = cp.code
    local n = #C
    local entry = cp.entry or 1
    if entry + 4 > n or C[entry] ~= FOP.JMPF_CMP_RR then
        return nil
    end
    local target = C[entry + 3]
    local cmp = C[entry + 4]
    if target < 1 or target + 16 > n or C[target] ~= FOP.TAIL_CALL_UV3 or
       cmp < 23 or cmp > 28 then
        return nil
    end
    local ra, rb = C[entry + 1], C[entry + 2]
    if ra < 1 or ra > 3 or rb < 1 or rb > 3 then return nil end
    for i = 1, 3 do
        local at = target + 8 + (i - 1) * 3
        local kind, d1, d2 = C[at], C[at + 1], C[at + 2]
        if kind == 0 then
            if d1 < 1 or d1 > 3 then return nil end
        elseif kind == 1 then
            if type(cp.consts[d1]) ~= "number" then return nil end
        elseif kind >= 13 and kind <= 18 then
            if d1 == 0 or d2 == 0 then return nil end
            if d1 > 0 and (d1 < 1 or d1 > 3) then return nil end
            if d2 > 0 and (d2 < 1 or d2 > 3) then return nil end
            if d1 < 0 and type(cp.consts[-d1]) ~= "number" then
                return nil
            end
            if d2 < 0 and type(cp.consts[-d2]) ~= "number" then
                return nil
            end
        else
            return nil
        end
    end
    local info = { pc = target, entry = entry, cmp = cmp, ra = ra, rb = rb }
    cp.tail_loop = info
    return info
end

-- Collatz-style numeric back-edge: `while n ~= 1 do if n % 2 == 0 then
-- n = n / 2 else n = n * 3 + 1 end; steps = steps + 1 end`. The body shape is
-- checked once at the back-edge; the remaining iterations then run in one host
-- loop. Anything non-numeric or differently shaped keeps the ordinary body.
local function collatz_info(p, pc)
    if p.collatz_pc == pc then return p.collatz or nil end
    p.collatz_pc = pc
    p.collatz = false
    local C, K = p.code, p.consts
    local body = C[pc + 3]
    if body < 1 or body >= pc or C[body] ~= FOP.JMPF_MOD_EQ_K then
        return nil
    end
    local nreg = C[pc + 1]
    if C[body + 1] ~= nreg then return nil end
    local nval = K[C[pc + 2]]
    if nval ~= 1 then return nil end
    local sawmul, sawdiv, stepreg = false, false, nil
    for q = body, pc - 4, 4 do
        local op = C[q]
        if op == FOP.ASSIGN_MUL_ADD_K and C[q + 1] == nreg and
           C[q + 2] == nreg and type(K[C[q + 3]]) == "number" and
           K[C[q + 3]] == 3 and K[C[q + 4]] == 1 then
            sawmul = true
        elseif op == FOP.ASSIGN_RK and C[q + 1] == nreg and
               C[q + 4] == 16 and K[C[q + 2]] == 2 then
            sawdiv = true
        elseif op == FOP.ASSIGN_RK and C[q + 4] == 13 and
               C[q + 1] ~= nreg and K[C[q + 2]] == 1 then
            stepreg = C[q + 1]
        end
    end
    if not sawmul or not sawdiv or not stepreg then return nil end
    local info = { n = nreg, steps = stepreg, body = body, nval = nval }
    p.collatz = info
    return info
end

-- Whole-loop runner for a branchy numeric-for whose body is
-- `if i % k == c then acc = acc <op1> i else acc = acc <op2> i end`.
-- Recognised shape (offsets from body start b):
--   b:      JMPF_MOD_EQ_K (119), reg=loopvar, K[b+2]=modulus, K[b+3]=cmp
--   b+24:   ASSIGN_RR (154) then-arm, dest=acc, src=loopvar, op at b+28
--   b+40:   JMP (32) -> pc (back-edge)
--   b+44:   ASSIGN_RR (154) else-arm, dest=acc, src=loopvar, op at b+48
--   b+60:   == pc (FORLOOP_MOV back-edge)
-- Cached per prototype/pc so non-matching loops pay one table read.
local function branchy_parity_info(p, pc)
    if p.branchy_pc == pc then return p.branchy or nil end
    p.branchy_pc = pc
    p.branchy = false
    local C, K = p.code, p.consts
    local b = C[pc + 3]
    if not b or b < 1 or b + 60 ~= pc or C[b] ~= 119 or
       C[b + 24] ~= 154 or C[b + 40] ~= 32 or C[b + 44] ~= 154 then
        return nil
    end
    if C[b + 25] ~= C[b + 45] or C[b + 26] ~= C[b + 46] then
        return nil
    end
    local var = C[pc + 2]
    if C[b + 26] ~= var or C[b + 1] ~= var then
        return nil
    end
    if C[b + 41] ~= pc or C[b + 14] ~= b + 44 then
        return nil
    end
    local op1, op2 = C[b + 28], C[b + 48]
    if op1 < 13 or op1 > 18 or op2 < 13 or op2 > 18 then
        return nil
    end
    local mk, mc = K[C[b + 2]], K[C[b + 3]]
    if type(mk) ~= "number" or type(mc) ~= "number" or mk == 0 then
        return nil
    end
    local info = { acc = C[b + 25], op1 = op1, op2 = op2,
                   mk = mk, mc = mc, b = b }
    p.branchy = info
    return info
end

-- Whole-loop runner for a numeric `for` whose body is
--   if i % k == c then t[i] = <value> else t[i] = <value> end
-- The arms are plain table stores (direct SETINDEX_RR/RK, or an
-- INDEX_TARGET_PREP + one arithmetic value op + SETTABLE sequence). The
-- recogniser is intentionally narrow: anything with a metatable, another
-- condition shape, extra statements or more than one value operation keeps
-- the ordinary body, which then also preserves metamethod order.
local store_value_ops = {
    [58] = { 13, 0 }, [59] = { 13, 1 },
    [60] = { 14, 0 }, [61] = { 14, 1 },
    [62] = { 15, 0 }, [63] = { 15, 1 },
    [64] = { 16, 0 }, [65] = { 16, 1 },
    [66] = { 17, 0 }, [67] = { 17, 1 },
    [68] = { 18, 0 }, [69] = { 18, 1 },
}

local function parse_store_arm(C, K, a)
    local op = C[a]
    if op == 91 or op == 92 then
        local treg, key = C[a + 1], C[a + 2]
        local vd
        if op == 91 then vd = { r1 = C[a + 3] }
        else vd = { k1 = K[C[a + 3]] } end
        return { next = a + 24, treg = treg, key = key, v = vd }
    end
    if op ~= 240 then return nil end
    local treg, key, stagek, staget = C[a + 1], C[a + 2], C[a + 3], C[a + 4]
    local vp = a + 16
    local vop = C[vp]
    local vd, span
    if vop == 4 then
        vd, span = { r1 = C[vp + 1] }, 4
    elseif vop == 1 then
        vd, span = { k1 = K[C[vp + 1]] }, 4
    else
        local vi = store_value_ops[vop]
        if not vi then return nil end
        if vi[2] == 0 then
            vd = { op = vi[1], r1 = C[vp + 1], r2 = C[vp + 2] }
        else
            vd = { op = vi[1], r1 = C[vp + 1], k2 = K[C[vp + 2]] }
        end
        span = 12
    end
    local sp = vp + span
    if C[sp] ~= 40 or C[sp + 1] ~= staget or C[sp + 2] ~= stagek then
        return nil
    end
    return {
        next = sp + 4, treg = treg, key = key, v = vd,
        stagek = stagek, staget = staget,
    }
end

local function branchy_store_info(p, pc)
    if p.store_pc == pc then return p.store or nil end
    p.store_pc = pc
    p.store = false
    local C, K = p.code, p.consts
    local n = #C
    if C[pc] ~= 110 then return nil end
    local b = C[pc + 3]
    if not b or b < 1 or b >= pc then return nil end
    local ctrl, var = C[pc + 1], C[pc + 2]
    local cond = C[b]
    local ckind, cmp, ck, mk, mc, ta, fa
    if cond == 119 then
        if C[b + 1] ~= var then return nil end
        mk, mc = K[C[b + 2]], K[C[b + 3]]
        if type(mk) ~= "number" or type(mc) ~= "number" or mk == 0 then
            return nil
        end
        ckind, ta, fa = 1, b + 24, C[b + 14]
    elseif cond == 152 then
        if C[b + 1] ~= var then return nil end
        cmp, ck = C[b + 4], K[C[b + 2]]
        if cmp < 23 or cmp > 28 or type(ck) ~= "number" then return nil end
        ckind, ta, fa = 2, b + 16, C[b + 3]
    else
        return nil
    end
    if not ta or not fa or ta < 1 or ta > n or fa < 1 or fa > n then
        return nil
    end
    local function reg_ok(reg)
        return reg < ctrl or reg > ctrl + 2
    end
    local function arm_ok(arm)
        if not arm or arm.key ~= var then return false end
        if arm.treg == var or not reg_ok(arm.treg) then return false end
        if arm.stagek and
           (arm.treg == arm.stagek or arm.treg == arm.staget) then
            return false
        end
        local vd = arm.v
        local function src_ok(r)
            if not r or r == var then return true end
            if not reg_ok(r) then return false end
            if arm.stagek and (r == arm.stagek or r == arm.staget) then
                return false
            end
            return true
        end
        if vd.r1 and not src_ok(vd.r1) then return false end
        if vd.r2 and not src_ok(vd.r2) then return false end
        if vd.op and vd.k2 ~= nil and type(vd.k2) ~= "number" then
            return false
        end
        return true
    end
    local tarm = parse_store_arm(C, K, ta)
    if not arm_ok(tarm) then return nil end
    local te = tarm.next
    while te <= n and (C[te] == 197 or C[te] == 50) do te = te + 4 end
    if te > n or C[te] ~= 32 or C[te + 1] ~= pc or fa ~= te + 4 then
        return nil
    end
    local farm = parse_store_arm(C, K, fa)
    if not arm_ok(farm) then return nil end
    local fe = farm.next
    while fe <= n and (C[fe] == 197 or C[fe] == 50) do fe = fe + 4 end
    if fe ~= pc or C[pc + 3] ~= b then return nil end
    local info = {
        b = b, ckind = ckind, cmp = cmp, ck = ck, mk = mk, mc = mc,
        var = var, tarm = tarm, farm = farm,
    }
    p.store = info
    return info
end

local function run_branchy_store(si, S, base, r, varreg, idx, step, limit,
                                 budget, trace, pc)
    local j = idx
    local last = idx - step
    local ta, fa = si.tarm, si.farm
    local tt = S[base + ta.treg]
    local ft = S[base + fa.treg]
    if type(tt) ~= "table" or getmetatable(tt) ~= nil or
       type(ft) ~= "table" or getmetatable(ft) ~= nil then
        S[r] = idx
        S[varreg] = idx
        trace[1] = si.b
        return false, si.b, budget
    end
    local function pre_ok(arm)
        local vd = arm.v
        if not vd.op then return true end
        if vd.r1 ~= si.var and type(S[base + vd.r1]) ~= "number" then
            return false
        end
        if vd.r2 and vd.r2 ~= si.var and
           type(S[base + vd.r2]) ~= "number" then
            return false
        end
        return true
    end
    if not pre_ok(ta) or not pre_ok(fa) then
        S[r] = idx
        S[varreg] = idx
        trace[1] = si.b
        return false, si.b, budget
    end
    while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
        local cond
        if si.ckind == 1 then
            cond = j % si.mk == si.mc
        else
            local cmp = si.cmp
            if cmp == 23 then cond = j == si.ck
            elseif cmp == 24 then cond = j ~= si.ck
            elseif cmp == 25 then cond = j < si.ck
            elseif cmp == 26 then cond = j <= si.ck
            elseif cmp == 27 then cond = j > si.ck
            else cond = j >= si.ck end
        end
        local arm = cond and ta or fa
        local vd = arm.v
        local val
        if vd.k1 ~= nil then
            val = vd.k1
        elseif vd.r1 then
            local x = vd.r1 == si.var and j or S[base + vd.r1]
            if vd.op then
                local y = vd.k2
                if vd.r2 then
                    y = vd.r2 == si.var and j or S[base + vd.r2]
                end
                if type(x) ~= "number" or type(y) ~= "number" then
                    S[r] = j
                    S[varreg] = j
                    trace[1] = si.b
                    return false, si.b, budget
                end
                if vd.op == 13 then val = x + y
                elseif vd.op == 14 then val = x - y
                elseif vd.op == 15 then val = x * y
                elseif vd.op == 16 then val = x / y
                elseif vd.op == 17 then val = x % y
                else val = x ^ y end
            else
                val = x
            end
        end
        if cond then tt[j] = val else ft[j] = val end
        S[varreg] = j
        last = j
        j = j + step
        if budget then
            budget = budget - 1
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
    end
    S[r] = last
    S[varreg] = last
    return true, pc + 4, budget
end

-- Whole-loop runner for a numeric `for` whose body became a branchy value
-- after compile-time inlining:
--
--   s = s + f(i)   where f(x) = if x % k == c then <expr1> else <expr2> end
--
-- The inlined condition feeds two small value expressions and a merge
-- `s = s <op> value`. Both arms must be one push plus optional stack ops and
-- the merge must be a plain numeric op + SETLOCAL immediately before the
-- FORLOOP_MOV back-edge. Anything else keeps the ordinary body.
local function parse_value_expr(C, K, a)
    local op = C[a]
    local e, p
    if op == 4 then
        e, p = { r = C[a + 1] }, a + 4
    elseif op == 1 then
        e, p = { k = K[C[a + 1]] }, a + 4
    elseif store_value_ops[op] then
        local vi = store_value_ops[op]
        if vi[2] == 0 then
            e = { op = vi[1], x = { r = C[a + 1] }, y = { r = C[a + 2] } }
        else
            e = { op = vi[1], x = { r = C[a + 1] }, y = { k = K[C[a + 2]] } }
        end
        p = a + 12
    elseif op == 164 then
        if C[a + 4] < 13 or C[a + 4] > 18 then return nil end
        e = { op = C[a + 4], x = { k = K[C[a + 1]] },
              y = { r = C[a + 2] } }
        p = a + 12
    else
        return nil
    end
    while true do
        local op2 = C[p]
        if op2 == 166 then
            if C[p + 4] < 13 or C[p + 4] > 18 then return nil end
            e = { op = C[p + 4], x = e, y = { k = K[C[p + 1]] } }
            p = p + 8
        elseif op2 == 165 then
            if C[p + 4] < 13 or C[p + 4] > 18 then return nil end
            e = { op = C[p + 4], x = e, y = { r = C[p + 1] } }
            p = p + 8
        else
            break
        end
    end
    return e, p
end

local function eval_value_expr(v, j, var, S, base)
    if v.r then
        return true, v.r == var and j or S[base + v.r]
    end
    if v.k ~= nil then
        return true, v.k
    end
    local ok, x = eval_value_expr(v.x, j, var, S, base)
    if not ok then return false end
    local ok2, y = eval_value_expr(v.y, j, var, S, base)
    if not ok2 then return false end
    if type(x) ~= "number" or type(y) ~= "number" then return false end
    if v.op == 13 then return true, x + y
    elseif v.op == 14 then return true, x - y
    elseif v.op == 15 then return true, x * y
    elseif v.op == 16 then return true, x / y
    elseif v.op == 17 then return true, x % y
    else return true, x ^ y end
end

local function branchy_expr_info(p, pc)
    if p.expr_pc == pc then return p.expr or nil end
    p.expr_pc = pc
    p.expr = false
    local C, K = p.code, p.consts
    local n = #C
    if C[pc] ~= 110 then return nil end
    local ctrl, var = C[pc + 1], C[pc + 2]
    if var >= ctrl and var <= ctrl + 2 then return nil end
    local body = C[pc + 3]
    if not body or body < 1 or body >= pc then return nil end
    local q = body
    while q <= n and C[q] == 50 do q = q + 4 end
    if C[q] == 52 then
        if C[q + 1] ~= var or C[q + 2] ~= ctrl then return nil end
        q = q + 8
        while q <= n and C[q] == 50 do q = q + 4 end
    end
    if C[q] ~= 4 then return nil end
    local acc = C[q + 1]
    if acc == var or (acc >= ctrl and acc <= ctrl + 2) then return nil end
    local b = q + 4
    if b >= pc then return nil end
    local cond = C[b]
    local ckind, cmp, ck, mk, mc, ta, fa
    if cond == 119 then
        if C[b + 1] ~= var then return nil end
        mk, mc = K[C[b + 2]], K[C[b + 3]]
        if type(mk) ~= "number" or type(mc) ~= "number" or mk == 0 then
            return nil
        end
        ckind, ta, fa = 1, b + 24, C[b + 14]
    elseif cond == 152 then
        if C[b + 1] ~= var then return nil end
        cmp, ck = C[b + 4], K[C[b + 2]]
        if cmp < 23 or cmp > 28 or type(ck) ~= "number" then return nil end
        ckind, ta, fa = 2, b + 16, C[b + 3]
    else
        return nil
    end
    if not ta or not fa or ta < 1 or ta > n or fa < 1 or fa > n then
        return nil
    end
    local function expr_ok(v)
        if v.r then
            return v.r < ctrl or v.r > ctrl + 2
        end
        if v.k ~= nil then return true end
        return expr_ok(v.x) and expr_ok(v.y)
    end
    local texpr, tp = parse_value_expr(C, K, ta)
    if not texpr or not expr_ok(texpr) then return nil end
    local merge = pc - 8
    if merge < 1 or C[pc - 4] ~= 5 or C[pc - 3] ~= acc then return nil end
    local mop = C[merge]
    if mop < 13 or mop > 18 then return nil end
    while tp <= n and C[tp] == 32 do
        if C[tp + 1] ~= merge then return nil end
        tp = tp + 4
    end
    if tp ~= fa then return nil end
    local fexpr, fp = parse_value_expr(C, K, fa)
    if not fexpr or not expr_ok(fexpr) or fp ~= merge then return nil end
    local info = {
        body = body, b = b, ckind = ckind, cmp = cmp, ck = ck,
        mk = mk, mc = mc, var = var, acc = acc, mop = mop,
        texpr = texpr, fexpr = fexpr,
    }
    p.expr = info
    return info
end

local function run_branchy_expr(ei, S, base, r, varreg, idx, step, limit,
                                budget, trace, pc)
    local j = idx
    local last = j - step
    local acc = S[base + ei.acc]
    if type(acc) ~= "number" then
        S[r] = j
        S[varreg] = j
        trace[1] = ei.body
        return false, ei.body, budget
    end
    trace[1] = ei.body
    while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
        local cond
        if ei.ckind == 1 then
            cond = j % ei.mk == ei.mc
        else
            local cmp = ei.cmp
            if cmp == 23 then cond = j == ei.ck
            elseif cmp == 24 then cond = j ~= ei.ck
            elseif cmp == 25 then cond = j < ei.ck
            elseif cmp == 26 then cond = j <= ei.ck
            elseif cmp == 27 then cond = j > ei.ck
            else cond = j >= ei.ck end
        end
        local ok, val = eval_value_expr(cond and ei.texpr or ei.fexpr,
            j, ei.var, S, base)
        if not ok or type(val) ~= "number" then
            S[r] = j
            S[varreg] = j
            trace[1] = ei.body
            return false, ei.body, budget
        end
        if ei.mop == 13 then acc = acc + val
        elseif ei.mop == 14 then acc = acc - val
        elseif ei.mop == 15 then acc = acc * val
        elseif ei.mop == 16 then acc = acc / val
        elseif ei.mop == 17 then acc = acc % val
        else acc = acc ^ val end
        S[base + ei.acc] = acc
        S[varreg] = j
        last = j
        j = j + step
        if budget then
            budget = budget - 1
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
    end
    S[r] = last
    S[varreg] = last
    return true, pc + 4, budget
end

-- Whole-loop runner for a canonical nested numeric `for`:
--
--   for i = <outer> do
--     for j = <const start>, <const limit>, <const step> do
--       acc = acc + <const>     (or - <const>)
--     end
--   end
--
-- The inner loop is a FORLOOP_ADD_RK/SUB_RK with a constant body and constant
-- bounds. For integer bounds this is exactly `acc = acc + count * const` per
-- outer iteration; the runner also skips the inner setup and back-edge, so
-- the outer loop costs one host iteration. Float or huge integer values keep
-- the ordinary nested path.
local function nested_loop_info(p, pc)
    if p.nested_pc == pc then return p.nested or nil end
    p.nested_pc = pc
    p.nested = false
    local C, K = p.code, p.consts
    local n = #C
    if C[pc] ~= 110 then return nil end
    local b0 = C[pc + 3]
    if not b0 or b0 < 1 or b0 >= pc then return nil end
    if C[b0] ~= 55 or C[b0 + 4] ~= 5 or C[b0 + 8] ~= 55 or
       C[b0 + 12] ~= 5 then
        return nil
    end
    local ic = C[b0 + 1]
    if C[b0 + 5] ~= ic or C[b0 + 9] ~= ic + 1 or
       C[b0 + 13] ~= ic + 1 then
        return nil
    end
    local sv, lv = K[C[b0 + 2]], K[C[b0 + 10]]
    local p0, stv
    if C[b0 + 16] == 55 and C[b0 + 20] == 5 then
        if C[b0 + 17] ~= ic + 2 or C[b0 + 21] ~= ic + 2 then
            return nil
        end
        stv = K[C[b0 + 18]]
        p0 = b0 + 24
    elseif C[b0 + 16] == 1 and C[b0 + 20] == 20 and
           C[b0 + 24] == 5 then
        if C[b0 + 25] ~= ic + 2 then return nil end
        local sk = K[C[b0 + 17]]
        if type(sk) ~= "number" then return nil end
        stv = -sk
        p0 = b0 + 28
    else
        return nil
    end
    if type(sv) ~= "number" or type(lv) ~= "number" or
       type(stv) ~= "number" or stv == 0 then
        return nil
    end
    if p0 + 12 >= n or C[p0] ~= 46 or C[p0 + 1] ~= ic or
       C[p0 + 4] ~= 52 or C[p0 + 6] ~= ic then
        return nil
    end
    local iv = C[p0 + 5]
    local b = p0 + 12
    if b + 16 >= n then return nil end
    local q = b + 16
    local qop = C[q]
    local mode, op, src, add
    if qop == 113 or qop == 118 then
        if C[b] ~= 155 then return nil end
        local kind = C[b + 4]
        if kind ~= (qop == 113 and 13 or 14) then return nil end
        mode, op, add = "const", kind, K[C[b + 2]]
        if type(add) ~= "number" then return nil end
    else
        -- FORLOOP_ADD_RR/SUB_RR already run their own host loops; a second
        -- nested interpreter would only add overhead.
        return nil
    end
    if C[q + 1] ~= ic or C[q + 2] ~= iv or C[q + 3] ~= b or
       C[p0 + 2] ~= q + 4 then
        return nil
    end
    local e = q + 4
    while e < pc and C[e] == 197 do e = e + 4 end
    if e ~= pc then return nil end
    local acc = C[b + 1]
    local octrl, ovar = C[pc + 1], C[pc + 2]
    if acc == ovar or acc == iv or
       (acc >= octrl and acc <= octrl + 2) or
       (acc >= ic and acc <= ic + 2) then
        return nil
    end
    if mode == "reg" and src >= octrl and src <= octrl + 2 then
        return nil
    end
    local count
    if sv % 1 == 0 and lv % 1 == 0 and stv % 1 == 0 then
        if stv > 0 and sv <= lv then
            count = math.floor((lv - sv) / stv) + 1
        elseif stv < 0 and sv >= lv then
            count = math.floor((sv - lv) / (-stv)) + 1
        else
            count = 0
        end
    end
    local fast = count ~= nil and mode == "const" and add % 1 == 0
    local info = {
        body = b0, inner_body = b, acc = acc, op = op, mode = mode,
        src = src, add = add, iv = iv, ovar = ovar,
        start = sv, limit = lv, stepv = stv, count = count,
        fast = fast,
        delta = fast and ((op == 13) and count * add or -count * add) or nil,
    }
    p.nested = info
    return info
end

local function run_nested_loop(ni, S, base, r, varreg, idx, step, limit,
                               budget, trace, pc)
    local acc = S[base + ni.acc]
    local function fallback()
        S[r] = idx
        S[varreg] = idx
        trace[1] = ni.body
        return false, ni.body, budget
    end
    if type(acc) ~= "number" or type(idx) ~= "number" or
       type(step) ~= "number" or type(limit) ~= "number" then
        return fallback()
    end
    if ni.mode == "reg" and ni.src ~= ni.iv and ni.src ~= ni.acc and
       ni.src ~= ni.ovar and type(S[base + ni.src]) ~= "number" then
        return fallback()
    end
    if ni.mode == "const" and type(ni.add) ~= "number" then
        return fallback()
    end
    if ni.fast then
        if acc % 1 ~= 0 or step % 1 ~= 0 or limit % 1 ~= 0 or idx % 1 ~= 0 then
            return fallback()
        end
        local rem
        if step > 0 then
            if idx > limit then rem = 0
            else rem = math.floor((limit - idx) / step) + 1 end
        elseif step < 0 then
            if idx < limit then rem = 0
            else rem = math.floor((idx - limit) / (-step)) + 1 end
        else
            return fallback()
        end
        local delta = ni.delta
        if math.abs(acc) + math.abs(delta) * rem >= 9007199254740992 then
            return fallback()
        end
        trace[1] = ni.inner_body
        local last = idx - step
        while (step > 0 and idx <= limit) or (step < 0 and idx >= limit) do
            acc = acc + delta
            S[base + ni.acc] = acc
            S[varreg] = idx
            S[r] = idx
            last = idx
            idx = idx + step
            if budget then
                budget = budget - (ni.count + 1)
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
        S[r] = last
        S[varreg] = last
        return true, pc + 4, budget
    end

    -- General nested loop: run the inner iterations in host code, preserving
    -- the exact arithmetic order for float bounds and register operands.
    trace[1] = ni.inner_body
    local last = idx - step
    while (step > 0 and idx <= limit) or (step < 0 and idx >= limit) do
        local jv, lim, st = ni.start, ni.limit, ni.stepv
        local inner = (st > 0 and jv <= lim) or (st < 0 and jv >= lim)
        while inner do
            local operand
            if ni.mode == "const" then
                operand = ni.add
            elseif ni.src == ni.iv then
                operand = jv
            elseif ni.src == ni.acc then
                operand = acc
            elseif ni.src == ni.ovar then
                operand = idx
            else
                operand = S[base + ni.src]
            end
            if ni.op == 13 then acc = acc + operand
            else acc = acc - operand end
            jv = jv + st
            inner = (st > 0 and jv <= lim) or (st < 0 and jv >= lim)
            if budget then
                budget = budget - 1
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
        S[base + ni.acc] = acc
        S[varreg] = idx
        S[r] = idx
        last = idx
        idx = idx + step
        if budget then
            budget = budget - 1
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
    end
    S[r] = last
    S[varreg] = last
    return true, pc + 4, budget
end

-- Generic while/repeat runner for a straight-line body of two or three
-- independent assignments. The loop condition is a register compared with a
-- constant (`JMPF_CMP_RK` entry, `JMPT_CMP_RK_*` back-edge for while; the
-- `JMPF_CMP_RK` back-edge for repeat). Each assignment must write a distinct
-- register and a register read by one assignment cannot be written by another
-- in the same iteration, so no temporary forwarding is needed.
function AL.parse_assign_body(C, body, pc)
    local ops = {}
    local q = body
    while q < pc do
        local op = C[q]
        if op ~= 154 and op ~= 155 then return nil end
        local kind = C[q + 4]
        if kind < 13 or kind > 18 then return nil end
        if op == 154 then
            ops[#ops + 1] = {
                d = C[q + 1], kind = kind, mode = 0, operand = C[q + 2],
            }
        else
            ops[#ops + 1] = {
                d = C[q + 1], kind = kind, mode = 1, operand = C[q + 2],
            }
        end
        q = q + 16
    end
    if q ~= pc or #ops < 2 or #ops > 3 then return nil end
    for i = 1, #ops do
        for j = i + 1, #ops do
            if ops[i].d == ops[j].d then return nil end
        end
    end
    for i = 1, #ops do
        if ops[i].mode == 0 then
            for j = 1, #ops do
                if i ~= j and ops[i].operand == ops[j].d then return nil end
            end
        end
    end
    return ops
end

-- Comparison kind (23-28) for each fused jump-on-true/back-edge opcode.
AL.cmpk = {
    [169] = 25, [170] = 26, [171] = 27, [172] = 28, [173] = 23, [174] = 24,
    [175] = 25, [176] = 26, [177] = 27, [178] = 28, [179] = 23, [180] = 24,
}

function AL.assign_loop_info(p, pc)
    if p.aloop_pc == pc then return p.aloop or nil end
    p.aloop_pc = pc
    p.aloop = false
    local C, K = p.code, p.consts
    local body, exit, kind, condreg, kidx, limreg, loopkind
    if C[pc] == 151 or C[pc] == 152 then
        -- repeat ... until cond: the back-edge is a JMPF_CMP_* whose target
        -- is the body. JMPF jumps back while the condition is false.
        body = C[pc + 3]
        if not body or body < 1 or body >= pc then return nil end
        kind = C[pc + 4]
        if kind < 23 or kind > 28 then return nil end
        condreg = C[pc + 1]
        if C[pc] == 151 then limreg = C[pc + 2] else kidx = C[pc + 2] end
        loopkind = 1
        exit = pc + 16
    elseif AL.cmpk[C[pc]] then
        -- while cond do <assignments> end: the back-edge jumps to the body
        -- while the condition is true.
        body = C[pc + 3]
        if not body or body < 1 or body >= pc then return nil end
        local entry = body - 16
        if entry < 1 or (C[entry] ~= 151 and C[entry] ~= 152) then
            return nil
        end
        kind = C[entry + 4]
        if kind < 23 or kind > 28 or kind ~= AL.cmpk[C[pc]] then return nil end
        if C[entry + 1] ~= C[pc + 1] or C[entry + 2] ~= C[pc + 2] or
           C[entry + 3] ~= pc + 4 then
            return nil
        end
        condreg = C[pc + 1]
        if C[pc] <= 174 then limreg = C[pc + 2] else kidx = C[pc + 2] end
        loopkind = 0
        exit = pc + 4
    else
        return nil
    end
    if kidx and type(K[kidx]) ~= "number" then return nil end
    local span = pc - body
    if span <= 0 or span % 16 ~= 0 then return nil end
    if span / 16 < 2 or span / 16 > 3 then return nil end
    local ops = AL.parse_assign_body(C, body, pc)
    if not ops then return nil end
    if limreg then
        for i = 1, #ops do if ops[i].d == limreg then return nil end end
    end
    local info = {
        body = body, exit = exit, kind = kind, condreg = condreg,
        limit = kidx and K[kidx] or nil, limitreg = limreg,
        ops = ops, loopkind = loopkind, backedge = pc,
    }
    p.aloop = info
    return info
end

function AL.assign2_values(o1, o2, K, S, base)
    local x1, x2 = S[base + o1.d], S[base + o2.d]
    local y1 = o1.mode == 1 and K[o1.operand] or S[base + o1.operand]
    local y2 = o2.mode == 1 and K[o2.operand] or S[base + o2.operand]
    if type(x1) ~= "number" or type(y1) ~= "number" or
       type(x2) ~= "number" or type(y2) ~= "number" or
       (o1.kind == 17 and y1 == 0) or (o2.kind == 17 and y2 == 0) then
        return nil
    end
    local v1
    if o1.kind == 13 then v1 = x1 + y1
    elseif o1.kind == 14 then v1 = x1 - y1
    elseif o1.kind == 15 then v1 = x1 * y1
    elseif o1.kind == 16 then v1 = x1 / y1
    elseif o1.kind == 17 then v1 = x1 % y1
    else v1 = x1 ^ y1 end
    local v2
    if o2.kind == 13 then v2 = x2 + y2
    elseif o2.kind == 14 then v2 = x2 - y2
    elseif o2.kind == 15 then v2 = x2 * y2
    elseif o2.kind == 16 then v2 = x2 / y2
    elseif o2.kind == 17 then v2 = x2 % y2
    else v2 = x2 ^ y2 end
    return v1, v2
end

function AL.assign3_values(o1, o2, o3, K, S, base)
    local x1, x2, x3 = S[base + o1.d], S[base + o2.d], S[base + o3.d]
    local y1 = o1.mode == 1 and K[o1.operand] or S[base + o1.operand]
    local y2 = o2.mode == 1 and K[o2.operand] or S[base + o2.operand]
    local y3 = o3.mode == 1 and K[o3.operand] or S[base + o3.operand]
    if type(x1) ~= "number" or type(y1) ~= "number" or
       type(x2) ~= "number" or type(y2) ~= "number" or
       type(x3) ~= "number" or type(y3) ~= "number" or
       (o1.kind == 17 and y1 == 0) or (o2.kind == 17 and y2 == 0) or
       (o3.kind == 17 and y3 == 0) then
        return nil
    end
    local v1
    if o1.kind == 13 then v1 = x1 + y1
    elseif o1.kind == 14 then v1 = x1 - y1
    elseif o1.kind == 15 then v1 = x1 * y1
    elseif o1.kind == 16 then v1 = x1 / y1
    elseif o1.kind == 17 then v1 = x1 % y1
    else v1 = x1 ^ y1 end
    local v2
    if o2.kind == 13 then v2 = x2 + y2
    elseif o2.kind == 14 then v2 = x2 - y2
    elseif o2.kind == 15 then v2 = x2 * y2
    elseif o2.kind == 16 then v2 = x2 / y2
    elseif o2.kind == 17 then v2 = x2 % y2
    else v2 = x2 ^ y2 end
    local v3
    if o3.kind == 13 then v3 = x3 + y3
    elseif o3.kind == 14 then v3 = x3 - y3
    elseif o3.kind == 15 then v3 = x3 * y3
    elseif o3.kind == 16 then v3 = x3 / y3
    elseif o3.kind == 17 then v3 = x3 % y3
    else v3 = x3 ^ y3 end
    return v1, v2, v3
end

function AL.run_assign_loop(ai, S, base, K, budget, trace)
    local o1, o2, o3 = ai.ops[1], ai.ops[2], ai.ops[3]
    local per = #ai.ops + 1
    local function cond()
        local v = S[base + ai.condreg]
        if type(v) ~= "number" then return nil end
        local lim
        if ai.limitreg then
            lim = S[base + ai.limitreg]
            if type(lim) ~= "number" then return nil end
        else
            lim = ai.limit
        end
        local k = ai.kind
        if k == 23 then return v == lim
        elseif k == 24 then return v ~= lim
        elseif k == 25 then return v < lim
        elseif k == 26 then return v <= lim
        elseif k == 27 then return v > lim
        else return v >= lim end
    end
    local function body()
        if o3 then
            local v1, v2, v3 = AL.assign3_values(o1, o2, o3, K, S, base)
            if v1 == nil then return false end
            S[base + o1.d] = v1
            S[base + o2.d] = v2
            S[base + o3.d] = v3
        else
            local v1, v2 = AL.assign2_values(o1, o2, K, S, base)
            if v1 == nil then return false end
            S[base + o1.d] = v1
            S[base + o2.d] = v2
        end
        return true
    end
    if ai.loopkind == 0 then
        -- while: the condition is checked before every iteration.
        while true do
            local c = cond()
            if c == nil then
                return false, ai.backedge, budget
            end
            if not c then break end
            trace[1] = ai.body
            if not body() then
                return false, ai.body, budget
            end
            if budget then
                budget = budget - per
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
        return true, ai.exit, budget
    end
    -- repeat: the body is already done once at the back-edge; the condition
    -- decides whether another iteration runs.
    while true do
        local c = cond()
        if c == nil then
            return false, ai.backedge, budget
        end
        if c then break end
        trace[1] = ai.body
        if not body() then
            return false, ai.body, budget
        end
        if budget then
            budget = budget - per
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
    end
    return true, ai.exit, budget
end

-- Shared entry point for the while/repeat assignment-loop branches.
function AL.try_assign_loop(p, pc, S, base, K, budget, trace)
    local ai
    if p.aloop_pc == pc then ai = p.aloop or nil
    else ai = AL.assign_loop_info(p, pc) end
    if not ai then return nil end
    local ok, npc, nbudget = AL.run_assign_loop(ai, S, base, K, budget, trace)
    if ok then assign_loop_hits = assign_loop_hits + 1 end
    return npc, nbudget
end

-- `JMPF_CMP_RK`: jump when the register/constant comparison is false. A
-- backward target is a repeat back-edge, so the whole repeat body can run in
-- one host loop. Kept out of the dispatch body to stay under Lua's local
-- variable limit.
function AL.run_jmpf_cmp_rk(p, pc, S, base, K, budget, trace)
    local C = p.code
    local back = C[pc + 3]
    if back and back < pc then
        local npc, nbudget = AL.try_assign_loop(p, pc, S, base, K, budget, trace)
        if npc then return npc, nbudget end
    end
    local cop = C[pc + 4]
    local inv = cop < 0
    if inv then cop = -cop end
    local a = S[base + C[pc + 1]]
    local b = K[C[pc + 2]]
    local v
    if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
    elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
    elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
    elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
    elseif cop == 23 then v = a == b
    else v = a ~= b end
    if inv then v = not v end
    if not v then return C[pc + 3], budget end
    return pc + 16, budget
end

-- `JMPF_CMP_RR`: register/register form of the branch above.
local function run_jmpf_cmp_rr(p, pc, S, base, K, budget, trace)
    local C = p.code
    local back = C[pc + 3]
    if back and back < pc then
        local npc, nbudget = AL.try_assign_loop(p, pc, S, base, K, budget, trace)
        if npc then return npc, nbudget end
    end
    local cop = C[pc + 4]
    local inv = cop < 0
    if inv then cop = -cop end
    local a = S[base + C[pc + 1]]
    local b = S[base + C[pc + 2]]
    local v
    if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
    elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
    elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
    elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
    elseif cop == 23 then v = a == b
    else v = a ~= b end
    if inv then v = not v end
    if not v then return C[pc + 3], budget end
    return pc + 16, budget
end

-- Whole-loop runner for the fused two-assignment body `i = i + step;
-- acc = acc + i` (ASSIGN_RK_THEN_RR, 221), the common while/repeat body.
-- Two loop layouts are recognised:
--
--   while:  pc-16: JMPF_CMP_RK  reg, Klimit, exit, cmp kind
--           pc:    ASSIGN_RK_THEN_RR reg, Kstep, acc, reg
--           pc+32: JMPT_CMP_RK_<kind> reg, Klimit, pc
--           pc+36: exit
--
--   repeat: pc:    ASSIGN_RK_THEN_RR reg, Kstep, acc, reg
--           pc+32: JMPF_CMP_RK  reg, Klimit, pc, cmp kind
--           pc+48: exit
--
-- The body writes `i` first, then reads the updated `i` for `acc`, matching
-- the fused handler. Other bodies/conditions/limits keep the ordinary path.
local function loop221_info(p, pc)
    if p.loop221_pc == pc then return p.loop221 or nil end
    p.loop221_pc = pc
    p.loop221 = false
    local C, K = p.code, p.consts
    local n = #C
    if pc + 16 > n then return nil end
    local reg, stepk, acc, op1, op2
    local span
    if C[pc] == 221 then
        if pc + 32 > n then return nil end
        reg, stepk, acc = C[pc + 1], C[pc + 2], C[pc + 3]
        if C[pc + 4] ~= reg then return nil end
        op1, op2 = 13, 13
        span = 32
    elseif C[pc] == 155 and C[pc + 16] == 154 then
        if pc + 32 > n then return nil end
        reg, stepk = C[pc + 1], C[pc + 2]
        op1 = C[pc + 4]
        acc = C[pc + 17]
        op2 = C[pc + 20]
        if C[pc + 18] ~= reg then return nil end
        if (op1 ~= 13 and op1 ~= 14) or (op2 ~= 13 and op2 ~= 14) then
            return nil
        end
        span = 32
    elseif C[pc] == 155 then
        reg, stepk = C[pc + 1], C[pc + 2]
        op1 = C[pc + 4]
        if op1 ~= 13 and op1 ~= 14 then return nil end
        span = 16
    else
        return nil
    end
    if acc and acc == reg then return nil end
    local step = K[stepk]
    if type(step) ~= "number" then return nil end
    local b = pc + span

    -- repeat ... until cond: JMPF jumps back while the condition is false.
    if b + 16 <= n and C[b] == 152 and C[b + 1] == reg and
       C[b + 3] == pc then
        local cmp = C[b + 4]
        local limit = K[C[b + 2]]
        if cmp >= 23 and cmp <= 28 and type(limit) == "number" then
            local info = {
                kind = 1, cmp = cmp, reg = reg, acc = acc,
                step = step, limit = limit, op1 = op1, op2 = op2,
                exit = b + 16,
            }
            p.loop221 = info
            return info
        end
        return nil
    end

    -- while cond do body end: entry JMPF skips the loop, the back-edge
    -- JMPT repeats the body while the condition holds.
    local entry = pc - 16
    if entry >= 1 and C[entry] == 152 and C[entry + 1] == reg and
       C[entry + 3] == b + 4 then
        local cmp = C[entry + 4]
        local back
        if cmp == 25 then back = 175
        elseif cmp == 26 then back = 176
        elseif cmp == 27 then back = 177
        elseif cmp == 28 then back = 178 end
        if back and C[b] == back and C[b + 1] == reg and
           C[b + 2] == C[entry + 2] and C[b + 3] == pc then
            local limit = K[C[b + 2]]
            if type(limit) == "number" then
                local info = {
                    kind = 0, cmp = cmp, reg = reg, acc = acc,
                    step = step, limit = limit, op1 = op1, op2 = op2,
                    exit = b + 4,
                }
                p.loop221 = info
                return info
            end
        end
    end
    return nil
end

-- Execute a recognised loop body to completion. Returns nil when the current
-- register values are not numbers so the caller re-enters the ordinary
-- handler for this iteration (guest error lines and metamethods preserved).
local function run_loop221(li, S, base, budget)
    local idx = S[base + li.reg]
    local acc = li.acc and S[base + li.acc] or nil
    if type(idx) ~= "number" or (li.acc and type(acc) ~= "number") then
        return nil
    end
    local step, limit, cmp = li.step, li.limit, li.cmp
    local op1, op2 = li.op1, li.op2
    local kind = li.kind
    while true do
        if kind == 0 then
            local res
            if cmp == 25 then res = idx < limit
            elseif cmp == 26 then res = idx <= limit
            elseif cmp == 27 then res = idx > limit
            else res = idx >= limit end
            if not res then break end
        end
        if op1 == 13 then idx = idx + step else idx = idx - step end
        if li.acc then
            if op2 == 13 then acc = acc + idx else acc = acc - idx end
        end
        if budget then
            budget = budget - 1
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
        if kind == 1 then
            local res
            if cmp == 23 then res = idx == limit
            elseif cmp == 24 then res = idx ~= limit
            elseif cmp == 25 then res = idx < limit
            elseif cmp == 26 then res = idx <= limit
            elseif cmp == 27 then res = idx > limit
            else res = idx >= limit end
            if res then break end
        end
    end
    return true, idx, acc, budget, li.exit
end

-- Vararg fold (IDEA 5): recognise the exact `sum(...)` body and answer the
-- call from the pushed arguments without a frame, a vararg table or any
-- `select` call.
--
--   local s = 0
--   local n = select("#", ...)
--   for i = 1, n do s = s + select(i, ...) end
--   return s
--
-- Recognition is strict: fixed raw-code offsets, the for header tied to the
-- loop registers, distinct registers, the numeric constants 0 and 1, the
-- global `select`, `VARARG` with the all-values marker and one `RET 1` of the
-- accumulator. The call site then requires every argument to be a number and
-- the callee environment to still resolve `select` to the host builtin;
-- anything else keeps the ordinary frame, so errors stay unchanged.
AL.vararg_fold_hits = 0

function AL.vararg_sum_info(cp)
    local cached = cp.vararg_sum
    if cached ~= nil then return cached or nil end
    cp.vararg_sum = false
    if not cp.isvararg or cp.numparams ~= 0 then return nil end
    local C, K = cp.rawcode, cp.consts
    if not C or not K or cp.rawncode ~= 120 then return nil end
    if C[1] ~= 1 or K[C[2]] ~= 0 then return nil end
    if C[5] ~= 5 then return nil end
    if C[9] ~= 11 or K[C[10]] ~= "select" then return nil end
    if C[13] ~= 44 or C[17] ~= 1 or K[C[18]] ~= "#" then return nil end
    if C[21] ~= 35 or C[22] ~= -1 then return nil end
    if C[25] ~= 33 or C[26] ~= C[14] or C[27] ~= 1 or C[28] ~= 0 then
        return nil
    end
    if C[29] ~= 5 then return nil end
    if C[33] ~= 1 or K[C[34]] ~= 1 then return nil end
    if C[37] ~= 5 or C[41] ~= 4 or C[45] ~= 5 or C[49] ~= 1 or
       K[C[50]] ~= 1 or C[53] ~= 5 then
        return nil
    end
    if C[57] ~= 46 or C[59] ~= 105 then return nil end
    local r = C[58]
    if type(r) ~= "number" or C[38] ~= r or C[46] ~= r + 1 or
       C[54] ~= r + 2 or C[42] ~= C[30] then
        return nil
    end
    if C[61] ~= 4 or C[62] ~= r or C[65] ~= 5 then return nil end
    if C[69] ~= 4 or C[70] ~= C[6] then return nil end
    if C[73] ~= 11 or K[C[74]] ~= "select" then return nil end
    if C[77] ~= 44 or C[81] ~= 4 or C[82] ~= C[66] then return nil end
    if C[85] ~= 35 or C[86] ~= -1 then return nil end
    if C[89] ~= 33 or C[90] ~= C[78] or C[91] ~= 1 or C[92] ~= 0 then
        return nil
    end
    if C[93] ~= 13 or C[97] ~= 5 or C[98] ~= C[6] then return nil end
    if C[101] ~= 47 or C[102] ~= r or C[103] ~= 61 then return nil end
    if C[105] ~= 197 and C[105] ~= 50 then return nil end
    if C[109] ~= 4 or C[110] ~= C[6] then return nil end
    if C[113] ~= 34 or C[114] ~= 1 or C[117] ~= 34 or C[118] ~= 0 then
        return nil
    end
    local regs = { C[6], C[30], r, r + 1, r + 2, C[66], C[78] }
    for i = 1, 7 do
        if type(regs[i]) ~= "number" then return nil end
        for j = i + 1, 7 do
            if regs[i] == regs[j] then return nil end
        end
    end
    cp.vararg_sum = { cost = 12 }
    return cp.vararg_sum
end
-- Table-construct fold: a numeric `for` body that builds a fresh table
-- `{ c1, c2, c3, x = i, y = i * k }` and immediately sums
-- `t[1] + t.x + t.y` into an accumulator runs the remaining iterations in one
-- host loop, without creating the table at all.
--
-- The match is positional over the optimized body (fusions fix the offsets)
-- and validates every operand: one table register, the loop variable as the
-- source of both fields, the read-back keys equal to the written ones, the
-- accumulator register written once, and the `FORLOOP` closing the body back
-- to the constructor. Any deviation keeps the ordinary body, so metatables,
-- escapes (`t` stored/passed/returned elsewhere) and non-numeric values are
-- never folded.
AL.tc_hits = 0

function AL.tc_info(p, pc)
    if p.tc_pc == pc then return p.tc or nil end
    p.tc_pc = pc
    p.tc = false
    local C, K = p.code, p.consts
    if C[pc] ~= 216 then return nil end
    local b = pc
    local t = C[b + 1]
    local i = C[b + 45]
    local s = C[b + 81]
    if type(t) ~= "number" or type(i) ~= "number" or type(s) ~= "number" then
        return nil
    end
    if C[b + 44] ~= 4 or C[b + 48] ~= 39 or C[b + 52] ~= 63 or
       C[b + 64] ~= 39 or C[b + 68] ~= 243 or C[b + 80] ~= 4 or
       C[b + 84] ~= 89 or C[b + 96] ~= 13 or C[b + 100] ~= 90 or
       C[b + 108] ~= 13 or C[b + 112] ~= 90 or C[b + 120] ~= 13 or
       C[b + 124] ~= 5 or C[b + 128] ~= 110 then
        return nil
    end
    if C[b + 49] ~= t or C[b + 65] ~= t or C[b + 85] ~= t or
       C[b + 101] ~= t or C[b + 113] ~= t then
        return nil
    end
    if C[b + 53] ~= i or C[b + 125] ~= s then return nil end
    if type(C[b + 129]) ~= "number" then return nil end
    if t == i or t == s or i == s then return nil end
    if C[b + 131] ~= b then return nil end
    local item = K[C[b + 2]]
    local mulk = K[C[b + 54]]
    local kx = K[C[b + 50]]
    local ky = K[C[b + 66]]
    local r1 = K[C[b + 86]]
    local r2 = K[C[b + 102]]
    local r3 = K[C[b + 114]]
    if type(item) ~= "number" or type(mulk) ~= "number" then return nil end
    if kx == nil or ky == nil or kx == ky then return nil end
    if r1 ~= 1 or r2 ~= kx or r3 ~= ky then return nil end
    local info = {
        body = b, exit = b + 132, reg = C[b + 129], dest = C[b + 130],
        acc = s, item = item, mulk = mulk,
    }
    p.tc = info
    return info
end

-- Run the remaining iterations; returns true, next pc, budget on success.
function AL.tc_run(ti, S, base, budget, trace)
    local acc = S[base + ti.acc]
    local r = base + ti.reg
    local step = S[r + 2]
    local limit = S[r + 1]
    local i = S[r]
    if type(acc) ~= "number" or type(step) ~= "number" or
       type(limit) ~= "number" or type(i) ~= "number" then
        S[base + ti.dest] = i
        trace[1] = ti.body
        return false, ti.body, budget
    end
    trace[1] = ti.body
    local last = i - step
    while (step > 0 and i <= limit) or (step < 0 and i >= limit) do
        acc = acc + ti.item + i + i * ti.mulk
        last = i
        i = i + step
        if budget then
            budget = budget - 10
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
    end
    S[base + ti.acc] = acc
    S[r] = i
    S[base + ti.dest] = last
    return true, ti.exit, budget
end
-- IDEA 2 slice 1: numeric-for body of independent accumulators executed as a
-- chain of pre-written closures with baked operands.
--
-- The body must be exactly 1..N fused self-accumulating assignments
-- (`d = d <op> reg|constant`, ASSIGN_RR/RK, 16 slots each, no `%`). Each op
-- writes only its own destination, so every source is the pre-iteration value:
-- one numeric pre-check before the host loop is enough, and the registers stay
-- numbers for every iteration (arithmetic on numbers cannot change type here).
-- The loop then runs with no per-iteration dispatch; under LuaJIT the chain is
-- monomorphic and inlines to straight-line code.
AL.chain_hits = 0

function AL.chain_op(o)
    if o.clear then
        local cr, cn = o.r, o.n
        return function(S, b)
            for z = cr, cr + cn - 1 do S[b + z] = nil end
        end
    end
    if o.store then
        local t, k, v = o.t, o.k, o.v
        return function(S, b) S[b + t][S[b + k]] = S[b + v] end
    end
    local d = o.d
    if o.reg then
        local s = o.s
        if o.k == 13 then
            return function(S, b) S[b + d] = S[b + d] + S[b + s] end
        elseif o.k == 14 then
            return function(S, b) S[b + d] = S[b + d] - S[b + s] end
        elseif o.k == 15 then
            return function(S, b) S[b + d] = S[b + d] * S[b + s] end
        elseif o.k == 16 then
            return function(S, b) S[b + d] = S[b + d] / S[b + s] end
        else
            return function(S, b) S[b + d] = S[b + d] ^ S[b + s] end
        end
    end
    local k = o.konst
    if o.k == 13 then
        return function(S, b) S[b + d] = S[b + d] + k end
    elseif o.k == 14 then
        return function(S, b) S[b + d] = S[b + d] - k end
    elseif o.k == 15 then
        return function(S, b) S[b + d] = S[b + d] * k end
    elseif o.k == 16 then
        return function(S, b) S[b + d] = S[b + d] / k end
    else
        return function(S, b) S[b + d] = S[b + d] ^ k end
    end
end

-- Body vocabulary: fused self-accumulating assignments (16 slots) and fused
-- `t[k] = v` stores (24 slots). Destinations are disjoint: no arithmetic op
-- may write a register a store reads, so every source is the pre-iteration
-- value and one pre-check before the host loop is exact.
function AL.chain_info(p, pc)
    if p.chain_pc == pc then return p.chain or nil end
    p.chain_pc = pc
    p.chain = false
    local C, K = p.code, p.consts
    if C[pc] ~= 110 and C[pc] ~= 112 and C[pc] ~= 113 and C[pc] ~= 115 then
        return nil
    end
    local b = C[pc + 3]
    if type(b) ~= "number" or b < 1 or b >= pc then return nil end
    local function nextq(q)
        local op = C[q]
        if op == 154 or op == 155 then
            local kind = C[q + 4]
            if kind == 17 then return nil end
            if kind ~= 13 and kind ~= 14 and kind ~= 15 and kind ~= 16 and
               kind ~= 18 then
                return nil
            end
            return 16, kind
        elseif op == 91 then
            return 24, nil
        elseif op == 197 then
            return 4, nil
        end
        return nil
    end
    local function walk(from, to, ops, dests)
        local q = from
        while q < to do
            local w, kind = nextq(q)
            if not w then return nil end
            local op = C[q]
            if op == 154 then
                local s = C[q + 2]
                if s < 1 then return nil end
                ops[#ops + 1] = { d = C[q + 1], s = s, k = kind, reg = true }
            elseif op == 155 then
                local k = K[C[q + 2]]
                if type(k) ~= "number" then return nil end
                ops[#ops + 1] = { d = C[q + 1], k = kind, konst = k }
            elseif op == 91 then
                local t, k, v = C[q + 1], C[q + 2], C[q + 3]
                if t < 1 or k < 1 or v < 1 then return nil end
                ops[#ops + 1] = { store = true, t = t, k = k, v = v }
            else
                local r, n = C[q + 1], C[q + 2]
                if r < 1 or n < 0 then return nil end
                ops[#ops + 1] = { clear = true, r = r, n = n }
            end
            if op ~= 91 and op ~= 197 then dests[C[q + 1]] = true end
            if #ops > 8 then return nil end
            q = q + w
        end
        return q == to
    end
    -- One conditional is allowed at the body start. `start` is the first
    -- then-arm op; `e` is the false target (the back-edge itself when the
    -- statement has no else).
    local function arms(start, e, then_ops, else_ops, dests)
        if e == pc then
            if not walk(start, pc, then_ops, dests) then return nil end
            if #then_ops < 1 then return nil end
            return true
        end
        if type(e) ~= "number" or e <= start or e >= pc then return nil end
        local q = start
        while q < e do
            if C[q] == 32 then break end
            local w = nextq(q)
            if not w then return nil end
            q = q + w
        end
        if C[q] ~= 32 or C[q + 1] ~= pc then return nil end
        if not walk(start, q, then_ops, dests) then return nil end
        if not walk(e, pc, else_ops, dests) then return nil end
        if #then_ops < 1 or #else_ops < 1 then return nil end
        return true
    end

    local cond
    local then_ops, else_ops = {}, nil
    local dests = {}
    if C[b] == 119 and C[b + 1] == C[pc + 2] then
        local m, c = K[C[b + 2]], K[C[b + 3]]
        if type(m) ~= "number" or type(c) ~= "number" or m == 0 then
            return nil
        end
        cond = { parity = true, m = m, c = c }
        local start = b + 24
        local e = C[b + 14]
        if e == pc then
            if not arms(start, e, then_ops, nil, dests) then return nil end
        else
            else_ops = {}
            if not arms(start, e, then_ops, else_ops, dests) then return nil end
        end
    elseif C[b] == 88 and C[b + 2] == C[pc + 2] and
              C[b + 12] == 31 and C[b + 13] == pc then
        -- if t[i] then ... end: fused index read pushes the element, then
        -- 31 jumps to the back-edge when it is falsy. Plain table only;
        -- a numeric key on a plain table cannot raise or run a metamethod.
        cond = { table = true, treg = C[b + 1] }
        if cond.treg < 1 then return nil end
        if not arms(b + 16, pc, then_ops, nil, dests) then return nil end
    elseif C[b] == 151 and C[b + 1] == C[pc + 2] then
        local kind = C[b + 4]
        local inv = kind < 0
        if inv then kind = -kind end
        if kind < 23 or kind > 28 then return nil end
        local breg = C[b + 2]
        if breg < 1 or breg == C[pc + 2] then return nil end
        cond = { kind = kind, inv = inv, breg = breg, numeric = kind >= 25 }
        local start = b + 16
        local e = C[b + 3]
        if e == pc then
            if not arms(start, e, then_ops, nil, dests) then return nil end
        else
            else_ops = {}
            if not arms(start, e, then_ops, else_ops, dests) then return nil end
        end
    elseif C[b] == 4 and C[b + 4] == 222 and C[b + 7] == C[pc + 2] and
           C[b + 24] == 13 and C[b + 28] == 5 and
           C[b + 29] == C[b + 1] and b + 32 == pc then
        -- cc = acc + <table>.<field>(<loop var>): the fused field call
        -- (222) pushes its result, a stack ADD folds it into acc. The
        -- callee is resolved on entry and must be a plain host function.
        cond = { native = { gidx = C[b + 5], fidx = C[b + 6], acc = C[b + 1] } }
    elseif C[b] == 4 and C[b + 4] == 184 and C[b + 6] == C[pc + 2] and
           C[b + 20] == 13 and C[b + 24] == 5 and C[b + 25] == C[b + 1] and
           b + 28 == pc then
        -- `acc = acc + f(<loop var>)`: push acc, fused one-argument call,
        -- stack ADD, pop into acc. The callee is resolved and validated at
        -- run time (its closure value is only known then).
        cond = { call = true, creg = C[b + 5], areg = C[b + 6], acc = C[b + 1] }
    else
        if not walk(b, pc, then_ops, dests) then return nil end
        if #then_ops < 2 then return nil end
    end

    local function check_deps(ops)
        for i = 1, #ops do
            local o = ops[i]
            if o.store and (dests[o.t] or dests[o.k] or dests[o.v]) then
                return false
            end
        end
        return true
    end
    if not check_deps(then_ops) then return nil end
    if else_ops and not check_deps(else_ops) then return nil end
    if cond and cond.breg and dests[cond.breg] then return nil end

    local chain = {}
    for i = 1, #then_ops do chain[i] = AL.chain_op(then_ops[i]) end
    local else_chain
    if else_ops then
        else_chain = {}
        for i = 1, #else_ops do else_chain[i] = AL.chain_op(else_ops[i]) end
    end
    p.chain = { ops = then_ops, chain = chain, body = b, cond = cond,
                else_ops = else_ops, else_chain = else_chain }
    return p.chain
end

function AL.chain_run(ci, S, base, r, varreg, idx, step, limit, budget, trace, pc, e, K)
    local cond = ci.cond
    local function precheck(ops)
        for i = 1, #ops do
            local o = ops[i]
            if o.clear then
            elseif o.store then
                local tt = S[base + o.t]
                local kv = S[base + o.k]
                if type(tt) ~= "table" or getmetatable(tt) ~= nil or
                   kv == nil or kv ~= kv then
                    return false
                end
            elseif type(S[base + o.d]) ~= "number" or
                   (o.reg and type(S[base + o.s]) ~= "number") then
                return false
            end
        end
        return true
    end
    local ok = precheck(ci.ops) and
        (not ci.else_ops or precheck(ci.else_ops))
    if ok and cond and cond.numeric then
        ok = type(S[base + cond.breg]) == "number"
    elseif ok and cond and cond.table then
        local tt = S[base + cond.treg]
        ok = type(tt) == "table" and getmetatable(tt) == nil
    end
    if not ok then
        -- The shape cannot run here (metatable, non-number, ...). Remember
        -- it so the back-edge stops paying the pre-check every iteration;
        -- the ordinary body stays authoritative.
        ci.dead = true
        S[r] = idx
        S[varreg] = idx
        trace[1] = ci.body
        return false, ci.body, budget
    end
    if cond and cond.native then
        local nc = cond.native
        local g = e and e[K[nc.gidx]]
        local f = g and g[K[nc.fidx]]
        local acc = base + nc.acc
        if type(f) ~= "function" or closure_info[f] or special_native[f] or
           type(S[acc]) ~= "number" then
            ci.dead = true
            S[r] = idx
            S[varreg] = idx
            trace[1] = ci.body
            return false, ci.body, budget
        end
        local j = idx
        local last = idx - step
        trace[1] = ci.body
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            S[r] = j
            S[varreg] = j
            local v = f(j)
            if type(v) ~= "number" then
                -- Another iteration's value is not a number: let the ordinary
                -- body raise with the guest line. Nothing was written.
                S[r] = j
                S[varreg] = j
                ci.dead = true
                return false, ci.body, budget
            end
            S[acc] = S[acc] + v
            last = j
            j = j + step
            if budget then
                budget = budget - 3
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
        S[r] = last
        S[varreg] = last
        return true, pc + 4, budget
    end
    if cond and cond.call then
        local acc = base + cond.acc
        local f = S[base + cond.creg]
        local fci = f ~= nil and closure_info[f] or nil
        local fn
        if fci and not fci[1].isvararg and fci[1].numparams <= 1 then
            local sh = fci[1].host_shape
            if sh == nil then sh = host_shape_info(fci[1]) end
            if sh then
                if sh.kind == "tree" and sh.fn and not sh.has_mod and sh.arith then
                    fn = sh.fn
                elseif sh.kind == "expr" and not sh.expr.fl and
                       (not sh.expr.op or (sh.expr.op >= 13 and
                        sh.expr.op ~= 17 and sh.expr.op <= 18)) then
                    fn = function(x) return select(2, host_shape_run(sh, x)) end
                end
            end
        end
        if not fn or type(S[acc]) ~= "number" then
            ci.dead = true
            S[r] = idx
            S[varreg] = idx
            trace[1] = ci.body
            return false, ci.body, budget
        end
        local j = idx
        local last = idx - step
        trace[1] = ci.body
        while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
            S[r] = j
            S[varreg] = j
            S[acc] = S[acc] + fn(j)
            last = j
            j = j + step
            if budget then
                budget = budget - 3
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
        S[r] = last
        S[varreg] = last
        return true, pc + 4, budget
    end
    local chain, else_chain = ci.chain, ci.else_chain
    local n = #chain
    local j = idx
    local last = idx - step
    trace[1] = ci.body
    while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
        S[r] = j
        S[varreg] = j
        local pass = true
        if cond then
            if cond.parity then
                pass = j % cond.m == cond.c
            elseif cond.table then
                pass = S[base + cond.treg][j] ~= nil and S[base + cond.treg][j] ~= false
            else
                local bv = S[base + cond.breg]
                local kind = cond.kind
                if kind == 25 then pass = j < bv
                elseif kind == 26 then pass = j <= bv
                elseif kind == 27 then pass = j > bv
                elseif kind == 28 then pass = j >= bv
                elseif kind == 23 then pass = j == bv
                else pass = j ~= bv end
                if cond.inv then pass = not pass end
            end
        end
        if pass then
            for k = 1, n do chain[k](S, base) end
        elseif else_chain then
            for k = 1, #else_chain do else_chain[k](S, base) end
        end
        last = j
        j = j + step
        if budget then
            budget = budget - (n + 3)
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
    end
    S[r] = last
    S[varreg] = last
    return true, pc + 4, budget
end
-- Self-recursion tier: a proto whose whole body is
--   if x < B then return x end
--   return f(x - c1) + f(x - c2)
-- (`f` being the closure itself) can be evaluated as host arithmetic over the
-- same recurrence, with no guest frames. Matched on the optimized code:
-- 152 (fused `x < B`, false -> 25), the base return at 17/21, two 233 calls
-- at 25 and 49, ADD at 73, return at 77.
AL.selfrec_hits = 0

function AL.selfrec_info(p)
    if p.selfrec_checked then return p.selfrec or nil end
    p.selfrec_checked = true
    p.selfrec = false
    if p.isvararg or p.numparams ~= 1 then return nil end
    local C, K = p.code, p.consts
    if #C < 80 then return nil end
    if C[1] ~= 152 or C[2] ~= 1 or C[4] ~= 25 then return nil end
    if C[17] ~= 4 or C[18] ~= 1 or C[21] ~= 34 or C[22] ~= 1 then return nil end
    if C[25] ~= 233 or C[27] ~= 14 or C[34] ~= 1 then return nil end
    if C[49] ~= 233 or C[51] ~= 14 or C[58] ~= 1 then return nil end
    if C[26] ~= C[50] then return nil end
    if C[73] ~= 13 or C[77] ~= 34 or C[78] ~= 1 then return nil end
    local B = K[C[3]]
    local c1 = K[C[35]]
    local c2 = K[C[59]]
    if type(B) ~= "number" or type(c1) ~= "number" or
       type(c2) ~= "number" then
        return nil
    end
    local info = { base = B, c1 = c1, c2 = c2, up = C[26] }
    p.selfrec = info
    return info
end

function AL.selfrec_run(info, x, limDepth, budget)
    if limDepth and x > limDepth then
        error("stack overflow", 0)
    end
    local base, c1, c2 = info.base, info.c1, info.c2
    local function go(n)
        if budget then
            budget = budget - 1
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
        if n < base then return n end
        return go(n - c1) + go(n - c2)
    end
    return go(x), budget
end

-- Tree tiers: the two recursive shapes of the binary-tree benchmark. Both
-- visit one node per guest call, so running the whole subtree as host code
-- removes the guest frame and dispatch cost per node. The templates are
-- matched on the optimized code of these exact sources:
--   local function make(d)
--     if d == 0 then return { l = nil, r = nil } end
--     return { l = make(d - 1), r = make(d - 1) }
--   end
--   local function count(t)
--     if not t then return 0 end
--     return 1 + count(t.l) + count(t.r)
--   end
-- Both are pure for well-formed input, so anything the template cannot answer
-- exactly (non-numeric depth, metatables, non-table nodes, a tree deeper than
-- the host recursion cap) returns AL.BAIL and the ordinary call path runs.
AL.BAIL = {}
AL.tree_hits = 0

-- `make`: JMPF_CMP_RK(d == 0), the `{ l = nil, r = nil }` base return, then
-- two 233 self calls `make(d - 1)` whose results are stored into `l` and `r`.
function AL.btmake_info(p)
    if p.isvararg or p.numparams ~= 1 then return nil end
    local C, K = p.code, p.consts
    if #C ~= 136 then return nil end
    local kl, kr = C[31], C[39]
    if K[kl] ~= "l" or K[kr] ~= "r" or kl == kr then return nil end
    if C[1] ~= 152 or C[2] ~= 1 or C[4] ~= 57 or C[5] ~= 23 or
       K[C[3]] ~= 0 then
        return nil
    end
    if C[17] ~= 134 or C[18] ~= 2 then return nil end
    if C[25] ~= 3 or C[26] ~= 1 or C[29] ~= 39 or C[30] ~= 2 then return nil end
    if C[33] ~= 3 or C[34] ~= 1 or C[37] ~= 39 or C[38] ~= 2 then return nil end
    if C[41] ~= 4 or C[42] ~= 2 or C[45] ~= 197 or C[46] ~= 2 or
       C[47] ~= 2 or C[49] ~= 34 or C[50] ~= 1 then
        return nil
    end
    local up = C[66]
    if up == nil or up < 1 then return nil end
    if C[57] ~= 134 or C[58] ~= 2 then return nil end
    if C[65] ~= 233 or C[67] ~= 14 or C[68] ~= 24 or C[69] ~= 1 or
       C[70] ~= 4 or C[72] ~= 1 then
        return nil
    end
    if C[73] ~= 61 or C[74] ~= 1 or K[C[75]] ~= 1 then return nil end
    if C[81] ~= 14 or C[85] ~= 33 or C[86] ~= 4 or C[87] ~= 1 then return nil end
    if C[89] ~= 39 or C[90] ~= 2 or C[91] ~= kl then return nil end
    if C[93] ~= 233 or C[94] ~= up or C[95] ~= 14 or C[96] ~= 24 or
       C[97] ~= 1 or C[98] ~= 4 or C[100] ~= 1 then
        return nil
    end
    if C[101] ~= 61 or C[102] ~= 1 or K[C[103]] ~= 1 then return nil end
    if C[109] ~= 14 or C[113] ~= 33 or C[114] ~= 4 or C[115] ~= 1 then
        return nil
    end
    if C[117] ~= 39 or C[118] ~= 2 or C[119] ~= kr then return nil end
    if C[121] ~= 4 or C[122] ~= 2 or C[125] ~= 197 or C[126] ~= 2 or
       C[127] ~= 3 or C[129] ~= 34 or C[130] ~= 1 or C[133] ~= 34 or
       C[134] ~= 0 then
        return nil
    end
    return { kind = 1, up = up }
end

-- `count`: `if not t then return 0 end`, then `1 + count(t.l) + count(t.r)`
-- with both calls pushing the function from the same upvalue.
function AL.btcount_info(p)
    if p.isvararg or p.numparams ~= 1 then return nil end
    local C, K = p.code, p.consts
    if #C ~= 80 then return nil end
    local up = C[27]
    local kl, kr = C[35], C[59]
    if K[kl] ~= "l" or K[kr] ~= "r" or kl == kr then return nil end
    if up == nil or up < 1 or C[51] ~= up then return nil end
    if C[1] ~= 4 or C[2] ~= 1 or C[5] ~= 21 or C[6] ~= 0 then return nil end
    if C[9] ~= 31 or C[10] ~= 21 then return nil end
    if C[13] ~= 1 or K[C[14]] ~= 0 or C[17] ~= 34 or C[18] ~= 1 then
        return nil
    end
    if C[21] ~= 1 or K[C[22]] ~= 1 then return nil end
    if C[25] ~= 96 or C[26] ~= 2 then return nil end
    if C[33] ~= 90 or C[34] ~= 1 or C[37] ~= 37 or C[38] ~= kl then
        return nil
    end
    if C[41] ~= 33 or C[42] ~= 2 or C[43] ~= 1 or C[45] ~= 13 then return nil end
    if C[49] ~= 96 or C[50] ~= 2 then return nil end
    if C[57] ~= 90 or C[58] ~= 1 or C[61] ~= 37 or C[62] ~= kr then
        return nil
    end
    if C[65] ~= 33 or C[66] ~= 2 or C[67] ~= 1 or C[69] ~= 13 then return nil end
    if C[73] ~= 34 or C[74] ~= 1 or C[77] ~= 34 or C[78] ~= 0 then return nil end
    return { kind = 2, up = up }
end

function AL.tree_tier_info(p)
    if p.tree_tier_checked then return p.tree_tier or nil end
    p.tree_tier_checked = true
    local info = AL.btmake_info(p) or AL.btcount_info(p)
    p.tree_tier = info or false
    return info
end

-- Host recursion cap: deeper trees fall back to the guest, which enforces
-- `maxCallDepth` with its own frames.
AL.TREE_DEPTH_CAP = 1000

function AL.tree_run(info, x, limDepth, budget, fi)
    local b0 = budget
    local cap = AL.TREE_DEPTH_CAP
    if limDepth then
        local room = limDepth - fi
        if room < cap then cap = room end
    end
    if cap < 1 then return AL.BAIL, b0 end
    if info.kind == 1 then
        if type(x) ~= "number" then return AL.BAIL, b0 end
        local function mk(d, depth)
            if depth > cap then return nil end
            if budget then
                budget = budget - 4
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            if d == 0 then return {} end
            local l = mk(d - 1, depth + 1)
            if l == nil then return nil end
            local r = mk(d - 1, depth + 1)
            if r == nil then return nil end
            return { l = l, r = r }
        end
        local t = mk(x, 1)
        if t == nil then return AL.BAIL, b0 end
        return t, budget
    end
    local function cnt(t, depth)
        if depth > cap then return nil end
        if t == nil or t == false then return 0 end
        if type(t) ~= "table" or getmetatable(t) ~= nil then return nil end
        if budget then
            budget = budget - 4
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
        local l = cnt(t.l, depth + 1)
        if l == nil then return nil end
        local r = cnt(t.r, depth + 1)
        if r == nil then return nil end
        return 1 + l + r
    end
    local v = cnt(x, 1)
    if v == nil then return AL.BAIL, b0 end
    return v, budget
end

-- Quicksort tier: the canonical Hoare partition function
--   local function qsort(a, lo, hi)
--     if lo >= hi then return end
--     local p = a[math.floor((lo + hi) / 2)]
--     local i, j = lo, hi
--     while i <= j do
--       while a[i] < p do i = i + 1 end
--       while a[j] > p do j = j - 1 end
--       if i <= j then
--         a[i], a[j] = a[j], a[i]
--         i, j = i + 1, j - 1
--       end
--     end
--     qsort(a, lo, j)
--     qsort(a, i, hi)
--   end
-- runs as one host loop over an explicit stack (the same depth-first order
-- as the recursion, so errors and the array state match). It is matched on
-- the whole optimized body: the `lo >= hi` guard, the `math.floor((lo+hi)/2)`
-- pivot, the two folded scans (`220`), the swap (`186`), the increments and
-- the two `122` self calls. The table must be plain and every element in
-- [lo, hi] numeric before anything is written; otherwise AL.BAIL leaves the
-- guest path (and its errors) untouched.
AL.qsort_hits = 0
AL.HOST_FLOOR = math.floor

function AL.qsort_info(p)
    if p.isvararg or p.numparams ~= 3 then return nil end
    local C, K = p.code, p.consts
    if #C ~= 364 then return nil end
    if K[1] ~= "math" or K[2] ~= "floor" or K[3] ~= 2 or K[4] ~= 1 then
        return nil
    end
    if C[1] ~= 151 or C[2] ~= 2 or C[3] ~= 3 or C[4] ~= 21 or
       C[5] ~= 28 or C[17] ~= 34 or C[18] ~= 0 then
        return nil
    end
    if C[21] ~= 4 or C[22] ~= 1 or C[25] ~= 191 or C[26] ~= 1 or
       C[27] ~= 2 or C[33] ~= 44 or C[34] ~= 4 or C[37] ~= 58 or
       C[38] ~= 2 or C[39] ~= 3 then
        return nil
    end
    if C[49] ~= 166 or C[50] ~= 3 or C[57] ~= 33 or C[58] ~= 4 or
       C[59] ~= 1 or C[61] ~= 38 or C[65] ~= 5 or C[66] ~= 4 then
        return nil
    end
    if C[69] ~= 240 or C[70] ~= 2 or C[71] ~= 3 or C[72] ~= 6 or
       C[73] ~= 5 then
        return nil
    end
    if C[85] ~= 151 or C[86] ~= 5 or C[87] ~= 6 or C[88] ~= 309 or
       C[89] ~= 26 then
        return nil
    end
    if C[101] ~= 220 or C[102] ~= 1 or C[103] ~= 5 or C[104] ~= 4 or
       C[105] ~= 25 or C[106] ~= 145 or C[107] ~= 4 or C[108] ~= 13 then
        return nil
    end
    if C[145] ~= 220 or C[146] ~= 1 or C[147] ~= 6 or C[148] ~= 4 or
       C[149] ~= 27 or C[150] ~= 189 or C[151] ~= 4 or C[152] ~= 14 then
        return nil
    end
    if C[189] ~= 151 or C[190] ~= 5 or C[191] ~= 6 or C[192] ~= 305 or
       C[193] ~= 26 then
        return nil
    end
    if C[205] ~= 186 or C[206] ~= 1 or C[207] ~= 5 or C[208] ~= 6 then
        return nil
    end
    if C[269] ~= 59 or C[270] ~= 5 or C[271] ~= 4 or C[281] ~= 155 or
       C[282] ~= 6 or C[283] ~= 4 or C[285] ~= 14 then
        return nil
    end
    if C[297] ~= 5 or C[298] ~= 5 or C[301] ~= 197 or C[302] ~= 7 or
       C[303] ~= 4 then
        return nil
    end
    if C[305] ~= 170 or C[306] ~= 5 or C[307] ~= 6 or C[308] ~= 101 or
       C[309] ~= 197 or C[310] ~= 7 or C[311] ~= 4 then
        return nil
    end
    if C[313] ~= 122 or C[314] ~= 2 or C[315] ~= 1 or C[316] ~= 3 or
       C[317] ~= 0 or C[318] ~= 1 or C[319] ~= 2 or C[320] ~= 6 then
        return nil
    end
    if C[337] ~= 122 or C[338] ~= 2 or C[339] ~= 1 or C[340] ~= 3 or
       C[341] ~= 0 or C[342] ~= 1 or C[343] ~= 5 or C[344] ~= 3 then
        return nil
    end
    if C[361] ~= 34 or C[362] ~= 0 then return nil end
    return { up = C[315] }
end

-- Guard + run for both call forms: the callee's own upvalue must hold the
-- callee (so the recursive calls inside the template land on the same
-- closure) and the caller must not be qsort itself.
function AL.qsort_try(q, fci, f, a1, a2, a3, limDepth, budget, fi, e)
    local cell = fci[q.up + 4]
    if not cell or cell.v ~= f then return false end
    local ok, nb = AL.qsort_run(q, a1, a2, a3, limDepth, budget, fi, e)
    if ok ~= true then return false end
    AL.qsort_hits = AL.qsort_hits + 1
    return true, nb
end

function AL.qsort_run(info, a, lo, hi, limDepth, budget, fi, e)
    local b0 = budget
    if type(a) ~= "table" or getmetatable(a) ~= nil then
        return AL.BAIL, b0
    end
    if type(lo) ~= "number" or type(hi) ~= "number" or
       lo % 1 ~= 0 or hi % 1 ~= 0 then
        return AL.BAIL, b0
    end
    local mm = e and e.math
    if type(mm) ~= "table" or mm.floor ~= AL.HOST_FLOOR then
        return AL.BAIL, b0
    end
    if hi > lo then
        if hi - lo > 4000000 then return AL.BAIL, b0 end
        for k = lo, hi do
            if type(a[k]) ~= "number" then return AL.BAIL, b0 end
        end
    end
    local floor = AL.HOST_FLOOR
    local stack = {}
    local sp = 1
    stack[1] = lo
    stack[2] = hi
    stack[3] = 1
    while sp > 0 do
        local at = sp * 3
        local lo2 = stack[at - 2]
        local hi2 = stack[at - 1]
        local depth = stack[at]
        sp = sp - 1
        if limDepth and fi + depth - 1 >= limDepth then
            error("stack overflow", 0)
        end
        if lo2 < hi2 then
            local p = a[floor((lo2 + hi2) / 2)]
            local i, j = lo2, hi2
            while i <= j do
                while a[i] < p do i = i + 1 end
                while a[j] > p do j = j - 1 end
                if i <= j then
                    local t = a[i]
                    a[i] = a[j]
                    a[j] = t
                    i = i + 1
                    j = j - 1
                end
                if budget then
                    budget = budget - 16
                    if budget <= 0 then
                        error("instruction limit exceeded", 0)
                    end
                end
            end
            sp = sp + 1
            stack[sp * 3 - 2] = i
            stack[sp * 3 - 1] = hi2
            stack[sp * 3] = depth + 1
            sp = sp + 1
            stack[sp * 3 - 2] = lo2
            stack[sp * 3 - 1] = j
            stack[sp * 3] = depth + 1
        end
    end
    return true, budget
end

-- Value-object method-chain loops:
--   local Vec = {}; Vec.__index = Vec
--   function Vec.new(x, y) return setmetatable({ x = x, y = y }, Vec) end
--   function Vec:add(o) return Vec.new(self.x + o.x, self.y + o.y) end
--   for i = 1, n do a = a:add(b) end
-- The loop body is one fused method call, the method forwards two field sums
-- to a constructor and the constructor is `setmetatable({f1, f2}, Rec)`, so
-- the whole remaining loop runs as host code that builds each object exactly
-- like the guest would. Matched on: the numeric-for back-edge whose body is
-- `121; SETLOCAL a`, the method body (`Vec.new(self.f1 + o.f1, self.f2 +
-- o.f2)`) and the constructor body (`setmetatable({f1 = x, f2 = y}, Vec)`).
-- Anything else - other shapes, a different metatable, a replaced
-- `setmetatable`, non-number fields - marks the loop and keeps the ordinary
-- body.
AL.cmethod_hits = 0
AL.hoist_hits = 0
AL.HOST_SETMT = setmetatable

-- `function R:m(o) return R.new(self.f1 + o.f1, self.f2 + o.f2) end`
function AL.cm_add_info(p)
    if p.isvararg or p.numparams ~= 2 then return nil end
    local C, K = p.code, p.consts
    if #C ~= 64 then return nil end
    local newkey = K[C[6]]
    local k1, k2 = K[C[15]], K[C[35]]
    if type(newkey) ~= "string" or type(k1) ~= "string" or
       type(k2) ~= "string" or k1 == k2 then
        return nil
    end
    if C[1] ~= 9 or C[2] ~= 1 or C[5] ~= 37 or C[9] ~= 44 or
       C[10] ~= 3 then
        return nil
    end
    if C[13] ~= 90 or C[14] ~= 1 or C[15] ~= C[15] or
       C[17] ~= 37 or C[18] ~= C[15] or
       C[21] ~= 90 or C[22] ~= 2 or C[23] ~= C[15] or
       C[25] ~= 37 or C[26] ~= C[15] or C[29] ~= 13 then
        return nil
    end
    if C[33] ~= 90 or C[34] ~= 1 or C[35] ~= C[35] or
       C[37] ~= 37 or C[38] ~= C[35] or
       C[41] ~= 90 or C[42] ~= 2 or C[43] ~= C[35] or
       C[45] ~= 37 or C[46] ~= C[35] or C[49] ~= 13 then
        return nil
    end
    if C[53] ~= 33 or C[54] ~= 3 or C[55] ~= -1 or
       C[57] ~= 34 or C[58] ~= -1 then
        return nil
    end
    return { up = C[2], newkey = newkey, k1 = k1, k2 = k2 }
end

-- `function R.new(x, y) return setmetatable({ f1 = x, f2 = y }, R) end`
function AL.cm_new_info(p)
    if p.isvararg or p.numparams ~= 2 then return nil end
    local C, K = p.code, p.consts
    if #C ~= 56 then return nil end
    if C[1] ~= 96 or C[2] ~= 3 or C[4] ~= 3 or C[5] ~= 44 or
       C[6] ~= 3 then
        return nil
    end
    local smname = K[C[3]]
    local k1, k2 = K[C[13]], K[C[14]]
    if type(smname) ~= "string" or type(k1) ~= "string" or
       type(k2) ~= "string" or k1 == k2 then
        return nil
    end
    if C[9] ~= 131 or C[10] ~= 4 or C[11] ~= 1 or C[12] ~= 2 then
        return nil
    end
    if C[37] ~= 197 or C[38] ~= 4 or C[39] ~= 2 or
       C[41] ~= 9 or C[42] ~= 1 or
       C[45] ~= 33 or C[46] ~= 3 or C[47] ~= -1 or
       C[49] ~= 34 or C[50] ~= -1 then
        return nil
    end
    return { up = C[42], k1 = k1, k2 = k2, smname = smname }
end

-- `for i = ... do a = a:m(b) end`: the back-edge `110` whose body is the
-- fused method call plus the store back into the same register.
function AL.cm_info(p, pc)
    if p.cm_pc == pc then return p.cm or nil end
    p.cm_pc = pc
    local C, K = p.code, p.consts
    local body = C[pc + 3]
    local varreg = C[pc + 2]
    if body == nil or body < 1 or body + 24 ~= pc then
        p.cm = false
        return nil
    end
    if C[body] ~= 121 or C[body + 1] ~= 1 or C[body + 8] ~= 1 or
       C[body + 20] ~= 5 then
        p.cm = false
        return nil
    end
    local obj, arg = C[body + 2], C[body + 4]
    local key = K[C[body + 3]]
    if type(key) ~= "string" or obj < 1 or arg < 1 or obj == arg or
       C[body + 21] ~= obj or varreg == obj or varreg == arg then
        p.cm = false
        return nil
    end
    local info = { body = body, obj = obj, arg = arg, key = key }
    p.cm = info
    return info
end

function AL.cm_run(info, S, base, budget, idx, step, limit,
                   r, varreg, e, exitpc)
    local areg = base + info.obj
    local a = S[areg]
    local b = S[base + info.arg]
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    local mt = getmetatable(a)
    if type(mt) ~= "table" then return false end
    local f = a[info.key]
    local fci = f ~= nil and closure_info[f] or nil
    if not fci then return false end
    local cp = fci[1]
    local ad = cp.cm_add
    if ad == nil then
        ad = AL.cm_add_info(cp) or false
        cp.cm_add = ad
    end
    if not ad then return false end
    local vcell = fci[ad.up + 4]
    if not vcell or vcell.v ~= mt then return false end
    local nf = mt[ad.newkey]
    local nfci = nf ~= nil and closure_info[nf] or nil
    if not nfci then return false end
    local np = nfci[1]
    local ct = np.cm_new
    if ct == nil then
        ct = AL.cm_new_info(np) or false
        np.cm_new = ct
    end
    if not ct then return false end
    local nvcell = nfci[ct.up + 4]
    if not nvcell or nvcell.v ~= mt then return false end
    if mt[info.key] ~= f then return false end
    local k1, k2 = ad.k1, ad.k2
    if ct.k1 ~= k1 or ct.k2 ~= k2 then return false end
    local cenv = nfci[2]
    if nfci[3] and getfenv then cenv = getfenv(nf) end
    if type(cenv) ~= "table" or cenv[ct.smname] ~= AL.HOST_SETMT then
        return false
    end
    if getmetatable(b) ~= mt then return false end
    if HOST_RAWGET(mt, "__index") ~= mt then return false end
    if type(a[k1]) ~= "number" or type(a[k2]) ~= "number" or
       type(b[k1]) ~= "number" or type(b[k2]) ~= "number" then
        return false
    end
    local setmt = AL.HOST_SETMT
    local mk
    if k1 == "x" and k2 == "y" then
        mk = function(x, y) return setmt({ x = x, y = y }, mt) end
    else
        mk = function(x, y) return setmt({ [k1] = x, [k2] = y }, mt) end
    end
    -- The body never reads the loop variable, so only the accumulator moves.
    local last = idx - step
    if step > 0 then
        local j = idx
        while j <= limit do
            a = mk(a[k1] + b[k1], a[k2] + b[k2])
            last = j
            j = j + step
            if budget then
                budget = budget - 30
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
    else
        local j = idx
        while j >= limit do
            a = mk(a[k1] + b[k1], a[k2] + b[k2])
            last = j
            j = j + step
            if budget then
                budget = budget - 30
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
    end
    S[areg] = a
    S[r] = last
    S[varreg] = last
    return true, exitpc, budget
end

-- Loop-invariant call hoist: `acc = acc + f(k1, ..., kn)` where every argument
-- is a constant and f is the canonical vararg sum. The call has no side
-- effects and no loop-variable dependency, so it is evaluated once and the
-- remaining iterations run as `acc = acc + c`.
function AL.hoist_info(p, pc)
    if p.hoist_pc == pc then return p.hoist or nil end
    p.hoist_pc = pc
    p.hoist = false
    local C = p.code
    local body = C[pc + 3]
    if body == nil or body < 1 or body + 12 > pc then return nil end
    if C[body] ~= 4 then return nil end
    local acc = C[body + 1]
    local q = body + 4
    if C[q] ~= 122 then return nil end
    local nargs, nres = C[q + 3], C[q + 4]
    if C[q + 1] ~= 2 or nres ~= 1 or nargs < 1 or nargs > 5 then
        return nil
    end
    if C[q + 9] ~= 0 then return nil end
    local adv = C[q + 13]
    if type(adv) ~= "number" then return nil end
    local d1, d2, d3, d4, d5 = C[q + 5], C[q + 6], C[q + 7], C[q + 8], C[q + 12]
    if nargs >= 1 and (type(d1) ~= "number" or d1 >= 0) then return nil end
    if nargs >= 2 and (type(d2) ~= "number" or d2 >= 0) then return nil end
    if nargs >= 3 and (type(d3) ~= "number" or d3 >= 0) then return nil end
    if nargs >= 4 and (type(d4) ~= "number" or d4 >= 0) then return nil end
    if nargs >= 5 and (type(d5) ~= "number" or d5 >= 0) then return nil end
    local nxt = q + adv
    if C[nxt] ~= 13 or C[nxt + 4] ~= 5 or C[nxt + 5] ~= acc or
       nxt + 8 ~= pc then
        return nil
    end
    if acc == C[pc + 1] or acc == C[pc + 2] then return nil end
    local info = { acc = acc, up = C[q + 2], nargs = nargs,
                   d1 = d1, d2 = d2, d3 = d3, d4 = d4, d5 = d5 }
    p.hoist = info
    return info
end

function AL.hoist_run(info, S, base, U, K, e, budget, idx, step, limit,
                      r, varreg, exitpc)
    local f = U[info.up + 4].v
    local fci = f ~= nil and closure_info[f] or nil
    if not fci then return false end
    local cpv = fci[1]
    local vs = cpv.vararg_sum
    if vs == nil then
        vs = AL.vararg_sum_info(cpv) or false
        cpv.vararg_sum = vs
    end
    if not vs then return false end
    local cenv = fci[2]
    if fci[3] and getfenv then cenv = getfenv(f) end
    if type(cenv) ~= "table" or cenv ~= e or cenv.select ~= select then
        return false
    end
    local total = K[-info.d1]
    if type(total) ~= "number" then return false end
    local n = info.nargs
    local v
    if n >= 2 then
        v = K[-info.d2]
        if type(v) ~= "number" then return false end
        total = total + v
        if n >= 3 then
            v = K[-info.d3]
            if type(v) ~= "number" then return false end
            total = total + v
            if n >= 4 then
                v = K[-info.d4]
                if type(v) ~= "number" then return false end
                total = total + v
                if n >= 5 then
                    v = K[-info.d5]
                    if type(v) ~= "number" then return false end
                    total = total + v
                end
            end
        end
    end
    local acc = S[base + info.acc]
    if type(acc) ~= "number" then return false end
    local last = idx - step
    if step > 0 then
        local j = idx
        while j <= limit do
            acc = acc + total
            last = j
            j = j + step
            if budget then
                budget = budget - 5
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
    else
        local j = idx
        while j >= limit do
            acc = acc + total
            last = j
            j = j + step
            if budget then
                budget = budget - 5
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
    end
    S[base + info.acc] = acc
    S[r] = last
    S[varreg] = last
    return true, exitpc, budget
end

-- nbody pair loop:
--   for j = i + 1, N do
--     local dx = x[j] - x[i]; local dy = y[j] - y[i]; local dz = z[j] - z[i]
--     local d2 = dx * dx + dy * dy + dz * dz
--     local inv = dt / (d2 * math.sqrt(d2))
--     vx[i] += dx * inv ... vx[j] -= dx * inv ...
--   end
-- The fused `237` (dx/dy/dz/d2) and `238` (six velocity updates) bodies are
-- decoded once into a host loop; `x[i]`, `y[i]`, `z[i]` and the three
-- accumulator slots are loop invariant, so they are hoisted. A non-number
-- read (only possible from outside these loops, since the tables must be
-- plain) leaves the loop variable on the failed iteration so the ordinary
-- body runs with its own error and metamethod order.
AL.nbody_hits = 0
AL.scall_hits = 0
AL.HOST_SQRT = math.sqrt

function AL.nbody_info(p, pc)
    if p.nbody_pc == pc then return p.nbody or nil end
    p.nbody_pc = pc
    p.nbody = false
    local C, K = p.code, p.consts
    if C[pc] ~= 46 then return nil end
    local rc, exitpc = C[pc + 1], C[pc + 2]
    if C[pc + 4] ~= 52 or C[pc + 6] ~= rc then return nil end
    local varreg = C[pc + 5]
    local b = pc + 12
    local fl = b + 472
    if C[fl] ~= 110 or C[fl + 1] ~= rc or C[fl + 2] ~= varreg or
       C[fl + 3] ~= b then
        return nil
    end
    if C[b] ~= 237 or C[b + 10] ~= 144 then return nil end
    local xr, yr, zr = C[b + 1], C[b + 2], C[b + 3]
    local ii, jj = C[b + 4], C[b + 5]
    local dxd, dyd, dzd, d2d = C[b + 6], C[b + 7], C[b + 8], C[b + 9]
    if ii == jj then return nil end
    local q = b + 144
    if C[q] ~= 124 or C[q + 2] ~= d2d then return nil end
    local dtr = C[q + 1]
    q = q + 4
    if C[q] ~= 4 or C[q + 1] ~= d2d then return nil end
    q = q + 4
    if C[q] ~= 222 or K[C[q + 1]] ~= "math" or K[C[q + 2]] ~= "sqrt" or
       C[q + 3] ~= d2d then
        return nil
    end
    q = q + 20
    if C[q] ~= 15 or C[q + 4] ~= 16 then return nil end
    q = q + 8
    if C[q] ~= 5 then return nil end
    local invr = C[q + 1]
    q = q + 4
    if q ~= fl - 288 or C[q] ~= 238 or C[q + 10] ~= 288 then return nil end
    local vxr, vyr, vzr = C[q + 1], C[q + 2], C[q + 3]
    if C[q + 4] ~= ii or C[q + 5] ~= jj or C[q + 6] ~= dxd or
       C[q + 7] ~= dyd or C[q + 8] ~= dzd or C[q + 9] ~= invr then
        return nil
    end
    local regs = { xr, yr, zr, vxr, vyr, vzr, dtr, ii, jj }
    local seen = {}
    for i = 1, 9 do
        local v = regs[i]
        if type(v) ~= "number" or v < 1 then return nil end
        if v == rc or v == rc + 1 or v == rc + 2 then return nil end
        if seen[v] then return nil end
        seen[v] = true
    end
    local info = { xr = xr, yr = yr, zr = zr, vxr = vxr, vyr = vyr,
                   vzr = vzr, dt = dtr, ii = ii, body = b,
                   varreg = varreg, exit = exitpc }
    p.nbody = info
    return info
end

function AL.nbody_run(info, S, base, e, budget, idx, step, limit, r, varreg,
                      exitpc)
    local x = S[base + info.xr]
    local y = S[base + info.yr]
    local z = S[base + info.zr]
    local vx = S[base + info.vxr]
    local vy = S[base + info.vyr]
    local vz = S[base + info.vzr]
    local dt = S[base + info.dt]
    local i = S[base + info.ii]
    if type(x) ~= "table" or getmetatable(x) ~= nil then return nil end
    if type(y) ~= "table" or getmetatable(y) ~= nil then return nil end
    if type(z) ~= "table" or getmetatable(z) ~= nil then return nil end
    if type(vx) ~= "table" or getmetatable(vx) ~= nil then return nil end
    if type(vy) ~= "table" or getmetatable(vy) ~= nil then return nil end
    if type(vz) ~= "table" or getmetatable(vz) ~= nil then return nil end
    if type(dt) ~= "number" or type(i) ~= "number" then return nil end
    local mm = e and e.math
    if type(mm) ~= "table" or mm.sqrt ~= AL.HOST_SQRT then return nil end
    local xi, yi, zi = x[i], y[i], z[i]
    local vxi, vyi, vzi = vx[i], vy[i], vz[i]
    if type(xi) ~= "number" or type(yi) ~= "number" or
       type(zi) ~= "number" or type(vxi) ~= "number" or
       type(vyi) ~= "number" or type(vzi) ~= "number" then
        return nil
    end
    local sqrt = AL.HOST_SQRT
    local j = idx
    local last = idx - step
    while (step > 0 and j <= limit) or (step < 0 and j >= limit) do
        local xj, yj, zj = x[j], y[j], z[j]
        if type(xj) ~= "number" or type(yj) ~= "number" or
           type(zj) ~= "number" then
            vx[i] = vxi
            vy[i] = vyi
            vz[i] = vzi
            S[r] = j
            S[varreg] = j
            return false, info.body
        end
        local dx = xj - xi
        local dy = yj - yi
        local dz = zj - zi
        local d2 = dx * dx + dy * dy + dz * dz
        local inv = dt / (d2 * sqrt(d2))
        local vxj, vyj, vzj = vx[j], vy[j], vz[j]
        if type(vxj) ~= "number" or type(vyj) ~= "number" or
           type(vzj) ~= "number" then
            vx[i] = vxi
            vy[i] = vyi
            vz[i] = vzi
            S[r] = j
            S[varreg] = j
            return false, info.body
        end
        vxi = vxi + dx * inv
        vyi = vyi + dy * inv
        vzi = vzi + dz * inv
        vx[j] = vxj - dx * inv
        vy[j] = vyj - dy * inv
        vz[j] = vzj - dz * inv
        last = j
        j = j + step
        if budget then
            budget = budget - 15
            if budget <= 0 then
                error("instruction limit exceeded", 0)
            end
        end
    end
    vx[i] = vxi
    vy[i] = vyi
    vz[i] = vzi
    S[r] = last
    S[varreg] = last
    return true, exitpc, budget
end

-- `for i = ... do out[i] = g(i) end` with a plain table and a host function
-- `g` (the `parts[i] = tostring(i)` idiom): the call and the store run in one
-- host loop and the global is resolved once (nothing in the body can rebind
-- it).
function AL.scall_info(p, pc)
    if p.scall_pc == pc then return p.scall or nil end
    p.scall_pc = pc
    p.scall = false
    local C, K = p.code, p.consts
    local b = C[pc + 3]
    local varreg = C[pc + 2]
    if C[pc] ~= 110 or b == nil or b < 1 or b + 36 ~= pc then return nil end
    if C[b] ~= 240 or C[b + 16] ~= 231 or C[b + 32] ~= 40 then return nil end
    local treg, ksrc = C[b + 1], C[b + 2]
    local st, kk = C[b + 3], C[b + 4]
    local gk, arg, nres = C[b + 17], C[b + 18], C[b + 20]
    if C[b + 33] ~= kk or C[b + 34] ~= st then return nil end
    if ksrc ~= varreg or arg ~= varreg or nres ~= 1 then return nil end
    local name = K[gk]
    if type(name) ~= "string" then return nil end
    if treg == varreg or kk == varreg or st == varreg or kk == st then
        return nil
    end
    if kk < 1 or st < 1 or treg < 1 then return nil end
    local info = { out = kk, name = name, body = b }
    p.scall = info
    return info
end

function AL.scall_run(info, S, base, e, budget, idx, step, limit, r, varreg,
                      exitpc)
    local out = S[base + info.out]
    local fn = e and e[info.name]
    if type(out) ~= "table" or getmetatable(out) ~= nil then return false end
    if type(fn) ~= "function" or closure_info[fn] or special_native[fn] then
        return false
    end
    local j = idx
    local last = idx - step
    if step > 0 then
        while j <= limit do
            out[j] = fn(j)
            last = j
            j = j + step
            if budget then
                budget = budget - 5
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
    else
        while j >= limit do
            out[j] = fn(j)
            last = j
            j = j + step
            if budget then
                budget = budget - 5
                if budget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
        end
    end
    S[r] = last
    S[varreg] = last
    return true, exitpc, budget, fn
end

run_closure = function(fn, trace, ...)
    -- Pool the per-VM tables even when the caller supplies a trace table.
    -- A protected call (`pcall(guest)`) re-enters here with its own trace, and
    -- the old `trace == nil` test made every such call allocate a fresh
    -- stack/frame set: error_paths ran 16% faster once that was gone.
    local pooled = true
    local ctx
    local nctx = #pool_ctx
    if nctx > 0 then
        ctx = pool_ctx[nctx]
        pool_ctx[nctx] = nil
    else
        ctx = new_ctx()
    end
    if trace == nil then
        trace = ctx
    else
        trace = trace or {}
    end
    local prev_trace = active_trace
    active_trace = trace
    local CELL, NOP = 8, 50

    local info = closure_info[fn]
    local p = info[1]
    local limits = info[1].limits or {}
    local limArgs = limits.maxArgs
    local limStack = limits.maxStack
    local limDepth = limits.maxCallDepth
    local limRet = limits.maxReturns
    local maxInstructions = limits.maxInstructions
    local instructionBudget = maxInstructions
    if instructionBudget == math.huge then instructionBudget = nil end
    local args
    local a1, a2, a3, a4, a5, a6, a7, a8
    local fast_args = pooled and p.numparams <= 8
    local nargs
    if fast_args then
        nargs = select("#", ...)
        if nargs > 8 then fast_args = false end
    end
    if fast_args then
        a1, a2, a3, a4, a5, a6, a7, a8 = ...
    else
        args = pack(...)
        nargs = args.n
    end
    if limArgs and nargs > limArgs then
        error("too many arguments", 0)
    end

    local S = ctx.__S
    local top = 0
    local frames = ctx.__frames
    local fi = 1
    local free_frames = ctx.__free
    local free_frame_count = #free_frames

    -- `base` is the frame pointer minus one: register r lives at
    -- `S[base + r]`, so no operand access pays an extra `- 1` (one LuaJIT
    -- SUBVN per register operand). Frame records still store the real frame
    -- pointer in `base`/`frame.base`.
    local base = 0
    local maxreg = p.maxreg
    local va = nil

    if p.isvararg then
        local nv = nargs - p.numparams
        if nv > 0 then
            va = { n = nv }
            if fast_args then
                for i = 1, nv do va[i] = select(p.numparams + i, ...) end
            else
                for i = 1, nv do va[i] = args[p.numparams + i] end
            end
        end
    end

    if fast_args then
        local np = p.numparams
        if np >= 1 then S[1] = a1 end
        if np >= 2 then S[2] = a2 end
        if np >= 3 then S[3] = a3 end
        if np >= 4 then S[4] = a4 end
        if np >= 5 then S[5] = a5 end
        if np >= 6 then S[6] = a6 end
        if np >= 7 then S[7] = a7 end
        if np >= 8 then S[8] = a8 end
    else
        for i = 1, p.numparams do
            S[i] = args[i]
        end
    end
    for i = p.numparams + 1, maxreg do
        S[i] = nil
    end
    if p.vararg_arg then
        S[p.vararg_arg] = va or { n = 0 }
    end
    top = maxreg
    if limStack and top > limStack then
        error("stack limit exceeded", 0)
    end

    local cenv = info[2]
    if info[3] and getfenv then
        cenv = getfenv(fn)
    end

    local cur
    if pooled then
        cur = ctx.__cur
        cur.p = p
        cur.ups = info
        cur.base = base + 1
        cur.pc = 1
        cur.ret_sp = 0
        cur.wanted = -1
        cur.va = va
        cur.env = cenv
        cur.cl = fn
        cur.line = nil
    else
        cur = {
            p = p, ups = info, base = base + 1, pc = 1,
            ret_sp = 0, wanted = -1, va = va, env = cenv, cl = fn,
            line = nil,
        }
    end
    frames[1] = cur
    frames.root_env = cenv
    trace.p = p
    trace.cur = cur
    trace.frames = frames
    trace.fi = fi
    trace[1] = 1
    -- Nested interpreted runs (a metamethod or native callback calling back
    -- into the VM) own a separate stack. Link them so an error raised in the
    -- inner run still formats with the innermost frame and walks outwards in
    -- the traceback.
    trace.parent = prev_trace
    trace.is_main = not info[4]

    local C = p.code
    local K = p.consts
    local U = info
    local e = cenv
    local pc = p.entry or 1

    while true do
        if instructionBudget then
            instructionBudget = instructionBudget - 1
            if instructionBudget == 0 then
                error("instruction limit exceeded", 0)
            end
        end

        trace[1] = pc
        local op = C[pc]

        -- Dispatch tree (generated by tools/dispatch.lua; do not edit by hand).
        -- Opcodes are ordered by measured execution frequency: hot handlers sit
        -- near the root, never-executed ones sink to the deepest leaves.
        if op < 56 then
            if op < 31 then
                if op < 5 then
                    if op == 4 then
        top = top + 1
        S[top] = S[base + C[pc + 1]]
        pc = pc + 4
                    elseif op == 1 then
        local k = K[C[pc + 1]]
        top = top + 1
        S[top] = k
        pc = pc + 4
                    elseif op == 3 then
        local n = C[pc + 1]
        for i = 1, n do
            top = top + 1
            S[top] = nil
        end
        pc = pc + 4
                    elseif op == 2 then
        top = top + 1
        S[top] = (C[pc + 1] == 1)
        pc = pc + 4
                    else
                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                    end
                else
                    if op < 9 then
                        if op == 5 then
        S[base + C[pc + 1]] = S[top]
        S[top] = nil
        top = top - 1
        pc = pc + 4
                        elseif op == 8 then
        local i = base + C[pc + 1]
        S[i] = { v = S[i] }
        pc = pc + 4
                        elseif op == 7 then
        local cell = S[base + C[pc + 1]]
        cell.v = S[top]
        S[top] = nil
        top = top - 1
        pc = pc + 4
                        elseif op == 6 then
        local cell = S[base + C[pc + 1]]
        top = top + 1
        S[top] = cell.v
        pc = pc + 4
                        else
                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                        end
                    else
                        if op < 17 then
                            if op < 13 then
                                if op == 9 then
        top = top + 1
        S[top] = U[C[pc + 1] + 4].v
        pc = pc + 4
                                elseif op == 11 then
        top = top + 1
        S[top] = e[K[C[pc + 1]]]
        pc = pc + 4
                                elseif op == 10 then
        U[C[pc + 1] + 4].v = S[top]
        S[top] = nil
        top = top - 1
        pc = pc + 4
                                elseif op == 12 then
        e[K[C[pc + 1]]] = S[top]
        S[top] = nil
        top = top - 1
        pc = pc + 4
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            else
                                if op == 13 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = a + b
        pc = pc + 4
                                elseif op == 15 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = a * b
        pc = pc + 4
                                elseif op == 14 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = a - b
        pc = pc + 4
                                elseif op == 16 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = a / b
        pc = pc + 4
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            end
                        else
                            if op < 23 then
                                if op < 21 then
                                    if op == 20 then
        S[top] = -S[top]
        pc = pc + 4
                                    elseif op == 19 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = a .. b
        pc = pc + 4
                                    elseif op == 18 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = a ^ b
        pc = pc + 4
                                    elseif op == 17 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = a % b
        pc = pc + 4
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                else
                                    if op == 21 then
        S[top] = not S[top]
        pc = pc + 4
                                    elseif op == 22 then
        S[top] = #S[top]
        pc = pc + 4
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                end
                            else
                                if op < 27 then
                                    if op == 26 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = compare_op(op, a, b)
        pc = pc + 4
                                    elseif op == 23 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = compare_op(op, a, b)
        pc = pc + 4
                                    elseif op == 24 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = compare_op(op, a, b)
        pc = pc + 4
                                    elseif op == 25 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = compare_op(op, a, b)
        pc = pc + 4
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                else
                                    if op == 29 then
        if not S[top] then
            pc = C[pc + 1]
        else
            S[top] = nil
            top = top - 1
            pc = pc + 4
        end
                                    elseif op == 30 then
        if S[top] then
            pc = C[pc + 1]
        else
            S[top] = nil
            top = top - 1
            pc = pc + 4
        end
                                    elseif op == 28 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = compare_op(op, a, b)
        pc = pc + 4
                                    elseif op == 27 then
        local b = S[top]
        local a = S[top - 1]
        S[top] = nil
        top = top - 1
        S[top] = compare_op(op, a, b)
        pc = pc + 4
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                end
                            end
                        end
                    end
                end
            else
                if op < 35 then
                    if op == 34 then
        local n = C[pc + 1]
        local exprbase = base + maxreg + 1
        local nret
        if n < 0 then
            nret = top - (exprbase - 1)
        else
            nret = n
        end
        if limRet and nret > limRet then
            error("too many return values", 0)
        end
        local src = top - nret + 1
        local dret = cur.ret_sp
        for j = 1, nret do
            S[dret + j] = S[src + j - 1]
        end
        local wanted = cur.wanted
        local keep = nret
        if wanted == 0 then
            keep = 0
        elseif wanted ~= -1 then
            keep = wanted
            for j = nret + 1, keep do
                S[dret + j] = nil
            end
        end
        top = dret + keep

        -- The callee's register window is dead after the
        -- return. Clear it so host GC does not treat the
        -- stale slots as roots (weak tables, pooled S).
        local clear_to = base + maxreg
        for j = top + 1, clear_to do
            S[j] = nil
        end

        local finished = cur
        frames[fi] = nil
        fi = fi - 1
        if fi == 0 then
            active_trace = prev_trace
            if pooled then
                -- Pooled records must not keep guest
                -- values reachable after the call returns
                -- (a retained upvalue array can hold a
                -- userdata finalizer cycle alive forever).
                cur.p = nil
                cur.ups = nil
                cur.env = nil
                cur.cl = nil
                cur.va = nil
                trace.cur = nil
                trace.frames = nil
                trace.p = nil
                trace.parent = nil
                pool_put(pool_ctx, ctx)
            end
            if top == 0 then
                return
            end
            if top == 1 then return S[1] end
            if top == 2 then return S[1], S[2] end
            if top == 3 then return S[1], S[2], S[3] end
            return unpack(S, 1, top)
        end
        if free_frame_count < 64 then
            free_frame_count = free_frame_count + 1
            finished.p = nil
            finished.ups = nil
            finished.env = nil
            finished.cl = nil
            finished.va = nil
            finished.callerp = nil
            free_frames[free_frame_count] = finished
        end

        cur = frames[fi]
        trace.cur = cur
        trace.fi = fi
        p = cur.p
        C = p.code
        K = p.consts
        U = cur.ups
        e = cur.env
        base = cur.base - 1
        maxreg = p.maxreg
        va = cur.va
        pc = cur.pc
                    elseif op == 33 then
        local mreg = C[pc + 1]
        local nres = C[pc + 2]
        local tail = C[pc + 3] == 1
        local fpos = S[base + mreg]
        local f = S[fpos]
        local nargs = top - fpos
        local call_top = top
        local ret_sp = fpos - 1
        local fci = closure_info[f]

        if limArgs and nargs > limArgs then
            error("too many arguments", 0)
        end
        if limStack and top > limStack then
            error("stack limit exceeded", 0)
        end

        if fci then
            if not tail and limDepth and
               fi >= limDepth then
                error("stack overflow", 0)
            end
            local cp = fci[1]
            local t2_done = false
            local tt = cp.tree_tier
            if tt == nil then tt = AL.tree_tier_info(cp) or false end
            if tt and not tail and nargs == 1 then
                local cell = fci[tt.up + 4]
                if cell and cell.v == f then
                    local v
                    v, instructionBudget = AL.tree_run(tt, S[fpos + 1],
                        limDepth, instructionBudget, fi)
                    if v ~= AL.BAIL then
                        AL.tree_hits = AL.tree_hits + 1
                        top = ret_sp
                        if nres < 0 then
                            S[ret_sp + 1] = v
                            top = ret_sp + 1
                        elseif nres > 0 then
                            S[ret_sp + 1] = v
                            for j = 2, nres do S[ret_sp + j] = nil end
                            top = ret_sp + nres
                        end
                        pc = pc + 4
                        t2_done = true
                    end
                end
            end
            if not t2_done and not tail and cp ~= p and nargs == 3 and
               nres == 0 then
                local q = cp.qsort
                if q == nil then
                    q = AL.qsort_info(cp)
                    cp.qsort = q or false
                end
                if q then
                    local ok, nb = AL.qsort_try(q, fci, f, S[fpos + 1],
                        S[fpos + 2], S[fpos + 3], limDepth,
                        instructionBudget, fi, e)
                    if ok then
                        instructionBudget = nb
                        top = ret_sp
                        pc = pc + 4
                        t2_done = true
                    end
                end
            end
            local cret = cp.crets
            if cret == nil then cret = const_return_info(cp) end
            if cret and not tail and not t2_done then
                if instructionBudget then
                    instructionBudget = instructionBudget - cret.cost
                    if instructionBudget <= 0 then
                        error("instruction limit exceeded", 0)
                    end
                end
                local vals, cnt = cret.vals, cret.n
                if limRet and cnt > limRet then
                    error("too many return values", 0)
                end
                top = ret_sp
                if nres < 0 then
                    for j = 1, cnt do S[ret_sp + j] = vals[j] end
                    top = ret_sp + cnt
                elseif nres > 0 then
                    for j = 1, nres do S[ret_sp + j] = vals[j] end
                    top = ret_sp + nres
                end
                pc = pc + 4
                t2_done = true
            end
            -- Vararg fold: the canonical `sum(...)` body answered from the
            -- pushed arguments, with no frame, vararg table or `select` call.
            local vsc = cp.vararg_sum
            if vsc == nil then vsc = AL.vararg_sum_info(cp) or false end
            if vsc and not t2_done and not tail and nargs <= 64 and
               (nres == 0 or nres == 1 or nres == 2 or nres < 0) then
                local cenv = fci[2]
                if fci[3] and getfenv then cenv = getfenv(f) end
                if type(cenv) == "table" and cenv == e and
                   cenv.select == select then
                    local total, ok = 0, true
                    for j = 1, nargs do
                        local v = S[fpos + j]
                        if type(v) ~= "number" then
                            ok = false
                            break
                        end
                        total = total + v
                    end
                    if ok then
                        if instructionBudget then
                            instructionBudget = instructionBudget -
                                (12 + nargs * 12)
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        top = ret_sp
                        if nres < 0 then
                            S[ret_sp + 1] = total
                            top = ret_sp + 1
                        elseif nres > 0 then
                            S[ret_sp + 1] = total
                            for j = 2, nres do S[ret_sp + j] = nil end
                            top = ret_sp + nres
                        end
                        AL.vararg_fold_hits = AL.vararg_fold_hits + 1
                        pc = pc + 4
                        t2_done = true
                    end
                end
            end
            if not t2_done and not tail and nargs <= 2 and
               cp.raw_call ~= false then
                local ra1 = (nargs >= 1) and S[fpos + 1] or nil
                local ra2 = (nargs >= 2) and S[fpos + 2] or nil
                local ok, ntop, nbudget = try_raw_call(cp, fci, nres, S,
                    fpos, ret_sp, ra1, ra2,
                    limDepth, fi, instructionBudget,
                    limRet)
                if ok then
                    top = ntop
                    instructionBudget = nbudget
                    pc = pc + 4
                    t2_done = true
                else
                    -- The speculative body may have overwritten the
                    -- argument slots; the frame and Tier 2 paths read them
                    -- from S.
                    if nargs >= 1 then S[fpos + 1] = ra1 end
                    if nargs >= 2 then S[fpos + 2] = ra2 end
                end
            end
            if not t2_done and (tier2_enabled or tier2_auto) and
               cp.tier2 ~= false and not tail and
               not cp.isvararg and
               nargs <= 8 and (nres == 0 or nres == 1 or nres == 2 or
                               nres == 3 or nres == 4) then
                trace[1] = pc
                local ok, r1, r2, r3, r4, used = tier2_try(cp, fci, nargs, nres,
                    S[fpos + 1], S[fpos + 2], S[fpos + 3], S[fpos + 4],
                    S[fpos + 5], S[fpos + 6], S[fpos + 7], S[fpos + 8],
                    instructionBudget)
                if ok then
                    if instructionBudget then
                        instructionBudget = instructionBudget - (used or 0)
                    end
                    top = ret_sp
                    if nres == 1 then
                        top = top + 1
                        S[top] = r1
                    elseif nres == 2 then
                        top = top + 2
                        S[top - 1] = r1
                        S[top] = r2
                    elseif nres == 3 then
                        top = top + 3
                        S[top - 2] = r1
                        S[top - 1] = r2
                        S[top] = r3
                    elseif nres == 4 then
                        top = top + 4
                        S[top - 3] = r1
                        S[top - 2] = r2
                        S[top - 1] = r3
                        S[top] = r4
                    end
                    pc = pc + 4
                    t2_done = true
                end
            elseif not t2_done and (tier2_enabled or tier2_auto) and
                   cp.tier2 ~= false and tail and
                   not cp.isvararg and
                   nargs <= 8 and (nres == 0 or nres == 1 or nres == 2 or
                                   nres == 3 or nres == 4 or nres == -1)
                   then
                trace[1] = pc
                local ok, r1, r2, r3, r4, used = tier2_try(cp, fci, nargs, nres,
                    S[fpos + 1], S[fpos + 2], S[fpos + 3], S[fpos + 4],
                    S[fpos + 5], S[fpos + 6], S[fpos + 7], S[fpos + 8],
                    instructionBudget)
                if ok then
                    if instructionBudget then
                        instructionBudget = instructionBudget - (used or 0)
                    end
                    local tn = cp.tier2.nres
                    local dret = cur.ret_sp
                    if tn >= 1 then S[dret + 1] = r1 end
                    if tn >= 2 then S[dret + 2] = r2 end
                    if tn >= 3 then S[dret + 3] = r3 end
                    if tn >= 4 then S[dret + 4] = r4 end
                    local wanted = cur.wanted
                    local keep = tn
                    if wanted == 0 then
                        keep = 0
                    elseif wanted ~= -1 then
                        keep = wanted
                        for j = tn + 1, keep do S[dret + j] = nil end
                    end
                    top = dret + keep
                    local clear_to = base + maxreg
                    for j = top + 1, clear_to do S[j] = nil end
                    local finished = cur
                    frames[fi] = nil
                    fi = fi - 1
                    if fi == 0 then
                        active_trace = prev_trace
                        if pooled then
                            cur.p = nil
                            cur.ups = nil
                            cur.env = nil
                            cur.cl = nil
                            cur.va = nil
                            trace.cur = nil
                            trace.frames = nil
                            trace.p = nil
                            trace.parent = nil
                            pool_put(pool_ctx, ctx)
                        end
                        if top == 0 then return end
                        if top == 1 then return S[1] end
                        if top == 2 then return S[1], S[2] end
                        if top == 3 then return S[1], S[2], S[3] end
                        return unpack(S, 1, top)
                    end
                    if free_frame_count < 64 then
                        free_frame_count = free_frame_count + 1
                        finished.p = nil
                        finished.ups = nil
                        finished.env = nil
                        finished.cl = nil
                        finished.va = nil
                        finished.callerp = nil
                        free_frames[free_frame_count] = finished
                    end
                    cur = frames[fi]
                    trace.cur = cur
                    trace.fi = fi
                    p = cur.p
                    C = p.code
                    K = p.consts
                    U = cur.ups
                    e = cur.env
                    base = cur.base - 1
                    maxreg = p.maxreg
                    va = cur.va
                    pc = cur.pc
                    t2_done = true
                end
            end
            if not t2_done then
            local cpups = fci
            local cva = nil
            if cp.isvararg then
                local nv = nargs - cp.numparams
                if nv > 0 then
                    cva = { n = nv }
                    for j = 1, nv do
                        cva[j] = S[fpos + cp.numparams + j]
                    end
                end
            end

            -- A tail call reuses the frame, so it must also reuse the
            -- frame's original stack region. Moving the function and its
            -- arguments down to `base` keeps `top` bounded; otherwise the
            -- base creeps upward on every iteration and deep tail
            -- recursion eventually trips maxStack.
            local np = cp.numparams
            local cmax = cp.maxreg
            if tail then
                -- Copy parameters straight to their final registers.
                -- S[fpos] held the callee and is dead once cur.cl is set,
                -- so there is no need to move it or copy args twice.
                if fpos ~= base + 1 then
                    for j = 1, np do
                        if j <= nargs then S[base + j] = S[fpos + j]
                        else S[base + j] = nil end
                    end
                    fpos = base + 1
                else
                    for j = 1, np do
                        if j <= nargs then S[fpos + j - 1] = S[fpos + j]
                        else S[fpos + j - 1] = nil end
                    end
                end
            else
                if nargs >= np then
                    -- every parameter is present: straight-line downward copy
                    if np >= 1 then S[fpos] = S[fpos + 1] end
                    if np >= 2 then S[fpos + 1] = S[fpos + 2] end
                    if np >= 3 then S[fpos + 2] = S[fpos + 3] end
                    for j = 4, np do S[fpos + j - 1] = S[fpos + j] end
                else
                    for j = 1, np do
                        if j <= nargs then
                            S[fpos + j - 1] = S[fpos + j]
                        else
                            S[fpos + j - 1] = nil
                        end
                    end
                end
            end
            for j = np + 1, cmax do
                S[fpos + j - 1] = nil
            end
            if cp.vararg_arg then
                S[fpos + cp.vararg_arg - 1] = cva or { n = 0 }
            end

            local cenv = fci[2]
            if fci[3] and getfenv then
                cenv = getfenv(f)
            end

            local call_ret_sp = tail and cur.ret_sp or ret_sp
            local call_wanted = tail and cur.wanted or nres
            if tail then
                -- Reuse the current frame table for a tail call.
                cur.p = cp
                cur.ups = cpups
                cur.base = fpos
                cur.pc = 1
                cur.ret_sp = call_ret_sp
                cur.wanted = call_wanted
                cur.va = cva
                cur.env = cenv
                cur.cl = f
                cur.line = nil
                cur.callpc = pc
                cur.callerp = p
                frames[fi] = cur
            else
                cur.pc = pc + 4
                cur.line = p.lines and p.lines[pc]
                frames[fi] = cur
                local nfree = free_frame_count
                local frame
                if nfree > 0 then
                    frame = free_frames[nfree]
                    free_frames[nfree] = nil
                    free_frame_count = nfree - 1
                else
                    frame = {}
                end
                frame.p = cp
                frame.ups = cpups
                frame.base = fpos
                frame.pc = 1
                frame.ret_sp = call_ret_sp
                frame.wanted = call_wanted
                frame.va = cva
                frame.env = cenv
                frame.cl = f
                frame.line = nil
                frame.callpc = pc
                cur = frame
                fi = fi + 1
                frames[fi] = cur
            end
            trace.cur = cur
            trace.fi = fi

            p = cp
            C = cp.code
            K = cp.consts
            U = cpups
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = cva
            pc = cp.entry or 1
            top = fpos + cmax - 1
            end
        else
            local sp = special_native[f]
            if not sp then
                last_native_fn = f
                if nres == 1 then
                    local r
                    if nargs == 1 then
                        r = f(S[fpos + 1])
                    elseif nargs == 2 then
                        r = f(S[fpos + 1], S[fpos + 2])
                    elseif nargs == 3 then
                        r = f(S[fpos + 1], S[fpos + 2], S[fpos + 3])
                    elseif nargs == 0 then
                        r = f()
                    else
                        r = f(unpack(S, fpos + 1, top))
                    end
                    top = ret_sp + 1
                    S[top] = r
                elseif nres == 0 then
                    if nargs == 1 then
                        f(S[fpos + 1])
                    elseif nargs == 2 then
                        f(S[fpos + 1], S[fpos + 2])
                    elseif nargs == 3 then
                        f(S[fpos + 1], S[fpos + 2], S[fpos + 3])
                    elseif nargs == 0 then
                        f()
                    else
                        f(unpack(S, fpos + 1, top))
                    end
                    top = ret_sp
                else
                    local rs
                    if nargs == 0 then
                        rs = pack(f())
                    elseif nargs == 1 then
                        rs = pack(f(S[fpos + 1]))
                    elseif nargs == 2 then
                        rs = pack(f(S[fpos + 1], S[fpos + 2]))
                    elseif nargs == 3 then
                        rs = pack(f(S[fpos + 1], S[fpos + 2], S[fpos + 3]))
                    else
                        rs = pack(f(unpack(S, fpos + 1, top)))
                    end
                    if limRet and rs.n > limRet then
                        error("too many return values", 0)
                    end
                    top = ret_sp
                    if nres < 0 then
                        for j = 1, rs.n do
                            S[ret_sp + j] = rs[j]
                        end
                        top = ret_sp + rs.n
                    else
                        for j = 1, nres do
                            S[ret_sp + j] = rs[j]
                        end
                        top = ret_sp + nres
                    end
                end
            elseif sp == 1 then
                local arg = (nargs == 0) and 1 or S[fpos + 1]
                local r = sandbox_getfenv(arg, e, frames, fi)
                top = ret_sp
                if nres ~= 0 then
                    top = top + 1
                    S[top] = r
                    for j = 2, nres do
                        top = top + 1
                        S[top] = nil
                    end
                end
            elseif sp == 2 then
                if nargs < 2 then
                    error("bad argument count to 'setfenv'", 0)
                end
                local r, new_e = sandbox_setfenv(S[fpos + 1], S[fpos + 2], frames, fi)
                if new_e then
                    e = new_e
                end
                top = ret_sp
                if nres ~= 0 then
                    top = top + 1
                    S[top] = r
                    for j = 2, nres do
                        top = top + 1
                        S[top] = nil
                    end
                end
            elseif sp == 3 then
                -- Reimplement `error(msg, level)` against interpreted
                -- frames so `level` selects the right sandbox location.
                last_native_fn = f
                local msg = S[fpos + 1]
                local level = S[fpos + 2]
                if type(msg) ~= "string" then
                    error(msg, 0)
                end
                if type(level) ~= "number" then
                    level = 1
                end
                if level == 0 then
                    error(LOCATION_MARK .. msg, 0)
                end
                local idx = fi - level + 1
                local fr = (idx >= 1) and frames[idx] or nil
                local fl = fr and (idx == fi and p.lines and p.lines[pc] or fr.line)
                if fl then
                    error(LOCATION_MARK ..
                        (fr.p.displayName or fr.p.sourceName or "<string>") .. ":" .. fl ..
                        ": " .. msg, 0)
                end
                error(LOCATION_MARK .. msg, 0)
            elseif (sp == 4 or sp == 5) and nargs >= 1 then
                -- Guest pcall/xpcall must not leak host paths, whether the
                -- target is interpreted or a native function that calls
                -- back into interpreted callbacks (sort/gsub comparators).
                local target = S[fpos + 1]
                local n_tr = #pool_tr
                local tr
                if n_tr > 0 then
                    tr = pool_tr[n_tr]
                    pool_tr[n_tr] = nil
                else
                    tr = {}
                end
                local rs = protected_call(sp == 5, target,
                    S[fpos + 2], tr, active_trace, S, fpos, top, e, frames, fi)
                if #pool_tr < 8 then
                    pool_tr[#pool_tr + 1] = tr
                end
                if rs.new_e then
                    e = rs.new_e
                end
                top = ret_sp
                if nres == 0 then
                    -- discard all results
                elseif nres == 1 then
                    top = ret_sp + 1
                    S[top] = rs[1]
                elseif nres < 0 then
                    for j = 1, rs.n do
                        S[ret_sp + j] = rs[j]
                    end
                    top = ret_sp + rs.n
                else
                    for j = 1, nres do
                        S[ret_sp + j] = rs[j]
                    end
                    top = ret_sp + nres
                end
            elseif sp == 6 and nargs >= 1 then
                -- `select` is variadic and stack-shaped: handling it
                -- here avoids a host call plus unpack() per use.
                local k = S[fpos + 1]
                local nv = nargs - 1
                if k == "#" then
                    if nres == 0 then
                        top = ret_sp
                    else
                        S[ret_sp + 1] = nv
                        for j = 2, nres do S[ret_sp + j] = nil end
                        top = (nres < 0) and (ret_sp + 1) or (ret_sp + nres)
                    end
                else
                    local idx
                    if type(k) == "number" then
                        local kk = (k < 0) and math.ceil(k) or math.floor(k)
                        if kk < 0 then idx = nv + kk + 1 else idx = kk end
                    else
                        last_native_fn = f
                        error("bad argument #1 to 'select' (number expected, got " ..
                            type(k) .. ")", 0)
                    end
                    if idx < 1 then
                        last_native_fn = f
                        error("bad argument #1 to 'select' (index out of range)", 0)
                    end
                    local count = nv - idx + 1
                    if count < 0 then count = 0 end
                    local first = fpos + 1 + idx
                    if nres == 0 then
                        top = ret_sp
                    elseif nres == 1 then
                        if count > 0 then S[ret_sp + 1] = S[first]
                        else S[ret_sp + 1] = nil end
                        top = ret_sp + 1
                    else
                        local want = nres
                        if nres < 0 then
                            want = count
                            if limRet and want > limRet then
                                error("too many return values", 0)
                            end
                        end
                        for j = 1, want do
                            if j <= count then S[ret_sp + j] = S[first + j - 1]
                            else S[ret_sp + j] = nil end
                        end
                        top = ret_sp + want
                    end
                end
            else
                last_native_fn = f
                f()
                top = ret_sp
            end
            if tail then
                local exprbase = base + maxreg + 1
                local n = top - ret_sp
                for j = 1, n do
                    S[exprbase + j - 1] = S[ret_sp + j]
                end
                top = exprbase + n - 1
            end
            -- Function and arguments left above the results
            -- are dead; clear them so they are not GC roots.
            if top < call_top then
                for j = top + 1, call_top do
                    S[j] = nil
                end
            end
            pc = pc + 4
        end
                    elseif op == 31 then
        local v = S[top]
        S[top] = nil
        top = top - 1
        if not v then
            pc = C[pc + 1]
        else
            pc = pc + 4
        end
                    elseif op == 32 then
        pc = C[pc + 1]
                    else
                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                    end
                else
                    if op < 52 then
                        if op < 44 then
                            if op < 40 then
                                if op < 39 then
                                    if op == 38 then
        local key = S[top]
        S[top] = nil
        top = top - 1
        local t = S[top]
        S[top] = t[key]
        pc = pc + 4
                                    elseif op == 37 then
        local t = S[top]
        S[top] = t[K[C[pc + 1]]]
        pc = pc + 4
                                    elseif op == 35 then
        local nres = C[pc + 1]
        local n = va and va.n or 0
        local varargCount = nres < 0 and n or nres
        if limRet and varargCount > limRet then
            error("too many return values", 0)
        end
        if limStack and top + varargCount > limStack then
            error("stack limit exceeded", 0)
        end
        if nres < 0 then
            for j = 1, n do
                top = top + 1
                S[top] = va[j]
            end
        else
            for j = 1, nres do
                top = top + 1
                if j <= n then
                    S[top] = va[j]
                else
                    S[top] = nil
                end
            end
        end
        pc = pc + 4
                                    elseif op == 36 then
        top = top + 1
        S[top] = {}
        pc = pc + 4
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                else
                                    if op == 39 then
        local val = S[top]
        S[top] = nil
        top = top - 1
        local t = S[base + C[pc + 1]]
        t[K[C[pc + 2]]] = val
        pc = pc + 4
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                end
                            else
                                if op == 40 then
        local val = S[top]
        S[top] = nil
        top = top - 1
        local t = S[base + C[pc + 1]]
        local key = S[base + C[pc + 2]]
        t[key] = val
        pc = pc + 4
                                elseif op == 41 then
        local t = S[top]
        S[top] = t[K[C[pc + 1]]]
        top = top + 1
        S[top] = t
        pc = pc + 4
                                elseif op == 42 then
        local val = S[top]
        S[top] = nil
        top = top - 1
        local t = S[base + C[pc + 1]]
        t[C[pc + 2]] = val
        pc = pc + 4
                                elseif op == 43 then
        local t = S[base + C[pc + 1]]
        local idx = C[pc + 2]
        local marker = S[base + C[pc + 3]]
        local n = top - marker
        for j = 1, n do
            t[idx + j - 1] = S[marker + j]
        end
        for j = marker + 1, top do
            S[j] = nil
        end
        top = marker
        pc = pc + 4
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            end
                        else
                            if op < 48 then
                                if op == 46 then
        local r = base + C[pc + 1]
        local idx = tonumber(S[r])
        local limit = tonumber(S[r + 1])
        local step = tonumber(S[r + 2])
        if not idx or not limit or not step then
            error("'for' values must be numbers", 0)
        end
        S[r] = idx
        S[r + 1] = limit
        S[r + 2] = step
        if step == 0 then
            error("'for' step is zero", 0)
        end
        if (step > 0 and idx > limit) or
           (step < 0 and idx < limit) then
            pc = C[pc + 2]
        else
            local ni
            if p.nbody_pc == pc then ni = p.nbody or nil
            else ni = AL.nbody_info(p, pc) end
            if ni then
                local ok, npc, nb = AL.nbody_run(ni, S, base, e,
                    instructionBudget, idx, step, limit, r,
                    base + ni.varreg, ni.exit)
                instructionBudget = nb
                if ok == true then
                    AL.nbody_hits = AL.nbody_hits + 1
                    pc = npc
                elseif ok == false then
                    pc = npc
                else
                    pc = pc + 4
                end
            else
                pc = pc + 4
            end
        end
                                elseif op == 44 then
        S[base + C[pc + 1]] = top - C[pc + 2]
        pc = pc + 4
                                elseif op == 45 then
        local n = C[pc + 1]
        for j = 1, n do
            S[top] = nil
            top = top - 1
        end
        pc = pc + 4
                                elseif op == 47 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            pc = C[pc + 2]
        else
            pc = pc + 4
        end
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            else
                                if op == 48 then
        local cp = p.protos[C[pc + 1]]
        local ud = cp.updesc
        local ups = { cp, e, false, true }
        for j = 1, #ud do
            local d = ud[j]
            if d.instack == 1 then
                ups[j + 4] = S[base + d.idx]
            else
                ups[j + 4] = U[d.idx + 4]
            end
        end
        top = top + 1
        S[top] = make_closure(cp, ups, e, false)
        pc = pc + 4
                                elseif op == 50 then
        -- `NOP` placeholders survive in functions with a
        -- generic `for` (the TFOR peephole matches them)
        -- and they cluster where several locals are
        -- declared. Walk a whole run in one dispatch.
        repeat pc = pc + 4 until C[pc] ~= 50
                                elseif op == 49 then
        S[base + C[pc + 1]] = S[top - C[pc + 2]]
        pc = pc + 4
                                elseif op == 51 then
        local v = S[top]
        S[top] = nil
        top = top - 1
        if v == nil then
            pc = C[pc + 1]
        else
            pc = pc + 4
        end
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            end
                        end
                    else
                        if op == 55 then
        S[base + C[pc + 1]] = K[C[pc + 2]]
        pc = pc + 8
                        elseif op == 52 then
        S[base + C[pc + 1]] = S[base + C[pc + 2]]
        pc = pc + 8
                        elseif op == 53 then
        S[base + C[pc + 1]] = S[base + C[pc + 2]]
        pc = pc + 12
                        elseif op == 54 then
        S[base + C[pc + 1]] =
            { v = S[base + C[pc + 2]] }
        pc = pc + 12
                        else
                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                        end
                    end
                end
            end
        else
            if op < 151 then
                if op < 109 then
                    if op < 93 then
                        if op < 89 then
                            if op < 73 then
                                if op < 60 then
                                    if op == 57 then
        local dest = base + C[pc + 1]
        local t = S[base + C[pc + 2]]
        S[dest] = t[K[C[pc + 3]]]
        pc = pc + 12
                                    elseif op == 58 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] + S[base + C[pc + 2]]
        pc = pc + 12
                                    elseif op == 59 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] + K[C[pc + 2]]
        pc = pc + 12
                                    elseif op == 56 then
        local dest = base + C[pc + 1]
        local t = S[base + C[pc + 2]]
        local k = S[base + C[pc + 3]]
        S[dest] = t[k]
        pc = pc + 16
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                else
                                    if op < 64 then
                                        if op == 63 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] * K[C[pc + 2]]
        pc = pc + 12
                                        elseif op == 60 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] - S[base + C[pc + 2]]
        pc = pc + 12
                                        elseif op == 61 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] - K[C[pc + 2]]
        pc = pc + 12
                                        elseif op == 62 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] * S[base + C[pc + 2]]
        pc = pc + 12
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    else
                                        if op < 68 then
                                            if op < 66 then
                                                if op == 64 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] / S[base + C[pc + 2]]
        pc = pc + 12
                                                elseif op == 65 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] / K[C[pc + 2]]
        pc = pc + 12
                                                else
                                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                end
                                            else
                                                if op == 66 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] % S[base + C[pc + 2]]
        pc = pc + 12
                                                elseif op == 67 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] % K[C[pc + 2]]
        pc = pc + 12
                                                else
                                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                end
                                            end
                                        else
                                            if op < 70 then
                                                if op == 68 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] ^ S[base + C[pc + 2]]
        pc = pc + 12
                                                elseif op == 69 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] ^ K[C[pc + 2]]
        pc = pc + 12
                                                else
                                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                end
                                            else
                                                if op == 70 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] == S[base + C[pc + 2]])
        pc = pc + 12
                                                elseif op == 71 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] == K[C[pc + 2]])
        pc = pc + 12
                                                elseif op == 72 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] ~= S[base + C[pc + 2]])
        pc = pc + 12
                                                else
                                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                end
                                            end
                                        end
                                    end
                                end
                            else
                                if op < 85 then
                                    if op < 77 then
                                        if op == 74 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] < S[base + C[pc + 2]])
        pc = pc + 12
                                        elseif op == 76 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] <= S[base + C[pc + 2]])
        pc = pc + 12
                                        elseif op == 75 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] < K[C[pc + 2]])
        pc = pc + 12
                                        elseif op == 73 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] ~= K[C[pc + 2]])
        pc = pc + 12
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    else
                                        if op < 81 then
                                            if op == 78 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] > S[base + C[pc + 2]])
        pc = pc + 12
                                            elseif op == 79 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] > K[C[pc + 2]])
        pc = pc + 12
                                            elseif op == 77 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] <= K[C[pc + 2]])
        pc = pc + 12
                                            elseif op == 80 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] >= S[base + C[pc + 2]])
        pc = pc + 12
                                            else
                                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                            end
                                        else
                                            if op == 82 then
        S[top] = (S[top] == K[C[pc + 1]])
        pc = pc + 8
                                            elseif op == 83 then
        S[top] = (S[top] ~= K[C[pc + 1]])
        pc = pc + 8
                                            elseif op == 84 then
        S[top] = (S[top] < K[C[pc + 1]])
        pc = pc + 8
                                            elseif op == 81 then
        top = top + 1
        S[top] = (S[base + C[pc + 1]] >= K[C[pc + 2]])
        pc = pc + 12
                                            else
                                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                            end
                                        end
                                    end
                                else
                                    if op == 88 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]]
        top = top + 1
        S[top] = t[k]
        pc = pc + 12
                                    elseif op == 87 then
        S[top] = (S[top] >= K[C[pc + 1]])
        pc = pc + 8
                                    elseif op == 86 then
        S[top] = (S[top] > K[C[pc + 1]])
        pc = pc + 8
                                    elseif op == 85 then
        S[top] = (S[top] <= K[C[pc + 1]])
        pc = pc + 8
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                end
                            end
                        else
                            if op == 90 then
        local t = S[base + C[pc + 1]]
        top = top + 1
        S[top] = t[K[C[pc + 2]]]
        pc = pc + 8
                            elseif op == 89 then
        local t = S[base + C[pc + 1]]
        top = top + 1
        S[top] = t[K[C[pc + 2]]]
        pc = pc + 12
                            elseif op == 91 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]]
        t[k] = S[base + C[pc + 3]]
        pc = pc + 24
                            elseif op == 92 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]]
        t[k] = K[C[pc + 3]]
        pc = pc + 24
                            else
                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                            end
                        end
                    else
                        if op < 97 then
                            if op == 96 then
        -- Push a known callee and record the
        -- call register, replacing
        -- GETLOCAL/GETUPVAL/GETGLOBAL + MARK.
        local kind = C[pc + 1]
        local f
        if kind == 1 then
            f = S[base + C[pc + 2]]
        elseif kind == 2 then
            f = U[C[pc + 2] + 4].v
        else
            f = e[K[C[pc + 2]]]
        end
        top = top + 1
        S[top] = f
        S[base + C[pc + 3]] = top
        pc = pc + 8
                            elseif op == 95 then
        -- `select(k, ...)`: answer from the
        -- vararg table instead of expanding
        -- every argument onto the stack.
        local f = e[K[C[pc + 1]]]
        local kd = C[pc + 2]
        local k = (kd > 0) and S[base + kd] or K[-kd]
        local nres = C[pc + 3]
        local nv = va and va.n or 0
        if select and f == select then
            if k == "#" then
                if nres ~= 0 then
                    top = top + 1
                    S[top] = nv
                    for j = 2, nres do
                        top = top + 1
                        S[top] = nil
                    end
                end
            else
                local idx
                if type(k) == "number" then
                    local kk = (k < 0) and math.ceil(k) or math.floor(k)
                    if kk < 0 then idx = nv + kk + 1 else idx = kk end
                else
                    last_native_fn = f
                    error("bad argument #1 to 'select' (number expected, got " ..
                        type(k) .. ")", 0)
                end
                if idx < 1 then
                    last_native_fn = f
                    error("bad argument #1 to 'select' (index out of range)", 0)
                end
                if nres ~= 0 then
                    local count = nv - idx + 1
                    if count < 0 then count = 0 end
                    local want = nres
                    if nres < 0 then want = count end
                    for j = 1, want do
                        top = top + 1
                        if j <= count then
                            S[top] = va[idx + j - 1]
                        else
                            S[top] = nil
                        end
                    end
                end
            end
            pc = pc + 20
        else
            -- Not the host `select`: rebuild the
            -- original MARK/VARARG/CALLD stack.
            top = top + 1
            S[top] = f
            S[base + C[pc + 5]] = top
            top = top + 1
            S[top] = k
            for j = 1, nv do
                top = top + 1
                S[top] = va[j]
            end
            pc = pc + 16
        end
                            elseif op == 93 then
        local t = S[base + C[pc + 1]]
        t[K[C[pc + 2]]] = S[base + C[pc + 3]]
        pc = pc + 16
                            elseif op == 94 then
        local t = S[base + C[pc + 1]]
        t[K[C[pc + 2]]] = K[C[pc + 3]]
        pc = pc + 16
                            else
                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                            end
                        else
                            if op < 105 then
                                if op < 101 then
                                    if op == 97 then
        -- dest = src * k1 + k2 (float update).
        local src = base + C[pc + 2]
        S[base + C[pc + 1]] =
            S[src] * K[C[pc + 3]] + K[C[pc + 4]]
        pc = pc + 24
                                    elseif op == 98 then
        -- `t1[k1] <cmp> t2[k2]`, branch form.
        local a = S[base + C[pc + 1]]
        local b = S[base + C[pc + 4]]
        local va = a[K[C[pc + 2]]]
        local vb = b[K[C[pc + 5]]]
        local cop = C[pc + 6]
        local v
        if cop == 25 then if type(va) == "number" and type(vb) == "number" then v = va < vb else v = compare_op(25, va, vb) end
        elseif cop == 26 then if type(va) == "number" and type(vb) == "number" then v = va <= vb else v = compare_op(26, va, vb) end
        elseif cop == 27 then if type(va) == "number" and type(vb) == "number" then v = va > vb else v = compare_op(27, va, vb) end
        elseif cop == 28 then if type(va) == "number" and type(vb) == "number" then v = va >= vb else v = compare_op(28, va, vb) end
        elseif cop == 23 then v = va == vb
        else v = va ~= vb end
        if not v then
            pc = C[pc + 3]
        else
            pc = pc + 24
        end
                                    elseif op == 99 then
        -- `t1[k1] <cmp> t2[k2]`, value form.
        local a = S[base + C[pc + 1]]
        local b = S[base + C[pc + 4]]
        local va = a[K[C[pc + 2]]]
        local vb = b[K[C[pc + 5]]]
        local cop = C[pc + 6]
        local v
        if cop == 25 then if type(va) == "number" and type(vb) == "number" then v = va < vb else v = compare_op(25, va, vb) end
        elseif cop == 26 then if type(va) == "number" and type(vb) == "number" then v = va <= vb else v = compare_op(26, va, vb) end
        elseif cop == 27 then if type(va) == "number" and type(vb) == "number" then v = va > vb else v = compare_op(27, va, vb) end
        elseif cop == 28 then if type(va) == "number" and type(vb) == "number" then v = va >= vb else v = compare_op(28, va, vb) end
        elseif cop == 23 then v = va == vb
        else v = va ~= vb end
        top = top + 1
        S[top] = v
        pc = pc + 20
                                    elseif op == 100 then
        -- `t[k] = (t[k] or k0) + k1`
        local t = S[base + C[pc + 1]]
        S[base + C[pc + 3]] =
            S[base + C[pc + 2]]
        S[base + C[pc + 4]] = t
        local tt = S[base + C[pc + 4]]
        local kk = S[base + C[pc + 3]]
        local old = tt[kk]
        if not old then old = K[C[pc + 5]] end
        tt[kk] = old + K[C[pc + 6]]
        pc = pc + 48
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                else
                                    if op == 102 then
        if not S[base + C[pc + 1]] then
            pc = C[pc + 2]
        else
            pc = pc + 8
        end
                                    elseif op == 104 then
        -- `a:m(...)`: push the method and the
        -- receiver, then record the call slot.
        local t = S[base + C[pc + 1]]
        top = top + 1
        S[top] = t[K[C[pc + 2]]]
        top = top + 1
        S[top] = t
        S[base + C[pc + 3]] = top - 1
        pc = pc + 12
                                    elseif op == 103 then
        if S[base + C[pc + 1]] == nil then
            pc = C[pc + 2]
        else
            pc = pc + (C[pc + 3] > 0 and C[pc + 3] or 8)
        end
                                    elseif op == 101 then
        -- `t[k] or k0`, staged for a store
        local t = S[base + C[pc + 1]]
        S[base + C[pc + 3]] =
            S[base + C[pc + 2]]
        S[base + C[pc + 4]] = t
        local tt = S[base + C[pc + 1]]
        local kk = S[base + C[pc + 2]]
        local v = tt[kk]
        if not v then v = K[C[pc + 5]] end
        top = top + 1
        S[top] = v
        pc = pc + 36
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                end
                            else
                                if op == 106 then
        -- `self.f = self.f <op> x`
        local t = S[base + C[pc + 1]]
        local k = K[C[pc + 2]]
        local v = t[k]
        local od = C[pc + 3]
        local y = (od > 0) and S[base + od]
                    or K[-od]
        local kind = C[pc + 4]
        if kind == 13 then v = v + y
        elseif kind == 14 then v = v - y
        elseif kind == 15 then v = v * y
        elseif kind == 16 then v = v / y
        elseif kind == 17 then v = v % y
        elseif kind == 18 then v = v ^ y
        else v = v .. y end
        t[k] = v
        pc = pc + 28
                                elseif op == 105 then
        -- `t[k](...)`: push t[k] and record the
        -- call slot. B is +reg or -constant.
        local t = S[base + C[pc + 1]]
        local kd = C[pc + 2]
        local k = (kd > 0) and S[base + kd]
                     or K[-kd]
        top = top + 1
        S[top] = t[k]
        S[base + C[pc + 3]] = top
        pc = pc + 16
                                elseif op == 107 then
        -- `u = u <op> k` for an upvalue
        local u = U[C[pc + 1] + 4]
        local v = u.v
        local kind = C[pc + 4]
        if kind == 13 then v = v + K[C[pc + 2]]
        elseif kind == 14 then v = v - K[C[pc + 2]]
        elseif kind == 15 then v = v * K[C[pc + 2]]
        elseif kind == 16 then v = v / K[C[pc + 2]]
        elseif kind == 17 then v = v % K[C[pc + 2]]
        elseif kind == 18 then v = v ^ K[C[pc + 2]]
        else v = v .. K[C[pc + 2]] end
        u.v = v
        pc = pc + 16
                                elseif op == 108 then
        -- `t[k] <cmp> r`, branch form
        local t = S[base + C[pc + 1]]
        local a = t[K[C[pc + 2]]]
        local od = C[pc + 4]
        local b = (od > 0) and S[base + od]
                    or K[-od]
        local cop = C[pc + 5]
        local v
        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
        elseif cop == 23 then v = a == b
        else v = a ~= b end
        if not v then
            pc = C[pc + 3]
        else
            pc = pc + 20
        end
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            end
                        end
                    end
                else
                    if op < 113 then
                        if op == 110 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            -- Loops whose body matched none of the shape runners set this
            -- flag once, so the plain iteration does not pay the four
            -- per-shape cache checks again.
            if p.fast == nil then p.fast = {} end
            if p.fast[pc] == 0 then
                S[r] = idx
                S[base + C[pc + 2]] = idx
                pc = C[pc + 3]
            else
            local ci
            if p.chain_pc == pc then ci = p.chain or nil
            else ci = AL.chain_info(p, pc) end
            if ci and not ci.dead then
                local ok, npc, nb = AL.chain_run(ci, S, base, r,
                    base + C[pc + 2], idx, step, limit, instructionBudget,
                    trace, pc, e, K)
                instructionBudget = nb
                AL.chain_hits = AL.chain_hits + 1
                pc = npc
            else
            local bi
            if p.branchy_pc == pc then
                bi = p.branchy or nil
            else
                bi = branchy_parity_info(p, pc)
            end
            if bi then
                local accreg = base + bi.acc
                local varreg = base + C[pc + 2]
                local acc = S[accreg]
                if type(acc) == "number" and
                   (accreg < r or accreg > r + 2) and
                   (varreg < r or varreg > r + 2) and
                   accreg ~= varreg then
                    numeric_fast_hits = numeric_fast_hits + 1
                    trace[1] = bi.b
                    local j = idx
                    local last = idx - step
                    local mk, mc = bi.mk, bi.mc
                    local op1, op2 = bi.op1, bi.op2
                    if step > 0 then
                        while j <= limit do
                            if instructionBudget then
                                instructionBudget = instructionBudget - 1
                                if instructionBudget <= 0 then
                                    error("instruction limit exceeded", 0)
                                end
                            end
                            if j % mk == mc then
                                if op1 == 13 then acc = acc + j
                                elseif op1 == 14 then acc = acc - j
                                elseif op1 == 15 then acc = acc * j
                                elseif op1 == 16 then acc = acc / j
                                elseif op1 == 17 then acc = acc % j
                                else acc = acc ^ j end
                            else
                                if op2 == 13 then acc = acc + j
                                elseif op2 == 14 then acc = acc - j
                                elseif op2 == 15 then acc = acc * j
                                elseif op2 == 16 then acc = acc / j
                                elseif op2 == 17 then acc = acc % j
                                else acc = acc ^ j end
                            end
                            S[varreg] = j
                            last = j
                            j = j + step
                        end
                    else
                        while j >= limit do
                            if instructionBudget then
                                instructionBudget = instructionBudget - 1
                                if instructionBudget <= 0 then
                                    error("instruction limit exceeded", 0)
                                end
                            end
                            if j % mk == mc then
                                if op1 == 13 then acc = acc + j
                                elseif op1 == 14 then acc = acc - j
                                elseif op1 == 15 then acc = acc * j
                                elseif op1 == 16 then acc = acc / j
                                elseif op1 == 17 then acc = acc % j
                                else acc = acc ^ j end
                            else
                                if op2 == 13 then acc = acc + j
                                elseif op2 == 14 then acc = acc - j
                                elseif op2 == 15 then acc = acc * j
                                elseif op2 == 16 then acc = acc / j
                                elseif op2 == 17 then acc = acc % j
                                else acc = acc ^ j end
                            end
                            S[varreg] = j
                            last = j
                            j = j + step
                        end
                    end
                    S[accreg] = acc
                    S[r] = last
                    pc = pc + 4
                else
                    S[r] = idx
                    S[varreg] = idx
                    trace[1] = bi.b
                    pc = bi.b
                end
            else
                local si
                if p.store_pc == pc then
                    si = p.store or nil
                else
                    si = branchy_store_info(p, pc)
                end
                if si then
                    local ok, npc, nbudget = run_branchy_store(si, S,
                        base, r, base + C[pc + 2], idx, step, limit,
                        instructionBudget, trace, pc)
                    instructionBudget = nbudget
                    if ok then
                        store_loop_hits = store_loop_hits + 1
                    end
                    pc = npc
                else
                    local ei
                    if p.expr_pc == pc then
                        ei = p.expr or nil
                    else
                        ei = branchy_expr_info(p, pc)
                    end
                    if ei then
                        local ok, npc2, nbudget2 = run_branchy_expr(ei, S,
                            base, r, base + C[pc + 2], idx, step, limit,
                            instructionBudget, trace, pc)
                        instructionBudget = nbudget2
                        if ok then
                            expr_loop_hits = expr_loop_hits + 1
                        end
                        pc = npc2
                    else
                        local ni
                        if p.nested_pc == pc then
                            ni = p.nested or nil
                        else
                            ni = nested_loop_info(p, pc)
                        end
                        if ni then
                            local ok, npc3, nbudget3 = run_nested_loop(
                                ni, S, base, r, base + C[pc + 2], idx,
                                step, limit, instructionBudget, trace, pc)
                            instructionBudget = nbudget3
                            if ok then
                                nested_loop_hits = nested_loop_hits + 1
                            end
                            pc = npc3
                        else
                            local hi2
                            if p.hoist_pc == pc then hi2 = p.hoist or nil
                            else hi2 = AL.hoist_info(p, pc) end
                            if hi2 then
                                local ok, npc, nb = AL.hoist_run(hi2, S, base,
                                    U, K, e, instructionBudget, idx, step,
                                    limit, r, base + C[pc + 2], pc + 4)
                                instructionBudget = nb
                                if ok then
                                    AL.hoist_hits = AL.hoist_hits + 1
                                    pc = npc
                                else
                                    p.fast[pc] = 0
                                    S[r] = idx
                                    S[base + C[pc + 2]] = idx
                                    pc = C[pc + 3]
                                end
                            else
                            local si2
                            if p.scall_pc == pc then si2 = p.scall or nil
                            else si2 = AL.scall_info(p, pc) end
                            if si2 then
                                local ok, npc, nb, nfn = AL.scall_run(si2, S,
                                    base, e, instructionBudget, idx, step,
                                    limit, r, base + C[pc + 2], pc + 4)
                                instructionBudget = nb
                                if ok then
                                    if nfn then last_native_fn = nfn end
                                    AL.scall_hits = AL.scall_hits + 1
                                    pc = npc
                                else
                                    p.fast[pc] = 0
                                    S[r] = idx
                                    S[base + C[pc + 2]] = idx
                                    pc = C[pc + 3]
                                end
                            else
                            local mi
                            if p.cm_pc == pc then mi = p.cm or nil
                            else mi = AL.cm_info(p, pc) end
                            if mi then
                                local ok, npc, nb = AL.cm_run(mi, S, base,
                                    instructionBudget, idx, step, limit,
                                    r, base + C[pc + 2], e, pc + 4)
                                instructionBudget = nb
                                if ok then
                                    AL.cmethod_hits = AL.cmethod_hits + 1
                                    pc = npc
                                else
                                    p.fast[pc] = 0
                                    S[r] = idx
                                    S[base + C[pc + 2]] = idx
                                    pc = C[pc + 3]
                                end
                            else
                                p.fast[pc] = 0
                                S[r] = idx
                                S[base + C[pc + 2]] = idx
                                pc = C[pc + 3]
                            end
                            end
                            end
                        end
                    end
                end
            end
            end
            end
        else
            pc = pc + 4
        end
                        elseif op == 112 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            local ci
            if p.chain_pc == pc then ci = p.chain or nil
            else ci = AL.chain_info(p, pc) end
            if ci and not ci.dead then
                local ok, npc, nb = AL.chain_run(ci, S, base, r,
                    base + C[pc + 2], idx, step, limit, instructionBudget,
                    trace, pc, e, K)
                instructionBudget = nb
                AL.chain_hits = AL.chain_hits + 1
                pc = npc
            else
            local var = base + C[pc + 2]
            local b = C[pc + 3]
            local a = base + C[b + 1]
            local b2 = base + C[b + 2]
            local nxt = b + 16
            -- The fused body is the whole loop body only when it is directly
            -- before this FORLOOP. For numeric, non-control registers the
            -- remaining iterations are pure arithmetic and can run in one
            -- host loop instead of one dispatch per iteration.
            if nxt == pc and
               (a < r or a > r + 2) and (b2 < r or b2 > r + 2) and
               type(S[a]) == "number" and type(S[b2]) == "number" then
                trace[1] = b
                local j = idx
                local last = idx - step
                if step > 0 then
                    while j <= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        S[var] = j
                        S[a] = S[a] + S[b2]
                        last = j
                        j = j + step
                    end
                else
                    while j >= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        S[var] = j
                        S[a] = S[a] + S[b2]
                        last = j
                        j = j + step
                    end
                end
                S[r] = last
                pc = pc + 4
            else
                S[r] = idx
                S[var] = idx
                trace[1] = b
                S[a] = S[a] + S[b2]
                if nxt ~= pc then pc = nxt end
            end
            end
        else
            pc = pc + 4
        end
                        elseif op == 109 then
        -- `for ... do acc = (acc + i * k) % m end`: the body is one fused
        -- ASSIGN_MOD_ADD_MUL_RK immediately before this loop, so the remaining
        -- iterations can run in one host loop.
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            local var = base + C[pc + 2]
            local b = C[pc + 3]
            local a = base + C[b + 1]
            local src = base + C[b + 2]
            local mod = K[C[b + 3]]
            local mul = K[C[b + 4]]
            if (a < r or a > r + 2) and (src < r or src > r + 2) and
               type(S[a]) == "number" and type(S[src]) == "number" and
               type(mod) == "number" and type(mul) == "number" then
                trace[1] = b
                local j = idx
                local last = idx - step
                if step > 0 then
                    while j <= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        S[var] = j
                        S[a] = (S[a] + S[src] * mul) % mod
                        last = j
                        j = j + step
                    end
                else
                    while j >= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        S[var] = j
                        S[a] = (S[a] + S[src] * mul) % mod
                        last = j
                        j = j + step
                    end
                end
                S[r] = last
                pc = pc + 4
            else
                S[r] = idx
                S[var] = idx
                pc = b
            end
        else
            pc = pc + 4
        end
                        elseif op == 111 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = { v = idx }
            pc = C[pc + 3]
        else
            pc = pc + 4
        end
                        else
                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                        end
                    else
                        if op < 124 then
                            if op < 120 then
                                if op < 116 then
                                    if op == 115 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            local ci
            if p.chain_pc == pc then ci = p.chain or nil
            else ci = AL.chain_info(p, pc) end
            if ci and not ci.dead then
                local ok, npc, nb = AL.chain_run(ci, S, base, r,
                    base + C[pc + 2], idx, step, limit, instructionBudget,
                    trace, pc, e, K)
                instructionBudget = nb
                AL.chain_hits = AL.chain_hits + 1
                pc = npc
            else
            local var = base + C[pc + 2]
            local b = C[pc + 3]
            local bt = base + C[b + 1]
            local kr = base + C[b + 2]
            local vr = base + C[b + 3]
            local nxt = b + 24
            if nxt == pc and bt ~= var and
               (bt < r or bt > r + 2) and (kr < r or kr > r + 2) and
               (vr < r or vr > r + 2) and type(S[bt]) == "table" then
                trace[1] = b
                local j = idx
                local last = idx - step
                if step > 0 then
                    while j <= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        S[var] = j
                        local t = S[bt]
                        t[S[kr]] = S[vr]
                        last = j
                        j = j + step
                    end
                else
                    while j >= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        S[var] = j
                        local t = S[bt]
                        t[S[kr]] = S[vr]
                        last = j
                        j = j + step
                    end
                end
                S[r] = last
                pc = pc + 4
            else
                S[r] = idx
                S[var] = idx
                trace[1] = b
                local t = S[bt]
                t[S[kr]] = S[vr]
                if nxt ~= pc then pc = nxt end
            end
            end
        else
            pc = pc + 4
        end
                                    elseif op == 114 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            local var = base + C[pc + 2]
            local b = C[pc + 3]
            local a = base + C[b + 1]
            local bt = base + C[b + 2]
            local kr = base + C[b + 3]
            local nxt = b + 24
            if nxt == pc and bt ~= var and
               (a < r or a > r + 2) and (bt < r or bt > r + 2) and
               (kr < r or kr > r + 2) and
               type(S[a]) == "number" and type(S[bt]) == "table" then
                trace[1] = b
                local j = idx
                local last = idx - step
                if kr == var then
                    -- `acc = acc + t[i]`: the accumulator and the table are
                    -- loop invariant, so both live in locals.
                    local acc = S[a]
                    local tt = S[bt]
                    if step > 0 then
                        while j <= limit do
                            if instructionBudget then
                                instructionBudget = instructionBudget - 1
                                if instructionBudget <= 0 then
                                    error("instruction limit exceeded", 0)
                                end
                            end
                            acc = acc + tt[j]
                            last = j
                            j = j + step
                        end
                    else
                        while j >= limit do
                            if instructionBudget then
                                instructionBudget = instructionBudget - 1
                                if instructionBudget <= 0 then
                                    error("instruction limit exceeded", 0)
                                end
                            end
                            acc = acc + tt[j]
                            last = j
                            j = j + step
                        end
                    end
                    S[a] = acc
                    S[var] = last
                elseif step > 0 then
                    while j <= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        S[var] = j
                        local t = S[bt]
                        S[a] = S[a] + t[S[kr]]
                        last = j
                        j = j + step
                    end
                else
                    while j >= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        S[var] = j
                        local t = S[bt]
                        S[a] = S[a] + t[S[kr]]
                        last = j
                        j = j + step
                    end
                end
                S[r] = last
                pc = pc + 4
            else
                S[r] = idx
                S[var] = idx
                trace[1] = b
                local t = S[bt]
                local k = S[kr]
                S[a] = S[a] + t[k]
                if nxt ~= pc then pc = nxt end
            end
        else
            pc = pc + 4
        end
                                    elseif op == 113 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            local ci
            if p.chain_pc == pc then ci = p.chain or nil
            else ci = AL.chain_info(p, pc) end
            if ci and not ci.dead then
                local ok, npc, nb = AL.chain_run(ci, S, base, r,
                    base + C[pc + 2], idx, step, limit, instructionBudget,
                    trace, pc, e, K)
                instructionBudget = nb
                AL.chain_hits = AL.chain_hits + 1
                pc = npc
            else
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local a = base + C[b + 1]
            S[a] = S[a] + K[C[b + 2]]
            local nxt = b + 16
            if nxt ~= pc then pc = nxt end
            end
        else
            pc = pc + 4
        end
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                else
                                    if op == 119 then
        local v = S[base + C[pc + 1]] % K[C[pc + 2]]
        if v == K[C[pc + 3]] then
            pc = pc + 24
        else
            pc = C[pc + 14]
        end
                                    elseif op == 118 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local a = base + C[b + 1]
            S[a] = S[a] - K[C[b + 2]]
            local nxt = b + 16
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + 4
        end
                                    elseif op == 117 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local a = base + C[b + 1]
            local b2 = base + C[b + 2]
            S[a] = S[a] - S[b2]
            local nxt = b + 16
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + 4
        end
                                    elseif op == 116 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local t = S[base + C[b + 1]]
            local k = S[base + C[b + 2]]
            t[k] = K[C[b + 3]]
            local nxt = b + 24
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + 4
        end
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                end
                            else
                                if op == 122 then
        local kind = C[pc + 1]
        local ref = C[pc + 2]
        local nargs = C[pc + 3]
        local nres = C[pc + 4]
        local f
        if kind == 1 then f = S[base + ref]
        elseif kind == 2 then f = U[ref + 4].v
        else f = e[K[ref]] end
        local d1, d2, d3, d4 = C[pc + 5], C[pc + 6], C[pc + 7], C[pc + 8]
        local a1 = d1 > 0 and S[base + d1] or K[-d1]
        local a2 = d2 > 0 and S[base + d2] or K[-d2]
        local a3 = d3 > 0 and S[base + d3] or K[-d3]
        local a4 = d4 > 0 and S[base + d4] or K[-d4]
        local a5
        if nargs == 5 then
            local d5 = C[pc + 12]
            a5 = d5 > 0 and S[base + d5] or K[-d5]
        end
        local argop = C[pc + 9]
        if argop ~= 0 then
            local ld, rd = C[pc + 10], C[pc + 11]
            local x = ld > 0 and S[base + ld] or K[-ld]
            local y = rd > 0 and S[base + rd] or K[-rd]
            local v
            if argop == 13 then v = x + y
            elseif argop == 14 then v = x - y
            elseif argop == 15 then v = x * y
            elseif argop == 16 then v = x / y
            elseif argop == 17 then v = x % y
            elseif argop == 18 then v = x ^ y
            else v = x .. y end
            if nargs == 3 then a3 = v elseif nargs == 4 then a4 = v else a5 = v end
        end
        local adv = C[pc + 13]
        if limArgs and nargs > limArgs then
            error("too many arguments", 0)
        end
        if limStack and top + nargs + 1 > limStack then
            error("stack limit exceeded", 0)
        end
        local fci = closure_info[f]
        local t2_done = false
        local cpf = fci and fci[1]
        if cpf and nargs == 3 and nres == 0 and cpf ~= p then
            local q = cpf.qsort
            if q == nil then
                q = AL.qsort_info(cpf)
                cpf.qsort = q or false
            end
            if q then
                local ok, nb = AL.qsort_try(q, fci, f, a1, a2, a3, limDepth,
                    instructionBudget, fi, e)
                if ok then
                    instructionBudget = nb
                    pc = pc + adv
                    t2_done = true
                end
            end
        end
        local cret
        if cpf and not cpf.no_fast and not t2_done then
            cret = cpf.crets
            if cret == nil then cret = const_return_info(cpf) end
        end
        if cret and nres <= 1 then
            if instructionBudget then
                instructionBudget = instructionBudget - cret.cost
                if instructionBudget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            local vals, cnt = cret.vals, cret.n
            if limRet and cnt > limRet then
                error("too many return values", 0)
            end
            top = top + nres
            if nres >= 1 then S[top] = vals[1] end
            pc = pc + adv
            t2_done = true
        end
        -- Vararg fold for a 3-5 argument fused call: `sum(...)` answered
        -- from the argument registers, no frame or vararg table.
        if not t2_done and fci and (nres == 0 or nres == 1) then
            local cpv = fci[1]
            local vsc = cpv.vararg_sum
            if vsc == nil then vsc = AL.vararg_sum_info(cpv) or false end
            if vsc and nargs <= 5 then
                local cenv = fci[2]
                if fci[3] and getfenv then cenv = getfenv(f) end
                if type(cenv) == "table" and cenv == e and
                   cenv.select == select then
                    local total, ok = 0, true
                    if nargs == 5 then
                        if type(a1) ~= "number" or type(a2) ~= "number" or
                           type(a3) ~= "number" or type(a4) ~= "number" or
                           type(a5) ~= "number" then
                            ok = false
                        else
                            total = a1 + a2 + a3 + a4 + a5
                        end
                    elseif nargs == 4 then
                        if type(a1) ~= "number" or type(a2) ~= "number" or
                           type(a3) ~= "number" or type(a4) ~= "number" then
                            ok = false
                        else
                            total = a1 + a2 + a3 + a4
                        end
                    elseif nargs == 3 then
                        if type(a1) ~= "number" or type(a2) ~= "number" or
                           type(a3) ~= "number" then
                            ok = false
                        else
                            total = a1 + a2 + a3
                        end
                    elseif nargs == 2 then
                        if type(a1) ~= "number" or type(a2) ~= "number" then
                            ok = false
                        else
                            total = a1 + a2
                        end
                    elseif nargs == 1 then
                        if type(a1) ~= "number" then
                            ok = false
                        else
                            total = a1
                        end
                    else
                        local vals = { a1, a2, a3, a4, a5 }
                        for j = 1, nargs do
                            local v = vals[j]
                            if type(v) ~= "number" then
                                ok = false
                                break
                            end
                            total = total + v
                        end
                    end
                    if ok then
                        if instructionBudget then
                            instructionBudget = instructionBudget -
                                (12 + nargs * 12)
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        top = top + nres
                        if nres == 1 then S[top] = total end
                        AL.vararg_fold_hits = AL.vararg_fold_hits + 1
                        pc = pc + adv
                        t2_done = true
                    end
                end
            end
        end
        if not t2_done and fci and nres <= 2 and
           fci[1].raw_call ~= false and fci[1].numparams <= 2 then
            local ok, ntop, nbudget = try_raw_call(fci[1], fci, nres, S,
                top + 1, top, a1, a2, limDepth, fi,
                instructionBudget, limRet)
            if ok then
                top = ntop
                instructionBudget = nbudget
                pc = pc + adv
                t2_done = true
            end
        end
        if not t2_done and (tier2_enabled or tier2_auto) and fci and
           fci[1].tier2 ~= false then
            local ok, r1, r2, r3, r4, used = tier2_try(fci[1], fci, nargs, nres,
                a1, a2, a3, a4, a5, nil, nil, nil, instructionBudget)
            if ok then
                if instructionBudget then
                    instructionBudget = instructionBudget - (used or 0)
                end
                if nres == 1 then
                    top = top + 1
                    S[top] = r1
                elseif nres == 2 then
                    top = top + 2
                    S[top - 1] = r1
                    S[top] = r2
                end
                pc = pc + adv
                t2_done = true
            end
        end
        if not t2_done then
        if fci and fci[1].isvararg and (not limDepth or fi < limDepth) then
            -- Direct vararg frame: pass the extra arguments as the callee's
            -- vararg table instead of rebuilding the caller stack and
            -- falling through to CALLD.
            local cp = fci[1]
            local np = cp.numparams
            local fpos = top + 1
            local cmax = cp.maxreg
            local nv = nargs - np
            if nv < 0 then nv = 0 end
            local cva
            if nv > 0 then
                cva = { n = nv }
                for j = 1, nv do
                    local k = np + j
                    local v
                    if k == 1 then v = a1
                    elseif k == 2 then v = a2
                    elseif k == 3 then v = a3
                    elseif k == 4 then v = a4
                    else v = a5 end
                    cva[j] = v
                end
            end
            for j = 1, np do
                local v
                if j == 1 then v = a1
                elseif j == 2 then v = a2
                elseif j == 3 then v = a3
                elseif j == 4 then v = a4
                else v = a5 end
                S[fpos + j - 1] = v
            end
            for j = np + 1, cmax do S[fpos + j - 1] = nil end
            if cp.vararg_arg then
                S[fpos + cp.vararg_arg - 1] = cva or { n = 0 }
            end
            if limStack and fpos + cmax - 1 > limStack then
                error("stack limit exceeded", 0)
            end
            cur.pc = pc + adv
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = cva
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = cva
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = a1
            S[fpos + 1] = a2
            S[fpos + 2] = a3
            if nargs >= 4 then S[fpos + 3] = a4 end
            if nargs == 5 then S[fpos + 4] = a5 end
            local cmax = cp.maxreg
            for j = cp.numparams + 1, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + adv
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif not fci and not special_native[f] and type(f) == "function" and
               (nres == 0 or nres == 1) then
            last_native_fn = f
            local r
            if nargs == 3 then r = f(a1, a2, a3)
            elseif nargs == 4 then r = f(a1, a2, a3, a4)
            else r = f(a1, a2, a3, a4, a5) end
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + adv
        else
            local calloff = C[pc + 14]
            local fpos = top + 1
            S[fpos] = f
            S[fpos + 1] = a1
            S[fpos + 2] = a2
            S[fpos + 3] = a3
            local nt = fpos + 3
            if nargs >= 4 then S[nt + 1] = a4; nt = nt + 1 end
            if nargs == 5 then S[nt + 1] = a5; nt = nt + 1 end
            S[base + C[pc + calloff + 1]] = fpos
            top = nt
            pc = pc + calloff
        end
        end
                                elseif op == 121 then
        local kind = C[pc + 1]
        local oi = C[pc + 2]
        local obj
        if kind == 1 then obj = S[base + oi] else obj = U[oi + 4].v end
        local f = obj[K[C[pc + 3]]]
        local arg = S[base + C[pc + 4]]
        local nres = C[pc + 8]
        local fci = closure_info[f]
        if fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = obj
            S[fpos + 1] = arg
            local cmax = cp.maxreg
            for j = 3, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 20
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        else
            last_native_fn = f
            local r = f(obj, arg)
            if nres == 1 then
                top = top + 1
                S[top] = r
            end
            pc = pc + 20
        end
                                elseif op == 123 then
        local kind = C[pc + 1]
        local oi = C[pc + 2]
        local obj
        if kind == 1 then obj = S[base + oi] else obj = U[oi + 4].v end
        local f = obj[K[C[pc + 3]]]
        local a1 = S[base + C[pc + 4]]
        local a2 = S[base + C[pc + 8]]
        local nres = C[pc + 12]
        if limArgs and 3 > limArgs then
            error("too many arguments", 0)
        end
        if limStack and top + 4 > limStack then
            error("stack limit exceeded", 0)
        end
        local fci = closure_info[f]
        if fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = obj
            S[fpos + 1] = a1
            S[fpos + 2] = a2
            local cmax = cp.maxreg
            for j = cp.numparams + 1, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 24
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif not fci and not special_native[f] and type(f) == "function" and
               (nres == 0 or nres == 1) then
            last_native_fn = f
            local r = f(obj, a1, a2)
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + 24
        else
            local fpos = top + 1
            S[fpos] = f
            S[fpos + 1] = obj
            S[fpos + 2] = a1
            S[fpos + 3] = a2
            S[base + C[pc + 9]] = fpos
            top = fpos + 3
            pc = pc + 20
        end
                                elseif op == 120 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            local b = C[pc + 3]
            local status, j, nb = try_numeric_fast(
                S, base, C, pc, r, b, trace, instructionBudget, U, K, e, va)
            if status == "done" then
                instructionBudget = nb
                pc = pc + 4
            elseif status == "body" then
                instructionBudget = nb
                S[r] = j
                S[base + C[pc + 2]] = j
                trace[1] = b
                pc = b
            else
                S[r] = idx
                S[base + C[pc + 2]] = idx
                trace[1] = b
                pc = b
            end
        else
            pc = pc + 4
        end
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            end
                        else
                            if op < 128 then
                                if op == 124 then
        top = top + 1
        S[top] = S[base + C[pc + 1]]
        top = top + 1
        S[top] = S[base + C[pc + 2]]
        pc = pc + 8
                                elseif op == 126 then
        top = top + 1
        if C[pc + 4] == 0 then
            S[top] = S[base + C[pc + 1]] + U[C[pc + 2] + 4].v
        else
            S[top] = U[C[pc + 2] + 4].v + S[base + C[pc + 1]]
        end
        pc = pc + 12
                                elseif op == 125 then
        -- t[x + upvalue] / t[upvalue + x]: the table is already at the
        -- expression-stack top, so only the key has to be computed.
        local t = S[top]
        local key
        if C[pc + 4] == 0 then
            key = S[base + C[pc + 1]] + U[C[pc + 2] + 4].v
        else
            key = U[C[pc + 2] + 4].v + S[base + C[pc + 1]]
        end
        S[top] = t[key]
        pc = pc + 16
                                elseif op == 127 then
        local v
        if C[pc + 4] == 0 then
            v = S[base + C[pc + 1]] + U[C[pc + 2] + 4].v
        else
            v = U[C[pc + 2] + 4].v + S[base + C[pc + 1]]
        end
        S[base + C[pc + 3]] = v
        pc = pc + 16
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            else
                                if op < 134 then
                                    if op < 131 then
                                        if op == 128 then
        -- `t[i] = t[i] <op> a * u[i]`: the target staging, both indexed
        -- reads, the coefficient, the arithmetic and the store in one
        -- dispatch. The original layout is fixed by the emitting pass.
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]]
        local u = S[base + C[pc + 33]]
        local x = t[k]
        local d = C[pc + 29]
        local cop = C[pc + 28]
        local a
        if cop == 1 then a = K[d]
        elseif cop == 9 then a = U[d + 4].v
        else a = S[base + d] end
        local y = u[k]
        if C[pc + 48] == 13 then
            t[k] = x + a * y
        else
            t[k] = x - a * y
        end
        pc = pc + 56
                                        elseif op == 129 then
        -- `f(...)`: pass the caller's vararg table straight to a guest
        -- callee. The original VARARG/CALLD stay in place as a fallback.
        local kind = C[pc + 1]
        local ref = C[pc + 2]
        local mreg = C[pc + 3]
        local nres = C[pc + 4]
        local tail = C[pc + 5] == 1
        local f
        if kind == 1 then f = S[base + ref]
        elseif kind == 2 then f = U[ref + 4].v
        else f = e[K[ref]] end
        local fci = closure_info[f]
        local cp = fci and fci[1]
        local pidx, pcount = pc + 8, 0
        local pv1, pv2, pv3, pv4
        while pcount < 4 do
            local pop = C[pidx]
            if pop == 4 then
                pcount = pcount + 1
                local v = S[base + C[pidx + 1]]
                if pcount == 1 then pv1 = v
                elseif pcount == 2 then pv2 = v
                elseif pcount == 3 then pv3 = v
                else pv4 = v end
                pidx = pidx + 4
            elseif pop == 1 then
                pcount = pcount + 1
                local v = K[C[pidx + 1]]
                if pcount == 1 then pv1 = v
                elseif pcount == 2 then pv2 = v
                elseif pcount == 3 then pv3 = v
                else pv4 = v end
                pidx = pidx + 4
            elseif pop == FOP.PUSH_LOCALS2 and pcount + 2 <= 4 then
                local a = S[base + C[pidx + 1]]
                local b = S[base + C[pidx + 2]]
                pcount = pcount + 2
                if pcount == 2 then pv1, pv2 = a, b
                elseif pcount == 3 then pv2, pv3 = a, b
                else pv3, pv4 = a, b end
                pidx = pidx + 8
            else
                break
            end
        end
        local nargs = pcount + (va and va.n or 0)
        if limArgs and nargs > limArgs then
            error("too many arguments", 0)
        end
        local can_open = fci and cp and not cp.vararg_arg and
            (not cp.isvararg or cp.numparams == pcount) and
            (not limDepth or fi < limDepth)
        if can_open then
            open_call_hits = open_call_hits + 1
            local np = cp.numparams
            local cmax = cp.maxreg
            if tail then
                for j = 1, np do
                    local v
                    if j <= pcount then
                        if j == 1 then v = pv1
                        elseif j == 2 then v = pv2
                        elseif j == 3 then v = pv3
                        else v = pv4 end
                    else
                        local k = j - pcount
                        if va and k <= va.n then v = va[k] end
                    end
                    S[base + j] = v
                end
                for j = np + 1, cmax do S[base + j] = nil end
                if limStack and base + cmax > limStack then
                    error("stack limit exceeded", 0)
                end
                cur.p = cp
                cur.ups = fci
                cur.pc = 1
                cur.line = nil
                cur.callpc = pc
                cur.callerp = p
                cur.cl = f
                cur.va = cp.isvararg and va or nil
                local cenv = fci[2]
                if fci[3] and getfenv then cenv = getfenv(f) end
                cur.env = cenv
                p = cp
                C = cp.code
                K = cp.consts
                U = fci
                e = cenv
                maxreg = cmax
                va = cur.va
                top = base + cmax
                pc = cp.entry or 1
            else
                local fpos = top + 1
                for j = 1, np do
                    local v
                    if j <= pcount then
                        if j == 1 then v = pv1
                        elseif j == 2 then v = pv2
                        elseif j == 3 then v = pv3
                        else v = pv4 end
                    else
                        local k = j - pcount
                        if va and k <= va.n then v = va[k] end
                    end
                    S[fpos + j - 1] = v
                end
                for j = np + 1, cmax do S[fpos + j - 1] = nil end
                if limStack and fpos + cmax - 1 > limStack then
                    error("stack limit exceeded", 0)
                end
                cur.pc = pidx + 8
                cur.line = p.lines and p.lines[pc]
                frames[fi] = cur
                local nfree = free_frame_count
                local frame
                if nfree > 0 then
                    frame = free_frames[nfree]
                    free_frames[nfree] = nil
                    free_frame_count = nfree - 1
                else
                    frame = {}
                end
                local cenv = fci[2]
                if fci[3] and getfenv then cenv = getfenv(f) end
                frame.p = cp
                frame.ups = fci
                frame.base = fpos
                frame.pc = 1
                frame.ret_sp = top
                frame.wanted = nres
                frame.va = cp.isvararg and va or nil
                frame.env = cenv
                frame.cl = f
                frame.line = nil
                frame.callpc = pc
                cur = frame
                fi = fi + 1
                frames[fi] = cur
                trace.cur = cur
                trace.fi = fi
                p = cp
                C = cp.code
                K = cp.consts
                U = fci
                e = cenv
                base = fpos - 1
                maxreg = cmax
                va = frame.va
                pc = cp.entry or 1
                top = fpos + cmax - 1
            end
        else
            -- Restore the original stack shape and let VARARG/CALLD do the
            -- ordinary call.
            top = top + 1
            S[top] = f
            S[base + mreg] = top
            pc = pc + 8
        end
                                        elseif op == 130 then
        local t = {
            [K[C[pc + 4]]] = S[base + C[pc + 2]],
            [K[C[pc + 5]]] = S[base + C[pc + 3]],
        }
        top = top + 1
        S[top] = t
        pc = pc + 28
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    else
                                        if op == 132 then
        local r = base + C[pc + 1]
        local f = S[r]
        if f == ipairs_iter then
            local handled = false
            if S[r + 2] == 0 then
                local nb, exitpc, enter_body = try_whole_loop(S, base, C, pc, r, 2,
                    K, trace, instructionBudget, false)
                if exitpc then
                    instructionBudget = nb
                    pc = exitpc
                    handled = true
                elseif enter_body then
                    instructionBudget = nb
                    pc = enter_body
                    handled = true
                end
            end
            if not handled then
            local idx = S[r + 2] + 1
            local val = S[r + 1][idx]
            if val ~= nil then
                S[r + 2] = idx
                if C[pc + 2] == 0 then
                    S[r + 3] = idx
                    S[r + 4] = val
                else
                    S[r + 3] = C[pc + 36] == CELL and { v = idx } or idx
                    S[r + 4] = C[pc + 28] == CELL and { v = val } or val
                end
                pc = pc + 56
            else
                pc = C[pc + 53]
            end
            end
        elseif f == next then
            local handled = false
            if S[r + 2] == nil then
                local nb, exitpc, enter_body = try_whole_loop(S, base, C, pc, r, 2,
                    K, trace, instructionBudget, true)
                if exitpc then
                    instructionBudget = nb
                    pc = exitpc
                    handled = true
                elseif enter_body then
                    instructionBudget = nb
                    pc = enter_body
                    handled = true
                end
            end
            if not handled then
            local k, val = next(S[r + 1], S[r + 2])
            if k ~= nil then
                S[r + 2] = k
                if C[pc + 2] == 0 then
                    S[r + 3] = k
                    S[r + 4] = val
                else
                    S[r + 3] = C[pc + 36] == CELL and { v = k } or k
                    S[r + 4] = C[pc + 28] == CELL and { v = val } or val
                end
                pc = pc + 56
            else
                pc = C[pc + 53]
            end
            end
        elseif not closure_info[f] and f ~= getfenv and f ~= setfenv then
            local k, val = f(S[r + 1], S[r + 2])
            if k ~= nil then
                S[r + 2] = k
                if C[pc + 2] == 0 then
                    S[r + 3] = k
                    S[r + 4] = val
                else
                    S[r + 3] = C[pc + 36] == CELL and { v = k } or k
                    S[r + 4] = C[pc + 28] == CELL and { v = val } or val
                end
                pc = pc + 56
            else
                pc = C[pc + 53]
            end
        else
            top = top + 1
            S[top] = f
            pc = pc + 4
        end
                                        elseif op == 133 then
        local r = base + C[pc + 1]
        local f = S[r]
        if f == ipairs_iter then
            local handled = false
            if S[r + 2] == 0 then
                local nb, exitpc, enter_body = try_whole_loop(S, base, C, pc, r, 1,
                    K, trace, instructionBudget, false)
                if exitpc then
                    instructionBudget = nb
                    pc = exitpc
                    handled = true
                elseif enter_body then
                    instructionBudget = nb
                    pc = enter_body
                    handled = true
                end
            end
            if not handled then
            local idx = S[r + 2] + 1
            local val = S[r + 1][idx]
            if val ~= nil then
                S[r + 2] = idx
                if C[pc + 2] == 0 then
                    S[r + 3] = idx
                else
                    S[r + 3] = { v = idx }
                end
                pc = pc + 48
            else
                pc = C[pc + 45]
            end
            end
        elseif f == next then
            local handled = false
            if S[r + 2] == nil then
                local nb, exitpc, enter_body = try_whole_loop(S, base, C, pc, r, 1,
                    K, trace, instructionBudget, true)
                if exitpc then
                    instructionBudget = nb
                    pc = exitpc
                    handled = true
                elseif enter_body then
                    instructionBudget = nb
                    pc = enter_body
                    handled = true
                end
            end
            if not handled then
            local k = next(S[r + 1], S[r + 2])
            if k ~= nil then
                S[r + 2] = k
                if C[pc + 2] == 0 then
                    S[r + 3] = k
                else
                    S[r + 3] = { v = k }
                end
                pc = pc + 48
            else
                pc = C[pc + 45]
            end
            end
        elseif not closure_info[f] and f ~= getfenv and f ~= setfenv then
            local k = f(S[r + 1], S[r + 2])
            if k ~= nil then
                S[r + 2] = k
                if C[pc + 2] == 0 then
                    S[r + 3] = k
                else
                    S[r + 3] = { v = k }
                end
                pc = pc + 48
            else
                pc = C[pc + 45]
            end
        else
            top = top + 1
            S[top] = f
            pc = pc + 4
        end
                                        elseif op == 131 then
        local tt = {
            [K[C[pc + 4]]] = S[base + C[pc + 2]],
            [K[C[pc + 5]]] = S[base + C[pc + 3]],
        }
        S[base + C[pc + 1]] = tt
        top = top + 1
        S[top] = tt
        pc = pc + 28
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    end
                                else
                                    if op < 138 then
                                        if op == 134 then
        S[base + C[pc + 1]] = {}
        pc = pc + 8
                                        elseif op == 135 then
        local t = S[base + C[pc + 1]]
        t[C[pc + 2]] = S[base + C[pc + 3]]
        pc = pc + 12
                                        elseif op == 136 then
        local t = S[base + C[pc + 1]]
        t[C[pc + 2]] = K[C[pc + 3]]
        pc = pc + 12
                                        elseif op == 137 then
        local t = S[base + C[pc + 1]]
        t[C[pc + 2]] = S[base + C[pc + 3]] + K[C[pc + 9]]
        pc = pc + 20
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    else
                                        if op < 142 then
                                            if op == 139 then
        local t = { [K[C[pc + 1]]] = K[C[pc + 2]] }
        if C[pc + 3] > 0 then
            S[base + C[pc + 3]] = t
            pc = pc + 24
        else
            top = top + 1
            S[top] = t
            pc = pc + 20
        end
                                            elseif op == 140 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]]
        t[k] = { [K[C[pc + 25]]] = S[base + C[pc + 3]] }
        local adv = C[pc + 4]
        if adv == 44 then
            local cs = base + C[pc + 37]
            for i = 0, C[pc + 38] - 1 do
                S[cs + i] = nil
            end
        end
        pc = pc + adv
                                            elseif op == 138 then
        local t = { [K[C[pc + 1]]] = S[base + C[pc + 2]] }
        if C[pc + 3] > 0 then
            S[base + C[pc + 3]] = t
            pc = pc + 24
        else
            top = top + 1
            S[top] = t
            pc = pc + 20
        end
                                            elseif op == 141 then
        local v = S[base + C[pc + 2]]
        local t = {
            v,
            v + K[C[pc + 29]],
            v + K[C[pc + 49]],
        }
        local c = C[pc + 3]
        if c > 0 then
            local sreg = base + c
            S[sreg] = S[sreg] + t[K[C[pc + 77]]]
            pc = pc + 96
        else
            S[base + C[pc + 1]] = t
            pc = pc + 72
        end
                                            else
                                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                            end
                                        else
                                            if op < 145 then
                                                if op == 144 then
        S[base + C[pc + 1]] = (C[pc + 2] == 1)
        pc = pc + 8
                                                elseif op == 143 then
        local dest = base + C[pc + 1]
        local a = S[base + C[pc + 2]]
        local b = S[base + C[pc + 3]]
        local bop = C[pc + 12]
        if bop == 13 then
            if type(a) == "number" and type(b) == "number" then
                S[dest] = S[dest] + (a + b)
                pc = pc + 24
            elseif getmetatable then
                local mt = (type(a) == "table" and getmetatable(a)) or
                           (type(b) == "table" and getmetatable(b))
                local mm = type(mt) == "table" and mt.__add
                local mci = mm and closure_info[mm]
                if mci and not mci[1].isvararg then
                    local cp = mci[1]
                    if limDepth and fi >= limDepth then
                        error("stack overflow", 0)
                    end
                    top = top + 1
                    S[top] = S[dest]
                    local fpos = top + 1
                    S[fpos] = a
                    S[fpos + 1] = b
                    local cmax = cp.maxreg
                    for j = 3, cmax do
                        S[fpos + j - 1] = nil
                    end
                    cur.pc = pc + 16
                    cur.line = p.lines and p.lines[pc]
                    frames[fi] = cur
                    local nfree = free_frame_count
                    local frame
                    if nfree > 0 then
                        frame = free_frames[nfree]
                        free_frames[nfree] = nil
                        free_frame_count = nfree - 1
                    else
                        frame = {}
                    end
                    frame.p = cp
                    frame.ups = mci
                    frame.base = fpos
                    frame.pc = 1
                    frame.ret_sp = top
                    frame.wanted = 1
                    frame.va = nil
                    frame.env = mci[2]
                    frame.cl = mm
                    frame.line = nil
                    cur = frame
                    fi = fi + 1
                    frames[fi] = cur
                    trace.cur = cur
                    trace.fi = fi
                    p = cp
                    C = cp.code
                    K = cp.consts
                    U = mci
                    e = mci[2]
                    base = fpos - 1
                    maxreg = cmax
                    va = nil
                    pc = cp.entry or 1
                    top = fpos + cmax - 1
                else
                    S[dest] = S[dest] + (a + b)
                    pc = pc + 24
                end
            else
                S[dest] = S[dest] + (a + b)
                pc = pc + 24
            end
        elseif bop == 14 then
            S[dest] = S[dest] + (a - b)
            pc = pc + 24
        else
            S[dest] = S[dest] + (a * b)
            pc = pc + 24
        end
                                                elseif op == 142 then
        local v = S[base + C[pc + 1]] % S[base + C[pc + 2]]
        if v == K[C[pc + 3]] then
            pc = pc + 24
        else
            pc = C[pc + 14]
        end
                                                else
                                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                end
                                            else
                                                if op < 148 then
                                                    if op == 145 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local v = S[base + C[b + 1]] % S[base + C[b + 2]]
            if v == K[C[b + 3]] then
                pc = b + 24
            else
                local nxt = C[b + 14]
                if nxt ~= pc then pc = nxt end
            end
        else
            pc = pc + 4
        end
                                                    elseif op == 146 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local t = S[base + C[b + 1]]
            local k = S[base + C[b + 2]]
            t[k] = { [K[C[b + 25]]] = S[base + C[b + 3]] }
            local adv = C[b + 4]
            if adv == 44 then
                local cs = base + C[b + 37]
                for i = 0, C[b + 38] - 1 do
                    S[cs + i] = nil
                end
            end
            local nxt = b + adv
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + 4
        end
                                                    elseif op == 147 then
        local cop = C[pc + 4]
        local a = S[base + C[pc + 1]]
        local b = S[base + C[pc + 2]]
        local v
        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
        elseif cop == 23 then v = a == b
        else v = a ~= b end
        if v then
            pc = pc + 16
        else
            top = top + 1
            S[top] = v
            pc = C[pc + 3]
        end
                                                    else
                                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                    end
                                                else
                                                    if op == 148 then
        local cop = C[pc + 4]
        local a = S[base + C[pc + 1]]
        local b = K[C[pc + 2]]
        local v
        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
        elseif cop == 23 then v = a == b
        else v = a ~= b end
        if v then
            pc = pc + 16
        else
            top = top + 1
            S[top] = v
            pc = C[pc + 3]
        end
                                                    elseif op == 149 then
        local cop = C[pc + 4]
        local a = S[base + C[pc + 1]]
        local b = S[base + C[pc + 2]]
        local v
        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
        elseif cop == 23 then v = a == b
        else v = a ~= b end
        if v then
            top = top + 1
            S[top] = v
            pc = C[pc + 3]
        else
            pc = pc + 16
        end
                                                    elseif op == 150 then
        local cop = C[pc + 4]
        local a = S[base + C[pc + 1]]
        local b = K[C[pc + 2]]
        local v
        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
        elseif cop == 23 then v = a == b
        else v = a ~= b end
        if v then
            top = top + 1
            S[top] = v
            pc = C[pc + 3]
        else
            pc = pc + 16
        end
                                                    else
                                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            else
                if op < 195 then
                    if op < 155 then
                        if op == 152 then
        local npc
        npc, instructionBudget = AL.run_jmpf_cmp_rk(p, pc, S, base, K,
            instructionBudget, trace)
        pc = npc
                        elseif op == 151 then
        local npc
        npc, instructionBudget = run_jmpf_cmp_rr(p, pc, S, base, K,
            instructionBudget, trace)
        pc = npc
                        elseif op == 153 then
        local cop = C[pc + 4]
        local a = S[top]
        S[top] = nil
        top = top - 1
        local b = K[C[pc + 1]]
        local v
        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
        elseif cop == 23 then v = a == b
        else v = a ~= b end
        if not v then
            pc = C[pc + 2]
        else
            pc = pc + 12
        end
                        elseif op == 154 then
        local a = base + C[pc + 1]
        local b = S[base + C[pc + 2]]
        local v = S[a]
        local k = C[pc + 4]
        if k == 13 then v = v + b
        elseif k == 14 then v = v - b
        elseif k == 15 then v = v * b
        elseif k == 16 then v = v / b
        elseif k == 17 then v = v % b
        elseif k == 18 then v = v ^ b
        else v = v .. b end
        S[a] = v
        pc = pc + 16
                        else
                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                        end
                    else
                        if op < 179 then
                            if op < 159 then
                                if op == 155 then
        local li
        local n16 = C[pc + 16]
        if n16 == 154 or n16 == 152 or (n16 >= 175 and n16 <= 178) then
            if p.loop221_pc == pc then
                li = p.loop221 or nil
            else
                li = loop221_info(p, pc)
            end
        end
        local ok, nidx, nacc, nbudget, npc
        if li then
            ok, nidx, nacc, nbudget, npc =
                run_loop221(li, S, base, instructionBudget)
        end
        if ok then
            S[base + li.reg] = nidx
            if li.acc then S[base + li.acc] = nacc end
            instructionBudget = nbudget
            pc = npc
            loop221_hits = loop221_hits + 1
        else
            local a = base + C[pc + 1]
            local b = K[C[pc + 2]]
            local v = S[a]
            local k = C[pc + 4]
            if k == 13 then v = v + b
            elseif k == 14 then v = v - b
            elseif k == 15 then v = v * b
            elseif k == 16 then v = v / b
            elseif k == 17 then v = v % b
            elseif k == 18 then v = v ^ b
            else v = v .. b end
            S[a] = v
            pc = pc + 16
        end
                                elseif op == 156 then
        local a = base + C[pc + 1]
        local b = S[base + C[pc + 2]][S[base + C[pc + 3]]]
        local v = S[a]
        local k = C[pc + 4]
        if k == 13 then v = v + b
        elseif k == 14 then v = v - b
        elseif k == 15 then v = v * b
        elseif k == 16 then v = v / b
        elseif k == 17 then v = v % b
        elseif k == 18 then v = v ^ b
        else v = v .. b end
        S[a] = v
        pc = pc + 24
                                elseif op == 157 then
        local a = base + C[pc + 1]
        local b = base + C[pc + 2]
        local t = S[a]
        S[a] = S[b]
        S[b] = t
        pc = pc + 16
                                elseif op == 158 then
        local a = base + C[pc + 1]
        local b = base + C[pc + 2]
        S[a] = (S[a] + S[b]) % K[C[pc + 3]]
        pc = pc + 24
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            else
                                if op < 167 then
                                    if op < 165 then
                                        if op < 162 then
                                            if op == 159 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]] % K[C[pc + 3]]
        t[k] = S[base + C[pc + 4]]
        pc = pc + 32
                                            elseif op == 160 then
        local cellreg = base + C[pc + 1]
        local cp = p.protos[C[pc + 4]]
        local ud = cp.updesc
        local nup = #ud
        local cell
        local d1 = ud[1]
        local merged = nup == 1 and d1.instack == 1 and
                       base + d1.idx == cellreg
        if merged then
            cell = { v = S[base + C[pc + 2]], cp, e, false, true }
            cell[5] = cell
        else
            cell = { v = S[base + C[pc + 2]] }
        end
        S[cellreg] = cell
        local ups
        if merged then
            ups = cell
        else
            ups = { cp, e, false, true }
            for j = 1, nup do
                local d = ud[j]
                if d.instack == 1 then
                    ups[j + 4] = S[base + d.idx]
                else
                    ups[j + 4] = U[d.idx + 4]
                end
            end
        end
        S[base + C[pc + 3]] = make_closure(cp, ups, e, false)
        pc = pc + 20
                                            elseif op == 161 then
        local cellreg = base + C[pc + 1]
        local cp = p.protos[C[pc + 4]]
        local ud = cp.updesc
        local nup = #ud
        local cell
        local d1 = ud[1]
        local merged = nup == 1 and d1.instack == 1 and
                       base + d1.idx == cellreg
        if merged then
            -- The whole closure captures nothing but this very cell, so
            -- the closure record can double as the cell: one table
            -- instead of two, and the upvalue slot points back at it.
            cell = { v = S[base + C[pc + 2]], cp, e, false, true }
            cell[5] = cell
        else
            cell = { v = S[base + C[pc + 2]] }
        end
        S[cellreg] = cell
        local ups
        if merged then
            ups = cell
        else
            ups = { cp, e, false, true }
            for j = 1, nup do
                local d = ud[j]
                if d.instack == 1 then
                    ups[j + 4] = S[base + d.idx]
                else
                    ups[j + 4] = U[d.idx + 4]
                end
            end
        end
        local t = S[base + C[pc + 3]]
        t[cell.v] = make_closure(cp, ups, e, false)
        pc = pc + 36
                                            else
                                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                            end
                                        else
                                            if op == 164 then
        local kind = C[pc + 4]
        local x = K[C[pc + 1]]
        local y = S[base + C[pc + 2]]
        top = top + 1
        if kind == 13 then S[top] = x + y                elseif kind == 14 then S[top] = x - y
        elseif kind == 15 then S[top] = x * y
        elseif kind == 16 then S[top] = x / y
        elseif kind == 17 then S[top] = x % y
        elseif kind == 18 then S[top] = x ^ y
        else S[top] = x .. y end
        pc = pc + 12
                                            elseif op == 163 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local a = base + C[b + 1]
            local kind = C[b + 4]
            if kind == 15 then
                S[a] = S[a] * K[C[b + 2]]
            elseif kind == 16 then
                S[a] = S[a] / K[C[b + 2]]
            elseif kind == 17 then
                S[a] = S[a] % K[C[b + 2]]
            elseif kind == 18 then
                S[a] = S[a] ^ K[C[b + 2]]
            else
                S[a] = S[a] .. K[C[b + 2]]
            end
            local nxt = b + 16
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + 4
        end
                                            elseif op == 162 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local a = base + C[b + 1]
            local b2 = base + C[b + 2]
            local kind = C[b + 4]
            if kind == 15 then
                S[a] = S[a] * S[b2]
            elseif kind == 16 then
                S[a] = S[a] / S[b2]
            elseif kind == 17 then
                S[a] = S[a] % S[b2]
            elseif kind == 18 then
                S[a] = S[a] ^ S[b2]
            else
                S[a] = S[a] .. S[b2]
            end
            local nxt = b + 16
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + 4
        end
                                            else
                                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                            end
                                        end
                                    else
                                        if op == 165 then
        local kind = C[pc + 4]
        local x = S[top]
        local y = S[base + C[pc + 1]]
        if kind == 13 then S[top] = x + y                elseif kind == 14 then S[top] = x - y
        elseif kind == 15 then S[top] = x * y
        elseif kind == 16 then S[top] = x / y
        elseif kind == 17 then S[top] = x % y
        elseif kind == 18 then S[top] = x ^ y
        else S[top] = x .. y end
        pc = pc + 8
                                        elseif op == 166 then
        local kind = C[pc + 4]
        local x = S[top]
        local y = K[C[pc + 1]]
        if kind == 13 then S[top] = x + y                elseif kind == 14 then S[top] = x - y
        elseif kind == 15 then S[top] = x * y
        elseif kind == 16 then S[top] = x / y
        elseif kind == 17 then S[top] = x % y
        elseif kind == 18 then S[top] = x ^ y
        else S[top] = x .. y end
        pc = pc + 8
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    end
                                else
                                    if op < 170 then
                                        if op == 167 then
        local kind = C[pc + 4]
        local x = S[base + C[pc + 2]]
        local y = S[base + C[pc + 3]]
        local d = base + C[pc + 1]
        if kind == 13 then S[d] = x + y
        elseif kind == 14 then S[d] = x - y
        elseif kind == 15 then S[d] = x * y
        elseif kind == 16 then S[d] = x / y
        elseif kind == 17 then S[d] = x % y
        elseif kind == 18 then S[d] = x ^ y
        else S[d] = x .. y end
        pc = pc + 16
                                        elseif op == 168 then
        local kind = C[pc + 4]
        local x = S[base + C[pc + 2]]
        local y = K[C[pc + 3]]
        local d = base + C[pc + 1]
        if kind == 13 then S[d] = x + y
        elseif kind == 14 then S[d] = x - y
        elseif kind == 15 then S[d] = x * y
        elseif kind == 16 then S[d] = x / y
        elseif kind == 17 then S[d] = x % y
        elseif kind == 18 then S[d] = x ^ y
        else S[d] = x .. y end
        pc = pc + 16
                                        elseif op == 169 then
        local ai
        if p.aloop_pc ~= pc then AL.assign_loop_info(p, pc) end
        ai = p.aloop or nil
        if ai then
            local ok
            ok, pc, instructionBudget = AL.run_assign_loop(ai, S, base, K,
                instructionBudget, trace)
            if ok then assign_loop_hits = assign_loop_hits + 1 end
        elseif cmp_lt(S[base + C[pc + 1]], S[base + C[pc + 2]]) then
            pc = C[pc + 3]
        else
            pc = pc + 4
        end
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    else
                                        if op < 173 then
                                            if op == 170 then
        local ai
        if p.aloop_pc ~= pc then AL.assign_loop_info(p, pc) end
        ai = p.aloop or nil
        if ai then
            local ok
            ok, pc, instructionBudget = AL.run_assign_loop(ai, S, base, K,
                instructionBudget, trace)
            if ok then assign_loop_hits = assign_loop_hits + 1 end
        elseif cmp_le(S[base + C[pc + 1]], S[base + C[pc + 2]]) then
            pc = C[pc + 3]
        else
            pc = pc + 4
        end
                                            elseif op == 171 then
        local ai
        if p.aloop_pc ~= pc then AL.assign_loop_info(p, pc) end
        ai = p.aloop or nil
        if ai then
            local ok
            ok, pc, instructionBudget = AL.run_assign_loop(ai, S, base, K,
                instructionBudget, trace)
            if ok then assign_loop_hits = assign_loop_hits + 1 end
        elseif cmp_gt(S[base + C[pc + 1]], S[base + C[pc + 2]]) then
            pc = C[pc + 3]
        else
            pc = pc + 4
        end
                                            elseif op == 172 then
        local ai
        if p.aloop_pc ~= pc then AL.assign_loop_info(p, pc) end
        ai = p.aloop or nil
        if ai then
            local ok
            ok, pc, instructionBudget = AL.run_assign_loop(ai, S, base, K,
                instructionBudget, trace)
            if ok then assign_loop_hits = assign_loop_hits + 1 end
        elseif cmp_ge(S[base + C[pc + 1]], S[base + C[pc + 2]]) then
            pc = C[pc + 3]
        else
            pc = pc + 4
        end
                                            else
                                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                            end
                                        else
                                            if op < 176 then
                                                if op == 173 then
        local a = S[base + C[pc + 1]]
        local b = S[base + C[pc + 2]]
        if a == b then pc = C[pc + 3] else pc = pc + 4 end
                                                elseif op == 174 then
        local a = S[base + C[pc + 1]]
        local b = S[base + C[pc + 2]]
        if a ~= b then pc = C[pc + 3] else pc = pc + 4 end
                                                elseif op == 175 then
        local ai
        if p.aloop_pc ~= pc then AL.assign_loop_info(p, pc) end
        ai = p.aloop or nil
        if ai then
            local ok
            ok, pc, instructionBudget = AL.run_assign_loop(ai, S, base, K,
                instructionBudget, trace)
            if ok then assign_loop_hits = assign_loop_hits + 1 end
        elseif cmp_lt(S[base + C[pc + 1]], K[C[pc + 2]]) then
            pc = C[pc + 3]
        else
            pc = pc + 4
        end
                                                else
                                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                end
                                            else
                                                if op == 176 then
        local ai
        if p.aloop_pc ~= pc then AL.assign_loop_info(p, pc) end
        ai = p.aloop or nil
        if ai then
            local ok
            ok, pc, instructionBudget = AL.run_assign_loop(ai, S, base, K,
                instructionBudget, trace)
            if ok then assign_loop_hits = assign_loop_hits + 1 end
        elseif cmp_le(S[base + C[pc + 1]], K[C[pc + 2]]) then
            pc = C[pc + 3]
        else
            pc = pc + 4
        end
                                                elseif op == 177 then
        local ai
        if p.aloop_pc ~= pc then AL.assign_loop_info(p, pc) end
        ai = p.aloop or nil
        if ai then
            local ok
            ok, pc, instructionBudget = AL.run_assign_loop(ai, S, base, K,
                instructionBudget, trace)
            if ok then assign_loop_hits = assign_loop_hits + 1 end
        elseif cmp_gt(S[base + C[pc + 1]], K[C[pc + 2]]) then
            pc = C[pc + 3]
        else
            pc = pc + 4
        end
                                                elseif op == 178 then
        local ai
        if p.aloop_pc ~= pc then AL.assign_loop_info(p, pc) end
        ai = p.aloop or nil
        if ai then
            local ok
            ok, pc, instructionBudget = AL.run_assign_loop(ai, S, base, K,
                instructionBudget, trace)
            if ok then assign_loop_hits = assign_loop_hits + 1 end
        elseif cmp_ge(S[base + C[pc + 1]], K[C[pc + 2]]) then
            pc = C[pc + 3]
        else
            pc = pc + 4
        end
                                                else
                                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        else
                            if op < 183 then
                                if op == 182 then
        local u = C[pc + 1]
        local f = U[u + 4].v
        local a = S[base + C[pc + 2]]
        local nres = C[pc + 4]
        local fci = closure_info[f]
        local t2_done = false
        local cpf = fci and fci[1]
        local cret
        if cpf and not cpf.no_fast then
            cret = cpf.crets
            if cret == nil then cret = const_return_info(cpf) end
        end
        if cret and nres <= 1 then
            if instructionBudget then
                instructionBudget = instructionBudget - cret.cost
                if instructionBudget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            local vals, cnt = cret.vals, cret.n
            if limRet and cnt > limRet then
                error("too many return values", 0)
            end
            top = top + nres
            if nres >= 1 then S[top] = vals[1] end
            pc = pc + 16
            t2_done = true
        end
        if not t2_done and cpf and not cpf.no_fast and nres <= 2 and
           cpf.raw_call ~= false then
            local ok, ntop, nbudget = try_raw_call(fci[1], fci, nres, S,
                top + 1, top, a, nil, limDepth, fi,
                instructionBudget, limRet)
            if ok then
                top = ntop
                instructionBudget = nbudget
                pc = pc + 16
                t2_done = true
            end
        end
        if not t2_done and (tier2_enabled or tier2_auto) and fci and
           fci[1].tier2 ~= false then
            local ok, r1, r2, r3, r4, used = tier2_try(fci[1], fci, 1, nres, a,
                nil, nil, nil, nil, nil, nil, nil, instructionBudget)
            if ok then
                if instructionBudget then
                    instructionBudget = instructionBudget - (used or 0)
                end
                if nres == 1 then
                    top = top + 1
                    S[top] = r1
                elseif nres == 2 then
                    top = top + 2
                    S[top - 1] = r1
                    S[top] = r2
                end
                pc = pc + 16
                t2_done = true
            end
        end
        if not t2_done then
        if fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = a
            local cmax = cp.maxreg
            for j = 2, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 16
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif not fci and not special_native[f] and type(f) == "function" and
               (nres == 0 or nres == 1) then
            last_native_fn = f
            local r = f(a)
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + 16
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 5]] = top
            top = top + 1
            S[top] = a
            pc = pc + 12
        end
        end
                                elseif op == 181 then
        local u = C[pc + 1]
        local f = U[u + 4].v
        local a = S[base + C[pc + 2]]
        local b = S[base + C[pc + 3]]
        local nres = C[pc + 4]
        local fci = closure_info[f]
        local t2_done = false
        local cpf = fci and fci[1]
        local cret
        if cpf and not cpf.no_fast then
            cret = cpf.crets
            if cret == nil then cret = const_return_info(cpf) end
        end
        if cret and nres <= 2 then
            if instructionBudget then
                instructionBudget = instructionBudget - cret.cost
                if instructionBudget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            local vals, cnt = cret.vals, cret.n
            if limRet and cnt > limRet then
                error("too many return values", 0)
            end
            local ret_sp = top
            top = ret_sp + nres
            if nres >= 1 then S[ret_sp + 1] = vals[1] end
            if nres >= 2 then S[ret_sp + 2] = vals[2] end
            pc = pc + 20
            t2_done = true
        end
        if not t2_done and cpf and not cpf.no_fast and nres <= 2 and
           cpf.raw_call ~= false then
            local ok, ntop, nbudget = try_raw_call(fci[1], fci, nres, S,
                top + 1, top, a, b, limDepth, fi,
                instructionBudget, limRet)
            if ok then
                top = ntop
                instructionBudget = nbudget
                pc = pc + 20
                t2_done = true
            end
        end
        if not t2_done and (tier2_enabled or tier2_auto) and fci and
           fci[1].tier2 ~= false then
            local ok, r1, r2, r3, r4, used = tier2_try(fci[1], fci, 2, nres, a, b,
                nil, nil, nil, nil, nil, nil, instructionBudget)
            if ok then
                if instructionBudget then
                    instructionBudget = instructionBudget - (used or 0)
                end
                if nres == 1 then
                    top = top + 1
                    S[top] = r1
                elseif nres == 2 then
                    top = top + 2
                    S[top - 1] = r1
                    S[top] = r2
                end
                pc = pc + 20
                t2_done = true
            end
        end
        if not t2_done then
        if fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = a
            S[fpos + 1] = b
            local cmax = cp.maxreg
            for j = 3, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 20
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif not fci and not special_native[f] and type(f) == "function" and
               (nres == 0 or nres == 1) then
            last_native_fn = f
            local r = f(a, b)
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + 20
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 5]] = top
            top = top + 1
            S[top] = a
            top = top + 1
            S[top] = b
            pc = pc + 16
        end
        end
                                elseif op == 180 then
        local a = S[base + C[pc + 1]]
        local b = K[C[pc + 2]]
        if a ~= b then
            local ci = collatz_info(p, pc)
            if ci and type(a) == "number" and
               type(S[base + ci.steps]) == "number" then
                collatz_hits = collatz_hits + 1
                local n, steps = a, S[base + ci.steps]
                while n ~= b do
                    if n % 2 == 0 then n = n / 2
                    else n = n * 3 + 1 end
                    steps = steps + 1
                    if instructionBudget then
                        instructionBudget = instructionBudget - 8
                        if instructionBudget <= 0 then
                            error("instruction limit exceeded", 0)
                        end
                    end
                end
                S[base + ci.n] = n
                S[base + ci.steps] = steps
                pc = pc + 4
            else
                pc = C[pc + 3]
            end
        else
            pc = pc + 4
        end
                                elseif op == 179 then
        local a = S[base + C[pc + 1]]
        local b = K[C[pc + 2]]
        if a == b then pc = C[pc + 3] else pc = pc + 4 end
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            else
                                if op < 191 then
                                    if op < 187 then
                                        if op == 186 then
        local t = S[base + C[pc + 1]]
        local i = S[base + C[pc + 2]]
        local j = S[base + C[pc + 3]]
        -- RHS is `t[j], t[i]`: the first value read
        -- is t[j]. Reads must keep that order so an
        -- `__index` sees the guest's access order.
        local a = t[j]
        local b = t[i]
        t[j] = b
        t[i] = a
        pc = pc + 64
                                        elseif op == 184 then
        local f = S[base + C[pc + 1]]
        local a = S[base + C[pc + 2]]
        local nres = C[pc + 4]
        local fci = closure_info[f]
        local t2_done = false
        local cpf = fci and fci[1]
        local cret
        if cpf and not cpf.no_fast then
            cret = cpf.crets
            if cret == nil then cret = const_return_info(cpf) end
        end
        if cret and nres <= 1 then
            if instructionBudget then
                instructionBudget = instructionBudget - cret.cost
                if instructionBudget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            local vals, cnt = cret.vals, cret.n
            if limRet and cnt > limRet then
                error("too many return values", 0)
            end
            top = top + nres
            if nres >= 1 then S[top] = vals[1] end
            pc = pc + 16
            t2_done = true
        end
        if not t2_done and cpf and not cpf.no_fast and nres <= 2 and
           cpf.raw_call ~= false then
            local ok, ntop, nbudget = try_raw_call(fci[1], fci, nres, S,
                top + 1, top, a, nil, limDepth, fi,
                instructionBudget, limRet)
            if ok then
                top = ntop
                instructionBudget = nbudget
                pc = pc + 16
                t2_done = true
            end
        end
        if not t2_done and (tier2_enabled or tier2_auto) and fci and
           fci[1].tier2 ~= false then
            local ok, r1, r2, r3, r4, used = tier2_try(fci[1], fci, 1, nres, a,
                nil, nil, nil, nil, nil, nil, nil, instructionBudget)
            if ok then
                if instructionBudget then
                    instructionBudget = instructionBudget - (used or 0)
                end
                if nres == 1 then
                    top = top + 1
                    S[top] = r1
                elseif nres == 2 then
                    top = top + 2
                    S[top - 1] = r1
                    S[top] = r2
                end
                pc = pc + 16
                t2_done = true
            end
        end
        if not t2_done then
        if fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = a
            local cmax = cp.maxreg
            for j = 2, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 16
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif not fci and not special_native[f] and type(f) == "function" and
               (nres == 0 or nres == 1) then
            last_native_fn = f
            local r = f(a)
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + 16
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 5]] = top
            top = top + 1
            S[top] = a
            pc = pc + 12
        end
        end
                                        elseif op == 185 then
        local v = S[base + C[pc + 2]]
        S[base + C[pc + 1]] = {
            v,
            v + K[C[pc + 3]],
            v + K[C[pc + 4]],
        }
        pc = pc + 60
                                        elseif op == 183 then
        local f = S[base + C[pc + 1]]
        local a = S[base + C[pc + 2]]
        local b = S[base + C[pc + 3]]
        local nres = C[pc + 4]
        local fci = closure_info[f]
        local t2_done = false
        local cpf = fci and fci[1]
        local cret
        if cpf and not cpf.no_fast then
            cret = cpf.crets
            if cret == nil then cret = const_return_info(cpf) end
        end
        if cret and nres <= 2 then
            if instructionBudget then
                instructionBudget = instructionBudget - cret.cost
                if instructionBudget <= 0 then
                    error("instruction limit exceeded", 0)
                end
            end
            local vals, cnt = cret.vals, cret.n
            if limRet and cnt > limRet then
                error("too many return values", 0)
            end
            local ret_sp = top
            top = ret_sp + nres
            if nres >= 1 then S[ret_sp + 1] = vals[1] end
            if nres >= 2 then S[ret_sp + 2] = vals[2] end
            pc = pc + 20
            t2_done = true
        end
        if not t2_done and cpf and not cpf.no_fast and nres <= 2 and
           cpf.raw_call ~= false then
            local ok, ntop, nbudget = try_raw_call(fci[1], fci, nres, S,
                top + 1, top, a, b, limDepth, fi,
                instructionBudget, limRet)
            if ok then
                top = ntop
                instructionBudget = nbudget
                pc = pc + 20
                t2_done = true
            end
        end
        if not t2_done and (tier2_enabled or tier2_auto) and fci and
           fci[1].tier2 ~= false then
            local ok, r1, r2, r3, r4, used = tier2_try(fci[1], fci, 2, nres, a, b,
                nil, nil, nil, nil, nil, nil, instructionBudget)
            if ok then
                if instructionBudget then
                    instructionBudget = instructionBudget - (used or 0)
                end
                if nres == 1 then
                    top = top + 1
                    S[top] = r1
                elseif nres == 2 then
                    top = top + 2
                    S[top - 1] = r1
                    S[top] = r2
                end
                pc = pc + 20
                t2_done = true
            end
        end
        if not t2_done then
        if fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = a
            S[fpos + 1] = b
            local cmax = cp.maxreg
            for j = 3, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 20
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif not fci and not special_native[f] and type(f) == "function" and
               (nres == 0 or nres == 1) then
            last_native_fn = f
            local r = f(a, b)
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + 20
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 5]] = top
            top = top + 1
            S[top] = a
            top = top + 1
            S[top] = b
            pc = pc + 16
        end
        end
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    else
                                        if op < 189 then
                                            if op == 187 then
        top = top + 1
        S[top] = S[base + C[pc + 1]] + S[base + C[pc + 2]] + K[C[pc + 3]]
        pc = pc + 20
                                            elseif op == 188 then
        local a = S[top - 1]
        local b = S[top]
        S[top] = nil
        top = top - 1
        S[top] = (a * b) / K[C[pc + 1]]
        pc = pc + 12
                                            else
                                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                            end
                                        else
                                            if op == 189 then
        S[top] = S[top] + S[base + C[pc + 1]] + K[C[pc + 2]]
        pc = pc + 16
                                            elseif op == 190 then
        local res = S[top - 1] / S[top]
        S[top] = nil
        S[top - 1] = nil
        top = top - 2
        local dret = cur.ret_sp
        S[dret + 1] = res
        top = dret + 1
        local finished = cur
        frames[fi] = nil
        fi = fi - 1
        if fi == 0 then
            active_trace = prev_trace
            trace.parent = nil
            return res
        end
        if free_frame_count < 64 then
            free_frame_count = free_frame_count + 1
            free_frames[free_frame_count] = finished
        end
        cur = frames[fi]
        trace.cur = cur
        trace.fi = fi
        p = cur.p
        C = p.code
        K = p.consts
        U = cur.ups
        e = cur.env
        base = cur.base - 1
        maxreg = p.maxreg
        va = cur.va
        pc = cur.pc
                                            else
                                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                            end
                                        end
                                    end
                                else
                                    if op == 191 then
        local g = e[K[C[pc + 1]]]
        top = top + 1
        S[top] = g[K[C[pc + 2]]]
        pc = pc + 8
                                    elseif op == 193 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]]
        local xd = C[pc + 4]
        local yd = C[pc + 5]
        local zd = C[pc + 6]
        local x, y, z
        if xd > 0 then x = S[base + xd] else x = U[-xd + 4].v end
        if yd > 0 then y = S[base + yd] else y = U[-yd + 4].v end
        if zd > 0 then z = S[base + zd] else z = U[-zd + 4].v end
        local v = x * y * z
        if C[pc + 3] == 0 then
            t[k] = t[k] - v
        else
            t[k] = t[k] + v
        end
        pc = pc + 40
                                    elseif op == 192 then
        local x = S[top]
        local y = S[base + C[pc + 1]]
        local kind = C[pc + 2]
        local v
        if kind == 13 then v = x + y
        elseif kind == 14 then v = x - y
        elseif kind == 15 then v = x * y
        elseif kind == 16 then v = x / y
        elseif kind == 17 then v = x % y
        elseif kind == 18 then v = x ^ y
        else v = x .. y end
        local prev = S[top - 1]
        S[top] = nil
        S[top - 1] = prev + v
        top = top - 1
        pc = pc + 12
                                    elseif op == 194 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]]
        local ad = C[pc + 4]
        local kd = C[pc + 5]
        local a
        if ad > 0 then a = S[base + ad] else a = U[-ad + 4].v end
        local k2
        if kd > 0 then k2 = S[base + kd] else k2 = K[-kd] end
        local v = a * t[k2]
        if C[pc + 3] == 0 then
            t[k] = t[k] - v
        else
            t[k] = t[k] + v
        end
        pc = pc + 40
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                end
                            end
                        end
                    end
                else
                    if op < 219 then
                        if op < 199 then
                            if op == 197 then
        local r = base + C[pc + 1]
        local n = C[pc + 2]
        for i = r, r + n - 1 do
            S[i] = nil
        end
        pc = pc + 4
                            elseif op == 195 then
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            local var = base + C[pc + 2]
            local body = C[pc + 3]
            local bt = base + C[body + 1]
            if bt ~= var and (bt < r or bt > r + 2) and
               type(S[bt]) == "table" then
                trace[1] = body
                local val = C[body + 17] == 1
                local tb = S[bt]
                local j = idx
                local last = idx - step
                if step > 0 then
                    while j <= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        tb[j] = val
                        last = j
                        j = j + step
                    end
                else
                    while j >= limit do
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                        tb[j] = val
                        last = j
                        j = j + step
                    end
                end
                S[var] = last
                S[r] = last
                pc = pc + 4
            else
                S[r] = idx
                S[var] = idx
                local t = S[bt]
                t[idx] = C[body + 17] == 1
            end
        else
            pc = pc + 4
        end
                            elseif op == 196 then
        local dest = base + C[pc + 1]
        local b = S[base + C[pc + 3]]
        local c = S[base + C[pc + 4]]
        local d = S[base + C[pc + 5]]
        S[dest] = K[C[pc + 2]] * b * c + d
        pc = pc + 32
                            elseif op == 198 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]] + K[C[pc + 3]]
        top = top + 1
        S[top] = t[k]
        pc = pc + 20
                            else
                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                            end
                        else
                            if op < 215 then
                                if op < 211 then
                                    if op < 207 then
                                        if op < 203 then
                                            if op < 201 then
                                                if op == 199 then
        local a = S[top]
        local b = S[top - 1]
        local c = S[top - 2]
        S[top] = nil
        S[top - 1] = nil
        S[top - 2] = nil
        S[base + C[pc + 1]] = c + (b * a)
        top = top - 3
        pc = pc + 12
                                                elseif op == 200 then
        local td = C[pc + 1]
        local t
        if td > 0 then t = S[base + td] else t = U[-td + 4].v end
        local kd = C[pc + 2]
        local k
        if kd > 0 then k = S[base + kd] else k = K[-kd] end
        local vd = C[pc + 3]
        local v
        if vd > 0 then v = S[base + vd] else v = K[-vd] end
        local x = t[k]
        local kind = C[pc + 4]
        local res
        if kind == 23 then res = x == v
        elseif kind == 24 then res = x ~= v
        elseif kind == 25 then res = cmp_lt(x, v)
        elseif kind == 26 then res = cmp_le(x, v)
        elseif kind == 27 then res = cmp_gt(x, v)
        elseif kind == 28 then res = cmp_ge(x, v)
        else error("bad compare kind", 0) end
        if res then pc = pc + 24 else pc = C[pc + 5] end
                                                else
                                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                end
                                            else
                                                if op == 201 then
        local dest = base + C[pc + 1]
        local a = S[base + C[pc + 2]]
        local b = S[base + C[pc + 3]]
        local c = S[base + C[pc + 4]]
        S[dest] = (a - b) + c
        pc = pc + 24
                                                elseif op == 202 then
        local x = S[base + C[pc + 1]] + S[base + C[pc + 2]]
        local v = K[C[pc + 3]]
        local kind = C[pc + 4]
        local res
        if kind == 23 then res = x == v
        elseif kind == 24 then res = x ~= v
        elseif kind == 25 then res = cmp_lt(x, v)
        elseif kind == 26 then res = cmp_le(x, v)
        elseif kind == 27 then res = cmp_gt(x, v)
        elseif kind == 28 then res = cmp_ge(x, v)
        else error("bad compare kind", 0) end
        if res then pc = pc + 24 else pc = C[pc + 5] end
                                                else
                                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                                end
                                            end
                                        else
                                            if op == 203 then
        local t = S[base + C[pc + 1]]
        local k1 = S[base + C[pc + 2]]
        local k2 = S[base + C[pc + 3]]
        top = top + 1
        S[top] = t[k1][k2]
        pc = pc + 20
                                            elseif op == 205 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]] + K[C[pc + 3]]
        top = top + 1
        S[top] = t[k]
        local u = C[pc + 4]
        local f = U[u + 4].v
        local a = S[base + C[pc + 5]]
        local b = S[base + C[pc + 6]]
        local nres = C[pc + 7]
        local fci = closure_info[f]
        if fci and not fci[1].isvararg then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = a
            S[fpos + 1] = b
            local cmax = cp.maxreg
            for j = 3, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 40
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = fci[2]
            frame.cl = f
            frame.line = nil
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = fci[2]
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        else
            local r = f(a, b)
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + 40
        end
                                            elseif op == 204 then
        local a = S[top]
        local b = S[top - 1]
        local c = S[top - 2]
        S[top] = nil
        S[top - 1] = nil
        S[top - 2] = nil
        S[base + C[pc + 1]] = c + (b * a)
        top = top - 3
        local r = base + C[pc + 2]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 3]] = idx
            pc = C[pc + 4]
        else
            pc = pc + 16
        end
                                            elseif op == 206 then
        local denom = S[top]
        local num = S[top - 1]
        local q = num / denom
        local v = S[top - 2]
        local t = S[top - 3]
        S[top] = nil
        S[top - 1] = nil
        S[top - 2] = nil
        S[top - 3] = nil
        S[base + C[pc + 1]] = t + v * q
        top = top - 4
        local r = base + C[pc + 2]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 3]] = idx
            pc = C[pc + 4]
        else
            pc = pc + 20
        end
                                            else
                                                error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                            end
                                        end
                                    else
                                        if op == 210 then
        local d = base + C[pc + 1]
        local s = base + C[pc + 2]
        local v = S[s]
        S[d] = v * v + K[C[pc + 3]]
        pc = pc + 24
                                        elseif op == 209 then
        local a = base + C[pc + 1]
        local b = base + C[pc + 2]
        S[a] = (S[a] + S[b] * K[C[pc + 4]]) % K[C[pc + 3]]
        pc = pc + 32
                                        elseif op == 208 then
        local q = K[C[pc + 1]] / S[top]
        local v = S[top - 1]
        local t = S[top - 2]
        S[top] = nil
        S[top - 1] = nil
        S[top - 2] = nil
        S[base + C[pc + 2]] = t + v * q
        top = top - 3
        local r = base + C[pc + 3]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 4]] = idx
            pc = C[pc + 5]
        else
            pc = pc + 20
        end
                                        elseif op == 207 then
        S[top] = K[C[pc + 1]] / S[top]
        pc = pc + 4
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    end
                                else
                                    if op == 211 then
        local d = base + C[pc + 1]
        local n = base + C[pc + 2]
        local den = base + C[pc + 3]
        S[d] = S[d] + S[n] / (K[C[pc + 4]] + S[den])
        pc = pc + 32
                                    elseif op == 212 then
        local n = C[pc + 1]
        local start = top - n + 1
        local all = true
        for i = start, top do
            local tv = type(S[i])
            if tv ~= "string" and tv ~= "number" then
                all = false
                break
            end
        end
        if all then
            local v = tconcat(S, "", start, top)
            for i = start + 1, top do S[i] = nil end
            S[start] = v
            top = start
        else
            local i = top
            while i > start do
                local b = S[i]
                local a = S[i - 1]
                S[i - 1] = a .. b
                i = i - 1
            end
            top = start
        end
        pc = pc + 4
                                    elseif op == 213 then
        local t = S[base + C[pc + 1]]
        local v = S[top]
        S[top] = nil
        top = top - 1
        t[#t + 1] = v
        pc = pc + 4
                                    elseif op == 214 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]]
        local a = S[base + C[pc + 3]]
        local b = S[base + C[pc + 4]]
        if C[pc + 5] == 13 then
            t[k] = t[k] + a * b
        else
            t[k] = t[k] - a * b
        end
        pc = pc + 48
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                end
                            else
                                if op == 218 then
        local t = S[base + C[pc + 1]]
        local v = S[base + C[pc + 2]]
        local idx = S[base + C[pc + 3]]
        t[K[C[pc + 4]] .. idx] = v
        pc = pc + 32
                                elseif op == 217 then
        local d = base + C[pc + 1]
        local t = S[base + C[pc + 2]]
        local idx = S[base + C[pc + 3]]
        S[d] = S[d] + t[K[C[pc + 4]] .. idx]
        pc = pc + 32
                                elseif op == 216 then
        local ti
        if p.tc_pc == pc then ti = p.tc or nil
        else ti = AL.tc_info(p, pc) end
        if ti then
            local ok, npc, nb = AL.tc_run(ti, S, base, instructionBudget, trace)
            instructionBudget = nb
            if ok then
                AL.tc_hits = AL.tc_hits + 1
                pc = npc
            else
                S[base + C[pc + 1]] = {
                    K[C[pc + 2]], K[C[pc + 3]], K[C[pc + 4]],
                }
                pc = pc + 44
            end
        else
            S[base + C[pc + 1]] = {
                K[C[pc + 2]], K[C[pc + 3]], K[C[pc + 4]],
            }
            pc = pc + 44
        end
                                elseif op == 215 then
        local t = S[base + C[pc + 1]]
        local idx = C[pc + 2]
        t[idx] = K[C[pc + 3]]
        t[idx + 1] = K[C[pc + 4]]
        t[idx + 2] = K[C[pc + 5]]
        pc = pc + 36
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            end
                        end
                    else
                        if op < 234 then
                            if op < 230 then
                                if op < 223 then
                                    if op == 220 then
        local td = C[pc + 1]
        local t
        if td > 0 then t = S[base + td] else t = U[-td + 4].v end
        local kd = C[pc + 2]
        local k = S[base + kd]
        local vd = C[pc + 3]
        local v = (vd > 0) and S[base + vd] or K[-vd]
        local kind = C[pc + 4]
        local step = K[C[pc + 6]]
        local add = C[pc + 7] == 13
        if type(t) == "table" and getmetatable(t) == nil and
           type(v) == "number" and type(step) == "number" and
           type(k) == "number" then
            -- Plain numeric scan: finish the remaining iterations in one
            -- host loop. A non-number element leaves the pc on this
            -- instruction so the ordinary one-step path (with its guest line
            -- and metamethods) handles that element.
            local exitpc = C[pc + 5]
            while true do
                local x = t[k]
                if type(x) ~= "number" then
                    S[base + kd] = k
                    break
                end
                local res
                if kind == 23 then res = x == v
                elseif kind == 24 then res = x ~= v
                elseif kind == 25 then res = x < v
                elseif kind == 26 then res = x <= v
                elseif kind == 27 then res = x > v
                else res = x >= v end
                if not res then
                    S[base + kd] = k
                    pc = exitpc
                    break
                end
                if instructionBudget then
                    instructionBudget = instructionBudget - 1
                    if instructionBudget <= 0 then
                        error("instruction limit exceeded", 0)
                    end
                end
                if add then k = k + step else k = k - step end
                S[base + kd] = k
            end
        else
            local x = t[k]
            local res
            if kind == 23 then res = x == v
            elseif kind == 24 then res = x ~= v
            elseif kind == 25 then res = cmp_lt(x, v)
            elseif kind == 26 then res = cmp_le(x, v)
            elseif kind == 27 then res = cmp_gt(x, v)
            else res = cmp_ge(x, v) end
            if res then
                if add then
                    S[base + kd] = k + step
                else
                    S[base + kd] = k - step
                end
            else
                pc = C[pc + 5]
            end
        end
                                    elseif op == 222 then
        local g = e[K[C[pc + 1]]]
        local f = g[K[C[pc + 2]]]
        local ad = C[pc + 3]
        local a = (ad > 0) and S[base + ad] or K[-ad]
        if type(f) == "function" and not closure_info[f] and not special_native[f] then
            last_native_fn = f
            local r = f(a)
            top = top + 1
            S[top] = r
            pc = pc + 20
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 9]] = top
            top = top + 1
            S[top] = a
            pc = pc + 16
        end
                                    elseif op == 221 then
        -- `v`/`b` name the first assignment's
        -- operands, `x`/`y` the second one, so
        -- runtime errors keep the right guest
        -- name (see format_runtime_error).
        local li
        if p.loop221_pc == pc then
            li = p.loop221 or nil
        else
            li = loop221_info(p, pc)
        end
        local ok, nidx, nacc, nbudget, npc
        if li then
            ok, nidx, nacc, nbudget, npc =
                run_loop221(li, S, base, instructionBudget)
        end
        if ok then
            S[base + li.reg] = nidx
            if li.acc then S[base + li.acc] = nacc end
            instructionBudget = nbudget
            pc = npc
            loop221_hits = loop221_hits + 1
        else
            local a1 = base + C[pc + 1]
            local v = S[a1]
            local b = K[C[pc + 2]]
            S[a1] = v + b
            local a2 = base + C[pc + 3]
            local x = S[a2]
            local y = S[base + C[pc + 4]]
            S[a2] = x + y
            pc = pc + 32
        end
                                    elseif op == 219 then
        local d1 = base + C[pc + 1]
        local d2 = base + C[pc + 2]
        local s1 = base + C[pc + 3]
        local s2 = base + C[pc + 4]
        local v1 = S[s1]
        local v2 = S[s2]
        S[d1] = v1 * v1
        S[d2] = v2 * v2
        pc = pc + 32
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                else
                                    if op < 226 then
                                        if op == 223 then
        local g = e[K[C[pc + 1]]]
        local f = g[K[C[pc + 2]]]
        local ad1 = C[pc + 3]
        local ad2 = C[pc + 4]
        local a1 = (ad1 > 0) and S[base + ad1] or K[-ad1]
        local a2 = (ad2 > 0) and S[base + ad2] or K[-ad2]
        if type(f) == "function" and not closure_info[f] and not special_native[f] then
            last_native_fn = f
            local r = f(a1, a2)
            top = top + 1
            S[top] = r
            pc = pc + 24
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 9]] = top
            top = top + 1
            S[top] = a1
            top = top + 1
            S[top] = a2
            pc = pc + 20
        end
                                        elseif op == 224 then
        local zi = base + C[pc + 1]
        local k = K[C[pc + 2]]
        local b = S[base + C[pc + 3]]
        local c = S[base + C[pc + 4]]
        local d = S[base + C[pc + 5]]
        S[zi] = k * b * c + d
        local zr = base + C[pc + 6]
        local zr2 = S[base + C[pc + 7]]
        local zi2 = S[base + C[pc + 8]]
        local cr = S[base + C[pc + 9]]
        S[zr] = (zr2 - zi2) + cr
        pc = pc + 56
                                        elseif op == 225 then
        local t = S[base + C[pc + 1]]
        local ir = base + C[pc + 2]
        local jr = base + C[pc + 3]
        local i = S[ir]
        local j = S[jr]
        local a = t[j]
        local b = t[i]
        t[j] = b
        t[i] = a
        S[ir] = i + K[C[pc + 4]]
        S[jr] = j - K[C[pc + 5]]
        pc = pc + 96
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    else
                                        if op == 228 then
        local g = e[K[C[pc + 1]]]
        local f = g[K[C[pc + 2]]]
        local c1, c2, c3 = C[pc + 3], C[pc + 4], C[pc + 5]
        local a1 = (c1 > 0) and S[base + c1] or K[-c1]
        local a2 = (c2 > 0) and S[base + c2] or K[-c2]
        local a3 = (c3 > 0) and S[base + c3] or K[-c3]
        if type(f) == "function" and not closure_info[f] and not special_native[f] then
            last_native_fn = f
            local r = f(a1, a2, a3)
            top = top + 1
            S[top] = r
            pc = pc + 28
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 9]] = top
            top = top + 1
            S[top] = a1
            top = top + 1
            S[top] = a2
            top = top + 1
            S[top] = a3
            pc = pc + 24
        end
                                        elseif op == 229 then
        local g = e[K[C[pc + 1]]]
        local f = g[K[C[pc + 2]]]
        local kind = C[pc + 4]
        local ld = C[pc + 5]
        local rd = C[pc + 6]
        local x = (ld > 0) and S[base + ld] or K[-ld]
        local y = (rd > 0) and S[base + rd] or K[-rd]
        local arg
        if kind == 13 then arg = x + y
        elseif kind == 14 then arg = x - y
        elseif kind == 15 then arg = x * y
        elseif kind == 16 then arg = x / y
        elseif kind == 17 then arg = x % y
        elseif kind == 18 then arg = x ^ y
        else arg = x .. y end
        if type(f) == "function" and not closure_info[f] and not special_native[f] then
            last_native_fn = f
            top = top + 1
            S[top] = f(arg)
            pc = pc + C[pc + 3]
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 9]] = top
            top = top + 1
            S[top] = arg
            pc = pc + C[pc + 3] - 4
        end
                                        elseif op == 227 then
        local d = base + C[pc + 1]
        local t = S[base + C[pc + 2]]
        local k = S[base + C[pc + 3]]
        S[d] = S[d] + t[k][K[C[pc + 4]]]
        pc = pc + 28
                                        elseif op == 226 then
        local t = S[base + C[pc + 1]]
        local k = S[base + C[pc + 2]]
        top = top + 1
        S[top] = t[k][K[C[pc + 3]]]
        pc = pc + 16
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    end
                                end
                            else
                                if op == 231 then
        local f = e[K[C[pc + 1]]]
        local a = S[base + C[pc + 2]]
        local nres = C[pc + 4]
        local fci = closure_info[f]
        if fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = a
            local cmax = cp.maxreg
            for j = 2, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 16
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif not fci and not special_native[f] and type(f) == "function" and
               (nres == 0 or nres == 1) then
            last_native_fn = f
            local r = f(a)
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + 16
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 5]] = top
            top = top + 1
            S[top] = a
            pc = pc + 12
        end
                                elseif op == 233 then
        local kind = C[pc + 2]
        local rk = C[pc + 4]
        local x = S[base + C[pc + 9]]
        local y = (rk == 1) and K[C[pc + 10]]
                  or S[base + C[pc + 10]]
        local arg
        if kind == 13 then arg = x + y
        elseif kind == 14 then arg = x - y
        elseif kind == 15 then arg = x * y
        elseif kind == 16 then arg = x / y
        elseif kind == 17 then arg = x % y
        else arg = x ^ y end
        local f = U[C[pc + 1] + 4].v
        local nres = C[pc + 7]
        local fci = closure_info[f]
        local sri
        local tv
        if f == cur.cl and (nres == 0 or nres == 1) then
            if type(arg) == "number" then
                sri = p.selfrec
                if sri == nil then sri = AL.selfrec_info(p) or false end
            end
            if not sri then
                local ti = p.tree_tier
                if ti == nil then ti = AL.tree_tier_info(p) or false end
                if ti then
                    local v
                    v, instructionBudget = AL.tree_run(ti, arg, limDepth,
                        instructionBudget, fi)
                    if v ~= AL.BAIL then tv = v end
                end
            end
        end
        if sri then
            local v
            v, instructionBudget = AL.selfrec_run(sri, arg, limDepth,
                instructionBudget)
            AL.selfrec_hits = AL.selfrec_hits + 1
            if nres == 1 then
                top = top + 1
                S[top] = v
            end
            pc = pc + 24
        elseif tv ~= nil then
            AL.tree_hits = AL.tree_hits + 1
            if nres == 1 then
                top = top + 1
                S[top] = tv
            end
            pc = pc + 24
        elseif fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = arg
            local cmax = cp.maxreg
            for j = 2, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 24
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif not fci and not special_native[f] and type(f) == "function" and
               (nres == 0 or nres == 1) then
            last_native_fn = f
            local r = f(arg)
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + 24
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 5]] = top
            top = top + 1
            S[top] = arg
            pc = pc + 20
        end
                                elseif op == 230 then
        if S[base + C[pc + 1]] ~= nil then
            pc = C[pc + 2]
        else
            pc = pc + (C[pc + 3] > 0 and C[pc + 3] or 8)
        end
                                elseif op == 232 then
        local f = e[K[C[pc + 1]]]
        local a = S[base + C[pc + 2]]
        local b = S[base + C[pc + 3]]
        local nres = C[pc + 4]
        local fci = closure_info[f]
        if not fci and special_native[f] == 7 and nres == 0 then
            -- `setmetatable(t, mt)` as a statement: call the host function
            -- directly instead of the generic native path.
            special_native.setmt(a, b)
            pc = pc + 20
        elseif fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local fpos = top + 1
            S[fpos] = a
            S[fpos + 1] = b
            local cmax = cp.maxreg
            for j = 3, cmax do S[fpos + j - 1] = nil end
            cur.pc = pc + 20
            cur.line = p.lines and p.lines[pc]
            frames[fi] = cur
            local nfree = free_frame_count
            local frame
            if nfree > 0 then
                frame = free_frames[nfree]
                free_frames[nfree] = nil
                free_frame_count = nfree - 1
            else
                frame = {}
            end
            local cenv = fci[2]
            if fci[3] and getfenv then cenv = getfenv(f) end
            frame.p = cp
            frame.ups = fci
            frame.base = fpos
            frame.pc = 1
            frame.ret_sp = top
            frame.wanted = nres
            frame.va = nil
            frame.env = cenv
            frame.cl = f
            frame.line = nil
            frame.callpc = pc
            cur = frame
            fi = fi + 1
            frames[fi] = cur
            trace.cur = cur
            trace.fi = fi
            p = cp
            C = cp.code
            K = cp.consts
            U = fci
            e = cenv
            base = fpos - 1
            maxreg = cmax
            va = nil
            pc = cp.entry or 1
            top = fpos + cmax - 1
        elseif not fci and not special_native[f] and type(f) == "function" and
               (nres == 0 or nres == 1) then
            last_native_fn = f
            local r = f(a, b)
            if nres == 1 then top = top + 1; S[top] = r end
            pc = pc + 20
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 5]] = top
            top = top + 1
            S[top] = a
            top = top + 1
            S[top] = b
            pc = pc + 16
        end
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            end
                        else
                            if op < 238 then
                                if op == 234 then
        -- `return f(a, b, c)` for an
        -- upvalue f: evaluate the three
        -- arguments first, since the
        -- relocation overwrites their
        -- registers, then switch the
        -- frame in place.
        local a1, a2, a3
        for i = 1, 3 do
            local at = pc + 8 + (i - 1) * 3
            local kind = C[at]
            local v
            if kind == 0 then
                v = S[base + C[at + 1]]
            elseif kind == 1 then
                v = K[C[at + 1]]
            else
                local d1, d2 = C[at + 1], C[at + 2]
                local x = (d1 > 0) and S[base + d1] or K[-d1]
                local y = (d2 > 0) and S[base + d2] or K[-d2]
                if kind == 13 then v = x + y
                elseif kind == 14 then v = x - y
                elseif kind == 15 then v = x * y
                elseif kind == 16 then v = x / y
                elseif kind == 17 then v = x % y
                elseif kind == 18 then v = x ^ y
                else v = x .. y end
            end
            if i == 1 then a1 = v
            elseif i == 2 then a2 = v
            else a3 = v end
        end
        local f = U[C[pc + 1] + 4].v
        local fci = closure_info[f]
        if limArgs and limArgs < 3 then
            error("too many arguments", 0)
        end
        if fci and not fci[1].isvararg and
           (not limDepth or fi < limDepth) then
            local cp = fci[1]
            local cmax = cp.maxreg
            S[base + 1] = a1
            if cmax >= 2 then S[base + 2] = a2 end
            if cmax >= 3 then S[base + 3] = a3 end
            for j = 4, cmax do S[base + j] = nil end
            if f == cur.cl then
                -- Self tail call: the frame already holds this prototype,
                -- upvalues, environment and stack region. Only the
                -- parameters, the call-site annotation and the entry pc
                -- change; every other frame field is already correct.
                local tl = tail_loop_info(cp)
                if tl and tl.pc == pc and type(a1) == "number" and
                   type(a2) == "number" and type(a3) == "number" then
                    local n1, n2, n3 = a1, a2, a3
                    local ec, ek = cp.code, cp.consts
                    local ra, rb, cmp = tl.ra, tl.rb, tl.cmp
                    -- Idiomatic accumulator tail loop `loop(i + 1, n, acc + i)`:
                    -- pure scalars, no per-iteration decode. The generic loop
                    -- below then breaks on its first compare.
                    if cmp == 27 and ec[pc + 8] == 13 and ec[pc + 9] == 1 and
                       ec[pc + 10] < 0 and ek[-ec[pc + 10]] == 1 and
                       ec[pc + 11] == 0 and ec[pc + 12] == 2 and
                       ec[pc + 14] == 13 and ec[pc + 15] == 3 and
                       ec[pc + 16] == 1 then
                        local i, n, acc = n1, n2, n3
                        while i <= n do
                            acc = acc + i
                            i = i + 1
                            if instructionBudget then
                                instructionBudget = instructionBudget - 2
                                if instructionBudget <= 0 then
                                    error("instruction limit exceeded", 0)
                                end
                            end
                        end
                        n1, n2, n3 = i, n, acc
                    end
                    while true do
                        S[base + 1] = n1
                        S[base + 2] = n2
                        S[base + 3] = n3
                        local x, y = S[base + ra], S[base + rb]
                        local stop
                        if cmp == 23 then stop = x == y
                        elseif cmp == 24 then stop = x ~= y
                        elseif cmp == 25 then stop = x < y
                        elseif cmp == 26 then stop = x <= y
                        elseif cmp == 27 then stop = x > y
                        else stop = x >= y end
                        if stop then break end
                        local q1, q2, q3
                        for i = 1, 3 do
                            local at = pc + 8 + (i - 1) * 3
                            local kind = ec[at]
                            local v
                            if kind == 0 then
                                v = S[base + ec[at + 1]]
                            elseif kind == 1 then
                                v = ek[ec[at + 1]]
                            else
                                local d1, d2 = ec[at + 1], ec[at + 2]
                                local dx = (d1 > 0) and S[base + d1] or ek[-d1]
                                local dy = (d2 > 0) and S[base + d2] or ek[-d2]
                                if kind == 13 then v = dx + dy
                                elseif kind == 14 then v = dx - dy
                                elseif kind == 15 then v = dx * dy
                                elseif kind == 16 then v = dx / dy
                                elseif kind == 17 then v = dx % dy
                                elseif kind == 18 then v = dx ^ dy
                                else v = dx .. dy end
                            end
                            if i == 1 then q1 = v
                            elseif i == 2 then q2 = v
                            else q3 = v end
                        end
                        n1, n2, n3 = q1, q2, q3
                        if instructionBudget then
                            instructionBudget = instructionBudget - 2
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                    end
                    tail_loop_hits = tail_loop_hits + 1
                end
                cur.pc = 1
                cur.line = nil
                cur.callpc = pc
                cur.callerp = p
                top = base + cmax
                pc = cp.entry or 1
            else
                local cenv = fci[2]
                if fci[3] and getfenv then cenv = getfenv(f) end
                cur.p = cp
                cur.ups = fci
                cur.base = base + 1
                cur.pc = 1
                cur.va = nil
                cur.env = cenv
                cur.cl = f
                cur.line = nil
                cur.callpc = pc

                cur.callerp = p
                p = cp
                C = cp.code
                K = cp.consts
                U = fci
                e = cenv
                maxreg = cmax
                top = base + cmax
                pc = cp.entry or 1
            end
        else
            top = top + 1
            S[top] = f
            S[base + C[pc + 3]] = top
            top = top + 1
            S[top] = a1
            top = top + 1
            S[top] = a2
            top = top + 1
            S[top] = a3
            pc = pc + C[pc + 2] - 4
        end
                                elseif op == 236 then
        -- `acc = acc + t1[i][k] *
        -- t2[k][j]` plus the numeric-for
        -- step. Both two-level reads
        -- happen in source order and
        -- never touch the expression
        -- stack.
        local acc = base + C[pc + 1]
        local t1 = S[base + C[pc + 2]]
        local t2 = S[base + C[pc + 3]]
        local i = S[base + C[pc + 4]]
        local k1 = S[base + C[pc + 5]]
        local k2 = S[base + C[pc + 6]]
        local j = S[base + C[pc + 7]]
        local accv = S[acc]
        local r = base + C[pc + 8]
        local step = S[r + 2]
        local limit = S[r + 1]
        -- Plain numeric arrays: run the remaining `acc + t1[i][k] * t2[k][j]`
        -- iterations in host code, with `t1[i]` hoisted. The accumulator and
        -- the loop registers end up exactly where the fused body leaves them;
        -- a non-table or non-number read writes the accumulated value back and
        -- lets the ordinary body (with its error) run that iteration.
        local matrix_done = false
        if type(accv) == "number" and type(t1) == "table" and
           type(t2) == "table" and getmetatable(t1) == nil and
           getmetatable(t2) == nil and type(i) == "number" and
           type(j) == "number" and C[pc + 5] == C[pc + 9] and
           C[pc + 6] == C[pc + 9] then
            local row = t1[i]
            if type(row) == "table" and getmetatable(row) == nil then
                local k = S[r]
                while true do
                    local row2 = t2[k]
                    if type(row2) ~= "table" or getmetatable(row2) ~= nil then
                        break
                    end
                    local x = row[k]
                    local y = row2[j]
                    if type(x) ~= "number" or type(y) ~= "number" then
                        break
                    end
                    accv = accv + x * y
                    local idx = k + step
                    if (step > 0 and idx <= limit) or
                       (step < 0 and idx >= limit) then
                        k = idx
                        if instructionBudget then
                            instructionBudget = instructionBudget - 1
                            if instructionBudget <= 0 then
                                error("instruction limit exceeded", 0)
                            end
                        end
                    else
                        S[acc] = accv
                        S[r] = idx
                        S[base + C[pc + 9]] = idx
                        pc = pc + C[pc + 11]
                        matrix_done = true
                        break
                    end
                end
                if not matrix_done then
                    -- A read was not a numeric table element: keep the
                    -- accumulator and the loop index so the fitted body below
                    -- raises the guest error for this iteration.
                    S[acc] = accv
                    S[r] = k
                    S[base + C[pc + 9]] = k
                    k1 = k
                    k2 = k
                end
            end
        end
        if not matrix_done then
        local x = t1[i][k1]
        local y = t2[k2][j]
        S[acc] = accv + x * y
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 9]] = idx
            local nxt = C[pc + 10]
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + C[pc + 11]
        end
        end
                                elseif op == 237 then
        -- `dx = x[j] - x[i]`,
        -- `dy`, `dz`, and
        -- `d2 = dx*dx + dy*dy +
        -- dz*dz` in one dispatch.
        -- The reads stay in source
        -- order.
        local xr = base + C[pc + 1]
        local yr = base + C[pc + 2]
        local zr = base + C[pc + 3]
        local ii = S[base + C[pc + 4]]
        local jj = S[base + C[pc + 5]]
        local x = S[xr]
        local dx = x[jj] - x[ii]
        local y = S[yr]
        local dy = y[jj] - y[ii]
        local z = S[zr]
        local dz = z[jj] - z[ii]
        S[base + C[pc + 6]] = dx
        S[base + C[pc + 7]] = dy
        S[base + C[pc + 8]] = dz
        S[base + C[pc + 9]] =
            dx * dx + dy * dy + dz * dz
        pc = pc + C[pc + 10]
                                elseif op == 235 then
        -- `acc = acc + t1[k] * t2[k][j]`
        -- followed by the numeric-for
        -- step. The reads stay in
        -- source order; nothing touches
        -- the expression stack.
        local acc = base + C[pc + 1]
        local t1 = S[base + C[pc + 2]]
        local t2 = S[base + C[pc + 3]]
        local k = S[base + C[pc + 4]]
        local j = S[base + C[pc + 5]]
        local accv = S[acc]
        local a = t1[k]
        local v = t2[k][j]
        S[acc] = accv + a * v
        local r = base + C[pc + 6]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 7]] = idx
            local nxt = C[pc + 8]
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + C[pc + 9]
        end
                                else
                                    error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                end
                            else
                                if op < 242 then
                                    if op == 240 then
        -- `t[k] = ...`: stage the
        -- target table and key.
        local t = S[base + C[pc + 1]]
        S[base + C[pc + 3]] =
            S[base + C[pc + 2]]
        S[base + C[pc + 4]] = t
        pc = pc + 16
                                    elseif op == 241 then
        -- `t[k] = value`, with an
        -- optional CLEARREG between
        -- the push and the store.
        local v = S[base + C[pc + 1]]
        local adv = C[pc + 4]
        if adv == 12 then
            local cs = base + C[pc + 5]
            for i = 0, C[pc + 6] - 1 do
                S[cs + i] = nil
            end
        end
        local t = S[base + C[pc + 2]]
        t[S[base + C[pc + 3]]] = v
        pc = pc + adv
                                    elseif op == 238 then
        -- `vx[i] += dx*inv`,
        -- `vy[i] += dy*inv`,
        -- `vz[i] += dz*inv`, then the
        -- same three subtractions at
        -- `j`, in one dispatch.
        local vx = S[base + C[pc + 1]]
        local vy = S[base + C[pc + 2]]
        local vz = S[base + C[pc + 3]]
        local ii = S[base + C[pc + 4]]
        local jj = S[base + C[pc + 5]]
        local dx = S[base + C[pc + 6]]
        local dy = S[base + C[pc + 7]]
        local dz = S[base + C[pc + 8]]
        local inv = S[base + C[pc + 9]]
        vx[ii] = vx[ii] + dx * inv
        vy[ii] = vy[ii] + dy * inv
        vz[ii] = vz[ii] + dz * inv
        vx[jj] = vx[jj] - dx * inv
        vy[jj] = vy[jj] - dy * inv
        vz[jj] = vz[jj] - dz * inv
        pc = pc + C[pc + 10]
                                    elseif op == 239 then
        -- `A and B`: evaluate the
        -- first comparison, then the
        -- second only if it holds, and
        -- jump once. A false result
        -- goes to the short-circuit
        -- target in one dispatch.
        local cop = C[pc + 3]
        local a = S[base + C[pc + 1]]
        local b
        if C[pc + 4] == 1 then
            b = S[base + C[pc + 2]]
        else
            b = K[C[pc + 2]]
        end
        local v
        if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
        elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
        elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
        elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
        elseif cop == 23 then v = a == b
        else v = a ~= b end
        if not v then
            pc = C[pc + 10]
        else
            cop = C[pc + 7]
            a = S[base + C[pc + 5]]
            if C[pc + 8] == 1 then
                b = S[base + C[pc + 6]]
            else
                b = K[C[pc + 6]]
            end
            if cop == 25 then if type(a) == "number" and type(b) == "number" then v = a < b else v = compare_op(25, a, b) end
            elseif cop == 26 then if type(a) == "number" and type(b) == "number" then v = a <= b else v = compare_op(26, a, b) end
            elseif cop == 27 then if type(a) == "number" and type(b) == "number" then v = a > b else v = compare_op(27, a, b) end
            elseif cop == 28 then if type(a) == "number" and type(b) == "number" then v = a >= b else v = compare_op(28, a, b) end
            elseif cop == 23 then v = a == b
            else v = a ~= b end
            if v then
                pc = C[pc + 9]
            else
                pc = C[pc + 10]
            end
        end
                                    else
                                        error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                    end
                                else
                                    if op < 245 then
                                        if op == 243 then
        -- Clear a scope but keep r.
        local c = base + C[pc + 1]
        local n = C[pc + 2]
        local r = base + C[pc + 3]
        local keep = S[r]
        for i = 0, n - 1 do
            S[c + i] = nil
        end
        if r >= c and r < c + n then
            S[r] = keep
        end
        pc = pc + 12
                                        elseif op == 242 then
        -- `target = target <op> t[constant]`
        local a = base + C[pc + 1]
        local t = S[base + C[pc + 2]]
        local v = t[K[C[pc + 3]]]
        local s = S[a]
        local kind = C[pc + 4]
        if kind == 13 then s = s + v
        elseif kind == 14 then s = s - v
        elseif kind == 15 then s = s * v
        elseif kind == 16 then s = s / v
        elseif kind == 17 then s = s % v
        elseif kind == 18 then s = s ^ v
        else s = s .. v end
        S[a] = s
        pc = pc + 24
                                        elseif op == 244 then
        -- `target = target <op> cell`
        local a = base + C[pc + 1]
        local cell = S[base + C[pc + 2]]
        local v = S[a]
        local kind = C[pc + 4]
        if kind == 13 then v = v + cell.v
        elseif kind == 14 then v = v - cell.v
        elseif kind == 15 then v = v * cell.v
        elseif kind == 16 then v = v / cell.v
        elseif kind == 17 then v = v % cell.v
        elseif kind == 18 then v = v ^ cell.v
        else v = v .. cell.v end
        S[a] = v
        pc = pc + 16
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    else
                                        if op == 248 then
        local kind = C[pc + 1]
        local src = C[pc + 2]
        local key = C[pc + 3]
        local mreg, nres, adv
        if kind <= 3 then
            mreg = C[pc + 3]
            nres = C[pc + 10]
            adv = 12
        else
            mreg = C[pc + 5]
            nres = C[pc + 6]
            adv = 16
        end
        local f
        if kind == 1 then
            f = S[base + src]
        elseif kind == 2 then
            f = U[src + 4].v
        elseif kind == 3 then
            f = e[K[src]]
        elseif kind == 4 or kind == 6 then
            f = S[base + src][K[key]]
        else
            f = U[src + 4].v[K[key]]
        end
        top = top + 1
        if limStack and top > limStack then
            error("stack limit exceeded", 0)
        end
        S[top] = f
        S[base + mreg] = top
        local fpos = top
        local ret_sp = fpos - 1
        local fci = closure_info[f]
        if not fci or special_native[f] or type(f) ~= "function" then
            -- Let the original CALLD handle errors, __call and the special
            -- natives (pcall/error/select/getfenv).
            pc = pc + adv - 4
        else
            local cp = fci[1]
            local cret = cp.crets
            if cret == nil then cret = const_return_info(cp) end
            if cret then
                if instructionBudget then
                    instructionBudget = instructionBudget - cret.cost
                    if instructionBudget <= 0 then
                        error("instruction limit exceeded", 0)
                    end
                end
                local vals, cnt = cret.vals, cret.n
                if limRet and cnt > limRet then
                    error("too many return values", 0)
                end
                top = ret_sp + nres
                if nres >= 1 then S[ret_sp + 1] = vals[1] end
                if nres >= 2 then S[ret_sp + 2] = vals[2] end
                pc = pc + adv
            else
                local t2_done = false
                if nres <= 2 and cp.raw_call ~= false then
                    local ok, ntop, nbudget = try_raw_call(cp, fci, nres, S,
                        fpos, ret_sp, nil, nil, limDepth, fi,
                        instructionBudget, limRet)
                    if ok then
                        top = ntop
                        instructionBudget = nbudget
                        pc = pc + adv
                        t2_done = true
                    end
                end
                if not t2_done and (tier2_enabled or tier2_auto) and
                   cp.tier2 ~= false and
                   (nres == 0 or nres == 1 or nres == 2) then
                    local ok, r1, r2, used = tier2_try(cp, fci, 0, nres,
                        nil, nil, nil, nil, nil, nil, nil, nil, instructionBudget)
                    if ok then
                        if instructionBudget then
                            instructionBudget = instructionBudget - (used or 0)
                        end
                        top = ret_sp + nres
                        if nres >= 1 then S[ret_sp + 1] = r1 end
                        if nres >= 2 then S[ret_sp + 2] = r2 end
                        pc = pc + adv
                        t2_done = true
                    end
                end
                if not t2_done then
                    if limDepth and fi >= limDepth then
                        pc = pc + adv - 4
                    else
                        local cmax = cp.maxreg
                        cur.pc = pc + adv
                        cur.line = p.lines and p.lines[pc]
                        frames[fi] = cur
                        local nfree = free_frame_count
                        local frame
                        if nfree > 0 then
                            frame = free_frames[nfree]
                            free_frames[nfree] = nil
                            free_frame_count = nfree - 1
                        else
                            frame = {}
                        end
                        local cenv = fci[2]
                        if fci[3] and getfenv then cenv = getfenv(f) end
                        frame.p = cp
                        frame.ups = fci
                        frame.base = fpos
                        frame.pc = 1
                        frame.ret_sp = ret_sp
                        frame.wanted = nres
                        frame.va = nil
                        frame.env = cenv
                        frame.cl = f
                        frame.line = nil
                        frame.callpc = pc
                        cur = frame
                        fi = fi + 1
                        frames[fi] = cur
                        trace.cur = cur
                        trace.fi = fi
                        p = cp
                        C = cp.code
                        K = cp.consts
                        U = fci
                        e = cenv
                        base = fpos - 1
                        maxreg = cmax
                        va = nil
                        pc = cp.entry or 1
                        top = fpos + cmax - 1
                        for j = 1, cmax do S[fpos + j - 1] = nil end
                        if cp.vararg_arg then
                            S[fpos + cp.vararg_arg - 1] = { n = 0 }
                        end
                    end
                end
            end
        end
                                        elseif op == 247 then
        -- numeric `for` step plus
        -- `target = target + upvalue`
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local a = base + C[b + 1]
            S[a] = S[a] + U[C[b + 2] + 4].v
            local nxt = b + 16
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + 4
        end
                                        elseif op == 246 then
        -- `target = target <op> upvalue`
        local a = base + C[pc + 1]
        local uv = U[C[pc + 2] + 4]
        local v = S[a]
        local kind = C[pc + 4]
        if kind == 13 then v = v + uv.v
        elseif kind == 14 then v = v - uv.v
        elseif kind == 15 then v = v * uv.v
        elseif kind == 16 then v = v / uv.v
        elseif kind == 17 then v = v % uv.v
        elseif kind == 18 then v = v ^ uv.v
        else v = v .. uv.v end
        S[a] = v
        pc = pc + 16
                                        elseif op == 245 then
        -- numeric `for` step plus
        -- `target = target + cell`
        local r = base + C[pc + 1]
        local step = S[r + 2]
        local limit = S[r + 1]
        local idx = S[r] + step
        if (step > 0 and idx <= limit) or
           (step < 0 and idx >= limit) then
            S[r] = idx
            S[base + C[pc + 2]] = idx
            local b = C[pc + 3]
            trace[1] = b
            local a = base + C[b + 1]
            local cell = S[base + C[b + 2]]
            S[a] = S[a] + cell.v
            local nxt = b + 16
            if nxt ~= pc then pc = nxt end
        else
            pc = pc + 4
        end
                                        else
                                            error(op >= 52 and "bad fused bytecode" or "bad bytecode", 0)
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end

-- LuaJIT 2.1 has an intermittent miscompile in the fused comparison path
-- (observed as e.g. "0.5 > -1" returning false after a large fuzz run).
-- Keep comparisons on the base opcodes when a LuaJIT runtime is present;
-- plain Lua hosts can still use the fused forms.
local has_jit = type(jit) == "table" and (jit.status == nil or jit.status() == true)

local function custom_loadstring(source, env, opts)
    if type(source) ~= "string" then
        return nil, "script must be a string"
    end
    if env == nil then
        env = {}
    elseif type(env) ~= "table" then
        return nil, "environment must be a table"
    end
    if opts ~= nil and type(opts) ~= "table" then
        return nil, "options must be a table"
    end

    local limits = {}
    for k, v in pairs(DEFAULT_LIMITS) do
        limits[k] = v
    end
    if opts then
        for k, v in pairs(opts) do
            if DEFAULT_LIMITS[k] ~= nil then
                if type(v) ~= "number" or v <= 0 or v ~= v then
                    return nil, "option '" .. tostring(k) ..
                        "' must be a positive number"
                end
                limits[k] = v
            end
        end
    end
    if #source > limits.maxSourceBytes then
        return nil, "source exceeds maxSourceBytes"
    end

    local sourceName = "<string>"
    if opts and opts.sourceName ~= nil then
        if type(opts.sourceName) ~= "string" then
            return nil, "option 'sourceName' must be a string"
        end
        sourceName = opts.sourceName
    end

    -- Diagnostic/measurement switch: skip the peephole optimizer entirely.
    -- The compacted pre-optimization stream is still valid bytecode (NOPs are
    -- real instructions), so semantics are unchanged; only speed and the
    -- instruction count differ. Used to bisect optimizer bugs and to measure
    -- how much of the benchmark win comes from fusions.
    local no_fuse = (opts and opts.noFuse == true)
    -- Tier 2 is opt-out: `tier2=false` disables it, `tier2=true` runs
    -- immediately, and the default auto mode promotes a prototype only after
    -- it has been called TIER2_HOT times and only if it has a template.
    if opts and opts.tier2 == true then
        tier2_enabled = true
        tier2_auto = false
    elseif opts and opts.tier2 == false then
        tier2_enabled = false
        tier2_auto = false
    else
        tier2_enabled = false
        tier2_auto = true
    end
    -- The compile cache is on by default; `cache=false` opts out. A custom
    -- execution limit bakes different numbers into the prototype, so those
    -- calls skip the cache instead of keying on every limit.
    local cache_enabled = not (opts and opts.cache == false)
    if cache_enabled and opts then
        for k in pairs(opts) do
            if DEFAULT_LIMITS[k] ~= nil then
                cache_enabled = false
                break
            end
        end
    end

    local original_source = source
    -- Runtime locations keep the caller's sourceName verbatim (the documented
    -- API); "@file" / "=name" prefixes are stripped like luaO_chunkid does.
    local displayName = sourceName
    local first_name = str_sub(sourceName, 1, 1)
    if first_name == "@" or first_name == "=" then
        displayName = str_sub(sourceName, 2)
    end
    local syntaxName = chunk_id(sourceName, original_source)

    -- Like luaL_loadfile, ignore a leading `#` line (shebang), keeping the
    -- line numbering intact.
    if str_sub(source, 1, 1) == "#" then
        local nl = str_find(source, "\n", 1, true)
        if nl then
            source = "\n" .. str_sub(source, nl + 1)
        else
            source = "\n"
        end
    end

    local function compile()
        local len = #source
        local pos = 1
        local tk = ""
        local tv = nil
        local tp = 1
        local last_tp = 1

        -- PUC's inclinenumber treats CRLF and LFCR as a single line break.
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

        local function advance()
            last_tp = tp
            skip_space()
            tp = pos
            if pos > len then
                tk = "eof"
                tv = nil
                return
            end

            local c = str_sub(source, pos, pos)

            if c == "_" or (c >= "a" and c <= "z") or
               (c >= "A" and c <= "Z") then
                local name = str_match(source, "^[%a_][%w_]*", pos)
                pos = pos + #name
                tv = name
                if KWS[name] then
                    tk = name
                else
                    tk = "name"
                end
                return
            end

            local b = str_byte(source, pos)
            if (b >= 48 and b <= 57) or
               (c == "." and str_sub(source, pos + 1, pos + 1) >= "0" and
                str_sub(source, pos + 1, pos + 1) <= "9") then
                read_number()
                return
            end

            if c == '"' or c == "'" then
                read_string()
                return
            end

            if c == "[" then
                local content = long_open(pos)
                if content then
                    read_long_string()
                    return
                end
            end

            local c2 = str_sub(source, pos + 1, pos + 1)
            local c3 = str_sub(source, pos + 2, pos + 2)
            if c == "." and c2 == "." and c3 == "." then
                tk = "..."
                tv = "..."
                pos = pos + 3
                return
            end
            if (c == "=" and c2 == "=") or
               (c == "~" and c2 == "=") or
               (c == "<" and c2 == "=") or
               (c == ">" and c2 == "=") or
               (c == "." and c2 == ".") or
               (c == ":" and c2 == ":") then
                tk = c .. c2
                tv = tk
                pos = pos + 2
                return
            end

            if c == "+" or c == "-" or c == "*" or c == "/" or c == "%" or
               c == "^" or c == "#" or c == "<" or c == ">" or c == "=" or
               c == "(" or c == ")" or c == "[" or c == "]" or c == "{" or
               c == "}" or c == ";" or c == ":" or c == "," or c == "." then
                tk = c
                tv = c
                pos = pos + 1
                return
            end

            tv = c
            fail("unexpected character")
        end

        local function accept(kind)
            if tk == kind then
                advance()
                return true
            end
            return false
        end

        local function expect(kind)
            if tk ~= kind then
                fail("'" .. kind .. "' expected")
            end
            advance()
        end

        local all_protos = {}
        local fc

        local function new_fc(parent, isvararg, numparams)
            return {
                parent = parent,
                code = {}, lines = {}, ncode = 0,
                consts = {}, cmap = {}, kcount = 0,
                locals = {}, nlocals = 0,
                upvals = {},
                nextreg = 0, maxreg = 0,
                isvararg = isvararg, numparams = numparams,
                loop_depth = 0, loop_breaks = {},
                blocks = {},
                has_inline = false,
                has_tfor = false,
                inline_sites = {},
                callnames = {}, callnamewhat = {},
                indexnames = {}, indexwhat = {},
                opnames = {},
            }
        end

        local function emit(op, a, b, c)
            local i = fc.ncode + 1
            local co = fc.code
            co[i] = op
            co[i + 1] = a or 0
            co[i + 2] = b or 0
            co[i + 3] = c or 0
            fc.lines[i] = line_of(last_tp)
            fc.ncode = i + 3
            return i
        end

        local function here()
            return fc.ncode + 1
        end

        local function patch_target(ins, target)
            fc.code[ins + 1] = target
        end

        local function patch_b(ins, target)
            fc.code[ins + 2] = target
        end

        -- Labels are block-scoped: a goto may target a label in its own block
        -- or an enclosing one, never inside a nested function (each function
        -- has its own `fc` and therefore its own block stack).
        local function block_open()
            local b = { labels = {}, gotos = {}, tail_label = nil }
            fc.blocks[#fc.blocks + 1] = b
            return b
        end

        -- Close the innermost block. A goto still pending for a label that
        -- ended the block is the `::continue::` shape: jumping there is the
        -- same as leaving the block, so it targets the block end and skips the
        -- scope rule. Everything else moves out to the enclosing block.
        local function block_close()
            local n = #fc.blocks
            local b = fc.blocks[n]
            fc.blocks[n] = nil
            local parent = fc.blocks[n - 1]
            for i = 1, #b.gotos do
                local g = b.gotos[i]
                if b.tail_label == g.name then
                    patch_target(g.pc, here())
                elseif parent then
                    parent.gotos[#parent.gotos + 1] = g
                else
                    error(syntaxName .. ":" .. g.line ..
                          ": syntax error: no visible label '" .. g.name ..
                          "' for <goto> at line " .. g.line, 0)
                end
            end
            return b
        end

        local function patch_nres(ins, nres)
            if fc.code[ins] == VARARG then
                fc.code[ins + 1] = nres
            else
                fc.code[ins + 2] = nres
            end
        end

        -- Drop registers that went out of scope. The VM keeps its register
        -- file in one Lua table, so a stale slot would otherwise be a GC root
        -- (weak tables would keep entries alive past their lexical lifetime).
        local function emit_clearreg(first, last)
            if last >= first then
                emit(FOP.CLEARREG, first, last - first + 1, 0)
            end
        end

        local function addk(v)
            local idx = fc.cmap[v]
            if idx then
                return idx
            end
            idx = fc.kcount + 1
            fc.kcount = idx
            fc.consts[idx] = v
            fc.cmap[v] = idx
            return idx
        end

        local function reserve_reg()
            local r = fc.nextreg + 1
            fc.nextreg = r
            if r > fc.maxreg then
                fc.maxreg = r
            end
            return r
        end

        local function find_local(f, name)
            for i = f.nlocals, 1, -1 do
                local d = f.locals[i]
                if d.name == name then
                    return d
                end
            end
            return nil
        end

        local function mark_captured(desc)
            if desc.captured then
                return
            end
            desc.captured = true
            local f = desc.fc
            local co = f.code
            if desc.cell_pc then
                co[desc.cell_pc] = CELL
            end
            local acc = desc.access
            for i = 1, #acc do
                local p = acc[i]
                local op = co[p]
                if op == GETLOCAL then
                    co[p] = GETCELL
                elseif op == SETLOCAL then
                    co[p] = SETCELL
                end
            end
        end

        local function new_local(name)
            if fc.nlocals >= 200 then
                fail("function at line " .. (fc.linedefined or 0) ..
                     " has more than 200 local variables")
            end
            local d = {
                name = name,
                slot = reserve_reg(),
                captured = false,
                cell_pc = nil,
                access = {},
                func_idx = nil,
                fc = fc,
            }
            fc.nlocals = fc.nlocals + 1
            fc.locals[fc.nlocals] = d
            return d
        end

        local function emit_cell(desc)
            local p = emit(NOP, desc.slot, 0, 0)
            desc.cell_pc = p
            return p
        end

        local function emit_local_get(desc)
            local p
            if desc.captured then
                p = emit(GETCELL, desc.slot, 0, 0)
            else
                p = emit(GETLOCAL, desc.slot, 0, 0)
            end
            desc.access[#desc.access + 1] = p
            return p
        end

        local function emit_local_set(desc)
            desc.func_idx = nil
            local p
            if desc.captured then
                p = emit(SETCELL, desc.slot, 0, 0)
            else
                p = emit(SETLOCAL, desc.slot, 0, 0)
            end
            desc.access[#desc.access + 1] = p
            return p
        end

        local function find_upval(f, name)
            for i = 1, #f.upvals do
                if f.upvals[i].name == name then
                    return i
                end
            end
            return nil
        end

        local function add_upval(f, name, instack, idx)
            local old = find_upval(f, name)
            if old then
                return old
            end
            if #f.upvals >= 60 then
                fail("function at line " .. (f.linedefined or 0) ..
                     " has more than 60 upvalues")
            end
            local n = #f.upvals + 1
            f.upvals[n] = { name = name, instack = instack, idx = idx }
            return n
        end

        local function resolve_upvalue(f, name)
            local parent = f.parent
            if not parent then
                return nil
            end
            local d = find_local(parent, name)
            if d then
                mark_captured(d)
                local ui = add_upval(f, name, 1, d.slot)
                f.upvals[ui].src = d
                return ui
            end
            local ui = find_upval(parent, name)
            if not ui then
                ui = resolve_upvalue(parent, name)
            end
            if ui then
                local nui = add_upval(f, name, 0, ui)
                f.upvals[nui].src = parent.upvals[ui].src
                return nui
            end
            return nil
        end

        local function resolve_var(name)
            local d = find_local(fc, name)
            if d then
                return "local", d
            end
            local ui = find_upval(fc, name)
            if not ui then
                ui = resolve_upvalue(fc, name)
            end
            if ui then
                return "upval", ui
            end
            return "global", addk(name)
        end

        local function emit_var_get(kind, ref)
            if kind == "local" then
                emit_local_get(ref)
            elseif kind == "upval" then
                emit(GETUPVAL, ref, 0, 0)
            else
                emit(GETGLOBAL, ref, 0, 0)
            end
        end

        local function enter_scope()
            return fc.nlocals, fc.nextreg
        end

        local function leave_scope(n, r)
            emit_clearreg(r + 1, fc.maxreg)
            fc.nlocals = n
            fc.nextreg = r
        end

        -- Ends a scope without emitting CLEARREG, for a loop body whose
        -- registers are wiped once at the loop exit instead of every
        -- iteration. The wipe still happens before any value can escape.
        local function leave_scope_quiet(n, r)
            fc.nlocals = n
            fc.nextreg = r
        end

        local top_multi = false
        local last_multi_pc = nil
        local no_tail_call = false

        local compile_expr
        local compile_table
        local parse_stmt
        local compile_funcbody
        local parse_block

        local function set_multi(pc)
            top_multi = true
            last_multi_pc = pc
        end

        local function clear_multi()
            top_multi = false
            last_multi_pc = nil
        end

        local function emit_loadnil(n)
            if n > 0 then
                emit(LOADNIL, n, 0, 0)
            end
        end

        local function emit_pop(n)
            if n > 0 then
                emit(POP, n, 0, 0)
            end
        end

        -- ========================================================
        -- Post-compile peephole optimizer: fuses frequent instruction
        -- sequences into superinstructions without shifting code.
        -- ========================================================
        -- Remove dead `NOP` placeholders (uncaptured locals) before the
        -- peephole pass. At this point every instruction is exactly four
        -- numbers, so jump targets can be remapped safely. The optimizer runs
        -- afterwards and still sees fixed 4-number instructions.
        local function compact_nops(fc)
            local co = fc.code
            local n = fc.ncode
            local newpos = {}
            local out = {}
            local w = 1
            for pc = 1, n, 4 do
                newpos[pc] = w
                if co[pc] ~= NOP then
                    out[w] = co[pc]
                    out[w + 1] = co[pc + 1]
                    out[w + 2] = co[pc + 2]
                    out[w + 3] = co[pc + 3]
                    w = w + 4
                end
            end
            if w - 1 == n then
                return
            end
            -- A removed NOP maps to the next kept instruction.
            local function remap(old)
                return newpos[old] or w
            end
            for pc = 1, w - 1, 4 do
                local op = out[pc]
                if op == JMP or op == JMPF or op == TESTF or
                   op == TESTT or op == JMPNIL then
                    out[pc + 1] = remap(out[pc + 1])
                elseif op == FORPREP or op == FORLOOP then
                    out[pc + 2] = remap(out[pc + 2])
                end
            end
            local newlines = {}
            for pc = 1, n, 4 do
                local np = newpos[pc]
                if np and co[pc] ~= NOP then
                    newlines[np] = fc.lines[pc]
                end
            end
            if fc.inline_sites then
                for i = 1, #fc.inline_sites do
                    local site = fc.inline_sites[i]
                    site.start = remap(site.start)
                    site.finish = remap(site.finish)
                end
            end
            if fc.callnames then
                local names, what = {}, {}
                for old, v in pairs(fc.callnames) do
                    names[remap(old)] = v
                end
                for old, v in pairs(fc.callnamewhat) do
                    what[remap(old)] = v
                end
                fc.callnames = names
                fc.callnamewhat = what
                local inames, iwhat = {}, {}
                for old, v in pairs(fc.indexnames) do
                    inames[remap(old)] = v
                end
                for old, v in pairs(fc.indexwhat) do
                    iwhat[remap(old)] = v
                end
                fc.indexnames = inames
                fc.indexwhat = iwhat
                local opn = {}
                for old, v in pairs(fc.opnames) do
                    opn[remap(old)] = v
                end
                fc.opnames = opn
            end
            fc.code = out
            fc.lines = newlines
            fc.ncode = w - 1
        end

        local function optimize_code(co, n, owner)
            local targets = {}
            local dead = {}

            for pc = 1, n, 4 do
                local op = co[pc]
                if op == JMP or op == JMPF or op == TESTF or
                   op == TESTT or op == JMPNIL then
                    targets[co[pc + 1]] = true
                elseif op == FORPREP or op == FORLOOP then
                    targets[co[pc + 2]] = true
                end
            end

            local function can(pos, len)
                for i = 1, len - 1 do
                    local p = pos + i * 4
                    if dead[p] or targets[p] then
                        return false
                    end
                end
                return true
            end

            -- Reject jump targets anywhere in a span, while allowing dead
            -- slots: patterns that fuse already-fused instructions have
            -- expected dead slots between their live opcodes.
            local function no_targets(pos, len)
                for i = 1, len - 1 do
                    if targets[pos + i * 4] then
                        return false
                    end
                end
                return true
            end

            -- Like can(), but tolerates a jump target on the final slot.
            -- The last instruction of a fused sequence stays in place and
            -- therefore remains valid for jumps that land on it; only the
            -- fall-through path skips it.
            local function can_tail(pos, len)
                local last = pos + (len - 1) * 4
                for i = 1, len - 1 do
                    local p = pos + i * 4
                    if dead[p] then
                        return false
                    end
                    if p ~= last and targets[p] then
                        return false
                    end
                end
                return true
            end
            -- Keep a fusion from changing behaviour when a destination
            -- register aliases one of its sources.
            local function all_differ(...)
                local v = { ... }
                for i = 1, #v do
                    for j = i + 1, #v do
                        if v[i] == v[j] then return false end
                    end
                end
                return true
            end
            local function put(pos, op, a, b, c, len)
                co[pos] = op
                co[pos + 1] = a or 0
                co[pos + 2] = b or 0
                co[pos + 3] = c or 0
                for i = 1, len - 1 do
                    dead[pos + i * 4] = true
                end
                -- Keep the operand-name annotation of an arithmetic op that
                -- was folded into this fused instruction.
                if owner and owner.opnames then
                    local on = owner.opnames[pos]
                    if not on then
                        for i = 1, len - 1 do
                            on = owner.opnames[pos + i * 4]
                            if on then break end
                        end
                    end
                    if on then
                        owner.opnames[pos] = on
                    end
                end
            end

            local rr = {
                [ADD] = FOP.ADD_RR, [SUB] = FOP.SUB_RR,
                [MUL] = FOP.MUL_RR, [DIV] = FOP.DIV_RR,
                [MOD] = FOP.MOD_RR, [POW] = FOP.POW_RR,
                [EQ] = FOP.EQ_RR, [NE] = FOP.NE_RR,
                [LT] = FOP.LT_RR, [LE] = FOP.LE_RR,
                [GT] = FOP.GT_RR, [GE] = FOP.GE_RR,
            }
            local rk = {
                [ADD] = FOP.ADD_RK, [SUB] = FOP.SUB_RK,
                [MUL] = FOP.MUL_RK, [DIV] = FOP.DIV_RK,
                [MOD] = FOP.MOD_RK, [POW] = FOP.POW_RK,
                [EQ] = FOP.EQ_RK, [NE] = FOP.NE_RK,
                [LT] = FOP.LT_RK, [LE] = FOP.LE_RK,
                [GT] = FOP.GT_RK, [GE] = FOP.GE_RK,
            }
            -- Compound assignment travels as one opcode per shape; the
            -- operator kind is the base arithmetic opcode number.
            local assign_kind = {
                [ADD] = 13, [SUB] = 14, [MUL] = 15,
                [DIV] = 16, [MOD] = 17, [POW] = 18, [CONCAT] = 19,
            }
            local kop = {
                [EQ] = FOP.EQ_K, [NE] = FOP.NE_K,
                [LT] = FOP.LT_K, [LE] = FOP.LE_K,
                [GT] = FOP.GT_K, [GE] = FOP.GE_K,
            }
            if has_jit then
                -- See the LuaJIT note near custom_loadstring. Equality
                -- fusions are safe; only ordering comparisons have the
                -- intermittent upstream miscompile.
                for _, op in ipairs({ LT, LE, GT, GE }) do
                    rr[op] = nil
                    rk[op] = nil
                    kop[op] = nil
                end
            end

            local function try_stmt(pos)
                -- dest = dest + t[k .. idx]
                if pos + 28 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == CONCAT and
                   co[pos + 20] == INDEX and
                   co[pos + 24] == ADD and
                   co[pos + 28] == SETLOCAL and co[pos + 29] == co[pos + 1] and
                   can(pos, 8) then
                    put(pos, FOP.ASSIGN_ADD_INDEX_CONCAT,
                        co[pos + 1], co[pos + 5], co[pos + 13], 8)
                    co[pos + 4] = co[pos + 9]
                    return pos + 32
                end

                -- t[k .. idx] = v
                if pos + 28 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == LOADK and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == CONCAT and
                   co[pos + 16] == SETLOCAL and
                   co[pos + 20] == SETLOCAL and
                   co[pos + 24] == GETLOCAL and
                   co[pos + 28] == SETINDEX and
                   co[pos + 29] == co[pos + 21] and
                   co[pos + 30] == co[pos + 17] and
                   can(pos, 8) then
                    put(pos, FOP.SETINDEX_CONCAT_R,
                        co[pos + 1], co[pos + 25], co[pos + 9], 8)
                    co[pos + 4] = co[pos + 5]
                    return pos + 32
                end

                -- t[k] = t[k] +/- a * b  ->  one fused store
                if pos + 44 <= n and
                   co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == SETLOCAL and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 16] == GETLOCAL and co[pos + 17] == co[pos + 1] and
                   co[pos + 20] == GETLOCAL and co[pos + 21] == co[pos + 5] and
                   co[pos + 24] == INDEX and
                   co[pos + 28] == GETLOCAL and
                   co[pos + 32] == GETLOCAL and
                   co[pos + 36] == MUL and
                   (co[pos + 40] == ADD or co[pos + 40] == SUB) and
                   co[pos + 44] == SETINDEX and
                   co[pos + 45] == co[pos + 13] and
                   co[pos + 46] == co[pos + 9] and
                   can(pos, 12) then
                    put(pos, FOP.SETINDEX_ADD_MUL_RRR,
                        co[pos + 1], co[pos + 5], co[pos + 29], 12)
                    co[pos + 4] = co[pos + 33]
                    co[pos + 5] = co[pos + 40]
                    return pos + 48
                end

                -- dest = dest + num / (k + den)  ->  one fused op
                if pos + 28 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == ADD and
                   co[pos + 20] == DIV and
                   co[pos + 24] == ADD and
                   co[pos + 28] == SETLOCAL and co[pos + 29] == co[pos + 1] and
                   can(pos, 8) then
                    put(pos, FOP.ASSIGN_ADD_DIV_KPLUS, co[pos + 1], co[pos + 5], co[pos + 13], 8)
                    co[pos + 4] = co[pos + 9]
                    return pos + 32
                end

                -- local y = x * x + k  ->  one fused store
                if pos + 20 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and co[pos + 1] == co[pos + 5] and
                   co[pos + 8] == MUL and
                   co[pos + 12] == LOADK and
                   co[pos + 16] == ADD and
                   co[pos + 20] == SETLOCAL and
                   can(pos, 6) then
                    put(pos, FOP.SETLOCAL_MUL_ADD_K, co[pos + 21], co[pos + 1], co[pos + 13], 6)
                    return pos + 24
                end

                -- t[i % k] = v
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and co[pos + 12] == MOD and
                   co[pos + 16] == SETLOCAL and co[pos + 20] == SETLOCAL and
                   co[pos + 24] == GETLOCAL and co[pos + 28] == SETINDEX and
                   can(pos, 8) then
                    local t = co[pos + 1]
                    local i = co[pos + 5]
                    local kmod = co[pos + 9]
                    local ktmp = co[pos + 17]
                    local ttmp = co[pos + 21]
                    local v = co[pos + 25]
                    if co[pos + 29] == ttmp and co[pos + 30] == ktmp and
                       t ~= ttmp and t ~= ktmp and v ~= ttmp and v ~= ktmp then
                        put(pos, FOP.SETINDEX_MOD_RK, t, i, kmod, 8)
                        co[pos + 4] = v
                        return pos + 32
                    end
                end

                -- t[K] = V / t[K] = constant
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == SETLOCAL and co[pos + 12] == SETLOCAL and
                   (co[pos + 16] == GETLOCAL or co[pos + 16] == LOADK) and
                   co[pos + 20] == SETINDEX and can(pos, 6) then
                    local t = co[pos + 1]
                    local k = co[pos + 5]
                    local keytemp = co[pos + 9]
                    local basetemp = co[pos + 13]
                    local v = co[pos + 17]
                    if co[pos + 21] == basetemp and
                       co[pos + 22] == keytemp and
                       t ~= keytemp and t ~= basetemp and
                       k ~= keytemp and k ~= basetemp and
                       v ~= keytemp and v ~= basetemp then
                        if co[pos + 16] == GETLOCAL then
                            put(pos, FOP.SETINDEX_RR, t, k, v, 6)
                        else
                            put(pos, FOP.SETINDEX_RK, t, k, v, 6)
                        end
                        return pos + 24
                    end
                end

                -- t.field = V / t.field = constant
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   (co[pos + 8] == GETLOCAL or co[pos + 8] == LOADK) and
                   co[pos + 12] == SETFIELD and can(pos, 4) then
                    local t = co[pos + 1]
                    local basetemp = co[pos + 5]
                    local v = co[pos + 9]
                    local key = co[pos + 14]
                    if co[pos + 13] == basetemp and
                       t ~= basetemp and v ~= basetemp then
                        if co[pos + 8] == GETLOCAL then
                            put(pos, FOP.SETFIELD_RV, t, key, v, 4)
                        else
                            put(pos, FOP.SETFIELD_RK, t, key, v, 4)
                        end
                        return pos + 16
                    end
                end

                -- target = target + (a op b)
                if pos + 20 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and co[pos + 8] == GETLOCAL and
                   (co[pos + 12] == ADD or co[pos + 12] == SUB or co[pos + 12] == MUL) and
                   co[pos + 16] == ADD and co[pos + 20] == SETLOCAL and
                   co[pos + 21] == co[pos + 1] and can(pos, 6) then
                    local dest = co[pos + 1]
                    local a = co[pos + 5]
                    local b = co[pos + 9]
                    if dest ~= a and dest ~= b then
                        put(pos, FOP.ADD_ASSIGN_BINOP_RR, dest, a, b, 6)
                        return pos + 24
                    end
                end

                -- target = target + table[key]
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == GETLOCAL and co[pos + 12] == INDEX and
                   co[pos + 16] == ADD and co[pos + 20] == SETLOCAL and
                   co[pos + 21] == co[pos + 1] and can(pos, 6) then
                    local a = co[pos + 1]
                    local t = co[pos + 5]
                    local k = co[pos + 9]
                    if a ~= t and a ~= k and t ~= k then
                        put(pos, FOP.ASSIGN_INDEX, a, t, k, 6)
                        co[pos + 4] = 13
                        return pos + 24
                    end
                end

                -- a, b = b, a  ->  one swap
                --   GETLOCAL B ; GETLOCAL A ; SETLOCAL B ; SETLOCAL A
                -- Matched on the raw sequence, before the GETLOCAL/SETLOCAL
                -- pairs below are folded into MOVLOCAL.
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == SETLOCAL and co[pos + 12] == SETLOCAL and
                   co[pos + 9] == co[pos + 1] and co[pos + 13] == co[pos + 5] and
                   co[pos + 1] ~= co[pos + 5] and
                   can(pos, 4) then
                    put(pos, FOP.SWAP, co[pos + 1], co[pos + 5], 0, 4)
                    return pos + 16
                end

                -- s = (s + i * c) % k  ->  one fused op
                if pos + 28 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and
                   co[pos + 12] == MUL and
                   co[pos + 16] == ADD and
                   co[pos + 20] == LOADK and
                   co[pos + 24] == MOD and
                   co[pos + 28] == SETLOCAL and co[pos + 29] == co[pos + 1] and
                   can(pos, 8) then
                    put(pos, FOP.ASSIGN_MOD_ADD_MUL_RK, co[pos + 1], co[pos + 5], co[pos + 21], 8)
                    co[pos + 4] = co[pos + 9]
                    return pos + 32
                end

                -- s = (s + i) % k  ->  one fused op
                if pos + 20 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == GETLOCAL and co[pos + 8] == ADD and
                   co[pos + 12] == LOADK and co[pos + 16] == MOD and
                   co[pos + 20] == SETLOCAL and co[pos + 21] == co[pos + 1] and
                   can(pos, 6) then
                    put(pos, FOP.ASSIGN_MOD_ADD_RK, co[pos + 1], co[pos + 5], co[pos + 13], 6)
                    return pos + 24
                end

                -- target = target op operand, operand = local/constant
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 13] == co[pos + 1] and can(pos, 4) then
                    local op = co[pos + 8]
                    local kind = assign_kind[op]
                    if kind then
                        if co[pos + 4] == GETLOCAL then
                            put(pos, FOP.ASSIGN_RR, co[pos + 1], co[pos + 5], 0, 4)
                        else
                            put(pos, FOP.ASSIGN_RK, co[pos + 1], co[pos + 5], 0, 4)
                        end
                        co[pos + 4] = kind
                        return pos + 16
                    end
                end

                -- target = target op cell (captured local)
                if co[pos] == GETLOCAL and co[pos + 4] == GETCELL and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 13] == co[pos + 1] and can(pos, 4) then
                    local kind = assign_kind[co[pos + 8]]
                    if kind then
                        put(pos, FOP.ASSIGN_CELL, co[pos + 1], co[pos + 5], 0, 4)
                        co[pos + 4] = kind
                        return pos + 16
                    end
                end

                -- target = target op upvalue
                if co[pos] == GETLOCAL and co[pos + 4] == GETUPVAL and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 13] == co[pos + 1] and can(pos, 4) then
                    local kind = assign_kind[co[pos + 8]]
                    if kind then
                        put(pos, FOP.ASSIGN_UV, co[pos + 1], co[pos + 5], 0, 4)
                        co[pos + 4] = kind
                        return pos + 16
                    end
                end

                -- dest = a op b  (destination differs from the left operand)
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 12] == SETLOCAL and
                   co[pos + 13] ~= co[pos + 1] and can(pos, 4) then
                    local aop = co[pos + 8]
                    local akind = assign_kind[aop]
                    if akind then
                        if co[pos + 4] == GETLOCAL then
                            put(pos, FOP.ASSIGN_TO_RR, co[pos + 13], co[pos + 1], co[pos + 5], 4)
                        else
                            put(pos, FOP.ASSIGN_TO_RK, co[pos + 13], co[pos + 1], co[pos + 5], 4)
                        end
                        co[pos + 4] = akind
                        return pos + 16
                    end
                end

                -- target = table[key]
                if co[pos] == GETLOCAL and co[pos + 4] == GETLOCAL and
                   co[pos + 8] == INDEX and co[pos + 12] == SETLOCAL and
                   can(pos, 4) then
                    local dest = co[pos + 13]
                    local t = co[pos + 1]
                    local k = co[pos + 5]
                    if dest ~= t and dest ~= k and t ~= k then
                        put(pos, FOP.SETLOCAL_INDEX, dest, t, k, 4)
                        return pos + 16
                    end
                end

                -- target = table.field
                if co[pos] == GETLOCAL and co[pos + 4] == FIELD and
                   co[pos + 8] == SETLOCAL and can(pos, 3) then
                    local dest = co[pos + 9]
                    local t = co[pos + 1]
                    local key = co[pos + 5]
                    if dest ~= t then
                        put(pos, FOP.SETLOCAL_FIELD, dest, t, key, 3)
                        return pos + 12
                    end
                end

                -- target = constant
                if co[pos] == LOADK and co[pos + 4] == SETLOCAL and
                   can(pos, 2) then
                    put(pos, FOP.SETLOCAL_K, co[pos + 5], co[pos + 1], 0, 2)
                    return pos + 8
                end

                -- target = boolean
                if co[pos] == LOADBOOL and co[pos + 4] == SETLOCAL and
                   can(pos, 2) then
                    put(pos, FOP.SETLOCAL_BOOL, co[pos + 5], co[pos + 1], 0, 2)
                    return pos + 8
                end

                -- local cell = { v = x }; local f = function() ... end
                --   GETLOCAL src ; SETLOCAL cellreg ; CELL cellreg ; CLOSURE proto ; SETLOCAL dest
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   co[pos + 8] == CELL and co[pos + 12] == CLOSURE and
                   co[pos + 16] == SETLOCAL and
                   co[pos + 5] == co[pos + 9] and
                   co[pos + 1] ~= co[pos + 5] and
                   co[pos + 17] ~= co[pos + 5] and
                   co[pos + 17] ~= co[pos + 1] and
                   can(pos, 5) then
                    put(pos, FOP.CLOSURE_CELL, co[pos + 5], co[pos + 1], co[pos + 17], 5)
                    co[pos + 4] = co[pos + 13]
                    return pos + 20
                end

                -- t[cell.v] = function() ... end
                --   GETLOCAL src ; SETLOCAL cellreg ; CELL cellreg ; GETLOCAL t ;
                --   GETCELL cellreg ; SETLOCAL ktmp ; SETLOCAL ttmp ; CLOSURE proto ;
                --   SETINDEX ttmp ktmp
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   co[pos + 8] == CELL and co[pos + 12] == GETLOCAL and
                   co[pos + 16] == GETCELL and co[pos + 20] == SETLOCAL and
                   co[pos + 24] == SETLOCAL and co[pos + 28] == CLOSURE and
                   co[pos + 32] == SETINDEX and
                   co[pos + 5] == co[pos + 9] and co[pos + 5] == co[pos + 17] and
                   co[pos + 33] == co[pos + 25] and
                   co[pos + 34] == co[pos + 21] and
                   co[pos + 21] ~= co[pos + 13] and
                   co[pos + 25] ~= co[pos + 13] and
                   co[pos + 13] ~= co[pos + 5] and
                   co[pos + 13] ~= co[pos + 1] and
                   can(pos, 9) then
                    put(pos, FOP.SETINDEX_CLOSURE_CELL,
                        co[pos + 5], co[pos + 1], co[pos + 13], 9)
                    co[pos + 4] = co[pos + 29]
                    return pos + 36
                end

                -- loop variable: GETLOCAL; SETLOCAL raw; CELL/NOP
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   (co[pos + 8] == NOP or co[pos + 8] == CELL) and
                   can(pos, 3) then
                    local dest = co[pos + 5]
                    local src = co[pos + 1]
                    if dest ~= src then
                        if co[pos + 8] == CELL then
                            put(pos, FOP.MOVLOCAL_CELL, dest, src, 0, 3)
                        else
                            put(pos, FOP.MOVLOCAL_NOP, dest, src, 0, 3)
                        end
                        return pos + 12
                    end
                end

                -- target = source
                if co[pos] == GETLOCAL and co[pos + 4] == SETLOCAL and
                   can(pos, 2) then
                    local dest = co[pos + 5]
                    local src = co[pos + 1]
                    if dest ~= src then
                        put(pos, FOP.MOVLOCAL, dest, src, 0, 2)
                        return pos + 8
                    end
                end

                return nil
            end

            local function try_expr(pos)
                -- generic for (2 variables): GETLOCAL freg .. JMPNIL_LOCAL creg
                if pos + 52 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == MARK and co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and co[pos + 16] == CALLD and
                   co[pos + 18] == 2 and co[pos + 20] == PEEK and
                   co[pos + 24] == SETLOCAL and
                   (co[pos + 28] == NOP or co[pos + 28] == CELL) and
                   co[pos + 32] == SETLOCAL and
                   (co[pos + 36] == NOP or co[pos + 36] == CELL) and
                   co[pos + 40] == FOP.MOVLOCAL and
                   co[pos + 48] == GETLOCAL and co[pos + 52] == JMPNIL and
                   can(pos, 11) and not targets[pos + 48] and not targets[pos + 52] then
                    local freg = co[pos + 1]
                    if co[pos + 9] == freg + 1 and co[pos + 13] == freg + 2 and
                       co[pos + 33] == freg + 3 and co[pos + 25] == freg + 4 and
                       co[pos + 41] == freg + 2 and co[pos + 49] == freg + 2 then
                        put(pos + 48, FOP.JMPNIL_LOCAL, freg + 2, co[pos + 53], 0, 2)
                        co[pos] = FOP.TFOR_2
                        co[pos + 1] = freg
                        co[pos + 2] = (co[pos + 28] == CELL or co[pos + 36] == CELL) and 1 or 0
                        co[pos + 3] = 0
                        return pos + 56
                    end
                end

                -- generic for (1 variable): GETLOCAL freg .. JMPNIL_LOCAL creg
                if pos + 44 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == MARK and co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and co[pos + 16] == CALLD and
                   co[pos + 18] == 1 and co[pos + 20] == PEEK and
                   co[pos + 24] == SETLOCAL and
                   (co[pos + 28] == NOP or co[pos + 28] == CELL) and
                   co[pos + 32] == FOP.MOVLOCAL and
                   co[pos + 40] == GETLOCAL and co[pos + 44] == JMPNIL and
                   can(pos, 9) and not targets[pos + 40] and not targets[pos + 44] then
                    local freg = co[pos + 1]
                    if co[pos + 9] == freg + 1 and co[pos + 13] == freg + 2 and
                       co[pos + 25] == freg + 3 and
                       co[pos + 33] == freg + 2 and co[pos + 41] == freg + 2 then
                        put(pos + 40, FOP.JMPNIL_LOCAL, freg + 2, co[pos + 45], 0, 2)
                        co[pos] = FOP.TFOR_1
                        co[pos + 1] = freg
                        co[pos + 2] = (co[pos + 28] == CELL) and 1 or 0
                        co[pos + 3] = 0
                        return pos + 48
                    end
                end

                -- `t1[k1] <cmp> t2[k2]` immediately followed by JMPF. Record
                -- comparators test fields of two objects, which cost four
                -- dispatches per term (GETLOCAL/FIELD twice, cmp, JMPF).
                if pos + 20 <= n and co[pos] == GETLOCAL and co[pos + 4] == FIELD and
                   co[pos + 8] == GETLOCAL and co[pos + 12] == FIELD and
                   co[pos + 16] >= EQ and co[pos + 16] <= GE and
                   co[pos + 20] == JMPF and can_tail(pos, 6) then
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    put(pos, FOP.JMPF_CMP_FIELDS, co[pos + 1], co[pos + 5],
                        co[pos + 21], 6)
                    co[pos + 4] = co[pos + 9]
                    co[pos + 5] = co[pos + 13]
                    co[pos + 6] = co[pos + 16]
                    return pos + 24
                end

                -- The same field pair as a value (`return a.id < b.id`).
                if pos + 16 <= n and co[pos] == GETLOCAL and co[pos + 4] == FIELD and
                   co[pos + 8] == GETLOCAL and co[pos + 12] == FIELD and
                   co[pos + 16] >= EQ and co[pos + 16] <= GE and
                   can(pos, 5) then
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    put(pos, FOP.CMP_FIELDS, co[pos + 1], co[pos + 5], 0, 5)
                    co[pos + 4] = co[pos + 9]
                    co[pos + 5] = co[pos + 13]
                    co[pos + 6] = co[pos + 16]
                    return pos + 20
                end

                -- local/local and local/constant comparison directly followed by JMPF
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] >= EQ and co[pos + 8] <= GE and
                   co[pos + 12] == JMPF and
                   can_tail(pos, 4) then
                    local kind = co[pos + 8]
                    local fused
                    if co[pos + 4] == GETLOCAL then
                        fused = FOP.JMPF_CMP_RR
                    else
                        fused = FOP.JMPF_CMP_RK
                    end
                    put(pos, fused, co[pos + 1], co[pos + 5], co[pos + 13], 4)
                    co[pos + 4] = kind
                    return pos + 16
                end

                -- local/local and local/constant comparison directly followed by TESTF/TESTT
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] >= EQ and co[pos + 8] <= GE and
                   (co[pos + 12] == TESTF or co[pos + 12] == TESTT) and
                   can_tail(pos, 4) then
                    local cop = co[pos + 8]
                    local op2
                    if co[pos + 12] == TESTF then
                        op2 = (co[pos + 4] == GETLOCAL) and FOP.TESTF_CMP_RR or FOP.TESTF_CMP_RK
                    else
                        op2 = (co[pos + 4] == GETLOCAL) and FOP.TESTT_CMP_RR or FOP.TESTT_CMP_RK
                    end
                    put(pos, op2, co[pos + 1], co[pos + 5], co[pos + 13], 4)
                    co[pos + 4] = cop
                    return pos + 16
                end

                -- t[k] = { field = local }
                --
                -- The value must be a register; the constant form is not
                -- handled here. A CLEARREG can sit between the constructor
                -- and SETINDEX when the temporary local's scope ends first
                -- (the usual shape inside a loop body); the fused op then
                -- clears those registers itself.
                if pos + 36 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == FOP.MOVLOCAL and co[pos + 12] == SETLOCAL and
                   co[pos + 16] == NEWTABLE and co[pos + 20] == SETLOCAL and
                   co[pos + 24] == GETLOCAL and
                   co[pos + 28] == SETFIELD and co[pos + 29] == co[pos + 21] and
                   co[pos + 32] == GETLOCAL and co[pos + 33] == co[pos + 21] and
                   (co[pos + 36] == SETINDEX or
                    (co[pos + 36] == FOP.CLEARREG and pos + 44 <= n and
                     co[pos + 40] == SETINDEX and not targets[pos + 40])) and
                   not targets[pos + 4] and not targets[pos + 12] and
                   not targets[pos + 16] and not targets[pos + 20] and
                   not targets[pos + 24] and not targets[pos + 28] and
                   not targets[pos + 32] and not targets[pos + 36] then
                    local t = co[pos + 1]
                    local keytemp = co[pos + 5]
                    local k = co[pos + 6]
                    local basetemp = co[pos + 13]
                    local treg = co[pos + 21]
                    local v = co[pos + 25]
                    local fkey = co[pos + 30]
                    local adv = (co[pos + 36] == SETINDEX) and 40 or 44
                    local si = pos + adv - 4
                    if co[si + 1] == basetemp and co[si + 2] == keytemp and
                       t ~= keytemp and t ~= basetemp and
                       k ~= keytemp and k ~= basetemp and
                       v ~= keytemp and v ~= basetemp and v ~= treg then
                        co[pos + 25] = fkey
                        put(pos, FOP.NEWTABLE_SETINDEX_R, t, k, v, adv / 4)
                        co[pos + 4] = adv
                        return pos + adv
                    end
                end

                -- single-field table constructor: { field = local/const }
                if pos + 16 <= n and co[pos] == NEWTABLE and
                   co[pos + 4] == SETLOCAL and
                   (co[pos + 8] == GETLOCAL or co[pos + 8] == LOADK) and
                   co[pos + 12] == SETFIELD and co[pos + 13] == co[pos + 5] and
                   not targets[pos + 4] and not targets[pos + 8] and
                   not targets[pos + 12] and not targets[pos + 16] then
                    local treg = co[pos + 5]
                    local v = co[pos + 9]
                    local k = co[pos + 14]
                    if co[pos + 8] ~= GETLOCAL or v ~= treg then
                        local op = co[pos + 8] == GETLOCAL and FOP.NEWTABLE_FIELD_R or FOP.NEWTABLE_FIELD_K
                        if co[pos + 16] == FOP.MOVLOCAL and co[pos + 18] == treg and
                           pos + 20 <= n and not targets[pos + 20] then
                            put(pos, op, k, v, co[pos + 17], 6)
                            return pos + 24
                        elseif co[pos + 16] == GETLOCAL and co[pos + 17] == treg then
                            put(pos, op, k, v, 0, 5)
                            return pos + 20
                        end
                    end
                end

                -- t[k] = { field = local } when the constructor was already
                -- folded into NEWTABLE_FIELD_R (the usual order: the
                -- constructor pass runs before this one). The result is
                -- pushed, so C == 0 and the op spans five slots.
                if pos + 32 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == FOP.MOVLOCAL and co[pos + 12] == SETLOCAL and
                   co[pos + 16] == FOP.NEWTABLE_FIELD_R and co[pos + 19] == 0 and
                   (co[pos + 36] == SETINDEX or
                    (co[pos + 36] == FOP.CLEARREG and pos + 44 <= n and
                     co[pos + 40] == SETINDEX and not targets[pos + 40])) and
                   not targets[pos + 4] and not targets[pos + 12] and
                   not targets[pos + 16] and not targets[pos + 20] and
                   not targets[pos + 24] and not targets[pos + 28] and
                   not targets[pos + 32] and not targets[pos + 36] then
                    local t = co[pos + 1]
                    local keytemp = co[pos + 5]
                    local k = co[pos + 6]
                    local basetemp = co[pos + 13]
                    local fkey = co[pos + 17]
                    local v = co[pos + 18]
                    local adv = (co[pos + 36] == SETINDEX) and 40 or 44
                    local si = pos + adv - 4
                    if co[si + 1] == basetemp and co[si + 2] == keytemp and
                       t ~= keytemp and t ~= basetemp and
                       k ~= keytemp and k ~= basetemp and
                       v ~= keytemp and v ~= basetemp then
                        put(pos, FOP.NEWTABLE_SETINDEX_R, t, k, v, adv / 4)
                        co[pos + 4] = adv
                        co[pos + 25] = fkey
                        return pos + adv
                    end
                end

                -- `{v, v + k1, v + k2}` from the original constructor
                -- sequence, before the smaller SETLIST fusions split it up.
                if pos + 60 <= n and co[pos] == NEWTABLE and
                   co[pos + 4] == SETLOCAL and
                   co[pos + 8] == MARK and co[pos + 12] == GETLOCAL and
                   co[pos + 16] == SETLIST and co[pos + 18] == 1 and
                   co[pos + 20] == MARK and co[pos + 24] == GETLOCAL and
                   co[pos + 28] == LOADK and co[pos + 32] == ADD and
                   co[pos + 36] == SETLIST and co[pos + 38] == 2 and
                   co[pos + 40] == MARK and co[pos + 44] == GETLOCAL and
                   co[pos + 48] == LOADK and co[pos + 52] == ADD and
                   co[pos + 56] == SETLIST and co[pos + 58] == 3 and
                   no_targets(pos, 15) then
                    local treg = co[pos + 5]
                    local v = co[pos + 13]
                    local k1 = co[pos + 29]
                    local k2 = co[pos + 49]
                    if co[pos + 17] == treg and co[pos + 25] == v and
                       co[pos + 37] == treg and co[pos + 45] == v and
                       co[pos + 57] == treg then
                        put(pos, FOP.NEWTABLE_LIST3_RK, treg, v, k1, 15)
                        co[pos + 4] = k2
                        return pos + 60
                    end
                end

                -- table allocation directly into local register
                if pos + 68 <= n and co[pos] == NEWTABLE and
                   co[pos + 4] == SETLOCAL and
                   co[pos + 8] == MARK and co[pos + 12] == GETLOCAL and
                   co[pos + 16] == SETLIST and co[pos + 18] == 1 and
                   co[pos + 20] == MARK and co[pos + 24] == GETLOCAL and
                   co[pos + 28] == LOADK and co[pos + 32] == ADD and
                   co[pos + 36] == SETLIST and co[pos + 38] == 2 and
                   co[pos + 40] == MARK and co[pos + 44] == GETLOCAL and
                   co[pos + 48] == LOADK and co[pos + 52] == ADD and
                   co[pos + 56] == SETLIST and co[pos + 58] == 3 and
                   co[pos + 60] == FOP.MOVLOCAL_NOP and
                   co[pos + 62] == co[pos + 5] and
                   not targets[pos + 4] and not targets[pos + 8] and
                   not targets[pos + 12] and not targets[pos + 16] and
                   not targets[pos + 20] and not targets[pos + 24] and
                   not targets[pos + 28] and not targets[pos + 32] and
                   not targets[pos + 36] and not targets[pos + 40] and
                   not targets[pos + 44] and not targets[pos + 48] and
                   not targets[pos + 52] and not targets[pos + 56] and
                   not targets[pos + 60] then
                    local treg = co[pos + 5]
                    local mreg = co[pos + 9]
                    local v = co[pos + 13]
                    local dest = co[pos + 61]
                    if co[pos + 17] == treg and co[pos + 37] == treg and
                       co[pos + 57] == treg and co[pos + 25] == v and
                       co[pos + 45] == v and v ~= treg and v ~= mreg then
                        if pos + 92 <= n and co[pos + 72] == GETLOCAL and
                           co[pos + 76] == GETLOCAL and co[pos + 77] == dest and
                           co[pos + 80] == LOADK and co[pos + 84] == INDEX and
                           co[pos + 88] == ADD and co[pos + 92] == SETLOCAL and
                           co[pos + 93] == co[pos + 73] and
                           co[pos + 96] == FOP.FORLOOP_MOV and
                           co[pos + 73] ~= dest and
                           not targets[pos + 72] and not targets[pos + 76] and
                           not targets[pos + 80] and not targets[pos + 84] and
                           not targets[pos + 88] and not targets[pos + 92] then
                            co[pos + 77] = co[pos + 81]
                            put(pos, FOP.NEWTABLE_LIST3_ADD_RK, dest, v, co[pos + 73], 24)
                            return pos + 96
                        end
                        put(pos, FOP.NEWTABLE_LIST3_ADD_RK, dest, v, 0, 18)
                        return pos + 72
                    end
                end

                if co[pos] == NEWTABLE and co[pos + 4] == SETLOCAL and
                   can(pos, 2) then
                    put(pos, FOP.NEWTABLE_LOCAL, co[pos + 5], 0, 0, 2)
                    return pos + 8
                end

                -- list constructor elements: MARK + (GETLOCAL | LOADK) + SETLIST
                if pos + 8 <= n and co[pos] == MARK and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] == SETLIST and can(pos, 3) then
                    local mreg = co[pos + 1]
                    local treg = co[pos + 9]
                    local idx = co[pos + 10]
                    local v = co[pos + 5]
                    if co[pos + 4] == GETLOCAL then
                        if v ~= mreg then
                            put(pos, FOP.SETLIST_R, treg, idx, v, 3)
                            return pos + 12
                        end
                    else
                        put(pos, FOP.SETLIST_K, treg, idx, v, 3)
                        return pos + 12
                    end
                end

                -- list constructor elements: MARK + GETLOCAL + LOADK + ADD + SETLIST
                if pos + 16 <= n and co[pos] == MARK and
                   co[pos + 4] == GETLOCAL and
                   co[pos + 8] == LOADK and
                   co[pos + 12] == ADD and co[pos + 16] == SETLIST and
                   can(pos, 5) then
                    local mreg = co[pos + 1]
                    local treg = co[pos + 17]
                    local idx = co[pos + 18]
                    local a = co[pos + 5]
                    if a ~= mreg then
                        put(pos, FOP.SETLIST_ADD_RK, treg, idx, a, 5)
                        return pos + 20
                    end
                end

                -- constant comparison directly followed by JMPF
                if co[pos] == LOADK and co[pos + 4] >= EQ and co[pos + 4] <= GE and
                   co[pos + 8] == JMPF and can(pos, 3) then
                    local kind = co[pos + 4]
                    put(pos, FOP.JMPF_CMP_K, co[pos + 1], co[pos + 9], 0, 3)
                    co[pos + 4] = kind
                    return pos + 12
                end

                -- local/global condition
                if co[pos] == GETLOCAL and co[pos + 4] == JMPF and
                   can(pos, 2) then
                    put(pos, FOP.JMPF_LOCAL, co[pos + 1], co[pos + 5], 0, 2)
                    return pos + 8
                end
                if co[pos] == GETLOCAL and co[pos + 4] == JMPNIL and
                   can(pos, 2) then
                    put(pos, FOP.JMPNIL_LOCAL, co[pos + 1], co[pos + 5], 0, 2)
                    return pos + 8
                end

                -- `a:m(x)`, non-tail: fuse method lookup, receiver, one
                -- argument and the call setup. Tier 2 keys on the
                -- pre-optimizer signature, so this fusion stays available.
                if pos + 20 <= n and
                   (co[pos] == GETLOCAL or co[pos] == GETUPVAL) and
                   co[pos + 4] == SELF and
                   co[pos + 8] == MARK and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == CALLD and
                   co[pos + 17] == co[pos + 9] and
                   (co[pos + 18] == 0 or co[pos + 18] == 1) and
                   co[pos + 19] == 0 and
                   (pos + 20 > n or co[pos + 20] ~= PEEK) and
                   can(pos, 5) then
                    put(pos, FOP.CALL_METHOD_RR1,
                        (co[pos] == GETLOCAL) and 1 or 2,
                        co[pos + 1], co[pos + 5], 5)
                    co[pos + 4] = co[pos + 13]
                    co[pos + 8] = co[pos + 18]
                    return pos + 20
                end

                -- `a:m(x, y)`, non-tail, both arguments in registers.
                if pos + 20 <= n and
                   (co[pos] == GETLOCAL or co[pos] == GETUPVAL) and
                   co[pos + 4] == SELF and
                   co[pos + 8] == MARK and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == GETLOCAL and
                   co[pos + 20] == CALLD and co[pos + 21] == co[pos + 9] and
                   (co[pos + 22] == 0 or co[pos + 22] == 1) and
                   co[pos + 23] == 0 and
                   (pos + 24 > n or co[pos + 24] ~= PEEK) and
                   can(pos, 6) then
                    put(pos, FOP.CALL_METHOD_RR2,
                        (co[pos] == GETLOCAL) and 1 or 2,
                        co[pos + 1], co[pos + 5], 6)
                    co[pos + 4] = co[pos + 13]
                    co[pos + 8] = co[pos + 17]
                    co[pos + 12] = co[pos + 22]
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 20]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 20]
                    end
                    return pos + 24
                end

                -- `a:m(...)`: the method lookup and the call register in one
                -- dispatch. Argument-agnostic, so it also covers computed
                -- arguments and tail calls.
                if pos + 8 <= n and co[pos] == GETLOCAL and co[pos + 4] == SELF and
                   co[pos + 6] == 0 and co[pos + 7] == 0 and
                   co[pos + 8] == MARK and co[pos + 10] == 1 and
                   can(pos, 3) then
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    put(pos, FOP.METHOD_PREP, co[pos + 1], co[pos + 5],
                        co[pos + 9], 3)
                    return pos + 12
                end

                -- `t[k](...)`: the same fold for a table dispatch.
                if pos + 12 <= n and co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] == INDEX and co[pos + 12] == MARK and
                   co[pos + 14] == 0 and can(pos, 4) then
                    local ad = (co[pos + 4] == GETLOCAL) and co[pos + 5]
                               or -co[pos + 5]
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 8]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 8]
                    end
                    put(pos, FOP.CALL_INDEX_PREP, co[pos + 1], ad,
                        co[pos + 13], 4)
                    return pos + 16
                end

                -- table[key]
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   co[pos + 8] == INDEX and can(pos, 3) then
                    if co[pos + 4] == GETLOCAL then
                        put(pos, FOP.INDEX_RR, co[pos + 1], co[pos + 5], 0, 3)
                    else
                        put(pos, FOP.INDEX_RK, co[pos + 1], co[pos + 5], 0, 3)
                    end
                    return pos + 12
                end

                -- table.field
                if co[pos] == GETLOCAL and co[pos + 4] == FIELD and
                   can(pos, 2) then
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    put(pos, FOP.FIELD_R, co[pos + 1], co[pos + 5], 0, 2)
                    return pos + 8
                end

                -- global.field(a, b, c) -> 1 result
                if pos + 24 <= n and co[pos] == GETGLOBAL and co[pos + 4] == FIELD and
                   co[pos + 8] == MARK and co[pos + 10] == 0 and
                   (co[pos + 12] == GETLOCAL or co[pos + 12] == LOADK) and
                   (co[pos + 16] == GETLOCAL or co[pos + 16] == LOADK) and
                   (co[pos + 20] == GETLOCAL or co[pos + 20] == LOADK) and
                   co[pos + 24] == CALLD and co[pos + 25] == co[pos + 9] and
                   co[pos + 26] == 1 and co[pos + 27] == 0 and
                   (pos + 28 > n or co[pos + 28] ~= PEEK) and
                   can(pos, 7) then
                    local ad1 = (co[pos + 12] == GETLOCAL) and co[pos + 13] or -co[pos + 13]
                    local ad2 = (co[pos + 16] == GETLOCAL) and co[pos + 17] or -co[pos + 17]
                    local ad3 = (co[pos + 20] == GETLOCAL) and co[pos + 21] or -co[pos + 21]
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 24]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 24]
                    end
                    put(pos, FOP.CALL_GF_3, co[pos + 1], co[pos + 5], ad1, 7)
                    co[pos + 4] = ad2
                    co[pos + 5] = ad3
                    return pos + 28
                end

                -- global.field(a, b) -> 1 result
                if pos + 20 <= n and co[pos] == GETGLOBAL and co[pos + 4] == FIELD and
                   co[pos + 8] == MARK and co[pos + 10] == 0 and
                   (co[pos + 12] == GETLOCAL or co[pos + 12] == LOADK) and
                   (co[pos + 16] == GETLOCAL or co[pos + 16] == LOADK) and
                   co[pos + 20] == CALLD and co[pos + 21] == co[pos + 9] and
                   co[pos + 22] == 1 and co[pos + 23] == 0 and
                   (pos + 24 > n or co[pos + 24] ~= PEEK) and
                   can(pos, 6) then
                    local g = co[pos + 1]
                    local fld = co[pos + 5]
                    local ad1 = (co[pos + 12] == GETLOCAL) and co[pos + 13] or -co[pos + 13]
                    local ad2 = (co[pos + 16] == GETLOCAL) and co[pos + 17] or -co[pos + 17]
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 20]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 20]
                    end
                    put(pos, FOP.CALL_GF_2, g, fld, ad1, 6)
                    co[pos + 4] = ad2
                    return pos + 24
                end

                -- global.field(a) -> 1 result
                if pos + 16 <= n and co[pos] == GETGLOBAL and co[pos + 4] == FIELD and
                   co[pos + 8] == MARK and co[pos + 10] == 0 and
                   (co[pos + 12] == GETLOCAL or co[pos + 12] == LOADK) and
                   co[pos + 16] == CALLD and co[pos + 17] == co[pos + 9] and
                   co[pos + 18] == 1 and co[pos + 19] == 0 and
                   (pos + 20 > n or co[pos + 20] ~= PEEK) and
                   can(pos, 5) then
                    local g = co[pos + 1]
                    local fld = co[pos + 5]
                    local ad1 = (co[pos + 12] == GETLOCAL) and co[pos + 13] or -co[pos + 13]
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 16]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 16]
                    end
                    put(pos, FOP.CALL_GF_1, g, fld, ad1, 5)
                    return pos + 20
                end

                -- global.field, e.g. math.sqrt or string.sub
                if co[pos] == GETGLOBAL and co[pos + 4] == FIELD and
                   can(pos, 2) then
                    put(pos, FOP.GETGLOBAL_FIELD, co[pos + 1], co[pos + 5], 0, 2)
                    if owner and owner.indexnames then
                        owner.indexnames[pos] = owner.indexnames[pos + 4]
                        owner.indexwhat[pos] = owner.indexwhat[pos + 4]
                    end
                    return pos + 8
                end

                -- local/local and local/constant arithmetic/comparison
                if co[pos] == GETLOCAL and
                   (co[pos + 4] == GETLOCAL or co[pos + 4] == LOADK) and
                   rr[co[pos + 8]] and can(pos, 3) then
                    if co[pos + 4] == GETLOCAL then
                        put(pos, rr[co[pos + 8]], co[pos + 1], co[pos + 5], 0, 3)
                    else
                        put(pos, rk[co[pos + 8]], co[pos + 1], co[pos + 5], 0, 3)
                    end
                    return pos + 12
                end

                -- stack value op constant
                if co[pos] == LOADK and kop[co[pos + 4]] and can(pos, 2) then
                    put(pos, kop[co[pos + 4]], co[pos + 1], 0, 0, 2)
                    return pos + 8
                end

                -- GETUPVAL + MARK + GETLOCAL + GETLOCAL + CALLD
                if pos + 16 <= n and co[pos] == GETUPVAL and
                   co[pos + 4] == MARK and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == CALLD and
                   co[pos + 17] == co[pos + 5] and
                   (co[pos + 18] == 0 or co[pos + 18] == 1) and
                   co[pos + 19] == 0 and
                   (pos + 20 > n or co[pos + 20] ~= PEEK) and
                   can(pos, 5) then
                    local u = co[pos + 1]
                    local a = co[pos + 9]
                    local b = co[pos + 13]
                    local nres = co[pos + 18]
                    put(pos, FOP.CALL_U_RR2, u, a, b, 5)
                    co[pos + 4] = nres
                    return pos + 20
                end

                -- GETUPVAL + MARK + GETLOCAL + CALLD
                if pos + 12 <= n and co[pos] == GETUPVAL and
                   co[pos + 4] == MARK and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == CALLD and
                   co[pos + 13] == co[pos + 5] and
                   (co[pos + 14] == 0 or co[pos + 14] == 1) and
                   co[pos + 15] == 0 and
                   (pos + 16 > n or co[pos + 16] ~= PEEK) and
                   can(pos, 4) then
                    local u = co[pos + 1]
                    local a = co[pos + 9]
                    local nres = co[pos + 14]
                    put(pos, FOP.CALL_U_RR1, u, a, 0, 4)
                    co[pos + 4] = nres
                    return pos + 16
                end

                -- GETLOCAL + MARK + GETLOCAL + GETLOCAL + CALLD
                if pos + 16 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == MARK and co[pos + 6] == 0 and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == CALLD and
                   co[pos + 17] == co[pos + 5] and
                   (co[pos + 18] == 0 or co[pos + 18] == 1) and
                   co[pos + 19] == 0 and
                   (pos + 20 > n or co[pos + 20] ~= PEEK) and
                   can(pos, 5) then
                    local fn = co[pos + 1]
                    local a = co[pos + 9]
                    local b = co[pos + 13]
                    local nres = co[pos + 18]
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 16]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 16]
                    end
                    put(pos, FOP.CALL_R_RR2, fn, a, b, 5)
                    co[pos + 4] = nres
                    return pos + 20
                end

                -- GETLOCAL + MARK + GETLOCAL + CALLD
                if pos + 12 <= n and co[pos] == GETLOCAL and
                   co[pos + 4] == MARK and co[pos + 6] == 0 and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == CALLD and
                   co[pos + 13] == co[pos + 5] and
                   (co[pos + 14] == 0 or co[pos + 14] == 1) and
                   co[pos + 15] == 0 and
                   (pos + 16 > n or co[pos + 16] ~= PEEK) and
                   can(pos, 4) then
                    local fn = co[pos + 1]
                    local a = co[pos + 9]
                    local nres = co[pos + 14]
                    if owner and owner.callnames then
                        owner.callnames[pos] = owner.callnames[pos + 12]
                        owner.callnamewhat[pos] = owner.callnamewhat[pos + 12]
                    end
                    put(pos, FOP.CALL_R_RR1, fn, a, 0, 4)
                    co[pos + 4] = nres
                    return pos + 16
                end

                -- GETGLOBAL + MARK + GETLOCAL + GETLOCAL + CALLD
                if pos + 16 <= n and co[pos] == GETGLOBAL and
                   co[pos + 4] == MARK and co[pos + 6] == 0 and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == GETLOCAL and
                   co[pos + 16] == CALLD and
                   co[pos + 17] == co[pos + 5] and
                   (co[pos + 18] == 0 or co[pos + 18] == 1) and
                   co[pos + 19] == 0 and
                   (pos + 20 > n or co[pos + 20] ~= PEEK) and
                   can(pos, 5) then
                    local g = co[pos + 1]
                    local a = co[pos + 9]
                    local b = co[pos + 13]
                    put(pos, FOP.CALL_G_RR2, g, a, b, 5)
                    co[pos + 4] = co[pos + 18]
                    return pos + 20
                end

                -- GETGLOBAL + MARK + GETLOCAL + CALLD
                if pos + 12 <= n and co[pos] == GETGLOBAL and
                   co[pos + 4] == MARK and co[pos + 6] == 0 and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == CALLD and
                   co[pos + 13] == co[pos + 5] and
                   (co[pos + 14] == 0 or co[pos + 14] == 1) and
                   co[pos + 15] == 0 and
                   (pos + 16 > n or co[pos + 16] ~= PEEK) and
                   can(pos, 4) then
                    local g = co[pos + 1]
                    local a = co[pos + 9]
                    put(pos, FOP.CALL_G_RR1, g, a, 0, 4)
                    co[pos + 4] = co[pos + 14]
                    return pos + 16
                end
                -- 3..5 simple arguments (register or constant) through a
                -- local/upvalue/global callee, or the same with a two-operand
                -- arithmetic expression as the last argument. Argument
                -- descriptors live in the fused instruction's dead slots: a
                -- positive value is a register, a negative one a constant.
                do
                    local function is_simple(p)
                        return co[p] == GETLOCAL or co[p] == LOADK
                    end
                    local function desc(p)
                        return (co[p] == GETLOCAL) and co[p + 1] or -co[p + 1]
                    end
                    local function emit_call(nargs, adv, calloff, a1, a2, a3, a4,
                                             argop, ld, rd)
                        local kind = 3
                        if co[pos] == GETLOCAL then kind = 1
                        elseif co[pos] == GETUPVAL then kind = 2 end
                        put(pos, FOP.CALL_X_RRN, kind, co[pos + 1], nargs, adv / 4)
                        co[pos + 4] = co[pos + calloff + 2]
                        co[pos + 5] = a1
                        co[pos + 6] = a2
                        co[pos + 7] = a3
                        co[pos + 8] = a4
                        co[pos + 9] = argop
                        co[pos + 10] = ld
                        co[pos + 11] = rd
                        co[pos + 12] = 0
                        co[pos + 13] = adv
                        co[pos + 14] = calloff
                        if owner and owner.callnames then
                            owner.callnames[pos] = owner.callnames[pos + calloff]
                            owner.callnamewhat[pos] = owner.callnamewhat[pos + calloff]
                        end
                        return pos + adv
                    end
                    -- Five simple arguments need five descriptors; the
                    -- operator slot (pos + 9) stays zero and the fifth
                    -- descriptor rides in the otherwise unused pos + 12.
                    local function emit_call5(adv, calloff, a1, a2, a3, a4, a5)
                        local kind = 3
                        if co[pos] == GETLOCAL then kind = 1
                        elseif co[pos] == GETUPVAL then kind = 2 end
                        put(pos, FOP.CALL_X_RRN, kind, co[pos + 1], 5, adv / 4)
                        co[pos + 4] = co[pos + calloff + 2]
                        co[pos + 5] = a1
                        co[pos + 6] = a2
                        co[pos + 7] = a3
                        co[pos + 8] = a4
                        co[pos + 9] = 0
                        co[pos + 10] = 0
                        co[pos + 11] = 0
                        co[pos + 12] = a5
                        co[pos + 13] = adv
                        co[pos + 14] = calloff
                        if owner and owner.callnames then
                            owner.callnames[pos] = owner.callnames[pos + calloff]
                            owner.callnamewhat[pos] = owner.callnamewhat[pos + calloff]
                        end
                        return pos + adv
                    end
                    local ok_head = (co[pos] == GETLOCAL or co[pos] == GETUPVAL or
                                     co[pos] == GETGLOBAL) and
                                    co[pos + 4] == MARK and co[pos + 6] == 0
                    if ok_head then
                        if pos + 20 <= n and is_simple(pos + 8) and
                           is_simple(pos + 12) and is_simple(pos + 16) and
                           co[pos + 20] == CALLD and co[pos + 21] == co[pos + 5] and
                           (co[pos + 22] == 0 or co[pos + 22] == 1) and
                           co[pos + 23] == 0 and
                           (pos + 24 > n or co[pos + 24] ~= PEEK) and
                           can(pos, 6) then
                            return emit_call(3, 24, 20, desc(pos + 8),
                                desc(pos + 12), desc(pos + 16), 0, 0, 0, 0)
                        end
                        if pos + 24 <= n and is_simple(pos + 8) and
                           is_simple(pos + 12) and is_simple(pos + 16) and
                           is_simple(pos + 20) and
                           co[pos + 24] == CALLD and co[pos + 25] == co[pos + 5] and
                           (co[pos + 26] == 0 or co[pos + 26] == 1) and
                           co[pos + 27] == 0 and
                           (pos + 28 > n or co[pos + 28] ~= PEEK) and
                           can(pos, 7) then
                            return emit_call(4, 28, 24, desc(pos + 8),
                                desc(pos + 12), desc(pos + 16), desc(pos + 20),
                                0, 0, 0)
                        end
                        if pos + 28 <= n and is_simple(pos + 8) and
                           is_simple(pos + 12) and is_simple(pos + 16) and
                           is_simple(pos + 20) and is_simple(pos + 24) and
                           co[pos + 28] == CALLD and co[pos + 29] == co[pos + 5] and
                           (co[pos + 30] == 0 or co[pos + 30] == 1) and
                           co[pos + 31] == 0 and
                           (pos + 32 > n or co[pos + 32] ~= PEEK) and
                           can(pos, 8) then
                            return emit_call5(32, 28, desc(pos + 8),
                                desc(pos + 12), desc(pos + 16), desc(pos + 20),
                                desc(pos + 24))
                        end
                        if pos + 28 <= n and is_simple(pos + 8) and
                           is_simple(pos + 12) and is_simple(pos + 16) and
                           is_simple(pos + 20) and
                           co[pos + 24] >= ADD and co[pos + 24] <= CONCAT and
                           co[pos + 28] == CALLD and co[pos + 29] == co[pos + 5] and
                           (co[pos + 30] == 0 or co[pos + 30] == 1) and
                           co[pos + 31] == 0 and
                           (pos + 32 > n or co[pos + 32] ~= PEEK) and
                           can(pos, 8) then
                            return emit_call(3, 32, 28, desc(pos + 8),
                                desc(pos + 12), 0, 0, co[pos + 24],
                                desc(pos + 16), desc(pos + 20))
                        end
                        if pos + 32 <= n and is_simple(pos + 8) and
                           is_simple(pos + 12) and is_simple(pos + 16) and
                           is_simple(pos + 20) and is_simple(pos + 24) and
                           co[pos + 28] >= ADD and co[pos + 28] <= CONCAT and
                           co[pos + 32] == CALLD and co[pos + 33] == co[pos + 5] and
                           (co[pos + 34] == 0 or co[pos + 34] == 1) and
                           co[pos + 35] == 0 and
                           (pos + 36 > n or co[pos + 36] ~= PEEK) and
                           can(pos, 9) then
                            return emit_call(4, 36, 32, desc(pos + 8),
                                desc(pos + 12), desc(pos + 16), 0, co[pos + 28],
                                desc(pos + 20), desc(pos + 24))
                        end
                    end
                end


                return nil
            end

            local pos = 1
            while pos <= n do
                if dead[pos] then
                    pos = pos + 4
                else
                    local np = try_stmt(pos)
                    if np then pos = np else pos = pos + 4 end
                end
            end

            -- Fold the per-iteration loop-variable copy into FORLOOP.
            -- The first iteration still uses the MOV instruction after FORPREP;
            -- every following iteration is copied by FORLOOP itself.
            for pc = 1, n, 4 do
                if co[pc] == FORLOOP then
                    local ctrl = co[pc + 1]
                    local body = co[pc + 2]
                    if body >= 1 and body <= n and
                       body + 12 <= n and not dead[body] then
                        local mop = co[body]
                        if (mop == FOP.MOVLOCAL or
                            mop == FOP.MOVLOCAL_NOP or
                            mop == FOP.MOVLOCAL_CELL) and
                           co[body + 2] == ctrl then
                            local dest = co[body + 1]
                            local skip = (mop == FOP.MOVLOCAL) and 8 or 12
                            if mop == FOP.MOVLOCAL_CELL then
                                co[pc] = FOP.FORLOOP_CELL
                            else
                                co[pc] = FOP.FORLOOP_MOV
                            end
                            co[pc + 1] = ctrl
                            co[pc + 2] = dest
                            co[pc + 3] = body + skip
                            targets[body + skip] = true
                        end
                    end
                end
            end

            pos = 1
            while pos <= n do
                if dead[pos] then
                    pos = pos + 4
                else
                    local np = try_expr(pos)
                    if np then pos = np else pos = pos + 4 end
                end
            end

            -- `x == nil` / `x ~= nil` in a condition:
            -- GETLOCAL; LOADNIL 1; EQ|NE; JMPF
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 12 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == LOADNIL and co[pc + 5] == 1 and
                   (co[pc + 8] == EQ or co[pc + 8] == NE) and
                   not dead[pc + 12] and co[pc + 12] == JMPF and
                   no_targets(pc, 4) then
                    local reg = co[pc + 1]
                    local target = co[pc + 13]
                    -- `x == nil` jumps away when x is non-nil; `x ~= nil`
                    -- jumps away when x is nil.
                    if co[pc + 8] == EQ then
                        put(pc, FOP.JMPNNIL_LOCAL, reg, target, 16, 4)
                    else
                        put(pc, FOP.JMPNIL_LOCAL, reg, target, 16, 4)
                    end
                end
            end

            -- dest = dest + t[k].field
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 24 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == FOP.INDEX_RR and
                   not dead[pc + 16] and co[pc + 16] == FIELD and
                   not dead[pc + 20] and co[pc + 20] == ADD and
                   not dead[pc + 24] and co[pc + 24] == SETLOCAL and
                   co[pc + 25] == co[pc + 1] and
                   no_targets(pc, 7) then
                    local d = co[pc + 1]
                    local t = co[pc + 5]
                    local k = co[pc + 6]
                    if d ~= t and d ~= k then
                        put(pc, FOP.ASSIGN_INDEX_FIELD, d, t, k, 7)
                        co[pc + 4] = co[pc + 17]
                    end
                end
            end

            -- t[k].field pushed as one value
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 12 <= n and
                   co[pc] == FOP.INDEX_RR and
                   not dead[pc + 12] and co[pc + 12] == FIELD and
                   no_targets(pc, 4) then
                    put(pc, FOP.INDEX_FIELD, co[pc + 1], co[pc + 2], co[pc + 13], 4)
                end
            end

            -- `env.g.f(<a op b>)` -> one dispatch. The fused arithmetic that
            -- produced the argument is folded in too, so its operator and
            -- operands travel in the fused instruction's dead slots.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.GETGLOBAL_FIELD and
                   not dead[pc + 8] and co[pc + 8] == MARK and co[pc + 10] == 0 and
                   pc + 12 <= n and not dead[pc + 12] then
                    local aop = co[pc + 12]
                    if aop >= FOP.ADD_RR and aop <= FOP.POW_RK then
                        local call = pc + 24
                        local slots = 7
                        if call <= n and not dead[call] and co[call] == CALLD and
                           co[call + 1] == co[pc + 9] and
                           co[call + 2] == 1 and co[call + 3] == 0 and
                           (call + 4 > n or co[call + 4] ~= PEEK) and
                           no_targets(pc, slots) then
                            local kind = 13 + math.floor((aop - FOP.ADD_RR) / 2)
                            local ld = co[pc + 13]
                            local rd = co[pc + 14]
                            if aop % 2 == 1 then rd = -rd end
                            put(pc, FOP.CALL_GF_S1, co[pc + 1], co[pc + 2], slots * 4, slots)
                            co[pc + 4] = kind
                            co[pc + 5] = ld
                            co[pc + 6] = rd
                        end
                    end
                end
            end

            -- `f(<a op b>)` for an upvalue `f`: GETUPVAL; MARK; <arith>; CALLD.
            -- The arithmetic operands stay in their dead slots and are read by
            -- the handler; MARK's A field still holds the call's register.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == GETUPVAL and
                   not dead[pc + 4] and co[pc + 4] == MARK and co[pc + 6] == 0 and
                   pc + 20 <= n and not dead[pc + 8] then
                    local aop = co[pc + 8]
                    if aop >= FOP.ADD_RR and aop <= FOP.POW_RK then
                        local call = pc + 20
                        if not dead[call] and co[call] == CALLD and
                           co[call + 1] == co[pc + 5] and
                           (co[call + 2] == 0 or co[call + 2] == 1) and
                           co[call + 3] == 0 and
                           (call + 4 > n or co[call + 4] ~= PEEK) and
                           no_targets(pc, 6) then
                            local kind = 13 + math.floor((aop - FOP.ADD_RR) / 2)
                            local rk = (aop % 2 == 1) and 1 or 0
                            local nres = co[call + 2]
                            put(pc, FOP.CALL_UV_S1, co[pc + 1], kind, 24, 6)
                            co[pc + 4] = rk
                            co[pc + 7] = nres
                        end
                    end
                end
            end

            -- `select(k, ...)`: GETGLOBAL select; MARK; k; VARARG -1; CALLD
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == GETGLOBAL and
                   owner and owner.consts and owner.consts[co[pc + 1]] == "select" and
                   not dead[pc + 4] and co[pc + 4] == MARK and co[pc + 6] == 0 and
                   (co[pc + 8] == GETLOCAL or co[pc + 8] == LOADK) and
                   pc + 16 <= n and not dead[pc + 12] and
                   co[pc + 12] == VARARG and co[pc + 13] == -1 and
                   not dead[pc + 16] and co[pc + 16] == CALLD and
                   co[pc + 17] == co[pc + 5] and co[pc + 19] == 0 and
                   no_targets(pc, 5) then
                    local kd = (co[pc + 8] == GETLOCAL) and co[pc + 9] or -co[pc + 9]
                    put(pc, FOP.CALL_SELECT_V, co[pc + 1], kd, co[pc + 18], 5)
                end
            end

            -- Push a known callee and its call register in one dispatch:
            -- GETLOCAL/GETUPVAL/GETGLOBAL; MARK. Runs last so the specialised
            -- call fusions above still see the plain MARK shape.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 4 <= n and
                   (co[pc] == GETLOCAL or co[pc] == GETUPVAL or co[pc] == GETGLOBAL) and
                   not dead[pc + 4] and co[pc + 4] == MARK and co[pc + 6] == 0 and
                   no_targets(pc, 2) then
                    local kind = (co[pc] == GETLOCAL) and 1
                                 or ((co[pc] == GETUPVAL) and 2 or 3)
                    put(pc, FOP.PUSH_CALL_FN, kind, co[pc + 1], co[pc + 5], 2)
                end
            end

            -- Zero-argument calls. `PUSH_CALL_FN + CALLD` (function in a
            -- local/upvalue/global) and `GETLOCAL/GETUPVAL + FIELD + MARK +
            -- CALLD` (a zero-argument method) each collapse to one dispatch.
            -- The CALLD instruction is left intact for the runtime fallback.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 12 <= n and
                   co[pc] == FOP.PUSH_CALL_FN and
                   co[pc + 4] == MARK and co[pc + 6] == 0 and
                   co[pc + 8] == CALLD and co[pc + 9] == co[pc + 3] and
                   (co[pc + 10] == 0 or co[pc + 10] == 1 or
                    co[pc + 10] == 2) and
                   co[pc + 11] == 0 and
                   not targets[pc + 4] and not targets[pc + 8] and
                   (pc + 12 > n or co[pc + 12] ~= PEEK) then
                    local kind = co[pc + 1]
                    if kind >= 1 and kind <= 3 then
                        if owner and owner.callnames then
                            owner.callnames[pc] = owner.callnames[pc + 8]
                            owner.callnamewhat[pc] = owner.callnamewhat[pc + 8]
                        end
                        put(pc, FOP.CALL_0, kind, co[pc + 2], co[pc + 3], 3)
                    end
                elseif not dead[pc] and pc + 16 <= n and
                       (co[pc] == GETLOCAL or co[pc] == GETUPVAL) and
                       not dead[pc + 4] and co[pc + 4] == FIELD and
                       not dead[pc + 8] and co[pc + 8] == MARK and
                       co[pc + 10] == 0 and
                       not dead[pc + 12] and co[pc + 12] == CALLD and
                       co[pc + 13] == co[pc + 9] and
                       (co[pc + 14] == 0 or co[pc + 14] == 1 or
                        co[pc + 14] == 2) and
                       co[pc + 15] == 0 and
                       (pc + 16 > n or co[pc + 16] ~= PEEK) and
                       not targets[pc + 4] and not targets[pc + 8] and
                       not targets[pc + 12] then
                    local kind = (co[pc] == GETLOCAL) and 4 or 5
                    if owner and owner.callnames then
                        owner.callnames[pc] = owner.callnames[pc + 12]
                        owner.callnamewhat[pc] = owner.callnamewhat[pc + 12]
                        owner.indexnames[pc] = owner.indexnames[pc + 4]
                        owner.indexwhat[pc] = owner.indexwhat[pc + 4]
                    end
                    put(pc, FOP.CALL_0, kind, co[pc + 1], co[pc + 5], 4)
                    co[pc + 5] = co[pc + 9]
                    co[pc + 6] = co[pc + 14]
                    co[pc + 7] = 16
                elseif not dead[pc] and pc + 16 <= n and
                       co[pc] == FOP.FIELD_R and
                       not dead[pc + 8] and co[pc + 8] == MARK and
                       co[pc + 10] == 0 and
                       not dead[pc + 12] and co[pc + 12] == CALLD and
                       co[pc + 13] == co[pc + 9] and
                       (co[pc + 14] == 0 or co[pc + 14] == 1 or
                        co[pc + 14] == 2) and
                       co[pc + 15] == 0 and
                       (pc + 16 > n or co[pc + 16] ~= PEEK) and
                       not targets[pc + 4] and not targets[pc + 8] and
                       not targets[pc + 12] then
                    if owner and owner.callnames then
                        owner.callnames[pc] = owner.callnames[pc + 12]
                        owner.callnamewhat[pc] = owner.callnamewhat[pc + 12]
                    end
                    put(pc, FOP.CALL_0, 6, co[pc + 1], co[pc + 2], 4)
                    co[pc + 5] = co[pc + 9]
                    co[pc + 6] = co[pc + 14]
                    co[pc + 7] = 16
                end
            end

            -- `return f(a, b, c)` for an upvalue f: the callee push, the three
            -- register/arithmetic arguments and the tail call in one dispatch.
            -- Accepts both the raw `GETUPVAL; MARK` head and the already-fused
            -- `PUSH_CALL_FN` form, since that pass runs first.
            for pc = 1, n, 4 do
                local u, mreg
                if not dead[pc] and co[pc] == FOP.PUSH_CALL_FN and co[pc + 1] == 2 then
                    u, mreg = co[pc + 2], co[pc + 3]
                elseif not dead[pc] and co[pc] == GETUPVAL and
                       not dead[pc + 4] and co[pc + 4] == MARK and co[pc + 6] == 0 then
                    u, mreg = co[pc + 1], co[pc + 5]
                end
                if u then
                    local q = pc + 8
                    local kinds, d1s, d2s = {}, {}, {}
                    local ok = q <= n
                    for i = 1, 3 do
                        local op = ok and q <= n and co[q] or nil
                        if not op or dead[q] then
                            ok = false
                            break
                        end
                        if op == GETLOCAL then
                            kinds[i], d1s[i], d2s[i] = 0, co[q + 1], 0
                            q = q + 4
                        elseif op >= FOP.ADD_RR and op <= FOP.POW_RK then
                            -- The interior slots of an already-fused arithmetic
                            -- instruction are marked dead; the head is what
                            -- matters here.
                            local d2 = co[q + 2]
                            if op % 2 == 1 then d2 = -d2 end
                            kinds[i] = 13 + math.floor((op - FOP.ADD_RR) / 2)
                            d1s[i], d2s[i] = co[q + 1], d2
                            q = q + 12
                        else
                            ok = false
                            break
                        end
                    end
                    local slots = (q - pc) / 4 + 1
                    if ok and q <= n and not dead[q] and co[q] == CALLD and
                       co[q + 1] == mreg and co[q + 3] == 1 and
                       no_targets(pc, slots) then
                        put(pc, FOP.TAIL_CALL_UV3, u, q + 4 - pc, mreg, slots)
                        for i = 1, 3 do
                            local at = pc + 8 + (i - 1) * 3
                            co[at], co[at + 1], co[at + 2] = kinds[i], d1s[i], d2s[i]
                        end
                    end
                end
            end

            -- Three consecutive constant list elements -> one store.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.SETLIST_K then
                    local p2, p3 = pc + 12, pc + 24
                    if p3 <= n and
                       not dead[p2] and not dead[p3] and
                       co[p2] == FOP.SETLIST_K and co[p3] == FOP.SETLIST_K and
                       co[pc + 1] == co[p2 + 1] and co[pc + 1] == co[p3 + 1] and
                       co[pc + 2] + 1 == co[p2 + 2] and
                       co[pc + 2] + 2 == co[p3 + 2] and
                       no_targets(pc, 9) then
                        local treg = co[pc + 1]
                        local idx = co[pc + 2]
                        local k1, k2, k3 = co[pc + 3], co[p2 + 3], co[p3 + 3]
                        local nb = pc - 8
                        if idx == 1 and nb >= 1 and not dead[nb] and
                           co[nb] == FOP.NEWTABLE_LOCAL and
                           co[nb + 1] == treg and no_targets(nb, 11) then
                            put(nb, FOP.NEWTABLE_LIST3_K, treg, k1, k2, 11)
                            co[nb + 4] = k3
                        else
                            put(pc, FOP.SETLIST3_K, treg, idx, k1, 9)
                            co[pc + 4] = k2
                            co[pc + 5] = k3
                        end
                    end
                end
            end

            -- Left-to-right arithmetic chains: `k <op> a`, `<stack> <op> a`,
            -- `<stack> <op> k`. These run after the register/register and
            -- register/constant fusions, which cover the leftmost-operand cases.
            for pc = 1, n, 4 do
                if not dead[pc] then
                    local bop = co[pc + 8]
                    if pc + 8 <= n and co[pc] == LOADK and co[pc + 4] == GETLOCAL and
                       not dead[pc + 4] and not dead[pc + 8] and
                       bop >= ADD and bop <= CONCAT and can(pc, 3) then
                        local kind = bop
                        put(pc, FOP.PUSH_OP_RK, co[pc + 1], co[pc + 5], 0, 3)
                        co[pc + 4] = kind
                    else
                        local op2 = co[pc + 4]
                        if pc + 4 <= n and op2 >= ADD and op2 <= CONCAT and not dead[pc + 4] then
                            if co[pc] == GETLOCAL and can(pc, 2) then
                                local r = co[pc + 1]
                                put(pc, FOP.PUSH_OP_RS, r, 0, 0, 2)
                                co[pc + 4] = op2
                            elseif co[pc] == LOADK and can(pc, 2) then
                                local k = co[pc + 1]
                                put(pc, FOP.PUSH_OP_KS, k, 0, 0, 2)
                                co[pc + 4] = op2
                            end
                        end
                    end
                end
            end

            -- `v[j + k]`: GETLOCAL v; ADD_RK j k; INDEX.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 16 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == FOP.ADD_RK and
                   dead[pc + 8] and dead[pc + 12] and
                   not dead[pc + 16] and co[pc + 16] == INDEX and
                   no_targets(pc, 5) then
                    put(pc, FOP.INDEX_ADD_RK, co[pc + 1], co[pc + 5], co[pc + 6], 5)
                end
            end

            -- `t[x + upvalue]` / `t[upvalue + x]`: the base table was pushed
            -- onto the expression stack before the key. Four dispatches
            -- (GETLOCAL, GETUPVAL, ADD, INDEX) collapse to one; the runtime
            -- keeps the table at the stack top, exactly as a normal INDEX
            -- would find it.
            for pc = 1, n, 4 do
                if not dead[pc] and not targets[pc] and pc + 12 <= n and
                   co[pc + 8] == ADD and co[pc + 12] == INDEX and
                   not dead[pc + 4] and not dead[pc + 12] and
                   (can(pc, 4) or
                    (dead[pc + 8] and co[pc + 4] == FOP.PUSH_OP_RS and
                     no_targets(pc, 4))) then
                    if co[pc] == GETLOCAL and co[pc + 4] == GETUPVAL then
                        put(pc, FOP.INDEX_ADD_UV, co[pc + 1], co[pc + 5], 0, 4)
                    elseif co[pc] == GETUPVAL and co[pc + 4] == GETLOCAL then
                        put(pc, FOP.INDEX_ADD_UV, co[pc + 5], co[pc + 1], 1, 4)
                    elseif co[pc] == GETUPVAL and
                           co[pc + 4] == FOP.PUSH_OP_RS then
                        -- `t[upvalue + x]`: the arithmetic chain pass already
                        -- folded `GETLOCAL x; ADD` into PUSH_OP_RS.
                        put(pc, FOP.INDEX_ADD_UV, co[pc + 5], co[pc + 1], 1, 4)
                    end
                end
            end

            -- `x + upvalue` / `upvalue + x` pushed as one value. This is the
            -- shape the index fusion above did not consume (call arguments,
            -- further arithmetic, a following store).
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 8 <= n and
                   co[pc + 8] == ADD and not dead[pc + 4] and
                   (can(pc, 3) or
                    (dead[pc + 8] and co[pc + 4] == FOP.PUSH_OP_RS and
                     no_targets(pc, 3))) then
                    if co[pc] == GETLOCAL and co[pc + 4] == GETUPVAL then
                        put(pc, FOP.PUSH_ADD_UV, co[pc + 1], co[pc + 5], 0, 3)
                    elseif co[pc] == GETUPVAL and co[pc + 4] == GETLOCAL then
                        put(pc, FOP.PUSH_ADD_UV, co[pc + 5], co[pc + 1], 1, 3)
                    elseif co[pc] == GETUPVAL and
                           co[pc + 4] == FOP.PUSH_OP_RS then
                        put(pc, FOP.PUSH_ADD_UV, co[pc + 5], co[pc + 1], 0, 3)
                        co[pc + 4] = 1
                    end
                end
            end

            -- `dest = x + upvalue`: the pushed sum is stored by the next
            -- SETLOCAL; fold the store into the same instruction.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.PUSH_ADD_UV and
                   pc + 12 <= n and not dead[pc + 12] and
                   co[pc + 12] == SETLOCAL and no_targets(pc, 4) then
                    put(pc, FOP.ASSIGN_RUV,
                        co[pc + 1], co[pc + 2], co[pc + 13], 4)
                end
            end

            -- `dest = c + b * a` left on the expression stack by MUL; ADD; SETLOCAL.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 8 <= n and
                   co[pc] == MUL and
                   not dead[pc + 4] and co[pc + 4] == ADD and
                   not dead[pc + 8] and co[pc + 8] == SETLOCAL and
                   no_targets(pc, 3) then
                    put(pc, FOP.MUL_ADD_SETLOCAL, co[pc + 9], 0, 0, 3)
                end
            end

            -- `t[k] <op> v` followed by JMPF, with an upvalue/local table
            -- and a local/constant right operand.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   (co[pc] == GETUPVAL or co[pc] == GETLOCAL) and
                   co[pc + 4] == GETLOCAL and
                   co[pc + 8] == INDEX and
                   (co[pc + 12] == GETLOCAL or co[pc + 12] == LOADK) and
                   co[pc + 16] >= EQ and co[pc + 16] <= GE and
                   co[pc + 20] == JMPF and
                   no_targets(pc, 6) then
                    local td = co[pc] == GETUPVAL and -co[pc + 1] or co[pc + 1]
                    local kd = co[pc + 5]
                    local vd = co[pc + 12] == LOADK and -co[pc + 13] or co[pc + 13]
                    local kind = co[pc + 16]
                    local target = co[pc + 21]
                    put(pc, FOP.INDEX_CMP_JMPF, td, kd, vd, 6)
                    co[pc + 4] = kind
                    co[pc + 5] = target
                end
            end

            -- Same comparison when `GETLOCAL t; GETLOCAL k; INDEX` was already
            -- folded into INDEX_RR.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   co[pc] == FOP.INDEX_RR and
                   (co[pc + 12] == GETLOCAL or co[pc + 12] == LOADK) and
                   co[pc + 16] >= EQ and co[pc + 16] <= GE and
                   co[pc + 20] == JMPF and
                   no_targets(pc, 6) then
                    local td = co[pc + 1]
                    local kd = co[pc + 2]
                    local vd = co[pc + 12] == LOADK and -co[pc + 13] or co[pc + 13]
                    local kind = co[pc + 16]
                    local target = co[pc + 21]
                    put(pc, FOP.INDEX_CMP_JMPF, td, kd, vd, 6)
                    co[pc + 4] = kind
                    co[pc + 5] = target
                elseif not dead[pc] and pc + 20 <= n and
                       co[pc] == FOP.INDEX_RR and
                       not dead[pc + 12] and co[pc + 12] == FOP.JMPF_CMP_K and
                       no_targets(pc, 6) then
                    -- The constant comparison was already folded with its
                    -- JMPF, so the indexed value is on the stack and the
                    -- right operand is a constant.
                    local td = co[pc + 1]
                    local kd = co[pc + 2]
                    local vd = -co[pc + 13]
                    local kind = co[pc + 16]
                    local target = co[pc + 14]
                    put(pc, FOP.INDEX_CMP_JMPF, td, kd, vd, 6)
                    co[pc + 4] = kind
                    co[pc + 5] = target
                end
            end

            -- `v[j + k]` pushed immediately before a two-argument upvalue call.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   co[pc] == FOP.INDEX_ADD_RK and
                   not dead[pc + 20] and co[pc + 20] == FOP.CALL_U_RR2 and
                   co[pc + 24] == 1 and
                   no_targets(pc, 10) then
                    put(pc, FOP.INDEX_ADD_RK_CALL_U_RR2,
                        co[pc + 1], co[pc + 2], co[pc + 3], 10)
                    co[pc + 4] = co[pc + 21]
                    co[pc + 5] = co[pc + 22]
                    co[pc + 6] = co[pc + 23]
                    co[pc + 7] = 1
                end
            end

            -- `dest = c + b * a` immediately followed by the numeric-for back-edge.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 12 <= n and
                   co[pc] == FOP.MUL_ADD_SETLOCAL and
                   not dead[pc + 12] and co[pc + 12] == FOP.FORLOOP_MOV and
                   no_targets(pc, 4) then
                    put(pc, FOP.MUL_ADD_SETLOCAL_FORLOOP,
                        co[pc + 1], co[pc + 13], co[pc + 14], 4)
                    co[pc + 4] = co[pc + 15]
                end
            end

            -- `acc = acc + v * (a / b)` at the end of a numeric for.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 4 <= n and
                   co[pc] == DIV and
                   not dead[pc + 4] and
                   co[pc + 4] == FOP.MUL_ADD_SETLOCAL_FORLOOP and
                   no_targets(pc, 5) then
                    put(pc, FOP.DIV_MUL_ADD_SETLOCAL_FORLOOP,
                        co[pc + 5], co[pc + 6], co[pc + 7], 5)
                    co[pc + 4] = co[pc + 8]
                end
            end

            -- `k / x` followed by the loop-end multiply/add/store.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 4 <= n and
                   co[pc] == FOP.DIV_K and
                   not dead[pc + 4] and
                   co[pc + 4] == FOP.MUL_ADD_SETLOCAL_FORLOOP and
                   no_targets(pc, 5) then
                    put(pc, FOP.DIV_K_MUL_ADD_SETLOCAL_FORLOOP,
                        co[pc + 1], co[pc + 5], co[pc + 6], 5)
                    co[pc + 4] = co[pc + 7]
                    co[pc + 5] = co[pc + 8]
                end
            end

            -- `dest = (a - b) + c`: SUB_RR + PUSH_OP_RS(ADD) + SETLOCAL.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   co[pc] == FOP.SUB_RR and
                   not dead[pc + 12] and co[pc + 12] == FOP.PUSH_OP_RS and
                   co[pc + 16] == 13 and
                   not dead[pc + 20] and co[pc + 20] == SETLOCAL and
                   no_targets(pc, 6) then
                    put(pc, FOP.ASSIGN_SUB_ADD, co[pc + 21], co[pc + 1], co[pc + 2], 6)
                    co[pc + 4] = co[pc + 13]
                end
            end

            -- `(a + b) <op> k` followed by JMPF.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 20 <= n and
                   co[pc] == FOP.ADD_RR and
                   not dead[pc + 12] and co[pc + 12] == FOP.JMPF_CMP_K and
                   co[pc + 16] >= EQ and co[pc + 16] <= GE and
                   no_targets(pc, 6) then
                    put(pc, FOP.ADD_JMPF_K, co[pc + 1], co[pc + 2], co[pc + 13], 6)
                    co[pc + 4] = co[pc + 16]
                    co[pc + 5] = co[pc + 14]
                end
            end

            -- `t[a][b]`: INDEX_RR then GETLOCAL key2 then INDEX.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 16 <= n and
                   co[pc] == FOP.INDEX_RR and
                   not dead[pc + 12] and co[pc + 12] == GETLOCAL and
                   not dead[pc + 16] and co[pc + 16] == INDEX and
                   no_targets(pc, 5) then
                    put(pc, FOP.INDEX_INDEX_RR, co[pc + 1], co[pc + 2], co[pc + 13], 5)
                end
            end

            -- Higher-order arithmetic fusions
            for pc = 1, n, 4 do
                if not dead[pc] then
                    -- PUSH_OP_RS + ADD -> PUSH_OP_RS_ADD
                    if pc + 8 <= n and co[pc] == FOP.PUSH_OP_RS and
                       not dead[pc + 8] and co[pc + 8] == ADD and
                       not targets[pc + 8] then
                        put(pc, FOP.PUSH_OP_RS_ADD, co[pc + 1], co[pc + 4], 0, 3)
                    -- ADD_RR + PUSH_OP_KS(ADD) -> ADD_RR_ADD_K
                    elseif pc + 16 <= n and co[pc] == FOP.ADD_RR and
                       not dead[pc + 12] and co[pc + 12] == FOP.PUSH_OP_KS and
                       co[pc + 16] == 13 and not targets[pc + 12] then
                        local r1 = co[pc + 1]
                        local r2 = co[pc + 2]
                        local k = co[pc + 13]
                        put(pc, FOP.ADD_RR_ADD_K, r1, r2, k, 5)
                    -- PUSH_OP_RS(ADD) + PUSH_OP_KS(ADD) -> ADD_R_ADD_K
                    elseif pc + 12 <= n and co[pc] == FOP.PUSH_OP_RS and co[pc + 4] == 13 and
                           not dead[pc + 8] and co[pc + 8] == FOP.PUSH_OP_KS and
                           co[pc + 12] == 13 and not targets[pc + 8] then
                        local r = co[pc + 1]
                        local k = co[pc + 9]
                        put(pc, FOP.ADD_R_ADD_K, r, k, 0, 4)
                    -- MUL + PUSH_OP_KS(DIV) -> MUL_DIV_K
                    elseif pc + 8 <= n and co[pc] == MUL and
                           not dead[pc + 4] and co[pc + 4] == FOP.PUSH_OP_KS and
                           co[pc + 8] == 16 and not targets[pc + 4] then
                        local k = co[pc + 5]
                        put(pc, FOP.MUL_DIV_K, k, 0, 0, 3)
                    -- DIV + RET 1 -> DIV_RET
                    elseif pc + 4 <= n and co[pc] == DIV and
                           not dead[pc + 4] and co[pc + 4] == RET and
                           co[pc + 5] == 1 and not targets[pc + 4] then
                        put(pc, FOP.DIV_RET, 1, 0, 0, 2)
                    end
                end
            end

            -- nbody-style indexed update with upvalues:
            -- GETUPVAL t; LOADK k; INDEX; GETUPVAL x; PUSH_OP_RS y(MUL);
            -- GETUPVAL z; MUL; SUB/ADD; SETINDEX.
            -- GETUPVAL t; LOADK k; INDEX; GETUPVAL x; PUSH_OP_RS y(MUL);
            -- GETUPVAL z; MUL; SUB/ADD; SETINDEX.
            for pc = 17, n, 4 do
                if not dead[pc] and pc + 36 <= n and
                   co[pc] == GETUPVAL and
                   co[pc + 4] == LOADK and
                   co[pc + 8] == INDEX and
                   co[pc + 12] == GETUPVAL and
                   not dead[pc + 16] and co[pc + 16] == FOP.PUSH_OP_RS and
                   co[pc + 20] == 15 and
                   co[pc + 24] == GETUPVAL and
                   co[pc + 28] == MUL and
                   not dead[pc + 32] and
                   (co[pc + 32] == SUB or co[pc + 32] == ADD) and
                   not dead[pc + 36] and co[pc + 36] == SETINDEX and
                   not dead[pc - 16] and co[pc - 16] == GETUPVAL and
                   co[pc - 15] == co[pc + 1] and
                   not dead[pc - 12] and co[pc - 12] == FOP.SETLOCAL_K and
                   co[pc - 11] == co[pc + 38] and
                   co[pc - 10] == co[pc + 5] and
                   dead[pc - 8] and
                   not dead[pc - 4] and co[pc - 4] == SETLOCAL and
                   co[pc - 3] == co[pc + 37] and
                   no_targets(pc - 16, 5) and
                   no_targets(pc, 10) then
                    local sign = co[pc + 32] == SUB and 0 or 1
                    local table_reg = co[pc + 37]
                    local key_reg = co[pc + 38]
                    local xd = -co[pc + 13]
                    local yd = co[pc + 17]
                    local zd = -co[pc + 25]
                    put(pc, FOP.SETINDEX_MUL3, table_reg, key_reg, sign, 10)
                    co[pc + 4] = xd
                    co[pc + 5] = yd
                    co[pc + 6] = zd
                end
            end

            -- Two-term indexed update: t[k] = t[k] +/- a * t[k2].
            for pc = 17, n, 4 do
                if not dead[pc] and pc + 36 <= n and
                   co[pc] == GETUPVAL and
                   co[pc + 4] == LOADK and
                   co[pc + 8] == INDEX and
                   co[pc + 12] == GETLOCAL and
                   co[pc + 16] == GETUPVAL and
                   co[pc + 20] == LOADK and
                   co[pc + 24] == INDEX and
                   co[pc + 28] == MUL and
                   not dead[pc + 32] and
                   (co[pc + 32] == SUB or co[pc + 32] == ADD) and
                   not dead[pc + 36] and co[pc + 36] == SETINDEX and
                   not dead[pc - 16] and co[pc - 16] == GETUPVAL and
                   co[pc - 15] == co[pc + 1] and
                   not dead[pc - 12] and co[pc - 12] == FOP.SETLOCAL_K and
                   co[pc - 11] == co[pc + 38] and
                   co[pc - 10] == co[pc + 5] and
                   dead[pc - 8] and
                   not dead[pc - 4] and co[pc - 4] == SETLOCAL and
                   co[pc - 3] == co[pc + 37] and
                   no_targets(pc - 16, 5) and
                   no_targets(pc, 10) then
                    local sign = co[pc + 32] == SUB and 0 or 1
                    local table_reg = co[pc + 37]
                    local key_reg = co[pc + 38]
                    local ad = co[pc + 13]
                    local kd = -co[pc + 21]
                    put(pc, FOP.SETINDEX_MUL2, table_reg, key_reg, sign, 10)
                    co[pc + 4] = ad
                    co[pc + 5] = kd
                end
            end

            -- `dest = k * a * b +/- c`, the mandelbrot inner assignment.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 28 <= n and
                   co[pc] == FOP.PUSH_OP_RK and co[pc + 4] == 15 and
                   not dead[pc + 12] and co[pc + 12] == FOP.PUSH_OP_RS and
                   co[pc + 16] == 15 and
                   not dead[pc + 20] and co[pc + 20] == FOP.PUSH_OP_RS and
                   co[pc + 24] == 13 and
                   not dead[pc + 28] and co[pc + 28] == SETLOCAL and
                   no_targets(pc, 8) then
                    local fused = FOP.ASSIGN_MUL3_ADD
                    local dest = co[pc + 29]
                    local k = co[pc + 1]
                    local b = co[pc + 2]
                    local c = co[pc + 13]
                    local d = co[pc + 21]
                    put(pc, fused, dest, k, b, 8)
                    co[pc + 4] = c
                    co[pc + 5] = d
                end
            end

            -- Fold `(value % K) == K2` and `(value % reg) == K2` + JMPF into one branch.
            for pc = 1, n, 4 do
                local jop = co[pc + 12]
                if (co[pc] == FOP.MOD_RK or co[pc] == FOP.MOD_RR) and
                   pc + 20 <= n and
                   (jop == FOP.JMPF_CMP_K and co[pc + 16] == EQ) and
                   not dead[pc] and not targets[pc + 4] and
                   not targets[pc + 8] and not targets[pc + 12] and
                   not targets[pc + 20] then
                    local r = co[pc + 1]
                    local kmod = co[pc + 2]
                    local keq = co[pc + 13]
                    co[pc] = co[pc] == FOP.MOD_RK and FOP.JMPF_MOD_EQ_K or FOP.JMPF_MOD_RR_EQ_K
                    co[pc + 1] = r
                    co[pc + 2] = kmod
                    co[pc + 3] = keq
                    for i = 1, 5 do
                        dead[pc + i * 4] = true
                    end
                end
            end

            -- Fold the first body operation into FORLOOP as well. This
            -- removes one dispatch per iteration for the hot numeric-loop
            -- patterns `sum = sum + i`, `t[i] = i`, and similar.
            -- `bt = co[pc + 3]` points directly at the first instruction
            -- after the loop-variable copy (`MOVLOCAL`, `MOVLOCAL_NOP`, or
            -- `MOVLOCAL_CELL`).
            for pc = 1, n, 4 do
                if co[pc] == FOP.FORLOOP_MOV then
                    local ctrl = co[pc + 1]
                    local dest = co[pc + 2]
                    local bt = co[pc + 3]
                    local mv2 = bt - 8
                    local mv3 = bt - 12
                    local valid_mv =
                        (mv2 >= 1 and co[mv2] == FOP.MOVLOCAL and
                         not dead[mv2] and co[mv2 + 2] == ctrl) or
                        (mv3 >= 1 and
                         (co[mv3] == FOP.MOVLOCAL_NOP or
                          co[mv3] == FOP.MOVLOCAL_CELL) and
                         not dead[mv3] and co[mv3 + 2] == ctrl)
                    if valid_mv and bt >= 1 and bt + 16 <= n and not dead[bt] then
                        local bop = co[bt]
                        local fused, nxt
                        if bop == FOP.ASSIGN_MOD_ADD_MUL_RK and bt + 32 == pc then
                            fused, nxt = FOP.FORLOOP_MOD_ADD_MUL_RK, bt + 32
                        elseif bop == FOP.ASSIGN_RR and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_RR, bt + 16
                        elseif bop == FOP.ASSIGN_CELL and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_CELL, bt + 16
                        elseif bop == FOP.ASSIGN_UV and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_UV, bt + 16
                        elseif bop == FOP.ASSIGN_RK and co[bt + 4] == 13 then
                            if bt + 40 == pc and
                               not targets[bt + 16] and
                               not dead[bt + 16] and
                               co[bt + 16] == FOP.SETINDEX_RR and
                               co[bt + 1] ~= dest and co[bt + 1] ~= ctrl and
                               co[bt + 1] ~= ctrl + 1 and
                               co[bt + 1] ~= ctrl + 2 and
                               co[bt + 18] == co[bt + 1] and
                               co[bt + 19] == dest then
                                -- `c = c + k; out[c] = i`: whole-loop form.
                                fused, nxt = FOP.FORLOOP_FAST, bt + 40
                            else
                                fused, nxt = FOP.FORLOOP_ADD_RK, bt + 16
                            end
                        elseif bop == FOP.ASSIGN_INDEX and co[bt + 4] == 13 and
                               bt + 24 <= n then
                            fused, nxt = FOP.FORLOOP_ADD_INDEX, bt + 24
                        elseif bop == FOP.SETINDEX_RR and
                               bt + 24 <= n then
                            fused, nxt = FOP.FORLOOP_SETINDEX_RR, bt + 24
                        elseif bop == FOP.SETINDEX_RK and
                               bt + 24 <= n then
                            fused, nxt = FOP.FORLOOP_SETINDEX_RK, bt + 24
                        elseif bop == FOP.ASSIGN_RR and co[bt + 4] == 14 then
                            fused, nxt = FOP.FORLOOP_SUB_RR, bt + 16
                        elseif bop == FOP.ASSIGN_RK and co[bt + 4] == 14 then
                            fused, nxt = FOP.FORLOOP_SUB_RK, bt + 16
                        elseif bop == FOP.ASSIGN_RR and co[bt + 4] >= 15 and
                               co[bt + 4] <= 19 then
                            fused, nxt = FOP.FORLOOP_ASSIGN_RR, bt + 16
                        elseif bop == FOP.ASSIGN_RK and co[bt + 4] >= 15 and
                               co[bt + 4] <= 19 then
                            fused, nxt = FOP.FORLOOP_ASSIGN_RK, bt + 16
                        elseif bop == FOP.JMPF_MOD_RR_EQ_K and
                               bt + 24 <= n then
                            fused, nxt = FOP.FORLOOP_MOD_RR_EQ_K, bt + 24
                        elseif bop == FOP.NEWTABLE_SETINDEX_R then
                            local adv = co[bt + 4] or 40
                            if adv == 44 then
                                if bt + 44 <= n then
                                    fused, nxt = FOP.FORLOOP_NEWTABLE_SETINDEX_R, bt + 44
                                end
                            elseif bt + 40 <= n then
                                fused, nxt = FOP.FORLOOP_NEWTABLE_SETINDEX_R, bt + 40
                            end
                        end
                        if fused then
                            co[pc] = fused
                            co[pc + 1] = ctrl
                            co[pc + 2] = dest
                            co[pc + 3] = bt
                            targets[nxt] = true
                        end
                    end
                end
            end

            -- Sieve-style numeric loop: `for i = ..., ... do t[i] = true end`.
            -- Body: GETLOCAL t; MOVLOCAL kc i; SETLOCAL tc; LOADBOOL 1; SETINDEX tc kc.
            for pc = 1, n, 4 do
                if co[pc] == FOP.FORLOOP_MOV and not dead[pc] then
                    local dest = co[pc + 2]
                    local body = co[pc + 3]
                    if body >= 1 and body + 24 == pc and body + 24 <= n and
                       not dead[body] and co[body] == GETLOCAL and
                       not dead[body + 4] and co[body + 4] == FOP.MOVLOCAL and
                       co[body + 5] == co[body + 22] and
                       co[body + 6] == dest and
                       dead[body + 8] and
                       not dead[body + 12] and co[body + 12] == SETLOCAL and
                       co[body + 13] == co[body + 21] and
                       co[body + 16] == LOADBOOL and
                       (co[body + 17] == 0 or co[body + 17] == 1) and
                       not dead[body + 20] and co[body + 20] == SETINDEX and
                       no_targets(body, 6) then
                        co[pc] = FOP.FORLOOP_SETTRUE
                    end
                end
            end

            -- `t[i], t[j] = t[j], t[i]` after the first pass has fused the
            -- indexed reads into INDEX_RR.  Keep this in a second pass: at
            -- the assignment's first instruction the future INDEX_RR pair
            -- does not exist yet.
            local spos = 1
            while spos <= n do
                if not dead[spos] and spos + 64 <= n and
                   co[spos] == GETLOCAL and
                   co[spos + 4] == FOP.MOVLOCAL and
                   co[spos + 12] == SETLOCAL and
                   co[spos + 16] == GETLOCAL and
                   co[spos + 20] == FOP.MOVLOCAL and
                   co[spos + 28] == SETLOCAL and
                   co[spos + 32] == FOP.INDEX_RR and
                   co[spos + 44] == FOP.INDEX_RR and
                   co[spos + 56] == SETINDEX and
                   co[spos + 60] == SETINDEX and
                   no_targets(spos, 16) then
                    local table_reg = co[spos + 1]
                    local k1_temp = co[spos + 5]
                    local k1_src = co[spos + 6]
                    local base1 = co[spos + 13]
                    local table2 = co[spos + 17]
                    local k2_temp = co[spos + 21]
                    local k2_src = co[spos + 22]
                    local base2 = co[spos + 29]
                    local idx1_table = co[spos + 33]
                    local idx1_key = co[spos + 34]
                    local idx2_table = co[spos + 45]
                    local idx2_key = co[spos + 46]
                    local set2_base = co[spos + 57]
                    local set2_key = co[spos + 58]
                    local set1_base = co[spos + 61]
                    local set1_key = co[spos + 62]
                    if table_reg == table2 and
                       idx1_table == table_reg and idx2_table == table_reg and
                       k1_temp == set1_key and k2_temp == set2_key and
                       base1 == set1_base and base2 == set2_base and
                       k1_src == idx2_key and k2_src == idx1_key then
                        put(spos, FOP.SWAP_INDEX, table_reg, k1_src, k2_src, 16)
                        spos = spos + 64
                    else
                        spos = spos + 4
                    end
                else
                    spos = spos + 4
                end
            end

            -- Fold `zi = k * zr * zi + ci; zr = zr2 - zi2 + cr` (mandelbrot).
            for pc = 1, n, 4 do
                if not dead[pc] and not dead[pc + 32] and
                   not targets[pc + 32] and pc + 52 <= n and
                   co[pc] == FOP.ASSIGN_MUL3_ADD and
                   co[pc + 32] == FOP.ASSIGN_SUB_ADD and
                   co[pc + 1] ~= co[pc + 34] and
                   co[pc + 1] ~= co[pc + 35] and
                   co[pc + 1] ~= co[pc + 36] then
                    co[pc] = FOP.MANDEL_STEP
                    co[pc + 6] = co[pc + 33]
                    co[pc + 7] = co[pc + 34]
                    co[pc + 8] = co[pc + 35]
                    co[pc + 9] = co[pc + 36]
                    for i = 8, 13 do
                        dead[pc + i * 4] = true
                    end
                end
            end

            -- Fold `t[i], t[j] = t[j], t[i]; i = i + k1; j = j - k2`
            -- (fannkuch-redux / quicksort partition loop).
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 92 <= n and
                   co[pc] == FOP.SWAP_INDEX and
                   not dead[pc + 64] and not targets[pc + 64] and
                   co[pc + 64] == FOP.ASSIGN_RK and co[pc + 68] == 13 and
                   co[pc + 65] == co[pc + 2] and
                   not dead[pc + 80] and not targets[pc + 80] and
                   co[pc + 80] == FOP.ASSIGN_RK and co[pc + 84] == 14 and
                   co[pc + 81] == co[pc + 3] and
                   co[pc + 2] ~= co[pc + 3] and
                   co[pc + 1] ~= co[pc + 2] and co[pc + 1] ~= co[pc + 3] then
                    co[pc] = FOP.SWAP_INDEX_STEP
                    co[pc + 4] = co[pc + 66]
                    co[pc + 5] = co[pc + 82]
                    for i = 16, 23 do
                        dead[pc + i * 4] = true
                    end
                end
            end

            -- Fold `dest1 = a * a; dest2 = b * b` (mandelbrot `zr2`, `zi2`)
            -- into one dispatch.
            for pc = 1, n, 4 do
                if not dead[pc] and not dead[pc + 16] and
                   not targets[pc + 16] and pc + 28 <= n and
                   co[pc] == FOP.ASSIGN_TO_RR and co[pc + 4] == 15 and
                   co[pc + 2] == co[pc + 3] and
                   co[pc + 16] == FOP.ASSIGN_TO_RR and co[pc + 20] == 15 and
                   co[pc + 18] == co[pc + 19] and
                   co[pc + 1] ~= co[pc + 18] then
                    local d1 = co[pc + 1]
                    local s1 = co[pc + 2]
                    local d2 = co[pc + 17]
                    local s2 = co[pc + 18]
                    put(pc, FOP.SQUARE_PAIR, d1, d2, s1, 8)
                    co[pc + 4] = s2
                end
            end

            -- Fold `while t[i] <op> v do i = i +/- k end` (quicksort scan).
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 40 <= n and
                   co[pc] == FOP.INDEX_CMP_JMPF and co[pc + 2] > 0 and
                   not dead[pc + 24] and not targets[pc + 24] and
                   co[pc + 24] == FOP.ASSIGN_RK and
                   (co[pc + 28] == 13 or co[pc + 28] == 14) and
                   co[pc + 25] == co[pc + 2] and
                   co[pc + 25] ~= co[pc + 1] and
                   co[pc + 25] ~= co[pc + 3] and
                   not dead[pc + 40] and not targets[pc + 40] and
                   co[pc + 40] == JMP and co[pc + 41] == pc and
                   co[pc + 5] == pc + 44 then
                    co[pc] = FOP.WHILE_INDEX_CMP_STEP
                    co[pc + 6] = co[pc + 26]
                    co[pc + 7] = co[pc + 28]
                    for i = 6, 10 do
                        dead[pc + i * 4] = true
                    end
                end
            end

            -- Fold `x = x + k; y = y + x` (the common while/repeat body)
            -- into one dispatch. The second assignment may read the updated
            -- first destination, so the order is preserved.
            for pc = 1, n, 4 do
                -- The two source ops are already fused, so their internal
                -- slots are marked dead; `can` would reject the range. Each
                -- was created with no jump targets inside, so only the second
                -- instruction's start must be checked.
                if not dead[pc] and not dead[pc + 16] and
                   not targets[pc + 16] and pc + 28 <= n and
                   co[pc] == FOP.ASSIGN_RK and co[pc + 4] == 13 and
                   co[pc + 16] == FOP.ASSIGN_RR and co[pc + 20] == 13 then
                    local dest1 = co[pc + 1]
                    local k1 = co[pc + 2]
                    local dest2 = co[pc + 17]
                    local src2 = co[pc + 18]
                    local on1 = owner and owner.opnames and owner.opnames[pc]
                    local on2 = owner and owner.opnames and owner.opnames[pc + 16]
                    put(pc, FOP.ASSIGN_RK_THEN_RR, dest1, k1, dest2, 8)
                    co[pc + 4] = src2
                    -- Keep both assignments' operand names: slots 1-4 are
                    -- used when the host reports `v`/`b`, slots 5-8 when it
                    -- reports the second assignment's `x`/`y`.
                    if on1 and on2 then
                        owner.opnames[pc] = {
                            on1[1], on1[2], on1[3], on1[4],
                            on2[1], on2[2], on2[3], on2[4],
                        }
                    end
                end
            end

            -- A comparison fused with a value test (`and`/`or` inside a longer
            -- chain) pushes its boolean, and the following TESTF/TESTT only
            -- re-tests that same value. When the comparison is the only jump
            -- into the test, jump past it instead and skip the push/pop. The
            -- test stays in place for any fall-through path.
            local function jump_targets(q)
                local o = co[q]
                if o == FOP.JMPF_AND2 then
                    return co[q + 9], co[q + 10]
                end
                local t
                if o == JMP or o == JMPF or o == TESTF or o == TESTT or o == JMPNIL then
                    t = co[q + 1]
                elseif o == FORPREP or o == FORLOOP then
                    t = co[q + 2]
                elseif o == FOP.JMPF_CMP_RR or o == FOP.JMPF_CMP_RK then
                    t = co[q + 3]
                elseif o == FOP.JMPF_CMP_K or o == FOP.JMPF_LOCAL or
                       o == FOP.JMPNIL_LOCAL or o == FOP.JMPNNIL_LOCAL then
                    t = co[q + 2]
                elseif o == FOP.JMPF_MOD_EQ_K or o == FOP.JMPF_MOD_RR_EQ_K then
                    t = co[q + 14]
                elseif o == FOP.INDEX_CMP_JMPF or o == FOP.ADD_JMPF_K then
                    t = co[q + 5]
                elseif o >= FOP.JMPT_CMP_RR_LT and o <= FOP.JMPT_CMP_RK_NE then
                    t = co[q + 3]
                elseif o == FOP.TFOR_2 then
                    t = co[q + 53]
                elseif o == FOP.TFOR_1 then
                    t = co[q + 45]
                end
                return t
            end

            local function jump_into_count(T, self_pc)
                local c = 0
                for q = 1, n, 4 do
                    if not dead[q] then
                        local t1, t2 = jump_targets(q)
                        if (t1 == T or t2 == T) and q ~= self_pc then
                            c = c + 1
                        end
                    end
                end
                return c
            end

            for pc = 1, n, 4 do
                if not dead[pc] then
                    local op = co[pc]
                    local t = co[pc + 3]
                    if t and t >= 1 and t <= n then
                        if op == FOP.TESTF_CMP_RR or op == FOP.TESTF_CMP_RK then
                            if co[t] == TESTT and jump_into_count(t, pc) == 0 then
                                co[pc] = (op == FOP.TESTF_CMP_RR) and FOP.JMPF_CMP_RR or FOP.JMPF_CMP_RK
                                co[pc + 3] = t + 4
                            end
                        elseif op == FOP.TESTT_CMP_RR or op == FOP.TESTT_CMP_RK then
                            if co[t] == TESTF and jump_into_count(t, pc) == 0 then
                                co[pc] = (op == FOP.TESTT_CMP_RR) and FOP.JMPF_CMP_RR or FOP.JMPF_CMP_RK
                                co[pc + 3] = t + 4
                                co[pc + 4] = -co[pc + 4]
                            end
                        end
                    end
                end
            end

            -- Short-circuit `and`/`or` in a condition (`if`, `while`, `until`):
            -- When a `TESTF_CMP_*` or `TESTT_CMP_*` jumps onto the condition's
            -- trailing `JMPF` (which sits in slot +12 of a fused `JMPF_CMP_*`),
            -- rewrite it into `JMPF_CMP_*` so it jumps straight to the branch
            -- destination without pushing/popping a boolean on the VM stack.
            -- A negated comparison kind (`-cop`) jumps when `v` is true.
            for _ = 1, 4 do
                local changed = false
                for pc = 1, n, 4 do
                    if not dead[pc] then
                        local op = co[pc]
                        if op == FOP.TESTF_CMP_RR or op == FOP.TESTF_CMP_RK then
                            local t = co[pc + 3]
                            local exit_pc
                            if t >= 1 and t <= n then
                                if co[t] == JMPF then
                                    exit_pc = co[t + 1]
                                elseif not dead[t] and
                                       (co[t] == FOP.JMPF_CMP_RR or co[t] == FOP.JMPF_CMP_RK) and
                                       co[t + 4] < 0 then
                                    -- `a and b` inside an `or` chain where `b` was
                                    -- rewritten into a jump-on-true `JMPF_CMP_*`:
                                    -- if `a` is false, skip `b` to `t + 16`.
                                    exit_pc = t + 16
                                end
                            end
                            if exit_pc then
                                co[pc] = (op == FOP.TESTF_CMP_RR) and FOP.JMPF_CMP_RR or FOP.JMPF_CMP_RK
                                co[pc + 3] = exit_pc
                                targets[exit_pc] = true
                                changed = true
                            end
                        elseif op == FOP.TESTT_CMP_RR or op == FOP.TESTT_CMP_RK then
                            local t = co[pc + 3]
                            if t >= 1 and t <= n and co[t] == JMPF then
                                local body_pc = t + 4
                                co[pc] = (op == FOP.TESTT_CMP_RR) and FOP.JMPF_CMP_RR or FOP.JMPF_CMP_RK
                                co[pc + 3] = body_pc
                                co[pc + 4] = -co[pc + 4]
                                targets[body_pc] = true
                                changed = true
                            end
                        end
                    end
                end
                if not changed then break end
            end

            -- Fold back-edge JMP into JMPT_CMP_* (while/repeat loop fusion)
            for pc = 1, n, 4 do
                if co[pc] == JMP then
                    local target = co[pc + 1]
                    if target >= 1 and target <= n and not dead[target] then
                        local top = co[target]
                        if top == FOP.JMPF_CMP_RR then
                            local r1 = co[target + 1]
                            local r2 = co[target + 2]
                            local exit_pc = co[target + 3]
                            local cop = co[target + 4]
                            local body_pc = target + 16
                            if exit_pc == pc + 4 and cop >= 23 and cop <= 28 then
                                local op_map = {
                                    [23] = FOP.JMPT_CMP_RR_EQ,
                                    [24] = FOP.JMPT_CMP_RR_NE,
                                    [25] = FOP.JMPT_CMP_RR_LT,
                                    [26] = FOP.JMPT_CMP_RR_LE,
                                    [27] = FOP.JMPT_CMP_RR_GT,
                                    [28] = FOP.JMPT_CMP_RR_GE,
                                }
                                co[pc] = op_map[cop]
                                co[pc + 1] = r1
                                co[pc + 2] = r2
                                co[pc + 3] = body_pc
                                targets[body_pc] = true
                            end
                        elseif top == FOP.JMPF_CMP_RK then
                            local r1 = co[target + 1]
                            local k = co[target + 2]
                            local exit_pc = co[target + 3]
                            local cop = co[target + 4]
                            local body_pc = target + 16
                            if exit_pc == pc + 4 and cop >= 23 and cop <= 28 then
                                local op_map = {
                                    [23] = FOP.JMPT_CMP_RK_EQ,
                                    [24] = FOP.JMPT_CMP_RK_NE,
                                    [25] = FOP.JMPT_CMP_RK_LT,
                                    [26] = FOP.JMPT_CMP_RK_LE,
                                    [27] = FOP.JMPT_CMP_RK_GT,
                                    [28] = FOP.JMPT_CMP_RK_GE,
                                }
                                co[pc] = op_map[cop]
                                co[pc + 1] = r1
                                co[pc + 2] = k
                                co[pc + 3] = body_pc
                                targets[body_pc] = true
                            end
                        end
                    end
                end
            end

            -- `acc = acc + t1[k] * t2[k][j]` + numeric-for step (matmul inner
            -- loop): GETLOCAL; INDEX_RR; INDEX_INDEX_RR; MUL_ADD_SETLOCAL_FORLOOP.
            -- Runs last: INDEX_INDEX_RR is created by a later pass than the
            -- arithmetic chain fusions.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 48 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == FOP.INDEX_RR and
                   not dead[pc + 16] and co[pc + 16] == FOP.INDEX_INDEX_RR and
                   not dead[pc + 36] and co[pc + 36] == FOP.MUL_ADD_SETLOCAL_FORLOOP and
                   co[pc + 37] == co[pc + 1] and
                   co[pc + 6] == co[pc + 18] and co[pc + 39] == co[pc + 6] and
                   no_targets(pc, 13) then
                    local acc = co[pc + 1]
                    local t1 = co[pc + 5]
                    local t2 = co[pc + 17]
                    local k = co[pc + 6]
                    local j = co[pc + 19]
                    local ctrl = co[pc + 38]
                    local var = co[pc + 39]
                    put(pc, FOP.ACC_MUL_INDEX2_FORLOOP, acc, t1, t2, 13)
                    co[pc + 4] = k
                    co[pc + 5] = j
                    co[pc + 6] = ctrl
                    co[pc + 7] = var
                    co[pc + 8] = co[pc + 40]
                    co[pc + 9] = 52
                end
            end

            -- `acc = acc + t1[i][k] * t2[k][j]` + numeric-for step (canonical
            -- matmul inner loop): GETLOCAL; INDEX_INDEX_RR; INDEX_INDEX_RR;
            -- MUL_ADD_SETLOCAL_FORLOOP.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 56 <= n and
                   co[pc] == GETLOCAL and
                   not dead[pc + 4] and co[pc + 4] == FOP.INDEX_INDEX_RR and
                   not dead[pc + 24] and co[pc + 24] == FOP.INDEX_INDEX_RR and
                   not dead[pc + 44] and co[pc + 44] == FOP.MUL_ADD_SETLOCAL_FORLOOP and
                   co[pc + 45] == co[pc + 1] and
                   no_targets(pc, 15) then
                    local acc = co[pc + 1]
                    local t1 = co[pc + 5]
                    local i = co[pc + 6]
                    local k1 = co[pc + 7]
                    local t2 = co[pc + 25]
                    local k2 = co[pc + 26]
                    local j = co[pc + 27]
                    local ctrl = co[pc + 46]
                    local var = co[pc + 47]
                    local nxt = co[pc + 48]
                    put(pc, FOP.ACC_INDEX2_INDEX2_FORLOOP, acc, t1, t2, 15)
                    co[pc + 4] = i
                    co[pc + 5] = k1
                    co[pc + 6] = k2
                    co[pc + 7] = j
                    co[pc + 8] = ctrl
                    co[pc + 9] = var
                    co[pc + 10] = nxt
                    co[pc + 11] = 60
                end
            end

            -- `dx = x[j] - x[i]; dy = y[j] - y[i]; dz = z[j] - z[i];
            -- d2 = dx*dx + dy*dy + dz*dz` (the nbody distance kernel):
            -- INDEX_RR x2; SUB; SETLOCAL; INDEX_RR x2; SUB; SETLOCAL;
            -- INDEX_RR x2; SUB; SETLOCAL; MUL_RR x2; ADD; MUL_RR; ADD;
            -- SETLOCAL.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 141 <= n and
                   co[pc] == FOP.INDEX_RR and
                   not dead[pc + 12] and co[pc + 12] == FOP.INDEX_RR and
                   not dead[pc + 24] and co[pc + 24] == SUB and
                   not dead[pc + 28] and co[pc + 28] == SETLOCAL and
                   not dead[pc + 32] and co[pc + 32] == FOP.INDEX_RR and
                   not dead[pc + 44] and co[pc + 44] == FOP.INDEX_RR and
                   not dead[pc + 56] and co[pc + 56] == SUB and
                   not dead[pc + 60] and co[pc + 60] == SETLOCAL and
                   not dead[pc + 64] and co[pc + 64] == FOP.INDEX_RR and
                   not dead[pc + 76] and co[pc + 76] == FOP.INDEX_RR and
                   not dead[pc + 88] and co[pc + 88] == SUB and
                   not dead[pc + 92] and co[pc + 92] == SETLOCAL and
                   not dead[pc + 96] and co[pc + 96] == FOP.MUL_RR and
                   not dead[pc + 108] and co[pc + 108] == FOP.MUL_RR and
                   not dead[pc + 120] and co[pc + 120] == ADD and
                   not dead[pc + 124] and co[pc + 124] == FOP.MUL_RR and
                   not dead[pc + 136] and co[pc + 136] == ADD and
                   not dead[pc + 140] and co[pc + 140] == SETLOCAL then
                    local xr = co[pc + 1]
                    local jr = co[pc + 2]
                    local ir = co[pc + 14]
                    local dxr = co[pc + 29]
                    local yr = co[pc + 33]
                    local dyr = co[pc + 61]
                    local zr = co[pc + 65]
                    local dzr = co[pc + 93]
                    local d2r = co[pc + 141]
                    if co[pc + 13] == xr and
                       co[pc + 34] == jr and co[pc + 66] == jr and
                       co[pc + 46] == ir and co[pc + 78] == ir and
                       co[pc + 45] == yr and co[pc + 77] == zr and
                       co[pc + 97] == dxr and co[pc + 98] == dxr and
                       co[pc + 109] == dyr and co[pc + 110] == dyr and
                       co[pc + 125] == dzr and co[pc + 126] == dzr and
                       all_differ(xr, yr, zr, ir, jr, dxr, dyr, dzr, d2r) and
                       no_targets(pc, 36) then
                        put(pc, FOP.NBODY_DIST2, xr, yr, zr, 36)
                        co[pc + 4] = ir
                        co[pc + 5] = jr
                        co[pc + 6] = dxr
                        co[pc + 7] = dyr
                        co[pc + 8] = dzr
                        co[pc + 9] = d2r
                        co[pc + 10] = 144
                    end
                end
            end

            -- The six velocity updates of the nbody inner loop
            -- (`v[i] += d*inv` and `v[j] -= d*inv` per axis) in one dispatch.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 245 <= n and
                   co[pc] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 48] and co[pc + 48] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 96] and co[pc + 96] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 144] and co[pc + 144] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 192] and co[pc + 192] == FOP.SETINDEX_ADD_MUL_RRR and
                   not dead[pc + 240] and co[pc + 240] == FOP.SETINDEX_ADD_MUL_RRR then
                    local vx = co[pc + 1]
                    local ir = co[pc + 2]
                    local dxr = co[pc + 3]
                    local inv = co[pc + 4]
                    local vy = co[pc + 49]
                    local dyr = co[pc + 51]
                    local vz = co[pc + 97]
                    local dzr = co[pc + 99]
                    local jr = co[pc + 146]
                    if co[pc + 50] == ir and co[pc + 98] == ir and
                       co[pc + 52] == inv and co[pc + 100] == inv and
                       co[pc + 148] == inv and co[pc + 196] == inv and
                       co[pc + 244] == inv and
                       co[pc + 53] == ADD and co[pc + 101] == ADD and
                       co[pc + 5] == ADD and
                       co[pc + 149] == SUB and
                       co[pc + 197] == SUB and
                       co[pc + 245] == SUB and
                       co[pc + 145] == vx and co[pc + 147] == dxr and
                       co[pc + 193] == vy and co[pc + 195] == dyr and
                       co[pc + 241] == vz and co[pc + 243] == dzr and
                       co[pc + 194] == jr and co[pc + 242] == jr and
                       all_differ(vx, vy, vz, ir, jr, dxr, dyr, dzr, inv) and
                       no_targets(pc, 72) then
                        put(pc, FOP.NBODY_UPDATE6, vx, vy, vz, 72)
                        co[pc + 4] = ir
                        co[pc + 5] = jr
                        co[pc + 6] = dxr
                        co[pc + 7] = dyr
                        co[pc + 8] = dzr
                        co[pc + 9] = inv
                        co[pc + 10] = 288
                    end
                end
            end

            -- `dest = src * k1 + k2`: MUL_RK; PUSH_OP_KS (ADD); SETLOCAL.
            -- Last, because PUSH_OP_KS is itself produced by the arithmetic
            -- chain pass above.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.MUL_RK and
                   pc + 20 <= n and not dead[pc + 12] and
                   co[pc + 12] == FOP.PUSH_OP_KS and co[pc + 16] == 13 and
                   not dead[pc + 20] and co[pc + 20] == SETLOCAL and
                   no_targets(pc, 6) then
                    put(pc, FOP.ASSIGN_MUL_ADD_K, co[pc + 21], co[pc + 1], co[pc + 2], 6)
                    co[pc + 4] = co[pc + 13]
                elseif not dead[pc] and co[pc] == FOP.PUSH_OP_RK and
                       co[pc + 4] == 15 and
                       pc + 20 <= n and not dead[pc + 12] and
                       co[pc + 12] == FOP.PUSH_OP_KS and co[pc + 16] == 13 and
                       not dead[pc + 20] and co[pc + 20] == SETLOCAL and
                       no_targets(pc, 6) then
                    -- `dest = k1 * src + k2` (constant on the left, as in
                    -- `x = 3 * x + 1`): multiplication is commutative, so the
                    -- same fused store handles it with the operands swapped.
                    put(pc, FOP.ASSIGN_MUL_ADD_K, co[pc + 21], co[pc + 2], co[pc + 1], 6)
                    co[pc + 4] = co[pc + 13]
                end
            end

            -- `target = target <op> t[constant]`: the INDEX_RK rewrite runs
            -- in the expression pass, before this one, so match its output.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 24 <= n and
                   co[pc] == GETLOCAL and co[pc + 4] == FOP.INDEX_RK and
                   co[pc + 16] >= 13 and co[pc + 16] <= 19 and
                   co[pc + 20] == SETLOCAL and co[pc + 21] == co[pc + 1] and
                   no_targets(pc, 6) then
                    local a = co[pc + 1]
                    local t = co[pc + 5]
                    if a ~= t then
                        local kind = co[pc + 16]
                        put(pc, FOP.ASSIGN_INDEX_K, a, t, co[pc + 6], 6)
                        co[pc + 4] = kind
                    end
                end
            end

            -- `GETLOCAL r; CLEARREG; SETLOCAL r`: the push and pop only keep
            -- r alive across the scope clear.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 8 <= n and
                   co[pc] == GETLOCAL and co[pc + 4] == FOP.CLEARREG and
                   co[pc + 8] == SETLOCAL and co[pc + 9] == co[pc + 1] and
                   no_targets(pc, 3) then
                    put(pc, FOP.CLEARREG_KEEP,
                        co[pc + 5], co[pc + 6], co[pc + 1], 3)
                end
            end

            -- Indexed-store plumbing left over after the specific fusions.
            -- Runs late so the larger patterns (`t[k] = {field}`, swap,
            -- set-true loops) keep first claim on these instructions.
            --
            -- `GETLOCAL t; MOVLOCAL kt,k; SETLOCAL bt` stages the target;
            -- the value expression follows, so the fold is independent of
            -- the RHS. `GETLOCAL v; [CLEARREG;] SETINDEX bt,kt` stores it.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 12 <= n and
                   co[pc] == GETLOCAL and co[pc + 4] == FOP.MOVLOCAL and
                   co[pc + 12] == SETLOCAL and no_targets(pc, 4) then
                    put(pc, FOP.INDEX_TARGET_PREP,
                        co[pc + 1], co[pc + 6], co[pc + 5], 4)
                    co[pc + 4] = co[pc + 13]
                end
            end

            -- `t[i] = t[i] <op> a * u[i]` (parallel-array FMA). Matches the
            -- late target staging, the two INDEX_RR reads, the coefficient,
            -- the product/add and the store. The handler reads the original
            -- slots, so the layout is fixed and checked here.
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 52 <= n and
                   co[pc] == FOP.INDEX_TARGET_PREP and
                   not dead[pc + 16] and co[pc + 16] == FOP.INDEX_RR and
                   not dead[pc + 28] and
                   (co[pc + 28] == GETLOCAL or co[pc + 28] == GETUPVAL or
                    co[pc + 28] == LOADK) and
                   not dead[pc + 32] and co[pc + 32] == FOP.INDEX_RR and
                   not dead[pc + 44] and co[pc + 44] == MUL and
                   not dead[pc + 48] and
                   (co[pc + 48] == ADD or co[pc + 48] == SUB) and
                   not dead[pc + 52] and co[pc + 52] == SETINDEX and
                   co[pc + 17] == co[pc + 1] and co[pc + 18] == co[pc + 2] and
                   co[pc + 34] == co[pc + 2] and
                   co[pc + 53] == co[pc + 4] and co[pc + 54] == co[pc + 3] and
                   no_targets(pc, 14) then
                    put(pc, FOP.INDEX_FMA,
                        co[pc + 1], co[pc + 2], co[pc + 3], 14)
                end
            end
            for pc = 1, n, 4 do
                if not dead[pc] then
                    if co[pc] == GETLOCAL and pc + 8 <= n and
                       co[pc + 4] == SETINDEX and no_targets(pc, 2) then
                        put(pc, FOP.INDEX_STORE,
                            co[pc + 1], co[pc + 5], co[pc + 6], 2)
                        co[pc + 4] = 8
                    elseif co[pc] == GETLOCAL and pc + 12 <= n and
                           co[pc + 4] == FOP.CLEARREG and
                           co[pc + 8] == SETINDEX and no_targets(pc, 3) then
                        put(pc, FOP.INDEX_STORE,
                            co[pc + 1], co[pc + 9], co[pc + 10], 3)
                        co[pc + 4] = 12
                    end
                end
            end


            -- Two-field constructors used as values. The index-store
            -- pattern above has priority and rewrites its sequence first.
            for pos = 1, n, 4 do
            -- two-field table constructor used as an expression:
                    --   NEWTABLE; SETLOCAL t; GETLOCAL v1; SETFIELD t.k1;
                    --   GETLOCAL v2; SETFIELD t.k2; GETLOCAL t
                    -- folds into one dispatch (keys ride in the dead slots at +4/+5).
                    if pos + 28 <= n and co[pos] == NEWTABLE and
                       co[pos + 4] == SETLOCAL and
                       co[pos + 8] == GETLOCAL and
                       co[pos + 12] == SETFIELD and
                       co[pos + 16] == GETLOCAL and
                       co[pos + 20] == SETFIELD and
                       co[pos + 24] == GETLOCAL then
                        local t = co[pos + 5]
                        local v1 = co[pos + 9]
                        local k1 = co[pos + 14]
                        local v2 = co[pos + 17]
                        local k2 = co[pos + 22]
                        if co[pos + 13] == t and co[pos + 21] == t and
                           co[pos + 25] == t and v1 ~= t and v2 ~= t and
                           k1 ~= k2 and co[pos + 28] ~= SETINDEX and
                           co[pos + 28] ~= SETLOCAL and
                           not targets[pos + 4] and not targets[pos + 8] and
                           not targets[pos + 12] and not targets[pos + 16] and
                           not targets[pos + 20] and not targets[pos + 24] then
                            put(pos, FOP.NEWTABLE_FIELDS2, t, v1, v2, 7)
                            co[pos + 4] = k1
                            co[pos + 5] = k2
                            return pos + 28
                        end
                    end
            end

            -- Two-field constructor used as a value:
            --   NEWTABLE/SETLOCAL t; GETLOCAL v1; SETFIELD t.k1;
            --   GETLOCAL v2; SETFIELD t.k2; GETLOCAL t
            -- The index-store pipeline has already consumed its constructors,
            -- so what is left here is the value form.
            for pos = 1, n, 4 do
                if not dead[pos] and
                   (co[pos] == NEWTABLE or co[pos] == FOP.NEWTABLE_LOCAL) and
                   pos + 28 <= n and
                   co[pos + 4] == SETLOCAL and
                   co[pos + 8] == GETLOCAL and
                   co[pos + 12] == SETFIELD and
                   co[pos + 16] == GETLOCAL and
                   co[pos + 20] == SETFIELD and
                   co[pos + 24] == GETLOCAL and
                   co[pos + 28] ~= SETINDEX and co[pos + 28] ~= SETLOCAL then
                    local tb = co[pos + 5]
                    local v1 = co[pos + 9]
                    local k1 = co[pos + 14]
                    local v2 = co[pos + 17]
                    local k2 = co[pos + 22]
                    if co[pos + 13] == tb and co[pos + 21] == tb and
                       co[pos + 25] == tb and v1 ~= tb and v2 ~= tb and
                       k1 ~= k2 and
                       not targets[pos + 4] and not targets[pos + 8] and
                       not targets[pos + 12] and not targets[pos + 16] and
                       not targets[pos + 20] and not targets[pos + 24] then
                        put(pos, FOP.NEWTABLE_FIELDS2, tb, v1, v2, 7)
                        co[pos + 4] = k1
                        co[pos + 5] = k2
                    end
                end
            end

            -- `t[k] <cmp> r` immediately followed by JMPF: the field-vs-value
            -- condition of a guard (`if self.balance >= x then`).
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.FIELD_R and pc + 16 <= n and
                   not dead[pc + 8] and
                   (co[pc + 8] == GETLOCAL or co[pc + 8] == LOADK) and
                   not dead[pc + 12] and co[pc + 12] >= EQ and
                   co[pc + 12] <= GE and
                   not dead[pc + 16] and co[pc + 16] == JMPF and
                   no_targets(pc, 5) then
                    local od = (co[pc + 8] == GETLOCAL) and co[pc + 9]
                               or -co[pc + 9]
                    put(pc, FOP.JMPF_CMP_FIELD_R, co[pc + 1], co[pc + 2],
                        co[pc + 17], 5)
                    co[pc + 4] = od
                    co[pc + 5] = co[pc + 12]
                end
            end

            -- `u = u <op> k` for an upvalue: GETUPVAL pushes the cell value,
            -- PUSH_OP_KS applies the constant and SETUPVAL stores it back.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == GETUPVAL and pc + 12 <= n and
                   not dead[pc + 4] and co[pc + 4] == FOP.PUSH_OP_KS and
                   not dead[pc + 12] and co[pc + 12] == SETUPVAL and
                   co[pc + 13] == co[pc + 1] and no_targets(pc, 4) then
                    put(pc, FOP.ASSIGN_UV_K, co[pc + 1], co[pc + 5], 0, 4)
                    co[pc + 4] = co[pc + 8]
                end
            end

            -- `self.f = self.f <op> x`: MOVLOCAL staging, field read,
            -- arithmetic, field write. Runs after the main pass, so all four
            -- already exist as fused instructions.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.MOVLOCAL and pc + 28 <= n and
                   not dead[pc + 8] and co[pc + 8] == FOP.FIELD_R and
                   co[pc + 9] == co[pc + 2] and
                   not dead[pc + 16] and
                   (co[pc + 16] == FOP.PUSH_OP_RS or
                    co[pc + 16] == FOP.PUSH_OP_KS) and
                   not dead[pc + 24] and co[pc + 24] == SETFIELD and
                   co[pc + 25] == co[pc + 1] and co[pc + 26] == co[pc + 10] and
                   no_targets(pc, 7) then
                    local od = (co[pc + 16] == FOP.PUSH_OP_RS) and co[pc + 17]
                               or -co[pc + 17]
                    put(pc, FOP.FIELD_ASSIGN_SELF, co[pc + 2], co[pc + 10],
                        od, 7)
                    co[pc + 4] = co[pc + 20]
                end
            end

            -- `t[k] = (t[k] or k0) + k1`: the histogram/accumulator idiom
            -- (`freq[w] = (freq[w] or 0) + 1`). Runs after the target staging
            -- pass above, so INDEX_TARGET_PREP already exists here.
            for pc = 1, n, 4 do
                if not dead[pc] and co[pc] == FOP.INDEX_TARGET_PREP and
                   pc + 48 <= n and
                   co[pc + 16] == FOP.INDEX_RR and
                   co[pc + 17] == co[pc + 1] and co[pc + 18] == co[pc + 2] and
                   co[pc + 28] == TESTT and co[pc + 29] == pc + 36 and
                   co[pc + 32] == LOADK then
                    local ok = true
                    for i = 1, 11 do
                        local p = pc + i * 4
                        if p ~= pc + 36 and targets[p] then ok = false break end
                    end
                    if ok then
                        local bt, k0 = co[pc + 4], co[pc + 33]
                        if not dead[pc + 36] and co[pc + 36] == FOP.PUSH_OP_KS and
                           co[pc + 40] == 13 and
                           not dead[pc + 44] and co[pc + 44] == SETINDEX and
                           co[pc + 45] == bt and co[pc + 46] == co[pc + 3] then
                            put(pc, FOP.INDEX_ADD_OR_K, co[pc + 1],
                                co[pc + 2], co[pc + 3], 12)
                            co[pc + 4] = bt
                            co[pc + 5] = k0
                            co[pc + 6] = co[pc + 37]
                        else
                            put(pc, FOP.INDEX_OR_K, co[pc + 1],
                                co[pc + 2], co[pc + 3], 9)
                            co[pc + 4] = bt
                            co[pc + 5] = k0
                        end
                    end
                end
            end

            -- `A and B` as one branch. The compiler emits the pair as
            -- `JMPF(A) -> short` followed by an inverted `JMPF(not B) -> body`;
            -- when the second falls through to the first's target, the two
            -- comparisons can run in one dispatch.
            --
            -- `targets` is built from the pre-optimization code, so it can
            -- still name slots that earlier passes turned into dead filler.
            -- Ask the live code instead: every slot in the span except the
            -- second comparison itself (which is part of the fused op) must
            -- be dead, and no live instruction may jump into any of them.
            -- The live target set is collected once, on the first candidate;
            -- querying it per slot would make compilation quadratic on
            -- guard-heavy functions.
            local live_targets
            local function collect_live_targets()
                live_targets = {}
                for q = 1, n, 4 do
                    if not dead[q] then
                        local t1, t2 = jump_targets(q)
                        if t1 then live_targets[t1] = true end
                        if t2 then live_targets[t2] = true end
                    end
                end
            end

            local function span_clear(pos, len)
                if not live_targets then collect_live_targets() end
                for i = 1, len - 1 do
                    local p = pos + i * 4
                    if i ~= 4 and not dead[p] then
                        return false
                    end
                    if live_targets[p] then
                        return false
                    end
                end
                return true
            end
            for pc = 1, n, 4 do
                if not dead[pc] and pc + 32 <= n and
                   (co[pc] == FOP.JMPF_CMP_RR or co[pc] == FOP.JMPF_CMP_RK) and
                   not dead[pc + 16] and
                   (co[pc + 16] == FOP.JMPF_CMP_RR or
                    co[pc + 16] == FOP.JMPF_CMP_RK) then
                    local k1 = co[pc + 4]
                    local k2 = co[pc + 20]
                    local t1 = co[pc + 3]
                    local t2 = co[pc + 19]
                    local tfalse, ttrue, kind2
                    if k1 > 0 and k2 > 0 and t1 == t2 then
                        -- `if A and B then`: both failures leave the guard and
                        -- a success falls through to the instruction after B.
                        tfalse = t1
                        ttrue = pc + 32
                        kind2 = k2
                    elseif k1 > 0 and k2 < 0 and t1 == pc + 32 then
                        -- `(A and B) or C`: a false A skips B and lands on C,
                        -- which is the first's target. B is stored inverted:
                        -- its own true branch jumps to the body.
                        tfalse = pc + 32
                        ttrue = t2
                        kind2 = -k2
                    end
                    if tfalse and tfalse >= 1 and tfalse <= n and
                       ttrue and ttrue >= 1 and ttrue <= n and
                       span_clear(pc, 8) then
                        local o1 = co[pc]
                        local o2 = co[pc + 16]
                        local a1 = co[pc + 1]
                        local b1 = co[pc + 2]
                        local a2 = co[pc + 17]
                        local b2 = co[pc + 18]
                        put(pc, FOP.JMPF_AND2, a1, b1, k1, 8)
                        co[pc + 4] = (o1 == FOP.JMPF_CMP_RR) and 1 or 0
                        co[pc + 5] = a2
                        co[pc + 6] = b2
                        co[pc + 7] = kind2
                        co[pc + 8] = (o2 == FOP.JMPF_CMP_RR) and 1 or 0
                        co[pc + 9] = ttrue
                        co[pc + 10] = tfalse
                    end
                end
            end

            -- Mark the multi-instruction numeric-for bodies after every other
            -- fusion pass has settled. The body is left in place for the
            -- runtime fallback when a table has a metatable or an element is
            -- not a number.
            for pc = 1, n, 4 do
                if co[pc] == FOP.FORLOOP_MOV and not dead[pc] then
                    local dest = co[pc + 2]
                    local b = co[pc + 3]
                    local fast =
                        (co[b] == 4 and co[b + 4] == 9 and
                         co[b + 8] == 4 and co[b + 12] == 38 and
                         co[b + 16] == 13 and co[b + 20] == 5 and
                         b + 24 == pc and co[b + 9] == dest and
                         co[b + 21] == co[b + 1] and
                         not dead[b] and not dead[b + 4] and
                         not dead[b + 8] and not dead[b + 12] and
                         not dead[b + 16] and not dead[b + 20]) or
                        (co[b] == 9 and co[b + 4] == 52 and
                         co[b + 12] == 5 and co[b + 16] == 241 and
                         b + 24 == pc and co[b + 6] == dest and
                         not dead[b] and not dead[b + 4] and
                         not dead[b + 12] and not dead[b + 16]) or
                        (co[b] == 52 and co[b + 4] == 5 and
                         co[b + 8] == 4 and co[b + 12] == 213 and
                         b + 16 == pc and co[b + 9] == dest and
                         not dead[b] and not dead[b + 8] and
                         not dead[b + 12]) or
                        (co[b] == 9 and co[b + 4] == 9 and
                         co[b + 8] == 22 and co[b + 12] == 166 and
                         co[b + 16] == 13 and co[b + 28] == 241 and
                         b + 36 == pc and co[b + 5] == co[b + 1] and
                         not dead[b] and not dead[b + 4] and
                         not dead[b + 8] and not dead[b + 12] and
                         not dead[b + 20] and not dead[b + 24] and
                         not dead[b + 28]) or
                        (co[b] == 191 and co[b + 4] == 37 and
                         co[b + 8] == 44 and co[b + 12] == 4 and
                         co[b + 16] == 4 and co[b + 20] == 33 and
                         b + 24 == pc and co[b + 17] == dest and
                         not dead[b] and not dead[b + 8] and
                         not dead[b + 12] and not dead[b + 16] and
                         not dead[b + 20]) or
                        (co[b] == 4 and co[b + 4] == 95 and
                         co[b + 7] == 1 and co[b + 24] == 13 and
                         co[b + 28] == 5 and b + 32 == pc and
                         co[b + 5] == co[b + 1] and
                         co[b + 6] == dest and co[b + 29] == co[b + 1] and
                         not dead[b] and not dead[b + 4] and
                         not dead[b + 24] and not dead[b + 28]) or
                        (co[b] == 167 and co[b + 4] == 16 and
                         co[b + 16] == 210 and co[b + 40] == 211 and
                         b + 72 == pc and co[b + 2] == dest and
                         co[b + 18] == co[b + 1] and
                         co[b + 42] == co[b + 17] and
                         co[b + 43] == co[b + 1] and
                         not dead[b] and not dead[b + 16] and
                         not dead[b + 40]) or
                        (co[b] == 52 and co[b + 8] == 1 and co[b + 12] == 4 and
                         co[b + 16] == 1 and co[b + 20] == 4 and
                         co[b + 24] == 1 and co[b + 28] == 212 and
                         co[b + 29] == 5 and co[b + 32] == 213 and
                         b + 36 == pc and co[b + 1] == co[b + 33] and
                         co[b + 13] == dest and co[b + 21] == dest and
                         not dead[b] and not dead[b + 8] and
                         not dead[b + 12] and not dead[b + 16] and
                         not dead[b + 20] and not dead[b + 24] and
                         not dead[b + 28] and not dead[b + 32])
                    if fast then
                        co[pc] = FOP.FORLOOP_FAST
                    end
                end
            end

            -- Late pass: two adjacent local pushes become one dispatch.
            -- It runs after every other fusion, so no shape rule loses the
            -- operands it matches on. FORLOOP_FAST bodies are skipped: their
            -- runner recognises the body by exact opcode sequence.
            do
                local skip = {}
                for pc = 1, n, 4 do
                    if co[pc] == FOP.FORLOOP_FAST then
                        for q = co[pc + 3], pc, 4 do skip[q] = true end
                    end
                end
                for pc = 1, n - 4, 4 do
                    if not dead[pc] and not skip[pc] and co[pc] == GETLOCAL and
                       not dead[pc + 4] and co[pc + 4] == GETLOCAL and
                       not targets[pc + 4] then
                        put(pc, FOP.PUSH_LOCALS2, co[pc + 1], co[pc + 5], 0, 2)
                    end
                end
            end

            -- `f(...)`: PUSH_CALL_FN; MARK; VARARG -1; CALLD. Keep the
            -- original VARARG/CALLD as the runtime fallback, but expose the
            -- open form so a guest vararg callee can reuse the caller's
            -- vararg table without expanding it.
            for pc = 1, n - 12, 4 do
                if not dead[pc] and co[pc] == FOP.PUSH_CALL_FN and
                   co[pc + 4] == MARK and co[pc + 5] == co[pc + 3] and
                   co[pc + 8] == VARARG and co[pc + 9] == -1 and
                   co[pc + 12] == CALLD and co[pc + 13] == co[pc + 3] and
                   no_targets(pc, 4) then
                    local kind, ref, mreg = co[pc + 1], co[pc + 2], co[pc + 3]
                    local nres, tail = co[pc + 14], co[pc + 15]
                    co[pc] = FOP.CALL_OPEN
                    co[pc + 1] = kind
                    co[pc + 2] = ref
                    co[pc + 3] = mreg
                    co[pc + 4] = nres
                    co[pc + 5] = tail
                end
            end

            -- `f(a, b, ...)`: up to four fixed local/constant prefix
            -- arguments before the open tail. The prefix slots stay in place
            -- for fallback.
            for pc = 1, n - 4, 4 do
                if not dead[pc] and co[pc] == FOP.PUSH_CALL_FN and
                   co[pc + 4] == MARK and co[pc + 5] == co[pc + 3] then
                    local idx, k = pc + 8, 0
                    while k < 4 do
                        local pop = co[idx]
                        if pop == GETLOCAL or pop == LOADK then
                            k = k + 1
                            idx = idx + 4
                        elseif pop == FOP.PUSH_LOCALS2 and k + 2 <= 4 then
                            k = k + 2
                            idx = idx + 8
                        else
                            break
                        end
                    end
                    if k > 0 and idx + 7 <= n and
                       co[idx] == VARARG and co[idx + 1] == -1 and
                       co[idx + 4] == CALLD and co[idx + 5] == co[pc + 3] and
                       no_targets(pc, k + 4) then
                        local kind, ref, mreg = co[pc + 1], co[pc + 2], co[pc + 3]
                        local nres, tail = co[idx + 6], co[idx + 7]
                        co[pc] = FOP.CALL_OPEN
                        co[pc + 1] = kind
                        co[pc + 2] = ref
                        co[pc + 3] = mreg
                        co[pc + 4] = nres
                        co[pc + 5] = tail
                    end
                end
            end
        end

        local function parse_call_args(offset, callname, callwhat)
            local oldreg = fc.nextreg
            local mreg = reserve_reg()
            emit(MARK, mreg, offset, 0)

            if tk == "(" then
                -- A call cannot start on a new line: `f\n(x)` is an
                -- assignment/expression followed by a new statement.
                if line_of(tp) ~= line_of(last_tp) then
                    fail("ambiguous syntax (function call x new statement)")
                end
                advance()
                if tk ~= ")" then
                    while true do
                        compile_expr()
                        if tk == "," then
                            advance()
                        else
                            if top_multi then
                                patch_nres(last_multi_pc, -1)
                            end
                            break
                        end
                    end
                end
                expect(")")
            elseif tk == "{" then
                compile_table()
            elseif tk == "string" then
                local k = addk(tv)
                advance()
                emit(LOADK, k, 0, 0)
            else
                fail("function arguments expected")
            end

            local callpc = emit(CALLD, mreg, 1, 0)
            if no_tail_call then fc.code[callpc + 3] = 2 end
            if callname then
                fc.callnames[callpc] = callname
                fc.callnamewhat[callpc] = callwhat or ""
            end
            fc.nextreg = oldreg
            set_multi(callpc)
            return callpc
        end

        local function compile_suffix(name, what)
            while true do
                if tk == "." then
                    advance()
                    if tk ~= "name" then
                        fail("field name expected")
                    end
                    local fld = tv
                    local k = addk(tv)
                    advance()
                    local fpc = emit(FIELD, k, 0, 0)
                    fc.indexnames[fpc] = name
                    fc.indexwhat[fpc] = what
                    clear_multi()
                    name, what = fld, "field"
                elseif tk == "[" then
                    advance()
                    compile_expr()
                    expect("]")
                    local ipc = emit(INDEX, 0, 0, 0)
                    fc.indexnames[ipc] = name
                    fc.indexwhat[ipc] = what
                    clear_multi()
                    name, what = nil, nil
                elseif tk == "(" or tk == "{" or tk == "string" then
                    parse_call_args(0, name, what)
                    name, what = nil, nil
                elseif tk == ":" then
                    advance()
                    if tk ~= "name" then
                        fail("method name expected")
                    end
                    local m = tv
                    local k = addk(tv)
                    advance()
                    local spc = emit(SELF, k, 0, 0)
                    fc.indexnames[spc] = name
                    fc.indexwhat[spc] = what
                    parse_call_args(1, m, "method")
                    name, what = nil, nil
                else
                    return name, what
                end
            end
        end

        -- Remember which source names produced an arithmetic instruction, so
        -- host errors ("attempt to perform arithmetic on local 'a'") can be
        -- rewritten to the guest expression name.
        local function annotate_op(pc, ln, lw, rn, rw)
            if ln or rn then
                fc.opnames[pc] = { ln, lw, rn, rw }
            end
        end

        local function function_proto(kind, ref)
            local idx
            if kind == "local" then
                idx = ref.func_idx
            elseif kind == "upval" then
                local u = fc.upvals[ref]
                idx = u and u.src and u.src.func_idx
            end
            if not idx then return nil end
            return all_protos[idx]
        end

        local function callable_proto(kind, ref)
            local p = function_proto(kind, ref)
            if p and p.simple then return p end
            return nil
        end

        -- An upvalue that captures a local of the *enclosing* function can be
        -- inlined as an ordinary access to that local (which is a cell by then).
        local function inline_upval_local(upvals, idx)
            local u = upvals and upvals[idx]
            if not u or u.instack ~= 1 then return nil end
            local d = u.src
            if not d or not d.captured then return nil end
            return d
        end

        local function try_inline_call(proto, allow_upvals)
            local sp, stk, stv, stp, slt = pos, tk, tv, tp, last_tp
            local function restore()
                pos, tk, tv, tp, last_tp = sp, stk, stv, stp, slt
            end
            if tk ~= "(" or line_of(tp) ~= line_of(last_tp) then
                return false
            end
            advance()
            local args = {}
            if tk ~= ")" then
                while true do
                    if tk == "name" then
                        local name = tv
                        advance()
                        local d = find_local(fc, name)
                        if not d then
                            restore()
                            return false
                        end
                        args[#args + 1] = { kind = "local", desc = d }
                    elseif tk == "number" or tk == "string" then
                        args[#args + 1] = { kind = "const", value = tv }
                        advance()
                    else
                        restore()
                        return false
                    end
                    if tk == "," then
                        advance()
                    elseif tk == ")" then
                        break
                    else
                        restore()
                        return false
                    end
                end
            end
            if tk ~= ")" then
                restore()
                return false
            end
            advance()
            if #args ~= proto.numparams then
                restore()
                return false
            end

            if proto.branchy then
                -- Branchy leaf: every path returns one value. Emit the raw
                -- expression ops with a pc map, turn interior `RET 1` into a
                -- jump to the common continuation, and remap JMP/JMPF targets.
                -- The final RET 1 falls through to the continuation; the
                -- trailing RET 0 is the jump-to-exit target and is omitted.
                for p = 1, proto.rawncode - 7, 4 do
                    local op = proto.rawcode[p]
                    if (op == GETUPVAL or op == SETUPVAL) and
                       (not allow_upvals or
                        not inline_upval_local(proto.updesc,
                                               proto.rawcode[p + 1])) then
                        restore()
                        return false
                    end
                end
                local function bins(op, a, b, c, line)
                    local pc = emit(op, a, b, c)
                    if line then fc.lines[pc] = line end
                    return pc
                end
                local inline_start = fc.ncode + 1
                local inline_call_line = line_of(last_tp)
                local rawcode = proto.rawcode
                local exit_pc = proto.rawncode - 3
                local map, patches = {}, {}
                for p = 1, proto.rawncode - 7, 4 do
                    local op = rawcode[p]
                    local line = proto.lines and proto.lines[p]
                    map[p] = fc.ncode + 1
                    if op == NOP then
                    elseif op == RET then
                        if p ~= proto.rawncode - 7 then
                            local jpc = bins(JMP, 0, 0, 0, line)
                            patches[#patches + 1] = { jpc, exit_pc }
                        end
                    elseif op == JMP or op == JMPF then
                        local jpc = bins(op, 0, 0, 0, line)
                        patches[#patches + 1] = { jpc, rawcode[p + 1] }
                    elseif op == GETLOCAL then
                        local arg = args[rawcode[p + 1]]
                        if arg.kind == "local" then
                            local pc = emit_local_get(arg.desc)
                            if line then fc.lines[pc] = line end
                        else
                            bins(LOADK, addk(arg.value), 0, 0, line)
                        end
                    elseif op == LOADK then
                        bins(LOADK, addk(proto.consts[rawcode[p + 1]]), 0, 0,
                             line)
                    elseif op == GETUPVAL then
                        local pc = emit_local_get(
                            inline_upval_local(proto.updesc,
                                               rawcode[p + 1]))
                        if line then fc.lines[pc] = line end
                    elseif op == SETUPVAL then
                        local pc = emit_local_set(
                            inline_upval_local(proto.updesc,
                                               rawcode[p + 1]))
                        if line then fc.lines[pc] = line end
                    elseif op == LOADBOOL then
                        bins(LOADBOOL, rawcode[p + 1], 0, 0, line)
                    elseif op == LOADNIL then
                        bins(LOADNIL, rawcode[p + 1], 0, 0, line)
                    else
                        bins(op, 0, 0, 0, line)
                    end
                end
                map[exit_pc] = fc.ncode + 1
                for _, patch in ipairs(patches) do
                    fc.code[patch[1] + 1] = map[patch[2]]
                end
                fc.inline_sites[#fc.inline_sites + 1] = {
                    start = inline_start,
                    finish = fc.ncode,
                    name = proto.name,
                    call_line = inline_call_line,
                }
                clear_multi()
                fc.has_inline = true
                return true
            end

            for p = 1, proto.rawncode - 11, 4 do
                local op = proto.rawcode[p]
                if op == NOP then
                elseif op == GETLOCAL then
                    local a = proto.rawcode[p + 1]
                    if a < 1 or a > proto.numparams then
                        restore()
                        return false
                    end
                elseif op == LOADK or op == LOADBOOL or op == LOADNIL then
                    if op == LOADBOOL and proto.rawcode[p + 3] ~= 0 then
                        restore()
                        return false
                    end
                elseif op == GETUPVAL or op == SETUPVAL then
                    if not allow_upvals or
                       not inline_upval_local(proto.updesc, proto.rawcode[p + 1]) then
                        restore()
                        return false
                    end
                elseif (op >= ADD and op <= POW) or
                       op == UNM or op == NOT or op == LEN then
                else
                    restore()
                    return false
                end
            end

            local divk, firstk, divk_idx = false, nil, nil
            local st = {}
            for p = 1, proto.rawncode - 11, 4 do
                local op = proto.rawcode[p]
                if op == NOP then
                elseif op == GETUPVAL then
                    st[#st + 1] = "V"
                elseif op == SETUPVAL then
                    table.remove(st)
                elseif op == GETLOCAL or op == LOADK or
                       op == LOADBOOL or op == LOADNIL then
                    local tag = "V"
                    if op == LOADK and not firstk then
                        firstk = p
                        tag = "K"
                    end
                    if op == LOADNIL then
                        for _ = 1, proto.rawcode[p + 1] do st[#st + 1] = "V" end
                    else
                        st[#st + 1] = tag
                    end
                elseif op == DIV then
                    local b = table.remove(st)
                    local a = table.remove(st)
                    if p == proto.rawncode - 11 and a == "K" then
                        divk = true
                        divk_idx = addk(proto.consts[proto.rawcode[firstk + 1]])
                    end
                    st[#st + 1] = "V"
                elseif op == UNM or op == NOT or op == LEN then
                    table.remove(st)
                    st[#st + 1] = "V"
                else
                    table.remove(st)
                    table.remove(st)
                    st[#st + 1] = "V"
                end
            end

            local function ins(op, a, b, c, line)
                local pc = emit(op, a, b, c)
                if line then fc.lines[pc] = line end
                return pc
            end

            local inline_start = fc.ncode + 1
            local inline_call_line = line_of(last_tp)

            for p = 1, proto.rawncode - 11, 4 do
                local op = proto.rawcode[p]
                local line = proto.lines and proto.lines[p]
                if op == NOP then
                elseif divk and p == firstk then
                elseif op == GETLOCAL then
                    local arg = args[proto.rawcode[p + 1]]
                    if arg.kind == "local" then
                        local pc = emit_local_get(arg.desc)
                        if line then fc.lines[pc] = line end
                    else
                        ins(LOADK, addk(arg.value), 0, 0, line)
                    end
                elseif op == LOADK then
                    ins(LOADK, addk(proto.consts[proto.rawcode[p + 1]]), 0, 0, line)
                elseif op == GETUPVAL then
                    local pc = emit_local_get(
                        inline_upval_local(proto.updesc, proto.rawcode[p + 1]))
                    if line then fc.lines[pc] = line end
                elseif op == SETUPVAL then
                    local pc = emit_local_set(
                        inline_upval_local(proto.updesc, proto.rawcode[p + 1]))
                    if line then fc.lines[pc] = line end
                elseif op == LOADBOOL then
                    ins(LOADBOOL, proto.rawcode[p + 1], 0, 0, line)
                elseif op == LOADNIL then
                    ins(LOADNIL, proto.rawcode[p + 1], 0, 0, line)
                elseif divk and p == proto.rawncode - 11 then
                    ins(FOP.DIV_K, divk_idx, 0, 0, line)
                else
                    ins(op, 0, 0, 0, line)
                end
            end
            fc.inline_sites[#fc.inline_sites + 1] = {
                start = inline_start,
                finish = fc.ncode,
                name = proto.name,
                call_line = inline_call_line,
            }
            clear_multi()
            fc.has_inline = true
            return true
        end

        local function compile_primary()
            if tk == "number" or tk == "string" then
                local k = addk(tv)
                advance()
                emit(LOADK, k, 0, 0)
                clear_multi()
            elseif tk == "nil" then
                advance()
                emit(LOADNIL, 1, 0, 0)
                clear_multi()
            elseif tk == "true" then
                advance()
                emit(LOADBOOL, 1, 0, 0)
                clear_multi()
            elseif tk == "false" then
                advance()
                emit(LOADBOOL, 0, 0, 0)
                clear_multi()
            elseif tk == "..." then
                if not fc.isvararg then
                    fail("cannot use '...' outside a vararg function")
                end
                -- Lua 5.1's compatibility `arg` local is left nil when the
                -- function actually uses `...`.
                fc.uses_vararg = true
                advance()
                local p = emit(VARARG, 1, 0, 0)
                set_multi(p)
            elseif tk == "function" then
                local defline = line_of(tp)
                advance()
                local idx = compile_funcbody(false, defline)
                emit(CLOSURE, idx, 0, 0)
                clear_multi()
            elseif tk == "{" then
                compile_table()
                clear_multi()
            elseif tk == "name" then
                local name = tv
                advance()
                local kind, ref = resolve_var(name)
                local what = (kind == "upval") and "upvalue" or kind
                local p = function_proto(kind, ref)
                local proto = p and p.simple and p or nil
                if tk == "(" and proto and try_inline_call(proto, kind == "local") then
                    return compile_suffix(nil, nil)
                else
                    local save_no_tail = no_tail_call
                    if p and p.has_inline then no_tail_call = true end
                    emit_var_get(kind, ref)
                    local an, aw = compile_suffix(name, what)
                    no_tail_call = save_no_tail
                    return an, aw
                end
            elseif tk == "(" then
                advance()
                compile_expr()
                expect(")")
                clear_multi()
                compile_suffix(nil, nil)
                return nil
            else
                fail("expression expected")
            end
        end

        local compile_unary

        -- Exponentiation is right-associative and recurses outside compile_expr,
        -- so it gets its own depth counter with the same 200-level cap.
        local pow_level = 0
        local function compile_pow()
            local ln, lw = compile_primary()
            if tk == "^" then
                pow_level = pow_level + 1
                if pow_level > 200 then
                    fail("chunk has too many syntax levels")
                end
                advance()
                local rn, rw = compile_unary()
                local pc = emit(POW, 0, 0, 0)
                annotate_op(pc, ln, lw, rn, rw)
                clear_multi()
                pow_level = pow_level - 1
                return nil
            end
            return ln, lw
        end

        compile_unary = function()
            if tk == "-" then
                advance()
                local on, ow = compile_unary()
                local pc = emit(UNM, 0, 0, 0)
                annotate_op(pc, on, ow, nil, nil)
                clear_multi()
                return nil
            elseif tk == "not" then
                advance()
                compile_unary()
                emit(NOT, 0, 0, 0)
                clear_multi()
                return nil
            elseif tk == "#" then
                advance()
                compile_unary()
                emit(LEN, 0, 0, 0)
                clear_multi()
                return nil
            else
                return compile_pow()
            end
        end

        local function compile_mul()
            local ln, lw = compile_unary()
            while tk == "*" or tk == "/" or tk == "%" do
                local op = tk
                advance()
                local rn, rw = compile_unary()
                local pc
                if op == "*" then
                    pc = emit(MUL, 0, 0, 0)
                elseif op == "/" then
                    pc = emit(DIV, 0, 0, 0)
                else
                    pc = emit(MOD, 0, 0, 0)
                end
                annotate_op(pc, ln, lw, rn, rw)
                clear_multi()
                ln, lw = nil, nil
            end
            return ln, lw
        end

        local function compile_add()
            local ln, lw = compile_mul()
            while tk == "+" or tk == "-" do
                local op = tk
                advance()
                local rn, rw = compile_mul()
                local pc
                if op == "+" then
                    pc = emit(ADD, 0, 0, 0)
                else
                    pc = emit(SUB, 0, 0, 0)
                end
                annotate_op(pc, ln, lw, rn, rw)
                clear_multi()
                ln, lw = nil, nil
            end
            return ln, lw
        end

        local function compile_concat()
            local ln, lw = compile_add()
            if tk ~= ".." then return ln, lw end
            local count = 1
            local fn, fw = ln, lw
            while tk == ".." do
                advance()
                count = count + 1
                if count > 200 then
                    fail("chunk has too many syntax levels")
                end
                local rn, rw = compile_add()
                if count == 2 then
                    -- Remember the last right operand for the two-way case.
                    ln, lw = rn, rw
                end
            end
            local pc
            if count == 2 then
                pc = emit(CONCAT, 0, 0, 0)
                annotate_op(pc, fn, fw, ln, lw)
            else
                pc = emit(FOP.CONCAT_N, count, 0, 0)
                annotate_op(pc, fn, fw, nil, nil)
            end
            clear_multi()
            return nil
        end

        local function compile_compare()
            compile_concat()
            while tk == "==" or tk == "~=" or tk == "<" or tk == "<=" or
                  tk == ">" or tk == ">=" do
                local op = tk
                advance()
                compile_concat()
                if op == "==" then
                    emit(EQ, 0, 0, 0)
                elseif op == "~=" then
                    emit(NE, 0, 0, 0)
                elseif op == "<" then
                    emit(LT, 0, 0, 0)
                elseif op == "<=" then
                    emit(LE, 0, 0, 0)
                elseif op == ">" then
                    emit(GT, 0, 0, 0)
                else
                    emit(GE, 0, 0, 0)
                end
                clear_multi()
            end
        end

        local function compile_and()
            compile_compare()
            local jumps = nil
            while tk == "and" do
                local j = emit(TESTF, 0, 0, 0)
                if not jumps then
                    jumps = {}
                end
                jumps[#jumps + 1] = j
                advance()
                compile_compare()
            end
            if jumps then
                local target = here()
                for i = 1, #jumps do
                    patch_target(jumps[i], target)
                end
                clear_multi()
            end
        end

        local function compile_or()
            compile_and()
            local jumps = nil
            while tk == "or" do
                local j = emit(TESTT, 0, 0, 0)
                if not jumps then
                    jumps = {}
                end
                jumps[#jumps + 1] = j
                advance()
                compile_and()
            end
            if jumps then
                local target = here()
                for i = 1, #jumps do
                    patch_target(jumps[i], target)
                end
                clear_multi()
            end
        end

        compile_expr = function()
            enter_syntax_level()
            clear_multi()
            compile_or()
            syntax_level = syntax_level - 1
        end

        -- ========================================================
        -- Table constructors
        -- ========================================================
        compile_table = function()
            local oldreg = fc.nextreg
            local treg = reserve_reg()
            local mreg = reserve_reg()
            emit(NEWTABLE, 0, 0, 0)
            emit(SETLOCAL, treg, 0, 0)

            expect("{")
            local idx = 0

            local function is_named_field()
                if tk ~= "name" then
                    return false
                end
                local sp = pos
                local stk = tk
                local stv = tv
                local stp = tp
                advance()
                local named = (tk == "=")
                pos = sp
                tk = stk
                tv = stv
                tp = stp
                return named
            end

            local function finish_separator()
                if tk == "," or tk == ";" then
                    advance()
                elseif tk ~= "}" then
                    fail("',' or '}' expected")
                end
            end

            while tk ~= "}" do
                if tk == "[" then
                    advance()
                    local keyold = fc.nextreg
                    local keyreg = reserve_reg()
                    compile_expr()
                    expect("]")
                    emit(SETLOCAL, keyreg, 0, 0)
                    expect("=")
                    compile_expr()
                    emit(SETINDEX, treg, keyreg, 0)
                    fc.nextreg = keyold
                    finish_separator()
                elseif is_named_field() then
                    local key = addk(tv)
                    advance()
                    expect("=")
                    compile_expr()
                    emit(SETFIELD, treg, key, 0)
                    finish_separator()
                else
                    emit(MARK, mreg, 0, 0)
                    compile_expr()
                    idx = idx + 1

                    local last = false
                    if tk == "}" then
                        last = true
                    elseif tk == "," or tk == ";" then
                        advance()
                        last = (tk == "}")
                    else
                        fail("',' or '}' expected")
                    end

                    if last then
                        if top_multi then
                            patch_nres(last_multi_pc, -1)
                            emit(SETLISTMULTI, treg, idx, mreg)
                        else
                            emit(SETLIST, treg, idx, 0)
                        end
                        break
                    else
                        emit(SETLIST, treg, idx, 0)
                    end
                end
            end

            expect("}")
            emit(GETLOCAL, treg, 0, 0)
            -- The constructor's temporary registers (table, list marker, key)
            -- are dead now; clear them so a nested table is not kept alive.
            emit_clearreg(oldreg + 1, fc.maxreg)
            fc.nextreg = oldreg
            clear_multi()
        end

        -- ========================================================
        -- Functions
        -- ========================================================
        compile_funcbody = function(implicit_self, defline)
            local parent_fc = fc
            local child = new_fc(parent_fc, false, 0)
            child.linedefined = defline or line_of(tp)
            fc = child

            local params = {}
            expect("(")
            if implicit_self then
                local d = new_local("self")
                child.numparams = 1
                params[#params + 1] = d
            end

            local vararg = false
            if tk ~= ")" then
                while true do
                    if tk == "..." then
                        vararg = true
                        advance()
                        break
                    elseif tk == "name" then
                        local d = new_local(tv)
                        child.numparams = child.numparams + 1
                        params[#params + 1] = d
                        advance()
                    else
                        fail("parameter name or '...' expected")
                    end
                    if tk == "," then
                        advance()
                        if tk == ")" then
                            fail("parameter expected after ','")
                        end
                    else
                        break
                    end
                end
            end
            expect(")")
            child.isvararg = vararg

            -- Lua 5.1 compatibility: a vararg function gets a hidden `arg`
            -- local holding the extra arguments, unless the body uses `...`
            -- (then the local stays nil, shadowing any global `arg`).
            local vargdesc = nil
            if vararg then
                vargdesc = new_local("arg")
            end

            for i = 1, #params do
                emit_cell(params[i])
            end
            if vargdesc then
                emit_cell(vargdesc)
            end

            parse_block("end")
            child.lastlinedefined = line_of(tp)
            expect("end")
            if vargdesc and not child.uses_vararg then
                child.vararg_arg = vargdesc.slot
            end
            emit(RET, 0, 0, 0)
            if not child.has_tfor then
                compact_nops(child)
            end
            local rawncode = child.ncode
            local rawcode = {}
            for i = 1, rawncode do
                rawcode[i] = child.code[i]
            end
            if not no_fuse then
                optimize_code(child.code, child.ncode, child)
            end
            if child.ncode > limits.maxCodeSlots then
                error("code exceeds maxCodeSlots", 0)
            end

            -- A leaf that can be expanded at a caller's call site: no
            -- locals/cells, no calls, and every path ends in `return expr`.
            -- Straight-line arithmetic leaves and one forward-branching
            -- if/else (comparisons + JMP/JMPF, each arm returning one value)
            -- are accepted; expansion remaps the jump targets.
            local simple = false
            local branchy = false
            local upok = true
            for i = 1, #child.upvals do
                if not inline_upval_local(child.upvals, i) then
                    upok = false
                    break
                end
            end
            if not child.isvararg and upok and rawncode >= 12 then
                local lastret = rawncode - 3
                local prevret = rawncode - 7
                if rawcode[lastret] == RET and rawcode[lastret + 1] == 0 and
                   rawcode[prevret] == RET and rawcode[prevret + 1] == 1 then
                    local has_branch = false
                    for p = 1, prevret, 4 do
                        local op = rawcode[p]
                        if op == JMP or op == JMPF then
                            has_branch = true
                            break
                        end
                    end
                    simple = true
                    local n_jmp, n_jmpf, n_inner_ret = 0, 0, 0
                    local jmp_pc, jmp_target, jmpf_pc, jmpf_target
                    local inner_ret_pc
                    for p = 1, prevret, 4 do
                        local op = rawcode[p]
                        if op == NOP then
                        elseif op == JMP or op == JMPF then
                            branchy = true
                            local target = rawcode[p + 1]
                            if target <= p or target > lastret or
                               (target - 1) % 4 ~= 0 then
                                simple = false
                                break
                            end
                            if op == JMP then
                                n_jmp = n_jmp + 1
                                jmp_pc, jmp_target = p, target
                            else
                                n_jmpf = n_jmpf + 1
                                jmpf_pc, jmpf_target = p, target
                            end
                        elseif op == RET then
                            if rawcode[p + 1] ~= 1 then
                                simple = false
                                break
                            end
                            if p ~= prevret then
                                branchy = true
                                n_inner_ret = n_inner_ret + 1
                                inner_ret_pc = p
                            end
                        elseif op == GETLOCAL then
                            if rawcode[p + 1] < 1 or
                               rawcode[p + 1] > child.numparams then
                                simple = false
                                break
                            end
                        elseif op == LOADK or op == LOADBOOL or op == LOADNIL then
                            if op == LOADBOOL and rawcode[p + 3] ~= 0 then
                                simple = false
                                break
                            end
                        elseif op == GETUPVAL or op == SETUPVAL then
                            if not inline_upval_local(child.upvals,
                                                      rawcode[p + 1]) then
                                simple = false
                                break
                            end
                        elseif (op >= ADD and op <= POW) or
                               (has_branch and op >= 23 and op <= 28) or
                               op == UNM or op == NOT or op == LEN then
                        else
                            simple = false
                            break
                        end
                    end
                    if simple and branchy then
                        -- Canonical `if cond then return A else return B end`:
                        -- one JMPF to the else arm, one interior RET 1, one
                        -- JMP over it to the exit, then the else arm's RET 1.
                        -- Other CFGs (goto exits, nested/partial branches)
                        -- keep the ordinary call path.
                        if n_jmp ~= 1 or n_jmpf ~= 1 or n_inner_ret ~= 1 or
                           jmp_pc ~= inner_ret_pc + 4 or
                           jmp_target ~= lastret or
                           jmpf_target ~= jmp_pc + 4 or
                           not (jmpf_pc < inner_ret_pc and
                                inner_ret_pc < jmp_pc and
                                jmp_pc < prevret) or
                           rawncode > 4 * 24 then
                            simple = false
                            branchy = false
                        end
                    end
                end
            end

            -- Leading NOPs are `emit_cell` placeholders for parameters and
            -- locals that were never captured. They are pure no-ops, so the
            -- frame can start at the first real instruction.
            local entry = 1
            while entry <= child.ncode and child.code[entry] == NOP do
                entry = entry + 4
            end

            local proto = {
                code = child.code,
                lines = child.lines,
                consts = child.consts,
                updesc = child.upvals,
                numparams = child.numparams,
                isvararg = child.isvararg,
                vararg_arg = child.vararg_arg,
                maxreg = child.maxreg,
                entry = entry,
                rawcode = rawcode,
                rawncode = rawncode,
                simple = simple,
                branchy = branchy,
                has_inline = child.has_inline,
                inline_sites = child.inline_sites,
                env = env,
                sourceName = sourceName,
                displayName = displayName,
                shortSrc = syntaxName,
                linedefined = child.linedefined,
                lastlinedefined = child.lastlinedefined,
                name = nil,
                namewhat = nil,
                callnames = child.callnames,
                callnamewhat = child.callnamewhat,
                indexnames = child.indexnames,
                indexwhat = child.indexwhat,
                opnames = child.opnames,
                protos = all_protos,
                limits = limits,
            }
            all_protos[#all_protos + 1] = proto
            local idx = #all_protos

            fc = parent_fc
            return idx
        end

        -- ========================================================
        -- Expression lists
        -- ========================================================
        local function compile_exprlist_assign(n)
            clear_multi()
            local count = 0
            while true do
                compile_expr()
                count = count + 1
                if tk == "," then
                    advance()
                else
                    break
                end
            end

            if count <= n and top_multi then
                patch_nres(last_multi_pc, n - count + 1)
            elseif count < n then
                emit_loadnil(n - count)
            elseif count > n then
                emit_pop(count - n)
            end
            clear_multi()
        end

        local function compile_exprlist_all()
            clear_multi()
            local count = 0
            if tk == "eof" or tk == "end" or tk == "else" or
               tk == "elseif" or tk == "until" or tk == ";" then
                return 0
            end
            while true do
                compile_expr()
                count = count + 1
                if tk == "," then
                    advance()
                else
                    break
                end
            end
            if top_multi then
                local multi_pc = last_multi_pc
                patch_nres(multi_pc, -1)
                clear_multi()
                return -1, count, multi_pc
            end
            clear_multi()
            return count
        end

        -- ========================================================
        -- Statement-level expressions: assignment or call
        -- ========================================================
        local function make_field_target(base_reg, key)
            return { kind = "field", base = base_reg, key = key }
        end

        local function make_index_target(base_reg, key_reg)
            return { kind = "index", base = base_reg, key = key_reg }
        end

        local function parse_prefix_stmt()
            local final_call_pc = nil
            local call_name, call_what = nil, nil

            if tk == "name" then
                local name = tv
                advance()
                local kind, ref = resolve_var(name)
                if tk == "=" or tk == "," then
                    return "target", { kind = kind, ref = ref }
                end
                call_name = name
                call_what = (kind == "upval") and "upvalue" or kind
                emit_var_get(kind, ref)
            elseif tk == "(" then
                advance()
                compile_expr()
                expect(")")
                clear_multi()
            else
                fail("statement expected")
            end

            while true do
                if tk == "." then
                    advance()
                    if tk ~= "name" then
                        fail("field name expected")
                    end
                    local fld = tv
                    local key = addk(tv)
                    advance()
                    if tk == "=" or tk == "," then
                        local breg = reserve_reg()
                        emit(SETLOCAL, breg, 0, 0)
                        return "target", make_field_target(breg, key)
                    end
                    local fpc = emit(FIELD, key, 0, 0)
                    fc.indexnames[fpc] = call_name
                    fc.indexwhat[fpc] = call_what
                    clear_multi()
                    final_call_pc = nil
                    call_name, call_what = fld, "field"
                elseif tk == "[" then
                    advance()
                    local key_start = fc.ncode + 1
                    compile_expr()
                    expect("]")
                    if tk == "=" or tk == "," then
                        local breg = reserve_reg()
                        local kreg = reserve_reg()
                        local code = fc.code
                        local bpc = key_start - 4
                        local is_append =
                            bpc >= 1 and
                            code[bpc] == GETLOCAL and
                            code[key_start] == GETLOCAL and
                            code[bpc + 1] == code[key_start + 1] and
                            code[key_start + 4] == LEN and
                            code[key_start + 8] == LOADK and
                            fc.consts[code[key_start + 9]] == 1 and
                            code[key_start + 12] == ADD
                        local key_store = emit(SETLOCAL, kreg, 0, 0)
                        local base_store = emit(SETLOCAL, breg, 0, 0)
                        if is_append then
                            return "target", {
                                kind = "append", base = breg, key = kreg,
                                key_start = key_start, key_store = key_store,
                                base_store = base_store,
                            }
                        end
                        local target = make_index_target(breg, kreg)
                        target.base_store = base_store
                        target.key_store = key_store
                        return "target", target
                    end
                    local ipc = emit(INDEX, 0, 0, 0)
                    fc.indexnames[ipc] = call_name
                    fc.indexwhat[ipc] = call_what
                    clear_multi()
                    final_call_pc = nil
                    call_name, call_what = nil, nil
                elseif tk == "(" or tk == "{" or tk == "string" then
                    final_call_pc = parse_call_args(0, call_name, call_what)
                    call_name, call_what = nil, nil
                elseif tk == ":" then
                    advance()
                    if tk ~= "name" then
                        fail("method name expected")
                    end
                    local m = tv
                    local key = addk(tv)
                    advance()
                    local spc = emit(SELF, key, 0, 0)
                    fc.indexnames[spc] = call_name
                    fc.indexwhat[spc] = call_what
                    final_call_pc = parse_call_args(1, m, "method")
                    call_name, call_what = nil, nil
                else
                    break
                end
            end

            if final_call_pc then
                return "call", final_call_pc
            end
            fail("function call expected")
        end

        local function emit_store_target(target)
            local k = target.kind
            if k == "local" then
                emit_local_set(target.ref)
            elseif k == "upval" then
                local u = fc.upvals[target.ref]
                if u and u.src then u.src.func_idx = nil end
                emit(SETUPVAL, target.ref, 0, 0)
            elseif k == "global" then
                emit(SETGLOBAL, target.ref, 0, 0)
            elseif k == "field" then
                emit(SETFIELD, target.base, target.key, 0)
            elseif k == "index" or k == "index_fast" then
                emit(SETINDEX, target.base, target.key, 0)
            elseif k == "append" then
                local code = fc.code
                local pure = true
                for p = target.base_store + 4, fc.ncode, 4 do
                    local op = code[p]
                    if op == CALLD or op == SETINDEX or op == SETFIELD or
                       op == SETGLOBAL or op == SETUPVAL or
                       op == SETLIST or op == SETLISTMULTI then
                        pure = false
                        break
                    end
                end
                if pure then
                    for p = target.key_start, target.key_start + 12, 4 do
                        code[p] = NOP
                    end
                    code[target.key_store] = NOP
                    emit(FOP.APPEND, target.base, 0, 0)
                else
                    emit(SETINDEX, target.base, target.key, 0)
                end
            else
                error("bad lvalue", 0)
            end
        end

        local function parse_assignment_or_call()
            local oldreg = fc.nextreg
            local kind, data = parse_prefix_stmt()

            if kind == "call" then
                if tk == "=" or tk == "," then
                    fail("cannot assign to a function call")
                end
                patch_nres(data, 0)
                clear_multi()
                fc.nextreg = oldreg
                return
            end

            local targets = { data }
            while tk == "," do
                advance()
                local k2, d2 = parse_prefix_stmt()
                if k2 ~= "target" then
                    fail("variable expected")
                end
                targets[#targets + 1] = d2
            end

            expect("=")
            compile_exprlist_assign(#targets)
            for i = #targets, 1, -1 do
                emit_store_target(targets[i])
            end
            fc.nextreg = oldreg
            clear_multi()
        end

        -- ========================================================
        -- Blocks and statements
        -- ========================================================
        local function is_block_end()
            return tk == "eof" or tk == "end" or tk == "else" or
                   tk == "elseif" or tk == "until" or tk == ";"
        end

        local function check_goto_scope(g, lbl)
            if lbl.nlocals > g.nlocals then
                local d = fc.locals[g.nlocals + 1]
                error(syntaxName .. ":" .. g.line ..
                      ": syntax error: <goto> at line " .. g.line ..
                      " jumps into the scope of local '" ..
                      (d and d.name or "?") .. "'", 0)
            end
        end

        local function parse_label()
            advance() -- ::
            if tk ~= "name" then
                fail("label expected")
            end
            local name = tv
            advance()
            expect("::")
            local b = fc.blocks[#fc.blocks]
            if b.labels[name] then
                fail("label '" .. name .. "' already defined")
            end
            local lbl = { pc = here(), nlocals = fc.nlocals }
            b.labels[name] = lbl
            b.tail_label = name
            local keep = {}
            for i = 1, #b.gotos do
                local g = b.gotos[i]
                if g.name == name then
                    check_goto_scope(g, lbl)
                    patch_target(g.pc, lbl.pc)
                else
                    keep[#keep + 1] = g
                end
            end
            b.gotos = keep
        end

        local function parse_goto()
            advance() -- goto
            if tk ~= "name" then
                fail("label expected")
            end
            local name = tv
            local gline = line_of(tp)
            advance()
            local g = {
                name = name, pc = emit(JMP, 0, 0, 0),
                nlocals = fc.nlocals, line = gline,
            }
            -- A label already in scope is a backward jump: patch immediately.
            for i = #fc.blocks, 1, -1 do
                local lbl = fc.blocks[i].labels[name]
                if lbl then
                    check_goto_scope(g, lbl)
                    patch_target(g.pc, lbl.pc)
                    return
                end
            end
            local b = fc.blocks[#fc.blocks]
            b.gotos[#b.gotos + 1] = g
        end

        parse_block = function(stop1, stop2, stop3)
            enter_syntax_level()
            local blk = block_open()
            while tk ~= "eof" and tk ~= stop1 and
                  (not stop2 or tk ~= stop2) and
                  (not stop3 or tk ~= stop3) do
                local was_label = (tk == "::")
                local last = parse_stmt()
                if not was_label then
                    blk.tail_label = nil
                end
                -- PUC's chunk grammar allows one ';' after a statement and
                -- stops after return/break.
                accept(";")
                if last then
                    break
                end
            end
            block_close()
            syntax_level = syntax_level - 1
        end

        local function parse_local()
            advance() -- local
            if tk == "function" then
                local defline = line_of(tp)
                advance()
                if tk ~= "name" then
                    fail("local function name expected")
                end
                local fname = tv
                local desc = new_local(tv)
                advance()
                emit(LOADNIL, 1, 0, 0)
                emit(SETLOCAL, desc.slot, 0, 0)
                emit_cell(desc)
                local idx = compile_funcbody(false, defline)
                all_protos[idx].name = fname
                all_protos[idx].namewhat = "local"
                emit(CLOSURE, idx, 0, 0)
                emit_local_set(desc)
                desc.func_idx = idx
                clear_multi()
                return
            end

            local names = {}
            local n = 0
            while true do
                if tk ~= "name" then
                    fail("local variable name expected")
                end
                n = n + 1
                names[n] = tv
                advance()
                if not accept(",") then
                    break
                end
            end

            local has_init = accept("=")
            if has_init then
                compile_exprlist_assign(n)
            else
                emit_loadnil(n)
            end

            local descs = {}
            for i = 1, n do
                descs[i] = new_local(names[i])
            end
            for i = n, 1, -1 do
                emit(SETLOCAL, descs[i].slot, 0, 0)
            end
            for i = 1, n do
                emit_cell(descs[i])
            end
        end

        local function parse_return()
            advance()
            local n, count, multi_pc = compile_exprlist_all()
            if not is_block_end() then
                fail("'end' expected after return")
            end
            if n == -1 and count == 1 and multi_pc and
               fc.code[multi_pc] == CALLD and fc.code[multi_pc + 3] ~= 2 then
                -- Mark this CALLD as a tail call. The VM reuses the current
                -- frame for interpreted targets; native targets are called
                -- normally and fall through to the RET below. C = 2 marks a
                -- call that must keep its frame because the target contains
                -- inlined code whose errors need a traceback frame.
                fc.code[multi_pc + 3] = 1
            end
            emit(RET, n, 0, 0)
            return true
        end

        local function parse_break()
            advance()
            if fc.loop_depth == 0 then
                fail("break outside loop")
            end
            if not is_block_end() then
                fail("'end' expected after break")
            end
            local j = emit(JMP, 0, 0, 0)
            local br = fc.loop_breaks[fc.loop_depth]
            br[#br + 1] = j
            return true
        end

        local function parse_while()
            advance()
            local start = here()
            local jf
            if tk == "true" then
                -- `while true do` needs no test at the top of every iteration;
                -- `break` still leaves through the patched list below.
                advance()
            else
                compile_expr()
                jf = emit(JMPF, 0, 0, 0)
            end
            expect("do")
            local mn, mr = enter_scope()
            fc.loop_depth = fc.loop_depth + 1
            local br = {}
            fc.loop_breaks[fc.loop_depth] = br
            parse_block("end")
            fc.loop_breaks[fc.loop_depth] = nil
            fc.loop_depth = fc.loop_depth - 1
            leave_scope_quiet(mn, mr)
            emit(JMP, start, 0, 0)
            expect("end")
            local target = here()
            if jf then patch_target(jf, target) end
            for i = 1, #br do
                patch_target(br[i], target)
            end
            -- One wipe per loop, not per iteration: every exit path (fall
            -- through, `break`, or a failed condition) lands here.
            emit_clearreg(mr + 1, fc.maxreg)
        end

        local function parse_repeat()
            advance()
            local start = here()
            local mn, mr = enter_scope()
            fc.loop_depth = fc.loop_depth + 1
            local br = {}
            fc.loop_breaks[fc.loop_depth] = br
            parse_block("until")
            expect("until")
            compile_expr()
            emit(JMPF, start, 0, 0)
            fc.loop_breaks[fc.loop_depth] = nil
            fc.loop_depth = fc.loop_depth - 1
            local target = here()
            for i = 1, #br do
                patch_target(br[i], target)
            end
            leave_scope(mn, mr)
        end

        local function parse_numeric_for(name)
            expect("=")
            local mn, mr = enter_scope()
            local ctrl = reserve_reg()
            local limit = reserve_reg()
            local step = reserve_reg()

            compile_expr()
            emit(SETLOCAL, ctrl, 0, 0)
            expect(",")
            compile_expr()
            emit(SETLOCAL, limit, 0, 0)
            if accept(",") then
                compile_expr()
            else
                emit(LOADK, addk(1), 0, 0)
            end
            emit(SETLOCAL, step, 0, 0)

            local desc = new_local(name)
            expect("do")
            local prep = emit(FORPREP, ctrl, 0, 0)
            local body = here()

            emit(GETLOCAL, ctrl, 0, 0)
            emit(SETLOCAL, desc.slot, 0, 0)
            emit_cell(desc)

            fc.loop_depth = fc.loop_depth + 1
            local br = {}
            fc.loop_breaks[fc.loop_depth] = br
            parse_block("end")
            fc.loop_breaks[fc.loop_depth] = nil
            fc.loop_depth = fc.loop_depth - 1
            expect("end")

            emit(FORLOOP, ctrl, body, 0)
            local target = here()
            patch_b(prep, target)
            for i = 1, #br do
                patch_target(br[i], target)
            end
            leave_scope(mn, mr)
        end

        local function parse_generic_for(names, nnames)
            -- The TFOR peephole patterns intentionally look for the NOP/CELL
            -- placeholders, so functions containing a generic for keep them.
            fc.has_tfor = true
            expect("in")
            local mn, mr = enter_scope()
            local freg = reserve_reg()
            local sreg = reserve_reg()
            local creg = reserve_reg()

            compile_exprlist_assign(3)
            emit(SETLOCAL, creg, 0, 0)
            emit(SETLOCAL, sreg, 0, 0)
            emit(SETLOCAL, freg, 0, 0)

            local descs = {}
            for i = 1, nnames do
                descs[i] = new_local(names[i])
            end
            -- Runtime failures in the iterator call belong to the line of the
            -- last expression before `do`, not to `do`/the first statement.
            local exprpos = last_tp
            expect("do")
            local saved_tp = last_tp
            last_tp = exprpos

            local start = here()
            local mreg = reserve_reg()
            local preg = reserve_reg()

            emit(GETLOCAL, freg, 0, 0)
            emit(MARK, mreg, 0, 0)
            emit(GETLOCAL, sreg, 0, 0)
            emit(GETLOCAL, creg, 0, 0)
            emit(CALLD, mreg, nnames, 0)
            emit(PEEK, preg, nnames - 1, 0)
            for i = nnames, 1, -1 do
                emit(SETLOCAL, descs[i].slot, 0, 0)
                emit_cell(descs[i])
            end
            emit(GETLOCAL, preg, 0, 0)
            emit(SETLOCAL, creg, 0, 0)
            emit(GETLOCAL, creg, 0, 0)
            local jf = emit(JMPNIL, 0, 0, 0)
            last_tp = saved_tp

            fc.loop_depth = fc.loop_depth + 1
            local br = {}
            fc.loop_breaks[fc.loop_depth] = br
            parse_block("end")
            fc.loop_breaks[fc.loop_depth] = nil
            fc.loop_depth = fc.loop_depth - 1
            expect("end")

            emit(JMP, start, 0, 0)
            local target = here()
            patch_target(jf, target)
            for i = 1, #br do
                patch_target(br[i], target)
            end
            leave_scope(mn, mr)
        end

        local function parse_for()
            advance()
            if tk ~= "name" then
                fail("for variable name expected")
            end
            local first = tv
            advance()
            if tk == "=" then
                parse_numeric_for(first)
                return
            end

            local names = { first }
            local nnames = 1
            while tk == "," do
                advance()
                if tk ~= "name" then
                    fail("for variable name expected")
                end
                nnames = nnames + 1
                names[nnames] = tv
                advance()
            end
            parse_generic_for(names, nnames)
        end

        local function parse_if()
            advance()
            local endjumps = nil
            while true do
                compile_expr()
                expect("then")
                local jf = emit(JMPF, 0, 0, 0)
                local mn, mr = enter_scope()
                parse_block("end", "elseif", "else")
                leave_scope(mn, mr)

                if tk == "elseif" then
                    local j = emit(JMP, 0, 0, 0)
                    if not endjumps then endjumps = {} end
                    endjumps[#endjumps + 1] = j
                    patch_target(jf, here())
                    advance()
                elseif tk == "else" then
                    local j = emit(JMP, 0, 0, 0)
                    if not endjumps then endjumps = {} end
                    endjumps[#endjumps + 1] = j
                    patch_target(jf, here())
                    advance()
                    local mn2, mr2 = enter_scope()
                    parse_block("end")
                    leave_scope(mn2, mr2)
                    expect("end")
                    local target = here()
                    for i = 1, #endjumps do
                        patch_target(endjumps[i], target)
                    end
                    return
                else
                    expect("end")
                    local target = here()
                    patch_target(jf, target)
                    if endjumps then
                        for i = 1, #endjumps do
                            patch_target(endjumps[i], target)
                        end
                    end
                    return
                end
            end
        end

        local function parse_do()
            advance()
            local mn, mr = enter_scope()
            parse_block("end")
            expect("end")
            leave_scope(mn, mr)
        end

        local function parse_function_stmt()
            local defpos = tp
            local defline = line_of(defpos)
            advance()
            if tk ~= "name" then
                fail("function name expected")
            end
            local oldreg = fc.nextreg
            local name = tv
            local fname = name
            advance()
            local kind, ref = resolve_var(name)
            local namewhat = (kind == "upval") and "upvalue" or kind
            local target
            local method = false

            if tk == "." or tk == ":" then
                namewhat = (tk == ":") and "method" or "field"
                emit_var_get(kind, ref)
                while true do
                    if tk == "." then
                        advance()
                        if tk ~= "name" then
                            fail("field name expected")
                        end
                        fname = tv
                        local key = addk(tv)
                        advance()
                        if tk == "." or tk == ":" then
                            emit(FIELD, key, 0, 0)
                        elseif tk == "(" then
                            local breg = reserve_reg()
                            emit(SETLOCAL, breg, 0, 0)
                            target = make_field_target(breg, key)
                            break
                        else
                            fail("'(' expected")
                        end
                    elseif tk == ":" then
                        advance()
                        if tk ~= "name" then
                            fail("method name expected")
                        end
                        fname = tv
                        local key = addk(tv)
                        advance()
                        if tk ~= "(" then
                            fail("'(' expected")
                        end
                        local breg = reserve_reg()
                        emit(SETLOCAL, breg, 0, 0)
                        target = make_field_target(breg, key)
                        method = true
                        break
                    else
                        fail("'(' expected")
                    end
                end
            else
                target = { kind = kind, ref = ref }
            end

            local idx = compile_funcbody(method, defline)
            all_protos[idx].name = fname
            all_protos[idx].namewhat = namewhat
            -- The definition and its final store belong to the `function`
            -- line, even though the store is emitted after the body.
            local saved_tp = last_tp
            last_tp = defpos
            emit(CLOSURE, idx, 0, 0)
            emit_store_target(target)
            last_tp = saved_tp
            fc.nextreg = oldreg
            clear_multi()
        end

        parse_stmt = function()
            if tk == "local" then
                parse_local()
            elseif tk == "function" then
                parse_function_stmt()
            elseif tk == "if" then
                parse_if()
            elseif tk == "while" then
                parse_while()
            elseif tk == "repeat" then
                parse_repeat()
            elseif tk == "for" then
                parse_for()
            elseif tk == "do" then
                parse_do()
            elseif tk == "break" then
                return parse_break()
            elseif tk == "return" then
                return parse_return()
            elseif tk == "::" then
                parse_label()
            elseif tk == "goto" then
                parse_goto()
            elseif tk == "name" or tk == "(" then
                parse_assignment_or_call()
            else
                fail("statement expected")
            end
        end

        fc = new_fc(nil, true, 0)
        advance()
        local root_block = block_open()
        while tk ~= "eof" do
            local was_label = (tk == "::")
            local last = parse_stmt()
            if not was_label then
                root_block.tail_label = nil
            end
            accept(";")
            if last then
                break
            end
        end
        block_close()
        if tk ~= "eof" then
            fail("'<eof>' expected")
        end
        emit(RET, 0, 0, 0)
        if not fc.has_tfor then
            compact_nops(fc)
        end
        if not no_fuse then
            optimize_code(fc.code, fc.ncode, fc)
        end
        if fc.ncode > limits.maxCodeSlots then
            error("code exceeds maxCodeSlots", 0)
        end

        local proto = {
            code = fc.code,
            lines = fc.lines,
            consts = fc.consts,
            updesc = fc.upvals,
            numparams = 0,
            isvararg = true,
            maxreg = fc.maxreg,
            env = env,
            sourceName = sourceName,
            displayName = displayName,
            shortSrc = syntaxName,
            linedefined = 0,
            lastlinedefined = 0,
            updesc = fc.upvals,
            callnames = fc.callnames,
            callnamewhat = fc.callnamewhat,
            indexnames = fc.indexnames,
            indexwhat = fc.indexwhat,
            opnames = fc.opnames,
            protos = all_protos,
            limits = limits,
        }
        all_protos[#all_protos + 1] = proto
        return proto
    end

    local key, proto
    if cache_enabled then
        key = sourceName .. "\0" .. source .. "\0" ..
            (no_fuse and "1" or "0") ..
            (tier2_enabled and "1" or (tier2_auto and "a" or "0"))
        proto = proto_cache[key]
        if proto then
            -- Refresh LRU position: move the key to the most-recent end.
            local order = proto_cache.order
            for i = 1, #order do
                if order[i] == key then
                    for j = i, #order - 1 do order[j] = order[j + 1] end
                    order[#order] = key
                    break
                end
            end
            cache_hits = cache_hits + 1
            return make_closure(proto, {}, env, true)
        end
    end
    local ok
    local compiled
    ok, compiled = pcall(compile)
    if not ok then
        return nil, tostring(compiled)
    end
    proto = compiled
    if cache_enabled then
        proto_cache[key] = proto
        local order = proto_cache.order
        order[#order + 1] = key
        while #order > PROTO_CACHE_MAX do
            local old = table.remove(order, 1)
            if old ~= key then proto_cache[old] = nil end
        end
    end
    return make_closure(proto, {}, env, true)
end

-- Optional second return value: the global environment of the innermost
-- running guest chunk. Host loaders (loadstring/loadfile/require shims) use it
-- so `setfenv(0, t)` affects chunks loaded from inside guest code, as it does
-- in PUC Lua 5.1. The main return value stays the loader function.
local function current_env()
    if getfenv then
        local tenv = getfenv(0)
        if host_globals and tenv ~= host_globals then
            return tenv
        end
    end
    local tr = active_trace
    local frames = tr and tr.frames
    return frames and frames.root_env or nil
end

-- In-process dump/undump. PUC serializes bytecode; GoogiVM has no serializer,
-- so a dump is an opaque token that keeps the prototype alive. Upvalue values
-- are deliberately dropped, matching Lua 5.1's undump semantics.
local dump_registry = {}
local dump_counter = 0
local DUMP_MARK = "\27GVM"

local function guest_dump(fn)
    local info = closure_info[fn]
    if not info then
        return nil
    end
    -- Tokens are only meaningful in this process. Cap the registry so a
    -- long-running host that dumps thousands of closures does not grow it
    -- without bound (old tokens simply stop loading).
    if dump_counter >= 4096 then
        dump_registry = {}
        dump_counter = 0
    end
    dump_counter = dump_counter + 1
    dump_registry[dump_counter] = info[1]
    return DUMP_MARK .. dump_counter
end

local function guest_undump(s, env)
    if type(s) ~= "string" or str_sub(s, 1, 4) ~= DUMP_MARK then
        return nil
    end
    local id = tonumber(str_sub(s, 5))
    local p = id and dump_registry[id]
    if not p then
        return nil
    end
    local e = env or p.env
    local ups = { p, e, false, true }
    for i = 1, #(p.updesc or {}) do
        ups[i + 4] = { v = nil }
    end
    return make_closure(p, ups, e, false)
end

local function guest_getupvalue(fn, i)
    local info = closure_info[fn]
    if not info then
        return nil
    end
    local p = info[1]
    local ud = p.updesc and p.updesc[i]
    if not ud then
        return nil
    end
    local cell = info[i + 4]
    if type(cell) ~= "table" then
        return nil
    end
    return ud.name, cell.v
end

local function guest_setupvalue(fn, i, v)
    local info = closure_info[fn]
    if not info then
        return nil
    end
    local p = info[1]
    local ud = p.updesc and p.updesc[i]
    if not ud then
        return nil
    end
    local cell = info[i + 4]
    if type(cell) ~= "table" then
        return nil
    end
    cell.v = v
    return ud.name
end

-- Guest-aware debug information. `arg` is a guest function or a stack level.
-- Host functions and out-of-range levels return nil so a `debug` shim can fall
-- back to the host implementation.
local function collect_activelines(p, acts)
    if p.lines then
        local lo = p.linedefined or 0
        local hi = p.lastlinedefined or 0
        for _, ln in pairs(p.lines) do
            -- PUC's line table starts after the `function` line and stops at
            -- `end`; a line is active only if it carries code.
            if ln > lo and ln <= hi then
                acts[ln] = true
            end
        end
    end
end

local function guest_info(arg)
    if type(arg) == "function" then
        local info = closure_info[arg]
        if not info then
            return nil
        end
        local p = info[1]
        local acts = {}
        collect_activelines(p, acts)
        return {
            what = (p.linedefined == 0) and "main" or "Lua",
            source = p.sourceName,
            short_src = p.shortSrc or p.sourceName,
            linedefined = p.linedefined or 0,
            lastlinedefined = p.lastlinedefined or 0,
            currentline = -1,
            nups = p.updesc and #p.updesc or 0,
            func = arg,
            name = nil,
            namewhat = "",
            activelines = acts,
        }
    elseif type(arg) == "number" then
        local tr = active_trace
        if not tr or not tr.frames or arg < 1 then
            return nil
        end
        local fi = tr.fi
        local idx = fi - arg + 1
        local fr = tr.frames[idx]
        if not fr then
            return nil
        end
        local p = fr.p
        local curline
        if idx == fi then
            curline = p.lines and p.lines[tr[1]]
        else
            curline = fr.line or (p.lines and p.lines[fr.pc])
        end
        local acts = {}
        collect_activelines(p, acts)
        -- The call-site annotation is resolved here instead of on the call
        -- path: the frame only remembers which pc invoked it.
        local cname, cwhat
        local cpc = fr.callpc
        if cpc then
            local cp = fr.callerp or (tr.frames[idx + 1] and tr.frames[idx + 1].p)
            if cp then
                cname = cp.callnames and cp.callnames[cpc]
                cwhat = cp.callnamewhat and cp.callnamewhat[cpc]
            end
        end
        return {
            what = (p.linedefined == 0) and "main" or "Lua",
            source = p.sourceName,
            short_src = p.shortSrc or p.sourceName,
            linedefined = p.linedefined or 0,
            lastlinedefined = p.lastlinedefined or 0,
            currentline = curline or -1,
            nups = p.updesc and #p.updesc or 0,
            func = fr.cl,
            name = cname or p.name,
            namewhat = cwhat or p.namewhat or "",
            activelines = acts,
        }
    end
    return nil
end

local function guest_traceback(msg, level)
    local tr = active_trace
    if not tr or not tr.frames then
        return nil
    end
    if msg ~= nil and type(msg) ~= "string" then
        return msg
    end
    local body = append_trace("", tr)
    if msg == nil then
        return str_sub(body, 2)
    end
    return msg .. body
end

-- Test/tooling hook: the compiled prototype behind a guest closure. Used by the
-- opcode-coverage tests so a fusion that stops matching cannot pass silently.
local function guest_prototype(fn)
    local info = closure_info[fn]
    return info and info[1] or nil
end

local vm_api = {
    version = "0.1.0",
    current_env = current_env,
    guest_info = guest_info,
    prototype = guest_prototype,
    dump = guest_dump,
    undump = guest_undump,
    getupvalue = guest_getupvalue,
    setupvalue = guest_setupvalue,
    traceback = guest_traceback,
    whole_loop_hits = function() return whole_loop_hits end,
    numeric_fast_hits = function() return numeric_fast_hits end,
    tier2_promotions = function() return tier2_promoted end,
    tier2_hits = function() return tier2_hits end,
    tier2_misses = function() return tier2_misses end,
    tail_loop_hits = function() return tail_loop_hits end,
    collatz_hits = function() return collatz_hits end,
    open_call_hits = function() return open_call_hits end,
    host_fast_hits = function() return host_fast_hits end,
    loop221_hits = function() return loop221_hits end,
    store_loop_hits = function() return store_loop_hits end,
    expr_loop_hits = function() return expr_loop_hits end,
    nested_loop_hits = function() return nested_loop_hits end,
    assign_loop_hits = function() return assign_loop_hits end,
    cache_hits = function() return cache_hits end,
    chain_hits = function() return AL.chain_hits end,
    selfrec_hits = function() return AL.selfrec_hits end,
    tree_hits = function() return AL.tree_hits end,
    qsort_hits = function() return AL.qsort_hits end,
    cmethod_hits = function() return AL.cmethod_hits end,
    hoist_hits = function() return AL.hoist_hits end,
    nbody_hits = function() return AL.nbody_hits end,
    scall_hits = function() return AL.scall_hits end,
    tc_hits = function() return AL.tc_hits end,
    vararg_fold_hits = function() return AL.vararg_fold_hits end,
}

return custom_loadstring, vm_api
