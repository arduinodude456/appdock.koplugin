--[[--
AppDock Lemmy: a read-only client for Lemmy (formerly the Reddit DApp; the file
and DApp id keep their old names so pinned icons keep working).

Reddit closed anonymous access, so the public Lemmy API (/api/v3, no login or
key) is used. Its answers are converted into the listing shape the views use.
State lives in instance.reddit; options in <settings>/appdock_reddit.lua.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local AppDockDialogs = require("appdock_dialogs")
local AppDockKeyboard = require("appdock_keyboard")
local Async = require("appdock_async")
local logger = require("logger")
local util = require("util")

local InputDialog = AppDockDialogs.InputDialog
local ButtonDialog = AppDockDialogs.ButtonDialog
local Screen = Device.screen

local Reddit = {}
Reddit.__index = Reddit

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local function scale(value) return Screen:scaleBySize(value) end

local function isGerman()
    local ok, language = pcall(function() return G_reader_settings:readSetting("language") end)
    return ok and type(language) == "string" and language:sub(1, 2) == "de"
end
local function T(de, en) return isGerman() and de or en end

local function color(r, g, b, grayscale)
    if Screen:isColorEnabled() then return Blitbuffer.ColorRGB32(r, g, b, 0xFF) end
    return grayscale
end

local PALETTE = {
    background = color(250, 248, 255, Blitbuffer.COLOR_WHITE),
    surface = color(242, 240, 247, Blitbuffer.COLOR_LIGHT_GRAY),
    primary = color(214, 227, 255, Blitbuffer.COLOR_GRAY_8),
    on_primary = color(23, 59, 111, Blitbuffer.COLOR_DARK_GRAY),
    on_surface = color(31, 29, 36, Blitbuffer.COLOR_BLACK),
    on_variant = color(76, 73, 84, Blitbuffer.COLOR_DARK_GRAY),
    outline = color(121, 117, 128, Blitbuffer.COLOR_GRAY),
}

local INSTANCE = "lemmy.world"
local BASE = "https://" .. INSTANCE
local USER_AGENT = "AppDockLemmy/1.0 (e-reader client)"
local MAX_JSON_BYTES = 3 * 1024 * 1024
local MAX_IMAGE_BYTES = 1536 * 1024
local FEED_LIMIT = 40
local MAX_COMMENTS = 90
local MAX_COMMENT_DEPTH = 4

local DEFAULT_FAVORITES = { "asklemmy", "world", "todayilearned", "books", "technology", "ich_iel@feddit.org", "dach@feddit.org", "linux@lemmy.ml" }
local SORTS = {
    { id = "hot", t = nil, de = "Hot", en = "Hot" },
    { id = "new", t = nil, de = "Neu", en = "New" },
    { id = "rising", t = nil, de = "Aktiv", en = "Active" },
    { id = "top", t = "day", de = "Top (Tag)", en = "Top (day)" },
    { id = "top", t = "week", de = "Top (Woche)", en = "Top (week)" },
    { id = "top", t = "month", de = "Top (Monat)", en = "Top (month)" },
    { id = "top", t = "year", de = "Top (Jahr)", en = "Top (year)" },
    { id = "top", t = "all", de = "Top (Alle)", en = "Top (all time)" },
}

local function escapeHtml(value)
    return (tostring(value or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

local function urlEncode(value)
    return (tostring(value or ""):gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function isString(value) return type(value) == "string" and value ~= "" end

local function formatCount(n)
    n = tonumber(n) or 0
    if n >= 1000000 then return string.format("%.1fM", n / 1000000) end
    if n >= 10000 then return string.format("%dk", math.floor(n / 1000)) end
    if n >= 1000 then return string.format("%.1fk", n / 1000) end
    return tostring(math.floor(n))
end

local function ago(ts)
    ts = tonumber(ts)
    if not ts then return "" end
    local d = math.max(0, os.time() - ts)
    if d < 3600 then return T(string.format("vor %d Min.", math.max(1, math.floor(d / 60))), string.format("%dm ago", math.max(1, math.floor(d / 60)))) end
    if d < 86400 then return T(string.format("vor %d Std.", math.floor(d / 3600)), string.format("%dh ago", math.floor(d / 3600))) end
    if d < 86400 * 30 then return T(string.format("vor %d Tg.", math.floor(d / 86400)), string.format("%dd ago", math.floor(d / 86400))) end
    if d < 86400 * 365 then return T(string.format("vor %d Mon.", math.floor(d / 86400 / 30)), string.format("%dmo ago", math.floor(d / 86400 / 30))) end
    return T(string.format("vor %d J.", math.floor(d / 86400 / 365)), string.format("%dy ago", math.floor(d / 86400 / 365)))
end

-- rapidjson marks null with a userdata value; the rest of this file expects nil.
local function dropNulls(value)
    for key, item in pairs(value) do
        if type(item) == "table" then dropNulls(item)
        elseif type(item) == "userdata" or type(item) == "function" then value[key] = nil end
    end
    return value
end

local function decodeJson(body)
    local decoders = {}
    -- KOReader's "json" (LuaJSON): decode is a callable table with a "simple"
    -- preset that turns null into nil.
    local ok_json, json = pcall(require, "json")
    if ok_json and type(json) == "table" and json.decode then
        decoders[#decoders + 1] = function()
            if type(json.decode) == "table" then return json.decode(body, json.decode.simple) end
            return json.decode(body)
        end
    end
    for _i, name in ipairs({ "rapidjson", "dkjson", "cjson" }) do
        local ok_mod, mod = pcall(require, name)
        if ok_mod and type(mod) == "table" and type(mod.decode) == "function" then
            decoders[#decoders + 1] = function() return mod.decode(body) end
        end
    end
    if #decoders == 0 then return nil, T("JSON-Unterstützung fehlt.", "JSON support is unavailable.") end
    for _i, decode in ipairs(decoders) do
        local ok, decoded = pcall(decode)
        if ok and type(decoded) == "table" then return dropNulls(decoded) end
    end
    local start = tostring(body):sub(1, 80):gsub("%s+", " ")
    return nil, T("Lemmy hat ungültige Daten geliefert: ", "Lemmy returned invalid data: ") .. start
end

local function sanitizeSubreddit(value)
    value = tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local url_host, url_name = value:match("^https?://([%w%.%-]+)/c/([%w_@%.%-]+)")
    if url_name then value = url_name:find("@") and url_name or (url_name .. "@" .. url_host) end
    value = value:gsub("^!", ""):gsub("^/?c/", ""):gsub("@" .. INSTANCE:gsub("%.", "%%.") .. "$", "")
    if value == "" then return "" end
    if #value > 90 or not (value:match("^[%w_]+$") or value:match("^[%w_]+@[%w%.%-]+$")) then return nil end
    return value
end

---------------------------------------------------------------------------
-- Storage
---------------------------------------------------------------------------
local store
local function openStore()
    if store then return store end
    local LuaSettings = require("luasettings")
    store = LuaSettings:open(DataStorage:getSettingsDir() .. "/appdock_reddit.lua")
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

local function favorites()
    local list = setting("lemmy_favorites", nil)
    if type(list) ~= "table" then list = {} for _i, v in ipairs(DEFAULT_FAVORITES) do list[#list + 1] = v end end
    return list
end

local function isFavorite(name)
    for _i, v in ipairs(favorites()) do if v:lower() == tostring(name):lower() then return true end end
    return false
end

local function toggleFavorite(name)
    local list, out, found = favorites(), {}, false
    for _i, v in ipairs(list) do
        if v:lower() == name:lower() then found = true else out[#out + 1] = v end
    end
    if not found then out[#out + 1] = name end
    saveSetting("lemmy_favorites", out)
    return not found
end

---------------------------------------------------------------------------
-- Network (runs inside Async coroutines)
---------------------------------------------------------------------------
local function request(path)
    local code, body = Async.http{
        url = BASE .. path,
        headers = { ["user-agent"] = USER_AGENT, ["accept"] = "application/json" },
        max_bytes = MAX_JSON_BYTES, connect_timeout = 15, max_time = 40,
    }
    if code == 200 and type(body) == "string" then return decodeJson(body) end
    if type(code) ~= "number" then
        return nil, T("Keine Verbindung zu Lemmy. WLAN prüfen.", "Cannot reach Lemmy. Check Wi-Fi.")
    end
    if code == 404 or code == 400 then
        return nil, T("Community oder Beitrag nicht gefunden", "Community or post not found") .. " (HTTP " .. code .. ")."
    end
    return nil, T("Lemmy-Fehler", "Lemmy error") .. " (HTTP " .. code .. ")."
end

-- "2026-08-01T20:40:59.5Z" (UTC) to a Unix time.
local function parseTime(value)
    local y, mo, d, h, mi, s = tostring(value or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
    if not y then return nil end
    local now = os.time()
    local offset = os.difftime(now, os.time(os.date("!*t", now)))
    return os.time{ year = y, month = mo, day = d, hour = h, min = mi, sec = s } + offset
end

local function markdownHtml(value)
    local html = escapeHtml(value):gsub("!%[.-%]%((.-)%)", "%1")
        :gsub("%[(.-)%]%((https?://[^%s%)]+)%)", '<a href="%2">%1</a>')
        :gsub("%*%*(.-)%*%*", "<b>%1</b>"):gsub("\n\n+", "</p><p>"):gsub("\n", "<br />")
    return "<p>" .. html .. "</p>"
end

local function convertPost(view)
    if type(view) ~= "table" or type(view.post) ~= "table" then return nil end
    local p, community, counts = view.post, view.community or {}, view.counts or {}
    local host = tostring(community.actor_id or ""):match("^https?://([^/]+)")
    local name = tostring(community.name or "")
    if host and host ~= INSTANCE then name = name .. "@" .. host end
    local url = isString(p.url) and p.url or nil
    local ext = url and url:lower():gsub("[?#].*$", ""):match("%.(%a+)$")
    local is_image = ext == "jpg" or ext == "jpeg" or ext == "png" or ext == "webp"
    local image = isString(p.thumbnail_url) and p.thumbnail_url or (is_image and url) or nil
    return {
        id = tostring(p.id), title = p.name, subreddit = name,
        author = view.creator and view.creator.name, score = counts.score,
        num_comments = counts.comments, created_utc = parseTime(p.published),
        over_18 = p.nsfw == true or community.nsfw == true,
        stickied = p.featured_community == true,
        url = url or (BASE .. "/post/" .. tostring(p.id)), is_self = url == nil,
        domain = url and url:match("^https?://([^/]+)"),
        selftext_html = isString(p.body) and markdownHtml(p.body) or nil,
        preview = image and { images = { { source = { url = image } } } } or nil,
        permalink = "/post/" .. tostring(p.id),
    }
end

local function fetchFeed(path, page)
    local data, err = request(path)
    if not data then return nil, err end
    local children = {}
    for _i, view in ipairs(type(data.posts) == "table" and data.posts or {}) do
        local post = convertPost(view)
        if post then children[#children + 1] = { kind = "t3", data = post } end
    end
    return { data = { children = children, after = #children >= FEED_LIMIT and tostring(page + 1) or nil } }
end

-- Lemmy returns a flat comment list; `path` ("0.12.34") gives the tree.
local function commentTree(list)
    local nodes, roots = {}, {}
    for _i, view in ipairs(list) do
        local c = view.comment
        if type(c) == "table" then
            local text = (c.deleted or c.removed) and "[removed]" or c.content
            nodes[tostring(c.id)] = { kind = "t1", path = tostring(c.path), data = {
                author = view.creator and view.creator.name, score = view.counts and view.counts.score,
                created_utc = parseTime(c.published), body_html = markdownHtml(text),
            } }
        end
    end
    for _i, view in ipairs(list) do
        local node = view.comment and nodes[tostring(view.comment.id)]
        if node then
            local parent_id = node.path:match("(%d+)%.%d+$")
            local parent = parent_id and nodes[parent_id]
            if parent then
                parent.data.replies = parent.data.replies or { data = { children = {} } }
                table.insert(parent.data.replies.data.children, node)
            else
                roots[#roots + 1] = node
            end
        end
    end
    return roots
end

local function fetchComments(id)
    local data, err = request("/api/v3/comment/list?type_=All&sort=Top&max_depth=" .. MAX_COMMENT_DEPTH .. "&post_id=" .. urlEncode(id))
    if not data then return nil, err end
    return commentTree(type(data.comments) == "table" and data.comments or {})
end

local function feedPath(st, after)
    local q = { "limit=" .. FEED_LIMIT, "page=" .. (tonumber(after) or 1) }
    if st.sub == "local" then
        q[#q + 1] = st.mode == "search" and "listing_type=Local" or "type_=Local"
    elseif st.sub ~= "" and st.sub ~= "all" then
        q[#q + 1] = "community_name=" .. urlEncode(st.sub)
        if st.mode ~= "search" then q[#q + 1] = "type_=All" end
    elseif st.mode ~= "search" then
        q[#q + 1] = "type_=All"
    end
    local path
    if st.mode == "search" then
        path = "/api/v3/search"
        q[#q + 1] = "type_=Posts"
        q[#q + 1] = "sort=TopAll"
        q[#q + 1] = "q=" .. urlEncode(st.query or "")
    else
        path = "/api/v3/post/list"
        local sort = ({ hot = "Hot", new = "New", rising = "Active" })[st.sort]
        if st.sort == "top" then
            sort = ({ day = "TopDay", week = "TopWeek", month = "TopMonth", year = "TopYear", all = "TopAll" })[st.t or "day"]
        end
        q[#q + 1] = "sort=" .. (sort or "Hot")
    end
    return path .. "?" .. table.concat(q, "&"), tonumber(after) or 1
end

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
function Reddit:new() return setmetatable({}, self) end

function Reddit:_state(instance, context)
    local st = instance.reddit
    if not st then
        st = {
            view = "feed", mode = "sub", sub = setting("lemmy_sub", ""), query = nil,
            sort = setting("sort", "hot"), t = setting("t", "day"),
            show_nsfw = setting("show_nsfw", false) == true,
            posts = {}, after = nil, page = 1, loading = false, error = nil, loaded = false,
            post = nil, comments_html = nil, comments_state = nil, image_name = nil,
            image_paths = {}, resource_dir = nil, feed_serial = 0, post_serial = 0,
        }
        instance.reddit = st
    end
    if context then st.context = context end
    return st
end

local function rebuild(st)
    local c = st.context
    if c and c.requestRebuild then pcall(c.requestRebuild, "ui") end
end

local function clearImages(st)
    for _i, path in ipairs(st.image_paths or {}) do pcall(os.remove, path) end
    st.image_paths = {}
    st.image_name = nil
end

function Reddit:cleanup(instance)
    if instance and instance.reddit then clearImages(instance.reddit) end
end

---------------------------------------------------------------------------
-- Loading
---------------------------------------------------------------------------
function Reddit:loadFeed(instance, append)
    local st = self:_state(instance)
    if st.loading then return end
    if append and not st.after then return end
    st.loading, st.error, st.loaded = true, nil, true
    st.feed_serial = st.feed_serial + 1
    local serial = st.feed_serial
    if not append then st.posts, st.after, st.page = {}, nil, 1 end
    rebuild(st)
    Async.spawn(function()
        local data, err = fetchFeed(feedPath(st, append and st.after or nil))
        if serial ~= st.feed_serial then return end
        st.loading = false
        if not data then
            st.error = err or T("Laden fehlgeschlagen.", "Loading failed.")
        else
            local listing = type(data.data) == "table" and data.data or {}
            local added = 0
            for _i, child in ipairs(type(listing.children) == "table" and listing.children or {}) do
                local d = type(child) == "table" and child.kind == "t3" and child.data
                if d and (st.show_nsfw or not d.over_18) then
                    st.posts[#st.posts + 1] = d
                    added = added + 1
                end
            end
            st.after = isString(listing.after) and listing.after or nil
            if append and added > 0 then st.page = st.page + 1 end
            if #st.posts == 0 then
                st.error = st.show_nsfw and T("Keine Beiträge gefunden.", "No posts found.")
                    or T("Keine Beiträge gefunden (NSFW ist ausgeblendet).", "No posts found (NSFW is hidden).")
            end
        end
        rebuild(st)
    end)
end

function Reddit:setSub(instance, sub, query)
    local st = self:_state(instance)
    st.sub = sub or ""
    st.mode = query and "search" or "sub"
    st.query = query
    st.view = "feed"
    if not query then saveSetting("lemmy_sub", st.sub) end
    self:loadFeed(instance, false)
end

local function pickImageUrl(post)
    if type(post) ~= "table" then return nil end
    local preview = type(post.preview) == "table" and post.preview.images and post.preview.images[1]
    if type(preview) == "table" then
        local best = type(preview.source) == "table" and preview.source.url
        for _i, res in ipairs(type(preview.resolutions) == "table" and preview.resolutions or {}) do
            if type(res) == "table" and isString(res.url) and (tonumber(res.width) or 0) <= 900 then best = res.url end
        end
        if isString(best) then return best end
    end
    local url = post.url_overridden_by_dest or post.url
    if isString(url) and url:lower():gsub("%?.*$", ""):match("%.[jp][pn]e?g$") then return url end
    return nil
end

local function imageExtension(content_type, url)
    local c = (content_type or ""):lower()
    if c:find("png", 1, true) then return "png" end
    if c:find("jpeg", 1, true) or c:find("jpg", 1, true) then return "jpg" end
    if c:find("gif", 1, true) then return "gif" end
    if c:find("webp", 1, true) then return "webp" end
    local suffix = tostring(url or ""):gsub("[?#].*$", ""):match("%.(%a+)$")
    if suffix then
        suffix = suffix:lower()
        if suffix == "jpeg" then return "jpg" end
        if suffix == "jpg" or suffix == "png" or suffix == "gif" or suffix == "webp" then return suffix end
    end
    return nil
end

local function renderComments(children, depth, counter)
    local out = {}
    for _i, child in ipairs(type(children) == "table" and children or {}) do
        if counter.n >= MAX_COMMENTS then break end
        local d = type(child) == "table" and child.kind == "t1" and child.data
        if d and type(d) == "table" then
            counter.n = counter.n + 1
            local body = isString(d.body_html) and d.body_html or ("<p>" .. escapeHtml(d.body) .. "</p>")
            body = body:gsub("<!%-%-.-%-%->", ""):gsub("<[sS][cC][rR][iI][pP][tT].-</[sS][cC][rR][iI][pP][tT]>", ""):gsub("<[iI][fF][rR][aA][mM][eE].-</[iI][fF][rR][aA][mM][eE]>", "")
            local head = string.format("<p><b>%s</b> · ↑ %s%s · %s</p>", escapeHtml(d.author or "?"),
                formatCount(d.score), "", escapeHtml(ago(d.created_utc)))
            out[#out + 1] = head .. body
            local replies = type(d.replies) == "table" and d.replies.data and d.replies.data.children
            if replies and depth < MAX_COMMENT_DEPTH then
                local nested = renderComments(replies, depth + 1, counter)
                if nested ~= "" then out[#out + 1] = "<blockquote>" .. nested .. "</blockquote>" end
            end
        end
    end
    return table.concat(out)
end

function Reddit:openPost(instance, post)
    local st = self:_state(instance)
    clearImages(st)
    st.view, st.post, st.comments_html, st.comments_state = "post", post, nil, "loading"
    st.post_serial = st.post_serial + 1
    local serial = st.post_serial
    rebuild(st)
    Async.spawn(function()
        local children, err = fetchComments(post.id)
        if serial ~= st.post_serial or st.post ~= post then return end
        if not children then
            st.comments_state, st.comments_html = "error", escapeHtml(err or "")
        else
            st.comments_html = renderComments(children, 1, { n = 0 })
            st.comments_state = "done"
        end
        rebuild(st)
        -- The main image comes last so the text is readable immediately.
        local image_url = pickImageUrl(post)
        if not image_url or post.is_video or post.over_18 and not st.show_nsfw then return end
        local code, body, headers = Async.http{
            url = image_url, headers = { ["user-agent"] = USER_AGENT, ["accept"] = "image/png,image/jpeg,image/webp,image/gif;q=0.8" },
            max_bytes = MAX_IMAGE_BYTES, connect_timeout = 15, max_time = 40,
        }
        if serial ~= st.post_serial or st.post ~= post then return end
        if code ~= 200 or type(body) ~= "string" or #body == 0 then return end
        local extension = imageExtension(headers and headers["content-type"], image_url)
        if not extension then return end
        local dir = DataStorage:getDataDir() .. "/cache/appdock-reddit-images"
        if not (util.makePath and util.makePath(dir)) then return end
        local name = string.format("reddit-%s-%d.%s", tostring(post.id):gsub("[^%w]", ""), os.time(), extension)
        local file = io.open(dir .. "/" .. name, "wb")
        if not file then return end
        file:write(body)
        file:close()
        table.insert(st.image_paths, dir .. "/" .. name)
        st.image_name, st.resource_dir = name, dir
        rebuild(st)
    end)
end

local function postHtml(st)
    local p = st.post or {}
    local parts = {}
    parts[#parts + 1] = "<h2>" .. escapeHtml(p.title) .. "</h2>"
    local meta = string.format("!%s · u/%s · %s · ↑ %s · %s %s", escapeHtml(p.subreddit), escapeHtml(p.author),
        escapeHtml(ago(p.created_utc)), formatCount(p.score), formatCount(p.num_comments), T("Kommentare", "comments"))
    parts[#parts + 1] = "<p><small>" .. meta .. "</small></p>"
    if isString(p.link_flair_text) then parts[#parts + 1] = "<p><i>[" .. escapeHtml(p.link_flair_text) .. "]</i></p>" end
    if st.image_name then parts[#parts + 1] = "<img src=\"" .. st.image_name .. "\" alt=\"\" />" end
    if p.over_18 then parts[#parts + 1] = "<p><b>NSFW</b></p>" end
    if isString(p.selftext_html) then
        local body = p.selftext_html:gsub("<!%-%-.-%-%->", "")
        parts[#parts + 1] = body
    elseif isString(p.selftext) then
        parts[#parts + 1] = "<p>" .. escapeHtml(p.selftext) .. "</p>"
    end
    if p.is_video then parts[#parts + 1] = "<p><i>" .. T("[Video – im Browser öffnen]", "[Video – open in browser]") .. "</i></p>" end
    if p.is_gallery then parts[#parts + 1] = "<p><i>" .. T("[Galerie – im Browser öffnen]", "[Gallery – open in browser]") .. "</i></p>" end
    local url = p.url_overridden_by_dest or p.url
    if isString(url) and not p.is_self then
        parts[#parts + 1] = "<p>→ <a href=\"" .. escapeHtml(url) .. "\">" .. escapeHtml(p.domain or url) .. "</a></p>"
    end
    parts[#parts + 1] = "<hr />"
    if st.comments_state == "loading" or not st.comments_state then
        parts[#parts + 1] = "<p><i>" .. T("Kommentare werden geladen …", "Loading comments …") .. "</i></p>"
    elseif st.comments_state == "error" then
        parts[#parts + 1] = "<p><i>" .. (st.comments_html or "") .. "</i></p>"
    elseif st.comments_html == "" then
        parts[#parts + 1] = "<p><i>" .. T("Noch keine Kommentare.", "No comments yet.") .. "</i></p>"
    else
        parts[#parts + 1] = "<h3>" .. T("Kommentare", "Comments") .. "</h3>" .. st.comments_html
    end
    return table.concat(parts)
end

local POST_CSS = [[
  html, body { margin: 0; padding: 0; font-family: sans-serif; line-height: 1.35; }
  body { color: #202020; background: #ffffff; }
  h2 { font-size: 1.3em; margin: 0.3em 0 0.3em; }
  h3 { font-size: 1.1em; margin: 0.6em 0 0.3em; border-bottom: 1px solid #777777; }
  p { margin: 0.35em 0; }
  small { color: #555555; }
  a { color: #173b6f; text-decoration: underline; }
  blockquote { margin: 0.3em 0 0.3em 0.2em; padding: 0 0 0 0.7em; border-left: 0.3em solid #888888; }
  pre, code { white-space: pre-wrap; }
  img { display: block; max-width: 100%; height: auto; margin: 0.6em auto; }
  hr { border: 0; border-top: 1px solid #888888; margin: 0.8em 0; }
  table { border-collapse: collapse; } th, td { border: 1px solid #555555; padding: 0.2em 0.3em; }
]]

---------------------------------------------------------------------------
-- Dialogs
---------------------------------------------------------------------------
function Reddit:showInput(title, hint, initial, ok_text, callback)
    local dialog
    dialog = InputDialog:new{
        title = title, input_hint = hint, input = initial or "",
        buttons = { {
            { text = T("Abbrechen", "Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = ok_text, is_enter_default = true, callback = function()
                local value = dialog:getInputText()
                UIManager:close(dialog)
                callback(value)
            end },
        } },
    }
    AppDockKeyboard.attach(dialog)
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Reddit:showSubDialog(instance)
    local st = self:_state(instance)
    local dialog
    local function go(sub)
        UIManager:close(dialog)
        self:setSub(instance, sub, nil)
    end
    local buttons = {
        { { text = T("Startseite", "Front page"), callback = function() go("") end },
          { text = "lemmy.world", callback = function() go("local") end } },
    }
    local row = {}
    for _i, name in ipairs(favorites()) do
        row[#row + 1] = { text = "!" .. name, callback = function() go(name) end }
        if #row == 2 then buttons[#buttons + 1] = row; row = {} end
    end
    if #row > 0 then buttons[#buttons + 1] = row end
    buttons[#buttons + 1] = {
        { text = T("Community eingeben …", "Enter community …"), callback = function()
            UIManager:close(dialog)
            self:showInput(T("Community öffnen", "Open community"), "technology@lemmy.world", "", T("Öffnen", "Open"), function(value)
                local sub = sanitizeSubreddit(value)
                if sub == nil then
                    st.error = T("Ungültiger Community-Name.", "Invalid community name.")
                    rebuild(st)
                elseif sub == "" then
                    self:setSub(instance, "", nil)
                else
                    self:setSub(instance, sub, nil)
                end
            end)
        end },
        { text = T("Suche …", "Search …"), callback = function()
            UIManager:close(dialog)
            local scope = (st.sub ~= "" and st.mode == "sub") and (" !" .. st.sub) or ""
            self:showInput(T("Lemmy durchsuchen", "Search Lemmy") .. scope, T("Suchbegriff", "Search term"), "", T("Suchen", "Search"), function(value)
                value = tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
                if value == "" then return end
                self:setSub(instance, st.mode == "sub" and st.sub or "", value)
            end)
        end },
    }
    buttons[#buttons + 1] = {
        { text = st.show_nsfw and T("NSFW: an", "NSFW: on") or T("NSFW: aus", "NSFW: off"), callback = function()
            UIManager:close(dialog)
            st.show_nsfw = not st.show_nsfw
            saveSetting("show_nsfw", st.show_nsfw)
            self:loadFeed(instance, false)
        end },
    }
    dialog = ButtonDialog:new{ title = "Lemmy", buttons = buttons, rows_per_page = { 6, 7, 8 } }
    UIManager:show(dialog)
end

function Reddit:showSortDialog(instance)
    local st = self:_state(instance)
    local dialog
    local buttons = {}
    for _i, sort in ipairs(SORTS) do
        local active = st.sort == sort.id and (sort.t or st.t) == st.t
        buttons[#buttons + 1] = { { text = (active and "• " or "") .. T(sort.de, sort.en), callback = function()
            UIManager:close(dialog)
            st.sort = sort.id
            if sort.t then st.t = sort.t end
            st.mode = "sub"
            saveSetting("sort", st.sort)
            saveSetting("t", st.t)
            self:loadFeed(instance, false)
        end } }
    end
    dialog = ButtonDialog:new{ title = T("Sortierung", "Sort"), buttons = buttons, rows_per_page = { 6, 7, 8 } }
    UIManager:show(dialog)
end

function Reddit:openLink(context, url)
    if not isString(url) then return end
    if url:match("^/") then url = BASE .. url end
    if url:match("^https?://[%w%.%-]+/c/[%w_@%.%-]+/?$") then
        local name = sanitizeSubreddit(url)
        if name and context.instance then self:setSub(context.instance, name, nil); return end
    end
    if context.manager and context.manager.openWebURL then
        context.manager:openWebURL(url)
    end
end

---------------------------------------------------------------------------
-- Widgets
---------------------------------------------------------------------------
local Tap = InputContainer:extend{ width = nil, height = nil, callback = nil }

function Tap:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = { TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end

function Tap:paintTo(bb, x, y)
    local range = self.ges_events.TapSelect[1].range
    range.x, range.y, range.w, range.h = x, y, self.dimen.w, self.dimen.h
    return InputContainer.paintTo(self, bb, x, y)
end

function Tap:onTapSelect()
    if self.callback then self.callback() end
    return true
end

local function label(value, size, fg, bold, max_w)
    return TextWidget:new{
        text = tostring(value or ""), face = Font:getFace("smallinfofont", size),
        fgcolor = fg or PALETTE.on_surface, bold = bold or false, max_width = max_w, padding = 0,
    }
end

local function solid(w, h, bg)
    -- A FrameContainer needs a child, otherwise getSize() fails while painting.
    return FrameContainer:new{
        width = w, height = h, padding = 0, bordersize = 0, background = bg,
        CenterContainer:new{ dimen = Geom:new{ w = w, h = h }, HorizontalSpan:new{ width = 0 } },
    }
end

local function button(x, y, w, h, caption, style, callback, root)
    local bg = style == "primary" and PALETTE.primary or PALETTE.surface
    local fg = style == "primary" and PALETTE.on_primary or PALETTE.on_surface
    local tap = Tap:new{ width = w, height = h, callback = callback }
    tap[1] = FrameContainer:new{
        width = w, height = h, padding = 0, bordersize = 0, radius = math.floor(h * 0.32), background = bg,
        CenterContainer:new{ dimen = Geom:new{ w = w, h = h }, label(caption, math.max(scale(9), math.floor(h * 0.38)), fg, true, w - scale(8)) },
    }
    tap.overlap_offset = { x, y }
    table.insert(root, tap)
end

---------------------------------------------------------------------------
-- Pane
---------------------------------------------------------------------------
function Reddit:buildPane(instance, context)
    local st = self:_state(instance, context)
    local width, height = context.dimen.w, context.dimen.h
    local margin, gap, bh = scale(12), scale(6), scale(36)
    local inner = width - 2 * margin
    local pane = WidgetContainer:new{ dimen = Geom:new{ w = width, h = height } }
    local root = OverlapGroup:new{ dimen = pane.dimen, allow_mirroring = false }
    table.insert(root, solid(width, height, PALETTE.background))
    pane[1] = root

    if not st.loaded and st.view == "feed" and not st.loading then
        UIManager:nextTick(function() self:loadFeed(instance, false) end)
    end

    local toolbar_h = bh + scale(40)
    local y0 = scale(8)

    if st.view == "post" then
        local p = st.post or {}
        local bw = math.floor((inner - 3 * gap) / 4)
        local function slot(i) return margin + (i - 1) * (bw + gap) end
        button(slot(1), y0, bw, bh, "‹ " .. T("Zurück", "Back"), "primary", function()
            st.post_serial = st.post_serial + 1
            st.view = "feed"
            clearImages(st)
            rebuild(st)
        end, root)
        button(slot(2), y0, bw, bh, "!" .. tostring(p.subreddit or ""), "plain", function()
            if isString(p.subreddit) then self:setSub(instance, p.subreddit, nil) end
        end, root)
        button(slot(3), y0, bw, bh, T("Browser", "Browser"), "plain", function()
            local url = p.url_overridden_by_dest or p.url
            if p.is_self or not isString(url) then url = BASE .. tostring(p.permalink or "") end
            self:openLink(context, url)
        end, root)
        button(slot(4), y0, bw, bh, T("Neu laden", "Reload"), "plain", function() self:openPost(instance, p) end, root)
        table.insert(root, (function()
            local w = label(p.title or "", scale(11), PALETTE.on_variant, false, inner)
            w.overlap_offset = { margin, bh + scale(16) }
            return w
        end)())
        local scroll = ScrollHtmlWidget:new{
            html_body = postHtml(st), css = POST_CSS, html_resource_directory = st.resource_dir,
            width = inner, height = height - toolbar_h - margin, default_font_size = scale(16),
            dialog = context.host,
            html_link_tapped_callback = function(link)
                local target = type(link) == "table" and (link.uri or link.href) or link
                self:openLink(context, target)
            end,
        }
        scroll.overlap_offset = { margin, toolbar_h }
        table.insert(root, scroll)
        return pane
    end

    -- Feed -------------------------------------------------------------------
    local sub_caption = st.sub == "" and T("Startseite", "Front page") or ("!" .. st.sub)
    if st.mode == "search" then sub_caption = T("Suche: ", "Search: ") .. tostring(st.query or "") end
    local small = math.floor((inner - 3 * gap) * 0.17)
    local wide = inner - 3 * gap - 2 * small - math.floor((inner - 3 * gap) * 0.2)
    local sort_w = inner - 3 * gap - wide - 2 * small
    local x = margin
    button(x, y0, wide, bh, sub_caption .. " ▾", "primary", function() self:showSubDialog(instance) end, root)
    x = x + wide + gap
    local sort_caption = T("Sort", "Sort")
    for _i, sort in ipairs(SORTS) do
        if sort.id == st.sort and (sort.t == nil or sort.t == st.t) then sort_caption = T(sort.de, sort.en) end
    end
    button(x, y0, sort_w, bh, sort_caption, "plain", function() self:showSortDialog(instance) end, root)
    x = x + sort_w + gap
    local can_star = st.mode == "sub" and st.sub ~= "" and st.sub ~= "all" and st.sub ~= "local"
    local starred = can_star and isFavorite(st.sub)
    button(x, y0, small, bh, starred and "★" or "☆", "plain", function()
        if not can_star then return end
        toggleFavorite(st.sub)
        rebuild(st)
    end, root)
    x = x + small + gap
    button(x, y0, small, bh, "⟳", "plain", function() self:loadFeed(instance, false) end, root)

    local status
    if st.loading then status = T("Lade …", "Loading …")
    elseif st.error then status = st.error
    else status = string.format("%d %s", #st.posts, T("Beiträge", "posts")) end
    local status_w = label(status, scale(11), st.error and PALETTE.on_surface or PALETTE.on_variant, false, inner)
    status_w.overlap_offset = { margin, bh + scale(16) }
    table.insert(root, status_w)

    -- Rows -------------------------------------------------------------------
    local footer_h = scale(44)
    local list_y = toolbar_h
    local list_h = height - list_y - footer_h - scale(6)
    local title_face = Font:getFace("cfont", scale(15))
    local line_h = TextWidget:new{ text = "Ag", face = title_face }:getSize().h
    local meta_size = scale(11)
    local meta_h = TextWidget:new{ text = "Ag", face = Font:getFace("smallinfofont", meta_size) }:getSize().h
    local pad = scale(6)
    local row_h = pad + 2 * line_h + scale(3) + meta_h + pad
    local per_page = math.max(1, math.floor(list_h / row_h))
    local pages = math.max(1, math.ceil(#st.posts / per_page))
    if st.page > pages then st.page = pages end
    local first = (st.page - 1) * per_page + 1

    for index = first, math.min(#st.posts, first + per_page - 1) do
        local post = st.posts[index]
        local ry = list_y + (index - first) * row_h
        local group = OverlapGroup:new{ dimen = Geom:new{ w = inner, h = row_h }, allow_mirroring = false }
        local title = tostring(post.title or "")
        local ok, box = pcall(function()
            local TextBoxWidget = require("ui/widget/textboxwidget")
            return TextBoxWidget:new{
                text = title, face = title_face, width = inner - 2 * pad, height = 2 * line_h,
                height_overflow_show_ellipsis = true, fgcolor = PALETTE.on_surface, bold = false,
            }
        end)
        if not ok or not box then box = label(title, scale(15), PALETTE.on_surface, false, inner - 2 * pad) end
        box.overlap_offset = { pad, pad }
        table.insert(group, box)
        local flags = {}
        if post.stickied then flags[#flags + 1] = T("angepinnt", "pinned") end
        if post.over_18 then flags[#flags + 1] = "NSFW" end
        if post.spoiler then flags[#flags + 1] = "Spoiler" end
        local meta = string.format("!%s · ↑ %s · %s %s · %s", tostring(post.subreddit or ""), formatCount(post.score),
            formatCount(post.num_comments), T("Komm.", "cmts"), ago(post.created_utc))
        if #flags > 0 then meta = table.concat(flags, " · ") .. " · " .. meta end
        local meta_w = label(meta, meta_size, PALETTE.on_variant, false, inner - 2 * pad)
        meta_w.overlap_offset = { pad, pad + 2 * line_h + scale(3) }
        table.insert(group, meta_w)
        local line = solid(inner, math.max(1, scale(1)), PALETTE.outline)
        line.overlap_offset = { 0, row_h - math.max(1, scale(1)) }
        table.insert(group, line)
        local tap = Tap:new{ width = inner, height = row_h, callback = function() self:openPost(instance, post) end }
        tap[1] = group
        tap.overlap_offset = { margin, ry }
        table.insert(root, tap)
    end

    if #st.posts == 0 and not st.loading and not st.error then
        local hint = label(T("Tippe auf ⟳, um Beiträge zu laden.", "Tap ⟳ to load posts."), scale(14), PALETTE.on_variant, false, inner)
        hint.overlap_offset = { margin, list_y + scale(20) }
        table.insert(root, hint)
    end

    -- Footer: paging ----------------------------------------------------------
    local fy = height - footer_h
    local fw = math.floor(inner * 0.3)
    local at_end = st.page >= pages
    button(margin, fy, fw, bh, "‹ " .. T("Zurück", "Prev"), "plain", function()
        if st.page > 1 then st.page = st.page - 1; rebuild(st) end
    end, root)
    local nav_caption = at_end and (st.after and T("Mehr ›", "More ›") or T("Ende", "End")) or T("Weiter ›", "Next ›")
    button(margin + inner - fw, fy, fw, bh, nav_caption, "primary", function()
        if not at_end then
            st.page = st.page + 1
            rebuild(st)
        elseif st.after then
            self:loadFeed(instance, true)
        end
    end, root)
    local page_w = label(string.format("%d / %d", st.page, pages), scale(12), PALETTE.on_variant, true, inner - 2 * fw)
    page_w.overlap_offset = { margin + math.floor((inner - page_w:getSize().w) / 2), fy + math.floor((bh - page_w:getSize().h) / 2) }
    table.insert(root, page_w)
    return pane
end

return Reddit
