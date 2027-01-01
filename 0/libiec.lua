-- IEC 61131-3 standard functions and function blocks, used by routine.lua
-- TIME, TOD, DATE and DT are plain numbers of milliseconds. LTIME, LTOD, LDATE
-- and LDT are nanoseconds in a 64 bit value from libint64
local libbit = require("./libbit")
local int64 = require("./libint64")

local module = {
    int64 = int64,
    now = 0,         -- PLC clock in ms, stands still during a scan
    line = 0,        -- ST line being executed, for fault messages
    WATCHDOG = 1000, -- ms a scan may spend looping before it faults
}

local floor, huge = math.floor, math.huge

local function fault(message)
    error(message, 0)
end
module.fault = fault

-- Watchdog ---------------------------------------------------------------

local scanStart, iterations = 0, 0

function module.beginScan(now)
    module.now = now
    scanStart, iterations = os.epoch("utc"), 0
end

function module.tick()
    iterations = iterations + 1
    if iterations % 500 == 0 and os.epoch("utc") - scanStart > module.WATCHDOG then
        fault("watchdog, scan took over " .. module.WATCHDOG .. " ms")
    end
end

-- Number types -----------------------------------------------------------

-- Integers wrap on overflow, REAL is rounded to 32 bits
local wrap = {}
module.wrap = wrap

for name, bits in pairs({ BYTE = 8, WORD = 16, DWORD = 32, USINT = 8, UINT = 16, UDINT = 32 }) do
    local size = 2 ^ bits
    wrap[name] = function(x) return x % size end
end

for name, bits in pairs({ SINT = 8, INT = 16, DINT = 32 }) do
    local size, half = 2 ^ bits, 2 ^ (bits - 1)
    wrap[name] = function(x)
        x = x % size
        if x >= half then x = x - size end
        return x
    end
end

function wrap.REAL(x)
    return (string.unpack("<f", string.pack("<f", x)))
end

-- The plain product of two 32 bit numbers doesn't fit in a double
function module.mul(a, b)
    local product = a * b
    if product > -2 ^ 53 and product < 2 ^ 53 then return product end
    local high, low = floor(a / 65536), a % 65536
    return (high * b) % 2 ^ 32 * 65536 + low * b
end

function module.idiv(a, b)
    if b == 0 then fault("division by zero") end
    local q = a / b
    if q < 0 then return -floor(-q) + 0 end
    return floor(q)
end

function module.rdiv(a, b)
    if b == 0 then fault("division by zero") end
    return a / b
end

function module.mod(a, b)
    if b == 0 then return 0 end -- what the standard asks for
    return math.fmod(a, b) + 0
end

function module.log10(x) return math.log(x) / math.log(10) end

-- Half to even, as in IEC 60559
local function round(x)
    if x ~= x then fault("result is not a number") end
    if x == huge or x == -huge then return x end
    local low = floor(x)
    local diff = x - low
    if diff > 0.5 or (diff == 0.5 and low % 2 == 1) then low = low + 1 end
    return low
end
module.round = round

local function trunc(x)
    if x ~= x then fault("result is not a number") end
    if x < 0 then return -floor(-x) + 0 end
    return floor(x)
end
module.trunc = trunc

function module.clamp(x, min, max)
    if x < min then return min elseif x > max then return max end
    return x
end

function module.range(x, min, max)
    if x < min or x > max then
        fault(("value %d is outside %d..%d"):format(x, min, max))
    end
    return x
end

function module.index(i, min, max)
    if i < min or i > max then
        fault(("array index %d is outside %d..%d"):format(i, min, max))
    end
    return i
end

function module.realBits(x) return (string.unpack("<I4", string.pack("<f", x))) end
function module.bitsReal(x) return (string.unpack("<f", string.pack("<I4", x))) end

function module.fromBCD(x)
    local value, place = 0, 1
    while x > 0 do
        local digit = x % 16
        if digit > 9 then fault("invalid BCD digit") end
        value, place, x = value + digit * place, place * 10, floor(x / 16)
    end
    return value
end

function module.toBCD(x, bits)
    if x < 0 or x >= 10 ^ (bits / 4) then fault("value doesn't fit in BCD") end
    local value, place = 0, 1
    while x > 0 do
        value, place, x = value + x % 10 * place, place * 16, floor(x / 10)
    end
    return value
end

function module.isBCD(x)
    while x > 0 do
        if x % 16 > 9 then return false end
        x = floor(x / 16)
    end
    return true
end

-- Bit strings ------------------------------------------------------------

function module.shl(x, n, bits)
    if n < 0 then fault("negative shift") end
    if n >= bits then return 0 end
    return bit32.lshift(x, n) % 2 ^ bits
end

function module.shr(x, n)
    if n < 0 then fault("negative shift") end
    if n >= 32 then return 0 end
    return bit32.rshift(x, n)
end

function module.rol(x, n, bits)
    n = n % bits
    if n == 0 then return x end
    return bit32.bor(bit32.lshift(x, n) % 2 ^ bits, bit32.rshift(x, bits - n))
end

function module.ror(x, n, bits) return module.rol(x, bits - n % bits, bits) end

-- Selection --------------------------------------------------------------

function module.sel(g, a, b)
    if g then return b end
    return a
end

function module.max(a, ...)
    for i = 1, select("#", ...) do
        local b = select(i, ...)
        if b > a then a = b end
    end
    return a
end

function module.min(a, ...)
    for i = 1, select("#", ...) do
        local b = select(i, ...)
        if b < a then a = b end
    end
    return a
end

function module.mux(k, ...)
    if k < 0 or k >= select("#", ...) then fault("MUX selector " .. k .. " is out of range") end
    return (select(k + 1, ...))
end

-- Strings ----------------------------------------------------------------

-- WSTRING is UTF-16, 2 bytes per character, highest byte first. The functions
-- take the size of a character as their last argument
local function notNegative(n)
    if n < 0 then fault("negative string length or position") end
    return n
end

local function position(p)
    if p < 1 then fault("string position " .. p .. " is out of range") end
    return p
end

function module.len(s, size) return #s / size end

function module.left(s, n, size) return s:sub(1, notNegative(n) * size) end

function module.right(s, n, size) return s:sub(math.max(#s - notNegative(n) * size, 0) + 1) end

function module.mid(s, n, p, size)
    return s:sub((position(p) - 1) * size + 1, (p - 1 + notNegative(n)) * size)
end

function module.insert(a, b, p, size)
    return a:sub(1, notNegative(p) * size) .. b .. a:sub(p * size + 1)
end

function module.replace(a, b, n, p, size)
    return a:sub(1, (position(p) - 1) * size) .. b .. a:sub((p - 1 + notNegative(n)) * size + 1)
end

function module.delete(s, n, p, size) return module.replace(s, "", n, p, size) end

function module.find(a, b, size)
    if b == "" then return 0 end
    local at = 0
    repeat
        at = a:find(b, at + 1, true)
        if not at then return 0 end
    until (at - 1) % size == 0
    return (at - 1) / size + 1
end

-- One character of a string
function module.getChar(s, i, size)
    if i < 1 or i > #s / size then fault("string position " .. i .. " is out of range") end
    return s:sub((i - 1) * size + 1, i * size)
end

function module.setChar(s, i, char, size)
    if i < 1 or i > #s / size then fault("string position " .. i .. " is out of range") end
    return s:sub(1, (i - 1) * size) .. char .. s:sub(i * size + 1)
end

function module.widen(s)
    return (s:gsub(".", function(c) return "\0" .. c end))
end

-- Characters a STRING can't hold become ?
function module.narrow(s)
    return (s:gsub("(.)(.)", function(high, low) return high == "\0" and low or "?" end))
end

function module.charCode(c)
    local code = 0
    for i = 1, #c do code = code * 256 + c:byte(i) end
    return code
end

function module.fromCode(code, size)
    if size == 2 then return string.char(floor(code / 256) % 256, code % 256) end
    return string.char(code % 256)
end

-- Date and time ----------------------------------------------------------

local DAY = 86400000

function module.days(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = floor(y / 400)
    local yoe = y - era * 400
    local doy = floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
    return era * 146097 + yoe * 365 + floor(yoe / 4) - floor(yoe / 100) + doy - 719468
end

local function civil(days)
    local z = days + 719468
    local era = floor(z / 146097)
    local doe = z - era * 146097
    local yoe = floor((doe - floor(doe / 1460) + floor(doe / 36524) - floor(doe / 146096)) / 365)
    local doy = doe - (365 * yoe + floor(yoe / 4) - floor(yoe / 100))
    local mp = floor((5 * doy + 2) / 153)
    local m = mp + (mp < 10 and 3 or -9)
    return yoe + era * 400 + (m <= 2 and 1 or 0), m, doy - floor((153 * mp + 2) / 5) + 1
end

function module.date(y, m, d)
    local days = module.days(y, m, d)
    local y2, m2, d2 = civil(days)
    if y ~= y2 or m ~= m2 or d ~= d2 then fault("invalid date") end
    return days * DAY
end

function module.tod(h, m, s, ms)
    if h < 0 or h > 23 or m < 0 or m > 59 or s < 0 or s > 59 or ms < 0 or ms > 999 then
        fault("invalid time of day")
    end
    return ((h * 60 + m) * 60 + s) * 1000 + ms
end

function module.dateOf(x) return x - x % DAY end
function module.todOf(x) return x % DAY end

-- The long versions
local MILLION = int64.from(1000000)
local LDAY = int64.from(DAY * 1000000)

function module.toLong(x) return int64.mul(int64.from(x), MILLION) end

function module.toShort(x)
    local ms = int64.sdiv(x, MILLION)
    return int64.num(ms)
end

-- MOD that is never negative
function module.ltodOf(x)
    local rest = int64.smod(x, LDAY)
    if int64.key(rest) < int64.key(int64.zero) then rest = int64.add(rest, LDAY) end
    return rest
end

function module.ldateOf(x) return int64.sub(x, module.ltodOf(x)) end

function module.ltod(h, m, s, ns)
    if ns < 0 or ns > 999999999 then fault("invalid time of day") end
    return int64.add(module.toLong(module.tod(h, m, s, 0)), int64.from(ns))
end

function module.splitDate(x) return nil, civil(floor(x / DAY)) end

function module.splitTod(x)
    x = x % DAY
    return nil, floor(x / 3600000), floor(x / 60000) % 60, floor(x / 1000) % 60, x % 1000
end

function module.splitDt(x)
    local y, m, d = civil(floor(x / DAY))
    return nil, y, m, d, select(2, module.splitTod(x))
end

function module.splitLtod(x)
    x = int64.num(module.ltodOf(x))
    local _, h, m, s = module.splitTod(floor(x / 1000000))
    return nil, h, m, s, x % 1000000000
end

function module.splitLdt(x)
    local y, m, d = civil(floor(module.toShort(module.ldateOf(x)) / DAY))
    return nil, y, m, d, select(2, module.splitLtod(x))
end

function module.weekday(x) return (floor(x / DAY) + 4) % 7 end -- 0 is Sunday

-- To and from STRING -----------------------------------------------------

module.text = {}
local text = module.text

function text.BOOL(x) return x and "TRUE" or "FALSE" end
function text.INT(x) return ("%d"):format(x) end

local function real(x, format)
    local str = format:format(x)
    if str:match("^%-?%d+$") then str = str .. ".0" end
    return str
end

function text.REAL(x) return real(x, "%.7g") end
function text.LREAL(x) return real(x, "%.15g") end

function text.TIME(x)
    if x == 0 then return "T#0s" end
    local str = x < 0 and "T#-" or "T#"
    x = math.abs(x)
    for _, unit in ipairs({ { "d", DAY }, { "h", 3600000 }, { "m", 60000 }, { "s", 1000 }, { "ms", 1 } }) do
        local n = floor(x / unit[2])
        if n > 0 then str = str .. ("%d"):format(n) .. unit[1] end
        x = x % unit[2]
    end
    return str
end

local function dateText(x) return ("%04d-%02d-%02d"):format(civil(floor(x / DAY))) end

local function todText(x)
    x = x % DAY
    local str = ("%02d:%02d:%02d"):format(floor(x / 3600000), floor(x / 60000) % 60, floor(x / 1000) % 60)
    if x % 1000 ~= 0 then str = str .. (".%03d"):format(x % 1000) end
    return str
end

function text.DATE(x) return "D#" .. dateText(x) end
function text.TOD(x) return "TOD#" .. todText(x) end
function text.DT(x) return "DT#" .. dateText(x) .. "-" .. todText(x) end

function text.LTIME(x)
    local ns = int64.smod(x, MILLION)
    local str = text.TIME(module.toShort(x))
    ns = math.abs(int64.num(ns))
    if ns ~= 0 then
        if str == "T#0s" then
            str = int64.key(x) < int64.key(int64.zero) and "T#-" or "T#"
        end
        if ns >= 1000 then str = str .. ("%dus"):format(floor(ns / 1000)) end
        if ns % 1000 ~= 0 then str = str .. ("%dns"):format(ns % 1000) end
    end
    return "L" .. str
end

local function longFraction(x)
    local ns = int64.num(module.ltodOf(x)) % 1000000000
    return ns ~= 0 and (".%09d"):format(ns) or ""
end

local function wholeSeconds(x)
    local ms = module.toShort(module.ldateOf(x)) + floor(int64.num(module.ltodOf(x)) / 1000000000) * 1000
    return ms
end

function text.LDATE(x) return "L" .. text.DATE(wholeSeconds(x)) end
function text.LTOD(x) return "L" .. text.TOD(wholeSeconds(x)) .. longFraction(x) end
function text.LDT(x) return "L" .. text.DT(wholeSeconds(x)) .. longFraction(x) end

-- Text that isn't a number becomes 0
function module.number(str)
    str = str:gsub("_", ""):match("^%s*(.-)%s*$")
    local base, digits = str:match("^(%d+)#(%w+)$")
    if base == "2" or base == "8" or base == "16" then return tonumber(digits, tonumber(base)) or 0 end
    if not str:match("^[+-]?%d") then return 0 end
    if str:match("[xX]") then return 0 end
    return tonumber((str:gsub("^%+", ""))) or 0
end

function module.isTrue(str)
    str = str:upper()
    return str == "TRUE" or str == "1"
end

-- Byte order, the PLC stores the lowest byte first
function module.swap(x, bits)
    if bits == 64 then return x:reverse() end
    local result = 0
    for _ = 1, bits / 8 do
        result, x = result * 256 + x % 256, floor(x / 256)
    end
    return result
end

-- References -------------------------------------------------------------
-- A reference is a table and the key of the variable in it, NULL is false.
-- Interface variables are references to the instance they hold

local Reference = {}

function module.ref(container, k) return setmetatable({ o = container, k = k }, Reference) end

function module.self(instance) return module.ref({ instance }, 1) end

-- For variables at an address
function module.refHandle(handle)
    if not getmetatable(handle) then
        setmetatable(handle, {
            __index = function() return handle.get() end,
            __newindex = function(_, _, value) handle.set(value) end,
        })
    end
    return module.ref(handle, "value")
end

function module.get(ref)
    if not ref then fault("used a NULL reference") end
    return ref.o[ref.k]
end

function module.put(ref, value)
    if not ref then fault("used a NULL reference") end
    ref.o[ref.k] = value
end

function module.same(a, b)
    if not a or not b then return a == b end
    local target = a.o[a.k]
    if type(target) == "table" then return target == b.o[b.k] end
    return a.o == b.o and a.k == b.k
end

-- Classes ----------------------------------------------------------------
-- Instances have their class as metatable, so instance:m_NAME() finds the
-- method of the actual class

function module.class(class) class.__index = class end

-- Called on the base class first. names is the class and its interfaces
function module.extend(class, base, names)
    class.is = {}
    for _, name in ipairs(names) do class.is[name] = true end
    if not base then return end
    for name in pairs(base.is) do class.is[name] = true end
    for k, v in pairs(base) do
        if k:sub(1, 2) == "m_" and not class[k] then class[k] = v end
    end
end

-- For ?=, NULL unless the target really is of that class or interface
function module.attempt(ref, name)
    local class = ref and getmetatable(ref.o[ref.k])
    return class and class.is and class.is[name] and ref or false
end

-- Arrays and structures --------------------------------------------------

local function copy(value)
    if type(value) ~= "table" then return value end
    local meta = getmetatable(value)
    if meta == Reference then return value end
    local new = {}
    for k, v in pairs(value) do new[k] = copy(v) end
    if meta and meta.is then setmetatable(new, meta) end
    return new
end
module.copy = copy

-- Copies into the existing table, so references to its parts stay good
function module.assign(target, value)
    for k, v in pairs(value) do
        if type(v) == "table" and getmetatable(v) ~= Reference then
            module.assign(target[k], v)
        else
            target[k] = v
        end
    end
end

-- The part of a value that can be saved
function module.snapshot(value)
    if type(value) == "function" then return nil end
    if type(value) ~= "table" then return value end
    if getmetatable(value) == Reference then return nil end
    local new = {}
    for k, v in pairs(value) do new[k] = module.snapshot(v) end
    return new
end

function module.init(object, values)
    for k, v in pairs(values) do object[k] = v end
    return object
end

-- Structures with AT or OVERLAP are plain bytes, like PLC memory
module.layout = libbit.newArea
module.peek = libbit.get

function module.poke(mem, datatype, byte, bit, value)
    libbit.set(mem, datatype, byte, bit, value)
end

-- For ARRAY[*], which only knows its size while running
function module.vindex(array, i) return module.index(i, array.lo, array.hi) end

function module.bound(array, dim, side)
    for _ = 2, dim do array = type(array) == "table" and array[array.lo] end
    if dim < 1 or type(array) ~= "table" then fault("the array has no dimension " .. dim) end
    return array[side]
end

-- dims is { { first, last }, ... }, values is { { repeats, make }, ... }
function module.array(dims, default, values)
    local item, used = 1, 0

    local function nextValue()
        while values and values[item] and used >= values[item][1] do
            item, used = item + 1, 0
        end
        used = used + 1
        local make = values and values[item] and values[item][2] or default
        return make()
    end

    local function build(depth)
        if depth > #dims then return nextValue() end
        local array = { lo = dims[depth][1], hi = dims[depth][2] }
        for i = dims[depth][1], dims[depth][2] do array[i] = build(depth + 1) end
        return array
    end

    return build(1)
end

-- Puts saved values back where the variable still has the same shape
function module.merge(object, saved)
    for k, v in pairs(saved) do
        if type(v) == type(object[k]) then
            if type(v) == "table" then module.merge(object[k], v) else object[k] = v end
        end
    end
end

-- Function blocks --------------------------------------------------------
-- Upper case fields are the IEC pins, lower case ones are internal

local fb = {}
module.fb = fb

local function block(name, fields, run)
    fb[name] = { new = function() return copy(fields) end, run = run }
end

-- Bistables
block("SR", { S1 = false, R = false, Q1 = false }, function(s)
    s.Q1 = s.S1 or (not s.R and s.Q1)
end)

block("RS", { S = false, R1 = false, Q1 = false }, function(s)
    s.Q1 = not s.R1 and (s.S or s.Q1)
end)

-- Edges. F_TRIG gives one pulse on the first call if CLK starts off, as specified
block("R_TRIG", { CLK = false, Q = false, m = false }, function(s)
    s.Q = s.CLK and not s.m
    s.m = s.CLK
end)

block("F_TRIG", { CLK = false, Q = false, m = false }, function(s)
    s.Q = not s.CLK and not s.m
    s.m = not s.CLK
end)

-- Timers, start is -1 when not timing
local function elapsed(s)
    return math.max(0, math.min(module.now - s.start, s.PT))
end

block("TP", { IN = false, PT = 0, Q = false, ET = 0, start = -1, m = false }, function(s)
    if s.IN and not s.m and s.start < 0 then s.start = module.now end
    s.m = s.IN
    if s.start >= 0 then
        s.ET = elapsed(s)
        s.Q = module.now - s.start < s.PT
        if not s.Q and not s.IN then s.start, s.ET = -1, 0 end
    end
end)

block("TON", { IN = false, PT = 0, Q = false, ET = 0, start = -1 }, function(s)
    if s.IN then
        if s.start < 0 then s.start = module.now end
        s.ET = elapsed(s)
        s.Q = module.now - s.start >= s.PT
    else
        s.start, s.ET, s.Q = -1, 0, false
    end
end)

block("TOF", { IN = false, PT = 0, Q = false, ET = 0, start = -1 }, function(s)
    if s.IN then
        s.start, s.ET, s.Q = -1, 0, true
    elseif s.Q then
        if s.start < 0 then s.start = module.now end
        s.ET = elapsed(s)
        s.Q = module.now - s.start < s.PT
    end
end)

for _, name in ipairs({ "TP", "TON", "TOF" }) do fb[name .. "_TIME"] = fb[name] end

-- LTIME versions run a normal timer inside
local function longTimer(name)
    local timer = fb[name]
    block(name .. "_LTIME", { IN = false, PT = int64.zero, Q = false, ET = int64.zero, timer = timer.new() }, function(s)
        s.timer.IN, s.timer.PT = s.IN, int64.num(s.PT) / 1000000
        timer.run(s.timer)
        s.Q, s.ET = s.timer.Q, int64.from(floor(s.timer.ET * 1000000 + 0.5))
    end)
end
for _, name in ipairs({ "TP", "TON", "TOF" }) do longTimer(name) end

-- 64 bit counters
for suffix, signed in pairs({ _LINT = true, _ULINT = false }) do
    local zero, one = int64.zero, int64.from(1)
    local min, max = signed and int64.MIN or zero, signed and int64.MAX or int64.UMAX
    local key = signed and int64.key or function(x) return x end

    local function up(s)
        if s.CV ~= max then s.CV = int64.add(s.CV, one) end
    end
    local function down(s)
        if s.CV ~= min then s.CV = int64.sub(s.CV, one) end
    end

    block("CTU" .. suffix, { CU = false, R = false, PV = zero, Q = false, CV = zero, u = false }, function(s)
        local edge = s.CU and not s.u
        s.u = s.CU
        if s.R then s.CV = zero elseif edge then up(s) end
        s.Q = key(s.CV) >= key(s.PV)
    end)

    block("CTD" .. suffix, { CD = false, LD = false, PV = zero, Q = false, CV = zero, d = false }, function(s)
        local edge = s.CD and not s.d
        s.d = s.CD
        if s.LD then s.CV = s.PV elseif edge then down(s) end
        s.Q = key(s.CV) <= key(zero)
    end)

    block("CTUD" .. suffix, {
        CU = false, CD = false, R = false, LD = false, PV = zero,
        QU = false, QD = false, CV = zero, u = false, d = false,
    }, function(s)
        local cu, cd = s.CU and not s.u, s.CD and not s.d
        s.u, s.d = s.CU, s.CD
        if s.R then
            s.CV = zero
        elseif s.LD then
            s.CV = s.PV
        elseif cu ~= cd then
            if cu then up(s) else down(s) end
        end
        s.QU = key(s.CV) >= key(s.PV)
        s.QD = key(s.CV) <= key(zero)
    end)
end

-- Counters
for suffix, limits in pairs({
    [""] = { -32768, 32767 },
    _INT = { -32768, 32767 },
    _DINT = { -2147483648, 2147483647 },
    _UDINT = { 0, 4294967295 },
}) do
    local min, max = limits[1], limits[2]

    block("CTU" .. suffix, { CU = false, R = false, PV = 0, Q = false, CV = 0, u = false }, function(s)
        local up = s.CU and not s.u
        s.u = s.CU
        if s.R then
            s.CV = 0
        elseif up and s.CV < max then
            s.CV = s.CV + 1
        end
        s.Q = s.CV >= s.PV
    end)

    block("CTD" .. suffix, { CD = false, LD = false, PV = 0, Q = false, CV = 0, d = false }, function(s)
        local down = s.CD and not s.d
        s.d = s.CD
        if s.LD then
            s.CV = s.PV
        elseif down and s.CV > min then
            s.CV = s.CV - 1
        end
        s.Q = s.CV <= 0
    end)

    block("CTUD" .. suffix, {
        CU = false, CD = false, R = false, LD = false, PV = 0,
        QU = false, QD = false, CV = 0, u = false, d = false,
    }, function(s)
        local up, down = s.CU and not s.u, s.CD and not s.d
        s.u, s.d = s.CU, s.CD
        if s.R then
            s.CV = 0
        elseif s.LD then
            s.CV = s.PV
        elseif up ~= down then
            if up and s.CV < max then s.CV = s.CV + 1 end
            if down and s.CV > min then s.CV = s.CV - 1 end
        end
        s.QU = s.CV >= s.PV
        s.QD = s.CV <= 0
    end)
end

-- Real time clock, counts on from PDT while IN is on
block("RTC", { IN = false, PDT = 0, Q = false, CDT = 0, start = 0, m = false }, function(s)
    if s.IN then
        if not s.m then s.start = module.now - s.PDT end
        s.CDT = module.now - s.start
    end
    s.m, s.Q = s.IN, s.IN
end)

return module
