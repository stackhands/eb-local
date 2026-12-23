/-
  Broken dropUnlandedBackup for src/closure.zig.
  This variant removes the backup after the swap has landed.
  landed_stop_keeps_backup must fail.
-/

inductive SwapError where
  | refused
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

def dropUnlandedBackup (se : SwapError) (landedStop : Bool) (previousStillLive : Bool) : Bool :=
  let _ := se
  let _ := landedStop
  let _ := previousStillLive
  true

theorem landed_stop_keeps_backup (se : SwapError) :
    dropUnlandedBackup se true false = false := by
  cases se <;> decide
