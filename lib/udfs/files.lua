-- /usr/lib/udfs/files.lua
-- FILEsystem

local files = {}

local function resolveFile(ctx, p)
    local id, err = ctx.path.resolve(ctx, p)
    if not id then return nil, nil, err end

    local ino = ctx.inode.read(ctx, id)
    if ino.type ~= ctx.inode.TYPE_FILE then return nil, nil, "is a directory" end
    return id, ino
end

local function checkWritable(ino)
    if ino.flags & 1 ~= 0 then return nil, "file is read-only" end
    return true
end

-- Makes a new one, I have create on write for a top level because I am lazy
function files.create(ctx, p)
    local parentId, name, err = ctx.path.resolveParent(ctx, p)
    if not parentId then return nil, err end

    local parent = ctx.inode.read(ctx, parentId)
    if parent.type ~= ctx.inode.TYPE_DIR then return nil, "not a directory" end
    if not ctx.u.validName(name) or name == "." or name == ".." then
        return nil, "invalid file name"
    end
    if ctx.directory.find(ctx, parent, name) then return nil, "file exists" end

    local id, ierr = ctx.inode.allocate(ctx, ctx.inode.TYPE_FILE)
    if not id then return nil, ierr end

    local ino = ctx.inode.read(ctx, id)
    ino.parent = parentId
    ctx.inode.write(ctx, id, ino)

    local ok, why = ctx.directory.insert(ctx, parent, id, name)
    if not ok then
        ctx.inode.free(ctx, id)
        return nil, why
    end
    
    ctx.save()
    return id
end

function files.touch(ctx, p)
    local id, ino, err = resolveFile(ctx, p)
    if not id then return nil, err end

    ino.accessed = ctx.u.now()
    ctx.inode.write(ctx, id, ino)
    return true
end

-- Disgusting
function files.read(ctx, p)
    files.touch(ctx, p)
    return files.readRange(ctx, p, 0, math.huge)
end

-- Quick
function files.readRange(ctx, p, offset, count, marker)
    local id, ino, err = resolveFile(ctx, p)
    if not id then return nil, err end

    offset = math.floor(math.max(0, offset))
    if count ~= math.huge then count = math.floor(count) end
    if count == math.huge or offset + count > ino.size then
        count = ino.size - offset
    end
    if count <= 0 then return "", marker end

    return ctx.blocks.readRange(ctx, ino, offset, count, marker)
end

-- readonly added finally
-- May add extent support
function files.write(ctx, p, data)
    if type(data) ~= "string" then data = tostring(data) end

    local id, ino, err = resolveFile(ctx, p)
    if not id then return nil, err end

    local ok, why = checkWritable(ino)
    if not ok then return nil, why end

    local needed = math.ceil(#data / 512)
    local resized, resizeErr = ctx.blocks.resize(ctx, ino, needed)
    if not resized then return nil, resizeErr end

    ctx.blocks.writeData(ctx, ino, 0, data)

    local now = ctx.u.now()
    ino.size, ino.modified, ino.ctime = #data, now, now
    ino.accessed = now
    ctx.inode.write(ctx, id, ino)
    ctx.save()
    return true
end

-- Could be faster
function files.append(ctx, p, data)
    if type(data) ~= "string" then data = tostring(data) end

    local id, ino, err = resolveFile(ctx, p)
    if not id then return nil, err end

    local ok, why = checkWritable(ino)
    if not ok then return nil, why end

    local oldSize = ino.size
    local newSize = oldSize + #data
    local needed = math.ceil(newSize / 512)
    local resized, resizeErr = ctx.blocks.resize(ctx, ino, needed)
    if not resized then return nil, resizeErr end

    -- Real slow
    ctx.blocks.writeData(ctx, ino, oldSize, data)

    local now = ctx.u.now()
    ino.size, ino.modified, ino.ctime = newSize, now, now
    ino.accessed = now
    ctx.inode.write(ctx, id, ino)
    ctx.save()
    return true
end

-- broken inode fixed
function files.delete(ctx, p)
    local parentId, name, perr = ctx.path.resolveParent(ctx, p)
    if not parentId then return nil, perr end

    local parent = ctx.inode.read(ctx, parentId)
    local id = ctx.directory.find(ctx, parent, name)
    if not id then return nil, "no such file or directory" end

    local ino = ctx.inode.read(ctx, id)
    if not ino then return nil, "invalid inode" end
    if ino.type == ctx.inode.TYPE_DIR then return nil, "is a directory" end

    local ok, why = checkWritable(ino)
    if not ok then return nil, why end

    local removed, rerr = ctx.directory.remove(ctx, parent, name)
    if not removed then return nil, rerr end

    ino.links = math.max(0, (ino.links or 1) - 1)
    if ino.links == 0 then
        local freed, ferr = ctx.inode.free(ctx, id)
        if not freed then return nil, ferr end
    else
        ino.ctime = ctx.u.now()
        ctx.inode.write(ctx, id, ino)
    end

    local now = ctx.u.now()
    parent.modified, parent.ctime = now, now
    ctx.inode.write(ctx, parentId, parent)
    ctx.save()
    return true
end

return files
