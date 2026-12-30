---- MODULE Aged ----
\* Models Collect.aged in src/main.zig.
EXTENDS Integers, Sequences

CONSTANT ReturnAtOnce
CONSTANT BorrowListed

VARIABLES
    phase,
    buf,
    recorded,
    listed

vars == <<phase, buf, recorded, listed>>

Names == {"file.txt", "other.txt", "sub/file.txt", "file", "other", "sub", "none"}

Entry == [name : Names, dir : BOOLEAN, owned : BOOLEAN]

Prior == <<
    [name |-> "file.txt", dir |-> FALSE, owned |-> TRUE],
    [name |-> "other.txt", dir |-> FALSE, owned |-> TRUE],
    [name |-> "sub/file.txt", dir |-> FALSE, owned |-> TRUE]
>>

Children == <<
    [name |-> "file", dir |-> FALSE, owned |-> TRUE],
    [name |-> "other", dir |-> FALSE, owned |-> TRUE],
    [name |-> "sub", dir |-> TRUE, owned |-> TRUE]
>>

Read(e) == IF e.owned THEN e.name ELSE buf

Init ==
    /\ phase = "open"
    /\ buf = "none"
    /\ recorded = Prior
    /\ listed = <<>>

Drain ==
    /\ phase = "open"
    /\ ReturnAtOnce = FALSE
    /\ phase' = "drained"
    /\ listed' = IF BorrowListed THEN [i \in DOMAIN Children |-> [Children[i] EXCEPT !.owned = FALSE]] ELSE Children
    /\ UNCHANGED <<buf, recorded>>

Scan ==
    /\ phase = "drained"
    /\ phase' = "scanned"
    /\ buf' = "sub"
    /\ UNCHANGED <<recorded, listed>>

Record ==
    /\ phase = "scanned"
    /\ phase' = "done"
    /\ recorded' = recorded \o listed
    /\ UNCHANGED <<buf, listed>>

Return ==
    /\ phase = "open"
    /\ ReturnAtOnce = TRUE
    /\ phase' = "done"
    /\ UNCHANGED <<buf, recorded, listed>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Drain \/ Scan \/ Record \/ Return \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"open", "drained", "scanned", "done"}
    /\ buf \in Names
    /\ recorded \in Seq(Entry)
    /\ listed \in Seq(Entry)

AgedRecordsChildren == phase = "done" => recorded = Prior \o Children

ListedStays ==
    /\ listed = <<>> \/ listed = Children
    /\ \A i \in DOMAIN listed : Read(listed[i]) = Children[i].name
====
