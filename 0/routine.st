PROGRAM Main
VAR_EXTERNAL
    IncomingRPM : REAL;
    RunningRPM : REAL;
    TieBreaker : BOOL;
    ReversePowerAnn : BOOL;
    IncomingTrippedAnn : BOOL;
    IncomingGearshift : BOOL;
END_VAR
VAR
    SyncCommand AT %MX0.0 : BOOL;
    RunningIsPositive AT %MX0.1 : BOOL;
    IncomingIsPositive AT %MX0.2 : BOOL;
    ReverseRequired AT %MX0.3 : BOOL;
    Reverse AT %MX0.4 : BOOL;
    ShiftDelay : TON;
END_VAR

RunningIsPositive := RunningRPM > 0;
IncomingIsPositive := (IncomingRPM > 0) <> Reverse;

IF RunningRPM = 0 THEN
    ReverseRequired := FALSE;
ELSE
    ReverseRequired := RunningIsPositive <> IncomingIsPositive;
END_IF;

ShiftDelay(IN := SyncCommand AND IncomingRPM <> 0 AND Reverse = ReverseRequired, PT := T#500ms);

IncomingTrippedAnn := IncomingRPM = 0;
ReversePowerAnn := (ReverseRequired <> Reverse) AND NOT IncomingTrippedAnn;

TieBreaker := NOT ShiftDelay.Q;

IF TieBreaker THEN
    Reverse := ReverseRequired;
END_IF;

IncomingGearshift := Reverse;
END_PROGRAM
