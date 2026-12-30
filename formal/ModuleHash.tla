---- MODULE ModuleHash ----
\* Models the module-file read of hashModuleTreeNormalized in src/closure_plan.zig.
EXTENDS Naturals, Sequences

CONSTANTS ChunkLen, Limit, KeepOverlap, ExactLimit

VARIABLES file, pos, carry, out, total, phase

vars == <<file, pos, carry, out, total, phase>>

Prefix == <<"a", "a">>
Marker == <<"P">>
MaxLen == Limit + 1

Min(a, b) == IF a < b THEN a ELSE b

RECURSIVE Seqs(_)
Seqs(n) ==
  IF n = 0 THEN { <<>> }
  ELSE Seqs(n - 1) \union { Append(s, b) : s \in Seqs(n - 1), b \in {"a", "x"} }

RECURSIVE FindFrom(_, _, _)
FindFrom(seq, pat, i) ==
  IF i + Len(pat) - 1 > Len(seq) THEN 0
  ELSE IF SubSeq(seq, i, i + Len(pat) - 1) = pat THEN i
  ELSE FindFrom(seq, pat, i + 1)

RECURSIVE Replace(_)
Replace(seq) ==
  LET i == FindFrom(seq, Prefix, 1)
  IN IF i = 0 THEN seq
     ELSE SubSeq(seq, 1, i - 1) \o Marker \o Replace(SubSeq(seq, i + Len(Prefix), Len(seq)))

RECURSIVE Consume(_, _, _)
Consume(window, i, flushed) ==
  LET found == FindFrom(window, Prefix, i)
  IN IF found = 0
     THEN LET rem == Len(window) - i + 1
              keepN == IF KeepOverlap THEN Min(rem, Len(Prefix) - 1) ELSE 0
              flushEnd == Len(window) - keepN
              more == IF flushEnd >= i THEN SubSeq(window, i, flushEnd) ELSE <<>>
              kept == IF keepN = 0 THEN <<>>
                      ELSE SubSeq(window, Len(window) - keepN + 1, Len(window))
          IN [flushed |-> flushed \o more, kept |-> kept]
     ELSE Consume(window,
                  found + Len(Prefix),
                  flushed \o SubSeq(window, i, found - 1) \o Marker)

Init ==
  /\ file \in Seqs(MaxLen)
  /\ pos = 1
  /\ carry = <<>>
  /\ out = <<>>
  /\ total = 0
  /\ phase = "read"

Read ==
  /\ phase = "read"
  /\ pos <= Len(file)
  /\ Len(carry) < ChunkLen
  /\ LET room == ChunkLen - Len(carry)
         n == Min(room, Len(file) - pos + 1)
         fresh == SubSeq(file, pos, pos + n - 1)
         window == carry \o fresh
         nxt == total + n
         over == IF ExactLimit THEN nxt > Limit ELSE nxt > Limit + 1
     IN IF over
        THEN /\ phase' = "refuse"
             /\ UNCHANGED <<file, pos, carry, out, total>>
        ELSE /\ total' = nxt
             /\ pos' = pos + n
             /\ LET step == Consume(window, 1, <<>>)
                IN /\ out' = out \o step.flushed
                   /\ carry' = step.kept
             /\ UNCHANGED <<file, phase>>

Finish ==
  /\ phase = "read"
  /\ pos > Len(file)
  /\ out' = out \o carry
  /\ carry' = <<>>
  /\ phase' = "done"
  /\ UNCHANGED <<file, pos, total>>

Stop ==
  /\ phase \in {"done", "refuse"}
  /\ UNCHANGED vars

Next == Read \/ Finish \/ Stop

Spec == Init /\ [][Next]_vars

TypeOK ==
  /\ phase \in {"read", "done", "refuse"}
  /\ pos \in 1..(MaxLen + 1)
  /\ total \in 0..MaxLen
  /\ Len(carry) <= Len(Prefix) - 1

NormalizedMatches ==
  phase = "done" => out = Replace(file)

LimitHolds ==
  /\ (phase = "refuse" => Len(file) > Limit)
  /\ (phase = "done" => Len(file) <= Limit)
====
