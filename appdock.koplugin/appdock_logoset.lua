--[[--
AppDock logo sets (InkUI Manager).

  standard  the bundled AppDock logos (appdock_logo.lua, unchanged)
  cinnamon  colorful glossy SVG logos (assets/logos/cinnamon/<kind>.svg), default
  letters   a colored plate with one letter per app

Also holds the glow behind logos and the animation speed. Values live in
settings.inkui = { logo_set, glow, anim_speed }.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")

local Screen = Device.screen
local LogoSet = {}

LogoSet.SETS = { "standard", "cinnamon", "letters" }
local GLOWS = { off = true, soft = true, strong = true }
local SPEEDS = { slow = 1.8, normal = 1, fast = .55 }

local MODULE_DIR = (debug.getinfo(1, "S").source:sub(2):match("(.*/)") or "")
local svg_cache = {}
local bound

local DEFAULT = { logo_set = "cinnamon", glow = "off", anim_speed = "normal" }
local scratch = { logo_set = "cinnamon", glow = "off", anim_speed = "normal" }

function LogoSet.bind(appdock) if appdock then bound = appdock end end

--- The live (normalized) settings table.
function LogoSet.config()
    local settings = bound and bound.settings
    if type(settings) ~= "table" then return scratch end
    if type(settings.inkui) ~= "table" then settings.inkui = {} end
    local c = settings.inkui
    local ok = false
    for _, id in ipairs(LogoSet.SETS) do if c.logo_set == id then ok = true end end
    if not ok then c.logo_set = DEFAULT.logo_set end
    if not GLOWS[c.glow] then c.glow = DEFAULT.glow end
    if not SPEEDS[c.anim_speed] then c.anim_speed = DEFAULT.anim_speed end
    return c
end

function LogoSet.current() return LogoSet.config().logo_set end
function LogoSet.glow() return LogoSet.config().glow end
function LogoSet.animFactor() return SPEEDS[LogoSet.config().anim_speed] or 1 end

--- Path of the Cinnamon SVG for a kind, or nil.
function LogoSet.svgPath(kind)
    local cached = svg_cache[kind]
    if cached ~= nil then return cached or nil end
    local path = MODULE_DIR .. "assets/logos/cinnamon/" .. tostring(kind) .. ".svg"
    local f = io.open(path, "rb")
    if f then f:close(); svg_cache[kind] = path; return path end
    svg_cache[kind] = false
    return nil
end

-- Base color and letter per app kind (also the glow color).
local TINTS = {
    analog_clock = { 47, 214, 195, "C" }, app_store = { 90, 120, 240, "A" }, appdock = { 110, 90, 240, "D" },
    display = { 240, 130, 60, "D" }, file_manager = { 245, 175, 40, "F" }, help = { 70, 160, 250, "?" },
    network = { 60, 200, 130, "N" }, other = { 120, 135, 160, "O" }, settings = { 100, 120, 160, "S" },
    web_browser = { 50, 140, 250, "W" }, archive = { 170, 110, 70, "A" }, bookmark = { 235, 70, 110, "B" },
    calendar = { 235, 70, 80, "K" }, camera = { 140, 90, 240, "C" }, chat = { 50, 195, 110, "C" },
    cloud = { 90, 170, 240, "C" }, code = { 50, 90, 120, "<" }, calculator = { 240, 130, 50, "=" },
    dictionary = { 190, 90, 70, "D" }, document = { 70, 130, 240, "D" }, download = { 40, 190, 130, "D" },
    upload = { 70, 140, 245, "U" }, gallery = { 245, 120, 110, "G" }, location = { 235, 70, 80, "L" },
    mail = { 70, 130, 245, "M" }, map = { 40, 190, 140, "M" }, music = { 200, 90, 190, "M" },
    palette = { 240, 120, 60, "P" }, notes = { 245, 190, 40, "N" }, podcast = { 140, 90, 230, "P" },
    reading = { 30, 170, 160, "R" }, rss = { 245, 130, 50, "R" }, search = { 70, 140, 245, "S" },
    security = { 30, 170, 110, "S" }, sync = { 60, 170, 235, "S" }, tasks = { 50, 190, 120, "T" },
    terminal = { 40, 50, 65, ">" }, timer = { 240, 120, 60, "T" }, translate = { 90, 110, 240, "T" },
    weather = { 80, 160, 245, "W" }, battery = { 70, 200, 110, "B" }, dchat = { 40, 190, 160, "C" },
    dockupdate = { 70, 110, 240, "U" }, minecraft = { 100, 160, 70, "M" }, rotation = { 160, 100, 240, "R" },
    youtube = { 235, 50, 60, "Y" }, youtube_shorts = { 230, 50, 60, "S" }, youtube_music = { 60, 65, 80, "M" },
    draw = { 200, 90, 220, "D" }, power = { 235, 80, 80, "P" }, dockai = { 170, 90, 220, "AI" },
    dguard = { 30, 170, 150, "G" }, inkui = { 190, 90, 240, "I" }, reddit = { 245, 100, 40, "R" },
    doom = { 190, 50, 40, "D" }, blender = { 240, 130, 30, "B" },
}

local function colorOf(r, g, b)
    if Screen:isColorEnabled() then return Blitbuffer.ColorRGB32(r, g, b, 0xFF) end
    return Blitbuffer.Color8(math.floor(.299 * r + .587 * g + .114 * b))
end

function LogoSet.tintRGB(kind) local t = TINTS[kind] or { 110, 120, 150, "?" }; return t[1], t[2], t[3] end
function LogoSet.tint(kind) return colorOf(LogoSet.tintRGB(kind)) end
function LogoSet.letter(kind)
    local t = TINTS[kind]
    if t then return t[4] end
    return tostring(kind or "?"):sub(1, 1):upper()
end

--- Halo behind a logo of `size` at (x, y); `color` is a Blitbuffer color.
function LogoSet.paintGlow(bb, x, y, size, color, colored)
    local mode = LogoSet.glow()
    if mode == "off" then return end
    local ok, InkUI = pcall(require, "appdock_inkui")
    if not ok then return end
    local base = Blitbuffer.COLOR_WHITE
    local okp, Theme = pcall(require, "appdock_theme")
    if okp and bound then
        local okpal, pal = pcall(InkUI.palette, Theme, bound)
        if okpal and pal and pal.surface then base = pal.surface end
    end
    local layers = mode == "strong" and 6 or 3
    local reach = size * (mode == "strong" and .30 or .17)
    local cx, cy = x + size / 2, y + size / 2
    for i = layers, 1, -1 do
        local k = i / layers
        local strength = (mode == "strong" and .5 or .34) * (1 - k) + .08
        local c = InkUI.mix(base, color, math.min(.85, strength))
        InkUI.disc(bb, cx, cy, size * .5 + reach * k, c)
    end
end

--- Letters set: rounded colored plate with a white letter.
function LogoSet.paintLetter(bb, x, y, size, kind)
    local ok, InkUI = pcall(require, "appdock_inkui")
    if not ok then return end
    local r, g, b = LogoSet.tintRGB(kind)
    local top = InkUI.mix(colorOf(r, g, b), Blitbuffer.COLOR_WHITE, .22)
    InkUI.roundedRect(bb, x, y, size, size, colorOf(r * .78, g * .78, b * .78), size * .24)
    InkUI.roundedRect(bb, x, y, size, size * .94, colorOf(r, g, b), size * .24)
    InkUI.roundedRect(bb, x + size * .08, y + size * .05, size * .84, size * .08, top, size * .04)
    local okt, TextWidget = pcall(require, "ui/widget/textwidget")
    local okf, Font = pcall(require, "ui/font")
    if not (okt and okf) then return end
    local text = LogoSet.letter(kind)
    local w = TextWidget:new{ text = text, face = Font:getFace("cfont", math.max(8, math.floor(size * .56))),
        bold = true, fgcolor = Blitbuffer.COLOR_WHITE, padding = 0 }
    local s = w:getSize()
    w:paintTo(bb, math.floor(x + (size - s.w) / 2), math.floor(y + (size * .94 - s.h) / 2))
    w:free()
end

return LogoSet
