-- AppDock-owned Bluetooth controls.
--
-- Independent implementation for Kobo's BlueZ D-Bus API and the Kobo MediaTek
-- service (Libra Colour). It needs only `dbus-send`; bluetoothctl and
-- audiobook.koplugin are not required.
--
-- Features
--   * Live device search: results appear while scanning, no reopening needed.
--   * Pairing inside AppDock: Pair -> Trust -> Connect in one tap.
--   * Connect / disconnect / forget (un-pair) for known devices.
--   * Working volume control (see appdock_volume.lua).
--   * Diagnostics screen that shows what the Bluetooth service offers.
local UIManager = require("ui/uimanager")
local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")

local okv, Volume = pcall(require, "appdock_volume")
if not okv then Volume = nil end

local Bluetooth = {}

local MTK_SERVICE = "com.kobo.mtk.bluedroid"
local DESTINATION = "org.bluez"
local ADAPTER = "/org/bluez/hci0"
local ADAPTER_IFACE = "org.bluez.Adapter1"
local DEVICE_IFACE = "org.bluez.Device1"
local PROPERTIES = "org.freedesktop.DBus.Properties"
local OBJECT_MANAGER = "org.freedesktop.DBus.ObjectManager"

local SCAN_SECONDS = 45       -- discovery stops by itself; it drains the battery
local POLL_SECONDS = 2.5      -- how often the open list refreshes while scanning

local state = {
    dialog = nil, sub = nil, busy = false, rendering = false, opening = false,
    scanning = false, scan_deadline = 0, signature = "",
    devices = {}, hidden = 0, powered = false, destination = nil,
    show_unnamed = false,
}

----------------------------------------------------------------
-- D-Bus plumbing
----------------------------------------------------------------

local command_cache = {}
local function has_command(name)
    if command_cache[name] ~= nil then return command_cache[name] end
    local pipe = io.popen("command -v " .. name .. " 2>/dev/null", "r")
    local found = false
    if pipe then
        found = (pipe:read("*l") or "") ~= ""
        pipe:close()
    end
    command_cache[name] = found
    return found
end

local function dbus(cmd)
    if not has_command("dbus-send") then return "", false end
    local pipe = io.popen(cmd .. " 2>&1; echo __APPDOCK_BT_EXIT:$?", "r")
    if not pipe then return "", false end
    local output = pipe:read("*a") or ""
    pipe:close()
    local code = output:match("__APPDOCK_BT_EXIT:(%d+)%s*$")
    output = output:gsub("__APPDOCK_BT_EXIT:%d+%s*$", "")
    return output, code == "0"
end

local function command(method, path, arguments, timeout_ms)
    return string.format("dbus-send --system --print-reply --reply-timeout=%d --dest=%s %s %s %s",
        timeout_ms or 5000, DESTINATION, path, method, arguments or "")
end

-- "Error org.bluez.Error.AuthenticationFailed: Authentication Failed" -> text
local function error_text(output)
    if type(output) ~= "string" then return "" end
    local name, message = output:match("Error ([%w%.]+): ([^\n]*)")
    if name then
        local short = name:match("([%w]+)$") or name
        return (message and message ~= "") and (short .. ": " .. message) or short
    end
    return (output:match("([^\n]+)") or ""):sub(1, 120)
end

local function detect_destination()
    if not has_command("dbus-send") then return nil end
    local output, ok = dbus("dbus-send --system --print-reply --reply-timeout=1500 " ..
        "--dest=org.freedesktop.DBus /org/freedesktop/DBus " ..
        "org.freedesktop.DBus.NameHasOwner string:'" .. MTK_SERVICE .. "'")
    if ok and output:match("boolean true") then return MTK_SERVICE end
    local bluez_out, bluez_ok = dbus("dbus-send --system --print-reply --reply-timeout=1500 " ..
        "--dest=org.freedesktop.DBus /org/freedesktop/DBus " ..
        "org.freedesktop.DBus.NameHasOwner string:'org.bluez'")
    if bluez_ok and bluez_out:match("boolean true") then return "org.bluez" end
    return nil
end

local function is_powered()
    local output, ok = dbus(command(PROPERTIES .. ".Get", ADAPTER,
        string.format("string:'%s' string:'Powered'", ADAPTER_IFACE)))
    return ok and output:match("boolean true") ~= nil
end

local function set_powered(value)
    return dbus(command(PROPERTIES .. ".Set", ADAPTER,
        string.format("string:'%s' string:'Powered' variant:boolean:%s", ADAPTER_IFACE, value and "true" or "false")))
end

local function set_device_trusted(path)
    return dbus(command(PROPERTIES .. ".Set", path,
        string.format("string:'%s' string:'Trusted' variant:boolean:true", DEVICE_IFACE)))
end

----------------------------------------------------------------
-- Device list
----------------------------------------------------------------

-- Parses the dbus-send dump of GetManagedObjects. Only org.bluez.Device1
-- properties are read. (The previous parser used the pattern "(true|false)",
-- which Lua does not support, so Connected/Paired were never detected.)
--
-- Only a line that STARTS with `object path` opens a new object. Property
-- values such as `variant object path "/org/bluez/hci0"` (the Device1 "Adapter"
-- property) used to be mistaken for a new object: the device was dropped in
-- the middle of its properties, so every property listed after "Adapter" -
-- Name, Alias, Paired, Connected - was lost and every device looked unnamed.
local function parse_devices(output)
    local devices = {}
    local path, device, key
    for line in output:gmatch("[^\n]+") do
        local object = line:match('^%s*object path "(.-)"%s*$')
        if object then
            path, device, key = object, nil, nil
        else
            local iface = line:match('^%s*string "([%w%.]+%.[%w%.]+)"%s*$')
            if iface then
                key = nil
                if iface == DEVICE_IFACE and path and path:match("/dev_[%x_]+$") then
                    local address = (path:match("/dev_([%x_]+)$"):gsub("_", ":"))
                    device = { path = path, address = address, name = "", alias = "",
                               connected = false, paired = false, trusted = false }
                    devices[#devices + 1] = device
                else
                    device = nil
                end
            elseif device then
                local k = line:match('^%s*string "(%w+)"%s*$')
                if k then
                    key = k
                elseif key then
                    local sv = line:match('variant%s+string "(.-)"')
                    local bv = line:match("variant%s+boolean%s+(%a+)")
                    local iv = line:match("variant%s+int16%s+(-?%d+)")
                    if sv then
                        if key == "Name" then device.name = sv
                        elseif key == "Alias" then device.alias = sv
                        elseif key == "Icon" then device.icon = sv
                        elseif key == "Address" then device.address = sv end
                    elseif bv then
                        local flag = bv == "true"
                        if key == "Connected" then device.connected = flag
                        elseif key == "Paired" then device.paired = flag
                        elseif key == "Trusted" then device.trusted = flag end
                    elseif iv and key == "RSSI" then
                        device.rssi = tonumber(iv)
                    end
                    if sv or bv or iv then key = nil end
                end
            end
        end
    end
    return devices
end

local function compact_hex(text)
    return (tostring(text or ""):gsub("[^%x]", ""):lower())
end

local function display_name(device)
    -- An empty or address-only text is no name (BlueZ and the Kobo service
    -- default Alias to the address, written with dashes or colons).
    local function usable(text)
        if not text or text:match("^%s*$") then return false end
        return compact_hex(text) ~= compact_hex(device.address) and
            not text:match("^%x%x[%-:]%x%x[%-:]%x%x[%-:]%x%x[%-:]%x%x[%-:]%x%x$")
    end
    if usable(device.name) then return device.name end
    if usable(device.alias) then return device.alias end
    return nil
end

local function fetch_devices()
    local output, ok = dbus(command(OBJECT_MANAGER .. ".GetManagedObjects", "/", "", 4000))
    if not ok then return {}, 0 end
    local all = parse_devices(output)
    local shown, hidden = {}, 0
    for _, device in ipairs(all) do
        device.label = display_name(device)
        if device.label or device.paired or device.connected or state.show_unnamed then
            device.label = device.label or device.address
            shown[#shown + 1] = device
        else
            hidden = hidden + 1 -- anonymous beacons / unnamed BLE advertisers
        end
    end
    table.sort(shown, function(a, b)
        local ra = a.connected and 3 or (a.paired and 2 or 1)
        local rb = b.connected and 3 or (b.paired and 2 or 1)
        if ra ~= rb then return ra > rb end
        local sa, sb = a.rssi or -200, b.rssi or -200
        if sa ~= sb then return sa > sb end
        return a.label:lower() < b.label:lower()
    end)
    return shown, hidden
end

local function signature_of(devices, scanning)
    local parts = { scanning and "S" or "-" }
    for _, d in ipairs(devices) do
        parts[#parts + 1] = table.concat({ d.path, d.label, tostring(d.connected), tostring(d.paired),
            tostring(math.floor((d.rssi or -200) / 10)) }, "|")
    end
    return table.concat(parts, "\n")
end

----------------------------------------------------------------
-- UI helpers
----------------------------------------------------------------

local function notify(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 4 })
end

local function widget_shown(widget)
    if not widget then return false end
    if UIManager.isWidgetShown then
        local ok, shown = pcall(UIManager.isWidgetShown, UIManager, widget)
        if ok then return shown end
    end
    return true
end

local poll
local render

local function schedule_poll()
    UIManager:unschedule(poll)
    UIManager:scheduleIn(POLL_SECONDS, poll)
end

local function stop_scan()
    if state.scanning then
        dbus(command(ADAPTER_IFACE .. ".StopDiscovery", ADAPTER))
        state.scanning = false
    end
end

local function close_sub()
    if state.sub then UIManager:close(state.sub); state.sub = nil end
end

local function cleanup()
    UIManager:unschedule(poll)
    stop_scan()
    close_sub()
    state.dialog = nil
    state.busy = false
end

local function close_main()
    local dialog = state.dialog
    cleanup()
    if dialog then UIManager:close(dialog) end
end

local function reload(force)
    local devices, hidden = fetch_devices()
    local signature = signature_of(devices, state.scanning)
    local changed = signature ~= state.signature
    state.devices, state.hidden, state.signature = devices, hidden, signature
    if changed or force then render() end
end

-- Runs `work` after the "busy" message has had a chance to paint, because
-- pairing blocks for up to 40 s inside dbus-send.
local function with_busy(message, work)
    state.busy = true
    local info = InfoMessage:new{ text = message }
    UIManager:show(info)
    UIManager:scheduleIn(0.25, function()
        pcall(function() UIManager:forceRePaint() end)
        local ok, err = pcall(work)
        UIManager:close(info)
        state.busy = false
        if not ok then notify("Bluetooth-Fehler: " .. tostring(err), 6) end
        if state.dialog then
            UIManager:scheduleIn(0.6, function() if state.dialog then reload(true) end end)
        end
    end)
end

----------------------------------------------------------------
-- Device actions
----------------------------------------------------------------

local function connect_device(device)
    local out, ok = dbus(command(DEVICE_IFACE .. ".Connect", device.path, "", 25000))
    if ok or out:find("AlreadyConnected", 1, true) then
        notify("Verbunden: " .. device.label)
        return true
    end
    notify("Verbinden fehlgeschlagen (" .. device.label .. ")\n" .. error_text(out), 6)
    return false
end

local function pair_device(device)
    stop_scan() -- discovery slows pairing down and can make it fail
    if not device.paired then
        local out, ok = dbus(command(DEVICE_IFACE .. ".Pair", device.path, "", 40000))
        if not ok and not out:find("AlreadyExists", 1, true) then
            -- The MediaTek service may pair implicitly when connecting.
            local implicit = out:find("UnknownMethod", 1, true) or out:find("UnknownObject", 1, true)
                or out:find("NotSupported", 1, true) or out:find("ServiceUnknown", 1, true)
            if not implicit then
                local reason = error_text(out)
                local hint = ""
                if out:find("AuthenticationFailed", 1, true) or out:find("AuthenticationRejected", 1, true) then
                    hint = "\nTipp: Gerät in den Kopplungsmodus versetzen und es danach erneut versuchen."
                elseif out:find("Timeout", 1, true) then
                    hint = "\nTipp: Das Gerät hat nicht rechtzeitig geantwortet – näher heranlegen."
                elseif out:lower():find("agent", 1, true) then
                    hint = "\nDieses Gerät verlangt eine PIN-Eingabe, die per D-Bus ohne Agent nicht möglich ist."
                end
                notify("Koppeln fehlgeschlagen (" .. device.label .. ")\n" .. reason .. hint, 8)
                return false
            end
        end
    end
    set_device_trusted(device.path) -- lets the headset reconnect by itself later
    return connect_device(device)
end

local function disconnect_device(device)
    local out, ok = dbus(command(DEVICE_IFACE .. ".Disconnect", device.path, "", 10000))
    notify(ok and ("Getrennt: " .. device.label) or ("Trennen fehlgeschlagen\n" .. error_text(out)))
end

local function forget_device(device)
    local out, ok = dbus(command(ADAPTER_IFACE .. ".RemoveDevice", ADAPTER,
        "objpath:'" .. device.path .. "'", 8000))
    notify(ok and ("Entkoppelt: " .. device.label) or ("Entkoppeln fehlgeschlagen\n" .. error_text(out)))
end

local function show_device_actions(device)
    close_sub()
    local buttons = {}
    local function add(text, callback)
        buttons[#buttons + 1] = { { text = text, callback = function()
            close_sub()
            callback()
        end } }
    end
    if device.connected then
        add("Trennen", function() with_busy("Trenne " .. device.label .. " …", function() disconnect_device(device) end) end)
        if Volume then add("Lautstärke", function() Bluetooth.showVolume() end) end
    elseif device.paired then
        add("Verbinden", function() with_busy("Verbinde mit " .. device.label .. " …", function() connect_device(device) end) end)
    else
        add("Koppeln und verbinden", function() with_busy("Koppeln mit " .. device.label .. " …", function() pair_device(device) end) end)
    end
    if device.paired then
        add("Entkoppeln (vergessen)", function() with_busy("Entkopple " .. device.label .. " …", function() forget_device(device) end) end)
    end
    buttons[#buttons + 1] = { { text = "Abbrechen", callback = close_sub } }
    local status = device.connected and "verbunden" or (device.paired and "gekoppelt" or "nicht gekoppelt")
    state.sub = ButtonDialog:new{ title = device.label .. "\n" .. device.address .. " · " .. status, buttons = buttons }
    UIManager:show(state.sub)
end

----------------------------------------------------------------
-- Diagnostics
----------------------------------------------------------------

local function show_diagnostics()
    local lines = {}
    local function add(text) lines[#lines + 1] = text end
    add("Dienst: " .. tostring(DESTINATION))
    add("dbus-send: " .. (has_command("dbus-send") and "ja" or "NEIN"))
    add("Adapter eingeschaltet: " .. (is_powered() and "ja" or "nein"))
    local devices, hidden = fetch_devices()
    add(string.format("Geräte: %d sichtbar, %d unbenannt ausgeblendet", #devices, hidden))
    add("amixer: " .. (has_command("amixer") and "ja" or "nein"))
    add("gst-inspect-1.0: " .. (has_command("gst-inspect-1.0") and "ja" or "nein"))
    if Volume then add("Lautstärke: " .. Volume.get() .. "% (" .. Volume.method() .. ")") end
    local introspect = dbus(command("org.freedesktop.DBus.Introspectable.Introspect", "/", "", 3000))
    local found = {}
    for name in introspect:gmatch('<interface name="([^"]+)"') do found[#found + 1] = name end
    for name in introspect:gmatch('<node name="([^"]+)"') do found[#found + 1] = "→ " .. name end
    add("Schnittstellen/Knoten unter '/': " .. (#found > 0 and table.concat(found, ", ") or "keine Antwort"))
    local text = table.concat(lines, "\n")
    local ok, TextViewer = pcall(require, "ui/widget/textviewer")
    if ok and TextViewer then
        UIManager:show(TextViewer:new{ title = "Bluetooth-Diagnose", text = text })
    else
        notify(text, 20)
    end
end

----------------------------------------------------------------
-- Main dialog
----------------------------------------------------------------

local function device_label(device)
    local prefix = device.connected and "● " or (device.paired and "○ " or "+ ")
    local suffix = device.connected and "  (verbunden)" or (device.paired and "  (gekoppelt)" or "")
    if not device.paired and device.rssi then suffix = string.format("  (%d dBm)", device.rssi) end
    return prefix .. device.label .. suffix
end

render = function()
    if not state.dialog and not state.opening then return end
    state.rendering = true
    local old = state.dialog
    local buttons = {
        { { text = state.powered and "Bluetooth ausschalten" or "Bluetooth einschalten", callback = function()
            stop_scan()
            local _, ok = set_powered(not state.powered)
            if not ok then
                notify("Bluetooth konnte nicht umgeschaltet werden.")
                return
            end
            -- The adapter needs a moment before it answers again.
            close_main()
            UIManager:scheduleIn(1.5, function() Bluetooth.show() end)
        end } },
    }
    if state.powered then
        buttons[#buttons + 1] = { { text = state.scanning and "Suche beenden" or "Nach Geräten suchen", callback = function()
            if state.scanning then
                stop_scan()
            else
                local out, ok = dbus(command(ADAPTER_IFACE .. ".StartDiscovery", ADAPTER, "", 8000))
                if ok or out:find("InProgress", 1, true) then
                    state.scanning = true
                    state.scan_deadline = os.time() + SCAN_SECONDS
                    schedule_poll()
                else
                    notify("Suche konnte nicht gestartet werden.\n" .. error_text(out), 6)
                end
            end
            reload(true)
        end } }
        for _, device in ipairs(state.devices) do
            buttons[#buttons + 1] = { { text = device_label(device), callback = function()
                show_device_actions(device)
            end } }
        end
        if state.hidden > 0 then
            buttons[#buttons + 1] = { { text = string.format("%d unbenannte Geräte anzeigen", state.hidden), callback = function()
                state.show_unnamed = true
                reload(true)
            end } }
        elseif state.show_unnamed then
            buttons[#buttons + 1] = { { text = "Unbenannte Geräte wieder ausblenden", callback = function()
                state.show_unnamed = false
                reload(true)
            end } }
        end
        if Volume then
            buttons[#buttons + 1] = { { text = string.format("Lautstärke: %d%%", Volume.get()), callback = function()
                Bluetooth.showVolume()
            end } }
        end
    end
    buttons[#buttons + 1] = {
        { text = "Diagnose", callback = function() show_diagnostics() end },
        { text = "Schließen", callback = close_main },
    }
    local title = "Bluetooth (" .. (state.destination == MTK_SERVICE and "Kobo MTK" or "BlueZ") .. ")"
    if state.scanning then
        title = title .. "\nSuche läuft … " .. math.max(0, state.scan_deadline - os.time()) .. " s"
    end
    local dialog = ButtonDialog:new{ title = title, buttons = buttons, rows_per_page = { 5, 7 } }
    state.dialog = dialog
    UIManager:show(dialog)
    if old then UIManager:close(old) end
    state.rendering = false
end

poll = function()
    if not state.dialog then return end
    if not state.rendering and not widget_shown(state.dialog) and not widget_shown(state.sub) then
        -- The list was dismissed by tapping outside of it.
        cleanup()
        return
    end
    if state.sub and not widget_shown(state.sub) then state.sub = nil end
    if state.busy or state.sub then
        schedule_poll()
        return
    end
    if state.scanning and os.time() >= state.scan_deadline then stop_scan() end
    reload(false)
    if state.scanning then schedule_poll() end
end

function Bluetooth.show()
    cleanup()
    local destination = detect_destination()
    if not destination then
        notify("Bluetooth ist auf diesem Gerät nicht verfügbar: Kein BlueZ-/Kobo-Bluetooth-D-Bus-Dienst gefunden.", 6)
        return
    end
    DESTINATION = destination
    state.destination = destination
    state.powered = is_powered()
    state.scanning = false
    state.signature = ""
    state.show_unnamed = false
    state.devices, state.hidden = {}, 0
    if state.powered then state.devices, state.hidden = fetch_devices() end
    state.opening = true
    render()
    state.opening = false
end

----------------------------------------------------------------
-- Volume
----------------------------------------------------------------

function Bluetooth.showVolume(save)
    if not Volume or not Volume.showDialog then
        notify("Lautstärkesteuerung nicht verfügbar.")
        return
    end
    Volume.showDialog(save)
end

return Bluetooth
