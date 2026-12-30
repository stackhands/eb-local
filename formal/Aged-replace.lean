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
  { s with buf := [.sub, .none, .none], listed := [] }

def agedAppend (cutoff : Nat) (s : Aged) : Aged :=
  { s with recorded := ((s.listed.filter (fun e => decide (e.newest < cutoff))).map
      (fun e => { e with name := readEntry s.buf e })) }

def agedRun (returnAtOnce copy : Bool) (cutoff : Nat) (s : Aged) : Aged :=
  if returnAtOnce then s else agedAppend cutoff (agedScan (agedDrain copy s))

theorem aged_keeps_prior :
    (agedRun false true 2 agedInit).recorded.take prior.length = prior := by
  decide

theorem aged_scan_keeps_listed (s : Aged) :
    (agedScan s).listed = s.listed := by
  rfl

theorem aged_append_keeps_prior (cutoff : Nat) (s : Aged) :
    (agedAppend cutoff s).recorded.take s.recorded.length = s.recorded := by
  simp [agedAppend]
