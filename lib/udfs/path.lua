-- /usr/lib/udfs/path.lua
-- Quick path tricks and inode stuff

local path = {}

function path.clean(p)
    p = tostring(p or "")
    if p:sub(1, 1) ~= "/" then p = "/" .. p end
    p = p:gsub("/+", "/")
    p = p:gsub("/+$", "")
    return p == "" and "/" or p
end

function path.split(p)
    local parts = {}
    for component in path.clean(p):gmatch("[^/]+") do
        parts[#parts + 1] = component
    end
    return parts
end

function path.resolve(ctx, p, cwd)
    if type(p) ~= "string" then return nil, "path must be a string" end
    local absolute = p:sub(1, 1) == "/"
    cwd = cwd or 0

    local parts = path.split(p)
    if absolute then cwd = 0 end
    if #parts == 0 then return cwd end

    local queue = {}
    for i = 1, #parts do queue[i] = parts[i] end

    local i, hops = 1, 0
    while i <= #queue do
        local component = queue[i]
        if component == "." then
            -- this does nothing lol
            i = i + 1
        elseif component == ".." then
            local current = ctx.inode.read(ctx, cwd)
            if not current then return nil, "invalid path" end
            cwd = current.parent
            i = i + 1
        else
            if not ctx.u.validName(component) then
                return nil, "invalid path component: " .. component
            end

            local parent = ctx.inode.read(ctx, cwd)
            if not parent or parent.type ~= ctx.inode.TYPE_DIR then
                return nil, "not a directory"
            end

            local id = ctx.directory.find(ctx, parent, component)
            if not id then return nil, "no such file or directory: " .. component end

            local current = ctx.inode.read(ctx, id)
            if not current then return nil, "invalid inode" end

            -- I really want persistent links
            if current.type == ctx.inode.TYPE_LINK then
                hops = hops + 1
                if hops > 40 then return nil, "too many levels of symbolic links. What are you doing?" end

                local target = ctx.blocks.chain(ctx, current.first, current.blocks):sub(1, current.size)
                local rest = {}
                for j = i + 1, #queue do rest[#rest + 1] = queue[j] end
                queue = {}

                -- ugly loop
                local targetParts = path.split(target)
                if target:sub(1, 1) == "/" then
                    cwd = 0
                    local start = 1
                    for s = 1, #targetParts do
                        local test, ok = 0, true
                        for j = s, #targetParts do
                            local dir = ctx.inode.read(ctx, test)
                            if not dir or dir.type ~= ctx.inode.TYPE_DIR then
                                ok = false
                                break
                            end

                            local next = ctx.directory.find(ctx, dir, targetParts[j])
                            if not next then
                                ok = false; break
                            end
                            test = next
                        end
                        if ok then
                            start = s; break
                        end
                    end
                    for j = start, #targetParts do queue[#queue + 1] = targetParts[j] end
                else
                    for _, part in ipairs(targetParts) do queue[#queue + 1] = part end
                end

                for _, part in ipairs(rest) do queue[#queue + 1] = part end
                i = 1
            else
                cwd = id
                i = i + 1
                if i <= #queue and current.type ~= ctx.inode.TYPE_DIR then
                    return nil, "not a directory: " .. component
                end
            end
        end
    end
    return cwd
end

function path.resolveParent(ctx, p)
    local clean = path.clean(p)
    if clean == "/" then return nil, nil, "root has no parent" end

    local parent = clean:match("^(.*)/[^/]+$") or "/"
    local name = clean:match("[^/]+$")
    local id, err = path.resolve(ctx, parent)
    if not id then return nil, nil, err end
    return id, name
end

function path.basename(p)
    return path.clean(p):match("[^/]+$")
end

return path
