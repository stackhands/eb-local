import ComparatorChallenges.VersionClassModel

theorem spelled_version_matches_zig (loc : Locale) (v : List Byte) :
    shellVersion .spelled loc v = zigVersionOk v := by
  unfold shellVersion zigVersionOk
  congr 1
  funext b
  cases b <;> cases loc <;> rfl

theorem spelled_variant_matches_zig (loc : Locale) (v : List Byte) :
    shellVariant .spelled loc v = zigVariantOk v := by
  unfold shellVariant zigVariantOk
  congr 1
  funext b
  cases b <;> cases loc <;> rfl

theorem utf8_nonascii_version_is_refused :
    shellVersion .spelled .utf8 [.nonAscii] = false ∧ zigVersionOk [.nonAscii] = false := by
  decide

theorem utf8_nonascii_variant_is_refused :
    shellVariant .spelled .utf8 [.nonAscii] = false ∧ zigVariantOk [.nonAscii] = false := by
  decide

theorem ascii_version_is_kept :
    shellVersion .spelled .utf8 [.ascii, .ascii] = true ∧ zigVersionOk [.ascii, .ascii] = true := by
  decide
