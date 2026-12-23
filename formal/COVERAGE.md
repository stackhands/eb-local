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

The Temporal Logic of Actions model in `formal/ClosureSwap.tla` covers `performImport` and `dropUnlandedBackup` in `src/closure.zig`.
`PreviousInstallRemains` says the previous install stays on disk after a failed import.
`LiveIsNewAfterExchange` says the live path names the new tree after the exchange.
`formal/ClosureSwap-broken.cfg` sets `KeepLandedBackup = FALSE`.
That config is the cleanup that deleted the backup after a landed swap.
The Temporal Logic of Actions model checker on that config must report a violation of `PreviousInstallRemains`.

The Lean 4 file `formal/ClosureSwap.lean` states that `dropUnlandedBackup` keeps the backup when the swap needs intervention or the swap has landed.
