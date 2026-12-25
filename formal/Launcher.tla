---- MODULE Launcher ----
\* Models buildLaunch, extendLaunch and Saved.restore in src/launcher.zig.
EXTENDS Integers

CONSTANT RestoreKept
CONSTANT CheckInstall
CONSTANT SlashRoot
CONSTANT PlanHidden
CONSTANT LmodStatus
CONSTANT ReportStderr

VARIABLES
    phase,
    saved,
    current,
    install,
    root,
    refused,
    planSeen,
    status,
    stderrShown

vars == <<phase, saved, current, install, root, refused, planSeen, status, stderrShown>>

Init ==
    /\ phase = "start"
    /\ saved = 1
    /\ current = 1
    /\ install = "inside"
    /\ root = "tree"
    /\ refused = FALSE
    /\ planSeen = FALSE
    /\ status = 0
    /\ stderrShown = FALSE

Inside ==
    IF root = "slash" THEN (IF SlashRoot THEN install # "relative" ELSE FALSE)
    ELSE install = "inside"

Load ==
    /\ phase = "start"
    /\ phase' = "loaded"
    /\ current' = 2
    /\ install' \in {"inside", "outside", "relative"}
    /\ root' \in {"slash", "tree"}
    /\ planSeen' = ~PlanHidden
    /\ stderrShown' = ReportStderr
    /\ UNCHANGED <<saved, refused, status>>

Restore ==
    /\ phase = "loaded"
    /\ phase' = "checked"
    /\ current' = IF RestoreKept THEN saved ELSE current
    /\ refused' = IF CheckInstall THEN ~Inside ELSE FALSE
    /\ UNCHANGED <<saved, install, root, planSeen, status, stderrShown>>

Fail ==
    /\ phase = "loaded"
    /\ phase' = "failed"
    /\ status' = IF LmodStatus THEN 99 ELSE 1
    /\ UNCHANGED <<saved, current, install, root, refused, planSeen, stderrShown>>

Exec ==
    /\ phase = "checked"
    /\ phase' = IF refused THEN "stopped" ELSE "exec"
    /\ UNCHANGED <<saved, current, install, root, refused, planSeen, status, stderrShown>>

Done ==
    /\ phase \in {"stopped", "exec", "failed"}
    /\ UNCHANGED vars

Next == Load \/ Restore \/ Fail \/ Exec \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "loaded", "checked", "stopped", "exec", "failed"}
    /\ saved \in {1}
    /\ current \in {1, 2}
    /\ install \in {"inside", "outside", "relative"}
    /\ root \in {"slash", "tree"}
    /\ refused \in BOOLEAN
    /\ planSeen \in BOOLEAN
    /\ status \in {0, 1, 99}
    /\ stderrShown \in BOOLEAN

KeptRestored == phase \in {"checked", "stopped", "exec"} => current = saved

OutsideRefused == phase = "exec" => Inside

SlashRootAccepted == (phase \in {"checked", "stopped", "exec"} /\ root = "slash" /\ install # "relative") => ~refused

PlanUnseen == ~planSeen

FailedLoadStatus == phase = "failed" => status = 99

StderrReported == phase # "start" => stderrShown
====
