---- MODULE SettleReap ----
\* Models reapBesideLeader in src/main.zig.
\* waitid keeps returning the unreaped leader, so the other member is read from /proc.
EXTENDS Naturals

CONSTANTS Confirm, OwnChild

VARIABLES phase, member, reported

vars == <<phase, member, reported>>

Init ==
    /\ phase = "zombie"
    /\ member \in {"live", "zombie", "absent"}
    /\ reported = "open"

ForeignZombie ==
    /\ phase = "zombie"
    /\ member = "live"
    /\ IF OwnChild
       THEN /\ phase' = "alive"
            /\ UNCHANGED <<member, reported>>
       ELSE /\ phase' = "done"
            /\ reported' = "empty"
            /\ UNCHANGED member

ZombieScan ==
    /\ phase = "zombie"
    /\ IF member = "zombie"
       THEN /\ member' = "reaped"
            /\ reported' = "reaped"
            /\ phase' = "done"
       ELSE /\ UNCHANGED <<member, reported>>
            /\ phase' = "alive"

SeeLive ==
    /\ phase = "alive"
    /\ member = "live"
    /\ reported' = "live"
    /\ phase' = "done"
    /\ UNCHANGED member

ExitDuringAlive ==
    /\ phase = "alive"
    /\ member = "live"
    /\ member' = "zombie"
    /\ phase' = "confirm"
    /\ UNCHANGED reported

NoLive ==
    /\ phase = "alive"
    /\ member # "live"
    /\ phase' = "confirm"
    /\ UNCHANGED <<member, reported>>

ConfirmScan ==
    /\ phase = "confirm"
    /\ IF Confirm /\ member = "zombie"
       THEN /\ member' = "reaped"
            /\ reported' = "reaped"
       ELSE /\ UNCHANGED member
            /\ reported' = IF member \in {"zombie", "absent"} THEN "empty" ELSE reported
    /\ phase' = "done"

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == ZombieScan \/ ForeignZombie \/ SeeLive \/ ExitDuringAlive \/ NoLive \/ ConfirmScan \/ Done

Spec == Init /\ [][Next]_vars

ExitBetweenScansIsReaped ==
    reported = "empty" => member # "zombie"

LiveParentStays ==
    reported = "empty" => member # "live"
====
