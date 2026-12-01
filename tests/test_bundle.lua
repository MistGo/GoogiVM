-- The shipped file must be exactly the concatenation of src/ parts.
-- A stale bundle would mean the tests are checking something other than the
-- sources a developer just edited.
return function(t)
    local function read(path)
        local f = assert(io.open(path, "rb"))
        local s = f:read("*a"); f:close()
        return s
    end

    local names = {}
    for line in read("src/manifest.txt"):gmatch("[^\r\n]+") do
        if line ~= "" then names[#names + 1] = line end
    end
    t:check(#names > 0, "src/manifest.txt lists the parts")

    local pieces = {}
    for i = 1, #names do
        pieces[i] = read("src/" .. names[i] .. ".lua")
    end
    local built = table.concat(pieces)
    t:check(read("custom_loadstring_full.lua") == built,
        "custom_loadstring_full.lua matches src/ (run: luajit tools/build.lua)")
end
