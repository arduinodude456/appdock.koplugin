--[[-- Pen menu: a pencil drop appears on the right while the stylus hovers (or after a
swipe in from the right edge). Screenshot, scribble and partial screenshot. ]]
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local Widget = require("ui/widget/widget")
local UIManager = require("ui/uimanager")

local Screen = Device.screen
local floor, max, min = math.floor, math.max, math.min
local function S(v) return Screen:scaleBySize(v) end
local BLACK, WHITE = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE
local function tx(de, en)
    local l = G_reader_settings and G_reader_settings:readSetting("language")
    return type(l) == "string" and l:sub(1, 2) == "de" and de or en
end

local function label(bb, str, x, y, w, h, size, ink)
    local t = TextWidget:new{ text = str, face = Font:getFace("smallinfofont", size), fgcolor = ink, max_width = w, padding = 0 }
    t:paintTo(bb, x + floor((w - t:getSize().w) / 2), y + floor((h - t:getSize().h) / 2))
    t:free()
end
local function disc(bb, cx, cy, r, c)
    for dy = -r, r do
        local w = floor(math.sqrt(r * r - dy * dy))
        bb:paintRect(cx - w, cy + dy, 2 * w + 1, 1, c)
    end
end
local function box(bb, x, y, w, h, fill)
    bb:paintRect(x, y, w, h, BLACK)
    bb:paintRect(x + S(2), y + S(2), w - S(4), h - S(4), fill or WHITE)
end
local function hit(z, p) return p.x >= z.x and p.x < z.x + z.w and p.y >= z.y and p.y < z.y + z.h end

---------------------------------------------------------------- editor ----
local Editor = InputContainer:extend{ image = nil, tool = "pen", covers_fullscreen = true }

function Editor:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.zoom, self.vx, self.vy, self.undo, self.red, self.buttons = 1, 0, 0, {}, false, {}
    self.ges_events = {}
    for _, g in ipairs({ "touch", "pan", "pan_release", "tap", "swipe", "hold", "hold_pan", "hold_release" }) do
        self.ges_events["E_" .. g] = { GestureRange:new{ ges = g, range = self.dimen } }
        self["onE_" .. g] = function(editor, _, ges) return editor:gesture(g, ges) end
    end
    if Device:hasKeys() then self.key_events = { Close = { { Device.input.group.Back } } } end
end

-- where the visible part of the image sits on screen
function Editor:view()
    local iw, ih, bar = self.image:getWidth(), self.image:getHeight(), S(56)
    local aw, ah = self.dimen.w, self.dimen.h - (self.overlay and 0 or bar)
    local fit = min(aw / iw, ah / ih, 1) * self.zoom
    local sw, sh = min(iw, floor(aw / fit)), min(ih, floor(ah / fit))
    self.vx, self.vy = max(0, min(self.vx, iw - sw)), max(0, min(self.vy, ih - sh))
    local dw, dh = floor(sw * fit), floor(sh * fit)
    return floor((aw - dw) / 2), floor((ah - dh) / 2), dw, dh, fit, sw, sh
end

-- checkerboard frame: cheap and clean with the fast waveform
local function dither(bb, x, y, w, h)
    local c = max(3, S(3))
    local function cell(px, py, odd) if odd % 2 == 0 then bb:paintRect(px, py, c, c, BLACK) else bb:paintRect(px, py, c, c, WHITE) end end
    for i = 0, floor(w / c) do cell(x + i * c, y, i); cell(x + i * c, y + h, i + 1) end
    for i = 0, floor(h / c) do cell(x, y + i * c, i); cell(x + w, y + i * c, i + 1) end
end

-- Show a dithered frame over the unchanged screen, refreshing only what moved.
function Editor:preview(x, y, w, h)
    local now = require("ui/time").now()
    if self.last_preview and require("ui/time").to_s(now - self.last_preview) < .08 then return end
    self.last_preview = now
    self.base = self.base or Screen.bb:copy()
    Screen.bb:blitFrom(self.base, 0, 0, 0, 0, self.dimen.w, self.dimen.h)
    x, y = max(0, floor(x)), max(0, floor(y))
    w, h = max(1, min(floor(w), self.dimen.w - x - S(4))), max(1, min(floor(h), self.dimen.h - y - S(4)))
    dither(Screen.bb, x, y, w, h)
    local old = self.shown or { x, y, x + w, y + h }
    local l, t = min(old[1], x), min(old[2], y)
    local r, b = max(old[3], x + w), max(old[4], y + h)
    self.shown = { x, y, x + w, y + h }
    UIManager:setDirty(nil, "a2", Geom:new{ x = l, y = t, w = r - l + S(6), h = b - t + S(6) })
end

function Editor:endPreview()
    if self.base then self.base:free() end
    self.base, self.shown, self.last_preview, self.shift = nil, nil, nil, nil
end

function Editor:paintTo(bb)
    local W, H, bar = self.dimen.w, self.dimen.h, S(56)
    bb:paintRect(0, 0, W, H, Blitbuffer.COLOR_LIGHT_GRAY)
    local ox, oy, dw, dh, fit, sw, sh = self:view()
    if fit == 1 then
        bb:blitFrom(self.image, ox, oy, self.vx, self.vy, dw, dh)
    else
        local key = table.concat({ self.vx, self.vy, sw, sh, dw, dh }, ":")
        if key ~= self.cache_key then
            if self.cache then self.cache:free() end
            local part = Blitbuffer.new(sw, sh, self.image:getType())
            part:blitFrom(self.image, 0, 0, self.vx, self.vy, sw, sh)
            self.cache, self.cache_key = part:scale(dw, dh), key
            part:free()
        end
        bb:blitFrom(self.cache, ox, oy, 0, 0, dw, dh)
    end
    local items = {
        { tx("Stift", "Pen"), "pen" }, { self.red and tx("Rot", "Red") or tx("Schwarz", "Black"), "color" },
        { "Zoom " .. self.zoom .. "x", "zoom" }, { tx("Bewegen", "Move"), "move" },
        { tx("Zuschnitt", "Crop"), "crop" }, { "↶", "undo" }, { tx("Sichern", "Save"), "save" }, { "✕", "close" },
    }
    if self.overlay then items = { items[1], items[2], items[6], items[7], items[8] } end
    local w = floor(W / #items)
    self.buttons = {}
    for i, it in ipairs(items) do
        local z = { x = (i - 1) * w, y = H - bar, w = w, h = bar, id = it[2] }
        local on = self.tool == it[2]
        box(bb, z.x, z.y, z.w, z.h, on and BLACK or WHITE)
        label(bb, it[1], z.x + S(2), z.y, z.w - S(4), z.h, 13, on and WHITE or BLACK)
        self.buttons[#self.buttons + 1] = z
    end
end

function Editor:toImage(p)
    local ox, oy, _, _, fit = self:view()
    return self.vx + (p.x - ox) / fit, self.vy + (p.y - oy) / fit
end

function Editor:remember()
    self.undo[#self.undo + 1] = self.image:copy()
    if #self.undo > 5 then table.remove(self.undo, 1):free() end
end

function Editor:line(a, b)
    local x0, y0 = self:toImage(a)
    local x1, y1 = self:toImage(b)
    local r = max(1, floor(S(2)))
    local color = self.red and Blitbuffer.ColorRGB32(220, 30, 40, 255) or BLACK
    local paint = self.red and self.image.paintRectRGB32 or self.image.paintRect
    local n = max(1, floor(max(math.abs(x1 - x0), math.abs(y1 - y0)) / r))
    for i = 0, n do
        paint(self.image, floor(x0 + (x1 - x0) * i / n) - r, floor(y0 + (y1 - y0) * i / n) - r, 2 * r, 2 * r, color)
    end
end

-- the same stroke on the visible screen, refreshing just its rectangle
function Editor:inkScreen(a, b)
    local _, _, _, _, fit = self:view()
    local r = max(1, floor(max(1, floor(S(2))) * fit))
    local color = self.red and Blitbuffer.ColorRGB32(220, 30, 40, 255) or BLACK
    local n = max(1, floor(max(math.abs(b.x - a.x), math.abs(b.y - a.y)) / r))
    for i = 0, n do
        local x, y = floor(a.x + (b.x - a.x) * i / n) - r, floor(a.y + (b.y - a.y) * i / n) - r
        if self.red then Screen.bb:paintRectRGB32(x, y, 2 * r, 2 * r, color)
        else Screen.bb:paintRect(x, y, 2 * r, 2 * r, color) end
    end
    self.cache_key = nil
    UIManager:setDirty(nil, "fast", Geom:new{ x = floor(min(a.x, b.x)) - r, y = floor(min(a.y, b.y)) - r,
        w = floor(math.abs(a.x - b.x)) + 2 * r + 1, h = floor(math.abs(a.y - b.y)) + 2 * r + 1 })
end

function Editor:press(id)
    self.cache_key = nil
    if id == "pen" or id == "move" or id == "crop" then self.tool = id
    elseif id == "color" then self.red = not self.red
    elseif id == "zoom" then self.zoom = self.zoom % 3 + 1
    elseif id == "undo" and #self.undo > 0 then
        self.image:free()
        self.image = table.remove(self.undo)
    elseif id == "save" then self:save()
    elseif id == "close" then return self:onClose() end
    UIManager:setDirty(self, "ui")
end

function Editor:gesture(g, ges)
    local p = ges.pos
    if g == "tap" then
        for _, z in ipairs(self.buttons) do if hit(z, p) then self:press(z.id); break end end
        return true
    end
    if p.y >= self.dimen.h - S(56) and not self.last then return true end
    if g == "touch" then
        self.last = { x = p.x, y = p.y }
        if self.tool == "pen" then self.stroke = false end
    elseif (g == "pan" or g == "hold_pan") and self.last then
        local cur = { x = p.x, y = p.y }
        if self.tool == "pen" then
            if not self.stroke then self:remember(); self.stroke = true end
            self:line(self.last, cur)
            self:inkScreen(self.last, cur)
            self.last = cur
        elseif self.tool == "move" then
            -- only the dithered outline follows; the picture moves on release
            local ox, oy, dw, dh = self:view()
            self.shift = { cur.x - self.last.x, cur.y - self.last.y }
            self:preview(ox + self.shift[1], oy + self.shift[2], dw, dh)
        else
            self.frame = { self.last, cur }
            self:preview(min(self.last.x, cur.x), min(self.last.y, cur.y),
                math.abs(cur.x - self.last.x), math.abs(cur.y - self.last.y))
        end
    elseif g == "pan_release" or g == "hold_release" or g == "swipe" then
        -- a quick stroke may arrive as a swipe with only its end position
        if g == "swipe" and ges.end_pos and self.last and self.tool == "pen" then
            if not self.stroke then self:remember() end
            self:line(self.last, ges.end_pos)
        elseif self.tool == "move" and self.last then
            local _, _, _, _, fit = self:view()
            local d = self.shift or (ges.end_pos and { ges.end_pos.x - self.last.x, ges.end_pos.y - self.last.y })
            if d then self.vx, self.vy = floor(self.vx - d[1] / fit), floor(self.vy - d[2] / fit) end
        elseif self.frame then
            self:crop()
        end
        self.last, self.frame, self.stroke, self.cache_key = nil, nil, nil, nil
        self:endPreview()
        UIManager:setDirty(self, "ui")
    end
    return true
end

function Editor:crop()
    local x0, y0 = self:toImage(self.frame[1])
    local x1, y1 = self:toImage(self.frame[2])
    local x, y = max(0, floor(min(x0, x1))), max(0, floor(min(y0, y1)))
    local w = min(self.image:getWidth() - x, floor(math.abs(x1 - x0)))
    local h = min(self.image:getHeight() - y, floor(math.abs(y1 - y0)))
    if w < 20 or h < 20 then return end
    self:remember()
    local out = Blitbuffer.new(w, h, self.image:getType())
    out:blitFrom(self.image, 0, 0, x, y, w, h)
    self.image:free()
    self.image, self.zoom, self.vx, self.vy, self.tool = out, 1, 0, 0, "pen"
end

function Editor:save()
    local dir = require("datastorage"):getDataDir() .. "/screenshots"
    local path = dir .. os.date("/AppDock_%Y%m%d_%H%M%S.png")
    local ok = pcall(function()
        local lfs = require("libs/libkoreader-lfs")
        if lfs.attributes(dir, "mode") ~= "directory" then assert(lfs.mkdir(dir)) end
        if self.image.writeToFile then assert(self.image:writeToFile(path, "png") ~= false)
        else self.image:writePNG(path) end
    end)
    UIManager:show(require("ui/widget/infomessage"):new{ timeout = 3,
        text = ok and (tx("Gespeichert: ", "Saved: ") .. path) or tx("Speichern fehlgeschlagen.", "Saving failed.") })
end

function Editor:onClose()
    UIManager:close(self, "full")
    return true
end

function Editor:onCloseWidget()
    self:endPreview()
    if self.cache then self.cache:free(); self.cache = nil end
    for _, b in ipairs(self.undo) do b:free() end
    if self.image then self.image:free(); self.image = nil end
end

---------------------------------------------------------------- button and bubble ----
local Pen = { installed = false, button = nil }

local Shape = require("appdock_inkhelp").shape

-- What the pen menu offers; chosen in Shortcuts > InkTools.
function Pen.items()
    local builtin = { shot = "Screenshot", scribble = "Scribble", part = tx("Teil-Screenshot", "Partial screenshot") }
    local out = {}
    pcall(function()
        local Core = require("appdock_shortcuts_core")
        for _, id in ipairs(Core.load().ink) do
            local s = type(id) == "number" and Core.find(id)
            if builtin[id] then out[#out + 1] = { builtin[id], id }
            elseif s then out[#out + 1] = { s.name, id } end
        end
    end)
    if #out == 0 then
        for _, id in ipairs({ "shot", "scribble", "part" }) do out[#out + 1] = { builtin[id], id } end
    end
    return out
end

-- draw "left edge" shapes mirrored onto the right edge
local function mirrored(bb)
    return { paintRect = function(_, x, y, w, h, c) bb:paintRect(Screen:getWidth() - x - w, y, w, h, c) end }
end

local function pencil(bb, cx, cy, R)
    local u = max(2, floor(R / 10))
    for i = -4, 3 do bb:paintRect(cx + i * u - u, cy - i * u - 2 * u, 3 * u, 3 * u, BLACK) end
    bb:paintRect(cx - 6 * u, cy + 3 * u, 2 * u, 2 * u, BLACK)
end

local Button = Widget:extend{ toast = true, t = 0 }
function Button:rect()
    local m = Shape.metrics()
    local w = floor(m.cxf + m.R + 8)
    return { x = Screen:getWidth() - w, y = floor(Screen:getHeight() * .45) - m.H - 4, w = w, h = 2 * m.H + 8 }
end
function Button:getSize() local z = self:rect(); return Geom:new{ w = z.w, h = z.h } end
function Button:paintTo(bb)
    local m, z = Shape.metrics(), self:rect()
    local cy = z.y + floor(z.h / 2)
    Shape.drawBlob(mirrored(bb), Shape.params(self.t, m), m, cy)
    if self.t >= .97 then pencil(bb, Screen:getWidth() - floor(m.cxf), cy, m.R) end
end

local VISIBLE, EDGE = 5, .68 -- rows on screen; size of a row that has more behind it

local Bubble = InputContainer:extend{ anchor = nil, offset = 0 }
function Bubble:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.ges_events = {
        Pick = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Scroll = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    local a, w = self.anchor, S(230)
    self.items = Pen.items()
    local shown = min(VISIBLE, #self.items)
    self.row_h = min(S(52), floor((Screen:getHeight() - S(40)) / shown))
    local height = shown * self.row_h
    local top = a.y + floor(a.h / 2) - floor(height / 2)
    top = max(S(8), min(Screen:getHeight() - height - S(8), top))
    self.panel = { x = a.x - w - S(12), y = top, w = w, h = height }
    self.offset = 0
    self:layout()
end
-- The panel keeps its size while scrolling. The first and last row shrink as
-- long as there are more entries beyond them, so the list reads as scrollable.
function Bubble:layout()
    local p, shown = self.panel, min(VISIBLE, #self.items)
    local above, below = self.offset > 0, self.offset + shown < #self.items
    local weights, total = {}, 0
    for i = 1, shown do
        weights[i] = ((i == 1 and above) or (i == shown and below)) and EDGE or 1
        total = total + weights[i]
    end
    self.rows = {}
    local y, sum = p.y, 0
    for i = 1, shown do
        sum = sum + weights[i]
        local bottom = p.y + floor(p.h * sum / total + .5)
        local it = self.items[self.offset + i]
        self.rows[i] = { x = p.x, y = y, w = p.w, h = bottom - y, title = it[1], id = it[2], small = weights[i] < 1 }
        y = bottom
    end
end
function Bubble:onScroll(_, ges)
    local step = ges.direction == "north" and 1 or ges.direction == "south" and -1
    if not step then return true end
    local far = max(1, floor((ges.distance or 0) / self.row_h))
    local offset = max(0, min(#self.items - VISIBLE, self.offset + step * far))
    if offset ~= self.offset then
        self.offset = offset
        self:layout()
        UIManager:setDirty(self, "ui")
    end
    return true
end
function Bubble:paintTo(bb)
    local p, b, tail = self.panel, max(3, S(3)), S(16)
    local cy = self.anchor.y + floor(self.anchor.h / 2)
    Shape.drawBlob(mirrored(bb), Shape.params(1, Shape.metrics()), Shape.metrics(), cy)
    pencil(bb, Screen:getWidth() - floor(Shape.metrics().cxf), cy, Shape.metrics().R)
    local right = p.x + p.w
    for dy = -tail, tail do bb:paintRect(right - b, cy + dy, tail - math.abs(dy) + b + 1, 1, BLACK) end
    bb:paintRoundedRect(p.x, p.y, p.w, p.h, BLACK, S(14))
    bb:paintRoundedRect(p.x + b, p.y + b, p.w - 2 * b, p.h - 2 * b, WHITE, S(11))
    for dy = -tail + b, tail - b do bb:paintRect(right - b - 1, cy + dy, tail - math.abs(dy) - b + 1, 1, WHITE) end
    for i, row in ipairs(self.rows) do
        if i > 1 then bb:paintRect(row.x + S(14), row.y, row.w - S(28), S(1), BLACK) end
        label(bb, row.title, row.x, row.y, row.w, row.h, row.small and 13 or 18, BLACK)
    end
end
function Bubble:onPick(_, ges)
    local chosen
    for _, row in ipairs(self.rows) do if hit(row, ges.pos) then chosen = row.id end end
    UIManager:close(self, "ui")
    if type(chosen) == "number" then
        UIManager:scheduleIn(.4, function() require("appdock_shortcuts_core").run(chosen) end)
    elseif chosen then
        UIManager:scheduleIn(.4, function() Pen.capture(chosen) end)
    end
    return true
end

function Pen.capture(mode)
    UIManager:forceRePaint() -- bubble and button are gone before the picture is taken
    local image = Screen.bb:copy()
    local editor = Editor:new{ image = image, tool = mode == "part" and "crop" or "pen", overlay = mode == "scribble" }
    UIManager:show(editor, "full")
end

function Pen.hide()
    if not Pen.button then return end
    UIManager:close(Pen.button, "ui")
    Pen.button = nil
end

local function autoHide() Pen.hide() end

function Pen.show(seconds)
    local ok, Stylus = pcall(require, "appdock_stylus")
    if ok and Stylus.canvas then return end -- Draw has its own tools
    local top = UIManager._window_stack and UIManager._window_stack[#UIManager._window_stack]
    if top and top.widget and (getmetatable(top.widget) == Editor or getmetatable(top.widget) == Bubble) then return end
    UIManager:unschedule(autoHide)
    UIManager:scheduleIn(seconds or 5, autoHide)
    if Pen.button then return end
    local button = Button:new{}
    Pen.button = button
    local function present()
        if Pen.button ~= button then return end
        button.t = 1
        UIManager:show(button, "fast", Geom:new(button:rect()))
    end
    local ok_a, Anim = pcall(require, "appdock_anim")
    local rect = button:rect()
    local base = ok_a and Anim.enabled(Pen.appdock) and Anim.capture(rect)
    if not base then return present() end
    local m = Shape.metrics()
    Anim.run{
        region = rect, frames = 12, interval = 0.04, ease = function(t) return t end,
        draw = function(bb, t)
            Anim.blit(bb, base, base.x, base.y, rect)
            Shape.drawBlob(mirrored(bb), Shape.params(t, m), m, rect.y + floor(rect.h / 2))
        end,
        done = present,
        cleanup = function() Anim.free(base) end,
    }
end

-- true = the gesture belonged to the pen button
function Pen.intercept(event)
    if event.handler ~= "onGesture" then return false end
    local ges = event.args and event.args[1]
    if not ges or not ges.pos then return false end
    local ok, Stylus = pcall(require, "appdock_stylus")
    if ok and Stylus.canvas then return false end
    if Pen.button and ges.ges == "tap" and hit(Pen.button:rect(), ges.pos) then
        local anchor = Pen.button:rect()
        Pen.hide()
        UIManager:show(Bubble:new{ anchor = anchor }, "ui")
        return true
    end
    -- without a pen: drag in from the right edge
    local p, zone = ges.pos, Screen:getWidth() - S(72)
    if ges.ges == "touch" then
        Pen.start = p.x > zone and { x = p.x, y = p.y } or nil
    elseif ges.ges == "pan" and Pen.start then
        local dx = Pen.start.x - p.x
        if dx >= S(30) and dx > math.abs(p.y - Pen.start.y) then
            Pen.start = nil
            Pen.show(8)
            return true
        end
    elseif ges.ges == "swipe" and ges.direction == "west" and p.x > zone then
        Pen.start = nil
        Pen.show(8)
        return true
    end
    return false
end

function Pen.install(appdock)
    Pen.appdock = appdock or Pen.appdock
    if Pen.installed then return end
    Pen.installed = true
    local send = UIManager.sendEvent
    UIManager.sendEvent = function(manager, event, ...)
        local ok, used = pcall(Pen.intercept, event)
        if ok and used then return end
        return send(manager, event, ...)
    end
    local input = Device.input
    if not input or not input.registerEventAdjustHook then return end
    local last = 0
    pcall(input.registerEventAdjustHook, input, function(_, ev)
        -- BTN_TOOL_PEN / BTN_TOOL_RUBBER, or ABS_MT_TOOL_TYPE == pen
        local near = (ev.type == 1 and (ev.code == 320 or ev.code == 321) and ev.value == 1)
            or (ev.type == 3 and ev.code == 55 and ev.value == 1)
        if near and os.time() ~= last then
            last = os.time()
            UIManager:nextTick(function() Pen.show(5) end)
        end
    end)
end

return Pen
