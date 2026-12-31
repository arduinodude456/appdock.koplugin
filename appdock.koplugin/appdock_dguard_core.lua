-- DGuard core: the scanning engine of AppDock's protection component.
--
-- Pure Lua, no UI. Everything here is static analysis and file inspection:
-- DGuard reads sources and files, it never executes them. It is a heuristic
-- guard, not a sandbox: Lua DApps run with the rights of KOReader, so DGuard's
-- job is to make their access visible and to flag suspicious patterns.
local Core = {}

local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
if not ok_lfs then lfs = nil end

Core.VERSION = "1.0.0"
Core.MAX_SOURCE_BYTES = 768 * 1024
Core.RESERVED_IDS = { dguard = true }

Core.LEVELS = { clean = 0, info = 1, notice = 2, suspicious = 3, dangerous = 4 }

function Core.levelRank(level) return Core.LEVELS[level] or 0 end

function Core.maxLevel(a, b)
    if Core.levelRank(b) > Core.levelRank(a) then return b end
    return a
end

function Core.isReservedId(id)
    return type(id) == "string" and Core.RESERVED_IDS[id:lower()] == true
end

---------------------------------------------------------------------------
-- Source preparation
---------------------------------------------------------------------------

-- Removes comments while keeping strings and line numbers intact. Strings are
-- tracked properly, so a "--" inside a string can never hide code behind it.
function Core.stripComments(src)
    local out, n, i, len = {}, 0, 1, #src
    while i <= len do
        local s = src:find("[%-\"'%[]", i)
        if not s then n = n + 1; out[n] = src:sub(i); break end
        if s > i then n = n + 1; out[n] = src:sub(i, s - 1) end
        local c = src:sub(s, s)
        if c == "-" then
            if src:sub(s, s + 1) == "--" then
                local eq = src:match("^%-%-%[(=*)%[", s)
                if eq then
                    local _, e = src:find("]" .. eq .. "]", s, true)
                    local stop = e or len
                    local chunk = src:sub(s, stop)
                    n = n + 1; out[n] = (chunk:gsub("[^\n]", ""))
                    i = stop + 1
                else
                    local e = src:find("\n", s, true)
                    i = e or (len + 1)
                end
            else
                n = n + 1; out[n] = "-"; i = s + 1
            end
        elseif c == "\"" or c == "'" then
            local j = s + 1
            local stop = len
            while true do
                local e = src:find("[\\\n" .. c .. "]", j)
                if not e then stop = len; break end
                local ch = src:sub(e, e)
                if ch == "\\" then
                    j = e + 2
                else
                    stop = e
                    break
                end
            end
            n = n + 1; out[n] = src:sub(s, stop)
            i = stop + 1
        else -- "["
            local eq = src:match("^%[(=*)%[", s)
            if eq then
                local _, e = src:find("]" .. eq .. "]", s, true)
                local stop = e or len
                n = n + 1; out[n] = src:sub(s, stop)
                i = stop + 1
            else
                n = n + 1; out[n] = "["; i = s + 1
            end
        end
    end
    return table.concat(out)
end

-- Adler-32 style checksum in plain arithmetic (works without bit libraries).
function Core.checksum(text)
    local a, b = 1, 0
    local len = #text
    local i = 1
    while i <= len do
        local last = math.min(i + 2047, len)
        local bytes = { text:byte(i, last) }
        for k = 1, #bytes do
            a = a + bytes[k]
            b = b + a
        end
        a, b = a % 65521, b % 65521
        i = last + 1
    end
    return string.format("%08x:%d", b * 65536 + a, len)
end

local function lineAt(code, pos)
    local _, count = code:sub(1, pos):gsub("\n", "")
    return math.max(1, count) -- the analysed text starts with one extra newline
end

---------------------------------------------------------------------------
-- Rules. area = the access area shown to the user; sev 1 = informational,
-- 2 = sensitive, 3 = critical.
---------------------------------------------------------------------------
local function rule(id, area, sev, pat, en, de, opts)
    local r = { id = id, area = area, sev = sev, pat = pat, en = en, de = de }
    if opts then for k, v in pairs(opts) do r[k] = v end end
    return r
end

local F = "%f[%w_.:]" -- not preceded by a name char, '.' or ':'

Core.RULES = {
    -- storage
    rule("io_open", "storage", 1, F .. "io%.open%s*%(", "Reads or writes files (io.open)", "Liest oder schreibt Dateien (io.open)"),
    rule("io_write", "storage", 2, F .. "io%.open%s*%([^\n]-,%s*[\"'][wa]", "Writes or overwrites files", "Schreibt oder überschreibt Dateien"),
    rule("io_rplus", "storage", 2, F .. "io%.open%s*%([^\n]-,%s*[\"']r%+", "Modifies existing files", "Verändert bestehende Dateien"),
    rule("io_lines", "storage", 1, F .. "io%.lines%s*%(", "Reads files line by line", "Liest Dateien zeilenweise"),
    rule("lfs_dir", "storage", 1, F .. "lfs%.dir%s*%(", "Browses folders", "Durchsucht Ordner"),
    rule("os_remove", "storage", 2, F .. "os%.remove%s*%(", "Deletes files", "Löscht Dateien"),
    rule("os_rename", "storage", 2, F .. "os%.rename%s*%(", "Moves or renames files", "Verschiebt oder benennt Dateien um"),
    rule("lfs_mod", "storage", 2, "lfs%.rmdir", "Changes folders or links", "Ändert Ordner oder Verknüpfungen",
        { alt = { F .. "lfs%.rmdir", F .. "lfs%.symlink", F .. "lfs%.touch", F .. "lfs%.link", F .. "lfs%.setmode" } }),
    rule("path_onboard", "storage", 2, "[\"']/mnt/onboard", "Accesses the main storage (/mnt/onboard)", "Greift auf den Hauptspeicher zu (/mnt/onboard)"),
    rule("path_ext", "storage", 2, "", "Accesses external storage", "Greift auf externen Speicher zu", { alt = { "[\"']/mnt/ext", "[\"']/mnt/sd" } }),
    rule("kobo_root", "storage", 3, "KoboRoot%.tgz", "Refers to KoboRoot.tgz (system update package)", "Verweist auf KoboRoot.tgz (Systemupdate-Paket)", { critical = true }),
    rule("path_kobo", "storage", 3, "/mnt/onboard/%.kobo", "Accesses Kobo system data (.kobo)", "Greift auf Kobo-Systemdaten zu (.kobo)"),
    rule("path_sys", "storage", 3, "", "Accesses system folders", "Greift auf Systemordner zu",
        { alt = { "[\"']/etc[/\"']", "[\"']/bin[/\"']", "[\"']/sbin[/\"']", "[\"']/usr[/\"']", "[\"']/lib[/\"']", "[\"']/boot[/\"']", "[\"']/root[/\"']" } }),
    rule("path_dev", "storage", 2, "", "Accesses device or kernel files", "Greift auf Geräte-/Kernel-Dateien zu",
        { alt = { "[\"']/dev/", "[\"']/proc/", "[\"']/sys/" } }),
    rule("data_dir", "storage", 1, "DataStorage", "Accesses the KOReader data folder", "Greift auf den KOReader-Datenordner zu"),
    -- network
    rule("net_http", "network", 2, "socket%.http", "Connects to the internet (HTTP)", "Verbindet sich mit dem Internet (HTTP)"),
    rule("net_https", "network", 2, "ssl%.https", "Connects to the internet (HTTPS)", "Verbindet sich mit dem Internet (HTTPS)"),
    rule("net_ltn12", "network", 2, "ltn12", "Transfers data over the network", "Überträgt Daten über das Netzwerk"),
    rule("net_raw", "network", 3, "", "Opens raw network sockets", "Öffnet rohe Netzwerk-Sockets", { alt = { "socket%.tcp", "socket%.udp", "socket%.bind", "socket%.connect" } }),
    rule("net_mgr", "network", 2, "NetworkMgr", "Controls Wi-Fi", "Steuert das WLAN"),
    -- system commands
    rule("os_execute", "system", 3, F .. "os%.execute", "Runs system commands (os.execute)", "Führt Systembefehle aus (os.execute)"),
    rule("io_popen", "system", 3, F .. "io%.popen", "Runs system commands (io.popen)", "Führt Systembefehle aus (io.popen)"),
    rule("alias_exec", "system", 3, "", "Runs system commands through an alias", "Führt Systembefehle über einen Alias aus",
        { alt = { "%.execute%s*%(", "%.popen%s*%(" },
          verify = function(code, s) local prefix = code:sub(math.max(1, s - 2), s - 1) return not (prefix:find("os$") or prefix:find("io$")) end }),
    rule("os_getenv", "system", 1, F .. "os%.getenv%s*%(", "Reads environment variables", "Liest Umgebungsvariablen"),
    rule("dev_power", "system", 2, "Device%s*:%s*(%a+)", "Can reboot or power off the device", "Kann das Gerät neu starten oder ausschalten",
        { verify = function(code, s, e) local name = code:sub(s, e):match("Device%s*:%s*(%a+)") return name == "reboot" or name == "powerOff" or name == "poweroff" or name == "suspend" end }),
    -- native code
    rule("ffi_require", "native", 3, "require%s*%(?%s*[\"']ffi[\"']", "Loads native code (FFI)", "Lädt native Programmteile (FFI)"),
    rule("ffi_cdef", "native", 3, "", "Declares or loads native libraries", "Deklariert oder lädt native Bibliotheken", { alt = { "ffi%.cdef", "ffi%.load" } }),
    rule("pkg_loadlib", "native", 3, "", "Loads native modules", "Lädt native Module", { alt = { "package%.loadlib", "package%.cpath" } }),
    -- dynamic code
    rule("loadstring", "dynamic", 3, F .. "loadstring%s*%(", "Builds and runs code at runtime (loadstring)", "Erzeugt und startet Code zur Laufzeit (loadstring)"),
    rule("load", "dynamic", 3, F .. "load%s*%(", "Builds and runs code at runtime (load)", "Erzeugt und startet Code zur Laufzeit (load)"),
    rule("loadfile", "dynamic", 3, F .. "loadfile%s*%(", "Runs other Lua files (loadfile)", "Startet andere Lua-Dateien (loadfile)"),
    rule("dofile", "dynamic", 3, F .. "dofile%s*%(", "Runs other Lua files (dofile)", "Startet andere Lua-Dateien (dofile)"),
    rule("setfenv", "dynamic", 3, F .. "[sg]etfenv%s*%(", "Changes the environment of functions", "Verändert die Umgebung von Funktionen"),
    rule("debug_hack", "dynamic", 3, "", "Uses debug hooks to reach into other code", "Nutzt Debug-Funktionen, um in anderen Code einzugreifen",
        { alt = { "debug%.sethook", "debug%.setupvalue", "debug%.getupvalue", "debug%.setmetatable", "debug%.getregistry", "debug%.upvaluejoin", "debug%.setlocal" } }),
    rule("dyn_ref", "dynamic", 3, "", "Passes code loaders around (pcall(load, ...))", "Reicht Code-Lader weiter (pcall(load, ...))",
        { alt = { F .. "loadstring%s*[,%)]", F .. "load%s*[,%)]", F .. "dofile%s*[,%)]", F .. "loadfile%s*[,%)]" } }),
    rule("require_dyn", "dynamic", 2, F .. "require%s*%(%s*[^\"'%s%)]", "Loads modules by computed name", "Lädt Module über berechnete Namen"),
    -- indirect access (hides calls from simple scanners)
    rule("indirect", "obfuscation", 3, "[^%w_.:]_G%s*%[", "Reaches functions indirectly (_G[...])", "Greift indirekt auf Funktionen zu (_G[...])"),
    rule("indirect_os", "obfuscation", 3, "", "Reaches os/io functions by name string", "Greift per Textname auf os/io zu", { alt = { "[^%w_.:]os%s*%[", "[^%w_.:]io%s*%[" } }),
    rule("alias_os", "obfuscation", 2, "", "Hides os/io behind another name", "Versteckt os/io hinter einem anderen Namen", { alt = { "=%s*os%s*[\n;,%)]", "=%s*io%s*[\n;,%)]" } }),
    rule("rawget_g", "obfuscation", 3, "rawget%s*%(%s*_G", "Reads global functions with rawget", "Liest globale Funktionen mit rawget"),
    -- credentials and settings
    rule("tbs_session", "credentials", 3, "appdock_tbs_session", "Touches the TBS account credentials", "Greift auf die TBS-Konto-Zugangsdaten zu"),
    rule("device_secret", "credentials", 3, "device_secret", "Refers to device secrets", "Verweist auf Geräte-Geheimschlüssel"),
    rule("recovery_code", "credentials", 2, "recovery[_ ]code", "Refers to account recovery codes", "Verweist auf Wiederherstellungscodes"),
    rule("settings_write", "credentials", 2, "G_reader_settings%s*:%s*(%a+)", "Changes KOReader settings", "Ändert KOReader-Einstellungen",
        { verify = function(code, s, e) local name = code:sub(s, e):match(":%s*(%a+)") return name == "saveSetting" or name == "delSetting" or name == "flush" or name == "makeTrue" or name == "makeFalse" or name == "toggle" end }),
    rule("settings_read_appdock", "credentials", 2, "readSetting%s*%(%s*[\"']appdock_", "Reads AppDock settings of other components", "Liest AppDock-Einstellungen anderer Komponenten"),
    -- tampering
    rule("self_tamper", "tamper", 3, "dguard", "Refers to DGuard (inspects or tries to disable protection)", "Verweist auf DGuard (prüft oder versucht den Schutz auszuschalten)", { nocase = true, critical = true }),
    rule("plugin_dir", "tamper", 2, "appdock%.koplugin", "Refers to AppDock's own plugin folder", "Verweist auf den AppDock-Pluginordner"),
    rule("store_registry", "tamper", 2, "store%.installed", "Reads or changes the list of installed apps", "Liest oder ändert die Liste installierter Apps"),
    rule("startup_files", "tamper", 3, "", "Refers to KOReader startup files", "Verweist auf KOReader-Startdateien", { alt = { "[\"'/]reader%.lua", "koreader%.sh" } }),
    rule("patches_dir", "tamper", 3, "[\"'/]patches[\"'/]", "Refers to the KOReader patches folder (runs at startup)", "Verweist auf den KOReader-Patches-Ordner (läuft beim Start)"),
}

-- Lua patterns have no alternation; rules written with (a|b) carry an explicit
-- alt list. Rules without alt use their single pattern.
local function patternsOf(r)
    return r.alt or { r.pat }
end

local function findRule(code, haystack, r)
    local target = r.nocase and haystack or code
    for _, pat in ipairs(patternsOf(r)) do
        local init = 1
        while true do
            local s, e = target:find(pat, init)
            if not s then break end
            if not r.verify or r.verify(target, s, e) then return s end
            init = e + 1
        end
    end
    return nil
end

local function collectHosts(code)
    local hosts, seen = {}, {}
    for host in code:gmatch("https?://([%w%.%-]+)") do
        host = host:lower()
        if not seen[host] and host:find(".", 1, true) and #hosts < 8 then
            seen[host] = true
            hosts[#hosts + 1] = host
        end
    end
    return hosts
end

---------------------------------------------------------------------------
-- Analysis of a Lua source
---------------------------------------------------------------------------
-- options: definition (loaded DApp table, optional), lang ("de"/"en")
function Core.analyze(source, options)
    options = options or {}
    local report = { findings = {}, areas = {}, hosts = {}, bytes = 0, level = "clean", critical = false }
    if type(source) ~= "string" then return report end
    report.bytes = #source
    if #source > Core.MAX_SOURCE_BYTES then
        report.findings[#report.findings + 1] = { id = "too_large", area = "obfuscation", sev = 2,
            en = "Unusually large source file", de = "Ungewöhnlich große Quelldatei" }
        source = source:sub(1, Core.MAX_SOURCE_BYTES)
    end
    -- Leading newline: "not preceded by a name char" patterns must also match at
    -- the very start of the file. lineAt() compensates for it.
    local code = "\n" .. Core.stripComments(source)
    local lowered
    for _, r in ipairs(Core.RULES) do
        local haystack
        if r.nocase then
            lowered = lowered or code:lower()
            haystack = lowered
        end
        local pos = findRule(code, haystack, r)
        if pos then
            report.findings[#report.findings + 1] = { id = r.id, area = r.area, sev = r.sev,
                en = r.en, de = r.de, line = lineAt(code, pos), critical = r.critical or nil }
        end
    end
    -- Obfuscation heuristics
    local _, char_calls = code:gsub("string%.char%s*%(", "")
    if char_calls >= 8 then
        report.findings[#report.findings + 1] = { id = "obf_char", area = "obfuscation", sev = 2,
            en = "Builds text from character codes (string.char)", de = "Baut Text aus Zeichencodes (string.char)" }
    end
    local _, escapes = code:gsub("\\x%x%x", "")
    local _, decimals = code:gsub("\\%d%d%d", "")
    if escapes + decimals >= 40 then
        report.findings[#report.findings + 1] = { id = "obf_escape", area = "obfuscation", sev = 2,
            en = "Many encoded characters in text", de = "Viele kodierte Zeichen im Text" }
    end
    if code:find(("[A-Za-z0-9+/=]"):rep(180)) then
        report.findings[#report.findings + 1] = { id = "obf_blob", area = "obfuscation", sev = 2,
            en = "Contains a long encoded data block", de = "Enthält einen langen kodierten Datenblock" }
    end
    for line in code:gmatch("[^\n]+") do
        if #line > 6000 then
            report.findings[#report.findings + 1] = { id = "obf_line", area = "obfuscation", sev = 1,
                en = "Extremely long code line", de = "Extrem lange Codezeile" }
            break
        end
    end
    -- Definition-based facts
    local def = options.definition
    if type(def) == "table" then
        if type(def.backgroundTick) == "function" then
            report.findings[#report.findings + 1] = { id = "background", area = "background", sev = 1,
                en = "Can run in the background", de = "Kann im Hintergrund laufen" }
        end
        if type(def.onAutostart) == "function" then
            report.findings[#report.findings + 1] = { id = "autostart", area = "background", sev = 1,
                en = "Can start automatically", de = "Kann automatisch starten" }
        end
        if type(def.id) == "string" and Core.isReservedId(def.id) then
            report.findings[#report.findings + 1] = { id = "reserved_id", area = "tamper", sev = 3, critical = true,
                en = "Uses an id reserved for a system component", de = "Nutzt eine für Systemkomponenten reservierte ID" }
        end
    end
    if type(def) ~= "table" then
        -- Install gate: the app is not loaded yet, so read the hooks from the source.
        if code:find("backgroundTick", 1, true) then
            report.findings[#report.findings + 1] = { id = "background", area = "background", sev = 1,
                en = "Can run in the background", de = "Kann im Hintergrund laufen" }
        end
        if code:find("onAutostart", 1, true) then
            report.findings[#report.findings + 1] = { id = "autostart", area = "background", sev = 1,
                en = "Can start automatically", de = "Kann automatisch starten" }
        end
    end
    report.hosts = collectHosts(code)
    Core.finalize(report)
    return report
end

-- Computes areas, level and criticality from the findings.
function Core.finalize(report)
    local areas = {}
    for _, f in ipairs(report.findings) do
        if (areas[f.area] or 0) < f.sev then areas[f.area] = f.sev end
        if f.critical then report.critical = true end
    end
    report.areas = areas
    local function a(name) return areas[name] or 0 end
    local dangerous = report.critical
        or (a("tamper") >= 3)
        or (a("dynamic") >= 3 and a("network") >= 2)
        or (a("system") >= 3 and a("network") >= 2)
        or (a("credentials") >= 3 and a("network") >= 2)
        or (a("native") >= 3 and a("network") >= 2)
        or (a("storage") >= 3 and a("network") >= 2)
        or (a("obfuscation") >= 2 and (a("dynamic") >= 3 or a("system") >= 3 or a("native") >= 3 or a("network") >= 2))
        or (a("obfuscation") >= 3)
    local top = 0
    for _, f in ipairs(report.findings) do if f.sev > top then top = f.sev end end
    if dangerous then report.level = "dangerous"
    elseif top >= 3 then report.level = "suspicious"
    elseif top == 2 then report.level = "notice"
    elseif top == 1 then report.level = "info"
    else report.level = "clean" end
    table.sort(report.findings, function(x, y)
        if x.sev ~= y.sev then return x.sev > y.sev end
        return x.id < y.id
    end)
    return report
end

---------------------------------------------------------------------------
-- Access areas for the install prompt
---------------------------------------------------------------------------
Core.AREA_TITLES = {
    storage = { en = "Storage", de = "Speicher" },
    network = { en = "Network", de = "Netzwerk" },
    system = { en = "System commands", de = "Systembefehle" },
    native = { en = "Native code", de = "Nativer Code" },
    dynamic = { en = "Dynamic code", de = "Dynamischer Code" },
    credentials = { en = "Accounts & settings", de = "Konten & Einstellungen" },
    tamper = { en = "AppDock protection", de = "AppDock-Schutz" },
    obfuscation = { en = "Hidden code", de = "Versteckter Code" },
    background = { en = "Background", de = "Hintergrund" },
}
Core.AREA_ORDER = { "tamper", "system", "native", "dynamic", "obfuscation", "credentials", "storage", "network", "background" }

-- One line per area: "Storage: Deletes files, Writes files" etc.
function Core.areaLines(report, lang)
    lang = lang == "de" and "de" or "en"
    local by_area = {}
    for _, f in ipairs(report.findings) do
        by_area[f.area] = by_area[f.area] or {}
        table.insert(by_area[f.area], f)
    end
    local lines = {}
    for _, area in ipairs(Core.AREA_ORDER) do
        local list = by_area[area]
        if list then
            local top = 0
            local texts = {}
            for _, f in ipairs(list) do
                if f.sev > top then top = f.sev end
                if #texts < 3 then texts[#texts + 1] = f[lang] end
            end
            local mark = top >= 3 and "!!" or (top == 2 and "!" or "·")
            lines[#lines + 1] = string.format("%s %s: %s", mark, Core.AREA_TITLES[area][lang], table.concat(texts, "; "))
        end
    end
    if report.hosts and #report.hosts > 0 then
        lines[#lines + 1] = (lang == "de" and "· Adressen im Code: " or "· Addresses in code: ") .. table.concat(report.hosts, ", ", 1, math.min(4, #report.hosts))
    end
    return lines
end

---------------------------------------------------------------------------
-- File and folder helpers
---------------------------------------------------------------------------
local function attr(path, what)
    if not lfs then return nil end
    local ok, value = pcall(lfs.attributes, path, what)
    if ok then return value end
    return nil
end

Core.lfs = lfs
Core.attr = attr

function Core.readFile(path, limit)
    local file = io.open(path, "rb")
    if not file then return nil end
    local data = file:read(limit or "*a")
    file:close()
    return data
end

-- "size:mtime" signature map of a folder tree, keys relative to root.
function Core.snapshot(root, options)
    options = options or {}
    local max_depth = options.max_depth or 4
    local skip = options.skip
    local result, count = {}, 0
    local function walk(dir, rel, depth)
        if depth > max_depth or count > (options.max_files or 4000) then return end
        local ok, iterator, dirobj = pcall(lfs.dir, dir)
        if not ok or not iterator then return end
        for name in iterator, dirobj do
            if name ~= "." and name ~= ".." then
                local path = dir .. "/" .. name
                local relative = rel == "" and name or (rel .. "/" .. name)
                local mode = attr(path, "mode")
                if mode == "directory" then
                    if not (skip and skip(relative, true)) then walk(path, relative, depth + 1) end
                elseif mode == "file" then
                    if not (skip and skip(relative, false)) then
                        count = count + 1
                        result[relative] = string.format("%d:%d", attr(path, "size") or 0, attr(path, "modification") or 0)
                    end
                end
            end
        end
    end
    if lfs then walk((root:gsub("/+$", "")), "", 0) end
    return result
end

function Core.diffSnapshot(old, new)
    local changed, added, removed = {}, {}, {}
    for key, sig in pairs(new) do
        if old[key] == nil then added[#added + 1] = key
        elseif old[key] ~= sig then changed[#changed + 1] = key end
    end
    for key in pairs(old) do
        if new[key] == nil then removed[#removed + 1] = key end
    end
    table.sort(changed); table.sort(added); table.sort(removed)
    return changed, added, removed
end

---------------------------------------------------------------------------
-- Loose file inspection
---------------------------------------------------------------------------
local PROGRAM_EXT = { exe = true, scr = true, bat = true, cmd = true, com = true, vbs = true, ps1 = true, msi = true, dll = true, apk = true, jar = true }
local SCRIPT_EXT = { sh = true, bash = true, so = true, elf = true }
local DOC_EXT = { pdf = true, epub = true, mobi = true, azw3 = true, azw = true, cbz = true, cbr = true, jpg = true, jpeg = true, png = true,
    gif = true, bmp = true, webp = true, txt = true, htm = true, html = true, xhtml = true, fb2 = true, css = true, mp3 = true, mp4 = true,
    docx = true, doc = true, rtf = true, djvu = true, zip = true }
local TEXT_EXT = { txt = true, htm = true, html = true, xhtml = true, css = true, fb2 = true, rtf = true }
local BAD_FINAL_EXT = { exe = true, scr = true, bat = true, cmd = true, sh = true, vbs = true, js = true, lua = true, apk = true, jar = true, com = true, ps1 = true }

Core.DOC_EXT = DOC_EXT

function Core.extension(name)
    return (name:match("%.([%w]+)$") or ""):lower()
end

-- Returns a list of findings for one loose file ({ sev, id, en, de, level }).
-- `size` is the file size in bytes, `read_header` an optional function.
function Core.inspectFile(path, name, size)
    local findings = {}
    local ext = Core.extension(name)
    local lowered = name:lower()
    local inner, last = lowered:match("%.([%w]+)%.([%w]+)$")
    if inner and DOC_EXT[inner] and BAD_FINAL_EXT[last] then
        findings[#findings + 1] = { id = "double_ext", sev = 3,
            en = "Double file extension disguises a program", de = "Doppelte Dateiendung tarnt ein Programm" }
    end
    if lowered == "autorun.inf" then
        findings[#findings + 1] = { id = "autorun", sev = 2, en = "Windows autorun file", de = "Windows-Autorun-Datei" }
    end
    if PROGRAM_EXT[ext] then
        findings[#findings + 1] = { id = "program", sev = 2,
            en = "Program file for another system (." .. ext .. ")", de = "Programmdatei für ein anderes System (." .. ext .. ")" }
    elseif SCRIPT_EXT[ext] then
        findings[#findings + 1] = { id = "script", sev = 2,
            en = "Script or native binary (." .. ext .. ")", de = "Skript oder native Programmdatei (." .. ext .. ")" }
    end
    if DOC_EXT[ext] and size and size >= 4 then
        local head = Core.readFile(path, 4)
        if head then
            if head:sub(1, 4) == "\127ELF" then
                findings[#findings + 1] = { id = "disguised_elf", sev = 3,
                    en = "Program disguised as ." .. ext, de = "Programm getarnt als ." .. ext }
            elseif head:sub(1, 2) == "MZ" and not TEXT_EXT[ext] then
                findings[#findings + 1] = { id = "disguised_mz", sev = 3,
                    en = "Windows program disguised as ." .. ext, de = "Windows-Programm getarnt als ." .. ext }
            elseif head:sub(1, 2) == "#!" and not TEXT_EXT[ext] then
                findings[#findings + 1] = { id = "disguised_script", sev = 3,
                    en = "Script disguised as ." .. ext, de = "Skript getarnt als ." .. ext }
            end
        end
    end
    local level = "clean"
    for _, f in ipairs(findings) do
        local l = f.sev >= 3 and "suspicious" or "notice"
        level = Core.maxLevel(level, l)
    end
    return findings, level
end

-- Incremental, bounded folder walker: call next() repeatedly; it returns
-- (path, name, mode, size) or nil when done.
function Core.newWalker(roots, options)
    options = options or {}
    local max_depth = options.max_depth or 5
    local max_entries = options.max_entries or 8000
    local skip = options.skip
    local stack, seen = {}, 0
    for i = #roots, 1, -1 do stack[#stack + 1] = { path = roots[i], depth = 0 } end
    local current
    local walker = { entries = 0, truncated = false }
    function walker.next()
        while true do
            if not current then
                local top = table.remove(stack)
                if not top then return nil end
                if lfs then
                    local ok, iterator, dirobj = pcall(lfs.dir, top.path)
                    if ok and iterator then
                        current = { path = top.path, depth = top.depth, iterator = iterator, dirobj = dirobj }
                    end
                end
            end
            if current then
                local name = current.iterator(current.dirobj)
                if not name then
                    current = nil
                elseif name ~= "." and name ~= ".." then
                    local path = current.path .. "/" .. name
                    local mode = attr(path, "mode")
                    if mode == "directory" then
                        if current.depth < max_depth and not (skip and skip(path, name, true)) then
                            stack[#stack + 1] = { path = path, depth = current.depth + 1 }
                        end
                    elseif mode == "file" then
                        if not (skip and skip(path, name, false)) then
                            seen = seen + 1
                            walker.entries = seen
                            if seen > max_entries then
                                walker.truncated = true
                                stack = {}
                                current = nil
                                return nil
                            end
                            return path, name, mode, attr(path, "size") or 0
                        end
                    end
                end
            end
        end
    end
    return walker
end

return Core
