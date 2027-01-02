--[[--
InkUI open-apps screen: the open apps stand side by side as 3D cards (cover
flow) on a flat theme color. The whole frame is composed off screen and
dithered to the eight fast E-Ink colors, so dragging and flying cards away can
use the fast waveform.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local DAppLogo = require("appdock_logo")
local Dither = require("appdock_dither")
local Glass = require("appdock_glass")
local Theme = require("appdock_theme")
local ffi = require("ffi")
local ui_time = require("ui/time")
local _ = require("gettext")

local Screen = Device.screen
local floor, max, min, abs, sqrt = math.floor, math.max, math.min, math.abs, math.sqrt
local function scale(n) return Screen:scaleBySize(n) end
local function clamp(n, lo, hi) return max(lo, min(hi, n)) end

local function rgbOf(hex, fallback)
    local r, g, b = tostring(hex or ""):match("^#?(%x%x)(%x%x)(%x%x)$")
    if not r then return fallback end
    return { tonumber(r, 16), tonumber(g, 16), tonumber(b, 16) }
end
local function mix(a, b, wa)
    return { floor(a[1] * wa + b[1] * (1 - wa)), floor(a[2] * wa + b[2] * (1 - wa)), floor(a[3] * wa + b[3] * (1 - wa)) }
end
local function colorOf(rgb)
    return Glass.solid(Glass.rgba(rgb[1], rgb[2], rgb[3], 255,
        Blitbuffer.Color8(floor(.299 * rgb[1] + .587 * rgb[2] + .114 * rgb[3]))))
end

local function colors(appdock)
    local ok, hex = pcall(Theme.getHexRoles, appdock)
    hex = ok and hex or {}
    local black = { 0, 0, 0 }
    local c = {}
    c.bg = rgbOf(hex.primary, { 103, 80, 164 })
    c.on_bg = rgbOf(hex.on_primary, { 255, 255, 255 })
    c.card = rgbOf(hex.surface or hex.background, { 255, 255, 255 })
    c.ink = rgbOf(hex.on_surface, { 0, 0, 0 })
    c.side = mix(c.card, black, .5)
    c.shadow = mix(c.bg, black, .45)
    return c
end

local function text(str, size, rgb, max_width)
    return TextWidget:new{ text = str, face = Font:getFace("cfont", size), fgcolor = colorOf(rgb),
        bold = true, padding = 0, max_width = max_width }
end
local function paintFree(widget, bb, x, y)
    widget:paintTo(bb, x, y)
    if widget.free then widget:free() end
end
local function shape(bb, x, y, w, h, r, rgb)
    Glass.drawShape(bb, x, y, w, h, r, Glass.rgba(rgb[1], rgb[2], rgb[3], 255,
        Blitbuffer.Color8(floor(.299 * rgb[1] + .587 * rgb[2] + .114 * rgb[3]))))
end

local BYTES = {}
BYTES[Blitbuffer.TYPE_BB8] = 1
BYTES[Blitbuffer.TYPE_BBRGB16] = 2
BYTES[Blitbuffer.TYPE_BBRGB24] = 3
BYTES[Blitbuffer.TYPE_BBRGB32] = 4

local CTYPE = { [1] = "uint8_t*", [2] = "uint16_t*", [4] = "uint32_t*" }

-- Perspective copy of `face` into `dst` (both unrotated): the card is `w` wide,
-- its left edge `hl` and right edge `hr` high, centered on (cx, cy). One pass
-- also draws the card's thickness (`side`) and shadow below and beside it;
-- those two are screen sized, already dithered color planes.
local function warp(dst, face, cx, cy, w, hl, hr, radius, side, shadow, depth, dir)
    local bytes = BYTES[dst:getType()]
    local width = floor(w)
    if not bytes or width < 2 then return end
    local x0 = floor(cx - w / 2)
    local fw, fh, dw, dh = face.w, face.h, dst.w, dst.h
    -- RGB24 is copied byte by byte, everything else as one value per pixel
    local ctype = CTYPE[bytes] or "uint8_t*"
    local unit = bytes == 3 and 1 or bytes
    local n = bytes == 3 and 3 or 1
    local src, out = ffi.cast(ctype, face.data), ffi.cast(ctype, dst.data)
    -- stride is an FFI integer (cdata); math.floor only accepts Lua numbers
    local sstride, dstride = floor(tonumber(face.stride) / unit), floor(tonumber(dst.stride) / unit)
    local side_p = side and ffi.cast(ctype, side.data)
    local shade_p = shadow and ffi.cast(ctype, shadow.data)
    local function plane(p, px, y1, y2)
        for y = max(0, y1), min(dh, y2) - 1 do
            local o = y * dstride + px * n
            out[o] = p[o]
            if n == 3 then out[o + 1], out[o + 2] = p[o + 1], p[o + 2] end
        end
    end
    -- horizontal part of the thickness, on one side of the card
    if side_p then
        local h = dir > 0 and hr or hl
        local from = dir > 0 and x0 + width or x0 - depth
        local top = floor(cy - h / 2)
        for px = max(0, from), min(dw, from + depth) - 1 do
            plane(side_p, px, top + radius, floor(top + h) + depth - radius)
        end
    end
    for col = max(0, -x0), min(width, dw - x0) - 1 do
        local u = (col + .5) / width
        local h = hl + (hr - hl) * u
        local edge = min(col + .5, width - col - .5)
        local inset = 0
        if edge < radius then inset = radius - sqrt(max(0, radius * radius - (radius - edge) ^ 2)) end
        local top = cy - h / 2
        local y1, y2 = max(0, floor(top + inset + .5)), min(dh, floor(top + h - inset + .5))
        -- perspective correct source column
        local su = u * hr / ((1 - u) * hl + u * hr)
        local sx = clamp(floor(su * fw), 0, fw - 1) * n
        local px = x0 + col
        local dv = fh / h
        local v = max(0, (y1 + .5 - top) * dv)
        local o = y1 * dstride + px * n
        for _ = y1, y2 - 1 do
            local row = floor(v)
            if row >= fh then row = fh - 1 end
            local from = row * sstride + sx
            out[o] = src[from]
            if n == 3 then out[o + 1], out[o + 2] = src[from + 1], src[from + 2] end
            o = o + dstride
            v = v + dv
        end
        if side_p then
            plane(side_p, px, y2, y2 + depth)
            plane(shade_p, px, y2 + depth, y2 + depth * 2)
        end
    end
end

local M = { warp = warp }

function M.attach(Recents, metrics)
    function Recents:init()
        self.dimen = Screen:getSize()
        self:_bindKeys()
        local range = self.dimen
        self.ges_events = {}
        for name, ges in pairs({ TapRecents = "tap", HoldRecents = "hold", SwipeRecents = "swipe",
                PanRecents = "pan", PanReleaseRecents = "pan_release" }) do
            self.ges_events[name] = { GestureRange:new{ ges = ges, range = range } }
        end
        self:build()
    end

    function Recents:_animated()
        local s = self.manager.appdock.settings or {}
        return s.animations ~= false and s.power_saving ~= true
    end

    function Recents:_free()
        for _, key in ipairs({ "_frame", "_static", "_side", "_shadow" }) do
            if self[key] then self[key]:free(); self[key] = nil end
        end
        for _, list in ipairs({ self._faces or {}, self._dithered or {} }) do
            for _, face in pairs(list) do face:free() end
        end
        self._faces, self._dithered = {}, {}
    end

    -- Pre-dithered copy of a card face, used while the cards move.
    function Recents:_motionFace(app)
        local copy = self._dithered[app.id]
        if copy then return copy end
        local face = self:_face(app)
        copy = self:_buffer(face.w, face.h)
        copy:blitFrom(face, 0, 0, 0, 0, face.w, face.h)
        Dither.apply(copy)
        self._dithered[app.id] = copy
        return copy
    end

    -- The rows that change while cards move sideways.
    function Recents:_band()
        local top = max(0, self.m.area_top - scale(6))
        return Geom:new{ x = 0, y = top, w = self.dimen.w,
            h = min(self.dimen.h, self.m.area_bottom + scale(36)) - top }
    end

    function Recents:_buffer(w, h, rgb)
        local bb = Blitbuffer.new(w, h, Screen.bb:getType())
        if rgb then shape(bb, 0, 0, w, h, 0, rgb) end
        return bb
    end

    function Recents:_face(app)
        local face = self._faces[app.id]
        if face then return face end
        local m, c = self.m, self.c
        face = self:_buffer(m.card_w, m.card_h, c.card)
        local icon = m.header_h - scale(14)
        shape(face, m.pad + scale(4), scale(7), icon, icon, floor(icon * .3), c.bg)
        local logo = floor(icon * .65)
        paintFree(DAppLogo:new{ kind = app.logo or "settings", size = logo, ink = colorOf(c.on_bg) }, face,
            m.pad + scale(4) + floor((icon - logo) / 2), scale(7) + floor((icon - logo) / 2))
        local tx = m.pad + icon + scale(16)
        local title = text(app.title or "", scale(18), c.ink, max(scale(20), m.card_w - tx - m.header_h))
        paintFree(title, face, tx, floor((m.header_h - title:getSize().h) / 2))
        local close = text("×", scale(26), c.ink)
        local size = close:getSize()
        paintFree(close, face, m.card_w - floor(m.header_h / 2) - floor(size.w / 2), floor((m.header_h - size.h) / 2))
        local y = m.header_h + m.gap
        local entry = self.manager.recent_thumbs and self.manager.recent_thumbs[app.id]
        if entry and entry.w == m.thumb_w and entry.h == m.thumb_h then
            face:blitFrom(entry.bb, m.pad, y + m.pad, 0, 0, m.thumb_w, m.thumb_h)
        else
            local big = floor(min(m.card_w, m.body_h) * .34)
            local bx, by = floor((m.card_w - big) / 2), y + floor((m.body_h - big) / 2)
            shape(face, bx, by, big, big, floor(big * .3), c.bg)
            local inner = floor(big * .6)
            paintFree(DAppLogo:new{ kind = app.logo or "settings", size = inner, ink = colorOf(c.on_bg) }, face,
                bx + floor((big - inner) / 2), by + floor((big - inner) / 2))
        end
        self._faces[app.id] = face
        return face
    end

    function Recents:build()
        self:_free()
        self._anim = nil
        self.dimen = Screen:getSize()
        self.m, self.c = metrics(self.dimen.w, self.dimen.h), colors(self.manager.appdock)
        self.apps = self.manager:getOpenApps()
        if #self.apps == 0 then
            self.focus = nil
        else
            if not self.focus then
                self.focus = #self.apps
                for index, app in ipairs(self.apps) do
                    if app.id == self.manager.active_id then self.focus = index end
                end
            end
            self.focus = clamp(self.focus, 1, #self.apps)
        end
        self.pos, self.lift = self.focus or 1, 0
        self.dock = self:_dockApps()
        self._was_lifted = false
        UIManager:scheduleIn(.4, function()
            if self._closed or not self.focus then return end
            for i = max(1, self.focus - 2), min(#self.apps, self.focus + 2) do self:_motionFace(self.apps[i]) end
        end)
        self.layout = { android_recents = true, ink_recents = true, card_count = #self.apps,
            focus = self.focus, dock_count = #self.dock }
    end

    -- Geometry of card i for the current (fractional) position.
    function Recents:_card(i)
        local m = self.m
        local d = i - self.pos
        local a, far = min(1, abs(d)), max(0, abs(d) - 1)
        local sign = d < 0 and -1 or 1
        local s = 1 - .18 * a - .05 * min(2, far)
        local w = m.card_w * s * (1 - .38 * a)
        local h = m.card_h * s
        local cx = self.dimen.w / 2 + sign * (a * m.card_w * .76 + far * m.card_w * .30)
        local cy = (m.area_top + m.area_bottom) / 2
        if i == self.focus then cy = cy - (self.lift or 0) end
        -- the outer edge of a side card is the near (taller) one
        local tilt = .10 * a * sign
        return cx, cy, w, h * (1 - tilt), h * (1 + tilt), sign
    end

    -- Background, button and dock never move: drawn and dithered once.
    function Recents:_buildStatic()
        local W, H, c, m = self.dimen.w, self.dimen.h, self.c, self.m
        local bb = self:_buffer(W, H, c.bg)
        self.pill, self.dock_hits = nil, {}
        local function plate(x, y, w, h, r)
            shape(bb, x + scale(4), y + scale(6), w, h, r, c.shadow)
            shape(bb, x, y, w, h, r, c.card)
        end
        local label = text(_("Close all apps"), scale(17), c.ink)
        local size = label:getSize()
        local pw = size.w + scale(40)
        local px = W - m.margin - pw
        plate(px, m.pill_y, pw, m.pill_h, floor(m.pill_h / 2))
        paintFree(label, bb, px + scale(20), m.pill_y + floor((m.pill_h - size.h) / 2))
        self.pill = Geom:new{ x = px, y = m.pill_y, w = pw, h = m.pill_h }

        if #self.dock > 0 then
            local tile, gap = scale(64), scale(18)
            local dw = #self.dock * tile + (#self.dock + 1) * gap
            local x, y = floor((W - dw) / 2), H - m.dock_bottom - m.dock_h
            plate(x, y, dw, m.dock_h, scale(32))
            self.dock_rect = Geom:new{ x = x, y = y, w = dw, h = m.dock_h }
            for index, app in ipairs(self.dock) do
                local tx = x + gap + (index - 1) * (tile + gap)
                local ty = y + floor((m.dock_h - tile) / 2)
                shape(bb, tx, ty, tile, tile, scale(20), c.bg)
                local logo = floor(tile * .58)
                paintFree(DAppLogo:new{ kind = app.logo or "appdock", size = logo, ink = colorOf(c.on_bg) }, bb,
                    tx + floor((tile - logo) / 2), ty + floor((tile - logo) / 2))
                self.dock_hits[index] = Geom:new{ x = tx, y = ty, w = tile, h = tile }
            end
        else
            self.dock_rect = nil
        end
        shape(bb, floor((W - scale(240)) / 2), H - scale(22), scale(240), scale(5), scale(2), c.on_bg)
        Dither.apply(bb)
        self._static = bb
    end

    function Recents:_compose()
        local W, H, c, m = self.dimen.w, self.dimen.h, self.c, self.m
        if not self._static then
            self:_buildStatic()
            self._side, self._shadow = self:_buffer(W, H, c.side), self:_buffer(W, H, c.shadow)
            Dither.apply(self._side)
            Dither.apply(self._shadow)
        end
        if not self._frame then self._frame = self:_buffer(W, H) end
        local bb = self._frame
        local moving = self._anim ~= nil or self._drag ~= nil
        local band = self:_band()
        -- only a card thrown upwards leaves the band
        local full = not moving or (self.lift or 0) > 0 or self._was_lifted
        self._was_lifted = (self.lift or 0) > 0
        if full then
            bb:blitFrom(self._static, 0, 0, 0, 0, W, H)
        else
            bb:blitFrom(self._static, 0, band.y, 0, band.y, W, band.h)
        end
        local order = {}
        for i = 1, #self.apps do
            if abs(i - self.pos) < 2.2 then order[#order + 1] = i end
        end
        table.sort(order, function(a, b) return abs(a - self.pos) > abs(b - self.pos) end)
        self.quads = {}
        local depth, radius = scale(11), scale(22)
        for _, i in ipairs(order) do
            local cx, cy, w, hl, hr, sign = self:_card(i)
            local dir = abs(i - self.pos) < .05 and 1 or -sign
            local face = moving and self:_motionFace(self.apps[i]) or self:_face(self.apps[i])
            warp(bb, face, cx, cy, w, hl, hr, radius, self._side, self._shadow, depth, dir)
            local h = max(hl, hr)
            table.insert(self.quads, 1, { i = i, x = cx - w / 2, y = cy - h / 2, w = w, h = h })
        end
        if #self.apps == 0 then
            local empty = text(_("No apps are open."), scale(20), c.on_bg)
            paintFree(empty, bb, floor((W - empty:getSize().w) / 2), floor((m.area_top + m.area_bottom) / 2))
        elseif #self.apps > 1 then
            local dot, gap = scale(9), scale(11)
            local current = floor(self.pos + .5)
            local x = floor((W - #self.apps * (dot + gap) - dot) / 2)
            for i = 1, #self.apps do
                local dw = i == current and dot * 3 or dot
                shape(bb, x, m.area_bottom + scale(22), dw, dot, floor(dot / 2), c.on_bg)
                x = x + dw + gap
            end
        end
        -- still frames get the clean dither, moving ones are already dithered
        if not moving then Dither.apply(bb, band) end
    end

    function Recents:paintTo(bb, x, y)
        self._painted = true
        self:_compose()
        bb:blitFrom(self._frame, x, y, 0, 0, self.dimen.w, self.dimen.h)
    end

    function Recents:_redraw(mode)
        local region
        if not mode and (self.lift or 0) <= 0 and not self._was_lifted then region = self:_band() end
        UIManager:setDirty(self, mode or "fast", region)
    end

    -- Time based tween of one field ("pos" or "lift"); slow frames are skipped.
    function Recents:_tween(field, to, done)
        local from = self[field]
        local token = {}
        self._anim = token
        local function finish()
            self._anim = nil
            self[field] = to
            if done then done() else self:_redraw("ui") end
        end
        if not self:_animated() then return finish() end
        local start = ui_time.now()
        local function step()
            if self._anim ~= token then return end
            local p = ui_time.to_s(ui_time.since(start)) / .22
            if p >= 1 then return finish() end
            self[field] = from + (to - from) * (1 - (1 - p) * (1 - p))
            self:_redraw()
            UIManager:forceRePaint()
            UIManager:scheduleIn(.02, step)
        end
        step()
    end

    function Recents:_goTo(index)
        self.focus = clamp(index, 1, max(1, #self.apps))
        self.layout.focus = self.focus
        self:_tween("pos", self.focus)
    end

    function Recents:_dismiss()
        local app = self.apps[self.focus or 0]
        if not app or self._closing then return end
        self._closing = true
        self:_tween("lift", self.m.area_bottom + scale(40), function()
            self.manager:closeDApp(app.id)
            local removed = self.focus
            self:build()
            self._closing = false
            if #self.apps == 0 then return self:_redraw("ui") end
            -- the neighbours move together to fill the gap
            if removed <= #self.apps then self.pos = removed + 1 else self.pos = removed - 1 end
            self.focus = clamp(removed, 1, #self.apps)
            self:_tween("pos", self.focus)
        end)
    end

    function Recents:_open(app)
        UIManager:close(self)
        UIManager:nextTick(function() self.manager:activate(app.id) end)
    end

    function Recents:_quadAt(pos)
        for _, q in ipairs(self.quads or {}) do
            if pos.x >= q.x and pos.x <= q.x + q.w and pos.y >= q.y and pos.y <= q.y + q.h then return q end
        end
    end

    function Recents:onTapRecents(_, ges)
        local pos = ges and ges.pos
        if not pos or self._closing then return true end
        if self.pill and pos:intersectWith(self.pill) then self:_closeAll(); return true end
        for index, rect in ipairs(self.dock_hits or {}) do
            if pos:intersectWith(rect) then self.manager.appdock:launchApp(self.dock[index], self); return true end
        end
        if self.dock_rect and pos:intersectWith(self.dock_rect) then return true end
        local q = self:_quadAt(pos)
        if not q then return self:onClose() end
        if q.i ~= self.focus then self:_goTo(q.i)
        elseif pos.x > q.x + q.w - self.m.header_h and pos.y < q.y + self.m.header_h then self:_dismiss()
        else self:_open(self.apps[q.i]) end
        return true
    end

    function Recents:onHoldRecents(_, ges)
        local q = ges and ges.pos and self:_quadAt(ges.pos)
        if q then self.manager:showDAppActions(self.apps[q.i].id, self) end
        return true
    end

    -- The card follows the finger: sideways browses, upwards throws it out.
    function Recents:onPanRecents(_, ges)
        if self._closing or #self.apps == 0 or not ges or not ges.relative then return false end
        local dx, dy = ges.relative.x, ges.relative.y
        if not self._drag then
            local start = ges.start_pos or ges.pos
            if start and start.y > self.dimen.h - scale(76) then return false end
            self._anim = nil
            self.pos, self.lift = self.focus, 0
            self._drag = abs(dx) >= abs(dy) and "x" or "y"
        end
        local now = ui_time.now()
        if self._drag == "x" then
            self.pos = clamp(self.focus - dx / (self.m.card_w * .76), .7, #self.apps + .3)
        else
            self.lift = max(0, -dy)
        end
        if not self._last or ui_time.to_s(now - self._last) >= .07 then
            self._last = now
            self:_redraw()
        end
        return true
    end

    function Recents:onPanReleaseRecents()
        local drag = self._drag
        if not drag then return false end
        self._drag = nil
        if drag == "y" then
            if self.lift > self.m.card_h * .25 then self:_dismiss() else self:_tween("lift", 0) end
        else
            local moved = self.pos - self.focus
            local steps = abs(moved) < .2 and 0 or max(1, floor(abs(moved) + .5))
            self:_goTo(self.focus + (moved < 0 and -steps or steps))
        end
        return true
    end

    function Recents:onSwipeRecents(_, ges)
        local direction = ges and ges.direction
        local start = ges and ges.pos
        local drag = self._drag
        self._drag = nil
        if direction == "north" and start and start.y > self.dimen.h - scale(76) then
            return self:onRevealRecentApps()
        end
        if self._closing or #self.apps == 0 then return false end
        if direction == "west" then self:_goTo(self.focus + 1)
        elseif direction == "east" then self:_goTo(self.focus - 1)
        elseif direction == "north" then self:_dismiss()
        elseif drag then self:_goTo(self.focus); self:_tween("lift", 0)
        else return false end
        return true
    end

    function Recents:onCloseWidget()
        self._anim = nil
        self._closed = true
        self:_free()
    end
end

return M
