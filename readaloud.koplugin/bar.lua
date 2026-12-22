--[[--
What reading aloud draws on the page: the highlight on the sentence being
said, and the bar at the bottom.

Both are painted as part of the page (a "view module"), not as windows on
top of it: menus and dialogs cover them as they cover the page, and taps
elsewhere work as always.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Screen = Device.screen
local _ = require("gettext")
local T = require("ffi/util").template

local Bar = {}
Bar.__index = Bar

Bar.STYLES = { "gray", "underline", "invert", "none" }

function Bar:new(o)
    setmetatable(o, self)
    o.cells = {}
    return o
end

function Bar.height() return Screen:scaleBySize(52) end

function Bar:isShown() return self.settings.show_bar ~= false and not self.hidden end

function Bar:_footerHeight()
    local v = self.ui.view
    return v.footer_visible and v.footer:getHeight() or 0
end

function Bar:area()
    local h = Bar.height()
    return Geom:new{ x = 0, y = Screen:getHeight() - self:_footerHeight() - h,
                     w = Screen:getWidth(), h = h }
end

-- ── Contents ────────────────────────────────────────────────────────

-- A cell: { text or lines, act, w (fixed) or grow, bold, size }
function Bar:_contents()
    local r = self.reader
    local gear = { text = "\u{F013}", act = "panel", pad = 14, size = 20 }
    if r.state == "stopped" then
        local cells = { { text = "▶  " .. _("Read aloud"), act = "start", grow = true, bold = true } }
        local page = self.leftPage()
        if page then
            table.insert(cells, { text = T(_("Continue on page %1"), page), act = "continue", pad = 16 })
        end
        table.insert(cells, gear)
        table.insert(cells, { text = "✕", act = "hide", pad = 16, size = 20 })
        return cells
    end
    local play = { text = r.state == "playing" and "⏸" or "▶", act = "toggle", pad = 14, size = r.state == "playing" and 32 or 24 }
    if not r.following then
        return { play,
            { lines = { T(_("Reading page %1"), self.pageLabel(r.cur)), r.cur.text }, act = "back", grow = true },
            { text = _("Go back"), act = "back", pad = 14 },
            { text = _("Read from here"), act = "here", pad = 14, bold = true },
        }
    end
    return {
        { text = "⏮", act = "prev", pad = 16, size = 24 }, play,
        { text = "⏭", act = "next", pad = 16, size = 24 },
        { lines = { r.waiting and _("Waiting for the voice…") or self.title(), self.status() },
          act = "panel", grow = true },
        gear,
        { text = "✕", act = "stop", pad = 16, size = 20 },
    }
end

local function textWidget(text, size, bold, max_w)
    return TextWidget:new{ text = text, face = Font:getFace("cfont", size), bold = bold,
        max_width = max_w, padding = 0 }
end

function Bar:_paintBar(bb)
    local a = self:area()
    local cells = self:_contents()
    local line = Size.line.medium
    bb:paintRect(a.x, a.y, a.w, a.h, Blitbuffer.COLOR_WHITE)
    bb:paintRect(a.x, a.y, a.w, line, Blitbuffer.COLOR_BLACK)
    local fixed, made = 0, {}
    for i, c in ipairs(cells) do
        if not c.grow then
            made[i] = textWidget(c.text, c.size or 16, c.bold)
            c.w = made[i]:getSize().w + 2 * Screen:scaleBySize(c.pad)
            fixed = fixed + c.w
        end
    end
    local x = a.x
    for i, c in ipairs(cells) do
        if c.grow then c.w = a.w - fixed end
        local inner = c.w - 2 * Screen:scaleBySize(8)
        if c.lines then
            local y = a.y + Screen:scaleBySize(6)
            for n, t in ipairs(c.lines) do
                local w = textWidget(t, n == 1 and 15 or 13, false, inner)
                w:paintTo(bb, x + Screen:scaleBySize(8), y)
                y = y + w:getSize().h
                w:free()
            end
        else
            local w = made[i] or textWidget(c.text, c.size or 16, c.bold, inner)
            local s = w:getSize()
            w:paintTo(bb, x + math.floor((c.w - s.w) / 2), a.y + line + math.floor((a.h - line - s.h) / 2))
            w:free()
        end
        if i > 1 then
            bb:paintRect(x, a.y + math.floor(a.h / 4), Size.line.thin, math.floor(a.h / 2), Blitbuffer.COLOR_GRAY)
        end
        c.x = x
        x = x + c.w
    end
    self.cells = cells
end

-- ── Highlight ───────────────────────────────────────────────────────

function Bar:_boxes()
    local r = self.reader
    if r.state == "stopped" or not r.cur or self.settings.highlight == "none" then return {} end
    return r.book:boxes(r.cur)
end

local function union(boxes)
    local all
    for _i, b in ipairs(boxes) do
        if b.w > 0 and b.h > 0 then all = all and all:combine(b) or Geom:new(b) end
    end
    return all
end

function Bar:paintTo(bb, x, y)
    local boxes = self:_boxes()
    local style = self.settings.highlight or "gray"
    for _i, b in ipairs(boxes) do
        if b.w > 0 and b.h > 0 then
            if style == "underline" then
                bb:paintRect(x + b.x, y + b.y + b.h - Size.line.thick, b.w, Size.line.thick, Blitbuffer.COLOR_BLACK)
            elseif style == "invert" then
                bb:invertRect(x + b.x, y + b.y, b.w, b.h)
            else
                bb:darkenRect(x + b.x, y + b.y, b.w, b.h, 0.18)
            end
        end
    end
    self.painted = union(boxes)
    if self:isShown() then self:_paintBar(bb) end
end

--- Redraw what changed: "sentence" is the highlight, "bar" the bar.
function Bar:refresh(what)
    local dialog = self.ui.view.dialog or self.ui.dialog
    if what == "sentence" then
        local old, new = self.painted, union(self:_boxes())
        if old and new and old == new then return end
        local both = old and new and old:combine(new) or old or new
        if both then UIManager:setDirty(dialog, "ui", both) end
    end
    if self:isShown() and (what == "bar" or not self.reader.following) then
        UIManager:setDirty(dialog, "ui", self:area())
    end
end

--- Show or hide it, without laying out the page again.
function Bar:setHidden(hidden)
    if self.hidden == hidden then return end
    local a = self:area()
    self.hidden = hidden
    UIManager:setDirty(self.ui.view.dialog or self.ui.dialog, "ui", a)
end

--- What a tap at `pos` is on, or nil when it is not on the bar.
function Bar:hit(pos)
    if not self:isShown() then return nil end
    local a = self:area()
    if pos.y < a.y or pos.y >= a.y + a.h then return nil end
    for _i, c in ipairs(self.cells) do
        if c.x and pos.x >= c.x and pos.x < c.x + c.w then return c.act end
    end
    return "none"
end

return Bar
