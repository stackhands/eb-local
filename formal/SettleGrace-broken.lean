def graceBudget : Int := 500

def earlyRemaining (now start budget : Int) : Int :=
  (start + budget) - now

theorem early_deadline_keeps_full_budget :
    earlyRemaining 400 0 graceBudget = graceBudget := by
  decide
