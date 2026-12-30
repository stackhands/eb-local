import ComparatorChallenges.CwdNameModel

theorem indexed_entry_wins_over_earlier_mount :
    nameInParent 7 [mountEntry, realEntry] = some 2 := by
  decide

theorem mount_is_used_when_index_misses :
    nameInParent 7 [mountEntry] = some 1 := by
  decide

theorem other_device_takes_first_match :
    nameAcrossDevice 7 true [earlyMount, collidingMount] = some 1 := by
  decide
