--[[--
AppDock InkHelp: swipe in from the left edge inside an app and an ink drop
oozes out of the edge, detaches and becomes a ball with a "?". Tapping the
ball opens a speech bubble with a short help text about the current page.
Tap anywhere else (or swipe from the left again / Back) to dismiss.
Only the fast E-Ink colors are used (black, white, magenta).
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local ok_anim, Anim = pcall(require, "appdock_anim")

local Screen = Device.screen
local BLACK, WHITE = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE
local PURPLE = Blitbuffer.ColorRGB32(255, 0, 255, 255)

local M = {}

-- Help texts ------------------------------------------------------------------
-- A DApp definition may bring its own `help` (string, {de=, en=} or function(instance)).
local HELP = {
    web_browser = { de = "Adresse oben eingeben oder einen Link antippen. Mit Wischen scrollst du, mit dem Zurück-Pfeil gehst du eine Seite zurück.",
        en = "Type an address at the top or tap a link. Swipe to scroll, use the back arrow to go to the previous page." },
    file_manager = { de = "Tippe einen Ordner zum Öffnen oder eine Datei zum Starten. Lange drücken öffnet weitere Aktionen wie Kopieren oder Löschen.",
        en = "Tap a folder to open it or a file to launch it. Hold an entry for more actions such as copy or delete." },
    app_store = { de = "Hier findest du zusätzliche Apps. Tippe eine App für Details und dann auf Installieren.",
        en = "Browse extra apps here. Tap an app for details, then tap Install." },
    youtube = { de = "Suche oben nach Videos und tippe eines zum Abspielen an. Wische nach unten, um den Feed zu aktualisieren.",
        en = "Search for videos at the top and tap one to play it. Pull down to refresh the feed." },
    youtube_shorts = { de = "Wische nach oben für das nächste Kurzvideo, nach unten für das vorherige.",
        en = "Swipe up for the next short, down for the previous one." },
    youtube_music = { de = "Suche Titel, tippe einen zum Abspielen. Die Steuerung unten pausiert oder springt zum nächsten Titel.",
        en = "Search for tracks and tap one to play. The controls at the bottom pause or skip." },
    reddit = { de = "Tippe einen Beitrag, um ihn mit Kommentaren zu lesen. Oben wechselst du den Subreddit.",
        en = "Tap a post to read it with its comments. Switch subreddit at the top." },
    draw = { de = "Zeichne mit Finger oder Stift. Werkzeugleiste: Stift, Radierer, Farbe und Seiten. Zwei Finger wischen macht rückgängig.",
        en = "Draw with finger or stylus. The toolbar has pen, eraser, color and pages. A two-finger swipe undoes." },
    music_player = { de = "Tippe einen Titel, ein Album oder einen Künstler. Im Player wischst du das Cover für den nächsten oder vorigen Titel und tippst auf die Leiste zum Spulen.",
        en = "Tap a track, album or artist. In the player swipe the cover for next or previous and tap the bar to seek." },
    gallery = { de = "Tippe ein Album, dann ein Foto. Wische zum Blättern, nach unten zum Schließen, nach oben für ein Favoriten-Herz. ▶ startet die Diashow (lange drücken: Zeit).",
        en = "Tap an album, then a photo. Swipe to browse, down to close, up for a favorite heart. ▶ starts the slideshow (hold: timing)." },
    blender = { de = "Tippe auf ein Objekt, um es auszuwählen. Wische zum Drehen der Ansicht; unten Objekte, Material, Licht, Animation und Dateien.",
        en = "Tap an object to select it. Swipe to orbit the view; objects, material, light, animation and files are in the bar below." },
    doom = { de = "Steuere mit den Tasten auf dem Bildschirm. Zurück beendet das Spiel.",
        en = "Use the on-screen buttons to play. Back quits the game." },
    dguard = { de = "Zeigt den Schutzstatus deiner DApps. Tippe einen Eintrag, um Rechte zu ändern.",
        en = "Shows the protection status of your DApps. Tap an entry to change its permissions." },
    shortcuts = { de = "Tippe eine Kachel zum Starten, ••• zum Bearbeiten. Unter Automation läuft ein Kurzbefehl von selbst, unter InkTools kommt er ins Stift-Menü.",
        en = "Tap a tile to run it, ••• to edit. Automation runs a shortcut by itself, InkTools puts it into the pen menu." },
    settings = { de = "Tippe eine Kategorie, um Einstellungen zu ändern. Oben kannst du nach Einstellungen suchen.",
        en = "Tap a category to change settings. Use the search at the top to find a setting." },
    analog_clock = { de = "Zeigt die aktuelle Uhrzeit. Tippe, um die Anzeige zu wechseln.",
        en = "Shows the current time. Tap to change the display." },
    help = { de = "Offline-Hilfe zu AppDock. Suche oben nach einem Stichwort oder tippe ein Kapitel an.",
        en = "Offline AppDock help. Search for a keyword at the top or tap a chapter." },
    dockai = { de = "Stelle eine Frage oder gib einen Auftrag ein und sende ihn ab. Die Antwort erscheint darunter.",
        en = "Type a question or request and send it. The answer appears below." },
}
-- InkUI Manager: the text follows the page that is open (instance.inkmgr.page).
local INKUI_PAGES = {
    home = { de = "Hier gestaltest du AppDock. Tippe eine Kachel, um Themes, Formen, Effekte, Hintergrundbild, Logos, Leuchten oder Animationen einzustellen.",
        en = "This is where you style AppDock. Tap a tile to change themes, shapes, effects, wallpaper, logos, glow or animations." },
    themes = { de = "Tippe ein Theme, um es zu aktivieren. Mit dem Hell/Dunkel-Schalter wechselst du den Nachtmodus. Installierte Store-Designs findest du hier ebenfalls.",
        en = "Tap a theme to activate it. The light/dark switch toggles night mode. Installed Store designs are listed here too." },
    shapes = { de = "Wähle, ob App-Logos abgerundet oder kreisförmig sind, und stelle den Abstand der Apps ein. Darunter bekommen App-Plättchen, Info- und Widget-Karten eine eigene Form oder folgen dem Theme.",
        en = "Choose rounded or circular app logos and set the spacing between apps. Below, app plates, info cards and widget cards get their own shape or follow the theme." },
    effects = { de = "Karten-Effekte (Cyber) stehen auf Auto, An oder Aus. Dazu kommen schwarze Umrandungen um alle Bedienelemente. „Karten-Stil zurücksetzen“ stellt die Standardform wieder her.",
        en = "Card effects (Cyber) can be Auto, On or Off. Black outlines add frames around all controls. “Reset card style” restores the default shapes." },
    wallpaper = { de = "Schalte das Hintergrundbild ein, wähle ein Bild und stelle die Deckkraft ein. Optional wechseln Bilder aus einem Ordner automatisch nach Zeit. Ohne eigenes Bild zeigt das Theme sein Standardbild.",
        en = "Switch the wallpaper on, pick a picture and set its opacity. Pictures from a folder can also change automatically over time. Without a picture of your own the theme shows its default one." },
    logos = { de = "Wähle den Logo-Satz für deine App-Kacheln: Standard, das bunte Cinnamon-Set oder Buchstaben.",
        en = "Pick the logo set for your app tiles: Standard, the colorful Cinnamon set, or letters." },
    glow = { de = "Stelle das Leuchten der Logos auf Aus, Sanft oder Stark.",
        en = "Set the glow of the logos to Off, Soft or Strong." },
    anim = { de = "Schalte Animationen ein oder aus und wähle das Tempo: langsam, normal oder schnell. Im Stromsparmodus bleiben sie aus.",
        en = "Turn animations on or off and choose the speed: slow, normal or fast. They stay off in power saving mode." },
}

local PLUGIN_HOST = {
    de = "Diese App zeigt die Aktionen eines KOReader-Plugins. Tippe eine Aktion, um sie auszuführen. Zurück schließt zuerst das Plugin-Fenster, dann die App. (Beta)",
    en = "This app lists the actions of a KOReader plugin. Tap an action to run it. Back closes the plugin window first, then the app. (Beta)",
}

local DEFAULT = {
    de = "Tippe auf Elemente, um sie zu öffnen. Wische vom rechten Rand oder nutze Zurück, um die App zu verlassen.",
    en = "Tap items to open them. Swipe from the right edge or use Back to leave the app.",
}

local function language()
    local lang = _G.G_reader_settings and _G.G_reader_settings.readSetting and _G.G_reader_settings:readSetting("language")
    return (type(lang) == "string" and lang:sub(1, 2) == "de") and "de" or "en"
end

function M.helpFor(id, definition, instance)
    local lang = language()
    local custom = definition and definition.help
    if type(custom) == "function" then
        local ok, value = pcall(custom, instance)
        custom = ok and value or nil
    end
    if type(custom) == "table" then custom = custom[lang] or custom.en end
    if type(custom) == "string" and custom ~= "" then return custom end
    if id == "inkui_manager" and instance then
        local page = instance.inkmgr and instance.inkmgr.page
        local entry = INKUI_PAGES[page] or INKUI_PAGES.home
        return entry[lang] or entry.en
    end
    if type(id) == "string" and id:sub(1, 12) == "plugin_host:" then return PLUGIN_HOST[lang] end
    local entry = HELP[id]
    if entry and entry[lang] then return entry[lang] end
    -- No text for this app (e.g. a Store DApp without `help`): at least say what it is.
    local subtitle = definition and definition.subtitle
    if type(subtitle) == "string" and subtitle ~= "" then
        subtitle = subtitle:gsub("%s*%.+$", "")
        return subtitle .. ". " .. DEFAULT[lang]
    end
    return DEFAULT[lang]
end

-- Ink drawing -------------------------------------------------------------------
local function lerp(a, b, k) return a + (b - a) * math.max(0, math.min(1, k)) end

local function metrics()
    local R = Screen:scaleBySize(34)
    return { R = R, H = math.floor(R * 2.0), cxf = math.floor(R * 2.1), border = math.max(3, Screen:scaleBySize(3)) }
end

-- Shape parameters at animation time t (0..1).
local function params(t, m)
    local R, H = m.R, m.H
    if t < .25 then
        local k = t / .25
        return { A = lerp(R * .12, R * .45, k), H = H * .8, th = 0, cx = 0, r = 0 }
    elseif t < .5 then
        local k = (t - .25) / .25
        return { A = lerp(R * .45, R * 1.0, k), H = lerp(H * .8, H, k), th = 0, cx = 0, r = 0 }
    elseif t < .75 then
        local k = (t - .5) / .25
        return { A = lerp(R * 1.0, R * .8, k), H = H, th = lerp(R * 1.5, R * .55, k),
                 cx = lerp(R * .9, R * 1.5, k), r = lerp(R * .45, R, k) }
    end
    local k = (t - .75) / .25
    return { A = lerp(R * .8, 0, math.min(1, k * 1.6)), H = H, th = lerp(R * .55, 0, math.min(1, k * 2.2)),
             cx = lerp(R * 1.5, m.cxf, k), r = R }
end

local function row(bb, x0, x1, y, color)
    x0, x1 = math.floor(x0), math.floor(x1)
    if x1 > x0 then bb:paintRect(x0, y, x1 - x0, 1, color) end
end

local function hatch(bb, x0, x1, y)
    x0, x1 = math.floor(x0), math.floor(x1)
    local x = x0 + ((9 - ((x0 + y) % 9)) % 9)
    while x < x1 do
        bb:paintRect(x, y, math.min(3, x1 - x), 1, PURPLE)
        x = x + 9
    end
end

-- Segments (ink extent) of one scanline `dy` for shape p shrunk by `inset`.
local function segments(p, dy, inset)
    local out = {}
    local H = p.H - inset
    if p.A - inset > 0 and H > 0 and math.abs(dy) < H then
        local w = (p.A - inset) * (1 - (dy / H) ^ 2) ^ 1.5
        if w > 0 then out[#out + 1] = { 0, w, true } end
    end
    if p.th > 0 and math.abs(dy) < p.th / 2 - inset then out[#out + 1] = { 0, p.cx, false } end
    local r = p.r - inset
    if r > 0 and math.abs(dy) < r then
        local s = math.sqrt(r * r - dy * dy)
        out[#out + 1] = { p.cx - s, p.cx + s, true }
    end
    return out
end

local function drawBlob(bb, p, m, cy)
    local reach = math.ceil(math.max(p.H, p.r, p.th / 2))
    for dy = -reach, reach do
        for _, s in ipairs(segments(p, dy, 0)) do row(bb, s[1], s[2], cy + dy, BLACK) end
    end
    for dy = -reach, reach do
        for _, s in ipairs(segments(p, dy, m.border)) do
            row(bb, s[1], s[2], cy + dy, WHITE)
            if s[3] and dy % 2 == 0 and s[2] > s[1] then
                hatch(bb, lerp(s[1], s[2], .5), s[2], cy + dy)
            end
        end
    end
end

local function drawQuestion(bb, m, cy)
    local tw = TextWidget:new{ text = "?", face = Font:getFace("cfont", math.floor(m.R * 1.1)), bold = true, fgcolor = BLACK }
    local size = tw:getSize()
    tw:paintTo(bb, math.floor(m.cxf - size.w / 2), math.floor(cy - size.h / 2))
    tw:free()
end

local function drawBall(bb, m, cy)
    drawBlob(bb, { A = 0, H = m.H, th = 0, cx = m.cxf, r = m.R }, m, cy)
    drawQuestion(bb, m, cy)
end

-- The pen button (appdock_pen) mirrors exactly this drop to the right edge.
M.shape = { metrics = metrics, params = params, drawBlob = drawBlob }

-- Persistent widget: ball, optionally with speech bubble -------------------------
local InkHelp = InputContainer:extend{ name = "AppDockInkHelp" }

function InkHelp:init()
    self.m = metrics()
    local m, sw, sh = self.m, Screen:getWidth(), Screen:getHeight()
    local pad = Screen:scaleBySize(14)
    local gap = Screen:scaleBySize(14)
    self.bx = m.cxf + m.R + gap
    self.bw = math.min(sw - self.bx - Screen:scaleBySize(12), Screen:scaleBySize(340))
    self.title_w = TextWidget:new{ text = self.title or "", face = Font:getFace("cfont", 20), bold = true, fgcolor = BLACK, max_width = self.bw - 2 * pad }
    self.text_w = TextBoxWidget:new{ text = self.text or "", face = Font:getFace("cfont", 20), width = self.bw - 2 * pad, fgcolor = BLACK }
    self.pad = pad
    self.bh = self.title_w:getSize().h + Screen:scaleBySize(6) + self.text_w:getSize().h + 2 * pad
    self.by = math.max(Screen:scaleBySize(8), math.min(sh - self.bh - Screen:scaleBySize(8), self.cy - math.floor(self.bh / 2)))
    local top = math.min(self.by, self.cy - m.H)
    local bottom = math.max(self.by + self.bh, self.cy + m.H)
    self.dimen = Geom:new{ x = 0, y = math.max(0, top), w = self.bx + self.bw + 2, h = bottom - math.max(0, top) }
    self.ges_events = {
        TapInk = { GestureRange:new{ ges = "tap", range = function() return Geom:new{ x = 0, y = 0, w = sw, h = sh } end } },
        SwipeInk = { GestureRange:new{ ges = "swipe", range = function() return Geom:new{ x = 0, y = 0, w = sw, h = sh } end } },
        HoldInk = { GestureRange:new{ ges = "hold", range = function() return Geom:new{ x = 0, y = 0, w = sw, h = sh } end } },
    }
    if Device:hasKeys() then self.key_events = { CloseInk = { { "Back" } } } end
end

function InkHelp:_ballRect()
    local m = self.m
    return Geom:new{ x = 0, y = self.cy - m.H, w = m.cxf + m.R + 2, h = 2 * m.H }
end

function InkHelp:paintTo(bb)
    local m = self.m
    drawBall(bb, m, self.cy)
    if not self.open then return end
    local b = m.border
    -- tail pointing at the ball
    local tail = Screen:scaleBySize(16)
    for dy = -tail, tail do
        local w = tail - math.abs(dy)
        row(bb, self.bx - w - 1, self.bx + b, self.cy + dy, BLACK)
    end
    bb:paintRoundedRect(self.bx, self.by, self.bw, self.bh, BLACK, Screen:scaleBySize(14))
    bb:paintRoundedRect(self.bx + b, self.by + b, self.bw - 2 * b, self.bh - 2 * b, WHITE, Screen:scaleBySize(11))
    for dy = -tail + b, tail - b do
        local w = tail - math.abs(dy) - b
        row(bb, self.bx - w, self.bx + b + 1, self.cy + dy, WHITE)
    end
    local x, y = self.bx + self.pad, self.by + self.pad
    self.title_w:paintTo(bb, x, y)
    self.text_w:paintTo(bb, x, y + self.title_w:getSize().h + Screen:scaleBySize(6))
end

function InkHelp:dismiss()
    UIManager:close(self, "ui", self.dimen)
end

function InkHelp:onCloseWidget()
    if M._active == self then M._active = nil end
    if self.title_w then self.title_w:free(); self.title_w = nil end
    if self.text_w then self.text_w:free(); self.text_w = nil end
end

function InkHelp:onTapInk(_, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    local m = self.m
    local dx, dy = pos.x - m.cxf, pos.y - self.cy
    if dx * dx + dy * dy <= (m.R * 1.4) ^ 2 then
        -- Toggle the bubble. Closing and re-showing keeps the screen below clean.
        local was_open = self.open
        local fresh = InkHelp:new{ cy = self.cy, title = self.title, text = self.text, open = not was_open }
        UIManager:close(self, "ui", self.dimen)
        M._active = fresh
        UIManager:show(fresh, "ui", fresh.dimen)
        return true
    end
    if self.open and pos.x >= self.bx and pos.x < self.bx + self.bw and pos.y >= self.by and pos.y < self.by + self.bh then
        return true
    end
    self:dismiss()
    return true
end
function InkHelp:onSwipeInk() self:dismiss(); return true end
function InkHelp:onHoldInk() self:dismiss(); return true end
function InkHelp:onCloseInk() self:dismiss(); return true end

-- Entry point ---------------------------------------------------------------------
-- opts: id, title, definition, instance, appdock, start_y
function M.show(opts)
    opts = opts or {}
    if M._active then
        M._active:dismiss()
        return true
    end
    local m = metrics()
    local sh = Screen:getHeight()
    local margin = m.H + Screen:scaleBySize(70)
    local cy = math.max(margin, math.min(sh - margin, math.floor(tonumber(opts.start_y) or sh / 2)))
    local title = opts.title or ""
    local text = M.helpFor(opts.id, opts.definition, opts.instance)
    local function present()
        local widget = InkHelp:new{ cy = cy, title = title, text = text, open = false }
        M._active = widget
        UIManager:show(widget, "fast", widget:_ballRect())
    end
    local rect = { x = 0, y = cy - m.H - 4, w = m.cxf + m.R + 8, h = 2 * m.H + 8 }
    if ok_anim and Anim.enabled(opts.appdock) then
        local base = Anim.capture(rect)
        if base then
            Anim.run{
                region = rect, frames = 12, interval = 0.04, ease = function(t) return t end,
                draw = function(bb, t)
                    Anim.blit(bb, base, base.x, base.y, rect)
                    drawBlob(bb, params(t, m), m, cy)
                    if t >= .97 then drawQuestion(bb, m, cy) end
                end,
                done = present,
                cleanup = function() Anim.free(base) end,
            }
            return true
        end
    end
    present()
    return true
end

return M
