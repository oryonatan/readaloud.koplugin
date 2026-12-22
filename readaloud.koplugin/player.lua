--[[--
Plays clips one after the other without a gap, and tells which is heard.

The sound goes through "audioout", a small program that owns the way to the
Bluetooth headphones (from audiobook.koplugin, see README).  It takes one
line of JSON per command on a socket and answers with one line.

Each clip is queued with a token (here: a sentence).  poll() tells whose clip
is audible.  Clips are queued ahead, so there is no pause between sentences
even when KOReader is busy.
--]]

local ffi = require("ffi")
local json = require("json")
local logger = require("logger")
local time = require("ui/time")

-- One by one: parts of this may have been declared elsewhere already.
for _, d in ipairs{
    "int socket(int, int, int);",
    "int connect(int, const struct sockaddr *, unsigned int);",
    "int send(int, const void *, unsigned long, int);",
    "long recv(int, void *, unsigned long, int);",
    "int close(int);",
    "int usleep(unsigned int);",
    "struct sockaddr_un { unsigned short sun_family; char sun_path[108]; };",
} do pcall(ffi.cdef, d) end

local AF_UNIX, SOCK_STREAM, SOCK_NONBLOCK, MSG_NOSIGNAL = 1, 1, 2048, 0x4000

local SOCKET = "/tmp/readaloud-audio.sock"
local FIFO = "/tmp/readaloud-audio.fifo"
local LOG = "/tmp/readaloud-audio.log"
local REST = "/tmp/readaloud-rest.wav"
local REWIND_MS = 300  -- after a pause, say the interrupted word again
local STALL_S = 6

local Player = {}
Player.__index = Player

--- `program` is the command that starts audioout; `wav` the wav module.
function Player:new(program, wav)
    return setmetatable({ program = program, wav = wav, clips = {} }, self)
end

local function now() return time.to_s(time.now()) end

function Player:_command(cmd, timeout_ms)
    local fd = ffi.C.socket(AF_UNIX, SOCK_STREAM + SOCK_NONBLOCK, 0)
    if fd < 0 then return nil end
    local addr = ffi.new("struct sockaddr_un")
    addr.sun_family = AF_UNIX
    ffi.copy(addr.sun_path, SOCKET)
    local out
    if ffi.C.connect(fd, ffi.cast("const struct sockaddr *", addr), ffi.sizeof(addr)) == 0 then
        local line = json.encode(cmd) .. "\n"
        ffi.C.send(fd, line, #line, MSG_NOSIGNAL)
        local buf, got = ffi.new("char[4096]"), ""
        -- Never a blocking read: a stuck program must not freeze KOReader.
        for _i = 1, math.ceil((timeout_ms or 2000) / 5) do
            local n = tonumber(ffi.C.recv(fd, buf, 4096, 0))
            if n == 0 then break end
            if n > 0 then
                got = got .. ffi.string(buf, n)
                for l in got:gmatch("([^\n]*)\n") do
                    local ok, t = pcall(json.decode, l)
                    if ok and type(t) == "table" and not t.event then out = t end
                end
                if out then break end
            else
                ffi.C.usleep(5000)
            end
        end
    end
    ffi.C.close(fd)
    return out
end

function Player:_running()
    local r = self:_command({ cmd = "ping" }, 400)
    return r and r.ok
end

function Player:_start(clip)
    if self:_running() then return true end
    for try = 1, 2 do
        if try == 2 then
            logger.warn("ReadAloud: audio program did not answer; starting it again")
            os.execute("killall -9 readaloud-audio 2>/dev/null")
        end
        -- It logs every status question; /tmp is memory, so leave those out.
        os.execute(string.format(
            'rm -f %s; (%s --socket %s --fifo %s --rate %d --channels %d 2>&1 >/dev/null'
                .. ' | grep -v "client \\(connected\\|gone\\)" > %s) &',
            SOCKET, self.program, SOCKET, FIFO, clip.rate, clip.channels, LOG))
        for _i = 1, 40 do
            ffi.C.usleep(50000)
            if self:_running() then
                self.volume_sent = nil
                return true
            end
        end
    end
    return false
end

--- Queue `path` for `token`, followed by `gap_ms` of silence.
-- False when it cannot be queued now (try again later) and "error" when it
-- cannot be played at all.
function Player:queue(token, path, gap_ms)
    local clip = self.wav.info(path)
    if not clip then return false, "error" end
    local last = self.clips[#self.clips]
    if last and (last.rate ~= clip.rate or last.channels ~= clip.channels) then
        return false -- a change of format would cut off what is playing
    end
    if #self.clips == 0 and not self:_start(clip) then return false, "error" end
    if self.volume and self.volume_sent ~= self.volume then
        self:_command({ cmd = "volume", value_x1000 = math.floor(self.volume * 1000 + 0.5) })
        self.volume_sent = self.volume
    end
    local r = self:_command({ cmd = "play", path = path, gap_ms = gap_ms or 0,
        rate = clip.rate, channels = clip.channels }, 8000)
    if not (r and r.ok) then
        logger.warn("ReadAloud: play failed:", r and r.error or "no answer")
        return false, "error"
    end
    clip.token, clip.path, clip.gap_ms = token, path, gap_ms or 0
    clip.from = r.start_ms or 0
    clip.to = clip.from + (r.duration_ms or clip.ms)
    clip.done_at = (r.done_count or 0) + (r.queue or 1)
    table.insert(self.clips, clip)
    self.moved_at, self.failures = now(), 0
    return true
end

function Player:count() return #self.clips end
function Player:last() return self.clips[1] and self.clips[#self.clips].token end

--- What is heard now: token, and how far into its clip (0 to 1).
-- nil when all clips are played.  nil, "dead" when the sound has stopped
-- although there are clips left.
function Player:poll()
    if #self.clips == 0 then return nil end
    local st = self:_command({ cmd = "status" }, 400)
    if not st then
        self.failures = (self.failures or 0) + 1
        if self.failures >= 6 then return nil, "dead" end
        return self.clips[1].token, self.fraction or 0
    end
    self.failures = 0
    local pos, t = st.pos_ms or 0, now()
    if pos ~= self.last_pos then self.last_pos, self.moved_at = pos, t end
    if (st.unpaced or 0) ~= 0 or t - self.moved_at > STALL_S then return nil, "dead" end
    while self.clips[1] do
        local c, nxt = self.clips[1], self.clips[2]
        local over
        if nxt then over = pos >= nxt.from
        else over = pos >= c.to - 60 or st.state == "idle" and (st.done_count or 0) >= c.done_at end
        if not over then
            self.fraction = math.max(0, math.min(1, (pos - c.from) / math.max(1, c.to - c.from)))
            self.at_ms = pos - c.from
            return c.token, self.fraction
        end
        table.remove(self.clips, 1)
    end
    return nil
end

--- Stop at once.  About two seconds are always on their way to the
-- headphones, and the program's own pause would let them play out; so the
-- stream is dropped, and what was not heard yet kept for resume().
function Player:pause()
    self:poll()
    local held = self.clips
    self:stop()
    self.held = held
    if held[1] and (self.at_ms or 0) > held[1].to - held[1].from - 150 then
        table.remove(held, 1) -- it was over
        self.at_ms = 0
    end
    if held[1] then held[1].cut = math.max(0, (self.at_ms or 0) - REWIND_MS) end
end

--- Go on where pause() stopped.  False if there is nothing to go on with.
function Player:resume()
    local held = self.held
    self.held = nil
    if not (held and held[1]) then return false end
    for i, c in ipairs(held) do
        local path = c.path
        if i == 1 and c.cut > 0 and self.wav.cut(path, REST, c.cut) then path = REST end
        if not self:queue(c.token, path, c.gap_ms) then return i > 1 end
        -- A second pause must cut the whole clip again, not the rest of it.
        if path == REST then
            local q = self.clips[#self.clips]
            q.path, q.from = c.path, q.from - c.cut
        end
    end
    return true
end

function Player:stop()
    self.held = nil
    if #self.clips == 0 then return end
    self.clips = {}
    self:_command({ cmd = "stop" })
    self:_command({ cmd = "release" }, 8000)
end

function Player:setVolume(v)
    self.volume = v
    if #self.clips > 0 then
        self:_command({ cmd = "volume", value_x1000 = math.floor(v * 1000 + 0.5) })
        self.volume_sent = v
    end
end

function Player:close()
    self.clips, self.held = {}, nil
    self:_command({ cmd = "shutdown" }, 300)
    os.remove(REST)
end

return Player
