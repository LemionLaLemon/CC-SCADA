-- For HMIs: talks to the SCADA over modem. Only needs this file.
-- Messages are described in the README
local module = {}

module.PORT, module.REPLY_PORT = 2404, 2405
module.VERSION = 1

local PING = 2 -- seconds between telling the SCADA this is still here
local LOST = 3 -- seconds without a heartbeat until the SCADA counts as gone
local TRIES = 6 -- one a second

-- Sends on every modem, and hears on them too
function module.transmit(port, replyPort, message)
    local found = false
    message.scada = module.VERSION
    for _, modem in ipairs({ peripheral.find("modem") }) do
        modem.open(replyPort)
        modem.transmit(port, replyPort, message)
        found = true
    end
    if not found then error("No modem", 0) end
end

local function openModems()
    local modems = { peripheral.find("modem") }
    if #modems == 0 then error("No modem", 0) end
    for _, modem in ipairs(modems) do modem.open(module.REPLY_PORT) end
end

local function isReply(channel, message)
    return channel == module.REPLY_PORT and type(message) == "table" and message.scada == module.VERSION
end

-- Waits for a SCADA's heartbeat. which is its computer ID or label, or nil for any.
-- Gives up after this many seconds, or never
function module.connect(which, seconds)
    openModems()
    local first
    local timer = seconds and os.startTimer(seconds)
    while not first do
        local event, id, channel, _, message = os.pullEvent()
        if event == "timer" and id == timer then error("No SCADA answered", 0) end
        if event == "modem_message" and isReply(channel, message) and message.type == "alive"
            and (which == nil or which == message.from or which == message.name) then
            first = message
        end
    end
    if timer then os.cancelTimer(timer) end

    ---@class SCADALink
    ---@field id integer the SCADA's computer ID
    ---@field name string
    ---@field online boolean
    ---@field status { plcs: table[], alarms: table[], accidents: table[] } from the last heartbeat
    ---@field values table<string, boolean|number|string> newest value of every subscribed tag, nil while it can't be read
    ---@field onStatus fun(status: table, online: boolean)? called on every heartbeat, and when the SCADA goes away
    local link = { id = first.from, name = first.name, online = true, status = first, values = {} }

    local client = ("%d %d %d"):format(os.getComputerID(), os.epoch("utc"), math.random(1, 1000000))
    local lastId = 0
    local lastSubscription = 0
    local subscriptions = {} -- by id
    local lastSeen = os.clock()

    local function send(kind, fields)
        lastId = lastId + 1
        local message = { type = kind, to = link.id, client = client, id = lastId,
            from = os.getComputerLabel() or "Computer " .. os.getComputerID() }
        for name, value in pairs(fields or {}) do message[name] = value end
        module.transmit(module.PORT, module.REPLY_PORT, message)
        return message
    end

    -- Sends a request and waits for the answer. The SCADA only does it once, however often it arrives
    local function request(kind, fields)
        local message = send(kind, fields)
        for try = 1, TRIES do
            local timer = os.startTimer(1)
            while true do
                local event, id, channel, _, reply = os.pullEvent()
                if event == "timer" and id == timer then break end
                if event == "modem_message" and isReply(channel, reply) and reply.type == "reply"
                    and reply.client == client and reply.id == message.id then
                    os.cancelTimer(timer)
                    if not reply.ok then error(reply.error, 0) end
                    return reply.result
                end
            end
            if try < TRIES then module.transmit(module.PORT, module.REPLY_PORT, message) end
        end
        error("No answer from the SCADA", 0)
    end

    local function newSubscriptionId()
        lastSubscription = lastSubscription + 1
        return lastSubscription
    end

    local function ping()
        local count = 0
        for _ in pairs(subscriptions) do count = count + 1 end
        send("ping", { subscriptions = count })
    end

    local function apply(subscription, result)
        local function set(name, value)
            link.values[name] = value
            if subscription.changed then subscription.changed(name, value) end
        end
        for name, value in pairs(result.values) do set(name, value) end
        for _, name in pairs(result.offline) do set(name, nil) end
    end

    -- Each one gets a new ID, so what was still on its way to the old one is ignored
    local function resubscribe(subscription)
        local old = subscription.id
        subscriptions[old] = nil
        subscription.id = newSubscriptionId()
        subscriptions[subscription.id] = subscription
        subscription.n = 0
        subscription.asked = os.clock()
        subscription.request = send("subscribe",
            { sub = subscription.id, replaces = old, tags = subscription.tags, every = subscription.every }).id
    end

    local function resubscribeAll()
        local all = {}
        for _, subscription in pairs(subscriptions) do all[#all + 1] = subscription end
        for _, subscription in ipairs(all) do resubscribe(subscription) end
    end

    -- Every tag: { name, plc, type, comment, owner, writable, alarm }
    function link.tags() return request("tags") end

    -- Value of a tag, or a table of values for a list of them
    function link.read(tags)
        local list = type(tags) == "table" and tags or { tags }
        local result = request("read", { tags = list })
        if list == tags then return result.values end
        if result.offline[1] then error("The PLC with " .. tags .. " isn't answering", 0) end
        return result.values[tags]
    end

    -- Waits until the PLC has it
    function link.write(tag, value) request("write", { tag = tag, value = value }) end

    -- Calls changed(name, value) now and whenever one changes. tags is a name, a list, or "all".
    -- value is nil while it can't be read. With every, it gets all of them every that many seconds instead.
    -- Returns a function that ends it. link.run has to be running
    function link.subscribe(tags, changed, every)
        if type(tags) == "string" and tags ~= "all" then tags = { tags } end
        local subscription = { id = newSubscriptionId(), tags = tags, changed = changed, every = every, n = 0 }
        local result = request("subscribe", { sub = subscription.id, tags = tags, every = every })
        subscriptions[subscription.id] = subscription
        apply(subscription, result)
        return function()
            subscriptions[subscription.id] = nil
            send("unsubscribe", { sub = subscription.id })
        end
    end

    -- Starts or stops an accident monitor by hand
    function link.startAccident(name) request("start", { name = name }) end
    function link.stopAccident(name) request("stop", { name = name }) end

    -- Acknowledges the alarm of a tag, or all of them without a name
    function link.ack(name) request("ack", { name = name }) end

    -- Removes the alarm of a tag if it has cleared, or all that have
    function link.reset(name) request("reset", { name = name }) end

    -- Ends the accident logs that stop on this signal
    function link.signal(name) request("signal", { name = name }) end

    local function lost()
        link.online = false
        for _, subscription in pairs(subscriptions) do
            local gone = {}
            for name in pairs(link.values) do gone[#gone + 1] = name end
            if subscription.tags ~= "all" then gone = subscription.tags end
            apply(subscription, { values = {}, offline = gone })
        end
        for name in pairs(link.values) do link.values[name] = nil end
        if link.onStatus then link.onStatus(link.status, false) end
    end

    local function received(message)
        if message.type == "alive" then
            lastSeen = os.clock()
            link.status, link.name = message, message.name
            if not link.online then
                link.online = true
                resubscribeAll()
            end
            if link.onStatus then link.onStatus(message, true) end
        elseif message.client ~= client then
            return
        elseif message.type == "expired" then
            resubscribeAll()
        elseif message.type == "values" then
            local subscription = subscriptions[message.sub]
            if not subscription or subscription.asked or message.n <= subscription.n then return end
            if message.n > subscription.n + 1 then return resubscribe(subscription) end -- missed some
            subscription.n = message.n
            apply(subscription, message)
        elseif message.type == "reply" then
            for _, subscription in pairs(subscriptions) do
                if subscription.request == message.id then
                    subscription.request = nil
                    if message.ok then
                        subscription.asked = nil
                        apply(subscription, message.result)
                    end
                    return
                end
            end
        end
    end

    -- Keeps everything up to date. Run it next to the rest of the program, with
    -- parallel.waitForAny(link.run, ...) or basalt.schedule(link.run)
    function link.run()
        lastSeen = os.clock()
        ping()
        local timer = os.startTimer(PING)
        while true do
            local event, id, channel, _, message = os.pullEvent()
            if event == "modem_message" and isReply(channel, message) and message.from == link.id then
                received(message)
            elseif event == "timer" and id == timer then
                timer = os.startTimer(PING)
                if link.online and os.clock() - lastSeen > LOST then lost() end
                ping()
                local late = {}
                for _, subscription in pairs(subscriptions) do
                    if link.online and subscription.asked and os.clock() - subscription.asked > PING then
                        late[#late + 1] = subscription
                    end
                end
                for _, subscription in ipairs(late) do resubscribe(subscription) end
            end
        end
    end

    return link
end

return module
