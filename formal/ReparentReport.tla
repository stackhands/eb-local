---- MODULE ReparentReport ----
\* Models the signal wait in LATE_WRITER in tests/test_child_pgroup_reap_cli.py.

CONSTANTS Wakeup, WriteReport

VARIABLES phase, delivered, pipe, reported

vars == <<phase, delivered, pipe, reported>>

Init ==
    /\ phase = "start"
    /\ delivered = FALSE
    /\ pipe = FALSE
    /\ reported = FALSE

DeliverEarly ==
    /\ phase = "start"
    /\ ~delivered
    /\ delivered' = TRUE
    /\ pipe' = Wakeup
    /\ UNCHANGED <<phase, reported>>

PythonHandler ==
    /\ phase = "start"
    /\ delivered
    /\ ~pipe
    /\ pipe' = TRUE
    /\ UNCHANGED <<phase, delivered, reported>>

Enter ==
    /\ phase = "start"
    /\ phase' = IF pipe THEN "seen" ELSE "wait"
    /\ UNCHANGED <<delivered, pipe, reported>>

DeliverDuring ==
    /\ phase = "wait"
    /\ ~delivered
    /\ delivered' = TRUE
    /\ pipe' = TRUE
    /\ phase' = "seen"
    /\ UNCHANGED reported

Lost ==
    /\ phase = "wait"
    /\ delivered
    /\ ~pipe
    /\ ~Wakeup
    /\ phase' = "done"
    /\ UNCHANGED <<delivered, pipe, reported>>

Report ==
    /\ phase = "seen"
    /\ phase' = "done"
    /\ reported' = WriteReport
    /\ UNCHANGED <<delivered, pipe>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next ==
    \/ DeliverEarly
    \/ PythonHandler
    \/ Enter
    \/ DeliverDuring
    \/ Lost
    \/ Report
    \/ Done

Spec == Init /\ [][Next]_vars

WorkerReportsReparent ==
    phase = "done" => reported
====
