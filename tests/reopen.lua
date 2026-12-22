-- Taps outside the bar keep their meaning; a book closed or laid out anew in mid-sentence.
local UIManager, Event = require("ui/uimanager"), require("ui/event")
local Geom = require("ui/geometry")
local bad = 0
local function check(ok, name, ...) print((ok and "ok    " or "WRONG ") .. name, ...) if not ok then bad = bad + 1 end end
local co
local function wait(s) UIManager:scheduleIn(s, function() local ok, e = coroutine.resume(co) if not ok then print("RATEST ERROR", e) UIManager:quit() end end) coroutine.yield() end
return function(ui)
    if _G.__ra_second then return _G.__ra_second(ui) end
    co = coroutine.create(function()
        local doc, r, p = ui.document, ui.readaloud.reader, ui.readaloud
        local function tap(x, y) ui:handleEvent(Event:new("Gesture", { ges = "tap", time = 0, pos = Geom:new{ x = x, y = y, w = 0, h = 0 } })) end
        ui:handleEvent(Event:new("GotoPage", 2)) wait(0.3)
        tap(1100, 1300) wait(0.3)
        check(doc:getCurrentPage() == 3, "a tap above the bar turns the page", doc:getCurrentPage())
        tap(640, 1600) wait(0.3)
        check(r.state == "playing" and doc:getCurrentPage() == 3, "a tap on the bar does not")
        wait(2)
        local s = r.cur
        ui:handleEvent(Event:new("SetFontSize", 30)) wait(1.5)
        check(r.state == "playing", "font size changed: goes on")
        check(r:isVisible(r.cur) or not r.following, "and the bar tells where", r.following)
        r:goBack() wait(0.3) check(r:isVisible(r.cur) and r.following, "Go back finds it in the new layout")
        r:pause() r:resume() wait(1)
        local place = r.cur.xp0
        _G.__ra_second = function(ui2)
            co = coroutine.create(function()
                wait(0.5)
                local r2 = ui2.readaloud.reader
                check(r2 ~= r and r.closed and r.state == "stopped" and r2.state == "stopped", "reopened: old one closed")
                check(not r.headphones.listening, "listeners stopped")
                local left = ui2.doc_settings:readSetting("readaloud_place")
                check(left ~= nil, "place kept", left, place)
                r2:toggle() wait(1.5)
                check(r2.state == "playing" and r2.player:count() > 0, "reads again")
                print("LISTEN reopen", bad == 0 and "ALL PASS" or bad .. " WRONG")
                UIManager:quit()
            end)
            coroutine.resume(co)
        end
        check(r.state == "playing", "playing when closed")
        ui:reloadDocument()
    end)
    coroutine.resume(co)
end
