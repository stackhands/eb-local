/-
src/vmguest.zig
verify
cpuView
run
tests/cli/vm_guest.zig
enterGuestRoot
inNamespaceRoot
childEnter
tests/cli/harness.zig
skipOrFail
-/

structure Guest where
  shell : Bool
  refused : Bool
  commandRan : Bool
  userArgv : Bool
  archdetectExternal : Bool
  verified : Bool
  checkPath : Bool
  checkSubdir : Bool
  commandPath : Bool
  commandSubdir : Bool
  checkGcc : Bool
  commandGcc : Bool
  jobView : Bool
  commandPwd : Bool
  deriving DecidableEq, Repr

def start : Guest :=
  { shell := false, refused := false, commandRan := false, userArgv := true, archdetectExternal := true, verified := false, checkPath := true, checkSubdir := true, commandPath := true, commandSubdir := true, checkGcc := true, commandGcc := true, jobView := false, commandPwd := false }

def check (ok : Bool) (g : Guest) : Guest :=
  if ok then { g with verified := true, checkPath := false, checkSubdir := false, checkGcc := false, jobView := true } else { g with refused := true }

def launch (g : Guest) : Guest :=
  if g.refused then g else { g with commandRan := true, commandPwd := true }

def guest (ok : Bool) (g : Guest) : Guest :=
  launch (check ok g)

structure GuestRoot where
  hostCvmfs : Bool
  cvmfsSeen : Bool
  bashDouble : Bool
  chrooted : Bool
  deriving DecidableEq, Repr

def bareHost : GuestRoot :=
  { hostCvmfs := false, cvmfsSeen := false, bashDouble := false, chrooted := false }

def enterGuestRoot (r : GuestRoot) : GuestRoot :=
  { r with cvmfsSeen := true, bashDouble := true, chrooted := true }

inductive Outcome where
  | passed
  | skipped
  | failed
  deriving DecidableEq, Repr

def skipOrFail (requireTools : Bool) : Outcome :=
  if requireTools then .failed else .skipped

def inNamespaceRoot (userRefused mountRefused requireTools : Bool) : Outcome :=
  if userRefused then skipOrFail requireTools
  else if mountRefused then skipOrFail requireTools
  else .passed
