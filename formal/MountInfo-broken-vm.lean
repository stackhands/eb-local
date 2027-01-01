def tableIsEscape (a b c : Nat) : Bool :=
  decide (48 ≤ a ∧ a ≤ 51 ∧ 48 ≤ b ∧ b ≤ 55 ∧ 48 ≤ c ∧ c ≤ 55)

def tableValue (a b c : Nat) : Nat :=
  64 * (a - 48) + 8 * (b - 48) + (c - 48)

def tableEscape (a b c : Nat) : Option Nat :=
  if tableIsEscape a b c then some (tableValue a b c) else none

def tableStep (x : Nat) (rest : List Nat) : Nat × Nat :=
  match rest with
  | a :: b :: c :: _ =>
      if x = 92 ∧ tableIsEscape a b c = true then (tableValue a b c, 3) else (x, 0)
  | _ => (x, 0)

def tableScan (skip : Nat) (bytes : List Nat) : List Nat :=
  match bytes with
  | [] => []
  | x :: rest =>
      if skip = 0 then (tableStep x rest).1 :: tableScan (tableStep x rest).2 rest
      else tableScan (skip - 1) rest

def tableDecode (bytes : List Nat) : List Nat :=
  tableScan 0 bytes

def tableDecodeInto (room : Nat) (bytes : List Nat) : Option (List Nat) :=
  if (tableDecode bytes).length ≤ room then some (tableDecode bytes) else none

structure TableLine where
  separated : Bool
  headFields : Nat
  tailFields : Nat
  root : List Nat
  target : List Nat
  options : List Nat
  fstype : List Nat
  source : List Nat
  deriving DecidableEq, Repr

structure TableEntry where
  root : List Nat
  target : List Nat
  options : Option (List Nat)
  fstype : List Nat
  source : List Nat
  deriving DecidableEq, Repr

def tableKept (l : TableLine) : Bool :=
  l.separated && decide (5 ≤ l.headFields ∧ 2 ≤ l.tailFields)

def tableOptions (l : TableLine) : Option (List Nat) :=
  if 6 ≤ l.headFields then some l.options else none

def tableEntry (l : TableLine) : TableEntry :=
  { root := tableDecode l.root
    target := tableDecode l.target
    options := tableOptions l
    fstype := l.fstype
    source := tableDecode l.source }

def tableEntries (lines : List TableLine) : List TableEntry :=
  (lines.filter tableKept).map tableEntry

def tableSample (separated : Bool) (headFields tailFields : Nat) : TableLine :=
  { separated := separated, headFields := headFields, tailFields := tailFields
    root := [92, 48, 52, 48], target := [92, 49, 51, 52], options := [92, 48, 52, 48]
    fstype := [92, 48, 52, 48], source := [92, 51, 55, 55] }

inductive TableCaller where
  | storage
  | foreign
  | cvmfs
  | mirror
  deriving DecidableEq, Repr

def tableHasOptions (e : TableEntry) : Bool :=
  match e.options with
  | some _ => true
  | none => false

def tableKeeps (c : TableCaller) (l : TableLine) : Bool :=
  match c with
  | .storage => tableKept l && tableHasOptions (tableEntry l)
  | .foreign => tableKept l
  | .cvmfs => tableKept l
  | .mirror => tableKept l

def tableCallerEntries (c : TableCaller) (lines : List TableLine) : List TableEntry :=
  (lines.filter (tableKeeps c)).map tableEntry

def tableVmTarget (room : Nat) (l : TableLine) : Option (List Nat) :=
  if tableKept l = true then tableDecodeInto room l.target else none

theorem table_escape_decodes (a b c : Nat)
    (h : 48 ≤ a ∧ a ≤ 51 ∧ 48 ≤ b ∧ b ≤ 55 ∧ 48 ≤ c ∧ c ≤ 55) :
    tableEscape a b c = some (64 * (a - 48) + 8 * (b - 48) + (c - 48)) ∧
      tableValue a b c < 256 := by
  have _witness : tableEscape 51 55 55 = some 255 := by
    decide
  have hy : tableIsEscape a b c = true := by
    simp only [tableIsEscape, decide_eq_true_eq]
    exact h
  constructor
  · simp [tableEscape, tableValue, hy]
  · unfold tableValue
    omega

theorem table_bad_escape_stays (a b c : Nat)
    (h : a < 48 ∨ 51 < a ∨ b < 48 ∨ 55 < b ∨ c < 48 ∨ 55 < c) :
    tableEscape a b c = none ∧ tableStep 92 [a, b, c] = (92, 0) := by
  have _witness : tableEscape 52 48 48 = none := by
    decide
  have hn : tableIsEscape a b c = false := by
    simp only [tableIsEscape, decide_eq_false_iff_not]
    omega
  simp [tableEscape, tableStep, hn]

theorem table_scan_left_to_right :
    tableDecode [92, 92, 48, 52, 48] = [92, 32] ∧
      tableDecode [97, 92, 48, 52, 48, 98] = [97, 32, 98] ∧
      tableDecode [92, 48, 52] = [92, 48, 52] ∧
      tableDecode [92, 51, 55, 55, 255] = [255, 255] := by
  have _witness : tableDecode [92, 49, 51, 52, 48, 52, 48] = [92, 48, 52, 48] := by
    decide
  decide

theorem table_buffer_limit (room : Nat) (bytes : List Nat) :
    ((tableDecode bytes).length ≤ room → tableDecodeInto room bytes = some (tableDecode bytes)) ∧
      (room < (tableDecode bytes).length → tableDecodeInto room bytes = none) := by
  have _witness : tableDecodeInto 1 [92, 48, 52, 48] = some [32] ∧ tableDecodeInto 1 [97, 98] = none := by
    decide
  constructor
  · intro h
    simp [tableDecodeInto, h]
  · intro h
    have hn : ¬ (tableDecode bytes).length ≤ room := by omega
    simp [tableDecodeInto, hn]

theorem table_short_line_skipped (l : TableLine) (rest : List TableLine)
    (h : l.separated = false ∨ l.headFields < 5 ∨ l.tailFields < 2) :
    tableEntries (l :: rest) = tableEntries rest := by
  have _witness : tableEntries [tableSample true 6 1] = [] := by
    decide
  have hk : tableKept l = false := by
    unfold tableKept
    rw [Bool.and_eq_false_iff]
    rcases h with h | h | h
    · exact Or.inl h
    · exact Or.inr (by simp only [decide_eq_false_iff_not]; omega)
    · exact Or.inr (by simp only [decide_eq_false_iff_not]; omega)
  simp [tableEntries, hk]

theorem table_entry_fields (l : TableLine) (rest : List TableLine)
    (hs : l.separated = true) (hh : 5 ≤ l.headFields) (ht : 2 ≤ l.tailFields) :
    tableEntries (l :: rest) =
      ({ root := tableDecode l.root, target := tableDecode l.target,
         options := if l.headFields < 6 then none else some l.options,
         fstype := l.fstype, source := tableDecode l.source } : TableEntry) :: tableEntries rest := by
  have _witness : tableEntries [tableSample true 5 2] = [{ root := [32], target := [92], options := none, fstype := [92, 48, 52, 48], source := [255] }] := by
    decide
  have hk : tableKept l = true := by
    simp [tableKept, hs, hh, ht]
  have ho : tableOptions l = if l.headFields < 6 then none else some l.options := by
    unfold tableOptions
    by_cases h6 : 6 ≤ l.headFields
    · have hn : ¬ l.headFields < 6 := by omega
      simp [h6, hn]
    · have hn : l.headFields < 6 := by omega
      simp [h6, hn]
  simp [tableEntries, tableEntry, hk, ho]

theorem table_callers_read_entries (l : TableLine) (rest : List TableLine) :
    ((l.separated = true ∧ 6 ≤ l.headFields ∧ 2 ≤ l.tailFields) →
      tableCallerEntries .storage (l :: rest) = tableEntry l :: tableCallerEntries .storage rest) ∧
    ((l.separated = false ∨ l.headFields < 6 ∨ l.tailFields < 2) →
      tableCallerEntries .storage (l :: rest) = tableCallerEntries .storage rest) ∧
    (∀ c : TableCaller, c ≠ .storage →
      ((l.separated = true ∧ 5 ≤ l.headFields ∧ 2 ≤ l.tailFields) →
        tableCallerEntries c (l :: rest) = tableEntry l :: tableCallerEntries c rest) ∧
      ((l.separated = false ∨ l.headFields < 5 ∨ l.tailFields < 2) →
        tableCallerEntries c (l :: rest) = tableCallerEntries c rest)) := by
  have _witness : tableCallerEntries .storage [tableSample true 5 2] = [] ∧
      (tableCallerEntries .storage [tableSample true 6 2]).length = 1 ∧
      (tableCallerEntries .mirror [tableSample true 5 2]).length = 1 := by
    decide
  refine ⟨?_, ?_, ?_⟩
  · intro h
    obtain ⟨hs, h6, ht⟩ := h
    have h5 : 5 ≤ l.headFields := by omega
    have hk : tableKept l = true := by
      simp [tableKept, hs, h5, ht]
    have ho : tableOptions l = some l.options := by
      simp [tableOptions, h6]
    have hw : tableHasOptions (tableEntry l) = true := by
      simp [tableHasOptions, tableEntry, ho]
    have hc : tableKeeps .storage l = true := by
      simp [tableKeeps, hk, hw]
    simp [tableCallerEntries, hc]
  · intro h
    have hc : tableKeeps .storage l = false := by
      rcases h with h | h | h
      · have hk : tableKept l = false := by
          unfold tableKept
          rw [Bool.and_eq_false_iff]
          exact Or.inl h
        simp [tableKeeps, hk]
      · have hn : ¬ 6 ≤ l.headFields := by omega
        have ho : tableOptions l = none := by
          simp [tableOptions, hn]
        have hw : tableHasOptions (tableEntry l) = false := by
          simp [tableHasOptions, tableEntry, ho]
        simp [tableKeeps, hw]
      · have hk : tableKept l = false := by
          unfold tableKept
          rw [Bool.and_eq_false_iff]
          exact Or.inr (by simp only [decide_eq_false_iff_not]; omega)
        simp [tableKeeps, hk]
    simp [tableCallerEntries, hc]
  · intro c hne
    have hkeep : tableKeeps c l = tableKept l := by
      cases c
      · exact absurd rfl hne
      · rfl
      · rfl
      · rfl
    constructor
    · intro h
      obtain ⟨hs, h5, ht⟩ := h
      have hc : tableKeeps c l = true := by
        rw [hkeep]
        simp [tableKept, hs, h5, ht]
      simp [tableCallerEntries, hc]
    · intro h
      have hc : tableKeeps c l = false := by
        rw [hkeep]
        unfold tableKept
        rw [Bool.and_eq_false_iff]
        rcases h with h | h | h
        · exact Or.inl h
        · exact Or.inr (by simp only [decide_eq_false_iff_not]; omega)
        · exact Or.inr (by simp only [decide_eq_false_iff_not]; omega)
      simp [tableCallerEntries, hc]

theorem table_vm_decodes_target (room : Nat) (l : TableLine) :
    (l.headFields < 5 → tableVmTarget room l = none) ∧
    (5 ≤ l.headFields → (tableDecode l.target).length ≤ room →
      tableVmTarget room l = some (tableDecode l.target)) ∧
    (5 ≤ l.headFields → room < (tableDecode l.target).length → tableVmTarget room l = none) := by
  have _witness : tableVmTarget 1 (tableSample false 5 0) = some [92] ∧
      tableVmTarget 1 (tableSample true 4 2) = none := by
    decide
  refine ⟨?_, ?_, ?_⟩
  · intro h
    have hn : ¬ 5 ≤ l.headFields := by omega
    simp [tableVmTarget, hn]
  · intro h5 h
    simp [tableVmTarget, tableDecodeInto, h5, h]
  · intro h5 h
    have hn : ¬ (tableDecode l.target).length ≤ room := by omega
    simp [tableVmTarget, tableDecodeInto, h5, hn]
