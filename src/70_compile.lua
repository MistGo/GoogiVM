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
