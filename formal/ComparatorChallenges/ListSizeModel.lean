/-
  Models moduleBytes and listedSizeTotal in src/main.zig.
-/

def sumOf : List Nat → Nat
  | [] => 0
  | x :: xs => x + sumOf xs

def listed : List Nat := [4, 14, 6, 7]

def reportedTotal (xs : List Nat) : Nat :=
  xs.foldl (fun a b => a + b) 0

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
  | .bindMount _ :: rest => moduleBytesGo seen acc rest
  | .dir _ _ :: rest => moduleBytesGo seen acc rest
  | .reg dev ino size :: rest =>
    let step := addFile seen dev ino size
    moduleBytesGo step.2 (acc + step.1) rest

def moduleBytes (nodes : List Node) : Nat :=
  moduleBytesGo [] 0 nodes

def barZen2 : List Node := [.reg 1 1 4, .link 50]

def demoZen2 : List Node := [.reg 1 2 4, .reg 1 3 10, .link 50]

def demoZen4 : List Node := [.reg 2 1 4, .reg 2 2 2, .reg 2 2 2]

def fooZen4 : List Node := [.reg 2 3 4, .dir 2 4, .reg 2 5 3, .otherDev 100]

def present : List (Option Nat) → List Nat
  | [] => []
  | none :: xs => present xs
  | some n :: xs => n :: present xs

def zen2Cells : List (Option Nat) := [some 4, some 14, none]

def zen4Cells : List (Option Nat) := [none, some 6, some 7]
