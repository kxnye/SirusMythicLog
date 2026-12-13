local _, ns = ...

local Watch = {}
ns.Watch = Watch

local CleanStats = ns.CleanStats
local D, Store, Jobs, Sheet, Cache, Units = ns.Data, ns.Store, ns.Jobs, ns.Sheet, ns.Cache, ns.Units
local KV, InCombat = ns.KV, ns.InCombat

local floor, max, min = math.floor, math.max, math.min
local match, byte, gsub, sub, find = string.match, string.byte, string.gsub, string.sub, string.find
local concat, sort = table.concat, table.sort
local next, pairs, ipairs, tostring, tonumber, type, select, time = next, pairs, ipairs, tostring, tonumber, type, select, time
local GetTime, UnitAura, UnitGUID, UnitOnTaxi, UnitIsDeadOrGhost = GetTime, UnitAura, UnitGUID, UnitOnTaxi, UnitIsDeadOrGhost

local AURA, SHEET, GEAR, SPEC, UPS, FORM, PET, BOOK = 1, 2, 4, 8, 16, 32, 64, 128
local QUIET = 2
local SETTLE = 15
local NEXT_FRAME = 0.01
local DEAD_QUIET = 2
local DEAD_CAP = 15
local DEAD_RETRY = 2
local JOURNAL = 256
local EV_CAP = 32
local CASTER_CAP = 16
local LINE_CAP = 4096
local TIP_PER_SWEEP = 8
local TIP_SEEN_CAP = 512
local TIP_TEXT = 300
local PROBE_KEEP = 8
local MAIN, OFF = D.WEAPON_SLOTS[1], D.WEAPON_SLOTS[2]
local CLOSE = byte(")")
local ENCHANT_TIME = ns.ENCHANT_TIME
local REMAINING = ns.FormatPatterns("SPELL_TIME_REMAINING_SEC", "SPELL_TIME_REMAINING_MIN", "SPELL_TIME_REMAINING_HOURS",
    "SPELL_TIME_REMAINING_DAYS")
local BASE_TABLES = { "S_CATEGORY_SPELL_ID", "S_PREMIUM_SPELL_ID", "S_VIP_STATUS_DATA", "FACTION_OVERRIDE_BY_DEBUFFS",
    "ZODIAC_DEBUFFS" }
local TALENT_EVENT = {
    PLAYER_TALENT_UPDATE_EX = "ex", PLAYER_TALENT_ACTIVE_GROUP_CHANGED = "group", PLAYER_TALENT_UPDATE = "talent",
    CHARACTER_POINTS_CHANGED = "points",
}
local TALENT_KEYS = { "ex", "group", "talent", "points" }
local GEAR_EVENTS = { "SOCKET_INFO_UPDATE", "UNIT_INVENTORY_CHANGED", "PLAYER_AVG_ITEM_LEVEL_READY", "PLAYER_EQUIPMENT_CHANGED",
    "ITEM_UPGRADE_SUCCESS", "PLAYER_TRANSMOGRIFICATION_CHANGED" }
local GEAR_EVENT = {}
for _, event in ipairs(GEAR_EVENTS) do
    GEAR_EVENT[event] = true
end

local frame = CreateFrame("Frame")
local always = CreateFrame("Frame")
local timer
local dirty = 0
local holdUntil, dueAt, firstAt = 0, 0, 0
local deferred = false
local listening = false
local quiet = true
local afterCombat = false
local lastWait, enchantHeld, enchantGone
local talentSeen = { ex = 0, group = 0, talent = 0, points = 0 }
local extraBase
local backPending = false
local gearSeen = -1
local refGen, refId, refGuid = -1, nil, nil

local jOp, jSp, jN, jSg, jAt, jC = {}, {}, {}, {}, {}, {}
local jStart, jCount, jLost = 1, 0, 0

local pool, scan = {}, {}
local casterIdx, casterList = {}, {}
local leftParts, tipParts, tipOut, evParts, weParts = {}, {}, {}, {}, {}
local tipSeen, tipSeenN = {}, 0
local extra = {}

local probes = { pew = {}, ups = {}, gem = {}, upgrade = 0 }
local gearEventAt = {}

local function Has(bit)
    return dirty % (2 * bit) >= bit
end

local function Mark(bit)
    if dirty % (2 * bit) < bit then
        dirty = dirty + bit
    end
    if bit == SPEC then
        Sheet.MarkSpec()
    end
end

local function Run(where, fn, ...)
    local ok, err = pcall(fn, ...)
    if ok then return end
    if Store.Ready() then
        Store.AddError(KV("ERROR", "time", ns.Stamp(), "where", where, "text", tostring(err)))
    end
    ns.SayError()
end

local function Busy()
    if ns.Recorder.Active() or ns.Session.Pending() then return true end
    local state = ns.Session.State()
    if state == "rec" then return true end
    return state == "armed" and ns.Session.ArmedMode() == "dummy"
end

local function Log(op, sp, n, sg)
    local at
    if jCount < JOURNAL then
        at = (jStart + jCount - 1) % JOURNAL + 1
        jCount = jCount + 1
    else
        at = jStart
        jStart = jStart % JOURNAL + 1
        jLost = jLost + 1
    end
    jOp[at], jSp[at], jN[at], jSg[at], jAt[at], jC[at] = op, sp or 0, n or 0, sg or false, GetTime(), afterCombat
end

local function ClearJournal()
    jStart, jCount, jLost = 1, 0, 0
end

local touchedAt, touchedWait = -1, 0
local retryTimer

local function Defer()
    deferred = true
end

local function Touch(wait)
    local now = GetTime()
    if now == touchedAt and wait <= touchedWait then return end
    touchedAt, touchedWait = now, wait
    if ns.Recorder.Active() then
        deferred = true
        return
    end
    if InCombat() then return end
    if wait > QUIET then
        holdUntil = max(holdUntil, now + wait)
    end
    if firstAt == 0 or firstAt + SETTLE < now then
        firstAt = now
    end
    dueAt = max(min(now + QUIET, firstAt + SETTLE), holdUntil)
    if Busy() then
        Defer()
        return
    end
    deferred = false
    timer.Start(dueAt - now)
end

local function GearCheck()
    local g = Cache.GearGen()
    if g == gearSeen then return false end
    local first = gearSeen < 0
    gearSeen = g
    Mark(GEAR)
    if not first then
        Log("g")
        local now, list = GetTime(), {}
        for _, event in ipairs(GEAR_EVENTS) do
            local at = gearEventAt[event]
            if at and now - at <= 5 then
                list[#list + 1] = event .. ":" .. floor((now - at) * 1000 + 0.5)
            end
        end
        local gem = probes.gem
        gem[#gem + 1] = concat(list, "/")
        if #gem > PROBE_KEEP then
            table.remove(gem, 1)
        end
    end
    return true
end

local function OnPlayerAura(op, sp, n, _, _, sg)
    Log(op, sp, n, sg)
    Mark(AURA)
    if not afterCombat then
        Touch(QUIET)
    end
end

local function BaseSet()
    if extraBase then return extraBase end
    extraBase = {}
    for _, name in ipairs(BASE_TABLES) do
        local list = _G[name]
        if type(list) == "table" then
            for id in pairs(list) do
                if type(id) == "number" then
                    extraBase[id] = true
                end
            end
        end
    end
    for id in pairs(D.ZODIAC) do
        extraBase[id] = true
    end
    return extraBase
end

local function Order(a, b)
    if a.f ~= b.f then return a.f < b.f end
    if a.i ~= b.i then return (a.i or 0) < (b.i or 0) end
    if a.spellId ~= b.spellId then return a.spellId < b.spellId end
    return a.k < b.k
end

local function CasterIndex(sg)
    if not sg or sg == "p" or sg == "o" then return nil end
    local k = casterIdx[sg]
    if k then return k end
    if #casterList >= CASTER_CAP then return nil end
    casterList[#casterList + 1] = sg
    k = #casterList
    casterIdx[sg] = k
    return k
end

local function Collect(au)
    local base = BaseSet()
    for i = #scan, 1, -1 do
        scan[i] = nil
    end
    for sg in next, casterIdx do
        casterIdx[sg] = nil
    end
    for i = #casterList, 1, -1 do
        casterList[i] = nil
    end
    local buffs, first = 0, nil
    local reason
    local n = 0
    for _, a in next, au do
        n = n + 1
        local e = pool[n]
        if not e then
            e = {}
            pool[n] = e
        end
        local sp, sg = a.sp, a.sg
        local isBase = D.BASELINE[sp] or base[sp] or false
        local buff = false
        if not isBase then
            if sg and sg ~= "p" then
                buff = true
            elseif a.d > 0 and not D.Neutral(sp) then
                buff = true
            end
        end
        e.spellId, e.rank, e.count, e.f, e.k, e.sg, e.d, e.e, e.i = sp, a.rk, a.n or 0, a.f, a.k, sg, a.d, a.e, a.i
        if sg == nil then
            e.caster = nil
        elseif sg == "p" then
            e.caster = "player"
        else
            e.caster = "other"
        end
        e.base, e.buff, e.slot = isBase, buff, nil
        scan[n] = e
        if buff then
            buffs = buffs + 1
            if not first or Order(e, first) then
                first = e
            end
        end
    end
    sort(scan, Order)
    for i = 1, #scan do
        local e = scan[i]
        e.k = CasterIndex(e.sg)
    end
    if first then
        local sg = first.sg
        reason = "aura:" .. first.spellId .. ":" .. (sg == "p" and "player" or sg or "-") .. ":" .. floor(first.d / 1000 + 0.5)
    end
    return buffs, reason
end

local function EnchantName(slot)
    local count, texts = ns.ScanLines("SetInventoryItem", "player", slot)
    for i = 1, count do
        local text = texts[i]
        if text and byte(text, -1) == CLOSE then
            for p = 1, #ENCHANT_TIME do
                local name = match(text, ENCHANT_TIME[p])
                if name then return name end
            end
        end
    end
end

local function WeaponPart(slot, ms, charges)
    local name = EnchantName(slot)
    local hold = not (name and D.NeutralEnchant(name))
    weParts[#weParts + 1] = slot .. ":" .. gsub(name or "-", "[,:]", " ") .. ":" .. floor((ms or 0) / 1000 + 0.5) .. ":"
        .. (charges or 0)
    return hold, hold and "enchant:" .. slot .. ":" .. (name or "-") or nil
end

local function Enchants()
    for i = #weParts, 1, -1 do
        weParts[i] = nil
    end
    local main, mainMs, mainCharges, off, offMs, offCharges = GetWeaponEnchantInfo()
    local heldSlot, left, reason
    if main then
        local held, why = WeaponPart(MAIN, mainMs, mainCharges)
        if held then
            heldSlot, left, reason = MAIN, (mainMs or 0) / 1000, why
        end
    end
    if off then
        local held, why = WeaponPart(OFF, offMs, offCharges)
        if held then
            heldSlot, reason = heldSlot or OFF, reason or why
            left = min(left or math.huge, (offMs or 0) / 1000)
        end
    end
    if heldSlot then
        enchantHeld = heldSlot
    elseif enchantHeld then
        enchantHeld, enchantGone = false, "later"
    end
    if #weParts == 0 then return nil, false end
    return concat(weParts, ","), heldSlot ~= nil, left, reason
end

local function Remaining(text)
    for i = 1, #REMAINING do
        if match(text, REMAINING[i]) then return true end
    end
    return false
end

local function TipText(e)
    local filter = e.f == 1 and "HARMFUL" or "HELPFUL"
    if not e.i or select(11, UnitAura("player", e.i, filter)) ~= e.spellId then return nil end
    local count, texts = ns.ScanLines("SetUnitAura", "player", e.i, filter)
    local parts, n = tipParts, 0
    for i = 2, count do
        local text = texts[i]
        if text and text ~= "" and find(text, "%d") and not Remaining(text) then
            n = n + 1
            parts[n] = text
        end
    end
    if n == 0 then return nil end
    local text = concat(parts, " / ", 1, n)
    for i = n, 1, -1 do
        parts[i] = nil
    end
    if #text > TIP_TEXT then
        text = sub(text, 1, TIP_TEXT)
    end
    return text
end

local function Tips()
    local budget = TIP_PER_SWEEP
    local out, n = tipOut, 0
    for i = 1, #scan do
        local e = scan[i]
        local wanted = D.TIP[e.spellId] or (e.caster == "other" and not D.Neutral(e.spellId))
        if wanted then
            local key = e.spellId .. ":" .. (e.sg or "") .. ":" .. e.count
            local k = tipSeen[key]
            if k == nil and budget > 0 and tipSeenN < TIP_SEEN_CAP then
                budget = budget - 1
                Jobs.Yield()
                local text = TipText(e)
                k = text and Store.AuraTip(e.spellId, text) or false
                tipSeen[key] = k
                tipSeenN = tipSeenN + 1
            end
            if k then
                n = n + 1
                out[n] = e.spellId .. ":" .. k
            end
        end
    end
    if n == 0 then return nil end
    local text = concat(out, ",", 1, n)
    for i = n, 1, -1 do
        out[i] = nil
    end
    return text
end

local function Left(now)
    local n = 0
    for i = 1, #scan do
        local e = scan[i]
        if e.d > 0 and e.e > 0 then
            n = n + 1
            leftParts[n] = e.spellId .. ":" .. ns.NumberText(floor((e.e / 1000 - now) * 10 + 0.5) / 10)
        end
    end
    if n == 0 then return nil end
    local text = concat(leftParts, ",", 1, n)
    for i = n, 1, -1 do
        leftParts[i] = nil
    end
    return text
end

local function Events(gtMs)
    if jCount == 0 then return nil end
    local skip = max(0, jCount - EV_CAP)
    local n = 0
    for j = skip, jCount - 1 do
        local at = (jStart + j - 1) % JOURNAL + 1
        local op, sp = jOp[at], jSp[at]
        local token
        if op == "g" or op == "s" or op == "u" or op == "f" then
            token = op
        else
            token = op .. sp
            if op == "#" then
                token = token .. "x" .. jN[at]
            end
            local k = jSg[at] and casterIdx[jSg[at]]
            if k and op == "+" then
                token = token .. "@" .. k
            end
        end
        if jC[at] then
            token = token .. ":c"
        else
            token = token .. ":" .. (floor(jAt[at] * 1000 + 0.5) - gtMs)
        end
        n = n + 1
        evParts[n] = token
    end
    local lost = skip + jLost
    if lost > 0 then
        n = n + 1
        evParts[n] = "+" .. lost
    end
    local text = concat(evParts, ",", 1, n)
    for i = n, 1, -1 do
        evParts[i] = nil
    end
    return text
end

local function SigOf(line)
    local at = find(line, ";lv=", 1, true)
    if not at then return nil end
    return (match(line, ";g=(%d+)") or "") .. Sheet.Settled(sub(line, at))
end

local function GearId(guid)
    local g = Cache.GearGen()
    if g == refGen and refGuid == guid and not Has(GEAR) then
        local id = Store.LastStatic(guid .. ":gear")
        if id == refId then return refId end
    end
    refId = Sheet.GearRef(guid)
    refGen, refGuid = g, guid
    return refId
end

local function Repeat(index, now)
    local line = Store.StateLine(index)
    local seen = tonumber(match(line, ";seen=(%d+);last=%d+$")) or 1
    local head = gsub(line, ";seen=%d+;last=%d+$", "")
    Store.ReplaceState(index, head .. ";seen=" .. (seen + 1) .. ";last=" .. now)
end

local function Fit(head, body, tail1, tail2)
    local line = head .. body .. tail1 .. tail2
    if #line <= LINE_CAP then return line end
    line = head .. body .. tail2
    if #line <= LINE_CAP then return line end
    return nil
end

local BuildProbes
local takeGen

local function Stop()
    return InCombat() or Busy() or Sheet.Gen() ~= takeGen
end
extra.stop = Stop

local function Halted()
    if not Stop() then return false end
    if not InCombat() then
        firstAt = GetTime() - SETTLE + QUIET
        touchedAt = -1
        Touch(QUIET)
    end
    return true
end

local function Take()
    if InCombat() then return end
    firstAt = 0
    if not Store.Ready() then return end
    BuildProbes()
    if Busy() then
        Defer()
        return
    end
    takeGen = Sheet.Gen()
    GearCheck()
    if Store.Full() then
        lastWait = "full"
        return
    end
    if UnitIsDeadOrGhost("player") then
        lastWait = "dead"
        return
    end
    if UnitOnTaxi("player") then
        lastWait = "flight"
        return
    end
    local au = Units.PlayerAuras()
    if not au then return end
    if backPending then
        backPending = false
        Watch.Back(au)
    end
    local buffs, auraWhy = Collect(au)
    local we, held, left, enchantWhy = Enchants()
    if auraWhy or enchantWhy then
        lastWait = auraWhy or enchantWhy
    end
    if held then
        buffs = buffs + 1
        if left and left > 0 then
            timer.Start(left + QUIET)
        end
    end
    Jobs.Fresh()
    if Halted() then return end
    local guid = UnitGUID("player")
    local now = GetTime()
    local gtMs = floor(now * 1000 + 0.5)
    extra.we = we
    local body = Sheet.Body(scan, guid, nil, extra)
    if Halted() or not body then return end
    local epoch = time()
    local cg = #casterList > 0 and concat(casterList, ",") or nil
    local core = body .. KV("", "cg", cg)
    Jobs.Yield()
    local gear = GearId(guid)
    Jobs.Yield()
    local book = Sheet.BookRef(guid)
    if Halted() then return end
    dirty = 0
    if buffs == 0 then
        local last = Store.LastClean()
        local at = last and find(last, ";lv=", 1, true)
        if at and gear == tonumber(match(last, ";g=(%d+)")) and Sheet.Settled(sub(last, at)) == Sheet.Settled(core) then
            ClearJournal()
            return
        end
        Jobs.Yield()
        local tip = Tips()
        if Halted() then return end
        local head = KV("CLEAN", "at", epoch, "gt", gtMs, "g", gear, "b", book)
        local line = Fit(head, core, KV("", "ev", Events(gtMs)), KV("", "tip", tip))
        if line then
            Store.AddClean(line, Sheet.Player())
        end
        ClearJournal()
        ns.Button.Refresh()
        ns.Panel.Refresh()
        return
    end
    local sig = tostring(gear or "") .. Sheet.Settled(core)
    local index = Store.FindState(sig, SigOf)
    if Halted() then return end
    if index then
        Repeat(index, epoch)
        ClearJournal()
        return
    end
    Jobs.Yield()
    local tip = Tips()
    if Halted() then return end
    local head = KV("STATE", "at", epoch, "gt", gtMs, "g", gear, "b", book)
    local line = Fit(head, core .. KV("", "left", Left(now)), KV("", "ev", Events(gtMs)), KV("", "tip", tip, "seen", 1, "last", epoch))
    ClearJournal()
    if line then
        Store.AddState(line, Sheet.Player(), sig)
    end
end

local cleaning

local function CleanJob()
    if cleaning then return end
    cleaning = Jobs.Add("clean", function()
        cleaning = nil
        local ok, err = Jobs.Call(Take)
        if not ok then
            if Store.Ready() then
                Store.AddError(KV("ERROR", "time", ns.Stamp(), "where", "clean", "text", tostring(err)))
            end
            ns.SayError()
        end
    end)
end

timer = ns.NewTimer(CleanJob)

function Watch.Sweep()
    dirty = SHEET
    return Jobs.Call(Take)
end

retryTimer = ns.NewTimer(function()
    if not deferred or InCombat() or Busy() then return end
    deferred = false
    Touch(QUIET)
end)

function CleanStats.StateChanged()
    if deferred then
        retryTimer.Start(NEXT_FRAME)
    end
end

local deadAt, deadTaken, deadTries, deadGen = nil, false, 0, 0
local deadTimer

local function ScanFilter(list, filter)
    for i = 1, D.AURA_SCAN do
        local name, rank, _, count, _, _, _, caster, _, _, spellId = UnitAura("player", i, filter)
        if not name then return end
        list[#list + 1] = { spellId = spellId or 0, rank = rank, count = count or 0, caster = caster }
    end
end

local function DeadGone(gen)
    return gen ~= deadGen or not ns.Recorder.Active() or not UnitIsDeadOrGhost("player")
end

local DeadWait

local function DeadTake(gen, from)
    local t = ns.Recorder.Now()
    local changedAt = Sheet.ChangedAt()
    local calm = changedAt > 0 and ns.MsSince(changedAt) or nil
    local list = {}
    ScanFilter(list, "HELPFUL")
    for step = 1, 2 do
        Jobs.Yield()
        if DeadGone(gen) then return end
        if Sheet.ChangedAt() ~= from and deadTries < DEAD_RETRY then
            deadTries = deadTries + 1
            return DeadWait(gen)
        end
        if step == 1 then
            ScanFilter(list, "HARMFUL")
        end
    end
    local body = Sheet.Body(list, UnitGUID("player"), true)
    ns.Stream.RawLine(KV("DEAD", "t", t, "calm", calm, "ghost", UnitIsGhost("player") and 1 or nil) .. body)
    deadAt = nil
end

DeadWait = function(gen)
    if DeadGone(gen) then
        if gen == deadGen then
            deadAt = nil
        end
        return
    end
    local now = GetTime()
    local wait = min(DEAD_QUIET - (now - Sheet.ChangedAt()), deadAt + DEAD_CAP - now)
    if wait > NEXT_FRAME then
        deadTimer.Start(wait)
        return
    end
    local from = Sheet.ChangedAt()
    Jobs.Add("dead", function()
        DeadTake(gen, from)
    end, true)
end

deadTimer = ns.NewTimer(function()
    Run("dead", DeadWait, deadGen)
end)

local UNIT_EVENTS = { UNIT_INVENTORY_CHANGED = GEAR, UNIT_PET = PET }
local PLAIN_EVENTS = {
    PLAYER_EQUIPMENT_CHANGED = GEAR, CHARACTER_POINTS_CHANGED = SPEC, PLAYER_TALENT_UPDATE = SPEC, GLYPH_ADDED = SPEC,
    GLYPH_REMOVED = SPEC, GLYPH_UPDATED = SPEC, PLAYER_LEVEL_UP = SHEET, UPDATE_SHAPESHIFT_FORM = FORM,
    PLAYER_CONTROL_GAINED = SHEET, SPELLS_CHANGED = BOOK, SKILL_LINES_CHANGED = BOOK, SOCKET_INFO_UPDATE = GEAR,
}
local COMBAT_EVENTS = { UNIT_INVENTORY_CHANGED = true, UPDATE_SHAPESHIFT_FORM = true }
local SETTLE_EVENTS = {
    PLAYER_EQUIPMENT_CHANGED = true, CHARACTER_POINTS_CHANGED = true, PLAYER_TALENT_UPDATE = true, GLYPH_ADDED = true,
    GLYPH_REMOVED = true, GLYPH_UPDATED = true, PLAYER_LEVEL_UP = true,
}

local function Listen(on)
    if on == listening then return end
    listening = on
    if on then
        ns.RegisterUnit(frame, "UNIT_INVENTORY_CHANGED", "player")
        frame:RegisterEvent("UPDATE_SHAPESHIFT_FORM")
    else
        frame:UnregisterEvent("UNIT_INVENTORY_CHANGED")
        frame:UnregisterEvent("UPDATE_SHAPESHIFT_FORM")
    end
end

local function OnQuietEvent(event, unit)
    local bit = UNIT_EVENTS[event]
    if bit then
        if unit ~= "player" then return end
    else
        bit = PLAIN_EVENTS[event]
    end
    if bit == BOOK then
        Sheet.MarkBook()
        return
    end
    if not quiet or bit == PET then
        Mark(bit)
        return
    end
    if GEAR_EVENT[event] then
        gearEventAt[event] = GetTime()
    end
    if bit == GEAR then
        if enchantHeld and event == "UNIT_INVENTORY_CHANGED" then
            local main, _, _, off = GetWeaponEnchantInfo()
            if not (enchantHeld == MAIN and main or enchantHeld == OFF and off) then
                enchantHeld, enchantGone = false, "inv"
            end
        end
        if not GearCheck() and event ~= "PLAYER_EQUIPMENT_CHANGED" then
            Mark(SHEET)
        end
    elseif bit == SPEC then
        Mark(SPEC)
        Log("s")
    elseif bit == FORM then
        Mark(FORM)
        Log("f")
    else
        Mark(bit)
    end
    Touch(SETTLE_EVENTS[event] and SETTLE or QUIET)
end

function Watch.Sheet()
    if quiet then
        Mark(SHEET)
        Touch(QUIET)
    end
end

ns.OnEvent(frame, function(_, event, unit)
    local talent = TALENT_EVENT[event]
    if talent then
        talentSeen[talent] = talentSeen[talent] + 1
    end
    Run(event, OnQuietEvent, event, unit)
end)

local function PewProbe(how, il, login, reload)
    local list = probes.pew
    list[#list + 1] = how .. ":" .. tostring(login) .. ":" .. tostring(reload) .. ":" .. tostring(il)
    if #list > PROBE_KEEP then
        table.remove(list, 1)
    end
end

function Watch.Back(au)
    local guid = UnitGUID("player")
    local away = guid and Store.TakeAway(guid)
    if not away then return end
    local at = tonumber(match(away, ";at=(%d+)")) or time()
    local gtOld = tonumber(match(away, ";g=([%d%.]+)"))
    local before = {}
    for token in (match(away, ";a=([^;]*)") or ""):gmatch("[^,]+") do
        local sp, caster, leftText = match(token, "^(%d+)@([^:]*):([^:]*):%d*$")
        if sp then
            before[sp .. "@" .. caster] = leftText
        end
    end
    local now = GetTime()
    local kept, new, re = 0, 0, {}
    local seen = {}
    for _, a in next, au do
        local caster = a.sg and (a.sg == "o" and "-" or a.sg) or nil
        if caster then
            local key = a.sp .. "@" .. caster
            seen[key] = true
            local old = before[key]
            if old then
                kept = kept + 1
                if a.d > 0 then
                    re[#re + 1] = a.sp .. ":" .. old .. ":" .. floor(a.e / 1000 - now + 0.5)
                end
            else
                new = new + 1
            end
        end
    end
    local gone = 0
    for key in pairs(before) do
        if not seen[key] then
            gone = gone + 1
        end
    end
    Store.AddLoad(KV("BACK", "at", time(), "gt", floor(now * 1000 + 0.5), "off", time() - at, "awayGt", gtOld, "kept", kept,
        "gone", gone, "new", new, "re", #re > 0 and concat(re, ",") or nil))
end

local function Away()
    if not Store.Ready() then return end
    local guid = UnitGUID("player")
    if not guid then return end
    local au = Units.PlayerAuras(not quiet)
    local now = GetTime()
    local parts = {}
    if au then
        for _, a in next, au do
            local caster = a.sg and (a.sg == "o" and "-" or a.sg) or nil
            if caster and (caster ~= "p" or a.d > 0) then
                local leftSec = a.e > 0 and floor(a.e / 1000 - now + 0.5) or 0
                parts[#parts + 1] = a.sp .. "@" .. caster .. ":" .. leftSec .. ":" .. (a.n or 0)
            end
        end
    end
    sort(parts)
    Store.SetAway(guid, KV("AWAY", "at", time(), "g", ns.NumberText(floor(now * 1000 + 0.5) / 1000),
        "a", #parts > 0 and concat(parts, ",") or nil))
end

local function Pew(login, reload)
    local how = login and "login" or reload and "reload" or "zone"
    local il = IsInitialLoad and IsInitialLoad() or nil
    PewProbe(how, il, login, reload)
    if Store.Ready() and how ~= "zone" then
        Store.AddLoad(KV("PEW", "at", time(), "gt", floor(GetTime() * 1000 + 0.5), "how", how, "il", il and 1 or 0))
    end
    if ns.Recorder.Active() then
        ns.Recorder.Warn("pew", how .. "," .. (il and 1 or 0))
    end
    if how == "login" then
        backPending = true
    elseif how == "reload" and Store.Ready() then
        local guid = UnitGUID("player")
        if guid then
            Store.TakeAway(guid)
        end
    end
    BuildProbes()
end

local function CombatStart()
    quiet = false
    timer.Stop()
    firstAt = 0
    Units.OnPlayerAura(nil)
    Listen(false)
    Units.Quiet(false)
end

local function CombatEnd()
    quiet = true
    Units.OnPlayerAura(OnPlayerAura)
    afterCombat = true
    Units.Quiet(true)
    GearCheck()
    afterCombat = false
    Listen(true)
    Mark(SHEET)
    Touch(QUIET)
end

local ALWAYS = {}

function ALWAYS.PLAYER_ENTERING_WORLD(login, reload)
    Pew(login, reload)
    if InCombat() then
        if quiet then
            CombatStart()
        end
        return
    end
    if not quiet then
        CombatEnd()
    else
        Listen(true)
        Units.OnPlayerAura(OnPlayerAura)
    end
    Mark(SHEET)
    Mark(GEAR)
    Touch(SETTLE)
end

function ALWAYS.PLAYER_LOGOUT()
    Away()
end

function ALWAYS.PLAYER_REGEN_DISABLED()
    CombatStart()
end

function ALWAYS.PLAYER_REGEN_ENABLED()
    CombatEnd()
end

function ALWAYS.PLAYER_DEAD()
    if deadTaken or not ns.Recorder.Active() then return end
    deadTaken = true
    deadGen = deadGen + 1
    deadAt, deadTries = GetTime(), 0
    deadTimer.Start(DEAD_QUIET)
end

function ALWAYS.PLAYER_ALIVE()
    if UnitIsDeadOrGhost("player") then return end
    deadTaken, deadAt = false, nil
    deadGen = deadGen + 1
    deadTimer.Stop()
end

ALWAYS.PLAYER_UNGHOST = ALWAYS.PLAYER_ALIVE

function ALWAYS.PLAYER_TALENT_UPDATE_EX()
    if ns.Snapshot.SpecMoved("clean") then
        Mark(SPEC)
        if quiet then
            Log("s")
        end
        Touch(SETTLE)
    end
end

ALWAYS.PLAYER_TALENT_ACTIVE_GROUP_CHANGED = ALWAYS.PLAYER_TALENT_UPDATE_EX

local function GearEvent(event)
    gearEventAt[event] = GetTime()
    if quiet then
        GearCheck()
    end
    Mark(GEAR)
    Touch(QUIET)
end

function ALWAYS.ITEM_UPGRADE_SUCCESS()
    probes.upgrade = probes.upgrade + 1
    GearEvent("ITEM_UPGRADE_SUCCESS")
end

function ALWAYS.PLAYER_TRANSMOGRIFICATION_CHANGED()
    GearEvent("PLAYER_TRANSMOGRIFICATION_CHANGED")
end

function ALWAYS.PLAYER_AVG_ITEM_LEVEL_READY()
    GearEvent("PLAYER_AVG_ITEM_LEVEL_READY")
end

local function UpsEvent(kind)
    Sheet.UpsEvent(kind)
    local list = probes.ups
    if #list < PROBE_KEEP then
        local info, points = C_PlayerInfo, nil
        if info and info.GetBonusStatInfo then
            points = select(2, info.GetBonusStatInfo(6))
        end
        list[#list + 1] = kind .. ":" .. floor(GetTime() * 1000 + 0.5) .. ":" .. tostring(points)
    end
    Mark(UPS)
    if quiet then
        Log("u")
    end
    Touch(QUIET)
end

function ALWAYS.PLAYER_BONUS_STATS_POINTS()
    UpsEvent("points")
end

function ALWAYS.PLAYER_BONUS_STATS_UPDATE()
    UpsEvent("values")
end

ns.OnEvent(always, function(_, event, ...)
    local talent = TALENT_EVENT[event]
    if talent then
        talentSeen[talent] = talentSeen[talent] + 1
    end
    Run(event, ALWAYS[event], ...)
end)

for _, event in ipairs({ "PLAYER_ENTERING_WORLD", "PLAYER_LOGOUT", "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED",
    "PLAYER_DEAD", "PLAYER_ALIVE", "PLAYER_UNGHOST" }) do
    always:RegisterEvent(event)
end
ns.RegisterUnit(frame, "UNIT_PET", "player")
for event in pairs(PLAIN_EVENTS) do
    if not COMBAT_EVENTS[event] then
        frame:RegisterEvent(event)
    end
end
if always.RegisterCustomEvent then
    for _, event in ipairs({ "PLAYER_TALENT_UPDATE_EX", "PLAYER_TALENT_ACTIVE_GROUP_CHANGED", "ITEM_UPGRADE_SUCCESS",
        "PLAYER_TRANSMOGRIFICATION_CHANGED", "PLAYER_AVG_ITEM_LEVEL_READY", "PLAYER_BONUS_STATS_POINTS",
        "PLAYER_BONUS_STATS_UPDATE" }) do
        pcall(always.RegisterCustomEvent, always, event)
    end
end
Units.OnPlayerAura(OnPlayerAura)



function CleanStats.Resume()
    if not deferred or InCombat() or Busy() then return end
    deferred = false
    local left = dueAt - GetTime()
    if left > 0 then
        timer.Start(left)
    else
        CleanJob()
    end
end

local function ItemGuidProbe()
    if not GetInventoryItemGUID then return "none" end
    local guid = GetInventoryItemGUID("player", 1)
    return type(guid) .. ":" .. tostring(guid)
end

local function TransmogProbe()
    local transmog = C_Transmog
    if not (transmog and transmog.GetInventoryTransmogInfo) then return "none" end
    local parts = {}
    for slot = 16, 18 do
        local ok, look, illusion = pcall(transmog.GetInventoryTransmogInfo, "player", slot)
        local link = GetInventoryItemLink("player", slot)
        local enchant = link and match(link, "item:%-?%d+:(%-?%d+)") or ""
        parts[#parts + 1] = slot .. ":" .. (ok and (tostring(look) .. "/" .. tostring(illusion)) or "err") .. ":" .. enchant
    end
    return concat(parts, ",")
end

local probeLines, probeAt = {}, -1

BuildProbes = function()
    probeAt = GetTime()
    for i = #probeLines, 1, -1 do
        probeLines[i] = nil
    end
    local parts = {}
    if #probes.pew > 0 then
        parts[#parts + 1] = "pew.args=" .. concat(probes.pew, ",")
    end
    if #probes.ups > 0 then
        parts[#parts + 1] = "ups.order=" .. concat(probes.ups, ",")
    end
    if #probes.gem > 0 then
        parts[#parts + 1] = "gem.timing=" .. concat(probes.gem, ",")
    end
    if probes.upgrade > 0 then
        parts[#parts + 1] = "upgrade.events=" .. probes.upgrade
    end
    parts[#parts + 1] = "item.guid=" .. ItemGuidProbe()
    parts[#parts + 1] = "tm.info=" .. TransmogProbe()
    parts[#parts + 1] = "api.UnitTokenFromGUID=" .. type(UnitTokenFromGUID)
    parts[#parts + 1] = "ups.state=" .. Sheet.UpsState()
    probeLines[#probeLines + 1] = ns.ProbeLine("watch", concat(parts, " "))
end

Watch.BuildProbes = BuildProbes

function CleanStats.Probes(out)
    if lastWait then
        out[#out + 1] = ns.ProbeLine("clean.wait", lastWait)
    end
    if enchantGone then
        out[#out + 1] = ns.ProbeLine("clean.enchant", enchantGone)
    end
    local seen, any = {}, false
    for i, key in ipairs(TALENT_KEYS) do
        seen[i] = key .. ":" .. talentSeen[key]
        any = any or talentSeen[key] > 0
    end
    if any then
        out[#out + 1] = ns.ProbeLine("talent.events", concat(seen, ","))
    end
    for i = 1, #probeLines do
        out[#out + 1] = probeLines[i]
    end
end
