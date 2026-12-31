--[[--
AppDock InkUI: the shared engine behind the redesigned Settings.

InkUI is the "ink on paper" design language of AppDock:

  * Everything that can be touched answers the finger. Icons and controls grow
    smoothly (never jump) while a finger rests on them.
  * Opening a page lets ink flow out of the tapped icon, spread over the whole
    screen until it is black, and then drain away to uncover the new page.
  * Every tap changes something you can see move: a switch slides and fills, a
    radio dot grows, a check mark is drawn, a row is washed with ink.

E-Ink rules (same as appdock_anim.lua):
  * Every animated frame is dithered with the Bayer matrix of appdock_dither.lua,
    so only the eight fast E-Ink colors appear and the fast waveform can be used.
    Frames that need a color between two palette colors (a soft ink edge, a switch
    track that is half way "on") are painted as a plain gray/mixed color first and
    the dither pass turns it into a pattern, so the transition itself is dithered.
  * Frames are refreshed with the "fast" waveform, restricted to what changed.
  * Everything falls back to the instant behavior when animations are off, power
    saving is on, or the screen buffer is not available. Callbacks run exactly once.

Nothing in here knows about Settings; appdock_inksettings.lua builds on it.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local Dither = require("appdock_dither")
local ok_anim, Anim = pcall(require, "appdock_anim")
local ok_logger, logger = pcall(require, "logger")
if not ok_logger then logger = { warn = function() end } end

local Screen = Device.screen

local InkUI = { _busy = false }

-- Math -----------------------------------------------------------------------
local function clamp(value, low, high) return math.max(low, math.min(high, value)) end
local function lerp(a, b, k) return a + (b - a) * k end
local function round(value) return math.floor(value + .5) end
InkUI.clamp, InkUI.lerp, InkUI.round = clamp, lerp, round

function InkUI.easeOut(t) t = clamp(t, 0, 1); return 1 - (1 - t) ^ 3 end
function InkUI.easeInOut(t) t = clamp(t, 0, 1); return -(math.cos(math.pi * t) - 1) / 2 end

-- Colors ---------------------------------------------------------------------
-- Blitbuffer colors are userdata with different fields per type; read them safely.
function InkUI.rgb(c)
    local ok, r, g, b = pcall(function() return c.r, c.g, c.b end)
    if ok and r then return r, g, b end
    local ok_a, a = pcall(function() return c.a end)
    if ok_a and a then return a, a, a end
    return 0, 0, 0
end

local function colorOf(r, g, b)
    r, g, b = clamp(round(r), 0, 255), clamp(round(g), 0, 255), clamp(round(b), 0, 255)
    if Screen:isColorEnabled() then return Blitbuffer.ColorRGB32(r, g, b, 0xFF) end
    return Blitbuffer.Color8(round(.299 * r + .587 * g + .114 * b))
end

function InkUI.gray(value) return colorOf(value, value, value) end

function InkUI.mix(a, b, k)
    k = clamp(k, 0, 1)
    if k <= 0 then return a elseif k >= 1 then return b end
    local ar, ag, ab = InkUI.rgb(a)
    local br, bg, bb = InkUI.rgb(b)
    return colorOf(lerp(ar, br, k), lerp(ag, bg, k), lerp(ab, bb, k))
end

-- WCAG-style relative luminance / contrast, used to keep accents readable.
local function luminance(c)
    local r, g, b = InkUI.rgb(c)
    local function channel(v) v = v / 255; return v <= .03928 and v / 12.92 or ((v + .055) / 1.055) ^ 2.4 end
    return .2126 * channel(r) + .7152 * channel(g) + .0722 * channel(b)
end
local function contrast(a, b)
    local la, lb = luminance(a), luminance(b)
    if la < lb then la, lb = lb, la end
    return (la + .05) / (lb + .05)
end
InkUI.contrast = contrast

-- The theme palette (Theme.getPalette) plus the few extra roles InkUI needs.
-- Several themes use a pastel primary color (it is meant as a button fill). On a
-- light card that is almost invisible as a mark, so `accent` is the primary color
-- darkened towards the text color (or kept as it is) until it reaches a contrast
-- of 3.5 : 1 against the card. It is still derived from the theme, never fixed.
function InkUI.palette(Theme, appdock)
    local p = Theme.getPalette(appdock)
    local night = appdock and appdock.settings and appdock.settings.theme and appdock.settings.theme.night_mode == true
    local accent = p.primary
    for step = 0, 10 do
        accent = InkUI.mix(p.primary, p.on_surface, step / 10)
        if contrast(accent, p.surface) >= 3.5 then break end
    end
    local on_accent = contrast(p.surface, accent) >= contrast(p.on_surface, accent) and p.surface or p.on_surface
    return {
        background = p.background, surface = p.surface, variant = p.surface_variant,
        accent = accent, on_accent = on_accent, primary = p.primary,
        button = p.button or p.primary, on_button = p.on_button or p.on_primary or p.on_surface,
        ink = p.on_surface, ink2 = p.on_variant, outline = p.outline,
        -- The flood ink: black on light themes, paper white on dark themes.
        flood = night and p.on_background or Blitbuffer.COLOR_BLACK,
        night = night == true,
    }
end

-- Switches and animations -------------------------------------------------------
function InkUI.enabled(appdock)
    if InkUI._busy then return false end
    local s = appdock and appdock.settings
    if type(s) == "table" and (s.animations == false or s.power_saving == true) then return false end
    return Screen and Screen.bb ~= nil
end

local function clipRect(r, clip)
    if not r then return nil end
    local x0, y0, x1, y1 = r.x, r.y, r.x + r.w, r.y + r.h
    if clip then
        x0, y0 = math.max(x0, clip.x), math.max(y0, clip.y)
        x1, y1 = math.min(x1, clip.x + clip.w), math.min(y1, clip.y + clip.h)
    end
    x0, y0 = math.max(0, round(x0)), math.max(0, round(y0))
    x1, y1 = math.min(Screen:getWidth(), round(x1)), math.min(Screen:getHeight(), round(y1))
    if x1 <= x0 or y1 <= y0 then return nil end
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end
InkUI.clipRect = clipRect

-- Dithers `region` of `bb`, then asks for a regional fast refresh.
local function present(bb, region)
    pcall(Dither.apply, bb, region)
    pcall(UIManager.setDirty, UIManager, nil, "fast", Geom:new{ x = region.x, y = region.y, w = region.w, h = region.h })
    if UIManager.forceRePaint then pcall(UIManager.forceRePaint, UIManager) end
end
InkUI.present = present

-- Settle: one full refresh after the last animation -------------------------------------------
-- Fast refreshes leave ghosts on E-Ink. Every animation registers a token when it starts and
-- releases it when its last frame (and cleanup) is done. Only when no token is left, and the
-- animation flags are clear, a full refresh is queued, after a short pause so the final repaint
-- is on the panel first. A new animation that starts meanwhile cancels the pending refresh, so
-- short chained animations get exactly one refresh at the very end.
local Settle = { tokens = {}, n = 0, stamp = 0 }
InkUI.Settle = Settle

local function settleEnabled()
    local ok, LogoSet = pcall(require, "appdock_logoset")
    if not (ok and LogoSet) then return true end
    return LogoSet.config().settle_refresh ~= false
end

function Settle.begin(token)
    if token == nil then return end
    if not Settle.tokens[token] then Settle.tokens[token] = true; Settle.n = Settle.n + 1 end
    Settle.stamp = os.time()
    if Settle.timer then UIManager:unschedule(Settle.timer); Settle.timer = nil end
end

local function settleTick()
    Settle.timer = nil
    if Settle.n > 0 then
        -- A token that never came back (an error inside an animation) must not block forever.
        if os.time() - Settle.stamp > 15 then Settle.tokens, Settle.n = {}, 0 else Settle.schedule(.3) return end
    end
    local anim_busy = InkUI._busy or (ok_anim and Anim and Anim._busy)
    if anim_busy then Settle.schedule(.2) return end
    if not settleEnabled() then return end
    pcall(UIManager.setDirty, UIManager, "all", "full")
end

function Settle.schedule(delay)
    if Settle.timer then UIManager:unschedule(Settle.timer) end
    Settle.timer = settleTick
    local factor = 1
    local ok, LogoSet = pcall(require, "appdock_logoset")
    if ok and LogoSet then factor = math.max(1, LogoSet.animFactor()) end
    UIManager:scheduleIn(delay or (.45 * factor), Settle.timer)
end

function Settle.finish(token)
    if token ~= nil and Settle.tokens[token] then
        Settle.tokens[token] = nil
        Settle.n = math.max(0, Settle.n - 1)
    end
    if Settle.n == 0 then Settle.schedule() end
end


--[[--
Plays a short in-place animation straight into the screen buffer.
spec = {
  appdock, region = {x,y,w,h} (screen), clip = {x,y,w,h} (visible area),
  frames = 5, interval = 0.025, ease = fn,
  paint = function(bb, k, region)  -- draws the complete look of that region at k (0..1)
  done = function()                -- runs once after the last frame (or at once when not animated)
}
--]]--
function InkUI.animate(spec)
    -- One or several independent regions animated in the same frames.
    local parts = spec.parts or { { region = spec.region, paint = spec.paint } }
    local usable = {}
    for _, part in ipairs(parts) do
        local full = part.region and { x = round(part.region.x), y = round(part.region.y), w = round(part.region.w), h = round(part.region.h) }
        local clipped = full and clipRect(full, spec.clip)
        -- Controls that are only partly visible (scrolled under the header) are not animated.
        if clipped and clipped.w == math.min(full.w, Screen:getWidth()) and clipped.h == full.h then
            usable[#usable + 1] = { region = clipped, paint = part.paint }
        end
    end
    if #usable == 0 or not InkUI.enabled(spec.appdock) then
        if spec.done then spec.done() end
        return false
    end
    local frames = math.max(2, spec.frames or 5)
    local ease = spec.ease or InkUI.easeOut
    local interval = spec.interval or 0.025
    local okf, LogoSet = pcall(require, "appdock_logoset")
    if okf and LogoSet then interval = interval * LogoSet.animFactor() end
    local index = 0
    InkUI._busy = true
    local token = {}
    Settle.begin(token)
    local function finish()
        InkUI._busy = false
        local ok_done, err = pcall(function() if spec.done then spec.done() end end)
        Settle.finish(token)
        if not ok_done then error(err, 0) end
    end
    local function step()
        index = index + 1
        local ok = pcall(function()
            local k = ease(index / frames)
            for _, part in ipairs(usable) do
                part.paint(Screen.bb, k, part.region)
                pcall(Dither.apply, Screen.bb, part.region)
                pcall(UIManager.setDirty, UIManager, nil, "fast", Geom:new{ x = part.region.x, y = part.region.y, w = part.region.w, h = part.region.h })
            end
            if UIManager.forceRePaint then UIManager:forceRePaint() end
        end)
        if not ok or index >= frames then
            finish()
        else
            UIManager:scheduleIn(interval, step)
        end
    end
    step()
    return true
end

-- Drawing primitives -----------------------------------------------------------------
-- KOReader wandelt in paintRect/paintRoundedRect RGB-Farben in Grau um, waehrend
-- die runden Ecken farbig bleiben. Farben daher ueber die RGB32-Wege zeichnen.
local ffi = require("ffi")
local function isRGB(c) return type(c) == "cdata" and ffi.istype("ColorRGB32", c) end
local function fillRect(bb, x, y, w, h, c)
    if isRGB(c) and bb.paintRectRGB32 then bb:paintRectRGB32(x, y, w, h, c) else bb:paintRect(x, y, w, h, c) end
end
InkUI.fillRect = fillRect

local function paintRect(bb, x, y, w, h, c)
    x, y, w, h = round(x), round(y), round(w), round(h)
    if w > 0 and h > 0 then fillRect(bb, x, y, w, h, c) end
end

local function roundedRect(bb, x, y, w, h, c, r)
    x, y, w, h = round(x), round(y), round(w), round(h)
    if w < 1 or h < 1 then return end
    r = clamp(round(r or 0), 0, math.floor(math.min(w, h) / 2))
    if r < 1 then fillRect(bb, x, y, w, h, c)
    elseif isRGB(c) and bb.paintRoundedRectRGB32 then bb:paintRoundedRectRGB32(x, y, w, h, c, r)
    else bb:paintRoundedRect(x, y, w, h, c, r) end
end
InkUI.roundedRect = roundedRect

-- A rounded plate with an outline; the outline is drawn as a second, inset plate.
local function plate(bb, x, y, w, h, r, fill, line, line_w)
    line_w = line_w or 0
    if line and line_w > 0 then
        roundedRect(bb, x, y, w, h, line, r)
        roundedRect(bb, x + line_w, y + line_w, w - 2 * line_w, h - 2 * line_w, fill, r - line_w)
    else
        roundedRect(bb, x, y, w, h, fill, r)
    end
end
InkUI.plate = plate

local function disc(bb, cx, cy, r, c)
    if r < 1 then return end
    bb:paintCircle(round(cx), round(cy), round(r), c)
end

local function ringShape(bb, cx, cy, r, w, c)
    if r < 2 then return end
    bb:paintCircle(round(cx), round(cy), round(r), c, math.max(1, round(w)))
end
InkUI.disc, InkUI.ring = disc, ringShape

local function line(bb, x0, y0, x1, y1, t, c)
    t = math.max(1, round(t))
    local dx, dy = x1 - x0, y1 - y0
    local steps = math.max(math.abs(dx), math.abs(dy))
    local stride = math.max(1, t / 3)
    if steps < 1 then fillRect(bb, round(x0 - t / 2), round(y0 - t / 2), t, t, c) return end
    local n = math.ceil(steps / stride)
    for i = 0, n do
        local k = i / n
        fillRect(bb, round(x0 + dx * k - t / 2), round(y0 + dy * k - t / 2), t, t, c)
    end
end
InkUI.line = line

-- Arc on a circle; angles in radians, 0 = right, counter-clockwise on screen.
local function arc(bb, cx, cy, r, a0, a1, t, c)
    local n = math.max(8, math.ceil(math.abs(a1 - a0) * r / 4))
    local px, py
    for i = 0, n do
        local a = a0 + (a1 - a0) * i / n
        local x, y = cx + r * math.cos(a), cy - r * math.sin(a)
        if px then line(bb, px, py, x, y, t, c) end
        px, py = x, y
    end
end

-- Scanline polygon fill (even-odd), used for stars and the ink blobs.
local function fillPolygon(bb, xs, ys, n, c, max_w, max_h)
    local ymin, ymax = math.huge, -math.huge
    for i = 1, n do
        if ys[i] < ymin then ymin = ys[i] end
        if ys[i] > ymax then ymax = ys[i] end
    end
    local y0, y1 = math.max(0, math.floor(ymin)), math.min(max_h - 1, math.ceil(ymax))
    local cross = {}
    for y = y0, y1 do
        local yc, count = y + .5, 0
        local px, py = xs[n], ys[n]
        for i = 1, n do
            local cx, cy = xs[i], ys[i]
            if (py <= yc and cy > yc) or (cy <= yc and py > yc) then
                count = count + 1
                cross[count] = px + (yc - py) * (cx - px) / (cy - py)
            end
            px, py = cx, cy
        end
        for i = 2, count do
            local v, j = cross[i], i - 1
            while j >= 1 and cross[j] > v do cross[j + 1] = cross[j]; j = j - 1 end
            cross[j + 1] = v
        end
        for i = 1, count - 1, 2 do
            local xa, xb = math.max(0, round(cross[i])), math.min(max_w, round(cross[i + 1]))
            if xb > xa then fillRect(bb, xa, y, xb - xa, 1, c) end
        end
    end
end
InkUI.fillPolygon = fillPolygon

-- Icons ---------------------------------------------------------------------------------
-- Line icons drawn with primitives, so they scale to every size (the grow
-- animation needs that) and always use the theme colors handed in.
local Icons = {}
InkUI.Icons = Icons

local function stroke(size) return math.max(2, round(size * .075)) end

function Icons.network(bb, x, y, s, ink, accent)
    local t, cx, base = stroke(s), x + s * .5, y + s * .80
    for _, r in ipairs({ .22, .40, .58 }) do arc(bb, cx, base, r * s, math.pi / 4, 3 * math.pi / 4, t, ink) end
    disc(bb, cx, base, math.max(2, s * .075), accent)
end

function Icons.display(bb, x, y, s, ink, accent, paper)
    local t, cx = stroke(s), x + s * .5
    plate(bb, x + .08 * s, y + .14 * s, .84 * s, .58 * s, .09 * s, paper, ink, t)
    paintRect(bb, cx - .04 * s, y + .72 * s, .08 * s, .12 * s, ink)
    paintRect(bb, x + .30 * s, y + .84 * s, .40 * s, t, ink)
    local sy = y + .43 * s
    disc(bb, cx, sy, .10 * s, accent)
    for i = 0, 7 do
        local a = i * math.pi / 4
        line(bb, cx + math.cos(a) * .16 * s, sy - math.sin(a) * .16 * s, cx + math.cos(a) * .21 * s, sy - math.sin(a) * .21 * s, math.max(2, t * .7), accent)
    end
end

function Icons.hardware(bb, x, y, s, ink, accent, paper)
    local t = stroke(s)
    plate(bb, x + .26 * s, y + .26 * s, .48 * s, .48 * s, .06 * s, paper, ink, t)
    roundedRect(bb, x + .38 * s, y + .38 * s, .24 * s, .24 * s, accent, .04 * s)
    for _, u in ipairs({ .36, .5, .64 }) do
        paintRect(bb, x + u * s - t / 2, y + .12 * s, t, .14 * s, ink)
        paintRect(bb, x + u * s - t / 2, y + .74 * s, t, .14 * s, ink)
        paintRect(bb, x + .12 * s, y + u * s - t / 2, .14 * s, t, ink)
        paintRect(bb, x + .74 * s, y + u * s - t / 2, .14 * s, t, ink)
    end
end

local function sparkle(bb, cx, cy, r, c, max_w, max_h)
    local k = .26
    local pts = { { 0, -1 }, { k, -k }, { 1, 0 }, { k, k }, { 0, 1 }, { -k, k }, { -1, 0 }, { -k, -k } }
    local xs, ys = {}, {}
    for i, p in ipairs(pts) do xs[i], ys[i] = cx + p[1] * r, cy + p[2] * r end
    fillPolygon(bb, xs, ys, #pts, c, max_w, max_h)
end

function Icons.dockai(bb, x, y, s, ink, accent, paper)
    local t = stroke(s)
    plate(bb, x + .10 * s, y + .14 * s, .80 * s, .56 * s, .14 * s, paper, ink, t)
    line(bb, x + .30 * s, y + .70 * s, x + .25 * s, y + .88 * s, t, ink)
    line(bb, x + .25 * s, y + .88 * s, x + .47 * s, y + .70 * s, t, ink)
    sparkle(bb, x + .50 * s, y + .42 * s, .19 * s, accent, Screen:getWidth(), Screen:getHeight())
    sparkle(bb, x + .73 * s, y + .27 * s, .07 * s, accent, Screen:getWidth(), Screen:getHeight())
end

function Icons.homescreen(bb, x, y, s, ink, accent)
    local q = .32 * s
    for i = 0, 1 do for j = 0, 1 do
        roundedRect(bb, x + (.16 + i * .36) * s, y + (.16 + j * .36) * s, q, q, (i == 1 and j == 0) and accent or ink, .08 * s)
    end end
end

function Icons.lockscreen(bb, x, y, s, ink, accent, paper)
    local t, cx = stroke(s), x + s * .5
    arc(bb, cx, y + .38 * s, .18 * s, 0, math.pi, t * 1.2, ink)
    paintRect(bb, cx - .18 * s - t * .6, y + .38 * s, t * 1.2, .12 * s, ink)
    paintRect(bb, cx + .18 * s - t * .6, y + .38 * s, t * 1.2, .12 * s, ink)
    roundedRect(bb, x + .20 * s, y + .48 * s, .60 * s, .40 * s, ink, .07 * s)
    disc(bb, cx, y + .64 * s, .065 * s, accent)
    paintRect(bb, cx - .02 * s, y + .64 * s, .04 * s, .12 * s, accent)
end

function Icons.storage(bb, x, y, s, ink, accent, paper)
    local t = stroke(s)
    for i = 0, 1 do
        local top = y + (.16 + i * .36) * s
        plate(bb, x + .10 * s, top, .80 * s, .28 * s, .07 * s, paper, ink, t)
        disc(bb, x + .76 * s, top + .14 * s, .04 * s, accent)
        paintRect(bb, x + .20 * s, top + .14 * s - t / 2, .30 * s, t, ink)
    end
end

function Icons.health(bb, x, y, s, ink, accent, paper)
    local t, cx, cy = stroke(s), x + s * .5, y + s * .5
    local px, py
    for i = 0, 24 do
        local u = i / 24
        local ex, ey = x + (.08 + .84 * u) * s, cy - math.sin(math.pi * u) * .30 * s
        if px then line(bb, px, py, ex, ey, t, ink) end
        px, py = ex, ey
    end
    px, py = nil, nil
    for i = 0, 24 do
        local u = i / 24
        local ex, ey = x + (.08 + .84 * u) * s, cy + math.sin(math.pi * u) * .30 * s
        if px then line(bb, px, py, ex, ey, t, ink) end
        px, py = ex, ey
    end
    ringShape(bb, cx, cy, .15 * s, t, ink)
    disc(bb, cx, cy, .075 * s, accent)
end

function Icons.features(bb, x, y, s, ink, accent)
    local cx, cy, xs, ys = x + s * .5, y + s * .53, {}, {}
    for i = 0, 9 do
        local a = -math.pi / 2 + i * math.pi / 5
        local r = (i % 2 == 0) and .42 * s or .18 * s
        xs[i + 1], ys[i + 1] = cx + r * math.cos(a), cy + r * math.sin(a)
    end
    fillPolygon(bb, xs, ys, 10, ink, Screen:getWidth(), Screen:getHeight())
    disc(bb, cx, cy, .08 * s, accent)
end

function Icons.simple(bb, x, y, s, ink, accent)
    local t, cx, cy = stroke(s), x + s * .5, y + s * .5
    ringShape(bb, cx, cy, .40 * s, t, ink)
    ringShape(bb, cx, cy, .22 * s, t, ink)
    disc(bb, cx, cy, .08 * s, accent)
end

function Icons.general(bb, x, y, s, ink, accent, paper)
    local t, cx, cy = stroke(s), x + s * .5, y + s * .5
    for i = 0, 7 do
        local a = i * math.pi / 4
        line(bb, cx + math.cos(a) * .27 * s, cy - math.sin(a) * .27 * s, cx + math.cos(a) * .38 * s, cy - math.sin(a) * .38 * s, .13 * s, ink)
    end
    disc(bb, cx, cy, .28 * s, ink)
    disc(bb, cx, cy, .15 * s, paper)
    disc(bb, cx, cy, .07 * s, accent)
end

function Icons.search(bb, x, y, s, ink, accent)
    local t = stroke(s)
    ringShape(bb, x + .43 * s, y + .43 * s, .27 * s, t * 1.2, ink)
    line(bb, x + .63 * s, y + .63 * s, x + .88 * s, y + .88 * s, t * 1.4, ink)
end

function Icons.back(bb, x, y, s, ink)
    local t = math.max(3, stroke(s) * 1.3)
    line(bb, x + .62 * s, y + .18 * s, x + .30 * s, y + .50 * s, t, ink)
    line(bb, x + .30 * s, y + .50 * s, x + .62 * s, y + .82 * s, t, ink)
end

function Icons.chevron(bb, x, y, s, ink)
    local t = math.max(3, stroke(s) * 1.3)
    line(bb, x + .34 * s, y + .18 * s, x + .68 * s, y + .50 * s, t, ink)
    line(bb, x + .68 * s, y + .50 * s, x + .34 * s, y + .82 * s, t, ink)
end

function Icons.info(bb, x, y, s, ink, accent, paper)
    local t = stroke(s)
    ringShape(bb, x + s * .5, y + s * .5, .42 * s, t, ink)
    disc(bb, x + s * .5, y + .30 * s, .055 * s, ink)
    paintRect(bb, x + s * .5 - t / 2, y + .42 * s, t, .30 * s, ink)
end

function Icons.draw(bb, kind, x, y, size, ink, accent, paper)
    local fn = Icons[kind] or Icons.general
    fn(bb, x, y, size, ink, accent or ink, paper or Blitbuffer.COLOR_WHITE)
end

-- Icon "plate" used by the home screen tiles: the plate grows and fills with the
-- button color while a finger rests on it (k = 0 at rest, 1 fully pressed).
local TINTS = {
    network = { 37, 112, 214 }, display = { 232, 126, 30 }, hardware = { 74, 88, 110 },
    dockai = { 128, 76, 200 }, homescreen = { 22, 148, 132 }, lockscreen = { 206, 62, 74 },
    storage = { 54, 104, 160 }, health = { 40, 146, 84 }, features = { 196, 140, 16 },
    simple = { 196, 70, 140 }, general = { 96, 100, 108 },
}

function InkUI.drawPlate(bb, cx, cy, size, kind, pal, k)
    k = k or 0
    local half = size / 2
    local x, y = round(cx - half), round(cy - half)
    local t = TINTS[kind] or TINTS.general
    local tint = colorOf(t[1], t[2], t[3])
    local white = colorOf(255, 255, 255)
    local fill = InkUI.mix(tint, colorOf(0, 0, 0), k * .35)
    local radius, drop = size * .26, math.max(3, round(size * .045))
    -- weicher Schatten, dann volle Farbflaeche mit weissem Zeichen
    roundedRect(bb, x, y + drop, round(size), round(size), InkUI.mix(pal.background, colorOf(0, 0, 0), .18), radius)
    roundedRect(bb, x, y, round(size), round(size), fill, radius)
    local inner = size * .62
    Icons.draw(bb, kind, cx - inner / 2, cy - inner / 2, inner, white, InkUI.mix(white, tint, .3), fill)
end

--[[--
Press-grow driver. While a finger rests on a control it eases up to `max` times
its size and back to 1 when the finger leaves. The easing is exponential (each
step covers a fixed share of the remaining distance), so it never jumps.
spec = {
  appdock, max = 1.14,
  region = function() -> {x,y,w,h} screen rect that contains the control at max size,
  clip   = function() -> visible rect (or nil),
  restore = function(bb, region)  paints what is behind the control,
  paint  = function(bb, s, k)     paints the control at scale s (k = growth 0..1),
  final  = function()             repaints the real, undithered widget at rest.
}
--]]--
local Grow = {}
Grow.__index = Grow

function InkUI.newGrow(spec)
    return setmetatable({ spec = spec, s = 1, target = 1, running = false }, Grow)
end

function Grow:_frame(finished)
    local spec = self.spec
    local full = spec.region()
    local region = clipRect(full, spec.clip and spec.clip())
    if not region then return end
    -- A control that is partly scrolled out of view stays still.
    if region.w < math.min(round(full.w), Screen:getWidth()) - 1 or region.h < round(full.h) - 1 then return end
    local ok = pcall(function()
        local max = spec.max or 1.14
        spec.restore(Screen.bb, region)
        if finished and self.s <= 1.0001 then
            -- back at rest: the real, undithered look, then a normal refresh
            spec.paint(Screen.bb, 1, 0)
            pcall(UIManager.setDirty, UIManager, nil, "ui", Geom:new{ x = region.x, y = region.y, w = region.w, h = region.h })
            if UIManager.forceRePaint then UIManager:forceRePaint() end
        else
            spec.paint(Screen.bb, self.s, clamp((self.s - 1) / (max - 1), 0, 1))
            present(Screen.bb, region)
        end
    end)
    if not ok then logger.warn("AppDock InkUI: grow frame failed") end
end

function Grow:_step()
    local spec = self.spec
    self.s = self.s + (self.target - self.s) * .5
    local finished = math.abs(self.target - self.s) < .012
    if finished then self.s = self.target end
    self:_frame(finished)
    if finished then
        self.running = false
        -- Back at rest: the animation (press and release) is over.
        if self.target == 1 then Settle.finish(self) end
    else
        UIManager:scheduleIn(.03, function() self:_step() end)
    end
end

function Grow:_kick()
    if self.running or InkUI._busy or not InkUI.enabled(self.spec.appdock) then return end
    self.running = true
    Settle.begin(self)
    self:_step()
end

function Grow:press() self.target = self.spec.max or 1.14; self:_kick() end
function Grow:release()
    if self.target == 1 and self.s == 1 then return end
    self.target = 1
    if not self.running then self.running = false; self:_kick() end
end
-- Used by taps: no shrinking animation, the next screen takes over.
function Grow:cancel() self.target, self.s, self.running = 1, 1, false; Settle.finish(self) end

-- Page transitions ------------------------------------------------------------------------------
-- Anim.run with a Settle token: released after the animation's cleanup, also when it bails out.
local function runTracked(opts)
    local token = {}
    Settle.begin(token)
    local cleanup = opts.cleanup
    opts.cleanup = function()
        if cleanup then pcall(cleanup) end
        Settle.finish(token)
    end
    local ok, started = pcall(Anim.run, opts)
    if not ok then Settle.finish(token); error(started, 0) end
    return started
end

local function rawScreen()
    if not (ok_anim and Anim) then return nil end
    local ok, copy = pcall(Anim.copyScreen)
    return ok and copy or nil
end

-- Paints `pane` (a widget built for the new state) over `canvas` and captures it.
local function renderOver(canvas, build, pane_x, pane_y, rect)
    local ok, err = pcall(function()
        local pane = build()
        pane:paintTo(canvas, pane_x, pane_y)
    end)
    if not ok then logger.warn("AppDock InkUI: offscreen page failed", err) return nil end
    return Anim.capture(rect, canvas)
end

--[[--
Ink transition. Ink flows out of `origin`, covers the screen, then drains
(down for "open", up for "back") and uncovers the new page.
opts = {
  appdock, origin = {x,y}, rect = {x,y,w,h} (area covered, default full screen),
  pal = InkUI.palette,
  mid       = function()  switches the real state (runs while the screen is black),
  build_new = function()  returns the widget of the new page,
  pane_x, pane_y,         where build_new()'s widget sits on screen,
  done      = function()  rebuilds the real UI (no refresh; the overlay hand-off repaints),
  instant   = function()  used when the animation cannot run,
}
--]]--
local FLOOD_FRAMES, DRAIN_FRAMES = 6, 5

local function wrap(theta)
    while theta > math.pi do theta = theta - 2 * math.pi end
    while theta < -math.pi do theta = theta + 2 * math.pi end
    return theta
end

function InkUI.flood(opts)
    local function instant()
        if opts.mid then pcall(opts.mid) end
        if opts.instant then opts.instant() elseif opts.done then opts.done() end
        return false
    end
    if not (ok_anim and Anim) or not InkUI.enabled(opts.appdock) or not Anim.enabled(opts.appdock) then return instant() end
    local rect = opts.rect or Anim.screenRect()
    local raw = rawScreen()
    if not raw then return instant() end
    local old = Anim.capture(rect, raw)
    if not old then raw:free() return instant() end

    local W, H = rect.w, rect.h
    local ox = clamp(opts.origin and opts.origin.x or W / 2, rect.x, rect.x + W)
    local oy = clamp(opts.origin and opts.origin.y or H / 2, rect.y, rect.y + H)
    local dmax = 0
    for _, c in ipairs({ { rect.x, rect.y }, { rect.x + W, rect.y }, { rect.x, rect.y + H }, { rect.x + W, rect.y + H } }) do
        dmax = math.max(dmax, math.sqrt((c[1] - ox) ^ 2 + (c[2] - oy) ^ 2))
    end
    local rmax = dmax / .955 * 1.015
    local ink = opts.pal and opts.pal.flood or Blitbuffer.COLOR_BLACK

    -- Organic shape of this particular flood.
    local phase = { math.random() * 6.28, math.random() * 6.28, math.random() * 6.28 }
    local fingers = {}
    for i = 1, 5 do
        fingers[i] = { a = (i - 1) * 2 * math.pi / 5 + (math.random() - .5) * 1.1, len = .16 + math.random() * .20, w = .20 + math.random() * .12 }
    end
    local POINTS = 120
    local layers = { { 1.0, 205 }, { .985, 150 }, { .970, 90 }, { .955, nil } }
    local function noise(a)
        return .5 * math.sin(3 * a + phase[1]) + .3 * math.sin(5 * a + phase[2]) + .2 * math.sin(9 * a + phase[3])
    end
    local function floodRadius(a, u)
        local grow = u ^ 1.55
        local wob = .22 * (1 - u) ^ 1.2
        local f = 0
        for _, finger in ipairs(fingers) do
            local d = wrap(a - finger.a) / finger.w
            f = f + finger.len * math.exp(-d * d)
        end
        return rmax * grow * (1 + wob * noise(a) + (1 - u) ^ 1.4 * f)
    end
    local flood_box = { x0 = ox, y0 = oy, x1 = ox, y1 = oy }
    local function floodBox(u)
        local x0, y0, x1, y1 = ox, oy, ox, oy
        for i = 0, POINTS - 1 do
            local a = i * 2 * math.pi / POINTS
            local r = floodRadius(a, u)
            local x, y = ox + r * math.cos(a), oy + r * math.sin(a)
            x0, y0, x1, y1 = math.min(x0, x), math.min(y0, y), math.max(x1, x), math.max(y1, y)
        end
        return { x = x0 - 3, y = y0 - 3, w = x1 - x0 + 6, h = y1 - y0 + 6 }
    end

    -- Drain: the ink runs off like paint, in drips of different length.
    local up = opts.direction == "up"
    local dphase = { math.random() * 6.28, math.random() * 6.28, math.random() * 6.28 }
    local BAND, FEATHER, DRIP = math.max(3, round(Screen:scaleBySize(2))), math.max(10, round(Screen:scaleBySize(7))), .32
    local function lag(x)
        local v = x / W * 2 * math.pi
        return .5 + .5 * (.5 * math.sin(2 * v + dphase[1]) + .3 * math.sin(5 * v + dphase[2]) + .2 * math.sin(9 * v + dphase[3]))
    end
    local lags = {}
    for i = 0, math.ceil(W / BAND) - 1 do lags[i] = lag((i + .5) * BAND) ^ 1.3 end
    local function boundaries(v)
        local list, lo, hi = {}, math.huge, -math.huge
        for i = 0, #lags do
            local b = clamp(round(H * (v * (1 + DRIP) - DRIP * lags[i])), 0, H)
            list[i] = b
            if b < lo then lo = b end
            if b > hi then hi = b end
        end
        return list, lo, hi
    end
    local bcache = {}
    local function boundsFor(frame)
        local v = clamp((frame - FLOOD_FRAMES) / DRAIN_FRAMES, 0, 1)
        if v <= 0 then local zero = {}; for i = 0, #lags do zero[i] = 0 end return zero, 0, 0 end
        if not bcache[frame] then local l, lo, hi = boundaries(v); bcache[frame] = { l, lo, hi } end
        return bcache[frame][1], bcache[frame][2], bcache[frame][3]
    end
    -- start-edge coordinate s -> screen y for a band of height h
    local function bandY(s, h)
        if up then return rect.y + H - s - h end
        return rect.y + s
    end

    local new, prepared = nil, false
    local function prepare()
        prepared = true
        if opts.mid then pcall(opts.mid) end
        local snap = renderOver(raw, opts.build_new, opts.pane_x or 0, opts.pane_y or 0, rect)
        new = snap
        raw:free(); raw = nil
    end

    local gray_layers = { { 205, 0 }, { 150, 1 }, { 90, 2 } }
    local function drawFlood(bb, u)
        Anim.blit(bb, old, old.x, old.y, rect)
        for _, layer in ipairs(layers) do
            local m, g = layer[1], layer[2]
            local xs, ys = {}, {}
            for i = 0, POINTS - 1 do
                local a = i * 2 * math.pi / POINTS
                local r = floodRadius(a, u) * m
                xs[i + 1], ys[i + 1] = ox + r * math.cos(a), oy + r * math.sin(a)
            end
            fillPolygon(bb, xs, ys, POINTS, g and InkUI.gray(g) or ink, rect.x + W, rect.y + H)
        end
    end

    local function drawDrain(bb, frame)
        local cur = boundsFor(frame)
        local prev = boundsFor(frame - 1)
        local shown = new or old
        local feather = FEATHER
        for i = 0, #lags do
            local x = rect.x + i * BAND
            local w = math.min(BAND, rect.x + W - x)
            if w > 0 then
                local b, pb = cur[i], prev[i]
                -- uncover everything from just above the old edge down to the new one
                local from = math.max(0, pb - feather - 2)
                if b > from then
                    local y = bandY(from, b - from)
                    bb:blitFrom(shown.bb, x, y, x - shown.x, y - shown.y, w, b - from)
                end
                -- soft wet edge: three gray steps, turned into patterns by the dither pass
                for li, g in ipairs(gray_layers) do
                    local step = feather / 3
                    local top = b - feather + (li - 1) * step
                    if b > 0 and top >= 0 then paintRect(bb, x, bandY(top, step), w, math.max(1, step), InkUI.gray(g[1])) end
                end
                if b < H then paintRect(bb, x, bandY(b, H - b), w, H - b, ink) end
            end
        end
    end

    local function regionAt(_, frame)
        if frame <= FLOOD_FRAMES then
            local box = floodBox(frame / FLOOD_FRAMES)
            return clipRect(box, rect)
        end
        local _, lo = boundsFor(frame - 1)
        local _, _, hi = boundsFor(frame)
        local s0, s1 = math.max(0, lo - FEATHER - 3), math.min(H, hi + 3)
        if s1 <= s0 then s0, s1 = 0, H end
        return { x = rect.x, y = bandY(s0, s1 - s0), w = W, h = s1 - s0 }
    end

    local frames = FLOOD_FRAMES + DRAIN_FRAMES
    local started = runTracked{
        region = rect, frames = frames, interval = .02, ease = function(t) return t end,
        region_at = regionAt,
        draw = function(bb, p)
            local frame = clamp(round(p * frames), 1, frames)
            if frame <= FLOOD_FRAMES then
                drawFlood(bb, frame / FLOOD_FRAMES)
                local region = clipRect(floodBox(frame / FLOOD_FRAMES), rect)
                if region then pcall(Dither.apply, bb, region) end
            else
                if not prepared then prepare() end
                drawDrain(bb, frame)
                local region = regionAt(nil, frame)
                if region then pcall(Dither.apply, bb, region) end
            end
        end,
        done = function()
            if not prepared then pcall(opts.mid or function() end) end
            if opts.done then opts.done() end
        end,
        cleanup = function()
            Anim.free(old); Anim.free(new)
            if raw then raw:free(); raw = nil end
        end,
    }
    return started
end

--[[--
Slide transition (new page pushes the old one out), dithered like everything else.
opts: appdock, rect, direction = "left" | "right", mid, build_new, pane_x, pane_y, done, instant
--]]--
function InkUI.push(opts)
    local function instant()
        if opts.mid then pcall(opts.mid) end
        if opts.instant then opts.instant() elseif opts.done then opts.done() end
        return false
    end
    if not (ok_anim and Anim) or not InkUI.enabled(opts.appdock) or not Anim.enabled(opts.appdock) then return instant() end
    local rect = opts.rect
    local raw = rawScreen()
    if not raw then return instant() end
    local old = Anim.capture(rect, raw)
    if not old then raw:free() return instant() end
    if opts.mid then pcall(opts.mid) end
    local new = renderOver(raw, opts.build_new, opts.pane_x or 0, opts.pane_y or 0, rect)
    raw:free()
    if not new then Anim.free(old) if opts.done then opts.done() end return false end
    return runTracked{
        region = rect, frames = 5, ease = Anim.easeOut,
        draw = function(bb, t) Anim.drawPush(bb, old, new, rect, opts.direction or "left", t) end,
        done = function() if opts.done then opts.done() end end,
        cleanup = function() Anim.free(old); Anim.free(new) end,
    }
end

-- Rebuilds the host without painting; the animation overlay hand-off repaints it.
function InkUI.quietRebuild(context, instance)
    local host = context and context.host
    local manager = context and context.manager
    if not host or host._closed or not manager or manager.active_host ~= host then return false end
    return pcall(host.rebuild, host)
end

-- Ink animations need a plain full-screen host (not a movable window).
function InkUI.canTransition(appdock, context)
    local host = context and context.host
    if not host or host.is_window or host._closed then return false end
    return InkUI.enabled(appdock) and ok_anim and Anim and Anim.enabled(appdock)
end

return InkUI
