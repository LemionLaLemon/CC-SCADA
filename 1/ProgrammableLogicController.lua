require("./libterm")
local libcsv = require("./libcsv")
local libbit = require("./libbit")
local libiec = require("./libiec")
local int64 = require("./libint64")
local libmodbus = require("./libmodbus")

local WIDTH = { B = 1, W = 2, D = 4, L = 8 }
local SIZE = { [0] = "X", [1] = "B", [2] = "W", [4] = "D", [8] = "L" }
local AREA_SIZE = 256
local LOOP_SECS = 0.25
local RETAIN_SECS = 1 -- at most one save this often
local UNIT_ID = os.getComputerID() -- Modbus unit, 1 to 247

local function parseAddr(addr)
    local area, byte, bit = addr:match("^%%([IQM])X(%d+)%.([0-7])$")
    if area then
        return { area = area, size = "X", byte = tonumber(byte), bit = tonumber(bit), width = 1 }
    end

    local size, index
    area, size, index = addr:match("^%%([IQM])([BWDL])(%d+)$")
    if area then
        return { area = area, size = size, byte = tonumber(index) * WIDTH[size], width = WIDTH[size] }
    end

    return nil
end

-- IO Configuration
local memory = {
    I = libbit.newArea(AREA_SIZE),
    Q = libbit.newArea(AREA_SIZE),
    M = libbit.newArea(AREA_SIZE),
}

local points = libcsv.loadIO("io.csv")

local function ioError(p, message)
    error("io.csv:" .. p.line .. ": " .. message, 0)
end

local LIMITS = {
    SINT = { -128, 127 }, USINT = { 0, 255 }, BYTE = { 0, 255 },
    INT = { -32768, 32767 }, UINT = { 0, 65535 }, WORD = { 0, 65535 },
    DINT = { -2147483648, 2147483647 }, UDINT = { 0, 4294967295 }, DWORD = { 0, 4294967295 },
    TIME = { -2147483648, 2147483647 }, -- milliseconds
}

local int64Signed = { LINT = true, LTIME = true, ULINT = false, LWORD = false }

local function parseDefault(p)
    local text = (p.default or "0"):upper()

    if p.datatype == "BOOL" then
        if text == "1" or text == "TRUE" then return true end
        if text == "0" or text == "FALSE" then return false end
        return nil
    end

    -- 64 bit values are byte strings, tonumber would round them
    if p.datatype == "CHAR" or p.datatype == "WCHAR" then return nil end
    if int64Signed[p.datatype] ~= nil then
        local value = int64.parse(text, int64Signed[p.datatype])
        local back = int64Signed[p.datatype] and int64.text(value) or int64.utext(value)
        if back ~= text then return nil end
        return value
    end

    local value = tonumber(text)
    if not value or p.datatype == "REAL" or p.datatype == "LREAL" then return value end

    local limits = LIMITS[p.datatype]
    if value % 1 == 0 and value >= limits[1] and value <= limits[2] then
        return value
    end
    return nil
end

-- Point <-> memory
local function getPoint(p)
    return libbit.get(memory[p.loc.area], p.datatype, p.loc.byte, p.loc.bit)
end

local function setPoint(p, value)
    libbit.set(memory[p.loc.area], p.datatype, p.loc.byte, p.loc.bit, value)
end

-- Warns once each time a peripheral goes missing, not on every scan
local missing = {}
local function isPresent(p)
    local present = peripheral.isPresent(p.id)
    if not present and not missing[p.id] then
        warn("io.csv:" .. p.line .. ": " .. p.id .. " not found")
    end
    missing[p.id] = not present
    return present
end

-- Memory -> peripheral
local function writePoint(p)
    if not isPresent(p) then return end

    -- Peripherals want a normal number
    local output = getPoint(p)
    if int64Signed[p.datatype] ~= nil then
        output = int64Signed[p.datatype] and int64.num(output) or int64.unum(output)
    end

    local func, arg = p.func:match("^([^:]+):?(.*)$")
    local ok, err
    if arg ~= "" then
        ok, err = pcall(peripheral.call, p.id, func, arg, output)
    else
        ok, err = pcall(peripheral.call, p.id, func, output)
    end
    if not ok then ioError(p, tostring(err)) end
end

local function readPoint(p)
    if not isPresent(p) then return end -- keep the last value

    local func, arg = p.func:match("^([^:]+):?(.*)$")
    local ok, value
    if arg ~= "" then
        ok, value = pcall(peripheral.call, p.id, func, arg)
    else
        ok, value = pcall(peripheral.call, p.id, func)
    end
    if not ok then ioError(p, tostring(value)) end
    if value == nil then return end

    if p.datatype == "BOOL" then
        value = value ~= false and value ~= 0
    elseif type(value) ~= "number" or value ~= value or math.abs(value) == math.huge then
        ioError(p, p.func .. " gave " .. tostring(value) .. ", expected " .. p.datatype)
    elseif int64Signed[p.datatype] ~= nil then
        value = int64.fromReal(math.floor(value + 0.5), int64Signed[p.datatype])
    end
    setPoint(p, value)
end

-- Retained outputs, %M and RETAIN variables, so a restart carries on where it left off
local routine              -- the loaded routine.lua
local initialised = {}     -- located variables that already got their ST initial value
local clockBase = 0        -- PLC clock when this run started
local lastSaved, lastSaveTime

-- Milliseconds the PLC has been running, counted in game ticks and carried over
-- restarts so retained timers continue
local function clock()
    return clockBase + math.floor(os.clock() * 1000 + 0.5)
end

local function saveRetain()
    if lastSaveTime and os.clock() - lastSaveTime < RETAIN_SECS then return end

    local outputs = {}
    for _, p in ipairs(points) do
        if p.loc.area == "Q" then outputs[p.addr] = getPoint(p) end
    end

    local data = {
        outputs = outputs,
        M = memory.M,
        initialised = initialised,
        variables = routine and routine.save() or nil,
    }
    local content = textutils.serialize(data, { compact = true, allow_repetitions = true })
    if content == lastSaved then return end
    lastSaveTime = os.clock()
    data.clock = clock()

    local f, reason = fs.open("retain.tmp", "w")
    if not f then
        warn("Can't save retain.dat: " .. tostring(reason))
        return
    end
    f.write(textutils.serialize(data, { compact = true, allow_repetitions = true }))
    f.close()
    lastSaved = content

    fs.delete("retain.dat")
    fs.move("retain.tmp", "retain.dat")
end

local function loadRetain()
    -- Stopped between the delete and the move last time
    if not fs.exists("retain.dat") and fs.exists("retain.tmp") then
        fs.move("retain.tmp", "retain.dat")
    end

    local f = fs.open("retain.dat", "r")
    if not f then return {} end -- first run
    local data = textutils.unserialize(f.readAll() or "")
    f.close()

    if type(data) ~= "table" then
        warn("retain.dat is damaged, using defaults")
        return {}
    end

    memory.M = data.M or memory.M
    initialised = data.initialised or {}
    clockBase = data.clock or 0
    return data.outputs or {}, data.variables
end

-- Check every point before touching any outputs
for _, p in ipairs(points) do
    p.loc = parseAddr(p.addr)
    if not p.loc then ioError(p, "bad address " .. p.addr) end
    if not libbit.WIDTH[p.datatype] then ioError(p, "unsupported datatype " .. p.datatype) end
    if SIZE[libbit.WIDTH[p.datatype]] ~= p.loc.size then ioError(p, p.datatype .. " doesn't fit " .. p.addr) end
    if p.loc.byte + p.loc.width > AREA_SIZE then ioError(p, p.addr .. " is out of range") end

    p.initial = parseDefault(p)
    if p.initial == nil then ioError(p, "bad default " .. p.default) end
end

-- Saved value if there is one, otherwise the default from the CSV
local retained, retainedVariables = loadRetain()

for _, p in ipairs(points) do
    local value = p.initial
    if p.loc.area == "Q" and retained[p.addr] ~= nil then
        value = retained[p.addr]
    end
    setPoint(p, value)
end

local tags = {} -- ST names are not case sensitive
for _, p in ipairs(points) do
    if p.name then
        local name = p.name:upper()
        if tags[name] then ioError(p, "duplicate name " .. p.name) end
        tags[name] = p
    end
end

-- What routine.lua uses to reach memory
local plc = {}

-- A variable at a fixed address. index steps through arrays, initial is only
-- used the first time the PLC sees the variable
function plc.at(addr, datatype, initial, index)
    local loc = parseAddr(addr)
    if not loc then error("bad address " .. addr, 0) end

    local mem, byte, bit = memory[loc.area], loc.byte, loc.bit
    if index and bit then
        bit = bit + index
        byte, bit = byte + math.floor(bit / 8), bit % 8
    elseif index then
        byte = byte + index * loc.width
    end
    if byte + loc.width > AREA_SIZE then error(addr .. " is out of range", 0) end

    if initial ~= nil and not initialised[addr] then
        libbit.set(mem, datatype, byte, bit, initial)
        initialised[addr] = true
    end

    return {
        get = function() return libbit.get(mem, datatype, byte, bit) end,
        set = function(value) libbit.set(mem, datatype, byte, bit, value) end,
    }
end

-- Part of memory as a table of bytes, for structures at an address
function plc.view(addr, size)
    local loc = parseAddr(addr)
    if not loc or loc.byte + size > AREA_SIZE then error(addr .. " is out of range", 0) end
    local area = loc.area
    return setmetatable({}, {
        __index = function(_, i) return memory[area][loc.byte + i] end,
        __newindex = function(_, i, value) memory[area][loc.byte + i] = value end,
        __pairs = function(self)
            return function(_, i)
                i = i and i + 1 or 0
                if i < size then return i, self[i] end
            end, self, nil
        end,
    })
end

-- A name from io.csv
function plc.tag(name, datatype)
    local p = tags[name]
    if not p then error("no " .. name .. " in io.csv", 0) end
    if p.datatype ~= datatype then
        error(name .. " is " .. p.datatype .. " in io.csv but " .. datatype .. " in the program", 0)
    end
    return {
        get = function() return getPoint(p) end,
        set = function(value) setPoint(p, value) end,
    }
end

-- A faulted PLC stops the program and holds the io.csv defaults until restarted
local fault

local function setFault(message)
    fault = message
    warn("FAULT: " .. message)
    warn("Outputs set to defaults, restart to clear")
end

local function holdDefaults()
    for _, p in ipairs(points) do
        if p.loc.area == "Q" then setPoint(p, p.initial) end
    end
end

local scanSecs = LOOP_SECS

local function loadRoutine()
    if not fs.exists("routine.lua") then
        warn("No routine.lua, only running IO and Modbus")
        return
    end

    local chunk, message = loadfile("routine.lua", nil, _ENV)
    if not chunk then return setFault(message) end

    local ok, result = pcall(chunk, libiec, plc)
    if not ok then return setFault("routine.lua: " .. tostring(result)) end

    routine = result
    if retainedVariables then routine.restore(retainedVariables) end

    for _, task in ipairs(routine.tasks) do
        task.next = clock()
        if task.interval then scanSecs = math.min(scanSecs, task.interval / 1000) end
    end
    scanSecs = math.max(scanSecs, 0.05) -- one game tick
    print("Running " .. routine.source)
end

local function runTask(task, now)
    if task.single then
        local trigger = task.single()
        local rising = trigger and not task.trigger
        task.trigger = trigger
        if not rising then return end
    elseif task.interval then
        if now < task.next then return end
        task.next = math.max(task.next + task.interval, now)
    end
    task.run()
end

-- Tasks are already in priority order
local function program()
    if fault then return holdDefaults() end
    if not routine then return end

    local now = clock()
    libiec.beginScan(now)
    for _, task in ipairs(routine.tasks) do
        local ok, message = pcall(runTask, task, now)
        if not ok then
            setFault(routine.source .. ":" .. libiec.line .. ": " .. tostring(message))
            return holdDefaults()
        end
    end
end

loadRoutine()
if fault then holdDefaults() end

for _, p in ipairs(points) do
    if p.loc.area == "Q" then writePoint(p) end
end

-- Network Configuration
local MODEM = peripheral.find("modem")
local PORT = 502 -- Modbus TCP default

if MODEM and (UNIT_ID < 1 or UNIT_ID > 247) then
    warn("Modbus is off, unit ID " .. UNIT_ID .. " isn't 1 to 247")
    MODEM = nil
elseif MODEM then
    MODEM.open(PORT)
    print("Port " .. PORT .. " open to Modbus TCP, unit " .. UNIT_ID)
else
    warn("Modem not found, running without Modbus")
end

-- Modbus address -> memory, each block is { first address, area }
local BITS = AREA_SIZE * 8
local WORDS = AREA_SIZE / 2

local function modbusTable(blocks, count, get, set)
    local function find(addr)
        for _, block in ipairs(blocks) do
            local offset = addr - block[1]
            if offset >= 0 and offset < count then return memory[block[2]], offset end
        end
    end

    return {
        has = function(addr) return find(addr) ~= nil end,
        get = function(addr) return get(find(addr)) end,
        set = function(addr, value)
            local mem, offset = find(addr)
            set(mem, offset, value)
        end,
    }
end

local function bitTable(blocks)
    return modbusTable(blocks, BITS, function(mem, i)
        return libbit.getBit(mem, math.floor(i / 8), i % 8)
    end, function(mem, i, value)
        libbit.setBit(mem, math.floor(i / 8), i % 8, value)
    end)
end

local function wordTable(blocks)
    return modbusTable(blocks, WORDS, function(mem, i)
        return libbit.getUint(mem, i * 2, 2)
    end, function(mem, i, value)
        libbit.setUint(mem, i * 2, 2, value)
    end)
end

local modbusMap = {
    coils = bitTable({ { 0, "Q" }, { 2048, "M" } }),
    discretes = bitTable({ { 0, "I" } }),
    holding = wordTable({ { 0, "Q" }, { 1024, "M" } }),
    inputs = wordTable({ { 0, "I" } }),
}

-- Discovery. File 1 on is the tag list: its length in bytes as a 32 bit number,
-- then a line per tag with tabs between the columns
local FILE_BYTES = 20000

local function tagLine(name, owner, loc, datatype, comment)
    local width = libbit.WIDTH[datatype]
    local tableName, address, count
    if width <= 1 then
        tableName = loc.area == "I" and "discrete" or "coil"
        address = loc.byte * 8 + (width == 0 and loc.bit or 0) + (loc.area == "M" and 2048 or 0)
        count = width == 0 and 1 or 8
    elseif loc.byte % 2 == 0 then
        tableName = loc.area == "I" and "input" or "holding"
        address = loc.byte / 2 + (loc.area == "M" and 1024 or 0)
        count = width / 2
    else
        return nil -- a structure field across registers, can't be read by itself
    end

    local addr
    if width == 0 then
        addr = ("%%%sX%d.%d"):format(loc.area, loc.byte, loc.bit)
    elseif loc.byte % width == 0 then
        addr = ("%%%s%s%d"):format(loc.area, SIZE[width], loc.byte / width)
    else
        addr = ("%%%sB%d"):format(loc.area, loc.byte)
    end

    local fields = { name or addr, datatype, addr, tableName, ("%d"):format(address), ("%d"):format(count), owner, comment or "" }
    for i, field in ipairs(fields) do fields[i] = field:gsub("%c", " ") end
    return table.concat(fields, "\t")
end

local function tagList()
    local lines = {}
    for _, p in ipairs(points) do
        lines[#lines + 1] = tagLine(p.name, "io.csv", p.loc, p.datatype, p.comment)
    end

    for _, s in ipairs(routine and routine.symbols or {}) do
        local loc = parseAddr(s.addr)
        local first = (loc.byte + (s.byte or 0)) * 8 + (s.bit or loc.bit or 0)
        local step = math.max(libbit.WIDTH[s.type] * 8, 1)
        for i = s.from or 0, s.to or 0 do
            local bit = first + (i - (s.from or 0)) * step
            lines[#lines + 1] = tagLine(s.from and s.name .. "[" .. i .. "]" or s.name, s.owner,
                { area = loc.area, byte = math.floor(bit / 8), bit = bit % 8 }, s.type)
        end
    end

    local text = table.concat(lines, "\n")
    return string.pack(">I4", #text) .. text .. ("\0"):rep(#text % 2)
end

local tagFile = tagList()

function modbusMap.file(number)
    if number < 1 then return nil end
    return tagFile:sub((number - 1) * FILE_BYTES + 1, number * FILE_BYTES)
end

function modbusMap.identity()
    return {
        [0] = "CC:Tweaked", -- vendor
        [1] = "ProgrammableLogicController",
        [2] = "1.0",
        [4] = (os.getComputerLabel() or "PLC " .. UNIT_ID):sub(1, 80),
        [6] = (routine and routine.source or "no program"):sub(1, 80) .. (fault and " (fault)" or ""),
    }
end

local function modbus()
    local name = peripheral.getName(MODEM)
    while true do
        local _, side, channel, replyChannel, frame = os.pullEvent("modem_message")
        if side == name and channel == PORT then
            local response = libmodbus.handle(frame, UNIT_ID, modbusMap)
            if response then MODEM.transmit(replyChannel, PORT, response) end
        end
    end
end

local function main()
    while true do
        for _, p in ipairs(points) do
            if p.loc.area == "I" then readPoint(p) end
        end

        program()

        for _, p in ipairs(points) do
            if p.loc.area == "Q" then writePoint(p) end
        end

        saveRetain()
        sleep(scanSecs)
    end
end

if MODEM then
    parallel.waitForAny(main, modbus)
else
    main()
end
