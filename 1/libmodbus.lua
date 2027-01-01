-- Modbus TCP server. Works on whole frames (MBAP header + PDU) as strings, the
-- caller moves them over the modem. No authentication, same as the real thing.
local module = {}

local ILLEGAL_FUNCTION, ILLEGAL_ADDRESS, ILLEGAL_VALUE = 1, 2, 3

local function u16(str, pos)
    local hi, lo = str:byte(pos, pos + 1)
    return hi * 256 + lo
end

local function p16(value)
    return string.char(math.floor(value / 256), value % 256)
end

local function check(ok, code)
    if not ok then error({ exception = code }, 0) end
end

local function checkRange(tbl, addr, count)
    for i = addr, addr + count - 1 do check(tbl.has(i), ILLEGAL_ADDRESS) end
end

local function readBits(tbl, addr, count)
    checkRange(tbl, addr, count)
    local bytes = {}
    for i = 0, count - 1 do
        local n = math.floor(i / 8) + 1
        bytes[n] = (bytes[n] or 0) + (tbl.get(addr + i) and 2 ^ (i % 8) or 0)
    end
    for i, byte in ipairs(bytes) do bytes[i] = string.char(byte) end
    return string.char(#bytes) .. table.concat(bytes)
end

local function readRegisters(tbl, addr, count)
    checkRange(tbl, addr, count)
    local words = {}
    for i = 0, count - 1 do words[#words + 1] = p16(tbl.get(addr + i)) end
    return string.char(count * 2) .. table.concat(words)
end

local function writeRegisters(tbl, addr, data)
    for i = 0, #data / 2 - 1 do tbl.set(addr + i, u16(data, i * 2 + 1)) end
end

local function reader(name, max, read)
    return function(map, data)
        check(#data == 4, ILLEGAL_VALUE)
        local count = u16(data, 3)
        check(count >= 1 and count <= max, ILLEGAL_VALUE)
        return read(map[name], u16(data, 1), count)
    end
end

-- Read file record, map.file(number) gives the contents as a string
local FILE_RECORDS = 10000 -- most registers one file can have

local function readFile(map, data)
    local size = data:byte(1)
    check(size and size >= 7 and size <= 245 and size % 7 == 0 and #data == size + 1, ILLEGAL_VALUE)

    local groups, total = {}, 0
    for pos = 2, #data, 7 do
        local file, record, count = u16(data, pos + 1), u16(data, pos + 3), u16(data, pos + 5)
        check(data:byte(pos) == 6, ILLEGAL_ADDRESS)
        check(record < FILE_RECORDS and record + count <= FILE_RECORDS, ILLEGAL_ADDRESS)
        total = total + 2 + count * 2
        check(count >= 1 and total <= 245, ILLEGAL_VALUE)

        local content = map.file and map.file(file)
        check(content and (record + count) * 2 <= #content, ILLEGAL_ADDRESS)
        groups[#groups + 1] = string.char(count * 2 + 1, 6) .. content:sub(record * 2 + 1, (record + count) * 2)
    end
    return string.char(total) .. table.concat(groups)
end

-- Read device identification, map.identity() gives { [object id] = text }
local LAST_OBJECT = { 0x02, 0x06, 0xFF } -- basic, regular, extended

local function readIdentity(map, data)
    check(data:byte(1) == 0x0E and map.identity, ILLEGAL_FUNCTION)
    check(#data == 3, ILLEGAL_VALUE)
    local kind, first = data:byte(2, 3)
    check(kind >= 1 and kind <= 4, ILLEGAL_VALUE)

    local objects = map.identity()
    local last = LAST_OBJECT[kind] or first
    if kind == 4 then
        check(objects[first], ILLEGAL_ADDRESS)
    elseif first > last or not objects[first] then
        first = 0
    end

    local parts, size, more, nextId = {}, 0, 0, 0
    for id = first, last do
        local text = objects[id] and objects[id]:sub(1, 240)
        if text then
            if size + #text + 2 > 245 then
                more, nextId = 0xFF, id
                break
            end
            parts[#parts + 1] = string.char(id, #text) .. text
            size = size + #text + 2
        end
    end
    return string.char(0x0E, kind, 0x82, more, nextId, #parts) .. table.concat(parts)
end

local functions = {
    [0x01] = reader("coils", 2000, readBits),
    [0x02] = reader("discretes", 2000, readBits),
    [0x03] = reader("holding", 125, readRegisters),
    [0x04] = reader("inputs", 125, readRegisters),

    [0x05] = function(map, data) -- write single coil
        check(#data == 4, ILLEGAL_VALUE)
        local addr, value = u16(data, 1), u16(data, 3)
        check(value == 0 or value == 0xFF00, ILLEGAL_VALUE)
        checkRange(map.coils, addr, 1)
        map.coils.set(addr, value ~= 0)
        return data
    end,

    [0x06] = function(map, data) -- write single register
        check(#data == 4, ILLEGAL_VALUE)
        checkRange(map.holding, u16(data, 1), 1)
        writeRegisters(map.holding, u16(data, 1), data:sub(3))
        return data
    end,

    [0x0F] = function(map, data) -- write multiple coils
        check(#data >= 6, ILLEGAL_VALUE)
        local addr, count, size = u16(data, 1), u16(data, 3), data:byte(5)
        check(count >= 1 and count <= 1968, ILLEGAL_VALUE)
        check(size == math.ceil(count / 8) and #data == 5 + size, ILLEGAL_VALUE)
        checkRange(map.coils, addr, count)
        for i = 0, count - 1 do
            map.coils.set(addr + i, bit32.btest(data:byte(6 + math.floor(i / 8)), 2 ^ (i % 8)))
        end
        return data:sub(1, 4)
    end,

    [0x10] = function(map, data) -- write multiple registers
        check(#data >= 7, ILLEGAL_VALUE)
        local addr, count, size = u16(data, 1), u16(data, 3), data:byte(5)
        check(count >= 1 and count <= 123, ILLEGAL_VALUE)
        check(size == count * 2 and #data == 5 + size, ILLEGAL_VALUE)
        checkRange(map.holding, addr, count)
        writeRegisters(map.holding, addr, data:sub(6))
        return data:sub(1, 4)
    end,

    [0x14] = readFile,
    [0x2B] = readIdentity,

    [0x16] = function(map, data) -- mask write register
        check(#data == 6, ILLEGAL_VALUE)
        local addr, andMask, orMask = u16(data, 1), u16(data, 3), u16(data, 5)
        checkRange(map.holding, addr, 1)
        map.holding.set(addr, bit32.bor(
            bit32.band(map.holding.get(addr), andMask),
            bit32.band(orMask, 0xFFFF - andMask)))
        return data
    end,

    [0x17] = function(map, data) -- write then read multiple registers
        check(#data >= 11, ILLEGAL_VALUE)
        local readAddr, readCount = u16(data, 1), u16(data, 3)
        local writeAddr, writeCount, size = u16(data, 5), u16(data, 7), data:byte(9)
        check(readCount >= 1 and readCount <= 125, ILLEGAL_VALUE)
        check(writeCount >= 1 and writeCount <= 121, ILLEGAL_VALUE)
        check(size == writeCount * 2 and #data == 9 + size, ILLEGAL_VALUE)
        checkRange(map.holding, readAddr, readCount)
        checkRange(map.holding, writeAddr, writeCount)
        writeRegisters(map.holding, writeAddr, data:sub(10))
        return readRegisters(map.holding, readAddr, readCount)
    end,
}

-- Returns the response frame, or nil if the frame isn't Modbus or isn't for this
-- unit. Everyone on the network hears port 502, so the unit ID picks the PLC.
-- Unit 0 is a broadcast: it is carried out but never answered.
function module.handle(frame, unit, map)
    if type(frame) ~= "string" or #frame < 8 or #frame > 260 then return nil end
    if u16(frame, 3) ~= 0 or u16(frame, 5) ~= #frame - 6 then return nil end

    local target, code = frame:byte(7, 8)
    if target ~= unit and target ~= 0 then return nil end

    local ok, result = pcall(function()
        check(functions[code], ILLEGAL_FUNCTION)
        return functions[code](map, frame:sub(9))
    end)

    if ok then
        result = string.char(code) .. result
    elseif type(result) == "table" and result.exception then
        result = string.char(bit32.bor(code, 0x80), result.exception)
    else
        error(result, 0)
    end

    if target == 0 then return nil end
    return frame:sub(1, 4) .. p16(#result + 1) .. string.char(target) .. result
end

return module
