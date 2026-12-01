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

