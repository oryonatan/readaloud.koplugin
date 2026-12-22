--[[-- The little that is needed of WAV files: length, repair, cutting,
and getting the samples in and out. --]]

local Wav = {}

local function u32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return d and a + b * 256 + c * 65536 + d * 16777216
end
local function u16(s, i)
    local a, b = s:byte(i, i + 1)
    return b and a + b * 256
end
local function le32(n)
    return string.char(n % 256, math.floor(n / 256) % 256,
        math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

--- { rate, channels, align, data (offset), size, ms }, or nil.
-- A size the header gets wrong (streamed speech has 0 or 0xFFFFFFFF there)
-- is taken from the file, and `streamed` set.
function Wav.info(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local len = f:seek("end")
    f:seek("set", 0)
    local head = f:read(4096) or ""
    f:close()
    if head:sub(1, 4) ~= "RIFF" or head:sub(9, 12) ~= "WAVE" then return nil end
    local w, pos = {}, 13
    while pos + 8 <= #head do
        local id, size = head:sub(pos, pos + 3), u32(head, pos + 4)
        if id == "fmt " then
            w.fmt = head:sub(pos, pos + 7 + size)
            w.channels, w.rate = u16(head, pos + 10), u32(head, pos + 12)
            w.align, w.bits = u16(head, pos + 20), u16(head, pos + 22)
        elseif id == "data" then
            if not w.rate or w.bits ~= 16 or w.align == 0 then return nil end
            w.data = pos + 7
            local there = len - w.data
            w.streamed = size == 0 or size >= 0x7FFFFFFF
            w.short = not w.streamed and size > there
            w.size = (w.streamed or w.short) and there or size
            w.size = w.size - w.size % w.align
            if w.size == 0 then return nil end
            w.ms = w.size / w.align * 1000 / w.rate
            return w
        end
        pos = pos + 8 + size + size % 2
    end
end

--- Copy `path` to `out` from `from_ms` on, with a proper header.
function Wav.cut(path, out, from_ms)
    local w = Wav.info(path)
    local f = w and io.open(path, "rb")
    if not f then return false end
    local skip = math.floor(math.max(0, from_ms) * w.rate / 1000) * w.align
    f:seek("set", w.data + math.min(skip, w.size))
    local pcm = f:read(math.max(0, w.size - skip)) or ""
    f:close()
    if pcm == "" then return false end
    local o = io.open(out, "wb")
    if not o then return false end
    local ok = o:write("RIFF", le32(4 + #w.fmt + 8 + #pcm), "WAVE", w.fmt,
        "data", le32(#pcm), pcm)
    o:close()
    return ok and true or false
end

--- The samples of a one-channel file: string, number, rate.
function Wav.samples(path)
    local w = Wav.info(path)
    if not w or w.channels ~= 1 or w.short then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    f:seek("set", w.data)
    local s = f:read(w.size)
    f:close()
    if s and #s == w.size then return s, w.size / 2, w.rate end
end

--- Write one channel of 16-bit samples (a string).
function Wav.write(path, s, rate)
    local f = io.open(path, "wb")
    if not f then return false end
    local ok = f:write("RIFF", le32(#s + 36), "WAVEfmt ", le32(16), "\1\0\1\0",
        le32(rate), le32(rate * 2), "\2\0\16\0", "data", le32(#s), s)
    f:close()
    return ok and true or false
end

return Wav
