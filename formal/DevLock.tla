---- MODULE DevLock ----
\* Models staticCache, staticProbe, staticExport and lockedBody in src/envapply.zig.

CONSTANT StartShell
CONSTANT HonourCache
CONSTANT HonourCpu
CONSTANT HonourVersion
CONSTANT RestoreProbe
CONSTANT LoadLock
CONSTANT LoseType

VARIABLES
    cacheOk,
    cpuMatches,
    versionMatches,
    probeOk,
    phase,
    shell,
    assigned,
    lockLoaded,
    staticExported,
    restored

inputs == <<cacheOk, cpuMatches, versionMatches, probeOk>>
vars == <<cacheOk, cpuMatches, versionMatches, probeOk, phase, shell, assigned, lockLoaded, staticExported, restored>>

Init ==
    /\ cacheOk \in BOOLEAN
    /\ cpuMatches \in BOOLEAN
    /\ versionMatches \in BOOLEAN
    /\ probeOk \in BOOLEAN
    /\ phase = "start"
    /\ shell = FALSE
    /\ assigned = FALSE
    /\ lockLoaded = FALSE
    /\ staticExported = FALSE
    /\ restored = FALSE

Cache ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE (IF cacheOk \/ ~HonourCache THEN "cached" ELSE "done")
    /\ shell' = StartShell
    /\ UNCHANGED <<assigned, lockLoaded, staticExported, restored>>
    /\ UNCHANGED inputs

Prelude ==
    /\ phase = "cached"
    /\ phase' = "prelude"
    /\ assigned' = TRUE
    /\ UNCHANGED <<shell, lockLoaded, staticExported, restored>>
    /\ UNCHANGED inputs

Guard ==
    /\ phase = "prelude"
    /\ phase' = IF (cpuMatches \/ ~HonourCpu) /\ (versionMatches \/ ~HonourVersion) THEN "matched" ELSE "done"
    /\ UNCHANGED <<shell, assigned, lockLoaded, staticExported, restored>>
    /\ UNCHANGED inputs

Probe ==
    /\ phase = "matched"
    /\ phase' = "done"
    /\ lockLoaded' = (probeOk /\ LoadLock)
    /\ staticExported' = IF probeOk THEN TRUE ELSE ~RestoreProbe
    /\ restored' = IF probeOk THEN FALSE ELSE RestoreProbe
    /\ UNCHANGED <<shell, assigned>>
    /\ UNCHANGED inputs

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Cache \/ Prelude \/ Guard \/ Probe \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ cacheOk \in BOOLEAN
    /\ cpuMatches \in BOOLEAN
    /\ versionMatches \in BOOLEAN
    /\ probeOk \in BOOLEAN
    /\ phase \in {"start", "cached", "prelude", "matched", "done"}
    /\ shell \in BOOLEAN
    /\ assigned \in BOOLEAN
    /\ lockLoaded \in BOOLEAN
    /\ staticExported \in BOOLEAN
    /\ restored \in BOOLEAN

NoShell == shell = FALSE
CacheRefusalSkipsAssign == (phase = "done" /\ ~cacheOk) => assigned = FALSE
CpuMismatchSkipsLock == ~cpuMatches => lockLoaded = FALSE
VersionMismatchSkipsLock == ~versionMatches => lockLoaded = FALSE
ProbeFailureRestores == (phase = "done" /\ cacheOk /\ cpuMatches /\ versionMatches /\ ~probeOk) => (restored = TRUE /\ staticExported = FALSE)
MatchLoadsLock == (phase = "done" /\ cacheOk /\ cpuMatches /\ versionMatches /\ probeOk) => lockLoaded = TRUE
====
