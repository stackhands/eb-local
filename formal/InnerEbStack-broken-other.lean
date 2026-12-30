def innerEbStack (resolved : Nat) : Option Nat := some (resolved + 1)

def innerSkips (resolved : Nat) : Bool := (innerEbStack resolved).isNone

theorem inner_path_holds_resolved_eb_stack :
    innerEbStack 7 = some 7 := by
  decide

theorem inner_run_has_no_skip :
    innerSkips 7 = false := by
  decide
