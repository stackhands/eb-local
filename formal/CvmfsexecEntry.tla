---- MODULE CvmfsexecEntry ----
\* Models decide, entryArgv and launch in src/cvmfsexec.zig and enterCvmfsexec in src/main.zig.
EXTENDS Integers, Sequences

CONSTANTS
    IgnoreKind,
    IgnoreOptIn,
    DropSeparator,
    KeepFlag,
    LoseStatus,
    LoseType

VARIABLES
    phase,
    optedIn,
    kind,
    inside,
    choice,
    argv,
    entries,
    innerChoice,
    child,
    status

vars == <<phase, optedIn, kind, inside, choice, argv, entries, innerChoice, child, status>>

Kinds == {"system", "namespace", "mountrepo", "absent", "other"}

Command == <<"env", "json">>

Init ==
    /\ phase = "start"
    /\ optedIn \in BOOLEAN
    /\ kind \in Kinds
    /\ inside \in BOOLEAN
    /\ choice = "none"
    /\ argv = <<>>
    /\ entries = 0
    /\ innerChoice = "none"
    /\ child \in {0, 2, 37}
    /\ status = 0

Decide(o, k, i) ==
    IF ~o /\ ~IgnoreOptIn THEN "direct"
    ELSE IF i \/ k = "namespace" THEN (IF KeepFlag THEN "enter" ELSE "refuse")
    ELSE IF k \in {"mountrepo", "absent"} /\ ~IgnoreKind THEN "enter"
    ELSE "direct"

Choose ==
    /\ phase = "start"
    /\ choice' = Decide(optedIn, kind, inside)
    /\ phase' = IF Decide(optedIn, kind, inside) = "enter" THEN "launch" ELSE "done"
    /\ UNCHANGED <<optedIn, kind, inside, argv, entries, innerChoice, child, status>>

Launch ==
    /\ phase = "launch"
    /\ phase' = "inner"
    /\ argv' = (IF DropSeparator THEN <<"cvmfsexec", "repo", "eb-local">>
                ELSE <<"cvmfsexec", "repo", "--", "eb-local">>) \o Command
    /\ entries' = entries + 1
    /\ UNCHANGED <<optedIn, kind, inside, choice, innerChoice, child, status>>

Inner ==
    /\ phase = "inner"
    /\ phase' = "exit"
    /\ innerChoice' = Decide(KeepFlag, "absent", TRUE)
    /\ entries' = IF Decide(KeepFlag, "absent", TRUE) = "enter" THEN entries + 1 ELSE entries
    /\ UNCHANGED <<optedIn, kind, inside, choice, argv, child, status>>

Exit ==
    /\ phase = "exit"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ status' = IF LoseStatus THEN 0 ELSE child
    /\ UNCHANGED <<optedIn, kind, inside, choice, argv, entries, innerChoice, child>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Choose \/ Launch \/ Inner \/ Exit \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "launch", "inner", "exit", "done"}
    /\ optedIn \in BOOLEAN
    /\ kind \in Kinds
    /\ inside \in BOOLEAN
    /\ choice \in {"none", "direct", "enter", "refuse"}
    /\ entries \in 0 .. 2
    /\ innerChoice \in {"none", "direct", "enter", "refuse"}
    /\ child \in {0, 2, 37}
    /\ status \in {0, 2, 37}

EntryFollowsMountKind ==
    (phase # "start" /\ optedIn /\ ~inside) =>
        CASE kind = "namespace" -> choice = "refuse"
          [] kind \in {"mountrepo", "absent"} -> choice = "enter"
          [] OTHER -> choice = "direct"

NoOptInRunsInPlace ==
    (phase # "start" /\ ~optedIn) => choice = "direct"

EntryArgvWrapsCommand ==
    (entries > 0) => argv = <<"cvmfsexec", "repo", "--", "eb-local", "env", "json">>

NoReentry ==
    /\ entries <= 1
    /\ (phase # "start" /\ optedIn /\ inside) => choice = "refuse"
    /\ innerChoice # "enter"

ChildStatusPassesThrough ==
    (phase = "done" /\ entries > 0) => status = child
====
