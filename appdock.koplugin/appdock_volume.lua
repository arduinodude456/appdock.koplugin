-- AppDock volume control.
--
-- Earlier AppDock only broadcast a "SetVolume" event that nothing listened to,
-- so the volume buttons changed a number and nothing else. This module applies
-- the volume where it is actually audible:
--
--   1. BlueZ A2DP absolute volume (org.bluez.MediaTransport1.Volume, 0..127),
--      read back to verify that the headset accepted it.
--   2. ALSA mixer via `amixer` for wired / on-board output.
--   3. Software gain: the GStreamer pipeline in appdock_audio.lua inserts a
--      `volume` element. This is the only layer that is guaranteed to work on
--      the Kobo MediaTek sink (mtkbtmwrpcaudiosink), which has no mixer.
--
-- Audio.lua asks `Volume.softwareGain(backend)` every time it starts playback.
local logger = require("logger")

local Volume = {}

local percent = 100
local last_method = "none"
local listeners = {}
local backend_hint = nil
local persist = nil

local function clamp(value)
    value = tonumber(value) or 100
    return math.max(0, math.min(100, math.floor(value + 0.5)))
end

local function run(command)
    local pipe = io.popen(command .. " 2>&1; echo __APPDOCK_VOL_EXIT:$?", "r")
    if not pipe then return "", false end
    local output = pipe:read("*a") or ""
    pipe:close()
    local code = output:match("__APPDOCK_VOL_EXIT:(%d+)%s*$")
    output = output:gsub("__APPDOCK_VOL_EXIT:%d+%s*$", "")
    return output, code == "0"
end

local function has_command(name)
    local pipe = io.popen("command -v " .. name .. " 2>/dev/null", "r")
    if not pipe then return false end
    local result = pipe:read("*l") or ""
    pipe:close()
    return result ~= ""
end

local cache = {}
local function cached_command(name)
    if cache[name] == nil then cache[name] = has_command(name) end
    return cache[name]
end

-- BlueZ: find the active A2DP transport -------------------------------------

local function bluez_present()
    if not cached_command("dbus-send") then return false end
    local output, ok = run("dbus-send --system --print-reply --reply-timeout=1500 " ..
        "--dest=org.freedesktop.DBus /org/freedesktop/DBus " ..
        "org.freedesktop.DBus.NameHasOwner string:'org.bluez'")
    return ok and output:match("boolean true") ~= nil
end

local function find_transports()
    local output, ok = run("dbus-send --system --print-reply --reply-timeout=3000 --dest=org.bluez / " ..
        "org.freedesktop.DBus.ObjectManager.GetManagedObjects")
    if not ok then return {} end
    local transports, path = {}, nil
    for line in output:gmatch("[^\n]+") do
        local found = line:match('object path "(.-)"')
        if found then path = found end
        if path and line:match('string "org%.bluez%.MediaTransport1"') then
            transports[#transports + 1] = path
            path = nil
        end
    end
    return transports
end

local function set_transport_volume(value)
    if not bluez_present() then return false end
    local applied = false
    local raw = math.floor(value * 127 / 100 + 0.5)
    for _, transport in ipairs(find_transports()) do
        local _, ok = run(string.format(
            "dbus-send --system --print-reply --reply-timeout=3000 --dest=org.bluez %s " ..
            "org.freedesktop.DBus.Properties.Set string:'org.bluez.MediaTransport1' " ..
            "string:'Volume' variant:uint16:%d", transport, raw))
        if ok then
            -- Verify: a headset without AVRCP absolute volume accepts the call
            -- on some BlueZ builds without changing anything.
            local out, get_ok = run(string.format(
                "dbus-send --system --print-reply --reply-timeout=3000 --dest=org.bluez %s " ..
                "org.freedesktop.DBus.Properties.Get string:'org.bluez.MediaTransport1' string:'Volume'",
                transport))
            local got = get_ok and tonumber(out:match("uint16%s+(%d+)"))
            if got and math.abs(got - raw) <= 1 then applied = true end
        end
    end
    return applied
end

-- ALSA ------------------------------------------------------------------------

local MIXER_CONTROLS = { "Master", "PCM", "Speaker", "Headphone", "Digital", "Playback" }

local function set_alsa_volume(value)
    if not cached_command("amixer") then return false end
    local listing, ok = run("amixer scontrols")
    if not ok then return false end
    for _, control in ipairs(MIXER_CONTROLS) do
        if listing:find("'" .. control .. "'", 1, true) then
            local _, set_ok = run(string.format("amixer -q sset '%s' %d%%", control, value))
            if set_ok then return true end
        end
    end
    return false
end

-- Public API --------------------------------------------------------------------

function Volume.get()
    return percent
end

-- Called after every change so the level survives a restart.
function Volume.setPersist(callback)
    persist = callback
end

function Volume.load(value)
    percent = clamp(value)
end

-- Applies the volume to every layer. Returns the percentage and a short label
-- naming the layers that took effect (for display in the UI).
local last_apply, pending = 0, false

local function clock()
    local ok, socket = pcall(require, "socket")
    if ok and socket and socket.gettime then return socket.gettime() end
    return os.time()
end

function Volume.set(value, immediate)
    percent = clamp(value)
    -- A slider drag calls this many times a second; every call shells out, so
    -- coalesce bursts into one trailing apply.
    if not immediate and clock() - last_apply < 0.2 then
        if not pending then
            pending = true
            local ok, UIManager = pcall(require, "ui/uimanager")
            if ok and UIManager then
                UIManager:scheduleIn(0.25, function() pending = false; Volume.set(percent, true) end)
            else
                pending = false
            end
        end
        return percent, last_method
    end
    last_apply = clock()
    local layers = {}
    -- On the MediaTek sink the software gain is the single control; touching a
    -- hardware layer as well would attenuate twice.
    if backend_hint ~= "mtk-gstreamer" then
        local ok_transport, transport = pcall(set_transport_volume, percent)
        if ok_transport and transport then layers[#layers + 1] = "Bluetooth" end
        local ok_alsa, alsa = pcall(set_alsa_volume, percent)
        if ok_alsa and alsa then layers[#layers + 1] = "ALSA" end
    end
    if backend_hint == "mtk-gstreamer" or #layers == 0 then layers[#layers + 1] = "GStreamer" end
    last_method = table.concat(layers, " + ")
    logger.info("appdock volume:", percent, last_method)
    if persist then pcall(persist, percent) end
    for _, listener in ipairs(listeners) do pcall(listener, percent) end
    return percent, last_method
end

function Volume.setBackend(name)
    backend_hint = name
end

function Volume.method()
    return last_method
end

-- Gain applied inside the GStreamer pipeline. On the MediaTek sink it is the
-- only effective control, so it is always used there; for other backends
-- (aplay/tinyplay) there is no software stage and the hardware layers apply.
function Volume.softwareGain(backend)
    if backend == "mtk-gstreamer" then return percent / 100 end
    return 1.0
end

function Volume.hasSoftwareStage()
    return backend_hint == "mtk-gstreamer"
end

function Volume.onChange(callback)
    listeners[#listeners + 1] = callback
end

-- Step dialog: -10 / -5 / +5 / +10, mute, presets. `save` is called with the
-- new percentage so the caller can persist it in the AppDock settings.
function Volume.showDialog(save)
    local UIManager = require("ui/uimanager")
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local function show()
        if dialog then UIManager:close(dialog) end
        local filled = math.floor(percent / 10 + 0.5)
        local bar = string.rep("█", filled) .. string.rep("░", 10 - filled)
        local function step(delta)
            return function()
                Volume.set(percent + delta)
                if save then pcall(save, percent) end
                show()
            end
        end
        local function preset(value)
            return function()
                Volume.set(value)
                if save then pcall(save, percent) end
                show()
            end
        end
        dialog = ButtonDialog:new{
            title = string.format("Lautstärke: %d%%\n%s\nWirkt über: %s", percent, bar, last_method),
            buttons = {
                { { text = "−10", callback = step(-10) }, { text = "−5", callback = step(-5) },
                  { text = "+5", callback = step(5) }, { text = "+10", callback = step(10) } },
                { { text = "Stumm", callback = preset(0) }, { text = "25 %", callback = preset(25) },
                  { text = "50 %", callback = preset(50) }, { text = "100 %", callback = preset(100) } },
                { { text = "Schließen", callback = function() UIManager:close(dialog) end } },
            },
        }
        UIManager:show(dialog)
    end
    show()
end

return Volume
