--[[--
AppDock Effects: two small animations.

  1. Launch animation. When an app is started from AppDock, its logo grows from
     the middle of the screen while logo and page fade to white; the app opens
     at the end. (Option "App launch animation", on by default.)

  2. Key ripple. Pressing a page-turn key anywhere except on the AppDock
     homescreen (there the keys have their own job) sends a blue ripple over
     the screen edge next to the key, like rings from a stone thrown into
     water. It is a toast widget: it never takes input and never blocks the
     page turn. (Option "Page key ripple", on by default.)

Both run with the fast E-Ink waveform and clean up with one normal refresh.

Settings: settings.effects = { launch_anim = true|false, key_ripple = true|false }.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Dither = require("appdock_dither")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local Screen = Device.screen
local function scale(n) return Screen:scaleBySize(n) end
local ok_smooth, Smooth = pcall(require, "appdock_smooth")
local function holdGC(self)
    if not self._gc_held and ok_smooth and Smooth and pcall(Smooth.holdGC) then self._gc_held = true end
end
local function releaseGC(self)
    if self._gc_held then
        self._gc_held = false
        pcall(Smooth.releaseGC)
    end
end

local Effects = {}

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

local STRINGS = {
    en = {
        launch_title = "App launch animation", launch_sub = "The logo grows and fades to white",
        ripple_title = "Page key ripple", ripple_sub = "Blue wave next to the key (not on the homescreen)",
        sec = "Effects", hw_section = "Page keys",
        vibe_section = "Vibration", vibe_title = "Test vibration",
        vibe_sub = "Buzzes via front light and LED (the light flickers briefly)",
        vibe_none = "This device has no front light that can be used for this.",
        vibe_fail = "The vibration test could not be started.",
    },
    de = {
        launch_title = "App-Startanimation", launch_sub = "Das Logo wird größer und weißer",
        ripple_title = "Blättertasten-Welle", ripple_sub = "Blaue Welle neben der Taste (nicht auf dem Homescreen)",
        sec = "Effekte", hw_section = "Blättertasten",
        vibe_section = "Vibration", vibe_title = "Vibration testen",
        vibe_sub = "Brummt über Frontlicht und LED (das Licht flackert kurz)",
        vibe_none = "Dieses Gerät hat kein nutzbares Frontlicht für diesen Test.",
        vibe_fail = "Der Vibrationstest konnte nicht gestartet werden.",
    },
}

local function t(appdock, key)
    local settings = appdock and appdock.settings or {}
    return STRINGS[settings.language == "de" and "de" or "en"][key] or STRINGS.en[key] or key
end

local function cfg(appdock)
    local settings = appdock and appdock.settings
    if not settings then return {} end
    settings.effects = type(settings.effects) == "table" and settings.effects or {}
    return settings.effects
end

function Effects.launchEnabled(appdock) return cfg(appdock).launch_anim ~= false end
function Effects.rippleEnabled(appdock) return cfg(appdock).key_ripple ~= false end

--- Rows for the Settings category "Homescreen".
function Effects.settingsRows(appdock, context)
    local function toggle(key)
        local c = cfg(appdock)
        c[key] = not (c[key] ~= false)
        if type(appdock._saveSettings) == "function" then pcall(appdock._saveSettings, appdock) end
        if context and context.requestRebuild then context.requestRebuild("ui") end
    end
    return {
        { section = t(appdock, "sec"), title = t(appdock, "launch_title"), subtitle = t(appdock, "launch_sub"),
            enabled = Effects.launchEnabled(appdock), callback = function() toggle("launch_anim") end },
        { title = t(appdock, "ripple_title"), subtitle = t(appdock, "ripple_sub"),
            enabled = Effects.rippleEnabled(appdock), callback = function() toggle("key_ripple") end },
    }
end

--- Rows for the Settings category "Hardware" (page-key ripple only, for now).
function Effects.hardwareRows(appdock, context)
    local function toggle()
        local c = cfg(appdock)
        c.key_ripple = not (c.key_ripple ~= false)
        if type(appdock._saveSettings) == "function" then pcall(appdock._saveSettings, appdock) end
        if context and context.requestRebuild then context.requestRebuild("ui") end
    end
    return {
        { section = t(appdock, "hw_section"), title = t(appdock, "ripple_title"), subtitle = t(appdock, "ripple_sub"),
            enabled = Effects.rippleEnabled(appdock), callback = toggle },
        { section = t(appdock, "vibe_section"), title = t(appdock, "vibe_title"), subtitle = t(appdock, "vibe_sub"),
            show_state = false,
            callback = function()
                local ok, Vibe = pcall(require, "appdock_vibe")
                local started, reason = false, "fork"
                if ok and Vibe then started, reason = Vibe.test() end
                if not started and reason ~= "busy" then
                    local text = reason == "no_frontlight" and t(appdock, "vibe_none") or t(appdock, "vibe_fail")
                    local dok, Dialogs = pcall(require, "appdock_dialogs")
                    if dok and Dialogs then UIManager:show(Dialogs.InfoMessage:new{ text = text, loading = false }) end
                end
            end },
    }
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function now()
    local ok, socket = pcall(require, "socket")
    if ok and socket and socket.gettime then return socket.gettime() end
    return os.time()
end

local function clamp(n, lo, hi) return math.max(lo, math.min(hi, n)) end
local function lerp(a, b, f) return a + (b - a) * f end
local function lerpRgb(a, b, f)
    return { math.floor(lerp(a[1], b[1], f) + .5), math.floor(lerp(a[2], b[2], f) + .5), math.floor(lerp(a[3], b[3], f) + .5) }
end

local function isColor()
    if Screen and type(Screen.isColorEnabled) == "function" then
        local ok, value = pcall(Screen.isColorEnabled, Screen)
        return ok and value == true
    end
    return false
end

local function colorOf(rgb, color)
    if color and Blitbuffer.ColorRGB32 then
        local ok, c = pcall(Blitbuffer.ColorRGB32, rgb[1], rgb[2], rgb[3], 255)
        if ok then return c end
    end
    return Blitbuffer.Color8(math.floor(0.299 * rgb[1] + 0.587 * rgb[2] + 0.114 * rgb[3]))
end

local function rect(bb, color_on, x, y, w, h, c)
    if w < 1 or h < 1 then return end
    if color_on and bb.paintRectRGB32 then return bb:paintRectRGB32(x, y, w, h, c) end
    return bb:paintRect(x, y, w, h, c)
end

---------------------------------------------------------------------------
-- 1. Launch animation
---------------------------------------------------------------------------

-- A flat page colour dithered with the 8x8 Bayer matrix is a pattern that repeats every 8 rows. Instead of
-- filling and dithering the whole screen on every animation frame, one 8-row strip is dithered and copied.
-- Same pixels as "fill, then Dither.apply over the whole rectangle" (only used when the pattern phase is the
-- plain physical one: upright, not inverted, 8-aligned, RGB32).
local ffi = require("ffi")
local function ditheredFlatFill(bb, x, y, w, h, c)
    if bb:getType() ~= Blitbuffer.TYPE_BBRGB32 or bb:getInverse() ~= 0 then return false end
    if x < 0 or y < 0 or x + w > bb:getWidth() or y + h > bb:getHeight() or w < 1 or h < 1 then return false end
    -- The Bayer pattern lives in physical buffer coordinates, so work on the physical rectangle: this keeps
    -- the fast path for every screen rotation (it used to be upright-only, and every rotated frame then
    -- filled and dithered the whole screen).
    local px, py, pw, ph = bb:getPhysicalRect(x, y, w, h)
    if px % 8 ~= 0 or py % 8 ~= 0 or px < 0 or py < 0 or px + pw > bb.w or py + ph > bb.h or pw < 1 or ph < 8 then return false end
    local strip = Blitbuffer.new(pw, 8, bb:getType())
    local ok = pcall(function()
        strip:paintRectRGB32(0, 0, pw, 8, c)
        Dither.apply(strip, { x = 0, y = 0, w = pw, h = 8 })
        local row_bytes = pw * 4
        local sbase = ffi.cast("uint8_t*", strip.data)
        local base = ffi.cast("uint8_t*", bb.data)
        local sstride, stride = tonumber(strip.stride), tonumber(bb.stride)
        for r = 0, ph - 1 do
            ffi.copy(base + (py + r) * stride + px * 4, sbase + (r % 8) * sstride, row_bytes)
        end
    end)
    strip:free()
    return ok
end

local LaunchOverlay = WidgetContainer:extend{
    appdock = nil, app = nil, home = nil, done = nil,
    frames = 7, tick = 0.05,
}

function LaunchOverlay:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.frame = 0
    self.color = isColor()
    local base = { 255, 255, 255 }
    local ink = { 60, 60, 60 }
    pcall(function()
        local Cards = require("appdock_cards3d")
        local colors = Cards.themeColors(self.appdock)
        base, ink = colors.bg, colors.fills[1]
    end)
    self.page_rgb, self.ink_rgb = base, ink
    holdGC(self)   -- no garbage collection while the frames are drawn
end

function LaunchOverlay:_icon(size, ink)
    if self.home and type(self.home._honeycombIcon) == "function" then
        local ok, widget = pcall(self.home._honeycombIcon, self.home, self.app, size, colorOf(ink, self.color))
        if ok and widget then return widget end
    end
    return nil
end

function LaunchOverlay:paintTo(bb, x, y)
    local w, h = self.dimen.w, self.dimen.h
    local f = clamp(self.frame / self.frames, 0, 1)
    local e = 1 - (1 - f) ^ 2                       -- ease out
    local white = { 255, 255, 255 }
    local page = lerpRgb(self.page_rgb, white, e)
    local dither_frame = self.color and self.frame < self.frames
    local bg_done = dither_frame and ditheredFlatFill(bb, x, y, w, h, colorOf(page, true))
    if not bg_done then rect(bb, self.color, x, y, w, h, colorOf(page, self.color)) end
    local size = math.floor(lerp(scale(96), math.min(w, h) * 0.58, e))
    -- The logo whitens a bit faster than the page, so it stays readable for
    -- the first frames and dissolves into the white at the end.
    local ink = lerpRgb(self.ink_rgb, white, clamp(e * 1.05, 0, 1))
    local px, py = x + math.floor((w - size) / 2), y + math.floor((h - size) / 2)
    pcall(function()
        local widget = self:_icon(size, ink)
        local icon = Blitbuffer.new(size, size, Screen.bb and Screen.bb:getType() or Blitbuffer.TYPE_BBRGB32)
        rect(icon, self.color, 0, 0, size, size, colorOf(page, self.color))
        if widget then
            local dims = widget.getSize and widget:getSize() or { w = size, h = size }
            widget:paintTo(icon, math.floor((size - (dims.w or size)) / 2), math.floor((size - (dims.h or size)) / 2))
            if widget.free then pcall(widget.free, widget) end
        else
            -- No logo: a plain disc in the ink color.
            local r = size * .38
            local cx, cy = size / 2, size / 2
            for row = 0, size - 1 do
                local dy = row + .5 - cy
                local half = math.sqrt(math.max(0, r * r - dy * dy))
                if half > 0 then rect(icon, self.color, math.floor(cx - half + .5), row, math.floor(half * 2 + .5), 1, colorOf(ink, self.color)) end
            end
        end
        bb:blitFrom(icon, px, py, 0, 0, size, size)
        icon:free()
    end)
    if dither_frame then
        if bg_done then
            pcall(Dither.apply, bb, { x = px, y = py, w = size, h = size })
        else
            pcall(Dither.apply, bb, { x = x, y = y, w = w, h = h })
        end
    end
end

function LaunchOverlay:_step()
    if self._closed then return end
    local started = now()
    self.frame = self.frame + 1
    UIManager:setDirty(self, self.frame >= self.frames and "ui" or "fast")
    if self.frame > self.frames then
        self:_finish()
    else
        -- Constant cadence: subtract what this step already cost.
        local wait = self.tick
        pcall(function() wait = math.max(0.004, self.tick - (now() - started)) end)
        UIManager:scheduleIn(wait, function() self:_step() end)
    end
end

function LaunchOverlay:_finish()
    if self._closed then return end
    self._closed = true
    releaseGC(self)
    -- Start the app first (it closes the homescreen and shows itself), and
    -- only then remove the overlay, so the homescreen never flashes up again.
    local done = self.done
    if done then pcall(done) end
    UIManager:nextTick(function() UIManager:close(self) end)
end

function LaunchOverlay:onCloseWidget() self._closed = true; releaseGC(self) end

--- Plays the launch animation, then calls `done()`.
function Effects.playLaunch(appdock, app, home, done)
    local overlay = LaunchOverlay:new{ appdock = appdock, app = app, home = home, done = done }
    UIManager:show(overlay, "fast")
    UIManager:scheduleIn(overlay.tick, function() overlay:_step() end)
end

---------------------------------------------------------------------------
-- 2. Key ripple
---------------------------------------------------------------------------

local Ripple = WidgetContainer:extend{
    toast = true,             -- never consumes events, stacked above everything
    duration = 0.8, tick = 0.04,
    dithered = true,          -- animation frames are dithered on e-ink
    cx = 0, cy = 0, radius = 150,
}

function Ripple:init()
    local x0, y0 = math.max(0, self.cx - self.radius), math.max(0, self.cy - self.radius)
    local x1, y1 = math.min(Screen:getWidth(), self.cx + self.radius), math.min(Screen:getHeight(), self.cy + self.radius)
    self.dimen = Geom:new{ x = x0, y = y0, w = math.max(1, x1 - x0), h = math.max(1, y1 - y0) }
    self.t0 = now()
    self.color = isColor()
end

local function ring(bb, color_on, cx, cy, r_out, r_in, c, clip)
    local first = math.max(clip.y, math.ceil(cy - r_out))
    local last = math.min(clip.y + clip.h - 1, math.floor(cy + r_out))
    for row = first, last do
        local dy = row + .5 - cy
        local ho = math.sqrt(math.max(0, r_out * r_out - dy * dy))
        local hi = r_in > math.abs(dy) and math.sqrt(math.max(0, r_in * r_in - dy * dy)) or nil
        local function seg(a, b)
            a, b = math.max(clip.x, a), math.min(clip.x + clip.w, b)
            rect(bb, color_on, a, row, b - a, 1, c)
        end
        if hi then
            seg(math.floor(cx - ho + .5), math.floor(cx - hi + .5))
            seg(math.floor(cx + hi + .5), math.floor(cx + ho + .5))
        else
            seg(math.floor(cx - ho + .5), math.floor(cx + ho + .5))
        end
    end
end

function Ripple:paintTo(bb)
    self._pending = false
    local d = self.dimen
    if not self._snap and not self._snap_failed then
        -- Remember what is under the ripple once; every frame starts from it,
        -- so no old rings smear and nothing below has to be repainted.
        local ok, snap = pcall(function()
            local copy = Blitbuffer.new(d.w, d.h, bb:getType())
            copy:blitFrom(bb, 0, 0, d.x, d.y, d.w, d.h)
            return copy
        end)
        if ok and snap then self._snap = snap else self._snap_failed = true end
    elseif self._snap then
        pcall(bb.blitFrom, bb, self._snap, d.x, d.y, 0, 0, d.w, d.h)
    end
    local progress = clamp((now() - self.t0) / self.duration, 0, 1)
    local blue = self.color and { 0, 70, 255 } or { 0, 0, 0 }
    local c = colorOf(blue, self.color)
    local clip = self.dimen
    -- Three rings, each starting a little later than the one before.
    for j = 0, 2 do
        local tj = clamp((progress - j * 0.16) / 0.52, 0, 1)
        if tj > 0 and tj < 1 then
            local r = self.radius * (1 - (1 - tj) ^ 2)
            local th = lerp(scale(10), scale(2), tj)
            ring(bb, self.color, self.cx, self.cy, r + th / 2, math.max(0, r - th / 2), c, clip)
        end
    end
    -- A dot where the wave starts, shrinking away.
    if progress < 0.3 then
        local r = scale(11) * (1 - progress / 0.3)
        ring(bb, self.color, self.cx, self.cy, r, 0, c, clip)
    end
end

function Ripple:_step()
    if self._closed then return end
    if now() - self.t0 >= self.duration then
        self._closed = true
        -- the last frame restores the snapshot; closing repaints only this box
        UIManager:close(self, "fast", self.dimen, true)
        return
    end
    -- Never queue a new frame before the previous one was drawn: slow e-ink
    -- refreshes would pile up and the wave would lag behind the key press.
    if not self._pending then
        self._pending = true
        UIManager:setDirty(self, "fast", self.dimen, true)
    end
    UIManager:scheduleIn(self.tick, function() self:_step() end)
end

function Ripple:onCloseWidget()
    self._closed = true
    if self._snap and self._snap.free then pcall(self._snap.free, self._snap) end
    self._snap = nil
end

-- Where the page keys sit, in screen coordinates. The keys are fixed on the
-- device, so the edge and the direction along it follow the screen rotation.
-- frac: 0 = physical top end of the key strip, 1 = bottom end.
local function keyPosition(frac)
    local w, h = Screen:getWidth(), Screen:getHeight()
    local margin = scale(26)
    local mode = 0
    pcall(function() mode = Screen:getRotationMode() or 0 end)
    mode = mode % 4
    if mode == 1 then return w * (1 - frac), h - margin end
    if mode == 2 then return margin, h * (1 - frac) end
    if mode == 3 then return w * frac, margin end
    return w - margin, h * frac
end

local last_ripple = 0
function Effects.showRipple(forward)
    local t = now()
    if t - last_ripple < 0.12 then return end
    last_ripple = t
    local cx, cy = keyPosition(forward and 0.62 or 0.38)
    local ripple = Ripple:new{ cx = math.floor(cx), cy = math.floor(cy), radius = scale(150) }
    UIManager:show(ripple, "fast", ripple.dimen, nil, nil, true)
    UIManager:scheduleIn(ripple.tick, function() ripple:_step() end)
end

-- True while the AppDock homescreen is the topmost real window.
local function homescreenOnTop(appdock)
    local home = appdock and appdock._home_screen
    if not home then return false end
    local stack = UIManager._window_stack or {}
    for i = #stack, 1, -1 do
        local widget = stack[i].widget
        if not widget.toast and not widget.invisible then return widget == home end
    end
    return false
end

---------------------------------------------------------------------------
-- Installation
---------------------------------------------------------------------------

local installed_for

--- Wraps the input device once so page-key presses can trigger the ripple.
function Effects.install(appdock)
    installed_for = appdock
    local input = Device.input
    if not input or input._appdock_ripple_hooked then return end
    local original = input.handleKeyBoardEv
    if type(original) ~= "function" then return end
    input._appdock_ripple_hooked = true
    input.handleKeyBoardEv = function(self, ev)
        local result = original(self, ev)
        pcall(function()
            if not result or result.handler ~= "onKeyPress" then return end
            local app = installed_for
            if not app or not Effects.rippleEnabled(app) then return end
            local key = result.args and result.args[1]
            if not (key and key.match) then return end
            local DeviceControls = require("appdock_device_controls")
            local back, forward = DeviceControls.pageKeyGroups()
            local is_back = back and key:match({ back })
            local is_forward = forward and key:match({ forward })
            if not (is_back or is_forward) then return end
            if homescreenOnTop(app) then return end
            UIManager:nextTick(function() Effects.showRipple(is_forward and true or false) end)
        end)
        return result
    end
end

Effects._LaunchOverlay, Effects._Ripple = LaunchOverlay, Ripple

return Effects
