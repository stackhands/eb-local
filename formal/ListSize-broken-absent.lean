def reportedTotal (xs : List Nat) : Nat :=
  xs.foldl (fun a b => a + b) 0

def present : List (Option Nat) → List Nat
  | [] => []
  | none :: xs => 1 :: present xs
  | some n :: xs => n :: present xs

def zen2Cells : List (Option Nat) := [some 4, some 14, none]

def zen4Cells : List (Option Nat) := [none, some 6, some 7]

theorem seeded_columns :
    reportedTotal (present zen2Cells) = 18 ∧ reportedTotal (present zen4Cells) = 13 := by
  decide
