--[[--
AppDock Wi-Fi: turn Wi-Fi on/off without freezing the UI (Kobo).

Stock KOReader turns Wi-Fi on synchronously: enable-wifi.sh (module load,
wpa_supplicant start), a scan, the association and obtain-ip.sh (DHCP) all run
inside the UI thread, which can block for 5-20 s with no tap or repaint.

KOReader already ships the right tool for this: restore-wifi-async.sh, which
does the same steps in a background shell and tears Wi-Fi down again if the
access point does not answer. Its companion (NetworkMgr:scheduleConnectivityCheck)
polls every 0.25 s without blocking. This module routes turnOnWifi through that
path whenever a saved network exists, and runs the "off" sequence in the
background for the AppDock toggle (never for the suspend path, which must be
synchronous).

If no network is saved yet, or anything looks unusual, the original blocking
behavior (scan menu included) is used unchanged.

Switch: an empty file `appdock_nowifiasync` in the KOReader data directory.
--]]--

local Wifi = { installed = false }

local LOCK = "/tmp/appdock_wifi_off.lock"

local function log(line)
    local ok, Prof = pcall(require, "appdock_prof")
    if ok and type(Prof) == "table" and Prof.log then pcall(Prof.log, "wifi: " .. line) end
end

local function exists(path)
    local fh = io.open(path, "r")
    if fh then fh:close(); return true end
    return false
end

local function hasNetworkBlock(path)
    local fh = io.open(path, "r")
    if not fh then return false end
    local found = false
    for line in fh:lines() do
        if line:match("^%s*network%s*=%s*{") then found = true; break end
    end
    fh:close()
    return found
end

local function hasKnownNetwork(NetworkMgr)
    local ok, settings = pcall(function()
        if not NetworkMgr.nw_settings and NetworkMgr.readNWSettings then NetworkMgr:readNWSettings() end
        return NetworkMgr.nw_settings
    end)
    if ok and settings and type(settings.data) == "table" and next(settings.data) ~= nil then return true end
    return hasNetworkBlock("/mnt/onboard/.kobo/wpa_supplicant.conf")
        or hasNetworkBlock("/etc/wpa_supplicant/wpa_supplicant.conf")
end

local function dataDir()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok and DataStorage then
        local ok_dir, dir = pcall(DataStorage.getDataDir, DataStorage)
        if ok_dir and type(dir) == "string" then return dir end
    end
    return "."
end

function Wifi.install()
    if Wifi.installed then return true end
    local Device = require("device")
    if not (Device.isKobo and Device:isKobo()) then return false end
    if exists(dataDir() .. "/appdock_nowifiasync") then return false end
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or type(NetworkMgr) ~= "table" or type(NetworkMgr.turnOnWifi) ~= "function" then return false end
    if not Device:hasWifiRestore() then return false end
    local UIManager = require("ui/uimanager")

    local original_on = NetworkMgr.turnOnWifi
    local original_off = NetworkMgr.turnOffWifi

    function NetworkMgr:turnOnWifi(complete_callback, interactive)
        if not hasKnownNetwork(self) then
            log("no saved network, using the stock (blocking) path")
            return original_on(self, complete_callback, interactive)
        end
        log("turning Wi-Fi on in the background")
        -- Wait for a still-running background "off" before enabling again.
        os.execute("(while [ -e " .. LOCK .. " ]; do usleep 100000; done; ./restore-wifi-async.sh) >/dev/null 2>&1 &")
        -- complete_callback is the connectivity-check starter (see NetworkMgr:enableWifi):
        -- it polls every 0.25 s and fires NetworkConnected / the user's callback.
        if complete_callback then complete_callback() end
        return true
    end

    -- Only the AppDock toggle asks for a background "off". Everything else (suspend,
    -- exit, KOReader's own menu) keeps the synchronous behavior it depends on.
    function NetworkMgr:turnOffWifi(complete_callback)
        if not NetworkMgr._appdock_async_off then
            return original_off(self, complete_callback)
        end
        NetworkMgr._appdock_async_off = nil
        log("turning Wi-Fi off in the background")
        os.execute("touch " .. LOCK .. "; (./release-ip.sh; ./disable-wifi.sh; rm -f " .. LOCK .. ") >/dev/null 2>&1 &")
        if complete_callback then
            -- Report completion only once the interface is really gone, so the UI
            -- does not redraw a stale "Wi-Fi on" state.
            local waited = 0
            local function poll()
                waited = waited + 0.3
                if not exists(LOCK) or waited > 20 then
                    complete_callback()
                else
                    UIManager:scheduleIn(0.3, poll)
                end
            end
            UIManager:scheduleIn(0.3, poll)
        end
    end

    Wifi.installed = true
    log("installed")
    return true
end

-- Used by AppDock's own Wi-Fi toggle when switching off.
function Wifi.markAsyncOff(NetworkMgr)
    if Wifi.installed and NetworkMgr then NetworkMgr._appdock_async_off = true end
end

return Wifi
