---- MODULE ShimPath ----
\* Models the case $0 lookup in the eleven POSIX shims.
EXTENDS Integers, Sequences

CONSTANTS
    CwdFirst,
    KeepSlash,
    UsePath,
    LoseType

VARIABLES
    phase,
    arg0,
    cwd,
    path,
    resolved

vars == <<phase, arg0, cwd, path, resolved>>

Alphabet == {"a", "b", "/", ".", "-"}

Seqs(n) == UNION {[1 .. k -> Alphabet] : k \in 0 .. n}

Arg0s == Seqs(2)

Names == {<<"a">>, <<"b">>, <<"a", "b">>, <<"-", "a">>}

CwdSets == SUBSET Names

PathDir == [dir : {<<"p">>, <<"q">>}, names : SUBSET {<<"a">>, <<"b">>, <<"-", "a">>}]

Paths == {<<d1, d2>> : d1 \in [dir : {<<"p">>}, names : SUBSET {<<"a">>, <<"b">>, <<"-", "a">>}],
                       d2 \in [dir : {<<"q">>}, names : SUBSET {<<"a">>, <<"b">>, <<"-", "a">>}]}

OutAlphabet == Alphabet \cup {"p", "q"}

Resolved == UNION {[1 .. k -> OutAlphabet] : k \in 0 .. 4}

DotSlash == <<".", "/">>

HasSlash(s) == \E i \in 1 .. Len(s) : s[i] = "/"

Join(dir, name) == IF dir = <<>> THEN DotSlash \o name ELSE dir \o <<"/">> \o name

RECURSIVE PathFrom(_, _, _)
PathFrom(name, dirs, i) ==
    IF i > Len(dirs) THEN <<>>
    ELSE IF name \in dirs[i].names THEN Join(dirs[i].dir, name)
    ELSE PathFrom(name, dirs, i + 1)

PathLookup(name, dirs) == PathFrom(name, dirs, 1)

Lookup(s, entries, dirs) ==
    IF HasSlash(s)
    THEN IF KeepSlash THEN s ELSE DotSlash \o s
    ELSE IF CwdFirst /\ s \in entries THEN DotSlash \o s
    ELSE IF UsePath THEN PathLookup(s, dirs)
    ELSE DotSlash \o s

Init ==
    /\ phase = "start"
    /\ arg0 \in Arg0s
    /\ cwd \in CwdSets
    /\ path \in Paths
    /\ resolved = <<>>

Resolve ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ resolved' = Lookup(arg0, cwd, path)
    /\ UNCHANGED <<arg0, cwd, path>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Resolve \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ arg0 \in Arg0s
    /\ cwd \in CwdSets
    /\ path \in Paths
    /\ resolved \in Resolved

BareNameInCwdResolvesHere ==
    phase = "done" /\ ~HasSlash(arg0) /\ arg0 \in cwd =>
        resolved = DotSlash \o arg0

SlashedArg0IsKept ==
    phase = "done" /\ HasSlash(arg0) =>
        resolved = arg0

BareNameAbsentUsesPath ==
    phase = "done" /\ ~HasSlash(arg0) /\ arg0 \notin cwd =>
        resolved = PathLookup(arg0, path)
====
