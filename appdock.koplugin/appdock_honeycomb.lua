--[[--
AppDock Homescreen type: "Klassisch" (the normal grid) or "Wabenform".

Wabenform shows the pinned apps as round bubbles in a honeycomb, like many
smartwatches do. Rules of this view:

  * No texts: apps are only a colored circle with their logo.
  * Every app gets its own color (golden-angle hue steps, stable per app set).
  * Scrolling is animated: finger drag, fling with friction, then a soft snap
    onto a row. Bubbles near the middle of the screen are large, bubbles near
    the edges shrink (fisheye), so the field seems to bulge toward you.
  * Every animated frame runs through the 8-color Bayer dither
    (appdock_dither.lua), so the color E-Ink panel can refresh it with the
    fast waveform. When the motion stops, one clean full-color frame follows.

Settings: settings.homescreen = { type = "classic" | "honeycomb" | "cards3d" }.
The "cards3d" type lives in appdock_cards3d.lua; its choice is made here, in
the same Settings row, so all homescreen types share one picker.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Dither = require("appdock_dither")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")

local Screen = Device.screen
local function scale(n) return Screen:scaleBySize(n) end

local Honeycomb = {}

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

local STRINGS = {
    en = {
        cat_title = "Homescreen", cat_sub = "Layout, honeycomb",
        sec = "Homescreen",
        type_title = "Homescreen type",
        type_sub = "Currently: %s · tap to change",
        type_classic = "Classic", type_honeycomb = "Honeycomb", type_cards3d = "3D cards",
        pick = "Choose homescreen type",
    },
    de = {
        cat_title = "Homescreen", cat_sub = "Layout, Wabenform",
        sec = "Homescreen",
        type_title = "Homescreen-Typ",
        type_sub = "Aktuell: %s · zum Ändern tippen",
        type_classic = "Klassisch", type_honeycomb = "Wabenform", type_cards3d = "3D-Karten",
        pick = "Homescreen-Typ wählen",
    },
}

function Honeycomb.t(appdock, key, ...)
    local settings = appdock and appdock.settings or {}
    local tbl = STRINGS[settings.language == "de" and "de" or "en"]
    local text = tbl[key]
    if text == nil then text = STRINGS.en[key] end
    if text == nil then return key end
    if select("#", ...) > 0 then return string.format(text, ...) end
    return text
end

function Honeycomb.config(appdock)
    local settings = appdock.settings
    settings.homescreen = type(settings.homescreen) == "table" and settings.homescreen or {}
    local cfg = settings.homescreen
    if cfg.type ~= "honeycomb" and cfg.type ~= "cards3d" then cfg.type = "classic" end
    return cfg
end

function Honeycomb.isEnabled(appdock)
    if not appdock or not appdock.settings then return false end
    if appdock.isSimpleModeEnabled and appdock:isSimpleModeEnabled("homescreen") then return false end
    return Honeycomb.config(appdock).type == "honeycomb"
end

function Honeycomb.setType(appdock, kind)
    Honeycomb.config(appdock).type = (kind == "honeycomb" or kind == "cards3d") and kind or "classic"
    if type(appdock._saveSettings) == "function" then pcall(appdock._saveSettings, appdock) end
    local home = appdock._home_screen
    if home then
        home.page = 1
        home.edit_mode = false
        if type(home.build) == "function" then pcall(home.build, home) end
    end
end

local function choiceDialog(title, options, appdock)
    -- Inside Settings the choice opens as its own settings page.
    local manager = appdock and appdock.dapp_manager
    if manager and manager.showChoicePage then
        local page_options = {}
        for index, option in ipairs(options) do
            page_options[index] = { id = index, text = option.text, checked = option.checked }
        end
        if manager:showChoicePage(title, page_options, function(index) options[index].pick() end) then return end
    end
    local ok, Dialogs = pcall(require, "appdock_dialogs")
    local ButtonDialog = ok and Dialogs.ButtonDialog or require("ui/widget/buttondialog")
    local dialog
    local rows = {}
    for _, option in ipairs(options) do
        rows[#rows + 1] = { { radio = true, checked = option.checked == true, text = option.text, callback = function()
            UIManager:close(dialog)
            option.pick()
        end } }
    end
    dialog = ButtonDialog:new{ title = title, buttons = rows }
    UIManager:show(dialog)
end

--- Rows of the homescreen type (shown in InkUI Manager).
function Honeycomb.typeRows(appdock, context)
    local function t(key, ...) return Honeycomb.t(appdock, key, ...) end
    local function rebuild() if context and context.requestRebuild then context.requestRebuild("ui") end end
    local kind = Honeycomb.config(appdock).type
    local rows = {
        { section = t("sec"), title = t("type_title"), icon = "appdock", show_state = false,
            subtitle = t("type_sub", t("type_" .. kind)),
            callback = function()
                choiceDialog(t("pick"), {
                    { text = t("type_classic"), checked = kind == "classic", pick = function() Honeycomb.setType(appdock, "classic"); rebuild() end },
                    { text = t("type_honeycomb"), checked = kind == "honeycomb", pick = function() Honeycomb.setType(appdock, "honeycomb"); rebuild() end },
                    { text = t("type_cards3d"), checked = kind == "cards3d", pick = function() Honeycomb.setType(appdock, "cards3d"); rebuild() end },
                }) -- plain dialog: we are not inside Settings
            end },
    }
    if kind == "cards3d" then
        local ok, Cards = pcall(require, "appdock_cards3d")
        if ok and Cards and Cards.settingsRows then
            for _, row in ipairs(Cards.settingsRows(appdock, context, function(title, options) choiceDialog(title, options) end)) do rows[#rows + 1] = row end
        end
    end
    return rows
end

--- Rows of the Settings category "Homescreen".
function Honeycomb.settingsRows(appdock, context)
    local rows = {}
    local ok_fx, Effects = pcall(require, "appdock_effects")
    if ok_fx and Effects and Effects.settingsRows then
        for _, row in ipairs(Effects.settingsRows(appdock, context)) do rows[#rows + 1] = row end
    end
    return rows
end

---------------------------------------------------------------------------
-- Colors
---------------------------------------------------------------------------

local function hsvToRgb(h, s, v)
    h = (h % 1) * 6
    local i = math.floor(h)
    local f = h - i
    local p, q, t = v * (1 - s), v * (1 - s * f), v * (1 - s * (1 - f))
    local r, g, b
    if i == 0 then r, g, b = v, t, p
    elseif i == 1 then r, g, b = q, v, p
    elseif i == 2 then r, g, b = p, v, t
    elseif i == 3 then r, g, b = p, q, v
    elseif i == 4 then r, g, b = t, p, v
    else r, g, b = v, p, q end
    return { math.floor(r * 255 + .5), math.floor(g * 255 + .5), math.floor(b * 255 + .5) }
end

--- One distinct color per app. Hues step by the golden angle, so neighbours in
-- the list never look alike; saturation/value rotate through three variants
-- so that even long lists keep every color different.
function Honeycomb.assignColors(apps)
    local ids = {}
    for _, app in ipairs(apps) do ids[#ids + 1] = tostring(app.id) end
    table.sort(ids)
    local variants = { { .72, .93 }, { .52, .84 }, { .86, .70 } }
    local colors = {}
    for index, id in ipairs(ids) do
        local variant = variants[(index - 1) % #variants + 1]
        colors[id] = hsvToRgb(0.07 + (index - 1) * 0.61803398875, variant[1], variant[2])
    end
    return colors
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
        local luma = math.floor(0.299 * rgb[1] + 0.587 * rgb[2] + 0.114 * rgb[3])
        value = Blitbuffer.Color8 and Blitbuffer.Color8(luma) or Blitbuffer.COLOR_GRAY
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

--- Filled disc, clipped to the rows [min_y, max_y].
function Canvas:disc(cx, cy, radius, color, min_y, max_y)
    local top = math.max(min_y, math.ceil(cy - radius))
    local bottom = math.min(max_y, math.floor(cy + radius))
    local r2 = radius * radius
    for row = top, bottom do
        local dy = row + .5 - cy
        local half = math.sqrt(math.max(0, r2 - dy * dy))
        local left = math.floor(cx - half + .5)
        self:rect(left, row, math.floor(cx + half + .5) - left, 1, color)
    end
end

---------------------------------------------------------------------------
-- The widget
---------------------------------------------------------------------------

local HoneycombWidget = InputContainer:extend{
    appdock = nil, home = nil, apps = nil,
    width = nil, height = nil,
    top = 0,                  -- height of the status strip above the field
    scroll = 0,
    icon_builder = nil,       -- function(app, size, ink) -> widget | nil
    background = nil,         -- {r, g, b}
}

local LENS_MIN = 0.36
local MAX_FLING = 7000
local TICK = 0.045

function HoneycombWidget:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.apps = self.apps or {}
    self.colors = Honeycomb.assignColors(self.apps)
    self.cols = self.width >= 900 and 4 or 3
    local pitch = self.width / self.cols
    self.pitch = pitch
    self.base_r = math.floor(pitch * 0.5 * 0.93)
    self.row_pitch = pitch * 0.8660254
    -- Cells: wide rows (cols bubbles) alternate with narrow rows (cols-1).
    self.cells = {}
    local index, row = 1, 0
    while index <= #self.apps do
        local wide = row % 2 == 0
        local count = wide and self.cols or (self.cols - 1)
        for column = 1, count do
            if index > #self.apps then break end
            local cx = wide and pitch * (column - .5) or pitch * column
            self.cells[#self.cells + 1] = { app = self.apps[index], cx = cx, row = row }
            index = index + 1
        end
        row = row + 1
    end
    self.rows = row
    self.pad = math.floor(self.base_r * .25)
    self.first_y = self.top + self.pad + self.base_r
    self.content_h = self.first_y + math.max(0, self.rows - 1) * self.row_pitch + self.base_r + self.pad
    self.scroll_max = math.max(0, self.content_h - self.height)
    self.scroll = clamp(self.scroll or 0, 0, self.scroll_max)
    self.cx0 = self.width / 2
    self.cy0 = self.top + (self.height - self.top) / 2
    self.icons = {}
    self.hits = {}
    self.animating = false

    local function field() return Geom:new{ x = self.dimen.x, y = self.dimen.y + self.top, w = self.width, h = self.height - self.top } end
    local function swipeField()
        -- Keep the bottom edge free for the "recent apps" swipe of the homescreen.
        local g = field()
        g.h = math.max(1, g.h - scale(76))
        return g
    end
    self.ges_events = {
        TouchHoneycomb = { GestureRange:new{ ges = "touch", range = field } },
        TapHoneycomb = { GestureRange:new{ ges = "tap", range = field } },
        HoldHoneycomb = { GestureRange:new{ ges = "hold", range = field } },
        PanHoneycomb = { GestureRange:new{ ges = "pan", range = swipeField } },
        PanReleaseHoneycomb = { GestureRange:new{ ges = "pan_release", range = swipeField } },
        SwipeHoneycomb = { GestureRange:new{ ges = "swipe", range = swipeField } },
    }
end

-- Lens: size factor and position pull for a bubble at (px, py).
function HoneycombWidget:lens(px, py)
    local dx = (px - self.cx0) / (self.width / 2)
    local dy = (py - self.cy0) / ((self.height - self.top) / 2)
    local d = math.min(1.3, math.sqrt(dx * dx * 0.6 + dy * dy))
    local s = clamp(1 - 0.55 * (d / 1.3) ^ 1.5, LENS_MIN, 1)
    local pull = 0.86 + 0.14 * s
    return s, self.cx0 + (px - self.cx0) * pull, self.cy0 + (py - self.cy0) * pull
end

function HoneycombWidget:_region()
    return Geom:new{ x = self.dimen.x, y = self.dimen.y + self.top, w = self.width, h = self.height - self.top }
end

function HoneycombWidget:_icon(app, size, fill_rgb, ink_rgb, canvas)
    if size < 4 or not self.icon_builder then return nil end
    local key = tostring(app.id) .. ":" .. size
    local cached = self.icons[key]
    if cached ~= nil then return cached or nil end
    local bb
    local ok = pcall(function()
        local widget = self.icon_builder(app, size, canvas:colorOf(ink_rgb))
        if not widget then return end
        local screen_bb = Screen.bb
        bb = Blitbuffer.new(size, size, screen_bb and screen_bb:getType() or Blitbuffer.TYPE_BBRGB32)
        -- bb:fill() turns RGB colors gray on some buffer types; the RGB32 paint
        -- path is the one that already colors the circles correctly.
        newPainter(bb):rect(0, 0, size, size, canvas:colorOf(fill_rgb))
        local dims = widget.getSize and widget:getSize() or { w = size, h = size }
        widget:paintTo(bb, math.floor((size - (dims.w or size)) / 2), math.floor((size - (dims.h or size)) / 2))
        if widget.free then pcall(widget.free, widget) end
    end)
    if not ok and bb then bb:free(); bb = nil end
    self.icons[key] = bb or false
    return bb
end

function HoneycombWidget:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local canvas = newPainter(bb)
    local bg = self.background or { 255, 255, 255 }
    -- Pure white/black: the 8-color dither would speckle an off-white page.
    canvas:rect(x, y, self.width, self.height, canvas:colorOf(bg))
    local min_y, max_y = y + self.top, y + self.height - 1
    local visible = {}
    for _, cell in ipairs(self.cells) do
        local py = self.first_y + cell.row * self.row_pitch - self.scroll
        if py + self.base_r > self.top and py - self.base_r < self.height then
            local s, cx, cy = self:lens(cell.cx, py)
            visible[#visible + 1] = { cell = cell, s = s, cx = x + cx, cy = y + cy }
        end
    end
    table.sort(visible, function(a, b) return a.s < b.s end)
    self.hits = {}
    for _, item in ipairs(visible) do
        local app = item.cell.app
        local fill = self.colors[tostring(app.id)] or { 120, 120, 120 }
        local luma = 0.299 * fill[1] + 0.587 * fill[2] + 0.114 * fill[3]
        local ink = luma > 150 and { 0, 0, 0 } or { 255, 255, 255 }
        local radius = self.base_r * item.s
        local ring = math.max(2, math.floor(radius * .05))
        canvas:disc(item.cx, item.cy, radius, canvas:colorOf({ 0, 0, 0 }), min_y, max_y)
        canvas:disc(item.cx, item.cy, radius - ring, canvas:colorOf(fill), min_y, max_y)
        local q = math.max(1, math.floor(item.s * 10 + .5)) / 10
        local size = math.floor(self.base_r * 2 * q * 0.60)
        local icon = self:_icon(app, size, fill, ink, canvas)
        if icon then
            local ix, iy = math.floor(item.cx - size / 2), math.floor(item.cy - size / 2)
            -- Clip against the status strip at the top.
            local skip = math.max(0, min_y - iy)
            local rows = math.min(size - skip, max_y - (iy + skip) + 1)
            if rows > 0 then bb:blitFrom(icon, ix, iy + skip, 0, skip, size, rows) end
        else
            canvas:disc(item.cx, item.cy, math.max(2, radius * .16), canvas:colorOf(ink), min_y, max_y)
        end
        self.hits[#self.hits + 1] = { app = app, cx = item.cx, cy = item.cy, r = radius }
    end
    if self.animating then
        -- Every animation frame: 8 fast E-Ink colors only.
        pcall(Dither.apply, bb, { x = x, y = y + self.top, w = self.width, h = self.height - self.top })
    end
end

---------------------------------------------------------------------------
-- Scrolling physics
---------------------------------------------------------------------------

function HoneycombWidget:_dirty(mode)
    UIManager:setDirty(self.home or self, mode, self:_region())
end

function HoneycombWidget:_snapTarget(value)
    if self.scroll_max <= 0 then return 0 end
    local k = math.floor(value / self.row_pitch + .5)
    return clamp(k * self.row_pitch, 0, self.scroll_max)
end

-- One runner function, scheduled one tick at a time while a fling/snap runs.
function HoneycombWidget:_schedule()
    if self._dead then return end
    if not self._runner then
        self._runner = function()
            self._runner_scheduled = false
            if self._dead or self.dragging or not self.mode then return end
            local t = now()
            local dt = clamp(t - (self._last_t or t), 0.02, 0.12)
            self._last_t = t
            if self.mode == "fling" then
                self.scroll = self.scroll + self.velocity * dt
                self.velocity = self.velocity * math.exp(-3.4 * dt)
                if self.scroll < 0 or self.scroll > self.scroll_max then self.velocity = self.velocity * 0.55 end
                self.scroll = clamp(self.scroll, -self.base_r * .5, self.scroll_max + self.base_r * .5)
                if math.abs(self.velocity) < 90 then
                    self.mode = "snap"
                    self.target = self:_snapTarget(self.scroll)
                end
            elseif self.mode == "snap" then
                local diff = self.target - self.scroll
                self.scroll = self.scroll + diff * (1 - math.exp(-13 * dt))
                if math.abs(self.target - self.scroll) < 1 then
                    self.scroll = self.target
                    self.mode = nil
                end
            end
            if self.mode then
                self:_dirty("fast")
                self:_schedule()
            else
                self:_finish()
            end
        end
    end
    if self._runner_scheduled then return end
    self._runner_scheduled = true
    self._last_t = self._last_t or now()
    UIManager:scheduleIn(TICK, self._runner)
end

function HoneycombWidget:_cancel()
    if self._runner and self._runner_scheduled then UIManager:unschedule(self._runner) end
    self._runner_scheduled = false
    self.mode = nil
end

-- Motion is over: repaint once without the dither, in full color.
function HoneycombWidget:_finish()
    local was = self.animating
    self.animating = false
    self.dragging = false
    self.mode = nil
    if was then self:_dirty("ui") end
    if self.home then self.home._honeycomb_scroll = self.scroll end
end

function HoneycombWidget:stop()
    self._dead = true
    self:_cancel()
    if self.home then self.home._honeycomb_scroll = self.scroll end
    for key, bb in pairs(self.icons or {}) do
        if bb and bb.free then pcall(bb.free, bb) end
        self.icons[key] = nil
    end
end

function HoneycombWidget:onCloseWidget() self:stop() end

---------------------------------------------------------------------------
-- Gestures
---------------------------------------------------------------------------

function HoneycombWidget:onTouchHoneycomb(_, ges)
    if self.animating or self.mode then
        self:_cancel()
        self:_finish()
    end
    self._samples = { { t = now(), y = ges and ges.pos and ges.pos.y or 0 } }
    self._last_y = ges and ges.pos and ges.pos.y or nil
    self._panned = false
    return false -- the tap that may follow still has to arrive
end

function HoneycombWidget:onPanHoneycomb(_, ges)
    if not (ges and ges.pos) then return true end
    local py = ges.pos.y
    local last = self._last_y or py
    local dy = py - last
    self._last_y = py
    if dy == 0 then return true end
    self._panned = true
    self.dragging = true
    self:_cancel()
    local scroll = self.scroll - dy
    -- Rubber band at both ends.
    if scroll < 0 or scroll > self.scroll_max then scroll = self.scroll - dy * 0.45 end
    self.scroll = clamp(scroll, -self.base_r * .6, self.scroll_max + self.base_r * .6)
    local samples = self._samples or {}
    samples[#samples + 1] = { t = now(), y = py }
    if #samples > 6 then table.remove(samples, 1) end
    self._samples = samples
    self.animating = true
    self:_dirty("fast")
    return true
end

function HoneycombWidget:_release(extra_velocity)
    self.dragging = false
    local velocity = extra_velocity or 0
    if not extra_velocity then
        local samples = self._samples or {}
        local first, last = samples[1], samples[#samples]
        -- Only the final ~0.15 s of the drag counts.
        for _, sample in ipairs(samples) do
            if last and last.t - sample.t <= 0.15 then first = sample; break end
        end
        if first and last and last.t - first.t > 0.01 then
            velocity = -(last.y - first.y) / (last.t - first.t)
        end
    end
    velocity = clamp(velocity, -MAX_FLING, MAX_FLING)
    self._last_t = now()
    if math.abs(velocity) > 220 and self.scroll_max > 0 then
        self.mode, self.velocity = "fling", velocity
    else
        self.mode, self.target = "snap", self:_snapTarget(self.scroll)
    end
    self.animating = true
    self:_schedule()
end

function HoneycombWidget:onPanReleaseHoneycomb()
    if not self._panned then return false end
    self._panned = false
    self:_release()
    return true
end

function HoneycombWidget:onSwipeHoneycomb(_, ges)
    -- Normally pan/pan_release handle the gesture. Without pan events (some
    -- touch drivers) a swipe flings the field instead.
    if self._panned or self.mode or self.dragging then return true end
    local direction = ges and ges.direction
    if direction == "north" or direction == "south" then
        local v = tonumber(ges.distance) and ges.distance * 6 or 2200
        self:_release(direction == "north" and v or -v)
    end
    return true
end

function HoneycombWidget:_hit(pos)
    for index = #self.hits, 1, -1 do
        local hit = self.hits[index]
        local dx, dy = pos.x - hit.cx, pos.y - hit.cy
        if dx * dx + dy * dy <= hit.r * hit.r then return hit.app end
    end
end

function HoneycombWidget:onTapHoneycomb(_, ges)
    if not (ges and ges.pos) then return true end
    local app = self:_hit(ges.pos)
    if not app then return true end
    if app.is_group and self.home then
        self.home:showAppGroup(app)
    else
        self.appdock:launchApp(app, self.home)
    end
    return true
end

function HoneycombWidget:onHoldHoneycomb(_, ges)
    if not (ges and ges.pos) then return true end
    local app = self:_hit(ges.pos)
    if app and self.appdock.showManager then self.appdock:showManager(self.home, app) end
    return true
end

Honeycomb.Widget = HoneycombWidget

return Honeycomb
