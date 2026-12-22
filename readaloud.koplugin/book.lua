--[[--
The open book as one stream of sentences.

A sentence knows exactly where it stands: xp0 and xp1 are crengine
"xpointers", places in the document that hold whatever the font size, the
margins or the page breaks.  Nothing here depends on the page on screen, so
reading can go on while the reader looks elsewhere.

  { text, speech, xp0, xp1, para, i }

Text comes from crengine a few pages at a time, one line per paragraph.
Words are matched to positions by walking crengine's own words along the
paragraph, only for the paragraphs that are actually read.
--]]

local logger = require("logger")

local Book = {}
Book.__index = Book

local CHUNK_PAGES = 2

function Book:new(document, splitter)
    return setmetatable({ doc = document, splitter = splitter }, self)
end

function Book:_text(a, b)
    if not a or not b or a == b then return "" end
    local t = self.doc:getTextFromXPointers(a, b, false)
    return type(t) == "string" and t or ""
end

local function fragment(xp) return xp and xp:match("^/body/DocFragment%[%d+%]") or "" end

--- The same place `delta` characters further on, inside its text node.
local function shift(xp, delta)
    local path, at = xp:match("^(.-/text%(%)[%[%]%d]*%.)(%d+)$")
    if not path then return nil end
    at = tonumber(at) + delta
    if at < 0 then return nil end
    return path .. at
end

local function chars(s) return select(2, s:gsub("[^\128-\191]", "")) end

--- First and last place in the book.
function Book:last()
    if not self._last then
        local xp = self.doc:getPageXPointer(self.doc:getPageCount())
        for _i = 1, 200000 do
            local nxt = self.doc:getNextVisibleChar(xp)
            if not nxt or nxt == xp then break end
            xp = nxt
        end
        self._last = xp
    end
    return self._last
end

--- The layout changed: page numbers did too, places did not.
function Book:relayout() self._chunk = nil end

function Book:page(xp) return self.doc:getPageFromXPointer(xp) end

--- Start of the word at or after `xp`, or of the last one in the book.
function Book:_wordFrom(xp)
    local e = self.doc:getNextVisibleWordEnd(xp)
    if e and e ~= xp then return self.doc:getPrevVisibleWordStart(e) end
    return self.doc:getPrevVisibleWordStart(xp) -- at the very end: the last word
end

--- Take in quotation marks and brackets standing before the word at `ws`.
function Book:_leading(ws)
    for back = 4, 1, -1 do
        local xp = shift(ws, -back)
        if xp then
            local t = self:_text(xp, ws)
            if t ~= "" and not t:find("[%w%s]") and not self.splitter.readable(t) then return xp end
        end
    end
    return ws
end

--- Start of the paragraph that the word at `ws` is in.
function Book:_paragraphStart(ws)
    local first = ws
    for _i = 1, 3000 do
        local prev = self.doc:getPrevVisibleWordStart(first)
        if not prev or prev == first or fragment(prev) ~= fragment(ws)
                or self:_text(prev, self.doc:getNextVisibleWordEnd(first)):find("\n") then break end
        first = prev
    end
    return first
end

--- Paragraphs from `ws` on (the first word of one), as lines of text.
-- The last line is left out when it may go on.
function Book:_loadChunk(ws)
    local doc = self.doc
    local start = self:_leading(ws)
    local total, page = doc:getPageCount(), self:page(ws)
    local span = CHUNK_PAGES
    while true do
        local stop, whole
        -- Not past the end of this part of the EPUB: chapters are read apart.
        for p = page + 1, math.min(page + span, total) do
            local xp = doc:getPageXPointer(p)
            if fragment(xp) ~= fragment(ws) then stop, whole = xp, true break end
            stop = xp
        end
        if not whole and page + span > total then stop, whole = self:last(), true end
        local lines = {}
        for line in (self:_text(start, stop) .. "\n"):gmatch("([^\n]*)\n") do
            table.insert(lines, line)
        end
        if whole or #lines > 1 then
            if not whole then table.remove(lines) end
            return { lines = lines, at = 1 }
        end
        span = span * 2
    end
end

--- The first of the places in `...` for which `ok` holds.
local function firstGood(ok, ...)
    for i = 1, select("#", ...) do
        local xp = select(i, ...)
        if xp and ok(xp) then return xp end
    end
end

--- Give every sentence of `para` its place, and find where the next begins.
function Book:_place(para)
    local doc, text = self.doc, para.text
    local words, ws, from = {}, para.first, 1
    local has_text = self.splitter.readable(text)
    for _i = 1, 20000 do
        local rest = text:sub(from)
        if not rest:find("%S") or has_text and not self.splitter.readable(rest) then break end
        local we = doc:getNextVisibleWordEnd(ws)
        local a, b
        if we then a, b = text:find(self:_text(ws, we), from, true) end
        if not a then
            -- The next paragraph's word; or, with text left over, a word
            -- that reads differently here: start afresh from it.
            if self.splitter.readable(rest) then para.chunk = nil end
            break
        end
        table.insert(words, { xp0 = ws, xp1 = we, a = a, b = b })
        from = b + 1
        local nxt = doc:getNextVisibleWordStart(we)
        if not nxt or nxt == ws then ws = nil break end
        ws = nxt
    end
    para.after = ws
    if #words == 0 and ws then para.stuck = true end
    -- The marks around the words of a sentence belong to it too, but they may
    -- stand in another text node ("<em>asked</em>."): try from both sides.
    local w = 1
    for _, s in ipairs(para) do
        while words[w] and words[w].b < s.a do w = w + 1 end
        local f = w
        while words[w] and words[w].a <= s.b do w = w + 1 end
        local first, last = words[f], words[w - 1]
        if first and w > f then
            local before, after = words[f - 1], words[w]
            local lead, tail = text:sub(s.a, first.a - 1), text:sub(last.b + 1, s.b)
            s.xp0 = lead == "" and first.xp0 or firstGood(
                function(xp) return self:_text(xp, first.xp0) == lead end,
                shift(first.xp0, -chars(lead)),
                before and shift(before.xp1, chars(text:sub(before.b + 1, s.a - 1)))) or first.xp0
            s.xp1 = tail == "" and last.xp1 or firstGood(
                function(xp) return self:_text(last.xp1, xp) == tail end,
                shift(last.xp1, chars(tail)),
                after and shift(after.xp0, -chars(text:sub(s.b + 1, after.a - 1)))) or last.xp1
        end
    end
    -- Pieces without a word of their own cannot be shown; leave them out.
    for i = #para, 1, -1 do
        if not para[i].xp0 then table.remove(para, i) end
    end
    for i, s in ipairs(para) do s.para, s.i = para, i end
end

--- The paragraph whose first word is at `ws`.
function Book:_paragraph(ws, chunk)
    chunk = chunk or self:_loadChunk(ws)
    while chunk.lines[chunk.at] and not chunk.lines[chunk.at]:find("%S") do
        chunk.at = chunk.at + 1
    end
    local text = chunk.lines[chunk.at]
    if not text then return nil end
    chunk.at = chunk.at + 1
    local para = self.splitter.split(text)
    para.text, para.first, para.chunk = text, ws, chunk
    self:_place(para)
    return para
end

--- The next paragraph with something to say.
function Book:_nextParagraph(para)
    for _i = 1, 5000 do
        local ws, chunk = para.after, para.chunk
        if not ws then return nil end
        if chunk and (fragment(ws) ~= fragment(para.first) or not chunk.lines[chunk.at]) then
            chunk = nil
        end
        local nxt = self:_paragraph(ws, chunk) or chunk and self:_paragraph(ws)
        if nxt and nxt.stuck and chunk then nxt = self:_paragraph(ws) end
        if not nxt or nxt.stuck then
            -- Nothing to be made of this word: go past it.
            logger.warn("ReadAloud: skipping a word at", ws)
            local after = self.doc:getNextVisibleWordStart(ws)
            if not after or after == ws then return nil end
            nxt = { first = ws, after = after }
        end
        if #nxt > 0 then return nxt end
        para = nxt
    end
end

--- Sentence after `s`, or nil at the end of the book.
function Book:next(s)
    if s.para[s.i + 1] then return s.para[s.i + 1] end
    if not s.para.next then
        s.para.next = self:_nextParagraph(s.para)
        s.para.chunk = nil
    end
    return s.para.next and s.para.next[1]
end

--- Sentence before `s`, or nil at the beginning.
function Book:prev(s)
    if s.i > 1 then return s.para[s.i - 1] end
    local ws = s.para.first
    for _i = 1, 50 do
        local prev = self.doc:getPrevVisibleWordStart(ws)
        if not prev or prev == ws then return nil end
        ws = self:_paragraphStart(prev)
        local para = self:_paragraph(ws)
        if para and #para > 0 then return para[#para] end
    end
end

--- The sentence at `xp`: the one that covers it or, with `starting`, the
-- first that begins at or after it.
function Book:at(xp, starting)
    local ws = self:_wordFrom(xp)
    if not ws then return nil end
    local para = self:_paragraph(self:_paragraphStart(ws))
    if not para then return nil end
    if #para == 0 then para = self:_nextParagraph(para) end
    local s = para and para[1]
    for _i = 1, 2000 do
        if not s then return nil end
        -- compareXPointers(a, b): 1 when b comes after a.
        if starting then
            if self.doc:compareXPointers(xp, s.xp0) ~= -1 then return s end
        elseif self.doc:compareXPointers(xp, s.xp1) == 1 then
            return s
        end
        local nxt = self:next(s)
        if not nxt and not starting then return s end -- the end of the book
        s = nxt
    end
end

--- Where to begin on the page that starts at `xp`: its first new sentence,
-- or the one running through it when none begins there.
function Book:onPage(xp)
    local s = self:at(xp, true)
    local page = self:page(xp)
    if s and self:page(s.xp0) == page then return s end
    return self:at(xp) or s
end

--- Does a chapter from the table of contents begin between the end of
-- `before` and the end of `s`?  `toc` is ReaderToc's list.
function Book:startsChapter(before, s, toc)
    if s.i > 1 then return false end
    if fragment(before.xp0) ~= fragment(s.xp0) then return true end
    for _, e in ipairs(toc or {}) do
        local xp = e.xpointer
        if xp and fragment(xp) == fragment(s.xp0)
                and self.doc:compareXPointers(before.xp1, xp) == 1
                and self.doc:compareXPointers(xp, s.xp1) == 1 then return true end
    end
    return false
end

--- Pages (first, last) that `s` stands on.
function Book:pages(s) return self:page(s.xp0), self:page(s.xp1) end

--- Boxes on screen that cover `s`; empty when it is not on this page.
function Book:boxes(s)
    local ok, boxes = pcall(self.doc.getScreenBoxesFromPositions, self.doc, s.xp0, s.xp1, true)
    if not ok then logger.warn("ReadAloud: boxes failed:", boxes) end
    return ok and boxes or {}
end

--- Text of the whole book as lines, for preparing it ahead, part by part:
-- calls fn(line) for each paragraph from `xp` to the end, then from the
-- beginning up to there (unless `ahead_only`).
function Book:eachLine(xp, fn, ahead_only)
    local doc, n = self.doc, self.doc:getPageCount()
    local parts = {}
    for p = 1, n do
        local at = doc:getPageXPointer(p)
        if #parts == 0 or fragment(at) ~= fragment(parts[#parts].a) then
            if #parts > 0 then parts[#parts].b = at end
            table.insert(parts, { a = at })
        end
    end
    parts[#parts].b = self:last()
    local here = 1
    for i, part in ipairs(parts) do if fragment(part.a) == fragment(xp) then here = i end end
    for k = 0, ahead_only and #parts - here or #parts - 1 do
        local part = parts[(here - 1 + k) % #parts + 1]
        for line in (self:_text(part.a, part.b) .. "\n"):gmatch("([^\n]*)\n") do
            if self.splitter.readable(line) then fn(line) end
        end
    end
end

return Book
