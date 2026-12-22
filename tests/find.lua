-- Finding the server: at the first start, from the menu, and when it is gone.
return function(ui)
    local UIManager = require("ui/uimanager")
    local p, bad = ui.readaloud, 0
    local function check(ok, name, ...) print((ok and "ok    " or "WRONG ") .. name, ...) if not ok then bad = bad + 1 end end
    local function write(path, s) local f = io.open(path, "w") f:write(s) f:close() end
    local function top() return UIManager:getTopmostVisibleWidget() end
    local function shot(n) UIManager:forceRePaint() require("device").screen:shot(os.getenv("RA_SHOTS") .. "/" .. n .. ".png") end
    UIManager:scheduleIn(1, function()
        local ok, e = pcall(function()
            local old = p.settings.url
            p:set("url", "") p:set("token", "secret")
            p:tell("setup")
            local d = p.found_dialog
            check(d and top() == d, "first start: shows what it found")
            local row = d.buttons[1][1]
            check(row.text == "Study  ·  127.0.0.1:8899", "with name and address", row.text)
            check(#d.buttons == 2, "one server, once", #d.buttons)
            shot("find")
            row.callback()
            check(p.settings.url == "http://127.0.0.1:8899" and p.settings.token == "", "a tap sets it; the old key is gone")
            check((top().text or ""):find("answers"), "and tests it")
            UIManager:close(top())
            p:_find() check(p.found_dialog.buttons[1][1].text:find("^✓"), "marks the one in use")
            UIManager:close(p.found_dialog)
            p:_setup() shot("find-type") UIManager:close(top())
            write("/tmp/sim-server", "down")
            p:_testService() check((top().text or ""):find("Nothing answers"), "gone: offers to look") shot("find-gone")
            local gone = top() UIManager:close(gone)
            local t0 = os.time()
            gone.ok_callback() check((top().text or ""):find("No voice server"), "and says when there is none", os.time() - t0 .. " s")
            shot("find-none") UIManager:close(top())
            os.remove("/tmp/sim-server")
            p:set("url", old)
        end)
        if not ok then print("RATEST ERROR", e) bad = bad + 1 end
        os.remove("/tmp/sim-server")
        print("LISTEN find", bad == 0 and "ALL PASS" or bad .. " WRONG")
        UIManager:quit()
    end)
end
