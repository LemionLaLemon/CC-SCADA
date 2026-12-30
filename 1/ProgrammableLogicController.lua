require("./libterm")
local libcsv = require("./libcsv")
local libbit = require("./libbit")

local WIDTH = { W = 2, D = 4 }
local SIZE = { BOOL = "X", INT = "W" }
local AREA_SIZE = 256

local function parseAddr(addr)
    local area, byte, bit = addr:match("^%%([IQM])X(%d+)%.([0-7])$")
    if area then
        return { area = area, size = "X", byte = tonumber(byte), bit = tonumber(bit), width = 1 }
    end

    local size, index
    area, size, index = addr:match("^%%([IQM])([WD])(%d+)$")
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

local function parseDefault(p)
    local text = (p.default or "0"):upper()

    if p.datatype == "BOOL" then
        if text == "1" or text == "TRUE" then return true end
        if text == "0" or text == "FALSE" then return false end
        return nil
    end

    local value = tonumber(text)
    if value and value % 1 == 0 and value >= -32768 and value <= 32767 then
        return value
    end
    return nil
end

-- Point <-> memory
local function getPoint(p)
    local mem = memory[p.loc.area]
    if p.datatype == "BOOL" then
        return libbit.getBit(mem, p.loc.byte, p.loc.bit)
    end
    return libbit.getWord(mem, p.loc.byte)
end

local function setPoint(p, value)
    local mem = memory[p.loc.area]
    if p.datatype == "BOOL" then
        libbit.setBit(mem, p.loc.byte, p.loc.bit, value)
    else
        libbit.setWord(mem, p.loc.byte, value)
    end
end

-- Memory -> peripheral
local function writePoint(p)
    if not peripheral.isPresent(p.id) then
        warn("io.csv:" .. p.line .. ": " .. p.id .. " not found")
        return
    end

    local func, arg = p.func:match("^([^:]+):?(.*)$")
    local ok, err
    if arg ~= "" then
        ok, err = pcall(peripheral.call, p.id, func, arg, getPoint(p))
    else
        ok, err = pcall(peripheral.call, p.id, func, getPoint(p))
    end
    if not ok then ioError(p, tostring(err)) end
end

-- Retained outputs and %M, so a restart carries on where it left off
local function saveRetain()
    local outputs = {}
    for _, p in ipairs(points) do
        if p.loc.area == "Q" then outputs[p.addr] = getPoint(p) end
    end

    local f, reason = fs.open("retain.tmp", "w")
    if not f then
        warn("Can't save retain.dat: " .. tostring(reason))
        return
    end
    f.write(textutils.serialize({ outputs = outputs, M = memory.M }))
    f.close()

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
    return data.outputs or {}
end

-- Check every point before touching any outputs
for _, p in ipairs(points) do
    p.loc = parseAddr(p.addr)
    if not p.loc then ioError(p, "bad address " .. p.addr) end
    if not SIZE[p.datatype] then ioError(p, "unsupported datatype " .. p.datatype) end
    if SIZE[p.datatype] ~= p.loc.size then ioError(p, p.datatype .. " doesn't fit " .. p.addr) end
    if p.loc.byte + p.loc.width > AREA_SIZE then ioError(p, p.addr .. " is out of range") end

    p.initial = parseDefault(p)
    if p.initial == nil then ioError(p, "bad default " .. p.default) end
end

-- Saved value if there is one, otherwise the default from the CSV
local retained = loadRetain()

for _, p in ipairs(points) do
    local value = p.initial
    if p.loc.area == "Q" and retained[p.addr] ~= nil then
        value = retained[p.addr]
    end
    setPoint(p, value)
end

for _, p in ipairs(points) do
    if p.loc.area == "Q" then writePoint(p) end
end

-- Network Configuration
local MODEM = peripheral.find("modem")
local PORT = 502 -- Modbus TCP default

if MODEM then
    MODEM.open(PORT)
    print("Port " .. PORT .. " open to Modbus TCP")
else
    warn("Modem not found, running loaded routine")
end
