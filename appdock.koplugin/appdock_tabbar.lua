--[[--
Tabbed homescreen: Library, Settings, Home, Games, All apps.

On by default, can be switched off in the InkUI Manager
(settings.homescreen.tabbed = false). The bar is a widget of its own, so the
home screen, the shelf, the Games Hub, the app drawer and Settings share it.
]]
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")

local Screen = Device.screen
local floor, max, min, abs = math.floor, math.max, math.min, math.abs
local function S(v) return Screen:scaleBySize(v) end

local Tabs = {}

Tabs.ITEMS = {
    { id = "library", de = "Regal", en = "Library" },
    { id = "settings", de = "Einstellungen", en = "Settings" },
    { id = "home", de = "Home", en = "Home" },
    { id = "games", de = "Spiele", en = "Games" },
    { id = "apps", de = "Alle Apps", en = "All Apps" },
}

function Tabs.enabled(appdock)
    local settings = appdock and appdock.settings
    if not settings then return false end
    if appdock.isSimpleModeEnabled and appdock:isSimpleModeEnabled("homescreen") then return false end
    local home = settings.homescreen
    return not (type(home) == "table" and home.tabbed == false)
end

function Tabs.setEnabled(appdock, on)
    local settings = appdock.settings
    settings.homescreen = type(settings.homescreen) == "table" and settings.homescreen or {}
    settings.homescreen.tabbed = on == true
    if appdock._saveSettings then pcall(appdock._saveSettings, appdock) end
end

function Tabs.height() return S(74) end

---------------------------------------------------------------------------
-- Line icons (painted, so no font or image is needed)
---------------------------------------------------------------------------
-- Icons are lists of strokes on a 0..1 square. They are rasterised with
-- anti-aliasing (distance to the stroke), so slanted lines stay smooth.
local function box(x0, y0, x1, y1)
    return { x0, y0, x1, y0, x1, y1, x0, y1, x0, y0 }
end

local ICONS = {
    library = {
        { .50, .24, .34, .16, .08, .16, .08, .78, .34, .78, .50, .86, .66, .78, .92, .78, .92, .16, .66, .16, .50, .24 },
        { .50, .24, .50, .86 },
    },
    settings = {
        { .08, .24, .92, .24 }, { .08, .50, .92, .50 }, { .08, .76, .92, .76 },
        { .64, .16, .64, .32 }, { .32, .42, .32, .58 }, { .58, .68, .58, .84 },
    },
    home = {
        { .08, .46, .50, .10, .92, .46 },
        { .20, .38, .20, .88, .80, .88, .80, .38 },
        { .40, .88, .40, .60, .60, .60, .60, .88 },
    },
    games = {
        { .28, .24, .72, .24, .86, .32, .95, .70, .86, .80, .76, .76, .66, .62, .34, .62, .24, .76, .14, .80, .05, .70, .14, .32, .28, .24 },
        { .22, .43, .40, .43 }, { .31, .34, .31, .52 },
        { .66, .37, .66, .37 }, { .76, .48, .76, .48 },
    },
    apps = {
        box(.12, .12, .40, .40), box(.60, .12, .88, .40),
        box(.12, .60, .40, .88), box(.60, .60, .88, .88),
    },
}

local function distance(px, py, ax, ay, bx, by)
    local dx, dy = bx - ax, by - ay
    local len = dx * dx + dy * dy
    local k = len > 0 and max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / len)) or 0
    local ex, ey = px - ax - k * dx, py - ay - k * dy
    return math.sqrt(ex * ex + ey * ey)
end

-- Coverage (0..16) per pixel, cached per size and stroke width.
local masks = {}
local function mask(id, s, t)
    local key = id .. s .. ":" .. t
    if masks[key] then return masks[key] end
    local m = {}
    for py = 0, s - 1 do
        for px = 0, s - 1 do
            local best = math.huge
            for _, p in ipairs(ICONS[id]) do
                for i = 1, #p - 2, 2 do
                    local d = distance(px + .5, py + .5, p[i] * s, p[i + 1] * s, p[i + 2] * s, p[i + 3] * s)
                    if d < best then best = d end
                end
            end
            local level = floor(max(0, min(1, t / 2 + .5 - best)) * 16 + .5)
            if level > 0 then m[#m + 1] = { px, py, level } end
        end
    end
    masks[key] = m
    return m
end

local function drawIcon(bb, id, x, y, s, t, ink, paper)
    local Color = require("appdock_color")
    local colored = Color.isColor()
    local a, b = ink:getColorRGB32(), paper:getColorRGB32()
    local shades = {}
    for _, p in ipairs(mask(id, s, t)) do
        local level = p[3]
        if not shades[level] then
            local k = level / 16
            shades[level] = Color.make(b.r + (a.r - b.r) * k, b.g + (a.g - b.g) * k, b.b + (a.b - b.b) * k, colored)
        end
        Color.paintRect(bb, x + p[1], y + p[2], 1, 1, shades[level], colored)
    end
end

---------------------------------------------------------------------------
-- Navigation
---------------------------------------------------------------------------

-- `from` is the widget that carries the bar when it is not the home screen.
function Tabs.go(appdock, id, from)
    local home = appdock._home_screen
    if from and from ~= home then UIManager:close(from) end
    if not appdock._home_screen then appdock:showHome(true) end
    home = appdock._home_screen
    if not home then return end
    if id == "home" or id == "library" then
        home.edit_mode = false
        home.shelf_view = id == "library"
        home.page = 1
        home:build()
        UIManager:setDirty(home, "ui")
    elseif id == "games" then
        require("appdock_gameshub").open(appdock, home)
    else
        local manager = appdock:getDAppManager()
        if not manager then return end
        if id == "apps" then manager:showAllApps(home, home)
        else manager:activate("settings", home) end
    end
end

---------------------------------------------------------------------------
-- The bar
---------------------------------------------------------------------------

local TabBar = InputContainer:extend{ appdock = nil, active = "home", width = 0, height = 0, from = nil }

function TabBar:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.ges_events = { TapTab = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } } }
end

function TabBar:getSize() return self.dimen end

function TabBar:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local w, h = self.width, self.height
    local palette = require("appdock_theme").getPalette(self.appdock)
    -- The bar wears the theme's accent; labels use the colour made for it.
    local paper = palette.primary or Blitbuffer.COLOR_BLACK
    local ink = palette.on_primary or Blitbuffer.COLOR_WHITE
    local rgb = bb.paintRectRGB32 and require("appdock_color").isColor()
    local function rect(rx, ry, rw, rh, c)
        if rgb then require("appdock_color").paintRect(bb, rx, ry, rw, rh, c, true)
        else bb:paintRect(rx, ry, rw, rh, c) end
    end
    rect(x, y, w, h, paper)
    local de = self.appdock.settings.language == "de"
    local cell = floor(w / #Tabs.ITEMS)
    local icon, stroke = S(30), max(2, S(2))
    for i, item in ipairs(Tabs.ITEMS) do
        local cx = x + (i - 1) * cell
        local on = item.id == self.active
        local c = ink
        if on then rect(cx + S(10), y + S(2), cell - S(20), S(5), ink) end
        drawIcon(bb, item.id, cx + floor((cell - icon) / 2), y + S(13), icon, on and floor(stroke * 1.4 + .5) or stroke, c, paper)
        local text = TextWidget:new{
            text = de and item.de or item.en, face = Font:getFace("smallinfofont", 12),
            fgcolor = c, bold = on, max_width = cell - S(4), padding = 0,
        }
        text:paintTo(bb, cx + floor((cell - text:getSize().w) / 2), y + S(50))
        text:free()
    end
end

function TabBar:onTapTab(_, ges)
    local i = floor((ges.pos.x - self.dimen.x) / max(1, floor(self.width / #Tabs.ITEMS))) + 1
    local item = Tabs.ITEMS[max(1, min(#Tabs.ITEMS, i))]
    if item.id == self.active and item.id ~= "home" and item.id ~= "library" then return true end
    local ok, err = pcall(Tabs.go, self.appdock, item.id, self.from)
    if not ok then require("logger").warn("AppDock tabs:", err) end
    return true
end

function Tabs.widget(appdock, active, width, from)
    return TabBar:new{ appdock = appdock, active = active, width = width, height = Tabs.height(), from = from }
end

return Tabs
