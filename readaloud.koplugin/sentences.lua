--[[--
Splitting a paragraph into the pieces that are spoken one at a time.

split(text) returns a list of { a, b, text, speech, goes_on }:
  a, b    first and last byte of the piece in `text`
  text    the piece as printed, white space tidied
  goes_on true when the sentence continues in the next piece
  speech  what the voice gets: the same, with what characters say wrapped in
          U+27E6 / U+27E7, so it can be read in a second voice

Everything works on one paragraph and depends on nothing else, so a book
prepared ahead yields exactly the pieces that reading live asks for.

The dialogue rules and the clause list come from the text parser of
audiobook.koplugin (AGPL-3.0) as extended for this plugin.
--]]

local M = {}

-- Longer pieces take the voice longer to start; shorter ones sound chopped.
local MAX_LEN = 300
local MIN_LEN = 80

local LD, RD = "\226\128\156", "\226\128\157" -- “ ”
local LS, RS = "\226\128\152", "\226\128\153" -- ‘ ’
local EM, EN, ELL = "\226\128\148", "\226\128\147", "\226\128\166"
local MARK_OPEN, MARK_CLOSE = "\226\159\166", "\226\159\167"

local function set(words)
    local s = {}
    for w in words:gmatch("%S+") do s[w] = true end
    return s
end

local CLOSERS = { '"', "'", ")", "]", RD, RS, "\194\187",
    "\227\128\141", "\227\128\143", "\227\128\139", "\227\128\145", "\239\188\137" }
local OPENERS = { '"', "'", "(", "[", LD, LS, "\194\171" }
-- 。 ！ ？ end a sentence with no space after them.
local CJK_ENDS = { "\227\128\130", "\239\188\129", "\239\188\159" }

local ABBREVIATIONS = set[[Mr Mrs Ms Dr Prof Rev Fr Sr Jr St Mt Capt Col Gen Lt Sgt
    Hon Messrs Mme Mlle vs etc cf Vol vol Fig fig approx Ave Rd]]
-- Always followed by more ("No. 5", "p. 12"); alone they can end a sentence.
local BEFORE_NUMBER = set[[No no Nos nos p pp Ch ch]]
local CONJUNCTIONS = set[[and but or nor for yet so which who that where when while
    although because since unless if after before]]

local function hasAt(s, i, list)
    for _, c in ipairs(list) do
        if s:sub(i, i + #c - 1) == c then return #c end
    end
end

-- Something to say: a letter, a digit or any non-ASCII character that is not
-- punctuation (U+2000-206F, U+3000-303F, NBSP, middle dot).
local function readable(s)
    if s:match("%w") then return true end
    s = s:gsub("\226[\128\129][\128-\191]", ""):gsub("\227\128[\128-\191]", "")
        :gsub("\194[\160\173\183\171\187]", "")
    return s:match("[\128-\255]") ~= nil
end
M.readable = readable

local function isAbbreviation(text, dot)
    local word = text:sub(1, dot - 1):match("([%a%.]+)$")
    if not word then return false end
    if ABBREVIATIONS[word] then return true end
    if BEFORE_NUMBER[word] and text:match("^%s+%d", dot + 1) then return true end
    -- Initials ("J. R. Tolkien") and "e.g.", but not the word I.
    return word ~= "I" and (word:match("^%u$") or word:match("^%a%.%a$")) ~= nil
end

--- Last byte of the sentence that starts at `from`.
local function sentenceEnd(text, from)
    local i, n = from, #text
    while i <= n do
        local c = text:sub(i, i)
        local len = c:match("[%.%?!]") and 1 or (text:sub(i, i + 2) == ELL and 3)
        local cjk = not len and c:byte() >= 0xE3 and hasAt(text, i, CJK_ENDS)
        if len or cjk then
            local single_dot = c == "."
            local e = i + (len or cjk) - 1
            while true do -- "?!", "..."
                local more = text:match("^[%.%?!]+", e + 1)
                    or (text:sub(e + 1, e + 3) == ELL and ELL)
                if not more then break end
                e, single_dot = e + #more, false
            end
            while true do -- closing quotes and brackets stay with it
                local k = hasAt(text, e + 1, CLOSERS)
                if not k then break end
                e = e + k
            end
            if e >= n or cjk then return math.min(e, n) end
            if text:match("^%s", e + 1) and not (single_dot and isAbbreviation(text, i)) then
                -- "Where?" she asked: goes on in lower case.
                local k = text:find("%S", e + 1) or n
                k = k + (hasAt(text, k, OPENERS) or 0)
                if not text:match("^%l", k) then return e end
            end
            i = e + 1
        else
            i = i + 1
        end
    end
    return n
end

--- Cut a..b into pieces of at most MAX_LEN at the best place in reach.
local function cutLong(text, a, b, out)
    while b - a + 1 > MAX_LEN do
        local best, best_rank = nil, 0
        local lo, hi = a + MIN_LEN, a + MAX_LEN - 1
        for i = lo, math.min(hi, b - MIN_LEN) do
            if text:match("^%s", i) then
                local before, rank = text:sub(i - 1, i - 1), 1
                if before == ";" or before == ":" then rank = 4
                elseif text:sub(i - 3, i - 1) == EM or text:sub(i - 3, i - 1) == EN then rank = 4
                elseif before == "," then
                    rank = CONJUNCTIONS[text:match("^%s+(%a+)", i) or ""] and 3 or 2
                end
                if rank >= best_rank then best, best_rank = i, rank end
            end
        end
        if not best then
            -- No spaces (Chinese, Japanese) or the rest is short: after a
            -- clause mark if there is one, else between two characters.
            if b - a + 1 <= MAX_LEN + MIN_LEN then break end
            for i = lo, hi - 3 do
                local three = text:sub(i, i + 2)
                if three == "\239\188\140" or three == "\227\128\129" then best = i + 3 end
            end
            if not best then
                best = hi
                while best > lo and (text:byte(best) or 0) >= 0x80 and text:byte(best) < 0xC0 do
                    best = best - 1
                end
            end
        end
        table.insert(out, { a = a, b = best - 1, goes_on = true })
        a = text:find("%S", best) or b + 1
    end
    if a <= b then table.insert(out, { a = a, b = b }) end
end

-- ── Dialogue ────────────────────────────────────────────────────────

local function afterBreak(s, i)
    if i == 1 or s:sub(i - 1, i - 1):match("[%s%(%[%-]") then return true end
    local d = i > 3 and s:sub(i - 3, i - 1)
    return d == EM or d == EN or d == LD or d == LS
end

local function endsWithPunct(s)
    local d = s:sub(-3)
    return s:match("[,%.!%?;:%-]$") ~= nil or d == EM or d == EN or d == ELL
end

-- Speech, rather than a quoted word or title?  `inner` has no outer marks.
local function looksSpoken(inner, had_speech)
    inner = inner:gsub("^%s+", ""):gsub("%s+$", "")
    local words = select(2, inner:gsub("%S+", ""))
    if words == 0 then return false end
    if not endsWithPunct(inner) then return words >= 5 end
    return had_speech or words > 2 or not inner:match("^%l")
end

local function doubleSpans(line)
    local spans, open_at, open_len = {}, nil, 0
    local i = 1
    while true do
        local a = line:find('"', i, true) or math.huge
        local b = line:find(LD, i, true) or math.huge
        local c = line:find(RD, i, true) or math.huge
        local at = math.min(a, b, c)
        if at == math.huge then break end
        local len = at == a and 1 or 3
        local nxt = line:sub(at + 1, at + 1)
        local opens = at == b
            or at == a and afterBreak(line, at) and nxt ~= "" and not nxt:match("%s")
        if opens then
            -- Still open: a speech over several paragraphs opens each one
            -- anew and is only closed at its very end.
            if open_at then table.insert(spans, { open_at, at - 1 }) end
            open_at, open_len = at, len
        elseif open_at then
            if looksSpoken(line:sub(open_at + open_len, at - 1), #spans > 0) then
                table.insert(spans, { open_at, at + len - 1 })
            end
            open_at = nil
        end
        i = at + len
    end
    if open_at then table.insert(spans, { open_at, #line }) end
    return spans
end

-- 'Single quoted' dialogue, as in many British books.  An apostrophe looks
-- the same as a closing mark, so only one that follows punctuation counts.
local function singleSpans(line)
    local spans, i = {}, 1
    while true do
        local a = line:find("'", i, true) or math.huge
        local b = line:find(LS, i, true) or math.huge
        local at = math.min(a, b)
        if at == math.huge then break end
        local len = at == a and 1 or 3
        i = at + len
        local nxt = line:sub(i, i)
        if afterBreak(line, at) and nxt ~= "" and not nxt:match("%s") then
            local close_mark, from = len == 1 and "'" or RS, i
            while true do
                local c = line:find(close_mark, from, true)
                if not c then break end
                from = c + #close_mark
                if endsWithPunct(line:sub(at + len, c - 1)) and not line:match("^%w", from) then
                    if looksSpoken(line:sub(at + len, c - 1), #spans > 0) then
                        table.insert(spans, { at, from - 1 })
                    end
                    i = from
                    break
                end
            end
        end
    end
    return spans
end

local function dialogueSpans(line)
    local function first(...)
        local at = math.huge
        for _, q in ipairs({ ... }) do at = math.min(at, line:find(q, 1, true) or math.huge) end
        return at
    end
    local double, single = first('"', LD, RD), first("'", LS)
    if single < double then
        local spans = singleSpans(line)
        if spans[1] and spans[1][1] < double then return spans end
    end
    return double < math.huge and doubleSpans(line) or {}
end

-- `text` from byte a to b with the spans inside it wrapped in the marks.
local function markRange(text, a, b, spans)
    local out, pos = {}, a
    for _, sp in ipairs(spans) do
        local from, to = math.max(sp[1], pos), math.min(sp[2], b)
        if from <= to and readable(text:sub(from, to)) then
            table.insert(out, text:sub(pos, from - 1))
            table.insert(out, MARK_OPEN .. text:sub(from, to) .. MARK_CLOSE)
            pos = to + 1
        end
    end
    table.insert(out, text:sub(pos, b))
    return table.concat(out)
end

local function tidy(s)
    s = s:gsub("\194\173", ""):gsub("\194\160", " "):gsub("[%z\1-\31]", " ")
    return (s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

function M.split(text)
    local ranges, pos = {}, text:find("%S")
    while pos do
        local e = sentenceEnd(text, pos)
        if readable(text:sub(pos, e)) then
            cutLong(text, pos, e, ranges)
        elseif #ranges > 0 then
            ranges[#ranges].b = e -- a stray mark: leave it with the last one
        end
        pos = text:find("%S", e + 1)
    end
    local spans = dialogueSpans(text)
    for _, r in ipairs(ranges) do
        r.text = tidy(text:sub(r.a, r.b))
        r.speech = #spans > 0 and tidy(markRange(text, r.a, r.b, spans)) or r.text
    end
    return ranges
end

return M
