import ComparatorChallenges.CvmfsexecEntryModel

theorem entry_follows_mount_kind :
    entryChoice true MountKind.system false false = EntryChoice.direct ∧
        entryChoice true MountKind.namespaced false false = EntryChoice.refuse ∧
        entryChoice true MountKind.mountrepo false false = EntryChoice.enter ∧
        entryChoice true MountKind.absent false false = EntryChoice.enter ∧
        entryChoice true MountKind.other false false = EntryChoice.direct := by
  decide

theorem no_opt_in_runs_in_place :
    entryChoice false MountKind.absent false false = EntryChoice.direct ∧
        entryChoice false MountKind.mountrepo true false = EntryChoice.direct := by
  decide

theorem entry_argv_wraps_command :
    entryArgv 10 20 30 [40, 50] = [10, 20, 0, 30, 40, 50] := by
  decide

theorem entry_does_not_reenter :
    entryChoice true MountKind.absent true false = EntryChoice.refuse ∧
        entryChoice true MountKind.mountrepo false true = EntryChoice.refuse ∧
        entryChoice (innerOptedIn (entryArgv 10 20 30 [40])) MountKind.absent true false = EntryChoice.direct := by
  decide

theorem child_status_passes_through :
    launchStatus 37 = 37 ∧ launchStatus 0 = 0 := by
  decide
