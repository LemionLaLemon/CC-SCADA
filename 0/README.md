# Structured Text compiler
`st routine.st` compiles to `routine.lua` in the current folder. `st routine.st disk` puts it on a floppy instead. Copy it next to `ProgrammableLogicController.lua` on the PLC and restart the PLC. If there is an error nothing is written.

Names from the PLC's `io.csv` are reached with `VAR_EXTERNAL`, and must have the same type there. Addresses work too, either declared (`Setpoint AT %MW5 : INT := 50;`) or directly (`%IX0.0`). A bare `%QW1` is a WORD, so declare it if you want an INT.

`st.lua` needs `libst.lua` (the compiler) and `libint64.lua` next to it.

## What it supports
Structured Text and the common elements of IEC 61131-3, third edition.

- Every statement, including `EXIT`, `CONTINUE`, `RETURN` and `?=`
- Every elementary type: `BOOL BYTE WORD DWORD LWORD`, `SINT INT DINT LINT` and unsigned, `REAL LREAL`, `TIME DATE TOD DT` and the long versions, `STRING WSTRING CHAR WCHAR`
- Arrays, `ARRAY[*]`, structures, `AT` and `OVERLAP` in structures, enumerations, named values, subranges, `REF_TO`
- `PROGRAM`, `FUNCTION`, `FUNCTION_BLOCK`, `CLASS`, `INTERFACE`, `METHOD`, with `EXTENDS`, `IMPLEMENTS`, `ABSTRACT`, `FINAL`, `OVERRIDE`, `THIS`, `SUPER` and access levels. As the standard says, methods and variables are `PROTECTED` unless marked `PUBLIC`
- `NAMESPACE`, `USING`, `CONFIGURATION`, `RESOURCE`, `TASK`, `VAR_GLOBAL`, `VAR_CONFIG` for `%I*` addresses, `VAR_ACCESS`. Without a configuration every program runs on every scan
- `RETAIN`, `R_EDGE`/`F_EDGE`, `EN`/`ENO`, parts of values like `w.3` and `w.%B1`, characters of strings like `s[1]`
- Blocks: `TON TOF TP` (also `_LTIME`), `CTU CTD CTUD` (also `_DINT _UDINT _LINT _ULINT`), `R_TRIG F_TRIG`, `SR RS`, `RTC`
- Functions: arithmetic, math, bit shifts, selection, comparison, strings, time and date, byte order, type conversions

## Limits
- One `RESOURCE` per file, since the PLC is one
- Addresses have one number (`%IW2`, or `%IX2.0`), not deeper levels like `%IW2.5.7`
- Whole instances can't be assigned to each other, use `REF_TO` or an interface
- `VAR_ACCESS` paths are compiled and checked, but Modbus only reaches memory by address, so use `%M` for SCADA
- The graphical languages, IL and SFC are not part of this

## Choices the standard leaves open
- Integers wrap on overflow. Dividing by zero, a bad array index or a subrange violation faults the PLC
- REAL to integer rounds to nearest, halves to even, and stops at the ends of the type's range
- `WORD_TO_BOOL` takes the lowest bit, `INT_TO_BOOL` is true for anything but 0
- `VAR_IN_OUT` numbers are copied in and back out around the call
- A block's timing only moves once per scan, and TIME resolution is 1 ms. LTIME counts in nanoseconds, but the PLC's clock only moves in game ticks
- LTIME as a number is in nanoseconds, TIME in milliseconds
- WSTRING is UTF-16, so an emoji counts as two characters

# Finding PLCs
`discover` lists every PLC on the network with its tags, `discover 1` only PLC 1. ST variables are listed if they have an address. For programs:
```lua
local libplc = require("libplc")
for _, plc in ipairs(libplc.find()) do -- unit, name, program
    for _, tag in ipairs(libplc.tags(plc.unit)) do
        -- name, type, addr, table, address, count, owner, comment
        print(plc.name, tag.name, tag.type, tag.table, tag.address)
    end
end
```
`table` is `coil`, `discrete`, `input` or `holding`, and `address` and `count` are what goes in the Modbus request.

- `libplc.read(tag)` gives the value, `libplc.write(tag, value)` sets it
- `libplc.readAll(tags)` gives the values in the same order, much quicker than one at a time
- Write to `%M` tags to command the PLC, its program sets the outputs again on every scan
- TIME is in milliseconds. 64 bit integers past 2^53 are read as text, and can be written as text
- No answer, or a value that doesn't fit, is an error, so use `pcall`

These functions wait for answers. With Basalt, call them inside `basalt.schedule`.

# SCADA setup
`SETUP` asks what to monitor and log, and writes `config.json` to the picked folder. Running it again with the same folder carries on from what is there. It needs every `lib*.lua` in this folder. `libiec.lua` and `libbit.lua` are copies of the PLC's, so copy them again if those change.

- `plcs`: `unit` and `name`
- `logging`: `continuous` (with `interval` in seconds), `changes` and `scada`, each with
  - `all`: log every tag, `tags` then only lists the ones with an alarm
  - `tags`: `unit`, `owner` and `name` as `libplc.tags` gives them, and `alarm` if it is an alarm on `"TRUE"` or `"FALSE"`
- `accidents`: `name`, `start` (the condition), `minimum` seconds to log for, and `stop`, where `type` is `none`, `signal` (with `signal`, its name) or `condition` (with `condition`)
- `printer`: name of the printer to print logs to, missing if none

## Conditions
Structured Text that gives a BOOL, like `Reverse = TRUE AND RunningRPM > 5`. Tags go by their name. If more than one has that name use `PLC1_Reverse`, or `Main_Reverse` for the one in program Main. `Bits[1]` is `Bits_1`. Blocks like TON need a program, so they can't be used.
```lua
local libcondition = require("libcondition")
local names = libcondition.names(tags) -- from libplc.tags, of every PLC
local condition, problem = libcondition.compile("Reverse = TRUE", names)
local result = libcondition.test(condition) -- reads the tags, then true or false
```
To check many conditions at once read the tags yourself and call `condition.evaluate(values)`, with the values of `condition.tags` in order.

# SCADA
`SCADA` runs what `SETUP` saved. It uses the `config.json` saved last, or `SCADA /disk/SCADA` picks one. Restart it after running `SETUP` again. It shows alarms, commands and problems as they happen, everything else is for the HMIs. Ctrl+T ends it. To start it with the computer, put `shell.run("SCADA")` in `startup.lua`.

Every PLC is read about five times a second, so anything shorter than that can be missed.

## Logs
They are `.csv` files in `logs` next to `config.json`, with the real date and time.

- `continuous`, `changes` and `scada` start a new file every day, and when one gets to 50 kB
- `accidents/` has a file for each accident: every value from up to 10 seconds before it started, then every change. `seconds` is counted from the start
- When the disk is nearly full the oldest log is deleted, but never an accident. If there are only accidents left it stops logging and says so
- A PLC that stops answering or comes back is always in `changes`

An accident starts when its condition becomes true, and has to become false before it can start again. If it's already true when the SCADA starts, that counts too. After the minimum time it ends on its signal or condition, or right away if it has none. A signal that came earlier counts.

The printer gets alarms and accidents, not the other logs. Alarms are collected until the page is full, for 30 seconds at most. An accident gets up to two pages or so, with the changes of BOOL tags.

Only `SETUP` needs Basalt, and it installs it again when it's missing. So `delete basalt.lua` leaves 200 kB more for logs.

# HMIs
The SCADA talks to HMIs on every modem it has, so for a pocket computer put a wireless or ender modem on it. The PLCs are only asked over the wired ones, if there are any.

Copy `libscada.lua` to the HMI, it doesn't need anything else. The SCADA is found by its heartbeat.
```lua
local libscada = require("libscada")
local scada = libscada.connect() -- or connect("Control Room"), by label or ID

local function screen()
    scada.subscribe({ "IncomingRPM", "TieBreaker" }, function(name, value)
        print(name, value) -- right away, then on every change. nil if it can't be read
    end)
    scada.write("SyncCommand", true)
end

scada.onStatus = function(status, online) end -- every heartbeat, and when it's lost
parallel.waitForAll(scada.run, screen) -- with Basalt, basalt.schedule(scada.run)
```
Tags go by the same names as in conditions, upper or lower case.

- `scada.subscribe(tags, changed, every)`: a name, a list, or `"all"`. With `every` it sends all of them every that many seconds, for graphs. Returns a function that ends it
- `scada.values[name]`: the newest value of anything subscribed to
- `scada.read(tag)`, or a list for a table of values
- `scada.write(tag, value)` waits until the PLC has it
- `scada.tags()`: `name`, `plc`, `type`, `owner`, `comment`, `writable` and `alarm` of every tag
- `scada.startAccident(name)`, `scada.stopAccident(name)`
- `scada.ack(name)` acknowledges the alarm of a tag, and `scada.reset(name)` removes it if it has cleared. Without a name they do all of them
- `scada.signal(name)` ends the accidents that stop on that signal
- `scada.online`, and `scada.status` with `plcs` (`unit`, `name`, `online`), `alarms` (`name`, `plc`, `since`, `comment`, `active`, `acked`, `cleared`) and `accidents` (`name`, `running`, `since`)

Alarms are kept by the SCADA, so acknowledging or resetting one does it on every HMI. One stays in `alarms` after it has cleared (`active` is false, and `cleared` is when) until it's reset. If it comes back before that, it's a new one that isn't acknowledged. The list isn't saved, so after a restart whatever is still active counts as new.

What goes wrong is an error, so use `pcall` for anything that waits. Subscriptions come back by themselves when the SCADA or a PLC restarts.

## Messages
Tables over modem, without any security, like the Modbus. With a wireless modem that means anyone in range can send commands. HMIs send on channel 2404 and the SCADA on 2405. Every message has `scada = 1` (the version) and `type`.

- The SCADA sends `alive` every second, and when something in it changes: `from` (its ID), `name`, `plcs`, `alarms`, `accidents`. After 3 seconds without one it counts as gone
- Requests have `to` (the SCADA's ID), `from` (a name for the logs), `client` (any unique text) and `id` (a number that goes up). The answer is a `reply` with the same `client` and `id`, `ok`, and `result` or `error`. Sending one again with the same `id` only repeats the answer
- Requests are `tags`, `read` (`tags`), `write` (`tag`, `value`), `subscribe` (`sub`, `tags`, `every`, `replaces`), `unsubscribe` (`sub`), `start`, `stop` and `signal` (`name`), `ack` and `reset` (`name`, or all without one)
- Subscribers get `values`: `sub`, `n` (goes up by one, so a missed one is noticed), `values` by name, and `offline`, the names that can't be read
- HMIs send `ping` every 2 seconds with how many `subscriptions` they have. After 10 seconds without anything they are forgotten. `expired` means subscribe again

Without `client` and `id` there is no answer, so any computer can end an accident log with
```lua
modem.transmit(2404, 2405, { scada = 1, type = "signal", name = "Reset" })
```
