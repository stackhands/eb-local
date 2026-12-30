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
  if e.current == e.applied then e.original else if e.current == .two then .one else e.current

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

inductive Paths where
  | mixed
  | clean
  deriving DecidableEq, Repr

def scrub (on : Bool) (p : Paths) : Paths :=
  if on then .clean else p

end EbLocal

open EbLocal

theorem undo_restores_unchanged (o a : Val) :
    undo { original := o, applied := a, current := a } = o := by
  cases o <;> cases a <;> rfl

theorem undo_keeps_later_change (o a c : Val) (h : (c == a) = false) :
    undo { original := o, applied := a, current := c } = c := by
  cases o <;> cases a <;> cases c <;> first | rfl | exact absurd h (by decide)

theorem undo_reports_later_change (o a c : Val) :
    reported { original := o, applied := a, current := c } = (c != a) := by
  cases o <;> cases a <;> cases c <;> rfl

theorem undo_is_idempotent (o a c : Val) :
    undo { original := o, applied := a, current := undo { original := o, applied := a, current := c } } = undo { original := o, applied := a, current := c } := by
  cases o <;> cases a <;> cases c <;> rfl
