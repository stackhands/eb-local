import ComparatorChallenges.Model

theorem octal_escape_decodes :
    unescape [92, 48, 52, 48] = [32] ∧
    unescape [92, 51, 55, 55] = [255] ∧
    unescape [92, 52, 48, 48] = [256] ∧
    unescape [92, 48, 56] = [92, 48, 56] := by
  sorry


theorem under_stops_at_component_boundary (x y : Nat) :
    under [x, y] [x] = true ∧ under [x] [x] = true ∧ under [x] [x, y] = false := by
  sorry


theorem two_slash_root_stays_open :
    commonUnder [47, 47, 97, 47, 98] [47, 47, 97] = false ∧
    commonUnder [47, 47, 97] [47, 47, 97] = false ∧
    commonUnder [47, 47, 97, 47, 98] [47, 97] = true ∧
    commonUnder [47, 97, 47, 98] [47, 97] = true ∧
    commonUnder [47, 97, 98] [47, 97] = false := by
  sorry


theorem later_equal_mount_wins :
    pick [⟨2, false⟩, ⟨2, true⟩] = some ⟨2, true⟩ ∧
    pick [⟨3, true⟩, ⟨2, false⟩] = some ⟨3, true⟩ ∧
    pick [⟨1, false⟩, ⟨3, true⟩, ⟨2, false⟩] = some ⟨3, true⟩ := by
  sorry


theorem fuse_cvmfs_is_cvmfs (src : Src) :
    isCvmfs .cvmfs src = true ∧
    isCvmfs .fuseCvmfs src = true ∧
    isCvmfs .fuse src = (src != .other) ∧
    isCvmfs .other src = false := by
  sorry


theorem local_before_upstream_passes (l u : Nat) :
    precedenceStatus (some l) (some u) = (if l < u then 0 else 1) ∧
    precedenceStatus none (some u) = 1 ∧
    precedenceStatus (some l) none = 0 := by
  sorry


theorem empty_option_exits_two (repoEmpty prefixEmpty : Bool) :
    emptyStatus repoEmpty prefixEmpty = 2 ↔ (repoEmpty = true ∨ prefixEmpty = true) := by
  sorry
