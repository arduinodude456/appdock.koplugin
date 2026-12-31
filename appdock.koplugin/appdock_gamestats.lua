--[[-- Games Hub statistics: measures real play time while a game process runs.
Stored under its own settings key, so saving never starts a TBS cloud sync
(which would stall a running game). ]]
local UIManager = require("ui/uimanager")

local Stats = {}
local KEY = "appdock_gamestats"
local TICK, CAP = 15, 20 -- CAP keeps suspend / standby out of the play time
local KEEP_DAYS = 120
local data

-- "de" or "en"; set from the AppDock language before the Hub draws anything.
function Stats.tr(de, en) return Stats.lang == "de" and de or en end
local tr = Stats.tr

function Stats.data()
    if not data then
        local ok, stored = pcall(G_reader_settings.readSetting, G_reader_settings, KEY)
        data = ok and type(stored) == "table" and stored or {}
        data.days = data.days or {}       -- [date][game] = { s = seconds, n = sessions }
        data.totals = data.totals or {}   -- [game] = { s, n, longest, last }
        data.favorites = data.favorites or {}
        data.blocked = data.blocked or {} -- chat authors hidden on this reader
    end
    return data
end

function Stats.save()
    pcall(G_reader_settings.saveSetting, G_reader_settings, KEY, Stats.data())
end

local function dayKey(time) return os.date("%Y-%m-%d", time) end

-- Noon avoids skipping or repeating a day around daylight saving changes.
local function daysAgo(n, now)
    local t = os.date("*t", now or os.time())
    return dayKey(os.time{ year = t.year, month = t.month, day = t.day - n, hour = 12 })
end

function Stats.add(game, seconds, new_session, session_seconds, now)
    local d = Stats.data()
    local today = dayKey(now)
    d.days[today] = d.days[today] or {}
    local e = d.days[today][game] or { s = 0, n = 0 }
    local t = d.totals[game] or { s = 0, n = 0, longest = 0 }
    e.s, t.s = e.s + seconds, t.s + seconds
    if new_session then e.n, t.n = e.n + 1, t.n + 1 end
    t.longest = math.max(t.longest, session_seconds or 0)
    t.last = now or os.time()
    d.days[today][game], d.totals[game] = e, t
    local oldest = daysAgo(KEEP_DAYS, now)
    for key in pairs(d.days) do if key < oldest then d.days[key] = nil end end
end

-- Seconds per day for the last seven days, oldest first.
function Stats.week(now)
    local d, list = Stats.data(), {}
    for i = 6, 0, -1 do
        local sum = 0
        for _, e in pairs(d.days[daysAgo(i, now)] or {}) do sum = sum + e.s end
        local t = os.date("*t", now or os.time())
        local label = os.date("%w", os.time{ year = t.year, month = t.month, day = t.day - i, hour = 12 })
        list[#list + 1] = { seconds = sum, weekday = tonumber(label) }
    end
    return list
end

-- Days in a row with play; today may still be empty without breaking it.
function Stats.streak(now)
    local d, n = Stats.data(), 0
    local i = next(d.days[daysAgo(0, now)] or {}) and 0 or 1
    while next(d.days[daysAgo(i, now)] or {}) do n, i = n + 1, i + 1 end
    return n
end

function Stats.summary(now)
    local s = { seconds = 0, sessions = 0, longest = 0, games = 0, streak = Stats.streak(now) }
    for _, t in pairs(Stats.data().totals) do
        s.seconds, s.sessions, s.games = s.seconds + t.s, s.sessions + t.n, s.games + 1
        s.longest = math.max(s.longest, t.longest or 0)
    end
    -- 1 XP per minute and 10 per session; each level needs more than the last.
    s.xp = math.floor(s.seconds / 60) + 10 * s.sessions
    s.level = math.floor(math.sqrt(s.xp / 50)) + 1
    local floor, ceil = 50 * (s.level - 1) ^ 2, 50 * s.level ^ 2
    s.progress = (s.xp - floor) / (ceil - floor)
    s.next_xp = ceil - s.xp
    return s
end

function Stats.achievements(now)
    local s = Stats.summary(now)
    local function a(title, hint, value, goal)
        return { title = title, hint = hint, done = value >= goal, value = math.min(value, goal), goal = goal }
    end
    return {
        a(tr("Erster Start", "First start"), tr("1 Runde spielen", "Play 1 round"), s.sessions, 1),
        a(tr("Warmgespielt", "Warmed up"), tr("1 Stunde insgesamt", "1 hour in total"), math.floor(s.seconds / 60), 60),
        a("Marathon", tr("60 Min. am Stück", "60 min in one go"), math.floor(s.longest / 60), 60),
        a(tr("Entdecker", "Explorer"), tr("3 Spiele probiert", "Try 3 games"), s.games, 3),
        a(tr("Dranbleiber", "Sticking with it"), tr("3 Tage in Folge", "3 days in a row"), s.streak, 3),
        a(tr("Eiserne Serie", "Iron streak"), tr("7 Tage in Folge", "7 days in a row"), s.streak, 7),
        a(tr("Stammspieler", "Regular"), tr("50 Runden", "50 rounds"), s.sessions, 50),
        a(tr("Legende", "Legend"), tr("24 Stunden insgesamt", "24 hours in total"), math.floor(s.seconds / 3600), 24),
    }
end

function Stats.duration(seconds)
    local m = math.floor((seconds or 0) / 60)
    if m < 60 then return m .. tr(" Min.", " min") end
    return string.format(tr("%d Std. %02d Min.", "%d h %02d min"), math.floor(m / 60), m % 60)
end

-- The last week as rows for the server.
function Stats.report(now)
    local d, rows = Stats.data(), {}
    for i = 0, 6 do
        local key = daysAgo(i, now)
        for game, e in pairs(d.days[key] or {}) do
            if #rows < 100 then rows[#rows + 1] = { day = key, game = game, seconds = e.s, sessions = e.n } end
        end
    end
    return rows
end

---------------------------------------------------------------- tracking ----
-- Store games run a native process named like their id. Games without a binary
-- count while their pane is in front.
local function running(name)
    local adds = os.getenv("APPDOCK_ADDS_DIR") or "/mnt/onboard/.adds"
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(adds .. "/" .. name .. "/bin", "mode") ~= "directory" then return true end
    local p = io.popen("pidof " .. name .. " 2>/dev/null") -- name is validated by watch()
    if not p then return false end
    local out = p:read("*l")
    p:close()
    return out ~= nil and out ~= ""
end
Stats._running = running

local current

local function upload(appdock, playing)
    if Stats.data().share ~= true then return end
    local ok, Net = pcall(require, "appdock_gamesnet")
    if ok then Net.report(appdock, playing) end
end

local function stop(watch)
    if watch.tick then UIManager:unschedule(watch.tick) end
    if current == watch then current = nil end
    Stats.save()
    if watch.session then upload(watch.appdock, nil) end
end

function Stats.watch(appdock, game)
    if type(game) ~= "string" or not game:match("^[%w_-]+$") then return end
    game = game:lower()
    if current and current.game == game then return end
    if current then stop(current) end
    local watch = { appdock = appdock, game = game, ticks = 0 }
    current = watch
    watch.tick = function()
        if current ~= watch then return end
        local ok, err = pcall(function()
            local manager = appdock.dapp_manager
            local front = manager and manager.active_host and tostring(manager.active_id):lower() == game
            if not front then return stop(watch) end
            local now = os.time()
            if running(game) then
                local new = not watch.session
                if new then watch.session = 0 end
                local delta = watch.last and math.max(0, math.min(CAP, now - watch.last)) or 0
                watch.session, watch.last = watch.session + delta, now
                Stats.add(game, delta, new, watch.session, now)
                watch.ticks = watch.ticks + 1
                if watch.ticks % 4 == 0 then Stats.save() end
                if watch.ticks % 8 == 1 then upload(appdock, game) end
            elseif watch.session then
                watch.session, watch.last = nil, nil
                Stats.save()
                upload(appdock, nil)
            end
        end)
        if not ok then require("logger").warn("AppDock game stats:", err) end
        if current == watch then UIManager:scheduleIn(TICK, watch.tick) end
    end
    UIManager:scheduleIn(3, watch.tick)
end

function Stats._reset() data, current = nil, nil end

return Stats
