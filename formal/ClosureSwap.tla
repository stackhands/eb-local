---- MODULE ClosureSwap ----
\* Models closure import and closure promote --force in src/closure.zig.
\* performImport calls swap.swapDirectories, then dropUnlandedBackup.
\* live and backup hold the identity of a software directory.

CONSTANTS KeepLandedBackup, RecordExchange, DropUnlanded

VARIABLES
    phase,          \* idle, staged, committed, failed, cleaned, done
    live,           \* identity at the destination path
    backup,         \* identity at the backup path, or "gone"
    landed,         \* TRUE once a rename or an exchange has happened
    intervention    \* TRUE when the swap error is NeedsIntervention

vars == <<phase, live, backup, landed, intervention>>

Init ==
    /\ phase = "idle"
    /\ live = "old"
    /\ backup = "new"
    /\ landed = FALSE
    /\ intervention = FALSE

\* moveDirectory has placed the staged tree at the backup path.
StageBackup ==
    /\ phase = "idle"
    /\ phase' = "staged"
    /\ UNCHANGED <<live, backup, landed, intervention>>

\* swapDirectories exchanges the two directories and finishes.
ExchangeOk ==
    /\ phase = "staged"
    /\ phase' = "committed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ UNCHANGED intervention

\* The exchange happens, then a close, a flush, or the intent unlink fails.
ExchangeThenFail ==
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ live' = IF RecordExchange THEN backup ELSE live
    /\ backup' = IF RecordExchange THEN live ELSE backup
    /\ landed' = TRUE
    /\ intervention' = TRUE

\* NeedsIntervention before any rename.
\* The previous install is still the live directory.
FailBeforeRename ==
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ intervention' = TRUE
    /\ UNCHANGED <<live, backup, landed>>

\* Refused or Failed before a rename lands.
\* The names are unchanged.
SwapRefused ==
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ intervention' = FALSE
    /\ UNCHANGED <<live, backup, landed>>

\* TRUE when the live path still names the install recorded before the swap.
previousStillLive == live = "old"

\* dropUnlandedBackup in src/closure.zig.
\* The backup stays only when the error retains it and the live path
\* is no longer the previous install.
\* DropUnlanded = FALSE keeps that backup even though the install is still live.
\* KeepLandedBackup = FALSE removes the backup after the exchange.
CleanupBackup ==
    /\ phase = "failed"
    /\ phase' = "cleaned"
    /\ backup' = IF \/ (intervention \/ landed) /\ ~previousStillLive /\ KeepLandedBackup
                    \/ intervention /\ ~landed /\ ~DropUnlanded
                 THEN backup
                 ELSE "gone"
    /\ UNCHANGED <<live, landed, intervention>>

\* The success path removes the retired tree after the install is committed.
DropCommittedBackup ==
    /\ phase = "committed"
    /\ phase' = "done"
    /\ backup' = "gone"
    /\ UNCHANGED <<live, landed, intervention>>

Done ==
    /\ phase \in {"cleaned", "done"}
    /\ UNCHANGED vars

Next ==
    \/ StageBackup
    \/ ExchangeOk
    \/ ExchangeThenFail
    \/ FailBeforeRename
    \/ SwapRefused
    \/ CleanupBackup
    \/ DropCommittedBackup
    \/ Done

Spec == Init /\ [][Next]_vars

\* After a failed import, the previous install is still on disk.
PreviousInstallRemains ==
    phase \in {"failed", "cleaned"} => (live = "old" \/ backup = "old")

\* A finished exchange leaves the new tree at the live path.
LiveIsNewAfterExchange ==
    landed => live = "new"

\* A cleanup before any rename removes the staged backup.
UnlandedBackupRemoved ==
    phase = "cleaned" /\ landed = FALSE => backup = "gone"
====
