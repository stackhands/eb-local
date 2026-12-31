/-
src/closure.zig
dropUnlandedBackup
-/

inductive SwapError where
  | refused
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

def dropUnlandedBackup (se : SwapError) (landedStop : Bool) (previousStillLive : Bool) : Bool :=
  let _ := se
  let _ := landedStop
  previousStillLive

structure SwapOutcome where
  err : SwapError
  landedStop : Bool
  previousStillLive : Bool
  deriving DecidableEq, Repr

def intentClearAfterExchange : SwapOutcome :=
  { err := SwapError.needsIntervention, landedStop := false, previousStillLive := false }

def failedAfterExchange : SwapOutcome :=
  { err := SwapError.failed, landedStop := false, previousStillLive := false }

def partialFallback : SwapOutcome :=
  { err := SwapError.needsIntervention, landedStop := false, previousStillLive := false }

def removesBackup (o : SwapOutcome) : Bool :=
  dropUnlandedBackup o.err o.landedStop o.previousStillLive
