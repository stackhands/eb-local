---- MODULE LmodInits ----
\* Models locateLmod, eessiInit, buildLaunch and runsLmodFrom in src/launcher.zig, lmodInits, doctor and explainBuild in src/main.zig, and build_head in src/legacy_explain.zig.
EXTENDS Integers, Sequences

CONSTANT DoctorRules
CONSTANT RefuseRepo
CONSTANT RefuseVersion
CONSTANT RefuseDot
CONSTANT DefaultUnset
CONSTANT FailureOrder
CONSTANT DoctorFirst
CONSTANT ReplayRecorded
CONSTANT DoctorRuns

VARIABLES
    phase,
    repo,
    ver,
    named,
    hostDef,
    eessiDef,
    profileDef,
    hostRuns,
    eessiRuns,
    profileRuns,
    doctorEessi,
    located,
    listed,
    doctorPick,
    replayed

vars == <<phase, repo, ver, named, hostDef, eessiDef, profileDef, hostRuns, eessiRuns, profileRuns, doctorEessi, located, listed, doctorPick, replayed>>

Repos == {"unset", "plain", "dotdot"}
Vers == {"unset", "plain", "dotdot", "slash", "leadingDot"}

EessiInit(r, v) ==
    IF r = "dotdot" THEN (IF RefuseRepo THEN "absent" ELSE "eessi-plain-plain")
    ELSE
        LET rr == IF r = "unset" THEN (IF DefaultUnset THEN "plain" ELSE "absent") ELSE r
            vv == IF v = "unset" THEN (IF DefaultUnset THEN "plain" ELSE "absent")
                  ELSE IF v \in {"dotdot", "slash"} THEN (IF RefuseVersion THEN "absent" ELSE "plain")
                  ELSE IF v = "leadingDot" THEN (IF RefuseDot THEN "absent" ELSE "plain")
                  ELSE v
        IN IF rr = "absent" \/ vv = "absent" THEN "absent" ELSE "eessi-" \o rr \o "-" \o vv

DoctorEessi(r, v) ==
    IF DoctorRules THEN EessiInit(r, v) ELSE "eessi-plain-plain"

Order(n, e) ==
    IF n THEN <<"host", e, "profile">> ELSE <<e, "host", "profile">>

SlotDefines(slot, h, e, p) ==
    IF slot = "absent" THEN FALSE
    ELSE IF slot = "host" THEN h
    ELSE IF slot = "profile" THEN p
    ELSE e

FirstDefining(seq, h, e, p) ==
    IF SlotDefines(seq[1], h, e, p) THEN seq[1]
    ELSE IF SlotDefines(seq[2], h, e, p) THEN seq[2]
    ELSE IF SlotDefines(seq[3], h, e, p) THEN seq[3]
    ELSE "absent"

LastDefining(seq, h, e, p) ==
    IF SlotDefines(seq[3], h, e, p) THEN seq[3]
    ELSE IF SlotDefines(seq[2], h, e, p) THEN seq[2]
    ELSE IF SlotDefines(seq[1], h, e, p) THEN seq[1]
    ELSE "absent"

Init ==
    /\ phase = "start"
    /\ repo = "unset"
    /\ ver = "unset"
    /\ named = FALSE
    /\ hostDef = FALSE
    /\ eessiDef = FALSE
    /\ profileDef = FALSE
    /\ hostRuns = FALSE
    /\ eessiRuns = FALSE
    /\ profileRuns = FALSE
    /\ doctorEessi = "absent"
    /\ located = <<>>
    /\ listed = <<>>
    /\ doctorPick = "absent"
    /\ replayed = <<>>

Choose ==
    /\ phase = "start"
    /\ phase' = "chosen"
    /\ repo' \in Repos
    /\ ver' \in Vers
    /\ named' \in BOOLEAN
    /\ hostDef' \in BOOLEAN
    /\ eessiDef' \in BOOLEAN
    /\ profileDef' \in BOOLEAN
    /\ hostRuns' \in BOOLEAN
    /\ eessiRuns' \in BOOLEAN
    /\ profileRuns' \in BOOLEAN
    /\ doctorEessi' = DoctorEessi(repo', ver')
    /\ located' = Order(named', EessiInit(repo', ver'))
    /\ listed' = IF FailureOrder THEN Order(named', EessiInit(repo', ver'))
                 ELSE Order(named', "eessi-plain-plain")
    /\ doctorPick' = LET seq == Order(named', EessiInit(repo', ver'))
                         h == hostDef' /\ (hostRuns' \/ ~DoctorRuns)
                         e == eessiDef' /\ (eessiRuns' \/ ~DoctorRuns)
                         p == profileDef' /\ (profileRuns' \/ ~DoctorRuns)
                     IN IF DoctorFirst THEN FirstDefining(seq, h, e, p)
                        ELSE LastDefining(seq, h, e, p)
    /\ replayed' = IF ReplayRecorded THEN Order(named', EessiInit(repo', ver'))
                   ELSE Order(named', IF EessiInit(repo', ver') = "absent" THEN "eessi-plain-plain" ELSE "absent")

Done ==
    /\ phase = "chosen"
    /\ UNCHANGED vars

Next == Choose \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "chosen"}
    /\ repo \in Repos
    /\ ver \in Vers
    /\ named \in BOOLEAN
    /\ hostDef \in BOOLEAN
    /\ eessiDef \in BOOLEAN
    /\ profileDef \in BOOLEAN
    /\ hostRuns \in BOOLEAN
    /\ eessiRuns \in BOOLEAN
    /\ profileRuns \in BOOLEAN

DoctorMatchesLocate ==
    phase = "chosen" => doctorEessi = EessiInit(repo, ver)

RejectedAbsent ==
    phase = "chosen" => ((repo = "dotdot" \/ ver \in {"dotdot", "slash", "leadingDot"}) => EessiInit(repo, ver) = "absent")

UnsetDefault ==
    phase = "chosen" => ((repo = "unset" /\ ver = "unset") => EessiInit(repo, ver) = "eessi-plain-plain")

FailureListsLocated ==
    phase = "chosen" => listed = located

DoctorPickRuns ==
    phase = "chosen" => (doctorPick # "absent" => SlotDefines(doctorPick, hostRuns, eessiRuns, profileRuns))

DoctorNamesFirst ==
    phase = "chosen" =>
        doctorPick = FirstDefining(Order(named, EessiInit(repo, ver)),
                                   hostDef /\ hostRuns, eessiDef /\ eessiRuns, profileDef /\ profileRuns)

ReplayListsRecorded ==
    phase = "chosen" => replayed = located
====
