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

local function append_trace(out, trace)
    local frames = trace.frames
    local fi = trace.fi
    if not frames or not fi then
        return out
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

    out = out .. "\nstack traceback:"

    -- `error` is a native function, so the native LuaJIT shape starts with
    -- a C frame.  Other runtime errors start at the innermost Lua frame.
    if last_native_fn == error then
        out = out .. "\n\t[C]: in function 'error'"
    end

    for i = fi, 1, -1 do
        local fr = frames[i]
        if fr then
            local fl
            if i == fi and trace[1] then
                fl = fr.p.lines and fr.p.lines[trace[1]]
            end
            fl = fl or frame_line(fr)
            if fl then
                local fp = fr.p
                local src = fp.displayName or fp.sourceName or "<string>"
                local site
                if i == fi and trace[1] then
                    site = inline_site(fp, trace[1])
                end
                if site then
                    local inline_name = site.name
                    if inline_name then
                        out = out .. "\n\t" .. src .. ":" .. fl ..
                            ": in function '" .. inline_name .. "'"
                    else
                        out = out .. "\n\t" .. src .. ":" .. fl ..
                            ": in function <" .. src .. ":" .. fl .. ">"
                    end
                    fl = site.call_line or fl
                end
                local label
                if i == 1 then
                    label = "in main chunk"
                elseif fp.name then
                    label = "in function '" .. fp.name .. "'"
                else
                    label = "in function <" .. src .. ":" .. fl .. ">"
                end
                out = out .. "\n\t" .. src .. ":" .. fl .. ": " .. label
            end
        end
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

local function sandbox_error(err, trace, with_trace)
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
