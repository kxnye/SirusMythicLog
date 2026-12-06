local _, ns = ...

local Panel = {}
ns.Panel = Panel

local Session, Store, Kit, Style = ns.Session, ns.Store, ns.Kit, ns.Style
local C, Tip, Place, Size, Px = Style.color, Kit.Tip, Kit.Place, Kit.Size, Kit.Pixels

local format = string.format
local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max

local S, CELL, T, B = Style.window, Style.cells, Style.toggle, Style.bar
local WIDTH, PAD, ROWS, ROW = S.width, S.pad, S.rows, S.row
local HEADS = S.auto + S.gap
local GRID = HEADS + S.columns + 1
local GRID_HEIGHT = ROWS * ROW
local RULE = GRID + GRID_HEIGHT + S.rule
local BODY = RULE + 1 + S.foot
local SPEC_TIP = "|T%s:16:16:0:0:64:64:5:59:5:59|t"
local LOOK = { rec = C.redText, wait = C.text2, off = C.text2, full = C.fullText }

local panel, header, dot, status, probe, record, body, autoLabel, empty, scrollBar, thumb
local track, fill, used, clear, confirm
local rows, visible, boxes = {}, {}, {}
local offset, total = 0, 0
local syncing = false
local placed, state, usedBytes, fillLook, lineHeight
local Refresh, UpdateControls

local function Wheel(_, delta)
    if total <= ROWS then return end
    offset = offset - delta
    Refresh()
end

local function RowTooltip(row)
    local fight = visible[row.index]
    if not fight then return end
    Tip.Begin(row, "ANCHOR_RIGHT")
    Tip.Add("Размер", C.text2, ns.Size(fight.bytes), C.text)
    if fight.first.manual then
        Tip.Add("вручную", C.text2)
    end
    if fight.capped then
        Tip.Add("обрезан из-за нехватки памяти", C.fullText)
    end
    Tip.Show()
end

local function ClassColor(class)
    local color = CUSTOM_CLASS_COLORS and CUSTOM_CLASS_COLORS[class] or RAID_CLASS_COLORS[class]
    if color then return { color.r, color.g, color.b } end
    if GetClassColor then return { GetClassColor(class) } end
    return { 1, 1, 1 }
end

local function SpecTooltip(row)
    local who = row.who
    if not who then return end
    if not who.tip then
        local icon = format(SPEC_TIP, who.icon)
        who.tip = who.name and (icon .. " " .. who.name) or icon
        who.color = ClassColor(who.class)
    end
    Tip.Begin(row.spec, "ANCHOR_RIGHT")
    Tip.Add(who.tip, who.color)
    Tip.Show()
end

local function Owned(row)
    return Tip.Owned(row) or Tip.Owned(row.spec)
end

local function Hover(row, on, spec)
    if on then
        row:LockHighlight()
    else
        row:UnlockHighlight()
    end
    row.remove:SetAlpha(on and 1 or 0)
    if on then
        if spec then
            SpecTooltip(row)
        else
            RowTooltip(row)
        end
    elseif Owned(row) then
        Tip.Hide()
    end
end

function Panel.Close()
    if panel then
        panel:Hide()
    end
end

local function Rule(parent, rel, y)
    local rule = Kit.Tex(parent, "ARTWORK", C.lineSoft)
    Place(rule, "TOPLEFT", rel, "TOPLEFT", Px(1), y)
    Place(rule, "TOPRIGHT", rel, "TOPRIGHT", Px(-1), y)
    Size(rule, nil, Px(1))
    return rule
end

local function Icon(parent, size, crop)
    local back = Kit.Tex(parent, "BORDER", C.black)
    Size(back, size, size)
    local icon = parent:CreateTexture(nil, "ARTWORK")
    Place(icon, "TOPLEFT", back, "TOPLEFT", Px(1), Px(-1))
    Place(icon, "BOTTOMRIGHT", back, "BOTTOMRIGHT", Px(-1), Px(1))
    icon:SetTexCoord(crop[1], crop[2], crop[3], crop[4])
    return back, icon
end

local function Spot()
    local width, height = UIParent:GetWidth(), UIParent:GetHeight()
    local saved = Store.UI().panel
    local left = type(saved) == "table" and tonumber(saved.left)
    local top = type(saved) == "table" and tonumber(saved.top)
    if not (left and top) then
        return floor((width - WIDTH) / 2), floor(height / 2 + 160)
    end
    local tall = S.header + S.status + BODY
    return max(0, min(left, width - WIDTH)), max(min(tall, height), min(top, height))
end

local function BuildFrame()
    Kit.Measure()
    panel = CreateFrame("Frame", "SirusMythicLogPanel", UIParent)
    panel:SetFrameStrata("DIALOG")
    panel:SetClampedToScreen(true)
    panel:SetMovable(true)
    panel:EnableMouse(true)
    panel:EnableMouseWheel(true)
    panel:Hide()
    Size(panel, WIDTH, S.header + S.status + BODY)
    Place(panel, "TOPLEFT", UIParent, "BOTTOMLEFT", Spot())
    panel:SetScript("OnMouseWheel", Wheel)
    tinsert(UISpecialFrames, "SirusMythicLogPanel")
    Kit.Fill(Kit.Tex(panel, "BACKGROUND", C.fill), panel)
    local sheen = panel:CreateTexture(nil, "BORDER")
    sheen:SetTexture(Style.white)
    sheen:SetGradientAlpha("VERTICAL", C.sheen[1], C.sheen[2], C.sheen[3], 0, C.sheen[1], C.sheen[2], C.sheen[3], C.sheen[4])
    Kit.Fill(sheen, panel)
    Kit.Border(panel, C.outline, "BACKGROUND", true)
    Kit.Border(panel, C.line)

    local art = panel:CreateTexture(nil, "BORDER")
    if art:SetTexture(Style.art.file) then
        local A = Style.art
        art:SetTexCoord(0.5 / A.size[1], (A.width - 0.5) / A.size[1], 0.5 / A.size[2], (A.height - 0.5) / A.size[2])
        Place(art, "TOPLEFT", panel, "TOPLEFT", Px(1), Px(-1))
        Place(art, "TOPRIGHT", panel, "TOPRIGHT", Px(-1), Px(-1))
        Size(art, nil, A.height)
    else
        art:Hide()
    end

    header = CreateFrame("Frame", nil, panel)
    Place(header, "TOPLEFT", panel, "TOPLEFT")
    Place(header, "TOPRIGHT", panel, "TOPRIGHT")
    Size(header, nil, S.header)
    header:EnableMouse(true)
    header:RegisterForDrag("LeftButton")
    header:SetScript("OnDragStart", function()
        panel:StartMoving()
    end)
    header:SetScript("OnDragStop", function()
        panel:StopMovingOrSizing()
        local left, top = panel:GetLeft(), panel:GetTop()
        if left and top then
            Kit.Clear(panel)
            Place(panel, "TOPLEFT", UIParent, "BOTTOMLEFT", left, top)
            Store.UI().panel = { left = left, top = top }
        end
    end)

    local logo, logoIcon = Icon(header, S.logo, Style.iconCrop)
    Place(logo, "TOPLEFT", header, "TOPLEFT", PAD, -(S.header - S.logo) / 2)
    logoIcon:SetTexture(Style.icon)

    local title = Kit.Text(header, Style.font.title, C.text, nil, nil, Style.shadow.title)
    Size(title, nil, 16)
    Place(title, "TOPLEFT", header, "TOPLEFT", S.title, -(S.header - 16) / 2)
    title:SetText("SirusMythicLog")

    local close = CreateFrame("Button", nil, panel)
    close:SetFrameLevel(header:GetFrameLevel() + 2)
    Size(close, S.close, S.close)
    Place(close, "TOPLEFT", panel, "TOPLEFT", WIDTH - 7 - S.close, -(S.header - S.close) / 2)
    local cross = Kit.Cross(close, S.close)
    Kit.CrossColor(cross, C.text3)
    close:SetScript("OnEnter", function()
        Kit.CrossColor(cross, C.white)
    end)
    close:SetScript("OnLeave", function()
        Kit.CrossColor(cross, C.text3)
    end)
    close:SetScript("OnClick", Panel.Close)
end

local function BuildStatus()
    dot = Kit.Dot(panel, "ARTWORK", S.dot, true)

    status = Kit.Text(panel, Style.font.body, C.text2)
    Size(status, WIDTH - S.statusText - PAD)
    probe = Kit.Text(panel, Style.font.body)
    probe:SetText("Ag")
    probe:Hide()

    record = Kit.Button(panel, 100, "primary", true)
    record:SetFrameLevel(header:GetFrameLevel() + 2)
    Place(record, "TOPRIGHT", panel, "TOPRIGHT", -(7 + S.close + 4), -(S.header - Style.button.height) / 2)
    Kit.Label(record, "Начать запись")
    record.stop = Kit.Tex(record, "ARTWORK", C.red)
    Size(record.stop, Style.button.stopSize, Style.button.stopSize)
    Place(record.stop, "TOPLEFT", record, "TOPLEFT", Style.button.padX, -(Style.button.height - Style.button.stopSize) / 2)
    record.stop:Hide()
    record:SetScript("OnClick", function()
        if Session.Recording() then
            Session.Stop()
        else
            Session.Start()
        end
    end)

    body = CreateFrame("Frame", nil, panel)
    Size(body, WIDTH, 1)
end

local function Check(name, key, text)
    local box = Kit.Switch(panel, name, text)
    box.key = key
    box:SetScript("OnClick", function(self)
        self.clicked = true
        local on = self:GetChecked() and true or false
        if on and not Session.Setting("enabled") then
            for _, other in ipairs(boxes) do
                if other ~= self then
                    Session.SetSetting(other.key, false)
                end
            end
            Session.SetSetting(key, true)
            Session.SetSetting("enabled", true)
        else
            Session.SetSetting(key, on)
        end
        self.clicked = nil
    end)
    boxes[#boxes + 1] = box
end

local function Fit()
    local x = PAD + ceil(autoLabel:GetStringWidth()) + 14
    for _, box in ipairs(boxes) do
        Kit.Clear(box)
        Place(box, "TOPLEFT", body, "TOPLEFT", x, -(S.auto - T.label) / 2)
        x = x + Kit.Reach(box) + T.between
    end
end

local function Column(text, cell, justify)
    local label = Kit.Text(panel, Style.font.head, C.text3, justify)
    local x, width = cell[1], cell[2]
    if justify == "CENTER" then
        x, width = x - 8, width + 16
    elseif justify == "RIGHT" then
        x, width = x + width - 60, 60
    end
    Size(label, width, S.columns)
    Place(label, "TOPLEFT", body, "TOPLEFT", Px(1, x), -HEADS)
    label:SetText(text)
end

local function BuildList()
    autoLabel = Kit.Text(panel, Style.font.head, C.text3)
    Size(autoLabel, nil, S.auto)
    Place(autoLabel, "TOPLEFT", body, "TOPLEFT", PAD, 0)
    autoLabel:SetText("Автозапись:")
    Check("SirusMythicLogPanelDummy", "dummy", "манекен")
    Check("SirusMythicLogPanelBoss", "boss", "босс")
    Check("SirusMythicLogPanelTrash", "trash", "треш")
    Fit()

    Column("Дата", CELL.date, "LEFT")
    Column("Бой", CELL.id, "CENTER")
    Column("Время", CELL.time, "RIGHT")
    Column("УВС", CELL.dps, "RIGHT")
    Rule(panel, body, -(HEADS + S.columns))

    for index = 1, ROWS, 2 do
        local stripe = Kit.Tex(panel, "BORDER", C.zebra)
        local y = -(GRID + (index - 1) * ROW)
        Place(stripe, "TOPLEFT", body, "TOPLEFT", Px(1), y)
        Place(stripe, "TOPRIGHT", body, "TOPRIGHT", Px(-1), y)
        Size(stripe, nil, ROW)
    end

    empty = Kit.Text(panel, Style.font.empty, C.text3, "CENTER")
    Size(empty, WIDTH, 20)
    Place(empty, "TOPLEFT", body, "TOPLEFT", 0, -(GRID + GRID_HEIGHT / 2 - 10))
    empty:SetText("Пусто")

    scrollBar = CreateFrame("Slider", nil, panel)
    scrollBar:SetOrientation("VERTICAL")
    Size(scrollBar, CELL.scroll[2], GRID_HEIGHT)
    Place(scrollBar, "TOPLEFT", body, "TOPLEFT", CELL.scroll[1], -GRID)
    scrollBar:SetValueStep(1)
    scrollBar:SetThumbTexture(Style.white)
    thumb = scrollBar:GetThumbTexture()
    thumb:SetVertexColor(C.thumb[1], C.thumb[2], C.thumb[3])
    Size(thumb, CELL.scroll[2])
    scrollBar:EnableMouseWheel(true)
    scrollBar:SetScript("OnMouseWheel", Wheel)
    scrollBar:SetScript("OnValueChanged", function(_, value)
        local wanted = floor(value + 0.5)
        if syncing or wanted == offset then return end
        offset = wanted
        Refresh()
    end)
    scrollBar:Hide()
end

local function Cell(row, cell, justify, color)
    local text = Kit.Text(row, Style.font.body, color or C.text, justify)
    Size(text, cell[2], ROW)
    Place(text, "TOPLEFT", row, "TOPLEFT", cell[1], 0)
    return text
end

local function BuildRow(index)
    local row = CreateFrame("Button", nil, panel)
    row.index = index
    local y = -(GRID + (index - 1) * ROW)
    Place(row, "TOPLEFT", body, "TOPLEFT", Px(1), y)
    Place(row, "TOPRIGHT", body, "TOPRIGHT", Px(-1), y)
    Size(row, nil, ROW)
    row:EnableMouse(true)
    row:EnableMouseWheel(true)
    row.live = Kit.Tex(row, "BACKGROUND", C.live)
    Kit.Fill(row.live, row)
    row.live:Hide()
    row.bar = Kit.Tex(row, "BORDER", C.red)
    Place(row.bar, "TOPLEFT", row, "TOPLEFT")
    Place(row.bar, "BOTTOMLEFT", row, "BOTTOMLEFT")
    Size(row.bar, Px(2))
    row.bar:Hide()
    row:SetHighlightTexture(Style.white, "ADD")
    row.hover = row:GetHighlightTexture()
    row.hover:SetVertexColor(C.hover[1], C.hover[2], C.hover[3], C.hover[4])
    row.date = Cell(row, CELL.date, "LEFT", C.text2)
    row.id = Cell(row, CELL.id, "CENTER", C.text3)
    row.name = Cell(row, CELL.name, "LEFT")
    row.time = Cell(row, CELL.time, "RIGHT")
    row.dps = Cell(row, CELL.dps, "RIGHT")

    row.spec = CreateFrame("Frame", nil, row)
    row.spec:SetFrameLevel(row:GetFrameLevel() + 2)
    Size(row.spec, CELL.spec[2], CELL.spec[2])
    Place(row.spec, "TOPLEFT", row, "TOPLEFT", CELL.spec[1], -(ROW - CELL.spec[2]) / 2)
    row.spec:EnableMouse(true)
    row.spec:EnableMouseWheel(true)
    local back
    back, row.icon = Icon(row.spec, CELL.spec[2], Style.iconCrop)
    Place(back, "TOPLEFT", row.spec, "TOPLEFT")
    row.spec:SetScript("OnEnter", function()
        Hover(row, true, true)
    end)
    row.spec:SetScript("OnLeave", function()
        Hover(row, false)
    end)
    row.spec:SetScript("OnMouseWheel", Wheel)
    row.spec:Hide()

    local remove = CreateFrame("Button", nil, row)
    remove:SetFrameLevel(row:GetFrameLevel() + 2)
    Size(remove, CELL.remove[2], CELL.remove[2])
    Place(remove, "TOPLEFT", row, "TOPLEFT", CELL.remove[1], -(ROW - CELL.remove[2]) / 2)
    local glyph = Kit.Cross(remove, CELL.remove[2])
    Kit.CrossColor(glyph, C.text3)
    remove:SetAlpha(0)
    row.remove = remove
    remove:SetScript("OnClick", function()
        local fight = visible[index]
        if not fight or fight.current then return end
        for _, entry in ipairs(fight.entries) do
            Session.Remove(entry)
        end
    end)
    remove:SetScript("OnEnter", function()
        Kit.CrossColor(glyph, C.redText)
        Hover(row, true)
    end)
    remove:SetScript("OnLeave", function()
        Kit.CrossColor(glyph, C.text3)
        Hover(row, false)
    end)
    row:SetScript("OnEnter", function(self)
        Hover(self, true)
    end)
    row:SetScript("OnLeave", function(self)
        Hover(self, false)
    end)
    row:SetScript("OnMouseWheel", Wheel)
    rows[index] = row
end

local function BuildFoot()
    Rule(panel, body, -RULE)
    local top = RULE + 1

    track = Kit.Tex(panel, "ARTWORK", C.track)
    Size(track, B.width, B.height)
    Place(track, "TOPLEFT", body, "TOPLEFT", PAD, -(top + (S.foot - B.height) / 2))
    fill = Kit.Tex(panel, "OVERLAY", C.memory)
    Place(fill, "TOPLEFT", track, "TOPLEFT")
    Size(fill, Px(1), B.height)

    used = Kit.Text(panel, Style.font.body, C.text2)
    Size(used, nil, S.foot)
    Place(used, "TOPLEFT", body, "TOPLEFT", B.text, -top)

    clear = Kit.Button(panel, Style.button.min, "ghost")
    Place(clear, "TOPRIGHT", body, "TOPRIGHT", -PAD, -(top + (S.foot - Style.button.height) / 2))
    Kit.Label(clear, "Очистить всё")
    clear:SetScript("OnClick", function()
        if #Store.Fights() > 0 then
            confirm.Open()
        end
    end)
end

local function ShowFoot(shown)
    Kit.Show(track, shown)
    Kit.Show(used, shown)
    Kit.Show(clear, shown)
    Kit.Show(fill, shown and usedBytes and usedBytes > 0)
end

local function BuildConfirm()
    local F = Style.confirm
    local top = RULE + 1
    local frame = CreateFrame("Frame", "SirusMythicLogConfirm", panel)
    frame:SetFrameLevel(panel:GetFrameLevel() + 10)
    Place(frame, "TOPLEFT", body, "TOPLEFT", 0, -top)
    Size(frame, WIDTH, S.foot)
    frame:EnableMouse(true)
    frame:Hide()
    local question = Kit.Text(frame, Style.font.title, C.text)
    Size(question, nil, S.foot)
    Place(question, "TOPLEFT", frame, "TOPLEFT", PAD, 0)
    question:SetText("Удалить все записи?")
    local y = -(S.foot - Style.button.height) / 2
    local no = Kit.Button(frame, Style.button.min, "ghost")
    Place(no, "TOPRIGHT", frame, "TOPRIGHT", -PAD, y)
    Kit.Label(no, NO)
    local yes = Kit.Button(frame, Style.button.min, "danger")
    Place(yes, "TOPRIGHT", no, "TOPLEFT", -F.gap, 0)
    Kit.Label(yes, YES)
    confirm = { frame = frame, question = question, yes = yes, no = no }

    function confirm.Open()
        ShowFoot(false)
        frame:Show()
    end

    function confirm.Close()
        frame:Hide()
    end

    frame:SetScript("OnHide", function()
        ShowFoot(true)
    end)
    yes:SetScript("OnClick", function()
        Session.Clear()
        confirm.Close()
    end)
    no:SetScript("OnClick", confirm.Close)
    Panel.Confirm = confirm
end

local function Head(rec)
    if rec then
        local entry = rec.entry
        return "rec", format("Запись боя %d%s%s: %s", entry.id, entry.boss and (" - " .. entry.boss) or "",
            entry.manual and " (вручную)" or "", ns.Duration(rec.ms))
    elseif Session.State() == "off" then
        return "off", "Автозапись выключена. Ручная запись - «Начать запись»"
    elseif Store.Full() then
        return "full", ns.FULL_TEXT
    elseif Session.Setting("boss") then
        return "wait", "Запись автоматически начнется в бою с боссом"
    elseif Session.Setting("trash") and not Session.Setting("dummy") then
        return "wait", "Запись автоматически начнется в бою в подземелье"
    end

    return "wait", "Запись автоматически начнется в бою с манекеном"
end

local function Usage()
    local bytes = Store.DbBytes()
    if bytes == usedBytes then return end
    usedBytes = bytes
    local share = min(bytes / Store.DB_CAP, 1)
    used:SetText(format("Память %s из %s", ns.Size(bytes), ns.Size(Store.DB_CAP)))
    local width = B.width * share
    Kit.Show(fill, bytes > 0 and not confirm.frame:IsShown())
    Size(fill, width > 0 and max(width, Kit.px) or Px(1))
    local look = share >= 1 and C.red or share >= 0.75 and C.full or C.memory
    if fillLook ~= look then
        fillLook = look
        Kit.Paint(fill, look)
    end
end

local function PlaceStatus(height)
    placed = height
    local block = max(S.status, height + 12)
    Kit.Clear(status)
    Kit.Place(status, "TOPLEFT", panel, "TOPLEFT", S.statusText, -(S.header + (block - height) / 2))
    Kit.PlaceDot(dot, panel, PAD, -(S.header + (block - height) / 2 + ((lineHeight or height) - S.dot) / 2))
    Kit.Clear(body)
    Kit.Place(body, "TOPLEFT", panel, "TOPLEFT", 0, -(S.header + block))
    Size(panel, nil, S.header + block + BODY)
end

local function UpdateStatus(rec)
    local now, text = Head(rec)
    status:SetText(text)
    if now ~= state then
        state = now
        Kit.DotState(dot, now)
        Kit.Color(status, LOOK[now])
    end
    local height = ceil(status:GetStringHeight())
    if height ~= placed or not lineHeight then
        lineHeight = max(1, ceil(probe:GetStringHeight()))
        PlaceStatus(height)
    end
    Usage()
end

local ticker = ns.NewTimer(function()
    if Session.Recording() then
        Panel.Refresh()
    end
end)

function Panel.Tick()
    if not (panel and panel:IsVisible()) then
        ticker.Stop()
    elseif ticker.native and not ticker.running and Session.Recording() then
        ticker.Start(1)
    end
end

local function Layout(count)
    Kit.Show(empty, count == 0)
    Kit.Show(scrollBar, count > ROWS)
    if count > ROWS then
        Size(thumb, nil, max(12, floor(GRID_HEIGHT * ROWS / count + 0.5)))
        syncing = true
        scrollBar:SetMinMaxValues(0, count - ROWS)
        scrollBar:SetValue(offset)
        syncing = false
    end
end

local function Fill(row, fight)
    local live = fight.current or false
    if row.shownFight == fight and not live and not row.shownLive and row.shownMs == fight.ms
        and row.shownDps == fight.dps then return end
    row.shownFight, row.shownLive, row.shownMs, row.shownDps = fight, live, fight.ms, fight.dps
    local first = fight.first
    row.date:SetText(ns.ShortDate(first.started))
    row.id:SetText(first.id or "")
    row.name:SetText(ns.FightName(first))
    if live then
        row.time:SetText("идёт")
        Kit.Color(row.time, C.redText)
    elseif fight.ms > 0 then
        row.time:SetText(ns.Duration(fight.ms))
        Kit.Color(row.time, C.text)
    else
        row.time:SetText("-")
        Kit.Color(row.time, C.text3)
    end
    row.dps:SetText(fight.dps and ns.Thousands(fight.dps) or "-")
    Kit.Color(row.dps, fight.dps and C.text or C.text3)
    Kit.Show(row.live, live)
    Kit.Show(row.bar, live)
    Kit.Show(row.remove, not live)
end

local starting = { current = true, ms = 0, bytes = 0 }

local function Listing(rec)
    local list = Store.Fights()
    if not (rec and rec.starting) then return list, #list, nil, nil end
    local resumed = Store.Fight(rec.entry.id)
    local skip
    if resumed then
        for i, fight in ipairs(list) do
            if fight == resumed then
                skip = i
                break
            end
        end
    end
    starting.first = resumed and resumed.first or rec.entry
    starting.entries = resumed and resumed.entries or nil
    starting.ms = resumed and resumed.ms or 0
    starting.bytes = resumed and resumed.bytes or 0
    starting.dps = resumed and resumed.dps or nil
    return list, #list + (skip and 0 or 1), starting, skip
end

local function FightAt(list, k, first, skip)
    if not first then return list[k] end
    if k == 1 then return first end
    k = k - 1
    if skip and k >= skip then
        k = k + 1
    end
    return list[k]
end

function Refresh()
    if not (panel and panel:IsShown()) then return end
    local rec = Session.Recording()
    local list, count, first, skip = Listing(rec)
    total = count
    UpdateStatus(rec)
    UpdateControls(rec, total)
    offset = max(0, min(offset, total - ROWS))
    Layout(total)
    for index = 1, ROWS do
        local row = rows[index]
        local fight = FightAt(list, offset + index, first, skip)
        visible[index] = fight
        if fight then
            Fill(row, fight)
            local who = Store.Who(fight.first)
            if row.who ~= who then
                row.who = who
                if who then
                    row.icon:SetTexture(who.icon)
                end
                Kit.Show(row.spec, who)
                if Tip.Owned(row.spec) then
                    if who then
                        SpecTooltip(row)
                    else
                        Tip.Hide()
                    end
                end
            end
            if Tip.Owned(row) then
                RowTooltip(row)
            end
        else
            row.shownFight = nil
            if Owned(row) then
                Tip.Hide()
            end
        end
        Kit.Show(row, fight ~= nil)
    end
    Panel.Tick()
end

function UpdateControls(rec, count)
    Kit.Label(record, rec and "Остановить" or "Начать запись")
    local enabled = rec or not Store.Full()
    Kit.Style(record, rec and "stop" or "primary", enabled)
    Kit.Show(record.stop, rec)
    Kit.Show(record.icon, not rec)
    Kit.DotState(record.icon, enabled and "rec" or "off")
    local on = Session.Setting("enabled")
    for _, box in ipairs(boxes) do
        local checked = on and Session.Setting(box.key) or false
        box:SetChecked(checked)
        Kit.Toggle(box, checked)
    end
    Kit.Style(clear, "ghost", not rec and count > 0)
end

function Panel.Build()
    if panel then return panel end
    BuildFrame()
    BuildStatus()
    BuildList()
    for index = 1, ROWS do
        BuildRow(index)
    end
    BuildFoot()
    BuildConfirm()
    PlaceStatus(12)

    panel:SetScript("OnShow", function()
        Fit()
        Refresh()
        Session.Prepare()
    end)
    panel:SetScript("OnHide", function()
        Panel.Tick()
        for _, box in ipairs(boxes) do
            Kit.Settle(box)
        end
        for _, row in ipairs(rows) do
            if Owned(row) then
                Tip.Hide()
            end
        end
        if confirm.frame:IsShown() then
            confirm.frame:Hide()
        end
    end)
    return panel
end

function Panel.Shown()
    return panel ~= nil and panel:IsShown() and true or false
end

function Panel.Toggle()
    Panel.Build()
    if panel:IsShown() then
        panel:Hide()
    else
        panel:Show()
        Panel.Tick()
    end
end

Panel.Refresh = Kit.Guard(Refresh)
