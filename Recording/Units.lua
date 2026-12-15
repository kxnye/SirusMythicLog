local _, ns = ...

local Units = {}
ns.Units = Units

local D = ns.Data
local Stream = ns.Stream
local Hex, Esc, NumberText = ns.Hex, ns.Esc, ns.NumberText

local Row, Timed, Now = Stream.Row, Stream.Timed, Stream.Now
local floor, sub, concat, match = math.floor, string.sub, table.concat, string.match
local next, pairs, ipairs, type = next, pairs, ipairs, type
local UnitGUID, UnitAura, UnitHealth, UnitHealthMax, GetTime = UnitGUID, UnitAura, UnitHealth, UnitHealthMax, GetTime

local AURA_WARN_AT = 41
local AURA_CAP = 160
local LOST_MS = 500
local RESCAN_MS = 1000
local SLOW_EVERY = 6
local ROTATE_PER_FRAME = 7
local FORGET_MS = 120000
local HURT_MS = 5000
local SP_STEP = 16777216
local K_STEP = 2 * SP_STEP
local SRC_STEP = 256 * K_STEP
local TIP_SPELLS = { [48090] = true, [375030] = true, [44413] = true }
local HP_GAP = 200
local HP_STEP = 0.01

local FIXED = { "target", "focus", "mouseover", "boss1", "boss2", "boss3", "boss4", "pettarget" }
local FIXED_SET = {}
for _, token in ipairs(FIXED) do
    FIXED_SET[token] = true
end
local CACHED = { target = true, focus = true, mouseover = true, pettarget = true }
local ROTATE, OWNER = {}, {}
for i = 1, 40 do
    ROTATE[#ROTATE + 1] = "raid" .. i .. "target"
    OWNER[#OWNER + 1] = i
end
for i = 1, 4 do
    ROTATE[#ROTATE + 1] = "party" .. i .. "target"
    OWNER[#OWNER + 1] = -i
end
local GROUP_MS = 500
local TARGET_OF = setmetatable({}, {
    __index = function(list, token)
        local value = token .. "target"
        list[token] = value
        return value
    end,
})
local ALLY = { player = true, pet = true }
for i = 1, 4 do
    ALLY["party" .. i] = true
    ALLY["partypet" .. i] = true
end
for i = 1, 40 do
    ALLY["raid" .. i] = true
    ALLY["raidpet" .. i] = true
end
local EVENT_AURA = { player = true, pet = true, target = true, focus = true, mouseover = true, boss1 = true, boss2 = true,
    boss3 = true, boss4 = true }

local recs = {}
local polled = {}
local fixedGuid = {}
local raidN, partyN, groupAt = 0, 0, nil
local bossLive = false
local want = {}
local buffers = {}
local playerGuid
local live, part = false, false
local rotateAt = 1
local scanGen = 0
local occ = {}
local OCC_STEP = 4096
local AURA_SCAN = D.AURA_SCAN
local speed
local lastHurt = {}
local probes = {}
local counters = {}
local lastProc = {}
local auraCapWarned, aura41Warned = false, false
local onPlayer
local quiet = true
local late = false
local owlName = GetSpellInfo(24858)
local owlTok, owlBits, owlSeen = {}, {}, {}

local function ResetCounters()
    counters.allyHealth, counters.enemyPolls, counters.enemyChanges, counters.visDeath, counters.visHealth = 0, 0, 0, 0, 0
    counters.far, counters.farAura, counters.flagsPlayer, counters.flagsBoss, counters.defense = 0, 0, 0, 0, 0
    counters.startMs = Now()
end
ResetCounters()

local function Entry(guid)
    return ns.Target.Entry(guid)
end

local function Rec(guid)
    local rec = recs[guid]
    if not rec then
        playerGuid = playerGuid or UnitGUID("player")
        local high = sub(guid, 3, 5)
        local own = guid == playerGuid or guid == UnitGUID("pet")
        rec = { guid = guid, player = guid == playerGuid, own = own,
            ally = not own and (high == "000" or high == "F14") }
        recs[guid] = rec
    end
    return rec
end

local function UnitRef(guid, name)
    if guid == playerGuid then return "p" end
    return Stream.Unit(guid, name)
end

local function HealthRow(t, guid, name, hp, mx)
    local u = UnitRef(guid, name)
    if mx then
        return Timed(t, "H", ";" .. u .. ";" .. Hex(hp) .. ";" .. Hex(mx))
    end
    return Timed(t, "H", ";" .. u .. ";" .. Hex(hp))
end

local function PutHealth(rec, t)
    local hp, mx = rec.hp, rec.max
    local withMax = mx ~= rec.hpMaxW
    if withMax then
        rec.hpMaxW = mx
    end
    rec.hpW, rec.hpAt, rec.held = hp, t, nil
    Row(HealthRow, t, rec.guid, rec.name, hp, withMax and mx or nil)
end

local function Health(rec, token, t, polled)
    local hp = UnitHealth(token)
    local mx = rec.max
    if not polled or hp ~= rec.hp or not mx then
        mx = UnitHealthMax(token)
    end
    if hp == rec.hp and mx == rec.max then
        if rec.held and t - rec.hpAt >= HP_GAP then
            PutHealth(rec, t)
        end
        return
    end
    local hurt = lastHurt[rec.guid]
    if rec.hp and hp < rec.hp and not rec.player and not (hurt and t - hurt < HURT_MS) then
        counters.visHealth = counters.visHealth + 1
    end
    rec.hp, rec.max = hp, mx
    if rec.ally then return true end
    rec.name = rec.name or UnitName(token)
    if not rec.own and rec.hpAt and hp > 0 and mx == rec.hpMaxW and t - rec.hpAt < HP_GAP
        and (rec.hpW - hp) * (rec.hpW - hp) < HP_STEP * HP_STEP * mx * mx then
        rec.held = true
        return true
    end
    PutHealth(rec, t)
    return true
end

local function FirstRow(t, guid, name, level, class, hpMax, kind, entry, unitClass)
    local parts = { ";" .. UnitRef(guid, name), Hex(level or 0), Esc(class), Hex(hpMax or 0), Esc(kind), Hex(entry or 0),
        Esc(unitClass) }
    local last = #parts
    while last > 1 and parts[last] == "" do
        last = last - 1
    end
    return Timed(t, "UF", concat(parts, ";", 1, last))
end

local function First(rec, token, t)
    if rec.uf or rec.ally then return end
    rec.uf = true
    rec.name = UnitName(token)
    local _, unitClass = UnitClass(token)
    Row(FirstRow, t, rec.guid, rec.name, UnitLevel(token), UnitClassification(token), UnitHealthMax(token),
        UnitCreatureType(token), Entry(rec.guid), unitClass)
end

local function BitsRow(t, guid, name, tag, bits)
    return Timed(t, tag, ";" .. UnitRef(guid, name) .. ";" .. Hex(bits))
end

local function Bits(rec, token, t)
    local bits = 0
    if UnitExists(token) then bits = bits + 1 end
    if UnitCanAttack("player", token) then bits = bits + 2 end
    if UnitIsDead(token) then bits = bits + 4 end
    if UnitAffectingCombat(token) then bits = bits + 8 end
    if UnitIsFriend("player", token) then bits = bits + 16 end
    if bits == rec.bits then return end
    rec.bits = bits
    Row(BitsRow, t, rec.guid, rec.name, "UB", bits)
end

local function Range(rec, token, t)
    local book = ns.Recorder.Book()
    local bits = 0
    local gcd = book and book.gcdIndex
    if gcd then
        local r = IsSpellInRange(gcd, "spell", token)
        if r == 1 then bits = bits + 1 elseif r == 0 then bits = bits + 2 end
    end
    if UnitIsVisible(token) then bits = bits + 128 end
    if bits == rec.rg then return end
    rec.rg = bits
    Row(BitsRow, t, rec.guid, rec.name, "RG", bits)
end

local function AuraRow(t, ug, un, op, sp, n, d, e, sg, sn, k, f, name)
    local u, src
    if sg and sg ~= "p" and sg ~= "o" then
        if ug and ug ~= playerGuid and sg ~= playerGuid then
            u, src = Stream.Units(ug, un, sg, sn)
        else
            u = ug and UnitRef(ug, un) or "p"
            src = UnitRef(sg, sn)
        end
    else
        u = ug and UnitRef(ug, un) or "p"
        src = sg or ""
    end
    if op == "x" then
        return Timed(t, "A", ";" .. u .. ";x")
    end
    if name then
        Stream.AuraName(sp, name)
    end
    local parts = { ";" .. u, op, Hex(sp), n and Hex(n) or "", d and Hex(d) or "", e and e > 0 and Hex(e - t) or "", src,
        k > 0 and Hex(k) or "", f == 1 and "1" or "" }
    local last = 9
    while last > 3 and parts[last] == "" do
        last = last - 1
    end
    return Timed(t, "A", concat(parts, ";", 1, last))
end

local function Warn(t, code, value)
    if part or live then
        Stream.Put(t, "W", ";" .. code .. ";" .. Esc(value))
    end
end

local casterGen, casterGuid, casterName = {}, {}, {}

local function Caster(token)
    if token == nil then return nil, nil end
    if token == "player" then return "p", nil end
    local guid = casterGuid[token]
    if casterGen[token] ~= scanGen then
        casterGen[token] = scanGen
        guid = UnitGUID(token) or false
        casterGuid[token] = guid
        casterName[token] = guid and UnitName(token) or false
    end
    if not guid then return "o", nil end
    if guid == playerGuid then return "p", nil end
    return guid, casterName[token] or nil
end

local function Probe(rec, token, t, sp, index, filter, caster, sg)
    if TIP_SPELLS[sp] and not probes["tip" .. sp] then
        probes["tip" .. sp] = true
        local count, left = ns.ScanTooltip("SetUnitAura", token, index, filter)
        local lines = {}
        for i = 1, count do
            if left[i] and left[i] ~= "" then
                lines[#lines + 1] = left[i]
            end
        end
        Warn(t, "auratip", sp .. "," .. concat(lines, " / "))
    end
    if sg and sg ~= "p" and sg ~= "o" and caster and not probes["totem" .. sp] and sub(sg, 3, 4) == "F1" then
        probes["totem" .. sp] = true
        local _, class = UnitClass(caster)
        Warn(t, "totem", sp .. "," .. caster .. "," .. (class or ""))
    end
end

local function Proc(sp, t, ev)
    local proc = lastProc[sp]
    if proc then
        proc.at, proc.ev = t, ev
    else
        lastProc[sp] = { at = t, ev = ev, sg = "p" }
    end
end

local tipValue = {}
local REMAINING = ns.FormatPatterns("SPELL_TIME_REMAINING_SEC", "SPELL_TIME_REMAINING_MIN", "SPELL_TIME_REMAINING_HOURS",
    "SPELL_TIME_REMAINING_DAYS")

local function Remaining(text)
    for i = 1, #REMAINING do
        if match(text, REMAINING[i]) then return true end
    end
    return false
end

local function TipValue(t, token, index, filter, sp)
    local count, lines = ns.ScanLines("SetUnitAura", token, index, filter)
    for i = 2, count do
        local text = lines[i]
        local number = text and match(text, "%d+")
        if number and not Remaining(text) then
            if tipValue[sp] ~= number then
                tipValue[sp] = number
                Warn(t, "av", sp .. "," .. number)
            end
            return
        end
    end
end

local function ScanOther(rec, token, filter, f, t, fresh, silent)
    local au = rec.au
    local ug, un = rec.guid, rec.name
    local base = scanGen * OCC_STEP
    local fKey = f * SP_STEP
    for i = 1, AURA_SCAN do
        local name, _, _, count, _, duration, expiration, caster, _, _, sp = UnitAura(token, i, filter)
        if not name then break end
        if i == AURA_WARN_AT and not aura41Warned and not silent then
            aura41Warned = true
            Warn(t, "aura41", token)
        end
        sp = sp or 0
        local sg, sn
        if caster == "player" then
            sg = "p"
        elseif caster then
            sg, sn = Caster(caster)
        end
        local index = rec.srcIdx[sg or ""]
        if not index then
            rec.srcN = rec.srcN + 1
            index = rec.srcN
            rec.srcIdx[sg or ""] = index
        end
        local key0 = sp + fKey + index * SRC_STEP
        local k = 0
        local o = occ[key0]
        if o and o >= base then
            k = o - base + 1
        end
        occ[key0] = base + k
        local key = key0 + k * K_STEP
        count = count or 0
        local e = (expiration or 0) * 1000 + 0.5
        e = e - e % 1
        local d = (duration or 0) * 1000 + 0.5
        d = d - d % 1
        local a = au[key]
        if not a then
            if rec.auN >= AURA_CAP then
                if not auraCapWarned and not silent then
                    auraCapWarned = true
                    Warn(t, "auracap", token)
                end
            else
                rec.auN = rec.auN + 1
                a = { sp = sp, f = f, k = k, n = count, d = d, e = e, sg = sg, sn = sn, gen = scanGen }
                au[key] = a
                if not silent then
                    Row(AuraRow, t, ug, un, fresh and "=" or "+", sp, count, d, e, sg, sn, k, f, name)
                    Probe(rec, token, t, sp, i, filter, caster, sg)
                end
            end
        else
            a.gen = scanGen
            if e ~= a.e or sg ~= a.sg then
                local dd = d ~= a.d and d or nil
                a.n, a.d, a.e, a.sg, a.sn = count, d, e, sg, sn
                if not silent then
                    Row(AuraRow, t, ug, un, "~", sp, count, dd, e, sg, sn, k, f)
                end
            elseif count ~= a.n then
                local dd = d ~= a.d and d or nil
                a.n, a.d = count, d
                if not silent then
                    Row(AuraRow, t, ug, un, "#", sp, count, dd, e, sg, sn, k, f)
                end
            end
        end
    end
end

local function ScanPlayer(rec, token, filter, f, t, fresh, silent)
    local au = rec.au
    local un = rec.name
    local base = scanGen * OCC_STEP
    local fKey = f * SP_STEP
    local hook = onPlayer
    for i = 1, AURA_SCAN do
        local name, rank, _, count, _, duration, expiration, caster, _, _, sp = UnitAura(token, i, filter)
        if not name then break end
        if i == AURA_WARN_AT and not aura41Warned and not silent then
            aura41Warned = true
            Warn(t, "aura41", token)
        end
        sp = sp or 0
        local sg, sn
        if caster == "player" then
            sg = "p"
        elseif caster then
            sg, sn = Caster(caster)
        end
        local key0 = sp + fKey
        local k = 0
        local o = occ[key0]
        if o and o >= base then
            k = o - base + 1
        end
        occ[key0] = base + k
        local key = key0 + k * K_STEP
        count = count or 0
        local e = (expiration or 0) * 1000 + 0.5
        e = e - e % 1
        local d = (duration or 0) * 1000 + 0.5
        d = d - d % 1
        local a = au[key]
        if not a then
            rec.auN = rec.auN + 1
            a = { sp = sp, f = f, k = k, n = count, d = d, e = e, sg = sg, sn = sn, gen = scanGen, i = i, rk = rank }
            au[key] = a
            if hook and not fresh then
                hook("+", sp, count, d, e, sg, f)
            end
            if not silent then
                Row(AuraRow, t, false, un, fresh and "=" or "+", sp, count, d, e, sg, sn, k, f, name)
                Probe(rec, token, t, sp, i, filter, caster, sg)
                if TIP_SPELLS[sp] then
                    TipValue(t, token, i, filter, sp)
                end
            end
            if sg == "p" and d > 0 and not fresh then
                Proc(sp, late and e - d or t, 1)
            end
        else
            a.gen, a.i, a.rk = scanGen, i, rank
            if e ~= a.e or sg ~= a.sg then
                local dd = d ~= a.d and d or nil
                a.n, a.d, a.e, a.sg, a.sn = count, d, e, sg, sn
                if hook then
                    hook("~", sp, count, d, e, sg, f)
                end
                if not silent then
                    Row(AuraRow, t, false, un, "~", sp, count, dd, e, sg, sn, k, f)
                    if TIP_SPELLS[sp] then
                        TipValue(t, token, i, filter, sp)
                    end
                end
                if sg == "p" and d > 0 then
                    Proc(sp, late and e - d or t, 2)
                end
            elseif count ~= a.n then
                local dd = d ~= a.d and d or nil
                a.n, a.d = count, d
                if hook then
                    hook("#", sp, count, d, e, sg, f)
                end
                if not silent then
                    Row(AuraRow, t, false, un, "#", sp, count, dd, e, sg, sn, k, f)
                    if TIP_SPELLS[sp] then
                        TipValue(t, token, i, filter, sp)
                    end
                end
                if sg == "p" and d > 0 then
                    Proc(sp, late and e - d or t, 3)
                end
            end
        end
    end
end

local function Scan(rec, token, t, silent)
    scanGen = scanGen + 1
    local fresh = rec.au == nil
    if fresh then
        rec.au, rec.auN, rec.srcIdx, rec.srcN = {}, 0, {}, 0
    end
    rec.auraAt, rec.auraTok = t, token
    local scan = rec.player and ScanPlayer or ScanOther
    scan(rec, token, "HELPFUL", 0, t, fresh, silent)
    scan(rec, token, "HARMFUL", 1, t, fresh, silent)
    local ug, un = rec.player and false or rec.guid, rec.name
    for key, a in next, rec.au do
        if a.gen ~= scanGen then
            rec.au[key] = nil
            rec.auN = rec.auN - 1
            if rec.player and onPlayer then
                onPlayer("-", a.sp, a.n, a.d, a.e, a.sg, a.f)
            end
            if not silent then
                Row(AuraRow, t, ug, un, "-", a.sp, nil, nil, nil, a.sg, a.sn, a.k, a.f)
            end
        end
    end
end

local function Lost(rec, t)
    if rec.au and (live or part) then
        Row(AuraRow, t, rec.guid, rec.name, "x")
    end
    rec.au = nil
    rec.seen = false
    rec.tok = nil
end

function Units.ScanToken(token, t, silent)
    local guid = UnitGUID(token)
    if not guid then return nil end
    local rec = Rec(guid)
    rec.name = rec.name or UnitName(token)
    if not silent then
        First(rec, token, t)
    end
    Scan(rec, token, t, silent)
    return rec
end

local function Bind(guid, token, t)
    local rec = recs[guid]
    if not rec then
        if not FIXED_SET[token] and not want[guid] then return end
        rec = Rec(guid)
    end
    local tok = rec.tok
    if tok ~= token and (not tok or (FIXED_SET[token] and not FIXED_SET[tok]) or UnitGUID(tok) ~= guid) then
        rec.tok = token
    end
    rec.lostAt = nil
    if not rec.polled then
        rec.polled = true
        polled[#polled + 1] = rec
    end
    if not rec.seen then
        rec.seen = true
        rec.name = rec.name or UnitName(token)
        First(rec, token, t)
        if not rec.player then
            Scan(rec, token, t)
        end
    end
end

local function Group(t)
    groupAt = t
    raidN, partyN = GetNumRaidMembers(), GetNumPartyMembers()
end

local RAID_UNIT = {}
for i = 1, 40 do
    RAID_UNIT["raid" .. i] = true
end

local function OwlOf(token)
    local guid = false
    if RAID_UNIT[token] and owlName then
        local _, class = UnitClass(token)
        if class == "DRUID" then
            guid = UnitGUID(token) or false
            if guid == playerGuid then
                guid = false
            end
        end
    end
    owlTok[token] = guid
    return guid
end

local function Owl(token, t, guid)
    local bits = UnitAura(token, owlName) and 1 or 0
    if bits == 1 then
        owlSeen[guid] = true
    elseif not owlSeen[guid] then
        return
    end
    if UnitIsDeadOrGhost(token) then bits = bits + 2 end
    if UnitInRange(token) then bits = bits + 4 end
    if UnitIsConnected(token) then bits = bits + 8 end
    if owlBits[guid] == bits then return end
    owlBits[guid] = bits
    Row(BitsRow, t, guid, UnitName(token), "OW", bits)
end

local sweepDirty = true

local function Track(token)
    local guid = UnitGUID(token)
    if guid ~= fixedGuid[token] then
        fixedGuid[token] = guid
        sweepDirty = true
    end
    return guid
end

local function Cached()
    for token in pairs(CACHED) do
        fixedGuid[token] = UnitGUID(token)
    end
    bossLive = UnitExists("boss2") or UnitExists("boss3") or UnitExists("boss4") or false
    groupAt = nil
    sweepDirty = true
end

local function Sweep(t)
    local boss = Track("boss1")
    if boss or bossLive then
        Track("boss2")
        Track("boss3")
        Track("boss4")
    elseif fixedGuid.boss2 or fixedGuid.boss3 or fixedGuid.boss4 then
        fixedGuid.boss2, fixedGuid.boss3, fixedGuid.boss4 = nil, nil, nil
        sweepDirty = true
    end
    if fixedGuid.mouseover then
        Track("mouseover")
    end
    if sweepDirty then
        sweepDirty = false
        for i = 1, #FIXED do
            local token = FIXED[i]
            local guid = fixedGuid[token]
            if guid then
                local rec = recs[guid]
                if not (rec and rec.tok == token and rec.polled and rec.seen) then
                    Bind(guid, token, t)
                end
            end
        end
    end
    if not groupAt or t - groupAt >= GROUP_MS then
        Group(t)
    end
    local n = #ROTATE
    if raidN == 0 and partyN == 0 then
        rotateAt = (rotateAt - 1 + ROTATE_PER_FRAME) % n + 1
        return
    end
    local any = next(want) ~= nil
    for _ = 1, ROTATE_PER_FRAME do
        local token = ROTATE[rotateAt]
        local owner = OWNER[rotateAt]
        rotateAt = rotateAt + 1
        if rotateAt > n then
            rotateAt = 1
        end
        if any and (owner > 0 and owner <= raidN or owner < 0 and -owner <= partyN) then
            local guid = UnitGUID(token)
            if guid and want[guid] then
                Bind(guid, token, t)
            end
        end
    end
end

local function SpeedRow(t, v)
    return Timed(t, "PM", ";" .. NumberText(v))
end

local function Poll(t, frame)
    if not live then return end
    local v = GetUnitSpeed("player")
    if v ~= speed then
        speed = v
        Row(SpeedRow, t, v)
    end
    Sweep(t)
    local target = fixedGuid.target
    local i = 1
    while i <= #polled do
        local rec = polled[i]
        local token = rec.tok
        local now
        if token and FIXED_SET[token] then
            now = fixedGuid[token]
        elseif token then
            now = UnitGUID(token)
        end
        if token and now ~= rec.guid then
            sweepDirty = true
            token = nil
            rec.tok = nil
            rec.lostAt = rec.lostAt or t
        end
        if rec.player and not token then
            rec.polled, rec.lostAt, rec.tok = nil, nil, "player"
            table.remove(polled, i)
        elseif token then
            counters.enemyPolls = counters.enemyPolls + 1
            if Health(rec, token, t, true) then
                counters.enemyChanges = counters.enemyChanges + 1
            end
            if rec.guid == target or ns.Recorder.IsSubject(rec.guid) then
                local slow = (frame + i) % SLOW_EVERY == 0 or rec.dirty
                if slow then
                    rec.dirty = nil
                    Bits(rec, token, t)
                end
                Range(rec, token, t)
            else
                rec.bits, rec.rg = nil, nil
            end
            if not EVENT_AURA[token] and not rec.player and (not rec.auraAt or t - rec.auraAt >= RESCAN_MS) then
                Scan(rec, token, t)
            end
            i = i + 1
        elseif rec.lostAt and t - rec.lostAt >= LOST_MS then
            rec.polled = nil
            Lost(rec, t)
            table.remove(polled, i)
        else
            rec.lostAt = rec.lostAt or t
            i = i + 1
        end
    end
end

Stream.OnFrame(Poll)

local function ResetStates(t)
    sweepDirty = true
    for _, rec in pairs(recs) do
        rec.hpMaxW, rec.uf, rec.au, rec.bits, rec.rg, rec.seen = nil, nil, nil, nil, nil, nil
        rec.hp, rec.max, rec.hpW, rec.hpAt, rec.held = nil, nil, nil, nil, nil
        rec.polled = nil
    end
    polled = {}
    speed = nil
    occ = {}
    auraCapWarned, aura41Warned = false, false
    for guid, at in pairs(want) do
        if t - at > FORGET_MS then
            want[guid] = nil
        end
    end
    for guid, rec in pairs(recs) do
        if not rec.player and not want[guid] then
            recs[guid] = nil
        end
    end
    lastHurt = {}
    tipValue = {}
end

local function InitialScan(t)
    Cached()
    playerGuid = UnitGUID("player")
    local me = Rec(playerGuid)
    me.name = UnitName("player")
    me.seen = true
    Scan(me, "player", t)
    Health(me, "player", t)
    Poll(t, 0)
    local pet = UnitGUID("pet")
    if pet then
        local rec = Rec(pet)
        if not rec.au then
            rec.name = rec.name or UnitName("pet")
            First(rec, "pet", t)
            Scan(rec, "pet", t)
        end
    end
end

local function Rescan(t, keep)
    local had = {}
    if keep then
        for guid, rec in pairs(recs) do
            if rec.au then
                had[guid] = rec.name
            end
        end
    end
    ResetStates(t)
    InitialScan(t)
    for guid, name in pairs(had) do
        local rec = recs[guid]
        if not (rec and rec.au) then
            Row(AuraRow, t, guid, name, "x")
        end
    end
end

Stream.OnReset(function(t)
    Rescan(t, true)
end)

local Listen

local AuraMode

function Units.Begin(t)
    local ring = live
    part = true
    live = true
    AuraMode()
    Listen(true)
    probes = {}
    ResetCounters()
    for guid in next, owlBits do
        owlBits[guid] = nil
    end
    Rescan(t, ring)
end

function Units.Live(on)
    live = on and true or false
    AuraMode()
    if on then
        Listen(true)
        Rescan(Now(), false)
    end
end

function Units.End()
    part = false
    return counters
end

function Units.OnPlayerAura(fn)
    onPlayer = fn
end


function Units.Want(guid, flags)
    if guid and flags and floor(flags / 2048) % 2 == 1 and floor(flags / 256) % 2 == 0 then
        want[guid] = Now()
    end
end

function Units.Subject(guid, t)
    local rec = recs[guid]
    local token = rec and rec.tok
    if token and UnitGUID(token) == guid then
        Bits(rec, token, t)
        Range(rec, token, t)
    end
end

function Units.Hurt(guid, t)
    lastHurt[guid] = t
end

function Units.Died(guid, t)
    local hurt = lastHurt[guid]
    if not (hurt and t - hurt < HURT_MS) then
        counters.visDeath = counters.visDeath + 1
    end
    local rec = recs[guid]
    if rec and rec.hp ~= 0 and part then
        rec.hp = 0
        if not rec.ally then
            rec.hpW, rec.hpAt, rec.held = 0, t, nil
            Row(HealthRow, t, guid, rec.name, 0)
        end
    end
end

function Units.AuraCasters()
    local found = {}
    local me = playerGuid and recs[playerGuid]
    if me and me.au then
        for _, a in pairs(me.au) do
            local sg = a.sg
            if sg and sg ~= "p" and sg ~= "o" then
                found[sg] = true
            end
        end
    end
    return found
end

function Units.SetBuffers(map)
    buffers = map
end

function Units.LastProcs()
    return lastProc
end

function Units.Counters()
    return counters
end

local frame = CreateFrame("Frame")
local LIVE_EVENTS = { "UNIT_HEALTH", "UNIT_MAXHEALTH", "UNIT_FLAGS", "UNIT_FACTION", "UNIT_DEFENSE" }
local LIVE_SET = {}
for _, event in ipairs(LIVE_EVENTS) do
    LIVE_SET[event] = true
end

local function OnAura(token)
    local t = Now()
    if token == "player" then
        if live then
            ns.Recorder.PlayerAura(t)
        end
        playerGuid = playerGuid or UnitGUID("player")
        local me = Rec(playerGuid)
        me.name = me.name or UnitName("player")
        Scan(me, "player", t, not live)
        return
    end
    if not live then return end
    local owl = owlTok[token]
    if owl == nil then
        owl = OwlOf(token)
    end
    if owl and part then
        Owl(token, t, owl)
    end
    if buffers[token] then
        if not CheckInteractDistance(token, 1) then
            counters.far = counters.far + 1
            if UnitAura(token, 1, "HELPFUL") then
                counters.farAura = counters.farAura + 1
            end
        end
        return
    end
    if not EVENT_AURA[token] then return end
    local guid = UnitGUID(token)
    if not guid then return end
    playerGuid = playerGuid or UnitGUID("player")
    if guid == playerGuid then return end
    local rec = Rec(guid)
    local seen = rec.auraTok
    if rec.auraAt == t and seen and seen ~= token and EVENT_AURA[seen] and UnitGUID(seen) == guid then
        return
    end
    rec.name = rec.name or UnitName(token)
    Scan(rec, token, t)
end

local function OnHealth(token)
    if not live or not ALLY[token] then
        local guid = live and EVENT_AURA[token] and UnitGUID(token)
        local rec = guid and recs[guid]
        if rec and rec.tok == token then
            Health(rec, token, Now())
        end
        return
    end
    local guid = UnitGUID(token)
    if not guid then return end
    counters.allyHealth = counters.allyHealth + 1
    local rec = Rec(guid)
    if rec.ally then return end
    if not rec.tok or UnitGUID(rec.tok) ~= guid then
        rec.tok = token
    end
    local t = Now()
    if not rec.uf then
        First(rec, token, t)
    end
    Health(rec, token, t)
end

local function Dirty(token)
    local guid = UnitGUID(token)
    local rec = guid and recs[guid]
    if rec then
        rec.dirty = true
    end
end

frame:SetScript("OnEvent", function(_, event, token)
    if event == "UNIT_AURA" then
        if token and (live or token == "player") then
            ns.Recorder.Run(OnAura, "aura", token)
        end
    elseif not live and LIVE_SET[event] then
        Listen(false)
    elseif event == "UNIT_HEALTH" or event == "UNIT_MAXHEALTH" then
        ns.Recorder.Run(OnHealth, "health", token)
    elseif event == "UNIT_FLAGS" then
        if token == "player" then
            counters.flagsPlayer = counters.flagsPlayer + 1
        elseif token and sub(token, 1, 4) == "boss" then
            counters.flagsBoss = counters.flagsBoss + 1
        end
        if live and token then
            Dirty(token)
        end
    elseif event == "UNIT_DEFENSE" then
        if token == "player" then
            counters.defense = counters.defense + 1
        end
    elseif event == "UNIT_FACTION" then
        if live and token then
            Dirty(token)
        end
    elseif event == "PLAYER_TARGET_CHANGED" then
        Track("target")
    elseif event == "PLAYER_FOCUS_CHANGED" then
        fixedGuid.focus = UnitGUID("focus")
        sweepDirty = true
    elseif event == "UPDATE_MOUSEOVER_UNIT" then
        fixedGuid.mouseover = UnitGUID("mouseover")
        sweepDirty = true
    elseif event == "INSTANCE_ENCOUNTER_ENGAGE_UNIT" then
        bossLive = UnitExists("boss1") or UnitExists("boss2") or UnitExists("boss3") or UnitExists("boss4") or false
    else
        groupAt = nil
        for token in next, owlTok do
            owlTok[token] = nil
        end
    end
end)
frame:RegisterEvent("PLAYER_TARGET_CHANGED")
frame:RegisterEvent("PLAYER_FOCUS_CHANGED")
frame:RegisterEvent("UPDATE_MOUSEOVER_UNIT")

local petFrame = CreateFrame("Frame")
petFrame:SetScript("OnEvent", function(_, _, token)
    if token == "pet" or token == "player" then
        fixedGuid.pettarget = UnitGUID("pettarget")
        sweepDirty = true
    end
end)
ns.RegisterUnit(petFrame, "UNIT_TARGET", "pet")
ns.RegisterUnit(petFrame, "UNIT_PET", "player")
frame:RegisterEvent("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
frame:RegisterEvent("RAID_ROSTER_UPDATE")
frame:RegisterEvent("PARTY_MEMBERS_CHANGED")

local selfFrame = CreateFrame("Frame")
local selfAt, selfAgain = -1, false

local function SelfAgain()
    selfFrame:SetScript("OnUpdate", nil)
    selfAgain = false
    if live or not quiet then return end
    selfAt = GetTime()
    ns.Recorder.Run(OnAura, "aura", "player")
end

selfFrame:SetScript("OnEvent", function(_, _, token)
    if token ~= "player" then return end
    local now = GetTime()
    if now == selfAt then
        if not selfAgain then
            selfAgain = true
            selfFrame:SetScript("OnUpdate", SelfAgain)
        end
        return
    end
    selfAt = now
    ns.Recorder.Run(OnAura, "aura", token)
end)

local auraAll, auraSelf = false, false

AuraMode = function()
    local all, own = live, not live and quiet
    if own ~= auraSelf and not own then
        selfFrame:UnregisterEvent("UNIT_AURA")
    end
    if all ~= auraAll then
        if all then
            frame:RegisterEvent("UNIT_AURA")
        else
            frame:UnregisterEvent("UNIT_AURA")
        end
    end
    if own ~= auraSelf and own then
        ns.RegisterUnit(selfFrame, "UNIT_AURA", "player")
    end
    auraAll, auraSelf = all, own
end
AuraMode()

local listening = false

Listen = function(on)
    if on == listening then return end
    listening = on
    local method = on and frame.RegisterEvent or frame.UnregisterEvent
    for _, event in ipairs(LIVE_EVENTS) do
        pcall(method, frame, event)
    end
end

function Units.Quiet(on)
    if quiet == on then return end
    quiet = on
    AuraMode()
    if on and not live then
        late = true
        ns.Recorder.Run(OnAura, "aura", "player")
        late = false
    end
end

function Units.PlayerAuras(fresh)
    playerGuid = playerGuid or UnitGUID("player")
    local me = playerGuid and recs[playerGuid]
    if (fresh or not (me and me.au)) and not live then
        OnAura("player")
        me = recs[playerGuid]
    end
    return me and me.au
end
