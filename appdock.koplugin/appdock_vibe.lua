--[[--
AppDock Vibe: "vibration" for Kobo e-readers, which have no motor.

Tricks used (all software, nothing is installed):
  * Frontlight chopping: the front light is switched between dark and bright
    about 120 times per second. The LM3630A/AW99703 backlight driver's coil and
    output capacitors then buzz audibly, and the case can be felt a little.
  * Charging LED: blinks together with every pulse (only when the device is not
    charging, so the real charging indicator is never disturbed).
  * The pattern (short - short - long) runs in a forked child process, so the
    UI never freezes. The original brightness is restored by the child and,
    as a safety net, again by the parent.

How strong the effect is depends on the model; on some it is only a faint
buzz. The light flickers while it runs - that is the mechanism.
--]]--

local UIManager = require("ui/uimanager")
local Device = require("device")
local ffiutil = require("ffi/util")
local logger = require("logger")

local Vibe = { _running = false }

-- { burst milliseconds, pause milliseconds }
local PATTERN = { { 250, 140 }, { 250, 140 }, { 650, 0 } }
local HALF_PERIOD_US = 4000   -- 4 ms dark + 4 ms bright = ~125 Hz

local function powerd() return Device and Device.powerd end

function Vibe.available()
    local p = powerd()
    return p ~= nil and p.fl ~= nil and type(p.fl.setBrightness) == "function"
end

local function total_ms()
    local total = 0
    for _, step in ipairs(PATTERN) do total = total + step[1] + step[2] end
    return total
end

local function ledAllowed()
    local ok, allowed = pcall(function()
        return Device.canToggleChargingLED and Device:canToggleChargingLED()
            and not (powerd() and powerd():isCharging())
    end)
    return ok and allowed == true
end

local function restore(original)
    local p = powerd()
    if p and p.fl then pcall(p.fl.setBrightness, p.fl, original) end
end

-- Returns true when the pattern was started, false and a reason otherwise.
function Vibe.test(on_done)
    if Vibe._running then return false, "busy" end
    if not Vibe.available() then return false, "no_frontlight" end
    local p = powerd()
    local original = tonumber(p.hw_intensity) or 0
    local high = math.max(25, math.min(60, original > 0 and original or 40))
    local use_led = ledAllowed()

    local pid = ffiutil.runInSubProcess(function()
        local fl = p.fl
        local function set(value) pcall(fl.setBrightness, fl, value) end
        for _, step in ipairs(PATTERN) do
            if use_led then pcall(Device.toggleChargingLED, Device, true) end
            local cycles = math.floor(step[1] * 1000 / (HALF_PERIOD_US * 2))
            for _ = 1, cycles do
                set(0); ffiutil.usleep(HALF_PERIOD_US)
                set(high); ffiutil.usleep(HALF_PERIOD_US)
            end
            set(original)
            if use_led then pcall(Device.toggleChargingLED, Device, false) end
            if step[2] > 0 then ffiutil.usleep(step[2] * 1000) end
        end
        set(original)
    end)
    if not pid then
        logger.warn("AppDock vibe: could not fork")
        return false, "fork"
    end
    Vibe._running = true
    local function finish()
        Vibe._running = false
        restore(original)
        if use_led then pcall(Device.toggleChargingLED, Device, false) end
        if on_done then pcall(on_done) end
    end
    -- Collect the child and restore the light once it is done (or very late).
    local deadline = os.time() + math.ceil(total_ms() / 1000) + 3
    local function poll()
        if ffiutil.isSubProcessDone(pid) or os.time() >= deadline then
            if not ffiutil.isSubProcessDone(pid) then pcall(ffiutil.terminateSubProcess, pid) end
            return finish()
        end
        UIManager:scheduleIn(0.2, poll)
    end
    UIManager:scheduleIn(0.3, poll)
    return true
end

return Vibe
