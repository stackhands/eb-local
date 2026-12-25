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
  | .link size :: rest => moduleBytesGo seen (acc + size) rest
  | .otherDev _ :: rest => moduleBytesGo seen acc rest
  | .dir _ _ :: rest => moduleBytesGo seen acc rest
  | .reg dev ino size :: rest =>
    let step := addFile seen dev ino size
    moduleBytesGo step.2 (acc + step.1) rest

def moduleBytes (nodes : List Node) : Nat :=
  moduleBytesGo [] 0 nodes

def demoZen2 : List Node := [.reg 1 2 4, .reg 1 3 10, .link 50]

theorem demo_zen2_skips_link :
    moduleBytes demoZen2 = 14 := by
  decide
