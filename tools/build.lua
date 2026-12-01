-- Assemble custom_loadstring_full.lua from src/ parts (src/manifest.txt).
--
--   luajit tools/build.lua           rebuild the single-file bundle
--   luajit tools/build.lua --check   fail if the bundle is out of date
--
-- The bundle is what ships: the mod copies one file, the tests load one file,
-- and the public API is unchanged. Parts are concatenated with no separators,
-- so the rebuild is byte-identical to the source they were cut from.

local BUNDLE = "custom_loadstring_full.lua"
local DIR = "src"

local check = (arg and arg[1] == "--check")

local function read(path)
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a"); f:close()
    return s
end

local names = {}
for line in read(DIR .. "/manifest.txt"):gmatch("[^\r\n]+") do
    if line ~= "" then names[#names + 1] = line end
end
assert(#names > 0, "src/manifest.txt is empty")

local pieces = {}
for _, name in ipairs(names) do
    pieces[#pieces + 1] = read(DIR .. "/" .. name .. ".lua")
end
local built = table.concat(pieces)

if check then
    local current = read(BUNDLE)
    if current ~= built then
        io.stderr:write("custom_loadstring_full.lua is out of date with src/\n")
        io.stderr:write("run: luajit tools/build.lua\n")
        os.exit(1)
    end
    print("bundle is up to date (" .. #names .. " parts, " .. #built .. " bytes)")
    return
end

local out = assert(io.open(BUNDLE, "wb"))
out:write(built); out:close()
print("wrote " .. BUNDLE .. " (" .. #names .. " parts, " .. #built .. " bytes)")
