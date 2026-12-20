-- /usr/bin/udfs.lua
-- Udfs tool for managing everything
-- What is a standard filesystem api? never heard of it

local useBundle = true
local filesystem = require("filesystem")
local BUNDLE_PATH = "/usr/lib/udfs/udfilesystem.lua"
local INIT_PATH = "/usr/lib/udfs/init.lua"

-- I can bundle them yay
local function loadDriver()
    if useBundle and filesystem.exists(BUNDLE_PATH) then
        local bundle = assert(dofile(BUNDLE_PATH), "UDFS bundle failed to load")
        local sources = {}
        for name, src in pairs(bundle) do
            sources["/usr/lib/udfs/" .. name .. ".lua"] = src
        end

        local realDofile = dofile
        local env = _ENV or _G
        local bundledDofile = function(path, ...)
            local src = sources[path]
            if not src then return realDofile(path, ...) end

            local chunk, err = load(src, "=" .. path, "bt", env)
            if not chunk then return nil, err end
            return chunk(...)
        end

        dofile = bundledDofile
        local ok, driver = pcall(bundledDofile, INIT_PATH)
        dofile = realDofile
        if not ok then error(driver, 0) end
        return driver
    end
    return assert(dofile(INIT_PATH), "UDFS driver failed to initialize!")
end

local args = { ... }

local function usage()
    -- Escaped strings suck for tab :(
    io.writeln("usage: udfs <command> [args]")
    io.writeln("  load                             load UDFS driver")
    io.writeln("  unload                           unload UDFS driver")
    io.writeln("  reload                           reload UDFS driver")
    io.writeln("  format <target>                  format a drive")
    io.writeln("  mount <target> <path>            mount filesystem")
    io.writeln("  devices                          list unmanaged disks")
    io.writeln("  info <target>                    show filesystem info")
    io.writeln("  list <target> [path]             list directory")
    io.writeln("  mkdir <target> <path>            create directory")
    io.writeln("  touch <target> <path>            create file")
    io.writeln("  write <target> <path> <text>     write file")
    io.writeln("  append <target> <path> <text>    append to file")
    io.writeln("  read <target> <path>             read file")
    io.writeln("  move <target> <from> <to>        move file/dir")
    io.writeln("  rename <target> <path> <name>    rename file/dir")
    io.writeln("  delete <target> <path>           delete file")
    io.writeln("  rmdir <target> <path>            remove directory")
    io.writeln("  stat <target> <path>             show file/folder info")
    io.writeln("  readonly <target> <path> on|off  set read-only")
    io.writeln("  probe <path>                     detect UDFS at path")
    io.writeln("<target> can be a component address, or a /dev/udN device")
end

local function fail(what, err)
    io.writelnError("udfs: " .. tostring(what) .. ": " .. tostring(err))
    os.exit(1)
    return false
end

-- It supports /dev/ud now
local function resolveAddress(udfs, arg)
    local index = arg:match("^/dev/ud(%d+)$")
    if index then
        index = tonumber(index)
        local devices = udfs.devices()
        for addr, path in pairs(devices) do
            local devIndex = path:match("^/dev/ud(%d+)$")
            if devIndex and tonumber(devIndex) == index then
                return addr
            end
        end
        return nil, "no such device: " .. arg
    end
    return arg
end

local function needPath(rest, name)
    local path = rest[1]
    if not path then
        usage()
        fail(name, "path required")
    end
    return path
end

local function mounted(udfs, address)
    local fs, err = udfs.open(address)
    if not fs then return nil, err end
    return fs
end

local command = args[1]

if not command or command == "help" or command == "-h" or command == "--help" then
    usage()
    os.exit(0)
    return false
end

-- load doesn't need driver loaded
if command == "load" then
    if not _G.polaris.udfs then
        _G.polaris.udfs = assert(loadDriver(),
            "UDFS driver failed to initialize!")
    end
    io.writeln("UDFS driver loaded")
    os.exit(0)
    return false
end

if command == "unload" then
    if not _G.polaris.udfs then
        io.writeln("udfs: driver not loaded")
        os.exit(0)
        return false
    end
    if _G.polaris.udfs.unload then
        _G.polaris.udfs.unload()
    else
        _G.polaris.udfs = nil
    end
    io.writeln("UDFS driver unloaded")
    os.exit(0)
    return false
end

if command == "reload" then
    if _G.polaris.udfs then
        if _G.polaris.udfs.unload then
            _G.polaris.udfs.unload()
        else
            _G.polaris.udfs = nil
        end
    end
    _G.polaris.udfs = assert(loadDriver(),
        "UDFS driver failed to initialize!")
    io.writeln("UDFS driver reloaded")
    os.exit(0)
    return false
end

-- All other commands need driver
if not _G.polaris.udfs then
    io.writelnError("udfs: driver not loaded. Run 'udfs load' first")
    os.exit(1)
    return false
end

local udfs = polaris.udfs

-- devices and probe don't need a target
if command == "devices" then
    for addr, path in pairs(udfs.devices()) do
        io.writeln(path .. " " .. addr)
    end

    os.exit(0)
    return false
end

if command == "probe" then
    local path = args[2]
    if not path then return fail("probe", "path required") end
    local fs, relative = udfs.fromPath(path)
    if not fs then
        io.writeln("not a udfs filesystem: " .. path)
        os.exit(1)
        return false
    end

    io.writeln("udfs " .. tostring(fs.address) .. " " .. tostring(relative or "/"))
    os.exit(0)
    return false
end

-- All other commands need a target (address or /dev/udN)
local address = args[2]
if not address then
    usage()
    fail("command", "address or /dev/udN required")
end

address = resolveAddress(udfs, address)
if not address then return fail("command", args[2] .. ": no such device") end

-- Now handle commands that need a mounted filesystem
local function doMounted(fn)
    local fs, err = mounted(udfs, address)
    if not fs then return fail("open", err) end
    return fn(fs)
end

local rest = { table.unpack(args, 3) }

local commands = {
    format = function()
        local fs, err = udfs.format(address)
        if not fs then return fail("format", err) end
        io.writeln("formatted " .. address)
    end,
    mount = function()
        local path = needPath(rest, "mount")
        local mountedOk, mountErr = udfs.mountAt(address, path)
        if not mountedOk then return fail("mount", mountErr) end
        io.writeln("mounted at " .. path)
    end,
    info = function()
        doMounted(function(fs)
            io.writeln("total " .. fs.getTotalSpace() .. " bytes")
            io.writeln("free  " .. fs.getFreeSpace() .. " bytes")
        end)
    end,
    list = function()
        doMounted(function(fs)
            local names, listErr = fs.list(rest[1] or "/")
            if not names then return fail("list", listErr) end
            for _, name in ipairs(names) do io.writeln(name) end
        end)
    end,
    ls = function()
        commands.list()
    end,
    mkdir = function()
        doMounted(function(fs)
            local path = needPath(rest, "mkdir")
            local _, err = fs.mkdir(path)
            if err then return fail("mkdir", err) end
        end)
    end,
    touch = function()
        doMounted(function(fs)
            local path = needPath(rest, "touch")
            local _, err = fs.create(path)
            if err then return fail("touch", err) end
        end)
    end,
    create = function()
        commands.touch()
    end,
    write = function()
        doMounted(function(fs)
            local path = needPath(rest, "write")
            local text = table.concat({ table.unpack(rest, 2) }, " ")
            local _, err = fs.writeFile(path, text)
            if err then return fail("write", err) end
        end)
    end,
    append = function()
        doMounted(function(fs)
            local path = needPath(rest, "append")
            local text = table.concat({ table.unpack(rest, 2) }, " ")
            local _, err = fs.appendFile(path, text)
            if err then return fail("append", err) end
        end)
    end,
    read = function()
        doMounted(function(fs)
            local path = needPath(rest, "read")
            local data, err = fs.readFile(path)
            if err then return fail("read", err) end
            io.write(data)
            if data:sub(-1) ~= "\n" then io.writeln() end
        end)
    end,
    cat = function()
        commands.read()
    end,
    move = function()
        doMounted(function(fs)
            local from, to = rest[1], rest[2]
            if not from or not to then return fail("move", "from and to required") end
            local _, err = fs.move(from, to)
            if err then return fail("move", err) end
        end)
    end,
    mv = function()
        commands.move()
    end,
    rename = function()
        doMounted(function(fs)
            if not rest[1] or not rest[2] then return fail("rename", "path and name required") end
            local _, err = fs.rename(rest[1], rest[2])
            if err then return fail("rename", err) end
        end)
    end,
    delete = function()
        doMounted(function(fs)
            local path = needPath(rest, "delete")
            local _, err = fs.delete(path)
            if err then return fail("delete", err) end
        end)
    end,
    rm = function()
        commands.delete()
    end,
    rmdir = function()
        doMounted(function(fs)
            local path = needPath(rest, "rmdir")
            local _, err = fs.rmdir(path)
            if err then return fail("rmdir", err) end
        end)
    end,
    stat = function()
        doMounted(function(fs)
            local path = needPath(rest, "stat")
            local info, err = fs.stat(path)
            if err then return fail("stat", err) end
            io.writeln(require("serialization").serialize(info))
        end)
    end,
    -- Unused?
    readonly = function()
        doMounted(function(fs)
            if not rest[1] or not rest[2] then return fail("readonly", "path and on|off required") end
            local on = rest[2] == "on" or rest[2] == "true" or rest[2] == "1"
            local _, err = fs.setReadOnly(rest[1], on)
            if err then return fail("readonly", err) end
        end)
    end,
}

if commands[command] then
    commands[command]()
    os.exit(0)
    return false
end

usage()
return fail("command", "unknown command: " .. tostring(command))
