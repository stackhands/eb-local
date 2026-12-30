---- MODULE Climb ----
\* Models joinReal parent steps and currentDir in src/readiness.zig.
EXTENDS Integers, Sequences

CONSTANTS
    ExtraParent,
    RootWhenLong,
    LoseType

VARIABLES
    phase,
    steps,
    walked,
    reply,
    source

vars == <<phase, steps, walked, reply, source>>

Walks == {
    <<>>,
    <<"up">>,
    <<"down">>,
    <<"up", "up">>,
    <<"down", "up">>,
    <<"down", "up", "up">>,
    <<"up", "up", "up">>,
    <<"down", "down", "up", "up">>,
    <<"up", "down", "up", "up">>
    }

Results == UNION {[1 .. k -> {"up", "down"}] : k \in 0 .. 8}

Replies == {"fits", "long", "failed"}
Sources == {"syscall", "rebuilt", "root"}

StepOne(acc, step) ==
    IF step = "down" THEN Append(acc, "down")
    ELSE IF acc = <<>> THEN <<"up">>
    ELSE IF acc[Len(acc)] = "up"
         THEN IF ExtraParent THEN Append(Append(acc, "up"), "up") ELSE Append(acc, "up")
    ELSE SubSeq(acc, 1, Len(acc) - 1)

RECURSIVE WalkFrom(_, _)
WalkFrom(acc, rest) ==
    IF rest = <<>> THEN acc
    ELSE WalkFrom(StepOne(acc, Head(rest)), Tail(rest))

RECURSIVE NetFrom(_, _)
NetFrom(net, rest) ==
    IF rest = <<>> THEN net
    ELSE IF Head(rest) = "up" THEN NetFrom(net + 1, Tail(rest))
    ELSE NetFrom(net - 1, Tail(rest))

Choose(r) ==
    IF r = "fits" THEN "syscall"
    ELSE IF r = "long" THEN (IF RootWhenLong THEN "root" ELSE "rebuilt")
    ELSE "root"

Init ==
    /\ phase = "start"
    /\ steps \in Walks
    /\ walked = <<>>
    /\ reply \in Replies
    /\ source = "root"

Resolve ==
    /\ phase = "start"
    /\ phase' = (IF LoseType THEN "lost" ELSE "done")
    /\ walked' = WalkFrom(<<>>, steps)
    /\ source' = Choose(reply)
    /\ UNCHANGED <<steps, reply>>

Done ==
    /\ phase # "start"
    /\ UNCHANGED vars

Next == Resolve \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ steps \in Walks
    /\ walked \in Results
    /\ reply \in Replies
    /\ source \in Sources

ParentStepsKeepCount ==
    phase = "done" => NetFrom(0, walked) = NetFrom(0, steps)

LongDirectoryIsRebuilt ==
    (phase = "done" /\ reply = "long") => source = "rebuilt"
====
