--[[--
AppDock Anim: short slide animations for E-Ink.

Rules every animation here follows:
  * All frames use only the eight fast E-Ink colors (black, white, red,
    green, blue, #ff00ff, #ffff00, #00ffff). The screen content is captured
    once, run through the Bayer dither of appdock_dither.lua, and the frames
    are then plain copies of those already dithered pixels. Nothing is
    dithered per frame, so the pattern moves with the content and does not
    shimmer.
  * Every frame is refreshed with the "fast" waveform, restricted to the
    moving region.
  * When the last frame is on screen the overlay is closed with the same
    regional "fast" refresh. There is no extra full/partial refresh before or
    after the animation, so the transition cannot flash.
  * The overlay swallows touch gestures while it runs, so a second swipe or
    a tap cannot start something in the middle of a transition.
  * Anything that fails (missing buffer type, painting error, ...) falls back
    to the instant behavior: `done` is always called exactly once.

Typical use:

    local old = Anim.capture(rect)              -- before the change
    change_the_ui()
    local new = Anim.render(widget, rect)       -- after the change, offscreen
    Anim.run{
        region = rect,
        draw = function(bb, t) Anim.drawPush(bb, old, new, rect, "left", t) end,
        done = function() ... end,
        cleanup = function() Anim.free(old); Anim.free(new) end,
    }
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Dither = require("appdock_dither")
local ok_time, time = pcall(require, "ui/time")
local ok_smooth, Smooth = pcall(require, "appdock_smooth")
local ok_low, LowPower = pcall(require, "appdock_lowpower")

local ok_logger, logger = pcall(require, "logger")
if not ok_logger then logger = { warn = function() end } end

local Screen = Device.screen

local Anim = {
    frames = 6,
    interval = 0.03,
    -- The only colors that may appear while something moves.
    PALETTE = {
        { 0, 0, 0 }, { 255, 255, 255 },
        { 255, 0, 0 }, { 0, 255, 0 }, { 0, 0, 255 },
        { 255, 0, 255 }, { 255, 255, 0 }, { 0, 255, 255 },
    },
    _busy = false,
}

-- Easing -------------------------------------------------------------------
local function clamp01(value) return math.max(0, math.min(1, tonumber(value) or 0)) end
function Anim.easeInOut(t) return -(math.cos(math.pi * clamp01(t)) - 1) / 2 end
function Anim.easeOut(t) t = clamp01(t); return 1 - (1 - t) ^ 3 end
function Anim.easeIn(t) t = clamp01(t); return t ^ 3 end

-- Helpers ------------------------------------------------------------------
local function round(value) return math.floor((tonumber(value) or 0) + 0.5) end

local function clampRect(rect, max_w, max_h)
    if type(rect) ~= "table" then return nil end
    local x0, y0 = math.max(0, round(rect.x)), math.max(0, round(rect.y))
    local x1, y1 = math.min(max_w, round(rect.x + rect.w)), math.min(max_h, round(rect.y + rect.h))
    if x1 <= x0 or y1 <= y0 then return nil end
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

function Anim.screenRect()
    return { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
end

-- Animations can be switched off in the AppDock settings and are skipped in
-- power saving mode and while another animation is still running.
function Anim.enabled(appdock)
    local reason
    local settings = appdock and appdock.settings
    if Anim._busy then reason = "busy (previous animation still running)"
    elseif type(settings) == "table" and settings.animations == false then reason = "switched off in the menu"
    elseif type(settings) == "table" and settings.power_saving == true then reason = "power saving mode is on"
    elseif not (Screen and Screen.bb) then reason = "no screen buffer" end
    Anim.last_reason = reason or "ok"
    return reason == nil
end

function Anim.free(snapshot)
    if type(snapshot) == "table" and snapshot.bb then
        if snapshot.bb.free then pcall(snapshot.bb.free, snapshot.bb) end
        snapshot.bb = nil
    end
end

-- A copy of the current screen, untouched (not dithered). Use it as the base
-- canvas when a widget has to be painted offscreen on top of what is shown.
function Anim.copyScreen()
    local width, height = Screen:getWidth(), Screen:getHeight()
    local copy = Blitbuffer.new(width, height, Screen.bb:getType())
    copy:blitFrom(Screen.bb, 0, 0, 0, 0, width, height)
    return copy
end

-- Captures `rect` (screen coordinates) of `src` (default: the screen) and
-- dithers it to the eight fast colors. Returns a snapshot or nil.
function Anim.capture(rect, src)
    src = src or Screen.bb
    local r = clampRect(rect, src:getWidth(), src:getHeight())
    if not r then return nil end
    local ok, snapshot = pcall(function()
        local bb = Blitbuffer.new(r.w, r.h, src:getType())
        bb:blitFrom(src, 0, 0, r.x, r.y, r.w, r.h)
        -- Unsupported buffer types simply stay as they are.
        pcall(Dither.apply, bb)
        return { bb = bb, x = r.x, y = r.y, w = r.w, h = r.h }
    end)
    if ok then return snapshot end
    Anim.last_reason = "capture failed: " .. tostring(snapshot); logger.warn("AppDock animation: capture failed", snapshot)
    return nil
end

-- Paints `widget` offscreen and captures `rect` of the result. By default the
-- widget is painted on a copy of the current screen, so transparent widgets
-- (drawers, shades) show what is behind them. Pass your own `canvas` to
-- control that; the caller frees a canvas it passes in.
function Anim.render(widget, rect, canvas)
    local owned = canvas == nil
    local ok, snapshot = pcall(function()
        canvas = canvas or Anim.copyScreen()
        widget:paintTo(canvas, 0, 0)
        return Anim.capture(rect, canvas)
    end)
    if owned and canvas and canvas.free then pcall(canvas.free, canvas) end
    if ok then return snapshot end
    Anim.last_reason = "render failed: " .. tostring(snapshot); logger.warn("AppDock animation: offscreen render failed", snapshot)
    return nil
end

-- Copies the part (sx, sy, sw, sh) of a snapshot (default: all of it) to the
-- screen at (dest_x, dest_y), cropped to `clip`.
function Anim.blit(dst, snapshot, dest_x, dest_y, clip, sx, sy, sw, sh)
    if not snapshot or not snapshot.bb then return false end
    sx, sy = sx or 0, sy or 0
    sw, sh = sw or (snapshot.w - sx), sh or (snapshot.h - sy)
    dest_x, dest_y = round(dest_x), round(dest_y)
    local x0, y0 = math.max(dest_x, clip.x), math.max(dest_y, clip.y)
    local x1, y1 = math.min(dest_x + sw, clip.x + clip.w), math.min(dest_y + sh, clip.y + clip.h)
    if x1 <= x0 or y1 <= y0 then return false end
    dst:blitFrom(snapshot.bb, x0, y0, sx + (x0 - dest_x), sy + (y0 - dest_y), x1 - x0, y1 - y0)
    return true
end

-- Frame compositions ---------------------------------------------------------
-- Both snapshots cover `rect`. direction is the way the content travels:
-- "left" = old leaves to the left and new arrives from the right.
function Anim.drawPush(dst, old, new, rect, direction, t)
    local horizontal = direction == "left" or direction == "right"
    local span = horizontal and rect.w or rect.h
    local offset = round(clamp01(t) * span)
    local old_x, old_y, new_x, new_y = rect.x, rect.y, rect.x, rect.y
    if direction == "left" then old_x, new_x = rect.x - offset, rect.x + span - offset
    elseif direction == "right" then old_x, new_x = rect.x + offset, rect.x - span + offset
    elseif direction == "up" then old_y, new_y = rect.y - offset, rect.y + span - offset
    else old_y, new_y = rect.y + offset, rect.y - span + offset end
    Anim.blit(dst, old, old_x, old_y, rect)
    Anim.blit(dst, new, new_x, new_y, rect)
end

-- Cross-fade of two snapshots that cover `rect`: t = 0 shows `old`, t = 1 shows `new`.
-- E-Ink only has the eight fast colors, so the fade is an interleaved dissolve: horizontal
-- bands of 2 px take over from `old` in a spread-out order (bit-reversed), which the eye
-- blends into a smooth fade at the panel's resolution. Only whole-band blits (C), no
-- per-pixel work, and independent of the screen rotation.
local BAND = 2
local DISSOLVE_RANK = { [0] = 0, 4, 2, 6, 1, 5, 3, 7 }   -- rank of band (index % 8)
function Anim.drawDissolve(dst, old, new, rect, t)
    local level = math.floor(clamp01(t) * 8 + .5)
    if level <= 0 then return Anim.blit(dst, old, old.x, old.y, rect) end
    if level >= 8 then return Anim.blit(dst, new, new.x, new.y, rect) end
    Anim.blit(dst, old, old.x, old.y, rect)
    local bb = new.bb
    local y0, y1 = math.max(new.y, rect.y), math.min(new.y + new.h, rect.y + rect.h)
    local x0, x1 = math.max(new.x, rect.x), math.min(new.x + new.w, rect.x + rect.w)
    if x1 <= x0 or y1 <= y0 then return false end
    local width = x1 - x0
    local y = y0
    while y < y1 do
        local band_index = math.floor((y - new.y) / BAND)
        local rows = math.min(BAND - ((y - new.y) % BAND), y1 - y)
        if DISSOLVE_RANK[band_index % 8] < level then
            dst:blitFrom(bb, x0, y, x0 - new.x, y - new.y, width, rows)
        end
        y = y + rows
    end
    return true
end

-- A sprite (snapshot of a sheet, shade or card) moves over a static base.
-- (x, y) is where the sprite's top-left corner is drawn.
function Anim.drawSprite(dst, base, sprite, rect, x, y)
    Anim.blit(dst, base, base.x, base.y, rect)
    Anim.blit(dst, sprite, x, y, rect)
end

-- Runner ---------------------------------------------------------------------
local Overlay = WidgetContainer:extend{ name = "AppDockAnimOverlay" }

function Overlay:init()
    self.dimen = Geom:new{ x = self.rect.x, y = self.rect.y, w = self.rect.w, h = self.rect.h }
end

function Overlay:paintTo(bb)
    if self.draw then self.draw(bb) end
end

-- Touch input never reaches the widgets below while frames are running.
function Overlay:onGesture() return true end

--[[--
opts:
  region   {x, y, w, h}  screen rectangle that moves (refreshed every frame)
  draw     function(bb, t, rect): paint frame `t` (0..1, already eased)
  done     function(): the new state; runs once after the last frame
  after    function(): optional callback after the overlay is closed
  close_refresh false: close the overlay without enqueueing another refresh
  cleanup  function(): free snapshots; runs once, after done
  region_at function(progress, frame) -> {x,y,w,h}: refresh only what changed in that frame
  frames, interval, ease: optional
Returns true when the animation started. When it could not start `done` and
`cleanup` have already run, so callers never need an extra fallback branch.
--]]--
function Anim.run(opts)
    local function bail()
        if opts.done then pcall(opts.done) end
        if opts.cleanup then pcall(opts.cleanup) end
        return false
    end
    local rect = clampRect(opts.region, Screen:getWidth(), Screen:getHeight())
    if not rect or Anim._busy or type(opts.draw) ~= "function" then return bail() end

    local frames = math.max(2, math.floor(opts.frames or Anim.frames))
    local interval = tonumber(opts.interval) or Anim.interval
    -- Schwache Geraete (Clara Colour): weniger Frames, laengerer Takt, und
    -- bei langsamen Frames werden Frames uebersprungen statt zu strecken.
    local low_power = ok_low and LowPower and LowPower.active(opts.appdock) or false
    if low_power then frames, interval = LowPower.adjust(frames, interval, opts.appdock) end
    local ease = opts.ease or Anim.easeInOut
    -- Let the first show paint the first moved frame instead of painting a
    -- static t=0 frame and then repainting it again when the timer starts.
    local progress, frame, finished = ease(1 / frames), 1, false
    local overlay, tick, finish
    local gc_held = false
    local tick_started = nil

    local started = pcall(function()
        overlay = Overlay:new{ rect = rect }
        overlay.draw = function(bb)
            local ok, err = pcall(opts.draw, bb, progress, rect)
            if not ok then Anim.last_reason = "frame failed: " .. tostring(err); logger.warn("AppDock animation: frame failed", err) end
        end
    end)
    if not started then return bail() end

    -- Optional per-frame refresh region (default: the whole animated region).
    local function frameRegion(p, f)
        if opts.region_at then
            local ok_region, r = pcall(opts.region_at, p, f)
            if ok_region and r then
                local clamped = clampRect(r, Screen:getWidth(), Screen:getHeight())
                if clamped then return Geom:new{ x = clamped.x, y = clamped.y, w = clamped.w, h = clamped.h } end
            end
        end
        return overlay.dimen
    end

    finish = function()
        if finished then return end
        finished = true
        Anim._busy = false
        if gc_held then
            gc_held = false
            if ok_smooth and Smooth then pcall(Smooth.releaseGC) end
        end
        UIManager:unschedule(tick)
        UIManager:unschedule(finish)
        if opts.done then
            local ok, err = pcall(opts.done)
            if not ok then logger.warn("AppDock animation: done failed", err) end
        end
        -- Keep the hand-off in the same regional fast-refresh path as the
        -- frames. A partial/full settle here causes a visible flash on E-Ink.
        local closed
        if opts.close_refresh == false then
            closed = pcall(UIManager.close, UIManager, overlay)
        else
            closed = pcall(UIManager.close, UIManager, overlay, "fast", overlay.dimen)
        end
        if not closed then
            pcall(UIManager.close, UIManager, overlay)
        end
        if opts.after then
            local ok, err = pcall(opts.after)
            if not ok then logger.warn("AppDock animation: after failed", err) end
        end
        if opts.cleanup then pcall(opts.cleanup) end
    end

    tick = function()
        if finished then return end
        -- Constant frame cadence: the wait before the next frame is the
        -- interval minus what this frame's drawing and refresh already took,
        -- so slow frames do not stretch the animation and fast ones do not
        -- bunch up.
        tick_started = ok_time and time.now() or nil
        frame = frame + 1
        if low_power and Anim._last_spent and Anim._last_spent > interval * 1.6 and frame < frames - 1 then
            frame = frame + 1 -- letzter Frame war zu langsam: einen ueberspringen
        end
        progress = ease(frame / frames)
        local ok = pcall(function()
            UIManager:setDirty(overlay, "fast", frameRegion(progress, frame))
            if UIManager.forceRePaint then UIManager:forceRePaint() end
        end)
        if not ok or frame >= frames then
            finish()
        else
            local wait = interval
            if tick_started then
                local spent_ok, spent = pcall(function() return time.to_s(time.since(tick_started)) end)
                if spent_ok and type(spent) == "number" then
                    Anim._last_spent = spent
                    wait = math.max(0.004, interval - spent)
                end
            end
            UIManager:scheduleIn(wait, tick)
        end
    end

    Anim._busy = true
    -- A transition often follows UIManager:close(), whose CloseWidget
    -- handlers may have queued a repaint of the newly uncovered widgets.
    -- Do not let the first forceRePaint below drain that stale queue before
    -- the animation's first frame: on E-Ink that produces a visible flash.
    -- The animation owns the affected region and will repaint it immediately.
    UIManager._dirty = {}
    UIManager._refresh_stack = {}
    -- Register the overlay without making UIManager repaint it. Paint the
    -- first moved frame directly into the already visible screen buffer, then
    -- enqueue only the refresh that actually displays that frame. This avoids
    -- the extra static/old-screen refresh immediately before the animation.
    local shown = pcall(UIManager.show, UIManager, overlay)
    if not shown then
        Anim._busy = false
        return bail()
    end
    -- No garbage collection while frames are drawn: a collector step in the
    -- middle of a slide is exactly what shows up as a stutter.
    if ok_smooth and Smooth and pcall(Smooth.holdGC) then gc_held = true end
    local first_painted = false
    if type(UIManager.widgetRepaint) == "function" then
        first_painted = pcall(UIManager.widgetRepaint, UIManager, overlay, rect.x, rect.y)
    end
    local first_region = frameRegion(progress, 1)
    if first_painted then
        pcall(UIManager.setDirty, UIManager, nil, "fast", first_region)
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    else
        pcall(UIManager.setDirty, UIManager, overlay, "fast", first_region)
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    end
    -- Safety net: whatever happens, the overlay never stays on screen.
    UIManager:scheduleIn(8 + frames * 0.6, finish)
    UIManager:scheduleIn(interval, tick)
    return true
end

return Anim
