---- MODULE CwdName ----
EXTENDS Integers, Sequences

CONSTANTS
    StatFirst,
    NoFallback,
    LoseType,
    IndexAcrossDevice

VARIABLES
    phase,
    entries,
    chosen,
    otherDevice

vars == <<phase, entries, chosen, otherDevice>>

Here == 7
Mount == [name |-> 1, index |-> 9, inode |-> 7]
Real == [name |-> 2, index |-> 7, inode |-> 7]
Other == [name |-> 3, index |-> 3, inode |-> 3]

RECURSIVE PickIndexed(_, _)
PickIndexed(es, i) ==
    IF i > Len(es) THEN 0
    ELSE IF es[i].index = Here /\ es[i].inode = Here THEN es[i].name
    ELSE PickIndexed(es, i + 1)

RECURSIVE PickAny(_, _)
PickAny(es, i) ==
    IF i > Len(es) THEN 0
    ELSE IF es[i].inode = Here THEN es[i].name
    ELSE PickAny(es, i + 1)

NameInParent(es, od) ==
    IF od /\ ~IndexAcrossDevice THEN PickAny(es, 1)
    ELSE IF StatFirst THEN PickAny(es, 1)
    ELSE IF PickIndexed(es, 1) # 0 THEN PickIndexed(es, 1)
    ELSE IF NoFallback THEN 0
    ELSE PickAny(es, 1)

Orders == {
    <<Mount, Real>>,
    <<Real, Mount>>,
    <<Mount>>,
    <<Real>>,
    <<Other, Mount, Real>>,
    <<Mount, Other>>
}

Init ==
    /\ phase = "start"
    /\ entries \in Orders
    /\ otherDevice \in BOOLEAN
    /\ chosen = 0

Choose ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ chosen' = NameInParent(entries, otherDevice)
    /\ UNCHANGED <<entries, otherDevice>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Choose \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ entries \in Orders
    /\ otherDevice \in BOOLEAN
    /\ chosen \in 0 .. 3

HasReal == \E i \in 1 .. Len(entries) : entries[i] = Real
HasMount == \E i \in 1 .. Len(entries) : entries[i] = Mount

IndexedEntryWinsOverEarlierMount ==
    phase = "done" /\ ~otherDevice /\ HasReal => chosen = 2

MountIsUsedWhenIndexMisses ==
    phase = "done" /\ ~otherDevice /\ ~HasReal /\ HasMount => chosen = 1

OtherDeviceTakesFirstMatch ==
    phase = "done" /\ otherDevice /\ PickAny(entries, 1) # 0 => chosen = PickAny(entries, 1)
====
