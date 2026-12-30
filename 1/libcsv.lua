-- Horrendously written CSV library specifically for the PLC
local COLUMNS = { "id", "func", "addr", "datatype", "default", "name", "comment" }
local REQUIRED = 4

local module = {}

local function trim(str)
    return (str:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function splitLine(line)
    local fields = {}
    local start = 1

    while #fields < #COLUMNS - 1 do
        local comma = line:find(",", start, true)
        if not comma then break end
        fields[#fields + 1] = trim(line:sub(start, comma - 1))
        start = comma + 1
    end

    fields[#fields + 1] = trim(line:sub(start))
    return fields
end

function module.loadIO(path)
    local points = {}
    local lineNumber = 0

    for line in io.lines(path) do
        lineNumber = lineNumber + 1

        if line:match("%S") and not line:match("^%s*#") and not line:match("^%s*peripheral%s*,") then
            local fields = splitLine(line)
            local point = { line = lineNumber }

            for i, column in ipairs(COLUMNS) do
                local value = fields[i]
                if value == "" then value = nil end
                if not value and i <= REQUIRED then
                    error(path .. ":" .. lineNumber .. ": missing " .. column, 0)
                end
                point[column] = value
            end

            points[#points + 1] = point
        end
    end

    return points
end

return module