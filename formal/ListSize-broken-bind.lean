inductive Node where
  | reg (dev ino size : Nat)
  | link (size : Nat)
  | dir (dev ino : Nat)
  | otherDev (size : Nat)
  | bindMount (size : Nat)
  deriving DecidableEq, Repr

def hasKey : List (Nat × Nat) → Nat → Nat → Bool
  | [], _, _ => false
  | (d, i) :: rest, dev, ino => (d == dev && i == ino) || hasKey rest dev ino

def addFile (seen : List (Nat × Nat)) (dev ino size : Nat) : Nat × List (Nat × Nat) :=
  if hasKey seen dev ino then (0, seen) else (size, (dev, ino) :: seen)

def moduleBytesGo (seen : List (Nat × Nat)) (acc : Nat) : List Node → Nat
  | [] => acc
  | .link _ :: rest => moduleBytesGo seen acc rest
  | .otherDev _ :: rest => moduleBytesGo seen acc rest
  | .bindMount size :: rest => moduleBytesGo seen (acc + size) rest
  | .dir _ _ :: rest => moduleBytesGo seen acc rest
  | .reg dev ino size :: rest =>
    let step := addFile seen dev ino size
    moduleBytesGo step.2 (acc + step.1) rest

def moduleBytes (nodes : List Node) : Nat :=
  moduleBytesGo [] 0 nodes

theorem bind_mount_is_skipped_example :
    moduleBytes [.bindMount 100] = 0 := by
  decide

theorem bind_mount_adds_nothing (size : Nat) :
    moduleBytes [.bindMount size] = 0 := by
  simp [moduleBytes, moduleBytesGo]
