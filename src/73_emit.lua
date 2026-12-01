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

