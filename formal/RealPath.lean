/-
src/readiness.zig
realPath
joinReal
currentDir
-/

import ComparatorChallenges.RealPathModel

theorem loop_remainder_stays_lexical :
    loopRemainder [.up, .link] = [.link] ∧
    loopRemainder [] = [.loop] ∧
    loopRemainder [.up] = [] := by
  have _witness : loopRemainder [.link] = [.loop, .link] := by
    decide
  decide

theorem parent_steps_keep_their_count :
    climb [.up, .up] = [.up, .up] ∧
    climb [.up, .up, .up] = [.up, .up, .up] ∧
    climb [.down, .up, .up, .up] = [.up, .up] := by
  have _witness : climb [.up, .up] = [.up, .up] := by
    decide
  decide

theorem long_directory_is_rebuilt :
    cwdSource .tooLong = .rebuilt ∧ cwdSource .fits = .syscall := by
  have _witness : cwdSource .tooLong = .rebuilt := by
    decide
  decide
