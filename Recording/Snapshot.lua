local addonName, ns = ...

local Snapshot, Book, Cache, Modifier, CleanStats = {}, {}, {}, {}, {}
ns.Snapshot, ns.Book, ns.Cache, ns.Modifier, ns.CleanStats = Snapshot, Book, Cache, Modifier, CleanStats

local D = ns.Data
local Store = ns.Store
local KV = ns.KV
local Yield, Call = ns.Jobs.Yield, ns.Jobs.Call

local floor, min = math.floor, math.min
local format, gsub, match, find, sub, byte = string.format, string.gsub, string.match, string.find, string.sub, string.byte
local concat, tinsert = table.concat, table.insert

local function gmatchLines(text)
    return string.gmatch(text .. "\n", "(.-)\n")
end

local NATIVE = 1
local FACTIONS = { 932, 934 }

local changedAt = 0
local changedWhy

local function Clean(value)
    if value == nil then return "" end
    local text = tostring(value)
    text = gsub(text, "|c%x%x%x%x%x%x%x%x", "")
    text = gsub(text, "|r", "")
    text = gsub(text, "|H.-|h(.-)|h", "%1")
    text = gsub(text, "|T.-|t", "")
    text = gsub(text, "|A.-|a", "")
    text = gsub(text, "|", "/")
    text = gsub(text, "[\r\n]+", " ")
    text = gsub(text, ";", ",")
    text = gsub(text, "^%s+", "")
    text = gsub(text, "%s+$", "")
    return text
end

local function Value(value)
    if type(value) == "number" then
        if value == floor(value) then
            return format("%.0f", value)
        end
        local text = format("%.2f", value)
        text = gsub(text, "0+$", "")
        text = gsub(text, "%.$", "")
        return text
    end
    return Clean(value)
end

local Writer = {}
Writer.__index = Writer

function Writer:Line(tag, ...)
    local list = self.target and self[self.target] or self.lines
    list[#list + 1] = { v = true, n = select("#", ...), tag, ... }
end

function Writer:Raw(tag, ...)
    local list = self.lines
    list[#list + 1] = { v = true, r = true, n = select("#", ...), tag, ... }
end

function Writer:KV(tag, ...)
    local list = self.lines
    list[#list + 1] = ns.Line(tag, ...)
end

function Writer:Add(entry)
    self.lines[#self.lines + 1] = entry
end

function Writer.Text(e)
    if type(e) == "string" or not e.v then return ns.Text(e) end
    local parts = { e[1] }
    local raw = e.r
    for i = 2, e.n, 2 do
        local value = e[i + 1]
        if value ~= nil then
            local text = raw and type(value) == "number" and format("%.9g", value) or Value(value)
            if text ~= "" then
                parts[#parts + 1] = e[i] .. "=" .. text
            end
        end
    end
    return concat(parts, ";")
end

function Writer.Tag(e)
    if type(e) == "string" then return match(e, "^[^;]*") end
    return e[1]
end

local function NewWriter()
    return setmetatable({ lines = {}, talents = {}, items = {} }, Writer)
end

local function ParseGuid(hex)
    if type(hex) ~= "string" or #hex < 18 then
        return 0, hex or ""
    end
    local high = tonumber(hex:sub(3, 10), 16) or 0
    local low = tonumber(hex:sub(11, 18), 16) or 0
    return high * 4294967296 + low, hex
end

local function WriteIdentity(w)
    local client, build = GetBuildInfo()
    w:Line("SNAPSHOT", "addon", addonName, "version", ns.VERSION, "format", ns.FORMAT,
        "time", date("%Y-%m-%d %H:%M:%S"), "client", client, "clientBuild", build, "realm", GetRealmName(),
        "calm", changedAt > 0 and ns.MsSince(changedAt) or nil, "flight", UnitOnTaxi("player") and 1 or nil)

    local guid, guidHex = ParseGuid(UnitGUID("player"))
    local race, raceToken, raceId = UnitRace("player")
    local class, classToken, classId = UnitClass("player")
    local faction, factionName = UnitFactionGroup("player")
    local guild = GetGuildInfo("player")
    w:Line("PLAYER", "name", UnitName("player"), "guid", guid, "guidHex", guidHex, "level", UnitLevel("player"),
        "race", race, "raceToken", raceToken, "raceId", raceId, "class", class, "classToken", classToken,
        "classId", classId, "gender", UnitSex("player"), "faction", faction, "factionName", factionName,
        "guild", guild)

    local form = GetShapeshiftForm()
    if form > 0 then
        local _, formName = GetShapeshiftFormInfo(form)
        w:Line("FORM", "index", form, "name", formName)
    end

    local resource = { "RESOURCE", "healthMax", UnitHealthMax("player") }
    local powers = {}
    for kind = 0, 6 do
        local maxPower = UnitPowerMax("player", kind)
        if maxPower > 0 then
            resource[#resource + 1] = D.POWER_KEY[kind]
            resource[#resource + 1] = maxPower
            powers[#powers + 1] = { kind = kind, max = maxPower }
        end
    end
    w:Line(unpack(resource))

    local primary = UnitPowerType("player")
    for _, power in ipairs(powers) do
        w:Line("POWER", "type", power.kind, "key", D.POWER_KEY[power.kind], "cur", UnitPower("player", power.kind),
            "max", power.max, "primary", power.kind == primary and 1 or nil)
    end
end

local function FirstAura(w, known)
    for _, list in ipairs({ w.auras.buffs, w.auras.debuffs }) do
        for _, aura in ipairs(list) do
            if known[aura.spellId] then return aura end
        end
    end
end

local function WriteBoosts(w)
    local category = FirstAura(w, D.CATEGORY)
    if category then
        local info = D.CATEGORY[category.spellId]
        w:Line("CATEGORY", "rank", info.rank, "plus", info.plus, "points", D.CategoryPoints(info.rank, info.plus),
            "spellId", category.spellId, "name", category.name)
    end
    local vip = FirstAura(w, D.VIP_LEVEL)
    if vip then
        w:Line("VIP", "level", D.VIP_LEVEL[vip.spellId], "spellId", vip.spellId, "name", vip.name)
    end
    local zodiac = FirstAura(w, D.ZODIAC)
    if zodiac then
        w:Line("ZODIAC", "spellId", zodiac.spellId, "name", D.ZODIAC[zodiac.spellId], "aura", zodiac.name)
    end

    local info = C_PlayerInfo
    if not info then
        w:Line("UPS", "api", 0)
        return
    end
    local total, maxPoints, available = info.GetBonusStatPointInfo()
    local spent = info.GetNumBonusStatsSpent()
    local count = info.GetNumBonusStats() or 0
    if total == nil and spent == nil and count <= 0 then
        w:Line("UPS", "api", 0)
        return
    end
    w:Raw("UPS", "api", 1, "total", total, "max", maxPoints, "available", available, "spent", spent, "count", count)
    for i = 1, count do
        local name, points, bonus, perPoint = info.GetBonusStatInfo(i)
        w:Raw("BOOST", "id", i, "stat", D.BOOST_KEY[i] or ("boost" .. i), "name", name, "points", points,
            "bonus", bonus, "perPoint", perPoint)
    end
end

local function WriteSirus(w)
    local unit = C_Unit
    if not unit then return end
    local category, categorySpell = unit.GetCategoryInfo("player")
    local zodiacRace, zodiac = unit.GetZodiacByDebuff("player")
    w:Line("SIRUS", "category", category, "categorySpell", categorySpell, "vipCategory", unit.GetVipCategory("player"),
        "zodiacRace", zodiacRace, "zodiac", zodiac)
end

local function SchoolName(school)
    return _G["DAMAGE_SCHOOL" .. school] or ("school" .. school)
end

local function WriteStats(w)
    for i = 1, 5 do
        local stat, effective, pos, neg = UnitStat("player", i)
        w:Line("STAT", "id", D.STAT_KEY[i], "value", effective, "base", stat - pos - neg, "pos", pos, "neg", neg)
    end

    local armorBase, armor, _, armorPos, armorNeg = UnitArmor("player")
    w:Line("STAT", "id", "armor", "value", armor, "base", armorBase, "pos", armorPos, "neg", armorNeg)

    local defense, defenseMod = UnitDefense("player")
    w:Line("STAT", "id", "defense", "value", defense + defenseMod, "base", defense, "mod", defenseMod)

    w:Line("STAT", "id", "dodge", "pct", GetDodgeChance())
    w:Line("STAT", "id", "parry", "pct", GetParryChance())
    w:Line("STAT", "id", "block", "pct", GetBlockChance())
    w:Line("STAT", "id", "block_value", "value", GetShieldBlock())
    w:Line("STAT", "id", "resilience", "value", min(GetCombatRating(15), GetCombatRating(16), GetCombatRating(17)))

    local onslaught = GetOnslaughtRating and GetOnslaughtRating()
    if onslaught then
        w:Line("STAT", "id", "onslaught", "value", onslaught)
    end

    local ap, apPos, apNeg = UnitAttackPower("player")
    w:Line("STAT", "id", "attack_power", "value", ap + apPos + apNeg, "base", ap, "pos", apPos, "neg", apNeg)
    w:Line("STAT", "id", "crit_melee", "pct", GetCritChance())

    local expertise, expertiseOff = GetExpertise()
    local expertisePct, expertiseOffPct = GetExpertisePercent()
    w:Line("STAT", "id", "expertise", "value", expertise, "offhand", expertiseOff, "pct", expertisePct,
        "offhandPct", expertiseOffPct)

    local mainSpeed, offSpeed = UnitAttackSpeed("player")
    w:Line("STAT", "id", "melee_speed", "main", mainSpeed, "off", offSpeed)

    local minDamage, maxDamage, minOff, maxOff = UnitDamage("player")
    w:Line("STAT", "id", "melee_damage", "min", floor(minDamage + 0.5), "max", floor(maxDamage + 0.5),
        "minOff", minOff and floor(minOff + 0.5), "maxOff", maxOff and floor(maxOff + 0.5))

    local rap, rapPos, rapNeg = UnitRangedAttackPower("player")
    w:Line("STAT", "id", "ranged_attack_power", "value", rap + rapPos + rapNeg, "base", rap, "pos", rapPos,
        "neg", rapNeg)
    w:Line("STAT", "id", "crit_ranged", "pct", GetRangedCritChance())

    local rangedSpeed, rangedMin, rangedMax = UnitRangedDamage("player")
    w:Line("STAT", "id", "ranged_damage", "speed", rangedSpeed, "min", floor(rangedMin + 0.5),
        "max", floor(rangedMax + 0.5))

    for school = 2, 7 do
        w:Line("STAT", "id", "spell_power", "school", school, "name", SchoolName(school),
            "value", GetSpellBonusDamage(school))
    end
    w:Line("STAT", "id", "spell_healing", "value", GetSpellBonusHealing())
    for school = 2, 7 do
        w:Line("STAT", "id", "crit_spell", "school", school, "name", SchoolName(school),
            "pct", GetSpellCritChance(school))
    end
    w:Line("STAT", "id", "spell_penetration", "value", GetSpellPenetration())

    local regen, regenCasting = GetManaRegen()
    w:Line("STAT", "id", "mana_regen", "value", regen * 5, "casting", regenCasting * 5)
    w:Line("STAT", "id", "armor_penetration", "pct", GetArmorPenetration())

    for school = 1, 6 do
        local base, total, pos, neg = UnitResistance("player", school)
        w:Line("RES", "school", school, "name", SchoolName(school + 1), "value", total, "base", base, "pos", pos,
            "neg", neg)
    end
end

local function WriteRawStats(w)
    for i = 1, 5 do
        local stat, effective, pos, neg = UnitStat("player", i)
        w:Raw("RAW_STAT", "id", D.STAT_KEY[i], "stat", stat, "effective", effective, "pos", pos,
            "neg", neg)
    end

    local armorBase, armorEffective, armor, armorPos, armorNeg = UnitArmor("player")
    w:Raw("RAW_ARMOR", "base", armorBase, "effective", armorEffective, "armor", armor,
        "pos", armorPos, "neg", armorNeg)

    local defense, defenseMod = UnitDefense("player")
    w:Raw("RAW_DEFENSE", "base", defense, "mod", defenseMod, "total", defense + defenseMod)

    w:Raw("RAW_AVOID", "dodge", GetDodgeChance(), "parry", GetParryChance(), "block", GetBlockChance(),
        "blockValue", (GetShieldBlock()))
    w:Raw("RAW_CRIT_HELPERS", "melee", GetCritChance(), "ranged", GetRangedCritChance(),
        "fromAgi", GetCritChanceFromAgility("player"),
        "spellFromInt", (GetSpellCritChanceFromIntellect("player")))
    for school = 2, 7 do
        w:Raw("RAW_SPELL_CRIT", "school", school, "value", (GetSpellCritChance(school)))
    end
    for id = 1, 25 do
        w:Raw("RAW_RATING", "id", id, "key", D.RATING_KEY[id], "rating", GetCombatRating(id),
            "bonus", (GetCombatRatingBonus(id)))
    end

    local ap, apPos, apNeg = UnitAttackPower("player")
    w:Raw("RAW_AP", "base", ap, "pos", apPos, "neg", apNeg, "total", ap + apPos + apNeg)
    local rap, rapPos, rapNeg = UnitRangedAttackPower("player")
    w:Raw("RAW_RAP", "base", rap, "pos", rapPos, "neg", rapNeg, "total", rap + rapPos + rapNeg)

    local _, str = UnitStat("player", 1)
    local _, agi = UnitStat("player", 2)
    w:Raw("RAW_AP_HELPERS", "str", str, "fromStr", GetAttackPowerForStat(1, str), "agi", agi,
        "fromAgi", (GetAttackPowerForStat(2, agi)))

    local expertise, expertiseOff = GetExpertise()
    local expertisePct, expertiseOffPct = GetExpertisePercent()
    w:Raw("RAW_EXPERTISE", "main", expertise, "off", expertiseOff, "mainPct", expertisePct,
        "offPct", expertiseOffPct)

    local mainSpeed, offSpeed = UnitAttackSpeed("player")
    w:Raw("RAW_MELEE_SPEED", "main", mainSpeed, "off", offSpeed)

    local minDamage, maxDamage, minOff, maxOff, physicalPos, physicalNeg, percent = UnitDamage("player")
    w:Raw("RAW_MELEE_DAMAGE", "min", minDamage, "max", maxDamage, "minOff", minOff,
        "maxOff", maxOff, "physicalPos", physicalPos, "physicalNeg", physicalNeg,
        "percent", percent)

    local rangedSpeed, rangedMin, rangedMax, rangedPos, rangedNeg, rangedPercent = UnitRangedDamage("player")
    w:Raw("RAW_RANGED_DAMAGE", "speed", rangedSpeed, "min", rangedMin, "max", rangedMax,
        "physicalPos", rangedPos, "physicalNeg", rangedNeg, "percent", rangedPercent)

    for school = 2, 7 do
        w:Raw("RAW_SPELL_POWER", "school", school, "value", (GetSpellBonusDamage(school)))
    end
    w:Raw("RAW_HEALING", "value", (GetSpellBonusHealing()))
    w:Raw("RAW_PENETRATION", "spell", GetSpellPenetration(), "armorPct", (GetArmorPenetration()))

    local regen, regenCasting = GetManaRegen()
    w:Raw("RAW_MANA_REGEN", "normalPerSec", regen, "castingPerSec", regenCasting,
        "normalMP5", regen * 5, "castingMP5", regenCasting * 5)

    if GetUnitMaxHealthModifier then
        w:Raw("RAW_HEALTH_MOD", "value", (GetUnitMaxHealthModifier("player")))
    end
end

local function WriteAuras(w)
    for _, aura in ipairs(w.auras.buffs) do
        w:Line("BUFF", "i", aura.index, "spellId", aura.spellId, "name", aura.name, "rank", aura.rank,
            "stacks", aura.count, "duration", aura.duration, "caster", aura.caster, "casterGuid", aura.casterGuid)
    end
    for _, aura in ipairs(w.auras.debuffs) do
        w:Line("DEBUFF", "i", aura.index, "spellId", aura.spellId, "name", aura.name, "rank", aura.rank,
            "stacks", aura.count, "duration", aura.duration, "type", aura.debuffType, "caster", aura.caster,
            "casterGuid", aura.casterGuid)
    end
end

local function TalentId(tab, index)
    local link = GetTalentLink(tab, index, false, false, NATIVE, false)
    return link and tonumber(match(link, "|Htalent:(%-?%d+)"))
end

local function TalentGroups()
    local groups = C_Talent and C_Talent.GetNumTalentGroups() or 0
    local active = C_Talent and C_Talent.GetActiveTalentGroup() or 0
    if groups < 1 then
        groups = GetNumTalentGroups()
    end
    if active < 1 then
        active = GetActiveTalentGroup()
    end
    if groups < 1 then
        groups = 1
    end
    if active < 1 then
        active = 1
    end
    return groups, active
end

local function TabPoints()
    local spent = {}
    for tab = 1, GetNumTalentTabs() do
        local _, _, points = GetTalentTabInfo(tab, false, false, NATIVE)
        spent[tab] = points
    end
    return spent
end

function Snapshot.MainTab()
    return ns.MainTab(unpack(TabPoints()))
end

local function TabTalents(tab, visit)
    for index = 1, GetNumTalents(tab) do
        local name, _, tier, column, rank, maxRank = GetTalentInfo(tab, index, false, false, NATIVE)
        if rank > 0 then
            visit(index, TalentId(tab, index), rank, maxRank, tier, column, name)
        end
    end
end

local function EachGlyph(visit)
    for socket = 1, 6 do
        local enabled, glyphType, glyphSpell = GetGlyphSocketInfo(socket, NATIVE)
        if enabled and glyphSpell and glyphSpell ~= 0 then
            visit(socket, glyphType == 1 and "major" or "minor", glyphSpell)
        end
    end
end

local function WriteTalents(w)
    w:Add("\001talents")
    w.target = "talents"
    local groups, active = TalentGroups()
    w:Line("TALENTS", "groups", groups, "active", active, "native", NATIVE)

    local spentByTab = TabPoints()
    local tabs = #spentByTab
    w:Line("TALENTGROUP", "id", active, "points", concat(spentByTab, "/"),
        "unspent", GetUnspentTalentPoints(false, false, NATIVE))

    if C_Talent and C_Talent.GetTalentGroupPointSpent then
        local sirus = { C_Talent.GetTalentGroupPointSpent(active) }
        if #sirus > 0 then
            Snapshot.talentsMatch = 1
            for tab = 1, tabs do
                if (sirus[tab] or 0) ~= spentByTab[tab] then
                    Snapshot.talentsMatch = 0
                end
            end
        end
    end

    for tab = 1, tabs do
        Yield()
        w:Line("TREE", "group", active, "tab", tab, "name", GetTalentTabInfo(tab, false, false, NATIVE),
            "points", spentByTab[tab])
        TabTalents(tab, function(index, talentId, rank, maxRank, tier, column, name)
            w:Line("TALENT", "group", active, "tab", tab, "index", index, "talentId", talentId,
                "rank", rank, "max", maxRank, "tier", tier, "col", column, "name", name)
        end)
    end

    EachGlyph(function(socket, kind, spellId)
        w:Line("GLYPH", "group", active, "socket", socket, "type", kind, "spellId", spellId,
            "name", (GetSpellInfo(spellId)))
    end)
    w.target = nil
end

local function FirstHeader(wanted)
    for i = 1, GetNumSkillLines() do
        local name, isHeader, isExpanded = GetSkillLineInfo(i)
        if name and isHeader and wanted(name, isExpanded) then
            return i, name
        end
    end
end

local function WriteSkills(w)
    local expanded = {}
    for _ = 1, 41 do
        local index, name = FirstHeader(function(_, isExpanded)
            return not isExpanded
        end)
        if not index then break end
        expanded[name] = true
        ExpandSkillHeader(index)
    end

    local header = ""
    for i = 1, GetNumSkillLines() do
        local name, isHeader, _, rank, temp, modifier, maxRank = GetSkillLineInfo(i)
        if name then
            if isHeader then
                header = Clean(name)
            else
                local bonus = temp + modifier
                w:Line("SKILL", "name", name, "rank", rank, "max", maxRank, "bonus", bonus ~= 0 and bonus or nil,
                    "header", header)
            end
        end
    end

    for _ = 1, 41 do
        local index, name = FirstHeader(function(skill, isExpanded)
            return isExpanded and expanded[skill]
        end)
        if not index then break end
        expanded[name] = nil
        CollapseSkillHeader(index)
    end
end

local DURABILITY = ns.FormatPattern(DURABILITY_TEMPLATE)
local VOLATILE = ns.FormatPatterns("DURABILITY_TEMPLATE", "ITEM_COOLDOWN_TIME", "ITEM_COOLDOWN_TIME_DAYS",
    "ITEM_COOLDOWN_TIME_HOURS", "ITEM_COOLDOWN_TIME_MIN", "ITEM_COOLDOWN_TIME_SEC", "ITEM_ENCHANT_TIME_LEFT_SEC",
    "ITEM_ENCHANT_TIME_LEFT_MIN", "ITEM_ENCHANT_TIME_LEFT_HOURS", "ITEM_ENCHANT_TIME_LEFT_DAYS")

local function Volatile(text)
    if not text then return false end
    for _, pattern in ipairs(VOLATILE) do
        if match(text, pattern) then return true end
    end
    return false
end

local TIP_TRIES = 8
local tips = { cache = {}, links = nil, temp = { [D.WEAPON_SLOTS[1]] = 1, [D.WEAPON_SLOTS[2]] = 4 } }

local function TempEnchant(slot)
    local at = tips.temp[slot]
    if not at then return false end
    return (select(at, GetWeaponEnchantInfo())) and true or false
end

function tips.Same(cached, duration, enabled)
    return cached and cached.links == tips.links and cached.duration == duration and cached.enabled == enabled
end

function tips.Durable(cached, cur, most)
    if cached.cur == cur and cached.most == most then
        return cached.lines, cached.volatile
    end
    if not (cur and most and cached.cur and cached.most and next(cached.durability)) then return nil end
    local text = Clean(format(DURABILITY_TEMPLATE, cur, most))
    local lines = {}
    for n, line in ipairs(cached.lines) do
        lines[n] = cached.durability[n] and text or line
    end
    cached.cur, cached.most, cached.lines = cur, most, lines
    return lines, cached.volatile
end

function tips.Parse(raw)
    local lines, volatile, durability = {}, {}, {}
    local left, right = raw.left, raw.right
    local keep = raw.keep
    for i = 1, raw.count do
        local l, r = Clean(left[i]), Clean(right[i])
        local text
        if l ~= "" and r ~= "" then
            text = l .. " / " .. r
        elseif l ~= "" or r ~= "" then
            text = l ~= "" and l or r
        end
        if text then
            lines[#lines + 1] = text
            local changing = Volatile(left[i])
            volatile[#lines] = changing or nil
            if changing then
                if DURABILITY and r == "" and match(left[i], DURABILITY) and text == l then
                    durability[#lines] = true
                else
                    keep = false
                end
            end
        end
    end
    if keep then
        tips.cache[raw.slot] = { links = raw.links, cur = raw.cur, most = raw.most, duration = raw.duration,
            enabled = raw.enabled, lines = lines, volatile = volatile, durability = durability }
    elseif raw.keep then
        tips.cache[raw.slot] = nil
    end
    return lines, volatile
end

local function TooltipLines(slot, cache, defer)
    local keep, cur, most, duration, enabled = cache and tips.links and not TempEnchant(slot), nil, nil, nil, nil
    if keep then
        local start
        cur, most = GetInventoryItemDurability(slot)
        start, duration, enabled = GetInventoryItemCooldown("player", slot)
        keep = not (start and start > 0)
        if keep then
            local cached = tips.cache[slot]
            if tips.Same(cached, duration, enabled) then
                local lines, volatile = tips.Durable(cached, cur, most)
                if lines then
                    return lines, volatile
                end
            end
        end
    end
    local count, left, right, pending = ns.ScanTooltip("SetInventoryItem", "player", slot)
    local tries = 0
    while pending and tries < TIP_TRIES and ns.Jobs.Sliced() do
        tries = tries + 1
        ns.Jobs.Pause()
        count, left, right, pending = ns.ScanTooltip("SetInventoryItem", "player", slot)
    end
    if pending then
        return {}, {}, true
    end
    local raw = { slot = slot, count = count, left = left, right = right, keep = keep, links = tips.links, cur = cur,
        most = most, duration = duration, enabled = enabled }
    if defer then
        return nil, nil, false, raw
    end
    return tips.Parse(raw)
end

local function LinkFields(link)
    local body = match(link, "item:([^|]+)")
    if not body then return {} end
    local fields = {}
    for value in (body .. ":"):gmatch("(.-):") do
        fields[#fields + 1] = tonumber(value) or 0
    end
    return fields
end

local ammoPatterns = ns.FormatPatterns("AMMO_DAMAGE_TEMPLATE", "AMMO_SCHOOL_DAMAGE_TEMPLATE")

local function AmmoDps()
    local count, left = ns.ScanTooltip("SetInventoryItem", "player", 0)
    for i = 1, count do
        for _, pattern in ipairs(ammoPatterns) do
            local value = left[i] and match(left[i], pattern)
            if value then
                return tonumber((gsub(value, ",", ".")))
            end
        end
    end
end

local function WriteAmmo(w, link)
    local name = GetItemInfo(link) or match(link, "%[(.-)%]")
    w:Line("AMMO", "id", ns.ItemId(0), "name", name, "count", GetInventoryItemCount("player", 0), "dps", AmmoDps())
end

local function WriteGear(w)
    local links, equipped = {}, 0
    for _, slot in ipairs(D.SLOTS) do
        local link = GetInventoryItemLink("player", slot[1])
        links[slot[1]] = link
        if link then
            equipped = equipped + 1
        end
    end
    w.links = links
    local sig = {}
    for _, slot in ipairs(D.SLOTS) do
        sig[#sig + 1] = links[slot[1]] or ""
    end
    tips.links = concat(sig, "\n")
    w:Line("GEAR", "items", equipped)
    if links[0] then
        WriteAmmo(w, links[0])
    end
    w:Add("\001items")
    local dur, tipx = {}, {}

    for _, slot in ipairs(D.SLOTS) do
        Yield()
        local id = slot[1]
        if links[id] then
            local durability, durabilityMax = GetInventoryItemDurability(id)
            if durability then
                dur[#dur + 1] = ns.Line("DUR", "slot", id, "durability", durability, "durabilityMax", durabilityMax,
                    "broken", GetInventoryItemBroken("player", id) and 1 or nil)
            end
            local lines, volatile, pending, raw = TooltipLines(id, true, not w.full)
            if pending then
                w.tipWait = true
                tipx[#tipx + 1] = ns.Line("TIPWAIT", "slot", id)
            elseif raw then
                tipx[#tipx + 1] = { tips = raw }
                lines = {}
            end
            for n, text in ipairs(lines) do
                if volatile[n] then
                    tipx[#tipx + 1] = ns.Line("TIPX", "slot", id, "n", n, "text", text)
                elseif w.full then
                    w:Line("TIP", "slot", id, "n", n, "text", text)
                end
            end
        end
    end
    for _, line in ipairs(dur) do
        w:Add(line)
    end
    for _, line in ipairs(tipx) do
        w:Add(line)
    end
end

local function WriteItems(w)
    w.target = "items"
    for _, slot in ipairs(D.SLOTS) do
        Yield()
        local id, key = slot[1], slot[2]
        local link = GetInventoryItemLink("player", id)
        if not link then
            w:Line("ITEM", "slot", id, "key", key, "id", 0)
        else
            local fields = LinkFields(link)
            local name, _, quality, itemLevel, _, itemType, itemSubType = GetItemInfo(link)
            if not name then
                w.missing = true
                name = match(link, "%[(.-)%]")
            end
            w:Line("ITEM", "slot", id, "key", key, "id", fields[1] or 0, "name", name, "quality", quality,
                "ilvl", itemLevel, "type", itemType, "subType", itemSubType, "enchant", fields[2],
                "gem1", fields[3], "gem2", fields[4], "gem3", fields[5], "gem4", fields[6], "suffix", fields[7],
                "unique", fields[8], "linkLevel", fields[9])
        end
    end
    w.target = nil
end

local function WriteItemLinks(w)
    for _, slot in ipairs(D.SLOTS) do
        Yield()
        local id = slot[1]
        local link = GetInventoryItemLink("player", id)
        if link then
            w:KV("ITEMLINK", "slot", id, "link", match(link, "(item:[^|]+)") or "")
            local fields
            for socket = 1, 4 do
                local _, gemLink = GetItemGem(link, socket)
                local gem = gemLink and tonumber(match(gemLink, "item:(%d+)"))
                if gem then
                    w:KV("GEMITEM", "slot", id, "socket", socket, "itemId", gem)
                else
                    fields = fields or LinkFields(link)
                    if (fields[2 + socket] or 0) ~= 0 then
                        w.missing = true
                    end
                end
            end
        end
    end
end

local function WriteReputation(w)
    for _, faction in ipairs(FACTIONS) do
        local name, _, standing, barMin, barMax, barValue = GetFactionInfoByID(faction)
        if name then
            w:KV("REP", "faction", faction, "standing", standing, "value", barValue, "min", barMin, "max", barMax,
                "name", name)
        end
    end
end

local function WriteTalentLink(w)
    local link = C_Talent and C_Talent.GenerateTalentWebLink and C_Talent.GenerateTalentWebLink(false)
    if link then
        w:KV("WEB", "talents", link)
    end
end

local function WriteSpellbook(w)
    Book.Each(function(id, name, rank, tab, index)
        Yield()
        local _, _, _, cost, _, _, castTime = GetSpellInfo(id)
        w:KV("SB", "id", id, "name", name, "rank", rank or "", "ct", castTime, "cost", cost, "book", tab,
            "index", index)
    end)
end

local SECTIONS = {
    { "identity", WriteIdentity },
    { "boosts", WriteBoosts },
    { "sirus", WriteSirus },
    { "stats", WriteStats },
    { "precision_stats", WriteRawStats },
    { "auras", WriteAuras },
    { "talents", function(w) w:Add("\001talents") end },
    { "gear", WriteGear },
    { "reputation", WriteReputation },
}

local STATIC_PART = { TIP = "gear", ITEMLINK = "gear", GEMITEM = "gear", SB = "book", SKILL = "book", WEB = "book" }

local function PlayerAuras(query)
    local list = {}
    for i = 1, D.AURA_SCAN do
        local name, rank, _, count, debuffType, duration, _, caster, _, _, spellId = query("player", i)
        if not name then break end
        list[#list + 1] = {
            index = i,
            name = name,
            rank = rank ~= "" and rank or nil,
            count = count or 0,
            debuffType = debuffType,
            duration = floor((duration or 0) + 0.5),
            caster = caster,
            casterGuid = caster and UnitGUID(caster) or nil,
            spellId = spellId or 0,
        }
    end
    return list
end

Snapshot.TooltipLines = TooltipLines

function Writer.Render(list, keep)
    local out = {}
    for i = 1, #list do
        Yield()
        local e = list[i]
        local raw = type(e) == "table" and e.tips
        if raw then
            if not keep or keep("TIPX") then
                local lines, volatile = tips.Parse(raw)
                for n, text in ipairs(lines) do
                    if volatile[n] then
                        out[#out + 1] = ns.Text(ns.Line("TIPX", "slot", raw.slot, "n", n, "text", text))
                    end
                end
            end
        elseif not keep or keep(Writer.Tag(e)) then
            out[#out + 1] = Writer.Text(e)
        end
    end
    return out
end

function Writer.Texts(list, keep)
    return concat(Writer.Render(list, keep), "\n")
end

local function Capture()
    local w = NewWriter()
    w.auras = { buffs = PlayerAuras(UnitBuff), debuffs = PlayerAuras(UnitDebuff) }
    for _, section in ipairs(SECTIONS) do
        Yield()
        w.target = nil
        local ok, err = Call(section[2], w)
        w.target = nil
        if not ok then
            w:Line("ERROR", "section", section[1], "text", err)
        end
    end
    w.at = GetTime()
    return w
end

local function Collect(part, ...)
    local w = NewWriter()
    w.full = true
    for i = 1, select("#", ...) do
        select(i, ...)(w)
    end
    return Writer.Texts(w.lines, function(tag) return STATIC_PART[tag] == part end), w.tipWait, w.missing
end

local diffBase = setmetatable({}, { __mode = "k" })
local ONE = byte("1")
local SNAP_END = "SNAPEND"

local function Lines(text)
    local list, n = {}, 0
    for line in gmatchLines(text) do
        n = n + 1
        list[n] = line
        if n % 64 == 0 then
            Yield()
        end
    end
    return list
end

local function GearStatic()
    local text = Collect("gear", WriteGear, WriteItemLinks)
    return text
end

local function ItemLinks()
    return Collect("gear", WriteItemLinks)
end

local function BookStatic()
    return Collect("book", WriteSkills, WriteTalentLink, WriteSpellbook)
end

local function Spec()
    local points = TabPoints()
    local talents, major, minor = {}, {}, {}
    for tab = 1, #points do
        TabTalents(tab, function(_, talentId, rank)
            if talentId then
                talents[#talents + 1] = talentId .. ":" .. rank
            end
        end)
    end
    EachGlyph(function(_, kind, spellId)
        local list = kind == "major" and major or minor
        list[#list + 1] = spellId
    end)
    return concat(points, "/"), concat(talents, ","), concat(major, ","), concat(minor, ",")
end

function Book.Each(visit)
    for tab = 1, GetNumSpellTabs() do
        local _, _, offset, count = GetSpellTabInfo(tab)
        for index = offset + 1, offset + count do
            Yield()
            local name, rank = GetSpellName(index, "spell")
            local link = GetSpellLink(index, "spell")
            local id = link and tonumber(match(link, "spell:(%d+)"))
            if name and id then
                visit(id, name, rank, tab, index)
            end
        end
    end
end

local function Resolve(bases, indexOf, highest)
    for _, base in ipairs(bases or {}) do
        local name = GetSpellInfo(base)
        local id = name and highest[name]
        if id then
            return id, indexOf[id]
        end
    end
end

function Book.Build()
    local names, indexOf, highest = {}, {}, {}
    Book.Each(function(id, name, rank, _, index)
        local ranks = names[name]
        if not ranks then
            ranks = {}
            names[name] = ranks
        end
        ranks[rank or ""] = id
        indexOf[id] = index
        highest[name] = id
    end)
    local _, class = UnitClass("player")
    local refs = D.CLASS[class] or {}
    local gcd, gcdIndex = Resolve(refs.gcd, indexOf, highest)
    local melee, meleeIndex = Resolve(refs.melee, indexOf, highest)
    local spells = {}
    for _, id in pairs(highest) do
        spells[#spells + 1] = id
    end
    table.sort(spells)
    return {
        names = names,
        index = indexOf,
        highest = highest,
        spells = spells,
        gcd = gcd,
        gcdIndex = gcdIndex,
        melee = melee,
        meleeIndex = meleeIndex,
    }
end

local CACHE_FRESH = 60

local snap = {}
local dynDirty, bookDirty = true, true
local gen, staticGen = 0, 0
local book
local onChange
local part = {
    texts = {},
    version = {},
    dirty = { talents = true, items = true, gear = true, book = true },
    missing = {},
    order = { "talents", "items", "gear", "book" },
}
local specSeen = {}

local SHEET_UNIT = {
    "UNIT_AURA", "UNIT_STATS", "UNIT_ATTACK_POWER", "UNIT_RANGED_ATTACK_POWER", "UNIT_ATTACK_SPEED", "UNIT_RANGEDDAMAGE",
    "UNIT_MAXMANA",
}
local SHEET_PLAYER = { COMBAT_RATING_UPDATE = true, PLAYER_DAMAGE_DONE_MODS = true }

local function Held(fn)
    return Cache.Held ~= nil and Cache.Held() and Cache.Defer(fn)
end

function Cache.Changed(why, at)
    at = at or GetTime()
    if Cache.Held ~= nil and Cache.Held() then
        Cache.Defer(function() Cache.Changed(why, at) end)
        return
    end
    changedAt = at
    changedWhy = why or changedWhy
    dynDirty = true
    gen = gen + 1
    if onChange then
        onChange()
    end
    if Cache.Retake then
        Cache.Retake(why)
    end
end

function Cache.OnChange(fn)
    onChange = fn
end

local sheet = CreateFrame("Frame")
local sheetOn = false

local function SheetListen(on)
    if on == sheetOn then return end
    sheetOn = on
    for _, event in ipairs(SHEET_UNIT) do
        if on then
            ns.RegisterUnit(sheet, event, "player")
        else
            sheet:UnregisterEvent(event)
        end
    end
    for event in pairs(SHEET_PLAYER) do
        if on then
            sheet:RegisterEvent(event)
        else
            sheet:UnregisterEvent(event)
        end
    end
end

ns.OnEvent(sheet, function(_, event, unit)
    if event == "PLAYER_REGEN_DISABLED" then
        SheetListen(false)
    elseif event == "PLAYER_REGEN_ENABLED" or event == "PLAYER_ENTERING_WORLD" then
        SheetListen(not ns.InCombat())
        if not ns.Recorder.Active() then
            Cache.Changed()
        end
    elseif unit == "player" or SHEET_PLAYER[event] then
        Cache.Changed()
    end
end)
sheet:RegisterEvent("PLAYER_ENTERING_WORLD")
sheet:RegisterEvent("PLAYER_REGEN_DISABLED")
sheet:RegisterEvent("PLAYER_REGEN_ENABLED")

local function AuraSignature()
    local ids = {}
    for _, filter in ipairs({ "HELPFUL", "HARMFUL" }) do
        for i = 1, D.AURA_SCAN do
            local name, _, _, count, _, _, _, _, _, _, spellId = UnitAura("player", i, filter)
            if not name then break end
            ids[#ids + 1] = tostring(spellId or 0) .. "x" .. tostring(count or 0)
        end
        ids[#ids + 1] = "|"
    end
    return concat(ids, ",")
end

function part.Build(name)
    local w = NewWriter()
    if name == "talents" then
        WriteTalents(w)
        return { Writer.Texts(w.talents) }
    elseif name == "items" then
        WriteItems(w)
        return { Writer.Texts(w.items), nil, w.missing }
    elseif name == "gear" then
        return { Collect("gear", WriteGear, WriteItemLinks) }
    end
    return { Collect("book", WriteSkills, WriteTalentLink, WriteSpellbook) }
end

function part.Get(name)
    while part.dirty[name] do
        local g = gen
        local ok, built = Call(part.Build, name)
        local text, wait
        if ok then
            text, wait = built[1], built[2]
            part.missing[name] = built[3] and true or nil
        else
            text = Writer.Text({ v = true, n = 4, "ERROR", "section", name, "text", built })
        end
        if g >= (part.version[name] or -1) then
            part.texts[name], part.version[name] = text, g
            if gen == g then
                part.dirty[name] = wait or false
                break
            end
        end
    end
    return part.texts[name]
end

local function Refresh()
    Cache.Book()
    for _, name in ipairs(part.order) do
        part.Get(name)
    end
    part.job = nil
end

local function SpecKey()
    local groups, active = TalentGroups()
    local key = { active, GetUnspentTalentPoints(false, false, NATIVE) or 0, concat(TabPoints(), "/") }
    if C_Talent and C_Talent.GetTalentGroupPointSpent then
        for group = 1, groups do
            local a, b, c = C_Talent.GetTalentGroupPointSpent(group)
            key[#key + 1] = tostring(a) .. "/" .. tostring(b) .. "/" .. tostring(c)
        end
    end
    return concat(key, ":")
end

function Snapshot.SpecMoved(owner)
    local key = SpecKey()
    if specSeen[owner] == key then return false end
    specSeen[owner] = key
    return true
end

function Cache.Warm()
    Refresh()
    local key = SpecKey()
    specSeen.session, specSeen.clean = key, key
end

function part.Schedule()
    if not part.job then
        part.job = ns.Jobs.Add("parts", Refresh)
    end
end

function Cache.MarkAll()
    if Held(Cache.MarkAll) then return end
    dynDirty, bookDirty = true, true
    for name in pairs(part.dirty) do
        part.dirty[name] = true
    end
    gen, staticGen = gen + 1, staticGen + 1
    part.Schedule()
end

function Cache.MarkDynamic()
    if Held(Cache.MarkDynamic) then return end
    dynDirty = true
    gen = gen + 1
end

function Cache.MarkGear()
    if Held(Cache.MarkGear) then return end
    part.dirty.items, part.dirty.gear = true, true
    gen, staticGen = gen + 1, staticGen + 1
    part.Schedule()
end

function Cache.ItemInfo()
    if part.dirty.items or part.dirty.gear or part.missing.items or part.missing.gear then
        Cache.MarkGear()
    end
end

function Cache.MarkBook()
    if Held(Cache.MarkBook) then return end
    bookDirty = true
    gen = gen + 1
    part.Schedule()
end

Cache.Refresh = part.Schedule

function Cache.StaticDirty()
    return staticGen ~= snap.staticGen
end

function Cache.Book()
    if bookDirty or not book then
        local g = gen
        book = Book.Build()
        ns.Recorder.SetBook(book)
        if gen == g then
            bookDirty = false
        end
    end
    return book
end

function Cache.LastBook()
    return book
end

local function Old()
    return not snap.at or GetTime() - snap.at >= CACHE_FRESH
end

function Cache.Stale()
    return staticGen ~= snap.staticGen or dynDirty or Old()
end

function Cache.State()
    local stale = staticGen ~= snap.staticGen or Old()
    return stale, not stale and dynDirty
end

local function Shot(sig)
    local g = gen
    local texts = {}
    for name, text in pairs(part.texts) do
        if not part.dirty[name] then
            texts[name] = text
        end
    end
    local w = Capture()
    return { w = w, at = w.at, links = w.links, sig = sig, staticGen = staticGen, texts = texts }, g
end

function Cache.Take(calm)
    if ns.InCombat() and not calm then return snap.at and snap or nil end
    local sig = AuraSignature()
    if sig ~= snap.sig then
        dynDirty = true
    end
    if not Cache.Stale() then return snap end
    local shot, g = Shot(sig)
    snap = shot
    if gen == g then
        dynDirty = false
    end
    return snap
end

function Cache.Copy()
    return snap.at and snap or nil
end

local function ShotLines(shot)
    local lines = shot.lines
    if not lines then
        lines = Writer.Render(shot.w.lines)
        shot.lines, shot.w = lines, nil
    end
    return lines
end

function Cache.Render(shot)
    if shot then
        ShotLines(shot)
    end
end

local function Resolve(shot, guid, withStatic)
    local texts = {}
    for _, name in ipairs(part.order) do
        if withStatic or name == "talents" or name == "items" then
            texts[name] = shot.texts[name] or part.Get(name)
        end
    end
    local list = ShotLines(shot)
    local out = {}
    for i = 1, #list do
        local line = list[i]
        if line == "\001talents" then
            out[i] = "STATIC;id=" .. Store.Static(guid .. ":talents", texts.talents or "")
        elseif line == "\001items" then
            out[i] = "STATIC;id=" .. Store.Static(guid .. ":items", texts.items or "")
        else
            out[i] = line
        end
    end
    if withStatic then
        if texts.gear and texts.gear ~= "" then
            out[#out + 1] = "STATIC;id=" .. Store.Static(guid .. ":gear", texts.gear)
        end
        if texts.book and texts.book ~= "" then
            out[#out + 1] = "STATIC;id=" .. Store.Static(guid .. ":book", texts.book)
        end
    end
    return out
end

local function BaseOf(session)
    local base = diffBase[session]
    if base then return base end
    local first = session.chunks and session.chunks[1]
    if type(first) ~= "string" or sub(first, 1, 9) ~= "SNAPSHOT;" then return nil end
    local lines = Lines(first)
    if lines[#lines] ~= SNAP_END then return nil end
    base = {}
    for i = 2, #lines - 1 do
        base[#base + 1] = lines[i]
    end
    diffBase[session] = base
    return base
end

local function Diff(base, lines)
    local n, m = #base, #lines
    local head = 0
    while head < n and head < m and base[head + 1] == lines[head + 1] do
        head = head + 1
        if head % 128 == 0 then
            Yield()
        end
    end
    local tail = 0
    while tail < n - head and tail < m - head and base[n - tail] == lines[m - tail] do
        tail = tail + 1
        if tail % 128 == 0 then
            Yield()
        end
    end
    local ops = {}
    local function Keep(count)
        if count > 0 then
            ops[#ops + 1] = "=" .. ns.Hex(count)
        end
    end
    local function Skip(count)
        if count > 0 then
            ops[#ops + 1] = "-" .. ns.Hex(count)
        end
    end
    Keep(head)
    local a, b = n - head - tail, m - head - tail
    if a * b > 250000 then
        Skip(a)
        for j = 1, b do
            ops[#ops + 1] = lines[head + j]
        end
    elseif a > 0 or b > 0 then
        local cur, nxt, mark, rows = {}, {}, {}, {}
        for i = a, 0, -1 do
            Yield()
            for j = b, 0, -1 do
                local v
                if i == a or j == b then
                    v = 0
                elseif base[head + i + 1] == lines[head + j + 1] then
                    v = nxt[j + 1] + 1
                    mark[j + 1] = "="
                else
                    local x, y = nxt[j], cur[j + 1]
                    if y >= x then
                        v = y
                        mark[j + 1] = "1"
                    else
                        v = x
                        mark[j + 1] = "0"
                    end
                end
                cur[j] = v
            end
            if i < a then
                rows[i] = concat(mark, "", 1, b)
            end
            cur, nxt = nxt, cur
        end
        local i, j = 0, 0
        local keep, skip = 0, 0
        while i < a or j < b do
            if i < a and j < b and base[head + i + 1] == lines[head + j + 1] then
                Skip(skip)
                skip = 0
                keep = keep + 1
                i, j = i + 1, j + 1
            elseif j < b and (i == a or byte(rows[i], j + 1) == ONE) then
                Keep(keep)
                keep = 0
                Skip(skip)
                skip = 0
                ops[#ops + 1] = lines[head + j + 1]
                j = j + 1
            else
                Keep(keep)
                keep = 0
                skip = skip + 1
                i = i + 1
            end
        end
        Keep(keep)
        Skip(skip)
    end
    Keep(tail)
    return ops
end

local function Block(head, lines, base)
    local out
    if base then
        out = { head .. ";diff=1" }
        for _, op in ipairs(Diff(base, lines)) do
            out[#out + 1] = op
        end
    else
        out = { head }
        for _, line in ipairs(lines) do
            out[#out + 1] = line
        end
    end
    out[#out + 1] = SNAP_END
    return concat(out, "\n")
end

function Cache.Write(shot, guid, slot)
    local lines = Resolve(shot, guid, true)
    local head = table.remove(lines, 1)
    local cur = Store.Current()
    if cur then
        diffBase[cur] = lines
    end
    Store.Fill(slot, Block(head, lines))
end

local function AuraIds(lines)
    local ids = {}
    for _, line in ipairs(lines) do
        local id = match(line, "^BUFF;.-;spellId=(%d+)") or match(line, "^DEBUFF;.-;spellId=(%d+)")
        if id then
            ids[id] = true
        end
    end
    return ids
end

local function AuraDelta(old, new)
    local before, after = AuraIds(old), AuraIds(new)
    local add, del = {}, {}
    for id in pairs(after) do
        if not before[id] then add[#add + 1] = id end
    end
    for id in pairs(before) do
        if not after[id] then del[#del + 1] = id end
    end
    table.sort(add)
    table.sort(del)
    return KV("AURAD", "add", #add > 0 and concat(add, ",") or nil, "del", #del > 0 and concat(del, ",") or nil)
end

local post
local RETAKE_QUIET = 1.75
local RETAKE_WINDOW = 15

local function AfterText(closed, extra, appendix)
    local rebuilt = staticGen ~= snap.staticGen
    local sig = AuraSignature()
    local shot, g = Shot(sig)
    if not extra then
        snap = shot
        if gen == g then
            dynDirty = false
        end
    end
    local lines = Resolve(shot, closed.player or UnitGUID("player"), rebuilt)
    local head = table.remove(lines, 1) .. (extra or "")
    if appendix then
        lines[#lines + 1] = appendix(lines)
    end
    return Block(head, lines, BaseOf(closed)), lines
end

local retakeTimer
local function RetakeNow()
    if Held(RetakeNow) then return end
    if post then
        ns.Jobs.Finish(post.job)
    end
    if not post or ns.InCombat() or ns.Recorder.Active() then return end
    if GetTime() - post.at > RETAKE_WINDOW then
        post = nil
        return
    end
    if GetTime() - changedAt < RETAKE_QUIET then
        retakeTimer.Start(RETAKE_QUIET - (GetTime() - changedAt) + 0.01)
        return
    end
    local old = post.lines
    post.retakes = post.retakes + 1
    local why = post.why or "change"
    local text, lines = AfterText(post.session, ";retakes=" .. post.retakes .. ";why=" .. why, function(new)
        return AuraDelta(old, new)
    end)
    if Store.ReplaceChunk(post.session, post.index, text) then
        post.lines = lines
        post.why = nil
    else
        post = nil
    end
end
retakeTimer = ns.NewTimer(function()
    ns.Jobs.Add("retake", function()
        local ok, err = ns.Jobs.Call(RetakeNow)
        if not ok then
            ns.Recorder.Fail("retake", err)
        end
    end)
end)

function Cache.Retake(why)
    if not post or ns.Recorder.Active() then return end
    if GetTime() - post.at > RETAKE_WINDOW then
        post = nil
        return
    end
    post.why = post.why or why or "change"
    retakeTimer.Start(RETAKE_QUIET)
end

function Cache.After(closed)
    local rebuilt = staticGen ~= snap.staticGen
    local shot, g = Shot(AuraSignature())
    snap = shot
    if gen == g then
        dynDirty = false
    end
    Store.Append(closed, "")
    local entry = { session = closed, index = Store.ChunkCount(closed), at = GetTime(), retakes = 0 }
    post = entry
    entry.job = ns.Jobs.Add("post", function()
        local ok, err = Call(function()
            local lines = Resolve(shot, closed.player or UnitGUID("player"), rebuilt)
            local head = table.remove(lines, 1)
            local text = Block(head, lines, BaseOf(closed))
            if Store.Holds(closed) then
                Store.ReplaceChunk(closed, entry.index, text)
            end
            entry.lines = lines
        end)
        if not ok then
            ns.Recorder.Fail("post", err)
        end
    end)
end

function Cache.Posted()
    if post then
        ns.Jobs.Finish(post.job)
    end
end

local inStreamTimer
local inStreamWhy

local function InStreamTake(why, cur, t)
    local shot = Shot()
    if not ns.Recorder.Active() or Store.Current() ~= cur then return end
    local lines = Resolve(shot, cur.player or UnitGUID("player"), false)
    local head = table.remove(lines, 1) .. ";t=" .. t .. ";why=" .. (why or "")
    local text = Block(head, lines, BaseOf(cur))
    if ns.Recorder.Active() and Store.Current() == cur then
        ns.Stream.RawLine(text)
    end
end

inStreamTimer = ns.NewTimer(function()
    local why = inStreamWhy
    inStreamWhy = nil
    if not ns.Recorder.Active() then return end
    local cur = Store.Current()
    if not cur then return end
    local t = ns.Recorder.Now()
    ns.Jobs.Add("snap", function()
        local ok, err = ns.Jobs.Call(InStreamTake, why, cur, t)
        if not ok then
            ns.Recorder.Fail("snap", err)
        end
    end, true)
end)

function Cache.InStream(why)
    inStreamWhy = why
    inStreamTimer.Start(2)
end


local MOD_SPELL = 382349

local function ModifierText(index, filter)
    local lines = {}
    local count, left = ns.ScanTooltip("SetUnitAura", "player", index, filter)
    for i = 1, count do
        local text = left[i]
        if text and text ~= "" then
            lines[#lines + 1] = text
        end
    end
    return lines
end

local function ModifierValue(lines)
    for i = 2, #lines do
        local number = match(lines[i], "(%-?%d+[%.,]?%d*)%s*%%")
        if number then
            return tonumber((gsub(number, ",", ".")))
        end
    end
end

function Modifier.Read()
    local found = {}
    for _, filter in ipairs({ "HELPFUL", "HARMFUL" }) do
        for i = 1, D.AURA_SCAN do
            local name, _, _, _, _, _, _, _, _, _, spellId = UnitAura("player", i, filter)
            if not name then break end
            if spellId == MOD_SPELL or find(name, "Модификатор", 1, true) == 1 then
                local lines = ModifierText(i, filter)
                local mod = { spellId = spellId, value = ModifierValue(lines), text = concat(lines, " / ") }
                if spellId == MOD_SPELL then
                    tinsert(found, 1, mod)
                else
                    found[#found + 1] = mod
                end
            end
        end
    end
    return found
end

function Modifier.Key(found)
    local parts = {}
    for _, mod in ipairs(found) do
        parts[#parts + 1] = tostring(mod.spellId) .. ":" .. tostring(mod.value) .. ":" .. mod.text
    end
    return concat(parts, "|")
end

local function CountT4()
    local count = 0
    for slot = 1, 19 do
        if D.T4[ns.ItemId(slot)] then
            count = count + 1
        end
    end
    return count
end

local function ModifierLine(where, mod, dtMs)
    return ns.Line("MOD", "spellId", mod and mod.spellId or MOD_SPELL, "present", mod and 1 or 0,
        "value", mod and mod.value, "text", mod and mod.text, "where", where, "t4", CountT4(),
        "time", ns.Stamp(), "gt", format("%.3f", GetTime()), "dtMs", dtMs)
end

function Modifier.Lines(where, found, out, dtMs)
    if #found == 0 then
        out[#out + 1] = ModifierLine(where, nil, dtMs)
    end
    for _, mod in ipairs(found) do
        out[#out + 1] = ModifierLine(where, mod, dtMs)
    end
end

function Modifier.Snapshot(where, out)
    local found = Modifier.Read()
    local key = Modifier.Key(found)
    if where == "arm" and Modifier.last and Modifier.last ~= key then
        where = "change"
    end
    Modifier.Lines(where, found, out)
    local parsed = 0
    for _, mod in ipairs(found) do
        if mod.value then
            parsed = 1
        end
    end
    out[#out + 1] = ns.ProbeLine("mod.parsed", parsed)
    return key
end

local NumberText, InCombat = ns.NumberText, ns.InCombat
local select, tostring, tonumber, max, gmatch, byte = select, tostring, tonumber, math.max, string.gmatch, string.byte
local GetTime, UnitAura, UnitOnTaxi = GetTime, UnitAura, UnitOnTaxi
local ENCHANT_TIME = ns.ENCHANT_TIME

local QUIET = 2
local SETTLE = 15
local DEAD_QUIET = 2
local DEAD_CAP = 15
local DEAD_RETRY = 2
local NEXT_FRAME = 0.01
local MAIN, OFF = D.WEAPON_SLOTS[1], D.WEAPON_SLOTS[2]
local CLOSE = byte(")")
local BUSY = { rec = true, armed = true }
local TALENT_EVENT = {
    PLAYER_TALENT_UPDATE_EX = "ex", PLAYER_TALENT_ACTIVE_GROUP_CHANGED = "group", PLAYER_TALENT_UPDATE = "talent",
    CHARACTER_POINTS_CHANGED = "points",
}
local TALENT_KEYS = { "ex", "group", "talent", "points" }

local frame = CreateFrame("Frame")
local timer
local holdUntil, dueAt, firstAt = 0, 0, 0
local deferred = false
local bookStale = true
local listening = false
local lastWait, enchantHeld, enchantGone
local talentSeen = { ex = 0, group = 0, talent = 0, points = 0 }

local function Join(...)
    local parts, last = {}, 0
    for i = 1, select("#", ...) do
        local value = select(i, ...)
        parts[i] = value and NumberText(value) or ""
        if parts[i] ~= "" then
            last = i
        end
    end
    if last == 0 then return nil end
    return concat(parts, ",", 1, last)
end

local function List(items)
    if #items == 0 then return nil end
    return concat(items, ",")
end

local function Text(value)
    if value == "" then return nil end
    return value
end

local function Schools(read)
    local first = read(2)
    local values, same = { first }, true
    for school = 3, 7 do
        local value = read(school)
        values[#values + 1] = value
        if value ~= first then
            same = false
        end
    end
    if same then return NumberText(first) end
    return Join(unpack(values))
end

local function ScanAuras(filter, out)
    for i = 1, D.AURA_SCAN do
        local name, rank, _, count, _, duration, _, caster, _, _, spellId = UnitAura("player", i, filter)
        if not name then return true end
        if (caster and caster ~= "player") or (duration and duration > 0 and not D.Neutral(spellId)) then
            return false, "aura:" .. tostring(spellId or 0) .. ":" .. (caster or "-") .. ":" .. NumberText(duration or 0)
        end
        out[#out + 1] = { spellId = spellId or 0, rank = rank, count = count or 0, caster = caster }
    end
    return true
end

local function EnchantBlocks(slot)
    local count, texts = ns.ScanLines("SetInventoryItem", "player", slot)
    local seen = false
    for i = 1, count do
        local text = texts[i]
        if text and byte(text, -1) == CLOSE then
            for p = 1, #ENCHANT_TIME do
                local name = match(text, ENCHANT_TIME[p])
                if name then
                    if not D.NeutralEnchant(name) then return name end
                    seen = true
                    break
                end
            end
        end
    end
    if not seen then return "-" end
end

local function EnchantWait()
    local main, mainMs, _, off, offMs = GetWeaponEnchantInfo()
    local name = main and EnchantBlocks(MAIN)
    if name then
        enchantHeld = MAIN
        return "enchant:" .. MAIN .. ":" .. name, (mainMs or 0) / 1000
    end
    name = off and EnchantBlocks(OFF)
    if name then
        enchantHeld = OFF
        return "enchant:" .. OFF .. ":" .. name, (offMs or 0) / 1000
    end
    if enchantHeld then
        enchantHeld, enchantGone = false, "later"
    end
end

local function Refusal(scan)
    if Store.Full() then return "full" end
    if UnitIsDeadOrGhost("player") then return "dead" end
    if UnitOnTaxi("player") then return "flight" end
    local clean, aura = ScanAuras("HELPFUL", scan)
    if clean then
        clean, aura = ScanAuras("HARMFUL", scan)
    end
    if aura then return aura end
    return EnchantWait()
end

local function Known(scan, list)
    for _, aura in ipairs(scan) do
        local info = list[aura.spellId]
        if info then return info, aura.spellId end
    end
end

local function AuraTokens(scan, zodiac)
    local mine, none, other = {}, {}, {}
    for _, aura in ipairs(scan) do
        local token = tostring(aura.spellId)
        if aura.count ~= 0 then
            token = token .. "x" .. aura.count
        end
        if zodiac and aura.rank == zodiac then
            token = token .. "z"
        end
        local list = not aura.caster and none or aura.caster == "player" and mine or other
        list[#list + 1] = token
    end
    return List(mine), List(none), List(other)
end

local function Boosts()
    local info = C_PlayerInfo
    if not info then return nil end
    local count = info.GetNumBonusStats() or 0
    if count <= 0 then return nil end
    local parts = {}
    for i = 1, count do
        local _, points = info.GetBonusStatInfo(i)
        if points and points ~= 0 then
            parts[#parts + 1] = i .. ":" .. NumberText(points)
        end
    end
    return List(parts) or "0"
end

local function ModifierValues()
    local values = {}
    for _, mod in ipairs(Modifier.Read()) do
        values[#values + 1] = mod.value and NumberText(mod.value) or ""
    end
    return List(values)
end

local function Form()
    local form = GetShapeshiftForm()
    if form == 0 then return nil end
    return (select(2, GetShapeshiftFormInfo(form)))
end

local function Ammo()
    local id = ns.ItemId(0)
    if not id then return nil end
    return Join(id, AmmoDps())
end

local function Ratings()
    local ratings, bonuses = {}, {}
    for id = 1, #D.RATING_KEY do
        local value = GetCombatRating(id)
        if value ~= 0 then
            ratings[#ratings + 1] = id .. ":" .. NumberText(value)
        end
    end
    for _, id in ipairs(D.RATING_PCT) do
        local value = GetCombatRatingBonus(id)
        if value ~= 0 then
            bonuses[#bonuses + 1] = id .. ":" .. NumberText(value)
        end
    end
    return List(ratings), List(bonuses)
end

local function Put(out, key, value)
    if value ~= nil then
        out[#out + 1] = key
        out[#out + 1] = value
    end
end

local function SpecRef(guid)
    local points, talents, major, minor = Spec()
    return Store.Static(guid .. ":spec", KV("SPEC", "points", points, "talents", Text(talents), "major", Text(major),
        "minor", Text(minor)))
end

local function Body(scan, guid, dead)
    local category, categorySpell = Known(scan, D.CATEGORY)
    local vip, vipSpell = Known(scan, D.VIP_LEVEL)
    local zodiac, zodiacSpell = Known(scan, D.ZODIAC)
    local mine, none, other = AuraTokens(scan, zodiac)
    local ratings, bonuses = Ratings()
    local mana = UnitPowerMax("player", 0)
    local out = {}
    Put(out, "lv", UnitLevel("player"))
    if not dead then
        Put(out, "s", SpecRef(guid))
    end
    Put(out, "cat", category and Join(category.rank, category.plus, categorySpell))
    Put(out, "vip", vip and Join(vip, vipSpell))
    Put(out, "zod", zodiac and (zodiacSpell .. "," .. zodiac))
    Put(out, "ups", Boosts())
    if not dead then
        Put(out, "mod", ModifierValues())
    end
    Put(out, "form", Form())
    Put(out, "pa", mine)
    Put(out, "na", none)
    Put(out, "oa", other)
    if not dead then
        Put(out, "ammo", Ammo())
    end
    for stat, key in ipairs(D.STAT_KEY) do
        Put(out, key, Join(UnitStat("player", stat)))
    end
    Put(out, "hp", UnitHealthMax("player"))
    if not dead then
        Put(out, "hpcur", UnitHealth("player"))
    end
    Put(out, "mp", mana > 0 and mana or nil)
    Put(out, "arm", Join(UnitArmor("player")))
    Put(out, "def", Join(UnitDefense("player")))
    Put(out, "dodge", GetDodgeChance())
    Put(out, "parry", GetParryChance())
    Put(out, "block", GetBlockChance())
    Put(out, "bv", GetShieldBlock())
    Put(out, "ap", Join(UnitAttackPower("player")))
    Put(out, "rap", Join(UnitRangedAttackPower("player")))
    Put(out, "mcr", GetCritChance())
    Put(out, "rcr", GetRangedCritChance())
    Put(out, "ex", Join(GetExpertise()))
    Put(out, "ms", Join(UnitAttackSpeed("player")))
    Put(out, "md", Join(UnitDamage("player")))
    Put(out, "rd", Join(UnitRangedDamage("player")))
    Put(out, "sp", Schools(GetSpellBonusDamage))
    Put(out, "cr", Schools(GetSpellCritChance))
    Put(out, "heal", GetSpellBonusHealing())
    Put(out, "pen", GetSpellPenetration())
    Put(out, "arp", GetArmorPenetration())
    Put(out, "mreg", Join(GetManaRegen()))
    Put(out, "r", ratings)
    Put(out, "rb", bonuses)
    for school = 1, 6 do
        local base, total, pos, neg = UnitResistance("player", school)
        if base ~= 0 or total ~= 0 or pos ~= 0 or neg ~= 0 then
            Put(out, "res" .. school, Join(base, total, pos, neg))
        end
    end
    Put(out, "place", (select(2, GetInstanceInfo())))
    local durability = {}
    for slot = 1, 19 do
        local cur, most = GetInventoryItemDurability(slot)
        if cur and most then
            durability[#durability + 1] = slot .. ":" .. cur .. ":" .. most
        end
    end
    Put(out, "dur", List(durability))
    return KV("", unpack(out))
end

local function Settled(text)
    text = gsub(text, ";hpcur=[^;]*", "")
    text = gsub(text, ";place=[^;]*", "")
    text = gsub(text, ";dur=[^;]*", "")

    return (gsub(text, ";([pn]a=)([^;]*)", function(field, list)
        local kept = {}
        for token in gmatch(list, "[^,]+") do
            if not D.Neutral(tonumber(match(token, "^%d+"))) then
                kept[#kept + 1] = token
            end
        end
        if #kept == 0 then return "" end
        return ";" .. field .. concat(kept, ",")
    end))
end

local function Ends(text, tail)
    if #text < #tail or text:sub(-#tail) ~= tail then return false end
    return #text == #tail or text:sub(-#tail - 1, -#tail - 1) == "\n"
end

local function GearRef(guid)
    local links = ItemLinks()
    if links == "" then return nil end
    local key = guid .. ":gear"
    local id, text = Store.LastStatic(key)
    if id and Ends(text, links) then return id end
    return Store.Static(key, GearStatic())
end

local function BookRef(guid)
    local key = guid .. ":book"
    local id = Store.LastStatic(key)
    if id and not bookStale then return id end
    local text = BookStatic()
    bookStale = false
    if text == "" then return nil end
    return Store.Static(key, text)
end

local function Player()
    local _, raceToken, raceId = UnitRace("player")
    local _, _, classId = UnitClass("player")
    return { name = UnitName("player"), class = classId, race = raceToken, raceId = raceId }
end

local function Busy()
    return ns.Recorder.Active() or BUSY[ns.Session.State()] or ns.Session.Pending()
end

local function Take()
    if InCombat() then return end
    firstAt = 0
    if Busy() then
        deferred = true
        return
    end
    local g0 = gen
    local scan = {}
    local wait, left = Refusal(scan)
    if wait then
        lastWait = wait
        if left and left > 0 then
            timer.Start(left + QUIET)
        end
        return
    end
    ns.Jobs.Fresh()
    if gen ~= g0 or InCombat() then return end
    if Busy() then
        deferred = true
        return
    end
    local guid = UnitGUID("player")
    local body = Body(scan, guid)
    local last = Store.LastClean()
    local at = last and find(last, ";lv=", 1, true)
    if at and Settled(last:sub(at)) == Settled(body) then return end
    local gear = GearRef(guid)
    local book = BookRef(guid)
    if gen ~= g0 then return end
    local head = KV("CLEAN", "at", time(), "g", gear, "b", book)
    Store.AddClean(head .. body, Player())
    ns.Button.Refresh()
    ns.Panel.Refresh()
end

local function Run(where, fn, ...)
    local ok, err = pcall(fn, ...)
    if ok then return end
    Store.AddError(KV("ERROR", "time", ns.Stamp(), "where", where, "text", tostring(err)))
    ns.SayError()
end

local cleaning

local function CleanJob()
    if cleaning then return end
    cleaning = ns.Jobs.Add("clean", function()
        cleaning = nil
        local ok, err = ns.Jobs.Call(Take)
        if not ok then
            Store.AddError(KV("ERROR", "time", ns.Stamp(), "where", "clean", "text", tostring(err)))
            ns.SayError()
        end
    end)
end

timer = ns.NewTimer(CleanJob)

local Jobs = ns.Jobs
local deadAt, deadTaken, deadTries, deadGen = nil, false, 0, 0
local deadTimer

local function ScanFilter(scan, filter)
    for i = 1, D.AURA_SCAN do
        local name, rank, _, count, _, _, _, caster, _, _, spellId = UnitAura("player", i, filter)
        if not name then return end
        scan[#scan + 1] = { spellId = spellId or 0, rank = rank, count = count or 0, caster = caster }
    end
end

local function DeadGone(gen)
    return gen ~= deadGen or not ns.Recorder.Active() or not UnitIsDeadOrGhost("player")
end

local DeadWait

local function DeadTake(gen, from)
    local t = ns.Recorder.Now()
    local calm = changedAt > 0 and ns.MsSince(changedAt) or nil
    local scan = {}
    ScanFilter(scan, "HELPFUL")
    for step = 1, 2 do
        Jobs.Yield()
        if DeadGone(gen) then return end
        if changedAt ~= from and deadTries < DEAD_RETRY then
            deadTries = deadTries + 1
            return DeadWait(gen)
        end
        if step == 1 then
            ScanFilter(scan, "HARMFUL")
        end
    end
    local body = Body(scan, UnitGUID("player"), true)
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
    local wait = min(DEAD_QUIET - (now - changedAt), deadAt + DEAD_CAP - now)
    if wait > NEXT_FRAME then
        deadTimer.Start(wait)
        return
    end
    local from = changedAt
    Jobs.Add("dead", function()
        DeadTake(gen, from)
    end, true)
end

deadTimer = ns.NewTimer(function()
    Run("dead", DeadWait, deadGen)
end)

local function Touch(wait)
    if InCombat() then return end
    local now = GetTime()
    if wait > QUIET then
        holdUntil = max(holdUntil, now + wait)
    end
    if firstAt == 0 or firstAt + SETTLE < now then
        firstAt = now
    end
    dueAt = max(min(now + QUIET, firstAt + SETTLE), holdUntil)
    if Busy() then
        deferred = true
        return
    end
    deferred = false
    timer.Start(dueAt - now)
end

local UNIT_TRIGGERS = { "UNIT_AURA", "UNIT_STATS", "UNIT_INVENTORY_CHANGED" }
local TRIGGERS = {
    "PLAYER_EQUIPMENT_CHANGED", "CHARACTER_POINTS_CHANGED", "PLAYER_TALENT_UPDATE", "GLYPH_ADDED", "GLYPH_REMOVED",
    "GLYPH_UPDATED", "PLAYER_LEVEL_UP", "UPDATE_SHAPESHIFT_FORM", "SPELLS_CHANGED", "SKILL_LINES_CHANGED",
    "PLAYER_CONTROL_GAINED",
}

local function Listen(on)
    if on == listening then return end
    listening = on
    for _, event in ipairs(UNIT_TRIGGERS) do
        if on then
            ns.RegisterUnit(frame, event, "player")
        else
            frame:UnregisterEvent(event)
        end
    end
    for _, event in ipairs(TRIGGERS) do
        if on then
            frame:RegisterEvent(event)
        else
            frame:UnregisterEvent(event)
        end
    end
end

function frame:PLAYER_ENTERING_WORLD()
    Listen(not InCombat())
    Touch(SETTLE)
end

function frame:PLAYER_REGEN_DISABLED()
    timer.Stop()
    firstAt = 0
    Listen(false)
end

function frame:PLAYER_REGEN_ENABLED()
    Listen(true)
    Touch(QUIET)
end

function frame:PLAYER_EQUIPMENT_CHANGED()
    Touch(SETTLE)
end

frame.CHARACTER_POINTS_CHANGED = frame.PLAYER_EQUIPMENT_CHANGED
frame.PLAYER_TALENT_UPDATE = frame.PLAYER_EQUIPMENT_CHANGED
function frame:PLAYER_TALENT_UPDATE_EX()
    if Snapshot.SpecMoved("clean") then
        Touch(SETTLE)
    end
end
frame.PLAYER_TALENT_ACTIVE_GROUP_CHANGED = frame.PLAYER_EQUIPMENT_CHANGED
frame.GLYPH_ADDED = frame.PLAYER_EQUIPMENT_CHANGED
frame.GLYPH_REMOVED = frame.PLAYER_EQUIPMENT_CHANGED
frame.GLYPH_UPDATED = frame.PLAYER_EQUIPMENT_CHANGED
frame.PLAYER_LEVEL_UP = frame.PLAYER_EQUIPMENT_CHANGED

function frame:UNIT_AURA(unit)
    if unit == "player" then
        Touch(QUIET)
    end
end

frame.UNIT_STATS = frame.UNIT_AURA

function frame:UNIT_INVENTORY_CHANGED(unit)
    if unit ~= "player" then return end
    if enchantHeld then
        local main, _, _, off = GetWeaponEnchantInfo()
        if not (enchantHeld == MAIN and main or enchantHeld == OFF and off) then
            enchantHeld, enchantGone = false, "inv"
        end
    end
    Touch(QUIET)
end

function frame:UPDATE_SHAPESHIFT_FORM()
    Touch(QUIET)
end

frame.PLAYER_CONTROL_GAINED = frame.UPDATE_SHAPESHIFT_FORM

function frame:SPELLS_CHANGED()
    bookStale = true
end

function frame:PLAYER_DEAD()
    if deadTaken or not ns.Recorder.Active() then return end
    deadTaken = true
    deadGen = deadGen + 1
    deadAt, deadTries = GetTime(), 0
    deadTimer.Start(DEAD_QUIET)
end

function frame:PLAYER_ALIVE()
    if UnitIsDeadOrGhost("player") then return end
    deadTaken, deadAt = false, nil
    deadGen = deadGen + 1
    deadTimer.Stop()
end

frame.PLAYER_UNGHOST = frame.PLAYER_ALIVE

frame.SKILL_LINES_CHANGED = frame.SPELLS_CHANGED

ns.OnEvent(frame, function(self, event, ...)
    local talent = TALENT_EVENT[event]
    if talent then
        talentSeen[talent] = talentSeen[talent] + 1
    end
    Run(event, self[event], self, ...)
end)

frame:RegisterEvent("PLAYER_ENTERING_WORLD")
frame:RegisterEvent("PLAYER_REGEN_DISABLED")
frame:RegisterEvent("PLAYER_REGEN_ENABLED")
frame:RegisterEvent("PLAYER_DEAD")
frame:RegisterEvent("PLAYER_ALIVE")
frame:RegisterEvent("PLAYER_UNGHOST")
if frame.RegisterCustomEvent then
    pcall(frame.RegisterCustomEvent, frame, "PLAYER_TALENT_UPDATE_EX")
    pcall(frame.RegisterCustomEvent, frame, "PLAYER_TALENT_ACTIVE_GROUP_CHANGED")
end

function CleanStats.StateChanged()
    if not Busy() then
        if deferred then
            Touch(QUIET)
        end
    elseif deferred or timer.running then
        timer.Stop()
        deferred = true
        dueAt = max(GetTime() + QUIET, holdUntil)
    end
end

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
end
