def graceBudget : Int := 500

def earlyRemaining (now start budget : Int) : Int :=
  (start + budget) - now

theorem early_deadline_keeps_full_budget :
    earlyRemaining 400 0 graceBudget = graceBudget := by
  decide

def graceDeadline (_armed budget : Int) : Int :=
  budget

def remaining (now armed budget : Int) : Int :=
  graceDeadline armed budget - now

theorem remaining_at_arm :
    remaining 400 400 graceBudget = graceBudget := by
  decide
