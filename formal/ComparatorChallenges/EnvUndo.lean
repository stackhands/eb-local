import ComparatorChallenges.EnvUndoModel

open EbLocal

theorem undo_restores_unchanged (o a : Val) :
    undo { original := o, applied := a, current := a } = o := by
  sorry

theorem undo_keeps_later_change (o a c : Val) (h : (c == a) = false) :
    undo { original := o, applied := a, current := c } = c := by
  sorry

theorem undo_reports_later_change (o a c : Val) :
    reported { original := o, applied := a, current := c } = (c != a) := by
  sorry

theorem undo_is_idempotent (o a c : Val) :
    undo { original := o, applied := a, current := undo { original := o, applied := a, current := c } } = undo { original := o, applied := a, current := c } := by
  sorry
