--[[
Local wallpaper helper for AppDock. It never reads the network and only accepts
ordinary image files explicitly selected by the user.
--]]--

local ImageWidget = require("ui/widget/imagewidget")

local Wallpaper = {}
local Blitbuffer = require("ffi/blitbuffer")
local Widget = require("ui/widget/widget")

local ALLOWED_SUFFIXES = { png = true, jpg = true, jpeg = true, gif = true, webp = true, svg = true }

-- Only a missing wallpaper table denotes a new AppDock installation. An
-- explicit disabled setting, an unreadable path, and every user-selected path
-- are intentional choices and must therefore remain untouched.
function Wallpaper.ensureDefault(settings, default_path)
    if type(settings) ~= "table" or type(settings.wallpaper) == "table" then return false end
    if not Wallpaper.isValidPath(default_path) then return false end
    settings.wallpaper = {
        enabled = true,
        path = default_path,
        source = "appdock_default",
    }
    return true
end

function Wallpaper.isValidPath(path)
    if type(path) ~= "string" or #path == 0 or #path > 360 or path:find("%z") then return false end
    local suffix = path:match("%.([%a%d]+)$")
    return suffix and ALLOWED_SUFFIXES[suffix:lower()] == true or false
end

-- Decoding and scaling an image is by far the most expensive part of building
-- the homescreen, and the homescreen is rebuilt on every page change, search
-- keystroke and widget refresh. The scaled bitmap is therefore decoded once
-- and shared by later ImageWidgets (keyed by path, size, night-mode flag and
-- file modification time, so a changed file is always reloaded).
local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
-- The cache used to hold only 6 bitmaps. A homescreen already shows ~10
-- different logos plus the wallpaper, so every rebuild thrashed it and
-- re-decoded PNGs from flash. It is now a true LRU bounded by memory (not by
-- entry count), so everything on screen stays decoded between rebuilds.
local CACHE_BYTE_LIMIT = 24 * 1024 * 1024
local CACHE_ENTRY_LIMIT = 96
local cache, cache_order, cache_bytes, cache_sizes = {}, {}, 0, {}

local function bitmapBytes(bb)
    local ok, bytes = pcall(function()
        local stride = rawget(bb, "stride") or bb.stride
        if type(stride) == "number" and stride > 0 then return stride * bb:getHeight() end
        return bb:getWidth() * bb:getHeight() * 4
    end)
    return ok and bytes or 0
end

local function cacheKey(path, width, height, keep_original)
    if not lfs_ok or not lfs or not lfs.attributes then return nil end
    local attr = lfs.attributes(path)
    if type(attr) ~= "table" or attr.mode ~= "file" then return nil end
    return table.concat({ path, tostring(width), tostring(height), keep_original == true and "1" or "0",
        tostring(attr.modification), tostring(attr.size) }, "|")
end

local function cacheTouch(key)
    for index = #cache_order, 1, -1 do
        if cache_order[index] == key then
            if index ~= #cache_order then
                table.remove(cache_order, index)
                cache_order[#cache_order + 1] = key
            end
            return
        end
    end
end

local function cacheDrop(key)
    cache[key] = nil
    cache_bytes = cache_bytes - (cache_sizes[key] or 0)
    cache_sizes[key] = nil
end

local function cacheStore(key, bb)
    if cache[key] then
        cacheDrop(key)
        for index = #cache_order, 1, -1 do
            if cache_order[index] == key then table.remove(cache_order, index) break end
        end
    end
    local bytes = bitmapBytes(bb)
    cache[key] = bb
    cache_sizes[key] = bytes
    cache_bytes = cache_bytes + bytes
    cache_order[#cache_order + 1] = key
    while (#cache_order > CACHE_ENTRY_LIMIT or cache_bytes > CACHE_BYTE_LIMIT) and #cache_order > 1 do
        cacheDrop(table.remove(cache_order, 1))
    end
end

function Wallpaper.clearCache()
    cache, cache_order, cache_bytes, cache_sizes = {}, {}, 0, {}
end

function Wallpaper.buildPath(path, width, height, keep_original, no_cache)
    if not Wallpaper.isValidPath(path) then return nil end
    local key = not no_cache and cacheKey(path, width, height, keep_original) or nil
    if key and cache[key] then
        cacheTouch(key)
        local ok, image = pcall(ImageWidget.new, ImageWidget, {
            image = cache[key],
            image_disposable = false,
            width = width,
            height = height,
            scale_factor = 0,
            alpha = true,
            original_in_nightmode = keep_original == true,
        })
        if ok and image then return image end
        cacheDrop(key)
        for index = #cache_order, 1, -1 do
            if cache_order[index] == key then table.remove(cache_order, index) break end
        end
    end
    if not key then
        local file = io.open(path, "rb")
        if not file then return nil end
        file:close()
    end
    local ok, image = pcall(ImageWidget.new, ImageWidget, {
        file = path,
        width = width,
        height = height,
        scale_factor = 0,
        alpha = true,
        original_in_nightmode = keep_original == true,
    })
    if not ok or not image then return nil end
    local bb = rawget(image, "_bb")
    if key and bb and type(bb.getWidth) == "function" then
        -- The cache now owns the bitmap; the widget must not free it.
        image._bb_disposable = false
        cacheStore(key, bb)
    end
    return image
end

-- Decode a small preview before persisting a downloaded design background.
-- A suffix and a successful HTTP response alone do not prove that the file is an
-- image; without this guard an HTML error page can silently remove a theme's
-- background.
function Wallpaper.isUsableImage(path)
    local image = Wallpaper.buildPath(path, 16, 16, true, true)
    if not image then return false end
    if type(image.free) == "function" then pcall(function() image:free() end) end
    return true
end

function Wallpaper._build(appdock, width, height)
    local active_design = appdock and appdock.getActiveDesign and appdock:getActiveDesign() or nil
    if active_design and type(active_design.wallpaper_file) == "string" and active_design.wallpaper_file ~= "" then
        local keep_original = appdock.settings.beta and appdock.settings.beta.keep_wallpaper_original_in_night == true
        local design_wallpaper = Wallpaper.buildPath(active_design.wallpaper_file, width, height, keep_original)
        if design_wallpaper then return design_wallpaper end
    end
    local settings = appdock.settings.wallpaper or {}
    local keep_original = appdock.settings.beta and appdock.settings.beta.keep_wallpaper_original_in_night == true
    -- A built-in theme can ship its own background (Aurora, 9.6.0: the same
    -- northern-lights photo as the lockscreen). It is shown as long as the user
    -- has not picked a wallpaper of their own (source = "user"); a custom
    -- wallpaper always wins.
    -- The wallpaper switch (Settings / quick tile) still turns the background
    -- off completely.
    if settings.enabled ~= true then return nil end
    if settings.source == "appdock_default" then
        local ok, Theme = pcall(require, "appdock_theme")
        local theme_path = ok and Theme and Theme.getThemeWallpaper and Theme.getThemeWallpaper(appdock) or nil
        if theme_path then
            local theme_wallpaper = Wallpaper.buildPath(theme_path, width, height, keep_original)
            if theme_wallpaper then return theme_wallpaper end
        end
    end
    local rotating = Wallpaper.rotationPath(appdock.settings)
    if rotating then
        local image = Wallpaper.buildPath(rotating, width, height, keep_original)
        if image then return image end
    end
    return Wallpaper.buildPath(settings.path, width, height, keep_original)
end

-- Opacity (settings.wallpaper.opacity, 10-100) ---------------------------------
function Wallpaper.opacity(appdock)
    local w = appdock and appdock.settings and appdock.settings.wallpaper or {}
    local v = tonumber(w.opacity)
    if v == nil and w.source == "appdock_default" then
        -- No opacity chosen yet: the theme's own wallpaper may bring one
        -- (Cinnamon shows its cinnamon rolls at 50 %).
        local ok, Theme = pcall(require, "appdock_theme")
        local themed = ok and Theme and Theme.getThemeWallpaperOpacity and Theme.getThemeWallpaperOpacity(appdock) or nil
        if themed then v = themed end
    end
    v = math.floor(v or 100)
    return math.max(10, math.min(100, v))
end

local Faded = Widget:extend{ name = "FadedWallpaper" }
function Faded:getSize() return self.image:getSize() end
function Faded:paintTo(bb, x, y)
    self.image:paintTo(bb, x, y)
    local size = self.image:getSize()
    local a = 1 - self.opacity / 100
    if a <= 0 then return end
    pcall(function()
        if self.color and bb.blendRectRGB32 then
            bb:blendRectRGB32(x, y, size.w, size.h, Blitbuffer.ColorRGB32(self.r, self.g, self.b, math.floor(a * 255 + .5)))
        elseif self.night then
            bb:darkenRect(x, y, size.w, size.h, a)
        else
            bb:lightenRect(x, y, size.w, size.h, a)
        end
    end)
end
function Faded:free() if self.image and self.image.free then self.image:free() end end
function Faded:onCloseWidget() self:free() end

local function withOpacity(appdock, image)
    local opacity = Wallpaper.opacity(appdock)
    if not image or opacity >= 100 then return image end
    local r, g, b, color, night = 255, 255, 255, false, false
    pcall(function()
        local Theme = require("appdock_theme")
        local InkUI = require("appdock_inkui")
        local pal = InkUI.palette(Theme, appdock)
        night = pal.night == true
        local Device = require("device")
        color = Device.screen:isColorEnabled() == true
        r, g, b = InkUI.rgb(pal.background)
    end)
    return Faded:new{ image = image, opacity = opacity, r = r, g = g, b = b, color = color, night = night }
end

-- Interval change ---------------------------------------------------------------
function Wallpaper.listFolder(folder)
    local files = {}
    if type(folder) ~= "string" or folder == "" or not lfs_ok or not lfs then return files end
    local ok, iter, dir = pcall(lfs.dir, folder)
    if not ok then return files end
    for name in iter, dir do
        if name:sub(1, 1) ~= "." then
            local path = folder:gsub("/$", "") .. "/" .. name
            if Wallpaper.isValidPath(path) then
                local attr = lfs.attributes(path)
                if attr and attr.mode == "file" then files[#files + 1] = path end
            end
        end
    end
    table.sort(files, function(a, b) return a:lower() < b:lower() end)
    return files
end

--- Which picture slot is current (clock based, so it survives restarts).
function Wallpaper.rotationSlot(settings)
    local w = settings and settings.wallpaper
    local r = type(w) == "table" and w.rotate
    if type(r) ~= "table" or r.enabled ~= true then return nil end
    local minutes = math.max(1, math.floor(tonumber(r.minutes) or 30))
    return math.floor(os.time() / (minutes * 60))
end

function Wallpaper.rotationPath(settings)
    local slot = Wallpaper.rotationSlot(settings)
    if not slot then return nil end
    local files = Wallpaper.listFolder(settings.wallpaper.rotate.folder)
    if #files == 0 then return nil end
    return files[slot % #files + 1]
end

function Wallpaper.build(appdock, width, height)
    local image = Wallpaper._build(appdock, width, height)
    if not image then return nil end
    local ok, faded = pcall(withOpacity, appdock, image)
    return ok and faded or image
end

return Wallpaper
