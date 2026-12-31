-- AppDock-owned modal surfaces. These deliberately avoid KOReader's
-- ButtonDialog/InputDialog/ConfirmBox/InfoMessage widgets while keeping the
-- small constructor/callback contracts used by AppDock's existing call sites.
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local ImageWidget
pcall(function() ImageWidget = require("ui/widget/imagewidget") end)
local Screen = Device.screen
-- The spinner and the percentage are redrawn with the fast E-Ink waveform,
-- which only renders the eight pure colors: they are dithered like every other
-- fast animation (see appdock_dither.lua). Idempotent, so repainting is safe.
local Dither
pcall(function() Dither = require("appdock_dither") end)
local function ditherRegion(bb, x, y, w, h)
    if not Dither or not bb then return end
    pcall(Dither.apply, bb, { x = math.floor(x), y = math.floor(y), w = math.ceil(w), h = math.ceil(h) })
end
local function scale(n) return Screen:scaleBySize(n) end
local function clamp(n, lo, hi) return math.max(lo, math.min(hi, n)) end
local function rgb(hex, alpha, fallback)
    local red = tonumber(hex:sub(2, 3), 16)
    local green = tonumber(hex:sub(4, 5), 16)
    local blue = tonumber(hex:sub(6, 7), 16)
    if Blitbuffer.ColorRGB32 ~= nil then
        local ok, value = pcall(Blitbuffer.ColorRGB32, red, green, blue, alpha or 255)
        if ok and value then return value end
    end
    return fallback or Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK
end
local GRAY = {
    olive = Blitbuffer.COLOR_GRAY_8 or Blitbuffer.COLOR_DARK_GRAY,
    olive_dark = Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK,
    olive_soft = Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE,
    glass = Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE,
    panel = Blitbuffer.COLOR_WHITE, ink = Blitbuffer.COLOR_BLACK,
    muted = Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK,
    outline = Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_GRAY_8,
    disabled = Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE,
}
local color_enabled = false
if Screen and type(Screen.isColorEnabled) == "function" then
    local ok, value = pcall(Screen.isColorEnabled, Screen)
    color_enabled = ok and value == true
end
local function dialogColor(hex, alpha, grayscale)
    return color_enabled and rgb(hex, alpha, grayscale) or grayscale
end
-- Dialog colors follow the active AppDock color theme. COLORS is refreshed in
-- place whenever a dialog is created (and while it paints), so a theme change
-- is picked up by the next dialog without restarting anything.
local okTheme, Theme = pcall(require, "appdock_theme")
if not okTheme or type(Theme) ~= "table" or type(Theme.getHexRoles) ~= "function" then Theme = nil end
local DEFAULT_ROLES = {
    background = "#FBFCF8", surface = "#E7E8E3", surface_variant = "#E8EDDE",
    primary = "#667744", on_primary = "#FFFFFF", on_background = "#26301D",
    on_variant = "#26301D", outline = "#A8B196",
}
local COLORS = {}
local veil_tint, glass_tint = { 238, 241, 229 }, { 248, 250, 242 }
local shadow_hex = "#DCE2D1"
local function hexChannels(hex)
    return tonumber(hex:sub(2, 3), 16), tonumber(hex:sub(4, 5), 16), tonumber(hex:sub(6, 7), 16)
end
-- Loading dialog palette: the spinner spokes fade from `head` (the spoke that is
-- "active" right now) to `tail`. refreshColors() derives both from the theme.
local SPIN = { head = "#2F3D1E", tail = "#D5DBC8" }
local function blendHex(first, second, amount)
    local r1, g1, b1 = hexChannels(first)
    local r2, g2, b2 = hexChannels(second)
    local function channel(a, b) return clamp(math.floor(a + (b - a) * amount + .5), 0, 255) end
    return string.format("#%02X%02X%02X", channel(r1, r2), channel(g1, g2), channel(b1, b2))
end
local function refreshColors()
    -- Color support is decided when a dialog opens, not when this file is
    -- loaded: the screen's color mode is not final yet at plugin load time.
    if Screen and type(Screen.isColorEnabled) == "function" then
        local ok, value = pcall(Screen.isColorEnabled, Screen)
        color_enabled = ok and value == true
    end
    local roles = DEFAULT_ROLES
    if Theme then
        local ok, value = pcall(Theme.getHexRoles)
        if ok and type(value) == "table" and value.background then roles = value end
    end
    local function role(name) return roles[name] or DEFAULT_ROLES[name] end
    local mix = Theme and Theme.mixHex or function(first) return first end
    local background, ink = role("background"), role("on_background")
    local primary = role("primary")
    local soft = role("surface_variant")
    local muted = mix(ink, background, .62)
    local outline = role("outline")
    local disabled = role("surface")
    shadow_hex = mix(background, ink, .86)
    veil_tint = { hexChannels(background) }
    glass_tint = veil_tint
    COLORS.olive = dialogColor(primary, 255, GRAY.olive)
    COLORS.olive_dark = dialogColor(mix(role("on_primary"), primary, .45), 255, GRAY.olive_dark)
    COLORS.olive_soft = dialogColor(soft, 255, GRAY.olive_soft)
    COLORS.glass = dialogColor(background, 168, GRAY.glass)
    COLORS.panel = dialogColor(background, 255, GRAY.panel)
    COLORS.ink = dialogColor(ink, 255, GRAY.ink)
    COLORS.muted = dialogColor(muted, 255, GRAY.muted)
    COLORS.outline = dialogColor(outline, 255, GRAY.outline)
    COLORS.disabled = dialogColor(disabled, 255, GRAY.disabled)
    COLORS.on_olive = dialogColor(role("on_primary"), 255, GRAY.panel)
    COLORS.on_soft = dialogColor(role("on_variant"), 255, GRAY.ink)
    SPIN.head = blendHex(primary, ink, .2)
    SPIN.tail = blendHex(primary, background, .84)
    -- Grayscale panels: derive the fixed grays from the theme palette so a dark
    -- design never ends up with dark text on a dark card.
    if not color_enabled and Theme and Theme.getPalette then
        local ok, palette = pcall(Theme.getPalette)
        if ok and type(palette) == "table" then
            COLORS.panel = palette.background or COLORS.panel
            COLORS.ink = palette.on_background or COLORS.ink
            COLORS.olive = palette.primary or COLORS.olive
            COLORS.on_olive = palette.on_primary or COLORS.on_olive
            COLORS.olive_soft = palette.surface_variant or COLORS.olive_soft
            COLORS.on_soft = palette.on_variant or COLORS.on_soft
        end
    end
    return COLORS
end
refreshColors()
local function drawRectRGB32(bb, x, y, width, height, fill)
    -- KOReader's BlitBuffer exposes paintRectRGB32 (rather than drawRectRGB32).
    -- Keep every custom RGB fill on that path; grayscale targets use paintRect.
    if color_enabled and bb.paintRectRGB32 then
        return bb:paintRectRGB32(x, y, width, height, fill)
    end
    return bb:paintRect(x, y, width, height, fill)
end
local function drawRoundedRect(bb, x, y, width, height, radius, fill)
    width, height = math.max(1, math.floor(width)), math.max(1, math.floor(height))
    radius = math.max(0, math.min(math.floor(radius or 0), math.floor(width / 2), math.floor(height / 2)))
    if radius == 0 then drawRectRGB32(bb, x, y, width, height, fill); return end
    for row = 0, height - 1 do
        local inset = 0
        if row < radius then
            local dy = radius - row - .5
            inset = math.max(0, math.ceil(radius - math.sqrt(math.max(0, radius * radius - dy * dy))))
        elseif row >= height - radius then
            local dy = row - (height - radius) + .5
            inset = math.max(0, math.ceil(radius - math.sqrt(math.max(0, radius * radius - dy * dy))))
        end
        drawRectRGB32(bb, x + inset, y + row, math.max(1, width - 2 * inset), 1, fill)
    end
end
local function drawGlassRoundedRect(bb, x, y, width, height, radius, opaque_fallback)
    width, height = math.max(1, math.floor(width)), math.max(1, math.floor(height))
    radius = math.max(0, math.min(math.floor(radius or 0), math.floor(width / 2), math.floor(height / 2)))
    local scratch
    if not bb.blendRectRGB32 and bb.addblitFrom and Blitbuffer.new and bb.getType then
        local ok, buffer = pcall(Blitbuffer.new, width, 1, bb:getType())
        if ok and buffer then scratch = buffer; pcall(scratch.fill, scratch, COLORS.panel) end
    end
    local glass_color
    if bb.blendRectRGB32 and Blitbuffer.ColorRGB32 ~= nil then
        local ok, value = pcall(Blitbuffer.ColorRGB32, glass_tint[1], glass_tint[2], glass_tint[3], 202)
        if ok then glass_color = value end
    end
    for row = 0, height - 1 do
        local inset = 0
        if row < radius then
            local dy = radius - row - .5
            inset = math.max(0, math.ceil(radius - math.sqrt(math.max(0, radius * radius - dy * dy))))
        elseif row >= height - radius then
            local dy = row - (height - radius) + .5
            inset = math.max(0, math.ceil(radius - math.sqrt(math.max(0, radius * radius - dy * dy))))
        end
        local row_x, row_width = x + inset, math.max(1, width - 2 * inset)
        if glass_color then
            local ok = pcall(bb.blendRectRGB32, bb, row_x, y + row, row_width, 1, glass_color)
            if not ok then bb:paintRect(row_x, y + row, row_width, 1, opaque_fallback) end
        elseif scratch then
            local ok = pcall(bb.addblitFrom, bb, scratch, row_x, y + row, 0, 0, row_width, 1, .78)
            if not ok then bb:paintRect(row_x, y + row, row_width, 1, opaque_fallback) end
        else
            bb:paintRect(row_x, y + row, row_width, 1, opaque_fallback)
        end
    end
    if scratch and scratch.free then pcall(scratch.free, scratch) end
end
-- Dialogs no longer dim the page behind them.
local function paintFrostedVeil() end
local function textWidth(face, text, fallback)
    if face and face.getWidth then
        local ok, width = pcall(face.getWidth, face, text)
        if ok and type(width) == "number" then return width end
    end
    return #text * fallback * 0.52
end
local function wrapText(text, width, face, size)
    local wrapped = {}
    local fallback = scale(size)
    for paragraph in (tostring(text or "") .. "\n"):gmatch("(.-)\n") do
        if paragraph == "" then
            wrapped[#wrapped + 1] = ""
        else
            local line = ""
            for word in paragraph:gmatch("%S+") do
                -- Break an unusually long token at UTF-8 codepoint boundaries
                -- rather than letting TextWidget silently clip it at max_width.
                if textWidth(face, word, fallback) > width then
                    if line ~= "" then wrapped[#wrapped + 1] = line; line = "" end
                    local chunk, position = "", 1
                    while position <= #word do
                        local byte = word:byte(position) or 0
                        local char_width = byte >= 240 and 4 or (byte >= 224 and 3 or (byte >= 192 and 2 or 1))
                        local character = word:sub(position, position + char_width - 1)
                        local candidate = chunk .. character
                        if chunk ~= "" and textWidth(face, candidate, fallback) > width then
                            wrapped[#wrapped + 1] = chunk
                            chunk = character
                        else
                            chunk = candidate
                        end
                        position = position + char_width
                    end
                    line = chunk
                else
                local candidate = line == "" and word or line .. " " .. word
                if line ~= "" and textWidth(face, candidate, fallback) > width then
                    wrapped[#wrapped + 1] = line
                    line = word
                else
                    line = candidate
                end
                end
            end
            if line ~= "" then wrapped[#wrapped + 1] = line end
        end
    end
    return table.concat(wrapped, "\n")
end
local function textWidget(text, width, size, bold, foreground)
    local face = Font:getFace(bold and "cfont" or "smallinfofont", scale(size))
    return TextWidget:new{
        text = tostring(text or ""), face = face,
        fgcolor = foreground or Blitbuffer.COLOR_BLACK, bold = bold or false, padding = 0, max_width = width,
    }
end
local function bodyTextWidget(text, width, size, foreground, bold)
    local face = Font:getFace(bold and "cfont" or "smallinfofont", scale(size))
    local wrapped = wrapText(text, width, face, size)
    local lines = {}
    for line in (wrapped .. "\n"):gmatch("(.-)\n") do
        lines[#lines + 1] = TextWidget:new{
            text = line, face = face,
            fgcolor = foreground or Blitbuffer.COLOR_BLACK, padding = 0, max_width = width, bold = bold or false,
        }
    end
    -- Empty TextWidgets may report a zero-height size on some KOReader builds.
    -- Keep a full line slot for them so the paragraph/page counter after a
    -- deliberate blank line cannot overlap the preceding text.
    local line_height = scale(size + 4)
    for _, line in ipairs(lines) do
        local dims = line.getSize and line:getSize()
        if dims and type(dims.h) == "number" then
            line_height = math.max(line_height, dims.h)
        end
    end
    return {
        -- Keep the wrapped source for diagnostics and callers, but render each
        -- line as its own TextWidget. KOReader TextWidget is not consistently
        -- multiline across device builds, even when given explicit newlines.
        text = wrapped,
        lines = lines,
        line_height = line_height,
        getSize = function(self)
            return { w = width, h = #self.lines * self.line_height }
        end,
        paintTo = function(self, bb, x, y)
            local line_y = y
            for _, line in ipairs(self.lines) do
                line:paintTo(bb, x, line_y)
                line_y = line_y + self.line_height
            end
        end,
    }
end
local Modal = InputContainer:extend{ mode=nil, title=nil, text=nil, image=nil, image_alt=nil, buttons=nil, duration=nil }
function Modal:init()
    self.mode = self.mode or "buttons"
    if self.mode == "input" and not self.text then self.text = self.description end
    local screen = Screen.getSize and Screen:getSize()
        or { w=(Screen.getWidth and Screen:getWidth() or Screen.width or 600),
            h=(Screen.getHeight and Screen:getHeight() or Screen.height or 800) }
    self.screen_w, self.screen_h = screen.w, screen.h
    self.dimen = Geom:new{ x=0, y=0, w=screen.w, h=screen.h }
    self.margin = math.max(scale(10), math.min(scale(18), math.floor(screen.w / 12)))
    self.card_w = math.max(1, math.min(math.max(1, screen.w - self.margin * 2), scale(560)))
    self.card_x = math.floor((screen.w - self.card_w) / 2)
    self.max_card_h = math.max(scale(120), screen.h - self.margin * 2)
    self.content_w = self.card_w - scale(36)
    refreshColors()
    self.palette = COLORS
    self.gray = GRAY
    self.corner = scale(16)
    if self.mode == "loading" then return self:_initLoading() end
    self.image_widget = nil
    self.image_w = 0
    self.image_h = 0
    if self.image and ImageWidget then
        local image_file = io.open(self.image, "rb")
        if image_file then
            image_file:close()
            local ok, widget = pcall(ImageWidget.new, ImageWidget, {
                file = self.image,
                -- The packaged preview is square. Keep the widget's target box
                -- square instead of passing a wide-and-short rectangle, which
                -- makes ImageWidget stretch the bitmap on some KOReader builds.
                width = scale(88),
                height = scale(88),
                scale_factor = 0,
                file_do_cache = false,
            })
            if ok and widget then
                self.image_widget = widget
                self.image_w = scale(88)
                self.image_h = scale(88)
            end
        end
    end
    self.input_h = self.mode == "input" and scale(56) or 0
    self.row_h = scale(46)
    self.footer_h = scale(52)
    self.rows = self:_normalizeRows(self.buttons or {})
    if self.mode == "confirm" then
        self.rows = { {
            { text=self.ok_text or _("OK"), callback=self.ok_callback, is_default=true },
            { text=self.cancel_text or _("Cancel"), callback=self.cancel_callback },
        } }
        for _, extra in ipairs(self.extra_rows or {}) do self.rows[#self.rows+1] = extra end
        self.rows = self:_normalizeRows(self.rows)
    elseif self.mode == "info" then
        self.rows = { { { text=_("Done"), callback=function() self:close() end } } }
    end
    self:_measureButtonRows()
    self:_style()
    self:_paginate()
    self._hits = {}
    self.ges_events = { TapAppDockModal = { GestureRange:new{ ges="tap", range=function() return self.dimen end } } }
    local DeviceModule = Device
    if DeviceModule.hasKeys and DeviceModule:hasKeys() and DeviceModule.input and DeviceModule.input.group then
        local back = DeviceModule.input.group.Back
        if back then self.key_events = { CloseAppDockModal = { back } } end
    end
    if self.mode == "input" then
        self.input_value = tostring(self.input or "")
        self.input_widget = { onShowKeyboard=function() return self:onShowKeyboard() end }
        self._input_widget = self.input_widget
    end
    if self.mode == "info" and self.duration ~= 0 and UIManager.scheduleIn then
        local delay = tonumber(self.duration) or 3.5
        self._auto_close = function() if not self._closed then self:close() end end
        UIManager:scheduleIn(delay, self._auto_close)
    end
end
-- ---------------------------------------------------------------------------
-- Loading dialog: title, optional percentage, a spinner made of spokes whose
-- colors travel around the circle, and the status text underneath.
-- ---------------------------------------------------------------------------
local SPOKES, SPIN_INTERVAL = 8, 0.2
local function isGerman()
    local ok, value = pcall(function() return G_reader_settings and G_reader_settings:readSetting("language") end)
    return ok and type(value) == "string" and value:sub(1, 2) == "de"
end
local function isLoadingText(text)
    if type(text) ~= "string" then return false end
    local first = (text:match("^[^\n]*") or ""):gsub("%s+$", "")
    local tail = first:sub(-3)
    return tail == "…" or tail == "..."
end
local function stripEllipsis(text)
    text = tostring(text or ""):gsub("%s+$", "")
    return (text:gsub("…$", ""):gsub("%.%.%.$", ""):gsub("%s+$", ""))
end
-- Pick a heading for loading messages that did not bring their own title.
local function loadingTitle(text)
    local lower = tostring(text or ""):lower()
    local de = isGerman()
    if lower:find("wi%-?fi") or lower:find("network") or lower:find("netzwerk") or lower:find("ip address")
        or lower:find("authenticat") or lower:find("connectivity") then return "Wi-Fi" end
    if lower:find("catalog") or lower:find("katalog") then return "AppStore" end
    if lower:find("dguard") then return "DGuard" end
    if lower:find("search") or lower:find("such") then return de and "Suche" or "Search" end
    if lower:find("download") then return de and "Download" or "Download" end
    return de and "Bitte warten" or _("Please wait")
end
local function spokeColor(k)
    local t = k / (SPOKES - 1)
    if color_enabled then return rgb(blendHex(SPIN.head, SPIN.tail, t), 255, COLORS.ink) end
    local dark_panel = false
    pcall(function() dark_panel = COLORS.panel:getColor8().a < 128 end)
    local lo, hi = 0x18, 0xC8
    local value = math.floor(lo + (hi - lo) * t)
    if dark_panel then value = 255 - value end
    return (Blitbuffer.Color8 and Blitbuffer.Color8(value)) or COLORS.ink
end
local function drawSpoke(bb, cx, cy, angle, r1, r2, thick, color)
    local dx, dy = math.cos(angle), math.sin(angle)
    local step = math.max(1, math.floor(thick / 3))
    local r = r1
    while true do
        if r > r2 then r = r2 end
        local px, py = cx + dx * r, cy + dy * r
        drawRoundedRect(bb, math.floor(px - thick / 2 + .5), math.floor(py - thick / 2 + .5),
            thick, thick, math.floor(thick / 2), color)
        if r >= r2 then break end
        r = r + step
    end
end
local function paintCentered(bb, widget, x, width, y)
    local dims = widget.getSize and widget:getSize() or { w = width }
    widget:paintTo(bb, x + math.max(0, math.floor((width - (dims.w or width)) / 2)), y)
end
function Modal:_layoutLoading()
    local pad = scale(18)
    self.card_w = math.max(1, math.min(self.card_w, scale(340)))
    self.card_x = math.floor((self.screen_w - self.card_w) / 2)
    self.pad = pad
    local inner = self.card_w - pad * 2
    self.title_lines = bodyTextWidget(self.title, inner, 18, COLORS.ink)
    self.title_h = math.max(scale(28), self.title_lines:getSize().h)
    self.rule_y = scale(16) + self.title_h + scale(4)
    local y = self.rule_y + scale(3) + scale(10)
    if self.percent ~= nil then
        self.percent_y, self.percent_h = y, scale(30)
        y = y + self.percent_h + scale(6)
    else
        self.percent_y, self.percent_h = nil, 0
    end
    self.spin_r = scale(28)
    self.spin_thick = math.max(scale(4), math.floor(self.spin_r * .17))
    local box = (self.spin_r + self.spin_thick) * 2
    self.spin_y, self.spin_box = y, box
    y = y + box + scale(10)
    self.body_widget = bodyTextWidget(self.text, inner, 14, COLORS.ink)
    self.body_y = y
    self.body_h = math.min(self.body_widget:getSize().h, math.floor(self.max_card_h * .4))
    self.card_h = math.min(self.max_card_h, y + self.body_h + scale(18))
    self.card_y = math.floor((self.screen_h - self.card_h) / 2)
    local cx = self.card_x + math.floor(self.card_w / 2)
    self.anim_region = Geom:new{ x = cx - box / 2 - 1, y = self.card_y + self.spin_y - 1, w = box + 2, h = box + 2 }
    if self.percent_h > 0 then
        self.percent_region = Geom:new{ x = self.card_x + pad, y = self.card_y + self.percent_y,
            w = inner, h = self.percent_h }
    else
        self.percent_region = nil
    end
end
function Modal:_initLoading()
    self.title = self.title or loadingTitle(self.text)
    if self.percent ~= nil then self.percent = clamp(math.floor(tonumber(self.percent) or 0), 0, 100) end
    if not self.text or self.text == "" then
        self.text = isGerman() and "Wird geladen…" or _("Loading…")
    end
    self.phase = 0
    self._painted_full = false
    self:_layoutLoading()
    self._hits = {}
    self.ges_events = { TapAppDockModal = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } } }
    if Device.hasKeys and Device:hasKeys() and Device.input and Device.input.group then
        local back = Device.input.group.Back
        if back then self.key_events = { CloseAppDockModal = { back } } end
    end
    -- Callers normally close the dialog themselves. The timer is only a safety
    -- net so a forgotten dialog cannot cover the screen forever (duration = 0
    -- turns it off, as before).
    local delay = self.duration
    if delay == nil then delay = 20 end
    delay = tonumber(delay) or 20
    if delay > 0 and UIManager.scheduleIn then
        self._auto_close = function() if not self._closed then self:close() end end
        UIManager:scheduleIn(delay, self._auto_close)
    end
end
function Modal:_startAnim()
    if self._tick or self._closed or self.mode ~= "loading" or not UIManager.scheduleIn then return end
    self._tick = function()
        if self._closed then self._tick = nil; return end
        self.phase = (self.phase + 1) % SPOKES
        self._tick_only = true
        UIManager:setDirty(self, "fast", self.anim_region)
        UIManager:scheduleIn(SPIN_INTERVAL, self._tick)
    end
    UIManager:scheduleIn(SPIN_INTERVAL, self._tick)
end
function Modal:_stopAnim()
    if self._tick and UIManager.unschedule then UIManager:unschedule(self._tick) end
    self._tick = nil
end
-- Update the percentage shown above the spinner (nil hides it).
function Modal:setPercent(value, immediate)
    if self.mode ~= "loading" then return end
    if value ~= nil then value = clamp(math.floor(tonumber(value) or 0), 0, 100) end
    if value == self.percent then return end
    local had = self.percent ~= nil
    self.percent = value
    if (value ~= nil) ~= had then
        self:_layoutLoading()
        self._painted_full = false
        UIManager:setDirty(self, "ui")
    else
        self._tick_only = true
        UIManager:setDirty(self, "fast", self.percent_region)
    end
    if immediate and UIManager.forceRePaint then UIManager:forceRePaint() end
end
function Modal:setText(text)
    if self.mode ~= "loading" then return end
    self.text = tostring(text or "")
    self:_layoutLoading()
    self._painted_full = false
    UIManager:setDirty(self, "ui")
end
function Modal:_paintLoadingDynamic(bb)
    local pad = self.pad
    if self.percent ~= nil and self.percent_region then
        local region = self.percent_region
        drawRectRGB32(bb, region.x, region.y, region.w, region.h, COLORS.panel)
        local label = textWidget(string.format("%d %%", self.percent), region.w, 20, true, COLORS.ink)
        paintCentered(bb, label, region.x, region.w, region.y + math.floor((region.h - (label:getSize().h or 0)) / 2))
        ditherRegion(bb, region.x, region.y, region.w, region.h)
    end
    local region = self.anim_region
    drawRectRGB32(bb, math.floor(region.x), region.y, math.ceil(region.w), region.h, COLORS.panel)
    local cx = self.card_x + math.floor(self.card_w / 2)
    local cy = self.card_y + self.spin_y + math.floor(self.spin_box / 2)
    local r2 = self.spin_r
    local r1 = math.floor(r2 * .38)
    for spoke = 0, SPOKES - 1 do
        -- The brightest spoke is `phase`; the ones behind it fade out, so the
        -- color band wanders clockwise around the circle.
        local k = (self.phase - spoke) % SPOKES
        local angle = -math.pi / 2 + spoke * (2 * math.pi / SPOKES)
        drawSpoke(bb, cx, cy, angle, r1, r2, self.spin_thick, spokeColor(k))
    end
    ditherRegion(bb, region.x, region.y, region.w, region.h)
end
function Modal:_paintLoading(bb)
    local tick_only = self._tick_only and self._painted_full
    self._tick_only = false
    refreshColors()
    if tick_only then self:_paintLoadingDynamic(bb); return end
    paintFrostedVeil(bb, self.screen_w, self.screen_h)
    local pad = self.pad
    drawRoundedRect(bb, self.card_x + scale(2), self.card_y + scale(4), self.card_w, self.card_h, self.corner,
        dialogColor(shadow_hex, 255, GRAY.disabled))
    -- Opaque card: the animation repaints small patches of it, which must match.
    drawRoundedRect(bb, self.card_x, self.card_y, self.card_w, self.card_h, self.corner, COLORS.outline)
    drawRoundedRect(bb, self.card_x + 1, self.card_y + 1, self.card_w - 2, self.card_h - 2, self.corner, COLORS.panel)
    self.title_lines:paintTo(bb, self.card_x + pad, self.card_y + scale(16))
    drawRoundedRect(bb, self.card_x + pad, self.card_y + self.rule_y, self.card_w - 2 * pad, scale(2), scale(1), COLORS.olive)
    self:_paintLoadingDynamic(bb)
    local inner = self.card_w - pad * 2
    local line_y = self.card_y + self.body_y
    for _, line in ipairs(self.body_widget.lines) do
        paintCentered(bb, line, self.card_x + pad, inner, line_y)
        line_y = line_y + self.body_widget.line_height
    end
    -- The whole card (shadow included) is dithered once, so the static part
    -- and the animated patches use the same eight fast colors.
    ditherRegion(bb, self.card_x - 2, self.card_y, self.card_w + scale(6), self.card_h + scale(6))
    self._painted_full = true
end
-- Radio buttons and checkboxes in choice dialogs. A button with `radio = true`
-- or `checkbox = true` and `checked = <bool>` is drawn with a real indicator.
local function drawLine(bb, x1, y1, x2, y2, thick, color)
    local steps = math.max(1, math.floor(math.max(math.abs(x2 - x1), math.abs(y2 - y1))))
    for i = 0, steps do
        local t = i / steps
        local px, py = x1 + (x2 - x1) * t, y1 + (y2 - y1) * t
        drawRoundedRect(bb, math.floor(px - thick / 2 + .5), math.floor(py - thick / 2 + .5), thick, thick,
            math.floor(thick / 2), color)
    end
end
local function drawRadio(bb, x, y, size, checked)
    local ring = math.max(2, scale(2))
    drawRoundedRect(bb, x, y, size, size, size / 2, COLORS.ink)
    drawRoundedRect(bb, x + ring, y + ring, size - 2 * ring, size - 2 * ring, (size - 2 * ring) / 2, COLORS.panel)
    if checked then
        local dot = math.floor(size * .5)
        local off = math.floor((size - dot) / 2)
        drawRoundedRect(bb, x + off, y + off, dot, dot, dot / 2, COLORS.olive_dark)
    end
end
local function drawCheckbox(bb, x, y, size, checked)
    local ring = math.max(2, scale(2))
    local radius = math.max(2, math.floor(size * .22))
    drawRoundedRect(bb, x, y, size, size, radius, COLORS.ink)
    drawRoundedRect(bb, x + ring, y + ring, size - 2 * ring, size - 2 * ring, math.max(1, radius - 1),
        checked and COLORS.olive or COLORS.panel)
    if checked then
        local thick = math.max(2, math.floor(size * .13))
        drawLine(bb, x + size * .24, y + size * .54, x + size * .43, y + size * .72, thick, COLORS.on_olive)
        drawLine(bb, x + size * .43, y + size * .72, x + size * .77, y + size * .30, thick, COLORS.on_olive)
    end
end
function Modal:_normalizeRows(rows)
    local normalized = {}
    for _, row in ipairs(rows or {}) do
        local cells = {}
        if row.text then
            cells[1] = row
        else
            for _, button in ipairs(row or {}) do
                if type(button) == "table" then cells[#cells+1] = button end
            end
        end
        -- The renderer intentionally has at most two columns. Splitting wider
        -- caller-provided rows prevents overlapping labels and keeps each
        -- choice finger-sized on smaller E-Ink readers.
        for first = 1, #cells, 2 do
            local normalized_row = { cells[first] }
            if cells[first + 1] then normalized_row[#normalized_row + 1] = cells[first + 1] end
            if normalized_row[1] then normalized[#normalized + 1] = normalized_row end
        end
    end
    return normalized
end
function Modal:_measureButtonRows()
    self.row_heights, self.button_labels = {}, {}
    local pad, gap = scale(18), scale(6)
    local inner = self.card_w - 2 * pad
    for row_index, row in ipairs(self.rows) do
        local columns = #row > 1 and 2 or 1
        local cell_width = columns == 1 and inner or math.floor((inner - gap) / 2)
        local line_height, row_height = scale(17), scale(42)
        self.button_labels[row_index] = {}
        for col, button in ipairs(row) do
            local indicator = (button.radio or button.checkbox) and scale(30) or 0
            local label = bodyTextWidget(tostring(button.text or ""), cell_width - scale(18) - indicator, 13, COLORS.ink)
            self.button_labels[row_index][col] = label
            row_height = math.max(row_height, label:getSize().h + scale(12))
        end
        self.row_heights[row_index] = row_height + scale(4)
    end
end
function Modal:_paginate()
    local text_pages = self:_pageText()
    local fixed = self.top_h + self.footer_h + scale(14) + self.input_h
    local available = math.max(scale(38), self.max_card_h - fixed)
    self.page_ranges = {}
    local first, height = 1, 0
    for index, row_height in ipairs(self.row_heights) do
        if height > 0 and height + row_height > available then
            self.page_ranges[#self.page_ranges + 1] = { first = first, last = index - 1, rows_height = height }
            first, height = index, 0
        end
        height = height + math.min(row_height, available)
    end
    if #self.row_heights > 0 then
        self.page_ranges[#self.page_ranges + 1] = { first = first, last = #self.row_heights, rows_height = height }
    end
    if #self.page_ranges == 0 then self.page_ranges[1] = { first = 1, last = 0, rows_height = 0 } end
    self.pages = math.max(#self.page_ranges, text_pages)
    self.page = clamp(self.page or 1, 1, self.pages)
    local current = self.page_ranges[math.min(self.page, #self.page_ranges)]
    self.card_h = math.min(self.max_card_h, fixed + current.rows_height)
    self.card_y = math.floor((self.screen_h - self.card_h) / 2)
end

function Modal:getInputText() return self.input_value or "" end
function Modal:setInputText(value)
    self.input_value = tostring(value or "")
    self.input = self.input_value
end
function Modal:_showNativeKeyboard() return false end -- KOReader dialogs were removed
function Modal:onShowKeyboard()
    if self.appdock_keyboard_attached then return false end
    local Keyboard = require("appdock_keyboard")
    local keyboard_options = self.appdock_keyboard_options or {
        title = self.title,
        placeholder = self.input_hint,
        numeric_only = self.input_type == "number",
        secure = self.secure,
    }
    local attached = Keyboard.attach(self, keyboard_options)
    if attached then return self:onShowKeyboard() end
    return self:_showNativeKeyboard()
end
function Modal:close()
    if self._closed then return end
    self._closed = true
    self:_stopAnim()
    if self._auto_close then if UIManager.unschedule then UIManager:unschedule(self._auto_close) end; self._auto_close=nil end
    UIManager:close(self)
end
function Modal:onCloseWidget() self._closed=true; self:_freeSlideCache(); if self._step then UIManager:unschedule(self._step) end; if self._base then self._base:free(); self._base=nil end; if self._plain then self._plain:free(); self._plain=nil end; self:_stopAnim(); if self.dismiss_callback and not self._dismissed then self._dismissed=true; pcall(self.dismiss_callback) end; if self._auto_close then if UIManager.unschedule then UIManager:unschedule(self._auto_close) end; self._auto_close=nil end end
function Modal:onCloseAppDockModal() self:close(); return true end
-- A held physical page key may keep repeating after a power modal is opened.
-- Consume those repeats here instead of letting KOReader dispatch them through
-- a newly replaced widget tree.
function Modal:onKeyRepeat() return true end
-- Short press animation: the tapped button turns to its "pressed" look, is
-- refreshed on its own (small fast refresh), and the action runs right after.
function Modal:_buttonCallback(button, hit)
    if not button or button.enabled == false or button.disabled then return true end
    if self._pressed then return true end
    if hit and not self._closed and UIManager.scheduleIn and not self._no_press_anim then
        self._pressed = button
        local region = Geom:new{ x = hit.x - 2, y = hit.y - 2, w = hit.w + 4, h = hit.h + 2 }
        local ok = pcall(function()
            UIManager:setDirty(self, "fast", region)
            if UIManager.forceRePaint then UIManager:forceRePaint() end
        end)
        if ok then
            UIManager:scheduleIn(0.06, function()
                self._pressed = nil
                if self._closed then return end
                self:_runButton(button)
            end)
            return true
        end
        self._pressed = nil
    end
    return self:_runButton(button)
end
function Modal:_runButton(button)
    if not button or button.enabled == false or button.disabled then return true end
    local callback=button.callback
    if button.checkbox then
        -- Checkboxes toggle in place; the dialog stays open for more changes.
        button.checked = not button.checked
        if callback then callback(button.checked) end
        if not self._closed then UIManager:setDirty(self, "ui") end
        return true
    end
    if button.radio then
        -- Radio group: show the new selection on the tapped row before closing.
        for _, row in ipairs(self.rows or {}) do
            for _, other in ipairs(row) do if other.radio then other.checked = (other == button) end end
        end
    end
    if callback then callback() end
    if not self._closed then self:close() end
    return true
end
function Modal:onTapAppDockModal(_, event)
    -- A stray tap must not dismiss a loading dialog: the work is still running.
    if self.mode == "loading" then
        -- Optional: a tap outside the card cancels the work behind the dialog.
        local pos = event and event.pos
        if self.on_tap_outside and pos and self.card_x and self.card_y
            and (pos.x < self.card_x or pos.x > self.card_x + self.card_w
                or pos.y < self.card_y or pos.y > self.card_y + self.card_h) then
            pcall(self.on_tap_outside)
        end
        return true
    end
    local p=event and event.pos
    if not p then return true end
    local x,y=p.x,p.y
    for _, hit in ipairs(self._hits) do
        if x>=hit.x and x<=hit.x+hit.w and y>=hit.y and y<=hit.y+hit.h then
            if hit.action then return hit.action() end
            if hit.button then return self:_buttonCallback(hit.button, hit) end
            if hit.input then return self:onShowKeyboard() end
        end
    end
    if x<self.card_x or x>self.card_x+self.card_w or y<self.card_y or y>self.card_y+self.card_h then self:close() end
    return true
end
function Modal:_paintText(bb, text, x, y, width, size, bold, foreground)
    local widget=textWidget(text,width,size,bold,foreground)
    local dims=widget.getSize and widget:getSize() or { h=scale(size+4) }
    widget:paintTo(bb,x,y)
    return dims.h
end
-- Slide-in with a small overshoot (fraction of the travel distance).
local SLIDE = { 1.0, 0.55, 0.22, -0.08, 0 }
-- One fast E-Ink update takes about this long; shorter steps get merged by the
-- display controller and the motion is never seen.
local SLIDE_STEP = 0.09
function Modal:_cardRegion()
    local m, travel = scale(6), scale(70)
    local y = math.max(0, self.card_y - travel)
    return Geom:new{
        x = math.max(0, self.card_x - m), y = y,
        w = math.min(self.screen_w, self.card_w + 2 * m),
        h = math.min(self.screen_h - y, self.card_h + (self.card_y - y) + travel + m),
    }
end
function Modal:onShow()
    if self.mode == "loading" then return self:_startAnim() end
    if self._frame or self._slid or not UIManager.scheduleIn then return end
    -- Einschweben ist standardmaessig aus (InkUI Manager > Animationen).
    if not (G_reader_settings and G_reader_settings:isTrue("appdock_dialog_slide")) then return end
    self._frame = 1
    -- Only the card area is refreshed while sliding. A full-screen refresh at
    -- the start would still be running and swallow the following frames; the
    -- veil appears together with the settled dialog.
    UIManager:setDirty(self, function() return "fast", self:_cardRegion() end)
    local step
    step = function()
        if self._closed then return end
        self._frame = self._frame + 1
        local last = self._frame >= #SLIDE
        if last then self._frame, self._slid = nil, true end
        local region = last and self.dimen or self:_cardRegion()
        UIManager:setDirty(self, function() return last and "ui" or "fast", region end)
        if UIManager.forceRePaint then UIManager:forceRePaint() end
        if not last then UIManager:scheduleIn(SLIDE_STEP, step) end
    end
    self._step = step
    UIManager:scheduleIn(SLIDE_STEP, step)
end
function Modal:_freeSlideCache()
    if self._slide_full then pcall(self._slide_full.free, self._slide_full); self._slide_full = nil end
end
function Modal:paintTo(bb, x, y)
    x, y = 0, 0
    if self.mode == "loading" then self._hits = {}; return self:_paintLoading(bb) end
    local ok = pcall(function()
        refreshColors()
        -- The veil is blended exactly once. Blending it again on every repaint
        -- is what made the background flicker.
        if not self._base then
            self._base = Blitbuffer.new(self.screen_w, self.screen_h, bb:getType())
            self._base:blitFrom(bb, 0, 0, 0, 0, self.screen_w, self.screen_h)
            self._plain = Blitbuffer.new(self.screen_w, self.screen_h, bb:getType())
            self._plain:blitFrom(bb, 0, 0, 0, 0, self.screen_w, self.screen_h)
            paintFrostedVeil(self._base, self.screen_w, self.screen_h)
        end
        local frame = self._frame
        if frame then
            -- Slide-in: the finished dialog is painted ONCE into an off-screen
            -- buffer. Each frame then only copies the card's region (veil
            -- restored behind it, card shifted on top). Before, every frame
            -- allocated and repainted two full-screen buffers.
            if not self._slide_full then
                local full = Blitbuffer.new(self.screen_w, self.screen_h, bb:getType())
                full:blitFrom(self._base, 0, 0, 0, 0, self.screen_w, self.screen_h)
                self._skip_veil = true
                local painted, err = pcall(self._paintNormal, self, full)
                self._skip_veil = false
                if not painted then full:free(); error(err) end
                ditherRegion(full, self.card_x, self.card_y, self.card_w, self.card_h)
                self._slide_full = full
            end
            local r = self:_cardRegion()
            bb:blitFrom(self._plain, r.x, r.y, r.x, r.y, r.w, r.h)
            local dy = self.card_y + math.floor(SLIDE[frame] * scale(70))
            local h = math.min(self.card_h, self.screen_h - dy)
            if h > 0 then bb:blitFrom(self._slide_full, self.card_x, dy, self.card_x, self.card_y, self.card_w, h) end
        else
            self:_freeSlideCache()
            -- Settled dialog: veil copy + card straight into the target buffer.
            bb:blitFrom(self._base, 0, 0, 0, 0, self.screen_w, self.screen_h)
            self._skip_veil = true
            local painted, err = pcall(self._paintNormal, self, bb)
            self._skip_veil = false
            if not painted then error(err) end
        end
    end)
    if not ok then
        self._skip_veil, self._frame = false, nil
        self:_freeSlideCache()
        return self:_paintNormal(bb)
    end
end
function Modal:_paintNormal(bb)
    local x, y = 0, 0
    self._hits = {}
    refreshColors()
    if not self._skip_veil then paintFrostedVeil(bb, self.screen_w, self.screen_h) end
    local shadow = dialogColor(shadow_hex, 255, GRAY.disabled)
    drawRoundedRect(bb, self.card_x + scale(2), self.card_y + scale(4), self.card_w, self.card_h, self.corner, shadow)
    -- Opaque card with outline: it has to stand out against the undimmed page.
    drawRoundedRect(bb, self.card_x, self.card_y, self.card_w, self.card_h, self.corner, COLORS.ink)
    local edge = math.max(2, scale(2))
    drawRoundedRect(bb, self.card_x + edge, self.card_y + edge, self.card_w - 2 * edge, self.card_h - 2 * edge,
        math.max(0, self.corner - edge), COLORS.panel)
    local pad, border = scale(18), math.max(1, scale(1))
    local y0 = self.card_y + self.top_h
    self:_paintHeader(bb)
    if self.mode == "input" then
        local input_y, input_h = y0, scale(48)
        drawRoundedRect(bb, self.card_x + pad, input_y, self.card_w - pad * 2, input_h, scale(12), self.accent)
        drawRoundedRect(bb, self.card_x + pad + scale(2), input_y + scale(2), self.card_w - pad * 2 - scale(4), input_h - scale(4), scale(10), COLORS.panel)
        self:_paintText(bb, (self.input_value ~= "" and self.input_value or self.input_hint or "Tap to enter text"),
            self.card_x + pad + scale(10), input_y + scale(12), self.card_w - pad * 2 - scale(20), 14, false, COLORS.ink)
        self._hits[#self._hits + 1] = { x = self.card_x + pad, y = input_y, w = self.card_w - pad * 2, h = input_h, input = true }
    end
    local range = self.page_ranges[math.min(self.page, #self.page_ranges)]
    local rows_y, row_y = y0 + self.input_h, y0 + self.input_h
    for index = range.first, range.last do
        local row, row_height = self.rows[index], self.row_heights[index]
        local columns = #row > 1 and 2 or 1
        local gap, inner_w = scale(7), self.card_w - pad * 2
        local width = columns == 1 and inner_w or math.floor((inner_w - gap) / 2)
        for col, button in ipairs(row) do
            local bx = self.card_x + pad + (columns == 1 and 0 or (col - 1) * (width + gap))
            local disabled = button.enabled == false or button.disabled
            local primary = button.is_default or button.is_enter_default
            local tint = self.kind == "danger" and self.accent or COLORS.olive
            if self._pressed == button then primary = true end -- press feedback
            local choice = button.radio or button.checkbox
            local fill = disabled and COLORS.disabled or (primary and tint or COLORS.panel)
            if choice and button.checked and not disabled and self._pressed ~= button then fill = COLORS.olive_soft end
            local outline = disabled and COLORS.outline or (primary and tint or COLORS.outline)
            local foreground = disabled and COLORS.muted or (primary and COLORS.on_olive or COLORS.ink)
            drawRoundedRect(bb, bx, row_y, width, row_height - scale(4), scale(9), outline)
            drawRoundedRect(bb, bx + border, row_y + border, width - border * 2, row_height - scale(4) - border * 2,
                scale(8), fill)
            local label = self.button_labels[index][col]
            local size = label:getSize()
            for _, text_line in ipairs(label.lines) do text_line.fgcolor = foreground end
            local label_x = bx + scale(9)
            if choice then
                local box = scale(20)
                local box_y = row_y + math.floor((row_height - scale(4) - box) / 2)
                if button.radio then drawRadio(bb, bx + scale(10), box_y, box, button.checked == true)
                else drawCheckbox(bb, bx + scale(10), box_y, box, button.checked == true) end
                label_x = bx + scale(10) + box + scale(10)
            end
            local label_y = row_y + math.max(scale(4), math.floor((row_height - size.h) / 2) - scale(2))
            if choice then
                label:paintTo(bb, label_x, label_y)
            else
                for n, text_line in ipairs(label.lines) do
                    paintCentered(bb, text_line, bx, width, label_y + (n - 1) * label.line_height)
                end
            end
            self._hits[#self._hits + 1] = { x = bx, y = row_y, w = width, h = row_height, button = button }
        end
        row_y = row_y + row_height
    end
    if self.pages > 1 then
        local footer_y = self.card_y + self.card_h - self.footer_h
        local label = string.format(_("Page %d of %d"), self.page, self.pages)
        self:_paintText(bb, label, self.card_x + math.floor((self.card_w - scale(100)) / 2), footer_y + scale(11), scale(100), 11, false, COLORS.muted)
        local button_w, button_h = scale(80), scale(32)
        if self.page > 1 then
            local bx = self.card_x + pad
            drawRoundedRect(bb, bx, footer_y + scale(7), button_w, button_h, scale(10), COLORS.olive_soft)
            self:_paintText(bb, _("‹ Previous"), bx + scale(5), footer_y + scale(16), button_w - scale(10), 10, true, COLORS.on_soft)
            self._hits[#self._hits + 1] = { x = bx, y = footer_y, w = button_w, h = self.footer_h, action = function()
                self.page = self.page - 1; self:_paginate(); UIManager:setDirty(self, "ui"); return true
            end }
        end
        if self.page < self.pages then
            local bx = self.card_x + self.card_w - pad - button_w
            drawRoundedRect(bb, bx, footer_y + scale(7), button_w, button_h, scale(10), COLORS.olive_soft)
            self:_paintText(bb, _("Next ›"), bx + scale(8), footer_y + scale(16), button_w - scale(12), 10, true, COLORS.on_soft)
            self._hits[#self._hits + 1] = { x = bx, y = footer_y, w = button_w, h = self.footer_h, action = function()
                self.page = self.page + 1; self:_paginate(); UIManager:setDirty(self, "ui"); return true
            end }
        end
    end
end
-- Purpose-specific look -------------------------------------------------------
local KINDS = {
    info = { "#1E78F5", "Hinweis", "Note" },
    success = { "#12935A", "Erledigt", "Done" },
    error = { "#E02849", "Das hat nicht geklappt", "That did not work" },
    danger = { "#E02849", "Bist du sicher?", "Are you sure?" },
    question = { "#7A3FE0", "Kurze Frage", "Quick question" },
    input = { "#C82BAA", "Eingabe", "Input" },
    choice = { "#D96A00", "Auswahl", "Choose" },
    guard = { "#12935A", "DGuard", "DGuard" },
}

local function has(text, words)
    for _, word in ipairs(words) do
        if text:find(word, 1, true) then return true end
    end
    return false
end

function Modal:_guessKind()
    local text = (tostring(self.title or "") .. " " .. tostring(self.text or "")):lower()
    if self.mode == "input" then return "input" end
    if self.mode == "confirm" then
        local ok = tostring(self.ok_text or ""):lower()
        return has(ok, { "delete", "remove", "uninstall", "reset", "erase", "löschen", "entfernen", "deinstall", "zurücksetzen" })
            and "danger" or "question"
    end
    if self.mode == "info" then
        if has(text, { "fail", "could not", "error", "invalid", "not work", "fehl", "nicht", "ungültig" }) then return "error" end
        if has(text, { "installed", "saved", "updated", "removed", "restored", "installiert", "gespeichert", "aktualisiert", "✓" }) then return "success" end
        return "info"
    end
    return "choice"
end

function Modal:_style()
    self.kind = KINDS[self.kind] and self.kind or self:_guessKind()
    local spec = KINDS[self.kind]
    local hex = spec[1]
    if self.tone == "danger" then hex = "#E02849" elseif self.tone == "warn" then hex = "#D96A00" end
    self.accent = dialogColor(hex, 255, COLORS.ink)
    if not self.title or self.title == "" then self.title = isGerman() and spec[2] or spec[3] end
    -- Long menus get a smaller icon so more choices fit.
    local size = scale(76)
    if self.kind ~= "guard" and (#self.rows > 4 or self.mode == "input") then size = scale(48) end
    self.icon_size = self.image_widget and 0 or math.min(size, math.floor(self.screen_h * .11))
    self.title_lines = bodyTextWidget(self.title, self.content_w, 21, COLORS.ink, true)
    self.title_h = self.title_lines:getSize().h
    self.all_lines, self.body_widget = nil, nil
    if self.text and self.text ~= "" then
        self.body_widget = bodyTextWidget(self.text, self.content_w, 14, COLORS.ink)
        self.all_lines = self.body_widget.lines
    end
end

-- Long texts are split over pages instead of running into the buttons.
function Modal:_pageText()
    local top = scale(16) + (self.icon_size > 0 and self.icon_size or self.image_h) + scale(10) + self.title_h
    local pages = 1
    self.body_h = 0
    if self.body_widget then
        local lh = self.body_widget.line_height
        local rows = 0
        for i = 1, math.min(3, #self.row_heights) do rows = rows + self.row_heights[i] end
        local room = self.max_card_h - top - self.input_h - rows - self.footer_h - scale(34)
        local per = math.max(2, math.floor(room / lh))
        pages = math.max(1, math.ceil(#self.all_lines / per))
        local page = clamp(self.page or 1, 1, pages)
        local shown = {}
        for i = (page - 1) * per + 1, math.min(#self.all_lines, page * per) do shown[#shown + 1] = self.all_lines[i] end
        self.body_widget.lines = shown
        self.body_h = #shown * lh
    end
    self.top_h = top + (self.body_h > 0 and scale(10) + self.body_h or 0) + scale(14)
    return pages
end

function Modal:_paintIcon(bb, x, y, d)
    local c, w = COLORS.panel, math.max(3, math.floor(d * .09))
    local function at(f) return math.floor(d * f) end
    local function stroke(x1, y1, x2, y2) drawLine(bb, x + at(x1), y + at(y1), x + at(x2), y + at(y2), w, c) end
    local function dot(px, py) drawRoundedRect(bb, x + at(px) - w, y + at(py) - w, 2 * w, 2 * w, w, c) end
    drawRoundedRect(bb, x, y, d, d, math.floor(d / 2), self.accent)
    local kind = self.kind
    if kind == "guard" then
        -- shield with a check mark, or "!" when something is wrong
        drawRoundedRect(bb, x + at(.25), y + at(.2), at(.5), at(.3), at(.06), c)
        for row = 0, at(.32) do
            local half = math.floor(at(.25) * math.sqrt(1 - (row / (at(.32) + 1)) ^ 2))
            drawRectRGB32(bb, x + at(.5) - half, y + at(.5) + row, 2 * half, 1, c)
        end
        c = self.accent
        if self.tone then stroke(.5, .3, .5, .53); dot(.5, .67)
        else stroke(.36, .46, .46, .58); stroke(.46, .58, .65, .36) end
    elseif kind == "success" then stroke(.27, .52, .43, .68); stroke(.43, .68, .74, .34)
    elseif kind == "error" then stroke(.33, .33, .67, .67); stroke(.67, .33, .33, .67)
    elseif kind == "danger" then
        stroke(.28, .32, .72, .32); stroke(.43, .23, .57, .23)
        stroke(.34, .34, .38, .76); stroke(.66, .34, .62, .76); stroke(.38, .76, .62, .76)
    elseif kind == "question" then
        stroke(.37, .36, .42, .27); stroke(.42, .27, .58, .27); stroke(.58, .27, .64, .38)
        stroke(.64, .38, .5, .52); stroke(.5, .52, .5, .59); dot(.5, .73)
    elseif kind == "input" then stroke(.34, .66, .68, .32); stroke(.3, .72, .34, .66); stroke(.5, .74, .72, .74)
    elseif kind == "choice" then
        for _, py in ipairs({ .33, .5, .67 }) do dot(.31, py); stroke(.44, py, .72, py) end
    else dot(.5, .29); stroke(.5, .46, .5, .73) end
end

function Modal:_paintHeader(bb)
    local y = self.card_y + scale(16)
    if self.image_widget then
        self.image_widget:paintTo(bb, self.card_x + math.floor((self.card_w - self.image_w) / 2), y)
        y = y + self.image_h
    else
        local d = self.icon_size
        self:_paintIcon(bb, self.card_x + math.floor((self.card_w - d) / 2), y, d)
        y = y + d
    end
    y = y + scale(10)
    local x = self.card_x + math.floor((self.card_w - self.content_w) / 2)
    for _, line in ipairs(self.title_lines.lines) do
        paintCentered(bb, line, x, self.content_w, y)
        y = y + self.title_lines.line_height
    end
    if self.body_widget then
        y = y + scale(10)
        -- Short messages are centred; lists and long texts stay left aligned.
        local centred = #self.all_lines <= 4 and not tostring(self.text):find("•", 1, true)
        for _, line in ipairs(self.body_widget.lines) do
            if centred then paintCentered(bb, line, x, self.content_w, y) else line:paintTo(bb, x, y) end
            y = y + self.body_widget.line_height
        end
    end
end

local function normalizeArgs(args, mode)
    args = args or {}
    args.mode = mode
    if args.timeout ~= nil and args.duration == nil then args.duration = args.timeout end
    if mode == "confirm" and type(args.other_buttons) == "table" then
        args.extra_rows = args.other_buttons
    end
    return args
end
local ButtonDialog={}
function ButtonDialog:new(args) return Modal:new(normalizeArgs(args, "buttons")) end
local InputDialog={}
function InputDialog:new(args) return Modal:new(normalizeArgs(args, "input")) end
local ConfirmBox={}
function ConfirmBox:new(args) return Modal:new(normalizeArgs(args, "confirm")) end
local InfoMessage={}
function InfoMessage:new(args)
    args = normalizeArgs(args, "info")
    -- "Something…" messages are loading states: show the spinner dialog. Pass
    -- loading=false for a plain message that merely ends in an ellipsis.
    local loading = args.loading == true
        or (args.loading == nil and not args.buttons and isLoadingText(args.text))
    if loading then
        args.mode = "loading"
        args.loading = true
        return Modal:new(args)
    end
    if args.timeout == nil and args.duration == nil then args.duration = 3.5 end
    return Modal:new(args)
end

-- ---------------------------------------------------------------------------
-- Compatibility layer: replacements for every former KOReader dialog widget.
-- ---------------------------------------------------------------------------
local function show(w) UIManager:show(w); return w end

-- Toast-style notifications.
local Notification = { _past = {}, SOURCE_DEFAULT = 0x01 }
function Notification:new(args)
    args = args or {}
    local w = InfoMessage:new{ text = args.text, duration = args.timeout or 2, loading = false }
    return w
end
function Notification:notify(text, source)
    if not text or text == "" then return end
    table.insert(self._past, text); if #self._past > 20 then table.remove(self._past, 1) end
    return show(InfoMessage:new{ text = text, duration = 2, loading = false })
end
function Notification:setNotifySource() end
function Notification:resetNotifySource() end
function Notification:getPastMessages() return self._past end

-- Two-or-more-choice dialog.
local MultiConfirmBox = {}
function MultiConfirmBox:new(args)
    args = args or {}
    local rows = {}
    local function add(text, cb) if text then rows[#rows+1] = { { text = text, callback = cb } } end end
    add(args.choice1_text, args.choice1_callback)
    add(args.choice2_text, args.choice2_callback)
    add(args.choice3_text, args.choice3_callback)
    add(args.cancel_text or _("Cancel"), args.cancel_callback)
    return ButtonDialog:new{ title = args.title, text = args.text, buttons = rows }
end

-- Pick one of several values.
local RadioButtonWidget = {}
function RadioButtonWidget:new(args)
    args = args or {}
    local rows, dialog = {}, nil
    for _, item in ipairs(args.radio_buttons or {}) do
        item = item[1] or item
        rows[#rows+1] = { { radio = true, checked = item.checked == true, text = tostring(item.text),
            callback = function()
                if args.callback then args.callback({ provider = item.provider, text = item.text, checked_button = item }) end
            end } }
    end
    return ButtonDialog:new{ title = args.title_text or args.title, buttons = rows }
end

-- Number entry (replaces SpinWidget).
local SpinWidget = {}
function SpinWidget:new(args)
    args = args or {}
    local dialog
    local function apply()
        local v = tonumber(dialog:getInputText())
        if not v then return end
        if args.value_min and v < args.value_min then v = args.value_min end
        if args.value_max and v > args.value_max then v = args.value_max end
        if args.precision == nil and args.value_step and args.value_step % 1 == 0 then v = math.floor(v + 0.5) end
        local spin = { value = v, value_index = v }
        if args.callback then args.callback(spin) end
    end
    local hint = (args.value_min and args.value_max) and string.format("%s – %s", tostring(args.value_min), tostring(args.value_max)) or nil
    dialog = InputDialog:new{
        title = args.title_text or args.title, input = tostring(args.value or args.value_min or 0),
        input_hint = hint, input_type = "number",
        buttons = { { { text = args.cancel_text or _("Cancel"), callback = function() if args.cancel_callback then args.cancel_callback() end end },
                      { text = args.ok_text or _("OK"), callback = apply } } },
    }
    return dialog
end

-- Two numbers, one after the other (replaces DoubleSpinWidget).
local DoubleSpinWidget = {}
function DoubleSpinWidget:new(args)
    args = args or {}
    local left_args, right_args
    local left_value
    local holder = {}
    local first = SpinWidget:new{
        title_text = (args.title_text or "") .. (args.left_text and (" – " .. args.left_text) or ""),
        value = args.left_value, value_min = args.left_min, value_max = args.left_max,
        callback = function(spin)
            left_value = spin.value
            UIManager:show(SpinWidget:new{
                title_text = (args.title_text or "") .. (args.right_text and (" – " .. args.right_text) or ""),
                value = args.right_value, value_min = args.right_min, value_max = args.right_max,
                callback = function(spin2) if args.callback then args.callback(left_value, spin2.value) end end,
            })
        end,
    }
    return first
end

-- Date / time entry (replaces DateTimeWidget).
local DateTimeWidget = {}
function DateTimeWidget:new(args)
    args = args or {}
    local dialog
    local kind = args.is_date and "date" or "time"
    local init
    if kind == "date" then init = string.format("%04d-%02d-%02d", args.year or 2026, args.month or 1, args.day or 1)
    else init = string.format("%02d:%02d", args.hour or 0, args.min or 0) end
    local function apply()
        local text = dialog:getInputText() or ""
        local widget = { year = args.year, month = args.month, day = args.day, hour = args.hour, min = args.min }
        if kind == "date" then
            local y, m, d = text:match("^(%d+)%-(%d+)%-(%d+)$")
            if not y then return end
            widget.year, widget.month, widget.day = tonumber(y), tonumber(m), tonumber(d)
        else
            local h, mi = text:match("^(%d+):(%d+)$")
            if not h then return end
            widget.hour, widget.min = tonumber(h), tonumber(mi)
        end
        if args.callback then args.callback(widget) end
    end
    dialog = InputDialog:new{
        title = args.title_text or args.title, input = init,
        input_hint = kind == "date" and "YYYY-MM-DD" or "HH:MM",
        buttons = { { { text = _("Cancel"), callback = function() if args.cancel_callback then args.cancel_callback() end end },
                      { text = args.ok_text or _("OK"), callback = apply } } },
    }
    return dialog
end

-- Several labelled fields (replaces MultiInputDialog): each field is a button
-- that opens an AppDock input dialog; the caller's buttons follow.
local MultiInputDialog = {}
function MultiInputDialog:new(args)
    args = args or {}
    local values, dialog = {}, nil
    local fields = args.fields or {}
    for i, f in ipairs(fields) do values[i] = f.text or "" end
    -- Field editors need access to the result, so build them explicitly.
    local rows = {}
    for i, f in ipairs(fields) do
        local label = tostring(f.description or f.hint or ("#" .. i))
        rows[#rows+1] = { { text = label, callback = function()
            local editor
            editor = InputDialog:new{
                title = label, input = values[i], input_hint = f.hint, secure = f.input_type == "password",
                input_type = f.input_type == "number" and "number" or nil,
                buttons = { { { text = _("Cancel") },
                              { text = _("OK"), callback = function() values[i] = editor:getInputText() end } } },
            }
            UIManager:show(editor)
        end } }
    end
    local caller_rows = {}
    for _, row in ipairs(args.buttons or {}) do
        local out = {}
        for _, b in ipairs(row) do
            local nb = {}
            for k, v in pairs(b) do nb[k] = v end
            if b.callback then nb.callback = function() return b.callback() end end
            out[#out+1] = nb
        end
        caller_rows[#caller_rows+1] = out
    end
    for _, r in ipairs(caller_rows) do rows[#rows+1] = r end
    dialog = ButtonDialog:new{ title = args.title, buttons = rows }
    function dialog:getFields() local t = {}; for i, v in ipairs(values) do t[i] = v end; return t end
    function dialog:getInputText() return values[1] end
    function dialog:onShowKeyboard() return true end
    return dialog
end

-- Progress dialog: the loading dialog with a live percentage. Accepts KOReader's
-- {title, subtitle|text, progress_max} and reportProgress(value); without a
-- known maximum the percentage is simply left out.
local ProgressbarDialog = {}
function ProgressbarDialog:new(args)
    args = args or {}
    local dlg = { max = tonumber(args.progress_max) }
    local msg, last
    local function percentOf(value)
        if dlg.max and dlg.max > 0 and tonumber(value) then
            return clamp(math.floor(tonumber(value) / dlg.max * 100), 0, 100)
        end
    end
    function dlg:show()
        local title = stripEllipsis(args.title)
        msg = show(Modal:new{
            mode = "loading", duration = 0, loading = true,
            title = title ~= "" and title or nil,
            text = args.subtitle or args.text or args.title or "",
            percent = args.progress_max and 0 or nil,
        })
    end
    function dlg:reportProgress(value)
        local pct = percentOf(value)
        if msg and pct and pct ~= last then last = pct; msg:setPercent(pct, true) end
    end
    function dlg:close() if msg then msg:close(); msg = nil end end
    return dlg
end

-- QR messages and link boxes degrade to plain AppDock messages.
local QRMessage = {}
function QRMessage:new(args) args = args or {}; return InfoMessage:new{ text = args.text or "", duration = args.timeout or 0, loading = false } end
local LinkBox = {}
function LinkBox:new(args)
    args = args or {}
    return ConfirmBox:new{ text = args.text or args.link or "", ok_text = _("OK"), cancel_text = _("Close") }
end

local function toggleWifi(NetworkMgr, wifi_on, callback)
    if not NetworkMgr then return false end
    if not wifi_on and NetworkMgr.pending_connection then
        UIManager:show(InfoMessage:new{ text=_("A previous Wi-Fi connection attempt is still running."), duration=3 })
        return false
    end
    local status=InfoMessage:new{ text=wifi_on and _("Turning off Wi-Fi…") or _("Connecting to Wi-Fi…"), duration=0 }
    UIManager:show(status)
    local finished=false
    local function finish()
        if not finished then finished=true; status:close() end
        if callback then callback() end
    end
    local ok,result
    if wifi_on and type(NetworkMgr.disableWifi)=="function" then
        pcall(function() require("appdock_wifi").markAsyncOff(NetworkMgr) end)
        ok,result=pcall(NetworkMgr.disableWifi,NetworkMgr,finish,true)
    elseif not wifi_on and type(NetworkMgr.enableWifi)=="function" then
        NetworkMgr.wifi_toggle_long_press=false
        ok,result=pcall(NetworkMgr.enableWifi,NetworkMgr,finish,true)
    else
        ok,result=false,"Wi-Fi controls are unavailable on this device."
    end
    if not ok or result==false then
        if not finished then finished=true; status:close() end
        UIManager:show(InfoMessage:new{ text=not ok and tostring(result) or _("Wi-Fi could not be changed."), duration=4 })
        return false
    end
    return true
end
return { Modal=Modal, ButtonDialog=ButtonDialog, InputDialog=InputDialog,
    ConfirmBox=ConfirmBox, InfoMessage=InfoMessage, toggleWifi=toggleWifi,
    Notification=Notification, MultiConfirmBox=MultiConfirmBox, RadioButtonWidget=RadioButtonWidget,
    SpinWidget=SpinWidget, DoubleSpinWidget=DoubleSpinWidget, DateTimeWidget=DateTimeWidget,
    MultiInputDialog=MultiInputDialog, ProgressbarDialog=ProgressbarDialog,
    QRMessage=QRMessage, LinkBox=LinkBox,
    paintFrostedVeil=paintFrostedVeil }
