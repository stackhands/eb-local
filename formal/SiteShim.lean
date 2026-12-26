/-
src/site.zig
main
underRepo
failStatus
src/site_jobs.zig
setting
src/site_tools.zig
keptHwcap
releasePrepare
tests/site/build-job.sh
delegate
-/

inductive Target where
  | zig
  | bash
  | none
  deriving DecidableEq, Repr

structure Shim where
  target : Target
  argv : List Nat
  status : Nat
  deriving DecidableEq, Repr

def delegate (found : Bool) (argv : List Nat) : Shim :=
  if found then { target := .zig, argv := argv, status := 0 }
  else { target := .none, argv := argv, status := 127 }

def isQuote (c : Nat) : Bool := c == 34 || c == 39

def stripLead (v : List Nat) : List Nat :=
  match v with
  | c :: rest => if isQuote c then rest else v
  | [] => []

def stripTrail (v : List Nat) : List Nat :=
  (stripLead v.reverse).reverse

def setting (v : List Nat) : List Nat := stripTrail (stripLead v)

def underRepo (repo found : List Nat) : Bool :=
  found.length > repo.length && found.take repo.length == repo && found.getD repo.length 0 == 47

def failStatus (fail : Nat) : Nat := if fail == 0 then 0 else 1

def releaseAccepted (old new : Nat) : Bool := old != new

def keptHwcap (host keep : Nat) : Nat := Nat.land host keep

structure Run where
  scratch : Bool
  done : Bool
  deriving DecidableEq, Repr

def finish (r : Run) : Run := { r with scratch := false, done := true }

theorem shim_keeps_argv :
    (delegate true [1, 2, 3]).argv = [1, 2, 3] := by
  decide

theorem shim_runs_zig :
    (delegate true [1]).target = .zig := by
  decide

theorem missing_binary_has_no_bash_fallback :
    (delegate false [1]).target = .none ∧ (delegate false [1]).status = 127 := by
  decide

theorem setting_strips_quotes :
    setting [34, 47, 108, 34] = [47, 108] := by
  decide

theorem under_repo_needs_slash :
    underRepo [47, 99] [47, 99, 47, 98] = true ∧ underRepo [47, 99] [47, 99, 120, 47, 98] = false := by
  decide

theorem failure_tally_exits_nonzero :
    failStatus 0 = 0 ∧ failStatus 2 = 1 := by
  decide

theorem release_refuses_same_version :
    releaseAccepted 7 7 = false ∧ releaseAccepted 7 8 = true := by
  decide

theorem mask_keeps_only_profile_bits :
    keptHwcap 15 5 = 5 ∧ Nat.land (keptHwcap 15 5) (Nat.xor 5 15) = 0 := by
  decide

theorem scratch_removed_on_exit :
    (finish { scratch := true, done := false }).scratch = false := by
  decide
