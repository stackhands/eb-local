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

theorem release_hook_runs_this_tree (before : Binary) (pathBinary : Bool) :
    releaseHook true true before pathBinary = .tree := by
  cases before <;> cases pathBinary <;> decide

theorem release_hook_stops_without_build (zigPresent buildOk : Bool) (before : Binary) (pathBinary : Bool) :
    zigPresent = false ∨ buildOk = false → releaseHook zigPresent buildOk before pathBinary = .stopped := by
  cases zigPresent <;> cases buildOk <;> cases before <;> cases pathBinary <;> decide
