--[[--
AppDock font: Comic Sans MS as the default UI font.

Every UI face in KOReader's Font.fontmap that points at NotoSans-Regular /
NotoSans-Bold (cfont, infofont, smallinfofont, x_smallinfofont, ... and their
bold variants) is re-pointed at Comic Sans MS. AppDock builds all of its text
with those faces, so this covers the whole interface. Noto Sans stays in the
fallback chain, so symbols and scripts Comic Sans lacks still render.

Comic Sans MS is a Microsoft font and is not bundled. Copy the files
`comic.ttf` (and `comicbd.ttf` for bold) into the `fonts` folder next to
koreader.sh (or into koreader/fonts on the reader). Without the files nothing
changes.

Switch it off with an empty file `appdock_nocomic` in the KOReader data directory.
--]]--

local AppDockFont = { installed = false }

local function log(line)
    local ok, Prof = pcall(require, "appdock_prof")
    if ok and type(Prof) == "table" and Prof.log then pcall(Prof.log, "font: " .. line) end
end

local function exists(path)
    local fh = io.open(path, "r")
    if fh then fh:close(); return true end
    return false
end

local function dataDir()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok and DataStorage and DataStorage.getDataDir then
        local ok_dir, dir = pcall(DataStorage.getDataDir, DataStorage)
        if ok_dir and type(dir) == "string" then return dir end
    end
    return "."
end

-- Returns regular_name, bold_name (file names, as Font:getFace looks them up).
local function findComic(paths)
    local regular, bold
    for _, path in ipairs(paths) do
        local base = tostring(path):match("([^/]+)$") or ""
        local lower = base:lower()
        if lower:match("%.[ot]tf$") and lower:find("comic", 1, true)
            and not lower:find("neue", 1, true) and not lower:find("mono", 1, true)
            and not lower:find("relief", 1, true) and not lower:find("italic", 1, true)
            and not lower:match("^comici%.") and not lower:match("^comicz%.") then
            local is_bold = lower:match("^comicbd%.") or lower:find("bold", 1, true)
            if is_bold then bold = bold or base else regular = regular or base end
        end
    end
    return regular, bold
end

function AppDockFont.install()
    if AppDockFont.installed then return AppDockFont.regular ~= nil end
    AppDockFont.installed = true
    if exists(dataDir() .. "/appdock_nocomic") then return false end

    local ok_font, Font = pcall(require, "ui/font")
    local ok_list, FontList = pcall(require, "fontlist")
    if not ok_font or type(Font) ~= "table" or type(Font.fontmap) ~= "table"
        or not ok_list or type(FontList) ~= "table" or type(FontList.getFontList) ~= "function" then
        log("Font module not available")
        return false
    end
    local ok_paths, paths = pcall(FontList.getFontList, FontList)
    if not ok_paths or type(paths) ~= "table" then
        log("font list unavailable")
        return false
    end
    local regular, bold = findComic(paths)
    if not regular then
        log("Comic Sans MS not found (copy comic.ttf and comicbd.ttf into the fonts folder)")
        return false
    end
    -- Make sure the face really loads before touching the map: a face that
    -- cannot be built makes Font:getFace return nil and breaks every widget.
    local ok_ft, Freetype = pcall(require, "ffi/freetype")
    if ok_ft and type(Freetype) == "table" and type(Freetype.newFaceSize) == "function" then
        local full
        for _, path in ipairs(paths) do
            if tostring(path):match("([^/]+)$") == regular then full = path; break end
        end
        if not full or not pcall(Freetype.newFaceSize, full, 20) then
            log("Comic Sans MS file could not be loaded: " .. tostring(regular))
            return false
        end
    end

    local old_regular, old_bold = "NotoSans-Regular.ttf", "NotoSans-Bold.ttf"
    local use_bold = bold or regular
    local changed = 0
    for key, value in pairs(Font.fontmap) do
        if value == old_regular then Font.fontmap[key] = regular; changed = changed + 1
        elseif value == old_bold then Font.fontmap[key] = use_bold; changed = changed + 1 end
    end
    if bold and type(Font.bold_font_variant) == "table" and type(Font.regular_font_variant) == "table" then
        Font.bold_font_variant[regular] = bold
        Font.regular_font_variant[bold] = regular
    end
    AppDockFont.regular, AppDockFont.bold = regular, use_bold
    log(string.format("Comic Sans MS active: %s / %s (%d UI faces)", regular, use_bold, changed))
    return true
end

return AppDockFont
