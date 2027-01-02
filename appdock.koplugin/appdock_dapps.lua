--[[--
AppDock DApps: stateful in-app tools built around a pane contract.
DApps know only their assigned context.dimen, which makes the same instances
usable in a later split-screen host without global-layout rewrites.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local JSON = require("json")
local logger = require("logger")
local ok_subprocess, Subprocess = pcall(require, "ffi/util")
local AppDockDialogs = require("appdock_dialogs")
local ButtonDialog = AppDockDialogs.ButtonDialog
local ConfirmBox = AppDockDialogs.ConfirmBox
local DataStorage = require("datastorage")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = AppDockDialogs.InputDialog
local DeviceControls = require("appdock_device_controls")
local WindowDither = require("appdock_dither")
local hc_ok, HomescreenType = pcall(require, "appdock_honeycomb")
if not hc_ok then HomescreenType = nil end
local health_ok, Health = pcall(require, "appdock_health")
if not health_ok then Health = nil end
local features_ok, Features = pcall(require, "appdock_features")
if not features_ok then Features = nil end
local pet_ok, PetModule = pcall(require, "appdock_pet")
if not pet_ok then PetModule = nil end
local AppDockKeyboard = require("appdock_keyboard")
local DAppLogo = require("appdock_logo")
local Glass = require("appdock_glass")
local Layout = require("appdock_layout")
local Theme = require("appdock_theme")
local Wallpaper = require("appdock_wallpaper")
local AppDockFileChooser = require("appdock_filechooser")
local Gradient = require("appdock_gradient")
local Rotation = require("appdock_rotation")
local InfoMessage = AppDockDialogs.InfoMessage
local OverlapGroup = require("ui/widget/overlapgroup")
local TextWidget = require("ui/widget/textwidget")
local ok_appdock_text, AppDockText = pcall(require, "appdock_text")
if not ok_appdock_text or type(AppDockText) ~= "table" then
    AppDockText = { TextBoxWidget = require("ui/widget/textboxwidget") }
end
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local gettext = require("gettext")
-- German texts for the Settings screens live in appdock_de_ui.lua; any other string,
-- and every other language, goes through KOReader's gettext as before.
local de_ui_cache
local function _(msg)
    local lang = G_reader_settings and G_reader_settings.readSetting and G_reader_settings:readSetting("language")
    if type(lang) == "string" and lang:sub(1, 2) == "de" then
        if de_ui_cache == nil then
            local ok_dict, dict = pcall(require, "appdock_de_ui")
            de_ui_cache = (ok_dict and type(dict) == "table") and dict or false
        end
        local hit = de_ui_cache and de_ui_cache[msg]
        if hit then return hit end
    end
    return gettext(msg)
end
local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then lfs = require("lfs") end

local MODULE_DIR = (debug.getinfo(1, "S").source:sub(2):match("(.*/)") or "")
local function requireAppDockModule(name)
    local previous_path = package.path
    package.path = MODULE_DIR .. "?.lua;" .. previous_path
    local ok, module = pcall(require, name)
    package.path = previous_path
    return ok and module or nil
end

local Screen = Device.screen
local ACTIVE_APPDOCK = nil
local MAX_WINDOW_COUNT = 8

local DAppManager = {}
DAppManager.__index = DAppManager

local DAppHost = InputContainer:extend{
    manager = nil,
    dapp_id = nil,
    dapp_ids = nil,
    split = false,
    active_pane = nil,
    active_panes = nil,
    split_ratio = nil,
    fullscreen_dapp_id = nil,
    fullscreen_restore = nil,
    _split_content_top = nil,
    _split_available = nil,
    _split_touch_range = nil,
    _split_last_y = nil,
    dimen = nil,
    covers_fullscreen = true,
}

-- Window Mode (Beta) can render everything from the 8 fast colors. Those
-- pixels refresh with the fast waveform, so regular UI refreshes of a window
-- host are downgraded to "fast" while the option is on.
local function windowDitherEnabled(host)
    local manager = host and host.is_window and host.manager
    local beta = manager and manager.appdock and manager.appdock.settings and manager.appdock.settings.beta
    return beta ~= nil and beta.windows_dither == true
end

local function windowRefreshType(host, refreshtype)
    if windowDitherEnabled(host) and (refreshtype == nil or refreshtype == "ui" or refreshtype == "partial") then
        return "fast"
    end
    return refreshtype or "ui"
end

-- A dedicated host keeps windowing deliberately bounded: ordinary DApps get
-- the same flexible local-pane contract as split screen, while plugin hosts
-- and the regular full-screen lifecycle remain untouched.
local DAppWindowHost = InputContainer:extend{
    manager = nil,
    dapp_id = nil,
    dapp_ids = nil,
    is_window = true,
    dimen = nil,
    window_rect = nil,
    window_states = nil,
    is_fullscreen = false,
    windowed_rect = nil,
    active_panes = nil,
    covers_fullscreen = true,
}

local DAppRecents = InputContainer:extend{
    manager = nil,
    dimen = nil,
    focus = nil,
    covers_fullscreen = true,
}

-- Full app list opened from the recents bar: searchable, paged grid.
local AllAppsDrawer = InputContainer:extend{
    manager = nil,
    source = nil,
    launch_home = nil,
    dismiss = nil,
    dimen = nil,
    query = "",
    page = 1,
    covers_fullscreen = false,
}

-- Android's app-drawer icon: a 3x3 grid of dots, drawn with solid rects.
local GridGlyph = Widget:extend{ size = 24, ink = nil }

function GridGlyph:init()
    self.dimen = Geom:new{ w = self.size, h = self.size }
end

function GridGlyph:getSize()
    return self.dimen
end

function GridGlyph:paintTo(bb, x, y)
    local size = self.size
    local dot = math.max(2, math.floor(size * .17))
    local pitch = math.floor((size - dot) / 2)
    for row = 0, 2 do
        for col = 0, 2 do
            bb:paintRect(x + col * pitch, y + row * pitch, dot, dot, self.ink or Blitbuffer.COLOR_BLACK)
        end
    end
end

local RecentDrawer = InputContainer:extend{
    manager = nil,
    source = nil,
    launch_home = nil,
    dismiss = nil,
    dimen = nil,
    sheet_layer = nil,
    sheet_frame = nil,
    sheet_height = nil,
    sheet_y = nil,
    covers_fullscreen = false,
}

local function bindGlobalPageKeys(widget)
    if not Device:hasKeys() or not Device.input or not Device.input.group then return end
    widget.key_events = widget.key_events or {}
    widget.key_events.Close = { { Device.input.group.Back } }
    local up, down = DeviceControls.pageKeyGroups()
    if up then widget.key_events.BrightnessUp = { { up } } end
    if down then widget.key_events.BrightnessDown = { { down } } end
end

local function handleGlobalPageKeyRepeat(widget, key)
    local up, down = DeviceControls.pageKeyGroups()
    if up and key == up then DeviceControls.showPowerMenu(); return true end
    if down and key == down then DeviceControls.showScreensaver(); return true end
    return InputContainer.onKeyRepeat and InputContainer.onKeyRepeat(widget, key) or false
end

local ActionChip = InputContainer:extend{
    title = nil,
    symbol = nil,
    callback = nil,
    hold_callback = nil,
    logo = nil,
    glyph = nil, -- optional function(size, ink) -> widget, used instead of logo/symbol
    width = nil,
    height = nil,
    background = nil,
    foreground = nil,
}

local SplitDivider = InputContainer:extend{
    host = nil,
    width = nil,
    height = nil,
    dimen = nil,
}

local SettingsSearchBar = InputContainer:extend{
    text = nil,
    callback = nil,
    width = nil,
    height = nil,
    dimen = nil,
}

local SettingsAppearancePreview = InputContainer:extend{
    night_mode = false,
    callback = nil,
    width = nil,
    height = nil,
    dimen = nil,
}

local SettingsCategory = InputContainer:extend{
    title = nil,
    subtitle = nil,
    value = nil,
    logo = nil,
    selected = false,
    callback = nil,
    width = nil,
    height = nil,
}

local SettingsRow = InputContainer:extend{
    title = nil,
    subtitle = nil,
    value = nil,
    in_card = false,
    icon = nil,
    enabled = false,
    show_state = true,
    toggle = false,
    -- indicator: "radio" or "check" draws a selection mark on the right
    -- (used by settings sub pages); `checked` is its state.
    indicator = nil,
    checked = false,
    group_position = "single",
    callback = nil,
    width = nil,
    height = nil,
}

local SettingsBackButton = InputContainer:extend{
    width = nil,
    height = nil,
    callback = nil,
}

local StorageSummary = Widget:extend{
    width = nil,
    height = nil,
    segments = nil,
}

local StorageDApps = Widget:extend{
    width = nil,
    height = nil,
    entries = nil,
}

local ClockFace = Widget:extend{
    dimen = nil,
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

local PALETTE = {
    background = color(250, 248, 255, Blitbuffer.COLOR_WHITE),
    surface = color(242, 240, 247, Blitbuffer.COLOR_LIGHT_GRAY),
    surface_variant = color(228, 225, 235, Blitbuffer.COLOR_GRAY_8),
    primary = color(214, 227, 255, Blitbuffer.COLOR_GRAY_8),
    on_primary = color(23, 59, 111, Blitbuffer.COLOR_DARK_GRAY),
    secondary = color(225, 221, 242, Blitbuffer.COLOR_GRAY_7),
    on_secondary = color(59, 54, 79, Blitbuffer.COLOR_DARK_GRAY),
    on_surface = color(31, 29, 36, Blitbuffer.COLOR_BLACK),
    on_variant = color(76, 73, 84, Blitbuffer.COLOR_DARK_GRAY),
    outline = color(121, 117, 128, Blitbuffer.COLOR_GRAY),
}

-- Android (Material You, warm peach) look used by the Settings DApp. Values are
-- measured from the reference Android Settings screenshot. Grayscale panels
-- fall back to the fixed contrast roles.
local SP = {
    background = color(255, 237, 231, Blitbuffer.COLOR_WHITE),
    surface = color(255, 251, 255, Blitbuffer.COLOR_WHITE),
    surface_variant = color(253, 219, 208, Blitbuffer.COLOR_GRAY_8),
    primary = color(168, 57, 0, Blitbuffer.COLOR_DARK_GRAY),
    on_primary = color(255, 255, 255, Blitbuffer.COLOR_WHITE),
    secondary = color(253, 219, 208, Blitbuffer.COLOR_GRAY_7),
    on_secondary = color(25, 25, 25, Blitbuffer.COLOR_BLACK),
    on_surface = color(25, 25, 25, Blitbuffer.COLOR_BLACK),
    on_variant = color(128, 128, 128, Blitbuffer.COLOR_DARK_GRAY),
    section = color(102, 102, 102, Blitbuffer.COLOR_DARK_GRAY),
    placeholder = color(153, 153, 153, Blitbuffer.COLOR_GRAY),
    outline = color(121, 117, 128, Blitbuffer.COLOR_GRAY),
    title = color(0, 0, 0, Blitbuffer.COLOR_BLACK),
}
-- Round category icons, one colour per category like Android Settings.
local SETTINGS_ICON_COLORS = {
    network = color(35, 113, 238, Blitbuffer.COLOR_DARK_GRAY),
    display = color(237, 105, 9, Blitbuffer.COLOR_DARK_GRAY),
    storage = color(0, 131, 144, Blitbuffer.COLOR_DARK_GRAY),
    simple = color(0, 135, 88, Blitbuffer.COLOR_DARK_GRAY),
    lockscreen = color(94, 84, 220, Blitbuffer.COLOR_DARK_GRAY),
    homescreen = color(222, 45, 120, Blitbuffer.COLOR_DARK_GRAY),
    dockai = color(16, 163, 127, Blitbuffer.COLOR_DARK_GRAY),
    other = color(118, 118, 118, Blitbuffer.COLOR_DARK_GRAY),
    search = color(118, 118, 118, Blitbuffer.COLOR_DARK_GRAY),
}

local function applyTheme(appdock)
    ACTIVE_APPDOCK = appdock
    local palette = Theme.getPalette(appdock)
    PALETTE.background = palette.background
    PALETTE.surface = palette.surface
    PALETTE.surface_variant = palette.surface_variant
    PALETTE.primary = palette.button or palette.primary
    PALETTE.on_primary = palette.on_button or palette.on_primary
    PALETTE.secondary = palette.secondary
    PALETTE.on_secondary = palette.on_secondary
    PALETTE.on_surface = palette.on_surface
    PALETTE.on_variant = palette.on_variant
    PALETTE.outline = palette.outline
    PALETTE.role_gradients = palette.role_gradients
end

-- Role gradient (Theme `gradients`, 9.8.0) matching a flat fill taken from
-- PALETTE, or nil. Lets buttons keep passing the same flat colors while a theme
-- such as Aurora paints them as gradients.
local function gradientForFill(fill)
    local gradients = PALETTE.role_gradients
    if not gradients then return nil end
    local ok, role = pcall(function()
        if fill == nil or fill == PALETTE.surface_variant then return "surface_variant" end
        if fill == PALETTE.primary then return "button" end
        if fill == PALETTE.secondary then return "secondary" end
        if fill == PALETTE.surface then return "surface" end
        return nil
    end)
    return ok and role and gradients[role] or nil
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

local RefreshIntervalDialog = InputContainer:extend{ appdock = nil, dimen = nil, track = nil, thumb = nil, value_label = nil }
function RefreshIntervalDialog:init()
    applyTheme(self.appdock); self.dimen = Screen:getSize(); self.min_interval, self.max_interval = 15, 300
    self.interval = type(self.appdock.getRefreshInterval) == "function" and self.appdock:getRefreshInterval() or 60
    self.ges_events = { TapRefreshInterval = { GestureRange:new{ ges = "tap", range = function() return self.track and self.track.dimen end } }, PanRefreshInterval = { GestureRange:new{ ges = "pan", range = function() return self.track and self.track.dimen end } }, PanReleaseRefreshInterval = { GestureRange:new{ ges = "pan_release", range = function() return self.track and self.track.dimen end } } }
    self:rebuild()
end
function RefreshIntervalDialog:_formatInterval(seconds)
    if seconds % 60 == 0 then return string.format(_("Every %d min"), seconds / 60) end
    return string.format(_("Every %d sec"), seconds)
end
function RefreshIntervalDialog:_setFromGesture(_, ges_ev)
    if not self.track or not ges_ev or not ges_ev.pos then return true end
    local x = math.max(self.track.dimen.x, math.min(self.track.dimen.x + self.track.dimen.w, ges_ev.pos.x))
    local ratio = (x - self.track.dimen.x) / math.max(1, self.track.dimen.w)
    self.interval = math.floor((self.min_interval + ratio * (self.max_interval - self.min_interval)) / 15 + .5) * 15
    self.interval = math.max(self.min_interval, math.min(self.max_interval, self.interval)); if type(self.appdock.setRefreshInterval) == "function" then self.appdock:setRefreshInterval(self.interval) end; self:rebuild(); UIManager:setDirty(self, "ui")
    if UIManager.forceRePaint then UIManager:forceRePaint() end; return true
end
RefreshIntervalDialog.onTapRefreshInterval, RefreshIntervalDialog.onPanRefreshInterval, RefreshIntervalDialog.onPanReleaseRefreshInterval = RefreshIntervalDialog._setFromGesture, RefreshIntervalDialog._setFromGesture, RefreshIntervalDialog._setFromGesture
function RefreshIntervalDialog:rebuild()
    local width, height = self.dimen.w, self.dimen.h; local panel_w, panel_h = math.min(width - scale(24), scale(520)), math.min(height - scale(24), scale(340)); local left, top = math.floor((width - panel_w) / 2), math.floor((height - panel_h) / 2)
    local track_x, track_y, track_w, track_h = left + scale(30), top + scale(142), panel_w - scale(60), scale(12); local ratio = (self.interval - self.min_interval) / (self.max_interval - self.min_interval)
    self.track = FrameContainer:new{ dimen = Geom:new{ x = track_x, y = track_y, w = track_w, h = track_h }, width = track_w, height = track_h, padding = 0, bordersize = 0, radius = scale(6), background = PALETTE.track, emptySizedWidget(track_w, track_h), overlap_offset = { track_x, track_y } }
    local thumb_size = scale(28); self.thumb = FrameContainer:new{ width = thumb_size, height = thumb_size, padding = 0, bordersize = 0, radius = scale(14), background = PALETTE.primary, emptySizedWidget(thumb_size, thumb_size), overlap_offset = { math.floor(track_x + ratio * track_w - thumb_size / 2), track_y - math.floor((thumb_size - track_h) / 2) } }
    self.value_label = TextWidget:new{ text = self:_formatInterval(self.interval), face = Font:getFace("cfont", scale(24)), fgcolor = PALETTE.on_surface, bold = true, padding = 0, overlap_offset = { left + scale(30), top + scale(82) } }
    local content = OverlapGroup:new{ dimen = Geom:new{ w = width, h = height }, allow_mirroring = false, Gradient.background(width, height, function() return FrameContainer:new{ width = width, height = height, padding = 0, bordersize = 0, background = PALETTE.background, emptySizedWidget(width, height) } end), FrameContainer:new{ width = panel_w, height = panel_h, padding = scale(24), bordersize = 0, radius = scale(18), background = PALETTE.surface, emptySizedWidget(panel_w, panel_h), overlap_offset = { left, top } }, TextWidget:new{ text = _("Refresh interval"), face = Font:getFace("cfont", scale(22)), fgcolor = PALETTE.on_surface, bold = true, padding = 0, overlap_offset = { left + scale(30), top + scale(32) } }, TextWidget:new{ text = _("Move the slider to choose the periodic full redraw."), face = Font:getFace("smallinfofont", scale(13)), fgcolor = PALETTE.on_variant, padding = 0, overlap_offset = { left + scale(30), top + scale(62) } }, self.value_label, self.track, self.thumb, ActionChip:new{ title = _("Done"), symbol = "✓", width = scale(100), height = scale(40), callback = function() UIManager:close(self) end, overlap_offset = { left + panel_w - scale(130), top + panel_h - scale(58) } } }; self:clear(); self[1] = content
end
function RefreshIntervalDialog:paintTo(bb, x, y)
    for _, name in ipairs({ "TapRefreshInterval", "PanRefreshInterval", "PanReleaseRefreshInterval" }) do local range = self.ges_events[name][1].range(); if range then range.x, range.y, range.w, range.h = self.track.dimen.x, self.track.dimen.y - scale(18), self.track.dimen.w, self.track.dimen.h + scale(36) end end
    return InputContainer.paintTo(self, bb, x, y)
end
function RefreshIntervalDialog:onCloseWidget() UIManager:setDirty("all", "ui") end

-- Screen DPI: slider that controls KOReader's screen DPI (same settings the stock "Screen DPI" menu writes).
-- Dragging only changes the pending value (live preview); "Apply" saves it and asks for the restart KOReader needs.
local ScreenDpiDialog = InputContainer:extend{ appdock = nil, dimen = nil, track = nil, thumb = nil }
local DPI_MIN, DPI_MAX, DPI_STEP = 90, 640, 5
local DPI_MARKS = { 120, 160, 240, 320, 480 }
local function dpiSizeName(dpi)
    if dpi <= 140 then return _("Small") end
    if dpi <= 200 then return _("Medium") end
    if dpi <= 280 then return _("Large") end
    if dpi <= 400 then return _("Extra large") end
    return _("Huge")
end
local function dpiIsAuto() return Screen.dpi_override == nil end
local function dpiAutoValue()
    local value = Screen.device and Screen.device.screen_dpi
    if type(value) ~= "number" then value = Device.display_dpi end
    return type(value) == "number" and math.floor(value + .5) or nil
end
local function dpiSummary()
    local value = Screen:getDPI() or 0
    if dpiIsAuto() then return string.format(_("Auto · %d DPI"), value) end
    return string.format("%d DPI · %s", value, dpiSizeName(value))
end
local function applyScreenDpi(value)
    local text = value and string.format(_("DPI set to %d. This will take effect after restarting."), value)
        or _("DPI set to auto. This will take effect after restarting.")
    G_reader_settings:saveSetting("screen_dpi", value)
    G_reader_settings:saveSetting("screen_dpi_auto", value == nil)
    if value then G_reader_settings:saveSetting("custom_screen_dpi", value) end
    pcall(function() G_reader_settings:flush() end)
    Device:setScreenDPI(value)
    UIManager:askForRestart(text)
end
function ScreenDpiDialog:init()
    applyTheme(self.appdock); self.dimen = Screen:getSize()
    self.start_dpi = Screen:getDPI() or 135
    self.base_scale = math.max(1, self.start_dpi)
    self.pending = math.max(DPI_MIN, math.min(DPI_MAX, self.start_dpi))
    self._hit = Geom:new{ x = 0, y = 0, w = 0, h = 0 }
    local function range() return self._hit end
    self.ges_events = {
        TapScreenDpi = { GestureRange:new{ ges = "tap", range = range } },
        PanScreenDpi = { GestureRange:new{ ges = "pan", range = range } },
        PanReleaseScreenDpi = { GestureRange:new{ ges = "pan_release", range = range } },
    }
    self:rebuild()
end
function ScreenDpiDialog:_set(value)
    value = math.floor(value / DPI_STEP + .5) * DPI_STEP
    value = math.max(DPI_MIN, math.min(DPI_MAX, value))
    if value == self.pending then return end
    self.pending = value
    self:rebuild(); UIManager:setDirty(self, "ui")
    if UIManager.forceRePaint then UIManager:forceRePaint() end
end
function ScreenDpiDialog:_setFromGesture(_, ges_ev)
    if not self.track or not ges_ev or not ges_ev.pos then return true end
    local d = self.track.dimen
    local x = math.max(d.x, math.min(d.x + d.w, ges_ev.pos.x))
    self:_set(DPI_MIN + (x - d.x) / math.max(1, d.w) * (DPI_MAX - DPI_MIN))
    return true
end
ScreenDpiDialog.onTapScreenDpi, ScreenDpiDialog.onPanScreenDpi, ScreenDpiDialog.onPanReleaseScreenDpi = ScreenDpiDialog._setFromGesture, ScreenDpiDialog._setFromGesture, ScreenDpiDialog._setFromGesture
function ScreenDpiDialog:rebuild()
    local width, height = self.dimen.w, self.dimen.h
    local panel_w = math.min(width - scale(24), scale(580))
    local panel_h = math.min(height - scale(24), scale(480))
    local left, top = math.floor((width - panel_w) / 2), math.floor((height - panel_h) / 2)
    local pad = scale(30)
    local inner_w = panel_w - 2 * pad
    local ratio = (self.pending - DPI_MIN) / (DPI_MAX - DPI_MIN)
    local items = {}
    local function add(widget) items[#items + 1] = widget end
    local function text(str, size, color, bold, x, y, max_w)
        return TextWidget:new{ text = str, face = Font:getFace("cfont", size), fgcolor = color, bold = bold, padding = 0,
            max_width = max_w, overlap_offset = { x, y } }
    end
    add(Gradient.background(width, height, function() return FrameContainer:new{ width = width, height = height, padding = 0, bordersize = 0, background = PALETTE.background, emptySizedWidget(width, height) } end))
    add(FrameContainer:new{ width = panel_w, height = panel_h, padding = scale(24), bordersize = 0, radius = scale(18), background = PALETTE.surface, emptySizedWidget(panel_w, panel_h), overlap_offset = { left, top } })
    add(text(_("Screen DPI"), scale(22), PALETTE.on_surface, true, left + pad, top + scale(24), inner_w))
    add(TextWidget:new{ text = _("Higher values make text and icons bigger."), face = Font:getFace("smallinfofont", scale(13)), fgcolor = PALETTE.on_variant, padding = 0, max_width = inner_w, overlap_offset = { left + pad, top + scale(68) } })
    -- live preview: the text is drawn at the size it would have at the pending DPI
    local card_y, card_h = top + scale(104), scale(92)
    add(FrameContainer:new{ width = inner_w, height = card_h, padding = 0, bordersize = 0, radius = scale(14), background = PALETTE.surface_variant, emptySizedWidget(inner_w, card_h), overlap_offset = { left + pad, card_y } })
    local preview_size = math.max(scale(9), math.min(scale(54), math.floor(scale(22) * self.pending / self.base_scale + .5)))
    local preview = TextWidget:new{ text = _("Aa Sample"), face = Font:getFace("cfont", preview_size), fgcolor = PALETTE.on_surface, padding = 0, max_width = inner_w - scale(36) }
    local ph = preview:getSize().h
    preview.overlap_offset = { left + pad + scale(18), card_y + math.floor((card_h - ph) / 2) }
    add(preview)
    -- value + size name
    local value_y = top + scale(212)
    add(text(string.format("%d DPI", self.pending), scale(32), PALETTE.on_surface, true, left + pad, value_y, scale(220)))
    add(text(dpiSizeName(self.pending), scale(16), PALETTE.on_variant, false, left + pad, value_y + scale(54), scale(220)))
    local chip_w, chip_h = scale(58), scale(42)
    add(ActionChip:new{ title = "−", width = chip_w, height = chip_h, background = PALETTE.secondary, foreground = PALETTE.on_secondary,
        callback = function() self:_set(self.pending - DPI_STEP) end, overlap_offset = { left + panel_w - pad - 2 * chip_w - scale(10), value_y + scale(6) } })
    add(ActionChip:new{ title = "+", width = chip_w, height = chip_h, background = PALETTE.secondary, foreground = PALETTE.on_secondary,
        callback = function() self:_set(self.pending + DPI_STEP) end, overlap_offset = { left + panel_w - pad - chip_w, value_y + scale(6) } })
    -- slider
    local track_x, track_y, track_w, track_h = left + pad, top + scale(318), inner_w, scale(10)
    self.track = FrameContainer:new{ dimen = Geom:new{ x = track_x, y = track_y, w = track_w, h = track_h }, width = track_w, height = track_h, padding = 0, bordersize = 0, radius = scale(5), background = PALETTE.surface_variant, emptySizedWidget(track_w, track_h), overlap_offset = { track_x, track_y } }
    add(self.track)
    local fill_w = math.max(track_h, math.floor(ratio * track_w))
    add(FrameContainer:new{ width = fill_w, height = track_h, padding = 0, bordersize = 0, radius = scale(5), background = PALETTE.primary, emptySizedWidget(fill_w, track_h), overlap_offset = { track_x, track_y } })
    for _i, mark in ipairs(DPI_MARKS) do
        local mx = math.floor(track_x + (mark - DPI_MIN) / (DPI_MAX - DPI_MIN) * track_w)
        local tick_w, tick_h = scale(3), scale(8)
        add(FrameContainer:new{ width = tick_w, height = tick_h, padding = 0, bordersize = 0, background = PALETTE.outline, emptySizedWidget(tick_w, tick_h), overlap_offset = { mx - 1, track_y + track_h + scale(6) } })
        local label = TextWidget:new{ text = tostring(mark), face = Font:getFace("smallinfofont", scale(11)), fgcolor = PALETTE.on_variant, padding = 0 }
        label.overlap_offset = { mx - math.floor(label:getSize().w / 2), track_y + track_h + scale(16) }
        add(label)
    end
    local thumb_size = scale(36)
    self.thumb = FrameContainer:new{ width = thumb_size, height = thumb_size, padding = 0, bordersize = scale(3), color = PALETTE.surface, radius = scale(18), background = PALETTE.on_surface, emptySizedWidget(thumb_size - 2 * scale(3), thumb_size - 2 * scale(3)),
        overlap_offset = { math.floor(track_x + ratio * track_w - thumb_size / 2), track_y - math.floor((thumb_size - track_h) / 2) } }
    add(self.thumb)
    self._hit.x, self._hit.y, self._hit.w, self._hit.h = track_x - scale(18), track_y - scale(26), track_w + scale(36), track_h + scale(52)
    -- bottom actions
    local by, bh = top + panel_h - scale(62), scale(44)
    local auto_text = dpiAutoValue() and string.format(_("Auto (%d)"), dpiAutoValue()) or _("Auto")
    add(ActionChip:new{ title = auto_text, width = scale(130), height = bh, background = PALETTE.secondary, foreground = PALETTE.on_secondary,
        callback = function() UIManager:close(self); applyScreenDpi(nil) end, overlap_offset = { left + pad, by } })
    add(ActionChip:new{ title = _("Cancel"), width = scale(110), height = bh, background = PALETTE.secondary, foreground = PALETTE.on_secondary,
        callback = function() UIManager:close(self) end, overlap_offset = { left + panel_w - pad - scale(110) - scale(10) - scale(120), by } })
    add(ActionChip:new{ title = _("Apply"), width = scale(120), height = bh,
        callback = function() local value = self.pending; UIManager:close(self); applyScreenDpi(value) end, overlap_offset = { left + panel_w - pad - scale(120), by } })
    local content = OverlapGroup:new{ dimen = Geom:new{ w = width, h = height }, allow_mirroring = false }
    for _i, item in ipairs(items) do content[#content + 1] = item end
    self:clear(); self[1] = content
end
function ScreenDpiDialog:onCloseWidget() UIManager:setDirty("all", "ui") end
local LEGACY_FILE_HANDLERS = {
    night_lua = { "lua" },
    dreader = { "epub", "html", "htm", "xhtml" },
    markup = { "md", "markdown", "mdown", "mkdn" },
}

local function normalizedExtensions(source)
    local result, seen = {}, {}
    for extension_index, extension in ipairs(type(source) == "table" and source or {}) do
        local normalized = type(extension) == "string" and extension:lower():gsub("^%.", "") or ""
        if normalized:match("^[a-z0-9]+$") and #normalized <= 12 and not seen[normalized] and #result < 12 then
            result[#result + 1], seen[normalized] = normalized, true
        end
    end
    return result
end

local function safeSessionValue(value, depth, budget)
    local value_type = type(value)
    if value_type == "nil" or value_type == "boolean" then return value end
    if value_type == "number" then
        if value ~= value or value == math.huge or value == -math.huge then return nil, false end
        return value
    end
    if value_type == "string" then
        if #value > 1024 then return value:sub(1, 1024) end
        return value
    end
    if value_type ~= "table" or depth >= 3 then return nil, false end
    local result, count = {}, 0
    for key, item in pairs(value) do
        count = count + 1
        if count > 24 or budget.remaining <= 0 then return nil, false end
        local key_type = type(key)
        if not ((key_type == "number" and key >= 1 and key <= 24 and math.floor(key) == key) or (key_type == "string" and #key <= 48 and key:match("^[%w_%-]+$"))) then return nil, false end
        if key_type == "string" then
            local normalized_key = key:lower()
            if normalized_key:find("content", 1, true) or normalized_key:find("document", 1, true) or normalized_key:find("token", 1, true)
                    or normalized_key:find("secret", 1, true) or normalized_key:find("password", 1, true) or normalized_key == "key" then
                return nil, false
            end
        end
        budget.remaining = budget.remaining - 1
        local copied, valid = safeSessionValue(item, depth + 1, budget)
        if valid == false then return nil, false end
        result[key] = copied
    end
    return result
end

local function sanitizeSessionState(value)
    if value == nil then return nil end
    local copied, valid = safeSessionValue(value, 0, { remaining = 96 })
    if valid == false then return nil end
    return copied
end

local function paintLine(bb, x0, y0, x1, y1, thickness, ink)
    local dx, dy = x1 - x0, y1 - y0
    local steps = math.max(math.abs(dx), math.abs(dy))
    if steps < 1 then
        bb:paintRect(math.floor(x0), math.floor(y0), thickness, thickness, ink)
        return
    end
    for step = 0, steps do
        local x = math.floor(x0 + dx * step / steps - thickness / 2)
        local y = math.floor(y0 + dy * step / steps - thickness / 2)
        bb:paintRect(x, y, thickness, thickness, ink)
    end
end

local function humanSize(bytes)
    if bytes >= 1024 * 1024 then return string.format("%.1f MB", bytes / (1024 * 1024)) end
    if bytes >= 1024 then return string.format("%.1f KB", bytes / 1024) end
    return string.format("%d B", bytes)
end

local function safeAttributes(path, selector)
    local ok, value = pcall(lfs.attributes, path, selector)
    if not ok then return nil end
    return value
end

local function safeDirectory(path)
    local ok, iterator, state = pcall(lfs.dir, path)
    if not ok or type(iterator) ~= "function" then return nil, nil end
    return iterator, state
end

local function directorySize(path, depth, budget)
    if not path or depth > 5 or budget.count >= budget.limit then return 0 end
    local mode = safeAttributes(path, "mode")
    if mode == "file" then
        budget.count = budget.count + 1
        return tonumber(safeAttributes(path, "size")) or 0
    end
    if mode ~= "directory" then return 0 end
    local total = 0
    local iterator, state = safeDirectory(path)
    if not iterator then return 0 end
    for name in iterator, state do
        if name ~= "." and name ~= ".." and budget.count < budget.limit then
            total = total + directorySize(path .. "/" .. name, depth + 1, budget)
        end
    end
    return total
end

local function collectDAppStorage(appdock, manager)
    local entries, installed = {}, appdock and appdock.settings and appdock.settings.store and appdock.settings.store.installed or {}
    for id, record in pairs(installed or {}) do
        if record and record.file then
            local budget = { count = 0, limit = 1200 }
            local bytes = directorySize(record.file, 0, budget)
            local definition = manager and manager.definitions and manager.definitions[id]
            table.insert(entries, { id = id, title = definition and definition.title or id, bytes = bytes })
        end
    end
    table.sort(entries, function(left, right)
        if left.bytes == right.bytes then return left.title:lower() < right.title:lower() end
        return left.bytes > right.bytes
    end)
    return entries
end

local function collectStorageSegments(appdock, manager)
    local data_dir = DataStorage:getDataDir()
    local entries, total, budget = {}, 0, { count = 0, limit = 3000 }
    local iterator, state = safeDirectory(data_dir)
    if iterator then
        for name in iterator, state do
            if name ~= "." and name ~= ".." then
                local bytes = directorySize(data_dir .. "/" .. name, 0, budget)
                if bytes > 0 then
                    table.insert(entries, { title = name, bytes = bytes })
                    total = total + bytes
                end
            end
        end
    end
    table.sort(entries, function(left, right) return left.bytes > right.bytes end)
    local segments, top_count = {}, math.min(4, #entries)
    for index = 1, top_count do table.insert(segments, entries[index]) end
    local remainder = 0
    for index = top_count + 1, #entries do remainder = remainder + entries[index].bytes end
    if remainder > 0 then table.insert(segments, { title = _("Other"), bytes = remainder }) end
    if total == 0 then
        local dapps = collectDAppStorage(appdock, manager)
        for _, entry in ipairs(dapps) do total = total + entry.bytes end
        if total > 0 then segments = { { title = _("Installed DApps"), bytes = total } } end
    end
    if total == 0 then table.insert(segments, { title = _("AppDock data scan pending"), bytes = 0 }) end
    return segments, total, budget.count, collectDAppStorage(appdock, manager)
end

function StorageSummary:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
end

function StorageSummary:getSize()
    return self.dimen
end

function StorageSummary:paintTo(bb, x, y)
    local palette = { PALETTE.primary, PALETTE.secondary, PALETTE.on_surface, PALETTE.outline, PALETTE.surface_variant }
    local bar_y, bar_h = y + scale(10), scale(22)
    local total = 0
    for _, segment in ipairs(self.segments or {}) do total = total + segment.bytes end
    total = math.max(1, total)
    local cursor = x
    for index, segment in ipairs(self.segments or {}) do
        local width = index == #(self.segments or {}) and (x + self.width - cursor) or math.max(scale(2), math.floor(self.width * segment.bytes / total))
        bb:paintRect(cursor, bar_y, width, bar_h, palette[(index - 1) % #palette + 1])
        cursor = cursor + width
    end
    local legend_y = bar_y + bar_h + scale(16)
    for index, segment in ipairs(self.segments or {}) do
        local row_y = legend_y + (index - 1) * scale(24)
        bb:paintRect(x, row_y + scale(3), scale(10), scale(10), palette[(index - 1) % #palette + 1])
        local label = Theme.fitLabel(segment.title .. "  " .. humanSize(segment.bytes), self.width - scale(18), scale(12), 0)
        local text = TextWidget:new{ text = label, face = Font:getFace("smallinfofont", scale(12)), fgcolor = PALETTE.on_surface, max_width = self.width - scale(18) }
        text:paintTo(bb, x + scale(18), row_y)
    end
end

function StorageDApps:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
end

function StorageDApps:getSize()
    return self.dimen
end

function StorageDApps:paintTo(bb, x, y)
    local entries = self.entries or {}
    local title = TextWidget:new{ text = Theme.fitLabel(_("DApp storage usage"), self.width, scale(15), 0), face = Font:getFace("cfont", scale(15)), fgcolor = PALETTE.on_surface, bold = true, max_width = self.width }
    title:paintTo(bb, x, y)
    if #entries == 0 then
        TextWidget:new{ text = Theme.fitLabel(_("No installed DApps found"), self.width, scale(11), 0), face = Font:getFace("smallinfofont", scale(11)), fgcolor = PALETTE.on_variant, max_width = self.width }:paintTo(bb, x, y + scale(25))
        return
    end
    local max_bytes = math.max(1, entries[1].bytes)
    for index, entry in ipairs(entries) do
        if index > 6 then break end
        local row_y = y + scale(25) + (index - 1) * scale(29)
        local label = Theme.fitLabel(string.format("%s  ·  %s", entry.title, humanSize(entry.bytes)), self.width, scale(11), 0)
        TextWidget:new{ text = label, face = Font:getFace("smallinfofont", scale(11)), fgcolor = PALETTE.on_surface, max_width = self.width }:paintTo(bb, x, row_y)
        bb:paintRect(x, row_y + scale(18), math.max(scale(3), math.floor((self.width - scale(8)) * entry.bytes / max_bytes)), scale(4), PALETTE.primary)
    end
end

function ActionChip:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local foreground = self.foreground or PALETTE.on_surface
    local title_size = math.max(scale(8), math.min(scale(12), math.floor(self.height * .30)))
    local title = Theme.fitLabel(self.title or "", self.width, title_size, scale(12))
    local has_icon = self.glyph or self.logo or (self.symbol and self.symbol ~= "")
    local icon_size = math.max(scale(14), math.min(scale(24), math.floor(self.height * .52)))
    local icon_widget = nil
    if has_icon then
        icon_widget = self.glyph and self.glyph(icon_size, foreground) or self.logo and DAppLogo:new{
            kind = self.logo, size = icon_size, ink = foreground,
        } or TextWidget:new{
            text = self.symbol, face = Font:getFace("cfont", icon_size), fgcolor = foreground, bold = true, padding = 0,
        }
    end
    local title_widget = title ~= "" and TextWidget:new{
        text = title, face = Font:getFace("smallinfofont", title_size), fgcolor = foreground,
        bold = true, max_width = math.max(scale(8), self.width - scale(12)), padding = 0,
    } or nil
    local items = icon_widget and (title_widget and { icon_widget, title_widget } or { icon_widget }) or (title_widget and { title_widget } or {})
    local positions = Theme.centeredStack(self.height, items, title_widget and scale(2) or 0, scale(2))
    local layers = {}
    if icon_widget then
        table.insert(layers, CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = icon_widget:getSize().h },
            icon_widget,
            overlap_offset = { 0, positions[1] },
        })
    end
    if title ~= "" then
        local title_index = icon_widget and 2 or 1
        table.insert(layers, CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = title_widget:getSize().h },
            title_widget,
            overlap_offset = { 0, positions[title_index] },
        })
    end
    self.layout = { title = title, positions = positions, has_icon = has_icon }
    local frame_style = Theme.getButtonFrameStyle(ACTIVE_APPDOCK, self.height, math.floor(self.height * .36))
    local chip_gradient = self.gradient or gradientForFill(self.background)
    local chip_frame = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = 0,
        bordersize = frame_style.bordersize or 0,
        color = frame_style.color,
        radius = frame_style.radius or math.floor(self.height * 0.36),
        background = self.background or PALETTE.surface_variant,
        Layout.FixedStack:new{
            width = self.width,
            height = self.height,
            entries = (function()
                local entries = {}
                for layer_index, layer in ipairs(layers) do
                    table.insert(entries, { widget = layer, x = 0, y = positions[layer_index] or 0 })
                end
                return entries
            end)(),
        },
    }
    if chip_gradient then Gradient.decorate(chip_frame, chip_gradient, chip_frame.radius) end
    self[1] = chip_frame
    self.ges_events = {
        TapDAppAction = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldDAppAction = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
end

function ActionChip:paintTo(bb, x, y)
    for _, event_name in ipairs({ "TapDAppAction", "HoldDAppAction" }) do
        local range = self.ges_events[event_name][1].range
        range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    end
    return InputContainer.paintTo(self, bb, x, y)
end

function ActionChip:onTapDAppAction()
    if self.callback then self.callback() end
    return true
end

function ActionChip:onHoldDAppAction()
    if self.hold_callback then self.hold_callback() end
    return true
end

function RecentDrawer:_recentApps()
    local appdock = self.manager and self.manager.appdock
    if not appdock then return {} end
    local apps = {}
    if type(appdock.getRecentApps) == "function" then
        local ok, recent_apps = pcall(appdock.getRecentApps, appdock, 4)
        if ok and type(recent_apps) == "table" then apps = recent_apps end
    end
    if #apps > 0 or type(appdock.getPinnedApps) ~= "function" then return apps, false end

    local fallback, seen = {}, {}
    for _, app in ipairs(appdock:getPinnedApps()) do
        if #fallback >= 4 then break end
        if type(app) == "table" and type(app.id) == "string"
                and app.id ~= "system:manage" and app.id ~= "system:open_apps"
                and not seen[app.id] then
            fallback[#fallback + 1], seen[app.id] = app, true
        end
    end
    return fallback, true
end

function RecentDrawer:init()
    applyTheme(self.manager.appdock)
    self.dimen = Screen:getSize()
    bindGlobalPageKeys(self)
    self:build()
    self.ges_events = {
        TapOutsideRecentDrawer = { GestureRange:new{ ges = "tap", range = self.dimen } },
        DismissRecentDrawer = { GestureRange:new{ ges = "swipe", direction = "south", range = self.dimen } },
    }
end

function RecentDrawer:onBrightnessUp() return DeviceControls.setBrightness(10) ~= nil end
function RecentDrawer:onBrightnessDown() return DeviceControls.setBrightness(-10) ~= nil end
function RecentDrawer:onKeyRepeat(key) return handleGlobalPageKeyRepeat(self, key) end

function RecentDrawer:build()
    local width, height = self.dimen.w, self.dimen.h
    local outer_margin, inner_margin, gap = scale(12), scale(14), scale(8)
    local sheet_width = width - 2 * outer_margin
    local apps, using_fallback = self:_recentApps()
    local columns = math.max(1, math.min(4, #apps))
    local card_width = math.floor((sheet_width - 2 * inner_margin - (columns - 1) * gap) / columns)
    local card_height = scale(82)
    local header_height = scale(46)
    local footer_height = scale(34)
    self.sheet_height = header_height + card_height + footer_height + 2 * inner_margin + 2 * gap
    self.sheet_y = height - self.sheet_height - outer_margin
    self.sheet_x = outer_margin

    self.sheet_frame = FrameContainer:new{
        width = sheet_width, height = self.sheet_height, padding = 0, bordersize = 0,
        radius = scale(30), background = PALETTE.surface,
        emptySizedWidget(sheet_width, self.sheet_height),
    }
    local sheet = OverlapGroup:new{
        dimen = Geom:new{ w = sheet_width, h = self.sheet_height },
        allow_mirroring = false,
        self.sheet_frame,
    }
    local handle_width = scale(42)
    table.insert(sheet, FrameContainer:new{
        width = handle_width, height = scale(4), padding = 0, bordersize = 0,
        radius = scale(2), background = PALETTE.outline,
        emptySizedWidget(handle_width, scale(4)),
        overlap_offset = { math.floor((sheet_width - handle_width) / 2), scale(8) },
    })
    table.insert(sheet, TextWidget:new{
        text = using_fallback and _("Quick access") or _("Recently used"),
        face = Font:getFace("cfont", Theme.adjustText(self.manager.appdock, scale(20), scale(15))),
        fgcolor = PALETTE.on_surface, bold = true, padding = 0,
        overlap_offset = { inner_margin, scale(17) },
    })
    table.insert(sheet, TextWidget:new{
        text = _("Swipe down to close"),
        face = Font:getFace("smallinfofont", scale(10)),
        fgcolor = PALETTE.on_variant, padding = 0,
        overlap_offset = { sheet_width - inner_margin - scale(104), scale(24) },
    })

    local card_y = header_height + inner_margin
    if #apps == 0 then
        table.insert(sheet, TextWidget:new{
            text = _("Open an app to see it here."),
            face = Font:getFace("smallinfofont", scale(13)), fgcolor = PALETTE.on_variant,
            padding = 0, overlap_offset = { inner_margin, card_y + math.floor(card_height / 3) },
        })
    else
        for index, app in ipairs(apps) do
            local symbol = (app.symbol or app.title or "?"):sub(1, 1):upper()
            table.insert(sheet, ActionChip:new{
                title = app.title or "",
                symbol = symbol,
                logo = app.logo,
                width = card_width,
                height = card_height,
                background = index % 2 == 0 and PALETTE.secondary or PALETTE.primary,
                foreground = index % 2 == 0 and PALETTE.on_secondary or PALETTE.on_primary,
                callback = function() self:launch(app) end,
                overlap_offset = { inner_margin + (index - 1) * (card_width + gap), card_y },
            })
        end
    end
    local footer_width = math.floor((sheet_width - 2 * inner_margin - gap) / 2)
    table.insert(sheet, ActionChip:new{
        title = _("Open apps"), symbol = "□",
        width = footer_width, height = footer_height,
        background = PALETTE.surface_variant, foreground = PALETTE.on_surface,
        callback = function() self:showOpenApps() end,
        overlap_offset = { inner_margin, card_y + card_height + gap },
    })
    table.insert(sheet, ActionChip:new{
        title = _("All apps"),
        glyph = function(size, ink) return GridGlyph:new{ size = size, ink = ink } end,
        width = footer_width, height = footer_height,
        background = PALETTE.surface_variant, foreground = PALETTE.on_surface,
        callback = function() self:showAllApps() end,
        overlap_offset = { inner_margin + footer_width + gap, card_y + card_height + gap },
    })

    self.sheet_layer = sheet
    self.sheet_layer.overlap_offset = { self.sheet_x, height + outer_margin }
    self:clear()
    self[1] = OverlapGroup:new{
        dimen = Geom:new{ w = width, h = height },
        allow_mirroring = false,
        self.sheet_layer,
    }
end

-- Screen band from the top edge of the sheet to the bottom of the screen.
function RecentDrawer:_sheetBand()
    return { x = 0, y = self.sheet_y, w = self.dimen.w, h = self.dimen.h - self.sheet_y }
end

function RecentDrawer:_sheetRect()
    return { x = self.sheet_x, y = self.sheet_y, w = self.sheet_frame.width, h = self.sheet_height }
end

-- Moves the sheet to `target_y` instantly (no animation), then runs `done`.
function RecentDrawer:_moveTo(target_y, done)
    if self.sheet_layer then
        self.sheet_layer.overlap_offset[2] = target_y
        UIManager:setDirty(self, "ui")
    end
    if done then done() end
end

function RecentDrawer:launch(app)
    if self._closing then return end
    self._closing = true
    self:_moveTo(self.dimen.h + scale(12), function()
        UIManager:close(self)
        if self.dismiss then UIManager:close(self.dismiss) end
        UIManager:nextTick(function()
            self.manager.appdock:launchApp(app, self.launch_home)
        end)
    end)
end

function RecentDrawer:showOpenApps()
    if self._closing then return end
    self._closing = true
    self:_moveTo(self.dimen.h + scale(12), function()
        UIManager:close(self)
        if self.dismiss then UIManager:close(self.dismiss) end
        UIManager:nextTick(function()
            self.manager:showRecents(self.launch_home)
        end)
    end)
end

function RecentDrawer:showAllApps()
    if self._closing then return end
    self._closing = true
    self:_moveTo(self.dimen.h + scale(12), function()
        UIManager:close(self)
        UIManager:nextTick(function()
            self.manager:showAllApps(self.source, self.launch_home, self.dismiss)
        end)
    end)
end

function RecentDrawer:onShow()
    self:_moveTo(self.sheet_y)
    return true
end

function RecentDrawer:onTapOutsideRecentDrawer(_, gesture_event)
    local position = gesture_event and gesture_event.pos
    local sheet_x, sheet_y = self.sheet_x or 0, self.sheet_layer and self.sheet_layer.overlap_offset[2] or self.dimen.h
    if position and (position.x < sheet_x or position.x > sheet_x + (self.sheet_frame and self.sheet_frame.width or 0)
            or position.y < sheet_y or position.y > sheet_y + (self.sheet_height or 0)) then
        self:onDismissRecentDrawer()
    end
    return true
end

function RecentDrawer:onDismissRecentDrawer()
    if self._closing then return true end
    self._closing = true
    self:_moveTo(self.dimen.h + scale(12), function() UIManager:close(self) end)
    return true
end

function RecentDrawer:onCloseWidget()
    UIManager:setDirty("all", "ui")
end

function RecentDrawer:onClose()
    return self:onDismissRecentDrawer()
end

-- One app in the drawer: the same large logo as on the home screen.
local DrawerTile = InputContainer:extend{ app = nil, width = 0, height = 0, icon_size = 0, callback = nil }

function DrawerTile:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local app, size = self.app, self.icon_size
    local builtin = { ["system:library"] = "file_manager", ["system:menu"] = "settings",
        ["system:history"] = "analog_clock", ["system:exit"] = "power" }
    local kind = app.logo or builtin[app.id]
    local icon = kind and DAppLogo:new{ kind = kind, size = math.floor(size * .66), ink = PALETTE.on_surface, app_logo = true }
        or TextWidget:new{ text = (app.symbol or app.title or "?"):sub(1, 1):upper(),
            face = Font:getFace("cfont", math.floor(size * .32)), fgcolor = PALETTE.on_surface, bold = true, padding = 0 }
    local label = TextWidget:new{
        text = tostring(app.title or ""), face = Font:getFace("smallinfofont", 13),
        fgcolor = PALETTE.on_surface, max_width = self.width - scale(8), padding = 0,
    }
    local icon_dim = icon:getSize()
    local left = math.floor((self.width - size) / 2)
    self[1] = OverlapGroup:new{
        dimen = self.dimen, allow_mirroring = false,
        FrameContainer:new{
            width = size, height = size, padding = 0, bordersize = math.max(1, scale(1)),
            color = PALETTE.outline, radius = math.floor(size * .3), background = PALETTE.surface_variant,
            emptySizedWidget(size, size), overlap_offset = { left, 0 },
        },
    }
    icon.overlap_offset = { left + math.floor((size - icon_dim.w) / 2), math.floor((size - icon_dim.h) / 2) }
    label.overlap_offset = { math.floor((self.width - label:getSize().w) / 2), size + scale(8) }
    table.insert(self[1], icon)
    table.insert(self[1], label)
    self.ges_events = { TapDrawerTile = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function DrawerTile:paintTo(bb, x, y)
    local range = self.ges_events.TapDrawerTile[1].range
    range.x, range.y, range.w, range.h = x, y, self.width, self.height
    return InputContainer.paintTo(self, bb, x, y)
end

function DrawerTile:onTapDrawerTile()
    if self.callback then self.callback() end
    return true
end

function AllAppsDrawer:_apps()
    local appdock = self.manager and self.manager.appdock
    local list = {}
    if not appdock then return list end
    local getter = type(appdock.getVisibleAppCatalog) == "function" and appdock.getVisibleAppCatalog or appdock.getAppCatalog
    local ok, catalog = pcall(getter, appdock)
    if not ok or type(catalog) ~= "table" then return list end
    local needle = (self.query or ""):lower()
    for id, app in pairs(catalog) do
        if type(app) == "table" and id ~= "system:manage" and id ~= "system:open_apps" then
            local title = tostring(app.title or "")
            if needle == "" or title:lower():find(needle, 1, true) then list[#list + 1] = app end
        end
    end
    table.sort(list, function(a, b)
        local left, right = tostring(a.title or ""):lower(), tostring(b.title or ""):lower()
        if left == right then return tostring(a.id) < tostring(b.id) end
        return left < right
    end)
    return list
end

function AllAppsDrawer:init()
    applyTheme(self.manager.appdock)
    self.dimen = Screen:getSize()
    bindGlobalPageKeys(self)
    self:build()
    self.ges_events = {
        TapOutsideAllApps = { GestureRange:new{ ges = "tap", range = self.dimen } },
        DismissAllApps = { GestureRange:new{ ges = "swipe", direction = "south", range = self.dimen } },
        NextPageAllApps = { GestureRange:new{ ges = "swipe", direction = "west", range = self.dimen } },
        PrevPageAllApps = { GestureRange:new{ ges = "swipe", direction = "east", range = self.dimen } },
    }
end

function AllAppsDrawer:onBrightnessUp() return DeviceControls.setBrightness(10) ~= nil end
function AllAppsDrawer:onBrightnessDown() return DeviceControls.setBrightness(-10) ~= nil end
function AllAppsDrawer:onKeyRepeat(key) return handleGlobalPageKeyRepeat(self, key) end

function AllAppsDrawer:build()
    local width, height = self.dimen.w, self.dimen.h
    local outer_margin, inner_margin, gap = scale(12), scale(16), scale(8)
    local sheet_width = width - 2 * outer_margin
    local sheet_top = scale(30)
    local tabs_ok, Tabs = pcall(requireAppDockModule, "appdock_tabbar")
    local appdock = self.manager.appdock
    local tab_bar = tabs_ok and self.launch_home ~= nil and self.launch_home == appdock._home_screen
        and Tabs.enabled(appdock)
    local sheet_height = height - sheet_top - outer_margin - (tab_bar and Tabs.height() or 0)
    self.sheet_x, self.sheet_y, self.sheet_width, self.sheet_height = outer_margin, sheet_top, sheet_width, sheet_height

    local sheet = OverlapGroup:new{
        dimen = Geom:new{ w = sheet_width, h = sheet_height },
        allow_mirroring = false,
        FrameContainer:new{
            width = sheet_width, height = sheet_height, padding = 0, bordersize = 0,
            radius = scale(30), background = PALETTE.surface,
            emptySizedWidget(sheet_width, sheet_height),
        },
    }
    local handle_width = scale(42)
    table.insert(sheet, FrameContainer:new{
        width = handle_width, height = scale(4), padding = 0, bordersize = 0,
        radius = scale(2), background = PALETTE.outline,
        emptySizedWidget(handle_width, scale(4)),
        overlap_offset = { math.floor((sheet_width - handle_width) / 2), scale(8) },
    })

    local de = appdock.settings.language == "de"
    table.insert(sheet, TextWidget:new{
        text = de and "Alle Apps" or "All apps", face = Font:getFace("cfont", 24),
        fgcolor = PALETTE.on_surface, bold = true, padding = 0,
        overlap_offset = { inner_margin + scale(4), scale(24) },
    })

    -- Search field: a tap opens the AppDock keyboard dialog.
    local search_y, search_height = scale(66), scale(46)
    local clear_width = (self.query ~= "") and scale(44) or 0
    local search_width = sheet_width - 2 * inner_margin - (clear_width > 0 and (clear_width + gap) or 0)
    table.insert(sheet, ActionChip:new{
        title = self.query ~= "" and self.query or (de and "Apps suchen" or "Find apps"),
        symbol = "⌕",
        width = search_width, height = search_height,
        background = PALETTE.surface_variant,
        foreground = self.query ~= "" and PALETTE.on_surface or PALETTE.on_variant,
        callback = function() self:showSearch() end,
        overlap_offset = { inner_margin, search_y },
    })
    if clear_width > 0 then
        table.insert(sheet, ActionChip:new{
            title = "", symbol = "×", width = clear_width, height = search_height,
            background = PALETTE.surface_variant, foreground = PALETTE.on_surface,
            callback = function() self.query, self.page = "", 1; self:rebuildSheet() end,
            overlap_offset = { inner_margin + search_width + gap, search_y },
        })
    end

    -- Grid geometry.
    local footer_height = scale(40)
    local grid_top = search_y + search_height + scale(16)
    local grid_bottom = sheet_height - footer_height - inner_margin - gap
    local grid_width = sheet_width - 2 * inner_margin
    local columns = math.max(3, math.min(5, math.floor(grid_width / scale(112))))
    local cell_width = math.floor(grid_width / columns)
    local icon_size = math.max(scale(48), math.min(scale(82), cell_width - scale(24)))
    local cell_height = icon_size + scale(48)
    local rows = math.max(1, math.floor((grid_bottom - grid_top) / cell_height))
    local per_page = rows * columns

    local apps = self:_apps()
    local pages = math.max(1, math.ceil(#apps / per_page))
    self.page = math.max(1, math.min(pages, self.page or 1))
    self.pages = pages
    self.app_count = #apps

    if #apps == 0 then
        table.insert(sheet, TextWidget:new{
            text = _("No apps found."),
            face = Font:getFace("smallinfofont", scale(14)), fgcolor = PALETTE.on_variant,
            padding = 0, overlap_offset = { inner_margin, grid_top + scale(10) },
        })
    end
    local first = (self.page - 1) * per_page
    for slot = 1, per_page do
        local app = apps[first + slot]
        if not app then break end
        local column, row = (slot - 1) % columns, math.floor((slot - 1) / columns)
        local cell_x = inner_margin + column * cell_width
        local cell_y = grid_top + row * cell_height
        table.insert(sheet, DrawerTile:new{
            app = app, width = cell_width, height = cell_height, icon_size = icon_size,
            callback = function() self:launch(app) end,
            overlap_offset = { cell_x, cell_y },
        })
    end

    -- Footer: previous / page indicator / next.
    if pages > 1 then
    local footer_y = sheet_height - footer_height - inner_margin
    local nav_width = scale(84)
    table.insert(sheet, ActionChip:new{
        title = "", symbol = "‹", width = nav_width, height = footer_height,
        background = self.page > 1 and PALETTE.primary or PALETTE.surface_variant,
        foreground = self.page > 1 and PALETTE.on_primary or PALETTE.on_variant,
        callback = function() self:goToPage(self.page - 1) end,
        overlap_offset = { inner_margin, footer_y },
    })
    local page_text = TextWidget:new{
        text = string.format("%d / %d", self.page, pages),
        face = Font:getFace("smallinfofont", scale(12)), fgcolor = PALETTE.on_variant, padding = 0,
    }
    local page_size = page_text:getSize()
    page_text.overlap_offset = {
        math.floor((sheet_width - page_size.w) / 2), footer_y + math.floor((footer_height - page_size.h) / 2),
    }
    table.insert(sheet, page_text)
    table.insert(sheet, ActionChip:new{
        title = "", symbol = "›", width = nav_width, height = footer_height,
        background = self.page < pages and PALETTE.primary or PALETTE.surface_variant,
        foreground = self.page < pages and PALETTE.on_primary or PALETTE.on_variant,
        callback = function() self:goToPage(self.page + 1) end,
        overlap_offset = { sheet_width - inner_margin - nav_width, footer_y },
    })
    end

    sheet.overlap_offset = { self.sheet_x, self.sheet_y }
    self.sheet_layer = sheet
    self:clear()
    self[1] = OverlapGroup:new{
        dimen = Geom:new{ w = width, h = height },
        allow_mirroring = false,
        Gradient.background(width, height, function()
            return FrameContainer:new{
                width = width, height = height, padding = 0, bordersize = 0,
                background = PALETTE.background, emptySizedWidget(width, height),
            }
        end),
        sheet,
    }
    if tab_bar then
        local bar = Tabs.widget(appdock, "apps", width, self)
        bar.overlap_offset = { 0, height - Tabs.height() }
        table.insert(self[1], bar)
    end
end

function AllAppsDrawer:rebuildSheet()
    self:build()
    UIManager:setDirty(self, "ui")
end

function AllAppsDrawer:goToPage(page)
    if page < 1 or page > (self.pages or 1) or page == self.page then return true end
    self.page = page
    self:rebuildSheet()
    return true
end

function AllAppsDrawer:showSearch()
    local dialog
    dialog = InputDialog:new{
        title = _("Find apps"),
        input = self.query or "",
        input_hint = _("App name"),
        buttons = {
            {
                { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
                { text = _("Search"), is_enter_default = true, callback = function()
                    local value = tostring(dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                    UIManager:close(dialog)
                    self.query, self.page = value, 1
                    self:rebuildSheet()
                end },
            },
        },
    }
    AppDockKeyboard.attach(dialog)
    UIManager:show(dialog)
    if dialog.onShowKeyboard then dialog:onShowKeyboard() end
end

function AllAppsDrawer:launch(app)
    if self._closing then return end
    self._closing = true
    UIManager:close(self)
    if self.dismiss then UIManager:close(self.dismiss) end
    UIManager:nextTick(function()
        self.manager.appdock:launchApp(app, self.launch_home)
    end)
end

function AllAppsDrawer:onTapOutsideAllApps(_args, gesture_event)
    local position = gesture_event and gesture_event.pos
    if position and (position.y < self.sheet_y or position.x < self.sheet_x
            or position.x > self.sheet_x + self.sheet_width) then
        UIManager:close(self)
    end
    return true
end

function AllAppsDrawer:onDismissAllApps()
    UIManager:close(self)
    return true
end

function AllAppsDrawer:onNextPageAllApps() return self:goToPage(self.page + 1) or true end
function AllAppsDrawer:onPrevPageAllApps() return self:goToPage(self.page - 1) or true end

function AllAppsDrawer:onCloseWidget()
    UIManager:setDirty("all", "ui")
end

function AllAppsDrawer:onClose()
    UIManager:close(self)
    return true
end

function SplitDivider:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self[1] = FrameContainer:new{
        width = self.width, height = self.height, padding = 0, bordersize = 0,
        background = PALETTE.outline,
        emptySizedWidget(self.width, self.height),
    }
end

function SplitDivider:paintTo(bb, x, y)
    return InputContainer.paintTo(self, bb, x, y)
end

local function settingsCardFrame(width, height, radius)
    radius = radius or scale(26)
    local style = Theme.getButtonFrameStyle(ACTIVE_APPDOCK, math.min(height, scale(48)), radius)
    return FrameContainer:new{
        width = width, height = height, padding = 0,
        bordersize = style.bordersize or 0, color = style.color,
        radius = style.radius or radius, background = SP.surface,
        emptySizedWidget(width, height),
    }
end

function SettingsSearchBar:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local pad = scale(14)
    local icon_size = math.max(scale(18), math.floor(self.height * .50))
    local label_size = Theme.adjustText(ACTIVE_APPDOCK, math.max(scale(11), math.floor(self.height * .36)), scale(9))
    local is_placeholder = self.text == nil or self.text == _("Search settings")
    local text_x = pad + icon_size + scale(10)
    local max_w = self.width - text_x - pad
    local label = Theme.fitLabel(self.text or _("Search settings"), max_w, label_size, 0)
    local icon = DAppLogo:new{ kind = "search", size = icon_size, ink = SP.on_surface }
    local text = TextWidget:new{
        text = label, face = Font:getFace("cfont", label_size),
        fgcolor = is_placeholder and SP.placeholder or SP.on_surface,
        bold = true, max_width = max_w, padding = 0,
    }
    self.settings_search = true
    -- Android search pill: borderless, filled with the tonal container colour.
    self[1] = FrameContainer:new{
        width = self.width, height = self.height, padding = 0, bordersize = 0,
        radius = scale(14), background = SP.surface_variant,
        Layout.FixedStack:new{
            width = self.width, height = self.height,
            entries = {
                { widget = icon, x = pad, y = math.floor((self.height - icon_size) / 2) },
                { widget = text, x = text_x, y = math.max(0, math.floor((self.height - text:getSize().h) / 2)) },
            },
        },
    }
    self.ges_events = { TapSettingsSearch = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function SettingsSearchBar:paintTo(bb, x, y)
    local range = self.ges_events.TapSettingsSearch[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function SettingsSearchBar:onTapSettingsSearch()
    if self.callback then self.callback() end
    return true
end

function SettingsAppearancePreview:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local padding, cell_gap = scale(12), scale(14)
    local cell_width = math.max(scale(56), math.floor((self.width - padding * 2 - cell_gap) / 2))
    local caption_size = math.max(scale(9), math.min(scale(12), math.floor(self.height * .11)))
    local caption_h = caption_size + scale(8)
    local mini_height = math.max(scale(36), self.height - padding * 2 - caption_h)
    local function modeCell(label, dark, selected)
        local background = dark and SP.on_surface or SP.background
        local foreground = dark and SP.background or SP.on_surface
        local line_color = dark and SP.surface_variant or SP.secondary
        local border = selected and math.max(2, scale(2)) or math.max(1, scale(1))
        local inner_w, inner_h = cell_width - border * 2, mini_height - border * 2
        local clock = TextWidget:new{ text = "10:12", face = Font:getFace("cfont", math.max(scale(12), math.floor(inner_h * .27))), fgcolor = foreground, padding = 0 }
        local pill_w, pill_h = math.max(scale(14), math.floor(inner_w * .22)), math.max(2, scale(4))
        local line_w, line_h = math.max(scale(16), inner_w - scale(24)), math.max(3, scale(7))
        local function bar(w, h, color)
            return FrameContainer:new{ width = w, height = h, padding = 0, bordersize = 0, radius = math.floor(h / 2), background = color, emptySizedWidget(w, h) }
        end
        local mini = FrameContainer:new{
            width = cell_width, height = mini_height, padding = 0, bordersize = border,
            color = selected and SP.primary or (SP.outline or SP.surface_variant),
            radius = math.max(scale(9), math.floor(mini_height * .14)), background = background,
            Layout.FixedStack:new{
                width = inner_w, height = inner_h,
                entries = {
                    { widget = clock, x = math.floor((inner_w - clock:getSize().w) / 2), y = math.floor(inner_h * .10) },
                    { widget = bar(pill_w, pill_h, line_color), x = math.floor((inner_w - pill_w) / 2), y = math.floor(inner_h * .10) + clock:getSize().h + scale(2) },
                    { widget = bar(line_w, line_h, line_color), x = math.floor((inner_w - line_w) / 2), y = math.floor(inner_h * .60) },
                    { widget = bar(line_w, line_h, line_color), x = math.floor((inner_w - line_w) / 2), y = math.floor(inner_h * .60) + line_h + scale(5) },
                },
            },
        }
        local caption = TextWidget:new{ text = label, face = Font:getFace("smallinfofont", caption_size), fgcolor = selected and SP.primary or SP.on_surface, bold = selected, padding = 0 }
        return Layout.FixedStack:new{
            width = cell_width, height = mini_height + caption_h,
            entries = {
                { widget = mini, x = 0, y = 0 },
                { widget = caption, x = math.floor((cell_width - caption:getSize().w) / 2), y = mini_height + scale(5) },
            },
        }
    end
    local card = settingsCardFrame(self.width, self.height, scale(26))
    self.settings_appearance_preview = true
    self[1] = Layout.FixedStack:new{
        width = self.width, height = self.height,
        entries = {
            { widget = card, x = 0, y = 0 },
            { widget = modeCell(_("Light"), false, not self.night_mode), x = padding, y = padding },
            { widget = modeCell(_("Dark"), true, self.night_mode), x = padding + cell_width + cell_gap, y = padding },
        },
    }
    self.ges_events = { TapSettingsAppearance = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function SettingsAppearancePreview:paintTo(bb, x, y)
    local range = self.ges_events.TapSettingsAppearance[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function SettingsAppearancePreview:onTapSettingsAppearance()
    if self.callback then self.callback() end
    return true
end

function SettingsCategory:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local icon_size = math.max(scale(28), math.min(scale(40), math.floor(self.height * .62)))
    local title_size = Theme.adjustText(ACTIVE_APPDOCK, math.max(scale(11), math.min(scale(16), math.floor(self.height * .30))), scale(9))
    local sub_size = Theme.adjustText(ACTIVE_APPDOCK, math.max(scale(10), math.min(scale(13), math.floor(self.height * .24))), scale(8))
    local text_x = scale(16) + icon_size + scale(16)
    local value_w = 0
    local value
    if type(self.value) == "string" and self.value ~= "" then
        value = TextWidget:new{ text = self.value, face = Font:getFace("smallinfofont", sub_size), fgcolor = SP.on_variant, bold = true, padding = 0 }
        value_w = value:getSize().w + scale(12)
    end
    local available = math.max(scale(20), self.width - text_x - scale(16) - value_w)
    -- Android shows only the title and an optional value in the category list.
    local title = TextWidget:new{ text = Theme.fitLabel(self.title or "", available, title_size, 0), face = Font:getFace("cfont", title_size), fgcolor = SP.on_surface, bold = true, max_width = available, padding = 0 }
    local title_y = math.floor((self.height - title:getSize().h) / 2)
    local icon_color = SETTINGS_ICON_COLORS[self.category_id or ""] or SETTINGS_ICON_COLORS.other
    local icon = FrameContainer:new{
        width = icon_size, height = icon_size, padding = 0, bordersize = 0,
        radius = math.floor(icon_size / 2), background = icon_color,
        CenterContainer:new{ dimen = Geom:new{ w = icon_size, h = icon_size }, DAppLogo:new{ kind = self.logo or "settings", size = math.floor(icon_size * .58), ink = SP.on_primary } },
    }
    local entries = {}
    if self.selected then
        -- Selected entry: full-width tonal capsule, like the Android sidebar.
        entries[#entries + 1] = { widget = FrameContainer:new{ width = self.width, height = self.height, padding = 0, bordersize = 0, radius = math.floor(self.height / 2), background = SP.surface_variant, emptySizedWidget(self.width, self.height) }, x = 0, y = 0 }
    end
    entries[#entries + 1] = { widget = icon, x = scale(16), y = math.floor((self.height - icon_size) / 2) }
    entries[#entries + 1] = { widget = title, x = text_x, y = title_y }
    if value then entries[#entries + 1] = { widget = value, x = self.width - scale(18) - value:getSize().w, y = math.floor((self.height - value:getSize().h) / 2) } end
    self.layout = { android_category = true, title_y = title_y, selected = self.selected }
    self[1] = Layout.FixedStack:new{ width = self.width, height = self.height, entries = entries }
    self.ges_events = { TapSettingsCategory = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function SettingsCategory:paintTo(bb, x, y)
    local range = self.ges_events.TapSettingsCategory[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function SettingsCategory:onTapSettingsCategory()
    if self.callback then self.callback() end
    return true
end

function SettingsRow:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local indicator = self.indicator
    local is_toggle = self.toggle == true and self.show_state ~= false and not indicator
    local pad = scale(20)
    local track_w, track_h = scale(52), scale(30)
    local mark_size = scale(26)
    local trailing_width = is_toggle and (track_w + scale(18)) or (indicator and (mark_size + scale(26)) or scale(8))
    local text_x = pad
    local title_size = Theme.adjustText(ACTIVE_APPDOCK, math.max(scale(11), math.min(scale(16), math.floor(self.height * .30))), scale(9))
    local detail_size = Theme.adjustText(ACTIVE_APPDOCK, math.max(scale(9), math.min(scale(13), math.floor(self.height * .22))), scale(7))
    local available = math.max(scale(18), self.width - text_x - trailing_width - scale(8))
    local value
    if not is_toggle and not indicator and type(self.value) == "string" and self.value ~= "" then
        value = TextWidget:new{ text = Theme.fitLabel(self.value, math.floor(available * .4), detail_size, 0), face = Font:getFace("smallinfofont", detail_size), fgcolor = SP.on_variant, bold = true, max_width = math.floor(available * .4), padding = 0 }
    end
    local text_width = math.max(scale(18), available - (value and (value:getSize().w + scale(10)) or 0))
    local title = TextWidget:new{ text = Theme.fitLabel(self.title or "", text_width, title_size, 0), face = Font:getFace("cfont", title_size), fgcolor = SP.on_surface, bold = true, max_width = text_width, padding = 0 }
    local detail_text = Theme.fitLabel(self.subtitle or "", text_width, detail_size, 0)
    local detail = detail_text ~= "" and TextWidget:new{ text = detail_text, face = Font:getFace("smallinfofont", detail_size), fgcolor = SP.on_variant, max_width = text_width, padding = 0 } or nil
    local text_total = title:getSize().h + (detail and detail:getSize().h + scale(2) or 0)
    local text_y = math.max(scale(3), math.floor((self.height - text_total) / 2))
    local entries = {
        { widget = title, x = text_x, y = text_y },
    }
    if detail then table.insert(entries, { widget = detail, x = text_x, y = text_y + title:getSize().h + scale(2) }) end
    if is_toggle then
        -- Material 3 switch: accent track + large white thumb when on, outlined
        -- track + small outline-coloured thumb when off.
        local on = self.enabled == true
        local track_x = self.width - track_w - scale(20)
        local border = on and 0 or math.max(2, scale(2))
        local track = FrameContainer:new{ width = track_w, height = track_h, padding = 0, bordersize = border, color = SP.outline, radius = math.floor(track_h / 2), background = on and SP.primary or SP.background, emptySizedWidget(track_w - border * 2, track_h - border * 2) }
        local thumb_size = on and (track_h - scale(6)) or scale(14)
        local thumb = FrameContainer:new{ width = thumb_size, height = thumb_size, padding = 0, bordersize = 0, radius = math.floor(thumb_size / 2), background = on and SP.on_primary or SP.outline, emptySizedWidget(thumb_size, thumb_size) }
        local thumb_x = on and (track_x + track_w - thumb_size - scale(3)) or (track_x + scale(8))
        table.insert(entries, { widget = track, x = track_x, y = math.floor((self.height - track_h) / 2) })
        table.insert(entries, { widget = thumb, x = thumb_x, y = math.floor((self.height - thumb_size) / 2) })
        self._switch = { on = on, track_x = track_x, track_y = math.floor((self.height - track_h) / 2), track_w = track_w, track_h = track_h }
    elseif indicator then
        local checked = self.checked == true
        local ring = math.max(2, scale(2))
        local mark_x = self.width - mark_size - scale(20)
        local mark_y = math.floor((self.height - mark_size) / 2)
        if indicator == "radio" then
            local outer = FrameContainer:new{ width = mark_size, height = mark_size, padding = 0, bordersize = ring,
                color = checked and SP.primary or SP.outline, radius = math.floor(mark_size / 2), background = SP.background,
                emptySizedWidget(mark_size - ring * 2, mark_size - ring * 2) }
            table.insert(entries, { widget = outer, x = mark_x, y = mark_y })
            if checked then
                local dot = math.floor(mark_size * .5)
                table.insert(entries, { widget = FrameContainer:new{ width = dot, height = dot, padding = 0, bordersize = 0,
                    radius = math.floor(dot / 2), background = SP.primary, emptySizedWidget(dot, dot) },
                    x = mark_x + math.floor((mark_size - dot) / 2), y = mark_y + math.floor((mark_size - dot) / 2) })
            end
        else
            local box = FrameContainer:new{ width = mark_size, height = mark_size, padding = 0, bordersize = checked and 0 or ring,
                color = SP.outline, radius = scale(6), background = checked and SP.primary or SP.background,
                emptySizedWidget(mark_size - (checked and 0 or ring * 2), mark_size - (checked and 0 or ring * 2)) }
            table.insert(entries, { widget = box, x = mark_x, y = mark_y })
            if checked then
                local tick = TextWidget:new{ text = "✓", face = Font:getFace("cfont", math.floor(mark_size * .8)),
                    fgcolor = SP.on_primary, bold = true, padding = 0 }
                local tick_size = tick:getSize()
                table.insert(entries, { widget = tick, x = mark_x + math.floor((mark_size - tick_size.w) / 2),
                    y = mark_y + math.floor((mark_size - tick_size.h) / 2) })
            end
        end
    elseif value then
        table.insert(entries, { widget = value, x = self.width - scale(20) - value:getSize().w, y = math.floor((self.height - value:getSize().h) / 2) })
    end
    self.layout = { android_row = true, title = title.text, detail = detail_text, is_toggle = is_toggle, group_position = self.group_position }
    if self.in_card then
        -- Group card background is drawn once behind all rows of the group.
        self[1] = Layout.FixedStack:new{ width = self.width, height = self.height, entries = entries }
    else
        local radius = math.max(scale(16), math.floor(self.height * .30))
        local frame_style = Theme.getButtonFrameStyle(ACTIVE_APPDOCK, self.height, radius)
        self[1] = FrameContainer:new{
            width = self.width, height = self.height, padding = 0,
            bordersize = frame_style.bordersize or 0, color = frame_style.color,
            radius = frame_style.radius or radius, background = SP.surface,
            Layout.FixedStack:new{ width = self.width, height = self.height, entries = entries },
        }
    end
    self.ges_events = { TapDAppSetting = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function SettingsRow:paintTo(bb, x, y)
    local range = self.ges_events.TapDAppSetting[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    self._abs_x, self._abs_y = x, y
    return InputContainer.paintTo(self, bb, x, y)
end

-- Switch animation: the thumb slides (and grows/shrinks) between its two
-- positions in a few frames. Frames are drawn straight into the screen
-- buffer inside the track only and refreshed with a tiny "fast" refresh, so
-- nothing else on the page is repainted. The real callback (which flips the
-- setting and rebuilds the page) runs when the thumb has arrived.
local SWITCH_FRAMES = { 0.2, 0.45, 0.72, 1 }
function SettingsRow:_animateSwitch(done)
    local sw = self._switch
    local settings = ACTIVE_APPDOCK and ACTIVE_APPDOCK.settings
    if not sw or not self._abs_x or not Screen.bb or self._sw_busy
        or (type(settings) == "table" and (settings.animations == false or settings.power_saving == true)) then
        return false
    end
    local ok_anim, AnimModule = pcall(require, "appdock_anim")
    if ok_anim and type(AnimModule) == "table" and AnimModule._busy then return false end
    local on_from, on_to = sw.on, not sw.on
    local tx, ty = self._abs_x + sw.track_x, self._abs_y + sw.track_y
    local tw, th = sw.track_w, sw.track_h
    local big, small = th - scale(6), scale(14)
    local function thumbRect(on)
        if on then return tx + tw - big - scale(3), big end
        return tx + scale(8), small
    end
    local fx, fsize = thumbRect(on_from)
    local ex, esize = thumbRect(on_to)
    local region = Geom:new{ x = tx - 1, y = ty - 1, w = tw + 2, h = th + 2 }
    local function drawFrame(t)
        local e = 1 - (1 - t) ^ 3
        local on = (t >= 0.5) and on_to or on_from
        local border = on and 0 or math.max(2, scale(2))
        local track = FrameContainer:new{ width = tw, height = th, padding = 0, bordersize = border, color = SP.outline,
            radius = math.floor(th / 2), background = on and SP.primary or SP.background, emptySizedWidget(tw - border * 2, th - border * 2) }
        track:paintTo(Screen.bb, tx, ty)
        local size = math.floor(fsize + (esize - fsize) * e + .5)
        -- keep the thumb centred on its travel line
        local cx_from, cx_to = fx + fsize / 2, ex + esize / 2
        local cx = cx_from + (cx_to - cx_from) * e
        local x = math.floor(cx - size / 2 + .5)
        local thumb = FrameContainer:new{ width = size, height = size, padding = 0, bordersize = 0, radius = math.floor(size / 2),
            background = on and SP.on_primary or SP.outline, emptySizedWidget(size, size) }
        thumb:paintTo(Screen.bb, x, ty + math.floor((th - size) / 2))
    end
    self._sw_busy = true
    local index = 0
    local function step()
        index = index + 1
        local good = pcall(function()
            drawFrame(SWITCH_FRAMES[index])
            UIManager:setDirty(nil, "fast", region)
            if UIManager.forceRePaint then UIManager:forceRePaint() end
        end)
        if not good or index >= #SWITCH_FRAMES then
            self._sw_busy = false
            if done then done() end
        else
            UIManager:scheduleIn(0.022, step)
        end
    end
    step()
    return true
end

function SettingsRow:onTapDAppSetting()
    if not self.callback then return true end
    if self._sw_busy then return true end
    if self._switch and self:_animateSwitch(function()
        if self.callback then self.callback() end
        -- If the callback did not rebuild the page, show the real state again.
        UIManager:scheduleIn(0.05, function()
            pcall(UIManager.setDirty, UIManager, "all", "ui", Geom:new{ x = self._abs_x or 0, y = self._abs_y or 0, w = self.dimen.w, h = self.dimen.h })
        end)
    end) then
        return true
    end
    self.callback()
    return true
end

function SettingsBackButton:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local label = TextWidget:new{
        text = "‹", face = Font:getFace("cfont", Theme.adjustText(ACTIVE_APPDOCK, scale(34), scale(22))),
        fgcolor = SP.title, bold = true, padding = 0,
    }
    local size = label:getSize()
    self[1] = Layout.FixedStack:new{ width = self.width, height = self.height, entries = {
        { widget = label, x = math.floor((self.width - size.w) / 2), y = math.floor((self.height - size.h) / 2) },
    } }
    self.ges_events = { TapSettingsBack = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function SettingsBackButton:paintTo(bb, x, y)
    local range = self.ges_events.TapSettingsBack[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function SettingsBackButton:onTapSettingsBack()
    if self.callback then self.callback() end
    return true
end

function ClockFace:paintTo(bb, x, y)
    local size = math.min(self.dimen.w, self.dimen.h)
    local cx, cy = x + math.floor(size / 2), y + math.floor(size / 2)
    local radius = math.floor(size * 0.42)
    local marker_size = math.max(1, scale(2))
    local hour = tonumber(os.date("%H")) or 0
    local minute = tonumber(os.date("%M")) or 0

    for index = 0, 11 do
        local angle = math.pi * 2 * index / 12
        local marker_radius = radius * 0.88
        local mx = math.floor(cx + math.sin(angle) * marker_radius - marker_size / 2)
        local my = math.floor(cy - math.cos(angle) * marker_radius - marker_size / 2)
        local size_for_marker = index % 3 == 0 and marker_size * 2 or marker_size
        bb:paintRect(mx, my, size_for_marker, size_for_marker, PALETTE.outline)
    end

    local hour_angle = math.pi * 2 * ((hour % 12) + minute / 60) / 12
    local minute_angle = math.pi * 2 * minute / 60
    paintLine(bb, cx, cy,
        cx + math.sin(hour_angle) * radius * 0.50,
        cy - math.cos(hour_angle) * radius * 0.50,
        math.max(2, scale(3)), PALETTE.on_surface)
    paintLine(bb, cx, cy,
        cx + math.sin(minute_angle) * radius * 0.76,
        cy - math.cos(minute_angle) * radius * 0.76,
        math.max(1, scale(2)), PALETTE.on_primary)
    bb:paintRect(cx - scale(3), cy - scale(3), scale(6), scale(6), PALETTE.on_surface)
end

local function isReservedDAppId(id)
    return type(id) == "string" and id:lower() == "dguard"
end

function DAppManager:new(appdock)
    applyTheme(appdock)
    if AppDockKeyboard and AppDockKeyboard.setLanguage and appdock and appdock.getKeyboardLanguage then
        AppDockKeyboard.setLanguage(appdock:getKeyboardLanguage())
    end
    -- DApp modules are loaded on first use instead of at startup.
    local lazy_modules = {
        browser = function() return require("appdock_browser"):new() end,
        file_browser = function() return require("appdock_filemanager"):new() end,
        app_store = function() return require("appdock_appstore"):new() end,
        dockai = function() return require("appdock_dockai"):new(appdock) end,
        youtube = function() return require("appdock_youtube"):new(appdock) end,
        youtube_shorts = function() return require("appdock_youtube_shorts"):new(appdock) end,
        youtube_music = function() return require("appdock_ytmusic"):new(appdock) end,
        draw = function() return require("appdock_draw"):new() end,
        reddit = function() return require("appdock_reddit"):new() end,
        gallery = function() return require("appdock_gallery"):new() end,
        inkui_manager = function() return require("appdock_inkuimanager"):new() end,
        music_player = function() return require("appdock_music"):new() end,
        doom = function() return require("appdock_doom") end,
        blender = function() return require("appdock_blender") end,
        dguard = function()
            return require("appdock_dguard"):new(appdock, {
                scale = scale, palette = PALETTE, Geom = Geom, Font = Font,
                WidgetContainer = WidgetContainer, FrameContainer = FrameContainer,
                OverlapGroup = OverlapGroup, TextWidget = TextWidget,
                ScrollHtmlWidget = ScrollHtmlWidget, ActionChip = ActionChip,
                UIManager = UIManager, _ = _,
                emptySizedWidget = emptySizedWidget,
            })
        end,
        help = function()
            return require("appdock_help"):new({
            scale = scale, palette = PALETTE, Geom = Geom, Font = Font,
            WidgetContainer = WidgetContainer, FrameContainer = FrameContainer,
            OverlapGroup = OverlapGroup, TextWidget = TextWidget,
            ScrollHtmlWidget = ScrollHtmlWidget, ActionChip = ActionChip,
            InputDialog = InputDialog, UIManager = UIManager, _ = _,
            emptySizedWidget = emptySizedWidget,
        })
        end,
    }
    local manager = setmetatable({
        appdock = appdock,
        open_order = {},
        instances = {},
        active_id = nil,
        active_host = nil,
        definitions = {},
        plugin_definitions = {},
        widget_definitions = {},
        widget_instances = {},
        generated_widget_instances = {},
        background_jobs = {},
        background_job_tick = nil,
    }, {
        __index = function(t, key)
            local value = DAppManager[key]
            if value ~= nil then return value end
            local factory = lazy_modules[key]
            if factory then
                value = factory()
                rawset(t, key, value)
                return value
            end
            return nil
        end,
    })
    manager:_registerBuiltins()
    manager:_loadStoredDApps()
    return manager
end

function DAppManager:_registerBuiltins()
    self.definitions.analog_clock = {
        id = "analog_clock",
        title = _("Analog Clock"),
        subtitle = _("A calm, minute-updating clock"),
        symbol = "C",
        logo = "analog_clock",
        workspace_restore = true,
        buildPane = function(instance, context)
            -- Uhr/Wecker/Timer-Modul; bei Fehler Fallback auf die einfache Uhr.
            local ok, Clock = pcall(require, "appdock_clock")
            if ok and Clock and Clock.buildPane then
                local built, pane = pcall(Clock.buildPane, self, instance, context, { palette = PALETTE })
                if built and pane then return pane end
                logger.warn("AppDock: clock pane failed: " .. tostring(pane))
            end
            return self:_buildClockPane(instance, context)
        end,
    }
    self.definitions.help = {
        id = "help",
        title = _("Help"),
        subtitle = _("Learn AppDock on your device"),
        symbol = "?",
        logo = "help",
        workspace_restore = true,
        buildPane = function(instance, context)
            return self:_buildHelpPane(instance, context)
        end,
    }
    self.definitions.web_browser = {
        id = "web_browser",
        title = _("Web Browser"),
        subtitle = _("DuckDuckGo HTML and readable web pages"),
        symbol = "W",
        logo = "web_browser",
        buildPane = function(instance, context)
            return self.browser:buildPane(instance, context)
        end,
        onClose = function(instance)
            if self.browser.cleanup then self.browser:cleanup(instance) end
        end,
    }
    self.definitions.app_store = {
        id = "app_store",
        title = _("AppStore"),
        subtitle = _("Discover trusted AppDock DApps"),
        requires_tbs_account = true,
        symbol = "A",
        logo = "app_store",
        buildPane = function(instance, context)
            return self.app_store:buildPane(instance, context)
        end,
    }
    self.definitions.file_manager = {
        id = "file_manager",
        title = _("File Manager"),
        subtitle = _("Browse your KOReader library"),
        symbol = "F",
        logo = "file_manager",
        buildPane = function(instance, context)
            return self.file_browser:buildPane(instance, context)
        end,
    }
    self.definitions.youtube = {
        id = "youtube",
        title = _("YouTube"),
        subtitle = _("Search, convert and watch E-Ink video"),
        requires_tbs_account = true,
        symbol = "Y",
        logo = "youtube",
        buildPane = function(instance, context)
            return self.youtube:buildPane(instance, context)
        end,
        onClose = function()
            local yt = rawget(self, "youtube"); if yt and yt.player then yt.player:stop() end
        end,
    }
    self.definitions.dockai = {
        id = "dockai",
        title = _("DockAI"),
        subtitle = _("AI chat with daily and weekly limits"),
        symbol = "AI",
        logo = "dockai",
        buildPane = function(instance, context)
            return self.dockai:buildPane(instance, context)
        end,
    }
    self.definitions.youtube_shorts = {
        id = "youtube_shorts",
        title = _("YouTube Shorts"),
        subtitle = _("Short-only recommendations with likes and preloading"),
        requires_tbs_account = true,
        symbol = "S",
        logo = "youtube_shorts",
        buildPane = function(instance, context)
            return self.youtube_shorts:buildPane(instance, context)
        end,
        onClose = function(instance)
            if self.youtube_shorts and self.youtube_shorts.onDAppClose then
                self.youtube_shorts:onDAppClose(instance)
            elseif self.youtube_shorts and self.youtube_shorts.player then
                self.youtube_shorts.player:stop()
            end
        end,
    }
    self.definitions.youtube_music = {
        id = "youtube_music",
        title = _("YouTube Music"),
        subtitle = _("Audio-only downloads with full-color cover art"),
        requires_tbs_account = true,
        symbol = "M",
        logo = "youtube_music",
        buildPane = function(instance, context)
            return self.youtube_music:buildPane(instance, context)
        end,
        onClose = function(instance)
            if self.youtube_music and self.youtube_music.onDAppClose then
                self.youtube_music:onDAppClose(instance)
            end
        end,
    }
    self.definitions.reddit = {
        id = "reddit",
        title = "Lemmy",
        subtitle = _("Read communities, posts and comments"),
        symbol = "R",
        logo = "rss",
        buildPane = function(instance, context)
            return self.reddit:buildPane(instance, context)
        end,
        onClose = function(instance)
            if self.reddit.cleanup then self.reddit:cleanup(instance) end
        end,
    }
    self.definitions.music_player = {
        id = "music_player",
        title = _("Music"),
        subtitle = _("Your music with covers, albums and playlists"),
        symbol = "M",
        logo = "music",
        buildPane = function(instance, context)
            return self.music_player:buildPane(instance, context)
        end,
        onBack = function(instance)
            return self.music_player:onBack(instance) == true
        end,
        onClose = function(instance)
            local player = rawget(self, "music_player")
            if player and player.onClose then player:onClose(instance) end
        end,
    }
    self.definitions.gallery = {
        id = "gallery",
        title = _("Gallery"),
        subtitle = _("Photos in albums with slideshow and favorites"),
        symbol = "G",
        logo = "gallery",
        buildPane = function(instance, context)
            return self.gallery:buildPane(instance, context)
        end,
        onBack = function(instance)
            return self.gallery:onBack(instance) == true
        end,
        onClose = function(instance)
            local gallery = rawget(self, "gallery")
            if gallery and gallery.onClose then gallery:onClose(instance) end
        end,
    }
    self.definitions.inkui_manager = {
        id = "inkui_manager",
        title = _("InkUI Manager"),
        subtitle = _("Themes, shapes, wallpaper, logo sets, glow and animations"),
        symbol = "I",
        logo = "inkui",
        buildPane = function(instance, context)
            return self.inkui_manager:buildPane(instance, context)
        end,
        onBack = function(instance)
            return self.inkui_manager:onBack(instance) == true
        end,
        onClose = function(instance)
            local mgr = rawget(self, "inkui_manager")
            if mgr and mgr.onClose then mgr:onClose(instance) end
        end,
    }
    self.definitions.draw = {
        id = "draw",
        title = _("Draw"),
        subtitle = _("Fast layered sketching with optional primary-color dithering"),
        symbol = "D",
        logo = "draw",
        file_extensions = { "adraw" },
        file_handler_title = _("Open drawing in Draw"),
        openFile = function(instance, path)
            return self.draw:loadPath(path)
        end,
        buildPane = function(instance, context)
            return self.draw:buildPane(instance, context)
        end,
    }
    self.definitions.doom = {
        id = "doom",
        title = _("Doom"),
        subtitle = _("Classic FPS for Kobo"),
        symbol = "D",
        logo = "minecraft",
        buildPane = function(instance, context)
            return self.doom:buildPane(instance, context)
        end,
        onClose = function()
            if self.doom and self.doom.close then self.doom.close() end
        end,
    }
    self.definitions.blender = {
        id = "blender",
        title = _("Blender"),
        subtitle = _("3D editor: objects, lights, animation, render"),
        symbol = "B",
        logo = "blender",
        buildPane = function(instance, context)
            return self.blender.buildPane(self.blender, instance, context)
        end,
        onClose = function()
            if self.blender and self.blender.close then self.blender.close() end
        end,
    }
    -- DGuard: system component (scanner and install gate). It is registered here,
    -- never through the Store, and cannot be uninstalled or replaced.
    self.definitions.dguard = {
        id = "dguard",
        title = _("DGuard"),
        subtitle = _("Protection: scans apps, files and system"),
        symbol = "G",
        logo = "dguard",
        system_component = true,
        buildPane = function(instance, context)
            return self.dguard:buildPane(instance, context)
        end,
    }
    self.definitions.shortcuts = {
        id = "shortcuts",
        title = _("Shortcuts"),
        subtitle = _("Automate AppDock with blocks"),
        symbol = "▶",
        logo = "tasks",
        buildPane = function(instance, context)
            return require("appdock_shortcuts").buildPane(self.appdock, instance, context)
        end,
        onBack = function(instance)
            return require("appdock_shortcuts").onBack(instance)
        end,
    }
    self.definitions.settings = {
        id = "settings",
        title = _("Settings"),
        subtitle = _("Configure AppDock"),
        symbol = "S",
        logo = "settings",
        workspace_restore = true,
        buildPane = function(instance, context)
            return self:_buildSettingsPane(instance, context)
        end,
        -- Back leaves an open settings sub page first (to its parent page).
        onBack = function(instance)
            -- InkUI: query -> sub page -> category -> "more" -> home, each with its transition.
            local ok_module, InkSettings = pcall(requireAppDockModule, "appdock_inksettings")
            if ok_module and type(InkSettings) == "table" and type(InkSettings.goBack) == "function" then
                local ok_back, handled = pcall(InkSettings.goBack, self, instance)
                if ok_back then return handled end
            end
            if instance and instance.settings_sub then
                instance.settings_sub = instance.settings_sub.parent
                return true
            end
            return false
        end,
    }
end

function DAppManager:_loadStoredDApps()
    local installed = self.appdock.settings.store and self.appdock.settings.store.installed or {}
    for id, item in pairs(installed) do
        if type(id) == "string" and isReservedDAppId(id) then
            -- A Store entry must never replace a system component (DGuard).
            logger.warn("AppDock: ignoring stored app with reserved id " .. id)
        elseif item and item.file then
            if item.kind == "widget" then
                self:loadStoreWidget(item.file, item.source_path, true, id)
            else
                self:loadStoreDApp(item.file, item.source_path, true, id)
            end
        end
    end
end

function DAppManager:inspectStoreWidget(file, expected_id)
    local ok, definition = pcall(dofile, file)
    if not ok then return nil, definition end
    if type(definition) ~= "table" or type(definition.id) ~= "string" or type(definition.title) ~= "string" or type(definition.buildWidget) ~= "function" then
        return nil, _("A store widget must return id, title, and buildWidget.")
    end
    if definition.id:match("[^%w_%-]") or (expected_id and definition.id ~= expected_id) then
        return nil, _("The widget id is invalid.")
    end
    if isReservedDAppId(definition.id) then
        return nil, _("This id is reserved for a system component.")
    end
    return definition
end

function DAppManager:inspectStoreDApp(file, expected_id)
    local ok, definition = pcall(dofile, file)
    if not ok then return nil, definition end
    if type(definition) ~= "table" or type(definition.id) ~= "string" or type(definition.title) ~= "string" or type(definition.buildPane) ~= "function" then
        return nil, _("A store DApp must return id, title, and buildPane.")
    end
    if definition.id:match("[^%w_%-]") or (expected_id and definition.id ~= expected_id) then
        return nil, _("The DApp id is invalid.")
    end
    if isReservedDAppId(definition.id) then
        return nil, _("This id is reserved for a system component.")
    end
    return definition
end

function DAppManager:loadStoreDApp(file, source_path, restoring, expected_id, allow_replace, stored_file)
    local definition, inspect_err = self:inspectStoreDApp(file, expected_id)
    if not definition then return false, inspect_err end
    local installed = self.appdock.settings.store and self.appdock.settings.store.installed or {}
    local existing_record = installed[definition.id]
    if self.definitions[definition.id] and not restoring and not (allow_replace and existing_record) then
        return false, _("A DApp with this id already exists.")
    end
    local registered = {
        id = definition.id,
        title = definition.title,
        subtitle = definition.subtitle or _("Installed from AppStore"),
        symbol = definition.symbol or "D",
        logo = definition.logo or "app_store",
        version = type(definition.version) == "string" and definition.version or nil,
        buildPane = definition.buildPane,
        openFile = type(definition.openFile) == "function" and definition.openFile or nil,
        file_extensions = normalizedExtensions(definition.file_extensions),
        file_handler_title = type(definition.file_handler_title) == "string" and Theme.ellipsize(definition.file_handler_title, 48) or nil,
        -- DockUpdate predates the account property in its published DApp
        -- contract; keep the id fallback until all catalog copies carry it.
        requires_tbs_account = definition.requires_tbs_account == true or definition.id == "dock_update",
        workspace_restore = definition.workspace_restore == true,
        serializeState = type(definition.serializeState) == "function" and definition.serializeState or nil,
        restoreState = type(definition.restoreState) == "function" and definition.restoreState or nil,
        backgroundTick = type(definition.backgroundTick) == "function" and definition.backgroundTick or nil,
        onAutostart = type(definition.onAutostart) == "function" and definition.onAutostart or nil,
        -- Optional: onBack(instance) -> true when the DApp handled "Back" itself
        -- (e.g. closed a sub page); otherwise AppDock closes the DApp.
        onBack = type(definition.onBack) == "function" and definition.onBack or nil,
    }
    self.definitions[definition.id] = registered
    if self.instances[definition.id] then
        self.instances[definition.id].definition = registered
        self.instances[definition.id].pane = nil
    end
    if not restoring then
        self.appdock.settings.store = self.appdock.settings.store or { installed = {} }
        self.appdock.settings.store.installed = self.appdock.settings.store.installed or {}
        self.appdock.settings.store.installed[definition.id] = {
            kind = "dapp",
            file = stored_file or file,
            source_path = source_path,
            version = registered.version,
        }
        self.appdock:_saveSettings()
    end
    return true, definition.id
end

function DAppManager:getFileHandlers(path)
    local extension = type(path) == "string" and path:lower():match("%.([a-z0-9]+)$") or nil
    if not extension then return {} end
    local handlers = {}
    for id, definition in pairs(self.definitions) do
        if definition.openFile then
            local extensions = definition.file_extensions
            if #extensions == 0 then extensions = LEGACY_FILE_HANDLERS[id] or {} end
            for extension_index, supported_extension in ipairs(extensions) do
                if supported_extension == extension then
                    handlers[#handlers + 1] = {
                        id = id,
                        title = definition.file_handler_title or (_("Open in ") .. definition.title),
                        app_title = definition.title,
                        logo = definition.logo,
                    }
                    break
                end
            end
        end
    end
    table.sort(handlers, function(left, right) return left.title:lower() < right.title:lower() end)
    return handlers
end

function DAppManager:showFileHandlerChoices(path, handlers)
    if type(path) ~= "string" or type(handlers) ~= "table" or #handlers == 0 then return false end
    if #handlers == 1 then return self:openDAppFile(handlers[1].id, path) end
    local dialog
    local buttons = {}
    for handler_index, handler in ipairs(handlers) do
        buttons[#buttons + 1] = {
            { text = handler.title, callback = function()
                UIManager:close(dialog)
                self:openDAppFile(handler.id, path)
            end },
        }
    end
    dialog = ButtonDialog:new{ title = _("Open with"), buttons = buttons, rows_per_page = { 5, 6, 7 } }
    UIManager:show(dialog)
    return true
end

function DAppManager:loadStoreWidget(file, source_path, restoring, expected_id, allow_replace, stored_file)
    local definition, inspect_err = self:inspectStoreWidget(file, expected_id)
    if not definition then return false, inspect_err end
    local installed = self.appdock.settings.store and self.appdock.settings.store.installed or {}
    local existing_record = installed[definition.id]
    if self.widget_definitions[definition.id] and not restoring and not (allow_replace and existing_record) then
        return false, _("A store widget with this id already exists.")
    end
    if self.definitions[definition.id] then
        return false, _("A DApp already uses this widget id.")
    end
    local registered = {
        id = definition.id,
        title = definition.title,
        subtitle = definition.subtitle or _("Installed from AppStore"),
        symbol = definition.symbol or "W",
        logo = definition.logo or "app_store",
        version = type(definition.version) == "string" and definition.version or nil,
        buildWidget = definition.buildWidget,
    }
    self.widget_definitions[definition.id] = registered
    self.widget_instances[definition.id] = self.widget_instances[definition.id] or { id = definition.id, definition = registered }
    self.widget_instances[definition.id].definition = registered
    if not restoring then
        self.appdock.settings.store = self.appdock.settings.store or { installed = {} }
        self.appdock.settings.store.installed = self.appdock.settings.store.installed or {}
        self.appdock.settings.store.installed[definition.id] = {
            kind = "widget",
            file = stored_file or file,
            source_path = source_path,
            version = registered.version,
        }
        self.appdock:_saveSettings()
    end
    return true, definition.id
end

function DAppManager:getStoreWidgetBySource(source_path)
    local installed = self.appdock.settings.store and self.appdock.settings.store.installed or {}
    for id, record in pairs(installed) do
        if record and record.kind == "widget" and record.source_path == source_path and self.widget_definitions[id] then
            return self.widget_definitions[id], record
        end
    end
    return nil, nil
end

function DAppManager:getStoreWidgets()
    local widgets = {}
    for id, definition in pairs(self.widget_definitions) do
        table.insert(widgets, {
            id = "widget:" .. id,
            widget_id = id,
            title = definition.title,
            subtitle = definition.subtitle,
            symbol = definition.symbol,
            logo = definition.logo,
            definition = definition,
            instance = self.widget_instances[id],
            kind = "widget",
        })
    end
    local generated = self.appdock.settings.widget_generator and self.appdock.settings.widget_generator.items or {}
    for id, item in pairs(generated) do
        local definition = self:_generatedWidgetDefinition(id, item)
        local instance = self.generated_widget_instances[id] or { id = id, definition = definition }
        instance.definition = definition
        self.generated_widget_instances[id] = instance
        table.insert(widgets, {
            id = "widget:" .. id,
            widget_id = id,
            title = definition.title,
            subtitle = definition.subtitle,
            symbol = definition.symbol,
            logo = definition.logo,
            definition = definition,
            instance = instance,
            kind = "generated_widget",
        })
    end
    table.sort(widgets, function(left, right) return left.title:lower() < right.title:lower() end)
    return widgets
end

function DAppManager:_generatedWidgetDefinition(id, item)
    local manager = self
    return {
        id = id,
        title = item.title,
        subtitle = _("Created with WidgetGenerator"),
        symbol = "W",
        logo = "settings",
        buildWidget = function(instance, context)
            return manager:_buildGeneratedWidget(instance, context, item)
        end,
    }
end

function DAppManager:_buildGeneratedWidget(instance, context, item)
    applyTheme(self.appdock)
    local width, height = context.dimen.w, context.dimen.h
    local margin = math.max(6, math.floor(math.min(width, height) * 0.07))
    local lines = {}
    local battery_text = nil
    if item.text and item.text ~= "" then lines[#lines + 1] = item.text end
    if item.show_time then lines[#lines + 1] = os.date("%H:%M") end
    if item.show_date then lines[#lines + 1] = os.date("%d.%m.%Y") end
    if item.show_battery then
        local ok, capacity = pcall(function()
            local powerd = Device:getPowerDevice()
            return powerd and powerd.getCapacity and powerd:getCapacity() or nil
        end)
        if ok and type(capacity) == "number" then battery_text = string.format(_("Battery %d%%"), math.floor(capacity + 0.5)) end
    end
    if #lines == 0 and not battery_text then lines[1] = _("Configure this widget in WidgetGenerator.") end
    local content = {
        FrameContainer:new{ width = width, height = height, padding = 0, bordersize = 0, radius = math.max(4, math.floor(height * 0.12)), background = PALETTE.surface_variant or PALETTE.surface, emptySizedWidget(width, height) },
        TextWidget:new{ text = item.title, face = Font:getFace("smallinfofont", math.max(10, scale(12))), bold = true, fgcolor = PALETTE.on_surface, max_width = width - 2 * margin, overlap_offset = { margin, margin } },
    }
    local y = margin + math.max(16, scale(18))
    for line_index, line in ipairs(lines) do
        content[#content + 1] = TextWidget:new{ text = line, face = Font:getFace("smallinfofont", math.max(9, scale(10))), fgcolor = PALETTE.on_variant, max_width = width - 2 * margin, overlap_offset = { margin, y } }
        y = y + math.max(13, scale(15))
    end
    if battery_text then
        local battery_size = math.max(scale(16), math.min(scale(24), math.floor(height * .18)))
        content[#content + 1] = OverlapGroup:new{
            dimen = Geom:new{ w = width - 2 * margin, h = battery_size },
            allow_mirroring = false,
            DAppLogo:new{ kind = "battery", size = battery_size, ink = PALETTE.on_variant },
            TextWidget:new{ text = battery_text, face = Font:getFace("smallinfofont", math.max(9, scale(10))), fgcolor = PALETTE.on_variant, max_width = width - 2 * margin - battery_size - scale(6), overlap_offset = { battery_size + scale(6), math.floor((battery_size - math.max(9, scale(10))) / 2) } },
        }
    end
    return OverlapGroup:new{ dimen = Geom:new{ w = width, h = height }, allow_mirroring = false, unpack(content) }
end

function DAppManager:getGeneratedWidgets()
    local items, results = self.appdock.settings.widget_generator.items, {}
    for id, item in pairs(items) do
        results[#results + 1] = { id = id, title = item.title, text = item.text, show_time = item.show_time, show_date = item.show_date, show_battery = item.show_battery }
    end
    table.sort(results, function(left, right) return left.title:lower() < right.title:lower() end)
    return results
end

function DAppManager:_normalizedGeneratedWidget(spec)
    spec = type(spec) == "table" and spec or {}
    local title = type(spec.title) == "string" and spec.title:sub(1, 36):match("^%s*(.-)%s*$") or ""
    if title == "" then title = _("Custom widget") end
    return {
        title = title,
        text = type(spec.text) == "string" and spec.text:sub(1, 180) or "",
        show_time = spec.show_time == true,
        show_date = spec.show_date == true,
        show_battery = spec.show_battery == true,
    }
end

function DAppManager:createGeneratedWidget(spec)
    local config = self.appdock.settings.widget_generator
    local count = 0
    for _id in pairs(config.items) do count = count + 1 end
    if count >= 20 then return nil, _("You can create up to 20 custom widgets.") end
    config.next_id = (tonumber(config.next_id) or 0) + 1
    local id = "generated_widget_" .. config.next_id
    config.items[id] = self:_normalizedGeneratedWidget(spec)
    self.appdock.settings.widgets.store[id] = true
    self.appdock:_saveSettings()
    return id, config.items[id]
end

function DAppManager:updateGeneratedWidget(id, spec)
    local items = self.appdock.settings.widget_generator.items
    if not items[id] then return false, _("This custom widget no longer exists.") end
    items[id] = self:_normalizedGeneratedWidget(spec)
    self.generated_widget_instances[id] = nil
    self.appdock:_saveSettings()
    return true, items[id]
end

function DAppManager:removeGeneratedWidget(id)
    local items = self.appdock.settings.widget_generator.items
    if not items[id] then return false, _("This custom widget no longer exists.") end
    items[id] = nil
    self.generated_widget_instances[id] = nil
    self.appdock.settings.widgets.store[id] = nil
    local order = self.appdock.settings.widgets.store_order or {}
    for index = #order, 1, -1 do if order[index] == id then table.remove(order, index) end end
    self.appdock:_saveSettings()
    return true
end

function DAppManager:uninstallStoreWidget(id)
    if isReservedDAppId(id) then return false, _("DGuard is a system component and cannot be uninstalled.") end
    local installed = self.appdock.settings.store and self.appdock.settings.store.installed or {}
    local record = installed[id]
    if not record or record.kind ~= "widget" or not record.file then return false, _("This store widget is not installed.") end
    local removed, remove_err = os.remove(record.file)
    if not removed and lfs.attributes(record.file) then return false, remove_err or _("The widget file could not be removed.") end
    self.widget_definitions[id] = nil
    self.widget_instances[id] = nil
    installed[id] = nil
    self.appdock.settings.widgets.store[id] = nil
    self.appdock:_saveSettings()
    return true
end

function DAppManager:getStoreDAppBySource(source_path)
    local installed = self.appdock.settings.store and self.appdock.settings.store.installed or {}
    for id, record in pairs(installed) do
        if record and record.source_path == source_path and self.definitions[id] then
            return self.definitions[id], record
        end
    end
    return nil, nil
end

function DAppManager:uninstallStoreDApp(id)
    if isReservedDAppId(id) then return false, _("DGuard is a system component and cannot be uninstalled.") end
    local installed = self.appdock.settings.store and self.appdock.settings.store.installed or {}
    local record = installed[id]
    if not record or not record.file then return false, _("This DApp is not installed from the AppStore.") end
    local removed, remove_err = os.remove(record.file)
    if not removed and lfs.attributes(record.file) then return false, remove_err or _("The DApp file could not be removed.") end
    if self.active_host then
        for _, active_id in ipairs(self.active_host.dapp_ids or {}) do
            if active_id == id then
                if self.active_host.is_window and self.active_host.window_states then
                    self.active_host:removeWindow(id)
                else
                    UIManager:close(self.active_host)
                end
                break
            end
        end
    end
    self:closeDApp(id)
    self.definitions[id] = nil
    self.instances[id] = nil
    installed[id] = nil
    self.appdock:_saveSettings()
    return true
end

function DAppManager:getCatalogApps()
    local apps = {}
    for _, definition in pairs(self.definitions) do
        table.insert(apps, {
            id = "dapp:" .. definition.id,
            dapp_id = definition.id,
            title = definition.title,
            subtitle = definition.subtitle,
            symbol = definition.symbol,
            logo = definition.logo,
            kind = "dapp",
        })
    end
    -- Lower-case each title once instead of twice per comparison.
    for _, app in ipairs(apps) do app._sort_key = tostring(app.title or ""):lower() end
    table.sort(apps, function(left, right) return left._sort_key < right._sort_key end)
    return apps
end

function DAppManager:_instanceFor(id)
    local instance = self.instances[id]
    if instance then return instance end
    local definition = self.definitions[id] or self.plugin_definitions[id]
    if not definition then return nil end
    instance = {
        id = id,
        definition = definition,
        last_active = nil,
        visible = false,
        pane = nil,
    }
    self.instances[id] = instance
    return instance
end

function DAppManager:_touchOpen(id)
    for index, open_id in ipairs(self.open_order) do
        if open_id == id then table.remove(self.open_order, index); break end
    end
    table.insert(self.open_order, 1, id)
end

function DAppManager:getOpenApps()
    local apps = {}
    for index, id in ipairs(self.open_order) do
        local instance = self.instances[id]
        if instance then
            local is_plugin_host = instance.definition.host_kind == "plugin"
            table.insert(apps, {
                id = id,
                title = instance.definition.title,
                subtitle = is_plugin_host and _("Plugin host · Beta") or (instance.in_window and _("Floating window · Beta") or (instance.in_split and _("In split screen") or (instance.visible and _("Active") or _("Open")))),
                symbol = instance.definition.symbol,
                logo = instance.definition.logo,
                last_active = instance.last_active,
                can_split = instance.definition.can_split ~= false,
                is_plugin_host = is_plugin_host,
            })
        end
    end
    return apps
end

function DAppManager:captureWorkspace()
    local workspace = self.appdock.settings.workspace or {}
    if workspace.restore_enabled ~= true then return false end
    local records = {}
    for open_index, id in ipairs(self.open_order) do
        local instance = self.instances[id]
        local definition = instance and instance.definition or nil
        if definition and definition.workspace_restore == true and definition.host_kind ~= "plugin" and #records < 4 then
            local state
            if definition.serializeState then
                local ok, serialized = pcall(definition.serializeState, instance)
                if ok then state = sanitizeSessionState(serialized) end
            end
            records[#records + 1] = { id = id, state = state }
        end
    end
    workspace.session = { version = 1, active_id = self.active_id, apps = records, saved_at = os.time() }
    self.appdock.settings.workspace = workspace
    self.appdock:_saveSettings()
    return true
end

function DAppManager:restoreWorkspace()
    local workspace = self.appdock.settings.workspace or {}
    local session = workspace.restore_enabled == true and workspace.session or nil
    if self._workspace_restored or type(session) ~= "table" or session.version ~= 1 then return false end
    self._workspace_restored = true
    local allowed, active_id = {}, type(session.active_id) == "string" and session.active_id or nil
    for record_index, record in ipairs(type(session.apps) == "table" and session.apps or {}) do
        if #allowed >= 4 then break end
        local id = type(record) == "table" and record.id or nil
        local definition = type(id) == "string" and self.definitions[id] or nil
        if definition and definition.workspace_restore == true and definition.host_kind ~= "plugin" then
            local instance = self:_instanceFor(id)
            instance.workspace_state = sanitizeSessionState(record.state)
            self:_touchOpen(id)
            allowed[#allowed + 1] = id
        end
    end
    if active_id and self.instances[active_id] then
        self:activate(active_id)
        return true
    end
    if allowed[1] then
        self:activate(allowed[1])
        return true
    end
    return false
end

local function notificationAppId(instance)
    if type(instance) ~= "table" then return nil end
    local plugin_app = instance.definition and instance.definition.plugin_app
    if type(plugin_app) == "table" and type(plugin_app.plugin_name) == "string" and plugin_app.plugin_name ~= "" then
        return "plugin:" .. plugin_app.plugin_name
    end
    local id = instance.dapp_id or instance.id
    if type(id) ~= "string" or id == "" then return nil end
    if id:match("^dapp:") or id:match("^plugin:") then return id end
    return "dapp:" .. id
end

function DAppManager:_pluginHostContext(instance, context)
    return {
        appdock = self.appdock,
        manager = self,
        instance = instance,
        plugin = instance.definition.plugin_app,
        notify = function(payload)
            payload = type(payload) == "table" and payload or {}
            payload.source = payload.source or instance.definition.title
            payload.app_id = notificationAppId(instance)
            return self.appdock:notify(payload)
        end,
        requestRefresh = context.requestRefresh,
        requestRebuild = context.requestRebuild,
        ui = {
            showMessage = function(title, message)
                instance.plugin_overlay = { kind = "message", title = title, message = message }
                context.requestRebuild("ui")
            end,
        },
    }
end

local function pluginDialogActions(widget)
    local actions = {}
    for _, row in ipairs(type(widget) == "table" and widget.buttons or {}) do
        for _, button in ipairs(type(row) == "table" and row or {}) do
            if type(button) == "table" then
                local label = button.text
                if type(button.text_func) == "function" then
                    local text_ok, generated = pcall(button.text_func)
                    label = text_ok and generated or label
                end
                if type(label) == "string" and label ~= "" then
                    actions[#actions + 1] = {
                        text = label,
                        callback = type(button.callback) == "function" and button.callback or nil,
                        enabled = button.enabled ~= false,
                        primary = button.is_enter_default == true,
                    }
                end
            end
        end
    end
    return actions
end

function DAppManager:_setPluginOverlay(instance, context, overlay)
    instance.plugin_overlay = overlay
    context.requestRebuild("ui")
end

function DAppManager:_dismissPluginOverlay(instance, context, widget)
    if widget and instance.plugin_captured_widgets then instance.plugin_captured_widgets[widget] = nil end
    instance.plugin_overlay = nil
    context.requestRebuild("ui")
end

function DAppManager:_capturePluginWidget(instance, context, widget)
    if type(widget) ~= "table" then return false end
    local title = type(widget.title) == "string" and widget.title or instance.definition.title
    local actions = pluginDialogActions(widget)
    local kind
    if type(widget.getInputText) == "function" or (type(widget.input) == "string" and #actions > 0) then
        kind = "input"
    elseif #actions > 0 then
        kind = "actions"
    elseif type(widget.text) == "string" then
        kind = "message"
    else
        return false
    end
    instance.plugin_captured_widgets = instance.plugin_captured_widgets or {}
    instance.plugin_captured_widgets[widget] = true
    if kind == "input" and type(widget.onShowKeyboard) == "function" then
        widget.appdock_bridge_original_on_show_keyboard = widget.onShowKeyboard
        widget.onShowKeyboard = function() return true end
    end
    instance.plugin_overlay = {
        kind = kind,
        title = title,
        message = type(widget.text) == "string" and widget.text or (type(widget.description) == "string" and widget.description or ""),
        input_hint = type(widget.input_hint) == "string" and widget.input_hint or "",
        widget = widget,
        actions = actions,
        page = 1,
    }
    return true
end

function DAppManager:_runPluginWidgetBridge(instance, context, callback, ...)
    local session = instance.plugin_session
    if session then
        -- The plugin runs inside its session: UIManager calls made by the plugin (now or later,
        -- e.g. from timers) are routed by appdock_pluginhost. Dialogs are captured through
        -- session.capture, full-screen widgets are embedded in the window.
        local ok, accepted, reason = session:call(callback, ...)
        if instance.plugin_overlay and context and context.requestRebuild then context.requestRebuild("ui") end
        return ok, accepted, reason
    end
    local original_show, original_close = UIManager.show, UIManager.close
    local captured = false
    UIManager.show = function(ui_manager, widget)
        if self:_capturePluginWidget(instance, context, widget) then
            captured = true
            return true
        end
        return original_show(ui_manager, widget)
    end
    UIManager.close = function(ui_manager, widget)
        if instance.plugin_captured_widgets and instance.plugin_captured_widgets[widget] then
            instance.plugin_captured_widgets[widget] = nil
            if instance.plugin_overlay and instance.plugin_overlay.widget == widget then instance.plugin_overlay = nil end
            captured = true
            return true
        end
        return original_close(ui_manager, widget)
    end
    local ok, accepted, reason = pcall(callback, ...)
    UIManager.show, UIManager.close = original_show, original_close
    if captured then context.requestRebuild("ui") end
    return ok, accepted, reason
end

function DAppManager:_showPluginInputEditor(instance, context, overlay)
    local widget = overlay and overlay.widget
    if not widget then return end
    local input = type(widget.getInputText) == "function" and widget:getInputText() or widget.input or ""
    local dialog
    dialog = InputDialog:new{
        title = _("AppDock input") .. " · " .. (overlay.title or instance.definition.title),
        input = type(input) == "string" and input or "",
        input_hint = overlay.input_hint or "",
        buttons = {
            {
                { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
                { text = _("Save"), is_enter_default = true, callback = function()
                    local value = dialog:getInputText()
                    if type(widget.setInputText) == "function" then
                        pcall(widget.setInputText, widget, value)
                    else
                        widget.input = value
                    end
                    UIManager:close(dialog)
                    context.requestRebuild("ui")
                end },
            },
        },
    }
    AppDockKeyboard.attach(dialog)
    UIManager:show(dialog)
    if dialog.onShowKeyboard then dialog:onShowKeyboard() end
end

function DAppManager:_invokePluginOverlayAction(instance, context, action)
    local overlay = instance.plugin_overlay
    if not overlay or type(action) ~= "table" or action.enabled == false then return false end
    if action.kind == "edit" then
        self:_showPluginInputEditor(instance, context, overlay)
        return true
    end
    local widget = overlay.widget
    instance.plugin_overlay = nil
    if type(action.callback) ~= "function" then
        self:_dismissPluginOverlay(instance, context, widget)
        return true
    end
    local ok, accepted, reason = self:_runPluginWidgetBridge(instance, context, action.callback)
    if not ok or accepted == false then
        local detail = type(reason) == "string" and reason or (ok and _("The plugin dialog action was not accepted.") or tostring(accepted))
        self.appdock:notify({ title = _("Plugin dialog action failed"), message = detail:sub(1, 240), source = instance.definition.title, app_id = notificationAppId(instance), priority = "high" })
        return false
    end
    if not instance.plugin_overlay then context.requestRebuild("ui") end
    return true
end

function DAppManager:_buildPluginHostOverlay(instance, context)
    local overlay = instance.plugin_overlay
    if type(overlay) ~= "table" then return nil end
    local width, height = context.dimen.w, context.dimen.h
    local margin, gap = scale(14), scale(8)
    local card_width = width - 2 * margin
    local title = overlay.title or instance.definition.title
    local actions = overlay.actions or {}
    local elements = {
        FrameContainer:new{ width = width, height = height, padding = 0, bordersize = 0, background = PALETTE.surface, emptySizedWidget(width, height) },
        TextWidget:new{ text = title, face = Font:getFace("cfont", scale(19)), fgcolor = PALETTE.on_surface, bold = true, max_width = card_width, overlap_offset = { margin, margin } },
    }
    local y = margin + scale(31)
    if overlay.kind == "input" then
        local value = type(overlay.widget) == "table" and (type(overlay.widget.getInputText) == "function" and overlay.widget:getInputText() or overlay.widget.input) or ""
        elements[#elements + 1] = TextWidget:new{ text = type(value) == "string" and value ~= "" and value or (overlay.input_hint ~= "" and overlay.input_hint or _("No text entered")), face = Font:getFace("smallinfofont", scale(12)), fgcolor = PALETTE.on_variant, max_width = card_width, overlap_offset = { margin, y } }
        y = y + scale(30)
        elements[#elements + 1] = SettingsRow:new{ title = _("Edit text"), subtitle = _("Open AppDock text input"), enabled = true, show_state = false, width = card_width, height = scale(48), callback = function() self:_invokePluginOverlayAction(instance, context, { kind = "edit", enabled = true }) end, overlap_offset = { margin, y } }
        y = y + scale(56)
    elseif type(overlay.message) == "string" and overlay.message ~= "" then
        elements[#elements + 1] = TextWidget:new{ text = overlay.message, face = Font:getFace("smallinfofont", scale(12)), fgcolor = PALETTE.on_variant, max_width = card_width, overlap_offset = { margin, y } }
        y = y + scale(46)
    end
    if #actions == 0 then
        actions = { { text = _("Close"), enabled = true } }
    end
    local per_page = 4
    local total_pages = math.max(1, math.ceil(#actions / per_page))
    overlay.page = math.max(1, math.min(overlay.page or 1, total_pages))
    local first = (overlay.page - 1) * per_page + 1
    for action_index = first, math.min(#actions, first + per_page - 1) do
        local action = actions[action_index]
        elements[#elements + 1] = SettingsRow:new{
            title = action.text or _("Plugin action"), subtitle = action.enabled == false and _("Unavailable") or _("Plugin action in AppDock"), enabled = action.primary == true, show_state = false,
            width = card_width, height = scale(48), callback = function() self:_invokePluginOverlayAction(instance, context, action) end,
            overlap_offset = { margin, y },
        }
        y = y + scale(56)
    end
    if total_pages > 1 then
        local half = math.floor((card_width - gap) / 2)
        elements[#elements + 1] = ActionChip:new{ title = _("‹ Previous"), width = half, height = scale(38), callback = function() overlay.page = math.max(1, overlay.page - 1); context.requestRebuild("ui") end, overlap_offset = { margin, height - margin - scale(38) } }
        elements[#elements + 1] = ActionChip:new{ title = _("Next ›"), width = half, height = scale(38), callback = function() overlay.page = math.min(total_pages, overlay.page + 1); context.requestRebuild("ui") end, overlap_offset = { margin + half + gap, height - margin - scale(38) } }
    elseif overlay.kind ~= "input" then
        elements[#elements + 1] = ActionChip:new{ title = _("Dismiss"), width = card_width, height = scale(38), callback = function() self:_dismissPluginOverlay(instance, context, overlay.widget) end, overlap_offset = { margin, height - margin - scale(38) } }
    end
    return OverlapGroup:new{ dimen = context.dimen, allow_mirroring = false, unpack(elements) }
end

function DAppManager:_newPluginMenuAdapter(instance, context, title, items, dialog)
    local manager = self
    local adapter = {
        item_table = items or {},
        page = 1,
        _dialog = dialog,
    }
    function adapter:updateItems()
        if self._dialog then UIManager:close(self._dialog) end
        manager:_showPluginHostMenu(instance, context, self.item_table, title)
    end
    return adapter
end

function DAppManager:_invokePluginHostItem(instance, context, item, menu_adapter)
    if type(item) ~= "table" then return false end
    local enabled = item.enabled ~= false
    if enabled and type(item.enabled_func) == "function" then
        local enabled_ok, enabled_result = pcall(item.enabled_func)
        enabled = enabled_ok and enabled_result == true
    end
    if not enabled then
        self.appdock:notify({
            title = _("Plugin action unavailable"),
            message = _("This plugin action is currently unavailable."),
            source = instance.definition.title,
            app_id = notificationAppId(instance),
            priority = "high",
        })
        return false
    end
    if type(item.callback) == "function" then
        local adapter = menu_adapter or self:_newPluginMenuAdapter(instance, context, instance.definition.title, {}, nil)
        local ok, accepted, reason = self:_runPluginWidgetBridge(instance, context, item.callback, adapter)
        if not ok or accepted == false then
            local detail = type(reason) == "string" and reason or (ok and _("The plugin action was not accepted.") or tostring(accepted))
            self.appdock:notify({
                title = _("Plugin action could not start"),
                message = detail:sub(1, 240),
                source = instance.definition.title,
                app_id = notificationAppId(instance),
                priority = "high",
            })
            return false
        end
        return true
    end
    local children = item.sub_item_table
    if type(children) ~= "table" and type(item.sub_item_table_func) == "function" then
        local generated_ok, generated = pcall(item.sub_item_table_func)
        children = generated_ok and generated or nil
    end
    if type(children) == "table" then
        self:_showPluginHostMenu(instance, context, children, item.text or instance.definition.title)
        return true
    end
    self.appdock:notify({
        title = _("Plugin menu entry unavailable"),
        message = _("This plugin menu entry is not launchable in the AppDock beta host."),
        source = instance.definition.title,
        app_id = notificationAppId(instance),
        priority = "high",
    })
    return false
end

function DAppManager:_showPluginHostMenu(instance, context, items, title)
    local actions = {}
    for item_index, item in ipairs(items or {}) do
        if type(item) == "table" then
            local label = item.text
            if type(item.text_func) == "function" then
                local text_ok, generated = pcall(item.text_func)
                label = text_ok and generated or label
            end
            if type(label) == "string" and label ~= "" then
                local selected_item = item
                actions[#actions + 1] = {
                    text = label,
                    enabled = item.enabled ~= false,
                    callback = function()
                        local adapter = self:_newPluginMenuAdapter(instance, context, title, items, nil)
                        return self:_invokePluginHostItem(instance, context, selected_item, adapter)
                    end,
                }
            end
        end
    end
    if #actions == 0 then
        self.appdock:notify({
            title = _("Plugin menu unavailable"),
            message = _("This plugin menu has no launchable entries."),
            source = instance.definition.title,
            app_id = notificationAppId(instance),
            priority = "high",
        })
        return
    end
    self:_setPluginOverlay(instance, context, { kind = "actions", title = title, actions = actions, page = 1 })
end

-- One PluginHost session per opened plugin window (false = unavailable, use the plain bridge).
function DAppManager:_pluginSession(instance)
    if instance.plugin_session ~= nil then return instance.plugin_session or nil end
    local plugin_app = instance.definition.plugin_app or {}
    local loaded, PluginHost = pcall(require, "appdock_pluginhost")
    if not loaded or type(plugin_app.path) ~= "string" or plugin_app.path == "" then
        instance.plugin_session = false
        return nil
    end
    local session
    session = PluginHost.newSession{
        dir = plugin_app.path,
        visible = function()
            local host = self.active_host
            if not host or host._closed then return false end
            for _, id in ipairs(host.dapp_ids or { host.dapp_id }) do
                if id == instance.id then return true end
            end
            return false
        end,
        capture = function(widget) return self:_capturePluginWidget(instance, nil, widget) end,
        release = function(widget)
            if instance.plugin_captured_widgets and instance.plugin_captured_widgets[widget] then
                instance.plugin_captured_widgets[widget] = nil
                if instance.plugin_overlay and instance.plugin_overlay.widget == widget then instance.plugin_overlay = nil end
                session:notifyChange()
                return true
            end
            return false
        end,
    }
    instance.plugin_session = session
    return session
end

function DAppManager:_buildPluginHostPane(instance, context)
    local session = self:_pluginSession(instance)
    if not session then return self:_buildPluginHostPaneInner(instance, context) end
    local beta = self.appdock.settings.beta or {}
    session:bindPane(context, beta.plugin_theme_colors ~= false)
    session.building = true
    local ok, pane = pcall(self._buildPluginHostPaneInner, self, instance, context)
    session.building = false
    if not ok then error(pane, 0) end
    local viewport = session:newViewport(pane, { w = context.dimen.w, h = context.dimen.h })
    viewport.plugin_host_layout = pane.plugin_host_layout
    viewport.onDeactivate = function() if type(pane.onDeactivate) == "function" then return pane:onDeactivate() end end
    return viewport
end

local GUARD_WORDS = { clean = "OK", info = "OK", notice = "notices", suspicious = "warning", dangerous = "threat" }

function DAppManager:_buildPluginHostPaneInner(instance, context)
    local width, height = context.dimen.w, context.dimen.h
    local plugin_app = instance.definition.plugin_app or {}
    local actions = plugin_app.actions or {}
    if type(plugin_app.buildAppDockPane) == "function" then
        local plugin_context = self:_pluginHostContext(instance, context)
        plugin_context.dimen = context.dimen
        plugin_context.ui_scale = context.ui_scale
        plugin_context.scale = context.scale
        plugin_context.px = context.px
        if not instance.plugin_host_opened and type(plugin_app.instance) == "table" and type(plugin_app.instance.onAppDockHostOpened) == "function" then
            instance.plugin_host_opened = true
            pcall(plugin_app.instance.onAppDockHostOpened, plugin_app.instance, plugin_context)
        end
        local built_ok, plugin_pane = self:_runPluginWidgetBridge(instance, plugin_context, plugin_app.buildAppDockPane, plugin_app.instance, plugin_context)
        if built_ok and type(plugin_pane) == "table" then
            plugin_pane.plugin_host_layout = { is_plugin_host = true, action_count = #actions, can_split = false, using_plugin_pane = true }
            return plugin_pane
        end
    end
    local pane = FrameContainer:new{
        width = width, height = height, padding = 0, bordersize = 0,
        -- No flat fill when the theme has a gradient: the host paints it.
        background = (not Gradient.active()) and PALETTE.background or nil,
        emptySizedWidget(width, height),
    }
    local content = OverlapGroup:new{
        dimen = context.dimen,
        allow_mirroring = false,
        TextWidget:new{ text = plugin_app.title or instance.definition.title, face = Font:getFace("cfont", scale(21)), fgcolor = PALETTE.on_surface, bold = true, max_width = width - scale(36), overlap_offset = { scale(18), scale(18) } },
        TextWidget:new{ text = (function()
            local guard = instance.definition.plugin_app and instance.definition.plugin_app.guard
            if type(guard) ~= "table" or guard.scanned == false then return _("Plugin host · Beta · Split screen unavailable") end
            return string.format(_("Plugin host · Beta · DGuard: %s"), _(GUARD_WORDS[guard.level] or "OK"))
        end)(), face = Font:getFace("smallinfofont", scale(11)), fgcolor = PALETTE.on_variant, max_width = width - scale(36), overlap_offset = { scale(18), scale(48) } },
        TextWidget:new{ text = _("Choose a plugin action. Compatible plugins may send local AppDock notifications through the host context."), face = Font:getFace("smallinfofont", scale(11)), fgcolor = PALETTE.on_variant, max_width = width - scale(36), overlap_offset = { scale(18), scale(68) } },
    }
    local shown_count = math.min(#actions, 5)
    local has_more = #actions > shown_count
    local row_count = shown_count + (has_more and 1 or 0)
    if row_count == 0 then
        content[#content + 1] = TextWidget:new{ text = _("This plugin currently exposes no launchable AppDock action."), face = Font:getFace("smallinfofont", scale(13)), fgcolor = PALETTE.on_surface, max_width = width - scale(36), overlap_offset = { scale(18), scale(116) } }
    else
        local top, gap = scale(104), scale(8)
        local row_height = math.max(scale(42), math.min(scale(58), math.floor((height - top - scale(18) - gap * (row_count - 1)) / row_count)))
        for action_index = 1, shown_count do
            local selected_action = actions[action_index]
            content[#content + 1] = SettingsRow:new{
                title = selected_action.title or _("Plugin action"),
                subtitle = _("Run through the AppDock beta host"), show_state = false,
                width = width - scale(36), height = row_height,
                callback = function() self:_invokePluginHostItem(instance, context, selected_action.item) end,
                overlap_offset = { scale(18), top + (action_index - 1) * (row_height + gap) },
            }
        end
        if has_more then
            content[#content + 1] = SettingsRow:new{
                title = _("More plugin actions"), subtitle = _("Open the remaining published menu entries"), show_state = false,
                width = width - scale(36), height = row_height,
                callback = function() self:_showPluginHostMenu(instance, context, actions, plugin_app.title or instance.definition.title) end,
                overlap_offset = { scale(18), top + shown_count * (row_height + gap) },
            }
        end
    end
    pane[1] = content
    pane.plugin_host_layout = { is_plugin_host = true, action_count = #actions, can_split = false }
    return pane
end

function DAppManager:activatePlugin(plugin_app, home)
    if type(plugin_app) ~= "table" or type(plugin_app.plugin_name) ~= "string" or type(plugin_app.actions) ~= "table" then return false end
    local id = "plugin_host:" .. plugin_app.plugin_name
    self.plugin_definitions[id] = {
        id = id,
        title = plugin_app.title or plugin_app.plugin_name,
        subtitle = _("Plugin host · Beta"),
        symbol = (plugin_app.title or plugin_app.plugin_name):sub(1, 1):upper(),
        host_kind = "plugin",
        can_split = false,
        plugin_app = plugin_app,
        buildPane = function(host_instance, host_context) return self:_buildPluginHostPane(host_instance, host_context) end,
        -- Back closes the plugin's top window first, then the app.
        onBack = function(host_instance)
            local session = host_instance.plugin_session
            if session and session:hasWindows() then return session:closeTop() end
            return false
        end,
        onClose = function(host_instance)
            local session = host_instance.plugin_session
            if session then pcall(session.destroy, session) end
            host_instance.plugin_session = nil
        end,
    }
    local ok_host, PluginHost = pcall(require, "appdock_pluginhost")
    if ok_host then
        -- DGuard scans the plugin's code before its window opens (cached per plugin version).
        PluginHost.prepareLaunch(self.appdock, plugin_app, {
            on_allow = function(summary)
                plugin_app.guard = summary
                self:_openPluginHost(id, plugin_app, home)
            end,
            on_deny = function() self.plugin_definitions[id] = nil end,
        })
        return true
    end
    return self:_openPluginHost(id, plugin_app, home)
end

function DAppManager:_openPluginHost(id, plugin_app, home)
    self:activate(id, home)
    if #plugin_app.actions == 1 then
        local single_action = plugin_app.actions[1]
        UIManager:nextTick(function()
            local host = self.active_host
            local instance = self.instances[id]
            if host and instance and host.dapp_id == id and instance.visible then
                local context = self:_newContext(host, instance)
                self:_invokePluginHostItem(instance, context, single_action.item)
            end
        end)
    end
    return true
end

function DAppManager:_newContext(host, instance, assigned_dimen)
    local width, height = host.dimen.w, host.dimen.h
    local appbar_height = scale(52)
    assigned_dimen = assigned_dimen or Geom:new{ x = 0, y = appbar_height, w = width, h = height - appbar_height }
    local appdock_palette = Theme.getPalette(self.appdock)
    -- New DApps should scale type and spacing from the actual pane they receive.
    -- Existing DApps may keep using Screen:scaleBySize() and context.dimen.
    local baseline_width, baseline_height = 600, 748
    local ui_scale = math.max(0.45, math.min(1.40, math.min(assigned_dimen.w / baseline_width, assigned_dimen.h / baseline_height)))
    return {
        manager = self,
        appdock = self.appdock,
        palette = appdock_palette,
        text = AppDockText,
        instance = instance,
        host = host,
        -- Single and split hosts both hand out an explicit local pane rectangle.
        dimen = assigned_dimen,
        -- `scale` / `ui_scale` are relative to a 600 × 748 content pane.
        -- `px(value)` keeps an E-Ink-safe minimum of one device pixel.
        scale = ui_scale,
        ui_scale = ui_scale,
        base_dimen = { w = baseline_width, h = baseline_height },
        px = function(value) return math.max(1, math.floor((tonumber(value) or 0) * ui_scale + 0.5)) end,
        relative = function(width_ratio, height_ratio)
            return Geom:new{
                w = math.max(1, math.floor(assigned_dimen.w * math.max(0, tonumber(width_ratio) or 0) + 0.5)),
                h = math.max(1, math.floor(assigned_dimen.h * math.max(0, tonumber(height_ratio) or 0) + 0.5)),
            }
        end,
        requestRefresh = function(refreshtype, region)
            if self.active_host == host and not host._closed then
                UIManager:setDirty(host, windowRefreshType(host, refreshtype), region)
                if UIManager.forceRePaint then UIManager:forceRePaint() end
            end
        end,
        appdock = self.appdock,
        requestRebuild = function(refreshtype)
            if self.active_host == host and not host._closed then
                local rebuilt
                if host.is_window and host.window_states then
                    rebuilt = pcall(host.rebuild, host, { dapp_id = instance.id })
                else
                    rebuilt = pcall(host.rebuild, host)
                end
                if rebuilt then
                    UIManager:setDirty(host, windowRefreshType(host, refreshtype))
                    if UIManager.forceRePaint then UIManager:forceRePaint() end
                end
            end
        end,
        requestFullscreen = function(enabled)
            if self.active_host ~= host or type(host.setDAppFullscreen) ~= "function" then return false end
            return host:setDAppFullscreen(instance.id, enabled == true)
        end,
        notify = function(payload)
            payload = type(payload) == "table" and payload or {}
            payload.source = payload.source or instance.definition.title or instance.id
            payload.app_id = notificationAppId(instance)
            return self.appdock:notify(payload)
        end,
    }
end

local function conciseDAppError(value)
    return tostring(value or "unknown error"):gsub("[%c%s]+", " "):sub(1, 600)
end

-- Store DApps and optional plugin hosts are extension boundaries.  A broken
-- pane must become a recoverable AppDock view, never a KOReader event-loop
-- exception.  The same guard is used for cleanup hooks below.
function DAppManager:_safeDeactivate(instance, pane)
    if type(pane) ~= "table" or type(pane.onDeactivate) ~= "function" then return true end
    local ok, err = pcall(pane.onDeactivate, pane)
    if not ok and instance then instance.last_lifecycle_error = conciseDAppError(err) end
    return ok
end

function DAppManager:_buildFailurePane(instance, context, err)
    local dimen = context and context.dimen or { w = scale(280), h = scale(180) }
    local width, height = math.max(1, dimen.w or scale(280)), math.max(1, dimen.h or scale(180))
    local pane = WidgetContainer:new{ dimen = Geom:new{ w = width, h = height } }
    local margin = math.min(math.max(1, math.floor(width * .06)), math.max(1, math.floor((width - 1) / 2)))
    local title = (instance and instance.definition and instance.definition.title) or _("This app")
    local title_widget = TextWidget:new{
        text = Theme.fitLabel(title, width - margin * 2, scale(17), 0),
        face = Font:getFace("cfont", scale(17)), fgcolor = PALETTE.on_surface,
        bold = true, max_width = width - margin * 2, padding = 0,
    }
    -- TextBoxWidget wraps; the height limit keeps room for title and button.
    local body_widget = AppDockText.TextBoxWidget:new{
        text = string.format(_("AppDock isolated an error in this app. Other apps and your local settings are still available.\nDetails: %s"), conciseDAppError(err)),
        face = Font:getFace("smallinfofont", scale(13)), fgcolor = PALETTE.on_variant,
        bgcolor = PALETTE.surface,
        width = math.max(1, width - margin * 4),
        height = math.max(scale(40), height - margin * 2 - scale(110)),
        height_adjust = true, height_overflow_show_ellipsis = true,
    }
    local retry_width = math.min(width - margin * 2, scale(150))
    local retry = ActionChip:new{
        title = _("Retry app"), symbol = "↻", width = retry_width, height = scale(38),
        background = PALETTE.primary, foreground = PALETTE.on_primary,
        callback = function()
            if context and context.requestRebuild then context.requestRebuild("ui") end
        end,
    }
    local card_h = math.max(1, math.min(math.max(1, height - margin * 2), math.max(scale(150), title_widget:getSize().h + body_widget:getSize().h + retry:getSize().h + scale(54))))
    local card_y = math.max(0, math.floor((height - card_h) / 2))
    retry.overlap_offset = { math.max(margin, math.floor((width - retry_width) / 2)), card_y + card_h - retry:getSize().h - scale(14) }
    pane[1] = OverlapGroup:new{
        dimen = pane.dimen, allow_mirroring = false,
        Gradient.background(width, height, function()
            return FrameContainer:new{
                width = width, height = height, padding = 0, bordersize = 0,
                background = PALETTE.background, emptySizedWidget(width, height),
            }
        end),
        FrameContainer:new{
            width = width - margin * 2, height = card_h, padding = 0, bordersize = scale(1),
            color = PALETTE.outline, radius = scale(14), background = PALETTE.surface,
            emptySizedWidget(width - margin * 2, card_h), overlap_offset = { margin, card_y },
        },
        title_widget,
        body_widget,
        retry,
    }
    title_widget.overlap_offset = { margin * 2, card_y + scale(16) }
    body_widget.overlap_offset = { margin * 2, card_y + scale(48) }
    pane.appdock_error = conciseDAppError(err)
    return pane
end

function DAppManager:_buildPaneSafely(instance, context)
    local definition = instance and instance.definition
    if type(definition) ~= "table" or type(definition.buildPane) ~= "function" then
        return self:_buildFailurePane(instance, context, "missing pane contract")
    end
    local ok, pane = pcall(definition.buildPane, instance, context)
    if ok and type(pane) == "table" then return pane end
    if instance then instance.last_build_error = conciseDAppError(ok and "pane was not a widget" or pane) end
    return self:_buildFailurePane(instance, context, ok and "pane was not a widget" or pane)
end

function DAppManager:_backgroundContext(instance, options)
    options = options or {}
    return {
        manager = self,
        appdock = self.appdock,
        instance = instance,
        background = true,
        subprocess = options.subprocess == true,
        now = options.now or os.time(),
        notify = function(payload)
            if options.subprocess then return false end
            payload = type(payload) == "table" and payload or {}
            payload.source = payload.source or instance.definition.title or instance.id
            payload.app_id = notificationAppId(instance)
            return self.appdock:notify(payload)
        end,
    }
end

function DAppManager:_scheduleBackgroundPoll()
    if self.background_job_tick then return end
    self.background_job_tick = function()
        self.background_job_tick = nil
        for id, job in pairs(self.background_jobs) do
            local done = not ok_subprocess or not Subprocess.isSubProcessDone or Subprocess.isSubProcessDone(job.pid)
            if done then
                local result
                local f = io.open(job.path, "rb")
                if f then
                    local raw = f:read("*a"); f:close(); os.remove(job.path)
                    local ok, decoded = pcall(JSON.decode, raw)
                    if ok then result = decoded end
                end
                self.background_jobs[id] = nil
                if job.definition.backgroundComplete then
                    pcall(job.definition.backgroundComplete, job.instance, self:_backgroundContext(job.instance), result)
                end
            end
        end
        if next(self.background_jobs) then self:_scheduleBackgroundPoll() end
    end
    UIManager:scheduleIn(1, self.background_job_tick)
end

function DAppManager:_startBackgroundJob(id, definition, instance)
    if self.background_jobs[id] then return true end
    if not ok_subprocess or not Subprocess.runInSubProcess then return false end
    local path = DataStorage:getDataDir() .. "/appdock_background_" .. tostring(os.time()) .. "_" .. id:gsub("[^%w_%-]", "_") .. ".json"
    local pid = Subprocess.runInSubProcess(function()
        local result
        local ok, value = pcall(definition.backgroundTick, instance, self:_backgroundContext(instance, { subprocess = true }))
        if ok then result = value else result = { error = tostring(value) } end
        local f = io.open(path, "wb")
        if f then f:write(JSON.encode(result)); f:close() end
    end)
    if not pid or pid == false then return false end
    self.background_jobs[id] = { pid = pid, path = path, definition = definition, instance = instance }
    self:_scheduleBackgroundPoll()
    return true
end

function DAppManager:runPermittedAutostarts()
    for id, definition in pairs(self.definitions) do
        local permissions = self.appdock:getDAppPermissions(id)
        if permissions.autostart and definition.onAutostart then
            local instance = self:_instanceFor(id)
            pcall(definition.onAutostart, instance, self:_backgroundContext(instance))
        end
    end
end

function DAppManager:stopBackgroundJobs()
    if self.background_job_tick then UIManager:unschedule(self.background_job_tick); self.background_job_tick = nil end
    for id, job in pairs(self.background_jobs or {}) do
        if ok_subprocess and Subprocess and Subprocess.terminateSubProcess then pcall(Subprocess.terminateSubProcess, job.pid) end
        os.remove(job.path)
        self.background_jobs[id] = nil
    end
end

function DAppManager:runPermittedBackgroundTasks()
    for id, definition in pairs(self.definitions) do
        local permissions = self.appdock:getDAppPermissions(id)
        if permissions.background and definition.backgroundTick then
            local instance = self:_instanceFor(id)
            self:_startBackgroundJob(id, definition, instance)
        end
    end
end

local function windowNumber(value, fallback)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then return fallback end
    return math.floor(value)
end

function DAppManager:_windowGeometry(id, screen)
    screen = screen or Screen:getSize()
    local layout = self.appdock.settings.layout or {}
    local saved = type(layout.window_geometries) == "table" and layout.window_geometries[id] or {}
    local margin = math.max(scale(8), 4)
    local min_w = math.min(math.max(scale(180), 120), math.max(1, screen.w - margin * 2))
    local taskbar_h = scale(48)
    local available_h = math.max(1, screen.h - taskbar_h - margin * 2)
    local min_h = math.min(math.max(scale(150), 100), available_h)
    local default_w = math.max(min_w, math.floor(screen.w * .84))
    local default_h = math.max(min_h, math.floor(available_h * .84))
    local width = math.max(min_w, math.min(screen.w - margin * 2, windowNumber(saved.w, default_w)))
    local height = math.max(min_h, math.min(available_h, windowNumber(saved.h, default_h)))
    local x = windowNumber(saved.x, (screen.w - width) / 2)
    local y = windowNumber(saved.y, math.max(margin, margin + math.floor((available_h - height) / 3)))
    x = math.max(margin, math.min(math.max(margin, screen.w - margin - width), x))
    y = math.max(margin, math.min(math.max(margin, screen.h - taskbar_h - margin - height), y))
    return { x = x, y = y, w = width, h = height }
end

function DAppManager:_persistWindowGeometry(id, rect)
    if type(id) ~= "string" or type(rect) ~= "table" then return false end
    self.appdock.settings.layout = self.appdock.settings.layout or {}
    local geometries = self.appdock.settings.layout.window_geometries
    if type(geometries) ~= "table" then geometries = {}; self.appdock.settings.layout.window_geometries = geometries end
    geometries[id] = { x = math.floor(rect.x), y = math.floor(rect.y), w = math.floor(rect.w), h = math.floor(rect.h) }
    if self.appdock._saveSettings then self.appdock:_saveSettings() end
    return true
end

-- One gate covers homescreen tiles, recents, files, split screen and windows.
-- Keeping this here prevents an account requirement from being bypassed by an
-- alternate launcher route as new hosts are added.
function DAppManager:_authorizeLaunch(id, retry)
    local definition = self.definitions[id]
    if not definition or definition.requires_tbs_account ~= true then return true end
    local ok, Account = pcall(require, "appdock_tbs_account")
    if not ok or not Account or not Account.isSignedIn or not Account.require then
        UIManager:show(InfoMessage:new{ text = _("TBS Account is unavailable. Update AppDock and try again.") })
        return false
    end
    if Account.isSignedIn(self.appdock) then
        if Account.recordAppUse then pcall(Account.recordAppUse, self.appdock, id) end
        return true
    end
    self._tbs_access_prompts = self._tbs_access_prompts or {}
    if self._tbs_access_prompts[id] then return false end
    self._tbs_access_prompts[id] = true
    Account.require(self.appdock, definition.title or id, function(ready)
        self._tbs_access_prompts[id] = nil
        if not ready or not Account.isSignedIn(self.appdock) then return end
        if Account.recordAppUse then pcall(Account.recordAppUse, self.appdock, id) end
        if retry then
            if UIManager.nextTick then UIManager:nextTick(retry) else retry() end
        end
    end)
    return false
end

function DAppManager:openWindow(id, source)
    local beta = self.appdock.settings.beta or {}
    local instance = self:_instanceFor(id)
    if beta.windows ~= true or not instance or instance.definition.host_kind == "plugin" then
        return false
    end
    if not self:_authorizeLaunch(id, function() self:openWindow(id, source) end) then return false end
    if source then UIManager:close(source) end
    if self.active_host and self.active_host.is_window and self.active_host.addWindow then
        return self.active_host:addWindow(id)
    end
    if self.active_host then UIManager:close(self.active_host) end
    self.active_id = id
    instance.last_active = os.time()
    instance.visible, instance.in_split, instance.in_window = true, false, true
    self:_touchOpen(id)
    self:captureWorkspace()
    local host = DAppWindowHost:new{ manager = self, dapp_id = id, dapp_ids = { id } }
    self.active_host = host
    UIManager:show(host)
    UIManager:nextTick(function()
        UIManager:setDirty(host, "ui")
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    end)
    return true
end

function DAppManager:showWindowStartMenu(host)
    if not host or self.active_host ~= host or not host.is_window then return false end
    local apps = {}
    for id, definition in pairs(self.definitions) do
        if type(definition) == "table" and type(definition.buildPane) == "function"
            and definition.host_kind ~= "plugin" and type(definition.title) == "string" then
            apps[#apps + 1] = { id = id, title = definition.title }
        end
    end
    table.sort(apps, function(left, right) return left.title:lower() < right.title:lower() end)
    if #apps == 0 then return false end
    local dialog
    local buttons = {}
    for _, app in ipairs(apps) do
        local app_id, app_title = app.id, app.title
        buttons[#buttons + 1] = {{
            text = app_title,
            callback = function()
                UIManager:close(dialog)
                UIManager:nextTick(function()
                    if self.active_host == host then self:openWindow(app_id) end
                end)
            end,
        }}
    end
    dialog = ButtonDialog:new{ title = _("Start menu"), buttons = buttons, rows_per_page = { 5, 6, 7 } }
    UIManager:show(dialog)
    return true
end

-- Opening a DApp builds its pane synchronously, and the first open also parses
-- the app's Lua module. Apps that turned out to be slow (or were never opened
-- yet) get the AppDock loading dialog first, so the screen never just freezes.
local SLOW_OPEN_SECONDS = 0.35
local INSTANT_DAPPS = { analog_clock = true, help = true }

function DAppManager:activate(id, home)
    local instance = self:_instanceFor(id)
    if not instance then return false end
    if self._activating then return true end
    if not self:_authorizeLaunch(id, function() self:activate(id, home) end) then return false end
    self._open_cost = self._open_cost or {}
    local cost = self._open_cost[id]
    if not INSTANT_DAPPS[id] and (cost == nil or cost > SLOW_OPEN_SECONDS) then
        local ok_smooth, Smooth = pcall(require, "appdock_smooth")
        if ok_smooth and Smooth and Smooth.busy then
            local title = instance.definition and instance.definition.title
            local text = title and (_("Opening") .. " " .. tostring(title) .. "…") or (_("Loading") .. "…")
            self._activating = true
            Smooth.busy(text, function() return self:_activateNow(id, home, instance) end,
                function() self._activating = nil end)
            return true
        end
    end
    return self:_activateNow(id, home, instance)
end

function DAppManager:_activateNow(id, home, instance)
    local ok_time, time = pcall(require, "ui/time")
    local t0 = ok_time and time.now and time.now() or nil
    if home then UIManager:close(home) end
    if self.active_host then UIManager:close(self.active_host) end
    self.active_id = id
    instance.last_active = os.time()
    instance.visible = true
    self:_touchOpen(id)
    instance.in_split, instance.in_window = false, false
    self:captureWorkspace()
    local host = DAppHost:new{ manager = self, dapp_id = id, dapp_ids = { id }, split = false }
    self.active_host = host
    UIManager:show(host)
    pcall(function() require("appdock_shortcuts_core").appEvent(true, id) end)
    -- Every launch route ends here, so play time is counted for all of them.
    pcall(function()
        if require("appdock_gameshub").isGame(self.appdock, "dapp:" .. id) then
            require("appdock_gamestats").watch(self.appdock, id)
        end
    end)
    UIManager:nextTick(function()
        UIManager:setDirty(host, "ui")
        if UIManager.forceRePaint then UIManager:forceRePaint() end
        if t0 then
            local ok_cost, seconds = pcall(function() return time.to_s(time.since(t0)) end)
            if ok_cost and type(seconds) == "number" then
                self._open_cost = self._open_cost or {}
                self._open_cost[id] = seconds
            end
        end
    end)
    return true
end

function DAppManager:openDAppFile(id, file)
    local instance = self:_instanceFor(id)
    if not instance then return false, _("This DApp is not installed.") end
    if not self:_authorizeLaunch(id, function() self:openDAppFile(id, file) end) then return false, _("Sign in to a TBS account first.") end
    local handler = instance.definition.openFile
    if not handler then return false, _("This DApp cannot open files from AppDock Files.") end
    local ok, accepted, reason = pcall(handler, instance, file)
    if not ok then return false, accepted end
    if not accepted then return false, reason or _("The DApp could not open this file.") end
    self:activate(id)
    return true
end

-- Runs a DuckDuckGo search from the AppDock homescreen search bar. The browser
-- pane is shown with a local loading state first; the blocking HTTPS request
-- follows in the next UI tick so the tap is acknowledged immediately on E-Ink.
function DAppManager:openWebSearch(query, home)
    query = type(query) == "string" and query:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if query == "" then return false end
    local instance = self:_instanceFor("web_browser")
    if not instance then return false end
    if type(self.browser.beginQuery) == "function" then self.browser:beginQuery(instance, query) end
    self:activate("web_browser", home)
    UIManager:nextTick(function()
        if self.active_id ~= "web_browser" or not self.active_host then return end
        if type(self.browser.runPendingSearch) ~= "function" then return end
        local context = self:_newContext(self.active_host, instance)
        self.browser:runPendingSearch(instance, context)
    end)
    return true
end

-- Opens an http(s) address in the AppDock browser DApp.
function DAppManager:openWebURL(url, home)
    if type(url) ~= "string" or not url:match("^https?://") then return false end
    local instance = self:_instanceFor("web_browser")
    if not instance or type(self.browser.beginURL) ~= "function" then return false end
    self.browser:beginURL(instance, url)
    self:activate("web_browser", home)
    UIManager:nextTick(function()
        if self.active_id ~= "web_browser" or not self.active_host then return end
        local context = self:_newContext(self.active_host, instance)
        self.browser:runPendingURL(instance, context)
    end)
    return true
end

function DAppManager:showDAppActions(id, recents)
    local instance = self.instances[id]
    if not instance then return end
    if instance.definition.can_split == false then
        local dialog
        dialog = ButtonDialog:new{
            title = instance.definition.title,
            buttons = {
                { { text = _("Plugin host beta · Split screen unavailable"), enabled = false } },
                { { text = _("Close app"), callback = function()
                    UIManager:close(dialog)
                    self:closeDApp(id)
                    if recents then recents:build(); UIManager:setDirty(recents, "ui") end
                end } },
            },
        }
        UIManager:show(dialog)
        return
    end
    local beta = self.appdock.settings.beta or {}
    local dialog
    local buttons = {
        {
            {
                text = _("Splitscreen"),
                callback = function()
                    UIManager:close(dialog)
                    UIManager:nextTick(function() self:beginSplitSelection(id, recents) end)
                end,
            },
        },
    }
    if beta.windows == true then
        buttons[#buttons + 1] = {
            {
                text = _("Open as window · Beta"),
                callback = function()
                    UIManager:close(dialog)
                    UIManager:nextTick(function() self:openWindow(id, recents) end)
                end,
            },
        }
    end
    buttons[#buttons + 1] = {
        {
            text = _("Close app"),
            callback = function()
                UIManager:close(dialog)
                self:closeDApp(id)
                if recents then
                    recents:build()
                    UIManager:setDirty(recents, "ui")
                end
            end,
        },
    }
    dialog = ButtonDialog:new{
        title = instance.definition.title,
        buttons = buttons,
        rows_per_page = { 5, 6, 7 },
    }
    UIManager:show(dialog)
end

function DAppManager:beginSplitSelection(first_id, recents)
    local first_instance = self.instances[first_id]
    if not first_instance or first_instance.definition.can_split == false then
        self.appdock:notify({ title = _("Plugin host beta"), message = _("Plugin host beta sessions cannot use split screen."), source = first_instance and first_instance.definition.title or "AppDock", app_id = notificationAppId(first_instance), priority = "high" })
        return
    end
    local candidates = {}
    for _, app in ipairs(self:getOpenApps()) do
        if app.id ~= first_id and app.can_split ~= false then table.insert(candidates, app) end
    end
    if #candidates == 0 then
        UIManager:show(InfoMessage:new{
            text = _("Open another DApp first, then choose it for split screen."),
        })
        return
    end

    local dialog
    local buttons = {}
    for _, app in ipairs(candidates) do
        table.insert(buttons, {
            {
                text = app.title,
                callback = function()
                    UIManager:close(dialog)
                    if recents then UIManager:close(recents) end
                    UIManager:nextTick(function() self:startSplit(first_id, app.id) end)
                end,
            },
        })
    end
    dialog = ButtonDialog:new{
        title = _("Choose second app"),
        buttons = buttons,
        rows_per_page = { 5, 6, 7 },
    }
    UIManager:show(dialog)
end

function DAppManager:startSplit(first_id, second_id)
    if first_id == second_id then return false end
    local first = self.instances[first_id]
    local second = self.instances[second_id]
    if not first or not second then return false end
    if not self:_authorizeLaunch(first_id, function() self:startSplit(first_id, second_id) end) then return false end
    if not self:_authorizeLaunch(second_id, function() self:startSplit(first_id, second_id) end) then return false end
    if first.definition.can_split == false or second.definition.can_split == false then
        local blocked = first.definition.can_split == false and first or second
        self.appdock:notify({ title = _("Plugin host beta"), message = _("Plugin host beta sessions cannot use split screen."), source = blocked.definition.title, app_id = notificationAppId(blocked), priority = "high" })
        return false
    end
    if self.active_host then UIManager:close(self.active_host) end

    local now = os.time()
    self.active_id = nil
    for _, instance in ipairs({ first, second }) do
        instance.last_active = now
        instance.visible = true
        instance.in_split = true
        self:_touchOpen(instance.id)
    end
    self:captureWorkspace()
    local host = DAppHost:new{
        manager = self,
        dapp_ids = { first_id, second_id },
        split = true,
    }
    self.active_host = host
    UIManager:show(host)
    return true
end

function DAppManager:detachHost(host)
    if host and self.active_host == host then
        pcall(function() require("appdock_shortcuts_core").appEvent(false, self.active_id) end)
    end
    if self.active_host ~= host then return end
    for _, id in ipairs(host.dapp_ids or { self.active_id }) do
        local instance = self.instances[id]
        if instance and instance.pane and instance.pane.onDeactivate then
            self:_safeDeactivate(instance, instance.pane)
        end
        if instance then
            instance.visible = false
            instance.in_split = false
            instance.in_window = false
            instance.pane = nil
        end
    end
    self.active_host = nil
    self.active_id = nil
    self:captureWorkspace()
end

function DAppManager:closeDApp(id)
    local instance = self.instances[id]
    if not instance then return end
    if type(instance.definition.canClose) == "function" then
        local checked, allowed, message = pcall(instance.definition.canClose, instance)
        if not checked or allowed == false then
            UIManager:show(InfoMessage:new{ text = tostring(message or _("This app has unsaved changes.")) })
            return false
        end
    end
    if self.active_host and self.active_host.is_window and self.active_host.window_states
        and self.active_host.window_states[id] then
        self.active_host:removeWindow(id)
    elseif self.active_id == id and self.active_host then
        UIManager:close(self.active_host)
    end
    for index, open_id in ipairs(self.open_order) do
        if open_id == id then table.remove(self.open_order, index); break end
    end
    if type(instance.definition.onClose) == "function" then pcall(instance.definition.onClose, instance) end
    if instance.definition.host_kind == "plugin" then self.plugin_definitions[id] = nil end
    self.instances[id] = nil
    self:_freeRecentThumb(id)
    if self.active_id == id then self.active_id = nil end
    self:captureWorkspace()
    return true
end

-- Layout numbers shared by the recents screen and the thumbnail capture, so a
-- stored screenshot always matches the card it is drawn into.
local function recentsMetrics(width, height)
    local m = {}
    m.margin = scale(18)
    m.pill_h, m.pill_y = scale(46), scale(46)
    m.dock_h, m.dock_bottom = scale(96), scale(40)
    m.header_h, m.pad, m.gap = scale(54), scale(8), scale(10)
    m.area_top = m.pill_y + m.pill_h + scale(22)
    m.area_bottom = height - m.dock_h - m.dock_bottom - scale(46)
    local ratio = height / math.max(1, width)
    local body_max = m.area_bottom - m.area_top - m.header_h - m.gap
    local thumb_w = math.floor(width * .62) - 2 * m.pad
    local thumb_h = math.floor(thumb_w * ratio)
    if thumb_h + 2 * m.pad > body_max then
        thumb_h = body_max - 2 * m.pad
        thumb_w = math.floor(thumb_h / ratio)
    end
    m.thumb_w, m.thumb_h = math.max(32, thumb_w), math.max(32, thumb_h)
    m.card_w, m.body_h = m.thumb_w + 2 * m.pad, m.thumb_h + 2 * m.pad
    m.card_h = m.header_h + m.gap + m.body_h
    return m
end

function DAppManager:_freeRecentThumb(id)
    local entry = self.recent_thumbs and self.recent_thumbs[id]
    if entry and entry.bb and entry.bb.free then pcall(entry.bb.free, entry.bb) end
    if self.recent_thumbs then self.recent_thumbs[id] = nil end
end

-- Snapshot of the app being left, shown as its preview in the recents screen.
function DAppManager:_captureRecentThumb(id)
    if not id then return end
    pcall(function()
        local width, height = Screen:getWidth(), Screen:getHeight()
        local m = recentsMetrics(width, height)
        local source = Blitbuffer.new(width, height, Screen.bb:getType())
        source:blitFrom(Screen.bb, 0, 0, 0, 0, width, height)
        local scaled = Glass.smoothScale(source, m.thumb_w, m.thumb_h)
        if source.free then pcall(source.free, source) end
        if scaled then
            self:_freeRecentThumb(id)
            self.recent_thumbs = self.recent_thumbs or {}
            self.recent_thumbs[id] = { bb = scaled, w = m.thumb_w, h = m.thumb_h }
        end
    end)
end

function DAppManager:showRecents(home)
    if home then UIManager:close(home) end
    if self.active_host then
        self:_captureRecentThumb(self.active_id)
        UIManager:close(self.active_host)
    end
    UIManager:show(DAppRecents:new{ manager = self })
end

function DAppManager:showRecentDrawer(source, launch_home, dismiss)
    local drawer = RecentDrawer:new{
        manager = self,
        source = source,
        launch_home = launch_home or source,
        dismiss = dismiss,
    }
    UIManager:show(drawer)
end

function DAppManager:showAllApps(source, launch_home, dismiss)
    UIManager:show(AllAppsDrawer:new{
        manager = self,
        source = source,
        launch_home = launch_home or source,
        dismiss = dismiss,
        query = "",
        page = 1,
    })
end

function DAppManager:showHomeFromHost(host)
    local function go()
        UIManager:close(host)
        UIManager:nextTick(function() self.appdock:showHome(true) end)
    end
    local ok, Anim = pcall(require, "appdock_anim")
    if not ok or not Anim.enabled(self.appdock) then return go() end
    -- The app shrinks away first; its last frame stays visible while the
    -- homescreen is being built, which hides the loading time.
    local rect = Anim.screenRect()
    local app = Anim.capture(rect)
    if not app then return go() end
    local Blitbuffer = require("ffi/blitbuffer")
    Anim.run{
        region = rect, frames = 5, ease = Anim.easeOut,
        draw = function(bb, t)
            local k = 1 - 0.72 * t
            local w, h = math.floor(rect.w * k), math.floor(rect.h * k)
            local small = app.bb:scale(w, h)
            local x, y = math.floor((rect.w - w) / 2), math.floor((rect.h - h) * (0.5 + 0.3 * t))
            bb:paintRect(0, 0, rect.w, rect.h, Blitbuffer.COLOR_WHITE)
            bb:blitFrom(small, x, y, 0, 0, w, h)
            bb:paintBorder(x, y, w, h, 3, Blitbuffer.COLOR_BLACK)
            small:free()
        end,
        done = go,
        close_refresh = false,
        cleanup = function() Anim.free(app) end,
    }
end

function DAppManager:showRecentsFromHost(host)
    UIManager:close(host)
    UIManager:nextTick(function() self:showRecents() end)
end

function DAppManager:openManagerFromHost(host)
    UIManager:close(host)
    UIManager:nextTick(function() self.appdock:showManager() end)
end

function DAppManager:showQuickSettingsFromHost(host)
    local QuickSettings = require("appdock_quicksettings")
    QuickSettings:show{ appdock = self.appdock, home = host }
end

function DAppManager:_wifiState()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr or type(NetworkMgr.isWifiOn) ~= "function" then
        return false, false, nil
    end
    local state_ok, wifi_on = pcall(NetworkMgr.isWifiOn, NetworkMgr)
    return state_ok and not not wifi_on, state_ok, NetworkMgr
end

function DAppManager:toggleWifiFromSettings(context)
    local wifi_on, available, NetworkMgr = self:_wifiState()
    if not available then
        UIManager:show(InfoMessage:new{ text = _("Wi-Fi controls are unavailable on this device.") })
        return
    end
    local callback = function() context.requestRebuild("ui") end
    AppDockDialogs.toggleWifi(NetworkMgr, wifi_on, callback)
end

function DAppManager:isKoboLibraColour()
    local is_kobo = type(Device.isKobo) == "function" and Device:isKobo()
    return is_kobo and Device.model == "Kobo_monza"
end

function DAppManager:_bluetoothPlugin()
    local ui = self.appdock and self.appdock.ui or {}
    local plugin = ui.Bluetooth or ui.bluetooth
    return plugin and type(plugin.addToMainMenu) == "function" and plugin or nil
end

function DAppManager:showBluetoothSettings()
    local ok, Bluetooth = pcall(require, "appdock_bluetooth")
    -- Some KOReader plugin loaders do not add the plugin directory to
    -- package.path even though the other AppDock modules were loaded from it.
    -- Load our own module by its absolute sibling path as a fallback.
    if not ok or not Bluetooth or not Bluetooth.show then
        local source = debug.getinfo(1, "S").source:sub(2)
        local directory = source:match("(.*/)")
        if directory then ok, Bluetooth = pcall(dofile, directory .. "appdock_bluetooth.lua") end
    end
    if ok and Bluetooth and Bluetooth.show then
        Bluetooth.show()
    else
        self:showSettingsNotice(_("Bluetooth controls are unavailable on this device."))
    end
end
function DAppManager:showVolumeSettings()
    local ok, Volume = pcall(require, "appdock_volume")
    if not ok or not Volume or not Volume.showDialog then
        self:showSettingsNotice(_("Volume control is unavailable on this device."))
        return
    end
    Volume.load(self.appdock.settings.volume_percent)
    -- Volume.set applies the level to Bluetooth/ALSA/GStreamer and persists it
    -- through the hook installed in main.lua.
    Volume.showDialog()
end
function DAppManager:showRefreshSettings()
    UIManager:show(RefreshIntervalDialog:new{ appdock = self.appdock })
end
function DAppManager:showScreenDpi()
    UIManager:show(ScreenDpiDialog:new{ appdock = self.appdock })
end
function DAppManager:showFrontlightSettings()
    UIManager:broadcastEvent(Event:new("ShowFlDialog"))
end

function DAppManager:toggleNightMode(context)
    local theme = self.appdock.settings.theme or {}
    self.appdock:setNightMode(theme.night_mode ~= true)
    context.requestRebuild("ui")
end

function DAppManager:showSettingsNotice(text)
    UIManager:show(InfoMessage:new{ text = text })
end
function DAppManager:showTransferMenu(instance, context)
    local ok_transfer, Transfer = pcall(require, "appdock_transfer")
    if not ok_transfer or type(Transfer) ~= "table" then
        self:showSettingsNotice(_("Backup & migration is unavailable on this KOReader build."))
        return
    end
    local menu
    local function closeMenu() if menu then UIManager:close(menu) end end
    local function sendBackup()
        closeMenu()
        local code = Transfer.newCode()
        self:showSettingsNotice(string.format(_("On the old device, keep this AppDock open.\n\nPairing code: %s\nPort: %d\n\nOn the new device choose Receive backup and enter this device's Wi-Fi IP address and the code."), code, Transfer.PORT))
        UIManager:nextTick(function()
            local ok, detail = Transfer.startSender(code, 120)
            self:showSettingsNotice(ok and _("Backup sent successfully. The new device can now restart AppDock.") or (_("Backup transfer failed: ") .. tostring(detail or _("unknown error"))))
        end)
    end
    local function confirmImport(payload)
        local confirmation
        confirmation = ConfirmBox:new{
            title = _("Import AppDock backup"),
            text = _("This will replace AppDock settings, themes, local history and supported DApp data on this device. Continue only if this is the intended old device."),
            ok_text = _("Import"),
            cancel_text = _("Cancel"),
            ok_callback = function()
                local ok, detail = Transfer.apply(payload)
                if ok then
                    if context and context.requestRebuild then context.requestRebuild("ui") end
                    self:showSettingsNotice(_("Backup imported. Restart KOReader to reload all migrated settings and DApp data."))
                else
                    self:showSettingsNotice(_("Backup import failed: ") .. tostring(detail or _("unknown error")))
                end
            end,
        }
        UIManager:show(confirmation)
    end
    local function receiveBackup()
        closeMenu()
        local address_dialog
        address_dialog = InputDialog:new{
            title = _("Receive backup · source device"),
            input_hint = _("Wi-Fi IP address of the old device"),
            buttons = { { { text = _("Cancel"), callback = function() UIManager:close(address_dialog) end }, { text = _("Next"), is_enter_default = true, callback = function()
                local ip = address_dialog:getInputText()
                UIManager:close(address_dialog)
                local code_dialog
                code_dialog = InputDialog:new{
                    title = _("Receive backup · pairing code"),
                    input_hint = _("Six-digit code shown on the old device"),
                    buttons = { { { text = _("Cancel"), callback = function() UIManager:close(code_dialog) end }, { text = _("Connect"), is_enter_default = true, callback = function()
                        local code = code_dialog:getInputText()
                        UIManager:close(code_dialog)
                        UIManager:nextTick(function()
                            local payload, err = Transfer.receive(ip, code, 30)
                            if not payload then self:showSettingsNotice(_("Backup receive failed: ") .. tostring(err or _("unknown error")))
                            else confirmImport(payload) end
                        end)
                    end } } },
                }
                UIManager:show(code_dialog)
                if code_dialog.onShowKeyboard then code_dialog:onShowKeyboard() end
            end } } },
        }
        UIManager:show(address_dialog)
        if address_dialog.onShowKeyboard then address_dialog:onShowKeyboard() end
    end
    menu = ButtonDialog:new{
        title = _("Backup & migration") .. "\n" .. _("Both devices must be connected to the same Wi-Fi network."),
        buttons = {
            { { text = _("Send backup from this device"), callback = sendBackup } },
            { { text = _("Receive backup from old device"), callback = receiveBackup } },
            { { text = _("Cancel"), callback = closeMenu } },
        },
    }
    UIManager:show(menu)
end
function DAppManager:showFeatureDialog()
    if self._feature_dialog then return false end
    -- Preferred: the setup-assistant-style "What's new" card. The classic
    -- page dialog below stays as the fallback if that module cannot load.
    local news_ok, WhatsNew = pcall(require, "appdock_whatsnew")
    if news_ok and WhatsNew and type(WhatsNew.show) == "function" then
        local shown_ok, shown = pcall(WhatsNew.show, self.appdock)
        if shown_ok then return shown end
    end
    local feature_pages = type(self.appdock.getFeaturePages) == "function" and self.appdock:getFeaturePages() or {}
    if #feature_pages == 0 then
        feature_pages = { { title = _("AppDock updated"), text = _("AppDock was updated. See the release notes for details.") } }
    end
    local page_index = 1
    local dialog
    -- Modal is AppDock-owned, has an explicit light card, and has no timeout.
    -- ButtonDialog used to render the whole page as a title and could vanish
    -- when the periodic E-Ink refresh rebuilt the underlying home screen.
    local UpdateDialog = AppDockDialogs.Modal or ButtonDialog
    local function close_dialog()
        self._feature_dialog = nil
        if dialog and type(dialog.close) == "function" then dialog:close()
        else UIManager:close(dialog) end
    end
    local function show_page()
        local page = feature_pages[page_index]
        local last = page_index == #feature_pages
        local page_text = (page.text or "") .. string.format("\n\n" .. _("Page %d of %d"), page_index, #feature_pages)
        local buttons = {
            { { text = last and _("Done") or _("Next"), is_default = true, callback = function()
                if last then close_dialog()
                else page_index = page_index + 1; close_dialog(); UIManager:nextTick(show_page) end
            end } },
            { { text = _("Later"), callback = close_dialog } },
            { { text = _("Don't show again"), callback = function()
                if self.appdock and self.appdock.dismissUpdateDialog then self.appdock:dismissUpdateDialog() end
                close_dialog()
            end } },
        }
        dialog = UpdateDialog:new{
            title = page.title or _("AppDock update"), text = page_text,
            image = page.image, image_alt = _("AppDock update preview"), buttons = buttons,
        }
        self._feature_dialog = dialog
        UIManager:show(dialog)
    end
    show_page()
    return true
end

function DAppManager:showSetupAssistant(instance, context, automatic)
    -- A SettingsRow callback runs while the host is still handling its tap.
    -- Replacing modals synchronously there made the first screen easy to lose
    -- behind the next host repaint. Keep one owned session and move every
    -- replacement to the next UI turn instead.
    if self._setup_assistant_session then return false end
    local session = { active = true, dialog = nil, transitioning = false }
    self._setup_assistant_session = session

    local function isActive()
        return session.active and self._setup_assistant_session == session
    end
    local function defer(callback)
        if UIManager.nextTick then UIManager:nextTick(callback) else callback() end
    end
    local function clearSession()
        if self._setup_assistant_session == session then self._setup_assistant_session = nil end
        session.active, session.dialog, session.transitioning = false, nil, false
    end
    local function closeDialog(dialog)
        if not dialog then return end
        if type(dialog.close) == "function" then dialog:close()
        else UIManager:close(dialog) end
    end
    local function showDialog(dialog)
        if not isActive() then return false end
        local previous_on_close = dialog.onCloseWidget
        dialog.onCloseWidget = function(widget, ...)
            if previous_on_close then previous_on_close(widget, ...) end
            -- Closing through Back/outside must release the guard too. During a
            -- step change session.dialog is deliberately cleared beforehand.
            if isActive() and session.dialog == widget and not session.transitioning then clearSession() end
        end
        session.dialog = dialog
        UIManager:show(dialog)
        return true
    end
    local function dismiss()
        if not isActive() then return false end
        local dialog = session.dialog
        clearSession()
        closeDialog(dialog)
        return true
    end
    local function transition(show_next)
        if not isActive() then return false end
        local dialog = session.dialog
        session.transitioning, session.dialog = true, nil
        closeDialog(dialog)
        defer(function()
            if not isActive() then return end
            session.transitioning = false
            show_next()
        end)
        return true
    end

    -- Keep the old automatic feature-page route for callers from earlier
    -- releases. Startup in current AppDock uses showFeatureDialog() instead,
    -- so manual setup state remains independent from update-notice state.
    local feature_pages = type(self.appdock.getFeaturePages) == "function" and self.appdock:getFeaturePages() or {}
    if automatic and #feature_pages > 0 then
        local page_index
        local function showPage()
            local page = feature_pages[page_index]
            local last = page_index == #feature_pages
            local dialog = ButtonDialog:new{
                setup = true,
                title = (page.title or _("AppDock update")) .. "\n\n" .. (page.text or "")
                    .. string.format("\n\n(%d/%d)", page_index, #feature_pages),
                buttons = {
                    { { text = last and _("Fertig") or _("Weiter"), is_default = true, callback = function()
                        if last then
                            self.appdock:completeSetupAssistant()
                            dismiss()
                        else
                            page_index = page_index + 1
                            transition(showPage)
                        end
                    end } },
                    { { text = _("Später"), callback = dismiss } },
                },
            }
            -- ButtonDialog is intentionally text-only here: ADF image paths are
            -- optional and can be added later without failing on monochrome devices.
            dialog.description = page.text or ""
            showDialog(dialog)
        end
        page_index = 1
        defer(showPage)
        return true
    end

    local function refreshSettings()
        if context and type(context.requestRebuild) == "function" then context.requestRebuild("ui") end
    end
    local function finish()
        if not isActive() then return false end
        self.appdock:completeSetupAssistant()
        dismiss()
        defer(function()
            refreshSettings()
            self:showSettingsNotice(_("AppDock setup is complete. You can run the setup wizard again at any time from Settings → Other."))
        end)
        return true
    end
    local function showTBSAccountStep()
        local status = self.appdock.getTBSAccountStatus and self.appdock:getTBSAccountStatus() or { signed_in = false }
        local account_dialog = ButtonDialog:new{
            setup = true,
            title = _("Setup 4/4 · TBS account") .. "\n" .. (status.signed_in
                and _("Connected. AppStore, YouTube, YouTube Music and DockUpdate are available.")
                or _("Optional now, required before using AppStore, YouTube, YouTube Music or DockUpdate. It backs up compact AppDock settings and supports secure device migration.")),
            buttons = {
                { { text = _("Finish setup"), callback = finish },
                  { text = status.signed_in and _("TBS account connected") or _("Connect TBS account"), is_enter_default = true, callback = function()
                    if status.signed_in then return finish() end
                    transition(function()
                        local ok, Account = pcall(require, "appdock_tbs_account")
                        if not ok or not Account or not Account.require then
                            self:showSettingsNotice(_("TBS Account is unavailable. Update AppDock and try again."))
                            if isActive() then defer(showTBSAccountStep) end
                            return
                        end
                        Account.require(self.appdock, _("TBS Account"), function(ready)
                            if ready then finish()
                            elseif isActive() then defer(showTBSAccountStep) end
                        end)
                    end)
                end } },
                { { text = _("Local Wi-Fi transfer"), callback = function()
                    if dismiss() then defer(function() self:showTransferMenu(instance, context) end) end
                end } },
                { { text = _("Cancel"), callback = dismiss } },
            },
        }
        showDialog(account_dialog)
    end
    local function showWorkspaceStep()
        local workspace = self.appdock.settings.workspace or {}
        local dialog = ButtonDialog:new{
            setup = true,
            title = _("Setup 3/4 · Local workspace") .. "\n" .. _("Optionally restore permitted local AppDock apps after a KOReader restart. No documents, browser pages or plugin hosts are restored."),
            buttons = {
                { { text = workspace.restore_enabled and _("Keep restoration enabled") or _("Enable restoration"), callback = function()
                    self.appdock:setWorkspaceRestoreEnabled(true)
                    transition(showTBSAccountStep)
                end } },
                { { text = workspace.restore_enabled and _("Disable restoration") or _("Keep disabled"), callback = function()
                    self.appdock:setWorkspaceRestoreEnabled(false)
                    transition(showTBSAccountStep)
                end } },
                { { text = _("Continue without changing"), callback = function() transition(showTBSAccountStep) end } },
                { { text = _("Cancel"), callback = dismiss } },
            },
        }
        showDialog(dialog)
    end
    local function showSearchStep()
        local layout = self.appdock.settings.layout or {}
        local dialog = ButtonDialog:new{
            setup = true,
            title = _("Setup 2/4 · Find apps") .. "\n" .. _("Choose whether the normal homescreen should show an optional local app search field."),
            buttons = {
                { { text = layout.search_enabled and _("Keep app search enabled") or _("Enable app search"), callback = function()
                    self.appdock:setLauncherLayout({ search_enabled = true })
                    transition(showWorkspaceStep)
                end } },
                { { text = layout.search_enabled and _("Hide app search") or _("Keep hidden"), callback = function()
                    self.appdock:setLauncherLayout({ search_enabled = false })
                    transition(showWorkspaceStep)
                end } },
                { { text = _("Skip this step"), callback = function() transition(showWorkspaceStep) end } },
                { { text = _("Cancel"), callback = dismiss } },
            },
        }
        showDialog(dialog)
    end
    local function showAppearanceStep()
        local simple_mode = self.appdock:isSimpleModeEnabled("homescreen")
            or self.appdock:isSimpleModeEnabled("quick_settings")
            or self.appdock:isSimpleModeEnabled("focus_apps")
        local dialog = ButtonDialog:new{
            setup = true,
            title = _("Setup 1/4 · Appearance") .. "\n" .. _("Choose the full AppDock interface or the existing reduced Simple Mode. This choice only changes after you select an option."),
            buttons = {
                { { text = simple_mode and _("Use full AppDock") or _("Keep full AppDock"), callback = function()
                    self.appdock:setSimpleModeOption("homescreen", false)
                    self.appdock:setSimpleModeOption("quick_settings", false)
                    self.appdock:setSimpleModeOption("focus_apps", false)
                    transition(showSearchStep)
                end } },
                { { text = simple_mode and _("Keep Simple Mode") or _("Use Simple Mode"), callback = function()
                    self.appdock:setSimpleModeOption("homescreen", true)
                    self.appdock:setSimpleModeOption("quick_settings", true)
                    self.appdock:setSimpleModeOption("focus_apps", true)
                    transition(showSearchStep)
                end } },
                { { text = _("Skip this step"), callback = function() transition(showSearchStep) end } },
                { { text = _("Cancel"), callback = dismiss } },
            },
        }
        showDialog(dialog)
    end
    local function showStart()
        local dialog = ButtonDialog:new{
            setup = true,
            title = _("AppDock setup wizard"),
            buttons = {
                { { text = _("Start setup"), is_default = true, callback = function() transition(showAppearanceStep) end } },
                { { text = _("Cancel"), callback = dismiss } },
            },
        }
        showDialog(dialog)
    end
    defer(showStart)
    return true
end

function DAppManager:getIntegrityStatus()
    local installed = self.appdock.settings.store and self.appdock.settings.store.installed or {}
    local app_count, missing_count = 0, 0
    for _, record in pairs(installed) do
        app_count = app_count + 1
        local file = type(record) == "table" and type(record.file) == "string" and io.open(record.file, "rb") or nil
        if not file then
            missing_count = missing_count + 1
        else
            file:close()
        end
    end
    local workspace = self.appdock.settings.workspace or {}
    local session_apps = workspace.session and type(workspace.session.apps) == "table" and #workspace.session.apps or 0
    return {
        installed = app_count,
        missing = missing_count,
        open = #self.open_order,
        workspace_enabled = workspace.restore_enabled == true,
        session_apps = session_apps,
    }
end


-- Settings sub pages -----------------------------------------------------
-- Choices with radio buttons / checkboxes open as their own settings page in
-- the content area (with a back arrow) instead of an AppDock dialog.
-- page = { title, parent = <page>, note = <text>, rows = function() -> rows }
-- Rows are rebuilt on every rebuild, so they always show the current state.
local function pageRadio(title, subtitle, checked, callback, section)
    return { title = title, subtitle = subtitle, indicator = "radio", checked = checked == true,
        show_state = false, callback = callback, section = section }
end

local function pageCheck(title, subtitle, checked, callback, section, disabled)
    return { title = title, subtitle = subtitle, indicator = "check", checked = checked == true,
        show_state = false, callback = (not disabled) and callback or nil, section = section }
end

local function pageAction(title, subtitle, callback, section, value)
    return { title = title, subtitle = subtitle, value = value, show_state = false, callback = callback, section = section }
end

function DAppManager:openSettingsPage(instance, context, page)
    instance = instance or self._settings_instance
    context = context or self._settings_context
    if not instance or type(page) ~= "table" then return false end
    -- InkUI: the new page slides in (dithered) instead of just replacing the old one.
    if context and context.dimen then
        local ok_module, InkSettings = pcall(requireAppDockModule, "appdock_inksettings")
        if ok_module and type(InkSettings) == "table" and type(InkSettings.openPage) == "function" then
            local ok_open, handled = pcall(InkSettings.openPage, self, instance, context, page)
            if ok_open and handled then return true end
        end
    end
    instance.settings_sub = page
    instance.settings_query = nil
    if context and context.requestRebuild then context.requestRebuild("ui") end
    return true
end

function DAppManager:closeSettingsPage(instance, context)
    instance = instance or self._settings_instance
    context = context or self._settings_context
    if not instance then return false end
    instance.settings_sub = instance.settings_sub and instance.settings_sub.parent or nil
    if context and context.requestRebuild then context.requestRebuild("ui") end
    return true
end

-- Single choice page for other modules (Features, Homescreen type, DockAI):
-- options = { { id, text, checked } }. Returns false when the Settings app is
-- not open, so the caller can fall back to its own dialog.
function DAppManager:showChoicePage(title, options, on_pick)
    if not self._settings_instance then return false end
    local selected
    for _i, option in ipairs(options) do if option.checked then selected = option.id end end
    return self:openSettingsPage(self._settings_instance, self._settings_context, {
        title = title,
        rows = function()
            local rows = {}
            for _i, option in ipairs(options) do
                rows[#rows + 1] = pageRadio(option.text, option.subtitle, option.id == selected, function()
                    selected = option.id
                    on_pick(option.id)
                end)
            end
            return rows
        end,
    })
end

function DAppManager:showAccessibilityEditor(instance, context)
    local function choose(changes)
        if self.appdock:setAccessibility(changes) then context.requestRebuild("ui") end
    end
    self:openSettingsPage(instance, context, {
        title = _("Text & contrast"),
        rows = function()
            local current = self.appdock.settings.accessibility or { text_scale = 1, high_contrast = false }
            local rows = {}
            for _i, scale_value in ipairs({ .5, .75, .9, 1, 1.15, 1.3, 1.5 }) do
                rows[#rows + 1] = pageRadio(string.format("%d%%", math.floor(scale_value * 100 + .5)), nil,
                    math.abs((current.text_scale or 1) - scale_value) < 0.01,
                    function() choose({ text_scale = scale_value }) end, _("Text size"))
            end
            rows[#rows + 1] = pageCheck(_("High contrast"), nil, current.high_contrast == true,
                function() choose({ high_contrast = not (current.high_contrast == true) }) end, _("Contrast"))
            return rows
        end,
    })
end



function DAppManager:showWorkspaceEditor(instance, context)
    local workspace = self.appdock.settings.workspace or { restore_enabled = false, session = nil }
    local session_apps = workspace.session and type(workspace.session.apps) == "table" and #workspace.session.apps or 0
    local dialog
    dialog = ButtonDialog:new{
        title = _("Local workspace") .. "\n" .. string.format(_("%d restorable local app(s)"), session_apps),
        buttons = {
            { { checkbox = true, checked = workspace.restore_enabled == true, text = _("Restore open apps after restart"), callback = function(checked)
                self.appdock:setWorkspaceRestoreEnabled(checked == true)
                context.requestRebuild("ui")
            end } },
            { { text = _("Done"), callback = function() UIManager:close(dialog) end } },
        },
    }
    UIManager:show(dialog)
end

function DAppManager:showIntegrityStatus()
    local status = self:getIntegrityStatus()
    local issue = status.missing > 0 and string.format(_("%d Store file(s) are missing."), status.missing) or _("No missing Store DApp files found.")
    self:showSettingsNotice(string.format(_("Local AppDock status\n\nStore items: %d\nOpen apps: %d\nWorkspace restoration: %s\nSaved local apps: %d\n\n%s\n\nNo files were changed."), status.installed, status.open, status.workspace_enabled and _("enabled") or _("disabled"), status.session_apps, issue))
end

function DAppManager:showArrangementEditor(instance, context)
    local dialog
    local buttons = {
        { { text = _("Apps"), enabled = false } },
    }
    local pinned = self.appdock:getPinnedApps()
    local function addMoveRow(item, position, total, move)
        table.insert(buttons, {
            {
                text = "↑",
                enabled = position > 1,
                callback = function()
                    if position > 1 then
                        move(-1)
                        UIManager:close(dialog)
                        UIManager:nextTick(function() self:showArrangementEditor(instance, context) end)
                        context.requestRebuild("ui")
                    end
                end,
            },
            { text = string.format("%d/%d  %s", position, total, item.title), enabled = false },
            {
                text = "↓",
                enabled = position < total,
                callback = function()
                    if position < total then
                        move(1)
                        UIManager:close(dialog)
                        UIManager:nextTick(function() self:showArrangementEditor(instance, context) end)
                        context.requestRebuild("ui")
                    end
                end,
            },
        })
    end
    for position, app in ipairs(pinned) do
        addMoveRow(app, position, #pinned, function(delta) self.appdock:movePinned(app.id, delta) end)
    end
    table.insert(buttons, { { text = _("Store widgets"), enabled = false } })
    local widgets = self.appdock:getStoreWidgets()
    for position, widget in ipairs(widgets) do
        addMoveRow(widget, position, #widgets, function(delta) self.appdock:moveStoreWidget(widget.widget_id, delta) end)
    end
    table.insert(buttons, { { text = _("Done"), callback = function() UIManager:close(dialog); context.requestRebuild("ui") end } })
    dialog = ButtonDialog:new{
        title = _("Arrange apps & widgets"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end


function DAppManager:showThemeEditor(instance, context)
    self:openSettingsPage(instance, context, {
        title = _("Color themes"),
        rows = function()
            local rows = {}
            local selected_id = Theme.resolveDefinition(self.appdock.settings)
            for _i, theme in ipairs(Theme.getThemeList(self.appdock.settings)) do
                rows[#rows + 1] = pageRadio(theme.title .. "  " .. theme.primary
                    .. (theme.gradient and ("  · " .. _("gradient")) or ""), nil, theme.id == selected_id, function()
                        self.appdock:setTheme(theme.id)
                        context.requestRebuild("ui")
                    end, _("Themes"))
            end
            rows[#rows + 1] = pageAction(_("Create custom theme"), nil, function()
                self:showCustomThemeNameDialog(instance, context)
            end, _("Custom"))
            return rows
        end,
    })
end


function DAppManager:showStoreDesignEditor(instance, context)
    local function installedDesigns()
        local installed = {}
        for id, record in pairs((self.appdock.settings.design and self.appdock.settings.design.installed) or {}) do
            if type(record) == "table" and type(record.title) == "string" then
                installed[#installed + 1] = { id = id, title = record.title }
            end
        end
        table.sort(installed, function(left, right) return left.title:lower() < right.title:lower() end)
        return installed
    end
    if not self.appdock:getActiveDesign() and #installedDesigns() == 0 then
        self:showSettingsNotice(_("No Store design is active. Open AppStore → Category: Designs to browse available designs."))
        return
    end
    self:openSettingsPage(instance, context, {
        title = _("Store design"),
        rows = function()
            local design = self.appdock:getActiveDesign()
            local rows = {}
            -- Downloaded designs can be switched here without Wi-Fi or a catalog refresh.
            for _i, item in ipairs(installedDesigns()) do
                local design_id = item.id
                rows[#rows + 1] = pageRadio(item.title, nil, design and design.id == design_id, function()
                    self.appdock:setStoreDesignActive(design_id)
                    context.requestRebuild("ui")
                end, _("Downloaded Store designs"))
            end
            if design then
                rows[#rows + 1] = pageAction(_("Use personal appearance"), nil, function()
                    self.appdock:setStoreDesignActive(nil)
                    context.requestRebuild("ui")
                end, _("Active Store design"))
            end
            return rows
        end,
    })
end


function DAppManager:showLanguageSelector(context)
    local Language = require("ui/language")
    local function choose(locale)
        local current = G_reader_settings:readSetting("language") or "C"
        if self._settings_instance then self._settings_instance.settings_sub = nil end
        if current ~= locale then Language:changeLanguage(locale) end
        if context and context.requestRebuild then context.requestRebuild("ui") end
    end
    self:openSettingsPage(self._settings_instance, context, {
        title = _("UI language"),
        rows = function()
            local current = G_reader_settings:readSetting("language") or "C"
            return {
                pageRadio(_("German"), nil, current == "de", function() choose("de") end),
                pageRadio(_("English"), nil, current == "C", function() choose("C") end),
            }
        end,
    })
end


function DAppManager:showKeyboardLanguageSelector(context)
    local function choose(language)
        if self.appdock and self.appdock.setKeyboardLanguage then self.appdock:setKeyboardLanguage(language) end
        if context and context.requestRebuild then context.requestRebuild("ui") end
    end
    self:openSettingsPage(self._settings_instance, context, {
        title = _("Keyboard language"),
        rows = function()
            local current = self.appdock and self.appdock.getKeyboardLanguage and self.appdock:getKeyboardLanguage() or "auto"
            return {
                pageRadio(_("Automatic (UI language)"), nil, current == "auto", function() choose("auto") end),
                pageRadio(_("German"), nil, current == "de", function() choose("de") end),
                pageRadio(_("English"), nil, current == "en", function() choose("en") end),
            }
        end,
    })
end


function DAppManager:showLauncherLayout(instance, context)
    local function choose(changes)
        self.appdock:setLauncherLayout(changes)
        context.requestRebuild("ui")
    end
    self:openSettingsPage(instance, context, {
        title = _("Launcher layout"),
        rows = function()
            local layout = self.appdock.settings.layout
            return {
                pageRadio(_("Compact spacing"), nil, layout.app_spacing == 10, function() choose({ app_spacing = 10 }) end, _("Spacing")),
                pageRadio(_("Comfortable spacing"), nil, layout.app_spacing == 16, function() choose({ app_spacing = 16 }) end, _("Spacing")),
                pageRadio(_("Wide spacing"), nil, layout.app_spacing == 24, function() choose({ app_spacing = 24 }) end, _("Spacing")),
                pageAction(_("Set spacing manually (Beta)"), string.format(_("Spacing: %d"), layout.app_spacing), function()
                    self:showManualAppSpacingDialog(instance, context)
                end, _("Spacing")),
                pageRadio(_("Rounded Box"), nil, layout.logo_shape ~= "circle", function() choose({ logo_shape = "rounded" }) end, _("Shape")),
                pageRadio(_("Circle"), nil, layout.logo_shape == "circle", function() choose({ logo_shape = "circle" }) end, _("Shape")),
                pageCheck(_("Enable app search"), nil, layout.search_enabled == true, function()
                    choose({ search_enabled = not layout.search_enabled })
                end, _("Search")),
                pageCheck(_("Show DuckDuckGo bar"), nil, layout.ddg_search ~= false, function()
                    choose({ ddg_search = layout.ddg_search == false })
                end, _("Search")),
            }
        end,
    })
end

-- Card skins (9.7.0): pick a shape or a picture for app, info and widget cards.
local SKIN_KIND_TITLES = function()
    return { app = _("App cards"), info = _("Info cards"), widget = _("Widget cards") }
end

local function skinKindLabel(appdock, kind)
    local Skin = require("appdock_skin")
    local mode, detail = Skin.describe(appdock, kind)
    if mode == "image" then return _("Image") .. ": " .. detail end
    if mode == "shape" then return _("Shape") .. ": " .. _(Skin.shapeTitle(detail)) end
    return _("Theme default")
end

function DAppManager:_skinSummary()
    local ok, text = pcall(function()
        local Skin = require("appdock_skin")
        local parts = {}
        for _i, kind in ipairs(Skin.KINDS) do
            local mode = Skin.describe(self.appdock, kind)
            parts[#parts + 1] = mode == "theme" and "·" or (mode == "image" and "▣" or "◇")
        end
        return (Skin.isCyberActive(self.appdock) and _("Cyber effects on") or _("Cyber effects off"))
            .. " · " .. _("Apps / Info / Widgets") .. " " .. table.concat(parts, " ")
    end)
    return ok and text or _("Shapes and pictures for cards")
end


function DAppManager:showSkinEditor(instance, context)
    local Skin = require("appdock_skin")
    local titles = SKIN_KIND_TITLES()
    local page
    page = {
        title = _("Card style"),
        note = _("Replace card backgrounds with a picture or a shape."),
        rows = function()
            local rows = {}
            for _i, kind in ipairs(Skin.KINDS) do
                rows[#rows + 1] = pageAction(titles[kind], skinKindLabel(self.appdock, kind), function()
                    self:showSkinKindEditor(instance, context, kind, page)
                end, _("Cards"))
            end
            local effects = (self.appdock.settings.skin or {}).effects or "auto"
            for _i, option in ipairs({
                { id = "auto", title = _("automatic (Cyber theme)") },
                { id = "on", title = _("always on") },
                { id = "off", title = _("off") },
            }) do
                rows[#rows + 1] = pageRadio(option.title, nil, effects == option.id, function()
                    self.appdock:setSkin({ effects = option.id })
                    context.requestRebuild("ui")
                end, _("Cyber effects"))
            end
            rows[#rows + 1] = pageAction(_("Reset all cards to theme default"), nil, function()
                self.appdock:resetSkin()
                context.requestRebuild("ui")
            end, _("Reset"))
            return rows
        end,
    }
    self:openSettingsPage(instance, context, page)
end


function DAppManager:showSkinKindEditor(instance, context, kind, parent)
    local Skin = require("appdock_skin")
    local function apply(changes)
        self.appdock:setSkin({ [kind] = changes })
        context.requestRebuild("ui")
    end
    self:openSettingsPage(instance, context, {
        title = SKIN_KIND_TITLES()[kind],
        parent = parent or instance.settings_sub,
        rows = function()
            local cfg = (self.appdock.settings.skin or {})[kind] or {}
            local rows = {}
            rows[#rows + 1] = pageRadio(_("Theme default"), nil, cfg.mode == "theme", function()
                apply({ mode = "theme", image = "" })
            end, _("Background"))
            -- With a picture chosen, a shape only reshapes it.
            for _i, shape in ipairs(Skin.SHAPES) do
                if shape.id ~= "circle" or kind == "app" then
                    local active = (cfg.mode == "shape" or cfg.mode == "image") and cfg.shape == shape.id
                    rows[#rows + 1] = pageRadio(_(shape.title), nil, active, function()
                        apply({ mode = cfg.mode == "image" and "image" or "shape", shape = shape.id })
                    end, _("Background"))
                end
            end
            local has_image = cfg.mode == "image" and type(cfg.image) == "string" and cfg.image ~= ""
            rows[#rows + 1] = pageRadio(_("Choose picture…"), has_image and cfg.image or nil, has_image, function()
                AppDockFileChooser.pick{
                    title = _("Choose picture"),
                    hint = _("PNG, JPG, GIF, WEBP or SVG"),
                    path = has_image and cfg.image or nil,
                    extensions = AppDockFileChooser.IMAGES,
                    on_select = function(path)
                        local Wallpaper = require("appdock_wallpaper")
                        if not Wallpaper.isValidPath(path) then
                            self:showSettingsNotice(_("Choose a PNG, JPG, GIF, WebP or SVG picture."))
                            return
                        end
                        self.appdock:setSkin({ [kind] = { mode = "image", image = path } })
                        context.requestRebuild("ui")
                    end,
                }
            end, _("Background"))
            if has_image then
                local dim = tonumber(cfg.dim)
                if dim == nil then dim = kind == "app" and 25 or 35 end
                rows[#rows + 1] = pageAction(_("Fade picture towards card color"), nil, function()
                    local nxt = 0
                    for _i, step in ipairs(Skin.DIM_STEPS) do
                        if step > dim then nxt = step; break end
                    end
                    apply({ dim = nxt })
                end, _("Picture"), string.format("%d%%", dim))
                rows[#rows + 1] = pageAction(_("Remove picture"), nil, function()
                    apply({ mode = "shape", image = "" })
                end, _("Picture"))
            end
            return rows
        end,
    })
end

function DAppManager:showWallpaperEditor(instance, context)
    local wallpaper = self.appdock.settings.wallpaper
    local current = wallpaper and wallpaper.path
    AppDockFileChooser.pick{
        title = _("Homescreen background image"),
        hint = _("PNG, JPG, GIF, WEBP or SVG · stays on this device"),
        path = current,
        extensions = AppDockFileChooser.IMAGES,
        allow_clear = true, clear_text = _("Disable"),
        on_clear = function()
            self.appdock:setWallpaper(nil, false)
            context.requestRebuild("ui")
        end,
        on_select = function(path)
            local enabled = self.appdock:setWallpaper(path, true)
            if not enabled then self:showSettingsNotice(_("Choose an existing PNG, JPG, GIF, WEBP or SVG file.")) end
            context.requestRebuild("ui")
        end,
    }
end

function DAppManager:showLockscreenSecretDialog(instance, context, method)
    local dialog
    dialog = InputDialog:new{
        title = method == "pattern" and _("Set AppDock pattern") or _("Set AppDock PIN"),
        description = method == "pattern" and _("Use 4 to 9 different digits from 1 to 9. Tap these points on the lockscreen in the same order.") or _("Choose a 4–32 digit AppDock PIN."),
        input_hint = method == "pattern" and _("Example: 1258") or _("PIN"),
        input = "",
        input_type = "number",
        buttons = { {
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local secret = dialog:getInputText() or ""
                if method == "pattern" then
                    local unique = {}
                    for digit in secret:gmatch(".") do unique[digit] = (unique[digit] or 0) + 1 end
                    for point, count in pairs(unique) do if count > 1 then UIManager:close(dialog); self:showSettingsNotice(_("A pattern cannot repeat a point.")); return end end
                    if secret:match("[^1-9]") then UIManager:close(dialog); self:showSettingsNotice(_("Patterns use only points 1–9.")); return end
                end
                local ok = self.appdock:setLockscreen(method, secret)
                UIManager:close(dialog)
                if not ok then self:showSettingsNotice(_("Use between 4 and 32 characters.")) end
                context.requestRebuild("ui")
            end },
        } },
    }
    AppDockKeyboard.attach(dialog, { secure = true })
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function DAppManager:showLockscreenNameDialog(instance, context)
    local lockscreen = self.appdock.settings.lockscreen
    local dialog
    dialog = InputDialog:new{
        title = _("Lockscreen name"),
        description = _("Optional local display name. It is shown only on the AppDock lockscreen."),
        input_hint = _("Name (optional)"),
        input = lockscreen.profile_name or "",
        buttons = { {
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                self.appdock:setLockscreenProfile(dialog:getInputText() or "", lockscreen.profile_image_path)
                UIManager:close(dialog)
                context.requestRebuild("ui")
            end },
        } },
    }
    AppDockKeyboard.attach(dialog)
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function DAppManager:showLockscreenProfileImageDialog(instance, context)
    local manager = self
    local lockscreen = self.appdock.settings.lockscreen
    AppDockFileChooser.pick{
        title = _("Lockscreen profile image"),
        hint = _("PNG, JPG, GIF, WEBP or SVG · stays on this device"),
        path = lockscreen.profile_image_path,
        extensions = AppDockFileChooser.IMAGES,
        allow_clear = (lockscreen.profile_image_path or "") ~= "",
        clear_text = _("Clear image"),
        on_clear = function()
            manager.appdock:setLockscreenProfile(lockscreen.profile_name, "")
            context.requestRebuild("ui")
        end,
        on_select = function(path)
            local saved = manager.appdock:setLockscreenProfile(lockscreen.profile_name, path or "")
            if not saved then manager:showSettingsNotice(_("Choose an existing local PNG, JPG, GIF, WEBP or SVG file.")) end
            context.requestRebuild("ui")
        end,
    }
end


function DAppManager:showLockscreenMethodDialog(instance, context)
    self:openSettingsPage(instance, context, {
        title = _("Unlock method"),
        note = _("Always on. Swiping up is the minimum. This protects AppDock only, not device storage."),
        rows = function()
            local lockscreen = self.appdock.settings.lockscreen
            return {
                pageRadio(_("Swipe up only"), nil, lockscreen.method == "swipe", function()
                    self.appdock:setLockscreen("swipe")
                    context.requestRebuild("ui")
                end),
                pageRadio(_("PIN"), nil, lockscreen.method == "pin", function()
                    self:showLockscreenSecretDialog(instance, context, "pin")
                end),
                pageRadio(_("Pattern"), nil, lockscreen.method == "pattern", function()
                    self:showLockscreenSecretDialog(instance, context, "pattern")
                end),
            }
        end,
    })
end

-- Lockscreen clock styles (9.8.0).
local LOCKSCREEN_CLOCK_STYLES = {
    { id = "standard", title = function() return _("Standard") end },
    { id = "glass", title = function() return _("Liquid Glass") end },
    { id = "color", title = function() return _("Color (2 lines)") end },
}

function DAppManager:lockscreenClockStyleTitle(style)
    for _i, entry in ipairs(LOCKSCREEN_CLOCK_STYLES) do
        if entry.id == style then return entry.title() end
    end
    return LOCKSCREEN_CLOCK_STYLES[1].title()
end


function DAppManager:showLockscreenClockStyleDialog(instance, context)
    self:openSettingsPage(instance, context, {
        title = _("Clock style"),
        note = _("How the time looks on the lockscreen."),
        rows = function()
            local current = self.appdock.settings.lockscreen.clock_style or "standard"
            local rows = {}
            for _i, entry in ipairs(LOCKSCREEN_CLOCK_STYLES) do
                rows[#rows + 1] = pageRadio(entry.title(), nil, current == entry.id, function()
                    self.appdock:setLockscreenClockStyle(entry.id)
                    context.requestRebuild("ui")
                end)
            end
            return rows
        end,
    })
end

-- Standby while charging (9.9.0).
local STANDBY_MODES = {
    { id = "ask", title = function() return _("Ask when charging") end },
    { id = "auto", title = function() return _("Start automatically") end },
    { id = "off", title = function() return _("Off") end },
}

function DAppManager:standbyModeTitle()
    local mode = self.appdock.getStandbyMode and self.appdock:getStandbyMode() or "ask"
    for _i, entry in ipairs(STANDBY_MODES) do
        if entry.id == mode then return entry.title() end
    end
    return STANDBY_MODES[1].title()
end


function DAppManager:showStandbyDialog(instance, context)
    self:openSettingsPage(instance, context, {
        title = _("Standby while charging"),
        note = _("The lockscreen look with a very large clock. Tap the screen to leave."),
        rows = function()
            local current = self.appdock:getStandbyMode()
            local rows = {}
            for _i, entry in ipairs(STANDBY_MODES) do
                rows[#rows + 1] = pageRadio(entry.title(), nil, current == entry.id, function()
                    self.appdock:setStandbyMode(entry.id)
                    context.requestRebuild("ui")
                end)
            end
            rows[#rows + 1] = pageAction(_("Start standby now"), nil, function()
                UIManager:nextTick(function() self.appdock:showStandby() end)
            end, _("Now"))
            return rows
        end,
    })
end

function DAppManager:showLockscreenEditor(instance, context)
    local lockscreen = self.appdock.settings.lockscreen
    local dialog
    dialog = ButtonDialog:new{
        title = _("AppDock lockscreen") .. "\n" .. _("Always on. Swiping up is the minimum. This protects AppDock only, not device storage."),
        buttons = {
            { { radio = true, checked = (lockscreen.method == "swipe") and true or false, text = _("Swipe up only"), callback = function() self.appdock:setLockscreen("swipe"); UIManager:close(dialog); context.requestRebuild("ui") end } },
            { { radio = true, checked = (lockscreen.method == "pin") and true or false, text = _("PIN"), callback = function() UIManager:close(dialog); self:showLockscreenSecretDialog(instance, context, "pin") end } },
            { { radio = true, checked = (lockscreen.method == "pattern") and true or false, text = _("Pattern"), callback = function() UIManager:close(dialog); self:showLockscreenSecretDialog(instance, context, "pattern") end } },
            { { text = _("Name") .. ": " .. ((lockscreen.profile_name and lockscreen.profile_name ~= "") and lockscreen.profile_name or _("Not set")), callback = function() UIManager:close(dialog); self:showLockscreenNameDialog(instance, context) end } },
            { { text = lockscreen.profile_image_path and lockscreen.profile_image_path ~= "" and _("Change profile image") or _("Add profile image"), callback = function() UIManager:close(dialog); self:showLockscreenProfileImageDialog(instance, context) end } },
            { { text = _("Cancel"), callback = function() UIManager:close(dialog) end } },
        },
    }
    UIManager:show(dialog)
end

function DAppManager:showManualAppSpacingDialog(instance, context)
    if self.appdock.settings.beta.manual_app_spacing ~= true then
        self:showSettingsNotice(_("Enable manual app spacing in Beta features first."))
        return
    end
    local dialog
    dialog = InputDialog:new{
        title = _("Manual app spacing"),
        description = _("Choose a value from 8 to 200 pixels. This controls the distance between homescreen apps."),
        input_hint = _("8–200"), input_type = "number", input = tostring(self.appdock.settings.layout.app_spacing or 16),
        buttons = { {
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local value = tonumber(dialog:getInputText() or "")
                UIManager:close(dialog)
                if not value or value < 8 or value > 200 then
                    self:showSettingsNotice(_("Enter a whole number from 8 to 200."))
                    return
                end
                self.appdock:setLauncherLayout({ app_spacing = math.floor(value) })
                context.requestRebuild("ui")
            end },
        } },
    }
    AppDockKeyboard.attach(dialog)
    UIManager:show(dialog); dialog:onShowKeyboard()
end

function DAppManager:showPluginLogoPathDialog(instance, context, app)
    AppDockFileChooser.pick{
        title = _("Plugin logo") .. " · " .. tostring(app.title or ""),
        hint = _("PNG, JPG, GIF, WEBP or SVG · used only for this plugin tile"),
        path = app.custom_logo_path,
        extensions = AppDockFileChooser.IMAGES,
        allow_clear = (app.custom_logo_path or "") ~= "",
        clear_text = _("Clear logo"),
        on_clear = function()
            self.appdock:setPluginLogo(app.id, nil)
            context.requestRebuild("ui")
        end,
        on_select = function(path)
            local saved = self.appdock:setPluginLogo(app.id, path or "")
            if not saved then self:showSettingsNotice(_("Choose an existing local PNG, JPG, GIF, WEBP or SVG file.")) end
            context.requestRebuild("ui")
        end,
    }
end


function DAppManager:showPluginLogoEditor(instance, context)
    if self.appdock.settings.beta.plugin_custom_logos ~= true then
        self:showSettingsNotice(_("Enable custom plugin logos in Beta features first."))
        return
    end
    if #self.appdock:getPluginApps() == 0 then
        self:showSettingsNotice(_("No compatible non-DApp plugin tiles are currently available."))
        return
    end
    self:openSettingsPage(instance, context, {
        title = _("Custom plugin logos"),
        rows = function()
            local rows = {}
            for _i, app in ipairs(self.appdock:getPluginApps()) do
                rows[#rows + 1] = pageAction(app.title, nil, function()
                    self:showPluginLogoPathDialog(instance, context, app)
                end, _("Plugins"), app.custom_logo_path and "✓" or nil)
            end
            return rows
        end,
    })
end


function DAppManager:showBetaFeatures(instance, context)
    local function toggle(key)
        self.appdock:setBetaOption(key, not self.appdock.settings.beta[key])
        context.requestRebuild("ui")
    end
    self:openSettingsPage(instance, context, {
        title = _("Beta features"),
        rows = function()
            local beta = self.appdock.settings.beta
            return {
                pageCheck(_("Run plugin tiles in AppDock hosts (Beta · no split screen)"), nil, beta.plugin_dapp_host,
                    function() toggle("plugin_dapp_host") end, _("Windows & plugins")),
                pageCheck(_("Open apps as movable, resizable windows"), nil, beta.windows,
                    function() toggle("windows") end, _("Windows & plugins")),
                pageCheck(_("Window Mode: 8-color dither (faster)"), nil, beta.windows_dither,
                    function() toggle("windows_dither") end, _("Windows & plugins")),
                pageCheck(_("Plugin windows: use AppDock theme colors"), nil, beta.plugin_theme_colors ~= false, function()
                    self.appdock:setBetaOption("plugin_theme_colors", beta.plugin_theme_colors == false)
                    context.requestRebuild("ui")
                end, _("Windows & plugins")),
                pageCheck(_("Custom logos for non-DApp plugins"), nil, beta.plugin_custom_logos,
                    function() toggle("plugin_custom_logos") end, _("Windows & plugins")),
                pageCheck(_("Manual app spacing"), nil, beta.manual_app_spacing,
                    function() toggle("manual_app_spacing") end, _("Layout")),
            }
        end,
    })
end


function DAppManager:showControlCenterEditor(instance, context)
    local labels = {
        wifi = _("Wi-Fi"), night = _("Night mode"), refresh = _("Refresh"), edit = _("Edit apps"),
        rotate = _("Rotate"), autorotate = _("Auto-rotate"),
        sleep = _("Sleep"), power_saving = _("Save power"), wallpaper = _("Background image"),
    }
    self:openSettingsPage(instance, context, {
        title = _("Control center tiles"),
        rows = function()
            local current = {}
            for _i, tile_id in ipairs(self.appdock:getQuickSettingsTiles()) do current[tile_id] = true end
            local rows = {}
            for _i, tile_id in ipairs({ "wifi", "night", "refresh", "edit", "rotate", "autorotate", "sleep", "power_saving", "wallpaper" }) do
                rows[#rows + 1] = pageCheck(labels[tile_id], nil, current[tile_id] == true, function()
                    self.appdock:setQuickTileEnabled(tile_id, not current[tile_id])
                    context.requestRebuild("ui")
                end)
            end
            return rows
        end,
    })
end

function DAppManager:showSettingsSearch(instance, context)
    local dialog
    dialog = InputDialog:new{
        title = _("Search settings"),
        description = _("Search AppDock settings by name or description."),
        input_hint = _("e.g. brightness, theme, Wi-Fi"),
        input = instance.settings_query or "",
        buttons = {
            {
                { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
                { text = _("Clear"), callback = function()
                    instance.settings_query = nil
                    UIManager:close(dialog)
                    context.requestRebuild("ui")
                end },
                { text = _("Search"), is_enter_default = true, callback = function()
                    local value = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                    instance.settings_query = value ~= "" and value or nil
                    UIManager:close(dialog)
                    context.requestRebuild("ui")
                end },
            },
        },
    }
    AppDockKeyboard.attach(dialog)
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end


function DAppManager:showDAppPermissions(instance, context)
    local function eligibleApps()
        local eligible = {}
        for id, definition in pairs(self.definitions) do
            if definition.backgroundTick or definition.onAutostart then
                eligible[#eligible + 1] = { id = id, definition = definition }
            end
        end
        table.sort(eligible, function(left, right) return left.definition.title:lower() < right.definition.title:lower() end)
        return eligible
    end
    if #eligibleApps() == 0 then
        self:showSettingsNotice(_("No installed DApp currently declares a background or autostart capability."))
        return
    end
    local list_page
    local function openEntry(entry)
        self:openSettingsPage(instance, context, {
            title = entry.definition.title,
            parent = list_page,
            note = _("Permissions apply only while KOReader is running."),
            rows = function()
                local permissions = self.appdock:getDAppPermissions(entry.id)
                return {
                    pageCheck(_("Run in background for notifications"), nil, permissions.background, function()
                        self.appdock:setDAppPermission(entry.id, "background", not permissions.background)
                        context.requestRebuild("ui")
                    end, nil, entry.definition.backgroundTick == nil),
                    pageCheck(_("Start automatically"), nil, permissions.autostart, function()
                        self.appdock:setDAppPermission(entry.id, "autostart", not permissions.autostart)
                        context.requestRebuild("ui")
                    end, nil, entry.definition.onAutostart == nil),
                }
            end,
        })
    end
    list_page = {
        title = _("DApp permissions"),
        rows = function()
            local rows = {}
            for _i, entry in ipairs(eligibleApps()) do
                local permissions = self.appdock:getDAppPermissions(entry.id)
                local status = (permissions.background and _("background") or _("no background")) .. " · "
                    .. (permissions.autostart and _("autostart") or _("manual"))
                rows[#rows + 1] = pageAction(entry.definition.title, status, function() openEntry(entry) end, _("Apps"))
            end
            return rows
        end,
    }
    self:openSettingsPage(instance, context, list_page)
end

function DAppManager:showCustomThemeNameDialog(instance, context)
    local dialog
    dialog = InputDialog:new{
        title = _("New AppDock theme"),
        input_hint = _("Theme name"),
        input = "",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Next"),
                    is_enter_default = true,
                    callback = function()
                        local title = dialog:getInputText()
                        UIManager:close(dialog)
                        self:showCustomThemeColorDialog(instance, context, title)
                    end,
                },
            },
        },
    }
    AppDockKeyboard.attach(dialog)
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function DAppManager:showCustomThemeColorDialog(instance, context, title)
    local dialog
    dialog = InputDialog:new{
        title = _("Theme accent color"),
        description = _("Enter a six-digit color such as #4F8CC9."),
        input_hint = _("#RRGGBB"),
        input = "#4F8CC9",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local id = self.appdock:createCustomTheme(title, dialog:getInputText())
                        UIManager:close(dialog)
                        if not id then
                            self:showSettingsNotice(_("Enter both a theme name and a valid six-digit color."))
                            return
                        end
                        context.requestRebuild("ui")
                    end,
                },
            },
        },
    }
    AppDockKeyboard.attach(dialog)
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function DAppManager:_buildClockPane(instance, context)
    local pane = WidgetContainer:new{
        dimen = Geom:new{ w = context.dimen.w, h = context.dimen.h },
    }
    local diameter = math.floor(math.min(context.dimen.w - scale(44), context.dimen.h * 0.67))
    local clock_x = math.floor((context.dimen.w - diameter) / 2)
    local clock_y = scale(24)
    local face = FrameContainer:new{
        width = diameter,
        height = diameter,
        padding = 0,
        bordersize = scale(2),
        radius = math.floor(diameter / 2),
        background = PALETTE.surface,
        color = PALETTE.outline,
        ClockFace:new{ dimen = Geom:new{ w = diameter, h = diameter } },
    }
    pane[1] = OverlapGroup:new{
        dimen = pane.dimen,
        allow_mirroring = false,
        face,
        TextWidget:new{
            text = os.date("%H:%M"),
            face = Font:getFace("cfont", scale(25)),
            fgcolor = PALETTE.on_surface,
            bold = true,
            overlap_offset = { math.floor((context.dimen.w - scale(85)) / 2), clock_y + diameter + scale(14) },
        },
        TextWidget:new{
            text = os.date("%A, %d %B"),
            face = Font:getFace("smallinfofont", scale(14)),
            fgcolor = PALETTE.on_variant,
            overlap_offset = { math.floor((context.dimen.w - scale(150)) / 2), clock_y + diameter + scale(47) },
        },
    }
    face.overlap_offset = { clock_x, clock_y }

    function pane:onDeactivate()
        if self._tick then UIManager:unschedule(self._tick) end
    end
    pane._tick = function()
        if context.manager.active_host == context.host then
            context.requestRebuild("fast")
        end
    end
    local seconds = tonumber(os.date("%S")) or 0
    UIManager:scheduleIn(math.max(1, 60 - seconds), pane._tick)
    return pane
end

function DAppManager:_buildHelpPane(instance, context)
    return self.help:buildPane(instance, context)
end

function DAppManager:_collectSettingsData(instance, context)
    local categories = {
        { id = "network", title = _("Network"), subtitle = _("Connections"), logo = "network" },
        { id = "display", title = _("Display"), subtitle = _("Light and theme"), logo = "display" },
        { id = "homescreen", title = HomescreenType and HomescreenType.t(self.appdock, "cat_title") or _("Homescreen"),
            subtitle = HomescreenType and HomescreenType.t(self.appdock, "cat_sub") or _("Layout"), logo = "appdock" },
        { id = "lockscreen", title = _("Lockscreen"), subtitle = _("Unlock, profile, clock"), logo = "settings" },
        { id = "dockai", title = _("DockAI"), subtitle = _("Limits and API keys"), logo = "dockai" },
        { id = "hardware", title = _("Hardware"), subtitle = _("Screen, sound and keys"), logo = "settings" },
        { id = "storage", title = _("Storage"), subtitle = _("Space usage"), logo = "file_manager" },
        { id = "health", title = Health and Health.t(self.appdock, "cat_title") or _("Health & reading"),
            subtitle = Health and Health.t(self.appdock, "cat_sub") or _("Eyes, statistics, breaks"), logo = "timer" },
        { id = "features", title = Features and Features.t(self.appdock, "cat_title") or _("Features"),
            subtitle = Features and Features.t(self.appdock, "cat_sub") or _("Shelf, focus mode, pet"), logo = "bookmark" },
        { id = "simple", title = _("Simple Mode"), subtitle = _("Focus mode"), logo = "appdock" },
        { id = "other", title = _("Other"), subtitle = _("AppDock"), logo = "settings" },
    }
    local requested_category = instance.settings_category
    -- Remembered so choices from other modules can open a sub page here.
    self._settings_instance, self._settings_context = instance, context
    local wifi_on, wifi_available = self:_wifiState()
    local selected_theme_id, selected_theme = Theme.resolveDefinition(self.appdock.settings)
    local selected_theme_title = selected_theme.title or selected_theme_id
    local active_design = self.appdock:getActiveDesign()
    local theme_settings = self.appdock.settings.theme or {}
    local night_mode = theme_settings.night_mode == true
    for _i, category in ipairs(categories) do
        if category.id == "network" then category.value = wifi_on and _("On") or _("Off")
        elseif category.id == "display" then category.value = night_mode and _("Dark") or _("Light") end
    end
    local wallpaper_settings = self.appdock.settings.wallpaper or { enabled = false, path = "" }
    local beta_settings = self.appdock.settings.beta or { black_borders = false, keep_wallpaper_original_in_night = false }
    local lockscreen_settings = self.appdock.settings.lockscreen or { enabled = true, method = "swipe" }
    local workspace_settings = self.appdock.settings.workspace or { restore_enabled = false, session = nil }
    local accessibility_settings = self.appdock.settings.accessibility or { text_scale = 1, high_contrast = false }
    local tbs_status = self.appdock.getTBSAccountStatus and self.appdock:getTBSAccountStatus() or { signed_in = false }
    local refresh_interval = type(self.appdock.getRefreshInterval) == "function" and self.appdock:getRefreshInterval() or 60
    local rows_by_category = {
        network = {
            {
                id = "wifi",
                title = _("Wi-Fi"),
                subtitle = wifi_available and _("Internet connection") or _("Unavailable"),
                enabled = wifi_on,
                callback = function() self:toggleWifiFromSettings(context) end,
            },
        },
        display = {
            {
                id = "brightness",
                title = _("Brightness & warmth"),
                subtitle = _("Open native light controls"),
                show_state = false,
                callback = function() self:showFrontlightSettings() end,
            },
            {
                id = "volume",
                title = _("Volume"),
                subtitle = string.format(_("System audio · %d%%"), tonumber(self.appdock.settings.volume_percent) or 100),
                show_state = false,
                callback = function() self:showVolumeSettings() end,
            },
            {
                id = "inkui_manager",
                title = _("InkUI Manager"),
                subtitle = selected_theme_title .. " · " .. _("Themes, wallpaper, logos, effects"),
                show_state = false,
                callback = function() self:activate("inkui_manager", nil) end,
            },
            {
                id = "gestures",
                title = _("Gesture navigation"),
                subtitle = self.appdock.getNavigationMode and self.appdock:getNavigationMode() == "gestures"
                    and _("Swipe from the sides: Back · fast up: Home · slow up: Open apps")
                    or _("Off · Back, Home and Open apps buttons at the bottom"),
                enabled = self.appdock.getNavigationMode and self.appdock:getNavigationMode() == "gestures" or false,
                callback = function()
                    local gestures = self.appdock:getNavigationMode() == "gestures"
                    self.appdock:setNavigationMode(gestures and "buttons" or "gestures")
                    context.requestRebuild("ui")
                end,
            },
            {
                id = "autorotate",
                title = _("Auto-rotate"),
                subtitle = not (self.appdock.hasRotationSensor and self.appdock:hasRotationSensor())
                    and _("Unavailable · this device has no rotation sensor")
                    or (self.appdock:isAutoRotateEnabled()
                        and _("On · AppDock turns with the rotation sensor")
                        or _("Off · rotate manually with the Rotate tile")),
                enabled = (self.appdock.hasRotationSensor and self.appdock:hasRotationSensor() and self.appdock:isAutoRotateEnabled()) or false,
                callback = function()
                    if not (self.appdock.hasRotationSensor and self.appdock:hasRotationSensor()) then
                        self:showSettingsNotice(_("This device has no rotation sensor. Use the Rotate tile in the Control center instead."))
                        return
                    end
                    self.appdock:setAutoRotate(not self.appdock:isAutoRotateEnabled())
                    context.requestRebuild("ui")
                end,
            },
            {
                id = "accessibility",
                title = _("Text & contrast"),
                subtitle = string.format(_("%d%% text · %s contrast"), math.floor((accessibility_settings.text_scale or 1) * 100 + .5), accessibility_settings.high_contrast and _("high") or _("standard")),
                show_state = false,
                callback = function() self:showAccessibilityEditor(instance, context) end,
            },
            {
                id = "screen_dpi",
                title = _("Screen DPI"),
                subtitle = dpiSummary() .. " · " .. _("Applies after restart"),
                show_state = false,
                callback = function() self:showScreenDpi() end,
            },
            {
                id = "refresh",
                title = _("Refresh"),
                subtitle = string.format(_("%s · periodic full redraw"), refresh_interval % 60 == 0 and string.format(_("Every %d min"), refresh_interval / 60) or string.format(_("Every %d sec"), refresh_interval)),
                show_state = false,
                callback = function() self:showRefreshSettings() end,
            },
            {
                id = "plugin_logos",
                title = _("Custom plugin logos"),
                subtitle = beta_settings.plugin_custom_logos and _("Choose a local logo for a non-DApp plugin") or _("Enable in Beta features first"),
                show_state = false,
                callback = function() self:showPluginLogoEditor(instance, context) end,
            },
            {
                id = "beta",
                title = _("Beta features"),
                subtitle = (beta_settings.windows and _("windows") or _("full screen")) .. " · " .. (beta_settings.manual_app_spacing and _("manual spacing") or _("fixed spacing")) .. " · " .. (beta_settings.plugin_custom_logos and _("plugin logos") or _("standard logos")),
                show_state = false,
                callback = function() self:showBetaFeatures(instance, context) end,
            },
        },
        storage = {
            {
                id = "integrity",
                title = _("Storage & integrity"),
                subtitle = _("Calculating local AppDock data"),
                show_state = false,
                callback = function() self:showIntegrityStatus() end,
            },
            {
                id = "tbs",
                title = _("TBS Account & cloud sync"),
                subtitle = tbs_status.signed_in
                    and string.format(_("Connected · %d queued Store item(s) · settings backup"), tbs_status.pending_installation_count or 0)
                    or _("Optional cloud backup · restore on another reader"),
                show_state = false,
                callback = function()
                    if self.appdock.showTBSAccount then self.appdock:showTBSAccount(instance, context) end
                end,
            },
            {
                id = "backup",
                title = _("Backup & migration"),
                subtitle = _("Move local settings over Wi-Fi · TBS credentials stay private"),
                show_state = false,
                callback = function() self:showTransferMenu(instance, context) end,
            },
        },
        simple = {
            {
                id = "simple_home",
                title = _("Simple homescreen"),
                subtitle = _("Apps only · 4×3 grid"),
                enabled = self.appdock:isSimpleModeEnabled("homescreen"),
                callback = function()
                    self.appdock:setSimpleModeOption("homescreen", not self.appdock:isSimpleModeEnabled("homescreen"))
                    context.requestRebuild("ui")
                end,
            },
            {
                id = "simple_quick",
                title = _("Simple quick settings"),
                subtitle = _("Wi-Fi, Night, Save power, brightness"),
                enabled = self.appdock:isSimpleModeEnabled("quick_settings"),
                callback = function()
                    self.appdock:setSimpleModeOption("quick_settings", not self.appdock:isSimpleModeEnabled("quick_settings"))
                    context.requestRebuild("ui")
                end,
            },
            {
                id = "simple_find",
                title = _("Quick find"),
                subtitle = _("Settings, files, reading, browser"),
                enabled = self.appdock:isSimpleModeEnabled("focus_apps"),
                callback = function()
                    self.appdock:setSimpleModeOption("focus_apps", not self.appdock:isSimpleModeEnabled("focus_apps"))
                    context.requestRebuild("ui")
                end,
            },
        },
        other = {
            {
                id = "sleepscreen",
                title = _("Sleep screen"),
                subtitle = self.appdock.settings.sleepscreen_enabled and _("Show AppDock screen when entering sleep") or _("Use the standard KOReader sleep screen"),
                enabled = self.appdock.settings.sleepscreen_enabled,
                callback = function()
                    self.appdock:setSleepScreenEnabled(not self.appdock.settings.sleepscreen_enabled)
                    context.requestRebuild("ui")
                end,
            },
            {
                id = "sleep_editor",
                title = _("Sleepscreen editor"),
                subtitle = _("Create a preset with live preview · more in AppStore → Sleepscreens"),
                show_state = false,
                callback = function()
                    local Presets = requireAppDockModule("appdock_sleepscreen_presets")
                    local Editor = requireAppDockModule("appdock_sleepscreen_editor")
                    if not Presets or not Editor or not Editor.show then
                        UIManager:show(InfoMessage:new{ text = _("Sleepscreen editor modules are unavailable.") })
                        return
                    end
                    Editor.show(self.appdock, context, Presets.getActive(self.appdock))
                end,
            },
            {
                id = "setup_wizard",
                title = _("Setup Wizard"),
                subtitle = _("Guided setup for appearance and local options"),
                show_state = false,
                callback = function()
                    -- Go through AppDock so Settings and other callers share
                    -- the same guarded entry point. Keep the direct route as a
                    -- compatibility fallback for an older paired main.lua.
                    if self.appdock and type(self.appdock.showSetupAssistant) == "function" then
                        return self.appdock:showSetupAssistant(instance, context)
                    end
                    return self:showSetupAssistant(instance, context, false)
                end,
            },
            {
                id = "first_setup",
                title = _("First-time setup"),
                subtitle = _("Run the welcome setup again (language, theme, device, TBS account)"),
                show_state = false,
                callback = function()
                    if self.appdock and type(self.appdock.showSetup) == "function" then
                        self.appdock:showSetup(function() context.requestRebuild("ui") end, { rerun = true })
                    end
                end,
            },
            {
                id = "update_notice",
                title = _("Update notice"),
                subtitle = (self.appdock.shouldShowUpdateDialog and self.appdock:shouldShowUpdateDialog())
                    and _("Shown whenever AppDock starts") or _("Hidden for this AppDock version"),
                show_state = false,
                callback = function()
                    if self.appdock.shouldShowUpdateDialog and self.appdock:shouldShowUpdateDialog() then
                        self:showFeatureDialog()
                    elseif self.appdock.resetUpdateDialog then
                        self.appdock:resetUpdateDialog()
                        context.requestRebuild("ui")
                    end
                end,
            },
            {
                id = "control_center",
                title = _("Control center"),
                subtitle = _("Choose quick setting tiles"),
                show_state = false,
                callback = function() self:showControlCenterEditor(instance, context) end,
            },
            {
                id = "permissions",
                title = _("DApp permissions"),
                subtitle = _("Background and automatic start"),
                show_state = false,
                callback = function() self:showDAppPermissions(instance, context) end,
            },
            {
                id = "arrange",
                title = _("Arrange apps & widgets"),
                subtitle = _("Order shown on the homescreen"),
                show_state = false,
                callback = function() self:showArrangementEditor(instance, context) end,
            },
            {
                id = "about",
                title = _("About AppDock"),
                subtitle = string.format(_("Version %s · AppDock overview"), self.appdock.getRelease and self.appdock:getRelease() or "8.2.18"),
                show_state = false,
                callback = function()
                    local release = self.appdock.getRelease and self.appdock:getRelease() or "8.2.18"
                    self:showSettingsNotice(string.format(_("AppDock %s\n\nAn E-Ink-friendly homescreen and app manager for KOReader. Settings and TBS account status are available locally; app shortcuts can be managed without disabling KOReader plugins."), release))
                end,
            },
            {
                id = "ui_language",
                title = _("UI language"),
                subtitle = (G_reader_settings:readSetting("language") == "de") and _("German · restart required") or _("English · restart required"),
                show_state = false,
                callback = function() self:showLanguageSelector(context) end,
            },
            {
                id = "keyboard_language",
                title = _("Keyboard language"),
                subtitle = (self.appdock.getKeyboardLanguage and self.appdock:getKeyboardLanguage() == "de") and _("German suggestions")
                    or (self.appdock.getKeyboardLanguage and self.appdock:getKeyboardLanguage() == "en") and _("English suggestions")
                    or _("Automatic · follows UI language"),
                show_state = false,
                callback = function() self:showKeyboardLanguageSelector(context) end,
            },
            {
                id = "keyboard",
                title = _("AppDock keyboard"),
                subtitle = (not self.appdock.getKeyboardEnabled or self.appdock:getKeyboardEnabled())
                    and _("Enabled · AppDock keyboard") or _("Disabled · use KOReader keyboard"),
                enabled = not self.appdock.getKeyboardEnabled or self.appdock:getKeyboardEnabled(),
                callback = function()
                    local currently_enabled = not self.appdock.getKeyboardEnabled or self.appdock:getKeyboardEnabled()
                    if currently_enabled then
                        local confirmation = ConfirmBox:new{
                            title = _("Disable AppDock keyboard?"),
                            text = _("Disable the AppDock keyboard and use the KOReader keyboard instead?"),
                            ok_text = _("Disable"),
                            cancel_text = _("Cancel"),
                            ok_callback = function()
                                if self.appdock.setKeyboardEnabled then self.appdock:setKeyboardEnabled(false) end
                                if context.requestRebuild then context.requestRebuild("ui") end
                            end,
                        }
                        UIManager:show(confirmation)
                    else
                        if self.appdock.setKeyboardEnabled then self.appdock:setKeyboardEnabled(true) end
                        if context.requestRebuild then context.requestRebuild("ui") end
                    end
                end,
            },
            {
                id = "launch_start",
                title = _("Open AppDock on startup"),
                subtitle = self.appdock.settings.launch_on_start and _("Enabled") or _("Disabled"),
                enabled = self.appdock.settings.launch_on_start,
                callback = function()
                    self.appdock:setLaunchOnStart(not self.appdock.settings.launch_on_start)
                    context.requestRebuild("ui")
                end,
            },
            {
                id = "workspace",
                title = _("Local workspace"),
                subtitle = workspace_settings.restore_enabled and _("Restore permitted local apps") or _("Disabled · no session is restored"),
                enabled = workspace_settings.restore_enabled,
                callback = function() self:showWorkspaceEditor(instance, context) end,
            },
        },
    }
    -- DockAI (9.10.0): the user's daily/weekly allowance and the admin gate.
    local dockai_ok, dockai_rows = pcall(function() return self.dockai:settingsRows(context) end)
    rows_by_category.dockai = dockai_ok and dockai_rows or {}
    local hardware_ok, hardware_rows = pcall(function()
        return require("appdock_effects").hardwareRows(self.appdock, context)
    end)
    rows_by_category.hardware = hardware_ok and hardware_rows or {}
    for hardware_index, hardware_id in ipairs({ "hw_ripple", "hw_vibe" }) do
        if rows_by_category.hardware[hardware_index] then rows_by_category.hardware[hardware_index].id = hardware_id end
    end
    rows_by_category.health = Health and Health.settingsRows(self.appdock, context) or {}
    rows_by_category.features = Features and Features.settingsRows(self.appdock, context) or {}
    rows_by_category.homescreen = HomescreenType and HomescreenType.settingsRows(self.appdock, context) or {}
    -- Lockscreen (9.8.0): its own category with the former Lockscreen dialog
    -- split into rows, plus the clock style.
    local lockscreen_name = type(lockscreen_settings.profile_name) == "string" and lockscreen_settings.profile_name or ""
    local lockscreen_has_image = type(lockscreen_settings.profile_image_path) == "string" and lockscreen_settings.profile_image_path ~= ""
    rows_by_category.lockscreen = {
        {
            title = _("Unlock method"),
            subtitle = lockscreen_settings.method == "pin" and _("PIN") or lockscreen_settings.method == "pattern" and _("Pattern") or _("Swipe up only"),
            section = _("Unlock"),
            show_state = false,
            callback = function() self:showLockscreenMethodDialog(instance, context) end,
        },
        {
            title = _("Name"),
            subtitle = lockscreen_name ~= "" and lockscreen_name or _("Not set"),
            section = _("Profile"),
            show_state = false,
            callback = function() self:showLockscreenNameDialog(instance, context) end,
        },
        {
            title = _("Profile image"),
            subtitle = lockscreen_has_image and _("Change profile image") or _("Add profile image"),
            section = _("Profile"),
            show_state = false,
            callback = function() self:showLockscreenProfileImageDialog(instance, context) end,
        },
        {
            title = _("Clock style"),
            subtitle = self:lockscreenClockStyleTitle(lockscreen_settings.clock_style),
            section = _("Appearance"),
            show_state = false,
            callback = function() self:showLockscreenClockStyleDialog(instance, context) end,
        },
        {
            title = _("Standby while charging"),
            subtitle = self:standbyModeTitle(),
            section = _("Standby"),
            show_state = false,
            callback = function() self:showStandbyDialog(instance, context) end,
        },
    }

    table.insert(rows_by_category.network, {
        id = "bluetooth",
        title = _("Bluetooth"),
        subtitle = _("AppDock-eigene Bluetooth-Steuerung über Kobo-/BlueZ-D-Bus"),
        show_state = false,
        callback = function() self:showBluetoothSettings() end,
    })

    -- InkUI: rotation, refresh and volume are device hardware, not looks.
    do
        local moving = { volume = true, autorotate = true, refresh = true }
        local keep = {}
        for _i, row in ipairs(rows_by_category.display) do
            if row.id and moving[row.id] then table.insert(rows_by_category.hardware, row) else keep[#keep + 1] = row end
        end
        rows_by_category.display = keep
    end

    -- Android Settings uses labelled groups; preserve every existing action but
    -- attach a semantic icon and a compact section heading to each one.
    local category_by_id = {}
    for _, category in ipairs(categories) do category_by_id[category.id] = category end
    local display_sections = {
        _("Appearance"), _("Appearance"), _("Appearance"),
        _("Display & reading"), _("Display & reading"), _("Display & reading"), _("Display & reading"),
        _("Advanced"), _("Advanced"), _("Advanced"), _("Advanced"),
    }
    for category_id, category_rows in pairs(rows_by_category) do
        local category = category_by_id[category_id]
        for row_index, row in ipairs(category_rows) do
            row.icon = row.icon or (category and category.logo or "settings")
            row.section = row.section or (category_id == "display" and display_sections[row_index] or (category and category.subtitle or _("Settings")))
        end
    end


    -- Storage numbers are only measured while the Storage page is open.
    local storage_data
    if instance.settings_category == "storage" and not instance.settings_sub
        and not (type(instance.settings_query) == "string" and instance.settings_query:match("%S")) then
        local ok_storage, segments, total, files, dapps = pcall(collectStorageSegments, self.appdock, self)
        if ok_storage then
            storage_data = { segments = segments, total = total, files = files, dapps = dapps, human = humanSize }
        end
    end
    return {
        categories = categories, category_by_id = category_by_id, rows_by_category = rows_by_category,
        night_mode = night_mode, accessibility_settings = accessibility_settings, workspace_settings = workspace_settings,
        requested_category = requested_category, beta_settings = beta_settings, wallpaper_settings = wallpaper_settings,
        lockscreen_settings = lockscreen_settings, wifi_on = wifi_on, wifi_available = wifi_available,
        selected_theme_id = selected_theme_id, selected_theme = selected_theme, active_design = active_design,
        theme_settings = theme_settings, tbs_status = tbs_status, refresh_interval = refresh_interval,
        storage = storage_data,
        keyboard_enabled = not self.appdock.getKeyboardEnabled or self.appdock:getKeyboardEnabled(),
        integrity = instance.settings_category == "storage" and self:getIntegrityStatus() or nil,
    }
end

-- The InkUI Settings (appdock_inksettings.lua). The classic pane below stays as a
-- fallback in case the new module cannot load on a given KOReader build.
function DAppManager:_buildSettingsPane(instance, context)
    local data = self:_collectSettingsData(instance, context)
    local ok_module, InkSettings = pcall(requireAppDockModule, "appdock_inksettings")
    if ok_module and type(InkSettings) == "table" and type(InkSettings.build) == "function" then
        local ok_build, pane = pcall(InkSettings.build, self, instance, context, data)
        if ok_build and type(pane) == "table" then return pane end
        logger.warn("AppDock: InkUI settings failed, using the classic pane: " .. tostring(pane))
    else
        logger.warn("AppDock: InkUI settings unavailable: " .. tostring(InkSettings))
    end
    return self:_buildSettingsPaneLegacy(instance, context, data)
end

function DAppManager:_buildSettingsPaneLegacy(instance, context, data)
    local pane = WidgetContainer:new{
        dimen = Geom:new{ w = context.dimen.w, h = context.dimen.h },
    }
    local width, height = context.dimen.w, context.dimen.h
    -- The base rhythm remains compact for E-Ink. Content itself scrolls like
    -- Android Settings, so controls never need to become unreadably small.
    local margin, gap = scale(16), scale(14)
    local sidebar_width = math.min(scale(280), math.max(scale(116), math.floor(width * .36)))
    local content_x = margin + sidebar_width + gap
    local content_width = math.max(scale(96), width - content_x - margin)
    local row_height = math.max(scale(54), math.min(scale(68), math.floor(height * .095)))
    local categories, category_by_id, rows_by_category = data.categories, data.category_by_id, data.rows_by_category
    local night_mode, accessibility_settings, workspace_settings = data.night_mode, data.accessibility_settings, data.workspace_settings
    local beta_settings, wallpaper_settings, lockscreen_settings = data.beta_settings, data.wallpaper_settings, data.lockscreen_settings
    local wifi_on, wifi_available, selected_theme_id, selected_theme = data.wifi_on, data.wifi_available, data.selected_theme_id, data.selected_theme
    local active_design, theme_settings, tbs_status, refresh_interval = data.active_design, data.theme_settings, data.tbs_status, data.refresh_interval
    if not instance.settings_category or instance.settings_category == "home" or instance.settings_category == "more" then
        instance.settings_category = "network"
    end
    local requested_category = instance.settings_category
    local search_query = type(instance.settings_query) == "string" and instance.settings_query:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local normalized_query = search_query:lower()
    local selected_category, rows
    local sub_page = normalized_query == "" and instance.settings_sub or nil
    if normalized_query ~= "" then instance.settings_sub = nil end
    if normalized_query ~= "" then
        rows = {}
        for _, category in ipairs(categories) do
            for _, candidate in ipairs(rows_by_category[category.id] or {}) do
                local haystack = ((candidate.title or "") .. " " .. (candidate.subtitle or "")):lower()
                if haystack:find(normalized_query, 1, true) then
                    local copy = {}
                    for key, value in pairs(candidate) do copy[key] = value end
                    copy.section = category.title
                    copy.icon = category.logo
                    table.insert(rows, copy)
                end
            end
        end
        selected_category = { id = "search", title = _("Search results"), subtitle = string.format(_("Results for “%s”"), search_query), logo = "settings" }
    else
        selected_category = category_by_id[requested_category] or categories[1]
        rows = rows_by_category[selected_category.id] or {}
        if sub_page then
            local ok_rows, sub_rows = pcall(sub_page.rows)
            rows = ok_rows and type(sub_rows) == "table" and sub_rows or {}
            for _i, sub_row in ipairs(rows) do
                sub_row.section = sub_row.section or sub_page.title
            end
        end
    end

    local is_storage = selected_category.id == "storage" and not sub_page
    local show_preview = selected_category.id == "display" and not sub_page
    local storage_segments, storage_total, storage_file_count, storage_dapps
    if is_storage then
        local storage_ok
        storage_ok, storage_segments, storage_total, storage_file_count, storage_dapps = pcall(collectStorageSegments, self.appdock, self)
        if not storage_ok then
            storage_segments, storage_total, storage_file_count, storage_dapps = { { title = _("AppDock data scan unavailable"), bytes = 0 } }, 0, 0, {}
        end
        rows[1].subtitle = humanSize(storage_total) .. " · " .. tostring(storage_file_count) .. " files scanned"
    end

    local sidebar_title_height = scale(34)
    local search_height = scale(44)
    local sidebar_search_y = margin + sidebar_title_height + scale(12)
    local sidebar_list_y = sidebar_search_y + search_height + scale(18)
    local category_groups = { { "network" }, { "display", "homescreen", "lockscreen", "dockai", "hardware", "storage" }, { "health", "features" }, { "simple", "other" } }
    local group_gap = scale(16)
    local category_available = height - sidebar_list_y - margin - group_gap * (#category_groups - 1)
    local category_height = math.max(scale(40), math.min(scale(64), math.floor(category_available / #categories)))
    local preview_height = show_preview and math.max(scale(100), math.min(scale(132), math.floor(content_width * .40))) or 0
    local content_header_y = margin
    local content_caption_y = content_header_y + scale(40)
    local list_y = show_preview and (content_caption_y + preview_height + scale(10)) or (content_caption_y + scale(4))
    local list_height = math.max(scale(72), height - list_y - margin)

    local content = OverlapGroup:new{
        dimen = pane.dimen,
        allow_mirroring = false,
        FrameContainer:new{
            width = width, height = height, padding = 0, bordersize = 0,
            background = SP.background,
            emptySizedWidget(width, height),
        },
        TextWidget:new{
            text = _("Settings"), face = Font:getFace("cfont", Theme.adjustText(ACTIVE_APPDOCK, scale(28), scale(18))),
            fgcolor = SP.title, bold = true, max_width = sidebar_width, padding = 0,
            overlap_offset = { margin + scale(4), margin },
        },
        SettingsSearchBar:new{
            text = search_query ~= "" and search_query or _("Search settings"),
            width = sidebar_width, height = search_height,
            callback = function() self:showSettingsSearch(instance, context) end,
            overlap_offset = { margin, sidebar_search_y },
        },
        TextWidget:new{
            text = sub_page and sub_page.title or selected_category.title,
            face = Font:getFace("cfont", Theme.adjustText(ACTIVE_APPDOCK, scale(28), scale(18))),
            fgcolor = SP.title, bold = true, max_width = content_width - (sub_page and scale(48) or 0), padding = 0,
            overlap_offset = { content_x + scale(4) + (sub_page and scale(48) or 0), content_header_y },
        },
    }
    if sub_page then
        table.insert(content, SettingsBackButton:new{
            width = scale(48), height = scale(40),
            callback = function()
                instance.settings_sub = sub_page.parent
                context.requestRebuild("ui")
            end,
            overlap_offset = { content_x, content_header_y - scale(2) },
        })
    end
    local sidebar_cursor = sidebar_list_y
    for _g, group_ids in ipairs(category_groups) do
        local group_items = {}
        for _j, group_id in ipairs(group_ids) do
            if category_by_id[group_id] then table.insert(group_items, category_by_id[group_id]) end
        end
        if #group_items > 0 then
            local card = settingsCardFrame(sidebar_width, #group_items * category_height, math.floor(category_height / 2))
            card.overlap_offset = { margin, sidebar_cursor }
            table.insert(content, card)
            for item_index, category in ipairs(group_items) do
                table.insert(content, SettingsCategory:new{
                    title = category.title, logo = category.logo, value = category.value, category_id = category.id,
                    selected = normalized_query == "" and category.id == selected_category.id,
                    width = sidebar_width, height = category_height,
                    callback = function()
                        instance.settings_query = nil
                        instance.settings_sub = nil
                        instance.settings_category = category.id
                        context.requestRebuild("ui")
                    end,
                    overlap_offset = { margin, sidebar_cursor + (item_index - 1) * category_height },
                })
            end
            sidebar_cursor = sidebar_cursor + #group_items * category_height + group_gap
        end
    end
    if show_preview then
        table.insert(content, SettingsAppearancePreview:new{
            width = content_width, height = preview_height, night_mode = night_mode,
            callback = function() self:toggleNightMode(context) end,
            overlap_offset = { content_x, content_caption_y },
        })
    end

    local list_entries, cursor_y, current_section = {}, 0, nil
    if #rows == 0 then
        local no_results = TextWidget:new{
            text = _("No settings found. Try a different search."),
            face = Font:getFace("smallinfofont", scale(12)), fgcolor = SP.on_variant,
            max_width = content_width - scale(20), padding = 0,
        }
        table.insert(list_entries, { widget = no_results, x = scale(10), y = scale(14) })
        cursor_y = scale(42)
    else
        local row_index = 1
        while row_index <= #rows do
            local section = rows[row_index].section
            local last_index = row_index
            while rows[last_index + 1] and rows[last_index + 1].section == section do last_index = last_index + 1 end
            if current_section ~= nil then cursor_y = cursor_y + scale(10) end
            current_section = section
            local label = TextWidget:new{
                text = Theme.fitLabel(current_section or _("Settings"), content_width - scale(18), scale(12), 0),
                face = Font:getFace("cfont", scale(12)), fgcolor = SP.section, bold = true,
                max_width = content_width - scale(18), padding = 0,
            }
            table.insert(list_entries, { widget = label, x = scale(18), y = cursor_y })
            cursor_y = cursor_y + label:getSize().h + scale(8)
            local group_count = last_index - row_index + 1
            table.insert(list_entries, { widget = settingsCardFrame(content_width, group_count * row_height, scale(26)), x = 0, y = cursor_y })
            for index = row_index, last_index do
                local row = rows[index]
                local position = group_count == 1 and "single" or (index == row_index and "first" or (index == last_index and "last" or "middle"))
                table.insert(list_entries, {
                    widget = SettingsRow:new{
                        title = row.title, subtitle = row.subtitle, icon = row.icon, value = row.value,
                        indicator = row.indicator, checked = row.checked == true,
                        enabled = row.enabled == true, show_state = row.show_state ~= false,
                        toggle = row.show_state ~= false, group_position = position, in_card = true,
                        width = content_width, height = row_height, callback = row.callback,
                    },
                    x = 0, y = cursor_y + (index - row_index) * row_height,
                })
            end
            cursor_y = cursor_y + group_count * row_height + scale(12)
            row_index = last_index + 1
        end
    end
    if sub_page and sub_page.note then
        local note = AppDockText.TextBoxWidget:new{
            text = sub_page.note, face = Font:getFace("smallinfofont", scale(11)), fgcolor = SP.on_variant,
            width = content_width - scale(24), alignment = "left",
        }
        cursor_y = cursor_y + scale(4)
        table.insert(list_entries, { widget = note, x = scale(12), y = cursor_y })
        cursor_y = cursor_y + note:getSize().h + scale(8)
    end
    if is_storage then
        cursor_y = cursor_y + scale(8)
        table.insert(list_entries, { widget = StorageSummary:new{ width = content_width - scale(12), height = scale(180), segments = storage_segments }, x = scale(6), y = cursor_y })
        cursor_y = cursor_y + scale(188)
        table.insert(list_entries, { widget = StorageDApps:new{ width = content_width - scale(12), height = scale(220), entries = storage_dapps }, x = scale(6), y = cursor_y })
        cursor_y = cursor_y + scale(228)
    end
    local list_content = OverlapGroup:new{
        dimen = Geom:new{ w = content_width, h = math.max(list_height, cursor_y + scale(4)) },
        allow_mirroring = false,
    }
    for _, entry in ipairs(list_entries) do
        entry.widget.overlap_offset = { entry.x, entry.y }
        table.insert(list_content, entry.widget)
    end
    table.insert(content, ScrollableContainer:new{
        dimen = Geom:new{ w = content_width + ScrollableContainer:getScrollbarWidth(), h = list_height },
        show_parent = context.host,
        list_content,
        overlap_offset = { content_x, list_y },
    })

    pane.settings_layout = {
        category = selected_category.id,
        sidebar_width = sidebar_width,
        content_x = content_x,
        content_width = content_width,
        category_height = category_height,
        row_height = row_height,
        row_count = #rows,
        text_scale = accessibility_settings.text_scale or 1,
        high_contrast = accessibility_settings.high_contrast == true,
        workspace_enabled = workspace_settings.restore_enabled == true,
        keyboard_enabled = not self.appdock.getKeyboardEnabled or self.appdock:getKeyboardEnabled(),
        integrity = is_storage and self:getIntegrityStatus() or nil,
        android_style = true,
        has_search = true,
        uses_scroll = true,
        search_query = search_query,
        has_appearance_preview = show_preview,
        sub_page = sub_page and sub_page.title or nil,
    }
    pane[1] = content
    return pane
end

local function hostShowBrightness(host, state)
    if not host or host._closed then return end
    local indicator = DeviceControls.buildIndicator(state)
    if not indicator then return end
    host._brightness_indicator = indicator
    host._brightness_generation = (host._brightness_generation or 0) + 1
    local generation = host._brightness_generation
    host:rebuild(true)
    UIManager:setDirty(host, "ui")
    UIManager:scheduleIn(1.1, function()
        if not host._closed and host.manager and host.manager.active_host == host
            and host._brightness_generation == generation then
            host._brightness_indicator = nil
            local rebuilt = pcall(host.rebuild, host, true)
            if rebuilt then UIManager:setDirty(host, "ui") end
        end
    end)
end

local function adjustHostBrightness(host, direction)
    local state = DeviceControls.setBrightness((direction or 1) * 10)
    if state then hostShowBrightness(host, state); return true end
    return false
end

local function repeatHostPageKey(host, key)
    local up, down = DeviceControls.pageKeyGroups()
    if up and key == up then DeviceControls.showPowerMenu(); return true end
    if down and key == down then DeviceControls.showScreensaver(); return true end
    return false
end

local function addHostPageKeyEvents(host)
    bindGlobalPageKeys(host)
end

function DAppWindowHost:init()
    self.dimen = Screen:getSize()
    self.dapp_ids = self.dapp_ids or { self.dapp_id }
    self.window_states = {}
    for _, id in ipairs(self.dapp_ids) do
        self.window_states[id] = { rect = self.manager:_windowGeometry(id, self.dimen), fullscreen = false, minimized = false }
    end
    self.window_rect = self.window_states[self.dapp_id] and self.window_states[self.dapp_id].rect
    self.ges_events = {
        PanWindowMove = { GestureRange:new{ ges = "pan", range = function() return self._window_title_range end } },
        PanReleaseWindowMove = { GestureRange:new{ ges = "pan_release", range = function() return self._window_title_range end } },
        PanWindowResize = { GestureRange:new{ ges = "pan", range = function() return self._window_resize_range end } },
        PanReleaseWindowResize = { GestureRange:new{ ges = "pan_release", range = function() return self._window_resize_range end } },
    }
    addHostPageKeyEvents(self)
    self:rebuild()
end

function DAppWindowHost:addWindow(id)
    if self.window_states[id] then return self:focusWindow(id) end
    if #self.dapp_ids >= MAX_WINDOW_COUNT then
        UIManager:show(InfoMessage:new{ text = string.format(_("You can open up to %d windows in Window Mode."), MAX_WINDOW_COUNT) })
        return false
    end
    local instance = self.manager:_instanceFor(id)
    if not instance or instance.definition.host_kind == "plugin" then return false end
    if not self.manager:_authorizeLaunch(id, function()
        if self.manager.active_host == self then self:addWindow(id) else self.manager:openWindow(id) end
    end) then return false end
    local rect = self.manager:_windowGeometry(id, self.dimen)
    local saved_geometry = self.manager.appdock.settings.layout
        and self.manager.appdock.settings.layout.window_geometries
        and self.manager.appdock.settings.layout.window_geometries[id]
    if type(saved_geometry) ~= "table" then
        local cascade = math.min(#self.dapp_ids * scale(24), scale(96))
        rect.x, rect.y = rect.x + cascade, rect.y + cascade
        rect = self:_clampWindowRect(rect)
    end
    self.window_states[id] = { rect = rect, fullscreen = false, minimized = false }
    self.dapp_ids[#self.dapp_ids + 1] = id
    instance.last_active = os.time()
    instance.visible, instance.in_split, instance.in_window = true, false, true
    self.manager:_touchOpen(id)
    self.manager.active_id = id
    self.manager:captureWorkspace()
    return self:focusWindow(id)
end

function DAppWindowHost:focusWindow(id, relayout)
    local state = self.window_states[id]
    local instance = self.manager.instances[id]
    if not state or not instance then return false end
    local was_fullscreen = self.is_fullscreen == true
    state.minimized = false
    for index, open_id in ipairs(self.dapp_ids) do
        if open_id == id then table.remove(self.dapp_ids, index); break end
    end
    self.dapp_ids[#self.dapp_ids + 1] = id
    self.dapp_id, self.manager.active_id = id, id
    self.window_rect, self.is_fullscreen = state.rect, state.fullscreen == true
    instance.last_active, instance.visible, instance.in_window = os.time(), true, true
    self.manager:_touchOpen(id)
    self.manager:captureWorkspace()
    self:rebuild((relayout or was_fullscreen ~= self.is_fullscreen) and "layout" or "reuse")
    UIManager:setDirty(self, "ui")
    if UIManager.forceRePaint then UIManager:forceRePaint() end
    return true
end

function DAppWindowHost:minimizeWindow(id)
    local state = self.window_states[id]
    if not state or state.minimized then return false end
    state.minimized = true
    local instance = self.manager.instances[id]
    if instance then
        if instance.pane and instance.pane.onDeactivate then self.manager:_safeDeactivate(instance, instance.pane) end
        instance.pane, instance.visible = nil, false
    end
    if self.manager.active_id == id then
        self.manager.active_id = nil
        for index = #self.dapp_ids, 1, -1 do
            local next_id = self.dapp_ids[index]
            local next_state = self.window_states[next_id]
            if next_state and not next_state.minimized then return self:focusWindow(next_id) end
        end
    end
    self:rebuild("reuse")
    UIManager:setDirty(self, "ui")
    if UIManager.forceRePaint then UIManager:forceRePaint() end
    return true
end

function DAppWindowHost:removeWindow(id)
    local state = self.window_states[id]
    if not state then return false end
    local was_active = self.manager.active_id == id
    local instance = self.manager.instances[id]
    if instance then
        if instance.pane and instance.pane.onDeactivate then self.manager:_safeDeactivate(instance, instance.pane) end
        instance.pane, instance.visible, instance.in_window = nil, false, false
        instance.in_split = false
    end
    self.window_states[id] = nil
    for index, open_id in ipairs(self.dapp_ids) do
        if open_id == id then table.remove(self.dapp_ids, index); break end
    end
    if #self.dapp_ids == 0 then
        self.manager.active_id = nil
        UIManager:close(self)
        return true
    end
    if was_active then
        self.manager.active_id, self.dapp_id = nil, nil
        for index = #self.dapp_ids, 1, -1 do
            local next_id = self.dapp_ids[index]
            local next_state = self.window_states[next_id]
            if next_state and not next_state.minimized then return self:focusWindow(next_id) end
        end
        self.dapp_id = self.dapp_ids[#self.dapp_ids]
        self.window_rect = self.window_states[self.dapp_id].rect
        self.is_fullscreen = false
    end
    self.manager:captureWorkspace()
    self:rebuild("reuse")
    UIManager:setDirty(self, "ui")
    if UIManager.forceRePaint then UIManager:forceRePaint() end
    return true
end

function DAppWindowHost:_clampWindowRect(rect)
    local screen = self.dimen
    local margin = math.max(scale(8), 4)
    local min_w = math.min(math.max(scale(180), 120), math.max(1, screen.w - margin * 2))
    local taskbar_h = scale(48)
    local available_h = math.max(1, screen.h - taskbar_h - margin * 2)
    local min_h = math.min(math.max(scale(150), 100), available_h)
    rect.w = math.max(min_w, math.min(math.max(min_w, screen.w - margin * 2), math.floor(rect.w)))
    rect.h = math.max(min_h, math.min(math.max(min_h, available_h), math.floor(rect.h)))
    rect.x = math.max(margin, math.min(math.max(margin, screen.w - margin - rect.w), math.floor(rect.x)))
    rect.y = math.max(margin, math.min(math.max(margin, screen.h - taskbar_h - margin - rect.h), math.floor(rect.y)))
    return rect
end

local function dragClockMs()
    local ok, TimeLib = pcall(require, "ui/time")
    if ok and TimeLib and TimeLib.now and TimeLib.to_ms then return TimeLib.to_ms(TimeLib.now()) end
    return os.clock() * 1000
end

-- Smooth dragging and resizing: while a gesture is running no window content
-- is painted at all. Each step erases the old frame with the background color,
-- draws only an outline of the new frame and refreshes the touched area with
-- the fast waveform. The release event rebuilds the real widgets and does one
-- full refresh (see _updateWindow).
local function wideRange(dimen)
    return Geom:new{ x = 0, y = 0, w = dimen.w, h = dimen.h }
end

function DAppWindowHost:_drawOutlineStep(old, rect)
    local screen_bb = Screen.bb
    if not screen_bb then return false end
    local union_x, union_y = math.min(old.x, rect.x), math.min(old.y, rect.y)
    local union_w = math.max(old.x + old.w, rect.x + rect.w) - union_x
    local union_h = math.max(old.y + old.h, rect.y + rect.h) - union_y
    screen_bb:paintRect(old.x, old.y, old.w, old.h, PALETTE.background)
    screen_bb:paintBorder(rect.x, rect.y, rect.w, rect.h, math.max(scale(3), 2), PALETTE.on_surface)
    if windowDitherEnabled(self) then
        pcall(WindowDither.apply, screen_bb, { x = union_x, y = union_y, w = union_w, h = union_h })
    end
    local pad = scale(2)
    local left, top = math.max(0, union_x - pad), math.max(0, union_y - pad)
    local width, height = union_w + pad * 2, union_h + pad * 2
    if Screen.refreshFast then
        Screen:refreshFast(left, top, width, height)
    else
        UIManager:setDirty(self, "fast", Geom:new{ x = left, y = top, w = width, h = height })
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    end
    return true
end

function DAppWindowHost:_moveWindowFast(position)
    local state = self.window_states and self.window_states[self.dapp_id]
    if self.is_fullscreen or not state or not self.window_rect then return false end
    local old = self.window_rect
    if not self._window_drag_offset then
        self._window_drag_offset = { x = position.x - old.x, y = position.y - old.y }
    end
    local rect = self:_clampWindowRect({
        x = position.x - self._window_drag_offset.x, y = position.y - self._window_drag_offset.y,
        w = old.w, h = old.h,
    })
    -- The finger may leave the title bar: while dragging, the whole screen
    -- accepts the pan and release events so the gesture always ends cleanly.
    self._gesture_active = true
    self._window_title_range = wideRange(self.dimen)
    self._window_resize_range = Geom:new{ x = 0, y = 0, w = 0, h = 0 }
    if rect.x == old.x and rect.y == old.y then return true end
    state.rect, self.window_rect = rect, rect
    return self:_drawOutlineStep(old, rect)
end

function DAppWindowHost:_resizeWindowFast(position)
    local state = self.window_states and self.window_states[self.dapp_id]
    if self.is_fullscreen or not state or not self.window_rect then return false end
    local old = self.window_rect
    local rect = self:_clampWindowRect({
        x = old.x, y = old.y, w = position.x - old.x + scale(8), h = position.y - old.y + scale(8),
    })
    self._gesture_active = true
    self._window_resize_range = wideRange(self.dimen)
    self._window_title_range = Geom:new{ x = 0, y = 0, w = 0, h = 0 }
    if rect.w == old.w and rect.h == old.h then return true end
    state.rect, self.window_rect = rect, rect
    return self:_drawOutlineStep(old, rect)
end

function DAppWindowHost:_updateWindow(position, resize, persist)
    if self.is_fullscreen or not position or not self.window_rect then return false end
    local state = self.window_states and self.window_states[self.dapp_id]
    if not state then return false end
    local rect = { x = self.window_rect.x, y = self.window_rect.y, w = self.window_rect.w, h = self.window_rect.h }
    if resize then
        rect.w = position.x - rect.x + scale(8)
        rect.h = position.y - rect.y + scale(8)
    else
        if not self._window_drag_offset then
            self._window_drag_offset = { x = position.x - rect.x, y = position.y - rect.y }
        end
        rect.x = position.x - self._window_drag_offset.x
        rect.y = position.y - self._window_drag_offset.y
    end
    self.window_rect = self:_clampWindowRect(rect)
    state.rect = self.window_rect
    if persist then
        self._window_drag_offset = nil
        self._gesture_active = false
        self.manager:_persistWindowGeometry(self.dapp_id, self.window_rect)
    end
    self:rebuild(resize and { dapp_id = self.dapp_id } or "reuse")
    if persist then
        -- Moving and resizing a window leaves the previous frame outline behind
        -- on E-Ink: the regional fast refreshes during the gesture cannot clear
        -- it. The gesture therefore ends with one full screen refresh of the
        -- window host, which repaints the whole surface without leftovers.
        UIManager:setDirty(self, "full")
        if UIManager.forceRePaint then UIManager:forceRePaint() end
        if UIManager.yieldToEPDC then UIManager:yieldToEPDC() end
    else
        UIManager:setDirty(self, "fast")
        if UIManager.forceRePaint then UIManager:forceRePaint() end
        if UIManager.yieldToEPDC then UIManager:yieldToEPDC() end
    end
    return true
end

-- Pan events only store the newest finger position (very cheap). One timer
-- draws at most every DRAG_STEP_SECONDS using that latest position, so a burst
-- of queued touch events never causes a burst of redraws.
local DRAG_STEP_SECONDS = 0.05

function DAppWindowHost:_queueDragStep(kind, position)
    self._drag_kind, self._drag_pos = kind, position
    self._gesture_active = true
    if kind == "resize" then
        self._window_resize_range = wideRange(self.dimen)
        self._window_title_range = Geom:new{ x = 0, y = 0, w = 0, h = 0 }
    else
        self._window_title_range = wideRange(self.dimen)
        self._window_resize_range = Geom:new{ x = 0, y = 0, w = 0, h = 0 }
    end
    if self._drag_task then return end
    self._drag_task = function()
        self._drag_task = nil
        local pos, step_kind = self._drag_pos, self._drag_kind
        if not pos or self._closed then return end
        local ok, done = pcall(step_kind == "resize" and self._resizeWindowFast or self._moveWindowFast, self, pos)
        if not (ok and done) then self:_updateWindow(pos, step_kind == "resize", false) end
    end
    UIManager:scheduleIn(DRAG_STEP_SECONDS, self._drag_task)
end

function DAppWindowHost:_cancelDragStep()
    if self._drag_task then UIManager:unschedule(self._drag_task) end
    self._drag_task, self._drag_pos = nil, nil
end

function DAppWindowHost:onPanWindowMove(_, event)
    local position = event and event.pos
    if not position then return false end
    if self.is_fullscreen then return self:_updateWindow(position, false, false) end
    self:_queueDragStep("move", position)
    return true
end
function DAppWindowHost:onPanReleaseWindowMove(_, event)
    self:_cancelDragStep()
    return self:_updateWindow(event and event.pos, false, true)
end
function DAppWindowHost:onPanWindowResize(_, event)
    local position = event and event.pos
    if not position then return false end
    if self.is_fullscreen then return self:_updateWindow(position, true, false) end
    self:_queueDragStep("resize", position)
    return true
end
function DAppWindowHost:onPanReleaseWindowResize(_, event)
    self:_cancelDragStep()
    return self:_updateWindow(event and event.pos, true, true)
end
function DAppWindowHost:onBrightnessUp() return adjustHostBrightness(self, 1) end
function DAppWindowHost:onBrightnessDown() return adjustHostBrightness(self, -1) end
function DAppWindowHost:onKeyRepeat(key)
    if repeatHostPageKey(self, key) then return true end
    return InputContainer.onKeyRepeat and InputContainer.onKeyRepeat(self, key) or false
end

function DAppWindowHost:setDAppFullscreen(id, enabled)
    local state = self.window_states and self.window_states[id]
    if not state then return false end
    enabled = enabled == true
    if enabled == (state.fullscreen == true) then return true end
    local instance = self.manager.instances[id]
    if instance and instance.pane and instance.pane.onDeactivate then self.manager:_safeDeactivate(instance, instance.pane) end
    if instance then instance.pane = nil end
    if enabled then
        local rect = state.rect or self.manager:_windowGeometry(id, Screen:getSize())
        state.windowed_rect = { x = rect.x, y = rect.y, w = rect.w, h = rect.h }
        state.fullscreen = true
    else
        state.fullscreen = false
        state.rect = state.windowed_rect or self.manager:_windowGeometry(id, Screen:getSize())
        state.windowed_rect = nil
    end
    return self:focusWindow(id, true)
end

-- Window Mode (Beta) with 8-color dither: after the normal paint the whole
-- surface is reduced to the eight fast colors. The filter is idempotent, so
-- repainting an already dithered buffer is harmless. If the buffer type is not
-- supported or the filter fails once, it switches itself off for this host.
function DAppWindowHost:paintTo(bb, x, y)
    InputContainer.paintTo(self, bb, x, y)
    if self._dither_failed or not windowDitherEnabled(self) then return end
    local region = self._dither_region
    self._dither_region = nil
    local ok, supported = pcall(WindowDither.apply, bb, region)
    if not ok or not supported then self._dither_failed = true end
end

function DAppWindowHost:rebuild(preserve_active)
    applyTheme(self.manager.appdock)
    self.dimen = Screen:getSize()
    self.window_states = self.window_states or {}
    if not self.window_states[self.dapp_id] then
        for index = #self.dapp_ids, 1, -1 do
            local candidate = self.dapp_ids[index]
            if self.window_states[candidate] then self.dapp_id = candidate; break end
        end
    end
    local focused_state = self.window_states[self.dapp_id]
    if focused_state and not focused_state.minimized then self.manager.active_id = self.dapp_id
    elseif focused_state then self.manager.active_id = nil end
    self.is_fullscreen = focused_state and focused_state.fullscreen == true or false
    self.windowed_rect = focused_state and focused_state.windowed_rect or nil
    if focused_state then
        self.window_rect = self.is_fullscreen
            and { x = 0, y = 0, w = self.dimen.w, h = self.dimen.h }
            or self:_clampWindowRect(focused_state.rect or self.manager:_windowGeometry(self.dapp_id, self.dimen))
        if not self.is_fullscreen then focused_state.rect = self.window_rect end
    end
    if not preserve_active then
        for _, pane in ipairs(self.active_panes or {}) do self.manager:_safeDeactivate(nil, pane) end
    end
    self.active_panes, self.active_pane = {}, nil
    local border, title_h = math.max(scale(2), 1), math.max(scale(40), scale(36))
    local chrome = OverlapGroup:new{
        dimen = self.dimen, allow_mirroring = false,
        Gradient.background(self.dimen.w, self.dimen.h, function() return FrameContainer:new{ width = self.dimen.w, height = self.dimen.h, padding = 0, bordersize = 0, background = PALETTE.background, emptySizedWidget(self.dimen.w, self.dimen.h) } end),
    }
    local layout_windows, taskbar_buttons, active_content = {}, {}, nil
    self._window_parts = {}
    -- widget -> window id (or "taskbar"): lets touches reach only the topmost window
    local owners = {}
    local function addTask(widget)
        table.insert(chrome, widget)
        owners[widget] = "taskbar"
    end
    local reuse_all = preserve_active == "reuse"
    local rebuild_target = type(preserve_active) == "table" and preserve_active.dapp_id or nil
    for _, id in ipairs(self.dapp_ids or {}) do
        local window_id = id
        local state = self.window_states[window_id]
        local instance = state and self.manager:_instanceFor(window_id)
        local is_foreground_fullscreen = self.is_fullscreen and window_id == self.dapp_id
        local should_show = instance and state and not state.minimized
            and (not self.is_fullscreen or is_foreground_fullscreen)
        if should_show then
            local rect = is_foreground_fullscreen
                and { x = 0, y = 0, w = self.dimen.w, h = self.dimen.h }
                or self:_clampWindowRect(state.rect or self.manager:_windowGeometry(window_id, self.dimen))
            if not is_foreground_fullscreen then state.rect = rect end
            local content = is_foreground_fullscreen
                and Geom:new{ x = 0, y = 0, w = rect.w, h = rect.h }
                or Geom:new{ x = rect.x + border, y = rect.y + title_h, w = math.max(1, rect.w - border * 2), h = math.max(1, rect.h - title_h - border) }
            local pane
            if (reuse_all or (rebuild_target and window_id ~= rebuild_target)) and instance.pane then
                pane = instance.pane
            else
                if rebuild_target == window_id and instance.pane and instance.pane.onDeactivate then
                    self.manager:_safeDeactivate(instance, instance.pane)
                end
                local context = self.manager:_newContext(self, instance, content)
                if instance.workspace_state ~= nil and instance.definition.restoreState and not instance._workspace_state_applied then
                    pcall(instance.definition.restoreState, instance, instance.workspace_state, context)
                    instance._workspace_state_applied, instance.workspace_state = true, nil
                end
                pane = self.manager:_buildPaneSafely(instance, context)
            end
            instance.pane, instance.visible, instance.in_split, instance.in_window = pane, true, false, true
            pane.overlap_offset = { content.x, content.y }
            -- Everything that belongs to this window is remembered with its offset
            -- from the window corner, so dragging can move it without a rebuild.
            local parts = {}
            local function addPart(widget)
                table.insert(chrome, widget)
                owners[widget] = window_id
                local offset = widget.overlap_offset
                if offset then parts[#parts + 1] = { widget, offset[1] - rect.x, offset[2] - rect.y } end
            end
            if not is_foreground_fullscreen then self._window_parts[window_id] = parts end
            self.active_panes[#self.active_panes + 1] = pane
            if window_id == self.dapp_id then self.active_pane, active_content = pane, content end
            state._hidden = false
            if not is_foreground_fullscreen then
                local title = TextWidget:new{
                    text = instance.definition.title, face = Font:getFace("smallinfofont", scale(16)), fgcolor = PALETTE.on_primary,
                    bold = true, max_width = math.max(1, rect.w - scale(100)), padding = 0,
                    overlap_offset = { rect.x + scale(14), rect.y + math.floor((title_h - scale(16)) / 2) },
                }
                addPart(FrameContainer:new{ width = rect.w, height = rect.h, padding = 0, bordersize = border, color = PALETTE.on_surface, background = PALETTE.surface, emptySizedWidget(rect.w, rect.h), overlap_offset = { rect.x, rect.y } })
                addPart(FrameContainer:new{ width = rect.w - border * 2, height = title_h - border, padding = 0, bordersize = 0, background = PALETTE.primary, emptySizedWidget(rect.w - border * 2, title_h - border), overlap_offset = { rect.x + border, rect.y + border } })
                addPart(title)
            end
            addPart(pane)
            if not is_foreground_fullscreen then
                addPart(ActionChip:new{ title = "", symbol = "−", width = scale(28), height = scale(28), background = PALETTE.surface_variant, foreground = PALETTE.on_variant, callback = function() self:minimizeWindow(window_id) end, overlap_offset = { rect.x + rect.w - scale(64), rect.y + math.floor((title_h - scale(28)) / 2) } })
                addPart(ActionChip:new{ title = "", symbol = "×", width = scale(28), height = scale(28), background = PALETTE.surface_variant, foreground = PALETTE.on_variant, callback = function()
                    local was_last = #self.dapp_ids == 1
                    local closed = self.manager:closeDApp(window_id)
                    if closed and was_last then UIManager:nextTick(function() self.manager:showRecents() end) end
                end, overlap_offset = { rect.x + rect.w - scale(32), rect.y + math.floor((title_h - scale(28)) / 2) } })
                addPart(TextWidget:new{ text = "↘", face = Font:getFace("cfont", scale(16)), fgcolor = PALETTE.on_surface, padding = 0, overlap_offset = { rect.x + rect.w - scale(23), rect.y + rect.h - scale(23) } })
            end
            layout_windows[window_id] = { rect = rect, content = content, fullscreen = is_foreground_fullscreen, minimized = false }
        elseif instance and state then
            if instance.pane and not state._hidden and instance.pane.onDeactivate then
                self.manager:_safeDeactivate(instance, instance.pane)
            end
            instance.pane, instance.visible = nil, false
            state._hidden = true
            layout_windows[window_id] = { rect = state.rect, fullscreen = state.fullscreen == true, minimized = state.minimized == true }
        end
    end
    if not self.is_fullscreen then
        local taskbar_h, margin, gap = scale(48), scale(4), scale(4)
        local bar_y = self.dimen.h - taskbar_h
        addTask(FrameContainer:new{
            width = self.dimen.w, height = taskbar_h, padding = 0, bordersize = 0,
            background = PALETTE.surface_variant, emptySizedWidget(self.dimen.w, taskbar_h),
            overlap_offset = { 0, bar_y },
        })
        local chip_h = math.max(1, taskbar_h - margin * 2)
        local start_w = math.min(scale(78), math.max(1, self.dimen.w - margin * 2))
        addTask(ActionChip:new{
            title = _("Start"), symbol = "▦", width = start_w, height = chip_h,
            background = PALETTE.primary, foreground = PALETTE.on_primary,
            callback = function() self.manager:showWindowStartMenu(self) end,
            overlap_offset = { margin, bar_y + margin },
        })
        local app_count = #(self.dapp_ids or {})
        local task_area_x = margin + start_w + gap
        local task_area_w = math.max(1, self.dimen.w - task_area_x - margin)
        local button_w = app_count > 0 and math.max(1, math.floor((task_area_w - gap * (app_count - 1)) / app_count)) or scale(44)
        for index, id in ipairs(self.dapp_ids or {}) do
            local window_id = id
            local instance = self.manager.instances[window_id]
            if instance then
                taskbar_buttons[#taskbar_buttons + 1] = window_id
                addTask(ActionChip:new{
                    title = instance.definition.title, symbol = instance.definition.symbol, logo = instance.definition.logo,
                    width = button_w, height = chip_h,
                    background = window_id == self.dapp_id and PALETTE.primary or PALETTE.surface,
                    foreground = window_id == self.dapp_id and PALETTE.on_primary or PALETTE.on_surface,
                    callback = function() self:focusWindow(window_id) end,
                    overlap_offset = { task_area_x + (index - 1) * (button_w + gap), bar_y + margin },
                })
            end
        end
    end
    if self._brightness_indicator then table.insert(chrome, self._brightness_indicator) end
    self.window_layout = {
        fullscreen = self.is_fullscreen, content = active_content, windows = layout_windows,
        taskbar = not self.is_fullscreen, taskbar_buttons = taskbar_buttons,
    }
    local active_state = self.window_states[self.dapp_id]
    if self.is_fullscreen or not active_state or active_state.minimized then
        self._window_title_range = Geom:new{ x = 0, y = 0, w = 0, h = 0 }
        self._window_resize_range = Geom:new{ x = 0, y = 0, w = 0, h = 0 }
    else
        local rect = active_state.rect
        self.window_rect = rect
        self._window_title_range = Geom:new{ x = rect.x, y = rect.y, w = rect.w - scale(68), h = title_h }
        self._window_resize_range = Geom:new{ x = rect.x + rect.w - scale(36), y = rect.y + rect.h - scale(36), w = scale(36), h = scale(36) }
    end
    -- Touches go only to the topmost window under the finger (or the taskbar).
    -- Without this, the first child in z-order would also see taps that land on
    -- a window lying above it.
    local host = self
    chrome.propagateEvent = function(group, event)
        local gesture = event.handler == "onGesture" and event.args and event.args[1]
        local pos = type(gesture) == "table" and gesture.pos
        if not pos then return OverlapGroup.propagateEvent(group, event) end
        -- A new touch means an earlier drag was cut off without a release event.
        if gesture.ges == "touch" then host._gesture_active = false end
        if host._gesture_active then return false end
        local target = host:_hitTest(pos)
        if not target then return false end
        for index = #group, 1, -1 do
            local child = group[index]
            if owners[child] == target and child:handleEvent(event) then return true end
        end
        return false
    end
    self:clear()
    self[1] = chrome
end

-- Topmost thing at a screen position: a window id, "taskbar", or nil.
function DAppWindowHost:_hitTest(pos)
    if self.is_fullscreen then return self.dapp_id end
    if pos.y >= self.dimen.h - scale(48) then return "taskbar" end
    for index = #(self.dapp_ids or {}), 1, -1 do
        local id = self.dapp_ids[index]
        local state = self.window_states and self.window_states[id]
        local rect = state and not state.minimized and state.rect
        if rect and pos.x >= rect.x and pos.x < rect.x + rect.w and pos.y >= rect.y and pos.y < rect.y + rect.h then
            return id
        end
    end
    return nil
end

function DAppWindowHost:onCloseWidget()
    self._closed = true
    self:_cancelDragStep()
    self._brightness_generation = (self._brightness_generation or 0) + 1
    self.manager:detachHost(self)
    UIManager:setDirty("all", "ui")
end
function DAppWindowHost:onClose()
    UIManager:close(self)
    return true
end

function DAppHost:init()
    self.dimen = Screen:getSize()
    self.split_ratio = self:_initialSplitRatio()
    self.ges_events = {
        PanSplitHost = { GestureRange:new{ ges = "pan", range = function() return self._split_touch_range end } },
        PanReleaseSplitHost = { GestureRange:new{ ges = "pan_release", range = function() return self._split_touch_range end } },
    }
    -- The bottom swipe is always registered: with gesture navigation it means
    -- Home (fast) / Open apps (slow); otherwise it opens the recent-apps drawer.
    self.ges_events.RevealRecentApps = { GestureRange:new{ ges = "swipe", direction = "north", range = function() return bottomSwipeRange(self.dimen) end } }
    self.ges_events.NavTouchStart = { GestureRange:new{ ges = "touch", range = function() return bottomSwipeRange(self.dimen) end } }
    -- Swipe in from the left edge: ink-drop help ball (Back stays on the right edge).
    self.ges_events.InkHelpFromLeft = { GestureRange:new{ ges = "swipe", direction = "east", range = function() return self:_edgeRange("left") end } }
    -- Speed-independent help trigger: touch in the (wide) left zone, then any rightward drag.
    self.ges_events.InkHelpTouch = { GestureRange:new{ ges = "touch", range = function() return self:_edgeRange("left") end } }
    self.ges_events.InkHelpPan = { GestureRange:new{ ges = "pan", range = function() return Geom:new{ x = 0, y = 0, w = self.dimen.w, h = self.dimen.h } end } }
    self.ges_events.InkHelpRelease = { GestureRange:new{ ges = "pan_release", range = function() return Geom:new{ x = 0, y = 0, w = self.dimen.w, h = self.dimen.h } end } }
    self.ges_events.NavBackFromRight = { GestureRange:new{ ges = "swipe", direction = "west", range = function() return self:_edgeRange("right") end } }
    addHostPageKeyEvents(self)
    self:rebuild()
end

function DAppHost:onBrightnessUp() return adjustHostBrightness(self, 1) end
function DAppHost:onBrightnessDown() return adjustHostBrightness(self, -1) end
function DAppHost:onKeyRepeat(key)
    if repeatHostPageKey(self, key) then return true end
    return InputContainer.onKeyRepeat and InputContainer.onKeyRepeat(self, key) or false
end

function DAppHost:_initialSplitRatio()
    local settings = self.manager and self.manager.appdock and self.manager.appdock.settings or {}
    local layout = settings.layout or {}
    local ratio = tonumber(layout.split_ratio) or .5
    return math.max(.20, math.min(.80, ratio))
end

function DAppHost:setSplitFromGesture(position_y, persist)
    if not self.split or not self._split_content_top or not self._split_available or self._split_available <= 0 then return false end
    local ratio = (tonumber(position_y) - self._split_content_top) / self._split_available
    ratio = math.max(.20, math.min(.80, ratio))
    local changed = math.abs((self.split_ratio or .5) - ratio) >= .003
    self.split_ratio = ratio
    if persist then
        local appdock = self.manager and self.manager.appdock
        if appdock and appdock.settings then
            appdock.settings.layout = appdock.settings.layout or {}
            appdock.settings.layout.split_ratio = ratio
            if appdock._saveSettings then appdock:_saveSettings() end
        end
    end
    if changed or persist then
        self:rebuild(true)
        UIManager:setDirty(self, persist and "ui" or "fast")
        if not persist and UIManager.forceRePaint then UIManager:forceRePaint() end
        if not persist and UIManager.yieldToEPDC then UIManager:yieldToEPDC() end
    end
    return true
end

function DAppHost:_moveSplitFromGesture(arg, gesture_event, persist)
    local position = gesture_event and gesture_event.pos
    local y = position and position.y or self._split_last_y
    if not y then return false end
    self._split_last_y = y
    return self:setSplitFromGesture(y, persist)
end

function DAppHost:onPanSplitHost(arg, gesture_event)
    return self:_moveSplitFromGesture(arg, gesture_event, false)
end

function DAppHost:onPanReleaseSplitHost(arg, gesture_event)
    return self:_moveSplitFromGesture(arg, gesture_event, true)
end

local function navigationGesturesEnabled(host)
    local appdock = host and host.manager and host.manager.appdock
    return appdock and type(appdock.getNavigationMode) == "function" and appdock:getNavigationMode() == "gestures" or false
end

local function nowSeconds()
    local ok, socket = pcall(require, "socket")
    if ok and socket and type(socket.gettime) == "function" then return socket.gettime() end
    return os.time()
end

-- A bottom swipe faster than this means Home, a slower one means Open apps.
local NAV_FAST_SWIPE_SECONDS = .35

function DAppHost:_edgeRange(side)
    local edge = side == "left" and scale(72) or scale(28)
    local bottom = scale(76)
    return Geom:new{
        x = side == "right" and math.max(0, self.dimen.w - edge) or 0,
        y = 0, w = edge, h = math.max(1, self.dimen.h - bottom),
    }
end

function DAppHost:onNavTouchStart()
    if navigationGesturesEnabled(self) then self._nav_touch_time = nowSeconds() end
    return false
end

-- Android-style Back: leave fullscreen, let the DApp handle it, else close the DApp.
function DAppHost:goBack()
    local ids = self.dapp_ids or { self.dapp_id }
    if self.fullscreen_dapp_id then
        return self:setDAppFullscreen(self.fullscreen_dapp_id, false)
    end
    if not self.split then
        local instance = self.manager.instances[ids[1]]
        local handler = instance and instance.definition and instance.definition.onBack
        if type(handler) == "function" then
            local ok, handled = pcall(handler, instance)
            if ok and handled then
                -- "async": the DApp plays its own page transition and rebuilds the host itself.
                if handled ~= "async" then
                    self:rebuild(true)
                    UIManager:setDirty(self, "ui")
                end
                return true
            end
        end
    end
    return self:closeCurrent()
end

-- Closes the shown DApp (or leaves split screen) and returns to Home / Open apps.
function DAppHost:closeCurrent()
    local ids = self.dapp_ids or { self.dapp_id }
    if self.split then
        self.manager:showRecentsFromHost(self)
    else
        self.manager:closeDApp(ids[1])
        UIManager:nextTick(function() self.manager.appdock:showHome(true) end)
    end
    return true
end

function DAppHost:onInkHelpTouch(_, ges)
    self._help_start = ges and ges.pos and { x = ges.pos.x, y = ges.pos.y } or nil
    self._help_fired = false
    return false
end
function DAppHost:onInkHelpRelease() self._help_start = nil; return false end
function DAppHost:onInkHelpPan(_, ges)
    local st = self._help_start
    if not st or self._help_fired or not ges or not ges.pos then return false end
    local dx, dy = ges.pos.x - st.x, math.abs(ges.pos.y - st.y)
    if dx >= scale(36) and dx > dy then
        self._help_fired = true
        self._help_start = nil
        return self:onInkHelpFromLeft(nil, { pos = { x = st.x, y = st.y } })
    end
    return false
end

function DAppHost:onInkHelpFromLeft(_, ges)
    if self._help_fired_at and nowSeconds() - self._help_fired_at < 0.6 then return true end
    self._help_fired_at = nowSeconds()
    local ok, Ink = pcall(require, "appdock_inkhelp")
    if not ok then return false end
    local ids = self.dapp_ids or { self.dapp_id }
    local id = self.fullscreen_dapp_id or ids[1]
    if self.split and #ids == 2 and not self.fullscreen_dapp_id and ges and ges.pos
        and self._split_content_top and self._split_available then
        local boundary = self._split_content_top + self._split_available * (self.split_ratio or .5)
        if ges.pos.y > boundary then id = ids[2] end
    end
    local manager = self.manager
    local definition = (manager.definitions and manager.definitions[id]) or (manager.plugin_definitions and manager.plugin_definitions[id])
    local instance = manager.instances and manager.instances[id]
    local shown, err = pcall(Ink.show, {
        id = id, title = definition and definition.title or tostring(id), definition = definition,
        instance = instance, appdock = manager.appdock, start_y = ges and ges.pos and ges.pos.y,
    })
    if not shown then logger.warn("AppDock ink help failed", err) return false end
    return true
end

function DAppHost:onNavBackFromLeft()
    if not navigationGesturesEnabled(self) then return false end
    return self:goBack()
end

function DAppHost:onNavBackFromRight()
    if not navigationGesturesEnabled(self) then return false end
    return self:goBack()
end

function DAppHost:onRevealRecentApps()
    if navigationGesturesEnabled(self) then
        local started = self._nav_touch_time
        self._nav_touch_time = nil
        local fast = started and (nowSeconds() - started) < NAV_FAST_SWIPE_SECONDS
        if fast then
            self.manager:showHomeFromHost(self)
        else
            self.manager:showRecentsFromHost(self)
        end
        return true
    end
    if self.manager.appdock:isSimpleModeEnabled("focus_apps") then return false end
    self.manager:showRecentDrawer(self, self)
    return true
end

function DAppHost:setDAppFullscreen(id, enabled)
    local ids = self.dapp_ids or { self.dapp_id }
    if enabled then
        if self.fullscreen_dapp_id == id then return true end
        local found = false
        local saved_ids = {}
        for index, active_id in ipairs(ids) do
            saved_ids[index] = active_id
            if active_id == id then found = true end
        end
        if not found then return false end
        self.fullscreen_restore = {
            dapp_ids = saved_ids,
            dapp_id = self.dapp_id,
            split = self.split,
            split_ratio = self.split_ratio,
        }
        self.fullscreen_dapp_id = id
        self.dapp_ids, self.dapp_id, self.split = { id }, id, false
    else
        if self.fullscreen_dapp_id ~= id then return false end
        self.fullscreen_dapp_id = nil
        local saved = self.fullscreen_restore
        self.fullscreen_restore = nil
        if saved then
            self.dapp_ids, self.dapp_id = saved.dapp_ids, saved.dapp_id
            self.split, self.split_ratio = saved.split, saved.split_ratio
        end
    end
    if self.manager.active_host == self then
        self:rebuild()
        UIManager:setDirty(self, "ui")
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    end
    return true
end

function DAppHost:rebuild(preserve_active)
    applyTheme(self.manager.appdock)
    local width, height = self.dimen.w, self.dimen.h
    local expressive = type(self.manager.appdock.isExpressiveUiEnabled) == "function" and self.manager.appdock:isExpressiveUiEnabled()
    local ids = self.dapp_ids or { self.dapp_id }
    self.dapp_ids = ids
    local fullscreen = self.fullscreen_dapp_id == ids[1] and not self.split
    local appbar_height = fullscreen and 0 or (expressive and scale(58) or scale(52))
    local gesture_bar = navigationGesturesEnabled(self)
    local navigation_height = fullscreen and 0 or (gesture_bar and scale(22) or (expressive and scale(58) or scale(50)))
    local tabs_ok, Tabs = pcall(requireAppDockModule, "appdock_tabbar")
    local tab_bar = tabs_ok and ids[1] == "settings" and not self.split and not fullscreen
        and Tabs.enabled(self.manager.appdock)
    if tab_bar then navigation_height = Tabs.height() end
    local content_top, content_bottom = appbar_height, height - navigation_height
    if not preserve_active then
        for _, pane in ipairs(self.active_panes or {}) do
            self.manager:_safeDeactivate(nil, pane)
        end
    end
    self.active_panes = {}
    local pane_regions
    if self.split and #ids == 2 then
        local divider = scale(8)
        local available = math.max(1, content_bottom - content_top - divider)
        local minimum_height = math.min(math.max(scale(84), math.floor(available * .20)), math.floor(available / 2))
        local ratio = math.max(.20, math.min(.80, self.split_ratio or self:_initialSplitRatio()))
        local first_height = math.floor(available * ratio + .5)
        first_height = math.max(minimum_height, math.min(available - minimum_height, first_height))
        self.split_ratio = first_height / available
        self._split_content_top, self._split_available = content_top, available
        pane_regions = {
            Geom:new{ x = 0, y = content_top, w = width, h = first_height },
            Geom:new{ x = 0, y = content_top + first_height + divider, w = width, h = available - first_height },
        }
    else
        self.split = false
        self._split_content_top, self._split_available = nil, nil
        pane_regions = { Geom:new{ x = 0, y = content_top, w = width, h = math.max(1, content_bottom - content_top) } }
    end

    local primary_instance = self.manager.instances[ids[1]]
    local title = self.split and _("Split screen")
        or (primary_instance and primary_instance.definition and primary_instance.definition.title)
        or _("AppDock")
    local host_title = TextWidget:new{
        text = title,
        face = Font:getFace("smallinfofont", expressive and Theme.adjustText(self.manager.appdock, scale(17), scale(11)) or scale(17)),
        fgcolor = PALETTE.on_surface,
        bold = true,
        max_width = width - scale(100) - ((PetModule and PetModule.shownAt(self.manager.appdock, "app", ids[1]) and not self.split) and scale(48) or 0),
        padding = 0,
    }
    local host_title_y = math.max(scale(2), math.floor((appbar_height - host_title:getSize().h) / 2))
    host_title.overlap_offset = { expressive and scale(28) or scale(18), host_title_y }
    local quick_action = ActionChip:new{
        title = "", symbol = "⌄", width = scale(34), height = scale(34),
        background = expressive and PALETTE.primary or PALETTE.surface_variant,
        foreground = expressive and PALETTE.on_primary or PALETTE.on_variant,
        callback = function() self.manager:showQuickSettingsFromHost(self) end,
        overlap_offset = { width - (expressive and scale(52) or scale(46)), math.max(scale(4), math.floor((appbar_height - scale(34)) / 2)) },
    }
    local chrome = OverlapGroup:new{
        dimen = Geom:new{ w = width, h = height },
        allow_mirroring = false,
        Gradient.background(width, height, function()
            return FrameContainer:new{
                width = width, height = height, padding = 0, bordersize = 0,
                background = PALETTE.background,
                emptySizedWidget(width, height),
            }
        end),
    }
    if not fullscreen then
        table.insert(chrome, FrameContainer:new{
            width = width, height = appbar_height, padding = 0, bordersize = 0,
            background = PALETTE.surface,
            emptySizedWidget(width, appbar_height),
        })
        table.insert(chrome, host_title)
        table.insert(chrome, quick_action)
        if PetModule and PetModule.shownAt(self.manager.appdock, "app", ids[1]) and not self.split then
            local pet_size = math.min(scale(48), appbar_height - scale(4))
            local pet_widget = PetModule.safeWidget(self.manager.appdock, pet_size)
            if pet_widget then
                pet_widget.overlap_offset = {
                    width - (expressive and scale(52) or scale(46)) - pet_size - scale(8),
                    math.max(scale(2), math.floor((appbar_height - pet_size) / 2)),
                }
                table.insert(chrome, pet_widget)
            end
        end
    end
    if expressive and not fullscreen then
        table.insert(chrome, FrameContainer:new{
            width = width - scale(36), height = scale(42), padding = 0, bordersize = 0,
            radius = scale(21), background = PALETTE.surface_variant,
            emptySizedWidget(width - scale(36), scale(42)), overlap_offset = { scale(18), scale(8) },
        })
        table.remove(chrome, 3)
        table.remove(chrome, 3)
        table.insert(chrome, host_title)
        table.insert(chrome, quick_action)
    end

    for index, id in ipairs(ids) do
        local instance = self.manager:_instanceFor(id)
        local region = pane_regions[index]
        if instance and region then
            local context = self.manager:_newContext(self, instance, region)
            if instance.workspace_state ~= nil and instance.definition.restoreState and not instance._workspace_state_applied then
                pcall(instance.definition.restoreState, instance, instance.workspace_state, context)
                instance._workspace_state_applied = true
                instance.workspace_state = nil
            end
            local pane = self.manager:_buildPaneSafely(instance, context)
            instance.pane = pane
            instance.visible = true
            instance.in_split = self.split
            pane.overlap_offset = { region.x, region.y }
            table.insert(self.active_panes, pane)
            table.insert(chrome, pane)
            if instance.definition.host_kind == "plugin" then
                local overlay = self.manager:_buildPluginHostOverlay(instance, context)
                if overlay then
                    overlay.overlap_offset = { region.x, region.y }
                    table.insert(chrome, overlay)
                end
            end
        end
    end
    self.active_pane = self.active_panes[1]

    self._split_touch_range = nil
    if self.split then
        local divider_y = pane_regions[2].y - scale(3)
        local touch_padding = math.max(scale(18), scale(8))
        self._split_touch_range = Geom:new{
            x = 0, y = math.max(0, divider_y - touch_padding),
            w = width, h = scale(8) + 2 * touch_padding,
        }
        table.insert(chrome, SplitDivider:new{
            width = width, height = scale(8),
            overlap_offset = { 0, divider_y },
        })
    end

    local gesture_nav = navigationGesturesEnabled(self)
    if tab_bar then
        local bar = Tabs.widget(self.manager.appdock, "settings", width, self)
        bar.overlap_offset = { 0, height - navigation_height }
        table.insert(chrome, bar)
    elseif not fullscreen and gesture_nav then
        -- Gesture navigation: a thin bar with a pill, no buttons.
        local bar_height = scale(22)
        local bar_y = height - bar_height
        local pill_w, pill_h = scale(110), scale(5)
        table.insert(chrome, FrameContainer:new{
            width = width, height = bar_height, padding = 0, bordersize = 0,
            background = PALETTE.surface,
            emptySizedWidget(width, bar_height),
            overlap_offset = { 0, bar_y },
        })
        table.insert(chrome, FrameContainer:new{
            width = pill_w, height = pill_h, padding = 0, bordersize = 0,
            radius = math.floor(pill_h / 2), background = PALETTE.on_variant,
            emptySizedWidget(pill_w, pill_h),
            overlap_offset = { math.floor((width - pill_w) / 2), bar_y + math.floor((bar_height - pill_h) / 2) },
        })
    elseif not fullscreen then
        -- Android-style bar: Back, Home, Open apps, each a third of the full width.
        local navigation_y = height - navigation_height
        local side, gap = scale(8), scale(6)
        local chip_w = math.floor((width - 2 * side - 2 * gap) / 3)
        local chip_h = navigation_height - scale(10)
        local chip_y = navigation_y + math.floor((navigation_height - chip_h) / 2)
        table.insert(chrome, FrameContainer:new{
            width = width, height = navigation_height, padding = 0, bordersize = 0,
            background = PALETTE.surface,
            emptySizedWidget(width, navigation_height),
            overlap_offset = { 0, navigation_y },
        })
        table.insert(chrome, ActionChip:new{
            title = "", symbol = "◁", width = chip_w, height = chip_h,
            callback = function() self:goBack() end,
            overlap_offset = { side, chip_y },
        })
        table.insert(chrome, ActionChip:new{
            title = "", symbol = "○", width = chip_w, height = chip_h,
            callback = function() self.manager:showHomeFromHost(self) end,
            overlap_offset = { side + chip_w + gap, chip_y },
        })
        table.insert(chrome, ActionChip:new{
            title = "", symbol = "□", width = chip_w, height = chip_h,
            callback = function() self.manager:showRecentsFromHost(self) end,
            overlap_offset = { side + 2 * (chip_w + gap), chip_y },
        })
    end
    self.chrome_layout = {
        expressive = expressive,
        fullscreen = fullscreen,
        appbar_height = appbar_height,
        navigation_height = navigation_height,
        navigation_mode = gesture_nav and "gestures" or "buttons",
        has_navigation_pill = not fullscreen and gesture_nav,
    }
    if self._brightness_indicator then table.insert(chrome, self._brightness_indicator) end
    self:clear()
    self[1] = chrome
end

function DAppHost:onCloseWidget()
    self._closed = true
    self._brightness_generation = (self._brightness_generation or 0) + 1
    self.manager:detachHost(self)
    UIManager:setDirty("all", "ui")
end

function DAppHost:onClose()
    UIManager:close(self)
    return true
end

function DAppRecents:_bindKeys()
    bindGlobalPageKeys(self)
end

function DAppRecents:onBrightnessUp() return DeviceControls.setBrightness(10) ~= nil end
function DAppRecents:onBrightnessDown() return DeviceControls.setBrightness(-10) ~= nil end
function DAppRecents:onKeyRepeat(key) return handleGlobalPageKeyRepeat(self, key) end

function DAppRecents:_dockApps()
    local appdock = self.manager and self.manager.appdock
    local apps, seen = {}, {}
    if not appdock then return apps end
    local function add(list)
        for _, app in ipairs(list or {}) do
            if #apps >= 5 then return end
            if type(app) == "table" and type(app.id) == "string" and not seen[app.id]
                    and app.id ~= "system:manage" and app.id ~= "system:open_apps" then
                apps[#apps + 1], seen[app.id] = app, true
            end
        end
    end
    if type(appdock.getPinnedApps) == "function" then
        local ok, pinned = pcall(appdock.getPinnedApps, appdock)
        if ok then add(pinned) end
    end
    return apps
end

function DAppRecents:_closeAll()
    local ids = {}
    for _, app in ipairs(self.manager:getOpenApps()) do ids[#ids + 1] = app.id end
    for _, id in ipairs(ids) do self.manager:closeDApp(id) end
    UIManager:close(self)
    UIManager:nextTick(function() self.manager.appdock:showHome(true) end)
end

function DAppRecents:onClose()
    UIManager:close(self)
    UIManager:nextTick(function() self.manager.appdock:showHome(true) end)
    return true
end

function DAppRecents:onRevealRecentApps()
    if self.manager.appdock:isSimpleModeEnabled("focus_apps") then return false end
    self.manager:showRecentDrawer(self, self)
    return true
end

-- Rotation (9.6.0): every full-screen host rebuilds itself for the new screen
-- size (see appdock_rotation.lua). The sheets and drawers are transient, so a
-- plain rebuild is enough.
-- InkUI look, gestures and animations of the open-apps screen.
require("appdock_inkrecents").attach(DAppRecents, recentsMetrics)

Rotation.attach(DAppHost, { relayout = function(self) self:rebuild(true) end })
Rotation.attach(DAppWindowHost, { relayout = function(self)
    -- Window rectangles are absolute pixels of the old orientation.
    for id, state in pairs(self.window_states or {}) do
        if type(state) == "table" then
            state.rect = self.manager:_windowGeometry(id, self.dimen)
            state.windowed_rect = nil
            state.fullscreen = state.fullscreen == true
        end
    end
    self:rebuild(true)
end })
Rotation.attach(RecentDrawer, { relayout = function(self) self:build() end, close_on_failure = true })
Rotation.attach(AllAppsDrawer, { relayout = function(self) self:build() end, close_on_failure = true })
Rotation.attach(DAppRecents, { relayout = function(self) self:build() end, close_on_failure = true })

return DAppManager
