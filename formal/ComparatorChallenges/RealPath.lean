import ComparatorChallenges.RealPathModel

theorem loop_remainder_stays_lexical :
    loopRemainder [.up, .link] = [.link] ∧
    loopRemainder [] = [.loop] ∧
    loopRemainder [.up] = [] := by
  sorry

theorem parent_steps_keep_their_count :
    climb [.up, .up] = [.up, .up] ∧
    climb [.up, .up, .up] = [.up, .up, .up] ∧
    climb [.down, .up, .up, .up] = [.up, .up] := by
  sorry

theorem long_directory_is_rebuilt :
    cwdSource .tooLong = .rebuilt ∧ cwdSource .fits = .syscall := by
  sorry
