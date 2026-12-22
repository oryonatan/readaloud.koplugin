--[[--
Keeps clips as Opus, about a twelfth of their size (libopus, BSD licence).

A file is "RAO1", the sample rate, the number of samples and the encoder's
delay (4 bytes each), then packets of 20 ms, each after its length (2 bytes).
--]]

local ffi = require("ffi")

local Opus = {}

local BITRATE = 32000 -- clear speech with room to spare
local EFFORT = 5      -- of 10
local LOW_DELAY = 2051 -- this mode keeps the sharp sounds best and is quickest

pcall(ffi.cdef, [[
typedef struct OpusEncoder OpusEncoder;
typedef struct OpusDecoder OpusDecoder;
OpusEncoder *opus_encoder_create(int32_t, int, int, int *);
void opus_encoder_destroy(OpusEncoder *);
int opus_encoder_ctl(OpusEncoder *, int, ...);
int32_t opus_encode(OpusEncoder *, const int16_t *, int, unsigned char *, int32_t);
OpusDecoder *opus_decoder_create(int32_t, int, int *);
void opus_decoder_destroy(OpusDecoder *);
int opus_decode(OpusDecoder *, const unsigned char *, int32_t, int16_t *, int, int);
]])

local RATES = { [8000] = true, [12000] = true, [16000] = true, [24000] = true, [48000] = true }
local lib

--- `path` of libopus.so.  False where it does not run.
function Opus.load(path)
    if lib == nil then
        local ok, l = pcall(ffi.load, path)
        lib = ok and pcall(function() return l.opus_encode end) and l or false
    end
    return lib ~= false
end

--- 16-bit mono samples -> file contents, or nil.
function Opus.encode(pcm, n, rate)
    if not lib or not RATES[rate] then return nil end
    local err = ffi.new("int[1]")
    local enc = lib.opus_encoder_create(rate, 1, LOW_DELAY, err)
    if err[0] ~= 0 then return nil end
    local function set(what, v) lib.opus_encoder_ctl(enc, what, ffi.new("int32_t", v)) end
    set(4002, BITRATE)
    set(4010, EFFORT)
    local look = ffi.new("int32_t[1]")
    lib.opus_encoder_ctl(enc, 4027, look)
    local frame = rate / 50
    local packets = math.ceil((n + look[0]) / frame)
    local padded = ffi.new("int16_t[?]", packets * frame)
    ffi.copy(padded, pcm, n * 2)
    local head = ffi.new("uint32_t[3]", rate, n, look[0])
    local out, buf = { "RAO1", ffi.string(head, 12) }, ffi.new("unsigned char[1500]")
    for i = 0, packets - 1 do
        local len = lib.opus_encode(enc, padded + i * frame, frame, buf, 1500)
        if len < 1 then out = nil break end
        out[#out + 1] = string.char(len % 256, math.floor(len / 256)) .. ffi.string(buf, len)
    end
    lib.opus_encoder_destroy(enc)
    return out and table.concat(out)
end

--- File contents -> samples (int16_t *), their number, rate; nil if damaged.
function Opus.decode(s)
    if not lib or #s < 18 or s:sub(1, 4) ~= "RAO1" then return nil end
    local head = ffi.new("uint32_t[3]")
    ffi.copy(head, s:sub(5, 16), 12)
    local rate, n, look = tonumber(head[0]), tonumber(head[1]), tonumber(head[2])
    if not RATES[rate] or n > rate * 600 or look > rate then return nil end
    local err = ffi.new("int[1]")
    local dec = lib.opus_decoder_create(rate, 1, err)
    if err[0] ~= 0 then return nil end
    local frame = rate / 50
    local packets = math.ceil((n + look) / frame)
    local pcm = ffi.new("int16_t[?]", packets * frame)
    local src, pos, ok = ffi.cast("const unsigned char *", s), 16, true
    for i = 0, packets - 1 do
        local len = pos + 2 <= #s and src[pos] + src[pos + 1] * 256 or 0
        if len == 0 or pos + 2 + len > #s
                or lib.opus_decode(dec, src + pos + 2, len, pcm + i * frame, frame, 0) ~= frame then
            ok = false
            break
        end
        pos = pos + 2 + len
    end
    lib.opus_decoder_destroy(dec)
    if not ok then return nil end
    return pcm + look, n, rate, pcm -- the last keeps the memory alive
end

--- WAV file -> packed file.  `wav` is the wav module.
function Opus.pack(wav, path, out)
    local s, n, rate = wav.samples(path)
    local data = s and Opus.encode(ffi.cast("const int16_t *", s), n, rate)
    local f = data and io.open(out, "wb")
    if not f then return false end
    local ok = f:write(data)
    f:close()
    return ok and true or false
end

--- Packed file -> WAV file.
function Opus.unpack(wav, path, out)
    local f = io.open(path, "rb")
    if not f then return false end
    local s = f:read("*a")
    f:close()
    local pcm, n, rate, keep = Opus.decode(s)
    if not pcm then return false end
    local ok = wav.write(out, ffi.string(pcm, n * 2), rate)
    return ok, keep
end

return Opus
