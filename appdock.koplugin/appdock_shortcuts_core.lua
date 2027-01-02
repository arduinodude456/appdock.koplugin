--[[--
AppDock Shortcuts engine: storage, action catalog, runner and automations.

A shortcut is a list of blocks ("steps"). Flow blocks (If / Repeat) are flat
markers, exactly like on iOS:  if … else … endif,  repeat … endrepeat.
Automations are triggers attached to a shortcut.
--]]--

local UIManager = require("ui/uimanager")

local Core = { appdock = nil, data = nil, running = {} }

local function lang()
    local l = G_reader_settings and G_reader_settings:readSetting("language")
    local own = Core.appdock and Core.appdock.settings and Core.appdock.settings.language
    return (own == "de" or (type(l) == "string" and l:sub(1, 2) == "de")) and "de" or "en"
end
local function tr(de, en) return lang() == "de" and de or en end
Core.tr = tr

local function trim(v) return (tostring(v or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function dialogs() return require("appdock_dialogs") end

local function toast(text, seconds)
    UIManager:show(dialogs().InfoMessage:new{ text = tostring(text), timeout = seconds or 3, loading = false })
end

-- ---------------------------------------------------------------------------
-- Storage
-- ---------------------------------------------------------------------------
local DEFAULT_INK = { "shot", "scribble", "part" }

function Core.load()
    if Core.data then return Core.data end
    local ok, file = pcall(function()
        local path = require("datastorage"):getSettingsDir() .. "/appdock_shortcuts.lua"
        return require("luasettings"):open(path)
    end)
    Core.file = ok and file or nil
    local d = Core.file and Core.file:readSetting("data") or nil
    d = type(d) == "table" and d or {}
    d.shortcuts = type(d.shortcuts) == "table" and d.shortcuts or {}
    d.next_id = tonumber(d.next_id) or 1
    d.ink = type(d.ink) == "table" and d.ink or { unpack(DEFAULT_INK) }
    Core.data = d
    return d
end

function Core.save()
    if Core.file then
        Core.file:saveSetting("data", Core.load())
        Core.file:flush()
    end
end

function Core.find(id)
    for index, s in ipairs(Core.load().shortcuts) do
        if s.id == id then return s, index end
    end
end

function Core.create(name, steps, color)
    local d = Core.load()
    local s = { id = d.next_id, name = trim(name) ~= "" and trim(name):sub(1, 40) or tr("Neuer Kurzbefehl", "New shortcut"),
        color = color or ((d.next_id - 1) % 6 + 1), steps = steps or {}, triggers = {} }
    d.next_id = d.next_id + 1
    d.shortcuts[#d.shortcuts + 1] = s
    Core.save()
    return s
end

function Core.remove(id)
    local _, index = Core.find(id)
    if not index then return false end
    local d = Core.load()
    table.remove(d.shortcuts, index)
    for i = #d.ink, 1, -1 do if d.ink[i] == id then table.remove(d.ink, i) end end
    Core.save()
    return true
end

-- ---------------------------------------------------------------------------
-- Helpers for actions
-- ---------------------------------------------------------------------------
local function manager() return Core.appdock and Core.appdock:getDAppManager() end

local function catalog()
    local list = {}
    if not Core.appdock then return list end
    for id, app in pairs(Core.appdock:getAppCatalog()) do
        if app.kind ~= "shortcut" then list[#list + 1] = { value = id, label = tostring(app.title or id) } end
    end
    table.sort(list, function(a, b) return a.label:lower() < b.label:lower() end)
    return list
end
Core.catalog = catalog

local function findApp(id)
    local app = Core.appdock:getAppCatalog()[id]
    if not app then return nil, tr("App nicht gefunden: ", "App not found: ") .. tostring(id) end
    return app
end

local function openApp(id)
    local app, err = findApp(id)
    if not app then return false, err end
    Core.appdock:launchApp(app)
    return true
end

local function dappId(id) return tostring(id or ""):match("^dapp:(.+)$") end

local function closeApp(id)
    local m = manager()
    if not m then return false end
    local target = id and dappId(id) or m.active_id
    if target then m:closeDApp(target) end
    return true
end

local function broadcast(name, ...)
    local Event = require("ui/event")
    UIManager:broadcastEvent(Event:new(name, ...))
end

local function network() return require("ui/network/manager") end
local function online()
    local ok, v = pcall(function() return network():isOnline() end)
    return ok and v == true
end

local function powerd() return require("device"):getPowerDevice() end

local function battery()
    local ok, v = pcall(function() return powerd():getCapacity() end)
    return ok and tonumber(v) or 0
end

local function charging()
    local ok, v = pcall(function() return powerd():isCharging() end)
    return ok and v == true
end

local function askInput(title, default, on_ok, on_cancel)
    local dialog, answered
    local function finish(value)
        if answered then return end
        answered = true
        UIManager:close(dialog)
        if value ~= nil then on_ok(value) elseif on_cancel then on_cancel() end
    end
    dialog = dialogs().InputDialog:new{
        title = title, input = default or "",
        dismiss_callback = function() finish(nil) end,
        buttons = { {
            { text = tr("Abbrechen", "Cancel"), callback = function() finish(nil) end },
            { text = "OK", is_enter_default = true, callback = function() finish(dialog:getInputText() or "") end },
        } },
    }
    pcall(function() require("appdock_keyboard").attach(dialog) end)
    UIManager:show(dialog)
    if dialog.onShowKeyboard then dialog:onShowKeyboard() end
end
Core.askInput = askInput

-- options: { { label = , value = }, … }
local function choose(title, options, on_pick, on_cancel)
    local dialog, answered
    local buttons = {}
    for _, opt in ipairs(options) do
        buttons[#buttons + 1] = { { text = opt.label, callback = function()
            if answered then return end
            answered = true
            UIManager:close(dialog)
            UIManager:nextTick(function() on_pick(opt.value, opt.label) end)
        end } }
    end
    dialog = dialogs().ButtonDialog:new{ title = title, buttons = buttons, rows_per_page = { 5, 6, 7 },
        dismiss_callback = function()
            if answered then return end
            answered = true
            if on_cancel then on_cancel() end
        end }
    UIManager:show(dialog)
end
Core.choose = choose

local function confirm(text, on_yes, on_no)
    local answered
    local function finish(yes)
        if answered then return end
        answered = true
        local fn = on_no
        if yes then fn = on_yes end
        if fn then UIManager:nextTick(fn) end
    end
    UIManager:show(dialogs().ConfirmBox:new{ text = text, ok_text = tr("Ja", "Yes"), cancel_text = tr("Nein", "No"),
        ok_callback = function() finish(true) end,
        cancel_callback = function() finish(false) end,
        dismiss_callback = function() finish(false) end })
end

-- Shuts the device down etc. Asks first when an automation (not a tap) did it,
-- so a "on wake → restart" automation can never lock the reader in a loop.
local function guarded(env, text, fn)
    if not env.trigger then fn(); return true end
    confirm(text, function() fn(); env.done(true) end, function() env.done(true) end)
    return "wait"
end

local function asyncRequest(env, fn)
    local Async = require("appdock_async")
    Async.spawn(function()
        local ok, result, err = pcall(fn, Async)
        if not ok then env.done(false, tostring(result)) else env.done(result ~= false, err) end
    end)
    return "wait"
end

-- DChat keeps its identity in G_reader_settings; the shortcut sends with it.
local DCHAT_ENDPOINT = "https://appdock-bd7bcrzm.manus.space"
local DCHAT_DM_ENDPOINT = "https://qndwbriqomqqaqhkasbh.supabase.co/functions/v1/quick-endpoint"
local DCHAT_KEY = "sb_publishable_UAIcZameyUZHtEB-NY1ffQ_TfF67BjS"

local function dchatStore()
    local s = G_reader_settings:readSetting("appdock_dchat_v1", {})
    return type(s) == "table" and s or {}
end

function Core.recipients()
    local list = {}
    for _, r in ipairs(dchatStore().recipients or {}) do
        if r.deviceId and r.displayName then list[#list + 1] = { value = r.deviceId, label = r.displayName } end
    end
    return list
end

local function dchatSend(env, recipient, text)
    local s = dchatStore()
    if not s.device_id or s.device_id == "" or not s.device_secret or s.device_secret == "" then
        return false, tr("Richte zuerst in DChat eine Identität ein.", "Create an identity in DChat first.")
    end
    text = trim(text)
    if text == "" or #text > 500 then return false, tr("Text fehlt oder ist zu lang.", "Text is empty or too long.") end
    if not online() then return false, tr("Keine Internetverbindung.", "No internet connection.") end
    local public = not recipient
    local base = public and (s.endpoint or DCHAT_ENDPOINT) or (s.dm_endpoint or DCHAT_DM_ENDPOINT)
    if not base:match("^https://") then return false, "DChat: HTTPS only" end
    return asyncRequest(env, function(Async)
        local body = require("json").encode(public and { text = text } or { recipientDeviceId = recipient, text = text })
        local headers = { ["content-type"] = "application/json", ["content-length"] = tostring(#body),
            accept = "application/json", ["x-dchat-device-id"] = s.device_id, ["x-dchat-device-secret"] = s.device_secret }
        if base == DCHAT_DM_ENDPOINT then headers.apikey = DCHAT_KEY end
        local code = Async.http{ url = base:gsub("/+$", "") .. "/api/dchat/v1" .. (public and "/messages" or "/dms"),
            body = body, headers = headers, connect_timeout = 10, max_time = 25, max_bytes = 512 * 1024 }
        if type(code) == "number" and code >= 200 and code < 300 then return true end
        return false, tr("DChat-Senden fehlgeschlagen ", "DChat send failed ") .. tostring(code)
    end)
end

local function storeContext()
    local m = manager()
    return { manager = m, appdock = Core.appdock, requestRebuild = function() end }, m
end

-- Loads the AppStore catalog (blocking, shows the Store's own loading box).
local function storeEntries()
    local context, m = storeContext()
    if not online() then return nil, tr("Keine Internetverbindung.", "No internet connection.") end
    local instance = {}
    m.app_store:refresh(instance, context)
    local state = m.app_store:_ensureState(instance)
    if not state.entries then return nil, state.error or tr("Katalog nicht geladen.", "Catalog not loaded.") end
    return state.entries, nil, instance, context, m
end

-- Install or update; DGuard still asks the reader exactly like in the AppStore.
local function storeInstall(path)
    local entries, err, instance, context, m = storeEntries()
    if not entries then return false, err end
    if not m:_authorizeLaunch("app_store", function() end) then
        return false, tr("Für den AppStore ist ein TBS-Konto nötig.", "The AppStore needs a TBS account.")
    end
    local todo = {}
    for _, entry in ipairs(entries) do
        local state = m.app_store:_entryState(context, entry)
        if path == nil and state == "update" then todo[#todo + 1] = { entry, true }
        elseif path == entry.path and state ~= "installed" then todo[#todo + 1] = { entry, state == "update" } end
    end
    if #todo == 0 then toast(tr("Alles ist aktuell.", "Everything is up to date.")) end
    for _, item in ipairs(todo) do m.app_store:install(instance, context, item[1], item[2]) end
    return true
end
Core.storeEntries = storeEntries

local function installedDApps()
    local list = {}
    local store = Core.appdock and Core.appdock.settings.store
    local m = manager()
    for id, record in pairs(store and store.installed or {}) do
        if record.kind == "dapp" and m and m.definitions[id] then
            list[#list + 1] = { value = id, label = m.definitions[id].title }
        end
    end
    table.sort(list, function(a, b) return a.label < b.label end)
    return list
end
Core.installedDApps = installedDApps

-- A short sine tone as WAV, so "beep" works without any sound file.
local function toneFile(hz, ms)
    local rate, n = 22050, math.floor(22050 * ms / 1000)
    local function le(v, bytes)
        local s = ""
        for _ = 1, bytes do s = s .. string.char(v % 256); v = math.floor(v / 256) end
        return s
    end
    local samples = {}
    for i = 0, n - 1 do
        local v = math.floor(9000 * math.sin(2 * math.pi * hz * i / rate))
        samples[#samples + 1] = le(v % 65536, 2)
    end
    local data = table.concat(samples)
    local path = require("datastorage"):getDataDir() .. "/appdock_tone.wav"
    local f = io.open(path, "wb")
    if not f then return nil end
    f:write("RIFF", le(36 + #data, 4), "WAVEfmt ", le(16, 4), le(1, 2), le(1, 2), le(rate, 4), le(rate * 2, 4),
        le(2, 2), le(16, 2), "data", le(#data, 4), data)
    f:close()
    return path
end
Core.toneFile = toneFile

local function playFile(path)
    local Audio = require("appdock_audio")
    local player = Audio.new(path)
    if not player:isAvailable() then return false, player:getError() end
    Core.player = player
    local ok, err = player:startFrom(0)
    return ok and true or false, err
end

-- ---------------------------------------------------------------------------
-- Action catalog
-- ---------------------------------------------------------------------------
Core.categories = {
    { id = "flow", de = "Ablauf", en = "Flow", color = 1 },
    { id = "apps", de = "Apps", en = "Apps", color = 2 },
    { id = "store", de = "AppStore", en = "AppStore", color = 3 },
    { id = "chat", de = "Nachrichten", en = "Messages", color = 4 },
    { id = "sound", de = "Ton & Medien", en = "Sound & media", color = 5 },
    { id = "device", de = "Gerät", en = "Device", color = 6 },
    { id = "settings", de = "AppDock", en = "AppDock", color = 2 },
    { id = "clock", de = "Uhr", en = "Clock", color = 3 },
    { id = "data", de = "Daten", en = "Data", color = 4 },
    { id = "advanced", de = "Profi", en = "Advanced", color = 5 },
}

Core.actions = {}
Core.action_order = {}

local function P(key, de, en, kind, default, options)
    return { key = key, de = de, en = en, kind = kind or "text", default = default, options = options }
end

local function add(cat, id, de, en, params, run)
    Core.actions[id] = { id = id, cat = cat, de = de, en = en, params = params or {}, run = run }
    Core.action_order[#Core.action_order + 1] = id
end

local ON_OFF = { { "on", "Ein", "On" }, { "off", "Aus", "Off" }, { "toggle", "Umschalten", "Toggle" } }
local function wanted(value, current)
    if value == "on" then return true elseif value == "off" then return false end
    return not current
end

-- Flow (if / else / endif / repeat / endrepeat are handled by the runner).
local OPS = { { "=", "=", "=" }, { "!=", "≠", "≠" }, { ">", ">", ">" }, { "<", "<", "<" }, { ">=", "≥", "≥" },
    { "<=", "≤", "≤" }, { "contains", "enthält", "contains" }, { "empty", "ist leer", "is empty" } }
add("flow", "if", "Wenn", "If", { P("left", "Wert", "Value", "text", "{result}"), P("op", "Vergleich", "Comparison", "choice", "=", OPS), P("right", "mit", "to") })
add("flow", "else", "Sonst", "Otherwise")
add("flow", "endif", "Ende Wenn", "End If")
add("flow", "repeat", "Wiederholen", "Repeat", { P("times", "Anzahl", "Times", "number", 2) })
add("flow", "endrepeat", "Ende Wiederholen", "End Repeat")
add("flow", "wait", "Warten", "Wait", { P("seconds", "Sekunden", "Seconds", "number", 2) }, function(env, p)
    if env.sync then return true end
    UIManager:scheduleIn(math.max(0, math.min(3600, tonumber(p.seconds) or 0)), function() env.done(true) end)
    return "wait"
end)
add("flow", "stop", "Abbrechen", "Stop shortcut", {}, function(env) env.stop = true; return true end)
add("flow", "run", "Kurzbefehl ausführen", "Run shortcut", { P("id", "Kurzbefehl", "Shortcut", "shortcut") }, function(env, p)
    local ok = Core.run(tonumber(p.id), { parent = env, done = function(success, err) env.done(success, err) end })
    if not ok then return false, tr("Kurzbefehl konnte nicht starten.", "The shortcut could not start.") end
    return "wait"
end)

-- Apps
add("apps", "open", "App öffnen", "Open app", { P("app", "App", "App", "app") }, function(_, p) return openApp(p.app) end)
add("apps", "close", "App schließen", "Close app", { P("app", "App (leer = aktuelle)", "App (empty = current)", "app") },
    function(_, p) return closeApp(p.app ~= "" and p.app or nil) end)
add("apps", "relaunch", "App neu starten", "Relaunch app", { P("app", "App", "App", "app") }, function(env, p)
    closeApp(p.app)
    UIManager:nextTick(function() env.done(openApp(p.app)) end)
    return "wait"
end)
add("apps", "home", "Zum Homescreen", "Show homescreen", {}, function()
    local m = manager()
    if m and m.active_host then m:showHomeFromHost(m.active_host) else Core.appdock:showHome(true) end
    return true
end)
add("apps", "recents", "Offene Apps zeigen", "Show open apps", {}, function() Core.appdock:showOpenApps(); return true end)
add("apps", "split", "Zwei Apps nebeneinander", "Split screen", { P("app", "Oben", "Top", "app"), P("app2", "Unten", "Bottom", "app") }, function(env, p)
    local a, b, m = dappId(p.app), dappId(p.app2), manager()
    if not a or not b then return false, tr("Nur DApps gehen nebeneinander.", "Only DApps can be split.") end
    openApp(p.app2)
    UIManager:nextTick(function()
        openApp(p.app)
        UIManager:nextTick(function() env.done(m:startSplit(a, b) ~= false) end)
    end)
    return "wait"
end)
add("apps", "web", "Webseite öffnen", "Open web page", { P("url", "Adresse", "URL", "text", "https://") }, function(_, p)
    return manager():openWebURL(p.url) ~= false
end)
add("apps", "search", "Im Web suchen", "Search the web", { P("query", "Suche", "Query") }, function(_, p)
    return manager():openWebSearch(p.query) ~= false
end)
add("apps", "book", "Buch öffnen", "Open book", { P("path", "Dateipfad", "File path", "text", "/mnt/onboard/") }, function(_, p)
    if require("libs/libkoreader-lfs").attributes(p.path, "mode") ~= "file" then
        return false, tr("Datei nicht gefunden.", "File not found.")
    end
    local m = manager()
    if m and m.active_host then UIManager:close(m.active_host) end
    require("apps/reader/readerui"):showReader(p.path)
    return true
end)
add("apps", "games", "Games Hub öffnen", "Open Games Hub", {}, function()
    require("appdock_gameshub").open(Core.appdock); return true
end)
add("apps", "inkdash", "Ink Dash spielen", "Play Ink Dash", {}, function()
    require("appdock_inkdash").open(Core.appdock); return true
end)

-- Store
add("store", "install", "App installieren/aktualisieren", "Install or update app",
    { P("path", "Store-Datei", "Store file", "entry") }, function(_, p) return storeInstall(p.path) end)
add("store", "update_all", "Alle Apps aktualisieren", "Update all apps", {}, function() return storeInstall(nil) end)
add("store", "uninstall", "App deinstallieren", "Uninstall app", { P("id", "App", "App", "installed") }, function(env, p)
    local m = manager()
    confirm(tr("Wirklich deinstallieren: ", "Really uninstall: ") .. p.id .. "?", function()
        env.done(m:uninstallStoreDApp(p.id))
    end, function() env.done(true) end)
    return "wait"
end)
add("store", "update_appdock", "AppDock aktualisieren (DockUpdate)", "Update AppDock (DockUpdate)", {}, function()
    return openApp("dapp:dock_update")
end)

-- Messages
add("chat", "notify", "Benachrichtigung", "Notification", { P("title", "Titel", "Title", "text", "Shortcuts"), P("text", "Text", "Text") }, function(_, p)
    return Core.appdock:notify({ title = p.title, message = p.text, source = "Shortcuts", app_id = "dapp:shortcuts" })
end)
add("chat", "show", "Meldung anzeigen", "Show message", { P("text", "Text", "Text") }, function(env, p)
    toast(p.text, 4)
    if env.sync then return true end
    UIManager:scheduleIn(1, function() env.done(true) end)
    return "wait"
end)
add("chat", "ask", "Nach Eingabe fragen", "Ask for input", { P("question", "Frage", "Question"), P("var", "Speichern in", "Save to", "text", "result") }, function(env, p)
    if env.sync then return true end
    askInput(p.question, "", function(v) env.vars[p.var] = v; env.vars.result = v; env.done(true) end,
        function() env.stop = true; env.done(true) end)
    return "wait"
end)
add("chat", "yesno", "Ja/Nein fragen", "Ask yes or no", { P("question", "Frage", "Question") }, function(env, p)
    if env.sync then return true end
    confirm(p.question, function() env.vars.result = "yes"; env.done(true) end,
        function() env.vars.result = "no"; env.done(true) end)
    return "wait"
end)
add("chat", "menu", "Auswahlmenü", "Choose from menu", { P("title", "Titel", "Title"), P("options", "Optionen (mit Komma)", "Options (comma separated)") }, function(env, p)
    if env.sync then return true end
    local options = {}
    for item in tostring(p.options):gmatch("[^,]+") do options[#options + 1] = { label = trim(item), value = trim(item) } end
    if #options == 0 then return false, tr("Keine Optionen.", "No options.") end
    choose(p.title, options, function(v) env.vars.result = v; env.done(true) end,
        function() env.stop = true; env.done(true) end)
    return "wait"
end)
add("chat", "dchat_dm", "DChat: Nachricht an Person", "DChat: message a person",
    { P("to", "Empfänger", "Recipient", "recipient"), P("text", "Text", "Text") }, function(env, p)
        if p.to == "" then return false, tr("Kein Empfänger gewählt.", "No recipient selected.") end
        return dchatSend(env, p.to, p.text)
    end)
add("chat", "dchat_public", "DChat: öffentlich senden", "DChat: post publicly", { P("text", "Text", "Text", "text", "I'm online") },
    function(env, p) return dchatSend(env, nil, p.text) end)
add("chat", "gamechat", "In Spiel-Chat senden", "Send to game chat",
    { P("channel", "Kanal (all oder Spiel)", "Channel (all or game)", "text", "all"), P("text", "Text", "Text", "text", "GG!") }, function(env, p)
        require("appdock_gamesnet").call(Core.appdock, "send", { channel = trim(p.channel):lower(), text = p.text },
            function(result, err) env.done(result ~= nil, err) end)
        return "wait"
    end)

-- Sound & media
add("sound", "beep", "Piepton", "Beep", { P("hz", "Tonhöhe (Hz)", "Pitch (Hz)", "number", 880), P("ms", "Länge (ms)", "Length (ms)", "number", 300) }, function(_, p)
    local path = toneFile(math.max(100, math.min(5000, tonumber(p.hz) or 880)), math.max(50, math.min(3000, tonumber(p.ms) or 300)))
    if not path then return false end
    return playFile(path)
end)
add("sound", "play", "Sounddatei abspielen", "Play sound file", { P("path", "Pfad (.wav)", "Path (.wav)", "text", "/mnt/onboard/") },
    function(_, p) return playFile(p.path) end)
add("sound", "stopsound", "Ton stoppen", "Stop sound", {}, function()
    if Core.player then Core.player:stop(); Core.player = nil end
    return true
end)
add("sound", "volume", "Lautstärke", "Set volume", { P("percent", "Prozent", "Percent", "number", 50) }, function(_, p)
    require("appdock_volume").set(math.max(0, math.min(100, tonumber(p.percent) or 50)), true); return true
end)
add("sound", "media", "Musik steuern", "Control playback", { P("cmd", "Befehl", "Command", "choice", "toggle", {
    { "toggle", "Play/Pause", "Play/pause" }, { "next", "Weiter", "Next" }, { "prev", "Zurück", "Previous" }, { "stop", "Stopp", "Stop" } }) }, function(_, p)
    local Media = require("appdock_media")
    if Media.invoke(p.cmd) then return true end
    if p.cmd == "toggle" and (Media.invoke("play_pause") or Media.invoke("play") or Media.invoke("pause")) then return true end
    if p.cmd == "prev" and Media.invoke("previous") then return true end
    return false, tr("Gerade läuft nichts.", "Nothing is playing.")
end)
add("sound", "vibrate", "Blink-Vibration", "Vibration pattern", {}, function()
    return require("appdock_vibe").test() ~= false
end)

-- Device
add("device", "wifi", "WLAN", "Wi-Fi", { P("state", "Zustand", "State", "choice", "on", ON_OFF) }, function(_, p)
    local net = network()
    if wanted(p.state, net:isWifiOn()) then net:turnOnWifi() else net:turnOffWifi() end
    return true
end)
add("device", "wait_online", "Auf Internet warten", "Wait until online", { P("seconds", "Höchstens Sekunden", "At most seconds", "number", 30) }, function(env, p)
    if env.sync or online() then return true end
    local left = math.max(2, math.min(300, tonumber(p.seconds) or 30))
    local function poll()
        if online() then return env.done(true) end
        left = left - 2
        if left <= 0 then return env.done(false, tr("Kein Internet.", "Still offline.")) end
        UIManager:scheduleIn(2, poll)
    end
    UIManager:scheduleIn(2, poll)
    return "wait"
end)
add("device", "brightness", "Helligkeit setzen", "Set brightness", { P("value", "Stufe (0 = aus)", "Level (0 = off)", "number", 20) }, function(_, p)
    local pd = powerd()
    local v = math.max(pd.fl_min or 0, math.min(pd.fl_max or 100, tonumber(p.value) or 0))
    if v <= (pd.fl_min or 0) then
        if pd:frontlightIntensity() > (pd.fl_min or 0) then pd:toggleFrontlight() end
    else pd:setIntensity(v) end
    return true
end)
add("device", "warmth", "Warmlicht setzen", "Set warmth", { P("value", "Prozent", "Percent", "number", 50) }, function(_, p)
    local pd = powerd()
    if not pd.setWarmth then return false, tr("Kein Warmlicht.", "No warm light.") end
    pd:setWarmth(math.max(0, math.min(100, tonumber(p.value) or 0)))
    return true
end)
add("device", "night", "Nachtmodus (AppDock)", "Night mode (AppDock)", { P("state", "Zustand", "State", "choice", "toggle", ON_OFF) }, function(_, p)
    local theme = Core.appdock.settings.theme or {}
    Core.appdock:setNightMode(wanted(p.state, theme.night_mode == true))
    return true
end)
add("device", "rotate", "Bildschirm drehen", "Rotate screen", {}, function() return require("appdock_rotation").cycle() end)
add("device", "autorotate", "Auto-Drehen", "Auto rotate", { P("state", "Zustand", "State", "choice", "toggle", ON_OFF) }, function(_, p)
    Core.appdock:setAutoRotate(wanted(p.state, Core.appdock:isAutoRotateEnabled())); return true
end)
add("device", "refresh", "Bildschirm auffrischen", "Full refresh", {}, function() UIManager:setDirty("all", "full"); return true end)
add("device", "screenshot", "Screenshot speichern", "Save screenshot", {}, function()
    local Screen = require("device").screen
    local dir = require("datastorage"):getDataDir() .. "/screenshots"
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(dir, "mode") ~= "directory" then lfs.mkdir(dir) end
    UIManager:forceRePaint()
    Screen:shot(dir .. os.date("/AppDock_%Y%m%d_%H%M%S.png"))
    return true
end)
add("device", "standby", "Standby-Uhr", "Standby clock", {}, function() return Core.appdock:showStandby() end)
add("device", "screensaver", "Bildschirmschoner", "Screensaver", {}, function()
    return require("appdock_device_controls").showScreensaver()
end)
add("device", "sleep", "Schlafen legen", "Sleep", {}, function(env)
    return guarded(env, tr("Reader jetzt schlafen legen?", "Put the reader to sleep now?"), function()
        UIManager:scheduleIn(1, function() UIManager:suspend() end)
    end)
end)
add("device", "poweroff", "Ausschalten", "Power off", {}, function(env)
    return guarded(env, tr("Reader ausschalten?", "Power off the reader?"), function()
        if UIManager.poweroff_action then UIManager.poweroff_action() else broadcast("PowerOff") end
    end)
end)
add("device", "reboot", "Gerät neu starten", "Restart device", {}, function(env)
    return guarded(env, tr("Gerät neu starten?", "Restart the device?"), function()
        if UIManager.reboot_action then UIManager.reboot_action() else broadcast("Reboot") end
    end)
end)
add("device", "restart", "KOReader neu starten", "Restart KOReader", {}, function(env)
    return guarded(env, tr("KOReader neu starten?", "Restart KOReader?"), function() UIManager:restartKOReader() end)
end)
add("device", "exit", "AppDock beenden", "Exit AppDock", {}, function() Core.appdock:exitToKOReader(); return true end)

-- AppDock settings
local function toggleAction(id, de, en, get, set)
    add("settings", id, de, en, { P("state", "Zustand", "State", "choice", "toggle", ON_OFF) }, function(_, p)
        set(Core.appdock, wanted(p.state, get(Core.appdock) == true))
        return true
    end)
end
toggleAction("keyboard", "AppDock-Tastatur", "AppDock keyboard", function(a) return a:getKeyboardEnabled() end, function(a, v) a:setKeyboardEnabled(v) end)
toggleAction("saver", "Energiesparen", "Power saving", function(a) return a.settings.power_saving end, function(a, v) a:setPowerSaving(v) end)
toggleAction("sleepscreen", "AppDock-Sleepscreen", "AppDock sleep screen", function(a) return a.settings.sleepscreen_enabled end, function(a, v) a:setSleepScreenEnabled(v) end)
toggleAction("autostart", "AppDock beim Start", "Open AppDock on start", function(a) return a.settings.launch_on_start end, function(a, v) a:setLaunchOnStart(v) end)
toggleAction("workspace", "Arbeitsbereich merken", "Restore workspace",
    function(a) return a.settings.workspace and a.settings.workspace.restore_enabled end, function(a, v) a:setWorkspaceRestoreEnabled(v) end)
add("settings", "theme", "Farbschema wählen", "Set color theme", { P("theme", "Schema", "Theme", "theme") }, function(_, p)
    return Core.appdock:setTheme(p.theme)
end)
add("settings", "wallpaper", "Hintergrundbild", "Set wallpaper", { P("path", "Bildpfad (leer = aus)", "Image path (empty = off)") }, function(_, p)
    Core.appdock:setWallpaper(p.path, p.path ~= ""); return true
end)
add("settings", "refresh_interval", "Auffrisch-Intervall", "Refresh interval", { P("seconds", "Sekunden", "Seconds", "number", 900) }, function(_, p)
    Core.appdock:setRefreshInterval(tonumber(p.seconds)); return true
end)
add("settings", "standby_mode", "Standby beim Laden", "Standby while charging", { P("mode", "Modus", "Mode", "choice", "ask",
    { { "ask", "Fragen", "Ask" }, { "auto", "Automatisch", "Automatic" }, { "off", "Aus", "Off" } }) }, function(_, p)
    return Core.appdock:setStandbyMode(p.mode)
end)
add("settings", "navigation", "Navigation", "Navigation mode", { P("mode", "Modus", "Mode", "choice", "gestures",
    { { "gestures", "Gesten", "Gestures" }, { "buttons", "Tasten", "Buttons" } }) }, function(_, p)
    Core.appdock:setNavigationMode(p.mode); return true
end)
add("settings", "read_notifications", "Alle Benachrichtigungen gelesen", "Mark notifications read", {}, function()
    Core.appdock:markAllNotificationsRead(); return true
end)
add("settings", "clear_notifications", "Benachrichtigungen löschen", "Clear notifications", {}, function()
    Core.appdock:clearNotifications(); return true
end)

-- Clock
add("clock", "alarm", "Wecker stellen", "Add alarm", { P("hour", "Stunde", "Hour", "number", 7), P("min", "Minute", "Minute", "number", 0) }, function(_, p)
    require("appdock_clock").addAlarm(math.max(0, math.min(23, math.floor(tonumber(p.hour) or 7))),
        math.max(0, math.min(59, math.floor(tonumber(p.min) or 0))))
    return true
end)
add("clock", "timer", "Timer starten", "Start timer", { P("minutes", "Minuten", "Minutes", "number", 5) }, function(_, p)
    local Clock = require("appdock_clock")
    Clock.resetTimer()
    Clock.setTimerDuration((tonumber(p.minutes) or 5) * 60)
    Clock.startTimer()
    return true
end)
add("clock", "timer_pause", "Timer anhalten", "Pause timer", {}, function() require("appdock_clock").pauseTimer(); return true end)
add("clock", "timer_reset", "Timer zurücksetzen", "Reset timer", {}, function() require("appdock_clock").resetTimer(); return true end)

-- Data
add("data", "set", "Variable setzen", "Set variable", { P("var", "Name", "Name", "text", "x"), P("value", "Wert", "Value") }, function(env, p)
    env.vars[p.var] = p.value; env.vars.result = p.value; return true
end)
add("data", "math", "Rechnen", "Calculate", { P("a", "Zahl A", "Number A", "text", "{result}"),
    P("op", "Rechnung", "Operation", "choice", "+", { { "+", "+", "+" }, { "-", "−", "−" }, { "*", "×", "×" }, { "/", "÷", "÷" }, { "random", "Zufall A–B", "Random A–B" } }),
    P("b", "Zahl B", "Number B", "text", "1"), P("var", "Speichern in", "Save to", "text", "result") }, function(env, p)
    local a, b = tonumber(p.a), tonumber(p.b)
    if not a or not b then return false, tr("Das sind keine Zahlen.", "Those are not numbers.") end
    local v
    if p.op == "+" then v = a + b elseif p.op == "-" then v = a - b elseif p.op == "*" then v = a * b
    elseif p.op == "/" then if b == 0 then return false, "÷ 0" end v = a / b
    else v = math.random(math.floor(math.min(a, b)), math.floor(math.max(a, b))) end
    if v == math.floor(v) then v = string.format("%d", v) else v = tostring(v) end
    env.vars[p.var] = v; env.vars.result = v
    return true
end)
add("data", "http", "Webabruf (GET/POST)", "Web request (GET/POST)", { P("url", "Adresse", "URL", "text", "https://"), P("body", "Daten (leer = GET)", "Body (empty = GET)") }, function(env, p)
    if not p.url:match("^https?://") then return false, "URL?" end
    if not online() then return false, tr("Keine Internetverbindung.", "No internet connection.") end
    local Async = require("appdock_async")
    Async.spawn(function()
        local headers = p.body ~= "" and { ["content-type"] = "application/json", ["content-length"] = tostring(#p.body) } or nil
        local code, body = Async.http{ url = p.url, body = p.body ~= "" and p.body or nil, headers = headers,
            connect_timeout = 10, max_time = 30, max_bytes = 64 * 1024 }
        env.vars.result = type(code) == "number" and body or ""
        env.done(type(code) == "number" and code < 400, "HTTP " .. tostring(code))
    end)
    return "wait"
end)
add("data", "write", "In Datei schreiben", "Write to file", { P("path", "Pfad", "Path", "text", "/mnt/onboard/shortcut.txt"), P("text", "Text", "Text"),
    P("mode", "Art", "Mode", "choice", "a", { { "a", "Anhängen", "Append" }, { "w", "Ersetzen", "Replace" } }) }, function(_, p)
    local f, err = io.open(p.path, p.mode == "w" and "w" or "a")
    if not f then return false, err end
    f:write(p.text, "\n"); f:close()
    return true
end)
add("data", "read", "Datei lesen", "Read file", { P("path", "Pfad", "Path", "text", "/mnt/onboard/shortcut.txt") }, function(env, p)
    local f, err = io.open(p.path, "r")
    if not f then return false, err end
    env.vars.result = trim(f:read(64 * 1024) or ""); f:close()
    return true
end)
add("data", "setting", "KOReader-Wert lesen", "Read KOReader setting", { P("key", "Schlüssel", "Key") }, function(env, p)
    local v = G_reader_settings:readSetting(p.key)
    env.vars.result = (type(v) == "table" or v == nil) and "" or tostring(v)
    return true
end)

-- Advanced: anything KOReader can do, plus plain Lua.
add("advanced", "page", "Seiten blättern", "Turn pages", { P("pages", "Seiten (−1 = zurück)", "Pages (−1 = back)", "number", 1) }, function(_, p)
    broadcast("GotoViewRel", math.floor(tonumber(p.pages) or 1)); return true
end)
add("advanced", "event", "KOReader-Aktion senden", "Send KOReader event", { P("name", "Event-Name", "Event name", "text", "ToggleBookmark"), P("arg", "Argument (optional)", "Argument (optional)") }, function(_, p)
    local name = trim(p.name)
    if not name:match("^%w+$") then return false, "Event?" end
    local arg = p.arg
    if arg == "" then broadcast(name)
    else
        if tonumber(arg) then arg = tonumber(arg) elseif arg == "true" then arg = true elseif arg == "false" then arg = false end
        broadcast(name, arg)
    end
    return true
end)
add("advanced", "lua", "Lua-Code ausführen", "Run Lua code", { P("code", "Code", "Code", "text", "return os.date()") }, function(env, p)
    local chunk, err = loadstring(p.code, "shortcut")
    if not chunk then return false, err end
    setfenv(chunk, setmetatable({ appdock = Core.appdock, vars = env.vars, UIManager = UIManager }, { __index = _G }))
    local ok, result = pcall(chunk)
    if not ok then return false, tostring(result) end
    if result ~= nil then env.vars.result = tostring(result) end
    return true
end)

-- ---------------------------------------------------------------------------
-- Permissions: asked once per shortcut, the answer is stored with it.
-- ---------------------------------------------------------------------------
Core.permissions = {
    files = { "Ihre Dateien", "your files" },
    messages = { "das Senden von Nachrichten", "sending messages" },
    web = { "das Internet (Webabrufe)", "the internet (web requests)" },
    apps = { "das Installieren und Löschen von Apps", "installing and removing apps" },
    settings = { "Ihre KOReader-Einstellungen", "your KOReader settings" },
    koreader = { "beliebige KOReader-Aktionen", "any KOReader action" },
    code = { "alles auf diesem Reader (Lua-Code)", "everything on this reader (Lua code)" },
}
local NEEDS = {
    write = "files", read = "files",
    dchat_dm = "messages", dchat_public = "messages", gamechat = "messages",
    http = "web",
    install = "apps", update_all = "apps", uninstall = "apps",
    setting = "settings", event = "koreader", lua = "code",
}
for id, permission in pairs(NEEDS) do Core.actions[id].permission = permission end

--- done(true) allowed, done(false) denied, done(nil) dialog dismissed (asks again later).
function Core.requestPermission(s, permission, done)
    s.grants = s.grants or {}
    if s.grants[permission] ~= nil then return done(s.grants[permission]) end
    local label = Core.permissions[permission]
    local answered
    local function finish(value)
        if answered then return end
        answered = true
        if value ~= nil then s.grants[permission] = value; Core.save() end
        UIManager:nextTick(function() done(value) end)
    end
    UIManager:show(dialogs().ConfirmBox:new{
        text = tr("Möchten Sie Shortcuts den Zugriff auf " .. label[1] .. " gestatten?",
            "Do you want to allow Shortcuts access to " .. label[2] .. "?") .. "\n\n„" .. s.name .. "“",
        ok_text = tr("Erlauben", "Allow"), cancel_text = tr("Nicht erlauben", "Don't allow"),
        ok_callback = function() finish(true) end,
        cancel_callback = function() finish(false) end,
        dismiss_callback = function() finish(nil) end,
    })
end

-- ---------------------------------------------------------------------------
-- Runner
-- ---------------------------------------------------------------------------
-- jump[i] for if -> else/endif, else -> endif, repeat <-> endrepeat
function Core.jumps(steps)
    local jump, stack = {}, {}
    for i, step in ipairs(steps) do
        local a = step.a
        if a == "if" or a == "repeat" then
            stack[#stack + 1] = { a = a, i = i }
        elseif a == "else" then
            local top = stack[#stack]
            if top and top.a == "if" and not top.other then top.other = i; jump[top.i] = i end
        elseif a == "endif" then
            local top = stack[#stack]
            if top and top.a == "if" then
                stack[#stack] = nil
                if top.other then jump[top.other] = i else jump[top.i] = i end
            end
        elseif a == "endrepeat" then
            local top = stack[#stack]
            if top and top.a == "repeat" then stack[#stack] = nil; jump[top.i] = i; jump[i] = top.i end
        end
    end
    for _, open in ipairs(stack) do -- unclosed blocks end with the shortcut
        if open.a == "if" then jump[open.other or open.i] = #steps + 1
        else jump[open.i] = #steps + 1 end
    end
    return jump
end

function Core.expand(value, vars)
    if type(value) ~= "string" then return value end
    return (value:gsub("{([%w_]+)}", function(key)
        if key == "time" then return os.date("%H:%M") end
        if key == "date" then return os.date("%d.%m.%Y") end
        if key == "battery" then return tostring(battery()) end
        if key == "charging" then return charging() and "yes" or "no" end
        if key == "online" then return online() and "yes" or "no" end
        if vars[key] ~= nil then return tostring(vars[key]) end
        return "{" .. key .. "}"
    end))
end

local function compare(left, op, right)
    local a, b = tonumber(left), tonumber(right)
    if op == "empty" then return trim(left) == "" end
    if op == "contains" then return tostring(left):lower():find(tostring(right):lower(), 1, true) ~= nil end
    if op == "=" then return (a and b) and a == b or (not (a and b)) and tostring(left):lower() == tostring(right):lower() end
    if op == "!=" then return not compare(left, "=", right) end
    if not a or not b then return false end
    if op == ">" then return a > b elseif op == "<" then return a < b
    elseif op == ">=" then return a >= b elseif op == "<=" then return a <= b end
    return false
end

local function params(step, vars)
    local action, out = Core.actions[step.a], {}
    for _, spec in ipairs(action.params) do
        local v = step.p and step.p[spec.key]
        if v == nil then v = spec.default end
        if v == nil then v = "" end
        -- Lua code keeps its braces; it gets the variables as `vars`.
        out[spec.key] = spec.key == "code" and v or Core.expand(v, vars)
    end
    return out
end

local MAX_STEPS = 2000

--- Runs a shortcut. opts: vars, trigger, sync (no waiting), parent, done.
function Core.run(id, opts)
    opts = opts or {}
    local s = Core.find(id)
    if not s or not Core.appdock then return false end
    local parent = opts.parent
    local depth = parent and parent.depth + 1 or 1
    -- the limit is on nesting, not on how many shortcuts wait at the same time
    if Core.running[id] or depth > 5 then return false end
    Core.running[id] = true
    local env = {
        depth = depth,
        vars = parent and parent.vars or {},
        sync = opts.sync or (parent and parent.sync),
        trigger = opts.trigger or (parent and parent.trigger),
    }
    for k, v in pairs(opts.vars or {}) do env.vars[k] = v end
    local steps, pc, count, loops, finished = s.steps, 1, 0, {}, false
    local jump = Core.jumps(steps)
    local function finish(ok, err)
        if finished then return end
        finished = true
        Core.running[id] = nil
        if not ok and err then toast("Shortcuts · " .. s.name .. "\n" .. tostring(err), 5) end
        if opts.done then opts.done(ok, err) end
    end
    local advance
    local function later()
        if env.sync then return advance() end
        UIManager:nextTick(advance)
    end
    advance = function()
        -- Flow blocks are handled here; each real action yields once.
        while true do
            if finished then return end
            local step = steps[pc]
            if env.stop or not step then return finish(true) end
            count = count + 1
            if count > MAX_STEPS then return finish(false, tr("Zu viele Schritte (Schleife?).", "Too many steps (loop?).")) end
            local a = step.a
            if a == "if" then
                local p = params(step, env.vars)
                if compare(p.left, p.op, p.right) then pc = pc + 1 else pc = (jump[pc] or pc) + 1 end
            elseif a == "else" then
                pc = (jump[pc] or pc) + 1
            elseif a == "endif" then
                pc = pc + 1
            elseif a == "repeat" then
                local times = math.max(0, math.min(100, math.floor(tonumber(params(step, env.vars).times) or 0)))
                if times == 0 then pc = (jump[pc] or #steps) + 1
                else loops[pc] = times; pc = pc + 1 end
            elseif a == "endrepeat" then
                local start = jump[pc]
                if start and loops[start] and loops[start] > 1 then loops[start] = loops[start] - 1; pc = start + 1
                else pc = pc + 1 end
            else
                local action = Core.actions[a]
                if not action then return finish(false, tr("Unbekannter Block: ", "Unknown block: ") .. tostring(a)) end
                local permission = action.permission
                if permission and not (s.grants and s.grants[permission]) then
                    local denied = tr("Zugriff nicht erlaubt: ", "Access not allowed: ")
                        .. tr(Core.permissions[permission][1], Core.permissions[permission][2])
                    -- No dialog while going to sleep, and a "no" is not asked again.
                    if env.sync or (s.grants and s.grants[permission] == false) then return finish(false, denied) end
                    return Core.requestPermission(s, permission, function(allowed)
                        if allowed then advance() else finish(false, denied) end
                    end)
                end
                pc = pc + 1
                local answered, waiting, result, message = false, false, nil, nil
                env.done = function(ok, err)
                    if answered then return end
                    answered, result, message = true, ok ~= false, err
                    if waiting then
                        if result then later() else finish(false, message or (tr("Fehlgeschlagen: ", "Failed: ") .. tr(action.de, action.en))) end
                    end
                end
                local called, ret, err = pcall(action.run, env, params(step, env.vars))
                if not called then return finish(false, ret) end
                if ret == "wait" then
                    waiting = true
                    if not answered then return end
                    if not result then return finish(false, message) end
                elseif ret == false then
                    return finish(false, err or (tr("Fehlgeschlagen: ", "Failed: ") .. tr(action.de, action.en)))
                end
                return later()
            end
        end
    end
    later()
    return true
end

-- ---------------------------------------------------------------------------
-- Automations
-- ---------------------------------------------------------------------------
Core.triggers = {
    { id = "start", de = "AppDock startet (Reader an)", en = "AppDock starts (reader on)" },
    { id = "wake", de = "Reader wacht auf", en = "Reader wakes up" },
    { id = "sleep", de = "Reader geht schlafen", en = "Reader goes to sleep" },
    { id = "time", de = "Uhrzeit (täglich)", en = "Time of day (daily)", value = "07:00" },
    { id = "battery", de = "Akku unter %", en = "Battery below %", value = "20" },
    { id = "charge", de = "Ladegerät angesteckt", en = "Charger plugged in" },
    { id = "uncharge", de = "Ladegerät abgezogen", en = "Charger unplugged" },
    { id = "online", de = "WLAN verbunden", en = "Wi-Fi connected" },
    { id = "offline", de = "WLAN getrennt", en = "Wi-Fi disconnected" },
    { id = "app_open", de = "App wird geöffnet", en = "App is opened", value = "", kind = "app" },
    { id = "app_close", de = "App wird verlassen", en = "App is left", value = "", kind = "app" },
    { id = "game_open", de = "Spiel wird gestartet", en = "A game starts" },
    { id = "game_close", de = "Spiel wird verlassen", en = "A game is left" },
    { id = "score", de = "Spiel meldet Punktzahl ≥", en = "Game reports score ≥", value = "100" },
    { id = "book_open", de = "Buch geöffnet", en = "Book opened" },
    { id = "book_close", de = "Buch geschlossen", en = "Book closed" },
}

function Core.triggerInfo(id)
    for _, t in ipairs(Core.triggers) do if t.id == id then return t end end
end

local function matches(trigger, name, info)
    if trigger.type ~= name then return false end
    local value = trigger.value or ""
    if name == "app_open" or name == "app_close" then return value == "" or value == info.app end
    if name == "score" then return (tonumber(info.score) or 0) >= (tonumber(value) or 0) end
    if name == "time" then return value == info.time end
    if name == "battery" then
        local limit = tonumber(value) or 0
        return info.battery < limit and (info.previous or 101) >= limit
    end
    return true
end

Core.last_fired = {}

--- Fires every automation listening for `name`.
function Core.fire(name, info)
    if not Core.appdock then return 0 end
    info = info or {}
    local hits = {}
    for _, s in ipairs(Core.load().shortcuts) do
        for _, trigger in ipairs(s.triggers or {}) do
            if matches(trigger, name, info) then hits[#hits + 1] = s; break end
        end
    end
    local fired = 0
    for _, s in ipairs(hits) do
        local key, now = s.id .. ":" .. name, os.time()
        -- a shortcut that reopens the app it listens to must not ping-pong
        if now - (Core.last_fired[key] or 0) >= 5 then
            Core.last_fired[key] = now
            local sync = name == "sleep"
            local function go() Core.run(s.id, { vars = info, trigger = name, sync = sync }) end
            if sync then go() else UIManager:scheduleIn(0.5, go) end
            fired = fired + 1
        end
    end
    return fired
end

local function gameName(id)
    local ok, is = pcall(function() return require("appdock_gameshub").isGame(Core.appdock, "dapp:" .. id) end)
    return ok and is
end

function Core.appEvent(opened, id)
    if not Core.appdock or not id then return end
    local info = { app = "dapp:" .. id, game = id }
    Core.fire(opened and "app_open" or "app_close", info)
    if gameName(id) then Core.fire(opened and "game_open" or "game_close", info) end
end

--- For games and DApps: appdock:reportScore("snake", 120)
function Core.reportScore(game, score)
    return Core.fire("score", { game = tostring(game or ""), score = tonumber(score) or 0 })
end

local function tick()
    local now = os.date("%H:%M")
    if now ~= Core.minute then
        Core.minute = now
        Core.fire("time", { time = now })
    end
    local level = battery()
    if Core.level and level < Core.level then Core.fire("battery", { battery = level, previous = Core.level }) end
    Core.level = level
    UIManager:scheduleIn(30, tick)
end

function Core.install(appdock)
    Core.appdock = appdock
    Core.load()
    UIManager:unschedule(tick)
    Core.minute, Core.level = os.date("%H:%M"), battery()
    UIManager:scheduleIn(30, tick)
    if not Core.started then
        Core.started = true
        UIManager:scheduleIn(4, function() Core.fire("start") end)
    end
end

return Core
