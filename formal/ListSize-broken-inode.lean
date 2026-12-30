inductive Node where
  | reg (dev ino size : Nat)
  | link (size : Nat)
  | dir (dev ino : Nat)
  | otherDev (size : Nat)
  deriving DecidableEq, Repr

def addFile (seen : List (Nat × Nat)) (dev ino size : Nat) : Nat × List (Nat × Nat) :=
  let key := (dev, ino)
  (size, key :: seen)

def moduleBytesGo (seen : List (Nat × Nat)) (acc : Nat) : List Node → Nat
  | [] => acc
  | .link _ :: rest => moduleBytesGo seen acc rest
  | .otherDev _ :: rest => moduleBytesGo seen acc rest
  | .dir _ _ :: rest => moduleBytesGo seen acc rest
  | .reg dev ino size :: rest =>
    let step := addFile seen dev ino size
    moduleBytesGo step.2 (acc + step.1) rest

def moduleBytes (nodes : List Node) : Nat :=
  moduleBytesGo [] 0 nodes

def demoZen4 : List Node := [.reg 2 1 4, .reg 2 2 2, .reg 2 2 2]

theorem demo_zen4_counts_inode_once :
    moduleBytes demoZen4 = 6 := by
  decide
