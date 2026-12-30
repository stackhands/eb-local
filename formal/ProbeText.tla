---- MODULE ProbeText ----
EXTENDS Integers, Sequences

CONSTANTS
    KeepFormat,
    RawStderr,
    ByteWidth,
    LoseType

VARIABLES
    phase,
    text,
    quoted,
    err,
    out,
    width

vars == <<phase, text, quoted, err, out, width>>

Units == {"plain", "wide", "format", "invalid"}
Written == Units \cup {"escapedFormat", "surrogate"}
Inputs == UNION {[1 .. k -> Units] : k \in 0 .. 3}

QuoteUnit(u) ==
    CASE u = "invalid" -> "surrogate"
      [] u = "format" -> IF KeepFormat THEN "format" ELSE "escapedFormat"
      [] OTHER -> u

StderrUnit(u) == IF u = "invalid" /\ ~RawStderr THEN "surrogate" ELSE u

ByteLength(u) == IF u \in {"wide", "format"} THEN 2 ELSE 1

RECURSIVE Bytes(_, _)
Bytes(t, i) == IF i > Len(t) THEN 0 ELSE ByteLength(t[i]) + Bytes(t, i + 1)

UsageWidth(t) == IF ByteWidth THEN Bytes(t, 1) ELSE Len(t)

Init ==
    /\ phase = "start"
    /\ text \in Inputs
    /\ quoted = <<>>
    /\ err = <<>>
    /\ out = <<>>
    /\ width = 0

Evaluate ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ quoted' = [i \in 1 .. Len(text) |-> QuoteUnit(text[i])]
    /\ err' = [i \in 1 .. Len(text) |-> StderrUnit(text[i])]
    /\ out' = text
    /\ width' = UsageWidth(text)
    /\ UNCHANGED text

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Evaluate \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ text \in Inputs
    /\ quoted \in UNION {[1 .. k -> Written] : k \in 0 .. 3}
    /\ err \in UNION {[1 .. k -> Written] : k \in 0 .. 3}
    /\ out \in Inputs
    /\ width \in 0 .. 6

QuotedFormatIsEscaped ==
    phase = "done" => \A i \in 1 .. Len(text) : text[i] = "format" => quoted[i] = "escapedFormat"

StderrReplacesInvalidByte ==
    phase = "done" =>
        /\ \A i \in 1 .. Len(text) : text[i] = "invalid" => err[i] = "surrogate"
        /\ out = text

UsageWidthCountsCodePoints ==
    phase = "done" => width = Len(text)
====
