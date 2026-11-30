-- Headless "real game" benchmark: run one game through GoogiVM and FiOne.
--
-- The game sources are third-party and are not vendored here. Put them in a
-- directory and pass it in:
--
--   luajit -joff benchmarks/game/runner.lua <game-dir> [rounds]
--
-- <game-dir> must contain:
--   fione_source.lua  FiOne interpreter (github.com/SovereignSatellite/FiOne)
--   game.lua          the game source, a chunk returning a result digest
--   game.luac         the same source compiled with PUC Lua 5.1:
--                       luac5.1 -s -o game.luac game.lua
--                     `-s` matters: FiOne's parser rejects the debug tables
--                     of at least one large chunk (sunfish.lua), and stripped
--                     bytecode does not change execution.
--
-- Compilation is outside the timed loop for both engines. The runner reports
-- the best of `rounds` (default 3) and fails if the digests differ.
local HERE = (arg and arg[0] or "."):match("^(.*)[/\\][^/\\]*$") or "."
local ROOT = HERE .. "/../.."
local dir = arg[1]
local rounds = tonumber(arg[2]) or 3
assert(dir, "usage: luajit -joff benchmarks/game/runner.lua <game-dir> [rounds]")

-- The official FiOne targets Luau/Roblox and calls table.pack/create/move,
-- which PUC 5.1 and LuaJIT do not provide.
table.pack = table.pack or function(...) return { n = select("#", ...), ... } end
table.move = table.move or function(src, first, last, offset, dst)
  dst = dst or src
  for i = 0, last - first do dst[offset + i] = src[first + i] end
  return dst
end
table.create = table.create or function() return {} end

local custom = assert(dofile(ROOT .. "/custom_loadstring_full.lua"))

local fio = dofile(dir .. "/fione_source.lua")
if type(fio) ~= "table" then fio = rawget(_G, "FiOne_lua") end
assert(type(fio) == "table", "FiOne module not returned or published")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a"); f:close()
  return s
end

local src = read(dir .. "/game.lua")
local bc = read(dir .. "/game.luac")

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

local googi = assert(custom(src, make_env(), { maxInstructions = math.huge }))
local state = assert(fio.bc_to_state(bc))
local fione = assert(fio.wrap_state(state, make_env()))

local function once(fn)
  local t0 = os.clock()
  local a, b = fn()
  return os.clock() - t0, a, b
end

local gtime, gval, gextra = once(googi)
local ftime, fval, fextra = once(fione)
assert(tostring(gval) == tostring(fval) and tostring(gextra) == tostring(fextra),
  "result mismatch: GoogiVM " .. tostring(gval) .. "/" .. tostring(gextra) ..
  " vs FiOne " .. tostring(fval) .. "/" .. tostring(fextra))

for _ = 2, rounds do
  local t = once(googi)
  if t < gtime then gtime = t end
  t = once(fione)
  if t < ftime then ftime = t end
end

print(string.format("GoogiVM %.3f s", gtime))
print(string.format("FiOne   %.3f s", ftime))
print(string.format("GoogiVM is %.2fx %s", ftime / gtime,
  gtime < ftime and "faster" or "slower"))
print("digest " .. tostring(gval) .. "/" .. tostring(gextra))
