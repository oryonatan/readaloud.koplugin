--[[--
Turns sentences into sound files, through a speech service.

Any service that speaks the OpenAI speech format will do; the server that
comes with this plugin adds a second voice for dialogue and lets the
sentence being listened to go before a book being prepared.

Every sentence is kept in a cache, by voice, speed and text.  get() only
looks there and starts a request in the background if need be, so KOReader
never waits for the network.
--]]

local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local md5 = require("ffi/sha2").md5

local Voice = {}
Voice.__index = Voice

local WORK = "/tmp/readaloud"
local MAX_RUNNING = 2
local OFFLINE_S = 60
local ODD_AFTER_S = 45 -- a request silent for this long is given up

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
Voice.shq = shq

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end
Voice.readFile = readFile

local function writeFile(path, s)
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(s)
    f:close()
    return true
end
Voice.writeFile = writeFile

local function exists(path) return lfs.attributes(path, "mode") == "file" end

--- `opts`: dir (of the plugin), cache_dir, wav and opus
-- (modules), libopus (path of the library), espeak (folder of an
-- on-device voice, or nil); `settings`: url, token, model, voice, dialogue, speed.
function Voice:new(opts, settings)
    local o = setmetatable({ asked = {}, active = {}, running = 0 }, self)
    for k, v in pairs(opts) do o[k] = v end
    o.settings = settings
    o.can_unpack = o.opus.load(o.libopus)
    if not o.can_unpack then logger.warn("ReadAloud: libopus does not load; keeping clips uncompressed") end
    lfs.mkdir(WORK)
    os.execute("chmod 700 " .. WORK .. "; rm -f " .. WORK .. "/*.json " .. WORK .. "/play-*")
    return o
end

--- "192.168.1.5:8880" or a full address -> base address without /v1.
function Voice.cleanUrl(url)
    url = (url or ""):gsub("%s+", "")
    if url == "" then return "" end
    if not url:match("^https?://") then url = "http://" .. url end
    url = url:gsub("/audio/speech/?$", ""):gsub("/+$", ""):gsub("/v1$", "")
    return url
end

function Voice:configured() return Voice.cleanUrl(self.settings.url) ~= "" end

local function speechText(s, two_voices)
    if two_voices then return s.speech end
    return s.text
end

local function hasDialogue(s) return s.speech ~= s.text end

--- Where sentence `s` is, or will be, kept; and what to ask for.
function Voice:_place(s, one_voice)
    local set = self.settings
    local voice = set.voice or "af_heart"
    local second = set.dialogue
    if one_voice or not second or second == "" or second == voice or not hasDialogue(s) then
        second = nil
    end
    local text = speechText(s, second)
    local speed = string.format("%.2f", set.speed or 1)
    local id = second and voice .. "+" .. second or voice
    if set.model and set.model ~= "" then id = set.model .. "@" .. id end
    id = id:gsub("[^%w_%+%-%.@]", "_")
    local key = md5(id .. "|" .. speed .. "|" .. text)
    return string.format("%s/%s/%s/%s.wav", self.cache_dir, id, key:sub(1, 2), key), {
        model = set.model and set.model ~= "" and set.model or "kokoro",
        input = text, voice = voice, dialogue_voice = second,
        speed = tonumber(speed), response_format = "wav",
    }, key
end

function Voice:cachePath(s) return (self:_place(s)) end

local function packed(path) return (path:gsub("%.wav$", ".opus")) end

--- Forget the kept clip of `s`.  Short sentences stay: they come up again
-- and again ("No."), and take next to no space.
function Voice:drop(s)
    if #s.text < 40 then return end
    local path, _body, key = self:_place(s)
    os.remove(path)
    os.remove(packed(path))
    self.asked[key] = nil
end

--- What fetch.sh needs in its environment.
function Voice:fetchEnv()
    if not (self.settings.pack and self.can_unpack) then return "" end
    return "READALOUD_PACK=" .. shq(self.dir) .. " READALOUD_OPUS=" .. shq(self.libopus) .. " "
end
function Voice:bookLine(s)
    local path, body = self:_place(s)
    return path .. "\t" .. json.encode(body)
end

--- curl settings: the address and the headers, readable only by us.
-- `kind`: "live"; "batch" for a book, one by one; "many" for a book, many
-- sentences in one request.
function Voice:curlConf(kind)
    local set = self.settings
    local path = WORK .. "/curl-" .. kind
    local lines = {
        'url = "' .. Voice.cleanUrl(set.url):gsub('["\\]', "") .. '/v1/audio/'
            .. (kind == "many" and "batch?format=" .. (self.settings.pack and self.can_unpack and "opus" or "wav") or "speech") .. '"',
        'header = "Content-Type: application/json"',
        'header = "X-TTS-Priority: ' .. (kind == "live" and kind or "batch") .. '"',
        "connect-timeout = 5", "max-time = " .. (kind == "many" and 180 or 40),
    }
    if set.token and set.token ~= "" then
        table.insert(lines, 'header = "Authorization: Bearer ' .. set.token:gsub('["\\%c]', "") .. '"')
    end
    for _, ca in ipairs{ "data/ca-bundle.crt", "/etc/ssl/certs/ca-certificates.crt" } do
        if exists(ca) then table.insert(lines, 'cacert = "' .. ca .. '"') break end
    end
    writeFile(path, table.concat(lines, "\n") .. "\n")
    os.execute("chmod 600 " .. path)
    return path
end

--- A file to play for the clip kept at `path`, or nil.  Packed clips are
-- unpacked, unless it is only asked whether they are there (`peek`).
function Voice:_playable(path, peek)
    local p = packed(path)
    if self.can_unpack and exists(p) then
        if peek then return p end
        local out = WORK .. "/play-" .. path:match("([^/]+)$")
        self.unpacked = self.unpacked or {}
        if exists(out) then
            for i, u in ipairs(self.unpacked) do -- used again: last to go
                if u == out then table.insert(self.unpacked, table.remove(self.unpacked, i)) break end
            end
            return out
        end
        if self.opus.unpack(self.wav, p, out) then
            -- /tmp is memory: keep what is playing and queued, and a few more.
            table.insert(self.unpacked, out)
            if #self.unpacked > 8 then os.remove(table.remove(self.unpacked, 1)) end
            return out
        end
        os.remove(p)
    end
    return self:_usable(path) and path or nil
end

--- Is this file whole?  Files cut short are thrown away.
function Voice:_usable(path)
    if not exists(path) then return false end
    local w = self.wav.info(path)
    if not w or w.short then
        logger.warn("ReadAloud: dropping a damaged clip", path)
        os.remove(path)
        return false
    end
    if w.streamed then
        -- No length in the header (common with streamed speech): give it one.
        if self.wav.cut(path, path .. ".fix", 0) then os.rename(path .. ".fix", path) end
    end
    return true
end

local WHY = {
    [6] = "unreachable", [7] = "unreachable", [28] = "unreachable",
    [35] = "unreachable", [52] = "unreachable", [56] = "unreachable",
}

local function readError(path)
    local e = readFile(path .. ".err")
    if not e then return nil end
    local rc, code, rest = e:match("^(%d+) (%d+) ?(.*)")
    rc, code = tonumber(rc) or 1, tonumber(code) or 0
    if rc ~= 0 then return WHY[rc] or "curl error " .. rc end
    if code == 401 or code == 403 then return "refused" end
    if code == 200 then return "not audio" end
    return "HTTP " .. code .. " " .. rest:gsub("%s+", " "):sub(1, 120)
end

--- Has this request ended, and how?
function Voice:_look(ask, path, key)
    local now, failed = os.time(), readError(path)
    if exists(path) or exists(packed(path)) then
        ask.done, self.offline_until = true, nil
    elseif failed or now - ask.at > ODD_AFTER_S then
        ask.why = failed or "unreachable"
        ask.tries = ask.tries + 1
        ask.next_at = now + math.min(2 ^ ask.tries, 30)
        os.remove(path .. ".err")
        logger.warn("ReadAloud: no speech:", ask.why)
        if ask.why == "unreachable" then self.offline_until = now + OFFLINE_S end
    else
        return
    end
    ask.at = nil
    self.active[key] = nil
    self.running = self.running - 1
end

--- Look after requests nobody waits for any more (skipped sentences).
function Voice:poll()
    for key, a in pairs(self.active) do self:_look(a[1], a[2], key) end
end

--- The clip for `s` if it is there: path.  Otherwise nil and, once a request
-- for it has failed, why ("unreachable", "refused", ...).
-- With `peek` the path only tells that it is there; do not play it.
function Voice:get(s, peek)
    local path, body, key = self:_place(s)
    local ask = self.asked[key]
    if not ask or ask.done then
        local file = self:_playable(path, peek)
        if file then
            if not ask then
                -- Played now: last in line when the cache is trimmed.
                self.asked[key] = { done = true }
                lfs.touch(exists(path) and path or packed(path))
            end
            return file
        end
        ask = { tries = 0, next_at = 0 }
        self.asked[key] = ask
    end
    local now = os.time()
    if ask.at then
        self:_look(ask, path, key)
        if ask.done then return self:_playable(path, peek) end
    end
    if ask.why or self.offline_until and now < self.offline_until then
        local other = self:_standIn(s, key, ask.why or "unreachable")
        if other then return other end
    end
    if not ask.at and now >= ask.next_at and self.running < MAX_RUNNING and self:configured() then
        ask.at = now
        self.running = self.running + 1
        self.active[key] = { ask, path }
        local req = WORK .. "/" .. key .. ".json"
        os.remove(path .. ".err")
        writeFile(req, json.encode(body))
        os.execute(string.format("%ssh %s one %s %s %s >/dev/null 2>&1 &", self:fetchEnv(),
            shq(self.dir .. "/bin/fetch.sh"), self:curlConf("live"), shq(req), shq(path)))
    end
    return nil, ask.why
end

--- Without the service: this sentence in one voice if that is in the cache,
-- else the on-device voice, where there is one.
function Voice:_standIn(s, key, why)
    if why ~= "unreachable" then return nil end
    if hasDialogue(s) and (self.settings.dialogue or "") ~= "" then
        local single = self:_playable((self:_place(s, true)))
        if single then return single end
    end
    local e = self.espeak
    if not e then return nil end
    local out = WORK .. "/say-" .. key .. ".wav"
    if exists(out) then return out end
    self.saying = self.saying or {}
    if self.saying[key] and os.time() - self.saying[key] < 10 then return nil end
    self.saying[key] = os.time()
    writeFile(out .. ".txt", s.text)
    -- /tmp is memory on a Kindle: keep only the last few.
    os.execute(string.format("(ls -t %s/say-*.wav | tail -n +8 | xargs rm -f; "
        .. "LD_LIBRARY_PATH= ESPEAK_DATA_PATH=%s/share %s --library-path %s/lib %s/bin/espeak-ng "
        .. "-v en-us -s %d -w %s.part -f %s.txt && mv %s.part %s; rm -f %s.txt) >/dev/null 2>&1 &",
        WORK, shq(e), shq(e .. "/lib/ld-linux-armhf.so.3"), shq(e), shq(e),
        math.floor(175 * (self.settings.speed or 1)), out, out, out, out, out))
    return nil
end

--- Settings changed, or the reader moved: forget what was asked for.
function Voice:forget()
    self.asked, self.active, self.running, self.offline_until = {}, {}, 0, nil
end

-- ── Asking the service about itself (these wait a few seconds) ──────

function Voice:_curlGet(what)
    local set = self.settings
    local auth = ""
    if set.token and set.token ~= "" then
        local p = WORK .. "/curl-auth"
        writeFile(p, 'header = "Authorization: Bearer ' .. set.token:gsub('["\\%c]', "") .. '"\n')
        os.execute("chmod 600 " .. p)
        auth = " -K " .. p
    end
    local h = io.popen("curl -s --connect-timeout 3 --max-time 6" .. auth .. " "
        .. shq(Voice.cleanUrl(set.url) .. what) .. " -w '\\n%{http_code}' 2>/dev/null")
    local all = h and h:read("*a") or ""
    if h then h:close() end
    local body, code = all:match("^(.*)\n(%d+)%s*$")
    return body or "", tonumber(code) or 0
end

--- { online, dialogue } : can it be reached, does it do dialogue?
function Voice:check()
    local body, code = self:_curlGet("/health")
    return { online = code > 0, ours = code == 200 and body:find('"ok"') ~= nil,
             dialogue = body:match('"dialogue":%s*true') ~= nil }
end

local OPENAI = { "alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer" }
local KOKORO = { "af_heart", "af_bella", "af_nicole", "af_sarah", "af_sky", "am_michael",
    "am_adam", "am_fenrir", "bf_emma", "bf_isabella", "bm_george", "bm_fable" }

--- Voices to choose from, and whether the service itself named them.
function Voice:voices()
    local body, code = self:_curlGet("/v1/audio/voices")
    local list = {}
    if code == 200 then
        local ok, t = pcall(json.decode, body)
        for _, v in ipairs(ok and type(t) == "table" and (t.voices or t) or {}) do
            local id = type(v) == "table" and (v.id or v.name) or v
            if type(id) == "string" then table.insert(list, id) end
        end
    end
    if #list > 0 then return list, true end
    return (self.settings.url or ""):find("openai%.com") and OPENAI or KOKORO, false
end

return Voice
