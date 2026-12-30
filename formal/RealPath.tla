---- MODULE RealPath ----
\* The remainder after a symlink loop in realPath is normalized and not followed.
EXTENDS Integers, Sequences

CONSTANTS
    FollowAfterLoop,
    LoseType

VARIABLES
    phase,
    rest,
    result

vars == <<phase, rest, result>>

Names == {"loop", "up", "link"}

Remainders == {
    <<>>,
    <<"up">>,
    <<"link">>,
    <<"up", "link">>,
    <<"up", "up">>,
    <<"loop">>,
    <<"link", "up">>
    }

Results == UNION {[1 .. k -> Names \cup {"dir"}] : k \in 0 .. 4}

RECURSIVE NormAppend(_, _)
NormAppend(acc, steps) ==
    IF steps = <<>> THEN acc
    ELSE IF Head(steps) = "up"
         THEN IF acc = <<>> THEN NormAppend(<<>>, Tail(steps))
              ELSE NormAppend(SubSeq(acc, 1, Len(acc) - 1), Tail(steps))
         ELSE NormAppend(acc \o <<Head(steps)>>, Tail(steps))

Norm(steps) == NormAppend(<<>>, steps)

RECURSIVE Follow(_)
Follow(steps) ==
    IF steps = <<>> THEN <<>>
    ELSE IF Len(steps) = 1 /\ Head(steps) = "link" THEN <<"dir">>
    ELSE <<Head(steps)>> \o Follow(Tail(steps))

Lexical(r) == Norm(<<"loop">> \o r)

Resolved(r) == IF FollowAfterLoop THEN Follow(Lexical(r)) ELSE Lexical(r)

Init ==
    /\ phase = "start"
    /\ rest \in Remainders
    /\ result = <<>>

Resolve ==
    /\ phase = "start"
    /\ phase' = (IF LoseType THEN "lost" ELSE "done")
    /\ result' = Resolved(rest)
    /\ UNCHANGED rest

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Resolve \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ rest \in Remainders
    /\ result \in Results

LoopRemainderStaysLexical ==
    phase = "done" => result = Lexical(rest)
====
