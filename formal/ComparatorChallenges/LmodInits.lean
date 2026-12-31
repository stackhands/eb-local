import ComparatorChallenges.LmodInitsModel

theorem doctor_eessi_is_locate_eessi :
    lmodInitsEessi .dotdot .plain = eessiInit .dotdot .plain := by
  decide

theorem rejected_repo_is_absent :
    eessiInit .dotdot .plain = .absent := by
  decide

theorem rejected_version_is_absent :
    eessiInit .plain .dotdot = .absent ∧ eessiInit .plain .slash = .absent := by
  decide

theorem leading_dot_version_is_absent :
    eessiInit .plain .leadingDot = .absent := by
  decide

theorem unset_values_use_defaults :
    eessiInit .unset .unset = .eessi .plain .plain := by
  decide

theorem failure_lists_located_order :
    failureListing false .plain .leadingDot = [.absent, .host, .profile] := by
  decide

theorem failure_lists_named_order :
    failureListing true .dotdot .plain = [.host, .absent, .profile] := by
  decide

theorem doctor_skips_absent_eessi :
    doctorNames (order false (lmodInitsEessi .plain .leadingDot)) [.eessi .plain .plain, .host] = .host := by
  decide

theorem doctor_names_first_defining_init :
    doctorNames (order false (lmodInitsEessi .plain .plain)) [.eessi .plain .plain, .host] = .eessi .plain .plain := by
  decide

theorem replay_failure_lists_recorded_order :
    replayListing (order false (eessiInit .plain .plain)) (order false (eessiInit .plain .dotdot)) = [.eessi .plain .plain, .host, .profile] := by
  decide
