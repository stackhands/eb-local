---- MODULE MirrorLoad ----
\* src/mirror.zig
\* lmodLoad

EXTENDS Integers

CONSTANT DirectExec
CONSTANT ApplyChanges
CONSTANT HonourFailure
CONSTANT ReportSuccess
CONSTANT LoseType

VARIABLES
    phase,
    shell,
    env,
    status,
    reported

vars == <<phase, shell, env, status, reported>>

Init ==
    /\ phase = "exec"
    /\ shell = FALSE
    /\ env = "old"
    /\ status = 0
    /\ reported = "none"

Exec ==
    /\ phase = "exec"
    /\ shell' = IF DirectExec THEN FALSE ELSE TRUE
    /\ phase' = "apply"
    /\ UNCHANGED <<env, status, reported>>

Apply ==
    /\ phase = "apply"
    /\ \/ /\ status' = 0
          /\ env' = IF ApplyChanges THEN "gcc" ELSE "old"
       \/ /\ status' = 1
          /\ env' = IF ApplyChanges THEN "gcc" ELSE "old"
       \/ /\ status' = 2
          /\ env' = IF ApplyChanges THEN "err" ELSE "old"
    /\ phase' = IF LoseType THEN "lost" ELSE "report"
    /\ UNCHANGED <<shell, reported>>

Report ==
    /\ phase = "report"
    /\ reported' =
        IF status = 0
        THEN IF ReportSuccess THEN "ok" ELSE "fail"
        ELSE IF HonourFailure THEN "fail" ELSE "ok"
    /\ phase' = "done"
    /\ UNCHANGED <<shell, env, status>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Exec \/ Apply \/ Report \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"exec", "apply", "report", "done"}
    /\ shell \in BOOLEAN
    /\ env \in {"old", "gcc", "err"}
    /\ status \in 0..2
    /\ reported \in {"none", "ok", "fail"}

NoShell == shell = FALSE

ChangesApplied == phase = "done" /\ status = 0 => env = "gcc"

FailureReported == phase = "done" /\ status # 0 => reported = "fail"

SuccessReported == phase = "done" /\ status = 0 => reported = "ok"

====
