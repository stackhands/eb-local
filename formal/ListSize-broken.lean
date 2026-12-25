def sumOf : List Nat → Nat
  | [] => 0
  | x :: xs => x + sumOf xs

def listed : List Nat := [4, 14, 6, 7]

def reportedTotal (xs : List Nat) : Nat :=
  xs.headD 0

theorem reported_total_is_sum :
    reportedTotal listed = 4 + 14 + 6 + 7 := by
  decide

theorem foldl_add (xs : List Nat) (a : Nat) :
    xs.foldl (fun acc b => acc + b) a = a + sumOf xs := by
  induction xs generalizing a with
  | nil => rfl
  | cons x rest ih =>
    simp [List.foldl, sumOf, ih]
    omega

theorem reported_total_is_sum_any (xs : List Nat) :
    reportedTotal xs = sumOf xs := by
  simp [reportedTotal, foldl_add]
