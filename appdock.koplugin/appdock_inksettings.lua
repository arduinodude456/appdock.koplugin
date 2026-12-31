--[[--
AppDock InkSettings: the InkUI look of the Settings DApp.

  Home      search bar + a grid of big icons (Network, Display, Hardware, Dock AI,
            "And others…"). Tapping an icon lets ink flow out of it and over the
            screen; when the ink drains away the page is there.
  Category  a list in cards, most important group first. One clear control per row:
            a switch (on/off), a radio circle (pick one) or an arrow (opens more).
  Subpage   the same list with a back arrow and the path it belongs to.

Rules every control follows (see appdock_inkui.lua):
  * a finger resting on an icon or control makes it grow smoothly,
  * every tap shows a visible change that moves (switch slides and fills, radio dot
    grows, row is washed with ink) and then runs the real action,
  * all animation frames are dithered.

Colors come only from the active AppDock theme (Theme.getPalette).
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Theme = require("appdock_theme")
local InkUI = require("appdock_inkui")
local ok_logger, logger = pcall(require, "logger")
if not ok_logger then logger = { warn = function() end } end

local Screen = Device.screen
local round, lerp, clamp = InkUI.round, InkUI.lerp, InkUI.clamp

local M = {}

local function sc(value) return Screen:scaleBySize(value) end

-- Language ----------------------------------------------------------------------
local function german()
    local lang = _G.G_reader_settings and _G.G_reader_settings.readSetting and _G.G_reader_settings:readSetting("language")
    return type(lang) == "string" and lang:sub(1, 2) == "de"
end
local function T(de, en) return german() and de or en end
M.T = T

-- Categories --------------------------------------------------------------------------
-- Every category is a tile on the home page (network, display, hardware, dock ai first, as sketched).
local HOME_TILES = { "network", "display", "hardware", "dockai", "homescreen", "lockscreen", "storage", "health", "features", "simple", "other" }

local ICON = {
    network = "network", display = "display", hardware = "hardware", dockai = "dockai",
    homescreen = "homescreen", lockscreen = "lockscreen", storage = "storage", health = "health",
    features = "features", simple = "simple", other = "general",
}

local function categoryTitle(id, category)
    -- Network / Display / Hardware / Dock AI are kept as product-area names, exactly as sketched.
    local names = {
        network = "Network", display = "Display", hardware = "Hardware",
        dockai = "Dock AI", lockscreen = T("Sperrbildschirm", "Lock screen"),
        storage = T("Speicher & Backup", "Storage & backup"), simple = T("Einfacher Modus", "Simple mode"),
        other = T("Allgemein", "General"),
    }
    return names[id] or (category and category.title) or id
end
M.categoryTitle = categoryTitle

-- Row order per category: groups of row ids, most important group first. Rows that
-- are not listed (new or from other modules) follow in their own group.
local function arrangement(id)
    local plan = {
        network = {
            { T("Verbindungen", "Connections"), "wifi", "bluetooth" },
        },
        display = {
            { T("Häufig genutzt", "Most used"), "brightness", "inkui_manager" },
                        { T("Lesen & Bedienen", "Reading & controls"), "accessibility", "screen_dpi", "gestures" },
            { T("Erweitert", "Advanced"), "plugin_logos", "beta" },
        },
        hardware = {
            { T("Bildschirm", "Screen"), "autorotate", "refresh" },
            { T("Ton & Tasten", "Sound & keys"), "volume", "hw_ripple", "hw_vibe" },
        },
        storage = {
            { T("Speicher", "Storage"), "integrity" },
            { T("Konto & Sicherung", "Account & backup"), "tbs", "backup" },
        },
        simple = {
            { T("Vereinfachen", "Simplify"), "simple_home", "simple_quick", "simple_find" },
        },
        other = {
            { T("Start & Ruhezustand", "Start & sleep"), "launch_start", "workspace", "sleepscreen", "sleep_editor" },
            { T("Sprache & Tastatur", "Language & keyboard"), "ui_language", "keyboard_language", "keyboard" },
            { T("Anordnung & Rechte", "Layout & permissions"), "control_center", "arrange", "permissions" },
            { T("Einrichtung & Info", "Setup & info"), "setup_wizard", "first_setup", "update_notice", "about" },
        },
    }
    return plan[id]
end

-- Soft-wrapped helpers ---------------------------------------------------------------
local function textSize(appdock, size, minimum) return Theme.adjustText(appdock, size, minimum or sc(8)) end

local function mkText(str, size, bold, color, max_w)
    return TextWidget:new{ text = tostring(str or ""), face = Font:getFace("cfont", size), bold = bold == true, fgcolor = color, max_width = max_w, padding = 0 }
end

-- KOReader's TextBoxWidget paints its own (white) background, which would show as a
-- box on colored cards and during the ink wash. LineBox wraps text itself and draws
-- every line with TextWidget, which is transparent.
local LineBox = Widget:extend{ name = "InkLineBox" }
local word_widths = {}

local function wordWidth(word, face, bold)
    local key = word .. "\0" .. tostring(face.size) .. (bold and "b" or "r")
    local cached = word_widths[key]
    if cached then return cached end
    local widget = TextWidget:new{ text = word, face = face, bold = bold, padding = 0 }
    local w = widget:getSize().w
    if widget.free then widget:free() end
    word_widths[key] = w
    return w
end

function LineBox:init()
    local face = Font:getFace("cfont", self.size)
    local space = wordWidth(" ", face, self.bold)
    local words = {}
    for word in tostring(self.text or ""):gmatch("%S+") do words[#words + 1] = word end
    local lines, current, current_w, first_of_line = {}, nil, 0, 1
    for index, word in ipairs(words) do
        local w = wordWidth(word, face, self.bold)
        if current and current_w + space + w > self.width then
            lines[#lines + 1] = { text = current, from = first_of_line }
            current, current_w, first_of_line = word, w, index
        else
            current = current and (current .. " " .. word) or word
            current_w = current_w + (current_w > 0 and space or 0) + w
        end
    end
    if current then lines[#lines + 1] = { text = current, from = first_of_line } end
    if #lines == 0 then lines[1] = { text = "", from = 1 } end
    if self.max_lines and #lines > self.max_lines then
        -- everything that does not fit goes into the last line, which TextWidget ends with "…"
        local keep = {}
        for i = 1, self.max_lines do keep[i] = lines[i] end
        local rest = {}
        for i = keep[self.max_lines].from, #words do rest[#rest + 1] = words[i] end
        keep[self.max_lines].text = table.concat(rest, " ")
        lines = keep
    end
    self.line_widgets = {}
    local height = 0
    for i, line in ipairs(lines) do
        local widget = TextWidget:new{ text = line.text, face = face, bold = self.bold, fgcolor = self.fgcolor, max_width = self.width, padding = 0 }
        self.line_widgets[i] = widget
        self.line_h = widget:getSize().h
        height = height + self.line_h
    end
    self.dimen = Geom:new{ w = self.width, h = height }
end
function LineBox:getSize() return self.dimen end
function LineBox:paintTo(bb, x, y)
    for i, widget in ipairs(self.line_widgets) do widget:paintTo(bb, x, y + (i - 1) * self.line_h) end
end
function LineBox:free() for _, widget in ipairs(self.line_widgets or {}) do if widget.free then widget:free() end end end

local function mkBox(str, size, bold, color, width, max_lines)
    return LineBox:new{ text = str, size = size, bold = bold == true, fgcolor = color, width = width, max_lines = max_lines }
end

-- Press handling shared by tiles, rows, buttons ------------------------------------
local function screenRange()
    return Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
end

local function installPress(cls)
    function cls:_pressInit()
        self._range = Geom:new{ x = -1, y = -1, w = 0, h = 0 }
        self.ges_events = self.ges_events or {}
        local own = function() return self._range end
        self.ges_events.InkTouch = { GestureRange:new{ ges = "touch", range = own } }
        self.ges_events.InkTap = { GestureRange:new{ ges = "tap", range = own } }
        -- Leaving the control (drag, swipe, lift after a hold) can happen anywhere.
        self.ges_events.InkPan = { GestureRange:new{ ges = "pan", range = screenRange } }
        self.ges_events.InkSwipe = { GestureRange:new{ ges = "swipe", range = screenRange } }
        self.ges_events.InkPanRelease = { GestureRange:new{ ges = "pan_release", range = screenRange } }
        self.ges_events.InkHoldRelease = { GestureRange:new{ ges = "hold_release", range = screenRange } }
    end
    function cls:_track(x, y)
        self._abs_x, self._abs_y = x, y
        self._range.x, self._range.y, self._range.w, self._range.h = x, y, self.dimen.w, self.dimen.h
    end
    local function leave(self)
        if self._grow then self._grow:release() end
        return false
    end
    function cls:onInkTouch()
        if self.callback and self._grow and not self.no_grow then self._grow:press() end
        return false
    end
    cls.onInkPan, cls.onInkSwipe, cls.onInkPanRelease, cls.onInkHoldRelease = leave, leave, leave, leave
    function cls:onInkTap(_, ges)
        if InkUI._busy then return true end
        if not self.callback then return true end
        if self._grow then self._grow:cancel() end
        self:_activate(ges and ges.pos)
        return true
    end
end

local function pageClip(page)
    return function() return page and page.view or nil end
end

-- Simple painted widgets ------------------------------------------------------------
local Card = Widget:extend{ name = "InkCard" }
function Card:init() self.dimen = Geom:new{ w = self.width, h = self.height } end
function Card:getSize() return self.dimen end
function Card:paintTo(bb, x, y)
    InkUI.plate(bb, x, y, self.width, self.height, self.radius or sc(20), self.fill, self.line, self.line_w or math.max(2, sc(1.3)))
end

local Block = Widget:extend{ name = "InkBlock" }
function Block:init() self.dimen = Geom:new{ w = self.width, h = self.height } end
function Block:getSize() return self.dimen end
function Block:paintTo(bb, x, y)
    InkUI.roundedRect(bb, x, y, self.width, self.height, self.color, self.radius or 0)
end

-- A widget that draws itself through a function (storage chart, note card, …).
local Painted = Widget:extend{ name = "InkPainted" }
function Painted:init() self.dimen = Geom:new{ w = self.width, h = self.height } end
function Painted:getSize() return self.dimen end
function Painted:paintTo(bb, x, y) self.draw(bb, x, y, self.width, self.height) end

-- Control drawings (shared by static painting and animation frames) -----------------
local SWITCH_W, SWITCH_H = 84, 44

local function drawSwitch(bb, x, y, w, h, k, pal, grow, label)
    local cx, cy = x + w / 2, y + h / 2
    local sw, sh = w * grow, h * grow
    local tx, ty = round(cx - sw / 2), round(cy - sh / 2)
    local border = math.max(2, round(sc(2)))
    local fill = InkUI.mix(pal.variant, pal.accent, k)
    local line = InkUI.mix(pal.ink2, pal.accent, k)
    InkUI.plate(bb, tx, ty, round(sw), round(sh), sh / 2, fill, line, border)
    local thumb = lerp(sh * .46, sh * .70, k)
    local tcx = lerp(tx + sh / 2, tx + sw - sh / 2, k)
    InkUI.disc(bb, tcx, cy, thumb / 2, InkUI.mix(pal.ink2, pal.on_accent, k))
    if label then
        local lw = label:getSize()
        local lx = (k >= .5) and (tx + sh * .26) or (tx + sw - sh * .26 - lw.w)
        label:paintTo(bb, round(lx), round(cy - lw.h / 2))
    end
end

local function drawRadio(bb, cx, cy, r, k, pal, grow)
    r = r * grow
    local ring = math.max(2, round(sc(2.2)))
    InkUI.ring(bb, cx, cy, r, ring, InkUI.mix(pal.ink2, pal.accent, k))
    InkUI.disc(bb, cx, cy, (r - ring - sc(2)) * k, pal.accent)
end

local function drawChevron(bb, x, y, size, pal, grow, nudge)
    local s = size * grow
    InkUI.Icons.chevron(bb, round(x + size / 2 - s / 2 + (nudge or 0)), round(y + size / 2 - s / 2), s, pal.ink)
end

-- Search bar ------------------------------------------------------------------------------
local Search = InputContainer:extend{ name = "InkSearch" }
installPress(Search)

function Search:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local pal = self.pal
    self.icon = self.height * .50
    local size = textSize(self.appdock, math.max(sc(13), round(self.height * .34)), sc(9))
    local has_query = self.query and self.query ~= ""
    local clear_w = has_query and (self.height * .60 + sc(14)) or 0
    local max_w = self.width - sc(20) - self.icon - sc(14) - clear_w - sc(16)
    self.label = mkText(has_query and self.query or T("Einstellung suchen…", "Search settings…"), size, has_query, has_query and pal.ink or pal.ink2, max_w)
    self.has_query = has_query
    self:_pressInit()
    local cx, cy = 0, 0
    self._grow = InkUI.newGrow{
        appdock = self.appdock, max = 1.2,
        region = function()
            local s = self.icon * 1.2 + sc(8)
            return { x = self._abs_x + sc(20) + self.icon / 2 - s / 2, y = self._abs_y + self.height / 2 - s / 2, w = s, h = s }
        end,
        clip = pageClip(self.page),
        restore = function(bb, region) InkUI.fillRect(bb, region.x, region.y, region.w, region.h, pal.surface) end,
        paint = function(bb, s)
            InkUI.Icons.search(bb, round(self._abs_x + sc(20) + self.icon / 2 - self.icon * s / 2), round(self._abs_y + self.height / 2 - self.icon * s / 2), self.icon * s, pal.ink, pal.accent)
        end,
    }
end

function Search:paintTo(bb, x, y)
    self:_track(x, y)
    local pal = self.pal
    InkUI.plate(bb, x, y, self.width, self.height, self.height / 2, pal.surface, pal.ink, math.max(3, round(sc(2.2))))
    InkUI.Icons.search(bb, round(x + sc(20)), round(y + (self.height - self.icon) / 2), self.icon, pal.ink, pal.accent)
    local lh = self.label:getSize().h
    self.label:paintTo(bb, round(x + sc(20) + self.icon + sc(14)), round(y + (self.height - lh) / 2))
    if self.has_query then
        local s = self.height * .60
        local bx, by = x + self.width - sc(16) - s, y + (self.height - s) / 2
        InkUI.disc(bb, bx + s / 2, by + s / 2, s / 2, pal.variant)
        InkUI.line(bb, bx + s * .32, by + s * .32, bx + s * .68, by + s * .68, math.max(3, sc(2.4)), pal.ink)
        InkUI.line(bb, bx + s * .68, by + s * .32, bx + s * .32, by + s * .68, math.max(3, sc(2.4)), pal.ink)
    end
end

function Search:_activate(pos)
    local clear_x = self._abs_x + self.width - sc(16) - self.height * .60 - sc(10)
    if self.has_query and pos and pos.x >= clear_x and self.on_clear then
        return self.on_clear()
    end
    self.callback()
end

-- Back button -----------------------------------------------------------------------------------
local BackButton = InputContainer:extend{ name = "InkBack" }
installPress(BackButton)

function BackButton:init()
    self.dimen = Geom:new{ w = self.size, h = self.size }
    local pal = self.pal
    self:_pressInit()
    local function paintAt(bb, cx, cy, s, k)
        local size = self.size * s
        local x, y = round(cx - size / 2), round(cy - size / 2)
        local fill = InkUI.mix(pal.surface, pal.button, k)
        InkUI.plate(bb, x, y, round(size), round(size), size / 2, fill, InkUI.mix(pal.ink, pal.on_button, k), math.max(3, round(sc(2.2))))
        InkUI.Icons.back(bb, x + size * .08, y + size * .08, size * .84, InkUI.mix(pal.ink, pal.on_button, k))
    end
    self._paintAt = paintAt
    self._grow = InkUI.newGrow{
        appdock = self.appdock, max = 1.16,
        region = function() local s = self.size * 1.16 + sc(6); return { x = self._abs_x + self.size / 2 - s / 2, y = self._abs_y + self.size / 2 - s / 2, w = s, h = s } end,
        clip = pageClip(self.page),
        restore = function(bb, region) InkUI.fillRect(bb, region.x, region.y, region.w, region.h, pal.background) end,
        paint = function(bb, s, k) paintAt(bb, self._abs_x + self.size / 2, self._abs_y + self.size / 2, s, k) end,
    }
end

function BackButton:paintTo(bb, x, y)
    self:_track(x, y)
    self._paintAt(bb, x + self.size / 2, y + self.size / 2, 1, 0)
end

function BackButton:_activate()
    self.callback({ x = self._abs_x + self.size / 2, y = self._abs_y + self.size / 2 })
end

-- Home tile -----------------------------------------------------------------------------------------
local Tile = InputContainer:extend{ name = "InkTile" }
installPress(Tile)

function Tile:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local pal = self.pal
    local size = textSize(self.appdock, sc(16), sc(11))
    self.label = mkText(self.title, size, true, pal.ink, self.width - sc(6))
    self:_pressInit()
    self.cx_off = self.width / 2
    self.cy_off = self.plate / 2 + sc(6)
    self._grow = InkUI.newGrow{
        appdock = self.appdock, max = 1.14,
        region = function()
            local side = self.plate * 1.14 + sc(10)
            return { x = self._abs_x + self.cx_off - side / 2, y = self._abs_y + self.cy_off - side / 2, w = side, h = side }
        end,
        clip = pageClip(self.page),
        restore = function(bb, region) InkUI.fillRect(bb, region.x, region.y, region.w, region.h, pal.background) end,
        paint = function(bb, s, k) InkUI.drawPlate(bb, self._abs_x + self.cx_off, self._abs_y + self.cy_off, self.plate * s, ICON[self.id] or "general", pal, k) end,
    }
end

function Tile:paintTo(bb, x, y)
    self:_track(x, y)
    InkUI.drawPlate(bb, x + self.cx_off, y + self.cy_off, self.plate, ICON[self.id] or "general", self.pal, 0)
    local lw = self.label:getSize()
    self.label:paintTo(bb, round(x + (self.width - lw.w) / 2), round(y + self.plate + sc(16)))
end

function Tile:_activate()
    self.callback({ x = self._abs_x + self.cx_off, y = self._abs_y + self.cy_off })
end

-- Settings row -----------------------------------------------------------------------------------------
local Row = InputContainer:extend{ name = "InkRow" }
installPress(Row)

local function rowKind(row)
    if row.indicator == "radio" then return "radio", row.checked == true end
    if row.indicator == "check" then return "switch", row.checked == true end
    if row.show_state ~= false then return "switch", row.enabled == true end
    return "action", false
end

-- "Title (extra)" reads better as title + subtitle.
local function splitTitle(title, subtitle)
    if (subtitle == nil or subtitle == "") and type(title) == "string" then
        local head, tail = title:match("^(.-)%s*%((.+)%)%s*$")
        if head and head ~= "" and #head >= 8 and (tail:find("[ ·]") or #tail >= 14) then return head, tail end
    end
    return title, subtitle
end

function Row:init()
    local row, pal = self.row, self.pal
    self.dimen = Geom:new{ w = self.width, h = 0 }
    self.kind, self.on = rowKind(row)
    self.disabled = row.callback == nil
    self.callback = row.callback
    local pad_l, pad_r = sc(24), sc(26)
    local ctrl_w
    if self.kind == "switch" then ctrl_w = sc(SWITCH_W)
    elseif self.kind == "radio" then ctrl_w = sc(34)
    else ctrl_w = sc(30) end
    self.ctrl_w = ctrl_w
    self.pad_l, self.pad_r = pad_l, pad_r
    local value
    local title, subtitle = splitTitle(row.title, row.subtitle)
    local text_w = self.width - pad_l - pad_r - ctrl_w - sc(18)
    if self.kind == "action" and type(row.value) == "string" and row.value ~= "" then
        value = mkText(row.value, textSize(self.appdock, sc(14), sc(9)), true, pal.accent, math.floor(text_w * .38))
        text_w = text_w - value:getSize().w - sc(12)
    end
    self.value = value
    local ink = self.disabled and pal.ink2 or pal.ink
    self.title_w = mkBox(title, textSize(self.appdock, sc(17), sc(10)), true, ink, text_w, 2)
    if subtitle and subtitle ~= "" then
        self.sub_w = mkBox(subtitle, textSize(self.appdock, sc(13), sc(8)), false, pal.ink2, text_w, 3)
    end
    local pad_v = sc(15)
    local body = self.title_w:getSize().h + (self.sub_w and (sc(4) + self.sub_w:getSize().h) or 0)
    self.meter = row.meter
    if self.meter then body = body + sc(10) + sc(10) end
    self.dimen.h = math.max(sc(66), body + pad_v * 2)
    self.text_y = round((self.dimen.h - body) / 2)
    if self.kind == "switch" then
        local size = sc(11)
        self.label_on = mkText(T("AN", "ON"), size, true, pal.on_accent)
        self.label_off = mkText(T("AUS", "OFF"), size, true, pal.ink2)
    end
    self:_pressInit()
    self.height = self.dimen.h
    self._grow = InkUI.newGrow{
        appdock = self.appdock, max = 1.14,
        region = function() local r = self:_ctrlRect(1.14, sc(6)); return r end,
        clip = pageClip(self.page),
        restore = function(bb, region) InkUI.fillRect(bb, region.x, region.y, region.w, region.h, self:_bg()) end,
        paint = function(bb, s) self:_drawControl(bb, s, self.on and 1 or 0) end,
    }
    self.no_grow = self.disabled
end

function Row:_bg()
    return (self.kind == "radio" and self.on) and self.pal.variant or self.pal.surface
end

-- Screen rectangle of the control (scaled around its center, plus margin).
function Row:_ctrlRect(grow, margin)
    local w = self.kind == "switch" and sc(SWITCH_W) or self.ctrl_w
    local h = self.kind == "switch" and sc(SWITCH_H) or self.ctrl_w
    local cx = self._abs_x + self.width - self.pad_r - w / 2
    local cy = self._abs_y + self.height / 2
    return { x = cx - w * grow / 2 - margin, y = cy - h * grow / 2 - margin, w = w * grow + margin * 2, h = h * grow + margin * 2 }
end

function Row:_drawControl(bb, grow, k, nudge)
    local pal = self.pal
    local w = self.kind == "switch" and sc(SWITCH_W) or self.ctrl_w
    local h = self.kind == "switch" and sc(SWITCH_H) or self.ctrl_w
    local x = self._abs_x + self.width - self.pad_r - w
    local y = self._abs_y + (self.height - h) / 2
    if self.disabled then
        -- Greyed out: a flat outline only.
        InkUI.ring(bb, x + w / 2, y + h / 2, w / 2, math.max(2, sc(2)), pal.ink2)
        return
    end
    if self.kind == "switch" then
        local label = (k >= 1) and self.label_on or (k <= 0 and self.label_off or nil)
        drawSwitch(bb, x, y, w, h, k, pal, grow, label)
    elseif self.kind == "radio" then
        drawRadio(bb, x + w / 2, y + h / 2, w / 2, k, pal, grow)
    else
        drawChevron(bb, x, y, w, pal, grow, nudge)
    end
end

function Row:paintTo(bb, x, y)
    self:_track(x, y)
    local pal = self.pal
    local wipe = self._wipe
    if self.kind == "radio" and self.on then
        InkUI.roundedRect(bb, x + sc(8), y + sc(3), self.width - sc(16), self.height - sc(6), pal.variant, sc(12))
        InkUI.roundedRect(bb, x + sc(8), y + sc(12), sc(6), self.height - sc(24), pal.accent, sc(3))
    end
    if wipe then
        local inset = sc(14)
        local full = self.width - inset * 2
        local w = math.max(sc(10), full * wipe.k)
        local cx = clamp(wipe.cx - x, inset + w / 2, self.width - inset - w / 2)
        InkUI.roundedRect(bb, x + cx - w / 2, y + sc(3), w, self.height - sc(6), pal.variant, sc(10))
    end
    local tx = x + self.pad_l
    self.title_w:paintTo(bb, tx, y + self.text_y)
    local cursor = self.text_y + self.title_w:getSize().h
    if self.sub_w then
        cursor = cursor + sc(4)
        self.sub_w:paintTo(bb, tx, y + cursor)
        cursor = cursor + self.sub_w:getSize().h
    end
    if self.meter then
        local bw = math.min(self.width - self.pad_l - self.pad_r - self.ctrl_w - sc(30), sc(420))
        local by = y + cursor + sc(10)
        InkUI.roundedRect(bb, tx, by, bw, sc(10), pal.ink2, sc(5))
        InkUI.roundedRect(bb, tx + sc(2), by + sc(2), bw - sc(4), sc(6), pal.surface, sc(3))
        local fill = math.max(0, round((bw - sc(4)) * clamp(self.meter.value or 0, 0, 1)))
        if fill > 0 then InkUI.roundedRect(bb, tx + sc(2), by + sc(2), math.max(fill, sc(6)), sc(6), pal.accent, sc(3)) end
    end
    if self.value then
        local vs = self.value:getSize()
        self.value:paintTo(bb, round(x + self.width - self.pad_r - self.ctrl_w - sc(12) - vs.w), round(y + (self.height - vs.h) / 2))
    end
    self:_drawControl(bb, 1, self.on and 1 or 0, wipe and sc(8) * wipe.k or 0)
    if not self.last then
        InkUI.roundedRect(bb, x + self.pad_l, y + self.height - 1, self.width - self.pad_l * 2, math.max(1, round(sc(1))), pal.variant, 0)
    end
end

-- Run the real action, then make sure the screen shows the real state again.
function Row:_finish()
    local page, gen, instance = self.page, self.gen, self.instance
    self.callback()
    if instance and gen and instance._ink_gen == gen then
        UIManager:scheduleIn(.05, function()
            if instance._ink_gen == gen then
                pcall(UIManager.setDirty, UIManager, "all", "ui", Geom:new{ x = self._abs_x or 0, y = self._abs_y or 0, w = self.width, h = self.height })
            end
        end)
    end
end

function Row:_activate(pos)
    local pal = self.pal
    local appdock = self.appdock
    if self.disabled then return end
    if self.kind == "switch" then
        local from = self.on and 1 or 0
        local to = 1 - from
        local rect = self:_ctrlRect(1.14, sc(6))
        return InkUI.animate{
            appdock = appdock, region = rect, clip = self.page and self.page.view, frames = 6, interval = .02,
            ease = InkUI.easeInOut,
            paint = function(bb, e, region)
                InkUI.fillRect(bb, region.x, region.y, region.w, region.h, self:_bg())
                local k = lerp(from, to, e)
                -- the track grows a little in the middle of the move, like a pressed key
                self:_drawControl(bb, 1 + .14 * math.sin(math.pi * e), k)
            end,
            done = function() self:_finish() end,
        }
    elseif self.kind == "radio" then
        local parts = { {
            region = self:_ctrlRect(1.2, sc(6)),
            paint = function(bb, e, region)
                InkUI.fillRect(bb, region.x, region.y, region.w, region.h, pal.surface)
                self:_drawControl(bb, 1 + .2 * math.sin(math.pi * e), e)
            end,
        } }
        for _, other in ipairs(self.group or {}) do
            if other ~= self and other.on and other._abs_x then
                parts[#parts + 1] = {
                    region = other:_ctrlRect(1, sc(6)),
                    paint = function(bb, e, region)
                        InkUI.fillRect(bb, region.x, region.y, region.w, region.h, other:_bg())
                        other:_drawControl(bb, 1, 1 - e)
                    end,
                }
            end
        end
        return InkUI.animate{ appdock = appdock, parts = parts, clip = self.page and self.page.view, frames = 5, interval = .02, done = function() self:_finish() end }
    end
    -- action: ink washes across the row from the finger, the arrow slides
    local inset = sc(14)
    local rect = { x = self._abs_x + inset, y = self._abs_y, w = self.width - inset * 2, h = self.height }
    self._wipe = { cx = pos and pos.x or (self._abs_x + self.width / 2), k = 0 }
    return InkUI.animate{
        appdock = appdock, region = rect, clip = self.page and self.page.view, frames = 4, interval = .02,
        paint = function(bb, e, region)
            InkUI.fillRect(bb, region.x, region.y, region.w, region.h, pal.surface)
            self._wipe.k = e
            self:paintTo(bb, self._abs_x, self._abs_y)
        end,
        done = function() self._wipe = nil; self:_finish() end,
    }
end

-- Appearance preview (Light / Dark) -------------------------------------------------------------------
local Preview = InputContainer:extend{ name = "InkPreview" }
installPress(Preview)

function Preview:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.no_grow = true
    self:_pressInit()
    local pal = self.pal
    local size = textSize(self.appdock, sc(15), sc(10))
    self.cap_light = mkText(T("Hell", "Light"), size, false, pal.ink)
    self.cap_dark = mkText(T("Dunkel", "Dark"), size, true, pal.ink)
    self.cap_light_bold = mkText(T("Hell", "Light"), size, true, pal.ink)
    self.cap_dark_plain = mkText(T("Dunkel", "Dark"), size, false, pal.ink)
end

function Preview:_draw(bb, x, y, pending)
    local pal = self.pal
    local pad, gap = sc(16), sc(16)
    InkUI.plate(bb, x, y, self.width, self.height, sc(20), pal.surface, pal.outline, math.max(2, sc(1.3)))
    local cap_h = sc(30)
    local cell_w = round((self.width - pad * 2 - gap) / 2)
    local cell_h = self.height - pad * 2 - cap_h
    for index = 0, 1 do
        local dark = index == 1
        local selected = (dark == self.night)
        local grow = (pending and pending.dark == dark) and pending.k or (selected and 1 or 0)
        local cx = x + pad + index * (cell_w + gap)
        local line_w = math.max(2, round(lerp(sc(2), sc(6), grow)))
        local bg = dark and pal.ink or pal.background
        local fg = dark and pal.background or pal.ink
        InkUI.plate(bb, cx, y + pad, cell_w, cell_h, sc(14), bg, grow > 0 and pal.accent or pal.outline, line_w)
        local clock = mkText("10:12", math.max(sc(14), round(cell_h * .27)), true, fg)
        local cs = clock:getSize()
        clock:paintTo(bb, round(cx + (cell_w - cs.w) / 2), round(y + pad + cell_h * .12))
        local bar_w, bar_h = cell_w - sc(40), math.max(3, sc(7))
        for row = 0, 1 do
            InkUI.roundedRect(bb, cx + sc(20), y + pad + cell_h * .64 + row * (bar_h + sc(6)), bar_w, bar_h, dark and pal.ink2 or pal.variant, bar_h / 2)
        end
        local cap = selected and (dark and self.cap_dark or self.cap_light_bold) or (dark and self.cap_dark_plain or self.cap_light)
        local cw = cap:getSize()
        cap:paintTo(bb, round(cx + (cell_w - cw.w) / 2), round(y + pad + cell_h + sc(5)))
        if selected then
            local r = sc(11)
            InkUI.disc(bb, cx + cell_w - sc(18), y + pad + sc(18), r, pal.accent)
            InkUI.line(bb, cx + cell_w - sc(18) - r * .45, y + pad + sc(18), cx + cell_w - sc(18) - r * .1, y + pad + sc(18) + r * .4, math.max(2, sc(2.2)), pal.on_accent)
            InkUI.line(bb, cx + cell_w - sc(18) - r * .1, y + pad + sc(18) + r * .4, cx + cell_w - sc(18) + r * .5, y + pad + sc(18) - r * .4, math.max(2, sc(2.2)), pal.on_accent)
        end
    end
end

function Preview:paintTo(bb, x, y)
    self:_track(x, y)
    self:_draw(bb, x, y)
end

function Preview:_activate(pos)
    local dark = pos and pos.x > self._abs_x + self.width / 2
    if dark == self.night then return end
    InkUI.animate{
        appdock = self.appdock, region = { x = self._abs_x, y = self._abs_y, w = self.width, h = self.height },
        clip = self.page and self.page.view, frames = 5, interval = .02,
        paint = function(bb, e, region)
            InkUI.fillRect(bb, region.x, region.y, region.w, region.h, self.pal.background)
            self:_draw(bb, self._abs_x, self._abs_y, { dark = dark, k = e })
        end,
        done = function() self.callback() end,
    }
end

-- Page assembly ----------------------------------------------------------------------------------------------
local function entry(list, widget, x, y)
    widget.overlap_offset = { round(x), round(y) }
    list[#list + 1] = widget
    return widget
end

local function sectionLabel(ctx, text, width)
    local pal = ctx.pal
    return mkText(text, textSize(ctx.appdock, sc(14), sc(9)), true, pal.ink2, width)
end

-- Builds the list part of a page: [{ section, rows }] -> scrollable widget.
local function buildList(ctx, groups, opts)
    opts = opts or {}
    local pal, W = ctx.pal, ctx.content_w
    local list = OverlapGroup:new{ dimen = Geom:new{ w = W, h = 10 }, allow_mirroring = false }
    local y = 0
    if opts.top then y = opts.top(list, y) end
    for index, group in ipairs(groups) do
        if group.title and group.title ~= "" then
            if index > 1 or y > 0 then y = y + sc(10) end
            entry(list, Block:new{ width = sc(5), height = sc(18), color = pal.accent, radius = sc(2) }, sc(6), y + sc(2))
            local label = sectionLabel(ctx, group.title, W - sc(30))
            entry(list, label, sc(20), y)
            y = y + label:getSize().h + sc(10)
        end
        -- build rows first (their height depends on their text)
        local widgets, total = {}, 0
        local radios = {}
        for r, row in ipairs(group.rows) do
            local widget = Row:new{
                row = row, pal = pal, appdock = ctx.appdock, width = W, page = ctx.page,
                gen = ctx.gen, instance = ctx.instance, last = (r == #group.rows),
            }
            if widget.kind == "radio" then radios[#radios + 1] = widget end
            widgets[#widgets + 1] = widget
            total = total + widget.height
        end
        for _, radio in ipairs(radios) do radio.group = radios end
        entry(list, Card:new{ width = W, height = total, fill = pal.surface, line = pal.outline, radius = sc(20) }, 0, y)
        local cursor = y
        for _, widget in ipairs(widgets) do
            entry(list, widget, 0, cursor)
            cursor = cursor + widget.height
        end
        y = cursor + sc(14)
    end
    if opts.bottom then y = opts.bottom(list, y) end
    list.dimen.h = math.max(ctx.list_h, y + sc(12))
    -- OverlapGroup measured itself when it was created (height 10) and caches that size; the scroll container
    -- reads it to decide whether there is anything to scroll. Without this the list never scrolled.
    list._size = { w = list.dimen.w, h = list.dimen.h }
    -- ScrollableContainer clears to white; paint the page color over the list and the scrollbar strip.
    local backdrop = Block:new{ width = W + ScrollableContainer:getScrollbarWidth(), height = list.dimen.h, color = pal.background }
    backdrop.overlap_offset = { 0, 0 }
    table.insert(list, 1, backdrop)
    return ScrollableContainer:new{
        dimen = Geom:new{ w = W + ScrollableContainer:getScrollbarWidth(), h = ctx.list_h },
        show_parent = ctx.context.host,
        list,
    }
end

local function header(ctx, content, title, crumb, back)
    local pal, m = ctx.pal, ctx.margin
    local y = m
    local x = m
    if back then
        local button = BackButton:new{ size = sc(56), pal = pal, appdock = ctx.appdock, page = ctx.page, callback = back }
        entry(content, button, m, y)
        x = m + sc(56) + sc(16)
    end
    local size = textSize(ctx.appdock, sc(30), sc(18))
    local cy = y
    if crumb then
        local c = mkText(crumb, textSize(ctx.appdock, sc(13), sc(9)), false, pal.ink2, ctx.W - x - m)
        entry(content, c, x + sc(2), y + sc(1))
        cy = y + c:getSize().h
    end
    local t = mkText(title, size, true, pal.ink, ctx.W - x - m)
    local ty = back and math.max(cy, y + round((sc(56) - t:getSize().h) / 2) + (crumb and sc(8) or 0)) or cy
    entry(content, t, x + sc(2), ty)
    return y + math.max(sc(56), t:getSize().h + (crumb and sc(22) or 0)) + sc(14)
end

local function noteCard(ctx, text)
    return function(list, y)
        local pal, W = ctx.pal, ctx.content_w
        local box = mkBox(text, textSize(ctx.appdock, sc(14), sc(9)), false, pal.ink, W - sc(84))
        local h = math.max(sc(64), box:getSize().h + sc(28))
        entry(list, Card:new{ width = W, height = h, fill = pal.variant, line = pal.outline, radius = sc(20) }, 0, y)
        entry(list, Painted:new{ width = sc(34), height = sc(34), draw = function(bb, x, yy)
            InkUI.Icons.info(bb, x, yy, sc(34), pal.ink, pal.accent, pal.variant)
        end }, sc(20), y + round((h - sc(34)) / 2))
        entry(list, box, sc(70), y + round((h - box:getSize().h) / 2))
        return y + h + sc(10)
    end
end

-- Storage chart (data from the Settings pane) ---------------------------------------------------------------------
local function storageBlock(ctx, storage)
    return function(list, y)
        local pal, W = ctx.pal, ctx.content_w
        local segments = storage.segments or {}
        local colors = { pal.accent, pal.button, pal.ink, pal.outline, pal.variant }
        local total = 0
        for _, seg in ipairs(segments) do total = total + seg.bytes end
        total = math.max(1, total)
        local h = sc(60) + #segments * sc(30)
        local human = storage.human or function(bytes) return tostring(bytes) end
        local function draw(bb, x, yy, w)
            InkUI.plate(bb, x, yy, w, h, sc(20), pal.surface, pal.outline, math.max(2, sc(1.3)))
            local bx, by, bw, bh = x + sc(20), yy + sc(20), w - sc(40), sc(26)
            InkUI.roundedRect(bb, bx, by, bw, bh, pal.ink, sc(8))
            local cursor = bx + sc(2)
            for i, seg in ipairs(segments) do
                local sw = (i == #segments) and (bx + bw - sc(2) - cursor) or math.max(sc(3), math.floor((bw - sc(4)) * seg.bytes / total))
                if sw > 0 then InkUI.roundedRect(bb, cursor, by + sc(2), sw, bh - sc(4), colors[(i - 1) % #colors + 1], 0) end
                cursor = cursor + sw
            end
            for i, seg in ipairs(segments) do
                local ry = by + bh + sc(16) + (i - 1) * sc(30)
                InkUI.plate(bb, bx, ry + sc(4), sc(16), sc(16), sc(4), colors[(i - 1) % #colors + 1], pal.ink, math.max(2, sc(1.5)))
                local label = mkText(string.format("%s  ·  %s", seg.title, human(seg.bytes)), textSize(ctx.appdock, sc(14), sc(9)), false, pal.ink, bw - sc(26))
                label:paintTo(bb, bx + sc(26), ry)
            end
        end
        entry(list, Painted:new{ width = W, height = h, draw = draw }, 0, y)
        y = y + h + sc(14)
        local dapps = storage.dapps or {}
        if #dapps > 0 then
            local rows_h = math.min(#dapps, 6) * sc(48) + sc(52)
            entry(list, Painted:new{ width = W, height = rows_h, draw = function(bb, x, yy, w)
                InkUI.plate(bb, x, yy, w, rows_h, sc(20), pal.surface, pal.outline, math.max(2, sc(1.3)))
                mkText(T("Speicher der DApps", "DApp storage"), textSize(ctx.appdock, sc(16), sc(10)), true, pal.ink, w - sc(40)):paintTo(bb, x + sc(20), yy + sc(14))
                local top = math.max(1, dapps[1].bytes)
                for i, d in ipairs(dapps) do
                    if i > 6 then break end
                    local ry = yy + sc(46) + (i - 1) * sc(48)
                    mkText(string.format("%s  ·  %s", d.title, human(d.bytes)), textSize(ctx.appdock, sc(13), sc(9)), false, pal.ink, w - sc(40)):paintTo(bb, x + sc(20), ry)
                    InkUI.roundedRect(bb, x + sc(20), ry + sc(24), w - sc(40), sc(9), pal.variant, sc(4))
                    InkUI.roundedRect(bb, x + sc(20), ry + sc(24), math.max(sc(8), round((w - sc(40)) * d.bytes / top)), sc(9), pal.accent, sc(4))
                end
            end }, 0, y)
            y = y + rows_h + sc(14)
        end
        return y
    end
end

-- Home grid ---------------------------------------------------------------------------------------------
local function openCategory(ctx, id, origin)
    local instance, context, manager = ctx.instance, ctx.context, ctx.manager
    local function apply()
        instance.settings_category = id
        instance.settings_sub = nil
        instance.settings_query = nil
    end
    if not InkUI.canTransition(ctx.appdock, context) then
        apply(); context.requestRebuild("ui"); return
    end
    InkUI.flood{
        appdock = ctx.appdock, origin = origin, pal = ctx.pal, direction = "down",
        mid = apply,
        build_new = function() return manager:_buildSettingsPane(instance, context) end,
        pane_x = context.dimen.x, pane_y = context.dimen.y,
        done = function() InkUI.quietRebuild(context, instance) end,
        instant = function() context.requestRebuild("ui") end,
    }
end

local function searchBar(ctx, content, y)
    local m = ctx.margin
    local bar = Search:new{
        width = ctx.W - m * 2, height = sc(60), pal = ctx.pal, appdock = ctx.appdock, page = ctx.page,
        query = ctx.query,
        callback = function() ctx.manager:showSettingsSearch(ctx.instance, ctx.context) end,
        on_clear = function() ctx.instance.settings_query = nil; ctx.context.requestRebuild("ui") end,
    }
    entry(content, bar, m, y)
    return y + sc(60)
end

local function buildGrid(ctx, ids)
    local pal, m = ctx.pal, ctx.margin
    local content = ctx.content
    local cols = 3
    local gap = sc(14)
    local tile_w = math.floor((ctx.W - m * 2 - gap * (cols - 1)) / cols)
    local y0 = ctx.grid_y
    local shown = {}
    for _, id in ipairs(ids) do if ctx.data.category_by_id[id] then shown[#shown + 1] = id end end
    local row_count = math.max(1, math.ceil(#shown / cols))
    local label_h, below, row_gap = sc(30), sc(16), sc(14)
    -- as big as possible, but all rows must fit
    local fit = math.floor((ctx.H - y0 - ctx.margin - row_count * (below + label_h) - (row_count - 1) * row_gap) / row_count)
    local plate = math.max(sc(80), math.min(round(tile_w * .70), sc(125), fit))
    local tile_h = plate + below + label_h
    for index, id in ipairs(shown) do
        local col, row = (index - 1) % cols + 1, math.floor((index - 1) / cols) + 1
        entry(content, Tile:new{
            id = id, title = categoryTitle(id, ctx.data.category_by_id[id]), width = tile_w, height = tile_h, plate = plate,
            pal = pal, appdock = ctx.appdock, page = ctx.page,
            callback = function(origin) openCategory(ctx, id, origin) end,
        }, m + (col - 1) * (tile_w + gap), y0 + (row - 1) * (tile_h + row_gap))
    end
end

-- Rows -----------------------------------------------------------------------------------------------------------------------
local function groupByPlan(id, rows)
    local plan = arrangement(id)
    if not plan then
        -- keep the module's own sections, in their order
        local groups, current = {}, nil
        for _, row in ipairs(rows) do
            if not current or current.title ~= row.section then
                current = { title = row.section, rows = {} }
                groups[#groups + 1] = current
            end
            current.rows[#current.rows + 1] = row
        end
        return groups
    end
    local by_id, used = {}, {}
    for _, row in ipairs(rows) do if row.id then by_id[row.id] = row end end
    local groups = {}
    for _, planned in ipairs(plan) do
        local group = { title = planned[1], rows = {} }
        for i = 2, #planned do
            local row = by_id[planned[i]]
            if row then group.rows[#group.rows + 1] = row; used[row] = true end
        end
        if #group.rows > 0 then groups[#groups + 1] = group end
    end
    local rest = {}
    for _, row in ipairs(rows) do if not used[row] then rest[#rest + 1] = row end end
    if #rest > 0 then groups[#groups + 1] = { title = T("Weitere", "More"), rows = rest } end
    return groups
end

local function groupSubRows(rows, default_title)
    local groups, current = {}, nil
    for _, row in ipairs(rows) do
        local section = row.section
        if not current or current.title ~= section then
            current = { title = section, rows = {} }
            groups[#groups + 1] = current
        end
        current.rows[#current.rows + 1] = row
    end
    if #groups == 1 and (groups[1].title == nil or groups[1].title == default_title) then groups[1].title = nil end
    return groups
end

local function decorateDockAI(ctx, rows)
    local manager = ctx.manager
    local ok, info = pcall(function() return manager.dockai:usage() end)
    if not ok or type(info) ~= "table" then return end
    if rows[1] and info.day_limit and info.day_limit > 0 then rows[1].meter = { value = (info.day_used or 0) / info.day_limit } end
    if rows[2] and info.week_limit and info.week_limit > 0 then rows[2].meter = { value = (info.week_used or 0) / info.week_limit } end
end

-- Public: build the pane ------------------------------------------------------------------------------------------------------------
function M.build(manager, instance, context, data)
    local appdock = manager.appdock
    local pal = InkUI.palette(Theme, appdock)
    instance._ink_gen = (instance._ink_gen or 0) + 1
    manager._settings_instance, manager._settings_context = instance, context
    local W, H = context.dimen.w, context.dimen.h
    local margin = sc(20)
    local pane = WidgetContainer:new{ dimen = Geom:new{ w = W, h = H } }
    local content = OverlapGroup:new{ dimen = pane.dimen, allow_mirroring = false }
    local page = {}
    local ctx = {
        manager = manager, instance = instance, context = context, data = data, appdock = appdock, pal = pal,
        W = W, H = H, margin = margin, content = content, page = page, gen = instance._ink_gen,
        content_w = W - margin * 2 - ScrollableContainer:getScrollbarWidth(),
    }
    entry(content, Block:new{ width = W, height = H, color = pal.background }, 0, 0)

    local query = type(instance.settings_query) == "string" and (instance.settings_query:gsub("^%s+", ""):gsub("%s+$", "")) or ""
    ctx.query = query
    local sub = query == "" and instance.settings_sub or nil
    if query ~= "" then instance.settings_sub = nil end
    local cat = instance.settings_category
    if not data.category_by_id[cat or ""] then cat = "home" end
    local mode = query ~= "" and "search" or (sub and "sub" or (cat == "home" and "home" or "category"))

    local function setView(top)
        page.view = { x = context.dimen.x, y = context.dimen.y + top, w = W, h = H - top }
    end
    local function listArea(top)
        ctx.list_y = top
        ctx.list_h = H - top - sc(8)
        setView(top)
    end

    if mode == "home" then
        local title = mkText(T("Einstellungen", "Settings"), textSize(appdock, sc(32), sc(18)), true, pal.ink, W - margin * 2)
        entry(content, title, margin + sc(2), margin)
        local y = margin + title:getSize().h + sc(16)
        y = searchBar(ctx, content, y)
        ctx.grid_y = y + sc(34)
        setView(0)
        buildGrid(ctx, HOME_TILES)
    else
        local groups, title, crumb, note, extras
        local category = data.category_by_id[cat]
        if mode == "search" then
            -- "wifi", "Wi-Fi" and "wi fi" all find the same row
            local function flat(text) return (tostring(text or ""):lower():gsub("[%s%-_%.·,:/]+", "")) end
            local needle = flat(query)
            groups = {}
            for _, c in ipairs(data.categories) do
                local matched = {}
                for _, row in ipairs(data.rows_by_category[c.id] or {}) do
                    if needle ~= "" and flat((row.title or "") .. " " .. (row.subtitle or "")):find(needle, 1, true) then matched[#matched + 1] = row end
                end
                if #matched > 0 then groups[#groups + 1] = { title = categoryTitle(c.id, c), rows = matched } end
            end
            title = T("Suchergebnisse", "Search results")
            crumb = string.format(T("für „%s“", "for “%s”"), query)
        elseif mode == "sub" then
            local ok, rows = pcall(sub.rows)
            rows = ok and type(rows) == "table" and rows or {}
            groups = groupSubRows(rows, sub.title)
            title = sub.title
            local parent = sub.parent
            crumb = parent and parent.title or categoryTitle(cat, category)
            note = sub.note
        else
            local rows = data.rows_by_category[cat] or {}
            if cat == "dockai" then decorateDockAI(ctx, rows) end
            groups = groupByPlan(cat, rows)
            title = categoryTitle(cat, category)
            if cat == "display" then
                extras = function(list, y)
                    entry(list, Preview:new{
                        width = ctx.content_w, height = sc(150), pal = pal, appdock = appdock, page = page, night = data.night_mode,
                        callback = function() manager:toggleNightMode(context) end,
                    }, 0, y)
                    return y + sc(150) + sc(6)
                end
            elseif cat == "storage" and data.storage then
                extras = storageBlock(ctx, data.storage)
            end
        end
        local top = header(ctx, content, title, crumb, function() M.goBack(manager, instance) end)
        if mode == "search" then
            -- keep the field visible so the search can be changed or cleared right here
            top = searchBar(ctx, content, top) + sc(16)
        end
        listArea(top)
        local opts = {}
        if note then opts.top = noteCard(ctx, note) end
        if extras and mode == "category" then
            opts.top = extras
        end
        if #groups == 0 then
            groups = {}
            opts.top = function(list, y)
                local msg = mkBox(mode == "search" and T("Keine Einstellung gefunden. Versuche einen anderen Suchbegriff.", "No setting found. Try a different search.")
                    or T("Hier gibt es nichts einzustellen.", "Nothing to set here."), textSize(appdock, sc(15), sc(10)), false, pal.ink2, ctx.content_w - sc(20))
                entry(list, msg, sc(10), y + sc(10))
                return y + msg:getSize().h + sc(20)
            end
        end
        local list = buildList(ctx, groups, opts)
        entry(content, list, margin, top)
    end
    pane[1] = content
    pane.settings_layout = {
        category = cat, mode = mode, android_style = false, ink_ui = true, has_search = true, uses_scroll = true,
        search_query = query, sub_page = sub and sub.title or nil,
        text_scale = data.accessibility_settings and data.accessibility_settings.text_scale or 1,
        high_contrast = data.accessibility_settings and data.accessibility_settings.high_contrast == true,
        workspace_enabled = data.workspace_settings and data.workspace_settings.restore_enabled == true,
        keyboard_enabled = data.keyboard_enabled,
        integrity = data.integrity,
        has_appearance_preview = mode == "category" and cat == "display",
        row_count = 0,
    }
    return pane
end

-- Navigation -----------------------------------------------------------------------------------------------------------------------------
-- Moves one step back (query -> sub page -> category -> home). Returns
-- false at the top level, "async" while a slide runs, true when done at once.
function M.goBack(manager, instance)
    local context = manager._settings_context
    local cat = instance.settings_category
    local function apply()
        if instance.settings_query and instance.settings_query ~= "" then
            instance.settings_query = nil
        elseif instance.settings_sub then
            instance.settings_sub = instance.settings_sub.parent
        elseif cat and cat ~= "home" then
            instance.settings_category = "home"
        end
    end
    local at_top = not (instance.settings_query and instance.settings_query ~= "") and not instance.settings_sub
        and (cat == nil or cat == "home")
    if at_top then return false end
    if not context or not InkUI.canTransition(manager.appdock, context) then
        apply()
        if context and context.requestRebuild then context.requestRebuild("ui") end
        return "async"
    end
    InkUI.push{
        appdock = manager.appdock, direction = "right",
        rect = { x = context.dimen.x, y = context.dimen.y, w = context.dimen.w, h = context.dimen.h },
        mid = apply,
        build_new = function() return manager:_buildSettingsPane(instance, context) end,
        pane_x = context.dimen.x, pane_y = context.dimen.y,
        done = function() InkUI.quietRebuild(context, instance) end,
        instant = function() context.requestRebuild("ui") end,
    }
    return "async"
end

-- Opens a sub page with a slide. Returns false when the caller should do it itself.
function M.openPage(manager, instance, context, page)
    local function apply()
        instance.settings_sub = page
        instance.settings_query = nil
    end
    if not InkUI.canTransition(manager.appdock, context) then return false end
    InkUI.push{
        appdock = manager.appdock, direction = "left",
        rect = { x = context.dimen.x, y = context.dimen.y, w = context.dimen.w, h = context.dimen.h },
        mid = apply,
        build_new = function() return manager:_buildSettingsPane(instance, context) end,
        pane_x = context.dimen.x, pane_y = context.dimen.y,
        done = function() InkUI.quietRebuild(context, instance) end,
        instant = function() context.requestRebuild("ui") end,
    }
    return true
end

return M
