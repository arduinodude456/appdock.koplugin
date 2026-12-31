--[[--
AppDock GroupPanel: Oeffnet eine App-Gruppe wie bei Android als abgerundetes
Fenster (Panel) mit den Apps der Gruppe (Logo in der gewaehlten Form + Name).

  * kein Abdunkeln des Hintergrunds (wie die anderen AppDock-Dialoge)
  * Tippen ausserhalb schliesst, Tippen auf eine App startet sie
  * mehr Apps als in das Panel passen -> Seiten mit Pfeilen
  * Kein Animations-Overhead: ein einziges Neuzeichnen (schwache Geraete)

ctx = { appdock, home, group, members, AppTile, card=fn, ink=fn, palette=fn,
        scale=fn, on_manage=fn }
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")

local Screen = Device.screen

local GroupPanel = {}

---------------------------------------------------------------------------
-- Kleiner Pill-Button
---------------------------------------------------------------------------
local PanelButton = InputContainer:extend{ text = "", callback = nil, width = 0, height = 0, ctx = nil }

function PanelButton:init()
    local ctx = self.ctx
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self[1] = FrameContainer:new{
        width = self.width, height = self.height, padding = 0,
        bordersize = math.max(2, ctx.scale(2)), color = ctx.ink(),
        radius = math.floor(self.height / 2), background = ctx.card(),
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = self.height },
            TextWidget:new{
                text = self.text, face = Font:getFace("cfont", ctx.scale(15)), bold = true,
                fgcolor = ctx.palette().on_surface, max_width = self.width - ctx.scale(12), padding = 0,
            },
        },
    }
    self.ges_events = { TapPanelButton = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function PanelButton:paintTo(bb, x, y)
    local r = self.ges_events.TapPanelButton[1].range
    r.x, r.y, r.w, r.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function PanelButton:onTapPanelButton()
    if self.callback then self.callback() end
    return true
end

---------------------------------------------------------------------------
-- Das Panel
---------------------------------------------------------------------------
local Panel = InputContainer:extend{ ctx = nil, page = 1 }

function Panel:init()
    local ctx = self.ctx
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.members = ctx.members or {}
    local n = #self.members

    local scale = ctx.scale
    self.pad = scale(18)
    self.cols = n <= 2 and math.max(1, n) or (n == 4 and 2 or 3)
    self.panel_w = math.floor(math.min(sw * 0.88, sw - scale(24)))
    self.cell_w = math.floor((self.panel_w - 2 * self.pad - 2 * math.max(2, scale(3))) / self.cols)
    self.tile_size = math.floor(math.min(self.cell_w * 0.60, scale(92)))
    self.label_h = scale(30)
    self.cell_h = self.tile_size + scale(6) + self.label_h + scale(10)
    self.title_h = scale(44)
    self.button_h = scale(46)

    local chrome = 2 * self.pad + self.title_h + scale(10) + scale(10) + self.button_h + 2 * math.max(2, scale(3))
    local room = math.floor(sh * 0.74) - chrome
    self.rows_fit = math.max(1, math.floor(room / self.cell_h))
    self.per_page = self.cols * self.rows_fit
    self.pages = math.max(1, math.ceil(n / self.per_page))
    self:_build()

    self.ges_events = { TapOutsidePanel = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    self.key_events = { ClosePanel = { { Device.input.group.Back } } }
end

function Panel:_build()
    local ctx = self.ctx
    local scale = ctx.scale
    local first = (self.page - 1) * self.per_page + 1
    local last = math.min(first + self.per_page - 1, #self.members)

    local grid = VerticalGroup:new{ align = "center" }
    local row
    local count = 0
    for index = first, last do
        if count % self.cols == 0 then
            row = HorizontalGroup:new{ align = "top" }
            table.insert(grid, row)
        end
        count = count + 1
        local app = self.members[index]
        local tile = ctx.AppTile:new{
            appdock = ctx.appdock, home = ctx.home, app = app,
            tile_size = self.tile_size, label_height = self.label_h,
            label_width = self.cell_w, is_dock_item = true,
        }
        -- Tippen startet die App, aber erst nachdem das Panel zu ist.
        tile.onTapSelectAppTile = function()
            self:close()
            UIManager:nextTick(function() ctx.appdock:launchApp(app, ctx.home) end)
            return true
        end
        tile.onHoldSelectAppTile = function() return true end
        table.insert(row, CenterContainer:new{
            dimen = Geom:new{ w = self.cell_w, h = self.cell_h }, tile,
        })
    end
    -- Letzte Reihe auffuellen, damit die Spalten nicht verrutschen.
    if row then
        while count % self.cols ~= 0 do
            count = count + 1
            table.insert(row, HorizontalSpan:new{ width = self.cell_w })
        end
    end

    local inner_w = self.panel_w - 2 * self.pad - 2 * math.max(2, scale(3))
    local title = TextWidget:new{
        text = ctx.group.title or _("App group"), face = Font:getFace("cfont", scale(20)), bold = true,
        fgcolor = ctx.palette().on_surface, max_width = inner_w, padding = 0,
    }
    local footer = HorizontalGroup:new{ align = "center" }
    local function button(text, width, callback)
        return PanelButton:new{ text = text, width = width, height = self.button_h, callback = callback, ctx = ctx }
    end
    local gap = scale(10)
    if self.pages > 1 then
        local small = math.floor(self.button_h * 1.1)
        table.insert(footer, button("<", small, function() self:_turn(-1) end))
        table.insert(footer, HorizontalSpan:new{ width = gap })
        table.insert(footer, CenterContainer:new{
            dimen = Geom:new{ w = scale(60), h = self.button_h },
            TextWidget:new{ text = self.page .. "/" .. self.pages, face = Font:getFace("cfont", scale(14)),
                fgcolor = ctx.palette().on_surface, padding = 0 },
        })
        table.insert(footer, HorizontalSpan:new{ width = gap })
        table.insert(footer, button(">", small, function() self:_turn(1) end))
        table.insert(footer, HorizontalSpan:new{ width = gap * 2 })
    end
    local used = 0
    for _, w in ipairs(footer) do used = used + (w.getSize and w:getSize().w or 0) end
    local remaining = inner_w - used - gap
    local manage_w = math.floor(remaining * 0.55)
    table.insert(footer, button(_("Manage group"), manage_w, function()
        self:close()
        UIManager:nextTick(function() if ctx.on_manage then ctx.on_manage() end end)
    end))
    table.insert(footer, HorizontalSpan:new{ width = gap })
    table.insert(footer, button(_("Close"), remaining - manage_w, function() self:close() end))

    local border = math.max(2, scale(3))
    self.frame = FrameContainer:new{
        width = self.panel_w, padding = self.pad, margin = 0,
        bordersize = border, color = ctx.ink(),
        radius = scale(30), background = ctx.card(),
        VerticalGroup:new{
            align = "center",
            CenterContainer:new{ dimen = Geom:new{ w = inner_w, h = self.title_h }, title },
            VerticalSpan:new{ width = scale(10) },
            grid,
            VerticalSpan:new{ width = scale(10) },
            footer,
        },
    }
    local fsize = self.frame:getSize()
    self.frame_rect = Geom:new{
        x = math.floor((Screen:getWidth() - fsize.w) / 2),
        y = math.floor((Screen:getHeight() - fsize.h) / 2),
        w = fsize.w, h = fsize.h,
    }
    self[1] = CenterContainer:new{ dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }, self.frame }
end

function Panel:_turn(delta)
    local target = math.max(1, math.min(self.pages, self.page + delta))
    if target == self.page then return end
    self.page = target
    self:_build()
    UIManager:setDirty(self, "ui", self.frame_rect)
end

function Panel:onTapOutsidePanel(_, ges)
    local pos = ges and ges.pos
    if pos and self.frame_rect and self.frame_rect:contains(pos) then return true end
    self:close()
    return true
end

function Panel:onClosePanel() self:close() return true end

function Panel:close()
    if self._closed then return end
    self._closed = true
    UIManager:close(self, "ui", self.frame_rect)
end

function Panel:paintTo(bb, x, y)
    -- Kein Abdunkeln: nur das Fenster selbst wird gezeichnet.
    return InputContainer.paintTo(self, bb, 0, 0)
end

function Panel:onShow()
    UIManager:setDirty(self, "ui", self.frame_rect)
end

---------------------------------------------------------------------------
function GroupPanel.show(ctx)
    local panel = Panel:new{ ctx = ctx }
    UIManager:show(panel)
    return panel
end

return GroupPanel
