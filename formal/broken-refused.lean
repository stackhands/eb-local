/-
  Broken dropUnlandedBackup for src/closure.zig.
  This variant keeps the backup when the swap is refused before a rename.
  unlanded_refusal_drops_backup must fail.
-/

inductive SwapError where
  | refused
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

def dropUnlandedBackup (se : SwapError) (landedStop : Bool) (previousStillLive : Bool) : Bool :=
  let _ := previousStillLive
  if se == SwapError.refused || landedStop then false else true

theorem unlanded_refusal_drops_backup :
    dropUnlandedBackup SwapError.refused false true = true := by
  decide
