# Structured Text compiler
`st routine.st` compiles to `routine.lua` in the current folder. `st routine.st disk` puts it on a floppy instead. Copy it next to `ProgrammableLogicController.lua` on the PLC and restart the PLC. If there is an error nothing is written.

Names from the PLC's `io.csv` are reached with `VAR_EXTERNAL`, and must have the same type there. Addresses work too, either declared (`Setpoint AT %MW5 : INT := 50;`) or directly (`%IX0.0`). A bare `%QW1` is a WORD, so declare it if you want an INT.

`st.lua` needs `libint64.lua` next to it.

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
