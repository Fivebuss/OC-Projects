-- /usr/lib/udfs/directory.lua
-- Directories are more difficult than everything else...

local directory = {}

local SIZE = 512

local function packEntry(ctx, id, name)
    return ctx.u.u16(id) .. ctx.u.u8(#name) .. name
end

-- please dont corrupt please dont corrupt again
local function parseBlock(ctx, raw, out)
    local pos = 1
    while pos + 2 <= SIZE do
        local length = raw:byte(pos + 2)
        if length == 0 then return true end
        if pos + 2 + length > SIZE then return nil, "corrupt directory entry" end

        local id = ctx.u.r16(raw, pos)
        out[#out + 1] = {
            id = id,
            inode = id,
            name = raw:sub(pos + 3, pos + 2 + length),
        }
        pos = pos + 3 + length
    end

    return true
end

local function findInBlock(ctx, raw, name)
    local pos = 1
    while pos + 2 <= SIZE do
        local length = raw:byte(pos + 2)
        if length == 0 then return nil end
        if pos + 2 + length > SIZE then return nil, "corrupt directory entry" end

        if raw:sub(pos + 3, pos + 2 + length) == name then
            return ctx.u.r16(raw, pos)
        end
        pos = pos + 3 + length
    end
    return nil
end

local function freeOffsetInBlock(ctx, raw)
    local pos = 1
    while pos + 2 <= SIZE do
        local length = raw:byte(pos + 2)
        if length == 0 then return pos end
        if pos + 2 + length > SIZE then return nil, "corrupt directory entry" end
        pos = pos + 3 + length
    end
    return nil, "block full"
end

local function locateInBlock(ctx, raw, name)
    local pos = 1
    while pos + 2 <= SIZE do
        local length = raw:byte(pos + 2)
        if length == 0 then return nil end
        if pos + 2 + length > SIZE then return nil, "corrupt directory entry" end

        if raw:sub(pos + 3, pos + 2 + length) == name then
            return pos, length
        end
        pos = pos + 3 + length
    end
    return nil
end

local function lastBlockOf(ctx, ino)
    local current = ino.first
    for _ = 1, ino.blocks do
        if current == ctx.NO_BLOCK or current == ctx.END or
            current >= ctx.info.dataBlocks then
            return nil, "invalid chain"
        end

        local nextBlock = ctx.allocation.read(ctx, current)
        if nextBlock == ctx.END then return current end
        current = nextBlock
    end
    return nil, "invalid chain"
end

-- Just figures out what it has to point to
function directory.read(ctx, ino)
    local out = {}
    local current = ino.first
    for _ = 1, ino.blocks do
        if current == ctx.NO_BLOCK or current == ctx.END or
            current >= ctx.info.dataBlocks then
            break
        end

        local raw = ctx.blocks.read(ctx, current)
        local ok, err = parseBlock(ctx, raw, out)
        if not ok then return nil, err end

        current = ctx.allocation.read(ctx, current)
        if current == ctx.END then break end
    end

    return out
end

-- I think unicode entries work now?
function directory.write(ctx, ino, entries)
    local chunks, current = {}, ""
    for _, entry in ipairs(entries) do
        if not ctx.u.validName(entry.name) then
            return nil, "invalid directory entry name"
        end

        local packed = packEntry(ctx, entry.id, entry.name)
        if #current + #packed > SIZE then
            chunks[#chunks + 1] = ctx.u.pad(current, SIZE)
            current = ""
        end

        current = current .. packed
    end
    if #current > 0 or #chunks == 0 then
        chunks[#chunks + 1] = ctx.u.pad(current, SIZE)
    end
    -- jank
    local ok, err = ctx.blocks.resize(ctx, ino, #chunks)
    if not ok then return nil, err end

    local current = ino.first
    for i, chunk in ipairs(chunks) do
        ctx.blocks.write(ctx, current, chunk)
        if i < #chunks then current = ctx.allocation.read(ctx, current) end
    end

    ino.size = #chunks * SIZE
    local now = ctx.u.now()
    ino.modified, ino.ctime = now, now

    return ctx.inode.write(ctx, ino._id, ino)
end

function directory.find(ctx, ino, name)
    local current = ino.first
    for _ = 1, ino.blocks do
        if current == ctx.NO_BLOCK or current == ctx.END or
            current >= ctx.info.dataBlocks then
            break
        end

        local raw = ctx.blocks.read(ctx, current)
        local id, err = findInBlock(ctx, raw, name)
        if id then return id end
        if err then return nil, err end

        current = ctx.allocation.read(ctx, current)
        if current == ctx.END then break end
    end
end

function directory.update(ctx, ino, mutator)
    local entries, err = directory.read(ctx, ino)
    if not entries then return nil, err end

    local changed = mutator(entries)
    if changed == false then return true end
    return directory.write(ctx, ino, entries)
end

function directory.insert(ctx, ino, id, name)
    if not ctx.u.validName(name) then return nil, "invalid directory entry name" end
    if directory.find(ctx, ino, name) then
        return nil, "entry already exists"
    end

    local packed = packEntry(ctx, id, name)

    -- Slow
    if ino.blocks > 0 then
        local tail, terr = lastBlockOf(ctx, ino)
        if tail then
            local raw = ctx.blocks.read(ctx, tail)
            local offset, ferr = freeOffsetInBlock(ctx, raw)
            if offset and offset + #packed - 1 <= SIZE then
                local newData = raw:sub(1, offset - 1) .. packed .. raw:sub(offset + #packed)
                ctx.blocks.write(ctx, tail, newData)

                local now = ctx.u.now()
                ino.size, ino.modified, ino.ctime = ino.size + #packed, now, now
                return ctx.inode.write(ctx, ino._id, ino)
            elseif ferr == "corrupt directory entry" then
                return nil, ferr
            end
        elseif terr then
            return nil, terr
        end
    end

    local block, berr = ctx.allocation.allocate(ctx)
    if not block then return nil, berr end
    ctx.allocation.write(ctx, block, ctx.END)

    if ino.blocks > 0 then
        local tail = lastBlockOf(ctx, ino)
        ctx.allocation.write(ctx, tail, block)
    else
        ino.first = block
    end
    ino.blocks = ino.blocks + 1

    local newData = ctx.u.pad(packed, SIZE)
    ctx.blocks.write(ctx, block, newData)

    local now = ctx.u.now()
    ino.size, ino.modified, ino.ctime = ino.size + #packed, now, now
    return ctx.inode.write(ctx, ino._id, ino)
end

-- Delete the contents first!
function directory.remove(ctx, ino, name)
    local current = ino.first
    for _ = 1, ino.blocks do
        if current == ctx.NO_BLOCK or current == ctx.END or
            current >= ctx.info.dataBlocks then
            break
        end

        local raw = ctx.blocks.read(ctx, current)
        local pos, length = locateInBlock(ctx, raw, name)
        if pos then
            local entryLen = 3 + length
            local shifted = raw:sub(pos + entryLen) .. string.rep("\0", entryLen)
            local newData = raw:sub(1, pos - 1) .. shifted
            ctx.blocks.write(ctx, current, newData)

            local now = ctx.u.now()
            ino.size, ino.modified, ino.ctime = ino.size - entryLen, now, now
            return ctx.inode.write(ctx, ino._id, ino)
        end

        current = ctx.allocation.read(ctx, current)
        if current == ctx.END then break end
    end

    return false
end

-- Okay it's faster
function directory.rename(ctx, ino, oldName, newName)
    if not ctx.u.validName(newName) then return nil, "invalid directory entry name" end

    local current = ino.first
    for _ = 1, ino.blocks do
        if current == ctx.NO_BLOCK or current == ctx.END or
            current >= ctx.info.dataBlocks then
            break
        end

        local raw = ctx.blocks.read(ctx, current)
        local pos, length = locateInBlock(ctx, raw, oldName)
        if pos then
            if #newName == length then
                local newData = raw:sub(1, pos + 2) .. newName .. raw:sub(pos + 3 + length)
                ctx.blocks.write(ctx, current, newData)

                local now = ctx.u.now()
                ino.modified, ino.ctime = now, now
                return ctx.inode.write(ctx, ino._id, ino)
            end

            local id = ctx.u.r16(raw, pos)
            local entryLen = 3 + length
            local shifted = raw:sub(pos + entryLen) .. string.rep("\0", entryLen)
            local removed = raw:sub(1, pos - 1) .. shifted
            ctx.blocks.write(ctx, current, removed)

            local now = ctx.u.now()
            ino.size, ino.modified, ino.ctime = ino.size - entryLen, now, now
            local ok, err = ctx.inode.write(ctx, ino._id, ino)
            if not ok then return nil, err end

            return directory.insert(ctx, ino, id, newName)
        end

        current = ctx.allocation.read(ctx, current)
        if current == ctx.END then break end
    end

    return false
end

-- . and .. exist
function directory.isEmpty(ctx, ino)
    local entries, err = directory.read(ctx, ino)
    if not entries then return nil, err end

    for _, entry in ipairs(entries) do
        if entry.name ~= "." and entry.name ~= ".." then return false end
    end

    return true
end

directory.SIZE = SIZE
return directory
