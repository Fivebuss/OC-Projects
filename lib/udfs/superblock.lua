-- /usr/lib/udfs/superblock.lua
-- The big guy

local superblock = {}

local MAGIC = "UDFS" -- it's almost magic!
local VERSION = 2
local INODE_SIZE = 128
local SECTOR_SIZE = 512
local BITS_PER_SECTOR = SECTOR_SIZE * 8

-- It can be 4MB or 512kb or between
local function geometry(totalSectors, inodeCount)
    local allocStart = 1 + math.floor(inodeCount * INODE_SIZE / SECTOR_SIZE)
    local dataStart = allocStart
    for _ = 1, 8 do
        local blocks = totalSectors - dataStart
        local nextStart = allocStart + math.ceil(blocks / BITS_PER_SECTOR)
        if nextStart == dataStart then break end
        dataStart = nextStart
    end

    if dataStart >= totalSectors or dataStart < allocStart then
        return nil, "disk too small for UDFS"
    end

    return dataStart, totalSectors - dataStart, allocStart
end

-- uint32 shenanigans despite my time resolution being in ticks lol
function superblock.blob(ctx, info)
    local u = ctx.u
    local raw = table.concat({
        u.pad(MAGIC, 4), u.u16(info.version), u.u16(ctx.disk.sectorSize),
        u.u16(ctx.disk.sectorSize), u.u32(ctx.disk.capacity),
        u.u16(ctx.inodeCount), u.u16(info.freeInodes), u.u32(info.dataBlocks),
        u.u32(info.freeBlocks), u.u16(0), u.u32(1), u.u32(info.allocStart),
        u.u32(info.dataStart), u.u32(info.created), u.u32(info.mounted),
    })

    return u.pad(raw, SECTOR_SIZE)
end

function superblock.read(ctx)
    local raw = ctx.disk.readSector(0)
    if raw:sub(1, 4) ~= MAGIC then return nil, "not a UDFS filesystem" end
    local u = ctx.u
    local info = {
        version = u.r16(raw, 5),
        sectorSize = u.r16(raw, 7),
        blockSize = u.r16(raw, 9),
        totalSize = u.r32(raw, 11),
        inodeCount = u.r16(raw, 15),
        freeInodes = u.r16(raw, 17),
        dataBlocks = u.r32(raw, 19),
        freeBlocks = u.r32(raw, 23),
        root = u.r16(raw, 27),
        inodeStart = u.r32(raw, 29),
        allocStart = u.r32(raw, 33),
        dataStart = u.r32(raw, 37),
        created = u.r32(raw, 41),
        mounted = u.r32(raw, 45),
    }
    if info.version ~= VERSION then
        return nil, "unsupported UDFS version: " .. tostring(info.version)
    end

    if info.sectorSize ~= SECTOR_SIZE or info.blockSize ~= SECTOR_SIZE then
        return nil, "unsupported UDFS geometry. This shouldn't happen!!!"
    end

    if info.inodeCount ~= ctx.inodeCount or info.inodeStart ~= 1 or info.root ~= 0 then
        return nil, "invalid UDFS inode table"
    end

    if info.totalSize ~= ctx.disk.capacity then
        return nil, "UDFS size does not match drive capacity"
    end

    local dataStart, dataBlocks, allocStart = geometry(ctx.disk.totalSectors,
        ctx.inodeCount)
    if not dataStart or info.dataStart ~= dataStart or
        info.allocStart ~= allocStart or info.dataBlocks ~= dataBlocks then
        return nil, "invalid UDFS disk geometry"
    end

    if info.freeBlocks > dataBlocks or info.freeInodes > ctx.inodeCount then
        return nil, "invalid UDFS free space counters"
    end
    return info
end

function superblock.save(ctx)
    ctx.disk.writeSector(0, superblock.blob(ctx, ctx.info))
end

function superblock.mount(ctx)
    local info, err = superblock.read(ctx)
    if not info then return nil, err end

    ctx.info = info
    local root = ctx.inode.read(ctx, 0)
    if not root or root.state ~= 1 or root.type ~= 1 then
        return nil, "invalid UDFS root inode"
    end

    info.mounted = ctx.u.now()
    superblock.save(ctx)
    return true
end

function superblock.format(ctx)
    local dataStart, dataBlocks, allocStart = geometry(ctx.disk.totalSectors,
        ctx.inodeCount)
    if not dataStart then return nil, dataBlocks end

    local zeros = string.rep("\0", ctx.disk.sectorSize)
    for sector = 0, dataStart - 1 do ctx.disk.writeSector(sector, zeros) end

    ctx.allocation.clearCache(ctx.address)
    ctx.inode.clearCache(ctx.address)

    local now = ctx.u.now()
    ctx.info = {
        version = VERSION,
        inodeCount = ctx.inodeCount,
        freeInodes = ctx.inodeCount,
        freeBlocks = dataBlocks,
        dataBlocks = dataBlocks,
        root = 0,
        inodeStart = 1,
        allocStart = allocStart,
        dataStart = dataStart,
        created = now,
        mounted = now,
    }

    superblock.save(ctx)

    local id = ctx.inode.allocate(ctx, 1)
    if id ~= 0 then return nil, "failed to allocate root inode" end

    local block = ctx.allocation.allocate(ctx, 1)
    if not block then return nil, "failed to allocate root block" end

    local root = ctx.inode.read(ctx, 0)
    root.first, root.blocks, root.parent = block, 1, 0
    root.extents = { { start = block, len = 1 } }
    ctx.inode.write(ctx, 0, root)
    ctx.directory.write(ctx, root, {
        { id = 0, name = "." }, { id = 0, name = ".." },
    })

    superblock.save(ctx)
    return true
end

superblock.geometry = geometry
superblock.VERSION = VERSION
return superblock
