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

theorem every_error_keeps_backup_when_live_changed (se : SwapError) (landedStop : Bool) :
    dropUnlandedBackup se landedStop false = false := by
  cases se <;> cases landedStop <;> rfl

theorem every_error_drops_backup_when_previous_still_live (se : SwapError) (landedStop : Bool) :
    dropUnlandedBackup se landedStop true = true := by
  cases se <;> cases landedStop <;> rfl

theorem landed_stop_keeps_backup (se : SwapError) :
    dropUnlandedBackup se true false = false := by
  cases se <;> rfl

theorem exchanged_needs_intervention_keeps_backup :
    dropUnlandedBackup SwapError.needsIntervention false false = false := by
  rfl

theorem intent_clear_after_exchange_keeps_backup :
    removesBackup intentClearAfterExchange = false := by
  rfl

theorem failed_after_exchange_keeps_backup :
    removesBackup failedAfterExchange = false := by
  rfl

theorem partial_fallback_keeps_backup :
    removesBackup partialFallback = false := by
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
