--[[--
Homescreen page slide (default layout).

Swiping to the next / previous app page moves the apps and widgets sideways while the
background, the hero card, the clock and the top line, and the dock stay where they are.

How it stays smooth
  * The home screen build tags the children that belong to the page ("moving": search bars,
    info cards, widgets, app grid). Everything else is the static layer.
  * Per page the moving layer is cut out as an RGBA picture: the page is painted twice (all /
    static only); pixels that are equal are transparent. Frames are then one opaque blit of the
    static layer plus two alpha blits of the moving layers, all in the C blitter.
  * The layers of the current page and of both neighbours are prepared in the background, in
    small steps, once the home screen is idle and on top. A swipe never builds anything: when a
    layer is not ready yet the page just switches like before.

Only for RGB32 screens that are not inverted (color panels); everything else keeps the instant
switch.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local ffi = require("ffi")
local bit = require("bit")
local logger = require("logger")

local ok_dither, Dither = pcall(require, "appdock_dither")
local ok_anim, Anim = pcall(require, "appdock_anim")
local Screen = Device.screen

local PageSlide = {}

local MASK_ROWS = 96        -- rows per background step
local DITHER_ROWS = 160     -- rows per background dither step
local STEP_PAUSE = .015     -- pause between two background steps
local BUDGET = .30          -- seconds a finishing slide should take at most (fewer, bigger frames when the panel is slow)
local FRAMES = 4
local DITHER = true
local INTERVAL = .01

local band, bor = bit.band, bit.bor
local RGB = 0x00FFFFFF
local OPAQUE = 0xFF000000

local function newBuffer(w, h)
    local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
    bb:paintRect(0, 0, w, h, Blitbuffer.COLOR_WHITE)
    return bb
end

local function state(home)
    local st = home._slide
    if not st then
        st = { moving = {}, queue = {}, gen = 0 }
        home._slide = st
    end
    return st
end

local function screenOk()
    local bb = Screen.bb
    return bb and bb:getType() == Blitbuffer.TYPE_BBRGB32 and bb:getInverse() == 0
end

local function animationsOn(home)
    local s = home.appdock and home.appdock.settings
    return type(s) == "table" and s.animations ~= false and s.power_saving ~= true
end

local function factor()
    local ok, LogoSet = pcall(require, "appdock_logoset")
    return (ok and LogoSet and LogoSet.animFactor()) or 1
end

-- Paints the dashboard into a fresh buffer. With `from`/`to` the children in that range are left out.
local function paintDash(dash, w, h, from, to)
    local buf = newBuffer(w, h)
    local hidden = {}
    if from then
        for _ = from, to do hidden[#hidden + 1] = table.remove(dash, from) end
    end
    local ok, err = pcall(dash.paintTo, dash, buf, 0, 0)
    for j = 1, #hidden do table.insert(dash, from + j - 1, hidden[j]) end
    if not ok then buf:free(); error(err, 0) end
    return buf
end

-- Frames show dithered copies of the layers, made once while they are prepared (never per frame),
-- so the pattern travels with the content. Dither.sharp keeps text and icons crisp. The mask below
-- compares the original pages, only the copied pixels are dithered.
local function ditherRows(src, dst, y, rows, w)
    if rows <= 0 then return end
    if not (DITHER and ok_dither and pcall(Dither.sharp, src, dst, y, rows)) then
        dst:blitFrom(src, 0, y, 0, y, w, rows)
    end
end

local function freeStatic(entry)
    if not entry then return end
    if entry.bb then entry.bb:free() end
    if entry.dbb then entry.dbb:free() end
    entry.bb, entry.dbb = nil, nil
end

-- Schnelltest ganzer Zeilen in C (memcmp): nur Zeilen, die sich zwischen "ganze Seite" und
-- "statische Ebene" unterscheiden, werden ueberhaupt gedithert und Pixel fuer Pixel verglichen.
-- Frueher lief das fuer den ganzen Bildschirm in Lua -> sehr lange Vorbereitung.
local has_memcmp = pcall(function()
    pcall(ffi.cdef, "int memcmp(const void*, const void*, size_t);")
    return ffi.C.memcmp
end)

local function rowsEqual(a, b, row, w)
    if has_memcmp then
        local ok, res = pcall(function()
            return ffi.C.memcmp(ffi.cast("uint8_t*", a.data) + row * a.stride,
                ffi.cast("uint8_t*", b.data) + row * b.stride, w * 4)
        end)
        if ok then return res == 0 end
    end
    return false
end

-- Die statische Ebene wird nur in den Zeilen gedithert, in denen Frames sie je zeigen.
local function ensureStatic(entry, a, b, w)
    if not entry or not entry.bb or b < a then return end
    entry.dbb = entry.dbb or newBuffer(w, entry.bb:getHeight())
    if not entry.dlo then
        ditherRows(entry.bb, entry.dbb, a, b - a + 1, w)
        entry.dlo, entry.dhi = a, b
        return
    end
    if a < entry.dlo then ditherRows(entry.bb, entry.dbb, a, entry.dlo - a, w); entry.dlo = a end
    if b > entry.dhi then ditherRows(entry.bb, entry.dbb, entry.dhi + 1, b - entry.dhi, w); entry.dhi = b end
end

-- Moving layer = pixels where the full page differs from the static layer, only in the rows
-- that differ at all. `sentry` = Eintrag der statischen Ebene der aktuellen Seite (sonst nil).
local function enqueueMask(st, page, full, static, w, h, free_static, sentry)
    local out = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)   -- zero filled: alpha 0
    local y, y0, y1
    local from, to
    local dfull
    local function cleanup()
        if dfull then dfull:free(); dfull = nil end
        full:free()
        if free_static then static:free() end
    end
    local function step()
        if not from then
            -- Phase 1: Band der verschiedenen Zeilen finden (C-Tempo).
            local first, last
            for row = 0, h - 1 do
                if not rowsEqual(full, static, row, w) then first = first or row; last = row end
            end
            if not first then out:free(); cleanup(); return end
            from, to = math.max(0, first - 6), math.min(h - 1, last + 6)
            y = from
            table.insert(st.queue, 1, step)
            return
        end
        local last = math.min(to, y + MASK_ROWS - 1)
        dfull = dfull or newBuffer(w, h)
        ditherRows(full, dfull, y, last - y + 1, w)
        if not free_static then ensureStatic(sentry, y, last, w) end
        local dbase = ffi.cast("uint8_t*", dfull.data)
        local fbase, sbase, obase = ffi.cast("uint8_t*", full.data), ffi.cast("uint8_t*", static.data), ffi.cast("uint8_t*", out.data)
        for row = y, last do
            local fr = ffi.cast("int32_t*", fbase + row * full.stride)
            local sr = ffi.cast("int32_t*", sbase + row * static.stride)
            local orow = ffi.cast("int32_t*", obase + row * out.stride)
            local dr = ffi.cast("int32_t*", dbase + row * dfull.stride)
            local seen = false
            for x = 0, w - 1 do
                local a = band(fr[x], RGB)
                if a ~= band(sr[x], RGB) then orow[x] = bor(band(dr[x], RGB), OPAQUE); seen = true end
            end
            if seen then y0 = y0 or row; y1 = row end
        end
        y = last + 1
        if y <= to then
            table.insert(st.queue, 1, step)
        else
            cleanup()
            if y0 then
                if st.moving[page] and st.moving[page].bb then st.moving[page].bb:free() end
                st.moving[page] = { bb = out, band = { y0, y1 }, time = os.time() }
            else
                out:free()
            end
        end
    end
    table.insert(st.queue, 1, step)
end

local function fresh(entry) return entry and entry.bb ~= nil end
local function current(entry) return fresh(entry) and not entry.stale end

local function captureCurrent(home)
    local st = state(home)
    local dash, range = home[1], home._slide_range
    if not (dash and range) then return end
    local w, h = Screen:getWidth(), Screen:getHeight()
    local page = home.page
    local static = paintDash(dash, w, h, range[1], range[2])
    freeStatic(st.static)
    local entry = { page = page, bb = static, time = os.time(), ready = false }
    st.static = entry
    -- Die statische Ebene wird nicht mehr komplett gedithert (nur die benoetigten Zeilen, siehe
    -- ensureStatic); sie ist sofort bereit.
    entry.ready = true
    if current(st.moving[page]) then return end
    table.insert(st.queue, 1, function()
        if home.page ~= page or home[1] ~= dash or st.static ~= entry then return end
        enqueueMask(st, page, paintDash(dash, w, h), static, w, h, false, entry)
    end)
end

local function captureNeighbor(home, page)
    local st = state(home)
    local saved = {
        page = home.page, root = home[1], grid = home._app_grid, count = home._app_page_count,
        normal = home.normal_layout, simple = home.simple_layout, range = home._slide_range,
        shelf = home.shelf_view,
    }
    home._slide_building = true
    home.page = page
    local ok = pcall(home.build, home)
    local dash, range, built_page = home[1], home._slide_range, home.page
    home.page, home[1], home._app_grid, home._app_page_count = saved.page, saved.root, saved.grid, saved.count
    home.normal_layout, home.simple_layout, home._slide_range, home.shelf_view = saved.normal, saved.simple, saved.range, saved.shelf
    home._slide_building = false
    if not (ok and dash and range and built_page == page) then return end
    local w, h = Screen:getWidth(), Screen:getHeight()
    local full = paintDash(dash, w, h)
    -- The static paint of the neighbour is a separate step (smaller pause for touches).
    table.insert(st.queue, 1, function()
        local static = paintDash(dash, w, h, range[1], range[2])
        enqueueMask(st, page, full, static, w, h, true)
    end)
end

local pump

local function waitFor(home, gen)
    UIManager:scheduleIn(1, function() pump(home, gen, 0) end)
end

function pump(home, gen)
    local st = home._slide
    if not st or st.gen ~= gen then return end
    -- Busy with a swipe: try again shortly. Giving up here left the other neighbour
    -- page unprepared for good, so the next swipe in that direction was instant.
    if home._sliding or home._drag then
        UIManager:scheduleIn(.3, function() pump(home, gen) end)
        return
    end
    local top = UIManager.getTopmostVisibleWidget and UIManager:getTopmostVisibleWidget()
    if top and top ~= home then
        -- A book, an app or a dialog is on top: keep polling (cheap), never give up.
        st.away = true
        return waitFor(home, gen)
    end
    if st.away then
        -- Back on the home screen after a while: what is in the cache may be outdated
        -- (reading progress, widgets), so prepare everything again.
        st.away = false
        return PageSlide.schedule(home)
    end
    local step = table.remove(st.queue, 1)
    if not step then return end
    local ok, err = pcall(step)
    if not ok then
        logger.warn("AppDock page slide: prepare step failed", err)
        st.queue = {}
        return
    end
    UIManager:scheduleIn(STEP_PAUSE, function() pump(home, gen) end)
end

--- Called at the end of every normal home screen build.
function PageSlide.schedule(home)
    if not (screenOk() and animationsOn(home)) or not home._slide_range then return end
    local st = state(home)
    st.gen = st.gen + 1
    st.queue = {}
    local keep = home._slide_keep
    home._slide_keep = nil
    if not keep then
        for _, entry in pairs(st.moving) do entry.stale = true end
    end
    local page, count = home.page, home:_pageCount()
    local queue = st.queue
    queue[#queue + 1] = function() captureCurrent(home) end
    for _, n in ipairs({ page + 1, page - 1 }) do
        if n >= 1 and n <= count and not current(st.moving[n]) then
            queue[#queue + 1] = function() captureNeighbor(home, n) end
        end
    end
    local gen = st.gen
    -- Right after a swipe (layers kept) the next swipe may come soon: start earlier.
    UIManager:scheduleIn(keep and .25 or .5, function() pump(home, gen) end)
end

local function blitLayer(bb, layer, x, y, hh, w, opaque)
    local sx, dx = math.max(0, -x), math.max(0, x)
    local cw = w - math.abs(x)
    if cw > 0 and hh > 0 then
        if opaque then bb:blitFrom(layer, dx, y, sx, y, cw, hh)
        else bb:alphablitFrom(layer, dx, y, sx, y, cw, hh) end
    end
end

local ok_time, time = pcall(require, "ui/time")
local function nowSeconds()
    if ok_time and time.to_s and time.now then return time.to_s(time.now()) end
    return os.clock()
end

--- Everything needed to draw frames towards `page`, or nil when a layer is not ready.
local function prepare(home, page)
    local st = home._slide
    if not st or not screenOk() or not animationsOn(home) or home._sliding or home._drag or home.edit_mode then return nil end
    if not home._slide_range or math.abs(page - home.page) ~= 1 then return nil end
    if Anim and (Anim._busy or not Anim.enabled(home.appdock)) then return nil end
    local src, dst, static = st.moving[home.page], st.moving[page], st.static
    if not (fresh(src) and fresh(dst) and static and static.bb and static.page == home.page and static.ready and fresh(static)) then return nil end
    local w, h = Screen:getWidth(), Screen:getHeight()
    if src.bb:getWidth() ~= w or dst.bb:getHeight() ~= h or static.bb:getWidth() ~= w then return nil end
    local y0 = math.max(0, math.min(src.band[1], dst.band[1]) - 6)
    local y1 = math.min(h - 1, math.max(src.band[2], dst.band[2]) + 6)
    local hh = y1 - y0 + 1
    if not pcall(ensureStatic, static, y0, y1, w) or not static.dbb then return nil end
    return {
        home = home, page = page, dir = page > home.page and 1 or -1,
        src = src.bb, dst = dst.bb, static = static.dbb, w = w, h = h, y0 = y0, hh = hh,
        region = { x = 0, y = y0, w = w, h = hh }, k = 0,
    }
end

-- One frame: k = 0 shows the current page, k = 1 the target page.
local avg_paint            -- smoothed seconds one frame takes (panel + blits)

-- Frames are composed off screen. The screen then gets every pixel exactly once with its final
-- value, so the background is never drawn over the pixels that show an app logo.
local back
local function backBuffer(w, h)
    if back and (back:getWidth() ~= w or back:getHeight() ~= h) then back:free(); back = nil end
    back = back or newBuffer(w, h)
    return back
end

local function paint(ctx, k)
    ctx.k = k
    local started = nowSeconds()
    local ok = pcall(function()
        local w, y0, hh, dir = ctx.w, ctx.y0, ctx.hh, ctx.dir
        local off = math.floor(k * w + .5)
        local bb = backBuffer(w, ctx.h)
        bb:blitFrom(ctx.static, 0, y0, 0, y0, w, hh)
        blitLayer(bb, ctx.src, -dir * off, y0, hh, w, ctx.opaque)
        blitLayer(bb, ctx.dst, dir * (w - off), y0, hh, w, ctx.opaque)
        Screen.bb:blitFrom(bb, 0, y0, 0, y0, w, hh)
        UIManager:setDirty(nil, "fast", Geom:new{ x = 0, y = y0, w = w, h = hh })
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    end)
    local cost = nowSeconds() - started
    if cost > 0 and cost < 5 then avg_paint = avg_paint and (avg_paint * .5 + cost * .5) or cost end
    return ok
end

-- Eases from `from` to `to` over `frames` frames; done() runs afterwards.
local function animate(ctx, from, to, frames, done)
    local home = ctx.home
    local interval = INTERVAL * factor()
    local ok_low, LowPower = pcall(require, "appdock_lowpower")
    if ok_low and LowPower and LowPower.active() then frames = math.max(2, math.ceil(frames * 0.6)) end
    local index = 0
    -- A slow panel gets fewer, bigger steps: the slide ends in about BUDGET seconds either way.
    if avg_paint then frames = math.max(2, math.min(frames, math.floor(BUDGET / math.max(avg_paint, .03)))) end
    home._sliding = true
    if Anim then Anim._busy = true end
    local function finish()
        home._sliding = false
        home._drag = nil
        if Anim then Anim._busy = false end
        home._drag_end = nowSeconds()
        if done then done() end
    end
    local function frame()
        index = index + 1
        local t = index / frames
        local ok = paint(ctx, from + (to - from) * (1 - (1 - t) ^ 3))
        if not ok or index >= frames then finish() else UIManager:scheduleIn(interval, frame) end
    end
    frame()
end

local function switchTo(home, page)
    home._slide_internal = true
    pcall(home._showPage, home, page)
    home._slide_internal = false
end

-- Fallback while the layers are not ready: slide two plain pictures of the app grid.
local function snapshot(home, page)
    if not (screenOk() and animationsOn(home)) or home._sliding or home._drag or home.edit_mode
        or not home._slide_range or (Anim and (Anim._busy or not Anim.enabled(home.appdock))) then return nil end
    local w, h = Screen:getWidth(), Screen:getHeight()
    local r = home:_appGridSwipeRange()
    local y0, hh = math.max(0, r.y), math.min(r.h, h - r.y)
    local keys = { "page", "_app_grid", "_app_page_count", "normal_layout", "simple_layout", "_slide_range", "shelf_view" }
    local saved, root = {}, home[1]
    for _, key in ipairs(keys) do saved[key] = home[key] end
    home._slide_building, home.page = true, page
    local ok, new = pcall(function() home:build(); return paintDash(home[1], w, h) end)
    home[1] = root
    for _, key in ipairs(keys) do home[key] = saved[key] end
    home._slide_building = false
    if not ok then return nil end
    local old = newBuffer(w, h)
    old:blitFrom(Screen.bb, 0, 0, 0, 0, w, h)
    local dold, dnew = newBuffer(w, h), newBuffer(w, h)
    ditherRows(old, dold, y0, hh, w)
    ditherRows(new, dnew, y0, hh, w)
    old:free(); new:free()
    old, new = dold, dnew
    return {
        home = home, page = page, dir = page > home.page and 1 or -1, opaque = true,
        src = old, dst = new, static = new, w = w, h = h, y0 = y0, hh = hh, k = 0,
    }
end

--- Slide after a swipe that arrived without pan events. false = not possible.
function PageSlide.start(home, page, done)
    local ctx = prepare(home, page)
    if ctx then animate(ctx, 0, 1, FRAMES, done); return true end
    ctx = snapshot(home, page)
    if not ctx then return false end
    animate(ctx, 0, 1, FRAMES, function()
        ctx.src:free(); ctx.dst:free()
        done()
    end)
    return true
end

-- Finger tracking -----------------------------------------------------------------------------
local PAN_MIN, PAN_RATIO = 14, 1.3
local DRAW_GAP = .025           -- seconds between redraws while dragging
local WATCHDOG = 1.6            -- a drag without release events ends by itself
local COMMIT_FRACTION, COMMIT_SPEED = .25, 650

-- Time stamp (s) of a gesture, or nil when it carries none.
local function eventSeconds(ges)
    if not (ok_time and time.to_s and ges and ges.time) then return nil end
    local ok, value = pcall(time.to_s, ges.time)
    if ok and type(value) == "number" then return value end
    return nil
end

local function finishDrag(home, ctx)
    if home._drag ~= ctx or ctx.ending then return end
    ctx.ending = true
    if ctx.watch then UIManager:unschedule(ctx.watch); ctx.watch = nil end
    -- Velocity of the last ~0.15 s (px/s, positive = towards the target page).
    local samples, speed = ctx.samples, 0
    local last = samples[#samples]
    if last then
        local first = last
        for i = #samples, 1, -1 do
            if last.t - samples[i].t <= .15 then first = samples[i] else break end
        end
        if last.t - first.t > .01 then speed = -ctx.dir * (last.x - first.x) / (last.t - first.t) end
    end
    local commit = ctx.k >= COMMIT_FRACTION or (speed >= COMMIT_SPEED and ctx.k > .04)
    if speed <= -COMMIT_SPEED then commit = false end
    local target = commit and 1 or 0
    local frames = math.max(2, math.ceil(math.abs(target - ctx.k) * FRAMES * .8))
    animate(ctx, ctx.k, target, frames, function()
        if commit then
            switchTo(home, ctx.page)
        else
            UIManager:setDirty(home, "ui")    -- repaint the untouched page in its real colors
        end
    end)
end

--- "pan" event of the home screen. Returns true when the page follows the finger.
function PageSlide.onPan(home, ges)
    if not (ges and ges.relative) then return false end
    local ctx = home._drag
    local rel = ges.relative.x
    if ctx and ctx.ending then return true end
    if not ctx then
        if home._sliding then return false end
        local dx, dy = rel, ges.relative.y or 0
        if math.abs(dx) < PAN_MIN or math.abs(dx) < math.abs(dy) * PAN_RATIO then return false end
        local st = home._slide
        local entry = st and st.moving[home.page]
        local sp = ges.start_pos
        if not (entry and sp) then return false end
        if sp.y < entry.band[1] - 10 or sp.y > entry.band[2] + 40 then return false end
        local page = dx < 0 and home.page + 1 or home.page - 1
        if page < 1 or page > home:_pageCount() then return false end
        ctx = prepare(home, page)
        if not ctx then return false end
        ctx.samples, ctx.last_draw = {}, 0
        home._drag = ctx
        if Anim then Anim._busy = true end
    end
    local k = math.max(0, math.min(1, -ctx.dir * rel / ctx.w))
    local t = nowSeconds()
    local samples = ctx.samples
    samples[#samples + 1] = { t = eventSeconds(ges) or t, x = rel }
    if #samples > 8 then table.remove(samples, 1) end
    ctx.pending = k
    if not ctx.flush then
        ctx.flush = function()
            ctx.flush = nil
            if home._drag ~= ctx or ctx.ending or not ctx.pending then return end
            local pos = ctx.pending
            ctx.pending = nil
            if math.abs(pos - ctx.k) > .004 then paint(ctx, pos) end
            ctx.last_draw = nowSeconds()
        end
        UIManager:scheduleIn(math.max(.001, DRAW_GAP - (t - ctx.last_draw)), ctx.flush)
    end
    if ctx.watch then UIManager:unschedule(ctx.watch) end
    ctx.watch = function() ctx.watch = nil; finishDrag(home, ctx) end
    UIManager:scheduleIn(WATCHDOG, ctx.watch)
    return true
end

function PageSlide.onPanRelease(home, ges)
    local ctx = home._drag
    if not ctx then return false end
    -- The last position that was not drawn yet counts.
    if ctx.pending and ges and ges.relative then
        ctx.k = math.max(0, math.min(1, -ctx.dir * ges.relative.x / ctx.w))
        local samples = ctx.samples
        samples[#samples + 1] = { t = eventSeconds(ges) or nowSeconds(), x = ges.relative.x }
    end
    finishDrag(home, ctx)
    return true
end

--- true while a drag is running or has only just ended: the swipe that comes with it is ignored.
function PageSlide.busy(home)
    if home._sliding or home._drag then return true end
    local ended = home._drag_end
    return ended ~= nil and nowSeconds() - ended < .12
end

-- A quick flick ends in a "swipe" instead of "pan_release": finish the drag right away.
function PageSlide.onSwipe(home, ges)
    local ctx = home._drag
    if not ctx or ctx.ending then return false end
    local towards = ges.direction == (ctx.dir == 1 and "west" or "east")
    ctx.k = math.max(ctx.pending or ctx.k, towards and COMMIT_FRACTION or 0)
    if not towards then ctx.k = 0 end
    ctx.samples = {}
    finishDrag(home, ctx)
    return true
end

function PageSlide.release(home)
    if back then back:free(); back = nil end
    local st = home._slide
    if not st then return end
    st.gen = st.gen + 1
    st.queue = {}
    for page, entry in pairs(st.moving) do if entry.bb then entry.bb:free() end; st.moving[page] = nil end
    freeStatic(st.static)
    st.static = nil
end

return PageSlide
