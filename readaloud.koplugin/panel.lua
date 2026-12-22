--[[--
The panel: everything wanted while listening, on one screen.
--]]

local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local T = require("ffi/util").template

local Panel = {}

local LANGUAGE = { a = _("US"), b = _("UK"), e = _("Spanish"), f = _("French"), h = _("Hindi"),
    i = _("Italian"), j = _("Japanese"), p = _("Portuguese"), z = _("Chinese") }

--- Kokoro names say it all: af_heart is American, female, "Heart".
local function voiceName(id, short)
    local lang, sex, name = id:match("^(%l)([fm])_(.+)$")
    name = name or id
    name = name:sub(1, 1):upper() .. name:sub(2)
    if not lang or short then return name end
    return T(_("%1 (%2, %3)"), name, LANGUAGE[lang] or lang, sex == "f" and _("female") or _("male"))
end
Panel.voiceName = voiceName

function Panel.isOpen() return Panel.dialog ~= nil end

function Panel.show(plugin)
    if Panel.dialog then UIManager:close(Panel.dialog) end
    local reader, set, cache = plugin.reader, plugin.settings, plugin.cache
    local document = plugin.ui.document
    local dialog, later

    local text = {
        play = function()
            return reader.state == "playing" and _("Pause") or reader.state == "paused" and _("Go on") or _("Read aloud")
        end,
        speed = function() return T(_("Speed %1×"), string.format("%.1f", set.speed)) end,
        voice = function() return T(_("Voice: %1"), voiceName(set.voice, true)) end,
        dialogue = function()
            local d = set.dialogue or ""
            return T(_("Dialogue: %1"), (d == "" or d == set.voice) and _("same") or voiceName(d, true))
        end,
        prepare = function() return cache:progressText(document) end,
        speed_now = function() return cache:speedText(document) or " " end,
    }
    local function title()
        local t = reader.state == "playing" and _("Reading aloud") or reader.state == "paused" and _("Paused") or _("Read aloud")
        local s = plugin:sleepText()
        return s and t .. " · " .. s or t
    end

    local function refresh()
        if Panel.dialog ~= dialog then return end
        local changed = false
        if title() ~= dialog.title then
            dialog:setTitle(title()) -- rebuilds the buttons, so it goes first
            changed = true
        end
        for id, get in pairs(text) do
            local b = dialog.buttontable:getButtonById(id)
            if b and b.text ~= get() then b:setText(get(), b.width) changed = true end
        end
        if changed then UIManager:setDirty(dialog, "ui") end
    end

    local function setSpeed(v)
        plugin:set("speed", math.max(0.5, math.min(2.5, math.floor(v * 10 + 0.5) / 10)))
        refresh()
        -- Several taps in a row restart the sentence once.
        if later then UIManager:unschedule(later) end
        later = function() reader:settingsChanged() end
        UIManager:scheduleIn(0.8, later)
    end

    local function pick(which)
        Panel.pickVoice(plugin, which, function()
            reader:settingsChanged()
            refresh()
        end)
    end

    local function sleep(label, what)
        return { text = label, callback = function() plugin:sleepIn(what) refresh() end }
    end

    local function act(fn)
        return function() fn() UIManager:scheduleIn(0.3, refresh) end
    end

    -- While a book is being prepared, a line tells how fast that goes.
    local with_speed = cache:isPreparing(document)
    local buttons = {
        {
            { text = "⏮", callback = function() reader:skip(-1) end },
            { id = "play", text = text.play(), callback = act(function() reader:toggle() end) },
            { text = "⏭", callback = function() reader:skip(1) end },
            { text = _("Stop"), callback = function() UIManager:close(dialog) reader:stop() end },
        }, {
            { text = "−", callback = function() setSpeed(set.speed - 0.1) end },
            { id = "speed", text = text.speed(), callback = function() setSpeed(1) end },
            { text = "+", callback = function() setSpeed(set.speed + 0.1) end },
        }, {
            { id = "voice", text = text.voice(), callback = function() pick("voice") end },
            { id = "dialogue", text = text.dialogue(), callback = function() pick("dialogue") end },
        }, {
            sleep(_("Sleep 15 m"), 15), sleep(_("30 m"), 30), sleep(_("60 m"), 60),
            sleep(_("Chapter"), "chapter"), sleep(_("Off"), nil),
        }, {
            { id = "prepare", text = text.prepare(), callback = function()
                if cache:isPreparing(document) then cache:stopPreparing(document)
                elseif not plugin.voice:configured() then plugin:tell("setup")
                else cache:prepare(document, plugin.book) end
                UIManager:scheduleIn(1, refresh)
            end },
        }, {
            { text = _("Settings…"), callback = function()
                UIManager:close(dialog)
                UIManager:scheduleIn(0.2, function() plugin:openMenu() end)
            end },
        },
    }
    if with_speed then
        table.insert(buttons, #buttons, { { id = "speed_now", text = text.speed_now(), enabled = false } })
    end
    dialog = ButtonDialog:new{ title = title(), title_align = "center", buttons = buttons }
    local onClose = dialog.onCloseWidget
    dialog.onCloseWidget = function(self, ...)
        if Panel.dialog == self then Panel.dialog = nil end
        return onClose and onClose(self, ...)
    end
    Panel.dialog = dialog
    UIManager:show(dialog)
    local function tick()
        if Panel.dialog ~= dialog then return end
        if with_speed ~= cache:isPreparing(document) then return Panel.show(plugin) end
        refresh()
        UIManager:scheduleIn(3, tick)
    end
    UIManager:scheduleIn(3, tick)
end

--- `which` is "voice" or "dialogue".
function Panel.pickVoice(plugin, which, done)
    local set, voice = plugin.settings, plugin.voice
    if not voice:configured() then plugin:tell("setup") return end
    local all, online = voice:voices()
    local current = set[which] or ""
    if which == "dialogue" and online and not voice:check().dialogue then
        UIManager:show(InfoMessage:new{ text = _("A second voice for dialogue needs the server that comes with this plugin.") })
        return
    end
    local function list(everything)
        local dialog
        local rows, row = {}, {}
        local function add(id, label)
            table.insert(row, {
                text = (id == current and "✓ " or "") .. label,
                callback = function()
                    UIManager:close(dialog)
                    if id ~= current then plugin:set(which, id) done() end
                end,
            })
            if #row == 2 then table.insert(rows, row) row = {} end
        end
        if which == "dialogue" then add("", _("Same voice for all")) end
        local more = false
        for _i, id in ipairs(all) do
            -- Languages other than English only on request; the list is long.
            if everything or not id:match("^%l[fm]_") or id:match("^[ab]") or id == current then
                add(id, voiceName(id))
            else more = true end
        end
        if #row > 0 then table.insert(rows, row) end
        if more then
            table.insert(rows, { { text = _("Other languages…"), callback = function()
                UIManager:close(dialog)
                list(true)
            end } })
        end
        local t = which == "dialogue" and _("Voice for what characters say") or _("Voice")
        if not online then t = t .. "\n" .. _("(the service gave no list; these are the usual ones)") end
        dialog = ButtonDialog:new{ title = t, title_align = "center", buttons = rows }
        UIManager:show(dialog)
    end
    list(false)
end

return Panel
