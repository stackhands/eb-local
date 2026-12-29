---- MODULE InnerEbStack ----
\* Models path_with_eb_stack and the inner run of test_overlay_real_eb_stack_runs_from_path_with_zero_skips in tests/test_zero_skips.py.
EXTENDS Integers

CONSTANTS
    DropStack,
    SkipInner,
    LoseType

VARIABLES
    phase,
    resolved,
    inner,
    skipped

vars == <<phase, resolved, inner, skipped>>

Init ==
    /\ phase = "resolve"
    /\ resolved \in 1 .. 3
    /\ inner = 0
    /\ skipped = FALSE

BuildPath ==
    /\ phase = "resolve"
    /\ phase' = "path"
    /\ inner' = IF DropStack THEN 0 ELSE resolved
    /\ UNCHANGED <<resolved, skipped>>

RunInner ==
    /\ phase = "path"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ skipped' = (SkipInner \/ inner = 0)
    /\ UNCHANGED <<resolved, inner>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == BuildPath \/ RunInner \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"resolve", "path", "done"}
    /\ resolved \in 1 .. 3
    /\ inner \in 0 .. 3
    /\ skipped \in BOOLEAN

InnerPathHoldsResolvedEbStack ==
    (phase # "resolve") => (inner = resolved)

InnerRunHasNoSkip ==
    (phase = "done") => ~skipped
====
