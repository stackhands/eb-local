import ComparatorChallenges.EnvUndoModel

open EbLocal

theorem undo_restores_unchanged (o a : Val) :
    undo { original := o, applied := a, current := a } = o := o, applied := a, current := a } = o := by
  cases o <;> cases a <;> rfl

theorem undo_keeps_later_change (o a c : Val) (h : (c == a) = false) :
    undo { original := o, applied := a, current := c } = c := o, applied := a, current := c } = c := by
  cases o <;> cases a <;> cases c <;> first | rfl | exact absurd h (by decide)

theorem undo_reports_later_change (o a c : Val) :
    reported { original := o, applied := a, current := c } = (c != a) := o, applied := a, current := c } = (c != a) := by
  cases o <;> cases a <;> cases c <;> rfl

theorem undo_is_idempotent (o a c : Val) :
    undo { original := o, applied := a, current := undo { original := o, applied := a, current := c } } = undo { original := o, applied := a, current := c } := o, applied := a, current := undo { original := o, applied := a, current := c } } = undo { original := o, applied := a, current := c } := by
  cases o <;> cases a <;> cases c <;> rfl
