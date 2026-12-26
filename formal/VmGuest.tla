---- MODULE VmGuest ----
\* Models verify, cpuView and run in src/vmguest.zig, enterGuestRoot, inNamespaceRoot and childEnter in tests/cli/vm_guest.zig, and skipOrFail in tests/cli/harness.zig.
EXTENDS Integers

CONSTANT StartShell
CONSTANT RefusalStops
CONSTANT KeepArgv
CONSTANT ExternalArch
CONSTANT VerifiedRuns
CONSTANT KeepEnv
CONSTANT RootCvmfs
CONSTANT KeepGcc
CONSTANT HostMount
CONSTANT SkipRefusal
CONSTANT RequireFails
CONSTANT JobView
CONSTANT LoseType
CONSTANT SetPwd

VARIABLES
    phase,
    shell,
    commandRan,
    userArgv,
    archdetectExternal,
    verified,
    checkEnv,
    commandEnv,
    checkGcc,
    commandGcc,
    cvmfsSeen,
    hostCvmfs,
    nsRefusal,
    requireTools,
    testOutcome,
    cpuView,
    commandPwd

vars == <<phase, shell, commandRan, userArgv, archdetectExternal, verified, checkEnv, commandEnv, checkGcc, commandGcc, cvmfsSeen, hostCvmfs, nsRefusal, requireTools, testOutcome, cpuView, commandPwd>>

Init ==
    /\ phase = "start"
    /\ shell = FALSE
    /\ commandRan = FALSE
    /\ userArgv = TRUE
    /\ archdetectExternal = TRUE
    /\ verified = FALSE
    /\ checkEnv = "forwarded"
    /\ commandEnv = "forwarded"
    /\ checkGcc = "forwarded"
    /\ commandGcc = "forwarded"
    /\ cvmfsSeen = FALSE
    /\ hostCvmfs = FALSE
    /\ nsRefusal = "none"
    /\ requireTools = FALSE
    /\ testOutcome = "pending"
    /\ cpuView = "none"
    /\ commandPwd = "unset"

SkipOrFail(q) ==
    IF q THEN IF RequireFails THEN "failed" ELSE "skipped"
         ELSE IF SkipRefusal THEN "skipped" ELSE "failed"

RefuseUserNamespace ==
    /\ phase = "start"
    /\ phase' = "skipped"
    /\ nsRefusal' = "user"
    /\ \E q \in BOOLEAN :
        /\ requireTools' = q
        /\ testOutcome' = SkipOrFail(q)
    /\ UNCHANGED <<shell, commandRan, userArgv, archdetectExternal, verified, checkEnv, commandEnv, checkGcc, commandGcc, cvmfsSeen, hostCvmfs, cpuView, commandPwd>>

RefusePrivateMount ==
    /\ phase = "start"
    /\ phase' = "skipped"
    /\ nsRefusal' = "mount"
    /\ \E q \in BOOLEAN :
        /\ requireTools' = q
        /\ testOutcome' = SkipOrFail(q)
    /\ UNCHANGED <<shell, commandRan, userArgv, archdetectExternal, verified, checkEnv, commandEnv, checkGcc, commandGcc, cvmfsSeen, hostCvmfs, cpuView, commandPwd>>

EnterRoot ==
    /\ phase = "start"
    /\ phase' = "rooted"
    /\ testOutcome' = "passed"
    /\ cvmfsSeen' = RootCvmfs
    /\ hostCvmfs' = HostMount
    /\ UNCHANGED <<shell, commandRan, userArgv, archdetectExternal, verified, checkEnv, commandEnv, checkGcc, commandGcc, nsRefusal, requireTools, cpuView, commandPwd>>

CheckOk ==
    /\ phase = "rooted"
    /\ cvmfsSeen
    /\ phase' = "checked"
    /\ verified' = TRUE
    /\ shell' = StartShell
    /\ archdetectExternal' = ExternalArch
    /\ checkEnv' = "checked"
    /\ checkGcc' = "replaced"
    /\ cpuView' = IF JobView THEN "job" ELSE "host"
    /\ UNCHANGED <<commandRan, userArgv, commandEnv, commandGcc, cvmfsSeen, hostCvmfs, nsRefusal, requireTools, testOutcome, commandPwd>>

CheckRefused ==
    /\ phase = "start" \/ phase = "rooted"
    /\ phase' = "refused"
    /\ shell' = StartShell
    /\ UNCHANGED <<commandRan, userArgv, archdetectExternal, verified, checkEnv, commandEnv, checkGcc, commandGcc, cvmfsSeen, hostCvmfs, nsRefusal, requireTools, testOutcome, cpuView, commandPwd>>

Launch ==
    /\ phase = "checked" \/ phase = "refused"
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ commandRan' = IF phase = "refused"
                      THEN IF RefusalStops THEN FALSE ELSE TRUE
                      ELSE VerifiedRuns
    /\ userArgv' = KeepArgv
    /\ commandEnv' = IF KeepEnv THEN commandEnv ELSE checkEnv
    /\ commandGcc' = IF KeepGcc THEN commandGcc ELSE checkGcc
    /\ commandPwd' = IF SetPwd THEN "cwd" ELSE commandPwd
    /\ UNCHANGED <<shell, archdetectExternal, verified, checkEnv, checkGcc, cvmfsSeen, hostCvmfs, nsRefusal, requireTools, testOutcome, cpuView>>

Done ==
    /\ phase = "done" \/ phase = "skipped"
    /\ UNCHANGED vars

Next == RefuseUserNamespace \/ RefusePrivateMount \/ EnterRoot \/ CheckOk \/ CheckRefused \/ Launch \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "rooted", "checked", "refused", "done", "skipped"}
    /\ shell \in BOOLEAN
    /\ commandRan \in BOOLEAN
    /\ userArgv \in BOOLEAN
    /\ archdetectExternal \in BOOLEAN
    /\ verified \in BOOLEAN
    /\ checkEnv \in {"forwarded", "checked"}
    /\ commandEnv \in {"forwarded", "checked"}
    /\ checkGcc \in {"forwarded", "replaced"}
    /\ commandGcc \in {"forwarded", "replaced"}
    /\ cvmfsSeen \in BOOLEAN
    /\ hostCvmfs \in BOOLEAN
    /\ nsRefusal \in {"none", "user", "mount"}
    /\ requireTools \in BOOLEAN
    /\ testOutcome \in {"pending", "passed", "skipped", "failed"}
    /\ cpuView \in {"none", "job", "host"}
    /\ commandPwd \in {"unset", "cwd"}

NoShell == shell = FALSE
RefusalSkipsCommand == phase = "done" /\ ~verified => ~commandRan
UserCommandKeepsArgv == userArgv = TRUE
ArchdetectStaysExternal == archdetectExternal = TRUE
VerifiedCommandRuns == phase = "done" /\ verified => commandRan = TRUE
CommandKeepsForwardedEnv == commandEnv = "forwarded"
GuestRootShowsCvmfs == phase = "rooted" => cvmfsSeen = TRUE
CommandKeepsForwardedGcc == commandGcc = "forwarded"
GuestRootLeavesHost == hostCvmfs = FALSE
RefusedNamespaceSkips == nsRefusal # "none" /\ ~requireTools => testOutcome = "skipped"
RequiredToolsFailRefusal == nsRefusal # "none" /\ requireTools => testOutcome = "failed"
VerifiedReadsJobView == verified => cpuView = "job"
CommandGetsWorkingDirectory == commandRan => commandPwd = "cwd"
====
