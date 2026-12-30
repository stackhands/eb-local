def graceBudget : Int := 500

def graceDeadline (armed budget : Int) : Int :=
  armed + budget - 1

theorem remains_until_the_budget :
    (400 < graceDeadline 400 graceBudget) = true ∧
      (400 + graceBudget - 1 < graceDeadline 400 graceBudget) = true ∧
      (400 + graceBudget < graceDeadline 400 graceBudget) = false := by
  decide
