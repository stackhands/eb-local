---- MODULE Aged ----
EXTENDS Integers, Sequences

CONSTANT RecordChildren

VARIABLES
    phase,
    recorded

vars == <<phase, recorded>>

Children == <<"file", "other", "sub">>

Init ==
    /\ phase = "open"
    /\ recorded = <<>>

Drain ==
    /\ phase = "open"
    /\ phase' = "drained"
    /\ UNCHANGED recorded

Record ==
    /\ phase = "drained"
    /\ phase' = "done"
    /\ recorded' = IF RecordChildren THEN Children ELSE <<>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Drain \/ Record \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"open", "drained", "done"}
    /\ recorded \in Seq({"file", "other", "sub"})

AgedRecordsChildren == phase = "done" => recorded = Children
====
