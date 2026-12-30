---- MODULE EnvUndo ----
\* Models decide and record in src/envundo.zig and cmdEnvUndo in src/main.zig.
EXTENDS Integers

CONSTANT RestoreWhenSame
CONSTANT KeepWhenChanged
CONSTANT ReportWhenChanged
CONSTANT LoseType

VARIABLES
    phase,
    original,
    applied,
    current,
    result,
    reported

vars == <<phase, original, applied, current, result, reported>>

Vals == {"unset", "empty", "one", "two"}

Init ==
    /\ phase = "start"
    /\ original \in Vals
    /\ applied \in Vals
    /\ current \in Vals
    /\ result = "unset"
    /\ reported = FALSE

Undo ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ result' = IF current = applied
                 THEN IF RestoreWhenSame THEN original ELSE current
                 ELSE IF KeepWhenChanged THEN current ELSE original
    /\ reported' = IF current # applied THEN ReportWhenChanged ELSE FALSE
    /\ UNCHANGED <<original, applied, current>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Undo \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ original \in Vals
    /\ applied \in Vals
    /\ current \in Vals
    /\ result \in Vals
    /\ reported \in BOOLEAN

RestoresUnchanged == (phase = "done" /\ current = applied) => result = original
KeepsLaterChange == (phase = "done" /\ current # applied) => result = current
ReportsLaterChange == phase = "done" => reported = (current # applied)
====
