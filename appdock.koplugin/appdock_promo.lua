--[[--
Offers DockLauncher (the standalone AppDock) to people who run AppDock as a
KOReader plugin, and optionally Lollipop on colour Kobos.
Only on Kobo, never inside DockLauncher, answered at most once.
--]]--
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Rotation = require("appdock_rotation")
local Screen = Device.screen

local HERE = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local ONBOARD = "/mnt/onboard"
local DL_DIR = ONBOARD .. "/.adds/docklauncher"
local DL_URL = "https://github.com/arduinodude456/appdock/releases/latest/download/docklauncher.zip"
local LP_URL = "https://github.com/arduinodude456/lollipop/releases/latest/download/KoboRoot.tgz"
local LP_PHOTO_URL = "https://github.com/user-attachments/assets/9688f930-557a-403f-8d9e-a8d90529f467"
local DONE_KEY = "appdock_docklauncher_promo_done"
local DELAY = 6

local STRINGS = {
    en = {
        title = "Your AppDock is not up to date",
        text = "You are using AppDock as a KOReader plugin.\nAppDock 10 is also available as a program.\nIt would be 1.8-2.5 times faster, and some screens would look better.\nSome features of AppDock or DApps are also not supported by KOReader.\nWould you like to install DockLauncher? It is added to NickelMenu automatically.",
        yes = "Yes", no = "No",
        lp_title = "Launcher",
        lp_text = "You are probably using NickelMenu.\nInstead of NickelMenu you can also install Lollipop Launcher.",
        lp_ask = "Would you like to do that?",
        loading = "Downloading %s…\nThis can take a few minutes.",
        unpacking = "Installing DockLauncher…",
        dl_ok = "DockLauncher is installed. Exit KOReader and start it from NickelMenu.",
        no_nm = "NickelMenu was not found. The menu entry appears once NickelMenu is installed.",
        lp_ok = "Lollipop is ready. Restart your reader to install it.",
        lp_exists = "Another KoboRoot.tgz is already waiting. Restart your reader first.",
        failed = "Installation failed: %s",
    },
    de = {
        title = "Ihr AppDock ist nicht aktuell",
        text = "Sie nutzen AppDock als KOReader-Plugin.\nAppDock 10 ist auch als Programm verfügbar.\nEs wäre 1.8-2.5 mal schneller, und einige Benutzeroberflächen sähen besser aus.\nAuch ein paar Funktionen von AppDock oder DApps werden von KOReader nicht unterstützt.\nMöchten Sie DockLauncher installieren? Es wird automatisch zu NickelMenu hinzugefügt.",
        yes = "Ja", no = "Nein",
        lp_title = "Launcher",
        lp_text = "Sie verwenden vermutlich NickelMenu.\nStatt NickelMenu können Sie auch Lollipop Launcher installieren.",
        lp_ask = "Möchten Sie das tun?",
        loading = "%s wird heruntergeladen…\nDas kann ein paar Minuten dauern.",
        unpacking = "DockLauncher wird installiert…",
        dl_ok = "DockLauncher ist installiert. Beenden Sie KOReader und starten Sie es über NickelMenu.",
        no_nm = "NickelMenu wurde nicht gefunden. Der Menüeintrag erscheint, sobald NickelMenu installiert ist.",
        lp_ok = "Lollipop ist bereit. Starten Sie den eReader neu, um es zu installieren.",
        lp_exists = "Es wartet bereits eine andere KoboRoot.tgz. Starten Sie zuerst den eReader neu.",
        failed = "Installation fehlgeschlagen: %s",
    },
}

local Promo = {}

local function exists(path)
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end

local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

local function run(cmd)
    local r = os.execute(cmd)
    return r == true or r == 0
end

local function info(text)
    local Dialogs = require("appdock_dialogs")
    local msg = Dialogs.InfoMessage:new{ text = text }
    UIManager:show(msg)
    return msg
end

local function online(fn)
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr.runWhenOnline then NetworkMgr:runWhenOnline(fn) else fn() end
end

-- GitHub answers with redirects, so follow them by hand.
local function request(url, method, path, block, total)
    local https = require("ssl.https")
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local url_lib = require("socket.url")
    for _ = 1, 6 do
        local file = path and io.open(path, "wb")
        if path and not file then return false, "write" end
        socketutil:set_timeout(block or 30, total or 900)
        local ok, res, code, headers = pcall(https.request, {
            url = url, method = method, redirect = false,
            headers = { ["User-Agent"] = "AppDock" },
            sink = file and ltn12.sink.file(file) or ltn12.sink.null(),
        })
        socketutil:reset_timeout()
        -- ltn12 closes the file on success; closing twice is harmless here.
        if file then pcall(file.close, file) end
        if not ok or not res then return false, tostring(ok and code or res) end
        if code == 200 then return true, code end
        if (code == 301 or code == 302 or code == 303 or code == 307) and headers and headers.location then
            url = url_lib.absolute(url, headers.location)
        else
            return false, code
        end
    end
    return false, "redirects"
end

local function download(url, path)
    local part = path .. ".part"
    os.remove(part)
    local ok, err = request(url, "GET", part)
    if ok then ok, err = os.rename(part, path) end
    if not ok then os.remove(part) end
    return ok, err
end

local function installDockLauncher()
    local stage = ONBOARD .. "/.adds/.docklauncher_tmp"
    local zip = stage .. "/docklauncher.zip"
    run("rm -rf " .. q(stage))
    if not run("mkdir -p " .. q(stage)) then return false, "mkdir" end
    local ok, err = download(DL_URL, zip)
    if ok then
        ok = run("unzip -oq " .. q(zip) .. " -d " .. q(stage))
        err = "unzip"
    end
    if ok then
        ok = exists(stage .. "/docklauncher/koreader.sh") and exists(stage .. "/docklauncher/reader.lua")
        err = "incomplete archive"
    end
    -- Never overwrite an installation that appeared in the meantime.
    if ok then
        ok = not exists(DL_DIR .. "/koreader.sh") and run("mv " .. q(stage .. "/docklauncher") .. " " .. q(DL_DIR))
        err = "move"
    end
    run("rm -rf " .. q(stage))
    return ok, err
end

local function addNickelMenu()
    local dir = ONBOARD .. "/.adds/nm"
    local had = run("test -d " .. q(dir))
    run("mkdir -p " .. q(dir))
    local f = io.open(dir .. "/docklauncher", "w")
    if not f then return had, false end
    f:write("menu_item:main:DockLauncher:cmd_spawn:quiet:exec " .. DL_DIR .. "/koreader.sh\n")
    f:close()
    return had, true
end

-- Makes DockLauncher show up in Lollipop's app list.
local function addToLollipop()
    local dir = ONBOARD .. "/.lollipop/launcher"
    run("mkdir -p " .. q(dir))
    local path = dir .. "/apps.tsv"
    local old = ""
    local f = io.open(path, "r")
    if f then old = f:read("*a") or ""; f:close() end
    if old:find(DL_DIR .. "/koreader.sh", 1, true) then return end
    if old ~= "" and old:sub(-1) ~= "\n" then old = old .. "\n" end
    f = io.open(path, "w")
    if f then f:write(old .. "DockLauncher\t" .. DL_DIR .. "/koreader.sh\n"); f:close() end
end

local function installLollipop(lang)
    local s = STRINGS[lang]
    local target = ONBOARD .. "/.kobo/KoboRoot.tgz"
    if exists(target) then info(s.lp_exists); return end
    local msg = info(s.loading:format("Lollipop"))
    UIManager:forceRePaint()
    local tmp = ONBOARD .. "/.adds/lollipop_KoboRoot.tmp"
    local ok, err = download(LP_URL, tmp)
    if ok then ok = run("gzip -t " .. q(tmp)); err = "corrupt download" end
    if ok then ok, err = os.rename(tmp, target) end
    os.remove(tmp)
    UIManager:close(msg)
    if not ok then info(s.failed:format(tostring(err))); return end
    addToLollipop()
    if UIManager.askForReboot then UIManager:askForReboot(s.lp_ok) else info(s.lp_ok) end
end

-- Card screen in the style of the setup assistant.
local Card = InputContainer:extend{ covers_fullscreen = true }

function Card:init()
    self.ges_events = { TapCard = { GestureRange:new{ ges = "tap", range = Screen:getSize() } } }
    if Device:hasKeys() and Device.input.group.Back then
        self.key_events = { Close = { Device.input.group.Back } }
    end
    self:build()
end

function Card:build()
    local function px(n) return Screen:scaleBySize(n) end
    local W, H = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
    local cw = math.min(W - px(48), px(520))
    local cx = math.floor((W - cw) / 2)
    local accent = Blitbuffer.ColorRGB32 and Blitbuffer.ColorRGB32(26, 115, 232, 255) or Blitbuffer.COLOR_BLACK
    local layers = { dimen = self.dimen:copy() }
    self.hits = {}
    local function add(w, x, y) w.overlap_offset = { x, y }; layers[#layers + 1] = w; return w:getSize().h end
    local function para(text, y, size, bold)
        return add(TextBoxWidget:new{ text = text, face = Font:getFace(bold and "cfont" or "smallinfofont", size),
            bold = bold, width = cw, alignment = "center" }, cx, y)
    end
    local bh = px(46)
    local by = H - bh - px(24)

    local y = px(20)
    y = y + para("!", y, 36, true)
    y = y + para(self.title, y, 24, true) + px(12)
    if self.image and exists(self.image) then
        local ih = math.floor(H * .28)
        local ok, img = pcall(function()
            local w = ImageWidget:new{ file = self.image, width = cw, height = ih, scale_factor = 0 }
            w:getSize()
            return w
        end)
        if ok then add(img, cx, y); y = y + ih + px(12) end
    end
    y = y + para(self.text, y, 17) + px(10)
    if self.question then para(self.question, y, 18, true) end

    local bw = math.floor((cw - px(16)) / 2)
    local function pill(label, x, fill, fg, fn)
        add(FrameContainer:new{ width = bw, height = bh, padding = 0, margin = 0, bordersize = px(1),
            radius = math.floor(bh / 2), background = fill,
            CenterContainer:new{ dimen = Geom:new{ w = bw - px(2), h = bh - px(2) },
                TextWidget:new{ text = label, face = Font:getFace("cfont", 18), bold = true, fgcolor = fg } } }, x, by)
        self.hits[#self.hits + 1] = { x = x, y = by, w = bw, h = bh, fn = fn }
    end
    pill(self.no_label, cx, Blitbuffer.COLOR_WHITE, Blitbuffer.COLOR_BLACK, function() self:answer(false) end)
    pill(self.yes_label, cx + cw - bw, accent, Blitbuffer.COLOR_WHITE, function() self:answer(true) end)

    self[1] = FrameContainer:new{ width = W, height = H, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, OverlapGroup:new(layers) }
end

function Card:answer(yes)
    UIManager:close(self, "full")
    UIManager:nextTick(function() self.callback(yes) end)
end

function Card:onTapCard(_, ges)
    for _, h in ipairs(self.hits) do
        if ges.pos.x >= h.x and ges.pos.x < h.x + h.w and ges.pos.y >= h.y and ges.pos.y < h.y + h.h then
            h.fn(); break
        end
    end
    return true
end

-- Back only closes the card; it will be offered again next start.
function Card:onClose() UIManager:close(self, "full"); return true end

Rotation.attach(Card, { relayout = function(self) self:build() end })

local function colourKobo()
    return Device.model == "Kobo_monza" or Device.model == "Kobo_spaColour"
end

local function askLollipop(lang)
    local s = STRINGS[lang]
    online(function()
        local photo = HERE .. "assets/setup/lollipop.jpg"
        if not exists(photo) then pcall(download, LP_PHOTO_URL, photo) end
        UIManager:show(Card:new{ title = s.lp_title, text = s.lp_text, question = s.lp_ask,
            image = photo, yes_label = s.yes, no_label = s.no,
            callback = function(yes) if yes then installLollipop(lang) end end }, "full")
    end)
end

local function install(lang)
    local s = STRINGS[lang]
    online(function()
        local msg = info(s.loading:format("DockLauncher"))
        UIManager:forceRePaint()
        local ok, err = installDockLauncher()
        UIManager:close(msg)
        if not ok then info(s.failed:format(tostring(err))); return end
        G_reader_settings:saveSetting(DONE_KEY, true)
        G_reader_settings:flush()
        local had_nm, written = addNickelMenu()
        if colourKobo() then askLollipop(lang) end
        local text = s.dl_ok
        if not had_nm or not written then text = text .. "\n\n" .. s.no_nm end
        info(text)
    end)
end

function Promo.show(appdock)
    local lang = appdock.settings.language == "de" and "de" or "en"
    local s = STRINGS[lang]
    UIManager:show(Card:new{ title = s.title, text = s.text, image = HERE .. "assets/setup/docklauncher.png",
        yes_label = s.yes, no_label = s.no,
        callback = function(yes)
            if yes then
                install(lang)
            else
                G_reader_settings:saveSetting(DONE_KEY, true)
                G_reader_settings:flush()
            end
        end }, "full")
end

local function eligible(appdock)
    local ui = appdock.ui
    return Device:isKobo()
        and not (ui and (ui.is_dock_host or ui.document))
        and not appdock._exited and not appdock._setup_open
        and not G_reader_settings:isTrue(DONE_KEY)
        and not exists(DL_DIR .. "/koreader.sh")
end

-- Called whenever the homescreen is shown; acts once per KOReader session.
function Promo.schedule(appdock)
    if Promo._scheduled or not eligible(appdock) then return end
    Promo._scheduled = true
    UIManager:nextTick(function()
        local home = UIManager:getTopmostVisibleWidget()
        local tries = 0
        local function attempt()
            if not eligible(appdock) then return end
            if UIManager:getTopmostVisibleWidget() ~= home then
                -- Something else is on screen: try again a little later.
                tries = tries + 1
                if tries < 10 then UIManager:scheduleIn(DELAY, attempt) else Promo._scheduled = false end
                return
            end
            local ok, NetworkMgr = pcall(require, "ui/network/manager")
            if ok and NetworkMgr.isOnline and NetworkMgr:isOnline() then
                -- Stay quiet while the release has no docklauncher.zip yet.
                local _, code = request(DL_URL, "HEAD", nil, 3, 5)
                if code == 404 then return end
            end
            Promo.show(appdock)
        end
        UIManager:scheduleIn(DELAY, attempt)
    end)
end

return Promo
