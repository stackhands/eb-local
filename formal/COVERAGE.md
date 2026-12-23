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

`formal/DirBuffer-broken.cfg` sets `CopyName = FALSE` and `ReuseBuffer = FALSE`.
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
`formal/Aged-broken.lean` claims that `aged` records none of those children.
Lean rejects that claim.
`formal/Aged-broken.cfg` sets `RecordChildren = FALSE`.
The model checker reports a violation of `AgedRecordsChildren`.
The `lean --version` run in `formal/` must report Lean 4.34.1.
