-- Everything a listener does, step by step, against the stand-ins.
return function(ui)
    local UIManager, Screen = require("ui/uimanager"), require("device").screen
    local Event = require("ui/event")
    local p, bad = ui.readaloud, 0
    local r, bar, doc = p.reader, p.bar, ui.document
    local shots = os.getenv("RA_SHOTS")
    local function shot(name) if shots then UIManager:forceRePaint() Screen:shot(shots .. "/" .. name .. ".png") end end
    local function check(ok, name, ...) print((ok and "ok    " or "WRONG ") .. name, ...) if not ok then bad = bad + 1 end end
    local function write(path, s) local f = io.open(path, "w") f:write(s) f:close() end
    local function event(s) local f = io.open("/tmp/sim-events", "a") f:write(s, "\n") f:close() end
    local function tap(act)
        UIManager:forceRePaint()
        for _, c in ipairs(bar.cells) do
            if c.act == act then
                local a = bar:area()
                ui:handleEvent(Event:new("Gesture", { ges = "tap", time = 0, pos = require("ui/geometry"):new{ x = c.x + c.w / 2, y = a.y + a.h / 2, w = 0, h = 0 } }))
                return true
            end
        end
        check(false, "no such button: " .. act)
    end
    local function read(path) local f = io.open(path) local s = f and f:read("*a") or "" if f then f:close() end return s end
    local co
    local function wait(s) UIManager:scheduleIn(s, function() local ok, e = coroutine.resume(co) if not ok then print("RATEST ERROR", e) UIManager:quit() end end) coroutine.yield() end
    local function until_(fn, s) for _ = 1, s * 5 do if fn() then return true end wait(0.2) end return false end
    local function closeAll() if p.notice then UIManager:close(p.notice) p.notice = nil end end

    co = coroutine.create(function()
        local part = os.getenv("RA_PART") -- "1", "2" or all
        if part ~= "2" then
        ui:handleEvent(Event:new("GotoPage", 2)) wait(0.5)
        check(bar:isShown() and r.state == "stopped", "bar there on opening")
        shot("1-idle")
        tap("start")
        check(until_(function() return r.player:count() > 0 end, 5), "reading starts from the bar")
        wait(1.5)
        local first = r.cur
        check(doc:getPageFromXPointer(first.xp0) == 2 and #r.book:boxes(first) > 0, "starts on this page", first.text:sub(1, 50))
        shot("2-reading")
        local n = 0; local seen = {}
        until_(function() if not seen[r.cur] then seen[r.cur] = true n = n + 1 end return n >= 6 end, 25)
        check(n >= 6, "goes from sentence to sentence", n)
        tap("toggle") wait(0.3)
        local at = r.cur
        check(r.state == "paused" and r.player:count() == 0, "pause is immediate")
        shot("3-paused")
        wait(1) tap("toggle") wait(0.5)
        check(r.state == "playing" and r.cur == at and r.player:count() > 0, "goes on at the same sentence")
        -- quick presses
        local want = r.cur
        for _ = 1, 4 do tap("next") want = r.book:next(want) end
        check(r.cur.xp0 == want.xp0, "four quick presses are four sentences")
        check(until_(function() return r.player:count() > 0 end, 5) and r.cur.xp0 == want.xp0, "and it reads from there")
        tap("prev") tap("prev") wait(1.2)
        check(r.cur.xp0 == r.book:prev(r.book:prev(want)).xp0 or r.cur.xp0 == r.book:next(r.book:prev(r.book:prev(want))).xp0, "two back")
        -- page turns by itself
        local page = doc:getCurrentPage()
        check(until_(function() return doc:getCurrentPage() == page + 1 end, 60) and r.following, "turns the page by itself")
        check(r:isVisible(r.cur), "what is read is on screen")
        -- looking elsewhere
        page = doc:getCurrentPage()
        ui:handleEvent(Event:new("GotoPage", page + 5)) wait(1.5)
        check(not r.following and r.state == "playing" and doc:getCurrentPage() == page + 5, "looks elsewhere, reading goes on")
        check(#r.book:boxes(r.cur) == 0, "no highlight on the other page")
        shot("4-away")
        tap("back") wait(0.5)
        check(r.following and r:isVisible(r.cur), "Go back")
        ui:handleEvent(Event:new("GotoPage", page + 6)) wait(0.5)
        tap("here") wait(1)
        check(r.following and doc:getCurrentPage() == page + 6 and r:isVisible(r.cur) and r.state == "playing", "Read from here")
        -- headphone button
        event("BTavrcpCommand 0") check(until_(function() return r.state == "paused" end, 2), "button pauses")
        event("BTavrcpCommand 0") check(until_(function() return r.state == "playing" end, 2), "button goes on")
        until_(function() return r.player:count() > 0 end, 3)
        -- headphones gone and back
        os.remove("/tmp/sim-can-connect")
        write("/tmp/sim-route", "0") event("audioOutputChanged 0")
        check(until_(function() return r.state == "paused" end, 2) and p.notice, "headphones gone: pauses and says so")
        shot("5-lost")
        write("/tmp/sim-route", "1") event("audioOutputChanged 1")
        check(until_(function() return r.state == "playing" and r.player:count() > 0 end, 5), "a mere drop-out: goes on")
        closeAll()
        -- missed event
        write("/tmp/sim-route", "0")
        check(until_(function() return r.state == "paused" end, 9), "gone without a message: noticed all the same")
        closeAll()
        write("/tmp/sim-can-connect", "") r.headphones.tried_at = nil r.start_when_back = nil
        tap("toggle") wait(0.2)
        check(r.state == "paused" and p.notice, "play without headphones: says so")
        check(until_(function() return r.state == "playing" and r.player:count() > 0 end, 7), "connects and starts")
        closeAll()
        -- settings
        p:set("dialogue", "am_michael") p:set("speed", 1.3) r:settingsChanged() wait(2)
        check(r.state == "playing" and read("/tmp/sim-server.log"):find("am_michael 1.3", 1, true), "speed and second voice")
        p:onReadAloudPanel() wait(0.5) shot("6-panel")
        local Panel = require("ui/widget/buttondialog") -- luacheck: ignore
        UIManager:close(UIManager:getTopmostVisibleWidget()) wait(0.3)
        end
        if part == "1" then goto done end
        -- service trouble
        do
        if not r:isActive() then r:start() wait(1) end
        os.execute("rm -rf " .. p.cache.cache_dir .. "/af*")
        write("/tmp/sim-server", "cut") r.voice:forget() r:start(r.book:onPage(doc:getPageXPointer(12))) wait(2.5)
        check(r.player:count() == 0 and r.state == "playing", "half a file is not played")
        write("/tmp/sim-server", "stream")
        check(until_(function() return r.player:count() > 0 end, 8), "then recovers, with a service that streams")
        write("/tmp/sim-server", "401") p:set("speed", 0.9) r:settingsChanged()
        check(until_(function() return r.state == "paused" end, 5) and p.notice, "wrong key: says so") closeAll()
        write("/tmp/sim-server", "down") p:set("speed", 1.1) r:settingsChanged() r:resume()
        check(until_(function() return r.state == "paused" end, 20) and p.notice, "no service: says so and pauses")
        shot("7-noservice") closeAll()
        write("/tmp/sim-server", "") r:resume()
        check(until_(function() return r.state == "playing" and r.player:count() > 0 end, 8), "service back: goes on")
        -- sleep at the end of the chapter
        p:sleepIn("chapter") p.player.at_ms = 0
        local s = r.cur while true do local nx = r.book:next(s) if not nx or r.book:startsChapter(s, nx, ui.toc.toc) then break end s = nx end
        s = r.book:prev(s) r:start(s)
        check(until_(function() return r.state == "paused" end, 25), "sleeps at the end of the chapter", r.cur.text)
        -- end of the book
        s = r.book:at(r.book:last()) r:start(s)
        check(until_(function() return r.state == "stopped" end, 25) and p.notice, "stops at the end of the book") closeAll()
        wait(0.3) shot("8-end")
        -- keep the place
        ui:handleEvent(Event:new("GotoPage", 3)) wait(0.3)
        check(p:_leftPage() == doc:getPageCount(), "remembers where it was", p:_leftPage())
        shot("9-continue") tap("continue") wait(1)
        check(r.state == "playing" and doc:getCurrentPage() == doc:getPageCount(), "Continue")
        tap("stop") wait(0.3) check(r.state == "stopped", "stop")
        -- prepare the book
        p.cache:prepare(doc, p.book) wait(1)
        check(p.cache:isPreparing(doc), "prepares the book", p.cache:progressText(doc))
        until_(function() return (p.cache:progress(doc) or {}).state == "running" end, 5) wait(0.5)
        UIManager:close(UIManager:getTopmostVisibleWidget())
        p:onReadAloudPanel() wait(6.5)
        local said = p.cache:speedText(doc) or ""
        check(said:match("^%d+%.?%d* words per second · %d+ min left"), "tells the speed", said)
        shot("11-preparing") UIManager:close(UIManager:getTopmostVisibleWidget())
        check(until_(function() return (p.cache:progress(doc) or {}).state == "done" end, 45), "prepared", p.cache:progressText(doc))
        write("/tmp/sim-server", "down")
        local miss, x = 0, r.book:at(doc:getPageXPointer(1), true)
        while x do if not r.voice:_playable(r.voice:cachePath(x), true) then miss = miss + 1 end x = r.book:next(x) end
        check(miss == 0, "every sentence is there offline", miss)
        local used p.cache:usage(function(b, n2) used = n2 end) until_(function() return used end, 3)
        check((used or 0) > 100, "counts the kept sentences", used)
        local h = io.popen("find " .. p.cache.cache_dir .. " -name '*.wav' | grep -c .; du -sk " .. p.cache.cache_dir)
        check(h:read("*l") == "0", "all kept clips are packed", h:read("*l")) h:close()
        -- reading from packed clips, away from the service; heard ones removed
        p:set("drop_heard", true)
        ui:handleEvent(Event:new("GotoPage", 4)) wait(0.3) r:readFromHere()
        check(until_(function() return r.player:count() == 3 end, 3), "plays packed clips")
        local s0 = r.cur while #s0.text < 40 do s0 = r.book:next(s0) end
        s = s0 for _ = 1, 45 do r:_dropHeard(s) s = r.book:next(s) end
        check(not r.voice:_playable(r.voice:cachePath(s0), true) and r.voice:_playable(r.voice:cachePath(r.book:prev(s)), true), "heard ones go, the latest stay")
        r:stop()
        local upto, cleared = r.book:onPage(doc:getPageXPointer(9)), nil
        p.cache:clearHeard(p.book, upto, function(k) cleared = k end)
        check(until_(function() return cleared end, 5), "clears what was heard", cleared)
        local left_before, gone_after = 0, 0
        x = r.book:at(doc:getPageXPointer(1), true)
        local past = false
        while x do
            if x.xp0 == upto.xp0 then past = true end
            local there = r.voice:_playable(r.voice:cachePath(x), true)
            if #x.text >= 40 then if past and not there then gone_after = gone_after + 1 elseif not past and there then left_before = left_before + 1 end end
            x = r.book:next(x)
        end
        print("      ", left_before, gone_after)
        check(left_before == 0 and gone_after < 10, "only what lies before is gone")
        p:set("drop_heard", false)
        write("/tmp/sim-server", "")
        tap("hide") wait(0.3) check(not bar:isShown(), "bar can be hidden") shot("10-hidden")
        end
        ::done::
        print("LISTEN", bad == 0 and "ALL PASS" or bad .. " WRONG")
        UIManager:quit()
    end)
    wait = wait
    local ok, e = coroutine.resume(co) if not ok then print("RATEST ERROR", e) UIManager:quit() end
end
