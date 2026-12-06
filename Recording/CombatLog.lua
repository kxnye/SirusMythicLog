local _, ns = ...

local CombatLog = {}
ns.CombatLog = CombatLog

local Stream, Recorder, Units, Roster = ns.Stream, ns.Recorder, ns.Units, ns.Roster

local Run, Probe, OwnEvent, Fail = Recorder.Run, Recorder.Probe, Recorder.OwnEvent, Recorder.Fail
local Cleu = Stream.Cleu
local find, floor = string.find, math.floor
local select, tonumber, type, pcall, debugprofilestop = select, tonumber, type, pcall, debugprofilestop
local Now, Mark = Stream.Now, Stream.Mark

local NIL_GUID = "0x0000000000000000"
local HOSTILE = 64
local TYPE_PLAYER = 1024
local CONTROL_PLAYER = 256
local SAMPLE_EVERY = 64
local AURA_MASTERY = 31821

local DEATH = { UNIT_DIED = true, UNIT_DESTROYED = true }
local KILL = { UNIT_DIED = true, UNIT_DESTROYED = true, PARTY_KILL = true, SPELL_INSTAKILL = true }
local HEAL = { SPELL_HEAL = true, SPELL_PERIODIC_HEAL = true }
local CAST = { SPELL_CAST_START = 1, SPELL_CAST_SUCCESS = 2 }
local SPELL_EVENT = Stream.SPELL_EVENT

local DAMAGE = setmetatable({}, {
    __index = function(list, event)
        local damage = event == "DAMAGE_SHIELD" or event == "DAMAGE_SPLIT"
            or (find(event, "_DAMAGE$") ~= nil and find(event, "DURABILITY", 1, true) == nil)
        list[event] = damage
        return damage
    end,
})

local AURA = setmetatable({}, {
    __index = function(list, event)
        local aura = find(event, "^SPELL_AURA_") ~= nil
        list[event] = aura
        return aura
    end,
})

local KIND = setmetatable({}, {
    __index = function(list, flags)
        local kind = 0
        if flags % 2 == 1 then
            kind = 1
        elseif floor(flags / 2048) % 2 == 1 and floor(flags / 256) % 2 == 0 then
            kind = floor(flags / 16) % 2 == 1 and 3 or 2
        end
        list[flags] = kind
        return kind
    end,
})

local function Keep(event, srcGUID, srcFlags, dstGUID, dstFlags, a9, a10, a11, a13)
    local s, d = KIND[srcFlags or 0], KIND[dstFlags or 0]
    if s == 1 then return true end
    if d == 1 then return not HEAL[event] end
    if d >= 2 then
        if d == 3 or AURA[event] or KILL[event] then return true end
        if DAMAGE[event] then
            local over
            if SPELL_EVENT[event] then
                over = a13
            elseif type(a9) == "string" then
                over = a11
            else
                over = a10
            end
            if (tonumber(over) or 0) > 0 then return true end
        end
    end
    if s >= 2 and srcGUID == dstGUID then return true end
    if a9 == AURA_MASTERY and (event == "SPELL_CAST_SUCCESS" or AURA[event]) and (srcFlags or 0) % 8 ~= 0 then return true end
    return event == "SPELL_CAST_SUCCESS" and (a9 == 63644 or a9 == 63645)
end

local frame = CreateFrame("Frame")
local playerGuid, targetGuid
local watched = {}
local healing = {}
local ownDamage, ladderDamage, gameDamage = 0, 0, 0
local blowGame, blowLadder = {}, {}
local firstHit, targetDied, guardians = nil, nil, {}
local seen, succCast, lastStart = 0, 0, nil
local msSeen, msFraction = 0, false
local members, checked
local recording = false
local paused = false
local sampleN = 0

local function Account(event, srcGUID, srcFlags, dstGUID, dstFlags, a1, a2, a3, a4, a5)
    if DAMAGE[event] then
        local amount, overkill
        if SPELL_EVENT[event] then
            amount, overkill = a4, a5
        else
            amount, overkill = a1, a2
        end
        amount = tonumber(amount) or 0
        overkill = tonumber(overkill) or 0
        if overkill < 0 then
            overkill = 0
        end
        local npc = dstGUID ~= playerGuid and floor((dstFlags or 0) / TYPE_PLAYER) % 2 == 0
        if dstGUID ~= playerGuid and (srcGUID == playerGuid or (srcFlags or 0) % 2 == 1) then
            ownDamage = ownDamage + amount
            if npc and floor((dstFlags or 0) / CONTROL_PLAYER) % 2 == 0 then
                gameDamage = gameDamage + amount - overkill
            end
        end
        if npc and (srcGUID == playerGuid or (guardians[srcGUID] and (srcFlags or 0) % 2 == 1)) then
            ladderDamage = ladderDamage + amount - overkill
        end
        if overkill > 0 and watched[dstGUID] then
            blowGame[dstGUID], blowLadder[dstGUID] = gameDamage, ladderDamage
        end
    elseif event == "SPELL_SUMMON" and srcGUID == playerGuid and dstGUID and dstGUID ~= NIL_GUID then
        guardians[dstGUID] = true
    end
end

local function Hostile(flags)
    return floor((flags or 0) / HOSTILE) % 2 == 1
end

local function Discover(guid, name, flags, subevent, t)
    checked[guid] = true
    if DEATH[subevent] or not Hostile(flags) then return end
    local entry = ns.Target.Entry(guid)
    if members[entry] then
        ns.Session.Discovered(guid, name, entry, t)
    end
end

local function Stamp(timestamp)
    if msSeen >= 10 then return end
    msSeen = msSeen + 1
    if timestamp ~= floor(timestamp) then
        msFraction = true
    end
    if msSeen == 10 or msFraction then
        Probe("cleu.ms", msFraction and 1 or 0)
        msSeen = 10
    end
end

local function OnEncoded(s, t)
    local event, srcGUID, srcFlags, dstGUID, dstFlags = s[2], s[3], s[5], s[6], s[8]
    Units.Want(srcGUID, srcFlags)
    Units.Want(dstGUID, dstFlags)
    if DAMAGE[event] then
        Units.Hurt(dstGUID, t)
    end
    if event == "SPELL_CAST_SUCCESS" and srcGUID ~= playerGuid then
        Roster.SpellCast(srcGUID, s[9])
    end
    if Stream.Mode() ~= "part" or not recording then return end
    Stamp(s[1])
    if DEATH[event] and dstGUID then
        Units.Died(dstGUID, t)
    end
    if not firstHit and DAMAGE[event] and dstGUID ~= playerGuid
        and (srcGUID == playerGuid or (srcFlags or 0) % 2 == 1) then
        firstHit = t
    elseif DEATH[event] and (dstGUID == targetGuid or watched[dstGUID]) then
        targetDied = t
    end
    local code = srcGUID == playerGuid and CAST[event]
    if code == 1 then
        lastStart = s[9]
    elseif code == 2 and s[9] == lastStart then
        succCast = succCast + 1
    end
    if members then
        if srcGUID and not checked[srcGUID] then
            Discover(srcGUID, s[4], srcFlags, event, t)
        end
        if dstGUID and not checked[dstGUID] then
            Discover(dstGUID, s[7], dstFlags, event, t)
        end
    end
    Account(event, srcGUID, srcFlags, dstGUID, dstFlags, s[9], s[10], s[11], s[12], s[13])
    if DEATH[event] and watched[dstGUID] then
        Recorder.SubjectDied(dstGUID, t)
    elseif healing[dstGUID] and HEAL[event] and (tonumber(s[13]) or 0) > 0 and Recorder.Below(dstGUID) then
        healing[dstGUID] = nil
        Recorder.SubjectHealed(dstGUID, t)
    end
end

Stream.OnCleu(OnEncoded)

local function OnDropped(event, srcGUID, srcName, srcFlags, dstGUID, dstName, dstFlags)
    Units.Want(srcGUID, srcFlags)
    Units.Want(dstGUID, dstFlags)
    local t = Now()
    if DAMAGE[event] then
        Units.Hurt(dstGUID, t)
    end
    if Stream.Mode() ~= "part" or not recording then return end
    if DEATH[event] and dstGUID then
        Units.Died(dstGUID, t)
        if dstGUID == targetGuid then
            targetDied = t
        end
    end
    if members then
        if srcGUID and not checked[srcGUID] then
            Discover(srcGUID, srcName, srcFlags, event, t)
        end
        if dstGUID and not checked[dstGUID] then
            Discover(dstGUID, dstName, dstFlags, event, t)
        end
    end
end

local function OnPaused(timestamp, event, srcGUID, srcName, srcFlags, dstGUID, dstName, dstFlags, ...)
    Account(event, srcGUID, srcFlags, dstGUID, dstFlags, ...)
    local t = Recorder.Abs()
    if DEATH[event] and watched[dstGUID] then
        Recorder.SubjectDied(dstGUID, t)
    end
end

frame:SetScript("OnEvent", function(self, event, timestamp, subevent, srcGUID, srcName, srcFlags, dstGUID, dstName,
    dstFlags, a9, a10, a11, a12, a13, ...)
    seen = seen + 1
    if paused then
        Run(OnPaused, "cleu", timestamp, subevent, srcGUID, srcName, srcFlags, dstGUID, dstName, dstFlags, a9, a10, a11,
            a12, a13, ...)
        return
    end
    if not Keep(subevent, srcGUID, srcFlags, dstGUID, dstFlags, a9, a10, a11, a13) then
        Mark(timestamp)
        local ok, err = pcall(OnDropped, subevent, srcGUID, srcName, srcFlags, dstGUID, dstName, dstFlags)
        if not ok then
            Fail("cleu", err)
        end
        return
    end
    if srcGUID == playerGuid then
        OwnEvent()
    elseif dstGUID == playerGuid and subevent == "SPELL_INTERRUPT" then
        ns.Cooldowns.Interrupted()
    end
    sampleN = sampleN + 1
    if sampleN >= SAMPLE_EVERY then
        sampleN = 0
        local start = debugprofilestop()
        Cleu(timestamp, subevent, srcGUID, srcName, srcFlags, dstGUID, dstName, dstFlags, a9, a10, a11, a12, a13, ...)
        local spent = debugprofilestop() - start
        local counters = Stream.Counters()
        counters.copyMs = counters.copyMs + spent
        counters.copyN = counters.copyN + 1
        if spent <= 0 then
            counters.copyZero = counters.copyZero + 1
        elseif not counters.copyMin or spent < counters.copyMin then
            counters.copyMin = spent
        end
        return
    end
    Cleu(timestamp, subevent, srcGUID, srcName, srcFlags, dstGUID, dstName, dstFlags, a9, a10, a11, a12, a13, ...)
end)

function CombatLog.Listen(on)
    if on then
        frame:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
    else
        frame:UnregisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
    end
end

function CombatLog.Begin(player, target)
    playerGuid, targetGuid = player, target
    watched, healing = {}, {}
    ownDamage, ladderDamage, gameDamage = 0, 0, 0
    blowGame, blowLadder = {}, {}
    firstHit, targetDied, guardians = nil, nil, {}
    seen, succCast, lastStart = 0, 0, nil
    msSeen, msFraction = 0, false
    members, checked = nil, nil
    paused = false
    recording = true
end

function CombatLog.Members(entries)
    members, checked = entries, entries and {} or nil
end

function CombatLog.SetTarget(guid)
    targetGuid = guid
end

function CombatLog.Seen()
    return seen
end

function CombatLog.Damage()
    return gameDamage, ladderDamage
end

function CombatLog.AtBlow(guid)
    if blowGame[guid] == nil then return nil end
    return blowGame[guid], blowLadder[guid]
end

function CombatLog.Watch(guid, n, friendly)
    watched[guid] = n
    healing[guid] = friendly or nil
end

function CombatLog.Pause()
    Stream.Flush()
    paused = true
end

function CombatLog.End()
    Stream.Flush()
    recording = false
    paused = false
    return { seen = seen, succCast = succCast, ownDamage = ownDamage, ladderDamage = ladderDamage,
        gameDamage = gameDamage, firstHit = firstHit, targetDied = targetDied }
end
