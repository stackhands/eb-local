/-
  Broken dropUnlandedBackup for src/closure.zig.
  This variant keeps the backup on every NeedsIntervention.
  needs_intervention_before_rename_drops_backup must fail.
-/

inductive SwapError where
  | refused
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

def dropUnlandedBackup (se : SwapError) (landedStop : Bool) (previousStillLive : Bool) : Bool :=
  let _ := previousStillLive
  if se == SwapError.needsIntervention || landedStop then false else true

theorem needs_intervention_before_rename_drops_backup :
    dropUnlandedBackup SwapError.needsIntervention false true = true := by
  decide
