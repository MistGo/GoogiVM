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
    if limits.maxArgs and nargs > limits.maxArgs then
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
    if limits.maxStack and top > limits.maxStack then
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

        if op >= 52 then
            -- Fast-path ordering for the hottest fused opcodes.

            -- Balanced dispatch tree (generated): ~5 compares instead of ~90.
            if op < 140 then
                if op < 83 then
                    if op < 67 then
                        if op < 59 then
                            if op < 55 then
                                if op == 52 then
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
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 55 then
                                    S[base + C[pc + 1]] = K[C[pc + 2]]
                                    pc = pc + 8
                                elseif op == 56 then
                                    local dest = base + C[pc + 1]
                                    local t = S[base + C[pc + 2]]
                                    local k = S[base + C[pc + 3]]
                                    S[dest] = t[k]
                                    pc = pc + 16
                                elseif op == 57 then
                                    local dest = base + C[pc + 1]
                                    local t = S[base + C[pc + 2]]
                                    S[dest] = t[K[C[pc + 3]]]
                                    pc = pc + 12
                                elseif op == 58 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] + S[base + C[pc + 2]]
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 62 then
                                if op == 59 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] + K[C[pc + 2]]
                                    pc = pc + 12
                                elseif op == 60 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] - S[base + C[pc + 2]]
                                    pc = pc + 12
                                elseif op == 61 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] - K[C[pc + 2]]
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 64 then
                                    if op == 62 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] * S[base + C[pc + 2]]
                                        pc = pc + 12
                                    elseif op == 63 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] * K[C[pc + 2]]
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 64 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] / S[base + C[pc + 2]]
                                        pc = pc + 12
                                    elseif op == 65 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] / K[C[pc + 2]]
                                        pc = pc + 12
                                    elseif op == 66 then
                                        top = top + 1
                                        S[top] = S[base + C[pc + 1]] % S[base + C[pc + 2]]
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    else
                        if op < 74 then
                            if op < 70 then
                                if op == 67 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] % K[C[pc + 2]]
                                    pc = pc + 12
                                elseif op == 68 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] ^ S[base + C[pc + 2]]
                                    pc = pc + 12
                                elseif op == 69 then
                                    top = top + 1
                                    S[top] = S[base + C[pc + 1]] ^ K[C[pc + 2]]
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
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
                                elseif op == 73 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] ~= K[C[pc + 2]])
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 78 then
                                if op == 74 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] < S[base + C[pc + 2]])
                                    pc = pc + 12
                                elseif op == 75 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] < K[C[pc + 2]])
                                    pc = pc + 12
                                elseif op == 76 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] <= S[base + C[pc + 2]])
                                    pc = pc + 12
                                elseif op == 77 then
                                    top = top + 1
                                    S[top] = (S[base + C[pc + 1]] <= K[C[pc + 2]])
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 80 then
                                    if op == 78 then
                                        top = top + 1
                                        S[top] = (S[base + C[pc + 1]] > S[base + C[pc + 2]])
                                        pc = pc + 12
                                    elseif op == 79 then
                                        top = top + 1
                                        S[top] = (S[base + C[pc + 1]] > K[C[pc + 2]])
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 80 then
                                        top = top + 1
                                        S[top] = (S[base + C[pc + 1]] >= S[base + C[pc + 2]])
                                        pc = pc + 12
                                    elseif op == 81 then
                                        top = top + 1
                                        S[top] = (S[base + C[pc + 1]] >= K[C[pc + 2]])
                                        pc = pc + 12
                                    elseif op == 82 then
                                        S[top] = (S[top] == K[C[pc + 1]])
                                        pc = pc + 8
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    end
                else
                    if op < 111 then
                        if op < 90 then
                            if op < 86 then
                                if op == 83 then
                                    S[top] = (S[top] ~= K[C[pc + 1]])
                                    pc = pc + 8
                                elseif op == 84 then
                                    S[top] = (S[top] < K[C[pc + 1]])
                                    pc = pc + 8
                                elseif op == 85 then
                                    S[top] = (S[top] <= K[C[pc + 1]])
                                    pc = pc + 8
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 86 then
                                    S[top] = (S[top] > K[C[pc + 1]])
                                    pc = pc + 8
                                elseif op == 87 then
                                    S[top] = (S[top] >= K[C[pc + 1]])
                                    pc = pc + 8
                                elseif op == 88 then
                                    local t = S[base + C[pc + 1]]
                                    local k = S[base + C[pc + 2]]
                                    top = top + 1
                                    S[top] = t[k]
                                    pc = pc + 12
                                elseif op == 89 then
                                    local t = S[base + C[pc + 1]]
                                    top = top + 1
                                    S[top] = t[K[C[pc + 2]]]
                                    pc = pc + 12
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 93 then
                                if op == 90 then
                                    local t = S[base + C[pc + 1]]
                                    top = top + 1
                                    S[top] = t[K[C[pc + 2]]]
                                    pc = pc + 8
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
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 102 then
                                    if op == 93 then
                                        local t = S[base + C[pc + 1]]
                                        t[K[C[pc + 2]]] = S[base + C[pc + 3]]
                                        pc = pc + 16
                                    elseif op == 94 then
                                        local t = S[base + C[pc + 1]]
                                        t[K[C[pc + 2]]] = K[C[pc + 3]]
                                        pc = pc + 16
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
                                    elseif op == 96 then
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
                                    elseif op == 97 then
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
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 102 then
                                        if not S[base + C[pc + 1]] then
                                            pc = C[pc + 2]
                                        else
                                            pc = pc + 8
                                        end
                                    elseif op == 103 then
                                        if S[base + C[pc + 1]] == nil then
                                            pc = C[pc + 2]
                                        else
                                            pc = pc + (C[pc + 3] > 0 and C[pc + 3] or 8)
                                        end
                                    elseif op == 110 then
                                        local r = base + C[pc + 1]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 2]] = idx
                                            pc = C[pc + 3]
                                        else
                                            pc = pc + 4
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
                                    elseif op == 106 then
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
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    else
                        if op < 119 then
                            if op < 114 then
                                if op == 111 then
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
                                elseif op == 112 then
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
                                        S[a] = S[a] + S[b2]
                                        local nxt = b + 16
                                        if nxt ~= pc then pc = nxt end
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
                                        S[r] = idx
                                        S[base + C[pc + 2]] = idx
                                        local b = C[pc + 3]
                                        trace[1] = b
                                        local a = base + C[b + 1]
                                        S[a] = S[a] + K[C[b + 2]]
                                        local nxt = b + 16
                                        if nxt ~= pc then pc = nxt end
                                    else
                                        pc = pc + 4
                                    end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 116 then
                                    if op == 114 then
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
                                            local t = S[base + C[b + 2]]
                                            local k = S[base + C[b + 3]]
                                            S[a] = S[a] + t[k]
                                            local nxt = b + 24
                                            if nxt ~= pc then pc = nxt end
                                        else
                                            pc = pc + 4
                                        end
                                    elseif op == 115 then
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
                                            t[k] = S[base + C[b + 3]]
                                            local nxt = b + 24
                                            if nxt ~= pc then pc = nxt end
                                        else
                                            pc = pc + 4
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 116 then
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
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        else
                            if op < 135 then
                                if op == 119 then
                                    local v = S[base + C[pc + 1]] % K[C[pc + 2]]
                                    if v == K[C[pc + 3]] then
                                        pc = pc + 24
                                    else
                                        pc = C[pc + 14]
                                    end
                                elseif op == 132 then
                                    local r = base + C[pc + 1]
                                    local f = S[r]
                                    if f == ipairs_iter then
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
                                    elseif f == next then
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
                                    elseif f == next then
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
                                elseif op == 134 then
                                    S[base + C[pc + 1]] = {}
                                    pc = pc + 8
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 137 then
                                    if op == 135 then
                                        local t = S[base + C[pc + 1]]
                                        t[C[pc + 2]] = S[base + C[pc + 3]]
                                        pc = pc + 12
                                    elseif op == 136 then
                                        local t = S[base + C[pc + 1]]
                                        t[C[pc + 2]] = K[C[pc + 3]]
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 137 then
                                        local t = S[base + C[pc + 1]]
                                        t[C[pc + 2]] = S[base + C[pc + 3]] + K[C[pc + 9]]
                                        pc = pc + 20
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
                                    elseif op == 139 then
                                        local t = { [K[C[pc + 1]]] = K[C[pc + 2]] }
                                        if C[pc + 3] > 0 then
                                            S[base + C[pc + 3]] = t
                                            pc = pc + 24
                                        else
                                            top = top + 1
                                            S[top] = t
                                            pc = pc + 20
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    end
                end
            else
                if op < 171 then
                    if op < 155 then
                        if op < 147 then
                            if op < 143 then
                                if op == 140 then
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
                                elseif op == 142 then
                                    local v = S[base + C[pc + 1]] % S[base + C[pc + 2]]
                                    if v == K[C[pc + 3]] then
                                        pc = pc + 24
                                    else
                                        pc = C[pc + 14]
                                    end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 143 then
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
                                                if limits.maxCallDepth and fi >= limits.maxCallDepth then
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
                                elseif op == 144 then
                                    S[base + C[pc + 1]] = (C[pc + 2] == 1)
                                    pc = pc + 8
                                elseif op == 145 then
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
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 150 then
                                if op == 147 then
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
                                elseif op == 148 then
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
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 152 then
                                    if op == 150 then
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
                                    elseif op == 151 then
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
                                        if not v then
                                            pc = C[pc + 3]
                                        else
                                            pc = pc + 16
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 152 then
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
                                        if not v then
                                            pc = C[pc + 3]
                                        else
                                            pc = pc + 16
                                        end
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
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    else
                        if op < 162 then
                            if op < 158 then
                                if op == 155 then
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
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 158 then
                                    local a = base + C[pc + 1]
                                    local b = base + C[pc + 2]
                                    S[a] = (S[a] + S[b]) % K[C[pc + 3]]
                                    pc = pc + 24
                                elseif op == 159 then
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
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 166 then
                                if op == 162 then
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
                                elseif op == 164 then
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
                                elseif op == 165 then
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
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 168 then
                                    if op == 166 then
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
                                    elseif op == 167 then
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
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 168 then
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
                                        local a = S[base + C[pc + 1]]
                                        local b = S[base + C[pc + 2]]
                                        if cmp_lt(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                    elseif op == 170 then
                                        local a = S[base + C[pc + 1]]
                                        local b = S[base + C[pc + 2]]
                                        if cmp_le(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    end
                else
                    if op < 189 then
                        if op < 178 then
                            if op < 174 then
                                if op == 171 then
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    if cmp_gt(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 172 then
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    if cmp_ge(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 173 then
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    if a == b then pc = C[pc + 3] else pc = pc + 4 end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op == 174 then
                                    local a = S[base + C[pc + 1]]
                                    local b = S[base + C[pc + 2]]
                                    if a ~= b then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 175 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if cmp_lt(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 176 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if cmp_le(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 177 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if cmp_gt(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                else
                                    error("bad fused bytecode", 0)
                                end
                            end
                        else
                            if op < 182 then
                                if op == 178 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if cmp_ge(a, b) then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 179 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if a == b then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 180 then
                                    local a = S[base + C[pc + 1]]
                                    local b = K[C[pc + 2]]
                                    if a ~= b then pc = C[pc + 3] else pc = pc + 4 end
                                elseif op == 181 then
                                    local u = C[pc + 1]
                                    local f = U[u + 4].v
                                    local a = S[base + C[pc + 2]]
                                    local b = S[base + C[pc + 3]]
                                    local nres = C[pc + 4]
                                    local fci = closure_info[f]
                                    if fci and not fci[1].isvararg and
                                       (not limits.maxCallDepth or fi < limits.maxCallDepth) then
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
                                        frame.callname = p.callnames and p.callnames[pc]
                                        frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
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
                                    elseif not fci and not special_native[f] and type(f) == "function" then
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
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 184 then
                                    if op == 182 then
                                        local u = C[pc + 1]
                                        local f = U[u + 4].v
                                        local a = S[base + C[pc + 2]]
                                        local nres = C[pc + 4]
                                        local fci = closure_info[f]
                                        if fci and not fci[1].isvararg and
                                           (not limits.maxCallDepth or fi < limits.maxCallDepth) then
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
                                            frame.callname = p.callnames and p.callnames[pc]
                                            frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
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
                                        elseif not fci and not special_native[f] and type(f) == "function" then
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
                                    elseif op == 183 then
                                        local f = S[base + C[pc + 1]]
                                        local a = S[base + C[pc + 2]]
                                        local b = S[base + C[pc + 3]]
                                        local nres = C[pc + 4]
                                        local fci = closure_info[f]
                                        if fci and not fci[1].isvararg and
                                           (not limits.maxCallDepth or fi < limits.maxCallDepth) then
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
                                            frame.callname = p.callnames and p.callnames[pc]
                                            frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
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
                                        elseif not fci and not special_native[f] and type(f) == "function" then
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
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 184 then
                                        local f = S[base + C[pc + 1]]
                                        local a = S[base + C[pc + 2]]
                                        local nres = C[pc + 4]
                                        local fci = closure_info[f]
                                        if fci and not fci[1].isvararg and
                                           (not limits.maxCallDepth or fi < limits.maxCallDepth) then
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
                                            frame.callname = p.callnames and p.callnames[pc]
                                            frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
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
                                        elseif not fci and not special_native[f] and type(f) == "function" then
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
                                    elseif op == 185 then
                                        local v = S[base + C[pc + 2]]
                                        S[base + C[pc + 1]] = {
                                            v,
                                            v + K[C[pc + 3]],
                                            v + K[C[pc + 4]],
                                        }
                                        pc = pc + 60
                                    elseif op == 186 then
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
                                    elseif op == 187 then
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
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        end
                    else
                        if op < 200 then
                            if op < 194 then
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
                                        active_trace = nil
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
                                elseif op == 191 then
                                    local g = e[K[C[pc + 1]]]
                                    top = top + 1
                                    S[top] = g[K[C[pc + 2]]]
                                    pc = pc + 8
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
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 196 then
                                    if op == 194 then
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
                                    elseif op == 195 then
                                        local r = base + C[pc + 1]
                                        local step = S[r + 2]
                                        local limit = S[r + 1]
                                        local idx = S[r] + step
                                        if (step > 0 and idx <= limit) or
                                           (step < 0 and idx >= limit) then
                                            S[r] = idx
                                            S[base + C[pc + 2]] = idx
                                            local body = C[pc + 3]
                                            local t = S[base + C[body + 1]]
                                            t[idx] = C[body + 17] == 1
                                            -- The body is fused into this instruction: stay here so
                                            -- the next dispatch performs the next iteration.
                                        else
                                            pc = pc + 4
                                        end
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op == 196 then
                                        local dest = base + C[pc + 1]
                                        local b = S[base + C[pc + 3]]
                                        local c = S[base + C[pc + 4]]
                                        local d = S[base + C[pc + 5]]
                                        S[dest] = K[C[pc + 2]] * b * c + d
                                        pc = pc + 32
                                    elseif op == 197 then
                                        local r = base + C[pc + 1]
                                        local n = C[pc + 2]
                                        for i = r, r + n - 1 do
                                            S[i] = nil
                                        end
                                        pc = pc + 4
                                    elseif op == 198 then
                                        local t = S[base + C[pc + 1]]
                                        local k = S[base + C[pc + 2]] + K[C[pc + 3]]
                                        top = top + 1
                                        S[top] = t[k]
                                        pc = pc + 20
                                    elseif op == 199 then
                                        local a = S[top]
                                        local b = S[top - 1]
                                        local c = S[top - 2]
                                        S[top] = nil
                                        S[top - 1] = nil
                                        S[top - 2] = nil
                                        S[base + C[pc + 1]] = c + (b * a)
                                        top = top - 3
                                        pc = pc + 12
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                end
                            end
                        else
                            if op < 204 then
                                if op == 200 then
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
                                elseif op == 201 then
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
                                elseif op == 203 then
                                    local t = S[base + C[pc + 1]]
                                    local k1 = S[base + C[pc + 2]]
                                    local k2 = S[base + C[pc + 3]]
                                    top = top + 1
                                    S[top] = t[k1][k2]
                                    pc = pc + 20
                                else
                                    error("bad fused bytecode", 0)
                                end
                            else
                                if op < 206 then
                                    if op == 204 then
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
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                else
                                    if op < 216 then
                                    if op == 206 then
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
                                    elseif op == 207 then
                                        S[top] = K[C[pc + 1]] / S[top]
                                        pc = pc + 4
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
                                    elseif op == 209 then
                                        local a = base + C[pc + 1]
                                        local b = base + C[pc + 2]
                                        S[a] = (S[a] + S[b] * K[C[pc + 4]]) % K[C[pc + 3]]
                                        pc = pc + 32
                                    elseif op == 210 then
                                        local d = base + C[pc + 1]
                                        local s = base + C[pc + 2]
                                        local v = S[s]
                                        S[d] = v * v + K[C[pc + 3]]
                                        pc = pc + 24
                                    elseif op == 211 then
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
                                    elseif op == 215 then
                                        local t = S[base + C[pc + 1]]
                                        local idx = C[pc + 2]
                                        t[idx] = K[C[pc + 3]]
                                        t[idx + 1] = K[C[pc + 4]]
                                        t[idx + 2] = K[C[pc + 5]]
                                        pc = pc + 36
                                    else
                                        error("bad fused bytecode", 0)
                                    end
                                elseif op < 221 then
                                    if op < 219 then
                                        if op == 216 then
                                            S[base + C[pc + 1]] = {
                                                K[C[pc + 2]], K[C[pc + 3]], K[C[pc + 4]],
                                            }
                                            pc = pc + 44
                                        elseif op == 217 then
                                            local d = base + C[pc + 1]
                                            local t = S[base + C[pc + 2]]
                                            local idx = S[base + C[pc + 3]]
                                            S[d] = S[d] + t[K[C[pc + 4]] .. idx]
                                            pc = pc + 32
                                        elseif op == 218 then
                                            local t = S[base + C[pc + 1]]
                                            local v = S[base + C[pc + 2]]
                                            local idx = S[base + C[pc + 3]]
                                            t[K[C[pc + 4]] .. idx] = v
                                            pc = pc + 32
                                        else
                                            error("bad fused bytecode", 0)
                                        end
                                    else
                                        if op == 219 then
                                            local d1 = base + C[pc + 1]
                                            local d2 = base + C[pc + 2]
                                            local s1 = base + C[pc + 3]
                                            local s2 = base + C[pc + 4]
                                            local v1 = S[s1]
                                            local v2 = S[s2]
                                            S[d1] = v1 * v1
                                            S[d2] = v2 * v2
                                            pc = pc + 32
                                        elseif op == 220 then
                                            local td = C[pc + 1]
                                            local t
                                            if td > 0 then t = S[base + td] else t = U[-td + 4].v end
                                            local kd = C[pc + 2]
                                            local k = S[base + kd]
                                            local vd = C[pc + 3]
                                            local v = (vd > 0) and S[base + vd] or K[-vd]
                                            local x = t[k]
                                            local kind = C[pc + 4]
                                            local res
                                            if kind == 23 then res = x == v
                                            elseif kind == 24 then res = x ~= v
                                            elseif kind == 25 then res = cmp_lt(x, v)
                                            elseif kind == 26 then res = cmp_le(x, v)
                                            elseif kind == 27 then res = cmp_gt(x, v)
                                            else res = cmp_ge(x, v) end
                                            if res then
                                                local step = K[C[pc + 6]]
                                                if C[pc + 7] == 13 then
                                                    S[base + kd] = k + step
                                                else
                                                    S[base + kd] = k - step
                                                end
                                            else
                                                pc = C[pc + 5]
                                            end
                                        else
                                            error("bad fused bytecode", 0)
                                        end
                                    end
                                else
                                    if op < 224 then
                                        if op == 221 then
                                            -- `v`/`b` name the first assignment's
                                            -- operands, `x`/`y` the second one, so
                                            -- runtime errors keep the right guest
                                            -- name (see format_runtime_error).
                                            local a1 = base + C[pc + 1]
                                            local v = S[a1]
                                            local b = K[C[pc + 2]]
                                            S[a1] = v + b
                                            local a2 = base + C[pc + 3]
                                            local x = S[a2]
                                            local y = S[base + C[pc + 4]]
                                            S[a2] = x + y
                                            pc = pc + 32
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
                                        elseif op == 223 then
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
                                        else
                                            error("bad fused bytecode", 0)
                                        end
                                    else
                                        if op < 226 then
                                            if op == 224 then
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
                                            else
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
                                            end
                                        elseif op < 230 then
                                            if op == 226 then
                                                local t = S[base + C[pc + 1]]
                                                local k = S[base + C[pc + 2]]
                                                top = top + 1
                                                S[top] = t[k][K[C[pc + 3]]]
                                                pc = pc + 16
                                            elseif op == 227 then
                                                local d = base + C[pc + 1]
                                                local t = S[base + C[pc + 2]]
                                                local k = S[base + C[pc + 3]]
                                                S[d] = S[d] + t[k][K[C[pc + 4]]]
                                                pc = pc + 28
                                            elseif op == 228 then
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
                                            else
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
                                            end
                                        else
                                            if op == 230 then
                                                if S[base + C[pc + 1]] ~= nil then
                                                    pc = C[pc + 2]
                                                else
                                                    pc = pc + (C[pc + 3] > 0 and C[pc + 3] or 8)
                                                end
                                            elseif op == 231 then
                                                local f = e[K[C[pc + 1]]]
                                                local a = S[base + C[pc + 2]]
                                                local nres = C[pc + 4]
                                                local fci = closure_info[f]
                                                if fci and not fci[1].isvararg and
                                                   (not limits.maxCallDepth or fi < limits.maxCallDepth) then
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
                                                    frame.callname = p.callnames and p.callnames[pc]
                                                    frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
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
                                                elseif not fci and not special_native[f] and type(f) == "function" then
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
                                            elseif op == 232 then
                                                local f = e[K[C[pc + 1]]]
                                                local a = S[base + C[pc + 2]]
                                                local b = S[base + C[pc + 3]]
                                                local nres = C[pc + 4]
                                                local fci = closure_info[f]
                                                if fci and not fci[1].isvararg and
                                                   (not limits.maxCallDepth or fi < limits.maxCallDepth) then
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
                                                    frame.callname = p.callnames and p.callnames[pc]
                                                    frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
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
                                                elseif not fci and not special_native[f] and type(f) == "function" then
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
                                                if fci and not fci[1].isvararg and
                                                   (not limits.maxCallDepth or fi < limits.maxCallDepth) then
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
                                                    frame.callname = p.callnames and p.callnames[pc]
                                                    frame.callwhat = p.callnamewhat and p.callnamewhat[pc]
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
                                                elseif not fci and not special_native[f] and type(f) == "function" then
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
                                            elseif op == 234 then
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
                                                if limits.maxArgs and limits.maxArgs < 3 then
                                                    error("too many arguments", 0)
                                                end
                                                if fci and not fci[1].isvararg and
                                                   (not limits.maxCallDepth or fi < limits.maxCallDepth) then
                                                    local cp = fci[1]
                                                    local cmax = cp.maxreg
                                                    S[base + 1] = a1
                                                    if cmax >= 2 then S[base + 2] = a2 end
                                                    if cmax >= 3 then S[base + 3] = a3 end
                                                    for j = 4, cmax do S[base + j] = nil end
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
                                                    cur.callname = p.callnames and p.callnames[pc]
                                                    cur.callwhat = p.callnamewhat and p.callnamewhat[pc]
                                                    p = cp
                                                    C = cp.code
                                                    K = cp.consts
                                                    U = fci
                                                    e = cenv
                                                    maxreg = cmax
                                                    top = base + cmax
                                                    pc = cp.entry or 1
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
                                                local x = t1[i][k1]
                                                local y = t2[k2][j]
                                                S[acc] = accv + x * y
                                                local r = base + C[pc + 8]
                                                local step = S[r + 2]
                                                local limit = S[r + 1]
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
                                            elseif op == 240 then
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
                                            elseif op == 243 then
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
                                            else
                                                error("bad fused bytecode", 0)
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
            if op < 26 then
                if op < 13 then
                    if op < 6 then
                        if op < 3 then
                            if op == 1 then
                            local k = K[C[pc + 1]]
                            top = top + 1
                            S[top] = k
                            pc = pc + 4
                            elseif op == 2 then
                            top = top + 1
                            S[top] = (C[pc + 1] == 1)
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 3 then
                            local n = C[pc + 1]
                            for i = 1, n do
                                top = top + 1
                                S[top] = nil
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
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    else
                        if op < 9 then
                            if op == 6 then
                            local cell = S[base + C[pc + 1]]
                            top = top + 1
                            S[top] = cell.v
                            pc = pc + 4
                            elseif op == 7 then
                            local cell = S[base + C[pc + 1]]
                            cell.v = S[top]
                            S[top] = nil
                            top = top - 1
                            pc = pc + 4
                            elseif op == 8 then
                            local i = base + C[pc + 1]
                            S[i] = { v = S[i] }
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 9 then
                            top = top + 1
                            S[top] = U[C[pc + 1] + 4].v
                            pc = pc + 4
                            elseif op == 10 then
                            U[C[pc + 1] + 4].v = S[top]
                            S[top] = nil
                            top = top - 1
                            pc = pc + 4
                            elseif op == 11 then
                            top = top + 1
                            S[top] = e[K[C[pc + 1]]]
                            pc = pc + 4
                            elseif op == 12 then
                            e[K[C[pc + 1]]] = S[top]
                            S[top] = nil
                            top = top - 1
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    end
                else
                    if op < 19 then
                        if op < 15 then
                            if op == 13 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a + b
                            pc = pc + 4
                            elseif op == 14 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a - b
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 15 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a * b
                            pc = pc + 4
                            elseif op == 16 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a / b
                            pc = pc + 4
                            elseif op == 17 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a % b
                            pc = pc + 4
                            elseif op == 18 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a ^ b
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    else
                        if op < 22 then
                            if op == 19 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = a .. b
                            pc = pc + 4
                            elseif op == 20 then
                            S[top] = -S[top]
                            pc = pc + 4
                            elseif op == 21 then
                            S[top] = not S[top]
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 22 then
                            S[top] = #S[top]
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
                                error("bad bytecode", 0)
                            end
                        end
                    end
                end
            else
                if op < 38 then
                    if op < 31 then
                        if op < 28 then
                            if op == 26 then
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
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 28 then
                            local b = S[top]
                            local a = S[top - 1]
                            S[top] = nil
                            top = top - 1
                            S[top] = compare_op(op, a, b)
                            pc = pc + 4
                            elseif op == 29 then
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
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    else
                        if op < 34 then
                            if op == 31 then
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
                            local cname = p.callnames and p.callnames[pc]
                            local cwhat = p.callnamewhat and p.callnamewhat[pc]

                            if limits.maxArgs and nargs > limits.maxArgs then
                                error("too many arguments", 0)
                            end
                            if limits.maxStack and top > limits.maxStack then
                                error("stack limit exceeded", 0)
                            end

                            if fci then
                                if not tail and limits.maxCallDepth and
                                   fi >= limits.maxCallDepth then
                                    error("stack overflow", 0)
                                end
                                local cp = fci[1]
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
                                    for j = 1, np do
                                        if j <= nargs then
                                            S[fpos + j - 1] = S[fpos + j]
                                        else
                                            S[fpos + j - 1] = nil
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
                                    cur.callname = cname
                                    cur.callwhat = cwhat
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
                                    frame.callname = cname
                                    frame.callwhat = cwhat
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
                                        if limits.maxReturns and rs.n > limits.maxReturns then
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
                                                if limits.maxReturns and want > limits.maxReturns then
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
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op == 34 then
                            local n = C[pc + 1]
                            local exprbase = base + maxreg + 1
                            local nret
                            if n < 0 then
                                nret = top - (exprbase - 1)
                            else
                                nret = n
                            end
                            if limits.maxReturns and nret > limits.maxReturns then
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
                                finished.callname = nil
                                finished.callwhat = nil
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
                            elseif op == 35 then
                            local nres = C[pc + 1]
                            local n = va and va.n or 0
                            local varargCount = nres < 0 and n or nres
                            if limits.maxReturns and varargCount > limits.maxReturns then
                                error("too many return values", 0)
                            end
                            if limits.maxStack and top + varargCount > limits.maxStack then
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
                            elseif op == 37 then
                            local t = S[top]
                            S[top] = t[K[C[pc + 1]]]
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
                            end
                        end
                    end
                else
                    if op < 44 then
                        if op < 40 then
                            if op == 38 then
                            local key = S[top]
                            S[top] = nil
                            top = top - 1
                            local t = S[top]
                            S[top] = t[key]
                            pc = pc + 4
                            elseif op == 39 then
                            local val = S[top]
                            S[top] = nil
                            top = top - 1
                            local t = S[base + C[pc + 1]]
                            t[K[C[pc + 2]]] = val
                            pc = pc + 4
                            else
                                error("bad bytecode", 0)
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
                                error("bad bytecode", 0)
                            end
                        end
                    else
                        if op < 47 then
                            if op == 44 then
                            S[base + C[pc + 1]] = top - C[pc + 2]
                            pc = pc + 4
                            elseif op == 45 then
                            local n = C[pc + 1]
                            for j = 1, n do
                                S[top] = nil
                                top = top - 1
                            end
                            pc = pc + 4
                            elseif op == 46 then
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
                                pc = pc + 4
                            end
                            else
                                error("bad bytecode", 0)
                            end
                        else
                            if op < 49 then
                                if op == 47 then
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
                                elseif op == 48 then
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
                                else
                                    error("bad bytecode", 0)
                                end
                            else
                                if op == 49 then
                                S[base + C[pc + 1]] = S[top - C[pc + 2]]
                                pc = pc + 4
                                elseif op == 50 then
                                -- `NOP` placeholders survive in functions with a
                                -- generic `for` (the TFOR peephole matches them)
                                -- and they cluster where several locals are
                                -- declared. Walk a whole run in one dispatch.
                                repeat pc = pc + 4 until C[pc] ~= 50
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
                                    error("bad bytecode", 0)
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

