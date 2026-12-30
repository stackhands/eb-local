import ComparatorChallenges.EnvApplyModel

theorem pure_clears_loader :
    (prelude true true start).loader = false := by
  decide

theorem guard_failure_skips_extend :
    (prelude false false start).extend = false := by
  decide

theorem apply_starts_no_shell :
    (prelude false true start).shell = false := by
  decide

theorem assignment_stays_unexported :
    (assignLocal start).localAssign = false := by
  decide

theorem probe_failure_restores :
    probe false start (prelude false true start) = start := by
  decide
