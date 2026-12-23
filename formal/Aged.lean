structure Child where
  newest : Nat
  dir : Bool
  deriving DecidableEq, Repr

def agedKeeps (c : Child) (cutoff : Nat) : Bool :=
  decide (c.newest < cutoff)

def agedRecords (children : List Child) (cutoff : Nat) : List Child :=
  children.filter (fun c => agedKeeps c cutoff)

theorem aged_keeps_older (c : Child) (cutoff : Nat) (h : c.newest < cutoff) :
    agedKeeps c cutoff = true := by
  simp [agedKeeps, h]

theorem aged_skips_newer (c : Child) (cutoff : Nat) (h : cutoff ≤ c.newest) :
    agedKeeps c cutoff = false := by
  simp [agedKeeps]
  omega

def cleanChildren : List Child :=
  [{ newest := 1, dir := false }, { newest := 1, dir := false }, { newest := 1, dir := true }]

theorem aged_records_clean_children :
    agedRecords cleanChildren 2 = cleanChildren := by
  decide

theorem aged_records_sub :
    (agedRecords cleanChildren 2).any (fun c => c.dir) = true := by
  decide
