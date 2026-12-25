inductive Phase where
  | start
  | loaded
  | restored
  deriving DecidableEq, Repr

structure Launch where
  saved : Nat
  current : Nat
  phase : Phase
  deriving DecidableEq, Repr

def loadModule (s : Launch) (moduleValue : Nat) : Launch :=
  { s with current := moduleValue, phase := .loaded }

def restore (s : Launch) : Launch :=
  { s with phase := .restored }

def loadAndRestore (s : Launch) (moduleValue : Nat) : Launch :=
  restore (loadModule s moduleValue)

def afterLoad (s : Launch) (moduleValue : Nat) : Launch :=
  loadAndRestore s moduleValue

def sample : Launch := { saved := 1, current := 1, phase := .start }

theorem build_restores_kept_value :
    (afterLoad sample 2).current = sample.saved := by
  decide
