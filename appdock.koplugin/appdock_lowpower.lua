--[[--
AppDock LowPower: erkennt schwache Geraete (z. B. Kobo Clara Colour, 512 MB RAM)
und liefert Profile fuer Animationen.

settings.performance = "auto" (Standard) | "low" | "normal"
  auto   = Clara Colour / Clara BW oder <= 640 MB RAM gelten als schwach
  low    = immer das sparsame Profil
  normal = nie
--]]--

local Device = require("device")

local LowPower = {}

local cached_auto

local function totalRamMb()
    local f = io.open("/proc/meminfo", "r")
    if not f then return nil end
    local text = f:read("*a") or ""
    f:close()
    local kb = tonumber(text:match("MemTotal:%s*(%d+)"))
    return kb and math.floor(kb / 1024) or nil
end

local function detectAuto()
    if cached_auto ~= nil then return cached_auto end
    local model = type(Device.model) == "string" and Device.model:lower() or ""
    local weak = model:find("spacolour", 1, true) or model:find("spabw", 1, true)
        or model:find("clara", 1, true)
    if not weak then
        local mb = totalRamMb()
        weak = mb ~= nil and mb <= 640
    end
    cached_auto = weak and true or false
    return cached_auto
end

function LowPower.bind(appdock) LowPower._appdock = appdock end

function LowPower.active(appdock)
    appdock = appdock or LowPower._appdock
    local s = appdock and appdock.settings
    local mode = type(s) == "table" and s.performance or "auto"
    if mode == "low" then return true end
    if mode == "normal" then return false end
    return detectAuto()
end

--- Frames/Intervall fuer Slide-Animationen. Weniger Frames, laengere Pausen:
-- auf dem Clara Colour kostet jeder "fast"-Refresh mehr als der Frame-Takt.
function LowPower.adjust(frames, interval, appdock)
    if not LowPower.active(appdock) then return frames, interval end
    return math.max(3, math.ceil(frames * 0.5)), math.max(interval, 0.055)
end

return LowPower
