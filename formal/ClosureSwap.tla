---- MODULE ClosureSwap ----
\* Models closure import and closure promote --force in src/closure.zig.
\* performImport calls swap.swapDirectories, then dropUnlandedBackup.
\* live, backup and hold name the identity of the software tree at each path.
\* landedStop is the flag that swap.landedStop() reports.
\* A NeedsIntervention from unlinkIntent after the exchange leaves that flag clear.
\* A Failed from syncParent or unlinkIntent after the exchange also leaves that flag clear.

CONSTANTS KeepLandedBackup, RecordExchange, DropUnlanded, StopFlagRule, OnlyIntentClear, ErrorKindRule, OnlyFailedAfter

VARIABLES
    phase,          \* idle, staged, committed, failed, cleaned, done
    live,           \* identity at the destination path, or "missing"
    backup,         \* identity at the backup path, or "gone"
    hold,           \* identity at the fallback hold, or "absent"
    landed,         \* TRUE once a rename or an exchange has happened
    landedStop,     \* TRUE when swap.landedStop() is set
    intervention,   \* TRUE when the swap error is NeedsIntervention
    intentClear,    \* TRUE when unlinkIntent failed after the exchange
    failedAfter     \* TRUE when Failed came after the exchange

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

\* moveDirectory has placed the staged tree at the backup path.
StageBackup ==
    /\ phase = "idle"
    /\ phase' = "staged"
    /\ UNCHANGED <<live, backup, hold, landed, landedStop, intervention, intentClear, failedAfter>>

\* swapDirectories exchanges the two directories and finishes.
ExchangeOk ==
    /\ ~OnlyIntentClear
    /\ ~OnlyFailedAfter
    /\ phase = "staged"
    /\ phase' = "committed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ UNCHANGED <<hold, landedStop, intervention, intentClear, failedAfter>>

\* The exchange happens, then a close or a flush fails.
\* swapDirectories sets landedStop.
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

\* The exchange succeeds, and unlinkIntent then fails.
\* swapDirectories returns NeedsIntervention and leaves landedStop clear.
\* The previous install is at the backup path.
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

\* The exchange succeeds, and syncParent or unlinkIntent then returns Failed.
\* landedStop stays clear.
\* The previous install is at the backup path.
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

\* The first fallback rename moves the previous install to the hold.
\* A later fallback step fails with NeedsIntervention, and landedStop stays clear.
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

\* NeedsIntervention before any rename.
\* The previous install is still the live directory.
FailBeforeRename ==
    /\ ~OnlyIntentClear
    /\ ~OnlyFailedAfter
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ intervention' = TRUE
    /\ UNCHANGED <<live, backup, hold, landed, landedStop, intentClear, failedAfter>>

\* Refused or Failed before a rename lands.
\* The names are unchanged.
SwapRefused ==
    /\ ~OnlyIntentClear
    /\ ~OnlyFailedAfter
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ intervention' = FALSE
    /\ UNCHANGED <<live, backup, hold, landed, landedStop, intentClear, failedAfter>>

\* TRUE when the live path still names the install recorded before the swap.
previousStillLive == live = "old"

\* dropUnlandedBackup in src/closure.zig.
\* For every swap error, the backup is removed only when the live path still names the install recorded before the swap.
\* DropUnlanded = FALSE keeps that backup even though the install is still live.
\* KeepLandedBackup = FALSE removes the backup after the exchange.
\* When StopFlagRule is true, the backup goes whenever landedStop is clear.
\* When ErrorKindRule is true, Failed and Refused remove the backup without comparing the live device and inode.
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

\* The success path removes the retired tree after the install is committed.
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

\* After Failed follows the exchange, the previous install remains.
FailedAfterExchangeKeepsBackup ==
    (phase = "cleaned" /\ failedAfter) => backup = "old"
====
