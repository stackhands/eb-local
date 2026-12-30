---- MODULE LmodProbe ----
\* Models initDefinesModule in src/main.zig and probeInit in src/launcher.zig.
EXTENDS Integers, Sequences

CONSTANT HonourReadable
CONSTANT HonourDefines
CONSTANT StartShell
CONSTANT KeepFirst
CONSTANT LoseType

VARIABLES
    phase,
    index,
    chosen,
    shell

vars == <<phase, index, chosen, shell>>

Readable == <<FALSE, TRUE, TRUE, TRUE>>
Defines == <<TRUE, FALSE, TRUE, TRUE>>

Init ==
    /\ phase = "probe"
    /\ index = 1
    /\ chosen = 0
    /\ shell = FALSE

Probe ==
    /\ phase = "probe"
    /\ index <= 4
    /\ IF (IF HonourReadable THEN Readable[index] ELSE TRUE) /\ (IF HonourDefines THEN Defines[index] ELSE TRUE)
       THEN /\ chosen' = IF KeepFirst /\ chosen # 0 THEN chosen ELSE index
            /\ phase' = IF KeepFirst THEN "done" ELSE "probe"
       ELSE /\ chosen' = chosen
            /\ phase' = "probe"
    /\ index' = IF LoseType THEN 9 ELSE index + 1
    /\ shell' = StartShell

Finish ==
    /\ phase = "probe"
    /\ index = 5
    /\ phase' = "done"
    /\ UNCHANGED <<index, chosen, shell>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Probe \/ Finish \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"probe", "done"}
    /\ index \in 1..5
    /\ chosen \in 0..4
    /\ shell \in BOOLEAN

NoShell == shell = FALSE

NamesFirstDefining == phase = "done" => chosen = 3

====
