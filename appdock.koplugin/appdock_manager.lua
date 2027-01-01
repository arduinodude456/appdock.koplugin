--[[--
Scrollable configuration dialog for AppDock.
--]]--

local AppDockDialogs = require("appdock_dialogs")
local ButtonDialog = AppDockDialogs.ButtonDialog
local InfoMessage = AppDockDialogs.InfoMessage
local AppDockKeyboard = require("appdock_keyboard")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local AppDockManager = {}

local function stateLabel(enabled)
    return enabled and _("Added") or _("Add")
end

function AppDockManager:show(args)
    local manager = setmetatable(args, { __index = self })
    -- One app or group selected: its options. Otherwise the grid editor.
    if manager.selected_app then return manager:showDialog() end
    manager:showGrid()
end

local Device = require("device")
local Screen = Device.screen
local Blitbuffer = require("ffi/blitbuffer")
local Geom = require("ui/geometry")
local Font = require("ui/font")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local function S(v) return Screen:scaleBySize(v) end

local Grid = InputContainer:extend{ manager = nil, tab = "apps", page = 1, covers_fullscreen = true }

function Grid:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.zones = {}
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    if Device:hasKeys() then self.key_events = { Close = { { Device.input.group.Back } } } end
end

function Grid:items()
    local appdock, list = self.manager.appdock, {}
    if self.tab == "widgets" then
        for _, w in ipairs({ { "clock", _("Clock in status bar") }, { "status", _("Reading stats card") },
                { "reading_hint", _("Current book card") } }) do
            list[#list + 1] = { title = w[2], on = appdock.settings.widgets[w[1]] == true,
                toggle = function() appdock:toggleWidget(w[1]) end }
        end
        for _, w in ipairs(appdock:getStoreWidgets()) do
            list[#list + 1] = { title = w.title, on = appdock:isStoreWidgetEnabled(w.widget_id),
                toggle = function() appdock:toggleStoreWidget(w.widget_id) end }
        end
        return list
    end
    local catalog = appdock.getVisibleAppCatalog and appdock:getVisibleAppCatalog() or appdock:getAppCatalog()
    for id, app in pairs(catalog) do
        if id ~= "system:manage" then
            list[#list + 1] = { title = app.title, app = app, on = appdock:isPinned(app.id),
                toggle = function() appdock:togglePinned(app.id) end }
        end
    end
    table.sort(list, function(a, b) return a.title:lower() < b.title:lower() end)
    for _, app in ipairs(appdock:getPinnedApps()) do
        if app.is_group then
            table.insert(list, 1, { title = app.title, app = app, group = true, toggle = function()
                self:onClose()
                self.manager.selected_app = app
                self.manager:showDialog()
            end })
        end
    end
    return list
end

local function label(bb, str, x, y, w, size, ink)
    local t = TextWidget:new{ text = str, face = Font:getFace("smallinfofont", size), fgcolor = ink, max_width = w, padding = 0 }
    t:paintTo(bb, x + math.floor((w - t:getSize().w) / 2), y - math.floor(t:getSize().h / 2))
    t:free()
end

function Grid:box(bb, x, y, w, h, filled, str, action)
    local black, white = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE
    bb:paintRect(x, y, w, h, filled and black or white)
    bb:paintBorder(x, y, w, h, S(2), black)
    label(bb, str, x, y + math.floor(h / 2), w, 16, filled and white or black)
    self.zones[#self.zones + 1] = { x, y, w, h, action }
end

function Grid:paintTo(bb)
    local black, white = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE
    local W, H, m = self.dimen.w, self.dimen.h, S(16)
    self.zones = {}
    bb:paintRect(0, 0, W, H, white)
    label(bb, _("Edit homescreen"), 0, S(28), W, 22, black)
    local half = math.floor((W - 2 * m) / 2)
    for i, tab in ipairs({ { "apps", _("Apps") }, { "widgets", _("Widgets") } }) do
        self:box(bb, m + (i - 1) * half, S(52), half, S(38), self.tab == tab[1], tab[2],
            function() self.tab, self.page = tab[1], 1 end)
    end
    local top, bottom = S(104), H - S(64)
    local cell_w = math.floor((W - 2 * m) / 4)
    local rows = math.max(1, math.floor((bottom - top) / S(112)))
    local cell_h = math.floor((bottom - top) / rows)
    local list = self:items()
    self.pages = math.max(1, math.ceil(#list / (rows * 4)))
    self.page = math.min(self.page, self.pages)
    local Home = require("appdock_homescreen")
    for i = 1, rows * 4 do
        local item = list[(self.page - 1) * rows * 4 + i]
        if not item then break end
        local x, y = m + ((i - 1) % 4) * cell_w, top + math.floor((i - 1) / 4) * cell_h
        local size = math.min(S(64), cell_w - S(22), cell_h - S(40))
        local ix = x + math.floor((cell_w - size) / 2)
        bb:paintRect(ix, y + S(10), size, size, white)
        bb:paintBorder(ix, y + S(10), size, size, S(2), black)
        local ok, icon = pcall(function()
            return item.app and Home._honeycombIcon(nil, item.app, math.floor(size * .6), black)
        end)
        if ok and icon then
            local off = math.floor((size - icon:getSize().w) / 2)
            pcall(icon.paintTo, icon, bb, ix + off, y + S(10) + off)
            if icon.free then icon:free() end
        else
            label(bb, item.title:match("[%z\1-\127\194-\244][\128-\191]*") or "?", ix, y + S(10) + math.floor(size / 2), size, 24, black)
        end
        -- round + / − badge; black means "not there yet"
        local r, cx, cy = S(12), ix + size, y + S(12)
        for dy = -r, r do
            local half_w = math.floor(math.sqrt(r * r - dy * dy))
            bb:paintRect(cx - half_w, cy + dy, half_w * 2 + 1, 1, black)
        end
        if item.group then
            label(bb, "…", cx - r, cy, 2 * r, 16, white)
        else
            bb:paintRect(cx - S(6), cy - S(1), S(12), S(3), white)
            if not item.on then bb:paintRect(cx - S(1), cy - S(6), S(3), S(12), white) end
        end
        label(bb, item.title, x + S(2), y + S(10) + size + S(14), cell_w - S(4), 13, black)
        self.zones[#self.zones + 1] = { x, y, cell_w, cell_h, item.toggle }
    end
    local by, bh, q = H - S(54), S(42), math.floor((W - 2 * m) / 4)
    self:box(bb, m, by, q - S(6), bh, false, "‹  " .. self.page .. "/" .. self.pages, function() self:turn(-1) end)
    self:box(bb, m + q, by, q - S(6), bh, false, "›", function() self:turn(1) end)
    self:box(bb, m + 2 * q, by, q - S(6), bh, false, _("New group"), function()
        self:onClose()
        self.manager.start_group = true
        self.manager:showDialog()
    end)
    self:box(bb, m + 3 * q, by, q, bh, true, _("Done"), function() self:onClose() end)
end

function Grid:turn(step)
    self.page = (self.page - 1 + step) % (self.pages or 1) + 1
end

function Grid:onTap(_, ges)
    local p = ges.pos
    for _, z in ipairs(self.zones) do
        if p.x >= z[1] and p.x < z[1] + z[3] and p.y >= z[2] and p.y < z[2] + z[4] then
            z[5]()
            if not self.closed then UIManager:setDirty(self, "ui") end
            break
        end
    end
    return true
end

function Grid:onSwipe(_, ges)
    if ges.direction == "west" then self:turn(1) elseif ges.direction == "east" then self:turn(-1) end
    UIManager:setDirty(self, "ui")
    return true
end

function Grid:onClose()
    self.closed = true
    UIManager:close(self, "full")
    local home = self.manager.parent_home
    if home and home.build then
        home:build()
        UIManager:setDirty(home, "ui")
    end
    return true
end

function AppDockManager:showGrid()
    local grid = Grid:new{ manager = self }
    UIManager:show(grid, "full")
end

function AppDockManager:showDialog()
    local appdock = self.appdock
    local buttons = {}
    local dialog
    local selected_app = self.selected_app

    local function attachRecentSwipe(target_dialog)
        if not target_dialog or type(target_dialog.registerTouchZones) ~= "function"
                or appdock:isSimpleModeEnabled("homescreen") then
            return
        end
        -- Touch zones are dispatched before ButtonDialog's full-screen tap
        -- closer, so a bottom-edge swipe can reveal the AppDock drawer without
        -- accidentally dismissing the manager first.
        target_dialog:registerTouchZones({
            {
                id = "appdock_recent_drawer",
                ges = "swipe",
                screen_zone = { ratio_x = 0, ratio_y = .90, ratio_w = 1, ratio_h = .10 },
                handler = function(gesture)
                    if not gesture or gesture.direction ~= "north" then return false end
                    local dapp_manager = appdock:getDAppManager()
                    if dapp_manager and type(dapp_manager.showRecentDrawer) == "function" then
                        dapp_manager:showRecentDrawer(target_dialog, self.parent_home, target_dialog)
                        return true
                    end
                    return false
                end,
            },
        })
    end

    local function refresh()
        UIManager:close(dialog)
        UIManager:nextTick(function() self:showDialog() end)
    end

    local function closeAndShowHome()
        UIManager:close(dialog)
        if self.parent_home then
            -- Keep the existing homescreen widget alive. Closing and recreating
            -- it from a dialog callback can race KOReader's input/mutex cleanup.
            UIManager:nextTick(function()
                if self.parent_home.build then self.parent_home:build() end
                UIManager:setDirty(self.parent_home, "ui")
            end)
        end
    end

    local function showNameEditor(title, value, on_submit)
        local keyboard
        keyboard = AppDockKeyboard:new{
            title = title,
            placeholder = _("App group"),
            value = value or "",
            on_cancel = function() UIManager:close(keyboard) end,
            on_submit = function(name)
                UIManager:close(keyboard)
                UIManager:nextTick(function() on_submit(name) end)
            end,
        }
        UIManager:show(keyboard)
    end

    local function showMoveMenu()
        local position, total = selected_app and appdock:getPinnedPosition(selected_app.id)
        if not position then return end
        -- ButtonDialog does not support stacking another modal reliably. Close
        -- the app menu first, then open the move menu on the next UI cycle.
        UIManager:close(dialog)
        UIManager:nextTick(function()
            local move_dialog
            local function move(delta)
                appdock:movePinned(selected_app.id, delta)
                UIManager:close(move_dialog)
                UIManager:nextTick(function()
                    self.selected_app = selected_app
                    self:showDialog()
                end)
            end
            move_dialog = ButtonDialog:new{
                title = string.format(_("Move %s (%d/%d)"), selected_app.title, position, total),
                buttons = {
                    { { text = _("Move up"), enabled = position > 1, callback = function() move(-1) end },
                      { text = _("Move down"), enabled = position < total, callback = function() move(1) end } },
                    { { text = _("Move to first"), enabled = position > 1, callback = function() move(-(position - 1)) end },
                      { text = _("Move to last"), enabled = position < total, callback = function() move(total - position) end } },
                    { { text = _("Done"), callback = function()
                        UIManager:close(move_dialog)
                        UIManager:nextTick(function()
                            self.selected_app = selected_app
                            self:showDialog()
                        end)
                    end } },
                },
            }
            attachRecentSwipe(move_dialog)
            UIManager:show(move_dialog)
        end)
    end

    local function showGroupMembersMenu(group_id, selected_members)
        UIManager:close(dialog)
        UIManager:nextTick(function()
            local group = appdock:getAppGroup(group_id)
            if not group then
                UIManager:show(InfoMessage:new{ text = _("This app group no longer exists.") })
                return
            end
            local members, selected = {}, {}
            for _, app_id in ipairs(selected_members or group.apps) do
                if not selected[app_id] then members[#members + 1], selected[app_id] = app_id, true end
            end
            local member_dialog
            local function reopen()
                UIManager:close(member_dialog)
                UIManager:nextTick(function() showGroupMembersMenu(group_id, members) end)
            end
            local function toggle(app_id)
                if selected[app_id] then
                    selected[app_id] = nil
                    for index, member_id in ipairs(members) do
                        if member_id == app_id then table.remove(members, index); break end
                    end
                else
                    selected[app_id] = true
                    members[#members + 1] = app_id
                end
                reopen()
            end
            local buttons = {}
            table.insert(buttons, { { text = string.format(_("Apps in %s"), group.title), enabled = false } })
            local catalog = type(appdock.getVisibleAppCatalog) == "function" and appdock:getVisibleAppCatalog() or appdock:getAppCatalog()
            local apps = {}
            for _, app in pairs(catalog) do apps[#apps + 1] = app end
            table.sort(apps, function(left, right) return left.title:lower() < right.title:lower() end)
            for app_index, app in ipairs(apps) do
                local verb = selected[app.id] and _("Remove") or _("Add")
                table.insert(buttons, { { text = string.format("%s: %s", verb, app.title), callback = function() toggle(app.id) end } })
            end
            table.insert(buttons, { { text = string.format(_("Save group (%d apps)"), #members), enabled = #members >= 2, callback = function()
                if appdock:setAppGroupMembers(group_id, members) then
                    UIManager:close(member_dialog)
                    UIManager:nextTick(function()
                        self.selected_app = nil
                        self:showDialog()
                    end)
                end
            end } })
            table.insert(buttons, { { text = _("Cancel"), callback = function()
                UIManager:close(member_dialog)
                UIManager:nextTick(function() self:showDialog() end)
            end } })
            member_dialog = ButtonDialog:new{
                title = group.title,
                buttons = buttons,
                rows_per_page = { 5, 6, 7 },
            }
            attachRecentSwipe(member_dialog)
            UIManager:show(member_dialog)
        end)
    end

    local function showCreateGroupMenu(selected_members)
        UIManager:nextTick(function()
            local members, selected = {}, {}
            for _, app_id in ipairs(selected_members or {}) do
                if not selected[app_id] then members[#members + 1], selected[app_id] = app_id, true end
            end
            local direct_apps = {}
            for _, app in ipairs(appdock:getPinnedApps()) do
                if not app.is_group then direct_apps[#direct_apps + 1] = app end
            end
            if #direct_apps < 2 then
                UIManager:show(InfoMessage:new{ text = _("Add at least two individual apps to the homescreen before creating a group.") })
                return
            end
            local create_dialog
            local function reopen()
                UIManager:close(create_dialog)
                UIManager:nextTick(function() showCreateGroupMenu(members) end)
            end
            local function toggle(app_id)
                if selected[app_id] then
                    selected[app_id] = nil
                    for index, member_id in ipairs(members) do
                        if member_id == app_id then table.remove(members, index); break end
                    end
                else
                    selected[app_id] = true
                    members[#members + 1] = app_id
                end
                reopen()
            end
            local buttons = { { { text = _("Select two or more apps"), enabled = false } } }
            for app_index, app in ipairs(direct_apps) do
                local verb = selected[app.id] and _("Remove") or _("Add")
                table.insert(buttons, { { text = string.format("%s: %s", verb, app.title), callback = function() toggle(app.id) end } })
            end
            table.insert(buttons, { { text = string.format(_("Create app group (%d apps)"), #members), enabled = #members >= 2, callback = function()
                local ok, group_id = appdock:createAppGroup(_("App group"), members)
                if ok then
                    UIManager:close(create_dialog)
                    UIManager:nextTick(function()
                        self.selected_app = { id = group_id, group_id = group_id, title = _("App group"), is_group = true }
                        self:showDialog()
                    end)
                end
            end } })
            table.insert(buttons, { { text = _("Cancel"), callback = function()
                UIManager:close(create_dialog)
                UIManager:nextTick(function() self:showDialog() end)
            end } })
            create_dialog = ButtonDialog:new{
                title = _("Create app group"),
                buttons = buttons,
                rows_per_page = { 5, 6, 7 },
            }
            attachRecentSwipe(create_dialog)
            UIManager:show(create_dialog)
        end)
    end

    if selected_app and selected_app.is_group and appdock:isAppGroup(selected_app.group_id or selected_app.id) then
        local group_id = selected_app.group_id or selected_app.id
        local group = appdock:getAppGroup(group_id)
        table.insert(buttons, { { text = string.format(_("App group: %s"), group.title), enabled = false } })
        table.insert(buttons, { { text = _("Manage group apps"), callback = function() showGroupMembersMenu(group_id) end } })
        table.insert(buttons, { { text = _("Rename group"), callback = function()
            UIManager:close(dialog)
            UIManager:nextTick(function()
                showNameEditor(_("Rename app group"), group.title, function(name)
                    appdock:renameAppGroup(group_id, name)
                    self.selected_app = nil
                    self:showDialog()
                end)
            end)
        end } })
        table.insert(buttons, { { text = _("Move group"), callback = showMoveMenu } })
        table.insert(buttons, { { text = _("Ungroup apps"), callback = function()
            appdock:ungroupAppGroup(group_id)
            closeAndShowHome()
        end } })
        table.insert(buttons, { { text = _("Done"), callback = closeAndShowHome } })
        dialog = ButtonDialog:new{
            title = _("Manage app group"),
            buttons = buttons,
        }
        attachRecentSwipe(dialog)
        UIManager:show(dialog)
        return
    end

    if selected_app and selected_app.id and appdock:isPinned(selected_app.id) then
        table.insert(buttons, { { text = string.format(_("Selected app: %s"), selected_app.title), enabled = false } })
        table.insert(buttons, { { text = _("Edit homescreen"), callback = function()
            UIManager:close(dialog)
            UIManager:nextTick(function()
                if self.parent_home and type(self.parent_home.beginLayoutEdit) == "function" then
                    self.parent_home:beginLayoutEdit(selected_app.id)
                end
            end)
        end } })
        table.insert(buttons, { { text = _("Move app"), callback = showMoveMenu } })
        table.insert(buttons, { { text = _("Remove from homescreen"), callback = function()
            appdock:togglePinned(selected_app.id)
            closeAndShowHome()
        end } })
        table.insert(buttons, { { text = _("Add another app"), callback = function()
            self.selected_app = nil
            refresh()
        end } })
        table.insert(buttons, { { text = _("Done"), callback = closeAndShowHome } })
        dialog = ButtonDialog:new{
            title = _("Manage app"),
            buttons = buttons,
        }
        attachRecentSwipe(dialog)
        UIManager:show(dialog)
        return
    end

    if self.start_group then
        self.start_group = nil
        showCreateGroupMenu()
        return
    end
    -- without a selected group the grid editor replaces the old button list
    do return self:showGrid() end

    table.insert(buttons, { { text = _("Widgets"), enabled = false } })
    local widgets = {
        { id = "clock", title = _("Clock in status bar") },
        { id = "status", title = _("Reading stats card") },
        { id = "reading_hint", title = _("Current book card") },
    }
    for _, widget in ipairs(widgets) do
        table.insert(buttons, { { text = string.format("%s: %s", stateLabel(appdock.settings.widgets[widget.id]), widget.title), callback = function()
            appdock:toggleWidget(widget.id)
            refresh()
        end } })
    end

    table.insert(buttons, { { text = _("Store widgets"), enabled = false } })
    for _, widget in ipairs(appdock:getStoreWidgets()) do
        table.insert(buttons, { { text = string.format("%s: %s", stateLabel(appdock:isStoreWidgetEnabled(widget.widget_id)), widget.title), callback = function()
            appdock:toggleStoreWidget(widget.widget_id)
            refresh()
        end } })
    end

    table.insert(buttons, { { text = _("App groups"), enabled = false } })
    table.insert(buttons, { { text = _("Create app group"), callback = function()
        -- Close this manager dialog once. The selection menu reopens itself
        -- after each toggle and must not close this already-dismissed parent.
        UIManager:close(dialog)
        UIManager:nextTick(function() showCreateGroupMenu() end)
    end } })
    for app_index, app in ipairs(appdock:getPinnedApps()) do
        if app.is_group then
            table.insert(buttons, { { text = string.format(_("Manage group: %s"), app.title), callback = function()
                self.selected_app = app
                refresh()
            end } })
        end
    end

    table.insert(buttons, { { text = _("Apps — tap to add or remove"), enabled = false } })
    local catalog = type(appdock.getVisibleAppCatalog) == "function" and appdock:getVisibleAppCatalog() or appdock:getAppCatalog()
    local apps = {}
    for _, app in pairs(catalog) do table.insert(apps, app) end
    table.sort(apps, function(left, right) return left.title:lower() < right.title:lower() end)
    for _, app in ipairs(apps) do
        table.insert(buttons, { { text = string.format("%s: %s", stateLabel(appdock:isPinned(app.id)), app.title), callback = function()
            appdock:togglePinned(app.id)
            refresh()
        end } })
    end

    table.insert(buttons, { { text = _("Close"), callback = function() UIManager:close(dialog) end } })
    dialog = ButtonDialog:new{
        title = _("Manage AppDock"),
        buttons = buttons,
        rows_per_page = { 5, 6, 7 },
    }
    attachRecentSwipe(dialog)
    UIManager:show(dialog)
end

return AppDockManager
