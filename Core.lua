local _, ns = ...

ns.VERSION = "1.4.3"
ns.FORMAT = 7
ns.SCHEMA = 12
ns.loadStart = debugprofilestop()

local floor, format, gsub, match = math.floor, string.format, string.gsub, string.match
local concat = table.concat

local errorSaid = false

ns.FULL_TEXT = "Место переполнено, новые логи не будут записаны, отправьте файл и/или очистите список"

function ns.Print(text)
    pcall(DEFAULT_CHAT_FRAME.AddMessage, DEFAULT_CHAT_FRAME, "|cff66ccffSIRUS MYTHIC LOG|r " .. text)
end

function ns.SayError()
    if errorSaid then return end
    errorSaid = true
    ns.Print("ошибка, подробности в файле записи")
end

function ns.InCombat()
    return InCombatLockdown() or UnitAffectingCombat("player")
end

function ns.MsSince(at)
    return floor((GetTime() - at) * 1000 + 0.5)
end

function ns.RegisterUnit(frame, event, ...)
    if frame.RegisterUnitEvent then
        frame:RegisterUnitEvent(event, ...)
    else
        frame:RegisterEvent(event)
    end
end

function ns.ItemId(slot)
    local link = GetInventoryItemLink("player", slot)
    return link and tonumber(match(link, "item:(%d+)"))
end

local ESCAPE = { ["%"] = "%25", [";"] = "%3B", ["="] = "%3D", ["|"] = "%7C", ["\n"] = "%0A", ["\r"] = "%0D" }

local function Escape(value)
    if value == nil then return "" end
    return (gsub(tostring(value), "[%%;=|\r\n]", ESCAPE))
end

local HUGE = math.huge
local SAFE = 9007199254740991

local HEX_KEEP = 4096
local hexOf = {}

local function Hex(n)
    local text = hexOf[n]
    if text then return text end
    if n == floor(n) and n >= 0 and n < 2147483648 then
        text = format("%x", n)
        if n < HEX_KEEP then
            hexOf[n] = text
        end
        return text
    end
    if n ~= floor(n) or n ~= n or n == HUGE or n == -HUGE or n > SAFE or n < -SAFE then
        return "#" .. format("%.17g", n)
    end
    if n < 0 then
        return "-" .. Hex(-n)
    end
    if n < 2147483648 then
        return format("%x", n)
    end
    return Hex(floor(n / 65536)) .. format("%04x", n % 65536)
end

local function HexOr(n)
    if n == nil then return "" end
    return Hex(n)
end

local function Esc(value)
    if value == nil then return "" end
    if value == "" then return "%-" end
    return (gsub(tostring(value), "[%%;=|\r\n]", ESCAPE))
end

local function NumberText(value)
    if value ~= value or value == math.huge or value == -math.huge then return "" end
    if value == floor(value) then
        return format("%.0f", value)
    end
    return format("%.9g", value)
end

local function KV(tag, ...)
    local parts = { tag }
    for i = 1, select("#", ...), 2 do
        local key, value = select(i, ...)
        if value ~= nil then
            local kind = type(value)
            if kind == "number" then
                value = NumberText(value)
            elseif kind == "boolean" then
                value = value and "1" or "0"
            else
                value = Escape(value)
            end
            parts[#parts + 1] = key .. "=" .. value
        end
    end
    return concat(parts, ";")
end

local function Line(tag, ...)
    return { n = select("#", ...), tag, ... }
end

local function Text(line)
    if type(line) == "string" then return line end
    return KV(line[1], unpack(line, 2, line.n + 1))
end

local function ProbeLine(key, value)
    return Line("PROBE", "key", key, "value", value)
end

local function TimeZone(epoch)
    local loc, utc = date("*t", epoch), date("!*t", epoch)
    local days = loc.yday - utc.yday
    if loc.year ~= utc.year then
        days = loc.year > utc.year and 1 or -1
    end
    return days * 86400 + (loc.hour - utc.hour) * 3600 + (loc.min - utc.min) * 60, loc.isdst and 1 or 0
end

local function SyncLine(kind, cleu, gt)
    local epoch = time()
    local tz, dst = TimeZone(epoch)
    return Line("SYNC", "kind", kind, "epoch", epoch, "local", date("%Y-%m-%d %H:%M:%S", epoch), "tz", tz, "dst", dst,
        "gt", format("%.3f", gt or GetTime()), "cleu", cleu and format("%.3f", cleu) or nil,
        "srv", GetServerTime and GetServerTime(), "fps", floor(GetFramerate() + 0.5))
end

function ns.FormatPattern(text)
    if type(text) ~= "string" or text == "" then return nil end
    text = gsub(text, "|4[^;]*;", "\001")
    text = gsub(text, "[%(%)%.%%%+%-%*%?%[%]%^%$]", "%%%0")
    text = gsub(text, "%%%%s", "(.-)")
    text = gsub(text, "%%%%d", "%%d+")
    text = gsub(text, "%%%%g", "([%%d%%.,]+)")
    text = gsub(text, "\001", ".-")
    return "^" .. text .. "$"
end

function ns.FormatPatterns(...)
    local list = {}
    for i = 1, select("#", ...) do
        list[#list + 1] = ns.FormatPattern(_G[select(i, ...)])
    end
    return list
end

local function Stamp()
    return date("%Y-%m-%d %H:%M:%S")
end

ns.Hex = Hex
ns.HexOf = hexOf
ns.HexOr = HexOr
ns.Esc = Esc
ns.NumberText = NumberText
ns.KV = KV
ns.Line = Line
ns.Text = Text
ns.ProbeLine = ProbeLine
ns.SyncLine = SyncLine
ns.Stamp = Stamp

function ns.Duration(ms)
    local seconds = floor((ms or 0) / 1000 + 0.5)
    return format("%d:%02d", floor(seconds / 60), seconds % 60)
end

function ns.Size(bytes)
    local kb = (bytes or 0) / 1024
    if kb >= 1024 then
        return (gsub(format("%.1f МБ", kb / 1024), "%.", ","))
    end
    return format("%.0f КБ", kb)
end

function ns.FightName(entry)
    if entry.mode == "boss" then
        return entry.boss or "Босс"
    end
    if entry.mode == "trash" then
        return "Треш"
    end
    local guid = entry.target
    if type(guid) == "string" and ns.Data.DUMMY_ENTRY[ns.Target.Entry(guid)] then
        return "Манекен"
    end
    return "Вручную"
end

function ns.MainTab(...)
    local best, most = nil, 0
    for tab = 1, select("#", ...) do
        local points = tonumber((select(tab, ...))) or 0
        if points > most then
            best, most = tab, points
        end
    end
    return best
end

function ns.Thousands(value)
    local text = format("%.0f", value or 0)
    local sign, digits = match(text, "^(%-?)(%d+)$")
    if not digits then return text end
    local head = #digits % 3
    if head == 0 then
        head = 3
    end
    local groups = { digits:sub(1, head) }
    for at = head + 1, #digits, 3 do
        groups[#groups + 1] = digits:sub(at, at + 2)
    end
    return sign .. concat(groups, " ")
end

function ns.ShortDate(stamp)
    local year, month, day, hour, minute = match(stamp or "", "^(%d+)-(%d+)-(%d+) (%d+):(%d+)")
    if not year then return "-" end
    return format("%s.%s %s:%s", day, month, hour, minute)
end

local used, depth, enteredAt = 0, 0, 0
local phase, phaseAt

local function Enter(update)
    local at = debugprofilestop()
    if depth == 0 then
        local now = GetTime()
        if update then
            if phase == "update" and now ~= phaseAt then
                used = 0
            end
            phase = "update"
        else
            if phase ~= "event" or now ~= phaseAt then
                used = 0
            end
            phase = "event"
        end
        phaseAt, enteredAt = now, at
    end
    depth = depth + 1
    return at
end

local function Leave(at)
    local stop = debugprofilestop()
    if depth > 0 then
        depth = depth - 1
        if depth == 0 then
            used = used + stop - enteredAt
        end
    end
    return stop - at
end

local function Guarded(update, fn, ...)
    local at = Enter(update)
    local ok, err = pcall(fn, ...)
    Leave(at)
    if not ok then
        error(err, 0)
    end
end

ns.Enter, ns.Leave = Enter, Leave

function ns.FrameLeft(cap)
    local spent = used
    if depth > 0 then
        spent = spent + debugprofilestop() - enteredAt
    end
    return cap - spent
end

function ns.OnEvent(frame, fn)
    frame:SetScript("OnEvent", function(...)
        Guarded(false, fn, ...)
    end)
end

function ns.Script(frame, script, fn)
    if not fn then
        frame:SetScript(script, nil)
        return
    end
    local update = script == "OnUpdate"
    frame:SetScript(script, function(...)
        Guarded(update, fn, ...)
    end)
end


function ns.NewTimer(callback)
    local frame = CreateFrame("Frame")
    local slots, current, firing = {}, nil, nil
    for i = 1, 2 do
        local group = frame:CreateAnimationGroup()
        if group then
            slots[i] = { group = group, anim = group:CreateAnimation("Animation") }
        end
    end
    local native = slots[1] ~= nil and slots[2] ~= nil
    local timer = { native = native, running = false }
    local startedAt, wanted, left = 0, 0, 0

    local function Fire(slot)
        if slot ~= current then return end
        current = nil
        timer.running = false
        timer.lagMs = ns.MsSince(startedAt + wanted)
        firing = slot
        local at = Enter(true)
        local ok, err = pcall(callback)
        Leave(at)
        firing = nil
        if not ok then
            error(err, 0)
        end
    end

    local function OnUpdate(self, elapsed)
        left = left - elapsed
        if left <= 0 then
            frame:SetScript("OnUpdate", nil)
            Fire(frame)
        end
    end

    if native then
        for _, slot in ipairs(slots) do
            slot.group:SetScript("OnFinished", function()
                Fire(slot)
            end)
        end
    end

    function timer.Stop()
        timer.running = false
        local slot = current
        current = nil
        if not slot then return end
        if slot == frame then
            frame:SetScript("OnUpdate", nil)
        elseif slot ~= firing and slot.group:IsPlaying() then
            slot.group:Stop()
        end
    end

    function timer.Start(seconds)
        timer.Stop()
        timer.running = true
        startedAt, wanted = GetTime(), seconds
        if native and seconds > 0 then
            local slot = slots[1] ~= firing and slots[1] or slots[2]
            slot.anim:SetDuration(seconds)
            current = slot
            slot.group:Play()
        else
            left = seconds
            current = frame
            frame:SetScript("OnUpdate", OnUpdate)
        end
    end

    return timer
end

local scanner = CreateFrame("GameTooltip", "SirusMythicLogScanner", UIParent, "GameTooltipTemplate")
scanner:SetOwner(UIParent, "ANCHOR_NONE")
scanner:Hide()

function ns.ScanTooltip(method, ...)
    scanner:Hide()
    scanner:ClearLines()
    scanner:SetOwner(UIParent, "ANCHOR_NONE")
    scanner[method](scanner, ...)
    local count = scanner:NumLines()
    local left, right = {}, {}
    for i = 1, count do
        left[i] = _G["SirusMythicLogScannerTextLeft" .. i]:GetText()
        right[i] = _G["SirusMythicLogScannerTextRight" .. i]:GetText()
    end
    scanner:Hide()
    return count, left, right, RETRIEVING_ITEM_INFO ~= nil and left[1] == RETRIEVING_ITEM_INFO
end

local lines, texts, rightLines, rights = {}, {}, {}, {}

function ns.ScanLines(method, ...)
    scanner:Hide()
    scanner:ClearLines()
    scanner:SetOwner(UIParent, "ANCHOR_NONE")
    scanner[method](scanner, ...)
    local count = scanner:NumLines()
    for i = 1, count do
        local line = lines[i]
        if not line then
            line = _G["SirusMythicLogScannerTextLeft" .. i]
            lines[i] = line
        end
        texts[i] = line:GetText()
    end
    scanner:Hide()
    return count, texts
end

function ns.ScanPair(method, ...)
    scanner:Hide()
    scanner:ClearLines()
    scanner:SetOwner(UIParent, "ANCHOR_NONE")
    scanner[method](scanner, ...)
    local count = scanner:NumLines()
    for i = 1, count do
        local left, right = lines[i], rightLines[i]
        if not left then
            left = _G["SirusMythicLogScannerTextLeft" .. i]
            right = _G["SirusMythicLogScannerTextRight" .. i]
            lines[i], rightLines[i] = left, right
        end
        texts[i] = left:GetText()
        rights[i] = right:GetText()
    end
    scanner:Hide()
    return count, texts, rights, RETRIEVING_ITEM_INFO ~= nil and texts[1] == RETRIEVING_ITEM_INFO
end

local FILES = {
    Jobs = "Jobs.lua", Data = "Data.lua", Store = "Database.lua", Journal = "Recording\\Journal.lua",
    Target = "Recording\\Encounter.lua", Stream = "Recording\\Stream.lua", Snapshot = "Recording\\Snapshot.lua",
    Recorder = "Recording\\Recorder.lua", Units = "Recording\\Units.lua", Cooldowns = "Recording\\Cooldowns.lua",
    Roster = "Recording\\Roster.lua", ClassState = "Recording\\ClassState.lua", Pet = "Recording\\Pet.lua",
    Watch = "Recording\\Watch.lua", CombatLog = "Recording\\CombatLog.lua", Session = "Recording\\Session.lua",
    Kit = "Interface\\SlashCommands.lua", Button = "Interface\\MinimapButton.lua", Panel = "Interface\\RecordsWindow.lua",
}

local loaded = CreateFrame("Frame")
loaded:SetScript("OnEvent", function()
    local missing = {}
    for key, file in pairs(FILES) do
        if ns[key] == nil then
            missing[#missing + 1] = file
        end
    end
    if #missing == 0 then return end
    table.sort(missing)
    if ns.Store then
        pcall(ns.Store.AddError, KV("ERROR", "time", Stamp(), "where", "load", "text", concat(missing, ",")))
    end
    ns.Print("аддон обновлён не полностью: перезапустите игру, /reload не поможет.")
end)
loaded:RegisterEvent("PLAYER_LOGIN")

ns.ENCHANT_TIME = ns.FormatPatterns("ITEM_ENCHANT_TIME_LEFT_SEC", "ITEM_ENCHANT_TIME_LEFT_MIN", "ITEM_ENCHANT_TIME_LEFT_HOURS",
    "ITEM_ENCHANT_TIME_LEFT_DAYS")
