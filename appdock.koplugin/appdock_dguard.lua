-- DGuard: AppDock's protection component.
--
-- * Scans installed DApps, loose files and AppDock's own system files.
-- * Shows a warning overlay when something looks suspicious.
-- * Gates every DApp installation: if the app reaches into sensitive areas
--   (storage, network, system commands, ...) a permission overlay appears first.
-- * It is a system component: it cannot be uninstalled, unpinned, replaced by a
--   Store DApp or deleted from AppDock's file browser.
--
-- Honest scope: DGuard performs static analysis. DApps are Lua code that runs
-- with KOReader's rights, so DGuard cannot sandbox them; it makes access visible
-- and flags suspicious patterns before and after installation.
local Core = require("appdock_dguard_core")
local DataStorage = require("datastorage")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local AppDockDialogs = require("appdock_dialogs")
local ButtonDialog = AppDockDialogs.ButtonDialog
local ConfirmBox = AppDockDialogs.ConfirmBox
local InfoMessage = AppDockDialogs.InfoMessage
-- Every DGuard dialog gets the big shield.
local function guarded(class)
    return { new = function(_, args) args.kind = args.kind or "guard"; return class:new(args) end }
end
ButtonDialog, ConfirmBox, InfoMessage = guarded(ButtonDialog), guarded(ConfirmBox), guarded(InfoMessage)

local lfs = Core.lfs
local MODULE_DIR = (debug.getinfo(1, "S").source:sub(2):match("(.*/)") or "")

local DGuard = {}
DGuard.__index = DGuard
DGuard.VERSION = Core.VERSION
DGuard.APP_ID = "dguard"
DGuard.Core = Core

---------------------------------------------------------------------------
-- Language and small helpers
---------------------------------------------------------------------------
local function currentLang()
    local appdock = DGuard.appdock
    local settings = appdock and appdock.settings
    if settings and settings.language == "de" then return "de" end
    local ok, value = pcall(function() return G_reader_settings:readSetting("language") end)
    if ok and type(value) == "string" and value:sub(1, 2) == "de" then return "de" end
    return "en"
end

local function T(en, de)
    if currentLang() == "de" then return de end
    return en
end

DGuard.T = T
DGuard.lang = currentLang

local function ellipsize(text, limit)
    text = tostring(text or "")
    if #text <= limit then return text end
    return text:sub(1, limit - 1) .. "…"
end

local function escapeHTML(value)
    return (tostring(value or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

local function formatTime(timestamp)
    if not timestamp or timestamp == 0 then return T("never", "nie") end
    return os.date("%Y-%m-%d %H:%M", timestamp)
end

local function basename(path) return tostring(path or ""):match("([^/]+)$") or tostring(path or "") end

local function dataDir() return DataStorage:getDataDir() end
local function pluginDir() return (MODULE_DIR:gsub("/+$", "")) end
local function koreaderRoot()
    return pluginDir():match("^(.*)/plugins/[^/]+$") or dataDir()
end
local function storeDir() return dataDir() .. "/appdock_dapps" end
local function guardDir()
    local path = dataDir() .. "/appdock_dguard"
    if lfs and lfs.attributes(path, "mode") ~= "directory" then lfs.mkdir(path) end
    return path
end
local function quarantineDir()
    local path = guardDir() .. "/quarantine"
    if lfs and lfs.attributes(path, "mode") ~= "directory" then lfs.mkdir(path) end
    return path
end

local function fileExists(path) return lfs and lfs.attributes(path, "mode") == "file" end

---------------------------------------------------------------------------
-- State kept in AppDock's settings (never synced to the cloud)
---------------------------------------------------------------------------
local function tableOr(value) return type(value) == "table" and value or {} end

function DGuard.state(appdock)
    appdock = appdock or DGuard.appdock
    if not appdock or type(appdock.settings) ~= "table" then return nil end
    local settings = appdock.settings
    settings.dguard = tableOr(settings.dguard)
    local state = settings.dguard
    state.apps = tableOr(state.apps)
    state.history = tableOr(state.history)
    state.ignored = tableOr(state.ignored)
    state.notified = tableOr(state.notified)
    state.quarantine = tableOr(state.quarantine)
    state.plugins = tableOr(state.plugins)
    state.stats = tableOr(state.stats)
    state.stats.scans = tonumber(state.stats.scans) or 0
    state.stats.warned = tonumber(state.stats.warned) or 0
    state.stats.cancelled = tonumber(state.stats.cancelled) or 0
    return state
end

local function save(appdock)
    appdock = appdock or DGuard.appdock
    if appdock and appdock._saveSettings then pcall(appdock._saveSettings, appdock) end
end

local function addHistory(appdock, text)
    local state = DGuard.state(appdock)
    if not state then return end
    table.insert(state.history, 1, { t = os.time(), text = ellipsize(text, 160) })
    while #state.history > 24 do table.remove(state.history) end
end

---------------------------------------------------------------------------
-- Protection of DGuard itself
---------------------------------------------------------------------------
function DGuard.protectedPaths()
    return {
        pluginDir() .. "/appdock_dguard.lua",
        pluginDir() .. "/appdock_dguard_core.lua",
        dataDir() .. "/appdock_dguard",
    }
end

-- True when the path is DGuard itself or a folder that contains it.
function DGuard.isProtectedPath(path)
    if type(path) ~= "string" or path == "" then return false end
    path = path:gsub("/+$", "")
    for _, protected in ipairs(DGuard.protectedPaths()) do
        if protected == path or protected:sub(1, #path + 1) == path .. "/" or path:sub(1, #protected + 1) == protected .. "/" then
            return true
        end
    end
    return false
end

function DGuard.isReservedId(id) return Core.isReservedId(id) end

-- Keeps the DGuard tile on the homescreen (or inside one of its folders).
function DGuard.ensurePinned(appdock)
    if not appdock or type(appdock.settings) ~= "table" then return false end
    local settings = appdock.settings
    local wanted = "dapp:" .. DGuard.APP_ID
    settings.pinned_apps = tableOr(settings.pinned_apps)
    for _, id in ipairs(settings.pinned_apps) do if id == wanted then return true end end
    local groups = settings.app_groups and settings.app_groups.items
    if type(groups) == "table" then
        for _, record in pairs(groups) do
            if type(record) == "table" and type(record.apps) == "table" then
                for _, member in ipairs(record.apps) do if member == wanted then return true end end
            end
        end
    end
    local insert_at
    for index, id in ipairs(settings.pinned_apps) do
        if id == "dapp:settings" then insert_at = index + 1; break end
    end
    table.insert(settings.pinned_apps, insert_at or (#settings.pinned_apps + 1), wanted)
    save(appdock)
    return true
end

---------------------------------------------------------------------------
-- Findings
---------------------------------------------------------------------------
local function levelOfFinding(f)
    if f.level then return f.level end
    if f.sev >= 3 then return "suspicious" end
    if f.sev == 2 then return "notice" end
    return "info"
end

local function levelWord(level)
    if level == "dangerous" then return T("THREAT", "BEDROHUNG") end
    if level == "suspicious" then return T("WARNING", "WARNUNG") end
    if level == "notice" then return T("NOTICE", "HINWEIS") end
    if level == "info" then return T("INFO", "INFO") end
    return T("OK", "OK")
end

local function statusWord(level)
    if level == "dangerous" then return T("Threat detected", "Bedrohung erkannt") end
    if level == "suspicious" then return T("Warning – review findings", "Warnung – Funde prüfen") end
    if level == "notice" then return T("Protected – notices only", "Geschützt – nur Hinweise") end
    return T("Protected", "Geschützt")
end

local function newScan(kind)
    return { kind = kind, started = os.time(), findings = {}, stats = { apps = 0, files = 0, checks = 0 }, keys = {} }
end

local function addFinding(appdock, scan, f)
    local state = DGuard.state(appdock)
    f.key = f.key or (tostring(f.kind) .. ":" .. tostring(f.app_id or f.path or f.title) .. ":" .. tostring(f.rule or ""))
    if state and state.ignored[f.key] then return end
    if scan.keys[f.key] then return end
    scan.keys[f.key] = true
    scan.findings[#scan.findings + 1] = f
end

local function finishScan(appdock, scan)
    local state = DGuard.state(appdock)
    local level = "clean"
    local counts = { 0, 0, 0 }
    for _, f in ipairs(scan.findings) do
        level = Core.maxLevel(level, levelOfFinding(f))
        counts[f.sev] = (counts[f.sev] or 0) + 1
    end
    table.sort(scan.findings, function(a, b)
        local ra, rb = Core.levelRank(levelOfFinding(a)), Core.levelRank(levelOfFinding(b))
        if ra ~= rb then return ra > rb end
        return tostring(a.title) < tostring(b.title)
    end)
    local stored = {}
    for i = 1, math.min(#scan.findings, 60) do
        local f = scan.findings[i]
        stored[i] = { key = f.key, kind = f.kind, sev = f.sev, level = f.level, title = ellipsize(f.title, 140),
            detail = ellipsize(f.detail, 700), path = f.path, app_id = f.app_id, rule = f.rule }
    end
    scan.level, scan.counts, scan.finished = level, counts, os.time()
    if state then
        state.last = { kind = scan.kind, at = scan.finished, level = level, counts = counts, stats = scan.stats,
            findings = stored, truncated = scan.truncated == true }
        state.stats.scans = state.stats.scans + 1
        addHistory(appdock, string.format("%s: %s (%d/%d/%d)", T("Scan", "Scan"), levelWord(level), counts[1] or 0, counts[2] or 0, counts[3] or 0))
        save(appdock)
    end
    return scan
end

---------------------------------------------------------------------------
-- Scan steps (time-sliced so the E-Ink UI stays responsive)
---------------------------------------------------------------------------
-- Unchanged AppStore apps (same version and file size as installed) are trusted.
local function trustedStore(record, size)
    if type(record) ~= "table" or not record.source_path or not size then return false end
    if not record.guard_size then
        record.guard_size, record.guard_version = size, record.version
    end
    return record.guard_size == size and record.guard_version == record.version
end

local function appStep(appdock)
    local state = DGuard.state(appdock)
    local installed = appdock.settings.store and appdock.settings.store.installed or {}
    local ids = {}
    for id, record in pairs(installed) do
        if type(record) == "table" then ids[#ids + 1] = id end
    end
    table.sort(ids)
    local index = 1
    return function(scan)
        local id = ids[index]
        if not id then return true end
        index = index + 1
        local record = installed[id]
        scan.stats.apps = scan.stats.apps + 1
        if Core.isReservedId(id) then
            addFinding(appdock, scan, { kind = "app", sev = 3, level = "dangerous", app_id = id, rule = "reserved",
                title = T("Store app uses a reserved system id: ", "Store-App nutzt eine reservierte System-ID: ") .. id,
                detail = T("A downloaded app must never use the id of a system component.", "Eine geladene App darf nie die ID einer Systemkomponente tragen.") })
            return false
        end
        local source = record.file and Core.readFile(record.file, Core.MAX_SOURCE_BYTES + 1)
        if not source then
            addFinding(appdock, scan, { kind = "app", sev = 1, app_id = id, rule = "missing",
                title = T("App file missing: ", "App-Datei fehlt: ") .. id,
                detail = T("The app is registered but its file is gone.", "Die App ist registriert, ihre Datei fehlt aber.") })
            return false
        end
        local sum = Core.checksum(source)
        if trustedStore(record, #source) then
            state.apps[id] = { sum = sum, level = "clean", areas = {}, checked = os.time() }
            return false
        end
        local known = state.apps[id]
        local manager = appdock.dapp_manager
        local definition = manager and manager.definitions and manager.definitions[id]
        local report = Core.analyze(source, { definition = definition })
        local entry = known or {}
        if known and known.sum and known.sum ~= sum then
            addFinding(appdock, scan, { kind = "app", sev = 3, level = "dangerous", app_id = id, rule = "modified", path = record.file,
                title = T("App file changed after installation: ", "App-Datei nach der Installation verändert: ") .. id,
                detail = T("The file no longer matches what was checked at installation. Reinstall it from the AppStore or remove it.",
                    "Die Datei entspricht nicht mehr dem bei der Installation geprüften Stand. Neu aus dem AppStore installieren oder entfernen.") })
        end
        entry.sum = entry.sum or sum
        entry.level = report.level
        entry.areas = {}
        for area, sev in pairs(report.areas) do entry.areas[area] = sev end
        entry.checked = os.time()
        state.apps[id] = entry
        if Core.levelRank(report.level) >= Core.levelRank("suspicious") then
            addFinding(appdock, scan, { kind = "app", sev = 3, level = report.level, app_id = id, rule = "analysis",
                title = string.format("%s: %s", report.level == "dangerous" and T("Dangerous patterns", "Gefährliche Muster") or T("Critical access", "Kritische Zugriffe"), id),
                detail = table.concat(Core.areaLines(report, currentLang()), "\n") })
        end
        return false
    end
end

-- Plugins that were approved for AppDock windows: report when their files changed since.
local function pluginStep(appdock)
    local state = DGuard.state(appdock)
    local names = {}
    for name, record in pairs(state.plugins) do
        if type(record) == "table" and record.approved_sig and type(record.path) == "string" then names[#names + 1] = name end
    end
    table.sort(names)
    local index = 1
    return function(scan)
        local name = names[index]
        if not name then return true end
        index = index + 1
        local record = state.plugins[name]
        scan.stats.checks = scan.stats.checks + 1
        local ok, PluginHost = pcall(require, "appdock_pluginhost")
        if not ok or Core.attr(record.path, "mode") ~= "directory" then return false end
        local sig = PluginHost.quickSignature(record.path)
        if sig ~= record.approved_sig then
            addFinding(appdock, scan, { kind = "plugin", sev = 2, rule = "plugin_changed", key = "plugin:" .. name .. ":changed:" .. sig,
                title = T("Plugin changed since DGuard approved it: ", "Plugin seit der DGuard-Freigabe verändert: ") .. name,
                detail = T("It will be scanned again the next time it is opened in an AppDock window.", "Es wird beim nächsten Öffnen in einem AppDock-Fenster erneut geprüft.") })
        end
        return false
    end
end

local function fileRoots()
    local roots = {}
    if lfs and lfs.attributes("/mnt/onboard", "mode") == "directory" then
        roots[1] = "/mnt/onboard"
    else
        local ok, Device = pcall(require, "device")
        local home = ok and Device and Device.home_dir
        if type(home) == "string" and lfs and lfs.attributes(home, "mode") == "directory" then roots[1] = home end
    end
    return roots
end

local function fileStep(appdock)
    local protected_root = dataDir()
    -- Files and game folders that belong to trusted AppStore installs.
    local trusted_files, trusted_dirs = {}, {}
    for _, record in pairs(appdock.settings.store and appdock.settings.store.installed or {}) do
        local size = type(record) == "table" and record.file and lfs and lfs.attributes(record.file, "size")
        if size and trustedStore(record, size) then
            trusted_files[record.file] = true
            local name = tostring(record.source_path):match("([^/]+)%.lua$")
            if name then trusted_dirs["/mnt/onboard/.adds/" .. name] = true end
        end
    end
    local walker = Core.newWalker(fileRoots(), {
        max_depth = 5, max_entries = 6000,
        skip = function(path, name, is_dir)
            if trusted_files[path] or trusted_dirs[path] then return true end
            if is_dir then
                if path == protected_root or path == koreaderRoot() then return true end
                if name:sub(1, 1) == "." and name ~= ".adds" then return true end
                if name == "System Volume Information" or name == "$RECYCLE.BIN" then return true end
            end
            return false
        end,
    })
    return function(scan)
        for _ = 1, 40 do
            local path, name, _, size = walker.next()
            if not path then
                if walker.truncated then scan.truncated = true end
                return true
            end
            scan.stats.files = scan.stats.files + 1
            local findings = Core.inspectFile(path, name, size)
            for _, f in ipairs(findings) do
                addFinding(appdock, scan, { kind = "file", sev = f.sev, path = path, rule = f.id,
                    title = (T(f.en, f.de)), detail = path })
            end
            if Core.extension(name) == "lua" and size > 0 and size <= 256 * 1024 then
                local source = Core.readFile(path, size)
                if source then
                    local report = Core.analyze(source)
                    if Core.levelRank(report.level) >= Core.levelRank("suspicious") then
                        addFinding(appdock, scan, { kind = "file", sev = 3, level = report.level, path = path, rule = "lua",
                            title = T("Lua script with critical patterns: ", "Lua-Skript mit kritischen Mustern: ") .. name,
                            detail = path .. "\n" .. table.concat(Core.areaLines(report, currentLang()), "\n") })
                    end
                end
            end
        end
        return false
    end
end

local CORE_FILES = { "reader.lua", "koreader.sh", "datastorage.lua", "frontend/apps/dockhost/dockhost.lua", "frontend/device/generic/device.lua" }

local function buildSnapshot()
    local skip = function(relative, is_dir)
        if is_dir then return false end
        local ext = Core.extension(relative)
        return ext == "db" or ext == "log" or ext == "tmp" or ext == "previous"
    end
    local files = {}
    for rel, sig in pairs(Core.snapshot(pluginDir(), { max_depth = 3, skip = skip })) do files["plugin/" .. rel] = sig end
    local patches = koreaderRoot() .. "/patches"
    if lfs and lfs.attributes(patches, "mode") == "directory" then
        for rel, sig in pairs(Core.snapshot(patches, { max_depth = 2, skip = skip })) do files["patches/" .. rel] = sig end
    end
    for _, rel in ipairs(CORE_FILES) do
        local path = koreaderRoot() .. "/" .. rel
        if lfs and lfs.attributes(path, "mode") == "file" then
            files["core/" .. rel] = string.format("%d:%d", lfs.attributes(path, "size") or 0, lfs.attributes(path, "modification") or 0)
        end
    end
    local plugins = {}
    local plugin_root = koreaderRoot() .. "/plugins"
    if lfs and lfs.attributes(plugin_root, "mode") == "directory" then
        for name in lfs.dir(plugin_root) do
            if name:match("%.koplugin$") then plugins[#plugins + 1] = name end
        end
        table.sort(plugins)
    end
    return files, plugins
end

local function systemSteps(appdock)
    local steps = {}
    -- 1. Pending system package
    steps[#steps + 1] = function(scan)
        scan.stats.checks = scan.stats.checks + 1
        local path = "/mnt/onboard/.kobo/KoboRoot.tgz"
        if fileExists(path) then
            addFinding(appdock, scan, { kind = "system", sev = 3, level = "suspicious", path = path, rule = "kobo_root",
                title = T("System package waiting: KoboRoot.tgz", "Systempaket wartet: KoboRoot.tgz"),
                detail = T("This file is installed into the device's system at the next restart. Only keep it if you placed it there yourself.",
                    "Diese Datei wird beim nächsten Neustart ins System des Geräts installiert. Nur behalten, wenn du sie selbst dort abgelegt hast.") })
        end
        return true
    end
    -- 2. Integrity of AppDock, startup files and patches
    steps[#steps + 1] = function(scan)
        scan.stats.checks = scan.stats.checks + 1
        local state = DGuard.state(appdock)
        local files, plugins = buildSnapshot()
        local release = appdock.getRelease and appdock:getRelease() or ""
        local baseline = state.baseline
        if type(baseline) ~= "table" or type(baseline.files) ~= "table" or baseline.release ~= release then
            state.baseline = { release = release, at = os.time(), files = files, plugins = plugins }
            addHistory(appdock, T("System baseline recorded", "System-Referenz aufgezeichnet"))
            return true
        end
        local changed, added, removed = Core.diffSnapshot(baseline.files, files)
        local function lineFor(list, limit)
            local shown = {}
            for i = 1, math.min(limit, #list) do shown[i] = list[i] end
            return table.concat(shown, "\n") .. (#list > limit and ("\n+" .. (#list - limit)) or "")
        end
        if #changed > 0 then
            addFinding(appdock, scan, { kind = "system", sev = 3, rule = "integrity_changed",
                title = string.format(T("%d AppDock/system file(s) changed without an update", "%d AppDock-/Systemdatei(en) ohne Update verändert"), #changed),
                detail = lineFor(changed, 8) })
        end
        for _, rel in ipairs(added) do
            local full = (rel:gsub("^plugin/", pluginDir() .. "/"):gsub("^patches/", koreaderRoot() .. "/patches/"):gsub("^core/", koreaderRoot() .. "/"))
            local level_sev, detail = 2, rel
            if Core.extension(rel) == "lua" then
                local source = Core.readFile(full, Core.MAX_SOURCE_BYTES)
                if source then
                    local report = Core.analyze(source)
                    if Core.levelRank(report.level) >= Core.levelRank("suspicious") then level_sev = 3 end
                    detail = rel .. "\n" .. table.concat(Core.areaLines(report, currentLang()), "\n")
                end
            end
            addFinding(appdock, scan, { kind = "system", sev = level_sev, rule = "integrity_added", path = full, key = "system:added:" .. rel,
                title = T("New file in a protected folder: ", "Neue Datei in geschütztem Ordner: ") .. rel, detail = detail })
        end
        if #removed > 0 then
            addFinding(appdock, scan, { kind = "system", sev = 2, rule = "integrity_removed",
                title = string.format(T("%d protected file(s) missing", "%d geschützte Datei(en) fehlen"), #removed), detail = lineFor(removed, 8) })
        end
        local known = {}
        for _, name in ipairs(baseline.plugins or {}) do known[name] = true end
        for _, name in ipairs(plugins) do
            if not known[name] then
                addFinding(appdock, scan, { kind = "system", sev = 1, rule = "new_plugin", key = "system:plugin:" .. name,
                    title = T("New KOReader plugin: ", "Neues KOReader-Plugin: ") .. name, detail = name })
            end
        end
        return true
    end
    -- 3. Registry sanity
    steps[#steps + 1] = function(scan)
        scan.stats.checks = scan.stats.checks + 1
        local installed = appdock.settings.store and appdock.settings.store.installed or {}
        local store = storeDir()
        for id, record in pairs(installed) do
            if type(record) == "table" and type(record.file) == "string" then
                local inside = record.file:sub(1, #store + 1) == store .. "/" and not record.file:find("..", 1, true)
                if not inside then
                    addFinding(appdock, scan, { kind = "system", sev = 3, level = "dangerous", app_id = id, rule = "registry_path", path = record.file,
                        title = T("App entry points outside the app folder: ", "App-Eintrag zeigt außerhalb des App-Ordners: ") .. tostring(id),
                        detail = tostring(record.file) })
                end
            end
        end
        return true
    end
    -- 4. DGuard's own state
    steps[#steps + 1] = function(scan)
        scan.stats.checks = scan.stats.checks + 1
        for _, protected in ipairs({ pluginDir() .. "/appdock_dguard.lua", pluginDir() .. "/appdock_dguard_core.lua" }) do
            if not fileExists(protected) then
                addFinding(appdock, scan, { kind = "system", sev = 3, level = "dangerous", rule = "self_missing", path = protected,
                    title = T("DGuard file missing: ", "DGuard-Datei fehlt: ") .. basename(protected),
                    detail = T("Restore it by reinstalling AppDock.", "Durch eine Neuinstallation von AppDock wiederherstellen.") })
            end
        end
        DGuard.ensurePinned(appdock)
        return true
    end
    return steps
end

---------------------------------------------------------------------------
-- Scan runner
---------------------------------------------------------------------------
local function buildSteps(appdock, kind)
    local steps = {}
    if kind == "apps" or kind == "quick" or kind == "full" then
        steps[#steps + 1] = appStep(appdock)
        steps[#steps + 1] = pluginStep(appdock)
    end
    if kind == "system" or kind == "quick" or kind == "full" then
        for _, step in ipairs(systemSteps(appdock)) do steps[#steps + 1] = step end
    end
    if kind == "files" or kind == "full" then steps[#steps + 1] = fileStep(appdock) end
    return steps
end

function DGuard.scan(appdock, kind, callbacks)
    appdock = appdock or DGuard.appdock
    callbacks = callbacks or {}
    if not appdock then return false end
    if DGuard.scanning then return false end
    DGuard.scanning = true
    local scan = newScan(kind)
    local steps = buildSteps(appdock, kind)
    local index = 1
    local function finish()
        DGuard.scanning = false
        finishScan(appdock, scan)
        if callbacks.on_done then pcall(callbacks.on_done, scan) end
    end
    local function tick()
        local deadline = os.clock() + 0.12
        while index <= #steps do
            local ok, done = pcall(steps[index], scan)
            if not ok then
                logger.warn("DGuard: scan step failed:", done)
                addFinding(appdock, scan, { kind = "system", sev = 1, rule = "step_failed", key = "system:step:" .. index,
                    title = T("A scan step could not finish", "Ein Scan-Schritt konnte nicht abgeschlossen werden"), detail = tostring(done) })
                done = true
            end
            if done then index = index + 1 end
            if os.clock() > deadline then break end
        end
        if index <= #steps then UIManager:scheduleIn(0.02, tick) else finish() end
    end
    UIManager:nextTick(tick)
    return true
end

---------------------------------------------------------------------------
-- Overlays
---------------------------------------------------------------------------
function DGuard.openApp(appdock)
    appdock = appdock or DGuard.appdock
    if appdock and appdock.launchApp then
        pcall(appdock.launchApp, appdock, { id = "dapp:" .. DGuard.APP_ID, dapp_id = DGuard.APP_ID, kind = "dapp", title = "DGuard" })
    end
end

-- Warning overlay after a scan. `force` shows it even for already announced findings.
function DGuard.showThreatOverlay(appdock, scan, force)
    appdock = appdock or DGuard.appdock
    local state = DGuard.state(appdock)
    local fresh = {}
    for _, f in ipairs(scan.findings) do
        if Core.levelRank(levelOfFinding(f)) >= Core.levelRank("suspicious") then
            if force or not state.notified[f.key] then fresh[#fresh + 1] = f end
        end
    end
    if #fresh == 0 then return false end
    local lines = {}
    for i = 1, math.min(3, #fresh) do lines[#lines + 1] = "• " .. ellipsize(fresh[i].title, 90) end
    if #fresh > 3 then lines[#lines + 1] = string.format(T("… and %d more", "… und %d weitere"), #fresh - 3) end
    for _, f in ipairs(fresh) do state.notified[f.key] = true end
    local dangerous = scan.level == "dangerous"
    save(appdock)
    UIManager:show(ButtonDialog:new{
        tone = dangerous and "danger" or "warn",
        title = dangerous and T("DGuard THREAT: dangerous activity", "DGuard BEDROHUNG: gefährliche Aktivität")
            or T("DGuard WARNING: suspicious activity", "DGuard WARNUNG: verdächtige Aktivität"),
        text = T("DGuard found something that needs your attention:", "DGuard hat etwas gefunden, das deine Aufmerksamkeit braucht:") .. "\n\n" .. table.concat(lines, "\n"),
        buttons = {
            { { text = T("Review in DGuard", "In DGuard prüfen"), callback = function() UIManager:nextTick(function() DGuard.openApp(appdock) end) end } },
            { { text = T("Later", "Später"), callback = function() end } },
        },
    })
    return true
end

---------------------------------------------------------------------------
-- Install gate
---------------------------------------------------------------------------
local function reportDetailText(report, definition, entry)
    local lang = currentLang()
    local lines = {}
    local title = (entry and entry.title) or (definition and definition.title) or "?"
    lines[#lines + 1] = string.format("%s: %s%s", T("App", "App"), title, (definition and definition.version) and (" v" .. tostring(definition.version)) or "")
    lines[#lines + 1] = string.format("%s: %s", T("Verdict", "Urteil"), levelWord(report.level))
    lines[#lines + 1] = ""
    for _, f in ipairs(report.findings) do
        lines[#lines + 1] = string.format("[%s] %s%s", f.sev >= 3 and "!!" or (f.sev == 2 and "!" or "·"), f[lang],
            f.line and string.format(" (%s %d)", T("line", "Zeile"), f.line) or "")
    end
    if report.hosts and #report.hosts > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = T("Addresses found in the code: ", "Im Code gefundene Adressen: ") .. table.concat(report.hosts, ", ")
    end
    return table.concat(lines, "\n")
end

-- opts: appdock, source, definition, entry, is_widget, is_update, on_allow, on_deny
-- Calls exactly one of on_allow / on_deny.
function DGuard.confirmInstall(opts)
    local appdock = opts.appdock or DGuard.appdock
    local decided = false
    local function allow(report)
        if decided then return end
        decided = true
        local state = DGuard.state(appdock)
        if state then
            state.stats.warned = state.stats.warned + ((report and report.level ~= "clean") and 1 or 0)
            addHistory(appdock, string.format("%s: %s (%s)", T("Installed", "Installiert"), tostring(opts.entry and opts.entry.title or "?"), levelWord(report and report.level or "clean")))
            save(appdock)
        end
        if opts.on_allow then opts.on_allow() end
    end
    local function deny(message)
        if decided then return end
        decided = true
        local state = DGuard.state(appdock)
        if state then
            state.stats.cancelled = state.stats.cancelled + 1
            addHistory(appdock, string.format("%s: %s", T("Install cancelled", "Installation abgebrochen"), tostring(opts.entry and opts.entry.title or "?")))
            save(appdock)
        end
        if opts.on_deny then opts.on_deny(message) end
    end

    local definition = opts.definition
    -- AppStore apps whose version (and size, if the catalog lists one) match are not questioned.
    local entry, source = opts.entry, opts.source
    if type(entry) == "table" and entry.version and type(source) == "string" then
        local version = source:match("[^%w_]version%s*=%s*[\"']([^\"']+)[\"']")
        if version == entry.version and (not entry.size or entry.size == #source) then
            allow({ level = "clean" })
            return
        end
    end
    if type(definition) == "table" and Core.isReservedId(definition.id) then
        deny(T("This id is reserved for a system component.", "Diese ID ist für eine Systemkomponente reserviert."))
        return
    end

    local ok, report = pcall(Core.analyze, opts.source, { definition = definition })
    if not ok or type(report) ~= "table" then
        -- Fail visible: the person decides, nothing is installed silently.
        local dialog
        local switching = false
        dialog = ConfirmBox:new{
            text = T("DGuard could not check this app. Install it anyway?", "DGuard konnte diese App nicht prüfen. Trotzdem installieren?"),
            ok_text = T("Install anyway", "Trotzdem installieren"),
            cancel_text = T("Cancel", "Abbrechen"),
            ok_callback = function() allow({ level = "clean" }) end,
            cancel_callback = function() deny() end,
            dismiss_callback = function() if not switching then deny() end end,
        }
        UIManager:show(dialog)
        return
    end

    if report.level == "clean" then
        allow(report)
        return
    end

    local lang = currentLang()
    local title_text = (opts.entry and opts.entry.title) or (definition and definition.title) or "?"
    local level = report.level
    local heading
    if level == "dangerous" then heading = T("DGuard THREAT: dangerous app", "DGuard BEDROHUNG: gefährliche App")
    elseif level == "suspicious" then heading = T("DGuard WARNING: critical access", "DGuard WARNUNG: kritische Zugriffe")
    else heading = T("DGuard: app access", "DGuard: App-Zugriffe") end

    local show_prompt, show_details
    local function confirmDangerous()
        UIManager:show(ConfirmBox:new{
            text = T("DGuard strongly advises against installing this app. Install it anyway?", "DGuard rät dringend von dieser App ab. Trotzdem installieren?"),
            ok_text = T("Install anyway", "Trotzdem installieren"),
            cancel_text = T("Cancel", "Abbrechen"),
            ok_callback = function() allow(report) end,
            cancel_callback = function() deny() end,
            dismiss_callback = function() deny() end,
        })
    end
    show_details = function()
        local returned = false
        local function back() if returned then return end; returned = true; UIManager:nextTick(show_prompt) end
        UIManager:show(ButtonDialog:new{
            title = heading,
            text = reportDetailText(report, definition, opts.entry),
            buttons = { { { text = T("Back", "Zurück"), callback = back } } },
            dismiss_callback = back,
        })
    end
    show_prompt = function()
        local switching = false
        local lines = Core.areaLines(report, lang)
        local shown = {}
        for i = 1, math.min(5, #lines) do shown[i] = ellipsize(lines[i], 84) end
        if #lines > 5 then shown[#shown + 1] = string.format(T("… %d more in Details", "… %d weitere unter Details"), #lines - 5) end
        local body = string.format(T("\"%s\" asks for access to:", "\"%s\" fordert Zugriff auf:"), ellipsize(title_text, 40)) .. "\n\n" .. table.concat(shown, "\n")
        local rows = {
            { { text = T("Cancel", "Abbrechen"), callback = function() deny() end } },
            { { text = T("Details", "Details"), callback = function() switching = true; UIManager:nextTick(show_details) end } },
            { { text = opts.is_update and T("Update", "Aktualisieren") or T("Install", "Installieren"), callback = function()
                if level == "dangerous" then switching = true; UIManager:nextTick(confirmDangerous) else allow(report) end
            end } },
        }
        UIManager:show(ButtonDialog:new{
            tone = level == "dangerous" and "danger" or "warn",
            title = heading, text = body, buttons = rows,
            dismiss_callback = function() if not switching then deny() end end,
        })
    end
    show_prompt()
end

-- Called by the AppStore after a successful install/update: remembers the
-- checked state so later scans notice tampering.
function DGuard.afterInstall(appdock, id)
    appdock = appdock or DGuard.appdock
    local state = DGuard.state(appdock)
    if not state or type(id) ~= "string" then return end
    local record = appdock.settings.store and appdock.settings.store.installed and appdock.settings.store.installed[id]
    if type(record) ~= "table" or not record.file then return end
    local source = Core.readFile(record.file, Core.MAX_SOURCE_BYTES + 1)
    if not source then return end
    local report = Core.analyze(source)
    record.guard_size, record.guard_version = #source, record.version
    state.apps[id] = { sum = Core.checksum(source), level = report.level, areas = report.areas, checked = os.time() }
    -- Any key announced for the previous version is stale now.
    for key in pairs(state.notified) do
        if key:find("app:" .. id .. ":", 1, true) == 1 then state.notified[key] = nil end
    end
    save(appdock)
end

---------------------------------------------------------------------------
-- Quarantine
---------------------------------------------------------------------------
local function copyFile(source, target)
    local input = io.open(source, "rb")
    if not input then return false end
    local output = io.open(target, "wb")
    if not output then input:close(); return false end
    local ok = true
    while true do
        local chunk = input:read(65536)
        if not chunk then break end
        if not output:write(chunk) then ok = false; break end
    end
    input:close()
    local closed = output:close()
    if not ok or not closed then os.remove(target); return false end
    return true
end

function DGuard.quarantine(appdock, path)
    appdock = appdock or DGuard.appdock
    if DGuard.isProtectedPath(path) then return false, T("DGuard files cannot be moved.", "DGuard-Dateien können nicht verschoben werden.") end
    if not fileExists(path) then return false, T("The file no longer exists.", "Die Datei existiert nicht mehr.") end
    local state = DGuard.state(appdock)
    local name = string.format("%d_%s.quarantine", os.time(), (basename(path):gsub("[^%w%._%-]", "_")))
    local target = quarantineDir() .. "/" .. name
    local size = lfs.attributes(path, "size") or 0
    if not os.rename(path, target) then
        if not copyFile(path, target) then return false, T("The file could not be moved.", "Die Datei konnte nicht verschoben werden.") end
        if not os.remove(path) then
            os.remove(target)
            return false, T("The original could not be removed.", "Das Original konnte nicht entfernt werden.")
        end
    end
    table.insert(state.quarantine, { name = name, original = path, at = os.time(), size = size })
    addHistory(appdock, T("Quarantined: ", "In Quarantäne: ") .. basename(path))
    save(appdock)
    return true
end

function DGuard.restoreQuarantined(appdock, index)
    local state = DGuard.state(appdock)
    local item = state.quarantine[index]
    if not item then return false end
    local source = quarantineDir() .. "/" .. item.name
    if fileExists(item.original) then return false, T("A file already exists at the original location.", "Am ursprünglichen Ort liegt bereits eine Datei.") end
    if not os.rename(source, item.original) then
        if not copyFile(source, item.original) then return false, T("The file could not be restored.", "Die Datei konnte nicht wiederhergestellt werden.") end
        os.remove(source)
    end
    table.remove(state.quarantine, index)
    addHistory(appdock, T("Restored: ", "Wiederhergestellt: ") .. basename(item.original))
    save(appdock)
    return true
end

function DGuard.deleteQuarantined(appdock, index)
    local state = DGuard.state(appdock)
    local item = state.quarantine[index]
    if not item then return false end
    os.remove(quarantineDir() .. "/" .. item.name)
    table.remove(state.quarantine, index)
    addHistory(appdock, T("Deleted from quarantine: ", "Aus Quarantäne gelöscht: ") .. basename(item.original))
    save(appdock)
    return true
end

---------------------------------------------------------------------------
-- Startup binding
---------------------------------------------------------------------------
function DGuard.bind(appdock)
    DGuard.appdock = appdock
    DGuard.state(appdock)
    DGuard.ensurePinned(appdock)
    if DGuard.startup_scheduled then return end
    DGuard.startup_scheduled = true
    -- A light scan (apps + system) once per KOReader session, after startup has settled.
    UIManager:scheduleIn(30, function()
        DGuard.scan(appdock, "quick", { on_done = function(scan)
            if Core.levelRank(scan.level) >= Core.levelRank("suspicious") then DGuard.showThreatOverlay(appdock, scan, false) end
        end })
    end)
end

---------------------------------------------------------------------------
-- DApp pane
---------------------------------------------------------------------------
local CSS = [[
body { font-family: sans-serif; line-height: 1.36; color: #202020; background: #ffffff; }
h1 { font-size: 1.40em; margin: 0.2em 0 0.32em; }
h2 { font-size: 1.12em; margin: 0.92em 0 0.28em; border-bottom: 1px solid #a0a0a0; padding-bottom: 0.12em; }
p { margin: 0.24em 0 0.56em; }
.note { color: #555555; font-size: 0.88em; }
]]

function DGuard:new(appdock, ui)
    DGuard.appdock = appdock
    return setmetatable({ appdock = appdock, ui = ui or {} }, self)
end

local function areaSummary(areas)
    local parts = {}
    local lang = currentLang()
    for _, area in ipairs(Core.AREA_ORDER) do
        local sev = areas and areas[area]
        if sev and sev >= 1 and area ~= "background" then
            parts[#parts + 1] = Core.AREA_TITLES[area][lang]
        end
    end
    return #parts > 0 and table.concat(parts, ", ") or T("no sensitive access", "kein sensibler Zugriff")
end

local LOOK = {
    dangerous = { "#b3261e", "#fde3e1", "!!" }, suspicious = { "#b35c00", "#fff0d6", "!" },
    notice = { "#1f5fa8", "#e3efff", "i" }, info = { "#1f5fa8", "#e3efff", "i" },
    clean = { "#1e7a3c", "#e0f5e6", "OK" },
}

-- What a finding means, in everyday words.
local function explain(title)
    if title:find("ohne Update") or title:find("without") then
        return T("Files differ from what DGuard remembered. That is expected if you just installed an update yourself. If you did not, check before accepting.",
            "Dateien sehen anders aus, als DGuard sie kennt. Wenn du gerade selbst ein Update kopiert hast, ist das zu erwarten. Wenn nicht, prüfe das vor dem Akzeptieren.")
    elseif title:find("Neue Datei") or title:find("New file") then
        return T("This file was not there before. Accept it if it came with your update.",
            "Diese Datei war vorher nicht da. Akzeptiere sie, wenn sie zu deinem Update gehört.")
    elseif title:find("fehlen") or title:find("missing") then
        return T("A known file is gone, for example because you replaced or deleted it.",
            "Eine bekannte Datei ist weg, zum Beispiel weil du sie ersetzt oder gelöscht hast.")
    end
    return T("Open Actions to see your options.", "Unter Aktionen siehst du, was du tun kannst.")
end

local function card(level, heading, text, small)
    local look = LOOK[level] or LOOK.info
    return string.format("<div style='background-color:%s; border-left:8px solid %s; padding:8px 10px; margin:8px 0;'>"
        .. "<p style='color:%s; margin:0;'><b>%s</b></p><p style='margin:4px 0 0 0;'>%s</p>%s</div>",
        look[2], look[1], look[1], escapeHTML(heading), escapeHTML(text),
        small and small ~= "" and ("<p style='color:#666; font-size:75%; margin:4px 0 0 0;'>" .. escapeHTML(small) .. "</p>") or "")
end

function DGuard.renderReport(appdock)
    local state = DGuard.state(appdock)
    local last = state.last
    local findings = last and last.findings or {}
    local level = last and last.level or "clean"
    local look = LOOK[level] or LOOK.info
    local body = {}
    local function add(x) body[#body + 1] = x end
    local function heading(en, de) add("<h2>" .. escapeHTML(T(en, de)) .. "</h2>") end

    -- Status banner
    add(string.format("<div style='background-color:%s; color:#fff; text-align:center; padding:14px;'>"
        .. "<p style='font-size:200%%; margin:0;'><b>%s</b></p><p style='font-size:125%%; margin:4px 0;'><b>%s</b></p>"
        .. "<p style='font-size:80%%; margin:0;'>%s: %s</p></div>",
        last and look[1] or "#555555", last and look[3] or "?",
        escapeHTML(last and statusWord(level) or T("Not scanned yet", "Noch nicht geprüft")),
        T("Last scan", "Letzter Scan"), escapeHTML(formatTime(last and last.at))))

    -- Three figures
    local warnings, notices, apps = 0, 0, 0
    for _, f in ipairs(findings) do
        local l = levelOfFinding(f)
        if l == "dangerous" or l == "suspicious" then warnings = warnings + 1 else notices = notices + 1 end
    end
    for _ in pairs(state.apps) do apps = apps + 1 end
    local function tile(n, label, color, bg)
        return string.format("<td style='width:33%%; background-color:%s; color:%s; text-align:center; padding:8px;'>"
            .. "<span style='font-size:180%%;'><b>%d</b></span><br/>%s</td>", bg, color, n, escapeHTML(label))
    end
    add("<table style='width:100%; border-spacing:6px; margin:6px 0;'><tr>"
        .. tile(warnings, T("Warnings", "Warnungen"), "#b35c00", "#fff0d6")
        .. tile(notices, T("Notices", "Hinweise"), "#1f5fa8", "#e3efff")
        .. tile(apps, T("Apps", "Apps"), "#1e7a3c", "#e0f5e6") .. "</tr></table>")

    heading("What to look at", "Das solltest du ansehen")
    if #findings == 0 then
        add(card("clean", T("All quiet", "Alles ruhig"), last and T("Nothing suspicious found.", "Nichts Verdächtiges gefunden.")
            or T("Tap Scan to start.", "Tippe auf Scan, um zu starten.")))
    end
    for _, f in ipairs(findings) do
        local l = levelOfFinding(f)
        local title = tostring(f.title or ""):gsub("plugin/", "")
        add(card(l, levelWord(l) .. " · " .. title, explain(title), ellipsize(tostring(f.detail or ""):gsub("plugin/", ""), 260)))
    end

    local ids = {}
    for id in pairs(state.apps) do ids[#ids + 1] = id end
    table.sort(ids)
    if #ids > 0 then
        heading("Your Store apps", "Deine Store-Apps")
        for _, id in ipairs(ids) do
            local entry = state.apps[id]
            local l = entry.level or "clean"
            add(card(l, id .. " · " .. levelWord(l), areaSummary(entry.areas)))
        end
    end

    add(string.format("<p class='note'>%s</p>", escapeHTML(string.format(
        T("Scans: %d · Quarantine: %d. DGuard warns, but it is not a sandbox: you decide.",
            "Scans: %d · Quarantäne: %d. DGuard warnt, ist aber keine Sandbox: Du entscheidest."),
        state.stats.scans, #state.quarantine))))
    return table.concat(body)
end

function DGuard:showFindingDetails(finding)
    UIManager:show(InfoMessage:new{
        text = string.format("%s\n\n%s", finding.title or "", finding.detail or ""), duration = 0,
    })
end

function DGuard:_finishAction(context, text)
    if text then UIManager:show(InfoMessage:new{ text = text, duration = 3 }) end
    if context and context.requestRebuild then context.requestRebuild("ui") end
end

function DGuard:showFindingActions(finding, context)
    local appdock = self.appdock
    local state = DGuard.state(appdock)
    local rows = {}
    if finding.kind == "app" and finding.app_id and finding.rule ~= "missing" then
        rows[#rows + 1] = { { text = T("Uninstall app", "App deinstallieren"), callback = function()
            UIManager:nextTick(function()
                UIManager:show(ConfirmBox:new{
                    text = T("Uninstall this app?\n\n", "Diese App deinstallieren?\n\n") .. tostring(finding.app_id),
                    ok_text = T("Uninstall", "Deinstallieren"),
                    ok_callback = function()
                        local manager = (context and context.manager) or appdock.dapp_manager
                        local ok, err = false, T("App service unavailable.", "App-Dienst nicht verfügbar.")
                        if manager and manager.uninstallStoreDApp then ok, err = manager:uninstallStoreDApp(finding.app_id) end
                        if ok then
                            state.apps[finding.app_id] = nil
                            addHistory(appdock, T("Uninstalled: ", "Deinstalliert: ") .. finding.app_id)
                            save(appdock)
                        end
                        self:_finishAction(context, ok and T("App removed.", "App entfernt.") or tostring(err))
                    end,
                })
            end)
        end } }
        if finding.rule == "modified" then
            rows[#rows + 1] = { { text = T("Trust current file", "Aktuelle Datei vertrauen"), callback = function()
                local entry = state.apps[finding.app_id]
                local installed = appdock.settings.store and appdock.settings.store.installed or {}
                local record = installed[finding.app_id]
                local source = record and record.file and Core.readFile(record.file, Core.MAX_SOURCE_BYTES + 1)
                if entry and source then entry.sum = Core.checksum(source) end
                state.notified[finding.key] = nil
                save(appdock)
                self:_finishAction(context, T("Accepted.", "Akzeptiert."))
            end } }
        end
    end
    if (finding.kind == "file" or (finding.kind == "system" and finding.rule == "kobo_root")) and finding.path and fileExists(finding.path) then
        rows[#rows + 1] = { { text = T("Move to quarantine", "In Quarantäne verschieben"), callback = function()
            local ok, err = DGuard.quarantine(appdock, finding.path)
            self:_finishAction(context, ok and T("Moved to quarantine.", "In Quarantäne verschoben.") or tostring(err))
        end } }
    end
    if finding.kind == "system" and (finding.rule or ""):find("^integrity") then
        rows[#rows + 1] = { { text = T("Accept AppDock files as trusted", "AppDock-Dateien als vertrauenswürdig akzeptieren"), callback = function()
            state.baseline = nil
            addHistory(appdock, T("Baseline reset by user", "Referenz vom Nutzer zurückgesetzt"))
            save(appdock)
            DGuard.scan(appdock, "system", { on_done = function() self:_finishAction(context, T("Accepted. A new baseline was recorded.", "Akzeptiert. Neue Referenz aufgezeichnet.")) end })
        end } }
    end
    rows[#rows + 1] = { { text = T("Details", "Details"), callback = function() UIManager:nextTick(function() self:showFindingDetails(finding) end) end } }
    rows[#rows + 1] = { { text = T("Ignore this finding", "Diesen Fund ignorieren"), callback = function()
        state.ignored[finding.key] = true
        if state.last and state.last.findings then
            for i, f in ipairs(state.last.findings) do
                if f.key == finding.key then table.remove(state.last.findings, i); break end
            end
        end
        save(appdock)
        self:_finishAction(context, T("Ignored.", "Ignoriert."))
    end } }
    rows[#rows + 1] = { { text = T("Close", "Schließen"), callback = function() end } }
    UIManager:show(ButtonDialog:new{ title = ellipsize(finding.title, 90), buttons = rows })
end

function DGuard:showQuarantine(context)
    local appdock = self.appdock
    local state = DGuard.state(appdock)
    local rows = {}
    for index, item in ipairs(state.quarantine) do
        rows[#rows + 1] = { { text = ellipsize(basename(item.original), 44), callback = function()
            UIManager:nextTick(function()
                UIManager:show(ButtonDialog:new{
                    title = item.original,
                    buttons = {
                        { { text = T("Restore", "Wiederherstellen"), callback = function()
                            local ok, err = DGuard.restoreQuarantined(appdock, index)
                            self:_finishAction(context, ok and T("Restored.", "Wiederhergestellt.") or tostring(err))
                        end } },
                        { { text = T("Delete permanently", "Endgültig löschen"), callback = function()
                            DGuard.deleteQuarantined(appdock, index)
                            self:_finishAction(context, T("Deleted.", "Gelöscht."))
                        end } },
                        { { text = T("Close", "Schließen"), callback = function() end } },
                    },
                })
            end)
        end } }
    end
    if #rows == 0 then
        UIManager:show(InfoMessage:new{ text = T("The quarantine is empty.", "Die Quarantäne ist leer."), duration = 3 })
        return
    end
    rows[#rows + 1] = { { text = T("Close", "Schließen"), callback = function() end } }
    UIManager:show(ButtonDialog:new{ title = T("Quarantine", "Quarantäne"), buttons = rows })
end

function DGuard:showActions(context)
    local appdock = self.appdock
    local state = DGuard.state(appdock)
    local rows = {}
    local findings = state.last and state.last.findings or {}
    for i = 1, math.min(8, #findings) do
        local f = findings[i]
        rows[#rows + 1] = { { text = string.format("[%s] %s", levelWord(levelOfFinding(f)), ellipsize(f.title, 46)), callback = function()
            UIManager:nextTick(function() self:showFindingActions(f, context) end)
        end } }
    end
    rows[#rows + 1] = { { text = string.format(T("Quarantine (%d)", "Quarantäne (%d)"), #state.quarantine), callback = function()
        UIManager:nextTick(function() self:showQuarantine(context) end)
    end } }
    rows[#rows + 1] = { { text = T("Clear history and ignored findings", "Verlauf und ignorierte Funde löschen"), callback = function()
        state.history, state.ignored, state.notified = {}, {}, {}
        save(appdock)
        self:_finishAction(context)
    end } }
    rows[#rows + 1] = { { text = T("Close", "Schließen"), callback = function() end } }
    UIManager:show(ButtonDialog:new{ title = T("DGuard actions", "DGuard-Aktionen"), buttons = rows })
end

function DGuard:runScan(kind, context)
    local appdock = self.appdock
    if DGuard.scanning then
        UIManager:show(InfoMessage:new{ text = T("A scan is already running.", "Ein Scan läuft bereits."), duration = 2 })
        return
    end
    local progress = InfoMessage:new{ text = T("DGuard is scanning…\nThis can take a moment.", "DGuard scannt…\nDas kann einen Moment dauern."), duration = 0 }
    UIManager:show(progress)
    UIManager:nextTick(function()
        DGuard.scan(appdock, kind, { on_done = function(scan)
            if progress and not progress._closed and progress.close then progress:close() end
            if context and context.requestRebuild then context.requestRebuild("ui") end
            if Core.levelRank(scan.level) >= Core.levelRank("suspicious") then
                DGuard.showThreatOverlay(appdock, scan, true)
            else
                UIManager:show(InfoMessage:new{ text = scan.level == "clean" and T("No threats found.", "Keine Bedrohungen gefunden.")
                    or T("No threats found. Some notices are listed.", "Keine Bedrohungen gefunden. Einige Hinweise sind aufgelistet."), duration = 3 })
            end
        end })
    end)
end

function DGuard:showScanMenu(context)
    local function item(text, kind)
        return { { text = text, callback = function() UIManager:nextTick(function() self:runScan(kind, context) end) end } }
    end
    UIManager:show(ButtonDialog:new{
        title = T("Scan with DGuard", "Mit DGuard scannen"),
        buttons = {
            item(T("Quick scan (apps + system)", "Schnellscan (Apps + System)"), "quick"),
            item(T("Scan apps", "Apps scannen"), "apps"),
            item(T("Scan system", "System scannen"), "system"),
            item(T("Scan files", "Dateien scannen"), "files"),
            item(T("Full scan", "Vollständiger Scan"), "full"),
            { { text = T("Close", "Schließen"), callback = function() end } },
        },
    })
end

function DGuard:buildPane(instance, context)
    local ui = self.ui
    local appdock = self.appdock
    DGuard.appdock = appdock
    if context and context.manager then self.manager = context.manager end
    local width, height = context.dimen.w, context.dimen.h
    local margin, header_height = ui.scale(12), ui.scale(54)
    local chip_width = ui.scale(96)
    local pane = ui.WidgetContainer:new{ dimen = ui.Geom:new{ w = width, h = height } }
    local scroll = ui.ScrollHtmlWidget:new{
        html_body = DGuard.renderReport(appdock), css = CSS,
        width = width - 2 * margin, height = math.max(ui.scale(70), height - header_height - margin),
        default_font_size = ui.scale(15), dialog = context.host,
        overlap_offset = { margin, header_height },
    }
    pane[1] = ui.OverlapGroup:new{
        dimen = pane.dimen, allow_mirroring = false,
        ui.FrameContainer:new{ width = width, height = height, padding = 0, bordersize = 0, background = ui.palette.background, ui.emptySizedWidget(width, height) },
        ui.TextWidget:new{ text = "DGuard", face = ui.Font:getFace("cfont", ui.scale(20)), fgcolor = ui.palette.on_surface, bold = true, overlap_offset = { margin, ui.scale(13) } },
        ui.ActionChip:new{ title = T("Scan", "Scan"), logo = "security", width = chip_width, height = ui.scale(42), background = ui.palette.primary, foreground = ui.palette.on_primary,
            callback = function() self:showScanMenu(context) end, overlap_offset = { width - margin - chip_width * 2 - ui.scale(7), ui.scale(6) } },
        ui.ActionChip:new{ title = T("Actions", "Aktionen"), width = chip_width, height = ui.scale(42), background = ui.palette.surface_variant, foreground = ui.palette.on_surface,
            callback = function() self:showActions(context) end, overlap_offset = { width - margin - chip_width, ui.scale(6) } },
        scroll,
    }
    return pane
end

DGuard._test = { Core = Core }

return DGuard
