--[[--
Finds the voice servers on the home network, so that nobody has to type an
address.

Asks every address of the Kindle's own network (192.168.1.1 to .254, say) for
the server's port, all at the same moment; computers answer within a tenth of
a second.  The server needs nothing for this, and whatever its firewall lets
through for reading is enough here too.
--]]

local json = require("json")
local socket = require("socket")

local Find = {}

local PORT = 8880
local WAIT_S = 2 -- for computers that are slow to answer (Wi-Fi saving power)

--- "192.168.1." or nil when there is no network.
local function ownNetwork()
    local u = socket.udp()
    if not u then return nil end
    u:setpeername("10.255.255.255", 1) -- sends nothing, only picks a way out
    local ip = u:getsockname()
    u:close()
    if not ip or ip == "0.0.0.0" or ip:match("^127%.") then return nil end
    return ip:match("^(%d+%.%d+%.%d+%.)%d+$")
end

--- What a server says of itself, or nil if it is something else.
local function ask(s, host)
    s:settimeout(1.5) -- without "t", which would leave the 0 from connecting in force
    if not s:send("GET /health HTTP/1.0\r\nHost: " .. host .. "\r\nConnection: close\r\n\r\n") then return nil end
    local all, _err, some = s:receive(4096)
    local body = (all or some or ""):match("^HTTP/1%.%d 200.-\r\n\r\n(.*)")
    local ok, t = pcall(json.decode, body or "")
    if ok and type(t) == "table" and t.ok == true and t.dialogue ~= nil then return t end
end

--- A list of { address, name }; nil without a network.  Takes up to a few
-- seconds, in which KOReader waits.  `port`: also look there.
function Find.look(port)
    local net, ports = ownNetwork(), { PORT }
    if port and port ~= PORT then table.insert(ports, port) end
    local sim = os.getenv("READALOUD_FIND") -- for the tests: "127.0.0. 8899"
    if sim then net, ports = sim:match("^%S+"), { tonumber(sim:match("%d+$")) } end
    if not net then return nil end

    local waiting, address, open = {}, {}, {}
    for _, p in ipairs(ports) do
        for i = 1, 254 do
            local s = socket.tcp()
            if not s then break end
            s:settimeout(0)
            local ok, err = s:connect(net .. i, p)
            if ok or err == "timeout" or err:find("progress") then
                table.insert(waiting, s)
                address[s] = { net .. i .. ":" .. p, i }
            else
                s:close()
            end
        end
    end
    local stop = socket.gettime() + WAIT_S
    while #waiting > 0 and socket.gettime() < stop do
        local _, ready = socket.select(nil, waiting, 0.2)
        local left = {}
        for _, s in ipairs(waiting) do
            if not ready[s] then table.insert(left, s)
            elseif s:getpeername() then table.insert(open, s)
            else s:close() end -- refused
        end
        waiting = left
    end
    for _, s in ipairs(waiting) do s:close() end

    table.sort(open, function(a, b) return address[a][2] < address[b][2] end)
    local found = {}
    for _, s in ipairs(open) do
        local t = ask(s, address[s][1])
        s:close()
        if t then
            table.insert(found, { address = address[s][1], name = type(t.name) == "string" and t.name:sub(1, 40) or nil })
        end
    end
    return found
end

return Find
