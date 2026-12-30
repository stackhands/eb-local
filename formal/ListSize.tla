---- MODULE ListSize ----
\* Models moduleBytes and listedSizeTotal in src/main.zig.
EXTENDS Naturals

CONSTANTS RecordWrite, DropLast, CountTwice, FollowLink, CrossDevice, BindMount, IncludeAbsent

VARIABLES phase, written, total, bar, demoZen2, demoZen4, foo, zen2, zen4

vars == <<phase, written, total, bar, demoZen2, demoZen4, foo, zen2, zen4>>

ModuleFile == 4
BarLink == 50
DemoPayload == 10
DemoLink == 50
Zen4Payload == 2
FooPayload == 3
Mounted == 100
BindMounted == 100

BarBytes == ModuleFile + (IF FollowLink THEN BarLink ELSE 0)
DemoZen2Bytes == ModuleFile + DemoPayload + (IF FollowLink THEN DemoLink ELSE 0)
DemoZen4Bytes == ModuleFile + Zen4Payload + (IF CountTwice THEN Zen4Payload ELSE 0)
FooBytes == ModuleFile + FooPayload + (IF CrossDevice THEN Mounted ELSE 0) + (IF BindMount THEN BindMounted ELSE 0)

Init ==
    /\ phase = "start"
    /\ written = FALSE
    /\ total = 0
    /\ bar = 0
    /\ demoZen2 = 0
    /\ demoZen4 = 0
    /\ foo = 0
    /\ zen2 = 0
    /\ zen4 = 0

List ==
    /\ phase = "start"
    /\ phase' = "listed"
    /\ bar' = BarBytes
    /\ demoZen2' = DemoZen2Bytes
    /\ demoZen4' = DemoZen4Bytes
    /\ foo' = FooBytes
    /\ zen2' = bar' + demoZen2' + (IF IncludeAbsent THEN 1 ELSE 0)
    /\ zen4' = demoZen4' + foo' + (IF IncludeAbsent THEN 1 ELSE 0)
    /\ total' = IF DropLast
        THEN bar' + demoZen2' + demoZen4'
        ELSE bar' + demoZen2' + demoZen4' + foo'
    /\ written' = RecordWrite

Done ==
    /\ phase = "listed"
    /\ UNCHANGED vars

Next == List \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "listed"}
    /\ written \in BOOLEAN
    /\ total \in Nat
    /\ bar \in Nat
    /\ demoZen2 \in Nat
    /\ demoZen4 \in Nat
    /\ foo \in Nat
    /\ zen2 \in Nat
    /\ zen4 \in Nat

WritesNothing == written = FALSE

TotalIsSum == phase = "listed" => total = 4 + 14 + 6 + 7

HardLinkOnce == phase = "listed" => demoZen4 = 6

LinkSkipped == phase = "listed" => bar = 4 /\ demoZen2 = 14

MountSkipped == phase = "listed" => foo = 7

BindMountSkipped == phase = "listed" => foo = 7

AbsentExcluded == phase = "listed" => zen2 = bar + demoZen2 /\ zen4 = demoZen4 + foo
====
