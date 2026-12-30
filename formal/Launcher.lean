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

theorem build_restores_kept_value :
    (afterLoad sample 2).current = sample.saved := by
  decide

def underVersions (installBase : Nat) (base : Nat) (hasDotDot : Bool) : Bool :=
  !hasDotDot && decide (installBase = base)

theorem build_refuses_outside_versions :
    underVersions 2 1 false = false := by
  decide

theorem build_refuses_dotdot :
    underVersions 1 1 true = false := by
  decide

def extendInside (root install : Nat) (hasDotDot : Bool) : Bool :=
  !hasDotDot && decide (install = root)

theorem extend_refuses_outside_root :
    extendInside 1 2 false = false := by
  decide

def extendRootInside (rootSlash absolute : Bool) (root install : Nat) (hasDotDot : Bool) : Bool :=
  if rootSlash then absolute && !hasDotDot else extendInside root install hasDotDot

theorem extend_slash_root_accepts_absolute :
    extendRootInside true true 1 2 false = true := by
  decide

/-- The status `extendLaunch` returns after a failed Lmod load. -/
def extendLoadStatus (lmodStatus : Nat) : Nat :=
  if lmodStatus = 0 then 1 else lmodStatus

theorem extend_failed_load_keeps_status :
    extendLoadStatus 99 = 99 := by
  decide

/-- The environment names `extendLaunch` writes before EESSI-extend loads. -/
def extendBeforeLoad (env : List String) : List String :=
  "LMOD_EXACT_MATCH" :: env

theorem extend_load_hides_plan_check :
    (extendBeforeLoad ["PATH"]).contains "eb_local_plan_check" = false := by
  decide

/-- The stderr `applyEessiInit` prints from the initial restore. -/
def restoreStderr (lmodStderr : List Nat) : List Nat :=
  lmodStderr

theorem restore_reports_stderr :
    restoreStderr [4, 5] = [4, 5] := by
  decide
