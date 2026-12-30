import ComparatorChallenges.OptionDigitsModel

theorem unicode_negative_number_is_value :
    negativeNumber [.unicode] = true ∧
    negativeNumber [.ascii, .unicode] = true ∧
    negativeNumber [.other] = false ∧
    negativeNumber [] = false := by
  sorry

theorem single_underscore_separates_columns :
    columns [.digit 8, .sep, .digit 0] = some 80 ∧
    columns [.digit 8, .sep, .sep, .digit 0] = none ∧
    columns [.sep, .digit 8] = none ∧
    columns [.digit 8, .sep] = none := by
  sorry

theorem columns_overflow_saturates :
    saturate 99999 = columnCap ∧ saturate 80 = 80 := by
  sorry

theorem fuzz_artifact_keeps_coverage :
    coverageReady fuzzArtifact = true := by
  sorry
