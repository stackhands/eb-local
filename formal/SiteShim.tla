---- MODULE SiteShim ----
\* Models main, underRepo and failStatus in src/site.zig, setting in src/site_jobs.zig, keptHwcap and releasePrepare in src/site_tools.zig, and delegate in the site shims.
EXTENDS Integers

CONSTANT KeepArgv
CONSTANT ZigTarget
CONSTANT NoFallback
CONSTANT StripQuotes
CONSTANT NeedSlash
CONSTANT FailExits
CONSTANT RefuseSame
CONSTANT MaskBits
CONSTANT ClearScratch
CONSTANT LoseType

VARIABLES
    phase,
    target,
    argv,
    status,
    quoted,
    membership,
    tally,
    release,
    hwcap,
    scratch

vars == <<phase, target, argv, status, quoted, membership, tally, release, hwcap, scratch>>

Init ==
    /\ phase = "shim"
    /\ target = "none"
    /\ argv = "caller"
    /\ status = 0
    /\ quoted = "kept"
    /\ membership = "unknown"
    /\ tally = 0
    /\ release = "pending"
    /\ hwcap = "host"
    /\ scratch = FALSE

Delegate ==
    /\ phase = "shim"
    /\ phase' = "run"
    /\ target' = IF ZigTarget THEN "zig" ELSE "bash"
    /\ argv' = IF KeepArgv THEN "caller" ELSE "dropped"
    /\ scratch' = TRUE
    /\ UNCHANGED <<status, quoted, membership, tally, release, hwcap>>

Missing ==
    /\ phase = "shim"
    /\ phase' = "done"
    /\ target' = IF NoFallback THEN "none" ELSE "bash"
    /\ status' = IF NoFallback THEN 127 ELSE 0
    /\ UNCHANGED <<argv, quoted, membership, tally, release, hwcap, scratch>>

Parse ==
    /\ phase = "run"
    /\ quoted = "kept"
    /\ quoted' = IF StripQuotes THEN "stripped" ELSE "kept"
    /\ membership' = IF NeedSlash THEN "slash" ELSE "prefix"
    /\ UNCHANGED <<phase, target, argv, status, tally, release, hwcap, scratch>>

Check ==
    /\ phase = "run"
    /\ quoted # "kept" \/ membership # "unknown"
    /\ \E k \in {0, 1} :
        /\ tally' = k
        /\ release' = IF RefuseSame THEN "refused" ELSE "accepted"
        /\ hwcap' = IF MaskBits THEN "kept" ELSE "host"
    /\ UNCHANGED <<phase, target, argv, status, quoted, membership, scratch>>

Finish ==
    /\ phase = "run"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ status' = IF tally > 0 THEN (IF FailExits THEN 1 ELSE 0) ELSE 0
    /\ scratch' = IF ClearScratch THEN FALSE ELSE TRUE
    /\ UNCHANGED <<target, argv, quoted, membership, tally, release, hwcap>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Delegate \/ Missing \/ Parse \/ Check \/ Finish \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"shim", "run", "done"}
    /\ target \in {"none", "zig", "bash"}
    /\ argv \in {"caller", "dropped"}
    /\ status \in {0, 1, 127}
    /\ quoted \in {"kept", "stripped"}
    /\ membership \in {"unknown", "slash", "prefix"}
    /\ tally \in {0, 1}
    /\ release \in {"pending", "refused", "accepted"}
    /\ hwcap \in {"host", "kept"}
    /\ scratch \in BOOLEAN

ShimKeepsArgv == argv = "caller"
ShimRunsZig == phase = "run" => target = "zig"
MissingHasNoFallback == phase = "done" /\ target \in {"none", "bash"} => status = 127
SettingStripsQuotes == membership # "unknown" => quoted = "stripped"
UnderRepoNeedsSlash == membership # "prefix"
FailureTallyExitsNonzero == phase = "done" /\ tally > 0 => status = 1
ReleaseRefusesSameVersion == release # "accepted"
MaskKeepsOnlyProfileBits == release # "pending" => hwcap = "kept"
ScratchRemovedOnExit == phase = "done" => scratch = FALSE
====
