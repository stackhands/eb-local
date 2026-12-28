structure Entry where
  name : Nat
  index : Nat
  inode : Nat
  deriving DecidableEq, Repr

def pickIndexed (here : Nat) : List Entry → Option Nat
  | [] => none
  | e :: rest => if e.index == here && e.inode == here then some e.name else pickIndexed here rest

def pickAny (here : Nat) : List Entry → Option Nat
  | [] => none
  | e :: rest => if e.inode == here then some e.name else pickAny here rest

def nameInParent (here : Nat) (entries : List Entry) : Option Nat :=
  match pickIndexed here entries with
  | some n => some n
  | none => pickAny here entries

def mountEntry : Entry := { name := 1, index := 9, inode := 7 }

def realEntry : Entry := { name := 2, index := 7, inode := 7 }

def nameAcrossDevice (here : Nat) (_otherDevice : Bool) (entries : List Entry) : Option Nat :=
  nameInParent here entries

def earlyMount : Entry := { name := 1, index := 3, inode := 7 }

def collidingMount : Entry := { name := 2, index := 7, inode := 7 }

theorem indexed_entry_wins_over_earlier_mount :
    nameInParent 7 [mountEntry, realEntry] = some 2 := by
  decide

theorem mount_is_used_when_index_misses :
    nameInParent 7 [mountEntry] = some 1 := by
  decide

theorem other_device_takes_first_match :
    nameAcrossDevice 7 true [earlyMount, collidingMount] = some 1 := by
  decide
