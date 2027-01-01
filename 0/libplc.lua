-- Finds PLCs and reads and writes what they hold, over Modbus
local int64 = require("libint64")

---@class PLC
---@field unit integer Modbus unit, the PLC's computer ID
---@field name string the computer's label
---@field program string

---@class Tag
---@field unit integer
---@field name string
---@field type string
---@field addr string
---@field table "coil"|"discrete"|"input"|"holding"
---@field address integer
---@field count integer
---@field owner string "io.csv", or what declares it in the ST program
---@field comment string

local module = {}

local PORT, REPLY_PORT = 502, 1502
local LAST_UNIT = 247
local FILE_RECORDS = 10000
local READ = 120 -- registers per request

local transaction = math.random(0, 65535)

-- Requests go out on every wired modem, or on the wireless ones if that's all there is.
-- A wireless one next to a wired one is there for the HMIs
local function send(modems, unit, pdu)
    transaction = (transaction + 1) % 65536
    local frame = string.pack(">I2I2I2B", transaction, 0, #pdu + 1, unit) .. pdu
    for _, modem in ipairs(modems) do modem.transmit(PORT, REPLY_PORT, frame) end
    return transaction
end

local function openModems()
    local modems = { peripheral.find("modem", function(_, modem) return not modem.isWireless() end) }
    if #modems == 0 then modems = { peripheral.find("modem") } end
    if #modems == 0 then error("No modem", 0) end
    for _, modem in ipairs(modems) do modem.open(REPLY_PORT) end
    return modems
end

-- Calls got(transaction, unit, pdu) for each answer until it returns true or time runs out
local function listen(seconds, got)
    local timer = os.startTimer(seconds)
    while true do
        local event, id, channel, _, frame = os.pullEvent()
        if event == "timer" and id == timer then return false end
        if event == "modem_message" and channel == REPLY_PORT and type(frame) == "string" and #frame >= 9 then
            if got(string.unpack(">I2", frame), frame:byte(7), frame:sub(8)) then
                os.cancelTimer(timer)
                return true
            end
        end
    end
end

-- Sends a request (function code and data) and returns the answer
function module.request(unit, pdu)
    local modems = openModems()
    for _ = 1, 3 do
        local id, answer = send(modems, unit, pdu), nil
        listen(1, function(gotId, gotUnit, gotPdu)
            if gotId == id and gotUnit == unit and gotPdu:byte(1) % 0x80 == pdu:byte(1) then answer = gotPdu end
            return answer
        end)
        if answer then
            if answer:byte(1) >= 0x80 then
                error(("PLC %d refused function %d, code %d"):format(unit, pdu:byte(1), answer:byte(2)), 0)
            end
            return answer
        end
    end
    error("No answer from PLC " .. unit, 0)
end

-- Every PLC on the network
---@return PLC[]
function module.find()
    local modems = openModems()
    local sent, found = {}, {}

    local function got(id, unit, pdu)
        if sent[id] ~= unit or found[unit] then return end
        local plc = { unit = unit, name = "PLC " .. unit, program = "" }
        if pdu:byte(1) == 0x2B then
            local pos = 8
            for _ = 1, pdu:byte(7) do
                local object, size = pdu:byte(pos, pos + 1)
                local text = pdu:sub(pos + 2, pos + 1 + size)
                if object == 4 then plc.name = text elseif object == 6 then plc.program = text end
                pos = pos + 2 + size
            end
        end
        found[unit] = plc
    end

    -- A computer can only queue 256 events, so not all at once
    for first = 1, LAST_UNIT, 50 do
        for unit = first, math.min(first + 49, LAST_UNIT) do
            sent[send(modems, unit, "\x2B\x0E\x02\x00")] = unit
        end
        listen(0.1, got)
    end
    listen(0.5, got)

    local plcs = {}
    for unit = 1, LAST_UNIT do plcs[#plcs + 1] = found[unit] end
    return plcs
end

local function readRecords(unit, record, count)
    local file = math.floor(record / FILE_RECORDS) + 1
    local answer = module.request(unit, string.pack(">BBBI2I2I2", 0x14, 7, 6, file, record % FILE_RECORDS, count))
    return answer:sub(5)
end

-- Every tag in a PLC
---@param unit integer
---@return Tag[]
function module.tags(unit)
    local size = string.unpack(">I4", readRecords(unit, 0, 2))
    local parts, record, last = {}, 2, 2 + math.ceil(size / 2)
    while record < last do
        local count = math.min(READ, last - record, FILE_RECORDS - record % FILE_RECORDS)
        parts[#parts + 1] = readRecords(unit, record, count)
        record = record + count
    end

    local tags = {}
    for line in table.concat(parts):sub(1, size):gmatch("[^\n]+") do
        local f = {}
        for field in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = field end
        tags[#tags + 1] = {
            unit = unit, name = f[1], type = f[2], addr = f[3], table = f[4],
            address = tonumber(f[5]), count = tonumber(f[6]), owner = f[7], comment = f[8],
        }
    end
    return tags
end

-- Values -----------------------------------------------------------------

local FORMAT = {
    SINT = ">i1", USINT = ">I1", BYTE = ">I1",
    INT = ">i2", UINT = ">I2", WORD = ">I2",
    DINT = ">i4", UDINT = ">I4", DWORD = ">I4", TIME = ">i4",
    REAL = ">f", LREAL = ">d",
}
local LONG_SIGNED = { LINT = true, LTIME = true, ULINT = false, LWORD = false }
local EXACT = 2 ^ 53 -- whole numbers past this don't fit in a Lua number

-- data has the highest byte first
local function decode(datatype, data)
    if FORMAT[datatype] then return (string.unpack(FORMAT[datatype], data)) end

    local signed = LONG_SIGNED[datatype]
    if signed == nil then return data end -- CHAR and WCHAR
    local value = signed and int64.num(data) or int64.unum(data)
    if math.abs(value) < EXACT then return value end
    return signed and int64.text(data) or int64.utext(data)
end

local function encode(tag, value)
    local function bad() error(("%s is %s and can't be %s"):format(tag.name, tag.type, tostring(value)), 0) end

    local signed = LONG_SIGNED[tag.type]
    if signed ~= nil then
        local text = value
        if type(value) == "number" then
            if value % 1 ~= 0 or math.abs(value) > EXACT then bad() end
            text = ("%.0f"):format(value)
        end
        if type(text) ~= "string" or not text:match("^%-?%d+$") then bad() end
        text = text:gsub("^(%-?)0+(%d)", "%1%2"):gsub("^%-0$", "0")
        local data = int64.parse(text, signed)
        if (signed and int64.text(data) or int64.utext(data)) ~= text then bad() end
        return data
    end

    local format = FORMAT[tag.type]
    if not format then
        if type(value) ~= "string" or #value ~= (tag.type == "CHAR" and 1 or 2) then bad() end
        return value
    end
    if type(value) ~= "number" or value ~= value or math.abs(value) == math.huge then bad() end
    local letter, size = format:match("([iI])(%d)")
    if letter then
        local span = 256 ^ tonumber(size)
        local min = letter == "i" and -span / 2 or 0
        if value % 1 ~= 0 or value < min or value >= min + span then bad() end
    end
    return string.pack(format, value)
end

-- Registers are sent low word first
local function swapWords(data)
    local words = {}
    for i = #data - 1, 1, -2 do words[#words + 1] = data:sub(i, i + 1) end
    return table.concat(words)
end

local READ_FUNCTION = { coil = 1, discrete = 2, holding = 3, input = 4 }
local MAX_COUNT = { coil = 2000, discrete = 2000, holding = 125, input = 125 }
local AT_ONCE = 16 -- requests, a computer can only queue 256 events
local MAX_GAP = 16 -- reads over small gaps between tags instead of asking twice

local function readGroup(group)
    local first = group[1].tag
    local data = module.request(first.unit, string.pack(">BI2I2", READ_FUNCTION[first.table],
        group.from, group.to - group.from)):sub(3)

    for _, entry in ipairs(group) do
        local tag = entry.tag
        local offset = tag.address - group.from
        if first.table == "holding" or first.table == "input" then
            entry.value = decode(tag.type, swapWords(data:sub(offset * 2 + 1, (offset + tag.count) * 2)))
        else
            local byte = 0
            for i = 0, tag.count - 1 do
                local bit = offset + i
                byte = byte + bit32.extract(data:byte(math.floor(bit / 8) + 1), bit % 8) * 2 ^ i
            end
            if tag.type == "BOOL" then entry.value = byte == 1 else entry.value = decode(tag.type, string.char(byte)) end
        end
    end
end

-- Values of many tags, in the same order. Much quicker than one at a time.
-- 64 bit integers past 2^53 come back as text, like "9007199254740993"
---@param tags Tag[]
---@return (boolean|number|string)[]
function module.readAll(tags)
    local entries, sorted = {}, {}
    for i, tag in ipairs(tags) do
        entries[i] = { tag = tag }
        sorted[i] = entries[i]
    end
    table.sort(sorted, function(a, b)
        a, b = a.tag, b.tag
        if a.unit ~= b.unit then return a.unit < b.unit end
        if a.table ~= b.table then return a.table < b.table end
        return a.address < b.address
    end)

    local group
    local groups = {}
    for _, entry in ipairs(sorted) do
        local tag = entry.tag
        local last = tag.address + tag.count
        if group and group[1].tag.unit == tag.unit and group[1].tag.table == tag.table
            and tag.address <= group.to + MAX_GAP and last - group.from <= MAX_COUNT[tag.table] then
            group[#group + 1] = entry
            group.to = math.max(group.to, last)
        else
            group = { entry, from = tag.address, to = last }
            groups[#groups + 1] = group
        end
    end

    for first = 1, #groups, AT_ONCE do
        local reads, problem = {}, nil
        for i = first, math.min(first + AT_ONCE - 1, #groups) do
            reads[#reads + 1] = function()
                local ok, reason = pcall(readGroup, groups[i])
                if not ok then problem = reason end
            end
        end
        parallel.waitForAll(table.unpack(reads))
        if problem then error(problem, 0) end
    end

    local values = {}
    for i, entry in ipairs(entries) do values[i] = entry.value end
    return values
end

---@param tag Tag
---@return boolean|number|string
function module.read(tag)
    return module.readAll({ tag })[1]
end

-- The program sets its outputs on every scan, so write to %M tags to command it
---@param tag Tag
---@param value boolean|number|string
function module.write(tag, value)
    if tag.table ~= "coil" and tag.table ~= "holding" then error(tag.name .. " is an input, it can't be written", 0) end

    if tag.type == "BOOL" then
        if type(value) ~= "boolean" then error(tag.name .. " is BOOL and needs true or false", 0) end
        module.request(tag.unit, string.pack(">BI2I2", 5, tag.address, value and 0xFF00 or 0))
        return
    end

    local data = encode(tag, value)
    if tag.table == "coil" then
        module.request(tag.unit, string.pack(">BI2I2B", 15, tag.address, 8, 1) .. data)
    else
        module.request(tag.unit, string.pack(">BI2I2B", 16, tag.address, tag.count, #data) .. swapWords(data))
    end
end

return module
