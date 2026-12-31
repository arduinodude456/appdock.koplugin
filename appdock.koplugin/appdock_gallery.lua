--[[--
AppDock Gallery: a photo gallery DApp for the E-Ink launcher.

Views
  albums  - folders with photos as stacked cover cards (+ "All photos" and "Favorites")
  grid    - rounded thumbnail grid of one album, paged, swipe to turn pages
  viewer  - full screen photo on black, swipe / edge taps to browse, slideshow

Effects (all of them use the shared AppDock animation engines, so they follow the
"Animations" and "Power saving" settings and only ever use the fast E-Ink waveform):
  * ink flood when an album or photo is opened and when the viewer is closed
  * slide transitions between pages and photos
  * thumbnails pop in one after the other while they are prepared
  * a heart burst when a photo becomes a favorite
  * slideshow with alternating slide / ink transitions

Thumbnails are cover-cropped once and cached on disk
(<data>/cache/appdock_gallery), so the second visit is instant.
State lives in instance.gallery; options in <settings>/appdock_gallery.lua.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RenderImage = require("ui/renderimage")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local AppDockDialogs = require("appdock_dialogs")
local Theme = require("appdock_theme")
local Wallpaper = require("appdock_wallpaper")
local InkUI = require("appdock_inkui")
local ok_anim, Anim = pcall(require, "appdock_anim")
if not ok_anim then Anim = nil end
local logger = require("logger")
local util = require("util")
local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then lfs = require("lfs") end

local InfoMessage = AppDockDialogs.InfoMessage
local ButtonDialog = AppDockDialogs.ButtonDialog
local Screen = Device.screen
local floor, max, min = math.floor, math.max, math.min

local MODULE_DIR = (debug.getinfo(1, "S").source:sub(2):match("(.*/)") or "")
local THUMB_DIR = DataStorage:getDataDir() .. "/cache/appdock_gallery"

local IMAGE_EXTENSIONS = { jpg = true, jpeg = true, png = true, gif = true, webp = true }
local SKIP_DIRS = {
    koreader = true, docklauncher = true, appdock = true, fonts = true, cache = true, logos = true,
    thumbnails = true, icons = true, node_modules = true, ["system volume information"] = true,
    ["$recycle.bin"] = true, lost = true,
}
local SCAN_NODE_LIMIT = 20000
local SCAN_DEPTH = 5
local MIN_IMAGE_BYTES = 6 * 1024
local MAX_IMAGE_BYTES = 40 * 1024 * 1024
local MAX_PHOTOS = 4000
local THUMB_MEM_LIMIT = 90
local SLIDE_STYLES = { "next", "up", "open", "next", "down", "open" }

local Gallery = {}
Gallery.__index = Gallery

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------
local function scale(value) return Screen:scaleBySize(value) end

local function isGerman()
    local ok, language = pcall(function() return G_reader_settings:readSetting("language") end)
    return ok and type(language) == "string" and language:sub(1, 2) == "de"
end
local function T(de, en) return isGerman() and de or en end

local function rgb(r, g, b, gray)
    if Screen:isColorEnabled() then return Blitbuffer.ColorRGB32(r, g, b, 0xFF) end
    return gray
end

local BLACK = Blitbuffer.COLOR_BLACK
local WHITE = Blitbuffer.COLOR_WHITE
local RED = rgb(232, 28, 60, Blitbuffer.COLOR_DARK_GRAY)
local RED_FAST = rgb(255, 0, 0, Blitbuffer.COLOR_DARK_GRAY)
local YELLOW_FAST = rgb(255, 255, 0, Blitbuffer.COLOR_LIGHT_GRAY)
local BAR = rgb(22, 22, 28, Blitbuffer.COLOR_BLACK)
local BAR_DIM = rgb(150, 150, 160, Blitbuffer.COLOR_GRAY)

local function fallbackPalette()
    return {
        background = WHITE, surface = Blitbuffer.COLOR_LIGHT_GRAY, variant = Blitbuffer.COLOR_LIGHT_GRAY,
        accent = Blitbuffer.COLOR_DARK_GRAY, on_accent = WHITE, ink = BLACK, ink2 = Blitbuffer.COLOR_DARK_GRAY,
        outline = Blitbuffer.COLOR_GRAY, flood = BLACK, night = false,
    }
end

local function getPalette(context)
    local appdock = context and context.manager and context.manager.appdock
    local ok, pal = pcall(InkUI.palette, Theme, appdock)
    if ok and type(pal) == "table" then return pal end
    return fallbackPalette()
end

local function mix(a, b, k)
    local ok, c = pcall(InkUI.mix, a, b, k)
    if ok and c then return c end
    return a
end

local function rect(bb, x, y, w, h, c)
    x, y, w, h = floor(x + .5), floor(y + .5), floor(w + .5), floor(h + .5)
    if w > 0 and h > 0 then InkUI.fillRect(bb, x, y, w, h, c) end
end

local function rr(bb, x, y, w, h, c, r) InkUI.roundedRect(bb, x, y, w, h, c, r) end

local function drawText(bb, text, x, y, size, fg, bold, max_w, face)
    local widget = TextWidget:new{
        text = tostring(text or ""), face = Font:getFace(face or "smallinfofont", size),
        fgcolor = fg, bold = bold or false, max_width = max_w, padding = 0,
    }
    local sz = widget:getSize()
    widget:paintTo(bb, floor(x), floor(y))
    widget:free()
    return sz.w, sz.h
end

local function textSize(text, size, bold, face)
    local widget = TextWidget:new{
        text = tostring(text or ""), face = Font:getFace(face or "smallinfofont", size), bold = bold or false, padding = 0,
    }
    local sz = widget:getSize()
    widget:free()
    return sz.w, sz.h
end

local function centerText(bb, text, x, y, w, h, size, fg, bold, face)
    local tw, th = textSize(text, size, bold, face)
    if tw > w then tw = w end
    drawText(bb, text, x + (w - tw) / 2, y + (h - th) / 2, size, fg, bold, w, face)
end

local function baseName(path)
    return tostring(path or ""):match("([^/]+)/*$") or tostring(path or "")
end

local function formatBytes(n)
    n = tonumber(n) or 0
    if n >= 1048576 then return string.format("%.1f MB", n / 1048576) end
    return string.format("%d KB", floor(n / 1024 + .5))
end

---------------------------------------------------------------------------
-- Settings (favorites, slideshow interval)
---------------------------------------------------------------------------
local store
local function openStore()
    if store then return store end
    local LuaSettings = require("luasettings")
    store = LuaSettings:open(DataStorage:getSettingsDir() .. "/appdock_gallery.lua")
    return store
end

local function setting(key, default)
    local ok, value = pcall(function() return openStore():readSetting(key) end)
    if ok and value ~= nil then return value end
    return default
end

local function saveSetting(key, value)
    pcall(function()
        local s = openStore()
        s:saveSetting(key, value)
        s:flush()
    end)
end

---------------------------------------------------------------------------
-- Image header parsing (size without decoding)
---------------------------------------------------------------------------
local function be32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    if not d then return nil end
    return a * 16777216 + b * 65536 + c * 256 + d
end

local function imageSize(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local w, h
    local ok = pcall(function()
        local head = f:read(32) or ""
        if head:sub(1, 8) == "\137PNG\r\n\26\n" then
            w, h = be32(head, 17), be32(head, 21)
        elseif head:sub(1, 3) == "GIF" and #head >= 10 then
            w = head:byte(7) + head:byte(8) * 256
            h = head:byte(9) + head:byte(10) * 256
        elseif head:sub(1, 2) == "\255\216" then
            f:seek("set", 2)
            local guard = 0
            while guard < 400 do
                guard = guard + 1
                local b = f:read(1)
                if not b then break end
                if b:byte() == 0xFF then
                    local m = f:read(1)
                    if not m then break end
                    local mb = m:byte()
                    while mb == 0xFF do
                        m = f:read(1)
                        if not m then mb = nil break end
                        mb = m:byte()
                    end
                    if not mb then break end
                    if mb >= 0xC0 and mb <= 0xCF and mb ~= 0xC4 and mb ~= 0xC8 and mb ~= 0xCC then
                        local seg = f:read(7)
                        if seg and #seg == 7 then
                            h = seg:byte(4) * 256 + seg:byte(5)
                            w = seg:byte(6) * 256 + seg:byte(7)
                        end
                        break
                    elseif mb == 0xD8 or (mb >= 0xD0 and mb <= 0xD7) or mb == 0x01 or mb == 0x00 then
                        -- markers without a length field
                    else
                        local len = f:read(2)
                        if not len or #len < 2 then break end
                        f:seek("cur", len:byte(1) * 256 + len:byte(2) - 2)
                    end
                end
            end
        elseif head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" and #head >= 30 then
            local kind = head:sub(13, 16)
            if kind == "VP8X" then
                w = 1 + head:byte(25) + head:byte(26) * 256 + head:byte(27) * 65536
                h = 1 + head:byte(28) + head:byte(29) * 256 + head:byte(30) * 65536
            elseif kind == "VP8 " then
                w = (head:byte(27) + head:byte(28) * 256) % 16384
                h = (head:byte(29) + head:byte(30) * 256) % 16384
            elseif kind == "VP8L" then
                local b1, b2, b3, b4 = head:byte(22, 25)
                local bits = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
                w = (bits % 16384) + 1
                h = (floor(bits / 16384) % 16384) + 1
            end
        end
    end)
    f:close()
    if ok and w and h and w > 0 and h > 0 and w < 65536 and h < 65536 then return w, h end
    return nil
end

---------------------------------------------------------------------------
-- Thumbnails: memory LRU + PNG disk cache, cover-cropped
---------------------------------------------------------------------------
local thumb_cache, thumb_order = {}, {}
local failed_keys = {}

local function memTouch(key)
    for i = #thumb_order, 1, -1 do
        if thumb_order[i] == key then table.remove(thumb_order, i) break end
    end
    thumb_order[#thumb_order + 1] = key
end

local function memGet(key)
    local bb = thumb_cache[key]
    if bb then memTouch(key) end
    return bb
end

local function memPut(key, bb)
    thumb_cache[key] = bb
    memTouch(key)
    -- Dropped buffers are collected by the garbage collector; a pane that still
    -- holds one keeps it alive, so nothing is freed behind a widget's back.
    while #thumb_order > THUMB_MEM_LIMIT do
        local old = table.remove(thumb_order, 1)
        thumb_cache[old] = nil
    end
end

local function hash(s)
    local h = 5381
    for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
    return string.format("%08x", h)
end

local function fileStamp(path)
    local attr = lfs.attributes(path)
    if type(attr) ~= "table" or attr.mode ~= "file" then return nil end
    return attr.modification or 0, attr.size or 0
end

local function thumbKey(path, w, h, mtime, size)
    return hash(path .. "|" .. w .. "x" .. h .. "|" .. mtime .. "|" .. size) .. hash(tostring(size) .. path:reverse())
end

local function makeThumb(path, tw, th)
    local ok, result = pcall(function()
        local iw, ih = imageSize(path)
        local bb
        if iw and ih then
            local s = max(tw / iw, th / ih)
            bb = RenderImage:renderImageFile(path, false, max(tw, math.ceil(iw * s)), max(th, math.ceil(ih * s)))
        else
            bb = RenderImage:renderImageFile(path, false)
        end
        if not bb then return nil end
        local bw, bh = bb:getWidth(), bb:getHeight()
        if bw < tw or bh < th then
            local s = max(tw / bw, th / bh)
            bb = RenderImage:scaleBlitBuffer(bb, max(tw, math.ceil(bw * s)), max(th, math.ceil(bh * s)), true)
            bw, bh = bb:getWidth(), bb:getHeight()
        elseif not iw then
            local s = max(tw / bw, th / bh)
            bb = RenderImage:scaleBlitBuffer(bb, max(tw, math.ceil(bw * s)), max(th, math.ceil(bh * s)), true)
            bw, bh = bb:getWidth(), bb:getHeight()
        end
        local out = Blitbuffer.new(tw, th, bb:getType())
        out:blitFrom(bb, 0, 0, floor((bw - tw) / 2), floor((bh - th) / 2), tw, th)
        bb:free()
        return out
    end)
    if ok then return result end
    logger.warn("AppDock Gallery: thumbnail failed", path, result)
    return nil
end

-- Returns the thumbnail buffer or nil. With create == false only already
-- prepared thumbnails (memory or disk) are returned.
local function getThumb(path, tw, th, create)
    local mtime, size = fileStamp(path)
    if not mtime then return nil end
    local key = thumbKey(path, tw, th, mtime, size)
    local hit = memGet(key)
    if hit then return hit end
    local file = THUMB_DIR .. "/" .. key .. ".png"
    if lfs.attributes(file, "mode") == "file" then
        local ok, loaded = pcall(function() return RenderImage:renderImageFile(file, false) end)
        if ok and loaded then
            if loaded:getWidth() == tw and loaded:getHeight() == th then
                memPut(key, loaded)
                return loaded
            end
            pcall(loaded.free, loaded)
        end
    end
    if not create or size > MAX_IMAGE_BYTES or failed_keys[key] then return nil end
    local made = makeThumb(path, tw, th)
    if not made then
        failed_keys[key] = true
        return nil
    end
    memPut(key, made)
    pcall(function()
        util.makePath(THUMB_DIR)
        made:writePNG(file)
    end)
    return made
end

local function thumbFailed(path, tw, th)
    local mtime, size = fileStamp(path)
    if not mtime then return true end
    return failed_keys[thumbKey(path, tw, th, mtime, size)] == true or size > MAX_IMAGE_BYTES
end

---------------------------------------------------------------------------
-- Scanning
---------------------------------------------------------------------------
local function scanDir(dir, depth, budget, found, skip)
    if depth > SCAN_DEPTH or budget.n <= 0 then return end
    local images, subdirs = {}, {}
    pcall(function()
        for name in lfs.dir(dir) do
            if name:sub(1, 1) ~= "." then
                budget.n = budget.n - 1
                if budget.n <= 0 then break end
                local path = dir .. "/" .. name
                local attr = lfs.attributes(path)
                if type(attr) == "table" then
                    if attr.mode == "directory" then
                        local lower = name:lower()
                        if not SKIP_DIRS[lower] and not (depth == 0 and lower == "android")
                            and not (skip and skip[path]) then
                            subdirs[#subdirs + 1] = path
                        end
                    elseif attr.mode == "file" then
                        local ext = name:match("%.([%w]+)$")
                        if ext and IMAGE_EXTENSIONS[ext:lower()] and (attr.size or 0) >= MIN_IMAGE_BYTES
                            and #path <= 360 then
                            images[#images + 1] = { path = path, m = attr.modification or 0 }
                        end
                    end
                end
            end
        end
    end)
    if #images > 0 then found[#found + 1] = { dir = dir, images = images } end
    table.sort(subdirs)
    for _, sub in ipairs(subdirs) do scanDir(sub, depth + 1, budget, found, skip) end
end

local function sortedPaths(images)
    table.sort(images, function(a, b)
        if a.m ~= b.m then return a.m > b.m end
        return a.path < b.path
    end)
    local paths = {}
    for i, item in ipairs(images) do paths[i] = item.path end
    return paths, images[1] and images[1].m or 0
end

-- Storage roots of the current device: Kobo, Android (internal storage and SD card) and desktop.
local function storageRoots()
    local roots, seen = {}, {}
    local function add_root(path)
        if type(path) ~= "string" or path == "" then return end
        path = path:gsub("/+$", "")
        if path == "" or seen[path] then return end
        if lfs.attributes(path, "mode") ~= "directory" then return end
        seen[path] = true
        roots[#roots + 1] = path
    end
    local ok_android, android = pcall(require, "android")
    if ok_android and type(android) == "table" then
        pcall(function() add_root(android.getExternalStoragePath()) end)
    end
    add_root("/mnt/onboard")
    if #roots == 0 then
        add_root("/storage/emulated/0")
        add_root("/storage/self/primary")
        add_root("/sdcard")
    end
    if ok_android and type(android) == "table" then
        pcall(function() add_root(android.getExternalSdPath()) end)
    end
    if #roots == 0 then
        local ok, home = pcall(function() return G_reader_settings:readSetting("home_dir") end)
        if ok then add_root(home) end
        add_root(DataStorage:getDataDir())
    end
    return roots
end

local PRIORITY_DIRS = { "DCIM", "Pictures", "Download", "Downloads", "Screenshots", "Images", "Photos", "Bilder", "Fotos" }

local function scanLibrary()
    local found, budget = {}, { n = SCAN_NODE_LIMIT }
    local scanned = {}
    for _, base in ipairs(storageRoots()) do
        -- Photo folders first, so the node budget is never used up by other data.
        for _, name in ipairs(PRIORITY_DIRS) do
            local dir = base .. "/" .. name
            if lfs.attributes(dir, "mode") == "directory" and not scanned[dir] then
                scanned[dir] = true
                scanDir(dir, 1, budget, found)
            end
        end
        scanDir(base, 0, budget, found, scanned)
    end

    local albums, everything = {}, {}
    local used = {}
    for _, entry in ipairs(found) do
        if not used[entry.dir] then
            used[entry.dir] = true
            local paths, latest = sortedPaths(entry.images)
            albums[#albums + 1] = {
                id = entry.dir, title = baseName(entry.dir), paths = paths, count = #paths, latest = latest,
            }
            for _, item in ipairs(entry.images) do everything[#everything + 1] = item end
        end
    end
    table.sort(albums, function(a, b)
        if a.latest ~= b.latest then return a.latest > b.latest end
        return a.title:lower() < b.title:lower()
    end)

    -- Bundled pictures keep the gallery from being empty on a fresh device.
    local bundled_found, bundled_budget = {}, { n = 400 }
    for _, sub in ipairs({ "assets/lockscreen", "assets/screensaver", "assets/skin" }) do
        scanDir(MODULE_DIR .. sub, SCAN_DEPTH, bundled_budget, bundled_found)
    end
    local bundled = {}
    for _, entry in ipairs(bundled_found) do
        for _, item in ipairs(entry.images) do bundled[#bundled + 1] = item end
    end
    if #bundled > 0 then
        local paths, latest = sortedPaths(bundled)
        albums[#albums + 1] = {
            id = "bundled", title = T("AppDock Motive", "AppDock pictures"), paths = paths,
            count = #paths, latest = latest, bundled = true,
        }
    end

    local all_paths = sortedPaths(everything)
    while #all_paths > MAX_PHOTOS do all_paths[#all_paths] = nil end
    return albums, all_paths
end

---------------------------------------------------------------------------
-- Widgets
---------------------------------------------------------------------------
local LAST_TAP = nil

-- A decorative widget painted by a function.
local Paint = Widget:extend{ w = 1, h = 1, painter = nil }

function Paint:init() self.dimen = Geom:new{ w = self.w, h = self.h } end
function Paint:getSize() return self.dimen end
function Paint:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    if self.painter then
        local ok, err = pcall(self.painter, bb, x, y, self.w, self.h)
        if not ok then logger.warn("AppDock Gallery: paint failed", err) end
    end
end

-- A tappable (and holdable) area painted by a function.
local Cell = InputContainer:extend{
    w = 1, h = 1, painter = nil, callback = nil, hold_callback = nil, sink = nil, key = nil,
}

function Cell:init()
    self.dimen = Geom:new{ w = self.w, h = self.h }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
end

function Cell:getSize() return self.dimen end

function Cell:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    if self.sink and self.key then self.sink[self.key] = { x = x, y = y, w = self.w, h = self.h } end
    if self.painter then
        local ok, err = pcall(self.painter, bb, x, y, self.w, self.h)
        if not ok then logger.warn("AppDock Gallery: cell paint failed", err) end
    end
end

function Cell:onTapSelect(_, ges)
    LAST_TAP = ges and ges.pos and { x = ges.pos.x, y = ges.pos.y } or nil
    if self.callback then self.callback(ges) end
    return true
end

function Cell:onHoldSelect(_, ges)
    if not self.hold_callback then return false end
    LAST_TAP = ges and ges.pos and { x = ges.pos.x, y = ges.pos.y } or nil
    self.hold_callback(ges)
    return true
end

local function add(root, widget, x, y)
    widget.overlap_offset = { floor(x), floor(y) }
    table.insert(root, widget)
    return widget
end

---------------------------------------------------------------------------
-- Drawing primitives and icons
---------------------------------------------------------------------------
-- Cuts the four corners of an already blitted picture, so photos get round corners.
local function roundOff(bb, x, y, w, h, r, bg)
    r = min(r, floor(min(w, h) / 2))
    for i = 0, r - 1 do
        local dy = r - i - 0.5
        local inset = r - floor(math.sqrt(max(0, r * r - dy * dy)) + 0.5)
        if inset > 0 then
            rect(bb, x, y + i, inset, 1, bg)
            rect(bb, x + w - inset, y + i, inset, 1, bg)
            rect(bb, x, y + h - 1 - i, inset, 1, bg)
            rect(bb, x + w - inset, y + h - 1 - i, inset, 1, bg)
        end
    end
end

local function drawHeart(bb, cx, cy, s, c)
    local r = s * 0.27
    InkUI.disc(bb, cx - r * 0.95, cy - s * 0.17, r, c)
    InkUI.disc(bb, cx + r * 0.95, cy - s * 0.17, r, c)
    InkUI.fillPolygon(bb, { cx - r * 1.9, cx + r * 1.9, cx }, { cy - s * 0.13, cy - s * 0.13, cy + s * 0.5 },
        3, c, bb:getWidth(), bb:getHeight())
end

local Icon = {}

function Icon.heart(bb, x, y, s, c, bgc, filled)
    local cx, cy = x + s / 2, y + s * 0.46
    if filled then
        drawHeart(bb, cx, cy, s * 0.95, c)
    else
        drawHeart(bb, cx, cy, s * 0.95, c)
        drawHeart(bb, cx, cy - s * 0.02, s * 0.58, bgc)
    end
end

function Icon.play(bb, x, y, s, c)
    InkUI.fillPolygon(bb, { x + s * .30, x + s * .30, x + s * .80 }, { y + s * .16, y + s * .84, y + s * .50 },
        3, c, bb:getWidth(), bb:getHeight())
end

function Icon.pause(bb, x, y, s, c)
    rect(bb, x + s * .26, y + s * .18, s * .18, s * .64, c)
    rect(bb, x + s * .56, y + s * .18, s * .18, s * .64, c)
end

function Icon.back(bb, x, y, s, c) InkUI.Icons.back(bb, floor(x), floor(y), floor(s), c) end

local function frame(bb, x, y, w, h, t, c)
    rect(bb, x, y, w, t, c)
    rect(bb, x, y + h - t, w, t, c)
    rect(bb, x, y, t, h, c)
    rect(bb, x + w - t, y, t, h, c)
end

function Icon.photo(bb, x, y, s, c)
    local t = max(2, floor(s * .08))
    frame(bb, x + s * .12, y + s * .22, s * .76, s * .56, t, c)
    InkUI.fillPolygon(bb, { x + s * .20, x + s * .45, x + s * .70 }, { y + s * .70, y + s * .42, y + s * .70 },
        3, c, bb:getWidth(), bb:getHeight())
    InkUI.disc(bb, x + s * .68, y + s * .40, s * .07, c)
end

function Icon.fit(bb, x, y, s, c, _, filled)
    local t = max(2, floor(s * .08))
    frame(bb, x + s * .10, y + s * .16, s * .80, s * .68, t, c)
    if filled then rect(bb, x + s * .10, y + s * .16, s * .80, s * .68, c)
    else rect(bb, x + s * .30, y + s * .34, s * .40, s * .32, c) end
end

function Icon.info(bb, x, y, s, c, bgc)
    InkUI.disc(bb, x + s / 2, y + s / 2, s * .42, c)
    InkUI.disc(bb, x + s / 2, y + s * .30, s * .06, bgc)
    rect(bb, x + s * .46, y + s * .42, s * .08, s * .30, bgc)
end

function Icon.wall(bb, x, y, s, c, bgc)
    local t = max(2, floor(s * .08))
    frame(bb, x + s * .14, y + s * .10, s * .72, s * .80, t, c)
    InkUI.fillPolygon(bb, { x + s * .22, x + s * .46, x + s * .78 }, { y + s * .78, y + s * .46, y + s * .78 },
        3, c, bb:getWidth(), bb:getHeight())
    InkUI.disc(bb, x + s * .64, y + s * .30, s * .07, c)
    rect(bb, x + s * .24, y + s * .80, s * .52, t, bgc)
end

function Icon.refresh(bb, x, y, s, c, bgc)
    InkUI.ring(bb, x + s / 2, y + s / 2, s * .36, max(2, s * .1), c)
    rect(bb, x + s * .50, y + s * .08, s * .34, s * .22, bgc)
    InkUI.fillPolygon(bb, { x + s * .46, x + s * .46, x + s * .78 }, { y + s * .02, y + s * .34, y + s * .18 },
        3, c, bb:getWidth(), bb:getHeight())
end

-- A round button painted with an icon.
local function iconButton(root, x, y, size, kind, opts)
    opts = opts or {}
    local cell = Cell:new{
        w = size, h = size, callback = opts.callback, hold_callback = opts.hold,
        painter = function(bb, px, py, w, h)
            local bg = opts.bg
            if bg then InkUI.roundedRect(bb, px, py, w, h, bg, floor(h / 2)) end
            local isz = floor(size * (opts.icon_scale or .56))
            local off = floor((size - isz) / 2)
            local fn = Icon[kind]
            if fn then fn(bb, px + off, py + off, isz, opts.fg or BLACK, bg or opts.bgc or WHITE, opts.flag) end
        end,
    }
    return add(root, cell, x, y)
end

-- A text pill button.
local function pill(root, x, y, w, h, caption, active, pal, callback)
    local cell = Cell:new{
        w = w, h = h, callback = callback,
        painter = function(bb, px, py, pw, ph)
            local bg = active and pal.accent or pal.variant
            local fg = active and pal.on_accent or pal.ink
            InkUI.roundedRect(bb, px, py, pw, ph, bg, floor(ph / 2))
            centerText(bb, caption, px, py, pw, ph, max(scale(12), floor(ph * .40)), fg, true)
        end,
    }
    return add(root, cell, x, y)
end

---------------------------------------------------------------------------
-- Animations
---------------------------------------------------------------------------
local function animationsOn(appdock)
    return InkUI.enabled(appdock) and Anim and Anim.enabled(appdock)
end

local function clampRegion(r)
    local x0, y0 = max(0, floor(r.x)), max(0, floor(r.y))
    local x1, y1 = min(Screen:getWidth(), floor(r.x + r.w + .5)), min(Screen:getHeight(), floor(r.y + r.h + .5))
    if x1 <= x0 or y1 <= y0 then return nil end
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

-- A finished thumbnail grows into its slot (staggered by the caller).
local function popIn(appdock, pal, cell, slot, done)
    local pad = scale(10)
    local region = clampRegion{ x = slot.x - pad, y = slot.y - pad, w = slot.w + 2 * pad, h = slot.h + 2 * pad }
    local function finish() if done then done() end end
    if not region or not Screen.bb then return finish() end
    local ok_tmp, tmp = pcall(Blitbuffer.new, slot.w, slot.h, Screen.bb:getType())
    if not ok_tmp or not tmp then return finish() end
    local function release() pcall(tmp.free, tmp) end

    local function paintFinal()
        rect(Screen.bb, region.x, region.y, region.w, region.h, pal.background)
        cell.paint(Screen.bb, slot.x, slot.y, slot.w, slot.h)
        UIManager:setDirty(nil, "ui", Geom:new{ x = region.x, y = region.y, w = region.w, h = region.h })
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    end

    if not animationsOn(appdock) then
        local ok = pcall(paintFinal)
        release()
        if not ok then logger.warn("AppDock Gallery: pop-in failed") end
        return finish()
    end

    rect(tmp, 0, 0, slot.w, slot.h, pal.background)
    pcall(cell.paint, tmp, 0, 0, slot.w, slot.h)
    local steps = { 0.55, 0.78, 0.95, 1.07 }
    local index = 0
    local function step()
        index = index + 1
        local ok = pcall(function()
            if index > #steps then
                paintFinal()
                return
            end
            local s = steps[index]
            local w2, h2 = max(2, floor(slot.w * s)), max(2, floor(slot.h * s))
            local scaled = tmp:scale(w2, h2)
            rect(Screen.bb, region.x, region.y, region.w, region.h, pal.background)
            Screen.bb:blitFrom(scaled, slot.x + floor((slot.w - w2) / 2), slot.y + floor((slot.h - h2) / 2), 0, 0, w2, h2)
            pcall(scaled.free, scaled)
            InkUI.present(Screen.bb, region)
        end)
        if not ok or index > #steps then
            release()
            return finish()
        end
        UIManager:scheduleIn(0.022, step)
    end
    step()
end

-- A heart pops up in the middle of the photo and bursts into sparkles.
local function heartBurst(appdock, cx, cy, size, done)
    if not animationsOn(appdock) then return done() end
    local span = floor(size * 2.6)
    local region = clampRegion{ x = cx - span / 2, y = cy - span / 2, w = span, h = span }
    if not region then return done() end
    local base = Anim.capture(region)
    if not base then return done() end
    local pi = math.pi
    Anim.run{
        region = region, frames = 8, interval = 0.03, ease = function(t) return t end,
        draw = function(bb, t, area)
            Anim.blit(bb, base, base.x, base.y, area)
            local c1 = 1.70158
            local u = min(1, t * 1.5) - 1
            local s = 1 + (c1 + 1) * u * u * u + c1 * u * u
            if t > 0.72 then s = s * (1 - 0.55 * (t - 0.72) / 0.28) end
            -- white halo so the heart reads on dark and bright photos
            InkUI.disc(bb, cx, cy - size * 0.02, size * 0.60 * s, WHITE)
            drawHeart(bb, cx, cy, size * s, RED_FAST)
            local reach = size * (0.58 + 0.62 * t)
            local dot = max(2, floor(scale(8) * (1 - t)))
            for i = 0, 7 do
                local a = i * pi / 4 + 0.2
                InkUI.disc(bb, cx + math.cos(a) * reach, cy + math.sin(a) * reach, dot,
                    (i % 2 == 0) and RED_FAST or YELLOW_FAST)
            end
        end,
        done = done,
        cleanup = function() Anim.free(base) end,
    }
end

---------------------------------------------------------------------------
-- Module
---------------------------------------------------------------------------
function Gallery:new()
    return setmetatable({}, self)
end

function Gallery:_state(instance, context)
    local st = instance.gallery
    if not st then
        local favs = {}
        for _, path in ipairs(setting("favorites", {})) do
            if type(path) == "string" then favs[path] = true end
        end
        st = {
            view = "albums", albums = nil, all_paths = {}, scanned = false, scanning = false,
            album = nil, album_page = 1, page = 1, index = 1,
            chrome = true, fill = false, slideshow = false, slide_count = 0,
            interval = tonumber(setting("interval", 8)) or 8,
            favs = favs, cells = {}, rects = {}, build_serial = 0,
        }
        instance.gallery = st
    end
    if context then st.context = context end
    return st
end

function Gallery:_saveFavorites(st)
    local list = {}
    for path in pairs(st.favs) do list[#list + 1] = path end
    table.sort(list)
    saveSetting("favorites", list)
end

function Gallery:_favoritePaths(st)
    local paths = {}
    for _, path in ipairs(st.all_paths or {}) do
        if st.favs[path] then paths[#paths + 1] = path end
    end
    return paths
end

function Gallery:_albumList(st)
    local fav_paths = self:_favoritePaths(st)
    local list = {
        { id = "all", title = T("Alle Fotos", "All photos"), paths = st.all_paths or {}, count = #(st.all_paths or {}), kind = "all" },
        { id = "fav", title = T("Favoriten", "Favorites"), paths = fav_paths, count = #fav_paths, kind = "fav" },
    }
    for _, album in ipairs(st.albums or {}) do list[#list + 1] = album end
    return list
end

function Gallery:_scan(instance)
    local st = self:_state(instance)
    if st.scanning then return end
    st.scanning = true
    local ok, albums, all_paths = pcall(scanLibrary)
    st.scanning = false
    st.scanned = true
    if ok then
        st.albums, st.all_paths = albums, all_paths
    else
        logger.warn("AppDock Gallery: scan failed", albums)
        st.albums, st.all_paths = {}, {}
    end
    if st.context and st.context.requestRebuild then pcall(st.context.requestRebuild, "ui") end
end

---------------------------------------------------------------------------
-- Transitions
---------------------------------------------------------------------------
function Gallery:_go(instance, context, kind, apply)
    local appdock = context.manager and context.manager.appdock
    if not InkUI.canTransition(appdock, context) then
        apply()
        context.requestRebuild("ui")
        return
    end
    local d = context.dimen
    local area = { x = d.x or 0, y = d.y or 0, w = d.w, h = d.h }
    local common = {
        appdock = appdock, mid = apply, pane_x = area.x, pane_y = area.y,
        build_new = function() return self:buildPane(instance, context) end,
        done = function() InkUI.quietRebuild(context, instance) end,
        instant = function() context.requestRebuild("ui") end,
    }
    if kind == "next" or kind == "prev" or kind == "up" or kind == "down" then
        common.rect = area
        if kind == "next" then common.direction = "left"
        elseif kind == "prev" then common.direction = "right"
        else common.direction = kind end
        InkUI.push(common)
    else
        common.origin = LAST_TAP or { x = area.x + area.w / 2, y = area.y + area.h / 2 }
        common.pal = InkUI.palette(Theme, appdock)
        common.direction = kind == "open" and "down" or "up"
        InkUI.flood(common)
    end
    LAST_TAP = nil
end

-- Rebuilds without a full refresh and refreshes only the given regions.
function Gallery:_patch(context, instance, regions)
    local rebuilt = InkUI.quietRebuild(context, instance)
    if not rebuilt then context.requestRebuild("ui") return end
    local d = context.dimen
    for _, r in ipairs(regions or {}) do
        context.requestRefresh("ui", Geom:new{ x = (d.x or 0) + r.x, y = (d.y or 0) + r.y, w = r.w, h = r.h })
    end
end

---------------------------------------------------------------------------
-- Thumbnail job (runs after a page is shown)
---------------------------------------------------------------------------
function Gallery:_kickThumbs(instance, st)
    if st.kick_fn then UIManager:unschedule(st.kick_fn) end
    local serial = st.build_serial
    st.kick_fn = function()
        st.kick_fn = nil
        if st.build_serial ~= serial then return end
        self:_thumbStep(instance, st, serial, 0)
    end
    UIManager:scheduleIn(0.45, st.kick_fn)
end

function Gallery:_thumbStep(instance, st, serial, tries)
    if st.build_serial ~= serial or st.view == "viewer" then return end
    local busy = InkUI._busy or (Anim and Anim._busy)
    if busy then
        if tries < 40 then
            UIManager:scheduleIn(0.25, function() self:_thumbStep(instance, st, serial, tries + 1) end)
        end
        return
    end
    local cell
    for _, candidate in ipairs(st.cells) do
        if not candidate.finished then cell = candidate break end
    end
    if not cell then return end
    cell.finished = true
    local context = st.context
    local appdock = context and context.manager and context.manager.appdock
    local function continue()
        UIManager:scheduleIn(0.02, function() self:_thumbStep(instance, st, serial, 0) end)
    end
    local bb = getThumb(cell.path, cell.tw, cell.th, true)
    if not bb then
        cell.failed = true
        return continue()
    end
    cell.bb = bb
    local slot = st.rects[cell.key]
    if not slot or st.build_serial ~= serial then return continue() end
    popIn(appdock, st.pal or fallbackPalette(), cell, slot, continue)
end

-- Registers a picture slot; returns the buffer if its thumbnail is ready.
function Gallery:_registerCell(st, key, path, tw, th, paintFn)
    local cell = { key = key, path = path, tw = tw, th = th }
    cell.bb = getThumb(path, tw, th, false)
    if not cell.bb and thumbFailed(path, tw, th) then cell.failed = true end
    cell.finished = cell.bb ~= nil or cell.failed == true
    cell.paint = function(bb, x, y, w, h) paintFn(cell, bb, x, y, w, h) end
    st.cells[#st.cells + 1] = cell
    return cell
end

---------------------------------------------------------------------------
-- Pager
---------------------------------------------------------------------------
local function pager(root, st, pal, W, H, footer_h, page, pages, on_prev, on_next)
    local fy = H - footer_h
    local bh = scale(40)
    local by = fy + floor((footer_h - bh) / 2)
    local margin = scale(14)
    local bw = scale(64)
    pill(root, margin, by, bw, bh, "‹", page > 1, pal, on_prev)
    pill(root, W - margin - bw, by, bw, bh, "›", page < pages, pal, on_next)
    add(root, Paint:new{
        w = W - 2 * (margin + bw + scale(10)), h = bh,
        painter = function(bb, x, y, w, h)
            if pages <= 9 then
                local dot, act = scale(9), scale(26)
                local total = (pages - 1) * (dot + scale(8)) + act
                local cx = x + floor((w - total) / 2)
                for i = 1, pages do
                    if i == page then
                        InkUI.roundedRect(bb, cx, y + floor((h - dot) / 2), act, dot, pal.accent, floor(dot / 2))
                        cx = cx + act + scale(8)
                    else
                        InkUI.disc(bb, cx + dot / 2, y + h / 2, dot / 2, pal.outline)
                        cx = cx + dot + scale(8)
                    end
                end
            else
                centerText(bb, string.format("%d / %d", page, pages), x, y, w, h, scale(13), pal.ink2, true)
            end
        end,
    }, margin + bw + scale(10), by)
end

---------------------------------------------------------------------------
-- Views
---------------------------------------------------------------------------
function Gallery:_buildAlbums(instance, context, st, root, W, H, pal)
    local margin, gap = scale(14), scale(12)
    local header_h = scale(86)
    local footer_h = scale(58)

    local list = st.scanned and self:_albumList(st) or {}
    local photo_count = #(st.all_paths or {})
    local real_albums = #(st.albums or {})

    -- Header
    add(root, Paint:new{
        w = W, h = header_h,
        painter = function(bb, x, y, w, h)
            drawText(bb, T("Galerie", "Gallery"), x + margin, y + scale(12), scale(27), pal.ink, true, w - 2 * margin - scale(110), "cfont")
            local sub = st.scanned and string.format(T("%d Fotos · %d Alben", "%d photos · %d albums"), photo_count, real_albums)
                or T("Suche Bilder …", "Looking for pictures …")
            drawText(bb, sub, x + margin, y + scale(52), scale(12), pal.ink2, false, w - 2 * margin - scale(110))
            rect(bb, x + margin, y + h - scale(8), scale(54), scale(4), pal.accent)
        end,
    }, 0, 0)
    local bsz = scale(44)
    iconButton(root, W - margin - bsz, scale(14), bsz, "refresh", {
        bg = pal.variant, fg = pal.ink,
        callback = function()
            st.scanned = false
            st.album_page = 1
            context.requestRebuild("ui")
        end,
    })
    iconButton(root, W - margin - 2 * bsz - scale(8), scale(14), bsz, "play", {
        bg = pal.accent, fg = pal.on_accent, icon_scale = .5,
        callback = function() self:startSlideshow(instance, context, { paths = st.all_paths, title = T("Alle Fotos", "All photos") }) end,
    })

    if not st.scanned then
        add(root, Paint:new{
            w = W, h = H - header_h - footer_h,
            painter = function(bb, x, y, w, h)
                Icon.photo(bb, x + (w - scale(90)) / 2, y + h / 2 - scale(80), scale(90), pal.outline)
                centerText(bb, T("Bilder werden gesucht …", "Searching for pictures …"), x, y + h / 2 + scale(20), w, scale(30), scale(15), pal.ink2, false)
            end,
        }, 0, header_h)
        return
    end

    -- Cards
    local cols = (W > H * 1.15) and 3 or 2
    local card_w = floor((W - 2 * margin - (cols - 1) * gap) / cols)
    local stack = scale(9)
    local cover_h = floor(card_w * 0.74)
    local text_h = scale(52)
    local card_h = stack + cover_h + text_h
    local area_h = H - header_h - footer_h
    local rows = max(1, floor((area_h + gap) / (card_h + gap)))
    local per_page = rows * cols
    local pages = max(1, math.ceil(#list / per_page))
    if st.album_page > pages then st.album_page = pages end
    local first = (st.album_page - 1) * per_page + 1
    local radius = scale(14)

    for index = first, min(#list, first + per_page - 1) do
        local album = list[index]
        local slot = index - first
        local col, row = slot % cols, floor(slot / cols)
        local cx = margin + col * (card_w + gap)
        local cy = header_h + row * (card_h + gap)
        local cover_path = album.paths[1]
        local cell_info
        local function paintCard(cell, bb, x, y, w, h)
            local bg = pal.background
            -- the pile of cards behind the cover
            local inset1, inset2 = radius + scale(2), radius + scale(12)
            rr(bb, x + inset2, y, w - 2 * inset2, scale(30), mix(pal.outline, bg, .62), scale(8))
            rr(bb, x + inset1, y + scale(4), w - 2 * inset1, scale(30), mix(pal.outline, bg, .38), scale(8))
            local fx, fy = x, y + stack
            if cell and cell.bb then
                rr(bb, fx, fy, w, cover_h, pal.variant, radius)
                bb:blitFrom(cell.bb, fx, fy, 0, 0, w, cover_h)
                roundOff(bb, fx, fy, w, cover_h, radius, bg)
            else
                rr(bb, fx, fy, w, cover_h, pal.variant, radius)
                local isz = floor(min(w, cover_h) * .34)
                if album.kind == "fav" then
                    Icon.heart(bb, fx + (w - isz) / 2, fy + (cover_h - isz) / 2, isz, RED, pal.variant, true)
                else
                    Icon.photo(bb, fx + (w - isz) / 2, fy + (cover_h - isz) / 2, isz, pal.outline)
                end
            end
            if album.kind == "fav" and cell and cell.bb then
                InkUI.disc(bb, fx + scale(22), fy + scale(22), scale(15), WHITE)
                Icon.heart(bb, fx + scale(22) - scale(9), fy + scale(22) - scale(9), scale(18), RED, WHITE, true)
            end
            local ty = fy + cover_h + scale(7)
            drawText(bb, album.title, x + scale(4), ty, scale(15), pal.ink, true, w - scale(8), "cfont")
            local count_text = album.count == 0 and T("Noch leer", "Empty")
                or string.format(album.count == 1 and T("%d Foto", "%d photo") or T("%d Fotos", "%d photos"), album.count)
            drawText(bb, count_text, x + scale(4), ty + scale(24), scale(11), pal.ink2, false, w - scale(8))
        end
        if cover_path then
            cell_info = self:_registerCell(st, "album" .. index, cover_path, card_w, cover_h, paintCard)
        end
        local card = Cell:new{
            w = card_w, h = card_h, sink = st.rects, key = "album" .. index,
            painter = function(bb, x, y, w, h) paintCard(cell_info, bb, x, y, w, h) end,
            callback = function()
                self:_go(instance, context, "open", function()
                    st.view, st.album, st.page = "grid", album, 1
                end)
            end,
        }
        add(root, card, cx, cy)
    end

    if pages > 1 then
        pager(root, st, pal, W, H, footer_h, st.album_page, pages,
            function()
                if st.album_page > 1 then
                    self:_go(instance, context, "prev", function() st.album_page = st.album_page - 1 end)
                end
            end,
            function()
                if st.album_page < pages then
                    self:_go(instance, context, "next", function() st.album_page = st.album_page + 1 end)
                end
            end)
    end
    st.page_count = pages
end

function Gallery:_gridMetrics(W, H)
    local margin, gap = scale(14), scale(10)
    local header_h = scale(86)
    local footer_h = scale(58)
    local cols = (W > H * 1.15) and 5 or 3
    local ts = floor((W - 2 * margin - (cols - 1) * gap) / cols)
    local area_h = H - header_h - footer_h
    local rows = max(1, floor((area_h + gap) / (ts + gap)))
    return { margin = margin, gap = gap, header_h = header_h, footer_h = footer_h, cols = cols, ts = ts, rows = rows, per_page = cols * rows }
end

function Gallery:_buildGrid(instance, context, st, root, W, H, pal)
    local album = st.album
    local paths = album and album.paths or {}
    local m = self:_gridMetrics(W, H)
    local pages = max(1, math.ceil(#paths / m.per_page))
    if st.page > pages then st.page = pages end
    local first = (st.page - 1) * m.per_page + 1
    local tt = m.ts - scale(4)
    local radius = scale(12)

    add(root, Paint:new{
        w = W, h = m.header_h,
        painter = function(bb, x, y, w, h)
            drawText(bb, album and album.title or "", x + m.margin + scale(56), y + scale(11), scale(23), pal.ink, true, w - 2 * m.margin - scale(130), "cfont")
            local sub = string.format(#paths == 1 and T("%d Foto", "%d photo") or T("%d Fotos", "%d photos"), #paths)
            drawText(bb, sub, x + m.margin + scale(56), y + scale(48), scale(12), pal.ink2, false, w - 2 * m.margin - scale(130))
            rect(bb, x + m.margin + scale(56), y + h - scale(8), scale(54), scale(4), pal.accent)
        end,
    }, 0, 0)
    local bsz = scale(44)
    iconButton(root, m.margin, scale(14), bsz, "back", {
        bg = pal.variant, fg = pal.ink, icon_scale = .5,
        callback = function() self:backToAlbums(instance, context) end,
    })
    iconButton(root, W - m.margin - bsz, scale(14), bsz, "play", {
        bg = pal.accent, fg = pal.on_accent, icon_scale = .5,
        callback = function() if #paths > 0 then self:startSlideshow(instance, context, album, 1) end end,
        hold = function() self:showIntervalDialog(instance, context) end,
    })

    if #paths == 0 then
        add(root, Paint:new{
            w = W, h = H - m.header_h - m.footer_h,
            painter = function(bb, x, y, w, h)
                local isz = scale(86)
                if album and album.kind == "fav" then Icon.heart(bb, x + (w - isz) / 2, y + h / 2 - scale(90), isz, pal.outline, pal.background, false)
                else Icon.photo(bb, x + (w - isz) / 2, y + h / 2 - scale(90), isz, pal.outline) end
                local text = (album and album.kind == "fav")
                    and T("Noch keine Favoriten.\nTippe im Foto auf das Herz.", "No favorites yet.\nTap the heart on a photo.")
                    or T("Keine Bilder in diesem Album.", "No pictures in this album.")
                local line = 0
                for part in (text .. "\n"):gmatch("(.-)\n") do
                    centerText(bb, part, x, y + h / 2 + scale(10) + line * scale(26), w, scale(26), scale(14), pal.ink2, false)
                    line = line + 1
                end
            end,
        }, 0, m.header_h)
        return
    end

    for index = first, min(#paths, first + m.per_page - 1) do
        local path = paths[index]
        local slot = index - first
        local col, row = slot % m.cols, floor(slot / m.cols)
        local x = m.margin + col * (m.ts + m.gap)
        local y = m.header_h + row * (m.ts + m.gap)
        local key = "tile" .. index
        local is_fav = st.favs[path] == true
        local function paintTile(cell, bb, px, py, w, h)
            local bg = pal.background
            rr(bb, px + scale(3), py + scale(3), tt, tt, mix(pal.outline, bg, .5), radius)
            if cell and cell.bb then
                bb:blitFrom(cell.bb, px, py, 0, 0, tt, tt)
                roundOff(bb, px, py, tt, tt, radius, bg)
            else
                rr(bb, px, py, tt, tt, pal.variant, radius)
                local isz = floor(tt * .34)
                Icon.photo(bb, px + (tt - isz) / 2, py + (tt - isz) / 2, isz, pal.outline)
                if cell and cell.failed then
                    centerText(bb, "!", px, py + tt * .62, tt, scale(24), scale(16), pal.ink2, true)
                end
            end
            if is_fav then
                InkUI.disc(bb, px + tt - scale(19), py + scale(19), scale(14), WHITE)
                Icon.heart(bb, px + tt - scale(19) - scale(9), py + scale(19) - scale(9), scale(18), RED, WHITE, true)
            end
        end
        local cell_info = self:_registerCell(st, key, path, tt, tt, paintTile)
        local tile = Cell:new{
            w = m.ts, h = m.ts, sink = st.rects, key = key,
            painter = function(bb, px, py, w, h) paintTile(cell_info, bb, px, py, w, h) end,
            callback = function()
                self:_go(instance, context, "open", function()
                    st.view, st.index, st.chrome = "viewer", index, true
                end)
            end,
            hold_callback = function() self:showPhotoMenu(instance, context, path, index) end,
        }
        add(root, tile, x, y)
    end

    if pages > 1 then
        pager(root, st, pal, W, H, m.footer_h, st.page, pages,
            function()
                if st.page > 1 then self:_go(instance, context, "prev", function() st.page = st.page - 1 end) end
            end,
            function()
                if st.page < pages then self:_go(instance, context, "next", function() st.page = st.page + 1 end) end
            end)
    end
    st.page_count = pages
end

local function buildPhoto(path, w, h, fill)
    if fill then
        local iw, ih = imageSize(path)
        if iw and ih then
            local ok, image = pcall(ImageWidget.new, ImageWidget, {
                file = path, width = w, height = h, scale_factor = max(w / iw, h / ih),
                center_x_ratio = .5, center_y_ratio = .5, alpha = true, original_in_nightmode = true,
            })
            if ok and image then return image end
        end
    end
    return Wallpaper.buildPath(path, w, h, true)
end

function Gallery:_buildViewer(instance, context, st, root, W, H, pal)
    local paths = st.album and st.album.paths or {}
    local n = #paths
    if st.index > n then st.index = n end
    if st.index < 1 then st.index = 1 end
    local path = paths[st.index]
    local bar_h = scale(66)
    local fill = st.fill
    local show_chrome = st.chrome and not st.slideshow

    add(root, Paint:new{ w = W, h = H, painter = function(bb, x, y, w, h) rect(bb, x, y, w, h, BLACK) end }, 0, 0)

    local ay, ah = bar_h, H - 2 * bar_h
    if fill then ay, ah = 0, H end
    local image = path and buildPhoto(path, W, ah, fill) or nil
    if image then
        add(root, image, 0, ay)
    else
        add(root, Paint:new{
            w = W, h = H,
            painter = function(bb, x, y, w, h)
                centerText(bb, T("Bild konnte nicht geladen werden.", "Could not load this picture."), x, y, w, h, scale(15), BAR_DIM, false)
            end,
        }, 0, 0)
    end

    if show_chrome then
        local name = baseName(path)
        add(root, Paint:new{
            w = W, h = bar_h,
            painter = function(bb, x, y, w, h)
                rect(bb, x, y, w, h, BAR)
                drawText(bb, string.format("%d / %d", st.index, n), x + scale(70), y + scale(10), scale(17), WHITE, true, w - scale(90))
                drawText(bb, name, x + scale(70), y + scale(36), scale(11), BAR_DIM, false, w - scale(90))
            end,
        }, 0, 0)
        iconButton(root, scale(8), floor((bar_h - scale(52)) / 2), scale(52), "back", {
            fg = WHITE, icon_scale = .5,
            callback = function() self:closeViewer(instance, context) end,
        })

        local is_fav = path and st.favs[path] == true
        local slots = {
            { kind = "heart", label = T("Favorit", "Favorite"), flag = is_fav, fg = is_fav and RED or WHITE,
              fn = function() self:toggleFavorite(instance, context, path, true) end },
            { kind = st.slideshow and "pause" or "play", label = T("Diashow", "Slideshow"), fg = WHITE,
              fn = function() self:startSlideshow(instance, context, st.album, st.index) end,
              hold = function() self:showIntervalDialog(instance, context) end },
            { kind = "fit", label = fill and T("Einpassen", "Fit") or T("Füllen", "Fill"), flag = fill, fg = WHITE,
              fn = function()
                  st.fill = not st.fill
                  self:_patchViewerFull(instance, context)
              end },
            { kind = "info", label = "Info", fg = WHITE, fn = function() self:showInfo(path) end },
            { kind = "wall", label = T("Hintergrund", "Wallpaper"), fg = WHITE,
              fn = function() self:setWallpaper(context, path) end },
        }
        local slot_w = floor(W / #slots)
        add(root, Paint:new{ w = W, h = bar_h, painter = function(bb, x, y, w, h) rect(bb, x, y, w, h, BAR) end }, 0, H - bar_h)
        for i, slot in ipairs(slots) do
            local cell = Cell:new{
                w = slot_w, h = bar_h, callback = slot.fn, hold_callback = slot.hold,
                painter = function(bb, x, y, w, h)
                    local isz = scale(26)
                    local fn = Icon[slot.kind]
                    if fn then fn(bb, x + (w - isz) / 2, y + scale(7), isz, slot.fg, BAR, slot.flag) end
                    centerText(bb, slot.label, x, y + scale(36), w, scale(20), scale(9), BAR_DIM, false)
                end,
            }
            add(root, cell, (i - 1) * slot_w, H - bar_h)
        end
    end

    -- Warm the cache for the neighbours so swiping feels instant.
    if st.prefetch_fn then UIManager:unschedule(st.prefetch_fn) end
    st.prefetch_fn = function()
        st.prefetch_fn = nil
        if st.view ~= "viewer" or InkUI._busy or (Anim and Anim._busy) then return end
        for _, delta in ipairs({ 1, -1 }) do
            local neighbour = paths[st.index + delta]
            if neighbour and not fill then
                local ok, warmed = pcall(Wallpaper.buildPath, neighbour, W, ah, true)
                if ok and warmed and warmed.free then pcall(warmed.free, warmed) end
            end
        end
    end
    UIManager:scheduleIn(0.8, st.prefetch_fn)
end

-- Fit/fill changes the whole picture: rebuild with a fast refresh.
function Gallery:_patchViewerFull(instance, context)
    context.requestRebuild("fast")
end

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------
function Gallery:backToAlbums(instance, context)
    local st = self:_state(instance, context)
    self:_go(instance, context, "back", function()
        st.view, st.album, st.page = "albums", nil, 1
    end)
end

function Gallery:closeViewer(instance, context)
    local st = self:_state(instance, context)
    self:stopSlideshow(instance, context, true)
    self:_go(instance, context, "back", function()
        st.view = "grid"
        st.chrome = true
        local per_page = self:_gridMetrics(context.dimen.w, context.dimen.h).per_page
        st.page = max(1, math.ceil(st.index / per_page))
    end)
end

function Gallery:onBack(instance)
    local st = instance and instance.gallery
    local context = st and st.context
    if not st or not context then return false end
    if st.view == "viewer" then
        self:closeViewer(instance, context)
        return true
    elseif st.view == "grid" then
        self:backToAlbums(instance, context)
        return true
    end
    return false
end

function Gallery:onClose(instance)
    local st = instance and instance.gallery
    if not st then return end
    st.slideshow = false
    if st.tick_fn then UIManager:unschedule(st.tick_fn) st.tick_fn = nil end
    if st.kick_fn then UIManager:unschedule(st.kick_fn) st.kick_fn = nil end
    if st.prefetch_fn then UIManager:unschedule(st.prefetch_fn) st.prefetch_fn = nil end
    st.build_serial = st.build_serial + 1
end

function Gallery:toggleFavorite(instance, context, path, in_viewer)
    local st = self:_state(instance, context)
    if not path then return end
    local now_fav = not st.favs[path]
    st.favs[path] = now_fav or nil
    self:_saveFavorites(st)
    local d = context.dimen
    local W, H = d.w, d.h
    local function finish()
        local bar_h = scale(66)
        if in_viewer then
            self:_patch(context, instance, { { x = 0, y = H - bar_h, w = W, h = bar_h } })
        else
            context.requestRebuild("ui")
        end
    end
    if now_fav and in_viewer then
        local appdock = context.manager and context.manager.appdock
        heartBurst(appdock, (d.x or 0) + W / 2, (d.y or 0) + H / 2, scale(96), finish)
    else
        finish()
    end
end

function Gallery:setWallpaper(context, path)
    local appdock = context.manager and context.manager.appdock
    if appdock and appdock.setWallpaper and Wallpaper.isValidPath(path) then
        local ok = pcall(appdock.setWallpaper, appdock, path, true)
        UIManager:show(InfoMessage:new{
            text = ok and T("Als Hintergrund gesetzt.", "Set as wallpaper.") or T("Hintergrund konnte nicht gesetzt werden.", "Could not set the wallpaper."),
            duration = 2, loading = false,
        })
    end
end

function Gallery:showInfo(path)
    if not path then return end
    local attr = lfs.attributes(path) or {}
    local lines = { baseName(path), "" }
    lines[#lines + 1] = T("Ordner: ", "Folder: ") .. baseName((path:gsub("/[^/]*$", "")))
    local iw, ih = imageSize(path)
    if iw then lines[#lines + 1] = T("Größe: ", "Size: ") .. iw .. " × " .. ih .. " px" end
    lines[#lines + 1] = T("Dateigröße: ", "File size: ") .. formatBytes(attr.size)
    if attr.modification then
        lines[#lines + 1] = T("Datum: ", "Date: ") .. os.date("%d.%m.%Y %H:%M", attr.modification)
    end
    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n"), duration = 0, loading = false })
end

function Gallery:showPhotoMenu(instance, context, path, index)
    local st = self:_state(instance, context)
    local dialog
    local function act(fn) return function() UIManager:close(dialog) fn() end end
    dialog = ButtonDialog:new{
        title = baseName(path),
        buttons = {
            { { text = T("Öffnen", "Open"), callback = act(function()
                self:_go(instance, context, "open", function() st.view, st.index, st.chrome = "viewer", index, true end)
            end) } },
            { { text = st.favs[path] and T("Aus Favoriten entfernen", "Remove from favorites") or T("Zu Favoriten", "Add to favorites"),
                callback = act(function() self:toggleFavorite(instance, context, path, false) end) } },
            { { text = T("Als Hintergrund", "Set as wallpaper"), callback = act(function() self:setWallpaper(context, path) end) } },
            { { text = "Info", callback = act(function() self:showInfo(path) end) } },
        },
        rows_per_page = { 4, 5, 6 },
    }
    UIManager:show(dialog)
end

function Gallery:showIntervalDialog(instance, context)
    local st = self:_state(instance, context)
    local dialog
    local buttons = {}
    for _, seconds in ipairs({ 4, 8, 15, 30 }) do
        buttons[#buttons + 1] = { { text = (st.interval == seconds and "• " or "") .. seconds .. " " .. T("Sekunden", "seconds"),
            callback = function()
                UIManager:close(dialog)
                st.interval = seconds
                saveSetting("interval", seconds)
            end } }
    end
    dialog = ButtonDialog:new{ title = T("Zeit pro Bild", "Time per picture"), buttons = buttons, rows_per_page = { 4, 5, 6 } }
    UIManager:show(dialog)
end

---------------------------------------------------------------------------
-- Slideshow
---------------------------------------------------------------------------
function Gallery:startSlideshow(instance, context, album, from_index)
    local st = self:_state(instance, context)
    if st.slideshow then return self:stopSlideshow(instance, context) end
    local paths = album and album.paths or {}
    if #paths == 0 then
        UIManager:show(InfoMessage:new{ text = T("Keine Bilder für die Diashow.", "No pictures for the slideshow."), duration = 2, loading = false })
        return
    end
    st.slide_count = 0
    self:_go(instance, context, "open", function()
        st.album = album
        st.index = from_index or 1
        st.view, st.slideshow, st.chrome = "viewer", true, false
    end)
    self:_scheduleTick(instance, context, st)
end

function Gallery:_scheduleTick(instance, context, st)
    if st.tick_fn then UIManager:unschedule(st.tick_fn) end
    local function tick()
        st.tick_fn = nil
        if not st.slideshow or st.view ~= "viewer" then return end
        if InkUI._busy or (Anim and Anim._busy) then
            st.tick_fn = tick
            UIManager:scheduleIn(0.3, tick)
            return
        end
        local paths = st.album and st.album.paths or {}
        if #paths == 0 then return end
        local target = st.index + 1
        if target > #paths then target = 1 end
        local style = SLIDE_STYLES[(st.slide_count % #SLIDE_STYLES) + 1]
        st.slide_count = st.slide_count + 1
        self:_go(instance, context, style, function() st.index = target end)
        st.tick_fn = tick
        UIManager:scheduleIn(max(3, st.interval), tick)
    end
    st.tick_fn = tick
    UIManager:scheduleIn(max(3, st.interval) + 0.6, tick)
end

function Gallery:stopSlideshow(instance, context, silent)
    local st = self:_state(instance, context)
    if st.tick_fn then UIManager:unschedule(st.tick_fn) st.tick_fn = nil end
    if not st.slideshow then return end
    st.slideshow = false
    st.chrome = true
    if not silent then context.requestRebuild("ui") end
end

---------------------------------------------------------------------------
-- Pane
---------------------------------------------------------------------------
function Gallery:buildPane(instance, context)
    local st = self:_state(instance, context)
    local W, H = context.dimen.w, context.dimen.h
    local pal = getPalette(context)
    st.pal = pal
    st.build_serial = st.build_serial + 1
    st.cells, st.rects = {}, {}

    local pane = InputContainer:new{ dimen = Geom:new{ w = W, h = H } }
    local root = OverlapGroup:new{ dimen = Geom:new{ w = W, h = H }, allow_mirroring = false }
    add(root, Paint:new{
        w = W, h = H,
        painter = function(bb, x, y, w, h) rect(bb, x, y, w, h, st.view == "viewer" and BLACK or pal.background) end,
    }, 0, 0)
    pane[1] = root

    if not st.scanned and not st.scanning and st.view ~= "viewer" then
        UIManager:nextTick(function() UIManager:scheduleIn(0.1, function() self:_scan(instance) end) end)
    end

    -- Swipes and edge taps -------------------------------------------------
    pane.ges_events = {
        SwipeGallery = { GestureRange:new{ ges = "swipe", range = function() return pane.dimen end } },
        TapGallery = { GestureRange:new{ ges = "tap", range = function() return pane.dimen end } },
    }
    function pane.onSwipeGallery(_, _, ges)
        local dir = ges and ges.direction
        if st.view == "viewer" then
            if st.slideshow then self:stopSlideshow(instance, context) return true end
            local n = st.album and #st.album.paths or 0
            if dir == "west" and st.index < n then
                self:_go(instance, context, "next", function() st.index = st.index + 1 end)
            elseif dir == "east" and st.index > 1 then
                self:_go(instance, context, "prev", function() st.index = st.index - 1 end)
            elseif dir == "south" then
                self:closeViewer(instance, context)
            elseif dir == "north" then
                local path = st.album and st.album.paths[st.index]
                if path then self:toggleFavorite(instance, context, path, true) end
            else
                return false
            end
            return true
        elseif st.view == "grid" then
            local pages = st.page_count or 1
            if dir == "west" and st.page < pages then
                self:_go(instance, context, "next", function() st.page = st.page + 1 end)
            elseif dir == "east" then
                if st.page > 1 then self:_go(instance, context, "prev", function() st.page = st.page - 1 end)
                else self:backToAlbums(instance, context) end
            else
                return false
            end
            return true
        else
            local pages = st.page_count or 1
            if dir == "west" and st.album_page < pages then
                self:_go(instance, context, "next", function() st.album_page = st.album_page + 1 end)
            elseif dir == "east" and st.album_page > 1 then
                self:_go(instance, context, "prev", function() st.album_page = st.album_page - 1 end)
            else
                return false
            end
            return true
        end
    end
    function pane.onTapGallery(_, _, ges)
        if st.view ~= "viewer" then return false end
        if st.slideshow then
            self:stopSlideshow(instance, context)
            return true
        end
        local pos = ges and ges.pos
        local px = pos and (pos.x - (pane.dimen.x or 0)) or W / 2
        local n = st.album and #st.album.paths or 0
        if px < W * 0.22 and st.index > 1 then
            self:_go(instance, context, "prev", function() st.index = st.index - 1 end)
        elseif px > W * 0.78 and st.index < n then
            self:_go(instance, context, "next", function() st.index = st.index + 1 end)
        else
            st.chrome = not st.chrome
            local bar_h = scale(66)
            self:_patch(context, instance, { { x = 0, y = 0, w = W, h = bar_h }, { x = 0, y = H - bar_h, w = W, h = bar_h } })
        end
        return true
    end

    if st.view == "viewer" and st.album and #st.album.paths > 0 then
        self:_buildViewer(instance, context, st, root, W, H, pal)
    elseif st.view == "grid" and st.album then
        self:_buildGrid(instance, context, st, root, W, H, pal)
        self:_kickThumbs(instance, st)
    else
        st.view = "albums"
        self:_buildAlbums(instance, context, st, root, W, H, pal)
        self:_kickThumbs(instance, st)
    end
    return pane
end

-- Shared building blocks for sibling DApps (the music player uses the same look).
Gallery.UI = {
    Paint = Paint, Cell = Cell, add = add, drawText = drawText, textSize = textSize, centerText = centerText,
    rect = rect, rr = rr, mix = mix, Icon = Icon, iconButton = iconButton, pill = pill, scale = scale, T = T,
    getPalette = getPalette, roundOff = roundOff, drawHeart = drawHeart, baseName = baseName, getThumb = getThumb,
    storageRoots = storageRoots, frame = frame, animationsOn = animationsOn, clampRegion = clampRegion,
    RED = RED, BLACK = BLACK, WHITE = WHITE, hash = hash, be32 = be32, THUMB_DIR = THUMB_DIR,
}

return Gallery
