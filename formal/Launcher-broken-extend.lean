def extendInside (root install : Nat) (hasDotDot : Bool) : Bool :=
  !hasDotDot || decide (install = root)

theorem extend_refuses_outside_root :
    extendInside 1 2 false = false := by
  decide
