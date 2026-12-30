---- MODULE SessionEnv ----
EXTENDS Integers

CONSTANTS
    ForgetEnv,
    ShiftEnv,
    LoseType

VARIABLES
    phase,
    recorded,
    pathHasEnv,
    dumped

vars == <<phase, recorded, pathHasEnv, dumped>>

SessionEnv(r, onPath) ==
    IF ForgetEnv THEN
        IF onPath THEN r ELSE -1
    ELSE IF ShiftEnv THEN r + 1
    ELSE r

Init ==
    /\ phase = "start"
    /\ recorded \in 0 .. 2
    /\ pathHasEnv = TRUE
    /\ dumped = -1

Narrow ==
    /\ phase = "start"
    /\ phase' = "narrow"
    /\ pathHasEnv' \in BOOLEAN
    /\ UNCHANGED <<recorded, dumped>>

Dump ==
    /\ phase = "narrow"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ dumped' = SessionEnv(recorded, pathHasEnv)
    /\ UNCHANGED <<recorded, pathHasEnv>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Narrow \/ Dump \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "narrow", "done"}
    /\ recorded \in 0 .. 2
    /\ pathHasEnv \in BOOLEAN
    /\ dumped \in -1 .. 3

SessionEnvSurvivesNarrowedPath ==
    phase = "done" /\ ~pathHasEnv => dumped = recorded

SessionEnvKeepsRecorded ==
    phase = "done" => dumped = recorded
====
