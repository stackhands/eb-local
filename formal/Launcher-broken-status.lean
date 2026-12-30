def extendLoadStatus (_lmodStatus : Nat) : Nat :=
  1

theorem extend_failed_load_keeps_status :
    extendLoadStatus 99 = 99 := by
  decide
