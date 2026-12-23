---- MODULE SettleGrace ----
\* Models settleGroup in src/main.zig.
EXTENDS Naturals, Integers

CONSTANTS Budget, ClassifyCost, SampleAtArm

\* The range operator needs Naturals.
GraceSteps == 0..(ClassifyCost + Budget)

VARIABLES phase, clock, deadline, killed

vars == <<phase, clock, deadline, killed>>

Init ==
    /\ phase = "classify"
    /\ clock = 0
    /\ deadline = IF SampleAtArm THEN 0 ELSE Budget
    /\ killed = FALSE

Classify ==
    /\ phase = "classify"
    /\ clock' = clock + ClassifyCost
    /\ phase' = "arm"
    /\ UNCHANGED <<deadline, killed>>

Arm ==
    /\ phase = "arm"
    /\ deadline' = IF SampleAtArm THEN clock + Budget ELSE deadline
    /\ phase' = "wait"
    /\ UNCHANGED <<clock, killed>>

Wait ==
    /\ phase = "wait"
    /\ clock < deadline
    /\ clock' = clock + 1
    /\ clock' \in GraceSteps
    /\ UNCHANGED <<phase, deadline, killed>>

GraceDone ==
    /\ phase = "wait"
    /\ clock >= deadline
    /\ phase' = "kill"
    /\ UNCHANGED <<clock, deadline, killed>>

Kill ==
    /\ phase = "kill"
    /\ killed' = TRUE
    /\ phase' = "done"
    /\ UNCHANGED <<clock, deadline>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Classify \/ Arm \/ Wait \/ GraceDone \/ Kill \/ Done

Spec == Init /\ [][Next]_vars

GraceSurvivesClassify ==
    killed => clock >= ClassifyCost + Budget
====
