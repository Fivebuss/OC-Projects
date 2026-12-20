-- /usr/lib/udfs/filesystem.lua
-- The main guy, deals with managing folders and stuff

local filesystem = {}

local DIR = 1

local function writable(ino)
    if ino.flags & 1 ~= 0 then return nil, "node is read-only" end
    return true
end

-- It should be a fine
function filesystem.mkdir(ctx, p)
    local parentId, name, err = ctx.path.resolveParent(ctx, p)
    if not parentId then return nil, err end

    local parent = ctx.inode.read(ctx, parentId)
    if parent.type ~= DIR then return nil, "not a directory" end
    if not ctx.u.validName(name) or name == "." or name == ".." then
        return nil, "invalid directory name"
    end
    if ctx.directory.find(ctx, parent, name) then return nil, "file exists" end

    local id, ierr = ctx.inode.allocate(ctx, DIR)
    if not id then return nil, ierr end

    local block, berr = ctx.allocation.allocate(ctx)
    if not block then
        ctx.inode.free(ctx, id)
        return nil, berr
    end

    ctx.allocation.write(ctx, block, ctx.END)

    local ino = ctx.inode.read(ctx, id)
    ino.parent, ino.first, ino.blocks = parentId, block, 1
    ctx.inode.write(ctx, id, ino)

    local created, cerr = ctx.directory.write(ctx, ino, {
        { id = id, name = "." }, { id = parentId, name = ".." },
    })
    if not created then return nil, cerr end

    local inserted, ierr2 = ctx.directory.insert(ctx, parent, id, name)
    if not inserted then return nil, ierr2 end
    ctx.save()
    return id
end

-- Hardlink time
function filesystem.link(ctx, target, linkpath)
    local id, err = ctx.path.resolve(ctx, target)
    if not id then return nil, err end
    if id == 0 then return nil, "cannot link root directory" end

    local ino = ctx.inode.read(ctx, id)
    if not ino then return nil, "invalid inode" end
    if ino.type == ctx.inode.TYPE_DIR then return nil, "cannot link a directory" end

    local ok, why = writable(ino)
    if not ok then return nil, why end

    local parentId, name, perr = ctx.path.resolveParent(ctx, linkpath)
    if not parentId then return nil, perr end
    if not ctx.u.validName(name) or name == "." or name == ".." then
        return nil, "invalid name"
    end

    local parent = ctx.inode.read(ctx, parentId)
    if parent.type ~= DIR then return nil, "not a directory" end
    if ctx.directory.find(ctx, parent, name) then return nil, "file exists" end

    local inserted, ierr = ctx.directory.insert(ctx, parent, id, name)
    if not inserted then return nil, ierr end

    ino.links = (ino.links or 1) + 1
    ino.ctime = ctx.u.now()
    ctx.inode.write(ctx, id, ino)

    local now = ctx.u.now()
    parent.modified, parent.ctime = now, now
    ctx.inode.write(ctx, parentId, parent)
    ctx.save()
    return true
end

-- generic symlink but at filesystem not vfs side
function filesystem.symlink(ctx, target, pathname)
    target = tostring(target or "")
    local parentId, name, err = ctx.path.resolveParent(ctx, pathname)
    if not parentId then return nil, err end

    local parent = ctx.inode.read(ctx, parentId)
    if parent.type ~= DIR then return nil, "not a directory" end
    if not ctx.u.validName(name) or name == "." or name == ".." then
        return nil, "invalid name"
    end
    if ctx.directory.find(ctx, parent, name) then return nil, "file exists" end

    local id, ierr = ctx.inode.allocate(ctx, ctx.inode.TYPE_LINK)
    if not id then return nil, ierr end

    local ino = ctx.inode.read(ctx, id)
    ino.parent = parentId

    local needed = math.ceil(#target / 512)
    if needed > 0 then
        local chain, cerr = ctx.blocks.resize(ctx, ino, needed)
        if not chain then
            ctx.inode.free(ctx, id)
            return nil, cerr
        end

        ctx.blocks.writeChain(ctx, ino.first, needed, target, chain)
        ino.size = #target
    end
    ctx.inode.write(ctx, id, ino)

    local inserted, ierr2 = ctx.directory.insert(ctx, parent, id, name)
    if not inserted then
        ctx.inode.free(ctx, id)
        return nil, ierr2
    end

    local now = ctx.u.now()
    parent.modified, parent.ctime = now, now
    ctx.inode.write(ctx, parentId, parent)
    ctx.save()
    return true
end

-- Do note this can cause weirdness if removing open then save!
function filesystem.rmdir(ctx, p)
    local id, err = ctx.path.resolve(ctx, p)
    if not id then return nil, err end
    if id == 0 then return nil, "cannot remove root directory" end

    local ino = ctx.inode.read(ctx, id)
    if ino.type ~= DIR then return nil, "not a directory" end

    local ok, why = writable(ino)
    if not ok then return nil, why end

    local empty, eerr = ctx.directory.isEmpty(ctx, ino)
    if empty == nil then return nil, eerr end
    if not empty then return nil, "directory not empty" end

    local parentId, name, perr = ctx.path.resolveParent(ctx, p)
    if not parentId then return nil, perr end

    local parent = ctx.inode.read(ctx, parentId)
    local removed, rerr = ctx.directory.remove(ctx, parent, name)
    if not removed then return nil, rerr end

    local freed, ferr = ctx.inode.free(ctx, id)
    if not freed then return nil, ferr end

    local now = ctx.u.now()
    parent.modified, parent.ctime = now, now
    ctx.inode.write(ctx, parentId, parent)
    ctx.save()
    return true
end

-- Everything
function filesystem.entries(ctx, p)
    local id, err = ctx.path.resolve(ctx, p)
    if not id then return nil, err end

    local ino = ctx.inode.read(ctx, id)
    if ino.type ~= DIR then return nil, "not a directory" end

    local entries, eerr = ctx.directory.read(ctx, ino)
    if not entries then return nil, eerr end

    local n = 0
    for i = 1, #entries do
        local entry = entries[i]
        if entry.name ~= "." and entry.name ~= ".." then
            n = n + 1
            entries[n] = entry
        end
    end
    for i = n + 1, #entries do entries[i] = nil end

    table.sort(entries, function(a, b) return a.name < b.name end)
    return entries
end

-- list
function filesystem.list(ctx, p)
    local entries, err = filesystem.entries(ctx, p)
    if not entries then return nil, err end

    local names = {}
    for i, entry in ipairs(entries) do names[i] = entry.name end
    return names
end

function filesystem.exists(ctx, p)
    local id = ctx.path.resolve(ctx, p)
    return id ~= nil
end

function filesystem.isDirectory(ctx, p)
    local id, err = ctx.path.resolve(ctx, p)
    if not id then return nil, err end
    local ino = ctx.inode.read(ctx, id)
    return ino.type == DIR
end

-- Finally I can have more info than managed
function filesystem.stat(ctx, p)
    local id, err = ctx.path.resolve(ctx, p)
    if not id then return nil, err end

    local ino = ctx.inode.read(ctx, id)
    local deleted = nil
    if ino.deleted ~= ctx.u.NO_DELETE then deleted = ino.deleted end

    -- Most of this isnt useful to stat util
    return {
        inode = id,
        type = ino.type == DIR and "directory" or "file",
        size = ino.size,
        blocks = ino.blocks,
        firstBlock = ino.first,
        parent = ino.parent,
        flags = ino.flags,
        readOnly = ino.flags & 1 ~= 0,
        uuid = ctx.u.hex(ino.uuid),
        created = ino.created,
        accessed = ino.accessed,
        modified = ino.modified,
        metadataModified = ino.ctime,
        deleted = deleted,
        isDeleted = deleted ~= nil,
        links = ino.links,
    }
end

function filesystem.lstat(ctx, p)
    local parentId, name
    if ctx.path.clean(p) == "/" then
        parentId = 0
    else
        local perr
        parentId, name, perr = ctx.path.resolveParent(ctx, p)
        if not parentId then return nil, perr end
    end

    local parent = ctx.inode.read(ctx, parentId)
    if not parent then return nil, "invalid parent" end
    local id
    if name then
        id = ctx.directory.find(ctx, parent, name)
        if not id then return nil, "no such file or directory" end
    else
        id = parentId
    end

    local ino = ctx.inode.read(ctx, id)
    if not ino then return nil, "invalid inode" end

    local deleted = nil
    if ino.deleted ~= ctx.u.NO_DELETE then deleted = ino.deleted end

    local kind = "file"
    if ino.type == ctx.inode.TYPE_DIR then
        kind = "directory"
    elseif ino.type == ctx.inode.TYPE_LINK then
        kind = "symlink"
    end

    local result = {
        inode = id,
        type = kind,
        size = ino.size,
        blocks = ino.blocks,
        firstBlock = ino.first,
        parent = ino.parent,
        flags = ino.flags,
        readOnly = ino.flags & 1 ~= 0,
        uuid = ctx.u.hex(ino.uuid),
        created = ino.created,
        accessed = ino.accessed,
        modified = ino.modified,
        metadataModified = ino.ctime,
        deleted = deleted,
        isDeleted = deleted ~= nil,
        links = ino.links,
    }
    if ino.type == ctx.inode.TYPE_LINK then
        result.target = ctx.blocks.chain(ctx, ino.first, ino.blocks):sub(1, ino.size)
    end
    return result
end

-- Quick thing I wanted
function filesystem.rename(ctx, p, newName)
    local id, err = ctx.path.resolve(ctx, p)
    if not id then return nil, err end
    if id == 0 then return nil, "cannot rename root directory" end

    local ino = ctx.inode.read(ctx, id)
    local ok, why = writable(ino)
    if not ok then return nil, why end

    local parentId, name, perr = ctx.path.resolveParent(ctx, p)

    if not parentId then return nil, perr end
    if not ctx.u.validName(newName) or newName == "." or newName == ".." then
        return nil, "invalid name"
    end

    if name == newName then return true end
    local parent = ctx.inode.read(ctx, parentId)
    if ctx.directory.find(ctx, parent, newName) then return nil, "file exists" end

    local renamed, rerr = ctx.directory.rename(ctx, parent, name, newName)
    if not renamed then return nil, rerr end

    local now = ctx.u.now()
    ino.ctime = now
    parent.modified, parent.ctime = now, now
    ctx.inode.write(ctx, id, ino)
    ctx.inode.write(ctx, parentId, parent)
    ctx.save()
    return true
end

function filesystem.move(ctx, oldPath, newPath)
    local id, err = ctx.path.resolve(ctx, oldPath)
    if not id then return nil, err end
    if id == 0 then return nil, "cannot move root directory" end

    local ino = ctx.inode.read(ctx, id)
    local ok, why = writable(ino)
    if not ok then return nil, why end

    local srcParentId, srcName, serr = ctx.path.resolveParent(ctx, oldPath)
    if not srcParentId then return nil, serr end

    local dstParentId, dstName, derr = ctx.path.resolveParent(ctx, newPath)
    if not dstParentId then return nil, derr end
    if srcParentId == dstParentId and srcName == dstName then return true end
    if not ctx.u.validName(dstName) or dstName == "." or dstName == ".." then
        return nil, "invalid name"
    end

    local dstParent = ctx.inode.read(ctx, dstParentId)
    if dstParent.type ~= DIR then return nil, "not a directory" end
    if ctx.directory.find(ctx, dstParent, dstName) then return nil, "file exists" end
    if ino.type == DIR then
        local current = dstParentId
        while true do
            if current == id then return nil, "cannot move a directory into itself" end

            local node = ctx.inode.read(ctx, current)
            if not node or current == 0 or node.parent == current then break end
            current = node.parent
        end
    end

    local srcParent = ctx.inode.read(ctx, srcParentId)
    local removed, rerr = ctx.directory.remove(ctx, srcParent, srcName)
    if not removed then return nil, rerr end

    local inserted, ierr = ctx.directory.insert(ctx, dstParent, id, dstName)
    if not inserted then return nil, ierr end

    local now = ctx.u.now()
    ino.parent, ino.ctime = dstParentId, now
    ctx.inode.write(ctx, id, ino)
    if ino.type == DIR then
        ctx.directory.update(ctx, ino, function(entries)
            for _, entry in ipairs(entries) do
                if entry.name == ".." then entry.id = dstParentId end
            end
        end)
    end

    srcParent.modified, srcParent.ctime = now, now
    ctx.inode.write(ctx, srcParentId, srcParent)
    ctx.save()
    return true
end

-- I just need this for now since idc about permissions
function filesystem.setReadOnly(ctx, p, value)
    local id, err = ctx.path.resolve(ctx, p)
    if not id then return nil, err end

    local ino = ctx.inode.read(ctx, id)
    if value then
        ino.flags = ino.flags | 1
    else
        ino.flags = ino.flags & ~1
    end

    ino.ctime = ctx.u.now()
    ctx.inode.write(ctx, id, ino)
    ctx.save()
    return true
end

function filesystem.getFreeSpace(ctx) return ctx.info.freeBlocks * 512 end

function filesystem.getTotalSpace(ctx) return ctx.info.dataBlocks * 512 end

function filesystem.getLabel(ctx)
    local ok, label = pcall(ctx.drive.getLabel)
    if ok and type(label) == "string" and label ~= "" then return label end
    return "UDFS"
end

function filesystem.setLabel(ctx, value)
    local ok, result = pcall(ctx.drive.setLabel, tostring(value))
    if not ok then return nil, tostring(result) end
    return result
end

return filesystem
