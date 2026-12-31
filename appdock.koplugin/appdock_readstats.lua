--[[--
AppDock 10: "Reading stats" card and the improved "Continue reading" card
for the home screen.

* Stats card (replaces the old Device card): the reading pet lives here (so it
  no longer covers the date / battery in the hero card) next to today's
  reading, streak and the last 7 days. The view is configurable:
  "text", "bars" (7 days + daily goal line) or "ring" (daily goal ring).
  Tap the card: view changes (text > bars > ring). Tap the pet: its status.
* Continue-reading card: cover, title, author, progress bar and percent;
  one tap opens the book in DReader.

Both cards are drawn inside a "plate" (frame / skin) that the home screen
passes in, so they look exactly like the other info cards.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local Layout = require("appdock_layout")

local pet_ok, Pet = pcall(require, "appdock_pet")
if not pet_ok then Pet = nil end
local features_ok, Features = pcall(require, "appdock_features")
if not features_ok then Features = nil end

local Screen = Device.screen
local function scale(n) return Screen:scaleBySize(n) end

local ReadStats = {}

ReadStats.MODES = { "text", "bars", "ring" }

local BLACK = Blitbuffer.COLOR_BLACK
local GRAY = Blitbuffer.COLOR_GRAY_B or Blitbuffer.COLOR_LIGHT_GRAY
local DARK = Blitbuffer.COLOR_GRAY_4 or Blitbuffer.COLOR_DARK_GRAY or BLACK

local STRINGS = {
    en = {
        title = "Reading", today = "Today", min = "min", streak = "Streak", days = "d",
        goal = "Goal", week = "Last 7 days", of = "of",
        cont = "Continue reading", none = "Open a book and it appears here",
        resume = "Resume", done = "Finished", by = "by",
    },
    de = {
        title = "Lesen", today = "Heute", min = "min", streak = "Serie", days = "Tage",
        goal = "Ziel", week = "Letzte 7 Tage", of = "von",
        cont = "Weiterlesen", none = "Öffne ein Buch, dann erscheint es hier",
        resume = "Weiter", done = "Gelesen", by = "von",
    },
}

local function t(appdock, key)
    local lang = appdock and appdock.settings and appdock.settings.language == "de" and "de" or "en"
    return STRINGS[lang][key] or STRINGS.en[key] or key
end

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

local function featureConfig(appdock)
    local settings = appdock.settings
    settings.features = type(settings.features) == "table" and settings.features or {}
    return settings.features
end

function ReadStats.mode(appdock)
    local mode = featureConfig(appdock).stats_mode
    if mode == "bars" or mode == "ring" then return mode end
    return "text"
end

function ReadStats.setMode(appdock, mode)
    local valid = false
    for _, m in ipairs(ReadStats.MODES) do if m == mode then valid = true end end
    featureConfig(appdock).stats_mode = valid and mode or "text"
    if type(appdock._saveSettings) == "function" then pcall(appdock._saveSettings, appdock) end
end

function ReadStats.nextMode(appdock)
    local current = ReadStats.mode(appdock)
    for index, m in ipairs(ReadStats.MODES) do
        if m == current then
            ReadStats.setMode(appdock, ReadStats.MODES[index % #ReadStats.MODES + 1])
            return
        end
    end
end

---------------------------------------------------------------------------
-- Data
---------------------------------------------------------------------------

local function noon(offset_days)
    local d = os.date("*t")
    return os.time{ year = d.year, month = d.month, day = d.day, hour = 12 } - (offset_days or 0) * 86400
end

--- { week = {min x7, oldest first}, today_min, goal_min, streak, mood, stage, species, level }
function ReadStats.data(appdock)
    local data = { week = { 0, 0, 0, 0, 0, 0, 0 }, today_min = 0, goal_min = 20, streak = 0 }
    if not Pet then return data end
    local ok = pcall(function()
        local cfg = Pet.config(appdock)
        local status = Pet.status(appdock)
        data.goal_min = Pet.GOAL_MINUTES or 20
        data.today_min = status.today_min
        data.streak = status.streak
        data.mood, data.stage, data.level = status.mood, status.stage, status.level
        data.species = cfg.species
        for index = 1, 7 do
            local seconds = cfg.days[os.date("%Y-%m-%d", noon(7 - index))] or 0
            data.week[index] = math.floor(seconds / 60)
        end
    end)
    if not ok then return data end
    return data
end

--- The book to continue: the open one, else the most recent one.
function ReadStats.currentBook(appdock)
    if not Features then return nil end
    local file
    local document = appdock.ui and appdock.ui.document
    if document and type(document.file) == "string" then file = document.file end
    local book
    if Features.shelfData then
        local ok, shelf = pcall(Features.shelfData, 1)
        if ok and shelf and shelf.recent and shelf.recent[1] then
            book = shelf.recent[1]
            if file and book.file ~= file then book = nil end
        end
    end
    if not book and file then
        book = { file = file, title = file:match("([^/\\]+)$") or file }
        if Features.percentFinished then book.progress = Features.percentFinished(file) end
    end
    if not book then return nil end
    if Features.bookMeta then
        local title, authors = Features.bookMeta(book.file)
        if title and title ~= "" then book.title = title end
        book.authors = authors
    end
    return book
end

---------------------------------------------------------------------------
-- Drawing helpers
---------------------------------------------------------------------------

local Canvas = Widget:extend{ w = 0, h = 0, draw = nil }

function Canvas:init() self.dimen = Geom:new{ w = self.w, h = self.h } end
function Canvas:getSize() return self.dimen end
function Canvas:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    if self.draw then pcall(self.draw, bb, x, y, self.w, self.h) end
end

local function drawRing(bb, cx, cy, radius, thick, fraction)
    for deg = 0, 359, 3 do
        local angle = math.rad(deg - 90)
        local color = (deg / 360 < fraction) and BLACK or GRAY
        for r = radius - thick, radius do
            local px = cx + math.floor(math.cos(angle) * r + 0.5)
            local py = cy + math.floor(math.sin(angle) * r + 0.5)
            bb:paintRect(px, py, 2, 2, color)
        end
    end
end

local function label(text, size, max_width, bold, color)
    return TextWidget:new{
        text = text, face = Font:getFace("smallinfofont", size), bold = bold or false,
        fgcolor = color or BLACK, max_width = max_width, padding = 0,
    }
end

local function fit(text, max_width, size)
    -- Cut the text so that it fits max_width.
    local widget = TextWidget:new{ text = text, face = Font:getFace("smallinfofont", size), max_width = max_width, padding = 0 }
    local ok, w = pcall(widget.getWidth, widget)
    if widget.free then pcall(widget.free, widget) end
    return text, ok and w or 0
end

--- Opens the bookshelf page (page 0 of the home screen) if the shelf is on.
function ReadStats.openShelf(home, appdock)
    if not home or not Features or not Features.isShelfEnabled then return false end
    local ok, enabled = pcall(Features.isShelfEnabled, appdock)
    if not ok or not enabled then return false end
    local called, result = pcall(home._showPage, home, 0)
    return called and result ~= false
end

function ReadStats.shelfEnabled(appdock)
    if not Features or not Features.isShelfEnabled then return false end
    local ok, enabled = pcall(Features.isShelfEnabled, appdock)
    return ok and enabled == true
end

---------------------------------------------------------------------------
-- Shelf glow: soft light on the left edge of the first home page. It hints
-- that the bookshelf sits to the left (swipe right, or tap the glow).
---------------------------------------------------------------------------

local ShelfGlow = InputContainer:extend{ appdock = nil, home = nil, width = 0, height = 0 }

function ShelfGlow:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    -- A little wider than what is drawn, so the tap target is easy to hit.
    self.ges_events = { TapGlow = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function ShelfGlow:getSize() return self.dimen end

local function ink(r, g, b)
    return require("appdock_color").make(r, g, b)
end
local function box(bb, x, y, w, h, c)
    require("appdock_color").paintRect(bb, x, y, w, h, c)
end

-- A red pixel bookmark hanging out of the left edge, with a little book on it.
function ShelfGlow:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local u = math.max(2, scale(2))
    local w, h = math.floor(self.width / u), 26
    local top = y + math.floor((self.height - h * u) / 2)
    local function r(gx, gy, gw, gh, c) box(bb, x + gx * u, top + gy * u, gw * u, gh * u, c) end
    for row = 0, h - 1 do
        -- swallow-tail notch at the free end
        local notch = math.max(0, 5 - math.floor(math.abs(row - (h - 1) / 2) / 1.5))
        r(0, row, w - notch, 1, ink(60, 20, 20))
        if row > 0 and row < h - 1 then r(0, row, w - notch - 1, 1, ink(188, 52, 48)) end
    end
    r(1, 8, 6, 10, ink(255, 244, 214)); r(2, 9, 1, 8, ink(188, 52, 48)); r(4, 11, 2, 1, ink(60, 20, 20)); r(4, 13, 2, 1, ink(60, 20, 20))
end

function ShelfGlow:onTapGlow()
    return ReadStats.openShelf(self.home, self.appdock)
end

---------------------------------------------------------------------------
-- One-time hint: the reading pet points at the shelf until it was visited.
---------------------------------------------------------------------------

local ShelfHint = InputContainer:extend{ appdock = nil, home = nil, width = 0, height = 0, enabled = false }

function ShelfHint:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = { TapHint = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function ShelfHint:getSize() return self.dimen end
function ShelfHint:paintTo() end -- drawn by painter(), which sits on top

function ShelfHint:painter()
    local hint = self
    local painter = require("ui/widget/widget"):new{ dimen = Geom:new{ w = self.width, h = self.height } }
    function painter:paintTo(bb, x, y)
        hint.dimen.x, hint.dimen.y = x, y
        local w, h, t = hint.width, hint.height, math.max(2, scale(3))
        local dark, paper = ink(52, 40, 36), ink(255, 252, 240)
        box(bb, x + t, y, w - 2 * t, h, dark); box(bb, x, y + t, w, h - 2 * t, dark)
        box(bb, x + t, y + t, w - 2 * t, h - 2 * t, paper)
        local size = math.min(scale(56), h - scale(16))
        pcall(function()
            local Pet = require("appdock_pet")
            Pet.paintSprite(bb, x + scale(8), y + math.floor((h - size) / 2), size, Pet.config(hint.appdock).species, "happy", "adult")
        end)
        local de = hint.appdock.settings.language == "de"
        local function line(str, ty, px, bold)
            local label = require("ui/widget/textwidget"):new{ text = str, bold = bold, padding = 0,
                face = require("ui/font"):getFace("smallinfofont", px), fgcolor = dark, max_width = w - size - scale(56) }
            label:paintTo(bb, x + size + scale(18), ty)
            label:free()
        end
        line(de and "‹ Wisch mal nach rechts," or "‹ Swipe right,", y + scale(10), 14, true)
        line(de and "da stehen deine Bücher!" or "your books are there!", y + scale(32), 14, true)
        if not hint.enabled then
            line(de and "[ Aktivieren? Hier tippen ]" or "[ Turn it on? Tap here ]", y + scale(58), 13, true)
        end
        local close = require("ui/widget/textwidget"):new{ text = "✕", face = require("ui/font"):getFace("smallinfofont", 16), fgcolor = dark, padding = 0 }
        close:paintTo(bb, x + w - scale(24), y + scale(8))
        close:free()
    end
    return painter
end

function ShelfHint:onTapHint(_, ges)
    local Features = require("appdock_features")
    local shelf = Features.config(self.appdock).shelf
    local close = ges and ges.pos and ges.pos.x > self.dimen.x + self.width - scale(40)
        and ges.pos.y < self.dimen.y + scale(40)
    if close then
        shelf.hint_done = true
        self.home:build()
    else
        if not shelf.enabled then Features.setShelfEnabled(self.appdock, true) end
        self.home:_showPage(0)
    end
    if self.appdock._saveSettings then self.appdock:_saveSettings() end
    UIManager:setDirty(self.home, "ui")
    return true
end

function ReadStats.buildShelfHint(opts)
    local shelf = Features.config(opts.appdock).shelf
    if shelf.hint_done then return nil end
    opts.enabled = shelf.enabled
    return ShelfHint:new(opts)
end

function ReadStats.buildShelfGlow(opts)
    return ShelfGlow:new(opts)
end

---------------------------------------------------------------------------
-- Stats card
---------------------------------------------------------------------------

local StatsCard = InputContainer:extend{
    appdock = nil, home = nil, width = 0, height = 0, plate = nil,
}

function StatsCard:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = { TapStats = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    local appdock, w, h = self.appdock, self.width, self.height
    local pad = scale(12)
    local data = ReadStats.data(appdock)
    local entries = {}

    local x0 = pad + scale(8)
    self.pet_rect = nil
    if Pet and Pet.shownAt(appdock, "home") then
        local size = h - 2 * pad
        local pet_widget = Pet.widget(appdock, size, function() end)
        -- Taps on the pet are handled by this card (status), not by the pet widget.
        pet_widget.ges_events = {}
        entries[#entries + 1] = { widget = pet_widget, x = pad, y = pad }
        self.pet_rect = { x = pad, y = pad, w = size, h = size }
        x0 = pad + size + scale(10)
    end
    local cw = w - x0 - pad
    local mode = ReadStats.mode(appdock)
    local unit = t(appdock, "min")

    entries[#entries + 1] = {
        widget = label(t(appdock, "title"):upper(), scale(12), cw, true, DARK), x = x0, y = scale(8),
    }

    if mode == "text" then
        entries[#entries + 1] = {
            widget = label(string.format("%d %s", data.today_min, unit), scale(26), cw, true), x = x0, y = scale(24),
        }
        local line = string.format("%s %d %s  ·  %s %d/%d", t(appdock, "streak"), data.streak, t(appdock, "days"),
            t(appdock, "goal"), data.today_min, data.goal_min)
        entries[#entries + 1] = { widget = label(line, scale(13), cw, false, DARK), x = x0, y = h - pad - scale(14) }
    elseif mode == "bars" then
        local top, bottom = scale(26), h - pad - scale(4)
        local chart_h = bottom - top
        local max_min = math.max(data.goal_min * 1.25, 1)
        for _, m in ipairs(data.week) do if m > max_min then max_min = m end end
        entries[#entries + 1] = {
            widget = Canvas:new{ w = cw, h = chart_h, draw = function(bb, x, y, cwid, chh)
                local gap = scale(6)
                local bw = math.floor((cwid - 6 * gap) / 7)
                for index = 1, 7 do
                    local minutes = data.week[index]
                    local bh = math.max(minutes > 0 and scale(3) or scale(2), math.floor(chh * minutes / max_min))
                    local bx = x + (index - 1) * (bw + gap)
                    bb:paintRect(bx, y + chh - bh, bw, bh, index == 7 and BLACK or (minutes > 0 and DARK or GRAY))
                end
                -- daily goal line
                local gy = y + chh - math.floor(chh * data.goal_min / max_min)
                for dx = 0, cwid - 1, scale(8) do
                    bb:paintRect(x + dx, gy, scale(4), math.max(1, scale(1)), BLACK)
                end
            end },
            x = x0, y = top,
        }
    else -- ring
        local d = h - 2 * pad - scale(10)
        local fraction = math.min(1, data.today_min / math.max(1, data.goal_min))
        entries[#entries + 1] = {
            widget = Canvas:new{ w = d, h = d, draw = function(bb, x, y, wd)
                drawRing(bb, x + math.floor(wd / 2), y + math.floor(wd / 2), math.floor(wd / 2) - 1, scale(5), fraction)
            end },
            x = x0, y = scale(26) - scale(8) + math.floor((h - 2 * pad - d) / 2) + scale(6),
        }
        local tx = x0 + d + scale(12)
        entries[#entries + 1] = {
            widget = label(string.format("%d / %d %s", data.today_min, data.goal_min, unit), scale(20), w - tx - pad, true),
            x = tx, y = scale(30),
        }
        entries[#entries + 1] = {
            widget = label(string.format("%s %d %s", t(appdock, "streak"), data.streak, t(appdock, "days")), scale(13), w - tx - pad, false, DARK),
            x = tx, y = h - pad - scale(14),
        }
    end

    local content = Layout.FixedStack:new{ width = w, height = h, entries = entries }
    self[1] = self.plate and self.plate(content, w, h) or content
end

function StatsCard:onTapStats(_, gesture_event)
    local pos = gesture_event and gesture_event.pos
    if not pos then return false end
    local r = self.pet_rect
    if r and Pet and pos.x >= self.dimen.x + r.x and pos.x < self.dimen.x + r.x + r.w
        and pos.y >= self.dimen.y + r.y and pos.y < self.dimen.y + r.y + r.h then
        Pet.showStatus(self.appdock)
        return true
    end
    ReadStats.nextMode(self.appdock)
    if self.home then
        self.home:build()
        UIManager:setDirty(self.home, "ui")
    end
    return true
end

function ReadStats.buildStatsCard(opts)
    return StatsCard:new(opts)
end

---------------------------------------------------------------------------
-- Continue-reading card
---------------------------------------------------------------------------

local ReadingCard = InputContainer:extend{
    appdock = nil, home = nil, width = 0, height = 0, plate = nil,
}

function ReadingCard:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = { TapReading = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    local appdock, w, h = self.appdock, self.width, self.height
    local pad = scale(12)
    local book = ReadStats.currentBook(appdock)
    self.book = book
    local entries = {}
    local x0 = pad + scale(8)

    local head_x = book and pad + math.floor((h - 2 * pad) * 0.68) + scale(12) or x0
    entries[#entries + 1] = {
        widget = label(t(appdock, "cont"):upper(), scale(12), w - head_x - pad, true, DARK), x = head_x, y = scale(8),
    }
    if not book then
        entries[#entries + 1] = {
            widget = label(t(appdock, "none"), scale(16), w - x0 - pad, false),
            x = x0, y = scale(34),
        }
    else
        -- Cover (or a plain book spine as placeholder)
        local ch = h - 2 * pad
        local cw = math.floor(ch * 0.68)
        local cover
        if Features and Features.coverFor then
            local ok, bb = pcall(Features.coverFor, book.file, cw, ch, book.cover)
            if ok then cover = bb end
        end
        entries[#entries + 1] = {
            widget = Canvas:new{ w = cw, h = ch, draw = function(bb, x, y, wd, ht)
                if cover then
                    local bw, bh = cover:getWidth(), cover:getHeight()
                    local ox, oy = x + math.floor((wd - bw) / 2), y + math.floor((ht - bh) / 2)
                    bb:blitFrom(cover, ox, oy, 0, 0, bw, bh)
                    bb:paintBorder(ox, oy, bw, bh, 1, DARK)
                else
                    bb:paintRect(x, y, wd, ht, GRAY)
                    bb:paintRect(x, y, scale(5), ht, DARK)
                    bb:paintBorder(x, y, wd, ht, 1, DARK)
                end
            end },
            x = pad, y = pad,
        }
        local tx = pad + cw + scale(12)
        local tw = w - tx - pad
        entries[#entries + 1] = { widget = label(book.title or "", scale(17), tw, true), x = tx, y = scale(26) }
        local sub = book.authors and book.authors ~= "" and (t(appdock, "by") .. " " .. book.authors) or nil
        if sub then
            entries[#entries + 1] = { widget = label(sub, scale(13), tw, false, DARK), x = tx, y = scale(26) + scale(24) }
        end
        local progress = math.max(0, math.min(1, tonumber(book.progress) or 0))
        local percent = math.floor(progress * 100 + 0.5)
        local bar_y = h - pad - scale(8)
        local pct_text = progress >= 0.98 and t(appdock, "done") or (percent .. " %")
        local pct_widget = label(pct_text, scale(14), scale(70), true)
        local pct_w = scale(54)
        entries[#entries + 1] = {
            widget = Canvas:new{ w = tw - pct_w - scale(8), h = scale(8), draw = function(bb, x, y, wd, ht)
                bb:paintRect(x, y, wd, ht, GRAY)
                bb:paintRect(x, y, math.max(0, math.floor(wd * progress)), ht, BLACK)
            end },
            x = tx, y = bar_y,
        }
        entries[#entries + 1] = { widget = pct_widget, x = tx + tw - pct_w, y = bar_y - scale(8) }
    end

    local content = Layout.FixedStack:new{ width = w, height = h, entries = entries }
    self[1] = self.plate and self.plate(content, w, h) or content
end

function ReadingCard:onTapReading()
    local book = self.book
    if not book or not Features or not Features.openBook then return false end
    Features.openBook(self.appdock, self.home, book.file)
    return true
end

function ReadStats.buildReadingCard(opts)
    return ReadingCard:new(opts)
end

return ReadStats
