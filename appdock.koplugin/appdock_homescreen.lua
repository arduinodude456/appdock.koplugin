--[[--
AppDock's Android-inspired E-Ink launcher.
Visual overhaul v2 ("E-Ink contrast"): a flat tinted hero panel with rounded
bottom corners and a crisp ink edge, an extra large clock, bold 2px ink
outlines with hard offset shadows on every card, icon plate and the dock,
larger icons with bold labels, and grid rows that spread over the free space
instead of leaving a hole above the dock. Pastel fills on color E-Ink panels
look washed out, so contrast now comes from ink outlines, not from tints.
Everything is derived from the active theme palette and degrades to plain
grays on monochrome panels.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local AppDockKeyboard = require("appdock_keyboard")
local AppDockDialogs = require("appdock_dialogs")
local ButtonDialog = AppDockDialogs.ButtonDialog
local InfoMessage = AppDockDialogs.InfoMessage
local DeviceControls = require("appdock_device_controls")
local InputContainer = require("ui/widget/container/inputcontainer")
local DAppLogo = require("appdock_logo")
local Layout = require("appdock_layout")
local Theme = require("appdock_theme")
local features_ok, Features = pcall(require, "appdock_features")
if not features_ok then Features = nil end
local honeycomb_ok, HoneycombMode = pcall(require, "appdock_honeycomb")
if not honeycomb_ok then HoneycombMode = nil end
local cards3d_ok, CardsMode = pcall(require, "appdock_cards3d")
if not cards3d_ok then CardsMode = nil end
local readstats_ok, ReadStats = pcall(require, "appdock_readstats")
if not readstats_ok then ReadStats = nil end
local pet_ok, PetModule = pcall(require, "appdock_pet")
if not pet_ok then PetModule = nil end
local Wallpaper = require("appdock_wallpaper")
local ok_slide, PageSlide = pcall(require, "appdock_pageslide")
if not ok_slide then PageSlide = nil end
local Gradient = require("appdock_gradient")
local Tabs = require("appdock_tabbar")
local petscene_ok, PetScene = pcall(require, "appdock_petscene")
if not petscene_ok then PetScene = nil end
local Skin = require("appdock_skin")
local Rotation = require("appdock_rotation")
local OverlapGroup = require("ui/widget/overlapgroup")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local Screen = Device.screen

local AppDockHomeScreen = InputContainer:extend{
    appdock = nil,
    page = 1,
    covers_fullscreen = true,
}

local AppTile = InputContainer:extend{
    app = nil,
    appdock = nil,
    home = nil,
    tile_size = nil,
    label_height = nil,
    label_width = nil,
    background = nil,
    foreground = nil,
    symbol = nil,
    hide_label = false,
    is_dock_item = false,
    shape = "rounded",
}

local InfoCard = WidgetContainer:extend{
    width = nil,
    height = nil,
    title = nil,
    body = nil,
    background = nil,
    foreground = nil,
}

local StoreWidgetCard = InputContainer:extend{
    widget = nil,
    appdock = nil,
    home = nil,
    width = nil,
    height = nil,
    background = nil,
    foreground = nil,
    edit_mode = false,
    widget_scale = 1,
    widget_position = nil,
}

local WidgetScaleButton = InputContainer:extend{
    home = nil,
    widget_id = nil,
    delta = nil,
    title = nil,
    width = nil,
    height = nil,
}

local HomeEditButton = InputContainer:extend{
    home = nil,
    width = nil,
    height = nil,
    title = nil,
}

local SearchBar = InputContainer:extend{
    appdock = nil,
    home = nil,
    width = nil,
    height = nil,
    query = "",
}

local SearchGlyph = Widget:extend{
    size = 16,
    ink = nil,
    dimen = nil,
}

local AppDrawerGlyph = Widget:extend{
    size = 32,
    ink = nil,
    dimen = nil,
}

local DuckDuckGoBar = InputContainer:extend{
    appdock = nil,
    home = nil,
    width = nil,
    height = nil,
    query = "",
}

local function scale(value)
    return Screen:scaleBySize(value)
end

local function color(r, g, b, grayscale)
    if Screen:isColorEnabled() then
        return Blitbuffer.ColorRGB32(r, g, b, 0xFF)
    end
    return grayscale
end

-- Kaleido color E-Ink renders tinted pixels through its color filter, which
-- makes them pale and washy. Structure (outlines, shadows, rules, paper) is
-- therefore drawn in NEUTRAL grays, which stay crisp; color is kept for icons
-- and a few small accents.
local PAPER = Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_WHITE
local HAIR = Blitbuffer.COLOR_GRAY_B or Blitbuffer.COLOR_LIGHT_GRAY
-- Theme-derived structural colors (updated in applyTheme). They replace the
-- former hard-coded white/gray so dark store themes (e.g. Coffee) keep text
-- and surfaces consistent: text colors are always paired with these surfaces.
local CARD = Blitbuffer.COLOR_WHITE      -- face of cards, bars, icon plates
local INK = Blitbuffer.COLOR_DARK_GRAY   -- outlines
local SHADOW = Blitbuffer.COLOR_GRAY     -- hard drop shadows
local LINE = INK                         -- borders; white on colour panels

local function rgbOf(c)
    if c == nil then return nil end
    local ok, r, g, b = pcall(function() return c.r, c.g, c.b end)
    if ok and type(r) == "number" then return r, g, b end
    ok, r, g, b = pcall(function()
        local v = c:getColorRGB32()
        return v.r, v.g, v.b
    end)
    if ok and type(r) == "number" then return r, g, b end
    ok, r = pcall(function() return c.a end)
    if ok and type(r) == "number" then return r, r, r end
    return nil
end

-- Linear blend between two palette colors. On monochrome panels (or if a
-- color cannot be decomposed) it falls back to the nearer of the two inputs.
local function mixColorUnsafe(a, b, t)
    if not Screen:isColorEnabled() then return t >= .5 and b or a end
    local ar, ag, ab = rgbOf(a)
    local br, bg, bb = rgbOf(b)
    if not ar or not br then return t >= .5 and b or a end
    t = math.max(0, math.min(1, t))
    return Blitbuffer.ColorRGB32(
        math.floor(ar + (br - ar) * t + .5),
        math.floor(ag + (bg - ag) * t + .5),
        math.floor(ab + (bb - ab) * t + .5), 0xFF)
end

local function mixColor(a, b, t)
    local ok, result = pcall(mixColorUnsafe, a, b, t)
    if ok and result ~= nil then return result end
    return a
end

-- A single calm blue-lilac Material-You-like palette. On monochrome devices,
-- every surface maps to a KOReader gray level with the same contrast role.
local PALETTE = {
    background = color(250, 248, 255, Blitbuffer.COLOR_WHITE),
    surface = color(242, 240, 247, Blitbuffer.COLOR_LIGHT_GRAY),
    surface_variant = color(229, 226, 236, Blitbuffer.COLOR_GRAY_8),
    primary_container = color(214, 227, 255, Blitbuffer.COLOR_GRAY_8),
    on_primary_container = color(23, 59, 111, Blitbuffer.COLOR_DARK_GRAY),
    secondary_container = color(225, 221, 242, Blitbuffer.COLOR_GRAY_7),
    on_secondary_container = color(59, 54, 79, Blitbuffer.COLOR_DARK_GRAY),
    tertiary_container = color(239, 216, 244, Blitbuffer.COLOR_GRAY_7),
    on_tertiary_container = color(83, 45, 90, Blitbuffer.COLOR_DARK_GRAY),
    on_surface = color(31, 29, 36, Blitbuffer.COLOR_BLACK),
    on_surface_variant = color(76, 73, 84, Blitbuffer.COLOR_DARK_GRAY),
    outline = color(121, 117, 128, Blitbuffer.COLOR_GRAY),
    -- DuckDuckGo's own brand accent. It deliberately survives every AppDock
    -- theme so the search bar keeps its recognizable identity; on monochrome
    -- panels it becomes a solid black badge with a white magnifier.
    duckduckgo = color(222, 88, 51, Blitbuffer.COLOR_BLACK),
    on_duckduckgo = color(255, 255, 255, Blitbuffer.COLOR_WHITE),
    notification_badge = color(210, 34, 48, Blitbuffer.COLOR_BLACK),
}

local APP_TONES = {
    { background = PALETTE.primary_container, foreground = PALETTE.on_primary_container },
    { background = PALETTE.secondary_container, foreground = PALETTE.on_secondary_container },
    { background = PALETTE.tertiary_container, foreground = PALETTE.on_tertiary_container },
}

local function applyTheme(appdock)
    local palette = Theme.getPalette(appdock)
    PALETTE.background = palette.background
    PALETTE.surface = palette.surface
    PALETTE.surface_variant = palette.surface_variant
    PALETTE.primary_container = palette.button or palette.primary
    PALETTE.on_primary_container = palette.on_button or palette.on_primary
    PALETTE.secondary_container = palette.secondary
    PALETTE.on_secondary_container = palette.on_secondary
    PALETTE.tertiary_container = palette.tertiary
    PALETTE.on_tertiary_container = palette.on_tertiary
    PALETTE.on_surface = palette.on_surface
    PALETTE.on_surface_variant = palette.on_variant
    PALETTE.outline = palette.outline
    PAPER = palette.surface or PAPER
    CARD = palette.surface or CARD
    INK = palette.outline or INK
    -- A theme may bring its own (warm) hard-shadow color, e.g. Cinnamon.
    SHADOW = palette.shadow or palette.surface_variant or SHADOW
    HAIR = palette.outline or HAIR
    LINE = INK
    -- Grey rules clash with the warm themes: on colour they are white.
    if require("appdock_color").isColor() then
        LINE, HAIR = Blitbuffer.COLOR_WHITE, Blitbuffer.COLOR_WHITE
    end
    local role_gradients = palette.role_gradients or {}
    PALETTE.gradient_primary = role_gradients.button or role_gradients.primary
    PALETTE.gradient_surface_variant = role_gradients.surface_variant
    PALETTE.gradient_surface = role_gradients.surface
    APP_TONES[1] = { background = PALETTE.primary_container, foreground = PALETTE.on_primary_container, gradient = role_gradients.button or role_gradients.primary }
    APP_TONES[2] = { background = PALETTE.secondary_container, foreground = PALETTE.on_secondary_container, gradient = role_gradients.secondary }
    APP_TONES[3] = { background = PALETTE.tertiary_container, foreground = PALETTE.on_tertiary_container, gradient = role_gradients.tertiary }
    for index = #APP_TONES, 4, -1 do APP_TONES[index] = nil end
    -- Playful themes (Cinnamon) hand out a whole set of pastel tones, so the
    -- app plates of a page come out colorful instead of three-toned.
    if type(palette.tones) == "table" and #palette.tones > 0 then
        for index, tone in ipairs(palette.tones) do
            APP_TONES[index] = { background = tone.background, foreground = tone.foreground }
        end
        for index = #APP_TONES, #palette.tones + 1, -1 do APP_TONES[index] = nil end
    end
end

local function emptySizedWidget(width, height)
    return CenterContainer:new{
        dimen = Geom:new{ w = width, h = height },
        HorizontalSpan:new{ width = 0 },
    }
end

-- Clipped horizontal run / disc helpers shared by the ornament painters.
local function runClipped(bb, x0, x1, row, left, top, right, bottom, ink)
    if row < top or row > bottom or x1 < left or x0 > right then return end
    x0, x1 = math.max(x0, left), math.min(x1, right)
    if x1 >= x0 then bb:paintRect(x0, row, x1 - x0 + 1, 1, ink) end
end

local function discClipped(bb, cx, cy, r, ink, left, top, right, bottom)
    for dy = -r, r do
        local half = math.floor(math.sqrt(r * r - dy * dy))
        runClipped(bb, cx - half, cx + half, cy + dy, left, top, right, bottom, ink)
    end
end

-- Halftone ornament: rows of dots that grow toward the right, alternate rows
-- shifted by half a pitch. Static, so it costs nothing on E-Ink.
local OrnamentDots = Widget:extend{
    cols = 6,
    rows = 2,
    pitch = nil,
    ink = nil,
    dimen = nil,
}

function OrnamentDots:init()
    self.pitch = self.pitch or scale(9)
    self.dimen = Geom:new{
        w = self.cols * self.pitch + math.floor(self.pitch / 2),
        h = self.rows * self.pitch,
    }
end

function OrnamentDots:paintTo(bb, x, y)
    local w, h = self.dimen.w, self.dimen.h
    local right, bottom = x + w, y + h
    for row = 0, self.rows - 1 do
        for col = 0, self.cols - 1 do
            local r = math.max(1, math.floor(scale(2) * (col + 1) / self.cols + .5))
            local cx = x + col * self.pitch + (row % 2) * math.floor(self.pitch / 2) + r
            local cy = y + row * self.pitch + math.floor(self.pitch / 2)
            discClipped(bb, cx, cy, r, self.ink, x, y, right, bottom)
        end
    end
end

-- Hand-stitched seam: a dashed line that follows the rounded bottom of a
-- panel (left edge down, around the corner, along the bottom, up the right).
-- The dot positions only depend on the geometry, so they are computed once and
-- every later paint is just a list of paintRect calls (same pixels as before).
local seam_cache, seam_cache_order = {}, {}

local function seamDots(x, y, w, h, radius, inset, thick)
    local key = table.concat({ x, y, w, h, radius, inset, thick }, ":")
    local dots = seam_cache[key]
    if dots then return dots end
    dots = {}
    local idx = 0
    local function dot(px, py)
        if idx % 7 < 4 then dots[#dots + 1] = { math.floor(px), math.floor(py) } end
        idx = idx + 1
    end
    local r = math.max(2, radius - inset)
    local left, right, bottom = x + inset, x + w - 1 - inset, y + h - 1 - inset
    local cx1, cx2, cy = left + r, right - r, bottom - r
    for py = y, cy, thick do dot(left, py) end
    local steps = math.max(4, math.floor(math.pi / 2 * r / thick))
    for i = 1, steps do
        local a = math.pi - (math.pi / 2) * (i / steps)
        dot(cx1 + r * math.cos(a), cy + r * math.sin(a))
    end
    for px = cx1, cx2, thick do dot(px, bottom) end
    for i = 1, steps do
        local a = math.pi / 2 - (math.pi / 2) * (i / steps)
        dot(cx2 + r * math.cos(a), cy + r * math.sin(a))
    end
    for py = cy, y, -thick do dot(right, py) end
    seam_cache[key] = dots
    seam_cache_order[#seam_cache_order + 1] = key
    if #seam_cache_order > 6 then seam_cache[table.remove(seam_cache_order, 1)] = nil end
    return dots
end

local function paintStitchedSeam(bb, x, y, w, h, radius, inset, thick, ink)
    for _, d in ipairs(seamDots(x, y, w, h, radius, inset, thick)) do
        bb:paintRect(d[1], d[2], thick, thick, ink)
    end
end

-- Strong "ink" color used for outlines and hard shadows. Color E-Ink panels
-- render pastel fills very pale, so crisp dark edges carry the contrast.
local function inkColor()
    return INK
end

-- Surfaces get a bold 2px ink outline; "black borders" still wins and
-- forces a thin pure-black outline.
local function cardBorder(appdock)
    local beta = appdock and appdock.settings and appdock.settings.beta
    if beta and beta.black_borders then
        return scale(1), Blitbuffer.COLOR_BLACK
    end
    return math.max(2, scale(2)), LINE
end

local function blackBorders(appdock)
    local beta = appdock and appdock.settings and appdock.settings.beta
    return beta and beta.black_borders and true or false
end

local function shadowColor()
    return SHADOW
end

-- Hard drop shadow: the same rounded shape, shifted down-right, drawn
-- underneath. Solid ink instead of a soft gray so it survives E-Ink.
local function addShadow(group, appdock, x, y, w, h, radius, depth)
    if blackBorders(appdock) then return end
    pcall(function()
        local d = depth or scale(4)
        table.insert(group, FrameContainer:new{
            width = w, height = h, padding = 0, bordersize = 0,
            radius = radius,
            background = shadowColor(),
            emptySizedWidget(w, h),
            overlap_offset = { x + d, y + d },
        })
    end)
end

-- Shadow for a skinned card kind ("app", "info", "widget"). A card with a skin
-- casts a shadow in its own shape (a neon offset in the Cyber theme); every
-- other card keeps the classic rounded hard shadow.
local function addCardShadow(group, appdock, kind, x, y, w, h, radius, depth)
    local shadow = Skin.shadow(appdock, kind, w, h)
    if not shadow then
        if Skin.resolve(appdock, kind) then return end -- shapes without a shadow
        return addShadow(group, appdock, x, y, w, h, radius, depth)
    end
    local d = depth or scale(4)
    shadow.overlap_offset = { x + d, y + d }
    table.insert(group, shadow)
end

local function bottomSwipeRange(dimen)
    local band_height = scale(76)
    return Geom:new{
        x = dimen.x or 0,
        y = (dimen.y or 0) + math.max(0, dimen.h - band_height),
        w = dimen.w,
        h = band_height,
    }
end

-- Font:getFace() returns nil when FreeType rejects a size, and a nil face
-- makes TextWidget abort. Step the size down until a face is available.
local function safeFace(name, size)
    size = math.max(8, math.floor(size or 12))
    for _ = 1, 8 do
        local ok, face = pcall(Font.getFace, Font, name, size)
        if ok and face then return face end
        size = math.max(8, math.floor(size * .8))
    end
    return Font:getFace("smallinfofont", 12)
end

local function greetingText()
    local hour = tonumber(os.date("%H")) or 12
    if hour < 5 then return _("Good night")
    elseif hour < 12 then return _("Good morning")
    elseif hour < 18 then return _("Good afternoon") end
    return _("Good evening")
end

local function safeBatteryText()
    local ok, capacity = pcall(function()
        local powerd = Device:getPowerDevice()
        if not powerd then return nil end
        return powerd:getCapacity()
    end)
    if ok and type(capacity) == "number" then
        return string.format(_("Battery %d%%"), math.floor(capacity + 0.5))
    end
    return nil
end

local function currentBookText(appdock)
    local document = appdock.ui and appdock.ui.document
    if document and type(document.file) == "string" then
        local filename = document.file:match("([^/\\]+)$")
        if filename and filename ~= "" then
            return filename
        end
    end
    return _("Choose a book from your library")
end

local function appSectionLabel(count)
    return string.format(_("Apps  ·  %d"), tonumber(count) or 0)
end

local function iconFor(app)
    local symbols = {
        ["system:library"] = "B",
        ["system:menu"] = "M",
        ["system:history"] = "V",
        ["system:manage"] = "E",
    }
    if symbols[app.id] then
        return symbols[app.id]
    end
    return (app.title or "?"):sub(1, 1):upper()
end

local function toneFor(app, index)
    local system_tones = {
        ["system:library"] = 1,
        ["system:menu"] = 2,
        ["system:history"] = 3,
        ["system:manage"] = 1,
    }
    return APP_TONES[system_tones[app.id] or ((index - 1) % #APP_TONES + 1)]
end

-- A group deliberately uses a drawn 2×2 preview instead of a full-size icon.
-- It stays legible on E-Ink, avoids loading four image decoders per tile, and
-- still gives each member a stable visual cue via its initial and app tone.
local function groupPreview(app, tile_size)
    local preview_size = math.max(scale(18), math.floor(tile_size * .56))
    local gap = math.max(scale(1), math.floor(preview_size * .07))
    local cell_size = math.max(scale(7), math.floor((preview_size - gap) / 2))
    local entries = {}
    for index = 1, 4 do
        local member = (app.group_apps or {})[index]
        if member then
            local tone = toneFor(member, index)
            local letter = TextWidget:new{
                text = iconFor(member),
                face = Font:getFace("cfont", math.max(scale(7), math.floor(cell_size * .48))),
                fgcolor = tone.foreground,
                bold = true,
                padding = 0,
            }
            local row, column = math.floor((index - 1) / 2), (index - 1) % 2
            entries[#entries + 1] = {
                widget = FrameContainer:new{
                    width = cell_size, height = cell_size, padding = 0, bordersize = 0,
                    radius = math.max(scale(2), math.floor(cell_size * .22)), background = tone.background,
                    CenterContainer:new{ dimen = Geom:new{ w = cell_size, h = cell_size }, letter },
                },
                x = column * (cell_size + gap),
                y = row * (cell_size + gap),
            }
        end
    end
    return Layout.FixedStack:new{
        width = preview_size,
        height = preview_size,
        entries = entries,
    }
end

function InfoCard:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local title_size = Theme.adjustText(self.appdock, math.max(scale(12), math.min(scale(16), math.floor(self.height * .22))), scale(10))
    local body_size = Theme.adjustText(self.appdock, math.max(scale(14), math.min(scale(20), math.floor(self.height * .32))), scale(11))
    local text_width = math.max(scale(12), self.width - scale(26) - scale(14))
    local title = Theme.fitLabel((self.title or ""):upper(), text_width, title_size, 0)
    local body = Theme.fitLabel(self.body or "", text_width, body_size, 0)
    local title_widget = TextWidget:new{ text = title, face = Font:getFace("smallinfofont", title_size), fgcolor = PALETTE.on_surface_variant, bold = true, max_width = text_width, padding = 0 }
    local body_widget = TextWidget:new{ text = body, face = Font:getFace("smallinfofont", body_size), fgcolor = PALETTE.on_surface, max_width = text_width, padding = 0 }
    local positions = Theme.centeredStack(self.height, { title_widget, body_widget }, scale(4), scale(5))
    local accent_w = math.max(3, scale(5))
    local accent_h = math.max(scale(10), self.height - 2 * scale(16))
    local accent_ok, accent = pcall(function()
        return FrameContainer:new{
            width = accent_w, height = accent_h, padding = 0, bordersize = 0,
            radius = math.floor(accent_w / 2),
            background = Screen:isColorEnabled() and PALETTE.on_primary_container or PALETTE.outline,
            emptySizedWidget(accent_w, accent_h),
        }
    end)
    if not accent_ok then accent = emptySizedWidget(1, 1) end
    local skinned = Skin.plate(self.appdock, "info", {
        width = self.width, height = self.height, fill = self.background or PALETTE.surface,
        content = Layout.FixedStack:new{
            width = self.width, height = self.height,
            entries = {
                { widget = accent, x = scale(14), y = scale(16) },
                { widget = title_widget, x = scale(26), y = positions[1] },
                { widget = body_widget, x = scale(26), y = positions[2] },
            },
        },
    })
    if skinned then
        self[1] = skinned
        return
    end
    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = 0,
        bordersize = (cardBorder(self.appdock)),
        color = select(2, cardBorder(self.appdock)),
        radius = math.floor(self.height * 0.34),
        background = self.background or PALETTE.surface,
        Layout.FixedStack:new{
            width = self.width,
            height = self.height,
            entries = {
                { widget = OrnamentDots:new{
                    cols = 6, rows = 2,
                    ink = HAIR,
                  }, x = self.width - scale(18) - (6 * scale(9) + math.floor(scale(9) / 2)), y = scale(10) },
                { widget = accent, x = scale(14), y = scale(16) },
                { widget = title_widget, x = scale(26), y = positions[1] },
                { widget = body_widget, x = scale(26), y = positions[2] },
            },
        },
    }
end

--- Frame of the info cards, reused by the reading cards (appdock_readstats.lua).
local function infoPlate(appdock, background)
    return function(content, width, height)
        local skinned = Skin.plate(appdock, "info", {
            width = width, height = height, fill = background or PALETTE.surface, content = content,
        })
        if skinned then return skinned end
        return FrameContainer:new{
            width = width, height = height, padding = 0,
            bordersize = (cardBorder(appdock)),
            color = select(2, cardBorder(appdock)),
            radius = math.floor(height * 0.34),
            background = background or PALETTE.surface,
            content,
        }
    end
end

function StoreWidgetCard:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local definition = self.widget.definition
    local context = {
        appdock = self.appdock,
        manager = self.appdock:getDAppManager(),
        dimen = self.dimen,
    }
    local ok, content = pcall(definition.buildWidget, self.widget.instance, context)
    if not ok or not content then
        content = TextWidget:new{
            text = _("This widget could not be displayed."),
            face = Font:getFace("smallinfofont", Theme.adjustText(self.appdock, scale(12), scale(9))),
            fgcolor = self.foreground or PALETTE.on_surface,
            max_width = self.width - scale(20),
        }
    end
    local card_children = { CenterContainer:new{ dimen = self.dimen, content } }
    if self.edit_mode then
        local button_size, button_gap = scale(32), scale(6)
        local scale_percent = math.floor((tonumber(self.widget_scale) or 1) * 100 + .5)
        card_children[#card_children + 1] = TextWidget:new{
            text = string.format(_("Size: %d%%"), scale_percent),
            face = Font:getFace("smallinfofont", scale(11)),
            fgcolor = self.foreground or PALETTE.on_surface,
            max_width = scale(78), padding = 0,
            overlap_offset = { self.width - 2 * button_size - 2 * button_gap - scale(80), button_gap + scale(7) },
        }
        card_children[#card_children + 1] = WidgetScaleButton:new{
            home = self.home, widget_id = self.widget.widget_id, delta = -.25,
            title = "−", width = button_size, height = button_size,
            overlap_offset = { self.width - 2 * button_size - 2 * button_gap, button_gap },
        }
        card_children[#card_children + 1] = WidgetScaleButton:new{
            home = self.home, widget_id = self.widget.widget_id, delta = .25,
            title = "+", width = button_size, height = button_size,
            overlap_offset = { self.width - button_size - button_gap, button_gap },
        }
        self.ges_events = {
            PanMoveStoreWidget = { GestureRange:new{ ges = "pan", range = self.dimen } },
            PanReleaseMoveStoreWidget = { GestureRange:new{ ges = "pan_release", range = self.dimen } },
        }
    end
    local skinned = Skin.plate(self.appdock, "widget", {
        width = self.width, height = self.height, fill = self.background or PALETTE.surface,
        content = OverlapGroup:new{ dimen = self.dimen, allow_mirroring = false, unpack(card_children) },
    })
    if skinned then
        self[1] = skinned
        return
    end
    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = 0,
        bordersize = (cardBorder(self.appdock)),
        color = select(2, cardBorder(self.appdock)),
        radius = math.floor(self.height * 0.30),
        background = self.background or PALETTE.surface,
        OverlapGroup:new{ dimen = self.dimen, allow_mirroring = false, unpack(card_children) },
    }
end

function StoreWidgetCard:paintTo(bb, x, y)
    -- InputContainer always provides a ges_events table, but the pan events
    -- only exist in edit mode. Indexing a missing one crashed KOReader as soon
    -- as any store widget was shown outside edit mode.
    local events = self.ges_events
    if events then
        for _, name in ipairs({ "PanMoveStoreWidget", "PanReleaseMoveStoreWidget" }) do
            local event = events[name]
            local range = event and event[1] and event[1].range
            if range then
                range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
            end
        end
    end
    return InputContainer.paintTo(self, bb, x, y)
end

function StoreWidgetCard:onPanMoveStoreWidget()
    return self.edit_mode == true
end

function StoreWidgetCard:onPanReleaseMoveStoreWidget(_, gesture_event)
    local pos = gesture_event and gesture_event.pos
    if not self.edit_mode or not pos or not self.home then return false end
    return self.home:moveStoreWidgetToPoint(self.widget.widget_id, pos.x, pos.y)
end

function WidgetScaleButton:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self[1] = FrameContainer:new{
        width = self.width, height = self.height, padding = 0, bordersize = 0,
        radius = math.floor(self.height / 2),
        background = self.delta < 0 and PALETTE.surface_variant or PALETTE.primary_container,
        CenterContainer:new{ dimen = self.dimen, TextWidget:new{
            text = self.title, face = Font:getFace("cfont", scale(15)),
            fgcolor = PALETTE.on_surface, bold = true, padding = 0,
        } },
    }
    self.ges_events = { TapAdjustStoreWidget = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function WidgetScaleButton:paintTo(bb, x, y)
    local range = self.ges_events.TapAdjustStoreWidget[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function WidgetScaleButton:onTapAdjustStoreWidget()
    return self.home and self.home:adjustStoreWidgetScale(self.widget_id, self.delta) or false
end

function HomeEditButton:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self[1] = FrameContainer:new{
        width = self.width, height = self.height, padding = scale(4), bordersize = 0,
        radius = math.floor(self.height / 2), background = PALETTE.primary_container,
        CenterContainer:new{ dimen = self.dimen, TextWidget:new{
            text = self.title or _("Done"), face = Font:getFace("smallinfofont", scale(12)),
            fgcolor = PALETTE.on_primary_container, bold = true, padding = 0,
        } },
    }
    self.ges_events = { TapToggleHomeEdit = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function HomeEditButton:paintTo(bb, x, y)
    local range = self.ges_events.TapToggleHomeEdit[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function HomeEditButton:onTapToggleHomeEdit()
    if self.home then
        if self.home.edit_mode then self.home:finishLayoutEdit()
        else self.home:beginLayoutEdit() end
    end
    return true
end

function SearchBar:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local has_query = type(self.query) == "string" and self.query ~= ""
    local query_text = has_query and self.query or _("Search apps")
    local label_size = Theme.adjustText(self.appdock, math.max(scale(9), math.min(scale(15), math.floor(self.height * .42))), scale(9))
    local padding = scale(16)
    local glyph_size = math.max(scale(14), math.floor(self.height * .44))
    local text_x = padding + glyph_size + scale(12)
    local text_width = math.max(scale(20), self.width - text_x - padding)
    local label = TextWidget:new{
        text = Theme.fitLabel(query_text, text_width, label_size, 0),
        face = Font:getFace("smallinfofont", label_size),
        fgcolor = has_query and PALETTE.on_surface or PALETTE.on_surface_variant,
        max_width = text_width,
        padding = 0,
    }
    self[1] = FrameContainer:new{
        width = self.width, height = self.height, padding = 0,
        bordersize = (cardBorder(self.appdock)),
        color = select(2, cardBorder(self.appdock)),
        radius = math.floor(self.height / 2),
        background = PAPER,
        Layout.FixedStack:new{
            width = self.width, height = self.height,
            entries = {
                {
                    widget = SearchGlyph:new{ size = glyph_size, ink = PALETTE.on_surface_variant },
                    x = padding, y = math.floor((self.height - glyph_size) / 2),
                },
                { widget = label, x = text_x, y = math.floor((self.height - label:getSize().h) / 2) },
            },
        },
    }
    self.ges_events = { TapSearchApps = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function SearchBar:paintTo(bb, x, y)
    local range = self.ges_events.TapSearchApps[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function SearchBar:onTapSearchApps()
    self.home:showAppSearch()
    return true
end

function SearchGlyph:init()
    self.dimen = Geom:new{ w = self.size, h = self.size }
end

function SearchGlyph:paintTo(bb, x, y)
    local size = self.size
    local ink = self.ink or PALETTE.on_duckduckgo
    local thickness = math.max(1, math.floor(size * .15))
    local radius = size * .30
    local center_x, center_y = x + size * .38, y + size * .38
    local steps = math.max(16, math.floor(size * 4))
    for step = 0, steps - 1 do
        local angle = math.pi * 2 * step / steps
        bb:paintRect(
            math.floor(center_x + math.cos(angle) * radius),
            math.floor(center_y + math.sin(angle) * radius),
            thickness, thickness, ink)
    end
    local handle_x, handle_y = center_x + radius * .70, center_y + radius * .70
    local handle_steps = math.max(3, math.floor(size * .34))
    for step = 0, handle_steps do
        bb:paintRect(math.floor(handle_x + step * .72), math.floor(handle_y + step * .72), thickness, thickness, ink)
    end
end

function DuckDuckGoBar:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local padding = math.max(scale(7), math.floor(self.height * .16))
    local badge_size = math.max(scale(24), self.height - 2 * padding)
    local text_x = padding + badge_size + scale(12)
    local chip_size = math.floor(badge_size * .78)
    local text_width = math.max(scale(20), self.width - text_x - padding - chip_size - scale(12))
    local title_size = Theme.adjustText(self.appdock, math.max(scale(12), math.min(scale(17), math.floor(self.height * .34))), scale(10))
    local query = type(self.query) == "string" and self.query or ""
    local prompt = TextWidget:new{
        text = Theme.fitLabel(query ~= "" and query or _("Search with DuckDuckGo"), text_width, title_size, 0),
        face = Font:getFace("smallinfofont", title_size),
        fgcolor = query ~= "" and PALETTE.on_surface or PALETTE.on_surface_variant,
        max_width = text_width,
        padding = 0,
    }
    local glyph_size = math.floor(badge_size * .62)
    local badge = FrameContainer:new{
        width = badge_size, height = badge_size, padding = 0, bordersize = 0,
        radius = math.floor(badge_size / 2),
        background = PALETTE.duckduckgo,
        Layout.FixedStack:new{
            width = badge_size, height = badge_size,
            entries = {
                {
                    widget = SearchGlyph:new{ size = glyph_size, ink = PALETTE.on_duckduckgo },
                    x = math.floor((badge_size - glyph_size) / 2),
                    y = math.floor((badge_size - glyph_size) / 2),
                },
            },
        },
    }
    local prompt_y = math.floor((self.height - prompt:getSize().h) / 2)
    local border_size, border_color = cardBorder(self.appdock)
    local chip_ok, chip = pcall(function() return FrameContainer:new{
        width = chip_size, height = chip_size, padding = 0, bordersize = 0,
        radius = math.floor(chip_size / 2),
        background = PALETTE.primary_container,
        CenterContainer:new{
            dimen = Geom:new{ w = chip_size, h = chip_size },
            TextWidget:new{
                text = "→",
                face = safeFace("cfont", math.max(scale(10), math.floor(chip_size * .52))),
                fgcolor = PALETTE.on_primary_container,
                bold = true,
                padding = 0,
            },
        },
    } end)
    if not chip_ok then chip = emptySizedWidget(1, 1) end
    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = 0,
        bordersize = border_size,
        color = border_color,
        radius = math.floor(self.height / 2),
        background = CARD,
        Layout.FixedStack:new{
            width = self.width,
            height = self.height,
            entries = {
                { widget = badge, x = padding, y = math.floor((self.height - badge_size) / 2) },
                { widget = prompt, x = text_x, y = prompt_y },
                { widget = chip, x = self.width - padding - chip_size, y = math.floor((self.height - chip_size) / 2) },
            },
        },
    }
    self.ges_events = {
        TapDuckDuckGoSearch = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
end

function DuckDuckGoBar:paintTo(bb, x, y)
    local range = self.ges_events.TapDuckDuckGoSearch[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function DuckDuckGoBar:onTapDuckDuckGoSearch()
    self.home:showWebSearch()
    return true
end

function AppTile:init()
    self.label_height = self.label_height or scale(28)
    local label_width = math.max(self.tile_size, tonumber(self.label_width) or self.tile_size)
    self.dimen = Geom:new{
        w = label_width,
        h = self.tile_size + (self.hide_label and 0 or scale(6) + self.label_height),
    }

    local icon_size = math.floor(self.tile_size * 0.60)
    local is_plugin = type(self.app.id) == "string" and self.app.id:match("^plugin:") ~= nil
    local builtin_logos = {
        ["system:library"] = "file_manager",
        ["system:menu"] = "settings",
        ["system:history"] = "analog_clock",
        ["system:open_apps"] = "app_store",
        ["system:manage"] = "app_store",
        ["system:exit"] = "power",
    }
    local logo_kind = self.app.logo or builtin_logos[self.app.id]
    local icon = self.app.is_group and groupPreview(self.app, self.tile_size) or (self.symbol == "app_drawer" and AppDrawerGlyph:new{
        size = icon_size, ink = self.foreground or PALETTE.on_primary_container,
    } or nil)
    if not icon then icon = is_plugin and self.app.custom_logo_path and Wallpaper.buildPath(self.app.custom_logo_path, icon_size, icon_size, true) or nil end
    if not icon and logo_kind then icon = DAppLogo:new{
        kind = logo_kind,
        size = icon_size,
        ink = self.foreground or PALETTE.on_primary_container,
        app_logo = true,
    } end
    if not icon then icon = TextWidget:new{
        text = self.symbol or iconFor(self.app),
        face = Font:getFace("cfont", math.floor(self.tile_size * 0.40)),
        fgcolor = self.foreground or PALETTE.on_primary_container,
        bold = true,
    } end
    local requested_shape = Theme.getAppLogoShape(self.appdock) or self.shape
    local frame_style = Theme.getButtonFrameStyle(self.appdock, self.tile_size, math.floor(self.tile_size * 0.32))
    local has_black_border = self.appdock.settings.beta and self.appdock.settings.beta.black_borders
    local selected_for_edit = self.home and self.home.edit_mode and self.home.selected_app_id == self.app.id
    local crisp = not has_black_border and self.tile_size >= scale(40)
    local tile_radius = requested_shape == "circle" and math.floor(self.tile_size / 2) or (frame_style.radius or math.floor(self.tile_size * (crisp and 0.36 or 0.32)))
    local tile = FrameContainer:new{
        width = self.tile_size,
        height = self.tile_size,
        padding = 0,
        bordersize = has_black_border and scale(1) or (selected_for_edit and scale(3) or (crisp and math.max(2, scale(2)) or (frame_style.bordersize or 0))),
        color = has_black_border and Blitbuffer.COLOR_BLACK or (selected_for_edit and PALETTE.on_primary_container or (crisp and LINE or frame_style.color)),
        radius = tile_radius,
        background = self.background or PALETTE.primary_container,
        CenterContainer:new{
            dimen = Geom:new{ w = self.tile_size, h = self.tile_size },
            icon,
        },
    }
    -- Role gradient of the theme (Aurora, 9.8.0) instead of the flat tone.
    if not has_black_border and not selected_for_edit then
        local tone_gradient = self.gradient or (not self.background and PALETTE.gradient_primary or nil)
        if tone_gradient then Gradient.decorate(tile, tone_gradient, tile_radius) end
    end
    -- Layered icon plate: drop shadow underneath, glossy inner ring on top.
    -- Tiny control tiles (quick settings, page arrows) stay flat.
    local plate = tile
    pcall(function()
    if not has_black_border and self.tile_size >= scale(40) then
        local depth = math.max(3, scale(4))
        -- Paper tile: white face, crisp ink outline, hairline inner ring.
        local body = tile
        if not selected_for_edit then
            local size = self.tile_size
            local outline = math.max(2, scale(2))
            local ring_inset = outline + math.max(2, scale(3))
            local ring_size = size - 2 * ring_inset
            body = OverlapGroup:new{
                dimen = Geom:new{ w = size, h = size },
                allow_mirroring = false,
                (function()
                    local face = FrameContainer:new{
                        width = size, height = size, padding = 0,
                        bordersize = outline, color = LINE,
                        radius = tile_radius, background = CARD,
                        emptySizedWidget(size, size),
                    }
                    if PALETTE.gradient_surface then Gradient.decorate(face, PALETTE.gradient_surface, tile_radius) end
                    return face
                end)(),
                FrameContainer:new{
                    width = ring_size, height = ring_size, padding = 0,
                    bordersize = math.max(1, scale(1)), color = HAIR,
                    radius = math.max(2, tile_radius - ring_inset),
                    emptySizedWidget(ring_size, ring_size),
                    overlap_offset = { ring_inset, ring_inset },
                },
                CenterContainer:new{ dimen = Geom:new{ w = size, h = size }, icon },
            }
        end
        local layers = OverlapGroup:new{
            dimen = Geom:new{ w = self.tile_size, h = self.tile_size },
            allow_mirroring = false,
            FrameContainer:new{
                width = self.tile_size, height = self.tile_size, padding = 0, bordersize = 0,
                radius = tile_radius,
                background = shadowColor(),
                emptySizedWidget(self.tile_size, self.tile_size),
                overlap_offset = { depth, depth },
            },
            body,
        }
        plate = layers
    end
    end)
    -- Card skin (9.7.0): a drawn shape or a picture replaces the classic plate.
    if self.tile_size >= scale(40) then
        -- Cinnamon paints every plate in its own pastel tone; other themes keep the paper face.
        local plate_fill = CARD
        if self.background and not selected_for_edit and Skin.isCinnamonActive(self.appdock) then plate_fill = self.background end
        local skinned, skin_cfg = Skin.plate(self.appdock, "app", {
            width = self.tile_size, height = self.tile_size, fill = plate_fill,
            selected = selected_for_edit and true or false,
            prefer_circle = requested_shape == "circle",
            content = CenterContainer:new{ dimen = Geom:new{ w = self.tile_size, h = self.tile_size }, icon },
        })
        if skinned then
            local layers = OverlapGroup:new{
                dimen = Geom:new{ w = self.tile_size, h = self.tile_size },
                allow_mirroring = false,
            }
            local shadow = Skin.shadow(self.appdock, "app", self.tile_size, self.tile_size, skin_cfg.shape)
            if shadow then
                local depth = math.max(3, scale(4))
                shadow.overlap_offset = { depth, depth }
                table.insert(layers, shadow)
            end
            table.insert(layers, skinned)
            plate = layers
        end
    end
    local label_size = math.max(scale(8), math.min(scale(15), self.label_height - scale(5)))
    if self.home and self.home.appdock and self.home.appdock.isExpressiveUiEnabled and self.home.appdock:isExpressiveUiEnabled() then
        label_size = Theme.adjustText(self.appdock, label_size, scale(8))
    end
    local label_text = Theme.fitLabel(self.app.title or "", label_width, label_size, 0)
    self.layout = { label = label_text, label_size = label_size }
    local label = TextWidget:new{
        text = label_text,
        face = Font:getFace("smallinfofont", label_size),
        fgcolor = PALETTE.on_surface,
        bold = true,
        max_width = label_width,
        padding = 0,
    }

    if self.hide_label then
        self[1] = CenterContainer:new{ dimen = self.dimen, plate }
    else
        self[1] = VerticalGroup:new{
            CenterContainer:new{
                dimen = Geom:new{ w = label_width, h = self.tile_size },
                plate,
            },
            VerticalSpan:new{ width = scale(6) },
            CenterContainer:new{
                dimen = Geom:new{ w = label_width, h = self.label_height },
                label,
            },
        }
    end
    self.ges_events = {
        TapSelectAppTile = {
            GestureRange:new{ ges = "tap", range = self.dimen },
        },
        HoldSelectAppTile = {
            GestureRange:new{ ges = "hold", range = self.dimen },
        },
    }
    if self.home and self.home.edit_mode and not self.is_dock_item then
        self.ges_events.PanMoveAppTile = { GestureRange:new{ ges = "pan", range = self.dimen } }
        self.ges_events.PanReleaseMoveAppTile = { GestureRange:new{ ges = "pan_release", range = self.dimen } }
    end
end

local function paintBadgeCircle(bb, center_x, center_y, radius, ink)
    for dy = -radius, radius do
        local half_width = math.floor(math.sqrt(radius * radius - dy * dy))
        bb:paintRect(center_x - half_width, center_y + dy, half_width * 2 + 1, 1, ink)
    end
end

-- Decorative hero backdrop behind the header. Color panels get a smooth
-- vertical tint that fades into the page plus a few soft discs; monochrome
-- panels get fine concentric ripple rings (static, so cheap on E-Ink).
local HeroBackdrop = Widget:extend{
    width = nil,
    height = nil,
    dimen = nil,
}

function HeroBackdrop:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
end

local function clippedSpan(bb, x0, x1, row, left, right, ink)
    if x1 < left or x0 > right then return end
    x0, x1 = math.max(x0, left), math.min(x1, right)
    if x1 >= x0 then bb:paintRect(x0, row, x1 - x0 + 1, 1, ink) end
end

function HeroBackdrop:paintTo(bb, x, y)
    pcall(paintStitchedSeam, bb, x, y, self.width, self.height, scale(30),
        math.max(2, scale(2)) + scale(8), math.max(2, scale(2)), HAIR)
end

-- Status-bar battery: outline, terminal nub and a fill that follows the level.
local BatteryGlyph = Widget:extend{
    level = 100,
    width = nil,
    height = nil,
    ink = nil,
    dimen = nil,
}

function BatteryGlyph:init()
    self.width = self.width or scale(22)
    self.height = self.height or scale(11)
    self.dimen = Geom:new{ w = self.width, h = self.height }
end

function BatteryGlyph:paintTo(bb, x, y)
    local ink = self.ink or PALETTE.on_surface
    local t = math.max(1, scale(1))
    local nub = math.max(2, scale(2))
    local body_w = self.width - nub
    local h = self.height
    bb:paintRect(x, y, body_w, t, ink)
    bb:paintRect(x, y + h - t, body_w, t, ink)
    bb:paintRect(x, y, t, h, ink)
    bb:paintRect(x + body_w - t, y, t, h, ink)
    bb:paintRect(x + body_w, y + math.floor(h * .30), nub, math.max(2, math.floor(h * .40)), ink)
    local inset = t + 1
    local inner_w = body_w - 2 * inset
    local fill = math.floor(inner_w * math.max(0, math.min(100, tonumber(self.level) or 0)) / 100)
    if fill > 0 then
        bb:paintRect(x + inset, y + inset, fill, h - 2 * inset, ink)
    end
end

-- Android-style page indicator: the current page is a wide capsule, the others
-- are small dots. Tapping the row jumps to the nearest dot.
local PageDots = InputContainer:extend{
    home = nil,
    count = 1,
    page = 1,
    offset = 0,   -- 1 when a shelf page sits before app page 1 (dot index 1)
    width = nil,
    height = nil,
}

function PageDots:init()
    self.height = self.height or scale(24)
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self._centers = {}
    self.ges_events = { TapPageDots = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function PageDots:paintTo(bb, x, y)
    local range = self.ges_events.TapPageDots[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    local result = InputContainer.paintTo(self, bb, x, y)
    local diameter = math.max(5, scale(7))
    local radius = math.floor(diameter / 2)
    local gap = scale(10)
    local active_w = scale(26)
    local count = math.max(1, self.count)
    local total = (count - 1) * (diameter + gap) + active_w
    local cursor = x + math.floor((self.width - total) / 2)
    local center_y = y + math.floor(self.height / 2)
    self._centers = {}
    local active_ink = Screen:isColorEnabled() and PALETTE.on_primary_container or PALETTE.on_surface
    for index = 1, count do
        if index == 1 and (self.offset or 0) == 1 then
            local u = math.max(1, scale(2))
            local bx, by = cursor - 2 * u, center_y - 4 * u
            local c = index == self.page and active_ink or LINE
            bb:paintRect(bx, by, 3 * u, 8 * u, c)
            bb:paintRect(bx + 4 * u, by + u, 2 * u, 7 * u, c)
            bb:paintRect(bx + 7 * u, by, 3 * u, 8 * u, c)
            bb:paintRect(bx - u, by + 8 * u, 12 * u, u, c)
            self._centers[index] = bx + 5 * u
            cursor = cursor + (index == self.page and active_w or diameter) + gap
        elseif index == self.page then
            paintBadgeCircle(bb, cursor + radius, center_y, radius, active_ink)
            paintBadgeCircle(bb, cursor + active_w - radius - 1, center_y, radius, active_ink)
            bb:paintRect(cursor + radius, center_y - radius, active_w - 2 * radius - 1, 2 * radius + 1, active_ink)
            self._centers[index] = cursor + math.floor(active_w / 2)
            cursor = cursor + active_w + gap
        else
            paintBadgeCircle(bb, cursor + radius, center_y, radius, LINE)
            self._centers[index] = cursor + radius
            cursor = cursor + diameter + gap
        end
    end
    return result
end

function PageDots:onTapPageDots(_, gesture_event)
    if not self.home or not gesture_event or not gesture_event.pos then return false end
    local best, best_distance
    for index, center in ipairs(self._centers or {}) do
        local distance = math.abs(gesture_event.pos.x - center)
        if not best_distance or distance < best_distance then best, best_distance = index, distance end
    end
    if best and best ~= self.page then self.home:_showPage(best - (self.offset or 0)) end
    return true
end

function AppTile:paintTo(bb, x, y)
    local drag_pos = self.home and self.home.edit_mode and self.home.drag_app_id == self.app.id and self.home.drag_pos
    if drag_pos then
        x = math.floor(drag_pos.x - self.dimen.w / 2)
        y = math.floor(drag_pos.y - self.dimen.h / 2)
    end
    local range = self.ges_events.TapSelectAppTile[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    local hold_range = self.ges_events.HoldSelectAppTile[1].range
    hold_range.x, hold_range.y, hold_range.w, hold_range.h = x, y, self.dimen.w, self.dimen.h
    if self.ges_events.PanMoveAppTile then
        for _, name in ipairs({ "PanMoveAppTile", "PanReleaseMoveAppTile" }) do
            local pan_range = self.ges_events[name][1].range
            pan_range.x, pan_range.y, pan_range.w, pan_range.h = x, y, self.dimen.w, self.dimen.h
        end
    end
    local result = InputContainer.paintTo(self, bb, x, y)
    self.remove_badge = nil
    if self.home and self.home.edit_mode and not self.is_dock_item and not self.app.is_group
            and self.app.id ~= "dapp:dguard" then
        local r = math.max(scale(11), math.floor(self.tile_size * .16))
        local cx, cy = x + math.floor((self.dimen.w + self.tile_size) / 2) - math.floor(r / 2), y + math.floor(r / 2)
        paintBadgeCircle(bb, cx, cy, r, Blitbuffer.COLOR_BLACK)
        bb:paintRect(cx - math.floor(r * .6), cy - scale(2), math.floor(r * 1.2), scale(4), Blitbuffer.COLOR_WHITE)
        self.remove_badge = { x = cx - r * 1.6, y = cy - r * 1.6, w = r * 3.2, h = r * 3.2 }
    end
    local unread_count = self.appdock and self.app and self.appdock.getUnreadNotificationCountForApp
        and self.appdock:getUnreadNotificationCountForApp(self.app.id) or 0
    if self.app and self.app.is_group and self.appdock and self.appdock.getUnreadNotificationCountForApp then
        unread_count = 0
        for _, member in ipairs(self.app.group_apps or {}) do
            unread_count = unread_count + self.appdock:getUnreadNotificationCountForApp(member.id)
        end
    end
    if unread_count > 0 then
        local icon_x = x + math.floor((self.dimen.w - self.tile_size) / 2)
        local radius = math.max(scale(3), math.floor(self.tile_size * .08))
        local center_x = icon_x + self.tile_size - radius - scale(2)
        local center_y = y + radius + scale(2)
        paintBadgeCircle(bb, center_x, center_y, radius + scale(1), CARD)
        paintBadgeCircle(bb, center_x, center_y, radius, PALETTE.notification_badge)
    end
    return result
end

function AppTile:onTapSelectAppTile(_, ges)
    if self.home and self.home.edit_mode then
        if self.is_dock_item then return true end
        local b, pos = self.remove_badge, ges and ges.pos
        if b and pos and pos.x >= b.x and pos.x < b.x + b.w and pos.y >= b.y and pos.y < b.y + b.h then
            self.appdock:togglePinned(self.app.id)
            self.home.selected_app_id = nil
            self.home:build()
            UIManager:setDirty(self.home, "ui")
            return true
        end
        self.home.selected_app_id = self.app.id
        self.home:build()
        UIManager:setDirty(self.home, "ui")
        return true
    end
    if self.app.is_group and self.home then
        self.home:showAppGroup(self.app)
        return true
    end
    self.appdock:launchApp(self.app, self.home)
    return true
end

function AppTile:onHoldSelectAppTile()
    if self.is_dock_item then return true end
    if self.home and self.home.edit_mode then
        self.appdock:showManager(self.home, self.app)
    else
        self.home:beginLayoutEdit(self.app.id)
    end
    return true
end

function AppTile:onPanMoveAppTile(_, gesture_event)
    if not self.home or not self.home.edit_mode or not gesture_event or not gesture_event.pos then return false end
    self.home.drag_app_id = self.app.id
    self.home.drag_pos = gesture_event.pos
    UIManager:setDirty(self.home, "fast")
    return true
end

function AppTile:onPanReleaseMoveAppTile(_, gesture_event)
    if not self.home or not self.home.edit_mode then return false end
    local pos = gesture_event and gesture_event.pos or self.home.drag_pos
    local moved = self.home:moveAppToPoint(self.app.id, pos)
    self.home.drag_app_id, self.home.drag_pos = nil, nil
    UIManager:setDirty(self.home, "ui")
    return moved or true
end

function AppDockHomeScreen:init()
    pcall(function() require("appdock_lowpower").bind(self.appdock) end)
    applyTheme(self.appdock)
    self.dimen = Screen:getSize()
    self.page = self.page or 1
    self.appdock:seedDefaults()
    self.appdock._home_screen = self

    if not self.appdock:isSimpleModeEnabled("homescreen") then
        self.ges_events = {
            SwipeHomePage = {
                GestureRange:new{ ges = "swipe", range = function() return self:_appGridSwipeRange() end },
            },
            -- The page follows the finger (appdock_pageslide). The whole screen counts here: the
            -- start position is checked inside, and a finger that leaves the band still ends the drag.
            PanHomePage = {
                GestureRange:new{ ges = "pan", range = function() return Geom:new{ x = 0, y = scale(90), w = self.dimen.w, h = self.dimen.h - scale(90) } end },
            },
            PanReleaseHomePage = {
                GestureRange:new{ ges = "pan_release", range = function() return Geom:new{ x = 0, y = 0, w = self.dimen.w, h = self.dimen.h } end },
            },
            RevealRecentApps = {
                GestureRange:new{ ges = "swipe", direction = "north", range = function() return bottomSwipeRange(self.dimen) end },
            },
            PullDownQuickSettings = {
                GestureRange:new{ ges = "pan", range = function() return Geom:new{ x = 0, y = 0, w = self.dimen.w, h = scale(90) } end },
            },
        }
    end

    -- Like Android: long-pressing empty home space starts layout editing, so
    -- the "Edit" chip only needs to be visible while editing.
    self.ges_events = self.ges_events or {}
    self.ges_events.HoldHomeEdit = {
        GestureRange:new{ ges = "hold", range = Geom:new{ x = 0, y = 0, w = self.dimen.w, h = self.dimen.h } },
    }

    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
        local page_up, page_down = DeviceControls.pageKeyGroups()
        if page_up then self.key_events.BrightnessUp = { { page_up } } end
        if page_down then self.key_events.BrightnessDown = { { page_down } } end
    end
    self._page_hold_shown = { up = false, down = false }
    self:build()
    self:_scheduleStoreWidgetRefresh()
end

function AppDockHomeScreen:_showBrightnessIndicator(state)
    self._brightness_notice = state
    self._brightness_notice_generation = (self._brightness_notice_generation or 0) + 1
    local generation = self._brightness_notice_generation
    -- Do not replace the homescreen tree while KOReader is still dispatching
    -- the physical-key event. On some readers that races the framebuffer
    -- repaint and leaves its temporary framebuffer object unset.
    UIManager:nextTick(function()
        if self._brightness_notice_generation ~= generation then return end
        local ok = pcall(function()
            self:build()
            UIManager:setDirty(self, "ui")
        end)
        if not ok then
            self._brightness_notice = nil
        end
    end)
    UIManager:scheduleIn(1.35, function()
        if self._brightness_notice_generation == generation then
            self._brightness_notice = nil
            UIManager:nextTick(function()
                local ok = pcall(function()
                    self:build()
                    UIManager:setDirty(self, "ui")
                end)
                if not ok then self._brightness_notice = nil end
            end)
        end
    end)
end
function AppDockHomeScreen:_pageKey(direction)
    self._page_hold_shown = self._page_hold_shown or { up = false, down = false }
    -- A fresh key-down starts a new press/hold gesture. The repeat handler
    -- below turns a real hardware hold into the power/screensaver action.
    self._page_hold_shown[direction] = false
    -- 3D cards: the page keys flip through the cards (back = previous card).
    -- A long press still opens the power menu / screensaver (_pageKeyRepeat).
    if self._cards3d then
        self._cards3d:flip(direction == "up" and -1 or 1)
        return true
    end
    local delta = direction == "up" and 10 or -10
    local state = DeviceControls.setBrightness(delta)
    if state then self:_showBrightnessIndicator(state) end
    return true
end
function AppDockHomeScreen:_pageKeyRepeat(direction)
    self._page_hold_shown = self._page_hold_shown or { up = false, down = false }
    if self._page_hold_shown[direction] then return true end
    self._page_hold_shown[direction] = true
    -- Do not replace the active UI tree while KOReader is still dispatching a
    -- hardware key-repeat. The 7.8.51 hold behavior is preserved; only the
    -- resulting overlay/saver is deferred until the event dispatch has ended.
    UIManager:nextTick(function()
        if direction == "up" then
            DeviceControls.showPowerMenu()
        else
            DeviceControls.showScreensaver()
        end
    end)
    return true
end
function AppDockHomeScreen:onKeyRepeat(key)
    local page_up, page_down = DeviceControls.pageKeyGroups()
    -- 3D cards: one key press = one card. Key repeats are swallowed (no hold
    -- action, no auto-flip), so a late or missing key release cannot make the
    -- cards run on.
    if self._cards3d then
        local is_page = (page_up and key and key.match and key:match({ page_up }))
            or (page_down and key and key.match and key:match({ page_down }))
        if is_page then return true end
    end
    if page_up and key and key.match and key:match({ page_up }) then return self:_pageKeyRepeat("up") end
    if page_down and key and key.match and key:match({ page_down }) then return self:_pageKeyRepeat("down") end
    return InputContainer.onKeyRepeat(self, key)
end
function AppDockHomeScreen:onBrightnessUp()
    return self:_pageKey("up")
end
function AppDockHomeScreen:onBrightnessDown()
    return self:_pageKey("down")
end
function AppDockHomeScreen:_appendBrightnessIndicator(dashboard)
    if self._brightness_notice then
        local indicator = DeviceControls.buildIndicator(self._brightness_notice)
        if indicator then table.insert(dashboard, indicator) end
    end
end

function AppDockHomeScreen:_scheduleStoreWidgetRefresh()
    if self._widget_tick then UIManager:unschedule(self._widget_tick) end
    if self.appdock:isSimpleModeEnabled("homescreen") then return end
    local has_visible_widget = false
    local widgets = self._store_widgets or self.appdock:getStoreWidgets()
    for _, widget in ipairs(widgets) do
        if self.appdock:isStoreWidgetEnabled(widget.widget_id) then has_visible_widget = true; break end
    end
    if not has_visible_widget then return end
    self._widget_tick = function()
        -- Rebuilding the whole homescreen is expensive on the Kobo; skip it
        -- while another screen or app is on top (it is rebuilt on the next
        -- tick after the user is back).
        local top = UIManager.getTopmostVisibleWidget and UIManager:getTopmostVisibleWidget()
        if top == self then
            self:build()
            UIManager:setDirty(self, "ui")
        end
        UIManager:scheduleIn(180, self._widget_tick)
    end
    UIManager:scheduleIn(180, self._widget_tick)
end

function AppDockHomeScreen:showAppSearch()
    local keyboard
    keyboard = AppDockKeyboard:new{
        title = _("Search AppDock apps"),
        placeholder = _("App name"),
        value = self.search_query or "",
        on_change = function(value)
            self.search_query = value or ""
            self:build()
            UIManager:setDirty(self, "ui")
        end,
        on_cancel = function() UIManager:close(keyboard) end,
        on_submit = function(value)
            self.search_query = value or ""
            self:build()
            UIManager:setDirty(self, "ui")
            -- Close after the touch dispatch has returned, so the keyboard
            -- is no longer destroyed from inside its own Done callback.
            UIManager:nextTick(function()
                if keyboard then UIManager:close(keyboard) end
            end)
        end,
    }
    UIManager:show(keyboard)
end

function AppDockHomeScreen:showAppGroup(group)
    if type(group) ~= "table" or group.is_group ~= true then return false end
    local members = type(self.appdock.getAppGroupApps) == "function"
        and self.appdock:getAppGroupApps(group.group_id or group.id) or group.group_apps or {}
    if #members == 0 then
        UIManager:show(InfoMessage:new{ text = _("This app group has no available apps.") })
        return false
    end
    -- Android-Stil: abgerundetes Fenster mit Logo, Form und Name jeder App.
    local panel_ok, GroupPanel = pcall(require, "appdock_grouppanel")
    if panel_ok and GroupPanel then
        local shown = pcall(GroupPanel.show, {
            appdock = self.appdock, home = self, group = group, members = members,
            AppTile = AppTile, scale = scale, card = function() return CARD end,
            ink = inkColor, palette = function() return PALETTE end,
            on_manage = function() self.appdock:showManager(self, group) end,
        })
        if shown then return true end
    end
    -- Fallback: einfache Liste.
    local dialog
    local buttons = {}
    for _, app in ipairs(members) do
        table.insert(buttons, { {
            text = app.title or app.id,
            callback = function()
                UIManager:close(dialog)
                UIManager:nextTick(function() self.appdock:launchApp(app, self) end)
            end,
        } })
    end
    table.insert(buttons, { {
        text = _("Manage group"),
        callback = function()
            UIManager:close(dialog)
            UIManager:nextTick(function() self.appdock:showManager(self, group) end)
        end,
    } })
    table.insert(buttons, { { text = _("Close"), callback = function() UIManager:close(dialog) end } })
    dialog = ButtonDialog:new{
        title = group.title or _("App group"),
        buttons = buttons,
        rows_per_page = { 5, 6, 7 },
    }
    UIManager:show(dialog)
    return true
end

-- The DuckDuckGo bar hands the typed query to AppDock's JavaScript-free Web
-- Browser DApp, which already renders html.duckduckgo.com results.
function AppDockHomeScreen:showWebSearch()
    local keyboard
    keyboard = AppDockKeyboard:new{
        title = _("DuckDuckGo"),
        placeholder = _("Search the web privately"),
        value = self.web_query or "",
        on_cancel = function() UIManager:close(keyboard) end,
        on_submit = function(value)
            local query = (value or ""):gsub("^%s+", ""):gsub("%s+$", "")
            UIManager:nextTick(function()
                if keyboard then UIManager:close(keyboard) end
                self:runWebSearch(query)
            end)
        end,
    }
    UIManager:show(keyboard)
end

function AppDockHomeScreen:runWebSearch(query)
    query = type(query) == "string" and query:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if query == "" then return false end
    self.web_query = query
    local manager = self.appdock and self.appdock:getDAppManager()
    if not manager then return false end
    if type(manager.openWebSearch) == "function" then
        return manager:openWebSearch(query, self) and true or false
    end
    if type(manager.activate) == "function" then
        manager:activate("web_browser", self)
        return true
    end
    return false
end

function AppDockHomeScreen:_pageInfo(apps, per_page)
    per_page = math.max(1, tonumber(per_page) or 6)
    local pages = math.max(1, math.ceil(#apps / per_page))
    if self.page > pages then self.page = pages end
    local first = (self.page - 1) * per_page + 1
    local visible = {}
    for index = first, math.min(first + per_page - 1, #apps) do
        table.insert(visible, apps[index])
    end
    return visible, pages
end

function AppDockHomeScreen:_appGridSwipeRange()
    local layout = self.normal_layout or {}
    local top = tonumber(layout.grid_y) or scale(180)
    local grid_height = tonumber(layout.grid_height) or scale(260)
    return Geom:new{ x = 0, y = top, w = self.dimen.w, h = grid_height }
end

function AppDockHomeScreen:_pageCount()
    local layout = self.normal_layout or self.simple_layout or {}
    return math.max(1, tonumber(layout.page_count) or 1)
end

function AppDockHomeScreen:_showPage(page)
    local shelf = Features and (Features.isShelfEnabled(self.appdock) or Tabs.enabled(self.appdock))
    page = tonumber(page) or self.page
    -- Page 0 is the shelf (Features > Shelf), placed before the app pages.
    if shelf and page < 1 then
        if self.shelf_view then return false end
        self.shelf_view = true
        if Features and Features.isShelfEnabled(self.appdock) then
            local cfg = Features.config(self.appdock).shelf
            if not cfg.hint_done then
                cfg.hint_done = true
                if self.appdock._saveSettings then self.appdock:_saveSettings() end
            end
        end
        self:build()
        UIManager:setDirty(self, "ui")
        return true
    end
    local page_count = self:_pageCount()
    page = math.max(1, math.min(page_count, page))
    if page == self.page and not self.shelf_view then return false end
    if PageSlide and not self._slide_internal and not self.shelf_view then
        -- Slide the apps and widgets; falls back to the instant switch below when not ready.
        local started = PageSlide.start(self, page, function()
            self._slide_internal = true
            pcall(self._showPage, self, page)
            self._slide_internal = false
        end)
        if started then return true end
    end
    if self._slide_internal then self._slide_keep = true end
    self.shelf_view = false
    self.page = page
    self:build()
    UIManager:setDirty(self, "ui")
    return true
end

function AppDockHomeScreen:beginLayoutEdit(selected_app_id)
    -- Honeycomb and 3D cards have no grid to rearrange; hold opens the app manager there.
    if HoneycombMode and HoneycombMode.isEnabled(self.appdock) then return false end
    if CardsMode and CardsMode.isEnabled(self.appdock) then return false end
    self.edit_mode = true
    self.selected_app_id = selected_app_id
    self.drag_app_id, self.drag_pos = nil, nil
    self:build()
    UIManager:setDirty(self, "ui")
    return true
end

function AppDockHomeScreen:finishLayoutEdit()
    self.edit_mode = false
    self.drag_app_id, self.drag_pos, self.selected_app_id = nil, nil, nil
    self:build()
    UIManager:setDirty(self, "ui")
    return true
end

function AppDockHomeScreen:moveAppToPoint(app_id, pos)
    local layout = self.normal_layout or self.simple_layout
    if not self.edit_mode or not layout or not pos then return false end
    local position, total = self.appdock:getPinnedPosition(app_id)
    if not position then return false end
    local columns = math.max(1, tonumber(layout.grid_columns or layout.columns) or 3)
    local rows = math.max(1, tonumber(layout.grid_rows or layout.rows) or 3)
    local page_size = tonumber(layout.page_size) or columns * rows
    local cell_width = tonumber(layout.cell_width) or (layout.grid_width or self.dimen.w) / columns
    local grid_x, grid_y = tonumber(layout.grid_x) or 0, tonumber(layout.grid_y) or 0
    local row_pitch = tonumber(layout.row_pitch) or math.max(1, (layout.grid_height or self.dimen.h) / rows)
    local col = math.max(0, math.min(columns - 1, math.floor((pos.x - grid_x) / math.max(1, cell_width))))
    local row = math.max(0, math.min(rows - 1, math.floor((pos.y - grid_y) / math.max(1, row_pitch))))
    local target = math.max(1, math.min(total, (self.page - 1) * page_size + row * columns + col + 1))
    local moved = self.appdock:movePinned(app_id, target - position)
    if moved then self:build(); UIManager:setDirty(self, "ui") end
    return moved
end

function AppDockHomeScreen:adjustStoreWidgetScale(widget_id, delta)
    if not self.appdock or type(self.appdock.adjustStoreWidgetScale) ~= "function" then return false end
    local result = self.appdock:adjustStoreWidgetScale(widget_id, delta)
    if result then self:build(); UIManager:setDirty(self, "ui") end
    return result
end

function AppDockHomeScreen:moveStoreWidgetToPoint(widget_id, x, y)
    if y == nil then y, x = x, nil end
    local positions = self.normal_layout and self.normal_layout.widget_positions or {}
    local target_id, nearest = nil, nil
    for _, item in pairs(positions) do
        local center_x = item.x and item.x + (item.width or 0) / 2
        local center_y = item.y + item.height / 2
        local distance = x and center_x and math.sqrt((x - center_x) ^ 2 + (y - center_y) ^ 2)
            or math.abs(y - center_y)
        if not nearest or distance < nearest then target_id, nearest = item.widget_id, distance end
    end
    if not target_id or target_id == widget_id then return false end
    local current_position = self.appdock:getStoreWidgetPosition(widget_id)
    local target_position = self.appdock:getStoreWidgetPosition(target_id)
    if not current_position or not target_position then return false end
    local moved = self.appdock:moveStoreWidget(widget_id, target_position - current_position)
    if moved then self:build(); UIManager:setDirty(self, "ui") end
    return moved
end

function AppDockHomeScreen:onPanHomePage(_, ges)
    if not PageSlide then return false end
    local ok, handled = pcall(PageSlide.onPan, self, ges)
    return ok and handled == true
end

function AppDockHomeScreen:onPanReleaseHomePage(_, ges)
    if not PageSlide then return false end
    local ok, handled = pcall(PageSlide.onPanRelease, self, ges)
    return ok and handled == true
end

function AppDockHomeScreen:onSwipeHomePage(_, gesture_event)
    if PageSlide and gesture_event and PageSlide.onSwipe(self, gesture_event) then return true end
    if PageSlide and PageSlide.busy(self) then return true end
    if self.appdock:isSimpleModeEnabled("homescreen") or not gesture_event then return false end
    if gesture_event.direction == "west" then
        return self:_showPage(self.shelf_view and 1 or self.page + 1)
    elseif gesture_event.direction == "east" then
        if self.shelf_view then return false end
        if self.page == 1 and Features and (Features.isShelfEnabled(self.appdock) or Tabs.enabled(self.appdock)) then return self:_showPage(0) end
        return self:_showPage(self.page - 1)
    end
    return false
end

-- Pulling down from the top edge opens the dropdown; it then follows the finger.
function AppDockHomeScreen:onPullDownQuickSettings(_, ges)
    if not ges or not ges.pos or (ges.direction and ges.direction ~= "south") then return false end
    local QuickSettings = require("appdock_quicksettings")
    QuickSettings:show{ appdock = self.appdock, home = self, drag_start_y = ges.pos.y }
    return true
end

function AppDockHomeScreen:onRevealRecentApps()
    if self.appdock:isSimpleModeEnabled("homescreen") then return false end
    local manager = self.appdock and self.appdock:getDAppManager()
    if manager and type(manager.showRecentDrawer) == "function" then
        manager:showRecentDrawer(self, self)
        return true
    end
    return false
end

function AppDockHomeScreen:_navControl(symbol, x, y, callback)
    local size = scale(30)
    return AppTile:new{
        appdock = self.appdock,
        home = self,
        app = { id = "system:page_control", title = "" },
        symbol = symbol,
        tile_size = size,
        label_height = 0,
        background = PALETTE.surface_variant,
        foreground = PALETTE.on_surface_variant,
        onTapSelectAppTile = function(tile)
            callback(tile)
            return true
        end,
        onHoldSelectAppTile = function()
            return true
        end,
        overlap_offset = { x, y },
    }
end

function AppDockHomeScreen:showQuickSettings()
    local QuickSettings = require("appdock_quicksettings")
    QuickSettings:show{
        appdock = self.appdock,
        home = self,
    }
end

function AppDockHomeScreen:_addTopSystemLineStyled(dashboard, width, margin, glance_mode)
    local widgets = self.appdock.settings.widgets
    local left_text, left_color, left_size = "", PALETTE.on_surface, scale(14)
    if glance_mode then
        -- The big clock below owns the time; the corner carries a greeting.
        left_text, left_color, left_size = greetingText():upper(), PALETTE.on_surface_variant, scale(13)
    elseif widgets.clock then
        left_text = os.date("%H:%M")
    end
    table.insert(dashboard, TextWidget:new{
        text = left_text,
        face = safeFace("smallinfofont", left_size),
        fgcolor = left_color,
        bold = true,
        overlap_offset = { margin, scale(10) },
    })

    local right_text = widgets.status and safeBatteryText() or nil
    local level
    if right_text then
        level = tonumber(right_text:match("(%d+)%%"))
        right_text = right_text:match("(%d+%%)") or right_text
    end
    local quick_size = scale(28)
    local right_edge = width - margin
    local quick_x = right_edge - quick_size
    if right_text then
        local right = TextWidget:new{
            text = right_text,
            face = Font:getFace("smallinfofont", scale(13)),
            fgcolor = PALETTE.on_surface,
            bold = true,
        }
        local text_size = right:getSize()
        local glyph_w, glyph_h, glyph_gap = scale(22), scale(11), scale(5)
        local content_w = text_size.w + (level and (glyph_gap + glyph_w) or 0)
        local pad_x, pill_h, pill_y = scale(11), scale(26), scale(6)
        local pill_w = content_w + 2 * pad_x
        local pill_x = right_edge - pill_w
        local color_panel = Screen:isColorEnabled()
        table.insert(dashboard, FrameContainer:new{
            width = pill_w, height = pill_h, padding = 0,
            bordersize = color_panel and 0 or math.max(1, scale(1)),
            color = PALETTE.outline,
            radius = math.floor(pill_h / 2),
            background = color_panel and mixColor(PALETTE.surface, PALETTE.surface_variant, .6) or PALETTE.background,
            emptySizedWidget(pill_w, pill_h),
            overlap_offset = { pill_x, pill_y },
        })
        local cursor = pill_x + pad_x
        if level then
            table.insert(dashboard, BatteryGlyph:new{
                level = level, width = glyph_w, height = glyph_h,
                ink = level <= 15 and PALETTE.notification_badge or PALETTE.on_surface,
                overlap_offset = { cursor, pill_y + math.floor((pill_h - glyph_h) / 2) },
            })
            cursor = cursor + glyph_w + glyph_gap
        end
        right.overlap_offset = { cursor, pill_y + math.floor((pill_h - text_size.h) / 2) }
        table.insert(dashboard, right)
        quick_x = pill_x - scale(10) - quick_size
    end
    local expressive = type(self.appdock.isExpressiveUiEnabled) == "function" and self.appdock:isExpressiveUiEnabled()
    table.insert(dashboard, AppTile:new{
        appdock = self.appdock,
        home = self,
        app = { id = "system:quick_settings", title = "" },
        symbol = "⌄",
        tile_size = quick_size,
        label_height = 0,
        background = expressive and PALETTE.primary_container or PALETTE.surface_variant,
        foreground = expressive and PALETTE.on_primary_container or PALETTE.on_surface_variant,
        onTapSelectAppTile = function()
            self:showQuickSettings()
            return true
        end,
        onHoldSelectAppTile = function()
            return true
        end,
        overlap_offset = { quick_x, scale(5) },
    })
end

-- Hero header: a big clock on the left, weekday + date block (with an accent
-- bar) on the right.
function AppDockHomeScreen:_addGlanceStyled(dashboard, width, margin, y)
    local clock = TextWidget:new{
        text = os.date("%H:%M"),
        face = safeFace("infofont", Theme.adjustText(self.appdock, scale(44), scale(28))),
        fgcolor = PALETTE.on_surface,
        bold = true,
        padding = 0,
        overlap_offset = { margin, y },
    }
    local clock_h = clock:getSize().h
    table.insert(dashboard, clock)

    local small = Theme.adjustText(self.appdock, scale(17), scale(12))
    local max_w = math.floor((width - 2 * margin) * .42)
    local weekday = TextWidget:new{
        text = os.date("%A"), face = safeFace("smallinfofont", small),
        fgcolor = PALETTE.on_surface, bold = true, max_width = max_w, padding = 0,
    }
    local date = TextWidget:new{
        text = os.date("%d %B"), face = safeFace("smallinfofont", small),
        fgcolor = PALETTE.on_surface_variant, max_width = max_w, padding = 0,
    }
    local wd, dd = weekday:getSize(), date:getSize()
    local line_gap = scale(2)
    local block_w = math.max(wd.w, dd.w)
    local block_h = wd.h + dd.h + line_gap
    local block_x = width - margin - block_w
    local block_y = y + math.max(0, math.floor((clock_h - block_h) / 2))
    local bar_w = math.max(3, scale(4))
    table.insert(dashboard, FrameContainer:new{
        width = bar_w, height = block_h, padding = 0, bordersize = 0,
        radius = math.floor(bar_w / 2),
        background = Screen:isColorEnabled() and PALETTE.on_primary_container or PALETTE.outline,
        emptySizedWidget(bar_w, block_h),
        overlap_offset = { block_x - scale(14), block_y },
    })
    weekday.overlap_offset = { width - margin - wd.w, block_y }
    date.overlap_offset = { width - margin - dd.w, block_y + wd.h + line_gap }
    table.insert(dashboard, weekday)
    table.insert(dashboard, date)

    -- Halftone bridge: dots that grow from the clock toward the date block.
    pcall(function()
        local pitch = scale(9)
        local clock_w = clock:getSize().w
        local x_start = margin + clock_w + scale(26)
        local avail = block_x - scale(30) - x_start
        local cols = math.min(10, math.floor(avail / pitch) - 1)
        if cols >= 3 then
            local rows = 3
            table.insert(dashboard, OrnamentDots:new{
                cols = cols, rows = rows, pitch = pitch, ink = HAIR,
                overlap_offset = { x_start, y + math.floor((clock_h - rows * pitch) / 2) },
            })
        end
    end)

    -- Day progress: a slim track under the clock with a knob at "now".
    pcall(function()
        local now = os.date("*t")
        local frac = math.max(0, math.min(1, ((now.hour or 0) * 60 + (now.min or 0)) / 1440))
        local track_w = width - 2 * margin
        local track_h = math.max(5, scale(6))
        local track_y = y + clock_h + scale(10)
        local color_panel = Screen:isColorEnabled()
        table.insert(dashboard, FrameContainer:new{
            width = track_w, height = track_h, padding = 0, bordersize = 0,
            radius = math.floor(track_h / 2),
            background = HAIR,
            emptySizedWidget(track_w, track_h),
            overlap_offset = { margin, track_y },
        })
        local fill_w = math.max(track_h, math.floor(track_w * frac))
        table.insert(dashboard, FrameContainer:new{
            width = fill_w, height = track_h, padding = 0, bordersize = 0,
            radius = math.floor(track_h / 2),
            background = color_panel and PALETTE.duckduckgo or inkColor(),
            emptySizedWidget(fill_w, track_h),
            overlap_offset = { margin, track_y },
        })
        local knob = track_h + scale(10)
        local knob_x = math.max(margin, math.min(margin + track_w - knob, margin + fill_w - math.floor(knob / 2)))
        table.insert(dashboard, FrameContainer:new{
            width = knob, height = knob, padding = 0,
            bordersize = math.max(2, scale(2)), color = LINE,
            radius = math.floor(knob / 2),
            background = color_panel and PALETTE.duckduckgo or CARD,
            emptySizedWidget(knob, knob),
            overlap_offset = { knob_x, track_y + math.floor((track_h - knob) / 2) },
        })
    end)
end

function AppDockHomeScreen:_addTopSystemLinePlain(dashboard, width, margin)
    local left = TextWidget:new{
        text = self.appdock.settings.widgets.clock and os.date("%H:%M") or "",
        face = Font:getFace("smallinfofont", scale(14)),
        fgcolor = PALETTE.on_surface,
        bold = true,
        overlap_offset = { margin, scale(10) },
    }
    table.insert(dashboard, left)

    local right_text = self.appdock.settings.widgets.status and safeBatteryText() or nil
    local level
    if right_text then
        level = tonumber(right_text:match("(%d+)%%"))
        right_text = right_text:match("(%d+%%)") or right_text
    end
    local quick_size = scale(28)
    local right_edge = width - margin
    local quick_x = right_edge - quick_size
    if right_text then
        local right = TextWidget:new{
            text = right_text,
            face = Font:getFace("smallinfofont", scale(13)),
            fgcolor = PALETTE.on_surface,
        }
        local text_size = right:getSize()
        local total = text_size.w
        right.overlap_offset = { right_edge - text_size.w, scale(11) }
        table.insert(dashboard, right)
        if level then
            local glyph_w, glyph_h, glyph_gap = scale(22), scale(11), scale(5)
            table.insert(dashboard, BatteryGlyph:new{
                level = level, width = glyph_w, height = glyph_h, ink = PALETTE.on_surface,
                overlap_offset = {
                    right_edge - text_size.w - glyph_gap - glyph_w,
                    scale(11) + math.floor((text_size.h - glyph_h) / 2),
                },
            })
            total = total + glyph_gap + glyph_w
        end
        quick_x = right_edge - total - scale(12) - quick_size
    end
    local expressive = type(self.appdock.isExpressiveUiEnabled) == "function" and self.appdock:isExpressiveUiEnabled()
    table.insert(dashboard, AppTile:new{
        appdock = self.appdock,
        home = self,
        app = { id = "system:quick_settings", title = "" },
        symbol = "⌄",
        tile_size = quick_size,
        label_height = 0,
        background = expressive and PALETTE.primary_container or PALETTE.surface_variant,
        foreground = expressive and PALETTE.on_primary_container or PALETTE.on_surface_variant,
        onTapSelectAppTile = function()
            self:showQuickSettings()
            return true
        end,
        onHoldSelectAppTile = function()
            return true
        end,
        overlap_offset = { quick_x, scale(5) },
    })
end

function AppDockHomeScreen:_addGlancePlain(dashboard, width, margin, y)
    table.insert(dashboard, TextWidget:new{
        text = os.date("%a, %b %d"),
        face = Font:getFace("infofont", Theme.adjustText(self.appdock, scale(26), scale(18))),
        fgcolor = PALETTE.on_surface,
        max_width = width - 2 * margin,
        padding = 0,
        overlap_offset = { margin, y },
    })
end

function AppDockHomeScreen:_addTopSystemLine(dashboard, width, margin, glance_mode)
    local staged = {}
    if pcall(self._addTopSystemLineStyled, self, staged, width, margin, glance_mode) then
        for _, widget in ipairs(staged) do table.insert(dashboard, widget) end
    else
        self:_addTopSystemLinePlain(dashboard, width, margin)
    end
end

function AppDockHomeScreen:_addGlance(dashboard, width, margin, y)
    local staged = {}
    if pcall(self._addGlanceStyled, self, staged, width, margin, y) then
        for _, widget in ipairs(staged) do table.insert(dashboard, widget) end
    else
        self:_addGlancePlain(dashboard, width, margin, y)
    end
end

local function addEditGridCells(container, columns, rows, x, y, cell_width, row_pitch, cell_height)
    for row = 0, rows - 1 do
        for col = 0, columns - 1 do
            local cell_width_inner = math.max(scale(12), cell_width - scale(5))
            local cell_height_inner = math.max(scale(12), cell_height - scale(4))
            table.insert(container, FrameContainer:new{
                width = cell_width_inner,
                height = cell_height_inner,
                padding = 0,
                bordersize = scale(1),
                color = PALETTE.outline,
                radius = scale(8),
                background = PALETTE.surface,
                emptySizedWidget(cell_width_inner, cell_height_inner),
                overlap_offset = { x + col * cell_width + scale(2), y + row * row_pitch },
            })
        end
    end
end

function AppDockHomeScreen:_buildSimpleMode(width, height)
    local margin = scale(16)
    local column_gap, row_gap, label_height = scale(12), scale(14), scale(22)
    local apps = self.appdock:getPinnedApps()
    local visible_apps, page_count = self:_pageInfo(apps, 12)
    local grid_width = width - 2 * margin
    local by_width = math.floor((grid_width - 3 * column_gap) / 4)
    local by_height = math.floor((height - 2 * margin - 2 * row_gap - 3 * label_height) / 3)
    local tile_size = math.max(scale(40), math.min(by_width, by_height, scale(92)))
    local grid_height = 3 * (tile_size + label_height) + 2 * row_gap
    local grid_y = math.max(margin, math.floor((height - grid_height) / 2))
    local grid_x = math.floor((width - (4 * tile_size + 3 * column_gap)) / 2)
    local dashboard = OverlapGroup:new{
        dimen = Geom:new{ w = width, h = height },
        allow_mirroring = false,
        FrameContainer:new{
            width = width, height = height, padding = 0, bordersize = 0,
            background = PALETTE.background,
            emptySizedWidget(width, height),
        },
    }
    local cell_width = tile_size + column_gap
    local row_pitch = tile_size + label_height + row_gap
    if self.edit_mode then
        addEditGridCells(dashboard, 4, 3, grid_x, grid_y, cell_width, row_pitch, tile_size + label_height)
    end
    for index, app in ipairs(visible_apps) do
        local col = (index - 1) % 4
        local row = math.floor((index - 1) / 4)
        local tone = toneFor(app, index)
        table.insert(dashboard, AppTile:new{
            appdock = self.appdock,
            home = self,
            app = app,
            tile_size = tile_size,
            label_height = label_height,
            shape = self.appdock.settings.layout.logo_shape,
            background = tone.background,
            foreground = tone.foreground,
            gradient = tone.gradient,
            overlap_offset = {
                grid_x + col * (tile_size + column_gap),
                grid_y + row * (tile_size + label_height + row_gap),
            },
        })
    end
    if page_count > 1 then
        table.insert(dashboard, PageDots:new{
            home = self, count = page_count, page = self.page, width = width,
            overlap_offset = { 0, height - scale(40) },
        })
    end
    self:_addTopSystemLine(dashboard, width, margin)
    if grid_y > scale(58) then
        table.insert(dashboard, TextWidget:new{
            text = self.edit_mode and _("Drag to move · − removes") or appSectionLabel(#apps),
            face = Font:getFace("smallinfofont", Theme.adjustText(self.appdock, scale(14), scale(10))),
            fgcolor = PALETTE.on_surface_variant,
            bold = true,
            padding = 0,
            max_width = width - 2 * margin - scale(92),
            overlap_offset = { margin, margin + scale(38) },
        })
    end
        if self.edit_mode then
            local add = HomeEditButton:new{
                home = self, title = "+ Apps", width = scale(88), height = scale(32),
                overlap_offset = { width - margin - scale(174), margin + scale(38) },
            }
            add.onTapToggleHomeEdit = function() self.appdock:showManager(self); return true end
            table.insert(dashboard, add)
        end
        table.insert(dashboard, HomeEditButton:new{
            home = self, title = self.edit_mode and _("Done") or _("Edit"), width = scale(78), height = scale(32),
            overlap_offset = { width - margin - scale(78), margin + scale(38) },
        })
    self.simple_layout = {
        columns = 4, rows = 3, grid_columns = 4, grid_rows = 3,
        tile_size = tile_size, app_count = #visible_apps, page_count = page_count,
        page_size = 12, grid_x = grid_x, grid_y = grid_y,
        grid_width = 4 * tile_size + 3 * column_gap,
        grid_height = grid_height, cell_width = cell_width, row_pitch = row_pitch,
        app_section = true,
    }
    self:_appendBrightnessIndicator(dashboard)
    self[1] = dashboard
end

function AppDockHomeScreen:build()
    local width, height = self.dimen.w, self.dimen.h
    self._slide_range = nil   -- set again by the normal layout below (page slide)
    if self.appdock:isSimpleModeEnabled("homescreen") then
        self:_buildSimpleMode(width, height)
        return
    end
    if self._honeycomb then
        self._honeycomb:stop()
        self._honeycomb = nil
    end
    if self._cards3d then
        self._cards3d:stop()
        self._cards3d = nil
    end
    if CardsMode and CardsMode.isEnabled(self.appdock) then
        self.shelf_view = false
        if Tabs.enabled(self.appdock) then
            self:_buildCards3D(width, height - Tabs.height())
            self:_appendTabs(self[1], "home")
        else
            self:_buildCards3D(width, height)
        end
        return
    end
    if HoneycombMode and HoneycombMode.isEnabled(self.appdock) then
        self.shelf_view = false
        if Tabs.enabled(self.appdock) then
            self:_buildHoneycomb(width, height - Tabs.height())
            self:_appendTabs(self[1], "home")
        else
            self:_buildHoneycomb(width, height)
        end
        return
    end
    local tabbed = Tabs.enabled(self.appdock)
    local shelf_on = Features and Features.isShelfEnabled(self.appdock) or false
    if self.shelf_view and Features and (shelf_on or tabbed) then
        self:_buildShelfPage(width, height)
        return
    end
    self.shelf_view = false
    if tabbed then shelf_on = false end -- the bar replaces the shelf dot and glow
    local expressive = type(self.appdock.isExpressiveUiEnabled) == "function" and self.appdock:isExpressiveUiEnabled()
    local margin = scale(22)
    local top_line_height = scale(30)
    local show_glance = self.page == 1 and self.appdock.settings.widgets.clock == true
    local glance_height = show_glance and scale(104) or 0
    local search_y = top_line_height + glance_height + scale(14)
    local ddg_search_height = scale(60)
    local layout = self.appdock.settings.layout or {}
    local label_height = scale(24)
    local label_gap = scale(4)
    local search_query = (self.search_query or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    local searching_apps = layout.search_enabled and search_query ~= ""
    local catalog = type(self.appdock.getAppCatalog) == "function" and self.appdock:getAppCatalog() or nil
    local pinned_apps, apps
    if searching_apps and type(catalog) == "table" then
        apps = {}
        for _, app in pairs(catalog or {}) do
            if type(app) == "table" and type(app.id) == "string" then
                table.insert(apps, app)
            end
        end
        local sort_keys = {}
        for _, app in ipairs(apps) do sort_keys[app] = (app.title or ""):lower() end
        table.sort(apps, function(left, right)
            local left_title, right_title = sort_keys[left], sort_keys[right]
            if left_title == right_title then return left.id < right.id end
            return left_title < right_title
        end)
    else
        pinned_apps = self.appdock:getPinnedApps(catalog)
        apps = pinned_apps
    end
    if searching_apps then
        local filtered = {}
        for _, app in ipairs(apps) do
            if (app.title or ""):lower():find(search_query, 1, true) then table.insert(filtered, app) end
        end
        apps = filtered
    end
    local page_size = 9
    local visible_apps, page_count = self:_pageInfo(apps, page_size)

    local dashboard = OverlapGroup:new{
        dimen = Geom:new{ w = width, h = height },
        allow_mirroring = false,
        -- A theme gradient (Aurora, 9.6.0) replaces the flat page color.
        Gradient.background(width, height, function()
            return FrameContainer:new{
                width = width,
                height = height,
                padding = 0,
                bordersize = 0,
                background = PALETTE.background,
                emptySizedWidget(width, height),
            }
        end, self.appdock),
    }

    local wallpaper = Wallpaper.build(self.appdock, width, height)
    if wallpaper then
        wallpaper.overlap_offset = { 0, 0 }
        table.insert(dashboard, wallpaper)
    end
    -- The hero card must enclose every bar that sits in the header zone.
    local ddg_on = self.page == 1 and layout.ddg_search ~= false
    local hero_content_bottom = search_y + (ddg_on and ddg_search_height or 0)
    if layout.search_enabled then
        hero_content_bottom = hero_content_bottom + (ddg_on and scale(8) or 0) + scale(38)
    end
    local hero_h = hero_content_bottom + scale(20)
    -- Hero card: floats with a hard shadow; its top edge runs off-screen. A
    -- user wallpaper keeps showing through (outline only, no fill).
    pcall(function()
        local inset = scale(10)
        local card_w = width - 2 * inset
        local card_h = hero_h
        local card_r = scale(30)
        addShadow(dashboard, self.appdock, inset, -card_r, card_w, card_h + card_r, card_r)
        table.insert(dashboard, FrameContainer:new{
            width = card_w, height = card_h + card_r, padding = 0,
            bordersize = math.max(2, scale(2)), color = LINE,
            radius = card_r,
            background = (not wallpaper) and PAPER or nil,
            emptySizedWidget(card_w, card_h + card_r),
            overlap_offset = { inset, -card_r },
        })
        table.insert(dashboard, HeroBackdrop:new{
            width = card_w, height = card_h, overlap_offset = { inset, 0 },
        })
    end)

    self:_addTopSystemLine(dashboard, width, margin, show_glance)
    if show_glance then self:_addGlance(dashboard, width, margin, top_line_height - scale(2)) end
    -- Page slide: everything from here to the app grid moves with a swipe; the layers above stay.
    local slide_first = #dashboard + 1
    local block_y = search_y
    -- The DuckDuckGo bar belongs to the first homescreen page only: swiping to
    -- the next app page keeps the grid uncluttered.
    if self.page == 1 and layout.ddg_search ~= false then
        local bar_height = ddg_search_height
        addShadow(dashboard, self.appdock, margin, block_y, width - 2 * margin, bar_height, math.floor(bar_height / 2))
        table.insert(dashboard, DuckDuckGoBar:new{
            appdock = self.appdock, home = self, width = width - 2 * margin, height = bar_height,
            query = self.web_query or "", overlap_offset = { margin, block_y },
        })
        block_y = block_y + bar_height + scale(8)
    end
    local card_y = block_y
    if layout.search_enabled then
        table.insert(dashboard, SearchBar:new{
            appdock = self.appdock, home = self, width = width - 2 * margin, height = scale(38),
            query = self.search_query or "", overlap_offset = { margin, block_y },
        })
        card_y = block_y + scale(38) + scale(12)
    end
    -- Keep the info cards clear of the hero card and its shadow.
    card_y = math.max(card_y, hero_h + scale(16))
    local show_status_card = not self.edit_mode and self.appdock.settings.widgets.status == true
    local show_reading_card = not self.edit_mode and self.appdock.settings.widgets.reading_hint == true
    local visible_widgets = {}
    local store_widgets = self.appdock:getStoreWidgets()
    self._store_widgets = store_widgets
    for _, widget in ipairs(store_widgets) do
        if self.appdock:isStoreWidgetEnabled(widget.widget_id) then table.insert(visible_widgets, widget) end
    end

    local recent_apps = {}
    if type(self.appdock.getRecentApps) == "function" then
        local ok, loaded_apps = pcall(self.appdock.getRecentApps, self.appdock, 4, catalog)
        if ok and type(loaded_apps) == "table" then recent_apps = loaded_apps end
    end
    local actual_recent_count = #recent_apps
    local shortcut_apps, seen_shortcuts = {}, {}
    for _, app in ipairs(recent_apps) do
        if #shortcut_apps >= 4 then break end
        if type(app) == "table" and type(app.id) == "string" and not seen_shortcuts[app.id] then
            shortcut_apps[#shortcut_apps + 1] = app
            seen_shortcuts[app.id] = true
        end
    end
    if #shortcut_apps < 4 then
        if not pinned_apps then pinned_apps = self.appdock:getPinnedApps(catalog) end
        for _, app in ipairs(pinned_apps) do
            if #shortcut_apps >= 4 then break end
            if type(app) == "table" and type(app.id) == "string" and app.id ~= "system:manage" and app.id ~= "system:open_apps" and not seen_shortcuts[app.id] then
                shortcut_apps[#shortcut_apps + 1] = app
                seen_shortcuts[app.id] = true
            end
        end
    end

    local dock_apps = {}
    for _, app in ipairs(shortcut_apps) do dock_apps[#dock_apps + 1] = app end
    local all_apps_app
    if type(catalog) == "table" and catalog["system:manage"] then
        all_apps_app = catalog["system:manage"]
    elseif type(self.appdock.getSystemApps) == "function" then
        local ok, system_apps = pcall(self.appdock.getSystemApps, self.appdock)
        if ok and type(system_apps) == "table" then
            for _, app in ipairs(system_apps) do
                if app.id == "system:manage" then all_apps_app = app; break end
            end
        end
    end
    if not all_apps_app then
        all_apps_app = {
            id = "system:manage", title = _("All apps"),
            callback = function(home) self.appdock:showManager(home) end,
        }
    end
    -- Das 9-Punkte-Symbol oeffnet "Alle Apps".
    local drawer_app = {}
    for key, value in pairs(all_apps_app) do drawer_app[key] = value end
    drawer_app.actions = nil
    drawer_app.callback = function(home) self.appdock:getDAppManager():showAllApps(home or self, home or self) end
    dock_apps[#dock_apps + 1] = drawer_app
    if tabbed then dock_apps = {} end

    local row_gap = scale(8)
    local tile_gap = scale(math.max(8, math.min(34, tonumber(layout.app_spacing) or 16)))
    local dock_gap = scale(10)
    local dock_padding = scale(10)
    local dock_inner_width = width - 2 * margin - 2 * dock_padding
    local dock_slot_width = math.floor((dock_inner_width - math.max(0, #dock_apps - 1) * dock_gap) / math.max(1, #dock_apps))
    local dock_tile_size = math.max(scale(42), math.min(scale(64), math.floor(dock_slot_width)))
    local dock_height = 2 * dock_padding + dock_tile_size
    local dock_y = height - margin - dock_height
    if tabbed then dock_y = height - Tabs.height() - scale(4) end
    local info_card_height = scale(92)
    local widget_gap = scale(10)
    local widget_columns = #visible_widgets > 1 and 2 or 1
    local widget_cell_width = math.floor((width - 2 * margin - (widget_columns - 1) * widget_gap) / widget_columns)
    local widget_metrics = {}
    local widget_slots = {}
    local widget_scales = layout.widget_scales or {}
    local next_widget_row, next_widget_col = 0, 0
    for _, widget in ipairs(visible_widgets) do
        local factor = math.max(.75, math.min(1.5, tonumber(widget_scales[widget.widget_id]) or 1))
        local span = widget_columns == 2 and factor > 1 and 2 or 1
        if span == 2 and next_widget_col > 0 then
            next_widget_row, next_widget_col = next_widget_row + 1, 0
        end
        local slot_index = #widget_slots + 1
        widget_slots[slot_index] = { row = next_widget_row, col = next_widget_col, span = span }
        widget_metrics[widget.widget_id] = {
            factor = factor,
            width = math.floor((span == 2 and width - 2 * margin or widget_cell_width) * math.min(1, factor)),
            height = scale(112 * factor),
        }
        if span == 2 then
            next_widget_row, next_widget_col = next_widget_row + 1, 0
        else
            next_widget_col = next_widget_col + 1
            if next_widget_col >= widget_columns then next_widget_row, next_widget_col = next_widget_row + 1, 0 end
        end
    end
    local function measureWidgetRows()
        local row_count = 0
        local row_heights = {}
        for index, widget in ipairs(visible_widgets) do
            local row = widget_slots[index] and widget_slots[index].row or math.floor((index - 1) / widget_columns)
            row_count = math.max(row_count, row + 1)
            local metrics = widget_metrics[widget.widget_id] or { height = scale(112) }
            row_heights[row] = math.max(row_heights[row] or 0, metrics.height)
        end
        local total = 0
        for row = 0, row_count - 1 do
            total = total + (row_heights[row] or scale(112))
            if row < row_count - 1 then total = total + widget_gap end
        end
        return total, row_heights, row_count
    end
    local show_scene = PetScene ~= nil and not self.edit_mode and self.page == 1
        and PetModule ~= nil and PetModule.shownAt(self.appdock, "home")
    local scene_compact = false
    if show_scene then show_status_card = false end -- the bubble shows its figures
    local function sceneSpace()
        -- No gap when a card or widget follows: the pet stands on it.
        local stands = show_status_card or show_reading_card or #visible_widgets > 0
        return show_scene and PetScene.height(scene_compact) + (stands and 0 or scale(10)) or 0
    end
    local function measuredGridY()
        local has_cards = show_status_card or show_reading_card
        local widget_y = card_y + sceneSpace() + (has_cards and info_card_height or 0) + (has_cards and scale(10) or 0)
        local widget_space = measureWidgetRows()
        return widget_y + widget_space + scale(self.edit_mode and 24 or 12), widget_y, widget_space
    end
    local function maxGridTileSize()
        local grid_y = measuredGridY()
        local page_nav_space = (page_count > 1 or shelf_on) and scale(34) or 0
        local bottom = dock_y - (#dock_apps > 0 and scale(8) or 0) - page_nav_space
        return math.floor((bottom - grid_y - 2 * row_gap - 3 * (label_gap + label_height)) / 3)
    end
    local widgets_hidden_for_fit = false
    while not self.edit_mode and maxGridTileSize() < scale(show_scene and 48 or 62) do
        if #visible_widgets > 0 then
            visible_widgets = {}
            widgets_hidden_for_fit = true
        elseif show_scene and not scene_compact then
            scene_compact = true
        elseif show_reading_card then
            show_reading_card = false
        elseif show_status_card then
            show_status_card = false
        elseif show_scene then
            show_scene = false
        else
            break
        end
    end

    if show_scene then
        local scene = PetScene.build{
            appdock = self.appdock, width = width - 2 * margin, height = PetScene.height(scene_compact),
            floor_line = not (show_status_card or show_reading_card or #visible_widgets > 0),
        }
        scene.overlap_offset = { margin, card_y }
        table.insert(dashboard, scene)
    end
    local info_y = card_y + sceneSpace()

    if show_status_card then
        local status_width = math.floor((width - 2 * margin - scale(10)) * 0.42)
        addCardShadow(dashboard, self.appdock, "info", margin, info_y, status_width,
            info_card_height, math.floor(info_card_height * 0.34))
        local stats_card
        if ReadStats then
            local ok, card = pcall(ReadStats.buildStatsCard, {
                appdock = self.appdock, home = self, width = status_width, height = info_card_height,
                plate = infoPlate(self.appdock, CARD),
            })
            if ok then stats_card = card end
        end
        if stats_card then
            stats_card.overlap_offset = { margin, info_y }
            table.insert(dashboard, stats_card)
        else
            table.insert(dashboard, InfoCard:new{
                appdock = self.appdock,
                width = status_width,
                height = info_card_height,
                title = _("Device"),
                body = safeBatteryText() or _("All systems ready"),
                background = CARD,
                foreground = PALETTE.on_surface,
                overlap_offset = { margin, info_y },
            })
        end
    end

    if show_reading_card then
        local reading_x = show_status_card
            and margin + math.floor((width - 2 * margin - scale(10)) * 0.42) + scale(10)
            or margin
        local reading_width = show_status_card
            and width - margin - reading_x
            or width - 2 * margin
        addCardShadow(dashboard, self.appdock, "info", reading_x, info_y, reading_width,
            info_card_height, math.floor(info_card_height * 0.34))
        local reading_card
        if ReadStats then
            local ok, card = pcall(ReadStats.buildReadingCard, {
                appdock = self.appdock, home = self, width = reading_width, height = info_card_height,
                plate = infoPlate(self.appdock, CARD),
            })
            if ok then reading_card = card end
        end
        if reading_card then
            reading_card.overlap_offset = { reading_x, info_y }
            table.insert(dashboard, reading_card)
        else
            table.insert(dashboard, InfoCard:new{
                appdock = self.appdock,
                width = reading_width,
                height = info_card_height,
                title = _("Continue reading"),
                body = currentBookText(self.appdock),
                background = CARD,
                foreground = PALETTE.on_surface,
                overlap_offset = { reading_x, info_y },
            })
        end
    end

    local grid_y, widget_y, widget_space = measuredGridY()
    local _measured_widget_space, widget_row_heights, widget_row_count = measureWidgetRows()
    local widget_positions = {}
    local widget_row_offsets = {}
    local widget_cursor_y = widget_y
    for row = 0, widget_row_count - 1 do
        widget_row_offsets[row] = widget_cursor_y
        widget_cursor_y = widget_cursor_y + (widget_row_heights[row] or scale(112)) + widget_gap
    end
    for index, widget in ipairs(visible_widgets) do
        local metrics = widget_metrics[widget.widget_id] or { width = widget_cell_width, height = scale(112), factor = 1 }
        local slot = widget_slots[index] or { row = math.floor((index - 1) / widget_columns), col = (index - 1) % widget_columns, span = 1 }
        local slot_width = slot.span == 2 and width - 2 * margin or widget_cell_width
        local slot_x = margin + slot.col * (widget_cell_width + widget_gap)
        local widget_x = slot_x + math.floor((slot_width - metrics.width) / 2)
        local widget_y_pos = widget_row_offsets[slot.row] or widget_y
        widget_positions[widget.widget_id] = {
            widget_id = widget.widget_id, x = widget_x, y = widget_y_pos,
            width = metrics.width, height = metrics.height, index = index, row = slot.row, column = slot.col, span = slot.span,
        }
        addCardShadow(dashboard, self.appdock, "widget", widget_x, widget_y_pos, metrics.width, metrics.height,
            math.floor(metrics.height * 0.30))
        table.insert(dashboard, StoreWidgetCard:new{
            widget = widget,
            appdock = self.appdock,
            home = self,
            edit_mode = self.edit_mode,
            widget_scale = metrics.factor,
            widget_position = index,
            width = metrics.width,
            height = metrics.height,
            background = PALETTE.surface,
            foreground = PALETTE.on_surface,
            overlap_offset = { widget_x, widget_y_pos },
        })
    end
    local page_nav_space = (page_count > 1 or shelf_on) and scale(34) or 0
    local grid_bottom = dock_y - (#dock_apps > 0 and scale(8) or 0) - page_nav_space
    local available_tile_size = math.floor((grid_bottom - grid_y - 2 * row_gap - 3 * (label_gap + label_height)) / 3)
    local preferred_tile_size = math.floor(math.min(width * 0.26, height * 0.15))
    local tile_size = math.max(scale(36), math.min(scale(140), preferred_tile_size, math.floor(width / 3) - tile_gap, available_tile_size))
    -- Spread the three rows over the free space above the dock.
    do
        local used = 3 * (tile_size + label_gap + label_height) + 2 * row_gap
        local spare = grid_bottom - grid_y - used - scale(6)
        if spare > 0 then
            row_gap = row_gap + math.min(scale(60), math.floor(spare / 2))
        end
    end
    local grid_width = width
    local grid_x = 0
    local column_width = math.floor(grid_width / 3)
    local grid_rows = 3
    local grid_height = grid_rows * (tile_size + label_gap + label_height) + 2 * row_gap
    local app_grid = OverlapGroup:new{ dimen = Geom:new{ w = width, h = height }, allow_mirroring = false }
    if self.edit_mode then
        addEditGridCells(app_grid, 3, 3, grid_x, grid_y, column_width,
            tile_size + label_gap + label_height + row_gap, tile_size + label_gap + label_height)
    end
    -- Android keeps the home grid free of section headers: the hint and the
    -- "Done" chip only appear while editing (long-press to start editing).
    if self.edit_mode then
        table.insert(app_grid, TextWidget:new{
            text = _("Drag apps · Store widgets use − / +"),
            face = Font:getFace("smallinfofont", Theme.adjustText(self.appdock, scale(14), scale(10))),
            fgcolor = PALETTE.on_surface_variant,
            bold = true,
            max_width = width - 2 * margin - scale(92),
            padding = 0,
            overlap_offset = { margin, grid_y - scale(20) },
        })
        table.insert(app_grid, HomeEditButton:new{
            home = self, title = _("Done"), width = scale(78), height = scale(30),
            overlap_offset = { width - margin - scale(78), grid_y - scale(32) },
        })
    end
    for index, app in ipairs(visible_apps) do
        local col = (index - 1) % 3
        local row = math.floor((index - 1) / 3)
        local tone = toneFor(app, index)
        table.insert(app_grid, AppTile:new{
            appdock = self.appdock,
            home = self,
            app = app,
            tile_size = tile_size,
            label_height = label_height,
            label_width = column_width,
            shape = layout.logo_shape,
            background = tone.background,
            foreground = tone.foreground,
            gradient = tone.gradient,
            overlap_offset = {
                grid_x + col * column_width,
                grid_y + row * (tile_size + label_gap + label_height + row_gap),
            },
        })
    end

    self._app_page_count = page_count
    if page_count > 1 or shelf_on then
        table.insert(app_grid, PageDots:new{
            home = self, count = page_count + (shelf_on and 1 or 0), page = self.page + (shelf_on and 1 or 0),
            offset = shelf_on and 1 or 0, width = width,
            overlap_offset = { 0, grid_y + grid_height + scale(4) },
        })
    end

    table.insert(dashboard, app_grid)
    self._slide_range = { slide_first, #dashboard }
    self._app_grid = app_grid
    local dock_title = actual_recent_count > 0 and actual_recent_count == #shortcut_apps and _("Recently used") or _("Quick access")
    if #dock_apps > 0 then
        addShadow(dashboard, self.appdock, margin, dock_y, width - 2 * margin, dock_height,
            math.min(math.floor(dock_height / 2), scale(34)), scale(4))
        table.insert(dashboard, FrameContainer:new{
            width = width - 2 * margin,
            height = dock_height,
            padding = 0,
            bordersize = (cardBorder(self.appdock)),
            color = select(2, cardBorder(self.appdock)),
            radius = math.min(math.floor(dock_height / 2), scale(34)),
            background = PAPER,
            emptySizedWidget(width - 2 * margin, dock_height),
            overlap_offset = { margin, dock_y },
        })
        local tile_y = dock_y + dock_padding
        for index, app in ipairs(dock_apps) do
            local is_all_apps = app.id == "system:manage"
            local tone = toneFor(app, index)
            local slot_x = margin + dock_padding + (index - 1) * (dock_slot_width + dock_gap)
            table.insert(dashboard, AppTile:new{
                appdock = self.appdock,
                home = self,
                app = app,
                tile_size = dock_tile_size,
                label_height = 0,
                label_width = dock_slot_width,
                hide_label = true,
                is_dock_item = true,
                symbol = is_all_apps and "app_drawer" or nil,
                shape = layout.logo_shape,
                background = tone.background,
                foreground = tone.foreground,
                gradient = tone.gradient,
                overlap_offset = { slot_x, tile_y },
            })
        end
    end

    self.normal_layout = {
        expressive = expressive,
        has_header_surface = false,
        has_search_pill = self.page == 1 and layout.ddg_search ~= false,
        has_app_dock_surface = #dock_apps > 0,
        app_section = true,
        grid_columns = 3,
        grid_rows = grid_rows,
        grid_width = grid_width,
        grid_x = grid_x,
        cell_width = column_width,
        row_pitch = tile_size + label_gap + label_height + row_gap,
        widget_positions = widget_positions,
        tile_size = tile_size,
        grid_y = grid_y,
        grid_height = grid_height,
        page_size = 9,
        page_count = page_count,
        quick_access_count = #shortcut_apps,
        dock_item_count = #dock_apps,
        widget_columns = widget_columns,
        widget_grid_height = _measured_widget_space,
        glance_cards_hidden_for_edit = self.edit_mode and (self.appdock.settings.widgets.status == true or self.appdock.settings.widgets.reading_hint == true),
        recent_count = actual_recent_count,
        quick_access_title = dock_title,
        quick_access_y = dock_y,
        hidden_widgets_for_fit = widgets_hidden_for_fit,
    }
    if tabbed and not self.edit_mode then self:_appendTabs(dashboard, "home") end
    -- Soft glow on the left edge of the first page: the bookshelf is to the left.
    if not tabbed and ReadStats and self.page == 1 and not self.edit_mode and ReadStats.shelfEnabled(self.appdock) then
        local glow_height = math.floor((dock_y - card_y) * 0.6)
        local glow_y = card_y + math.floor(((dock_y - card_y) - glow_height) / 2)
        local ok, glow = pcall(ReadStats.buildShelfGlow, {
            appdock = self.appdock, home = self, width = scale(22), height = glow_height,
        })
        if ok and glow then
            glow.overlap_offset = { 0, glow_y }
            table.insert(dashboard, glow)
        end
    end
    if not tabbed and ReadStats and Features and self.page == 1 and not self.edit_mode then
        local ok, hint = pcall(ReadStats.buildShelfHint, {
            appdock = self.appdock, home = self, width = math.min(width - scale(48), scale(330)), height = scale(86),
        })
        if ok and hint then
            local offset = { scale(26), card_y + math.floor((dock_y - card_y) / 2) - scale(43) }
            hint.overlap_offset = offset
            local painter = hint:painter()
            painter.overlap_offset = offset
            -- first child gets the tap before the app tiles, last child paints on top
            table.insert(dashboard, 1, hint)
            self._slide_range = { self._slide_range[1] + 1, self._slide_range[2] + 1 }
            table.insert(dashboard, painter)
        end
    end
    self:_appendBrightnessIndicator(dashboard)
    self[1] = dashboard
    if PageSlide and not self._slide_building then pcall(PageSlide.schedule, self) end
end

-- Icon for a honeycomb bubble: same logo sources as AppTile, but never a text
-- fallback (the honeycomb shows no letters or names). nil = draw a plain dot.
function AppDockHomeScreen:_honeycombIcon(app, size, ink)
    if app.is_group then return groupPreview(app, math.floor(size / .56)) end
    local is_plugin = type(app.id) == "string" and app.id:match("^plugin:") ~= nil
    if is_plugin and app.custom_logo_path then
        local widget = Wallpaper.buildPath(app.custom_logo_path, size, size, true)
        if widget then return widget end
    end
    local builtin_logos = {
        ["system:library"] = "file_manager", ["system:menu"] = "settings",
        ["system:history"] = "analog_clock", ["system:open_apps"] = "app_store",
        ["system:manage"] = "app_store", ["system:exit"] = "power", ["system:games"] = "minecraft",
    }
    local kind = app.logo or builtin_logos[app.id]
    if kind then return DAppLogo:new{ kind = kind, size = size, ink = ink, app_logo = true } end
    return nil
end

-- Homescreen type "Wabenform": scrolling honeycomb of colored app bubbles.
function AppDockHomeScreen:_buildHoneycomb(width, height)
    local margin = scale(22)
    local top = scale(52)
    local catalog = type(self.appdock.getAppCatalog) == "function" and self.appdock:getAppCatalog() or nil
    local apps = self.appdock:getPinnedApps(catalog) or {}
    local light = true
    pcall(function()
        local c = Theme.getPalette(self.appdock).background
        local gray = c and c.getColor8 and c:getColor8().a
        if gray and gray < 128 then light = false end
    end)
    local widget = HoneycombMode.Widget:new{
        appdock = self.appdock, home = self, apps = apps,
        width = width, height = height, top = top,
        scroll = self._honeycomb_scroll or 0,
        background = light and { 255, 255, 255 } or { 0, 0, 0 },
        icon_builder = function(app, size, ink) return self:_honeycombIcon(app, size, ink) end,
        overlap_offset = { 0, 0 },
    }
    self._honeycomb = widget
    local dashboard = OverlapGroup:new{
        dimen = Geom:new{ w = width, h = height },
        allow_mirroring = false,
        widget,
    }
    self:_addTopSystemLine(dashboard, width, margin)
    -- No page grid here: the honeycomb scrolls itself.
    self.normal_layout = { page_count = 1, grid_y = 0, grid_height = 0, honeycomb = true }
    self._app_page_count = 1
    self:_appendBrightnessIndicator(dashboard)
    self[1] = dashboard
end

-- Homescreen type "3D-Karten": apps as floating cards in a 3D room, flipped
-- with the arrow buttons, the page keys or a swipe.
function AppDockHomeScreen:_buildCards3D(width, height)
    local margin = scale(22)
    local top = scale(52)
    local catalog = type(self.appdock.getAppCatalog) == "function" and self.appdock:getAppCatalog() or nil
    local apps = self.appdock:getPinnedApps(catalog) or {}
    local widget = CardsMode.Widget:new{
        appdock = self.appdock, home = self, apps = apps,
        width = width, height = height, top = top,
        pos = self._cards_pos or 1,
        float_mode = CardsMode.floatMode(self.appdock),
        colors = CardsMode.themeColors(self.appdock),
        icon_builder = function(app, size, ink) return self:_honeycombIcon(app, size, ink) end,
        overlap_offset = { 0, 0 },
    }
    self._cards3d = widget
    local dashboard = OverlapGroup:new{
        dimen = Geom:new{ w = width, h = height },
        allow_mirroring = false,
        widget,
    }
    self:_addTopSystemLine(dashboard, width, margin)
    -- No page grid: the cards flip themselves.
    self.normal_layout = { page_count = 1, grid_y = 0, grid_height = 0, cards3d = true }
    self._app_page_count = 1
    self:_appendBrightnessIndicator(dashboard)
    self[1] = dashboard
end

function AppDockHomeScreen:_appendTabs(dashboard, active)
    local bar = Tabs.widget(self.appdock, active, self.dimen.w)
    bar.overlap_offset = { 0, self.dimen.h - Tabs.height() }
    table.insert(dashboard, bar)
end

-- Features > Shelf: a bookcase page in front of the app pages.
function AppDockHomeScreen:_buildShelfPage(width, height)
    local tabbed = Tabs.enabled(self.appdock)
    local dots_height = tabbed and Tabs.height() or scale(30)
    local shelf_height = height - dots_height
    local app_pages = self._app_page_count or 1
    local dashboard = OverlapGroup:new{
        dimen = Geom:new{ w = width, h = height },
        allow_mirroring = false,
        FrameContainer:new{
            width = width, height = height, padding = 0, bordersize = 0,
            background = PALETTE.background,
            emptySizedWidget(width, height),
        },
    }
    local shelf = Features.buildShelf(self, width, shelf_height)
    shelf.overlap_offset = { 0, 0 }
    table.insert(dashboard, shelf)
    self._shelf_widget = shelf
    if tabbed then
        self:_appendTabs(dashboard, "library")
    else
        table.insert(dashboard, PageDots:new{
            home = self, count = app_pages + 1, page = 1, offset = 1, width = width,
            overlap_offset = { 0, height - dots_height + scale(2) },
        })
    end
    -- Swipes anywhere on the shelf page go back to the apps.
    self.normal_layout = {
        page_count = app_pages, grid_y = 0, grid_height = shelf_height, shelf = true,
    }
    self:_appendBrightnessIndicator(dashboard)
    self[1] = dashboard
end

function AppDockHomeScreen:onClose()
    if self._widget_tick then UIManager:unschedule(self._widget_tick); self._widget_tick = nil end
    UIManager:close(self)
    return true
end

function AppDockHomeScreen:onCloseWidget()
    if PageSlide then pcall(PageSlide.release, self) end
    if self._honeycomb then self._honeycomb:stop(); self._honeycomb = nil end
    if self._cards3d then self._cards3d:stop(); self._cards3d = nil end
    if self._widget_tick then UIManager:unschedule(self._widget_tick); self._widget_tick = nil end
    if self.appdock and self.appdock._home_screen == self then self.appdock._home_screen = nil end
end

function AppDrawerGlyph:init()
    self.dimen = Geom:new{ w = self.size, h = self.size }
end

-- Android's app-drawer launcher: a 3x3 grid of round dots.
function AppDrawerGlyph:paintTo(bb, x, y)
    local size = self.size
    local ink = self.ink or PALETTE.on_primary_container
    local radius = math.max(1, math.floor(size * .08))
    local pitch = math.floor(size * .30)
    local origin = math.floor((size - 2 * pitch) / 2)
    for row = 0, 2 do
        for col = 0, 2 do
            paintBadgeCircle(bb, x + origin + col * pitch, y + origin + row * pitch, radius, ink)
        end
    end
end

function AppDockHomeScreen:onHoldHomeEdit()
    if self.edit_mode then return false end
    self:beginLayoutEdit()
    return true
end

-- Rotation (9.6.0): rebuild for the new screen size. Only the touch zone that
-- copied the old size has to be registered again; the others read self.dimen
-- when they are used.
function AppDockHomeScreen:relayout()
    self.ges_events = self.ges_events or {}
    self.ges_events.HoldHomeEdit = {
        GestureRange:new{ ges = "hold", range = Geom:new{ x = 0, y = 0, w = self.dimen.w, h = self.dimen.h } },
    }
    self:build()
end

Rotation.attach(AppDockHomeScreen, { relayout = function(self) self:relayout() end })

return AppDockHomeScreen
