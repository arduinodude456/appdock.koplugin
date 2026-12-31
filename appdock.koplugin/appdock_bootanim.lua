--[[--
AppDock Boot animation and first-start setup.

The bundled clip `assets/boot/boot.mp4` is converted ONCE, on the first start
of DockLauncher, into a colour-dithered BRC2 file (the same five-colour format
the YouTube DApp writes) and is played from that file at every later start.

First start
* If ffmpeg is missing, a setup screen ("AppDock is preparing your device")
  downloads yt-dlp and ffmpeg with the YouTube DApp's verified installer
  (checksums, run test) into `<data>/appdock/tools`, shows a progress bar and the
  live installer output, then converts the clip, then plays it.
* The screen offers Skip (classic boot screen now, retried next start) and, on an
  error, Retry. After MAX_FAILURES unsuccessful starts the setup stops asking.
* The frame size is derived from the screen, so the file is cached per
  resolution (`<data>/appdock/boot/boot_<W>x<H>.bwr`).
* ffmpeg only decodes and scales to RGB; the dithering is AppDock's own
  `ColorEncoder`.
* Every failure falls back to the classic boot screen. The boot path must
  never be able to leave the device without a UI.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local time = require("ui/time")
local _ = require("gettext")

local Anim = {}

local SOURCE_WIDTH, SOURCE_HEIGHT = 720, 960
local FPS = 12
local EXPECTED_FRAMES = 84 -- 7 s * 12 fps, only used for the progress bar
local MAX_FAILURES = 3

local function source_dir()
    local info = debug.getinfo(1, "S")
    local path = info and info.source and info.source:match("^@(.*[/\\])") or ""
    return path
end

local function shell_quote(value)
    return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function lfs()
    local ok, module = pcall(require, "libs/libkoreader-lfs")
    if not ok then ok, module = pcall(require, "lfs") end
    return ok and module or nil
end

local function file_exists(path)
    local handle = io.open(path, "rb")
    if handle then handle:close() return true end
    return false
end

local function read_file(path)
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local data = handle:read("*a")
    handle:close()
    return data
end

local function write_file(path, data)
    local handle = io.open(path, "wb")
    if not handle then return false end
    handle:write(data)
    handle:close()
    return true
end

local function boot_directory()
    local ok, data_dir = pcall(function() return DataStorage:getDataDir() end)
    if not ok or type(data_dir) ~= "string" or data_dir == "" then return nil end
    local directory = data_dir .. "/appdock/boot"
    os.execute("mkdir -p " .. shell_quote(directory) .. " >/dev/null 2>&1")
    return directory
end

-- Largest frame with the video's aspect ratio that fits the screen; the width
-- stays a multiple of 8 as BWR requires.
function Anim.frameSize()
    local screen_w, screen_h = Device.screen:getWidth(), Device.screen:getHeight()
    local scale = math.min(screen_w / SOURCE_WIDTH, screen_h / SOURCE_HEIGHT)
    local width = math.max(8, math.floor(SOURCE_WIDTH * scale / 8) * 8)
    local height = math.max(8, math.floor(SOURCE_HEIGHT * scale))
    return width, height
end

function Anim.paths()
    local directory = boot_directory()
    if not directory then return nil end
    local width, height = Anim.frameSize()
    local base = string.format("%s/boot_v2_%dx%d", directory, width, height)
    return { directory = directory, video = base .. ".bwr", partial = base .. ".part",
             failures = directory .. "/failures_v2" }
end

local function failure_count(paths)
    return tonumber((read_file(paths.failures) or ""):match("%d+")) or 0
end

local function record_failure(paths)
    write_file(paths.failures, tostring(failure_count(paths) + 1))
end

local function open_video(BWR, path)
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local header = BWR.readHeader(handle)
    local reader = header and BWR.newReader(handle, header)
    if not header or not reader or not header.is_color or header.frames < 1 then
        handle:close()
        return nil
    end
    return { handle = handle, header = header, reader = reader }
end

local function trim_text(value)
    return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function locate_ffmpeg(configured)
    local ok, YouTube = pcall(require, "appdock_youtube")
    if not ok or not YouTube or not YouTube.locateTool then return nil end
    local found = YouTube.locateTool({ "ffmpeg" }, configured)
    if not found and configured and configured ~= "" then found = YouTube.locateTool({ "ffmpeg" }) end
    return found
end

----------------------------------------------------------------
-- Playback screen (black, full screen)
----------------------------------------------------------------

local AnimScreen = WidgetContainer:extend{ frame = nil }

function AnimScreen:init()
    self.dimen = Geom:new{ w = Device.screen:getWidth(), h = Device.screen:getHeight() }
end

function AnimScreen:paintTo(bb, x, y)
    bb:paintRect(x, y, self.dimen.w, self.dimen.h, Blitbuffer.COLOR_BLACK)
    if self.frame then
        local fw, fh = self.frame:getWidth(), self.frame:getHeight()
        bb:blitFrom(self.frame, x + math.floor((self.dimen.w - fw) / 2),
            y + math.floor((self.dimen.h - fh) / 2), 0, 0, fw, fh)
    end
end

----------------------------------------------------------------
-- Setup screen: "AppDock is preparing your device"
----------------------------------------------------------------

local SetupScreen = InputContainer:extend{
    title = nil, status = nil, details = nil, progress = 0, percent_text = nil,
    error_text = nil, buttons = nil,
}

local function scale(value) return Device.screen:scaleBySize(value) end

function SetupScreen:init()
    self.dimen = Geom:new{ w = Device.screen:getWidth(), h = Device.screen:getHeight() }
    self.hit = {}
    if Device.isTouchDevice and Device:isTouchDevice() then
        self.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    end
end

function SetupScreen:onTap(_, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    for _, button in ipairs(self.hit) do
        if pos.x >= button.x and pos.x < button.x + button.w and pos.y >= button.y and pos.y < button.y + button.h then
            UIManager:nextTick(button.callback)
            return true
        end
    end
    return true
end

local function text_box(text, size, width, color, bold, alignment)
    return TextBoxWidget:new{
        text = text, face = Font:getFace("cfont", size), width = width,
        alignment = alignment or "center", bold = bold, fgcolor = color or Blitbuffer.COLOR_BLACK,
    }
end

function SetupScreen:paintTo(bb, x, y)
    local w, h = self.dimen.w, self.dimen.h
    bb:paintRect(x, y, w, h, Blitbuffer.COLOR_WHITE)
    local margin = math.floor(w * 0.07)
    local inner = w - 2 * margin
    local cursor = y + scale(40)

    local ok, DAppLogo = pcall(require, "appdock_logo")
    if ok and DAppLogo then
        local size = math.max(scale(64), math.min(math.floor(w * 0.22), math.floor(h * 0.16)))
        local pcall_ok, logo = pcall(function()
            return DAppLogo:new{ kind = "appdock", size = size, ink = Blitbuffer.ColorRGB32(96, 178, 55, 0xFF) }
        end)
        if pcall_ok and logo then
            local logo_size = logo:getSize()
            pcall(function() logo:paintTo(bb, x + math.floor((w - logo_size.w) / 2), cursor) end)
            cursor = cursor + logo_size.h + scale(18)
        end
    end

    local function put(widget, gap)
        local size = widget:getSize()
        widget:paintTo(bb, x + math.floor((w - size.w) / 2), cursor)
        cursor = cursor + size.h + (gap or scale(10))
        widget:free()
    end

    put(text_box(self.title or "", 26, inner, nil, true), scale(8))
    put(text_box(self.status or "", 17, inner, Blitbuffer.COLOR_DARK_GRAY), scale(18))

    -- Progress bar
    local bar_w, bar_h = inner, scale(14)
    local bar_x = x + margin
    bb:paintRect(bar_x, cursor, bar_w, bar_h, Blitbuffer.COLOR_DARK_GRAY)
    bb:paintRect(bar_x + 2, cursor + 2, bar_w - 4, bar_h - 4, Blitbuffer.COLOR_WHITE)
    local fill = math.floor((bar_w - 4) * math.max(0, math.min(1, self.progress or 0)))
    if fill > 0 then bb:paintRect(bar_x + 2, cursor + 2, fill, bar_h - 4, Blitbuffer.COLOR_BLACK) end
    cursor = cursor + bar_h + scale(8)
    if self.percent_text then put(text_box(self.percent_text, 15, inner, Blitbuffer.COLOR_DARK_GRAY), scale(16)) end

    -- Details (live installer output or conversion state)
    if self.details and self.details ~= "" then
        put(text_box(_("Details"), 13, inner, Blitbuffer.COLOR_GRAY_4 or Blitbuffer.COLOR_DARK_GRAY, true, "left"), scale(4))
        local detail = text_box(self.details, 13, inner, Blitbuffer.COLOR_DARK_GRAY, false, "left")
        local size = detail:getSize()
        local frame_h = size.h + scale(16)
        bb:paintBorder(x + margin - scale(6), cursor - scale(4), inner + scale(12), frame_h, 1, Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_DARK_GRAY)
        detail:paintTo(bb, x + margin, cursor + scale(4))
        detail:free()
        cursor = cursor + frame_h + scale(12)
    end
    if self.error_text then
        put(text_box(self.error_text, 15, inner, Blitbuffer.COLOR_BLACK), scale(8))
    end

    -- Buttons at the bottom
    self.hit = {}
    local buttons = self.buttons or {}
    if #buttons > 0 then
        local gap = scale(14)
        local button_w = math.floor((inner - gap * (#buttons - 1)) / #buttons)
        local button_h = scale(52)
        local by = y + h - button_h - scale(36)
        for index, button in ipairs(buttons) do
            local bx = x + margin + (index - 1) * (button_w + gap)
            bb:paintBorder(bx, by, button_w, button_h, 2, Blitbuffer.COLOR_BLACK)
            local label = TextWidget:new{ text = button.label, face = Font:getFace("cfont", 18), bold = true }
            local size = label:getSize()
            label:paintTo(bb, bx + math.floor((button_w - size.w) / 2), by + math.floor((button_h - size.h) / 2))
            label:free()
            self.hit[#self.hit + 1] = { x = bx, y = by, w = button_w, h = button_h, callback = button.callback }
        end
    end
end

function SetupScreen:update(fields)
    for key, value in pairs(fields) do self[key] = value end
    UIManager:setDirty(self, "ui")
end

----------------------------------------------------------------
-- Preload (the homescreen modules are loaded while the screens are up)
----------------------------------------------------------------

local function run_one_step(steps)
    if type(steps) == "table" and #steps > 0 then pcall(table.remove(steps, 1)) end
end

local function flush_steps(steps)
    while type(steps) == "table" and #steps > 0 do pcall(table.remove(steps, 1)) end
end

----------------------------------------------------------------
-- Playback
----------------------------------------------------------------

local function play(opts, video)
    local BWR = opts.BWR
    local header = video.header
    local screen = AnimScreen:new{}
    local fps = (header.fps_x100 or FPS * 100) / 100
    local last_index = -1
    local started = time.now()
    local finished = false
    local tick

    local function finish()
        if finished then return end
        finished = true
        UIManager:unschedule(tick)
        flush_steps(opts.preload)
        pcall(function() if screen.frame then screen.frame:free() screen.frame = nil end end)
        pcall(function() video.handle:close() end)
        UIManager:close(screen)
        UIManager:nextTick(function() if opts.on_finish then opts.on_finish() end end)
    end

    tick = function()
        if finished then return end
        local index = math.floor(time.to_s(time.since(started)) * fps)
        if index >= header.frames then return finish() end
        if index ~= last_index then
            local ok, packed = pcall(function() return video.reader:readFrame(index) end)
            if not ok or not packed then return finish() end
            local ok_expand, frame = pcall(BWR.expandColorFrame, packed, header.width, header.height, screen.frame)
            if not ok_expand or not frame then return finish() end
            screen.frame = frame
            last_index = index
            local fw, fh = frame:getWidth(), frame:getHeight()
            UIManager:setDirty(screen, "fast", Geom:new{
                x = math.floor((screen.dimen.w - fw) / 2), y = math.floor((screen.dimen.h - fh) / 2),
                w = fw, h = fh })
        else
            run_one_step(opts.preload)
        end
        UIManager:scheduleIn(0.02, tick)
    end

    screen.onShow = function()
        started = time.now()
        UIManager:setDirty(screen, "full")
        UIManager:scheduleIn(0.05, tick)
        return true
    end
    screen.onCloseWidget = function() finished = true UIManager:unschedule(tick) end
    UIManager:show(screen)
end

----------------------------------------------------------------
-- One-time conversion (progress is reported as a 0..1 fraction)
----------------------------------------------------------------

local function convert(opts, paths, ffmpeg, report, done)
    local BWR = opts.BWR
    local width, height = Anim.frameSize()
    local source = source_dir() .. "assets/boot/boot.mp4"
    local encoder = BWR.newColorEncoder(width, height)
    local handle = io.open(paths.partial, "wb")
    local writer = handle and BWR.newColorWriter(handle, width, height, FPS)
    if not encoder or not handle or not writer then
        if handle then handle:close() end
        os.remove(paths.partial)
        return done(false, _("The boot animation file could not be created."))
    end
    local command = shell_quote(ffmpeg)
        .. " -nostdin -hide_banner -loglevel error -threads 2 -i " .. shell_quote(source)
        .. string.format(" -an -sn -vf %s -pix_fmt rgb24 -f rawvideo - 2>/dev/null",
            shell_quote(string.format("fps=%d,scale=%d:%d:flags=bicubic,format=rgb24", FPS, width, height)))
    local pipe = io.popen(command, "r")
    if not pipe then
        handle:close()
        os.remove(paths.partial)
        return done(false, _("ffmpeg could not be started."))
    end

    local frame_bytes = width * height * 3
    local frames = 0
    local ended = false

    local function stop(success, reason)
        if ended then return end
        ended = true
        pcall(function() pipe:close() end)
        if success and frames > 0 then
            local ok, finalized = pcall(function() return writer:finish() end)
            success = ok and finalized and true or false
        else
            success = false
        end
        pcall(function() handle:close() end)
        if success then success = os.rename(paths.partial, paths.video) and true or false end
        if not success then os.remove(paths.partial) end
        done(success, not success and (reason or _("ffmpeg could not convert the boot video.")) or nil)
    end
    opts.cancel_convert = function() stop(false, "cancelled") end

    local function step()
        if ended then return end
        local ok, data = pcall(function() return pipe:read(frame_bytes) end)
        if not ok then return stop(false) end
        if not data or #data < frame_bytes then return stop(true) end
        local packed_ok, packed = pcall(function() return encoder:pack(data, true) end)
        if not packed_ok or not packed then return stop(false) end
        local write_ok, written = pcall(function() return writer:writeFrame(packed) end)
        if not write_ok or not written then return stop(false) end
        frames = frames + 1
        report(math.min(0.99, frames / EXPECTED_FRAMES), string.format(
            _("Frame %d of about %d\n%d x %d pixels, %d fps, 5-colour dithering"),
            frames, EXPECTED_FRAMES, width, height, FPS))
        run_one_step(opts.preload)
        UIManager:scheduleIn(0, step)
    end
    UIManager:scheduleIn(0.05, step)
end

----------------------------------------------------------------
-- Tool download (reuses the YouTube DApp's verified installer)
----------------------------------------------------------------

local function count_statuses(command)
    local count = 0
    for line in command:gmatch("[^\n]+") do
        if line:match("^set_status '") then count = count + 1 end
    end
    return math.max(1, count)
end

local function last_percent(log)
    local tail = log:sub(-600)
    local value
    for number in tail:gmatch("(%d+%.?%d*)%%") do value = tonumber(number) end
    return value and math.max(0, math.min(100, value)) / 100 or 0
end

local function install_tools(opts, paths, YouTube, report, done)
    local info = YouTube.detectBootstrapPlatform()
    local plan, plan_error = YouTube.bootstrapPlan(info)
    if not plan then return done(false, plan_error, true) end
    local tool_dir = YouTube.managedToolDirectory()
    if not tool_dir then return done(false, _("KOReader's data folder could not be found.")) end
    local work = paths.directory .. "/setup-work"
    os.execute("rm -rf " .. shell_quote(work) .. "; mkdir -p " .. shell_quote(work))
    local tools = YouTube.detectTools({})
    local command, command_error = YouTube.buildBootstrapCommand(
        tool_dir, work, plan, tools.ytdlp == nil, tools.ffmpeg == nil)
    if not command then return done(false, command_error) end
    local total = count_statuses(command)
    local handle, start_error = YouTube._startDetached(YouTube, command, work, "bootstrap")
    if not handle then return done(false, start_error or _("The download process could not be started.")) end

    local started = os.time()
    local ended = false
    local tick
    local function cleanup() os.execute("rm -rf " .. shell_quote(work)) end
    opts.cancel_install = function()
        if ended then return end
        ended = true
        UIManager:unschedule(tick)
        YouTube._killDetached(YouTube, handle)
        cleanup()
    end
    tick = function()
        if ended then return end
        local code, log = YouTube._pollDetached(YouTube, handle)
        if code == nil and os.time() - started > 1800 then
            YouTube._killDetached(YouTube, handle)
            code, log = 124, _("Tool setup timed out after 30 minutes.")
        end
        if code == nil then
            local live = read_file(handle.log) or ""
            local seen = 0
            for _ in live:gmatch("%[setup%]") do seen = seen + 1 end
            local fraction = math.min(0.99, math.max(0, (math.max(0, seen - 1) + last_percent(live)) / total))
            local status = trim_text(read_file(work .. "/bootstrap.status") or "")
            report(fraction, status ~= "" and status or _("Starting the download…"), YouTube.liveLogPreview(live))
            run_one_step(opts.preload)
            UIManager:scheduleIn(1, tick)
            return
        end
        ended = true
        cleanup()
        if code == 0 and YouTube.detectTools({}).ffmpeg then return done(true) end
        local tail = trim_text((log or ""):sub(-300))
        done(false, tail ~= "" and tail or _("The download failed. Check the network connection and try again."))
    end
    UIManager:scheduleIn(1, tick)
end

----------------------------------------------------------------
-- Entry point
----------------------------------------------------------------

-- opts: on_finish (the homescreen may open), preload (list of functions),
-- ffmpeg_path (configured path or ""), fallback (shows the classic boot
-- screen). Returns true when this module took over, false when the caller
-- should show the classic boot screen itself.
function Anim.run(opts)
    local ok_bwr, BWR = pcall(require, "appdock_bwr")
    if not ok_bwr or type(BWR) ~= "table" or not BWR.newColorEncoder then return false end
    opts.BWR = BWR
    local paths = Anim.paths()
    if not paths then return false end

    local video = file_exists(paths.video) and open_video(BWR, paths.video)
    if video then
        play(opts, video)
        return true
    end
    if file_exists(paths.video) then os.remove(paths.video) end -- unreadable cache

    -- Remove caches of the previous clip to free storage.
    os.execute("rm -f " .. shell_quote(paths.directory) .. "/boot_[0-9]*.bwr "
        .. shell_quote(paths.directory) .. "/boot_[0-9]*.part >/dev/null 2>&1")

    if failure_count(paths) >= MAX_FAILURES then return false end
    if not file_exists(source_dir() .. "assets/boot/boot.mp4") then return false end
    local ok_yt, YouTube = pcall(require, "appdock_youtube")
    if not ok_yt or type(YouTube) ~= "table" or not YouTube.detectBootstrapPlatform then return false end

    local screen
    local closed = false
    local function leave(to_classic)
        if closed then return end
        closed = true
        if opts.cancel_install then opts.cancel_install() end
        if opts.cancel_convert then opts.cancel_convert() end
        if screen then UIManager:close(screen) end
        if to_classic and opts.fallback then opts.fallback() end
    end
    local function fail(message, permanent)
        if closed then return end
        if permanent then write_file(paths.failures, tostring(MAX_FAILURES)) else record_failure(paths) end
        screen:update{
            status = _("Setup did not finish."), error_text = message, details = "", percent_text = nil, progress = 0,
            buttons = permanent and { { label = _("Continue"), callback = function() leave(true) end } } or {
                { label = _("Retry"), callback = function() Anim._attempt() end },
                { label = _("Skip"), callback = function() leave(true) end },
            },
        }
    end

    local function convert_stage(base, span)
        local ffmpeg = locate_ffmpeg(opts.ffmpeg_path)
        if not ffmpeg then return fail(_("ffmpeg was not found after the download.")) end
        convert(opts, paths, ffmpeg, function(fraction, details)
            screen:update{ status = _("Creating the boot animation…"), progress = base + span * fraction,
                percent_text = string.format("%d %%", math.floor((base + span * fraction) * 100)), details = details }
        end, function(success, message)
            opts.cancel_convert = nil
            if closed then return end
            local converted = success and open_video(BWR, paths.video)
            if not converted then return fail(message or _("The boot animation could not be created.")) end
            closed = true
            UIManager:close(screen)
            play(opts, converted)
        end)
    end

    function Anim._attempt()
        if closed then return end
        screen:update{ error_text = nil, buttons = { { label = _("Skip"), callback = function() leave(true) end } },
            status = _("Checking your device…"), progress = 0, percent_text = "0 %", details = "" }
        if locate_ffmpeg(opts.ffmpeg_path) then return convert_stage(0, 1) end
        -- ffmpeg is missing: get it (and yt-dlp) first, as the YouTube DApp does.
        local function download()
            install_tools(opts, paths, YouTube, function(fraction, status, details)
                screen:update{ status = status, progress = fraction * 0.8,
                    percent_text = string.format("%d %%", math.floor(fraction * 80)), details = details }
            end, function(success, message, permanent)
                opts.cancel_install = nil
                if closed then return end
                if not success then return fail(message, permanent) end
                convert_stage(0.8, 0.2)
            end)
        end
        local ok_net, NetworkMgr = pcall(require, "ui/network/manager")
        if ok_net and NetworkMgr and NetworkMgr.isOnline and not NetworkMgr:isOnline() then
            screen:update{ status = _("Connecting to Wi-Fi…") }
            if NetworkMgr.turnOnWifiAndWaitForConnection then
                NetworkMgr:turnOnWifiAndWaitForConnection(function()
                    if closed then return end
                    if NetworkMgr:isOnline() then download()
                    else fail(_("No network connection. Connect to Wi-Fi and try again.")) end
                end)
                return
            end
            return fail(_("No network connection. Connect to Wi-Fi and try again."))
        end
        download()
    end

    screen = SetupScreen:new{
        title = _("AppDock is preparing your device"),
        status = _("Checking your device…"), progress = 0, percent_text = "0 %", details = "",
        buttons = { { label = _("Skip"), callback = function() leave(true) end } },
    }
    screen.onShow = function()
        UIManager:setDirty(screen, "full")
        UIManager:nextTick(function() Anim._attempt() end)
        return true
    end
    UIManager:show(screen)
    return true
end

Anim._test = { frameSize = Anim.frameSize, shell_quote = shell_quote }

return Anim
