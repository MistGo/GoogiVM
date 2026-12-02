-- Marginal cost of one dispatch in a hot loop, measured directly.
--   luajit -joff tools/experiments/marginal_dispatch.lua
-- The same loop gets K redundant register moves; we count the exact dispatch
-- delta with an instrumented VM and divide the time delta by it.

local N = 2000000
local ROUNDS = 7

local function instrument(path)
    local f = assert(io.open(path, "rb")); local s = f:read("*a"); f:close()
    local marker = "        local op = C[pc]\n"
    local at = assert(s:find(marker, 1, true))
    local inj = "        if __H then __H[op] = (__H[op] or 0) + 1 end\n"
    local tmp = (os.getenv("TEMP") or ".") .. "/opencode/marginal_vm.lua"
    local g = assert(io.open(tmp, "wb"))
    g:write(s:sub(1, at + #marker - 1) .. inj .. s:sub(at + #marker)); g:close()
    return assert(dofile(tmp)), tmp
end

local plain = assert(dofile("custom_loadstring_full.lua"))
local counted, cpath = instrument("custom_loadstring_full.lua")

local function env()
    return { }
end

local function src(k)
    local body = { "s = s + i" }
    for j = 1, k do body[#body + 1] = "d" .. j .. " = i" end
    local decl = {}
    for j = 1, k do decl[j] = "local d" .. j end
    return "return function(n)\n local s = 0\n " .. table.concat(decl, " ") ..
           "\n for i = 1, n do\n  " .. table.concat(body, "\n  ") ..
           "\n end\n return s\nend"
end

local function median(t)
    local s = {}; for i = 1, #t do s[i] = t[i] end
    table.sort(s)
    local m = math.floor((#s + 1) / 2)
    if #s % 2 == 0 then return (s[m] + s[m + 1]) / 2 end
    return s[m]
end

print("K = redundant `dK = i` statements in the loop")
print("| K | ns/iter | dispatches/iter | ns per extra dispatch |")
print("|---:|---:|---:|---:|")

local base_ns, base_disp
for k = 0, 4 do
    local chunk = assert(plain(src(k), env(), { maxInstructions = math.huge }))
    local work = chunk()
    work(1000)
    local times = {}
    for r = 1, ROUNDS do
        local t0 = os.clock(); work(N); times[#times + 1] = (os.clock() - t0)
    end
    local ns = median(times) / N * 1e9

    local cchunk = assert(counted(src(k), env(), { maxInstructions = math.huge }))
    local cwork = cchunk()
    __H = {}
    cwork(1000)
    local d0 = 0; for _, v in pairs(__H) do d0 = d0 + v end
    __H = nil
    local disp = (d0) / 1000

    local per
    if k == 0 then
        base_ns, base_disp = ns, disp
        per = "-"
    else
        per = string.format("%.1f", (ns - base_ns) / (disp - base_disp))
    end
    print(string.format("| %d | %.1f | %.2f | %s |", k, ns, disp, per))
end