--[[--
AppDock Dither: in-place ordered dithering of a screen buffer onto the eight
fast E-Ink colors (black, white, red, green, blue, yellow, cyan, magenta).

Color E-Ink panels refresh these eight colors with the fast waveform; every
other color needs the slow full-color waveform. Window Mode (Beta) runs the
whole window surface through this filter so it can be refreshed quickly.

The filter is idempotent: pixels that already consist of pure 0/255 channels
stay unchanged, so repainting a partly dithered buffer is harmless. The Bayer
8x8 matrix is the same one AppDock Draw uses, so both look alike. The pattern
is applied in physical buffer coordinates, which makes it independent of the
screen rotation.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ffi = require("ffi")
local bit = require("bit")

local band, rshift = bit.band, bit.rshift

local Dither = {}

-- 8x8 Bayer thresholds (2..254), identical to appdock_draw.lua.
local THRESHOLDS = ffi.new("uint8_t[64]")
do
    local m, n = { { 0, 2 }, { 3, 1 } }, 2
    local q = { { 0, 2 }, { 3, 1 } }
    while n < 8 do
        local nn, r = n * 2, {}
        for y = 0, nn - 1 do
            r[y + 1] = {}
            for x = 0, nn - 1 do
                r[y + 1][x + 1] = m[(y % n) + 1][(x % n) + 1] * 4 + q[math.floor(y / n) + 1][math.floor(x / n) + 1]
            end
        end
        m, n = r, nn
    end
    for y = 0, 7 do
        for x = 0, 7 do THRESHOLDS[y * 8 + x] = m[y + 1][x + 1] * 4 + 2 end
    end
end

-- 5/6-bit channel to 8-bit channel for RGB565 buffers.
local EXPAND5, EXPAND6 = ffi.new("uint8_t[32]"), ffi.new("uint8_t[64]")
for value = 0, 31 do EXPAND5[value] = math.floor(value * 255 / 31 + 0.5) end
for value = 0, 63 do EXPAND6[value] = math.floor(value * 255 / 63 + 0.5) end

-- Branch-free RGB32 path: the three colour bytes of a pixel are compared against the Bayer threshold at
-- once. For a byte x and threshold t, x > t  <=>  x + (255 - t) carries out of the byte, so the carry
-- bit of every 16-bit lane yields the 0/255 mask. Alpha (top byte, little endian) is left untouched.
-- Produces exactly the same pixels as the per-channel loop below.
local LANE_K = ffi.new("int32_t[64]")
for i = 0, 63 do LANE_K[i] = (255 - THRESHOLDS[i]) * 0x00010001 end
local bor, lshift = bit.bor, bit.lshift
local ARM_LE = ffi.abi("le")

local function ditherRGB32(base, stride, x0, y0, x1, y1)
    for y = y0, y1 do
        local row = ffi.cast("int32_t*", base + y * stride)
        local ks = LANE_K + band(y, 7) * 8
        for x = x0, x1 do
            local w = row[x]
            local k = ks[band(x, 7)]
            local e = band(w, 0x00FF00FF)
            local o = band(rshift(w, 8), 0x00FF00FF)
            local me = band(rshift(e + k, 8), 0x00010001) * 255
            local mo = band(rshift(o + k, 8), 0x00010001) * 255
            row[x] = bor(band(bor(me, lshift(mo, 8)), 0x00FFFFFF), band(w, -16777216))
        end
    end
end

local function ditherPacked(base, stride, x0, y0, x1, y1, channels)
    if channels == 4 and ARM_LE then return ditherRGB32(base, stride, x0, y0, x1, y1) end
    for y = y0, y1 do
        local row = base + y * stride
        local thresholds = THRESHOLDS + band(y, 7) * 8
        for x = x0, x1 do
            local pixel = row + x * channels
            local t = thresholds[band(x, 7)]
            pixel[0] = pixel[0] > t and 255 or 0
            pixel[1] = pixel[1] > t and 255 or 0
            pixel[2] = pixel[2] > t and 255 or 0
        end
    end
end

local function ditherRGB16(base, stride, x0, y0, x1, y1)
    for y = y0, y1 do
        local row = ffi.cast("uint16_t*", base + y * stride)
        local thresholds = THRESHOLDS + band(y, 7) * 8
        for x = x0, x1 do
            local value = row[x]
            local t = thresholds[band(x, 7)]
            local r = EXPAND5[rshift(value, 11)] > t and 0xF800 or 0
            local g = EXPAND6[band(rshift(value, 5), 0x3F)] > t and 0x07E0 or 0
            local b = EXPAND5[band(value, 0x1F)] > t and 0x001F or 0
            row[x] = r + g + b
        end
    end
end

local function ditherGray(base, stride, x0, y0, x1, y1)
    for y = y0, y1 do
        local row = base + y * stride
        local thresholds = THRESHOLDS + band(y, 7) * 8
        for x = x0, x1 do
            row[x] = row[x] > thresholds[band(x, 7)] and 255 or 0
        end
    end
end

-- Dithers the buffer in place; `region` ({ x, y, w, h } in logical screen
-- coordinates) limits the work to that area, nil means the whole buffer.
-- Returns true when the buffer type is supported.
function Dither.apply(bb, region)
    if not bb or not bb.data then return false end
    local kind = bb:getType()
    -- Raw (physical) geometry: independent of any screen rotation.
    local x0, y0, x1, y1 = 0, 0, bb.w - 1, bb.h - 1
    if region and bb.getPhysicalRect then
        local px, py, pw, ph = bb:getPhysicalRect(region.x, region.y, region.w, region.h)
        x0, y0 = math.max(0, px), math.max(0, py)
        x1, y1 = math.min(x1, px + pw - 1), math.min(y1, py + ph - 1)
    end
    if x1 < x0 or y1 < y0 then return true end
    local stride = bb.stride
    local base = ffi.cast("uint8_t*", bb.data)
    if kind == Blitbuffer.TYPE_BBRGB32 then
        ditherPacked(base, stride, x0, y0, x1, y1, 4)
    elseif kind == Blitbuffer.TYPE_BBRGB24 then
        ditherPacked(base, stride, x0, y0, x1, y1, 3)
    elseif kind == Blitbuffer.TYPE_BBRGB16 then
        ditherRGB16(base, stride, x0, y0, x1, y1)
    elseif kind == Blitbuffer.TYPE_BB8 then
        ditherGray(base, stride, x0, y0, x1, y1)
    else
        return false
    end
    return true
end

-- Edge-preserving dither for moving pictures (RGB32 only): reads `src`, writes `dst` (same size,
-- not the same buffer). Where the local brightness jumps (text, icons, borders) every pixel is cut
-- hard at the middle of that jump, so outlines stay crisp. Only flat areas get the Bayer pattern,
-- with near black / near white pulled to pure so backgrounds stay free of speckles.
local EDGE = 44
local LEVEL = ffi.new("uint8_t[256]")
for v = 0, 255 do LEVEL[v] = math.max(0, math.min(255, math.floor((v - 40) * 255 / 175 + .5))) end

-- Bytes are B, G, R, A; the weights only need to be roughly right.
local function lumaRow(out, src, y)
    local p = ffi.cast("uint8_t*", src.data) + y * src.stride
    for x = 0, src.w - 1 do
        out[x] = rshift(p[x * 4] * 29 + p[x * 4 + 1] * 150 + p[x * 4 + 2] * 77, 8)
    end
end

function Dither.sharp(src, dst, y0, rows)
    if not (src and dst and src:getType() == Blitbuffer.TYPE_BBRGB32) then return false end
    local w, h = src.w, src.h
    local first, last = math.max(0, y0), math.min(h - 1, y0 + rows - 1)
    if last < first then return true end
    local up, mid, down = ffi.new("uint8_t[?]", w), ffi.new("uint8_t[?]", w), ffi.new("uint8_t[?]", w)
    lumaRow(up, src, math.max(0, first - 1))
    lumaRow(mid, src, first)
    for y = first, last do
        lumaRow(down, src, math.min(h - 1, y + 1))
        local s = ffi.cast("uint8_t*", src.data) + y * src.stride
        local d = ffi.cast("uint8_t*", dst.data) + y * dst.stride
        local thresholds = THRESHOLDS + band(y, 7) * 8
        for x = 0, w - 1 do
            local l = mid[x]
            local a, b = mid[x > 0 and x - 1 or 0], mid[x < w - 1 and x + 1 or x]
            local lo = math.min(l, a, b, up[x], down[x])
            local hi = math.max(l, a, b, up[x], down[x])
            local i = x * 4
            if hi - lo > EDGE then
                local t = rshift(lo + hi, 1)
                d[i] = s[i] > t and 255 or 0
                d[i + 1] = s[i + 1] > t and 255 or 0
                d[i + 2] = s[i + 2] > t and 255 or 0
            else
                local t = thresholds[band(x, 7)]
                d[i] = LEVEL[s[i]] > t and 255 or 0
                d[i + 1] = LEVEL[s[i + 1]] > t and 255 or 0
                d[i + 2] = LEVEL[s[i + 2]] > t and 255 or 0
            end
            d[i + 3] = s[i + 3]
        end
        up, mid, down = mid, down, up
    end
    return true
end

return Dither
