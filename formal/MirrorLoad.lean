import ComparatorChallenges.MirrorLoadModel

theorem mirror_load_starts_no_shell :
    (lmodLoad 0 [.set "EBROOTGCC" "/opt/gcc"]).shell = false := by
  decide

theorem mirror_load_applies_in_order :
    (lmodLoad 0 [.set "ROOT" "/opt", .set "ROOT" "/opt/gcc"]).env = [("ROOT", "/opt/gcc")] := by
  decide

theorem mirror_load_unsets :
    (lmodLoad 0 [.set "OLD" "1", .unset "OLD"]).env = [] := by
  decide

theorem mirror_load_reports_last_error :
    (lmodLoad 0 [.set "__LMOD_LAST_ERROR" "missing"]).reported = true := by
  simp [lmodLoad, lastError]

theorem mirror_load_reports_nonzero :
    (lmodLoad 1 [.set "ROOT" "/opt"]).reported = true := by
  decide

theorem mirror_load_reports_success :
    (lmodLoad 0 [.set "ROOT" "/opt"]).reported = false := by
  decide
