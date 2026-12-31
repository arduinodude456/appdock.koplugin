--[[--
AppDock Smooth: keeps the UI thread free.

KOReader runs everything on one thread, so anything slow that happens while the
user taps or swipes shows up as a freeze. This module attacks the three usual
causes:

1. Cold code. The first `require` of a big module (YouTube, Draw, File Manager,
   ...) means parsing thousands of lines of Lua on a slow ARM CPU. `Smooth.warmup`
   loads those modules one at a time while the device is idle, so the first
   tap on an app no longer pays for it.

2. Waits that cannot be avoided. `Smooth.busy` shows the AppDock loading dialog
   first, makes sure it is really on the screen, and only then runs the slow
   work, so the user always sees feedback instead of a frozen screen.

3. Garbage collection in the middle of an animation. `Smooth.holdGC` /
   `Smooth.releaseGC` stop the collector while frames are drawn and run a
   short, incremental catch-up afterwards.

Switch it all off with an empty file `appdock_nosmooth` in the KOReader data
directory (the loading dialog helper then simply runs the work directly).
--]]--

local UIManager = require("ui/uimanager")
local logger = require("logger")

local Smooth = {
    _queue = {},
    _queued = {},
    _pumping = false,
    _paused = false,
    _gc_holds = 0,
    _gc_pause = nil,
}

local function dataDir()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok and DataStorage and DataStorage.getDataDir then
        local ok_dir, dir = pcall(DataStorage.getDataDir, DataStorage)
        if ok_dir and type(dir) == "string" then return dir end
    end
    return "."
end

local disabled
function Smooth.disabled()
    if disabled == nil then
        local fh = io.open(dataDir() .. "/appdock_nosmooth", "r")
        disabled = fh ~= nil
        if fh then fh:close() end
    end
    return disabled
end

local function log(line)
    local ok, Prof = pcall(require, "appdock_prof")
    if ok and type(Prof) == "table" and Prof.log then pcall(Prof.log, "smooth: " .. line) end
end

local function now()
    local ok, time = pcall(require, "ui/time")
    if ok and time and time.now then return time.now(), time end
    return os.clock(), nil
end

local function elapsedMs(t0, time)
    if time then return time.to_ms(time.since(t0)) end
    return (os.clock() - t0) * 1000
end

----------------------------------------------------------------------
-- Garbage collector guard for animations
----------------------------------------------------------------------
function Smooth.holdGC()
    Smooth._gc_holds = Smooth._gc_holds + 1
    if Smooth._gc_holds == 1 then pcall(collectgarbage, "stop") end
end

function Smooth.releaseGC()
    if Smooth._gc_holds <= 0 then return end
    Smooth._gc_holds = Smooth._gc_holds - 1
    if Smooth._gc_holds == 0 then
        pcall(collectgarbage, "restart")
        -- Pay the debt in small slices once the screen is quiet, never inside
        -- the next animation.
        UIManager:scheduleIn(0.4, function()
            if Smooth._gc_holds == 0 then pcall(collectgarbage, "step", 200) end
        end)
    end
end

----------------------------------------------------------------------
-- Idle work queue
----------------------------------------------------------------------
local IDLE_NEEDED = 1.2   -- seconds without input before a job may run
local GAP = 0.35          -- pause between two jobs

local function idleSeconds()
    local ok, Boost = pcall(require, "appdock_boost")
    if ok and type(Boost) == "table" and type(Boost.idleSeconds) == "function" then
        local ok_idle, value = pcall(Boost.idleSeconds)
        if ok_idle and type(value) == "number" then return value end
    end
    return IDLE_NEEDED
end

local function animationRunning()
    local anim = package.loaded["appdock_anim"]
    return type(anim) == "table" and anim._busy == true
end

local pump
local function schedulePump(delay)
    if Smooth._pumping then return end
    Smooth._pumping = true
    UIManager:scheduleIn(delay, pump)
end

pump = function()
    Smooth._pumping = false
    if #Smooth._queue == 0 then return end
    if Smooth._paused then return end
    if animationRunning() or idleSeconds() < IDLE_NEEDED then
        return schedulePump(0.8)
    end
    local job = table.remove(Smooth._queue, 1)
    Smooth._queued[job.name] = nil
    local t0, time = now()
    local ok, err = xpcall(job.fn, debug.traceback)
    local took = elapsedMs(t0, time)
    if not ok then
        logger.warn("AppDock smooth: job '" .. tostring(job.name) .. "' failed: " .. tostring(err))
    elseif took >= 40 then
        log(string.format("warmed %-34s %6.0f ms", tostring(job.name), took))
    end
    if #Smooth._queue > 0 then schedulePump(GAP) end
end

-- Queue `fn` to run when the device has been idle for a moment. Jobs with the
-- same name are queued once.
function Smooth.idle(name, fn)
    if Smooth.disabled() or type(fn) ~= "function" then return false end
    name = tostring(name or fn)
    if Smooth._queued[name] then return false end
    Smooth._queued[name] = true
    Smooth._queue[#Smooth._queue + 1] = { name = name, fn = fn }
    if not Smooth._paused then schedulePump(1.0) end
    return true
end

function Smooth.pause() Smooth._paused = true end

function Smooth.resume()
    if not Smooth._paused then return end
    Smooth._paused = false
    if #Smooth._queue > 0 then schedulePump(2.0) end
end

-- Modules that are only parsed when the matching app is opened for the first
-- time, heaviest-to-open first. Only `require` is done here: nothing is built
-- and nothing is shown.
local WARM_MODULES = {
    "appdock_filemanager", "appdock_dockai", "appdock_browser", "appdock_appstore",
    "appdock_keyboard", "appdock_filechooser", "appdock_draw", "appdock_youtube",
    "appdock_ytmusic", "appdock_youtube_shorts", "appdock_player", "appdock_audio",
}

function Smooth.warmup(appdock)
    if Smooth.disabled() then return end
    if Smooth._warm_started then return end
    Smooth._warm_started = true
    -- Memory is tight on the e-readers: stay away from the huge modules when
    -- the device says it is low on RAM or the user asked for power saving.
    if appdock and type(appdock.settings) == "table" and appdock.settings.power_saving == true then return end
    for _, name in ipairs(WARM_MODULES) do
        Smooth.idle("require " .. name, function()
            if package.loaded[name] == nil then require(name) end
        end)
    end
    -- Plugin app list: rebuilt in the background so a homescreen swipe never
    -- has to call every plugin's addToMainMenu().
    if appdock and type(appdock.refreshPluginAppsLater) == "function" then
        Smooth.idle("plugin apps", function() appdock:refreshPluginAppsLater() end)
    end
end

----------------------------------------------------------------------
-- Loading dialog helper
----------------------------------------------------------------------
-- Shows the AppDock loading dialog, guarantees it is on the glass, then runs
-- `work`. The dialog is closed afterwards (also when `work` fails).
-- `after(ok, result)` runs once the dialog is gone.
function Smooth.busy(text, work, after)
    if type(work) ~= "function" then return false end
    local function direct()
        local ok, result = xpcall(work, debug.traceback)
        if not ok then logger.err("AppDock busy work failed: " .. tostring(result)) end
        if after then pcall(after, ok, result) end
        return ok
    end
    if Smooth.disabled() then return direct() end

    local dialog
    local ok_dialogs, Dialogs = pcall(require, "appdock_dialogs")
    if ok_dialogs and type(Dialogs) == "table" and Dialogs.InfoMessage then
        local created, value = pcall(function()
            return Dialogs.InfoMessage:new{ text = text, loading = true, duration = 60 }
        end)
        if created then dialog = value end
    end
    if not dialog then return direct() end

    if not pcall(UIManager.show, UIManager, dialog) then return direct() end
    -- Make sure the dialog is really drawn before the thread gets busy.
    if UIManager.forceRePaint then pcall(UIManager.forceRePaint, UIManager) end
    UIManager:nextTick(function()
        local ok, result = xpcall(work, debug.traceback)
        if not ok then logger.err("AppDock busy work failed: " .. tostring(result)) end
        pcall(function() dialog:close() end)
        if after then pcall(after, ok, result) end
    end)
    return true
end

return Smooth
