local on = ... ~= "off"
local modem = peripheral.find("modem") or error("No modem", 0)
modem.open(1502)

-- transaction, protocol, length, unit, function 5 (write coil), address, value
modem.transmit(502, 1502, string.pack(">I2I2I2BBI2I2",
    1, 0, 6, 1, 5, 2048, on and 0xFF00 or 0))

local timer = os.startTimer(2)
while true do
    local event, id, channel, _, reply = os.pullEvent()
    if event == "timer" and id == timer then
        printError("No answer from the PLC")
        break
    elseif event == "modem_message" and channel == 1502 then
        print(reply:byte(8) == 5 and "SyncCommand " .. tostring(on) or "PLC refused it")
        break
    end
end