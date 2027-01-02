local cw, ch = term.getSize()
---@type basalt
local basalt

local hasBasalt, err = pcall(function()
    basalt = require("/basalt")
end)

print("\169 Lemion Industries SCADA")
print("Human-Machine Interface Version 1.00")
print("")

if not hasBasalt then
    print("Basalt is not installed\nit will automatically be installed\n")
    sleep(3)

    local hasBasaltAgain, errAgain

    for i=1,3,1 do
        shell.execute("wget", "run", "https://basalt.madefor.cc/2.5/install.lua", "minified")

        hasBasaltAgain, errAgain = pcall(function()
            basalt = require("/basalt")
        end)

        if hasBasaltAgain then break end

        print("Failed to get basalt (" .. i .. " of 3 attempts)\n")
        sleep(1.5^i)
    end

    if not hasBasaltAgain then
        print("Failed to require basalt: " .. errAgain .. "\n")
        print("Please install basalt manually.")
        return
    end
end

write("Connecting to SCADA...")

local scada = require("libscada").connect()
print("done")

write("Building pages...")

local pageFile, err = fs.open(fs.combine(fs.getDir(shell.getRunningProgram()), "pages.json"), "r")
if pageFile == nil then
    print("Cannot open ./pages.json, does it exist?")
    print("Error: " .. err)
    return
end

local pageFileContents = pageFile.readAll()
pageFile.close()
local pages = textutils.unserializeJSON(tostring(pageFileContents))
if not pages then
    print("pages.json invalid json error")
    return
end

local pageContents = {}
local alarmNames = {}
local specialPages = {Alarms = true}
for _, page in ipairs(pages) do
    local sourceFileContents
    if not specialPages[page.name] then
        local sourceFile, err = fs.open(fs.combine(fs.getDir(shell.getRunningProgram()), page.source), "r")
        if sourceFile then
            sourceFileContents = textutils.unserialiseJSON(sourceFile.readAll() or "")
            sourceFile.close()
        else
            print("Error opening " .. page.source)
            print("Error: " .. err)
        end
    end
    table.insert(pageContents, sourceFileContents or {})
end

local main = basalt.getMainFrame()
local subscribedLabels = {} -- keyed by tag, values {{label, page}, ...}
local subscribedButtons = {}

local tabControl = main:addTabControl({x = 1, y = 1, width = cw, height = ch, background = colors.gray, headerBackground = colors.gray, activeBackground = colors.lightGray})
local alarmTable

local function sizeOf(item)
    local width = 0
    local height = 1
    for _, text in ipairs({item.text or "", item.whenTrue or "", item.whenFalse or ""}) do
        local lines = 0
        for line in (text .. "\n"):gmatch("(.-)\n") do
            lines = lines + 1
            width = math.max(width, #line)
        end
        height = math.max(height, lines)
    end
    return width, height
end

for i, page in ipairs(pageContents) do
    local tab = tabControl:addTab(tostring(pages[i].name))
    if pages[i].name == "Alarms" then
        alarmTable = tab:addTable({x = 1, y = 1, width = tab.width, height = tab.height, columns={{title = "Alarm"}, {title = "Time", width = 10}}})
        alarmNames = pages[i].descriptions or {}
        goto continue
    end
    for _, item in ipairs(pageContents[i]) do
        if item.type == "label" then
            local w, h = sizeOf(item)
            local multiline = h > 1
            local label = tab:addLabel({x = item.x or 1, y = item.y or 1, width = item.width or (multiline and w or nil), height = item.height or (multiline and h or nil), background = item.background and (colors[item.background]) or false, foreground = item.foreground and (colors[item.foreground]) or colors.white, text = item.text or ""})
            if item.dataSource then
                subscribedLabels[item.dataSource] = subscribedLabels[item.dataSource] or {}
                table.insert(subscribedLabels[item.dataSource], {label = label, item = item})
            end
        end
        if item.type == "button" then
            local longestStr = math.max(#(item.text or ""), #(item.whenTrue or ""), #(item.whenFalse or ""))
            if longestStr == 0 then
                longestStr = #item.dataSource
            end
            local button = tab:addButton({x = item.x or 1, y = item.y or 1, width = longestStr, height = item.height or 1, background = item.background and (colors[item.background]) or colors.lightGray, foreground = item.foreground and (colors[item.foreground]) or colors.black, text = item.text or item.whenFalse or item.dataSource})
            subscribedLabels[item.dataSource] = subscribedLabels[item.dataSource] or {}
            if type(item.whenTrue) == "string" and type(item.whenFalse) == "string" then
                subscribedButtons[item.dataSource] = subscribedButtons[item.dataSource] or {}
                table.insert(subscribedButtons[item.dataSource], {button = button, item = item})
            end

            button:onClick(function()
                local value = scada.values[item.dataSource]
                if type(value) ~= "boolean" then return end

                basalt.schedule(function()
                    local ok, err = pcall(scada.write, item.dataSource, not value)
                end)
            end)
        end
        if item.type == "pipe" then
            local pipe = require("libpipe").add(tab, item)
            if item.dataSource then
                subscribedLabels[item.dataSource] = subscribedLabels[item.dataSource] or {}
                table.insert(subscribedLabels[item.dataSource], {label = pipe, item = item})
            end
        end
    end
    ::continue::
end

print("done")

local function show(item, value)
    if value == nil then return "####" end
    if type(value) == "boolean" then
        return value and (item.whenTrue or item.text or "TRUE") or (item.whenFalse or item.text or "FALSE")
    end
    return (item.format or "%s"):format(value)
end

local function colorOf(item, value)
    if type(value) == "boolean" then
        local color = value and item.trueColor or not value and item.falseColor
        return colors[color] or colors[item.foreground] or colors.white
    end
    if type(value) == "number" then
        if item.high and value >= item.high.setpoint then
            return colors[item.high.color] or colors.red
        end
        if item.low and value <= item.low.setpoint then
            return colors[item.low.color] or colors.yellow
        end
    end
    return colors[item.foreground] or colors.white
end

local tags = {}
-- build tag list from labels
for tag in pairs(subscribedLabels) do table.insert(tags, tag) end

local function art(text) return (text:gsub(" ", "\160")) end

-- subscribe to tags by the tag list with callback to do something
scada.subscribe(tags, function(tag, value)
    for _, entry in ipairs(subscribedLabels[tag]) do
        entry.label.text = art(show(entry.item, value))
        entry.label.foreground = colorOf(entry.item, value)
    end
    for _, entry in ipairs(subscribedButtons[tag] or {}) do
        entry.button.text = show(entry.item, value)
    end
end)

scada.onStatus = function(status, online)
    if not alarmTable then return end
    if not online then return end

    local rows = {}
    for _, alarm in ipairs(status.alarms) do
        local alarmName = alarmNames[alarm.name] or alarm.comment or alarm.name
        table.insert(rows, {alarmName, os.date("%H:%M:%S", math.floor(alarm.since / 1000))})
    end
    alarmTable:setData(rows)
end

basalt.schedule(scada.run)
basalt.run()