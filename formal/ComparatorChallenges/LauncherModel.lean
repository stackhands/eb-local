/-
src/launcher.zig
buildLaunch
extendLaunch
Saved.restore
-/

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
  { s with current := s.saved, phase := .restored }

def afterLoad (s : Launch) (moduleValue : Nat) : Launch :=
  restore (loadModule s moduleValue)

def sample : Launch := { saved := 1, current := 1, phase := .start }

def underVersions (installBase : Nat) (base : Nat) (hasDotDot : Bool) : Bool :=
  !hasDotDot && decide (installBase = base)

def extendInside (root install : Nat) (hasDotDot : Bool) : Bool :=
  !hasDotDot && decide (install = root)

def extendRootInside (rootSlash absolute : Bool) (root install : Nat) (hasDotDot : Bool) : Bool :=
  if rootSlash then absolute && !hasDotDot else extendInside root install hasDotDot

/-- The status `extendLaunch` returns after a failed Lmod load. -/
def extendLoadStatus (lmodStatus : Nat) : Nat :=
  if lmodStatus = 0 then 1 else lmodStatus

/-- The environment names `extendLaunch` writes before EESSI-extend loads. -/
def extendBeforeLoad (env : List String) : List String :=
  "LMOD_EXACT_MATCH" :: env

/-- The stderr `applyEessiInit` prints from the initial restore. -/
def restoreStderr (lmodStderr : List Nat) : List Nat :=
  lmodStderr
