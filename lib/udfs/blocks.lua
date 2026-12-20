-- /usr/lib/udfs/blocks.lua
-- Data block stuff

local blocks = {}

local SIZE = 512 -- I better get this right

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

-- Did you know that files can be big? Me neither
function blocks.chain(ctx, first, count)
    local out, current = {}, first
    for _ = 1, count do
        if current == ctx.NO_BLOCK or current == ctx.END or
            current >= ctx.info.dataBlocks then
            break
        end

        out[#out + 1] = blocks.read(ctx, current)
        local nextBlock = ctx.allocation.read(ctx, current)
        current = nextBlock
        if current == ctx.END then break end
    end

    local data = table.concat(out)
    for i = 1, #out do out[i] = nil end
    return data
end

function blocks.readRange(ctx, first, offset, count, marker)
    if count <= 0 then return "", marker end
    offset = math.floor(math.max(0, offset))
    if count ~= math.huge then count = math.floor(count) end

    local index = math.floor(offset / SIZE)
    local start = offset % SIZE
    local current
    if marker and marker.id ~= nil and marker.index == index and marker.start == start then
        current = marker.id
    else
        current = first
        for _ = 1, index do
            if current == ctx.NO_BLOCK or current == ctx.END or
                current >= ctx.info.dataBlocks then
                if marker then
                    marker.id, marker.index, marker.start = current, index, start
                end
                return "", marker
            end
            current = ctx.allocation.read(ctx, current)
        end
    end

    marker = marker or {}
    local out, used = {}, 0
    while used < count do
        if current == ctx.NO_BLOCK or current == ctx.END or
            current >= ctx.info.dataBlocks then
            break
        end

        local done = false
        if start == 0 then
            local maxRun = math.floor((count - used) / SIZE)
            if maxRun >= 2 then
                local run = 1
                while run < maxRun and current + run < ctx.info.dataBlocks and
                    ctx.allocation.read(ctx, current + run - 1) == current + run do
                    run = run + 1
                end
                
                if run >= 2 then
                    local chunk = blocks.readContiguous(ctx, current, run)
                    if chunk then
                        used = used + run * SIZE
                        out[#out + 1] = chunk
                        chunk = nil
                        index = index + run
                        current = ctx.allocation.read(ctx, current + run - 1)
                        done = true
                    end
                end
            end
        end

        if not done then
            local block = blocks.read(ctx, current)
            if not block then break end
            local take = math.min(SIZE - start, count - used)
            used = used + take
            out[#out + 1] = block:sub(start + 1, start + take)
            block = nil
            start = start + take
            if start >= SIZE then
                start = 0
                index = index + 1
                current = ctx.allocation.read(ctx, current)
            end
        end
    end

    marker.id, marker.index, marker.start = current, index, start
    local data = table.concat(out)
    for i = 1, #out do out[i] = nil end
    return data, marker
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

function blocks.writeChain(ctx, first, count, data, chain)
    local current = first or (chain and chain[1])
    if not current then return true end

    for i = 1, count do
        local id = chain and chain[i] or current
        blocks.write(ctx, id, data:sub((i - 1) * SIZE + 1, i * SIZE))
        current = chain and chain[i + 1] or nil
        if not current then break end
    end

    return true
end

-- This math kinda sucks but it's fine since I am doing static
function blocks.resize(ctx, ino, needed)
    if needed == ino.blocks then
        -- I do some shenanigans for speed
        local chain = {}
        local current = ino.first
        for _ = 1, ino.blocks do
            if current == ctx.NO_BLOCK or current == ctx.END then break end
            chain[#chain + 1] = current
            local nextBlock = ctx.allocation.read(ctx, current)
            current = nextBlock
            if current == ctx.END then break end
        end
        return chain
    end
    local chain = {}
    -- What do I need?
    if needed < ino.blocks then
        local current, previous = ino.first, nil
        for i = 1, ino.blocks do
            if current == ctx.NO_BLOCK or current == ctx.END then break end

            local nextBlock = ctx.allocation.read(ctx, current)
            chain[#chain + 1] = current
            if i <= needed then
                previous = current
            else
                ctx.allocation.free(ctx, current)
            end

            if i == needed and previous then
                ctx.allocation.write(ctx, previous, ctx.END)
            end
            current = nextBlock
            if current == ctx.END then break end
        end
        if needed == 0 then ino.first = ctx.NO_BLOCK end
    else
        -- quick alloc
        local current = ino.first
        if ino.blocks > 0 then
            for _ = 2, ino.blocks do
                local nextBlock = ctx.allocation.read(ctx, current)
                if nextBlock == ctx.END or nextBlock >= ctx.info.dataBlocks then
                    break
                end
                chain[#chain + 1] = current
                current = nextBlock
            end
        end
        if ino.blocks > 0 then
            chain[#chain + 1] = current
        end

        local chained = ino.blocks > 0
        for _ = ino.blocks + 1, needed do
            local id, err = ctx.allocation.allocate(ctx)
            if not id then return nil, err end

            ctx.allocation.write(ctx, id, ctx.END)
            chain[#chain + 1] = id
            if not chained then
                ino.first, chained = id, true
            else
                ctx.allocation.write(ctx, current, id)
            end
            current = id
        end
    end
    ino.blocks = needed
    return chain
end

blocks.SIZE = SIZE
return blocks
