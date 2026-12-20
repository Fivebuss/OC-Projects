-- /usr/lib/udfs/allocation.lua
-- I ripoff fat-16 for allocation tables

local allocation = {}

-- alloc cache is a thing, huge speed. Idk memory use?
local allocCaches = {}

local function getCache(ctx)
    local addr = ctx.address
    local cache = allocCaches[addr]
    if not cache then
        cache = { sector = -1, data = "" }
        allocCaches[addr] = cache
    end
    return cache
end

local function locate(ctx, id)
    local byte = id * 2
    return ctx.info.allocStart + math.floor(byte / 512), byte % 512 + 1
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

    local sector, offset = locate(ctx, id)
    return ctx.u.r16(getSectorCache(ctx, sector), offset)
end

function allocation.write(ctx, id, value)
    if id < 0 or id >= ctx.info.dataBlocks then
        error("block out of range: " .. tostring(id), 2)
    end

    local sector, offset = locate(ctx, id)
    local raw = getSectorCache(ctx, sector)
    local newData = raw:sub(1, offset - 1) .. ctx.u.u16(value) .. raw:sub(offset + 2)
    ctx.disk.writeSector(sector, newData)
    setSectorCache(ctx, sector, newData)
end

function allocation.flushCache(ctx)
    local cache = getCache(ctx)
    cache.sector = -1
    cache.data = ""
end

function allocation.clearCache(address)
    local cache = allocCaches[address]
    if cache then
        cache.sector = -1
        cache.data = ""
    end
end

-- 512
function allocation.allocate(ctx)
    local hint = ctx.info.allocHint or 0
    local dataBlocks = ctx.info.dataBlocks
    for id = hint, dataBlocks - 1 do
        if allocation.read(ctx, id) == 0 then
            allocation.write(ctx, id, ctx.END)
            ctx.info.freeBlocks = ctx.info.freeBlocks - 1
            ctx.info.allocHint = id + 1
            return id
        end
    end

    for id = 0, hint - 1 do
        if allocation.read(ctx, id) == 0 then
            allocation.write(ctx, id, ctx.END)
            ctx.info.freeBlocks = ctx.info.freeBlocks - 1
            ctx.info.allocHint = id + 1
            return id
        end
    end

    return nil, "no free data blocks"
end

-- Cleanup time!
function allocation.free(ctx, id)
    if id == ctx.NO_BLOCK or id == ctx.END or id == ctx.RESERVED then return end
    if allocation.read(ctx, id) ~= 0 then
        allocation.write(ctx, id, 0)
        ctx.info.freeBlocks = ctx.info.freeBlocks + 1
        if id < (ctx.info.allocHint or 0) then ctx.info.allocHint = id end
    end
end

function allocation.freeChain(ctx, first, count)
    local current = first
    for _ = 1, count do
        if current == ctx.NO_BLOCK or current == ctx.END or
            current >= ctx.info.dataBlocks then
            break
        end

        local nextBlock = allocation.read(ctx, current)
        allocation.free(ctx, current)
        current = nextBlock
        if current == ctx.END then break end
    end
end

return allocation
