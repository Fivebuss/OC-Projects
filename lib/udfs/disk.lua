-- /usr/lib/udfs/disk.lua
-- Literally just manages the drive component
-- This used to be the entire thing lol

--[[
MIT License

Copyright (c) [2025] [Fivebuss]

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]] --

local disk = {}

-- component proxy in but we try not to cause io errors
function disk.new(address, proxy)
    local self = {
        address = address,
        proxy = proxy,
        sectorSize = proxy.getSectorSize(),
        capacity = proxy.getCapacity(),
    }
    self.totalSectors = math.floor(self.capacity / self.sectorSize)

    -- WHY IS PHYSICAL SECTOR START ONE IN OC BUT NOT OCemu
    local ok, raw, why = pcall(proxy.readSector, 0)
    self.sectorOffset = (not ok or (raw == nil and type(why) == "string")) and 1 or 0

    function self.readSector(sector)
        if sector < 0 or sector >= self.totalSectors then
            error("sector out of range: " .. tostring(sector), 2)
        end

        return proxy.readSector(sector + self.sectorOffset)
    end

    -- turns out sector writing is damn fast
    function self.writeSector(sector, data)
        if sector < 0 or sector >= self.totalSectors then
            error("sector out of range: " .. tostring(sector), 2)
        end

        if #data ~= self.sectorSize then
            error("bad sector length: " .. #data, 2)
        end

        return proxy.writeSector(sector + self.sectorOffset, data)
    end

    function self.readByte(offset)
        if offset < 0 or offset >= self.capacity then return nil end
        return proxy.readByte(offset)
    end

    function self.writeByte(offset, value)
        if offset < 0 or offset >= self.capacity then
            return nil, "out of bounds"
        end

        return proxy.writeByte(offset, value)
    end

    -- Reading is slow tho
    function self.read(offset, length)
        local out, first, last = {}, math.floor(offset / self.sectorSize),
            math.floor((offset + length - 1) / self.sectorSize)

        local startByte = offset % self.sectorSize
        for sector = first, last do
            local raw = self.readSector(sector)
            local from = sector == first and startByte or 0
            local to = sector == last and ((offset + length - 1) % self.sectorSize + 1)
                or self.sectorSize
            out[#out + 1] = raw:sub(from + 1, to)
        end

        return table.concat(out)
    end

    -- I hate prefix
    function self.write(offset, data)
        if #data == 0 then return true end
        local first, last = math.floor(offset / self.sectorSize),
            math.floor((offset + #data - 1) / self.sectorSize)

        local startByte = offset % self.sectorSize
        for sector = first, last do
            local from = math.max(1, sector * self.sectorSize - offset + 1)
            local to = math.min(#data, (sector + 1) * self.sectorSize - offset)
            local raw
            if sector == first and sector == last then
                local original = self.readSector(sector)
                raw = original:sub(1, startByte) .. data:sub(from, to) ..
                    original:sub((offset + #data) % self.sectorSize + 1)
            elseif sector == first then
                raw = self.readSector(sector):sub(1, startByte) .. data:sub(from, to)
            elseif sector == last then
                local original = self.readSector(sector)
                local chunk = data:sub(from, to)
                raw = chunk .. original:sub(#chunk + 1)
            else
                raw = data:sub(from, to)
            end

            if #raw ~= self.sectorSize then raw = self.pad(raw, self.sectorSize) end
            self.writeSector(sector, raw)
            raw = nil
        end

        return true
    end

    function self.pad(data, size)
        return data .. string.rep("\0", math.max(0, size - #data))
    end

    function self.readSectors(startSector, count)
        local out = {}
        for i = 0, count - 1 do
            out[#out + 1] = self.readSector(startSector + i)
        end
        return table.concat(out)
    end

    -- May be slow
    function self.writeSectors(startSector, data)
        local sectorSize = self.sectorSize
        local count = math.ceil(#data / sectorSize)
        for i = 0, count - 1 do
            local chunk = data:sub(i * sectorSize + 1, (i + 1) * sectorSize)
            if #chunk < sectorSize then chunk = self.pad(chunk, sectorSize) end

            self.writeSector(startSector + i, chunk)
        end
        return true
    end

    return self
end

return disk
