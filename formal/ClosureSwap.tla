---- MODULE ClosureSwap ----
\* Models closure import and closure promote --force in src/closure.zig.
\* live and backup hold the identity of a software directory.
EXTENDS Naturals

CONSTANTS KeepLandedBackup

VARIABLES
    phase,      \* idle, staged, exchanged, committed, failed
    live,       \* identity at the destination path
    backup,     \* identity at the backup path, or "gone"
    landed      \* TRUE once the exchange has happened

vars == <<phase, live, backup, landed>>

Init ==
    /\ phase = "idle"
    /\ live = "old"
    /\ backup = "new"
    /\ landed = FALSE

\* moveDirectory(src_sw, bk) has already placed the staged tree at bk.
StageBackup ==
    /\ phase = "idle"
    /\ phase' = "staged"
    /\ UNCHANGED <<live, backup, landed>>

\* swapDirectories exchanges the two directories and finishes.
ExchangeOk ==
    /\ phase = "staged"
    /\ phase' = "committed"
    /\ live' = backup
    /\ backup' = live
    /\ landed' = TRUE

\* The exchange happens, then a close or flush fails.
ExchangeThenFail ==
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ live' = backup
    /\ backup' = live
    /\ landed' = TRUE

\* The swap fails before the exchange.
SwapRefused ==
    /\ phase = "staged"
    /\ phase' = "failed"
    /\ UNCHANGED <<live, backup, landed>>

\* dropUnlandedBackup in src/closure.zig.
CleanupBackup ==
    /\ phase = "failed"
    /\ phase' = "cleaned"
    /\ backup' = IF landed /\ KeepLandedBackup THEN backup ELSE "gone"
    /\ UNCHANGED <<live, landed>>

\* The success path removes the retired tree after the install is committed.
DropCommittedBackup ==
    /\ phase = "committed"
    /\ phase' = "done"
    /\ backup' = "gone"
    /\ UNCHANGED <<live, landed>>

Done ==
    /\ phase \in {"cleaned", "done"}
    /\ UNCHANGED vars

Next ==
    \/ StageBackup
    \/ ExchangeOk
    \/ ExchangeThenFail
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
====
