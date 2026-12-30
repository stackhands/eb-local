def underVersions (installBase : Nat) (base : Nat) (hasDotDot : Bool) : Bool :=
  !hasDotDot || decide (installBase = base)

theorem build_refuses_outside_versions :
    underVersions 2 1 false = false := by
  decide
