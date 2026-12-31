--[[--
The reading pet's corner on the first home page: a pixel bookshelf, a lamp,
the pet with a speech bubble and a quote of the day below.
]]
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Color = require("appdock_color")
local Pet = require("appdock_pet")

local Screen = Device.screen
local floor, max, min = math.floor, math.max, math.min
local function S(v) return Screen:scaleBySize(v) end

local Scene = {}

function Scene.height(compact) return compact and S(96) or S(132) end

-- All from books long in the public domain.
local QUOTES = {
    { "It was the best of times, it was the worst of times.", "Charles Dickens, A Tale of Two Cities" },
    { "Call me Ishmael.", "Herman Melville, Moby-Dick" },
    { "All happy families are alike.", "Leo Tolstoy, Anna Karenina" },
    { "I am no bird; and no net ensnares me.", "Charlotte Brontë, Jane Eyre" },
    { "We're all mad here.", "Lewis Carroll, Alice's Adventures in Wonderland" },
    { "There is no charm equal to tenderness of heart.", "Jane Austen, Emma" },
    { "To be, or not to be, that is the question.", "William Shakespeare, Hamlet" },
}
local QUOTES_DE = {
    { "Zwei Seelen wohnen, ach! in meiner Brust.", "Goethe, Faust" },
    { "Jedem Anfang wohnt ein Zauber inne.", "Hermann Hesse, Stufen" },
    { "Der Mensch ist nur da ganz Mensch, wo er spielt.", "Friedrich Schiller" },
    { "Sapere aude! Habe Mut, dich deines Verstandes zu bedienen.", "Immanuel Kant" },
    { "Was man schwarz auf weiß besitzt, kann man getrost nach Hause tragen.", "Goethe, Faust" },
}
-- "Stufen" (1941) is still protected, so it is not used.
table.remove(QUOTES_DE, 2)

function Scene.quote(appdock, day)
    local list = appdock.settings.language == "de" and QUOTES_DE or QUOTES
    day = day or tonumber(os.date("%j")) or 1
    return list[day % #list + 1]
end

-- What the pet says: lines for its mood plus lines that always fit.
local SAY = {
    de = {
        happy = { "Toll gelesen!", "Was für ein Kapitel!", "Ich bin pappsatt!", "Du bist mein Held!", "Weiter so!" },
        sad = { "Ich hab dich vermisst.", "So still ohne dich …", "Nur eine Seite?", "Bist du noch da?" },
        sleepy = { "Psst … ich döse.", "Zzz … Drachen …", "Gute Nacht!", "Noch ein Traum …" },
        reading = { "Noch ein Kapitel?", "Und dann? Und dann?", "Nicht spoilern!", "Fast geschafft!" },
        waiting = { "Ein Buch wartet!", "Liest du mit mir?", "Mir ist langweilig.", "Was lesen wir heute?", "Ich habe Lesehunger!" },
        any = { "Hallo du!", "Eselsohren? Niemals!", "Tee und ein Buch?", "Ich rieche Papier.", "Lesezeichen nicht vergessen!",
            "Mein Lieblingswort: Ende. Oder nicht?", "Du siehst klug aus.", "Kennst du den Schluss?" },
    },
    en = {
        happy = { "Great reading!", "What a chapter!", "I am so full!", "You are my hero!", "Keep it up!" },
        sad = { "I missed you.", "So quiet without you …", "Just one page?", "Are you there?" },
        sleepy = { "Shh … dozing.", "Zzz … dragons …", "Good night!", "One more dream …" },
        reading = { "One more chapter?", "And then? And then?", "No spoilers!", "Almost there!" },
        waiting = { "A new book awaits!", "Read with me?", "I am bored.", "What are we reading?", "Hungry for a story!" },
        any = { "Hello you!", "Dog ears? Never!", "Tea and a book?", "I smell paper.", "Don't forget the bookmark!",
            "Plot twist incoming?", "You look clever.", "Do you know the ending?" },
    },
}

-- `turn` changes every ten minutes and with every tap on the bubble.
function Scene.turn(extra) return math.floor(os.time() / 600) + (extra or 0) end

function Scene.message(appdock, status, turn)
    local de = appdock.settings.language == "de"
    local set = SAY[de and "de" or "en"]
    local key = (status.mood == "sleepy" or status.mood == "happy" or status.mood == "sad") and status.mood
        or (status.today_min > 0 and "reading" or "waiting")
    local lines = {}
    for _, group in ipairs({ set[key], set.any }) do
        for _, l in ipairs(group) do lines[#lines + 1] = l end
    end
    local title = lines[(turn or Scene.turn()) % #lines + 1]
    local goal = Pet.GOAL_MINUTES
    local body = de and string.format("Heute %d/%d Min. · Serie %d Tage", status.today_min, goal, status.streak)
        or string.format("Today %d/%d min · %d-day streak", status.today_min, goal, status.streak)
    return title, body
end

local ART = {
    shelf = {
        ".....GG.GG.....",
        "....GGGGGGG....",
        ".....GGGGG.....",
        "......TTT......",
        "KKKKKKKKKKKKKKK",
        "KWWWWWWWWWWWWWK",
        "KWKKKKKKKKKKKWK",
        "KWKRKBKGKKYKKWK",
        "KWKRKBKGKRYKBWK",
        "KWKRKBKGKRYKBWK",
        "KWKKKKKKKKKKKWK",
        "KWWWWWWWWWWWWWK",
        "KWKKKKKKKKKKKWK",
        "KWKBKYYKRKGKKWK",
        "KWKBKYYKRKGKRWK",
        "KWKBKYYKRKGKRWK",
        "KWKKKKKKKKKKKWK",
        "KWWWWWWWWWWWWWK",
        "KKKKKKKKKKKKKKK",
        "KK...........KK",
    },
    lamp = {
        "...KKKKK...",
        "..KYYYYYK..",
        "..KYYYYYK..",
        ".KYYYYYYYK.",
        "KYYYYYYYYYK",
        "KKKKKKKKKKK",
        ".....K..K..",
        ".....K..Y..",
        ".....K.....",
        "....KWK....",
        "....KWK....",
        ".....K.....",
        "...KKKKK...",
        "..KWWWWWK..",
        ".KKKKKKKKK.",
    },
    tree = {
        ".....GGGGG.....",
        "...GGGGGGGGG...",
        "..GGGGRGGGGGG..",
        ".GGGGGGGGGRGGG.",
        ".GGRGGGGGGGGGG.",
        "GGGGGGGGGGGGGGG",
        "GGGGGGGRGGGGGGG",
        ".GGGGGGGGGGRGG.",
        ".GGGRGGGGGGGGG.",
        "..GGGGGGGGGGG..",
        "...GGGGGGGGG...",
        "......WWW......",
        "......WWW......",
        "......WWW......",
        "......WWW......",
        "......WWW......",
        ".....WWWWW.....",
        "GGGGGGGGGGGGGGG",
    },
    flower = {
        "....RRR....",
        "...RRRRR...",
        "..RRYYYRR..",
        "..RRYYYRR..",
        "...RRRRR...",
        "....RRR....",
        ".....G.....",
        ".GG..G.....",
        "..GG.G.....",
        "...GGG..GG.",
        ".....G.GG..",
        ".....GGG...",
        "...TTTTTTT.",
        "....TTTTT..",
        "....TTTTT..",
    },
    window = {
        "KKKKKKKKKKKKKKK",
        "KNNNNNNKNNNNNNK",
        "KNNYYNNKNNNNNNK",
        "KNYYNNNKNNNYNNK",
        "KNYYNNNKNNNNNNK",
        "KNNYYNNKNNNNNNK",
        "KNNNNNNKNNNNNNK",
        "KKKKKKKKKKKKKKK",
        "KNNNNNNKNNNNNNK",
        "KNNNYNNKNNNNNNK",
        "KNNNNNNKNNNNYNK",
        "KNNNNNNKNNNNNNK",
        "KKKKKKKKKKKKKKK",
        "WWWWWWWWWWWWWWW",
    },
    candle = {
        ".....Y.....",
        "....YYY....",
        "....YRY....",
        ".....K.....",
        "....WWW....",
        "....WWW....",
        "....WWW....",
        "....WWW....",
        "....WWW....",
        "..KKKKKKK..",
        "...KYYYK...",
        "....KKK....",
    },
    palm = {
        "...GGG...GGG...",
        ".GGGGGG.GGGGGG.",
        "GGG..GGGGG..GGG",
        "G...GGGGGGG...G",
        "...GG.TTT.GG...",
        "..GG..WW...GG..",
        "..G...WW....G..",
        ".......WW......",
        ".......WW......",
        ".......WW......",
        "........WW.....",
        "........WW.....",
        "........WW.....",
        ".......WWW.....",
        "...YYYYYYYYY...",
        ".YYYYYYYYYYYYY.",
        "YYYYYYYYYYYYYYY",
    },
    umbrella = {
        ".....K.....",
        "...RRWRR...",
        ".RRRWWWRRR.",
        "RRRWWWWWRRR",
        "RRWWWWWWWRR",
        ".....K.....",
        ".....K.....",
        ".....K.....",
        ".....K.....",
        ".....K.....",
        ".....K.....",
        "...YYKYY...",
        "YYYYYYYYYYY",
    },
    rocket = {
        ".......K.......",
        "......KWK......",
        ".....KWWWK.....",
        ".....KWBWK.....",
        "....KWBBBWK....",
        "....KWWBWWK....",
        "....KWWWWWK....",
        "....KWWWWWK....",
        "...RKWWWWWKR...",
        "..RRKWWWWWKRR..",
        ".RRRKKKKKKKRRR.",
        ".RR..TYYYT..RR.",
        "......TYT......",
        ".......T.......",
    },
    planet = {
        "...TTTT....",
        "..TTTTTT...",
        ".TTYTTTTT.Y",
        ".TTTTTTTYY.",
        ".TTTTTYYTT.",
        ".TTTYYTTTT.",
        ".YYYTTTTTT.",
        "Y.TTTTTTT..",
        "...TTTT....",
        "...........",
        ".....Y.....",
        "....YYY....",
        ".....Y.....",
    },
    machine = {
        "KKKKKKKKKKKKK..",
        "KRRRRRRRRRRRK..",
        "KRKKKRRRYRYRK..",
        "KRKWKRRRRRRRK..",
        "KRKKKRRRRRRRK..",
        "KRRRRRRRRRRRK..",
        "KKKKKKKKKKKKK..",
        "KRK..KKK..KRK..",
        "KRK...K...KRK..",
        "KRK..WWW..KRK..",
        "KRK..WWW..KRK..",
        "KRKKKKKKKKKRK..",
        "KRRRRRRRRRRRK..",
        "KKKKKKKKKKKKK..",
    },
    cup = {
        "...W..W....",
        "....W..W...",
        "...W..W....",
        "...........",
        ".KKKKKKK...",
        ".KBBBBBKKK.",
        ".KBBBBBK.K.",
        ".KBBBBBKKK.",
        "..KBBBK....",
        "KKKKKKKKK..",
        "....KK.....",
        "....KK.....",
        "..KKKKKK...",
    },
}

-- Where the pet lives: left and right picture, the card's tint and ground.
Scene.PLACES = {
    { id = "library", left = "shelf", right = "lamp", tint = { 255, 255, 255 } },
    { id = "garden", left = "tree", right = "flower", tint = { 228, 244, 255 }, ground = { 120, 180, 90 } },
    { id = "night", left = "window", right = "candle", tint = { 232, 228, 248 }, ground = { 150, 120, 170 } },
    { id = "beach", left = "palm", right = "umbrella", tint = { 222, 244, 250 }, ground = { 242, 214, 140 } },
    { id = "space", left = "rocket", right = "planet", tint = { 222, 222, 242 }, ground = { 130, 130, 160 } },
    { id = "cafe", left = "machine", right = "cup", tint = { 250, 238, 220 }, ground = { 185, 128, 82 } },
}

-- A new place every hour (and with every tap on the furniture); at night it
-- is the bedroom window.
function Scene.place(mood, extra)
    if mood == "sleepy" and (extra or 0) == 0 then return Scene.PLACES[3] end
    return Scene.PLACES[(math.floor(os.time() / 3600) + (extra or 0)) % #Scene.PLACES + 1]
end

local INKS = {
    K = { 62, 40, 30 }, W = { 185, 128, 82 }, G = { 96, 150, 80 }, T = { 196, 110, 70 },
    R = { 200, 72, 62 }, B = { 70, 112, 180 }, Y = { 242, 194, 78 }, N = { 52, 56, 110 },
}

local function paintArt(bb, art, x, y, cell, colored)
    for row, str in ipairs(art) do
        for col = 1, #str do
            local c = INKS[str:sub(col, col)]
            if c then
                Color.paintRect(bb, x + (col - 1) * cell, y + (row - 1) * cell, cell, cell,
                    Color.make(c[1], c[2], c[3], colored), colored)
            end
        end
    end
    return #art[1] * cell, #art * cell
end

-- Box with stepped (pixel) corners.
local function pixelBox(bb, x, y, w, h, t, colored)
    local ink, paper = Color.make(52, 40, 36, colored), Color.make(255, 255, 255, colored)
    Color.paintRect(bb, x + t, y, w - 2 * t, h, ink, colored)
    Color.paintRect(bb, x, y + t, w, h - 2 * t, ink, colored)
    Color.paintRect(bb, x + t, y + t, w - 2 * t, h - 2 * t, paper, colored)
end

local Widget = InputContainer:extend{ appdock = nil, width = 0, height = 0, floor_line = false }

function Widget:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.ges_events = { TapScene = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } } }
end

function Widget:getSize() return self.dimen end

local function text(bb, str, x, y, size, max_w, color, bold, face)
    local t = TextWidget:new{ text = str, face = Font:getFace(face or "smallinfofont", size), bold = bold,
        fgcolor = color, max_width = max_w, padding = 0 }
    local s = t:getSize()
    if x then t:paintTo(bb, x, y) end
    t:free()
    return s.w, s.h
end

function Widget:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local appdock, w, h = self.appdock, self.width, self.height
    local colored = Color.isColor()
    local status = Pet.status(appdock)
    local place = Scene.place(status.mood, Scene.place_extra)
    local black = Blitbuffer.COLOR_BLACK
    -- No card behind the scene: everything stands on the bottom edge, which
    -- is the top of the widget below.
    local compact = h < Scene.height(false)
    local art_h = compact and h - S(12) or S(92)
    local bottom = y + h
    local cell = max(1, floor(art_h / #ART.shelf))
    local ax = x + S(10)
    if self.floor_line then
        Color.paintRect(bb, x, bottom - S(2), w, S(2), Color.make(150, 130, 120, colored), colored)
    end
    local left, right = ART[place.left], ART[place.right]
    local sh = #ART.shelf * cell
    local sw = 15 * cell
    paintArt(bb, left, ax, bottom - #left * cell, cell, colored)
    ax = ax + sw + S(4)
    local right_x = ax
    paintArt(bb, right, ax, bottom - #right * cell, cell, colored)
    ax = ax + 11 * cell + S(4)
    self.art_end = right_x + 11 * cell
    local cfg = Pet.config(appdock)
    local size = min(sh, floor(w * .22))
    Pet.paintSprite(bb, ax, bottom - size, size, cfg.species, status.mood, status.stage)
    if cfg.species == "owl" and status.mood ~= "sleepy" then
        -- Reading glasses, on the grid of the owl sprite (see appdock_pet).
        local factor = status.stage == "baby" and .8 or (status.stage == "young" and .9 or 1)
        local c = max(1, floor(size * factor / 20))
        local ox, oy = ax + floor((size - c * 20) / 2), bottom - c * 20
        local frame = Color.make(70, 86, 160, colored)
        for _, col in ipairs({ 4, 11 }) do
            Color.paintBorder(bb, ox + col * c, oy + 7 * c, 5 * c, 5 * c, max(1, floor(c * .7)), frame, colored)
        end
        Color.paintRect(bb, ox + 9 * c, oy + 9 * c, 2 * c, max(1, floor(c * .7)), frame, colored)
    end
    ax = ax + size + S(12)

    self.pet_end = ax - S(6)
    local bx, bw = ax, x + w - ax - S(10)
    if bw > S(90) then
        local by, bh = y + S(2), h - S(14)
        local edge = max(2, S(3))
        pixelBox(bb, bx, by, bw, bh, edge, colored)
        -- Tail pointing at the pet.
        for i = 1, 3 do
            Color.paintRect(bb, bx - i * edge, by + bh - S(34) + (i - 1) * edge, edge * 2, edge,
                Color.make(52, 40, 36, colored), colored)
        end
        local inner = bw - S(20)
        local function fit(str, size, smallest, bold, face)
            while size > smallest and text(bb, str, nil, nil, size, nil, black, bold, face) > inner do
                size = size - 1
            end
            return size
        end
        local function put(str, ty, size, bold, face)
            local _, th = text(bb, str, bx + S(10), ty, size, inner, black, bold, face)
            return ty + th
        end
        local title, body = Scene.message(appdock, status, Scene.turn(Scene.say_extra))
        local ty = put(title, by + S(8), fit(title, 17, 11, true, "infont"), true, "infont")
        ty = put(body, ty + S(3), fit(body, 13, 9, false, "infont"), false, "infont")
        -- The quote of the day lives in the same bubble, so it stays readable
        -- on any wallpaper.
        if not compact then
            local q = Scene.quote(appdock)
            local line = "„" .. q[1] .. "“"
            if appdock.settings.language ~= "de" then line = "“" .. q[1] .. "”" end
            Color.paintRect(bb, bx + S(10), ty + S(8), inner, max(1, S(1)),
                Color.make(185, 170, 160, colored), colored)
            ty = put(line, ty + S(14), fit(line, 14, 10), false)
            put("— " .. q[2], ty + S(2), 11, true)
        end
    end
end

-- Tap the furniture: another place. Tap the pet: its figures. Tap the bubble
-- or the quote: it says something else.
function Widget:onTapScene(_, ges)
    local px = ges and ges.pos and ges.pos.x
    if px and self.art_end and px < self.art_end then
        -- Start from the place on screen, also when the night overrode it.
        local shown = Scene.place(Pet.status(self.appdock).mood, Scene.place_extra)
        repeat Scene.place_extra = (Scene.place_extra or 0) + 1
        until Scene.place(nil, Scene.place_extra) ~= shown
    elseif px and self.pet_end and px < self.pet_end then
        Pet.showStatus(self.appdock)
        return true
    else
        Scene.say_extra = (Scene.say_extra or 0) + 1
    end
    UIManager:setDirty("all", "ui", self.dimen)
    return true
end

function Scene.build(opts) return Widget:new(opts) end

return Scene
