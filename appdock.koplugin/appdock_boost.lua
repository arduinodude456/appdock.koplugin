--[[--
AppDock Boost: LuaJIT and CPU clock.

1. LuaJIT is forced on (and tuned for a larger trace/machine-code budget) and
   its real state is written to appdock_perf.log, so you can see on the Kobo
   whether the JIT is actually running or whether the interpreter is doing all
   the work (that is typically 3-10x slower).
2. The CPU governor is moved away from powersave/conservative/schedutil to
   "performance" while AppDock is awake, and restored on suspend and exit.
   Kobo's koreader.sh only knows interactive/ondemand, so on newer kernels
   (e.g. the Libra Colour) the CPU can stay on a slow-ramping governor.

Switches (empty files in the KOReader data directory):
  appdock_noboost            -> do nothing at all
  appdock_boost_balanced     -> keep the governor, only raise the minimum clock
                                to ~60 % of the maximum (less battery drain)
--]]--

local Boost = { applied = false, saved = nil, mode = nil }

local function log(line)
    local ok, Prof = pcall(require, "appdock_prof")
    if ok and type(Prof) == "table" and Prof.log then pcall(Prof.log, "boost: " .. line) end
end

local function dataDir()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok and DataStorage and DataStorage.getDataDir then
        local ok_dir, dir = pcall(DataStorage.getDataDir, DataStorage)
        if ok_dir and type(dir) == "string" then return dir end
    end
    return "."
end

local function exists(path)
    local fh = io.open(path, "r")
    if fh then fh:close(); return true end
    return false
end

local function readFile(path)
    local fh = io.open(path, "r")
    if not fh then return nil end
    local value = fh:read("*l")
    fh:close()
    return value
end

local function writeFile(path, value)
    local fh = io.open(path, "w")
    if not fh then return false end
    local ok = fh:write(tostring(value))
    fh:close()
    return ok ~= nil
end

----------------------------------------------------------------------
-- LuaJIT
----------------------------------------------------------------------
function Boost.jit()
    local ok, jit = pcall(require, "jit")
    if not ok or type(jit) ~= "table" or type(jit.status) ~= "function" then
        log("LuaJIT library not available (plain Lua?)")
        return false
    end
    local before = jit.status()
    if not before and type(jit.on) == "function" then pcall(jit.on) end
    if type(jit.opt) == "table" and type(jit.opt.start) == "function" then
        -- Bigger budgets avoid "trace too long / mcode full" aborts in the large
        -- widget-building functions. reader.lua already sets loopunroll=45.
        pcall(jit.opt.start, "sizemcode=64", "maxmcode=4096", "maxtrace=4000", "maxrecord=8000", "maxsnap=1000")
    end
    local status = { jit.status() }
    local enabled = status[1] and true or false
    log(string.format("LuaJIT %s (before: %s) %s %s", enabled and "ON" or "OFF - JIT unavailable in this build, interpreter only",
        tostring(before and true or false), jit.version or "", table.concat(status, " ", 2)))
    return enabled
end

----------------------------------------------------------------------
-- CPU governor
----------------------------------------------------------------------
local function policies()
    local list = {}
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok or not lfs then return list end
    local function scan(base, pattern, suffix)
        local dir_ok, iter, state = pcall(lfs.dir, base)
        if not dir_ok then return end
        for name in iter, state do
            if name:match(pattern) then
                local path = base .. "/" .. name .. suffix
                if exists(path .. "/scaling_governor") then list[#list + 1] = path end
            end
        end
    end
    scan("/sys/devices/system/cpu/cpufreq", "^policy%d+$", "")
    if #list == 0 then scan("/sys/devices/system/cpu", "^cpu%d+$", "/cpufreq") end
    return list
end

local function has(list, name)
    for word in tostring(list or ""):gmatch("%S+") do if word == name then return true end end
    return false
end

local PREFERENCE = { "performance", "interactive", "ondemand" }

function Boost.apply()
    local dir = dataDir()
    if exists(dir .. "/appdock_noboost") then return false end
    if Boost.applied then return true end
    local mode = exists(dir .. "/appdock_boost_balanced") and "balanced" or "performance"
    local saved = {}
    for _, path in ipairs(policies()) do
        local governor = readFile(path .. "/scaling_governor")
        local available = readFile(path .. "/scaling_available_governors")
        local min_freq = readFile(path .. "/scaling_min_freq")
        local max_freq = tonumber(readFile(path .. "/cpuinfo_max_freq") or readFile(path .. "/scaling_max_freq"))
        local entry = { path = path, governor = governor, min_freq = min_freq }
        local changed = false
        if mode == "performance" then
            for _, wanted in ipairs(PREFERENCE) do
                if governor == wanted then break end
                if has(available, wanted) and writeFile(path .. "/scaling_governor", wanted) then
                    changed = true
                    log(string.format("%s governor %s -> %s", path:match("[^/]+$") or path, tostring(governor), wanted))
                    break
                end
            end
        elseif max_freq then
            local target = math.floor(max_freq * 0.6)
            if (tonumber(min_freq) or 0) < target and writeFile(path .. "/scaling_min_freq", target) then
                changed = true
                log(string.format("%s min clock %s -> %d", path:match("[^/]+$") or path, tostring(min_freq), target))
            end
        end
        if changed then saved[#saved + 1] = entry end
    end
    Boost.saved, Boost.mode, Boost.applied = saved, mode, true
    if #saved == 0 then log("CPU governor already fine or not writable") end
    return true
end

function Boost.restore()
    if not Boost.applied then return end
    for _, entry in ipairs(Boost.saved or {}) do
        if Boost.mode == "performance" and entry.governor then
            writeFile(entry.path .. "/scaling_governor", entry.governor)
        elseif entry.min_freq then
            writeFile(entry.path .. "/scaling_min_freq", entry.min_freq)
        end
    end
    Boost.saved, Boost.applied = nil, false
end

----------------------------------------------------------------------
-- Garbage collector
-- A collection step in the middle of a swipe shows up as a stutter on the
-- Kobo's slow CPU. The collector is made less eager while the user is busy and
-- a full collection runs once the device has been idle for a few seconds.
----------------------------------------------------------------------
function Boost.gc()
    if Boost.gc_installed then return end
    local ok_time, time = pcall(require, "ui/time")
    local ok_ui, UIManager = pcall(require, "ui/uimanager")
    if not ok_time or not ok_ui or type(UIManager.sendEvent) ~= "function" then return end
    Boost.gc_installed = true
    collectgarbage("setpause", 250)
    local IDLE_SECONDS = 3
    local last_input = time.now()
    Boost.idleSeconds = function() return time.to_s(time.since(last_input)) end
    local scheduled = false
    local function tick()
        scheduled = false
        local idle_for = time.to_s(time.since(last_input))
        if idle_for >= IDLE_SECONDS then
            collectgarbage("collect")
        else
            scheduled = true
            UIManager:scheduleIn(IDLE_SECONDS - idle_for + 0.1, tick)
        end
    end
    local original = UIManager.sendEvent
    UIManager.sendEvent = function(self, event)
        last_input = time.now()
        if not scheduled then
            scheduled = true
            UIManager:scheduleIn(IDLE_SECONDS, tick)
        end
        return original(self, event)
    end
    log("GC: pause 250, full collection after " .. IDLE_SECONDS .. " s idle")
end

function Boost.install()
    if Boost.installed then return end
    Boost.installed = true
    pcall(Boost.jit)
    if not exists(dataDir() .. "/appdock_noboost") then pcall(Boost.gc) end
    pcall(Boost.apply)
end

return Boost
