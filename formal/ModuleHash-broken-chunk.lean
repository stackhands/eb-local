def chunkLen : Nat := 32768

theorem chunk_is_64k : chunkLen = 64 * 1024 := by
  decide
