(* Lamp follows the switch, names come from io.csv on the PLC *)
PROGRAM Main
VAR_EXTERNAL
    IncomingRPM : REAL;
    RunningRPM : REAL;
    TieBreaker : BOOL;
END_VAR
VAR
    SyncCommand AT %MX0.0 : BOOL;
    RunningIsPositive AT %MX0.1 : BOOL;
    IncomingIsPositive AT %MX0.2 : BOOL;
END_VAR

RunningIsPositive := RunningRPM > 0;
IncomingIsPositive := IncomingRPM > 0;

IF SyncCommand = TRUE THEN
    IF RunningRPM = 0 OR RunningIsPositive = IncomingIsPositive THEN
        TieBreaker := FALSE;
    ELSE
        TieBreaker := TRUE;
    END_IF;
ELSE
    TieBreaker := TRUE;
END_IF;
END_PROGRAM
