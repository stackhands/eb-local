def sessionEnv (recorded : Nat) (pathHasEnv : Bool) : Option Nat :=
  if pathHasEnv then some recorded else none

theorem session_env_survives_narrowed_path (recorded : Nat) :
    sessionEnv recorded false = some recorded := by
  have _witness : sessionEnv 7 false = some 7 := by
    decide
  rfl

theorem session_env_keeps_recorded (recorded : Nat) (pathHasEnv : Bool) :
    sessionEnv recorded pathHasEnv = some recorded := by
  have _witness : sessionEnv 7 true = some 7 := by
    decide
  rfl
