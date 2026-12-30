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
