-- 64 bit integers, which don't fit in a ComputerCraft number
-- A value is an 8 byte string, highest byte first, two's complement if signed.
-- That way == and saving to a file just work, and < works for unsigned values.
local module = {}

local floor = math.floor
local pack, unpack = string.pack, string.unpack
local TWO32 = 2 ^ 32

local function split(s)
    local hi, lo = unpack(">I4I4", s)
    return hi, lo
end

local function join(hi, lo) return pack(">I4I4", hi, lo) end

module.zero = join(0, 0)
module.MIN, module.MAX = join(2 ^ 31, 0), join(2 ^ 31 - 1, TWO32 - 1)
module.UMAX = join(TWO32 - 1, TWO32 - 1)

-- Numbers ----------------------------------------------------------------

-- From a whole number
function module.from(x)
    return join(floor(x / TWO32) % TWO32, x % TWO32)
end

-- To the nearest number, unsigned or signed
function module.unum(s)
    local hi, lo = split(s)
    return hi * TWO32 + lo
end

function module.num(s)
    local hi, lo = split(s)
    if hi >= 2 ^ 31 then hi = hi - TWO32 end
    return hi * TWO32 + lo
end

-- Lowest 32 bits, for conversion to the smaller types
function module.low(s)
    local _, lo = split(s)
    return lo
end

-- From a REAL that is already rounded, stops at the ends of the range
function module.fromReal(x, signed)
    if signed then
        if x >= 2 ^ 63 then return module.MAX elseif x < -2 ^ 63 then return module.MIN end
    else
        if x >= 2 ^ 64 then return module.UMAX elseif x < 0 then return module.zero end
    end
    return module.from(x)
end

-- Signed values compare correctly once their top bit is flipped. Doing it
-- twice gives the value back
function module.key(s)
    return string.char((s:byte() + 128) % 256) .. s:sub(2)
end
local key = module.key

local function isNegative(s) return s:byte() >= 128 end

-- Arithmetic -------------------------------------------------------------

function module.add(a, b)
    local ah, al = split(a)
    local bh, bl = split(b)
    local lo = al + bl
    return join((ah + bh + floor(lo / TWO32)) % TWO32, lo % TWO32)
end

function module.sub(a, b)
    local ah, al = split(a)
    local bh, bl = split(b)
    local lo = al - bl
    return join((ah - bh + floor(lo / TWO32)) % TWO32, lo % TWO32)
end
local add, sub = module.add, module.sub

function module.neg(a) return sub(module.zero, a) end

function module.abs(a)
    if isNegative(a) then return module.neg(a) end
    return a
end

-- Low half of a 32 x 32 bit product
local function mulLow(a, b)
    return (floor(a / 65536) * b % 65536 * 65536 + a % 65536 * b) % TWO32
end

function module.mul(a, b)
    local ah, al = split(a)
    local bh, bl = split(b)
    local a1, a0 = floor(al / 65536), al % 65536
    local b1, b0 = floor(bl / 65536), bl % 65536
    local middle = a1 * b0 + a0 * b1
    local lo = a0 * b0 + middle % 65536 * 65536
    local hi = a1 * b1 + floor(middle / 65536) + floor(lo / TWO32)
    return join((hi % TWO32 + mulLow(ah, bl) + mulLow(al, bh)) % TWO32, lo % TWO32)
end
local mul = module.mul

-- Unsigned, returns quotient and remainder
local function divmod(a, b)
    if b == module.zero then error("division by zero", 0) end
    if a < b then return module.zero, a end
    local ah, al = split(a)
    local bh, bl = split(b)

    if bh == 0 then
        -- Long division, 16 bits at a time
        local rest, digits = 0, {}
        for i, digit in ipairs({ floor(ah / 65536), ah % 65536, floor(al / 65536), al % 65536 }) do
            rest = rest * 65536 + digit
            digits[i] = floor(rest / bl)
            rest = rest % bl
        end
        return join(digits[1] * 65536 + digits[2], digits[3] * 65536 + digits[4]), join(0, rest)
    end

    -- The quotient fits in 32 bits, so a double is at most one off
    local q = math.max(floor(module.unum(a) / module.unum(b)) - 1, 0)
    local rest = sub(a, mul(module.from(q), b))
    while rest >= b do
        rest, q = sub(rest, b), q + 1
    end
    return module.from(q), rest
end
module.divmod = divmod

function module.udiv(a, b) return (divmod(a, b)) end

function module.sdiv(a, b)
    local q = divmod(module.abs(a), module.abs(b))
    if isNegative(a) ~= isNegative(b) then return module.neg(q) end
    return q
end

-- MOD by zero is 0, as the standard asks
function module.umod(a, b)
    if b == module.zero then return module.zero end
    local _, rest = divmod(a, b)
    return rest
end

function module.smod(a, b)
    if b == module.zero then return module.zero end
    local _, rest = divmod(module.abs(a), module.abs(b))
    if isNegative(a) then return module.neg(rest) end
    return rest
end

function module.range(s, min, max, signed)
    local k = signed and key or function(x) return x end
    if k(s) < k(min) or k(s) > k(max) then
        local text = signed and module.text or module.utext
        error(("value %s is outside %s..%s"):format(text(s), text(min), text(max)), 0)
    end
    return s
end

-- Bits -------------------------------------------------------------------

for _, name in ipairs({ "band", "bor", "bxor" }) do
    local op = bit32[name]
    module[name] = function(a, b)
        local ah, al = split(a)
        local bh, bl = split(b)
        return join(op(ah, bh), op(al, bl))
    end
end

function module.bnot(a)
    local hi, lo = split(a)
    return join(TWO32 - 1 - hi, TWO32 - 1 - lo)
end

function module.shl(a, n)
    if n < 0 then error("negative shift", 0) end
    local hi, lo = split(a)
    if n >= 64 then return module.zero end
    if n >= 32 then return join(bit32.lshift(lo, n - 32), 0) end
    if n == 0 then return a end
    return join(bit32.bor(bit32.lshift(hi, n), bit32.rshift(lo, 32 - n)), bit32.lshift(lo, n))
end

function module.shr(a, n)
    if n < 0 then error("negative shift", 0) end
    local hi, lo = split(a)
    if n >= 64 then return module.zero end
    if n >= 32 then return join(0, bit32.rshift(hi, n - 32)) end
    if n == 0 then return a end
    return join(bit32.rshift(hi, n), bit32.bor(bit32.rshift(lo, n), bit32.lshift(hi, 32 - n)))
end

function module.rol(a, n)
    n = n % 64
    return module.bor(module.shl(a, n), module.shr(a, 64 - n))
end

function module.ror(a, n) return module.rol(a, -n) end

-- Part of a value, never more than 32 bits
function module.extract(a, shift, bits)
    return module.low(module.shr(a, shift)) % 2 ^ bits
end

function module.replace(a, value, shift, bits)
    local mask = module.shl(module.from(2 ^ bits - 1), shift)
    return module.bor(module.band(a, module.bnot(mask)), module.shl(module.from(value), shift))
end

-- Text -------------------------------------------------------------------

local BILLION = module.from(1e9)

function module.utext(s)
    local text = ""
    while true do
        local rest
        s, rest = divmod(s, BILLION)
        if s == module.zero then return ("%d"):format(module.low(rest)) .. text end
        text = ("%09d"):format(module.low(rest)) .. text
    end
end

function module.text(s)
    if isNegative(s) then return "-" .. module.utext(module.neg(s)) end
    return module.utext(s)
end

-- Digits to an unsigned value, nil if they are wrong or don't fit
function module.digits(text, base)
    local value, b = module.zero, module.from(base)
    if text == "" then return nil end
    local limit, last = divmod(module.UMAX, b)
    for c in text:gmatch(".") do
        local digit = tonumber(c, base)
        if not digit then return nil end
        digit = module.from(digit)
        if value > limit or (value == limit and digit > last) then return nil end
        value = add(mul(value, b), digit)
    end
    return value
end

-- STRING to integer. Like the smaller types, text that isn't a number is 0
function module.parse(text, signed)
    text = text:gsub("_", ""):match("^%s*(.-)%s*$")
    local base, digits = text:match("^(%d+)#(%w+)$")
    if base == "2" or base == "8" or base == "16" then
        return module.digits(digits, tonumber(base)) or module.zero
    end
    local sign, whole = text:match("^([+-]?)(%d+)")
    if not sign then return module.zero end
    local value = module.digits(whole, 10) or module.UMAX
    if signed then
        if sign == "-" then
            return value > module.MIN and module.MIN or module.neg(value)
        end
        return value > module.MAX and module.MAX or value
    end
    return sign == "-" and module.zero or value
end

local function hex(s) return (s:gsub(".", function(c) return ("%02x"):format(c:byte()) end)) end

function module.fromBCD(s)
    return module.digits(hex(s), 10) or error("invalid BCD digit", 0)
end

function module.toBCD(s)
    local text = module.utext(s)
    if #text > 16 then error("value doesn't fit in BCD", 0) end
    return module.digits(text, 16)
end

function module.isBCD(s) return not hex(s):find("%a") end

return module
