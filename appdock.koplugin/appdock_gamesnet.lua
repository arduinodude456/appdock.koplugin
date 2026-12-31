--[[-- Games Hub online part (Edge Function "games-hub"). All calls run off the UI thread. ]]
local Async = require("appdock_async")

local Net = {}
local function tr(de, en) return require("appdock_gamestats").tr(de, en) end

-- callback(result) on success, callback(nil, message) otherwise.
function Net.call(appdock, action, payload, callback)
    Async.spawn(function()
        local result, message
        local ok, err = pcall(function()
            if not require("ui/network/manager"):isOnline() then message = tr("Du bist offline. Verbinde dich mit dem WLAN.", "You are offline. Connect to Wi-Fi."); return end
            local account = require("appdock_tbs_account").get(appdock)
            if account.device_secret == "" then message = tr("Dafür brauchst du ein TBS-Konto.", "You need a TBS account for this."); return end
            local JSON = require("json")
            local body = {}
            for k, v in pairs(payload or {}) do body[k] = v end
            body.action = action
            body = JSON.encode(body)
            local code, raw = Async.http{
                url = (account.endpoint:gsub("tbs%-account$", "games-hub")),
                body = body,
                connect_timeout = 10, max_time = 25, max_bytes = 128 * 1024,
                headers = {
                    ["content-type"] = "application/json", ["content-length"] = tostring(#body),
                    apikey = account.publishable_key,
                    ["x-tbs-account-id"] = account.account_id,
                    ["x-tbs-device-id"] = account.device_id,
                    ["x-tbs-device-secret"] = account.device_secret,
                },
            }
            local decoded_ok, decoded = pcall(JSON.decode, raw or "", JSON.decode.simple)
            -- The server answers in English, except for this one German message.
            if decoded_ok and type(decoded) == "table" and type(decoded.error) == "table" and code == 429 then
                decoded.error.message = tr("Langsam! Warte kurz, bevor du weiter schreibst.", "Slow down! Wait a moment before writing again.")
            end
            if code == 200 and decoded_ok and type(decoded) == "table" then
                result = decoded
            else
                message = decoded_ok and type(decoded) == "table" and type(decoded.error) == "table" and decoded.error.message
                    or tr("Der Server ist gerade nicht erreichbar.", "The server is currently unreachable.")
            end
        end)
        if not ok then require("logger").warn("AppDock games net:", err); message = tr("Die Anfrage ist fehlgeschlagen.", "The request failed.") end
        if callback then callback(result, message) end
    end)
end

function Net.report(appdock, playing, callback)
    local rows = require("appdock_gamestats").report()
    local payload = { playing = playing or "" }
    if #rows > 0 then payload.days = rows end
    Net.call(appdock, "report", payload, callback)
end

return Net
