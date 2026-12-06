local _, ns = ...

local Stream = {}
ns.Stream = Stream

local Store = ns.Store
local Hex, HexOr, Esc, hexOf = ns.Hex, ns.HexOr, ns.Esc, ns.HexOf

local floor, find, max, min = math.floor, string.find, math.max, math.min
local concat = table.concat
local select, type, pcall = select, type, pcall
local GetTime, debugprofilestop = GetTime, debugprofilestop

local QUEUE_CAP = 1024
local BUDGET_COMBAT = 96
local BUDGET_IDLE = 512
local CATCH_UP = 4
local FRAME_MS = 0.5
local FRAME_MIN_MS = 0.1
local FRAME_CATCH_MS = 2
local E_CAP, U_CAP, N_CAP, T_CAP, CTX_CAP = 256, 4096, 4096, 4096, 65535
local S_CAP, A_CAP = 4096, 2048
local RING_MS, RING_BYTES, EPOCH_MS = 60000, 4194304, 15000
local CHUNK_LINES, CHUNK_BYTES = Store.CHUNK_LINES, Store.CHUNK_BYTES
local SYNC_WARN_MS = 1000
local POLL_FPS = 60
local FPS_MS = 500

local OVERFLOW_KEEP = QUEUE_CAP / 2

local SPELL_EVENT = setmetatable({}, {
    __index = function(list, event)
        local spelled = find(event, "^SPELL_") ~= nil or find(event, "^RANGE_") ~= nil
            or find(event, "^DAMAGE_SHIELD") ~= nil or find(event, "^DAMAGE_SPLIT") ~= nil
        list[event] = spelled
        return spelled
    end,
})
Stream.SPELL_EVENT = SPELL_EVENT

local mode
local t0ms, c0, cRing0 = 0, nil, nil
local tPrev, cPrev, needTB = 0, 0, false
local lastIndex, lastDt
local lastTs

local evId, evN
local unitId, unitN
local spellId, spellN
local textId, textN
local ctxTree, ctxN
local sId, sN
local aNamed, aN
local spellNamed = {}

local counters = {}

local epochs, curEpoch
local ringBytes, ringLost, ringCapped, ringRows = 0, 0, false, 0

local slots = {}
for i = 1, QUEUE_CAP do
    slots[i] = { false, false, false, false, false, false, false, false, false, false, false, false, false, false, false,
        false, false, false, false, false, false, false, false, false, f = false, t = 0, n = 0 }
end
local qHead, qN = 1, 0
local draining = 0
local held = false
local hookT
local packed, packedAt = {}, 1

local pollers, resetters, cleuHooks = {}, {}, {}
local evFrame = 0

local pollEvery, pollSkip, polls, fpsAt = 1, 0, 0, nil

local function ResetCounters()
    polls = 0
    counters.frames, counters.evMaxFrame, counters.ringMax, counters.ringSync = 0, 0, 0, 0
    counters.encMs, counters.encMaxMs, counters.dx = 0, 0, 0
    counters.ctx, counters.units, counters.spells, counters.preRows = 0, 0, 0, 0
    counters.syncSum, counters.syncAt = 0, nil
    counters.copyMs, counters.copyN, counters.encN = 0, 0, 0
    counters.copyZero, counters.copyMin = 0, nil
end
ResetCounters()

local function ResetX()
    spellNamed = {}
    evId, evN = {}, 0
    unitId, unitN = {}, 0
    spellId, spellN = {}, 0
    textId, textN = {}, 0
    ctxTree, ctxN = {}, 0
end

local function ResetS()
    sId, sN = {}, 0
end

local function ResetA()
    aNamed, aN = {}, 0
end

local function ResetDicts()
    ResetX()
    ResetS()
    ResetA()
end
ResetDicts()

local function NewBlock(e, mark)
    local b = { n = 0, bytes = 0 }
    if mark then
        b.n, b[1], b.tT, b.tC = 1, false, e.eT, e.eC
    end
    e.blocks[#e.blocks + 1] = b
    e.cur = b
end

local function NewEpoch(t)
    curEpoch = { t0 = t, blocks = {}, bytes = 0, rows = 0, eT = t, eC = 0 }
    NewBlock(curEpoch, true)
    epochs[#epochs + 1] = curEpoch
end

local function RingLine(line, timed)
    local e = curEpoch
    local b = e.cur
    if b.n >= CHUNK_LINES or b.bytes >= CHUNK_BYTES then
        NewBlock(e, false)
        b = e.cur
    end
    local n = b.n + 1
    b.n = n
    b[n] = line
    local size = #line + 1
    b.bytes = b.bytes + size
    e.bytes = e.bytes + size
    ringBytes = ringBytes + size
    if timed then
        e.rows = e.rows + 1
        ringRows = ringRows + 1
    end
end

local function RingTimed(t, tag, rest)
    local e = curEpoch
    local d = t - e.eT
    e.eT = t
    RingLine(tag .. ";" .. (d == 0 and "" or hexOf[d] or Hex(d)) .. rest, true)
end

local function RingV(t, c, rest)
    local e = curEpoch
    local d, dc = t - e.eT, c - e.eC
    e.eT, e.eC = t, c
    RingLine("V;" .. (d == 0 and "" or hexOf[d] or Hex(d)) .. ";" .. (dc == 0 and "" or hexOf[dc] or Hex(dc)) .. ";" .. rest, true)
end

local function TB()
    needTB = false
    if not Store.Write("TB;" .. Hex(tPrev) .. ";" .. Hex(cPrev)) then
        needTB = true
    end
end

local function Raw(line)
    if mode == "ring" then
        RingLine(ns.Text(line), false)
        return nil
    end
    if not mode then return nil end
    local index = Store.Write(line)
    if not index then
        needTB = true
    end
    return index
end

local function Timed(t, tag, rest, force)
    if mode == "ring" then
        RingTimed(t, tag, rest)
        return nil
    end
    if not mode then return nil end
    if needTB then
        TB()
    end
    local rt = t - t0ms
    local d = rt - tPrev
    local dtx = d == 0 and "" or hexOf[d] or Hex(d)
    local line = tag .. ";" .. dtx .. rest
    local index
    if force then
        index = Store.Force(line)
    else
        index = Store.Write(line)
    end
    if index then
        tPrev = rt
        lastIndex, lastDt = index, dtx
    else
        needTB = true
    end
    return index
end

local function PutV(t, c, rest)
    if mode == "ring" then
        RingV(t, c, rest)
        return
    end
    if needTB then
        TB()
    end
    local rt = t - t0ms
    local d, dc = rt - tPrev, c - cPrev
    local index = Store.Write("V;" .. (d == 0 and "" or hexOf[d] or Hex(d)) .. ";" .. (dc == 0 and "" or hexOf[dc] or Hex(dc)) .. ";" .. rest)
    if index then
        tPrev, cPrev = rt, c
        lastIndex = nil
    else
        needTB = true
    end
end

Stream.Timed = Timed
Stream.Raw = Raw

function Stream.Replace(index, tag, rest)
    if mode ~= "part" or not index or index ~= lastIndex then return false end
    return Store.ReplaceLast(index, tag .. ";" .. lastDt .. rest)
end

local function DX(kind)
    counters.dx = counters.dx + 1
    if kind == "x" then
        ResetX()
    elseif kind == "s" then
        ResetS()
    end
    if mode == "ring" then
        RingLine("DX;" .. kind, false)
        NewBlock(curEpoch, true)
        return
    end
    Raw("DX;" .. kind)
    TB()
end

local function EvId(ev)
    local id = evId[ev]
    if id then return id end
    evN = evN + 1
    id = Hex(evN)
    evId[ev] = id
    Raw("D;e;" .. id .. ";" .. Esc(ev))
    return id
end

local function UnitPair(guid, name)
    local byName = unitId[guid or false]
    if not byName then
        byName = {}
        unitId[guid or false] = byName
    end
    local id = byName[name or false]
    if id then return id end
    unitN = unitN + 1
    counters.units = counters.units + 1
    id = Hex(unitN)
    byName[name or false] = id
    if name ~= nil then
        Raw("D;u;" .. id .. ";" .. Esc(guid) .. ";" .. Esc(name))
    else
        Raw("D;u;" .. id .. ";" .. Esc(guid))
    end
    return id
end

local function SpellTriple(id, name, school)
    local byId = spellId[id or false]
    if not byId then
        byId = {}
        spellId[id or false] = byId
    end
    local bySchool = byId[school or false]
    if not bySchool then
        bySchool = {}
        byId[school or false] = bySchool
    end
    local key = bySchool[name or false]
    if key then return key end
    spellN = spellN + 1
    counters.spells = counters.spells + 1
    key = Hex(spellN)
    bySchool[name or false] = key
    local idText = type(id) == "number" and Hex(id) or ""
    local schoolText = type(school) == "number" and Hex(school) or ""
    if name ~= nil then
        Raw("D;n;" .. key .. ";" .. idText .. ";" .. schoolText .. ";" .. Esc(name))
        if type(id) == "number" then
            spellNamed[id] = true
        end
    elseif schoolText ~= "" then
        Raw("D;n;" .. key .. ";" .. idText .. ";" .. schoolText)
    else
        Raw("D;n;" .. key .. ";" .. idText)
    end
    return key
end

local function TextId(text)
    local id = textId[text]
    if id then return id end
    textN = textN + 1
    id = Hex(textN)
    textId[text] = id
    Raw("D;t;" .. id .. ";" .. Esc(text))
    return id
end

local function Room(units)
    if evN >= E_CAP or unitN > U_CAP - (units or 2) or spellN >= N_CAP or textN > T_CAP - 6 or ctxN >= CTX_CAP then
        DX("x")
    end
end

function Stream.Reserve(units)
    Room(units)
end

function Stream.Unit(guid, name)
    Room(1)
    return UnitPair(guid, name)
end

function Stream.Units(guidA, nameA, guidB, nameB)
    Room(2)
    return UnitPair(guidA, nameA), UnitPair(guidB, nameB)
end

function Stream.SpellName(name, rank)
    if sN >= S_CAP then
        DX("s")
    end
    rank = rank or ""
    local byName = sId[name]
    if not byName then
        byName = {}
        sId[name] = byName
    end
    local id = byName[rank]
    if id then return id end
    sN = sN + 1
    id = -sN
    byName[rank] = id
    Raw("D;s;" .. Hex(sN) .. ";" .. Esc(name) .. ";" .. Esc(rank))
    return id
end

function Stream.AuraName(id, name)
    if not name or spellNamed[id] or aNamed[id] then return end
    if aN >= A_CAP then
        ResetA()
    end
    aN = aN + 1
    aNamed[id] = true
    Raw("D;a;" .. Hex(id) .. ";" .. Esc(name))
end

local function Ctx(e, su, sf, du, df, sp, lead)
    local a = ctxTree[e]
    if not a then
        a = {}
        ctxTree[e] = a
    end
    local b = a[su]
    if not b then
        b = {}
        a[su] = b
    end
    local c = b[sf or false]
    if not c then
        c = {}
        b[sf or false] = c
    end
    local d = c[du]
    if not d then
        d = {}
        c[du] = d
    end
    local f = d[df or false]
    if not f then
        f = {}
        d[df or false] = f
    end
    local g = f[sp]
    if not g then
        g = {}
        f[sp] = g
    end
    local id = g[lead]
    if id then return id end
    ctxN = ctxN + 1
    counters.ctx = counters.ctx + 1
    id = Hex(ctxN)
    g[lead] = id
    local parts = { "XC", id, e, su, HexOr(sf), du, HexOr(df), sp, lead }
    local last = 9
    while last > 2 and parts[last] == "" do
        last = last - 1
    end
    Raw(concat(parts, ";", 1, last))
    return id
end

local function SyncCleu(ts, gt)
    c0 = ts
    Raw(ns.SyncLine("cleu0", ts, gt))
    if ns.Recorder then
        ns.Recorder.Probe("cleu.minusTime", string.format("%.3f", ts - time()))
    end
end

local argParts = {}

local function RunHooks(s, t)
    local outer = hookT
    hookT = t
    for i = 1, #cleuHooks do
        cleuHooks[i](s, t)
    end
    hookT = outer
end

local function EncodeCleu(s, t)
    local n = s.n
    local ts, ev = s[1], s[2]
    Room(2)
    local base
    if mode == "ring" then
        if not cRing0 then
            cRing0 = ts
        end
        base = cRing0
    else
        if not c0 then
            SyncCleu(ts, t / 1000)
        end
        base = c0
    end
    local c = floor((ts - base) * 1000 + 0.5)
    local e = EvId(ev)
    local srcG, srcN, dstG, dstN = s[3], s[4], s[6], s[7]
    local su = (srcG == nil and srcN == nil) and "" or UnitPair(srcG, srcN)
    local du = (dstG == nil and dstN == nil) and "" or UnitPair(dstG, dstN)
    local first, sp = 9, ""
    if SPELL_EVENT[ev] then
        sp = SpellTriple(s[9], s[10], s[11])
        first = 12
    end
    local lead = ""
    if type(s[first]) == "string" then
        lead = TextId(s[first])
        first = first + 1
    end
    local ctx = Ctx(e, su, s[5], du, s[8], sp, lead)
    if mode == "part" then
        if needTB then
            TB()
        end
        local rt = t - t0ms
        local d, dc = rt - tPrev, c - cPrev
        argParts[1], argParts[2], argParts[3], argParts[4] = "V", d == 0 and "" or hexOf[d] or Hex(d),
            dc == 0 and "" or hexOf[dc] or Hex(dc), ctx
        local k, last = 4, 4
        for i = first, n do
            local v = s[i]
            local x = hexOf[v]
            if not x then
                local kind = type(v)
                if kind == "number" then
                    x = Hex(v)
                elseif kind == "string" then
                    x = "$" .. TextId(v)
                elseif v == true then
                    x = "!"
                else
                    x = ""
                end
            end
            k = k + 1
            argParts[k] = x
            if x ~= "" then
                last = k
            end
        end
        if Store.Write(concat(argParts, ";", 1, last)) then
            tPrev, cPrev = rt, c
            lastIndex = nil
        else
            needTB = true
        end
        RunHooks(s, t)
        return
    end
    local k, last = 0, 0
    for i = first, n do
        local v = s[i]
        local x = hexOf[v]
        if not x then
            local kind = type(v)
            if kind == "number" then
                x = Hex(v)
            elseif kind == "string" then
                x = "$" .. TextId(v)
            elseif v == true then
                x = "!"
            else
                x = ""
            end
        end
        k = k + 1
        argParts[k] = x
        if x ~= "" then
            last = k
        end
    end
    if last > 0 then
        PutV(t, c, ctx .. ";" .. concat(argParts, ";", 1, last))
    else
        PutV(t, c, ctx)
    end
    RunHooks(s, t)
end

local function Pop()
    local s = slots[qHead]
    qHead = qHead + 1
    if qHead > QUEUE_CAP then
        qHead = 1
    end
    qN = qN - 1
    return s
end

local function Process(s)
    local fn = s.f
    if fn then
        fn(s.t, s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12])
    else
        EncodeCleu(s, s.t)
        counters.encN = counters.encN + 1
    end
end

local function DrainTo(keep)
    if qN <= keep then return end
    draining = draining + 1
    local jobs = ns.Jobs.spent
    local start = debugprofilestop()
    while qN > keep do
        Process(Pop())
    end
    local spent = debugprofilestop() - start - (ns.Jobs.spent - jobs)
    draining = draining - 1
    counters.encMs = counters.encMs + spent
    if spent > counters.encMaxMs then
        counters.encMaxMs = spent
    end
end

local function SafeDrain(keep)
    local ok, err = pcall(DrainTo, keep)
    if not ok then
        draining = 0
        hookT = nil
        if ns.Recorder then
            ns.Recorder.Fail("enc", err)
        end
    end
end

function Stream.Flush()
    SafeDrain(0)
end

local function Overflow()
    local count = qN
    counters.ringSync = counters.ringSync + 1
    counters.syncSum = counters.syncSum + count
    local jobs = ns.Jobs.spent
    local start = debugprofilestop()
    SafeDrain(OVERFLOW_KEEP)
    if ns.Recorder then
        ns.Recorder.AddCpu("enc", debugprofilestop() - start - (ns.Jobs.spent - jobs))
    end
    local now = floor(GetTime() * 1000 + 0.5)
    if not counters.syncAt or now - counters.syncAt >= SYNC_WARN_MS then
        counters.syncAt = now
        local sum = counters.syncSum
        counters.syncSum = 0
        if mode == "part" then
            Timed(now, "W", ";ringsync;" .. sum)
        end
    end
end

function Stream.Cleu(...)
    if qN >= QUEUE_CAP - 1 then
        Overflow()
    end
    local i = qHead + qN
    if i > QUEUE_CAP then
        i = i - QUEUE_CAP
    end
    local s = slots[i]
    s.f = false
    s.t = floor(GetTime() * 1000 + 0.5)
    s.n = select("#", ...)
    s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12], s[13], s[14], s[15], s[16], s[17],
        s[18], s[19], s[20], s[21], s[22], s[23], s[24] = ...
    lastTs = s[1]
    qN = qN + 1
    evFrame = evFrame + 1
    if qN > counters.ringMax then
        counters.ringMax = qN
    end
end

function Stream.Mark(ts)
    lastTs = ts
    if mode == "part" and not c0 and qN == 0 then
        SyncCleu(ts)
    end
end

function Stream.Row(fn, t, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12)
    if not mode then return nil end
    if (qN == 0 and draining == 0 and not held) or (hookT ~= nil and t == hookT) then
        return fn(t, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12)
    end
    if qN >= QUEUE_CAP - 1 then
        Overflow()
        if qN == 0 and draining == 0 and not held then
            return fn(t, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12)
        end
    end
    local i = qHead + qN
    if i > QUEUE_CAP then
        i = i - QUEUE_CAP
    end
    local s = slots[i]
    s.f, s.t = fn, t
    s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12] = a1, a2, a3, a4, a5, a6, a7, a8, a9,
        a10, a11, a12
    qN = qN + 1
    return nil
end

function Stream.Put(t, tag, rest)
    if not mode then return nil end
    if (qN == 0 and draining == 0 and not held) or (hookT ~= nil and t == hookT) then
        return Timed(t, tag, rest)
    end
    if qN >= QUEUE_CAP - 1 then
        Overflow()
        if qN == 0 and draining == 0 and not held then
            return Timed(t, tag, rest)
        end
    end
    local i = qHead + qN
    if i > QUEUE_CAP then
        i = i - QUEUE_CAP
    end
    local s = slots[i]
    s.f, s.t, s[1], s[2], s[3] = Timed, t, tag, rest, nil
    qN = qN + 1
    return nil
end

local function ForceRow(t, tag, rest)
    return Timed(t, tag, rest, true)
end

local function RawRow(_, line)
    return Raw(line)
end

function Stream.Force(t, tag, rest)
    return Stream.Row(ForceRow, t, tag, rest)
end

function Stream.RawLine(line, t)
    return Stream.Row(RawRow, t or 0, line)
end

local function Drain(budget, start)
    draining = draining + 1
    local jobs = ns.Jobs.spent
    local done = 0
    local limit = FRAME_CATCH_MS
    if qN <= QUEUE_CAP / 4 then
        limit = max(FRAME_MIN_MS, min(FRAME_MS, ns.FrameLeft(ns.Jobs.FRAME)))
    end
    while qN > 0 and done < budget do
        Process(Pop())
        done = done + 1
        if debugprofilestop() - start > limit then break end
    end
    local stop = debugprofilestop()
    local spent = stop - start - (ns.Jobs.spent - jobs)
    draining = draining - 1
    counters.encMs = counters.encMs + spent
    if spent > counters.encMaxMs then
        counters.encMaxMs = spent
    end
    if ns.Recorder then
        ns.Recorder.AddCpu("enc", spent)
    end
    return stop
end

local function RingReset(t)
    ResetDicts()
    for i = 1, #resetters do
        resetters[i](t)
    end
end

local function RingKeep(now)
    if now - curEpoch.t0 >= EPOCH_MS or curEpoch.bytes > RING_BYTES then
        NewEpoch(now)
        RingReset(now)
    end
    while #epochs > 1 and (epochs[2].t0 <= now - RING_MS or ringBytes > RING_BYTES) do
        local old = table.remove(epochs, 1)
        ringBytes = ringBytes - old.bytes
        ringRows = ringRows - old.rows
        if epochs[1].t0 <= now - RING_MS then
            ringLost = ringLost + old.rows
        else
            ringCapped = true
        end
    end
end

local frame = CreateFrame("Frame")

local function Poll(now, f)
    for i = 1, #pollers do
        pollers[i](now, f)
    end
end

local function Fail(err)
    draining = 0
    hookT = nil
    if ns.Recorder then
        ns.Recorder.Fail("enc", err)
    end
end

local function OnUpdate()
    local fresh = held
    held = false
    local Recorder = ns.Recorder
    if Recorder and Recorder.Due() then
        Recorder.Run(Recorder.FlushDue, "aura")
    end
    local gt = GetTime()
    local start = debugprofilestop()
    local f = counters.frames + 1
    counters.frames = f
    if evFrame > counters.evMaxFrame then
        counters.evMaxFrame = evFrame
    end
    evFrame = 0
    local now = floor(gt * 1000 + 0.5)
    local mark = start
    if qN > 0 and not fresh then
        local budget = ns.InCombat() and BUDGET_COMBAT or BUDGET_IDLE
        local wanted = floor(qN / CATCH_UP)
        if wanted > budget then
            budget = wanted
        end
        local ok, stop = pcall(Drain, budget, start)
        if ok then
            mark = stop
        else
            Fail(stop)
            mark = debugprofilestop()
        end
    end
    if not fpsAt or now - fpsAt >= FPS_MS or now < fpsAt then
        fpsAt = now
        pollEvery = floor(GetFramerate() / POLL_FPS + 0.5)
        if pollEvery < 1 then
            pollEvery = 1
        end
    end
    pollSkip = pollSkip + 1
    if pollSkip >= pollEvery then
        pollSkip = 0
        polls = polls + 1
        local inner = ns.Jobs.spent
        local ok, err = pcall(Poll, now, polls)
        local stop = debugprofilestop()
        if Recorder then
            Recorder.AddCpu("poll", stop - mark - (ns.Jobs.spent - inner))
            if not ok then
                Recorder.Fail("poll", err)
            end
        end
        if mode == "ring" then
            RingKeep(now)
        end
    end
end

local function Listen(on)
    ns.Script(frame, "OnUpdate", on and OnUpdate or nil)
end

function Stream.Now()
    return floor(GetTime() * 1000 + 0.5)
end

function Stream.Mode()
    return mode
end

function Stream.Pending()
    return qN
end

function Stream.OnFrame(fn)
    pollers[#pollers + 1] = fn
end

function Stream.OnReset(fn)
    resetters[#resetters + 1] = fn
end

function Stream.OnCleu(fn)
    cleuHooks[#cleuHooks + 1] = fn
end

function Stream.Counters()
    return counters
end

function Stream.RingSize()
    return ringBytes, ringRows
end

function Stream.Frame()
    return counters.frames
end

function Stream.StartRing()
    if mode == "ring" then return end
    Stream.Flush()
    mode = "ring"
    epochs, ringBytes, ringLost, ringCapped, ringRows = {}, 0, 0, false, 0
    cRing0 = nil
    ResetDicts()
    local now = floor(GetTime() * 1000 + 0.5)
    NewEpoch(now)
    Listen(true)
end

function Stream.StopRing()
    if mode ~= "ring" then return end
    Stream.Flush()
    mode = nil
    epochs, curEpoch = nil, nil
    ringBytes, ringRows = 0, 0
    Listen(false)
end

local function Unload(startMs)
    local first = epochs[1]
    local covered = startMs - first.t0
    local delta = 0
    local had = ringRows > 0
    if had then
        Raw(ns.Line("PRE", "ms", covered > 0 and covered or 0, "rows", ringRows, "lost", ringLost, "capped",
            ringCapped and 1 or nil))
        counters.preRows = ringRows
    end
    if lastTs then
        SyncCleu(lastTs)
        if cRing0 then
            delta = floor((cRing0 - c0) * 1000 + 0.5)
        end
    end
    for index, e in ipairs(epochs) do
        if index > 1 then
            Raw("DX;x")
            Raw("DX;s")
        end
        local blocks = e.blocks
        for i = 1, #blocks do
            local b = blocks[i]
            local size = b.bytes
            if b[1] == false then
                b[1] = "TB;" .. Hex(b.tT - t0ms) .. ";" .. Hex(b.tC + delta)
                size = size + #b[1] + 1
            end
            if b.n > 0 then
                local slot = Store.Reserve(b.n, size)
                if slot then
                    packed[#packed + 1] = slot
                    packed[#packed + 1] = b
                else
                    needTB = true
                end
            end
        end
        tPrev, cPrev = e.eT - t0ms, e.eC + delta
    end
    return had
end

function Stream.Begin(startMs)
    local hadRing = mode == "ring"
    Stream.Flush()
    ResetCounters()
    t0ms = startMs
    tPrev, cPrev, needTB = 0, 0, false
    lastIndex, lastDt = nil, nil
    c0 = nil
    local ring = hadRing and epochs
    mode = "part"
    packed, packedAt = {}, 1
    if ring then
        Unload(startMs)
    else
        ResetDicts()
        if lastTs then
            SyncCleu(lastTs)
        end
    end
    epochs, curEpoch = nil, nil
    ringBytes, ringRows, ringLost, ringCapped = 0, 0, 0, false
    cRing0 = nil
    held = true
    Listen(true)
    return hadRing
end

function Stream.Unpack()
    while packed[packedAt] do
        local slot, b = packed[packedAt], packed[packedAt + 1]
        packedAt = packedAt + 2
        Store.Fill(slot, concat(b, "\n", 1, b.n))
        ns.Jobs.Yield()
    end
    packed, packedAt = {}, 1
end

function Stream.End()
    Stream.Flush()
    local info = counters
    mode = nil
    Listen(false)
    return info
end

local guard = CreateFrame("Frame")
ns.OnEvent(guard, function()
    Stream.Flush()
end)
guard:RegisterEvent("PLAYER_LOGOUT")
guard:RegisterEvent("PLAYER_LEAVING_WORLD")
