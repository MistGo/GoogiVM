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
            optimize_code(child.code, child.ncode, child)
            if child.ncode > limits.maxCodeSlots then
                error("code exceeds maxCodeSlots", 0)
            end

            -- A leaf that can be expanded at a caller's call site: no
            -- upvalues, no locals/cells, no branches or calls, and a single
            -- arithmetic `return expr`.
            local simple = false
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
                    simple = true
                    for p = 1, rawncode - 11, 4 do
                        local op = rawcode[p]
                        if op == NOP then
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
                               op == UNM or op == NOT or op == LEN then
                        else
                            simple = false
                            break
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

