# Formal coverage

This document summarizes the Lean 4 theorems and Temporal Logic of Actions models verified for `eb-local`, contrasting each passing specification against broken variants that must fail.

`formal/DirBuffer.lean` covers the module walks in `src/main.zig`.
Those walks are `walkElfsOn`, `Collect.walk`, `newestBelowOn`, `removeEmptyDirsOn`, `findTreesOn`, `findInstallsOn`, `findDependentsOn`, `makeWritableOn`, `makeReadOnlyOn`, `installedSince`, `treeModules` and `originPlanOn`.
A copied name equals the name that was listed.
One directory buffer serves each walk.
The Temporal Logic of Actions model `formal/DirBuffer.tla` covers the order of those walks.
`RecordedNameStays` says a recorded name stays the name that was listed.
`OneBuffer` says the walk allocates at most one directory buffer.

The model bounds each directory to two batches of one dirent.
The root has two child directories, and each child has one leaf.
The walk drains a directory before it descends.

`formal/DirBuffer.cfg` sets `CopyName = TRUE` and `ReuseBuffer = TRUE`.
Both invariants are satisfied on that config.
`zig build formal` runs that config.
The same step runs Lean in `formal/`, so `formal/lean-toolchain` selects Lean 4.34.1.
One `lean --version` run finishes before any Lean file is checked.

`formal/DirBuffer-broken.cfg` sets `CopyName = FALSE` and `ReuseBuffer = TRUE`.
The model checker reports a violation of `RecordedNameStays`.
The counterexample records the root name `a` as a slot of the buffer.
The next batch refills that buffer, and the recorded slot no longer names `a`.
That state still has one buffer.

`formal/DirBuffer-broken-buffer.cfg` sets `CopyName = TRUE` and `ReuseBuffer = FALSE`.
The copied names stay.
The second directory allocates another buffer, so `OneBuffer` fails.

`formal/DirBuffer-borrowed.lean` keeps `borrowed_walk_loses_name` and makes `readName` return the stored name of a borrowed handle.
`decide` rejects `List.map (readName borrowedWalk.buf) borrowedWalk.recorded ≠ borrowedWalk.listed` at `DirBuffer-borrowed.lean:42:2`.
That Lean run exits 1.
`formal/DirBuffer-fresh.lean` keeps `fresh_walk_two_buffers` and leaves the buffer count unchanged on a fresh buffer.
`decide` rejects `(listInto false (record false start 0) [Nm.none, Nm.b]).buffers = 2` at `DirBuffer-fresh.lean:36:2`.
That Lean run exits 1.
`formal/ComparatorChallenges/DirBufferModel.lean` defines `Nm`, `Handle`, `readName`, `capture`, `Walk`, `listInto`, `record`, `AllCopied`, `NamesStay`, `start`, `copiedWalk` and `borrowedWalk`.
`formal/ComparatorChallenges/DirBuffer.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.
The `formal` build step requires each broken variant to fail on its intended property.

`formal/Aged.lean` and `formal/Aged.tla` cover `Collect.aged` in `src/main.zig`.
A child whose newest time is below the cutoff is recorded.
`Collect.aged` starts from the three paths `file.txt`, `other.txt` and `sub/file.txt` that `Collect.files` recorded.
`Init` sets `recorded` to those three paths and `listed` to the empty sequence.
`Drain` stores owned copies of the children `file`, `other` and `sub` in `listed`.
With `BorrowListed = TRUE`, `Drain` stores those children unowned.
Only `sub` has `dir` set.
`Scan` reuses `buf` for `sub` and leaves `listed` unchanged.
`Record` appends `listed` onto `recorded`.
`Return` leaves `recorded` as the three prior paths.
`AgedRecordsChildren` says that a done phase has `recorded` equal to the prior paths followed by the children.
`ListedStays` says the owned children stay listed after `buf` is reused.
`formal/Aged.cfg` sets `ReturnAtOnce = FALSE` and `BorrowListed = FALSE`.
Both invariants are satisfied on that config.
`formal/Aged-broken.cfg` sets `ReturnAtOnce = TRUE` and `BorrowListed = FALSE`.
The model checker reports a violation of `AgedRecordsChildren` with the three prior paths still recorded.
`formal/Aged-broken-listed.cfg` sets `ReturnAtOnce = FALSE` and `BorrowListed = TRUE`.
The model checker reports a violation of `ListedStays` at state 2.
That state has `phase = "drained"`, `buf = "none"` and the three children unowned in `listed`.
That Temporal Logic Checker (TLC) run exits 12.
`formal/Aged-broken.lean` keeps `aged_records_clean_children` and makes `agedKeeps` keep only children newer than the cutoff.
`decide` rejects `agedRecords cleanChildren 2 = cleanChildren` at `Aged-broken.lean:17:2`.
That Lean run exits 1.
`formal/Aged-return.lean` keeps `aged_appends_listed_children`, `aged_records_six` and `aged_records_sub_directory`, and `agedRun` returns at once on the `false` path.
`decide` rejects `(agedRun false true 2 agedInit).recorded = prior ++ childEntries` at `Aged-return.lean:56:2`.
`decide` rejects `(agedRun false true 2 agedInit).recorded.length = 6` at `Aged-return.lean:60:2`.
`decide` rejects `((agedRun false true 2 agedInit).recorded.any fun e => e.dir && e.name == Name.sub) = true` at `Aged-return.lean:64:2`.
That Lean run exits 1.
`formal/Aged-borrowed.lean` keeps `aged_listing_survives_scan` and `aged_drain_keeps_recorded`, and `agedDrain` stores borrowed children and clears `recorded`.
`decide` rejects `List.map (readEntry (agedScan (agedDrain true agedInit)).buf) (agedScan (agedDrain true agedInit)).listed = Names childEntries` at `Aged-borrowed.lean:60:2`.
`rfl` rejects `(agedDrain copy s).recorded = s.recorded` at `Aged-borrowed.lean:64:2`.
That Lean run exits 1.
`formal/Aged-replace.lean` keeps `aged_keeps_prior`, `aged_scan_keeps_listed` and `aged_append_keeps_prior`.
`agedScan` clears `listed`, and `agedAppend` replaces `recorded` with the children.
`decide` rejects `List.take prior.length (agedRun false true 2 agedInit).recorded = prior` at `Aged-replace.lean:56:2`.
`rfl` rejects `(agedScan s).listed = s.listed` at `Aged-replace.lean:60:2`.
`simp` leaves `(agedAppend cutoff s).recorded.take s.recorded.length = s.recorded` unsolved at `Aged-replace.lean:63:74`.
That Lean run exits 1.
`formal/ComparatorChallenges/AgedModel.lean` defines `Child`, `agedKeeps`, `agedRecords`, `cleanChildren`, `Name`, `Entry`, `readEntry`, `Aged`, `prior`, `childEntries`, `agedInit`, `agedDrain`, `agedScan`, `agedAppend`, `agedRun` and `Names`.
`formal/ComparatorChallenges/Aged.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.
The `lean --version` run in `formal/` must report Lean 4.34.1.

`formal/ClosureSwap.tla` covers `performImport` in `src/closure.zig`.
It also covers `dropUnlandedBackup` in that file.
For every swap error, `dropUnlandedBackup` removes the backup only when the live device and inode still match the pair recorded before `swapDirectories`.
The backup stays whenever the live directory is no longer the previous install, for every error.
A missing previous install keeps the backup.
`PreviousInstallRemains` says the previous install stays on disk.
A failed import still has that install.
`LiveIsNewAfterExchange` says the new tree is at the live path after the exchange.
`UnlandedBackupRemoved` removes the backup before any rename.
`IntentClearKeepsBackup` says the backup stays when clearing the intent fails after the exchange.
That failure returns `NeedsIntervention` while `landedStop` is still false.
`FailedAfterExchangeKeepsBackup` says the previous install remains when `Failed` follows the exchange.
`formal/ClosureSwap-broken.cfg` sets `KeepLandedBackup = FALSE`.
That config deletes the backup after a swap that has already succeeded.
The model checker must report that `PreviousInstallRemains` fails.
`formal/ClosureSwap-broken-live.cfg` sets `RecordExchange = FALSE`.
The model checker must report that `LiveIsNewAfterExchange` fails.
`formal/ClosureSwap-broken-prerename.cfg` sets `DropUnlanded = FALSE`.
That config keeps the backup before any rename.
The model checker must report that `UnlandedBackupRemoved` fails.
`formal/ClosureSwap-broken-intent.cfg` sets `StopFlagRule = TRUE` and `OnlyIntentClear = TRUE`.
That config removes the backup whenever `landedStop` is false.
The only failure step is `IntentClearFailsAfterExchange`.
The model checker must report that `PreviousInstallRemains` fails after the exchange.
`formal/ClosureSwap-broken-failed-after.cfg` sets `ErrorKindRule = TRUE` and `OnlyFailedAfter = TRUE`.
That config removes the backup for `Failed` and `Refused` without comparing the live device and inode.
The only failure step is `FailedAfterExchange`.
The model checker must report that `PreviousInstallRemains` fails after the exchange.
`formal/ClosureSwap.lean` states the rule for `dropUnlandedBackup`.
The backup is removed only when the previous install is still the live directory, for every swap error.
The backup stays whenever the live directory is no longer the previous install, for every error.
A missing previous install keeps the backup.
`intent_clear_after_exchange_keeps_backup` covers `unlinkIntent` failing after the exchange while `landedStop` is still false.
`failed_after_exchange_keeps_backup` covers `Failed` after the exchange while `landedStop` is still false.
Each `formal/broken-*.lean` file breaks one of those statements.
`formal/broken-failed-after.lean` removes the backup for `Failed` and `Refused` without comparing the live device and inode.
Lean must reject each of those files.
`decide` rejects `dropUnlandedBackup SwapError.needsIntervention false false = false` at `broken-exchanged.lean:14:2`.
That Lean run exits 1.
`decide` rejects `removesBackup failedAfterExchange = false` at `broken-failed-after.lean:25:2`.
That Lean run exits 1.
`decide` rejects `dropUnlandedBackup SwapError.failed false true = true` at `broken-failed.lean:13:2`.
That Lean run exits 1.
`decide` rejects `removesBackup intentClearAfterExchange = false` at `broken-intent.lean:26:2`.
That Lean run exits 1.
`decide` rejects `dropUnlandedBackup SwapError.refused true false = false` at `broken-landed.lean:15:15`.
`decide` rejects `dropUnlandedBackup SwapError.failed true false = false` at `broken-landed.lean:15:15`.
`decide` rejects `dropUnlandedBackup SwapError.needsIntervention true false = false` at `broken-landed.lean:15:15`.
That Lean run exits 1.
`decide` rejects `dropUnlandedBackup SwapError.needsIntervention false true = true` at `broken-prerename.lean:13:2`.
That Lean run exits 1.
`decide` rejects `dropUnlandedBackup SwapError.refused false true = true` at `broken-refused.lean:13:2`.
That Lean run exits 1.
`formal/ComparatorChallenges/ClosureSwapModel.lean` defines `SwapError`, `dropUnlandedBackup`, `SwapOutcome`, `intentClearAfterExchange`, `failedAfterExchange`, `partialFallback` and `removesBackup`.
`formal/ComparatorChallenges/ClosureSwap.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.
`zig build formal` runs `lean --version` in `formal/` before the other Lean checks.
Every later Lean check depends on that run, and each Lean command runs in `formal/`.
`zig build formal` also runs each model-checker config.

`zig build formal` runs the passing Lean files, the passing models, and the broken variants.
Install `elan` so that `lean` is on `PATH`.
`formal/lean-toolchain` pins `leanprover/lean4:v4.34.1`.
`elan` reads that pin from `formal/`.
The first Lean run needs the network to fetch that pin.
Install `java` for the Temporal Logic of Actions model checker.
From the top of the repository, pass the model checker jar with `-Dtla2tools=/path/to/tla2tools.jar`.
TLC is `tlc2.TLC` from the Temporal Logic of Actions tools, revision `8650790`, version `2026.12.24.010009`.
Each TLC run uses `-workers 1 -nowarning -noGenerateSpecTE`.

`formal/SettleGrace.lean` checks `graceDeadline`.
The budget in that file is `500`, the same `group_settle_grace_ms`.
The classification sample is `400` ms, which finishes inside that budget.
`maxMillis` is `9223372036854775807`, the largest signed 64-bit millisecond count.
`armed` and `budget` are non-negative, and `armed` is at most `maxMillis - budget`, so the sum fits.
`remaining_at_arm` says the full budget remains when the wait is armed.
`remains_until_the_budget` says time remains until the deadline and is gone at the deadline.
`deadline_fits` says the deadline stays inside that signed range.
`formal/SettleGrace-broken-until.lean` ends the deadline one millisecond early.
`decide` rejects `(400 < graceDeadline 400 graceBudget) = (true = true) ∧ (400 + graceBudget - 1 < graceDeadline 400 graceBudget) = (true = true) ∧ (400 + graceBudget < graceDeadline 400 graceBudget) = (false = true)` at `SettleGrace-broken-until.lean:10:2`.
That Lean run exits 1.
`formal/SettleGrace-broken-fits.lean` keeps `remaining_at_arm` and `deadline_fits` and adds one millisecond to the deadline.
`decide` rejects `remaining 400 400 graceBudget = graceBudget` at `SettleGrace-broken-fits.lean:13:2`.
`omega` rejects `graceDeadline armed budget - armed = budget ∧ 0 ≤ graceDeadline armed budget ∧ graceDeadline armed budget ≤ maxMillis` at `SettleGrace-broken-fits.lean:21:2`.
That Lean run exits 1.
`formal/SettleGrace-broken.lean` samples the deadline before classification.
`decide` rejects `earlyRemaining 400 0 graceBudget = graceBudget` at `SettleGrace-broken.lean:8:2`.
`decide` rejects `remaining 400 400 graceBudget = graceBudget` at `SettleGrace-broken.lean:18:2`.
That Lean run exits 1.
`formal/ComparatorChallenges/SettleGraceModel.lean` defines `graceBudget`, `maxMillis`, `graceDeadline` and `remaining`.
`formal/ComparatorChallenges/SettleGrace.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/SettleGrace.tla` models `settleGroup`.
`Budget = 3` and `ClassifyCost = 2` stand for the 500 ms budget and a classification that finishes inside it.
`SampleAtArm = TRUE` is the fixed behaviour.
The passing run generates 9 states, finds 8 distinct states, and reaches depth 8, with no error.
`GraceSurvivesClassify` says `SIGKILL` is not sent before classification plus the full budget.
`formal/SettleGrace-broken.cfg` sets `SampleAtArm = FALSE`.
TLC violates `GraceSurvivesClassify` at state 6.
That state has `killed = TRUE`, `phase = "done"`, `clock = 3`, and `deadline = 3`.
The required clock is at least `ClassifyCost + Budget`, which is 5.
That TLC run exits 12.

`formal/SettleReap.lean` checks `reapBesideLeader`.
The three scans and the foreign zombie are booleans, so the decision has 16 inputs.
A foreign zombie is a child of another member.
`wait4` on that zombie returns `ECHILD`.
The return value ignores that zombie.
`ignores_foreign_zombie` says the foreign flag leaves all 16 inputs equal to the three own scans.
A true return value means the group is not reported empty.
`exit_between_scans_is_collected` says a confirming zombie look collects an exit the first two looks missed.
`formal/SettleReap-broken-first.lean` ignores the first zombie look.
`decide` rejects `reapBesideLeader true false false false = true` at `SettleReap-broken-first.lean:6:2`.
That Lean run exits 1.
`formal/SettleReap-broken-live.lean` ignores the live look.
`decide` rejects `reapBesideLeader false true false false = true` at `SettleReap-broken-live.lean:6:2`.
That Lean run exits 1.
`formal/SettleReap-broken-none.lean` reports a member when none was seen.
`decide` rejects `reapBesideLeader false false false false = false` at `SettleReap-broken-none.lean:6:2`.
That Lean run exits 1.
`formal/SettleReap-broken.lean` ignores the confirming look.
`decide` rejects `reapBesideLeader false false true false = true` at `SettleReap-broken.lean:6:2`.
That Lean run exits 1.

`formal/SettleReap.tla` models `reapBesideLeader`.
Membership is `live`, `zombie`, or `absent`.
The phases are the zombie scan, the live scan, the confirming scan, and done.
`Confirm = TRUE` runs the confirming zombie scan.
The passing run generates 15 states, finds 10 distinct states, and reaches depth 4, with no error.
`ExitBetweenScansIsReaped` requires every zombie to be reaped before reporting empty.
`formal/SettleReap-broken.cfg` sets `Confirm = FALSE`.
`OwnChild` stays `TRUE` in that config.
TLC violates `ExitBetweenScansIsReaped` at state 4.
That state has `member = "zombie"`, `phase = "done"`, and `reported = "empty"`.
That TLC run exits 12.
`foreign_zombie_keeps_a_live_member` says a live member stays when the foreign zombie is set.
`formal/SettleReap-broken-ignores.lean` treats a foreign zombie as an empty group.
`decide` rejects `∀ (sawZombie sawLive confirmZombie foreignZombie : Bool), reapBesideLeader sawZombie sawLive confirmZombie foreignZombie = (sawZombie || sawLive || confirmZombie)` at `SettleReap-broken-ignores.lean:8:2`.
That Lean run exits 1.
`formal/SettleReap-broken-foreign.lean` treats that zombie as an empty group.
`decide` rejects `reapBesideLeader false true false true = true` at `SettleReap-broken-foreign.lean:6:2`.
That Lean run exits 1.
`formal/SettleReap.tla` uses `OwnChild = TRUE` to skip the foreign zombie.
`LiveParentStays` forbids reporting empty while a member stays live.
`formal/SettleReap-broken-foreign.cfg` sets `OwnChild = FALSE`.
TLC violates `LiveParentStays` at state 2.
That state has `member = "live"`, `phase = "done"`, and `reported = "empty"`.
That TLC run exits 12.
`formal/ComparatorChallenges/SettleReapModel.lean` defines `reapBesideLeader`.
`formal/ComparatorChallenges/SettleReap.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

The module file is read in 64 KiB chunks.
The digest matches a hash of the whole module file.
A module file longer than 16 MiB is refused.
`formal/ModuleHash.lean` checks that chunked read.
`chunkLen` is `65536`, the same 64 KiB chunk.
`moduleByteLimit` is `16777216`, the same 16 MiB cap.
The checked model uses a chunk of 3 and a cap of 4.
Files in that check are lists of 0 and 1, of length 0 through 5.
The pattern is `[1, 1]` and the marker is `[2]`.
`straddle_matches` says a pattern that crosses a chunk boundary stays replaced.
`exact_model_limit` says a file of length 4 is hashed.
`one_past_model_limit` says a file of length 5 is refused.
`every_file_within_bound` checks all 63 of those lists.
`formal/ModuleHash-broken.lean` drops the overlap between chunks.
`decide` rejects `runDropped [0, 0, 1, 1] = some (spec [0, 0, 1, 1])` at `ModuleHash-broken.lean:70:2`.
`decide` rejects `straddle_matches` with `run [0, 0, 1, 1] = some (spec [0, 0, 1, 1])` at `ModuleHash-broken.lean:76:2`.
That Lean run exits 1.
`formal/ModuleHash-broken-chunk.lean` halves `chunkLen`.
`decide` rejects `chunkLen = 64 * 1024` at `ModuleHash-broken-chunk.lean:4:2`.
That Lean run exits 1.
`formal/ModuleHash-broken-bytes.lean` halves `moduleByteLimit`.
`decide` rejects `moduleByteLimit = 16 * 1024 * 1024` at `ModuleHash-broken-bytes.lean:4:2`.
That Lean run exits 1.
`formal/ModuleHash-broken-model.lean` sets `modelChunk` to `chunkLen`.
`decide` rejects `modelChunk < chunkLen ∧ modelLimit < moduleByteLimit` at `ModuleHash-broken-model.lean:11:2`.
That Lean run exits 1.
`formal/ModuleHash-broken-empty.lean` refuses an empty file.
`decide` rejects `run [] = some (spec [])` at `ModuleHash-broken-empty.lean:70:2`.
That Lean run exits 1.
`formal/ModuleHash-broken-overlap.lean` drops the overlap between chunks.
`decide` rejects `run [1, 1, 1, 1] = some (spec [1, 1, 1, 1])` at `ModuleHash-broken-overlap.lean:69:2`.
That Lean run exits 1.
`formal/ModuleHash-broken-triple.lean` leaves the file unreplaced.
`decide` rejects `run [1, 1, 1] = some (spec [1, 1, 1])` at `ModuleHash-broken-triple.lean:69:2`.
That Lean run exits 1.
`formal/ModuleHash-broken-exact.lean` refuses a file of length 4.
`decide` rejects `run [0, 0, 0, 0] = some (spec [0, 0, 0, 0])` at `ModuleHash-broken-exact.lean:69:2`.
That Lean run exits 1.
`formal/ModuleHash-broken-every.lean` drops the overlap between chunks.
`decide` rejects `(through 5).all agrees = true` at `ModuleHash-broken-every.lean:83:2`.
That Lean run exits 1.
`formal/ModuleHash-limit.lean` accepts one byte past the cap.
`decide` rejects `runLate [0, 0, 0, 0, 0] = none` at `ModuleHash-limit.lean:67:2`.
`decide` rejects `one_past_model_limit` with `run [0, 0, 0, 0, 0] = none` at `ModuleHash-limit.lean:73:2`.
That Lean run exits 1.
`formal/ModuleHash.tla` models the same read.
`ChunkLen = 3` models the 64 KiB chunk.
`Limit = 4` models the 16 MiB cap.
Files are sequences of `a` and `x` of length 0 through `Limit + 1`.
That bound is 63 files.
The prefix is `<<"a", "a">>` and the marker is `<<"P">>`.
`KeepOverlap = TRUE` retains the prefix-length overlap.
`ExactLimit = TRUE` refuses a file longer than `Limit`.
The passing run generates 267 states, finds 204 distinct states, and reaches depth 4, with no error.
`NormalizedMatches` says a finished file has the same bytes as a whole-file replacement.
`LimitHolds` says a finished file is at most `Limit` bytes and a refused file is longer than `Limit`.
`formal/ModuleHash-broken.cfg` sets `KeepOverlap = FALSE`.
TLC violates `NormalizedMatches` at state 4.
That state has `file = <<"a", "a", "a", "a">>`, `phase = "done"`, and `out = <<"P", "a", "a">>`.
That TLC run exits 12.
`formal/ModuleHash-broken-limit.cfg` sets `ExactLimit = FALSE`.
TLC violates `LimitHolds` at state 4.
That state has `file = <<"a", "a", "a", "a", "a">>`, `phase = "done"`, and `total = 5`.
That TLC run exits 12.
`formal/ComparatorChallenges/ModuleHashModel.lean` defines `chunkLen`, `moduleByteLimit`, `modelChunk`, `modelLimit`, `pat`, `marker`, `findFrom`, `replace`, `consume`, `fold`, `run`, `spec`, `ofLen`, `through` and `agrees`.
`formal/ComparatorChallenges/ModuleHash.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/ReparentReport.lean` and `formal/ReparentReport.tla` cover the signal wait in `LATE_WRITER`.
`LATE_WRITER` is the script in `tests/test_child_pgroup_reap_cli.py`.
The worker is the child that `LATE_WRITER` forks.
The C handler writes the pipe that the worker polls when the signal arrives.
`WorkerReportsReparent` says a finished worker has written its reparent report.
The bound is one worker and one signal.
`formal/ReparentReport.cfg` sets `Wakeup = TRUE` and `WriteReport = TRUE`.
The passing run generates 7 states, finds 5 distinct states, and reaches depth 4, with no error.
`early_delivery_reports` says a signal arriving before the wait produces the report.
`delivery_during_poll_reports` says a signal arriving during the wait produces the report.
`formal/ReparentReport-broken-seen.lean` leaves the pipe empty when the signal arrives early.
`decide` rejects `(enter (deliverEarly armed)).phase = Phase.seen` at `ReparentReport-broken-seen.lean:51:2`.
That Lean run exits 1.
`formal/ReparentReport-broken-reports.lean` drops the report after an early signal.
`decide` rejects `(report (enter (deliverEarly armed))).reported = true` at `ReparentReport-broken-reports.lean:39:2`.
That Lean run exits 1.
`formal/ReparentReport-broken-poll.lean` leaves the worker waiting when the signal arrives during the wait.
`decide` rejects `(report (deliverDuring (enter armed))).reported = true` at `ReparentReport-broken-poll.lean:51:2`.
That Lean run exits 1.
`formal/ReparentReport-broken-lost.lean` ends the wait after the signal is seen.
`decide` rejects `(lost (enter (deliverEarly armed))).phase = Phase.seen` at `ReparentReport-broken-lost.lean:51:2`.
That Lean run exits 1.
`formal/ReparentReport-broken.cfg` sets `Wakeup = FALSE` and `WriteReport = TRUE`.
TLC violates `WorkerReportsReparent` at state 4.
That state has `phase = "done"`, `reported = FALSE`, `delivered = TRUE`, and `pipe = FALSE`.
That TLC run exits 12.
`formal/ReparentReport-broken-report.cfg` sets `WriteReport = FALSE`.
`Wakeup` stays `TRUE` in that config.
TLC violates `WorkerReportsReparent` at state 4.
That state has `phase = "done"`, `reported = FALSE`, `delivered = TRUE`, and `pipe = TRUE`.
That TLC run exits 12.
`formal/ReparentReport-broken.lean` keeps `armed_wait_is_not_lost` and ends the wait after the signal is seen.
`decide` rejects `(lost (enter (deliverEarly armed))).phase = Phase.seen` at `ReparentReport-broken.lean:39:2`.
That Lean run exits 1.
`formal/ComparatorChallenges/ReparentReportModel.lean` defines `Phase`, `Worker`, `deliverEarly`, `enter`, `deliverDuring`, `report`, `lost` and `armed`.
`formal/ComparatorChallenges/ReparentReport.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/Launcher.lean` covers `buildLaunch`, `extendLaunch` and `Saved.restore` in `src/launcher.zig`.
`build_restores_kept_value` says the kept build variables return after a module load.
`build_refuses_outside_versions` and `build_refuses_dotdot` refuse build install paths outside the checked versions tree or containing `..`.
`extend_refuses_outside_root` says an extend install path outside the selected root is refused.
`extend_slash_root_accepts_absolute` says an extend root of `/` accepts an absolute install path.
`extend_failed_load_keeps_status` says a failed extend load returns the nonzero Lmod status.
`extend_load_hides_plan_check` says `extendLaunch` omits `eb_local_plan_check` before EESSI-extend loads.
`restore_reports_stderr` says the initial EESSI restore prints Lmod's stderr.
`formal/Launcher-broken-restore.lean` keeps `build_restores_kept_value` and leaves the loaded value in place.
`decide` rejects `(afterLoad sample 2).current = sample.saved` at `Launcher-broken-restore.lean:29:2`.
That Lean run exits 1.
`formal/Launcher-broken-build.lean` keeps `build_refuses_outside_versions` and accepts an install path outside the versions tree.
`decide` rejects `underVersions 2 1 false = false` at `Launcher-broken-build.lean:6:2`.
That Lean run exits 1.
`formal/Launcher-broken-dotdot.lean` keeps `build_refuses_dotdot` and accepts a `..` component.
`decide` rejects `underVersions 1 1 true = false` at `Launcher-broken-dotdot.lean:6:2`.
That Lean run exits 1.
`formal/Launcher-broken-extend.lean` keeps `extend_refuses_outside_root` and accepts an install path outside the selected root.
`decide` rejects `extendInside 1 2 false = false` at `Launcher-broken-extend.lean:6:2`.
That Lean run exits 1.
`formal/Launcher-broken-slash.lean` keeps `extend_slash_root_accepts_absolute` and applies the prefix check to a root of `/`.
`decide` rejects `extendRootInside true true 1 2 false = true` at `Launcher-broken-slash.lean:9:2`.
That Lean run exits 1.
`formal/Launcher-broken-status.lean` keeps `extend_failed_load_keeps_status` and returns 1 for every failed load.
`decide` rejects `extendLoadStatus 99 = 99` at `Launcher-broken-status.lean:6:2`.
That Lean run exits 1.
`formal/Launcher-broken-plan.lean` keeps `extend_load_hides_plan_check` and writes `eb_local_plan_check` before the load.
`decide` rejects `(extendBeforeLoad ["PATH"]).contains "eb_local_plan_check" = false` at `Launcher-broken-plan.lean:6:2`.
That Lean run exits 1.
`formal/Launcher-broken-stderr.lean` keeps `restore_reports_stderr` and drops Lmod's stderr.
`decide` rejects `restoreStderr [4, 5] = [4, 5]` at `Launcher-broken-stderr.lean:6:2`.
That Lean run exits 1.

The Temporal Logic of Actions model `formal/Launcher.tla` covers the same restore and install-path refusal.
`KeptRestored` says the kept value is restored before exec.
`OutsideRefused` says exec happens only when the install path is inside the checked tree.
`SlashRootAccepted` says an absolute install path under a root of `/` is not refused.
`PlanUnseen` says `eb_local_plan_check` stays hidden during the extend load.
`FailedLoadStatus` says a failed extend load returns the Lmod status.
`StderrReported` says the initial EESSI restore prints Lmod's stderr.
`formal/Launcher.cfg` sets `RestoreKept = TRUE`, `CheckInstall = TRUE`, `SlashRoot = TRUE`, `PlanHidden = TRUE`, `LmodStatus = TRUE` and `ReportStderr = TRUE`.
TLC accepts that config with 37 states generated and 25 distinct states.
`formal/Launcher-broken-restore.cfg` sets `RestoreKept = FALSE`.
TLC violates `KeptRestored` at state 3.
That state has `phase = "checked"`, `saved = 1` and `current = 2`.
That TLC run exits 12.
`formal/Launcher-broken-outside.cfg` sets `CheckInstall = FALSE`.
TLC violates `OutsideRefused` at state 4.
That state has `phase = "exec"`, `root = "tree"`, `install = "relative"` and `refused = FALSE`.
That TLC run exits 12.
`formal/Launcher-broken-slash.cfg` sets `SlashRoot = FALSE`.
TLC violates `SlashRootAccepted` at state 3.
That state has `phase = "checked"`, `root = "slash"`, `install = "inside"` and `refused = TRUE`.
That TLC run exits 12.
`formal/Launcher-broken-plan.cfg` sets `PlanHidden = FALSE`.
TLC violates `PlanUnseen` at state 2.
That state has `phase = "loaded"` and `planSeen = TRUE`.
That TLC run exits 12.
`formal/Launcher-broken-status.cfg` sets `LmodStatus = FALSE`.
TLC violates `FailedLoadStatus` at state 3.
That state has `phase = "failed"` and `status = 1`.
That TLC run exits 12.
`formal/Launcher-broken-stderr.cfg` sets `ReportStderr = FALSE`.
TLC violates `StderrReported` at state 2.
That state has `phase = "loaded"` and `stderrShown = FALSE`.
That TLC run exits 12.
`formal/ComparatorChallenges/LauncherModel.lean` defines `Phase`, `Launch`, `loadModule`, `restore`, `afterLoad`, `sample`, `underVersions`, `extendInside`, `extendRootInside`, `extendLoadStatus`, `extendBeforeLoad` and `restoreStderr`.
`formal/ComparatorChallenges/Launcher.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/FixtureDouble.lean` covers `fixtureInstallPath` and `fixtureOp` in `src/launcher.zig`.
`control_install_is_honoured` says an explicit control path wins over the CernVM File System (CVMFS) software path.
`cvmfs_install_uses_software` says a set CVMFS install uses the software path when no control path is set.
`load_starts_no_shell` says none of the operations `fixtureOp` performs starts a shell.
`formal/FixtureDouble-broken-control.lean` keeps `control_install_is_honoured` and ignores the control path.
`decide` rejects `installPath { control := some 7, cvmfs := true, software := 3 } = 7` at `FixtureDouble-broken-control.lean:12:2`.
That Lean run exits 1.
`formal/FixtureDouble-broken-cvmfs.lean` keeps `cvmfs_install_uses_software` and returns 0 when control is none and CVMFS is set.
`decide` rejects `installPath { control := none, cvmfs := true, software := 3 } = 3` at `FixtureDouble-broken-cvmfs.lean:18:2`.
That Lean run exits 1.
`formal/FixtureDouble-broken-shell.lean` keeps `load_starts_no_shell` and marks the load operation as starting a shell.
`decide` rejects `(fixtureOps.all fun op => !startsShell op) = true` at `FixtureDouble-broken-shell.lean:49:2`.
That Lean run exits 1.
The Temporal Logic of Actions model `formal/FixtureDouble.tla` covers the same load.
`NoShell` says the load leaves the shell flag false.
`ReachExec` says a load that applies the fixture is at exec once the phase is stopped or exec.
`formal/FixtureDouble.cfg` sets `ApplyFixture = TRUE`, `StartShell = FALSE` and `ToExec = TRUE`.
TLC accepts that config with 4 states generated and 3 distinct states.
`formal/FixtureDouble-broken-shell.cfg` sets `StartShell = TRUE` and `ToExec = TRUE`.
TLC violates `NoShell` at state 2.
That state has `phase = "loaded"` and `shell = TRUE`.
That TLC run exits 12.
`formal/FixtureDouble-broken-fixture.cfg` sets `ApplyFixture = TRUE` and `ToExec = FALSE`.
TLC violates `ReachExec` at state 3.
The trace starts at start, loads the fixture, and ends at stopped while the fixture stays applied.
That state has `phase = "stopped"` and `shell = FALSE`.
That TLC run exits 12.
`formal/ComparatorChallenges/FixtureDoubleModel.lean` defines `Choice`, `installPath`, `FixtureOp`, `Effect`, `fixtureOp`, `fixtureOps` and `startsShell`.
`formal/ComparatorChallenges/FixtureDouble.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/LmodInits.lean` covers `locateLmod`, `eessiInit` and `buildLaunch` in `src/launcher.zig`.
It covers `lmodInits`, `doctor` and `explainBuild` in `src/main.zig`, and `build_head` of the build replay in `src/legacy_explain.zig`.
`doctor_eessi_is_locate_eessi` says the EESSI entry of `lmodInits` is the EESSI init `locateLmod` tries.
`rejected_repo_is_absent` says a repository containing `..` gives an empty EESSI init.
`rejected_version_is_absent` says a version that is not one segment gives an empty EESSI init.
`leading_dot_version_is_absent` says a version that starts with `.` gives an empty EESSI init.
`unset_values_use_defaults` says an unset repository and an unset version use the defaults.
`failure_lists_located_order` says the build failure lists the order `locateLmod` built, with an empty EESSI entry as absent.
`failure_lists_named_order` says that listing keeps a usable `LMOD_PKG` ahead of the EESSI entry.
`doctor_skips_absent_eessi` says doctor skips an empty EESSI entry.
`doctor_names_first_defining_init` says doctor names the first readable init whose shell defines `module` and from which the build launcher can run Lmod.
`replay_failure_lists_recorded_order` says the `--explain` build replay lists the order that replay recorded before it sourced an init.
`formal/LmodInits-broken-doctor.lean` keeps `doctor_eessi_is_locate_eessi` and gives `lmodInits` the default EESSI init for a refused repository or version.
`decide` rejects `lmodInitsEessi .dotdot .plain = eessiInit .dotdot .plain` at `LmodInits-broken-doctor.lean:69:2`.
That Lean run exits 1.
`formal/LmodInits-broken-repo.lean` keeps `rejected_repo_is_absent` and substitutes the default EESSI init for a repository containing `..`.
`decide` rejects `eessiInit .dotdot .plain = .absent` at `LmodInits-broken-repo.lean:71:2`.
That Lean run exits 1.
`formal/LmodInits-broken-version.lean` keeps `rejected_version_is_absent` and substitutes the default version for a refused version.
`decide` rejects `eessiInit .plain .dotdot = .absent ∧ eessiInit .plain .slash = .absent` at `LmodInits-broken-version.lean:75:2`.
That Lean run exits 1.
`formal/LmodInits-broken-dot.lean` keeps `leading_dot_version_is_absent` and accepts a version that starts with `.`.
`decide` rejects `eessiInit .plain .leadingDot = .absent` at `LmodInits-broken-dot.lean:79:2`.
That Lean run exits 1.
`formal/LmodInits-broken-default.lean` keeps `unset_values_use_defaults` and refuses an unset repository.
`decide` rejects `eessiInit .unset .unset = .eessi .plain .plain` at `LmodInits-broken-default.lean:84:2`.
That Lean run exits 1.
`formal/LmodInits-broken-failure.lean` keeps `failure_lists_located_order` and lists the default EESSI init for an empty EESSI entry.
`decide` rejects `failureListing false .plain .leadingDot = [.absent, .host, .profile]` at `LmodInits-broken-failure.lean:87:2`.
That Lean run exits 1.
`formal/LmodInits-broken-named.lean` keeps `failure_lists_named_order` and puts the EESSI entry ahead of a usable `LMOD_PKG`.
`decide` rejects `failureListing true .dotdot .plain = [.host, .absent, .profile]` at `LmodInits-broken-named.lean:91:2`.
That Lean run exits 1.
`formal/LmodInits-broken-skip.lean` keeps `doctor_skips_absent_eessi` and lets doctor name an empty EESSI entry.
`decide` rejects `doctorNames (order false (lmodInitsEessi .plain .leadingDot)) [.eessi .plain .plain, .host] = .host` at `LmodInits-broken-skip.lean:95:2`.
That Lean run exits 1.
`formal/LmodInits-broken-first.lean` keeps `doctor_names_first_defining_init` and lets doctor name the last readable init whose shell defines `module`.
`decide` rejects `doctorNames (order false (lmodInitsEessi .plain .plain)) [.eessi .plain .plain, .host] = .eessi .plain .plain` at `LmodInits-broken-first.lean:99:2`.
That Lean run exits 1.
`formal/LmodInits-broken-replay.lean` keeps `replay_failure_lists_recorded_order` and lists the order recomputed after an init is sourced.
`decide` rejects `replayListing (order false (eessiInit .plain .plain)) (order false (eessiInit .plain .dotdot)) = [.eessi .plain .plain, .host, .profile]` at `LmodInits-broken-replay.lean:106:2`.
That Lean run exits 1.

The Temporal Logic of Actions model `formal/LmodInits.tla` covers `locateLmod`, `eessiInit`, `buildLaunch` and `runsLmodFrom` in `src/launcher.zig` and `lmodInits`, `doctor` and `explainBuild` in `src/main.zig`, and `build_head` in `src/legacy_explain.zig`.
`DoctorMatchesLocate` says the EESSI entry of `lmodInits` is the EESSI init `locateLmod` tries.
`RejectedAbsent` says a refused repository or version gives an empty EESSI init.
`UnsetDefault` says an unset repository and an unset version use the defaults.
`FailureListsLocated` says the build failure lists the order `locateLmod` built.
`DoctorNamesFirst` says doctor names the first readable init in that order whose shell defines `module` and from which the build launcher can run Lmod.
`hostDef`, `eessiDef`, and `profileDef` record which of the three inits define `module`, leaving an absent EESSI entry false.
`hostRuns`, `eessiRuns` and `profileRuns` record from which of the three inits `runsLmodFrom` finds the Lmod executable `locateLmod` would run.
`DoctorPickRuns` says the build launcher can run Lmod from the init doctor names.
A usable `LMOD_PKG` puts the host init first in that order.
`ReplayListsRecorded` says the `--explain` build replay lists the order that replay recorded.
`formal/LmodInits.cfg` sets `DoctorRules = TRUE`, `RefuseRepo = TRUE`, `RefuseVersion = TRUE`, `RefuseDot = TRUE`, `DefaultUnset = TRUE`, `FailureOrder = TRUE`, `DoctorFirst = TRUE`, `ReplayRecorded = TRUE` and `DoctorRuns = TRUE`.
TLC accepts that config with 3841 states generated and 1921 distinct states.
`formal/LmodInits-broken-doctor.cfg` sets `DoctorRules = FALSE`.
TLC violates `DoctorMatchesLocate` at state 2.
That state has `repo = "unset"`, `ver = "dotdot"` and `doctorEessi = "eessi-plain-plain"`.
That TLC run exits 12.
`formal/LmodInits-broken-repo.cfg` sets `RefuseRepo = FALSE`.
TLC violates `RejectedAbsent` at state 2.
That state has `repo = "dotdot"` and `located = <<"eessi-plain-plain", "host", "profile">>`.
That TLC run exits 12.
`formal/LmodInits-broken-version.cfg` sets `RefuseVersion = FALSE`.
TLC violates `RejectedAbsent` at state 2.
That state has `ver = "dotdot"` and `located = <<"eessi-plain-plain", "host", "profile">>`.
That TLC run exits 12.
`formal/LmodInits-broken-dot.cfg` sets `RefuseDot = FALSE`.
TLC violates `RejectedAbsent` at state 2.
That state has `ver = "leadingDot"` and `located = <<"eessi-plain-plain", "host", "profile">>`.
That TLC run exits 12.
`formal/LmodInits-broken-default.cfg` sets `DefaultUnset = FALSE`.
TLC violates `UnsetDefault` at state 2.
That state has `repo = "unset"`, `ver = "unset"` and `located = <<"absent", "host", "profile">>`.
That TLC run exits 12.
`formal/LmodInits-broken-failure.cfg` sets `FailureOrder = FALSE`.
TLC violates `FailureListsLocated` at state 2.
That state has `located = <<"absent", "host", "profile">>` and `listed = <<"eessi-plain-plain", "host", "profile">>`.
That TLC run exits 12.
`formal/LmodInits-broken-first.cfg` sets `DoctorFirst = FALSE`.
TLC violates `DoctorNamesFirst` at state 2.
That state has `named = FALSE`, `hostDef = FALSE`, `eessiDef = TRUE`, `profileDef = TRUE` and `doctorPick = "profile"`.
That TLC run exits 12.
`formal/LmodInits-broken-replay.cfg` sets `ReplayRecorded = FALSE`.
TLC violates `ReplayListsRecorded` at state 2.
That state has `located = <<"eessi-plain-plain", "host", "profile">>` and `replayed = <<"absent", "host", "profile">>`.
That TLC run exits 12.
`formal/LmodInits-broken-runs.cfg` sets `DoctorRuns = FALSE`.
TLC violates `DoctorPickRuns` at state 2.
That state has `profileDef = TRUE`, `profileRuns = FALSE` and `doctorPick = "profile"`.
That TLC run exits 12.
`formal/ComparatorChallenges/LmodInitsModel.lean` defines `Repo`, `Ver`, `Entry`, `repoRejected`, `verRejected`, `eessiInit`, `lmodInitsEessi`, `order`, `listed`, `failureListing`, `defines`, `doctorNames` and `replayListing`.
`formal/ComparatorChallenges/LmodInits.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/VersionClass.lean` covers `oneSegment` and `variantOk` in `src/launcher.zig`, `lmod_init` in `src/main.zig`, and `build_head`, `build_tail` and `extend_script` in `src/legacy_explain.zig`.
`spelled_version_matches_zig` says the spelled American Standard Code for Information Interchange (ASCII) version class keeps a byte only when `oneSegment` keeps it.
`spelled_variant_matches_zig` says the spelled ASCII variant class keeps a byte only when `variantOk` keeps it.
`utf8_nonascii_version_is_refused` says a non-ASCII version byte is refused by the spelled class under `en_US.UTF-8`.
`utf8_nonascii_variant_is_refused` says a non-ASCII variant byte is refused by the spelled class under `en_US.UTF-8`.
`ascii_version_is_kept` says ASCII version bytes are kept.
`formal/VersionClass-broken-version.lean` keeps `spelled_version_matches_zig` and classifies the version with a locale range.
`rfl` rejects `shellVersion .spelled loc v = zigVersionOk v` at `VersionClass-broken-version.lean:54:28`.
That Lean run exits 1.
`formal/VersionClass-broken-variant.lean` keeps `spelled_variant_matches_zig` and classifies the variant with a locale range.
`rfl` rejects `shellVariant .spelled loc v = zigVariantOk v` at `VersionClass-broken-variant.lean:61:28`.
That Lean run exits 1.
`formal/VersionClass-broken-nonascii.lean` keeps `utf8_nonascii_version_is_refused` and keeps a non-ASCII byte under `en_US.UTF-8` for either class.
`decide` rejects `shellVersion .spelled .utf8 [.nonAscii] = false ∧ zigVersionOk [.nonAscii] = false` at `VersionClass-broken-nonascii.lean:65:2`.
That Lean run exits 1.
`formal/VersionClass-broken-nonascii-variant.lean` keeps `utf8_nonascii_variant_is_refused` and classifies the variant with a locale range under `en_US.UTF-8`.
`decide` rejects `shellVariant .spelled .utf8 [.nonAscii] = false ∧ zigVariantOk [.nonAscii] = false` at `VersionClass-broken-nonascii-variant.lean:69:2`.
That Lean run exits 1.
`formal/VersionClass-broken-ascii.lean` keeps `ascii_version_is_kept` and refuses an ASCII byte.
`decide` rejects `shellVersion .spelled .utf8 [.ascii, .ascii] = true ∧ zigVersionOk [.ascii, .ascii] = true` at `VersionClass-broken-ascii.lean:73:2`.
That Lean run exits 1.
`formal/ComparatorChallenges/VersionClassModel.lean` defines `Byte`, `Locale`, `Class`, `zigVersion`, `zigVariant`, `shellKeeps`, `shellVersion`, `zigVersionOk`, `shellVariant` and `zigVariantOk`.
`formal/ComparatorChallenges/VersionClass.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

The Temporal Logic of Actions model `formal/VersionClass.tla` covers the same version and variant classes.
`VersionAgrees` says the shell version class agrees with `oneSegment`.
`VariantAgrees` says the shell variant class agrees with `variantOk`.
`NonAsciiRefused` says a non-ASCII byte is refused by both shell classes.
`formal/VersionClass.cfg` sets `SpelledVersion = TRUE` and `SpelledVariant = TRUE`.
TLC accepts that config with 17 states generated and 9 distinct states.
`formal/VersionClass-broken-version.cfg` sets `SpelledVersion = FALSE`.
TLC violates `VersionAgrees` at state 2.
That state has `byte = "nonAscii"`, `utf8 = TRUE` and `shellVer = TRUE`.
That TLC run exits 12.
`formal/VersionClass-broken-variant.cfg` sets `SpelledVariant = FALSE`.
TLC violates `VariantAgrees` at state 2.
That state has `byte = "nonAscii"`, `utf8 = TRUE` and `shellVar = TRUE`.
That TLC run exits 12.
`formal/VersionClass-broken-nonascii.cfg` sets `SpelledVersion = FALSE` and `SpelledVariant = FALSE` and checks `NonAsciiRefused`.
TLC violates `NonAsciiRefused` at state 2.
That state has `byte = "nonAscii"`, `utf8 = TRUE`, `shellVer = TRUE` and `shellVar = TRUE`.
That TLC run exits 12.
`formal/ListSize.lean` and `formal/ListSize.tla` cover `moduleBytes` and `listedSizeTotal` in `src/main.zig`.
`cmdList` calls both when `--size` is set.
`listed` is the four sizes `4`, `14`, `6` and `7`.
`reportedTotal` adds those sizes.
`reported_total_is_sum` says that total is `4 + 14 + 6 + 7`.
`reported_total_is_sum_any` says `reportedTotal` is the sum of any list of sizes.
`moduleBytes` sums regular files.
A symbolic link adds nothing, a directory adds nothing, and a file on another device adds nothing.
A same-device bind mount adds nothing.
A second name of one inode adds nothing.
`barZen2` is a module file of 4 bytes and a symbolic link of 50 bytes, and `moduleBytes` reports 4.
`demoZen2` is that module file, a 10-byte file, and a symbolic link, and `moduleBytes` reports 14.
`demoZen4` names one 2-byte file twice, and `moduleBytes` reports 6.
`fooZen4` is the module file, a directory, a 3-byte file, and a 100-byte file on another device, and `moduleBytes` reports 7.
`link_adds_nothing`, `mount_adds_nothing`, `bind_mount_adds_nothing`, and `dir_adds_nothing` state those skips for any size.
`one_file` says one regular file contributes its size.
`second_name_once` says the second name of that file adds nothing.
`present` drops an absent cell.
`absent_adds_nothing` says an absent cell leaves the reported total unchanged.
`columns_sum_to_reported` says the sum of two target totals equals the reported total of both targets' cells.
`zen2Cells` contains `4`, `14`, and an absent cell, and `zen4Cells` contains an absent cell, `6`, and `7`.
`seeded_columns` says those targets total 18 and 13.
`seeded_columns_are_grand` says 18 and 13 add to the reported total of `listed`.
`formal/ListSize.cfg` sets `RecordWrite`, `DropLast`, `CountTwice`, `FollowLink`, `CrossDevice`, `BindMount`, and `IncludeAbsent` to `FALSE`.
`WritesNothing` says the listing writes nothing.
`TotalIsSum` says a finished listing totals `4 + 14 + 6 + 7`.
`HardLinkOnce` says the second target's `Demo/1.0` is 6 bytes.
`LinkSkipped` says `Bar/1.0` is 4 bytes and the first target's `Demo/1.0` is 14 bytes.
`MountSkipped` says `Foo/2.0` is 7 bytes.
`BindMountSkipped` says `Foo/2.0` is 7 bytes when that module contains a same-device bind mount.
`AbsentExcluded` says each target total is the sum of the modules present on that target.
The passing run generates 3 states, finds 2 distinct states, and reaches depth 2, with no error.
The average outdegree is 1, the minimum is 0, the maximum is 1, and the 95th percentile is 1.
The fingerprint estimate is 1.1E-19.
`formal/ListSize-broken.lean` reports only the first size.
`decide` rejects `reportedTotal listed = 4 + 14 + 6 + 7`.
`simp` leaves `reported_total_is_sum_any` unsolved, with goal `xs.head?.getD 0 = sumOf xs`.
That Lean run exits 1.
`formal/ListSize-broken-link.lean` adds the size of a symbolic link.
`decide` rejects `moduleBytes demoZen2 = 14`.
That Lean run exits 1.
`formal/ListSize-broken-inode.lean` counts the second name of one file.
`decide` rejects `moduleBytes demoZen4 = 6`.
That Lean run exits 1.
`formal/ListSize-broken-device.lean` counts a file on another device.
`decide` rejects `moduleBytes fooZen4 = 7`.
That Lean run exits 1.
`formal/ListSize-broken-bind.lean` counts a same-device bind mount.
`decide` rejects `moduleBytes [.bindMount 100] = 0`.
`bind_mount_adds_nothing` stays word for word from `formal/ListSize.lean`.
`simp` leaves `bind_mount_adds_nothing` unsolved, with goal `size = 0`.
That Lean run exits 1.
`formal/ListSize-broken-absent.lean` counts an absent cell as 1 byte.
`decide` rejects `seeded_columns`.
That Lean run exits 1.
`formal/ListSize-broken.cfg` sets `RecordWrite = TRUE`.
The model checker reports that `WritesNothing` is violated.
That state has `phase = "listed"`, `written = TRUE`, and `total = 31`.
That run generates 2 states, finds 2 distinct states, and reaches depth 2.
That run exits 12.
`formal/ListSize-broken-total.cfg` sets `DropLast = TRUE`.
The model checker reports that `TotalIsSum` is violated.
That state has `phase = "listed"`, `written = FALSE`, and `total = 24`.
The target totals in that state are 18 and 13.
That run generates 2 states, finds 2 distinct states, and reaches depth 2.
That run exits 12.
`formal/ListSize-broken-link.cfg` sets `FollowLink = TRUE`.
The model checker reports that `LinkSkipped` is violated.
That state has `bar = 54`, `demoZen2 = 64`, and `total = 131`.
That run generates 2 states, finds 2 distinct states, and reaches depth 2.
That run exits 12.
`formal/ListSize-broken-inode.cfg` sets `CountTwice = TRUE`.
The model checker reports that `HardLinkOnce` is violated.
That state has `demoZen4 = 8` and `total = 33`.
That run generates 2 states, finds 2 distinct states, and reaches depth 2.
That run exits 12.
`formal/ListSize-broken-device.cfg` sets `CrossDevice = TRUE`.
The model checker reports that `MountSkipped` is violated.
That state has `foo = 107` and `total = 131`.
That run generates 2 states, finds 2 distinct states, and reaches depth 2.
That run exits 12.
`formal/ListSize-broken-bind.cfg` sets `BindMount = TRUE`.
The model checker reports that `BindMountSkipped` is violated.
That state has `foo = 107` and `total = 131`.
That run generates 2 states, finds 2 distinct states, and reaches depth 2.
That run exits 12.
`formal/ListSize-broken-absent.cfg` sets `IncludeAbsent = TRUE`.
The model checker reports that `AbsentExcluded` is violated.
That state has `zen2 = 19`, `zen4 = 14`, and `total = 31`.
That run generates 2 states, finds 2 distinct states, and reaches depth 2.
That run exits 12.
`formal/ComparatorChallenges/ListSizeModel.lean` defines `sumOf`, `listed`, `reportedTotal`, `Node`, `hasKey`, `addFile`, `moduleBytesGo`, `moduleBytes`, `barZen2`, `demoZen2`, `demoZen4`, `fooZen4`, `present`, `zen2Cells` and `zen4Cells`.
`formal/ComparatorChallenges/ListSize.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/LmodProbe.lean` and `formal/LmodProbe.tla` cover `initDefinesModule` in `src/main.zig` and `probeInit` in `src/launcher.zig`.
`doctor_skips_init_without_module` says doctor passes over an init that leaves the module command undefined.
`doctor_skips_unreadable_init` says an unreadable init is passed over.
`doctor_names_first_defining_init` says the first readable init that defines module is the one doctor names.
`probe_starts_no_shell` says the probe starts no shell.
An init defines module for doctor when `probeInit` finds the module command and `runsLmodFrom` finds the Lmod executable the build launcher runs.
The Temporal Logic of Actions model `formal/LmodProbe.tla` covers the order of those probes.
`NoShell` says the probe leaves the shell flag false.
`NamesFirstDefining` says doctor names the first readable init that defines module.
In the checked run that init is the third candidate.
`TypeOK` says the phase, the index, the chosen init and the shell flag stay inside their domains.
`formal/LmodProbe.cfg` sets `HonourReadable = TRUE`, `HonourDefines = TRUE`, `StartShell = FALSE`, `KeepFirst = TRUE` and `LoseType = FALSE`.
The model checker accepts that config.
The broken Lean files keep the original theorem and change the model.
`formal/LmodProbe-broken-skip.lean` keeps `doctor_skips_init_without_module` and treats a readable init as defining module.
`formal/LmodProbe-broken-unreadable.lean` keeps `doctor_skips_unreadable_init` and ignores readability.
`formal/LmodProbe-broken-order.lean` keeps `doctor_names_first_defining_init` and names the later defining init.
`formal/LmodProbe-broken-shell.lean` keeps `probe_starts_no_shell` and sets the shell flag.
`formal/LmodProbe-broken-shell.cfg` sets `StartShell = TRUE`.
The model checker violates `NoShell` on that config.
`formal/LmodProbe-broken-order.cfg` sets `KeepFirst = FALSE`.
The model checker violates `NamesFirstDefining` on that config.
`formal/LmodProbe-broken-unreadable.cfg` sets `HonourReadable = FALSE`.
The model checker violates `NamesFirstDefining` on that config.
`formal/LmodProbe-broken-defines.cfg` sets `HonourDefines = FALSE`.
The model checker violates `NamesFirstDefining` on that config.
`formal/LmodProbe-broken-type.cfg` sets `LoseType = TRUE`, so the index moves to 9.
The model checker violates `TypeOK` on that config.
`formal/ComparatorChallenges/LmodProbeModel.lean` defines `Init`, `Candidate`, `firstDefining`, `Probe` and `probeInit`.
`formal/ComparatorChallenges/LmodProbe.lean` imports that vocabulary and verifies the same theorems for Comparator.
`tests/cli/lmod_probe.zig` checks that order on `eb-local doctor`.
An init file is read as data, so the probe starts no Bash.

`formal/MirrorLoad.lean` and `formal/MirrorLoad.tla` cover `lmodLoad` in `src/mirror.zig`.
`eb-local mirror plan` loads a module through `zig_common.lmod`.
`lmodLoad` runs Lmod through `zig_common.lmod.applyOp`.
`mirror_load_starts_no_shell` says that load starts no shell.
`mirror_load_applies_in_order` says a later set of the same name replaces the earlier value.
`mirror_load_unsets` says `del os.environ` removes the name.
`mirror_load_reports_last_error` says a set `__LMOD_LAST_ERROR` is a failed load.
`mirror_load_reports_nonzero` says a nonzero Lmod status is a failed load.
`mirror_load_reports_success` says a zero status with no `__LMOD_LAST_ERROR` is a successful load.
`NoShell` says the shell flag stays false.
`ChangesApplied` says a finished successful load stores the module root.
`FailureReported` says a finished load with a nonzero status is reported as failure.
`SuccessReported` says a finished load with status 0 is reported as success.
Status 1 is a nonzero exit.
Status 2 stores the error environment `err`.
`TypeOK` says the phase, the shell flag, the environment, the status and the report stay inside their domains.
`formal/MirrorLoad.cfg` sets `DirectExec = TRUE`, `ApplyChanges = TRUE`, `HonourFailure = TRUE`, `ReportSuccess = TRUE` and `LoseType = FALSE`.
The model checker accepts that config.
`formal/MirrorLoad-broken-shell.lean` keeps `mirror_load_starts_no_shell` and sets the shell flag.
`formal/MirrorLoad-broken-order.lean` keeps `mirror_load_applies_in_order` and keeps the first value of a name.
`formal/MirrorLoad-broken-unset.lean` keeps `mirror_load_unsets` and leaves an unset name in place.
`formal/MirrorLoad-broken-error.lean` keeps `mirror_load_reports_last_error` and ignores `__LMOD_LAST_ERROR`.
`formal/MirrorLoad-broken-nonzero.lean` keeps `mirror_load_reports_nonzero` and ignores a nonzero status.
`formal/MirrorLoad-broken-success.lean` keeps `mirror_load_reports_success` and reports every load as failure.
`formal/MirrorLoad-broken-shell.cfg` sets `DirectExec = FALSE`.
The model checker violates `NoShell` on that config.
`formal/MirrorLoad-broken-apply.cfg` sets `ApplyChanges = FALSE`.
The model checker violates `ChangesApplied` on that config.
`formal/MirrorLoad-broken-failure.cfg` sets `HonourFailure = FALSE`.
The model checker violates `FailureReported` on that config.
`formal/MirrorLoad-broken-success.cfg` sets `ReportSuccess = FALSE`.
The model checker violates `SuccessReported` on that config.
`formal/MirrorLoad-broken-type.cfg` sets `LoseType = TRUE`, so the phase moves to `lost`.
The model checker violates `TypeOK` on that config.
`tests/cli/mirror_load.zig` checks `eb-local mirror plan` against a Zig Lmod double.
That plan loads modules through `python load`, and a module Lmod refuses fails the plan.
`formal/ComparatorChallenges/MirrorLoadModel.lean` defines `Change`, `apply`, `applyAll`, `lastError`, `Load` and `lmodLoad`.
`formal/ComparatorChallenges/MirrorLoad.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/EnvApply.lean` and `formal/EnvApply.tla` cover `prelude`, `apply` and `restore` in `src/envapply.zig`.
`pure_clears_loader` says a pure dev clears the loader variables before the stack loads.
`guard_failure_skips_extend` says a failed arch-guard leaves the extension unloaded.
`apply_starts_no_shell` says the environment changes start no shell.
`assignment_stays_unexported` says an unexported assignment stays out of the captured environment.
`probe_failure_restores` says a failed static probe puts back the environment from before the changes.
The Temporal Logic of Actions model `formal/EnvApply.tla` covers those same steps.
`NoShell` says the environment changes leave the shell flag false.
`PureClearsLoader` says a pure dev clears the loader variables.
`GuardFailureSkipsExtend` says a failed arch-guard leaves the extension unloaded.
`AssignmentStaysUnexported` says an unexported assignment is not exported.
`ProbeFailureRestores` says a failed static probe restores the earlier environment.
`formal/EnvApply.cfg` sets `PureClears = TRUE`, `GuardStops = TRUE`, `StartShell = FALSE`, `KeepLocal = TRUE` and `RestoreProbe = TRUE`.
The Temporal Logic of Actions checker accepts that config.
The broken Lean files keep the original theorem and change the model.
The broken Temporal Logic of Actions configs violate one property each.
`TypeOK` says each variable stores a value of its type.
`formal/EnvApply-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config.
`formal/ComparatorChallenges/EnvApplyModel.lean` defines `Env`, `start`, `purge`, `prelude`, `assignLocal` and `probe`.
`formal/ComparatorChallenges/EnvApply.lean` imports that vocabulary and verifies the same theorems for Comparator.

`formal/DevLock.lean` and `formal/DevLock.tla` cover `staticCache`, `staticProbe`, `staticExport` and `lockedBody` in `src/envapply.zig`.
`cache_refusal_skips_assign` says a refused static cache leaves the dev assignments unset.
`cpu_mismatch_skips_lock` says a lock whose CPU target differs loads none of the lock's modules.
`version_mismatch_skips_lock` says a lock whose recorded EESSI version differs loads none of the lock's modules.
`probe_failure_restores` says a failed static probe restores the earlier environment and leaves the static flags unset.
`match_loads_lock` says a matching lock loads the named modules.
`apply_starts_no_shell` says those steps start no shell.
The Temporal Logic of Actions model `formal/DevLock.tla` covers the same order.
`CacheRefusalSkipsAssign` says a refused cache finishes with no dev assignment.
`CpuMismatchSkipsLock` says a CPU mismatch leaves the lock unloaded.
`VersionMismatchSkipsLock` says a version mismatch leaves the lock unloaded.
`ProbeFailureRestores` says a failed probe restores the earlier environment and skips the static export.
`MatchLoadsLock` says a matching lock finishes loaded.
`NoShell` says the shell flag stays false.
`Init` picks `cacheOk`, `cpuMatches`, `versionMatches` and `probeOk` from `BOOLEAN`.
Every action keeps those four inputs unchanged.
`TypeOK` covers those four inputs.
The DevLock configs leave those four inputs to `Init`.
The checker then covers every refused cache, CPU mismatch, version mismatch and failed probe.
`formal/DevLock.cfg` sets `HonourCache`, `HonourCpu`, `HonourVersion`, `RestoreProbe` and `LoadLock` to `TRUE`, and `StartShell` to `FALSE`.
The Temporal Logic of Actions checker accepts that config with 66 states generated and 50 distinct states.
The broken Lean files keep the original theorem and change the model.
The broken Temporal Logic of Actions configs violate one property each.
`TypeOK` says each variable stores a value of its type.
`formal/DevLock-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config.
`formal/ComparatorChallenges/DevLockModel.lean` defines `Dev`, `start`, `cache`, `afterCache`, `lockStep` and `probe`.
`formal/ComparatorChallenges/DevLock.lean` imports that vocabulary and verifies the same theorems for Comparator.

`formal/StaticProbe.lean` and `formal/StaticProbe.tla` cover `staticProbe` in `src/envapply.zig`.
`static_probe_runs_a_relative_compiler` says a static dev apply starts the absolute path of a gcc named by a relative PATH entry.
`RelativeCompilerRuns` says a finished probe has status 0.
`formal/StaticProbe.cfg` sets `Resolves` to `TRUE`.
The Temporal Logic of Actions checker accepts that config.
`formal/StaticProbe-broken.lean` keeps that theorem word for word and leaves the relative compiler unresolved.
`formal/StaticProbe-broken.cfg` sets `Resolves` to `FALSE` and violates `RelativeCompilerRuns`.
`TypeOK` says each variable stores a value of its type.
`formal/StaticProbe-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config.
`formal/ComparatorChallenges/StaticProbeModel.lean` defines `Entry` and `probeStatus`.
`formal/ComparatorChallenges/StaticProbe.lean` imports that vocabulary and verifies the same theorems for Comparator.

`formal/VmGuest.lean` and `formal/VmGuest.tla` cover `verify`, `cpuView` and `run` in `src/vmguest.zig`.
They also cover `enterGuestRoot`, `inNamespaceRoot` and `childEnter` in `tests/cli/vm_guest.zig` and `skipOrFail` in `tests/cli/harness.zig`.
`guest_starts_no_shell` says the guest setup starts no shell.
`refusal_skips_command` says a refused guest skips COMMAND.
`user_command_keeps_argv` says COMMAND keeps the argv the caller gave.
`archdetect_stays_external` says the archdetect script of the European Environment for Scientific Software Installations (EESSI) stays an external file.
`verified_command_runs` says a guest whose CPU view names the target runs COMMAND.
`command_keeps_forwarded_env` says COMMAND keeps the PATH and EESSI_SOFTWARE_SUBDIR of the job document after the CPU check rewrites its own.
`command_keeps_forwarded_gcc` says COMMAND keeps the forwarded EBVM_GCC_BIN after the CPU check replaces its own.
`guest_root_needs_no_host_cvmfs` says the guest root of the verified guest tests shows /cvmfs when the host has no /cvmfs.
`guest_root_leaves_host_cvmfs` says that guest root shows the fixture /cvmfs while the host /cvmfs flag stays false.
`refused_user_namespace_skips` says a refused user namespace skips the test when EB_LOCAL_REQUIRE_TOOLS is not 1.
`refused_private_mount_skips` says a refused recursive private mount of / skips the test when EB_LOCAL_REQUIRE_TOOLS is not 1.
`required_tools_fail_refused_user_namespace` says a refused user namespace fails the test when EB_LOCAL_REQUIRE_TOOLS is 1.
`required_tools_fail_refused_private_mount` says a refused recursive private mount of / fails the test when EB_LOCAL_REQUIRE_TOOLS is 1.
`verified_reads_job_cpu_view` says a verified guest read /proc/cpuinfo through a program on the job PATH.
`command_gets_working_directory` says COMMAND receives `PWD` naming the working directory.
The Temporal Logic of Actions model `formal/VmGuest.tla` covers those same steps.
`NoShell` says the guest setup leaves the shell flag false.
`RefusalSkipsCommand` says a refused guest skips COMMAND.
`UserCommandKeepsArgv` says COMMAND keeps its argv.
`ArchdetectStaysExternal` says that archdetect script stays external.
`VerifiedCommandRuns` says a verified guest runs COMMAND.
`CommandKeepsForwardedEnv` says COMMAND keeps the environment of the job document.
`GuestRootShowsCvmfs` says the guest root shows /cvmfs.
`CommandKeepsForwardedGcc` says COMMAND keeps the forwarded gcc bin.
`GuestRootLeavesHost` says the guest root leaves the host /cvmfs flag false.
`RefusedNamespaceSkips` says a refused user namespace or recursive private mount of / skips the test when EB_LOCAL_REQUIRE_TOOLS is not 1.
`RequiredToolsFailRefusal` says a refused user namespace or recursive private mount of / fails the test when EB_LOCAL_REQUIRE_TOOLS is 1.
`VerifiedReadsJobView` says a verified guest read /proc/cpuinfo through a program on the job PATH.
`CommandGetsWorkingDirectory` says a COMMAND that ran receives `PWD` naming the working directory.
`formal/VmGuest.cfg` sets `StartShell = FALSE`, `RefusalStops = TRUE`, `KeepArgv = TRUE`, `ExternalArch = TRUE`, `VerifiedRuns = TRUE`, `KeepEnv = TRUE`, `RootCvmfs = TRUE`, `KeepGcc = TRUE`, `SkipRefusal = TRUE`, `RequireFails = TRUE`, `JobView = TRUE`, `HostMount = FALSE`, `SetPwd = TRUE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config.
The broken Lean files keep the original theorem and change the model.
The broken Temporal Logic of Actions configs violate one property each.
`formal/VmGuest-broken-gcc.cfg` sets `KeepGcc = FALSE`.
The model checker reports a violation of `CommandKeepsForwardedGcc`.
`formal/VmGuest-broken-host.cfg` sets `HostMount = TRUE`.
The model checker reports a violation of `GuestRootLeavesHost`.
`formal/VmGuest-broken-gcc.lean` keeps `command_keeps_forwarded_gcc` and copies the check's gcc bin onto COMMAND.
Lean rejects that model.
`formal/VmGuest-broken-host.lean` keeps `guest_root_leaves_host_cvmfs` and sets the host /cvmfs flag while entering the root.
Lean rejects that model.
`formal/VmGuest-broken-skip.cfg` sets `SkipRefusal = FALSE`.
The model checker reports a violation of `RefusedNamespaceSkips`.
`formal/VmGuest-broken-require.cfg` sets `RequireFails = FALSE`.
The model checker reports a violation of `RequiredToolsFailRefusal`.
`formal/VmGuest-broken-skip.lean` keeps `refused_user_namespace_skips` and `refused_private_mount_skips` and makes `skipOrFail` return failed when EB_LOCAL_REQUIRE_TOOLS is not 1.
Lean rejects that model.
`formal/VmGuest-broken-require.lean` keeps `required_tools_fail_refused_user_namespace` and `required_tools_fail_refused_private_mount` and makes `skipOrFail` return skipped when EB_LOCAL_REQUIRE_TOOLS is 1.
Lean rejects that model.
`formal/VmGuest-broken-view.cfg` sets `JobView = FALSE`.
The model checker reports a violation of `VerifiedReadsJobView`.
`formal/VmGuest-broken-view.lean` keeps `verified_reads_job_cpu_view` and makes the check read the host /proc/cpuinfo.
Lean rejects that model.
`formal/VmGuest-broken-pwd.cfg` sets `SetPwd = FALSE`.
The model checker reports a violation of `CommandGetsWorkingDirectory`.
`formal/VmGuest-broken-pwd.lean` keeps `command_gets_working_directory` and leaves `PWD` unset.
Lean rejects that model.
`TypeOK` says each variable stores a value of its type.
`formal/VmGuest-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config.
`formal/ComparatorChallenges/VmGuestModel.lean` defines `Guest`, `start`, `check`, `launch`, `guest`, `GuestRoot`, `bareHost`, `enterGuestRoot`, `Outcome`, `skipOrFail` and `inNamespaceRoot`.
`formal/ComparatorChallenges/VmGuest.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/SiteShim.lean` and `formal/SiteShim.tla` cover `main`, `underRepo` and `failStatus` in `src/site.zig`.
They also cover `setting` in `src/site_jobs.zig`.
They also cover `keptHwcap` and `releasePrepare` in `src/site_tools.zig` and `delegate` in the site shims.
`shim_keeps_argv` says a site shim hands the Zig program the argv it received.
`shim_runs_zig` says a site shim execs the Zig program.
`missing_binary_has_no_bash_fallback` says a site shim exits 127 when no Zig program is found.
`setting_strips_quotes` says the setting parser drops one quote on each side of a value.
`under_repo_needs_slash` says a path lies under the EESSI repository only when a slash follows the repository.
`failure_tally_exits_nonzero` says a failed check makes the exit status 1.
`release_refuses_same_version` says release preparation refuses the version the tree already names.
`mask_keeps_only_profile_bits` says the masked hwcap word keeps only bits of the profile.
`scratch_removed_on_exit` says the site tool removes its scratch directory when it ends.
The Temporal Logic of Actions model `formal/SiteShim.tla` covers those same steps.
`ShimKeepsArgv` says the delegated argv is the caller's.
`ShimRunsZig` says a running site tool is the Zig program.
`MissingHasNoFallback` says a missing Zig program exits 127.
`SettingStripsQuotes` says the setting parser strips quotes.
`UnderRepoNeedsSlash` says repository membership needs a slash.
`FailureTallyExitsNonzero` says a failed check exits 1.
`ReleaseRefusesSameVersion` says the same release version is refused.
`MaskKeepsOnlyProfileBits` says the mask keeps only the profile bits.
`ScratchRemovedOnExit` says the scratch directory is gone at the end.
`formal/SiteShim.cfg` sets `KeepArgv = TRUE`, `ZigTarget = TRUE`, `NoFallback = TRUE`, `StripQuotes = TRUE`, `NeedSlash = TRUE`, `FailExits = TRUE`, `RefuseSame = TRUE`, `MaskBits = TRUE`, `ClearScratch = TRUE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config.
The broken Lean files keep the original theorem and change the model.
The broken Temporal Logic of Actions configs violate one property each.
`formal/SiteShim-broken-argv.cfg` sets `KeepArgv = FALSE`.
The model checker reports a violation of `ShimKeepsArgv`.
`formal/SiteShim-broken-zig.cfg` sets `ZigTarget = FALSE`.
The model checker reports a violation of `ShimRunsZig`.
`formal/SiteShim-broken-fallback.cfg` sets `NoFallback = FALSE`.
The model checker reports a violation of `MissingHasNoFallback`.
`formal/SiteShim-broken-setting.cfg` sets `StripQuotes = FALSE`.
The model checker reports a violation of `SettingStripsQuotes`.
`formal/SiteShim-broken-repo.cfg` sets `NeedSlash = FALSE`.
The model checker reports a violation of `UnderRepoNeedsSlash`.
`formal/SiteShim-broken-tally.cfg` sets `FailExits = FALSE`.
The model checker reports a violation of `FailureTallyExitsNonzero`.
`formal/SiteShim-broken-release.cfg` sets `RefuseSame = FALSE`.
The model checker reports a violation of `ReleaseRefusesSameVersion`.
`formal/SiteShim-broken-mask.cfg` sets `MaskBits = FALSE`.
The model checker reports a violation of `MaskKeepsOnlyProfileBits`.
`formal/SiteShim-broken-scratch.cfg` sets `ClearScratch = FALSE`.
The model checker reports a violation of `ScratchRemovedOnExit`.
`formal/SiteShim-broken-argv.lean` keeps `shim_keeps_argv` and drops the first argument.
Lean rejects that model.
`formal/SiteShim-broken-zig.lean` keeps `shim_runs_zig` and makes the shim run Bash.
Lean rejects that model.
`formal/SiteShim-broken-fallback.lean` keeps `missing_binary_has_no_bash_fallback` and falls back to Bash.
Lean rejects that model.
`formal/SiteShim-broken-setting.lean` keeps `setting_strips_quotes` and leaves the quotes.
Lean rejects that model.
`formal/SiteShim-broken-repo.lean` keeps `under_repo_needs_slash` and accepts any prefix.
Lean rejects that model.
`formal/SiteShim-broken-tally.lean` keeps `failure_tally_exits_nonzero` and exits 0 after a failure.
Lean rejects that model.
`formal/SiteShim-broken-release.lean` keeps `release_refuses_same_version` and accepts the same version.
Lean rejects that model.
`formal/SiteShim-broken-mask.lean` keeps `mask_keeps_only_profile_bits` and joins the host and profile bits.
Lean rejects that model.
`formal/SiteShim-broken-scratch.lean` keeps `scratch_removed_on_exit` and leaves the scratch directory.
Lean rejects that model.
`TypeOK` says each variable stores a value of its type.
`formal/SiteShim-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config.
`formal/ComparatorChallenges/SiteShimModel.lean` defines `Target`, `Shim`, `delegate`, `isQuote`, `stripLead`, `stripTrail`, `setting`, `underRepo`, `failStatus`, `releaseAccepted`, `keptHwcap`, `Run` and `finish`.
`formal/ComparatorChallenges/SiteShim.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/SiteBytes.lean` and `formal/SiteBytes.tla` cover the fixtures in `src/site_fixtures.zig`.
They also cover `sMountrepo` in `src/site_dev.zig` and `pigzThroughModule` in `src/site_jobs.zig`.
`fixture_keeps_heredoc_newline` says a fixture is the bytes of its here-document, including the newline after the last line.
`mountrepo_status_is_grep` says the mountrepo task takes the status of grep.
`failed_lookup_replaces_pigz_path` says a finished lookup replaces pigz-path, including a lookup that fails.
`early_pigz_failure_keeps_path` says a failure before `command -v` leaves pigz-path as it was.
The Temporal Logic of Actions model `formal/SiteBytes.tla` covers those same steps.
`FixtureKeepsNewline` says a written fixture ends with a newline.
`MountrepoFollowsGrep` says the mountrepo status is the grep status.
`FailedLookupReplacesPigzPath` says a failed lookup empties pigz-path.
`EarlyPigzFailureKeepsPath` says an earlier failure keeps the older pigz-path.
`formal/SiteBytes.cfg` sets `KeepNewline = TRUE`, `GrepDecides = TRUE`, `ReplaceLookup = TRUE`, `KeepEarly = TRUE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config.
The broken Lean files keep the original theorem and change the model.
The broken Temporal Logic of Actions configs violate one property each.
`formal/SiteBytes-broken-fixture.cfg` sets `KeepNewline = FALSE`.
The model checker reports a violation of `FixtureKeepsNewline`.
`formal/SiteBytes-broken-mountrepo.cfg` sets `GrepDecides = FALSE`.
The model checker reports a violation of `MountrepoFollowsGrep`.
`formal/SiteBytes-broken-pigz.cfg` sets `ReplaceLookup = FALSE`.
The model checker reports a violation of `FailedLookupReplacesPigzPath`.
`formal/SiteBytes-broken-early.cfg` sets `KeepEarly = FALSE`.
The model checker reports a violation of `EarlyPigzFailureKeepsPath`.
`formal/SiteBytes-broken-fixture.lean` keeps `fixture_keeps_heredoc_newline` and drops the final newline.
Lean rejects that model.
`formal/SiteBytes-broken-mountrepo.lean` keeps `mountrepo_status_is_grep` and returns the doctor status.
Lean rejects that model.
`formal/SiteBytes-broken-pigz.lean` keeps `failed_lookup_replaces_pigz_path` and leaves the older pigz-path.
Lean rejects that model.
`formal/SiteBytes-broken-early.lean` keeps `early_pigz_failure_keeps_path` and rewrites pigz-path after an earlier failure.
Lean rejects that model.
`TypeOK` says each variable stores a value of its type.
`formal/SiteBytes-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config.
`formal/ComparatorChallenges/SiteBytesModel.lean` defines `newline`, `multiline`, `heredoc`, `fixture`, `mountrepoStatus`, `Lookup`, `lookupBytes` and `pigzPath`.
`formal/ComparatorChallenges/SiteBytes.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/ReleaseHook.lean` and `formal/ReleaseHook.tla` cover `tools/release-prepare`.
`release_hook_runs_this_tree` says a successful build of this tree is the binary the release hook runs.
That applies to every earlier binary and to another `eb-local` on `PATH`.
`release_hook_stops_without_build` says the release hook stops when `zig` is absent or the build fails.
The Temporal Logic of Actions model `formal/ReleaseHook.tla` covers those same steps.
`ReleaseHookRunsThisTree` says a finished hook after a successful build runs this tree's binary.
`ReleaseHookStopsWithoutBuild` says a finished hook without a successful build stops.
`formal/ReleaseHook.cfg` sets `Rebuild = TRUE`, `StopFailed = TRUE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config with 72 states generated and 48 distinct states.
`formal/ReleaseHook-broken-tree.cfg` sets `Rebuild = FALSE`.
The model checker reports a violation of `ReleaseHookRunsThisTree`.
`formal/ReleaseHook-broken-stop.cfg` sets `StopFailed = FALSE`.
The model checker reports a violation of `ReleaseHookStopsWithoutBuild`.
`formal/ReleaseHook-broken-tree.lean` keeps `release_hook_runs_this_tree` and runs a stale or `PATH` binary.
Lean rejects that model.
`formal/ReleaseHook-broken-stop.lean` keeps `release_hook_stops_without_build` and runs the binary after a failed build.
Lean rejects that model.
`TypeOK` says each variable stores a value of its type.
`formal/ReleaseHook-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config.
`formal/ComparatorChallenges/ReleaseHookModel.lean` defines `Binary`, `Outcome` and `releaseHook`.
`formal/ComparatorChallenges/ReleaseHook.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.

`formal/ShimPath.lean` and `formal/ShimPath.tla` cover the `case $0` lookup in the eleven POSIX shims.
The Lean 4 model reads `$0` as a list of characters.
The model computes the shim path from that list, the current-directory entries and the PATH directories.
`bare_name_in_cwd_resolves_here` says every name without a slash present in the current directory resolves to `./` followed by that name.
`slashed_arg0_is_kept` says every `$0` that contains a slash is the result.
`bare_name_absent_uses_path` says every name without a slash that is absent from the current directory resolves to the PATH lookup.
The Temporal Logic of Actions model `formal/ShimPath.tla` enumerates `$0` strings of up to two characters.
Those characters are `a`, `b`, `/`, `.` and `-`.
The model also enumerates the subsets of four current-directory names and two PATH directories.
One of those names is `-a`, so the three invariants are checked on a bare name that starts with a dash.
`BareNameInCwdResolvesHere` says a finished lookup of a bare name in the current directory gives `./` followed by that name.
`SlashedArg0IsKept` says a finished lookup of a slashed `$0` gives that `$0`.
`BareNameAbsentUsesPath` says a finished lookup of a bare name absent from the current directory gives the PATH lookup.
`formal/ShimPath.cfg` sets `CwdFirst = TRUE`, `KeepSlash = TRUE`, `UsePath = TRUE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config with 95232 states generated and 63488 distinct states.
`formal/ShimPath-broken-cwd.cfg` sets `CwdFirst = FALSE`.
The model checker reports a violation of `BareNameInCwdResolvesHere` after 35905 states generated and 35905 distinct states.
`formal/ShimPath-broken-slash.cfg` sets `KeepSlash = FALSE`.
The model checker reports a violation of `SlashedArg0IsKept` after 33793 states generated and 33793 distinct states.
`formal/ShimPath-broken-path.cfg` sets `UsePath = FALSE`.
The model checker reports a violation of `BareNameAbsentUsesPath` after 31745 states generated and 31745 distinct states.
`formal/ShimPath-broken-cwd.lean` keeps `bare_name_in_cwd_resolves_here` and searches only PATH for a bare name.
Lean rejects that model.
`formal/ShimPath-broken-slash.lean` keeps `slashed_arg0_is_kept` and prefixes `./` to a slashed `$0`.
Lean rejects that model.
`formal/ShimPath-broken-path.lean` keeps `bare_name_absent_uses_path` and prefixes `./` to a bare name absent from the current directory.
Lean rejects that model.
`TypeOK` says each variable stores a value of its type.
`formal/ShimPath-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config after 31745 states generated and 31745 distinct states.
`formal/ComparatorChallenges/ShimPathModel.lean` defines `dotSlash`, `hasSlash`, `PathDir`, `joinDir`, `pathLookup` and `shimPath`.
`formal/ComparatorChallenges/ShimPath.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.
`tests/cli/site_shim_cwd.zig` replays the three Lean 4 cases on all eleven shims.
The same file runs a bare name that starts with a dash from its own directory and from PATH, and a broken symlink of the shim's name in the current directory, under `/bin/sh` and `/bin/bash`.
`tests/cli/release_hook.zig` runs `tools/release-prepare` as `sh release-prepare` from `tools/` and checks that the hook builds this tree.

`formal/MaskLookup.lean` and `formal/MaskLookup.tla` cover the binary lookup of `tools/mask/check_arm_mask.sh`.
`maskBinary` chooses `zig-out/bin/eb-local`, then `EB_LOCAL_SITE_BIN`, then `EB_LOCAL_BIN`, then an executable first argument whose basename is `eb-local`, then an `eb-local` on PATH.
`mask_argument_follows_site_binaries` says that order applies to every combination of present candidates and that the chosen binary receives the shim's arguments.
`formal/MaskLookup-broken-order.lean` keeps `mask_argument_follows_site_binaries` and reads the first argument before `EB_LOCAL_SITE_BIN` and `EB_LOCAL_BIN`.
Lean rejects that model.
The Temporal Logic of Actions model enumerates the 32 combinations of the five candidates and three argument lists.
`MaskArgumentFollowsSiteBinaries` says a finished lookup follows that order.
`MaskForwardsArguments` says a finished lookup forwards the shim's arguments.
`formal/MaskLookup.cfg` sets `ArgBeforeEnv = FALSE`, `DropArgs = FALSE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config with 288 states generated and 192 distinct states.
`formal/MaskLookup-broken-order.cfg` sets `ArgBeforeEnv = TRUE`.
The model checker reports a violation of `MaskArgumentFollowsSiteBinaries` after 115 states generated and 115 distinct states.
`formal/MaskLookup-broken-args.cfg` sets `DropArgs = TRUE`.
The model checker reports a violation of `MaskForwardsArguments` after 98 states generated and 98 distinct states.
`formal/MaskLookup-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config after 97 states generated and 97 distinct states.
`formal/ComparatorChallenges/MaskLookupModel.lean` defines `Source`, `Run` and `maskBinary`.
`formal/ComparatorChallenges/MaskLookup.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.
`tests/cli/site_shim_cwd.zig` runs the mask shim under `/bin/sh` and `/bin/bash` in five lookup orders.

The env undo tests in `tests/cli/env_undo.zig` run the installed binary under `/bin/bash` for `env --record` and `env --undo`.
`formal/EnvUndo.lean` and `formal/EnvUndo.tla` cover `decide` and `record` in `src/envundo.zig` and `cmdEnvUndo` in `src/main.zig`.
`undo_restores_unchanged` says a name whose current value still equals the applied value gets its original value back.
`undo_keeps_later_change` says a name changed afterwards keeps its current value.
`undo_reports_later_change` says that name is reported.
`undo_is_idempotent` says undoing the result of an undo leaves that result.
`formal/EnvUndo.cfg` satisfies `TypeOK`, `RestoresUnchanged`, `KeepsLaterChange` and `ReportsLaterChange`.
Each `formal/EnvUndo-broken-*.cfg` breaks one of those invariants.
Each `formal/EnvUndo-broken-*.lean` changes the model and keeps the theorems.

`formal/DevLang.lean` and `formal/DevLang.tla` cover `langGuards`, `scrubDev`, `writeCabal` and `cabalConfig` in `src/envapply.zig`.
The theorems say an unset guard is filled, a user's value stays, the node-gyp directory needs a loaded Node.js module, the cabal config is written only for a loaded Glasgow Haskell Compiler (GHC) module with `CABAL_CONFIG` unset, and foreign prefixes are scrubbed only when `build.clear_foreign_prefixes` is on.
`cabal_ghc_options_in_section` says the written cabal configuration places `ghc-options` inside `program-default-options`.
`formal/DevLang.cfg` satisfies `TypeOK` and the nine invariants beside it.
`CabalGhcOptionsInSection` says a written cabal configuration places `ghc-options` inside `program-default-options`.
Each `formal/DevLang-broken-*.cfg` breaks one of those invariants.
Each `formal/DevLang-broken-*.lean` changes the model and keeps the theorems.

`formal/ComparatorChallenges/EnvUndoModel.lean` defines the vocabulary for these theorems.
`formal/ComparatorChallenges/` states each of these theorems again.
`formal/comparator_check.zig` checks every `formal/ComparatorChallenges/*.json`.
`zig build comparator` checks the solutions against those statements.

`formal/LookupPath.lean` and `formal/LookupPath.tla` cover the PATH that `a failed command -v still replaces pigz-path` in `src/site_jobs.zig` gives to `command -v pigz`.
`isolatedPath` contains the test bin and a private tools directory.
`failed_lookup_stays_failed` says that a lookup of pigz fails when neither directory contains pigz.
`bin_pigz_is_found` says that a pigz in the test bin is the one the lookup finds.
`formal/LookupPath-broken-host.lean` keeps the theorems and appends a host directory that contains pigz to `isolatedPath`.
`decide` rejects `failed_lookup_stays_failed`.
`formal/LookupPath-broken-bin.lean` keeps the theorems and drops the test bin from `isolatedPath`.
`decide` rejects `bin_pigz_is_found`.
`formal/ComparatorChallenges/LookupPathModel.lean` defines `lookup` and `isolatedPath`.
`formal/ComparatorChallenges/LookupPath.lean` imports that vocabulary and states the same theorems for Comparator.
`formal/comparator_check.zig` checks every `formal/ComparatorChallenges/*.json`.
The Temporal Logic of Actions model enumerates the test bin over the subsets of pigz and guard and the tools directory over the subsets of bash, env and chmod.
`FailedLookupStaysFailed` says a finished lookup fails when neither directory contains pigz.
`BinPigzIsFound` says a finished lookup finds a pigz in the test bin.
`failed_guard_lookup_stays_failed` says a lookup of eessi-arch-guard fails when the test bin and the tools directory hold no eessi-arch-guard.
`bin_guard_is_found` says an eessi-arch-guard in the test bin is the one the lookup finds.
`FailedGuardLookupStaysFailed` says a finished lookup of eessi-arch-guard fails when neither directory contains it.
`BinGuardIsFound` says a finished lookup returns the bin id when the bin contains eessi-arch-guard.
`formal/LookupPath-broken-guard.lean` appends a host directory that contains eessi-arch-guard, and `decide` rejects `failed_guard_lookup_stays_failed`.
`formal/LookupPath-broken-guard-bin.lean` skips every directory when the command is eessi-arch-guard, and `decide` rejects `bin_guard_is_found`.
`formal/LookupPath.cfg` sets `AppendHost = FALSE`, `AppendGuard = FALSE`, `DropBin = FALSE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config with 96 states generated and 64 distinct states.
`formal/LookupPath-broken-host.cfg` sets `AppendHost = TRUE`.
The model checker reports a violation of `FailedLookupStaysFailed` after 33 states generated and 33 distinct states.
`formal/LookupPath-broken-bin.cfg` sets `DropBin = TRUE`.
The model checker reports a violation of `BinPigzIsFound` after 41 states generated and 41 distinct states.
`formal/LookupPath-broken-guard.cfg` sets `AppendGuard = TRUE`.
The model checker reports a violation of `FailedGuardLookupStaysFailed` after 33 states generated and 33 distinct states.
`formal/LookupPath-broken-guard-bin.cfg` sets `DropBin = TRUE`.
The model checker reports a violation of `BinGuardIsFound` after 49 states generated and 49 distinct states.
`formal/LookupPath-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config after 33 states generated and 33 distinct states.

`formal/SessionEnv.lean` and `formal/SessionEnv.tla` cover `__site_env` in `session_driver` of `src/site.zig`.
`sessionEnv` returns the env path recorded when the session starts, whether or not the current PATH contains env.
`session_env_survives_narrowed_path` says that a PATH without env still leaves the recorded env path.
`session_env_keeps_recorded` says that the session dumps through that recorded path for either PATH.
`formal/SessionEnv-broken-narrowed.lean` keeps the theorems and returns no path when PATH lacks env.
`decide` rejects `session_env_survives_narrowed_path` because `sessionEnv 7 false = some 7` is false.
`rfl` rejects `session_env_keeps_recorded` in that file: env still on PATH returns the recorded path, and the statement covers both values of PATH.
`formal/SessionEnv-broken-recorded.lean` keeps the theorems and returns a path other than the recorded one.
`decide` rejects `session_env_survives_narrowed_path` and `session_env_keeps_recorded`.
`formal/ComparatorChallenges/SessionEnvModel.lean` defines `sessionEnv`.
`formal/ComparatorChallenges/SessionEnv.lean` imports that vocabulary and states the same theorems for Comparator.
`SessionEnv.cfg` sets `ForgetEnv = FALSE`, `ShiftEnv = FALSE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config with 21 states generated and 15 distinct states.
`SessionEnvSurvivesNarrowedPath` says a finished dump uses the recorded env path when PATH lacks env.
`SessionEnvKeepsRecorded` says a finished dump uses the recorded env path.
`formal/SessionEnv-broken-narrowed.cfg` sets `ForgetEnv = TRUE`.
The model checker reports a violation of `SessionEnvSurvivesNarrowedPath` after 10 states generated and 10 distinct states.
`formal/SessionEnv-broken-recorded.cfg` sets `ShiftEnv = TRUE`.
The model checker reports a violation of `SessionEnvKeepsRecorded` after 10 states generated and 10 distinct states.
`formal/SessionEnv-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config after 10 states generated and 10 distinct states.

`formal/Readiness.lean` and `formal/Readiness.tla` cover `src/readiness.zig`.
`formal/ComparatorChallenges/Model.lean` defines `unescape`, `under`, `pick`, `isCvmfs`, `precedenceStatus` and `emptyStatus`.
It also defines `splitSlash`, `pathComps`, `pathAbs`, `canonicalSpelling`, `commonSpelling` and `commonUnder`.
`octal_escape_decodes` says a three-digit octal escape decodes, including `\400`, and a non-octal escape stays.
`under_stops_at_component_boundary` says a path is under a root when the root's components begin the path.
`two_slash_root_stays_open` says a root spelled `//a` covers neither `//a/b` nor `//a`.
The same theorem says the root `/a` covers `//a/b` and `/a/b`.
`commonUnder` of `/ab` under `/a` is false.
`later_equal_mount_wins` says a later mount of the same depth replaces an earlier one and a shallower mount does not.
`fuse_cvmfs_is_cvmfs` says `cvmfs`, `fuse.cvmfs` and `fuse` with a cvmfs source count as CVMFS.
`local_before_upstream_passes` says local modules before upstream modules exit 0, upstream modules first exit 1, and a missing local module directory exits 1.
`empty_option_exits_two` says an empty `--repo` or `--prefix` exits 2.
Each of the six broken Readiness Lean 4 files keeps those theorems and changes one definition.
`formal/Cover-broken-slash.lean` keeps `two_slash_root_stays_open` and replaces `commonUnder` with a byte prefix.
`formal/ComparatorChallenges/Readiness.lean` verifies the seven theorems, and `formal/ComparatorChallenges/Readiness.json` pairs that challenge with `Readiness`.
The Temporal Logic of Actions checker accepts `formal/Readiness.cfg` with 2211840 states generated and 1474560 distinct states.
`formal/Readiness-broken-octal.cfg` violates `OctalEscapeDecodes` after 1179649 states generated and 1179649 distinct states.
`formal/Readiness-broken-under.cfg` violates `UnderStopsAtBoundary` after 746497 states generated and 746497 distinct states.
`formal/Readiness-broken-mount.cfg` violates `LaterEqualMountWins` after 738433 states generated and 738433 distinct states.
`formal/Readiness-broken-fuse.cfg` violates `FuseCvmfsRecognized` after 737569 states generated and 737569 distinct states.
`formal/Readiness-broken-order.cfg` violates `LocalFirstPasses` after 737301 states generated and 737301 distinct states.
`formal/Readiness-broken-empty.cfg` violates `EmptyOptionRefused` after 737282 states generated and 737282 distinct states.
`formal/Readiness-broken-type.cfg` violates `TypeOK` after 737281 states generated and 737281 distinct states.

`formal/Cover.tla` computes the spelling that CPython `os.path.commonpath` returns.
`TwoSlashRootStaysOpen` says `covers` is true exactly when that spelling equals the root.
`formal/Cover.cfg` sets `AcceptRawTwo = FALSE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts `formal/Cover.cfg` with 243 states generated and 162 distinct states.
`formal/Cover-broken-slash.cfg` sets `AcceptRawTwo = TRUE` and violates `TwoSlashRootStaysOpen` after 102 states generated and 102 distinct states.
`formal/Cover-broken-type.cfg` sets `LoseType = TRUE` and violates `TypeOK` after 82 states generated and 82 distinct states.

`formal/RealPath.lean` and `formal/RealPath.tla` cover the unresolved remainder of a symlink loop in `realPath`.
`loop_remainder_stays_lexical` says the remainder `.up, .link` normalizes to `.link`, an empty remainder stays `.loop`, and a sole `.up` normalizes to the empty path.
`formal/RealPath-broken-loop.lean` keeps that theorem and follows a final `.link` to `.dir`.
Lean rejects that model.
`LoopRemainderStaysLexical` says a finished resolution equals that lexical remainder.
`formal/RealPath.cfg` sets `FollowAfterLoop = FALSE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config with 21 states generated and 14 distinct states.
`formal/RealPath-broken-loop.cfg` sets `FollowAfterLoop = TRUE`.
The model checker reports a violation of `LoopRemainderStaysLexical` after 11 states generated and 11 distinct states.
`formal/RealPath-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The model checker violates `TypeOK` on that config after 8 states generated and 8 distinct states.

`formal/ComparatorChallenges/RealPathModel.lean` defines `Step`, `push`, `norm`, `loopRemainder`, `Climb`, `climbStep`, `climb`, `CwdReply`, `CwdSource` and `cwdSource`.
`formal/RealPath.lean` and `formal/ComparatorChallenges/RealPath.lean` import that model.
`formal/ComparatorChallenges/RealPath.lean` verifies `loop_remainder_stays_lexical`, `parent_steps_keep_their_count` and `long_directory_is_rebuilt`.
`formal/ComparatorChallenges/RealPath.json` names challenge_module ComparatorChallenges.RealPath and solution_module RealPath.
`parent_steps_keep_their_count` says two and three parent steps from an empty relative path stay two and three parent steps, and that one directory followed by three parent steps leaves two.
`formal/RealPath-broken-climb.lean` keeps that theorem and adds a second parent step when the relative path already ends in one.
`long_directory_is_rebuilt` says a working directory the getcwd syscall rejects as too long is rebuilt, and a directory that fits comes from that syscall.
`formal/RealPath-broken-cwd.lean` keeps that theorem and answers the root for a directory that is too long.
`formal/Climb.tla` walks relative parent steps and chooses the source of the working directory.
`TypeOK`, `ParentStepsKeepCount` and `LongDirectoryIsRebuilt` hold on `formal/Climb.cfg`.
The Temporal Logic of Actions checker accepts that config with 81 states generated and 54 distinct states.
`formal/Climb-broken-climb.cfg` sets `ExtraParent = TRUE` and violates `ParentStepsKeepCount` after 37 states generated and 37 distinct states.
`formal/Climb-broken-cwd.cfg` sets `RootWhenLong = TRUE` and violates `LongDirectoryIsRebuilt` after 29 states generated and 29 distinct states.
`formal/Climb-broken-type.cfg` sets `LoseType = TRUE` and violates `TypeOK` after 28 states generated and 28 distinct states.

`formal/OptionDigits.lean` and `formal/OptionDigits.tla` cover `isNegativeNumber` and `columnCount`.
They also cover the `zig build fuzz` artifact.
`unicode_negative_number_is_value` says a Unicode decimal digit after a minus sign forms a negative number.
`single_underscore_separates_columns` says one `_` between digits is read.
A doubled, leading or trailing `_` is refused.
`columns_overflow_saturates` says a value past the cap saturates at the cap.
`fuzz_artifact_keeps_coverage` says the fuzz artifact is unstripped and compiled with LLVM.
`formal/OptionDigits-broken-unicode.lean` refuses Unicode digits.
`formal/OptionDigits-broken-underscore.lean` refuses every `_`.
`formal/OptionDigits-broken-overflow.lean` turns an overflow into 0.
`formal/OptionDigits-broken-fuzz.lean` strips the fuzz artifact.
`formal/ComparatorChallenges/OptionDigits.lean` verifies the four theorems.
The Temporal Logic of Actions checker accepts `formal/OptionDigits.cfg` with 93720 states generated and 62480 distinct states.
`formal/OptionDigits-broken-unicode.cfg` violates `UnicodeNegativeIsValue` after 32803 states generated and 32803 distinct states.
`formal/OptionDigits-broken-underscore.cfg` violates `SingleUnderscoreSeparates` after 31343 states generated and 31343 distinct states.
`formal/OptionDigits-broken-overflow.cfg` violates `OverflowSaturates` after 31334 states generated and 31334 distinct states.
`formal/OptionDigits-broken-fuzz.cfg` violates `FuzzArtifactKeepsCoverage` after 31241 states generated and 31241 distinct states.
`formal/OptionDigits-broken-type.cfg` violates `TypeOK` after 31241 states generated and 31241 distinct states.

`formal/CwdName.lean` and `formal/CwdName.tla` cover `nameInParent` in `src/readiness.zig`.
`pickIndexed` returns the first entry whose directory index and inode equal the directory.
`pickAny` returns the first entry whose inode equals the directory.
`nameInParent` uses `pickIndexed` and falls back to `pickAny`.
`nameAcrossDevice` uses `pickAny` when the parent is on another device and `nameInParent` on the same device.
`indexed_entry_wins_over_earlier_mount` says an earlier same-filesystem bind mount is passed over while the indexed entry is present.
`mount_is_used_when_index_misses` says the bind mount is used when no entry has that index.
`other_device_takes_first_match` says a parent on another device returns the first entry with that device and inode.
`formal/CwdName-broken-index.lean` keeps the theorems and uses `pickAny` alone.
`decide` rejects `indexed_entry_wins_over_earlier_mount`.
`formal/CwdName-broken-fallback.lean` keeps the theorems and uses `pickIndexed` alone.
`decide` rejects `mount_is_used_when_index_misses`.
`formal/CwdName-broken-device.lean` keeps the theorems and uses the directory index when the parent is on another device.
`decide` rejects `other_device_takes_first_match`.
`formal/ComparatorChallenges/CwdNameModel.lean` defines `nameInParent` and `nameAcrossDevice`.
`formal/ComparatorChallenges/CwdName.lean` verifies the three theorems.
`CwdName.cfg` sets `StatFirst = FALSE`, `NoFallback = FALSE`, `IndexAcrossDevice = FALSE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config with 36 states generated and 24 distinct states.
`IndexedEntryWinsOverEarlierMount` says a finished same-device choice returns the indexed entry when it is present.
`MountIsUsedWhenIndexMisses` says a finished same-device choice returns the bind mount when the indexed entry is absent.
`OtherDeviceTakesFirstMatch` says a finished choice on another device returns the first matching entry.
`formal/CwdName-broken-index.cfg` sets `StatFirst = TRUE`.
The Temporal Logic of Actions checker reports a violation of `IndexedEntryWinsOverEarlierMount` after 17 states generated and 17 distinct states.
The successor has `phase = "done"` and `chosen = 1`, and `chosen` stays in `0..3`.
`formal/CwdName-broken-fallback.cfg` sets `NoFallback = TRUE`.
The Temporal Logic of Actions checker reports a violation of `MountIsUsedWhenIndexMisses` after 13 states generated and 13 distinct states.
The successor has `phase = "done"` and `chosen = 0`, and `chosen` stays in `0..3`.
`formal/CwdName-broken-device.cfg` sets `IndexAcrossDevice = TRUE` and checks `TypeOK` before `OtherDeviceTakesFirstMatch`.
The Temporal Logic of Actions checker reports a violation of `OtherDeviceTakesFirstMatch` after 18 states generated and 18 distinct states.
The successor has `phase = "done"`, `otherDevice = TRUE` and `chosen = 2`, and `chosen` stays in `0..3`.
`formal/CwdName-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The Temporal Logic of Actions checker reports a violation of `TypeOK` after 13 states generated and 13 distinct states.
The successor has `phase = "lost"`.

`formal/ProbeText.lean` and `formal/ProbeText.tla` cover `isPrintable`, `pyRepr`, `stderrText`, `formatUsage` and `usageLines` in `src/readiness.zig`.
`quote` escapes a format character and an invalid byte inside quotes.
`stderr` writes an invalid UTF-8 byte as a surrogate escape, and `stdout` keeps that byte.
`usageWidth` counts code points.
`quoted_format_character_is_escaped` says a format character inside quotes is escaped and a printable multibyte character stays.
`stderr_replaces_invalid_byte` says standard error replaces an invalid byte and standard output keeps it.
`usage_width_counts_code_points` says three code points have usage width 3 when two of them take two bytes.
`formal/ProbeText-broken-quote.lean` keeps the theorems and leaves a format character raw inside quotes.
`decide` rejects `quoted_format_character_is_escaped`.
`formal/ProbeText-broken-stderr.lean` keeps the theorems and leaves an invalid byte raw on standard error.
`decide` rejects `stderr_replaces_invalid_byte`.
`formal/ProbeText-broken-width.lean` keeps the theorems and counts bytes.
`decide` rejects `usage_width_counts_code_points`.
`formal/ComparatorChallenges/ProbeTextModel.lean` defines `quote`, `stderr`, `stdout` and `usageWidth`.
`formal/ComparatorChallenges/ProbeText.lean` verifies the three theorems.
`ProbeText.cfg` sets `KeepFormat = FALSE`, `RawStderr = FALSE`, `ByteWidth = FALSE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config with 255 states generated and 170 distinct states.
`QuotedFormatIsEscaped` says a finished quote escapes each format character.
`StderrReplacesInvalidByte` says a finished standard error replaces each invalid byte and standard output equals the text.
`UsageWidthCountsCodePoints` says a finished usage width equals the number of code points.
`formal/ProbeText-broken-quote.cfg` sets `KeepFormat = TRUE` and checks `TypeOK` before `QuotedFormatIsEscaped`.
The Temporal Logic of Actions checker reports a violation of `QuotedFormatIsEscaped` after 89 states generated and 89 distinct states.
The successor has `phase = "done"` and `quoted = <<"format">>`.
`formal/ProbeText-broken-stderr.cfg` sets `RawStderr = TRUE` and checks `TypeOK` before `StderrReplacesInvalidByte`.
The Temporal Logic of Actions checker reports a violation of `StderrReplacesInvalidByte` after 90 states generated and 90 distinct states.
The successor has `phase = "done"` and `err = <<"invalid">>`.
`formal/ProbeText-broken-width.cfg` sets `ByteWidth = TRUE` and checks `TypeOK` before `UsageWidthCountsCodePoints`.
The Temporal Logic of Actions checker reports a violation of `UsageWidthCountsCodePoints` after 88 states generated and 88 distinct states.
The successor has `phase = "done"`, `text = <<"wide">>` and `width = 2`.
`formal/ProbeText-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The Temporal Logic of Actions checker reports a violation of `TypeOK` after 86 states generated and 86 distinct states.
The successor has `phase = "lost"`.

`formal/InnerEbStack.lean` and `formal/InnerEbStack.tla` cover `path_with_eb_stack` and the inner run of `test_overlay_real_eb_stack_runs_from_path_with_zero_skips` in `tests/test_zero_skips.py`.
`innerEbStack` returns the eb-stack that the inner PATH contains.
`innerSkips` is true when that PATH lacks eb-stack.
`inner_path_holds_resolved_eb_stack` says the inner PATH contains the eb-stack that the outer test resolved.
`inner_run_has_no_skip` says the inner run skips no test.
`formal/InnerEbStack-broken-dropped.lean` keeps the theorems and puts no eb-stack on the inner PATH.
`decide` rejects both theorems in that file.
`formal/InnerEbStack-broken-other.lean` keeps the theorems and puts another eb-stack on the inner PATH.
`decide` rejects `inner_path_holds_resolved_eb_stack`.
`formal/InnerEbStack-broken-skip.lean` keeps the theorems and skips the inner run.
`decide` rejects `inner_run_has_no_skip`.
`formal/ComparatorChallenges/InnerEbStackModel.lean` defines `innerEbStack` and `innerSkips`.
`formal/ComparatorChallenges/InnerEbStack.lean` imports that vocabulary and states the same theorems for Comparator.
`InnerEbStack.cfg` sets `DropStack = FALSE`, `SkipInner = FALSE` and `LoseType = FALSE`.
The Temporal Logic of Actions checker accepts that config with 12 states generated and 9 distinct states, at depth 3.
`InnerPathHoldsResolvedEbStack` says the inner PATH contains the resolved eb-stack once that PATH is built.
`InnerRunHasNoSkip` says a finished inner run skipped nothing.
`formal/InnerEbStack-broken-dropped.cfg` sets `DropStack = TRUE` and checks `TypeOK` before `InnerPathHoldsResolvedEbStack`.
The Temporal Logic of Actions checker reports a violation of `InnerPathHoldsResolvedEbStack` after 4 states generated and 4 distinct states.
The successor has `phase = "path"`, `inner = 0` and `resolved = 1`.
`inner = 0` is in `0..3`, so that state satisfies `TypeOK`.
`formal/InnerEbStack-broken-skip.cfg` sets `SkipInner = TRUE` and checks `TypeOK` before `InnerRunHasNoSkip`.
The Temporal Logic of Actions checker reports a violation of `InnerRunHasNoSkip` after 7 states generated and 7 distinct states.
The successor has `phase = "done"` and `skipped = TRUE`.
`formal/InnerEbStack-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The Temporal Logic of Actions checker reports a violation of `TypeOK` after 7 states generated and 7 distinct states.
The successor has `phase = "lost"`.

`formal/CvmfsexecEntry.lean` and `formal/CvmfsexecEntry.tla` cover `decide`, `prefix`, `entryArgv` and `launch` in `src/cvmfsexec.zig` and `enterCvmfsexec` in `src/main.zig`.
Both take the output of `inside`, which `formal/CvmfsexecScope.lean` and `formal/CvmfsexecScope.tla` model.
`entryChoice` is the choice for an opt-in flag, a mount kind, whether the process is inside a cvmfsexec namespace and whether the flag repeats.
`entryArgv` puts the program, the repository, the separator and eb-local before the command.
`innerOptedIn` is true when the command inside cvmfsexec starts with the flag.
`launchStatus` returns the exit status of the child.
`entry_follows_mount_kind` says mountrepo and absent enter cvmfsexec, a namespace refuses, and system and other run in place.
`no_opt_in_runs_in_place` says a command without the flag runs in place.
`entry_argv_wraps_command` says the argv is `cvmfsexec REPO -- eb-local COMMAND`.
`entry_does_not_reenter` says the entry refuses inside a namespace or with a repeated flag, and the command inside cvmfsexec runs in place.
`child_status_passes_through` says the entry returns the child's exit status.
`formal/CvmfsexecEntry-broken-kind.lean` keeps the theorems and runs in place on an absent mount.
`decide` rejects `entry_follows_mount_kind`.
`formal/CvmfsexecEntry-broken-optin.lean` keeps the theorems and enters without the flag.
`decide` rejects `no_opt_in_runs_in_place` and `entry_does_not_reenter`.
`formal/CvmfsexecEntry-broken-argv.lean` keeps the theorems and drops the separator.
`decide` rejects `entry_argv_wraps_command`.
`formal/CvmfsexecEntry-broken-reenter.lean` keeps the theorems and ignores the namespace.
`decide` rejects `entry_does_not_reenter`.
`formal/CvmfsexecEntry-broken-status.lean` keeps the theorems and returns 0 for every child.
`decide` rejects `child_status_passes_through`.
`formal/ComparatorChallenges/CvmfsexecEntryModel.lean` defines `MountKind`, `EntryChoice`, `entryChoice`, `entryArgv`, `innerOptedIn` and `launchStatus`.
`formal/ComparatorChallenges/CvmfsexecEntry.lean` imports that vocabulary and verifies the same theorems for Comparator.
`formal/CvmfsexecEntry.cfg` sets `IgnoreKind`, `IgnoreOptIn`, `DropSeparator`, `KeepFlag`, `LoseStatus` and `LoseType` to `FALSE`.
The Temporal Logic of Actions checker accepts that config with 198 states generated and 138 distinct states, at depth 5.
`EntryFollowsMountKind` says the choice outside a namespace follows the mount kind.
`NoOptInRunsInPlace` says a command without the flag runs in place.
`EntryArgvWrapsCommand` says the started argv is `cvmfsexec REPO -- eb-local COMMAND`.
`NoReentry` says cvmfsexec starts at most once and an entry inside a namespace is refused.
`ChildStatusPassesThrough` says a finished entry has the child's exit status.
`formal/CvmfsexecEntry-broken-kind.cfg` sets `IgnoreKind = TRUE` and checks `TypeOK` before `EntryFollowsMountKind`.
The Temporal Logic of Actions checker reports a violation of `EntryFollowsMountKind` after 103 states generated and 103 distinct states.
`formal/CvmfsexecEntry-broken-optin.cfg` sets `IgnoreOptIn = TRUE` and checks `TypeOK` before `NoOptInRunsInPlace`.
The Temporal Logic of Actions checker reports a violation of `NoOptInRunsInPlace` after 64 states generated and 64 distinct states.
`formal/CvmfsexecEntry-broken-argv.cfg` sets `DropSeparator = TRUE` and checks `TypeOK` before `EntryArgvWrapsCommand`.
The Temporal Logic of Actions checker reports a violation of `EntryArgvWrapsCommand` after 163 states generated and 121 distinct states.
`formal/CvmfsexecEntry-broken-reenter.cfg` sets `KeepFlag = TRUE` and checks `TypeOK` before `NoReentry`.
The Temporal Logic of Actions checker reports a violation of `NoReentry` after 94 states generated and 94 distinct states.
`formal/CvmfsexecEntry-broken-status.cfg` sets `LoseStatus = TRUE` and checks `TypeOK` before `ChildStatusPassesThrough`.
The Temporal Logic of Actions checker reports a violation of `ChildStatusPassesThrough` after 188 states generated and 134 distinct states.
`formal/CvmfsexecEntry-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The Temporal Logic of Actions checker reports a violation of `TypeOK` after 187 states generated and 133 distinct states.
`tests/cli/cvmfsexec.zig` checks the entry on the command line.
`zig build fuzz` runs the bounded fuzz test of `src/cvmfsexec.zig` from an unstripped LLVM build.

`formal/CvmfsexecScope.lean` and `formal/CvmfsexecScope.tla` cover `readMark`, `inside` and `lookup` in `src/cvmfsexec.zig` and `cvmfsexecProgram` and `enterCvmfsexec` in `src/main.zig`.
`readMark` reads `EB_LOCAL_CVMFSEXEC_ENTERED` as absent, held or foreign from its form and from where the process runs.
`insideRule` combines that reading with `CVMFSEXEC_CMDFD` and the host uid map.
`lookupSource` is the place where `CVMFSEXEC` finds its program.
`mark_holds_under_its_entry` says a recorded marker stays active in another user namespace and for a descendant of the entry, and that a held marker counts as inside.
`foreign_mark_lapses` says a marker inherited on another boot, or outside the entry in the recorded namespace, lapses.
`unreadable_mark_holds` says a marker in another form, or one whose check finds `/proc` unreadable, stays active.
`cmdfd_counts_in_user_namespace` says `CVMFSEXEC_CMDFD` counts as inside only off the host uid map.
`lookup_keeps_local_order` says the checkout comes before the program itself, and an unset `CVMFSEXEC` searches `PATH`.
`bare_absent_name_uses_path` says a bare name absent from the working directory is looked up on `PATH`.
`slashed_name_skips_path` says a value with a slash stays off `PATH`.
`formal/CvmfsexecScope-broken-descendant.lean` keeps the theorems and drops the marker for a descendant in the recorded namespace.
`decide` rejects `mark_holds_under_its_entry`.
`formal/CvmfsexecScope-broken-foreign.lean` keeps the theorems and keeps the marker on another boot.
`decide` rejects `foreign_mark_lapses`.
`formal/CvmfsexecScope-broken-unreadable.lean` keeps the theorems and drops an unreadable marker.
`decide` rejects `unreadable_mark_holds`.
`formal/CvmfsexecScope-broken-cmdfd.lean` keeps the theorems and counts `CVMFSEXEC_CMDFD` on the host uid map.
`decide` rejects `cmdfd_counts_in_user_namespace`.
`formal/CvmfsexecScope-broken-order.lean` keeps the theorems and returns the program itself wherever a checkout resolves.
`decide` rejects `lookup_keeps_local_order`.
`formal/CvmfsexecScope-broken-path.lean` keeps the theorems and skips `PATH` for a bare name.
`decide` rejects `bare_absent_name_uses_path`.
`formal/CvmfsexecScope-broken-slash.lean` keeps the theorems and looks up a slashed value on `PATH`.
`decide` rejects `slashed_name_skips_path`.
`formal/ComparatorChallenges/CvmfsexecScopeModel.lean` defines `MarkValue`, `MarkPlace`, `MarkState`, `placeHolds`, `readMark`, `insideRule`, `LookupSource` and `lookupSource`.
`formal/ComparatorChallenges/CvmfsexecScope.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.
`formal/CvmfsexecScope.cfg` sets `DropDescendant`, `KeepForeign`, `DropUnreadable`, `IgnoreHostIds`, `ItselfFirst`, `SkipPath`, `SearchSlashed` and `LoseType` to `FALSE`.
The Temporal Logic of Actions checker accepts that config with 22368 states generated and 16224 distinct states, at depth 3.
`MarkHoldsUnderEntry` says the process the entry started retains the marker, with or without a new namespace.
`ForeignMarkLapses` says the marker lapses for a job on another host and for a job on the same host outside the entry in the recorded namespace.
`UnreadableMarkHolds` says an uninterpretable marker stays active.
`CmdfdNeedsUserNamespace` says that without a held marker only `CVMFSEXEC_CMDFD` off the host uid map counts as inside.
`LookupKeepsLocalOrder` says a checkout or program that resolves is chosen before `PATH`.
`BareAbsentNameUsesPath` says a bare name absent from the working directory is taken from `PATH` when `PATH` has it.
`SlashedNameSkipsPath` says a value with a slash is never found on `PATH`.
`formal/CvmfsexecScope-broken-descendant.cfg` sets `DropDescendant = TRUE` and checks `TypeOK` before `MarkHoldsUnderEntry`.
The Temporal Logic of Actions checker reports a violation of `MarkHoldsUnderEntry` after 12393 states generated and 12297 distinct states.
`formal/CvmfsexecScope-broken-foreign.cfg` sets `KeepForeign = TRUE` and checks `TypeOK` before `ForeignMarkLapses`.
The Temporal Logic of Actions checker reports a violation of `ForeignMarkLapses` after 12417 states generated and 12321 distinct states.
`formal/CvmfsexecScope-broken-unreadable.cfg` sets `DropUnreadable = TRUE` and checks `TypeOK` before `UnreadableMarkHolds`.
The Temporal Logic of Actions checker reports a violation of `UnreadableMarkHolds` after 12389 states generated and 12293 distinct states.
`formal/CvmfsexecScope-broken-cmdfd.cfg` sets `IgnoreHostIds = TRUE` and checks `TypeOK` before `CmdfdNeedsUserNamespace`.
The Temporal Logic of Actions checker reports a violation of `CmdfdNeedsUserNamespace` after 12388 states generated and 12292 distinct states.
`formal/CvmfsexecScope-broken-order.cfg` sets `ItselfFirst = TRUE` and checks `TypeOK` before `LookupKeepsLocalOrder`.
The Temporal Logic of Actions checker reports a violation of `LookupKeepsLocalOrder` after 10369 states generated and 10369 distinct states.
`formal/CvmfsexecScope-broken-path.cfg` sets `SkipPath = TRUE` and checks `TypeOK` before `BareAbsentNameUsesPath`.
The Temporal Logic of Actions checker reports a violation of `BareAbsentNameUsesPath` after 9313 states generated and 9313 distinct states.
`formal/CvmfsexecScope-broken-slash.cfg` sets `SearchSlashed = TRUE` and checks `TypeOK` before `SlashedNameSkipsPath`.
The Temporal Logic of Actions checker reports a violation of `SlashedNameSkipsPath` after 10849 states generated and 10849 distinct states.
`formal/CvmfsexecScope-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The Temporal Logic of Actions checker reports a violation of `TypeOK` after 12385 states generated and 12289 distinct states.
`tests/cli/cvmfsexec.zig` checks inherited markers and the lookup of a bare name on the command line.
`zig build fuzz` runs the bounded fuzz test of the marker and the lookup in `src/cvmfsexec.zig`.

`formal/MountInfo.lean` and `formal/MountInfo.tla` cover `unescape`, `unescapeInto` and `entries` in `src/mountinfo.zig` of zig-common, which `mountOf` in `src/storage.zig`, `bindSource` and `hostLibs` in `src/foreign.zig`, `classify` in `src/cvmfs.zig`, `remountMountinfoLine` in `src/vm.zig` and `mountsUnder` in `src/mirror.zig` call.
These theorems describe only the Lean 4 model, which is separate from the Zig code.
Seven theorems quantify over their parameters, and `table_scan_left_to_right` checks four fixed examples.
A byte is a natural number, and a line of the mount table comes already split, as a separator flag, two field counts and five fields.
The Lean 4 model leaves out splitting, allocation and the `mount_id` field.
Each caller is reduced to the choice of which lines it reads, without the path matching that follows.
The Lean 4 model has one parser, and every caller in it reads through that parser.
`table_escape_decodes` states that every triple of octal digits whose first digit is at most 3 decodes to its octal value, and that this value is below 256.
`table_bad_escape_stays` states that every other triple decodes to nothing, and that the decoder then copies the backslash and consumes no further byte.
`table_scan_left_to_right` states that two backslashes before 040 give a backslash and a space, that an escape between `a` and `b` gives a space, that the escape 04 at the end stays as written, and that the escape 377 before the byte 255 gives two bytes of 255.
`table_buffer_limit` states that for every input and buffer size the decoder returns its output when that output fits and nothing otherwise.
`table_short_line_skipped` states that a line without the separator, with fewer than five fields before it or with fewer than two fields after it adds no entry.
`table_entry_fields` states that every other line adds one entry before the entries of the later lines, with decoded root, target and source, the filesystem type as written, and the options as written only when a sixth field exists.
`table_callers_read_entries` states that for every line the `foreign`, `cvmfs` and `mirror` callers read its entry exactly when the parser keeps that line, and that the `storage` caller also requires a sixth leading field.
`table_vm_decodes_target` states that for every line and buffer size the `vm` caller returns the decoded target exactly when the line has at least five leading fields and that target fits, whatever the separator flag and the trailing fields are.
`formal/MountInfo-broken-escape.lean` keeps the theorems and refuses a first digit of 3.
`decide` rejects `table_escape_decodes`.
`formal/MountInfo-broken-bad.lean` keeps the theorems and accepts a first digit above 3.
`decide` rejects `table_bad_escape_stays`.
`formal/MountInfo-broken-scan.lean` keeps the theorems and consumes two digits after an escape instead of three.
`decide` rejects `table_scan_left_to_right`.
`formal/MountInfo-broken-buffer.lean` keeps the theorems and measures the input instead of the decoded output against the buffer.
`decide` rejects `table_buffer_limit`.
`formal/MountInfo-broken-skip.lean` keeps the theorems and keeps a line without a source.
`decide` rejects `table_short_line_skipped`.
`formal/MountInfo-broken-fields.lean` keeps the theorems and gives a line with five leading fields an options field.
`decide` rejects `table_entry_fields`.
`formal/MountInfo-broken-caller.lean` keeps the theorems and lets the `storage` caller read entries without options.
`decide` rejects `table_callers_read_entries`.
`formal/MountInfo-broken-vm.lean` keeps the theorems and limits the `vm` caller to the lines that the parser keeps.
`decide` rejects `table_vm_decodes_target`.
`formal/ComparatorChallenges/MountInfoModel.lean` defines `tableIsEscape`, `tableValue`, `tableEscape`, `tableStep`, `tableScan`, `tableDecode`, `tableDecodeInto`, `TableLine`, `TableEntry`, `tableKept`, `tableOptions`, `tableEntry`, `tableEntries`, `tableSample`, `TableCaller`, `tableHasOptions`, `tableKeeps`, `tableCallerEntries` and `tableVmTarget`.
`formal/ComparatorChallenges/MountInfo.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.
`formal/MountInfo.tla` follows one caller through a table of two lines: it picks a parser, checks each line, decodes the target of each kept line byte by byte, records the entry and then reads the entries.
The spec starts from each of 5 callers, each of 5 shapes and 12 targets for the first line, and a buffer with room for 1 or 4 bytes, which gives 600 starting states.
The second line is fixed.
Only the `vm` caller has a buffer limit, and it decodes every line with at least five leading fields.
The parser choice is a label, and both labels run the same steps.
`formal/MountInfo.cfg` sets `RefuseHigh`, `AcceptFour`, `KeepSourceLess`, `DropOptions`, `IgnoreRoom`, `KeepFormer`, `ReadAll` and `LoseType` to `FALSE`.
The Temporal Logic of Actions checker accepts that config with 5808 states generated and 5208 distinct states, at depth 12.
`EscapeDecoded` requires that a recorded target whose input has a valid escape equals the expected decoding, when that decoding fits.
`BadEscapeStays` requires that a recorded target whose input has no valid escape equals its input, when that input fits.
`BufferLimit` requires that an entry is marked as overflowing exactly when its expected decoding exceeds the buffer of the `vm` caller.
`LinesKeptInOrder` requires that after parsing the entries are those of the expected lines, in input order.
`OptionsFollowSixthField` requires that an entry has options exactly when its line has six leading fields.
`CallerUsesShared` requires that after the first step the caller uses the shared parser.
`CallerReadsItsLines` requires that at the end the `storage` caller has read only entries with options and every other caller has read all entries.
`formal/MountInfo-broken-escape.cfg` sets `RefuseHigh = TRUE` and checks `TypeOK` before `EscapeDecoded`.
The Temporal Logic of Actions checker reports a violation of `EscapeDecoded` after 3401 states generated and 3401 distinct states.
`formal/MountInfo-broken-bad.cfg` sets `AcceptFour = TRUE` and checks `TypeOK` before `BadEscapeStays`.
The Temporal Logic of Actions checker reports a violation of `BadEscapeStays` after 2475 states generated and 2475 distinct states.
`formal/MountInfo-broken-buffer.cfg` sets `IgnoreRoom = TRUE` and checks `TypeOK` before `BufferLimit`.
The Temporal Logic of Actions checker reports a violation of `BufferLimit` after 3361 states generated and 3361 distinct states.
`formal/MountInfo-broken-skip.cfg` sets `KeepSourceLess = TRUE` and checks `TypeOK` before `LinesKeptInOrder`.
The Temporal Logic of Actions checker reports a violation of `LinesKeptInOrder` after 4217 states generated and 4209 distinct states.
`formal/MountInfo-broken-options.cfg` sets `DropOptions = TRUE` and checks `TypeOK` before `OptionsFollowSixthField`.
The Temporal Logic of Actions checker reports a violation of `OptionsFollowSixthField` after 2419 states generated and 2419 distinct states.
`formal/MountInfo-broken-caller.cfg` sets `KeepFormer = TRUE` and checks `TypeOK` before `CallerUsesShared`.
The Temporal Logic of Actions checker reports a violation of `CallerUsesShared` after 1081 states generated and 1081 distinct states.
`formal/MountInfo-broken-read.cfg` sets `ReadAll = TRUE` and checks `TypeOK` before `CallerReadsItsLines`.
The Temporal Logic of Actions checker reports a violation of `CallerReadsItsLines` after 4805 states generated and 4493 distinct states.
`formal/MountInfo-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The Temporal Logic of Actions checker reports a violation of `TypeOK` after 601 states generated and 601 distinct states.
`src/readiness.zig` keeps its own parser, which `formal/Readiness.lean` and `formal/Readiness.tla` cover.

`formal/SourceFetch.lean` and `formal/SourceFetch.tla` are written after the steps "restore the cached pigz source", "fetch the pigz source, checked" and "cache the verified pigz source" in `.github/workflows/workstation.yml` and `.github/workflows/arm-mask.yml`.
These theorems describe only the Lean 4 model, which is separate from the workflow steps.
Each of the 5 theorems ranges over its arguments under one to three hypotheses, and none checks only a fixed example.
A `FetchReply` record pairs a source number with a digest, and both are natural numbers.
`fetchVerified` accepts a reply exactly when its digest equals the expected digest.
`fetchPick` returns the first accepted reply of a list, or nothing.
`fetchCached` returns the cache entry when `fetchVerified` accepts it, and nothing otherwise.
`fetchBuild` returns what `fetchCached` returns, and otherwise what `fetchPick` returns.
`fetchSave` returns what `fetchPick` returns when there is no cache entry, and nothing when there is one.
`fetchSample` builds the fixed replies that the proofs check first.
The Lean 4 model leaves out failed downloads, the second round, timeouts, the cache key and SHA-256 itself.
`fetch_build_verified` states that whenever `fetchBuild` returns a reply, the digest of that reply equals the expected digest.
`fetch_save_verified` states that whenever `fetchSave` returns a reply, there was no cache entry and the digest of that reply equals the expected digest.
`fetch_cache_hit_used` states that when the cache entry has the expected digest, `fetchBuild` returns that entry for every list of replies.
`fetch_first_verified` states that when the cache entry and every reply before a chosen reply have other digests and the chosen reply has the expected digest, `fetchBuild` returns the chosen reply, whatever replies follow it.
`fetch_none_when_all_bad` states that when there is no cache entry and no reply has the expected digest, `fetchBuild` and `fetchSave` both return nothing.
`formal/SourceFetch-broken-build.lean` keeps the theorems and lets `fetchCached` return every cache entry.
`decide` rejects `fetch_build_verified`.
`formal/SourceFetch-broken-save.lean` keeps the theorems and lets `fetchSave` return the first reply without checking its digest.
`decide` rejects `fetch_save_verified`.
`formal/SourceFetch-broken-hit.lean` keeps the theorems and lets `fetchBuild` ignore an accepted cache entry.
`decide` rejects `fetch_cache_hit_used`.
`formal/SourceFetch-broken-order.lean` keeps the theorems and stops `fetchPick` at the first rejected reply.
`decide` rejects `fetch_first_verified`.
`formal/SourceFetch-broken-none.lean` keeps the theorems and lets `fetchPick` return a fixed reply at the end of the list.
`decide` rejects `fetch_none_when_all_bad`.
`formal/ComparatorChallenges/SourceFetchModel.lean` defines `FetchReply`, `fetchVerified`, `fetchPick`, `fetchCached`, `fetchBuild`, `fetchSave` and `fetchSample`.
`formal/ComparatorChallenges/SourceFetch.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.
`formal/SourceFetch.tla` follows one run of the three steps.
`Restore` checks the restored cache entry and ends the run in phase `done` when that entry is good.
Otherwise `Download` fetches a reply and `Accept` or `Reject` checks it, for up to three sources in up to two rounds.
After `Accept`, `Save` records the bytes when the cache had no entry and ends the run in phase `done`.
`Reject` ends the run in phase `failed` when no source and no round is left.
The spec starts from each of 3 cache states (absent, good, bad) and each of 3 replies (good, bad, failed download) for each of 3 sources.
Those four choices give 3 times 3 times 3 times 3, which is 81 starting states.
Each source gives the same reply in both rounds.
The spec leaves out timeouts, pauses, the cache key and a reply that changes between rounds.
`formal/SourceFetch.cfg` sets `TrustCache`, `SaveEarly`, `GiveUpEarly`, `IgnoreCache` and `LoseType` to `FALSE`.
The Temporal Logic of Actions checker accepts that config with 605 states generated and 524 distinct states, at depth 14.
`BuildOnlyVerified` requires that the build gets nothing or good bytes, and good bytes once the run has succeeded.
`CacheOnlyVerified` requires that the run saves nothing or good bytes, and nothing when the cache had an entry, good or bad.
`FallbackFindsVerified` requires that a failed run had no good cache entry and no good source.
It also requires that a successful run without a good cache entry had a good source and stopped at the first one.
`VerifiedHitSkipsSources` requires that a run with a good cache entry downloads nothing.
`TypeOK` requires each of the 9 state variables to stay in its declared range.
`formal/SourceFetch-broken-build.cfg` sets `TrustCache = TRUE` and checks `TypeOK` before `BuildOnlyVerified`.
The Temporal Logic of Actions checker reports a violation of `BuildOnlyVerified` after 109 states generated and 109 distinct states.
`formal/SourceFetch-broken-cache.cfg` sets `SaveEarly = TRUE` and checks `TypeOK` before `CacheOnlyVerified`.
The Temporal Logic of Actions checker reports a violation of `CacheOnlyVerified` after 226 states generated and 199 distinct states.
`formal/SourceFetch-broken-fallback.cfg` sets `GiveUpEarly = TRUE` and checks `TypeOK` before `FallbackFindsVerified`.
The Temporal Logic of Actions checker reports a violation of `FallbackFindsVerified` after 361 states generated and 325 distinct states.
`formal/SourceFetch-broken-hit.cfg` sets `IgnoreCache = TRUE` and checks `TypeOK` before `VerifiedHitSkipsSources`.
The Temporal Logic of Actions checker reports a violation of `VerifiedHitSkipsSources` after 163 states generated and 163 distinct states.
`formal/SourceFetch-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The Temporal Logic of Actions checker reports a violation of `TypeOK` after 109 states generated and 109 distinct states.

`formal/ChallengeDiscovery.lean` and `formal/ChallengeDiscovery.tla` are written after `challengeJson`, `challengeLean`, `challengePaths`, `requireConfigs` and `main` in `formal/comparator_check.zig`.
These theorems describe only the Lean 4 model, which is separate from the Zig code.
Each of the 7 theorems checks fixed sample values with `decide`.
The functions `discover` and `runAll` in the following lines are Lean 4 definitions in `formal/ComparatorChallenges/ChallengeDiscoveryModel.lean`.
Each directory entry has a number and a kind, the number orders entries as file names do, and a JSON entry names the challenge module with the same number.
The Lean 4 model leaves out the contents of the JSON files, the choice between Comparator and the fallback, and failed builds.
`every_json_found` states that `discover` returns all three JSON entries of a sample directory.
`other_entries_skipped` states that `discover` skips a hidden JSON entry, a subdirectory, an unrelated entry and a vocabulary entry, and returns the one JSON entry beside them.
`found_in_name_order` states that `discover` returns the same result for two orderings of three entries, and returns those entries in ascending order for a third ordering.
`empty_set_refused` states that `discover` refuses an empty directory and a sample directory without a JSON entry.
`unnamed_challenge_refused` states that `discover` refuses a sample directory with a challenge module that no JSON entry names, and accepts it when that entry is a vocabulary module.
`checked_equals_found` states that `runAll` checks each of the three JSON entries of the sample directory once, in ascending order.
`build_before_check` states that `runAll` builds and then checks each of two entries in turn, and every check in the run over the sample directory follows a build of the same entry.
`formal/ChallengeDiscovery-broken-found.lean` keeps the theorems and lets `collect` keep only the first entry it accepts.
`decide` rejects `every_json_found`.
`formal/ChallengeDiscovery-broken-others.lean` keeps the theorems and lets `isJson` accept a hidden entry.
`decide` rejects `other_entries_skipped`.
`formal/ChallengeDiscovery-broken-order.lean` keeps the theorems and lets `insertSorted` put each number in front without sorting.
`decide` rejects `found_in_name_order`.
`formal/ChallengeDiscovery-broken-empty.lean` keeps the theorems and lets `discover` accept an empty result.
`decide` rejects `empty_set_refused`.
`formal/ChallengeDiscovery-broken-orphan.lean` keeps the theorems and lets `discover` ignore challenge modules.
`decide` rejects `unnamed_challenge_refused`.
`formal/ChallengeDiscovery-broken-checked.lean` keeps the theorems and stops `steps` after the first entry.
`decide` rejects `checked_equals_found`.
`formal/ChallengeDiscovery-broken-build.lean` keeps the theorems and lets `steps` check each entry before building it.
`decide` rejects `build_before_check`.
`formal/ComparatorChallenges/ChallengeDiscoveryModel.lean` defines `Kind`, `Entry`, `isJson`, `isChallenge`, `insertSorted`, `collect`, `member`, `allNamed`, `discover`, `Step`, `steps`, `runAll`, `checked`, `builtFirst` and `sample`.
`formal/ComparatorChallenges/ChallengeDiscovery.lean` imports that vocabulary and carries the same theorems and proofs for Comparator.
`formal/ChallengeDiscovery.tla` follows one run of the checker over a directory of three entries.
Each entry is a JSON file, a JSON file with its challenge module, a challenge module without a JSON file, or an unrelated file.
Each of the three entries takes one of those four kinds, which gives 4 * 4 * 4 = 64 directories.
The run scans the entries and validates what it found.
When validation accepts the directory, the run then builds and checks each entry found.
A directory is valid when it has at least one JSON entry and no challenge module without one.
The spec leaves out the order of the entries and failed builds.
`formal/ChallengeDiscovery.cfg` sets `FindAll`, `SkipOthers`, `RefuseEmpty`, `NeedConfig`, `CheckAll` and `BuildFirst` to `TRUE` and `LoseType` to `FALSE`.
The Temporal Logic of Actions checker accepts that config with 578 states generated and 478 distinct states, at depth 12.
`EveryChallengeFound` states that once the scan is over, every JSON entry on disk is among the entries found.
`OnlyChallengesFound` states that every entry found is a JSON entry on disk.
`EmptyRefused` states that once the scan is over, a directory without a JSON entry is refused.
`OrphanRefused` states that once the scan is over, a directory with a challenge module that no JSON entry names is refused.
`CheckedEqualsDisk` states that every checked entry is a JSON entry on disk, a valid directory is not refused once the scan is over, and a finished run has checked exactly the JSON entries on disk.
`BuiltBeforeCheck` states that the entry about to be checked is already built, and so is every checked entry.
`TypeOK` requires the phase, the entries, the index and the three sets to stay within their declared ranges.
`formal/ChallengeDiscovery-broken-found.cfg` sets `FindAll = FALSE` and checks `TypeOK` before `EveryChallengeFound`.
The Temporal Logic of Actions checker reports a violation of `EveryChallengeFound` after 257 states generated and 257 distinct states.
`formal/ChallengeDiscovery-broken-others.cfg` sets `SkipOthers = FALSE` and checks `TypeOK` before `OnlyChallengesFound`.
The Temporal Logic of Actions checker reports a violation of `OnlyChallengesFound` after 113 states generated and 113 distinct states.
`formal/ChallengeDiscovery-broken-empty.cfg` sets `RefuseEmpty = FALSE` and checks `TypeOK` before `EmptyRefused`.
The Temporal Logic of Actions checker reports a violation of `EmptyRefused` after 320 states generated and 320 distinct states.
`formal/ChallengeDiscovery-broken-orphan.cfg` sets `NeedConfig = FALSE` and checks `TypeOK` before `OrphanRefused`.
The Temporal Logic of Actions checker reports a violation of `OrphanRefused` after 259 states generated and 259 distinct states.
`formal/ChallengeDiscovery-broken-checked.cfg` sets `CheckAll = FALSE` and checks `TypeOK` before `CheckedEqualsDisk`.
The Temporal Logic of Actions checker reports a violation of `CheckedEqualsDisk` after 465 states generated and 423 distinct states.
`formal/ChallengeDiscovery-broken-build.cfg` sets `BuildFirst = FALSE` and checks `TypeOK` before `BuiltBeforeCheck`.
The Temporal Logic of Actions checker reports a violation of `BuiltBeforeCheck` after 321 states generated and 321 distinct states.
`formal/ChallengeDiscovery-broken-type.cfg` sets `LoseType = TRUE` and checks `TypeOK` alone.
The Temporal Logic of Actions checker reports a violation of `TypeOK` after 257 states generated and 257 distinct states.
