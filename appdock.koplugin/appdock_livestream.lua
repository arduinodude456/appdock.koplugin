--[[--
AppDock live stream engine: plays a video while it is still being converted.

The classic YouTube DApp pipeline is download -> convert -> play, so nothing is
visible until the whole video has been processed. The live engine replaces the
file in the middle:

    yt-dlp (stdout) -> ffmpeg -> raw grey frames -> AppDock 1-bit dither -> LiveEngine
                          \-> raw PCM file that grows beside it -> Audio (tail -f)

The converter (see `YouTube:_tickStream`) pushes 1-bit frames into the engine
and the engine paints them against a monotonic clock, exactly like the file
based `Engine` of `appdock_player.lua` does. It offers the same surface
(`setCanvas`, `show`, `play`, `pause`, `toggle`, `close`, `paused`, `fps`,
`duration`, `position`), so the existing player panes can host it unchanged.

Differences from the file based engine:

* Only a bounded window of frames is kept in memory. The converter stops
  reading from ffmpeg (back pressure) while the window is full, which also
  throttles the download, and frames that were shown are dropped.
* When playback catches up with the converter it pauses video and audio
  ("Buffering"), and resumes once a few seconds are buffered again, instead of
  skipping frames or desynchronising.
* Seeking is not possible (nothing before the window is kept, and the audio is
  a live feed). Saved videos keep the full seek support of the file player.
--]]--

local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

local Audio = require("appdock_audio")
local BWR = require("appdock_bwr")
local Player = require("appdock_player")

local Live = {}
Live.__index = Live

-- Upper bound for decoded 1-bit frames kept in RAM. A 1264x1680 frame is about
-- 265 kB, so the default holds roughly 8 s at 12 fps at full resolution and
-- far more at lower resolutions.
Live.MAX_BUFFER_BYTES = 32 * 1024 * 1024
Live.MAX_BUFFER_SECONDS = 30
Live.MIN_BUFFER_FRAMES = 12
-- Seconds of video that must be ready again before playback resumes after the
-- converter was too slow.
Live.REBUFFER_SECONDS = 2.5 -- multiplied by the number of stalls so far (max 8x)
Live.RESUME_POLL = 0.25

local function clamp(value, low, high)
    if value < low then return low end
    if value > high then return high end
    return value
end

-- opts: width, height, fps, duration (expected, optional), pcm_path (raw s16le,
-- optional), pcm_rate, pcm_channels, video_delay, report(message), on_close()
function Live.new(opts)
    opts = opts or {}
    local width, height = tonumber(opts.width), tonumber(opts.height)
    local fps = tonumber(opts.fps) or 12
    local frame_bytes = BWR.frameBytes(width, height)
    local max_frames = clamp(
        math.floor(Live.MAX_BUFFER_BYTES / math.max(1, frame_bytes)),
        Live.MIN_BUFFER_FRAMES,
        math.max(Live.MIN_BUFFER_FRAMES, math.floor(fps * Live.MAX_BUFFER_SECONDS)))
    local instance = setmetatable({
        live = true,
        width = width,
        height = height,
        fps = fps,
        period = 1 / fps,
        frame_bytes = frame_bytes,
        max_frames = max_frames,
        expected_duration = tonumber(opts.duration),
        duration = tonumber(opts.duration) or 0,
        report = opts.report,
        on_close = opts.on_close,
        video_delay = clamp(tonumber(opts.video_delay) or 0, 0, 5),
        frames = {},
        first_kept = 0,
        produced = 0,
        input_done = false,
        input_error = nil,
        paused = true,
        closed = false,
        buffering = false,
        finished = false,
        started = false,
        position = 0,
        anchor_wall = nil,
        anchor_position = 0,
        pending_video_start = nil,
        frame = nil,
        frame_index = -1,
        canvas = nil,
    }, Live)
    if opts.pcm_path then
        instance.audio = Audio.newLive(opts.pcm_path, opts.pcm_rate, opts.pcm_channels)
        instance.audio_error = instance.audio:getError()
    end
    instance.tick = function() instance:step() end
    return instance
end

function Live:status(message)
    if self.report then self.report(message) end
end

function Live:setCanvas(canvas)
    self.canvas = canvas
    if canvas then canvas.engine = self end
end

----------------------------------------------------------------
-- Converter side
----------------------------------------------------------------

function Live:playIndex()
    local position = self.position or 0
    if self.anchor_wall and not self.paused and not self.buffering then
        position = self:currentTime()
    end
    return math.max(0, math.floor(position * self.fps))
end

function Live:bufferedFrames()
    return math.max(0, self.produced - self:playIndex())
end

function Live:bufferedSeconds()
    return self:bufferedFrames() / self.fps
end

-- True while the converter should stop reading frames (back pressure).
function Live:isFull()
    return self:bufferedFrames() >= self.max_frames
end

function Live:pushFrame(packed)
    if self.closed or self.input_done then return false end
    self.frames[self.produced] = packed
    self.produced = self.produced + 1
    local seconds = self.produced / self.fps
    if seconds > self.duration then self.duration = seconds end
    return true
end

-- Called by the converter when ffmpeg ended. `err` is set for an abnormal end
-- (the frames that arrived are still played to the end).
function Live:finishInput(err)
    if self.input_done then return end
    self.input_done = true
    self.input_error = err
    self.duration = self.produced / self.fps
    if self.buffering and not self.closed then
        UIManager:unschedule(self.tick)
        UIManager:scheduleIn(0.01, self.tick)
    end
end

----------------------------------------------------------------
-- Player side
----------------------------------------------------------------

function Live:currentTime()
    if not self.anchor_wall then return math.max(0, self.position or 0) end
    local elapsed = Player.now() - self.anchor_wall
    if elapsed < 0 then elapsed = 0 end
    return math.max(0, self.anchor_position + elapsed)
end

function Live:scheduleNextFrame(render_started_at)
    local now = Player.now()
    local elapsed = math.max(0, now - (tonumber(render_started_at) or now))
    local delay = math.max(0.001, self.period - elapsed)
    UIManager:unschedule(self.tick)
    UIManager:scheduleIn(delay, self.tick)
    return delay
end

-- Frames that were shown are dropped; two stay so a pause can repaint.
function Live:_prune(index)
    local keep_from = math.max(0, index - 2)
    while self.first_kept < keep_from do
        self.frames[self.first_kept] = nil
        self.first_kept = self.first_kept + 1
    end
end

function Live:show(position)
    if self.produced == 0 then return true end
    local index = clamp(math.floor((position or 0) * self.fps), 0, self.produced - 1)
    if index < self.first_kept then index = self.first_kept end
    if index ~= self.frame_index or not self.frame then
        local packed = self.frames[index]
        if not packed then return nil, _("The streamed frame is no longer available.") end
        local frame, expand_error = BWR.expandFrame(packed, self.width, self.height, self.frame)
        if not frame then return nil, expand_error end
        if self.frame and self.frame ~= frame then self.frame:free() end
        self.frame = frame
        self.frame_index = index
        if self.canvas then self.canvas:setFrame(frame) end
        self:_prune(index)
    end
    if self.canvas then self.canvas:refresh() end
    return true
end

function Live:_startAudio()
    if not self.audio then return true end
    local ok, err = self.audio:startFrom(0)
    if not ok then
        self.audio_error = err
        self:status(err or _("Playing without sound."))
        return false
    end
    return true
end

function Live:play()
    if self.error then return nil, self.error end
    if self.closed then return nil, _("The stream was closed.") end
    if self.pending_video_start then return true end
    if self.produced == 0 then
        self:status(_("Waiting for the first frames…"))
        return nil, _("The stream has no frames yet.")
    end
    self.paused = false
    local audio_running = false
    if not self.started then
        self.started = true
        audio_running = self.audio and self:_startAudio()
        if audio_running and self.video_delay > 0 then
            self.pending_video_start = {
                position = self.position or 0,
                deadline = Player.now() + self.video_delay,
            }
            UIManager:unschedule(self.tick)
            UIManager:scheduleIn(self.video_delay, self.tick)
            self:status(string.format(_("Video starts %.2f s after audio"), self.video_delay))
            return true
        end
    elseif self.audio and self.audio.pid then
        self.audio:resume()
    end
    self.anchor_position, self.anchor_wall = self.position or 0, Player.now()
    local render_started_at = self.anchor_wall
    local ok, err = self:show(self.position or 0)
    if not ok then
        self.paused = true
        return nil, err
    end
    self:scheduleNextFrame(render_started_at)
    return true
end

function Live:pause()
    if self.pending_video_start then
        self.position = self.pending_video_start.position
        self.pending_video_start = nil
        self.anchor_wall, self.paused = nil, true
        if self.audio then self.audio:pause() end
        UIManager:unschedule(self.tick)
        return
    end
    if self.paused then return end
    if not self.buffering then self.position = self:currentTime() end
    self.anchor_wall, self.paused, self.buffering = nil, true, false
    if self.audio then self.audio:pause() end
    UIManager:unschedule(self.tick)
end

function Live:toggle()
    if self.paused then return self:play() end
    self:pause()
    self:status(_("Paused"))
    return true
end

function Live:jump()
    self:status(_("Seeking is not available while streaming. Save the video to rewind."))
    return nil, _("Seeking is not available while streaming.")
end

function Live:restart()
    return self:jump()
end

-- Playback caught up with the converter: freeze picture and sound together.
function Live:_enterBuffering()
    self.stalls = math.min(8, (self.stalls or 0) + 1)
    self.position = math.max(0, math.min(self:currentTime(), (self.produced - 1) * self.period))
    self.anchor_wall = nil
    self.buffering = true
    if self.audio then self.audio:pause() end
    self:status(_("Buffering…"))
    UIManager:unschedule(self.tick)
    UIManager:scheduleIn(Live.RESUME_POLL, self.tick)
end

function Live:_tryResume()
    local index = math.max(0, math.floor(self.position * self.fps))
    local ahead = self.produced - index - 1
    local need = math.ceil((Live.REBUFFER_SECONDS * (self.stalls or 1)) * self.fps)
    if ahead < need and not self.input_done then
        self:status(string.format(_("Buffering… %.1f of %.1f s"), math.max(0, ahead) / self.fps, need / self.fps))
        UIManager:scheduleIn(Live.RESUME_POLL, self.tick)
        return
    end
    self.buffering = false
    if self.audio and self.audio.pid then self.audio:resume() end
    self.anchor_position, self.anchor_wall = self.position, Player.now()
    local render_started_at = self.anchor_wall
    self:status("")
    local ok, err = self:show(self.position)
    if not ok then
        self:pause()
        self:status(err)
        return
    end
    self:scheduleNextFrame(render_started_at)
end

function Live:_finishPlayback()
    self:show((self.produced - 1) * self.period)
    self:pause()
    self.finished = true
    local message = self.input_error and (_("The stream ended early: ") .. tostring(self.input_error))
        or _("Finished")
    self:status(message)
end

function Live:step()
    if self.closed then return end
    if self.pending_video_start then
        local now = Player.now()
        if now < self.pending_video_start.deadline then
            UIManager:scheduleIn(math.min(self.period, self.pending_video_start.deadline - now), self.tick)
            return
        end
        local position = self.pending_video_start.position
        self.pending_video_start = nil
        self.anchor_position, self.anchor_wall, self.paused = position, now, false
        local ok, err = self:show(position)
        if not ok then
            self.paused = true
            if self.audio then self.audio:pause() end
            self:status(err)
            return
        end
        self:scheduleNextFrame(now)
        return
    end
    if self.paused then return end
    if self.buffering then
        if self.input_done and self:playIndexAtEnd() then return self:_finishPlayback() end
        return self:_tryResume()
    end
    local render_started_at = Player.now()
    local position = self:currentTime()
    if math.floor(position * self.fps) >= self.produced then
        if self.input_done then return self:_finishPlayback() end
        return self:_enterBuffering()
    end
    self.position = position
    local ok, err = self:show(position)
    if not ok then
        self:pause()
        self:status(err)
        return
    end
    self:scheduleNextFrame(render_started_at)
end

function Live:playIndexAtEnd()
    return math.floor((self.position or 0) * self.fps) >= self.produced - 1
end

function Live:close()
    if self.closed then return end
    self.closed = true
    UIManager:unschedule(self.tick)
    self.paused = true
    self.anchor_wall = nil
    if self.audio then self.audio:stop() end
    if self.frame then
        self.frame:free()
        self.frame = nil
    end
    self.frames = {}
    if self.on_close then
        local ok, err = pcall(self.on_close)
        if not ok then logger.warn("appdock livestream: close handler failed", err) end
    end
end

return Live
