--[[--
Bluetooth headphones on a Kindle: are they there, their buttons, and
getting them back.

The Kindle's own services say what happens on its message bus (lipc).  A
background listener writes that to a file, which poll() reads.
What each message means was found out on a Paperwhite 12 (firmware 5.20).
--]]

local logger = require("logger")

local H = {}
H.__index = H

local EVENTS = "/tmp/readaloud-events.log"
local PIDS = "/tmp/readaloud-events.pids"
local SERVICES = { "com.lab126.audiomgrd", "com.lab126.btfd" }

--- `supported`: false makes every call do nothing and connected() true.
-- on_event("toggle" | "pause" | "next" | "prev" | "lost" | "back").
function H:new(supported, on_event)
    return setmetatable({ supported = supported, on_event = on_event, names = { ["0"] = "play" } }, self)
end

local function capture(cmd)
    local h = io.popen(cmd .. " 2>/dev/null")
    local s = h and h:read("*a") or ""
    if h then h:close() end
    return s
end

function H:connected()
    if not self.supported then return true end
    return tonumber(capture("lipc-get-prop com.lab126.audiomgrd audioOutputConnected"):match("%d+")) == 1
end

--- Connect the paired headphones, in the background; "back" tells when.
-- Not with the system's own "ensure connection": that opens a window which
-- cannot show over KOReader and blocks every later attempt.
function H:reconnect()
    if not self.supported then return end
    local now = os.time()
    if self.tried_at and now - self.tried_at < 8 then return end
    self.tried_at = now
    os.execute([[(
        up() { [ "$(lipc-get-prop com.lab126.audiomgrd audioOutputConnected 2>/dev/null)" = 1 ]; }
        [ "$(lipc-get-prop com.lab126.btfd BTstate)" = 0 ] && lipc-set-prop com.lab126.btfd BTenable '1:1' && sleep 2
        for a in $(lipc-hash-prop com.lab126.btfd ListPaired | grep -o '[0-9A-Fa-f:]\{17\}'); do
            up && break
            lipc-set-prop com.lab126.btfd Connect "$a"
            for i in 1 2 3 4 5 6; do sleep 1; up && break; done
        done
    ) >/dev/null 2>&1 &]])
end

function H:listen()
    if not self.supported or self.listening then return end
    self:_stopListeners() -- left over from a crash
    self.listening, self.pos = true, 0
    os.execute(": > " .. EVENTS)
    for _, svc in ipairs(SERVICES) do
        os.execute(string.format("lipc-wait-event -m %s '*' >> %s 2>/dev/null & echo $! >> %s",
            svc, EVENTS, PIDS))
    end
end

function H:_stopListeners()
    os.execute("[ -f " .. PIDS .. " ] && kill -9 $(cat " .. PIDS .. ") 2>/dev/null; rm -f " .. PIDS)
end

function H:close()
    if not self.listening then return end
    self.listening = false
    self:tell("stopped")
    self:_stopListeners()
    os.remove(EVENTS)
end

--- Button commands come as numbers; the system log has the names.
function H:_name(code)
    if not self.names[code] then
        local line = capture("tail -n 400 /var/log/messages | grep 'HandleAvrcpCommand:cmd=' | tail -n 1")
        local name = line:match("cmd=([%w_ ]+)")
        if not name then return "" end
        self.names[code] = name:lower()
    end
    return self.names[code]
end

function H:_button(code)
    local n = self:_name(code)
    logger.info("ReadAloud: headphone button", code, n)
    if n:find("next") or n:find("forward") then return "next" end
    if n:find("prev") or n:find("backward") or n:find("rewind") then return "prev" end
    if n:find("stop") or n:find("pause") and not n:find("play") then return "pause" end
    -- Headphones often send Play for every press.
    if n:find("play") then return "toggle" end
end

--- Pass on what happened since the last call.
function H:poll()
    if not self.listening then return end
    local f = io.open(EVENTS, "r")
    if not f then return end
    local size = f:seek("end")
    if size == self.pos then f:close() return end
    f:seek("set", self.pos)
    local new = f:read("*a") or ""
    f:close()
    new = new:match("^.*\n") or "" -- only whole lines
    self.pos = self.pos + #new
    if self.pos > 200000 then
        os.execute(": > " .. EVENTS)
        self.pos = 0
    end
    for line in new:gmatch("[^\n]+") do
        local code = line:match("BTavrcpCommand%s+(%-?%d+)")
        local route = line:match("audioOutputChanged%s+(%d+)")
        local event
        if code then event = self:_button(code)
        elseif route then
            self.told = nil
            event = route == "0" and "lost" or "back"
        end
        if event then self.on_event(event) end
    end
end

--- Tell the headphones "playing", "paused" or "stopped", which decides what
-- their button sends next.
function H:tell(state)
    if not self.supported or self.told == state then return end
    self.told = state
    local n = ({ stopped = 1, paused = 2, playing = 3 })[state]
    os.execute("(echo '{ playbackState = (" .. n .. "), currentPosition = (0) }'"
        .. " | lipc-hash-prop com.lab126.btfd BTplaybackData) >/dev/null 2>&1 &")
end

return H
