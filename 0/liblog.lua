-- Log files, kept as .csv. Lines are held in memory and written by flush()
local module = {}

local MAX_FILE = 50000 -- bytes, then a new file is started
local KEEP_FREE = 10000 -- bytes left free on the disk
local MAX_WAITING = 2000 -- lines kept while the disk can't be written to

-- Milliseconds since 1970
function module.now() return os.epoch("utc") end

function module.date(time, format) return os.date(format or "%Y-%m-%d %H:%M:%S", math.floor(time / 1000)) end

function module.stamp(time) return module.date(time) .. (".%03d"):format(time % 1000) end

-- A line of csv
function module.csv(...)
    local fields = table.pack(...)
    for i = 1, fields.n do
        local text = fields[i] == nil and "" or tostring(fields[i])
        if text:find('[,"\r\n]') then text = '"' .. text:gsub('"', '""') .. '"' end
        fields[i] = text
    end
    return table.concat(fields, ",")
end

-- home has to exist already, the logs go in a folder inside it
function module.new(home)
    local folder = home .. "/logs"
    local logs = { problem = nil }
    local files = {} -- { [name] = { header, lines, path, once } }
    local order = {}

    -- Deletes the oldest log to make room, never an accident or one in use
    local function deleteOldest()
        local oldest, age
        for _, name in ipairs(fs.list(folder)) do
            local path = folder .. "/" .. name
            local used = false
            for _, file in pairs(files) do used = used or file.path == path end
            if not used and name:find("^%l+ %d+%-%d+%-%d+ %d+%.csv$") then
                local modified = fs.attributes(path).modified
                if not age or modified < age then oldest, age = path, modified end
            end
        end
        if oldest then fs.delete(oldest) end
        return oldest ~= nil
    end

    local function firstLine(path)
        local file = fs.open(path, "r")
        if not file then return end
        local line = file.readLine()
        file.close()
        return line
    end

    -- Carries on with today's last file if it has room and the same columns
    local function pickPath(name, file)
        local day = name .. " " .. module.date(module.now(), "%Y-%m-%d") .. " "
        local last = 0
        for _, found in ipairs(fs.list(folder)) do
            if found:sub(1, #day) == day then
                last = math.max(last, tonumber(found:sub(#day + 1):match("^(%d+)%.csv$")) or 0)
            end
        end
        local path = folder .. "/" .. day .. last .. ".csv"
        if last > 0 and fs.getSize(path) < MAX_FILE and firstLine(path) == file.header then return path end
        return folder .. "/" .. day .. last + 1 .. ".csv"
    end

    local function save(name, file)
        -- Without this it would write to the computer once the disk is taken out
        if not fs.isDir(home) then error(home .. " is gone", 0) end
        fs.makeDir(folder)

        if file.once then fs.makeDir(fs.getDir(file.path)) end
        if not file.once then file.path = pickPath(name, file) end
        local text = table.concat(file.lines, "\n") .. "\n"
        if not fs.exists(file.path) then text = file.header .. "\n" .. text end
        while fs.getFreeSpace(folder) < #text + KEEP_FREE do
            if not deleteOldest() then error("The disk is full", 0) end
        end

        local handle, reason = fs.open(file.path, "a")
        if not handle then error(reason, 0) end
        local ok, problem = pcall(handle.write, text)
        handle.close()
        if not ok then error(problem, 0) end
        file.lines = {}
    end

    local function saveAll()
        local problem
        for i = #order, 1, -1 do
            local name = order[i]
            local file = files[name]
            if #file.lines > 0 then
                local ok, reason = pcall(save, name, file)
                if not ok then
                    problem = tostring(reason)
                    while #file.lines > MAX_WAITING do table.remove(file.lines, 1) end
                end
            end
            if file.finished and #file.lines == 0 then
                files[name] = nil
                table.remove(order, i)
            end
        end
        return problem
    end

    -- Writes everything to the disk. If it can't, logs.problem says why and it is tried again next time
    function logs.flush() logs.problem = saveAll() end

    local function open(name, file)
        files[name] = file
        order[#order + 1] = name
    end

    -- Adds a line to one of the daily logs
    function logs.write(name, header, line)
        if files[name] and files[name].header ~= header then
            logs.flush()
            files[name].header, files[name].lines = header, {}
        end
        if not files[name] then open(name, { header = header, lines = {} }) end
        table.insert(files[name].lines, line)
    end

    -- Starts a log with a file of its own
    function logs.start(name, header)
        local base = folder .. "/accidents/" .. name .. " " .. module.date(module.now(), "%Y-%m-%d %H.%M.%S")
        local path, number = base .. ".csv", 1
        while files[path] or fs.exists(path) do
            number = number + 1
            path = base .. " " .. number .. ".csv"
        end
        local file = { header = header, lines = {}, path = path, once = true }
        open(path, file)
        return {
            path = path,
            write = function(line) table.insert(file.lines, line) end,
            finish = function() file.finished = true end,
        }
    end

    return logs
end

return module
