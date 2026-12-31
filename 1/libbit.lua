local module = {}

-- Bytes used by each IEC type, BOOL is a single bit
module.WIDTH = {
    BOOL = 0,
    SINT = 1, USINT = 1, BYTE = 1,
    INT = 2, UINT = 2, WORD = 2,
    DINT = 4, UDINT = 4, DWORD = 4, REAL = 4, TIME = 4,
    LINT = 8, ULINT = 8, LWORD = 8, LREAL = 8, LTIME = 8,
    CHAR = 1, WCHAR = 2,
}

-- These are byte strings instead of numbers, see libint64
module.IS_STRING = { LINT = true, ULINT = true, LWORD = true, LTIME = true, CHAR = true, WCHAR = true }

local SIGNED = { SINT = true, INT = true, DINT = true, TIME = true }

function module.newArea(size)
    local mem = {}
    for i = 0, size - 1 do mem[i] = 0 end
    return mem
end

function module.getBit(mem, byte, bit)
    return bit32.extract(mem[byte], bit) == 1
end

function module.setBit(mem, byte, bit, value)
    mem[byte] = bit32.replace(mem[byte], value and 1 or 0, bit)
end

-- Unsigned, lowest byte first
function module.getUint(mem, byte, width)
    local value = 0
    for i = width - 1, 0, -1 do value = value * 256 + mem[byte + i] end
    return value
end

function module.setUint(mem, byte, width, value)
    value = math.floor(value + 0.5) % 256 ^ width
    for i = 0, width - 1 do
        mem[byte + i] = value % 256
        value = math.floor(value / 256)
    end
end

function module.getWord(mem, byte)
    local value = module.getUint(mem, byte, 2)
    if value >= 32768 then value = value - 65536 end
    return value
end

function module.setWord(mem, byte, value)
    module.setUint(mem, byte, 2, value)
end

-- Any type from module.WIDTH
function module.get(mem, datatype, byte, bit)
    if datatype == "BOOL" then return module.getBit(mem, byte, bit) end

    local width = module.WIDTH[datatype]
    if width == 8 or module.IS_STRING[datatype] then
        local bytes = {}
        for i = 1, width do bytes[i] = string.char(mem[byte + width - i]) end
        bytes = table.concat(bytes)
        if datatype == "LREAL" then return (string.unpack(">d", bytes)) end
        return bytes
    end

    local value = module.getUint(mem, byte, width)
    if datatype == "REAL" then return (string.unpack("<f", string.pack("<I4", value))) end
    if SIGNED[datatype] and value >= 256 ^ width / 2 then value = value - 256 ^ width end
    return value
end

function module.set(mem, datatype, byte, bit, value)
    if datatype == "BOOL" then
        module.setBit(mem, byte, bit, value)
    elseif datatype == "LREAL" or module.IS_STRING[datatype] then
        if datatype == "LREAL" then value = string.pack(">d", value) end
        for i = 1, #value do mem[byte + #value - i] = value:byte(i) end
    elseif datatype == "REAL" then
        module.setUint(mem, byte, 4, (string.unpack("<I4", string.pack("<f", value))))
    else
        module.setUint(mem, byte, module.WIDTH[datatype], value)
    end
end

return module
