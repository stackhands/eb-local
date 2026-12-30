def extendInside (root install : Nat) (hasDotDot : Bool) : Bool :=
  !hasDotDot && decide (install = root)

def extendRootInside (_rootSlash _absolute : Bool) (root install : Nat) (hasDotDot : Bool) : Bool :=
  extendInside root install hasDotDot

theorem extend_slash_root_accepts_absolute :
    extendRootInside true true 1 2 false = true := by
  decide
