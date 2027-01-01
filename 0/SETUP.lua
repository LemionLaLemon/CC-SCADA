local libplc = require("libplc")
local libcondition = require("libcondition")
local PLCs = {}

term.setPaletteColor(colors.blue, 0x0000AA)
term.setPaletteColor(colors.white, 0xFFFFFF)
term.setPaletteColor(colors.lightGray, 0xAAAAAA)

local cw, ch = term.getSize()
---@type basalt
local basalt

local hasBasalt, err = pcall(function()
    basalt = require("/basalt")
end)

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

local main = basalt.getMainFrame()
local pages = {}
main.background = colors.blue

main:addLabel({text = "SCADA Setup", foreground = colors.lightGray})

local statusBar = main:addFrame({x = 1, y = ch, width = cw, height = 1, background = colors.lightGray})
local statusLabel = statusBar:addLabel({text = "", x = 1, y = 1, height = 1, foreground = colors.black})

local currentPage = 1
local previousButton = main:addButton({text = "Previous", x = cw - 21, y = ch - 2, height = 1, background = colors.lightGray, foreground = colors.black})
local continueButton = main:addButton({text = "Continue", x = cw - 10, y = ch - 2, height = 1, background = colors.lightGray, foreground = colors.black})

local refreshButton = main:addButton({text = "Refresh", x = 2, y = ch - 2, height = 1, background = colors.lightGray, foreground = colors.black})

-- What each page does, by page number
local onShow = {}
local onRefresh = {} -- the button is only there on pages that have this
local onContinue = {} -- return false to stay on the page
local pageButtons = {} -- lists of buttons that are only on that page

-- Runs read in the background, since PLCs take a moment to answer, then gives
-- its result to done. Forgotten if the page changes or something else loads
local loading = 0
local function load(message, read, done)
    loading = loading + 1
    local this = loading
    statusLabel.text = message
    basalt.schedule(function()
        local ok, result = pcall(read)
        if this ~= loading then return end
        statusLabel.text = ok and "" or tostring(result)
        if ok then done(result) end
    end)
end

local function showPage(number)
    currentPage = number
    for i, page in ipairs(pages) do
        page.visible = i == number
    end
    previousButton.visible = number > 1
    continueButton.text = number < #pages and "Continue" or "Finish"
    refreshButton.visible = onRefresh[number] ~= nil
    for page, buttons in pairs(pageButtons) do
        for _, button in ipairs(buttons) do button.visible = page == number end
    end
    statusLabel.text = ""
    loading = loading + 1
    if onShow[number] then onShow[number]() end
end

previousButton:onClick(function() showPage(currentPage - 1) end)
local finished = false
continueButton:onClick(function()
    local leave = onContinue[currentPage]
    if leave and leave() == false then return end
    if currentPage < #pages then
        showPage(currentPage + 1)
    else
        finished = true
        basalt.stop()
    end
end)
refreshButton:onClick(function()
    statusLabel.text = ""
    onRefresh[currentPage]()
end)

-- Disk Setup Explanation (Page 1)
local diskPage = main:addColumn({x = 2, y = 3, width = cw - 2, height = ch - 5, gap = 0, background = false})
table.insert(pages, diskPage)
diskPage:addLabel({text = "Set Up Disks", height = 1, foreground = colors.white})
diskPage:addLabel()
diskPage:addLabel({text = "It is recommended to store logs on the computer rather than an external disk. If you still wish to store logs on a disk, you can do so.\n\nThis will also depend on which events are logged.", width = cw - 2, foreground = colors.lightGray})

-- Disk Setup (Page 2)
local diskSetupPage = main:addColumn({x = 2, y = 3, width = cw - 2, height = ch - 5, gap = 0, background = false})
table.insert(pages, diskSetupPage)
diskSetupPage:addLabel({text = "Set Up Disks", height = 1, foreground = colors.white})
diskSetupPage:addLabel()
diskSetupPage:addLabel({text = "Select a location to store the executable, config, and logs", width = diskSetupPage.width, foreground = colors.lightGray})
diskSetupPage:addLabel()
local locationList = diskSetupPage:addList({
    width = cw - 2, height = basalt.fill(), background = colors.blue, foreground = colors.lightGray,
    selectionBackground = colors.blue, selectionForeground = colors.white,
})

local locations = {}
local location = "/SCADA" -- the picked one

local function drawLocations()
    local items = {}
    for i, path in ipairs(locations) do
        items[i] = {text = (path == location and "[X] " or "[ ] ") .. path, selected = path == location}
    end
    locationList.items = items
end

local function findLocations()
    locations = {"/SCADA"}

    local disks = {}
    for _, drive in ipairs({peripheral.find("drive")}) do
        if drive.hasData() then table.insert(disks, drive.getMountPath()) end
    end
    table.sort(disks, function(a, b) -- disk2 before disk10
        if #a ~= #b then return #a < #b end
        return a < b
    end)

    local stillThere = location == "/SCADA"
    for _, disk in ipairs(disks) do
        local path = "/" .. disk .. "/SCADA"
        table.insert(locations, path)
        if path == location then stillThere = true end
    end
    if not stillThere then location = "/SCADA" end

    drawLocations()
end

locationList:onSelect(function(_, index)
    location = locations[index]
    drawLocations()
end)
onRefresh[2] = findLocations
findLocations()

local config = {}

-- What to log. tags has an entry for each tag that is logged or has an alarm,
-- by tagKey: { unit, owner, name, log = true, alarm = "TRUE" or "FALSE" }
local logs = {
    continuous = {all = false, interval = 5, tags = {}},
    changes = {all = true, tags = {}},
    scada = {all = true, tags = {}},
}
local accidents = {} -- { name, start, minimum, stop = { type, condition, signal } }
local savedUnits -- PLCs picked the last time setup ran

local function tagKey(tag) return tag.unit .. " " .. tag.owner .. " " .. tag.name end

local function jsonList(list) return #list > 0 and list or textutils.empty_json_array end

local function logConfig(log)
    local picked = {}
    for _, plc in ipairs(config.plcs or {}) do picked[plc.unit] = true end

    local tags = {}
    for _, tag in pairs(log.tags) do
        if (tag.alarm or tag.log and not log.all) and (picked[tag.unit] or not config.plcs) then
            table.insert(tags, {unit = tag.unit, owner = tag.owner, name = tag.name, alarm = tag.alarm})
        end
    end
    table.sort(tags, function(a, b) return tagKey(a) < tagKey(b) end)
    return {all = log.all, interval = log.interval, tags = jsonList(tags)}
end

-- Carries on from the config.json of an earlier setup
local function readConfig()
    local path = location .. "/config.json"
    if not fs.exists(path) then return end
    local file = fs.open(path, "r")
    local saved = textutils.unserializeJSON(file.readAll() or "")
    file.close()
    if type(saved) ~= "table" then
        fs.delete(path .. ".bad")
        fs.move(path, path .. ".bad")
        return
    end

    if saved.plcs then
        savedUnits = {}
        for _, plc in ipairs(saved.plcs) do savedUnits[plc.unit] = true end
    end
    for name, log in pairs(saved.logging or {}) do
        if logs[name] then
            logs[name].all = log.all
            logs[name].interval = log.interval
            for _, tag in ipairs(log.tags) do
                tag.log = true
                logs[name].tags[tagKey(tag)] = tag
            end
        end
    end
    accidents = {}
    for i, accident in ipairs(saved.accidents or {}) do accidents[i] = accident end
    config = saved
end

local function writeConfig()
    -- The disk may have been taken out since the last refresh
    local disk = location:match("^(/.+)/SCADA$")
    if disk and not fs.isDir(disk) then error(disk .. " is gone", 0) end

    config.path = location
    config.logging = {}
    for name, log in pairs(logs) do config.logging[name] = logConfig(log) end
    config.accidents = jsonList(accidents)
    fs.makeDir(location)
    local file, reason = fs.open(location .. "/config.json", "w")
    if not file then error(reason, 0) end
    file.write(textutils.serializeJSON(config))
    file.close()
end

local function saveConfig()
    local ok, reason = pcall(writeConfig)
    if not ok then statusLabel.text = "Can't save: " .. tostring(reason) end
    return ok
end
onContinue[2] = function()
    if not config.path then pcall(readConfig) end
    return saveConfig()
end

-- PLC Setup (Page 3)
local plcSetupPage = main:addColumn({x = 2, y = 3, width = cw - 2, height = ch - 5, gap = 0, background = false})
table.insert(pages, plcSetupPage)
plcSetupPage:addLabel({text = "Set Up PLCs", height = 1, foreground = colors.white})
plcSetupPage:addLabel()
plcSetupPage:addLabel({text = "Choose PLCs from the network to monitor with the SCADA", width = cw - 2, foreground = colors.lightGray})
plcSetupPage:addLabel()
local plcList = plcSetupPage:addList({
    width = cw - 2, height = basalt.fill(), background = colors.blue, foreground = colors.lightGray,
    selectionBackground = colors.blue, selectionForeground = colors.white,
})

local unpicked = {} -- by unit, everything found starts out picked

local function pickedPLCs()
    local picked = {}
    for _, plc in ipairs(PLCs) do
        if not unpicked[plc.unit] then table.insert(picked, plc) end
    end
    return picked
end

local function drawPLCs()
    local items = {}
    for i, plc in ipairs(PLCs) do
        items[i] = {
            text = ("%s %s (unit %d, %s)"):format(unpicked[plc.unit] and "[ ]" or "[X]", plc.name, plc.unit, plc.program),
            fg = unpicked[plc.unit] and colors.lightGray or colors.white,
        }
    end
    local offset = plcList.offset
    plcList.items = items
    plcList:setOffset(offset)
end

plcList:onSelect(function(_, index)
    local unit = PLCs[index].unit
    unpicked[unit] = not unpicked[unit] or nil
    drawPLCs()
end)

onRefresh[3] = function()
    load("Looking for PLCs...", libplc.find, function(found)
        PLCs = found
        if savedUnits then
            for _, plc in ipairs(PLCs) do unpicked[plc.unit] = not savedUnits[plc.unit] or nil end
            savedUnits = nil
        end
        drawPLCs()
        statusLabel.text = #PLCs == 0 and "No PLCs answered" or #PLCs .. (#PLCs == 1 and " PLC" or " PLCs") .. " found"
    end)
end
onShow[3] = function()
    if #PLCs == 0 then onRefresh[3]() end
end

onContinue[3] = function()
    local picked = pickedPLCs()
    if #picked == 0 then
        statusLabel.text = "Pick at least one PLC"
        return false
    end

    config.plcs = {}
    for i, plc in ipairs(picked) do config.plcs[i] = {unit = plc.unit, name = plc.name} end
    return saveConfig()
end

-- Tag Review (Page 4)
local tagPage = main:addColumn({x = 2, y = 3, width = cw - 2, height = ch - 5, gap = 0, background = false})
table.insert(pages, tagPage)
tagPage:addLabel({text = "Review Tags", height = 1, foreground = colors.white})
tagPage:addLabel()
local tagTable = tagPage:addTable({
    columns = {{title = "Tag", width = 19}, {title = "Type", width = 5}, {title = "I/O", width = 3}, {title = "Function"}},
    data = {}, sortable = false,
    width = cw - 2, height = basalt.fill(), background = colors.blue, foreground = colors.lightGray,
    headerBackground = colors.blue, selectionBackground = colors.lightGray, selectionForeground = colors.black,
})

local AREAS = {I = "In", Q = "Out", M = "Mem"}
local rowDetails = {} -- shown in the status bar when a row is clicked

local function readTags()
    local results = {}
    for i, plc in ipairs(pickedPLCs()) do
        local ok, tags = pcall(libplc.tags, plc.unit)
        results[i] = {plc = plc, tags = ok and tags or {}, problem = not ok and tags or nil}
    end
    return results
end

local reviewed -- every tag of the picked PLCs, once they are read

local function drawTags(results)
    local rows, count = {}, 0
    reviewed = {}
    rowDetails = {}
    for _, result in ipairs(results) do
        table.insert(rows, {result.plc.name, "", "", result.problem or ""})
        rowDetails[#rows] = result.problem or result.plc.name .. ", unit " .. result.plc.unit
        for _, tag in ipairs(result.tags) do
            count = count + 1
            tag.plc = result.plc.name
            table.insert(reviewed, tag)
            table.insert(rows, {" " .. tag.name, tag.type, AREAS[tag.addr:sub(2, 2)], tag.comment})
            rowDetails[#rows] = tag.addr .. " " .. (tag.comment ~= "" and tag.comment or tag.name .. " in " .. tag.owner)
        end
    end
    tagTable.selected = false
    tagTable.offset = 0
    tagTable:setData(rows)
    statusLabel.text = ("%d tags on %d PLC%s"):format(count, #results, #results == 1 and "" or "s")
end

tagTable:onSelect(function(_, index) statusLabel.text = rowDetails[index] end)

onRefresh[4] = function()
    reviewed = nil
    load("Reading tags...", readTags, drawTags)
end
onShow[4] = onRefresh[4]
onContinue[4] = function()
    if reviewed and #reviewed > 0 then return true end
    statusLabel.text = reviewed and "There are no tags to log" or "Still reading tags"
    return false
end

-- Logging Explanation (Page 5)
local logPage = main:addColumn({x = 2, y = 3, width = cw - 2, height = ch - 5, gap = 0, background = false})
table.insert(pages, logPage)
logPage:addLabel({text = "Set Up Logging", height = 1, foreground = colors.white})
logPage:addLabel()
logPage:addLabel({text = "Select how you would like each value logged.\n\nContinuous logging is the heaviest of them all, and isn't recommended unless you really need it.\nLog changes will log the timestamp of when a change occurred.\nLog changes through SCADA will log changes that are made through the SCADA.\n\nAlarms can be logged as an alarm through the toggle within the tag list.", width = cw - 2, foreground = colors.lightGray})

-- Logging (Pages 6 to 8)
local LOG_WIDTH, TAG_WIDTH, PLC_WIDTH = 3, 20, 12
local ALARM_X = LOG_WIDTH + TAG_WIDTH + PLC_WIDTH + 4 -- where the alarm column starts

local function addLogPage(name, title, includes)
    local log = logs[name]
    local tags = {}

    local page = main:addColumn({x = 2, y = 3, width = cw - 2, height = ch - 5, gap = 0, background = false})
    table.insert(pages, page)
    local number = #pages
    page:addLabel({text = title, height = 1, foreground = colors.white})
    page:addLabel()

    local intervalInput
    if log.interval then
        local row = page:addRow({height = 1, gap = 1, background = false})
        row:addLabel({text = "Log every", foreground = colors.lightGray})
        intervalInput = row:addInput({width = 7, pattern = "[%d%.]"})
        row:addLabel({text = "seconds", foreground = colors.lightGray})
    end

    local allLabel = page:addLabel({text = "", height = 1, foreground = colors.white})
    page:addLabel()
    local list = page:addTable({
        columns = {{title = "Log", width = LOG_WIDTH}, {title = "Tag", width = TAG_WIDTH}, {title = "PLC", width = PLC_WIDTH}, {title = "Alarm"}},
        data = {}, sortable = false,
        width = cw - 2, height = basalt.fill(), background = colors.blue, foreground = colors.lightGray,
        headerBackground = colors.blue, selectionBackground = colors.blue, selectionForeground = colors.white,
    })

    local function draw()
        allLabel.text = (log.all and "[X]" or "[ ]") .. " All tags"
        local rows = {}
        for i, tag in ipairs(tags) do
            local entry = log.tags[tagKey(tag)] or {}
            local alarm = entry.alarm and "on " .. entry.alarm or "no"
            rows[i] = {(log.all or entry.log) and "[X]" or "[ ]", tag.name, tag.plc, tag.type == "BOOL" and alarm or ""}
        end
        local offset = list.offset
        list:setData(rows)
        list.offset = offset
    end

    local function entryFor(tag)
        local key = tagKey(tag)
        log.tags[key] = log.tags[key] or {unit = tag.unit, owner = tag.owner, name = tag.name}
        return log.tags[key]
    end

    allLabel:onClick(function()
        log.all = not log.all
        for _, entry in pairs(log.tags) do
            entry.log = not log.all and entry.alarm and true or nil -- alarms stay logged
        end
        draw()
    end)

    list:onClick(function(_, _, x, y)
        local tag = tags[list.offset + y - 1]
        if y == 1 or not tag or x == cw - 2 then return end -- the header or scrollbar

        local entry = entryFor(tag)
        if x >= ALARM_X then
            if tag.type ~= "BOOL" then
                statusLabel.text = "Only BOOL tags can be alarms"
                return
            end
            entry.alarm = not entry.alarm and "TRUE" or entry.alarm == "TRUE" and "FALSE" or nil
            entry.log = true -- an alarm has to be logged
        elseif log.all then
            log.all = false -- everything but this one
            for _, other in ipairs(tags) do entryFor(other).log = true end
            entry.log, entry.alarm = nil, nil
        else
            entry.log = not entry.log or nil
            if not entry.log then entry.alarm = nil end
        end
        statusLabel.text = ""
        draw()
    end)

    onShow[number] = function()
        tags = {}
        for _, tag in ipairs(reviewed) do
            if includes(tag) then table.insert(tags, tag) end
        end
        if intervalInput then intervalInput.text = tostring(log.interval) end
        list.offset = 0
        draw()
    end
    onContinue[number] = function()
        if intervalInput then
            local interval = tonumber(intervalInput.text)
            if not interval or interval < 0.05 then
                statusLabel.text = "The interval has to be at least 0.05 seconds"
                return false
            end
            log.interval = interval
        end
        return saveConfig()
    end
end

local function anyTag() return true end
local function canWrite(tag) return tag.table == "coil" or tag.table == "holding" end

addLogPage("continuous", "Continuous Logging", anyTag)
addLogPage("changes", "Log Changes", anyTag)
addLogPage("scada", "Log Changes Through SCADA", canWrite)

-- Accident Monitoring (Page 9)
local accidentPage = main:addColumn({x = 2, y = 3, width = cw - 2, height = ch - 5, gap = 0, background = false})
table.insert(pages, accidentPage)
local ACCIDENT_PAGE = #pages
accidentPage:addLabel({text = "Accident Monitoring", height = 1, foreground = colors.white})
accidentPage:addLabel()
accidentPage:addLabel({text = "Starts a log in a new file when a condition is true, so you can investigate it later", width = cw - 2, foreground = colors.lightGray})
accidentPage:addLabel()
local accidentList = accidentPage:addList({
    width = cw - 2, height = basalt.fill(), background = colors.blue, foreground = colors.lightGray,
    selectionBackground = colors.lightGray, selectionForeground = colors.black,
    emptyText = "Nothing yet, press Add", emptyTextColor = colors.lightGray,
})

local function drawAccidents(selected)
    local items = {}
    for i, accident in ipairs(accidents) do
        items[i] = {text = accident.name .. ": " .. accident.start:gsub("%s+", " "), selected = i == selected}
    end
    accidentList.items = items
end

-- An editor for conditions. Basalt's text box has no highlighting, so the
-- colors are drawn over it
local SYNTAX = {
    keyword = colors.yellow, literal = colors.orange, comment = colors.gray, ["function"] = colors.lightBlue,
    tag = colors.lime, unknown = colors.red, symbol = colors.white, address = colors.red,
}
local conditionNames = {} -- what the tags can be called

local function addConditionEditor(parent, x, y, width, height)
    local editor = parent:addTextBox({x = x, y = y, width = width, height = height, background = colors.black, foreground = colors.white})
    local drawText = editor.render

    rawset(editor, "render", function(self, view)
        drawText(self, view)
        local lines, left, top = rawget(self, "_lines"), rawget(self, "_viewX"), rawget(self, "_viewY")
        if not lines then return end -- a Basalt that works differently, leave it plain
        local right = #lines > height and width - 1 or width -- the scrollbar

        local line, lineStart = 1, 1
        local text = table.concat(lines, "\n")
        for _, part in ipairs(libcondition.highlight(text, conditionNames)) do
            local pos = part.start
            for piece, newline in part.text:gmatch("([^\n]*)(\n?)") do
                while lines[line + 1] and pos >= lineStart + #lines[line] + 1 do
                    lineStart = lineStart + #lines[line] + 1
                    line = line + 1
                end
                local column, row = pos - lineStart + 1 - left, line - top
                local skip = math.max(0, 1 - column)
                local shown = piece:sub(skip + 1, right - column + 1)
                if row >= 1 and row <= height and #shown > 0 then
                    view:blit(column + skip, row, shown, SYNTAX[part.kind], nil)
                end
                pos = pos + #piece + #newline
            end
        end
    end)
    return editor
end

-- The window for adding and editing. It covers the page and its buttons
local window = main:addFrame({x = 1, y = 2, width = cw, height = ch - 2, background = colors.lightGray, z = 100, visible = false})
local function windowLabel(text, x, y)
    return window:addLabel({text = text, x = x, y = y, height = 1, foreground = colors.black})
end
local function windowButton(text, x, y, width)
    return window:addButton({text = text, x = x, y = y, width = width, height = 1, background = colors.blue, foreground = colors.white})
end

local windowTitle = windowLabel("", 2, 1)
windowLabel("Name", 2, 3)
local nameInput = window:addInput({x = 7, y = 3, width = cw - 8, background = colors.black, foreground = colors.white})
windowLabel("Start a log when this is true", 2, 5)
local startTest = windowButton("Test", cw - 6, 5, 6)
local startEditor = addConditionEditor(window, 2, 6, cw - 2, 3)
windowLabel("Log for at least", 2, 10)
local minimumInput = window:addInput({x = 19, y = 10, width = 7, pattern = "[%d%.]", background = colors.black, foreground = colors.white})
windowLabel("seconds, then stop on", 27, 10)

local stopType = "none"
local STOP_TYPES = {{"none", "Nothing"}, {"signal", "Signal"}, {"condition", "Condition"}}
local stopLabels = {}
local stopX = 2
for i, stop in ipairs(STOP_TYPES) do
    stopLabels[i] = windowLabel("[ ] " .. stop[2], stopX, 12)
    stopX = stopX + #stop[2] + 5
end
local stopTest = windowButton("Test", cw - 6, 12, 6)
local stopEditor = addConditionEditor(window, 2, 13, cw - 2, 3)
local signalLabel = windowLabel("Signal name", 2, 14)
local signalInput = window:addInput({x = 14, y = 14, width = cw - 15, background = colors.black, foreground = colors.white})
local cancelButton = windowButton("Cancel", 2, ch - 2, 8)
local saveButton = windowButton("Save", cw - 6, ch - 2, 6)

local function showStop(kind)
    stopType = kind
    for i, stop in ipairs(STOP_TYPES) do
        stopLabels[i].text = (stop[1] == kind and "[X] " or "[ ] ") .. stop[2]
    end
    stopTest.visible = kind == "condition"
    stopEditor.visible = kind == "condition"
    signalLabel.visible = kind == "signal"
    signalInput.visible = kind == "signal"
end
for i, stop in ipairs(STOP_TYPES) do
    stopLabels[i]:onClick(function() showStop(stop[1]) end)
end

local editing -- index of the one being edited, nil for a new one

local function openWindow(index)
    editing = index
    local accident = accidents[index] or {name = "", start = "", minimum = 30, stop = {type = "none"}}
    windowTitle.text = index and "Edit Accident Monitor" or "New Accident Monitor"
    nameInput.text = accident.name
    startEditor.text = accident.start
    minimumInput.text = tostring(accident.minimum)
    stopEditor.text = accident.stop.condition or ""
    signalInput.text = accident.stop.signal or ""
    showStop(accident.stop.type)
    statusLabel.text = ""
    window.visible = true
    nameInput:focus()
end

local function closeWindow()
    loading = loading + 1 -- forget a test that is still running
    statusLabel.text = ""
    window.visible = false
end

local function valueText(value)
    if type(value) == "boolean" then return value and "TRUE" or "FALSE" end
    return type(value) == "number" and ("%.6g"):format(value) or tostring(value)
end

local function testCondition(editor)
    local condition, problem = libcondition.compile(editor.text, conditionNames)
    if not condition then
        statusLabel.text = problem
        return
    end
    load("Testing...", function()
        local result, values = libcondition.test(condition)
        local parts = {}
        for i, tag in ipairs(condition.tags) do parts[i] = tag.name .. "=" .. valueText(values[i]) end
        return valueText(result) .. " right now, " .. table.concat(parts, " ")
    end, function(text) statusLabel.text = text end)
end
startTest:onClick(function() testCondition(startEditor) end)
stopTest:onClick(function() testCondition(stopEditor) end)

-- Gives the finished monitor, or nil and what is wrong with it
local function readWindow()
    local name = nameInput.text:gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" then return nil, "Give it a name" end
    if name:find("[^%w _%-]") then return nil, "The name can only have letters, numbers, spaces, - and _" end
    for i, accident in ipairs(accidents) do
        if i ~= editing and accident.name:lower() == name:lower() then return nil, name .. " already exists" end
    end

    local ok, problem = libcondition.compile(startEditor.text, conditionNames)
    if not ok then return nil, "Start: " .. problem end
    local minimum = tonumber(minimumInput.text)
    if not minimum then return nil, "Type how many seconds to log for" end

    local stop = {type = stopType}
    if stopType == "condition" then
        ok, problem = libcondition.compile(stopEditor.text, conditionNames)
        if not ok then return nil, "Stop: " .. problem end
        stop.condition = stopEditor.text
    elseif stopType == "signal" then
        stop.signal = signalInput.text:gsub("^%s+", ""):gsub("%s+$", "")
        if stop.signal == "" then return nil, "Give the signal a name" end
    elseif minimum <= 0 then
        return nil, "It would stop right away, type more seconds"
    end
    return {name = name, start = startEditor.text, minimum = minimum, stop = stop}
end

cancelButton:onClick(closeWindow)
saveButton:onClick(function()
    local accident, problem = readWindow()
    if not accident then
        statusLabel.text = problem
        return
    end
    local index = editing or #accidents + 1
    accidents[index] = accident
    closeWindow()
    drawAccidents(index)
    saveConfig()
end)

local confirmDialog = main:addDialog()

local function addAccidentButton(text, x)
    return main:addButton({text = text, x = x, y = ch - 2, width = #text + 2, height = 1, background = colors.lightGray, foreground = colors.black})
end
local addButton = addAccidentButton("Add", 2)
local editButton = addAccidentButton("Edit", 8)
local deleteButton = addAccidentButton("Delete", 15)
pageButtons[ACCIDENT_PAGE] = {addButton, editButton, deleteButton}

addButton:onClick(function() openWindow() end)
editButton:onClick(function()
    if accidentList.selected then openWindow(accidentList.selected) else statusLabel.text = "Pick one to edit first" end
end)
deleteButton:onClick(function()
    local index = accidentList.selected
    if not index then
        statusLabel.text = "Pick one to delete first"
        return
    end
    confirmDialog:confirm("Delete", "Delete " .. accidents[index].name .. "?", function(yes)
        if not yes then return end
        table.remove(accidents, index)
        drawAccidents()
        saveConfig()
    end)
end)

onShow[ACCIDENT_PAGE] = function()
    conditionNames = libcondition.names(reviewed)
    drawAccidents()
end

-- Printer Setup (Page 10)
local printerPage = main:addColumn({x = 2, y = 3, width = cw - 2, height = ch - 5, gap = 0, background = false})
table.insert(pages, printerPage)
local PRINTER_PAGE = #pages
printerPage:addLabel({text = "Set Up Printer", height = 1, foreground = colors.white})
printerPage:addLabel()
printerPage:addLabel({text = "Choose a printer to print logs to, if any", width = cw - 2, foreground = colors.lightGray})
printerPage:addLabel()
local printerList = printerPage:addList({
    width = cw - 2, height = basalt.fill(), background = colors.blue, foreground = colors.lightGray,
    selectionBackground = colors.blue, selectionForeground = colors.white,
})

local printers = {} -- { name, text }, the first one is no printer

local function drawPrinters()
    local items = {}
    for i, printer in ipairs(printers) do
        local picked = printer.name == config.printer
        items[i] = {text = (picked and "[X] " or "[ ] ") .. printer.text, selected = picked}
    end
    local offset = printerList.offset
    printerList.items = items
    printerList:setOffset(offset)
end

onRefresh[PRINTER_PAGE] = function()
    local names = {}
    peripheral.find("printer", function(name) table.insert(names, name) end)
    table.sort(names, function(a, b) -- printer_2 before printer_10
        if #a ~= #b then return #a < #b end
        return a < b
    end)

    printers = {{text = "Don't print"}}
    local found = config.printer == nil
    for _, name in ipairs(names) do
        table.insert(printers, {name = name, text = name})
        if name == config.printer then found = true end
    end
    if not found then
        table.insert(printers, {name = config.printer, text = config.printer .. " (not connected)"})
    end
    drawPrinters()
end
onShow[PRINTER_PAGE] = onRefresh[PRINTER_PAGE]

printerList:onSelect(function(_, index)
    config.printer = printers[index].name
    drawPrinters()
    if saveConfig() then statusLabel.text = "Saved" end
end)

local testPrintButton = main:addButton({text = "Test Print", x = 13, y = ch - 2, width = 12, height = 1, background = colors.lightGray, foreground = colors.black})
pageButtons[PRINTER_PAGE] = {testPrintButton}

local function printTest()
    local name = config.printer
    local printer = peripheral.wrap(name)
    if not printer then error(name .. " isn't connected", 0) end

    local paper, ink = printer.getPaperLevel(), printer.getInkLevel()
    if paper == 0 then error("The printer is out of paper", 0) end
    if ink == 0 then error("The printer is out of ink", 0) end
    if not printer.newPage() then error("The printer can't start a page, is its output full?", 0) end

    local width, height = printer.getPageSize()
    printer.setPageTitle("SCADA Test Print")
    local lines = {
        "SCADA Test Print",
        ("-"):rep(width),
        "Printer  " .. name,
        "Paper    " .. paper .. " before this",
        "Ink      " .. ink .. " before this",
        "Page     " .. width .. " x " .. height,
        "",
        "Computer " .. (os.getComputerLabel() or os.getComputerID()),
        "Date     " .. os.date("%Y-%m-%d"),
        "Time     " .. os.date("%H:%M:%S"),
        "In game  Day " .. os.day() .. " " .. textutils.formatTime(os.time(), true),
    }
    for y, line in ipairs(lines) do
        printer.setCursorPos(1, y)
        printer.write(line:sub(1, width))
    end
    if not printer.endPage() then error("The printer's output is full, take some pages out", 0) end
    return ("Printed, %d paper and %d ink left"):format(printer.getPaperLevel(), printer.getInkLevel())
end

onContinue[PRINTER_PAGE] = saveConfig

testPrintButton:onClick(function()
    if not config.printer then
        statusLabel.text = "Pick a printer first"
        return
    end
    load("Printing...", printTest, function(text) statusLabel.text = text end)
end)

showPage(1)
basalt.run()

-- Leave the terminal how it was
for i = 0, 15 do
    term.setPaletteColor(2 ^ i, term.nativePaletteColor(2 ^ i))
end
term.setBackgroundColor(colors.black)
term.setTextColor(colors.white)
term.clear()
term.setCursorPos(1, 1)
if finished then print("Setup finished, saved to " .. location .. "/config.json") end
