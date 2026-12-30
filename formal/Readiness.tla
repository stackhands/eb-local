---- MODULE Readiness ----
EXTENDS Integers, Sequences

CONSTANTS
    SkipHighEscape,
    ReversedUnder,
    StrictDeeper,
    PlainFuseOnly,
    UpstreamFirst,
    IgnoreEmptyPrefix,
    LoseType

VARIABLES
    phase,
    escape,
    decoded,
    path,
    root,
    covered,
    firstMount,
    secondMount,
    chosen,
    fs,
    src,
    cvmfs,
    localAt,
    upstreamAt,
    orderStatus,
    repoEmpty,
    prefixEmpty,
    emptyCode

vars == <<phase, escape, decoded, path, root, covered, firstMount, secondMount, chosen, fs, src, cvmfs, localAt, upstreamAt, orderStatus, repoEmpty, prefixEmpty, emptyCode>>

Escapes == {0, 32, 255, 256, 511}

Paths == {<<>>, <<1>>, <<1, 2>>, <<2>>}

Mounts == {[depth |-> d, cvmfs |-> c] : d \in 0..1, c \in BOOLEAN}

FsKinds == {"cvmfs", "fuse.cvmfs", "fuse", "ext4"}

Sources == {"cvmfs2", "cvmfs2#", "cvmfs#", "other"}

At == 0..2

Decode(e) ==
    IF SkipHighEscape /\ e > 255 THEN 0 ELSE e

IsPrefix(a, b) ==
    /\ Len(a) <= Len(b)
    /\ \A i \in 1..Len(a) : a[i] = b[i]

Covers(p, r) ==
    IF ReversedUnder THEN IsPrefix(p, r) ELSE IsPrefix(r, p)

Pick(a, b) ==
    IF StrictDeeper THEN (IF a.depth < b.depth THEN b ELSE a)
    ELSE (IF a.depth <= b.depth THEN b ELSE a)

Cvmfs(f, s) ==
    IF f = "cvmfs" \/ f = "fuse.cvmfs" THEN TRUE
    ELSE IF f = "fuse" THEN (IF PlainFuseOnly THEN FALSE ELSE s # "other")
    ELSE FALSE

Order(l, u) ==
    IF l = 0 THEN 1
    ELSE IF u = 0 THEN 0
    ELSE IF UpstreamFirst THEN (IF u < l THEN 0 ELSE 1)
    ELSE (IF l < u THEN 0 ELSE 1)

Empty(r, p) ==
    IF r \/ (p /\ ~IgnoreEmptyPrefix) THEN 2 ELSE 0

Init ==
    /\ phase = "start"
    /\ escape \in Escapes
    /\ decoded = -2
    /\ path \in Paths
    /\ root \in Paths
    /\ covered = FALSE
    /\ firstMount \in Mounts
    /\ secondMount \in Mounts
    /\ chosen = firstMount
    /\ fs \in FsKinds
    /\ src \in Sources
    /\ cvmfs = FALSE
    /\ localAt \in At
    /\ upstreamAt \in At
    /\ orderStatus = 9
    /\ repoEmpty \in BOOLEAN
    /\ prefixEmpty \in BOOLEAN
    /\ emptyCode = 9

Probe ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ decoded' = Decode(escape)
    /\ covered' = Covers(path, root)
    /\ chosen' = Pick(firstMount, secondMount)
    /\ cvmfs' = Cvmfs(fs, src)
    /\ orderStatus' = Order(localAt, upstreamAt)
    /\ emptyCode' = Empty(repoEmpty, prefixEmpty)
    /\ UNCHANGED <<escape, path, root, firstMount, secondMount, fs, src, localAt, upstreamAt, repoEmpty, prefixEmpty>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Probe \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ escape \in Escapes
    /\ decoded \in Escapes \cup {-2}
    /\ path \in Paths
    /\ root \in Paths
    /\ covered \in BOOLEAN
    /\ firstMount \in Mounts
    /\ secondMount \in Mounts
    /\ chosen \in Mounts
    /\ fs \in FsKinds
    /\ src \in Sources
    /\ cvmfs \in BOOLEAN
    /\ localAt \in At
    /\ upstreamAt \in At
    /\ orderStatus \in {0, 1, 9}
    /\ repoEmpty \in BOOLEAN
    /\ prefixEmpty \in BOOLEAN
    /\ emptyCode \in {0, 2, 9}

OctalEscapeDecodes ==
    phase = "done" => decoded = escape

UnderStopsAtBoundary ==
    phase = "done" => covered = IsPrefix(root, path)

LaterEqualMountWins ==
    phase = "done" =>
        chosen = IF firstMount.depth <= secondMount.depth THEN secondMount ELSE firstMount

FuseCvmfsRecognized ==
    phase = "done" =>
        cvmfs = (fs \in {"cvmfs", "fuse.cvmfs"} \/ (fs = "fuse" /\ src # "other"))

LocalFirstPasses ==
    phase = "done" =>
        orderStatus =
            IF localAt = 0 THEN 1
            ELSE IF upstreamAt = 0 THEN 0
            ELSE IF localAt < upstreamAt THEN 0
            ELSE 1

EmptyOptionRefused ==
    phase = "done" => (emptyCode = 2 <=> (repoEmpty \/ prefixEmpty))
====
