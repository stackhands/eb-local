def graceBudget : Int := 500

def maxMillis : Int := 9223372036854775807

def graceDeadline (armed budget : Int) : Int :=
  armed + budget + 1

def remaining (now armed budget : Int) : Int :=
  graceDeadline armed budget - now

theorem remaining_at_arm :
    remaining 400 400 graceBudget = graceBudget := by
  decide

theorem deadline_fits (armed budget : Int)
    (ha : 0 ≤ armed) (hb : 0 ≤ budget) (h : armed ≤ maxMillis - budget) :
    graceDeadline armed budget - armed = budget ∧
      0 ≤ graceDeadline armed budget ∧
      graceDeadline armed budget ≤ maxMillis := by
  simp [graceDeadline]
  omega
