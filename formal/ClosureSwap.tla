---- MODULE ClosureSwap ----
\* Models closure import and closure promote --force in src/closure.zig.
\* performImport calls swap.swapDirectories, then dropUnlandedBackup.
\* live, backup and hold name the identity of the software tree at each path.
\* landedStop is the flag that swap.landedStop() reports.
\* A NeedsIntervention from unlinkIntent after the exchange leaves that flag clear.

CONSTANTS KeepLandedBackup, RecordExchange, DropUnlanded, StopFlagRule, OnlyIntentClear

VARIABLES
    phase,          \* idle, staged, committed, failed, cleaned, done
    live,           \* identity at the destination path, or "missing"
    backup,         \* identity at the backup path, or "gone"
    hold,           \* identity at the fallback hold, or "absent"
    landed,         \* TRUE once a rename or an exchange has happened
    landedStop,     \* TRUE when swap.landedStop() is set
    intervention,   \* TRUE when the swap error is NeedsIntervention
    intentClear     \* TRUE when unlinkIntent failed after the exchange

vars == <<phase, live, backup, hold, landed, landedStop, intervention, intentClear>>

Init ==
    /\ phase = "idle"
    /\ live = "old"
    /\ backup = "new"
    /\ hold = "absent"
    /\ landed = FALSE
    /\ landedStop = FALSE
    /\ intervention = FALSE
    /\ intentClear = FALSE

\* moveDirectory has placed the staged tree at the backup path.
StageBackup ==
    /\ phase = "idle"
    /\ phase' = "staged"
    /\ UNCHANGED <<live, backup, hold, landed, landedStop, intervention, intentClear>>

\* swapDirectories exchanges the two directories and finishes.
ExchangeOk ==
    /\ ~OnlyIntentClear
    /\ phase = "staged"
    /\ phase' = "committed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ UNCHANGED <<hold, landedStop, intervention, intentClear>>

\* The exchange happens, then a close or a flush fails.
\* swapDirectories sets landedStop.
ExchangeThenFail ==
    /\ ~OnlyIntentClear
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ landedStop' = TRUE
    /\ intervention' = TRUE
    /\ UNCHANGED <<hold, intentClear>>

\* The exchange succeeds, and unlinkIntent then fails.
\* swapDirectories returns NeedsIntervention and leaves landedStop clear.
\* The previous install is at the backup path.
IntentClearFailsAfterExchange ==
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ landedStop' = FALSE
    /\ intervention' = TRUE
    /\ intentClear' = TRUE
    /\ UNCHANGED hold

\* The first fallback rename moves the previous install to the hold.
\* A later fallback step fails with NeedsIntervention, and landedStop stays clear.
PartialFallback ==
    /\ ~OnlyIntentClear
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ hold' = live
    /\ live' = "missing"
    /\ landed' = TRUE
    /\ landedStop' = FALSE
    /\ intervention' = TRUE
    /\ UNCHANGED <<backup, intentClear>>

\* NeedsIntervention before any rename.
\* The previous install is still the live directory.
FailBeforeRename ==
    /\ ~OnlyIntentClear
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ intervention' = TRUE
    /\ UNCHANGED <<live, backup, hold, landed, landedStop, intentClear>>

\* Refused or Failed before a rename lands.
\* The names are unchanged.
SwapRefused ==
    /\ ~OnlyIntentClear
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ intervention' = FALSE
    /\ UNCHANGED <<live, backup, hold, landed, landedStop, intentClear>>

\* TRUE when the live path still names the install recorded before the swap.
previousStillLive == live = "old"

\* dropUnlandedBackup in src/closure.zig.
\* The backup stays only when the error retains it and the live path
\* is no longer the previous install.
\* DropUnlanded = FALSE keeps that backup even though the install is still live.
\* KeepLandedBackup = FALSE removes the backup after the exchange.
\* When StopFlagRule is true, the backup goes whenever landedStop is clear.
CleanupBackup ==
    /\ phase = "failed"
    /\ phase' = "cleaned"
    /\ backup' = IF StopFlagRule
                 THEN IF landedStop THEN backup ELSE "gone"
                 ELSE IF \/ (intervention \/ landedStop) /\ ~previousStillLive /\ KeepLandedBackup
                         \/ intervention /\ ~landed /\ ~DropUnlanded
                      THEN backup
                      ELSE "gone"
    /\ UNCHANGED <<live, hold, landed, landedStop, intervention, intentClear>>

\* The success path removes the retired tree after the install is committed.
DropCommittedBackup ==
    /\ phase = "committed"
    /\ phase' = "done"
    /\ backup' = "gone"
    /\ UNCHANGED <<live, hold, landed, landedStop, intervention, intentClear>>

Done ==
    /\ phase \in {"cleaned", "done"}
    /\ UNCHANGED vars

Next ==
    \/ StageBackup
    \/ ExchangeOk
    \/ ExchangeThenFail
    \/ IntentClearFailsAfterExchange
    \/ PartialFallback
    \/ FailBeforeRename
    \/ SwapRefused
    \/ CleanupBackup
    \/ DropCommittedBackup
    \/ Done

Spec == Init /\ [][Next]_vars

\* After a failed import, the previous install is still on disk.
PreviousInstallRemains ==
    phase \in {"failed", "cleaned"} => (live = "old" \/ backup = "old" \/ hold = "old")

\* A finished exchange leaves the new tree at the live path.
LiveIsNewAfterExchange ==
    (landed /\ hold = "absent") => live = "new"

\* A cleanup before any rename removes the staged backup.
UnlandedBackupRemoved ==
    phase = "cleaned" /\ landed = FALSE => backup = "gone"

\* After unlinkIntent fails following the exchange, the backup stays.
IntentClearKeepsBackup ==
    (phase = "cleaned" /\ intentClear) => backup = "old"
====
