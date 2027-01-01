import ComparatorChallenges.LauncherModel

theorem build_restores_kept_value :
    (afterLoad sample 2).current = sample.saved := by
  decide

theorem build_refuses_outside_versions :
    underVersions 2 1 false = false := by
  decide

theorem build_refuses_dotdot :
    underVersions 1 1 true = false := by
  decide

theorem extend_refuses_outside_root :
    extendInside 1 2 false = false := by
  decide

theorem extend_slash_root_accepts_absolute :
    extendRootInside true true 1 2 false = true := by
  decide

theorem extend_failed_load_keeps_status :
    extendLoadStatus 99 = 99 := by
  decide

theorem extend_load_hides_plan_check :
    (extendBeforeLoad ["PATH"]).contains "eb_local_plan_check" = false := by
  simp [extendBeforeLoad]

theorem restore_reports_stderr :
    restoreStderr [4, 5] = [4, 5] := by
  decide
