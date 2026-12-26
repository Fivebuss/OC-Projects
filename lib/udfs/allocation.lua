-- /usr/lib/udfs/allocation.lua
-- I ripoff fat-16 for allocation tables

local allocation = {}

-- alloc cache is a thing, huge speed. Idk memory use?
local caches = {}

local function getCache(ctx)
    local addr = ctx.address
    local cache = caches[addr]
    if not cache then
        cache = { sector = -1, data = "" }
        caches[addr] = cache
    end
    return cache
end

local function locate(ctx, id)
    local byte = math.floor(id / 8)
    return ctx.info.allocStart + math.floor(byte / 512), (byte % 512) + 1,
        1 << (id % 8)
end

local function getSectorCache(ctx, sector)
    local cache = getCache(ctx)
    if cache.sector ~= sector then
        cache.sector = sector
        cache.data = ctx.disk.readSector(sector)
    end
    return cache.data
end

local function setSectorCache(ctx, sector, data)
    local cache = getCache(ctx)
    cache.sector = sector
    cache.data = data
end

-- I don't wish to know what happens if the bin is manually edited
function allocation.read(ctx, id)
    if id < 0 or id >= ctx.info.dataBlocks then
        error("block out of range: " .. tostring(id), 2)
    end

    local sector, offset, mask = locate(ctx, id)
    return (getSectorCache(ctx, sector):byte(offset) & mask) ~= 0 and 1 or 0
end

function allocation.write(ctx, id, value)
    if id < 0 or id >= ctx.info.dataBlocks then
        error("block out of range: " .. tostring(id), 2)
    end

    local sector, offset, mask = locate(ctx, id)
    local raw = getSectorCache(ctx, sector)
    local byte = raw:byte(offset)
    local updated = value ~= 0 and (byte | mask) or (byte & ~mask)
    if updated == byte then return end
    
    local data = raw:sub(1, offset - 1) .. string.char(updated) ..
        raw:sub(offset + 1)
    ctx.disk.writeSector(sector, data)
    setSectorCache(ctx, sector, data)
end

function allocation.mark(ctx, start, count)
    for id = start, start + count - 1 do allocation.write(ctx, id, 1) end
end

function allocation.flushCache(ctx)
    local cache = getCache(ctx)
    cache.sector = -1
    cache.data = ""
end

function allocation.clearCache(address)
    local cache = caches[address]
    if cache then
        cache.sector = -1
        cache.data = ""
    end
end

-- 512
local function scan(ctx, count, lo, hi)
    local run, start = 0
    for id = lo, hi do
        if allocation.read(ctx, id) == 0 then
            if run == 0 then start = id end
            run = run + 1
            if run >= count then return start end
        else
            run = 0
        end
    end
end

function allocation.allocate(ctx, count)
    count = math.floor(count or 1)
    local total, hint = ctx.info.dataBlocks, ctx.info.allocHint or 0
    if count <= 0 or count > total or ctx.info.freeBlocks < count then
        return nil, "no free data blocks"
    end

    local start = scan(ctx, count, hint, total - 1)
    if not start and hint > 0 then start = scan(ctx, count, 0, hint - 1) end
    if not start then return nil, "no free data blocks" end

    allocation.mark(ctx, start, count)
    ctx.info.freeBlocks = ctx.info.freeBlocks - count
    ctx.info.allocHint = (start + count) % total
    return start
end

-- Cleanup time!
function allocation.free(ctx, id)
    if id < 0 or id >= ctx.info.dataBlocks then return end
    if allocation.read(ctx, id) ~= 0 then
        allocation.write(ctx, id, 0)
        ctx.info.freeBlocks = ctx.info.freeBlocks + 1
        if id < (ctx.info.allocHint or 0) then ctx.info.allocHint = id end
    end
end

function allocation.freeRun(ctx, start, count)
    for id = start, start + count - 1 do allocation.free(ctx, id) end
end

return allocation
