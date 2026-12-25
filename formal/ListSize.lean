/-
  Models moduleBytes and listedSizeTotal in src/main.zig.
-/

def sumOf : List Nat → Nat
  | [] => 0
  | x :: xs => x + sumOf xs

def listed : List Nat := [4, 14, 6, 7]

def reportedTotal (xs : List Nat) : Nat :=
  xs.foldl (fun a b => a + b) 0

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

theorem bar_is_module_file :
    moduleBytes barZen2 = 4 := by
  decide

theorem demo_zen2_skips_link :
    moduleBytes demoZen2 = 14 := by
  decide

theorem demo_zen4_counts_inode_once :
    moduleBytes demoZen4 = 6 := by
  decide

theorem foo_skips_dir_and_mount :
    moduleBytes fooZen4 = 7 := by
  decide

theorem seeded_bytes_are_listed :
    [moduleBytes barZen2, moduleBytes demoZen2, moduleBytes demoZen4, moduleBytes fooZen4] = listed := by
  decide

theorem link_adds_nothing (size : Nat) :
    moduleBytes [.link size] = 0 := by
  simp [moduleBytes, moduleBytesGo]

theorem mount_adds_nothing (size : Nat) :
    moduleBytes [.otherDev size] = 0 := by
  simp [moduleBytes, moduleBytesGo]

theorem bind_mount_adds_nothing (size : Nat) :
    moduleBytes [.bindMount size] = 0 := by
  simp [moduleBytes, moduleBytesGo]

theorem dir_adds_nothing (dev ino : Nat) :
    moduleBytes [.dir dev ino] = 0 := by
  simp [moduleBytes, moduleBytesGo]

theorem addFile_empty (dev ino size : Nat) :
    addFile [] dev ino size = (size, [(dev, ino)]) := by
  simp [addFile, hasKey]

theorem addFile_same (dev ino size : Nat) (rest : List (Nat × Nat)) :
    addFile ((dev, ino) :: rest) dev ino size = (0, (dev, ino) :: rest) := by
  simp [addFile, hasKey]

theorem one_file (dev ino size : Nat) :
    moduleBytes [.reg dev ino size] = size := by
  unfold moduleBytes
  simp only [moduleBytesGo]
  rw [addFile_empty]
  omega

theorem second_name_once (dev ino size : Nat) :
    moduleBytes [.reg dev ino size, .reg dev ino size] = size := by
  unfold moduleBytes
  simp only [moduleBytesGo]
  rw [addFile_empty, addFile_same]
  omega

def present : List (Option Nat) → List Nat
  | [] => []
  | none :: xs => present xs
  | some n :: xs => n :: present xs

def zen2Cells : List (Option Nat) := [some 4, some 14, none]

def zen4Cells : List (Option Nat) := [none, some 6, some 7]

theorem seeded_columns :
    reportedTotal (present zen2Cells) = 18 ∧ reportedTotal (present zen4Cells) = 13 := by
  decide

theorem seeded_columns_are_grand :
    reportedTotal [reportedTotal (present zen2Cells), reportedTotal (present zen4Cells)] =
      reportedTotal listed := by
  decide

theorem absent_adds_nothing (xs : List (Option Nat)) :
    reportedTotal (present (none :: xs)) = reportedTotal (present xs) := by
  simp [present]

theorem present_append (a b : List (Option Nat)) :
    present (a ++ b) = present a ++ present b := by
  induction a with
  | nil => simp [present]
  | cons head tail ih =>
    cases head with
    | none => simp [present, ih]
    | some n => simp [present, ih]

theorem sumOf_append (a b : List Nat) :
    sumOf (a ++ b) = sumOf a + sumOf b := by
  induction a with
  | nil => simp [sumOf]
  | cons head tail ih =>
    simp [sumOf, ih]
    omega

theorem columns_sum_to_reported (a b : List (Option Nat)) :
    reportedTotal (present a) + reportedTotal (present b) = reportedTotal (present (a ++ b)) := by
  rw [present_append]
  rw [reported_total_is_sum_any, reported_total_is_sum_any, reported_total_is_sum_any, sumOf_append]
