local _, ns = ...

local Cooldowns = {}
ns.Cooldowns = Cooldowns

local Stream, Recorder = ns.Stream, ns.Recorder
local Hex = ns.Hex

local Put = Stream.Put
local InCombat = ns.InCombat
local floor, match = math.floor, string.match
local pairs, sort = pairs, table.sort
local GetSpellCooldown, GetInventoryItemCooldown, GetItemCooldown = GetSpellCooldown, GetInventoryItemCooldown,
    GetItemCooldown

local BAGS = 4
local SLOTS = 19
local CAST_KEEP = 1500
local SWEEP_GAP = 10000
local SWEEP_STEP = 16
local PROC_MS = 300000

local frame = CreateFrame("Frame")
local spells, slots, items = {}, {}, {}
local idOf = {}
local knownStart, knownDuration, knownEnabled
local running = false
local hot, cast, kin = {}, {}, {}
local whole = false
local sweepAt, sweepI = nil, 0
local wanted = {}
local slotsDirty, bagsDirty = true, true
local recSlots, recItems = {}, {}

local function Ms(value)
    return floor((value or 0) * 1000 + 0.5)
end

local function Normalize(start, duration, gcdStart, gcdDuration)
    start, duration = start or 0, duration or 0
    if start <= 0 or duration <= 0 then return 0, 0 end
    if gcdStart and gcdStart > 0 and start == gcdStart and duration <= gcdDuration then return 0, 0 end
    return start, duration
end

local function Write(t, kind, id, start, duration, enabled, force, gcdStart, gcdDuration)
    if enabled == 0 then
        start, duration = 0, 0
    else
        start, duration = Normalize(start, duration, gcdStart, gcdDuration)
    end
    local ks, kd, ke = knownStart[kind], knownDuration[kind], knownEnabled[kind]
    if not force and ks[id] == start and kd[id] == duration and ke[id] == enabled then return false end
    local was = ks[id]
    ks[id], kd[id], ke[id] = start, duration, enabled
    if kind == "s" then
        hot[id] = (start > 0 or enabled == 0) or nil
    end
    if force and start == 0 and enabled ~= 0 then return false end
    local rest = ";" .. kind .. ";" .. Hex(id)
    if start > 0 then
        rest = rest .. ";" .. Hex(Ms(start) - t) .. ";" .. Hex(Ms(duration))
        if enabled == 0 then
            rest = rest .. ";0"
        end
    elseif enabled == 0 then
        rest = rest .. ";;;0"
    end
    Put(t, "CD", rest)
    return start > 0 and was == 0
end

local function ListSlots()
    slotsDirty = false
    slots = {}
    for slot = 1, SLOTS do
        local link = GetInventoryItemLink("player", slot)
        if link and GetItemSpell(link) then
            slots[#slots + 1] = slot
        end
    end
end

local function ListBags()
    bagsDirty = false
    local list = {}
    local seen = {}
    if GetContainerNumSlots then
        for bag = 0, BAGS do
            ns.Jobs.Yield()
            for index = 1, GetContainerNumSlots(bag) or 0 do
                local id
                if GetContainerItemID then
                    id = GetContainerItemID(bag, index)
                else
                    local link = GetContainerItemLink(bag, index)
                    id = link and tonumber(match(link, "item:(%d+)"))
                end
                if id and not seen[id] and GetItemSpell(id) then
                    seen[id] = true
                    list[#list + 1] = id
                end
            end
        end
    end
    items = list
end

local listing

local function Relist()
    listing = nil
    if slotsDirty then
        ListSlots()
    end
    if bagsDirty then
        ListBags()
    end
end

local function WantList()
    if not listing then
        listing = ns.Jobs.Add("cdlist", Relist)
    end
end

local function BuildLists()
    local book = Recorder.Book()
    spells, idOf = book.spells or {}, book.highest or {}
    if slotsDirty then
        ListSlots()
    end
    if bagsDirty then
        ListBags()
    end
    recSlots, recItems = slots, items
end

local function Check(t, id, gcdStart, gcdDuration)
    local start, duration, enabled = GetSpellCooldown(id)
    return Write(t, "s", id, start, duration, enabled, knownStart.s[id] == nil, gcdStart, gcdDuration)
end

local function Learn(id)
    local start = knownStart.s[id]
    for other in pairs(cast) do
        if other ~= id and knownStart.s[other] == start then
            local near = kin[other]
            if not near then
                near = {}
                kin[other] = near
            end
            near[id] = true
        end
    end
end

local function Pull(t, gcdStart, gcdDuration, from, to)
    local ks, kd, ke = knownStart.s, knownDuration.s, knownEnabled.s
    local gcd = gcdStart and gcdStart > 0
    for i = from, to do
        local id = spells[i]
        if ks[id] == nil then
            local start, duration, enabled = GetSpellCooldown(id)
            start, duration = start or 0, duration or 0
            if start <= 0 or duration <= 0 or (gcd and start == gcdStart and duration <= gcdDuration) then
                start, duration = 0, 0
            end
            ks[id], kd[id], ke[id] = start, duration, enabled
            if start > 0 or enabled == 0 then
                hot[id] = true
                ks[id] = nil
                Write(t, "s", id, start, duration, enabled, true, gcdStart, gcdDuration)
            end
        end
    end
end

local pullI = 0

local function CheckSpells(t)
    local gcdStart, gcdDuration = Recorder.GcdState()
    if whole then
        whole = false
        for i = 1, #spells do
            local id = spells[i]
            Check(t, id, gcdStart, gcdDuration)
        end
        return
    end
    local list, n = wanted, 0
    for id in pairs(hot) do
        n = n + 1
        list[n] = id
    end
    for id, at in pairs(cast) do
        if t - at > CAST_KEEP then
            cast[id] = nil
        else
            if not hot[id] then
                n = n + 1
                list[n] = id
            end
            local near = kin[id]
            if near then
                for other in pairs(near) do
                    if not hot[other] and not cast[other] then
                        n = n + 1
                        list[n] = other
                    end
                end
            end
        end
    end
    for i = n + 1, #list do
        list[i] = nil
    end
    sort(list)
    local last
    for i = 1, n do
        local id = list[i]
        if id ~= last then
            Check(t, id, gcdStart, gcdDuration)
            last = id
        end
    end
    if (not sweepAt or t - sweepAt >= SWEEP_GAP) and not InCombat() then
        sweepAt = t
        if sweepI == 0 then
            sweepI = 1
        end
    end
end

local function Sweep(t)
    if not running then return end
    if pullI > 0 then
        local last = pullI + SWEEP_STEP - 1
        if last >= #spells then
            last = #spells
        end
        local gcdStart, gcdDuration = Recorder.GcdState()
        Pull(t, gcdStart, gcdDuration, pullI, last)
        pullI = last >= #spells and 0 or last + 1
        return
    end
    if sweepI == 0 then return end
    if InCombat() then
        sweepI = 0
        return
    end
    local gcdStart, gcdDuration = Recorder.GcdState()
    local last = sweepI + SWEEP_STEP - 1
    if last >= #spells then
        last = #spells
    end
    for i = sweepI, last do
        local id = spells[i]
        if not hot[id] and Check(t, id, gcdStart, gcdDuration) then
            Learn(id)
        end
    end
    sweepI = last >= #spells and 0 or last + 1
end

Stream.OnFrame(Sweep)

local function CheckSlots(t, force)
    local slots = recSlots
    if #slots == 0 then return end
    local gcdStart, gcdDuration = Recorder.GcdState()
    for i = 1, #slots do
        local slot = slots[i]
        local start, duration, enabled = GetInventoryItemCooldown("player", slot)
        Write(t, "i", slot, start, duration, enabled, force, gcdStart, gcdDuration)
    end
end

local function CheckItems(t, force)
    local items = recItems
    if #items == 0 then return end
    local gcdStart, gcdDuration = Recorder.GcdState()
    for i = 1, #items do
        local id = items[i]
        local start, duration, enabled = GetItemCooldown(id)
        Write(t, "b", id, start, duration, enabled, force, gcdStart, gcdDuration)
    end
end

ns.OnEvent(frame, function(_, event)
    if event == "PLAYER_LOGIN" then
        Relist()
        return
    elseif event == "BAG_UPDATE" then
        bagsDirty = true
        WantList()
        return
    elseif event == "PLAYER_EQUIPMENT_CHANGED" then
        slotsDirty = true
        WantList()
        return
    end
    if not running then return end
    local t = Recorder.Abs()
    if event == "SPELL_UPDATE_COOLDOWN" then
        Recorder.Run(CheckSpells, "cd", t)
        Recorder.Run(CheckSlots, "cd", t)
    else
        Recorder.Run(CheckSlots, "cd", t)
        Recorder.Run(CheckItems, "cd", t)
    end
end)
frame:RegisterEvent("BAG_UPDATE")
frame:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
frame:RegisterEvent("PLAYER_LOGIN")

local function LastProcs(t)
    local list = {}
    local procs = ns.Units.LastProcs()
    for sp, proc in pairs(procs) do
        if t - proc.at > PROC_MS then
            procs[sp] = nil
        elseif proc.at < t then
            list[#list + 1] = sp
        end
    end
    sort(list)
    for _, sp in ipairs(list) do
        local proc = procs[sp]
        Put(t, "LA", ";" .. Hex(sp) .. ";" .. Hex(proc.at - t) .. ";" .. proc.ev .. ";" .. (proc.sg or ""))
    end
end

local function Forget()
    knownStart, knownDuration, knownEnabled = { s = {}, i = {}, b = {} }, { s = {}, i = {}, b = {} }, { s = {}, i = {}, b = {} }
    hot, cast = {}, {}
    whole = false
    sweepAt, sweepI, pullI = nil, 0, 0
end

Forget()

function Cooldowns.Begin(t)
    Forget()
    local was = ns.Jobs.Hold(true)
    local ok, err = pcall(BuildLists)
    ns.Jobs.Hold(was)
    if not ok then
        error(err, 0)
    end
    pullI = #spells > 0 and 1 or 0
    CheckSlots(t, true)
    CheckItems(t, true)
    Put(t, "CD", ";n;" .. Hex(#spells + #recSlots + #recItems))
    LastProcs(t)
    running = true
    frame:RegisterEvent("SPELL_UPDATE_COOLDOWN")
    frame:RegisterEvent("BAG_UPDATE_COOLDOWN")
end

function Cooldowns.Cast(name)
    local id = running and name and idOf[name]
    if id then
        cast[id] = Recorder.Abs()
    end
end

function Cooldowns.Interrupted()
    if not running then return end
    whole = true
    Recorder.Run(CheckSpells, "cd", Recorder.Abs())
end

function Cooldowns.Stop()
    running = false
    frame:UnregisterEvent("SPELL_UPDATE_COOLDOWN")
    frame:UnregisterEvent("BAG_UPDATE_COOLDOWN")
end
