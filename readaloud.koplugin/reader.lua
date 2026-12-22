--[[--
Reads the book aloud: which sentence is heard, what comes next, and how the
page on screen goes with it.

state is "stopped", "playing" or "paused".  `cur` is the sentence heard now.
Reading has its own place in the book; `following` tells whether the screen
goes along with it.  It stops following when the page is turned by hand, and
takes it up again when both meet.
--]]

local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
local logger = require("logger")

local Reader = { state = "stopped", following = true, waiting = false }
Reader.__index = Reader

local TICK = 0.2
local AHEAD = 6          -- sentences asked for in advance
local QUEUED = 3         -- of these, clips handed to the player
local GAP = { piece = 0, sentence = 100, paragraph = 350, chapter = 1200 }

--- `o`: ui, book, voice, player, headphones, settings, and
--  changed(what)  "state", "sentence" or "view" changed: update the display
--  tell(text)     a message for the person
function Reader:new(o)
    setmetatable(o, self)
    o._tick = function() o:_onTick() end
    o._watch = function() o:_onWatch() end
    return o
end

function Reader:isPlaying() return self.state == "playing" end
function Reader:isActive() return self.state ~= "stopped" end

-- ── What is on screen ───────────────────────────────────────────────

local function visible(boxes, screen_h)
    for _, b in ipairs(boxes) do
        if b.h > 0 and b.y + b.h > 0 and b.y < screen_h then return true end
    end
    return false
end

function Reader:isVisible(s)
    return s ~= nil and visible(self.book:boxes(s), Screen:getHeight())
end

--- The top of what is on screen.
function Reader:_viewStart() return self.ui.document:getXPointer() end

function Reader:_goTo(xp)
    if not xp then return end
    self.turning = true
    if self.ui.view.view_mode == "page" then
        local page = self.book:page(xp)
        if page ~= self.ui.document:getCurrentPage() then
            self.ui:handleEvent(Event:new("GotoPage", page))
        end
    else
        self.ui:handleEvent(Event:new("GotoXPointer", xp))
    end
    self.turning = false
end

--- The page or position on screen changed.
function Reader:onView()
    if self.turning or self.state == "stopped" or not self.cur then return end
    local was = self.following
    self.following = self:isVisible(self.cur)
    if was ~= self.following then self.changed("view") end
end

--- Back to the sentence being read.
function Reader:goBack()
    if not self.cur then return end
    self.following = true
    self:_goTo(self:_spokenPlace())
    self.changed("view")
end

--- For a sentence over a page break: the part of it being said now.
function Reader:_spokenPlace()
    local s = self.cur
    local break_at, xp = self:_pageBreak(s)
    if break_at and (self.fraction or 0) >= break_at then return xp end
    return s.xp0
end

--- How far into `s` (0 to 1) the page ends, and where the next one starts.
function Reader:_pageBreak(s)
    if s.break_page_count ~= self.ui.document:getPageCount() then
        s.break_page_count, s.break_at, s.break_xp = self.ui.document:getPageCount(), nil, nil
        local first, last = self.book:pages(s)
        if last > first then
            local xp = self.ui.document:getPageXPointer(first + 1)
            local before = #self.book:_text(s.xp0, xp)
            s.break_at, s.break_xp = before / math.max(1, #s.text), xp
        end
    end
    return s.break_at, s.break_xp
end

-- ── Starting, pausing, stopping ─────────────────────────────────────

--- The sentence to begin with: where reading was left, if that is on this
-- page; else the first one that begins here.
function Reader:placeOnScreen()
    local left = self.ui.doc_settings:readSetting("readaloud_place")
    if left then
        local ok, s = pcall(self.book.at, self.book, left)
        if ok and s and self:isVisible(s) then return s end
    end
    return self.book:onPage(self:_viewStart())
end

function Reader:_ready()
    if not self.voice:configured() then
        self.tell("setup")
        return false
    end
    if not self.headphones:connected() then
        if self.state == "playing" then self:_setState("paused") end
        self:_listen()
        self.headphones:reconnect()
        self.start_when_back = os.time() + 120
        self.tell("no headphones")
        return false
    end
    return true
end

function Reader:start(s)
    s = s or self:placeOnScreen()
    if not s then self.tell("nothing to read") return false end
    if not self:_ready() then
        self.start_at = s
        return false
    end
    self.player:stop()
    self.fraction, self.jump_at = 0, nil
    self.tail, self.far = nil, nil
    self.waiting_since = os.time()
    self:_setCur(s)
    self:_setState("playing")
    self:_listen()
    self:_schedule(0)
    return true
end

--- Follow the headphones' buttons and comings and goings.
function Reader:_listen()
    self.headphones:listen()
    UIManager:unschedule(self._watch)
    UIManager:scheduleIn(0.3, self._watch)
end

function Reader:_onWatch()
    if not self.headphones.listening then return end
    -- While playing, the reading loop does this.
    if self.state ~= "playing" then self.headphones:poll() end
    UIManager:scheduleIn((self.state == "paused" or self.start_when_back) and 0.3 or 2, self._watch)
end

--- Start at the page on screen, leaving the place reading was at.
function Reader:readFromHere()
    local s = self.book:onPage(self:_viewStart())
    if s then
        self.following = true
        self:start(s)
    end
end

function Reader:pause()
    if self.state ~= "playing" then return end
    self.player:pause()
    self:_setState("paused")
    self:save()
end

function Reader:resume()
    if self.state ~= "paused" then return end
    if not self:_ready() then return end
    if not self.stale and self.player:resume() then
        self.tail = self.player:last()
        self:_setState("playing")
        self:_schedule(0)
    else
        self:start(self.cur)
    end
end

function Reader:toggle()
    if self.state == "playing" then self:pause()
    elseif self.state == "paused" then self:resume()
    else self:start() end
end

function Reader:stop()
    if self.state == "stopped" then return end
    self:save()
    self.player:stop()
    self.start_when_back = nil
    self:_setState("stopped")
    self.following, self.waiting = true, false
    self.changed("sentence")
end

function Reader:_setState(state)
    if state == self.state then return end
    self.state = state
    self.stale = nil
    self.start_when_back = nil
    if state ~= "playing" then self.waiting = false end
    self.headphones:tell(state)
    if self.keepAwake then self.keepAwake(state == "playing") end
    self.changed("state")
end

function Reader:save()
    if self.cur then self.ui.doc_settings:saveSetting("readaloud_place", self.cur.xp0) end
end

--- Another voice or speed: say the current sentence again with it.
function Reader:settingsChanged()
    self.voice:forget()
    if self.state == "playing" then self:start(self.cur)
    elseif self.state == "paused" then self.stale = true end
end

--- One sentence on or back.  Quick presses add up; the sound follows once
-- they stop.
function Reader:skip(delta)
    if self.state == "stopped" or not self.cur then return end
    local s
    if delta > 0 then
        s = self.book:next(self.cur)
    elseif not self.jump_at and (self.player.at_ms or 0) > 2500 and self.state == "playing" then
        s = self.cur -- well into it: say this one again first
    else
        s = self.book:prev(self.cur)
    end
    if not s then return end
    self.player:stop()
    self.fraction, self.tail, self.stale = 0, nil, true
    self.player.at_ms = 0
    self.following = true
    self:_setCur(s)
    if self.state == "playing" then
        self.jump_at = true
        UIManager:unschedule(self._tick)
        self:_schedule(0.45)
    end
end

-- ── The loop ────────────────────────────────────────────────────────

function Reader:_schedule(delay)
    UIManager:unschedule(self._tick)
    UIManager:scheduleIn(delay, self._tick)
end

function Reader:_setCur(s)
    local changed = s ~= self.cur
    self.cur = s
    if not self.following and self:isVisible(s) then
        self.following = true
        self.changed("view")
    end
    if self.following and not self:isVisible(s) then self:_goTo(s.xp0) end
    if changed then
        self.said = (self.said or 0) + 1
        if self.said % 10 == 0 then self:save() end
        if self.settings.drop_heard then self:_dropHeard(s) end
    end
    self.changed("sentence")
end

--- Do away with audio once it was heard, but for the last few minutes:
-- going back a little must not need the connection.
local KEEP_HEARD = 40

function Reader:_dropHeard(s)
    self.heard = self.heard or {}
    table.insert(self.heard, s)
    if #self.heard <= KEEP_HEARD then return end
    local old = table.remove(self.heard, 1)
    -- Heard again since, or about to be?
    for _i, h in ipairs(self.heard) do if h.xp0 == old.xp0 then return end end
    self.voice:drop(old)
end

function Reader:_after(s)
    local n = self.book:next(s)
    if not n then return nil end
    local kind = "sentence"
    if s.goes_on then kind = "piece"
    elseif n.para ~= s.para then
        kind = self.book:startsChapter(s, n, self.ui.toc and self.ui.toc.toc) and "chapter" or "paragraph"
    end
    return n, kind
end

function Reader:_onTick()
    if self.state ~= "playing" then return end
    self.headphones:poll()
    if self.state ~= "playing" then return end -- a button paused it
    local ok, err = pcall(self._step, self)
    if not ok then
        logger.warn("ReadAloud:", err)
        self:pause()
        self.tell("error", tostring(err))
        return
    end
    if self.state == "playing" then self:_schedule(TICK) end
end

function Reader:_step()
    self.jump_at = nil
    if self.stale then self.stale, self.tail = nil, nil end
    local s, fraction = self.player:poll()
    if fraction == "dead" then return self:_soundLost() end
    if s then
        self.fraction = fraction
        if s ~= self.cur then self:_setCur(s) end
        if self.waiting then self.waiting = false; self.changed("state") end
        self.waiting_since = nil
        -- Turn the page when the voice gets to the part on the next one.
        local break_at, xp = self:_pageBreak(s)
        if break_at and self.following and fraction >= break_at and s.turned ~= true then
            s.turned = true
            if self.book:page(xp) > self.ui.document:getCurrentPage() then
                self:_goTo(xp)
                self.changed("sentence")
            end
        end
    end
    self:_fill()
end

--- Hand the player what comes next, and ask for some more after that.
function Reader:_fill()
    local before, s, kind = self.tail, nil, nil
    if before then s, kind = self:_after(before) else s = self.cur end
    if self.sleep_at_chapter and kind == "chapter" then
        if self.player:count() == 0 then
            self.sleep_at_chapter = nil
            self:pause()
            self:_setCur(s)
            self.stale = true
            self.changed("state")
        end
        return
    end
    if not s then
        if self.player:count() == 0 then
            self:stop()
            self.tell("end of book")
        end
        return
    end
    self.voice:poll()
    local in_order = true
    for i = 1, AHEAD do
        local path, why = self.voice:get(s, not in_order or self.player:count() >= QUEUED)
        local nxt, nxt_kind = self:_after(s)
        if path and in_order and self.player:count() < QUEUED then
            local queued, bad = self.player:queue(s, path, GAP[nxt_kind or "chapter"])
            if queued then
                self.tail = s
                self.lost = nil
                if s == self.cur then s.turned = nil end
            elseif bad and self.player:count() == 0 then
                return self:_soundLost()
            else
                in_order = false
            end
        else
            in_order = false
        end
        if i == 1 and not path and self.player:count() == 0 then self:_stuck(why) end
        if self.state ~= "playing" or not nxt
            or self.sleep_at_chapter and nxt_kind == "chapter" then return end
        s = nxt
    end
    if in_order == false or self.player:count() >= QUEUED then self:_askFurther(s) end
end

--- With the next sentences here, get more while the connection is there:
-- about `ahead` sentences, one at a time, so a short loss goes unnoticed.
function Reader:_askFurther(s)
    if self.voice.running > 0 or not self.far then
        if not self.far then self.far, self.far_n = s, 0 end
        return
    end
    local ahead = self.settings.ahead or 100
    if self.far_n >= ahead then
        -- Measured from where reading is by now, every so often.
        if self.said_at_far and (self.said or 0) - self.said_at_far >= 10 then self.far = nil end
        return
    end
    for _i = 1, 20 do
        if not self.voice:get(self.far, true) then return end
        self.far = self.book:next(self.far)
        self.far_n = self.far_n + 1
        self.said_at_far = self.said or 0
        if not self.far then self.far_n = ahead; self.far = s return end
    end
end

--- Nothing to play: the next clip is not here yet.
function Reader:_stuck(why)
    local now = os.time()
    self.waiting_since = self.waiting_since or now
    if not self.waiting and now - self.waiting_since >= 1 then
        self.waiting = true
        self.changed("state")
    end
    local patience = why == "refused" and 0 or why and 12 or 60
    if now - self.waiting_since > patience then
        self:pause()
        self.stale = true
        self.voice:forget()
        self.tell("no voice", why or "unreachable")
    end
end

--- The sound stopped: headphones gone, or the audio program failed.
function Reader:_soundLost()
    if not self.headphones:connected() then return self:onHeadphones("lost") end
    self.lost = (self.lost or 0) + 1
    logger.warn("ReadAloud: sound stopped, attempt", self.lost)
    if self.lost > 2 then
        self.lost = nil
        self:pause()
        self.stale = true
        return self.tell("no sound")
    end
    self.player:stop()
    self.tail = nil
end

--- What the headphones did.
function Reader:onHeadphones(event)
    if event == "toggle" then
        if self.state == "stopped" then return end
        self:toggle()
    elseif event == "pause" then self:pause()
    elseif event == "next" then self:skip(1)
    elseif event == "prev" then self:skip(-1)
    elseif event == "lost" then
        if self.state == "playing" then
            self:pause()
            self.stale = true
            self.start_when_back = os.time() + 20 -- a mere drop-out: go on
            self.headphones:reconnect()
            self.tell("headphones lost")
        else
            self.stale = true
        end
    elseif event == "back" then
        local until_when = self.start_when_back
        if not until_when then return end
        self.start_when_back = nil
        self.tell("headphones back")
        if os.time() < until_when then
            UIManager:scheduleIn(1.5, function()
                if self.closed then return end
                if self.state == "paused" then self:resume()
                elseif self.state == "stopped" then self:start(self.start_at) end
            end)
        end
    end
end

function Reader:close()
    self.closed = true
    self:stop()
    UIManager:unschedule(self._tick)
    UIManager:unschedule(self._watch)
    self.player:close()
    self.headphones:close()
end

return Reader
