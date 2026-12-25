inductive Node where
  | reg (dev ino size : Nat)
  | link (size : Nat)
  | dir (dev ino : Nat)
  | otherDev (size : Nat)
  deriving DecidableEq, Repr

def addFile (seen : List (Nat × Nat)) (dev ino size : Nat) : Nat × List (Nat × Nat) :=
  let key := (dev, ino)
  if seen.contains key then (0, seen) else (size, key :: seen)

def moduleBytesGo (seen : List (Nat × Nat)) (acc : Nat) : List Node → Nat
  | [] => acc
  | .link _ :: rest => moduleBytesGo seen acc rest
  | .otherDev size :: rest => moduleBytesGo seen (acc + size) rest
  | .dir _ _ :: rest => moduleBytesGo seen acc rest
  | .reg dev ino size :: rest =>
    let step := addFile seen dev ino size
    moduleBytesGo step.2 (acc + step.1) rest

def moduleBytes (nodes : List Node) : Nat :=
  moduleBytesGo [] 0 nodes

def fooZen4 : List Node := [.reg 2 3 4, .dir 2 4, .reg 2 5 3, .otherDev 100]

theorem foo_skips_dir_and_mount :
    moduleBytes fooZen4 = 7 := by
  decide
