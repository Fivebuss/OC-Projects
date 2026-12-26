-- /usr/lib/udfs/inode.lua
-- Good ol' inodes. I despise fat so im stealing ext2's method. Kinda
-- I cant be arsed to deal with indirect-ness, so it's simpler
-- And seek is slow AF
-- 128 bytes

local inode = {}

local STATE_FREE, STATE_USED, STATE_DELETED = 0, 1, 2
local TYPE_FILE, TYPE_DIR, TYPE_LINK = 0, 1, 2
local MAX_EXTENTS = 20
-- 0xffff means no block because I want block 0
local NO_BLOCK = 0xffff

local inodeCaches = {}

local function getInodeCache(ctx)
    local addr = ctx.address
    local cache = inodeCaches[addr]
    if not cache then
        cache = { sector = -1, data = "" }
        inodeCaches[addr] = cache
    end
    return cache
end

local function sectorOffset(id)
    return 1 + math.floor(id * 128 / 512), (id * 128) % 512
end

local function getInodeSectorCache(ctx, sector)
    local cache = getInodeCache(ctx)
    if cache.sector ~= sector then
        cache.sector = sector
        cache.data = ctx.disk.readSector(sector)
    end
    return cache.data
end

-- Big speed optimization
local function setInodeSectorCache(ctx, sector, data)
    local cache = getInodeCache(ctx)
    cache.sector = sector
    cache.data = data
end

-- This is disgusting
function inode.blob(ino)
    local u = ino._u
    local list = ino.extents or {}
    local count = math.min(#list, MAX_EXTENTS)
    local parts = {
        u.u8(ino.state), u.u8(ino.type), u.u32(ino.flags or 0),
        u.u32(ino.size or 0), u.u16(ino.blocks or 0), u.u16(ino.first or NO_BLOCK),
        u.u16(ino.parent or 0), ino.uuid or string.rep("\0", 8),
        u.u32(ino.created or 0), u.u32(ino.accessed or 0),
        u.u32(ino.modified or 0), u.u32(ino.ctime or 0),
        u.u32(ino.deleted or u.NO_DELETE), u.u16(ino.links or 1),
        u.u8(count), u.u8(0),
    }

    for i = 1, MAX_EXTENTS do
        local e = list[i]
        parts[#parts + 1] = u.u16(e and e.start or NO_BLOCK)
        parts[#parts + 1] = u.u16(e and e.len or 0)
    end
    return u.pad(table.concat(parts), 128)
end

function inode.read(ctx, id)
    if type(id) ~= "number" or id < 0 or id >= ctx.info.inodeCount or id % 1 ~= 0 then
        return nil, "invalid inode id"
    end

    local sector, offset = sectorOffset(id)
    local raw = getInodeSectorCache(ctx, sector):sub(offset + 1, offset + 128)
    if #raw ~= 128 then return nil, "short inode" end
    local u = ctx.u

    -- The actual thing
    local ino = {
        _u = u,
        _id = id,
        state = u.r8(raw, 1),
        type = u.r8(raw, 2),
        flags = u.r32(raw, 3),
        size = u.r32(raw, 7),
        blocks = u.r16(raw, 11),
        first = u.r16(raw, 13),
        parent = u.r16(raw, 15),
        uuid = raw:sub(17, 24),
        created = u.r32(raw, 25),
        accessed = u.r32(raw, 29),
        modified = u.r32(raw, 33),
        ctime = u.r32(raw, 37),
        deleted = u.r32(raw, 41),
        links = u.r16(raw, 45),
        extents = {},
    }
    if ino.links == 0 then ino.links = 1 end

    local count = math.min(u.r8(raw, 47), MAX_EXTENTS)
    for i = 1, count do
        local o = 48 + (i - 1) * 4
        local start, len = u.r16(raw, o + 1), u.r16(raw, o + 3)
        if len > 0 and start < ctx.info.dataBlocks and
            start + len <= ctx.info.dataBlocks then
            ino.extents[#ino.extents + 1] = { start = start, len = len }
        end
    end
    return ino
end

-- Please dont overwrite bad idea
function inode.write(ctx, id, ino)
    if type(id) ~= "number" or id < 0 or id >= ctx.info.inodeCount or id % 1 ~= 0 then
        return nil, "invalid inode id"
    end

    ino._u = ctx.u
    local sector, offset = sectorOffset(id)
    local raw = getInodeSectorCache(ctx, sector)
    local blob = inode.blob(ino)
    local newData = raw:sub(1, offset) .. blob .. raw:sub(offset + 129)
    ctx.disk.writeSector(sector, newData)
    setInodeSectorCache(ctx, sector, newData)
    return true
end

function inode.flushCache(ctx)
    local cache = getInodeCache(ctx)
    cache.sector = -1
    cache.data = ""
end

function inode.clearCache(address)
    local cache = inodeCaches[address]
    if cache then
        cache.sector = -1
        cache.data = ""
    end
end

local function initInode(ctx, ino, id, kind)
    local now = ctx.u.now()
    ino.state, ino.type, ino.flags = STATE_USED, kind or TYPE_FILE, 0
    ino.size, ino.blocks, ino.first, ino.parent = 0, 0, NO_BLOCK, 0
    ino.extents = {}
    ino.uuid, ino.created, ino.accessed = ctx.u.uuid(), now, now
    ino.modified, ino.ctime, ino.deleted = now, now, ctx.u.NO_DELETE
    ino.links = 1
    inode.write(ctx, id, ino)
    ctx.info.freeInodes = ctx.info.freeInodes - 1
    ctx.info.inodeHint = id + 1
    return id
end

function inode.allocate(ctx, kind)
    local hint = ctx.info.inodeHint or 0
    local max = ctx.info.inodeCount - 1
    for id = hint, max do
        local ino = inode.read(ctx, id)
        if ino and ino.state == STATE_FREE then return initInode(ctx, ino, id, kind) end
    end
    
    for id = 0, hint - 1 do
        local ino = inode.read(ctx, id)
        if ino and ino.state == STATE_FREE then return initInode(ctx, ino, id, kind) end
    end
    return nil, "no free inodes"
end

function inode.free(ctx, id)
    if id == 0 then return nil, "cannot free root inode" end
    local ino = inode.read(ctx, id)
    if not ino or ino.state ~= STATE_USED then return nil, "inode not allocated" end

    for _, e in ipairs(ino.extents or {}) do
        ctx.allocation.freeRun(ctx, e.start, e.len)
    end
    local now = ctx.u.now()
    ino.state, ino.type, ino.flags = STATE_FREE, TYPE_FILE, 0
    ino.size, ino.blocks, ino.first, ino.parent = 0, 0, NO_BLOCK, 0
    ino.extents = {}
    ino.uuid = string.rep("\0", 8)
    ino.created, ino.accessed, ino.modified, ino.ctime = 0, 0, 0, 0
    ino.deleted = now
    inode.write(ctx, id, ino)
    ctx.info.freeInodes = ctx.info.freeInodes + 1
    if id < (ctx.info.inodeHint or 0) then ctx.info.inodeHint = id end
    return true
end

inode.TYPE_FILE, inode.TYPE_DIR, inode.TYPE_LINK = TYPE_FILE, TYPE_DIR, TYPE_LINK
inode.STATE_FREE, inode.STATE_USED = STATE_FREE, STATE_USED
inode.MAX_EXTENTS, inode.NO_BLOCK = MAX_EXTENTS, NO_BLOCK
return inode
