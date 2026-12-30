/-
src/envapply.zig
prelude
apply
restore
-/

structure Env where
  loader : Bool
  stack : Bool
  extend : Bool
  shell : Bool
  failed : Bool
  localAssign : Bool
  deriving DecidableEq, Repr

def start : Env := { loader := true, stack := false, extend := false, shell := false, failed := false, localAssign := false }

def purge (e : Env) (pure : Bool) : Env :=
  if pure then { e with loader := false } else e

def prelude (pure : Bool) (guardOk : Bool) (e : Env) : Env :=
  let e1 := purge e pure
  let e2 := { e1 with stack := true }
  if guardOk then { e2 with extend := true } else { e2 with failed := true }

def assignLocal (e : Env) : Env := { e with localAssign := false }

def probe (ok : Bool) (before : Env) (after : Env) : Env :=
  if ok then after else before

theorem pure_clears_loader :
    (prelude true true start).loader = false := by
  decide

theorem guard_failure_skips_extend :
    (prelude false false start).extend = false := by
  decide

theorem apply_starts_no_shell :
    (prelude false true start).shell = false := by
  decide

theorem assignment_stays_unexported :
    (assignLocal start).localAssign = false := by
  decide

theorem probe_failure_restores :
    probe false start (prelude false true start) = start := by
  decide
