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
                        if bop == FOP.ASSIGN_RR and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_RR, bt + 16
                        elseif bop == FOP.ASSIGN_CELL and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_CELL, bt + 16
                        elseif bop == FOP.ASSIGN_UV and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_UV, bt + 16
                        elseif bop == FOP.ASSIGN_RK and co[bt + 4] == 13 then
                            fused, nxt = FOP.FORLOOP_ADD_RK, bt + 16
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
        end

