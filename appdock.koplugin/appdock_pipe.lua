--[[--
Non-blocking reader for an `io.popen` pipe.

`pipe:read(n)` blocks until n bytes arrived, which would freeze the single UI
thread whenever the converter is slower than the player (or the network
stalls). The live stream therefore reads the pipe's file descriptor directly,
in non-blocking mode, and hands out complete fixed-size frames only.

    local reader = Pipe.new(io.popen(cmd, "r"), frame_bytes)
    local frame = reader:readFrame()   -- string | nil (not yet) | false (end)

Stdio buffering is bypassed on purpose: this reader must be the only consumer
of the pipe.
--]]--

local ffi = require("ffi")
local bit = require("bit")
require("ffi/posix_h")
local C = ffi.C

local F_GETFL, F_SETFL = 3, 4
local O_NONBLOCK = 2048 -- Linux (Kobo)
local EAGAIN, EINTR = 11, 4

local Pipe = {}
Pipe.__index = Pipe

function Pipe.new(file, frame_bytes)
    if not file or not frame_bytes or frame_bytes < 1 then return nil end
    local ok, fd = pcall(function() return C.fileno(file) end)
    if not ok or not fd or fd < 0 then return nil end
    local flags = C.fcntl(fd, F_GETFL, 0)
    if flags < 0 then return nil end
    if C.fcntl(fd, F_SETFL, bit.bor(flags, O_NONBLOCK)) < 0 then return nil end
    return setmetatable({
        file = file,
        fd = fd,
        frame_bytes = frame_bytes,
        buffer = ffi.new("uint8_t[?]", frame_bytes),
        have = 0,
        eof = false,
    }, Pipe)
end

-- Returns one complete frame as a Lua string, nil when the frame is not
-- complete yet, or false at the end of the stream.
function Pipe:readFrame()
    if self.eof then return false end
    while self.have < self.frame_bytes do
        local count = tonumber(C.read(self.fd, self.buffer + self.have, self.frame_bytes - self.have))
        if count > 0 then
            self.have = self.have + count
        elseif count == 0 then
            self.eof = true
            return false
        else
            local err = ffi.errno()
            if err == EAGAIN then return nil end
            if err ~= EINTR then
                self.eof = true
                return false
            end
        end
    end
    self.have = 0
    return ffi.string(self.buffer, self.frame_bytes)
end

function Pipe:close()
    if self.file then
        pcall(function() self.file:close() end)
        self.file = nil
    end
    self.eof = true
end

return Pipe
