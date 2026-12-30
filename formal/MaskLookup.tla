---- MODULE MaskLookup ----
\* Models the binary lookup of tools/mask/check_arm_mask.sh.
EXTENDS Integers

CONSTANTS
    ArgBeforeEnv,
    DropArgs,
    LoseType

VARIABLES
    phase,
    zigOut,
    siteBin,
    localBin,
    argument,
    onPath,
    args,
    chosen,
    forwarded

vars == <<phase, zigOut, siteBin, localBin, argument, onPath, args, chosen, forwarded>>

Sources == {"zigOut", "siteBin", "localBin", "argument", "path", "none"}

ArgLists == {<<>>, <<1>>, <<1, 2>>}

Choose ==
    IF zigOut THEN "zigOut"
    ELSE IF ArgBeforeEnv /\ argument THEN "argument"
    ELSE IF siteBin THEN "siteBin"
    ELSE IF localBin THEN "localBin"
    ELSE IF argument THEN "argument"
    ELSE IF onPath THEN "path"
    ELSE "none"

Init ==
    /\ phase = "start"
    /\ zigOut \in BOOLEAN
    /\ siteBin \in BOOLEAN
    /\ localBin \in BOOLEAN
    /\ argument \in BOOLEAN
    /\ onPath \in BOOLEAN
    /\ args \in ArgLists
    /\ chosen = "none"
    /\ forwarded = <<>>

Resolve ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ chosen' = Choose
    /\ forwarded' = IF DropArgs THEN <<>> ELSE args
    /\ UNCHANGED <<zigOut, siteBin, localBin, argument, onPath, args>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Resolve \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ zigOut \in BOOLEAN
    /\ siteBin \in BOOLEAN
    /\ localBin \in BOOLEAN
    /\ argument \in BOOLEAN
    /\ onPath \in BOOLEAN
    /\ args \in ArgLists
    /\ chosen \in Sources
    /\ forwarded \in ArgLists

MaskArgumentFollowsSiteBinaries ==
    phase = "done" =>
        chosen =
            IF zigOut THEN "zigOut"
            ELSE IF siteBin THEN "siteBin"
            ELSE IF localBin THEN "localBin"
            ELSE IF argument THEN "argument"
            ELSE IF onPath THEN "path"
            ELSE "none"

MaskForwardsArguments ==
    phase = "done" => forwarded = args
====
