---- MODULE OptionDigits ----
\* Unicode digits of a negative number, COLUMNS as Python int, and the fuzz test artifact.
EXTENDS Integers, Sequences

CONSTANTS
    AsciiOnly,
    RefuseSeparator,
    FallBackOnOverflow,
    StripFuzz,
    LoseType

VARIABLES
    phase,
    glyphs,
    negative,
    tokens,
    width,
    artifact

vars == <<phase, glyphs, negative, tokens, width, artifact>>

Glyphs == {"ascii", "unicode", "other"}

Token == {"0", "1", "8", "sep", "other"}

Inputs == UNION {[1 .. k -> Glyphs] : k \in 0 .. 3}

TokenInputs == UNION {[1 .. k -> Token] : k \in 0 .. 4}

Cap == 100

IsDigit(g) == g = "ascii" \/ (g = "unicode" /\ ~AsciiOnly)

Negative(gs) == Len(gs) > 0 /\ \A i \in 1 .. Len(gs) : IsDigit(gs[i])

DigitValue(t) == CASE t = "0" -> 0 [] t = "1" -> 1 [] t = "8" -> 8

RECURSIVE Scan(_, _, _, _)
Scan(seen, afterSep, value, ts) ==
    IF ts = <<>> THEN IF seen /\ ~afterSep THEN value ELSE -1
    ELSE IF Head(ts) = "sep" THEN
        IF afterSep \/ RefuseSeparator THEN -1
        ELSE Scan(seen, TRUE, value, Tail(ts))
    ELSE IF Head(ts) = "other" THEN -1
    ELSE Scan(TRUE, FALSE, value * 10 + DigitValue(Head(ts)), Tail(ts))

Saturate(n) == IF n > Cap THEN (IF FallBackOnOverflow THEN 0 ELSE Cap) ELSE n

Columns(ts) ==
    LET v == Scan(FALSE, TRUE, 0, ts)
    IN IF v < 0 THEN -1 ELSE Saturate(v)

FuzzArtifact == [stripped |-> StripFuzz, llvm |-> TRUE]

Init ==
    /\ phase = "start"
    /\ glyphs \in Inputs
    /\ tokens \in TokenInputs
    /\ negative = FALSE
    /\ width = -1
    /\ artifact = [stripped |-> FALSE, llvm |-> FALSE]

Evaluate ==
    /\ phase = "start"
    /\ phase' = (IF LoseType THEN "lost" ELSE "done")
    /\ negative' = Negative(glyphs)
    /\ width' = Columns(tokens)
    /\ artifact' = FuzzArtifact
    /\ UNCHANGED <<glyphs, tokens>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Evaluate \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ glyphs \in Inputs
    /\ tokens \in TokenInputs
    /\ negative \in BOOLEAN
    /\ width \in -1 .. Cap
    /\ artifact \in [stripped : BOOLEAN, llvm : BOOLEAN]

UnicodeNegativeIsValue ==
    phase = "done" =>
        negative = (Len(glyphs) > 0 /\ \A i \in 1 .. Len(glyphs) : glyphs[i] \in {"ascii", "unicode"})

SingleUnderscoreSeparates ==
    phase = "done" =>
        (tokens = <<"8", "sep", "0">> => width = 80)
        /\ (tokens = <<"8", "sep", "sep", "0">> => width = -1)
        /\ (tokens = <<"sep", "8">> => width = -1)
        /\ (tokens = <<"8", "sep">> => width = -1)

OverflowSaturates ==
    phase = "done" =>
        (tokens = <<"8", "8", "8">> => width = Cap)
        /\ (tokens = <<"8", "0">> => width = 80)

FuzzArtifactKeepsCoverage ==
    phase = "done" => ~artifact.stripped /\ artifact.llvm
====
