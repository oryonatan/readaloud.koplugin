-- Where speech is kept, and moving it there from where 0.1.0 had it.
local lfs = require("libs/libkoreader-lfs")
local UIManager = require("ui/uimanager")
return function(ui)
    local bad = 0
    local function check(ok, name, ...) print((ok and "ok    " or "WRONG ") .. name, ...) if not ok then bad = bad + 1 end end
    local C = getmetatable(ui.readaloud.cache)
    local set = ui.readaloud.settings.cache_dir
    check(set ~= "" or ui.readaloud.cache.cache_dir:match("/%.readaloud%-cache$"), "in use", ui.readaloud.cache.cache_dir)
    local d = os.tmpname() os.remove(d) lfs.mkdir(d)
    local new, old = d .. "/.readaloud-cache", d .. "/readaloud-cache"
    local function put(path, text) local f = assert(io.open(path, "w")) f:write(text) f:close() end
    local function is(path) return lfs.attributes(path) ~= nil end
    check(C.folder(d) == new and not is(old), "nothing there yet: with a dot")
    lfs.mkdir(old) lfs.mkdir(old .. "/books") lfs.mkdir(old .. "/v")
    put(old .. "/v/a.opus", "speech") put(old .. "/books/b.list", "x")
    put(old .. "/books/b.list.progress", "3 9 0 running 40")
    local me = io.open("/proc/self/stat"):read("*n")
    put(old .. "/books/b.list.pid", me .. "\n")
    check(C.folder(d) == old and is(old .. "/v/a.opus"), "a book being prepared: stays for now")
    put(old .. "/books/b.list.pid", "99999999\n")
    check(C.folder(d) == new and is(new .. "/v/a.opus") and not is(old), "no longer: moved, nothing lost")
    check(C.folder(d) == new, "and from then on")
    lfs.mkdir(old) put(old .. "/keep", "") check(C.folder(d) == new and is(old .. "/keep"), "both there: leaves the old one alone")
    os.remove(old .. "/keep") lfs.rmdir(old) os.execute("rm -r '" .. new .. "'") lfs.mkdir(old)
    check(C.folder(d) == new and is(new), "an empty old one moves too")
    os.execute("rm -r '" .. d .. "'")
    print("LISTEN folder", bad == 0 and "ALL PASS" or bad .. " WRONG")
    UIManager:quit()
end
