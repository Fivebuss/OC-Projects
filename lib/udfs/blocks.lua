-- /usr/lib/udfs/blocks.lua
-- Data block stuff

local blocks = {}

local SIZE = 512 -- I better get this right
local MAX_EXTENTS = 20 -- Should be fine?

function blocks.read(ctx, id)
    if id < 0 or id >= ctx.info.dataBlocks then
        return nil, "invalid data block"
    end

    return ctx.disk.readSector(ctx.info.dataStart + id)
end

function blocks.write(ctx, id, data)
    if id < 0 or id >= ctx.info.dataBlocks then
        return nil, "invalid data block"
    end

    return ctx.disk.writeSector(ctx.info.dataStart + id, ctx.u.pad(data, SIZE))
end

function blocks.readContiguous(ctx, first, count)
    if first < 0 or first + count > ctx.info.dataBlocks then
        return nil, "invalid data block range"
    end
    return ctx.disk.readSectors(ctx.info.dataStart + first, count)
end

function blocks.writeContiguous(ctx, first, data)
    if first < 0 or first >= ctx.info.dataBlocks then
        return nil, "invalid data block"
    end
    return ctx.disk.writeSectors(ctx.info.dataStart + first, data)
end

function blocks.blockAt(ctx, ino, index)
    if index < 1 or index > (ino.blocks or 0) then return nil end
    local at = index - 1
    for _, e in ipairs(ino.extents or {}) do
        if at < e.len then return e.start + at end
        at = at - e.len
    end
end

-- Did you know that files can be big? Me neither
function blocks.readAll(ctx, ino)
    local out = {}
    for _, e in ipairs(ino.extents or {}) do
        out[#out + 1] = blocks.readContiguous(ctx, e.start, e.len)
    end
    return table.concat(out)
end

-- ALOT faster
function blocks.readRange(ctx, ino, offset, count, marker)
    if count <= 0 then return "", marker end
    offset = math.floor(math.max(0, offset))
    if count ~= math.huge then count = math.floor(count) end

    local out, used, skip = {}, 0, offset
    for _, e in ipairs(ino.extents or {}) do
        local bytes = e.len * SIZE
        if skip >= bytes then
            skip = skip - bytes
        else
            local startByte = skip % SIZE
            local firstBlock = math.floor(skip / SIZE)
            local take = math.min(bytes - skip, count - used)
            local span = math.floor((startByte + take - 1) / SIZE) + 1
            local raw = blocks.readContiguous(ctx, e.start + firstBlock, span)
            if not raw then break end

            out[#out + 1] = raw:sub(startByte + 1, startByte + take)
            used = used + take
            skip = 0
            if used >= count then break end
        end
    end

    marker = marker or {}
    marker.index = math.floor(offset / SIZE)
    return table.concat(out), marker
end

function blocks.writeData(ctx, ino, offset, data)
    local dstPos = math.floor(math.max(0, offset))
    local endPos = dstPos + #data
    if endPos <= dstPos then return end

    local logical = 1
    for _, e in ipairs(ino.extents or {}) do
        for i = 0, e.len - 1 do
            local base = (logical - 1) * SIZE
            logical = logical + 1

            local from = math.max(dstPos, base)
            local to = math.min(endPos, base + SIZE)
            if from < to then
                local chunk = data:sub(1 + from - dstPos, to - dstPos)
                local id = e.start + i
                if from == base and to == base + SIZE then
                    blocks.write(ctx, id, chunk)
                else
                    local old = blocks.read(ctx, id)
                    local at = from - base
                    blocks.write(ctx, id, old:sub(1, at) .. chunk ..
                        old:sub(at + #chunk + 1))
                end
            end
        end
    end
end

-- This math kinda sucks but it's fine since I am doing static
function blocks.resize(ctx, ino, needed)
    needed = math.floor(needed)
    if needed < 0 then return nil, "invalid block count" end
    local total = ino.blocks or 0
    if needed == total then return true end

    if needed < total then
        local keep, out = needed, {}
        for _, e in ipairs(ino.extents or {}) do
            if keep <= 0 then
                ctx.allocation.freeRun(ctx, e.start, e.len)
            elseif keep >= e.len then
                out[#out + 1] = e
                keep = keep - e.len
            else
                ctx.allocation.freeRun(ctx, e.start + keep, e.len - keep)
                out[#out + 1] = { start = e.start, len = keep }
                keep = 0
            end
        end
        ino.extents = out
    else
        -- What do I need?
        local add = needed - total
        if ctx.info.freeBlocks < add or #ino.extents >= MAX_EXTENTS then
            return nil, "no free data blocks"
        end

        local saved = {}
        for i, e in ipairs(ino.extents) do
            saved[i] = { start = e.start, len = e.len }
        end

        -- I do some shenanigans for speed
        local last = ino.extents[#ino.extents]
        local origLastLen = last and last.len or 0
        local extended = 0
        if last then
            while extended < add and last.start + last.len + extended < ctx.info.dataBlocks and
                ctx.allocation.read(ctx, last.start + last.len + extended) == 0 do
                extended = extended + 1
            end

            if extended > 0 then
                ctx.allocation.mark(ctx, last.start + last.len, extended)
                ctx.info.freeBlocks = ctx.info.freeBlocks - extended
                last.len = last.len + extended
                add = add - extended
            end
        end

        -- quick alloc
        local added = {}
        while add > 0 and #ino.extents + #added < MAX_EXTENTS do
            local chunk = add
            local start
            while chunk > 0 do
                start = ctx.allocation.allocate(ctx, chunk)
                if start then break end
                chunk = chunk > 4 and math.floor(chunk / 2) or chunk - 1
            end

            if not start then break end
            added[#added + 1] = { start = start, len = chunk }
            add = add - chunk
        end

        if add > 0 then
            for _, e in ipairs(added) do
                ctx.allocation.freeRun(ctx, e.start, e.len)
            end
            
            if extended > 0 then
                ctx.allocation.freeRun(ctx, last.start + origLastLen, extended)
                last.len = origLastLen
            end
            ino.extents = saved
            ino.blocks = total
            ino.first = saved[1] and saved[1].start or ctx.NO_BLOCK
            return nil, "no free data blocks"
        end

        for _, e in ipairs(added) do ino.extents[#ino.extents + 1] = e end
    end

    ino.blocks = needed
    ino.first = ino.extents[1] and ino.extents[1].start or ctx.NO_BLOCK
    return true
end

blocks.SIZE = SIZE
blocks.MAX_EXTENTS = MAX_EXTENTS
return blocks
