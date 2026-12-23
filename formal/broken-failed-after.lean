/-
  Broken dropUnlandedBackup for src/closure.zig.
  This variant removes the backup for Failed and Refused without comparing the live device and inode.
  The exchange has happened, and swapDirectories then returns Failed.
  failed_after_exchange_keeps_backup must fail.
-/

inductive SwapError where
  | refused
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

def dropUnlandedBackup (se : SwapError) (landedStop : Bool) (previousStillLive : Bool) : Bool :=
  let retained := se == SwapError.needsIntervention || landedStop
  if retained && !previousStillLive then false else true

structure SwapOutcome where
  err : SwapError
  landedStop : Bool
  previousStillLive : Bool
  deriving DecidableEq, Repr

/-- The exchange succeeds, and swapDirectories then returns Failed.
    landedStop stays false, and the live path is the incoming tree. -/
def failedAfterExchange : SwapOutcome :=
  { err := SwapError.failed, landedStop := false, previousStillLive := false }

def removesBackup (o : SwapOutcome) : Bool :=
  dropUnlandedBackup o.err o.landedStop o.previousStillLive

theorem failed_after_exchange_keeps_backup :
    removesBackup failedAfterExchange = false := by
  decide
