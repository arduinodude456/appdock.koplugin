--[[--
AppDock Blender: kleiner 3D-Editor (Nachbau der wichtigsten Blender-Funktionen).

  * Objekte: Wuerfel, Ebene, Kugel, Zylinder, Kegel, Torus, Pyramide
  * Ansicht: Orbit per Wischen, Zoom, Zentrieren; Solid / Draht / Render
  * Bearbeiten: Verschieben, Drehen, Skalieren (Knoepfe oder direkt am Objekt ziehen)
  * Material: 14 Farben, Matt / Glaenzend / Leuchtend
  * Licht: Sonne (Richtung, Staerke), Umgebungslicht
  * Animation: Keyframes, Wiedergabe, Zeitleiste
  * Datei: 3 Speicherplaetze, Autosave, Render als PNG

Die Rechenarbeit steckt in appdock_blender_core.lua (kein KOReader noetig).
Registrierung: appdock_dapps.lua -> definitions.blender -> M.buildPane / M.close.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Core = require("appdock_blender_core")
local ok_dither, Dither = pcall(require, "appdock_dither")
local logger = require("logger")

local Screen = Device.screen
local floor, max, min = math.floor, math.max, math.min

local M = {}

local function scale(n) return Screen:scaleBySize(n) end

local function isGerman()
    local ok, language = pcall(function() return G_reader_settings:readSetting("language") end)
    return ok and type(language) == "string" and language:sub(1, 2) == "de"
end
local function T(de, en) return isGerman() and de or en end

local function now()
    local ok, socket = pcall(require, "socket")
    if ok and socket and socket.gettime then return socket.gettime() end
    return os.time()
end

---------------------------------------------------------------------------
-- Zustand (bleibt erhalten, wenn die Ansicht neu aufgebaut wird)
---------------------------------------------------------------------------
local S = {
    scene = nil, tab = "add", tool = "move", axis = 1,
    undo = {}, playing = false, msg = nil, pane = nil,
}

local function settingsDir() return DataStorage:getSettingsDir() end
local function slotPath(n) return settingsDir() .. "/appdock_blender_" .. tostring(n) .. ".lua" end

local function writeFile(path, text)
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(text); f:close()
    return true
end
local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local text = f:read("*a"); f:close()
    return text
end

local function autosave()
    if S.scene then pcall(writeFile, slotPath("auto"), Core.serialize(S.scene)) end
end

local function ensureScene()
    if S.scene then return end
    local text = readFile(slotPath("auto"))
    local scene = text and Core.deserialize(text)
    S.scene = scene or Core.newScene()
end

local function snap()
    S.undo[#S.undo + 1] = Core.serialize(S.scene)
    if #S.undo > 25 then table.remove(S.undo, 1) end
end

local function undo()
    local text = table.remove(S.undo)
    if not text then return false end
    local scene = Core.deserialize(text)
    if scene then S.scene = scene; return true end
    return false
end

---------------------------------------------------------------------------
-- Zeichnen
---------------------------------------------------------------------------
local function colorEnabled()
    if Screen and type(Screen.isColorEnabled) == "function" then
        local ok, v = pcall(Screen.isColorEnabled, Screen)
        return ok and v == true
    end
    return false
end

local function makeCanvas(bb, force_color)
    local color = force_color or colorEnabled()
    local cache = {}
    local function col(c)
        local key = c[1] * 65536 + c[2] * 256 + c[3]
        local v = cache[key]
        if v then return v end
        if color and Blitbuffer.ColorRGB32 then
            v = Blitbuffer.ColorRGB32(c[1], c[2], c[3], 255)
        else
            v = Blitbuffer.Color8(floor(0.299 * c[1] + 0.587 * c[2] + 0.114 * c[3]))
        end
        cache[key] = v
        return v
    end
    local paint = (color and bb.paintRectRGB32) and bb.paintRectRGB32 or bb.paintRect
    return {
        rect = function(x, y, w, h, c) if w > 0 and h > 0 then paint(bb, x, y, w, h, col(c)) end end,
        color = col, enabled = color,
    }
end

local function gray(v) return Blitbuffer.Color8 and Blitbuffer.Color8(v) or Blitbuffer.COLOR_GRAY end

local function box(bb, x, y, w, h, fill, border, radius)
    radius = radius or scale(10)
    if bb.paintRoundedRect then
        bb:paintRoundedRect(x, y, w, h, border, radius)
        local b = max(2, scale(2))
        bb:paintRoundedRect(x + b, y + b, w - 2 * b, h - 2 * b, fill, max(1, radius - b))
    else
        bb:paintRect(x, y, w, h, border)
        local b = max(2, scale(2))
        bb:paintRect(x + b, y + b, w - 2 * b, h - 2 * b, fill)
    end
end

local function text(bb, str, x, y, w, h, size, color, bold, left)
    local tw = TextWidget:new{
        text = tostring(str), face = Font:getFace("cfont", size), bold = bold or false,
        fgcolor = color or Blitbuffer.COLOR_BLACK, max_width = w, padding = 0,
    }
    local d = tw:getSize()
    tw:paintTo(bb, left and x or (x + floor((w - d.w) / 2)), y + floor((h - d.h) / 2))
    if tw.free then pcall(tw.free, tw) end
end

---------------------------------------------------------------------------
-- Die Ansicht
---------------------------------------------------------------------------
local Pane = InputContainer:extend{ name = "BlenderPane", dimen = nil, context = nil }

local STEPS = { move = { 0.1, 1.0 }, rotate = { 5, 45 }, scale = { 0.1, 0.5 } }
local FIELD = { move = "loc", rotate = "rot", scale = "scl" }

function Pane:init()
    ensureScene()
    S.pane = self
    self.hits, self.tris = {}, nil
    self.ges_events = {
        TapBlender = { GestureRange:new{ ges = "tap", range = self.dimen } },
        PanBlender = { GestureRange:new{ ges = "pan", range = self.dimen } },
        PanReleaseBlender = { GestureRange:new{ ges = "pan_release", range = self.dimen } },
        PinchBlender = { GestureRange:new{ ges = "pinch", range = self.dimen } },
        SpreadBlender = { GestureRange:new{ ges = "spread", range = self.dimen } },
    }
end

function Pane:layout()
    local w, h = self.dimen.w, self.dimen.h
    local L = {
        w = w, h = h, margin = scale(8), gap = scale(6),
        bar_h = scale(50), tab_h = scale(46), row_h = scale(50), font = scale(15),
    }
    L.panel_h = L.tab_h + 3 * (L.row_h + L.gap) + L.gap
    L.vp = { x = 0, y = L.bar_h, w = w, h = max(scale(120), h - L.bar_h - L.panel_h) }
    L.panel_y = L.vp.y + L.vp.h
    return L
end

function Pane:viewportRegion()
    local L = self:layout()
    return Geom:new{ x = self.dimen.x, y = self.dimen.y + L.vp.y, w = L.vp.w, h = L.vp.h }
end

--- Zeichnet die Ansicht direkt in den Bildschirm und aktualisiert den Bereich.
function Pane:redraw(mode, region)
    local bb = Screen.bb
    if not bb or not self.painted then return end
    pcall(self.paintTo, self, bb, self.dimen.x, self.dimen.y)
    region = region or self.dimen
    if mode == "fast" and ok_dither and Dither and colorEnabled() then
        pcall(Dither.apply, bb, { x = region.x, y = region.y, w = region.w, h = region.h })
    end
    UIManager:setDirty(nil, mode or "ui", region)
end

---------------------------------------------------------------------------
-- Inhalt der Werkzeugleiste
---------------------------------------------------------------------------
local function selected() return S.scene.objs[S.scene.sel or 0] end

local function round3(v) return floor(v * 1000 + 0.5) / 1000 end

function Pane:nudge(sign, big)
    local obj = selected()
    if not obj then return end
    snap()
    local step = STEPS[S.tool][big and 2 or 1] * sign
    local field = obj[FIELD[S.tool]]
    if S.tool == "scale" and S.axis == 0 then
        for i = 1, 3 do field[i] = max(0.05, round3(field[i] + step)) end
    else
        local a = S.axis == 0 and 1 or S.axis
        field[a] = round3(field[a] + step)
        if S.tool == "scale" then field[a] = max(0.05, field[a]) end
    end
    autosave(); self:redraw("ui")
end

function Pane:resetTool()
    local obj = selected()
    if not obj then return end
    snap()
    if S.tool == "move" then obj.loc = { 0, 0, obj.kind == "plane" and 0 or 1 }
    elseif S.tool == "rotate" then obj.rot = { 0, 0, 0 }
    else obj.scl = { 1, 1, 1 } end
    autosave(); self:redraw("ui")
end

function Pane:act(fn, keep_undo)
    return function()
        if not keep_undo then snap() end
        fn()
        S.msg = nil
        autosave()
        self:redraw("ui")
    end
end

function Pane:view(fn)
    return function() S.msg = nil; fn(); self:redraw("ui") end
end

function Pane:stopPlay() S.playing = false end

function Pane:togglePlay()
    if S.playing then S.playing = false; self:redraw("ui"); return end
    S.playing = true
    S.runner = S.runner or function()
        if not S.playing then return end
        local pane, scene = S.pane, S.scene
        if not pane then S.playing = false; return end
        local f = scene.frame + 1
        if f > scene.last then f = 1 end
        Core.setFrame(scene, f)
        pane:redraw("fast", pane:viewportRegion())
        UIManager:scheduleIn(1 / max(1, scene.fps), S.runner)
    end
    UIManager:scheduleIn(0.05, S.runner)
    self:redraw("ui")
end

function Pane:saveSlot(n)
    local ok = writeFile(slotPath(n), Core.serialize(S.scene))
    S.msg = ok and T("Gespeichert in Platz ", "Saved to slot ") .. n or T("Speichern fehlgeschlagen", "Save failed")
end

function Pane:loadSlot(n)
    local scene = readFile(slotPath(n)) and Core.deserialize(readFile(slotPath(n)))
    if not scene then S.msg = T("Platz ", "Slot ") .. n .. T(" ist leer", " is empty"); return end
    snap()
    S.scene = scene
    S.msg = T("Geladen: Platz ", "Loaded slot ") .. n
end

function Pane:renderPng()
    local scene = S.scene
    local w = min(1200, Screen:getWidth())
    local h = floor(w * 0.75)
    local ok, err = pcall(function()
        local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
        local canvas = makeCanvas(bb, true)
        Core.render(scene, canvas, { x = 0, y = 0, w = w, h = h }, { mode = "render", grid = false })
        local dir = "/mnt/onboard"
        local f = io.open(dir .. "/.kobo", "rb")
        if f then f:close() else dir = DataStorage:getDataDir() end
        local path = string.format("%s/blender_render_%s.png", dir, os.date("%Y%m%d_%H%M%S"))
        local wrote = bb:writePNG(path)
        bb:free()
        if wrote == false then error("writePNG failed") end
        S.msg = T("Render gespeichert: ", "Render saved: ") .. path
    end)
    if not ok then
        logger.warn("AppDock Blender: render failed", err)
        S.msg = T("Render fehlgeschlagen", "Render failed")
    end
end

function Pane:rows()
    local scene = S.scene
    local obj = selected()
    local rows = {}
    local function B(label, fn, on) return { t = label, f = fn, on = on } end
    local function L(label) return { t = label, label = true } end
    local tab = S.tab

    if tab == "add" then
        local function add(kind) return self:act(function() Core.addObject(scene, kind, { scene.cam.target[1], scene.cam.target[2], kind == "plane" and 0 or 1 }) end) end
        rows[1] = { B(T("Würfel", "Cube"), add("cube")), B(T("Ebene", "Plane"), add("plane")),
            B(T("Kugel", "Sphere"), add("sphere")), B(T("Zylinder", "Cylinder"), add("cylinder")) }
        rows[2] = { B(T("Kegel", "Cone"), add("cone")), B("Torus", add("torus")), B("Pyramide", add("pyramid")) }
        rows[3] = { B(T("Kopie", "Copy"), self:act(function() Core.duplicate(scene) end)),
            B(T("Löschen", "Delete"), self:act(function() Core.delete(scene) end)),
            B("<", self:view(function() if #scene.objs > 0 then scene.sel = ((scene.sel or 1) - 2) % #scene.objs + 1 end end)),
            B(">", self:view(function() if #scene.objs > 0 then scene.sel = (scene.sel or 0) % #scene.objs + 1 end end)) }
    elseif tab == "edit" then
        local function tool(name) return function() S.tool = name; if name ~= "scale" and S.axis == 0 then S.axis = 1 end; self:redraw("ui") end end
        rows[1] = { B(T("Bewegen", "Move"), tool("move"), S.tool == "move"), B(T("Drehen", "Rotate"), tool("rotate"), S.tool == "rotate"),
            B(T("Skalieren", "Scale"), tool("scale"), S.tool == "scale") }
        local function axis(a) return function() S.axis = a; self:redraw("ui") end end
        rows[2] = { B("X", axis(1), S.axis == 1), B("Y", axis(2), S.axis == 2), B("Z", axis(3), S.axis == 3) }
        if S.tool == "scale" then rows[2][4] = B(T("Alle", "All"), axis(0), S.axis == 0) end
        rows[3] = { B("<<", function() self:nudge(-1, true) end), B("<", function() self:nudge(-1, false) end),
            B(">", function() self:nudge(1, false) end), B(">>", function() self:nudge(1, true) end),
            B("Reset", function() self:resetTool() end) }
    elseif tab == "look" then
        local sw1, sw2 = {}, {}
        for i, c in ipairs(Core.palette) do
            local item = { color = c, f = self:act(function() local o = selected(); if o then o.color = { c[1], c[2], c[3] } end end),
                on = obj and obj.color[1] == c[1] and obj.color[2] == c[2] and obj.color[3] == c[3] }
            if i <= 7 then sw1[#sw1 + 1] = item else sw2[#sw2 + 1] = item end
        end
        rows[1], rows[2] = sw1, sw2
        local function mat(m) return self:act(function() local o = selected(); if o then o.mat = m end end) end
        rows[3] = { B("Matt", mat("matt"), obj and obj.mat == "matt"), B(T("Glänzend", "Glossy"), mat("glossy"), obj and obj.mat == "glossy"),
            B(T("Leuchtend", "Emit"), mat("emit"), obj and obj.mat == "emit") }
    elseif tab == "world" then
        local li = scene.light
        local function L2(fn) return self:act(fn) end
        rows[1] = { B(T("Sonne ←", "Sun <"), L2(function() li.az = (li.az - 15) % 360 end)), B(T("Sonne →", "Sun >"), L2(function() li.az = (li.az + 15) % 360 end)),
            B(T("Sonne hoch", "Sun up"), L2(function() li.el = min(85, li.el + 10) end)), B(T("Sonne tief", "Sun down"), L2(function() li.el = max(5, li.el - 10) end)) }
        rows[2] = { B(T("Licht -", "Light -"), L2(function() li.strength = max(0, round3(li.strength - 0.15)) end)), B(T("Licht +", "Light +"), L2(function() li.strength = min(2, round3(li.strength + 0.15)) end)),
            B(T("Umgeb. -", "Ambient -"), L2(function() li.ambient = max(0, round3(li.ambient - 0.1)) end)), B(T("Umgeb. +", "Ambient +"), L2(function() li.ambient = min(0.9, round3(li.ambient + 0.1)) end)) }
        local cam = scene.cam
        rows[3] = { B("Zoom -", self:view(function() cam.dist = min(40, cam.dist * 1.25) end)), B("Zoom +", self:view(function() cam.dist = max(2, cam.dist / 1.25) end)),
            B(T("Zentrieren", "Center"), self:view(function() local o = selected(); if o then cam.target = { o.loc[1], o.loc[2], o.loc[3] } end end)),
            B(T("Ansicht", "View"), self:view(function() cam.yaw, cam.pitch, cam.dist, cam.target = -55, 28, 9, { 0, 0, 0.5 } end)) }
        -- Licht-Aenderungen sind kein Undo-Schritt wert; act() speichert trotzdem, das ist harmlos.
    elseif tab == "anim" then
        local function go(f) return self:view(function() Core.setFrame(scene, f()) end) end
        rows[1] = { L(string.format("%s %d/%d%s", T("Bild", "Frame"), scene.frame, scene.last, (obj and Core.hasKey(obj, scene.frame)) and " *" or "")),
            B("|<", go(function() return 1 end)), B("<", go(function() return scene.frame - 1 end)),
            B(S.playing and "Stop" or "Play", function() self:togglePlay() end, S.playing),
            B(">", go(function() return scene.frame + 1 end)), B(">|", go(function() return scene.last end)) }
        rows[2] = { B(T("Key setzen", "Set key"), self:act(function() local o = selected(); if o then Core.setKey(o, scene.frame) end end)),
            B(T("Key löschen", "Del key"), self:act(function() local o = selected(); if o then Core.removeKey(o, scene.frame) end end)),
            B(T("Länge -", "Length -"), self:view(function() scene.last = max(8, scene.last - 8); Core.setFrame(scene, scene.frame) end)),
            B(T("Länge +", "Length +"), self:view(function() scene.last = min(240, scene.last + 8) end)) }
        rows[3] = { B("FPS -", self:view(function() scene.fps = max(1, scene.fps - 1) end)), L("FPS " .. scene.fps),
            B("FPS +", self:view(function() scene.fps = min(24, scene.fps + 1) end)) }
    elseif tab == "file" then
        rows[1] = { B(T("Neu", "New"), self:act(function() S.scene = Core.newScene() end)),
            B(T("Speich. 1", "Save 1"), self:act(function() self:saveSlot(1) end, true)),
            B(T("Speich. 2", "Save 2"), self:act(function() self:saveSlot(2) end, true)),
            B(T("Speich. 3", "Save 3"), self:act(function() self:saveSlot(3) end, true)) }
        rows[2] = { B(T("Laden 1", "Load 1"), self:act(function() self:loadSlot(1) end, true)),
            B(T("Laden 2", "Load 2"), self:act(function() self:loadSlot(2) end, true)),
            B(T("Laden 3", "Load 3"), self:act(function() self:loadSlot(3) end, true)) }
        rows[3] = { B(T("Render als PNG speichern", "Save render as PNG"), self:act(function() self:renderPng() end, true)) }
    end
    return rows
end

local TABS = {
    { "add", function() return T("Neu", "Add") end }, { "edit", function() return T("Ändern", "Edit") end },
    { "look", function() return "Look" end }, { "world", function() return T("Welt", "World") end },
    { "anim", function() return "Anim" end }, { "file", function() return T("Datei", "File") end },
}

---------------------------------------------------------------------------
-- Malen
---------------------------------------------------------------------------
function Pane:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    self.painted = true
    local L = self:layout()
    local scene = S.scene
    local black, white = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE
    self.hits = {}
    local function hit(hx, hy, hw, hh, fn) self.hits[#self.hits + 1] = { x = hx, y = hy, w = hw, h = hh, fn = fn } end

    bb:paintRect(x, y, L.w, L.h, white)

    -- Obere Leiste: Darstellung + Rueckgaengig
    local bw = floor((L.w - 2 * L.margin - 4 * L.gap) / 5)
    local by, bh = y + floor((L.bar_h - scale(38)) / 2), scale(38)
    local modes = { { "solid", T("Fest", "Solid") }, { "wire", T("Draht", "Wire") }, { "render", "Render" } }
    for i, m in ipairs(modes) do
        local bx = x + L.margin + (i - 1) * (bw + L.gap)
        local on = scene.mode == m[1]
        box(bb, bx, by, bw, bh, on and black or white, black, scale(9))
        text(bb, m[2], bx, by, bw, bh, L.font, on and white or black, true)
        hit(bx, by, bw, bh, function() scene.mode = m[1]; self:redraw("ui") end)
    end
    local ux = x + L.w - L.margin - bw
    box(bb, ux, by, bw, bh, white, black, scale(9))
    text(bb, T("Zurück", "Undo"), ux, by, bw, bh, L.font, black, true)
    hit(ux, by, bw, bh, function()
        if S.playing then S.playing = false end
        if undo() then autosave() end
        self:redraw("ui")
    end)

    -- Viewport
    local vp = { x = x + L.vp.x, y = y + L.vp.y, w = L.vp.w, h = L.vp.h }
    local canvas = makeCanvas(bb)
    local ok, tris = pcall(Core.render, scene, canvas, vp, {
        mode = scene.mode, selected = scene.mode ~= "render" and scene.sel or nil,
    })
    self.tris = ok and tris or nil
    if not ok then logger.warn("AppDock Blender: render error", tris) end
    self.vp = vp
    bb:paintRect(vp.x, vp.y - 1, vp.w, 2, black)

    -- Info-Zeile im Viewport
    local obj = selected()
    local info
    if S.msg then info = S.msg
    elseif obj then
        local v = obj[FIELD[S.tool]]
        info = string.format("%s   %s %.2f  %.2f  %.2f   %d/%d", obj.name,
            S.tool == "move" and "Pos" or (S.tool == "rotate" and "Rot" or "Scl"), v[1], v[2], v[3], scene.frame, scene.last)
    else info = T("Nichts ausgewählt – tippe auf ein Objekt", "Nothing selected - tap an object") end
    local ih = scale(30)
    bb:paintRect(vp.x, vp.y + vp.h - ih, vp.w, ih, white)
    bb:paintRect(vp.x, vp.y + vp.h - ih, vp.w, 2, gray(0x99))
    text(bb, info, vp.x + L.margin, vp.y + vp.h - ih, vp.w - 2 * L.margin, ih, scale(13), black, false, true)

    -- Werkzeugleiste: Tabs
    local py = y + L.panel_y
    local tw = floor((L.w - 2 * L.margin - (#TABS - 1) * L.gap) / #TABS)
    for i, tab in ipairs(TABS) do
        local tx = x + L.margin + (i - 1) * (tw + L.gap)
        local on = S.tab == tab[1]
        box(bb, tx, py + L.gap, tw, L.tab_h - L.gap, on and black or gray(0xE6), black, scale(9))
        text(bb, tab[2](), tx, py + L.gap, tw, L.tab_h - L.gap, L.font, on and white or black, true)
        hit(tx, py + L.gap, tw, L.tab_h - L.gap, function() S.tab = tab[1]; self:redraw("ui") end)
    end

    -- Zeilen
    local rows = self:rows()
    for r = 1, 3 do
        local row = rows[r]
        local ry = py + L.tab_h + L.gap + (r - 1) * (L.row_h + L.gap)
        if row and #row > 0 then
            local n = #row
            local iw = floor((L.w - 2 * L.margin - (n - 1) * L.gap) / n)
            for i, item in ipairs(row) do
                local ix = x + L.margin + (i - 1) * (iw + L.gap)
                if item.label then
                    text(bb, item.t, ix, ry, iw, L.row_h, L.font, black, true)
                elseif item.color then
                    box(bb, ix, ry, iw, L.row_h, canvas.color(item.color), item.on and black or gray(0x88), scale(9))
                    if item.on then bb:paintRect(ix + floor(iw / 2) - scale(4), ry + floor(L.row_h / 2) - scale(4), scale(8), scale(8), white) end
                    hit(ix, ry, iw, L.row_h, item.f)
                else
                    local on = item.on
                    box(bb, ix, ry, iw, L.row_h, on and black or white, black, scale(10))
                    text(bb, item.t, ix + scale(2), ry, iw - scale(4), L.row_h, L.font, on and white or black, true)
                    hit(ix, ry, iw, L.row_h, item.f)
                end
            end
        end
    end
end

---------------------------------------------------------------------------
-- Eingaben
---------------------------------------------------------------------------
function Pane:onTapBlender(_, ges)
    local p = ges and ges.pos
    if not p then return false end
    for i = #self.hits, 1, -1 do
        local h = self.hits[i]
        if p.x >= h.x and p.x < h.x + h.w and p.y >= h.y and p.y < h.y + h.h then
            local ok, err = pcall(h.fn)
            if not ok then logger.warn("AppDock Blender: button failed", err) end
            return true
        end
    end
    local vp = self.vp
    if vp and p.x >= vp.x and p.x < vp.x + vp.w and p.y >= vp.y and p.y < vp.y + vp.h - scale(30) then
        local pick = Core.pick(self.tris, p.x, p.y)
        S.scene.sel = pick
        S.msg = nil
        self:redraw("ui")
        return true
    end
    return false
end

local function inViewport(self, pos)
    local vp = self.vp
    return vp and pos and pos.x >= vp.x and pos.x < vp.x + vp.w and pos.y >= vp.y and pos.y < vp.y + vp.h
end

function Pane:onPanBlender(_, ges)
    if not ges then return false end
    local start = ges.start_pos or ges.pos
    local pos = ges.pos
    if ges.start_pos and ges.relative then pos = { x = ges.start_pos.x + ges.relative.x, y = ges.start_pos.y + ges.relative.y } end
    if not pos then return false end
    local scene = S.scene
    if not self.drag then
        if not inViewport(self, start) then return false end
        local mode = "orbit"
        if S.tab == "edit" and scene.sel and Core.pick(self.tris, start.x, start.y) == scene.sel then
            mode = "grab"
            snap()
        end
        self.drag = { mode = mode, x = start.x, y = start.y, t = 0 }
        if S.playing then S.playing = false end
    end
    local d = self.drag
    local dx, dy = pos.x - d.x, pos.y - d.y
    d.x, d.y = pos.x, pos.y
    if d.mode == "orbit" then
        local cam = scene.cam
        cam.yaw = cam.yaw - dx * 0.4
        cam.pitch = max(-85, min(85, cam.pitch + dy * 0.4))
    else
        local obj = selected()
        if obj then
            local field = obj[FIELD[S.tool]]
            local a = S.axis == 0 and 1 or S.axis
            local c = Core.camera(scene, self.vp)
            if S.tool == "move" then
                local k = scene.cam.dist / c.focal
                local amount = (a == 3) and (-dy * k) or (dx * k * (c.r[a] >= 0 and 1 or -1))
                field[a] = round3(field[a] + amount)
            elseif S.tool == "rotate" then
                field[a] = round3(field[a] + (a == 3 and dx or -dy * (c.r[1] >= 0 and 1 or -1)) * 0.5)
            else
                local amount = dx * 0.01
                if S.axis == 0 then for i = 1, 3 do field[i] = max(0.05, round3(field[i] + amount)) end
                else field[a] = max(0.05, round3(field[a] + amount)) end
            end
        end
    end
    local t = now()
    if t - d.t >= 0.12 then
        d.t = t
        self:redraw("fast", self:viewportRegion())
    end
    return true
end

function Pane:onPanReleaseBlender()
    if not self.drag then return false end
    local was_grab = self.drag.mode == "grab"
    self.drag = nil
    if was_grab then autosave() end
    self:redraw("ui")
    return true
end

function Pane:onPinchBlender()
    S.scene.cam.dist = min(40, S.scene.cam.dist * 1.25)
    self:redraw("ui")
    return true
end

function Pane:onSpreadBlender()
    S.scene.cam.dist = max(2, S.scene.cam.dist / 1.25)
    self:redraw("ui")
    return true
end

---------------------------------------------------------------------------
-- DApp-Vertrag
---------------------------------------------------------------------------
function M.buildPane(_self, _instance, context)
    local dim = type(context) == "table" and type(context.dimen) == "table" and context.dimen or nil
    local w = dim and tonumber(dim.w) or Screen:getWidth()
    local h = dim and tonumber(dim.h) or Screen:getHeight()
    return Pane:new{ dimen = Geom:new{ x = 0, y = 0, w = w, h = h }, context = context }
end

function M.close()
    S.playing = false
    if S.runner then pcall(UIManager.unschedule, UIManager, S.runner) end
    S.pane = nil
    autosave()
end

M._test = { S = S, Pane = Pane, Core = Core }

return M
