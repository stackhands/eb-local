def moduleByteLimit : Nat := 8388608

theorem limit_is_16m : moduleByteLimit = 16 * 1024 * 1024 := by
  decide
