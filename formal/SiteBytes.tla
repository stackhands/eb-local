---- MODULE SiteBytes ----
EXTENDS Integers, Sequences

CONSTANT KeepNewline
CONSTANT GrepDecides
CONSTANT ReplaceLookup
CONSTANT KeepEarly
CONSTANT LoseType

VARIABLES
    step,
    fixture,
    doctor,
    grep,
    mount,
    pigz,
    early,
    lookup

vars == <<step, fixture, doctor, grep, mount, pigz, early, lookup>>

Init ==
    /\ step = "start"
    /\ fixture = <<97, 98>>
    /\ doctor = 0
    /\ grep = 0
    /\ mount = 0
    /\ pigz = "old"
    /\ early = FALSE
    /\ lookup = "none"

WriteFixture ==
    /\ step = "start"
    /\ step' = "mount"
    /\ fixture' = IF KeepNewline THEN Append(fixture, 10) ELSE fixture
    /\ UNCHANGED <<doctor, grep, mount, pigz, early, lookup>>

Mountrepo ==
    /\ step = "mount"
    /\ step' = "pigz"
    /\ \E d \in {0, 1} :
        \E g \in {0, 1} :
            /\ doctor' = d
            /\ grep' = g
            /\ mount' = IF GrepDecides THEN g ELSE (IF g # 0 THEN g ELSE d)
    /\ UNCHANGED <<fixture, pigz, early, lookup>>

Pigz ==
    /\ step = "pigz"
    /\ step' = IF LoseType THEN "lost" ELSE "done"
    /\ \E e \in BOOLEAN :
        \E l \in {"found", "missing"} :
            /\ early' = e
            /\ lookup' = IF e THEN "none" ELSE l
            /\ pigz' = IF e THEN (IF KeepEarly THEN "old" ELSE "empty")
                       ELSE IF l = "found" THEN "found"
                       ELSE IF ReplaceLookup THEN "empty"
                       ELSE "old"
    /\ UNCHANGED <<fixture, doctor, grep, mount>>

Done ==
    /\ step = "done"
    /\ UNCHANGED vars

Next == WriteFixture \/ Mountrepo \/ Pigz \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ step \in {"start", "mount", "pigz", "done"}
    /\ fixture \in {<<97, 98>>, <<97, 98, 10>>}
    /\ doctor \in {0, 1}
    /\ grep \in {0, 1}
    /\ mount \in {0, 1}
    /\ pigz \in {"old", "found", "empty"}
    /\ early \in BOOLEAN
    /\ lookup \in {"none", "found", "missing"}

FixtureKeepsNewline == step # "start" => fixture[Len(fixture)] = 10
MountrepoFollowsGrep == mount = grep
FailedLookupReplacesPigzPath == lookup = "missing" => pigz = "empty"
EarlyPigzFailureKeepsPath == early => pigz = "old"
====
