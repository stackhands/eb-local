---- MODULE FixtureDouble ----
\* Models fixtureInstallPath and fixtureOp in src/launcher.zig.
EXTENDS Integers

CONSTANT ApplyFixture
CONSTANT StartShell
CONSTANT ToExec

VARIABLES
    phase,
    shell

vars == <<phase, shell>>

Init ==
    /\ phase = "start"
    /\ shell = FALSE

Load ==
    /\ phase = "start"
    /\ phase' = IF ApplyFixture THEN "loaded" ELSE "stopped"
    /\ shell' = StartShell

Exec ==
    /\ phase = "loaded"
    /\ phase' = IF ToExec THEN "exec" ELSE "stopped"
    /\ UNCHANGED shell

Done ==
    /\ phase \in {"stopped", "exec"}
    /\ UNCHANGED vars

Next == Load \/ Exec \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "loaded", "stopped", "exec"}
    /\ shell \in BOOLEAN

NoShell == shell = FALSE

ReachExec == (ApplyFixture /\ phase \in {"stopped", "exec"}) => (phase = "exec")
====
