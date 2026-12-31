--[[--
AppDock InkUI Manager: the one place for the look of AppDock.

Inspired by the theme system of Linux Mint: colors, shapes, effects, backgrounds,
logo sets, glow and animations are managed together, with a live preview.

    home        hero banner with a live mini homescreen + colorful category cards
    themes      color themes, night mode, custom themes, Store designs
    shapes      logo shape, spacing, card shapes
    effects     card effects, outlines
    wallpaper   picture, opacity, interval change
    logos       Standard / Cinnamon / Letters
    glow        glow behind app logos
    animations  master switch, speed, launch animation, key ripple

The pane is painted by hand (like the Gallery): every page is drawn into an
off-screen buffer with gradients, soft shadows and the active theme colors. The
same drawing code is used for the little pulse animation of a tapped card and
for the sliding switches, so E-Ink only ever refreshes small regions.

Settings keep their old homes (settings.theme, .layout, .skin, .wallpaper, .beta,
.effects, .animations); new values are in settings.inkui (see appdock_logoset.lua)
and settings.wallpaper (.rotate, .opacity).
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
local Theme = require("appdock_theme")
local InkUI = require("appdock_inkui")
local Wallpaper = require("appdock_wallpaper")
local LogoSet = require("appdock_logoset")
local ok_logo, DAppLogo = pcall(require, "appdock_logo")
if not ok_logo then DAppLogo = nil end
local ok_skin, Skin = pcall(require, "appdock_skin")
if not ok_skin then Skin = nil end
local logger = require("logger")

local Screen = Device.screen
local floor, max, min, sqrt, sin, cos, pi = math.floor, math.max, math.min, math.sqrt, math.sin, math.cos, math.pi

local Mgr = {}
Mgr.__index = Mgr

---------------------------------------------------------------------------
-- Text, colors
---------------------------------------------------------------------------
local function sc(value) return Screen:scaleBySize(value) end

local function german(appdock)
    local language = appdock and appdock.settings and appdock.settings.language
    if language then return language == "de" end
    local ok, value = pcall(function() return G_reader_settings:readSetting("language") end)
    return ok and type(value) == "string" and value:sub(1, 2) == "de"
end

local function clamp(v, lo, hi) return max(lo, min(hi, v)) end

local function rgb(r, g, b)
    r, g, b = clamp(floor(r + .5), 0, 255), clamp(floor(g + .5), 0, 255), clamp(floor(b + .5), 0, 255)
    if Screen:isColorEnabled() then return Blitbuffer.ColorRGB32(r, g, b, 0xFF) end
    return Blitbuffer.Color8(floor(.299 * r + .587 * g + .114 * b))
end

local function lerpRGB(a, b, k)
    return { a[1] + (b[1] - a[1]) * k, a[2] + (b[2] - a[2]) * k, a[3] + (b[3] - a[3]) * k }
end

local function col(t) return rgb(t[1], t[2], t[3]) end

local function hexRGB(hex)
    local ok, r, g, b = pcall(function()
        local s = tostring(hex or ""):gsub("^#", "")
        if #s ~= 6 then return nil end
        return tonumber(s:sub(1, 2), 16), tonumber(s:sub(3, 4), 16), tonumber(s:sub(5, 6), 16)
    end)
    if ok and r and g and b then return { r, g, b } end
    return { 120, 120, 200 }
end

local WHITE_T = { 255, 255, 255 }
local BLACK_T = { 0, 0, 0 }

-- One hue pair per category: every card has its own color, whatever the theme.
local CATS = {
    themes    = { c1 = { 150, 92, 238 }, c2 = { 238, 88, 168 } },
    shapes    = { c1 = { 28, 186, 160 }, c2 = { 38, 128, 206 } },
    effects   = { c1 = { 250, 142, 60 }, c2 = { 236, 70, 96 } },
    wallpaper = { c1 = { 72, 152, 242 }, c2 = { 112, 92, 232 } },
    logos     = { c1 = { 252, 194, 52 }, c2 = { 240, 122, 40 } },
    glow      = { c1 = { 248, 220, 70 }, c2 = { 126, 200, 84 } },
    anim      = { c1 = { 92, 212, 134 }, c2 = { 30, 160, 156 } },
}
local ORDER = { "themes", "shapes", "effects", "wallpaper", "logos", "glow", "anim" }

local function tr(appdock, de, en) return german(appdock) and de or en end

local TITLES = {
    themes = { "Farbthemes", "Color themes" }, shapes = { "Formen", "Shapes" },
    effects = { "Effekte", "Effects" }, wallpaper = { "Hintergrund", "Wallpaper" },
    logos = { "Logo-Sätze", "Logo sets" }, glow = { "Leuchteffekte", "Glow" },
    anim = { "Animationen", "Animations" },
}

---------------------------------------------------------------------------
-- Painting primitives (all take the buffer, so animations can reuse them)
---------------------------------------------------------------------------
local function fill(bb, x, y, w, h, c)
    x, y, w, h = floor(x + .5), floor(y + .5), floor(w + .5), floor(h + .5)
    if w > 0 and h > 0 then InkUI.fillRect(bb, x, y, w, h, c) end
end

local function rrect(bb, x, y, w, h, c, r) InkUI.roundedRect(bb, x, y, w, h, c, r) end

--- Gradient in a rounded rectangle, painted in horizontal bands split in a few
--- segments (so the gradient runs diagonally). Corners are cut by row insets.
local function gradient(bb, x, y, w, h, r, t1, t2)
    x, y, w, h = floor(x + .5), floor(y + .5), floor(w + .5), floor(h + .5)
    if w < 2 or h < 2 then return end
    r = min(r, floor(min(w, h) / 2))
    local band = max(2, floor(h / 40))
    local segments = w > sc(150) and 4 or 2
    for row = 0, h - 1, band do
        local bh = min(band, h - row)
        local cy = row + bh / 2
        local inset = 0
        if cy < r then
            local dy = r - cy
            inset = r - sqrt(max(0, r * r - dy * dy))
        elseif cy > h - r then
            local dy = cy - (h - r)
            inset = r - sqrt(max(0, r * r - dy * dy))
        end
        inset = floor(inset + .5)
        local span = w - 2 * inset
        if span > 0 then
            local sw = span / segments
            for seg = 0, segments - 1 do
                local k = clamp((cy / h) * .68 + ((seg + .5) / segments) * .32, 0, 1)
                local x0 = x + inset + floor(seg * sw)
                local x1 = x + inset + floor((seg + 1) * sw)
                fill(bb, x0, y + row, x1 - x0, bh, col(lerpRGB(t1, t2, k)))
            end
        end
    end
end

local function shadow(bb, x, y, w, h, r, bg, drop)
    drop = drop or sc(5)
    local layers = { { 3, .05 }, { 2, .09 }, { 1, .15 } }
    for _, layer in ipairs(layers) do
        local grow = layer[1] * max(1, floor(drop / 3))
        rrect(bb, x - grow + 1, y + drop - grow + 2, w + 2 * grow - 2, h + 2 * grow - 2,
            InkUI.mix(bg, Blitbuffer.COLOR_BLACK, layer[2]), r + grow)
    end
end

local function textWidget(text, size, bold, color, max_w)
    return TextWidget:new{
        text = tostring(text or ""), face = Font:getFace(bold and "cfont" or "smallinfofont", size),
        fgcolor = color, bold = bold or false, max_width = max_w, padding = 0,
    }
end

local function drawText(bb, text, x, y, size, color, bold, max_w)
    local widget = textWidget(text, size, bold, color, max_w)
    local s = widget:getSize()
    widget:paintTo(bb, floor(x), floor(y))
    widget:free()
    return s.w, s.h
end

local function textSize(text, size, bold, max_w)
    local widget = textWidget(text, size, bold, Blitbuffer.COLOR_BLACK, max_w)
    local s = widget:getSize()
    widget:free()
    return s.w, s.h
end

local function star(bb, cx, cy, r, c)
    local xs, ys = {}, {}
    for i = 0, 7 do
        local a = i * pi / 4 - pi / 2
        local rr = (i % 2 == 0) and r or r * .28
        xs[i + 1], ys[i + 1] = cx + rr * cos(a), cy + rr * sin(a)
    end
    InkUI.fillPolygon(bb, xs, ys, 8, c, Screen:getWidth(), Screen:getHeight())
end

local function triangle(bb, x1, y1, x2, y2, x3, y3, c)
    InkUI.fillPolygon(bb, { x1, x2, x3 }, { y1, y2, y3 }, 3, c, Screen:getWidth(), Screen:getHeight())
end

local function check(bb, x, y, s, c)
    InkUI.line(bb, x + s * .18, y + s * .52, x + s * .42, y + s * .76, max(2, s * .14), c)
    InkUI.line(bb, x + s * .42, y + s * .76, x + s * .84, y + s * .26, max(2, s * .14), c)
end

---------------------------------------------------------------------------
-- Category glyphs (white, drawn on the colored cards)
---------------------------------------------------------------------------
local GLYPH = {}
local function white() return Blitbuffer.COLOR_WHITE end

function GLYPH.themes(bb, x, y, s, t)
    local cx, cy = x + s / 2, y + s / 2
    InkUI.disc(bb, cx, cy, s * .46, white())
    InkUI.disc(bb, cx - s * .17, cy - s * .12, s * .09, col(CATS.effects.c2))
    InkUI.disc(bb, cx + s * .12, cy - s * .18, s * .09, col(CATS.shapes.c1))
    InkUI.disc(bb, cx + s * .2, cy + s * .08, s * .09, col(CATS.wallpaper.c1))
    InkUI.disc(bb, cx - s * .1, cy + s * .2, s * .09, col(CATS.logos.c2))
end
function GLYPH.shapes(bb, x, y, s)
    rrect(bb, x, y + s * .08, s * .42, s * .42, white(), s * .08)
    InkUI.disc(bb, x + s * .76, y + s * .29, s * .21, white())
    triangle(bb, x + s * .5, y + s * .95, x + s * .24, y + s * .52, x + s * .76, y + s * .52, white())
end
function GLYPH.effects(bb, x, y, s)
    star(bb, x + s * .45, y + s * .5, s * .42, white())
    star(bb, x + s * .84, y + s * .2, s * .16, white())
    star(bb, x + s * .8, y + s * .82, s * .12, white())
end
function GLYPH.wallpaper(bb, x, y, s, t)
    rrect(bb, x, y + s * .1, s, s * .8, white(), s * .12)
    local g = col(lerpRGB(t.c1, t.c2, .5))
    triangle(bb, x + s * .12, y + s * .8, x + s * .38, y + s * .38, x + s * .62, y + s * .8, g)
    triangle(bb, x + s * .45, y + s * .8, x + s * .68, y + s * .5, x + s * .9, y + s * .8, col(t.c1))
    InkUI.disc(bb, x + s * .76, y + s * .3, s * .09, col(CATS.logos.c1))
end
function GLYPH.logos(bb, x, y, s, t)
    local q = s * .44
    rrect(bb, x, y, q, q, white(), q * .3)
    rrect(bb, x + s * .56, y, q, q, InkUI.mix(white(), col(t.c1), .35), q * .3)
    rrect(bb, x, y + s * .56, q, q, InkUI.mix(white(), col(t.c1), .35), q * .3)
    rrect(bb, x + s * .56, y + s * .56, q, q, white(), q * .3)
end
function GLYPH.glow(bb, x, y, s, t)
    local cx, cy = x + s / 2, y + s * .46
    for i = 0, 7 do
        local a = i * pi / 4
        InkUI.line(bb, cx + cos(a) * s * .34, cy + sin(a) * s * .34, cx + cos(a) * s * .5, cy + sin(a) * s * .5, max(2, s * .07), white())
    end
    InkUI.disc(bb, cx, cy, s * .24, white())
    rrect(bb, cx - s * .12, y + s * .86, s * .24, s * .1, white(), s * .04)
end
function GLYPH.anim(bb, x, y, s, t)
    InkUI.ring(bb, x + s * .5, y + s * .5, s * .46, max(2, s * .08), white())
    triangle(bb, x + s * .4, y + s * .3, x + s * .4, y + s * .7, x + s * .72, y + s * .5, white())
end

---------------------------------------------------------------------------
-- Painters for the building blocks
---------------------------------------------------------------------------
local function drawCatTile(bb, x, y, w, h, key, title, sub, pal)
    local t = CATS[key]
    local r = sc(20)
    shadow(bb, x, y, w, h, r, pal.background, sc(5))
    gradient(bb, x, y, w, h, r, t.c1, t.c2)
    -- soft highlight on the upper edge
    rrect(bb, x + sc(10), y + sc(6), w - sc(20), max(2, sc(3)), InkUI.mix(col(t.c1), white(), .45), sc(2))
    local icon = min(h * .44, sc(46))
    local bubble = icon + sc(18)
    InkUI.disc(bb, x + sc(16) + bubble / 2, y + sc(14) + bubble / 2, bubble / 2, col(lerpRGB(t.c1, BLACK_T, .18)))
    GLYPH[key](bb, x + sc(16) + (bubble - icon) / 2, y + sc(14) + (bubble - icon) / 2, icon, t)
    local tw = w - sc(32)
    local ty = y + h - sc(16) - sc(15) - sc(14)
    drawText(bb, title, x + sc(16), ty, sc(16), white(), true, tw)
    drawText(bb, sub or "", x + sc(16), ty + sc(21), sc(11), InkUI.mix(white(), col(t.c2), .18), false, tw)
end

local function drawSwitch(bb, x, y, w, h, pos, tint, off)
    local track = InkUI.mix(off, col(tint), clamp(pos, 0, 1))
    rrect(bb, x, y, w, h, track, h / 2)
    local pad = max(2, floor(h * .12))
    local d = h - 2 * pad
    InkUI.disc(bb, x + pad + d / 2 + (w - h) * clamp(pos, 0, 1), y + h / 2, d / 2, white())
end

local function drawRow(bb, x, y, w, h, o, pal)
    local r = sc(16)
    shadow(bb, x, y, w, h, r, pal.background, sc(3))
    rrect(bb, x, y, w, h, pal.surface, r)
    local t = CATS[o.cat or "themes"]
    local b = h - sc(22)
    InkUI.disc(bb, x + sc(12) + b / 2, y + h / 2, b / 2, col(lerpRGB(t.c1, t.c2, .5)))
    local letter = tostring(o.title or "?"):sub(1, 1):upper()
    local lw, lh = textSize(letter, sc(15), true)
    drawText(bb, letter, x + sc(12) + (b - lw) / 2, y + (h - lh) / 2, sc(15), white(), true)
    local tx = x + sc(12) + b + sc(12)
    local right = o.kind == "switch" and sc(64) or (o.kind == "chev" and sc(34) or (o.value and sc(110) or sc(14)))
    local tw = w - (tx - x) - right - sc(8)
    if o.sub and o.sub ~= "" then
        drawText(bb, o.title, tx, y + sc(10), sc(15), pal.ink, true, tw)
        drawText(bb, o.sub, tx, y + sc(33), sc(11), pal.ink2, false, tw)
    else
        local _, th = textSize(o.title, sc(15), true)
        drawText(bb, o.title, tx, y + (h - th) / 2, sc(15), pal.ink, true, tw)
    end
    if o.kind == "switch" then
        local sw, sh = sc(46), sc(26)
        drawSwitch(bb, x + w - sc(14) - sw, y + (h - sh) / 2, sw, sh, o.pos or (o.on and 1 or 0), lerpRGB(t.c1, t.c2, .5), pal.variant)
    elseif o.kind == "chev" then
        InkUI.Icons.chevron(bb, x + w - sc(30), y + (h - sc(18)) / 2, sc(18), pal.ink2)
    elseif o.value then
        local vw = textSize(o.value, sc(13), true, sc(96))
        drawText(bb, o.value, x + w - sc(14) - min(vw, sc(96)), y + (h - sc(16)) / 2, sc(13), col(lerpRGB(t.c1, t.c2, .5)), true, sc(96))
    end
end

local function switchRect(x, y, w, h)
    local sw, sh = sc(46), sc(26)
    return x + w - sc(14) - sw, y + (h - sh) / 2, sw, sh
end

local function drawChip(bb, x, y, w, h, label, on, tint, pal)
    local r = h / 2
    if on then
        shadow(bb, x, y, w, h, r, pal.background, sc(3))
        gradient(bb, x, y, w, h, r, tint.c1, tint.c2)
        local cw = h * .42
        check(bb, x + sc(10), y + (h - cw) / 2, cw, white())
        drawText(bb, label, x + sc(10) + cw + sc(4), y + (h - sc(14)) / 2 - 1, sc(13), white(), true, w - sc(30) - cw)
    else
        rrect(bb, x, y, w, h, pal.outline, r)
        rrect(bb, x + 2, y + 2, w - 4, h - 4, pal.surface, r - 2)
        local lw = textSize(label, sc(13), true, w - sc(16))
        drawText(bb, label, x + (w - min(lw, w - sc(16))) / 2, y + (h - sc(14)) / 2 - 1, sc(13), pal.ink, true, w - sc(16))
    end
end

---------------------------------------------------------------------------
-- Live preview: a little homescreen that follows every setting
---------------------------------------------------------------------------
local SAMPLE = { "settings", "file_manager", "web_browser", "gallery", "music", "analog_clock", "calendar", "inkui" }

local function drawMiniHome(bb, x, y, w, h, appdock, pal)
    local r = sc(20)
    shadow(bb, x, y, w, h, r, pal.background, sc(4))
    rrect(bb, x, y, w, h, pal.ink, r)
    local bezel = max(3, sc(4))
    local ix, iy, iw, ih = x + bezel, y + bezel, w - 2 * bezel, h - 2 * bezel
    rrect(bb, ix, iy, iw, ih, pal.background, r - bezel)
    -- wallpaper picture (with its opacity) when one is active
    local ok, image = pcall(Wallpaper.build, appdock, iw - sc(8), ih - sc(8))
    if ok and image then
        pcall(function() image:paintTo(bb, ix + sc(4), iy + sc(4)) end)
        pcall(function() image:free() end)
    end
    local cols, rows = 4, 2
    local gap = sc(8)
    local ts = floor((iw - gap * (cols + 1)) / cols)
    local shape = Theme.getAppLogoShape(appdock)
    local top = iy + max(sc(14), floor((ih - rows * ts - (rows - 1) * gap - ts * .85) / 2))
    for index, kind in ipairs(SAMPLE) do
        local cx = ix + gap + ((index - 1) % cols) * (ts + gap)
        local cy = top + floor((index - 1) / cols) * (ts + gap)
        local radius = shape == "circle" and floor(ts / 2) or floor(ts * .3)
        rrect(bb, cx, cy + 2, ts, ts, InkUI.mix(pal.background, Blitbuffer.COLOR_BLACK, .12), radius)
        rrect(bb, cx, cy, ts, ts, pal.variant, radius)
        if DAppLogo then
            local logo = DAppLogo:new{ kind = kind, size = floor(ts * .6), ink = pal.ink }
            pcall(function() logo:paintTo(bb, cx + floor(ts * .2), cy + floor(ts * .2)) end)
            pcall(function() logo:free() end)
        end
    end
    local dock_h = floor(ts * .72)
    local dy = iy + ih - dock_h - sc(8)
    rrect(bb, ix + gap, dy, iw - 2 * gap, dock_h, pal.surface, floor(dock_h / 2))
    for i = 1, 4 do
        InkUI.disc(bb, ix + iw * (i / 5), dy + dock_h / 2, max(3, dock_h * .16), i == 2 and pal.accent or pal.variant)
    end
end

---------------------------------------------------------------------------
-- State and layout context
---------------------------------------------------------------------------
function Mgr:new() return setmetatable({}, Mgr) end

function Mgr:_state(instance)
    local st = instance.inkmgr
    if not st then
        st = { page = "home", scroll = {}, hits = {} }
        instance.inkmgr = st
    end
    return st
end

local function appdockOf(context) return context and context.manager and context.manager.appdock end

local function cfg(appdock)
    LogoSet.bind(appdock)
    return LogoSet.config()
end

local function save(appdock)
    if appdock and type(appdock._saveSettings) == "function" then pcall(appdock._saveSettings, appdock) end
end

---------------------------------------------------------------------------
-- Page building blocks (ctx.bb == nil means "only measure")
---------------------------------------------------------------------------
local function shows(ctx, y, h) return ctx.bb ~= nil and y + h >= -4 and y <= ctx.H + 4 end

local function addHit(ctx, x, y, w, h, hit)
    if not ctx.bb or y + h < 0 or y > ctx.H then return end
    hit.x, hit.y, hit.w, hit.h = x, y, w, h
    ctx.hits[#ctx.hits + 1] = hit
end

local function gap(ctx, amount) ctx.y = ctx.y + (amount or ctx.gap) end

local function label(ctx, text, key)
    local y = ctx.y
    local h = sc(22)
    if shows(ctx, y, h) then
        local t = CATS[key or "themes"]
        InkUI.disc(ctx.bb, ctx.m + sc(5), y + h / 2, sc(4), col(lerpRGB(t.c1, t.c2, .5)))
        drawText(ctx.bb, tostring(text):upper(), ctx.m + sc(16), y + sc(3), sc(11), ctx.pal.ink2, true, ctx.W - 2 * ctx.m)
    end
    ctx.y = y + h + sc(6)
end

local function note(ctx, text)
    local widget = TextWidget:new{ text = text, face = Font:getFace("smallinfofont", sc(11)), fgcolor = ctx.pal.ink2, max_width = ctx.W - 2 * ctx.m - sc(8), padding = 0 }
    local y = ctx.y
    local s = widget:getSize()
    if shows(ctx, y, s.h) then widget:paintTo(ctx.bb, ctx.m + sc(4), y) end
    widget:free()
    ctx.y = y + s.h + sc(10)
end

local function row(ctx, o)
    local x, w = ctx.m, ctx.W - 2 * ctx.m
    local h = o.h or sc(64)
    local y = ctx.y
    local pal = ctx.pal
    if shows(ctx, y, h) then drawRow(ctx.bb, x, y, w, h, o, pal) end
    if o.action then
        local hit = { action = o.action, paint = function(bb, px, py, pw, ph) drawRow(bb, px, py, pw, ph, o, pal) end }
        if o.kind == "switch" then
            hit.switch = true
            hit.on = o.on == true
            hit.draw_switch = function(bb, pos)
                local sx, sy, sw, sh = switchRect(x, y, w, h)
                drawRow(bb, x, y, w, h, setmetatable({ pos = pos }, { __index = o }), pal)
            end
        end
        addHit(ctx, x, y, w, h, hit)
    end
    ctx.y = y + h + ctx.gap
end

--- Flowing chips. options = { {id, label} }; tint = CATS key.
local function chips(ctx, options, selected, tint_key, onpick)
    local tint = CATS[tint_key]
    local h = sc(36)
    local x0, x1 = ctx.m, ctx.W - ctx.m
    local x, y = x0, ctx.y
    for _, opt in ipairs(options) do
        local lw = textSize(opt.label, sc(13), true)
        local w = min(x1 - x0, lw + sc(34) + (opt.id == selected and sc(14) or 0))
        if x + w > x1 and x > x0 then x = x0; y = y + h + sc(10) end
        if shows(ctx, y, h) then drawChip(ctx.bb, x, y, w, h, opt.label, opt.id == selected, tint, ctx.pal) end
        local id = opt.id
        local on = id == selected
        local pal = ctx.pal
        addHit(ctx, x, y, w, h, { action = function() onpick(id) end,
            paint = function(bb, px, py, pw, ph) drawChip(bb, px, py, pw, ph, opt.label, on, tint, pal) end, soft = true })
        x = x + w + sc(10)
    end
    ctx.y = y + h + ctx.gap
end

--- "−  value  +" control.
local function stepper(ctx, title, valueText, key, onMinus, onPlus)
    local x, w, h = ctx.m, ctx.W - 2 * ctx.m, sc(66)
    local y = ctx.y
    local pal = ctx.pal
    local t = CATS[key]
    if shows(ctx, y, h) then
        local bb = ctx.bb
        shadow(bb, x, y, w, h, sc(16), pal.background, sc(3))
        rrect(bb, x, y, w, h, pal.surface, sc(16))
        drawText(bb, title, x + sc(16), y + (h - sc(16)) / 2, sc(15), pal.ink, true, w - sc(220))
        local bw = sc(44)
        local bx2 = x + w - sc(14) - bw
        local bx1 = bx2 - sc(80) - bw
        for _, bx in ipairs({ bx1, bx2 }) do
            gradient(bb, bx, y + (h - bw) / 2, bw, bw, bw / 2, t.c1, t.c2)
        end
        InkUI.line(bb, bx1 + bw * .3, y + h / 2, bx1 + bw * .7, y + h / 2, max(3, sc(3)), white())
        InkUI.line(bb, bx2 + bw * .3, y + h / 2, bx2 + bw * .7, y + h / 2, max(3, sc(3)), white())
        InkUI.line(bb, bx2 + bw / 2, y + h / 2 - bw * .2, bx2 + bw / 2, y + h / 2 + bw * .2, max(3, sc(3)), white())
        local vw = textSize(valueText, sc(15), true)
        drawText(bb, valueText, bx1 + bw + (sc(80) - vw) / 2, y + (h - sc(16)) / 2, sc(15), col(lerpRGB(t.c1, t.c2, .5)), true)
        addHit(ctx, bx1 - sc(6), y, bw + sc(12), h, { action = onMinus, soft = true })
        addHit(ctx, bx2 - sc(6), y, bw + sc(12), h, { action = onPlus, soft = true })
    end
    ctx.y = y + h + ctx.gap
end

local function pageHeader(ctx, key, title, sub)
    local x, w, h = ctx.m, ctx.W - 2 * ctx.m, sc(84)
    local y = ctx.y
    local t = CATS[key]
    local pal = ctx.pal
    if shows(ctx, y, h) then
        local bb = ctx.bb
        shadow(bb, x, y, w, h, sc(22), pal.background, sc(5))
        gradient(bb, x, y, w, h, sc(22), t.c1, t.c2)
        local bs = sc(40)
        InkUI.disc(bb, x + sc(14) + bs / 2, y + h / 2, bs / 2, col(lerpRGB(t.c1, BLACK_T, .2)))
        InkUI.line(bb, x + sc(14) + bs * .6, y + h / 2 - bs * .22, x + sc(14) + bs * .38, y + h / 2, max(3, sc(3)), white())
        InkUI.line(bb, x + sc(14) + bs * .38, y + h / 2, x + sc(14) + bs * .6, y + h / 2 + bs * .22, max(3, sc(3)), white())
        local tx = x + sc(14) + bs + sc(14)
        drawText(bb, title, tx, y + sc(16), sc(20), white(), true, w - (tx - x) - sc(84))
        drawText(bb, sub or "", tx, y + sc(46), sc(11), InkUI.mix(white(), col(t.c2), .2), false, w - (tx - x) - sc(84))
        local gs = sc(46)
        GLYPH[key](bb, x + w - gs - sc(18), y + (h - gs) / 2, gs, t)
        star(bb, x + w - gs - sc(34), y + sc(18), sc(6), InkUI.mix(white(), col(t.c1), .2))
    end
    addHit(ctx, x, y, sc(70), h, { action = "back" })
    ctx.y = y + h + ctx.gap + sc(4)
end

local function previewCard(ctx, appdock)
    local w = min(ctx.W - 2 * ctx.m, sc(330))
    local h = sc(190)
    local x = floor((ctx.W - w) / 2)
    local y = ctx.y
    if shows(ctx, y, h) then drawMiniHome(ctx.bb, x, y, w, h, appdock, ctx.pal) end
    ctx.y = y + h + ctx.gap + sc(6)
end

---------------------------------------------------------------------------
-- Pages
---------------------------------------------------------------------------
local PAGES = {}

local function summary(self, appdock, key)
    local s = appdock.settings
    local de = german(appdock)
    if key == "themes" then
        local id, def = Theme.resolveDefinition(s)
        local night = s.theme and s.theme.night_mode == true
        return (def.title or id) .. " · " .. (night and tr(appdock, "Dunkel", "Dark") or tr(appdock, "Hell", "Light"))
    elseif key == "shapes" then
        return (s.layout and s.layout.logo_shape == "circle") and tr(appdock, "Kreis", "Circle") or tr(appdock, "Abgerundet", "Rounded")
    elseif key == "effects" then
        local e = Skin and Skin.normalize(s.skin).effects or "auto"
        return tr(appdock, "Karten-Effekte: ", "Card effects: ") .. (e == "on" and tr(appdock, "an", "on") or (e == "off" and tr(appdock, "aus", "off") or "auto"))
    elseif key == "wallpaper" then
        local w = s.wallpaper or {}
        if w.enabled ~= true then return tr(appdock, "Aus", "Off") end
        local r = w.rotate
        local o = Wallpaper.opacity(appdock)
        if type(r) == "table" and r.enabled then return string.format(tr(appdock, "Wechsel · %d %%", "Rotating · %d %%"), o) end
        return string.format(tr(appdock, "Bild · %d %%", "Picture · %d %%"), o)
    elseif key == "logos" then
        local id = LogoSet.current()
        return id == "cinnamon" and "Cinnamon" or (id == "letters" and tr(appdock, "Buchstaben", "Letters") or "Standard")
    elseif key == "glow" then
        local g = LogoSet.glow()
        return g == "off" and tr(appdock, "Aus", "Off") or (g == "soft" and tr(appdock, "Sanft", "Soft") or tr(appdock, "Stark", "Strong"))
    elseif key == "anim" then
        local on = s.animations ~= false
        local speed = cfg(appdock).anim_speed
        local name = speed == "slow" and tr(appdock, "langsam", "slow") or (speed == "fast" and tr(appdock, "schnell", "fast") or "normal")
        return on and (tr(appdock, "An · ", "On · ") .. name) or tr(appdock, "Aus", "Off")
    end
    return ""
end

function PAGES.home(self, ctx, appdock, instance, context)
    local pal, W, m = ctx.pal, ctx.W, ctx.m
    -- hero banner ----------------------------------------------------------
    local hx, hw, hh = m, W - 2 * m, sc(200)
    local y = ctx.y
    if shows(ctx, y, hh) then
        local bb = ctx.bb
        local c1, c2 = { 112, 84, 238 }, { 250, 112, 118 }
        shadow(bb, hx, y, hw, hh, sc(26), pal.background, sc(6))
        gradient(bb, hx, y, hw, hh, sc(26), c1, c2)
        -- decorative sparkles
        local spark = InkUI.mix(white(), col(c2), .15)
        star(bb, hx + sc(44), y + sc(30), sc(9), spark)
        star(bb, hx + hw * .46, y + sc(26), sc(6), spark)
        star(bb, hx + hw * .4, y + hh - sc(34), sc(8), spark)
        InkUI.disc(bb, hx + sc(26), y + hh - sc(30), sc(5), InkUI.mix(white(), col(c1), .4))
        -- logo + titles
        local ls = sc(54)
        InkUI.disc(bb, hx + sc(20) + ls / 2, y + sc(30) + ls / 2, ls / 2 + sc(5), InkUI.mix(col(c1), white(), .35))
        if DAppLogo then
            local logo = DAppLogo:new{ kind = "inkui", size = ls, ink = white(), force_set = "cinnamon" }
            pcall(function() logo:paintTo(bb, hx + sc(20), y + sc(30)) end)
            pcall(function() logo:free() end)
        end
        local tw = hw * .5 - sc(30)
        drawText(bb, "InkUI", hx + sc(20), y + sc(30) + ls + sc(10), sc(26), white(), true, tw)
        drawText(bb, "Manager", hx + sc(20), y + sc(30) + ls + sc(40), sc(26), InkUI.mix(white(), col(c2), .1), true, tw)
        -- live preview on the right
        local pw, ph = floor(hw * .44), hh - sc(24)
        drawMiniHome(bb, hx + hw - pw - sc(14), y + sc(12), pw, ph, appdock, pal)
    end
    ctx.y = y + hh + ctx.gap + sc(2)

    -- category cards -----------------------------------------------------------
    local function tile(key, x, w, h)
        local title = TITLES[key][german(appdock) and 1 or 2]
        local sub = summary(self, appdock, key)
        local yy = ctx.y
        if shows(ctx, yy, h) then drawCatTile(ctx.bb, x, yy, w, h, key, title, sub, pal) end
        addHit(ctx, x, yy, w, h, { action = "open:" .. key,
            paint = function(bb, px, py, pw, ph) drawCatTile(bb, px, py, pw, ph, key, title, sub, pal) end })
    end
    local full, half = W - 2 * m, floor((W - 2 * m - ctx.gap) / 2)
    local tall, short = sc(118), sc(112)
    -- themes: wide card
    tile("themes", m, full, short)
    ctx.y = ctx.y + short + ctx.gap
    for i = 2, #ORDER, 2 do
        tile(ORDER[i], m, half, tall)
        if ORDER[i + 1] then tile(ORDER[i + 1], m + half + ctx.gap, half, tall) end
        ctx.y = ctx.y + tall + ctx.gap
    end

    local ok_tabs, Tabs = pcall(require, "appdock_tabbar")
    if ok_tabs then
        local on = not (type(appdock.settings.homescreen) == "table" and appdock.settings.homescreen.tabbed == false)
        row(ctx, { cat = "shapes", title = tr(appdock, "Tab-Homescreen", "Tabbed homescreen"),
            sub = tr(appdock, "Regal, Einstellungen, Home, Spiele, Apps", "Library, Settings, Home, Games, Apps"),
            kind = "switch", on = on, action = function()
                Tabs.setEnabled(appdock, not on)
                self:_repaint(instance, context)
            end })
    end

    -- Homescreen-Typ (frueher in den Einstellungen)
    local ok_hs, HS = pcall(require, "appdock_honeycomb")
    if ok_hs and HS and HS.typeRows then
        local proxy = { requestRebuild = function() self:_repaint(instance, context) end }
        for _, r in ipairs(HS.typeRows(appdock, proxy)) do
            row(ctx, { cat = "shapes", title = r.title, sub = r.subtitle, kind = "chev", action = r.callback })
        end
    end
end

local function afterThemeChange(self, instance, context)
    context.requestRebuild("ui")
end

function PAGES.themes(self, ctx, appdock, instance, context)
    local s = appdock.settings
    local de = german(appdock)
    pageHeader(ctx, "themes", TITLES.themes[de and 1 or 2], tr(appdock, "Farben für Homescreen, Apps und Karten", "Colors for homescreen, apps and cards"))
    previewCard(ctx, appdock)
    local night = s.theme and s.theme.night_mode == true
    row(ctx, { cat = "themes", title = tr(appdock, "Dunkles Design", "Dark mode"), sub = tr(appdock, "Dunkle Variante des Themes", "Dark variant of the theme"),
        kind = "switch", on = night, action = function() appdock:setNightMode(not night) afterThemeChange(self, instance, context) end })
    label(ctx, tr(appdock, "Themes", "Themes"), "themes")
    local selected = Theme.resolveDefinition(s)
    local list = Theme.getThemeList(s)
    local half = floor((ctx.W - 2 * ctx.m - ctx.gap) / 2)
    local ch = sc(96)
    local pal = ctx.pal
    for i = 1, #list, 2 do
        local yy = ctx.y
        for j = 0, 1 do
            local theme = list[i + j]
            if theme then
                local x = ctx.m + j * (half + ctx.gap)
                local base = hexRGB(theme.primary)
                local isSel = theme.id == selected
                local function paint(bb, px, py, pw, ph)
                    shadow(bb, px, py, pw, ph, sc(18), pal.background, sc(4))
                    rrect(bb, px, py, pw, ph, pal.surface, sc(18))
                    local bh = floor(ph * .5)
                    gradient(bb, px + sc(6), py + sc(6), pw - sc(12), bh, sc(13), lerpRGB(base, WHITE_T, .35), base)
                    local sw = floor((pw - sc(12)) / 3)
                    fill(bb, px + sc(6) + sw * 2 + 1, py + sc(6) + floor(bh * .55), pw - sc(12) - sw * 2 - 1, floor(bh * .45) - sc(4), col(lerpRGB(base, BLACK_T, .3)))
                    drawText(bb, theme.title, px + sc(12), py + bh + sc(12), sc(13), pal.ink, true, pw - sc(48))
                    drawText(bb, theme.primary .. (theme.gradient and " ✦" or ""), px + sc(12), py + bh + sc(33), sc(10), pal.ink2, false, pw - sc(24))
                    if isSel then
                        InkUI.disc(bb, px + pw - sc(20), py + bh + sc(20), sc(11), col(base))
                        check(bb, px + pw - sc(28), py + bh + sc(12), sc(16), white())
                        InkUI.ring(bb, px + pw / 2, py + ph / 2, 0, 0, pal.ink)
                    end
                end
                if shows(ctx, yy, ch) then paint(ctx.bb, x, yy, half, ch) end
                local id = theme.id
                addHit(ctx, x, yy, half, ch, { paint = paint, action = function() appdock:setTheme(id) afterThemeChange(self, instance, context) end })
            end
        end
        ctx.y = yy + ch + ctx.gap
    end
    row(ctx, { cat = "themes", title = tr(appdock, "Eigenes Theme erstellen", "Create custom theme"), kind = "chev",
        action = function() context.manager:showCustomThemeNameDialog(instance, context) end })
    -- Store designs
    local installed = {}
    for id, record in pairs((s.design and s.design.installed) or {}) do
        if type(record) == "table" and type(record.title) == "string" then installed[#installed + 1] = { id = id, label = record.title } end
    end
    if #installed > 0 then
        table.sort(installed, function(a, b) return a.label:lower() < b.label:lower() end)
        table.insert(installed, 1, { id = "none", label = tr(appdock, "Kein Store-Design", "No Store design") })
        label(ctx, tr(appdock, "Store-Designs", "Store designs"), "themes")
        chips(ctx, installed, (s.design and s.design.active_id) or "none", "themes", function(id)
            appdock:setStoreDesignActive(id ~= "none" and id or nil)
            afterThemeChange(self, instance, context)
        end)
    end
end

function PAGES.shapes(self, ctx, appdock, instance, context)
    local de = german(appdock)
    pageHeader(ctx, "shapes", TITLES.shapes[de and 1 or 2], tr(appdock, "Form der App-Logos und Karten", "Shape of app logos and cards"))
    previewCard(ctx, appdock)
    local layout = appdock.settings.layout
    label(ctx, tr(appdock, "App-Logo-Form", "App logo shape"), "shapes")
    chips(ctx, { { id = "rounded", label = tr(appdock, "Abgerundet", "Rounded") }, { id = "circle", label = tr(appdock, "Kreis", "Circle") } },
        layout.logo_shape == "circle" and "circle" or "rounded", "shapes", function(id)
            appdock:setLauncherLayout{ logo_shape = id }
            self:_repaint(instance, context)
        end)
    stepper(ctx, tr(appdock, "Abstand der Apps", "App spacing"), string.format("%d px", layout.app_spacing or 16), "shapes",
        function() appdock:setLauncherLayout{ app_spacing = (layout.app_spacing or 16) - 4 } self:_repaint(instance, context) end,
        function() appdock:setLauncherLayout{ app_spacing = (layout.app_spacing or 16) + 4 } self:_repaint(instance, context) end)
    if Skin then
        local skin = Skin.normalize(appdock.settings.skin)
        local kinds = { app = tr(appdock, "App-Plättchen", "App plates"), info = tr(appdock, "Info-Karten", "Info cards"), widget = tr(appdock, "Widget-Karten", "Widget cards") }
        for _, kind in ipairs(Skin.KINDS) do
            label(ctx, kinds[kind], "shapes")
            local options = { { id = "theme", label = tr(appdock, "Vom Theme", "From theme") } }
            for _, shape in ipairs(Skin.SHAPES) do options[#options + 1] = { id = shape.id, label = Skin.shapeTitle(shape.id) } end
            local entry = skin[kind] or {}
            local current = entry.mode == "shape" and entry.shape or (entry.mode == "image" and "image" or "theme")
            chips(ctx, options, current, "shapes", function(id)
                if id == "theme" then appdock:setSkin{ [kind] = { mode = "theme" } }
                else appdock:setSkin{ [kind] = { mode = "shape", shape = id } } end
                self:_repaint(instance, context)
            end)
        end
    end
end

function PAGES.effects(self, ctx, appdock, instance, context)
    local de = german(appdock)
    pageHeader(ctx, "effects", TITLES.effects[de and 1 or 2], tr(appdock, "Dekoration und Rahmen", "Decoration and outlines"))
    previewCard(ctx, appdock)
    if Skin then
        label(ctx, tr(appdock, "Karten-Effekte (Cyber)", "Card effects (Cyber)"), "effects")
        chips(ctx, { { id = "auto", label = "Auto" }, { id = "on", label = tr(appdock, "An", "On") }, { id = "off", label = tr(appdock, "Aus", "Off") } },
            Skin.normalize(appdock.settings.skin).effects or "auto", "effects", function(id)
                appdock:setSkin{ effects = id }
                self:_repaint(instance, context)
            end)
    end
    local beta = appdock.settings.beta or {}
    row(ctx, { cat = "effects", title = tr(appdock, "Schwarze Umrandungen", "Black outlines"), sub = tr(appdock, "Rahmen um alle Bedienelemente", "Frames around all controls"),
        kind = "switch", on = beta.black_borders == true, action = function()
            appdock:setBetaOption("black_borders", not (beta.black_borders == true))
            self:_repaint(instance, context)
        end })
    row(ctx, { cat = "effects", title = tr(appdock, "Karten-Stil zurücksetzen", "Reset card style"), kind = "chev", action = function()
        appdock:resetSkin()
        self:_repaint(instance, context)
    end })
end

function PAGES.wallpaper(self, ctx, appdock, instance, context)
    local de = german(appdock)
    local s = appdock.settings
    local wp = s.wallpaper
    pageHeader(ctx, "wallpaper", TITLES.wallpaper[de and 1 or 2], tr(appdock, "Bild, Deckkraft und automatischer Wechsel", "Picture, opacity and automatic change"))
    previewCard(ctx, appdock)
    row(ctx, { cat = "wallpaper", title = tr(appdock, "Hintergrundbild", "Background image"), kind = "switch", on = wp.enabled == true, action = function()
        appdock:setWallpaper(nil, not (wp.enabled == true))
        self:_repaint(instance, context)
    end })
    row(ctx, { cat = "wallpaper", title = tr(appdock, "Bild auswählen", "Choose picture"), sub = (wp.path and wp.path ~= "") and tostring(wp.path):match("[^/]+$") or nil, kind = "chev", action = function()
        local ok, Chooser = pcall(require, "appdock_filechooser")
        if not ok then return end
        Chooser.pick{
            title = tr(appdock, "Hintergrundbild", "Background image"), path = wp.path, extensions = Chooser.IMAGES,
            on_select = function(path)
                appdock:setWallpaper(path, true)
                wp.rotate = type(wp.rotate) == "table" and wp.rotate or {}
                wp.rotate.enabled = false
                appdock:_restartWallpaperRotation()
                context.requestRebuild("ui")
            end,
        }
    end })
    local opacity = Wallpaper.opacity(appdock)
    stepper(ctx, tr(appdock, "Deckkraft", "Opacity"), opacity .. " %", "wallpaper",
        function() wp.opacity = max(10, opacity - 10) save(appdock) self:_repaint(instance, context) end,
        function() wp.opacity = min(100, opacity + 10) save(appdock) self:_repaint(instance, context) end)
    label(ctx, tr(appdock, "Automatischer Wechsel", "Automatic change"), "wallpaper")
    wp.rotate = type(wp.rotate) == "table" and wp.rotate or {}
    local r = wp.rotate
    row(ctx, { cat = "wallpaper", title = tr(appdock, "Bilder im Intervall wechseln", "Change pictures on a timer"),
        sub = (r.folder and r.folder ~= "") and tostring(r.folder):match("[^/]+$") or tr(appdock, "Erst einen Ordner wählen", "Pick a folder first"),
        kind = "switch", on = r.enabled == true, action = function()
            if not r.enabled and (not r.folder or r.folder == "") then
                self:_chooseFolder(appdock, instance, context)
                return
            end
            r.enabled = not (r.enabled == true)
            save(appdock)
            appdock:_restartWallpaperRotation()
            self:_repaint(instance, context)
        end })
    row(ctx, { cat = "wallpaper", title = tr(appdock, "Bilderordner", "Picture folder"), kind = "chev", action = function()
        self:_chooseFolder(appdock, instance, context)
    end })
    local minutes = {
        { id = 5, label = "5 Min" }, { id = 15, label = "15 Min" }, { id = 30, label = "30 Min" }, { id = 60, label = "1 Std" },
        { id = 180, label = "3 Std" }, { id = 720, label = "12 Std" }, { id = 1440, label = tr(appdock, "1 Tag", "1 day") },
    }
    chips(ctx, minutes, tonumber(r.minutes) or 30, "wallpaper", function(id)
        r.minutes = id
        save(appdock)
        appdock:_restartWallpaperRotation()
        self:_repaint(instance, context)
    end)
    note(ctx, tr(appdock, "Der Wechsel läuft über die Uhrzeit: die Bilder im Ordner werden der Reihe nach gezeigt, der Homescreen aktualisiert sich selbst.",
        "The change follows the clock: pictures in the folder are shown in order and the homescreen refreshes itself."))
    row(ctx, { cat = "wallpaper", title = tr(appdock, "Im Nachtmodus Original behalten", "Keep original in night mode"), kind = "switch",
        on = (s.beta and s.beta.keep_wallpaper_original_in_night) == true, action = function()
            appdock:setBetaOption("keep_wallpaper_original_in_night", not ((s.beta and s.beta.keep_wallpaper_original_in_night) == true))
            self:_repaint(instance, context)
        end })
end

local SAMPLE_KINDS = { "settings", "file_manager", "web_browser", "gallery" }

local function drawSetCard(bb, x, y, w, h, set, name, sub, on, pal)
    local t = CATS.logos
    local r = sc(20)
    shadow(bb, x, y, w, h, r, pal.background, sc(4))
    rrect(bb, x, y, w, h, pal.surface, r)
    if on then
        gradient(bb, x, y, w, sc(6), sc(3), t.c1, t.c2)
        InkUI.ring(bb, x + w - sc(26), y + sc(32), sc(12), max(2, sc(3)), col(t.c2))
        check(bb, x + w - sc(36), y + sc(22), sc(20), col(t.c2))
    end
    drawText(bb, name, x + sc(16), y + sc(14), sc(16), pal.ink, true, w - sc(70))
    drawText(bb, sub, x + sc(16), y + sc(36), sc(11), pal.ink2, false, w - sc(70))
    local sz = min(sc(52), floor((w - sc(32) - 3 * sc(10)) / 4))
    for i, kind in ipairs(SAMPLE_KINDS) do
        local lx = x + sc(16) + (i - 1) * (sz + sc(10))
        local ly = y + h - sz - sc(14)
        rrect(bb, lx - sc(4), ly - sc(4), sz + sc(8), sz + sc(8), pal.variant, sc(14))
        if DAppLogo then
            local logo = DAppLogo:new{ kind = kind, size = sz, ink = pal.ink, force_set = set }
            pcall(function() logo:paintTo(bb, lx, ly) end)
            pcall(function() logo:free() end)
        end
    end
end

function PAGES.logos(self, ctx, appdock, instance, context)
    local de = german(appdock)
    pageHeader(ctx, "logos", TITLES.logos[de and 1 or 2], tr(appdock, "Wähle den Stil aller App-Logos", "Pick the style of all app logos"))
    local current = LogoSet.current()
    local defs = {
        { id = "standard", name = "Standard", sub = tr(appdock, "Die Logos von AppDock", "The AppDock logos") },
        { id = "cinnamon", name = "Cinnamon", sub = tr(appdock, "Bunt und glänzend, vorausgewählt", "Colorful and glossy, preselected") },
        { id = "letters", name = tr(appdock, "Buchstaben", "Letters"), sub = tr(appdock, "Ein Buchstabe pro App", "One letter per app") },
    }
    local pal = ctx.pal
    for _, def in ipairs(defs) do
        local x, w, h = ctx.m, ctx.W - 2 * ctx.m, sc(118)
        local y = ctx.y
        local on = def.id == current
        if shows(ctx, y, h) then drawSetCard(ctx.bb, x, y, w, h, def.id, def.name, def.sub, on, pal) end
        addHit(ctx, x, y, w, h, { paint = function(bb, px, py, pw, ph) drawSetCard(bb, px, py, pw, ph, def.id, def.name, def.sub, on, pal) end,
            action = function()
                cfg(appdock).logo_set = def.id
                save(appdock)
                self:_repaint(instance, context)
            end })
        ctx.y = y + h + ctx.gap
    end
    label(ctx, tr(appdock, "Vorschau", "Preview"), "logos")
    previewCard(ctx, appdock)
end

local function drawGlowCard(bb, x, y, w, h, mode, name, on, pal)
    local t = CATS.glow
    local r = sc(20)
    shadow(bb, x, y, w, h, r, pal.background, sc(4))
    rrect(bb, x, y, w, h, pal.surface, r)
    if on then gradient(bb, x, y, w, sc(6), sc(3), t.c1, t.c2) end
    local size = min(sc(54), floor(h * .5))
    local lx, ly = x + floor((w - size) / 2), y + sc(22)
    local saved = LogoSet.config().glow
    LogoSet.config().glow = mode
    if mode ~= "off" then pcall(LogoSet.paintGlow, bb, lx, ly, size, LogoSet.tint("settings"), Screen:isColorEnabled()) end
    LogoSet.config().glow = saved
    if DAppLogo then
        local logo = DAppLogo:new{ kind = "settings", size = size, ink = pal.ink, force_set = "cinnamon" }
        -- paint the logo without its own glow
        pcall(function() if logo._raster then logo._raster:paintTo(bb, lx, ly) end end)
        pcall(function() logo:free() end)
    end
    local tw = textSize(name, sc(13), true)
    drawText(bb, name, x + (w - tw) / 2, y + h - sc(28), sc(13), on and col(t.c2) or pal.ink, true, w - sc(8))
end

function PAGES.glow(self, ctx, appdock, instance, context)
    local de = german(appdock)
    pageHeader(ctx, "glow", TITLES.glow[de and 1 or 2], tr(appdock, "Ein Schein hinter den App-Logos", "A halo behind the app logos"))
    local current = LogoSet.glow()
    local defs = {
        { id = "off", name = tr(appdock, "Aus", "Off") }, { id = "soft", name = tr(appdock, "Sanft", "Soft") }, { id = "strong", name = tr(appdock, "Stark", "Strong") },
    }
    local gap3 = ctx.gap
    local w = floor((ctx.W - 2 * ctx.m - 2 * gap3) / 3)
    local h = sc(124)
    local y = ctx.y
    local pal = ctx.pal
    for i, def in ipairs(defs) do
        local x = ctx.m + (i - 1) * (w + gap3)
        local on = def.id == current
        if shows(ctx, y, h) then drawGlowCard(ctx.bb, x, y, w, h, def.id, def.name, on, pal) end
        addHit(ctx, x, y, w, h, { paint = function(bb, px, py, pw, ph) drawGlowCard(bb, px, py, pw, ph, def.id, def.name, on, pal) end,
            action = function()
                cfg(appdock).glow = def.id
                save(appdock)
                self:_repaint(instance, context)
            end })
    end
    ctx.y = y + h + ctx.gap + sc(6)
    previewCard(ctx, appdock)
    note(ctx, tr(appdock, "Der Schein nimmt die Farbe des jeweiligen Logos an. Auf Schwarzweiß-Displays wird er grau.",
        "The halo takes the color of each logo. On black-and-white screens it turns gray."))
end

function PAGES.anim(self, ctx, appdock, instance, context)
    local de = german(appdock)
    local s = appdock.settings
    pageHeader(ctx, "anim", TITLES.anim[de and 1 or 2], tr(appdock, "Tempo und Bewegung der Oberfläche", "Pace and motion of the interface"))
    row(ctx, { cat = "anim", title = tr(appdock, "Animationen", "Animations"), sub = tr(appdock, "Tintenfluss, Gleiten, Schalter", "Ink flow, sliding, switches"),
        kind = "switch", on = s.animations ~= false, action = function()
            s.animations = not (s.animations ~= false)
            save(appdock)
            self:_repaint(instance, context)
        end })
    label(ctx, tr(appdock, "Geschwindigkeit", "Speed"), "anim")
    chips(ctx, { { id = "slow", label = tr(appdock, "Langsam", "Slow") }, { id = "normal", label = "Normal" }, { id = "fast", label = tr(appdock, "Schnell", "Fast") } },
        cfg(appdock).anim_speed or "normal", "anim", function(id)
            cfg(appdock).anim_speed = id
            save(appdock)
            self:_repaint(instance, context)
            UIManager:scheduleIn(.2, function() self:_demo(instance, context) end)
        end)
    local slide = G_reader_settings and G_reader_settings:isTrue("appdock_dialog_slide") or false
    row(ctx, { cat = "anim", title = tr(appdock, "Einschwebende Dialoge", "Dialog slide-in"), kind = "switch", on = slide, action = function()
        G_reader_settings:saveSetting("appdock_dialog_slide", not slide)
        self:_repaint(instance, context)
    end })
    local fx = (s.effects and type(s.effects) == "table") and s.effects or {}
    row(ctx, { cat = "anim", title = tr(appdock, "Start-Animation für Apps", "App launch animation"), kind = "switch", on = fx.launch_anim ~= false, action = function()
        s.effects = type(s.effects) == "table" and s.effects or {}
        s.effects.launch_anim = not (s.effects.launch_anim ~= false)
        save(appdock)
        self:_repaint(instance, context)
    end })
    row(ctx, { cat = "anim", title = tr(appdock, "Welle bei Seitentasten", "Page-key ripple"), kind = "switch", on = fx.key_ripple ~= false, action = function()
        s.effects = type(s.effects) == "table" and s.effects or {}
        s.effects.key_ripple = not (s.effects.key_ripple ~= false)
        save(appdock)
        self:_repaint(instance, context)
    end })
    -- demo stage
    label(ctx, tr(appdock, "Ausprobieren", "Try it"), "anim")
    local x, w, h = ctx.m, ctx.W - 2 * ctx.m, sc(110)
    local y = ctx.y
    local pal = ctx.pal
    local function stage(bb, px, py, pw, ph, k)
        shadow(bb, px, py, pw, ph, sc(20), pal.background, sc(4))
        local t = CATS.anim
        gradient(bb, px, py, pw, ph, sc(20), t.c1, t.c2)
        local names = { CATS.effects.c1, CATS.themes.c1, CATS.logos.c1, CATS.wallpaper.c1, CATS.shapes.c1 }
        for i, c in ipairs(names) do
            local phase = (k or 0) * 2 * pi + i * .9
            local cx = px + pw * (.12 + (i - 1) * .19)
            local cy = py + ph / 2 + sin(phase) * ph * .28
            InkUI.disc(bb, cx, cy, sc(11) + sin(phase * .5) * sc(3), col(c))
            InkUI.ring(bb, cx, cy, sc(13), max(2, sc(2)), white())
        end
        if not k then drawText(bb, tr(appdock, "Tippen zum Abspielen", "Tap to play"), px + sc(16), py + ph - sc(24), sc(12), white(), true, pw - sc(32)) end
    end
    if shows(ctx, y, h) then stage(ctx.bb, x, y, w, h, nil) end
    addHit(ctx, x, y, w, h, { action = function() self:_demo(instance, context, { x = x, y = y, w = w, h = h, paint = stage }) end, soft = true })
    ctx.y = y + h + ctx.gap
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------
local Canvas = Widget:extend{ name = "InkMgrCanvas" }

function Canvas:init() self.dimen = Geom:new{ w = self.W, h = self.H } end
function Canvas:getSize() return self.dimen end

function Canvas:free()
    if self.canvas then pcall(function() self.canvas:free() end) self.canvas = nil end
end
function Canvas:onCloseWidget() self:free() end

function Canvas:render(bb)
    local mgr, st, W, H = self.mgr, self.st, self.W, self.H
    local appdock = self.appdock
    local ok_pal, pal = pcall(InkUI.palette, Theme, appdock)
    if not ok_pal then pal = { background = Blitbuffer.COLOR_WHITE, surface = Blitbuffer.COLOR_WHITE, variant = Blitbuffer.COLOR_LIGHT_GRAY,
        accent = Blitbuffer.COLOR_DARK_GRAY, ink = Blitbuffer.COLOR_BLACK, ink2 = Blitbuffer.COLOR_DARK_GRAY, outline = Blitbuffer.COLOR_GRAY } end
    st.pal = pal
    local page = PAGES[st.page] and st.page or "home"
    local ctx = { W = W, H = H, m = sc(14), gap = sc(12), pal = pal, hits = {}, appdock = appdock }
    -- measure
    ctx.y = sc(10)
    pcall(PAGES[page], mgr, ctx, appdock, self.instance, self.context)
    local total = ctx.y + sc(16)
    st.max_scroll = max(0, total - H)
    local scroll = clamp(st.scroll[page] or 0, 0, st.max_scroll)
    st.scroll[page] = scroll
    -- draw
    local ctx2 = { W = W, H = H, m = ctx.m, gap = ctx.gap, pal = pal, hits = {}, appdock = appdock, bb = bb }
    fill(bb, 0, 0, W, H, pal.background)
    ctx2.y = sc(10) - scroll
    local ok, err = pcall(PAGES[page], mgr, ctx2, appdock, self.instance, self.context)
    if not ok then logger.warn("AppDock InkUI Manager: page failed: " .. tostring(err)) end
    st.hits = ctx2.hits
    -- scroll hint: a slim colored thumb
    if st.max_scroll > 0 then
        local t = CATS[page == "home" and "themes" or page] or CATS.themes
        local th = max(sc(30), floor(H * H / total))
        local ty = floor((H - th) * scroll / st.max_scroll)
        rrect(bb, W - sc(5), ty, sc(3), th, col(lerpRGB(t.c1, t.c2, .5)), sc(2))
    end
end

function Canvas:paintTo(bb, x, y)
    local st = self.st
    st.ox, st.oy = x, y
    self.dimen.x, self.dimen.y = x, y
    if not self.canvas or self.dirty then
        if not self.canvas then
            local ok, buffer = pcall(Blitbuffer.new, self.W, self.H, bb:getType())
            if not ok or not buffer then
                -- no off-screen buffer: draw straight (no scrolling clip)
                self:render(bb)
                return
            end
            self.canvas = buffer
        end
        self:render(self.canvas)
        self.dirty = false
    end
    bb:blitFrom(self.canvas, x, y, 0, 0, self.W, self.H)
end

---------------------------------------------------------------------------
-- Interaction
---------------------------------------------------------------------------
local LAST_TAP

function Mgr:_refresh(context)
    local d = context.dimen
    context.requestRefresh("ui", Geom:new{ x = d.x or 0, y = d.y or 0, w = d.w, h = d.h })
end

--- Re-renders the page after a setting changed (no host rebuild).
function Mgr:_repaint(instance, context)
    local st = self:_state(instance)
    if st.widget then st.widget.dirty = true end
    self:_refresh(context)
end

function Mgr:_chooseFolder(appdock, instance, context)
    local ok, Chooser = pcall(require, "appdock_filechooser")
    if not ok then return end
    local wp = appdock.settings.wallpaper
    wp.rotate = type(wp.rotate) == "table" and wp.rotate or {}
    Chooser.pick{
        title = tr(appdock, "Ordner mit Hintergrundbildern", "Folder with background pictures"), mode = "folder", path = wp.rotate.folder,
        on_select = function(path)
            wp.rotate.folder = path
            wp.rotate.enabled = #Wallpaper.listFolder(path) > 0
            if wp.rotate.enabled then wp.enabled = true end
            save(appdock)
            appdock:_restartWallpaperRotation()
            context.requestRebuild("ui")
        end,
    }
end

--- Page change with an animation (ink flood / slide), like the Gallery.
function Mgr:_go(instance, context, kind, apply)
    local appdock = appdockOf(context)
    if not InkUI.canTransition(appdock, context) then
        apply()
        context.requestRebuild("ui")
        return
    end
    local d = context.dimen
    local area = { x = d.x or 0, y = d.y or 0, w = d.w, h = d.h }
    local common = {
        appdock = appdock, mid = apply, pane_x = area.x, pane_y = area.y,
        build_new = function() return self:buildPane(instance, context) end,
        done = function() InkUI.quietRebuild(context, instance) end,
        instant = function() context.requestRebuild("ui") end,
    }
    if kind == "open" then
        common.origin = LAST_TAP or { x = area.x + area.w / 2, y = area.y + area.h / 2 }
        common.pal = InkUI.palette(Theme, appdock)
        common.direction = "down"
        InkUI.flood(common)
    else
        common.rect = area
        common.direction = "right"
        InkUI.push(common)
    end
    LAST_TAP = nil
end

function Mgr:openPage(instance, context, page)
    local st = self:_state(instance)
    self:_go(instance, context, "open", function() st.page = page; st.scroll[page] = 0 end)
end

function Mgr:goHome(instance, context)
    local st = self:_state(instance)
    self:_go(instance, context, "back", function() st.page = "home" end)
end

--- A tapped card swells a little (dithered, small region), then `done` runs.
function Mgr:_pulse(context, st, hit, done)
    local appdock = appdockOf(context)
    if not hit.paint or not InkUI.enabled(appdock) then return done() end
    local d = context.dimen
    local ox, oy = (d.x or 0), (d.y or 0)
    local grow = max(sc(8), floor(hit.w * .05))
    local region = { x = ox + hit.x - grow, y = oy + hit.y - grow, w = hit.w + 2 * grow, h = hit.h + 2 * grow }
    local bg = st.pal and st.pal.background or Blitbuffer.COLOR_WHITE
    InkUI.animate{
        appdock = appdock, region = region, frames = 4, interval = .02,
        ease = function(t) return t end,
        paint = function(bb, k, r)
            fill(bb, r.x, r.y, r.w, r.h, bg)
            local s = sin(k * pi) * .06
            local dx, dy = hit.w * s / 2, hit.h * s / 2
            hit.paint(bb, floor(ox + hit.x - dx), floor(oy + hit.y - dy), floor(hit.w * (1 + s)), floor(hit.h * (1 + s)))
        end,
        done = done,
    }
end

--- Slides a switch and then applies the change.
function Mgr:_slideSwitch(context, st, hit, done)
    local appdock = appdockOf(context)
    if not hit.draw_switch or not InkUI.enabled(appdock) then return done() end
    local d = context.dimen
    local ox, oy = d.x or 0, d.y or 0
    local from, to = hit.on and 1 or 0, hit.on and 0 or 1
    InkUI.animate{
        appdock = appdock, region = { x = ox + hit.x, y = oy + hit.y, w = hit.w, h = hit.h }, frames = 5, interval = .02,
        paint = function(bb, k)
            local saved_x, saved_y = hit.x, hit.y
            -- draw the row at the window position
            local pos = from + (to - from) * k
            local widget_draw = hit.draw_switch
            local mt = bb
            -- the row painter uses pane coordinates; shift by painting into the window origin
            hit.paint(bb, ox + hit.x, oy + hit.y, hit.w, hit.h)
            local sw = sc(46)
            local sh = sc(26)
            local sx, sy = ox + hit.x + hit.w - sc(14) - sw, oy + hit.y + (hit.h - sh) / 2
            drawSwitch(bb, sx, sy, sw, sh, pos, CATS[st.page == "home" and "themes" or st.page] and lerpRGB(CATS[st.page].c1, CATS[st.page].c2, .5) or CATS.themes.c1, (st.pal or {}).variant or Blitbuffer.COLOR_LIGHT_GRAY)
        end,
        done = done,
    }
end

function Mgr:_demo(instance, context, stage)
    local appdock = appdockOf(context)
    local st = self:_state(instance)
    if not InkUI.enabled(appdock) then return end
    local d = context.dimen
    local rect = stage
    if not rect then return end
    InkUI.animate{
        appdock = appdock, region = { x = (d.x or 0) + rect.x, y = (d.y or 0) + rect.y, w = rect.w, h = rect.h }, frames = 14, interval = .03,
        ease = function(t) return t end,
        paint = function(bb, k) rect.paint(bb, (d.x or 0) + rect.x, (d.y or 0) + rect.y, rect.w, rect.h, k) end,
        done = function() self:_repaint(instance, context) end,
    }
end

function Mgr:_dispatch(instance, context, hit)
    local st = self:_state(instance)
    local action = hit.action
    if action == "back" then return self:goHome(instance, context) end
    if type(action) == "string" and action:sub(1, 5) == "open:" then
        local key = action:sub(6)
        return self:_pulse(context, st, hit, function() self:openPage(instance, context, key) end)
    end
    if type(action) ~= "function" then return end
    local function run() local ok, err = pcall(action) if not ok then logger.warn("AppDock InkUI Manager: action failed: " .. tostring(err)) end end
    if hit.switch then
        return self:_slideSwitch(context, st, hit, run)
    elseif hit.paint and not hit.soft then
        return self:_pulse(context, st, hit, run)
    end
    run()
end

function Mgr:_onTap(instance, context, ges)
    local st = self:_state(instance)
    local pos = ges and ges.pos
    if not pos or not st.ox then return false end
    local lx, ly = pos.x - st.ox, pos.y - st.oy
    LAST_TAP = { x = pos.x, y = pos.y }
    for index = #st.hits, 1, -1 do
        local hit = st.hits[index]
        if lx >= hit.x and lx < hit.x + hit.w and ly >= hit.y and ly < hit.y + hit.h then
            self:_dispatch(instance, context, hit)
            return true
        end
    end
    return false
end

function Mgr:_onSwipe(instance, context, ges)
    local st = self:_state(instance)
    local dir = ges and ges.direction
    local page = st.page
    local d = context.dimen
    if dir == "north" or dir == "south" then
        if (st.max_scroll or 0) <= 0 then return false end
        local step = floor(d.h * .7)
        local current = st.scroll[page] or 0
        st.scroll[page] = clamp(current + (dir == "north" and step or -step), 0, st.max_scroll)
        self:_repaint(instance, context)
        return true
    elseif dir == "east" and page ~= "home" then
        self:goHome(instance, context)
        return true
    end
    return false
end

---------------------------------------------------------------------------
-- DApp interface
---------------------------------------------------------------------------
function Mgr:buildPane(instance, context)
    local st = self:_state(instance)
    local appdock = appdockOf(context)
    LogoSet.bind(appdock)
    local d = context.dimen
    local W, H = d.w, d.h
    local pane = InputContainer:new{ dimen = Geom:new{ w = W, h = H } }
    local canvas = Canvas:new{ mgr = self, st = st, appdock = appdock, instance = instance, context = context, W = W, H = H }
    st.widget = canvas
    pane[1] = canvas
    pane.ges_events = {
        TapInkMgr = { GestureRange:new{ ges = "tap", range = function() return pane.dimen end } },
        SwipeInkMgr = { GestureRange:new{ ges = "swipe", range = function() return pane.dimen end } },
    }
    pane.onTapInkMgr = function(_, _, ges) return self:_onTap(instance, context, ges) end
    pane.onSwipeInkMgr = function(_, _, ges) return self:_onSwipe(instance, context, ges) end
    return pane
end

function Mgr:onBack(instance)
    local st = instance and instance.inkmgr
    if st and st.page ~= "home" and self._context then
        self:goHome(instance, self._context)
        return true
    end
    return false
end

function Mgr:onClose(instance)
    if instance then instance.inkmgr = nil end
end

-- The host passes the context to buildPane only; remember it for onBack.
local build_pane = Mgr.buildPane
function Mgr:buildPane(instance, context)
    self._context = context
    return build_pane(self, instance, context)
end

return Mgr
