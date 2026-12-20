-- /usr/lib/udfs/util.lua
-- mannnnn why cant OC have high resolution timers. Oh well
-- I hate uint32 anyway but it's supported because I originally tested in ocelot
-- Thank goodness I found ocelot ocemu sucked

local util = {}

local U32MAX = 0xffffffff
local NO_DELETE = U32MAX

function util.u8(n) return string.char(n & 0xff) end

function util.u16(n) return string.char(n & 0xff, (n >> 8) & 0xff) end

function util.u32(n)
    return string.char(n & 0xff, (n >> 8) & 0xff, (n >> 16) & 0xff,
        (n >> 24) & 0xff)
end

function util.r8(s, o) return s:byte(o) end

function util.r16(s, o) return s:byte(o) | (s:byte(o + 1) << 8) end

function util.r32(s, o)
    return s:byte(o) | (s:byte(o + 1) << 8) | (s:byte(o + 2) << 16) |
        (s:byte(o + 3) << 24)
end

function util.pad(data, size)
    local diff = size - #data
    if diff <= 0 then return data end
    return data .. string.rep("\0", diff)
end

-- doDaylightCycle I almost forgot about. Ok this stops it from being overflowed
function util.now()
    local t = math.floor(os.time() or 0)
    if t < 0 then t = 0 end

    t = t & U32MAX
    if t == NO_DELETE then t = NO_DELETE - 1 end
    return t
end

function util.uuid()
    local bytes = {}
    for i = 1, 8 do bytes[i] = string.char(math.random(0, 255)) end
    return table.concat(bytes)
end

function util.hex(data)
    return (tostring(data):gsub(".", function(c)
        return string.format("%02x", c:byte())
    end))
end

function util.validName(name)
    return type(name) == "string" and #name >= 1 and #name <= 255 and
        not name:find("\0", 1, true) and not name:find("/", 1, true)
end

util.NO_DELETE = NO_DELETE
util.U32MAX = U32MAX
return util
