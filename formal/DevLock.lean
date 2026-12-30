/-
src/envapply.zig
staticCache
staticProbe
staticExport
lockedBody
-/

structure Dev where
  shell : Bool
  assigned : Bool
  lockLoaded : Bool
  staticExported : Bool
  restored : Bool
  deriving DecidableEq, Repr

def start : Dev := { shell := false, assigned := false, lockLoaded := false, staticExported := false, restored := false }

def cache (ok : Bool) (d : Dev) : Dev :=
  if ok then d else d

def afterCache (ok : Bool) (d : Dev) : Dev :=
  if ok then { d with assigned := true } else d

def lockStep (cpu : Bool) (version : Bool) (d : Dev) : Dev :=
  if cpu && version then { d with lockLoaded := true } else d

def probe (ok : Bool) (before : Dev) (after : Dev) : Dev :=
  if ok then { after with staticExported := true } else { before with restored := true }

theorem cache_refusal_skips_assign :
    (afterCache false start).assigned = false := by
  decide

theorem cpu_mismatch_skips_lock :
    (lockStep false true (afterCache true start)).lockLoaded = false := by
  decide

theorem version_mismatch_skips_lock :
    (lockStep true false (afterCache true start)).lockLoaded = false := by
  decide

theorem probe_failure_restores :
    (probe false start (lockStep true true (afterCache true start))).restored = true ∧
        (probe false start (lockStep true true (afterCache true start))).staticExported = false := by
  decide

theorem match_loads_lock :
    (lockStep true true (afterCache true start)).lockLoaded = true := by
  decide

theorem apply_starts_no_shell :
    (cache true start).shell = false := by
  decide
