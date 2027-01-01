import ComparatorChallenges.SiteShimModel

theorem shim_keeps_argv :
    (delegate true [1, 2, 3]).argv = [1, 2, 3] := by
  decide

theorem shim_runs_zig :
    (delegate true [1]).target = .zig := by
  decide

theorem missing_binary_has_no_bash_fallback :
    (delegate false [1]).target = .none ∧ (delegate false [1]).status = 127 := by
  decide

theorem setting_strips_quotes :
    setting [34, 47, 108, 34] = [47, 108] := by
  decide

theorem under_repo_needs_slash :
    underRepo [47, 99] [47, 99, 47, 98] = true ∧ underRepo [47, 99] [47, 99, 120, 47, 98] = false := by
  decide

theorem failure_tally_exits_nonzero :
    failStatus 0 = 0 ∧ failStatus 2 = 1 := by
  decide

theorem release_refuses_same_version :
    releaseAccepted 7 7 = false ∧ releaseAccepted 7 8 = true := by
  decide

theorem mask_keeps_only_profile_bits :
    keptHwcap 15 5 = 5 ∧ Nat.land (keptHwcap 15 5) (Nat.xor 5 15) = 0 := by
  decide

theorem scratch_removed_on_exit :
    (finish { scratch := true, done := false }).scratch = false := by
  decide
