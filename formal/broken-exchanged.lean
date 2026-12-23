/-
  Broken dropUnlandedBackup for src/closure.zig.
  This variant removes the backup whenever landedStop is false.
  exchanged_needs_intervention_keeps_backup must fail.
-/

inductive SwapError where
  | refused
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

def dropUnlandedBackup (se : SwapError) (landedStop : Bool) (previousStillLive : Bool) : Bool :=
  let _ := se
  let _ := previousStillLive
  !landedStop

theorem exchanged_needs_intervention_keeps_backup :
    dropUnlandedBackup SwapError.needsIntervention false false = false := by
  decide
