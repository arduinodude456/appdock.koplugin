--[[--
AppDock's custom-drawn quick settings dropdown.
This is a KOReader overlay, not a ButtonDialog: its tiles, slider and sheet
are composed from native widget primitives and refresh their own regions.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local DAppLogo = require("appdock_logo")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local AppDockDialogs = require("appdock_dialogs")
local InfoMessage = AppDockDialogs.InfoMessage
local DeviceControls = require("appdock_device_controls")
local InputContainer = require("ui/widget/container/inputcontainer")
local Layout = require("appdock_layout")
local Media = require("appdock_media")
local Theme = require("appdock_theme")
local OverlapGroup = require("ui/widget/overlapgroup")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local Screen = Device.screen
local ffi_time = require("ui/time")

local QuickSettings = InputContainer:extend{
    appdock = nil,
    home = nil,
    dimen = nil,
    covers_fullscreen = false,
    dithered = false, -- dithered in software, no EPDC dithering needed
    sheet_height = nil,
}

local QuickTile = InputContainer:extend{
    appdock = nil,
    title = nil,
    symbol = nil,
    icon_kind = nil,
    subtitle = nil,
    active = false,
    callback = nil,
    width = nil,
    height = nil,
    compact = false,
    expressive = false,
    show_switch = false,
    kind = nil,
    circle_diameter = nil,
}

local paintInk -- liquid fill while dragging

local BrightnessSlider = InputContainer:extend{
    sheet = nil,
    width = nil,
    height = nil,
    brightness = nil,
}

-- Android-style ongoing media notification (one card, drawn from a Media
-- snapshot). Taps are resolved against the regions computed in init().
local MediaCard = InputContainer:extend{
    media = nil,
    width = nil,
    height = nil,
    compact = false,
    on_action = nil,
}

local NotificationRow = InputContainer:extend{
    notification = nil,
    callback = nil,
    width = nil,
    height = nil,
}

local QuickCloseButton = InputContainer:extend{
    sheet = nil,
    size = nil,
}

local function scale(value)
    return Screen:scaleBySize(value)
end

-- Two-language helper for the new control-center strings.
local function T(en, de)
    local ok, lang = pcall(function() return G_reader_settings:readSetting("language") end)
    if ok and type(lang) == "string" and lang:sub(1, 2) == "de" then return de end
    return _(en)
end

local function color(r, g, b, grayscale)
    if Screen:isColorEnabled() then
        return Blitbuffer.ColorRGB32(r, g, b, 0xFF)
    end
    return grayscale
end

local Glass = require("appdock_glass")
local Rotation = require("appdock_rotation")
-- The shade is refreshed with the fast waveform, which only renders the eight
-- pure colors: everything in it is dithered in software.
local Dither = require("appdock_dither")
local function dither(bb, x, y, w, h)
    if w > 0 and h > 0 then pcall(Dither.apply, bb, { x = x, y = y, w = w, h = h }) end
end
local FRAME_S = 0.06 -- minimum distance between two motion refreshes
local GC = {}
for key, value in pairs(Glass.COLORS) do GC[key] = value end

local function solid(c) return Glass.solid(c) end

-- The shade has one fixed look (dark blurred glass, orange accent) taken from
-- the reference screenshots; it does not follow the AppDock colour themes.
local PALETTE = {
    sheet = solid(Glass.rgba(34, 42, 70, 255, Blitbuffer.COLOR_GRAY_4)),
    surface = solid(Glass.rgba(46, 56, 90, 255, Blitbuffer.COLOR_GRAY_4)),
    surface_variant = solid(Glass.rgba(52, 62, 98, 255, Blitbuffer.COLOR_GRAY_4)),
    primary = solid(GC.active),
    on_primary = solid(GC.on_active),
    secondary = solid(Glass.rgba(60, 70, 108, 255, Blitbuffer.COLOR_GRAY_4)),
    on_secondary = solid(GC.white),
    on_surface = solid(GC.white),
    on_variant = solid(GC.sub_inactive),
    outline = solid(Glass.rgba(120, 130, 170, 255, Blitbuffer.COLOR_GRAY_8)),
    track = solid(Glass.rgba(78, 90, 130, 255, Blitbuffer.COLOR_GRAY_6)),
}

-- Colours follow the active AppDock theme (and night mode).
local function rgbOf(hex)
    local r, g, b = tostring(hex or ""):match("#?(%x%x)(%x%x)(%x%x)")
    return tonumber(r or "0", 16), tonumber(g or "0", 16), tonumber(b or "0", 16)
end
local function tc(hex, gray)
    local r, g, b = rgbOf(hex)
    return Glass.rgba(r, g, b, 255, gray)
end
local function applyTheme(appdock)
    local ok, P = pcall(Theme.getPalette, appdock)
    if not ok or type(P) ~= "table" or type(P.hex) ~= "table" then return end
    local H = P.hex
    GC.sheet = tc(H.surface or H.background, P.surface)
    GC.glass = tc(H.surface_variant, P.surface_variant)
    GC.glass_hi = tc(H.surface_variant, P.surface_variant)
    GC.active = tc(H.primary, P.primary)
    GC.on_active = tc(H.on_primary, P.on_primary)
    GC.white = tc(H.on_surface, P.on_surface)
    GC.on_variant = tc(H.on_variant, P.on_variant)
    GC.white_soft = tc(H.outline, P.outline)
    GC.sub_inactive = tc(H.on_surface, P.on_surface)
    GC.sub_active = tc(H.on_primary, P.on_primary)
    GC.fill = tc(H.primary, P.primary)
    GC.slider_icon = tc(H.on_primary, P.on_primary)
    GC.battery_in = tc(H.surface or H.background, P.surface)
    GC.pager = tc(H.outline, P.outline)
    GC.outline = tc(H.outline, P.outline)
end

local function emptySizedWidget(width, height)
    return CenterContainer:new{
        dimen = Geom:new{ w = width, h = height },
        HorizontalSpan:new{ width = 0 },
    }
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

local function getWifiState()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr or type(NetworkMgr.isWifiOn) ~= "function" then
        return false, false
    end
    local state_ok, wifi_on = pcall(NetworkMgr.isWifiOn, NetworkMgr)
    return state_ok and not not wifi_on, true
end

local function getBrightness()
    local ok, data = pcall(function()
        local powerd = Device:getPowerDevice()
        if not powerd or type(powerd.frontlightIntensity) ~= "function" then return nil end
        if type(powerd.fl_min) ~= "number" or type(powerd.fl_max) ~= "number" then return nil end
        return {
            powerd = powerd,
            min = powerd.fl_min,
            max = powerd.fl_max,
            current = powerd:frontlightIntensity(),
        }
    end)
    if ok and data and type(data.current) == "number" then
        return data
    end
    return nil
end

function QuickTile:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local background = self.active and PALETTE.primary or PALETTE.surface_variant
    local foreground = self.active and PALETTE.on_primary or PALETTE.on_surface
    local symbol_size = math.max(scale(12), math.min(self.compact and scale(17) or (self.expressive and scale(22) or scale(20)), math.floor(self.height * .34)))
    local title_size = math.max(scale(8), math.min(self.compact and scale(11) or (self.expressive and scale(13) or scale(12)), math.floor(self.height * .20)))
    local subtitle_size = math.max(scale(7), math.min(self.compact and scale(9) or scale(10), math.floor(self.height * .16)))
    if self.expressive then
        title_size = Theme.adjustText(self.appdock, title_size, scale(8))
        subtitle_size = Theme.adjustText(self.appdock, subtitle_size, scale(7))
    end
    local text_width = math.max(scale(12), self.width - scale(14))
    local title = Theme.fitLabel(self.title or "", text_width, title_size, 0)
    local subtitle = Theme.fitLabel(self.subtitle or "", text_width, subtitle_size, 0)
    if self.kind == "wide" then
        -- Android 16 style pill: bare white icon, bold title, state line.
        local w, h = self.width, self.height
        local k = h / 136
        local function P(v) return math.max(1, math.floor(v * k + .5)) end
        local has_icon = self.icon_kind ~= nil
        local single_line = (self.subtitle or "") == ""
        local icon_size = P(55)
        local text_x = has_icon and P(128) or P(24)
        local tw = math.max(P(40), w - text_x - P(26))
        local fg = self.active and GC.on_active or GC.white
        local sub = self.active and GC.sub_active or GC.sub_inactive
        local title_widget = TextWidget:new{
            text = self.title or "", face = Font:getFace("cfont", P(27)), fgcolor = solid(fg),
            bold = true, max_width = tw, padding = 0,
        }
        local subtitle_widget = TextWidget:new{
            text = self.subtitle or "", face = Font:getFace("cfont", P(25)), fgcolor = solid(sub),
            bold = true, max_width = tw, padding = 0,
        }
        local icon_widget = Glass.hasIcon(self.icon_kind) and Glass.Icon:new{ kind = self.icon_kind, size = icon_size, color = fg }
            or DAppLogo:new{ kind = self.icon_kind, size = icon_size, ink = solid(fg) }
        local entries = {
            { widget = Glass.Shape:new{ width = w, height = h, radius = math.floor(h / 2), color = self.active and GC.active or GC.glass }, x = 0, y = 0 },
        }
        if has_icon then
            entries[#entries + 1] = { widget = icon_widget, x = P(77) - math.floor(icon_size / 2), y = math.floor((h - icon_size) / 2) }
        end
        if single_line then
            local tsize = title_widget:getSize()
            entries[#entries + 1] = { widget = title_widget, x = has_icon and text_x or math.floor((w - tsize.w) / 2), y = math.floor((h - tsize.h) / 2) }
        else
            entries[#entries + 1] = { widget = title_widget, x = text_x, y = P(50) - math.floor(title_widget:getSize().h / 2) }
            entries[#entries + 1] = { widget = subtitle_widget, x = text_x, y = P(91) - math.floor(subtitle_widget:getSize().h / 2) }
        end
        if self.show_corner ~= false and has_icon then
            local cs = P(13)
            entries[#entries + 1] = { widget = Glass.Icon:new{ kind = "corner", size = cs, color = GC.white_soft }, x = w - P(31), y = h - P(32) }
        end
        self.layout = { title = self.title or "", subtitle = self.subtitle or "", kind = "wide", icon_kind = self.icon_kind }
        self[1] = Layout.FixedStack:new{ width = w, height = h, entries = entries }
        self.ges_events = { TapQuickTile = { GestureRange:new{ ges = "tap", range = self.dimen } } }
        return
    end
    if self.kind == "circle" then
        -- Round button with the label (max. two lines) underneath.
        local d = self.circle_diameter or scale(52)
        local k = d / 117
        local function P(v) return math.max(1, math.floor(v * k + .5)) end
        local fg = self.active and GC.on_active or (GC.on_variant or GC.white)
        local icon_size = math.floor(d * .47)
        local icon_widget = Glass.hasIcon(self.icon_kind) and Glass.Icon:new{ kind = self.icon_kind, size = icon_size, color = fg }
            or DAppLogo:new{ kind = self.icon_kind, size = icon_size, ink = solid(fg) }
        local entries = {
            { widget = Glass.Shape:new{ width = d, height = d, radius = math.floor(d / 2), color = self.active and GC.active or GC.glass },
                x = math.floor((self.width - d) / 2), y = 0 },
            { widget = icon_widget, x = math.floor((self.width - icon_size) / 2), y = math.floor((d - icon_size) / 2) },
        }
        local label_lines = {}
        local label_size = P(25)
        if (self.title or "") ~= "" then
            local face = Font:getFace("cfont", label_size)
            local max_w = self.width - P(4)
            local function measure(text)
                local probe = TextWidget:new{ text = text, face = face, bold = true, padding = 0 }
                local width = probe:getSize().w
                if probe.free then probe:free() end
                return width
            end
            if measure(self.title) <= max_w then
                label_lines = { self.title }
            else
                -- greedy split at a space so "Autom. drehen" becomes two lines
                local words = {}
                for word in tostring(self.title):gmatch("%S+") do words[#words + 1] = word end
                local first = words[1] or ""
                local used = 1
                for index = 2, #words do
                    local candidate = first .. " " .. words[index]
                    if measure(candidate) <= max_w and index < #words then first = candidate; used = index else break end
                end
                local rest = table.concat(words, " ", used + 1)
                label_lines = { first }
                if rest ~= "" then label_lines[2] = rest end
            end
        end
        local line_h = 0
        for index, text in ipairs(label_lines) do
            if index > 2 then break end
            local widget = TextWidget:new{ text = text, face = Font:getFace("cfont", label_size), fgcolor = solid(GC.white), bold = true, max_width = self.width, padding = 0 }
            local size = widget:getSize()
            line_h = math.max(line_h, size.h)
            entries[#entries + 1] = {
                widget = widget,
                x = math.floor((self.width - size.w) / 2),
                y = d + P(15) + (index - 1) * P(30) - math.floor((size.h - P(30)) / 2),
            }
        end
        self.layout = { title = table.concat(label_lines, " "), subtitle = "", kind = "circle", icon_kind = self.icon_kind }
        self[1] = Layout.FixedStack:new{ width = self.width, height = self.height, entries = entries }
        self.ges_events = { TapQuickTile = { GestureRange:new{ ges = "tap", range = self.dimen } } }
        return
    end
    if self.kind == "bare" then
        -- Icon without any background (header buttons).
        local size = self.circle_diameter or scale(36)
        local icon_widget = Glass.hasIcon(self.icon_kind) and Glass.Icon:new{ kind = self.icon_kind, size = size, color = GC.white }
            or DAppLogo:new{ kind = self.icon_kind, size = size, ink = solid(GC.white) }
        self.layout = { title = "", subtitle = "", kind = "bare", icon_kind = self.icon_kind }
        self[1] = Layout.FixedStack:new{ width = self.width, height = self.height, entries = {
            { widget = icon_widget, x = math.floor((self.width - size) / 2), y = math.floor((self.height - size) / 2) },
        } }
        self.ges_events = { TapQuickTile = { GestureRange:new{ ges = "tap", range = self.dimen } } }
        return
    end
    if self.expressive then
        -- Material-style quick settings keep a large circular icon and the
        -- label pair on one horizontal axis. This reads like Android's shade
        -- at a glance while remaining high-contrast on monochrome E-Ink.
        local icon_diameter = math.max(scale(30), math.min(scale(42), self.height - scale(28)))
        local icon_x = scale(14)
        local text_x = icon_x + icon_diameter + scale(11)
        local switch_width = self.show_switch and scale(40) or 0
        local available_text_width = math.max(scale(18), self.width - text_x - switch_width - scale(18))
        title = Theme.fitLabel(self.title or "", available_text_width, title_size, 0)
        subtitle = Theme.fitLabel(self.subtitle or "", available_text_width, subtitle_size, 0)
        local icon_ink = PALETTE.on_surface
        local icon_background = PALETTE.surface
        local icon_widget = self.icon_kind and DAppLogo:new{
            kind = self.icon_kind,
            size = math.min(scale(30), math.floor(icon_diameter * .68)),
            ink = icon_ink,
        } or TextWidget:new{
            text = self.symbol,
            face = Font:getFace("cfont", math.min(symbol_size, math.floor(icon_diameter * .54))),
            fgcolor = icon_ink, bold = true, padding = 0,
        }
        local icon_circle = FrameContainer:new{
            width = icon_diameter, height = icon_diameter, padding = 0, bordersize = 0,
            radius = math.floor(icon_diameter / 2), background = icon_background,
            CenterContainer:new{
                dimen = Geom:new{ w = icon_diameter, h = icon_diameter },
                icon_widget,
            },
        }
        local title_widget = TextWidget:new{
            text = title, face = Font:getFace("smallinfofont", title_size), fgcolor = foreground,
            bold = true, max_width = available_text_width, padding = 0,
        }
        local subtitle_widget = TextWidget:new{
            text = subtitle, face = Font:getFace("smallinfofont", subtitle_size),
            fgcolor = self.active and PALETTE.on_primary or PALETTE.on_variant,
            max_width = available_text_width, padding = 0,
        }
        local switch_entry
        if self.show_switch then
            local switch_height = scale(22)
            local track = FrameContainer:new{
                width = switch_width, height = switch_height, padding = 0, bordersize = 0,
                radius = math.floor(switch_height / 2),
                background = self.active and PALETTE.on_primary or PALETTE.track,
                emptySizedWidget(switch_width, switch_height),
            }
            local knob_size = math.max(scale(14), switch_height - scale(6))
            local knob = FrameContainer:new{
                width = knob_size, height = knob_size, padding = 0, bordersize = 0,
                radius = math.floor(knob_size / 2),
                background = self.active and PALETTE.primary or PALETTE.surface,
                emptySizedWidget(knob_size, knob_size),
                overlap_offset = {
                    self.active and switch_width - knob_size - scale(3) or scale(3),
                    math.floor((switch_height - knob_size) / 2),
                },
            }
            self._switch_knob = knob
            self._switch_width = switch_width
            self._switch_knob_size = knob_size
            switch_entry = {
                widget = OverlapGroup:new{
                    dimen = Geom:new{ w = switch_width, h = switch_height },
                    track, knob,
                },
                x = self.width - switch_width - scale(14),
                y = math.floor((self.height - switch_height) / 2),
            }
        end
        local entries = {
            { widget = icon_circle, x = icon_x, y = math.floor((self.height - icon_diameter) / 2) },
            { widget = title_widget, x = text_x, y = math.floor(self.height * .27) },
            { widget = subtitle_widget, x = text_x, y = math.floor(self.height * .54) },
        }
        if switch_entry then table.insert(entries, switch_entry) end
        self.layout = { title = title, subtitle = subtitle, expressive = true, icon_diameter = icon_diameter, icon_kind = self.icon_kind }
        self[1] = FrameContainer:new{
            width = self.width, height = self.height, padding = 0, bordersize = 0,
            radius = math.floor(self.height * .31), background = background,
            Layout.FixedStack:new{ width = self.width, height = self.height, entries = entries },
        }
        self.ges_events = { TapQuickTile = { GestureRange:new{ ges = "tap", range = self.dimen } } }
        return
    end
    local line_gap = math.max(scale(1), math.floor(self.height * .025))
    local minimum_symbol, minimum_title, minimum_subtitle = scale(10), scale(8), scale(7)
    local symbol_widget, title_widget, subtitle_widget, positions, stack_height
    local function buildStack(include_subtitle)
        symbol_widget = self.icon_kind and DAppLogo:new{ kind = self.icon_kind, size = symbol_size, ink = foreground }
            or TextWidget:new{ text = self.symbol, face = Font:getFace("cfont", symbol_size), fgcolor = foreground, bold = true, padding = 0 }
        title_widget = TextWidget:new{ text = title, face = Font:getFace("smallinfofont", title_size), fgcolor = foreground, bold = true, max_width = text_width, padding = 0 }
        subtitle_widget = include_subtitle and TextWidget:new{ text = subtitle, face = Font:getFace("smallinfofont", subtitle_size), fgcolor = self.active and PALETTE.on_primary or PALETTE.on_variant, max_width = text_width, padding = 0 } or nil
        local stack = subtitle_widget and { symbol_widget, title_widget, subtitle_widget } or { symbol_widget, title_widget }
        positions, stack_height = Theme.centeredStack(self.height, stack, line_gap, scale(3))
    end
    buildStack(true)
    local available_height = self.height - 2 * scale(3)
    local attempts = 0
    while stack_height > available_height and attempts < 48 do
        if symbol_size > minimum_symbol then
            symbol_size = symbol_size - scale(1)
        elseif title_size > minimum_title then
            title_size = title_size - scale(1)
        elseif subtitle_size > minimum_subtitle then
            subtitle_size = subtitle_size - scale(1)
        else
            break
        end
        title = Theme.fitLabel(self.title or "", text_width, title_size, 0)
        subtitle = Theme.fitLabel(self.subtitle or "", text_width, subtitle_size, 0)
        buildStack(true)
        attempts = attempts + 1
    end
    if stack_height > available_height then buildStack(false) end
    self.layout = { title = title, subtitle = subtitle_widget and subtitle or "", line_gap = line_gap, positions = positions, stack_height = stack_height, available_height = available_height, expressive = self.expressive == true, icon_kind = self.icon_kind }
    local switch_widget
    if self.show_switch then
        local switch_width = scale(42)
        local switch_height = scale(22)
        local track = FrameContainer:new{
            width = switch_width, height = switch_height, padding = 0,
            bordersize = scale(1), color = foreground,
            radius = math.floor(switch_height / 2),
            background = self.active and PALETTE.primary or PALETTE.track,
            emptySizedWidget(switch_width, switch_height),
        }
        local knob_size = math.max(scale(14), switch_height - scale(6))
        local knob = FrameContainer:new{
            width = knob_size, height = knob_size, padding = 0,
            bordersize = scale(1), color = self.active and PALETTE.primary or PALETTE.on_variant,
            radius = math.floor(knob_size / 2),
            background = self.active and PALETTE.on_primary or PALETTE.surface,
            emptySizedWidget(knob_size, knob_size),
            overlap_offset = {
                self.active and switch_width - knob_size - scale(3) or scale(3),
                math.floor((switch_height - knob_size) / 2),
            },
        }
        self._switch_knob = knob
        self._switch_width = switch_width
        self._switch_knob_size = knob_size
        switch_widget = {
            widget = OverlapGroup:new{
                dimen = Geom:new{ w = switch_width, h = switch_height },
                track, knob,
            },
            x = self.width - switch_width - scale(10), y = scale(8),
        }
    end
    local frame_style = Theme.getButtonFrameStyle(self.appdock, self.height, math.floor(self.height * .32))
    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = 0,
        bordersize = frame_style.bordersize or 0,
        color = frame_style.color,
        radius = frame_style.radius or math.floor(self.height * (self.expressive and 0.40 or 0.32)),
        background = background,
        Layout.FixedStack:new{
            width = self.width,
            height = self.height,
            entries = {
                { widget = CenterContainer:new{ dimen = Geom:new{ w = self.width, h = symbol_widget:getSize().h }, symbol_widget }, x = 0, y = positions[1] },
                { widget = CenterContainer:new{ dimen = Geom:new{ w = self.width, h = title_widget:getSize().h }, title_widget }, x = 0, y = positions[2] },
                subtitle_widget and { widget = CenterContainer:new{ dimen = Geom:new{ w = self.width, h = subtitle_widget:getSize().h }, subtitle_widget }, x = 0, y = positions[3] } or nil,
                switch_widget,
            },
        },
    }
    self.ges_events = {
        TapQuickTile = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
end

function QuickTile:paintTo(bb, x, y)
    local range = self.ges_events.TapQuickTile[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

-- Press feedback: the tile dims for a moment before the action runs. Drawn
-- straight into the screen buffer (no repaint of the whole sheet), so it
-- costs one small fast refresh.
function QuickTile:onTapQuickTile()
    if not self.callback then return true end
    if self._pressing then return true end
    local x, y = self.dimen.x, self.dimen.y
    local w, h = self.dimen.w, self.dimen.h
    local animate = x and y and Screen.bb and not (self.appdock and self.appdock.settings and self.appdock.settings.animations == false)
        and not (self.appdock and self.appdock.settings and self.appdock.settings.power_saving == true)
    if animate then
        local radius = self.kind == "circle" and math.floor(math.min(w, h) / 2) or math.floor(h / 2)
        if self.kind ~= "circle" and self.kind ~= "wide" then radius = math.floor(math.min(w, h) * .3) end
        local ok = pcall(function()
            Glass.drawShape(Screen.bb, x, y, w, h, radius, Glass.rgba(0, 0, 0, 90, Blitbuffer.COLOR_GRAY_6))
            dither(Screen.bb, x, y, w, h)
        end)
        if ok then
            self._pressing = true
            UIManager:setDirty(nil, "fast", Geom:new{ x = x, y = y, w = w, h = h })
            UIManager:scheduleIn(0.07, function()
                self._pressing = false
                if self.callback then self.callback() end
            end)
            return true
        end
    end
    UIManager:setDirty(self, "fast")
    self.callback()
    return true
end

function QuickCloseButton:init()
    self.dimen = Geom:new{ w = self.size, h = self.size }
    local glyph = TextWidget:new{
        text = "×",
        face = Font:getFace("cfont", scale(23)),
        fgcolor = PALETTE.on_surface,
        padding = 0,
    }
    self[1] = FrameContainer:new{
        width = self.size, height = self.size, padding = 0, bordersize = 0,
        radius = math.floor(self.size / 2), background = PALETTE.surface_variant,
        CenterContainer:new{ dimen = self.dimen, glyph },
    }
    self.ges_events = { TapCloseQuickSettings = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function QuickCloseButton:paintTo(bb, x, y)
    local range = self.ges_events.TapCloseQuickSettings[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function QuickCloseButton:onTapCloseQuickSettings()
    return self.sheet:onClose()
end

function MediaCard:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local media = self.media or {}
    local W, H = self.width, self.height
    local pad = scale(14)
    local on, variant = PALETTE.on_surface, PALETTE.on_variant
    local button_d = self.compact and scale(38) or scale(46)
    local glyph = self.compact and scale(20) or scale(24)
    local logo_size = scale(16)
    local entries = {}
    local regions = {}
    local function add(widget, x, y) entries[#entries + 1] = { widget = widget, x = x, y = y } end

    -- Header: app icon + name, "this device" label, stop button.
    local header_y = scale(10)
    local close_d = scale(26)
    add(DAppLogo:new{ kind = media.icon or "music", size = logo_size, ink = variant }, pad, header_y)
    local app_size = scale(10)
    local device_label = _("This device")
    local device_w = math.min(math.floor(W * .3), scale(110))
    local app_w = W - pad * 2 - logo_size - scale(6) - device_w - close_d - scale(14)
    add(TextWidget:new{
        text = Theme.fitLabel(media.app or "", math.max(scale(20), app_w), app_size, 0),
        face = Font:getFace("smallinfofont", app_size), fgcolor = variant, padding = 0,
        max_width = math.max(scale(20), app_w),
    }, pad + logo_size + scale(6), header_y)
    local pill_h = scale(22)
    local pill_x = W - pad - close_d - scale(8) - device_w
    add(FrameContainer:new{
        width = device_w, height = pill_h, padding = 0, bordersize = 0,
        radius = math.floor(pill_h / 2), background = PALETTE.track,
        emptySizedWidget(device_w, pill_h),
    }, pill_x, header_y - scale(3))
    add(TextWidget:new{
        text = Theme.fitLabel(device_label, device_w - scale(10), scale(9), 0),
        face = Font:getFace("smallinfofont", scale(9)), fgcolor = on, padding = 0,
        max_width = device_w - scale(10),
    }, pill_x + scale(8), header_y)
    local close_x = W - pad - close_d
    add(Media.Glyph:new{ kind = "close", size = close_d, color = variant }, close_x, header_y - scale(5))
    regions.stop = { x = close_x - scale(8), y = 0, w = close_d + scale(16) + pad, h = scale(40) }

    -- Title / artist + big play-pause button.
    local text_w = W - pad * 2 - button_d - scale(12)
    local title_y = header_y + logo_size + scale(10)
    local title_size = self.compact and scale(12) or scale(14)
    local artist_size = self.compact and scale(10) or scale(11)
    local title_widget = TextWidget:new{
        text = Theme.fitLabel(media.title or "", text_w, title_size, 0),
        face = Font:getFace("smallinfofont", title_size), fgcolor = on, bold = true,
        max_width = text_w, padding = 0,
    }
    add(title_widget, pad, title_y)
    add(TextWidget:new{
        text = Theme.fitLabel(media.artist or "", text_w, artist_size, 0),
        face = Font:getFace("smallinfofont", artist_size), fgcolor = variant,
        max_width = text_w, padding = 0,
    }, pad, title_y + title_widget:getSize().h + scale(2))
    local button_x = W - pad - button_d
    local button_y = title_y - scale(4)
    add(FrameContainer:new{
        width = button_d, height = button_d, padding = 0, bordersize = 0,
        radius = math.floor(button_d / 2), background = on,
        emptySizedWidget(button_d, button_d),
    }, button_x, button_y)
    add(Media.Glyph:new{ kind = media.playing and "pause" or "play", size = glyph + scale(8), color = PALETTE.sheet },
        button_x + math.floor((button_d - glyph - scale(8)) / 2), button_y + math.floor((button_d - glyph - scale(8)) / 2))
    regions.toggle = { x = button_x - scale(6), y = button_y - scale(6), w = button_d + scale(12), h = button_d + scale(12) }

    -- Controls row: previous, progress, next.
    local row_h = scale(30)
    local row_y = H - pad - row_h + scale(2)
    local skip = scale(28)
    add(Media.Glyph:new{ kind = "prev", size = skip, color = on }, pad, row_y + math.floor((row_h - skip) / 2))
    add(Media.Glyph:new{ kind = "next", size = skip, color = on }, W - pad - skip, row_y + math.floor((row_h - skip) / 2))
    regions.prev = { x = 0, y = row_y - scale(6), w = pad + skip + scale(10), h = row_h + scale(12) }
    regions.next = { x = W - pad - skip - scale(10), y = row_y - scale(6), w = pad + skip + scale(10), h = row_h + scale(12) }
    local bar_x = pad + skip + scale(12)
    local bar_w = W - 2 * bar_x
    local bar_h = scale(4)
    local bar_y = row_y + math.floor((row_h - bar_h) / 2)
    add(FrameContainer:new{
        width = bar_w, height = bar_h, padding = 0, bordersize = 0,
        radius = math.floor(bar_h / 2), background = PALETTE.track,
        emptySizedWidget(bar_w, bar_h),
    }, bar_x, bar_y)
    local ratio = math.max(0, math.min(1, tonumber(media.ratio) or 0))
    local fill_w = math.floor(bar_w * ratio)
    if fill_w > 0 then
        add(FrameContainer:new{
            width = fill_w, height = bar_h, padding = 0, bordersize = 0,
            radius = math.floor(bar_h / 2), background = on,
            emptySizedWidget(fill_w, bar_h),
        }, bar_x, bar_y)
    end
    local thumb = scale(12)
    add(FrameContainer:new{
        width = thumb, height = thumb, padding = 0, bordersize = 0,
        radius = math.floor(thumb / 2), background = on,
        emptySizedWidget(thumb, thumb),
    }, math.max(bar_x, math.min(bar_x + bar_w - thumb, bar_x + fill_w - math.floor(thumb / 2))),
        bar_y + math.floor((bar_h - thumb) / 2))
    regions.seek = { x = bar_x, y = row_y - scale(6), w = bar_w, h = row_h + scale(12), bar_w = bar_w }

    self.regions = regions
    self[1] = FrameContainer:new{
        width = W, height = H, padding = 0, bordersize = 0,
        radius = scale(24), background = PALETTE.surface_variant,
        Layout.FixedStack:new{ width = W, height = H, entries = entries },
    }
    self.ges_events = { TapMedia = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function MediaCard:paintTo(bb, x, y)
    self._x, self._y = x, y
    local range = self.ges_events.TapMedia[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function MediaCard:onTapMedia(_args, ges)
    local pos = ges and ges.pos
    if not pos or not self._x then return true end
    local px, py = pos.x - self._x, pos.y - self._y
    local function inside(region)
        return region and px >= region.x and px < region.x + region.w and py >= region.y and py < region.y + region.h
    end
    local regions = self.regions or {}
    local action, argument
    if inside(regions.toggle) then action = "toggle"
    elseif inside(regions.stop) then action = "stop"
    elseif inside(regions.prev) then action = "prev"
    elseif inside(regions.next) then action = "next"
    elseif inside(regions.seek) then
        action = "seek_to"
        argument = math.max(0, math.min(1, (px - regions.seek.x) / math.max(1, regions.seek.bar_w)))
    end
    if action and self.on_action then self.on_action(action, argument) end
    return true
end

function NotificationRow:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local notification = self.notification or {}
    local k = self.height / 84
    local function P(v) return math.max(1, math.floor(v * k + .5)) end
    local text_width = math.max(P(20), self.width - P(70))
    local title_widget = TextWidget:new{ text = tostring(notification.title or _("AppDock")), face = Font:getFace("cfont", P(25)), fgcolor = solid(GC.white), bold = true, max_width = text_width, padding = 0 }
    local message_widget = TextWidget:new{ text = tostring(notification.message or ""), face = Font:getFace("cfont", P(22)), fgcolor = solid(GC.sub_inactive), max_width = text_width, padding = 0 }
    local entries = {}
    if not notification.read then
        entries[#entries + 1] = { widget = Glass.Shape:new{ width = self.width, height = self.height, radius = P(24), color = GC.glass }, x = 0, y = 0 }
        entries[#entries + 1] = { widget = Glass.Shape:new{ width = P(14), height = P(14), radius = P(7), color = GC.active }, x = self.width - P(34), y = math.floor((self.height - P(14)) / 2) }
    end
    entries[#entries + 1] = { widget = title_widget, x = P(24), y = P(14) }
    entries[#entries + 1] = { widget = message_widget, x = P(24), y = P(14) + title_widget:getSize().h + P(4) }
    self[1] = Layout.FixedStack:new{ width = self.width, height = self.height, entries = entries }
    self.ges_events = { TapNotification = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function NotificationRow:paintTo(bb, x, y)
    local range = self.ges_events.TapNotification[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function NotificationRow:onTapNotification()
    if self.callback then self.callback() end
    return true
end

-- Pixel ink inside the pill: a wavy front that bulges against the drag
-- direction, with drops running ahead. `amp` is the wave height.
paintInk = function(bb, x, y, w, h, fill, phase, amp, push)
    local colored = Screen:isColorEnabled()
    local ink, shine = solid(GC.fill), solid(GC.white)
    local px = math.max(2, scale(4))
    local r = h / 2
    local function span(row)
        local dy = math.abs(row + px / 2 - r)
        local inset = math.ceil(r - math.sqrt(math.max(0, r * r - dy * dy)))
        return inset, w - inset
    end
    for row = 0, h - 1, px do
        local left, right = span(row)
        local t = (row + px / 2 - r) / r
        local edge = fill + amp * (math.sin(row / px * .7 + phase) + .5 * math.sin(row / px * 1.6 - phase * 1.7))
            + push * (1 - t * t)
        edge = math.min(right, math.floor(edge / px + .5) * px)
        if fill > 0 and edge > left then
            Color.paintRect(bb, x + left, y + row, edge - left, math.min(px, h - row), ink, colored)
        end
    end
    if amp <= 0 then return end
    for i = 1, 3 do
        local dx = fill + push + amp + i * px * 3 + math.sin(phase + i * 2) * px * 2
        local row = math.floor(h * (.2 + .2 * i) + math.cos(phase * 1.3 + i) * px * 2)
        local size = px * (i == 1 and 2 or 1)
        local _, right = span(row)
        if dx + size < right then Color.paintRect(bb, x + math.floor(dx), y + row, size, size, ink, colored) end
    end
    if fill > h then -- glint on the surface
        Color.paintRect(bb, x + math.floor(r), y + px * 2, math.floor((fill - h) * .5), px, shine, colored)
    end
end

function BrightnessSlider:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self:build()
    self.ges_events = {
        TapBrightness = { GestureRange:new{ ges = "tap", range = self.dimen } },
        PanBrightness = { GestureRange:new{ ges = "pan", range = self.dimen } },
        PanReleaseBrightness = { GestureRange:new{ ges = "pan_release", range = self.dimen } },
    }
end

function BrightnessSlider:build()
    local state = self.brightness
    local enabled = state ~= nil and state.max > state.min
    local ratio = 0
    if enabled then
        ratio = math.max(0, math.min(1, (state.current - state.min) / (state.max - state.min)))
    end
    local w, h = self.width, self.height
    local k = h / 136
    local function P(v) return math.max(1, math.floor(v * k + .5)) end
    local fill_width = enabled and math.floor(w * ratio) or 0
    local icon_size = P(53)
    self.track_x, self.track_width = 0, w
    self._thumb_x, self._thumb_y = fill_width, 0
    local entries = {
        { widget = Glass.Shape:new{ width = w, height = h, radius = math.floor(h / 2), color = GC.glass }, x = 0, y = 0 },
    }
    if fill_width > 0 then
        -- light fill with a straight right edge, like Android's slider
        entries[#entries + 1] = { widget = Glass.Shape:new{ width = w, height = h, radius = math.floor(h / 2), color = GC.fill, clip_w = fill_width }, x = 0, y = 0 }
    end
    local icon_entry = { widget = Glass.Icon:new{ kind = self.icon_kind or "sun", size = icon_size, color = GC.slider_icon }, x = P(80) - math.floor(icon_size / 2), y = math.floor((h - icon_size) / 2) }
    entries[#entries + 1] = icon_entry
    self._icon_entry, self._fill_width = icon_entry, fill_width
    if self.show_corner then
        entries[#entries + 1] = { widget = Glass.Icon:new{ kind = "corner", size = P(13), color = GC.white_soft }, x = w - P(31), y = h - P(32) }
    end
    self[1] = Layout.FixedStack:new{ width = w, height = h, entries = entries }
end

function BrightnessSlider:setBrightness(state)
    self.brightness = state
    self:build()
end

function BrightnessSlider:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    -- Static base of the sheet is rendered without sliders (see _sliderBase).
    if self.sheet and self.sheet._hide_sliders then return end
    local gestures = { "TapBrightness", "PanBrightness", "PanReleaseBrightness" }
    for _, name in ipairs(gestures) do
        local range = self.ges_events[name][1].range
        range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    end
    local g = self._grow or 0
    if g > 0 and self._icon_entry then
        local ok = pcall(function()
            local w, h = self.dimen.w, self.dimen.h
            local gh = h + 2 * g
            Glass.drawShape(bb, x - g, y - g, w + 2 * g, gh, math.floor(gh / 2), GC.glass)
            if (self._fill_width or 0) > 0 then
                paintInk(bb, x - g, y - g, w + 2 * g, gh, self._fill_width + g,
                    self._phase or 0, scale(5), self._push or 0)
            end
            local e = self._icon_entry
            e.widget:paintTo(bb, x + e.x, y + e.y)
        end)
        if ok then
            dither(bb, x - g, y - g, self.dimen.w + 2 * g, self.dimen.h + 2 * g)
            return
        end
    end
    InputContainer.paintTo(self, bb, x, y)
    dither(bb, x, y, self.dimen.w, self.dimen.h)
end

function BrightnessSlider:_grownDimen()
    local g = (self._grow or 0) > 0 and self._grow or self._last_grow or 0
    return Geom:new{ x = (self.dimen.x or 0) - g, y = (self.dimen.y or 0) - g, w = self.dimen.w + 2 * g, h = self.dimen.h + 2 * g }
end

function BrightnessSlider:_setFromGesture(arg, ges_ev)
    -- InputContainer emits handlers as (configured_args, gesture_event).
    -- The leading argument is normally nil, while the second one contains pos.
    if not self.brightness or not ges_ev or not ges_ev.pos then return true end
    local ratio = (ges_ev.pos.x - (self.dimen.x or 0) - (self.track_x or 0)) / math.max(1, self.track_width or self.dimen.w)
    ratio = math.max(0, math.min(1, ratio))
    local value = math.floor(self.brightness.min + ratio * (self.brightness.max - self.brightness.min) + 0.5)
    if self.on_set then self.on_set(value) else self.sheet:setBrightness(value) end
    return true
end

BrightnessSlider.onTapBrightness = BrightnessSlider._setFromGesture
function BrightnessSlider:onPanBrightness(arg, ges_ev)
    self._grow = scale(7)
    self._last_grow = self._grow
    self._settle_id = (self._settle_id or 0) + 1
    self._phase = (self._phase or 0) + 1.1
    local px = ges_ev and ges_ev.pos and ges_ev.pos.x
    if px then
        -- the ink lags behind the finger
        self._push = math.max(-scale(14), math.min(scale(14), ((self._last_x or px) - px) * .6))
        self._last_x = px
    end
    return self:_setFromGesture(arg, ges_ev)
end
function BrightnessSlider:onPanReleaseBrightness(arg, ges_ev)
    self._grow, self._push, self._last_x = 0, 0, nil
    local handled = self:_setFromGesture(arg, ges_ev)
    -- Shrink the grown pill back right away (last patch with the old size).
    if self.sheet and self.sheet._sliderRefresh then pcall(self.sheet._sliderRefresh, self.sheet, self) end
    return handled
end

-- System volume is only offered when the device layer exposes it
-- (Device:getVolume()/Device:setVolume(0..100)); otherwise the slider is
-- drawn empty and inert instead of pretending to work.
local function getVolume()
    local ok, data = pcall(function()
        if type(Device.getVolume) == "function" and type(Device.setVolume) == "function" then
            local current = tonumber(Device:getVolume())
            if current then return { min = 0, max = 100, current = math.max(0, math.min(100, current)) } end
        end
        -- Kobo has no Device volume API: use AppDock's own volume control.
        local Volume = require("appdock_volume")
        return { min = 0, max = 100, current = Volume.get() }
    end)
    if ok and data then return data end
    return nil
end

local function getBatteryInfo()
    local ok, capacity, charging = pcall(function()
        local powerd = Device:getPowerDevice()
        return powerd:getCapacity(), powerd:isCharging()
    end)
    if ok and type(capacity) == "number" then return math.floor(capacity), charging == true end
    return nil, false
end

function QuickSettings:show(args)
    local shade = QuickSettings:new(args)
    -- Mit eigenem Mini-Refresh: sonst loest KOReader vor der Animation einen Vollbild-Refresh aus.
    UIManager:show(shade, "fast", Geom:new{ x = 0, y = 0, w = 1, h = 1 })
end

function QuickSettings:init()
    applyTheme(self.appdock)
    self.dimen = Screen:getSize()
    if Device:hasKeys() then
        self.key_events = self.key_events or {}
        self.key_events.Close = { { Device.input.group.Back } }
        local up, down = DeviceControls.pageKeyGroups()
        if up then self.key_events.BrightnessUp = { { up } } end
        if down then self.key_events.BrightnessDown = { { down } } end
    end
    self:rebuild(false)
    self.ges_events = {
        TapOutsideQuickSettings = {
            GestureRange:new{ ges = "tap", range = self.dimen },
        },
    }
    -- Dragging: while a finger is down the whole screen belongs to the drag,
    -- otherwise the footer and the area below the sheet are the grab zone.
    local function drag_range() return self:_dragRange() end
    self.ges_events.PanShade = { GestureRange:new{ ges = "pan", range = drag_range } }
    self.ges_events.PanReleaseShade = { GestureRange:new{ ges = "pan_release", range = drag_range } }
    self.ges_events.SwipeShade = { GestureRange:new{ ges = "swipe", range = drag_range } }
    self.cards_p = 0
    if self.drag_start_y then
        -- opened by pulling down from the top edge: follow the finger from here
        self.dragging = true
        self.grab_y = self.drag_start_y
        self.grab_off = -self.panel_h
        self.offset_y = -self.panel_h
        self.drag_start_y = nil
    else
        self.offset_y = -self.panel_h
    end
end

function QuickSettings:_dragRange()
    if self.dragging then return Geom:new{ x = 0, y = 0, w = self.dimen.w, h = self.dimen.h } end
    local top = math.max(0, (self.offset_y or 0) + (self.footer_top or 0))
    return Geom:new{ x = 0, y = top, w = self.dimen.w, h = math.max(1, self.dimen.h - top) }
end

function QuickSettings:_regionH(offset)
    return math.min(self.dimen.h, math.max(1, (self.panel_h or 0) + offset + scale(6)))
end

-- Frames are never queued faster than they are drawn: a new refresh is only
-- requested after the previous one was painted (self._pending), and all moves
-- in between are merged into one region (self._acc_h).
function QuickSettings:_flush()
    if self._pending or not self._acc_h or self._closed_out then return end
    if self._last_flush then
        local wait = FRAME_S - ffi_time.to_s(ffi_time.since(self._last_flush))
        if wait > 0.005 then
            if not self._flush_later then
                self._flush_later = true
                UIManager:scheduleIn(wait, function()
                    self._flush_later = false
                    self:_flush()
                end)
            end
            return
        end
    end
    self._last_flush = ffi_time.now()
    self._pending = true
    self._flush_h = math.max(self._flush_h or 0, self._acc_h)
    local region = Geom:new{ x = 0, y = 0, w = self.dimen.w, h = self._flush_h }
    self._acc_h = nil
    if self._bg then
        UIManager:setDirty(self, "fast", region)
    else
        UIManager:setDirty("all", "fast", region)
    end
end

function QuickSettings:_setOffset(value)
    local old = self.offset_y or -self.panel_h
    self.offset_y = value
    self._acc_h = math.max(self._acc_h or 0, self:_regionH(math.max(old, value)))
    self:_flush()
end

function QuickSettings:_applyCards()
    local p = self.cards_p or 0
    local e = 1 - (1 - p) * (1 - p)
    self.cards_dx = -math.floor((self.cards_extent or 0) * (1 - e))
end

function QuickSettings:_setCards(p)
    self.cards_p = p
    self:_applyCards()
    local r = self.cards_rect
    if r then
        self._acc_h = math.max(self._acc_h or 0, math.min(self.dimen.h, r.y + r.h + scale(6)))
        self:_flush()
    end
end

-- Time based tween (frames are skipped on slow e-ink refreshes, so the
-- motion always takes the same wall-clock time).
function QuickSettings:_tween(from, to, duration, apply, done)
    local token = {}
    self._anim = token
    local t0 = ffi_time.now()
    local function step()
        if self._anim ~= token then return end
        local p = math.min(1, ffi_time.to_s(ffi_time.since(t0)) / duration)
        local e = 1 - (1 - p) * (1 - p)
        apply(from + (to - from) * e, p)
        if p >= 1 then
            local tries = 0
            local function finish()
                if self._anim ~= token then return end
                tries = tries + 1
                if self._pending and tries < 40 then UIManager:scheduleIn(0.03, finish); return end
                self._anim = nil
                -- one settled frame with live widgets so tap areas are exact
                if not self._closing and (self.offset_y or 0) + (self.panel_h or 0) > 0 then
                    self._acc_h = self:_regionH(self.offset_y or 0)
                    self:_flush()
                end
                -- prepare the motion cache while idle, so the next drag starts at once
                if not self._closing then
                    UIManager:scheduleIn(0.3, function()
                        if not (self._closed_out or self._closing or self.dragging or self._anim) and Screen.bb then
                            self:_buildSheetCache(Screen.bb:getType())
                        end
                    end)
                end
                if done then done() end
            end
            finish()
        else
            UIManager:scheduleIn(0.02, step)
        end
    end
    step()
end

function QuickSettings:_animateTo(target, done)
    local from = self.offset_y or -self.panel_h
    if from == target then if done then done() end return end
    local duration = math.max(.12, .22 * math.abs(target - from) / math.max(1, self.panel_h))
    self:_tween(from, target, duration, function(value, p)
        self:_setOffset(p >= 1 and target or math.floor(value + .5))
    end, done)
end

function QuickSettings:_slideCards()
    if self._closing or self.dragging then return end
    if not self.cards_widget_present then
        -- nothing to show
    end
    self:_tween(0, 1, .28, function(value, p) self:_setCards(p >= 1 and 1 or value) end)
end

function QuickSettings:_finishDrag(open)
    self.dragging = false
    if open then
        self:_animateTo(0, function() self:_slideCards() end)
    else
        self._closing = true
        self:_animateTo(-self.panel_h, function() UIManager:close(self) end)
    end
end

function QuickSettings:onPanShade(_args, ges)
    if self._closing or not ges or not ges.pos then return false end
    if not self.dragging then
        self._anim = nil
        self.dragging = true
        self.grab_y = ges.pos.y
        self.grab_off = self.offset_y
        if (self.cards_p or 0) > 0 then self:_setCards(0) end
    end
    local value = self.grab_off + (ges.pos.y - self.grab_y)
    value = math.max(-self.panel_h, math.min(0, value))
    self.last_delta = value - (self.offset_y or 0)
    if value ~= self.offset_y then self:_setOffset(value) end
    return true
end

function QuickSettings:onPanReleaseShade()
    if not self.dragging then return false end
    local delta = self.last_delta or 0
    local open
    if math.abs(delta) > scale(3) then open = delta > 0 else open = self.offset_y > -self.panel_h * .5 end
    self.last_delta = 0
    self:_finishDrag(open)
    return true
end

function QuickSettings:onSwipeShade(_args, ges)
    if self._closing or not ges then return false end
    if ges.direction == "north" then
        self.dragging = false
        self:onClose()
        return true
    elseif ges.direction == "south" then
        self.dragging = false
        self._anim = nil
        self:_finishDrag(true)
        return true
    end
    return false
end

function QuickSettings:onBrightnessUp()
    local state = DeviceControls.setBrightness(10)
    if state then self:rebuild(true); return true end
    return false
end
function QuickSettings:onBrightnessDown()
    local state = DeviceControls.setBrightness(-10)
    if state then self:rebuild(true); return true end
    return false
end
function QuickSettings:onKeyRepeat(key)
    local up, down = DeviceControls.pageKeyGroups()
    if up and key == up then DeviceControls.showPowerMenu(); return true end
    if down and key == down then DeviceControls.showScreensaver(); return true end
    return InputContainer.onKeyRepeat and InputContainer.onKeyRepeat(self, key) or false
end

function QuickSettings:_refresh(refreshtype, region, force)
    -- Mark every visible KOReader window dirty. This ensures that both the
    -- dropdown and the normal UI below it repaint after a system-state change.
    UIManager:setDirty("all", refreshtype or "ui", region)
    if force and UIManager.forceRePaint then
        UIManager:forceRePaint()
    end
end

function QuickSettings:_brightnessState()
    return getBrightness()
end

-- The sheet rendered once WITHOUT the two sliders. While a slider is dragged
-- a frame is then only: copy the slider's patch from this base, draw the
-- slider on top. Before, every frame repainted the whole glass sheet (all
-- tiles, texts, pills), which is what made the slider lag.
function QuickSettings:_sliderBase()
    if self._slider_base then return self._slider_base end
    if self._slider_base_failed then return nil end
    local ok, cache = pcall(function()
        local c = Blitbuffer.new(self.dimen.w, self.panel_h, Screen.bb:getType())
        c:fill(Blitbuffer.COLOR_WHITE)
        self._hide_sliders = true
        local drawn, err = pcall(self._drawSheet, self, c, 0, 0)
        self._hide_sliders = false
        if not drawn then c:free(); error(err) end
        dither(c, 0, 0, self.dimen.w, self.panel_h)
        return c
    end)
    self._hide_sliders = false
    if ok and cache then self._slider_base = cache else self._slider_base_failed = true end
    return self._slider_base
end

-- Slider frame: repaint only the slider's (grown) patch.
function QuickSettings:_sliderRefresh(slider)
    local region = slider:_grownDimen()
    -- the motion cache still shows the old slider position
    if self._sheet_cache and self._sheet_cache.free then pcall(self._sheet_cache.free, self._sheet_cache) end
    self._sheet_cache = nil
    local base = (not self._anim and not self.dragging and (self.offset_y or 0) == 0) and self:_sliderBase() or nil
    if base and Screen.bb then
        local ok = pcall(function()
            local bb = Screen.bb
            local rx, ry = math.max(0, region.x), math.max(0, region.y)
            local rw = math.min(self.dimen.w - rx, region.w - (rx - region.x))
            local rh = math.min(self.panel_h - ry, region.h - (ry - region.y))
            if rw <= 0 or rh <= 0 then error("empty") end
            bb:blitFrom(base, rx, ry, rx, ry, rw, rh)
            slider:paintTo(bb, slider.dimen.x, slider.dimen.y)
            -- the other slider may overlap the grown patch: repaint it too
            for _, other in ipairs({ self.slider, self.volume_slider }) do
                if other and other ~= slider and other.dimen and other.dimen.x then
                    other:paintTo(bb, other.dimen.x, other.dimen.y)
                end
            end
        end)
        if ok then
            UIManager:setDirty(nil, "fast", region)
            return
        end
    end
    if self._bg then
        UIManager:setDirty(self, "fast", region)
    else
        UIManager:setDirty("all", "fast", region)
    end
    if UIManager.forceRePaint then UIManager:forceRePaint() end
end

-- The visible slider follows the finger at once; the hardware write is
-- decoupled and only the newest value is applied (at most every 50 ms).
function QuickSettings:_applyLater(key, fn)
    self._want = self._want or {}
    self._sched = self._sched or {}
    self._want[key] = fn
    if self._sched[key] then return end
    self._sched[key] = true
    UIManager:scheduleIn(0.05, function()
        self._sched[key] = false
        local f = self._want[key]
        self._want[key] = nil
        if f then pcall(f) end
    end)
end

function QuickSettings:setBrightness(intensity)
    local state = self._br_cache
    if not state or (self._br_cache_t or 0) < os.time() - 2 then state = self:_brightnessState() end
    if not state then return end
    intensity = math.max(state.min, math.min(state.max, intensity))
    if intensity == state.current then return end
    state.current = intensity
    self._br_cache, self._br_cache_t = state, os.time()
    self.slider:setBrightness(state)
    self:_sliderRefresh(self.slider)
    self:_applyLater("brightness", function()
        local powerd = state.powerd
        if intensity == state.min then
            local on = (not powerd.isFrontlightOn) or powerd:isFrontlightOn()
            if on then powerd:toggleFrontlight() end
        else
            powerd:setIntensity(intensity)
        end
        if powerd.updateResumeFrontlightState then powerd:updateResumeFrontlightState() end
    end)
end

function QuickSettings:setVolume(value)
    if not self.volume_slider then return end
    local state = self._vol_cache
    if not state or (self._vol_cache_t or 0) < os.time() - 2 then state = getVolume() end
    if not state then return end
    value = math.max(state.min, math.min(state.max, value))
    if value == state.current then return end
    state.current = value
    self._vol_cache, self._vol_cache_t = state, os.time()
    self.volume_slider:setBrightness(state)
    self:_sliderRefresh(self.volume_slider)
    self:_applyLater("volume", function()
        if type(Device.getVolume) == "function" and type(Device.setVolume) == "function" then
            Device:setVolume(value)
        else
            require("appdock_volume").set(value)
        end
    end)
end

function QuickSettings:toggleWifi()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr or type(NetworkMgr.isWifiOn) ~= "function" then
        UIManager:show(InfoMessage:new{ text = _("Wi-Fi controls are unavailable on this device.") })
        return
    end
    local wifi_on = NetworkMgr:isWifiOn()
    local callback = function()
        self:rebuild(true)
    end
    AppDockDialogs.toggleWifi(NetworkMgr, wifi_on, callback)
end

function QuickSettings:toggleNightMode()
    local theme = self.appdock.settings.theme or {}
    self.appdock:setNightMode(theme.night_mode ~= true)
    self:rebuild(true)
end

function QuickSettings:toggleEditMode()
    self.edit_mode = not self.edit_mode
    self:rebuild(true)
end

-- Gear in the footer: open the Settings DApp (closes the dropdown).
function QuickSettings:openSettings()
    local manager = self.appdock and self.appdock:getDAppManager()
    if not manager or type(manager.activate) ~= "function" then
        UIManager:show(InfoMessage:new{ text = T("Settings are unavailable.", "Einstellungen sind nicht verfügbar.") })
        return
    end
    UIManager:close(self)
    UIManager:nextTick(function() manager:activate("settings", self.home) end)
end

function QuickSettings:openManager()
    UIManager:close(self)
    UIManager:nextTick(function()
        self.appdock:showManager(self.home)
    end)
end

function QuickSettings:rotateScreen()
    -- Rotation.cycle() asks KOReader to rotate; the Screen hook in
    -- appdock_rotation.lua then rebuilds every AppDock screen for the new size.
    local ok = Rotation.cycle()
    if not ok then
        UIManager:show(InfoMessage:new{ text = _("Screen rotation is unavailable on this device.") })
        return false
    end
    UIManager:close(self)
    return true
end

function QuickSettings:toggleAutoRotate()
    if not (self.appdock.hasRotationSensor and self.appdock:hasRotationSensor()) then
        UIManager:show(InfoMessage:new{ text = _("This device has no rotation sensor.") })
        return false
    end
    self.appdock:setAutoRotate(not self.appdock:isAutoRotateEnabled())
    self:rebuild(true)
    return true
end

function QuickSettings:onRevealRecentApps()
    if self.appdock:isSimpleModeEnabled("quick_settings") then return false end
    local manager = self.appdock and self.appdock:getDAppManager()
    if manager and type(manager.showRecentDrawer) == "function" then
        manager:showRecentDrawer(self, self.home, self)
        return true
    end
    return false
end

function QuickSettings:fullRefresh()
    self:rebuild(false)
    self:_refresh("full", nil, true)
end

function QuickSettings:enterSleep()
    if type(Device.canSuspend) == "function" and Device:canSuspend() then
        UIManager:broadcastEvent(Event:new("RequestSuspend"))
    else
        UIManager:show(InfoMessage:new{ text = _("Sleep mode is unavailable on this device.") })
    end
end

function QuickSettings:togglePowerSaving()
    local enable = not self.appdock.settings.power_saving
    if enable then
        local wifi_on, wifi_available = getWifiState()
        if wifi_available and wifi_on then
            local ok, NetworkMgr = pcall(require, "ui/network/manager")
            if ok and NetworkMgr then AppDockDialogs.toggleWifi(NetworkMgr, true, function() end) end
        end
        local brightness = self:_brightnessState()
        if brightness and brightness.current > brightness.min then pcall(brightness.powerd.toggleFrontlight, brightness.powerd) end
    end
    self.appdock:setPowerSaving(enable)
    self:rebuild(true)
end

function QuickSettings:toggleWallpaper()
    local wallpaper = self.appdock.settings.wallpaper or {}
    if not wallpaper.path or wallpaper.path == "" then
        UIManager:show(InfoMessage:new{ text = _("Choose a local background image in Settings → Display first.") })
        return
    end
    local enabled = self.appdock:setWallpaper(nil, not wallpaper.enabled)
    if not enabled and not wallpaper.enabled then
        UIManager:show(InfoMessage:new{ text = _("The saved background image is unavailable or unsupported.") })
    end
    self:rebuild(true)
end

function QuickSettings:markAllNotificationsRead()
    self.appdock:markAllNotificationsRead()
    self:rebuild(true)
end

function QuickSettings:clearNotifications()
    self.appdock:clearNotifications()
    self:rebuild(true)
end

function QuickSettings:rebuild(refresh)
    applyTheme(self.appdock)
    local sw, sh = self.dimen.w, self.dimen.h
    -- Every measurement below was taken from 1512-px-wide reference
    -- screenshots (short screen side) and is scaled to the real screen.
    local scale_factor = math.min(sw, sh) / 1512
    local function R(value) return math.max(1, math.floor(value * scale_factor + .5)) end
    -- Portrait: one centred column.  Landscape: tiles in a right-hand panel,
    -- the notification card on the left (as on Android tablets).
    local landscape = sw > sh * 1.15
    local simple_mode = type(self.appdock.isSimpleModeEnabled) == "function" and self.appdock:isSimpleModeEnabled("quick_settings")

    -- Portrait: one full-width column.  Landscape: panel on the right, the
    -- notification card on the left (as on Android tablets).
    local panel_w = landscape and R(900) or (sw - 2 * R(48))
    local x0 = landscape and (sw - R(224) - panel_w) or math.floor((sw - panel_w) / 2)
    local card_w = landscape and R(805) or (panel_w + R(44))
    local card_x = landscape and R(202) or (x0 - R(22))
    if landscape then card_w = math.max(R(300), math.min(card_w, x0 - card_x - R(30))) end

    -- State ---------------------------------------------------------------
    local brightness = self:_brightnessState()
    local volume = getVolume()
    local wifi_on, wifi_available = getWifiState()
    local app_settings = self.appdock.settings or {}
    local theme_settings = app_settings.theme or {}
    local is_night = theme_settings.night_mode == true
    local wallpaper_settings = app_settings.wallpaper or {}
    local selected_tile_ids = type(self.appdock.getQuickSettingsTiles) == "function"
        and self.appdock:getQuickSettingsTiles()
        or { "wifi", "night", "refresh", "edit" }

    local tile_definitions = {
        wifi = {
            title = _("Wi-Fi"), icon_kind = "wifi",
            subtitle = wifi_available and (wifi_on and _("On") or _("Off")) or _("Unavailable"),
            active = wifi_on, wide = true,
            callback = function() self:toggleWifi() end,
        },
        night = {
            title = _("Night"), icon_kind = "moon",
            subtitle = is_night and _("On") or _("Off"),
            active = is_night, wide = true,
            callback = function() self:toggleNightMode() end,
        },
        refresh = {
            title = _("Refresh"), icon_kind = "refresh", active = false,
            callback = function() self:fullRefresh() end,
        },
        edit = {
            title = _("Edit"), icon_kind = "gear", active = false,
            callback = function() self:openManager() end,
        },
        rotate = {
            title = _("Rotate"), icon_kind = "rotate", active = false,
            callback = function() self:rotateScreen() end,
        },
        autorotate = {
            title = _("Auto-rotate"), icon_kind = "rotate",
            subtitle = (self.appdock.hasRotationSensor and self.appdock:hasRotationSensor())
                and (self.appdock:isAutoRotateEnabled() and _("On") or _("Off")) or _("Unavailable"),
            active = (self.appdock.hasRotationSensor and self.appdock:hasRotationSensor() and self.appdock:isAutoRotateEnabled()) or false,
            wide = true,
            callback = function() self:toggleAutoRotate() end,
        },
        sleep = {
            title = _("Sleep"), icon_kind = "power", active = false,
            callback = function() self:enterSleep() end,
        },
        power_saving = {
            title = _("Save power"), icon_kind = "battery",
            subtitle = app_settings.power_saving and _("On") or _("Off"),
            active = app_settings.power_saving == true, wide = true,
            callback = function() self:togglePowerSaving() end,
        },
        wallpaper = {
            title = _("Background"), icon_kind = "image",
            active = wallpaper_settings.enabled == true,
            callback = function() self:toggleWallpaper() end,
        },
    }
    local ALL_TILE_IDS = { "wifi", "night", "refresh", "edit", "rotate", "autorotate", "sleep", "power_saving", "wallpaper" }
    local circle_tiles = {}
    if self.edit_mode and not simple_mode then
        -- Edit mode shows every tile; tapping one adds or removes it.
        local selected = {}
        for _i, tile_id in ipairs(selected_tile_ids) do selected[tile_id] = true end
        for _i, tile_id in ipairs(ALL_TILE_IDS) do
            local definition = tile_definitions[tile_id]
            circle_tiles[#circle_tiles + 1] = {
                title = definition.title, icon_kind = definition.icon_kind,
                active = selected[tile_id] == true,
                callback = function()
                    self.appdock:setQuickTileEnabled(tile_id, not selected[tile_id])
                    self:rebuild(true)
                end,
            }
        end
    else
        for _i, tile_id in ipairs(selected_tile_ids) do
            local definition = tile_definitions[tile_id]
            if definition then circle_tiles[#circle_tiles + 1] = definition end
        end
    end

    -- Building ------------------------------------------------------------
    local content = OverlapGroup:new{
        dimen = Geom:new{ w = sw, h = sh },
        allow_mirroring = false,
    }
    local function add(widget, x, y)
        widget.overlap_offset = { math.floor(x), math.floor(y) }
        table.insert(content, widget)
        return widget
    end
    -- Notification cards live in their own group: they slide in from the left
    -- after the sheet has opened, independent of the sheet's vertical motion.
    local cards_group = OverlapGroup:new{
        dimen = Geom:new{ w = sw, h = sh },
        allow_mirroring = false,
    }
    local function add_card(widget, x, y)
        widget.overlap_offset = { math.floor(x), math.floor(y) }
        table.insert(cards_group, widget)
        return widget
    end

    -- Status row (sketch): time left, date centred, battery right ----------
    local status_cy = R(52)
    local left_x, right_x = x0 + R(10), x0 + panel_w - R(10)
    local time_widget = TextWidget:new{ text = os.date("%H:%M"), face = Font:getFace("cfont", R(32)), fgcolor = solid(GC.white), bold = true, padding = 0 }
    add(time_widget, left_x, status_cy - math.floor(time_widget:getSize().h / 2))
    local date_text = os.date("%a") .. ", " .. tostring(tonumber(os.date("%d"))) .. "." .. tostring(tonumber(os.date("%m"))) .. "."
    local date_widget = TextWidget:new{ text = date_text, face = Font:getFace("cfont", R(30)), fgcolor = solid(GC.white), bold = true, padding = 0 }
    local date_size = date_widget:getSize()
    add(date_widget, x0 + math.floor((panel_w - date_size.w) / 2), status_cy - math.floor(date_size.h / 2))
    local cursor = right_x
    local battery, charging = getBatteryInfo()
    if battery then
        local bw, bh, inset = R(46), R(26), R(3)
        local bx = cursor - bw - R(4)
        local by = status_cy - math.floor(bh / 2)
        add(Glass.Shape:new{ width = R(4), height = R(12), radius = R(2), color = GC.white }, bx + bw, status_cy - R(6))
        add(Glass.Shape:new{ width = bw, height = bh, radius = R(8), color = GC.white }, bx, by)
        add(Glass.Shape:new{ width = bw - 2 * inset, height = bh - 2 * inset, radius = R(6), color = GC.battery_in }, bx + inset, by + inset)
        local fill_w = math.max(R(4), math.floor((bw - 2 * inset) * math.max(0, math.min(100, battery)) / 100))
        add(Glass.Shape:new{ width = fill_w, height = bh - 2 * inset, radius = R(6), color = GC.white }, bx + inset, by + inset)
        local battery_text = TextWidget:new{ text = tostring(battery) .. "%", face = Font:getFace("cfont", R(28)), fgcolor = solid(GC.white), bold = true, padding = 0 }
        local bsize = battery_text:getSize()
        add(battery_text, bx - R(12) - bsize.w, status_cy - math.floor(bsize.h / 2))
        cursor = bx - R(12) - bsize.w - R(16)
    end
    if charging then
        add(Glass.Icon:new{ kind = "bolt", size = R(26), color = GC.white }, cursor - R(26), status_cy - R(13))
        cursor = cursor - R(34)
    end
    if wifi_on then
        add(Glass.Icon:new{ kind = "wifi", size = R(32), color = GC.white }, cursor - R(32), status_cy - R(16))
    end

    -- Sliders side by side: brightness left, volume right -------------------
    local slider_gap = R(24)
    local slider_w = math.floor((panel_w - slider_gap) / 2)
    local slider_h = R(112)
    local slider_y = R(112)
    self.slider = add(BrightnessSlider:new{
        sheet = self, width = slider_w, height = slider_h, brightness = brightness,
        icon_kind = "sun", show_corner = false,
    }, x0, slider_y)
    self.volume_slider = add(BrightnessSlider:new{
        sheet = self, width = slider_w, height = slider_h, brightness = volume,
        icon_kind = "headphones", show_corner = false,
        on_set = function(value) self:setVolume(value) end,
    }, x0 + slider_w + slider_gap, slider_y)

    -- Quick access circles (five per row, label underneath) -------------------
    local circle_d = R(108)
    local cell_w = math.floor(panel_w / 5)
    local circle_cell_h = circle_d + R(80)
    local circle_top = slider_y + slider_h + R(44)
    local circle_pitch = circle_d + R(84)
    local circle_rows = math.max(1, math.ceil(#circle_tiles / 5))
    local tile_icon_count = 0
    for index, tile in ipairs(circle_tiles) do
        tile_icon_count = tile_icon_count + 1
        local col = (index - 1) % 5
        local row = math.floor((index - 1) / 5)
        add(QuickTile:new{
            appdock = self.appdock, title = tile.title, icon_kind = tile.icon_kind,
            active = tile.active, callback = tile.callback,
            kind = "circle", circle_diameter = circle_d, width = cell_w, height = circle_cell_h,
        }, x0 + col * cell_w, circle_top + row * circle_pitch)
    end

    -- Footer row: edit quick access (left), handle (centre), settings (right) --
    local circles_bottom = circle_top + (circle_rows - 1) * circle_pitch + circle_d + R(72)
    local footer_cy = circles_bottom + R(42)
    local footer_box, footer_icon = R(76), R(42)
    if not simple_mode then
        add(QuickTile:new{
            appdock = self.appdock, title = "", icon_kind = self.edit_mode and "check" or "pencil", kind = "bare",
            circle_diameter = footer_icon, width = footer_box, height = footer_box,
            callback = function() self:toggleEditMode() end,
        }, x0, footer_cy - math.floor(footer_box / 2))
    end
    add(QuickTile:new{
        appdock = self.appdock, title = "", icon_kind = "gear", kind = "bare",
        circle_diameter = footer_icon, width = footer_box, height = footer_box,
        callback = function() self:openSettings() end,
    }, x0 + panel_w - footer_box, footer_cy - math.floor(footer_box / 2))

    local pager_y = footer_cy
    if self.edit_mode then
        local hint = TextWidget:new{
            text = T("Tap to show or hide", "Antippen zum Ein-/Ausblenden"),
            face = Font:getFace("cfont", R(24)), fgcolor = solid(GC.white), bold = true,
            max_width = panel_w - 2 * footer_box - R(30), padding = 0,
        }
        local hsize = hint:getSize()
        add(hint, x0 + math.floor((panel_w - hsize.w) / 2), footer_cy - math.floor(hsize.h / 2))
    elseif not simple_mode then
        local bar_w, bar_h = R(160), R(8)
        add(Glass.Shape:new{ width = bar_w, height = bar_h, radius = math.floor(bar_h / 2), color = GC.pager },
            x0 + math.floor((panel_w - bar_w) / 2), pager_y - math.floor(bar_h / 2))
    end
    local panel_bottom = footer_cy + footer_box
    self.footer_top = footer_cy - math.floor(footer_box / 2)
    self.sheet_radius = R(40)
    self.sheet_edge = R(4)
    local row1_y, tile_h, row2_y = slider_y, slider_h, slider_y

    -- Card column: ongoing media + notifications -------------------------------
    local card_y = landscape and R(94) or (panel_bottom + R(35))
    local media_snapshot = Media.snapshot()
    if media_snapshot then
        local media_h = scale(132)
        add_card(MediaCard:new{
            media = media_snapshot, width = card_w, height = media_h, compact = false,
            on_action = function(action, argument)
                Media.invoke(action, argument)
                self:rebuild(true)
            end,
        }, card_x, card_y)
        card_y = card_y + media_h + R(20)
    end
    local cards_top = card_y
    local show_notifications = not simple_mode
    local notification_items = show_notifications and self.appdock:getNotifications(3) or {}
    local unread_notifications = self.appdock:getUnreadNotificationCount()
    local cards_bottom = card_y
    if show_notifications then
        local card_radius = R(34)
        if #notification_items == 0 then
            local card_h = R(108)
            add_card(Glass.Shape:new{ width = card_w, height = card_h, radius = card_radius, color = GC.glass }, card_x, card_y)
            local empty = TextWidget:new{ text = _("No notifications"), face = Font:getFace("cfont", R(27)), fgcolor = solid(GC.white), bold = true, max_width = card_w - R(40), padding = 0 }
            local esize = empty:getSize()
            add_card(empty, card_x + math.floor((card_w - esize.w) / 2), card_y + math.floor((card_h - esize.h) / 2))
            cards_bottom = card_y + card_h
        else
            local pad, row_h, row_gap, action_h = R(16), R(84), R(8), R(56)
            local card_h = pad + #notification_items * (row_h + row_gap) + action_h + pad - row_gap
            add_card(Glass.Shape:new{ width = card_w, height = card_h, radius = card_radius, color = GC.glass }, card_x, card_y)
            for index, notification in ipairs(notification_items) do
                add_card(NotificationRow:new{
                    notification = notification, width = card_w - 2 * pad, height = row_h,
                    callback = function()
                        self.appdock:markNotificationRead(notification.id)
                        self:rebuild(true)
                    end,
                }, card_x + pad, card_y + pad + (index - 1) * (row_h + row_gap))
            end
            local action_y = card_y + card_h - pad - action_h
            local action_w = math.floor((card_w - 2 * pad - R(12)) / 2)
            add_card(QuickTile:new{
                appdock = self.appdock, title = _("Read all"), active = false, callback = function() self:markAllNotificationsRead() end,
                kind = "wide", width = action_w, height = action_h, show_corner = false,
            }, card_x + pad, action_y)
            add_card(QuickTile:new{
                appdock = self.appdock, title = _("Clear all"), active = false, callback = function() self:clearNotifications() end,
                kind = "wide", width = action_w, height = action_h, show_corner = false,
            }, card_x + pad + action_w + R(12), action_y)
            cards_bottom = card_y + card_h
        end
    end

    -- Hit areas: a tap outside all of them closes the shade.
    self.hit_rects = {
        Geom:new{ x = x0 - R(24), y = 0, w = panel_w + R(48), h = panel_bottom },
    }
    if cards_bottom > cards_top or media_snapshot then
        self.hit_rects[#self.hit_rects + 1] = Geom:new{ x = card_x, y = landscape and R(94) or (panel_bottom + R(35)), w = card_w, h = math.max(R(108), cards_bottom - (landscape and R(94) or (panel_bottom + R(35)))) }
    end
    self.sheet_frame = { dimen = self.hit_rects[1] }
    self.sheet_height = math.max(panel_bottom, cards_bottom)

    self.layout = {
        simple_mode = simple_mode,
        landscape_panel = landscape,
        glass = true,
        tile_count = #circle_tiles,
        tile_icon_count = tile_icon_count,
        has_close_button = true,
        has_grab_handle = not simple_mode and not self.edit_mode,
        slider_has_thumb = self.slider._thumb_x ~= nil,
        show_notifications = show_notifications,
        compact = false,
        tile_y = row1_y,
        tile_height = tile_h,
        gap = R(20),
        slider_y = row2_y,
        slider_height = tile_h,
        content_bottom = math.max(panel_bottom, cards_bottom),
        sheet_height = self.sheet_height,
        panel_x = x0,
        panel_w = panel_w,
        card_x = card_x,
        card_w = card_w,
    }

    self:_freeCaches(true)
    self._cache_failed = nil
    self.panel_h = panel_bottom + R(14)
    self.cards_extent = card_x + card_w + R(12)
    self.cards_rect = Geom:new{ x = 0, y = landscape and R(94) or (panel_bottom + R(35)), w = self.cards_extent, h = math.max(R(108), cards_bottom - (landscape and R(94) or (panel_bottom + R(35)))) }
    self.offset_y = self.offset_y and math.max(-self.panel_h, math.min(0, self.offset_y)) or -self.panel_h
    self:clear()
    self[1] = content
    self[2] = cards_group
    self:_applyCards()
    if refresh then
        self:_refresh("ui", nil, true)
    end
end

function QuickSettings:_drawSheet(bb, x, y)
    local r = self.sheet_radius or 0
    local h = (self.panel_h or 0) + r
    Glass.drawShape(bb, x, y - r, self.dimen.w, h, r, GC.outline or GC.white_soft)
    Glass.drawShape(bb, x, y - r, self.dimen.w, h - (self.sheet_edge or 0), r, GC.sheet)
    if self[1] then self[1]:paintTo(bb, x, y) end
end

function QuickSettings:_freeCaches(keep_bg)
    if self._slider_base and self._slider_base.free then pcall(self._slider_base.free, self._slider_base) end
    self._slider_base, self._slider_base_failed = nil, nil
    if self._sheet_cache and self._sheet_cache.free then pcall(self._sheet_cache.free, self._sheet_cache) end
    self._sheet_cache = nil
    if not keep_bg then
        if self._bg and self._bg.free then pcall(self._bg.free, self._bg) end
        self._bg = nil
    end
end

-- Sheet + content are rendered once into an off-screen buffer; while the
-- sheet moves, a frame is just a copy of it (no widget layout, no text).
function QuickSettings:_buildSheetCache(kind)
    local w, h = self.dimen.w, self.panel_h
    if not self._sheet_cache and not self._cache_failed then
        local ok, cache = pcall(function()
            local c = Blitbuffer.new(w, h, kind)
            c:fill(Blitbuffer.COLOR_WHITE)
            self:_drawSheet(c, 0, 0)
            dither(c, 0, 0, w, h)
            return c
        end)
        if ok and cache then self._sheet_cache = cache else self._cache_failed = true end
    end
    return self._sheet_cache
end

function QuickSettings:_blitSheet(bb, x, y, off)
    local w, h = self.dimen.w, self.panel_h
    local cache = self:_buildSheetCache(bb:getType())
    if not cache then
        self:_drawSheet(bb, x, y + off)
        return dither(bb, x, y, w, math.min(self.dimen.h, h + off))
    end
    local dy, sy = y + off, 0
    if dy < y then sy = y - dy; dy = y end
    local hh = h - sy
    if hh <= 0 then return end
    bb:blitFrom(cache, x, dy, 0, sy, w, hh)
    -- give the rounded bottom corners back to the page below
    local bg, r = self._bg, self.sheet_radius or 0
    if bg and r > 0 then
        for row = h - r, h - 1 do
            local sy_row = y + off + row
            if sy_row >= y and sy_row < y + self.dimen.h then
                local d = row + .5 - (h - r)
                local inset = math.floor(r - math.sqrt(math.max(0, r * r - d * d)))
                if inset > 0 then
                    bb:blitFrom(bg, x, sy_row, 0, sy_row - y, inset, 1)
                    bb:blitFrom(bg, x + w - inset, sy_row, w - inset, sy_row - y, inset, 1)
                end
            end
        end
    end
end

function QuickSettings:paintTo(bb, x, y)
    local range = self.ges_events.TapOutsideQuickSettings[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    self.dimen.x, self.dimen.y = x, y
    self._pending = false
    local off = self.offset_y or -(self.panel_h or 0)
    -- Remember the untouched page once (the sheet starts hidden).
    if not self._bg and not self._bg_failed and off <= -(self.panel_h or 0) + 2 then
        local ok, snap = pcall(function()
            local c = Blitbuffer.new(self.dimen.w, self.dimen.h, bb:getType())
            c:blitFrom(bb, 0, 0, x, y, self.dimen.w, self.dimen.h)
            return c
        end)
        if ok and snap then self._bg = snap else self._bg_failed = true end
    end
    -- Rows the sheet covered in the previous frame are restored from it.
    local moving = (self._anim ~= nil or self.dragging) and self._bg ~= nil
    if self._bg and self._flush_h then
        local rh = math.min(self.dimen.h, self._flush_h)
        -- While the sheet moves it is an opaque copy, so the page is only
        -- restored below the sheet's bottom edge, never behind it.
        local from = 0
        if moving and not self._cache_failed then
            from = math.max(0, math.min(rh, off + (self.panel_h or 0)))
        end
        if rh > from then
            pcall(bb.blitFrom, bb, self._bg, x, y + from, 0, from, self.dimen.w, rh - from)
        end
    end
    self._flush_h = nil
    if off + (self.panel_h or 0) > 0 then
        if moving then
            self:_blitSheet(bb, x, y, off)
        else
            self:_drawSheet(bb, x, y + off)
            dither(bb, x, y, self.dimen.w, math.min(self.dimen.h, off + self.panel_h))
        end
    end
    -- Hidden cards (off screen to the left) are not painted at all: drawing
    -- them in every drag frame was a large part of the lag.
    local r = self.cards_rect
    if self[2] and r and (self.cards_p or 0) > 0 then
        local dx = self.cards_dx or 0
        self[2]:paintTo(bb, x + dx, y)
        dither(bb, x, y + r.y, math.min(self.dimen.w, r.w + dx), math.min(r.h, self.dimen.h - r.y))
    end
    -- Moves that arrived while this frame was pending go out next.
    if self._acc_h then UIManager:nextTick(function() self:_flush() end) end
end

function QuickSettings:onTapOutsideQuickSettings(arg, ges_ev)
    if ges_ev and ges_ev.pos then
        for _i, rect in ipairs(self.hit_rects or {}) do
            if ges_ev.pos:intersectWith(rect) then return true end
        end
        self:onClose()
    end
    return true
end

function QuickSettings:onShow()
    if not self._shown_once then
        self._shown_once = true
        if not self.dragging then
            UIManager:nextTick(function()
                if not self._closing then self:_animateTo(0, function() self:_slideCards() end) end
            end)
        end
    end
    return true
end

function QuickSettings:onCloseWidget()
    self._anim = nil
    self._closed_out = true
    self:_freeCaches(false)
end

function QuickSettings:onClose()
    if self._closing then return true end
    self._closing = true
    self._anim = nil
    self.dragging = false
    if (self.cards_p or 0) > 0 then self:_setCards(0) end
    self:_animateTo(-self.panel_h, function() UIManager:close(self) end)
    return true
end

-- Rotation (9.6.0): the blurred backdrop was captured at the old size.
Rotation.attach(QuickSettings, { relayout = function(self)
    self.dimen = Screen:getSize()
    self:_freeCaches(false)
    self._bg_failed = nil
    self:_freeCaches(false)
    self._bg_failed = nil
    self:rebuild(false)
end })

return QuickSettings
