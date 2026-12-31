--[[--
AppDock Homescreen type "3D-Karten" (cards3d).

The pinned apps are cards in a small 3D room. One card is in front, the others
recede above and below it with perspective (smaller, tilted, fogged towards the
background). You flip through them:

  * round arrow buttons above and below the stack,
  * the hardware page keys (page back = previous card, page forward = next),
  * a swipe / drag up or down (with fling), or a tap on a neighbouring card.
  A tap on the front card starts the app, a long press opens the app manager.

Look
  * Card colors come from the active AppDock theme (primary, secondary,
    tertiary and button roles, cycled per card). Distant cards are blended
    towards the theme background; the outline follows the page background.
  * Floating: every card hovers with its own phase, casts an offset shadow and
    sways a little. Flipping uses a slightly underdamped spring, so the cards
    settle with a soft bob. The floating setting decides how long that goes on.
  * A few receding frames behind the stack move with the cards (parallax) and
    make the space readable.

E-Ink: every animated frame runs through the 8-color Bayer dither
(appdock_dither.lua) so a color panel can use the fast waveform; when the motion
ends one clean full-color frame follows. Idle floating is therefore limited to a
short settle phase by default.

Settings: settings.homescreen = { type = "cards3d", cards_float = "off" | "settle" | "always" }.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Dither = require("appdock_dither")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")

local ok_low, LowPower = pcall(require, "appdock_lowpower")
local function lowPower(appdock)
    return ok_low and LowPower and LowPower.active(appdock) or false
end

local Screen = Device.screen
local function scale(n) return Screen:scaleBySize(n) end

local Cards3D = {}

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

local STRINGS = {
    en = {
        float_title = "3D cards: floating",
        float_sub = "Currently: %s · tap to change",
        float_off = "Off (static, calmest for E-Ink)",
        float_settle = "After flipping (recommended)",
        float_always = "Always (many refreshes, uses battery)",
        float_short_off = "Off", float_short_settle = "After flipping", float_short_always = "Always",
        float_pick = "Floating of the cards",
    },
    de = {
        float_title = "3D-Karten: Schweben",
        float_sub = "Aktuell: %s · zum Ändern tippen",
        float_off = "Aus (statisch, am ruhigsten für E-Ink)",
        float_settle = "Nach dem Blättern (empfohlen)",
        float_always = "Immer (viele Refreshes, kostet Akku)",
        float_short_off = "Aus", float_short_settle = "Nach dem Blättern", float_short_always = "Immer",
        float_pick = "Schweben der Karten",
    },
}

local function t(appdock, key, ...)
    local settings = appdock and appdock.settings or {}
    local tbl = STRINGS[settings.language == "de" and "de" or "en"]
    local text = tbl[key] or STRINGS.en[key] or key
    if select("#", ...) > 0 then return string.format(text, ...) end
    return text
end

local function config(appdock)
    local settings = appdock.settings
    settings.homescreen = type(settings.homescreen) == "table" and settings.homescreen or {}
    return settings.homescreen
end

function Cards3D.floatMode(appdock)
    local mode = appdock and appdock.settings and type(appdock.settings.homescreen) == "table"
        and appdock.settings.homescreen.cards_float
    if mode == "off" or mode == "always" then return mode end
    -- Schwache Geraete (Clara Colour): Standard ist "Aus", jedes Schweben kostet Refreshes.
    if mode == nil and lowPower(appdock) then return "off" end
    return "settle"
end

function Cards3D.isEnabled(appdock)
    if not appdock or not appdock.settings then return false end
    if appdock.isSimpleModeEnabled and appdock:isSimpleModeEnabled("homescreen") then return false end
    return type(appdock.settings.homescreen) == "table" and appdock.settings.homescreen.type == "cards3d"
end

--- Extra rows for the Settings category "Homescreen" (shown for the 3D type).
-- `choiceDialog(title, options, appdock)` is the shared single-choice page.
function Cards3D.settingsRows(appdock, context, choiceDialog)
    local function rebuild() if context and context.requestRebuild then context.requestRebuild("ui") end end
    local current = Cards3D.floatMode(appdock)
    local function set(mode)
        config(appdock).cards_float = mode
        if type(appdock._saveSettings) == "function" then pcall(appdock._saveSettings, appdock) end
        local home = appdock._home_screen
        if home and type(home.build) == "function" then pcall(home.build, home) end
    end
    return {
        { section = t(appdock, "float_title"), title = t(appdock, "float_title"), icon = "appdock", show_state = false,
            subtitle = t(appdock, "float_sub", t(appdock, "float_short_" .. current)),
            callback = function()
                choiceDialog(t(appdock, "float_pick"), {
                    { text = t(appdock, "float_off"), checked = current == "off", pick = function() set("off"); rebuild() end },
                    { text = t(appdock, "float_settle"), checked = current == "settle", pick = function() set("settle"); rebuild() end },
                    { text = t(appdock, "float_always"), checked = current == "always", pick = function() set("always"); rebuild() end },
                }, appdock)
            end },
    }
end

---------------------------------------------------------------------------
-- Theme colors
---------------------------------------------------------------------------

local function hexToRgb(hex)
    local r, g, b = tostring(hex or ""):match("^#(%x%x)(%x%x)(%x%x)$")
    if not r then return nil end
    return { tonumber(r, 16), tonumber(g, 16), tonumber(b, 16) }
end

local function luma(rgb) return 0.299 * rgb[1] + 0.587 * rgb[2] + 0.114 * rgb[3] end

local function blend(a, b, wa)
    return {
        math.floor(a[1] * wa + b[1] * (1 - wa) + .5),
        math.floor(a[2] * wa + b[2] * (1 - wa) + .5),
        math.floor(a[3] * wa + b[3] * (1 - wa) + .5),
    }
end

--- Card fill colors, page background and outline from the active theme.
-- Returns { fills = { rgb, ... }, bg = rgb, line = rgb }.
function Cards3D.themeColors(appdock)
    local roles
    pcall(function()
        local Theme = require("appdock_theme")
        roles = Theme.getHexRoles(appdock)
    end)
    roles = roles or {}
    local bg = hexToRgb(roles.background) or { 250, 248, 255 }
    -- Pure white / black page, like the honeycomb: the dither would speckle
    -- an off-white page while moving.
    local night = luma(bg) < 128
    local page = night and { 0, 0, 0 } or { 255, 255, 255 }
    local fills, seen = {}, {}
    for _, name in ipairs({ "primary", "secondary", "tertiary", "button" }) do
        local rgb = hexToRgb(roles[name])
        local key = rgb and (rgb[1] * 65536 + rgb[2] * 256 + rgb[3])
        if rgb and not seen[key] then
            seen[key] = true
            fills[#fills + 1] = rgb
        end
    end
    if #fills == 0 then fills[1] = { 103, 80, 164 } end
    -- Themes with a single accent still get alternating neighbours.
    if #fills < 3 then
        local base = fills[1]
        fills[#fills + 1] = blend(base, page, .62)
        fills[#fills + 1] = blend(base, night and { 255, 255, 255 } or { 0, 0, 0 }, .72)
    end
    return {
        fills = fills,
        bg = page,
        line = night and { 235, 235, 235 } or { 0, 0, 0 },
        night = night,
    }
end

---------------------------------------------------------------------------
-- Drawing helpers
---------------------------------------------------------------------------

local function now()
    local ok, socket = pcall(require, "socket")
    if ok and socket and socket.gettime then return socket.gettime() end
    return os.time()
end

local function clamp(n, lo, hi) return math.max(lo, math.min(hi, n)) end

local Canvas = {}
Canvas.__index = Canvas

local function newPainter(bb)
    local color_enabled = false
    if Screen and type(Screen.isColorEnabled) == "function" then
        local ok, value = pcall(Screen.isColorEnabled, Screen)
        color_enabled = ok and value == true
    end
    return setmetatable({ bb = bb, color = color_enabled, cache = {} }, Canvas)
end

function Canvas:colorOf(rgb)
    local key = rgb[1] * 65536 + rgb[2] * 256 + rgb[3]
    local cached = self.cache[key]
    if cached then return cached end
    local value
    if self.color and Blitbuffer.ColorRGB32 then
        local ok, c = pcall(Blitbuffer.ColorRGB32, rgb[1], rgb[2], rgb[3], 255)
        if ok then value = c end
    end
    if not value then
        local gray = math.floor(luma(rgb))
        value = Blitbuffer.Color8 and Blitbuffer.Color8(gray) or Blitbuffer.COLOR_GRAY
    end
    self.cache[key] = value
    return value
end

function Canvas:rect(x, y, w, h, color)
    if w < 1 or h < 1 then return end
    local bb = self.bb
    if self.color and bb.paintRectRGB32 then return bb:paintRectRGB32(x, y, w, h, color) end
    return bb:paintRect(x, y, w, h, color)
end

--- Trapezoid with horizontal top/bottom edges, rounded corners (radius `rad`),
-- clipped to the rows [min_y, max_y]. `top`/`bottom` are y values, `hw_*` the
-- half widths at those edges.
function Canvas:trapezoid(cx, top, bottom, hw_top, hw_bottom, color, rad, min_y, max_y)
    local height = bottom - top
    if height < 1 then return end
    local first = math.max(min_y, math.floor(top + .5))
    local last = math.min(max_y, math.floor(bottom - .5))
    rad = math.min(rad or 0, height / 2, math.min(hw_top, hw_bottom))
    for row = first, last do
        local from_top = row + .5 - top
        local frac = from_top / height
        local half = hw_top + (hw_bottom - hw_top) * frac
        local edge = math.min(from_top, bottom - (row + .5))
        if rad > 0 and edge < rad then
            local dy = rad - edge
            half = half - (rad - math.sqrt(math.max(0, rad * rad - dy * dy)))
        end
        local left = math.floor(cx - half + .5)
        local width = math.floor(cx + half + .5) - left
        self:rect(left, row, width, 1, color)
    end
end

function Canvas:disc(cx, cy, radius, color, min_y, max_y)
    local first = math.max(min_y, math.ceil(cy - radius))
    local last = math.min(max_y, math.floor(cy + radius))
    local r2 = radius * radius
    for row = first, last do
        local dy = row + .5 - cy
        local half = math.sqrt(math.max(0, r2 - dy * dy))
        local left = math.floor(cx - half + .5)
        self:rect(left, row, math.floor(cx + half + .5) - left, 1, color)
    end
end

local function safeFace(name, size)
    size = math.max(8, math.floor(size or 12))
    for _ = 1, 8 do
        local ok, face = pcall(Font.getFace, Font, name, size)
        if ok and face then return face end
        size = math.max(8, math.floor(size * .8))
    end
    return Font:getFace("smallinfofont", 12)
end


-- Name auf der Karte: erst Schrift verkleinern, dann auf hoechstens zwei Zeilen
-- umbrechen. Vorher stand fuer den Namen nur ca. 2-3 Zeichen Platz ("A...").
local function measureText(text, size)
    local w = TextWidget:new{ text = text, face = safeFace("cfont", size), bold = true, padding = 0 }
    local d = w:getSize()
    if w.free then pcall(w.free, w) end
    return d.w
end

local function layoutLabel(text, max_size, min_size, width)
    text = tostring(text or "")
    local size = max_size
    while size >= min_size do
        if measureText(text, size) <= width then return { text }, size end
        size = size - math.max(1, math.floor(size * 0.08))
    end
    size = math.max(min_size, math.floor(max_size * 0.85))
    while size >= min_size do
        local lines, cur = {}, ""
        for word in text:gmatch("%S+") do
            local try = cur == "" and word or (cur .. " " .. word)
            if cur == "" or measureText(try, size) <= width then cur = try
            else lines[#lines + 1] = cur; cur = word end
        end
        if cur ~= "" then lines[#lines + 1] = cur end
        local fits = #lines <= 2
        for _, line in ipairs(lines) do if measureText(line, size) > width then fits = false end end
        if fits and #lines > 0 then return lines, size end
        size = size - 1
    end
    return { text }, min_size -- allerletzter Ausweg: TextWidget kuerzt mit "..."
end

---------------------------------------------------------------------------
-- The widget
---------------------------------------------------------------------------

local CardsWidget = InputContainer:extend{
    appdock = nil, home = nil, apps = nil,
    width = nil, height = nil,
    top = 0,                  -- height of the status strip above the field
    pos = 1,                  -- float card position (1 = first app)
    icon_builder = nil,       -- function(app, size, ink) -> widget | nil
    colors = nil,             -- Cards3D.themeColors()
    float_mode = "settle",
}

local TICK = 0.045            -- frame interval while flipping
local FLOAT_TICK = 0.11       -- frame interval while only floating
local SETTLE_FLOAT = 1.7      -- seconds of floating after a flip
local SPRING_K, SPRING_C = 95, 18
local FOG = { 0, .16, .32, .46, .58 }

function CardsWidget:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.apps = self.apps or {}
    self.count = #self.apps
    self.colors = self.colors or Cards3D.themeColors(self.appdock)
    self.low = lowPower(self.appdock)
    self.tick = self.low and 0.085 or TICK
    self.pos = clamp(tonumber(self.pos) or 1, 1, math.max(1, self.count))
    self.target = math.floor(self.pos + .5)
    self.vel = 0

    -- Layout: the stack sits between two round arrow buttons. The bottom edge
    -- stays free for the homescreen's "recent apps" swipe.
    local bottom_free = scale(86)
    self.btn_r = scale(27)
    local field_top = self.top + scale(6)
    local field_bottom = self.height - bottom_free
    self.up_cy = field_top + self.btn_r + scale(4)
    self.down_cy = field_bottom - self.btn_r - scale(4)
    self.cx0 = self.width / 2
    self.cy0 = (self.up_cy + self.down_cy) / 2
    local room = (self.down_cy - self.up_cy) - self.btn_r * 2
    local cw = math.min(self.width * 0.76, room / 2.3 * 1.34)
    self.cw = math.floor(cw)
    self.ch = math.floor(math.min(cw / 1.34, room / 2.3))
    self.F = self.ch * 3.0              -- camera distance
    self.z1 = self.ch * 1.3              -- depth of the neighbours
    self.Y = self.ch * 0.88              -- spacing between cards (world)
    self.float_amp = scale(7)
    self.gap_px = self.Y * (self.F / (self.F + self.z1))

    self.faces = {}
    self.face_stamp = 0
    self.face_count = 0
    self.hits = {}
    self.animating = false
    self._phase, self._env = 0, 0

    local function field()
        return Geom:new{ x = self.dimen.x, y = self.dimen.y + self.top, w = self.width, h = self.height - self.top }
    end
    local function swipeField()
        local g = field()
        g.h = math.max(1, g.h - bottom_free + scale(10))
        return g
    end
    self.ges_events = {
        TouchCards = { GestureRange:new{ ges = "touch", range = field } },
        TapCards = { GestureRange:new{ ges = "tap", range = field } },
        HoldCards = { GestureRange:new{ ges = "hold", range = field } },
        PanCards = { GestureRange:new{ ges = "pan", range = swipeField } },
        PanReleaseCards = { GestureRange:new{ ges = "pan_release", range = swipeField } },
        SwipeCards = { GestureRange:new{ ges = "swipe", range = swipeField } },
    }

    -- Floating intro once per homescreen: the cards drift in softly.
    if self.float_mode ~= "off" and self.count > 0 and self.home and not self.home._cards_intro_done then
        self.home._cards_intro_done = true
        self:_floatFor(SETTLE_FLOAT)
        UIManager:scheduleIn(0.35, function() if not self._dead then self:_schedule() end end)
    elseif self.float_mode == "always" and self.count > 0 then
        UIManager:scheduleIn(0.6, function() if not self._dead then self:_schedule() end end)
    end
end

function CardsWidget:_region()
    return Geom:new{ x = self.dimen.x, y = self.dimen.y + self.top, w = self.width, h = self.height - self.top }
end

function CardsWidget:_dirty(mode)
    UIManager:setDirty(self.home or self, mode, self:_region())
end

---------------------------------------------------------------------------
-- Card faces (icon + name), cached per app, size step and fog level
---------------------------------------------------------------------------

function CardsWidget:_face(app, q, level, fill, ink, canvas, fw, fh)
    local key = tostring(app.id) .. ":" .. q .. ":" .. level
    local entry = self.faces[key]
    if entry == nil then
        local bb
        local ok = pcall(function()
            local screen_bb = Screen.bb
            bb = Blitbuffer.new(fw, fh, screen_bb and screen_bb:getType() or Blitbuffer.TYPE_BBRGB32)
            newPainter(bb):rect(0, 0, fw, fh, canvas:colorOf(fill))
            local pad = math.floor(fh * 0.12)
            local icon_size = math.floor(fh * 0.56)
            local ix, iy = pad, math.floor((fh - icon_size) / 2)
            local widget = self.icon_builder and self.icon_builder(app, icon_size, canvas:colorOf(ink)) or nil
            if widget then
                local dims = widget.getSize and widget:getSize() or { w = icon_size, h = icon_size }
                widget:paintTo(bb, ix + math.floor((icon_size - (dims.w or icon_size)) / 2),
                    iy + math.floor((icon_size - (dims.h or icon_size)) / 2))
                if widget.free then pcall(widget.free, widget) end
            else
                -- No logo: a round badge with the initial.
                local painter = newPainter(bb)
                painter:disc(ix + icon_size / 2, iy + icon_size / 2, icon_size * .44, canvas:colorOf(ink), 0, fh - 1)
                local letter = TextWidget:new{
                    text = (app.title or "?"):sub(1, 1):upper(), face = safeFace("cfont", icon_size * .5),
                    fgcolor = canvas:colorOf(fill), bold = true, padding = 0,
                }
                local d = letter:getSize()
                letter:paintTo(bb, ix + math.floor((icon_size - d.w) / 2), iy + math.floor((icon_size - d.h) / 2))
                if letter.free then pcall(letter.free, letter) end
            end
            local text_x = ix + icon_size + pad
            local text_w = fw - text_x - math.floor(pad * 0.7)
            if text_w > 8 then
                local name = tostring(app.title or app.id or "")
                local lines, size = layoutLabel(name, fh * 0.24, math.max(9, fh * 0.14), text_w)
                local widgets, total = {}, 0
                for _, line in ipairs(lines) do
                    local label = TextWidget:new{
                        text = line, face = safeFace("cfont", size),
                        fgcolor = canvas:colorOf(ink), bold = true, max_width = text_w, padding = 0,
                    }
                    widgets[#widgets + 1] = label
                    total = total + label:getSize().h
                end
                local ty = math.floor((fh - total) / 2)
                for _, label in ipairs(widgets) do
                    label:paintTo(bb, text_x, ty)
                    ty = ty + label:getSize().h
                    if label.free then pcall(label.free, label) end
                end
            end
        end)
        if not ok and bb then bb:free(); bb = nil end
        entry = { bb = bb or false }
        self.faces[key] = entry
        self.face_count = self.face_count + 1
    end
    entry.stamp = self.face_stamp
    return entry.bb or nil
end

-- Keeps the face cache small: faces unused in the last paint are freed once
-- the cache grows past a limit.
function CardsWidget:_trimFaces()
    if self.face_count <= 40 then return end
    for key, entry in pairs(self.faces) do
        if entry.stamp ~= self.face_stamp then
            if entry.bb and entry.bb.free then pcall(entry.bb.free, entry.bb) end
            self.faces[key] = nil
            self.face_count = self.face_count - 1
        end
    end
end

---------------------------------------------------------------------------
-- Projection and painting
---------------------------------------------------------------------------

-- d: signed card distance from the front; i: card index (float phase).
function CardsWidget:_quad(d, i)
    local ch, cw, F = self.ch, self.cw, self.F
    local ad = math.abs(d)
    local zc = self.z1 * ad ^ 1.15
    local env, phase = self._env or 0, self._phase or 0
    local hover = scale(5) + self.float_amp * math.sin(phase + i * 1.37) * env
    local k = clamp(d, -1.25, 1.25) * 0.36 + 0.035 * math.sin(phase * .7 + i * 2.1) * env
    local cs = math.sqrt(1 - k * k)
    local function project(local_y)
        local z = zc + local_y * k
        local p = F / (F + z)
        return self.cy0 + (d * self.Y + local_y * cs - hover) * p, p
    end
    local yt, pt = project(-ch / 2)
    local yb, pb = project(ch / 2)
    local pc = F / (F + zc)
    return {
        yt = yt, yb = yb, hwt = cw / 2 * pt, hwb = cw / 2 * pb, pc = pc,
        cx = self.cx0 + math.sin(phase * .5 + i * 1.9) * scale(3) * env,
        hover = hover,
    }
end

local function mixRgb(rgb, bg, f) return blend(bg, rgb, f) end -- f = share of bg

function CardsWidget:_paintTunnel(canvas, x, y, min_y, max_y)
    -- Light gray frames: they give depth without competing with the cards.
    local line = canvas:colorOf(blend(self.colors.line, self.colors.bg, self.colors.night and .26 or .20))
    local thick = math.max(2, scale(2))
    local zstep = self.ch * 0.85
    local frac = (self.pos - 1) % 1
    local area_h = self.height - self.top
    for k = 0, 4 do
        local z = (k - frac) * zstep + zstep * 0.2
        local p = self.F / (self.F + z)
        if p > 0.18 then
            local w, h = self.width * 0.97 * p, area_h * 0.93 * p
            local left, right = x + self.cx0 - w / 2, x + self.cx0 + w / 2
            local top = y + self.top + area_h / 2 - h / 2
            local bottom = top + h
            -- Horizontal edges, then vertical edges, all clipped to the field.
            for _, ey in ipairs({ top, bottom }) do
                local row = math.floor(ey)
                if row >= min_y and row + thick - 1 <= max_y then
                    local l = math.max(x, math.floor(left))
                    local r = math.min(x + self.width, math.floor(right))
                    canvas:rect(l, row, r - l, thick, line)
                end
            end
            local t0, t1 = math.max(min_y, math.floor(top)), math.min(max_y, math.floor(bottom))
            for _, ex in ipairs({ left, right }) do
                local col = math.floor(ex)
                if col >= x and col + thick <= x + self.width then
                    canvas:rect(col, t0, thick, t1 - t0, line)
                end
            end
        end
    end
end

function CardsWidget:_paintArrow(canvas, cx, cy, up, enabled, min_y, max_y)
    local r = self.btn_r
    local ring = math.max(2, scale(3))
    local line = canvas:colorOf(self.colors.line)
    canvas:disc(cx, cy, r, line, min_y, max_y)
    canvas:disc(cx, cy, r - ring, canvas:colorOf(self.colors.bg), min_y, max_y)
    local ink = enabled and line or canvas:colorOf(blend(self.colors.line, self.colors.bg, .35))
    local a = math.floor(r * 0.46)
    local stroke = math.max(3, scale(4))
    -- Chevron: two strokes meeting at the tip (up = "^", down = "v").
    local tip = up and (cy - a * 0.5) or (cy + a * 0.5)
    for step = 0, a do
        local row = math.floor((up and tip + step * 0.95 or tip - step * 0.95) - stroke / 2)
        canvas:rect(math.floor(cx - step - stroke / 2), row, stroke, stroke, ink)
        canvas:rect(math.floor(cx + step - stroke / 2), row, stroke, stroke, ink)
    end
end

function CardsWidget:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local canvas = newPainter(bb)
    local colors = self.colors
    canvas:rect(x, y, self.width, self.height, canvas:colorOf(colors.bg))
    local min_y, max_y = y + self.top, y + self.height - 1
    self.hits = {}
    if self.count == 0 then return end

    if not (self.low and self.animating) then self:_paintTunnel(canvas, x, y, min_y, max_y) end

    local visible = {}
    for index = 1, self.count do
        local d = index - self.pos
        if math.abs(d) <= (self.low and self.animating and 1.7 or 2.6) then visible[#visible + 1] = { index = index, d = d } end
    end
    table.sort(visible, function(a, b)
        local da, db = math.abs(a.d), math.abs(b.d)
        if da ~= db then return da > db end
        return a.index < b.index
    end)

    self.face_stamp = self.face_stamp + 1
    local line = canvas:colorOf(colors.line)
    local shadow_rgb = blend(colors.line, colors.bg, colors.night and .30 or .22)
    for _, item in ipairs(visible) do
        local app = self.apps[item.index]
        local quad = self:_quad(item.d, item.index)
        local cx = x + quad.cx
        local yt, yb = y + quad.yt, y + quad.yb
        local ring = math.max(2, math.floor(scale(4) * quad.pc + .5))
        local rad = scale(28) * quad.pc
        local level = math.floor(math.min(math.abs(item.d), 2.5) * 1.6 + .5)
        local base = colors.fills[(item.index - 1) % #colors.fills + 1]
        local fill = mixRgb(base, colors.bg, FOG[level + 1] or FOG[#FOG])
        local ink = luma(fill) > 150 and { 0, 0, 0 } or { 255, 255, 255 }

        -- Shadow: the higher the card hovers, the further it falls.
        local drop = scale(9) * quad.pc + quad.hover * 0.9 * quad.pc
        canvas:trapezoid(cx + scale(2), yt + drop, yb + drop, quad.hwt - ring, quad.hwb - ring,
            canvas:colorOf(shadow_rgb), rad, min_y, max_y)
        canvas:trapezoid(cx, yt - ring, yb + ring, quad.hwt + ring, quad.hwb + ring, line, rad + ring, min_y, max_y)
        canvas:trapezoid(cx, yt, yb, quad.hwt, quad.hwb, canvas:colorOf(fill), rad, min_y, max_y)

        local q = math.max(1, math.floor(quad.pc * 10 + .5))
        local fw = math.floor(self.cw * q / 10 * 0.90)
        local fh = math.floor(self.ch * q / 10 * 0.74)
        if fw >= 24 and fh >= 16 then
            local face = self:_face(app, q, level, fill, ink, canvas, fw, fh)
            if face then
                local fx = math.floor(cx - fw / 2)
                local fy = math.floor((yt + yb) / 2 - fh / 2)
                local skip = math.max(0, min_y - fy)
                local rows = math.min(fh - skip, max_y - (fy + skip) + 1)
                if rows > 0 then bb:blitFrom(face, fx, fy + skip, 0, skip, fw, rows) end
            end
        end
        self.hits[#self.hits + 1] = {
            index = item.index,
            x0 = cx - math.max(quad.hwt, quad.hwb), x1 = cx + math.max(quad.hwt, quad.hwb),
            y0 = yt, y1 = yb,
        }
    end
    self:_trimFaces()

    -- Round arrow buttons (previous above, next below).
    local round_pos = math.floor(self.pos + .5)
    local bx = x + self.cx0
    self.up_hit = { cx = bx, cy = y + self.up_cy, r = self.btn_r * 1.5 }
    self.down_hit = { cx = bx, cy = y + self.down_cy, r = self.btn_r * 1.5 }
    self:_paintArrow(canvas, bx, y + self.up_cy, true, round_pos > 1, min_y, max_y)
    self:_paintArrow(canvas, bx, y + self.down_cy, false, round_pos < self.count, min_y, max_y)

    if self.animating and canvas.color then
        pcall(Dither.apply, bb, { x = x, y = y + self.top, w = self.width, h = self.height - self.top })
    end
end

---------------------------------------------------------------------------
-- Motion: spring towards the target card, plus floating
---------------------------------------------------------------------------

function CardsWidget:_floatFor(seconds)
    if self.float_mode == "off" then return end
    self._float_until = math.max(self._float_until or 0, now() + seconds)
end

function CardsWidget:_covered()
    -- Another full-screen widget (an app) on top: do not repaint behind it.
    if type(UIManager.getTopmostVisibleWidget) ~= "function" then return false end
    local ok, top = pcall(UIManager.getTopmostVisibleWidget, UIManager)
    return ok and top ~= nil and top ~= self.home
end

function CardsWidget:_tick()
    self._scheduled = false
    if self._dead or self.dragging then return end
    local t = now()
    local dt = clamp(t - (self._last_t or t), 0.02, 0.3)
    self._last_t = t
    local springing = self.mode == "spring"
    -- Safety: a spring never runs longer than 1.6 s; then it snaps.
    if springing and self._spring_t0 and t - self._spring_t0 > 1.6 then
        self.pos, self.vel, self.mode = self.target, 0, nil
        springing = false
    end
    if springing then
        -- Fixed small sub-steps: the E-Ink frame time is long and uneven, and
        -- one big Euler step with this spring overshoots wildly (the stack
        -- would swing past the target and back).
        local steps = math.max(1, math.ceil(dt / 0.012))
        local h = dt / steps
        for _ = 1, steps do
            local diff = self.target - self.pos
            self.vel = clamp(self.vel + (SPRING_K * diff - SPRING_C * self.vel) * h, -14, 14)
            self.pos = self.pos + self.vel * h
        end
        self.pos = clamp(self.pos, 0.55, self.count + 0.45)
        if math.abs(self.target - self.pos) < 0.004 and math.abs(self.vel) < 0.03 then
            self.pos, self.vel, self.mode = self.target, 0, nil
            springing = false
            self:_floatFor(SETTLE_FLOAT)
        end
    end
    -- Floating envelope: 1 while the float time lasts, easing out at its end.
    local env = 0
    if self.float_mode == "always" then
        env = 1
    elseif self.float_mode == "settle" and self._float_until then
        env = clamp((self._float_until - t) / 0.8, 0, 1)
    end
    if env > 0 or springing then self._phase = (self._phase or 0) + dt * 2.6 end
    local floating = env > 0
    self._env = env
    if springing or floating then
        if self.float_mode == "always" and not springing and self:_covered() then
            self._scheduled = true
            UIManager:scheduleIn(1.0, self._runner)
            return
        end
        self.animating = true
        self:_dirty("fast")
        self._scheduled = true
        UIManager:scheduleIn(springing and (self.tick or TICK) or FLOAT_TICK, self._runner)
    else
        self:_finish()
    end
end

function CardsWidget:_schedule()
    if self._dead or self._scheduled then return end
    if not self._runner then self._runner = function() self:_tick() end end
    self._scheduled = true
    self._last_t = now()
    self._spring_t0 = self._last_t
    UIManager:scheduleIn(self.tick or TICK, self._runner)
end

function CardsWidget:_cancel()
    if self._runner and self._scheduled then UIManager:unschedule(self._runner) end
    self._scheduled = false
    self.mode = nil
end

-- Motion is over: one clean full-color repaint without the dither.
function CardsWidget:_finish()
    local was = self.animating
    self.animating = false
    self.dragging = false
    self.mode = nil
    self._env = 0
    if was then self:_dirty("ui") end
    if self.home then self.home._cards_pos = self.pos end
end

function CardsWidget:stop()
    self._dead = true
    self:_cancel()
    if self.home then self.home._cards_pos = self.pos end
    for key, entry in pairs(self.faces or {}) do
        if entry.bb and entry.bb.free then pcall(entry.bb.free, entry.bb) end
        self.faces[key] = nil
    end
    self.face_count = 0
end

function CardsWidget:onCloseWidget() self:stop() end

--- Flips by `step` cards (+1 = next / lower card). Returns false at the ends.
function CardsWidget:flip(step)
    if self.count == 0 then return false end
    -- Debounce: contact bounce or a stuck key must not queue several cards.
    local t = now()
    if self._last_flip and t - self._last_flip < 0.18 then return false end
    self._last_flip = t
    local from = self.mode == "spring" and self.target or math.floor(self.pos + .5)
    local target = clamp(from + step, 1, self.count)
    if target == from then return false end
    self:flipTo(target)
    return true
end

function CardsWidget:flipTo(index)
    self.target = clamp(index, 1, self.count)
    self.mode = "spring"
    self._spring_t0 = now()
    self.animating = true
    self:_schedule()
end

---------------------------------------------------------------------------
-- Gestures
---------------------------------------------------------------------------

function CardsWidget:onTouchCards(_, ges)
    -- Touching during a flip catches the stack where it is.
    if self.mode then
        self:_cancel()
        self.target = clamp(math.floor(self.pos + .5), 1, self.count)
        self.vel = 0
        self.mode = "spring"
        self:_schedule()
    end
    self._samples = { { t = now(), y = ges and ges.pos and ges.pos.y or 0 } }
    self._last_y = ges and ges.pos and ges.pos.y or nil
    self._panned = false
    return false
end

function CardsWidget:onPanCards(_, ges)
    if not (ges and ges.pos) then return true end
    local py = ges.pos.y
    local dy = py - (self._last_y or py)
    self._last_y = py
    if dy == 0 then return true end
    self._panned = true
    self.dragging = true
    self:_cancel()
    local pos = self.pos - dy / self.gap_px
    if pos < 1 or pos > self.count then pos = self.pos - dy / self.gap_px * 0.45 end
    self.pos = clamp(pos, 0.6, self.count + 0.4)
    local samples = self._samples or {}
    samples[#samples + 1] = { t = now(), y = py }
    if #samples > 6 then table.remove(samples, 1) end
    self._samples = samples
    self.animating = true
    self._env = 0
    self:_dirty("fast")
    return true
end

function CardsWidget:_release(extra_velocity)
    self.dragging = false
    local velocity = extra_velocity or 0 -- px/s, positive = finger moves down
    if not extra_velocity then
        local samples = self._samples or {}
        local first, last = samples[1], samples[#samples]
        for _, sample in ipairs(samples) do
            if last and last.t - sample.t <= 0.15 then first = sample; break end
        end
        if first and last and last.t - first.t > 0.01 then
            velocity = (last.y - first.y) / (last.t - first.t)
        end
    end
    local v = clamp(-velocity / self.gap_px, -9, 9) -- cards per second
    local target = math.floor(self.pos + v * 0.2 + (v >= 0 and .5 or -.5))
    local rounded = math.floor(self.pos + .5)
    target = clamp(target, rounded - 3, rounded + 3)
    self.target = clamp(target, 1, self.count)
    self.vel = clamp(v * 0.6, -6, 6)
    self.mode = "spring"
    self.animating = true
    self:_schedule()
end

function CardsWidget:onPanReleaseCards()
    if not self._panned then return false end
    self._panned = false
    self:_release()
    return true
end

function CardsWidget:onSwipeCards(_, ges)
    -- Without pan events (some touch drivers) a vertical swipe flips instead.
    if self._panned or self.dragging then return true end
    local direction = ges and ges.direction
    if direction == "north" then self:flip(1) elseif direction == "south" then self:flip(-1) end
    return true
end

local function inCircle(hit, pos)
    if not hit then return false end
    local dx, dy = pos.x - hit.cx, pos.y - hit.cy
    return dx * dx + dy * dy <= hit.r * hit.r
end

function CardsWidget:_hit(pos)
    for index = #self.hits, 1, -1 do
        local hit = self.hits[index]
        if pos.x >= hit.x0 and pos.x <= hit.x1 and pos.y >= hit.y0 and pos.y <= hit.y1 then return hit.index end
    end
end

function CardsWidget:onTapCards(_, ges)
    if not (ges and ges.pos) then return true end
    if inCircle(self.up_hit, ges.pos) then self:flip(-1); return true end
    if inCircle(self.down_hit, ges.pos) then self:flip(1); return true end
    local index = self:_hit(ges.pos)
    if not index then return true end
    if math.abs(index - self.pos) > 0.45 then
        self:flipTo(index)
        return true
    end
    local app = self.apps[index]
    if app.is_group and self.home then
        self.home:showAppGroup(app)
    else
        self.appdock:launchApp(app, self.home)
    end
    return true
end

function CardsWidget:onHoldCards(_, ges)
    if not (ges and ges.pos) then return true end
    local index = self:_hit(ges.pos)
    local app = index and self.apps[index]
    if app and self.appdock.showManager then self.appdock:showManager(self.home, app) end
    return true
end

Cards3D.Widget = CardsWidget

return Cards3D
