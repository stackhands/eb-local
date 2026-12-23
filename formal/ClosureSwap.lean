/-
  Data invariant for dropUnlandedBackup in src/closure.zig.
  The backup is removed only when the swap did not land.
-/

inductive SwapError where
  | refused
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

def dropUnlandedBackup (se : SwapError) (landedStop : Bool) : Bool :=
  if se == SwapError.needsIntervention || landedStop then false else true

theorem landed_stop_keeps_backup (se : SwapError) :
    dropUnlandedBackup se true = false := by
  cases se <;> rfl

theorem needs_intervention_keeps_backup (landedStop : Bool) :
    dropUnlandedBackup SwapError.needsIntervention landedStop = false := by
  cases landedStop <;> rfl

theorem unlanded_failure_drops_backup :
    dropUnlandedBackup SwapError.failed false = true := by
  rfl

theorem unlanded_refusal_drops_backup :
    dropUnlandedBackup SwapError.refused false = true := by
  rfl
