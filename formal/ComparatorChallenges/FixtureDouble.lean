import ComparatorChallenges.FixtureDoubleModel

theorem control_install_is_honoured :
    installPath { control := some 7, cvmfs := true, software := 3 } = 7 := by
  decide

theorem cvmfs_install_uses_software :
    installPath { control := none, cvmfs := true, software := 3 } = 3 := by
  decide

theorem load_starts_no_shell :
    fixtureOps.all (fun op => !startsShell op) = true := by
  decide
