/-
tests/test_zero_skips.py
path_with_eb_stack, test_overlay_real_eb_stack_runs_from_path_with_zero_skips
-/

def innerEbStack (resolved : Nat) : Option Nat := some resolved

def innerSkips (resolved : Nat) : Bool := (innerEbStack resolved).isNone
