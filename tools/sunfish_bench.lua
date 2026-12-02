-- Sunfish game benchmark for A/B runs.
--   luajit -joff tools/sunfish_bench.lua [VM.lua] [rounds]
-- The game source is third-party and not vendored; point SUNFISH_DIR at it.
local D = os.getenv("SUNFISH_DIR") or (os.getenv("TEMP") .. "/opencode/lua-game-bench")
local VM = arg and arg[1] or "custom_loadstring_full.lua"
local rounds = tonumber(arg and arg[2]) or 3
local custom = assert(dofile(VM))

local f = assert(io.open(D .. "/sunfish_headless.lua", "rb"))
local src = f:read("*a"); f:close()

local function make_env()
  return {
    math = math, string = string, table = table,
    ipairs = ipairs, pairs = pairs, next = next,
    assert = assert, error = error, type = type,
    tostring = tostring, tonumber = tonumber, select = select,
    unpack = unpack or table.unpack,
    pcall = pcall, xpcall = xpcall,
  }
end

local chunk, err = custom(src, make_env(), { maxInstructions = math.huge })
assert(chunk, err)

local best, digest, score
for r = 1, rounds do
  local t0 = os.clock()
  local a, b = chunk()
  local dt = os.clock() - t0
  if not best or dt < best then best = dt; digest, score = a, b end
  print(string.format("round %d: %.3f s  digest=%s score=%s",
    r, dt, tostring(a), tostring(b)))
end
print(string.format("best: %.3f s  digest=%s score=%s",
  best, tostring(digest), tostring(score)))