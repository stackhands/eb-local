/-
  Broken dropUnlandedBackup for src/closure.zig.
  This variant keeps the backup when the swap failed before a rename.
  unlanded_failure_drops_backup must fail.
-/

inductive SwapError where
  | refused
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

def dropUnlandedBackup (se : SwapError) (landedStop : Bool) (previousStillLive : Bool) : Bool :=
  let _ := previousStillLive
  if se == SwapError.failed || landedStop then false else true

theorem unlanded_failure_drops_backup :
    dropUnlandedBackup SwapError.failed false true = true := by
  decide
