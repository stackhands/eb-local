/-
tools/release-prepare
releaseHook
-/

inductive Binary where
  | absent
  | stale
  | current
  deriving DecidableEq, Repr

inductive Outcome where
  | tree
  | other
  | stopped
  deriving DecidableEq, Repr

def releaseHook (zigPresent buildOk : Bool) (_before : Binary) (_pathBinary : Bool) : Outcome :=
  if zigPresent && buildOk then .tree else .stopped
