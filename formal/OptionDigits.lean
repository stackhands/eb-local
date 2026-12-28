/-
src/readiness.zig, build.zig
isNegativeNumber, columnCount, fuzz
-/

import ComparatorChallenges.OptionDigitsModel

theorem unicode_negative_number_is_value :
    negativeNumber [.unicode] = true ∧
    negativeNumber [.ascii, .unicode] = true ∧
    negativeNumber [.other] = false ∧
    negativeNumber [] = false := by
  have _witness : negativeNumber [.ascii] = true := by
    decide
  decide

theorem single_underscore_separates_columns :
    columns [.digit 8, .sep, .digit 0] = some 80 ∧
    columns [.digit 8, .sep, .sep, .digit 0] = none ∧
    columns [.sep, .digit 8] = none ∧
    columns [.digit 8, .sep] = none := by
  have _witness : columns [.digit 4, .sep, .digit 2] = some 42 := by
    decide
  decide

theorem columns_overflow_saturates :
    saturate 99999 = columnCap ∧ saturate 80 = 80 := by
  have _witness : saturate 1001 = columnCap := by
    decide
  decide

theorem fuzz_artifact_keeps_coverage :
    coverageReady fuzzArtifact = true := by
  have _witness : coverageReady ⟨false, true⟩ = true := by
    decide
  decide
