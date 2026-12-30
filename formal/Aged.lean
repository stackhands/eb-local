/-
src/main.zig
Collect.aged
-/

structure Child where
  newest : Nat
  dir : Bool
  deriving DecidableEq, Repr

def agedKeeps (c : Child) (cutoff : Nat) : Bool :=
  decide (c.newest < cutoff)

def agedRecords (children : List Child) (cutoff : Nat) : List Child :=
  children.filter (fun c => agedKeeps c cutoff)

theorem aged_keeps_older (c : Child) (cutoff : Nat) (h : c.newest < cutoff) :
    agedKeeps c cutoff = true := by
  simp [agedKeeps, h]

theorem aged_skips_newer (c : Child) (cutoff : Nat) (h : cutoff ≤ c.newest) :
    agedKeeps c cutoff = false := by
  simp [agedKeeps]
  omega

def cleanChildren : List Child :=
  [{ newest := 1, dir := false }, { newest := 1, dir := false }, { newest := 1, dir := true }]

theorem aged_records_clean_children :
    agedRecords cleanChildren 2 = cleanChildren := by
  decide

theorem aged_records_sub :
    (agedRecords cleanChildren 2).any (fun c => c.dir) = true := by
  decide

inductive Name where
  | fileTxt
  | otherTxt
  | subFileTxt
  | file
  | other
  | sub
  | none
  deriving DecidableEq, Repr

structure Entry where
  name : Name
  dir : Bool
  owned : Bool
  slot : Nat
  newest : Nat
  deriving DecidableEq, Repr

def readEntry (buf : List Name) (e : Entry) : Name :=
  if e.owned then e.name else buf.getD e.slot .none

structure Aged where
  buf : List Name
  recorded : List Entry
  listed : List Entry
  deriving DecidableEq, Repr

def prior : List Entry :=
  [ { name := .fileTxt, dir := false, owned := true, slot := 0, newest := 1 },
    { name := .otherTxt, dir := false, owned := true, slot := 1, newest := 1 },
    { name := .subFileTxt, dir := false, owned := true, slot := 2, newest := 1 } ]

def childEntries : List Entry :=
  [ { name := .file, dir := false, owned := true, slot := 0, newest := 1 },
    { name := .other, dir := false, owned := true, slot := 1, newest := 1 },
    { name := .sub, dir := true, owned := true, slot := 2, newest := 1 } ]

def agedInit : Aged :=
  { buf := [.file, .other, .sub], recorded := prior, listed := [] }

def agedDrain (copy : Bool) (s : Aged) : Aged :=
  { s with listed := childEntries.map (fun e => { e with owned := copy }) }

def agedScan (s : Aged) : Aged :=
  { s with buf := [.sub, .none, .none] }

def agedAppend (cutoff : Nat) (s : Aged) : Aged :=
  { s with recorded := s.recorded ++ ((s.listed.filter (fun e => decide (e.newest < cutoff))).map
      (fun e => { e with name := readEntry s.buf e })) }

def agedRun (returnAtOnce copy : Bool) (cutoff : Nat) (s : Aged) : Aged :=
  if returnAtOnce then s else agedAppend cutoff (agedScan (agedDrain copy s))

def Names (es : List Entry) : List Name :=
  es.map (fun e => e.name)

theorem aged_appends_listed_children :
    (agedRun false true 2 agedInit).recorded = prior ++ childEntries := by
  decide

theorem aged_keeps_prior :
    (agedRun false true 2 agedInit).recorded.take prior.length = prior := by
  decide

theorem aged_listing_survives_scan :
    (agedScan (agedDrain true agedInit)).listed.map (readEntry (agedScan (agedDrain true agedInit)).buf)
      = Names childEntries := by
  decide

theorem aged_records_six :
    (agedRun false true 2 agedInit).recorded.length = 6 := by
  decide

theorem aged_records_sub_directory :
    (agedRun false true 2 agedInit).recorded.any (fun e => e.dir && e.name == .sub) = true := by
  decide

theorem aged_drain_keeps_recorded (copy : Bool) (s : Aged) :
    (agedDrain copy s).recorded = s.recorded := by
  rfl

theorem aged_scan_keeps_listed (s : Aged) :
    (agedScan s).listed = s.listed := by
  rfl

theorem aged_append_keeps_prior (cutoff : Nat) (s : Aged) :
    (agedAppend cutoff s).recorded.take s.recorded.length = s.recorded := by
  simp [agedAppend]
