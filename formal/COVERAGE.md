# Formal coverage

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

`formal/DirBuffer-borrowed.lean` claims a borrowed name still matches the listing.
Lean rejects that claim.
`formal/DirBuffer-fresh.lean` claims a fresh buffer still counts as one buffer.
Lean rejects that claim.
The `formal` build step requires each broken variant to fail on its intended property.

`formal/Aged.lean` and `formal/Aged.tla` cover `Collect.aged` in `src/main.zig`.
A child whose newest time is below the cutoff is recorded.
`Collect.aged` starts from the three paths `file.txt`, `other.txt` and `sub/file.txt` that `Collect.files` recorded.
`Init` sets `recorded` to those three paths and `listed` to the empty sequence.
`Drain` stores owned copies of the children `file`, `other` and `sub` in `listed`.
Only `sub` has `dir` set.
`Scan` reuses `buf` for `sub` and leaves `listed` unchanged.
`Record` appends `listed` onto `recorded`.
`Return` leaves `recorded` as the three prior paths.
`AgedRecordsChildren` says that a done phase has `recorded` equal to the prior paths followed by the children.
`ListedStays` says the owned children stay listed after `buf` is reused.
`formal/Aged.cfg` sets `ReturnAtOnce = FALSE`.
Both invariants are satisfied on that config.
`formal/Aged-broken.cfg` sets `ReturnAtOnce = TRUE`.
The model checker reports a violation of `AgedRecordsChildren` with the three prior paths still recorded.
`formal/Aged-broken.lean` claims that `aged` records none of those children.
Lean rejects that claim.
`formal/Aged-return.lean` claims that an immediate return still appends the children onto the three prior paths.
Lean rejects that claim.
`formal/Aged-borrowed.lean` claims that borrowed children survive the reuse of `buf`.
The same file claims that a drain clearing `recorded` keeps the prior paths.
Lean rejects both claims.
`formal/Aged-replace.lean` claims that replacing `recorded` with the children keeps the prior paths.
The same file claims that a scan clearing `listed` keeps the listed children.
Lean rejects both claims.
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
That config deletes the backup after a landed swap.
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
`decide` rejects `remains_until_the_budget`.
`formal/SettleGrace-broken-fits.lean` adds one millisecond to the deadline.
`decide` rejects `deadline_fits`.
`formal/SettleGrace-broken.lean` samples the deadline before classification.
`decide` rejects `earlyRemaining 400 0 graceBudget = graceBudget` at `SettleGrace-broken.lean:8:2`.
`decide` rejects `remaining 400 400 graceBudget = graceBudget` at `SettleGrace-broken.lean:18:2`.
That Lean run exits 1.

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
The result ignores that zombie.
`ignores_foreign_zombie` says the foreign flag leaves all 16 inputs equal to the three own scans.
A true result means the group is not reported empty.
`exit_between_scans_is_collected` says a confirming zombie look collects an exit the first two looks missed.
`formal/SettleReap-broken-first.lean` ignores the first zombie look.
`decide` rejects `first_zombie_is_collected`.
`formal/SettleReap-broken-live.lean` ignores the live look.
`decide` rejects `live_member_is_not_empty`.
`formal/SettleReap-broken-none.lean` reports a member when none was seen.
`decide` rejects `no_member_is_empty`.
`formal/SettleReap-broken.lean` ignores the confirming look.
`decide` rejects `reapBesideLeader false false true false = true` at `SettleReap-broken.lean:6:2`.
That Lean run exits 1.

`formal/SettleReap.tla` models `reapBesideLeader`.
Membership is `live`, `zombie`, or `absent`.
The phases are the zombie scan, the live scan, the confirming scan, and done.
`Confirm = TRUE` runs the confirming zombie scan.
The passing run generates 15 states, finds 10 distinct states, and reaches depth 4, with no error.
`ExitBetweenScansIsReaped` says an empty report does not leave a zombie unreaped.
`formal/SettleReap-broken.cfg` sets `Confirm = FALSE`.
`OwnChild` stays `TRUE` in that config.
TLC violates `ExitBetweenScansIsReaped` at state 4.
That state has `member = "zombie"`, `phase = "done"`, and `reported = "empty"`.
That TLC run exits 12.
`foreign_zombie_keeps_a_live_member` says a live member stays when the foreign zombie is set.
`formal/SettleReap-broken-ignores.lean` treats a foreign zombie as an empty group.
`decide` rejects `ignores_foreign_zombie` at `SettleReap-broken-ignores.lean:8:2`.
`formal/SettleReap-broken-foreign.lean` treats that zombie as an empty group.
`decide` rejects `reapBesideLeader false true false true = true` at `SettleReap-broken-foreign.lean:6:2`.
That Lean run exits 1.
`formal/SettleReap.tla` uses `OwnChild = TRUE` to skip the foreign zombie.
`LiveParentStays` says an empty report is not a live member.
`formal/SettleReap-broken-foreign.cfg` sets `OwnChild = FALSE`.
TLC violates `LiveParentStays` at state 2.
That state has `member = "live"`, `phase = "done"`, and `reported = "empty"`.
That TLC run exits 12.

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
`decide` rejects `chunk_is_64k`.
`formal/ModuleHash-broken-bytes.lean` halves `moduleByteLimit`.
`decide` rejects `limit_is_16m`.
`formal/ModuleHash-broken-model.lean` sets `modelChunk` to `chunkLen`.
`decide` rejects `model_is_smaller`.
`formal/ModuleHash-broken-empty.lean` refuses an empty file.
`decide` rejects `empty_matches`.
`formal/ModuleHash-broken-overlap.lean` drops the overlap between chunks.
`decide` rejects `overlap_matches`.
`formal/ModuleHash-broken-triple.lean` leaves the file unreplaced.
`decide` rejects `triple_matches`.
`formal/ModuleHash-broken-exact.lean` refuses a file of length 4.
`decide` rejects `exact_model_limit`.
`formal/ModuleHash-broken-every.lean` drops the overlap between chunks.
`decide` rejects `every_file_within_bound`.
`formal/ModuleHash-limit.lean` accepts one byte past the cap.
`decide` rejects `runLate [0, 0, 0, 0, 0] = none` at `ModuleHash-limit.lean:67:2`.
`decide` rejects `one_past_model_limit` with `run [0, 0, 0, 0, 0] = none` at `ModuleHash-limit.lean:73:2`.
That Lean run exits 1.
`formal/ModuleHash.tla` models the same read.
`ChunkLen = 3` stands for the 64 KiB chunk.
`Limit = 4` stands for the 16 MiB cap.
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

`formal/ReparentReport.lean` and `formal/ReparentReport.tla` cover the signal wait in `LATE_WRITER`.
`LATE_WRITER` is the script in `tests/test_child_pgroup_reap_cli.py`.
The worker is the child that `LATE_WRITER` forks.
The C handler writes the pipe that the worker polls when the signal is delivered.
`WorkerReportsReparent` says a finished worker has written its reparent report.
The bound is one worker and one signal.
`formal/ReparentReport.cfg` sets `Wakeup = TRUE` and `WriteReport = TRUE`.
The passing run generates 7 states, finds 5 distinct states, and reaches depth 4, with no error.
`early_delivery_reports` says a signal delivered before the wait produces the report.
`delivery_during_poll_reports` says a signal delivered during the wait produces the report.
`formal/ReparentReport-broken-seen.lean` leaves the pipe empty when the signal arrives early.
`decide` rejects `early_delivery_is_seen`.
`formal/ReparentReport-broken-reports.lean` drops the report after an early signal.
`decide` rejects `(report (enter (deliverEarly armed))).reported = true` at `ReparentReport-broken-reports.lean:39:2`.
`formal/ReparentReport-broken-poll.lean` leaves the worker waiting when the signal arrives during the wait.
`decide` rejects `delivery_during_poll_reports`.
`formal/ReparentReport-broken-lost.lean` ends the wait after the signal is seen.
`decide` rejects `armed_wait_is_not_lost`.
`formal/ReparentReport-broken.cfg` sets `Wakeup = FALSE` and `WriteReport = TRUE`.
TLC violates `WorkerReportsReparent` at state 4.
That state has `phase = "done"`, `reported = FALSE`, `delivered = TRUE`, and `pipe = FALSE`.
That TLC run exits 12.
`formal/ReparentReport-broken-report.cfg` sets `WriteReport = FALSE`.
`Wakeup` stays `TRUE` in that config.
TLC violates `WorkerReportsReparent` at state 4.
That state has `phase = "done"`, `reported = FALSE`, `delivered = TRUE`, and `pipe = TRUE`.
That TLC run exits 12.
`decide` rejects `(lost (enter (deliverEarly bare))).reported = true` at `ReparentReport-broken.lean:39:2`.
That Lean run exits 1.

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
`zen2Cells` holds `4`, `14`, and an absent cell, and `zen4Cells` holds an absent cell, `6`, and `7`.
`seeded_columns` says those targets total 18 and 13.
`seeded_columns_are_grand` says 18 and 13 add to the reported total of `listed`.
`formal/ListSize.cfg` sets `RecordWrite`, `DropLast`, `CountTwice`, `FollowLink`, `CrossDevice`, `BindMount`, and `IncludeAbsent` to `FALSE`.
`WritesNothing` says the listing writes nothing.
`TotalIsSum` says a finished listing totals `4 + 14 + 6 + 7`.
`HardLinkOnce` says the second target's `Demo/1.0` is 6 bytes.
`LinkSkipped` says `Bar/1.0` is 4 bytes and the first target's `Demo/1.0` is 14 bytes.
`MountSkipped` says `Foo/2.0` is 7 bytes.
`BindMountSkipped` says `Foo/2.0` is 7 bytes when that module holds a same-device bind mount.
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
