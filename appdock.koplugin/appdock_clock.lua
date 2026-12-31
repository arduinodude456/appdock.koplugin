--[[--
AppDock Clock: analog clock face, alarms and a timer.

The engine (alarms + timer) lives in this module and not in the Analog Clock
pane, so it keeps working when the app is closed:

* While the reader is awake a UIManager task checks what is due.
* Before the reader sleeps, the next due alarm/timer is also registered with
  KOReader's WakeupMgr (RTC wake alarm). The reader wakes by itself, the ring
  screen is shown and the usual "go back to sleep in 30 s" is cancelled.

State is stored in <settings>/appdock_clock.lua, so alarms and a running timer
survive a restart of KOReader.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local Screen = Device.screen

local Clock = {}

local function scale(value) return Screen:scaleBySize(value) end

local function isGerman()
    local ok, language = pcall(function() return G_reader_settings:readSetting("language") end)
    return ok and type(language) == "string" and language:sub(1, 2) == "de"
end

-- Tiny DE/EN switch; the rest of AppDock follows the UI language the same way.
local function T(de, en) return isGerman() and de or en end

---------------------------------------------------------------------------
-- Storage
---------------------------------------------------------------------------
local store, data

local function openStore()
    if store then return store end
    local LuaSettings = require("luasettings")
    store = LuaSettings:open(DataStorage:getSettingsDir() .. "/appdock_clock.lua")
    return store
end

local function normalize(raw)
    raw = type(raw) == "table" and raw or {}
    local result = { alarms = {}, next_id = tonumber(raw.next_id) or 1, snooze = nil,
        timer = { duration = 300, state = "idle", end_epoch = nil, remaining = nil },
        snooze_minutes = tonumber(raw.snooze_minutes) or 5 }
    for _i, alarm in ipairs(type(raw.alarms) == "table" and raw.alarms or {}) do
        if type(alarm) == "table" and tonumber(alarm.hour) and tonumber(alarm.min) then
            local days = {}
            for _j, day in ipairs(type(alarm.days) == "table" and alarm.days or {}) do
                if tonumber(day) and day >= 1 and day <= 7 then days[#days + 1] = math.floor(day) end
            end
            result.alarms[#result.alarms + 1] = {
                id = tonumber(alarm.id) or result.next_id,
                hour = math.max(0, math.min(23, math.floor(alarm.hour))),
                min = math.max(0, math.min(59, math.floor(alarm.min))),
                enabled = alarm.enabled == true,
                days = days,
                next = tonumber(alarm.next),
            }
            result.next_id = math.max(result.next_id, (tonumber(alarm.id) or 0) + 1)
        end
    end
    if type(raw.snooze) == "table" and tonumber(raw.snooze.epoch) then
        result.snooze = { epoch = tonumber(raw.snooze.epoch) }
    end
    if type(raw.timer) == "table" then
        local timer = raw.timer
        result.timer.duration = math.max(1, math.min(99 * 3600, tonumber(timer.duration) or 300))
        if timer.state == "running" and tonumber(timer.end_epoch) then
            result.timer.state, result.timer.end_epoch = "running", tonumber(timer.end_epoch)
        elseif timer.state == "paused" and tonumber(timer.remaining) then
            result.timer.state, result.timer.remaining = "paused", tonumber(timer.remaining)
        end
    end
    return result
end

local function load()
    if data then return data end
    data = normalize(openStore():readSetting("data"))
    return data
end

local function save()
    if not data then return end
    local s = openStore()
    s:saveSetting("data", data)
    pcall(s.flush, s)
end

function Clock.data() return load() end

---------------------------------------------------------------------------
-- Alarm maths
---------------------------------------------------------------------------
local function daySet(alarm)
    local set, any = {}, false
    for _i, day in ipairs(alarm.days or {}) do set[day] = true; any = true end
    return set, any
end

-- First moment after `from` at which the alarm should ring.
local function nextOccurrence(alarm, from)
    local set, any = daySet(alarm)
    local t = os.date("*t", from)
    for offset = 0, 8 do
        local candidate = os.time{ year = t.year, month = t.month, day = t.day + offset,
            hour = alarm.hour, min = alarm.min, sec = 0 }
        if candidate and candidate > from then
            local weekday = os.date("*t", candidate).wday
            if not any or set[weekday] then return candidate end
        end
    end
    return nil
end

function Clock.addAlarm(hour, minute)
    local d = load()
    local alarm = { id = d.next_id, hour = hour or 7, min = minute or 0, enabled = true, days = {} }
    d.next_id = d.next_id + 1
    alarm.next = nextOccurrence(alarm, os.time())
    d.alarms[#d.alarms + 1] = alarm
    save(); Clock.reschedule()
    return alarm
end

function Clock.findAlarm(id)
    for index, alarm in ipairs(load().alarms) do
        if alarm.id == id then return alarm, index end
    end
end

function Clock.updateAlarm(alarm)
    if alarm.enabled then alarm.next = nextOccurrence(alarm, os.time()) else alarm.next = nil end
    save(); Clock.reschedule()
end

function Clock.removeAlarm(id)
    local _alarm, index = Clock.findAlarm(id)
    if index then table.remove(load().alarms, index) end
    save(); Clock.reschedule()
end

-- Soonest enabled alarm (or snooze): epoch.
function Clock.nextAlarm()
    local d = load()
    local best
    for _i, alarm in ipairs(d.alarms) do
        if alarm.enabled and alarm.next and (not best or alarm.next < best) then best = alarm.next end
    end
    if d.snooze and (not best or d.snooze.epoch < best) then best = d.snooze.epoch end
    return best
end

---------------------------------------------------------------------------
-- Timer
---------------------------------------------------------------------------
function Clock.timerRemaining()
    local timer = load().timer
    if timer.state == "running" then return math.max(0, timer.end_epoch - os.time()) end
    if timer.state == "paused" then return timer.remaining or timer.duration end
    return timer.duration
end

function Clock.setTimerDuration(seconds)
    local timer = load().timer
    if timer.state ~= "idle" then return end
    timer.duration = math.max(5, math.min(99 * 3600, math.floor(seconds)))
    save()
end

function Clock.startTimer()
    local timer = load().timer
    if timer.state == "paused" then
        timer.end_epoch = os.time() + (timer.remaining or timer.duration)
    else
        timer.end_epoch = os.time() + timer.duration
    end
    timer.state, timer.remaining = "running", nil
    save(); Clock.reschedule()
end

function Clock.pauseTimer()
    local timer = load().timer
    if timer.state ~= "running" then return end
    timer.remaining = math.max(1, timer.end_epoch - os.time())
    timer.state, timer.end_epoch = "paused", nil
    save(); Clock.reschedule()
end

function Clock.resetTimer()
    local timer = load().timer
    timer.state, timer.end_epoch, timer.remaining = "idle", nil, nil
    save(); Clock.reschedule()
end

---------------------------------------------------------------------------
-- Alarm sound (generated once, played through AppDock's audio backend)
---------------------------------------------------------------------------
local function wavPath() return DataStorage:getDataDir() .. "/appdock_alarm.wav" end

local function ensureWav()
    local path = wavPath()
    local existing = io.open(path, "rb")
    if existing then existing:close(); return path end
    local rate, seconds = 22050, 1.6
    local total = math.floor(rate * seconds)
    local pieces = {}
    local beep_len, gap_len = math.floor(rate * 0.11), math.floor(rate * 0.08)
    for i = 0, total - 1 do
        local sample = 0
        local slot = i % (beep_len + gap_len)
        local beep_index = math.floor(i / (beep_len + gap_len))
        if beep_index < 4 and slot < beep_len then
            local envelope = math.min(1, slot / 120, (beep_len - slot) / 120)
            sample = math.floor(math.sin(2 * math.pi * 1175 * i / rate) * 20000 * envelope)
        end
        if sample < 0 then sample = sample + 65536 end
        pieces[#pieces + 1] = string.char(sample % 256, math.floor(sample / 256))
    end
    local pcm = table.concat(pieces)
    local function u32(v) return string.char(v % 256, math.floor(v / 256) % 256, math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256) end
    local function u16(v) return string.char(v % 256, math.floor(v / 256) % 256) end
    local header = "RIFF" .. u32(36 + #pcm) .. "WAVEfmt " .. u32(16) .. u16(1) .. u16(1)
        .. u32(rate) .. u32(rate * 2) .. u16(2) .. u16(16) .. "data" .. u32(#pcm)
    local file = io.open(path, "wb")
    if not file then return nil end
    file:write(header, pcm)
    file:close()
    return path
end

---------------------------------------------------------------------------
-- Widgets
---------------------------------------------------------------------------
local function emptyBox(width, height)
    return CenterContainer:new{ dimen = Geom:new{ w = width, h = height }, HorizontalSpan:new{ width = 0 } }
end

local function box(width, height, background, radius, border, border_color)
    return FrameContainer:new{
        width = width, height = height, padding = 0, bordersize = border or 0,
        color = border_color, radius = radius or 0, background = background,
        emptyBox(width - 2 * (border or 0), height - 2 * (border or 0)),
    }
end

local function text(value, size, color, bold, face_name, max_width)
    return TextWidget:new{
        text = value, face = Font:getFace(face_name or "cfont", size), bold = bold ~= false,
        fgcolor = color, max_width = max_width, padding = 0,
    }
end

local Tap = InputContainer:extend{ width = nil, height = nil, callback = nil }

function Tap:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = { TapClock = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function Tap:paintTo(bb, x, y)
    local range = self.ges_events.TapClock[1].range
    range.x, range.y, range.w, range.h = x, y, self.width, self.height
    return InputContainer.paintTo(self, bb, x, y)
end

function Tap:onTapClock()
    if self.callback then self.callback() end
    return true
end

local function disc(bb, cx, cy, radius, color)
    for dy = -radius, radius do
        local half = math.floor(math.sqrt(radius * radius - dy * dy) + .5)
        bb:paintRect(cx - half, cy + dy, half * 2 + 1, 1, color)
    end
end

local function line(bb, x0, y0, x1, y1, thickness, color)
    local dx, dy = x1 - x0, y1 - y0
    local steps = math.max(1, math.floor(math.max(math.abs(dx), math.abs(dy))))
    for step = 0, steps do
        local px = math.floor(x0 + dx * step / steps - thickness / 2 + .5)
        local py = math.floor(y0 + dy * step / steps - thickness / 2 + .5)
        bb:paintRect(px, py, thickness, thickness, color)
    end
end

-- A hand that tapers from `w0` at the hub to `w1` at the tip, with a short tail.
local function hand(bb, cx, cy, angle, length, tail, w0, w1, color)
    local sx, sy = math.sin(angle), -math.cos(angle)
    local total = length + tail
    local steps = math.max(1, math.floor(total))
    for step = 0, steps do
        local distance = -tail + total * step / steps
        local mix = math.max(0, distance) / length
        local thickness = math.max(1, math.floor(w0 + (w1 - w0) * mix + .5))
        bb:paintRect(math.floor(cx + sx * distance - thickness / 2 + .5),
            math.floor(cy + sy * distance - thickness / 2 + .5), thickness, thickness, color)
    end
end

local ok_dither, Dither = pcall(require, "appdock_dither")

local function ditherRect(bb, x, y, w, h)
    if ok_dither then pcall(Dither.apply, bb, { x = x, y = y, w = w, h = h }) end
end

local function fill(bb, x, y, w, h, r, g, b)
    local color = Blitbuffer.ColorRGB32(r, g, b, 255)
    if bb.paintRectRGB32 then bb:paintRectRGB32(x, y, w, h, color) else bb:paintRect(x, y, w, h, color) end
end

-- Repaints one widget once a second, directly on the screen, with the fast
-- waveform. Stops as soon as the pane is rebuilt or its window is closed.
local function keepAlive(widget, x, y)
    widget.pos_x, widget.pos_y = x, y
    if widget.ticking then return end
    widget.ticking = true
    local owner
    local function tick()
        if widget.instance.clock_live ~= widget then return end
        local stack = UIManager._window_stack or {}
        local top = stack[#stack] and stack[#stack].widget
        owner = owner or top
        local open = false
        for _, window in ipairs(stack) do
            if window.widget == owner then open = true end
        end
        if not open then return end
        if top == owner and not Device.screen_saver_mode then
            local minute = os.date("%H%M")
            local ok = widget.minutely and widget.minute == minute or pcall(function()
                widget.minute = minute
                widget:draw(Screen.bb, widget.pos_x, widget.pos_y)
                local refresh = widget.minutely and Screen.refreshUI or Screen.refreshFast
                refresh(Screen, widget.pos_x, widget.pos_y, widget.dimen.w, widget.dimen.h)
            end)
            if not ok then return end
        end
        UIManager:scheduleIn(1, tick)
    end
    UIManager:scheduleIn(1, tick)
end

local FaceWidget = Widget:extend{ dimen = nil, palette = nil, time = nil, instance = nil, minutely = true, minute = nil }

function FaceWidget:paintTo(bb, x, y)
    self:draw(bb, x, y)
    if bb == Screen.bb then keepAlive(self, x, y) end
end

-- A library clock: a ring of book spines around a parchment dial.
local Color = require("appdock_color")
local ROMAN = { "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X", "XI", "XII" }
local SPINES = { { 150, 40, 45 }, { 30, 80, 140 }, { 45, 115, 65 }, { 205, 145, 35 },
    { 105, 55, 125 }, { 20, 120, 125 }, { 185, 85, 40 } }

function FaceWidget:draw(bb, x, y)
    local colored = Color.isColor()
    local function ink(r, g, b) return Color.make(r, g, b, colored) end
    local function rect(rx, ry, w, h, c) Color.paintRect(bb, rx, ry, w, h, c, colored) end
    local size = math.min(self.dimen.w, self.dimen.h)
    local R = math.floor(size / 2)
    local cx, cy = x + R, y + R
    local t = os.date("*t", self.time or os.time())
    local function circle(px, py, r, c)
        for dy = -r, r do
            local half = math.floor(math.sqrt(r * r - dy * dy) + .5)
            rect(px - half, py + dy, half * 2 + 1, 1, c)
        end
    end
    -- Stroke at `angle` from radius r0 to r1, width w0 tapering to w1.
    local function ray(angle, r0, r1, w0, w1, c)
        local sx, sy = math.sin(angle), -math.cos(angle)
        local n = math.max(1, math.floor(math.abs(r1 - r0)))
        for i = 0, n do
            local d = r0 + (r1 - r0) * i / n
            local w = math.max(1, math.floor(w0 + (w1 - w0) * i / n + .5))
            circle(math.floor(cx + sx * d + .5), math.floor(cy + sy * d + .5), math.floor(w / 2), c)
        end
    end
    local leather, gold, paper = ink(95, 45, 35), ink(215, 165, 55), ink(250, 240, 215)
    local dark = ink(50, 30, 25)
    circle(cx, cy, R, leather)
    circle(cx, cy, math.floor(R * .965), gold)
    circle(cx, cy, math.floor(R * .945), ink(70, 40, 30))
    -- 48 books of different heights, each with a gilt band.
    local book_w = math.max(4, math.floor(R * .088))
    for i = 0, 47 do
        local a = math.pi * 2 * i / 48
        local c = SPINES[(i * 3) % #SPINES + 1]
        local top = R * (.80 - ((i * 7) % 5) * .012)
        local sx, sy = math.sin(a), -math.cos(a)
        local col = ink(c[1], c[2], c[3])
        for d = math.floor(top), math.floor(R * .93) do
            local band = d > R * .885 and d < R * .902
            -- square-ended spine, painted across the radius
            for k = -math.floor(book_w / 2), math.floor(book_w / 2) do
                rect(math.floor(cx + sx * d - sy * k), math.floor(cy + sy * d + sx * k), 2, 2, band and gold or col)
            end
        end
    end
    circle(cx, cy, math.floor(R * .755), gold)
    circle(cx, cy, math.floor(R * .735), paper)
    for i = 0, 59 do
        local a = math.pi * 2 * i / 60
        if i % 5 == 0 then ray(a, R * .665, R * .71, R * .022, R * .022, leather)
        else ray(a, R * .69, R * .71, 2, 2, ink(170, 140, 100)) end
    end
    local numeral = math.max(10, math.floor(R * .10 / math.max(1, scale(1))))
    for hour = 1, 12 do
        local a = math.pi * 2 * hour / 12
        local label = TextWidget:new{ text = ROMAN[hour], face = Font:getFace("cfont", numeral),
            bold = true, fgcolor = Blitbuffer.COLOR_BLACK, padding = 0 }
        local s = label:getSize()
        label:paintTo(bb, math.floor(cx + math.sin(a) * R * .57 - s.w / 2),
            math.floor(cy - math.cos(a) * R * .57 - s.h / 2))
        label:free()
    end
    -- Open book below the hub.
    local bw, bh, by = math.floor(R * .22), math.floor(R * .17), math.floor(cy + R * .20)
    for col = -bw, bw do
        local k = math.abs(col) / bw
        local lift = math.floor(math.sin(k * math.pi) * bh * .25)
        rect(cx + col, by - lift, 1, bh + math.max(2, scale(2)), leather)
        rect(cx + col, by - lift - math.max(2, scale(2)), 1, bh, ink(255, 253, 245))
    end
    rect(cx - 1, by - scale(2), 3, bh, leather)
    for row = 1, 3 do
        local ly = by + math.floor(row * bh * .2) - scale(4)
        rect(cx - math.floor(bw * .8), ly, math.floor(bw * .6), math.max(1, scale(1)), ink(180, 155, 120))
        rect(cx + math.floor(bw * .2), ly, math.floor(bw * .6), math.max(1, scale(1)), ink(180, 155, 120))
    end
    -- Red bookmark ribbon.
    local rw = math.max(4, math.floor(R * .05))
    for col = 0, rw - 1 do
        local notch = math.floor((rw / 2 - math.abs(col - rw / 2)))
        rect(cx + math.floor(bw * .3) + col, by, 1, math.floor(bh * 1.6) - notch, ink(190, 35, 45))
    end
    -- Hands: a heavy hour hand and a quill-like minute hand.
    local ma = math.pi * 2 * t.min / 60
    local ha = math.pi * 2 * ((t.hour % 12) + t.min / 60) / 12
    ray(ha, -R * .08, R * .40, R * .065, R * .025, dark)
    ray(ma, -R * .12, R * .30, R * .025, R * .02, ink(25, 65, 130))
    ray(ma, R * .30, R * .50, R * .02, R * .07, ink(25, 65, 130))
    ray(ma, R * .50, R * .68, R * .07, 1, ink(25, 65, 130))
    ray(ma, R * .30, R * .60, 2, 2, paper)
    circle(cx, cy, math.floor(R * .05), gold)
    circle(cx, cy, math.floor(R * .018), leather)
end

function FaceWidget:getSize() return self.dimen end

-- Remaining time plus a progress bar whose dithered stripes move every second.
local TimerWidget = Widget:extend{ dimen = nil, palette = nil, instance = nil, format = nil }

function TimerWidget:draw(bb, x, y)
    local pal, w, h = self.palette, self.dimen.w, self.dimen.h
    local timer = load().timer
    local remaining = Clock.timerRemaining()
    bb:paintRect(x, y, w, h, pal.background)
    local label = text(self.format(remaining), scale(72),
        timer.state == "paused" and pal.on_variant or pal.on_surface, true)
    label:paintTo(bb, x + math.floor((w - label:getSize().w) / 2), y)
    label:free()
    local bar_h = scale(18)
    local by = y + h - bar_h
    local ratio = timer.state == "idle" and 1 or math.max(0, math.min(1, remaining / math.max(1, timer.duration)))
    local fill_w = math.floor(w * ratio)
    local step = math.max(2, scale(3))
    local phase = timer.state == "running" and (os.time() % 4) * scale(8) or 0
    for dx = 0, fill_w - 1, step do
        local stripe = (dx + phase) % scale(32) < scale(16)
        local mix = dx / w
        fill(bb, x + dx, by, math.min(step, fill_w - dx), bar_h,
            0, math.floor(stripe and 90 + 165 * mix or 40 * mix), 255)
    end
    bb:paintBorder(x, by, w, bar_h, math.max(1, scale(1)), Blitbuffer.COLOR_BLACK)
    ditherRect(bb, x, by, w, bar_h)
end

function TimerWidget:paintTo(bb, x, y)
    self:draw(bb, x, y)
    if bb == Screen.bb and load().timer.state == "running" then keepAlive(self, x, y) end
end

function TimerWidget:getSize() return self.dimen end

---------------------------------------------------------------------------
-- Ring screen
---------------------------------------------------------------------------
local RingScreen = InputContainer:extend{ title = "", subtitle = "", can_snooze = false, on_stop = nil, on_snooze = nil }

function RingScreen:init()
    local screen = Screen:getSize()
    self.dimen = Geom:new{ w = screen.w, h = screen.h }
    self.covers_fullscreen = true
    local pal = self.palette
    local margin = scale(28)
    local group = OverlapGroup:new{ dimen = self.dimen, allow_mirroring = false }
    table.insert(group, box(screen.w, screen.h, Blitbuffer.COLOR_WHITE))
    local function centered(widget, y)
        widget.overlap_offset = { math.floor((screen.w - widget:getSize().w) / 2), y }
        table.insert(group, widget)
        return y + widget:getSize().h
    end
    local y = math.floor(screen.h * 0.12)
    y = centered(text(self.title, scale(24), pal.on_variant, true, "cfont", screen.w - 2 * margin), y) + scale(18)
    y = centered(text(os.date("%H:%M"), scale(84), pal.on_surface, true, "cfont", screen.w - 2 * margin), y) + scale(18)
    if self.subtitle ~= "" then
        y = centered(text(self.subtitle, scale(20), pal.on_variant, false, "smallinfofont", screen.w - 2 * margin), y)
    end
    local button_h = scale(64)
    local button_w = screen.w - 2 * margin
    local by = math.floor(screen.h * 0.62)
    local function button(label, filled, callback)
        local bg = filled and pal.on_primary or pal.primary
        local fg = filled and Blitbuffer.COLOR_WHITE or pal.on_primary
        local tap = Tap:new{ width = button_w, height = button_h, callback = callback }
        local label_widget = text(label, scale(22), fg, true)
        tap[1] = FrameContainer:new{
            width = button_w, height = button_h, padding = 0, bordersize = 0,
            radius = math.floor(button_h / 2), background = bg,
            CenterContainer:new{ dimen = Geom:new{ w = button_w, h = button_h }, label_widget },
        }
        tap.overlap_offset = { margin, by }
        table.insert(group, tap)
        by = by + button_h + scale(16)
    end
    if self.can_snooze then
        button(string.format(T("Schlummern (%d Min.)", "Snooze (%d min)"), self.snooze_minutes or 5), false,
            function() if self.on_snooze then self.on_snooze() end end)
    end
    button(T("Stopp", "Stop"), true, function() if self.on_stop then self.on_stop() end end)
    self[1] = group
end

-- The power button silences the alarm as well.
function RingScreen:onSuspend()
    if self.on_stop then self.on_stop() end
end

---------------------------------------------------------------------------
-- Ringing
---------------------------------------------------------------------------
local ring_state

local function stopSound()
    if ring_state and ring_state.audio then pcall(ring_state.audio.stop, ring_state.audio) end
end

function Clock.isRinging() return ring_state ~= nil end

function Clock.stopRing()
    if not ring_state then return end
    local state = ring_state
    ring_state = nil
    UIManager:unschedule(state.loop)
    stopSound_ = nil
    if state.audio then pcall(state.audio.stop, state.audio) end
    if state.light_was_off then pcall(function() Device.powerd:turnOffFrontlight() end) end
    if state.widget then UIManager:close(state.widget) end
    UIManager:setDirty("all", "full")
    if Clock.onChange then pcall(Clock.onChange) end
    Clock.reschedule()
end

function Clock.ring(kind, palette)
    if ring_state then return end
    local d = load()
    local widget
    local state = { kind = kind, started = os.time() }
    ring_state = state
    local can_snooze = kind == "alarm"
    widget = RingScreen:new{
        palette = palette or Clock.palette,
        title = kind == "alarm" and T("Wecker", "Alarm") or T("Timer abgelaufen", "Timer finished"),
        subtitle = os.date("%A, %d. %B"),
        can_snooze = can_snooze, snooze_minutes = d.snooze_minutes,
        on_stop = function() Clock.stopRing() end,
        on_snooze = function()
            d.snooze = { epoch = os.time() + d.snooze_minutes * 60 }
            save()
            Clock.stopRing()
        end,
    }
    state.widget = widget
    UIManager:show(widget, "full")

    -- Keep the reader awake: cancel the "back to sleep" that follows an RTC wake.
    UIManager:scheduleIn(1, function()
        pcall(function() UIManager:unschedule(Device.suspend) end)
        pcall(function() UIManager:unschedule(Device.standby) end)
    end)
    pcall(function()
        if Device:hasFrontlight() and Device.powerd:isFrontlightOff() then
            state.light_was_off = true
            Device.powerd:turnOnFrontlight()
        end
    end)

    local wav = ensureWav()
    if wav then
        local ok_audio, Audio = pcall(require, "appdock_audio")
        if ok_audio and Audio and Audio.new then
            local ok_new, audio = pcall(Audio.new, wav)
            if ok_new and audio and audio.isAvailable and audio:isAvailable() then state.audio = audio end
        end
    end
    state.loop = function()
        if ring_state ~= state then return end
        -- Ring for at most five minutes.
        if os.time() - state.started > 300 then Clock.stopRing(); return end
        pcall(function()
            local Event = require("ui/event")
            UIManager:broadcastEvent(Event:new("InputEvent"))  -- resets auto-suspend timers
            UIManager:unschedule(Device.suspend)
        end)
        if state.audio then pcall(state.audio.startFrom, state.audio, 0) end
        UIManager:scheduleIn(2, state.loop)
    end
    state.loop()
    if Clock.onChange then pcall(Clock.onChange) end
end

---------------------------------------------------------------------------
-- Engine: checking, scheduling, RTC wakeups
---------------------------------------------------------------------------
local WAKE_LEAD = 10   -- seconds before the due time at which the RTC wakes the reader

function Clock.check(from_wake)
    local d = load()
    local now = os.time()
    local slack = from_wake and (WAKE_LEAD + 20) or 0
    local fired, changed
    for _i, alarm in ipairs(d.alarms) do
        if alarm.enabled and alarm.next and now + slack >= alarm.next then
            local late = now - alarm.next
            if late <= 600 then fired = fired or "alarm" end
            local _set, repeating = daySet(alarm)
            if repeating then
                alarm.next = nextOccurrence(alarm, math.max(now + slack, alarm.next))
            else
                alarm.enabled, alarm.next = false, nil
            end
            changed = true
        end
    end
    if d.snooze and now + slack >= d.snooze.epoch then
        if now - d.snooze.epoch <= 600 then fired = fired or "alarm" end
        d.snooze, changed = nil, true
    end
    local timer = d.timer
    if timer.state == "running" and now + slack >= timer.end_epoch then
        if now - timer.end_epoch <= 600 then fired = fired or "timer" end
        timer.state, timer.end_epoch, timer.remaining = "idle", nil, nil
        changed = true
    end
    if changed then save() end
    if fired then Clock.ring(fired) end
    Clock.reschedule()
end

-- Earliest moment anything is due, as an epoch.
function Clock.nextDue()
    local d = load()
    local best = Clock.nextAlarm()
    if d.timer.state == "running" and (not best or d.timer.end_epoch < best) then best = d.timer.end_epoch end
    return best
end

local function wakeupManager()
    local ok, manager = pcall(function() return Device.wakeup_mgr end)
    return ok and manager or nil
end

Clock._wake_cb = function()
    -- Runs on an RTC wake. Ring, and make sure the 30 s sleep timer does not win.
    Clock.check(true)
    UIManager:scheduleIn(1, function()
        if ring_state then pcall(function() UIManager:unschedule(Device.suspend) end) end
    end)
end

Clock._tick = function() Clock.check(false) end

function Clock.reschedule()
    UIManager:unschedule(Clock._tick)
    local manager = wakeupManager()
    if manager and manager.removeTasks then pcall(manager.removeTasks, manager, nil, Clock._wake_cb) end
    local due = Clock.nextDue()
    if not due then return end
    local now = os.time()
    -- Awake: a short polling tick (UIManager time stops while the reader sleeps,
    -- so never trust one long timer).
    UIManager:scheduleIn(math.max(1, math.min(due - now, 20)), Clock._tick)
    -- Asleep: let the RTC wake the reader slightly before the due time.
    if manager and manager.addTask then
        local ok, err = pcall(manager.addTask, manager, math.max(2, due - now - WAKE_LEAD), Clock._wake_cb)
        if not ok then logger.warn("AppDock clock: cannot set wake alarm: " .. tostring(err)) end
    end
end

function Clock.start(appdock)
    Clock.appdock = appdock
    load()
    -- Alarms that passed while the reader was off are not rung late; recompute.
    local now = os.time()
    for _i, alarm in ipairs(data.alarms) do
        if alarm.enabled and (not alarm.next or alarm.next < now - 600) then
            alarm.next = nextOccurrence(alarm, now)
            if not alarm.next then alarm.enabled = false end
        end
    end
    save()
    Clock.check(false)
end

-- Called by AppDock on Suspend / Resume.
function Clock.onSuspend() Clock.reschedule() end
function Clock.onResume() Clock.check(false) end

---------------------------------------------------------------------------
-- Formatting
---------------------------------------------------------------------------
local function pad2(value) return string.format("%02d", value) end

local function formatDuration(seconds)
    seconds = math.max(0, math.floor(seconds))
    local hours = math.floor(seconds / 3600)
    local minutes = math.floor((seconds % 3600) / 60)
    local secs = seconds % 60
    if hours > 0 then return string.format("%d:%02d:%02d", hours, minutes, secs) end
    return string.format("%02d:%02d", minutes, secs)
end

local function dayNames()
    if isGerman() then return { [1] = "So", [2] = "Mo", [3] = "Di", [4] = "Mi", [5] = "Do", [6] = "Fr", [7] = "Sa" } end
    return { [1] = "Sun", [2] = "Mon", [3] = "Tue", [4] = "Wed", [5] = "Thu", [6] = "Fri", [7] = "Sat" }
end

local DAY_ORDER = { 2, 3, 4, 5, 6, 7, 1 }

local function daysSummary(alarm)
    local set, any = daySet(alarm)
    if not any then return T("Einmalig", "Once") end
    local count = 0
    for _d = 1, 7 do if set[_d] then count = count + 1 end end
    if count == 7 then return T("Jeden Tag", "Every day") end
    if set[2] and set[3] and set[4] and set[5] and set[6] and count == 5 then return T("Werktags", "Weekdays") end
    local names, parts = dayNames(), {}
    for _i, day in ipairs(DAY_ORDER) do if set[day] then parts[#parts + 1] = names[day] end end
    return table.concat(parts, " ")
end

local function describeEpoch(epoch)
    local now = os.time()
    local today = os.date("*t", now)
    local target = os.date("*t", epoch)
    local midnight_today = os.time{ year = today.year, month = today.month, day = today.day, hour = 0 }
    local midnight_target = os.time{ year = target.year, month = target.month, day = target.day, hour = 0 }
    local diff_days = math.floor((midnight_target - midnight_today) / 86400 + .5)
    local clock = pad2(target.hour) .. ":" .. pad2(target.min)
    if diff_days <= 0 then return T("Heute ", "Today ") .. clock end
    if diff_days == 1 then return T("Morgen ", "Tomorrow ") .. clock end
    return dayNames()[target.wday] .. " " .. clock
end

---------------------------------------------------------------------------
-- Pane
---------------------------------------------------------------------------
function Clock.buildPane(manager, instance, context, deps)
    local pal = deps.palette
    Clock.palette = pal
    local width, height = context.dimen.w, context.dimen.h
    local margin, gap = scale(16), scale(10)
    local inner_w = width - 2 * margin
    local ui = instance.clock_ui
    if not ui then ui = { tab = "clock", page = 1 }; instance.clock_ui = ui end

    local pane = WidgetContainer:new{ dimen = Geom:new{ w = width, h = height } }
    local root = OverlapGroup:new{ dimen = pane.dimen, allow_mirroring = false }
    table.insert(root, box(width, height, pal.background))
    pane[1] = root

    local function rebuild(kind) if context.requestRebuild then context.requestRebuild(kind or "ui") end end
    local function add(widget, x, y)
        widget.overlap_offset = { x, y }
        table.insert(root, widget)
        return widget
    end
    local function label(value, x, y, size, color, bold, max_w, face)
        return add(text(value, size, color or pal.on_surface, bold, face, max_w), x, y)
    end
    local function centeredLabel(value, y, size, color, bold, max_w, face)
        local widget = text(value, size, color or pal.on_surface, bold, face, max_w or inner_w)
        return add(widget, math.floor((width - widget:getSize().w) / 2), y), widget:getSize().h
    end
    -- style: "filled" (accent), "tonal" (light accent), "plain" (surface)
    local function button(x, y, w, h, caption, style, callback, font_size)
        local bg = style == "filled" and pal.on_primary or (style == "tonal" and pal.primary or pal.surface)
        local fg = style == "filled" and Blitbuffer.COLOR_WHITE or (style == "tonal" and pal.on_primary or pal.on_surface)
        local tap = Tap:new{ width = w, height = h, callback = callback }
        tap[1] = FrameContainer:new{
            width = w, height = h, padding = 0, bordersize = style == "plain" and math.max(1, scale(1)) or 0,
            color = pal.outline, radius = math.floor(h / 2), background = bg,
            CenterContainer:new{ dimen = Geom:new{ w = w - 2, h = h }, text(caption, font_size or scale(14), fg, true, nil, w - scale(10)) },
        }
        return add(tap, x, y)
    end

    instance.clock_live = nil

    -- Tabs ------------------------------------------------------------------
    local tabs = {
        { id = "clock", title = T("Uhr", "Clock") },
        { id = "alarm", title = T("Wecker", "Alarm") },
        { id = "timer", title = "Timer" },
    }
    local tab_h = scale(42)
    local tab_w = math.floor((inner_w - gap * (#tabs - 1)) / #tabs)
    local tab_y = margin
    for index, tab in ipairs(tabs) do
        local active = ui.tab == tab.id
        button(margin + (index - 1) * (tab_w + gap), tab_y, tab_w, tab_h, tab.title, active and "filled" or "plain", function()
            ui.tab, ui.edit_id, ui.page = tab.id, nil, 1
            rebuild()
        end, scale(15))
    end
    local top = tab_y + tab_h + gap + scale(6)
    local bottom = height - margin

    -- Clock tab ---------------------------------------------------------------
    local function clockTab()
        local info_h = scale(44)
        local diameter = math.floor(math.min(inner_w, (bottom - top) - scale(200)))
        diameter = math.max(scale(160), diameter)
        local face_x = math.floor((width - diameter) / 2)
        instance.clock_live = add(FaceWidget:new{ dimen = Geom:new{ w = diameter, h = diameter },
            palette = pal, instance = instance }, face_x, top)
        local y = top + diameter + scale(14)
        local _w, h1 = centeredLabel(os.date("%H:%M"), y, scale(36), pal.on_surface, true)
        y = y + h1 + scale(2)
        local _w2, h2 = centeredLabel(os.date("%A, %d. %B"), y, scale(15), pal.on_variant, false, nil, "smallinfofont")
        y = y + h2 + scale(12)
        -- Status chips.
        local chips = {}
        local next_alarm = Clock.nextAlarm()
        if next_alarm then chips[#chips + 1] = { caption = "⏰ " .. describeEpoch(next_alarm), target = "alarm" } end
        local d = load()
        if d.timer.state ~= "idle" then
            local prefix = d.timer.state == "paused" and "⏸ " or "⏲ "
            chips[#chips + 1] = { caption = prefix .. formatDuration(Clock.timerRemaining()), target = "timer" }
        end
        if #chips == 0 then
            chips[1] = { caption = T("Wecker stellen", "Set an alarm"), target = "alarm" }
        end
        local chip_w = math.floor((inner_w - gap * (#chips - 1)) / #chips)
        for index, chip in ipairs(chips) do
            button(margin + (index - 1) * (chip_w + gap), math.min(y, bottom - info_h), chip_w, info_h, chip.caption, "tonal", function()
                ui.tab, ui.page = chip.target, 1
                rebuild()
            end, scale(13))
        end
    end

    -- Alarm tab ---------------------------------------------------------------
    local function stepper(x, y, w, caption, value, on_up, on_down)
        local arrow_h = scale(46)
        button(x, y, w, arrow_h, "▲", "tonal", on_up, scale(16))
        local widget = text(value, scale(44), pal.on_surface, true)
        add(widget, x + math.floor((w - widget:getSize().w) / 2), y + arrow_h + scale(6))
        button(x, y + arrow_h + scale(12) + widget:getSize().h, w, arrow_h, "▼", "tonal", on_down, scale(16))
        return y + arrow_h * 2 + scale(12) + widget:getSize().h
    end

    local function alarmEditor(alarm)
        label(T("Wecker bearbeiten", "Edit alarm"), margin + scale(4), top, scale(20), pal.on_surface, true, inner_w)
        local y = top + scale(44)
        local col_w = math.floor(math.min(scale(130), inner_w / 3))
        local gap_cols = scale(40)
        local start_x = math.floor((width - (col_w * 2 + gap_cols)) / 2)
        local function touch() Clock.updateAlarm(alarm); rebuild() end
        local end_y = stepper(start_x, y, col_w, "h", pad2(alarm.hour),
            function() alarm.hour = (alarm.hour + 1) % 24; touch() end,
            function() alarm.hour = (alarm.hour - 1) % 24; touch() end)
        stepper(start_x + col_w + gap_cols, y, col_w, "m", pad2(alarm.min),
            function() alarm.min = (alarm.min + 1) % 60; touch() end,
            function() alarm.min = (alarm.min - 1) % 60; touch() end)
        local colon = text(":", scale(44), pal.on_surface, true)
        add(colon, start_x + col_w + math.floor((gap_cols - colon:getSize().w) / 2), y + scale(46) + scale(6))
        y = end_y + scale(8)
        -- +/-5 minutes
        local small_w = math.floor((col_w - gap) / 2)
        local five_x = start_x + col_w + gap_cols
        button(five_x, y, small_w, scale(36), "−5", "plain", function() alarm.min = (alarm.min - 5) % 60; touch() end, scale(13))
        button(five_x + small_w + gap, y, small_w, scale(36), "+5", "plain", function() alarm.min = (alarm.min + 5) % 60; touch() end, scale(13))
        y = y + scale(36) + gap * 2
        -- Weekdays
        local set = daySet(alarm)
        local names = dayNames()
        local day_gap = scale(6)
        local day_w = math.floor((inner_w - day_gap * 6) / 7)
        for index, day in ipairs(DAY_ORDER) do
            button(margin + (index - 1) * (day_w + day_gap), y, day_w, scale(40), names[day], set[day] and "filled" or "plain", function()
                local days, found = {}, false
                for _i, existing in ipairs(alarm.days) do
                    if existing == day then found = true else days[#days + 1] = existing end
                end
                if not found then days[#days + 1] = day end
                table.sort(days)
                alarm.days = days
                touch()
            end, scale(11))
        end
        y = y + scale(40) + scale(8)
        centeredLabel(daysSummary(alarm) .. "  ·  " .. (alarm.next and describeEpoch(alarm.next) or ""), y, scale(13), pal.on_variant, false, inner_w, "smallinfofont")
        local half = math.floor((inner_w - gap) / 2)
        local by = bottom - scale(52)
        button(margin, by, half, scale(52), T("Löschen", "Delete"), "plain", function()
            Clock.removeAlarm(alarm.id); ui.edit_id = nil; rebuild()
        end, scale(15))
        button(margin + half + gap, by, half, scale(52), T("Fertig", "Done"), "filled", function()
            alarm.enabled = true
            Clock.updateAlarm(alarm)
            ui.edit_id = nil; rebuild()
        end, scale(15))
    end

    local function alarmList()
        local d = load()
        label(T("Wecker", "Alarms"), margin + scale(4), top, scale(20), pal.on_surface, true, inner_w - scale(70))
        local add_size = scale(46)
        button(width - margin - add_size, top - scale(6), add_size, add_size, "+", "filled", function()
            local t = os.date("*t", os.time() + 3600)
            local alarm = Clock.addAlarm(t.hour, 0)
            ui.edit_id = alarm.id
            rebuild()
        end, scale(22))
        local list_top = top + scale(52)
        if #d.alarms == 0 then
            centeredLabel(T("Noch kein Wecker. Tippe auf +.", "No alarms yet. Tap +."), list_top + scale(40), scale(15), pal.on_variant, false, inner_w, "smallinfofont")
            centeredLabel(T("Der Wecker klingelt auch, wenn der Reader schläft.", "Alarms ring even while the reader sleeps."),
                list_top + scale(70), scale(12), pal.on_variant, false, inner_w, "smallinfofont")
            return
        end
        local card_h = scale(78)
        local pager_h = scale(40)
        local per_page = math.max(1, math.floor((bottom - list_top - pager_h) / (card_h + gap)))
        local pages = math.max(1, math.ceil(#d.alarms / per_page))
        ui.page = math.max(1, math.min(ui.page or 1, pages))
        local first = (ui.page - 1) * per_page + 1
        for index = first, math.min(#d.alarms, first + per_page - 1) do
            local alarm = d.alarms[index]
            local y = list_top + (index - first) * (card_h + gap)
            local enabled = alarm.enabled
            local card = Tap:new{ width = inner_w, height = card_h, callback = function() ui.edit_id = alarm.id; rebuild() end }
            card[1] = box(inner_w, card_h, enabled and pal.primary or pal.surface, scale(18))
            add(card, margin, y)
            label(pad2(alarm.hour) .. ":" .. pad2(alarm.min), margin + scale(18), y + scale(8), scale(34), enabled and pal.on_primary or pal.on_variant, true)
            local sub = daysSummary(alarm)
            if enabled and alarm.next then sub = sub .. "  ·  " .. describeEpoch(alarm.next) end
            label(sub, margin + scale(18), y + card_h - scale(28), scale(12), pal.on_variant, false, inner_w - scale(130), "smallinfofont")
            local sw, sh = scale(76), scale(38)
            button(margin + inner_w - sw - scale(14), y + math.floor((card_h - sh) / 2), sw, sh,
                enabled and T("An", "On") or T("Aus", "Off"), enabled and "filled" or "plain", function()
                    alarm.enabled = not alarm.enabled
                    Clock.updateAlarm(alarm)
                    rebuild()
                end, scale(13))
        end
        if pages > 1 then
            local py = bottom - pager_h
            local bw = scale(80)
            button(margin, py, bw, pager_h, "‹", "plain", function() ui.page = math.max(1, ui.page - 1); rebuild() end, scale(18))
            centeredLabel(string.format("%d / %d", ui.page, pages), py + scale(8), scale(14), pal.on_variant, false, nil, "smallinfofont")
            button(width - margin - bw, py, bw, pager_h, "›", "plain", function() ui.page = math.min(pages, ui.page + 1); rebuild() end, scale(18))
        end
    end

    local function alarmTab()
        local alarm = ui.edit_id and Clock.findAlarm(ui.edit_id)
        if alarm then alarmEditor(alarm) else ui.edit_id = nil; alarmList() end
    end

    -- Timer tab -----------------------------------------------------------------
    local function timerTab()
        local d = load()
        local timer = d.timer
        label("Timer", margin + scale(4), top, scale(20), pal.on_surface, true, inner_w)
        local y = top + scale(58)
        local live_h = scale(124)
        instance.clock_live = add(TimerWidget:new{ dimen = Geom:new{ w = inner_w, h = live_h },
            palette = pal, instance = instance, format = formatDuration }, margin, y)
        y = y + live_h + scale(8)
        local status = timer.state == "running" and T("Läuft – auch im Hintergrund", "Running – also in the background")
            or (timer.state == "paused" and T("Pausiert", "Paused") or T("Dauer wählen", "Choose a duration"))
        local _w3, h3 = centeredLabel(status, y, scale(13), pal.on_variant, false, inner_w, "smallinfofont")
        y = y + h3 + scale(18)
        if timer.state == "idle" then
            local presets = { 60, 300, 600, 900, 1800, 3600 }
            local per_row = 3
            local chip_w = math.floor((inner_w - gap * (per_row - 1)) / per_row)
            for index, seconds in ipairs(presets) do
                local col, row = (index - 1) % per_row, math.floor((index - 1) / per_row)
                button(margin + col * (chip_w + gap), y + row * (scale(44) + gap), chip_w, scale(44),
                    seconds < 3600 and string.format("%d min", seconds / 60) or "1 h",
                    timer.duration == seconds and "filled" or "plain", function()
                        Clock.setTimerDuration(seconds); rebuild()
                    end, scale(14))
            end
            y = y + 2 * (scale(44) + gap) + scale(4)
            local adjust = { { "−5 min", -300 }, { "−1 min", -60 }, { "+1 min", 60 }, { "+5 min", 300 } }
            local aw = math.floor((inner_w - gap * 3) / 4)
            for index, item in ipairs(adjust) do
                button(margin + (index - 1) * (aw + gap), y, aw, scale(40), item[1], "tonal", function()
                    Clock.setTimerDuration(timer.duration + item[2]); rebuild()
                end, scale(12))
            end
        end
        local by = bottom - scale(60)
        if timer.state == "idle" then
            button(margin, by, inner_w, scale(60), T("Start", "Start"), "filled", function() Clock.startTimer(); rebuild() end, scale(18))
        else
            local half = math.floor((inner_w - gap) / 2)
            button(margin, by, half, scale(60), T("Zurücksetzen", "Reset"), "plain", function() Clock.resetTimer(); rebuild() end, scale(15))
            if timer.state == "running" then
                button(margin + half + gap, by, half, scale(60), T("Pause", "Pause"), "filled", function() Clock.pauseTimer(); rebuild() end, scale(18))
            else
                button(margin + half + gap, by, half, scale(60), T("Weiter", "Resume"), "filled", function() Clock.startTimer(); rebuild() end, scale(18))
            end
        end
    end

    if ui.tab == "alarm" then alarmTab()
    elseif ui.tab == "timer" then timerTab()
    else clockTab() end

    -- Live updates while this pane is visible ------------------------------------
    Clock.onChange = function()
        if context.manager and context.manager.active_host == context.host then rebuild("ui") end
    end
    function pane:onDeactivate()
        if self._tick then UIManager:unschedule(self._tick) end
        Clock.onChange = nil
    end
    pane._tick = function()
        if context.manager.active_host == context.host and not Clock.isRinging() then rebuild("fast") end
    end
    local delay
    local running = load().timer.state == "running"
    if ui.tab == "timer" and running then
        delay = Clock.timerRemaining() > 120 and 15 or 5
    elseif ui.tab == "alarm" and ui.edit_id then
        delay = nil
    elseif ui.tab == "timer" then
        delay = nil
    else
        delay = math.max(1, 60 - (tonumber(os.date("%S")) or 0))
        if running and ui.tab == "clock" then delay = math.min(delay, 30) end
    end
    if delay then UIManager:scheduleIn(delay, pane._tick) end
    return pane
end

return Clock
