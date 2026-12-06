local _, ns = ...

local Recorder = {}
ns.Recorder = Recorder

local D = ns.Data
local Store, Stream, Target, Boss, Cache, Jobs = ns.Store, ns.Stream, ns.Target, ns.Boss, ns.Cache, ns.Jobs
local Hex, Esc, KV, NumberText = ns.Hex, ns.Esc, ns.KV, ns.NumberText

local Row, Timed, Put = Stream.Row, Stream.Timed, Stream.Put
local format, floor, select, tostring, next = string.format, math.floor, select, tostring, next
local concat = table.concat
local pcall, debugprofilestop, GetTime, UnitOnTaxi = pcall, debugprofilestop, GetTime, UnitOnTaxi

local ERROR_CAP = 20
local SAMPLE_MS = 500
local SUBJECT_CAP = 32
local ZODIAC_RAW = "HARMFUL|NOT_CANCELABLE"
local PROBE_50172 = { 50170, 50171, 50172 }
local CVARS = { "reducedLagTolerance", "MaxSpellStartRecoveryOffset" }

local active, live = false, false
local t0, t0ms = 0, 0
local probes = {}
local errors, errorCount, errorKinds = {}, 0, 0
local cpuMs, cpuMax, cpuBy = 0, 0, {}
local cpuMaxBy, cpuMaxT, cpuMaxFrame
local firstPart = true
local apiCost, apiRun, apiTimer, MeasureApi
local APICOST_N, APICOST_ROUNDS, APICOST_GAP, CLOCK_READS = 2, 64, 0.05, 1000

local function Abs()
    return floor(GetTime() * 1000 + 0.5)
end

local function Now()
    return floor((GetTime() - t0) * 1000 + 0.5)
end

local function Probe(key, value)
    if probes[key] or not active then return end
    probes[key] = true
    Stream.RawLine(ns.ProbeLine(key, value), Abs())
end

local function Fail(where, err)
    errorCount = errorCount + 1
    local text = tostring(err)
    if errors[text] or errorKinds >= ERROR_CAP then return end
    errors[text] = true
    errorKinds = errorKinds + 1
    if live then
        Put(Abs(), "E", ";" .. Esc(where) .. ";" .. Esc(text))
    else
        Store.AddError(KV("ERROR", "time", ns.Stamp(), "where", where, "text", text))
    end
    ns.SayError()
end

local function AddCpu(where, spent)
    cpuMs = cpuMs + spent
    cpuBy[where] = (cpuBy[where] or 0) + spent
    if spent > cpuMax then
        cpuMax = spent
        cpuMaxBy, cpuMaxT, cpuMaxFrame = where, active and Now() or nil, Stream.Frame()
    end
end

local Enter, Leave = ns.Enter, ns.Leave

local function Run(handler, where, ...)
    local inner = Jobs.spent
    local at = Enter()
    local ok, err = pcall(handler, ...)
    AddCpu(where, Leave(at) - (Jobs.spent - inner))
    if not ok then
        Fail(where, err)
    end
end

local function Try(where, handler, ...)
    local ok, err = pcall(handler, ...)
    if not ok then
        Fail(where, err)
    end
end

Recorder.Now = Now
Recorder.Abs = Abs
Recorder.Probe = Probe
Recorder.Run = Run
Recorder.Fail = Fail
Recorder.Warn = function(code, value)
    if not live then return end
    Stream.Force(Abs(), "W", ";" .. code .. ";" .. Esc(value))
end

local GetSpellHitModifier = GetSpellHitModifier or function() return 0 end
local GetHitModifier = GetHitModifier or function() return 0 end

local SHEET = {}
local function F(name, group)
    SHEET[#SHEET + 1] = { name = name, group = group }
end
for school = 2, 7 do
    F("sp" .. school, "sp")
end
for school = 2, 7 do
    F("cr" .. school, "cr")
end
for _, name in ipairs({ "heal", "ap", "rap", "mcr", "rcr", "hit", "hitp", "mhitp", "rhitp", "crr", "hr", "hp", "mhp",
    "rhp", "exr", "ex", "arr", "arp" }) do
    F(name)
end
for _, name in ipairs(D.STAT_KEY) do
    F(name)
end
for _, name in ipairs({ "arm", "mmax", "form", "ms", "os", "rs" }) do
    F(name)
end
for _, name in ipairs(D.STAT_KEY) do
    F(name .. "b")
    F(name .. "p")
    F(name .. "n")
end
for _, name in ipairs({ "apb", "app", "apn", "rapb", "rapp", "rapn", "mdmin", "mdmax", "odmin", "odmax", "mdp", "mdn",
    "mdpct", "rdmin", "rdmax", "rdp", "rdn", "rdpct", "armb", "armr", "armp", "armn", "def", "defm", "dodge", "parry",
    "block", "bv", "shm", "hm", "pen", "exo" }) do
    F(name)
end
for school = 1, 6 do
    F("r" .. school)
    F("r" .. school .. "b")
    F("r" .. school .. "p")
    F("r" .. school .. "n")
end
F("mreg")
F("mregc")
F("hpmax")

local statTotals = {}

local function ReadSheet(out)
    local i = 0
    for school = 2, 7 do
        i = i + 1
        out[i] = GetSpellBonusDamage(school)
    end
    for school = 2, 7 do
        i = i + 1
        out[i] = GetSpellCritChance(school)
    end
    local apBase, apPos, apNeg = UnitAttackPower("player")
    local rapBase, rapPos, rapNeg = UnitRangedAttackPower("player")
    local ex, exo = GetExpertise()
    out[i + 1] = GetSpellBonusHealing()
    out[i + 2] = apBase + apPos + apNeg
    out[i + 3] = rapBase + rapPos + rapNeg
    out[i + 4] = GetCritChance()
    out[i + 5] = GetRangedCritChance()
    out[i + 6] = GetCombatRating(8)
    out[i + 7] = GetCombatRatingBonus(8)
    out[i + 8] = GetCombatRatingBonus(6)
    out[i + 9] = GetCombatRatingBonus(7)
    out[i + 10] = GetCombatRating(11)
    out[i + 11] = GetCombatRating(20)
    out[i + 12] = GetCombatRatingBonus(20)
    out[i + 13] = GetCombatRatingBonus(18)
    out[i + 14] = GetCombatRatingBonus(19)
    out[i + 15] = GetCombatRating(24)
    out[i + 16] = ex
    out[i + 17] = GetCombatRating(25)
    out[i + 18] = GetArmorPenetration()
    i = i + 18
    local stats = statTotals
    for stat = 1, 5 do
        local base, effective, pos, neg = UnitStat("player", stat)
        i = i + 1
        out[i] = effective
        stats[stat * 3 - 2], stats[stat * 3 - 1], stats[stat * 3] = base, pos, neg
    end
    local armBase, arm, armRaw, armPos, armNeg = UnitArmor("player")
    local mainSpeed, offSpeed = UnitAttackSpeed("player")
    local rangedSpeed, rangedMin, rangedMax, rangedPos, rangedNeg, rangedPct = UnitRangedDamage("player")
    out[i + 1] = arm
    out[i + 2] = UnitPowerMax("player", 0)
    out[i + 3] = GetShapeshiftForm()
    out[i + 4] = mainSpeed
    out[i + 5] = offSpeed
    out[i + 6] = rangedSpeed
    i = i + 6
    for k = 1, 15 do
        i = i + 1
        out[i] = stats[k]
    end
    local mdMin, mdMax, odMin, odMax, mdPos, mdNeg, mdPct = UnitDamage("player")
    local def, defMod = UnitDefense("player")
    local regen, regenCasting = GetManaRegen()
    out[i + 1], out[i + 2], out[i + 3] = apBase, apPos, apNeg
    out[i + 4], out[i + 5], out[i + 6] = rapBase, rapPos, rapNeg
    out[i + 7], out[i + 8], out[i + 9], out[i + 10] = mdMin, mdMax, odMin, odMax
    out[i + 11], out[i + 12], out[i + 13] = mdPos, mdNeg, mdPct
    out[i + 14], out[i + 15], out[i + 16], out[i + 17], out[i + 18] = rangedMin, rangedMax, rangedPos, rangedNeg, rangedPct
    out[i + 19], out[i + 20], out[i + 21], out[i + 22] = armBase, armRaw, armPos, armNeg
    out[i + 23], out[i + 24] = def, defMod
    out[i + 25], out[i + 26], out[i + 27], out[i + 28] = GetDodgeChance(), GetParryChance(), GetBlockChance(),
        GetShieldBlock()
    out[i + 29], out[i + 30], out[i + 31] = GetSpellHitModifier(), GetHitModifier(), GetSpellPenetration()
    out[i + 32] = exo
    i = i + 32
    for school = 1, 6 do
        local base, total, bonus, minus = UnitResistance("player", school)
        out[i + 1], out[i + 2], out[i + 3], out[i + 4] = total, base, bonus, minus
        i = i + 4
    end
    out[i + 1], out[i + 2] = regen, regenCasting
    out[i + 3] = UnitHealthMax("player")
end

local EMPTY = {}

local function Sparse(tag, fields, readAll)
    local count = #fields
    local parts = {}
    local current
    local lastT, lastIndex, lastFrom
    local sparse = {}
    local spare

    local function Read()
        local out = spare or {}
        spare = nil
        if readAll then
            readAll(out)
            for i = 1, count do
                if out[i] == nil then
                    out[i] = 0
                end
            end
        else
            for i = 1, count do
                out[i] = fields[i].read() or 0
            end
        end
        return out
    end

    local function SharedValue(group, first, values, from)
        local value = values[first]
        local i = first
        while i <= count and fields[i].group == group do
            if values[i] ~= value or values[i] == from[i] then
                return nil, i
            end
            i = i + 1
        end
        return value, i
    end

    local function Line(values, from, by)
        local n = 0
        local i = 1
        while i <= count do
            local field = fields[i]
            local value, after
            if field.group and (i == 1 or fields[i - 1].group ~= field.group) then
                value, after = SharedValue(field.group, i, values, from)
            end
            if value ~= nil then
                n = n + 1
                parts[n] = field.group .. "=" .. format("%.9g", value)
                i = after
            else
                if values[i] ~= from[i] then
                    n = n + 1
                    parts[n] = field.name .. "=" .. format("%.9g", values[i])
                end
                i = i + 1
            end
        end
        if by then
            n = n + 1
            parts[n] = "by=" .. by
        end
        return ";" .. concat(parts, ";", 1, n)
    end

    local function SampleRow(t, values, from, by)
        if lastT == t and lastIndex and Stream.Replace(lastIndex, tag, Line(values, lastFrom, by)) then return end
        lastIndex = Timed(t, tag, Line(values, from, by))
        lastT, lastFrom = t, from
    end

    function sparse.Sample(t, by)
        local fresh = Read()
        local from = current
        if from then
            local same = true
            for i = 1, count do
                if fresh[i] ~= from[i] then
                    same = false
                    break
                end
            end
            if same then
                spare = fresh
                return
            end
        end
        current = fresh
        Row(SampleRow, t, fresh, from or EMPTY, by)
    end

    function sparse.Reset()
        current = nil
        lastT, lastIndex, lastFrom = nil, nil, nil
    end

    return sparse
end

Recorder.Sparse = Sparse

local sheet = Sparse("T", SHEET, ReadSheet)
local latency
local recalc

local function Latency(t)
    local _, _, lag = GetNetStats()
    if lag ~= latency then
        latency = lag
        Put(t, "W", ";lat;" .. NumberText(lag))
    end
end

local function SampleStats(t, by, event)
    Latency(t)
    sheet.Sample(t, by)
    if recalc and event then
        Put(t, "W", ";recalc;" .. recalc.slot .. "," .. event .. "," .. (t - recalc.at))
        recalc = nil
    end
end

local function ResetStats()
    sheet.Reset()
    latency = nil
end

local dueT, dueEvent
local due = CreateFrame("Frame")
local FlushDue

local function OnDue()
    Run(FlushDue, "aura")
end

local function SheetDue(t, event)
    if dueT and dueT ~= t then
        FlushDue()
    end
    Latency(t)
    if not dueT then
        dueT, dueEvent = t, event
        ns.Script(due, "OnUpdate", OnDue)
    end
end

FlushDue = function()
    local t = dueT
    if not t then return end
    dueT = nil
    due:SetScript("OnUpdate", nil)
    SampleStats(t, nil, dueEvent)
end

Recorder.FlushDue = FlushDue

function Recorder.Due()
    return dueT ~= nil
end

function Recorder.Equipped(slot, t)
    if slot >= 16 and slot <= 18 then
        recalc = { slot = slot, at = t }
    end
end

local subjects, subjectByGuid = {}, {}
local defended = {}

local function NpcDefense(t, guid)
    if defended[guid] or not subjectByGuid[guid] or UnitGUID("target") ~= guid or UnitIsPlayer("target") then return end
    defended[guid] = true
    local base, armor, _, pos, neg = UnitArmor("target")
    local parts = { guid, base or "", armor or "", pos or "", neg or "" }
    for school = 0, 6 do
        local _, total = UnitResistance("target", school)
        parts[#parts + 1] = total or ""
    end
    Put(t, "W", ";npcdef;" .. concat(parts, ","))
end
local lastTick
local ticks, encounterTicks = 0, 0
local flight = false
local subjectWarned = false

local function CheckFlight(t)
    local now = UnitOnTaxi ~= nil and UnitOnTaxi("player") ~= nil
    if now == flight then return end
    flight = now
    Put(t, "W", ";flight;" .. (now and 1 or 0))
end

local function OnControl()
    CheckFlight(Abs())
end

local function Won(subject, t, cue)
    if subject.won or subject.dead then return false end
    subject.won = true
    Put(t, "W", ";win;" .. cue)
    return true
end

local function SampleHealth(subject, t, final)
    if subject.dead then return false end
    local unit = Boss.Find(subject.guid, subject.unit)
    if not unit then return false end
    subject.unit = unit
    local hp, max = UnitHealth(unit), UnitHealthMax(unit)
    subject.hp, subject.max = hp, max
    if final or hp <= 0 then return false end
    if not subject.friendly then
        if not subject.boss or not UnitIsFriend("player", unit) then return false end
        subject.friendly = true
        return Won(subject, t, "faction")
    end
    if not subject.heal then return false end
    if hp < max then
        subject.below = true
        return false
    end
    return subject.below == true and Won(subject, t, "health")
end

local function Tick(t)
    lastTick = t
    ticks = ticks + 1
    local won = false
    for _, subject in ipairs(subjects) do
        won = SampleHealth(subject, t) or won
    end
    if Boss.EncounterUnits() > 0 then
        encounterTicks = encounterTicks + 1
    end
    CheckFlight(t)
    ns.ClassState.Poll(t)
    if won then
        ns.Session.BossWon(t - t0ms)
    end
end

local function SubjectRow(t, n, guid, name, entry, class, level, hpMax, by)
    local u = Stream.Unit(guid, name)
    return Timed(t, "B", ";" .. Hex(n) .. ";" .. u .. ";" .. Hex(entry or 0) .. ";" .. Esc(class) .. ";" ..
        Hex(level or 0) .. ";" .. Hex(hpMax or 0) .. ";" .. Esc(by or "target"))
end

local function AddSubject(info, t)
    local known = info and info.guid and subjectByGuid[info.guid]
    if known or not info or not info.guid then return known end
    if #subjects >= SUBJECT_CAP then
        if not subjectWarned then
            subjectWarned = true
            Put(t, "W", ";subjcap;" .. Esc(info.guid))
        end
        return nil
    end
    local win = D.BOSS_WIN[info.entry or 0]
    local subject = { n = #subjects + 1, guid = info.guid, unit = info.unit, name = info.name, friendly = info.friendly,
        boss = info.by ~= nil and info.by ~= "target" and info.by ~= "dummy", heal = info.friendly and win == "heal",
        hidden = win == "hidden" }
    subjects[subject.n] = subject
    subjectByGuid[info.guid] = subject
    ns.CombatLog.Watch(info.guid, subject.n, subject.heal)
    ns.Units.Want(info.guid, 2048)
    ns.Units.Subject(info.guid, t)
    Row(SubjectRow, t, subject.n, info.guid, info.name, info.entry, info.class, info.level, info.hpMax, info.by)
    SampleHealth(subject, t)
    NpcDefense(t, info.guid)
    return subject
end

local ownFrame = false
local prepRest, PrepRest = false, nil
local pullRest = false
local StartProbes

local function PullRest(all)
    local rest = pullRest
    if rest.step == 1 then
        rest.step = 2
        Try("begin", ns.Roster.Pull, rest.t)
        if not all then
            rest.frame = Stream.Frame()
            return
        end
    end
    if rest.step == 2 then
        rest.step = 3
        Try("begin", StartProbes, Abs())
        if not all then
            rest.frame = Stream.Frame()
            return
        end
    end
    pullRest = false
    Try("begin", ns.Cooldowns.Begin, Abs())
end

local function Poller(t)
    if prepRest and Stream.Frame() > prepRest then
        PrepRest()
    end
    if not active then return end
    if pullRest and Stream.Frame() > pullRest.frame then
        PullRest()
    end
    if not lastTick or t - lastTick >= SAMPLE_MS then
        Tick(t)
    end
    if ownFrame then
        ownFrame = false
        Latency(t)
    end
end

function Recorder.OwnEvent()
    ownFrame = true
end

Stream.OnFrame(Poller)

function Recorder.SubjectDied(guid, t)
    local subject = subjectByGuid[guid]
    if not subject or subject.dead then return end
    subject.hp = 0
    subject.dead = true
    ns.Session.BossDied(t - t0ms, guid)
end

function Recorder.Subjects()
    return subjects
end

function Recorder.AllSubjectsDead()
    if #subjects == 0 then return false end
    for _, subject in ipairs(subjects) do
        if not subject.dead then return false end
    end
    return true
end

function Recorder.BossesDead(onlyBosses)
    if not onlyBosses then return Recorder.AllSubjectsDead() end
    local any = false
    for _, subject in ipairs(subjects) do
        if subject.boss then
            if not subject.dead then return false end
            any = true
        end
    end
    return any
end

function Recorder.IsFriendly(guid)
    local subject = subjectByGuid[guid]
    return subject ~= nil and subject.friendly == true
end

function Recorder.HealWin(guid)
    local subject = subjectByGuid[guid]
    return subject ~= nil and subject.heal == true
end

function Recorder.Decided()
    for _, subject in ipairs(subjects) do
        if subject.boss and (subject.hidden or (subject.friendly and not subject.heal and not subject.won)) then
            return false
        end
    end
    return true
end

function Recorder.Below(guid)
    local subject = subjectByGuid[guid]
    return subject ~= nil and subject.below == true and not subject.won
end

function Recorder.SubjectHealed(guid, t)
    local subject = subjectByGuid[guid]
    if subject and Won(subject, t, "heal") then
        ns.Session.BossWon(t - t0ms)
    end
end

local function OnFaction(unit)
    local subject = unit and subjectByGuid[UnitGUID(unit) or ""]
    if not subject or subject.friendly then return end
    local t = Abs()
    if SampleHealth(subject, t) then
        ns.Session.BossWon(t - t0ms)
    end
end

function Recorder.IsSubject(guid)
    return subjectByGuid[guid] ~= nil
end

local frame = CreateFrame("Frame")
local playerGUID
local book = { names = {} }
local runes = false
local clearCalls, noCleu, cleuAtLastCast, lastCastT = 0, 0, 0, nil
local fpsSum, fpsCount, fpsMin = 0, 0, nil
local auraP, foreign = 0, 0
local lastGcdStart, lastGcdDuration = 0, 0

local function BookId(name, rank)
    if not name then return 0 end
    local ranks = book.names[name]
    return ranks and ranks[rank or ""]
end

local function CastLine(t, tag, sp, name, rank, rest, pre)
    if not sp then
        sp = name and Stream.SpellName(name, rank) or 0
    end
    return Timed(t, tag, (pre or "") .. ";" .. Hex(sp) .. (rest or ""))
end

Recorder.CastLine = CastLine

local function Gcd(t)
    if not book.gcd then
        return 0, 0
    end
    local start, duration = GetSpellCooldown(book.gcd)
    if start > 0 and duration > 0 then
        return floor(start * 1000 + 0.5) - t, floor(duration * 1000 + 0.5)
    end
    return 0, 0
end

function Recorder.GcdState()
    if not book.gcd then return 0, 0 end
    return GetSpellCooldown(book.gcd)
end

local function RangeBits()
    local bits = 0
    if book.gcdIndex and IsSpellInRange(book.gcdIndex, "spell", "target") == 1 then
        bits = 1
    end
    if book.meleeIndex and IsSpellInRange(book.meleeIndex, "spell", "target") == 1 then
        bits = bits + 8
    end
    if CheckInteractDistance("target", 4) then
        bits = bits + 2
    end
    if CheckInteractDistance("target", 2) then
        bits = bits + 4
    end
    return bits
end

local function Resources()
    local powerType = UnitPowerType("player")
    local power = powerType and powerType ~= 0 and UnitPower("player", powerType) or nil
    local combo = GetComboPoints("player", "target")
    local rune
    if runes then
        local state = {}
        for i = 1, 6 do
            local _, _, ready = GetRuneCooldown(i)
            state[i] = ready and GetRuneType(i) or 0
        end
        rune = concat(state)
    end
    if rune then
        return ";" .. (power and Hex(power) or "") .. ";" .. (combo > 0 and Hex(combo) or "") .. ";" .. rune
    elseif combo > 0 then
        return ";" .. (power and Hex(power) or "") .. ";" .. Hex(combo)
    elseif power then
        return ";" .. Hex(power)
    end
    return ""
end

local function Cast(t, tag, name, rank, rest)
    Row(CastLine, t, tag, BookId(name, rank), name, rank, rest)
end

local function OnSent(unit, name, rank, target, ...)
    local t = Abs()
    Probe("args.sent", 4 + select("#", ...))
    ns.Session.CastActivity()
    local onTarget = target and target ~= "" and target == UnitName("target") and "1" or "0"
    Cast(t, "N", name, rank, ";" .. onTarget)
end

local function OnStart(unit, name, rank, castID, ...)
    local t = Abs()
    Probe("args.start", 4 + select("#", ...))
    local _, _, _, _, startMs, endMs = UnitCastingInfo("player")
    local csr, ct = 0, 0
    if startMs and endMs then
        csr, ct = startMs - t, endMs - startMs
    end
    local gsr, gd = Gcd(t)
    Cast(t, "S", name, rank, ";" .. Hex(castID or 0) .. ";" .. Hex(csr) .. ";" .. Hex(ct) .. ";" .. Hex(gsr) .. ";" ..
        Hex(gd) .. ";" .. Hex(RangeBits()))
    Probe("gcd.first", gd)
    local sp = BookId(name, rank)
    if sp and not probes["ct.ref"] then
        local _, _, _, _, _, _, castTime = GetSpellInfo(sp)
        Probe("ct.ref", format("%d/%d/%d", sp, castTime or -1, ct))
    end
    SampleStats(t)
end

local function OnSucceeded(unit, name, rank, castID, ...)
    local t = Abs()
    Probe("args.succ", 4 + select("#", ...))
    local gsr, gd = Gcd(t)
    Cast(t, "C", name, rank, ";" .. Hex(castID or 0) .. ";" .. Hex(gsr) .. ";" .. Hex(gd) .. ";" ..
        Hex(UnitPower("player", 0)) .. Resources())
    local seen = ns.CombatLog.Seen()
    if active and lastCastT and seen == cleuAtLastCast and t - lastCastT > 1000 then
        noCleu = noCleu + 1
        Put(t, "W", ";nocleu;" .. noCleu)
    end
    lastCastT, cleuAtLastCast = t, seen
    local fps = GetFramerate()
    fpsSum, fpsCount = fpsSum + fps, fpsCount + 1
    if not fpsMin or fps < fpsMin then
        fpsMin = fps
    end
    SampleStats(t)
end

local function OnInterrupted(unit, name, rank, castID)
    Cast(Abs(), "X", name, rank, ";" .. Hex(castID or 0) .. ";1")
end

local function OnDelayed(unit, name, rank, castID)
    local t = Abs()
    local _, _, _, _, _, endMs = UnitCastingInfo("player")
    Cast(t, "X", name, rank, ";" .. Hex(castID or 0) .. ";2" .. (endMs and (";" .. Hex(endMs - t)) or ""))
end

local function WriteChannel(kind, name, rank)
    local t = Abs()
    local _, _, _, _, startMs, endMs = UnitChannelInfo("player")
    if kind < 3 and startMs and endMs then
        Cast(t, "Y", name, rank, ";" .. kind .. ";" .. Hex(startMs - t) .. ";" .. Hex(endMs - t))
    else
        Cast(t, "Y", name, rank, ";" .. kind)
    end
end

function Recorder.PlayerAura(t)
    Cache.Changed("UNIT_AURA")
    auraP = auraP + 1
    SheetDue(t, "UNIT_AURA")
end

local function OnStats(event)
    Cache.Changed(event)
    SheetDue(Abs(), event)
end

local function OnCooldown()
    if not book.gcd then return end
    local start, duration = GetSpellCooldown(book.gcd)
    if start == lastGcdStart and duration == lastGcdDuration then return end
    lastGcdStart, lastGcdDuration = start, duration
    if start > 0 and duration > 0 then
        local t = Abs()
        Put(t, "K", ";" .. Hex(floor(start * 1000 + 0.5) - t) .. ";" .. Hex(floor(duration * 1000 + 0.5)))
    end
end

local function TargetRow(t, guid, name, entry, level, class, hpMax)
    if not guid then
        return Timed(t, "G", "")
    end
    local u = guid == playerGUID and "p" or Stream.Unit(guid, name)
    return Timed(t, "G", ";" .. u .. ";" .. Hex(entry or 0) .. ";" .. Hex(level or 0) .. ";" .. Esc(class) .. ";" ..
        Hex(hpMax or 0))
end

local function OnTargetChanged()
    local t = Abs()
    local guid = UnitGUID("target")
    ns.CombatLog.SetTarget(guid)
    if guid then
        local info = Target.Info()
        Row(TargetRow, t, guid, info.name, info.entry, info.level, info.class, info.hpMax)
    else
        Row(TargetRow, t)
    end
    ns.ClassState.TargetChanged(t)
    if active then
        if guid then
            NpcDefense(t, guid)
        end
        ns.Session.TargetChanged(guid)
    end
end

local UNIT_HANDLERS = {
    UNIT_SPELLCAST_SENT = OnSent,
    UNIT_SPELLCAST_START = OnStart,
    UNIT_SPELLCAST_SUCCEEDED = OnSucceeded,
    UNIT_SPELLCAST_INTERRUPTED = OnInterrupted,
    UNIT_SPELLCAST_DELAYED = OnDelayed,
    UNIT_SPELLCAST_CHANNEL_START = function(unit, name, rank)
        WriteChannel(1, name, rank)
    end,
    UNIT_SPELLCAST_CHANNEL_UPDATE = function(unit, name, rank)
        WriteChannel(2, name, rank)
    end,
    UNIT_SPELLCAST_CHANNEL_STOP = function(unit, name, rank)
        WriteChannel(3, name, rank)
    end,
}
local CD_CAST = { UNIT_SPELLCAST_SENT = true, UNIT_SPELLCAST_START = true, UNIT_SPELLCAST_SUCCEEDED = true,
    UNIT_SPELLCAST_CHANNEL_START = true }
local STAT_HANDLER = {}
local EVENT_HANDLERS = {
    PLAYER_TARGET_CHANGED = OnTargetChanged,
    COMBAT_RATING_UPDATE = OnStats,
    PLAYER_DAMAGE_DONE_MODS = OnStats,
    UPDATE_SHAPESHIFT_FORM = OnStats,
    SPELL_UPDATE_COOLDOWN = OnCooldown,
    UNIT_FACTION = OnFaction,
    PLAYER_CONTROL_LOST = OnControl,
    PLAYER_CONTROL_GAINED = OnControl,
}

local CAST_EVENTS = {
    "UNIT_SPELLCAST_SENT", "UNIT_SPELLCAST_START", "UNIT_SPELLCAST_SUCCEEDED", "UNIT_SPELLCAST_INTERRUPTED",
    "UNIT_SPELLCAST_DELAYED", "UNIT_SPELLCAST_CHANNEL_START", "UNIT_SPELLCAST_CHANNEL_UPDATE",
    "UNIT_SPELLCAST_CHANNEL_STOP",
}
local STAT_EVENTS = {
    "UNIT_STATS", "UNIT_ATTACK_POWER", "UNIT_RANGED_ATTACK_POWER", "UNIT_ATTACK_SPEED", "UNIT_RANGEDDAMAGE",
    "UNIT_MAXMANA", "UNIT_RESISTANCES", "UNIT_DAMAGE", "UNIT_MAXHEALTH", "UNIT_DEFENSE",
}
for _, event in ipairs(STAT_EVENTS) do
    STAT_HANDLER[event] = true
end
local PLAYER_EVENTS = {
    "PLAYER_TARGET_CHANGED", "COMBAT_RATING_UPDATE", "PLAYER_DAMAGE_DONE_MODS", "UPDATE_SHAPESHIFT_FORM",
    "SPELL_UPDATE_COOLDOWN", "PLAYER_CONTROL_LOST", "PLAYER_CONTROL_GAINED", "UNIT_FACTION",
}

ns.OnEvent(frame, function(self, event, unit, ...)
    if STAT_HANDLER[event] then
        if unit ~= "player" then return end
        if live then
            Run(OnStats, event, event)
        end
        return
    end
    local handler = UNIT_HANDLERS[event]
    if not handler then
        if live then
            Run(EVENT_HANDLERS[event], event, unit, ...)
        end
        return
    end
    if unit ~= "player" then
        foreign = foreign + 1
        return
    end
    if not active then
        ns.Session.ArmedCast(event, unit, ...)
    end
    if live then
        if CD_CAST[event] then
            ns.Cooldowns.Cast((...))
        end
        FlushDue()
        Run(handler, event, unit, ...)
    end
end)

local function RegisterUnit(event, ...)
    ns.RegisterUnit(frame, event, ...)
end

local function Listen()
    for _, event in ipairs(CAST_EVENTS) do
        RegisterUnit(event, "player")
    end
    for _, event in ipairs(STAT_EVENTS) do
        pcall(RegisterUnit, event, "player")
    end
    for _, event in ipairs(PLAYER_EVENTS) do
        frame:RegisterEvent(event)
    end
end

function Recorder.Arm()
    if live then return end
    RegisterUnit("UNIT_SPELLCAST_SENT", "player")
    RegisterUnit("UNIT_SPELLCAST_START", "player")
end

function Recorder.Disarm()
    if not live then
        frame:UnregisterAllEvents()
    end
end

function Recorder.SetBook(info)
    book = info or { names = {} }
end

function Recorder.Book()
    return book
end

function Recorder.Active()
    return active
end

function Recorder.Live()
    return live
end

function Recorder.AddCpu(where, spent)
    if active then
        AddCpu(where, spent)
    end
end

local function InitialState(t, links)
    ResetStats()
    ownFrame = false
    Try("begin", ns.Units.Begin, t)
    Jobs.Yield()
    Try("begin", SampleStats, t, "b")
    flight = false
    Try("begin", CheckFlight, t)
    lastGcdStart, lastGcdDuration = 0, 0
    Try("begin", OnCooldown)
    Try("begin", ns.ClassState.Begin, t, links)
    Try("begin", ns.Pet.Begin, t)
end

Stream.OnReset(function(t)
    FlushDue()
    if live and not active then
        ResetStats()
        SampleStats(t, "b")
        flight = false
        CheckFlight(t)
        lastGcdStart, lastGcdDuration = 0, 0
        OnCooldown()
        ns.ClassState.Begin(t)
        ns.Pet.Begin(t)
    end
end)

PrepRest = function()
    prepRest = false
    if not live or active then return end
    local t = Abs()
    Try("prep", ns.ClassState.Begin, t)
    Try("prep", ns.Pet.Begin, t)
end

function Recorder.Prep(on)
    FlushDue()
    if on then
        if live then return end
        live = true
        playerGUID = UnitGUID("player")
        Stream.StartRing()
        ns.CombatLog.Listen(true)
        Listen()
        local t = Abs()
        ResetStats()
        Try("prep", ns.Units.Live, true)
        Try("prep", SampleStats, t, "b")
        Try("prep", ns.Roster.Kick)
        Try("prep", MeasureApi)
        prepRest = Stream.Frame() + 1
    else
        prepRest = false
        if not live or active then return end
        live = false
        Stream.StopRing()
        ns.CombatLog.Listen(false)
        ns.Units.Live(false)
        ns.ClassState.Stop()
        ns.Pet.Stop()
        frame:UnregisterAllEvents()
    end
end

function Recorder.Prepping()
    return live and not active
end

local function ZodiacRaw()
    local ids = {}
    for i = 1, D.AURA_SCAN do
        local name, _, _, _, _, _, _, _, _, _, spellId = UnitAura("player", i, ZODIAC_RAW)
        if not name then break end
        ids[#ids + 1] = spellId or 0
    end
    return #ids > 0 and concat(ids, ",") or "0"
end

StartProbes = function(t)
    if firstPart then
        firstPart = false
        Put(t, "W", ";load;" .. (Store.loadProbe or ""))
    end
    if Store.capDropped then
        Store.capDropped = false
        Put(t, "W", ";capdrop;" .. floor((Store.liveKB0 or 0) + 0.5))
    end
    local found = {}
    for _, filter in ipairs({ "HELPFUL", "HARMFUL" }) do
        for i = 1, D.AURA_SCAN do
            local name, _, _, _, _, _, _, _, _, _, spellId = UnitAura("player", i, filter)
            if not name then break end
            for _, id in ipairs(PROBE_50172) do
                if spellId == id then
                    found[#found + 1] = id .. ":" .. (filter == "HELPFUL" and "b" or "h")
                end
            end
        end
    end
    Put(t, "W", ";p50172;" .. (#found > 0 and concat(found, ",") or "0"))
    Probe("keep.31821", 1)
    for _, name in ipairs(CVARS) do
        local ok, value = pcall(GetCVar, name)
        Put(t, "W", ";cvar;" .. Esc(name .. "=" .. ((ok and value) and tostring(value) or "")))
    end
    local unit = C_Unit
    if unit and unit.GetZodiacByDebuff and unit.GetZodiacByDebuff("player") == nil then
        Put(t, "W", ";zodraw;" .. ZodiacRaw())
    end
end

local function ClockStep()
    local first = debugprofilestop()
    local changed
    for _ = 1, CLOCK_READS do
        local now = debugprofilestop()
        if now ~= first then
            if changed then return (now - changed) * 1000 end
            changed, first = now, now
        end
    end
    return nil
end

local function ApiRound()
    local run = apiRun
    if apiCost or not run or not live then return end
    if ns.InCombat() then
        apiTimer.Start(1)
        return
    end
    local out = {}
    local start = debugprofilestop()
    for _ = 1, APICOST_N do
        ReadSheet(out)
    end
    run.sheet = run.sheet + debugprofilestop() - start
    local unit = UnitGUID("target") and "target" or "player"
    run.unit = run.unit or unit
    start = debugprofilestop()
    for _ = 1, APICOST_N do
        for _, filter in ipairs({ "HELPFUL", "HARMFUL" }) do
            for i = 1, D.AURA_SCAN do
                if not UnitAura(unit, i, filter) then break end
                run.auras = run.auras + 1
            end
        end
    end
    run.scan = run.scan + debugprofilestop() - start
    run.rounds = run.rounds + 1
    if run.rounds < APICOST_ROUNDS then
        apiTimer.Start(APICOST_GAP)
        return
    end
    local n = APICOST_N * run.rounds
    local step = ClockStep()
    apiCost = format("%.1f,%.1f,%d,%s,%d,%s", run.sheet * 1000 / n, run.scan * 1000 / n, n,
        step and format("%.1f", step) or "c", floor(run.auras / n + 0.5), run.unit)
    apiRun = nil
end

apiTimer = ns.NewTimer(function()
    Try("prep", ApiRound)
end)

MeasureApi = function()
    if apiCost then return end
    apiRun = apiRun or { sheet = 0, scan = 0, auras = 0, rounds = 0 }
    if not apiTimer.running then
        apiTimer.Start(APICOST_GAP)
    end
end

local function ApiCost(t)
    if apiCost then
        Put(t, "W", ";apicost;" .. apiCost)
    end
end

function Recorder.Begin(mode, list, links)
    if prepRest then
        PrepRest()
    end
    FlushDue()
    playerGUID = UnitGUID("player")
    t0 = GetTime()
    t0ms = floor(t0 * 1000 + 0.5)
    probes = {}
    errors, errorCount, errorKinds = {}, 0, 0
    cpuMs, cpuMax, cpuBy = 0, 0, {}
    cpuMaxBy, cpuMaxT, cpuMaxFrame = nil, nil, nil
    local _, class = UnitClass("player")
    runes = class == "DEATHKNIGHT"
    clearCalls, noCleu, cleuAtLastCast, lastCastT = 0, 0, 0, nil
    fpsSum, fpsCount, fpsMin = 0, 0, nil
    auraP, foreign = 0, 0
    subjects, subjectByGuid = {}, {}
    defended = {}
    subjectWarned = false
    lastTick, ticks, encounterTicks = nil, 0, 0
    recalc = nil

    Store.Write(ns.SyncLine("start", nil, t0))
    local wasLive = live
    live = true
    active = true
    Stream.Begin(t0ms)
    ns.CombatLog.Begin(playerGUID, UnitGUID("target"))
    if not wasLive then
        ns.CombatLog.Listen(true)
        Listen()
    end
    local t = Abs()
    Try("begin", ApiCost, t)
    InitialState(t, links)
    Jobs.Yield()
    pullRest = { frame = Stream.Frame() + 1, t = t, step = 1 }
    ns.Roster.Begin()
    for _, info in ipairs(list or {}) do
        AddSubject(info, t)
    end
    lastTick = t
    return t0
end

function Recorder.AddSubject(info)
    if active then
        return AddSubject(info, info and info.t or Abs())
    end
end

function Recorder.Pull()
    if active then
        ns.Roster.Pull(Abs())
    end
end

function Recorder.Throttle()
    if pullRest then
        PullRest(true)
    end
    FlushDue()
    ns.Cooldowns.Stop()
    frame:UnregisterAllEvents()
    ns.CombatLog.Pause()
    ns.ClassState.Stop()
    ns.Pet.Stop()
    ns.Units.Live(false)
end

local function EndProbes(t)
    local units = ns.Units.Counters()
    local counters = Stream.Counters()
    if counters.syncSum > 0 then
        Put(t, "W", ";ringsync;" .. counters.syncSum)
        counters.syncSum = 0
    end
    Put(t, "W", ";insp;" .. ns.Roster.Counters())
    Put(t, "W", ";faraura;" .. units.far .. "," .. units.farAura)
    local copyUs = counters.copyN > 0 and counters.copyMs * 1000 / counters.copyN or 0
    local encUs = counters.encN > 0 and counters.encMs * 1000 / counters.encN or 0
    Put(t, "W", ";p9;" .. format("%.2f,%.2f,,%d,%d,%d,%s", copyUs, encUs, counters.encN, counters.copyN,
        counters.copyZero, counters.copyMin and format("%.1f", counters.copyMin * 1000) or ""))
    Put(t, "W", ";hfreq;" .. units.allyHealth .. "," .. units.enemyPolls .. "," .. units.enemyChanges .. "," ..
        (Abs() - units.startMs))
    Put(t, "W", ";uflags;" .. units.flagsPlayer .. "," .. units.flagsBoss .. "," .. units.defense)
    Put(t, "W", ";vis;" .. units.visDeath .. "," .. units.visHealth)
end

function Recorder.End(keepLive)
    if not active then return nil end
    if pullRest then
        PullRest(true)
    end
    FlushDue()
    local t = Abs()
    for _, subject in ipairs(subjects) do
        SampleHealth(subject, t, true)
    end
    Try("end", EndProbes, t)
    local stream = Stream.End()
    ns.Cooldowns.Stop()
    active = false
    ns.Units.End()
    local class = ns.ClassState.Stop()
    local pet = ns.Pet.Stop()
    local cleu = ns.CombatLog.End()
    live = false
    frame:UnregisterAllEvents()
    ns.CombatLog.Listen(false)
    ns.Units.Live(false)
    local parts = {}
    for where, ms in pairs(cpuBy) do
        parts[#parts + 1] = format("%s:%.3f", where, ms)
    end
    table.sort(parts)
    return {
        t = t - t0ms,
        cpuMs = cpuMs,
        cpuMaxMs = cpuMax,
        cpuBy = concat(parts, ","),
        cpuMaxBy = cpuMaxBy,
        cpuMaxT = cpuMaxT,
        cpuMaxFrame = cpuMaxFrame,
        frames = stream.frames,
        evMaxFrame = stream.evMaxFrame,
        ringMax = stream.ringMax,
        ringSync = stream.ringSync,
        encMs = stream.encMs,
        encMaxMs = stream.encMaxMs,
        dx = stream.dx,
        ctx = stream.ctx,
        units = stream.units,
        spells = stream.spells,
        preRows = stream.preRows,
        fpsAvg = fpsCount > 0 and fpsSum / fpsCount or nil,
        fpsMin = fpsMin,
        noCleu = noCleu,
        clear = clearCalls,
        succCast = cleu.succCast,
        cleuEvents = cleu.seen,
        errors = errorCount,
        auraP = auraP,
        foreign = foreign,
        subjects = #subjects,
        ticks = ticks,
        encounterTicks = encounterTicks,
        ownDamage = cleu.ownDamage,
        ladderDamage = cleu.ladderDamage,
        gameDamage = cleu.gameDamage,
        firstHit = cleu.firstHit and (cleu.firstHit - t0ms) or nil,
        targetDied = cleu.targetDied and (cleu.targetDied - t0ms) or nil,
        power = class.power,
        powerUnit = class.powerUnit,
        petEvents = pet.events,
    }
end

function Recorder.OnClear()
    if not active then return end
    clearCalls = clearCalls + 1
    Put(Abs(), "W", ";clear;" .. clearCalls)
end
