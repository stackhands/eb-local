import ComparatorChallenges.SessionEnvModel

theorem session_env_survives_narrowed_path (recorded : Nat) :
    sessionEnv recorded false = some recorded := by
  sorry

theorem session_env_keeps_recorded (recorded : Nat) (pathHasEnv : Bool) :
    sessionEnv recorded pathHasEnv = some recorded := by
  sorry
