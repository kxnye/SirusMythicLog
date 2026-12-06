local _, ns = ...

local Pet = {}
ns.Pet = Pet

local D = ns.Data
local Stream, Recorder, ClassState, Target = ns.Stream, ns.Recorder, ns.ClassState, ns.Target
local Esc, Hex = ns.Esc, ns.Hex

local Row, Timed, Run, Now = Stream.Row, Stream.Timed, Recorder.Run, Recorder.Abs
local match, sub = string.match, string.sub
local tonumber = tonumber

local PET = ClassState.PET

local CAST_CODE = {
    UNIT_SPELLCAST_START = 1,
    UNIT_SPELLCAST_SUCCEEDED = 2,
    UNIT_SPELLCAST_INTERRUPTED = 3,
    UNIT_SPELLCAST_DELAYED = 4,
    UNIT_SPELLCAST_CHANNEL_START = 5,
    UNIT_SPELLCAST_CHANNEL_UPDATE = 6,
    UNIT_SPELLCAST_CHANNEL_STOP = 7,
    UNIT_SPELLCAST_FAILED = 8,
}
local CAST_WINDOW = { [1] = UnitCastingInfo, [4] = UnitCastingInfo, [5] = UnitChannelInfo, [6] = UnitChannelInfo }

local STAT_EVENTS = { "UNIT_STATS", "UNIT_ATTACK_POWER", "UNIT_ATTACK_SPEED", "UNIT_MAXHEALTH", "UNIT_RESISTANCES",
    "UNIT_LEVEL" }
local HAPPINESS = 4

local frame = CreateFrame("Frame")
local guid
local events = 0
local book = {}

local fields = {}

local function Field(name, read)
    fields[#fields + 1] = { name = name, read = read }
end

Field("hp", function()
    return UnitHealthMax("pet")
end)
Field("ap", function()
    local base, pos, neg = UnitAttackPower("pet")
    return base + pos + neg
end)
Field("ms", function()
    return (UnitAttackSpeed("pet"))
end)
Field("sp", function()
    return GetPetSpellBonusDamage and GetPetSpellBonusDamage()
end)
Field("arm", function()
    local _, effective = UnitArmor("pet")
    return effective
end)
for stat, name in ipairs(D.STAT_KEY) do
    Field(name, function()
        local _, effective = UnitStat("pet", stat)
        return effective
    end)
end
Field("hap", function()
    return (GetPetHappiness())
end)
Field("dmg", function()
    local _, damage = GetPetHappiness()
    return damage
end)
Field("dmin", function()
    return (UnitDamage("pet"))
end)
Field("dmax", function()
    local _, value = UnitDamage("pet")
    return value
end)
Field("dp", function()
    return (select(5, UnitDamage("pet")))
end)
Field("dn", function()
    return (select(6, UnitDamage("pet")))
end)
Field("dpct", function()
    return (select(7, UnitDamage("pet")))
end)

local stats = Recorder.Sparse("F", fields)

local RANK = "0123456789abcdefghijklmnopqrstuvwxyz"

local function BuildBook()
    book = {}
    for index = 1, HasPetSpells() or 0 do
        local name, rank = GetSpellName(index, "pet")
        local link = GetSpellLink(index, "pet")
        local id = link and tonumber(match(link, "spell:(%d+)"))
        if name and id then
            local ranks = book[name]
            if not ranks then
                ranks = {}
                book[name] = ranks
            end
            ranks[rank or ""] = id
        end
    end
end

local function PetSpell(name, rank)
    local ranks = name and book[name]
    return ranks and ranks[rank or ""]
end

local function TalentRow(t, petGuid, name, ranks)
    return Timed(t, "PT", ";" .. Stream.Unit(petGuid, name) .. ";" .. Esc(ranks))
end

local function WriteTalents(t)
    if not guid then return end
    local count = GetNumTalents(1, false, true) or 0
    if count <= 0 then return end
    local ranks = {}
    for index = 1, count do
        local _, _, _, _, rank = GetTalentInfo(1, index, false, true)
        rank = tonumber(rank) or 0
        ranks[index] = sub(RANK, rank + 1, rank + 1)
    end
    Row(TalentRow, t, guid, UnitName("pet"), table.concat(ranks))
end

local function Refresh(t)
    if not guid then return end
    ns.Units.ScanToken("pet", t)
    stats.Sample(t)
    ClassState.UnitPowers(t, PET, "pet")
    WriteTalents(t)
end

local function PetRow(t, petGuid, name, entry, family, level)
    if not petGuid then
        return Timed(t, "J", "")
    end
    return Timed(t, "J", ";" .. Stream.Unit(petGuid, name) .. ";" .. Hex(entry or 0) .. ";" .. Esc(family) .. ";" ..
        Hex(level or 0))
end

local function WritePet(t)
    local current = UnitGUID("pet")
    if current == guid then return end
    guid = current
    ClassState.Track(PET)
    stats.Reset()
    if current then
        BuildBook()
        Row(PetRow, t, current, UnitName("pet"), Target.Entry(current), UnitCreatureFamily("pet"), UnitLevel("pet"))
    else
        book = {}
        Row(PetRow, t)
    end
    Refresh(t)
end

local function OnPet()
    WritePet(Now())
end

local function OnCast(event, unit, name, rank, castID)
    local t = Now()
    local code = CAST_CODE[event]
    local window = CAST_WINDOW[code]
    local startMs, endMs
    if window then
        startMs, endMs = select(5, window("pet"))
    end
    local rest = ";" .. Hex(tonumber(castID) or 0)
    if startMs and endMs then
        rest = rest .. ";" .. Hex(startMs - t) .. ";" .. Hex(endMs - t)
    end
    Row(Recorder.CastLine, t, "PC", PetSpell(name, rank), name, rank, rest, ";" .. Hex(code))
end

local function OnStats()
    if guid then
        stats.Sample(Now())
    end
end

local function OnPower(event)
    local kind = D.POWER_EVENT[event]
    ClassState.Power(Now(), PET, D.POWER_CODE[kind], UnitPower("pet", kind), UnitPowerMax("pet", kind))
    if kind == HAPPINESS then
        OnStats()
    end
end

local HANDLERS = {}
for event in pairs(CAST_CODE) do
    HANDLERS[event] = OnCast
end
for event in pairs(D.POWER_EVENT) do
    HANDLERS[event] = OnPower
end
for _, event in ipairs(STAT_EVENTS) do
    HANDLERS[event] = OnStats
end

local WHERE = { UNIT_PET = "pet.UNIT_PET", PET_TALENT_UPDATE = "pet.PET_TALENT_UPDATE" }
for event in pairs(HANDLERS) do
    WHERE[event] = "pet." .. event
end

frame:SetScript("OnEvent", function(self, event, unit, ...)
    if event == "UNIT_PET" then
        if unit ~= "player" then return end
        events = events + 1
        Run(OnPet, WHERE[event])
        return
    end
    if event == "PET_TALENT_UPDATE" then
        events = events + 1
        Run(WriteTalents, WHERE[event], Now())
        return
    end
    if unit ~= "pet" then return end
    events = events + 1
    Run(HANDLERS[event], WHERE[event], event, unit, ...)
end)

local listening = false

function Pet.Begin(t)
    guid = nil
    events = 0
    WritePet(t)
    if listening then return end
    listening = true
    ns.RegisterUnit(frame, "UNIT_PET", "player")
    pcall(frame.RegisterEvent, frame, "PET_TALENT_UPDATE")
    for event in pairs(HANDLERS) do
        ns.RegisterUnit(frame, event, "pet")
    end
end

function Pet.Stop()
    listening = false
    frame:UnregisterAllEvents()
    return { events = events }
end
