--[[-- Games Hub: Store games with cover art, statistics and achievements, a weekly
leaderboard and a game chat. Needs a TBS account. ]]
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local Screen = Device.screen
local Stats = require("appdock_gamestats")
local Color = require("appdock_color")
local function S(v) return Screen:scaleBySize(v) end

local tr = Stats.tr

local Hub = {}

local function record(appdock, app_id)
    local id = type(app_id) == "string" and app_id:match("^dapp:(.+)$")
    local store = appdock.settings.store
    return id and store and store.installed and store.installed[id]
end

function Hub.isGame(appdock, app_id)
    local r = record(appdock, app_id)
    if not r then return false end
    if r.is_game then return true end
    -- Games installed before the flag existed have their own .adds/<name>/bin folder.
    local name = tostring(r.source_path or ""):match("([^/]+)%.lua$")
    local adds = os.getenv("APPDOCK_ADDS_DIR") or "/mnt/onboard/.adds"
    return name ~= nil and lfs.attributes(adds .. "/" .. name .. "/bin", "mode") == "directory"
end

-- "dapp:geodash" -> "geodash"
local function gameId(app) return (app.id:gsub("^dapp:", "")):lower() end

local CHAT_POLL = 12
local function quickReplies() return { "GG!", tr("Wer zockt mit?", "Who wants to play?"), tr("Neuer Rekord!", "New record!") } end

local View = InputContainer:extend{ page = 1, tab = "games", channel = "all" }

function View:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers, self.zones = {}, {}
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
        Hold = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
    if Device:hasKeys() then self.key_events = { Close = { { Device.input.group.Back } } } end
    local ok, Tabs = pcall(require, "appdock_tabbar")
    if ok and Tabs.enabled(self.appdock) then
        -- A child widget, so it gets taps before the hub does.
        self.tab_bar = Tabs.widget(self.appdock, "games", self.dimen.w, self)
        self[1] = self.tab_bar
    end
    self:collect()
end

function View:collect()
    local ad, games = self.appdock, {}
    for id, app in pairs(ad:getAppCatalog()) do
        if Hub.isGame(ad, id) and ad:isSimpleModeAppAllowed(app) then games[#games + 1] = app end
    end
    local times = ad.settings.game_times or {}
    local fav = Stats.data().favorites
    table.sort(games, function(a, b)
        local f, g = fav[gameId(a)] == true, fav[gameId(b)] == true
        if f ~= g then return f end
        local x, y = times[a.id] or 0, times[b.id] or 0
        if x ~= y then return x > y end
        return tostring(a.title):lower() < tostring(b.title):lower()
    end)
    table.insert(games, 1, { id = "builtin:inkdash", title = "Ink Dash (2P)", builtin = true })
    self.games = games
end

-- Cover = the Store's picture of the game (<name>.png/.jpg next to it), cached on disk.
function View:cover(app, w, h)
    local key = app.id .. w .. "x" .. h
    if self.covers[key] ~= nil then return self.covers[key] end
    self.covers[key] = false
    pcall(function()
        local Store = require("appdock_appstore")
        local path = record(self.appdock, app.id).source_path
        local base = path:gsub("%.lua$", "")
        local file
        for _, ext in ipairs({ ".png", ".jpg" }) do
            local cached = Store:_cacheDirectory() .. "/" .. ((base .. ext):gsub("[^%w%._%-]", "_"))
            if lfs.attributes(cached, "mode") == "file" then file = cached; break end
        end
        local online = require("ui/network/manager"):isOnline()
        if not file and online then file = Store:_findDetailImage({ path = path }) end
        if not file then return end
        local Render = require("ui/renderimage")
        local src = Render:renderImageFile(file, false)
        local k = math.max(w / src:getWidth(), h / src:getHeight())
        local sw, sh = math.ceil(src:getWidth() * k), math.ceil(src:getHeight() * k)
        self.covers[key] = Render:scaleBlitBuffer(src, sw, sh, true)
    end)
    return self.covers[key]
end

---------------------------------------------------------------------------
-- Arcade look: dark panels, neon edges, cut corners. On grey panels every
-- neon colour turns into white on black.
---------------------------------------------------------------------------
local NEON = {
    bg = { 14, 11, 34 }, panel = { 30, 24, 64 }, grid = { 40, 32, 84 },
    cyan = { 0, 229, 255 }, pink = { 255, 46, 148 }, yellow = { 255, 212, 0 }, green = { 57, 240, 140 },
    violet = { 150, 100, 255 }, text = { 244, 242, 255 }, dim = { 170, 165, 215 }, ink = { 14, 11, 34 },
}
local MONO = { bg = 0, panel = 0, grid = 40, cyan = 255, pink = 255, yellow = 255, green = 255,
    violet = 170, text = 255, dim = 200, ink = 0 }
local ACCENTS = { "cyan", "pink", "yellow", "green", "violet" }

local function C(name)
    if Color.isColor() then
        local v = NEON[name]
        return Color.make(v[1], v[2], v[3], true)
    end
    local v = MONO[name]
    return Color.make(v, v, v, false)
end

local function fill(bb, x, y, w, h, name) Color.paintRect(bb, x, y, w, h, C(name)) end

local function text(bb, str, x, y, size, max_w, color, bold)
    local t = TextWidget:new{ text = str, face = Font:getFace("smallinfofont", size), bold = bold,
        fgcolor = C(color or "text"), max_width = max_w, padding = 0 }
    local dim = t:getSize()
    if x then t:paintTo(bb, x, y) end
    t:free()
    return dim.h, dim.w
end

local function centered(bb, str, x, y, w, size, color, bold)
    local _, tw = text(bb, str, nil, nil, size, w, color, bold)
    text(bb, str, x + math.floor((w - math.min(tw, w)) / 2), y, size, w, color, bold)
end

-- Panel with pixel-cut corners and a neon edge.
local function panel(bb, x, y, w, h, edge, face, t)
    t = t or math.max(2, S(2))
    local cut = S(7)
    fill(bb, x + cut, y, w - 2 * cut, h, edge)
    fill(bb, x, y + cut, w, h - 2 * cut, edge)
    fill(bb, x + math.floor(cut / 2), y + math.floor(cut / 2), w - cut, h - cut, edge)
    fill(bb, x + cut, y + t, w - 2 * cut, h - 2 * t, face or "panel")
    fill(bb, x + t, y + cut, w - 2 * t, h - 2 * cut, face or "panel")
end

local INVADER = { "..X.....X..", "...X...X...", "..XXXXXXX..", ".XX.XXX.XX.", "XXXXXXXXXXX",
    "X.XXXXXXX.X", "X.X.....X.X", "...XX.XX..." }

local function invader(bb, x, y, cell, color)
    for row, line in ipairs(INVADER) do
        for col = 1, #line do
            if line:sub(col, col) == "X" then fill(bb, x + (col - 1) * cell, y + (row - 1) * cell, cell, cell, color) end
        end
    end
end

-- Segmented bar, like an energy meter.
local function segments(bb, x, y, w, h, value, color)
    local n, gap = 20, S(3)
    local sw = math.floor((w - (n - 1) * gap) / n)
    local lit = math.floor(math.max(0, math.min(1, value)) * n + .5)
    for i = 1, n do
        fill(bb, x + (i - 1) * (sw + gap), y, sw, h, i <= lit and color or "grid")
    end
end

function View:button(bb, label, x, y, w, h, action, color, solid)
    color = color or "cyan"
    panel(bb, x, y, w, h, color, solid and color or "panel")
    local th = text(bb, label, nil, nil, 16, w - S(16), color, true)
    centered(bb, label, x + S(6), y + math.floor((h - th) / 2), w - S(12), 16, solid and "ink" or color, true)
    self.zones[#self.zones + 1] = { x, y, w, h, action }
end

function View:tile(bb, app, x, y, w, h, label, accent)
    local id = gameId(app)
    local played = Stats.data().totals[id]
    local info = played and Stats.duration(played.s) or tr("NEU", "NEW")
    accent = accent or "cyan"
    local t = math.max(3, S(3))
    panel(bb, x, y, w, h, accent, "panel", t)
    local ix, iy, iw, ih = x + t, y + t, w - 2 * t, h - 2 * t
    local img = self:cover(app, iw, ih)
    if img then
        bb:blitFrom(img, ix, iy, math.floor((img:getWidth() - iw) / 2), math.floor((img:getHeight() - ih) / 2), iw, ih)
    else
        -- No cover: a pixel monster on a grid floor.
        for gx = ix + S(12), ix + iw - S(4), S(24) do fill(bb, gx, iy, 1, ih, "grid") end
        for gy = iy + S(12), iy + ih - S(4), S(24) do fill(bb, ix, gy, iw, 1, "grid") end
        local cell = math.max(2, math.floor(math.min(iw / 26, ih / 20)))
        invader(bb, x + math.floor((w - 11 * cell) / 2), y + math.floor((h - (label and S(92) or S(48)) - 8 * cell) / 2), cell, accent)
    end
    local plate = label and S(94) or S(52)
    fill(bb, ix, y + h - t - plate, iw, plate, "bg")
    fill(bb, ix, y + h - t - plate, iw, math.max(2, S(2)), accent)
    local ty = y + h - t - plate + S(8)
    if label then ty = ty + text(bb, label:upper(), x + S(14), ty, 13, w - S(28), "yellow", true) end
    ty = ty + text(bb, app.title, x + S(14), ty, label and 24 or 15, w - (label and S(170) or S(28)), "text", true)
    text(bb, info, x + S(14), ty, 12, w - S(28), accent)
    if label then
        local bw, bh = S(110), S(46)
        local bx, by = x + w - bw - S(14), y + h - bh - S(16)
        panel(bb, bx, by, bw, bh, "yellow", "yellow")
        centered(bb, "▶ PLAY", bx, by + S(12), bw, 18, "ink", true)
    end
    if Stats.data().favorites[id] then
        panel(bb, x + w - S(42), y + S(8), S(34), S(34), "yellow", "bg")
        centered(bb, "★", x + w - S(42), y + S(14), S(34), 18, "yellow", true)
    end
    self.zones[#self.zones + 1] = { x, y, w, h, function() self:play(app) end, function() self:details(app) end }
end

function View:paintTo(bb)
    local W, H, m = self.dimen.w, self.dimen.h, S(16)
    if self.tab_bar then H = H - self.tab_bar:getSize().h end
    self.zones = {}
    fill(bb, 0, 0, W, H, "bg")
    local sum = Stats.summary()

    -- Header: title with a pink echo, then the player card.
    text(bb, "GAMES HUB", m + S(3), m + S(3), 28, W - S(100), "pink", true)
    local th = text(bb, "GAMES HUB", m, m, 28, W - S(100), "cyan", true)
    self:button(bb, "✕", W - m - S(42), m - S(4), S(42), S(42), function() self:onClose() end, "pink")

    local name = require("appdock_tbs_account").status(self.appdock).display_name or ""
    local py, ph = m + th + S(12), S(70)
    panel(bb, m, py, W - 2 * m, ph, "violet")
    panel(bb, m + S(10), py + S(10), S(50), S(50), "yellow", "bg")
    centered(bb, name ~= "" and name:sub(1, 1):upper() or "P", m + S(10), py + S(21), S(50), 22, "yellow", true)
    local nx, nw = m + S(72), W - 2 * m - S(84)
    text(bb, name ~= "" and name or "PLAYER 1", nx, py + S(8), 17, nw - S(90), "text", true)
    local level = "LVL " .. sum.level
    local _, lw = text(bb, level, nil, nil, 18, S(90), "yellow", true)
    text(bb, level, nx + nw - lw, py + S(8), 18, S(90), "yellow", true)
    segments(bb, nx, py + S(34), nw, S(10), sum.progress, "green")
    text(bb, sum.xp .. " XP" .. (sum.streak > 1 and ("  ·  " .. sum.streak .. tr(" TAGE SERIE", " DAY STREAK")) or ""),
        nx, py + S(49), 11, nw, "dim", true)

    -- Sections.
    local tabs = { { "games", tr("SPIELE", "GAMES") }, { "stats", "STATS" }, { "rank", tr("RANG", "RANK") }, { "chat", "CHAT" } }
    local ty, tab_h = py + ph + S(10), S(40)
    local gap = S(6)
    local tab_w = math.floor((W - 2 * m - (#tabs - 1) * gap) / #tabs)
    for i, t in ipairs(tabs) do
        local x, on = m + (i - 1) * (tab_w + gap), self.tab == t[1]
        panel(bb, x, ty, tab_w, tab_h, on and "cyan" or "grid", on and "cyan" or "panel")
        centered(bb, t[2], x, ty + S(10), tab_w, 14, on and "ink" or "dim", true)
        self.zones[#self.zones + 1] = { x, ty, tab_w, tab_h, function() self:switch(t[1]) end }
    end

    local y, bottom = ty + tab_h + S(12), H - S(10)
    if self.tab == "stats" then self:paintStats(bb, m, y, W - 2 * m, bottom, sum)
    elseif self.tab == "games" then self:paintGames(bb, m, y, W - 2 * m, bottom)
    elseif Stats.data().share ~= true then self:paintConsent(bb, m, y, W - 2 * m)
    elseif self.tab == "rank" then self:paintRank(bb, m, y, W - 2 * m, bottom)
    else self:paintChat(bb, m, y, W - 2 * m, bottom) end

    if self.tab_bar then self.tab_bar:paintTo(bb, 0, H) end
end

function View:pager(bb, m, y, w, h)
    if self.pages <= 1 then return end
    self:button(bb, "◀", m, y, S(80), h, function() self:turn(-1) end)
    centered(bb, self.page .. " / " .. self.pages, m, y + S(12), w, 16, "text", true)
    self:button(bb, "▶", m + w - S(80), y, S(80), h, function() self:turn(1) end)
end

function View:paintGames(bb, m, y, w, bottom)
    local W, H, gap = self.dimen.w, self.dimen.h, S(12)
    if #self.games == 0 then
        local cell = S(8)
        invader(bb, m + math.floor((w - 11 * cell) / 2), y + S(20), cell, "green")
        centered(bb, "INSERT COIN", m, y + S(104), w, 26, "yellow", true)
        centered(bb, tr("Noch keine Spiele installiert.", "No games installed yet."), m, y + S(146), w, 16, "text", true)
        centered(bb, tr("Hol dir welche im AppStore.", "Grab some in the AppStore."), m, y + S(174), w, 14, "dim")
        return
    end
    local last
    for _, app in ipairs(self.games) do
        if app.id == self.appdock.settings.last_game then last = app end
    end
    local hero_h = math.floor(H * .27)
    self:tile(bb, last or self.games[1], m, y, w, hero_h, last and tr("Weiterspielen", "Continue playing") or tr("Jetzt starten", "Start now"), "pink")
    y = y + hero_h + gap
    local cols = W > H and 4 or 2
    local cw = math.floor((w - (cols - 1) * gap) / cols)
    local nav_h = S(40)
    local room = bottom - y - nav_h - gap
    local rows = math.max(1, math.floor((room + gap) / (math.floor(cw * .72) + gap)))
    local ch = math.min(math.floor(cw * .72), math.floor((room - (rows - 1) * gap) / rows))
    local per = cols * rows
    self.pages = math.max(1, math.ceil(#self.games / per))
    self.page = math.max(1, math.min(self.page, self.pages))
    for i = 1, per do
        local index = (self.page - 1) * per + i
        local app = self.games[index]
        if not app then break end
        self:tile(bb, app, m + ((i - 1) % cols) * (cw + gap), y + math.floor((i - 1) / cols) * (ch + gap), cw, ch,
            nil, ACCENTS[(index - 1) % #ACCENTS + 1])
    end
    self:pager(bb, m, bottom - nav_h, w, nav_h)
end

function View:title(id)
    if id == "all" then return tr("Alle Spiele", "All games") end
    for _, app in ipairs(self.games) do
        if gameId(app) == id then return app.title end
    end
    return id
end

-- Statistics: page 1 numbers and week chart, page 2 achievements.
function View:paintStats(bb, m, y, w, bottom, sum)
    self.pages = 2
    self.page = math.max(1, math.min(self.page, 2))
    local nav_h = S(40)
    local limit = bottom - nav_h - S(8)
    if self.page == 1 then
        y = y + text(bb, sum.next_xp .. tr(" XP bis Level ", " XP to level ") .. (sum.level + 1), m, y, 14, w, "dim", true) + S(8)
        local boxes = {
            { Stats.duration(sum.seconds), tr("SPIELZEIT", "PLAY TIME"), "cyan" }, { tostring(sum.sessions), tr("RUNDEN", "ROUNDS"), "pink" },
            { sum.streak .. (sum.streak == 1 and tr(" Tag", " day") or tr(" Tage", " days")), tr("SERIE", "STREAK"), "yellow" },
            { Stats.duration(sum.longest), tr("LÄNGSTE RUNDE", "LONGEST ROUND"), "green" },
        }
        local bw, bh = math.floor((w - S(10)) / 2), S(66)
        for i, box in ipairs(boxes) do
            local x, by = m + ((i - 1) % 2) * (bw + S(10)), y + math.floor((i - 1) / 2) * (bh + S(10))
            panel(bb, x, by, bw, bh, box[3])
            text(bb, box[1], x + S(12), by + S(10), 21, bw - S(18), box[3], true)
            text(bb, box[2], x + S(12), by + S(44), 11, bw - S(18), "dim", true)
        end
        y = y + 2 * bh + S(24)
        y = y + text(bb, tr("LETZTE 7 TAGE (MIN.)", "LAST 7 DAYS (MIN)"), m, y, 15, w, "text", true) + S(8)
        local week, max = Stats.week(), 60
        for _, d in ipairs(week) do max = math.max(max, d.seconds) end
        local chart_h = math.max(S(30), math.min(S(150), limit - y - S(48)))
        local days = Stats.lang == "de" and { "So", "Mo", "Di", "Mi", "Do", "Fr", "Sa" }
            or { "Su", "Mo", "Tu", "We", "Th", "Fr", "Sa" }
        local col = math.floor(w / 7)
        for i, d in ipairs(week) do
            local x = m + (i - 1) * col
            local h = math.floor(chart_h * d.seconds / max)
            fill(bb, x + S(6), y + S(18) + chart_h - h, col - S(12), h, i == #week and "pink" or "cyan")
            fill(bb, x + S(4), y + S(18) + chart_h, col - S(8), S(2), "grid")
            if d.seconds > 0 then text(bb, tostring(math.floor(d.seconds / 60)), x + S(8), y + chart_h - h, 11, col, "text", true) end
            text(bb, days[d.weekday + 1], x + S(8), y + chart_h + S(24), 12, col, "dim")
        end
    else
        local list = Stats.achievements()
        local done = 0
        for _, a in ipairs(list) do if a.done then done = done + 1 end end
        y = y + text(bb, tr("ERFOLGE  ", "ACHIEVEMENTS  ") .. done .. " / " .. #list, m, y, 19, w, "yellow", true) + S(10)
        local bw = math.floor((w - S(10)) / 2)
        local bh = math.min(S(78), math.floor((limit - y) / math.max(1, math.ceil(#list / 2))) - S(8))
        for i, a in ipairs(list) do
            local x, by = m + ((i - 1) % 2) * (bw + S(10)), y + math.floor((i - 1) / 2) * (bh + S(8))
            panel(bb, x, by, bw, bh, a.done and "yellow" or "grid", "panel")
            text(bb, (a.done and "★ " or "") .. a.title, x + S(10), by + S(7), 14, bw - S(16), a.done and "yellow" or "text", true)
            if bh >= S(46) then text(bb, a.hint, x + S(10), by + S(29), 11, bw - S(16), "dim") end
            if bh >= S(66) then
                fill(bb, x + S(10), by + bh - S(13), bw - S(20), S(5), "grid")
                fill(bb, x + S(10), by + bh - S(13), math.floor((bw - S(20)) * math.min(1, a.value / math.max(1, a.goal))), S(5),
                    a.done and "yellow" or "cyan")
            end
        end
    end
    self:pager(bb, m, bottom - nav_h, w, nav_h)
end

function View:paragraph(bb, str, x, y, w, size, bold, color)
    local box = TextBoxWidget:new{ text = str, face = Font:getFace("smallinfofont", size), width = w, bold = bold,
        fgcolor = C(color or "text"), bgcolor = C("bg") }
    local h = box:getSize().h
    box:paintTo(bb, x, y)
    box:free()
    return h
end

function View:paintConsent(bb, m, y, w)
    y = y + text(bb, tr("ONLINE MITSPIELEN?", "PLAY ONLINE?"), m, y + S(10), 22, w, "yellow", true) + S(30)
    y = y + self:paragraph(bb, tr("Für Rangliste und Chat sehen andere AppDock-Spieler deinen TBS-Namen, deine Spielzeit, "
        .. "welches Spiel du gerade spielst und deine Chat-Nachrichten. Deine Statistik funktioniert auch ohne das.",
        "For the ranking and chat, other AppDock players see your TBS name, your play time, "
        .. "which game you are playing and your chat messages. Your statistics also work without this."), m, y, w, 16) + S(24)
    self:button(bb, tr("▶ JA, MITMACHEN", "▶ YES, JOIN"), m, y, w, S(52), function()
        Stats.data().share = true
        Stats.save()
        self:switch(self.tab)
    end, "green", true)
end

function View:paintRank(bb, m, y, w, bottom)
    y = y + text(bb, tr("DIESE WOCHE", "THIS WEEK"), m, y + S(6), 19, w - S(130), "yellow", true) + S(18)
    self:button(bb, tr("Neu laden", "Reload"), m + w - S(120), y - S(40), S(120), S(36), function() self:refresh() end)
    local board = self.board
    bottom = bottom - S(44) -- tr("Offline gehen", "Go offline") sits below the list
    if not board then
        self:paragraph(bb, self.status or tr("Lade Rangliste …", "Loading ranking …"), m, y + S(20), w, 16)
    else
        local online = {}
        for _, o in ipairs(board.online or {}) do
            online[#online + 1] = o.name .. (o.game ~= "" and (" (" .. self:title(o.game) .. ")") or "")
        end
        y = y + self:paragraph(bb, "● Online: " .. (#online > 0 and table.concat(online, ", ") or tr("gerade niemand sonst", "nobody else right now")), m, y, w, 13, false, "green") + S(10)
        local row_h = S(48)
        local mine_listed = false
        local reserve = board.mine and (row_h + S(8)) or 0
        for _, r in ipairs(board.top or {}) do
            if y + row_h > bottom - reserve then break end
            self:rankRow(bb, r, m, y, w, row_h)
            mine_listed = mine_listed or r.me
            y = y + row_h
        end
        if #(board.top or {}) == 0 then text(bb, tr("Noch keine Einträge. Spiel die erste Runde!", "No entries yet. Play the first round!"), m, y + S(10), 15, w) end
        if board.mine and not mine_listed then self:rankRow(bb, board.mine, m, bottom - row_h, w, row_h) end
    end
    self:button(bb, tr("Offline gehen", "Go offline"), m + w - S(150), bottom + S(6), S(150), S(36), function() self:leaveOnline() end, "pink")
end

function View:rankRow(bb, r, x, y, w, h)
    local medal = ({ "yellow", "cyan", "pink" })[tonumber(r.rank) or 0]
    panel(bb, x, y, w, h - S(5), r.me and "green" or (medal or "grid"))
    text(bb, "#" .. r.rank, x + S(10), y + S(11), 17, S(50), medal or "text", true)
    text(bb, r.name, x + S(60), y + S(5), 16, w - S(204), "text", true)
    text(bb, self:title(r.game or ""), x + S(60), y + S(25), 11, w - S(204), "dim")
    text(bb, Stats.duration(r.seconds), x + w - S(136), y + S(12), 14, S(130), r.me and "green" or "text", true)
end

local function visibleMessages(list)
    local out, blocked = {}, Stats.data().blocked
    for _, msg in ipairs(list or {}) do
        if not blocked[msg.author] then out[#out + 1] = msg end
    end
    return out
end

function View:paintChat(bb, m, y, w, bottom)
    self:button(bb, tr("Kanal: ", "Channel: ") .. self:title(self.channel) .. "  ›", m, y, w, S(40), function() self:nextChannel() end, "violet")
    y = y + S(48)
    local input_y = bottom - S(44)
    local quick_y = input_y - S(44)
    local qw = math.floor((w - (#quickReplies() - 1) * S(8)) / #quickReplies())
    for i, q in ipairs(quickReplies()) do
        self:button(bb, q, m + (i - 1) * (qw + S(8)), quick_y, qw, S(36), function() self:send(q) end, ACCENTS[i])
    end
    self:button(bb, tr("Nachricht schreiben …", "Write a message …"), m, input_y, w, S(40), function() self:compose() end, "cyan", true)

    local messages = visibleMessages(self.messages)
    local area_bottom = quick_y - S(8)
    if self.status then
        area_bottom = area_bottom - S(24)
        text(bb, self.status, m, area_bottom, 12, w, "pink", true)
    end
    if #messages == 0 then
        if not self.status then text(bb, self.messages and tr("Noch still hier. Schreib die erste Nachricht!", "Quiet in here. Write the first message!") or tr("Lade Chat …", "Loading chat …"), m, y + S(10), 15, w, "dim") end
        return
    end
    -- Newest at the bottom: measure from the end until the area is full.
    local shown, used = {}, 0
    for i = #messages, 1, -1 do
        local msg = messages[i]
        local box = TextBoxWidget:new{ text = msg.text, face = Font:getFace("smallinfofont", 15), width = w - S(24),
            fgcolor = C("text"), bgcolor = C("panel") }
        local h = box:getSize().h + S(36)
        if used + h > area_bottom - y then box:free(); break end
        used = used + h
        table.insert(shown, 1, { msg = msg, box = box, h = h })
    end
    local cy = area_bottom - used
    for _, item in ipairs(shown) do
        local msg = item.msg
        local edge = msg.me and "cyan" or "pink"
        fill(bb, m, cy, w, item.h - S(6), "panel")
        fill(bb, m, cy, S(4), item.h - S(6), edge)
        text(bb, (msg.me and tr("Du", "You") or msg.name) .. "  ·  " .. os.date("%H:%M", msg.at), m + S(12), cy + S(5), 12, w - S(20), edge, true)
        item.box:paintTo(bb, m + S(12), cy + S(24))
        item.box:free()
        if not msg.me then
            self.zones[#self.zones + 1] = { m, cy, w, item.h, function() end, function() self:block(msg) end }
        end
        cy = cy + item.h
    end
end

function View:redraw()
    if not self.closed then UIManager:setDirty(self, "ui") end
end

function View:switch(tab)
    self.tab, self.page, self.status = tab, 1, nil
    self:stopPolling()
    self:refresh()
    self:redraw()
end

-- Loads what the current online tab shows. The chat keeps polling while open.
function View:refresh()
    if self.closed or Stats.data().share ~= true then return end
    local Net = require("appdock_gamesnet")
    if self.tab == "rank" then
        self.board, self.status = nil, nil
        self:redraw()
        Net.report(self.appdock, nil, function()
            Net.call(self.appdock, "leaderboard", nil, function(result, err)
                if self.closed or self.tab ~= "rank" then return end
                self.board, self.status = result, err
                self:redraw()
            end)
        end)
    elseif self.tab == "chat" then
        self:loadChat("messages")
    end
end

local function signature(list)
    local last = list and list[#list]
    return list and (#list .. ":" .. tostring(last and last.id)) or ""
end

function View:loadChat(action, message)
    local channel = self.channel
    require("appdock_gamesnet").call(self.appdock, action, { channel = channel, text = message }, function(result, err)
        if self.closed or self.tab ~= "chat" or self.channel ~= channel then return end
        -- Only repaint on changes: E-Ink should not flicker on every poll.
        local changed = err ~= self.status
        self.status = err
        if result then
            changed = changed or signature(result.messages) ~= signature(self.messages)
            self.messages = result.messages
        end
        if changed then self:redraw() end
        self:schedulePoll()
    end)
end

function View:schedulePoll()
    self:stopPolling()
    self.poll = function() self.poll = nil; self:loadChat("messages") end
    UIManager:scheduleIn(CHAT_POLL, self.poll)
end

function View:stopPolling()
    if self.poll then UIManager:unschedule(self.poll); self.poll = nil end
end

function View:nextChannel()
    local list = { "all" }
    for _, app in ipairs(self.games) do list[#list + 1] = gameId(app) end
    local at = 1
    for i, id in ipairs(list) do if id == self.channel then at = i end end
    self.channel, self.messages, self.status = list[at % #list + 1], nil, nil
    self:stopPolling()
    self:redraw()
    self:loadChat("messages")
end

function View:send(message)
    self:stopPolling()
    self:loadChat("send", message)
end

function View:compose()
    local InputDialog = require("appdock_dialogs").InputDialog
    local dialog
    dialog = InputDialog:new{
        title = "Chat · " .. self:title(self.channel),
        input_hint = tr("Deine Nachricht", "Your message"), input = "",
        buttons = { {
            { text = tr("Abbrechen", "Cancel"), callback = function() UIManager:close(dialog) end },
            { text = tr("Senden", "Send"), is_enter_default = true, callback = function()
                local value = (dialog:getInputText() or ""):match("^%s*(.-)%s*$")
                UIManager:close(dialog)
                if value ~= "" then self:send(value) end
            end },
        } },
    }
    pcall(function() require("appdock_keyboard").attach(dialog) end)
    UIManager:show(dialog)
    if dialog.onShowKeyboard then dialog:onShowKeyboard() end
end

function View:confirm(message, ok_text, action)
    UIManager:show(require("appdock_dialogs").ConfirmBox:new{ text = message, ok_text = ok_text, ok_callback = action })
end

function View:block(msg)
    self:confirm(tr("Nachrichten von ", "Hide messages from ") .. msg.name .. tr(" auf diesem Reader ausblenden?", " on this reader?"), tr("Ausblenden", "Hide"), function()
        Stats.data().blocked[msg.author] = true
        Stats.save()
        self:redraw()
    end)
end

function View:leaveOnline()
    self:confirm(tr("Offline gehen und deine Ranglisten-Zeiten und Chat-Nachrichten vom Server löschen?",
        "Go offline and delete your ranking times and chat messages from the server?"), tr("Löschen", "Delete"), function()
        require("appdock_gamesnet").call(self.appdock, "forget", nil, function(result, err)
            if result then
                Stats.data().share = false
                Stats.save()
                self.board, self.messages = nil, nil
            end
            self.status = err
            self:redraw()
        end)
    end)
end

-- Long press on a game: its numbers, favorite and its chat channel.
function View:details(app)
    if app.builtin then return self:play(app) end
    local id = gameId(app)
    local t = Stats.data().totals[id]
    local ButtonDialog = require("appdock_dialogs").ButtonDialog
    local dialog
    dialog = ButtonDialog:new{
        title = app.title,
        text = t and (tr("Spielzeit: ", "Play time: ") .. Stats.duration(t.s) .. tr("\nRunden: ", "\nRounds: ") .. t.n .. tr("\nLängste Runde: ", "\nLongest round: ") .. Stats.duration(t.longest)
            .. (t.last and (tr("\nZuletzt: ", "\nLast played: ") .. os.date(tr("%d.%m.%Y %H:%M", "%Y-%m-%d %H:%M"), t.last)) or "")) or tr("Noch nicht gespielt.", "Not played yet."),
        buttons = {
            { { text = tr("Spielen", "Play"), callback = function() UIManager:close(dialog); self:play(app) end } },
            { { text = Stats.data().favorites[id] and tr("Favorit entfernen", "Remove favorite") or tr("★ Als Favorit", "★ Add to favorites"), callback = function()
                UIManager:close(dialog)
                Stats.data().favorites[id] = not Stats.data().favorites[id] or nil
                Stats.save()
                self:collect()
                self:redraw()
            end } },
            { { text = tr("Zum Spiel-Chat", "Open game chat"), callback = function()
                UIManager:close(dialog)
                self.channel, self.messages = id, nil
                self:switch("chat")
            end } },
            { { text = tr("Schließen", "Close"), callback = function() UIManager:close(dialog) end } },
        },
    }
    UIManager:show(dialog)
end

function View:turn(d)
    local page = math.max(1, math.min(self.pages or 1, self.page + d))
    if page ~= self.page then self.page = page; UIManager:setDirty(self, "ui") end
end

function View:play(app)
    if app.builtin then require("appdock_inkdash").open(self.appdock); return end
    UIManager:close(self)
    UIManager:nextTick(function() self.appdock:launchApp(app, self.home) end)
end

function View:hit(ges, index)
    local p = ges.pos
    for _, z in ipairs(self.zones) do
        if p.x >= z[1] and p.x < z[1] + z[3] and p.y >= z[2] and p.y < z[2] + z[4] then
            if z[index] then z[index]() end
            break
        end
    end
    return true
end

function View:onTap(_, ges) return self:hit(ges, 5) end
function View:onHold(_, ges) return self:hit(ges, 6) end

function View:onSwipe(_, ges)
    if ges.direction == "west" then self:turn(1)
    elseif ges.direction == "east" then self:turn(-1) end
    return true
end

function View:onClose()
    UIManager:close(self)
    return true
end

function View:onShow() UIManager:setDirty(self, "full") return true end

function View:onCloseWidget()
    self.closed = true
    self:stopPolling()
    for _, img in pairs(self.covers) do if img then img:free() end end
    self.covers = {}
    UIManager:setDirty(nil, "ui")
end

function Hub.open(appdock, home)
    Stats.lang = appdock.settings.language
    require("appdock_tbs_account").require(appdock, "Games Hub", function(ready)
        if ready then UIManager:show(View:new{ appdock = appdock, home = home }) end
    end)
end

return Hub
