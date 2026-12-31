--[[--
AppDock Async: run blocking work (HTTPS requests) in a subprocess while the
UI keeps running.

KOReader is single threaded: a blocking https.request freezes every tap and
repaint until it returns (up to the connect/total timeout, and Kobo Wi-Fi often
needs seconds to wake up). Here the work runs in a forked child instead, and
the calling code - which still reads like a normal sequential function -
is suspended in a coroutine and resumed by a UIManager timer when the child is
done.

  Async.spawn(fn, ...)      run fn in a coroutine (use it for UI entry points)
  Async.coroutinize(fn)     same, as a decorator; ignores re-entry while running
  Async.await(task)         inside a coroutine: run task() in a subprocess and
                            return (completed, ...results). Outside a coroutine
                            it simply runs task() in-process (old behavior).
  Async.http(opts)          await an HTTP(S) request, returns code, body, headers
                            or nil, err

Results must be serializable (strings, numbers, booleans, plain tables).
--]]--

local Async = {}

local ffiutil = require("ffi/util")
local logger = require("logger")
local UIManager = require("ui/uimanager")
local buffer = require("string.buffer")

function Async.active()
    local co, is_main = coroutine.running()
    -- LuaJIT (5.1): coroutine.running() returns nil on the main thread.
    return co ~= nil and is_main ~= true
end

local function reap(pid, fd)
    -- Collect a child we no longer wait for, so it does not become a zombie.
    local function collect()
        if ffiutil.isSubProcessDone(pid) then
            if fd then ffiutil.readAllFromFD(fd) end
        else
            if fd and ffiutil.getNonBlockingReadSize(fd) ~= 0 then
                ffiutil.readAllFromFD(fd)
                fd = nil
            end
            UIManager:scheduleIn(1, collect)
        end
    end
    UIManager:scheduleIn(1, collect)
end

-- opts.timeout: seconds before the child is killed (default 120)
function Async.await(task, opts)
    opts = opts or {}
    local co = coroutine.running()
    if not Async.active() then
        return true, task()
    end
    local pid, fd = ffiutil.runInSubProcess(function(_, child_write_fd)
        local results = table.pack(pcall(task))
        local ok, encoded = pcall(buffer.encode, results)
        ffiutil.writeToFD(child_write_fd, ok and encoded or buffer.encode({ n = 2, false, "result not serializable" }), true)
    end, true)
    if not pid then
        logger.warn("AppDock async: fork failed, running in-process")
        return true, task()
    end

    local deadline = os.time() + (opts.timeout or 120)
    local interval, ticks = 0.1, 0
    while true do
        ticks = ticks + 1
        if interval < 0.5 and ticks % 8 == 0 then interval = math.min(interval * 2, 0.5) end
        UIManager:scheduleIn(interval, function() coroutine.resume(co) end)
        coroutine.yield()
        local done = ffiutil.isSubProcessDone(pid)
        local readable = fd and ffiutil.getNonBlockingReadSize(fd) ~= 0
        if done or readable then
            local raw = fd and ffiutil.readAllFromFD(fd) or ""
            if not done then reap(pid, nil) end
            local ok, decoded = pcall(buffer.decode, raw)
            if not ok or type(decoded) ~= "table" then return false end
            if decoded[1] == false then
                logger.warn("AppDock async task error:", decoded[2])
                return false
            end
            return true, unpack(decoded, 2, decoded.n)
        end
        if os.time() > deadline then
            ffiutil.terminateSubProcess(pid)
            reap(pid, fd)
            logger.warn("AppDock async: task timed out")
            return false
        end
    end
end

local running = {}

function Async.spawn(fn, ...)
    local co = coroutine.create(function(...)
        local ok, err = xpcall(fn, debug.traceback, ...)
        if not ok then logger.err("AppDock async coroutine failed:", err) end
    end)
    local ok, err = coroutine.resume(co, ...)
    if not ok then logger.err("AppDock async start failed:", err) end
    return co
end

function Async.coroutinize(fn, name)
    return function(...)
        if Async.active() then return fn(...) end
        if name then
            if running[name] then return end
            running[name] = true
        end
        local args = table.pack(...)
        Async.spawn(function()
            local ok, err = pcall(fn, unpack(args, 1, args.n))
            if name then running[name] = nil end
            if not ok then error(err, 0) end
        end)
    end
end

-- opts: url, method, headers, body, connect_timeout, max_time, max_bytes
function Async.http(opts)
    local function request()
        local ltn12 = require("ltn12")
        local socket = require("socket")
        local socketutil = require("socketutil")
        local https = require("ssl.https")
        local http = require("socket.http")
        local chunks, received = {}, 0
        local limit = opts.max_bytes
        local function sink(chunk)
            if chunk then
                received = received + #chunk
                if limit and received > limit then return nil, "response too large" end
                chunks[#chunks + 1] = chunk
            end
            return 1
        end
        socketutil:set_timeout(opts.connect_timeout or 15, opts.max_time or 90)
        local client = opts.url:match("^https:") and https or http
        local ok, first, code, headers = pcall(function()
            return client.request{
                url = opts.url,
                method = opts.method or (opts.body and "POST" or "GET"),
                headers = opts.headers,
                source = opts.body and ltn12.source.string(opts.body) or nil,
                sink = sink,
            }
        end)
        socketutil:reset_timeout()
        if not ok then return nil, tostring(first) end
        if type(code) ~= "number" then return nil, tostring(code or first) end
        return code, table.concat(chunks), headers
    end
    local timeout = (opts.connect_timeout or 15) + (opts.max_time or 90) + 10
    local completed, code, body, headers = Async.await(request, { timeout = timeout })
    if not completed then return nil, "request cancelled or timed out" end
    return code, body, headers
end

return Async
