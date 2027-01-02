--[[--
Shortcuts DApp: build shortcuts from blocks, attach automations and choose
what appears in the InkTools pen menu. The engine is appdock_shortcuts_core.
--]]--

local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Color = require("appdock_color")
local Core = require("appdock_shortcuts_core")

local Screen = Device.screen
local tr = Core.tr
local floor, max, min = math.floor, math.max, math.min
local function S(v) return Screen:scaleBySize(v) end

local TINTS = { { 52, 120, 246 }, { 235, 77, 61 }, { 245, 145, 40 }, { 40, 170, 110 }, { 145, 85, 220 }, { 70, 90, 110 } }
local GRAYS = { 60, 30, 90, 110, 45, 0 }

local function tint(i)
    i = ((tonumber(i) or 1) - 1) % #TINTS + 1
    if Color.isColor() then
        local c = TINTS[i]
        return Color.make(c[1], c[2], c[3], true)
    end
    local g = GRAYS[i]
    return Color.make(g, g, g, false)
end
local function gray(v) return Color.make(v, v, v, Color.isColor()) end

local Pane = InputContainer:extend{ appdock = nil, context = nil, state = nil }

function Pane:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.context.dimen.w, h = self.context.dimen.h }
    self.zones = {}
    self.ges_events = {
        TapShortcuts = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldShortcuts = { GestureRange:new{ ges = "hold", range = self.dimen } },
        SwipeShortcuts = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
end

function Pane:getSize() return self.dimen end

-- ---- painting helpers ------------------------------------------------------
local function rect(bb, x, y, w, h, color, radius)
    if w > 0 and h > 0 then Color.paintRect(bb, x, y, w, h, color) end
end

local function text(bb, str, x, y, w, size, color, bold, align)
    local t = TextWidget:new{ text = tostring(str), face = Font:getFace("smallinfofont", size), bold = bold,
        fgcolor = color or gray(0), max_width = max(1, w), padding = 0 }
    local dim = t:getSize()
    if align == "center" then x = x + floor((w - dim.w) / 2) end
    t:paintTo(bb, x, y)
    t:free()
    return dim.h
end

local function frame(bb, x, y, w, h)
    rect(bb, x, y, w, h, gray(0))
    rect(bb, x + S(2), y + S(2), w - S(4), h - S(4), gray(255))
end

function Pane:zone(x, y, w, h, tap, hold)
    self.zones[#self.zones + 1] = { x = x, y = y, w = w, h = h, tap = tap, hold = hold }
end

function Pane:button(bb, label, x, y, w, h, action, filled)
    if filled then rect(bb, x, y, w, h, gray(0)) else frame(bb, x, y, w, h) end
    text(bb, label, x + S(4), y + floor((h - S(18)) / 2), w - S(8), 16, filled and gray(255) or gray(0), true, "center")
    self:zone(x, y, w, h, action)
end

function Pane:redraw()
    self.context.requestRebuild("ui")
end

function Pane:go(view, id)
    self.state.view, self.state.edit, self.state.page = view, id, 1
    self:redraw()
end

-- Slices a list into pages of `per` entries and draws the pager.
function Pane:paged(bb, list, per, x, y, w)
    local pages = max(1, math.ceil(#list / max(1, per)))
    self.pages = pages
    local page = max(1, min(pages, self.state.page or 1))
    self.state.page = page
    if pages > 1 then
        self:button(bb, "‹", x, y, S(56), S(36), function() self:turn(-1) end)
        text(bb, page .. " / " .. pages, x + S(60), y + S(8), w - S(120), 15, gray(0), false, "center")
        self:button(bb, "›", x + w - S(56), y, S(56), S(36), function() self:turn(1) end)
    end
    local out = {}
    for i = (page - 1) * per + 1, min(#list, page * per) do out[#out + 1] = { item = list[i], index = i } end
    return out
end

function Pane:turn(d)
    local page = max(1, min(self.pages or 1, (self.state.page or 1) + d))
    if page ~= self.state.page then self.state.page = page; self:redraw() end
end

-- ---- descriptions ------------------------------------------------------------
local function labelFor(list, value)
    for _, o in ipairs(list) do if tostring(o.value) == tostring(value) then return o.label end end
    return tostring(value or "")
end

local function shortcutOptions()
    local list = {}
    for _, s in ipairs(Core.load().shortcuts) do list[#list + 1] = { value = s.id, label = s.name } end
    return list
end

function Pane:themeOptions()
    local list = {}
    for _, t in ipairs(require("appdock_theme").getThemeList(self.appdock.settings)) do
        list[#list + 1] = { value = t.id, label = t.title or t.id }
    end
    return list
end

local function paramValue(step, spec)
    local v = step.p and step.p[spec.key]
    if v == nil then v = spec.default end
    return v == nil and "" or v
end

function Pane:describe(step)
    local action = Core.actions[step.a]
    if not action then return tostring(step.a), "" end
    local parts = {}
    for _, spec in ipairs(action.params) do
        local v = paramValue(step, spec)
        if spec.kind == "choice" then
            for _, o in ipairs(spec.options) do if o[1] == v then v = tr(o[2], o[3]) end end
        elseif spec.kind == "app" and v ~= "" then v = labelFor(Core.catalog(), v)
        elseif spec.kind == "shortcut" and v ~= "" then v = labelFor(shortcutOptions(), v)
        elseif spec.kind == "recipient" and v ~= "" then v = labelFor(Core.recipients(), v)
        elseif spec.kind == "theme" and v ~= "" then v = labelFor(self:themeOptions(), v)
        elseif spec.kind == "installed" and v ~= "" then v = labelFor(Core.installedDApps(), v) end
        if tostring(v) ~= "" then parts[#parts + 1] = (tostring(v):gsub("\n", " ")) end
    end
    return tr(action.de, action.en), table.concat(parts, "  ")
end

function Pane:describeTrigger(t)
    local info = Core.triggerInfo(t.type)
    if not info then return tostring(t.type) end
    local value = t.value or ""
    if info.kind == "app" then value = value == "" and tr("(jede)", "(any)") or labelFor(Core.catalog(), value) end
    return tr(info.de, info.en) .. (value ~= "" and (" " .. value) or "")
end

-- ---- editing -----------------------------------------------------------------
function Pane:editParam(step, spec, done)
    local title = tr(spec.de, spec.en)
    local function store(v)
        step.p = step.p or {}
        step.p[spec.key] = v
        Core.save()
        done()
    end
    local function pick(options)
        if #options == 0 then
            UIManager:show(require("appdock_dialogs").InfoMessage:new{ text = tr("Hier gibt es noch nichts zur Auswahl.", "There is nothing to choose yet."), loading = false })
            return done()
        end
        Core.choose(title, options, function(v) store(v) end, done)
    end
    local kind = spec.kind
    if kind == "choice" then
        local options = {}
        for _, o in ipairs(spec.options) do options[#options + 1] = { value = o[1], label = tr(o[2], o[3]) } end
        pick(options)
    elseif kind == "app" then
        local options = Core.catalog()
        table.insert(options, 1, { value = "", label = tr("— leer —", "— empty —") })
        pick(options)
    elseif kind == "shortcut" then pick(shortcutOptions())
    elseif kind == "recipient" then pick(Core.recipients())
    elseif kind == "theme" then pick(self:themeOptions())
    elseif kind == "installed" then pick(Core.installedDApps())
    elseif kind == "entry" then
        local entries, err = Core.storeEntries()
        if not entries then
            UIManager:show(require("appdock_dialogs").InfoMessage:new{ text = tostring(err), loading = false })
            return done()
        end
        local options = {}
        for _, e in ipairs(entries) do options[#options + 1] = { value = e.path, label = e.title or e.path } end
        pick(options)
    else
        Core.askInput(title, tostring(paramValue(step, spec)), store, done)
    end
end

-- Asks for every parameter of a block one after the other.
function Pane:editParams(step, index)
    local action = Core.actions[step.a]
    local spec = action and action.params[index or 1]
    if not spec then return self:redraw() end
    self:editParam(step, spec, function()
        UIManager:nextTick(function() self:editParams(step, (index or 1) + 1) end)
    end)
end

function Pane:addBlock(s, after)
    local cats = {}
    for _, c in ipairs(Core.categories) do cats[#cats + 1] = { value = c.id, label = tr(c.de, c.en) } end
    Core.choose(tr("Kategorie", "Category"), cats, function(cat)
        local list = {}
        for _, id in ipairs(Core.action_order) do
            local a = Core.actions[id]
            if a.cat == cat and id ~= "endif" and id ~= "endrepeat" then list[#list + 1] = { value = id, label = tr(a.de, a.en) } end
        end
        Core.choose(tr("Aktion", "Action"), list, function(id)
            local at = min(after or #s.steps, #s.steps) + 1
            local step = { a = id, p = {} }
            table.insert(s.steps, at, step)
            if id == "if" then table.insert(s.steps, at + 1, { a = "endif" })
            elseif id == "repeat" then table.insert(s.steps, at + 1, { a = "endrepeat" }) end
            Core.save()
            self:redraw()
            local permission = Core.actions[id].permission
            if permission then
                Core.requestPermission(s, permission, function() self:editParams(step) end)
            else
                self:editParams(step)
            end
        end)
    end)
end

-- Deleting an If / Repeat removes its Otherwise / End markers too.
function Pane.deleteBlock(steps, i)
    local a = steps[i] and steps[i].a
    if not a then return end
    local opener = (a == "if" and "endif") or (a == "repeat" and "endrepeat")
    if opener then
        local depth, remove = 0, { i }
        for j = i + 1, #steps do
            local b = steps[j].a
            if b == a then depth = depth + 1
            elseif b == opener then
                if depth == 0 then remove[#remove + 1] = j; break end
                depth = depth - 1
            elseif b == "else" and a == "if" and depth == 0 then remove[#remove + 1] = j end
        end
        for k = #remove, 1, -1 do table.remove(steps, remove[k]) end
    elseif a == "endif" or a == "endrepeat" then
        local start = a == "endif" and "if" or "repeat"
        local depth = 0
        for j = i - 1, 1, -1 do
            if steps[j].a == a then depth = depth + 1
            elseif steps[j].a == start then
                if depth == 0 then return Pane.deleteBlock(steps, j) end
                depth = depth - 1
            end
        end
        table.remove(steps, i)
    else
        table.remove(steps, i)
    end
end

function Pane:blockMenu(s, i)
    local step = s.steps[i]
    local options = {}
    local action = Core.actions[step.a]
    if action and #action.params > 0 then options[#options + 1] = { value = "edit", label = tr("Bearbeiten", "Edit") } end
    options[#options + 1] = { value = "add", label = tr("Block darunter einfügen", "Insert block below") }
    if step.a == "if" then options[#options + 1] = { value = "else", label = tr("„Sonst“ hinzufügen", "Add \"Otherwise\"") } end
    if i > 1 then options[#options + 1] = { value = "up", label = tr("Nach oben", "Move up") } end
    if i < #s.steps then options[#options + 1] = { value = "down", label = tr("Nach unten", "Move down") } end
    options[#options + 1] = { value = "delete", label = tr("Löschen", "Delete") }
    Core.choose(self:describe(step), options, function(v)
        if v == "edit" then return self:editParams(step)
        elseif v == "add" then return self:addBlock(s, i)
        elseif v == "up" or v == "down" then
            local j = v == "up" and i - 1 or i + 1
            s.steps[i], s.steps[j] = s.steps[j], s.steps[i]
        elseif v == "delete" then Pane.deleteBlock(s.steps, i)
        elseif v == "else" then
            local jump = Core.jumps(s.steps)
            local target = jump[i]
            if target and s.steps[target] and s.steps[target].a == "endif" then table.insert(s.steps, target, { a = "else" }) end
        end
        Core.save()
        self:redraw()
    end)
end

function Pane:rename(s)
    Core.askInput(tr("Name", "Name"), s.name, function(v)
        v = v:match("^%s*(.-)%s*$")
        if v ~= "" then s.name = v:sub(1, 40); Core.save(); self:redraw() end
    end)
end

function Pane:newShortcut()
    Core.askInput(tr("Name des Kurzbefehls", "Shortcut name"), "", function(v)
        local s = Core.create(v)
        self:go("edit", s.id)
        self:addBlock(s)
    end)
end

function Pane:addTrigger(s)
    local options = {}
    for _, t in ipairs(Core.triggers) do options[#options + 1] = { value = t.id, label = tr(t.de, t.en) } end
    Core.choose(tr("Wenn …", "When …"), options, function(id)
        local info = Core.triggerInfo(id)
        local function store(value)
            s.triggers = s.triggers or {}
            s.triggers[#s.triggers + 1] = { type = id, value = value }
            Core.save()
            self:redraw()
        end
        if info.kind == "app" then
            local apps = Core.catalog()
            table.insert(apps, 1, { value = "", label = tr("Jede App", "Any app") })
            Core.choose(tr("Welche App?", "Which app?"), apps, store)
        elseif info.value then
            Core.askInput(tr(info.de, info.en), info.value, function(v)
                v = v:match("^%s*(.-)%s*$")
                if id == "time" then
                    local h, m = v:match("^(%d%d?):(%d%d)$")
                    if not h or tonumber(h) > 23 or tonumber(m) > 59 then
                        UIManager:show(require("appdock_dialogs").InfoMessage:new{ text = tr("Bitte als HH:MM eingeben.", "Please use HH:MM."), loading = false })
                        return
                    end
                    v = string.format("%02d:%s", tonumber(h), m)
                end
                store(v)
            end)
        else
            store("")
        end
    end)
end

function Pane:newAutomation()
    local options = shortcutOptions()
    table.insert(options, 1, { value = "new", label = tr("+ Neuer Kurzbefehl", "+ New shortcut") })
    Core.choose(tr("Welcher Kurzbefehl?", "Which shortcut?"), options, function(v)
        if v ~= "new" then return self:addTrigger(Core.find(v)) end
        Core.askInput(tr("Name des Kurzbefehls", "Shortcut name"), "", function(name)
            local s = Core.create(name)
            self:go("edit", s.id)
            self:addTrigger(s)
        end)
    end)
end

function Pane:addExamples()
    Core.create(tr("Ich bin online", "I'm online"), {
        { a = "wait_online", p = { seconds = 30 } },
        { a = "dchat_public", p = { text = tr("Ich bin online", "I'm online") } },
    })
    Core.create(tr("Gute Nacht", "Good night"), {
        { a = "night", p = { state = "on" } },
        { a = "brightness", p = { value = 5 } },
        { a = "timer", p = { minutes = 20 } },
        { a = "show", p = { text = tr("Lesezeit: 20 Minuten", "Reading time: 20 minutes") } },
    })
    local s = Core.create(tr("Nach dem Spiel", "After the game"), {
        { a = "if", p = { left = "{score}", op = ">=", right = "100" } },
        { a = "gamechat", p = { channel = "all", text = "I'm the best" } },
        { a = "endif" },
    })
    s.triggers = { { type = "score", value = "0" } }
    Core.save()
    self:redraw()
end

-- ---- views -------------------------------------------------------------------
function Pane:paintHeader(bb, x, y, w, title, right, right_action)
    local bw = right and S(110) or 0
    text(bb, title, x, y + S(8), w - bw - S(8), 24, gray(0), true)
    if right then self:button(bb, right, x + w - bw, y + S(4), bw, S(40), right_action, true) end
    return y + S(56)
end

function Pane:paintTabs(bb, x, y, w, h)
    local tabs = { { "list", tr("Kurzbefehle", "Shortcuts") }, { "auto", tr("Automation", "Automation") }, { "ink", "InkTools" } }
    local tw = floor(w / #tabs)
    rect(bb, x, y - S(2), w, S(2), gray(0))
    for i, t in ipairs(tabs) do
        self:button(bb, t[2], x + (i - 1) * tw + S(3), y + S(4), tw - S(6), h - S(8),
            function() self:go(t[1]) end, self.state.view == t[1])
    end
end

function Pane:paintList(bb, x, y, w, bottom)
    y = self:paintHeader(bb, x, y, w, tr("Kurzbefehle", "Shortcuts"), "+ " .. tr("Neu", "New"), function() self:newShortcut() end)
    local list = Core.load().shortcuts
    if #list == 0 then
        text(bb, tr("Noch keine Kurzbefehle.", "No shortcuts yet."), x, y + S(20), w, 18, gray(0), false, "center")
        self:button(bb, tr("Beispiele hinzufügen", "Add examples"), x + floor(w / 6), y + S(60), floor(w * 2 / 3), S(46),
            function() self:addExamples() end)
        return
    end
    local cols, gap, th = w > S(520) and 3 or 2, S(10), S(100)
    local tw = floor((w - (cols - 1) * gap) / cols)
    local rows = max(1, floor((bottom - y - S(44) + gap) / (th + gap)))
    for n, e in ipairs(self:paged(bb, list, cols * rows, x, bottom - S(36), w)) do
        local s = e.item
        local cx, cy = x + ((n - 1) % cols) * (tw + gap), y + floor((n - 1) / cols) * (th + gap)
        rect(bb, cx, cy, tw, th, tint(s.color))
        text(bb, "▶", cx + S(10), cy + S(10), S(30), 20, gray(255), true)
        text(bb, s.name, cx + S(10), cy + th - S(46), tw - S(20), 17, gray(255), true)
        text(bb, #s.steps .. " " .. tr("Blöcke", "blocks"), cx + S(10), cy + th - S(22), tw - S(20), 13, gray(255))
        -- the ⋯ zone is registered first, so it wins over the run zone
        self:zone(cx + tw - S(48), cy, S(48), S(44), function() self:go("edit", s.id) end)
        text(bb, "•••", cx + tw - S(40), cy + S(12), S(34), 16, gray(255), true)
        self:zone(cx, cy, tw, th, function() Core.run(s.id) end, function() self:go("edit", s.id) end)
    end
end

function Pane:paintEditor(bb, x, y, w, bottom)
    local s = Core.find(self.state.edit)
    if not s then self.state.view = "list"; return self:paintList(bb, x, y, w, bottom) end
    self:button(bb, "‹", x, y + S(4), S(44), S(40), function() self:go("list") end)
    text(bb, s.name, x + S(54), y + S(12), w - S(54) - S(110), 21, gray(0), true)
    self:zone(x + S(54), y, w - S(174), S(48), function() self:rename(s) end)
    self:button(bb, "▶ " .. tr("Start", "Run"), x + w - S(106), y + S(4), S(106), S(40), function() Core.run(s.id) end, true)
    y = y + S(54)

    local bar = S(40)
    local footer = bottom - bar * 2 - S(8)
    local bw = floor((w - S(16)) / 3)
    self:button(bb, "+ " .. tr("Aktion", "Action"), x, footer, w, bar, function() self:addBlock(s) end, true)
    self:button(bb, tr("Automation", "Automation") .. " (" .. #(s.triggers or {}) .. ")", x, footer + bar + S(6), bw, bar, function() self:addTrigger(s) end)
    local key = "shortcut:" .. s.id
    local pinned = self.appdock:isPinned(key)
    self:button(bb, pinned and tr("Lösen", "Unpin") or tr("Anheften", "Pin"), x + bw + S(8), footer + bar + S(6), bw, bar, function()
        self.appdock:togglePinned(key)
        self:redraw()
    end)
    self:button(bb, tr("Mehr", "More"), x + 2 * (bw + S(8)), footer + bar + S(6), bw, bar, function()
        Core.choose(s.name, { { value = "rename", label = tr("Umbenennen", "Rename") }, { value = "color", label = tr("Andere Farbe", "Next color") },
            { value = "grants", label = tr("Zugriffe zurücksetzen", "Reset permissions") },
            { value = "delete", label = tr("Löschen", "Delete") } }, function(v)
            if v == "rename" then return self:rename(s) end
            if v == "grants" then s.grants = nil; Core.save()
            elseif v == "color" then s.color = (s.color or 1) % #TINTS + 1; Core.save()
            else
                if self.appdock:isPinned(key) then self.appdock:togglePinned(key) end
                Core.remove(s.id)
                return self:go("list")
            end
            self:redraw()
        end)
    end)

    local bh, gap = S(58), S(12)
    local per = max(1, floor((footer - y - S(40)) / (bh + gap)))
    local depth, indent = 0, {}
    for i, step in ipairs(s.steps) do
        if step.a == "endif" or step.a == "endrepeat" then depth = max(0, depth - 1) end
        indent[i] = step.a == "else" and max(0, depth - 1) or depth
        if step.a == "if" or step.a == "repeat" then depth = depth + 1 end
    end
    if #s.steps == 0 then
        text(bb, tr("Füge unten die erste Aktion hinzu.", "Add the first action below."), x, y + S(20), w, 16, gray(60), false, "center")
        return
    end
    for n, e in ipairs(self:paged(bb, s.steps, per, x, footer - S(40), w)) do
        local i, step = e.index, e.item
        local off = min(3, indent[i]) * S(20)
        local cy = y + (n - 1) * (bh + gap)
        local action = Core.actions[step.a]
        local color = 6
        for _, c in ipairs(Core.categories) do if action and c.id == action.cat then color = c.color end end
        frame(bb, x + off, cy, w - off, bh)
        rect(bb, x + off + S(8), cy + S(9), S(40), S(40), tint(color))
        text(bb, tostring(i), x + off + S(8), cy + S(20), S(40), 15, gray(255), true, "center")
        local title, detail = self:describe(step)
        text(bb, title, x + off + S(58), cy + S(detail == "" and 19 or 9), w - off - S(66), 17, gray(0), true)
        if detail ~= "" then text(bb, detail, x + off + S(58), cy + S(33), w - off - S(66), 13, gray(60)) end
        -- connector between blocks: reads like a flow chart
        if i < #s.steps and n < per then rect(bb, x + off + S(27), cy + bh, S(3), gap, gray(90)) end
        self:zone(x + off, cy, w - off, bh, function() self:blockMenu(s, i) end)
    end
end

function Pane:paintAutomations(bb, x, y, w, bottom)
    y = self:paintHeader(bb, x, y, w, "Automation", "+ " .. tr("Neu", "New"), function() self:newAutomation() end)
    local list = {}
    for _, s in ipairs(Core.load().shortcuts) do
        for i, t in ipairs(s.triggers or {}) do list[#list + 1] = { s = s, t = t, i = i } end
    end
    if #list == 0 then
        text(bb, tr("Wenn etwas passiert, startet ein Kurzbefehl.", "When something happens, a shortcut runs."), x, y + S(20), w, 16, gray(60), false, "center")
        return
    end
    local bh = S(62)
    local per = max(1, floor((bottom - y - S(44)) / (bh + S(8))))
    for n, e in ipairs(self:paged(bb, list, per, x, bottom - S(36), w)) do
        local row, cy = e.item, y + (n - 1) * (bh + S(8))
        frame(bb, x, cy, w, bh)
        rect(bb, x + S(8), cy + S(8), S(8), bh - S(16), tint(row.s.color))
        text(bb, self:describeTrigger(row.t), x + S(26), cy + S(10), w - S(36), 17, gray(0), true)
        text(bb, "→ " .. row.s.name, x + S(26), cy + S(36), w - S(36), 14, gray(60))
        self:zone(x, cy, w, bh, function()
            Core.choose(row.s.name, { { value = "open", label = tr("Kurzbefehl öffnen", "Open shortcut") },
                { value = "delete", label = tr("Automation löschen", "Delete automation") } }, function(v)
                if v == "open" then return self:go("edit", row.s.id) end
                table.remove(row.s.triggers, row.i)
                Core.save()
                self:redraw()
            end)
        end)
    end
end

function Pane:paintInk(bb, x, y, w, bottom)
    y = self:paintHeader(bb, x, y, w, "InkTools")
    text(bb, tr("Was erscheint im Stift-Menü?", "What appears in the pen menu?"), x, y - S(8), w, 14, gray(60))
    y = y + S(18)
    local list = { { "shot", "Screenshot" }, { "scribble", "Scribble" }, { "part", tr("Teil-Screenshot", "Partial screenshot") } }
    for _, s in ipairs(Core.load().shortcuts) do list[#list + 1] = { s.id, s.name } end
    local ink = Core.load().ink
    local bh = S(46)
    local per = max(1, floor((bottom - y - S(44)) / (bh + S(6))))
    for n, e in ipairs(self:paged(bb, list, per, x, bottom - S(36), w)) do
        local id, label, cy = e.item[1], e.item[2], y + (n - 1) * (bh + S(6))
        local at
        for i, v in ipairs(ink) do if v == id then at = i end end
        frame(bb, x, cy, w, bh)
        frame(bb, x + S(10), cy + S(11), S(24), S(24))
        if at then rect(bb, x + S(15), cy + S(16), S(14), S(14), gray(0)) end
        text(bb, label, x + S(46), cy + S(13), w - S(56), 16, gray(0), at ~= nil)
        self:zone(x, cy, w, bh, function()
            if at then table.remove(ink, at)
            elseif #ink < 8 then ink[#ink + 1] = id
            else
                UIManager:show(require("appdock_dialogs").InfoMessage:new{ text = tr("Höchstens 8 Einträge.", "At most 8 entries."), loading = false })
            end
            Core.save()
            self:redraw()
        end)
    end
end

function Pane:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    self.zones = {}
    local w, h = self.dimen.w, self.dimen.h
    rect(bb, x, y, w, h, gray(255))
    local m, tab_h = S(12), S(48)
    local bottom = y + h - tab_h - S(8)
    local cx, cw = x + m, w - 2 * m
    local view = self.state.view
    if view == "edit" then self:paintEditor(bb, cx, y + S(4), cw, y + h - S(6)); return end
    if view == "auto" then self:paintAutomations(bb, cx, y + S(4), cw, bottom)
    elseif view == "ink" then self:paintInk(bb, cx, y + S(4), cw, bottom)
    else self:paintList(bb, cx, y + S(4), cw, bottom) end
    self:paintTabs(bb, x + S(4), y + h - tab_h, w - S(8), tab_h)
end

function Pane:dispatch(ges, key)
    local p = ges.pos
    for _, z in ipairs(self.zones) do
        if p.x >= z.x and p.x < z.x + z.w and p.y >= z.y and p.y < z.y + z.h and z[key] then
            z[key]()
            return true
        end
    end
    return false
end

function Pane:onTapShortcuts(_, ges) return self:dispatch(ges, "tap") end
function Pane:onHoldShortcuts(_, ges) return self:dispatch(ges, "hold") end
function Pane:onSwipeShortcuts(_, ges)
    if (self.pages or 1) < 2 then return false end
    if ges.direction == "west" then self:turn(1); return true end
    if ges.direction == "east" then self:turn(-1); return true end
    return false
end

local Shortcuts = { Pane = Pane }

function Shortcuts.buildPane(appdock, instance, context)
    Core.appdock = appdock
    Core.load()
    instance.shortcuts = instance.shortcuts or { view = "list", page = 1 }
    return Pane:new{ appdock = appdock, context = context, state = instance.shortcuts }
end

function Shortcuts.onBack(instance)
    local state = instance and instance.shortcuts
    if state and state.view ~= "list" then
        state.view, state.edit, state.page = "list", nil, 1
        return true
    end
    return false
end

return Shortcuts
