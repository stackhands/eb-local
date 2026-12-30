---- MODULE ClosureSwap ----
\* Models performImport and dropUnlandedBackup in src/closure.zig.

CONSTANTS KeepLandedBackup, RecordExchange, DropUnlanded, StopFlagRule, OnlyIntentClear, ErrorKindRule, OnlyFailedAfter

VARIABLES
    phase,
    live,
    backup,
    hold,
    landed,
    landedStop,
    intervention,
    intentClear,
    failedAfter

vars == <<phase, live, backup, hold, landed, landedStop, intervention, intentClear, failedAfter>>

Init ==
    /\ phase = "idle"
    /\ live = "old"
    /\ backup = "new"
    /\ hold = "absent"
    /\ landed = FALSE
    /\ landedStop = FALSE
    /\ intervention = FALSE
    /\ intentClear = FALSE
    /\ failedAfter = FALSE

StageBackup ==
    /\ phase = "idle"
    /\ phase' = "staged"
    /\ UNCHANGED <<live, backup, hold, landed, landedStop, intervention, intentClear, failedAfter>>

ExchangeOk ==
    /\ ~OnlyIntentClear
    /\ ~OnlyFailedAfter
    /\ phase = "staged"
    /\ phase' = "committed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ UNCHANGED <<hold, landedStop, intervention, intentClear, failedAfter>>

ExchangeThenFail ==
    /\ ~OnlyIntentClear
    /\ ~OnlyFailedAfter
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ landedStop' = TRUE
    /\ intervention' = TRUE
    /\ UNCHANGED <<hold, intentClear, failedAfter>>

IntentClearFailsAfterExchange ==
    /\ ~OnlyFailedAfter
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ landedStop' = FALSE
    /\ intervention' = TRUE
    /\ intentClear' = TRUE
    /\ UNCHANGED <<hold, failedAfter>>

FailedAfterExchange ==
    /\ ~OnlyIntentClear
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ landedStop' = FALSE
    /\ intervention' = FALSE
    /\ failedAfter' = TRUE
    /\ UNCHANGED <<hold, intentClear>>

PartialFallback ==
    /\ ~OnlyIntentClear
    /\ ~OnlyFailedAfter
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ hold' = live
    /\ live' = "missing"
    /\ landed' = TRUE
    /\ landedStop' = FALSE
    /\ intervention' = TRUE
    /\ UNCHANGED <<backup, intentClear, failedAfter>>

FailBeforeRename ==
    /\ ~OnlyIntentClear
    /\ ~OnlyFailedAfter
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ intervention' = TRUE
    /\ UNCHANGED <<live, backup, hold, landed, landedStop, intentClear, failedAfter>>

SwapRefused ==
    /\ ~OnlyIntentClear
    /\ ~OnlyFailedAfter
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ intervention' = FALSE
    /\ UNCHANGED <<live, backup, hold, landed, landedStop, intentClear, failedAfter>>

previousStillLive == live = "old"

CleanupBackup ==
    /\ phase = "failed"
    /\ phase' = "cleaned"
    /\ backup' = IF StopFlagRule
                 THEN IF landedStop THEN backup ELSE "gone"
                 ELSE IF ErrorKindRule /\ ~(intervention \/ landedStop)
                 THEN "gone"
                 ELSE IF ~previousStillLive /\ KeepLandedBackup
                 THEN backup
                 ELSE IF intervention /\ ~landed /\ ~DropUnlanded
                 THEN backup
                 ELSE "gone"
    /\ UNCHANGED <<live, hold, landed, landedStop, intervention, intentClear, failedAfter>>

DropCommittedBackup ==
    /\ phase = "committed"
    /\ phase' = "done"
    /\ backup' = "gone"
    /\ UNCHANGED <<live, hold, landed, landedStop, intervention, intentClear, failedAfter>>

Done ==
    /\ phase \in {"cleaned", "done"}
    /\ UNCHANGED vars

Next ==
    \/ StageBackup
    \/ ExchangeOk
    \/ ExchangeThenFail
    \/ IntentClearFailsAfterExchange
    \/ FailedAfterExchange
    \/ PartialFallback
    \/ FailBeforeRename
    \/ SwapRefused
    \/ CleanupBackup
    \/ DropCommittedBackup
    \/ Done

Spec == Init /\ [][Next]_vars

\* A continuously enabled step eventually runs. Safety also holds during stalls.
Completion == <>(phase \in {"cleaned", "done"})
FairCompletion == WF_vars(Next) => Completion

PreviousInstallRemains ==
    phase \in {"failed", "cleaned"} => (live = "old" \/ backup = "old" \/ hold = "old")

LiveIsNewAfterExchange ==
    (landed /\ hold = "absent") => live = "new"

UnlandedBackupRemoved ==
    phase = "cleaned" /\ landed = FALSE => backup = "gone"

IntentClearKeepsBackup ==
    (phase = "cleaned" /\ intentClear) => backup = "old"

FailedAfterExchangeKeepsBackup ==
    (phase = "cleaned" /\ failedAfter) => backup = "old"
====
