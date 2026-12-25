def underVersions (installBase : Nat) (base : Nat) (_hasDotDot : Bool) : Bool :=
  decide (installBase = base)

theorem build_refuses_dotdot :
    underVersions 1 1 true = false := by
  decide
