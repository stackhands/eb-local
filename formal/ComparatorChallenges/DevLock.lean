import ComparatorChallenges.DevLockModel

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
