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
            active_trace = prev_active
        else
            last_native_fn = target
            rs = pack(pcall(target, unpack(S, fpos + 2, top)))
        end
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

local function make_closure(proto, upvals, fenv, set_native_env)
    local info
    local function closure(...)
        if info[4] then
            return run_closure(closure, nil, ...)
        end
        local trace = {}
        local prev_active = active_trace
        local result = pack(pcall(run_closure, closure, trace, ...))
        active_trace = prev_active
        if result[1] then
            return unpack(result, 2, result.n)
        end
        error(sandbox_error(result[2], trace, true), 0)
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

