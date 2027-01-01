-- Structured Text conditions over PLC tags, like Reverse = TRUE AND RunningRPM > 5
-- Tags go by their name, or PLC1_Reverse if more than one PLC has it
local libst = require("libst")
local libiec = require("libiec")
local libplc = require("libplc")
local int64 = require("libint64")

local module = {}

local RESULT = "CONDITION_RESULT"
local KEYWORDS = { AND = true, OR = true, XOR = true, NOT = true, MOD = true, TRUE = true, FALSE = true }
local LONG_SIGNED = { LINT = true, LTIME = true, ULINT = false, LWORD = false }

-- Array elements and structure fields become names too, Bits[1] is Bits_1
local function identifier(name)
    return (name:gsub("[^%w]+", "_"):gsub("^_", ""):gsub("_$", ""))
end

-- Every name the tags can go by, { [upper case name] = { tag, ... } }
---@param tags Tag[]
function module.names(tags)
    local names = {}
    local function add(name, tag)
        name = name:upper()
        names[name] = names[name] or {}
        table.insert(names[name], tag)
    end

    for _, tag in ipairs(tags) do
        local name = identifier(tag.name)
        local plc = "PLC" .. tag.unit .. "_"
        add(name, tag)
        add(plc .. name, tag)
        if tag.owner ~= "io.csv" then -- two programs can use the same name
            local owner = identifier(tag.owner) .. "_"
            add(owner .. name, tag)
            add(plc .. owner .. name, tag)
        end
    end
    return names
end

-- The tag with this name, or nil and why not
function module.find(name, names)
    local found = names[identifier(name):upper()]
    if not found then return nil, "There is no tag called " .. name end
    if #found == 1 then return found[1] end
    local tag = found[1]
    local full = names["PLC" .. tag.unit .. "_" .. identifier(name):upper()]
    return nil, ("%s isn't unique, use %s"):format(name,
        full and #full == 1 and "PLC" .. tag.unit .. "_" .. name or identifier(tag.owner) .. "_" .. name)
end

-- The shortest name that only this tag has
function module.nameOf(tag, names)
    local name, plc = identifier(tag.name), "PLC" .. tag.unit .. "_"
    local owner = identifier(tag.owner) .. "_"
    for _, try in ipairs({ name, plc .. name, owner .. name, plc .. owner .. name }) do
        local found = names[try:upper()]
        if found and #found == 1 and found[1] == tag then return try end
    end
    return plc .. name
end

-- Splits text into { kind, text, start }, in order and without the spaces
local function split(text)
    local parts, pos = {}, 1
    local function take(kind, pattern)
        local first, last = text:find("^" .. pattern, pos)
        if not first then return false end
        parts[#parts + 1] = { kind = kind, text = text:sub(first, last), start = first }
        pos = last + 1
        return true
    end

    while pos <= #text do
        local space = text:match("^%s+", pos)
        if space then
            pos = pos + #space
        elseif not (take("comment", "%(%*.-%*%)") or take("comment", "%(%*.*") or take("comment", "/%*.-%*/")
            or take("comment", "/%*.*") or take("comment", "//[^\n]*")
            or take("literal", "'[^'\n]*'?") or take("literal", '"[^"\n]*"?')
            or take("literal", "[%w_]+#[%w_%.%-:+#]*") -- T#5s, 16#FF
            or take("literal", "%d[%d_]*%.%d[%d_]*[eE][+-]?%d+") or take("literal", "%d[%d_]*%.%d[%d_]*")
            or take("literal", "%d[%w_]*") or take("address", "%%[%w%.]*") or take("name", "[%a_][%w_]*")) then
            take("symbol", ".")
        end
    end

    for i, part in ipairs(parts) do
        if part.kind == "name" then
            if KEYWORDS[part.text:upper()] then
                part.kind = "keyword"
            elseif parts[i + 1] and parts[i + 1].text == "(" then
                part.kind = "function"
            end
        end
    end
    return parts
end

-- Coloring for an editor: split() with names marked "tag" or "unknown"
function module.highlight(text, names)
    local parts = split(text)
    for _, part in ipairs(parts) do
        if part.kind == "name" then part.kind = names[part.text:upper()] and "tag" or "unknown" end
    end
    return parts
end

-- Returns { tags = the ones it uses, evaluate = function(values) }, values being
-- what libplc.readAll(tags) gives. If the condition is wrong, nil and why
function module.compile(text, names)
    text = text:gsub("%s*;%s*$", "")
    if not text:find("%S") then return nil, "Type a condition" end

    local used, tags, declared = {}, {}, {}
    for _, part in ipairs(split(text)) do
        local name = part.text:upper()
        if part.kind == "address" then return nil, "Use tag names, not " .. part.text end
        if part.kind == "name" and names[name] and not used[name] then
            local tag, problem = module.find(part.text, names)
            if not tag then return nil, problem end
            tags[#tags + 1] = tag
            used[name] = #tags
            declared[#declared + 1] = name .. ":" .. tag.type .. ";"
        end
    end

    -- On its own lines, so the compiler's line numbers only need one taken off
    local program = ("PROGRAM CONDITION_PROGRAM VAR_EXTERNAL %s %s:BOOL; END_VAR %s := (\n%s\n); END_PROGRAM")
        :format(table.concat(declared, " "), RESULT, RESULT, text)
    local ok, code = pcall(libst.compile, program, "condition")
    if not ok then
        if type(code) ~= "table" or not code.st then error(code, 0) end
        local _, lines = text:gsub("\n", "")
        if code.line - 1 > lines + 1 then return nil, "The condition isn't finished" end
        return nil, ("%d:%d: %s"):format(code.line - 1, code.col, code.message)
    end
    if #tags == 0 then return nil, "The condition doesn't use any tags" end

    local current, result
    local plc = {}
    function plc.tag(name, datatype)
        if name == RESULT then
            return { get = function() return result end, set = function(value) result = value end }
        end
        local index, signed = used[name], LONG_SIGNED[datatype]
        return {
            get = function()
                local value = current[index]
                if signed == nil then return value end
                return type(value) == "number" and int64.from(value) or int64.parse(value, signed)
            end,
            set = function() error("a condition can't change tags", 0) end,
        }
    end

    local routine = assert(load(code, "=condition", "t", _ENV))(libiec, plc)
    return {
        tags = tags,
        evaluate = function(values)
            current = values
            libiec.beginScan(math.floor(os.clock() * 1000))
            routine.tasks[1].run()
            return result
        end,
    }
end

-- Evaluates a compiled condition right now. Gives the result and the values it used
function module.test(condition)
    local values = libplc.readAll(condition.tags)
    return condition.evaluate(values), values
end

return module
