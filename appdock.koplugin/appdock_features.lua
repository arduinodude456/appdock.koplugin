--[[--
AppDock "Funktionen" / "Features" (Settings category).

Three optional features, all off by default:

  * Shelf   - a first homescreen page that looks like a bookcase with two
              rows of covers: "Recently read" and "Featured".
  * Focus   - hides games and YouTube everywhere AppDock lists apps and keeps
              notification toasts from interrupting reading.
  * Pet     - settings for the reading pet (see appdock_pet.lua).

Settings live in settings.features = { shelf = {enabled}, focus = {enabled},
pet = {...} }. Covers come from KOReader's reading history and, when the
CoverBrowser plugin is active, from its cover cache; otherwise a drawn
placeholder cover with the file name is shown.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Color = require("appdock_color")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")

local Screen = Device.screen
local function scale(n) return Screen:scaleBySize(n) end

local pet_ok, Pet = pcall(require, "appdock_pet")
if not pet_ok then Pet = nil end

local Features = {}

---------------------------------------------------------------------------
-- Text (German / English)
---------------------------------------------------------------------------

local STRINGS = {
    en = {
        cat_title = "Features", cat_sub = "Shelf, focus mode, pet",
        sec_home = "Homescreen", sec_focus = "Focus", sec_pet = "Pet",
        shelf_title = "Enable shelf",
        shelf_on = "First homescreen page shows a bookcase · swipe right",
        shelf_off = "Off · no shelf page",
        focus_title = "Focus mode",
        focus_on = "Games and YouTube hidden · no notification pop-ups",
        focus_off = "Off · everything visible",
        pet_title = "Reading pet",
        pet_on = "%s the %s · level %d",
        pet_off = "Off · a companion that follows your reading",
        pet_species_title = "Animal", pet_species_sub = "Currently: %s",
        pet_place_title = "Show pet", pet_name_title = "Name",
        pet_name_sub = "%s · tap to rename",
        pet_status_title = "How is my pet?", pet_status_sub = "Mood, level, reading streak",
        place_home = "On the homescreen",
        place_dreader = "Homescreen + book in DReader",
        place_everywhere = "Everywhere",
        pick_species = "Choose an animal", pick_place = "Where should the pet appear?",
        name_dialog = "Name your pet", save = "Save", cancel = "Cancel",
        shelf_recent = "Recently read", shelf_featured = "Featured", shelf_continue = "Continue reading",
        stats_title = "Reading stats view", stats_sub = "Home screen card: %s", pick_stats = "Reading stats view",
        stats_text = "Text", stats_bars = "Bars (7 days)", stats_ring = "Ring (daily goal)",
        shelf_empty = "No books yet. Open a book and it appears here.",
    },
    de = {
        cat_title = "Funktionen", cat_sub = "Regal, Fokus-Modus, Haustier",
        sec_home = "Homescreen", sec_focus = "Fokus", sec_pet = "Haustier",
        shelf_title = "Regal aktivieren",
        shelf_on = "1. Homescreen-Seite zeigt ein Bücherregal · nach rechts wischen",
        shelf_off = "Aus · keine Regal-Seite",
        focus_title = "Fokus-Modus",
        focus_on = "Spiele und YouTube ausgeblendet · keine Benachrichtigungs-Pop-ups",
        focus_off = "Aus · alles sichtbar",
        pet_title = "Lese-Haustier",
        pet_on = "%s (%s) · Level %d",
        pet_off = "Aus · ein Begleiter, der deine Lesezeit verfolgt",
        pet_species_title = "Tierart", pet_species_sub = "Aktuell: %s",
        pet_place_title = "Anzeigeort", pet_name_title = "Name",
        pet_name_sub = "%s · zum Umbenennen tippen",
        pet_status_title = "Wie geht es meinem Tier?", pet_status_sub = "Stimmung, Level, Lese-Serie",
        place_home = "Auf dem Homescreen",
        place_dreader = "Homescreen + Buch in DReader",
        place_everywhere = "Überall",
        pick_species = "Tierart wählen", pick_place = "Wo soll das Tier erscheinen?",
        name_dialog = "Gib deinem Tier einen Namen", save = "Speichern", cancel = "Abbrechen",
        shelf_recent = "Zuletzt gelesen", shelf_featured = "Empfohlen", shelf_continue = "Weiterlesen",
        stats_title = "Lesestatistik-Ansicht", stats_sub = "Karte auf dem Homescreen: %s", pick_stats = "Lesestatistik-Ansicht",
        stats_text = "Text", stats_bars = "Balken (7 Tage)", stats_ring = "Ring (Tagesziel)",
        shelf_empty = "Noch keine Bücher. Öffne ein Buch, dann erscheint es hier.",
    },
}

function Features.t(appdock, key, ...)
    local settings = appdock and appdock.settings or {}
    local tbl = STRINGS[settings.language == "de" and "de" or "en"]
    local text = tbl[key]
    if text == nil then text = STRINGS.en[key] end
    if text == nil then return key end
    if select("#", ...) > 0 then return string.format(text, ...) end
    return text
end

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

local function save(appdock)
    if appdock and type(appdock._saveSettings) == "function" then pcall(appdock._saveSettings, appdock) end
end

function Features.config(appdock)
    local settings = appdock.settings
    settings.features = type(settings.features) == "table" and settings.features or {}
    local features = settings.features
    features.shelf = type(features.shelf) == "table" and features.shelf or {}
    features.shelf.enabled = features.shelf.enabled == true
    features.focus = type(features.focus) == "table" and features.focus or {}
    features.focus.enabled = features.focus.enabled == true
    return features
end

function Features.isShelfEnabled(appdock)
    return appdock ~= nil and appdock.settings ~= nil
        and Features.config(appdock).shelf.enabled == true
        and not (appdock.isSimpleModeEnabled and appdock:isSimpleModeEnabled("homescreen"))
end

function Features.isFocusEnabled(appdock)
    return appdock ~= nil and appdock.settings ~= nil and Features.config(appdock).focus.enabled == true
end

--- Apps that focus mode hides: YouTube (all three DApps), Reddit and games.
local BLOCKED_IDS = {
    youtube = true, youtube_shorts = true, youtube_music = true, reddit = true, doom = true,
}

function Features.isFocusBlocked(appdock, app)
    if not Features.isFocusEnabled(appdock) or type(app) ~= "table" then return false end
    if app.kind == "game" then return true end
    local id = type(app.id) == "string" and app.id:match("^dapp:(.+)$") or nil
    if id then
        if BLOCKED_IDS[id] then return true end
        local installed = appdock.settings.store and appdock.settings.store.installed or {}
        local record = installed[id]
        if type(record) == "table" then
            if record.is_game == true then return true end
            local source = type(record.source_path) == "string" and record.source_path:lower() or ""
            if source:match("^games/") or source:find("/games/", 1, true) then return true end
        end
    end
    local title = type(app.title) == "string" and app.title:lower() or ""
    return title:find("youtube", 1, true) ~= nil
end

function Features.setShelfEnabled(appdock, enabled)
    Features.config(appdock).shelf.enabled = enabled == true
    local home = appdock._home_screen
    if home then home.shelf_view = false end
    save(appdock)
end

--- Turning focus mode on also closes open games/YouTube instances.
function Features.setFocusEnabled(appdock, enabled)
    Features.config(appdock).focus.enabled = enabled == true
    if enabled and appdock.dapp_manager and appdock.dapp_manager.getOpenApps then
        local manager = appdock.dapp_manager
        for _, open_app in ipairs(manager:getOpenApps()) do
            local definition = manager.definitions[open_app.id] or (manager.plugin_definitions and manager.plugin_definitions[open_app.id])
            local app = { id = "dapp:" .. open_app.id, title = definition and definition.title or open_app.title or open_app.id }
            if Features.isFocusBlocked(appdock, app) then pcall(manager.closeDApp, manager, open_app.id) end
        end
    end
    save(appdock)
end

---------------------------------------------------------------------------
-- Dialogs and settings rows
---------------------------------------------------------------------------

local function choiceDialog(appdock, title, options, on_pick)
    -- Inside Settings the choice opens as its own settings page.
    local manager = appdock and appdock.dapp_manager
    if manager and manager.showChoicePage and manager:showChoicePage(title, options, on_pick) then return end
    local ok, Dialogs = pcall(require, "appdock_dialogs")
    local ButtonDialog = ok and Dialogs.ButtonDialog or require("ui/widget/buttondialog")
    local dialog
    local rows = {}
    for _, option in ipairs(options) do
        rows[#rows + 1] = { { radio = true, checked = option.checked == true, text = option.text, callback = function()
            UIManager:close(dialog)
            on_pick(option.id)
        end } }
    end
    dialog = ButtonDialog:new{ title = title, buttons = rows }
    UIManager:show(dialog)
end

local function nameDialog(appdock, on_done)
    local ok, Dialogs = pcall(require, "appdock_dialogs")
    local InputDialog = ok and Dialogs.InputDialog or require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = Features.t(appdock, "name_dialog"),
        input = Pet and Pet.config(appdock).name or "",
        buttons = { {
            { text = Features.t(appdock, "cancel"), callback = function() UIManager:close(dialog) end },
            { text = Features.t(appdock, "save"), is_enter_default = true, callback = function()
                local value = dialog:getInputText()
                UIManager:close(dialog)
                on_done(value)
            end },
        } },
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then dialog:onShowKeyboard() end
end

function Features.settingsRows(appdock, context)
    local t = function(key, ...) return Features.t(appdock, key, ...) end
    local function rebuild() if context and context.requestRebuild then context.requestRebuild("ui") end end
    local cfg = Features.config(appdock)
    local rows = {
        { section = t("sec_home"), title = t("shelf_title"), icon = "reading",
            subtitle = cfg.shelf.enabled and t("shelf_on") or t("shelf_off"),
            enabled = cfg.shelf.enabled,
            callback = function()
                Features.setShelfEnabled(appdock, not cfg.shelf.enabled)
                rebuild()
            end },
        { section = t("sec_focus"), title = t("focus_title"), icon = "timer",
            subtitle = cfg.focus.enabled and t("focus_on") or t("focus_off"),
            enabled = cfg.focus.enabled,
            callback = function()
                Features.setFocusEnabled(appdock, not cfg.focus.enabled)
                rebuild()
            end },
    }
    do
        local okr, ReadStats = pcall(require, "appdock_readstats")
        if okr and ReadStats then
            local current = ReadStats.mode(appdock)
            rows[#rows + 1] = { section = t("sec_home"), title = t("stats_title"), icon = "reading",
                subtitle = t("stats_sub", t("stats_" .. current)), show_state = false,
                callback = function()
                    local options = {}
                    for _, id in ipairs(ReadStats.MODES) do
                        options[#options + 1] = { id = id, text = t("stats_" .. id), checked = id == current }
                    end
                    choiceDialog(appdock, t("pick_stats"), options, function(id) ReadStats.setMode(appdock, id); rebuild() end)
                end }
        end
    end
    if not Pet then return rows end

    local pet = Pet.config(appdock)
    local status = pet.enabled and Pet.status(appdock) or nil
    rows[#rows + 1] = { section = t("sec_pet"), title = t("pet_title"), icon = "bookmark",
        subtitle = pet.enabled and t("pet_on", Pet.displayName(appdock), Pet.t(appdock, pet.species), status.level) or t("pet_off"),
        enabled = pet.enabled,
        callback = function()
            Pet.setEnabled(appdock, not pet.enabled)
            rebuild()
        end }
    if pet.enabled then
        rows[#rows + 1] = { section = t("sec_pet"), title = t("pet_species_title"), icon = "bookmark",
            subtitle = t("pet_species_sub", Pet.t(appdock, pet.species)), show_state = false,
            callback = function()
                local options = {}
                for _, id in ipairs(Pet.SPECIES) do options[#options + 1] = { id = id, text = Pet.t(appdock, id), checked = id == pet.species } end
                choiceDialog(appdock, t("pick_species"), options, function(id) Pet.setSpecies(appdock, id); rebuild() end)
            end }
        rows[#rows + 1] = { section = t("sec_pet"), title = t("pet_place_title"), icon = "bookmark",
            subtitle = t("place_" .. pet.place), show_state = false,
            callback = function()
                local options = {}
                for _, id in ipairs(Pet.PLACES) do options[#options + 1] = { id = id, text = t("place_" .. id), checked = id == pet.place } end
                choiceDialog(appdock, t("pick_place"), options, function(id) Pet.setPlace(appdock, id); rebuild() end)
            end }
        rows[#rows + 1] = { section = t("sec_pet"), title = t("pet_name_title"), icon = "bookmark",
            subtitle = t("pet_name_sub", Pet.displayName(appdock)), show_state = false,
            callback = function()
                nameDialog(appdock, function(value) Pet.setName(appdock, value); rebuild() end)
            end }
        rows[#rows + 1] = { section = t("sec_pet"), title = t("pet_status_title"), icon = "bookmark",
            subtitle = t("pet_status_sub"), show_state = false,
            callback = function() Pet.showStatus(appdock) end }
    end
    return rows
end

---------------------------------------------------------------------------
-- Shelf data: covers from reading history / CoverBrowser cache
---------------------------------------------------------------------------

local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
if not lfs_ok then lfs_ok, lfs = pcall(require, "lfs") end

local BOOK_EXT = { epub = true, pdf = true, mobi = true, azw3 = true, fb2 = true, cbz = true, djvu = true, txt = true, html = true, htm = true }

local function fileExists(path)
    return lfs_ok and lfs and type(path) == "string" and lfs.attributes(path, "mode") == "file"
end

local function bookTitle(path)
    return (path:match("([^/]+)%.[^./]+$") or path):gsub("[_%.]+", " ")
end

local function percentFinished(path)
    local ok, value = pcall(function()
        local DocSettings = require("docsettings")
        if DocSettings.hasSidecarFile and not DocSettings:hasSidecarFile(path) then return nil end
        local doc = DocSettings:open(path)
        local percent = doc:readSetting("percent_finished")
        if doc.close then doc:close() end
        return percent
    end)
    return ok and tonumber(value) or nil
end

--- Books downloaded with DLib (newest first): { file, title, cover }.
-- DLib keeps them in the settings key "appdock_dlib_v1" (recents).
local function dlibBooks()
    local books = {}
    local ok = pcall(function()
        local raw = G_reader_settings and G_reader_settings:readSetting("appdock_dlib_v1")
        if type(raw) ~= "table" or type(raw.recents) ~= "table" then return end
        for _, r in ipairs(raw.recents) do
            if type(r) == "table" and fileExists(r.path) then
                local title = type(r.title) == "string" and r.title ~= "" and r.title or bookTitle(r.path)
                books[#books + 1] = {
                    file = r.path, title = title,
                    cover = (type(r.cover) == "string" and fileExists(r.cover)) and r.cover or nil,
                }
            end
        end
    end)
    if not ok then return {} end
    return books
end

--- { recent = { {file,title,progress}, ... }, featured = { ... } }
function Features.shelfData(slots)
    local recent, featured, seen = {}, {}, {}
    local history = {}
    local ok, ReadHistory = pcall(require, "readhistory")
    if ok and ReadHistory and type(ReadHistory.hist) == "table" then
        for _, item in ipairs(ReadHistory.hist) do
            if type(item) == "table" and fileExists(item.file) and not seen[item.file] then
                seen[item.file] = true
                history[#history + 1] = { file = item.file, title = bookTitle(item.file) }
            end
        end
    end
    for index = 1, math.min(slots, #history) do
        local book = history[index]
        book.progress = percentFinished(book.file)
        recent[#recent + 1] = book
    end
    -- Books downloaded with DLib come first on the second shelf (unless they
    -- already stand on the first one); the rest of the history follows.
    local on_shelf = {}
    for _, book in ipairs(recent) do on_shelf[book.file] = true end
    for _, book in ipairs(dlibBooks()) do
        if #featured >= slots then break end
        if not on_shelf[book.file] then
            on_shelf[book.file] = true
            seen[book.file] = true
            book.progress = percentFinished(book.file)
            featured[#featured + 1] = book
        end
    end
    -- Featured: unfinished books first (most advanced first), then the rest of
    -- the history, then books next to the latest one.
    local pool = {}
    for index = slots + 1, #history do
        local book = history[index]
        if on_shelf[book.file] then book = nil end
        if book then
        book.progress = percentFinished(book.file)
        pool[#pool + 1] = book
        end
    end
    local function unfinished(book) return book.progress and book.progress > 0 and book.progress < 0.98 end
    table.sort(pool, function(a, b)
        local ua, ub = unfinished(a) and 1 or 0, unfinished(b) and 1 or 0
        if ua ~= ub then return ua > ub end
        return (a.progress or 0) > (b.progress or 0)
    end)
    for _, book in ipairs(pool) do
        if #featured < slots then featured[#featured + 1] = book end
    end
    if #featured < slots and history[1] and lfs_ok and lfs then
        local dir = history[1].file:match("^(.*)/[^/]+$")
        local names = {}
        if dir and lfs.attributes(dir, "mode") == "directory" then
            for name in lfs.dir(dir) do
                local ext = name:lower():match("%.([a-z0-9]+)$")
                if ext and BOOK_EXT[ext] then names[#names + 1] = name end
            end
        end
        table.sort(names)
        for _, name in ipairs(names) do
            local path = dir .. "/" .. name
            if #featured >= slots then break end
            if not seen[path] then
                seen[path] = true
                featured[#featured + 1] = { file = path, title = bookTitle(path) }
            end
        end
    end
    if #featured < slots and lfs_ok and lfs then
        local home_dir = G_reader_settings and G_reader_settings.readSetting and G_reader_settings:readSetting("home_dir")
        local function scan(dir, depth)
            if #featured >= slots or depth > 2 or lfs.attributes(dir, "mode") ~= "directory" then return end
            local subdirs = {}
            for name in lfs.dir(dir) do
                if name:sub(1, 1) ~= "." then
                    local path = dir .. "/" .. name
                    local mode = lfs.attributes(path, "mode")
                    local ext = name:lower():match("%.([a-z0-9]+)$")
                    if mode == "file" and ext and BOOK_EXT[ext] and not seen[path] and #featured < slots then
                        seen[path] = true
                        featured[#featured + 1] = { file = path, title = bookTitle(path) }
                    elseif mode == "directory" then subdirs[#subdirs + 1] = path end
                end
            end
            table.sort(subdirs)
            for _, sub in ipairs(subdirs) do scan(sub, depth + 1) end
        end
        if type(home_dir) == "string" then pcall(scan, home_dir, 0) end
    end
    return { recent = recent, featured = featured }
end

---------------------------------------------------------------------------
-- Drawing
---------------------------------------------------------------------------

local COLORED = false
-- Color on color screens (colorFromString), luminance gray otherwise.
local function rgb(r, g, b)
    return Color.make(r, g, b, COLORED)
end
local function fill(bb, x, y, w, h, color)
    Color.paintRect(bb, x, y, w, h, color, COLORED)
end
local function frame(bb, x, y, w, h, t, color)
    Color.paintBorder(bb, x, y, w, h, t, color, COLORED)
end

Features._covers = {}
Features._cover_order = {}

local function freeCover(key)
    local bb = Features._covers[key]
    if bb and bb ~= false and bb.free then pcall(bb.free, bb) end
    Features._covers[key] = nil
end

--- A cover scaled to fit `w` x `h`, or nil (cached; at most 16 kept).
local function scaledCover(file, w, h)
    local key = file .. "|" .. w .. "x" .. h
    local cached = Features._covers[key]
    if cached ~= nil then return cached or nil end
    local result = false
    pcall(function()
        local BookInfoManager = require("bookinfomanager")
        local info = BookInfoManager:getBookInfo(file, true)
        if info and info.has_cover and info.cover_bb and info.cover_w and info.cover_h then
            local factor = math.min(w / info.cover_w, h / info.cover_h)
            local sw, sh = math.max(1, math.floor(info.cover_w * factor)), math.max(1, math.floor(info.cover_h * factor))
            local RenderImage = require("ui/renderimage")
            result = RenderImage:scaleBlitBuffer(info.cover_bb, sw, sh) or false
        end
    end)
    if not result then
        pcall(function()
            local FMBookInfo = require("apps/filemanager/filemanagerbookinfo")
            local src = FMBookInfo:getCoverImage(nil, file)
            if not src then return end
            local factor = math.min(w / src:getWidth(), h / src:getHeight())
            result = require("ui/renderimage"):scaleBlitBuffer(src,
                math.max(1, math.floor(src:getWidth() * factor)), math.max(1, math.floor(src:getHeight() * factor)), true) or false
        end)
    end
    Features._covers[key] = result
    Features._cover_order[#Features._cover_order + 1] = key
    while #Features._cover_order > 40 do freeCover(table.remove(Features._cover_order, 1)) end
    return result or nil
end

--- A cover from a plain image file (DLib's downloaded cover), scaled to fit.
local function scaledImageFile(path, w, h)
    local key = "img|" .. path .. "|" .. w .. "x" .. h
    local cached = Features._covers[key]
    if cached ~= nil then return cached or nil end
    local result = false
    pcall(function()
        local RenderImage = require("ui/renderimage")
        local bb = RenderImage:renderImageFile(path, false)
        if bb then
            local factor = math.min(w / bb:getWidth(), h / bb:getHeight())
            local sw, sh = math.max(1, math.floor(bb:getWidth() * factor)), math.max(1, math.floor(bb:getHeight() * factor))
            result = RenderImage:scaleBlitBuffer(bb, sw, sh, true) or false
        end
    end)
    Features._covers[key] = result
    Features._cover_order[#Features._cover_order + 1] = key
    while #Features._cover_order > 40 do freeCover(table.remove(Features._cover_order, 1)) end
    return result or nil
end

local function hashShade(text)
    local sum = 0
    for index = 1, #text do sum = (sum * 31 + text:byte(index)) % 9973 end
    return sum
end

-- Pixel-art wood: a board with light top edge, shadow and grain dashes.
local function board(bb, x, y, w, h, u, upright)
    fill(bb, x, y, w, h, rgb(146, 96, 54))
    local long, short = upright and h or w, upright and w or h
    local function r(a, b, al, bl, c)
        if upright then fill(bb, x + b, y + a, bl, al, c) else fill(bb, x + a, y + b, al, bl, c) end
    end
    r(0, 0, long, u, rgb(198, 142, 86))
    r(0, short - u, long, u, rgb(92, 56, 32))
    local i = 0
    for a = u * 3, long - u * 9, u * 11 do
        i = i + 1
        local b = u * (1 + (i * 3) % math.max(1, math.floor(short / u) - 2))
        r(a, b, u * (3 + i % 4), u, rgb(118, 74, 42))
        if i % 5 == 0 then r(a + u * 6, b, u * 2, u, rgb(78, 46, 28)) end
    end
end

local SPINES = { { 150, 52, 48 }, { 46, 80, 122 }, { 66, 108, 70 }, { 176, 126, 52 }, { 100, 62, 102 },
    { 44, 108, 112 }, { 196, 172, 134 }, { 118, 66, 44 } }

local function spine(bb, x, floor_y, w, h, seed, u)
    local c = SPINES[seed % #SPINES + 1]
    local y = floor_y - h
    fill(bb, x, y, w, h, rgb(36, 22, 16))
    fill(bb, x + u, y + u, w - 2 * u, h - u, rgb(c[1], c[2], c[3]))
    fill(bb, x + u, y + u, u, h - u, rgb(math.min(255, c[1] + 45), math.min(255, c[2] + 45), math.min(255, c[3] + 45)))
    local gold = rgb(232, 194, 100)
    fill(bb, x + u, y + 3 * u, w - 2 * u, u, gold)
    fill(bb, x + u, floor_y - 4 * u, w - 2 * u, u, gold)
    if seed % 3 == 0 then fill(bb, x + u, y + 6 * u, w - 2 * u, 4 * u, rgb(238, 226, 196))
    elseif seed % 3 == 1 then fill(bb, x + math.floor(w / 2) - u, y + math.floor(h / 2), 2 * u, 2 * u, gold) end
end

-- Things that stand between the books; each returns the width it used.
local function decor(bb, kind, x, floor_y, u, room, max_h)
    local function r(gx, gy, gw, gh, cr, cg, cb) fill(bb, x + gx * u, floor_y - gy * u, gw * u, gh * u, rgb(cr, cg, cb)) end
    if kind == 0 and room >= 14 * u and max_h >= 18 * u then -- potted plant
        r(3, 7, 8, 7, 188, 100, 62); r(2, 8, 10, 2, 214, 128, 82)
        r(4, 14, 6, 6, 96, 160, 80); r(1, 12, 4, 4, 58, 112, 60); r(9, 13, 4, 4, 58, 112, 60); r(6, 17, 3, 3, 96, 160, 80)
        return 14 * u
    elseif kind == 1 and room >= 17 * u then -- lying stack
        for i, b in ipairs({ { 0, 16, 2 }, { 1, 13, 4 }, { 2, 14, 1 } }) do
            local c = SPINES[b[3]]
            r(b[1], i * 4, b[2], 4, 36, 22, 16); r(b[1] + 1, i * 4 - 1, b[2] - 2, 2, c[1], c[2], c[3])
            r(b[1] + b[2] - 3, i * 4 - 1, 2, 2, 238, 226, 196); r(b[1] + 3, i * 4 - 1, 1, 2, 232, 194, 100)
        end
        return 17 * u
    elseif kind == 2 and room >= 9 * u and max_h >= 16 * u then -- candle
        r(1, 2, 7, 2, 232, 194, 100); r(3, 10, 3, 8, 244, 236, 214); r(4, 11, 1, 1, 36, 22, 16)
        r(3, 14, 3, 3, 255, 170, 50); r(4, 15, 1, 1, 255, 170, 50); r(4, 13, 1, 2, 255, 232, 120)
        return 9 * u
    elseif kind == 3 and room >= 14 * u then -- leaning book
        local steps = math.min(12, math.floor(max_h / (u * 2)))
        for i = 0, steps - 1 do
            local gx = math.floor((steps - 1 - i) * .6)
            r(gx, i * 2 + 2, 5, 2, 36, 22, 16); r(gx + 1, i * 2 + 2, 3, 2, 150, 52, 48)
            if i == 2 or i == steps - 3 then r(gx + 1, i * 2 + 2, 3, 1, 232, 194, 100) end
        end
        return 14 * u
    elseif kind == 4 and room >= 18 * u and max_h >= 20 * u then -- black cat behind a stack
        r(1, 3, 15, 3, 48, 84, 128); r(2, 6, 13, 3, 190, 138, 56); r(1, 9, 14, 3, 164, 52, 48)
        r(12, 9, 2, 3, 238, 226, 196)
        r(5, 16, 8, 7, 34, 28, 40); r(5, 19, 2, 3, 34, 28, 40); r(11, 19, 2, 3, 34, 28, 40)
        r(6, 14, 2, 2, 250, 220, 80); r(10, 14, 2, 2, 250, 220, 80); r(4, 10, 2, 2, 34, 28, 40); r(12, 10, 2, 2, 34, 28, 40)
        r(16, 11, 2, 8, 34, 28, 40)
        return 18 * u
    elseif kind == 5 and room >= 11 * u and max_h >= 16 * u then -- dragon egg on a stand
        r(2, 2, 7, 2, 108, 62, 36); r(2, 9, 7, 7, 150, 52, 74); r(3, 12, 5, 3, 150, 52, 74); r(4, 14, 3, 3, 150, 52, 74)
        r(3, 7, 2, 2, 232, 194, 100); r(6, 9, 2, 1, 232, 194, 100); r(4, 11, 1, 1, 232, 194, 100)
        return 11 * u
    elseif kind == 6 and room >= 11 * u and max_h >= 16 * u then -- goblet
        r(2, 2, 7, 2, 196, 148, 60); r(5, 7, 1, 5, 232, 194, 100); r(3, 9, 5, 2, 232, 194, 100)
        r(2, 15, 7, 6, 232, 194, 100); r(3, 14, 2, 4, 255, 232, 150); r(5, 12, 1, 2, 160, 40, 60)
        return 11 * u
    end
    return 0
end

-- A spine with the title running up it (text drawn flat, then turned).
local function titledSpine(bb, x, floor_y, w, h, book, seed)
    local c = SPINES[seed % #SPINES + 1]
    local y = floor_y - h
    local face_color = rgb(c[1], c[2], c[3])
    fill(bb, x, y, w, h, rgb(36, 22, 16))
    fill(bb, x + 2, y + 2, w - 4, h - 2, face_color)
    fill(bb, x + 2, y + scale(5), w - 4, scale(2), rgb(232, 194, 100))
    fill(bb, x + 2, floor_y - scale(7), w - 4, scale(2), rgb(232, 194, 100))
    pcall(function()
        local len, thick = h - scale(18), w - 4
        local tmp = Blitbuffer.new(len, thick, bb:getType())
        Color.paintRect(tmp, 0, 0, len, thick, face_color, COLORED)
        local label = require("ui/widget/textwidget"):new{ text = tostring(book.title), padding = 0,
            face = Font:getFace("cfont", 11), fgcolor = Blitbuffer.COLOR_WHITE, max_width = len }
        label:paintTo(tmp, 0, math.max(0, math.floor((thick - label:getSize().h) / 2)))
        label:free()
        local turned = tmp:rotatedCopy(90)
        bb:blitFrom(turned, x + 2, y + scale(9), 0, 0, turned:getWidth(), turned:getHeight())
        turned:free()
        tmp:free()
    end)
end

-- A spine resting against the book to its left: top at x, foot pushed out.
local function leaningSpine(bb, x, floor_y, w, h, lean, seed, u)
    local c = SPINES[seed % #SPINES + 1]
    local n = math.max(2, math.floor(h / u))
    for k = 0, n - 1 do
        local sx = x + lean - math.floor(lean * k / (n - 1))
        local sy = floor_y - (k + 1) * u
        fill(bb, sx, sy, w, u, rgb(36, 22, 16))
        if k < n - 1 then
            local band = k == 3 or k == n - 4
            fill(bb, sx + u, sy, w - 2 * u, u, band and rgb(232, 194, 100) or rgb(c[1], c[2], c[3]))
        end
    end
end

local function libraryBooks()
    local out = {}
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    local dir = G_reader_settings and G_reader_settings:readSetting("home_dir")
    if not ok or type(dir) ~= "string" then return out end
    local function scan(path, depth)
        if #out >= 200 or lfs.attributes(path, "mode") ~= "directory" then return end
        for name in lfs.dir(path) do
            if name:sub(1, 1) ~= "." and #out < 200 then
                local full = path .. "/" .. name
                local ext = name:lower():match("%.([a-z0-9]+)$")
                if lfs.attributes(full, "mode") == "directory" then
                    if depth < 2 then scan(full, depth + 1) end
                elseif ext and ({ epub = 1, pdf = 1, mobi = 1, azw3 = 1, fb2 = 1, cbz = 1, djvu = 1 })[ext] then
                    out[#out + 1] = { file = full, title = (name:gsub("%.[^.]+$", "")) }
                end
            end
        end
    end
    pcall(scan, dir, 0)
    table.sort(out, function(a, b) return a.title:lower() < b.title:lower() end)
    return out
end

local TABS = { { "recent", "Zuletzt", "Recent" }, { "series", "Serien", "Series" }, { "unread", "Ungelesen", "Unread" } }

local function tabBooks(tab, data)
    if tab == "recent" then
        local out, seen = {}, {}
        for _, list in ipairs({ data.recent, data.featured }) do
            for _, b in ipairs(list) do if not seen[b.file] then seen[b.file] = true; out[#out + 1] = b end end
        end
        return out
    end
    local out = {}
    if tab == "unread" then
        local ok, DocSettings = pcall(require, "docsettings")
        for _, b in ipairs(libraryBooks()) do
            if not (ok and DocSettings:hasSidecarFile(b.file)) then out[#out + 1] = b end
        end
        return out
    end
    local ok, Info = pcall(require, "bookinfomanager")
    for _, b in ipairs(libraryBooks()) do
        local got, info = pcall(function() return ok and Info:getBookInfo(b.file, false) end)
        if got and info and info.series then
            b.series, b.index = info.series, tonumber(info.series_index) or 0
            out[#out + 1] = b
        end
    end
    table.sort(out, function(a, b) if a.series ~= b.series then return a.series < b.series end return a.index < b.index end)
    return out
end

function Features.hasCover(book, w, h)
    return (scaledCover(book.file, w, h) or (book.cover and scaledImageFile(book.cover, w, h))) ~= nil
end

local ShelfView = InputContainer:extend{
    appdock = nil, home = nil, width = 0, height = 0,
}

function ShelfView:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = { TapShelf = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    self.slots = {}
    local margin = scale(22)
    self.book_w = math.max(scale(64), math.min(scale(96), math.floor((self.width - 2 * margin - 3 * scale(12)) / 4)))
    self.book_h = math.floor(self.book_w * 1.45)
    self.columns = 30
    self.data = Features.shelfData(self.columns)
    self.margin = margin
    -- The book the "Continue reading" button opens: the open one, else the latest.
    self.current = nil
    local rs_ok, ReadStats = pcall(require, "appdock_readstats")
    if rs_ok and ReadStats and ReadStats.currentBook then
        local ok, book = pcall(ReadStats.currentBook, self.appdock)
        if ok then self.current = book end
    end
    if not self.current and self.data.recent[1] then self.current = self.data.recent[1] end
    self.pets, self.frame, self.speaker = {}, 0, 1
end

local function drawBook(bb, x, y, w, h, book, title_cache, appdock)
    local cover = scaledCover(book.file, w, h) or (book.cover and scaledImageFile(book.cover, w, h))
    local draw_w, draw_h = w, h
    if cover then
        draw_w, draw_h = cover:getWidth(), cover:getHeight()
        local ox = x + math.floor((w - draw_w) / 2)
        bb:blitFrom(cover, ox, y + h - draw_h, 0, 0, draw_w, draw_h)
        frame(bb, ox, y + h - draw_h, draw_w, draw_h, 1, rgb(0, 0, 0))
        x = ox
    else
        local shade = hashShade(book.title)
        local base = rgb(60 + shade % 70, 50 + math.floor(shade / 7) % 70, 55 + math.floor(shade / 13) % 70)
        fill(bb, x, y, w, h, base)
        frame(bb, x, y, w, h, 1, rgb(0, 0, 0))
        fill(bb, x, y, scale(5), h, rgb(60, 50, 45))
        -- Title is painted straight onto the cover, no white text box behind it.
        local ok_rt, RenderText = pcall(require, "ui/rendertext")
        if ok_rt and RenderText then
            local lines = title_cache[book.file]
            local face = Font:getFace("cfont", scale(10))
            local max_w = w - scale(16)
            if not lines then
                lines = {}
                local line = ""
                for word in tostring(book.title):gmatch("%S+") do
                    local try = line == "" and word or (line .. " " .. word)
                    local fits = pcall(function()
                        if RenderText:sizeUtf8Text(0, max_w, face, try, true, false).x > max_w then error("wide") end
                    end)
                    if fits or line == "" then line = try
                    else lines[#lines + 1] = line; line = word end
                end
                if line ~= "" then lines[#lines + 1] = line end
                title_cache[book.file] = lines
            end
            local line_h = scale(13)
            local max_lines = math.max(1, math.floor((h - scale(24)) / line_h))
            local shown = math.min(#lines, max_lines)
            local top = y + math.max(scale(10), math.floor((h - shown * line_h) / 2))
            for i = 1, shown do
                local text = lines[i]
                local cut = i == shown and #lines > shown
                local function too_wide(str)
                    local tw = 0
                    pcall(function() tw = RenderText:sizeUtf8Text(0, w * 4, face, str, true, true).x end)
                    return tw > max_w
                end
                while #text > 1 and too_wide(cut and (text .. "…") or text) do
                    text = text:sub(1, -2)
                    while #text > 0 and text:byte(-1) >= 0x80 do text = text:sub(1, -2) end
                    cut = true
                end
                if cut then text = text .. "…" end
                local text_w = 0
                pcall(function() text_w = RenderText:sizeUtf8Text(0, w, face, text, true, true).x end)
                local tx = x + scale(6) + math.max(0, math.floor((w - scale(6) - text_w) / 2))
                pcall(RenderText.renderUtf8Text, RenderText, bb, tx, top + i * line_h - scale(3), face, text, true, true, Blitbuffer.COLOR_WHITE)
            end
            -- Decorative inner frame so it reads like a book cover.
            frame(bb, x + scale(9), y + scale(5), w - scale(14), h - scale(10), 1, rgb(225, 205, 150))
        end
        draw_w = w
    end
    if book.progress and book.progress > 0 then
        local bar_y = y + h + scale(3)
        fill(bb, x, bar_y, draw_w, scale(3), rgb(204, 204, 204))
        fill(bb, x, bar_y, math.floor(draw_w * math.min(1, book.progress)), scale(3), rgb(0, 0, 0))
    end
end

function ShelfView:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local range = self.ges_events.TapShelf[1].range
    range.x, range.y, range.w, range.h = x, y, self.width, self.height
    self.slots, self.tab_rects, self.pets, self.continue_rect = {}, {}, {}, nil
    self._title_cache = self._title_cache or {}
    COLORED = Color.isColor()
    local width, height, margin = self.width, self.height, self.margin
    local u = math.max(2, scale(3))
    local de = self.appdock.settings.language == "de"
    local dark, paper, gold = rgb(36, 22, 16), rgb(255, 248, 230), rgb(232, 194, 100)
    local function text(str, tx, ty, size, max_w, color)
        local label = require("ui/widget/textwidget"):new{ text = str, padding = 0, bold = true,
            face = Font:getFace("smallinfofont", size), fgcolor = color, max_width = max_w }
        label:paintTo(bb, tx, ty)
        local w = label:getSize().w
        label:free()
        return w
    end
    -- Wall with a quiet pixel wallpaper.
    fill(bb, x, y, width, height, rgb(232, 224, 210))
    for wy = y + u * 3, y + height - u * 3, u * 9 do
        for wx = x + u * 3 + (math.floor((wy - y) / (u * 9)) % 2) * u * 5, x + width - u * 3, u * 10 do
            fill(bb, wx, wy, u, u, rgb(208, 194, 172))
        end
    end
    local case_x, case_w = x + margin - scale(10), width - 2 * margin + scale(20)
    -- The current book, large.
    local hero_y, hero_h = y + scale(10), 0
    local current = self.current
    if current and current.file then
        hero_h = scale(122)
        fill(bb, case_x, hero_y, case_w, hero_h, dark)
        fill(bb, case_x + u, hero_y + u, case_w - 2 * u, hero_h - 2 * u, paper)
        local ch = hero_h - 4 * u
        local cw = math.floor(ch / 1.45)
        drawBook(bb, case_x + 2 * u, hero_y + 2 * u, cw, ch, { file = current.file, title = current.title, cover = current.cover },
            self._title_cache, self.appdock)
        local tx = case_x + cw + 6 * u
        local tw = case_x + case_w - tx - 4 * u
        text(de and "Aktuelles Buch" or "Current book", tx, hero_y + scale(12), 12, tw, rgb(150, 92, 52))
        text(tostring(current.title or ""), tx, hero_y + scale(34), 17, tw, dark)
        local progress = math.max(0, math.min(1, tonumber(current.progress) or 0))
        local by = hero_y + hero_h - scale(38)
        fill(bb, tx, by, tw, scale(12), dark)
        fill(bb, tx + u, by + u, tw - 2 * u, scale(12) - 2 * u, rgb(220, 205, 175))
        fill(bb, tx + u, by + u, math.floor((tw - 2 * u) * progress), scale(12) - 2 * u, rgb(188, 52, 48))
        text(math.floor(progress * 100 + .5) .. " %  ›", tx, by + scale(16), 12, tw, dark)
        self.continue_rect = { x = case_x, y = hero_y, w = case_w, h = hero_h }
    end
    -- Tabs
    local tab = Features.tab or "recent"
    local tab_y, tab_h = hero_y + hero_h + scale(8), scale(30)
    local tab_w = math.floor(case_w / #TABS)
    for i, t in ipairs(TABS) do
        local tx, on = case_x + (i - 1) * tab_w, t[1] == tab
        fill(bb, tx + u, tab_y, tab_w - 2 * u, tab_h, dark)
        fill(bb, tx + 2 * u, tab_y + u, tab_w - 4 * u, tab_h - u, on and rgb(188, 52, 48) or gold)
        text(de and t[2] or t[3], tx + 4 * u, tab_y + scale(7), 13, tab_w - 8 * u, on and paper or dark)
        self.tab_rects[#self.tab_rects + 1] = { x = tx, y = tab_y, w = tab_w, h = tab_h, id = t[1] }
    end
    local case_y = tab_y + tab_h + u * 6
    local case_h = y + height - case_y - scale(22)
    -- Back panel of vertical boards.
    fill(bb, case_x, case_y, case_w, case_h, rgb(74, 48, 32))
    for bx = case_x + u * 14, case_x + case_w - u * 4, u * 14 do fill(bb, bx, case_y, u, case_h, rgb(54, 34, 22)) end
    board(bb, case_x, case_y, scale(12), case_h, u, true)
    board(bb, case_x + case_w - scale(12), case_y, scale(12), case_h, u, true)
    -- Crown moulding, stepped outwards.
    board(bb, case_x - u, case_y - u * 2, case_w + 2 * u, scale(10) + u * 2, u)
    board(bb, case_x - u * 3, case_y - u * 5, case_w + 6 * u, u * 3, u)
    fill(bb, case_x - u * 3, case_y - u * 6, case_w + 6 * u, u, rgb(36, 22, 16))
    self._books = self._books or {}
    self._books[tab] = self._books[tab] or tabBooks(tab, self.data)
    local books = self._books[tab]
    local inner_h = case_h - scale(10)
    local left, right = case_x + scale(18), case_x + case_w - scale(18)
    local n_rows = math.max(1, math.min(6, math.floor(inner_h / (self.book_h + scale(30)))))
    local row_h = math.floor(inner_h / n_rows)
    local book_h = math.min(self.book_h, row_h - scale(26))
    local book_w = math.floor(book_h / 1.45)
    -- Only books with a real cover face the reader (two per board); all the
    -- others stand as titled spines.
    local covered, titled = {}, {}
    for _, book in ipairs(books) do
        if #covered < 2 * n_rows and Features.hasCover(book, book_w, book_h) then covered[#covered + 1] = book
        else titled[#titled + 1] = book end
    end
    local spines_each = math.ceil(#titled / n_rows)
    local next_cover, next_title = 1, 1
    -- before which group of books each cover stands, different on every board
    local SPOTS = { { 1, 3 }, { 0, 2 }, { 2, 3 }, { 1, 1 } }
    for row_index = 1, n_rows do
        local row_top = case_y + scale(10) + (row_index - 1) * row_h
        local plank_y = row_top + row_h - scale(12)
        fill(bb, case_x + scale(12), row_top, case_w - scale(24), u * 2, rgb(42, 26, 18))
        board(bb, case_x + scale(12), plank_y, case_w - scale(24), scale(12), u)
        local right = right
        local pet_size = math.min(scale(58), row_h - scale(40))
        if row_index % 2 == 1 then
            right = right - pet_size - scale(10)
            self.pets[#self.pets + 1] = { x = right + scale(10), y = plank_y - pet_size, size = pet_size,
                left_side = false, row_top = row_top }
        end
        local spots = SPOTS[(row_index - 1) % #SPOTS + 1]
        local mine = {}
        for _ = 1, 2 do
            if covered[next_cover] then mine[#mine + 1] = covered[next_cover]; next_cover = next_cover + 1 end
        end
        local cursor, placed_cover, titles = left + (row_index * 3 % 4) * u * 2, 0, 0
        local seed, group, decorated = row_index * 7, 0, false
        local function cover()
            placed_cover = placed_cover + 1
            local book = mine[placed_cover]
            cursor = cursor + u
            fill(bb, cursor + u * 2, plank_y - book_h + u, book_w, book_h - u, rgb(42, 26, 18))
            drawBook(bb, cursor, plank_y - book_h, book_w, book_h, book, self._title_cache, self.appdock)
            self.slots[#self.slots + 1] = { x = cursor, y = plank_y - book_h, w = book_w, h = book_h, file = book.file }
            cursor = cursor + book_w + u * 3
        end
        while group < 12 do
            while mine[placed_cover + 1] and spots[placed_cover + 1] <= group do cover() end
            -- keep room for the covers still to come
            local limit = right - (#mine - placed_cover) * (book_w + u * 4)
            if cursor + u * 5 > limit then break end
            while titled[next_title] and titles < spines_each and cursor + scale(22) <= limit do
                local sh = math.floor(book_h * (0.84 + (next_title * 7 % 16) / 100))
                titledSpine(bb, cursor, plank_y, scale(22), sh, titled[next_title], next_title)
                self.slots[#self.slots + 1] = { x = cursor, y = plank_y - sh, w = scale(22), h = sh, file = titled[next_title].file }
                cursor, next_title, titles = cursor + scale(22), next_title + 1, titles + 1
                if titles % 3 == 0 then break end
            end
            local standing = 0
            for _ = 1, 2 + (row_index + group) % 3 do
                seed = seed + 1
                local sw = u * (5 + (seed * 5) % 4)
                if cursor + sw > limit then break end
                standing = math.floor(book_h * (0.62 + ((seed * 13) % 34) / 100) / u) * u
                spine(bb, cursor, plank_y, sw, standing, seed, u)
                cursor = cursor + sw
            end
            -- now and then one or two books slump against their neighbour
            if standing > 0 and (row_index + group) % 2 == 0 then
                for _ = 1, 1 + (seed % 3 == 0 and 1 or 0) do
                    seed = seed + 1
                    local sw, sh = u * 5, math.floor(standing * .9)
                    local lean = math.floor(sh * .28)
                    if cursor + sw + lean > limit then break end
                    leaningSpine(bb, cursor, plank_y, sw, sh, lean, seed, u)
                    cursor = cursor + sw
                    standing = sh
                end
                cursor = cursor + math.floor(standing * .28)
            end
            group = group + 1
            cursor = cursor + u * (3 + seed % 5)
            if not decorated and group == 1 + row_index % 2 then
                local used = decor(bb, ({ 4, 0, 2 })[(row_index - 1) % 3 + 1], cursor, plank_y, u,
                    right - (#mine - placed_cover) * (book_w + u * 4) - cursor, book_h)
                if used > 0 then cursor, decorated = cursor + used + u * 4, true end
            end
        end
        while mine[placed_cover + 1] and cursor + book_w <= right do cover() end
    end
    self:_paintPets(bb, x, width)
    self:_scheduleAnimation()
    board(bb, case_x - u * 2, case_y + case_h, case_w + 4 * u, scale(9), u)
    if #books == 0 then
        text(de and "Hier steht noch nichts." or "Nothing here yet.", left, case_y + scale(24), 14, right - left, paper)
    end
end

local PET_LINES = {
    en = { "Just one more page …", "Psst, it is getting exciting!", "What are we reading today?",
        "I love this shelf.", "A bookmark? Never needed one.", "Read with me?" },
    de = { "Nur noch eine Seite …", "Psst, gerade wird's spannend!", "Was lesen wir heute?",
        "Ich mag dieses Regal.", "Lesezeichen? Brauch ich nicht.", "Liest du mit?" },
}
local ANIMATION_SECONDS = 4

function ShelfView:_paintPets(bb, x, width)
    local ok, Pet = pcall(require, "appdock_pet")
    if not ok or not self.pets[1] then return end
    local lines = PET_LINES[self.appdock.settings.language == "de" and "de" or "en"]
    local mine, mine_index = "cat", 1
    pcall(function() mine = Pet.config(self.appdock).species end)
    for i, name in ipairs(Pet.SPECIES) do if name == mine then mine_index = i end end
    local speaker = (self.speaker - 1) % #self.pets + 1
    for i, pet in ipairs(self.pets) do
        local species = Pet.SPECIES[(mine_index + i - 2) % #Pet.SPECIES + 1]
        local bob = (self.frame + i) % 2 == 0 and 0 or scale(2)
        pcall(Pet.paintSprite, bb, pet.x, pet.y - bob, pet.size, species, "happy", "adult")
        -- A small open book in the paws; the turning page flips each frame.
        local bw, bh = math.floor(pet.size * .66), math.floor(pet.size * .24)
        local bx, by = pet.x + math.floor((pet.size - bw) / 2), pet.y + pet.size - bh
        fill(bb, bx, by, bw, bh, rgb(120, 60, 55))
        fill(bb, bx + scale(2), by, bw - scale(4), bh - scale(3), rgb(250, 244, 230))
        fill(bb, bx + math.floor(bw / 2), by, math.max(1, scale(1)), bh, rgb(60, 40, 30))
        local page_x = (self.frame + i) % 2 == 0 and (bx + math.floor(bw * .55)) or (bx + math.floor(bw * .2))
        fill(bb, page_x, by - scale(4), math.floor(bw * .22), scale(6), rgb(250, 244, 230))
        if i == speaker then
            local text = lines[(self.speaker - 1) % #lines + 1]
            local ok_rt, RenderText = pcall(require, "ui/rendertext")
            if ok_rt then
                local face = Font:getFace("smallinfofont", 11)
                local tw = 0
                pcall(function() tw = RenderText:sizeUtf8Text(0, width, face, text, true, false).x end)
                local w, h = tw + scale(16), scale(24)
                local left = pet.left_side and pet.x or (pet.x + pet.size - w)
                left = math.max(x + scale(24), math.min(left, x + width - scale(24) - w))
                local top = math.max(pet.row_top + scale(2), pet.y - h - scale(8))
                fill(bb, left, top, w, h, rgb(255, 255, 255))
                frame(bb, left, top, w, h, math.max(1, scale(1)), rgb(40, 28, 20))
                fill(bb, pet.x + math.floor(pet.size / 2), top + h, scale(6), scale(5), rgb(255, 255, 255))
                pcall(RenderText.renderUtf8Text, RenderText, bb, left + scale(8), top + scale(17), face, text, true, false, rgb(0, 0, 0))
            end
        end
    end
end

-- One slow timer; it ends by itself when the shelf is not on screen.
function ShelfView:_scheduleAnimation()
    if self._ticking or not self.pets[1] or self.appdock.settings.power_saving then return end
    self._ticking = true
    UIManager:scheduleIn(ANIMATION_SECONDS, function()
        self._ticking = false
        local home = self.home
        if not home or not home.shelf_view or home._shelf_widget ~= self
            or UIManager:getTopmostVisibleWidget() ~= home then return end
        self.frame = self.frame + 1
        if self.frame % 2 == 0 then self.speaker = self.speaker + 1 end
        UIManager:setDirty(home, "ui", self.dimen)
    end)
end

function ShelfView:onTapShelf(_, gesture_event)
    local pos = gesture_event and gesture_event.pos
    if not pos then return false end
    for i, pet in ipairs(self.pets or {}) do
        if pos.x >= pet.x and pos.x < pet.x + pet.size and pos.y >= pet.y and pos.y < pet.y + pet.size then
            self.speaker = self.speaker + #self.pets
            while (self.speaker - 1) % #self.pets + 1 ~= i do self.speaker = self.speaker + 1 end
            UIManager:setDirty(self.home, "ui", self.dimen)
            return true
        end
    end
    for _, t in ipairs(self.tab_rects or {}) do
        if pos.x >= t.x and pos.x < t.x + t.w and pos.y >= t.y and pos.y < t.y + t.h then
            Features.tab = t.id
            UIManager:setDirty(self.home, "ui")
            return true
        end
    end
    local cr = self.continue_rect
    if cr and self.current and pos.x >= cr.x and pos.x < cr.x + cr.w and pos.y >= cr.y and pos.y < cr.y + cr.h then
        Features.openBook(self.appdock, self.home, self.current.file)
        return true
    end
    for _, slot in ipairs(self.slots or {}) do
        if pos.x >= slot.x and pos.x < slot.x + slot.w and pos.y >= slot.y and pos.y < slot.y + slot.h + scale(6) then
            Features.openBook(self.appdock, self.home, slot.file)
            return true
        end
    end
    return false
end

function Features.openBook(appdock, home, file)
    if not fileExists(file) then return false end
    local function no_engine()
        local ok, InfoMessage = pcall(require, "ui/widget/infomessage")
        if ok then UIManager:show(InfoMessage:new{ text = "Dieses Format wird von DReader nicht unterstützt." }) end
    end
    -- DReader first (epub/html/htm/xhtml); anything else, or no DReader
    -- installed, falls back to KOReader's own reader.
    local manager = appdock and appdock.getDAppManager and appdock:getDAppManager()
    if manager and manager.openDAppFile then
        local ok, opened = pcall(manager.openDAppFile, manager, "dreader", file)
        if ok and opened then
            if home then UIManager:close(home) end
            return true
        end
    end
    UIManager:nextTick(no_engine)
    return true
end

--- The shelf page as a widget of `width` x `height`; the home screen decides
--- the page dots and swipes.
function Features.buildShelf(home, width, height)
    return ShelfView:new{ appdock = home.appdock, home = home, width = width, height = height }
end

--- Exports for the home screen cards (appdock_readstats.lua).
Features.percentFinished = percentFinished

--- Title and authors from KOReader's book info cache (may be nil).
function Features.bookMeta(file)
    local ok, title, authors = pcall(function()
        local BookInfoManager = require("bookinfomanager")
        local info = BookInfoManager:getBookInfo(file, false)
        if info then return info.title, info.authors end
    end)
    if ok then return title, authors end
    return nil
end

--- A cover scaled into w x h: from the book itself, else from an image file.
function Features.coverFor(file, w, h, image_path)
    local bb = scaledCover(file, w, h)
    if not bb and image_path then bb = scaledImageFile(image_path, w, h) end
    return bb
end

return Features
