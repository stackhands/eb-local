/-
  Data invariant for dropUnlandedBackup in src/closure.zig.
  true means the backup directory is removed.
  The backup is removed when the previous install is still the live directory.
  It stays when that directory is no longer the previous install.
-/

inductive SwapError where
  | refused
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

def dropUnlandedBackup (se : SwapError) (landedStop : Bool) (previousStillLive : Bool) : Bool :=
  let retained := se == SwapError.needsIntervention || landedStop
  if retained && !previousStillLive then false else true

theorem landed_stop_keeps_backup (se : SwapError) :
    dropUnlandedBackup se true false = false := by
  cases se <;> rfl

theorem exchanged_needs_intervention_keeps_backup :
    dropUnlandedBackup SwapError.needsIntervention false false = false := by
  rfl

theorem needs_intervention_before_rename_drops_backup :
    dropUnlandedBackup SwapError.needsIntervention false true = true := by
  rfl

theorem unlanded_failure_drops_backup :
    dropUnlandedBackup SwapError.failed false true = true := by
  rfl

theorem unlanded_refusal_drops_backup :
    dropUnlandedBackup SwapError.refused false true = true := by
  rfl
