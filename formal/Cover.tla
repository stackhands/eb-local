---- MODULE Cover ----
\* Models covers in src/readiness.zig.
EXTENDS Integers, Sequences

CONSTANTS
    AcceptRawTwo,
    LoseType

VARIABLES
    phase,
    path,
    root,
    covered

vars == <<phase, path, root, covered>>

Slash == 47
Dot == 46

Paths == {
    <<47>>,
    <<47, 47>>,
    <<47, 97>>,
    <<47, 47, 97>>,
    <<47, 97, 47, 98>>,
    <<47, 47, 97, 47, 98>>,
    <<47, 97, 98>>,
    <<97>>,
    <<97, 47, 98>>
    }

RECURSIVE SplitFrom(_, _, _)
SplitFrom(s, i, cur) ==
    IF i > Len(s) THEN <<cur>>
    ELSE IF s[i] = Slash THEN <<cur>> \o SplitFrom(s, i + 1, <<>>)
    ELSE SplitFrom(s, i + 1, Append(cur, s[i]))

Comps(s) == SelectSeq(SplitFrom(s, 1, <<>>), LAMBDA c : c # <<>> /\ c # <<Dot>>)

IsAbs(s) == Len(s) > 0 /\ s[1] = Slash

RECURSIVE JoinComps(_)
JoinComps(cs) ==
    IF cs = <<>> THEN <<>>
    ELSE IF Len(cs) = 1 THEN cs[1]
    ELSE cs[1] \o <<Slash>> \o JoinComps(Tail(cs))

Canonical(s) ==
    IF IsAbs(s) THEN <<Slash>> \o JoinComps(Comps(s))
    ELSE JoinComps(Comps(s))

PrefixSeq(r, p) ==
    Len(r) <= Len(p) /\ SubSeq(p, 1, Len(r)) = r

RECURSIVE Shared(_, _, _)
Shared(a, b, i) ==
    IF i > Len(a) \/ i > Len(b) THEN i - 1
    ELSE IF a[i] = b[i] THEN Shared(a, b, i + 1)
    ELSE i - 1

CommonPath(p, r) ==
    LET cp == Comps(p)
        n == Shared(cp, Comps(r), 1)
        body == JoinComps(SubSeq(cp, 1, n))
    IN IF IsAbs(p) THEN <<Slash>> \o body ELSE body

CommonCovers(p, r) ==
    /\ IsAbs(p) = IsAbs(r)
    /\ r = Canonical(r)
    /\ PrefixSeq(Comps(r), Comps(p))

RawCovers(p, r) ==
    IF p = r THEN TRUE
    ELSE IF r = <<Slash>> THEN IsAbs(p)
    ELSE Len(p) > Len(r) /\ SubSeq(p, 1, Len(r)) = r /\ p[Len(r) + 1] = Slash

Covers(p, r) == IF AcceptRawTwo THEN RawCovers(p, r) ELSE CommonCovers(p, r)

Oracle(p, r) == IsAbs(p) = IsAbs(r) /\ CommonPath(p, r) = r

Init ==
    /\ phase = "start"
    /\ path \in Paths
    /\ root \in Paths
    /\ covered = FALSE

Resolve ==
    /\ phase = "start"
    /\ phase' = (IF LoseType THEN "lost" ELSE "done")
    /\ covered' = Covers(path, root)
    /\ UNCHANGED <<path, root>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Resolve \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ path \in Paths
    /\ root \in Paths
    /\ covered \in BOOLEAN

TwoSlashRootStaysOpen ==
    phase = "done" => covered = Oracle(path, root)
====
