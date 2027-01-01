import ComparatorChallenges.ListSizeModel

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
