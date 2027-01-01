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

function Editor:paintTo(bb)
    local W, H, bar = self.dimen.w, self.dimen.h, S(56)
    bb:paintRect(0, 0, W, H, Blitbuffer.COLOR_LIGHT_GRAY)
    local ox, oy, dw, dh, fit, sw, sh = self:view()
    if fit == 1 then
        bb:blitFrom(self.image, ox, oy, self.vx, self.vy, dw, dh)
    else
        local part = Blitbuffer.new(sw, sh, self.image:getType())
        part:blitFrom(self.image, 0, 0, self.vx, self.vy, sw, sh)
        local scaled = part:scale(dw, dh)
        bb:blitFrom(scaled, ox, oy, 0, 0, dw, dh)
        scaled:free()
        part:free()
    end
    if self.frame then
        local a, b = self.frame[1], self.frame[2]
        bb:paintBorder(min(a.x, b.x), min(a.y, b.y), max(S(4), math.abs(a.x - b.x)), max(S(4), math.abs(a.y - b.y)), S(2), BLACK)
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

function Editor:press(id)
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
            self.last = cur
            UIManager:setDirty(self, "fast")
        elseif self.tool == "move" then
            local _, _, _, _, fit = self:view()
            self.vx = floor(self.vx - (cur.x - self.last.x) / fit)
            self.vy = floor(self.vy - (cur.y - self.last.y) / fit)
            self.last = cur
            UIManager:setDirty(self, "fast")
        else
            self.frame = { self.last, cur }
            UIManager:setDirty(self, "fast")
        end
    elseif g == "pan_release" or g == "hold_release" or g == "swipe" then
        -- a quick stroke may arrive as a swipe with only its end position
        if g == "swipe" and ges.end_pos and self.last and self.tool == "pen" then
            if not self.stroke then self:remember() end
            self:line(self.last, ges.end_pos)
        elseif self.frame then
            self:crop()
        end
        self.last, self.frame, self.stroke = nil, nil, nil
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
    for _, b in ipairs(self.undo) do b:free() end
    if self.image then self.image:free(); self.image = nil end
end

---------------------------------------------------------------- button and bubble ----
local Pen = { installed = false, button = nil }

local Button = Widget:extend{ toast = true, step = 1 }
function Button:rect()
    local r = S(30)
    local offset = ({ r * 2, r, 0 })[self.step] or 0
    return { x = Screen:getWidth() - 2 * r - S(8) + offset, y = floor(Screen:getHeight() * .45), w = 2 * r, h = 2 * r }
end
function Button:getSize() local z = self:rect(); return Geom:new{ w = z.w, h = z.h } end
function Button:paintTo(bb)
    local z = self:rect()
    local r = floor(z.w / 2)
    local cx, cy = z.x + r, z.y + r
    -- the ink drop stretches while it leaves the edge
    if self.step < 3 then
        local sw = Screen:getWidth()
        bb:paintRect(cx, cy - floor(r / (self.step + 1)), max(0, sw - cx), floor(2 * r / (self.step + 1)), BLACK)
    end
    disc(bb, cx, cy, r, BLACK)
    disc(bb, cx, cy, r - S(3), WHITE)
    -- pixel pencil
    local u = max(2, floor(r / 9))
    for i = -4, 3 do bb:paintRect(cx + i * u - u, cy - i * u - 2 * u, 3 * u, 3 * u, BLACK) end
    bb:paintRect(cx - 6 * u, cy + 3 * u, 2 * u, 2 * u, BLACK)
    local back = cx + 3 * u
    bb:paintRect(back, cy - 6 * u, 2 * u, u, BLACK)
end

local Bubble = InputContainer:extend{ anchor = nil }
function Bubble:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.ges_events = { Pick = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    local a, w, h = self.anchor, S(230), S(52)
    self.panel = { x = a.x - w - S(16), y = a.y - h, w = w, h = 3 * h }
    self.rows = {}
    for i, it in ipairs({ { "Screenshot", "shot" }, { "Scribble", "scribble" }, { tx("Teil-Screenshot", "Partial screenshot"), "part" } }) do
        self.rows[i] = { x = self.panel.x, y = self.panel.y + (i - 1) * h, w = w, h = h, title = it[1], id = it[2] }
    end
end
function Bubble:paintTo(bb)
    local p = self.panel
    box(bb, p.x - S(2), p.y - S(2), p.w + S(4), p.h + S(4))
    for _, row in ipairs(self.rows) do
        box(bb, row.x, row.y, row.w, row.h)
        label(bb, row.title, row.x, row.y, row.w, row.h, 17, BLACK)
    end
    for i = 0, S(12) do bb:paintRect(p.x + p.w + i, self.anchor.y + floor(self.anchor.h / 2) - (S(12) - i), 1, 2 * (S(12) - i), BLACK) end
end
function Bubble:onPick(_, ges)
    local chosen
    for _, row in ipairs(self.rows) do if hit(row, ges.pos) then chosen = row.id end end
    UIManager:close(self, "ui")
    if chosen then UIManager:scheduleIn(.4, function() Pen.capture(chosen) end) end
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
    local function frame(step)
        if Pen.button ~= button then return end
        button.step = step
        local z = button:rect()
        UIManager:setDirty("all", "fast", Geom:new{ x = Screen:getWidth() - S(140), y = z.y, w = S(140), h = z.h })
        if step < 3 then UIManager:scheduleIn(.12, function() frame(step + 1) end) end
    end
    UIManager:show(button)
    frame(1)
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
    -- without a pen: swipe in from the right edge
    if ges.ges == "swipe" and ges.direction == "west" and ges.pos.x > Screen:getWidth() - S(30) then
        Pen.show(6)
        return true
    end
    return false
end

function Pen.install()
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
