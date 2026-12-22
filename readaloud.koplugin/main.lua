--[[--
Read Aloud: reads books aloud over Bluetooth headphones, with a natural
voice from your own computer or a speech service.

Copyright (C) 2026 the Read Aloud contributors.  Licensed under the GNU
Affero General Public License, version 3 or later (see LICENSE).  Grown out
of audiobook.koplugin by stradichenko and contributors (same licence); the
README tells which parts come from there.

  main.lua       this file: ties the parts to KOReader; menu and settings
  reader.lua     what is read, what comes next, page turning
  book.lua       the book as sentences with their places on the page
  sentences.lua  splitting text, finding dialogue
  voice.lua      sentences to sound files, through the speech service
  find.lua       finds the server on the home network
  player.lua     plays the files without gaps (wav.lua, opus.lua: file formats)
  headphones.lua connection and buttons
  bar.lua        highlight and bar on the page;  panel.lua  the panel
  bottommenu.lua tab in the bottom menu;  cache.lua  kept sentences
--]]

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
-- Loaded once per run.  Not through require(): names such as "reader" or
-- "cache" are not ours alone.
local parts = {}
local function part(name)
    parts[name] = parts[name] or assert(loadfile(here .. "/" .. name .. ".lua"))()
    return parts[name]
end

local ReadAloud = WidgetContainer:extend{
    name = "readaloud",
    is_doc_only = true,
}

local DEFAULTS = {
    url = "", token = "", model = "",
    voice = "af_heart", dialogue = "", speed = 1.0,
    show_bar = true, highlight = "gray", volume = 1.0,
    ahead = 100, cache_dir = "", cache_limit = 2048, pack = true, drop_heard = false,
}
-- Remembered with each book as well.
local PER_BOOK = { voice = true, dialogue = true, speed = true }

local function isKindle()
    return Device:isKindle() or os.getenv("READALOUD_SIM") ~= nil
end

function ReadAloud:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    -- EPUB and other books laid out by crengine only.
    if not self.ui.rolling or not isKindle() then return end
    self:_loadSettings()
    self:_makeRoom()
    part("bottommenu").install(self, here)
end

-- ── Settings ────────────────────────────────────────────────────────

function ReadAloud:_loadSettings()
    self.saved = G_reader_settings:readSetting("readaloud") or {}
    G_reader_settings:saveSetting("readaloud", self.saved)
    local book = self.ui.doc_settings:readSetting("readaloud") or {}
    self.settings = {}
    for k, v in pairs(DEFAULTS) do
        if PER_BOOK[k] and book[k] ~= nil then v = book[k]
        elseif self.saved[k] ~= nil then v = self.saved[k] end
        self.settings[k] = v
    end
end

--- Change a setting; other parts share self.settings and see it at once.
function ReadAloud:set(key, value)
    self.settings[key] = value
    self.saved[key] = value
    if PER_BOOK[key] then
        local book = self.ui.doc_settings:readSetting("readaloud") or {}
        for k in pairs(PER_BOOK) do book[k] = self.settings[k] end
        self.ui.doc_settings:saveSetting("readaloud", book)
    end
end

--- Keep the text clear of the bar: a bottom margin that much larger, set
-- before the book is laid out, so it is never laid out twice.
function ReadAloud:_makeRoom()
    local ds, document = self.ui.doc_settings, self.ui.document
    -- audiobook.koplugin wrote its own room into the book's settings.
    if ds:readSetting("audiobook_overlay_margin_locked") and not self.ui.audiobook then
        local before = ds:readSetting("audiobook_overlay_orig_bottom")
        if before then ds:saveSetting("copt_b_page_margin", before)
        else ds:delSetting("copt_b_page_margin") end
        ds:delSetting("audiobook_overlay_margin_locked")
        ds:delSetting("audiobook_overlay_bottom")
        ds:delSetting("audiobook_overlay_orig_bottom")
    end
    local plugin, original = self, document.setPageMargins
    document.setPageMargins = function(doc, left, top, right, bottom)
        local room = plugin.settings.show_bar and part("bar").height() or 0
        return original(doc, left, top, right, bottom + room)
    end
end

-- ── Setting up for the open book ────────────────────────────────────

function ReadAloud:_program()
    if os.getenv("READALOUD_SIM") then return os.getenv("READALOUD_SIM") end
    -- Shipped as data ("audioout.bin"): not every way of unpacking keeps the
    -- right to run a file.  Its own name lets it be stopped without
    -- touching another plugin's.
    local at, src = here .. "/bin/readaloud-audio", here .. "/bin/audioout.bin"
    local a, b = lfs.attributes(src), lfs.attributes(at)
    if a and (not b or a.size ~= b.size or a.modification > b.modification) then
        os.execute(string.format("cp '%s' '%s' && chmod 755 '%s'", src, at, at))
    end
    return "'" .. at .. "' --output kindle"
end

--- With a slash in front, so that the system loads it from there.
local function absolute(path)
    if path:sub(1, 1) == "/" then return path end
    return lfs.currentdir() .. "/" .. path:gsub("^%./", "")
end

local function firstDir(...)
    for _i, d in ipairs{ ... } do
        if lfs.attributes(d, "mode") == "directory" then return d end
    end
end

function ReadAloud:onReaderReady()
    if not self.settings or self.reader then return end
    local set, ui = self.settings, self.ui
    self.book = part("book"):new(ui.document, part("sentences"))
    local cache_dir = set.cache_dir ~= "" and set.cache_dir or DataStorage:getDataDir() .. "/readaloud-cache"
    cache_dir = absolute(cache_dir)
    lfs.mkdir(cache_dir)
    self.voice = part("voice"):new({
        dir = here, cache_dir = cache_dir, wav = part("wav"),
        opus = part("opus"), libopus = os.getenv("READALOUD_OPUS_LIB") or absolute(here) .. "/bin/libopus.so",
        espeak = firstDir(here .. "/espeak-ng", here .. "/../audiobook.koplugin/espeak-ng"),
    }, set)
    self.cache = part("cache"):new{ dir = here, cache_dir = cache_dir, voice = self.voice,
        settings = set, tell = function(text) UIManager:show(InfoMessage:new{ text = text, timeout = 12 }) end }
    self.player = part("player"):new(self:_program(), part("wav"))
    self.player.volume = set.volume
    self.headphones = part("headphones"):new(isKindle(), function(event) self.reader:onHeadphones(event) end)
    self.reader = part("reader"):new{
        ui = ui, book = self.book, voice = self.voice, player = self.player,
        headphones = self.headphones, settings = set,
        changed = function(what) self:_changed(what) end,
        tell = function(...) self:tell(...) end,
        keepAwake = function(on)
            os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver "
                .. (on and 1 or 0) .. " >/dev/null 2>&1 &")
        end,
    }
    self.bar = part("bar"):new{
        ui = ui, reader = self.reader, settings = set,
        pageLabel = function(s) return self:_pageLabel(s.xp0) end,
        leftPage = function() return self:_leftPage() end,
        title = function() return self:_chapter() end,
        status = function() return self:_status() end,
    }
    ui.view:registerViewModule("readaloud", self.bar)
    self:_registerTouch()
    UIManager:scheduleIn(5, function() if self.cache then self.cache:trim() end end)
    UIManager:setDirty(ui.view.dialog or ui.dialog, "ui", self.bar:area())
end

function ReadAloud:onCloseDocument()
    if not self.reader then return end
    self:sleepIn(nil)
    self.reader:close()
    if self.cache.collecting then self.cache.collecting = nil end
    self.reader, self.cache = nil, nil
end

function ReadAloud:onSaveSettings()
    if self.reader and self.reader:isActive() then self.reader:save() end
end

function ReadAloud:onSuspend()
    if self.reader then self.reader:pause() end
end
ReadAloud.onPowerOff = ReadAloud.onSuspend
ReadAloud.onReboot = ReadAloud.onSuspend

-- ── What is shown ───────────────────────────────────────────────────

function ReadAloud:_pageLabel(xp)
    if self.ui.pagemap and self.ui.pagemap:wantsPageLabels() then
        return self.ui.pagemap:getXPointerPageLabel(xp, true)
    end
    return self.ui.document:getPageFromXPointer(xp)
end

--- Page where reading was left, if that is not the one on screen.
function ReadAloud:_leftPage()
    local xp = self.ui.doc_settings:readSetting("readaloud_place")
    if not xp then return nil end
    local doc = self.ui.document
    if doc:getPageFromXPointer(xp) == doc:getCurrentPage() then return nil end
    return self:_pageLabel(xp)
end

function ReadAloud:_chapter()
    local cur = self.reader.cur
    local title = cur and self.ui.toc:getTocTitleByPage(cur.xp0) or ""
    if title == "" then title = self.ui.doc_props and self.ui.doc_props.display_title or "" end
    return title
end

function ReadAloud:_status()
    local s = self.reader.state == "paused" and _("Paused") .. " · " or ""
    s = s .. part("panel").voiceName(self.settings.voice, true) .. " · "
        .. string.format("%.1f×", self.settings.speed)
    local sleep = self:sleepText()
    return sleep and s .. " · " .. sleep or s
end

function ReadAloud:_changed(what)
    if not self.bar then return end
    if what == "state" and self.reader:isActive() then self.bar:setHidden(false) end
    self.bar:refresh(what == "sentence" and "sentence" or "bar")
end

local WHY = {
    unreachable = _("The voice service cannot be reached. Is it running, and is Wi-Fi on?"),
    refused = _("The voice service refused the key. Check it in the settings."),
    ["not audio"] = _("The voice service answered with something other than sound."),
}

--- Say something to the person.  Reading goes on behind these.
function ReadAloud:tell(what, detail)
    logger.info("ReadAloud: telling", what, detail or "")
    if self.notice then UIManager:close(self.notice) self.notice = nil end
    local function box(text, timeout)
        self.notice = InfoMessage:new{ text = text, timeout = timeout }
        UIManager:show(self.notice)
    end
    if what == "setup" then self:_find()
    elseif what == "no headphones" then
        box(_("No headphones connected.\n\nConnecting them now; reading starts as soon as they are there."), 12)
    elseif what == "headphones lost" then
        box(_("Headphones disconnected. Reading is paused at this sentence.\n\nTrying to connect them again."), 12)
    elseif what == "headphones back" then
        UIManager:show(Notification:new{ text = _("Headphones connected") })
    elseif what == "no voice" then
        box((WHY[detail] or T(_("The voice service reported a problem:\n%1"), detail)) .. "\n\n" .. _("Reading is paused."))
    elseif what == "no sound" then box(_("The sound stopped and could not be started again. Reading is paused."))
    elseif what == "nothing to read" then box(_("There is no text to read from here on."), 5)
    elseif what == "end of book" then box(_("End of the book."), 5)
    else box(T(_("Reading stopped because of an error:\n%1"), detail or what)) end
end

-- ── Taps ────────────────────────────────────────────────────────────

function ReadAloud:_registerTouch()
    if not Device:isTouchDevice() then return end
    local zone = { ratio_x = 0, ratio_y = 0.75, ratio_w = 1, ratio_h = 0.25 }
    self.ui:registerTouchZones({
        {
            id = "readaloud_tap", ges = "tap", screen_zone = zone,
            overrides = { "readerhighlight_tap", "tap_link", "readerfooter_tap",
                "readerconfigmenu_ext_tap", "readerconfigmenu_tap", "readermenu_ext_tap",
                "readermenu_tap", "tap_forward", "tap_backward" },
            handler = function(ges) return self:_onTap(ges.pos) end,
        }, {
            id = "readaloud_hold", ges = "hold", screen_zone = zone,
            overrides = { "readerhighlight_hold", "readerfooter_hold" },
            handler = function(ges)
                if not (self.bar and self.bar:hit(ges.pos)) then return end
                self:onReadAloudPanel()
                return true
            end,
        },
    })
end

function ReadAloud:_onTap(pos)
    local act = self.bar and self.bar:hit(pos)
    if not act then return end -- not ours: page turns, links and menus as usual
    local r = self.reader
    if act == "start" or act == "toggle" then r:toggle()
    elseif act == "continue" then self:_continue()
    elseif act == "prev" then r:skip(-1)
    elseif act == "next" then r:skip(1)
    elseif act == "stop" then r:stop()
    elseif act == "back" then r:goBack()
    elseif act == "here" then r:readFromHere()
    elseif act == "panel" then self:onReadAloudPanel()
    elseif act == "hide" then self.bar:setHidden(true) end
    return true
end

function ReadAloud:_continue()
    local xp = self.ui.doc_settings:readSetting("readaloud_place")
    local s = xp and self.book:at(xp)
    if not s then return end
    self.ui.link:addCurrentLocationToStack()
    self.reader.following = true
    self.reader:start(s)
end

function ReadAloud:onPageUpdate() if self.reader then self.reader:onView() end end
function ReadAloud:onPosUpdate() if self.reader then self.reader:onView() end end
--- The book was laid out anew (font, margins, rotation).
function ReadAloud:onDocumentRerendered()
    if self.reader then self.reader:onView() end
end

-- ── Sleep timer ─────────────────────────────────────────────────────

--- Minutes, "chapter", or nil for off.
function ReadAloud:sleepIn(what)
    if self.sleep_fn then UIManager:unschedule(self.sleep_fn) end
    self.sleep_fn, self.sleep_at = nil, nil
    if self.reader then self.reader.sleep_at_chapter = what == "chapter" or nil end
    if type(what) == "number" then
        self.sleep_at = os.time() + what * 60
        self.sleep_fn = function()
            self.sleep_fn, self.sleep_at = nil, nil
            if self.reader then self.reader:pause() end
        end
        UIManager:scheduleIn(what * 60, self.sleep_fn)
    end
    if self.bar and self.reader then self.bar:refresh("bar") end
end

function ReadAloud:sleepText()
    if self.sleep_at then
        return T(_("sleep in %1 min"), math.max(1, math.ceil((self.sleep_at - os.time()) / 60)))
    end
    return self.reader and self.reader.sleep_at_chapter and _("sleep at chapter end") or nil
end

-- ── Actions (gestures, bottom menu) ─────────────────────────────────

function ReadAloud:onDispatcherRegisterActions()
    local function action(id, event, title)
        Dispatcher:registerAction(id, { category = "none", event = event, title = title, rolling = true })
    end
    action("readaloud_toggle", "ReadAloudToggle", _("Read aloud: start or pause"))
    action("readaloud_panel", "ReadAloudPanel", _("Read aloud: panel"))
    action("readaloud_here", "ReadAloudHere", _("Read aloud: from this page"))
    action("readaloud_next", "ReadAloudNext", _("Read aloud: next sentence"))
    action("readaloud_prev", "ReadAloudPrev", _("Read aloud: previous sentence"))
end

function ReadAloud:onReadAloudToggle() if self.reader then self.reader:toggle() end return true end
function ReadAloud:onReadAloudHere() if self.reader then self.reader:readFromHere() end return true end
function ReadAloud:onReadAloudNext() if self.reader then self.reader:skip(1) end return true end
function ReadAloud:onReadAloudPrev() if self.reader then self.reader:skip(-1) end return true end
function ReadAloud:onReadAloudPanel() if self.reader then part("panel").show(self) end return true end

-- ── Setting up the voice service ────────────────────────────────────

--- Look for servers on this network and let the person choose.
function ReadAloud:_find(touchmenu)
    local wait = InfoMessage:new{ text = _("Looking for the voice server on this network…") }
    UIManager:show(wait)
    UIManager:forceRePaint()
    local set = self.settings
    local found = part("find").look(tonumber((set.url:match(":(%d+)$"))))
    UIManager:close(wait)
    if not found or #found == 0 then
        UIManager:show(ConfirmBox:new{
            text = found and _("No voice server found on this network.\n\nIs it running on your computer, and are both on the same Wi-Fi? A firewall on the computer can also hide it.")
                or _("There is no network. Is Wi-Fi on?"),
            ok_text = _("Look again"), ok_callback = function() self:_find(touchmenu) end,
            cancel_text = _("Close"),
            other_buttons = { { { text = _("Type an address"), callback = function() self:_setup(touchmenu) end } } },
        })
        return
    end
    local dialog
    local rows = {}
    for _i, f in ipairs(found) do
        local url = part("voice").cleanUrl(f.address)
        table.insert(rows, { {
            text = (url == set.url and "✓ " or "") .. (f.name and f.name .. "  ·  " or "") .. f.address,
            callback = function()
                UIManager:close(dialog)
                if url ~= set.url then
                    self:set("url", url)
                    -- These belong to the service used before.
                    self:set("token", "")
                    self:set("model", "")
                    self.voice:forget()
                end
                self:_testService()
                if touchmenu then touchmenu:updateItems() end
            end,
        } })
    end
    table.insert(rows, { { text = _("Type an address"), callback = function()
        UIManager:close(dialog)
        self:_setup(touchmenu)
    end } })
    dialog = require("ui/widget/buttondialog"):new{
        title = _("Voice servers on this network"), title_align = "center", buttons = rows,
    }
    self.found_dialog = dialog
    UIManager:show(dialog)
end

function ReadAloud:_setup(touchmenu)
    local MultiInputDialog = require("ui/widget/multiinputdialog")
    local set, dialog = self.settings, nil
    dialog = MultiInputDialog:new{
        title = _("Voice service"),
        fields = {
            { description = _("Address, such as 192.168.1.20:8880"), text = set.url, hint = "192.168.1.20:8880" },
            { description = _("Key (only if the service asks for one)"), text = set.token, hint = "" },
            { description = _("Model (leave empty for the Kokoro server)"), text = set.model, hint = "" },
        },
        buttons = { {
            { text = _("Find it on this network"), callback = function()
                UIManager:close(dialog)
                self:_find(touchmenu)
            end },
        }, {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Test and save"), callback = function()
                local f = dialog:getFields()
                self:set("url", part("voice").cleanUrl(f[1]))
                self:set("token", (f[2]:gsub("%s", "")))
                self:set("model", (f[3]:gsub("%s", "")))
                UIManager:close(dialog)
                self.voice:forget()
                if self.settings.url ~= "" then self:_testService() end
                if touchmenu then touchmenu:updateItems() end
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ReadAloud:_testService()
    local r = self.voice:check()
    local text
    if r.online then
        text = _("The voice service answers.")
        if r.dialogue then text = text .. " " .. _("It can read dialogue in a second voice.") end
    else
        UIManager:show(ConfirmBox:new{
            text = T(_("Nothing answers at %1.\n\nIs the server running, and are both devices on the same network? Its address may also have changed."), self.settings.url),
            ok_text = _("Look for it"), ok_callback = function() self:_find() end,
            cancel_text = _("Close"),
        })
        return
    end
    UIManager:show(InfoMessage:new{ text = text })
end

-- ── Menu ────────────────────────────────────────────────────────────

function ReadAloud:addToMainMenu(items)
    items.readaloud = {
        text = _("Read aloud"),
        sorting_hint = "tools",
        sub_item_table_func = function() return self:_menu() end,
    }
end

function ReadAloud:openMenu()
    local menu = self.ui.menu
    menu:onShowMenu()
    UIManager:scheduleIn(0.1, function()
        local tm = menu.menu_container and menu.menu_container[1]
        local items = {}
        self:addToMainMenu(items)
        if tm and tm.onMenuSelect then tm:onMenuSelect(items.readaloud) end
    end)
end

function ReadAloud:_menu()
    if not self.reader then
        local why = isKindle() and _("Works with EPUB and other books whose text flows, not with PDF or comics.")
            or _("This version works on Kindles with Bluetooth only.")
        return { { text = why, enabled = false } }
    end
    local set, Cache, Bar = self.settings, part("cache"), part("bar")
    local STYLE = { gray = _("Gray"), underline = _("Underline"), invert = _("White on black"), none = _("None") }
    local function choices(key, list, label, after)
        local out = {}
        for _i, v in ipairs(list) do
            table.insert(out, {
                text = label(v), radio = true,
                checked_func = function() return set[key] == v end,
                callback = function() self:set(key, v) if after then after(v) end end,
            })
        end
        return out
    end
    return {
        { text = _("Open the panel"), callback = function(tm)
            if tm then tm:closeMenu() end
            UIManager:scheduleIn(0.2, function() self:onReadAloudPanel() end)
        end, separator = true },
        { text_func = function()
            return T(_("Voice service: %1"), set.url == "" and _("not set") or set.url:gsub("^https?://", ""))
        end, keep_menu_open = true, callback = function(tm) self:_setup(tm) end },
        { text = _("Find the voice server"), keep_menu_open = true,
          callback = function(tm) self:_find(tm) end },
        { text = _("Test the voice service"), keep_menu_open = true,
          enabled_func = function() return set.url ~= "" end,
          callback = function() self:_testService() end, separator = true },
        { text = _("Show the bar on the page"),
          checked_func = function() return set.show_bar end,
          callback = function()
            self:set("show_bar", not set.show_bar)
            self.bar.hidden = nil
            self.ui:handleEvent(Event:new("SetPageMargins", self.ui.typeset.unscaled_margins))
          end },
        { text_func = function() return T(_("Highlight: %1"), STYLE[set.highlight]) end,
          sub_item_table = choices("highlight", Bar.STYLES, function(v) return STYLE[v] end,
              function() UIManager:setDirty(self.ui.dialog, "ui") end) },
        { text_func = function() return T(_("Volume: %1%"), math.floor(set.volume * 100 + 0.5)) end,
          help_text = _("On top of the volume of the headphones."),
          sub_item_table = choices("volume", { 0.4, 0.6, 0.8, 1.0, 1.2, 1.5 },
              function(v) return math.floor(v * 100 + 0.5) .. "%" end,
              function(v) self.player:setVolume(v) end), separator = true },
        { text_func = function() return T(_("Space for kept sentences: %1"), Cache.limitText(self.cache:limit())) end,
          help_text = _("Sentences are kept after they are read, so they play again without a connection. When the space is used up, those played longest ago go first."),
          sub_item_table = choices("cache_limit", Cache.LIMITS, Cache.limitText,
              function() self.cache:trim() end) },
        { text = _("Compress kept sentences"),
          help_text = _("They take a twelfth of the space (Opus format). The difference is hard to hear. Sentences kept before stay as they are until their book is prepared again."),
          checked_func = function() return set.pack end,
          callback = function() self:set("pack", not set.pack) end },
        { text = _("Remove sentences once heard"),
          help_text = _("Keeps the last few minutes, so you can go back a little. Listening to a part again then needs the voice service."),
          checked_func = function() return set.drop_heard end,
          callback = function() self:set("drop_heard", not set.drop_heard) end },
        { text = _("Remove what was heard of this book"), keep_menu_open = true, callback = function()
            local xp = self.ui.doc_settings:readSetting("readaloud_place")
            local upto = self.reader.cur or xp and self.book:at(xp)
            if not upto then
                UIManager:show(InfoMessage:new{ text = _("Nothing of this book was read aloud yet.") })
                return
            end
            UIManager:show(ConfirmBox:new{
                text = T(_("Remove the kept audio of everything before page %1, where reading is now?\n\nThe rest of the book stays ready."), self:_pageLabel(upto.xp0)),
                ok_text = _("Remove"),
                ok_callback = function()
                    self.cache:clearHeard(self.book, upto, function()
                        UIManager:show(Notification:new{ text = _("Removed") })
                    end)
                end,
            })
        end },
        { text = _("Space in use"), keep_menu_open = true, callback = function()
            self.cache:usage(function(bytes, n)
                UIManager:show(InfoMessage:new{ text = T(_("%1 in %2 sentences, in\n%3"),
                    Cache.sizeText(bytes), n, self.cache.cache_dir) })
            end)
        end },
        { text = _("Remove all kept sentences"), keep_menu_open = true, callback = function()
            UIManager:show(ConfirmBox:new{
                text = _("Remove all kept sentences, prepared books included?"),
                ok_text = _("Remove"),
                ok_callback = function()
                    self.cache:stopPreparing(self.ui.document)
                    self.cache:clear(function()
                        UIManager:show(Notification:new{ text = _("Removed") })
                    end)
                end,
            })
        end },
    }
end

return ReadAloud
