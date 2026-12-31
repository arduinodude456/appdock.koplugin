-- Server-backed DockAI adapter. API keys never enter local settings or UI lists.
return function(DockAI)
    local trim = function(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
    local originalNew = DockAI.new
    -- Local (base) implementations, used by the direct Pollinations mode.
    local base = {
        usage = DockAI.usage, recordUse = DockAI.recordUse, resetUsage = DockAI.resetUsage,
    }
    -- Direct mode talks to Pollinations from the device: no TBS account, no
    -- Supabase proxy, no server-side quota. "server" keeps the old proxy path.
    DockAI.DIRECT_ENDPOINT = "https://text.pollinations.ai/openai"
    DockAI.PROXY_ENDPOINT = "https://qndwbriqomqqaqhkasbh.supabase.co/functions/v1/dockai"

    function DockAI:new(appdock, opts)
        local object = originalNew(self, appdock, opts)
        -- Remove secrets/counters created by earlier local-only releases.
        object:_set("keys", nil); object:_set("key_index", nil); object:flush()
        object.server_usage, object.server_usage_error, object.admin_until = nil, nil, nil
        return object
    end

    function DockAI:_serverRequest(payload)
        local account = require("appdock_tbs_account").get(self.appdock)
        if not account or account.account_id == "" or account.device_id == "" or account.device_secret == "" then return nil, "auth_required" end
        local ok, body = pcall(self.json.encode, payload)
        if not ok or type(body) ~= "string" then return nil, "bad_request" end
        local code, raw = self.transport(DockAI.PROXY_ENDPOINT, {
            ["Content-Type"] = "application/json", ["Accept"] = "application/json", ["Content-Length"] = tostring(#body),
            ["apikey"] = account.publishable_key,
            ["x-tbs-account-id"] = account.account_id, ["x-tbs-device-id"] = account.device_id,
            ["x-tbs-device-secret"] = account.device_secret,
        }, body)
        if type(code) ~= "number" then return nil, "network" end
        local decoded, response = pcall(self.json.decode, raw or "{}")
        if not decoded or type(response) ~= "table" then return nil, "bad_response" end
        return response, nil, code
    end

    function DockAI:keys() return {} end
    function DockAI:removeKey() return false end
    function DockAI:importKeys() return nil end
    function DockAI:reviveKeys() end
    function DockAI:setLimits() end
    function DockAI:getLimits() return DockAI.DEFAULT_DAILY_LIMIT, DockAI.DEFAULT_WEEKLY_LIMIT end
    function DockAI:recordUse() end
    function DockAI:resetUsage() self:refreshUsage(true) end

    -- The pane is rebuilt after every tap, so this must not hit the network
    -- each time (a slow connection froze the whole chat). The result is reused
    -- for a minute; after a failure the next try waits 20 seconds.
    function DockAI:refreshUsage(force)
        local now = self.now()
        if not force and self.usage_checked_at and now < self.usage_checked_at then
            return self.server_usage
        end
        local ok, response, err, code = pcall(self._serverRequest, self, { action = "usage" })
        if not ok then response, err, code = nil, "network", nil end
        if response and code == 200 and type(response.usage) == "table" then
            self.server_usage, self.server_usage_error = response.usage, nil
            self.usage_checked_at = now + 60
            pcall(function()
                local u = response.usage
                require("appdock_prof").log(string.format("dockai usage day %s/%s week %s/%s blocked=%s (%s)",
                    tostring(u.day_used), tostring(u.day_limit), tostring(u.week_used), tostring(u.week_limit), tostring(u.blocked), type(u.blocked)))
            end)
            return self.server_usage
        end
        self.server_usage_error = err or (response and response.error and response.error.code) or "network"
        self.usage_checked_at = now + 20
        return nil, self.server_usage_error
    end

    function DockAI:usage()
        local v = self.server_usage or {}
        local info = {
            day_used = tonumber(v.day_used) or 0, day_limit = tonumber(v.day_limit) or DockAI.DEFAULT_DAILY_LIMIT,
            week_used = tonumber(v.week_used) or 0, week_limit = tonumber(v.week_limit) or DockAI.DEFAULT_WEEKLY_LIMIT,
            day_resets_at = tonumber(v.day_resets_at) or self.now() + 86400,
            week_resets_at = tonumber(v.week_resets_at) or self.now() + 7 * 86400,
            -- Only the real flags count. A JSON null decodes to a truthy sentinel,
            -- which used to make DockAI look "blocked" (input replaced by the
            -- usage dialog) even with messages left.
            blocked = (v.blocked == "day" or v.blocked == "week" or v.blocked == true) and v.blocked or nil,
        }
        info.day_left = math.max(0, info.day_limit - info.day_used)
        info.week_left = math.max(0, info.week_limit - info.week_used)
        info.left = math.min(info.day_left, info.week_left)
        if not info.blocked then
            if info.week_left <= 0 then info.blocked = "week" elseif info.day_left <= 0 then info.blocked = "day" end
        end
        return info
    end

    function DockAI:limitText(info)
        info = info or self:usage()
        if self.server_usage_error == "auth_required" then
            return self:tr("Bitte zuerst bei einem TBS-Konto anmelden.", "Sign in to a TBS account to use DockAI.")
        elseif info.blocked == "week" then
            return string.format(self:tr("Wochenlimit erreicht (%d/%d) · neu ab Montag UTC", "Weekly limit reached (%d/%d) · resets Monday UTC"), info.week_used, info.week_limit)
        elseif info.blocked == "day" then
            return string.format(self:tr("Tageslimit erreicht (%d/%d) · neu um Mitternacht UTC", "Daily limit reached (%d/%d) · resets at midnight UTC"), info.day_used, info.day_limit)
        end
        return string.format(self:tr("Heute %d/%d · Woche %d/%d Nachrichten", "Today %d/%d · Week %d/%d messages"), info.day_used, info.day_limit, info.week_used, info.week_limit)
    end

    function DockAI:complete(history)
        -- Last DockAI.CONTEXT_MESSAGES messages (5) plus the saved memories.
        local messages = self:contextMessages(history)
        if #messages == 0 then return nil, "bad_response" end
        local response, err, code = self:_serverRequest({ action = "chat", model = self:getModel(), messages = messages })
        if response and response.usage then
            self.server_usage = response.usage
            self.usage_checked_at = self.now() + 60
        end
        if not response then return nil, err end
        if code == 200 and type(response.reply) == "string" and response.reply ~= "" then return response.reply end
        local e = response.error or {}
        if e.code == "limit" then return nil, "limit" end
        if e.code == "auth_required" then return nil, "auth_required" end
        if e.code == "no_keys" then return nil, "no_keys" end
        if e.code == "provider" then return nil, "all_keys_failed" end
        return nil, code == 502 and "network" or "bad_response"
    end

    function DockAI:addKey(key, password)
        key = trim(key)
        if #key < 20 or #key > 200 or key:find("%s") or not key:match("^[%w_%-%.]+$") then return false, "invalid" end
        local response, err, code = self:_serverRequest({ action = "add_key", admin_password = password, api_key = key })
        if not response then return false, err end
        if code == 200 and response.added then return true end
        local e = response.error or {}
        if e.code == "duplicate" then return false, "duplicate" end
        if e.code == "admin_denied" then return false, "wrong_password" end
        if e.code == "invalid_input" then return false, "invalid" end
        return false, "server_error"
    end

    function DockAI:checkPassword() return false end
    function DockAI:unlockAdmin() return false end
    function DockAI:isAdmin() return false end
    function DockAI:lockAdmin() self.admin_password = nil end
    function DockAI:openAdmin(refresh) self:showAdminDialog(refresh) end
    function DockAI:showKeyList()
        self:_toast(self:tr("API-Keys sind in AppDock weder sichtbar noch löschbar.", "API keys cannot be viewed or removed in AppDock."))
    end
    function DockAI:showAdminDialog(refresh)
        local U = require("ui/uimanager")
        local ButtonDialog = require("ui/widget/buttondialog")
        local dialog
        local buttons = {
            { { text = self:tr("API-Key hinzufügen", "Add API key"), callback = function()
                U:close(dialog)
                self:_promptText(self:tr("Admin-Passwort", "Admin password"), self:tr("Passwort", "Password"), "", { secure = true }, function(password)
                    self:_promptText(self:tr("Pollinations API-Key (optional)", "Pollinations API key (optional)"), "sk_…", "", { secure = true }, function(key)
                        local ok, reason = self:addKey(key, password)
                        self:_toast(ok and self:tr("Key sicher auf dem Server gespeichert.", "API key saved securely on the server.")
                            or (reason == "duplicate" and self:tr("Diesen Key gibt es bereits.", "This key already exists.")
                            or (reason == "wrong_password" and self:tr("Admin-Passwort falsch.", "Incorrect admin password.")
                            or self:tr("Key konnte nicht hinzugefügt werden. Konto/Verbindung prüfen.", "Could not add key. Check account/connection."))))
                        if refresh then pcall(refresh) end
                        self:showAdminDialog(refresh)
                    end)
                end)
            end } },
            { { text = self:tr("Schließen", "Close"), callback = function() U:close(dialog); if refresh then pcall(refresh) end end } },
        }
        dialog = ButtonDialog:new{ title = self:tr("DockAI Admin · nur hinzufügen", "DockAI admin · add only"), buttons = buttons }
        U:show(dialog)
    end

    function DockAI:showModelPicker(after)
        -- Opened from Settings: show the models as a settings page, not a dialog.
        local manager = self.appdock and self.appdock.dapp_manager
        if manager and manager._settings_instance and manager.openSettingsPage then
            local opened = manager:openSettingsPage(manager._settings_instance, manager._settings_context, {
                title = self:tr("Modell wählen", "Choose a model"),
                rows = function()
                    local current = self:getModel()
                    local rows = {}
                    for _i, id in ipairs(DockAI.FALLBACK_MODELS) do
                        rows[#rows + 1] = { title = id, indicator = "radio", checked = id == current, show_state = false,
                            callback = function()
                                self:setModel(id)
                                if after then after() end
                                if manager._settings_context and manager._settings_context.requestRebuild then
                                    manager._settings_context.requestRebuild("ui")
                                end
                            end }
                    end
                    return rows
                end,
            })
            if opened then return end
        end
        local U = require("ui/uimanager")
        local ButtonDialog = require("ui/widget/buttondialog")
        local dialog
        local buttons = {}
        local current = self:getModel()
        for _, id in ipairs(DockAI.FALLBACK_MODELS) do
            buttons[#buttons + 1] = { { radio = true, checked = (id == current) and true or false, text = id, callback = function()
                self:setModel(id); U:close(dialog); if after then after() end
            end } }
        end
        buttons[#buttons + 1] = { { text = self:tr("Schließen", "Close"), callback = function() U:close(dialog) end } }
        dialog = ButtonDialog:new{ title = self:tr("Modell wählen", "Choose a model"), buttons = buttons }
        U:show(dialog)
    end

    function DockAI:errorText(code)
        if code == "auth_required" then return self:tr("Bitte melde dich zuerst bei einem TBS-Konto an.", "Please sign in to a TBS account first.") end
        if code == "limit" then return self:limitText(self:usage()) end
        if code == "no_keys" then return self:tr("DockAI ist noch nicht eingerichtet. Der Admin kann einen API-Key hinzufügen.", "DockAI is not set up yet. The admin can add an API key.") end
        if code == "network" then return self:tr("Verbindung fehlgeschlagen. Diese Anfrage wurde nicht gezählt.", "Connection failed. This request was not counted.") end
        if code == "all_keys_failed" then return self:tr("Alle API-Keys sind ausgelastet oder ungültig. Bitte später erneut versuchen.", "All API keys are busy or invalid. Please try again later.") end
        return self:tr("DockAI konnte die Anfrage nicht bearbeiten.", "DockAI could not process the request.")
    end

    function DockAI:isDirect() return self:_get("source", "direct") ~= "server" end

    function DockAI:setSource(source)
        self:_set("source", source == "server" and "server" or "direct")
        self:flush()
        self.usage_checked_at, self.server_usage, self.server_usage_error = nil, nil, nil
    end

    local function stripThinking(text)
        text = tostring(text or ""):gsub("<think>.-</think>%s*", "")
        return trim(text)
    end

    -- Returns text, or nil + error code (network, all_keys_failed, bad_response).
    function DockAI:_directComplete(history)
        local messages = { { role = "system", content = self:systemPrompt() } }
        for _i, entry in ipairs(self:contextMessages(history)) do messages[#messages + 1] = entry end
        if #messages <= 1 then return nil, "bad_response" end
        -- Only model + messages: some Pollinations models reject temperature/max_tokens.
        local ok, payload = pcall(self.json.encode, { model = self:getModel(), messages = messages })
        if not ok or type(payload) ~= "string" then return nil, "bad_response" end
        local last_code, last_detail
        for _attempt = 1, 2 do
            local code, body = self.transport(DockAI.DIRECT_ENDPOINT, {
                ["Content-Type"] = "application/json", ["Accept"] = "application/json",
                ["Content-Length"] = tostring(#payload), ["User-Agent"] = "AppDock-DockAI/1.0",
            }, payload)
            if code == 200 then
                local decoded, data = pcall(self.json.decode, body or "")
                local choice = decoded and type(data) == "table" and type(data.choices) == "table" and data.choices[1]
                local text = type(choice) == "table" and type(choice.message) == "table" and choice.message.content
                text = type(text) == "string" and stripThinking(text) or nil
                if text and text ~= "" then return text end
                return nil, "bad_response"
            elseif code == nil then
                return nil, "network", tostring(body)
            elseif code == 429 or code == 401 or code == 402 or code == 403 then
                return nil, "all_keys_failed", tostring(code)
            elseif code >= 500 then
                last_code, last_detail = "all_keys_failed", tostring(code)
            else
                return nil, "bad_response", tostring(code) .. " " .. tostring(body):sub(1, 160)
            end
        end
        return nil, last_code or "bad_response", last_detail
    end

    local oldBuildPane = DockAI.buildPane
    -- Usage is refreshed in the background (subprocess) and the pane is rebuilt
    -- when the answer arrives, so opening DockAI never waits on the network.
    function DockAI:buildPane(instance, context)
        if self:isDirect() then return oldBuildPane(self, instance, context) end
        local now = self.now()
        if not (self.usage_checked_at and now < self.usage_checked_at) and not self._usage_inflight then
            self._usage_inflight = true
            require("appdock_async").spawn(function()
                pcall(self.refreshUsage, self, true)
                self._usage_inflight = false
                if context and type(context.requestRebuild) == "function" then pcall(context.requestRebuild, "ui") end
            end)
        end
        return oldBuildPane(self, instance, context)
    end
    local oldSettingsRows = DockAI.settingsRows
    function DockAI:settingsRows(context)
        self:refreshUsage()
        local rows = oldSettingsRows(self, context)
        local admin = rows and rows[#rows]
        if admin then
            admin.title = self:tr("Admin: API-Key hinzufügen", "Admin: add API key")
            admin.subtitle = self:tr("Passwort erforderlich · keine Einsicht/Entfernung", "Password required · cannot view/remove")
        end
        local direct = self:isDirect()
        local function refresh() if context and context.requestRebuild then context.requestRebuild("ui") end end
        local source_row = {
            title = self:tr("Verbindung", "Connection"),
            subtitle = direct and self:tr("Direkt über Pollinations · kein Server, kein Konto, kein Limit", "Direct via Pollinations · no server, no account, no limit")
                or self:tr("Über den AppDock-Server (TBS-Konto, Limits)", "Via the AppDock server (TBS account, limits)"),
            section = self:tr("Verbindung", "Connection"),
            show_state = false,
            callback = function() self:setSource(direct and "server" or "direct"); refresh() end,
        }
        if direct then
            -- Server quotas and admin keys do not apply: keep connection, model, memories.
            local out = { source_row }
            for _i, row in ipairs(rows or {}) do
                local title = tostring(row.title or "")
                if title == self:tr("Modell", "Model") or title == self:tr("Erinnerungen", "Memories") then out[#out + 1] = row end
            end
            return out
        end
        table.insert(rows, 1, source_row)
        return rows
    end

    -- Mode switch: direct Pollinations (default) or the old server path.
    local function dual(name, direct_fn)
        local server_fn = DockAI[name]
        DockAI[name] = function(self, ...)
            if self:isDirect() then return direct_fn(self, ...) end
            return server_fn(self, ...)
        end
    end
    dual("complete", function(self, history) return self:_directComplete(history) end)
    dual("getLimits", function() return DockAI.MAX_LIMIT, DockAI.MAX_LIMIT end)
    dual("usage", function(self)
        local info = base.usage(self)
        info.blocked = nil
        return info
    end)
    dual("recordUse", function(self) return base.recordUse(self) end)
    dual("resetUsage", function(self) return base.resetUsage(self) end)
    dual("refreshUsage", function(self) return self:usage() end)
    dual("limitText", function(self, info)
        info = info or self:usage()
        return string.format(self:tr("Pollinations direkt · heute %d Nachrichten", "Pollinations direct · %d messages today"), info.day_used)
    end)
    local server_errorText = DockAI.errorText
    DockAI.errorText = function(self, code)
        if self:isDirect() then
            if code == "all_keys_failed" then
                return self:tr("Pollinations ist gerade ausgelastet. Bitte versuche es in einer Minute noch einmal.",
                    "Pollinations is busy right now. Please try again in a minute.")
            elseif code == "no_keys" or code == "auth_required" then
                return self:tr("DockAI konnte Pollinations nicht erreichen.", "DockAI could not reach Pollinations.")
            end
        end
        return server_errorText(self, code)
    end
    return DockAI
end
