/-
zig-common src/mountinfo.zig
unescape, unescapeInto, entries
src/storage.zig
mountOf
src/foreign.zig
bindSource, hostLibs
src/cvmfs.zig
classify
src/vm.zig
remountMountinfoLine
src/mirror.zig
mountsUnder
-/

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
  if 5 ≤ l.headFields then tableDecodeInto room l.target else none
