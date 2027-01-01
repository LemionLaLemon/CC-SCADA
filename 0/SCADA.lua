-- Monitors the PLCs picked in SETUP, logs what it was asked to, and serves HMIs
local liblog = require("liblog")
local libplc = require("libplc")
local libscada = require("libscada")
local libcondition = require("libcondition")

local POLL = 0.1 -- seconds between reading a PLC
local RETRY = 2 -- seconds between tries when one doesn't answer
local HEARTBEAT = 1
local CLIENT_TIMEOUT = 10 -- seconds until an HMI that went quiet is forgotten
local BEFORE = 10 -- seconds an accident log goes back
local PAGE_WAIT = 30 -- seconds to fill a page with alarms before it's printed anyway
local MAX_PAGES = 2 -- printed for one accident
local MAX_EVENTS = 200 -- on the screen

-- Config -----------------------------------------------------------------

-- SCADA /disk/SCADA uses that one, otherwise it's the one saved last
local function findConfig(picked)
    local places = { picked }
    if not picked then
        places = { "/SCADA" }
        for _, name in ipairs(fs.list("/")) do
            if name:find("^disk%d*$") then table.insert(places, "/" .. name .. "/SCADA") end
        end
    end

    local home, newest
    for _, place in ipairs(places) do
        local path = fs.combine(place, "config.json")
        if fs.exists(path) then
            local modified = fs.attributes(path).modified
            if not newest or modified > newest then home, newest = "/" .. fs.getDir(path), modified end
        end
    end
    if not home then error("There is no config.json, run SETUP first", 0) end

    local file = fs.open(home .. "/config.json", "r")
    local config = textutils.unserializeJSON(file.readAll() or "")
    file.close()
    if type(config) ~= "table" or not config.plcs or not config.logging then
        error(home .. "/config.json isn't finished, run SETUP", 0)
    end
    return home, config
end

local home, config = findConfig(...)
if not fs.exists("/basalt.lua") then error("Basalt is not installed, SETUP installs it", 0) end
---@type basalt
local basalt = require("/basalt")

local logs = liblog.new(home)
local myName = os.getComputerLabel() or "SCADA " .. os.getComputerID()

local function tagKey(tag) return tag.unit .. " " .. tag.owner .. " " .. tag.name end

local logged = {} -- { [log] = { [tagKey] = true } }, for the ones without all
local alarmOn = {} -- { [log] = { [tagKey] = "TRUE" or "FALSE" } }
for name, log in pairs(config.logging) do
    logged[name], alarmOn[name] = {}, {}
    for _, tag in ipairs(log.tags) do
        logged[name][tagKey(tag)] = true
        alarmOn[name][tagKey(tag)] = tag.alarm
    end
end

local function isLogged(log, tag) return config.logging[log].all or logged[log][tag.key] end

-- State ------------------------------------------------------------------

local plcs = {} -- { unit, name, online = nil until it was tried, tags }
for i, plc in ipairs(config.plcs) do plcs[i] = { unit = plc.unit, name = plc.name } end

local tagNames = {} -- what every tag can be called, from libcondition.names
local tagsByKey = {}
local activeAlarms = {} -- { [tagKey] = { tag, since } }
local accidents = {} -- { name, config, start, stop, problem, fault, was, run }
for i, accident in ipairs(config.accidents or {}) do accidents[i] = { name = accident.name, config = accident } end
local clients = {} -- HMIs by their ID: { from, seen, replies, subscriptions }

local history, historyStart = {}, 1 -- changes of the last few seconds: { time, tag, old, new }
local events = {} -- newest first: { text, color }
local eventsChanged = true
local statusChanged = true -- sends a heartbeat right away

local function addEvent(text, color, time)
    table.insert(events, 1, { text = liblog.date(time or liblog.now(), "%H:%M:%S") .. " " .. text, color = color })
    events[MAX_EVENTS + 1] = nil
    eventsChanged = true
end

local function valueText(tag, value)
    if value == nil then return "" end
    if type(value) == "boolean" then return value and "TRUE" or "FALSE" end
    if type(value) ~= "number" then return tostring(value) end
    if tag.type == "REAL" then return ("%.7g"):format(value) end
    if tag.type == "LREAL" then return ("%.15g"):format(value) end
    return ("%.0f"):format(value)
end

local function current(tag)
    if tag.plc.online then return tag.value end
end

-- Whether every PLC has answered or was given up on
local function isReady()
    for _, plc in ipairs(plcs) do
        if plc.online == nil then return false end
    end
    return true
end

-- Printing ---------------------------------------------------------------

local printJobs = {} -- { title, lines }
local alarmLines = {} -- for the next page of alarms
local alarmPageAt -- when that page has to be printed
local printProblem

local function printAlarm(tag, value, time, from)
    if not config.printer then return end
    if #alarmLines == 0 then alarmPageAt = os.clock() + PAGE_WAIT end
    table.insert(alarmLines, liblog.date(time, "%m-%d %H:%M:%S") .. " ALARM")
    table.insert(alarmLines, " " .. tag.id .. "=" .. valueText(tag, value))
    table.insert(alarmLines, " " .. (from and "by " .. from or tag.plc.name))
end

local function printPage(title, lines, first)
    local printer = peripheral.wrap(config.printer)
    if not printer then error("Printer " .. config.printer .. " isn't connected", 0) end
    if printer.getPaperLevel() == 0 then error("The printer is out of paper", 0) end
    if printer.getInkLevel() == 0 then error("The printer is out of ink", 0) end
    if not printer.newPage() then error("The printer's output is full", 0) end

    local width, height = printer.getPageSize()
    printer.setPageTitle(title)
    for y = 1, height do
        printer.setCursorPos(1, y)
        printer.write((lines[first + y - 1] or ""):sub(1, width))
    end
    if not printer.endPage() then error("The printer's output is full", 0) end
    return first + height
end

local function runPrinter()
    while true do
        if #alarmLines > 0 and (#alarmLines >= 18 or os.clock() >= alarmPageAt) then
            local started = printJobs[1] and printJobs[1].next
            table.insert(printJobs, started and 2 or 1, { title = "Alarms", lines = alarmLines })
            alarmLines = {}
        end
        local job = printJobs[1]
        if job then
            local ok, result = pcall(printPage, job.title, job.lines, job.next or 1)
            printProblem = not ok and tostring(result) or nil
            if ok then
                job.next = result
                if result > #job.lines then table.remove(printJobs, 1) end
            else
                while #printJobs > 20 do table.remove(printJobs) end
                sleep(5)
            end
        end
        sleep(0.5)
    end
end

-- Accidents --------------------------------------------------------------

local ACCIDENT_HEADER = "time,seconds,plc,tag,value,note"

local function accidentRow(run, time, tag, value, note)
    run.log.write(liblog.csv(liblog.stamp(time), ("%.2f"):format((time - run.time) / 1000):gsub("^%-0%.00$", "0.00"),
        tag and tag.plc.name, tag and tag.id, tag and valueText(tag, value), note))
end

local function startAccident(accident, why)
    local now = liblog.now()
    local run = {
        time = now, clock = os.clock(), why = why, printed = {},
        log = logs.start(accident.name, ACCIDENT_HEADER),
    }
    accident.run = run

    -- Every value as it was, then what happened up to now
    local before, from = {}, now
    for i = #history, historyStart, -1 do
        local change = history[i]
        if change.time < now - BEFORE * 1000 then break end
        before[change.tag.key] = { value = change.old }
        from = change.time
    end
    for _, plc in ipairs(plcs) do
        for _, tag in ipairs(plc.tags or {}) do
            local earlier = before[tag.key]
            local value = tag.value
            if earlier then value = earlier.value end
            accidentRow(run, from, tag, value, plc.online and "at the start" or "not answering")
        end
    end
    for i = historyStart, #history do
        local change = history[i]
        if change.time >= from and before[change.tag.key] then
            accidentRow(run, change.time, change.tag, change.new)
        end
    end
    accidentRow(run, now, nil, nil, "started, " .. why)

    addEvent(accident.name .. " started, " .. why, colors.orange, now)
    statusChanged = true
end

local function stopAccident(accident, why)
    local run, now = accident.run, liblog.now()
    accident.run = nil
    accidentRow(run, now, nil, nil, "stopped, " .. why)
    run.log.finish()
    addEvent(accident.name .. " stopped, " .. why, colors.orange, now)
    statusChanged = true

    if config.printer then
        local lines = {
            accident.name, liblog.date(run.time), run.why,
            ("Logged for %.1f s"):format((now - run.time) / 1000), "Stopped: " .. why, "",
        }
        for _, line in ipairs(run.printed) do table.insert(lines, line) end
        if #run.printed == 0 then table.insert(lines, "No BOOL changed") end
        if run.more then table.insert(lines, "and more") end
        table.insert(lines, "Everything is in")
        table.insert(lines, "accidents/")
        local name = fs.getName(run.log.path)
        for i = 1, #name, 24 do table.insert(lines, " " .. name:sub(i, i + 23)) end
        table.insert(printJobs, { title = accident.name, lines = lines })
    end
end

-- nil if a PLC it needs isn't answering
local function isTrue(accident, condition)
    local values = {}
    for i, tag in ipairs(condition.tags) do
        values[i] = current(tagsByKey[tag.key])
        if values[i] == nil then return nil end
    end
    local ok, result = pcall(condition.evaluate, values)
    accident.fault = not ok and tostring(result) or nil
    return ok and result or false
end

local function checkStart(accident)
    if not accident.start then return end
    local now = isTrue(accident, accident.start)
    if now == nil then return end
    if now and not accident.was and not accident.run then
        startAccident(accident, (accident.config.start:gsub("%s+", " ")))
    end
    accident.was = now
end

local function checkStop(accident)
    local run, stop = accident.run, accident.config.stop
    if not run or os.clock() - run.clock < accident.config.minimum then return end
    if stop.type == "none" then
        stopAccident(accident, "time is up")
    elseif stop.type == "signal" and run.signal then
        stopAccident(accident, "signal from " .. run.signal)
    elseif stop.type == "condition" and accident.stop and isTrue(accident, accident.stop) then
        stopAccident(accident, (stop.condition:gsub("%s+", " ")))
    end
end

-- The tags have changed, so the conditions have to be compiled again
local function compileAccidents()
    for _, accident in ipairs(accidents) do
        local stop = accident.config.stop
        accident.start, accident.problem = libcondition.compile(accident.config.start, tagNames)
        if stop.type == "condition" then
            local problem
            accident.stop, problem = libcondition.compile(stop.condition, tagNames)
            accident.problem = accident.problem or problem
        end
    end
end

-- Subscriptions ----------------------------------------------------------

local function send(message)
    message.from, message.name = os.getComputerID(), myName
    pcall(libscada.transmit, libscada.REPLY_PORT, libscada.PORT, message) -- the modem can be gone
end

-- { values = { [name] = value }, offline = { name, ... } }, tags being { [name] = tag }
local function valuesOf(tags, names)
    local result = { values = {}, offline = {} }
    for name in pairs(names or tags) do
        local value = tags[name] and current(tags[name])
        if value == nil then table.insert(result.offline, name) else result.values[name] = value end
    end
    return result
end

-- Finds the tags for a list of names, or "all". Names that don't exist are an
-- error, unless they could be on a PLC that hasn't answered yet
local function findTags(wanted)
    local tags, names = {}, {}
    if wanted == "all" then
        for _, tag in pairs(tagsByKey) do tags[tag.id], names[tag.id] = tag, true end
        return tags, names
    end

    if type(wanted) ~= "table" then error("Give a list of tag names", 0) end
    local missing = false
    for _, plc in ipairs(plcs) do missing = missing or not plc.tags end
    for _, name in pairs(wanted) do
        local tag, problem = libcondition.find(tostring(name), tagNames)
        if not tag and not missing then error(problem, 0) end
        tags[name], names[name] = tag, true
    end
    return tags, names
end

local function eachSubscription(action)
    for id, client in pairs(clients) do
        for sub, subscription in pairs(client.subscriptions) do action(subscription, id, sub) end
    end
end

local function connectSubscription(subscription)
    local ok, tags, names = pcall(findTags, subscription.wanted)
    if ok then
        subscription.tags, subscription.names = tags, names
    else
        subscription.tags = {} -- the tags are gone from the PLC
    end
    subscription.byKey = {}
    for name, tag in pairs(subscription.tags) do
        subscription.byKey[tag.key] = subscription.byKey[tag.key] or {}
        table.insert(subscription.byKey[tag.key], name)
    end
end

local function markChanged(tag)
    eachSubscription(function(subscription)
        for _, name in ipairs(subscription.byKey[tag.key] or {}) do subscription.changed[name] = true end
    end)
end

local function sendValues(subscription, client, id, names)
    subscription.n = subscription.n + 1
    subscription.changed = {}
    local message = valuesOf(subscription.tags, names)
    message.type, message.client, message.sub, message.n = "values", client, id, subscription.n
    message.time = liblog.now()
    send(message)
end

local function sendChanges()
    eachSubscription(function(subscription, client, id)
        if not subscription.every and next(subscription.changed) then
            sendValues(subscription, client, id, subscription.changed)
        end
    end)
end

-- PLCs -------------------------------------------------------------------

local CHANGES_HEADER = "time,plc,tag,old,new,alarm"

local function alarmOf(tag) return alarmOn.changes[tag.key] or alarmOn.continuous[tag.key] end

local function setAlarm(tag, value, time, isNew)
    local wanted = alarmOf(tag)
    if not wanted then return end
    local active = valueText(tag, value) == wanted
    if active == (activeAlarms[tag.key] ~= nil) then return end

    activeAlarms[tag.key] = active and { tag = tag, since = time } or nil
    addEvent((active and "ALARM " or "Cleared ") .. tag.id .. "=" .. valueText(tag, value),
        active and colors.red or colors.lime, time)
    if active and isNew then printAlarm(tag, value, time) end
    statusChanged = true
end

local function tagChanged(tag, old, new, time)
    table.insert(history, { time = time, tag = tag, old = old, new = new })
    if isLogged("changes", tag) then
        local wanted = alarmOn.changes[tag.key]
        logs.write("changes", CHANGES_HEADER, liblog.csv(liblog.stamp(time), tag.plc.name, tag.id,
            valueText(tag, old), valueText(tag, new),
            wanted and (valueText(tag, new) == wanted and "ALARM" or "cleared") or ""))
    end
    setAlarm(tag, new, time, true)
    if tag.type == "BOOL" and not alarmOf(tag) and isLogged("changes", tag) then
        addEvent(tag.id .. "=" .. valueText(tag, new), colors.lightGray, time)
    end

    for _, accident in ipairs(accidents) do
        local run = accident.run
        if run then
            accidentRow(run, time, tag, new)
            if tag.type == "BOOL" and #run.printed >= MAX_PAGES * 21 - 14 then
                run.more = true
            elseif tag.type == "BOOL" then
                table.insert(run.printed, ("%.1f %s=%s"):format((time - run.time) / 1000, tag.id, new and "T" or "F"))
            end
        end
    end
end

local function trimHistory(now)
    while history[historyStart] and history[historyStart].time < now - BEFORE * 1000 do
        historyStart = historyStart + 1
    end
    if historyStart > 1000 then
        local kept = {}
        for i = historyStart, #history do kept[#kept + 1] = history[i] end
        history, historyStart = kept, 1
    end
end

local function plcStatus(plc, online, problem)
    if plc.online == online then return end
    local first = plc.online == nil
    plc.online = online
    statusChanged = true
    for _, tag in ipairs(plc.tags or {}) do markChanged(tag) end

    if not first or not online then
        local now = liblog.now()
        addEvent(online and plc.name .. " is back" or plc.name .. ": " .. problem, online and colors.lime or colors.red, now)
        logs.write("changes", CHANGES_HEADER,
            liblog.csv(liblog.stamp(now), plc.name, "", "", online and "online" or "offline", ""))
        for _, accident in ipairs(accidents) do
            if accident.run then
                accidentRow(accident.run, now, nil, nil, plc.name .. (online and " is back" or " stopped answering"))
            end
        end
    end
end

local function sameTags(a, b)
    if not a or #a ~= #b then return false end
    for i, tag in ipairs(a) do
        local other = b[i]
        if tag.key ~= tagKey(other) or tag.type ~= other.type or tag.addr ~= other.addr then return false end
    end
    return true
end

local function setTags(plc, tags)
    for _, tag in ipairs(tags) do
        tag.key, tag.plc = tagKey(tag), plc
        local old = tagsByKey[tag.key]
        if old and old.type == tag.type then tag.value = old.value end
    end
    plc.tags = tags

    local all = {}
    tagsByKey = {}
    for _, other in ipairs(plcs) do
        for _, tag in ipairs(other.tags or {}) do
            table.insert(all, tag)
            tagsByKey[tag.key] = tag
        end
    end
    tagNames = libcondition.names(all)
    for _, tag in ipairs(all) do tag.id = libcondition.nameOf(tag, tagNames) end
    for key, alarm in pairs(activeAlarms) do
        alarm.tag = tagsByKey[key]
        if not alarm.tag then activeAlarms[key] = nil end
    end
    compileAccidents()
    eachSubscription(function(subscription)
        connectSubscription(subscription)
        for name in pairs(subscription.names) do subscription.changed[name] = true end
    end)
end

local function gotValues(plc, values)
    local now = liblog.now()
    plcStatus(plc, true)
    trimHistory(now)
    for i, tag in ipairs(plc.tags) do
        local old, new = tag.value, values[i]
        if old ~= new and (old == old or new == new) then -- NaN isn't equal to itself
            tag.value = new
            if old ~= nil then tagChanged(tag, old, new, now) else setAlarm(tag, new, now, false) end
            markChanged(tag)
        end
    end
    for _, accident in ipairs(accidents) do checkStart(accident) end
    sendChanges()
end

local function poll(plc)
    if not plc.tags or #plc.tags == 0 then setTags(plc, libplc.tags(plc.unit)) end
    local started = os.clock()
    local values = libplc.readAll(plc.tags)
    -- It was gone or an answer got lost, so it may have restarted with another program
    if plc.online == false or os.clock() - started >= 1 then
        local tags = libplc.tags(plc.unit)
        if not sameTags(plc.tags, tags) then
            setTags(plc, tags)
            values = libplc.readAll(tags)
        end
    end
    gotValues(plc, values)
end

local function runPLC(plc)
    while true do
        local ok, problem = pcall(poll, plc)
        if not ok then
            plcStatus(plc, false, tostring(problem))
            sendChanges()
        end
        sleep(ok and POLL or RETRY)
    end
end

-- HMIs -------------------------------------------------------------------

local SCADA_HEADER = "time,from,plc,tag,old,new,alarm"

local function findAccident(name)
    for _, accident in ipairs(accidents) do
        if accident.name:lower() == tostring(name):lower() then return accident end
    end
    error("There is no accident monitor called " .. tostring(name), 0)
end

-- What an HMI can ask for. The result is sent back, errors too
local requests = {}

function requests.tags()
    local list = {}
    for _, plc in ipairs(plcs) do
        for _, tag in ipairs(plc.tags or {}) do
            table.insert(list, {
                name = tag.id, plc = plc.name, type = tag.type, owner = tag.owner, comment = tag.comment,
                writable = tag.table == "coil" or tag.table == "holding", alarm = alarmOf(tag),
            })
        end
    end
    return list
end

function requests.read(message) return valuesOf(findTags(message.tags)) end

function requests.write(message, from)
    local tag, problem = libcondition.find(tostring(message.tag), tagNames)
    if not tag then error(problem, 0) end
    if not tag.plc.online then error(tag.plc.name .. " isn't answering", 0) end

    local old, value = tag.value, message.value
    libplc.write(tag, value)
    local now = liblog.now()
    local isAlarm = alarmOn.scada[tag.key] == valueText(tag, value)
    if isLogged("scada", tag) then
        logs.write("scada", SCADA_HEADER, liblog.csv(liblog.stamp(now), from, tag.plc.name, tag.id,
            valueText(tag, old), valueText(tag, value), isAlarm and "ALARM" or ""))
    end
    addEvent(from .. " set " .. tag.id .. "=" .. valueText(tag, value), isAlarm and colors.red or colors.yellow, now)
    if isAlarm then printAlarm(tag, value, now, from) end
end

function requests.subscribe(message, _, client)
    local tags, names = findTags(message.tags)
    local every = tonumber(message.every)
    if message.replaces then client.subscriptions[message.replaces] = nil end
    client.subscriptions[message.sub or 0] = {
        wanted = message.tags, every = every and math.max(0.05, every), nextAt = os.clock() + (every or 0),
        n = 0, changed = {}, names = names,
    }
    connectSubscription(client.subscriptions[message.sub or 0])
    return valuesOf(tags, names)
end

function requests.unsubscribe(message, _, client) client.subscriptions[message.sub or 0] = nil end

function requests.start(message, from)
    local accident = findAccident(message.name)
    if not accident.run then startAccident(accident, "by " .. from) end
end

function requests.stop(message, from)
    local accident = findAccident(message.name)
    if accident.run then stopAccident(accident, "by " .. from) end
end

function requests.signal(message, from)
    local known = false
    for _, accident in ipairs(accidents) do
        local stop = accident.config.stop
        if stop.type == "signal" and stop.signal:lower() == tostring(message.name):lower() then
            known = true
            if accident.run then accident.run.signal = accident.run.signal or from end
        end
    end
    if not known then error("No accident monitor stops on " .. tostring(message.name), 0) end
end

local function answer(message)
    if type(message) ~= "table" or message.scada ~= libscada.VERSION then return end
    if message.to and message.to ~= os.getComputerID() then return end
    local action = requests[message.type]
    if not action and message.type ~= "ping" then return end
    local from = type(message.from) == "string" and message.from or "computer " .. tostring(message.from or "?")

    -- A plain computer can send a signal and such without waiting for the answer
    if not message.client or type(message.id) ~= "number" then
        if not action then return end
        pcall(action, message, from, { subscriptions = {} })
        return
    end

    local client = clients[message.client]
    if not client then
        client = { replies = {}, subscriptions = {} }
        clients[message.client] = client
    end
    client.from, client.seen = from, os.clock()
    if message.type == "ping" then
        local known = 0
        for _ in pairs(client.subscriptions) do known = known + 1 end
        if known ~= message.subscriptions then -- this restarted, or forgot it. It will subscribe again
            client.subscriptions = {}
            send({ type = "expired", client = message.client })
        end
        return
    end

    -- Sent again because the answer didn't arrive, or took long
    local reply = client.replies[message.id]
    if reply then
        if reply.type then send(reply) end
        return
    end
    client.replies[message.id] = {}
    client.replies[message.id - 50] = nil

    local ok, result = pcall(action, message, from, client)
    reply = { type = "reply", client = message.client, id = message.id, ok = ok }
    if ok then reply.result = result else reply.error = tostring(result) end
    client.replies[message.id] = reply
    send(reply)
end

local function listen()
    while true do
        local _, _, channel, _, message = os.pullEvent("modem_message")
        if channel == libscada.PORT and isReady() then
            basalt.schedule(function() answer(message) end) -- writing waits for the PLC
        end
    end
end

local function heartbeat()
    local message = { type = "alive", time = liblog.now(), plcs = {}, alarms = {}, accidents = {} }
    for i, plc in ipairs(plcs) do message.plcs[i] = { unit = plc.unit, name = plc.name, online = plc.online } end
    for _, alarm in pairs(activeAlarms) do
        table.insert(message.alarms, { name = alarm.tag.id, plc = alarm.tag.plc.name, since = alarm.since,
            comment = alarm.tag.comment })
    end
    table.sort(message.alarms, function(a, b)
        if a.since ~= b.since then return a.since < b.since end
        return a.name < b.name
    end)
    for i, accident in ipairs(accidents) do
        message.accidents[i] = { name = accident.name, running = accident.run ~= nil, since = accident.run and accident.run.time }
    end
    send(message)
end

-- Anything on a timer ----------------------------------------------------

local function logContinuous()
    local header, row = { "time" }, { liblog.stamp(liblog.now()) }
    local active = {}
    for _, plc in ipairs(plcs) do
        for _, tag in ipairs(plc.tags or {}) do
            if isLogged("continuous", tag) then
                table.insert(header, plc.name .. "." .. tag.id)
                local value = valueText(tag, current(tag))
                table.insert(row, value)
                if value ~= "" and value == alarmOn.continuous[tag.key] then table.insert(active, tag.id) end
            end
        end
    end
    if #header == 1 then return end
    table.insert(header, "alarms")
    table.insert(row, table.concat(active, " "))
    logs.write("continuous", liblog.csv(table.unpack(header)), liblog.csv(table.unpack(row)))
end

local function runTimers()
    local interval = config.logging.continuous.interval
    local nextLog, nextBeat, nextFlush = os.clock(), 0, 0
    while true do
        sleep(0.05)
        local now = os.clock()
        for _, accident in ipairs(accidents) do checkStop(accident) end

        if isReady() then
            if now >= nextLog then
                nextLog = nextLog + interval
                if nextLog <= now then nextLog = now + interval end
                logContinuous()
            end
            eachSubscription(function(subscription, client, id)
                if subscription.every and now >= subscription.nextAt then
                    subscription.nextAt = math.max(subscription.nextAt + subscription.every, now)
                    sendValues(subscription, client, id)
                end
            end)
            if now >= nextBeat or statusChanged then
                nextBeat, statusChanged = now + HEARTBEAT, false
                heartbeat()
            end
        end

        for id, client in pairs(clients) do
            if now - client.seen > CLIENT_TIMEOUT then clients[id] = nil end
        end
        if now >= nextFlush then
            nextFlush = now + 1
            logs.flush()
        end
    end
end

-- Screen -----------------------------------------------------------------

local cw, ch = term.getSize()
term.setPaletteColor(colors.blue, 0x0000AA)
term.setPaletteColor(colors.white, 0xFFFFFF)
term.setPaletteColor(colors.lightGray, 0xAAAAAA)

local main = basalt.getMainFrame()
main.background = colors.blue
main:addLabel({ text = myName:sub(1, cw - 29), x = 1, y = 1, foreground = colors.lightGray })

local statusBar = main:addFrame({ x = 1, y = ch, width = cw, height = 1, background = colors.lightGray })
local statusLabel = statusBar:addLabel({ text = "Starting", x = 1, y = 1, height = 1, foreground = colors.black })

local pages, tabs = {}, {}
local function addPage(title, x, column)
    local page = {
        header = main:addLabel({ text = column, x = 2, y = 3, width = cw - 2, height = 1, foreground = colors.white }),
        list = main:addList({
            x = 2, y = 4, width = cw - 2, height = ch - 5, background = colors.blue, foreground = colors.lightGray,
            selectionBackground = colors.blue, selectionForeground = colors.white,
        }),
    }
    pages[title] = page
    tabs[title] = main:addButton({ text = title, x = x, y = 1, width = #title + 2, height = 1 })
    return page
end

local tagPage = addPage("Tags", cw - 26, ("%-20s %-12s %s"):format("Tag", "PLC", "Value"))
local eventPage = addPage("Events", cw - 19, "Events")
local accidentPage = addPage("Accidents", cw - 10, "Accident Monitors")
accidentPage.list.height = ch - 7
accidentPage.list.selectionBackground = colors.lightGray
accidentPage.list.selectionForeground = colors.black
accidentPage.list.emptyText = "None, SETUP adds them"
accidentPage.list.emptyTextColor = colors.lightGray

local startButton = main:addButton({ text = "Start", x = 2, y = ch - 2, width = 7, height = 1, background = colors.lightGray, foreground = colors.black })
local stopButton = main:addButton({ text = "Stop", x = 10, y = ch - 2, width = 6, height = 1, background = colors.lightGray, foreground = colors.black })

local function setItems(list, items)
    local offset = list.offset
    list.items = items
    list:setOffset(offset)
end

local currentPage

local function drawTags()
    local items = {}
    for _, plc in ipairs(plcs) do
        for _, tag in ipairs(plc.tags or {}) do
            local value = plc.online and valueText(tag, tag.value) or "not answering"
            table.insert(items, {
                text = ("%-20s %-12s %s"):format(tag.id:sub(1, 20), plc.name:sub(1, 12), value),
                fg = activeAlarms[tag.key] and colors.red or not plc.online and colors.gray or nil,
            })
        end
    end
    setItems(tagPage.list, items)
end

local function drawEvents()
    if not eventsChanged then return end
    eventsChanged = false
    local items = {}
    for i, event in ipairs(events) do items[i] = { text = event.text, fg = event.color } end
    setItems(eventPage.list, items)
end

local pickedAccident

local function drawAccidents()
    local items = {}
    for i, accident in ipairs(accidents) do
        local state = accident.run and ("logging for %.0f s"):format(os.clock() - accident.run.clock)
            or accident.problem or accident.fault or "waiting for " .. accident.config.start:gsub("%s+", " ")
        items[i] = {
            text = accident.name .. ": " .. state, selected = i == pickedAccident,
            fg = accident.run and colors.orange or (accident.problem or accident.fault) and colors.red or nil,
        }
    end
    setItems(accidentPage.list, items)
end

local function count(list)
    local total = 0
    for _ in pairs(list) do total = total + 1 end
    return total
end

local function plural(number, word) return number .. " " .. word .. (number == 1 and "" or "s") end

local function drawStatus()
    local online = 0
    for _, plc in ipairs(plcs) do online = online + (plc.online and 1 or 0) end
    local problem = logs.problem and "Can't log: " .. logs.problem or printProblem
    statusLabel.text = not isReady() and "Looking for the PLCs..." or problem
        or ("%d/%d PLCs, %s, %s"):format(online, #plcs, plural(count(activeAlarms), "alarm"), plural(count(clients), "HMI"))
        .. ", logging to " .. home
    statusLabel.foreground = problem and colors.red or colors.black
end

local draw = { Tags = drawTags, Events = drawEvents, Accidents = drawAccidents }

local function showPage(title)
    currentPage = title
    for name, page in pairs(pages) do
        page.header.visible, page.list.visible = name == title, name == title
        tabs[name].background = name == title and colors.white or colors.lightGray
        tabs[name].foreground = colors.black
    end
    startButton.visible, stopButton.visible = title == "Accidents", title == "Accidents"
    draw[title]()
end
for title, tab in pairs(tabs) do tab:onClick(function() showPage(title) end) end

accidentPage.list:onSelect(function(_, index)
    pickedAccident = index
    drawAccidents()
end)
startButton:onClick(function()
    local accident = accidents[pickedAccident]
    if accident and not accident.run then startAccident(accident, "by hand") end
    drawAccidents()
end)
stopButton:onClick(function()
    local accident = accidents[pickedAccident]
    if accident and accident.run then stopAccident(accident, "by hand") end
    drawAccidents()
end)

local function runScreen()
    while true do
        draw[currentPage]()
        drawStatus()
        sleep(0.5)
    end
end

-- Start ------------------------------------------------------------------

for _, modem in ipairs({ peripheral.find("modem") }) do modem.open(libscada.PORT) end

showPage("Tags")
basalt.schedule(listen)
for _, plc in ipairs(plcs) do basalt.schedule(function() runPLC(plc) end) end
basalt.schedule(runTimers)
basalt.schedule(runScreen)
if config.printer then basalt.schedule(runPrinter) end
basalt.run()

-- Ctrl+T ends it
for _, accident in ipairs(accidents) do
    if accident.run then stopAccident(accident, "the SCADA was closed") end
end
logs.flush()
for i = 0, 15 do
    term.setPaletteColor(2 ^ i, term.nativePaletteColor(2 ^ i))
end
term.setBackgroundColor(colors.black)
term.setTextColor(colors.white)
term.clear()
term.setCursorPos(1, 1)
print("SCADA stopped" .. (logs.problem and ", the last lines weren't saved: " .. logs.problem or ""))
