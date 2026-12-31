-- AppDock plugin host runtime (Beta).
--
-- What it does for a real KOReader plugin that is opened as an AppDock window:
--
--   1. SCAN     The plugin's Lua files are analysed with DGuard (static analysis, the
--               code is never executed by the scan). The result is shown before the
--               window opens and remembered per plugin version.
--   2. WINDOW   Full-screen widgets the plugin shows (menus, browsers, viewers: anything
--               with covers_fullscreen) are not put on top of AppDock. They are embedded
--               in the AppDock window, between app bar and navigation bar. The plugin
--               sees a screen of exactly that size while it builds and handles them.
--   3. THEME    Fills, borders and text colours the plugin paints are mapped to the active
--               AppDock theme. Images are never touched.
--
-- Dialogs (ConfirmBox, InfoMessage, ButtonDialog, ...) keep going through AppDock's own
-- dialog surfaces (DAppManager:_capturePluginWidget); everything else is passed through.
--
-- This file contains no UI of its own besides the launch prompt; the window chrome stays
-- with DAppHost.
local Core = require("appdock_dguard_core")
local logger = require("logger")
local unpack = unpack or table.unpack

local PluginHost = {}
PluginHost.VERSION = "1.0.1"

---------------------------------------------------------------------------
-- 1. Scan
---------------------------------------------------------------------------
local SKIP_DIRS = {
    tests = true, test = true, spec = true, specs = true, docs = true, doc = true,
    assets = true, screenshots = true, node_modules = true, examples = true, example = true,
}
local MAX_LUA_BYTES_TOTAL = 3 * 1024 * 1024
local MAX_FILES = 2500

local function skipEntry(_, name, is_dir)
    if not is_dir then return false end
    return name:sub(1, 1) == "." or SKIP_DIRS[name:lower()] == true
end

local function relative(root, path)
    return path:sub(#root + 2)
end

-- Plugins run with KOReader's rights anyway (KOReader loads them at startup), so the
-- verdict is gentler than the one for a Store app: the capabilities of a plugin are listed,
-- but only critical tampering (DGuard itself, system packages) and credential access count as a threat.
function PluginHost.verdict(report)
    local areas = report.areas or {}
    -- tamper findings that are not marked critical (patches folder, startup files) are only a
    -- warning: plugin managers such as Storefront legitimately refer to them.
    if report.critical or (areas.credentials or 0) >= 3 then return "dangerous" end
    local top = 0
    for _, f in ipairs(report.findings) do if f.sev > top then top = f.sev end end
    if top >= 3 then return "suspicious" end
    if top == 2 then return "notice" end
    if top == 1 then return "info" end
    return "clean"
end

local function isSignedFile(name)
    local ext = Core.extension(name)
    return ext == "lua" or ext == "so"
end

-- "size:mtime" of every Lua file and native library. Cheap (no file is read), so it can run
-- at every launch to decide whether the stored scan result is still valid.
function PluginHost.quickSignature(path)
    local walker = Core.newWalker({ path }, { max_depth = 4, max_entries = MAX_FILES, skip = skipEntry })
    local parts = {}
    while true do
        local file, name, _, size = walker.next()
        if not file then break end
        if isSignedFile(name) then
            parts[#parts + 1] = string.format("%s:%d:%d", relative(path, file), size or 0, Core.attr(file, "modification") or 0)
        end
    end
    table.sort(parts)
    return Core.checksum(table.concat(parts, "\n")), #parts
end

-- Incremental scan of one plugin folder. Call step() until it returns true.
function PluginHost.newScan(path)
    local walker = Core.newWalker({ path }, { max_depth = 4, max_entries = MAX_FILES, skip = skipEntry })
    local scan = {
        path = path, files = 0, lua_files = 0, bytes = 0, partial = false,
        findings = {}, hosts = {}, finished = false,
    }
    local seen_finding, seen_host, sig_parts = {}, {}, {}

    local function merge(f, file)
        if seen_finding[f.id] then return end
        seen_finding[f.id] = true
        local copy = {}
        for key, value in pairs(f) do copy[key] = value end
        copy.file = file
        scan.findings[#scan.findings + 1] = copy
    end

    local function finish()
        local report = { findings = scan.findings, areas = {}, hosts = scan.hosts, critical = false, level = "clean" }
        Core.finalize(report)
        report.level = PluginHost.verdict(report)
        report.files, report.lua_files, report.bytes, report.partial = scan.files, scan.lua_files, scan.bytes, scan.partial
        table.sort(sig_parts)
        report.sig = Core.checksum(table.concat(sig_parts, "\n"))
        report.path = path
        report.scanned_at = os.time()
        scan.report = report
        scan.finished = true
        return true
    end

    function scan.step(budget)
        if scan.finished then return true end
        local deadline = os.clock() + (budget or 0.1)
        while os.clock() < deadline do
            local file, name, _, size = walker.next()
            if not file then
                if walker.truncated then scan.partial = true end
                return finish()
            end
            scan.files = scan.files + 1
            local rel = relative(path, file)
            if isSignedFile(name) then
                sig_parts[#sig_parts + 1] = string.format("%s:%d:%d", rel, size or 0, Core.attr(file, "modification") or 0)
            end
            if Core.extension(name) == "lua" then
                if (size or 0) > Core.MAX_SOURCE_BYTES or scan.bytes + (size or 0) > MAX_LUA_BYTES_TOTAL then
                    scan.partial = true
                else
                    local source = Core.readFile(file, size)
                    if source then
                        scan.lua_files = scan.lua_files + 1
                        scan.bytes = scan.bytes + #source
                        local report = Core.analyze(source)
                        for _, f in ipairs(report.findings) do merge(f, rel) end
                        for _, host in ipairs(report.hosts) do
                            if not seen_host[host] and #scan.hosts < 8 then
                                seen_host[host] = true
                                scan.hosts[#scan.hosts + 1] = host
                            end
                        end
                    end
                end
            else
                for _, f in ipairs(Core.inspectFile(file, name, size)) do
                    merge({ id = f.id, area = "native", sev = f.sev, en = f.en, de = f.de }, rel)
                end
            end
        end
        return false
    end
    return scan
end

-- Synchronous helper (tests, small plugins).
function PluginHost.scanNow(path)
    local scan = PluginHost.newScan(path)
    while not scan.step(1) do end
    return scan.report
end

---------------------------------------------------------------------------
-- Launch prompt
---------------------------------------------------------------------------
local function guard()
    local ok, DGuard = pcall(require, "appdock_dguard")
    if ok and type(DGuard) == "table" then return DGuard end
    return nil
end

local function tr(en, de)
    local DGuard = guard()
    if DGuard and DGuard.T then return DGuard.T(en, de) end
    return en
end

local function lang()
    local DGuard = guard()
    if DGuard and DGuard.lang then return DGuard.lang() end
    return "en"
end

local function records(appdock)
    local DGuard = guard()
    local state = DGuard and DGuard.state(appdock)
    if not state then return nil end
    state.plugins = type(state.plugins) == "table" and state.plugins or {}
    return state.plugins
end

local function saveState(appdock)
    if appdock and appdock._saveSettings then pcall(appdock._saveSettings, appdock) end
end

function PluginHost.summaryLines(report)
    return Core.areaLines(report, lang())
end

local function levelHeading(level)
    if level == "dangerous" then return tr("DGuard THREAT: dangerous plugin", "DGuard BEDROHUNG: gefährliches Plugin") end
    if level == "suspicious" then return tr("DGuard WARNING: plugin with critical access", "DGuard WARNUNG: Plugin mit kritischen Zugriffen") end
    return tr("DGuard: plugin access", "DGuard: Plugin-Zugriffe")
end

local function detailText(report, title)
    local l = lang()
    local lines = { string.format("%s: %s", tr("Plugin", "Plugin"), title), "" }
    for _, f in ipairs(report.findings) do
        lines[#lines + 1] = string.format("[%s] %s%s", f.sev >= 3 and "!!" or (f.sev == 2 and "!" or "·"), f[l] or f.en,
            f.file and (" – " .. f.file .. (f.line and (":" .. f.line) or "")) or "")
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = string.format(tr("%d Lua file(s), %d KB analysed%s.", "%d Lua-Datei(en), %d KB analysiert%s."),
        report.lua_files or 0, math.floor((report.bytes or 0) / 1024),
        report.partial and tr(" (large or test files skipped)", " (große oder Test-Dateien übersprungen)") or "")
    if report.hosts and #report.hosts > 0 then
        lines[#lines + 1] = tr("Addresses found in the code: ", "Im Code gefundene Adressen: ") .. table.concat(report.hosts, ", ")
    end
    return table.concat(lines, "\n")
end

-- Shows the permission overlay. Calls exactly one of on_allow / on_deny.
local function confirm(report, title, on_allow, on_deny)
    local UIManager = require("ui/uimanager")
    local Dialogs = require("appdock_dialogs")
    local decided = false
    local function allow() if decided then return end decided = true on_allow() end
    local function deny() if decided then return end decided = true on_deny() end
    local heading = levelHeading(report.level)
    local show_prompt, show_details
    local function confirmDangerous()
        UIManager:show(Dialogs.ConfirmBox:new{
            text = tr("DGuard strongly advises against opening this plugin. Open it anyway?", "DGuard rät dringend davon ab, dieses Plugin zu öffnen. Trotzdem öffnen?"),
            ok_text = tr("Open anyway", "Trotzdem öffnen"), cancel_text = tr("Cancel", "Abbrechen"),
            ok_callback = allow, cancel_callback = deny, dismiss_callback = deny,
        })
    end
    show_details = function()
        local returned = false
        local function back() if returned then return end returned = true UIManager:nextTick(show_prompt) end
        UIManager:show(Dialogs.ButtonDialog:new{
            title = heading, text = detailText(report, title),
            buttons = { { { text = tr("Back", "Zurück"), callback = back } } }, dismiss_callback = back,
        })
    end
    show_prompt = function()
        local switching = false
        local lines = PluginHost.summaryLines(report)
        local shown = {}
        for i = 1, math.min(5, #lines) do shown[i] = lines[i]:sub(1, 90) end
        if #lines > 5 then shown[#shown + 1] = string.format(tr("… %d more in Details", "… %d weitere unter Details"), #lines - 5) end
        local body = string.format(tr("\"%s\" will run in an AppDock window. DGuard scanned its code:", "\"%s\" läuft in einem AppDock-Fenster. DGuard hat den Code geprüft:"), title:sub(1, 40))
            .. "\n\n" .. table.concat(shown, "\n")
        UIManager:show(Dialogs.ButtonDialog:new{
            title = heading, text = body,
            buttons = {
                { { text = tr("Cancel", "Abbrechen"), callback = function() deny() end } },
                { { text = tr("Details", "Details"), callback = function() switching = true UIManager:nextTick(show_details) end } },
                { { text = tr("Open", "Öffnen"), callback = function()
                    if report.level == "dangerous" then switching = true UIManager:nextTick(confirmDangerous) else allow() end
                end } },
            },
            dismiss_callback = function() if not switching then deny() end end,
        })
    end
    show_prompt()
end

-- Decides whether a plugin may be opened in a host window.
--   plugin_app: { plugin_name, title, path }
--   callbacks:  on_allow(summary)  summary = { level, areas, scanned = bool }
--               on_deny()
function PluginHost.prepareLaunch(appdock, plugin_app, callbacks)
    local UIManager = require("ui/uimanager")
    local on_allow, on_deny = callbacks.on_allow, callbacks.on_deny or function() end
    local path = plugin_app.path
    local store = records(appdock)
    if type(path) ~= "string" or path == "" or not Core.lfs or Core.attr(path, "mode") ~= "directory" or not store then
        -- Nothing to scan (older loader, DGuard missing): never block, but say so.
        on_allow({ level = "clean", areas = {}, scanned = false })
        return
    end
    local name = plugin_app.plugin_name
    local title = plugin_app.title or name
    local sig = PluginHost.quickSignature(path)
    local record = store[name]
    if type(record) == "table" and record.approved_sig == sig then
        on_allow({ level = record.level, areas = record.areas or {}, scanned = true, cached = true })
        return
    end
    local Dialogs = require("appdock_dialogs")
    local progress = Dialogs.InfoMessage:new{ text = tr("DGuard is scanning the plugin…\nThis can take a moment.", "DGuard prüft das Plugin…\nDas kann einen Moment dauern."), duration = 0 }
    UIManager:show(progress)
    local scan = PluginHost.newScan(path)
    local function finish()
        if progress.close then pcall(progress.close, progress) else UIManager:close(progress) end
        local report = scan.report
        store[name] = { sig = report.sig, level = report.level, areas = report.areas, checked = os.time(), path = path }
        local function approve()
            store[name].approved_sig = sig
            saveState(appdock)
            on_allow({ level = report.level, areas = report.areas, scanned = true })
        end
        if report.level == "clean" or report.level == "info" or report.level == "notice" then
            approve()
            return
        end
        saveState(appdock)
        confirm(report, title, approve, on_deny)
    end
    local function tick()
        local ok, done = pcall(scan.step, 0.12)
        if not ok then
            logger.warn("PluginHost: scan failed:", done)
            if progress.close then pcall(progress.close, progress) end
            on_allow({ level = "clean", areas = {}, scanned = false })
            return
        end
        if done then finish() else UIManager:scheduleIn(0.02, tick) end
    end
    UIManager:nextTick(tick)
end

---------------------------------------------------------------------------
-- 3. Theme colours
---------------------------------------------------------------------------
-- color-taking methods of a Blitbuffer and the position of the colour argument
-- (without the implicit self). Images (blitFrom) are deliberately not listed.
local COLOR_ARG = {
    paintRect = 5, paintRectRGB32 = 5,
    paintRoundedRect = 5, paintRoundedRectRGB32 = 5,
    paintBorder = 6, paintBorderRGB32 = 6,
    paintCircle = 4, fill = 1,
    colorblitFrom = 8, colorblitFromRGB32 = 8,
}
PluginHost.COLOR_ARG = COLOR_ARG

-- Blitbuffer colours are cdata; anything that can convert itself to RGB32 counts as one.
local function isColor(value)
    local kind = type(value)
    if kind == "cdata" then return true end
    return kind == "table" and type(value.getColorRGB32) == "function"
end

local function rgbOf(color)
    if color == nil then return nil end
    local ok, c32 = pcall(color.getColorRGB32, color)
    if not ok or c32 == nil then return nil end
    return c32.r, c32.g, c32.b, c32.alpha
end

-- palette: AppDock palette (Blitbuffer colours by role). Returns a function that maps a
-- Blitbuffer colour to the themed one, or nil when the palette is unusable.
function PluginHost.newMapper(palette, color_screen)
    local BB = require("ffi/blitbuffer")
    if type(palette) ~= "table" then return nil end
    local anchors = {}
    for _, spec in ipairs({
        { 0, "on_surface" }, { 110, "on_variant" }, { 170, "outline" },
        { 205, "surface_variant" }, { 232, "surface" }, { 255, "background" },
    }) do
        local r, g, b = rgbOf(palette[spec[2]])
        if r then anchors[#anchors + 1] = { lum = spec[1], r = r, g = g, b = b } end
    end
    if #anchors < 2 then return nil end
    local accent_dark = { rgbOf(palette.on_primary) }
    local accent_light = { rgbOf(palette.primary) }
    local cache = {}

    local function ramp(lum)
        if lum <= anchors[1].lum then local a = anchors[1] return a.r, a.g, a.b end
        for i = 2, #anchors do
            local hi = anchors[i]
            if lum <= hi.lum then
                local lo = anchors[i - 1]
                local t = (lum - lo.lum) / (hi.lum - lo.lum)
                return lo.r + (hi.r - lo.r) * t, lo.g + (hi.g - lo.g) * t, lo.b + (hi.b - lo.b) * t
            end
        end
        local last = anchors[#anchors]
        return last.r, last.g, last.b
    end

    return function(color)
        local r, g, b, alpha = rgbOf(color)
        if not r then return color end
        alpha = alpha or 255
        local key = ((r * 256 + g) * 256 + b) * 256 + alpha
        local hit = cache[key]
        if hit then return hit end
        local lum = (r * 299 + g * 587 + b * 114) / 1000
        local hi, lo = math.max(r, g, b), math.min(r, g, b)
        local saturation = hi > 0 and (hi - lo) / hi or 0
        local or_, og, ob
        if saturation >= 0.28 and #accent_dark == 4 and #accent_light == 4 then
            local pick = lum < 140 and accent_dark or accent_light
            or_, og, ob = pick[1], pick[2], pick[3]
        else
            or_, og, ob = ramp(lum)
        end
        local out
        if color_screen then
            out = BB.ColorRGB32(math.floor(or_ + .5), math.floor(og + .5), math.floor(ob + .5), alpha)
        else
            out = BB.Color8(math.floor((or_ * 299 + og * 587 + ob * 114) / 1000 + .5))
        end
        cache[key] = out
        return out
    end
end

-- A stand-in for the destination Blitbuffer: forwards everything to the real one, but
-- runs colour arguments of paint calls through `map`. Plugin widgets paint into this.
function PluginHost.newColorProxy(map)
    local proxy = { real = nil }
    local wrappers = {}
    local function unwrap(value)
        if type(value) == "table" then
            local real = rawget(value, "real")
            if real ~= nil then return real end
        end
        return value
    end
    setmetatable(proxy, { __index = function(t, key)
        local real = rawget(t, "real")
        local value = real[key]
        if type(value) ~= "function" then return value end
        local wrapper = wrappers[key]
        if not wrapper then
            local color_index = COLOR_ARG[key]
            wrapper = function(self, ...)
                local target = unwrap(self)
                local n = select("#", ...)
                local args = { ... }
                for i = 1, n do args[i] = unwrap(args[i]) end
                if color_index and isColor(args[color_index]) then
                    args[color_index] = map(args[color_index])
                end
                return target[key](target, unpack(args, 1, n))
            end
            wrappers[key] = wrapper
        end
        return wrapper
    end })
    return proxy
end

---------------------------------------------------------------------------
-- 2. Embedded windows
---------------------------------------------------------------------------
local Session = {}
Session.__index = Session

local active_sessions = {}
local scope_stack = {}
local spoof = { depth = 0, w = nil, h = nil }
local hooks -- installed wrappers and the originals they replace

local function sessionIsLive(session)
    return session.visible == nil or session.visible() == true
end

local function ownsSource(session, source)
    if type(source) ~= "string" or source:sub(1, 1) ~= "@" then return false end
    local prefix = session.prefix
    return source:sub(2, #prefix + 1) == prefix
end

-- Which plugin session is responsible for the call that is running right now?
-- An explicit scope (bridge call, event dispatch, paint) wins; otherwise the Lua call stack
-- is searched for a chunk that lives inside the plugin folder (timers, callbacks).
local function currentSession()
    if #active_sessions == 0 then return nil end
    local scoped = scope_stack[#scope_stack]
    if scoped then return sessionIsLive(scoped) and scoped or nil end
    for level = 3, 28 do
        local info = debug.getinfo(level, "S")
        if not info then break end
        local source = info.source
        if source and source:sub(1, 1) == "@" then
            for _, session in ipairs(active_sessions) do
                if ownsSource(session, source) then
                    return sessionIsLive(session) and session or nil
                end
            end
        end
    end
    return nil
end

local function sessionOwning(widget)
    for _, session in ipairs(active_sessions) do
        if session.embedded[widget] then return session end
    end
    return nil
end

local function installHooks()
    if hooks then return end
    local UIManager = require("ui/uimanager")
    local Device = require("device")
    local Screen = Device.screen
    local Geom = require("ui/geometry")
    hooks = {
        UIManager = UIManager, Screen = Screen,
        show = UIManager.show, close = UIManager.close, setDirty = UIManager.setDirty,
        raw = {
            getWidth = rawget(Screen, "getWidth"), getHeight = rawget(Screen, "getHeight"), getSize = rawget(Screen, "getSize"),
        },
        orig = { getWidth = Screen.getWidth, getHeight = Screen.getHeight, getSize = Screen.getSize },
    }
    local original = hooks
    UIManager.show = function(self, widget, ...)
        if #active_sessions > 0 and type(widget) == "table" then
            local session = currentSession()
            if session and session:onShow(widget) then return true end
        end
        return original.show(self, widget, ...)
    end
    UIManager.close = function(self, widget, ...)
        if #active_sessions > 0 and type(widget) == "table" then
            local session = sessionOwning(widget)
            if session then session:pop(widget) return true end
            for _, other in ipairs(active_sessions) do
                if other.release and other.release(widget) then return true end
            end
        end
        return original.close(self, widget, ...)
    end
    UIManager.setDirty = function(self, widget, refreshtype, refreshregion, ...)
        if #active_sessions > 0 and type(widget) == "table" then
            local session = sessionOwning(widget)
            if not session and widget.show_parent then session = sessionOwning(widget.show_parent) end
            if session and session.host and sessionIsLive(session) then
                -- The plugin works in window-local coordinates (its widget is painted at 0,0 of the
                -- window region): translate regions to the screen, clipped to the window.
                if type(refreshtype) == "function" then
                    local fn = refreshtype
                    refreshtype = function()
                        local t, r = fn()
                        return t, session:regionToScreen(r)
                    end
                    refreshregion = nil
                else
                    refreshregion = session:regionToScreen(refreshregion)
                end
                return original.setDirty(self, session.host, refreshtype, refreshregion, ...)
            end
        end
        return original.setDirty(self, widget, refreshtype, refreshregion, ...)
    end
    Screen.getWidth = function(self, ...)
        if spoof.depth > 0 then return spoof.w end
        return original.orig.getWidth(self, ...)
    end
    Screen.getHeight = function(self, ...)
        if spoof.depth > 0 then return spoof.h end
        return original.orig.getHeight(self, ...)
    end
    Screen.getSize = function(self, ...)
        if spoof.depth > 0 then return Geom:new{ w = spoof.w, h = spoof.h } end
        return original.orig.getSize(self, ...)
    end
end

local function removeHooks()
    if not hooks then return end
    local h = hooks
    hooks = nil
    local UIManager, Screen = h.UIManager, h.Screen
    UIManager.show, UIManager.close, UIManager.setDirty = h.show, h.close, h.setDirty
    Screen.getWidth, Screen.getHeight, Screen.getSize = h.raw.getWidth, h.raw.getHeight, h.raw.getSize
end

function PluginHost.newSession(options)
    local dir = tostring(options.dir or ""):gsub("/+$", "")
    local session = setmetatable({
        dir = dir, prefix = dir .. "/",
        stack = {}, embedded = {}, fullscreen_widgets = {},
        capture = options.capture, release = options.release,
        visible = options.visible,
        error_count = 0,
    }, Session)
    return session
end

function Session:attach()
    for _, s in ipairs(active_sessions) do if s == self then return end end
    active_sessions[#active_sessions + 1] = self
    installHooks()
end

function Session:detach()
    for i, s in ipairs(active_sessions) do
        if s == self then table.remove(active_sessions, i) break end
    end
    if #active_sessions == 0 then removeHooks() end
end

-- Called whenever the host rebuilds the pane: new geometry, theme, callbacks.
function Session:bindPane(context, theme_colors)
    self.host = context.host
    self.region = { w = context.dimen.w, h = context.dimen.h }
    self.on_change = context.requestRebuild
    self.request_fullscreen = context.requestFullscreen
    self.theme_colors = theme_colors == true
    self._mapper = nil
    if self.theme_colors then
        local ok, Device = pcall(require, "device")
        local color = ok and Device.screen and Device.screen.isColorEnabled and Device.screen:isColorEnabled() or false
        local made, mapper = pcall(PluginHost.newMapper, context.palette, color)
        if made then self._mapper = mapper end
    end
    self._proxy = nil
    self:attach()
end

function Session:regionGeom()
    local Geom = require("ui/geometry")
    local d = self.viewport and self.viewport.dimen
    if d then return Geom:new{ x = d.x, y = d.y, w = d.w, h = d.h } end
    return nil
end

-- Window-local region (plugin coordinates) -> screen region, clipped to the window.
-- nil / unusable input gives the whole window.
function Session:regionToScreen(region)
    local Geom = require("ui/geometry")
    local vp = self.viewport and self.viewport.dimen
    if not vp then return region end
    local whole = Geom:new{ x = vp.x, y = vp.y, w = vp.w, h = vp.h }
    if type(region) ~= "table" or region.x == nil or region.y == nil then return whole end
    local moved = Geom:new{ x = region.x + vp.x, y = region.y + vp.y, w = region.w or vp.w, h = region.h or vp.h }
    local ok, clipped = pcall(moved.intersect, moved, whole)
    if ok and type(clipped) == "table" and (clipped.w or 0) > 0 and (clipped.h or 0) > 0 then return clipped end
    return whole
end

-- Spoofed screen: the plugin sees the size of the window region.
function Session:enter()
    scope_stack[#scope_stack + 1] = self
    if self.region then
        if spoof.depth == 0 then spoof.w, spoof.h = self.region.w, self.region.h end
        spoof.depth = spoof.depth + 1
    end
end

function Session:leave()
    scope_stack[#scope_stack] = nil
    if self.region and spoof.depth > 0 then spoof.depth = spoof.depth - 1 end
end

-- Runs plugin code inside this session. Returns like pcall.
local function pack(...) return { n = select("#", ...), ... } end

function Session:call(fn, ...)
    self:enter()
    local results = pack(pcall(fn, ...))
    self:leave()
    return unpack(results, 1, results.n)
end

function Session:shouldEmbed(widget)
    if widget.toast or widget.modal then return false end
    if widget.covers_fullscreen then return true end
    local d, r = widget.dimen, self.region
    if type(d) == "table" and r and (d.w or 0) >= r.w * 0.9 and (d.h or 0) >= r.h * 0.9 then return true end
    return false
end

function Session:notifyChange()
    -- While the host is building the pane it repaints anyway; a nested rebuild would loop.
    if self.building then return end
    if self.on_change then pcall(self.on_change, "ui") end
end

function Session:onShow(widget)
    if self.embedded[widget] then return true end
    if self:shouldEmbed(widget) then
        self:push(widget)
        return true
    end
    if self.capture and self.capture(widget) then
        self:notifyChange()
        return true
    end
    return false
end

function Session:push(widget)
    local Event = require("ui/event")
    self.stack[#self.stack + 1] = widget
    self.embedded[widget] = true
    -- A widget that was built with the real screen size does not fit the window region:
    -- give it the whole screen (app bar and navigation bar are hidden while it is open).
    local d = widget.dimen
    if type(d) == "table" and self.region and (d.h or 0) > self.region.h + 4 and self.request_fullscreen then
        self.fullscreen_widgets[widget] = true
        pcall(self.request_fullscreen, true)
    end
    self:enter()
    local ok, err = pcall(widget.handleEvent, widget, Event:new("Show"))
    self:leave()
    if not ok then logger.warn("PluginHost: Show failed:", err) end
    self:notifyChange()
end

function Session:pop(widget)
    if not self.embedded[widget] then return false end
    local Event = require("ui/event")
    self.embedded[widget] = nil
    for i = #self.stack, 1, -1 do
        if self.stack[i] == widget then table.remove(self.stack, i) break end
    end
    self:enter()
    local ok, err = pcall(widget.handleEvent, widget, Event:new("CloseWidget"))
    self:leave()
    if not ok then logger.warn("PluginHost: CloseWidget failed:", err) end
    if self.fullscreen_widgets[widget] then
        self.fullscreen_widgets[widget] = nil
        if next(self.fullscreen_widgets) == nil and self.request_fullscreen then pcall(self.request_fullscreen, false) end
    end
    self:notifyChange()
    return true
end

function Session:hasWindows() return #self.stack > 0 end

-- Android-style Back: let the top widget close itself, close it by force otherwise.
function Session:closeTop()
    local top = self.stack[#self.stack]
    if not top then return false end
    if type(top.onClose) == "function" then self:call(top.onClose, top) end
    if self.embedded[top] then self:pop(top) end
    return true
end

function Session:destroy()
    while #self.stack > 0 do self:pop(self.stack[#self.stack]) end
    if next(self.fullscreen_widgets) ~= nil then
        self.fullscreen_widgets = {}
        if self.request_fullscreen then pcall(self.request_fullscreen, false) end
    end
    self:detach()
    self.host = nil
end

function Session:colorProxy(bb)
    if not self._mapper then return nil end
    if not self._proxy then self._proxy = PluginHost.newColorProxy(self._mapper) end
    self._proxy.real = bb
    return self._proxy
end

local function shiftGesture(ges, dx, dy)
    local Geom = require("ui/geometry")
    local copy = {}
    for k, v in pairs(ges) do copy[k] = v end
    for _, key in ipairs({ "pos", "start_pos", "end_pos", "_start_pos", "_end_pos" }) do
        local p = ges[key]
        if type(p) == "table" and p.x ~= nil and p.y ~= nil then
            copy[key] = Geom:new{ x = p.x - dx, y = p.y - dy, w = p.w or 0, h = p.h or 0 }
        end
    end
    return copy
end

-- The widget AppDock puts into the window pane. Shows the top embedded plugin widget, or
-- `fallback` (the plugin's action list) when the plugin has no window open.
function Session:newViewport(fallback, region)
    local WidgetContainer = require("ui/widget/container/widgetcontainer")
    local Geom = require("ui/geometry")
    local Viewport = WidgetContainer:extend{ name = "AppDockPluginViewport" }
    local session = self
    local viewport = Viewport:new{ dimen = Geom:new{ x = 0, y = 0, w = region.w, h = region.h } }
    function viewport:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local top = session.stack[#session.stack]
        if not top then
            if fallback then fallback:paintTo(bb, x, y) end
            return
        end
        -- Paint into a sub-buffer so the plugin widget sits at 0,0 with the region size it was
        -- built for; its touch ranges and dirty regions then match without any offset.
        local sub = bb
        if bb.viewport then
            local made, view = pcall(bb.viewport, bb, x, y, region.w, region.h)
            if made and view then sub = view end
        end
        local local_paint = sub ~= bb
        session:enter()
        local ok, err = pcall(top.paintTo, top, session:colorProxy(sub) or sub, local_paint and 0 or x, local_paint and 0 or y)
        session:leave()
        self.local_coords = local_paint
        if not ok then session:failed(top, err) end
    end
    function viewport:handleEvent(event)
        local top = session.stack[#session.stack]
        if not top then
            if fallback then return fallback:handleEvent(event) end
            return false
        end
        -- Gestures arrive in screen coordinates: convert them to window-local ones.
        if self.local_coords and event.name == "Gesture" and type(event.args) == "table" and type(event.args[1]) == "table" then
            local Event = require("ui/event")
            event = Event:new("Gesture", shiftGesture(event.args[1], self.dimen.x, self.dimen.y), select(2, unpack(event.args)))
        end
        session:enter()
        local ok, handled = pcall(top.handleEvent, top, event)
        session:leave()
        if not ok then session:failed(top, handled) return true end
        return handled
    end
    function viewport:getSize() return self.dimen end
    function viewport:free() end
    self.viewport = viewport
    return viewport
end

-- A plugin widget raised an error while painting or handling an event: close that window
-- instead of letting the error reach KOReader's event loop.
function Session:failed(widget, err)
    self.error_count = self.error_count + 1
    logger.warn("PluginHost: plugin window failed:", tostring(err))
    self.last_error = tostring(err):gsub("[%c%s]+", " "):sub(1, 160)
    local UIManager = require("ui/uimanager")
    UIManager:nextTick(function() self:pop(widget) end)
end

return PluginHost
