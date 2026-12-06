local _, ns = ...

local Kit = {}
ns.Kit = Kit

local abs, floor, max, ceil = math.abs, math.floor, math.max, math.ceil
local match = string.match

local function Hex(hex, a)
    return { tonumber(hex:sub(1, 2), 16) / 255, tonumber(hex:sub(3, 4), 16) / 255, tonumber(hex:sub(5, 6), 16) / 255, a or 1 }
end

local Style = {
    font = {
        body = "GameFontHighlightSmall", head = "GameFontDisableSmall", title = "GameFontNormal", empty = "GameFontDisable",
        button = "GameFontHighlightSmall",
    },
    shadow = { title = { 1, -1, 0.5 } },
    art = { file = "Interface\\AddOns\\SirusMythicLog\\Media\\SML-HeaderArt", width = 458, height = 96, size = { 512, 128 } },
    shape = {
        track = { file = "Interface\\AddOns\\SirusMythicLog\\Media\\SML-Track", size = { 32, 16 }, pad = { 3, 1 } },
        knob = { file = "Interface\\AddOns\\SirusMythicLog\\Media\\SML-Knob", size = { 16, 16 }, pad = { 3, 3 } },
        cross = { file = "Interface\\AddOns\\SirusMythicLog\\Media\\SML-Cross", size = { 16, 16 }, pad = { 3, 3 } },
    },
    icon = "Interface\\Icons\\INV_Misc_PocketWatch_01",
    white = "Interface\\Buttons\\WHITE8X8",
    iconCrop = { 0.08, 0.92, 0.08, 0.92 },
    dot = {
        body = "Interface\\AddOns\\SirusMythicLog\\Media\\SML-Dot",
        glow = "Interface\\AddOns\\SirusMythicLog\\Media\\SML-DotGlow",
        bodyScale = 2,
        glowScale = 12 / 8,
        glowAlpha = { rec = 0.4, wait = 0.2, off = 0.12, full = 0.2 },
    },
    indicator = {
        rec = "Interface\\COMMON\\Indicator-Red",
        wait = "Interface\\COMMON\\Indicator-Yellow",
        off = "Interface\\COMMON\\Indicator-Gray",
        full = "Interface\\COMMON\\Indicator-Yellow",
    },
    window = {
        width = 460, pad = 12, header = 34, status = 32, statusText = 28, auto = 26, gap = 8, columns = 20, rows = 8,
        row = 20, rule = 10, foot = 38, logo = 14, title = 32, dot = 8, close = 20,
    },
    cells = {
        date = { 12, 76 }, id = { 90, 28 }, name = { 124, 170 }, time = { 300, 44 }, dps = { 350, 54 }, spec = { 412, 14 },
        remove = { 430, 20 }, scroll = { 452, 2 },
    },
    button = { height = 20, iconSize = 7, stopSize = 7, padX = 10, iconGap = 6, min = 48 },
    toggle = { width = 26, height = 14, knob = 10, inset = 2, gap = 6, between = 18, label = 14, time = 0.18 },
    bar = { width = 72, height = 4, text = 94 },
    confirm = { gap = 8 },
    tip = { padX = 8, padY = 6, pair = 18, offset = 8 },
    color = {
        fill = Hex("0E1014", 0.96),
        sheen = { 1, 1, 1, 0.05 },
        outline = { 0, 0, 0, 0.6 },
        raise = Hex("171A21"),
        raiseHover = Hex("1F232B"),
        line = Hex("2A2E38"),
        lineSoft = Hex("1F232B"),
        tipLine = Hex("343944"),
        text = Hex("E7E9EE"),
        buttonText = Hex("F2F2F4"),
        text2 = Hex("A7ADB8"),
        text3 = Hex("8A909C"),
        disabled = Hex("5B616C"),
        red = Hex("F0565C"),
        redText = Hex("FF8A8A"),
        danger = Hex("B9363C"),
        dangerHover = Hex("C8434A"),
        dangerTint = Hex("F0565C", 0.14),
        dangerLine = Hex("F0565C", 0.45),
        wait = Hex("E8B83E"),
        full = Hex("F2893A"),
        fullText = Hex("F7A766"),
        grey = Hex("6F7581"),
        memory = Hex("C9CED6"),
        track = Hex("262A33"),
        thumb = Hex("3A3F4B"),
        zebra = { 1, 1, 1, 0.022 },
        hover = { 1, 1, 1, 0.065 },
        live = Hex("F0565C", 0.07),
        black = { 0, 0, 0, 1 },
        toggleOn = Hex("E7E9EE"),
        knobOn = Hex("0E1014"),
        toggleOff = Hex("2B303A"),
        knobOff = Hex("7A808C"),
        dotFull = { 1, 0.5, 0.15, 1 },
        white = { 1, 1, 1, 1 },
    },
}
ns.Style = Style
local C = Style.color
Style.state = { rec = C.red, wait = C.wait, off = C.grey, full = C.full }

Kit.px = 1

local function Height(text)
    return tonumber(match(text or "", "^%s*%d+%s*[xX]%s*(%d+)"))
end

function Kit.Measure()
    local height
    if GetPhysicalScreenSize then
        height = select(2, GetPhysicalScreenSize())
    end
    height = tonumber(height) or Height(GetCVar("gxResolution"))
    if not height and GetScreenResolutions and GetCurrentResolution then
        height = Height(({ GetScreenResolutions() })[GetCurrentResolution()])
    end
    local scale = UIParent:GetEffectiveScale()
    if height and height > 0 and scale and scale > 0 then
        Kit.px = 768 / height / scale
    else
        Kit.px = 1
    end
    return Kit.px
end

function Kit.Pixels(n, units)
    return { px = n, units = units }
end

local Snap

function Snap(v)
    if type(v) == "table" then return (v.units and Snap(v.units) or 0) + v.px * Kit.px end
    if not v or v == 0 then return 0 end
    local n = floor(abs(v) / Kit.px + 0.5)
    if n < 1 then n = 1 end
    return (v < 0 and -n or n) * Kit.px
end
Kit.Snap = Snap

local geometry = {}

local function Apply(region, g)
    if g.points then
        region:ClearAllPoints()
        for _, p in ipairs(g.points) do
            region:SetPoint(p[1], p[2], p[3], Snap(p[4]), Snap(p[5]))
        end
    end
    if g.w then region:SetWidth(Snap(g.w)) end
    if g.h then region:SetHeight(Snap(g.h)) end
end

local function Geo(region)
    local g = geometry[region]
    if not g then
        g = {}
        geometry[region] = g
    end
    return g
end

function Kit.Place(region, point, rel, relPoint, x, y)
    local g = Geo(region)
    local points = g.points or {}
    g.points = points
    for i = #points, 1, -1 do
        if points[i][1] == point then table.remove(points, i) end
    end
    points[#points + 1] = { point, rel, relPoint or point, x or 0, y or 0 }
    region:SetPoint(point, rel, relPoint or point, Snap(x), Snap(y))
end

function Kit.Clear(region)
    Geo(region).points = {}
    region:ClearAllPoints()
end

function Kit.Fill(region, rel)
    Kit.Clear(region)
    Kit.Place(region, "TOPLEFT", rel, "TOPLEFT", 0, 0)
    Kit.Place(region, "BOTTOMRIGHT", rel, "BOTTOMRIGHT", 0, 0)
end

function Kit.Size(region, w, h)
    local g = Geo(region)
    if w then
        g.w = w
        region:SetWidth(Snap(w))
    end
    if h then
        g.h = h
        region:SetHeight(Snap(h))
    end
end

function Kit.Relayout()
    for region, g in pairs(geometry) do
        Apply(region, g)
    end
end

function Kit.Paint(texture, color, alpha)
    texture:SetTexture(color[1], color[2], color[3], alpha or color[4] or 1)
end

function Kit.Tex(parent, layer, color, alpha)
    local texture = parent:CreateTexture(nil, layer or "ARTWORK")
    if color then
        Kit.Paint(texture, color, alpha)
    end
    return texture
end

local Border = {}
Border.__index = Border

function Kit.Border(frame, color, layer, outset)
    local one = Kit.Pixels(1)
    local o, n = Kit.Pixels(outset and -1 or 0), Kit.Pixels(outset and 1 or 0)
    local top, bottom = Kit.Tex(frame, layer or "BORDER"), Kit.Tex(frame, layer or "BORDER")
    local left, right = Kit.Tex(frame, layer or "BORDER"), Kit.Tex(frame, layer or "BORDER")
    Kit.Place(top, "TOPLEFT", frame, "TOPLEFT", o, n)
    Kit.Place(top, "TOPRIGHT", frame, "TOPRIGHT", n, n)
    Kit.Size(top, nil, one)
    Kit.Place(bottom, "BOTTOMLEFT", frame, "BOTTOMLEFT", o, o)
    Kit.Place(bottom, "BOTTOMRIGHT", frame, "BOTTOMRIGHT", n, o)
    Kit.Size(bottom, nil, one)
    Kit.Place(left, "TOPLEFT", top, "BOTTOMLEFT")
    Kit.Place(left, "BOTTOMLEFT", bottom, "TOPLEFT")
    Kit.Size(left, one)
    Kit.Place(right, "TOPRIGHT", top, "BOTTOMRIGHT")
    Kit.Place(right, "BOTTOMRIGHT", bottom, "TOPRIGHT")
    Kit.Size(right, one)
    local border = setmetatable({ top, bottom, left, right }, Border)
    if color then border:Paint(color) end
    return border
end

function Border:Paint(color, alpha)
    for i = 1, 4 do
        Kit.Paint(self[i], color, alpha)
    end
end

function Kit.Text(parent, font, color, justify, layer, shadow)
    local text = parent:CreateFontString(nil, layer or "ARTWORK", font or Style.font.body)
    text:SetJustifyH(justify or "LEFT")
    if shadow then
        text:SetShadowOffset(shadow[1], shadow[2])
        text:SetShadowColor(0, 0, 0, shadow[3])
    else
        text:SetShadowOffset(0, 0)
    end
    if color then
        text:SetTextColor(color[1], color[2], color[3])
    end
    return text
end

function Kit.Color(text, color)
    text:SetTextColor(color[1], color[2], color[3])
end

function Kit.Show(region, shown)
    if shown then
        region:Show()
    else
        region:Hide()
    end
end

function Kit.Shape(parent, layer, shape)
    local texture = parent:CreateTexture(nil, layer or "ARTWORK")
    if texture:SetTexture(shape.file) then
        texture.shape = shape
        texture:SetTexCoord(0, 1, 0, 1)
        Kit.Size(texture, shape.size[1], shape.size[2])
    else
        Kit.Size(texture, shape.size[1] - 2 * shape.pad[1], shape.size[2] - 2 * shape.pad[2])
    end
    return texture
end

function Kit.PlaceShape(texture, rel, x, y)
    local shape = texture.shape
    Kit.Clear(texture)
    if shape then
        Kit.Place(texture, "TOPLEFT", rel, "TOPLEFT", x - shape.pad[1], y + shape.pad[2])
    else
        Kit.Place(texture, "TOPLEFT", rel, "TOPLEFT", x, y)
    end
end

function Kit.Tint(texture, color)
    if texture.shape then
        texture:SetVertexColor(color[1], color[2], color[3], color[4] or 1)
    else
        Kit.Paint(texture, color)
    end
end

function Kit.Dot(parent, layer, size, glow)
    local D = Style.dot
    local texture = parent:CreateTexture(nil, layer or "ARTWORK")
    texture.dotSize = size
    if not texture:SetTexture(D.body) then
        Kit.Size(texture, size + 2, size + 2)
        return texture
    end
    texture.disc = (D.bodyScale - 1) / 2 * size
    texture:SetTexCoord(0, 1, 0, 1)
    Kit.Size(texture, size * D.bodyScale, size * D.bodyScale)
    if glow then
        local halo = parent:CreateTexture(nil, "BORDER")
        if halo:SetTexture(D.glow) then
            halo:SetTexCoord(0, 1, 0, 1)
            halo:SetBlendMode("ADD")
            Kit.Size(halo, size * D.glowScale, size * D.glowScale)
            halo.grow = (D.glowScale - 1) / 2 * size
            texture.halo = halo
        else
            halo:Hide()
        end
    end
    return texture
end

function Kit.PlaceDot(texture, rel, x, y)
    local grow = texture.disc or 1
    Kit.Clear(texture)
    Kit.Place(texture, "TOPLEFT", rel, "TOPLEFT", x - grow, y + grow)
    local halo = texture.halo
    if halo then
        Kit.Clear(halo)
        Kit.Place(halo, "TOPLEFT", rel, "TOPLEFT", x - halo.grow, y + halo.grow)
    end
end

function Kit.DotState(texture, state)
    if texture.disc then
        local color = Style.state[state]
        texture:SetVertexColor(color[1], color[2], color[3])
        if texture.halo then
            texture.halo:SetVertexColor(color[1], color[2], color[3], Style.dot.glowAlpha[state])
        end
    else
        local tint = state == "full" and C.dotFull or C.white
        texture:SetTexture(Style.indicator[state])
        texture:SetVertexColor(tint[1], tint[2], tint[3])
    end
end

function Kit.Cross(button, size)
    local shape = Style.shape.cross
    local cross = Kit.Shape(button, "ARTWORK", shape)
    local inner = shape.size[1] - 2 * shape.pad[1]
    if not cross.shape then
        cross:Hide()
        cross = Kit.Text(button, Style.font.body, nil, "CENTER")
        cross:SetText("x")
        Kit.Fill(cross, button)
        cross.glyph = true
        return cross
    end
    Kit.PlaceShape(cross, button, (size - inner) / 2, -(size - inner) / 2)
    return cross
end

function Kit.CrossColor(cross, color)
    if cross.glyph then
        Kit.Color(cross, color)
    else
        Kit.Tint(cross, color)
    end
end

local faulted = false

function Kit.Fault(err)
    if faulted then return end
    faulted = true
    ns.Print("ошибка интерфейса: " .. tostring(err))
end

function Kit.Guard(fn)
    return function(...)
        local ok, err = pcall(fn, ...)
        if not ok then
            Kit.Fault(err)
        end
    end
end

local LOOKS = {
    primary = { fill = C.raise, hover = C.raiseHover, line = C.line, text = C.buttonText },
    stop = { fill = C.dangerTint, hover = C.dangerTint, line = C.dangerLine, text = C.buttonText },
    danger = { fill = C.danger, hover = C.dangerHover, line = C.danger, text = C.buttonText },
    ghost = { fill = C.raise, hover = C.raiseHover, line = C.line, text = C.buttonText },
}
local DISABLED = { fill = C.fill, line = C.lineSoft, text = C.disabled }

local function Repaint(button)
    local look = button.enabled and LOOKS[button.look] or DISABLED
    Kit.Paint(button.fill, button.enabled and button.over and look.hover or look.fill)
    button.edge:Paint(look.line)
    Kit.Color(button.label, look.text)
end

function Kit.Button(parent, width, look, icon)
    local button = CreateFrame("Button", nil, parent)
    Kit.Size(button, width, Style.button.height)
    button.fill = Kit.Tex(button, "BACKGROUND")
    Kit.Fill(button.fill, button)
    button.edge = Kit.Border(button)
    button.label = Kit.Text(button, Style.font.button, nil, "CENTER")
    Kit.Fill(button.label, button)
    if icon then
        button.icon = Kit.Dot(button, "ARTWORK", Style.button.iconSize)
    end
    button:SetScript("OnEnter", function(self)
        self.over = true
        Repaint(self)
    end)
    button:SetScript("OnLeave", function(self)
        self.over = false
        Repaint(self)
    end)
    button.look, button.enabled = look, true
    Repaint(button)
    return button
end

function Kit.Label(button, text)
    if button.text == text then return end
    button.text = text
    button.label:SetText(text)
    local B = Style.button
    local width = ceil(button.label:GetStringWidth())
    if button.icon then
        Kit.Size(button, 2 * B.padX + B.iconSize + B.iconGap + width)
        Kit.Clear(button.label)
        Kit.Place(button.label, "TOPLEFT", button, "TOPLEFT", B.padX + B.iconSize + B.iconGap, 0)
        Kit.Place(button.label, "BOTTOMRIGHT", button, "BOTTOMRIGHT", 0, 0)
        button.label:SetJustifyH("LEFT")
        Kit.PlaceDot(button.icon, button, B.padX, -(B.height - B.iconSize) / 2)
    else
        Kit.Size(button, max(B.min, 2 * B.padX + width))
    end
end

function Kit.Style(button, look, enabled)
    enabled = enabled and true or false
    if button.look == look and button.enabled == enabled then return end
    button.look, button.enabled = look, enabled
    if enabled then
        button:Enable()
    else
        button:Disable()
        button.over = false
    end
    Repaint(button)
end

function Kit.Switch(parent, name, text)
    local T = Style.toggle
    local box = CreateFrame("CheckButton", name, parent)
    Kit.Size(box, T.width, T.label)
    local track = CreateFrame("Frame", nil, box)
    Kit.Size(track, T.width, T.height)
    Kit.Place(track, "TOPLEFT", box, "TOPLEFT", 0, -(T.label - T.height) / 2)
    box.track = Kit.Shape(track, "BACKGROUND", Style.shape.track)
    Kit.PlaceShape(box.track, track, 0, 0)
    box.knob = Kit.Shape(track, "ARTWORK", Style.shape.knob)
    box.trackFrame = track
    local label = Kit.Text(box, Style.font.body, C.text2)
    Kit.Size(label, nil, T.label)
    Kit.Place(label, "TOPLEFT", box, "TOPLEFT", T.width + T.gap, 0)
    label:SetText(text)
    box.label = label
    Kit.Toggle(box, false)
    return box
end

function Kit.Reach(box)
    local T = Style.toggle
    local width = ceil(box.label:GetStringWidth())
    box:SetHitRectInsets(0, -(T.gap + width), 0, 0)
    return T.width + T.gap + width
end

local function Mix(a, b, p)
    return { a[1] + (b[1] - a[1]) * p, a[2] + (b[2] - a[2]) * p, a[3] + (b[3] - a[3]) * p, 1 }
end

local function SwitchPaint(box, p)
    local T = Style.toggle
    box.pos = p
    Kit.Tint(box.track, Mix(C.toggleOff, C.toggleOn, p))
    Kit.Tint(box.knob, Mix(C.knobOff, C.knobOn, p))
    Kit.PlaceShape(box.knob, box.trackFrame, T.inset + (T.width - 2 * T.inset - T.knob) * p, -T.inset)
end

local function SwitchStep(box, elapsed)
    local slide = box.slide
    if not slide then
        box:SetScript("OnUpdate", nil)
        return
    end
    slide.t = slide.t + elapsed
    local q = slide.t >= slide.span and 1 or slide.t / slide.span
    local eased = 1 - (1 - q) * (1 - q) * (1 - q)
    SwitchPaint(box, slide.from + (slide.to - slide.from) * eased)
    if q >= 1 then
        box.slide = nil
        box:SetScript("OnUpdate", nil)
    end
end

function Kit.Settle(box)
    if not box.slide then return end
    local to = box.slide.to
    box.slide = nil
    box:SetScript("OnUpdate", nil)
    SwitchPaint(box, to)
end

function Kit.Toggle(box, on, animate)
    on = on and true or false
    if box.on == on then return end
    animate = animate or box.clicked
    box.clicked = nil
    box.on = on
    Kit.Color(box.label, on and C.text or C.text2)
    local to = on and 1 or 0
    if not animate or not box.pos or ns.InCombat() or not box:IsVisible() then
        box.slide = nil
        box:SetScript("OnUpdate", nil)
        SwitchPaint(box, to)
        return
    end
    box.slide = { from = box.pos, to = to, t = 0, span = Style.toggle.time * abs(to - box.pos) }
    box:SetScript("OnUpdate", SwitchStep)
end

local Tip = { lines = {}, count = 0 }
Kit.Tip = Tip

local tip

local function TipFrame()
    if tip then return tip end
    tip = CreateFrame("Frame", "SirusMythicLogTooltip", UIParent)
    tip:SetFrameStrata("TOOLTIP")
    tip:SetClampedToScreen(true)
    tip:Hide()
    Kit.Fill(Kit.Tex(tip, "BACKGROUND", C.fill, 1), tip)
    Kit.Border(tip, C.tipLine)
    Tip.frame = tip
    return tip
end

local function TipLine(index)
    local line = Tip.lines[index]
    if line then return line end
    local frame = TipFrame()
    line = { left = Kit.Text(frame), right = Kit.Text(frame, nil, nil, "RIGHT") }
    Tip.lines[index] = line
    return line
end

function Tip.Begin(owner, anchor, x)
    TipFrame()
    Tip.owner, Tip.anchor, Tip.x = owner, anchor, x or Style.tip.offset
    for i = 1, Tip.count do
        Tip.lines[i].left:Hide()
        Tip.lines[i].right:Hide()
    end
    Tip.count = 0
end

function Tip.Add(text, color, right, rightColor)
    local index = Tip.count + 1
    Tip.count = index
    local line = TipLine(index)
    line.left:SetText(text)
    Kit.Color(line.left, color or C.text)
    line.left:Show()
    line.paired = right ~= nil
    if right then
        line.right:SetText(right)
        Kit.Color(line.right, rightColor or C.text)
        line.right:Show()
    end
end

function Tip.Show()
    local P = Style.tip
    local wide = 0
    for i = 1, Tip.count do
        local line = Tip.lines[i]
        local width = ceil(line.left:GetStringWidth())
        if line.paired then
            width = width + P.pair + ceil(line.right:GetStringWidth())
        end
        wide = max(wide, width)
    end
    local y = P.padY
    for i = 1, Tip.count do
        local line = Tip.lines[i]
        local height = max(1, ceil(line.left:GetStringHeight()))
        Kit.Clear(line.left)
        Kit.Size(line.left, nil, height)
        Kit.Place(line.left, "TOPLEFT", tip, "TOPLEFT", P.padX, -y)
        if line.paired then
            Kit.Clear(line.right)
            Kit.Size(line.right, nil, height)
            Kit.Place(line.right, "TOPRIGHT", tip, "TOPRIGHT", -P.padX, -y)
        end
        y = y + height + 2
    end
    local height = y - 2 + P.padY
    Kit.Size(tip, wide + 2 * P.padX, height)
    Kit.Clear(tip)
    local owner = Tip.owner
    local ownerHeight = owner:GetHeight() or 0
    if Tip.anchor == "ANCHOR_LEFT" then
        Kit.Place(tip, "TOPRIGHT", owner, "TOPLEFT", -Tip.x, (Snap(height) - ownerHeight) / 2)
    else
        Kit.Place(tip, "TOPLEFT", owner, "TOPRIGHT", Tip.x, (Snap(height) - ownerHeight) / 2)
    end
    tip:Show()
end

function Tip.Owned(owner)
    return tip ~= nil and tip:IsShown() and Tip.owner == owner
end

function Tip.Hide()
    Tip.owner = nil
    if tip then
        tip:Hide()
    end
end

local watcher = CreateFrame("Frame")
watcher:RegisterEvent("UI_SCALE_CHANGED")
watcher:RegisterEvent("DISPLAY_SIZE_CHANGED")
ns.OnEvent(watcher, function()
    if next(geometry) == nil then return end
    Kit.Measure()
    Kit.Relayout()
end)

local Session = ns.Session

local commands = {}

function commands.log(arg)
    if arg == "on" or arg == "off" then
        Session.SetSetting("autoLog", arg == "on")
    end
end

SLASH_SIRUSMYTHICLOG1 = "/sml"
SlashCmdList.SIRUSMYTHICLOG = function(msg)
    local cmd, arg = string.match(msg or "", "^%s*(%S*)%s*(.-)%s*$")
    local handler = commands[string.lower(cmd or "")]
    if handler then
        handler(arg or "")
    else
        ns.Panel.Toggle()
    end
end
