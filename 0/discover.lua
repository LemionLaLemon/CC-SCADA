-- discover       lists every PLC and its tags
-- discover 1     only PLC 1
local libplc = require("libplc")

local only = ...
if only and not tonumber(only) then
    print("Usage: discover [unit]")
    return
end

local lines = {}
local function add(...) lines[#lines + 1] = string.format(...) end

local plcs = only and { { unit = tonumber(only) } } or libplc.find()
if #plcs == 0 then printError("No PLCs answered") end

for _, plc in ipairs(plcs) do
    if plc.name then add("%s (unit %d) running %s", plc.name, plc.unit, plc.program) end
    local ok, tags = pcall(libplc.tags, plc.unit)
    if not ok then
        add("  %s", tags)
    else
        for _, tag in ipairs(tags) do
            add("  %s %s %s, %s %d", tag.name, tag.type, tag.addr, tag.table, tag.address)
        end
    end
end

local _, height = term.getCursorPos()
textutils.pagedPrint(table.concat(lines, "\n"), math.max(height - 2, 1))
