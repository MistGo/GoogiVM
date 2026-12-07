return function(t)
    local P = t.P

    -- Opcode coverage. Value checks alone cannot tell whether a fusion still
    -- matches; a peephole rule that silently stops firing would keep every
    -- assertion above green. Each snippet below is compiled and its bytecode
    -- scanned for the opcode it is supposed to produce.
    do
        local custom, api = dofile("custom_loadstring_full.lua")
        local coverage_env = {
            math = math, string = string, table = table, next = next,
            pairs = pairs, ipairs = ipairs, select = select, type = type,
            tostring = tostring, tonumber = tonumber, pcall = pcall,
            setmetatable = setmetatable, rawset = rawset,
        }
        local function emitted(src)
            local fn = custom(src, coverage_env, { maxInstructions = math.huge })
            assert(fn, "coverage snippet failed to compile")
            local proto = assert(api.prototype(fn), "prototype unavailable")
            local seen = {}
            local protos = proto.protos or { proto }
            for i = 1, #protos do
                local code = protos[i].code
                for pc = 1, #code, 4 do
                    seen[code[pc]] = true
                end
            end
            return seen
        end
        local checks = {
            { 109, "FORLOOP_MOD_ADD_MUL_RK", "local s=0 for i=1,3 do s=(s+i*3)%1000003 end return s" },
            { 110, "FORLOOP_MOV", "local t={} for i=1,3 do t[i]=i+1 end return t" },
            { 112, "FORLOOP_ADD_RR", "local s=0 for i=1,3 do s=s+i end return s" },
            { 115, "FORLOOP_SETINDEX_RR", "local t={} for i=1,3 do t[i]=i end return t" },
            { 186, "SWAP_INDEX", "local t={1,2} local i,j=1,2 t[i],t[j]=t[j],t[i] return t" },
            { 195, "FORLOOP_SETTRUE", "local t={} for i=1,3 do t[i]=true end return t" },
            { 152, "JMPF_CMP_RK", "local a=1 if a<2 then return 1 end return 0" },
            { 155, "ASSIGN_RK", "local s=0 s=s+1 return s" },
            { 219, "SQUARE_PAIR", "local zr,zi=1,2 local zr2=zr*zr local zi2=zi*zi return zr2,zi2" },
            { 220, "WHILE_INDEX_CMP_STEP", "local t={1,2,9} local i=1 while t[i]<5 do i=i+1 end return i" },
            { 221, "ASSIGN_RK_THEN_RR", "local i,s=0,0 while i<3 do i=i+1 s=s+i end return s" },
            { 222, "CALL_GF_1", "local x=4 local y=math.sqrt(x) return y" },
            { 223, "CALL_GF_2", "local x,y=2,3 local r=math.max(x,y) return r" },
            { 224, "MANDEL_STEP", "local zr,zi,zr2,zi2,ci,cr=1,2,3,4,5,6 zi=2*zr*zi+ci zr=zr2-zi2+cr return zr" },
            { 225, "SWAP_INDEX_STEP", "local t={1,2,3} local i,j=1,3 while i<j do t[i],t[j]=t[j],t[i] i=i+1 j=j-1 end return t" },
            { 226, "INDEX_FIELD", "local t={{x=1}} local i=1 return t[i].x" },
            { 227, "ASSIGN_INDEX_FIELD", "local t={{x=1}} local s=0 local i=1 s=s+t[i].x return s" },
            { 228, "CALL_GF_3", "local a,b,c=1,2,3 local r=math.max(a,b,c) return r" },
            { 229, "CALL_GF_S1", "local i=4 local r=math.floor(i/3) return r" },
            { 230, "JMPNNIL_LOCAL", "local v=1 if v==nil then return 1 end return 0" },
            { 231, "CALL_G_RR1", "next1=function(x) return x end local a=1 local r=next1(a) return r" },
            { 232, "CALL_G_RR2", "next2=function(x,y) return x+y end local a,b=1,2 local r=next2(a,b) return r" },
            { 233, "CALL_UV_S1", "local function f(n) if n<2 then return n end return f(n-1)+f(n-2) end return f(6)" },
            { 95, "CALL_SELECT_V", "local function f(...) local a = select(1, ...) return a end return f(1,2)" },
            { 96, "PUSH_CALL_FN", "local function f(a,b) return a,b end local x,y=1,2 local p,q=f(x,y) return p+q" },
            { 97, "ASSIGN_MUL_ADD_K", "local x=1.0 for i=1,3 do x = x * 1.5 + 0.25 end return x" },
            { 97, "ASSIGN_MUL_ADD_K (constant left)", "local x=1 for i=1,3 do x = 3 * x + 1 end return x" },
            { 234, "TAIL_CALL_UV3", "local function loop(i,n,a) if i>n then return a end return loop(i+1,n,a+i) end return loop(1,5,0)" },
            { 235, "ACC_MUL_INDEX2_FORLOOP", "local a,b,j={1,2},{[1]={3,4},[2]={5,6}},1 local s=0 for k=1,2 do s=s+a[k]*b[k][j] end return s" },
            { 236, "ACC_INDEX2_INDEX2_FORLOOP", "local a,b,j={{1,2},{3,4}},{{5,6},{7,8}},1 local s=0 for k=1,2 do s=s+a[k][k]*b[k][j] end return s" },
            { 237, "NBODY_DIST2", "local x,y,z={1,3},{2,4},{3,5} local i,j=1,2 local dx=x[j]-x[i] local dy=y[j]-y[i] local dz=z[j]-z[i] local d2=dx*dx+dy*dy+dz*dz return d2" },
            { 238, "NBODY_UPDATE6", "local vx,vy,vz={0,0},{0,0},{0,0} local x,y,z={1,3},{2,4},{3,5} local i,j=1,2 local dx=x[j]-x[i] local dy=y[j]-y[i] local dz=z[j]-z[i] local inv=1 vx[i]=vx[i]+dx*inv vy[i]=vy[i]+dy*inv vz[i]=vz[i]+dz*inv vx[j]=vx[j]-dx*inv vy[j]=vy[j]-dy*inv vz[j]=vz[j]-dz*inv return vx[1]" },
            { 239, "JMPF_AND2", "local s=0 for i=1,100 do if i>10 and i<50 or i>90 then s=s+1 end end return s" },
            { 138, "NEWTABLE_FIELD_R", "local j=1 local t={} t[1]={x=j} return t[1].x" },
            { 140, "NEWTABLE_SETINDEX_R", "local t={} for i=1,3 do t[i]={x=i} end return t[1].x" },
            { 146, "FORLOOP_NEWTABLE_SETINDEX_R", "local t={} for i=1,3 do t[i]={x=i} end return t[1].x" },
            { 240, "INDEX_TARGET_PREP", "local t={} for i=1,3 do t[i]={x=i,y=i} end return t" },
            { 241, "INDEX_STORE", "local t={} for i=1,3 do t[i]={x=i,y=i} end return t" },
            { 242, "ASSIGN_INDEX_K", "local s=0 local t={5,6} for i=1,3 do s=s+t[1] end return s" },
            { 243, "CLEARREG_KEEP", "local s=0 for i=1,3 do local t={i,i+1,i+2} s=s+t[1] end return s" },
            { 244, "ASSIGN_CELL", "local sp=1 local function g() return sp end local s=2 s=s+sp return s+g()" },
            { 245, "FORLOOP_ADD_CELL", "local sp=2 local function g() return sp end local s=0 for i=1,3 do s=s+sp end return s,g()" },
            { 246, "ASSIGN_UV", "local sp=2 local function g() local s=1 s=s+sp return s end return g()" },
            { 247, "FORLOOP_ADD_UV", "local sp=2 local function g() local s=0 for i=1,3 do s=s+sp end return s end return g()" },
            { 120, "FORLOOP_FAST", "local a={} for i=1,3 do a[#a+1]=i end return #a" },
            { 120, "FORLOOP_FAST (float chain)", "local n=3 local s=0.0 for i=1,n do local x=i/n local y=x*x+0.5 s=s+y/(1.0+x) end return s" },
            { 120, "FORLOOP_FAST (concat append)", "local t={} for i=1,3 do t[#t+1]='a'..i..'b'..i..'c' end return #t" },
            { 248, "CALL_0", "local c={f=function() return 1 end} local s=0 s=s+c.f() return s" },
            { 98, "JMPF_CMP_FIELDS", "local a={score=1} local b={score=2} if a.score ~= b.score then return 1 end return 0" },
            { 99, "CMP_FIELDS", "local a={id=1} local b={id=2} return a.id < b.id" },
            { 100, "INDEX_ADD_OR_K", "local t={} for i=1,3 do t[i]=(t[i] or 0)+1 end return t" },
            { 101, "INDEX_OR_K", "local t={} local s=0 for i=1,3 do t[i]=(t[i] or 0)+i end return t" },
            { 104, "METHOD_PREP", "local t={m=function(self,x,y) return x+y end} local s=1 local r=t:m(s,2) return r" },
            { 121, "CALL_METHOD_RR1", "local t={m=function(self,x) return x end} local s=1 local r=t:m(s) return r" },
            { 122, "CALL_X_RRN", "local function f(a,b,c) if a then return a+b+c end return 0 end local x,y,z=1,2,3 local r=f(x,y,z) return r" },
            { 122, "CALL_X_RRN (4 args)", "local function f(a,b,c,d) if a then return a+b+c+d end return 0 end local x,y,z,w=1,2,3,4 local r=f(x,y,z,w) return r" },
            { 122, "CALL_X_RRN (5 args)", "local function f(a,b,c,d,e) if a then return a+b+c+d+e end return 0 end local x,y,z,w,v=1,2,3,4,5 local r=f(x,y,z,w,v) return r" },
            { 122, "CALL_X_RRN (computed last arg)", "local function f(a,b,c) if a then return a+b+c end return 0 end local x,y=1,2 local r=f(x,y,x+y) return r" },
            { 122, "CALL_X_RRN (constant arg)", "local function f(a,b,c) if a then return a+b+c end return 0 end local x,y=1,2 local r=f(x,y,7) return r" },
            { 123, "CALL_METHOD_RR2", "local t={m=function(self,x,y) if x then return x+y end return 0 end} local s=1 local r=t:m(s,s) return r" },
            { 124, "PUSH_LOCALS2", "local function f(a,b) return a,b end local x,y=1,2 local p,q=f(x,y) return p+q" },
            { 125, "INDEX_ADD_UV", "local u=1 local t={[2]='a'} local function f(x) return t[x+u] end return f(1)" },
            { 125, "INDEX_ADD_UV (upvalue left)", "local u=1 local t={[2]='a'} local function f(x) return t[u+x] end return f(1)" },
            { 126, "PUSH_ADD_UV", "local u=1 local function f(x) return x+u end return f(2)" },
            { 126, "PUSH_ADD_UV (upvalue left)", "local u=1 local function f(x) return u+x end return f(2)" },
            { 127, "ASSIGN_RUV", "local u=1 local function f(x) local y=x+u return y end return f(2)" },
            { 128, "INDEX_FMA", "local x,vx,dt,i={1},{2},0.5,1 x[i]=x[i]+dt*vx[i] return x[1]" },
            { 128, "INDEX_FMA (subtract)", "local x,vx,dt,i={1},{2},0.5,1 x[i]=x[i]-dt*vx[i] return x[1]" },
            { 128, "INDEX_FMA (constant)", "local x,vx,i={1},{2},1 x[i]=x[i]+2*vx[i] return x[1]" },
            { 127, "ASSIGN_RUV (upvalue left)", "local u=1 local function f(x) local y=u+x return y end return f(2)" },
            { 105, "CALL_INDEX_PREP", "local t={f=function(x) return x end} local k='f' local s=1 local r=t[k](s) return r" },
            { 106, "FIELD_ASSIGN_SELF", "local o={f=1} local function m(self,x) self.f = self.f + x end m(o,2) return o.f" },
            { 107, "ASSIGN_UV_K", "local n=0 local function f() n = n + 1 return n end f() return n" },
            { 108, "JMPF_CMP_FIELD_R", "local t={n=3} local x=2 if t.n >= x then return 1 end return 0" },
        }
        for i = 1, #checks do
            local op, name, src = checks[i][1], checks[i][2], checks[i][3]
            t:check(emitted(src)[op] == true, name .. " (" .. op .. ") emitted")
        end

        -- Upvalue-closure inlining must actually fire: the caller's own code
        -- has to contain the inlined cell write rather than a call.
        local upfn = assert(custom([=[
local n = 0
local function bump() n = n + 1; return n end
return bump() + bump()
]=], coverage_env, { maxInstructions = math.huge }))
        local upproto = assert(api.prototype(upfn))
        local upcode = upproto.code
        local has_setcell, has_calld = false, false
        for pc = 1, #upcode, 4 do
            if upcode[pc] == 7 then has_setcell = true end
            if upcode[pc] == 33 then has_calld = true end
        end
        t:check(has_setcell, "upvalue inlining emits SETCELL in the caller")
        t:check(not has_calld, "upvalue inlining leaves no CALLD in the caller")
    end

    -- Method-call superblock: guest method, native method, metatable lookup,
    -- and the statement form (zero results).
    t:expect("local o={x=2,m=function(self,x) return self.x+x end} local r=o:m(3) return r", P(5))
    t:expect("local o={x=1,m=function(self,x) self.x=self.x+x end} o:m(2) return o.x", P(3))
    t:expect("local o='ab' local n=2 local r=o:rep(n) return r", P("abab"))
    t:expect("local mt={__index={m=function(self,x) return x*2 end}} local o=setmetatable({},mt) local r=o:m(4) return r", P(8))

    -- Local arithmetic assignment fusion.
    t:expect("local s=0; for i=1,1000 do s=s+i end; return s", P(500500))
    t:expect("local s=10; for i=1,1000 do s=s-1 end; return s", P(-990))
    t:expect("local s=1; for i=1,10 do s=s*2 end; return s", P(1024))

    -- Table writes/reads with locals and constants.
    t:expect([[
local t = {}
for i = 1, 1000 do t[i] = i end
local s = 0
for i = 1, 1000 do s = s + t[i] end
return s
]], P(500500))

    t:expect([[
local t = {}
for i = 1, 100 do t[i] = 7 end
local s = 0
for i = 1, 100 do s = s + t[i] end
return s
]], P(700))

    t:expect([[
local t = {}
for i = 1, 100 do t.i = i end
local s = 0
for i = 1, 100 do s = s + t.i end
return s
]], P(10000))

    -- Three-element list constructor: {v, v + k1, v + k2}.
    t:expect([[
local s = 0
for i = 1, 3 do
    local t = {i, i + 1, i + 2}
    s = s + t[1] + t[2] + t[3]
end
return s
]], P(27))

    -- Indexed swap: t[i], t[j] = t[j], t[i].
    t:expect([[
local t = {10, 20, 30}
local i, j = 1, 3
t[i], t[j] = t[j], t[i]
return t[1], t[2], t[3]
]], P(30, 20, 10))

    -- The fused indexed swap must keep the guest's access order: the RHS is
    -- `t[j], t[i]`, so `__index` sees j first. A reversed order is invisible
    -- on plain tables but observable through metamethods.
    t:compare([[
local log = {}
local t = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = "g" .. k; return k end,
    __newindex = function(tt, k, v) log[#log + 1] = "s" .. k; rawset(tt, k, v) end,
})
local i, j = 1, 4
while i < j do
    t[i], t[j] = t[j], t[i]
    i = i + 1
    j = j - 1
end
return i, j, table.concat(log, ",")
]])

    -- Global field lookup: math.sqrt in the hot loop.
    t:expect([[
local s = 0
for i = 1, 9 do s = s + math.sqrt(i) end
return math.floor(s)
]], P(19))

    -- PUSH_OP_RS followed by ADD: score = score + board[i] * i.
    t:expect([[
local board = {1, 2, 3}
local score = 0
for i = 1, 3 do score = score + board[i] * i end
return score
]], P(14))

    -- Local copy/constant assignment fusion.
    t:expect([[
local a = 1
local b = a
a = 5
local c = 9
return a, b, c
]], P(5, 1, 9))

    -- Conditions: local, constant comparison, and modulo comparison.
    t:expect([[
local x = 3
local s = 0
while x > 0 do
    s = s + x
    x = x - 1
end
return s
]], P(6))

    t:expect([[
local s = 0
local i = 0
while i < 10 do
    if i % 2 == 0 then s = s + i end
    i = i + 1
end
return s
]], P(20))

    t:expect([[
local s = 0
for i = 1, 20 do
    if i % 2 == 0 then
        s = s + i
    else
        s = s - 1
    end
end
return s
]], P(100))

    -- Captured loop variable: FORLOOP_CELL must make a fresh cell.
    t:expect([[
local fs = {}
for i = 1, 5 do fs[i] = function() return i end end
return fs[1](), fs[2](), fs[3](), fs[4](), fs[5]()
]], P(1, 2, 3, 4, 5))

    t:expect([[
local fs = {}
for i = 5, 1, -1 do fs[i] = function() return i end end
return fs[5](), fs[4](), fs[3](), fs[2](), fs[1]()
]], P(5, 4, 3, 2, 1))

    -- Captured loop variable + break.
    t:expect([[
local fs = {}
for i = 1, 10 do
    fs[#fs + 1] = function() return i end
    if i == 3 then break end
end
return #fs, fs[1](), fs[3]()
]], P(3, 1, 3))

    -- Assignment to the loop variable must not affect control.
    t:expect([[
local s = 0
for i = 1, 3 do
    s = s + i
    i = 100
end
return s
]], P(6))

    -- Empty body and zero iterations.
    t:expect("local n=0; for i=1,3 do end; return n", P(0))
    t:expect("local n=0; for i=1,0 do n=n+1 end; return n", P(0))

    -- Nested loops.
    t:expect([[
local s = 0
for i = 1, 10 do
    for j = 1, 10 do
        if j == 3 then break end
        s = s + i * j
    end
end
return s
]], P(165))

    -- Fused operations must still honor metamethods.
    t:expect([[
local function num(v)
    if type(v) == 'table' then return v.n end
    return v
end
local mt = {
    __add = function(a, b) return num(a) + num(b) end,
    __sub = function(a, b) return num(a) - num(b) end,
}
local s = setmetatable({n = 10}, mt)
local x = setmetatable({n = 2}, mt)
s = s + x
s = s - x
return s
]], P(10))

    t:expect([[
local log = ''
local t = setmetatable({}, {
    __index = function(_, k) log = log .. 'g' .. k; return 5 end,
    __newindex = function(t, k, v) log = log .. 's' .. k .. v; rawset(t, k, v) end,
})
local a = t.x
t.y = 7
return a, t.y, log
]], P(5, 7, "gxsy7"))

    -- Fused table operations with false/nil values.
    t:expect([[
local t = {}
t.a = false
t[1] = nil
return t.a, t[1]
]], P(false, nil))

    -- Jumps and short-circuit conditions.
    t:expect([[
local function f(x) return x end
local a = false and f(1)
local b = true or f(2)
local c = f(3) and f(4)
return a, b, c
]], P(false, true, 4))

    -- Comparison operators through fused paths.
    t:expect([[
local s = 0
for i = 1, 100 do
    if i < 50 and i >= 10 then s = s + 1 end
end
return s
]], P(40))

    -- Pairs/generic for still produce a fresh loop-local cell.
    t:expect([[
local fs = {}
for k, v in ipairs({10, 20, 30}) do
    fs[k] = function() return k, v end
end
local a, b = fs[1]()
local c, d = fs[3]()
return a, b, c, d
]], P(1, 10, 3, 30))

    -- Fused code must preserve evaluation order and side effects.
    t:expect([[
local log = {}
local t = {}
local function n(x) log[#log + 1] = x; return x end
local function base() log[#log + 1] = 'b'; return t end
base()[n(1)] = n(2)
return t[1], table.concat(log, ',')
]], P(2, "b,1,2"))

    -- Sieve-style numeric loop: `t[i] = true`.
    t:expect([[
local t = {}
for j = 2, 100, 3 do t[j] = true end
local n = 0
for j = 1, 100 do if t[j] then n = n + 1 end end
return n
]], P(33))

    -- Nbody-style indexed update with three multiplied operands.
    t:expect([[
local b = {1, 2, 3, 4, 5, 6, 7}
local dx, dy, m2, mag = 0.5, 0.25, 2, 3
b[4] = b[4] - dx * m2 * mag
b[5] = b[5] + dy * m2 * mag
return b[4], b[5]
]], P(1, 6.5))

    -- Mandelbrot-style `k * a * b + c` assignment.
    t:expect([[
local zr, zi, ci = 1.5, 2.5, 0.25
local zr2, zi2 = zr * zr, zi * zi
zi = 2.0 * zr * zi + ci
zr = zr2 - zi2 + 0.5
return zr, zi
]], P(-3.5, 7.75))

    -- `s = s + (a + b)` numeric fast path.
    t:expect([[
local a, b = 2, 3
local s = 0
for i = 1, 10 do s = s + (a + b) end
return s
]], P(50))

    -- `s = s + (a + b)` with `__add` on both operands.
    t:expect([[
local mt = {__add = function(a, b) return a.n + b.n end}
local a = setmetatable({n = 1}, mt)
local b = setmetatable({n = 2}, mt)
local s = 0
for i = 1, 10 do s = s + (a + b) end
return s
]], P(30))

    -- `t[i + k]` fused table read.
    t:expect([[
local log = {}
local t = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = 'g' .. k; return k * 10 end,
})
local s = 0
for i = 1, 3 do s = s + t[i + 1] end
return s, table.concat(log, ',')
]], P(90, "g2,g3,g4"))

    -- `c + b * a` must keep `__mul` / `__add` operand order.
    t:expect([[
local log = {}
local mt = {
    __mul = function(a, b) log[#log + 1] = 'm' .. a.n .. b.n; return {n = a.n * b.n} end,
    __add = function(a, b) log[#log + 1] = 'a' .. a.n .. b.n; return {n = a.n + b.n} end,
}
local x = setmetatable({n = 2}, mt)
local y = setmetatable({n = 3}, mt)
local c = setmetatable({n = 4}, mt)
local function getx() return x end
local function gety() return y end
local r = c + getx() * gety()
return r.n, table.concat(log, ',')
]], P(10, "m23,a46"))

    -- Indexed comparison with `__lt` must keep operand order.
    t:expect([[
local log = {}
local mt = {__lt = function(a, b) log[#log + 1] = 'l' .. a.n .. b.n; return a.n < b.n end}
local t = setmetatable({}, {__index = function(_, k) return setmetatable({n = k}, mt) end})
local pivot = setmetatable({n = 2}, mt)
local c = 0
for i = 1, 3 do if t[i] < pivot then c = c + 1 end end
return c, table.concat(log, ',')
]], P(1, "l12,l22,l32"))

    -- Indexed comparison against a constant, with the table as an upvalue.
    t:expect([[
local t = {10, 20, 30}
local function count()
    local c = 0
    for i = 1, 3 do if t[i] < 25 then c = c + 1 end end
    return c
end
return count()
]], P(2))

    -- Fused `dest = c + b*a` followed by the numeric-for back-edge.
    t:expect([[
local a, b, c = 1, 2, 3
for i = 1, 2 do
    a = ((c + 5) + (i * (c + 3)))
end
return a
]], P(20))

    -- Inlined `k / x` leaf keeps the constant out of the stack.
    t:expect([[
local function half(x) return 1.0 / x end
return half(4), half(2)
]], P(0.25, 0.5))

    -- `acc = acc + v * (k / x)` at the end of a numeric for.
    t:expect([[
local v = {1, 2, 3}
local acc = 0
for j = 1, 3 do acc = acc + v[j] * (1.0 / j) end
return acc
]], P(3))

    -- Inlined leaf call whose argument is captured later.
    t:expect([[
local a = 10
local function id(x) return x end
local r = id(a)
local function captured() return a end
return r, captured()
]], P(10, 10))

    -- Branchy leaf inlining: `if cond then return <expr> else return <expr> end`
    -- is expanded with remapped jumps, so the caller has no CALLD.
    do
        local chunk = assert(t.custom([=[
local function f(x)
    if x % 2 == 0 then
        return x / 2
    else
        return x * 3 + 1
    end
end
return function(n)
    local s = 0
    for i = 1, n do s = s + f(i) end
    return s
end
]=], t.env))
        local f = chunk()
        t:check(f(100) == 8825, "branchy inlined leaf result")
        local code = assert(t.api.prototype(f)).code
        local has_calld, has_jmp = false, false
        for pc = 1, #code, 4 do
            if code[pc] == 33 then has_calld = true end
            if code[pc] == 31 or code[pc] == 32 then has_jmp = true end
        end
        t:check(not has_calld, "branchy leaf must be inlined")
        t:check(has_jmp, "branchy inline must keep its remapped jumps")
    end

    -- Comparison-only branch condition and a constant arm.
    t:expect([[
local function f(x)
    if x > 0 then return x * 2 else return 7 end
end
local s = 0
for i = 1, 10 do s = s + f(i - 5) end
return s
]], P((function()
        local s = 0
        for i = 1, 10 do local x = i - 5; s = s + (x > 0 and x * 2 or 7) end
        return s
    end)()))

    -- The inlined arm keeps the callee line in the traceback.
    do
        local chunk = assert(t.custom([=[
local function f(x)
    if x then
        return x * 2
    else
        return x - 1
    end
end
return f
]=], {}))
        local f = chunk()
        local ok, err = pcall(f, true)
        t:check(not ok and tostring(err):find(":3:", 1, true) ~= nil,
            "inlined arm must report the callee line")
    end

    -- A metamethod reached from an inlined arm runs once.
    t:expect([[
local log = {}
local mt = { __mul = function(a, b)
    log[#log + 1] = "mul"
    return 5
end }
local function f(x)
    if x then return x * 2 else return x end
end
local r = f(setmetatable({}, mt))
return r, #log
]], P(5, 1))

    -- Indexed read immediately followed by a two-argument upvalue call.
    t:expect([[
local v = {10, 20, 30}
local function add(i, j) return i + j end
local function run()
    local s = 0
    for j = 1, 2 do s = s + v[j + 1] * add(j, 100) end
    return s
end
return run()
]], P(5080))

    -- `(a - b) + c` must keep `__sub` / `__add` operand order.
    t:expect([[
local log = {}
local mt = {
    __sub = function(a, b) log[#log + 1] = 's' .. a.n .. b.n; return {n = a.n - b.n} end,
    __add = function(a, b) log[#log + 1] = 'a' .. a.n .. b.n; return {n = a.n + b.n} end,
}
local x = setmetatable({n = 10}, mt)
local y = setmetatable({n = 3}, mt)
local z = setmetatable({n = 4}, mt)
local r = x - y + z
return r.n, table.concat(log, ',')
]], P(11, "s103,a74"))

    -- `a + b < k` fused branch.
    t:expect([[
local s = 0
for i = 1, 10 do
    if i + i < 15 then s = s + 1 end
end
return s
]], P(7))

    -- Nested table read `t[a][b]` with both `__index` calls in order.
    t:expect([[
local log = {}
local inner = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = 'i' .. k; return k * 10 end,
})
local outer = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = 'o' .. k; return inner end,
})
local a, b = 2, 3
return outer[a][b], table.concat(log, ',')
]], P(30, "o2,i3"))

    -- Fused indexed update must keep `__index` / `__newindex` order.
    t:expect([[
local log = {}
local t = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = 'g' .. k; return 10 end,
    __newindex = function(tt, k, v) log[#log + 1] = 's' .. k .. v; rawset(tt, k, v) end,
})
local dx, m2, mag = 2, 3, 4
local function update()
    t[1] = t[1] - dx * m2 * mag
    return t[1]
end
return update(), table.concat(log, ',')
]], P(-14, "g1,s1-14"))

    -- `x = x + k; y = y + x` fusion: the second assignment must observe the
    -- updated first value, and both orders must stay intact.
    t:expect([[
local i = 0
local s = 0
while i < 10 do
    i = i + 1
    s = s + i
end
return i, s
]], P(10, 55))

    t:compare([[
local i = 0
local s = 0
repeat
    i = i + 2
    s = s + i
until i >= 5
return i, s
]])

    -- Same register on both sides of the second assignment.
    t:compare([[
local i = 0
while i < 5 do
    i = i + 1
    i = i + i
end
return i
]])

    -- The second source may be unrelated to the first destination.
    t:compare([[
local i = 0
local s = 0
local t = 3
while i < 4 do
    i = i + 1
    s = s + t
end
return i, s
]])

    -- Reversed order is not fused, but must still match native Lua.
    t:compare([[
local i = 0
local s = 0
while i < 10 do
    s = s + i
    i = i + 1
end
return i, s
]])

    -- `break` inside the fused body.
    t:compare([[
local i = 0
local s = 0
while true do
    i = i + 1
    s = s + i
    if s > 10 then break end
end
return i, s
]])

    -- Nested loops and float constants.
    t:compare([[
local a, b = 0, 0
local i = 0
while i < 3 do
    i = i + 1
    a = a + i
    local j = 0
    while j < 2 do
        j = j + 1
        b = b + j
    end
end
return a, b
]])

    t:compare([[
local i = 0
local s = 0
while i < 4 do
    i = i + 1
    s = s + 0.5
end
return i, s
]])

    -- Hosts differ in whether their own arithmetic error names the operand;
    -- only require our message to do so when the host does.
    local probe_v = {}
    local host_names_operand = (function()
        local ok, e = pcall(function() return probe_v + 1 end)
        return type(e) == "string" and
            e:find("attempt to perform arithmetic on upvalue 'probe_v'", 1, true) ~= nil
    end)()

    -- A failing second operand still reports the guest name.
    t:expect([[
local i = 0
local s = {}
local ok, err = pcall(function()
    while i < 2 do
        i = i + 1
        s = s + i
    end
end)
return ok, err:find("upvalue 's'", 1, true) ~= nil
]], P(false, host_names_operand))

    -- A failing first assignment keeps its name too.
    t:expect([[
local i = {}
local s = 0
local j = 1
local ok, err = pcall(function()
    while true do
        i = i + 1
        s = s + j
    end
end)
return ok, err:find("upvalue 'i'", 1, true) ~= nil
]], P(false, host_names_operand))

    -- Short-circuit `and`/`or` condition folding in `if`/`while`/`until`,
    -- including NaN and `__lt` metamethod preservation.
    t:compare([[
local s = 0
for i = 1, 100 do
    if i > 10 and i < 50 or i > 90 then s = s + 1 end
end
return s
]])

    t:compare([[
local nan = 0 / 0
local a, b = 0, 0
if nan < 1 or nan >= 1 then a = 1 end
if not (nan < 1 and nan < 2) then b = 1 end
return a, b
]])

    t:expect([[
local log = {}
local mt = {
    __lt = function(a, b)
        log[#log + 1] = a.n .. "<" .. b.n
        return a.n < b.n
    end,
}
local function v(n) return setmetatable({ n = n }, mt) end
local x, y, z = v(2), v(5), v(1)
local hit = 0
if x < y or x < z then hit = hit + 1 end
if z < x and y < x or x < y then hit = hit + 10 end
return hit, table.concat(log, ",")
]], P(11, "2<5,1<2,5<2,2<5"))

    -- `CALL_GF_1` / `CALL_GF_2` (e.g. `math.floor`, `string.format`) and
    -- `CALL_R_RR1` / `CALL_R_RR2` (local function calls).
    t:compare([[
local s = 0
for i = 1, 20 do
    s = s + math.floor(i / 3) + #string.format("%d", i) + string.byte("a")
end
return s
]])

    -- `t[k].field` reads must keep one `__index` call per level, in order.
    t:compare([[
local log = {}
local inner = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = "f" .. k; return k * 10 end,
})
local outer = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = "i" .. k; return inner end,
})
local s = 0
for i = 1, 3 do s = s + outer[i].x end
return s, table.concat(log, ",")
]])

    -- `s = s + t[i].field` accumulation.
    t:compare([[
local t = {}
for i = 1, 5 do t[i] = { x = i * i } end
local s = 0
for i = 1, 5 do s = s + t[i].x end
return s
]])

    -- `x == nil` / `x ~= nil` conditions.
    t:compare([[
local t = { 1, 2, nil, 4 }
local i, seen = 1, 0
while true do
    local v = t[i]
    if v == nil then break end
    if v ~= nil then seen = seen + v end
    i = i + 1
    if i > 10 then break end
end
return i, seen
]])

    -- A global function called directly, one and two arguments.
    t:compare([[
local out = {}
function pack1(x) return x .. "!" end
function pack2(x, y) return x + y end
local s = 0
for i = 1, 5 do s = s + pack2(i, pack1(i):len()) end
return s
]])

    -- Three-argument global field calls and an expression argument.
    t:compare([[
local s = 0
for i = 1, 10 do
    s = s + math.max(i, 2, 3) + math.floor(i * 1.5) - math.min(i / 2, 4)
end
return s
]])

    -- `while true` with `break` must not evaluate a condition.
    t:compare([[
local i, s = 0, 0
while true do
    i = i + 1
    s = s + i
    if i >= 7 then break end
end
return i, s
]])

    -- `CALL_UV_S1`: an upvalue callee with an expression argument. Tail calls,
    -- vararg callees and multi-argument calls stay on the base path.
    t:compare([[
local function fib(n)
    if n < 2 then return n end
    return fib(n - 1) + fib(n - 2)
end
return fib(12)
]])

    t:compare([[
local function even(n) if n == 0 then return true end return odd(n - 1) end
function odd(n) if n == 0 then return false end return even(n - 1) end
return even(10), odd(9)
]])

    t:compare([[
local function sum3(a, b, c) return a + b + c end
local x, y = 2, 3
return sum3(x * 2, y + 1, x - y)
]])

    t:compare([[
local function tail(n, acc)
    if n == 0 then return acc end
    return tail(n - 1, acc + n)
end
return tail(20000, 0)
]])

    t:compare([[
local function va(...) return select("#", ...) end
local function callit(...) return va(...) end
return callit(1, 2, 3)
]])

    t:compare([[
local K = 3
local function scale(x) return x * K end
local s = 0
for i = 1, 5 do s = s + scale(i + K) end
return s
]])

    -- `select(k, ...)` answered from the vararg table: index, "#", negative
    -- index, an out-of-range index, and a shadowed `select` that must take the
    -- ordinary call path.
    t:compare([[
local function all(...)
    local n = select("#", ...)
    local out = {}
    for i = 1, n do out[i] = select(i, ...) end
    return table.concat(out, ","), select(-1, ...), select(99, ...)
end
return all(4, nil, 6, "x")
]])

    t:compare([[
local function pick(...) return select(2, ...) end
local a, b = pick(10, 20, 30)
return a, b
]])

    t:compare([[
local function shadowed(...)
    local select = function(...) return "shadow" end
    return select(1, ...)
end
return shadowed(1, 2)
]])

    t:compare([[
local callit = select
local function relay(...) return callit(2, ...) end
return relay("a", "b", "c")
]])

    -- `ASSIGN_MUL_ADD_K`: the float update `x = x * k1 + k2`.
    t:compare([[
local x = 1.0
for i = 1, 200 do
    x = x * 1.0000001 + 0.5
    if x > 1e9 then x = x - 1e9 end
end
return math.floor(x * 1e6)
]])

    -- `PUSH_CALL_FN`: calls whose arguments include constants, so the register
    -- call fusions do not apply.
    t:compare([[
local function f(a, b, c) return a * 100 + b * 10 + c end
local x = 7
return f(1, 2, 3), f(x, 4, 5), f(6, x, 8)
]])

    t:compare([[
function g(a, b) return a - b end
local s = 0
for i = 1, 5 do s = s + g(i, 1) end
return s
]])

    -- `TAIL_CALL_UV3`: three arguments, and the fallbacks it must keep working
    -- (vararg callee, a native held in an upvalue, a callee with extra
    -- parameters, and an error raised inside the tail-called function).
    t:compare([[
local function loop(i, n, acc)
    if i > n then return acc end
    return loop(i + 1, n, acc + i)
end
return loop(1, 20000, 0)
]])

    t:compare([[
local function tail(a, b, c) return a * 100 + b * 10 + c end
local function entry(x, y, z)
    return tail(x + 1, y * 2, z - 3)
end
return entry(1, 5, 9)
]])

    t:compare([[
local function va(...) return select("#", ...) end
local function relay(a, b, c) return va(a, b, c) end
return relay(1, 2, 3)
]])

    t:compare([[
local max = math.max
local function pick(a, b, c) return max(a, b, c) end
return pick(3, 9, 4)
]])

    t:compare([[
local function wide(a, b, c, d, e) return d, e end
local function go(x) return wide(x, x + 1, x + 2, x + 3, x + 4) end
return go(10)
]])

    t:compare([[
local function boom(a, b, c) return a + b + c + nil end
local function entry(x) return boom(x, x, x) end
local ok, err = pcall(entry, 1)
return ok, type(err)
]])

    -- `ACC_MUL_INDEX2_FORLOOP`: two-level accumulation. The reads must happen
    -- in source order, and a metamethod on either table has to be honoured.
    t:compare([[
local a = { 1, 2, 3 }
local b = { [1] = { 10, 20 }, [2] = { 30, 40 }, [3] = { 50, 60 } }
local j = 2
local s = 0
for k = 1, 3 do s = s + a[k] * b[k][j] end
return s
]])

    t:compare([[
local log = {}
local t1 = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = "a" .. k; return k end,
})
local t2 = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = "b" .. k; return t1 end,
})
local s = 0
for k = 1, 3 do s = s + t1[k] * t2[k][1] end
return s, table.concat(log, ",")
]])

    t:compare([[
local a = { 5, 6, 7, 8 }
local b = { [1] = { 1 }, [2] = { 2 }, [3] = { 3 }, [4] = { 4 } }
local s = 0
for k = 4, 1, -1 do s = s + a[k] * b[k][1] end
return s
]])

    -- `ACC_INDEX2_INDEX2_FORLOOP`: the canonical `s = s + a[i][k] * b[k][j]`
    -- inner loop. Both two-level reads must happen in source order.
    t:compare([[
local a, b = {}, {}
for i = 1, 4 do
    a[i], b[i] = {}, {}
    for j = 1, 4 do
        a[i][j] = i + j * 2
        b[i][j] = i * 3 - j
    end
end
local out = {}
for i = 1, 4 do
    for j = 1, 4 do
        local s = 0
        for k = 1, 4 do s = s + a[i][k] * b[k][j] end
        out[#out + 1] = s
    end
end
return table.concat(out, ",")
]])

    t:compare([[
local log = {}
local a = setmetatable({}, {
    __index = function(_, i)
        log[#log + 1] = "row" .. i
        return setmetatable({}, {
            __index = function(_, k) log[#log + 1] = "a" .. k; return k end,
        })
    end,
})
local b = setmetatable({}, {
    __index = function(_, k)
        log[#log + 1] = "b" .. k
        return setmetatable({}, {
            __index = function(_, j) log[#log + 1] = "b" .. k .. j; return 1 end,
        })
    end,
})
local s = 0
for k = 1, 2 do s = s + a[3][k] * b[k][4] end
return s, table.concat(log, ",")
]])

    t:compare([[
local a = { { 1, 2 }, { 3, 4 } }
local b = { { 5, 6 }, { 7, 8 } }
local total = 0
for i = 2, 1, -1 do
    local s = 100
    for k = 2, 1, -1 do s = s + a[i][k] * b[k][i] end
    total = total + s
end
return total
]])

    -- `NBODY_DIST2`: the nbody distance kernel. The three coordinate
    -- differences and their squares must be evaluated in source order.
    t:compare([[
local x, y, z = { 0, 3 }, { 0, 4 }, { 0, 12 }
local i, j = 1, 2
local dx = x[j] - x[i]
local dy = y[j] - y[i]
local dz = z[j] - z[i]
local d2 = dx * dx + dy * dy + dz * dz
return dx, dy, dz, d2
]])

    t:compare([[
local log = {}
local function vec(name, v)
    return setmetatable({}, {
        __index = function(_, k) log[#log + 1] = name .. k; return v[k] end,
    })
end
local x, y, z = vec("x", { 1, 4 }), vec("y", { 2, 6 }), vec("z", { 3, 8 })
local i, j = 1, 2
local dx = x[j] - x[i]
local dy = y[j] - y[i]
local dz = z[j] - z[i]
local d2 = dx * dx + dy * dy + dz * dz
return dx, dy, dz, d2, table.concat(log, ",")
]])

    -- `NBODY_UPDATE6`: the six velocity updates, including `__newindex`.
    t:compare([[
local vx, vy, vz = { 1, 2 }, { 3, 4 }, { 5, 6 }
local x, y, z = { 1, 2 }, { 1, 1 }, { 1, 1 }
local i, j = 1, 2
local dx = x[j] - x[i]
local dy = y[j] - y[i]
local dz = z[j] - z[i]
local inv = 0.5
vx[i] = vx[i] + dx * inv
vy[i] = vy[i] + dy * inv
vz[i] = vz[i] + dz * inv
vx[j] = vx[j] - dx * inv
vy[j] = vy[j] - dy * inv
vz[j] = vz[j] - dz * inv
return vx[1], vy[1], vz[1], vx[2], vy[2], vz[2]
]])

    t:compare([[
local log = {}
local function slot(name, t)
    return setmetatable(t, {
        __index = function(_, k) log[#log + 1] = "get " .. name .. k; return 0 end,
        __newindex = function(tt, k, v)
            log[#log + 1] = "set " .. name .. k
            rawset(tt, k, v)
        end,
    })
end
local vx, vy, vz = slot("vx", {}), slot("vy", {}), slot("vz", {})
local x, y, z = { 1, 2 }, { 1, 1 }, { 1, 1 }
local i, j = 1, 2
local dx = x[j] - x[i]
local dy = y[j] - y[i]
local dz = z[j] - z[i]
local inv = 2
vx[i] = vx[i] + dx * inv
vy[i] = vy[i] + dy * inv
vz[i] = vz[i] + dz * inv
vx[j] = vx[j] - dx * inv
vy[j] = vy[j] - dy * inv
vz[j] = vz[j] - dz * inv
return table.concat(log, "|")
]])

    t:compare([[
local next_fn = next
local t = { 10, 20, 30, 40 }
local k, sum = nil, 0
while true do
    k = next_fn(t, k)
    if k == nil then break end
    sum = sum + t[k]
end
return sum
]])

    -- `SQUARE_PAIR`, `MANDEL_STEP`, `WHILE_INDEX_CMP_STEP`, and `SWAP_INDEX_STEP`.
    t:compare([[
local zr, zi, cr, ci = 0.5, 0.25, -0.5, 0.1
for _ = 1, 5 do
    local zr2 = zr * zr
    local zi2 = zi * zi
    zi = 2.0 * zr * zi + ci
    zr = zr2 - zi2 + cr
end
return math.floor(zr * 1e6), math.floor(zi * 1e6)
]])

    t:compare([[
local t = { 9, 4, 7, 2, 8, 1, 6, 3, 5 }
local pivot = 5
local i, j = 1, #t
while i <= j do
    while t[i] < pivot do i = i + 1 end
    while t[j] > pivot do j = j - 1 end
    if i <= j then
        t[i], t[j] = t[j], t[i]
        i = i + 1
        j = j - 1
    end
end
return table.concat(t, ","), i, j
]])

    -- The whole-loop form of that scan: a negative step, a non-number
    -- element (which must raise on the guest line) and a metatable target
    -- (which must fall back to one indexed step at a time).
    t:compare([[
local t = { 1, 2, 3, 9 }
local i = 4
while t[i] > 2 do i = i - 1 end
return i, t[i]
]])
    t:compare([[
local t = { 1, 2, nil }
local i = 1
local ok, err = pcall(function()
    while t[i] < 5 do i = i + 1 end
end)
return i, ok, tostring(err):find("compare", 1, true) ~= nil
]])
    t:compare([[
local log = {}
local t = setmetatable({ 1, 2, 3 }, { __index = function(_, k)
    log[#log + 1] = k
    return k
end })
local i = 1
while t[i] < 5 do i = i + 1 end
return i, table.concat(log, ",")
]])

    -- The float-chain whole loop: the plain numeric form, a non-number
    -- accumulator (which must fall back to the fused body so __add runs) and
    -- a zero divisor (Lua division semantics, not an error).
    t:compare([[
local n = 25
local sum = 0.0
for i = 1, n do
    local x = i / n
    local y = x * x + 0.5
    sum = sum + y / (1.0 + x)
end
return sum
]])
    t:compare([[
local mt = {
    __add = function(a, b)
        local av = type(a) == "number" and a or a.v
        return { v = av + b }
    end,
}
local sum = setmetatable({ v = 0 }, mt)
for i = 1, 7 do
    local x = i / 7
    local y = x * x + 0.5
    sum = sum + y / (1.0 + x)
end
return sum.v
]])
    -- Parallel-array FMA: register/constant coefficients, subtraction,
    -- metatable tables and metatable values all keep host semantics.
    t:compare([[
local x, y, z = { 1, 2, 3 }, { 4, 5, 6 }, { 7, 8, 9 }
local vx, vy, vz = { 0.1, 0.2, 0.3 }, { 0.4, 0.5, 0.6 }, { 0.7, 0.8, 0.9 }
local dt = 0.25
for i = 1, 3 do
    x[i] = x[i] + dt * vx[i]
    y[i] = y[i] - dt * vy[i]
    z[i] = z[i] + 2 * vz[i]
end
return x[1], y[2], z[3]
]])
    t:compare([[
local log = {}
local x = setmetatable({ 1, 2, 3 }, {
    __index = function(_, k) log[#log + 1] = "get" .. k; return k end,
    __newindex = function(tt, k, v) rawset(tt, k, v) end,
})
local vx = setmetatable({ 4, 5, 6 }, {
    __index = function(_, k) return k * 10 end,
})
local dt = 0.5
for i = 1, 2 do x[i] = x[i] + dt * vx[i] end
return x[1], x[2], table.concat(log, ",")
]])

    -- The concat-append whole loop: a fresh target, a pre-filled sequence
    -- and a metatable target (which must keep the per-element body).
    t:compare([[
local out = {}
for i = 1, 12 do
    out[#out + 1] = '{"id":' .. i .. ',"name":"item' .. i .. '"}'
end
return #out, out[1], out[12]
]])
    t:compare([[
local out = { "pre" }
for i = 1, 5 do out[#out + 1] = 'a' .. i .. 'b' .. i .. 'c' end
return #out, out[1], out[6]
]])
    t:compare([[
local seen = {}
local out = setmetatable({}, {
    __newindex = function(t, k, v) seen[k] = true; rawset(t, k, v) end,
})
for i = 1, 3 do out[#out + 1] = 'x' .. i .. 'y' .. i .. 'z' end
return #out, out[1], seen[1] ~= nil
]])

    -- Leaf inlining of closures that capture a caller local. The upvalue is
    -- the caller's cell, so the inlined body must read and write the same cell
    -- that every other closure sees.
    t:compare([[
local n = 0
local function inc() n = n + 1; return n end
local function get() return n end
local a = inc()
local b = get()
local c = inc()
return a, b, c, n
]])

    t:compare([[
local n = 1
local function bump() n = n + 10; return n end
local a = bump()
n = 100
local b = bump()
return a, b, n
]])

    t:compare([[
local total = 0
local function add(x) total = total + x; return total end
local s = 0
for i = 1, 3 do s = add(i) end
return s, total
]])

    t:compare([[
local a, b = 10, 20
local function swap() a, b = b, a; return a + b end
local s = swap()
return s, a, b
]])

    t:compare([[
local n = nil
local function f() return n + 1 end
local ok = pcall(f)
return ok
]])

    -- `A and B` fused into one branch. The fused opcode must keep the
    -- short-circuit order: when A is false, B must not be evaluated at all.
    t:compare([[
local calls = 0
local mt = { __lt = function(a, b) calls = calls + 1; return a.v < b.v end }
local x = setmetatable({ v = 1 }, mt)
local y = setmetatable({ v = 2 }, mt)
local n = 0
for i = 1, 20 do
    if i > 15 and x < y then n = n + 1 end
end
return n, calls
]])

    -- B must not be evaluated when A is false, even if it would raise.
    t:compare([[
local calls = 0
local mt = { __lt = function() calls = calls + 1; error("B evaluated") end }
local x = setmetatable({}, mt)
local y = setmetatable({}, mt)
local n = 0
for i = 1, 10 do
    if i > 20 and x < y then n = n + 1 end
end
return n, calls
]])

    -- Range guard with mixed comparison kinds and `or` fallback.
    t:compare([[
local function count(lo, hi, fallback, step)
    local n = 0
    for i = 1, 100, step do
        if i > lo and i <= hi or i == fallback then n = n + 1 end
    end
    return n
end
return count(10, 20, 55, 1), count(0, 10, 3, 2), count(90, 10, 0, 3)
]])

    -- `and` with equality and inequality, and a three-way chain.
    t:compare([[
local n = 0
for i = 1, 60 do
    local a = i % 3
    local b = i % 5
    if a == 0 and b == 0 then n = n + 100 end
    if a ~= 0 and b ~= 0 and i > 40 then n = n + 1 end
end
return n
]])

    -- `and` as a loop condition (while) and in repeat/until.
    t:compare([[
local t = { 1, 2, 3, 4, 5 }
local i = 1
while i < 10 and t[i] ~= nil do i = i + 1 end
local j = 0
repeat j = j + 1 until j >= 10 and t[j] == nil
return i, j
]])

    -- String operands and descending numeric steps.
    t:compare([[
local last = ""
local n = 0
for i = 10, 1, -1 do
    local s = string.char(96 + i)
    if s > "c" and s < "g" then n = n + 1 end
    if last < s and i > 4 then n = n + 10 end
    last = s
end
return n
]])

    -- Mixed types in a fused guard must still raise, and only when the
    -- second comparison is actually reached.
    t:compare([[
local ok1 = pcall(function()
    local n = 0
    for i = 1, 10 do
        if i > 5 and i < "x" then n = n + 1 end
    end
    return n
end)
local ok2 = pcall(function()
    local n = 0
    for i = 1, 10 do
        if i > 5 and {} < {} then n = n + 1 end
    end
    return n
end)
return ok1, ok2
]])

    -- `t[i] = { field = value }` fused with the loop step. The value can be
    -- the loop variable or another local; the field name is arbitrary.
    t:compare([[
local t = {}
for i = 1, 50 do t[i] = { x = i * 2 } end
local s = 0
for i = 1, 50 do s = s + t[i].x end
return s, #t
]])

    t:compare([[
local t = {}
local j = 10
for i = 10, 2, -2 do t[i] = { x = j + i } end
local a, b, c = t[10].x, t[2].x, t[3]
for i = 1, 6 do
    if i % 2 == 0 then t[i] = { x = i } else t[i] = { x = -i } end
end
return a, b, c, t[2].x, t[3].x, #t
]])

    -- The temp registers cleared by the fused body must not keep stale
    -- values, and __newindex must fire once per store.
    t:compare([[
local hits = 0
local mt = { __newindex = function(_, k, v) hits = hits + 1; rawset(_, k, v) end }
local t = setmetatable({}, mt)
for i = 1, 5 do t[i] = { x = i } end
return hits, t[5].x, #t
]])

    t:compare([[
local t = {}
for i = 1, 5 do t["k" .. i] = { x = i } end
return t.k1.x + t.k5.x, t.k3 ~= nil
]])

    -- Statements after the fused body stay in order.
    t:compare([[
local t = {}
for i = 1, 4 do
    t[i] = { x = i }
    t[i].y = i * 10
end
return t[1].x, t[4].y, t[4].x
]])

    -- Two- and three-field records: the indexed-store plumbing (target prep
    -- and the store itself) is fused independently of the value expression.
    t:compare([[
local t = {}
for i = 1, 20 do t[i] = { id = i, name = "r" .. i } end
local s = 0
for i = 1, 20 do s = s + t[i].id + #t[i].name end
return s, t[7].name, #t
]])

    t:compare([[
local t = {}
local owner = "bob"
for i = 1, 10 do t[i] = { id = i, owner = owner, balance = i * 100 } end
return t[1].owner, t[10].balance, t[5].id, #t
]])

    t:compare([[
local function f(x) return x * 3 end
local t = {}
for i = 1, 12 do t[i] = f(i) end
local s = 0
for i = 1, 12 do s = s + t[i] end
return s, #t
]])

    -- The target table and key come from locals; __newindex must still fire.
    t:compare([[
local hits = 0
local mt = { __newindex = function(_, k, v) hits = hits + 1; rawset(_, k, v) end }
local t = setmetatable({}, mt)
local key = 2
for i = 1, 4 do t[i + 10] = { x = i } end
t[key] = { x = 9 }
return hits, t[2].x, t[13].x, #t
]])

    -- List constructor plus constant-index reads in one iteration.
    t:compare([[
local s = 0
for i = 1, 100 do
    local t = { i, i + 1, i + 2 }
    s = s + t[1] + t[2] + t[3]
end
return s
]])

    t:compare([[
local s = ""
local t = { "a", "b", "c" }
for i = 1, 10 do
    s = s .. t[1]
    t[2] = "z"
end
return s, t[2]
]])

    -- Every arithmetic kind through the constant-key form.
    t:compare([[
local t = { 7, 3, 2 }
local a, b, c, d = 100, 100, 100, 8
a = a - t[1]
b = b * t[2]
c = c / t[3]
d = d ^ t[3]
return a, b, c, d
]])

    -- __add on a guest table: the fused path must still call it.
    t:compare([[
local mt = { __add = function(x, y) return x.n + (type(y) == "number" and y or y.n) end }
local s = setmetatable({ n = 1 }, mt)
local t = { 5 }
for i = 1, 3 do s = s + t[1] end
return s
]])

    -- A scope clear must not drop the value that is being kept.
    t:compare([[
local out = {}
for i = 1, 5 do
    local a = { i, i + 1 }
    local b = { i * 2 }
    out[i] = a[1] + b[1] + a[2]
end
return out[1], out[5], #out
]])

    -- Accumulating a captured local (cell) and an upvalue inside loops.
    t:compare([[
local sp = 3
local function get() return sp end
local s = 0
for i = 1, 100 do s = s + sp end
return s, get(), sp
]])

    t:compare([[
local sp = 3
local function run(n)
    local s = 0
    for i = 1, n do s = s + sp end
    return s
end
return run(100), sp
]])

    -- The body may change the value it accumulates; order must hold.
    t:compare([[
local u = 1
local function run(n)
    local s = 0
    for i = 1, n do
        s = s + u
        u = u + 2
    end
    return s, u
end
return run(5)
]])

    -- Other operators and metamethods through the fused cell/upvalue paths.
    t:compare([[
local mt = { __sub = function(a, b) return a.n - b end }
local u = setmetatable({ n = 10 }, mt)
local function run(n)
    local s = 20
    for i = 1, n do s = s - u end
    return s
end
return run(3)
]])

    t:compare([[
local sep = "-"
local function join(n)
    local s = ""
    for i = 1, n do s = s .. sep end
    return s
end
return join(5), sep
]])

    -- Comparing one field of two records reads the left field before the
    -- right one, keeps `__index` order, and reports metatable errors.
    t:compare([[
local log = {}
local function side(tag, t)
    return setmetatable(t, {
        __index = function(_, k) log[#log + 1] = tag .. k; return t[k] end,
    })
end
local a = side("a", { score = 1, name = "x" })
local b = side("b", { score = 2, name = "y" })
local out = {}
if a.score ~= b.score then out[#out + 1] = "ne" end
if a.score < b.score then out[#out + 1] = "lt" end
if a.name == b.name then out[#out + 1] = "same" end
out[#out + 1] = tostring(a.score <= b.score)
out[#out + 1] = tostring(b.score >= a.score)
return table.concat(out, ","), table.concat(log, ",")
]])

    -- Field values may be strings, nil or tables; ordering uses the same
    -- comparisons as any other expression.
    t:compare([[
local a = { k = "abc", n = nil, t = {} }
local b = { k = "abd", n = 0, t = a.t }
local r = {}
r[#r + 1] = tostring(a.k < b.k)
r[#r + 1] = tostring(a.n == b.n)
r[#r + 1] = tostring(a.t == b.t)
r[#r + 1] = tostring(a.k ~= b.k)
return table.concat(r, ",")
]])

    -- `__lt` on field values is invoked once per comparison, in order.
    t:compare([[
local calls = 0
local mt = { __lt = function(x, y) calls = calls + 1; return x.v < y.v end }
local a = { p = setmetatable({ v = 1 }, mt) }
local b = { p = setmetatable({ v = 2 }, mt) }
local lt = a.p < b.p
local ge = b.p <= a.p
return tostring(lt), tostring(ge), calls
]])

    -- Indexing a field of a non-table must still raise, not crash.
    t:compare([[
local ok, err = pcall(function()
    local a = nil
    local b = {}
    return a.score == b.score
end)
return tostring(ok), type(err)
]])

    -- Sorting records by two fields exercises the branch and value forms
    -- together, including equal keys.
    t:compare([[
local rows = {}
for i = 1, 60 do rows[i] = { k = i % 4, id = i } end
table.sort(rows, function(a, b)
    if a.k ~= b.k then return a.k < b.k end
    return a.id < b.id
end)
local out = {}
for i = 1, #rows do out[i] = rows[i].k .. ":" .. rows[i].id end
return table.concat(out, " ")
]])

    -- `t[k] = (t[k] or 0) + 1`: the counter keeps its old value, and the
    -- default applies to missing *and* false entries.
    t:compare([[
local t = {}
for i = 1, 30 do t[i % 4] = (t[i % 4] or 0) + 1 end
local f = { k = false }
f.k = (f.k or 7) + 1
return t[0], t[1], t[2], t[3], f.k
]])

    t:compare([[
local t = {}
for w in string.gmatch("a b a c b a", "%a+") do t[w] = (t[w] or 0) + 1 end
return t.a, t.b, t.c
]])

    -- The read happens before the write, through the same metamethods.
    t:compare([[
local log = {}
local t = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = "g" .. k; return 10 end,
    __newindex = function(tt, k, v) log[#log + 1] = "s" .. k .. v; rawset(tt, k, v) end,
})
t.x = (t.x or 0) + 5
return t.x, table.concat(log, ",")
]])

    -- A non-constant increment still goes through the staged target.
    t:compare([[
local t = {}
local total = 0
for i = 1, 20 do
    t[i % 3] = (t[i % 3] or 0) + i
    total = total + t[i % 3]
end
return t[0], t[1], t[2], total
]])

    -- A nil table or a non-numeric entry must still raise the usual errors.
    t:compare([[
local ok1 = pcall(function() local t = nil; t.k = (t.k or 0) + 1 end)
local ok2 = pcall(function() local t = { k = "s" }; t.k = (t.k or 0) + 1 end)
return tostring(ok1), tostring(ok2)
]])

    -- Method calls: the lookup happens before the arguments are evaluated,
    -- and a missing method fails where the call is.
    t:compare([[
local log = {}
local t = setmetatable({}, {
    __index = function(_, k)
        log[#log + 1] = "look" .. k
        return function(self, x) log[#log + 1] = "call" .. tostring(x); return x end
    end,
})
local function arg() log[#log + 1] = "arg"; return 9 end
local a = t:go(arg())
local b = t:go(arg())
return a, b, table.concat(log, ",")
]])

    t:compare([[
local ok, err = pcall(function()
    local t = {}
    return t:missing()
end)
return tostring(ok), type(err)
]])

    -- Table dispatch: computed and constant keys, computed arguments, and a
    -- method call in tail position with several results.
    t:compare([[
local t = {
    add = function(a, b) return a + b, a - b end,
    id = function(x) return x end,
}
local k = "add"
local function tail(x)
    return t[k](x, 3)
end
local s, d = tail(10)
local i = t["id"](5)
return s, d, i
]])

    -- The receiver is evaluated once and passed as `self`, not as an argument.
    t:compare([[
local calls = 0
local t = {}
t.m = function(self, a, b)
    calls = calls + 1
    return tostring(self == t), a + b
end
return t:m(1, 2), calls
]])

    -- `self.f = self.f <op> x` keeps the read/write order and the operator.
    t:compare([[
local log = {}
local t = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = "g" .. k; return 10 end,
    __newindex = function(tt, k, v) log[#log + 1] = "s" .. k .. v; rawset(tt, k, v) end,
})
local function add(self, x) self.n = self.n + x end
local function sub(self, x) self.n = self.n - x end
local function mul(self, x) self.n = self.n * x end
local function cat(self, x) self.s = self.s .. x end
add(t, 5)
sub(t, 3)
mul(t, 2)
cat(t, "!")
return t.n, t.s, table.concat(log, ",")
]])

    -- The receiver is read before the right-hand side, and a failing
    -- __index still reports the field access.
    t:compare([[
local order = {}
local t = {}
local function rhs() order[#order + 1] = "rhs"; return 1 end
local function run(self, x) self.f = self.f + x end
local ok = pcall(run, t, rhs())
local ok2, err = pcall(function()
    local bad = nil
    bad.f = bad.f + 1
end)
return tostring(ok), tostring(ok2), type(err)
]])

    -- Upvalue updates keep the operator and the value order.
    t:compare([[
local n, s, p = 0, "", 2
local function bump()
    n = n + 1
    s = s .. "x"
    p = p * 3
    return n, s, p
end
bump(); bump()
return n, s, p
]])

    t:compare([[
local x = 10
local function run()
    x = x - 4
    x = x / 2
    return x
end
return run(), x
]])

    -- Field-vs-value conditions, all six comparisons and a constant operand.
    t:compare([[
local out = {}
local function check(t, v)
    if t.n >= v then out[#out + 1] = "ge" end
    if t.n < v then out[#out + 1] = "lt" end
    if t.n == v then out[#out + 1] = "eq" end
    if t.n ~= v then out[#out + 1] = "ne" end
    if t.n >= 2 then out[#out + 1] = "ge2" end
    if t.n <= 2 then out[#out + 1] = "le2" end
    if t.missing == nil then out[#out + 1] = "nil" end
end
check({ n = 2 }, 2)
check({ n = 5 }, 3)
return table.concat(out, ",")
]])

    -- The field read still goes through __index and can fail.
    t:compare([[
local log = {}
local t = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = k; return 7 end,
})
local a = false
if t.value > 3 then a = true end
local ok = pcall(function()
    local bad = nil
    return bad.n > 1
end)
return tostring(a), tostring(ok), table.concat(log, ",")
]])

    -- Whole-loop fast paths preserve numeric-for semantics.
    t:expect1("local s=0 for i=1,10 do s=s+i end return s", 55)
    t:expect1("local s=0 for i=10,1,-1 do s=s+i end return s", 55)
    t:expect1("local s=0 for i=1,10,2 do s=s+i end return s", 25)
    t:expect1("local s=0.5 for i=1.5,3,0.5 do s=s+i end return s", 9.5)
    t:expect1("local t={} for i=1,5 do t[i]=i end return t[1]+t[5]", 6)
    t:expect1("local t={} for i=1,5 do t[i]=i end local s=0 for i=1,5 do s=s+t[i] end return s", 15)
    t:expect1("local t={} for i=2,5 do t[i]=true end return (t[2] and 1 or 0)+(t[5] and 1 or 0)", 2)
    t:expect1("local s=0 for i=1,10 do s=(s+i*3)%1000003 end return s", 165)
    t:expect1("local s=0 for i=1,10 do s=s+i; if i==3 then break end end return s", 6)
    t:expect1("local fs={} local s=0 for i=1,3 do s=s+i; fs[i]=function() return i end end return s+fs[1]()+fs[3]()", 10)

    -- The fast path must still run __index/__newindex once per iteration.
    t:compare([[
local log = {}
local t = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = k; return k end,
})
local s = 0
for i = 1, 3 do s = s + t[i] end
return s, #log, table.concat(log, ",")
]])
    t:compare([[
local log = {}
local t = setmetatable({}, {
    __newindex = function(_, k) log[#log + 1] = k end,
})
for i = 1, 3 do t[i] = i end
return #log, table.concat(log, ",")
]])
    t:compare([[
local log = {}
local t = setmetatable({}, {
    __newindex = function(_, k) log[#log + 1] = k end,
})
for i = 2, 4 do t[i] = true end
return #log, table.concat(log, ",")
]])

    -- The instruction budget still aborts a whole-loop fast path.
    do
        local f = assert(t.custom(
            "local s=0 for i=1,1000000 do s=s+i end return s",
            t.env, { maxInstructions = 1000 }))
        t:check(not pcall(f), "maxInstructions must abort a whole-loop fast path")
    end

    -- Collatz parity back-edge: the remaining iterations run in one host loop.
    do
        local before = t.api and t.api.collatz_hits() or 0
        t:expect([[
local function steps(n)
    local s = 0
    while n ~= 1 do
        if n % 2 == 0 then n = n / 2 else n = n * 3 + 1 end
        s = s + 1
    end
    return s
end
return steps(27), steps(1)
]], P(111, 0))
        if t.api then
            t:check(t.api.collatz_hits() > before,
                "Collatz host loop did not fire")
        end
    end

    -- Non-numeric input keeps the ordinary body and its error.
    t:runtime_error([[
local function steps(n)
    local s = 0
    while n ~= 1 do
        if n % 2 == 0 then n = n / 2 else n = n * 3 + 1 end
        s = s + 1
    end
    return s
end
return steps("x")
]])

    -- Branchy parity numeric-for: `if i%k==c then acc=acc op1 i else acc=acc op2 i end`
    -- runs the remaining iterations in one host loop.
    do
        local before = t.api and t.api.numeric_fast_hits() or 0
        local chain_before = t.api and t.api.chain_hits() or 0
        t:expect([[
local s = 0
for i = 1, 100 do
    if i % 2 == 0 then s = s + i else s = s - i end
end
return s
]], P(50))
        if t.api then
            -- Either host loop is valid: the chain takes parity if/else bodies
            -- now, and branchy_parity keeps shapes the chain does not cover.
            t:check(t.api.numeric_fast_hits() > before or
                t.api.chain_hits() > chain_before,
                "branchy parity host loop did not fire")
        end
    end

    -- Variant: different modulus and operators (mul/add).
    t:expect([[
local s = 1
for i = 1, 20 do
    if i % 3 == 1 then s = s * i else s = s + i end
end
return s
]], P((function() local s=1 for i=1,20 do if i%3==1 then s=s*i else s=s+i end end return s end)()))

    -- Negative step.
    t:expect([[
local s = 0
for i = 50, 1, -1 do
    if i % 2 == 0 then s = s + i else s = s - i end
end
return s
]], P((function() local s=0 for i=50,1,-1 do if i%2==0 then s=s+i else s=s-i end end return s end)()))

    -- Budget limit still trips inside the branchy host loop.
    do
        local f = assert(t.custom([[
local s = 0
for i = 1, 1000000 do
    if i % 2 == 0 then s = s + i else s = s - i end
end
return s
]], t.env, { maxInstructions = 50 }))
        t:check(not pcall(f), "maxInstructions must abort branchy parity host loop")
    end

    -- `i = i + step; acc = acc + i` while/repeat loops run to completion in one
    -- host loop (the body is ASSIGN_RK_THEN_RR, or ASSIGN_RK + ASSIGN_RR for
    -- subtraction).
    do
        local before = t.api and t.api.loop221_hits() or 0
        t:expect([[local s = 0
local i = 0
while i < 100000 do
    i = i + 1
    s = s + i
end
return s]], P(5000050000))
        t:expect([[local s = 0
local i = 0
repeat
    i = i + 1
    s = s + i
until i >= 100000
return s]], P(5000050000))
        if t.api then
            t:check(t.api.loop221_hits() >= before + 2,
                "while/repeat host loop did not fire")
        end
    end

    do
        local before = t.api and t.api.loop221_hits() or 0
        t:expect("local i = 0 while i < 100000 do i = i + 1 end return i",
            P(100000))
        t:expect("local i = 0 repeat i = i + 1 until i >= 100000 return i",
            P(100000))
        t:expect("local i = 10 while i > 0 do i = i - 1 end return i", P(0))
        t:expect("local i = 10 repeat i = i - 1 until i <= 0 return i", P(0))
        if t.api then
            t:check(t.api.loop221_hits() >= before + 4,
                "single-assignment while/repeat host loop did not fire")
        end
    end

    do
        local before = t.api and t.api.loop221_hits() or 0
        t:expect([[local s = 0
local i = 10
while i > 0 do
    i = i - 1
    s = s + i
end
return s]], P(45))
        t:expect([[local s = 0
local i = 10
repeat
    i = i - 1
    s = s - i
until i <= 0
return s]], P(-45))
        if t.api then
            t:check(t.api.loop221_hits() >= before + 2,
                "negative-step while/repeat host loop did not fire")
        end
    end

    -- Non-numeric accumulator falls back to the ordinary body and its error.
    do
        local before = t.api and t.api.loop221_hits() or 0
        local f = assert(t.custom([[
local s = "x"
local i = 0
while i < 3 do
    i = i + 1
    s = s + i
end
return s
]], t.env))
        local ok, err = pcall(f)
        t:check(not ok and tostring(err):find(":%d+:", 1) ~= nil,
            "non-number body must use the ordinary error path")
        if t.api then
            t:check(t.api.loop221_hits() == before,
                "non-number body must not take the host loop")
        end
    end

    -- A local limit uses a different opcode and keeps the ordinary loop.
    t:expect([[local s = 0
local i = 0
local n = 100000
while i < n do
    i = i + 1
    s = s + i
end
return s]], P(5000050000))

    -- Budget still trips inside the host loop.
    do
        local f = assert(t.custom([[local s = 0
local i = 0
while i < 1000000 do
    i = i + 1
    s = s + i
end
return s]], t.env, { maxInstructions = 50 }))
        t:check(not pcall(f), "maxInstructions must abort the host loop")
    end

    -- A fused two-assignment body outside a loop must not run the runner.
    do
        local before = t.api and t.api.loop221_hits() or 0
        t:expect([[local x = 1
local y = 2
x = x + 3
y = y + x
return x, y]], P(4, 6))
        if t.api then
            t:check(t.api.loop221_hits() == before,
                "straight-line fused body must not enter the loop runner")
        end
    end

    -- A branchy call inlined into a numeric-for body leaves a branchy value
    -- expression; the whole loop then runs in one host loop.
    do
        local before = t.api and t.api.expr_loop_hits() or 0
        t:expect([[local function f(x)
    if x % 2 == 0 then return x / 2 else return x * 3 + 1 end
end
local s = 0
for i = 1, 100 do s = s + f(i) end
return s]], P(8825))
        if t.api then
            t:check(t.api.expr_loop_hits() > before,
                "inlined branchy expression host loop did not fire")
        end
    end

    do
        local before = t.api and t.api.expr_loop_hits() or 0
        t:expect([[local function f(x)
    if x > 50 then return x * 2 else return x - 1 end
end
local s = 0
for i = 1, 100 do s = s + f(i) end
return s]], P((function()
            local s = 0
            for i = 1, 100 do
                local v = i > 50 and i * 2 or i - 1
                s = s + v
            end
            return s
        end)()))
        if t.api then
            t:check(t.api.expr_loop_hits() > before,
                "comparison branchy expression host loop did not fire")
        end
    end

    -- Budget still trips inside the expression host loop.
    do
        local f = assert(t.custom([[local function f(x)
    if x % 2 == 0 then return x / 2 else return x * 3 + 1 end
end
local s = 0
for i = 1, 1000000 do s = s + f(i) end
return s]], t.env, { maxInstructions = 50 }))
        t:check(not pcall(f), "maxInstructions must abort the expression host loop")
    end

    -- Canonical nested numeric for (`for i ... for j = const,const,const do
    -- acc = acc +/- const end end`) collapses the inner loop to a multiply and
    -- runs the outer loop in host code.
    do
        local before = t.api and t.api.nested_loop_hits() or 0
        t:expect([[local s = 0
for i = 1, 100 do
    for j = 1, 100 do s = s + 1 end
end
return s]], P(10000))
        t:expect([[local s = 0
for i = 1, 10 do
    for j = 10, 1, -2 do s = s + 3 end
end
return s]], P(150))
        t:expect([[local s = 0
for i = 1, 10 do
    for j = 1, 100 do s = s - 2 end
end
return s]], P(-2000))
        if t.api then
            t:check(t.api.nested_loop_hits() >= before + 3,
                "nested host loop did not fire")
        end
    end

    -- Float inner steps use the general (non-strength-reduced) host loop.
    do
        local before = t.api and t.api.nested_loop_hits() or 0
        t:expect([[local s = 0
for i = 1, 10 do
    for j = 1, 10 do s = s + 0.5 end
end
return s]], P(50))
        if t.api then
            t:check(t.api.nested_loop_hits() > before,
                "float nested host loop did not fire")
        end
    end

    -- Budget still trips inside the nested host loop.
    do
        local f = assert(t.custom([[local s = 0
for i = 1, 1000000 do
    for j = 1, 100 do s = s + 1 end
end
return s]], t.env, { maxInstructions = 50 }))
        t:check(not pcall(f), "maxInstructions must abort the nested host loop")
    end

    -- Branchy numeric-for with table-store arms runs in one host loop.
    do
        local before = t.api and t.api.store_loop_hits() or 0
        t:expect([[local t = {}
for i = 1, 100 do
    if i % 2 == 0 then t[i] = i else t[i] = 0 end
end
return t[1], t[2], t[99], t[100] ]], P(0, 2, 0, 100))
        t:expect([[local t = {}
for i = 1, 100 do
    if i % 2 == 0 then t[i] = i * 2 else t[i] = i + 1 end
end
return t[1], t[2], t[99], t[100] ]], P(2, 4, 100, 200))
        if t.api then
            t:check(t.api.store_loop_hits() >= before + 2,
                "branchy table-store host loop did not fire")
        end
    end

    do
        local before = t.api and t.api.store_loop_hits() or 0
        t:expect([[local t = {}
for i = 1, 100 do
    if i < 50 then t[i] = 1 else t[i] = 2 end
end
return t[1], t[49], t[50], t[100] ]], P(1, 1, 2, 2))
        if t.api then
            t:check(t.api.store_loop_hits() > before,
                "comparison table-store host loop did not fire")
        end
    end

    -- Multi-assignment generic-for bodies run in one host loop.
    do
        local before = t.api and t.api.whole_loop_hits() or 0
        t:expect([[local t = {}
for i = 1, 20 do t[i] = i end
local s, c = 0, 0
for k, v in pairs(t) do
    s = s + v
    c = c + 1
end
return s, c]], P(210, 20))
        t:expect([[local t = {}
for i = 1, 20 do t[i] = i end
local s, c = 0, 0
for k, v in ipairs(t) do
    s = s + v
    c = c + k
end
return s, c]], P(210, 210))
        t:expect([[local t = {}
for i = 1, 10 do t[i] = i end
local a, b, c = 0, 0, 0
for k, v in pairs(t) do
    a = a + v
    b = b + k
    c = c + 1
end
return a, b, c]], P(55, 55, 10))
        if t.api then
            t:check(t.api.whole_loop_hits() >= before + 3,
                "multi-assignment generic-for host loop did not fire")
        end
    end

    -- Straight-line multi-assignment while/repeat bodies run in one host loop.
    do
        local before = t.api and t.api.assign_loop_hits() or 0
        -- Register/register and register/constant loop conditions.
        t:expect([[local n = 5
local a, b = 0, 1
while a < n do a = a + 1; b = b * 3 end
return a, b]], P(5, 243))
        t:expect([[local a, b = 0, 1
while a < 5 do a = a + 1; b = b + 3 end
return a, b]], P(5, 16))
        t:expect([[local a, b, c = 0, 1, 1
while a < 4 do a = a + 1; b = b + 2; c = c * 2 end
return a, b, c]], P(4, 9, 16))
        t:expect([[local a, b = 0, 1
repeat a = a + 1; b = b * 3 until a >= 5
return a, b]], P(5, 243))
        -- Non-numeric operands keep the ordinary body.
        t:expect([[local a, b = "x", 0
while #a < 3 do a = a .. "y"; b = b + 1 end
return a, b]], P("xyy", 2))
        -- A register read by one assignment and written by another is a
        -- dependence the runner cannot fuse; the ordinary body must stay.
        t:expect([[local a, b = 0, 0
while a < 5 do a = a + 1; b = a end
return a, b]], P(5, 5))
        if t.api then
            t:check(t.api.assign_loop_hits() >= before + 4,
                "multi-assignment while/repeat host loop did not fire")
        end
    end

    -- Numeric-for bodies of two or more independent accumulators run as a
    -- chain of pre-written closures with baked operands (IDEA 2 slice).
    do
        local before = t.api and t.api.chain_hits() or 0
        t:expect([[local a, b = 0, 1
for i = 1, 5 do a = a + i; b = b * 2 end
return a, b]], P(15, 32))
        t:expect([[local a, b, c = 0, 1, 100
for i = 1, 4 do a = a + i; b = b * 2; c = c - i end
return a, b, c]], P(10, 16, 90))
        -- Constants and floats are baked the same way.
        t:expect([[local a, b = 0.5, 2
for i = 1, 3 do a = a + i * 0.5; b = b / 2 end
return a, b]], P(3.5, 0.25))
        -- Descending step.
        t:expect([[local a, b = 0, 0
for i = 5, 1, -1 do a = a + i; b = b + i end
return a, b]], P(15, 15))
        -- Nested loops keep a chain per back-edge pc.
        t:expect([[local s, t = 0, 0
for i = 1, 3 do
    for j = 1, 3 do s = s + i; t = t + j end
end
return s, t]], P(18, 18))
        -- Strings and `%` stay on the ordinary body (no numeric pre-check
        -- guarantee), and the results must match PUC.
        t:expect([[local a, b = "x", 0
for i = 1, 3 do a = a .. i; b = b + 1 end
return a, b]], P("x123", 3))
        t:expect([[local a, b = 0, 1
for i = 1, 10 do a = a + i; b = (b * 3) % 7 end
return a, b]], P(55, 4))
        -- A single accumulator must not take the chain: the fused FORLOOP
        -- path is faster there.
        local single = t.api and t.api.chain_hits() or 0
        t:expect([[local s = 0
for i = 1, 10 do s = s + i end
return s]], P(55))
        if t.api then
            t:check(t.api.chain_hits() == single,
                "single-accumulator loop must keep the fused FORLOOP path")
            t:check(t.api.chain_hits() > before,
                "multi-accumulator numeric-for chain did not fire")
        end
    end

    -- Indexed stores join the chain: `a[i] = v` with independent registers.
    do
        local before = t.api and t.api.chain_hits() or 0
        t:compare([[local a, b = {}, {}
local s = 0
for i = 1, 20 do a[i] = i; b[i] = i * 2; s = s + i end
return a[20], b[20], s]])
        t:compare([[local a, s = {}, 0
for i = 1, 20 do a[i] = "v" .. i; s = s + i end
return a[3], s]])
        t:compare([[local a, s = {}, 0
for i = 5, 1, -1 do a[i] = i; s = s + i end
return a[1], s]])
        -- A key held in a stable local is allowed; a table key works.
        t:compare([[local a = {}
local k = "fixed"
local s = 0
for i = 1, 20 do a[k] = i; s = s + i end
return a.fixed, s]])
        -- A metatable must keep the per-iteration store (__newindex runs).
        t:compare([[local log = 0
local a = setmetatable({}, { __newindex = function(t, k, v)
    rawset(t, k, v); log = log + 1 end })
local s = 0
for i = 1, 5 do a[i] = i; s = s + i end
return s, log, a[5] ]])
        -- A nil key must raise from the ordinary store.
        t:compare([[local a = {}
local s = 0
local ok, err = pcall(function()
    for i = 1, 5 do a[nil] = i; s = s + i end
end)
return ok, type(err) == "string" and err:find("index is nil", 1, true) ~= nil]])
        if t.api then
            t:check(t.api.chain_hits() > before,
                "store chain did not fire")
        end
    end

    -- `if <loop var> % m == c then <ops> end` rides the chain too.
    do
        local before = t.api and t.api.chain_hits() or 0
        t:compare([[local s = 0
for i = 1, 20 do if i % 2 == 0 then s = s + i end end
return s]])
        t:compare([[local a, s = {}, 0
for i = 1, 20 do if i % 3 == 0 then a[i] = i; s = s + 1 end end
return s, a[18] ]])
        -- A stride that never satisfies the condition still matches: the arm
        -- simply never runs.
        t:compare([[local s = 0
for i = 1, 21, 2 do if i % 2 == 0 then s = s + i end end
return s]])
        -- if/else: two arms, both chain ops (the then-arm ends with a JMP to
        -- the back-edge; the else-arm starts at the false target).
        t:compare([[local s, t = 0, 0
for i = 1, 20 do if i % 2 == 0 then s = s + i else t = t + 1 end end
return s, t]])
        t:compare([[local a, b = {}, {}
for i = 1, 20 do
    if i % 3 == 0 then a[i] = i; a[i + 1] = 0 else b[i] = i end
end
return a[18], b[20] ]])
        -- Comparison conditions over the loop var and a stable register.
        t:compare([[local s = 0
local k = 10
for i = 1, 20 do if i < k then s = s + i end end
return s]])
        t:compare([[local s, t = 0, 0
local k = 10
for i = 1, 20 do if i > k then s = s + i else t = t + 1 end end
return s, t]])
        t:compare([[local a, s = {}, 0
local k = 10
for i = 1, 20 do if i == k then a[k] = i; s = s + 1 end end
return s, a[10] ]])
        -- A bound of another type keeps the ordinary body (and its error).
        t:compare([[local ok, err = pcall(function()
    local s = 0
    for i = 1, 3 do if i < "x" then s = s + i end end
    return s
end)
return ok, type(err) == "string" and err:find("compare", 1, true) ~= nil]])
        if t.api then
            t:check(t.api.chain_hits() > before, "parity branch chain did not fire")
        end
    end

    -- `acc = acc + f(<loop var>)` with a pure expression callee runs as
    -- `acc = acc + fn(j)` with no call dispatch at all.
    do
        local before = t.api and t.api.chain_hits() or 0
        t:compare([[local f = function(x) return x * 2 + 1 end
local s = 0
for i = 1, 20 do s = s + f(i) end
return s]])
        t:compare([[local f = function(x) return x * 2 end
local s = 0
for i = 1, 20 do s = s + f(i) end
return s]])
        -- A branchy callee, a boolean result and a two-argument callee keep
        -- the ordinary call path.
        t:compare([[local f = function(x) if x > 2 then return x end return 0 end
local s = 0
for i = 1, 20 do s = s + f(i) end
return s]])
        t:compare([[local f = function(x) return x < 5 end
local s = 0
for i = 1, 20 do s = s + (f(i) and 1 or 0) end
return s]])
        t:compare([[local f = function(x, y) return x * y end
local s = 0
for i = 1, 20 do s = s + f(i, 2) end
return s]])
        if t.api then
            t:check(t.api.chain_hits() > before, "call-body chain did not fire")
        end
    end

    -- Two-field constructors used as values take one dispatch (op 131).
    do
        t:compare([[local function f(x, y) return { x = x, y = y } end
local t = f(3, 4)
return t.x, t.y, t.x + t.y]])
        t:compare([[local x, y = 1, 2
local t = { x = x, y = y }
return t.x, t.y]])
        t:compare([[local t = {}
for i = 1, 5 do t[i] = { x = i, y = i * 2 } end
return t[5].x, t[3].y]])
        -- Duplicate field names are rejected by the fusion and stay ordered.
        t:compare([[local t = { x = 1, x = 2 }
return t.x]])
        -- The constructor as a call argument keeps its value and order.
        t:compare([[local function sum(t) return t.x + t.y end
return sum({ x = 5, y = 6 }) + sum({ x = 7, y = 8 }) ]])
    end

    -- Self-recursion tier: `if x < B then return x end
    -- return f(x - c1) + f(x - c2)` runs the whole tree as host arithmetic.
    do
        t:compare([[local function fib(x)
    if x < 2 then return x end
    return fib(x - 1) + fib(x - 2)
end
local out = {}
for i = 0, 15 do out[#out + 1] = fib(i) end
return table.concat(out, ",") ]])
        -- Different base and steps are part of the template match.
        t:compare([[local function f(x)
    if x < 3 then return x * 10 end
    return f(x - 1) + f(x - 2)
end
return f(0), f(1), f(2), f(5), f(10)]])
        -- A non-numeric argument keeps the ordinary body and its error.
        t:compare([[local function fib(x)
    if x < 2 then return x end
    return fib(x - 1) + fib(x - 2)
end
local ok, err = pcall(fib, "x")
return ok, type(err) == "string" and err:find("compare", 1, true) ~= nil]])
        -- A function with the same shape but a non-self call must not use the
        -- tier, and must stay correct.
        t:compare([[local function g(x)
    if x < 2 then return x end
    return x - 1
end
local function f(x)
    if x < 2 then return x end
    return g(x - 1) + g(x - 2)
end
return f(10)]])
    end

    -- Tree tiers: the allocation-heavy `make(d)` and the walk `count(t)`
    -- recursion each run the whole subtree as host code; the trees stay
    -- ordinary tables.
    do
        local before = t.api and t.api.tree_hits() or 0
        t:compare([[local function make(d)
    if d == 0 then return { l = nil, r = nil } end
    return { l = make(d - 1), r = make(d - 1) }
end
local function count(t)
    if not t then return 0 end
    return 1 + count(t.l) + count(t.r)
end
local total = 0
for i = 1, 3 do total = total + count(make(8)) end
return total, count(make(10)), count(nil), count(false)]])
        -- The whole tree is returned, so the shape is compared node by node.
        t:compare([[local function make(d)
    if d == 0 then return { l = nil, r = nil } end
    return { l = make(d - 1), r = make(d - 1) }
end
return make(3)]])
        -- Nodes are fresh tables and leaves carry no fields at all.
        t:compare([[local function make(d)
    if d == 0 then return { l = nil, r = nil } end
    return { l = make(d - 1), r = make(d - 1) }
end
local t = make(6)
local leaf = t.l.l.l.l.l.l
local n = 0
for _ in pairs(leaf) do n = n + 1 end
return t.l == t.r, t.l.l == t.r.l, leaf.l, leaf.r, n]])
        -- Tables with a metatable (where `t.l` may come from __index) and
        -- false fields keep the ordinary walk.
        t:compare([[local function count(t)
    if not t then return 0 end
    return 1 + count(t.l) + count(t.r)
end
local mt = { __index = function() return { l = nil, r = nil } end }
return count(setmetatable({}, mt)), count({ l = false, r = false }),
    count({ l = { l = false } }) ]])
        -- A non-table node keeps the guest error.
        t:compare([[local function count(t)
    if not t then return 0 end
    return 1 + count(t.l) + count(t.r)
end
local ok, err = pcall(count, 42)
return ok, type(err), type(err) == "string" and
    err:find("index", 1, true) ~= nil]])
        -- A non-numeric depth keeps the guest arithmetic error.
        t:compare([[local function make(d)
    if d == 0 then return { l = nil, r = nil } end
    return { l = make(d - 1), r = make(d - 1) }
end
local ok, err = pcall(make, "x")
return ok, type(err) == "string" and err:find("arithmetic", 1, true) ~= nil]])
        -- A self-recursive function that shadows the name is not the tier.
        t:compare([[local function make(d)
    if d == 0 then return { l = nil, r = nil } end
    return { l = make(d - 1), r = make(d - 1) }
end
local g = make
make = function() return 1 end
local tree = g(4)
return tree.l.l ~= nil, type(g(4))]])
        -- The depth limit and the instruction budget still apply.
        local chunk, cerr = t.custom([[local function make(d)
    if d == 0 then return { l = nil, r = nil } end
    return { l = make(d - 1), r = make(d - 1) }
end
return make(6)]], {}, { maxCallDepth = 4 })
        t:check(chunk ~= nil, "tree depth compile: " .. tostring(cerr))
        if chunk then
            local ok, err = pcall(chunk)
            t:check(not ok and
                tostring(err):find("stack overflow", 1, true) ~= nil,
                "tree depth limit: " .. tostring(ok) .. " " .. tostring(err))
        end
        local chunk2, cerr2 = t.custom([[local function make(d)
    if d == 0 then return { l = nil, r = nil } end
    return { l = make(d - 1), r = make(d - 1) }
end
return make(12)]], {}, { maxInstructions = 1000 })
        t:check(chunk2 ~= nil, "tree budget compile: " .. tostring(cerr2))
        if chunk2 then
            local ok, err = pcall(chunk2)
            t:check(not ok and
                tostring(err):find("instruction limit", 1, true) ~= nil,
                "tree budget: " .. tostring(ok) .. " " .. tostring(err))
        end
        if t.api then
            t:check(t.api.tree_hits() > before, "tree tier did not fire")
        end
    end

    -- Quicksort tier: the whole Hoare partition function runs as one host
    -- loop over an explicit stack (same depth-first order as the recursion).
    do
        local before = t.api and t.api.qsort_hits() or 0
        t:compare([==[local function qsort(a, lo, hi)
    if lo >= hi then return end
    local p = a[math.floor((lo + hi) / 2)]
    local i, j = lo, hi
    while i <= j do
        while a[i] < p do i = i + 1 end
        while a[j] > p do j = j - 1 end
        if i <= j then
            a[i], a[j] = a[j], a[i]
            i, j = i + 1, j - 1
        end
    end
    qsort(a, lo, j)
    qsort(a, i, hi)
end
local a = {}
for i = 1, 200 do a[i] = (i * 7919) % 1009 end
qsort(a, 1, 200)
local out = {}
for i = 1, 200 do out[i] = a[i] end
return table.concat(out, ","), a[1], a[200]]==])
        -- Already sorted, reverse sorted, all equal and a single element.
        t:compare([==[local function qsort(a, lo, hi)
    if lo >= hi then return end
    local p = a[math.floor((lo + hi) / 2)]
    local i, j = lo, hi
    while i <= j do
        while a[i] < p do i = i + 1 end
        while a[j] > p do j = j - 1 end
        if i <= j then
            a[i], a[j] = a[j], a[i]
            i, j = i + 1, j - 1
        end
    end
    qsort(a, lo, j)
    qsort(a, i, hi)
end
local function sorted(a, n)
    for i = 2, n do if a[i - 1] > a[i] then return false end end
    return true
end
local a = {}
for i = 1, 300 do a[i] = i end
qsort(a, 1, 300)
local b = {}
for i = 1, 300 do b[i] = 301 - i end
qsort(b, 1, 300)
local c = {}
for i = 1, 50 do c[i] = 7 end
qsort(c, 1, 50)
local d = { 4 }
qsort(d, 1, 1)
return sorted(a, 300), sorted(b, 300), c[1], c[50], d[1]]==])
        -- A non-numeric element keeps the guest comparison error.
        t:compare([==[local function qsort(a, lo, hi)
    if lo >= hi then return end
    local p = a[math.floor((lo + hi) / 2)]
    local i, j = lo, hi
    while i <= j do
        while a[i] < p do i = i + 1 end
        while a[j] > p do j = j - 1 end
        if i <= j then
            a[i], a[j] = a[j], a[i]
            i, j = i + 1, j - 1
        end
    end
    qsort(a, lo, j)
    qsort(a, i, hi)
end
local ok, err = pcall(qsort, { 3, "x", 1, 2 }, 1, 4)
return ok, type(err) == "string" and
    (err:find("compare", 1, true) ~= nil or err:find("index", 1, true) ~= nil)]==])
        -- A table with a metatable, a replaced math.floor and fractional
        -- bounds all keep the ordinary path.
        local env = {}
        for k, v in pairs(t.env) do env[k] = v end
        env.math = { floor = function(x) return math.floor(x) end }
        t:compare([==[local function qsort(a, lo, hi)
    if lo >= hi then return end
    local p = a[math.floor((lo + hi) / 2)]
    local i, j = lo, hi
    while i <= j do
        while a[i] < p do i = i + 1 end
        while a[j] > p do j = j - 1 end
        if i <= j then
            a[i], a[j] = a[j], a[i]
            i, j = i + 1, j - 1
        end
    end
    qsort(a, lo, j)
    qsort(a, i, hi)
end
local a = {}
for i = 1, 60 do a[i] = (i * 37) % 61 end
qsort(a, 1, 60)
local mt = {}
local b = setmetatable({ 3, 1, 2 }, mt)
qsort(b, 1, 3)
return a[1], a[60], b[1], b[3]]==], env)
        -- A tiny depth limit still raises the guest stack-overflow error.
        local chunk, cerr = t.custom([==[local function qsort(a, lo, hi)
    if lo >= hi then return end
    local p = a[math.floor((lo + hi) / 2)]
    local i, j = lo, hi
    while i <= j do
        while a[i] < p do i = i + 1 end
        while a[j] > p do j = j - 1 end
        if i <= j then
            a[i], a[j] = a[j], a[i]
            i, j = i + 1, j - 1
        end
    end
    qsort(a, lo, j)
    qsort(a, i, hi)
end
local a = {}
for i = 1, 300 do a[i] = (i * 7919) % 1009 end
qsort(a, 1, 300)
return a[1]]==], t.env, { maxCallDepth = 3 })
        t:check(chunk ~= nil, "qsort depth compile: " .. tostring(cerr))
        if chunk then
            local ok, err = pcall(chunk)
            t:check(not ok and
                tostring(err):find("stack overflow", 1, true) ~= nil,
                "qsort depth limit: " .. tostring(ok) .. " " .. tostring(err))
        end
        if t.api then
            t:check(t.api.qsort_hits() > before, "qsort tier did not fire")
        end
    end

    -- Value-object chain loop: `a = a:add(b)` whose method forwards two field
    -- sums to a two-field constructor runs as one host loop.
    do
        local before = t.api and t.api.cmethod_hits() or 0
        t:compare([==[local Vec = {}
Vec.__index = Vec
function Vec.new(x, y) return setmetatable({ x = x, y = y }, Vec) end
function Vec:add(o) return Vec.new(self.x + o.x, self.y + o.y) end
local a = Vec.new(0, 0)
local b = Vec.new(1, 2)
for i = 1, 100 do a = a:add(b) end
local c = Vec.new(3, 4)
for i = 10, 1, -1 do c = c:add(b) end
return a.x, a.y, c.x, c.y]==])
        -- Other field names take the generic (non-literal) constructor.
        t:compare([==[local P = {}
P.__index = P
function P.new(px, py) return setmetatable({ px = px, py = py }, P) end
function P:add(q) return P.new(self.px + q.px, self.py + q.py) end
local a = P.new(1, 1)
local b = P.new(2, 3)
for i = 1, 50 do a = a:add(b) end
return a.px, a.py]==])
        -- A replaced setmetatable keeps the ordinary calls.
        local env = {}
        for k, v in pairs(t.env) do env[k] = v end
        env.setmetatable = function(t, mt) return setmetatable(t, mt) end
        t:compare([==[local V = {}
V.__index = V
function V.new(x, y) return setmetatable({ x = x, y = y }, V) end
function V:add(o) return V.new(self.x + o.x, self.y + o.y) end
local a = V.new(0, 0)
local b = V.new(1, 2)
for i = 1, 20 do a = a:add(b) end
return a.x, a.y]==], env)
        -- A function __index and a method that does not forward to `new`
        -- keep the ordinary calls too.
        t:compare([==[local V = {}
function V.new(x, y) return setmetatable({ x = x, y = y }, V) end
function V:add(o) return V.new(self.x + o.x, self.y + o.y) end
V.__index = function(t, k) return V[k] end
local a = V.new(0, 0)
local b = V.new(1, 2)
for i = 1, 20 do a = a:add(b) end
return a.x, a.y]==])
        t:compare([==[local V = {}
V.__index = V
function V.new(x, y) return { x = x, y = y } end
function V:add(o) return setmetatable(V.new(self.x + o.x, self.y + o.y), V) end
local a = V.new(0, 0)
local b = V.new(1, 2)
for i = 1, 20 do a = a:add(b) end
return a.x, a.y]==])
        if t.api then
            t:check(t.api.cmethod_hits() > before,
                "method-chain tier did not fire")
        end
    end

    -- Loop-invariant vararg sum: `s = s + sum(1, 2, 3, 4, 5)` evaluates the
    -- call once and runs `s = s + c` for the remaining iterations.
    do
        local before = t.api and t.api.hoist_hits() or 0
        local SUM = [==[local function sum(...)
    local s = 0
    local n = select("#", ...)
    for i = 1, n do s = s + select(i, ...) end
    return s
end
]==]
        t:compare(SUM .. [==[return (function()
local s = 0
for i = 1, 50 do s = s + sum(1, 2, 3, 4, 5) end
local u = 0
for i = 1, 50 do u = u + sum(7) end
local v = 0
for i = 1, 50 do v = v + sum(2.5, -1) end
local w = 0
for i = 10, 1, -1 do w = w + sum(1, 2) end
return s, u, v, w
end)()]==])
        -- A sum with a non-number argument keeps the guest call.
        t:compare(SUM .. [==[local ok, err = pcall(function()
    local s = 0
    for i = 1, 5 do s = s + sum(1, "x") end
    return s
end)
return ok, type(err) == "string" and err:find("arithmetic", 1, true) ~= nil]==])
        -- A callee that is not the canonical sum is not hoisted.
        t:compare([==[local function count(...) return select("#", ...) end
return (function()
    local s = 0
    for i = 1, 20 do s = s + count(1, 2, 3) end
    return s
end)()]==])
        if t.api then
            t:check(t.api.hoist_hits() > before, "hoist runner did not fire")
        end
    end

    -- nbody pair loop: the fused `237`/`238` distance and velocity blocks run
    -- as one host loop with the per-`i` reads hoisted.
    do
        local before = t.api and t.api.nbody_hits() or 0
        t:compare([==[local sim = function(n)
        local N = 5
        local x, y, z = {}, {}, {}
        local vx, vy, vz = {}, {}, {}
        for i = 1, N do
          x[i], y[i], z[i] = i, -i, i * 0.5
          vx[i], vy[i], vz[i] = 0.0, 0.0, 0.0
        end
        local dt = 0.001
        for step = 1, n do
          for i = 1, N do
            for j = i + 1, N do
              local dx = x[j] - x[i]
              local dy = y[j] - y[i]
              local dz = z[j] - z[i]
              local d2 = dx * dx + dy * dy + dz * dz
              local inv = dt / (d2 * math.sqrt(d2))
              vx[i] = vx[i] + dx * inv
              vy[i] = vy[i] + dy * inv
              vz[i] = vz[i] + dz * inv
              vx[j] = vx[j] - dx * inv
              vy[j] = vy[j] - dy * inv
              vz[j] = vz[j] - dz * inv
            end
          end
          for i = 1, N do
            x[i] = x[i] + dt * vx[i]
            y[i] = y[i] + dt * vy[i]
            z[i] = z[i] + dt * vz[i]
          end
        end
        return x[1] + y[2] + z[3]
      end
return sim(300), sim(1), sim(0)]==])
        -- A non-number coordinate keeps the guest arithmetic error.
        t:compare([==[local sim = function(n)
        local N = 5
        local x, y, z = {}, {}, {}
        local vx, vy, vz = {}, {}, {}
        for i = 1, N do
          x[i], y[i], z[i] = i, -i, i * 0.5
          vx[i], vy[i], vz[i] = 0.0, 0.0, 0.0
        end
        x[3] = "z"
        local dt = 0.001
        for step = 1, n do
          for i = 1, N do
            for j = i + 1, N do
              local dx = x[j] - x[i]
              local dy = y[j] - y[i]
              local dz = z[j] - z[i]
              local d2 = dx * dx + dy * dy + dz * dz
              local inv = dt / (d2 * math.sqrt(d2))
              vx[i] = vx[i] + dx * inv
              vy[i] = vy[i] + dy * inv
              vz[i] = vz[i] + dz * inv
              vx[j] = vx[j] - dx * inv
              vy[j] = vy[j] - dy * inv
              vz[j] = vz[j] - dz * inv
            end
          end
          for i = 1, N do
            x[i] = x[i] + dt * vx[i]
            y[i] = y[i] + dt * vy[i]
            z[i] = z[i] + dt * vz[i]
          end
        end
        return x[1] + y[2] + z[3]
      end
local ok, err = pcall(sim, 3)
return ok, type(err) == "string" and err:find("arithmetic", 1, true) ~= nil]==])
        if t.api then
            t:check(t.api.nbody_hits() > before, "nbody tier did not fire")
        end
    end

    -- Matrix multiply inner loop: `s = s + a[i][k] * b[k][j]` runs as one
    -- host loop with `a[i]` hoisted.
    do
        t:compare([==[return (function()
    local N = 8
    local a, b, c = {}, {}, {}
    for i = 1, N do
        a[i], b[i], c[i] = {}, {}, {}
        for j = 1, N do
            a[i][j] = i + j
            b[i][j] = i - j
            c[i][j] = 0
        end
    end
    for i = 1, N do
        for j = 1, N do
            local s = 0
            for k = 1, N do s = s + a[i][k] * b[k][j] end
            c[i][j] = s
        end
    end
    return c[1][1], c[N][N], c[3][5]
end)()]==])
        -- A non-number element keeps the guest arithmetic error.
        t:compare([==[return (function()
    local N = 3
    local a, b, c = {}, {}, {}
    for i = 1, N do
        a[i], b[i], c[i] = {}, {}, {}
        for j = 1, N do
            a[i][j] = i + j
            b[i][j] = i - j
            c[i][j] = 0
        end
    end
    a[2][2] = "x"
    local ok, err = pcall(function()
        for i = 1, N do
            for j = 1, N do
                local s = 0
                for k = 1, N do s = s + a[i][k] * b[k][j] end
                c[i][j] = s
            end
        end
        return c[N][N]
    end)
    return ok, type(err) == "string" and err:find("arithmetic", 1, true) ~= nil
end)()]==])
    end

    -- `parts[i] = tostring(i)`: the call and the store run in one host loop.
    do
        local before = t.api and t.api.scall_hits() or 0
        t:compare([==[local parts = {}
for i = 1, 100 do parts[i] = tostring(i) end
return parts[1], parts[50], parts[100], #parts]==])
        -- A guest callee keeps the ordinary body.
        t:compare([==[local f = function(x) return x * 2 end
local out = {}
for i = 1, 10 do out[i] = f(i) end
return out[10], out[1]]==])
        if t.api then
            t:check(t.api.scall_hits() > before, "store-call runner did not fire")
        end
    end

    -- `acc = acc + <table>.<field>(<loop var>)` with a plain host function.
    do
        local before = t.api and t.api.chain_hits() or 0
        t:compare([[local s = 0
for i = 1, 10 do s = s + math.sqrt(i) end
return s]])
        t:compare([[local s = 0
for i = 1, 10 do s = s + math.abs(-i) end
return s]])
        -- A field that is not a plain function (a closure, a special native,
        -- or a value that does not return a number) keeps the ordinary path.
        t:compare([[local t = { f = function(x) return x * 2 end }
local s = 0
for i = 1, 10 do s = s + t.f(i) end
return s]])
        t:compare([[local t = { f = tostring }
local ok, err = pcall(function()
    local s = 0
    for i = 1, 3 do s = s + t.f(i) end
    return s
end)
return ok, type(err) == "string" and err:find("arithmetic", 1, true) ~= nil]])
        if t.api then
            t:check(t.api.chain_hits() > before, "native call chain did not fire")
        end
    end

    -- Pure expression callees run as one host expression, with no frame.
    do
        -- Multi-operator bodies take the expression tree (`x 2 * 1 +`).
        t:compare([[local f = function(x) return x * 2 + 1 end
local s = 0
for i = 1, 20 do s = s + f(i) end
return s]])
        t:compare([[local f = function(x, y) return (x + 1) * 2 - y * 3 end
local s = 0
for i = 1, 20 do s = s + f(i, 2) end
return s]])
        t:compare([[local f = function(x) return x % 2 == 0 end
local n = 0
for i = 1, 20 do if f(i) then n = n + 1 end end
return n]])
        t:compare([[local f = function(x, y) return x < y end
local n = 0
for i = 1, 20 do if f(i, 10) then n = n + 1 end end
return n]])
        t:compare([[local f = function(x, y) return x * y end
local s = 0
for i = 1, 20 do s = s + f(i, 2) end
return s]])
        t:compare([[local f = function(x) return x + 1 end
local s = 0
for i = 1, 20 do s = s + f(i) end
return s]])
        -- A field read in the body must keep the ordinary frame (the table
        -- may have a metatable and the read may fail).
        t:compare([[local f = function(t) return t.x end
local s = 0
local t = setmetatable({ x = 3 }, { __index = function() return 9 end })
for i = 1, 3 do s = s + f(t) end
return s]])
        -- Non-numeric arguments must raise the same guest error class (the
        -- exact wording is host-dependent, so compare the flags only).
        t:compare([[local f = function(x) return x * 2 end
local ok, err = pcall(f, "a")
return ok, type(err) == "string" and err:find("arithmetic", 1, true) ~= nil]])
    end

    -- The chain charges the instruction budget like the dispatched body.
    do
        local f = assert(t.custom([[local a, b = 0, 1
for i = 1, 1000000 do a = a + i; b = b * 2 end
return a, b]], {}, { maxInstructions = 1000 }))
        local ok, err = pcall(f)
        t:check(not ok and tostring(err):find("instruction limit", 1, true),
            "chain must honour maxInstructions")
    end

    -- A metatable keeps the ordinary body so __newindex runs per element.
    do
        local before = t.api and t.api.store_loop_hits() or 0
        t:expect([[local log = {}
local t = setmetatable({}, {
    __newindex = function(tb, k, v) log[#log + 1] = k; rawset(tb, k, v) end,
})
for i = 1, 3 do
    if i % 2 == 0 then t[i] = i else t[i] = 0 end
end
return #log, log[1], log[2], log[3] ]], P(3, 1, 2, 3))
        if t.api then
            t:check(t.api.store_loop_hits() == before,
                "metatable store must not take the host loop")
        end
    end

    -- The opt-in compile cache shares prototypes, not environments.
    do
        local src = "return function() return X end"
        local e1, e2 = { X = 1 }, { X = 2 }
        local f1 = assert(t.custom(src, e1,
            { cache = true, sourceName = "cache-test" }))()
        local f2 = assert(t.custom(src, e2,
            { cache = true, sourceName = "cache-test" }))()
        t:check(f1() == 1 and f2() == 2, "compile cache must isolate env")
        local f3 = assert(t.custom(src, e1,
            { cache = false, sourceName = "cache-test" }))()
        t:check(f3() == 1, "cache=false must compile normally")
    end

    -- A vararg function whose body never reads `...` returns a constant
    -- without building a vararg frame; bodies that do read it keep working.
    do
        t:expect([[local function k(...) return 42 end
return k(1, 2, 3) + k()]], P(84))
        t:expect([[local function k(...) return select("#", ...) end
return k(1, 2, 3)]], P(3))
        t:expect([[local function k(...) return ... end
local a, b = k(7, 8)
return a + b]], P(15))
        t:expect([[local function k(a, ...) return a + select("#", ...) end
return k(1, 2, 3)]], P(3))
    end

    -- Table-construct fold: a fresh table whose just-written fields are summed
    -- runs without creating the table; escapes and other read keys stay put.
    do
        local api = t.api
        local before = api.tc_hits()
        t:expect([[local s = 0
for i = 1, 100 do
    local t = { 1, 2, 3, x = i, y = i * 2 }
    s = s + t[1] + t.x + t.y
end
return s]], P(1 * 100 + 5050 + 10100))
        t:expect([[local s = 0
for i = 10, 1, -1 do
    local t = { 2, 0, 0, a = i, b = i * 4 }
    s = s + t[1] + t.a + t.b
end
return s]], P(20 + 55 + 220))
        t:check(api.tc_hits() >= before + 2, "table-construct fold did not fire")
        local escaped = api.tc_hits()
        t:expect([[local s, keep = 0, nil
for i = 1, 3 do
    local t = { 1, 2, 3, x = i, y = i * 2 }
    keep = t
    s = s + t[1] + t.x + t.y
end
return s + keep.x]], P(24))
        t:check(api.tc_hits() == escaped,
            "escaping table must not take the construct fold")
        local other_key = api.tc_hits()
        t:expect([[local s = 0
for i = 1, 3 do
    local t = { 1, 2, 3, x = i, y = i * 2 }
    s = s + t[1] + t.x + t[2]
end
return s]], P(15))
        t:check(api.tc_hits() == other_key,
            "unwritten field read must not take the construct fold")
    end

    -- Vararg fold: the canonical `sum(...)` body is answered from the
    -- arguments; lookalikes and non-number arguments keep the frame.
    do
        local api = t.api
        local sum = [[
local function sum(...)
  local s = 0
  local n = select("#", ...)
  for i = 1, n do s = s + select(i, ...) end
  return s
end
]]
        local before = api.vararg_fold_hits()
        t:expect(sum .. "local v = sum(1,2,3)\nreturn v", P(6))
        t:expect(sum .. [[
local s = 0
for i = 1, 10 do s = s + sum(1,2,3,4,5) end
return s]], P(150))
        t:expect(sum .. "local v = sum(1,2,3,4,5,6,7,8,9)\nreturn v", P(45))
        t:expect(sum .. "local v = sum('3', 4)\nreturn v", P(7))
        t:check(api.vararg_fold_hits() >= before + 3,
            "vararg fold did not fire")
        local look = [[
local function sum(...)
  local s = 100
  local n = select("#", ...)
  for i = 1, n do s = s + select(i, ...) end
  return s
end
local v = sum(1, 2)
return v]]
        local lb = api.vararg_fold_hits()
        local lf = assert(t:compile(look))
        t:check(lf() == 103 and api.vararg_fold_hits() == lb,
            "lookalike must not take the vararg fold")
    end

    -- The compile cache is on by default, bounded, and skipped for custom
    -- limits (those numbers are baked into the prototype).
    do
        local api = t.api
        local src = "return function() return 7 end"
        local hits_before = api.cache_hits and api.cache_hits() or 0
        local g1 = assert(t.custom(src, { A = 1 }))()
        local p1 = api.prototype(g1)
        local g2 = assert(t.custom(src, { A = 2 }))()
        local p2 = api.prototype(g2)
        t:check(p1 ~= nil and p1 == p2,
            "default compile cache must share the prototype")
        if api.cache_hits then
            t:check(api.cache_hits() > hits_before, "cache hit must be counted")
        end
        t:check(g1() == 7 and g2() == 7, "cached prototype must run")
        local limited = assert(t.custom(src, {},
            { maxInstructions = 100000 }))()
        t:check(api.prototype(limited) ~= p1,
            "custom limits must not reuse a cached prototype")
        for i = 1, 80 do
            assert(t.custom("return " .. i, {}, { sourceName = "lru" }))
        end
        local again = assert(t.custom(src, {}))()
        t:check(again() == 7, "evicted source must recompile")
        t:check(api.prototype(again) ~= p1,
            "evicted prototype must be rebuilt")
    end

    -- Host -> guest entries (metamethods, native callbacks) use the
    -- constant/expression fast path instead of building a VM frame.
    do
        local before = t.api and t.api.host_fast_hits() or 0
        local f = assert(t.custom([[
local mt = {}
mt.__add = function(a, b) return { v = a.v + b.v } end
local x = setmetatable({ v = 40 }, mt)
local y = setmetatable({ v = 2 }, mt)
local z = x + y
return z.v
]], t.env))
        t:check(f() == 42, "host metamethod expression fast path")
        if t.api then
            t:check(t.api.host_fast_hits() > before,
                "host fast path did not fire for __add")
        end
    end

    do
        local function apply(fn, a, b) return fn(a, b) end
        local before = t.api and t.api.host_fast_hits() or 0
        t:expect("return apply(function(a, b) return a < b end, 1, 2)",
            P(true), { apply = apply })
        if t.api then
            t:check(t.api.host_fast_hits() > before,
                "host fast path did not fire for a native callback")
        end
    end

    -- A failed shape guard reruns the original body, so __index runs once.
    t:expect([[
local log = {}
local mt = {
    __index = function(_, k) log[#log + 1] = k; return 7 end,
    __add = function(a, b) return { v = a.v + b.v } end,
}
local x = setmetatable({}, mt)
local y = setmetatable({ v = 2 }, mt)
local z = x + y
return z.v, #log, table.concat(log, ",")
]], P(9, 1, "v"))

    -- Deferred upvalue writes commit on a successful raw host call.
    do
        local function apply(fn, a, b) return fn(a, b) end
        local up = 0
        local function f(a, b) up = a + b; return up end
        t:check(apply(f, 3, 4) == 7 and up == 7,
            "host raw call must commit upvalue writes")
    end

    -- Host calls must return exactly the guest result count, not a padded
    -- tuple from the scratch stack.
    do
        local function nret(fn) return select("#", fn()) end
        t:expect([[local function g() return 1, 2, 3 end
return nret(g)]], P(3), { nret = nret })
        local function apply(fn, a, b) return fn(a, b) end
        t:expect([[local function g(a, b) return a + b end
return select("#", apply(g, 1, 2))]], P(1),
            { apply = apply, select = select })
    end

    -- A type failure inside the shape falls back and keeps the source line.
    do
        local f = assert(t.custom([[
local mt = {}
mt.__add = function(a, b)
    return { v = a.v + b.v }
end
local x = setmetatable({ v = {} }, mt)
local y = setmetatable({ v = 2 }, mt)
return x + y
]], t.env))
        local ok, err = pcall(f)
        t:check(not ok and tostring(err):find(":%d+:", 1) ~= nil,
            "host shape fallback must keep the guest error line")
    end
end
