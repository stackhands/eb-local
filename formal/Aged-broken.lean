structure Child where
  newest : Nat
  dir : Bool
  deriving DecidableEq, Repr

def agedKeeps (c : Child) (cutoff : Nat) : Bool :=
  decide (cutoff < c.newest)

def agedRecords (children : List Child) (cutoff : Nat) : List Child :=
  children.filter (fun c => agedKeeps c cutoff)

def cleanChildren : List Child :=
  [{ newest := 1, dir := false }, { newest := 1, dir := false }, { newest := 1, dir := true }]

theorem aged_records_clean_children :
    agedRecords cleanChildren 2 = cleanChildren := by
  decide
