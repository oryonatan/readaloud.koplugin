--[[--
The kept sentences: preparing a whole book ahead, and not growing for ever.
--]]

local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local _ = require("gettext")
local T = require("ffi/util").template
local time = require("ui/time")

local Cache = {}
Cache.__index = Cache

Cache.LIMITS = { 512, 1024, 2048, 5120, 10240, 0 } -- MB; 0: none
Cache.DEFAULT_LIMIT = 2048

local function readFile(path)
    local f = io.open(path)
    local text = f and f:read("*a") or ""
    if f then f:close() end
    return text
end

--- Where speech is kept, below KOReader's own folder.  The dot matters: it
-- is thousands of small files, and home screens that look for books
-- everywhere skip such folders.  Before 0.1.1 there was no dot; what was
-- prepared then moves along.
function Cache.folder(data)
    local now, before = data .. "/.readaloud-cache", data .. "/readaloud-cache"
    if lfs.attributes(now) or not lfs.attributes(before) then return now end
    local books = before .. "/books/"
    if lfs.attributes(books, "mode") == "directory" then
        for name in lfs.dir(books) do
            local list = name:match("^(.*)%.progress$")
            if list and readFile(books .. name):find(" running", 1, true) then
                local pid = tonumber(readFile(books .. list .. ".pid"))
                -- Still being filled in the background: next time, then.
                if pid and lfs.attributes("/proc/" .. pid, "mode") then return before end
            end
        end
    end
    return os.rename(before, now) and now or before
end

--- `o`: dir (of the plugin), cache_dir, voice, settings, tell(text)
function Cache:new(o)
    setmetatable(o, self)
    lfs.mkdir(o.cache_dir)
    lfs.mkdir(o.cache_dir .. "/books")
    return o
end

--- Do `fn` in small steps between other work.
local function inSteps(fn)
    local co = coroutine.create(fn)
    local function step()
        local ok, err = coroutine.resume(co)
        if not ok then logger.warn("ReadAloud: cache:", err) return end
        if coroutine.status(co) ~= "dead" then UIManager:scheduleIn(0.05, step) end
    end
    UIManager:scheduleIn(0.1, step)
end

function Cache.sizeText(bytes)
    if bytes >= 2 ^ 30 then return string.format("%.1f GB", bytes / 2 ^ 30) end
    return string.format("%.0f MB", bytes / 2 ^ 20)
end

function Cache.limitText(mb)
    return mb == 0 and _("no limit") or Cache.sizeText(mb * 2 ^ 20)
end

function Cache:limit() return self.settings.cache_limit or Cache.DEFAULT_LIMIT end

function Cache:_list(document) return self.cache_dir .. "/books/" .. md5(document.file) .. ".list" end

--- Voice and speed, to tell whether a prepared book is still the right one.
function Cache:_tag()
    local s = self.settings
    return table.concat({ s.model or "", s.voice or "", s.dialogue or "", string.format("%.2f", s.speed or 1) }, "|")
end

--- nil, or { done, total, failed, state }; state is collecting, running,
-- done, stopped, offline or outdated.
function Cache:progress(document)
    if self.collecting then return { done = 0, total = 0, failed = 0, state = "collecting" } end
    local list = self:_list(document)
    local d, t, x, st, w = (self.voice.readFile(list .. ".progress") or ""):match("(%d+) (%d+) (%d+) (%a+) ?(%d*)")
    if not d then return nil end
    local p = { done = tonumber(d), total = tonumber(t), failed = tonumber(x), state = st,
                words = tonumber(w) or 0 }
    if st == "running" then
        local pid = tonumber(self.voice.readFile(list .. ".pid") or "")
        if not pid or not lfs.attributes("/proc/" .. pid, "mode") then p.state = "stopped" end
    elseif self.voice.readFile(list .. ".voice") ~= self:_tag() then
        p.state = "outdated"
    end
    return p
end

function Cache:isPreparing(document)
    local p = self:progress(document)
    return p ~= nil and (p.state == "running" or p.state == "collecting")
end

--- One line about it for the panel.
function Cache:progressText(document)
    local p = self:progress(document)
    if not p or p.state == "outdated" then return _("Prepare this book for offline reading") end
    if p.state == "collecting" then return _("Preparing… tap to stop") end
    local pct = p.total > 0 and math.floor(p.done * 100 / p.total) or 0
    if p.state == "running" then
        return T(_("Preparing: %1%"), pct) .. " — " .. _("tap to stop")
    elseif p.state == "done" and p.failed == 0 then
        return _("Prepared for offline reading ✓")
    elseif p.state == "done" then
        return T(_("Prepared, %1 sentences missing — tap to retry"), p.failed)
    elseif p.state == "offline" then
        return T(_("Stopped at %1%: no connection — tap to go on"), pct)
    end
    return T(_("Prepared up to %1% — tap to go on"), pct)
end

--- How fast it goes right now, and how long it will take; nil when that is
-- not known.  Measured over the last half minute or so of asking.
function Cache:speedText(document)
    local p = self:progress(document)
    if not p or p.state ~= "running" then self.samples = nil return nil end
    local s, now = self.samples or {}, os.time()
    if s[1] and (s[1].total ~= p.total or s[#s].done > p.done) then s = {} end
    if not s[1] or s[#s].at < now then
        table.insert(s, { at = now, done = p.done, words = p.words, total = p.total })
    end
    while #s > 2 and now - s[2].at >= 30 do table.remove(s, 1) end
    self.samples = s
    local dt = now - s[1].at
    if dt < 5 then return _("Measuring the speed…") end
    local wps, sps = (p.words - s[1].words) / dt, (p.done - s[1].done) / dt
    if sps <= 0 then return T(_("%1 words per second"), 0) end
    local min = math.ceil((p.total - p.done) / sps / 60)
    return T(_("%1 words per second"), wps < 10 and string.format("%.1f", wps) or math.floor(wps + 0.5))
        .. " · " .. (min < 60 and T(_("%1 min left"), min)
            or T(_("%1 h %2 min left"), math.floor(min / 60), min % 60))
end

--- Remove the audio of everything before sentence `upto`.
function Cache:clearHeard(book, upto, done)
    inSteps(function()
        local s, n = book:at(book.doc:getPageXPointer(1), true), 0
        while s and s.xp0 ~= upto.xp0 and book.doc:compareXPointers(s.xp0, upto.xp0) == 1 do
            self.voice:drop(s)
            n = n + 1
            if n % 20 == 0 then coroutine.yield() end
            s = book:next(s)
        end
        done(n)
    end)
end

--- Collect the sentences a bit at a time (reading and page turns go on),
-- then leave the fetching to a background script.
function Cache:prepare(document, book)
    if self:isPreparing(document) then return end
    local list = self:_list(document)
    local seen, n, bytes = {}, 0, 0
    local f = io.open(list .. ".new", "w")
    if not f then self.tell(_("Cannot write to the cache folder.")) return end
    local from = document:getXPointer()
    local slice = time.now()
    local work = coroutine.create(function()
        book:eachLine(from, function(line)
            for _i, piece in ipairs(book.splitter.split(line)) do
                local out = self.voice:bookLine(piece)
                local key = out:match("([^/]+)%.wav\t")
                if not seen[key] then
                    seen[key] = true
                    f:write(out, "\n")
                    n, bytes = n + 1, bytes + #piece.text
                end
            end
            if time.to_ms(time.now() - slice) > 80 then coroutine.yield() end
        end, self.settings.drop_heard) -- what is behind would only be removed again
    end)
    self.collecting = true
    local function step()
        if not self.collecting then f:close() os.remove(list .. ".new") return end
        slice = time.now()
        local ok, err = coroutine.resume(work)
        if ok and coroutine.status(work) ~= "dead" then
            UIManager:scheduleIn(0.05, step)
            return
        end
        self.collecting = nil
        f:close()
        if not ok or n == 0 then
            logger.warn("ReadAloud: preparing failed:", err)
            self.tell(_("Could not prepare this book."))
            return
        end
        os.rename(list .. ".new", list)
        self.voice.writeFile(list .. ".voice", self:_tag())
        os.remove(list .. ".stop")
        self.samples = nil
        local q = self.voice.shq
        self.voice.writeFile(list .. ".progress", "0 " .. n .. " 0 running 0")
        os.execute(string.format("%sREADALOUD_BATCH=%s nice -n 10 sh %s list %s %s >/dev/null 2>&1 & echo $! > %s",
            self.voice:fetchEnv(), self.voice:curlConf("many"), q(self.dir .. "/bin/fetch.sh"), self.voice:curlConf("batch"), q(list), q(list .. ".pid")))
        -- 48 kB a second, packed a twelfth of that; some 14 letters a second.
        local need = bytes / 14 * (self.settings.pack and 4200 or 48000) / (self.settings.speed or 1)
        local text = T(_("Preparing %1 sentences in the background, about %2. Keep the Kindle awake and on Wi-Fi; reading can go on meanwhile."),
            n, Cache.sizeText(need))
        local limit = self:limit() * 2 ^ 20
        if limit > 0 and need > limit * 0.8 then
            text = text .. "\n\n" .. T(_("That is close to or over the space limit (%1). Raise the limit in the settings, or parts will be removed again."),
                Cache.limitText(self:limit()))
        end
        self.tell(text)
    end
    step()
end

function Cache:stopPreparing(document)
    if self.collecting then self.collecting = nil return end
    self.voice.writeFile(self:_list(document) .. ".stop", "")
end

--- All clips: { path, size, time }.  Yields now and then inside a coroutine.
function Cache:_files()
    local out, n = {}, 0
    local function walk(dir, depth)
        local ok, iter, state = pcall(lfs.dir, dir)
        if not ok then return end
        for name in iter, state do
            if name:sub(1, 1) ~= "." and name ~= "books" then
                local path = dir .. "/" .. name
                local a = lfs.attributes(path)
                if a and a.mode == "directory" and depth < 2 then walk(path, depth + 1)
                elseif a and a.mode == "file" and (name:match("%.wav") or name:match("%.opus")) then
                    table.insert(out, { path = path, size = a.size, time = a.modification })
                end
                n = n + 1
                if n % 200 == 0 and coroutine.running() then coroutine.yield() end
            end
        end
    end
    walk(self.cache_dir, 0)
    return out
end

--- Remove what was played longest ago until the limit is kept.
function Cache:trim()
    local limit = self:limit() * 2 ^ 20
    if limit <= 0 or self.trimming then return end
    self.trimming = true
    inSteps(function()
        local files, total = self:_files(), 0
        for _i, f in ipairs(files) do total = total + f.size end
        if total > limit then
            table.sort(files, function(a, b) return a.time < b.time end)
            for i, f in ipairs(files) do
                if total <= limit * 0.9 then break end
                os.remove(f.path)
                total = total - f.size
                if i % 100 == 0 then coroutine.yield() end
            end
        end
        self.trimming = nil
    end)
end

--- done(bytes, count)
function Cache:usage(done)
    inSteps(function()
        local files, total = self:_files(), 0
        for _i, f in ipairs(files) do total = total + f.size end
        done(total, #files)
    end)
end

function Cache:clear(done)
    inSteps(function()
        for i, f in ipairs(self:_files()) do
            os.remove(f.path)
            if i % 100 == 0 then coroutine.yield() end
        end
        os.execute("rm -f " .. self.voice.shq(self.cache_dir) .. "/books/*")
        self.voice:forget()
        done()
    end)
end

return Cache
