/-
  Broken dropUnlandedBackup for src/closure.zig.
  This variant removes the backup whenever landedStop is false.
  The exchange has happened, and unlinkIntent then fails.
  intent_clear_after_exchange_keeps_backup must fail.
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

structure SwapOutcome where
  err : SwapError
  landedStop : Bool
  previousStillLive : Bool
  deriving DecidableEq, Repr

/-- The exchange succeeds, and unlinkIntent then fails with NeedsIntervention.
    landedStop stays false, and the live path is the incoming tree. -/
def intentClearAfterExchange : SwapOutcome :=
  { err := SwapError.needsIntervention, landedStop := false, previousStillLive := false }

def removesBackup (o : SwapOutcome) : Bool :=
  dropUnlandedBackup o.err o.landedStop o.previousStillLive

theorem intent_clear_after_exchange_keeps_backup :
    removesBackup intentClearAfterExchange = false := by
  decide
