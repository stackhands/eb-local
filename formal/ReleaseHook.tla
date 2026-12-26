---- MODULE ReleaseHook ----
VARIABLES
    phase,
    before,
    pathBinary,
    zigPresent,
    buildOk,
    target

CONSTANTS
    Rebuild,
    StopFailed,
    LoseType

vars == <<phase, before, pathBinary, zigPresent, buildOk, target>>

Init ==
    /\ phase = "start"
    /\ before \in {"absent", "stale", "current"}
    /\ pathBinary \in BOOLEAN
    /\ zigPresent \in BOOLEAN
    /\ buildOk \in BOOLEAN
    /\ target = "none"

Build ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ target' = IF Rebuild
                 THEN IF zigPresent /\ buildOk
                      THEN "tree"
                      ELSE IF StopFailed THEN "stopped" ELSE "tree"
                 ELSE IF before = "current" THEN "tree"
                      ELSE IF before = "stale" \/ pathBinary THEN "other"
                      ELSE "stopped"
    /\ UNCHANGED <<before, pathBinary, zigPresent, buildOk>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Build \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ before \in {"absent", "stale", "current"}
    /\ pathBinary \in BOOLEAN
    /\ zigPresent \in BOOLEAN
    /\ buildOk \in BOOLEAN
    /\ target \in {"none", "tree", "other", "stopped"}

ReleaseHookRunsThisTree == phase = "done" /\ zigPresent /\ buildOk => target = "tree"
ReleaseHookStopsWithoutBuild == phase = "done" /\ ~(zigPresent /\ buildOk) => target = "stopped"
====
