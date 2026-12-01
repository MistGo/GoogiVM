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
        return {
            what = (p.linedefined == 0) and "main" or "Lua",
            source = p.sourceName,
            short_src = p.shortSrc or p.sourceName,
            linedefined = p.linedefined or 0,
            lastlinedefined = p.lastlinedefined or 0,
            currentline = curline or -1,
            nups = p.updesc and #p.updesc or 0,
            func = fr.cl,
            name = fr.callname or p.name,
            namewhat = fr.callwhat or p.namewhat or "",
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
    current_env = current_env,
    guest_info = guest_info,
    prototype = guest_prototype,
    dump = guest_dump,
    undump = guest_undump,
    getupvalue = guest_getupvalue,
    setupvalue = guest_setupvalue,
    traceback = guest_traceback,
}

return custom_loadstring, vm_api
