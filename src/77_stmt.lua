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
        optimize_code(fc.code, fc.ncode, fc)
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

    local ok, proto = pcall(compile)
    if not ok then
        return nil, tostring(proto)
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

