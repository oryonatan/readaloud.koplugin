-- Walks a whole book forwards and backwards and checks every place.
return function(ui)
    local UIManager = require("ui/uimanager")
    local dir = require("datastorage"):getDataDir() .. "/plugins/readaloud.koplugin/"
    local splitter = dofile(dir .. "sentences.lua")
    local book = dofile(dir .. "book.lua"):new(ui.document, splitter)
    local bad, n, loose = 0, 0, 0
    local function fail(...) bad = bad + 1; if bad < 15 then print("BAD", ...) end end
    local clock = os.clock()
    local s = book:at(ui.document:getPageXPointer(1), true)
    local all, seen = {}, {}
    while s and n < 100000 do
        n = n + 1
        all[n] = s
        if seen[s.xp0] then fail("twice", s.xp0, s.text) break end
        seen[s.xp0] = true
        local got = book:_text(s.xp0, s.xp1):gsub("\194\160", " "):gsub("\194\173", ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
        local function bare(t) return t:gsub("[%p%s]", ""):gsub("\226\128[\128-\191]", "") end
        if got ~= s.text then loose = loose + 1 end
        if bare(got) ~= bare(s.text) then fail("place", "[" .. got .. "]", "[" .. s.text .. "]") end
        s = book:next(s)
    end
    local t1 = os.clock() - clock
    local lines = {}
    book:eachLine(ui.document:getPageXPointer(1), function(line)
        for _, p in ipairs(splitter.split(line)) do table.insert(lines, p.speech) end
    end)
    for i = 1, math.max(#lines, n) do
        if not all[i] or lines[i] ~= all[i].speech then fail("prepared differs", i, lines[i], all[i] and all[i].speech) break end
    end
    clock = os.clock()
    local back, b = all[n], n
    while back and b > math.max(1, n - 400) do
        back = book:prev(back); b = b - 1
        if not back or back.xp0 ~= all[b].xp0 then fail("prev", b, back and back.text, all[b].text) break end
    end
    local t2 = os.clock() - clock
    for p = 1, math.min(ui.document:getPageCount(), 60) do
        local xp = ui.document:getPageXPointer(p)
        local q = book:onPage(xp)
        if not q then fail("page", p) elseif not (book:page(q.xp0) <= p and book:page(q.xp1) >= p) then fail("page", p, book:page(q.xp0), q.text) end
    end
    for i = 1, math.min(8, n) do print("  ", all[i].speech) end
    print(string.format("STREAM %d sentences, %d pages; %.2f ms each forward, %.2f ms back; prepared %d; %d without outer marks; %s",
        n, ui.document:getPageCount(), t1 * 1000 / n, t2 * 1000 / math.max(1, n - b), #lines, loose, bad == 0 and "ALL PASS" or bad .. " BAD"))
    UIManager:quit()
end
