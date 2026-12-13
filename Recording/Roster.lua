local _, ns = ...

local Roster = {}
ns.Roster = Roster

local Store, Stream, Recorder = ns.Store, ns.Stream, ns.Recorder
local Hex, Esc, KV = ns.Hex, ns.Esc, ns.KV

local format, match, sub, gsub = string.format, string.match, string.sub, string.gsub
local concat = table.concat

local STEP = 0.5
local GAP = 1.5
local TIMEOUT = 2.5
local TRIES = 3
local FOREIGN_PAUSE = 3
local PULL_FRESH = 90
local GLYPH_WINDOW = 3
local SLOTS = 19
local RANK = "0123456789abcdefghijklmnopqrstuvwxyz"
local ZODIAC_FILTER = "HARMFUL|NOT_CANCELABLE"
local BUFFER_CLASS = { DRUID = true, SHAMAN = true, PALADIN = true, WARLOCK = true }
local SPEC_SPELLS = { [63644] = true, [63645] = true }
local LOOK_SLOTS = { 1, 3, 5, 6, 7, 8, 9, 10, 15, 16, 17, 18 }

local ZODIAC = { [150842] = true }
for id = 371788, 371810 do
    ZODIAC[id] = true
end

local counters = { req = 0, ok = 0, far = 0, timeout = 0, busy = 0, combat = 0, foreign = 0, frame = 0, inv = 0, spec = 0,
    pull = 0 }
local COUNTER_KEYS = { "req", "ok", "far", "timeout", "busy", "combat", "foreign", "frame", "inv", "spec", "pull" }
local members, tokenOf = {}, {}
local done, tries, glyphs, waitItem, due, looks = {}, {}, {}, {}, {}, {}
local inflight, lastReq, foreignAt, pullFor = nil, 0, 0, nil
local ownCall = false
local mentioned = {}
local timer

local function Members()
    local list = {}
    local raid = GetNumRaidMembers()
    if raid > 0 then
        for i = 1, raid do
            list[#list + 1] = { tok = "raid" .. i, index = i }
            list[#list + 1] = { tok = "raidpet" .. i, owner = "raid" .. i }
        end
        return list, "raid", raid
    end
    list[1] = { tok = "player" }
    list[2] = { tok = "pet", owner = "player" }
    local party = GetNumPartyMembers()
    for i = 1, party do
        list[#list + 1] = { tok = "party" .. i }
        list[#list + 1] = { tok = "partypet" .. i, owner = "party" .. i }
    end
    return list, party > 0 and "party" or "solo", party + 1
end

local function Refresh()
    local list, kind, size = Members()
    members, tokenOf = {}, {}
    local buffers = {}
    for _, member in ipairs(list) do
        local guid = UnitGUID(member.tok)
        if guid then
            member.guid = guid
            members[#members + 1] = member
            if not tokenOf[guid] or member.tok ~= "player" then
                tokenOf[guid] = member.tok
            end
            local _, class = UnitClass(member.tok)
            member.class = class
            if not member.owner and BUFFER_CLASS[class] and member.tok ~= "player" then
                buffers[member.tok] = true
            end
        end
    end
    ns.Units.SetBuffers(buffers)
    return kind, size
end

local function Zodiac(token)
    local found = {}
    for i = 1, 40 do
        local name, _, _, _, _, _, _, _, _, _, spellId = UnitAura(token, i, ZODIAC_FILTER)
        if not name then break end
        if ZODIAC[spellId] then
            found[#found + 1] = Hex(spellId)
        end
    end
    return #found > 0 and concat(found, ",") or nil
end

local function Stripped(text)
    return (gsub(gsub(gsub(text, ";at=[^;]*", ""), ";gt=[^;]*", ""), ";how=[^;]*", ""))
end

local function Trusted(text)
    return text ~= nil and match(text, ";how=self") ~= nil
end

local function InspectBlock(guid)
    local text = Store.InspectOf(guid)
    if not done[guid] or due[guid] == "spec" or not Trusted(text) then return nil end
    local key = guid .. ":inspect"
    local id, last = Store.LastStatic(key)
    if id and Stripped(last) == Stripped(text) and Trusted(last) then return id end
    return Store.Static(key, text)
end

local function RosterRow(t, kind, size, list)
    Stream.Reserve(#list * 2)
    local ids = {}
    local playerGuid = UnitGUID("player")
    for i, member in ipairs(list) do
        ids[i] = member.guid == playerGuid and "p" or Stream.Unit(member.guid, member.name)
    end
    local byToken = {}
    for i, member in ipairs(list) do
        byToken[member.tok] = ids[i]
    end
    Stream.Timed(t, "RS", ";" .. Hex(#list) .. ";" .. kind .. ";" .. Hex(size))
    local blocks = {}
    for i, member in ipairs(list) do
        local parts = { "RM", ids[i], Esc(member.tok), Esc(member.class), Esc(member.race), Hex(member.level or 0),
            Hex(member.group or 1), member.owner and byToken[member.owner] or "", Hex(member.st or 0),
            member.insp and tostring(member.insp) or "", member.zod or "" }
        local last = #parts
        while last > 2 and parts[last] == "" do
            last = last - 1
        end
        Stream.Raw(concat(parts, ";", 1, last))
        if member.insp and not mentioned[member.insp] then
            blocks[#blocks + 1] = member.insp
        end
    end
    for _, id in ipairs(blocks) do
        mentioned[id] = true
        Stream.Raw("STATIC;id=" .. id)
    end
end

function Roster.Pull(t)
    local kind, size = Refresh()
    local list = {}
    local playerGuid = UnitGUID("player")
    for _, member in ipairs(members) do
        local token = member.tok
        local _, class = UnitClass(token)
        local _, race = UnitRace(token)
        local st = 0
        if UnitIsConnected(token) then st = st + 1 end
        if UnitIsDeadOrGhost(token) then st = st + 2 end
        if UnitIsVisible(token) then st = st + 4 end
        local group = 1
        if member.index then
            local _, _, subgroup = GetRaidRosterInfo(member.index)
            group = subgroup or 1
        end
        list[#list + 1] = {
            guid = member.guid, name = UnitName(token), tok = token, class = class, race = race,
            level = UnitLevel(token), group = group, owner = member.owner, st = st,
            insp = member.guid ~= playerGuid and not member.owner and InspectBlock(member.guid) or nil,
            zod = member.guid == playerGuid and Zodiac(token) or nil,
        }
    end
    Stream.Row(RosterRow, t, kind, size, list)
end

function Roster.Begin()
    mentioned = {}
end

function Roster.Counters()
    local parts = {}
    for i, key in ipairs(COUNTER_KEYS) do
        parts[i] = counters[key]
        counters[key] = 0
    end
    return concat(parts, ",")
end

local function Inspecting()
    return InspectFrame ~= nil and InspectFrame:IsShown()
end

local function Rank(value)
    value = tonumber(value) or 0
    if value < 0 or value > 35 then return "_" end
    return sub(RANK, value + 1, value + 1)
end

local function Talents(active)
    local points, tabs = {}, {}
    for tab = 1, GetNumTalentTabs(true) or 0 do
        local _, _, spent = GetTalentTabInfo(tab, true, false, active)
        points[tab] = tostring(spent or 0)
        local ranks = {}
        for index = 1, GetNumTalents(tab, true) or 0 do
            local name, _, _, _, rank = GetTalentInfo(tab, index, true, false, active)
            ranks[index] = name and Rank(rank) or "_"
        end
        tabs[tab] = concat(ranks)
    end
    return concat(points, "/"), concat(tabs, "/")
end

local function Gear(token)
    local slots, missing = {}, false
    for slot = 1, SLOTS do
        local link = GetInventoryItemLink(token, slot)
        local body = link and match(link, "item:([^|]+)")
        if body then
            slots[slot] = body
        else
            local id = GetInventoryItemID and GetInventoryItemID(token, slot)
            if id then
                slots[slot] = "?" .. id
                missing = missing or {}
                missing[id] = true
            else
                slots[slot] = ""
            end
        end
    end
    return concat(slots, ","), missing
end

local function Glyphs(guid)
    local known = glyphs[guid]
    if not known or GetTime() - known.at > GLYPH_WINDOW then return nil end
    return known.list
end

local function Look(token)
    if not UnitIsVisible(token) then return nil end
    local parts, any = {}, false
    for i, slot in ipairs(LOOK_SLOTS) do
        local id = GetInventoryItemID and GetInventoryItemID(token, slot)
        local link = GetInventoryItemLink(token, slot)
        local real = link and match(link, "item:(%-?%d+:%-?%d+)")
        if id or real then
            any = true
        end
        parts[i] = (id or "") .. "/" .. (real or "")
    end
    return any and concat(parts, ",") or "?"
end

local function Read(guid, token)
    local how = "other"
    if Inspecting() then
        how = "frame"
        counters.frame = counters.frame + 1
    elseif inflight and inflight.guid == guid and inflight.own then
        how = "self"
    end
    local groups = GetNumTalentGroups(true) or 1
    local active = GetActiveTalentGroup(true) or 1
    local points, talents = Talents(active)
    local other, points2, talents2
    if groups > 1 then
        other = active == 1 and 2 or 1
        points2, talents2 = Talents(other)
    end
    local gear, missing = Gear(token)
    local _, class = UnitClass(token)
    local _, race = UnitRace(token)
    local text = KV("IN", "g", guid, "at", time(), "gt", format("%.3f", GetTime()), "name", UnitName(token),
        "class", class, "race", race, "lvl", UnitLevel(token), "how", how, "groups", groups, "active", active,
        "pts", points, "tal", talents, "gear", gear, "gly", Glyphs(guid), "g2", other, "pts2", points2, "tal2", talents2)
    Store.Inspected(guid, text)
    tries[guid] = nil
    if how == "self" then
        done[guid] = GetTime()
        due[guid] = nil
    else
        due[guid] = due[guid] or how
    end
    looks[guid] = Look(token)
    waitItem[guid] = missing or nil
    counters.ok = counters.ok + 1
    if Recorder.Active() then
        local id = InspectBlock(guid)
        if id and not mentioned[id] then
            mentioned[id] = true
            Stream.RawLine("STATIC;id=" .. id, Recorder.Abs())
        end
    end
end

local function OnTalents(guid)
    if not guid and inflight then
        guid = inflight.guid
    end
    local token = guid and tokenOf[guid]
    if inflight and inflight.guid == guid then
        inflight.answered = true
    end
    if not token or UnitGUID(token) ~= guid then return end
    Read(guid, token)
    if inflight and inflight.guid == guid then
        inflight = nil
    end
end

local function OnGlyphs(guid)
    local token = guid and tokenOf[guid]
    if not token or not C_Inspect or not C_Inspect.GetGlyphSocketInfo then return end
    local list = {}
    for slot = 1, 6 do
        local _, spell = C_Inspect.GetGlyphSocketInfo(token, slot)
        list[slot] = spell and tostring(spell) or ""
    end
    glyphs[guid] = { at = GetTime(), list = concat(list, ",") }
    local text = Store.InspectOf(guid)
    local at = text and tonumber(match(text, ";gt=([%d%.]+)"))
    if at and GetTime() - at <= GLYPH_WINDOW and not match(text, ";gly=") then
        Store.Inspected(guid, text .. ";gly=" .. glyphs[guid].list)
    end
end

local AUTHORS_FRESH = 5
local authors, authorsAt = nil, -AUTHORS_FRESH

local function Next()
    local me = UnitGUID("player")
    local later
    for _, member in ipairs(members) do
        local guid = member.guid
        if not member.owner and guid ~= me and UnitIsPlayer(member.tok)
            and (not done[guid] or due[guid] or waitItem[guid] == "retry")
            and (tries[guid] or 0) < TRIES then
            if member.class == "DRUID" then return member end
            local now = GetTime()
            if now - authorsAt >= AUTHORS_FRESH then
                authors, authorsAt = ns.Units.AuraCasters(), now
            end
            if authors[guid] then return member end
            later = later or member
        end
    end
    return later
end

local function Allowed()
    return Recorder.Live() and (GetNumRaidMembers() > 0 or GetNumPartyMembers() > 0)
end

local function Tick()
    if not Allowed() then return end
    timer.Start(STEP)
    local now = GetTime()
    if inflight then
        if now - inflight.at < TIMEOUT then return end
        if not inflight.answered then
            counters.timeout = counters.timeout + 1
        end
        inflight = nil
    end
    local member = Next()
    if not member then return end
    if ns.InCombat() then
        counters.combat = counters.combat + 1
        return
    end
    if Inspecting() or now - foreignAt < FOREIGN_PAUSE then
        counters.busy = counters.busy + 1
        return
    end
    if now - lastReq < GAP then return end
    local token = member.tok
    if UnitGUID(token) ~= member.guid then
        Refresh()
        return
    end
    if not UnitIsConnected(token) or not CheckInteractDistance(token, 1) then
        counters.far = counters.far + 1
        tries[member.guid] = (tries[member.guid] or 0) + 1
        return
    end
    if CanInspect and not CanInspect(token) then
        counters.far = counters.far + 1
        tries[member.guid] = (tries[member.guid] or 0) + 1
        return
    end
    tries[member.guid] = (tries[member.guid] or 0) + 1
    if waitItem[member.guid] == "retry" then
        waitItem[member.guid] = nil
    end
    lastReq = now
    inflight = { guid = member.guid, at = now, own = true }
    counters.req = counters.req + 1
    ownCall = true
    local ok = pcall(NotifyInspect, token)
    ownCall = false
    if not ok then
        inflight = nil
    end
end

timer = ns.NewTimer(function()
    local ok, err = pcall(Tick)
    if not ok then
        Recorder.Fail("insp", err)
    end
end)

local function Kick()
    if not timer.running and Allowed() then
        timer.Start(STEP)
    end
end
Roster.Kick = Kick

local function Mark(guid, why)
    if not guid or not tokenOf[guid] or guid == UnitGUID("player") then return end
    if not due[guid] then
        due[guid] = why
        counters[why] = counters[why] + 1
    end
    tries[guid] = nil
    Kick()
end

function Roster.BeforePull(guid)
    if guid and guid == pullFor then return end
    pullFor = guid
    Refresh()
    local now = GetTime()
    local authors = ns.Units.AuraCasters()
    for _, member in ipairs(members) do
        local guid = member.guid
        if not member.owner and done[guid] and now - done[guid] >= PULL_FRESH then
            local _, class = UnitClass(member.tok)
            if BUFFER_CLASS[class] or authors[guid] then
                Mark(guid, "pull")
            end
        end
    end
end

function Roster.SpellCast(guid, spell)
    if SPEC_SPELLS[spell] then
        Mark(guid, "spec")
    end
end

local frame = CreateFrame("Frame")
ns.OnEvent(frame, function(_, event, arg)
    if event == "INSPECT_TALENT_READY" then
        Recorder.Run(OnTalents, "insp", arg)
    elseif event == "INSPECT_GLYPH_INFO_UPDATE" then
        Recorder.Run(OnGlyphs, "insp", arg)
    elseif event == "UNIT_INVENTORY_CHANGED" then
        local guid = arg and arg ~= "player" and UnitGUID(arg)
        if guid and tokenOf[guid] and done[guid] then
            local look = Look(arg)
            if look and (look == "?" or look ~= looks[guid]) then
                looks[guid] = look
                Mark(guid, "inv")
            end
        end
    elseif event == "GET_ITEM_INFO_RECEIVED" then
        local any = false
        for guid, wait in pairs(waitItem) do
            if type(wait) == "table" and (arg == nil or wait[arg]) then
                waitItem[guid] = "retry"
                tries[guid] = nil
                any = true
            end
        end
        if any then
            Kick()
        end
    elseif event == "PLAYER_REGEN_ENABLED" then
        for guid in pairs(tries) do
            if not done[guid] or due[guid] then
                tries[guid] = nil
            end
        end
        Kick()
    else
        Refresh()
        Kick()
    end
end)

for _, event in ipairs({ "INSPECT_TALENT_READY", "UNIT_INVENTORY_CHANGED", "RAID_ROSTER_UPDATE",
    "PARTY_MEMBERS_CHANGED", "PLAYER_ENTERING_WORLD", "PLAYER_REGEN_ENABLED" }) do
    pcall(frame.RegisterEvent, frame, event)
end
for _, event in ipairs({ "INSPECT_GLYPH_INFO_UPDATE", "GET_ITEM_INFO_RECEIVED" }) do
    if frame.RegisterCustomEvent then
        pcall(frame.RegisterCustomEvent, frame, event)
    else
        pcall(frame.RegisterEvent, frame, event)
    end
end

if NotifyInspect and hooksecurefunc then
    pcall(hooksecurefunc, "NotifyInspect", function()
        if not ownCall then
            foreignAt = GetTime()
            counters.foreign = counters.foreign + 1
            if inflight then
                inflight.own = false
            end
        end
    end)
end
