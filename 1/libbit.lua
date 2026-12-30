local module = {}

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

function module.getWord(mem, byte)
    local value = mem[byte] + mem[byte + 1] * 256
    if value >= 32768 then value = value - 65536 end
    return value
end

function module.setWord(mem, byte, value)
    value = math.floor(value + 0.5) % 65536
    mem[byte] = value % 256
    mem[byte + 1] = math.floor(value / 256)
end

return module