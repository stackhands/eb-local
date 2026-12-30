/-
Vocabulary for the env undo and dev language theorems.
The module is EnvUndoModel so another Comparator challenge can keep its own model file.
undo models decide in src/envundo.zig.
guard, nodeDir, cabal and scrub model langGuards and scrubDev in src/envapply.zig.
cabalLayout, cabalPlaces and ghcOptionsPlaces model cabalConfig in src/envapply.zig.
Lean 4.34 already declares `guard`, so these names live in `EbLocal`.
-/

namespace EbLocal

inductive Val where
  | unset
  | empty
  | one
  | two
  deriving DecidableEq, Repr

structure Entry where
  original : Val
  applied : Val
  current : Val
  deriving DecidableEq, Repr

def undo (e : Entry) : Val :=
  if e.current == e.applied then e.original else e.current

def reported (e : Entry) : Bool :=
  e.current != e.applied

inductive Slot where
  | unset
  | user
  | guard
  deriving DecidableEq, Repr

def guard (s : Slot) : Slot :=
  match s with
  | .unset => .guard
  | .user => .user
  | .guard => .guard

def nodeDir (loaded : Bool) (s : Slot) : Slot :=
  if loaded then guard s else s

structure Cabal where
  written : Bool
  config : Slot
  deriving DecidableEq, Repr

def cabal (ghc : Bool) (s : Slot) : Cabal :=
  if ghc && s == .unset then { written := true, config := .guard } else { written := false, config := s }

inductive CabalKey where
  | extraLibDirs
  | extraIncludeDirs
  | programDefaultOptions
  | ghcOptions
  deriving DecidableEq, Repr

inductive CabalPlace where
  | top
  | programDefaultOptions
  deriving DecidableEq, Repr

structure CabalLine where
  indented : Bool
  key : CabalKey
  deriving DecidableEq, Repr

def cabalLayout : List CabalLine :=
  [ { indented := false, key := .extraLibDirs },
    { indented := false, key := .extraIncludeDirs },
    { indented := false, key := .programDefaultOptions },
    { indented := true, key := .ghcOptions } ]

def cabalPlaces (current : CabalPlace) (lines : List CabalLine) : List (CabalPlace × CabalKey) :=
  match lines with
  | [] => []
  | l :: rest =>
    if l.indented then
      (current, l.key) :: cabalPlaces current rest
    else
      (.top, l.key) :: cabalPlaces (if l.key == .programDefaultOptions then .programDefaultOptions else .top) rest

def ghcOptionsPlaces (placed : List (CabalPlace × CabalKey)) : List CabalPlace :=
  match placed with
  | [] => []
  | (place, key) :: rest =>
    if key == .ghcOptions then place :: ghcOptionsPlaces rest else ghcOptionsPlaces rest

inductive Paths where
  | mixed
  | clean
  deriving DecidableEq, Repr

def scrub (on : Bool) (p : Paths) : Paths :=
  if on then .clean else p

end EbLocal
