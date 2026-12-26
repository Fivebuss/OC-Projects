-- /usr/lib/udfs/init.lua
-- Unmanaged drive filesystem
-- The actual driver is for KPS!
-- Everything is setup from here, like addresses
-- /dev/udfsN exists too because I wanted that feature

local component = require("component")
local devfs = polaris.devfs
local util = dofile("/usr/lib/udfs/util.lua")

local modules = {}
for _, name in ipairs({ "disk", "superblock", "inode", "allocation",
    "blocks", "directory", "path", "files", "filesystem", "native" }) do
    modules[name] = dofile("/usr/lib/udfs/" .. name .. ".lua")
end

local udfs = { modules = modules }
local api = {}
for _, group in ipairs({ modules.files, modules.filesystem }) do
    for name, fn in pairs(group) do api[name] = fn end
end
api.create, api.delete = modules.files.create, modules.files.delete
api.readFile, api.writeFile = modules.files.read, modules.files.write
api.readFileRange = modules.files.readRange
api.touch = modules.files.touch
api.appendFile = modules.files.append

local DRIVE_METHODS = { "getSectorSize", "getCapacity", "getPlatterCount",
    "getLabel", "setLabel", "readByte", "writeByte", "readSector", "writeSector" }

-- This just quickly makes sure drive component works
-- Yes it matters because I had goofiness with OCemu but now it's pretty irrelevant
local function driveFor(address)
    local proxy = component.proxy(address)
    local drive = { address = address }
    for _, name in ipairs(DRIVE_METHODS) do
        drive[name] = function(...)
            local fn = proxy and proxy[name]
            if type(fn) == "function" then return fn(...) end
            if type(component.invoke) == "function" then
                return component.invoke(address, name, ...)
            end

            return nil, "no such method: " .. name
        end
    end
    return drive
end

-- The actual component call stuff
local function rawOpen(address)
    if type(address) ~= "string" then return nil, "drive address required" end
    local packed = table.pack(pcall(function()
        local drive = driveFor(address)
        local size, sizeErr = drive.getSectorSize()
        if type(size) ~= "number" or size <= 0 then
            return nil, "not a drive: " .. tostring(sizeErr or size)
        end
        -- I think it's hardcoded at 512?
        if size ~= 512 then
            return nil, "unsupported sector size: " .. tostring(size)
        end

        local capacity, capErr = drive.getCapacity()
        if type(capacity) ~= "number" or capacity < size then
            return nil, "invalid drive capacity: " .. tostring(capErr or capacity)
        end

        local disk = modules.disk.new(address, drive)
        local platters = drive.getPlatterCount() -- Dynamic inode 
        local ctx = {
            address = address,
            drive = drive,
            disk = disk,
            u = util,
            inodeCount = (type(platters) == "number" and platters > 1) and 1024 or 256,
            NO_BLOCK = 0xffff,
        }

        for name, mod in pairs(modules) do
            if name ~= "disk" then ctx[name] = mod end
        end
        function ctx.save() return modules.superblock.save(ctx) end

        return ctx
    end))
    if not packed[1] then return nil, tostring(packed[2]) end
    return table.unpack(packed, 2, packed.n)
end

local function bind(ctx)
    local object = { address = ctx.address, ctx = ctx }
    for name, fn in pairs(api) do
        object[name] = function(first, ...)
            if first == object or type(first) ~= "string" then
                return fn(ctx, ...)
            end
            return fn(ctx, first, ...)
        end
    end

    return object
end

-- Okay I moved formatting to it's own thing
function udfs.format(address)
    local ctx, err = rawOpen(address)
    if not ctx then return nil, err end

    local ok, why = ctx.superblock.format(ctx)
    if not ok then return nil, why end
    return bind(ctx)
end

function udfs.open(address)
    local ctx, err = rawOpen(address)
    if not ctx then return nil, err end

    local ok, why = ctx.superblock.mount(ctx)
    if not ok then return nil, why end
    return bind(ctx)
end

udfs.mount = udfs.open
function udfs.unmount() return true end

function udfs.raw(address) return rawOpen(address) end

for name, fn in pairs(api) do
    udfs[name] = function(address, ...)
        local fs, err = udfs.open(address)
        if not fs then return nil, err end
        return fn(fs.ctx, ...)
    end
end

-- This proxies something so that the actual FS library works with it!
-- Because that's how I will use it. Although I added some nice features I wanted
-- Why no r+b natively man
local function deviceProxy(address)
    local drive = driveFor(address)
    local disk = modules.disk.new(address, drive)
    local capacity = disk.capacity
    local handleProxy = {
        address = address,
        type = "udfs-device",
        udfsDrive = address,
        open = function(mode)
            mode = mode or "r"
            if not mode:match("[rwa]") then return nil, "invalid mode" end
            local position = 0
            local handle = {}
            function handle:read(n)
                n = math.floor(tonumber(n) or 512)
                if n < 0 then return nil, "invalid count" end
                n = math.min(n, capacity - position)
                if n <= 0 then return nil end

                local data = disk.read(position, n)
                position = position + #data
                return data
            end

            function handle:write(data)
                data = tostring(data or "")
                if position + #data > capacity then return nil, "out of bounds" end

                disk.write(position, data)
                position = position + #data
                return true
            end

            -- You cannot make me do indirect nodes. Take this instead it's fine
            function handle:seek(whence, offset)
                whence, offset = whence or "cur", tonumber(offset or 0) or 0
                if whence == "set" then
                    position = offset
                elseif whence == "end" then
                    position = capacity + offset
                else
                    position = position + offset
                end

                position = math.max(0, math.min(capacity, position))
                return position
            end

            function handle:close() return true end

            if devfs and devfs.prepare then
                handle.read, handle.write = devfs.prepare(handle.read),
                    devfs.prepare(handle.write)
            end
            return handle
        end,
    }
    handleProxy.device = handleProxy
    return handleProxy
end

function udfs.devices()
    local addresses = {}
    for address in component.list("drive", true) do
        addresses[#addresses + 1] = address
    end

    table.sort(addresses)
    local devices = {}
    for i, address in ipairs(addresses) do
        devices[address] = "/dev/ud" .. (i - 1)
    end

    return devices
end

-- Proxies to an actual usable mount target
function udfs.proxy(address)
    local fs, err = udfs.open(address)
    if not fs then return nil, err end
    return modules.native.new(fs, address, function()
        local live, liveErr = udfs.open(address)
        return live or fs, liveErr
    end)
end

-- Im lazy
function udfs.mountAt(address, path)
    local proxy, err = udfs.proxy(address)
    if not proxy then return nil, err end

    local filesystem = require("filesystem")
    return filesystem.mount(proxy, path)
end

-- Some work for when I will add as a pre-boot module eventually?
function udfs.fromPath(path)
    local filesystem = require("filesystem")
    local proxy, mountPath = filesystem.get(path)
    if proxy and proxy.type == "udfs" and proxy.udfs then
        local relative = mountPath and path:sub(#mountPath + 1) or "/"
        if relative == "" then relative = "/" end
        return proxy.udfs, relative, proxy
    end

    local device = devfs and devfs.getDevice(path)

    if devOk and device and (device.type == "udfs-device" or device.udfsDrive) then
        local fs = udfs.open(device.udfsDrive or device.address)
        if fs then return fs, "/", device end
    end

    local index = path:match("^/dev/ud(%d+)$")
    if index then
        for address, devicePath in pairs(udfs.devices()) do
            if devicePath == path then
                local fs = udfs.open(address)
                if fs then return fs, "/", { address = address } end
            end
        end
    end

    return nil, nil, "not a udfs filesystem"
end

-- devfs breaks 11 out of the ten times I have used it I swear
local event = require("event")
if devfs then
    local function refresh()
        for i = 0, 63 do pcall(devfs.remove, "ud" .. i) end

        local devices = udfs.devices()
        for address, path in pairs(devices) do
            pcall(devfs.create, "ud" .. path:match("%d+$"), deviceProxy(address))
        end

        udfs.devmap = devices
        return true
    end
    udfs.refresh = refresh
    refresh()

    if not polaris._udfsListener then
        local function changed(_, _, kind)
            if kind == "drive" and polaris.udfs and polaris.udfs.refresh then
                polaris.udfs.refresh()
            end
        end
        event.listen("component_added", changed)
        event.listen("component_removed", changed)
        polaris._udfsListener = changed
    end
end

function udfs.unload()
    if devfs then
        for i = 0, 63 do pcall(devfs.remove, "ud" .. i) end
    end
    if polaris._udfsListener then
        event.ignore("component_added", polaris._udfsListener)
        event.ignore("component_removed", polaris._udfsListener)
        polaris._udfsListener = nil
    end
    if polaris.udfs == udfs then
        polaris.udfs = nil
    end
end

if polaris.analytics and polaris.analytics.addEvent then
    polaris.analytics.addEvent("udfs")
end

return udfs
