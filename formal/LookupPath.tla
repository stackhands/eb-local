---- MODULE LookupPath ----
EXTENDS Integers, Sequences

CONSTANTS
    AppendHost,
    AppendGuard,
    DropBin,
    LoseType

VARIABLES
    phase,
    bin,
    tools,
    found,
    foundGuard

vars == <<phase, bin, tools, found, foundGuard>>

Bins == {[id |-> 0, names |-> n] : n \in SUBSET {"pigz", "guard"}}

Tools == {[id |-> 1, names |-> n] : n \in SUBSET {"bash", "env", "chmod"}}

Host == [id |-> 2, names |-> {"pigz"}]

GuardHost == [id |-> 2, names |-> {"guard"}]

Isolated(b, t) ==
    IF DropBin THEN <<t>>
    ELSE IF AppendHost THEN <<b, t, Host>>
    ELSE IF AppendGuard THEN <<b, t, GuardHost>>
    ELSE <<b, t>>

RECURSIVE LookupFrom(_, _, _)
LookupFrom(c, dirs, i) ==
    IF i > Len(dirs) THEN -1
    ELSE IF c \in dirs[i].names THEN dirs[i].id
    ELSE LookupFrom(c, dirs, i + 1)

Lookup(c, dirs) == LookupFrom(c, dirs, 1)

Init ==
    /\ phase = "start"
    /\ bin \in Bins
    /\ tools \in Tools
    /\ found = -1
    /\ foundGuard = -1

Resolve ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ found' = Lookup("pigz", Isolated(bin, tools))
    /\ foundGuard' = Lookup("guard", Isolated(bin, tools))
    /\ UNCHANGED <<bin, tools>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Resolve \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ bin \in Bins
    /\ tools \in Tools
    /\ found \in -1 .. 2
    /\ foundGuard \in -1 .. 2

FailedLookupStaysFailed ==
    phase = "done" /\ "pigz" \notin bin.names /\ "pigz" \notin tools.names =>
        found = -1

BinPigzIsFound ==
    phase = "done" /\ "pigz" \in bin.names =>
        found = bin.id

FailedGuardLookupStaysFailed ==
    phase = "done" /\ "guard" \notin bin.names /\ "guard" \notin tools.names =>
        foundGuard = -1

BinGuardIsFound ==
    phase = "done" /\ "guard" \in bin.names =>
        foundGuard = bin.id
====
