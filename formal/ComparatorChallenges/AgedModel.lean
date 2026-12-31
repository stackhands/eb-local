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

def cleanChildren : List Child :=
  [{ newest := 1, dir := false }, { newest := 1, dir := false }, { newest := 1, dir := true }]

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
