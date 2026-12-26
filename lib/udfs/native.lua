-- /usr/lib/udfs/native.lua
-- Some more proxy stuff
-- Mostly the handles

local native = {}

local function norm(path)
    path = tostring(path or "")
    if path:sub(1, 1) ~= "/" then path = "/" .. path end
    local cleaned = path:gsub("/+", "/"):gsub("/+$", "")
    return cleaned == "" and "/" or cleaned
end

local function join(path, name)
    path = norm(path)
    return path == "/" and "/" .. name or path .. "/" .. name
end

-- I finally get r,w,a and + modes
local function parseMode(mode)
    mode = mode or "r"
    mode = mode:gsub("b", "") -- byte mode cheat

    local base = mode:sub(1, 1)
    local plus = mode:find("+", 1, true)
    local readable, writable, creating, truncating, appending
    if base == "r" then
        readable, writable = true, plus ~= nil
        creating, truncating, appending = false, false, false
    elseif base == "w" then
        readable, writable = plus ~= nil, true
        creating, truncating, appending = true, true, false
    elseif base == "a" then
        readable, writable = plus ~= nil, true
        creating, truncating, appending = true, false, true
    else
        return nil, "invalid mode"
    end

    return {
        readable = readable,
        writable = writable,
        creating = creating,
        truncating = truncating,
        appending = appending,
    }
end

-- Handle
local function open(fs, path, mode)
    local m, err = parseMode(mode)
    if not m then return nil, err end

    local st, serr = fs.stat(path)
    if not st then
        if not m.creating then return nil, serr end
        local parentId = fs.ctx.path.resolveParent(fs.ctx, path)
        if not parentId then return nil, "file does not exist" end

        local parent = fs.ctx.inode.read(fs.ctx, parentId)
        if not parent or parent.type ~= fs.ctx.inode.TYPE_DIR then
            return nil, "file does not exist"
        end

        local created, cerr = fs.create(path)
        if not created then return nil, cerr end
        st = { type = "file", size = 0 }
    end

    -- I need to check again I think
    if st.type == "directory" then return nil, "is a directory" end
    if m.writable and st.readOnly then return nil, "file is read-only" end
    fs.touch(path)

    -- Do you really need the whole string
    local content = nil
    local length = 0
    local tail = nil

    local function ensureContent()
        if content then return content end
        if (m.readable or m.appending) and not m.truncating then
            local data, derr = fs.readFile(path)
            if data == nil then return nil, derr end
            content = data
        else
            content = ""
        end
        length = #content
        return content
    end

    -- Copy some of my tail code
    local function flattenTail()
        if tail then
            local c = ensureContent()
            if not c then return nil end
            content = c .. table.concat(tail)
            length = #content
            tail = nil
        end
        return content
    end

    local position = 0
    local readMarker = nil
    local appendMode = m.appending
    local closed, dirty = false, m.writable
    local handle = {}

    local function commit()
        if dirty then
            readMarker = nil
            if not content and not tail then
                if m.truncating then
                    local ok, cerr = fs.writeFile(path, "")
                    if ok == nil then return nil, cerr end
                end
                dirty = false
                return true
            end
            
            if not ensureContent() then return nil, "read failed" end
            flattenTail()
            local data
            data = content or ""

            local ok, cerr = fs.writeFile(path, data)
            data = nil
            if ok == nil then return nil, cerr end
            dirty = false
        end
        return true
    end

    function handle:read(n)
        if closed then return nil, "file is closed" end
        if not m.readable then return nil, "not open for reading" end
        n = tonumber(n) or 512
        if n < 0 or n ~= n then return nil, "invalid count" end
        n = math.floor(n)
        position = math.floor(position)

        if content or tail then
            local c = flattenTail() or ensureContent()
            if not c then return nil end
            if n == math.huge or n > #c then n = #c - position end
            n = math.floor(n)
            if position >= #c then return nil end

            local data = c:sub(position + 1, position + n)
            c = nil
            position = position + #data
            return data
        end

        if n == 0 then
            local st = fs.stat(path)
            if not st or position >= st.size then return nil end
            return ""
        end

        local data, nextMarker = fs.readFileRange(path, position, n, readMarker)
        if data == nil then return nil, nextMarker end
        readMarker = nextMarker
        if #data == 0 then return nil end
        position = position + #data
        return data
    end

    function handle:write(data)
        if closed then return nil, "file is closed" end
        if not m.writable then return nil, "not open for writing" end

        data = tostring(data or "")
        if #data == 0 then return true end
        readMarker = nil
        position = math.floor(position)
        if appendMode then
            if not content and not tail then
                local st = fs.stat(path)
                length = st and st.size or 0
            end
            position = length
        end

        -- faster?
        if position == length and (not content or position == #content) then
            if content and not tail then
                content = content .. data
                length = #content
            else
                tail = tail or {}
                tail[#tail + 1] = data
                length = length + #data
            end
        else
            local c = flattenTail() or ensureContent()
            if not c then return nil, "read failed" end
            if position > #c then
                c = c .. string.rep("\0", position - #c)
            end

            local prefix
            local suffix
            prefix = c:sub(1, position)
            suffix = c:sub(position + #data + 1)
            content = prefix .. data .. suffix
            prefix, suffix, c = nil, nil, nil
            length = #content
        end
        position = position + #data

        dirty = true
        return true
    end

    function handle:seek(whence, offset)
        if closed then return nil, "file is closed" end
        whence, offset = whence or "cur", tonumber(offset or 0) or 0
        local base
        if whence == "set" then
            base = 0
        elseif whence == "end" then
            if content or tail then
                base = length
            else
                local st = fs.stat(path)
                base = st and st.size or 0
            end
        elseif whence == "cur" then
            base = position
        else
            return nil, "invalid whence"
        end

        position = math.floor(math.max(0, base + offset))
        readMarker = nil
        return position
    end

    function handle:flush()
        if closed then return nil, "file is closed" end
        return commit()
    end

    function handle:close()
        if closed then return true end
        local ok, err = commit()
        closed = true
        content, tail, readMarker = nil, nil, nil
        return ok, err
    end

    return handle
end

-- Just makes a new one so I can have multiple
function native.new(fs, address, reopen)
    local function live()
        return reopen and reopen() or fs
    end

    -- Fixes inode corruption
    local function withFS(fn)
        return fn(live())
    end

    local proxy = {
        type = "udfs",
        address = "udfs:" .. address,
        driveAddress = address,
        udfs = fs,
        isReadOnly = function() return false end,
    }

    function proxy.exists(path)
        return withFS(function(f) return f.exists(norm(path)) end)
    end

    function proxy.isDirectory(path)
        return withFS(function(f)
            local result, err = f.isDirectory(norm(path))
            if result == nil then return nil, err end
            return result
        end)
    end

    function proxy.list(path)
        return withFS(function(f)
            local entries, err = f.entries(norm(path))
            if not entries then return nil, err end

            local names = {}
            for _, entry in ipairs(entries) do
                local ino = f.ctx.inode.read(f.ctx, entry.inode)
                local isDir = ino and ino.type == f.ctx.inode.TYPE_DIR
                names[#names + 1] = entry.name .. (isDir and "/" or "")
            end

            table.sort(names)
            return names
        end)
    end

    function proxy.size(path)
        return withFS(function(f)
            local st = f.stat(norm(path))
            return st and st.size or 0
        end)
    end

    function proxy.lastModified(path)
        return withFS(function(f)
            local st = f.stat(norm(path))
            return st and st.modified * 1000 or 0
        end)
    end

    function proxy.makeDirectory(path)
        return withFS(function(f)
            local ok, err = f.mkdir(norm(path))
            if ok then return true end
            return nil, err
        end)
    end

    -- I know should probably not recursively delete but normal does this
    function proxy.remove(path)
        return withFS(function(f)
            local path = norm(path)
            local st, serr = f.lstat(path)
            if st and st.type == "symlink" then
                local ok, why = f.delete(path)
                if ok then return true end
                return nil, why
            end

            local isDir, err = f.isDirectory(path)
            if isDir == nil then return nil, err end
            if isDir then
                local entries, eerr = f.entries(path)
                if entries then
                    for _, entry in ipairs(entries) do
                        local childPath = join(path, entry.name)
                        local ok, why = proxy.remove(childPath)
                        if not ok then return nil, why end
                    end
                end

                local ok, why = f.rmdir(path)
                if ok then return true end
                return nil, why
            else
                local ok, why = f.delete(path)
                if ok then return true end
                return nil, why
            end
        end)
    end

    -- Yay I added it already on the end
    function proxy.rename(oldPath, newPath)
        return withFS(function(f)
            local old, new = norm(oldPath), norm(newPath)
            local oldParent = f.ctx.path.resolveParent(f.ctx, old)
            local newParent, newName = f.ctx.path.resolveParent(f.ctx, new)
            if not oldParent or not newParent then
                return nil, "invalid rename path"
            end

            if oldParent == newParent then
                local ok, err = f.rename(old, newName)
                if ok then return true end
                return nil, err
            end

            local ok, err = f.move(old, new)
            if ok then return true end
            return nil, err
        end)
    end

    function proxy.link(oldPath, newPath)
        return withFS(function(f)
            local ok, err = f.link(norm(oldPath), norm(newPath))
            if ok then return true end
            return nil, err
        end)
    end

    function proxy.symlink(target, linkpath)
        return withFS(function(f)
            local ok, err = f.symlink(tostring(target), norm(linkpath))
            if ok then return true end
            return nil, err
        end)
    end

    function proxy.lstat(path)
        return withFS(function(f) return f.lstat(norm(path)) end)
    end

    function proxy.isLink(path)
        return withFS(function(f)
            local parentPath = f.ctx.path.clean(path):match("^(.*)/[^/]+$") or "/"
            local name = f.ctx.path.clean(path):match("[^/]+$")
            if not name then return false end

            local parentId, err = f.ctx.path.resolve(f.ctx, parentPath)
            if not parentId then return nil, err end

            local parent = f.ctx.inode.read(f.ctx, parentId)
            if not parent or parent.type ~= f.ctx.inode.TYPE_DIR then
                return false
            end

            local id = f.ctx.directory.find(f.ctx, parent, name)
            if not id then return false end

            local ino = f.ctx.inode.read(f.ctx, id)
            if ino and ino.type == f.ctx.inode.TYPE_LINK then
                local target = f.ctx.blocks.readAll(f.ctx, ino):sub(1, ino.size)
                return true, target
            end

            return false
        end)
    end

    function proxy.realPath(path)
        return withFS(function(f)
            local id, err = f.ctx.path.resolve(f.ctx, norm(path))
            if not id then return nil, err end

            local parts = {}
            local current = id
            while current and current ~= 0 do
                local ino = f.ctx.inode.read(f.ctx, current)
                if not ino then return nil, "invalid inode" end

                local parent = f.ctx.inode.read(f.ctx, ino.parent)
                if not parent then return nil, "invalid parent" end

                local entries, eerr = f.ctx.directory.read(f.ctx, parent)
                if not entries then return nil, eerr end

                local name
                for _, entry in ipairs(entries) do
                    if entry.id == current and entry.name ~= "." and entry.name ~= ".." then
                        name = entry.name
                        break
                    end
                end

                if not name then return nil, "cannot resolve path" end
                table.insert(parts, 1, name)
                current = ino.parent
            end
            return "/" .. table.concat(parts, "/")
        end)
    end

    function proxy.open(path, mode)
        return withFS(function(f) return open(f, norm(path), mode) end)
    end

    -- Of course fs proxy comes back to annoy me
    function proxy.read(handle, n) return handle:read(n) end

    function proxy.write(handle, data) return handle:write(data) end

    function proxy.close(handle) return handle:close() end

    function proxy.seek(handle, whence, offset)
        return handle:seek(whence, offset)
    end

    function proxy.flush(handle)
        if handle.flush then return handle:flush() end
        return true
    end

    function proxy.tell(handle) return handle:seek("cur", 0) end

    function proxy.spaceTotal()
        return withFS(function(f) return f.getTotalSpace() end)
    end

    function proxy.spaceUsed()
        return withFS(function(f) return f.getTotalSpace() - f.getFreeSpace() end)
    end

    function proxy.getLabel()
        return withFS(function(f) return f.getLabel() or "UDFS" end)
    end

    function proxy.setLabel(value)
        return withFS(function(f) return f.setLabel(value) end)
    end

    return proxy
end

return native
