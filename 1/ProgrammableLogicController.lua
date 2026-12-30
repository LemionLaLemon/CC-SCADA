require("./libterm")

-- Network Configuration
local MODEM = peripheral.find("modem")
local PORT = 502 -- Modbus TCP default

if not MODEM then
    warn("Modem not found, running loaded routine")
    return
end

local err = MODEM.open(PORT)
if err then
    error("Port " .. PORT .. "failed to open: " .. err, 0)
end

print("Port " .. PORT .. " open to Modbus TCP")