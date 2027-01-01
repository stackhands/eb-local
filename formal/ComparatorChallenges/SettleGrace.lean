import ComparatorChallenges.SettleGraceModel

theorem remaining_at_arm :
    remaining 400 400 graceBudget = graceBudget := by
  decide

theorem remains_until_the_budget :
    (400 < graceDeadline 400 graceBudget) = true ∧
      (400 + graceBudget - 1 < graceDeadline 400 graceBudget) = true ∧
      (400 + graceBudget < graceDeadline 400 graceBudget) = false := by
  decide

theorem deadline_fits (armed budget : Int)
    (ha : 0 ≤ armed) (hb : 0 ≤ budget) (h : armed ≤ maxMillis - budget) :
    graceDeadline armed budget - armed = budget ∧
      0 ≤ graceDeadline armed budget ∧
      graceDeadline armed budget ≤ maxMillis := by
  simp [graceDeadline]
  omega
