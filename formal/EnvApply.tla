---- MODULE EnvApply ----
\* Models prelude, apply and restore in src/envapply.zig.
EXTENDS Integers

CONSTANT PureClears
CONSTANT GuardStops
CONSTANT StartShell
CONSTANT KeepLocal
CONSTANT RestoreProbe
CONSTANT LoseType

VARIABLES
    phase,
    loader,
    extend,
    shell,
    localExported,
    restored

vars == <<phase, loader, extend, shell, localExported, restored>>

Init ==
    /\ phase = "start"
    /\ loader = TRUE
    /\ extend = FALSE
    /\ shell = FALSE
    /\ localExported = FALSE
    /\ restored = FALSE

Pure ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "stack"
    /\ loader' = IF PureClears THEN FALSE ELSE loader
    /\ shell' = StartShell
    /\ UNCHANGED extend
    /\ UNCHANGED <<localExported, restored>>

Guard ==
    /\ phase = "stack"
    /\ phase' = "guarded"
    /\ extend' = IF GuardStops THEN FALSE ELSE TRUE
    /\ UNCHANGED <<loader, shell, localExported, restored>>

Assign ==
    /\ phase = "guarded"
    /\ phase' = "assigned"
    /\ localExported' = IF KeepLocal THEN FALSE ELSE TRUE
    /\ UNCHANGED <<loader, extend, shell, restored>>

Probe ==
    /\ phase = "assigned"
    /\ phase' = "done"
    /\ restored' = IF RestoreProbe THEN TRUE ELSE FALSE
    /\ UNCHANGED <<loader, extend, shell, localExported>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Pure \/ Guard \/ Assign \/ Probe \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "stack", "guarded", "assigned", "done"}
    /\ loader \in BOOLEAN
    /\ extend \in BOOLEAN
    /\ shell \in BOOLEAN
    /\ localExported \in BOOLEAN
    /\ restored \in BOOLEAN

NoShell == shell = FALSE
PureClearsLoader == phase # "start" => loader = FALSE
GuardFailureSkipsExtend == extend = FALSE
AssignmentStaysUnexported == localExported = FALSE
ProbeFailureRestores == phase = "done" => restored = TRUE
====
