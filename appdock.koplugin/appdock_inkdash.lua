--[[-- Ink Dash: a jump-and-run for two. Split screen on one device or over Wi-Fi (UDP). ]]
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Color = require("appdock_color")
local tr = require("appdock_gamestats").tr

local Screen = Device.screen
local floor, max, min = math.floor, math.max, math.min
local function S(v) return Screen:scaleBySize(v) end
local PORT, STEP = 47810, 0.1

-- name, speed (cells/s), length, hardest pattern, sky, ground, accent
local LEVELS = {
    { "Erste Tinte", 4.0, 70, 2, { 180, 224, 255 }, { 40, 90, 170 }, { 255, 90, 90 } },
    { "Neonwald", 4.4, 85, 3, { 190, 240, 190 }, { 30, 110, 70 }, { 255, 150, 0 } },
    { "Lavahof", 4.8, 100, 4, { 255, 214, 170 }, { 150, 50, 30 }, { 120, 0, 90 } },
    { "Eisgipfel", 5.2, 110, 5, { 215, 245, 255 }, { 60, 130, 170 }, { 30, 40, 140 } },
    { "Bonbonfabrik", 5.6, 120, 6, { 255, 215, 240 }, { 170, 50, 130 }, { 0, 150, 170 } },
    { "Sternennacht", 6.0, 135, 6, { 70, 70, 140 }, { 30, 20, 70 }, { 255, 215, 60 } },
    { "Schwarzes Loch", 6.5, 150, 7, { 55, 30, 70 }, { 10, 5, 20 }, { 0, 240, 200 } },
}
-- "." ground, "^" spike, digits = block height
local PATTERNS = { "^", "111", "^^", "1122", "11..11", "11^^11", "^^^" }
local SKINS = {
    { "Klecks", { 255, 200, 0 }, "KKKKKKKK|KYYYYYYK|KYWKYWKK|KYKKYKKK|KYYYYYYK|KYKKKKYK|KYYYYYYK|KKKKKKKK" },
    { "Frosch", { 70, 200, 80 }, "KWWKKWWK|KWKYYKWK|KYYYYYYK|KYYYYYYK|KKKKKKKK|KYRRRRYK|KYYYYYYK|KKKKKKKK" },
    { "Ninja", { 90, 90, 110 }, "KKKKKKKK|KYYYYYYK|KRRRRRRR|KWKYYWKR|KYYYYYYK|KYYYYYYK|KYYYYYYK|KKKKKKKK" },
    { "Roboter", { 150, 190, 210 }, "...KK...|KKKKKKKK|KYYYYYYK|KRRYYRRK|KYYYYYYK|KYKWKWYK|KYYYYYYK|KKKKKKKK" },
    { "Geist", { 200, 160, 255 }, "..KKKK..|.KYYYYK.|KYYYYYYK|KWKYYWKK|KYYYYYYK|KYYKKYYK|KYYYYYYK|KYKYYKYK" },
    { "Krone", { 255, 80, 140 }, "Y.YY.Y.Y|YYYYYYYY|KKKKKKKK|KWKRRWKK|KRRRRRRK|KRKKKKRK|KRRRRRRK|KKKKKKKK" },
}

local Dash = {}

-- Deterministic, so both devices build the same track.
function Dash.build(n)
    local L, seed, cells = LEVELS[n], 7919 * n, {}
    local function rnd(m) seed = (seed * 75 + 74) % 65537; return seed % m end
    local function add(str) for c in str:gmatch(".") do cells[#cells + 1] = c end end
    add(string.rep(".", 9))
    while #cells < L[3] do
        add(PATTERNS[rnd(L[4]) + 1])
        add(string.rep(".", 5 + rnd(3)))
    end
    add(string.rep(".", 8))
    return cells
end

function Dash.runner() return { x = 0, y = 0, vy = 0, ground = true, dead = 0, tries = 1, spin = 0 } end

function Dash.jump(p, speed)
    if p.ground and p.dead <= 0 and not p.done then
        local T = 4 / speed
        p.vy, p.g, p.ground = 4 * 2.1 / T, 8 * 2.1 / (T * T), false
    end
end

function Dash.step(p, cells, speed, dt)
    if p.done then return end
    if p.dead > 0 then
        p.dead = p.dead - dt
        if p.dead <= 0 then p.x, p.y, p.vy, p.ground, p.tries = 0, 0, 0, true, p.tries + 1 end
        return
    end
    p.x = p.x + speed * dt
    local floor_h, spike = 0, false
    for c = floor(p.x + .2), floor(p.x + .8) do
        local t = cells[c + 1] or "."
        floor_h = max(floor_h, tonumber(t) or 0)
        if t == "^" and p.x + .8 > c + .25 and p.x + .2 < c + .75 then spike = true end
    end
    p.vy = p.vy - (p.g or 30) * dt
    p.y = p.y + p.vy * dt
    if p.y < floor_h - .45 or (spike and p.y < .6) then p.dead = .8; return end
    if p.y <= floor_h and p.vy <= 0 then p.y, p.vy, p.ground = floor_h, 0, true
    else p.ground = false; p.spin = p.spin + dt * 8 end
    if p.x >= #cells - 4 then p.done = true end
end

-- Ordered dithering with the eight pure colors, which the fast E-Ink waveform
-- can show. Each color is built once as a tile and then only copied.
local BAYER = { 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 }
local tiles = {}

local function tile(bb, c)
    local key = c[1] * 65536 + c[2] * 256 + c[3] + bb:getType() * 16777216
    if tiles[key] then return tiles[key] end
    local cell = max(1, floor(S(1)))
    local size = cell * 4 * 16
    local t = Blitbuffer.new(size, size, bb:getType())
    for y = 0, size - 1, cell do
        for x = 0, size - 1, cell do
            local level = (BAYER[(floor(y / cell) % 4) * 4 + floor(x / cell) % 4 + 1] + .5) * 255 / 16
            Color.paintRect(t, x, y, cell, cell, Color.make(c[1] > level and 255 or 0,
                c[2] > level and 255 or 0, c[3] > level and 255 or 0))
        end
    end
    tiles[key] = t
    return t
end

local function rect(bb, x, y, w, h, c)
    local x1, y1 = min(x + w, bb:getWidth()), min(y + h, bb:getHeight())
    x, y = max(0, x), max(0, y)
    if x1 <= x or y1 <= y then return end
    local t = tile(bb, c)
    local size = t:getWidth()
    -- aligned to the screen, so the pattern does not shimmer while things move
    local py = y
    while py < y1 do
        local ph = min(size - py % size, y1 - py)
        local px = x
        while px < x1 do
            local pw = min(size - px % size, x1 - px)
            bb:blitFrom(t, px, py, px % size, py % size, pw, ph)
            px = px + pw
        end
        py = py + ph
    end
end
local function text(bb, str, x, y, w, size, c)
    local t = TextWidget:new{ text = str, face = Font:getFace("smallinfofont", size), bold = true,
        fgcolor = Color.make(c[1], c[2], c[3]), max_width = w, padding = 0 }
    t:paintTo(bb, x + floor((w - t:getSize().w) / 2), y)
    t:free()
end
local BLACK, WHITE = { 20, 16, 30 }, { 255, 255, 255 }

local function sprite(bb, skin, x, y, cell, turn)
    local rows = {}
    for r in SKINS[skin][3]:gmatch("[^|]+") do rows[#rows + 1] = r end
    local ink = { K = BLACK, W = WHITE, R = { 220, 50, 60 }, Y = SKINS[skin][2] }
    for r = 1, 8 do
        for c = 1, 8 do
            local col = ink[rows[r]:sub(c, c)]
            if col then
                local i, j = c - 1, r - 1
                for _ = 1, turn % 4 do i, j = 7 - j, i end
                rect(bb, x + i * cell, y + j * cell, cell, cell, col)
            end
        end
    end
end

local View = InputContainer:extend{ appdock = nil }

function View:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    local s = self.appdock.settings
    s.inkdash = s.inkdash or { done = 0, skin = 1, skin2 = 2 }
    self.save, self.zones, self.mode, self.level, self.state = s.inkdash, {}, "split", 1, "menu"
    self.ges_events = { Touch = { GestureRange:new{ ges = "touch", range = self.dimen } } }
    if Device:hasKeys() then self.key_events = { Close = { { Device.input.group.Back } } } end
    self.id = tostring(os.time() % 100000) .. tostring(math.random(1000, 9999))
    self.tick_fn = function() self:tick() end
end

function View:button(bb, label, x, y, w, h, on, action)
    rect(bb, x, y, w, h, BLACK)
    rect(bb, x + S(3), y + S(3), w - S(6), h - S(6), on and { 255, 212, 0 } or WHITE)
    text(bb, label, x + S(4), y + floor(h / 2) - S(10), w - S(8), 15, BLACK)
    self.zones[#self.zones + 1] = { x, y, w, h, action }
end

function View:unlocked(skin) return skin <= self.save.done + 2 end

function View:paintMenu(bb)
    local W, H, m = self.dimen.w, self.dimen.h, S(16)
    local w = W - 2 * m
    rect(bb, 0, 0, W, H, { 190, 225, 255 })
    text(bb, "INK DASH", 0, S(14), W, 34, BLACK)
    local bh, y = floor(H * .055), S(70)
    self:button(bb, tr("2 Spieler, 1 Gerät", "2 players, 1 device"), m, y, floor(w / 2) - S(4), bh, self.mode == "split",
        function() self.mode = "split" end)
    self:button(bb, tr("WLAN, 2 Geräte", "Wi-Fi, 2 devices"), m + floor(w / 2) + S(4), y, floor(w / 2) - S(4), bh, self.mode == "lan",
        function() self.mode = "lan" end)
    y = y + bh + S(14)
    for i, L in ipairs(LEVELS) do
        self:button(bb, i .. ". " .. L[1] .. (i <= self.save.done and " ★" or ""), m, y, w, bh, self.level == i,
            function() self.level = i end)
        y = y + bh + S(4)
    end
    local sw = floor(w / #SKINS)
    for p, key in ipairs({ "skin", "skin2" }) do
        if p == 1 or self.mode == "split" then
            y = y + S(8)
            text(bb, tr("Skin Spieler ", "Skin player ") .. p, m, y, w, 13, BLACK)
            y = y + S(20)
            for i = 1, #SKINS do
                local x, open = m + (i - 1) * sw, self:unlocked(i)
                if self.save[key] == i then rect(bb, x, y - S(4), sw, sw, { 255, 212, 0 }) end
                local cell = max(1, floor((sw - S(12)) / 8))
                if open then sprite(bb, i, x + floor((sw - 8 * cell) / 2), y - S(4) + floor((sw - 8 * cell) / 2), cell, 0)
                else text(bb, "?", x, y + floor(sw / 4), sw, 22, BLACK) end
                self.zones[#self.zones + 1] = { x, y - S(4), sw, sw, function() if open then self.save[key] = i end end }
            end
            y = y + sw
        end
    end
    self:button(bb, "▶ START", m, H - bh * 2 - S(8), w, bh, true, function() self:start() end)
    self:button(bb, tr("Beenden", "Quit"), m, H - bh - S(4), w, bh, false, function() self:onClose() end)
end

function View:paintLane(bb, y, h, me, other, skin, label)
    local W, L = self.dimen.w, LEVELS[self.level]
    local c = max(8, floor(min(W / 11, h / 5.5)))
    local base = y + h - c
    rect(bb, 0, y, W, h, L[5])
    -- parallax: stars above, hills behind
    for i = 0, 12 do
        local sx = (i * 137 - floor(me.x * c * .15)) % (W + c) - c
        rect(bb, sx, y + S(30) + (i * 53) % max(1, floor(h * .35)), S(4), S(4), WHITE)
        local hx = (i * c * 3 - floor(me.x * c * .4)) % (13 * c * 3) - 3 * c
        for k = 0, 2 do rect(bb, hx + k * floor(c / 2), base - (k + 1) * floor(c / 3), (3 - k) * c, floor(c / 3), L[6]) end
    end
    rect(bb, 0, base, W, c, L[6])
    rect(bb, 0, base, W, S(3), L[7])
    local px = 2 * c
    local function screen_x(wx) return px + floor((wx - me.x) * c) end
    for i = max(1, floor(me.x) - 2), min(#self.cells, floor(me.x) + floor(W / c) + 2) do
        local t, x = self.cells[i], screen_x(i - 1)
        if t == "^" then
            for k = 0, 4 do
                local sw = floor(c * (5 - k) / 5)
                rect(bb, x + floor((c - sw) / 2), base - (k + 1) * floor(c / 6), sw, floor(c / 6), k == 4 and WHITE or L[7])
            end
        elseif t ~= "." then
            for k = 1, tonumber(t) do
                rect(bb, x, base - k * c, c, c, BLACK)
                rect(bb, x + S(3), base - k * c + S(3), c - S(6), c - S(6), L[7])
            end
        end
    end
    local goal = screen_x(#self.cells - 3)
    for k = 0, 7 do rect(bb, goal + (k % 2) * S(8), base - (k + 1) * floor(c / 2), S(8), floor(c / 2), k % 2 == 0 and BLACK or WHITE) end
    local cell = max(1, floor(c / 8))
    local function draw(p, sk, ghost)
        local x, py = screen_x(p.x), base - floor(p.y * c) - 8 * cell
        if p.dead > 0 then
            local r = floor((.8 - p.dead) * c * 2.5) + S(4)
            for _, d in ipairs({ { 1, 0 }, { -1, 0 }, { 0, -1 }, { 1, -1 }, { -1, -1 } }) do
                rect(bb, x + d[1] * r, py + d[2] * r, cell * 2, cell * 2, SKINS[sk][2])
            end
            return
        end
        if ghost then rect(bb, x + 2 * cell, py - S(10), 4 * cell, S(5), BLACK)
        else for k = 1, 3 do rect(bb, x - k * floor(c / 3), base - floor(p.y * c) - cell * (4 - k), cell * (4 - k), cell * (4 - k), SKINS[sk][2]) end end
        sprite(bb, sk, x, py, cell, p.ground and 0 or floor(p.spin))
    end
    if other then draw(other.p, other.skin, true) end
    draw(me, skin, false)
    rect(bb, 0, y, W, S(24), BLACK)
    local pct = min(100, floor(me.x / (#self.cells - 4) * 100))
    text(bb, string.format("%s  %d%%  ·  %s %d", label, pct, tr("Versuch", "Try"), me.tries), 0, y + S(3), W, 14, WHITE)
end

function View:paintTo(bb)
    self.zones = {}
    if self.state == "menu" then return self:paintMenu(bb) end
    local W, H, a, b = self.dimen.w, self.dimen.h, self.players[1], self.players[2]
    local bar = S(50)
    local half = floor((H - bar) / 2)
    rect(bb, 0, 0, W, H, BLACK)
    if self.mode == "split" then
        self:paintLane(bb, 0, half, a, { p = b, skin = self.save.skin2 }, self.save.skin, "P1")
        self:paintLane(bb, half + S(4), half - S(4), b, { p = a, skin = self.save.skin }, self.save.skin2, "P2")
    else
        local peer = self.peer and { p = self.peer, skin = self.peer.skin }
        self:paintLane(bb, floor(half / 2), half, a, peer, self.save.skin, tr("Du", "You"))
        local status = not self.peer and tr("Warte auf Mitspieler im selben Level …", "Waiting for a player on the same level …")
            or string.format(tr("Gegner: %d%%, Versuch %d", "Rival: %d%%, try %d"),
                min(100, floor(self.peer.x / (#self.cells - 4) * 100)), self.peer.tries)
        text(bb, status, 0, floor(half * 1.7), W, 18, WHITE)
    end
    if self.winner then text(bb, self.winner, 0, half - S(14), W, 30, { 255, 212, 0 }) end
    self:button(bb, tr("Menü", "Menu"), 0, H - bar, W, bar, false, function() self:stop() end)
end

function View:start()
    self.cells = Dash.build(self.level)
    self.players = { Dash.runner(), Dash.runner() }
    self.peer, self.winner, self.wait = nil, nil, 1.5
    if self.mode == "lan" then
        local ok = pcall(function()
            local udp = require("socket").udp()
            udp:settimeout(0)
            udp:setoption("reuseaddr", true)
            assert(udp:setsockname("*", PORT))
            assert(udp:setoption("broadcast", true))
            self.udp = udp
        end)
        if not ok then self.mode = "split" end
    end
    self.state = "play"
    self.last = require("ui/time").now()
    UIManager:scheduleIn(STEP, self.tick_fn)
end

function View:sync()
    local p = self.players[1]
    self.udp:sendto(string.format("INKDASH %s %d %.2f %.2f %d %d %d %d", self.id, self.level, p.x, p.y,
        self.save.skin, p.tries, p.done and 1 or 0, p.dead > 0 and 1 or 0), "255.255.255.255", PORT)
    for _ = 1, 20 do
        local msg = self.udp:receive()
        if not msg then break end
        local id, lv, x, y, skin, tries, done, dead = msg:match("^INKDASH (%d+) (%d+) ([%d.]+) ([%d.-]+) (%d+) (%d+) (%d) (%d)$")
        skin = tonumber(skin)
        if id and id ~= self.id and tonumber(lv) == self.level and SKINS[skin] then
            self.peer = { x = tonumber(x) or 0, y = tonumber(y) or 0, skin = skin, tries = tonumber(tries),
                done = done == "1", dead = dead == "1" and .4 or 0, ground = true, spin = 0 }
        end
    end
end

function View:tick()
    if self.state ~= "play" then return end
    local time = require("ui/time")
    local now = time.now()
    local dt = min(.2, time.to_s(now - self.last))
    self.last = now
    if self.udp then self:sync() end
    if not self.udp or self.peer or self.wait < 1.5 then self.wait = self.wait - dt end
    if self.wait <= 0 and not self.winner then
        local speed = LEVELS[self.level][2]
        for i = 1, self.udp and 1 or 2 do
            local p = self.players[i]
            for _ = 1, 4 do Dash.step(p, self.cells, speed, dt / 4) end
            if p.done then
                self.winner = self.udp and tr("Du hast gewonnen!", "You win!") or tr("Spieler " .. i .. " gewinnt!", "Player " .. i .. " wins!")
                self.save.done = max(self.save.done, self.level)
            end
        end
        if not self.winner and self.peer and self.peer.done then self.winner = tr("Gegner gewinnt!", "Rival wins!") end
        if self.winner and self.udp then self:sync() end
    end
    UIManager:setDirty(self, "fast")
    UIManager:scheduleIn(STEP, self.tick_fn)
end

function View:stop()
    self.state = "menu"
    UIManager:unschedule(self.tick_fn)
    if self.udp then self.udp:close(); self.udp = nil end
    UIManager:setDirty(self, "full")
end

function View:onTouch(_, ges)
    local pos = ges.pos
    for _, z in ipairs(self.zones) do
        if pos.x >= z[1] and pos.x < z[1] + z[3] and pos.y >= z[2] and pos.y < z[2] + z[4] then
            z[5]()
            UIManager:setDirty(self, "ui")
            return true
        end
    end
    if self.state == "play" then
        local i = (self.mode == "split" and pos.y > self.dimen.h / 2 - S(25)) and 2 or 1
        Dash.jump(self.players[i], LEVELS[self.level][2])
    end
    return true
end

function View:onClose()
    self:stop()
    self.appdock:_saveSettings()
    UIManager:close(self, "full")
    return true
end
function View:onShow() UIManager:setDirty(self, "full"); return true end
function View:onCloseWidget() UIManager:unschedule(self.tick_fn); if self.udp then self.udp:close(); self.udp = nil end end

function Dash.open(appdock) UIManager:show(View:new{ appdock = appdock }) end

return Dash
