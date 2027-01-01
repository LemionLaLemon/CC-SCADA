# Programmable Logic Controller
This directory is used to hold code for the Programmable Logic Controller

## IMPORTANT: Defaults
Redstone Relays will power off by default when a world is reloaded. Please use a latching circuit and proper logic to handle turning on something and turning off something, or make the the relay's powered off state whatever is safe. Example: for power plant clutches you DO NOT want to trip, you can use the redstone relay's output since it defaults to off and off means synchronized, otherwise if the signal is inverted your plant will trip off the grid on reload. Or if it is a process belt that should start off and wait on the PLC, invert the signal.

The PLC will attempt to pull from the last saved value then the default value in io.csv otherwise.

Digital logic generally should not be trusted heavily with safety critical equipment, and the circuit and PLC defaults should default to a safe state.

## Files
- `routine.lua` is the program, made by `st` on computer 0. Without it the PLC only runs IO and Modbus
- `io.csv` ties peripherals to addresses. Datatypes are `BOOL` (`%IX0.0`), `SINT USINT BYTE` (`%IB0`), `INT UINT WORD` (`%IW0`), `DINT UDINT DWORD REAL TIME` (`%ID0`, TIME in ms) and `LINT ULINT LWORD LREAL LTIME` (`%IL0`, LTIME in ns). Peripherals only take normal numbers, so 64 bit integers are rounded past 2^53 there, but nowhere else. The number counts in units of its own size, so `%MD1` is the same memory as `%MW2` and `%MW3`
- `retain.dat` holds outputs, all of `%M`, and `RETAIN` variables, saved at most once a second. Delete it for a cold start

## Faults
If the program does something impossible (dividing by zero, a bad array index, a loop that takes over a second) the PLC stops it, prints the line in the .st file, and holds every output at its default from io.csv until it is restarted. Modbus keeps answering.

## Modbus
Modbus TCP frames sent as strings straight over the modem on channel 502. The unit ID is the computer's ID, since every PLC on the network hears the same channel. Unit 0 is a broadcast and gets no answer. There is no security, anyone on the network can write.

| Table | Address | Memory |
| --- | --- | --- |
| Coils | 0-2047 | `%QX0.0`-`%QX255.7` (byte * 8 + bit) |
| Coils | 2048-4095 | `%MX0.0`-`%MX255.7` |
| Discrete inputs | 0-2047 | `%IX0.0`-`%IX255.7` |
| Input registers | 0-127 | `%IW0`-`%IW127` |
| Holding registers | 0-127 | `%QW0`-`%QW127` |
| Holding registers | 1024-1151 | `%MW0`-`%MW127` |

Addresses are the ones in the frame, starting at 0. 32 bit values take two registers and 64 bit values four, low word first. Functions 1, 2, 3, 4, 5, 6, 15, 16, 20, 22, 23 and 43 are supported.

The program writes its outputs on every scan, so to command something from SCADA write to `%M` and have the program use that.

### Discovery
- Function 43/14 (read device identification) gives the computer's label as the product name and the .st file as the application name
- Function 20 (read file record) gives the tag list, starting in file 1. It is the length in bytes as a 32 bit number, high word first, then a line per tag with tabs between name, type, address, Modbus table, Modbus address, count, owner and comment

The list has everything in `io.csv` and every ST variable with an address. `libplc.lua` on computer 0 reads it.

Reading coil 0 of PLC 1 from another computer:
```lua
local modem = peripheral.find("modem")
modem.open(1502)
-- transaction, protocol, length, unit, function, address, count
modem.transmit(502, 1502, string.pack(">I2I2I2BBI2I2", 1, 0, 6, 1, 1, 0, 1))
local _, _, _, _, reply = os.pullEvent("modem_message")
print(reply:byte(10)) -- 1 if the lamp is on
```
