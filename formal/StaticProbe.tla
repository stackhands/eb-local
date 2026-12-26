---- MODULE StaticProbe ----
\* Models staticProbe in src/envapply.zig.
EXTENDS Integers

CONSTANT Resolves
CONSTANT LoseType

VARIABLES phase, entry, status
vars == <<phase, entry, status>>

Init ==
    /\ phase = "start"
    /\ entry \in {"absolute", "relative"}
    /\ status = 2

Probe ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ status' = IF entry = "absolute" \/ Resolves THEN 0 ELSE 2
    /\ UNCHANGED entry

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Spec == Init /\ [][Probe \/ Done]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ entry \in {"absolute", "relative"}
    /\ status \in {0, 2}

RelativeCompilerRuns ==
    phase = "done" => status = 0
====
