import ComparatorChallenges.ProbeTextModel

theorem quoted_format_character_is_escaped :
    quote [.plain, .format, .wide] = [.plain, .escapedFormat, .wide] := by
  decide

theorem stderr_replaces_invalid_byte :
    stderr [.plain, .invalid] = [.plain, .surrogate] ∧
    stdout [.plain, .invalid] = [.plain, .invalid] := by
  decide

theorem usage_width_counts_code_points :
    usageWidth [.wide, .wide, .plain] = 3 := by
  decide
