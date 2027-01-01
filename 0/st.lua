-- Compiles Structured Text into routine.lua for the PLC
-- Usage: st <file.st> [output]

local libst = require("libst")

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

local ok, result, warnings = pcall(libst.compile, text, fs.getName(inputPath))
if not ok then
    if type(result) ~= "table" or not result.st then error(result, 0) end
    printError(("%s:%d:%d: %s"):format(fs.getName(inputPath), result.line, result.col, result.message))
    return
end

-- Never hand the PLC something it can't load
local chunk, message = load(result, "=routine.lua", "t", {})
if not chunk then
    printError("Bug in libst.lua, please report: " .. message)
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
