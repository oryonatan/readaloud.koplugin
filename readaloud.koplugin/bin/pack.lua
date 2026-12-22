-- luajit pack.lua PLUGIN LIBOPUS IN OUT: pack a clip as Opus.
local opus = dofile(arg[1] .. "/opus.lua")
os.exit(opus.load(arg[2]) and opus.pack(dofile(arg[1] .. "/wav.lua"), arg[3], arg[4]) and 0 or 1)
