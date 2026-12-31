-- IEC 61131-3 Structured Text compiler, makes routine.lua for the PLC
-- Usage: st <file.st> [output]

local int64 = require("libint64")

local source -- file name, for messages

local function fail(pos, message)
    error({ st = true, line = pos.line, col = pos.col, message = message }, 0)
end

local warnings = {}
local function warnAt(pos, message)
    warnings[#warnings + 1] = ("%s:%d:%d: %s"):format(source, pos.line, pos.col, message)
end

local function set(str)
    local result = {}
    for word in str:gmatch("%S+") do result[word] = true end
    return result
end

---------------------------------------------------------------------------
-- Constant integers
---------------------------------------------------------------------------
-- A plain number while that is exact, otherwise a Big: a sign and 64 bits

local Big = {}
local EXACT = int64.from(2 ^ 53)

local function wholeNumber(negative, bits)
    if bits <= EXACT then
        local v = int64.unum(bits)
        return negative and v ~= 0 and -v or v
    end
    return setmetatable({ negative = negative, bits = bits }, Big)
end

local function signAndBits(v)
    if type(v) == "table" then return v.negative, v.bits end
    return v < 0, int64.from(math.abs(v))
end

local function compareWhole(a, b)
    local aNegative, aBits = signAndBits(a)
    local bNegative, bBits = signAndBits(b)
    if aNegative ~= bNegative then return aNegative and -1 or 1 end
    if aBits == bBits then return 0 end
    return (aBits < bBits) ~= aNegative and -1 or 1
end

Big.__eq = function(a, b) return compareWhole(a, b) == 0 end
Big.__lt = function(a, b) return compareWhole(a, b) < 0 end
Big.__le = function(a, b) return compareWhole(a, b) <= 0 end
Big.__tostring = function(a) return (a.negative and "-" or "") .. int64.utext(a.bits) end

local function negate(v)
    if type(v) == "table" then return wholeNumber(not v.negative, v.bits) end
    return v == 0 and 0 or -v
end

local function toNumber(v)
    if type(v) ~= "table" then return v end
    local number = int64.unum(v.bits)
    return v.negative and -number or number
end

-- Exact + - * / MOD, nil if the result needs more than 64 bits
local function wholeMath(op, a, b)
    local aNegative, x = signAndBits(a)
    if op == "-" then b = negate(b) end
    local bNegative, y = signAndBits(b)

    if op == "+" or op == "-" then
        if aNegative == bNegative then
            local sum = int64.add(x, y)
            if sum < x then return nil end
            return wholeNumber(aNegative, sum)
        elseif x < y then
            return wholeNumber(bNegative, int64.sub(y, x))
        end
        return wholeNumber(aNegative, int64.sub(x, y))
    elseif op == "*" then
        local product = int64.mul(x, y)
        if y ~= int64.zero and int64.udiv(product, y) ~= x then return nil end
        return wholeNumber(aNegative ~= bNegative, product)
    elseif op == "/" then
        return wholeNumber(aNegative ~= bNegative, int64.udiv(x, y))
    end
    return wholeNumber(aNegative, int64.umod(x, y))
end

---------------------------------------------------------------------------
-- Types
---------------------------------------------------------------------------
-- Types marked wide are 64 bit values from libint64 in the generated code

local ELEMENTARY = {
    BOOL = { k = "bit", bits = 1 },
    BYTE = { k = "bit", bits = 8 },
    WORD = { k = "bit", bits = 16 },
    DWORD = { k = "bit", bits = 32 },
    LWORD = { k = "bit", bits = 64, wide = true },
    REAL = { k = "real", bits = 32 },
    LREAL = { k = "real", bits = 64 },
    LINT = { k = "int", bits = 64, wide = true, signed = true, min = wholeNumber(true, int64.MIN), max = wholeNumber(false, int64.MAX) },
    ULINT = { k = "int", bits = 64, wide = true, min = 0, max = wholeNumber(false, int64.UMAX) },
    TIME = { k = "time", bits = 32 },
    DATE = { k = "date" },
    TOD = { k = "tod" },
    DT = { k = "dt" },
    LTIME = { k = "ltime", bits = 64, wide = true, signed = true },
    LDATE = { k = "ldate", wide = true, signed = true },
    LTOD = { k = "ltod", wide = true, signed = true },
    LDT = { k = "ldt", wide = true, signed = true },
    STRING = { k = "string", len = 80, size = 1 },
    WSTRING = { k = "wstring", len = 80, size = 2 },
    CHAR = { k = "char", bits = 8, size = 1 },
    WCHAR = { k = "wchar", bits = 16, size = 2 },
}
for name, bits in pairs({ SINT = 8, INT = 16, DINT = 32 }) do
    ELEMENTARY[name] = { k = "int", bits = bits, signed = true, min = -2 ^ (bits - 1), max = 2 ^ (bits - 1) - 1 }
    ELEMENTARY["U" .. name] = { k = "int", bits = bits, min = 0, max = 2 ^ bits - 1 }
end
for name, t in pairs(ELEMENTARY) do t.name = name end
ELEMENTARY.TIME_OF_DAY = ELEMENTARY.TOD
ELEMENTARY.DATE_AND_TIME = ELEMENTARY.DT
ELEMENTARY.LTIME_OF_DAY = ELEMENTARY.LTOD
ELEMENTARY.LDATE_AND_TIME = ELEMENTARY.LDT

local BOOL, INT, DINT, UDINT, LINT, ULINT, REAL, LREAL, TIME, LTIME, STRING =
    ELEMENTARY.BOOL, ELEMENTARY.INT, ELEMENTARY.DINT, ELEMENTARY.UDINT, ELEMENTARY.LINT, ELEMENTARY.ULINT,
    ELEMENTARY.REAL, ELEMENTARY.LREAL, ELEMENTARY.TIME, ELEMENTARY.LTIME, ELEMENTARY.STRING
local DATE, TOD, DT = ELEMENTARY.DATE, ELEMENTARY.TOD, ELEMENTARY.DT

-- Each of these fits in its long version
local LONG = { time = LTIME, date = ELEMENTARY.LDATE, tod = ELEMENTARY.LTOD, dt = ELEMENTARY.LDT }
local IS_LONG = { ltime = "time", ldate = "date", ltod = "tod", ldt = "dt" }

-- Untyped literals, these take on whatever type they are used with
local ANYINT = { k = "anyint", name = "integer literal" }
local ANYREAL = { k = "anyreal", name = "real literal" }
-- Strings without a length limit, for results of string functions
local ANYSTRING = { k = "string", name = "STRING", len = math.huge, size = 1 }
local ANYWSTRING = { k = "wstring", name = "WSTRING", len = math.huge, size = 2 }
local NULL = { k = "null", name = "NULL" }

local function base(t)
    while t.k == "sub" do t = t.base end
    return t
end

local function isNumber(t)
    local k = base(t).k
    return k == "int" or k == "real" or k == "anyint" or k == "anyreal"
end

local function isInt(t)
    local k = base(t).k
    return k == "int" or k == "anyint"
end

local function isLiteral(t) return t.k == "anyint" or t.k == "anyreal" end
local function isAggregate(t) return t.k == "array" or t.k == "struct" end
local function isString(t) return t.k == "string" or t.k == "wstring" end
local function isInstance(t) return t.k == "fb" or t.k == "class" end

---------------------------------------------------------------------------
-- Lexer
---------------------------------------------------------------------------

-- In a block of their own, Lua only allows 200 local variables at once
local parse, node, qualifiedName

do

local KEYWORDS = set([[
    ABSTRACT CLASS END_CLASS END_INTERFACE END_METHOD END_NAMESPACE EXTENDS FINAL IMPLEMENTS INTERFACE INTERNAL
    METHOD NAMESPACE NULL OVERLAP OVERRIDE PRIVATE PROTECTED PUBLIC REF REF_TO SUPER THIS USING
    AND ARRAY AT BY CASE CONFIGURATION CONSTANT CONTINUE DO ELSE ELSIF END_CASE END_CONFIGURATION
    END_FOR END_FUNCTION END_FUNCTION_BLOCK END_IF END_PROGRAM END_REPEAT END_RESOURCE END_STRUCT
    END_TYPE END_VAR END_WHILE EXIT FALSE FOR FUNCTION FUNCTION_BLOCK F_EDGE IF MOD NON_RETAIN NOT OF
    ON OR PROGRAM REPEAT RESOURCE RETAIN RETURN R_EDGE STRUCT TASK THEN TO TRUE TYPE UNTIL VAR
    VAR_ACCESS VAR_CONFIG VAR_EXTERNAL VAR_GLOBAL VAR_INPUT VAR_IN_OUT VAR_OUTPUT VAR_TEMP WHILE WITH XOR
]])

local TIME_PREFIX = {
    T = "TIME", TIME = "TIME", D = "DATE", DATE = "DATE", TOD = "TOD", TIME_OF_DAY = "TOD",
    DT = "DT", DATE_AND_TIME = "DT",
    LT = "LTIME", LTIME = "LTIME", LD = "LDATE", LDATE = "LDATE", LTOD = "LTOD", LTIME_OF_DAY = "LTOD",
    LDT = "LDT", LDATE_AND_TIME = "LDT",
}

local ESCAPES = { ["$"] = "$", ["'"] = "'", ['"'] = '"', L = "\n", N = "\n", P = "\f", R = "\r", T = "\t" }

local OPERATORS = { ":=", "=>", "<=", ">=", "<>", "**", "..", "?=" }

local function daysFromCivil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local doy = math.floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
    return era * 146097 + yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy - 719468
end

-- All of these give nanoseconds
local function parseDuration(text)
    local sign, rest = text:match("^([+-]?)(.*)$")
    rest = rest:lower()
    local UNITS = { { "d", 864e11 }, { "h", 36e11 }, { "m", 6e10 }, { "s", 1e9 }, { "ms", 1e6 }, { "us", 1e3 }, { "ns", 1 } }
    local total, lastUnit, last = 0, 0, false
    while rest ~= "" do
        local number, unit, after = rest:match("^(%d[%d_]*%.?%d*)(%a+)_?(.*)$")
        if not number or last or number:find("__", 1, true) or number:match("[_.]$") then return nil end
        local whole, fraction = number:gsub("_", ""):match("^(%d+)%.?(%d*)$")
        if not whole then return nil end
        last = fraction ~= "" -- only the last part may have one
        local found
        for i, u in ipairs(UNITS) do
            if u[1] == unit then found = i end
        end
        if not found or found <= lastUnit then return nil end
        lastUnit = found

        local size, bits = UNITS[found][2], int64.digits(whole, 10)
        local part = bits and wholeMath("*", wholeNumber(false, bits), size)
        if last and part then
            part = wholeMath("+", part, math.floor(tonumber("0." .. fraction) * size + 0.5))
        end
        total = part and wholeMath("+", total, part)
        if not total then return nil end
        rest = after
    end
    if lastUnit == 0 then return nil end
    return sign == "-" and negate(total) or total
end

local function parseDate(text)
    local y, m, d = text:match("^(%d+)%-(%d%d?)%-(%d%d?)$")
    if not y then return nil end
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    local lengths = { 31, (y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)) and 29 or 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    if m < 1 or m > 12 or d < 1 or d > lengths[m] then return nil end
    return wholeMath("*", daysFromCivil(y, m, d), 864e11)
end

local function parseTod(text)
    local h, m, s = text:match("^(%d%d?):(%d%d?):(%d%d?%.?%d*)$")
    if not h then return nil end
    h, m, s = tonumber(h), tonumber(m), tonumber(s)
    if h > 23 or m > 59 or s >= 60 then return nil end
    return ((h * 60 + m) * 60 + math.floor(s)) * 1e9 + math.floor(s % 1 * 1e9 + 0.5)
end

local function parseDt(text)
    local date, tod = text:match("^(%d+%-%d+%-%d+)%-(.+)$")
    date, tod = date and parseDate(date), tod and parseTod(tod)
    return date and tod and wholeMath("+", date, tod)
end

local function lex(text)
    local tokens = {}
    local i, line, lineStart = 1, 1, 1

    local function here() return { line = line, col = i - lineStart + 1 } end

    local function add(kind, value, length)
        local token = here()
        token.k, token.v = kind, value
        tokens[#tokens + 1] = token
        i = i + length
        return token
    end

    -- Moves past text that may contain newlines
    local function skipTo(stop)
        while true do
            local newline = text:find("\n", i, true)
            if not newline or newline >= stop then break end
            line, lineStart, i = line + 1, newline + 1, newline + 1
        end
        i = stop
    end

    local function comment(open, close)
        local start, depth, pos = here(), 1, i + 2
        while depth > 0 do
            local nextOpen, nextClose = text:find(open, pos, true), text:find(close, pos, true)
            if not nextClose then fail(start, "comment is never closed") end
            if nextOpen and nextOpen < nextClose then
                depth, pos = depth + 1, nextOpen + 2
            else
                depth, pos = depth - 1, nextClose + 2
            end
        end
        skipTo(pos)
    end

    local function digits(str)
        if str:find("__", 1, true) or str:sub(-1) == "_" then fail(here(), "misplaced _ in " .. str) end
        return (str:gsub("_", ""))
    end

    while i <= #text do
        local c, two = text:sub(i, i), text:sub(i, i + 1)
        local previous = tokens[#tokens]

        if c == "\n" then
            i = i + 1
            line, lineStart = line + 1, i
        elseif c:match("%s") then
            i = i + 1
        elseif two == "(*" then
            comment("(*", "*)")
        elseif two == "/*" then
            comment("/*", "*/")
        elseif two == "//" then
            i = text:find("\n", i, true) or #text + 1
        elseif c == "{" then
            local close = text:find("}", i, true)
            if not close then fail(here(), "pragma is never closed") end
            skipTo(close + 1)
        elseif c:match("[%a_]") then
            local word = text:match("^[%w_]+", i)
            local upper = word:upper()
            if word:find("__", 1, true) or (word:sub(-1) == "_") then
                fail(here(), "misplaced _ in " .. word)
            end

            if text:sub(i + #word, i + #word) == "#" and TIME_PREFIX[upper] then
                local type = ELEMENTARY[TIME_PREFIX[upper]]
                local kind = type.name:gsub("^L", "")
                local start = i + #word + 1
                local value, body
                if kind == "TIME" then
                    body = text:match("^[+-]?[%w_]+%.?[%w_]*", start) or ""
                    value = parseDuration(body)
                elseif kind == "DATE" then
                    body = text:match("^[%d%-]+", start) or ""
                    value = parseDate(body)
                elseif kind == "TOD" then
                    body = text:match("^[%d:]+%.?%d*", start) or ""
                    value = parseTod(body)
                else
                    body = text:match("^[%d:%-]+%.?%d*", start) or ""
                    value = parseDt(body)
                end
                if value and not type.wide then
                    value = toNumber(value) / 1000000
                    value = value < 0 and -math.floor(-value + 0.5) or math.floor(value + 0.5) -- resolution is 1 ms
                end
                if not value or (type.wide and (value < LINT.min or value > LINT.max)) then
                    value = nil
                end
                if not value then fail(here(), "bad " .. type.name .. " literal " .. word .. "#" .. body) end
                add("value", value, #word + 1 + #body).type = type
            else
                local token = add("id", upper, #word)
                token.text = word
                if KEYWORDS[upper] then token.k = "key" end
            end
        elseif c:match("%d") then
            local base16, body = text:match("^(%d+)#([%w_]+)", i)
            if base16 then
                local n = tonumber(base16)
                if n ~= 2 and n ~= 8 and n ~= 16 then fail(here(), "number base must be 2, 8 or 16") end
                local value = int64.digits(digits(body), n)
                if not value then fail(here(), "bad number " .. base16 .. "#" .. body) end
                add("int", wholeNumber(false, value), #base16 + 1 + #body)
            else
                local whole = text:match("^[%d_]+", i)
                local fraction = text:match("^%.%d[%d_]*", i + #whole) or ""
                local exponent = text:match("^[eE][+-]?%d+", i + #whole + #fraction) or ""
                local literal = whole .. fraction .. exponent
                if text:match("^[%a_]", i + #literal) then fail(here(), "bad number") end
                if #literal > #whole then
                    add("real", tonumber(digits(whole) .. digits(fraction) .. exponent), #literal)
                else
                    local value = int64.digits(digits(whole), 10)
                    if not value then fail(here(), whole .. " needs more than 64 bits") end
                    add("int", wholeNumber(false, value), #literal)
                end
            end
        elseif c == "%" then
            if previous and previous.v == "." and previous.k == "op" then
                local size, n = text:match("^%%([XBWDxbwd])(%d+)", i)
                if not size then fail(here(), "bad partial access") end
                add("part", tonumber(n), #n + 2).size = size:upper()
            elseif text:match("^%%[XBWDLxbwdl]%d", i) then
                local relative = text:match("^%%(%a%d+%.?%d*)", i) -- inside a STRUCT
                add("rel", relative:upper(), #relative + 1)
            else
                local area, size, body = text:match("^%%([IQMiqm])([XBWDLxbwdl]?)([%d%.%*]+)", i)
                if not area then fail(here(), "bad address") end
                -- "%MW0.%X3" is a part of %MW0
                if body:sub(-1) == "." then body = body:sub(1, -2) end
                local raw = "%" .. area .. size .. body
                area, size = area:upper(), size:upper()
                if body == "*" then
                    size = "*" -- placed later by VAR_CONFIG
                elseif size == "" then
                    size = "X"
                end
                if size == "X" and not body:match("^%d+%.[0-7]$") then
                    fail(here(), raw .. " should look like %" .. area .. "X0.0")
                elseif size ~= "X" and size ~= "*" and not body:match("^%d+$") then
                    fail(here(), raw .. " should look like %" .. area .. size .. "0")
                end
                -- Same spelling for the same address
                body = body:gsub("%d+", function(n) return ("%d"):format(tonumber(n)) end)
                local token = add("dir", "%" .. area .. (size == "*" and "" or size) .. body, #raw)
                token.area, token.size = area, size
            end
        elseif c == "'" or c == '"' then
            local wide = c == '"'
            local start, pos, chars = here(), i + 1, {}

            local function put(code)
                if not wide then
                    chars[#chars + 1] = string.char(code)
                elseif code < 65536 then
                    chars[#chars + 1] = string.pack(">I2", code)
                else -- a surrogate pair
                    code = code - 65536
                    chars[#chars + 1] = string.pack(">I2I2", 0xD800 + math.floor(code / 1024), 0xDC00 + code % 1024)
                end
            end

            while true do
                local ch = text:sub(pos, pos)
                if ch == "" or ch == "\n" then fail(start, "string is never closed") end
                if ch == c then break end
                if ch == "$" then
                    local hex = text:match(wide and "^%x%x%x%x" or "^%x%x", pos + 1)
                    local escape = ESCAPES[text:sub(pos + 1, pos + 1):upper()]
                    if hex then
                        put(tonumber(hex, 16))
                        pos = pos + 1 + #hex
                    elseif escape then
                        put(escape:byte())
                        pos = pos + 2
                    else
                        fail(start, "bad $ escape in string")
                    end
                elseif wide and ch:byte() >= 0xC2 then
                    local sequence = text:match("^[\xC2-\xF4][\x80-\xBF]+", pos)
                    if not sequence then fail(start, "string isn't valid UTF-8") end
                    local first, count = sequence:byte(), ch:byte() >= 0xF0 and 4 or ch:byte() >= 0xE0 and 3 or 2
                    if #sequence < count then fail(start, "string isn't valid UTF-8") end
                    local code = first % 2 ^ (7 - count)
                    for n = 2, count do code = code * 64 + sequence:byte(n) % 64 end
                    put(code)
                    pos = pos + count
                else
                    put(ch:byte())
                    pos = pos + 1
                end
            end
            add("str", table.concat(chars), pos + 1 - i).wide = wide
        else
            local op
            for _, candidate in ipairs(OPERATORS) do
                if two == candidate then op = two end
            end
            if not op and c:match("[%(%)%[%],;:%.%+%-%*/&=<>#%^]") then op = c end
            if not op then fail(here(), "unexpected character " .. c) end
            add("op", op, #op)
        end
    end

    add("eof", "end of file", 0)
    return tokens
end

---------------------------------------------------------------------------
-- Parser
---------------------------------------------------------------------------

local tokens, cursor

local function peek(offset) return tokens[math.min(cursor + (offset or 0), #tokens)] end

local function advance()
    local token = peek()
    cursor = cursor + 1
    return token
end

local function describe(token)
    if token.k == "str" then return "string" end
    if token.k == "eof" then return "end of file" end
    return "'" .. tostring(token.text or token.v) .. "'"
end

-- Is the next token this keyword or operator?
local function at(value)
    local token = peek()
    return token.v == value and (token.k == "key" or token.k == "op")
end

local function accept(value)
    if at(value) then return advance() end
end

local function expect(value)
    if not at(value) then fail(peek(), "expected '" .. value .. "' but found " .. describe(peek())) end
    return advance()
end

local function identifier(what)
    local token = peek()
    if token.k == "key" then fail(token, "'" .. token.text .. "' is a keyword and can't be a " .. what) end
    if token.k ~= "id" then fail(token, "expected " .. what .. " but found " .. describe(token)) end
    return advance()
end

local parseExpr

local function parseArgs()
    local args = {}
    expect("(")
    while not at(")") do
        local first = peek()
        local arg = { line = first.line, col = first.col }
        local negated = at("NOT") and peek(1).k == "id" and peek(2).v == "=>" and peek(2).k == "op"
        if negated then advance() end

        if peek().k == "id" and peek(1).k == "op" and (peek(1).v == ":=" or peek(1).v == "=>") then
            arg.name = advance().v
            arg.out = advance().v == "=>"
            arg.negated = negated
        end
        arg.e = parseExpr()
        args[#args + 1] = arg
        if not accept(",") then break end
    end
    expect(")")
    return args
end

function node(token, kind, fields)
    fields = fields or {}
    fields.k, fields.line, fields.col = kind, token.line, token.col
    return fields
end

-- "A.B.C" if the expression is only names and dots
function qualifiedName(e)
    if e.k == "name" then return e.name end
    local before = e.k == "field" and qualifiedName(e.e)
    return before and before .. "." .. e.name
end

local function parsePostfix(e)
    while true do
        local token = peek()
        if at("[") then
            advance()
            local indices = {}
            repeat indices[#indices + 1] = parseExpr() until not accept(",")
            expect("]")
            for _, index in ipairs(indices) do e = node(token, "index", { e = e, i = index }) end
        elseif at(".") then
            advance()
            local field = peek()
            if field.k == "part" then
                advance()
                e = node(token, "part", { e = e, size = field.size, n = field.v })
            elseif field.k == "int" then
                advance()
                e = node(token, "part", { e = e, size = "X", n = field.v })
            else
                e = node(token, "field", { e = e, name = identifier("field name").v })
            end
        elseif at("(") then
            e = node(token, "call", { fn = e, args = parseArgs() })
            e.line, e.col = e.fn.line, e.fn.col
        elseif at("^") then
            advance()
            e = node(token, "deref", { e = e })
        elseif at("#") and (e.k == "field" or e.k == "name") then
            advance() -- Namespace.Type#Value
            e = node(token, "enum", { type = qualifiedName(e), name = identifier("enumeration value").v })
        else
            return e
        end
    end
end

local function parsePrimary()
    local token = peek()
    if token.k == "int" then
        advance()
        return node(token, "lit", { type = ANYINT, v = token.v })
    elseif token.k == "real" then
        advance()
        return node(token, "lit", { type = ANYREAL, v = token.v })
    elseif token.k == "str" then
        advance()
        return node(token, "lit", {
            type = token.wide and { k = "wstring", name = "WSTRING", len = #token.v / 2, size = 2 }
                or { k = "string", name = "STRING", len = #token.v, size = 1 },
            v = token.v,
        })
    elseif token.k == "value" then
        advance()
        return node(token, "lit", { type = token.type, v = token.v })
    elseif token.k == "dir" then
        advance()
        return node(token, "dir", { addr = token.v, area = token.area, size = token.size })
    elseif accept("TRUE") then
        return node(token, "lit", { type = BOOL, v = true })
    elseif accept("FALSE") then
        return node(token, "lit", { type = BOOL, v = false })
    elseif accept("NULL") then
        return node(token, "lit", { type = NULL, v = false })
    elseif accept("THIS") then
        return parsePostfix(node(token, "this"))
    elseif accept("SUPER") then
        return parsePostfix(node(token, "super"))
    elseif accept("REF") then
        expect("(")
        local e = parseExpr()
        expect(")")
        return node(token, "ref", { e = e })
    elseif accept("(") then
        local e = parseExpr()
        expect(")")
        return e
    elseif token.k == "id" then
        advance()
        if at("#") then
            advance()
            local t = ELEMENTARY[token.v]
            if not t then
                return node(token, "enum", { type = token.v, name = identifier("enumeration value").v })
            end
            local sign = accept("-") or accept("+")
            local e = parsePrimary()
            if e.k ~= "lit" then fail(token, "expected a literal after " .. token.v .. "#") end
            if sign and not isLiteral(e.type) then fail(sign, "expected a number") end
            if sign and sign.v == "-" then e.v = negate(e.v) end
            return node(token, "typed", { type = t, e = e })
        end
        return parsePostfix(node(token, "name", { name = token.v, text = token.text }))
    elseif (at("AND") or at("OR") or at("XOR") or at("MOD")) and peek(1).v == "(" and peek(1).k == "op" then
        advance() -- these also exist as functions
        return parsePostfix(node(token, "name", { name = token.v, text = token.text }))
    end
    fail(token, "expected an expression but found " .. describe(token))
end

local function parseUnary()
    local token = peek()
    if accept("-") then return node(token, "un", { op = "-", e = parseUnary() }) end
    if accept("+") then return node(token, "un", { op = "+", e = parseUnary() }) end
    if accept("NOT") then return node(token, "un", { op = "NOT", e = parseUnary() }) end
    return parsePrimary()
end

-- Loosest first. Unary operators bind tighter than all of these, so -2 ** 2 is 4
local LEVELS = {
    { "OR" }, { "XOR" }, { "AND", "&" }, { "=", "<>" }, { "<", ">", "<=", ">=" },
    { "+", "-" }, { "*", "/", "MOD" }, { "**" },
}

local function parseLevel(level)
    local ops = LEVELS[level]
    if not ops then return parseUnary() end

    local left = parseLevel(level + 1)
    while true do
        local token
        for _, op in ipairs(ops) do token = token or accept(op) end
        if not token then return left end
        left = node(token, "bin", { op = token.v == "&" and "AND" or token.v, a = left, b = parseLevel(level + 1) })
    end
end

function parseExpr() return parseLevel(1) end

local function parseName()
    local name = identifier("name")
    return node(name, "name", { name = name.v, text = name.text })
end

local parseBlock

local function parseCaseLabels()
    local labels = {}
    repeat
        local label = { from = parseExpr() }
        if accept("..") then label.to = parseExpr() end
        labels[#labels + 1] = label
    until not accept(",")
    expect(":")
    return labels
end

-- Statement lists in CASE have no end keyword, so look for the next label
local function atCaseLabel()
    local i = 0
    while true do
        local token = peek(i)
        if token.k == "op" then
            if token.v == ":" then return i > 0 end
            if token.v ~= "," and token.v ~= ".." and token.v ~= "-" and token.v ~= "+" and token.v ~= "#" and token.v ~= "." then return false end
        elseif token.k ~= "int" and token.k ~= "id" then
            return false
        end
        i = i + 1
    end
end

local function parseStatement()
    local token = peek()

    if accept(";") then return nil end

    if accept("IF") then
        local s = node(token, "if", { branches = {} })
        repeat
            local cond = parseExpr()
            expect("THEN")
            s.branches[#s.branches + 1] = { cond = cond, body = parseBlock("ELSIF", "ELSE", "END_IF") }
        until not accept("ELSIF")
        if accept("ELSE") then s.otherwise = parseBlock("END_IF") end
        expect("END_IF")
        return s
    elseif accept("CASE") then
        local s = node(token, "case", { e = parseExpr(), branches = {} })
        expect("OF")
        while not at("ELSE") and not at("END_CASE") do
            local labels = parseCaseLabels()
            local body = {}
            while not at("ELSE") and not at("END_CASE") and not atCaseLabel() do
                body[#body + 1] = parseStatement()
            end
            s.branches[#s.branches + 1] = { labels = labels, body = body }
        end
        if #s.branches == 0 then fail(token, "CASE needs at least one label") end
        if accept("ELSE") then
            accept(":")
            s.otherwise = parseBlock("END_CASE")
        end
        expect("END_CASE")
        return s
    elseif accept("FOR") then
        local name = identifier("loop variable")
        local s = node(token, "for", { var = node(name, "name", { name = name.v, text = name.text }) })
        expect(":=")
        s.from = parseExpr()
        expect("TO")
        s.to = parseExpr()
        if accept("BY") then s.by = parseExpr() end
        expect("DO")
        s.body = parseBlock("END_FOR")
        expect("END_FOR")
        return s
    elseif accept("WHILE") then
        local s = node(token, "while", { cond = parseExpr() })
        expect("DO")
        s.body = parseBlock("END_WHILE")
        expect("END_WHILE")
        return s
    elseif accept("REPEAT") then
        local s = node(token, "repeat", { body = parseBlock("UNTIL") })
        expect("UNTIL")
        s.cond = parseExpr()
        expect("END_REPEAT")
        return s
    end

    local s
    if accept("EXIT") then
        s = node(token, "exit")
    elseif accept("CONTINUE") then
        s = node(token, "continue")
    elseif accept("RETURN") then
        s = node(token, "return")
    else
        if token.k ~= "id" and token.k ~= "dir" and not at("THIS") and not at("SUPER") then
            fail(token, "expected a statement but found " .. describe(token))
        end
        local target = parsePrimary()
        if accept(":=") then
            s = node(token, "assign", { target = target, e = parseExpr() })
        elseif accept("?=") then
            s = node(token, "attempt", { target = target, e = parseExpr() })
        elseif target.k == "call" then
            s = node(token, "callstat", { call = target })
        else
            fail(peek(), "expected ':=' or '(' but found " .. describe(peek()))
        end
    end

    if not at(";") then
        -- Point at the end of the statement, not the start of the next one
        fail(tokens[cursor - 1], "missing ';' after " .. describe(tokens[cursor - 1]))
    end
    advance()
    return s
end

function parseBlock(...)
    local body = {}
    while true do
        for _, stop in ipairs({ ... }) do
            if at(stop) then return body end
        end
        if peek().k == "eof" then
            fail(peek(), "expected " .. select(select("#", ...), ...) .. " but the file ended")
        end
        if peek().k == "key" and peek().v:match("^END_") then
            fail(peek(), "expected " .. select(select("#", ...), ...) .. " but found " .. describe(peek()))
        end
        body[#body + 1] = parseStatement()
    end
end

local parseType

-- [1, 2, 3(0)], (a := 1, b := 2) or an expression
local function parseInit()
    local token = peek()
    if accept("[") then
        local items = {}
        while not at("]") do
            if peek().k == "int" and peek(1).v == "(" and peek(1).k == "op" then
                local count = advance().v
                if type(count) ~= "number" then fail(token, "too many values") end
                advance()
                items[#items + 1] = { count = count, init = not at(")") and parseInit() or nil }
                expect(")")
            else
                items[#items + 1] = { count = 1, init = parseInit() }
            end
            if not accept(",") then break end
        end
        expect("]")
        return node(token, "arrayinit", { items = items })
    elseif at("(") and peek(1).k == "id" and peek(2).v == ":=" and peek(2).k == "op" then
        advance()
        local items = {}
        repeat
            local name = identifier("field name")
            expect(":=")
            items[#items + 1] = { name = name.v, pos = name, init = parseInit() }
        until not accept(",")
        expect(")")
        return node(token, "structinit", { items = items })
    end
    return parseExpr()
end

local function parseFields()
    local fields = {}
    while not at("END_STRUCT") do
        local names = {}
        repeat names[#names + 1] = identifier("field name") until not accept(",")
        local address
        if accept("AT") then
            address = advance()
            local size, byte, bit = tostring(address.v):match("^([XBWDL])(%d+)%.?(%d*)$")
            if not size or (size == "X") ~= (bit ~= "") or #names > 1 then
                fail(address, "expected one field and an address like %X0.0 or %W1")
            end
            address.size, address.index, address.bit = size, tonumber(byte), tonumber(bit)
        end
        expect(":")
        local t = parseType()
        local init = accept(":=") and parseInit() or nil
        expect(";")
        for _, name in ipairs(names) do
            fields[#fields + 1] = { name = name.v, pos = name, type = t, init = init, address = address }
        end
    end
    expect("END_STRUCT")
    return fields
end

local function parseTypeName()
    local first = identifier("type")
    local name, text = first.v, first.text
    while accept(".") do
        local part = identifier("type")
        name, text = name .. "." .. part.v, text .. "." .. part.text
    end
    return node(first, "name", { name = name, text = text })
end

local function parseValues()
    local items = {}
    expect("(")
    repeat
        local name = identifier("enumeration value")
        items[#items + 1] = { name = name.v, pos = name, e = accept(":=") and parseExpr() or nil }
    until not accept(",")
    expect(")")
    return items
end

local function parseAccess()
    local token = accept("PUBLIC") or accept("PROTECTED") or accept("PRIVATE") or accept("INTERNAL")
    return token and token.v
end

function parseType(declaring)
    local token = peek()
    if accept("ARRAY") then
        expect("[")
        local dims = {}
        repeat
            if accept("*") then
                dims[#dims + 1] = {}
            else
                local from = parseExpr()
                expect("..")
                dims[#dims + 1] = { from, parseExpr() }
            end
        until not accept(",")
        expect("]")
        expect("OF")
        return node(token, "array", { dims = dims, of = parseType() })
    elseif at("STRUCT") then
        if not declaring then fail(token, "a STRUCT must be declared in a TYPE block") end
        advance()
        local overlap = accept("OVERLAP") ~= nil
        return node(token, "struct", { overlap = overlap, fields = parseFields() })
    elseif accept("REF_TO") then
        return node(token, "refto", { to = parseType() })
    elseif at("(") then
        return node(token, "enum", { items = parseValues() })
    end

    local name = parseTypeName()
    if (name.name == "STRING" or name.name == "WSTRING") and (at("[") or at("(")) then
        local close = advance().v == "[" and "]" or ")"
        local length = parseExpr()
        expect(close)
        return node(token, "string", { of = name.name, len = length })
    elseif at("(") and peek(1).k == "id" and peek(2).k == "op" and (peek(2).v == ":=" or peek(2).v == "," or peek(2).v == ")") then
        return node(token, "values", { of = name, items = parseValues() }) -- a type with named values
    elseif accept("(") then
        local from = parseExpr()
        expect("..")
        local to = parseExpr()
        expect(")")
        return node(token, "sub", { of = name, from = from, to = to })
    end
    return name
end

local VAR_SECTIONS = set("VAR VAR_INPUT VAR_OUTPUT VAR_IN_OUT VAR_EXTERNAL VAR_GLOBAL VAR_TEMP")

local function parseVars(list)
    local section = advance().v
    local constant, retain
    local access = parseAccess()
    while true do
        if accept("CONSTANT") then
            constant = true
        elseif accept("RETAIN") then
            retain = true
        elseif not accept("NON_RETAIN") then
            break
        end
    end

    while not at("END_VAR") do
        local names = {}
        repeat names[#names + 1] = identifier("variable name") until not accept(",")
        local address
        if accept("AT") then
            address = advance()
            if address.k ~= "dir" then fail(address, "expected an address like %QX0.0") end
            if #names > 1 then fail(address, "only one variable can be declared at an address") end
        end
        expect(":")
        local t = parseType()
        local edge = accept("R_EDGE") or accept("F_EDGE")
        local init = accept(":=") and parseInit() or nil
        expect(";")
        for _, name in ipairs(names) do
            list[#list + 1] = {
                name = name.v, text = name.text, pos = name, section = section, constant = constant, retain = retain, access = access,
                address = address, typeNode = t, edge = edge and edge.v, init = init,
            }
        end
    end
    expect("END_VAR")
end

local function parseUsing(list)
    while accept("USING") do
        repeat list[#list + 1] = parseTypeName() until not accept(",")
        expect(";")
    end
end

-- A FUNCTION, METHOD, FUNCTION_BLOCK, CLASS, INTERFACE or PROGRAM. space is
-- the namespace it's in, owner the class of a method
local function parsePou(token, space, owner)
    local kind = token.v
    local pou = { kind = kind, vars = {}, methods = {}, owner = owner }
    pou.access = parseAccess()
    while true do
        if accept("ABSTRACT") then pou.abstract = true
        elseif accept("FINAL") then pou.final = true
        elseif accept("OVERRIDE") then pou.override = true
        else break end
    end

    local name = identifier("name")
    node(name, "pou", pou)
    pou.short, pou.text = name.v, space.text .. name.text
    pou.name = space.name .. name.v
    pou.space = { name = space.name, text = space.text, using = {}, parent = space }
    if (kind == "FUNCTION" or kind == "METHOD") and accept(":") then pou.returnNode = parseType() end
    parseUsing(pou.space.using)
    if accept("EXTENDS") then
        pou.extends = {}
        repeat pou.extends[#pou.extends + 1] = parseTypeName() until not accept(",")
        if #pou.extends > 1 and kind ~= "INTERFACE" then fail(pou.extends[2], "only an INTERFACE can extend several") end
    end
    if accept("IMPLEMENTS") then
        pou.implements = {}
        repeat pou.implements[#pou.implements + 1] = parseTypeName() until not accept(",")
    end

    local hasMethods = kind == "FUNCTION_BLOCK" or kind == "CLASS" or kind == "INTERFACE"
    while true do
        local section = peek()
        if VAR_SECTIONS[section.v] and section.k == "key" then
            if at("VAR_GLOBAL") then fail(section, "VAR_GLOBAL goes outside of the " .. kind) end
            if kind == "INTERFACE" then fail(section, "an INTERFACE only has methods") end
            if kind == "CLASS" and not at("VAR") and not at("VAR_EXTERNAL") then fail(section, "a CLASS only has VAR and VAR_EXTERNAL") end
            parseVars(pou.vars)
        elseif hasMethods and at("METHOD") then
            pou.methods[#pou.methods + 1] = parsePou(advance(), space, pou)
        else
            break
        end
    end
    if at("VAR_ACCESS") or at("VAR_CONFIG") then fail(peek(), peek().v .. " goes in the CONFIGURATION") end
    if kind == "CLASS" or kind == "INTERFACE" then
        pou.body = {}
    else
        pou.body = parseBlock("END_" .. kind)
    end
    expect("END_" .. kind)
    return pou
end

local function parseTask(config)
    local name = identifier("task name")
    local task = node(name, "task", { name = name.v, args = parseArgs() })
    expect(";")
    config.tasks[#config.tasks + 1] = task
end

local function parseProgramInstance(config)
    local retain = accept("RETAIN") ~= nil
    accept("NON_RETAIN")
    local name = identifier("program name")
    local instance = node(name, "instance", { name = name.v, text = name.text, retain = retain, args = {} })
    if accept("WITH") then instance.task = identifier("task name") end
    expect(":")
    instance.program = parseTypeName()
    if at("(") then instance.args = parseArgs() end
    expect(";")
    config.programs[#config.programs + 1] = instance
end

local function parseVarConfig(config)
    advance()
    while not accept("END_VAR") do
        local entry = { path = parsePostfix(parseName()) }
        if accept("AT") then
            entry.address = advance()
            if entry.address.k ~= "dir" then fail(entry.address, "expected an address like %QX0.0") end
        end
        expect(":")
        entry.type = parseType()
        entry.init = accept(":=") and parseInit() or nil
        expect(";")
        config.placed[#config.placed + 1] = entry
    end
end

local function parseVarAccess(config)
    advance()
    while not accept("END_VAR") do
        local name = identifier("access name")
        expect(":")
        local entry = { name = name.v, pos = name }
        entry.path = peek().k == "dir" and parsePrimary() or parsePostfix(parseName())
        expect(":")
        entry.type = parseType()
        if peek().v == "READ_WRITE" then
            entry.write = true
            advance()
        elseif peek().v == "READ_ONLY" then
            advance()
        end
        expect(";")
        config.access[#config.access + 1] = entry
    end
end

local function parseConfiguration(unit, token)
    if unit.config then fail(token, "only one CONFIGURATION is allowed") end
    identifier("configuration name")
    local config = { tasks = {}, programs = {}, placed = {}, access = {} }
    unit.config = config

    local function section(stop, inResource)
        while not accept(stop) do
            local start = peek()
            if at("VAR_GLOBAL") then
                parseVars(unit.globals)
            elseif at("VAR_CONFIG") and not inResource then
                parseVarConfig(config)
            elseif at("VAR_ACCESS") then
                parseVarAccess(config)
            elseif accept("TASK") then
                parseTask(config)
            elseif accept("PROGRAM") then
                parseProgramInstance(config)
            elseif not inResource and accept("RESOURCE") then
                if config.resource then fail(start, "the PLC only has one RESOURCE") end
                config.resource = identifier("resource name").v
                expect("ON")
                identifier("resource type")
                section("END_RESOURCE", true)
            else
                fail(start, "expected " .. stop .. " but found " .. describe(start))
            end
        end
    end
    section("END_CONFIGURATION")
end

local POU_START = { "FUNCTION", "FUNCTION_BLOCK", "CLASS", "INTERFACE", "PROGRAM" }

local function parseElements(unit, space, stop)
    while true do
        local token = peek()
        parseUsing(space.using)
        local pou
        for _, kind in ipairs(POU_START) do pou = pou or accept(kind) end

        if stop and accept(stop) then
            return
        elseif peek().k == "eof" and not pou then
            if stop then fail(token, "expected " .. stop .. " but the file ended") end
            return
        elseif pou then
            if stop and pou.v == "PROGRAM" then fail(pou, "a PROGRAM can't be in a NAMESPACE") end
            unit.pous[#unit.pous + 1] = parsePou(pou, space)
        elseif not stop and at("VAR_GLOBAL") then
            parseVars(unit.globals)
        elseif accept("TYPE") then
            local access = parseAccess()
            while not accept("END_TYPE") do
                local name = identifier("type name")
                expect(":")
                local t = parseType(true)
                local init = accept(":=") and parseInit() or nil
                -- The standard has it, but most tools let END_STRUCT go without
                if t.k == "struct" then accept(";") else expect(";") end
                unit.types[#unit.types + 1] = {
                    name = space.name .. name.v, text = space.text .. name.text, pos = name, node = t, init = init,
                    space = space, access = access,
                }
            end
        elseif accept("NAMESPACE") then
            local access = parseAccess()
            local name = parseTypeName()
            local inner = {
                name = space.name .. name.name .. ".", text = space.text .. name.text .. ".",
                using = {}, parent = space, internal = access == "INTERNAL",
            }
            parseElements(unit, inner, "END_NAMESPACE")
        elseif not stop and accept("CONFIGURATION") then
            parseConfiguration(unit, token)
        elseif peek() == token then
            fail(token, "expected " .. (stop and stop .. ", a " or "a PROGRAM, ") ..
                "FUNCTION, FUNCTION_BLOCK, CLASS, INTERFACE, TYPE, NAMESPACE" ..
                (stop and "" or ", VAR_GLOBAL or CONFIGURATION") .. " but found " .. describe(token))
        end
    end
end

local function parseUnit()
    local unit = { globals = {}, types = {}, pous = {} }
    parseElements(unit, { name = "", text = "", using = {} })
    return unit
end

function parse(text)
    tokens, cursor = lex(text), 1
    return parseUnit()
end

end

---------------------------------------------------------------------------
-- Standard function blocks, pins in call order
---------------------------------------------------------------------------

local FB = {}

local function defineFb(name, inputs, outputs)
    local t = { k = "fb", name = name, code = "L.fb." .. name, inputs = {}, pins = {}, standard = true }
    for i, pins in ipairs({ inputs, outputs }) do
        for _, pin in ipairs(pins) do
            local p = { name = pin[1], type = pin[2], section = i == 1 and "VAR_INPUT" or "VAR_OUTPUT" }
            t.pins[p.name] = p
            if i == 1 then t.inputs[#t.inputs + 1] = p end
        end
    end
    FB[name] = t
end

defineFb("SR", { { "S1", BOOL }, { "R", BOOL } }, { { "Q1", BOOL } })
defineFb("RS", { { "S", BOOL }, { "R1", BOOL } }, { { "Q1", BOOL } })
defineFb("R_TRIG", { { "CLK", BOOL } }, { { "Q", BOOL } })
defineFb("F_TRIG", { { "CLK", BOOL } }, { { "Q", BOOL } })
defineFb("RTC", { { "IN", BOOL }, { "PDT", DT } }, { { "Q", BOOL }, { "CDT", DT } })
for _, name in ipairs({ "TP", "TON", "TOF" }) do
    for suffix, t in pairs({ [""] = TIME, _TIME = TIME, _LTIME = LTIME }) do
        defineFb(name .. suffix, { { "IN", BOOL }, { "PT", t } }, { { "Q", BOOL }, { "ET", t } })
    end
end
for suffix, t in pairs({ [""] = INT, _INT = INT, _DINT = DINT, _UDINT = UDINT, _LINT = LINT, _ULINT = ULINT }) do
    defineFb("CTU" .. suffix, { { "CU", BOOL }, { "R", BOOL }, { "PV", t } }, { { "Q", BOOL }, { "CV", t } })
    defineFb("CTD" .. suffix, { { "CD", BOOL }, { "LD", BOOL }, { "PV", t } }, { { "Q", BOOL }, { "CV", t } })
    defineFb("CTUD" .. suffix, { { "CU", BOOL }, { "CD", BOOL }, { "R", BOOL }, { "LD", BOOL }, { "PV", t } },
        { { "QU", BOOL }, { "QD", BOOL }, { "CV", t } })
end

---------------------------------------------------------------------------
-- Code generation
---------------------------------------------------------------------------
-- An expression becomes { c = Lua code, t = type, v = value if constant }
-- In the generated code o is the instance, s the variables of a function

local types     -- declared types, full name -> { node, type, init }
local enumNames -- enumeration value -> list of { type, value }
local pous      -- full name -> parsed POU
local globals   -- name -> variable
local located   -- lines that bind addresses
local addresses -- address and type -> code, for bare %IX0.0
local shared    -- the same ARRAY, STRING[n] or range written twice is the same type
local scope     -- { vars, pou, class, space }
local loops     -- enclosing loops, innermost last
local labels    -- loop label counter

local expr, place, coerce, resolveType, initialCode

-- Runs f with another scope
local function within(newScope, f, ...)
    local before = scope
    scope = newScope
    local a, b = f(...)
    scope = before
    return a, b
end

-- Finds a declared name: own namespace, the ones around it, then USING
local function lookup(list, name, pos)
    local space = scope.space
    while space do
        local found = list[space.name .. name]
        for _, using in ipairs(space.using) do
            found = found or list[using.name .. "." .. name]
        end
        if found then
            local inside = found.space
            while inside do
                if inside.internal or (inside == found.space and found.access == "INTERNAL") then
                    -- Internal things are for the namespace around them
                    local owner = inside.internal and inside.parent.name or inside.name
                    if (scope.space.name):sub(1, #owner) ~= owner then fail(pos, name .. " is internal to its namespace") end
                end
                inside = inside.parent
            end
            return found
        end
        space = space.parent
    end
end

local function mangle(name) return (name:gsub("%.", "__")) end

local function numberCode(v)
    v = toNumber(v)
    if v % 1 == 0 and math.abs(v) < 1e15 then
        return v < 0 and ("(%d)"):format(v) or ("%d"):format(v)
    end
    if v == math.huge then return "(1/0)" elseif v == -math.huge then return "(-1/0)" end
    return v < 0 and ("(%.17g)"):format(v) or ("%.17g"):format(v)
end

local function stringCode(v)
    return '"' .. v:gsub('[%c"\\\127-\255]', function(c) return ("\\%03d"):format(c:byte()) end) .. '"'
end

local function valueCode(v, t)
    t = base(t)
    if t.wide then
        local negative, bits = signAndBits(v)
        return stringCode(negative and int64.neg(bits) or bits)
    end
    if type(v) == "string" then return stringCode(v) end
    if type(v) == "boolean" then return tostring(v) end
    return numberCode(v)
end

local function constant(v, t) return { c = valueCode(v, t), t = t, v = v } end

-- Applies the overflow behaviour of a type to a result
local function wrapped(code, t)
    if t == LREAL or t.wide or isLiteral(t) then return code end
    return "W." .. t.name .. "(" .. code .. ")"
end

-- A Lua comparison, signed 64 bit values need their sign bit flipped
local function ordering(t, a, op, b)
    t = base(t)
    if t.wide and t.signed then return "(X.key(" .. a .. ")" .. op .. "X.key(" .. b .. "))" end
    return "(" .. a .. op .. b .. ")"
end

-- An integer expression as a normal Lua number, for indices and counts
local function plain(e)
    if isLiteral(e.t) or not base(e.t).wide then return e.c end
    return (base(e.t).signed and "X.num(" or "X.unum(") .. e.c .. ")"
end

local function toSingle(v) return (string.unpack("<f", string.pack("<f", v))) end

local function derivesFrom(t, ancestor)
    while t do
        if t == ancestor then return true end
        t = t.pou and t.pou.base
    end
    return false
end

local function implements(t, interface)
    while t do
        if t == interface then return true end
        for _, i in ipairs(t.pou and t.pou.interfaces or {}) do
            if implements(i, interface) then return true end
        end
        t = t.pou and t.pou.base
    end
    return false
end

-- Can a VAR_IN_OUT of type t take this variable?
local function fitsInOut(from, t)
    if from == t or (isInstance(t) and derivesFrom(from, t)) then return true end
    if t.k == "array" and t.open and from.k == "array" then
        return fitsInOut(from.of, t.of)
    end
    return false
end

local function canWiden(from, to)
    if from.k == "int" and to.k == "int" then return from.min >= to.min and from.max <= to.max end
    if from.k == "int" and to.k == "real" then return from.bits <= (to == LREAL and 32 or 16) end
    if from.k == "real" and to.k == "real" then return from.bits <= to.bits end
    if from.k == "bit" and to.k == "bit" then return from.bits <= to.bits end
    if LONG[from.k] then return LONG[from.k] == to end
    if from.k == "string" or from.k == "char" then return to.k == "string" end
    if from.k == "wstring" or from.k == "wchar" then return to.k == "wstring" end
    return false
end

local function literalDefault(e)
    if e.t.k == "anyreal" then return REAL end
    for _, t in ipairs({ INT, DINT, UDINT, LINT, ULINT }) do
        if e.v >= t.min and e.v <= t.max then return t end
    end
    return LREAL
end

-- Makes an expression fit a type, using only the implicit conversions IEC allows
function coerce(e, t, pos)
    if e.void then fail(pos, "this function has no result") end
    local from, to = base(e.t), base(t)

    local function refuse()
        local convertible = ELEMENTARY[from.name] and ELEMENTARY[to.name]
        fail(pos, ("expected %s but this is %s%s"):format(t.name, e.t.name,
            convertible and ", use " .. from.name .. "_TO_" .. to.name .. "()" or ""))
    end

    local result
    if to.k == "ref" then
        if from == NULL then
            result = { c = "false", t = to }
        elseif from.k == "ref" and (from.to == to.to or isInstance(to.to) and derivesFrom(from.to, to.to)) then
            result = e
        else
            refuse()
        end
    elseif to.k == "itf" then
        if from == NULL then
            result = { c = "false", t = to }
        elseif from.k == "itf" and implements(from, to) then
            result = e
        elseif isInstance(from) and implements(from, to) then
            result = { c = "L.self(" .. e.c .. ")", t = to }
        else
            refuse()
        end
    elseif from.k == "anyint" then
        if to.k == "int" or (to.k == "bit" and to ~= BOOL) then
            local min, max = to.min or 0, to.max or (to.wide and ULINT.max) or 2 ^ to.bits - 1
            if e.v < min or e.v > max then fail(pos, ("%s is out of range for %s"):format(tostring(e.v), t.name)) end
            result = constant(e.v, to)
        elseif to == BOOL and (e.v == 0 or e.v == 1) then
            result = constant(e.v == 1, BOOL)
        elseif to.k == "real" then
            result = constant(to == REAL and toSingle(toNumber(e.v)) or toNumber(e.v), to)
        else
            refuse()
        end
    elseif from.k == "anyreal" then
        if to.k ~= "real" then refuse() end
        result = constant(to == REAL and toSingle(e.v) or e.v, to)
    elseif (to.k == "char" and from.k == "string" or to.k == "wchar" and from.k == "wstring") and e.v and #e.v == to.size then
        result = constant(e.v, to)
    elseif isString(to) and from.k == to.k then
        if e.v then
            result = constant(to.len == math.huge and e.v or e.v:sub(1, to.len * to.size), to)
        elseif from.len > to.len then
            result = { c = "(" .. e.c .. "):sub(1," .. to.len * to.size .. ")", t = to }
        else
            result = e
        end
    elseif from == to then
        result = e
    elseif from == BOOL and to.k == "bit" then
        result = { c = "(" .. e.c .. " and 1 or 0)", t = to }
        if to.wide then result.c = "X.from(" .. result.c .. ")" end
    elseif canWiden(from, to) then
        if LONG[from.k] then
            result = e.v and constant(wholeMath("*", e.v, 1000000), to) or { c = "L.toLong(" .. e.c .. ")" }
        elseif e.v then
            result = constant(e.v, to)
        elseif to.wide and not from.wide then
            result = { c = "X.from(" .. e.c .. ")" }
        else
            result = { c = e.c }
        end
    else
        refuse()
    end

    if t.k == "sub" and e.t ~= t then
        if result.v then
            if result.v < t.min or result.v > t.max then
                fail(pos, ("%s is outside %s"):format(tostring(result.v), t.name))
            end
        elseif to.wide then
            result = { c = ("X.range(%s,%s,%s,%s)"):format(result.c, valueCode(t.min, to), valueCode(t.max, to), tostring(to.signed == true)) }
        else
            result = { c = ("L.range(%s,%s,%s)"):format(result.c, numberCode(t.min), numberCode(t.max)) }
        end
    end
    return { c = result.c, t = t, v = result.v }
end

-- The type two operands are brought to
local function commonType(a, b, pos)
    local ta, tb = base(a.t), base(b.t)
    if ta == tb then return ta end
    if isLiteral(tb) and not isLiteral(ta) then a, b, ta, tb = b, a, tb, ta end

    if isLiteral(ta) then
        if isLiteral(tb) then return ANYREAL end
        if ta.k == "anyreal" and tb.k == "int" then return tb.bits <= 16 and REAL or LREAL end
        if ta.k == "anyint" and tb.k == "int" and (a.v < tb.min or a.v > tb.max) then
            ta = literalDefault(a)
        else
            return tb -- coerce complains if it doesn't fit
        end
    end

    if canWiden(ta, tb) then return tb end
    if canWiden(tb, ta) then return ta end
    for _, t in ipairs({ INT, DINT, LINT, LREAL }) do
        if canWiden(ta, t) and canWiden(tb, t) and (t ~= LREAL or ta.k ~= tb.k) then return t end
    end
    -- 'a' next to a CHAR is a CHAR
    if b.v and (ta.k == "char" or ta.k == "wchar") and #b.v == ta.size then return ta end
    if a.v and (tb.k == "char" or tb.k == "wchar") and #a.v == tb.size then return tb end
    fail(pos, "can't mix " .. a.t.name .. " and " .. b.t.name .. ", convert one of them")
end

local function default(e)
    if e.t and isLiteral(e.t) then return coerce(e, literalDefault(e), { line = 0, col = 0 }) end
    return e
end

local COMPARE = { ["="] = "==", ["<>"] = "~=", ["<"] = "<", [">"] = ">", ["<="] = "<=", [">="] = ">=" }

local function fold(op, a, b, t, pos)
    if op == "/" and b == 0 then fail(pos, "division by zero") end
    if isInt(t) then
        local v = 0
        if op ~= "MOD" or b ~= 0 then v = wholeMath(op, a, b) end
        if not v then fail(pos, "constant needs more than 64 bits") end
        if t.k == "int" and (v < t.min or v > t.max) then fail(pos, "constant overflows " .. t.name) end
        return v
    end
    a, b = toNumber(a), toNumber(b)
    local v = op == "+" and a + b or op == "-" and a - b or op == "*" and a * b or a / b
    return t == REAL and toSingle(v) or v
end

-- + and - on dates, op .. left .. right -> result
local TIME_MATH = {
    ["+timetime"] = TIME, ["-timetime"] = TIME,
    ["+todtime"] = TOD, ["-todtime"] = TOD,
    ["+dttime"] = DT, ["-dttime"] = DT,
    ["-datedate"] = TIME, ["-todtod"] = TIME, ["-dtdt"] = TIME,
}

local WIDE_MATH = { ["+"] = "X.add(", ["-"] = "X.sub(", ["*"] = "X.mul(" }

local function binary(op, a, b, pos)
    if a.void or b.void then fail(pos, "this function has no result") end
    local ta, tb = base(a.t), base(b.t)

    if COMPARE[op] then
        local pointers = (ta.k == "ref" or ta.k == "itf" or ta == NULL) and (tb.k == "ref" or tb.k == "itf" or tb == NULL)
        if pointers then
            if op ~= "=" and op ~= "<>" then fail(pos, "references only support = and <>") end
            return { c = "(" .. (op == "<>" and "not " or "") .. "L.same(" .. a.c .. "," .. b.c .. "))", t = BOOL }
        elseif ta.k == "enum" or tb.k == "enum" then
            if ta ~= tb then fail(pos, "can't compare " .. a.t.name .. " with " .. b.t.name) end
            if op ~= "=" and op ~= "<>" then fail(pos, "enumerations only support = and <>") end
        elseif ELEMENTARY[ta.name] == nil and not isLiteral(ta) or ELEMENTARY[tb.name] == nil and not isLiteral(tb)
            or isAggregate(ta) or isAggregate(tb) then
            fail(pos, "can't compare " .. a.t.name .. " with " .. b.t.name)
        else
            local t = commonType(a, b, pos)
            if not isString(t) and not isLiteral(t) then a, b = coerce(a, t, pos), coerce(b, t, pos) end
            if op ~= "=" and op ~= "<>" then
                if t == BOOL then
                    a, b = { c = "(" .. a.c .. " and 1 or 0)" }, { c = "(" .. b.c .. " and 1 or 0)" }
                end
                return { c = ordering(t, a.c, op, b.c), t = BOOL }
            end
        end
        return { c = "(" .. a.c .. COMPARE[op] .. b.c .. ")", t = BOOL }
    end

    if op == "AND" or op == "OR" or op == "XOR" then
        if (ta.k ~= "bit" and ta.k ~= "anyint") or (tb.k ~= "bit" and tb.k ~= "anyint") or (ta == tb and ta == ANYINT) then
            fail(pos, ("%s needs BOOL, BYTE, WORD, DWORD or LWORD, not %s and %s"):format(op, a.t.name, b.t.name))
        end
        local t = commonType(a, b, pos)
        a, b = coerce(a, t, pos), coerce(b, t, pos)
        if t == BOOL then
            if a.v ~= nil and b.v ~= nil then
                if op == "AND" then return constant(a.v and b.v, BOOL) end
                if op == "OR" then return constant(a.v or b.v, BOOL) end
                return constant(a.v ~= b.v, BOOL)
            end
            local lua = op == "AND" and " and " or op == "OR" and " or " or "~="
            return { c = "(" .. a.c .. lua .. b.c .. ")", t = BOOL }
        end
        if a.v and b.v and not t.wide then return constant(bit32["b" .. op:lower()](a.v, b.v), t) end
        return { c = ("%s.b%s(%s,%s)"):format(t.wide and "X" or "bit32", op:lower(), a.c, b.c), t = t }
    end

    -- Times. If either side is a long one the result is too
    local ka, kb = IS_LONG[ta.k] or ta.k, IS_LONG[tb.k] or tb.k
    local timed = TIME_MATH[op .. ka .. kb]
    if timed then
        if ta.wide or tb.wide then
            a, b = coerce(a, LONG[ka], pos), coerce(b, LONG[kb], pos)
            local code = WIDE_MATH[op] .. a.c .. "," .. b.c .. ")"
            if timed == TOD then code = "L.ltodOf(" .. code .. ")" end
            return { c = code, t = LONG[timed.k] }
        end
        local code = "(" .. a.c .. op .. b.c .. ")"
        if timed == TOD then code = "L.todOf" .. code end
        return { c = code, t = timed }
    end
    if (op == "*" or op == "/") and ka == "time" and isNumber(tb) then
        if ta == LTIME and isInt(tb) then
            b = default(b)
            local factor = base(b.t).wide and b.c or "X.from(" .. b.c .. ")"
            return { c = (op == "*" and "X.mul(" or "X.sdiv(") .. a.c .. "," .. factor .. ")", t = LTIME }
        end
        local time = ta == LTIME and "X.num(" .. a.c .. ")" or a.c
        local code = op == "*" and "L.round(" .. time .. "*" .. plain(b) .. ")"
            or "L.trunc(L.rdiv(" .. time .. "," .. plain(b) .. "))"
        if ta == LTIME then code = "X.fromReal(" .. code .. ",true)" end
        return { c = code, t = ta }
    end

    if not isNumber(ta) or not isNumber(tb) then
        local hint = (ta.k == "bit" or tb.k == "bit") and ", convert it to a number first" or ""
        fail(pos, ("%s doesn't work on %s and %s%s"):format(op, a.t.name, b.t.name, hint))
    end

    if op == "**" then
        a, b = default(a), default(b)
        a = coerce(a, (a.t == LREAL or (isInt(a.t) and base(a.t).bits > 16)) and LREAL or REAL, pos)
        return { c = wrapped("(" .. a.c .. "^" .. plain(b) .. ")", a.t), t = a.t }
    end

    local t = commonType(a, b, pos)
    if op == "MOD" and not isInt(t) then fail(pos, "MOD needs integers") end
    if not isLiteral(t) then a, b = coerce(a, t, pos), coerce(b, t, pos) end
    if a.v and b.v then return constant(fold(op, a.v, b.v, t, pos), t) end

    if t.wide then
        local f = WIDE_MATH[op] or "X." .. (t.signed and "s" or "u") .. (op == "/" and "div(" or "mod(")
        return { c = f .. a.c .. "," .. b.c .. ")", t = t }
    end
    if op == "MOD" then return { c = "L.mod(" .. a.c .. "," .. b.c .. ")", t = t } end
    if op == "/" then
        local code = (isInt(t) and "L.idiv(" or "L.rdiv(") .. a.c .. "," .. b.c .. ")"
        return { c = wrapped(code, t), t = t }
    end
    if op == "*" and t.bits == 32 and t.k == "int" then
        return { c = wrapped("L.mul(" .. a.c .. "," .. b.c .. ")", t), t = t }
    end
    return { c = wrapped(a.c .. op .. b.c, t), t = t }
end

local function unary(op, e, pos)
    if e.void then fail(pos, "this function has no result") end
    local t = base(e.t)
    if op == "NOT" then
        if t == BOOL and e.v ~= nil then return constant(not e.v, BOOL) end
        if t == BOOL then return { c = "(not " .. e.c .. ")", t = BOOL } end
        if t.k ~= "bit" then fail(pos, "NOT needs BOOL, BYTE, WORD, DWORD or LWORD, not " .. e.t.name) end
        if t.wide then return { c = "X.bnot(" .. e.c .. ")", t = t } end
        if e.v then return constant(2 ^ t.bits - 1 - e.v, t) end
        return { c = wrapped("bit32.bnot(" .. e.c .. ")", t), t = t }
    end
    if t ~= TIME and t ~= LTIME and not isNumber(t) then fail(pos, op .. " doesn't work on " .. e.t.name) end
    if op == "+" then return e end
    if e.v then
        local v = negate(e.v)
        if t.k == "int" and (v < t.min or v > t.max) then fail(pos, "constant overflows " .. t.name) end
        return constant(v, t)
    end
    if t.wide then return { c = "X.neg(" .. e.c .. ")", t = t } end
    if t == TIME then return { c = "(-" .. e.c .. ")", t = t } end
    return { c = wrapped("-" .. e.c, t), t = t }
end

---------------------------------------------------------------------------
-- Standard functions
---------------------------------------------------------------------------

local function need(e, test, what, pos)
    if e.void or not test(base(e.t)) then fail(pos, "expected " .. what .. " but this is " .. e.t.name) end
end

local function isBits(t) return t.k == "bit" and t ~= BOOL end

-- X_TO_Y for the types
local function convert(e, to, pos, how)
    e = default(e)
    local from = base(e.t)
    local c, f, k = e.c, from.k, to.k

    local function done(code)
        return { c = code, t = k == "string" and ANYSTRING or k == "wstring" and ANYWSTRING or to }
    end
    -- By way of another type
    local function through(t) return convert(convert(e, t, pos), to, pos) end

    if how == "BCD_IN" then
        if not isBits(from) or k ~= "int" then fail(pos, "BCD conversion is from BYTE, WORD, DWORD or LWORD to an integer") end
        if from.wide then return convert({ c = "X.fromBCD(" .. c .. ")", t = ULINT }, to, pos) end
        local code = "L.fromBCD(" .. c .. ")"
        return done(to.wide and "X.from(" .. code .. ")" or wrapped(code, to))
    elseif how == "BCD_OUT" then
        if f ~= "int" or not isBits(to) then fail(pos, "BCD conversion is from an integer to BYTE, WORD, DWORD or LWORD") end
        if to.wide then return done("X.toBCD(" .. (from.wide and c or "X.from(" .. c .. ")") .. ")") end
        return done("L.toBCD(" .. plain(e) .. "," .. to.bits .. ")")
    end

    -- REAL to integer, rounded or cut off, stopping at the ends of the range
    if f == "real" and (k == "int" or how == "TRUNC") then
        if k ~= "int" then fail(pos, "TRUNC is from REAL to an integer") end
        local code = (how == "TRUNC" and "L.trunc(" or "L.round(") .. c .. ")"
        if to.wide then return done("X.fromReal(" .. code .. "," .. tostring(to.signed == true) .. ")") end
        return done(("L.clamp(%s,%s,%s)"):format(code, numberCode(to.min), numberCode(to.max)))
    end
    if how == "TRUNC" then fail(pos, "TRUNC is from REAL to an integer") end

    if from == to or (f == k and isString(from)) then return done(c) end

    -- Characters and strings
    local fromText = f == "string" or f == "wstring" or f == "char" or f == "wchar"
    local toText = k == "string" or k == "wstring" or k == "char" or k == "wchar"
    if fromText and toText then
        if from.size < to.size then c = "L.widen(" .. c .. ")" elseif from.size > to.size then c = "L.narrow(" .. c .. ")" end
        if isString(from) and not isString(to) then c = "L.getChar(" .. c .. ",1," .. to.size .. ")" end
        return done(c)
    elseif toText then
        if not isString(to) then
            if f == "bit" and from ~= BOOL or f == "int" then
                return done("L.fromCode(" .. (from.wide and "X.low(" .. c .. ")" or c) .. "," .. to.size .. ")")
            end
        elseif k == "wstring" then
            return through(STRING)
        elseif ELEMENTARY[from.name] == from then
            if from.wide and (f == "int" or f == "bit") then return done((from.signed and "X.text(" or "X.utext(") .. c .. ")") end
            return done("L.text." .. ((f == "int" or isBits(from)) and "INT" or from.name) .. "(" .. c .. ")")
        end
    elseif f == "wstring" then
        return through(STRING)
    elseif f == "string" then
        if to == BOOL then return done("L.isTrue(" .. c .. ")") end
        if k == "real" then return done(wrapped("L.number(" .. c .. ")", to)) end
        if to.wide and (k == "int" or k == "bit") then return done("X.parse(" .. c .. "," .. tostring(to.signed == true) .. ")") end
        if k == "int" or k == "bit" then return done(wrapped("L.round(L.number(" .. c .. "))", to)) end
    elseif fromText then
        if k == "bit" and to ~= BOOL or k == "int" then
            c = "L.charCode(" .. c .. ")"
            return done(to.wide and "X.from(" .. c .. ")" or wrapped(c, to))
        end

    -- BOOL
    elseif to == BOOL then
        if from.wide and f == "bit" then return done("(X.low(" .. c .. ")%2==1)") end
        if f == "bit" then return done("(" .. c .. "%2==1)") end -- the lowest bit
        if from.wide and f == "int" then return done("(" .. c .. "~=X.zero)") end
        if isNumber(from) then return done("(" .. c .. "~=0)") end
    elseif from == BOOL then
        if k == "bit" or isNumber(to) then
            c = "(" .. c .. " and 1 or 0)"
            return done(to.wide and "X.from(" .. c .. ")" or c)
        end

    -- The same bits read another way
    elseif from.name == "DWORD" and to == REAL then
        return done("L.bitsReal(" .. c .. ")")
    elseif from == REAL and to.name == "DWORD" then
        return done("L.realBits(" .. c .. ")")
    elseif from.name == "LWORD" and to == LREAL then
        return done("(string.unpack(\">d\"," .. c .. "))")
    elseif from == LREAL and to.name == "LWORD" then
        return done("string.pack(\">d\"," .. c .. ")")

    -- Integers and bit strings
    elseif (f == "int" or f == "bit") and (k == "int" or k == "bit") then
        if from.wide and to.wide then return done(c) end
        if to.wide then return done("X.from(" .. c .. ")") end
        return done(wrapped(from.wide and "X.low(" .. c .. ")" or c, to))
    elseif f == "enum" and k == "int" then
        return done(to.wide and "X.from(" .. c .. ")" or wrapped(c, to))
    elseif f == "int" and k == "real" then
        return done(wrapped(plain(e), to))
    elseif f == "real" and k == "real" then
        return done(wrapped(c, to))

    -- Times. As a number TIME is in milliseconds and LTIME in nanoseconds
    elseif LONG[f] and LONG[f] == to then
        return done("L.toLong(" .. c .. ")")
    elseif IS_LONG[f] and IS_LONG[f] == k then
        return done("L.toShort(" .. c .. ")")
    elseif (f == "dt" and (k == "date" or k == "tod")) then
        return done((k == "date" and "L.dateOf(" or "L.todOf(") .. c .. ")")
    elseif (f == "ldt" and (k == "ldate" or k == "ltod")) then
        return done((k == "ldate" and "L.ldateOf(" or "L.ltodOf(") .. c .. ")")
    elseif (f == "date" and k == "dt") or (f == "ldate" and k == "ldt") then
        return done(c)
    elseif f == "ldt" and (k == "date" or k == "tod") then
        return through(LONG[k])
    elseif f == "dt" and (k == "ldate" or k == "ltod") then
        return through(LONG.dt)
    elseif f == "time" and (k == "int" or k == "real") then
        return done(to.wide and "X.from(" .. c .. ")" or wrapped(c, to))
    elseif (f == "int" or f == "real") and k == "time" then
        return done(f == "int" and plain(e) or "L.round(" .. c .. ")")
    elseif f == "ltime" and (k == "int" or k == "real") then
        return convert({ c = c, t = LINT }, to, pos)
    elseif (f == "int" or f == "real") and k == "ltime" then
        return done(convert(e, LINT, pos).c)
    end
    fail(pos, "there is no conversion from " .. e.t.name .. " to " .. to.name)
end

local STD = {} -- name -> { params, make(args, pos), extend = parameter that repeats }

local function std(names, params, make, extend)
    for name in names:gmatch("%S+") do
        local list = {}
        for param in params:gmatch("%S+") do list[#list + 1] = param end
        STD[name] = { params = list, make = make, extend = extend }
    end
end

local function realFunction(code)
    return function(args, pos)
        need(args[1], isNumber, "a number", pos)
        local e = default(args[1])
        local t = e.t == LREAL and LREAL or REAL
        if isInt(e.t) and base(e.t).bits > 16 then t = LREAL end
        return { c = wrapped(code .. "(" .. coerce(e, t, pos).c .. ")", t), t = t }
    end
end

for name, code in pairs({
    SQRT = "math.sqrt", LN = "math.log", LOG = "L.log10", EXP = "math.exp", SIN = "math.sin", COS = "math.cos",
    TAN = "math.tan", ASIN = "math.asin", ACOS = "math.acos", ATAN = "math.atan",
}) do
    std(name, "IN", realFunction(code))
end

std("ATAN2", "Y X", function(args, pos)
    need(args[1], isNumber, "a number", pos)
    need(args[2], isNumber, "a number", pos)
    local a, b = default(args[1]), default(args[2])
    local t = commonType(a, b, pos)
    if isInt(t) then t = REAL end
    return { c = wrapped(("math.atan2(%s,%s)"):format(coerce(a, t, pos).c, coerce(b, t, pos).c), t), t = t }
end)

std("ABS", "IN", function(args, pos)
    need(args[1], function(t) return isNumber(t) or t == TIME or t == LTIME end, "a number", pos)
    local e = default(args[1])
    local t = base(e.t)
    if t.wide then return { c = t.signed and "X.abs(" .. e.c .. ")" or e.c, t = t } end
    if t == TIME then return { c = "math.abs(" .. e.c .. ")", t = TIME } end
    return { c = wrapped("math.abs(" .. e.c .. ")", t), t = t }
end)

std("TRUNC", "IN", function(args, pos) return convert(args[1], DINT, pos, "TRUNC") end)
std("MOVE", "IN", function(args) return default(args[1]) end)

local function chain(op)
    return function(args, pos)
        local result = args[1]
        for i = 2, #args do result = binary(op, result, args[i], pos) end
        return result
    end
end
for name, op in pairs({ ADD = "+", MUL = "*", AND = "AND", OR = "OR", XOR = "XOR" }) do
    std(name, "IN1 IN2", chain(op), "IN")
end
for name, op in pairs({ SUB = "-", DIV = "/", MOD = "MOD", EXPT = "**", NE = "<>" }) do
    std(name, "IN1 IN2", chain(op))
end
for name, op in pairs({ GT = ">", GE = ">=", EQ = "=", LE = "<=", LT = "<" }) do
    std(name, "IN1 IN2", function(args, pos)
        local parts = {}
        for i = 1, #args - 1 do parts[i] = binary(op, args[i], args[i + 1], pos).c end
        return { c = "(" .. table.concat(parts, " and ") .. ")", t = BOOL }
    end, "IN")
end

-- ADD_TIME and the like, and the same with long types
for name, spec in pairs({
    ADD_TIME = { "+", "time", "time" }, ADD_TOD_TIME = { "+", "tod", "time" }, ADD_DT_TIME = { "+", "dt", "time" },
    SUB_TIME = { "-", "time", "time" }, SUB_DATE_DATE = { "-", "date", "date" }, SUB_TOD_TIME = { "-", "tod", "time" },
    SUB_TOD_TOD = { "-", "tod", "tod" }, SUB_DT_TIME = { "-", "dt", "time" }, SUB_DT_DT = { "-", "dt", "dt" },
    MUL_TIME = { "*", "time" }, DIV_TIME = { "/", "time" }, MULTIME = { "*", "time" }, DIVTIME = { "/", "time" },
}) do
    local SHORT = { time = TIME, date = DATE, tod = TOD, dt = DT }
    local function define(as, kinds)
        std(as, "IN1 IN2", function(args, pos)
            local b = spec[3] and coerce(args[2], kinds[spec[3]], pos) or args[2]
            return binary(spec[1], coerce(args[1], kinds[spec[2]], pos), b, pos)
        end)
    end
    define(name, SHORT)
    define((name:gsub("_(%a+)", "_L%1")), LONG)
end

local function shift(code, bits)
    return function(args, pos)
        need(args[1], isBits, "BYTE, WORD, DWORD or LWORD", pos)
        need(args[2], isInt, "an integer", pos)
        local t = base(args[1].t)
        if t.wide then return { c = ("X.%s(%s,%s)"):format(code, args[1].c, plain(args[2])), t = t } end
        return { c = ("L.%s(%s,%s%s)"):format(code, args[1].c, plain(args[2]), bits and "," .. t.bits or ""), t = t }
    end
end
std("SHL", "IN N", shift("shl", true))
std("SHR", "IN N", shift("shr"))
std("ROL", "IN N", shift("rol", true))
std("ROR", "IN N", shift("ror", true))

-- Brings args[first..] to one type. With order set, 64 bit values are turned
-- into keys that Lua's < sorts correctly
local function unify(args, first, pos, order)
    local t = args[first].t
    for i = first, #args do
        if args[i].void then fail(pos, "this function has no result") end
        if args[i].t ~= t then t = commonType({ t = t, v = args[first].v }, args[i], pos) end
    end
    if isLiteral(t) then
        local widest = t == ANYREAL and REAL or INT
        for i = first, #args do
            if t == ANYINT then widest = commonType({ t = widest }, { t = literalDefault(args[i]) }, pos) end
        end
        t = widest
    end
    if t.k == "string" then t = ANYSTRING elseif t.k == "wstring" then t = ANYWSTRING end
    local keyed = order and base(t).wide and base(t).signed
    local codes = {}
    for i = first, #args do
        local code = coerce(args[i], t, pos).c
        codes[#codes + 1] = keyed and "X.key(" .. code .. ")" or code
    end
    return t, table.concat(codes, ","), keyed
end

local function ordered(t)
    return isLiteral(t) or (ELEMENTARY[t.name] ~= nil and t ~= BOOL and not isAggregate(t))
end

local function ordering2(code)
    return function(args, pos)
        for _, e in ipairs(args) do need(e, ordered, "something that can be ordered", pos) end
        if code == "L.clamp" then args = { args[2], args[1], args[3] } end
        local t, codes, keyed = unify(args, 1, pos, true)

        local result = code .. "(" .. codes .. ")"
        return { c = keyed and "X.key(" .. result .. ")" or result, t = t }
    end
end
std("MAX", "IN1 IN2", ordering2("L.max"), "IN")
std("MIN", "IN1 IN2", ordering2("L.min"), "IN")
std("LIMIT", "MN IN MX", ordering2("L.clamp"))

std("SEL", "G IN0 IN1", function(args, pos)
    local g = coerce(args[1], BOOL, pos)
    local t, codes = unify(args, 2, pos)
    return { c = "L.sel(" .. g.c .. "," .. codes .. ")", t = t }
end)

std("MUX", "K IN0 IN1", function(args, pos)
    need(args[1], isInt, "an integer", pos)
    local t, codes = unify(args, 2, pos)
    return { c = "L.mux(" .. plain(args[1]) .. "," .. codes .. ")", t = t }
end, "IN")

-- String functions work on STRING or WSTRING, not a mix
local function strings(args, params, pos)
    local wide
    for i, e in ipairs(args) do
        if (params[i] or "IN"):match("^IN") then
            local t = base(e.t)
            wide = wide or t.k == "wstring" or t.k == "wchar"
        end
    end
    return wide and ANYWSTRING or ANYSTRING
end

local function stringFunction(name, params, code, result)
    std(name, params, function(args, pos)
        local codes = {}
        local t = strings(args, STD[name].params, pos)
        for i, param in ipairs(STD[name].params) do
            if param:match("^IN") then
                codes[i] = coerce(args[i], t, pos).c
            else
                need(args[i], isInt, "an integer", pos)
                codes[i] = plain(args[i])
            end
        end
        return { c = code .. "(" .. table.concat(codes, ",") .. "," .. t.size .. ")", t = result or t }
    end)
end
stringFunction("LEN", "IN", "L.len", INT)
stringFunction("LEFT", "IN L", "L.left")
stringFunction("RIGHT", "IN L", "L.right")
stringFunction("MID", "IN L P", "L.mid")
stringFunction("INSERT", "IN1 IN2 P", "L.insert")
stringFunction("DELETE", "IN L P", "L.delete")
stringFunction("REPLACE", "IN1 IN2 L P", "L.replace")
stringFunction("FIND", "IN1 IN2", "L.find", INT)
std("CONCAT", "IN1 IN2", function(args, pos)
    local codes = {}
    local t = strings(args, {}, pos)
    for i, e in ipairs(args) do codes[i] = coerce(e, t, pos).c end
    return { c = "(" .. table.concat(codes, "..") .. ")", t = t }
end, "IN")

local function integers(args, first, last, pos)
    local codes = {}
    for i = first, last do
        need(args[i], isInt, "an integer", pos)
        codes[#codes + 1] = plain(args[i])
    end
    return "(" .. table.concat(codes, ",") .. ")"
end
std("CONCAT_DATE", "YEAR MONTH DAY", function(args, pos)
    return { c = "L.date" .. integers(args, 1, 3, pos), t = DATE }
end)
std("CONCAT_TOD", "HOUR MINUTE SECOND MILLISECOND", function(args, pos)
    return { c = "L.tod" .. integers(args, 1, 4, pos), t = TOD }
end)
std("CONCAT_LTOD", "HOUR MINUTE SECOND NANOSECOND", function(args, pos)
    return { c = "L.ltod" .. integers(args, 1, 4, pos), t = LONG.tod }
end)
std("CONCAT_DT", "YEAR MONTH DAY HOUR MINUTE SECOND MILLISECOND", function(args, pos)
    return { c = "(L.date" .. integers(args, 1, 3, pos) .. "+L.tod" .. integers(args, 4, 7, pos) .. ")", t = DT }
end)
std("CONCAT_LDT", "YEAR MONTH DAY HOUR MINUTE SECOND NANOSECOND", function(args, pos)
    return { c = "X.add(L.toLong(L.date" .. integers(args, 1, 3, pos) .. "),L.ltod" .. integers(args, 4, 7, pos) .. ")", t = LONG.dt }
end)
std("CONCAT_DATE_TOD", "IN1 IN2", function(args, pos)
    return { c = "(" .. coerce(args[1], DATE, pos).c .. "+" .. coerce(args[2], TOD, pos).c .. ")", t = DT }
end)
std("CONCAT_DATE_LTOD", "IN1 IN2", function(args, pos)
    return { c = "X.add(" .. coerce(args[1], LONG.date, pos).c .. "," .. coerce(args[2], LONG.tod, pos).c .. ")", t = LONG.dt }
end)
std("DAY_OF_WEEK", "IN", function(args, pos)
    return { c = "L.weekday(" .. coerce(args[1], DATE, pos).c .. ")", t = INT }
end)

std("IS_VALID", "IN", function(args, pos)
    need(args[1], function(t) return t.k == "real" end, "REAL or LREAL", pos)
    return { c = "(math.abs(" .. args[1].c .. ")<1/0)", t = BOOL } -- false for NaN as well
end)
std("IS_VALID_BCD", "IN", function(args, pos)
    need(args[1], isBits, "BYTE, WORD, DWORD or LWORD", pos)
    return { c = (base(args[1].t).wide and "X" or "L") .. ".isBCD(" .. args[1].c .. ")", t = BOOL }
end)

-- The PLC is little endian, so only the big endian ones do anything
for name, swaps in pairs({ TO_BIG_ENDIAN = true, FROM_BIG_ENDIAN = true, TO_LITTLE_ENDIAN = false, FROM_LITTLE_ENDIAN = false }) do
    std(name, "IN", function(args, pos)
        need(args[1], function(t) return isBits(t) or t.k == "int" end, "an integer or bit string", pos)
        local t = base(args[1].t)
        if not swaps then return args[1] end
        if t.wide then return { c = "L.swap(" .. args[1].c .. ",64)", t = t } end
        local unsigned = t.signed and args[1].c .. "%" .. 2 ^ t.bits or args[1].c
        return { c = wrapped("L.swap(" .. unsigned .. "," .. t.bits .. ")", t), t = t }
    end)
end

for name, side in pairs({ LOWER_BOUND = "lo", UPPER_BOUND = "hi" }) do
    std(name, "ARR DIM", function(args, pos)
        need(args[1], function(t) return t.k == "array" end, "an array", pos)
        need(args[2], isInt, "an integer", pos)
        return { c = ("L.bound(%s,%s,%q)"):format(args[1].c, plain(args[2]), side), t = DINT }
    end)
end

-- Functions with outputs look like user functions
local SPLIT = {}
for name, spec in pairs({
    SPLIT_DATE = { DATE, "YEAR MONTH DAY", "splitDate" },
    SPLIT_TOD = { TOD, "HOUR MINUTE SECOND MILLISECOND", "splitTod" },
    SPLIT_DT = { DT, "YEAR MONTH DAY HOUR MINUTE SECOND MILLISECOND", "splitDt" },
    SPLIT_LTOD = { LONG.tod, "HOUR MINUTE SECOND NANOSECOND", "splitLtod" },
    SPLIT_LDT = { LONG.dt, "YEAR MONTH DAY HOUR MINUTE SECOND NANOSECOND", "splitLdt" },
}) do
    local vars = { { name = "IN", text = "IN", section = "VAR_INPUT", type = spec[1] } }
    for output in spec[2]:gmatch("%S+") do
        -- Fits an INT, except for nanoseconds
        vars[#vars + 1] = { name = output, text = output, section = "VAR_OUTPUT", type = output == "NANOSECOND" and DINT or INT }
    end
    local byName = {}
    for _, v in ipairs(vars) do byName[v.name] = v end
    SPLIT[name] = { kind = "FUNCTION", text = name, vars = vars, scope = { vars = byName }, code = "L." .. spec[3] }
end

-- INT_TO_REAL, TO_REAL, REAL_TRUNC_INT, TRUNC_INT, WORD_BCD_TO_UINT, UINT_TO_BCD_WORD
local function conversionFunction(name)
    local how
    local from, to = name:match("^(.-)_BCD_TO_(.+)$")
    if from then
        how = "BCD_IN"
    else
        from, to = name:match("^(.-)_TO_BCD_(.+)$")
        if from then how = "BCD_OUT" end
    end
    if not from then
        from, to = name:match("^(.-)_?TRUNC_(.+)$")
        if from then how = "TRUNC" end
    end
    if not from then from, to = name:match("^(.-)_?TO_(.+)$") end
    if not from then return nil end

    local target, source = ELEMENTARY[to], ELEMENTARY[from]
    if not target or (from ~= "" and not source) then return nil end

    return {
        params = { "IN" },
        make = function(args, pos)
            local e = args[1]
            if e.void then fail(pos, "this function has no result") end
            if source then
                e = coerce(e, source.k == "string" and ANYSTRING or source.k == "wstring" and ANYWSTRING or source, pos)
            end
            return convert(e, target, pos, how)
        end,
    }
end

---------------------------------------------------------------------------
-- Calls
---------------------------------------------------------------------------

-- EN and ENO, unless the POU declares them itself
local function takeEnable(args, declared)
    local rest, en, eno = {}, nil, nil
    for _, arg in ipairs(args) do
        if arg.name == "EN" and not arg.out and not declared.EN then
            en = arg
        elseif arg.name == "ENO" and arg.out and not declared.ENO then
            eno = arg
        else
            rest[#rest + 1] = arg
        end
    end
    return rest, en, eno
end

-- Lua statement that stores an output (Lua code) into the variable after =>
local function storeOutput(arg, code, t)
    local target = place(arg.e, true)
    if arg.negated then
        if t ~= BOOL then fail(arg, "NOT only works on BOOL outputs") end
        code = "(not " .. code .. ")"
    end
    return target.set(coerce({ c = code, t = t }, target.t, arg).c)
end

local function callStandard(name, f, args, pos)
    local values = {}
    local count = #f.params
    if #args == 0 then fail(pos, name .. " needs inputs") end

    if args[1].name then
        for _, arg in ipairs(args) do
            if not arg.name then fail(arg, "name every input or none of them") end
            if arg.out then fail(arg, name .. " has no output " .. arg.name) end
            local slot
            for i, param in ipairs(f.params) do
                if param == arg.name then slot = i end
            end
            if not slot and f.extend then
                local n = tonumber(arg.name:match("^" .. f.extend .. "(%d+)$"))
                local last = tonumber(f.params[#f.params]:match("%d+$"))
                if n and n > last then slot = #f.params + n - last end
            end
            if not slot then fail(arg, name .. " has no input " .. arg.name) end
            if values[slot] then fail(arg, arg.name .. " is given twice") end
            values[slot] = expr(arg.e)
            count = math.max(count, slot)
        end
    else
        for i, arg in ipairs(args) do
            if arg.name then fail(arg, "name every input or none of them") end
            values[i] = expr(arg.e)
        end
        count = math.max(count, #args)
        if #args > #f.params and not f.extend then
            fail(pos, ("%s takes %d inputs, not %d"):format(name, #f.params, #args))
        end
    end

    -- MUX works with a single choice, the others need all their inputs
    for i = 1, count do
        if not values[i] and not (name:upper() == "MUX" and i == 3 and count == 3) then
            fail(pos, name .. " is missing input " .. (f.params[i] or f.extend .. i))
        end
    end
    return f.make(values, pos)
end

-- Calls a function or method. code is what to call, instance an extra first argument
local function callUser(pou, args, pos, code, instance)
    local byName, inputs, results = {}, {}, {}
    for _, v in ipairs(pou.vars) do
        if v.section == "VAR_INPUT" or v.section == "VAR_IN_OUT" then inputs[#inputs + 1] = v end
        if v.section == "VAR_OUTPUT" or v.section == "VAR_IN_OUT" then results[#results + 1] = v end
    end

    if args[1] and args[1].name then
        for _, arg in ipairs(args) do
            if not arg.name then fail(arg, "name every input or none of them") end
            if byName[arg.name] then fail(arg, arg.name .. " is given twice") end
            local v = pou.scope.vars[arg.name]
            local wanted = v and (arg.out and v.section == "VAR_OUTPUT"
                or not arg.out and (v.section == "VAR_INPUT" or v.section == "VAR_IN_OUT"))
            if not wanted then
                fail(arg, pou.text .. " has no " .. (arg.out and "output " or "input ") .. arg.name)
            end
            byName[arg.name] = arg
        end
    else
        local order = {}
        for _, v in ipairs(pou.vars) do
            if v.section == "VAR_INPUT" or v.section == "VAR_IN_OUT" or v.section == "VAR_OUTPUT" then order[#order + 1] = v end
        end
        for i, arg in ipairs(args) do
            if arg.name then fail(arg, "name every input or none of them") end
            if not order[i] then fail(arg, pou.text .. " doesn't take that many inputs") end
            byName[order[i].name] = arg
        end
        for _, v in ipairs(inputs) do
            if not byName[v.name] then
                fail(pos, ("%s takes %d inputs, not %d"):format(pou.text, #inputs, #args))
            end
        end
    end

    local codes, stores, names = { instance }, {}, { "r" }
    for _, v in ipairs(inputs) do
        local arg = byName[v.name]
        if not arg and v.section == "VAR_IN_OUT" then fail(pos, pou.text .. " is missing in/out " .. v.text) end
        local value
        if not arg then
            value = "nil" -- the function fills in its initial value
        elseif v.section == "VAR_IN_OUT" then
            local target = place(arg.e, not v.constant)
            if not fitsInOut(target.t, v.type) then fail(arg, "expected " .. v.type.name .. " but this is " .. target.t.name) end
            value = target.get
        elseif v.type.open then
            local array = place(arg.e)
            if not fitsInOut(array.t, v.type) then fail(arg, "expected " .. v.type.name .. " but this is " .. array.t.name) end
            value = "L.copy(" .. array.get .. ")"
        else
            value = coerce(expr(arg.e), v.type, arg).c
            if isAggregate(v.type) then value = "L.copy(" .. value .. ")" end
        end
        codes[#codes + 1] = value
    end
    for i, v in ipairs(results) do
        names[i + 1] = "r" .. i
        local arg = byName[v.name]
        if arg and v.section == "VAR_OUTPUT" then
            stores[#stores + 1] = storeOutput(arg, "r" .. i, v.type)
        elseif arg and not v.constant and not isAggregate(v.type) and not isInstance(v.type) then
            stores[#stores + 1] = place(arg.e, true).set("r" .. i)
        end
    end

    local call = code .. "(" .. table.concat(codes, ",") .. ")"
    local result = { t = pou.returnType or { k = "void", name = "nothing" }, void = not pou.returnType }
    if #stores == 0 then
        result.c = #results > 0 and "(" .. call .. ")" or call
    else
        result.c = ("(function() local %s=%s %s return r end)()"):format(
            table.concat(names, ","), call, table.concat(stores, " "))
    end
    return result
end

-- May the code being compiled use something of this class?
local function checkAccess(owner, access, pos, what)
    access = access or "PROTECTED"
    if access == "PUBLIC" then return end
    local class = scope.class
    if class == owner then return end
    if access == "PROTECTED" and class and derivesFrom(class.type, owner.type) then return end
    if access == "INTERNAL" and scope.space.name:sub(1, #owner.space.name) == owner.space.name then return end
    fail(pos, what .. " is " .. access .. " in " .. owner.text .. (access == "PROTECTED" and ", declare it PUBLIC to use it here" or ""))
end

local function findMethod(t, name)
    if t.k == "itf" then
        for _, m in ipairs(t.pou.methods) do
            if m.short == name then return m end
        end
        for _, parent in ipairs(t.pou.interfaces) do
            local m = findMethod(parent, name)
            if m then return m end
        end
        return nil
    end
    while t and t.pou do
        for _, m in ipairs(t.pou.methods) do
            if m.short == name then return m end
        end
        t = t.pou.base
    end
end

-- Returns the method's result, or nil if e isn't a method call
local function callMethod(e, args)
    local fn = e.fn
    if fn.k == "name" then
        local method = scope.class and findMethod(scope.class.type, fn.name)
        if not method then return nil end
        checkAccess(method.owner, method.access, e, fn.text)
        return callUser(method, args, e, "o:m_" .. method.short), method
    end

    if fn.e.k == "super" then
        local parent = scope.class and scope.class.base
        if not parent then fail(e, "SUPER needs a class that EXTENDS another") end
        local method = findMethod(parent, fn.name)
        if not method then fail(e, parent.name .. " has no method " .. fn.name) end
        if method.abstract then fail(e, method.text .. " is abstract") end
        checkAccess(method.owner, method.access, e, fn.name)
        return callUser(method, args, e, parent.code .. ".m_" .. method.short, "o"), method
    end

    local target = place(fn.e)
    local t = target.t
    if not isInstance(t) and t.k ~= "itf" then fail(e, t.name .. " has no methods") end
    local method = findMethod(t, fn.name)
    if not method then fail(e, t.name .. " has no method " .. fn.name) end
    if t.k == "itf" then return callUser(method, args, e, "L.get(" .. target.get .. "):m_" .. method.short), method end
    checkAccess(method.owner, method.access, e, fn.name)
    return callUser(method, args, e, target.get .. ":m_" .. method.short), method
end

-- The function a name or Namespace.Name stands for
local function findFunction(fn)
    local name = qualifiedName(fn)
    if not name then return nil end
    local root = fn
    while root.k == "field" do root = root.e end
    if root ~= fn and scope.vars[root.name] then return nil end
    return lookup(pous, name, fn), name
end

local function call(e)
    local args, en, eno = takeEnable(e.args, {})
    local pou, name = findFunction(e.fn)
    local result

    if e.fn.k == "name" and scope.vars[name] and isInstance(scope.vars[name].type) then
        fail(e, "function blocks have no result, call it on its own line and read " .. e.fn.text .. ".Q")
    end

    local ownMethod = e.fn.k == "name" and scope.class and findMethod(scope.class.type, name)
    if pou and pou.kind == "FUNCTION" and not ownMethod then
        if pou.scope.vars.EN or pou.scope.vars.ENO then args, en, eno = takeEnable(e.args, pou.scope.vars) end
        result = callUser(pou, args, e, "F." .. mangle(pou.name))
    elseif pou and not ownMethod then
        fail(e, pou.text .. " is a " .. pou.kind .. ", declare a variable of that type and use the variable")
    elseif e.fn.k == "name" and not ownMethod then
        if FB[name] then fail(e, e.fn.text .. " is a function block, declare a variable of that type and call the variable") end
        if SPLIT[name] then
            result = callUser(SPLIT[name], args, e, SPLIT[name].code)
        else
            local f = STD[name] or conversionFunction(name)
            if not f then fail(e, "there is no function " .. e.fn.text) end
            result = callStandard(e.fn.text, f, args, e)
        end
    elseif e.fn.k == "name" or e.fn.k == "field" then
        result = callMethod(e, args)
    else
        fail(e, "this can't be used as a function")
    end

    if en or eno then
        result = default(result)
        local enable = en and coerce(expr(en.e), BOOL, en).c or "true"
        local skipped = result.void and "nil" or initialCode(result.t, nil, e)
        result = {
            c = ("(function() if not %s then %s return %s end local r=%s %s return r end)()"):format(
                enable, eno and storeOutput(eno, "false", BOOL) or "", skipped,
                result.c, eno and storeOutput(eno, "true", BOOL) or ""),
            t = result.t, void = result.void,
        }
    end
    return result
end

-- Statement that calls a function block instance
local function callFb(instance, t, callArgs, pos)
    local args, en, eno = takeEnable(callArgs, t.pins)
    local lines, after = {}, {}
    local given = {}

    for i, arg in ipairs(args) do
        local pin
        if arg.name then
            pin = t.pins[arg.name]
            if not pin or (pin.section == "VAR_OUTPUT") ~= arg.out
                or (pin.section ~= "VAR_INPUT" and pin.section ~= "VAR_OUTPUT" and pin.section ~= "VAR_IN_OUT") then
                fail(arg, t.name .. " has no " .. (arg.out and "output " or "input ") .. arg.name)
            end
        else
            if args[1].name then fail(arg, "name every input or none of them") end
            pin = t.inputs[i]
            if not pin then fail(arg, t.name .. " only has " .. #t.inputs .. " inputs") end
        end
        if given[pin.name] then fail(arg, pin.name .. " is given twice") end
        given[pin.name] = true

        if arg.out then
            after[#after + 1] = storeOutput(arg, "f." .. pin.name, pin.type)
        elseif pin.section == "VAR_IN_OUT" then
            local target = place(arg.e, not pin.constant)
            if not fitsInOut(target.t, pin.type) then
                fail(arg, "expected " .. pin.type.name .. " but this is " .. target.t.name)
            end
            lines[#lines + 1] = "f." .. pin.name .. "=" .. target.get
            if not pin.constant and not isAggregate(pin.type) and not isInstance(pin.type) then
                after[#after + 1] = target.set("f." .. pin.name)
            end
            after[#after + 1] = "f." .. pin.name .. "=nil"
        else
            local code = coerce(expr(arg.e), pin.type, arg).c
            if isAggregate(pin.type) then
                lines[#lines + 1] = "L.assign(f." .. pin.name .. "," .. code .. ")"
            else
                lines[#lines + 1] = "f." .. pin.name .. "=" .. code
            end
        end
    end
    for _, pin in ipairs(t.inputs) do
        if pin.section == "VAR_IN_OUT" and not given[pin.name] then
            fail(pos, t.name .. " is missing in/out " .. pin.name)
        end
    end

    -- Through the instance, so a VAR_IN_OUT or reference runs the actual type's body
    local run = t.standard and t.code .. ".run(f)" or "f:run()"
    local body = table.concat(lines, " ") .. " " .. run .. " " .. table.concat(after, " ")
    if en or eno then
        body = ("if %s then %s %s else %s end"):format(en and coerce(expr(en.e), BOOL, en).c or "true", body,
            eno and storeOutput(eno, "true", BOOL) or "", eno and storeOutput(eno, "false", BOOL) or "")
    end
    return "do local f=" .. instance .. " " .. body .. " end"
end

---------------------------------------------------------------------------
-- Variables and expressions
---------------------------------------------------------------------------

local SIZE_BITS = { X = 1, B = 8, W = 16, D = 32, L = 64 }
local SIZE_TYPE = { X = BOOL, B = ELEMENTARY.BYTE, W = ELEMENTARY.WORD, D = ELEMENTARY.DWORD, L = ELEMENTARY.LWORD }

local function cannotWrite(v)
    if v.constant then return "a constant" end
    if v.section == "VAR_INPUT" then return "an input" end
    if v.address and v.address.area == "I" then return "a physical input" end
end

-- A variable at an address
local function handle(code, t)
    return {
        t = t, get = code .. ".get()", ref = "L.refHandle(" .. code .. ")",
        set = function(value) return code .. ".set(" .. value .. ")" end,
    }
end

-- A variable in a table. Arrays and structures are filled in place, so
-- references to their parts stay good
local function slot(container, key, t)
    local named = key:match("^[%a_][%w_]*$") -- not an index like L.index(...)
    local code = container .. (named and "." .. key or "[" .. key .. "]")
    return {
        t = t, get = code,
        ref = "L.ref(" .. container .. "," .. (named and '"' .. key .. '"' or key) .. ")",
        set = function(value)
            if isAggregate(t) then return "L.assign(" .. code .. "," .. value .. ")" end
            return code .. "=" .. value
        end,
    }
end

local function indexCode(e, t, array)
    local i = expr(e.i)
    if i.void or not isInt(i.t) then fail(e.i, "array index must be an integer, not " .. i.t.name) end
    if t.open then return "L.vindex(" .. array .. "," .. plain(i) .. ")" end
    if i.v then
        if i.v < t.from or i.v > t.to then
            fail(e.i, ("array index %s is outside %d..%d"):format(tostring(i.v), t.from, t.to))
        end
        return numberCode(i.v)
    end
    return ("L.index(%s,%s,%s)"):format(plain(i), numberCode(t.from), numberCode(t.to))
end

local function placeVariable(v, e, writing)
    if writing and cannotWrite(v) then fail(e, "can't write to " .. e.text .. ", it's " .. cannotWrite(v)) end
    if v.io and v.type.k == "array" then fail(e, e.text .. " is at an address, use its elements one at a time") end
    if v.io then return handle(v.code, v.type) end
    if v.code == "o" or not v.container then
        return { t = v.type, get = v.code, set = function(value) return "L.assign(" .. v.code .. "," .. value .. ")" end }
    end
    local p = slot(v.container, v.field, v.type)
    if v.constant or v.section == "VAR_IN_OUT" or v.section == "VAR_TEMP" or v.container == "s" then
        p.ref = nil
        p.refProblem = v.constant and "a constant" or v.section == "VAR_IN_OUT" and "a VAR_IN_OUT" or "a temporary variable"
    end
    return p
end

-- Something that can be read and, if writing is set, assigned to
function place(e, writing)
    if e.k == "name" then
        local v = scope.vars[e.name]
        if not v then
            if globals[e.name] then fail(e, e.text .. " is global, declare it in VAR_EXTERNAL to use it here") end
            fail(e, e.text .. " isn't declared")
        end
        return placeVariable(v, e, writing)
    elseif e.k == "this" then
        if not scope.class then fail(e, "THIS is only for classes and function blocks") end
        return { t = scope.class.type, get = "o" }
    elseif e.k == "dir" then
        if e.size == "*" then fail(e, e.addr .. " is only for declarations") end
        if writing and e.area == "I" then fail(e, "can't write to " .. e.addr .. ", it's a physical input") end
        local t = SIZE_TYPE[e.size]
        local code = addresses[e.addr]
        if not code then
            code = "io[" .. #located + 1 .. "]"
            located[#located + 1] = ("%s=plc.at(%q,%q)"):format(code, e.addr, t.name)
            addresses[e.addr] = code
        end
        return handle(code, t)
    elseif e.k == "deref" then
        local ref = expr(e.e)
        if ref.t.k ~= "ref" then fail(e, ref.t.name .. " isn't a reference") end
        local t = ref.t.to
        local code = "L.get(" .. ref.c .. ")"
        return {
            t = t, get = code, ref = ref.c,
            set = function(value)
                if isAggregate(t) then return "L.assign(" .. code .. "," .. value .. ")" end
                return "L.put(" .. ref.c .. "," .. value .. ")"
            end,
        }
    elseif e.k == "index" then
        if e.e.k == "name" then
            local v = scope.vars[e.e.name]
            if v and v.io and v.type.k == "array" then
                if writing and cannotWrite(v) then fail(e, "can't write to " .. e.e.text .. ", it's " .. cannotWrite(v)) end
                return handle(v.code .. "[" .. indexCode(e, v.type) .. "]", v.type.of)
            end
        end
        local parent = place(e.e, writing)
        local t = base(parent.t)
        if isString(t) then -- one character
            local i = expr(e.i)
            if not isInt(i.t) then fail(e.i, "string position must be an integer, not " .. i.t.name) end
            return {
                t = t.size == 2 and ELEMENTARY.WCHAR or ELEMENTARY.CHAR,
                get = ("L.getChar(%s,%s,%d)"):format(parent.get, plain(i), t.size),
                set = function(value)
                    return parent.set(("L.setChar(%s,%s,%s,%d)"):format(parent.get, plain(i), value, t.size))
                end,
            }
        end
        if t.k ~= "array" then fail(e, t.name .. " isn't an array") end
        local p = slot(parent.get, indexCode(e, t, parent.get), t.of)
        if parent.refProblem then p.ref, p.refProblem = nil, parent.refProblem end
        return p
    elseif e.k == "field" then
        if e.e.k == "super" then fail(e, "SUPER is only for calling methods") end
        local parent = place(e.e)
        local t = parent.t
        if t.k == "struct" then
            if writing then place(e.e, true) end
            local f = t.fields[e.name]
            if not f then fail(e, t.name .. " has no field " .. e.name) end
            if t.layout then
                local where = ("%q,%d,%s"):format(base(f.type).name, f.byte, f.bit or "nil")
                return {
                    t = f.type, get = ("L.peek(%s,%s)"):format(parent.get, where),
                    set = function(value) return ("L.poke(%s,%s,%s)"):format(parent.get, where, value) end,
                }
            end
            local p = slot(parent.get, e.name, f.type)
            if parent.refProblem then p.ref, p.refProblem = nil, parent.refProblem end
            return p
        elseif isInstance(t) then
            local v = t.pins[e.name]
            local isPin = v and (v.section == "VAR_INPUT" or v.section == "VAR_OUTPUT")
            if not v or v.section == "VAR_TEMP" or v.section == "VAR_IN_OUT" or v.section == "VAR_EXTERNAL" then
                fail(e, t.name .. " has no " .. (t.k == "fb" and "input or output " or "variable ") .. e.name)
            end
            if not isPin and not scope.open then checkAccess(v.owner, v.access, e, e.name) end
            if writing then
                if e.e.k ~= "this" and v.section == "VAR_OUTPUT" then fail(e, "can't write to " .. e.name .. ", it's an output") end
                if e.e.k == "this" and v.section == "VAR_INPUT" then fail(e, "can't write to " .. e.name .. ", it's an input") end
                if v.constant then fail(e, "can't write to " .. e.name .. ", it's a constant") end
                if v.address and v.address.area == "I" then fail(e, "can't write to " .. e.name .. ", it's a physical input") end
            end
            if v.partial then return handle(parent.get .. "." .. e.name, v.type) end
            if v.io then return handle(v.code, v.type) end
            local p = slot(parent.get, e.name, v.type)
            if v.constant then p.ref, p.refProblem = nil, "a constant" end
            return p
        end
        fail(e, t.name .. " has no fields")
    elseif e.k == "part" then
        local parent = place(e.e, writing)
        local t, bits = base(parent.t), SIZE_BITS[e.size]
        if t.k ~= "bit" or bits >= t.bits then fail(e, "can't take part of a " .. parent.t.name) end
        if type(e.n) ~= "number" or (e.n + 1) * bits > t.bits then
            fail(e, ("%s has no %s%s"):format(t.name, e.size, tostring(e.n)))
        end
        local lib = t.wide and "X" or "bit32"
        local shift = e.n * bits
        local code = ("%s.extract(%s,%d,%d)"):format(lib, parent.get, shift, bits)
        return {
            t = SIZE_TYPE[e.size], get = bits == 1 and "(" .. code .. "==1)" or code,
            set = function(value)
                if bits == 1 then value = "(" .. value .. ") and 1 or 0" end
                return parent.set(("%s.replace(%s,%s,%d,%d)"):format(lib, parent.get, value, shift, bits))
            end,
        }
    end
    if writing then fail(e, "expected a variable") end
    local value = expr(e)
    if value.void then fail(e, "this function has no result") end
    return { t = value.t, get = "(" .. value.c .. ")" }
end

function expr(e)
    if e.k == "lit" then
        if e.type == NULL then return { c = "false", t = NULL } end
        return constant(e.v, e.type)
    elseif e.k == "typed" then
        local value = constant(e.e.v, e.e.type)
        if not isLiteral(value.t) and value.t.k ~= e.type.k and e.type.k ~= "char" and e.type.k ~= "wchar" then
            fail(e, "bad " .. e.type.name .. " literal")
        end
        return coerce(value, e.type, e)
    elseif e.k == "enum" then
        local decl = lookup(types, e.type, e)
        if decl then resolveType(node(e, "name", { name = e.type, text = e.type })) end
        local value = decl and decl.values and decl.values[e.name]
        if not decl or not decl.values then fail(e, e.type .. " isn't an enumeration") end
        if not value then fail(e, decl.text .. " has no value " .. e.name) end
        return constant(value, decl.type)
    elseif e.k == "bin" then
        return binary(e.op, expr(e.a), expr(e.b), e)
    elseif e.k == "un" then
        return unary(e.op, expr(e.e), e)
    elseif e.k == "call" then
        return call(e)
    elseif e.k == "super" then
        fail(e, "SUPER is only for calls")
    elseif e.k == "ref" then
        local p = place(e.e)
        if not p.ref then fail(e, "can't make a reference to " .. (p.refProblem or "this")) end
        return { c = p.ref, t = resolveType(node(e, "refto", { resolved = p.t })) }
    elseif e.k == "name" then
        local v = scope.vars[e.name]
        if not v then
            local owners = enumNames[e.name]
            if owners and #owners > 1 then
                fail(e, e.text .. " is in several enumerations, write " .. owners[1].text .. "#" .. e.text)
            elseif owners then
                return constant(owners[1].value, owners[1].type)
            end
        elseif v.value ~= nil then
            return constant(v.value, v.type)
        end
    end
    local p = place(e)
    return { c = p.get, t = p.t }
end

---------------------------------------------------------------------------
-- Declarations
---------------------------------------------------------------------------

local function constantInt(e, what)
    local value = expr(e)
    if not value.v or not isInt(value.t) then fail(e, what .. " must be a constant integer") end
    return value.v
end

local function constantNumber(e, what)
    local v = constantInt(e, what)
    if type(v) ~= "number" then fail(e, what .. " is too big") end
    return v
end

local function arrayOf(from, to, of)
    local name = from and ("ARRAY[%d..%d] OF %s"):format(from, to, of.name) or "ARRAY[*] OF " .. of.name
    if isString(of) then name = name .. "[" .. of.len .. "]" end
    if not shared[name] or shared[name].of ~= of then
        shared[name] = { k = "array", name = name, from = from, to = to, of = of, open = not from }
    end
    return shared[name]
end

-- The values of an enumeration, for type t
local function defineValues(items, t, values, text, numbered)
    local nextValue, first = 0, nil
    for _, item in ipairs(items) do
        if values[item.name] ~= nil then fail(item.pos, item.name .. " is listed twice") end
        if item.e then
            nextValue = numbered and constantNumber(item.e, "enumeration value") or coerce(expr(item.e), t, item.pos).v
            if nextValue == nil then fail(item.pos, "the value must be constant") end
        elseif not numbered and not isInt(t) and not isBits(t) then
            fail(item.pos, item.name .. " needs a value")
        end
        values[item.name] = nextValue
        if first == nil then first = nextValue end
        enumNames[item.name] = enumNames[item.name] or {}
        table.insert(enumNames[item.name], { type = t, value = nextValue, text = text })
        if type(nextValue) == "number" then nextValue = nextValue + 1 end
    end
    return first
end

local SIZES = { X = 0, B = 1, W = 2, D = 4, L = 8 }

local function structType(decl)
    local t = { k = "struct", name = decl.text, code = "T." .. mangle(decl.name), fields = {}, order = {} }
    local n = decl.node
    for _, f in ipairs(n.fields) do
        if t.fields[f.name] then fail(f.pos, f.name .. " is declared twice") end
        local ft, init = resolveType(f.type)
        if ft.open then fail(f.pos, "ARRAY[*] is only for inputs and in/outs") end
        local entry = { name = f.name, type = ft, init = f.init or init, pos = f.pos }
        if f.address then
            local e = base(ft)
            local bits = ELEMENTARY[e.name] == e and e.bits
            if not bits or bits ~= SIZE_BITS[f.address.size] then
                fail(f.address, ft.name .. " doesn't fit %" .. f.address.v)
            end
            t.layout = true
            entry.byte = f.address.index * math.max(SIZES[f.address.size], 1)
            entry.bit = f.address.bit
            if entry.bit and entry.bit > 7 then fail(f.address, "a byte only has bits 0 to 7") end
        end
        t.fields[f.name] = entry
        t.order[#t.order + 1] = entry
    end

    if n.overlap and not t.layout then fail(decl.pos, "OVERLAP needs fields with AT") end
    if t.layout then
        local used = {}
        t.size = 0
        for _, f in ipairs(t.order) do
            if not f.byte then fail(f.pos, "either every field has AT or none of them") end
            local width = math.max(base(f.type).bits / 8, 1)
            t.size = math.max(t.size, f.byte + math.ceil(width))
            for bit = f.byte * 8 + (f.bit or 0), f.byte * 8 + (f.bit or 0) + base(f.type).bits - 1 do
                if used[bit] and not n.overlap then fail(f.pos, f.name .. " overlaps " .. used[bit] .. ", use STRUCT OVERLAP") end
                used[bit] = f.name
            end
        end
    end
    return t
end

-- Returns the type and the initial value that comes with it, if any
function resolveType(n, decl)
    if n.k == "array" then
        local t = resolveType(n.of)
        if t.open then fail(n, "ARRAY[*] can't be inside another array") end
        for i = #n.dims, 1, -1 do
            local dim = n.dims[i]
            if not dim[1] then
                t = arrayOf(nil, nil, t)
            else
                if t.open then fail(n, "use * for every dimension or none") end
                local from, to = constantNumber(dim[1], "array bound"), constantNumber(dim[2], "array bound")
                if from > to then fail(dim[1], "array bounds are the wrong way around") end
                t = arrayOf(from, to, t)
            end
        end
        return t
    elseif n.k == "string" then
        local plainType = ELEMENTARY[n.of]
        local len = constantNumber(n.len, "string length")
        if len < 1 or len > 65535 then fail(n, "bad string length") end
        if len == plainType.len then return plainType end
        local key = n.of .. len
        shared[key] = shared[key] or { k = plainType.k, name = n.of, len = len, size = plainType.size }
        return shared[key]
    elseif n.k == "sub" then
        local t = base(resolveType(n.of))
        local from, to = constantInt(n.from, "range"), constantInt(n.to, "range")
        if t.k ~= "int" then fail(n, "a range needs an integer type") end
        if from > to or from < t.min or to > t.max then fail(n, "bad range for " .. t.name) end
        local name = ("%s(%s..%s)"):format(t.name, tostring(from), tostring(to))
        shared[name] = shared[name] or { k = "sub", base = t, min = from, max = to, name = name, first = from > 0 and from or to < 0 and to or 0 }
        return shared[name], nil
    elseif n.k == "refto" then
        local target = n.resolved or resolveType(n.to)
        -- One type per target, so they can be compared
        shared[target] = shared[target] or { k = "ref", name = "REF_TO " .. target.name, to = target }
        return shared[target]
    elseif n.k == "enum" then
        if not n.resolved then -- "a, b : (x, y)" comes here twice
            n.resolved = { k = "enum", name = decl and decl.text or "enumeration" }
            n.values = {}
            n.resolved.first = defineValues(n.items, n.resolved, n.values, n.resolved.name, true)
        end
        if decl then decl.values = n.values end
        return n.resolved
    elseif n.k == "values" then
        if not decl then fail(n, "named values must be declared in a TYPE block") end
        local t = resolveType(n.of)
        decl.values = {}
        local first = defineValues(n.items, t, decl.values, decl.text, false)
        return t, node(n, "lit", { v = first, type = t })
    end

    if ELEMENTARY[n.name] then return ELEMENTARY[n.name] end
    if FB[n.name] then return FB[n.name] end
    local pou = lookup(pous, n.name, n)
    if pou then
        if not pou.type or pou.kind == "PROGRAM" then fail(n, n.text .. " is a " .. pou.kind .. ", not a type") end
        return pou.type
    end

    local found = lookup(types, n.name, n)
    if not found then fail(n, "there is no type " .. n.text) end
    if not found.type then
        if found.busy then fail(found.pos, found.text .. " contains itself") end
        found.busy = true
        within({ vars = globals, space = found.space }, function()
            if found.node.k == "struct" then
                found.type = structType(found)
            else
                local t, init = resolveType(found.node, found)
                found.type, found.init = t, found.init or init
                if not found.values and found.node.k == "name" then -- an alias has the same values
                    local original = lookup(types, found.node.name, n)
                    found.values = original and original.values
                end
            end
        end)
        found.busy = false
    end
    return found.type, found.init
end

local function isConstant(e)
    if e.k == "lit" or e.k == "typed" or e.k == "enum" then return true end
    if e.k == "un" then return isConstant(e.e) end
    if e.k == "bin" then return isConstant(e.a) and isConstant(e.b) end
    if e.k == "ref" then return true end -- fixed for as long as the program runs
    if e.k == "call" then
        if e.fn.k ~= "name" or findFunction(e.fn) then return false end
        for _, arg in ipairs(e.args) do
            if arg.out or not isConstant(arg.e) then return false end
        end
        return true
    end
    return e.k == "name" and expr(e).v ~= nil
end

local function fieldInits(items, find, what)
    local parts, seen = {}, {}
    for _, item in ipairs(items) do
        local f = find(item.name)
        if not f then fail(item.pos, what .. " has no " .. item.name) end
        if seen[item.name] then fail(item.pos, item.name .. " is given twice") end
        seen[item.name] = true
        parts[#parts + 1] = { f, initialCode(f.type, item.init, item.pos) }
    end
    return parts
end

local function pokes(parts)
    local codes = {}
    for i, part in ipairs(parts) do
        local f = part[1]
        codes[i] = ("L.poke(m,%q,%d,%s,%s)"):format(base(f.type).name, f.byte, f.bit or "nil", part[2])
    end
    return table.concat(codes, " ")
end

-- Lua code that makes a fresh initial value
function initialCode(t, init, pos)
    if t.k == "array" then
        if t.open then return "false" end
        local dims, of = {}, t
        local total = 1
        while of.k == "array" do
            dims[#dims + 1] = ("{%d,%d}"):format(of.from, of.to)
            total = total * (of.to - of.from + 1)
            of = of.of
        end
        local values = "nil"
        if init then
            if init.k ~= "arrayinit" then fail(init, "expected a list of values like [1, 2, 3]") end
            local parts, count = {}, 0
            local function add(items)
                for _, item in ipairs(items) do
                    if item.init and item.init.k == "arrayinit" then -- one list per row is fine too
                        for _ = 1, item.count do add(item.init.items) end
                    else
                        count = count + item.count
                        parts[#parts + 1] = ("{%d,function() return %s end}"):format(item.count, initialCode(of, item.init, init))
                    end
                end
            end
            add(init.items)
            if count > total then fail(init, ("%d values for %d elements"):format(count, total)) end
            values = "{" .. table.concat(parts, ",") .. "}"
        end
        return ("L.array({%s},function() return %s end,%s)"):format(table.concat(dims, ","), initialCode(of, nil, pos), values)
    elseif t.k == "struct" or isInstance(t) then
        if t.pou and t.pou.abstract then fail(pos, t.name .. " is abstract, use a class that extends it") end
        local new = t.k == "struct" and t.code .. "()" or t.code .. ".new()"
        if not init then return new end
        if init.k ~= "structinit" then fail(init, "expected values like (name := value)") end
        local parts = fieldInits(init.items, function(name)
            if t.k == "struct" then return t.fields[name] end
            local pin = t.pins[name]
            if not pin or pin.section == "VAR_IN_OUT" or pin.section == "VAR_EXTERNAL" or pin.section == "VAR_TEMP" or pin.io then return nil end
            if pin.section == "VAR" then checkAccess(pin.owner, pin.access, init, name) end
            return pin
        end, t.name)
        if t.layout then return "(function() local m=" .. new .. " " .. pokes(parts) .. " return m end)()" end
        local codes = {}
        for i, part in ipairs(parts) do codes[i] = part[1].name .. "=" .. part[2] end
        return ("L.init(%s,{%s})"):format(new, table.concat(codes, ","))
    end

    if init then
        if init.k == "arrayinit" or init.k == "structinit" then fail(init, "expected a " .. t.name) end
        local value = expr(init)
        if value.v == nil and not isConstant(init) and value.t.k ~= "fb" and value.t.k ~= "class" then
            fail(init, "initial values must be constant")
        end
        return coerce(value, t, init).c
    end
    if t.k == "ref" or t.k == "itf" then return "false" end
    if t.k == "enum" or t.k == "sub" then return valueCode(t.first, t) end
    if isString(t) then return '""' end
    if t.k == "char" or t.k == "wchar" then return stringCode(("\0"):rep(t.size)) end
    if t == BOOL then return "false" end
    if t.wide then return "X.zero" end
    return "0"
end

-- Lua code that binds a variable to an address
local function addressCode(address, t, init, pos)
    if t.k == "struct" and t.layout then
        if address.size == "X" then fail(address, "a structure starts at a whole byte") end
        return ("plc.view(%q,%d)"):format(address.v, t.size)
    end
    local element = t.k == "array" and t.of or t
    local elementary = base(element)
    local bits = ELEMENTARY[elementary.name] == elementary and elementary.bits
    if not bits then fail(address, t.name .. " can't be placed at an address") end
    if bits ~= SIZE_BITS[address.size] then fail(address, t.name .. " doesn't fit " .. address.v) end

    if t.k == "array" then
        if init then fail(init, "an array at an address can't have initial values") end
        return ("L.array({{%d,%d}},(function() local i=-1 return function() i=i+1 return plc.at(%q,%q,nil,i) end end)())")
            :format(t.from, t.to, address.v, elementary.name)
    end
    if init and address.area == "I" then fail(init, "a physical input can't have an initial value") end
    return ("plc.at(%q,%q,%s)"):format(address.v, elementary.name, init and initialCode(t, init, pos) or "nil")
end

local function bindAddress(v)
    if v.address.size == "*" then
        v.io, v.partial = true, true -- each instance has its own, see VAR_CONFIG
        return
    end
    local code = "io[" .. #located + 1 .. "]"
    local binding = addressCode(v.address, v.type, v.init, v.pos)
    located[#located + 1] = code .. "=" .. binding
    v.code, v.located = code, true
    if v.type.k == "struct" then
        v.container, v.field = "io", tostring(#located)
        if v.init then
            -- Structures get their values on every start
            local parts = fieldInits(v.init.items or fail(v.init, "expected values like (name := value)"),
                function(name) return v.type.fields[name] end, v.type.name)
            located[#located] = "do local m=" .. binding .. " " .. pokes(parts) .. " " .. code .. "=m end"
        end
    else
        v.io = true
    end
end

-- Gives every declared variable its type and the Lua code that reaches it
local function declare(list, vars, container, owner)
    for _, v in ipairs(list) do
        if vars[v.name] and vars[v.name].owner == owner then fail(v.pos, v.text .. " is declared twice") end
        if ELEMENTARY[v.name] then fail(v.pos, v.text .. " is a type and can't be a variable") end
        local typeInit
        v.type, typeInit = resolveType(v.typeNode)
        v.init = v.init or typeInit
        v.container, v.field = container, v.name
        v.code = container .. "." .. v.name
        v.line, v.col = v.pos.line, v.pos.col
        v.owner = owner

        if v.type.open and v.section ~= "VAR_IN_OUT" and v.section ~= "VAR_INPUT" then
            fail(v.pos, "ARRAY[*] is only for inputs and in/outs")
        end
        if v.type.open and v.section == "VAR_INPUT" and scope.pou.kind ~= "FUNCTION" and scope.pou.kind ~= "METHOD" then
            fail(v.pos, "ARRAY[*] must be a VAR_IN_OUT here")
        end
        if v.edge then
            if v.type ~= BOOL or v.section ~= "VAR_INPUT" then fail(v.pos, v.edge .. " is only for BOOL inputs") end
            v.field = v.name .. "_e"
            v.code = container .. "." .. v.field
        end
        if v.section == "VAR_IN_OUT" and v.init and not typeInit then fail(v.pos, "an in/out can't have an initial value") end

        if v.section == "VAR_EXTERNAL" then
            if v.init and v.init ~= typeInit then fail(v.init, "a VAR_EXTERNAL can't have an initial value") end
            local g = globals[v.name]
            if g then
                if g.type ~= v.type then fail(v.pos, v.text .. " is " .. g.type.name .. " in VAR_GLOBAL") end
                if g.constant and not v.constant then fail(v.pos, v.text .. " is constant, use VAR_EXTERNAL CONSTANT") end
                v.code, v.io, v.value, v.address, v.container, v.field = g.code, g.io, g.value, g.address, g.container, g.field
            else
                -- Not declared here, so it's a name from io.csv on the PLC
                local t = base(v.type)
                if not ELEMENTARY[t.name] then fail(v.pos, "there is no global " .. v.text) end
                local key = "tag " .. v.name
                if not addresses[key] then
                    addresses[key] = "io[" .. #located + 1 .. "]"
                    located[#located + 1] = ("%s=plc.tag(%q,%q)"):format(addresses[key], v.name, t.name)
                end
                v.code, v.io = addresses[key], true
            end
        elseif v.address then
            bindAddress(v)
        elseif v.constant and v.section ~= "VAR_IN_OUT" then
            if not v.init then fail(v.pos, "constant " .. v.text .. " needs a value") end
            if not isAggregate(v.type) and not isInstance(v.type) then
                v.value = coerce(expr(v.init), v.type, v.init).v
            end
        end
        vars[v.name] = v
    end
end

---------------------------------------------------------------------------
-- Statements
---------------------------------------------------------------------------

local out -- finished lines
local function emit(line) out[#out + 1] = line end

local statements

local function condition(e)
    return coerce(expr(e), BOOL, e).c
end

local function loop(kind, body)
    labels = labels + 1
    local l = { label = "c" .. labels, kind = kind }
    loops[#loops + 1] = l
    emit("L.tick()")
    emit("do")
    statements(body)
    emit("end")
    if l.continued then emit("::" .. l.label .. "::") end
    loops[#loops] = nil
end

local function returnCode()
    local pou = scope.pou
    if pou.kind ~= "FUNCTION" and pou.kind ~= "METHOD" then return "return" end
    local values = { pou.returnType and "s." .. pou.short or "nil" }
    for _, v in ipairs(pou.vars) do
        if v.section == "VAR_OUTPUT" or v.section == "VAR_IN_OUT" then values[#values + 1] = "s." .. v.name end
    end
    return "return " .. table.concat(values, ",")
end

local STATEMENT = {}

function STATEMENT.assign(s)
    local target = place(s.target, true)
    if isInstance(target.t) then fail(s, "function blocks and classes can't be assigned, use REF_TO") end
    if target.t.k == "array" and target.t.open then fail(s, "an ARRAY[*] can't be assigned as a whole") end
    emit(target.set(coerce(expr(s.e), target.t, s.e).c))
end

-- a ?= b gives NULL if b isn't what a is for
function STATEMENT.attempt(s)
    local target = place(s.target, true)
    local value = expr(s.e)
    local t, from = target.t, value.t
    if t.k ~= "ref" and t.k ~= "itf" then fail(s, "?= is for references and interfaces") end
    if from == NULL then
        emit(target.set("false"))
        return
    end
    if isInstance(from) then value = { c = "L.self(" .. value.c .. ")" } elseif from.k ~= "ref" and from.k ~= "itf" then
        fail(s.e, "expected a reference, interface or instance but this is " .. from.name)
    end
    local wanted = t.k == "ref" and t.to or t
    if wanted.pou then
        emit(target.set(("L.attempt(%s,%q)"):format(value.c, wanted.pou.name)))
    else
        emit(target.set(from == t and value.c or "false"))
    end
end

function STATEMENT.callstat(s)
    local e = s.call
    if e.fn.k == "super" then
        local class = scope.class
        if not class or not class.base or class.kind ~= "FUNCTION_BLOCK" then fail(s, "SUPER() needs a function block that EXTENDS another") end
        if #e.args > 0 then fail(s, "SUPER() takes no inputs") end
        emit(class.base.code .. ".run(o)")
        return
    end

    -- An instance, unless it's the name of a function or method
    local instance
    if e.fn.k == "name" then
        instance = scope.vars[e.fn.name] and place(e.fn)
    elseif e.fn.k == "field" then
        if e.fn.e.k ~= "super" and not findFunction(e.fn) then
            local parent = place(e.fn.e)
            if parent.t.k ~= "itf" and not (isInstance(parent.t) and findMethod(parent.t, e.fn.name)) then instance = place(e.fn) end
        end
    else
        instance = place(e.fn)
    end
    if instance then
        if instance.t.k ~= "fb" then fail(s, "this can't be called") end
        emit(callFb(instance.get, instance.t, e.args, s))
    else
        emit("local _=" .. call(e).c)
    end
end

STATEMENT["if"] = function(s)
    for i, branch in ipairs(s.branches) do
        emit((i == 1 and "if " or "elseif ") .. condition(branch.cond) .. " then")
        statements(branch.body)
    end
    if s.otherwise then
        emit("else")
        statements(s.otherwise)
    end
    emit("end")
end

function STATEMENT.case(s)
    local selector = default(expr(s.e))
    if selector.void then fail(s.e, "this function has no result") end
    local t = base(selector.t)
    if t.k ~= "int" and t.k ~= "enum" and not isBits(t) then fail(s.e, "CASE needs an integer or enumeration") end

    local function label(e)
        local value = coerce(expr(e), t, e)
        if value.v == nil then fail(e, "CASE labels must be constant") end
        return value
    end

    emit("do local k=" .. selector.c)
    for i, branch in ipairs(s.branches) do
        local tests = {}
        for _, l in ipairs(branch.labels) do
            local from = label(l.from)
            if l.to then
                local to = label(l.to)
                if from.v > to.v then fail(l.from, "range is the wrong way around") end
                tests[#tests + 1] = "(" .. ordering(t, "k", ">=", from.c) .. " and " .. ordering(t, "k", "<=", to.c) .. ")"
            else
                tests[#tests + 1] = "k==" .. from.c
            end
        end
        emit((i == 1 and "if " or "elseif ") .. table.concat(tests, " or ") .. " then")
        statements(branch.body)
    end
    if s.otherwise then
        emit("else")
        statements(s.otherwise)
    end
    emit("end end")
end

STATEMENT["for"] = function(s)
    local var = place(s.var, true)
    local t = base(var.t)
    if t.k ~= "int" then fail(s.var, "the loop variable must be an integer") end
    local from = coerce(expr(s.from), t, s.from)
    local to = coerce(expr(s.to), t, s.to)

    -- BY may be negative even if the variable can't be
    local by = s.by and expr(s.by) or constant(1, ANYINT)
    if by.void or not isInt(by.t) then fail(s.by, "BY must be an integer") end
    if by.v == 0 then fail(s.by, "BY can't be 0") end
    local set = function(code) return var.set(coerce({ c = code, t = t }, var.t, s.var).c) end

    if t.wide then
        local down
        if by.v then
            down = by.v < 0
        elseif base(by.t).signed then
            down = "down"
        else
            down = false
        end
        local step = by.v and valueCode(by.v, LINT) or base(by.t).wide and by.c or "X.from(" .. by.c .. ")"
        emit(("do local i,e,b=%s,%s,%s"):format(from.c, to.c, step))
        if not by.v then
            emit('if b==X.zero then L.fault("FOR loop with BY 0") end')
            emit("local down=X.num(b)<0")
        end
        local up, back = ordering(t, "i", "<=", "e"), ordering(t, "i", ">=", "e")
        emit(set("i"))
        emit("while " .. (down == "down" and "(not down and " .. up .. " or down and " .. back .. ")" or down and back or up) .. " do")
        loop("for", s.body)
        emit("local n=X.add(i,b)")
        -- Wrapped around, so that was the last one
        local over, under = ordering(t, "n", "<", "i"), ordering(t, "n", ">", "i")
        emit("if " .. (down == "down" and "(not down and " .. over .. " or down and " .. under .. ")" or down and under or over) .. " then break end")
        emit("i=n")
        if var.t.k == "sub" then
            emit("if " .. ordering(t, "i", "<", valueCode(var.t.min, t)) .. " or " .. ordering(t, "i", ">", valueCode(var.t.max, t)) .. " then break end")
        end
        emit(set("i"))
        emit("end end")
        return
    end

    -- i counts separately so a loop to the end of the type's range still stops
    emit(("do local i,e,b=%s,%s,%s"):format(from.c, to.c, by.v and numberCode(by.v) or plain(by)))
    if not by.v then emit('if b==0 then L.fault("FOR loop with BY 0") end') end
    emit(set("i"))
    if by.v then
        emit("while i" .. (by.v > 0 and "<=" or ">=") .. "e do")
    else
        emit("while b>0 and i<=e or b<0 and i>=e do")
    end
    loop("for", s.body)
    emit("i=i+b")
    -- Left at the first value past the end, if its type can hold that
    emit(("if i>=%s and i<=%s then %s end"):format(numberCode(var.t.min), numberCode(var.t.max), set("i")))
    emit("end end")
end

STATEMENT["while"] = function(s)
    emit("while " .. condition(s.cond) .. " do")
    loop("while", s.body)
    emit("end")
end

STATEMENT["repeat"] = function(s)
    emit("repeat")
    loop("repeat", s.body)
    emit("until " .. condition(s.cond))
end

function STATEMENT.exit(s)
    if #loops == 0 then fail(s, "EXIT is only for loops") end
    emit("break")
end

STATEMENT["continue"] = function(s)
    if #loops == 0 then fail(s, "CONTINUE is only for loops") end
    loops[#loops].continued = true
    emit("goto " .. loops[#loops].label)
end

STATEMENT["return"] = function() emit(returnCode()) end

function statements(body)
    for _, s in ipairs(body) do
        -- A block per statement keeps break, goto and return legal anywhere
        emit("do L.line=" .. s.line)
        STATEMENT[s.k](s)
        emit("end")
    end
end

---------------------------------------------------------------------------
-- Whole program
---------------------------------------------------------------------------

-- Types of everything a POU is built from: base class and interfaces
local function resolveParents(pou, trail)
    if pou.interfaces then return end
    if trail[pou] then fail(pou, pou.text .. " extends itself") end
    trail[pou] = true
    pou.interfaces = {}
    within({ vars = globals, space = pou.space }, function()
        for _, n in ipairs(pou.extends or {}) do
            local t = resolveType(n)
            if t.standard then fail(n, "standard function blocks can't be extended") end
            local wanted = pou.kind == "INTERFACE" and "itf" or pou.kind == "CLASS" and "class" or "fb"
            if t.k ~= wanted and not (wanted == "fb" and t.k == "class") then fail(n, pou.text .. " can't extend " .. t.name) end
            pou.interfaces, trail[pou] = nil, true
            resolveParents(t.pou, trail)
            pou.interfaces = {}
            if t.k == "itf" then
                pou.parents = pou.parents or {}
                table.insert(pou.parents, t)
            else
                if t.pou.final then fail(n, t.name .. " is final") end
                pou.base = t
            end
        end
        for _, n in ipairs(pou.implements or {}) do
            local t = resolveType(n)
            if t.k ~= "itf" then fail(n, t.name .. " isn't an interface") end
            table.insert(pou.interfaces, t)
        end
        for _, t in ipairs(pou.parents or {}) do table.insert(pou.interfaces, t) end
    end)
    trail[pou] = nil
end

local function prepareFunction(pou, vars, class)
    pou.scope = { vars = vars, pou = pou, class = class, space = pou.space }
    scope = pou.scope
    if pou.returnNode then
        pou.returnType, pou.returnInit = resolveType(pou.returnNode)
        if isInstance(pou.returnType) then fail(pou, "a function can't return an instance, use REF_TO") end
        if pou.returnType.open then fail(pou, "a function can't return ARRAY[*]") end
    end
    for _, v in ipairs(pou.vars) do
        if v.retain then fail(v.pos, "functions can't have RETAIN variables") end
        if v.address then fail(v.pos, "functions can't have variables at an address") end
    end
    declare(pou.vars, vars, "s", pou)
    for _, v in ipairs(pou.vars) do
        if isInstance(v.type) and v.section ~= "VAR_IN_OUT" and v.section ~= "VAR_EXTERNAL" then
            fail(v.pos, "functions keep no state, so they can't contain instances")
        end
    end
    if pou.returnType then
        if vars[pou.short] and vars[pou.short].owner == pou then fail(pou, pou.text .. " is also a variable") end
        vars[pou.short] = {
            name = pou.short, text = pou.text, type = pou.returnType, owner = pou,
            code = "s." .. pou.short, container = "s", field = pou.short,
        }
    end
end

local function preparePou(pou)
    if pou.prepared or pou.kind == "INTERFACE" then
        for _, m in ipairs(pou.kind == "INTERFACE" and pou.methods or {}) do prepareFunction(m, {}, nil) end
        return
    end
    pou.prepared = true
    if pou.kind == "FUNCTION" then return prepareFunction(pou, {}, nil) end

    -- Starts with everything from the base class
    pou.allVars = {}
    pou.scope = { vars = {}, pou = pou, class = pou, space = pou.space }
    if pou.base then
        preparePou(pou.base.pou)
        for _, v in ipairs(pou.base.pou.allVars) do
            pou.allVars[#pou.allVars + 1] = v
            if v.access ~= "PRIVATE" then pou.scope.vars[v.name] = v end
        end
    end
    local inherited = {}
    for _, v in ipairs(pou.allVars) do inherited[v.name] = true end

    for _, v in ipairs(pou.vars) do
        if pou.kind ~= "PROGRAM" and v.address and v.address.size ~= "*" then
            fail(v.pos, "only programs can have variables at a fixed address, use %" .. v.address.area .. "* and VAR_CONFIG")
        end
        if inherited[v.name] and v.section ~= "VAR_EXTERNAL" then fail(v.pos, v.text .. " already exists in " .. pou.base.name) end
    end
    scope = pou.scope
    declare(pou.vars, pou.scope.vars, "o", pou)
    for _, v in ipairs(pou.vars) do pou.allVars[#pou.allVars + 1] = v end

    for _, v in ipairs(pou.allVars) do
        pou.type.pins[v.name] = v
        if v.section == "VAR_INPUT" or v.section == "VAR_IN_OUT" then table.insert(pou.type.inputs, v) end
        if isInstance(v.type) and v.section == "VAR_INPUT" then fail(v.pos, "pass instances with VAR_IN_OUT, REF_TO or an interface") end
    end

    local seen = {}
    for _, m in ipairs(pou.methods) do
        if seen[m.short] then fail(m, m.short .. " is declared twice") end
        seen[m.short] = true
        local vars = {}
        for name, v in pairs(pou.scope.vars) do vars[name] = v end
        prepareFunction(m, vars, pou)
    end
end

local function sameSignature(a, b)
    if a.returnType ~= b.returnType then return false end
    local function pins(m)
        local list = {}
        for _, v in ipairs(m.vars) do
            if v.section == "VAR_INPUT" or v.section == "VAR_OUTPUT" or v.section == "VAR_IN_OUT" then list[#list + 1] = v end
        end
        return list
    end
    local x, y = pins(a), pins(b)
    if #x ~= #y then return false end
    for i, v in ipairs(x) do
        if v.name ~= y[i].name or v.section ~= y[i].section or v.type ~= y[i].type then return false end
    end
    return true
end

-- Overrides, abstract methods and interfaces
local function checkClass(pou)
    for _, m in ipairs(pou.methods) do
        local before = pou.base and findMethod(pou.base, m.short)
        if before and before.access == "PRIVATE" then before = nil end
        if m.override and not before then fail(m, "there is no " .. m.short .. " to override") end
        if before then
            if not m.override then fail(m, m.short .. " needs OVERRIDE, it is already in " .. before.owner.text) end
            if before.final then fail(m, m.short .. " is final in " .. before.owner.text) end
            if (before.access or "PROTECTED") ~= (m.access or "PROTECTED") then fail(m, m.short .. " must stay " .. (before.access or "PROTECTED")) end
            if not sameSignature(m, before) then fail(m, m.short .. " doesn't match the one in " .. before.owner.text) end
        end
        if m.abstract and not pou.abstract then fail(m, "only an ABSTRACT class can have abstract methods") end
        if m.abstract and #m.body > 0 then fail(m, "an abstract method has no body") end
    end

    local function checkInterface(t)
        for _, wanted in ipairs(t.pou.methods) do
            local m = findMethod(pou.type, wanted.short)
            if not m and not pou.abstract then fail(pou, pou.text .. " is missing " .. wanted.short .. " from " .. t.name) end
            if m and m.access ~= "PUBLIC" then fail(m, m.short .. " must be PUBLIC, it is in interface " .. t.name) end
            if m and not sameSignature(m, wanted) then fail(m, m.short .. " doesn't match the one in " .. t.name) end
        end
        for _, parent in ipairs(t.pou.interfaces) do checkInterface(parent) end
    end

    local class = pou
    while class do
        for _, t in ipairs(class.interfaces) do checkInterface(t) end
        if not pou.abstract then
            for _, m in ipairs(class.methods) do
                if m.abstract and findMethod(pou.type, m.short) == m then
                    fail(pou, pou.text .. " doesn't implement " .. m.short .. " from " .. class.text)
                end
            end
        end
        class = class.base and class.base.pou
    end
end

-- Variables that live in the instance table
local function isStored(v)
    return not v.io and not v.located and v.section ~= "VAR_EXTERNAL" and v.section ~= "VAR_IN_OUT"
end

local function checkNesting(pou, trail)
    if trail[pou] then fail(pou, pou.text .. " contains itself") end
    trail[pou] = true
    for _, v in ipairs(pou.allVars) do
        local t = v.type
        while t.k == "array" do t = t.of end
        if t.pou and isInstance(t) and v.section ~= "VAR_IN_OUT" and v.section ~= "VAR_EXTERNAL" then
            checkNesting(t.pou, trail)
        end
    end
    trail[pou] = nil
end

local function writeFunction(pou, code)
    scope, loops = pou.scope, {}
    local params = {}
    if pou.kind == "METHOD" then params[1] = "o" end
    local first = #params
    for _, v in ipairs(pou.vars) do
        if v.section == "VAR_INPUT" or v.section == "VAR_IN_OUT" then params[#params + 1] = "p" .. #params + 1 end
    end
    emit("function " .. code .. "(" .. table.concat(params, ",") .. ")")
    emit("local s={}")
    local n = first
    for _, v in ipairs(pou.vars) do
        if v.section == "VAR_INPUT" or v.section == "VAR_IN_OUT" then
            n = n + 1
            emit("s." .. v.name .. "=" .. params[n])
            if v.section == "VAR_INPUT" then
                emit(("if %s==nil then s.%s=%s end"):format(params[n], v.name, initialCode(v.type, v.init, v.pos)))
            end
        elseif isStored(v) then
            emit("s." .. v.name .. "=" .. initialCode(v.type, v.init, v.pos))
        end
    end
    if pou.returnType then emit("s." .. pou.short .. "=" .. initialCode(pou.returnType, pou.returnInit, pou)) end
    statements(pou.body)
    emit(returnCode())
    emit("end")
end

local function writePou(pou)
    if pou.kind == "INTERFACE" then return end
    emit("")
    emit("-- " .. pou.kind .. " " .. pou.text)
    if pou.kind == "FUNCTION" then return writeFunction(pou, "F." .. mangle(pou.name)) end

    scope, loops = pou.scope, {}
    local code = pou.type.code
    emit("function " .. code .. ".init(o)")
    if pou.base then emit(pou.base.code .. ".init(o)") end
    for _, v in ipairs(pou.vars) do
        if isStored(v) then emit("o." .. v.name .. "=" .. initialCode(v.type, v.init, v.pos)) end
        if v.edge then emit(("o.%s_e=false o.%s_m=false"):format(v.name, v.name)) end
    end
    emit("return o")
    emit("end")
    emit("function " .. code .. ".new() return " .. code .. ".init(setmetatable({}," .. code .. ")) end")

    if pou.kind ~= "CLASS" then
        emit("function " .. code .. ".run(o)")
        for _, v in ipairs(pou.vars) do
            if v.section == "VAR_TEMP" then emit("o." .. v.name .. "=" .. initialCode(v.type, v.init, v.pos)) end
            if v.edge then
                local level = (v.edge == "F_EDGE" and "not o." or "o.") .. v.name
                emit(("o.%s_e=%s and not o.%s_m o.%s_m=%s"):format(v.name, level, v.name, v.name, level))
            end
        end
        statements(pou.body)
        emit("end")
    end
    for _, m in ipairs(pou.methods) do
        if not m.abstract then writeFunction(m, code .. ".m_" .. m.short) end
    end
end

-- Calls f(code, path) for a variable, or each element if it's an array
local function eachElement(t, code, path, f)
    if t.k ~= "array" then return f(t, code, path) end
    for i = t.from, t.to do
        eachElement(t.of, code .. "[" .. numberCode(i) .. "]", path .. "[" .. i .. "]", f)
    end
end

-- Every RETAIN variable below an instance. The type is part of the name so a
-- changed declaration starts fresh
local function collectRetained(list, path, code, vars, all)
    for _, v in ipairs(vars) do
        if isStored(v) and not v.constant then
            if v.retain or (all and v.section ~= "VAR_TEMP") then
                list[#list + 1] = ("{%q,%s,%q}"):format(path .. v.name .. ":" .. v.type.name, code, v.name)
            else
                local t = v.type
                while t.k == "array" do t = t.of end
                local inside = {}
                if t.pou and isInstance(t) then collectRetained(inside, "", "", t.pou.allVars) end
                if #inside > 0 then
                    eachElement(v.type, code .. "." .. v.name, path .. v.name, function(_, elementCode, elementPath)
                        collectRetained(list, elementPath .. ".", elementCode, t.pou.allVars)
                    end)
                end
            end
        end
    end
end

-- Finds %I* variables that VAR_CONFIG didn't place
local function checkPlaced(placed, code, path, vars, pos)
    for _, v in ipairs(vars) do
        if v.partial and not placed[code .. "." .. v.name] then
            fail(v.pos, "VAR_CONFIG doesn't give " .. path .. v.name .. " an address")
        end
        if isStored(v) then
            local t = v.type
            while t.k == "array" do t = t.of end
            if t.pou and isInstance(t) then
                eachElement(v.type, code .. "." .. v.name, path .. v.name, function(_, elementCode, elementPath)
                    checkPlaced(placed, elementCode, elementPath .. ".", t.pou.allVars, pos)
                end)
            end
        end
    end
end

local function taskArgs(task)
    local result = { priority = 0 }
    for _, arg in ipairs(task.args) do
        if arg.name == "INTERVAL" then
            local value = coerce(expr(arg.e), TIME, arg).v
            if not value or value < 0 then fail(arg, "INTERVAL must be a constant TIME") end
            if value > 0 then result.interval = value end
        elseif arg.name == "PRIORITY" then
            result.priority = constantNumber(arg.e, "PRIORITY")
        elseif arg.name == "SINGLE" then
            result.single = condition(arg.e)
        else
            fail(arg, "a TASK has SINGLE, INTERVAL and PRIORITY")
        end
    end
    return result
end

-- VAR_CONFIG and VAR_ACCESS paths may start with the resource
local function withoutResource(path, resource)
    if path.k == "name" then return path end
    if path.e and path.e.k == "name" and path.e.name == resource and path.k == "field" and not scope.vars[resource] then
        return node(path, "name", { name = path.name, text = path.name })
    end
    if path.e then path.e = withoutResource(path.e, resource) end
    return path
end

local function writePlaced(config, entry, placed)
    local path = withoutResource(entry.path, config.resource)
    if path.k ~= "field" then fail(path, "expected program.variable") end
    local parent = place(path.e)
    local v = isInstance(parent.t) and parent.t.pins[path.name]
    if not v then fail(path, parent.t.name .. " has no variable " .. path.name) end
    local t = resolveType(entry.type)
    if t ~= v.type then fail(path, path.name .. " is " .. v.type.name) end
    if v.partial then
        local address = entry.address
        if not address or address.size == "*" then fail(path, path.name .. " needs an address") end
        if address.area ~= v.address.area then fail(address, path.name .. " must be in %" .. v.address.area) end
        local code = parent.get .. "." .. path.name
        emit(code .. "=" .. addressCode(address, t, entry.init or v.init, path))
        placed[code] = true
    else
        if entry.address then fail(entry.address, path.name .. " isn't declared with AT %I*, %Q* or %M*") end
        if not entry.init then fail(path, "nothing to do for " .. path.name) end
        emit(parent.get .. "." .. path.name .. "=" .. initialCode(t, entry.init, path))
    end
end

local function compile(text, name)
    source = name
    warnings = {}
    local unit = parse(text)

    types, enumNames, pous, globals, located, addresses, shared = {}, {}, {}, {}, {}, {}, {}
    labels, loops, out = 0, {}, {}

    local function newName(item, pos)
        if ELEMENTARY[item.name] or FB[item.name] or STD[item.name] or SPLIT[item.name] then
            fail(pos, item.text .. " is a standard name")
        end
        if types[item.name] or pous[item.name] then fail(pos, item.text .. " is declared twice") end
    end
    for _, decl in ipairs(unit.types) do
        newName(decl, decl.pos)
        types[decl.name] = decl
    end
    for _, pou in ipairs(unit.pous) do
        newName(pou, pou)
        pous[pou.name] = pou
        local kind = ({ FUNCTION_BLOCK = "fb", PROGRAM = "fb", CLASS = "class", INTERFACE = "itf" })[pou.kind]
        if kind then
            pou.type = { k = kind, name = pou.text, code = "F." .. mangle(pou.name), inputs = {}, pins = {}, pou = pou }
        end
    end

    -- Constants first, types may use them for array bounds
    local topSpace = { name = "", using = {} }
    local globalScope = { vars = globals, pou = { kind = "CONFIGURATION" }, space = topSpace }
    scope = globalScope
    local constants, variables = {}, {}
    for _, v in ipairs(unit.globals) do table.insert(v.constant and constants or variables, v) end
    declare(constants, globals, "G")
    for _, decl in ipairs(unit.types) do
        within({ vars = globals, space = decl.space }, resolveType, node(decl.pos, "name", { name = decl.pos.v, text = decl.text }))
    end
    for _, pou in ipairs(unit.pous) do resolveParents(pou, {}) end
    declare(variables, globals, "G")
    for _, pou in ipairs(unit.pous) do preparePou(pou) end
    for _, pou in ipairs(unit.pous) do
        if pou.type and pou.kind ~= "INTERFACE" then
            checkClass(pou)
            checkNesting(pou, {})
        end
    end

    -- Structures
    for _, decl in ipairs(unit.types) do
        if decl.node.k == "struct" then
            scope = { vars = globals, space = decl.space, pou = globalScope.pou }
            local t = decl.type
            if t.layout then
                local parts = {}
                for _, f in ipairs(t.order) do
                    if f.init then parts[#parts + 1] = { f, initialCode(f.type, f.init, f.pos) } end
                end
                emit("function " .. t.code .. "() local m=L.layout(" .. t.size .. ") " .. pokes(parts) .. " return m end")
            else
                local fields = {}
                for _, f in ipairs(t.order) do
                    fields[#fields + 1] = f.name .. "=" .. initialCode(f.type, f.init, f.pos)
                end
                emit("function " .. t.code .. "() return {" .. table.concat(fields, ",") .. "} end")
            end
        end
    end
    for _, pou in ipairs(unit.pous) do
        if pou.type and pou.kind ~= "INTERFACE" then emit(pou.type.code .. "={} L.class(" .. pou.type.code .. ")") end
    end
    for _, pou in ipairs(unit.pous) do writePou(pou) end

    -- Inheritance, base classes first
    emit("")
    local extended = {}
    local function extend(pou)
        if extended[pou] then return end
        extended[pou] = true
        if pou.base then extend(pou.base.pou) end
        local names = { ("%q"):format(pou.name) }
        local function add(t)
            names[#names + 1] = ("%q"):format(t.pou.name)
            for _, parent in ipairs(t.pou.interfaces) do add(parent) end
        end
        for _, t in ipairs(pou.interfaces) do add(t) end
        emit(("L.extend(%s,%s,{%s})"):format(pou.type.code, pou.base and pou.base.code or "nil", table.concat(names, ",")))
    end
    for _, pou in ipairs(unit.pous) do
        if pou.type and pou.kind ~= "INTERFACE" then extend(pou) end
    end

    -- Globals, instances and tasks
    scope, loops = globalScope, {}
    for _, v in ipairs(unit.globals) do
        if v.partial then fail(v.pos, "a global needs a full address") end
        if isStored(v) then emit("G." .. v.name .. "=" .. initialCode(v.type, v.init, v.pos)) end
    end

    local config = unit.config or { tasks = {}, programs = {}, placed = {}, access = {} }
    local tasks = {}
    for _, task in ipairs(config.tasks) do
        if tasks[task.name] then fail(task, task.name .. " is declared twice") end
        tasks[task.name] = taskArgs(task)
    end
    if not unit.config then
        for _, pou in ipairs(unit.pous) do
            if pou.kind == "PROGRAM" then
                config.programs[#config.programs + 1] = node(pou, "instance", {
                    name = pou.name, program = { name = pou.name, text = pou.text }, args = {},
                })
            end
        end
    end
    if #config.programs == 0 then fail({ line = 1, col = 1 }, "there is no PROGRAM to run") end

    -- Paths in VAR_CONFIG and VAR_ACCESS can reach into any instance
    local configScope = { vars = {}, pou = globalScope.pou, space = topSpace, open = true }
    for key, v in pairs(globals) do configScope.vars[key] = v end

    local retained, used, seen = {}, {}, {}
    collectRetained(retained, "", "G", unit.globals)
    for _, instance in ipairs(config.programs) do
        local pou = pous[instance.program.name]
        if not pou or pou.kind ~= "PROGRAM" then fail(instance, "there is no PROGRAM " .. instance.program.text) end
        if seen[instance.name] then fail(instance, instance.name .. " is declared twice") end
        seen[instance.name], used[pou], instance.pou = true, true, pou
        emit("P." .. instance.name .. "=" .. pou.type.code .. ".new()")
        collectRetained(retained, instance.name .. ".", "P." .. instance.name, pou.allVars, instance.retain)
        configScope.vars[instance.name] = {
            name = instance.name, text = instance.name, type = pou.type, container = "P", field = instance.name,
            code = "P." .. instance.name,
        }
    end

    scope = configScope
    local placed = {}
    for _, entry in ipairs(config.placed) do writePlaced(config, entry, placed) end
    for _, instance in ipairs(config.programs) do
        checkPlaced(placed, "P." .. instance.name, instance.name .. ".", instance.pou.allVars, instance)
    end
    local access = {}
    for _, entry in ipairs(config.access) do
        local target = place(withoutResource(entry.path, config.resource))
        local t = resolveType(entry.type)
        if target.t ~= t and not (entry.path.k == "dir" and base(t).bits == target.t.bits) then
            fail(entry.pos, "this is " .. target.t.name .. ", not " .. t.name)
        end
        access[#access + 1] = ("[%q]={type=%q,get=function() return %s end,set=%s},"):format(entry.name, t.name, target.get,
            entry.write and target.set and "function(value) " .. target.set("value") .. " end" or "nil")
    end

    scope = globalScope
    local runs = {}
    for i, instance in ipairs(config.programs) do
        local task = { priority = math.huge }
        if instance.task then
            task = tasks[instance.task.v]
            if not task then fail(instance.task, "there is no TASK " .. instance.task.text) end
        end
        runs[i] = {
            order = i, priority = task.priority,
            code = ("{interval=%s,single=%s,run=function() %s end},"):format(
                task.interval and numberCode(task.interval) or "nil",
                task.single and "function() return " .. task.single .. " end" or "nil",
                callFb("P." .. instance.name, instance.pou.type, instance.args, instance)),
        }
    end
    for _, pou in ipairs(unit.pous) do
        if pou.kind == "PROGRAM" and not used[pou] then warnAt(pou, pou.text .. " is never run") end
    end
    table.sort(runs, function(a, b)
        if a.priority ~= b.priority then return a.priority < b.priority end
        return a.order < b.order
    end)

    emit("")
    emit("local retained={" .. table.concat(retained, ",") .. "}")
    emit("return {")
    emit("source=" .. stringCode(name) .. ",")
    emit("access={" .. table.concat(access, "\n") .. "},")
    emit("tasks={")
    for _, run in ipairs(runs) do emit(run.code) end
    emit("},")
    emit("save=function() local d={} for _,r in ipairs(retained) do d[r[1]]=L.snapshot(r[2][r[3]]) end return d end,")
    emit("restore=function(d) for _,r in ipairs(retained) do L.merge(r[2],{[r[3]]=d[r[1]]}) end end,")
    emit("}")

    local head = {
        "-- Made by st.lua from " .. name:gsub("%c", "?") .. ", edit that instead",
        "local L,plc=...",
        "local X,W,F,T,G,P,io=L.int64,L.wrap,{},{},{},{},{}",
    }
    for _, line in ipairs(located) do head[#head + 1] = line end
    return table.concat(head, "\n") .. "\n" .. table.concat(out, "\n") .. "\n"
end

---------------------------------------------------------------------------
-- Command line
---------------------------------------------------------------------------

local input, output = ...
if not input then
    print("Usage: st <file.st> [output]")
    return
end

local inputPath = shell.resolve(input)
if not fs.exists(inputPath) and fs.exists(inputPath .. ".st") then inputPath = inputPath .. ".st" end
if not fs.exists(inputPath) or fs.isDir(inputPath) then
    printError(input .. " not found")
    return
end
if not inputPath:lower():match("%.st$") then
    printError("Expected a .st file")
    return
end

local outputPath = shell.resolve(output or "routine.lua")
if fs.isDir(outputPath) then outputPath = fs.combine(outputPath, "routine.lua") end

local file = assert(fs.open(inputPath, "r"))
local text = file.readAll():gsub("\r\n?", "\n")
file.close()

local ok, result = pcall(compile, text, fs.getName(inputPath))
if not ok then
    if type(result) ~= "table" or not result.st then error(result, 0) end
    printError(("%s:%d:%d: %s"):format(fs.getName(inputPath), result.line, result.col, result.message))
    return
end

-- Never hand the PLC something it can't load
local chunk, message = load(result, "=routine.lua", "t", {})
if not chunk then
    printError("Bug in st.lua, please report: " .. message)
    return
end

for _, warning in ipairs(warnings) do printError("Warning: " .. warning) end

local routine, reason = fs.open(outputPath, "w")
if not routine then
    printError("Can't write /" .. outputPath .. ": " .. reason)
    return
end
routine.write(result)
routine.close()
print("Compiled " .. fs.getName(inputPath) .. " to /" .. outputPath)
