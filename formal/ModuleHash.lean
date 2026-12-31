import ComparatorChallenges.ModuleHashModel

theorem chunk_is_64k : chunkLen = 64 * 1024 := by
  decide

theorem limit_is_16m : moduleByteLimit = 16 * 1024 * 1024 := by
  decide

theorem model_is_smaller :
    modelChunk < chunkLen ∧ modelLimit < moduleByteLimit := by
  decide

theorem empty_matches : run [] = some (spec []) := by
  decide

theorem straddle_matches : run [0, 0, 1, 1] = some (spec [0, 0, 1, 1]) := by
  decide

theorem overlap_matches : run [1, 1, 1, 1] = some (spec [1, 1, 1, 1]) := by
  decide

theorem triple_matches : run [1, 1, 1] = some (spec [1, 1, 1]) := by
  decide

theorem exact_model_limit : run [0, 0, 0, 0] = some (spec [0, 0, 0, 0]) := by
  decide

theorem one_past_model_limit : run [0, 0, 0, 0, 0] = none := by
  decide

theorem every_file_within_bound : (through 5).all agrees = true := by
  decide
