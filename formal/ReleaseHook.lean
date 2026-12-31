import ComparatorChallenges.ReleaseHookModel

theorem release_hook_runs_this_tree (before : Binary) (pathBinary : Bool) :
    releaseHook true true before pathBinary = .tree := by
  cases before <;> cases pathBinary <;> decide

theorem release_hook_stops_without_build (zigPresent buildOk : Bool) (before : Binary) (pathBinary : Bool) :
    zigPresent = false ∨ buildOk = false → releaseHook zigPresent buildOk before pathBinary = .stopped := by
  cases zigPresent <;> cases buildOk <;> cases before <;> cases pathBinary <;> decide
