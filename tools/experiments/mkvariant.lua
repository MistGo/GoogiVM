-- Build throwaway VM / compiler variants for A/B measurement.
--   luajit tools/experiments/mkvariant.lua
-- Writes $TEMP/opencode/vm_<names>.lua. Not part of the shipped product.

local src_path = "custom_loadstring_full.lua"
local f = assert(io.open(src_path, "rb"))
local src = f:read("*a"); f:close()

local BUDGET_BLOCK =
    "        if instructionBudget then\n" ..
    "            instructionBudget = instructionBudget - 1\n" ..
    "            if instructionBudget == 0 then\n" ..
    "                error(\"instruction limit exceeded\", 0)\n" ..
    "            end\n" ..
    "        end\n"

local PATCHES = {
    -- Remove the per-dispatch trace store (ceiling only; errors lose lines).
    notrace = { { "        trace[1] = pc\n", "" } },

    -- Remove the per-dispatch budget check entirely (ceiling only).
    nobudget = { { BUDGET_BLOCK, "" } },

    -- Keep the check but make it a single local-boolean test in the hot path.
    budgetbranch = {
        { BUDGET_BLOCK,
          "        if exactBudget then\n" ..
          "            instructionBudget = instructionBudget - 1\n" ..
          "            if instructionBudget == 0 then\n" ..
          "                error(\"instruction limit exceeded\", 0)\n" ..
          "            end\n" ..
          "        end\n" },
        { "    local instructionBudget = maxInstructions\n",
          "    local instructionBudget = maxInstructions\n" ..
          "    local exactBudget = false\n" },
    },

    -- Unconditional decrement, no branch (check deferred to jumps/calls).
    budgetsub = {
        { BUDGET_BLOCK, "        instructionBudget = instructionBudget - 1\n" },
        { "    local instructionBudget = maxInstructions\n" ..
          "    if instructionBudget == math.huge then instructionBudget = nil end\n",
          "    local instructionBudget = maxInstructions or math.huge\n" },
    },

    -- Drop only the nil test: the budget is always a number (math.huge when
    -- unlimited), so the decrement and the check stay exact.
    budgetnil = {
        { BUDGET_BLOCK,
          "        instructionBudget = instructionBudget - 1\n" ..
          "        if instructionBudget == 0 then\n" ..
          "            error(\"instruction limit exceeded\", 0)\n" ..
          "        end\n" },
        { "    local instructionBudget = maxInstructions\n" ..
          "    if instructionBudget == math.huge then instructionBudget = nil end\n",
          "    local instructionBudget = maxInstructions or math.huge\n" },
    },

    -- Always compile without the peephole (ablation baseline).
    nofuse_default = {
        { "    local no_fuse = (opts and opts.noFuse == true)\n",
          "    local no_fuse = true\n" },
    },

    -- Budget on back edges: no per-dispatch subtract/compare.
    budgetback = {
        { "        if instructionBudget then\n" ..
          "            instructionBudget = instructionBudget - 1\n" ..
          "            if instructionBudget == 0 then\n" ..
          "                error(\"instruction limit exceeded\", 0)\n" ..
          "            end\n" ..
          "        end\n",
          "        if instructionBudget then\n" ..
          "            if p ~= last_p then\n" ..
          "                last_p = p\n" ..
          "                last_pc = pc\n" ..
          "            elseif pc < last_pc then\n" ..
          "                instructionBudget = instructionBudget -\n" ..
          "                    ((last_pc - pc) / 4 + 1)\n" ..
          "                if instructionBudget <= 0 then\n" ..
          "                    error(\"instruction limit exceeded\", 0)\n" ..
          "                end\n" ..
          "                last_pc = pc\n" ..
          "            else\n" ..
          "                last_pc = pc\n" ..
          "            end\n" ..
          "        end\n" },
        { "    local pc = p.entry or 1\n",
          "    local pc = p.entry or 1\n" ..
          "    local last_pc, last_p = 0, nil\n" },
    },

    -- `local x` without an initializer: clear the slot once, not per name.
    localinit = {
        { "            local has_init = accept(\"=\")\n" ..
          "            if has_init then\n" ..
          "                compile_exprlist_assign(n)\n" ..
          "            else\n" ..
          "                emit_loadnil(n)\n" ..
          "            end\n" ..
          "\n" ..
          "            local descs = {}\n" ..
          "            for i = 1, n do\n" ..
          "                descs[i] = new_local(names[i])\n" ..
          "            end\n" ..
          "            for i = n, 1, -1 do\n" ..
          "                emit(SETLOCAL, descs[i].slot, 0, 0)\n" ..
          "            end\n",
          "            local has_init = accept(\"=\")\n" ..
          "            if has_init then\n" ..
          "                compile_exprlist_assign(n)\n" ..
          "            end\n" ..
          "\n" ..
          "            local descs = {}\n" ..
          "            for i = 1, n do\n" ..
          "                descs[i] = new_local(names[i])\n" ..
          "            end\n" ..
          "            if has_init then\n" ..
          "                for i = n, 1, -1 do\n" ..
          "                    emit(SETLOCAL, descs[i].slot, 0, 0)\n" ..
          "                end\n" ..
          "            else\n" ..
          "                emit(FOP.CLEARREG, descs[1].slot, n, 0)\n" ..
          "            end\n" },
    },

    -- Ceiling only: drop the callee-window clear on entry and on return.
    noclear = {
        { "            for j = np + 1, cmax do\n" ..
          "                S[fpos + j - 1] = nil\n" ..
          "            end\n", "" },
    },
    noretclear = {
        { "        local clear_to = base + maxreg\n" ..
          "        for j = top + 1, clear_to do\n" ..
          "            S[j] = nil\n" ..
          "        end\n", "" },
    },
}

local out_dir = (os.getenv("TEMP") or ".") .. "/opencode"
os.execute('mkdir "' .. out_dir:gsub("/", "\\") .. '" 2>nul')

local function replace_once(s, old, new)
    local a, b = s:find(old, 1, true)
    assert(a, "patch not found: " .. old:sub(1, 40))
    assert(not s:find(old, b + 1, true), "patch matched more than once")
    return s:sub(1, a - 1) .. new .. s:sub(b + 1)
end

local function build(names)
    local s = src
    for _, name in ipairs(names) do
        local parts = assert(PATCHES[name], "unknown patch " .. name)
        for _, p in ipairs(parts) do
            s = replace_once(s, p[1], p[2])
        end
    end
    local path = out_dir .. "/vm_" .. table.concat(names, "_") .. ".lua"
    local g = assert(io.open(path, "wb")); g:write(s); g:close()
    print("wrote " .. path)
    return path
end

for _, spec in ipairs({ { "notrace" }, { "nobudget" }, { "budgetbranch" },
                        { "notrace", "nobudget" }, { "localinit" }, { "noclear", "noretclear" }, { "budgetbranch", "notrace" }, { "budgetsub" }, { "budgetnil" }, { "nofuse_default" }, { "budgetback" } }) do
    build(spec)
end
