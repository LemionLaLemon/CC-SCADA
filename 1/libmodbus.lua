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
