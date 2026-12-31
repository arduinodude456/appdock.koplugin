--[[--
AppDock Music: a local music player in the InkUI design language.

Library   songs / albums / artists, covers from the files (MP3 ID3 "APIC", FLAC pictures,
          cover.jpg in the folder), metadata index cached on disk.
Playing   big rounded cover, live progress with seeking, equalizer bars, shuffle / repeat,
          swipe the cover for the next / previous track, mini player in the library.

Playback backends (the first one that exists is used):
  wav      ffmpeg decodes a track once into a cached WAV (the next track is prepared in the
           background), which the existing AppDock audio output plays (Kobo gst/aplay/tinyplay)
  direct   mpv, ffplay or mpg123 when installed (desktop Linux)
  android  Android tablets: the track is handed to the system music app (VIEW intent)

State lives in instance.music; options in <settings>/appdock_music.lua, the metadata
index in <settings>/appdock_music_index.lua.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local UIManager = require("ui/uimanager")
local AppDockDialogs = require("appdock_dialogs")
local Wallpaper = require("appdock_wallpaper")
local InkUI = require("appdock_inkui")
local Gallery = require("appdock_gallery")
local ok_anim, Anim = pcall(require, "appdock_anim")
if not ok_anim then Anim = nil end
local bit = require("bit")
local logger = require("logger")
local util = require("util")
local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then lfs = require("lfs") end

local UI = Gallery.UI
local Paint, Cell, add = UI.Paint, UI.Cell, UI.add
local drawText, textSize, centerText = UI.drawText, UI.textSize, UI.centerText
local rect, rr, mix, Icon = UI.rect, UI.rr, UI.mix, UI.Icon
local iconButton, pill, scale, T = UI.iconButton, UI.pill, UI.scale, UI.T
local getPalette, roundOff, baseName = UI.getPalette, UI.roundOff, UI.baseName
local BLACK, WHITE, RED = UI.BLACK, UI.WHITE, UI.RED
local InfoMessage, ButtonDialog = AppDockDialogs.InfoMessage, AppDockDialogs.ButtonDialog
local Screen = Device.screen
local floor, max, min = math.floor, math.max, math.min

local CACHE_DIR = DataStorage:getDataDir() .. "/cache/appdock_music"
local COVER_DIR = CACHE_DIR .. "/covers"
local AUDIO_EXT = { mp3 = true, flac = true, ogg = true, oga = true, opus = true, m4a = true, aac = true, wav = true, wma = true }
local SKIP_DIRS = {
    koreader = true, docklauncher = true, appdock = true, fonts = true, cache = true, node_modules = true,
    ["system volume information"] = true, ["$recycle.bin"] = true, lost = true,
}
local PRIORITY_DIRS = { "Music", "Musik", "Download", "Downloads", "Podcasts", "Audiobooks", "Hörbücher", "Documents" }
local SCAN_NODE_LIMIT = 30000
local SCAN_DEPTH = 6
local MIN_AUDIO_BYTES = 30 * 1024
local MAX_TRACKS = 6000
local META_CHUNK = 14
local FOLDER_ART = { "cover", "folder", "front", "albumart", "album", "Cover", "Folder", "Front", "AlbumArt" }
local COVER_COLORS = {
    { 255, 143, 94 }, { 94, 160, 255 }, { 120, 200, 140 }, { 190, 130, 240 }, { 245, 190, 70 }, { 240, 110, 150 },
}

local Music = {}
Music.__index = Music
-- Transitions and partial refreshes work exactly like in the gallery.
Music._go = Gallery._go
Music._patch = Gallery._patch

local function shellQuote(value) return "'" .. tostring(value):gsub("'", "'\\''") .. "'" end

local function fmtTime(seconds)
    seconds = max(0, floor(tonumber(seconds) or 0))
    return string.format("%d:%02d", floor(seconds / 60), seconds % 60)
end

local function nowClock()
    local ok, socket = pcall(require, "socket")
    if ok and socket and socket.gettime then return socket.gettime() end
    return os.time()
end

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------
local stores = {}
local function openStore(name)
    if stores[name] then return stores[name] end
    local LuaSettings = require("luasettings")
    stores[name] = LuaSettings:open(DataStorage:getSettingsDir() .. "/" .. name .. ".lua")
    return stores[name]
end
local function setting(key, default)
    local ok, value = pcall(function() return openStore("appdock_music"):readSetting(key) end)
    if ok and value ~= nil then return value end
    return default
end
local function saveSetting(key, value)
    pcall(function()
        local s = openStore("appdock_music")
        s:saveSetting(key, value)
        s:flush()
    end)
end

---------------------------------------------------------------------------
-- Tag parsing (ID3v1/v2, FLAC) and MPEG duration
---------------------------------------------------------------------------
local function utf8char(cp)
    if cp < 0x80 then return string.char(cp)
    elseif cp < 0x800 then return string.char(0xC0 + floor(cp / 64), 0x80 + cp % 64)
    elseif cp < 0x10000 then return string.char(0xE0 + floor(cp / 4096), 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64) end
    return string.char(0xF0 + floor(cp / 262144), 0x80 + floor(cp / 4096) % 64, 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
end

local function latin1ToUtf8(s)
    return (s:gsub("[\128-\255]", function(c) return utf8char(c:byte()) end))
end

local function utf16ToUtf8(s, big)
    local out, i = {}, 1
    local function unit(at)
        local a, b = s:byte(at, at + 1)
        if not b then return nil end
        if big then return a * 256 + b end
        return b * 256 + a
    end
    while i < #s do
        local u = unit(i)
        i = i + 2
        if not u or u == 0 then break end
        if u >= 0xD800 and u < 0xDC00 then
            local lo = unit(i)
            if lo and lo >= 0xDC00 and lo < 0xE000 then
                u = 0x10000 + (u - 0xD800) * 1024 + (lo - 0xDC00)
                i = i + 2
            end
        end
        out[#out + 1] = utf8char(u)
    end
    return table.concat(out)
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

local function decodeText(data)
    local enc = data:byte(1) or 0
    local body = data:sub(2)
    local text
    if enc == 0 then
        text = latin1ToUtf8(body:match("^[^%z]*"))
    elseif enc == 1 then
        local bom = body:sub(1, 2)
        local big = bom == "\254\255"
        if bom == "\254\255" or bom == "\255\254" then body = body:sub(3) end
        text = utf16ToUtf8(body, big)
    elseif enc == 2 then
        text = utf16ToUtf8(body, true)
    else
        text = body:match("^[^%z]*")
    end
    return trim(text or "")
end

local function syncsafe(a, b, c, d)
    return a * 2097152 + b * 16384 + c * 128 + d
end

local TEXT_FRAMES = {
    TIT2 = "t", TT2 = "t", TPE1 = "a", TP1 = "a", TALB = "al", TAL = "al", TPE2 = "aa", TP2 = "aa",
    TRCK = "n", TRK = "n", TLEN = "d", TLE = "d",
}

local function readID3v2(f)
    f:seek("set", 0)
    local head = f:read(10)
    if not head or #head < 10 or head:sub(1, 3) ~= "ID3" then return nil, 0 end
    local ver = head:byte(4)
    local flags = head:byte(6)
    local tag_end = 10 + syncsafe(head:byte(7, 10))
    local meta = {}
    local pos = 10
    if ver >= 3 and bit.band(flags, 0x40) ~= 0 then
        local ext = f:read(4)
        if ext and #ext == 4 then
            if ver == 4 then pos = pos + syncsafe(ext:byte(1, 4)) else pos = pos + 4 + UI.be32(ext, 1) end
        end
    end
    local hdr_len = ver == 2 and 6 or 10
    local cover_type = -1
    local guard = 0
    while pos + hdr_len <= tag_end and guard < 400 do
        guard = guard + 1
        f:seek("set", pos)
        local h = f:read(hdr_len)
        if not h or #h < hdr_len then break end
        local id, size
        if ver == 2 then
            id = h:sub(1, 3)
            size = h:byte(4) * 65536 + h:byte(5) * 256 + h:byte(6)
        else
            id = h:sub(1, 4)
            size = ver == 4 and syncsafe(h:byte(5, 8)) or UI.be32(h, 5)
        end
        if h:byte(1) == 0 or not size or size <= 0 or not id:match("^[%w]+$") then break end
        local data_pos = pos + hdr_len
        local key = TEXT_FRAMES[id]
        if key and size <= 4096 then
            local data = f:read(size)
            local value = data and decodeText(data) or ""
            if value ~= "" then
                if key == "n" then meta.n = tonumber(value:match("^(%d+)"))
                elseif key == "d" then
                    local ms = tonumber(value)
                    if ms and ms > 0 then meta.d = ms / 1000 end
                else meta[key] = value end
            end
        elseif id == "APIC" or id == "PIC" then
            local probe = f:read(min(size, 600)) or ""
            local enc = probe:byte(1) or 0
            local idx = 2
            if ver == 2 then
                idx = idx + 3
            else
                local z = probe:find("\0", idx, true)
                idx = z and (z + 1) or nil
            end
            if idx and probe:byte(idx) then
                local ptype = probe:byte(idx)
                idx = idx + 1
                if enc == 0 or enc == 3 then
                    local z = probe:find("\0", idx, true)
                    idx = z and (z + 1) or nil
                else
                    local j = idx
                    while j + 1 <= #probe do
                        if probe:byte(j) == 0 and probe:byte(j + 1) == 0 and (j - idx) % 2 == 0 then break end
                        j = j + 1
                    end
                    idx = j + 2
                end
                if idx and idx <= #probe + 1 then
                    local len = size - (idx - 1)
                    local better = ptype == 3 and cover_type ~= 3
                    if len > 256 and (better or not meta.co) then
                        meta.co, meta.cl, cover_type = data_pos + idx - 1, len, ptype
                    end
                end
            end
        end
        pos = data_pos + size
    end
    return meta, tag_end
end

local function readID3v1(f, size)
    if size < 128 then return nil end
    f:seek("set", size - 128)
    local tag = f:read(128)
    if not tag or tag:sub(1, 3) ~= "TAG" then return nil end
    local function field(a, b) return trim(latin1ToUtf8((tag:sub(a, b):gsub("%z.*$", "")))) end
    local meta = { t = field(4, 33), a = field(34, 63), al = field(64, 93) }
    for key, value in pairs(meta) do if value == "" then meta[key] = nil end end
    return meta
end

local MPEG_BITRATES = {
    [1] = { 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 },
    [2] = { 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 },
}
local MPEG_RATES = { [1] = { 44100, 48000, 32000 }, [2] = { 22050, 24000, 16000 }, [25] = { 11025, 12000, 8000 } }

local function mpegDuration(f, start, size)
    f:seek("set", start)
    local buf = f:read(8192)
    if not buf then return nil end
    for i = 1, #buf - 4 do
        local b1, b2, b3, b4 = buf:byte(i, i + 3)
        if b1 == 0xFF and bit.band(b2, 0xE0) == 0xE0 then
            local vbits = bit.band(bit.rshift(b2, 3), 3)
            local layer = bit.band(bit.rshift(b2, 1), 3)
            local bidx = bit.rshift(b3, 4)
            local ridx = bit.band(bit.rshift(b3, 2), 3)
            if vbits ~= 1 and layer == 1 and bidx >= 1 and bidx <= 14 and ridx <= 2 then
                local version = vbits == 3 and 1 or (vbits == 2 and 2 or 25)
                local kbps = MPEG_BITRATES[version == 1 and 1 or 2][bidx]
                local rate = MPEG_RATES[version][ridx + 1]
                local spf = version == 1 and 1152 or 576
                local mono = bit.rshift(b4, 6) == 3
                local side = version == 1 and (mono and 17 or 32) or (mono and 9 or 17)
                local x = buf:sub(i + 4 + side, i + 4 + side + 3)
                if x == "Xing" or x == "Info" then
                    local fl = buf:byte(i + 4 + side + 7)
                    if fl and bit.band(fl, 1) == 1 then
                        local frames = UI.be32(buf, i + 4 + side + 8)
                        if frames and frames > 0 then return frames * spf / rate end
                    end
                end
                return (size - start) * 8 / (kbps * 1000)
            end
        end
    end
    return nil
end

local function readFlac(f)
    f:seek("set", 4)
    local meta = {}
    local guard = 0
    while guard < 64 do
        guard = guard + 1
        local h = f:read(4)
        if not h or #h < 4 then break end
        local btype = bit.band(h:byte(1), 0x7F)
        local last = bit.band(h:byte(1), 0x80) ~= 0
        local len = h:byte(2) * 65536 + h:byte(3) * 256 + h:byte(4)
        local data_pos = f:seek("cur")
        if btype == 0 and len >= 18 then
            local d = f:read(18)
            if d and #d == 18 then
                local rate = d:byte(11) * 4096 + d:byte(12) * 16 + bit.rshift(d:byte(13), 4)
                local total = bit.band(d:byte(14), 0x0F) * 4294967296 + UI.be32(d, 15)
                if rate > 0 and total > 0 then meta.d = total / rate end
            end
        elseif btype == 4 and len < 65536 then
            local d = f:read(len) or ""
            local function le32(at) local a, b, c, e = d:byte(at, at + 3) if not e then return nil end return a + b * 256 + c * 65536 + e * 16777216 end
            local vlen = le32(1)
            local at = vlen and (5 + vlen) or nil
            local count = at and le32(at) or 0
            at = at and (at + 4)
            for _ = 1, min(count or 0, 60) do
                local clen = at and le32(at)
                if not clen then break end
                local entry = d:sub(at + 4, at + 3 + clen)
                at = at + 4 + clen
                local k, v = entry:match("^([^=]+)=(.*)$")
                if k then
                    k = k:upper()
                    if k == "TITLE" then meta.t = v elseif k == "ARTIST" then meta.a = v
                    elseif k == "ALBUM" then meta.al = v elseif k == "ALBUMARTIST" then meta.aa = v
                    elseif k == "TRACKNUMBER" then meta.n = tonumber(v:match("^(%d+)")) end
                end
            end
        elseif btype == 6 and len > 40 then
            local d = f:read(min(len, 700)) or ""
            local ptype = UI.be32(d, 1)
            local mlen = UI.be32(d, 5)
            local dlen = mlen and UI.be32(d, 9 + mlen)
            if ptype and mlen and dlen then
                local at = 9 + mlen + 4 + dlen + 16
                local plen = UI.be32(d, at + 1)
                if plen and plen > 256 and (ptype == 3 or not meta.co) then
                    meta.co, meta.cl = data_pos + at + 4, plen
                end
            end
        end
        if last then break end
        f:seek("set", data_pos + len)
    end
    return meta
end

local function readMeta(path, size)
    local meta = {}
    local f = io.open(path, "rb")
    if not f then return meta end
    local ext = (path:match("%.(%w+)$") or ""):lower()
    pcall(function()
        local head = f:read(4) or ""
        if head:sub(1, 3) == "ID3" then
            local parsed, tag_end = readID3v2(f)
            meta = parsed or {}
            if ext == "mp3" then meta.d = meta.d or mpegDuration(f, tag_end, size) end
        elseif head == "fLaC" then
            meta = readFlac(f)
        elseif ext == "mp3" then
            meta = readID3v1(f, size) or {}
            meta.d = mpegDuration(f, 0, size)
        elseif ext == "wav" then
            f:seek("set", 0)
            local h = f:read(44)
            if h and #h == 44 then
                local byte_rate = h:byte(29) + h:byte(30) * 256 + h:byte(31) * 65536 + h:byte(32) * 16777216
                if byte_rate > 0 then meta.d = (size - 44) / byte_rate end
            end
        end
        if ext == "mp3" and not meta.t then
            local v1 = readID3v1(f, size)
            if v1 then for k, v in pairs(v1) do if not meta[k] then meta[k] = v end end end
        end
    end)
    f:close()
    return meta
end

---------------------------------------------------------------------------
-- Library: scan, index, albums, artists, covers
---------------------------------------------------------------------------
local function scanAudio(dir, depth, budget, found, skip)
    if depth > SCAN_DEPTH or budget.n <= 0 then return end
    local subdirs = {}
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
                        if not SKIP_DIRS[lower] and not (depth == 0 and lower == "android") and not (skip and skip[path]) then
                            subdirs[#subdirs + 1] = path
                        end
                    elseif attr.mode == "file" then
                        local ext = name:match("%.(%w+)$")
                        if ext and AUDIO_EXT[ext:lower()] and (attr.size or 0) >= MIN_AUDIO_BYTES and #path <= 360
                            and #found < MAX_TRACKS then
                            found[#found + 1] = { path = path, m = attr.modification or 0, size = attr.size or 0 }
                        end
                    end
                end
            end
        end
    end)
    table.sort(subdirs)
    for _, sub in ipairs(subdirs) do scanAudio(sub, depth + 1, budget, found, skip) end
end

local function listAudioFiles()
    local found, budget, scanned, seen = {}, { n = SCAN_NODE_LIMIT }, {}, {}
    for _, base in ipairs(UI.storageRoots()) do
        for _, name in ipairs(PRIORITY_DIRS) do
            local dir = base .. "/" .. name
            if lfs.attributes(dir, "mode") == "directory" and not scanned[dir] then
                scanned[dir] = true
                scanAudio(dir, 1, budget, found)
            end
        end
        scanAudio(base, 0, budget, found, scanned)
    end
    local unique = {}
    for _, item in ipairs(found) do
        if not seen[item.path] then seen[item.path] = true unique[#unique + 1] = item end
    end
    return unique
end

local function fileTitle(path)
    local name = baseName(path):gsub("%.[%w]+$", ""):gsub("_", " ")
    return trim(name)
end

local function makeTrack(item, entry)
    local title = entry.t
    local artist = entry.a
    if not title or title == "" then
        local a, t = fileTitle(item.path):match("^(.-)%s+%-%s+(.+)$")
        if a and t then title, artist = t, artist or a else title = fileTitle(item.path) end
    end
    local dir = item.path:gsub("/[^/]*$", "")
    return {
        path = item.path, dir = dir, title = title, artist = artist or T("Unbekannter Künstler", "Unknown artist"),
        album = entry.al or baseName(dir), album_artist = entry.aa, n = entry.n or 0, dur = entry.d, entry = entry,
        mtime = item.m, size = item.size,
    }
end

local function buildCollections(tracks)
    local albums, artists, album_by, artist_by = {}, {}, {}, {}
    for _, track in ipairs(tracks) do
        local akey = (track.album or "") .. "|" .. (track.album_artist or track.artist or "")
        local album = album_by[akey]
        if not album then
            album = { title = track.album, artist = track.album_artist or track.artist, tracks = {}, key = akey }
            album_by[akey] = album
            albums[#albums + 1] = album
        end
        album.tracks[#album.tracks + 1] = track
        local name = track.artist or ""
        local artist = artist_by[name]
        if not artist then
            artist = { name = name, tracks = {}, albums = {}, album_set = {} }
            artist_by[name] = artist
            artists[#artists + 1] = artist
        end
        artist.tracks[#artist.tracks + 1] = track
        if not artist.album_set[akey] then artist.album_set[akey] = true artist.albums[#artist.albums + 1] = album end
    end
    for _, album in ipairs(albums) do
        table.sort(album.tracks, function(a, b)
            if a.n ~= b.n then return a.n < b.n end
            return a.title:lower() < b.title:lower()
        end)
        album.cover_track = album.tracks[1]
    end
    for _, artist in ipairs(artists) do
        table.sort(artist.tracks, function(a, b)
            if a.album ~= b.album then return a.album:lower() < b.album:lower() end
            if a.n ~= b.n then return a.n < b.n end
            return a.title:lower() < b.title:lower()
        end)
    end
    table.sort(albums, function(a, b) return (a.title or ""):lower() < (b.title or ""):lower() end)
    table.sort(artists, function(a, b) return a.name:lower() < b.name:lower() end)
    return albums, artists
end

local cover_cache, folder_cache = {}, {}

local function fileExists(path) return lfs.attributes(path, "mode") == "file" end

local function extractCover(track)
    local entry = track.entry
    if not entry or not entry.co or not entry.cl or entry.cl > 8 * 1024 * 1024 then return nil end
    local key = UI.hash(track.path .. "|" .. entry.co .. "|" .. entry.cl)
    for _, ext in ipairs({ "jpg", "png" }) do
        local cached = COVER_DIR .. "/" .. key .. "." .. ext
        if fileExists(cached) then return cached end
    end
    local f = io.open(track.path, "rb")
    if not f then return nil end
    f:seek("set", entry.co)
    local data = f:read(entry.cl)
    f:close()
    if not data or #data < 256 then return nil end
    local ext
    if data:sub(1, 3) == "\255\216\255" then ext = "jpg" elseif data:sub(2, 4) == "PNG" then ext = "png" else return nil end
    util.makePath(COVER_DIR)
    local target = COVER_DIR .. "/" .. key .. "." .. ext
    local out = io.open(target, "wb")
    if not out then return nil end
    out:write(data)
    out:close()
    return target
end

local function folderCover(dir)
    local hit = folder_cache[dir]
    if hit ~= nil then return hit or nil end
    for _, name in ipairs(FOLDER_ART) do
        for _, ext in ipairs({ "jpg", "jpeg", "png" }) do
            local path = dir .. "/" .. name .. "." .. ext
            if fileExists(path) then folder_cache[dir] = path return path end
        end
    end
    folder_cache[dir] = false
    return nil
end

local function coverFor(track)
    local hit = cover_cache[track.path]
    if hit ~= nil then return hit or nil end
    local path = extractCover(track) or folderCover(track.dir)
    cover_cache[track.path] = path or false
    return path
end

local function coverThumb(track, size)
    if not track then return nil end
    local path = coverFor(track)
    if not path then return nil end
    return UI.getThumb(path, size, size, true)
end

local function coverColor(seed)
    local h = 0
    for i = 1, #tostring(seed) do h = (h * 31 + tostring(seed):byte(i)) % 9973 end
    local c = COVER_COLORS[(h % #COVER_COLORS) + 1]
    return Screen:isColorEnabled() and Blitbuffer.ColorRGB32(c[1], c[2], c[3], 0xFF) or Blitbuffer.COLOR_GRAY
end

---------------------------------------------------------------------------
-- Icons for the player
---------------------------------------------------------------------------
local function poly(bb, xs, ys, c) InkUI.fillPolygon(bb, xs, ys, #xs, c, bb:getWidth(), bb:getHeight()) end

function Icon.note(bb, x, y, s, c)
    rect(bb, x + s * .52, y + s * .16, s * .08, s * .54, c)
    InkUI.disc(bb, x + s * .42, y + s * .72, s * .15, c)
    poly(bb, { x + s * .52, x + s * .80, x + s * .80, x + s * .52 }, { y + s * .16, y + s * .30, y + s * .42, y + s * .28 }, c)
end

function Icon.prev(bb, x, y, s, c)
    rect(bb, x + s * .20, y + s * .22, s * .08, s * .56, c)
    poly(bb, { x + s * .78, x + s * .78, x + s * .32 }, { y + s * .22, y + s * .78, y + s * .50 }, c)
end

function Icon.next(bb, x, y, s, c)
    rect(bb, x + s * .72, y + s * .22, s * .08, s * .56, c)
    poly(bb, { x + s * .22, x + s * .22, x + s * .68 }, { y + s * .22, y + s * .78, y + s * .50 }, c)
end

function Icon.down(bb, x, y, s, c)
    InkUI.line(bb, x + s * .22, y + s * .38, x + s * .50, y + s * .66, max(2, s * .09), c)
    InkUI.line(bb, x + s * .50, y + s * .66, x + s * .78, y + s * .38, max(2, s * .09), c)
end

function Icon.queue(bb, x, y, s, c)
    local t = max(2, s * .08)
    for i = 0, 2 do rect(bb, x + s * .14, y + s * (.24 + i * .18), s * .50, t, c) end
    poly(bb, { x + s * .70, x + s * .70, x + s * .90 }, { y + s * .50, y + s * .80, y + s * .65 }, c)
end

function Icon.shuffle(bb, x, y, s, c)
    local t = max(2, s * .08)
    InkUI.line(bb, x + s * .14, y + s * .30, x + s * .78, y + s * .70, t, c)
    InkUI.line(bb, x + s * .14, y + s * .70, x + s * .78, y + s * .30, t, c)
    poly(bb, { x + s * .74, x + s * .90, x + s * .74 }, { y + s * .18, y + s * .30, y + s * .42 }, c)
    poly(bb, { x + s * .74, x + s * .90, x + s * .74 }, { y + s * .58, y + s * .70, y + s * .82 }, c)
end

Icon["repeat"] = function(bb, x, y, s, c, bgc, one)
    local t = max(2, s * .08)
    UI.frame(bb, x + s * .12, y + s * .28, s * .76, s * .44, t, c)
    rect(bb, x + s * .54, y + s * .22, s * .24, s * .14, bgc)
    rect(bb, x + s * .22, y + s * .64, s * .24, s * .14, bgc)
    poly(bb, { x + s * .52, x + s * .52, x + s * .72 }, { y + s * .17, y + s * .39, y + s * .28 }, c)
    poly(bb, { x + s * .48, x + s * .48, x + s * .28 }, { y + s * .61, y + s * .83, y + s * .72 }, c)
    if one then centerText(bb, "1", x + s * .36, y + s * .38, s * .28, s * .24, max(8, floor(s * .24)), c, true) end
end

function Icon.albums(bb, x, y, s, c, bgc)
    InkUI.disc(bb, x + s / 2, y + s / 2, s * .40, c)
    InkUI.disc(bb, x + s / 2, y + s / 2, s * .13, bgc)
end

function Icon.artist(bb, x, y, s, c)
    InkUI.disc(bb, x + s / 2, y + s * .32, s * .16, c)
    poly(bb, { x + s * .16, x + s * .84, x + s * .84, x + s * .16 }, { y + s * .84, y + s * .84, y + s * .64, y + s * .64 }, c)
    InkUI.disc(bb, x + s / 2, y + s * .66, s * .30, c)
    rect(bb, x, y + s * .84, s, s * .2, mix(c, c, 0))
end

local function drawCover(bb, x, y, size, radius, track, thumb, bg, seed)
    if thumb then
        bb:blitFrom(thumb, x, y, 0, 0, size, size)
        roundOff(bb, x, y, size, size, radius, bg)
    else
        rr(bb, x, y, size, size, coverColor(seed or (track and track.album) or ""), radius)
        Icon.note(bb, x + size * .27, y + size * .27, size * .46, WHITE)
    end
end

---------------------------------------------------------------------------
-- Playback engine (shared by all instances)
---------------------------------------------------------------------------
local Engine = { jobs = {}, player = nil, token = 0, loading = false }

function Engine.ffmpeg()
    if Engine._ffmpeg == nil then
        local ok, YouTube = pcall(require, "appdock_youtube")
        local found = ok and type(YouTube) == "table" and YouTube.locateTool and YouTube.locateTool({ "ffmpeg" }) or nil
        Engine._ffmpeg = found or false
    end
    return Engine._ffmpeg or nil
end

function Engine.backend()
    if Engine._backend ~= nil then return Engine._backend or nil end
    local kind
    local ok, Audio = pcall(require, "appdock_audio")
    if ok and Audio then
        local probe = Audio.new("probe")
        if probe and probe:isAvailable() then kind = "wav" end
        if not kind then
            for _, name in ipairs({ "mpv", "ffplay", "mpg123" }) do
                local cmd = Audio.findCommand(name)
                if cmd then kind = "direct" Engine._direct = { name = name, path = cmd } break end
            end
        end
    end
    if not kind and type(Device.isAndroid) == "function" and Device:isAndroid() then kind = "android" end
    Engine._backend = kind or false
    return kind
end

local function aliveProcess(pid)
    if not pid then return false end
    local r = os.execute("kill -0 " .. tostring(pid) .. " 2>/dev/null")
    return r == 0 or r == true
end

-- Process based players (mpv / ffplay / mpg123)
local Direct = {}
Direct.__index = Direct

function Direct.new(track) return setmetatable({ track = track, seekable = true, can_pause = true }, Direct) end

function Direct:start(offset)
    self:stop()
    local d = Engine._direct
    offset = max(0, floor(offset or 0))
    local cmd
    if d.name == "mpv" then
        cmd = shellQuote(d.path) .. " --no-video --really-quiet --start=" .. offset .. " " .. shellQuote(self.track.path)
    elseif d.name == "ffplay" then
        cmd = shellQuote(d.path) .. " -nodisp -autoexit -loglevel quiet -ss " .. offset .. " " .. shellQuote(self.track.path)
    else
        cmd = shellQuote(d.path) .. " -q " .. shellQuote(self.track.path)
        self.seekable = false
    end
    local pipe = io.popen(cmd .. " >/dev/null 2>&1 & echo $!", "r")
    if not pipe then return nil, T("Der Player konnte nicht gestartet werden.", "The player could not be started.") end
    self.pid = tonumber(pipe:read("*l"))
    pipe:close()
    if not self.pid then return nil, T("Der Player konnte nicht gestartet werden.", "The player could not be started.") end
    self.paused, self.offset, self.t0, self.paused_total = false, offset, nowClock(), 0
    return true
end

function Direct:pause()
    if self.pid and not self.paused then
        os.execute("kill -STOP " .. self.pid .. " 2>/dev/null")
        self.paused, self.paused_at = true, nowClock()
    end
end

function Direct:resume()
    if self.pid and self.paused then
        os.execute("kill -CONT " .. self.pid .. " 2>/dev/null")
        self.paused_total = self.paused_total + (nowClock() - (self.paused_at or nowClock()))
        self.paused = false
    end
end

function Direct:position()
    if not self.t0 then return 0 end
    local ref = self.paused and self.paused_at or nowClock()
    return self.offset + max(0, ref - self.t0 - self.paused_total)
end

function Direct:finished() return self.pid ~= nil and not self.paused and not aliveProcess(self.pid) end

function Direct:stop()
    if self.pid then
        os.execute("kill " .. self.pid .. " 2>/dev/null; kill -CONT " .. self.pid .. " 2>/dev/null")
        self.pid = nil
    end
end

-- WAV player on top of the AppDock audio output
local WavPlayer = {}
WavPlayer.__index = WavPlayer

function WavPlayer.new(wav, track)
    local Audio = require("appdock_audio")
    return setmetatable({
        track = track, audio = Audio.new(wav), duration = Audio.durationOf(wav), seekable = true, can_pause = true,
    }, WavPlayer)
end

function WavPlayer:start(offset)
    local ok, err = self.audio:startFrom(offset or 0)
    return ok, err
end
function WavPlayer:pause() self.audio:pause() self.paused = true end
function WavPlayer:resume() self.audio:resume() self.paused = false end
function WavPlayer:position() return self.audio:position() end
function WavPlayer:finished()
    if self.paused then return false end
    if self.duration and self.audio:position() >= self.duration - 0.3 then return true end
    return self.audio.pid ~= nil and not aliveProcess(self.audio.pid) and self.audio:position() > 2
end
function WavPlayer:stop() self.audio:stop() end

-- Android: hand the track to the system music app
local External = {}
External.__index = External

function External.new(track) return setmetatable({ track = track, external = true, seekable = false, can_pause = false }, External) end

function External:start()
    local uri = "file://" .. self.track.path:gsub("([^%w/%.%-_])", function(ch) return string.format("%%%02X", ch:byte()) end)
    local cmd = "am start -a android.intent.action.VIEW -d " .. shellQuote(uri) .. " -t audio/* >/dev/null 2>&1"
    local r = os.execute(cmd)
    if not (r == 0 or r == true) then
        return nil, T("Die Musik-App des Geräts konnte nicht geöffnet werden.", "The device's music app could not be opened.")
    end
    self.t0 = nowClock()
    return true
end
function External:pause() end
function External:resume() end
function External:position() return self.t0 and (nowClock() - self.t0) or 0 end
function External:finished() return false end
function External:stop() end

function Engine.stop()
    Engine.token = Engine.token + 1
    Engine.loading = false
    if Engine.player then pcall(Engine.player.stop, Engine.player) Engine.player = nil end
end

local function wavTarget(track)
    return CACHE_DIR .. "/" .. UI.hash(track.path .. "|" .. track.mtime .. "|" .. track.size) .. ".wav"
end

function Engine.trim(keep)
    pcall(function()
        for name in lfs.dir(CACHE_DIR) do
            if name:match("%.wav") or name:match("%.fail$") then
                local path = CACHE_DIR .. "/" .. name
                if not keep[path] then os.remove(path) end
            end
        end
    end)
end

-- Decodes a track to a cached WAV in the background; callback(path_or_nil, err).
function Engine.prepareWav(track, callback)
    if (track.path:match("%.(%w+)$") or ""):lower() == "wav" then
        if callback then callback(track.path) end
        return
    end
    local target = wavTarget(track)
    if fileExists(target) then
        if callback then callback(target) end
        return
    end
    local ffmpeg = Engine.ffmpeg()
    if not ffmpeg then
        if callback then
            callback(nil, T("ffmpeg wurde nicht gefunden. Installiere es über die YouTube-App (AppDock-Tools).",
                "ffmpeg was not found. Install it through the YouTube app (AppDock tools)."))
        end
        return
    end
    local job = Engine.jobs[target]
    if not job then
        job = { callbacks = {}, started = nowClock() }
        Engine.jobs[target] = job
        util.makePath(CACHE_DIR)
        os.remove(target .. ".fail")
        local tmp = target .. ".part"
        local cmd = string.format(
            "(%s -nostdin -hide_banner -loglevel error -y -i %s -vn -sn -dn -c:a pcm_s16le -ar 44100 -ac 2 -f wav %s && mv %s %s || touch %s) >/dev/null 2>&1 &",
            shellQuote(ffmpeg), shellQuote(track.path), shellQuote(tmp), shellQuote(tmp), shellQuote(target), shellQuote(target .. ".fail"))
        os.execute(cmd)
        local function poll()
            local current = Engine.jobs[target]
            if not current then return end
            local result, err
            if fileExists(target) then result = target
            elseif fileExists(target .. ".fail") then err = T("Der Titel konnte nicht dekodiert werden.", "The track could not be decoded.")
            elseif nowClock() - current.started > 300 then err = T("Das Dekodieren dauert zu lange.", "Decoding takes too long.") end
            if result or err then
                Engine.jobs[target] = nil
                os.remove(target .. ".fail")
                for _, cb in ipairs(current.callbacks) do pcall(cb, result, err) end
            else
                UIManager:scheduleIn(0.6, poll)
            end
        end
        UIManager:scheduleIn(0.6, poll)
    end
    if callback then job.callbacks[#job.callbacks + 1] = callback end
end

-- Starts a track; done(ok, err) runs once the sound is playing (or failed).
function Engine.load(track, offset, done)
    Engine.stop()
    local token = Engine.token
    local kind = Engine.backend()
    if not kind then
        return done(false, T("Keine Audioausgabe gefunden.", "No audio output found."))
    end
    Engine.loading = true
    local function begin(player)
        if token ~= Engine.token then return end
        Engine.loading = false
        local ok, err = player:start(offset or 0)
        if ok then Engine.player = player end
        done(ok == true or ok, err)
    end
    if kind == "android" then
        return begin(External.new(track))
    elseif kind == "direct" then
        return begin(Direct.new(track))
    end
    Engine.prepareWav(track, function(wav, err)
        if token ~= Engine.token then return end
        if not wav then
            Engine.loading = false
            return done(false, err)
        end
        local ok_player, player = pcall(WavPlayer.new, wav, track)
        if not ok_player then
            Engine.loading = false
            return done(false, tostring(player))
        end
        begin(player)
    end)
end

---------------------------------------------------------------------------
-- Module
---------------------------------------------------------------------------
function Music:new() return setmetatable({}, self) end

function Music:_state(instance, context)
    local st = instance.music
    if not st then
        st = {
            view = "library", tab = "songs", page = 1, detail = nil, detail_page = 1,
            tracks = {}, albums = {}, artists = {}, scanned = false, scanning = false,
            queue = {}, qpos = 0, shuffle = setting("shuffle", false) == true, repeat_mode = setting("repeat", "off"),
            live = {}, live_fn = {}, eq = 0, status = nil,
        }
        instance.music = st
    end
    if context then st.context = context end
    return st
end

function Music:_refreshUI(st)
    if st.context and st.context.requestRebuild then pcall(st.context.requestRebuild, "ui") end
end

-- Scan ---------------------------------------------------------------------
function Music:_scan(instance)
    local st = self:_state(instance)
    if st.scanning then return end
    st.scanning, st.scan_done, st.scan_total = true, 0, 0
    local ok, files = pcall(listAudioFiles)
    if not ok then
        logger.warn("AppDock Music: scan failed", files)
        files = {}
    end
    st.scan_total = #files
    local index
    local ok_store, saved = pcall(function() return openStore("appdock_music_index"):readSetting("tracks") end)
    index = (ok_store and type(saved) == "table") and saved or {}
    local fresh, tracks, i = {}, {}, 1
    local function step()
        if st.scan_abort then st.scanning = false return end
        local last = min(#files, i + META_CHUNK - 1)
        while i <= last do
            local item = files[i]
            local old = index[item.path]
            local entry
            if old and old.m == item.m and old.s == item.size then
                entry = old
            else
                entry = readMeta(item.path, item.size)
                entry.m, entry.s = item.m, item.size
            end
            fresh[item.path] = entry
            tracks[#tracks + 1] = makeTrack(item, entry)
            i = i + 1
        end
        st.scan_done = i - 1
        if i <= #files then
            self:_paintLive(st, "scan")
            UIManager:scheduleIn(0.01, step)
            return
        end
        pcall(function()
            local s = openStore("appdock_music_index")
            s:saveSetting("tracks", fresh)
            s:flush()
        end)
        table.sort(tracks, function(a, b) return a.title:lower() < b.title:lower() end)
        st.tracks = tracks
        st.albums, st.artists = buildCollections(tracks)
        st.scanning, st.scanned = false, true
        self:_refreshUI(st)
    end
    UIManager:scheduleIn(0.05, step)
end

-- Live (directly painted) regions ----------------------------------------------
local function liveRegion(root, st, key, x, y, w, h, painter)
    st.live_fn[key] = painter
    add(root, Paint:new{
        w = w, h = h,
        painter = function(bb, px, py, pw, ph)
            st.live[key] = { x = px, y = py, w = pw, h = ph }
            painter(bb, px, py, pw, ph)
        end,
    }, x, y)
end

function Music:_isTop(st)
    local host = st.context and st.context.host
    if not host then return false end
    local ok, top = pcall(function() return UIManager:getTopWidget() end)
    if ok and top ~= nil and top ~= host then return false end
    return true
end

function Music:_paintLive(st, key)
    local r, fn = st.live[key], st.live_fn[key]
    if not r or not fn or not Screen.bb then return end
    if InkUI._busy or (Anim and Anim._busy) or not self:_isTop(st) then return end
    local pal = st.pal
    pcall(function()
        rect(Screen.bb, r.x, r.y, r.w, r.h, pal.background)
        fn(Screen.bb, r.x, r.y, r.w, r.h)
        UIManager:setDirty(nil, "fast", Geom:new{ x = r.x, y = r.y, w = r.w, h = r.h })
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    end)
end

-- Playback control ---------------------------------------------------------
function Music:_current(st) return st.queue[st.qpos] end

function Music:_isPlaying() return Engine.player ~= nil and not Engine.player.paused end

function Music:_ensureTick(instance, st)
    if st.tick_fn then return end
    local function tick()
        st.tick_fn = nil
        local active = Engine.player ~= nil or Engine.loading
        if not active then return end
        st.tick_fn = tick
        UIManager:scheduleIn(1, tick)
        local player = Engine.player
        if player and player.finished and player:finished() then
            self:_advance(instance, true)
            return
        end
        if st.view == "now" then
            st.eq = st.eq + 1
            self:_paintLive(st, "progress")
            self:_paintLive(st, "eq")
            if Engine.loading then self:_paintLive(st, "status") end
        end
    end
    st.tick_fn = tick
    UIManager:scheduleIn(1, tick)
end

function Music:_prefetch(st)
    if Engine.backend() ~= "wav" then return end
    local nxt = st.queue[st.qpos + 1]
    if nxt then Engine.prepareWav(nxt, nil) end
    local keep = {}
    for _, offset in ipairs({ -1, 0, 1 }) do
        local t = st.queue[st.qpos + offset]
        if t then keep[wavTarget(t)] = true end
    end
    Engine.trim(keep)
end

function Music:_startCurrent(instance, st, offset)
    local track = self:_current(st)
    if not track then return end
    st.status = nil
    self:_ensureTick(instance, st)
    Engine.load(track, offset or 0, function(ok, err)
        if not ok then
            st.status = err or T("Wiedergabe fehlgeschlagen.", "Playback failed.")
            if st.context and st.view == "now" then self:_refreshUI(st) end
            return
        end
        if Engine.player and Engine.player.external then
            st.status = T("Wird in der Musik-App des Geräts abgespielt.", "Playing in the device's music app.")
        end
        self:_ensureTick(instance, st)
        self:_prefetch(st)
        self:_paintLive(st, "controls")
        self:_paintLive(st, "status")
        self:_paintLive(st, "progress")
        self:_paintLive(st, "mini")
    end)
end

function Music:_nextPos(st, auto)
    local n = #st.queue
    if n == 0 then return nil end
    if st.repeat_mode == "one" and auto then return st.qpos end
    local pos = st.qpos + 1
    if pos > n then
        if st.repeat_mode == "all" or not auto then return 1 end
        return nil
    end
    return pos
end

function Music:_advance(instance, auto)
    local st = self:_state(instance)
    local pos = self:_nextPos(st, auto)
    if not pos then
        Engine.stop()
        st.status = nil
        if st.view == "now" then self:_refreshUI(st) else self:_paintLive(st, "mini") end
        return
    end
    local context = st.context
    local function apply()
        st.qpos = pos
        self:_startCurrent(instance, st, 0)
    end
    if context and st.view == "now" then
        self:_go(instance, context, "next", apply)
    else
        apply()
        self:_paintLive(st, "mini")
    end
end

function Music:_previous(instance)
    local st = self:_state(instance)
    local context = st.context
    if Engine.player and Engine.player:position() > 4 then
        self:_startCurrent(instance, st, 0)
        return
    end
    local pos = st.qpos - 1
    if pos < 1 then pos = (st.repeat_mode == "all") and #st.queue or 1 end
    local function apply()
        st.qpos = pos
        self:_startCurrent(instance, st, 0)
    end
    if context and st.view == "now" then self:_go(instance, context, "prev", apply) else apply() end
end

function Music:_toggle(instance)
    local st = self:_state(instance)
    local player = Engine.player
    if not player then
        if self:_current(st) and not Engine.loading then self:_startCurrent(instance, st, 0) end
        return
    end
    if not player.can_pause then
        self:_startCurrent(instance, st, 0)
        return
    end
    if player.paused then player:resume() else player:pause() end
    self:_pulse(st)
    self:_paintLive(st, "controls")
    self:_paintLive(st, "mini")
end

function Music:_seek(instance, fraction)
    local st = self:_state(instance)
    local player, track = Engine.player, self:_current(st)
    if not player or not player.seekable or not track then return end
    local dur = player.duration or track.dur
    if not dur or dur <= 0 then return end
    local target = max(0, min(dur - 1, dur * fraction))
    local was_paused = player.paused
    local ok = (player.audio and player.audio:startFrom(target)) or (player.start and not player.audio and player:start(target))
    if ok and was_paused and player.pause then player:pause() end
    self:_paintLive(st, "progress")
end

-- Plays `list` from `index` and opens the player.
function Music:playList(instance, context, list, index, shuffle)
    local st = self:_state(instance, context)
    if #list == 0 then return end
    st.queue = {}
    for i, track in ipairs(list) do st.queue[i] = track end
    if shuffle then
        for i = #st.queue, 2, -1 do
            local j = math.random(1, i)
            st.queue[i], st.queue[j] = st.queue[j], st.queue[i]
        end
        st.qpos = 1
    else
        st.qpos = index or 1
        if st.shuffle then
            local current = table.remove(st.queue, st.qpos)
            for i = #st.queue, 2, -1 do
                local j = math.random(1, i)
                st.queue[i], st.queue[j] = st.queue[j], st.queue[i]
            end
            table.insert(st.queue, 1, current)
            st.qpos = 1
        end
    end
    self:_go(instance, context, "open", function()
        st.view = "now"
        self:_startCurrent(instance, st, 0)
    end)
end

function Music:_pulse(st)
    local r = st.live.controls
    local appdock = st.context and st.context.manager and st.context.manager.appdock
    if not r or not UI.animationsOn(appdock) then return end
    local cx, cy = r.x + r.w / 2, r.y + r.h / 2
    local span = floor(min(r.w, r.h) * 1.15)
    local region = UI.clampRegion{ x = cx - span / 2, y = cy - span / 2, w = span, h = span }
    if not region then return end
    local base = Anim.capture(region)
    if not base then return end
    local pal = st.pal
    Anim.run{
        region = region, frames = 5, interval = 0.03, ease = function(t) return t end,
        draw = function(bb, t, area)
            Anim.blit(bb, base, base.x, base.y, area)
            InkUI.ring(bb, cx, cy, span * (0.26 + 0.22 * t), max(2, floor(scale(4) * (1 - t))), pal.accent)
        end,
        cleanup = function() Anim.free(base) end,
    }
end

function Music:onBack(instance)
    local st = instance and instance.music
    local context = st and st.context
    if not st or not context then return false end
    if st.view == "now" then
        self:_go(instance, context, "down", function() st.view = st.detail and "detail" or "library" end)
        return true
    elseif st.view == "detail" then
        self:_go(instance, context, "back", function() st.view, st.detail, st.detail_page = "library", nil, 1 end)
        return true
    end
    return false
end

function Music:onClose(instance)
    local st = instance and instance.music
    if st then
        st.scan_abort = true
        if st.tick_fn then UIManager:unschedule(st.tick_fn) st.tick_fn = nil end
    end
    Engine.stop()
end

---------------------------------------------------------------------------
-- Views
---------------------------------------------------------------------------
local MARGIN = function() return scale(14) end

local function pager(root, st, pal, W, y, h, page, pages, on_prev, on_next)
    local bw, bh, margin = scale(64), scale(40), MARGIN()
    local by = y + floor((h - bh) / 2)
    pill(root, margin, by, bw, bh, "‹", page > 1, pal, on_prev)
    pill(root, W - margin - bw, by, bw, bh, "›", page < pages, pal, on_next)
    add(root, Paint:new{
        w = W - 2 * (margin + bw + scale(10)), h = bh,
        painter = function(bb, px, py, pw, ph)
            centerText(bb, string.format("%d / %d", page, pages), px, py, pw, ph, scale(13), pal.ink2, true)
        end,
    }, margin + bw + scale(10), by)
end

function Music:_header(root, W, pal, title, subtitle, back_cb)
    local margin = MARGIN()
    local left = back_cb and (margin + scale(56)) or margin
    add(root, Paint:new{
        w = W, h = scale(86),
        painter = function(bb, x, y, w, h)
            drawText(bb, title, x + left, y + scale(11), scale(25), pal.ink, true, w - left - scale(130), "cfont")
            drawText(bb, subtitle or "", x + left, y + scale(48), scale(12), pal.ink2, false, w - left - scale(130))
            rect(bb, x + left, y + h - scale(8), scale(54), scale(4), pal.accent)
        end,
    }, 0, 0)
    if back_cb then
        iconButton(root, margin, scale(14), scale(44), "back", { bg = pal.variant, fg = pal.ink, icon_scale = .5, callback = back_cb })
    end
end

function Music:_miniPlayer(instance, context, st, root, W, y, pal)
    local track = self:_current(st)
    if not track then return end
    local margin, h = MARGIN(), scale(62)
    local function paint(bb, x, yy, w, hh)
        rr(bb, x, yy, w, hh, pal.variant, scale(16))
        local cs = hh - scale(14)
        drawCover(bb, x + scale(7), yy + scale(7), cs, scale(10), track, coverThumb(track, cs), pal.variant)
        drawText(bb, track.title, x + cs + scale(18), yy + scale(9), scale(14), pal.ink, true, w - cs - scale(90), "cfont")
        drawText(bb, track.artist, x + cs + scale(18), yy + scale(32), scale(11), pal.ink2, false, w - cs - scale(90))
        local playing = Engine.player ~= nil and not Engine.player.paused
        local bx, by, bs = x + w - scale(52), yy + scale(8), hh - scale(16)
        InkUI.disc(bb, bx + bs / 2, by + bs / 2, bs / 2, pal.accent)
        local fn = playing and Icon.pause or Icon.play
        fn(bb, bx + bs * .2, by + bs * .2, bs * .6, pal.on_accent)
        -- progress hairline
        local player = Engine.player
        local dur = (player and player.duration) or track.dur
        if player and dur and dur > 0 then
            local frac = min(1, player:position() / dur)
            rect(bb, x + scale(16), yy + hh - scale(4), (w - scale(32)) * frac, scale(3), pal.accent)
        end
    end
    liveRegion(root, st, "mini", margin, y, W - 2 * margin, h, paint)
    add(root, Cell:new{
        w = W - 2 * margin - scale(60), h = h, painter = function() end,
        callback = function() self:_go(instance, context, "up", function() st.view = "now" end) end,
    }, margin, y)
    add(root, Cell:new{
        w = scale(60), h = h, painter = function() end,
        callback = function() self:_toggle(instance) end,
    }, W - margin - scale(60), y)
end

local function rowTrack(root, st, pal, x, y, w, h, track, current, callback, hold)
    local cs = h - scale(14)
    local cell = Cell:new{
        w = w, h = h, callback = callback, hold_callback = hold,
        painter = function(bb, px, py, pw, ph)
            local bg = pal.background
            drawCover(bb, px, py + floor((ph - cs) / 2), cs, scale(10), track, coverThumb(track, cs), bg)
            local tx = px + cs + scale(12)
            local tw = pw - cs - scale(12) - scale(64)
            local fg = current and pal.accent or pal.ink
            drawText(bb, track.title, tx, py + scale(9), scale(15), fg, true, tw, "cfont")
            drawText(bb, track.artist .. " · " .. track.album, tx, py + scale(34), scale(11), pal.ink2, false, tw)
            if current then Icon.note(bb, px + pw - scale(54), py + (ph - scale(24)) / 2, scale(24), pal.accent)
            elseif track.dur then drawText(bb, fmtTime(track.dur), px + pw - scale(58), py + (ph - scale(14)) / 2, scale(12), pal.ink2, false, scale(58)) end
            rect(bb, px + cs + scale(12), py + ph - 1, pw - cs - scale(12), 1, mix(pal.outline, bg, .5))
        end,
    }
    add(root, cell, x, y)
end

function Music:_showQueue(instance, context)
    local st = self:_state(instance, context)
    local dialog
    local buttons = {}
    for i = st.qpos, min(#st.queue, st.qpos + 9) do
        local track = st.queue[i]
        buttons[#buttons + 1] = { { text = (i == st.qpos and "♪ " or "") .. track.title .. " — " .. track.artist,
            callback = function()
                UIManager:close(dialog)
                if i ~= st.qpos then
                    self:_go(instance, context, "next", function() st.qpos = i self:_startCurrent(instance, st, 0) end)
                end
            end } }
    end
    dialog = ButtonDialog:new{ title = T("Warteschlange", "Queue"), buttons = buttons, rows_per_page = { 6, 8, 10 } }
    UIManager:show(dialog)
end

-- Scanning screen ----------------------------------------------------------------
function Music:_buildScanning(instance, context, st, root, W, H, pal)
    self:_header(root, W, pal, T("Musik", "Music"), T("Bibliothek wird gelesen …", "Reading the library …"))
    liveRegion(root, st, "scan", 0, scale(86), W, H - scale(86), function(bb, x, y, w, h)
        local cx, cy = x + w / 2, y + h / 2 - scale(40)
        InkUI.disc(bb, cx, cy, scale(54), mix(pal.accent, pal.background, .72))
        Icon.note(bb, cx - scale(30), cy - scale(30), scale(60), pal.accent)
        local bw, bh = floor(w * .6), scale(10)
        local bx, by = x + floor((w - bw) / 2), cy + scale(86)
        rr(bb, bx, by, bw, bh, pal.variant, floor(bh / 2))
        local frac = st.scan_total and st.scan_total > 0 and min(1, st.scan_done / st.scan_total) or 0
        if frac > 0 then rr(bb, bx, by, max(bh, floor(bw * frac)), bh, pal.accent, floor(bh / 2)) end
        local label = st.scan_total and st.scan_total > 0
            and string.format("%d / %d", st.scan_done or 0, st.scan_total) or T("Suche Musik …", "Looking for music …")
        centerText(bb, label, x, by + scale(22), w, scale(26), scale(13), pal.ink2, false)
    end)
end

-- Library -----------------------------------------------------------------------------
function Music:_buildLibrary(instance, context, st, root, W, H, pal)
    local margin = MARGIN()
    self:_header(root, W, pal, T("Musik", "Music"), string.format(T("%d Titel · %d Alben · %d Künstler", "%d tracks · %d albums · %d artists"),
        #st.tracks, #st.albums, #st.artists))
    local bsz = scale(44)
    iconButton(root, W - margin - bsz, scale(14), bsz, "refresh", {
        bg = pal.variant, fg = pal.ink, callback = function() st.scanned, st.page = false, 1 context.requestRebuild("ui") end,
    })
    iconButton(root, W - margin - 2 * bsz - scale(8), scale(14), bsz, "shuffle", {
        bg = pal.accent, fg = pal.on_accent, icon_scale = .52,
        callback = function() self:playList(instance, context, st.tracks, 1, true) end,
    })

    -- Tabs
    local tabs = {
        { id = "songs", label = T("Titel", "Songs") }, { id = "albums", label = T("Alben", "Albums") },
        { id = "artists", label = T("Künstler", "Artists") },
    }
    local ty, th = scale(92), scale(42)
    local tw = floor((W - 2 * margin - 2 * scale(8)) / 3)
    for i, tab in ipairs(tabs) do
        pill(root, margin + (i - 1) * (tw + scale(8)), ty, tw, th, tab.label, st.tab == tab.id, pal, function()
            if st.tab == tab.id then return end
            local order = { songs = 1, albums = 2, artists = 3 }
            local kind = order[tab.id] > order[st.tab] and "next" or "prev"
            self:_go(instance, context, kind, function() st.tab, st.page = tab.id, 1 end)
        end)
    end

    local has_mini = self:_current(st) ~= nil
    local mini_h = has_mini and (scale(62) + scale(8)) or 0
    local pager_h = scale(54)
    local top = ty + th + scale(10)
    local bottom = H - pager_h - mini_h
    local area_h = bottom - top
    local pages = 1

    if #st.tracks == 0 then
        add(root, Paint:new{
            w = W, h = area_h,
            painter = function(bb, x, y, w, h)
                local isz = scale(86)
                Icon.note(bb, x + (w - isz) / 2, y + h / 2 - scale(90), isz, pal.outline)
                centerText(bb, T("Keine Musik gefunden.", "No music found."), x, y + h / 2 + scale(8), w, scale(26), scale(15), pal.ink, true)
                centerText(bb, T("Lege Dateien in den Ordner „Music“.", "Put files into the “Music” folder."), x, y + h / 2 + scale(36), w, scale(26), scale(12), pal.ink2, false)
            end,
        }, 0, top)
    elseif st.tab == "songs" then
        local row_h = scale(68)
        local per_page = max(1, floor(area_h / row_h))
        pages = max(1, math.ceil(#st.tracks / per_page))
        st.page = min(st.page, pages)
        local first = (st.page - 1) * per_page + 1
        local current = self:_current(st)
        for index = first, min(#st.tracks, first + per_page - 1) do
            local track = st.tracks[index]
            rowTrack(root, st, pal, margin, top + (index - first) * row_h, W - 2 * margin, row_h, track,
                current == track, function() self:playList(instance, context, st.tracks, index, false) end)
        end
    elseif st.tab == "albums" then
        local gap = scale(12)
        local cw = floor((W - 2 * margin - gap) / 2)
        local card_h = cw + scale(52)
        local rows = max(1, floor((area_h + gap) / (card_h + gap)))
        local per_page = rows * 2
        pages = max(1, math.ceil(#st.albums / per_page))
        st.page = min(st.page, pages)
        local first = (st.page - 1) * per_page + 1
        for index = first, min(#st.albums, first + per_page - 1) do
            local album = st.albums[index]
            local slot = index - first
            local x = margin + (slot % 2) * (cw + gap)
            local y = top + floor(slot / 2) * (card_h + gap)
            add(root, Cell:new{
                w = cw, h = card_h,
                painter = function(bb, px, py, pw, ph)
                    rr(bb, px + scale(3), py + scale(3), pw, pw, mix(pal.outline, pal.background, .5), scale(16))
                    drawCover(bb, px, py, pw - scale(2), scale(16), album.cover_track, coverThumb(album.cover_track, pw - scale(2)), pal.background, album.title)
                    drawText(bb, album.title, px + scale(4), py + pw + scale(6), scale(14), pal.ink, true, pw - scale(8), "cfont")
                    drawText(bb, album.artist or "", px + scale(4), py + pw + scale(28), scale(11), pal.ink2, false, pw - scale(8))
                end,
                callback = function()
                    self:_go(instance, context, "open", function() st.view, st.detail, st.detail_page = "detail", { kind = "album", item = album }, 1 end)
                end,
            }, x, y)
        end
    else
        local row_h = scale(64)
        local per_page = max(1, floor(area_h / row_h))
        pages = max(1, math.ceil(#st.artists / per_page))
        st.page = min(st.page, pages)
        local first = (st.page - 1) * per_page + 1
        for index = first, min(#st.artists, first + per_page - 1) do
            local artist = st.artists[index]
            add(root, Cell:new{
                w = W - 2 * margin, h = row_h,
                painter = function(bb, px, py, pw, ph)
                    local d = ph - scale(14)
                    InkUI.disc(bb, px + d / 2, py + ph / 2, d / 2, coverColor(artist.name))
                    centerText(bb, (artist.name:sub(1, 1) or "?"):upper(), px, py + (ph - d) / 2, d, d, scale(20), WHITE, true, "cfont")
                    drawText(bb, artist.name, px + d + scale(14), py + scale(10), scale(16), pal.ink, true, pw - d - scale(30), "cfont")
                    drawText(bb, string.format(T("%d Titel · %d Alben", "%d tracks · %d albums"), #artist.tracks, #artist.albums),
                        px + d + scale(14), py + scale(36), scale(11), pal.ink2, false, pw - d - scale(30))
                    rect(bb, px + d + scale(14), py + ph - 1, pw - d - scale(14), 1, mix(pal.outline, pal.background, .5))
                end,
                callback = function()
                    self:_go(instance, context, "open", function() st.view, st.detail, st.detail_page = "detail", { kind = "artist", item = artist }, 1 end)
                end,
            }, margin, top + (index - first) * row_h)
        end
    end

    st.page_count = pages
    if has_mini then self:_miniPlayer(instance, context, st, root, W, bottom + scale(4), pal) end
    if pages > 1 then
        pager(root, st, pal, W, H - pager_h, pager_h, st.page, pages,
            function() if st.page > 1 then self:_go(instance, context, "prev", function() st.page = st.page - 1 end) end end,
            function() if st.page < pages then self:_go(instance, context, "next", function() st.page = st.page + 1 end) end end)
    end
end

function Music:_buildDetail(instance, context, st, root, W, H, pal)
    local margin = MARGIN()
    local d = st.detail
    local item = d and d.item
    local list = item and item.tracks or {}
    local title = d.kind == "album" and item.title or item.name
    local sub = d.kind == "album" and (item.artist or "") or string.format(T("%d Titel · %d Alben", "%d tracks · %d albums"), #list, #item.albums)
    self:_header(root, W, pal, title, sub, function() self:onBack(instance) end)
    local bsz = scale(44)
    iconButton(root, W - margin - bsz, scale(14), bsz, "shuffle", {
        bg = pal.variant, fg = pal.ink, icon_scale = .52,
        callback = function() self:playList(instance, context, list, 1, true) end,
    })
    iconButton(root, W - margin - 2 * bsz - scale(8), scale(14), bsz, "play", {
        bg = pal.accent, fg = pal.on_accent, icon_scale = .5,
        callback = function() self:playList(instance, context, list, 1, false) end,
    })
    local has_mini = self:_current(st) ~= nil
    local mini_h = has_mini and (scale(62) + scale(8)) or 0
    local pager_h = scale(54)
    local top = scale(96)
    local bottom = H - pager_h - mini_h
    local row_h = scale(68)
    local per_page = max(1, floor((bottom - top) / row_h))
    local pages = max(1, math.ceil(#list / per_page))
    st.detail_page = min(st.detail_page, pages)
    local first = (st.detail_page - 1) * per_page + 1
    local current = self:_current(st)
    for index = first, min(#list, first + per_page - 1) do
        local track = list[index]
        rowTrack(root, st, pal, margin, top + (index - first) * row_h, W - 2 * margin, row_h, track, current == track,
            function() self:playList(instance, context, list, index, false) end)
    end
    st.page_count = pages
    if has_mini then self:_miniPlayer(instance, context, st, root, W, bottom + scale(4), pal) end
    if pages > 1 then
        pager(root, st, pal, W, H - pager_h, pager_h, st.detail_page, pages,
            function() if st.detail_page > 1 then self:_go(instance, context, "prev", function() st.detail_page = st.detail_page - 1 end) end end,
            function() if st.detail_page < pages then self:_go(instance, context, "next", function() st.detail_page = st.detail_page + 1 end) end end)
    end
end

-- Now playing ---------------------------------------------------------------------------
function Music:_buildNow(instance, context, st, root, W, H, pal)
    local track = self:_current(st)
    if not track then st.view = "library" return self:_buildLibrary(instance, context, st, root, W, H, pal) end
    local margin = MARGIN()
    local landscape = W > H * 1.15
    local top_h = scale(64)

    -- top bar
    add(root, Paint:new{
        w = W, h = top_h,
        painter = function(bb, x, y, w, h)
            centerText(bb, T("Wiedergabe", "Now playing"), x, y, w, h, scale(15), pal.ink2, true)
        end,
    }, 0, 0)
    iconButton(root, margin, scale(10), scale(44), "down", {
        bg = pal.variant, fg = pal.ink, icon_scale = .6,
        callback = function() self:onBack(instance) end,
    })
    iconButton(root, W - margin - scale(44), scale(10), scale(44), "queue", {
        bg = pal.variant, fg = pal.ink, icon_scale = .56, callback = function() self:_showQueue(instance, context) end,
    })

    -- layout
    local cs, cx, cy, px, pw
    if landscape then
        cs = min(H - top_h - margin * 2, floor(W * 0.42))
        cx, cy = margin * 2, top_h + floor((H - top_h - cs) / 2)
        px, pw = cx + cs + margin * 2, W - (cx + cs + margin * 2) - margin * 2
    else
        cs = min(W - 2 * scale(40), floor((H - top_h) * 0.42))
        cx, cy = floor((W - cs) / 2), top_h + scale(8)
        px, pw = margin * 2, W - margin * 4
    end
    local radius = scale(26)
    local thumb = coverThumb(track, cs)
    add(root, Paint:new{
        w = cs + scale(8), h = cs + scale(8),
        painter = function(bb, x, y, w, h)
            rr(bb, x + scale(5), y + scale(7), cs, cs, mix(pal.outline, pal.background, .45), radius)
            drawCover(bb, x, y, cs, radius, track, thumb, pal.background, track.album)
        end,
    }, cx, cy)

    local ty = landscape and (cy + scale(10)) or (cy + cs + scale(26))
    add(root, Paint:new{
        w = pw, h = scale(96),
        painter = function(bb, x, y, w, h)
            local al = landscape and "left" or "center"
            local function line(text, yy, size, fg, bold, face)
                local tw = textSize(text, size, bold, face)
                tw = min(tw, w)
                local xx = al == "center" and x + floor((w - tw) / 2) or x
                drawText(bb, text, xx, y + yy, size, fg, bold, w, face)
            end
            line(track.title, 0, scale(23), pal.ink, true, "cfont")
            line(track.artist, scale(36), scale(15), pal.ink2, false)
            line(track.album, scale(62), scale(12), pal.ink2, false)
        end,
    }, px, ty)

    -- equalizer bars next to the title block
    local eq_w, eq_h = scale(34), scale(24)
    liveRegion(root, st, "eq", landscape and (px + pw - eq_w) or (W - margin - eq_w - scale(4)), ty + scale(4), eq_w, eq_h, function(bb, x, y, w, h)
        local playing = Engine.player ~= nil and not Engine.player.paused
        local heights = { .5, .9, .65, .8 }
        for i = 1, 4 do
            local f = playing and (0.25 + 0.75 * math.abs(math.sin((st.eq + i * 1.7) * 0.9 + i))) or 0.3
            local bh = max(scale(3), floor(h * f))
            rr(bb, x + (i - 1) * floor(w / 4), y + h - bh, floor(w / 4) - scale(3), bh, pal.accent, scale(2))
        end
    end)

    -- progress
    local py = landscape and (ty + scale(112)) or (ty + scale(112))
    local bar_h = scale(10)
    local function progressPaint(bb, x, y, w, h)
        local player = Engine.player
        local dur = (player and player.duration) or track.dur
        local pos = player and player:position() or 0
        local frac = (dur and dur > 0) and min(1, pos / dur) or 0
        local by = y + scale(8)
        rr(bb, x, by, w, bar_h, pal.variant, floor(bar_h / 2))
        if frac > 0 then rr(bb, x, by, max(bar_h, floor(w * frac)), bar_h, pal.accent, floor(bar_h / 2)) end
        InkUI.disc(bb, x + max(bar_h / 2, w * frac), by + bar_h / 2, scale(9), pal.accent)
        drawText(bb, fmtTime(pos), x, y + scale(30), scale(12), pal.ink2, true)
        local rtext = (player and player.external) and "" or (dur and ("-" .. fmtTime(max(0, dur - pos))) or "")
        local rw = textSize(rtext, scale(12), true)
        drawText(bb, rtext, x + w - rw, y + scale(30), scale(12), pal.ink2, true)
    end
    liveRegion(root, st, "progress", px, py, pw, scale(52), progressPaint)
    add(root, Cell:new{
        w = pw, h = scale(44), painter = function() end,
        callback = function(ges)
            local x0 = st.live.progress and st.live.progress.x or px
            local pos = ges and ges.pos
            if pos then self:_seek(instance, max(0, min(1, (pos.x - x0) / pw))) end
        end,
    }, px, py)

    -- controls
    local cy2 = py + scale(66)
    local big = scale(80)
    local small = scale(52)
    local row_h = big + scale(8)
    liveRegion(root, st, "controls", px, cy2, pw, row_h, function(bb, x, y, w, h)
        local playing = Engine.player ~= nil and not Engine.player.paused
        local slot = floor(w / 5)
        local function center(i) return x + slot * (i - 1) + slot / 2, y + h / 2 end
        local c1x, c1y = center(1)
        local sh_on = st.shuffle
        if sh_on then InkUI.disc(bb, c1x, c1y, small / 2, mix(pal.accent, pal.background, .75)) end
        Icon.shuffle(bb, c1x - small * .3, c1y - small * .3, small * .6, sh_on and pal.accent or pal.ink2)
        local c2x, c2y = center(2)
        Icon.prev(bb, c2x - small * .35, c2y - small * .35, small * .7, pal.ink)
        local c3x, c3y = center(3)
        InkUI.disc(bb, c3x, c3y, big / 2, pal.accent)
        local isz = floor(big * .46)
        local ic = (playing and not Engine.loading) and Icon.pause or Icon.play
        if Engine.loading then
            for i = 0, 2 do InkUI.disc(bb, c3x + (i - 1) * scale(14), c3y, scale(4) + ((st.eq + i) % 3) * scale(1), pal.on_accent) end
        else
            ic(bb, c3x - isz / 2, c3y - isz / 2, isz, pal.on_accent)
        end
        local c4x, c4y = center(4)
        Icon.next(bb, c4x - small * .35, c4y - small * .35, small * .7, pal.ink)
        local c5x, c5y = center(5)
        local rep = st.repeat_mode
        if rep ~= "off" then InkUI.disc(bb, c5x, c5y, small / 2, mix(pal.accent, pal.background, .75)) end
        Icon["repeat"](bb, c5x - small * .3, c5y - small * .3, small * .6, rep ~= "off" and pal.accent or pal.ink2,
            rep ~= "off" and mix(pal.accent, pal.background, .75) or pal.background, rep == "one")
    end)
    local slot = floor(pw / 5)
    local function hit(i, fn)
        add(root, Cell:new{ w = slot, h = row_h, painter = function() end, callback = fn }, px + slot * (i - 1), cy2)
    end
    hit(1, function()
        st.shuffle = not st.shuffle
        saveSetting("shuffle", st.shuffle)
        self:_paintLive(st, "controls")
    end)
    hit(2, function() self:_previous(instance) end)
    hit(3, function() self:_toggle(instance) end)
    hit(4, function() self:_advance(instance, false) end)
    hit(5, function()
        local order = { off = "all", all = "one", one = "off" }
        st.repeat_mode = order[st.repeat_mode] or "off"
        saveSetting("repeat", st.repeat_mode)
        self:_paintLive(st, "controls")
    end)

    -- status line
    liveRegion(root, st, "status", px, cy2 + row_h + scale(8), pw, scale(40), function(bb, x, y, w, h)
        local text
        if st.status then text = st.status
        elseif Engine.loading then
            text = T("Wird vorbereitet", "Preparing") .. string.rep(" .", (st.eq % 3) + 1)
        end
        if text then centerText(bb, text, x, y, w, h, scale(12), st.status and RED or pal.ink2, false) end
    end)
end

function Music:buildPane(instance, context)
    local st = self:_state(instance, context)
    local W, H = context.dimen.w, context.dimen.h
    local pal = getPalette(context)
    st.pal = pal
    st.live, st.live_fn = {}, {}

    local pane = InputContainer:new{ dimen = Geom:new{ w = W, h = H } }
    local root = OverlapGroup:new{ dimen = Geom:new{ w = W, h = H }, allow_mirroring = false }
    add(root, Paint:new{ w = W, h = H, painter = function(bb, x, y, w, h) rect(bb, x, y, w, h, pal.background) end }, 0, 0)
    pane[1] = root

    if not st.scanned and not st.scanning then
        UIManager:nextTick(function() UIManager:scheduleIn(0.1, function() self:_scan(instance) end) end)
    end

    pane.ges_events = { SwipeMusic = { GestureRange:new{ ges = "swipe", range = function() return pane.dimen end } } }
    function pane.onSwipeMusic(_, _, ges)
        local dir = ges and ges.direction
        if st.view == "now" then
            if dir == "west" then self:_advance(instance, false)
            elseif dir == "east" then self:_previous(instance)
            elseif dir == "south" then self:onBack(instance)
            else return false end
            return true
        end
        local key = st.view == "detail" and "detail_page" or "page"
        local pages = st.page_count or 1
        if dir == "west" and st[key] < pages then
            self:_go(instance, context, "next", function() st[key] = st[key] + 1 end)
        elseif dir == "east" and st[key] > 1 then
            self:_go(instance, context, "prev", function() st[key] = st[key] - 1 end)
        elseif dir == "east" and st.view == "detail" then
            self:onBack(instance)
        else
            return false
        end
        return true
    end

    if not st.scanned then
        self:_buildScanning(instance, context, st, root, W, H, pal)
    elseif st.view == "now" then
        self:_buildNow(instance, context, st, root, W, H, pal)
    elseif st.view == "detail" and st.detail then
        self:_buildDetail(instance, context, st, root, W, H, pal)
    else
        st.view = "library"
        self:_buildLibrary(instance, context, st, root, W, H, pal)
    end
    return pane
end

return Music
