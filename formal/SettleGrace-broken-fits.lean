def maxMillis : Int := 9223372036854775807

def graceDeadline (armed budget : Int) : Int :=
  armed + budget + 1

theorem deadline_fits :
    graceDeadline 0 0 - 0 = 0 ∧
      0 ≤ graceDeadline 0 0 ∧
      graceDeadline 0 0 ≤ maxMillis := by
  decide
