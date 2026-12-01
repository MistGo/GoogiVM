-- One-off: cut custom_loadstring_full.lua into src/ parts at the boundaries
-- listed below. Every part keeps the exact bytes it had, so tools/build.lua
-- must reproduce the original file byte for byte.
--
-- Run from the repository root: luajit tools/split.lua

local SOURCE = "custom_loadstring_full.lua"
local DIR = "src"

local PARTS = {
    { "00_header",      1,    44 },
    { "10_prelude",    45,   106 },
    { "20_opcodes",   107,   358 },
    { "30_compare",   359,   441 },
    { "40_errors",    442,   734 },
    { "50_calls",     735,  1001 },
    { "60_vm",       1002,  5090 },
    { "70_compile",  5091,  5160 },
    { "71_lexer",    5161,  5518 },
    { "72_advance",  5519,  5605 },
    { "73_emit",     5606,  5982 },
    { "74_optimizer",5983,  8591 },
    { "75_expr",     8592,  9117 },
    { "76_targets",  9118,  9477 },
    { "77_stmt",     9478, 10194 },
    { "80_vmapi",   10195, 1000000 },
}

local f = assert(io.open(SOURCE, "rb"))
local text = f:read("*a"); f:close()

-- Split into lines, keeping every byte (including \r and \n).
local starts = { 1 }
for i = 1, #text do
    if text:sub(i, i) == "\n" then starts[#starts + 1] = i + 1 end
end
starts[#starts + 1] = #text + 1
local line_count = #starts - 1
print("source lines:", line_count)

local function slice(from_line, to_line)
    local a = starts[from_line]
    local b = (to_line >= line_count) and (#text + 1) or starts[to_line + 1]
    return text:sub(a, b - 1)
end

os.execute('mkdir "' .. DIR .. '" 2>nul')

local manifest = {}
for _, p in ipairs(PARTS) do
    local name, from, to = p[1], p[2], p[3]
    if to > line_count then to = line_count end
    local body = slice(from, to)
    local out = assert(io.open(DIR .. "/" .. name .. ".lua", "wb"))
    out:write(body); out:close()
    manifest[#manifest + 1] = name
    print(string.format("%-12s lines %6d..%6d  bytes %d", name, from, to, #body))
end

local m = assert(io.open(DIR .. "/manifest.txt", "wb"))
m:write(table.concat(manifest, "\n") .. "\n"); m:close()
print("wrote " .. DIR .. "/manifest.txt (" .. #manifest .. " parts)")
