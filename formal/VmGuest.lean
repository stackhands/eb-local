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

theorem guest_starts_no_shell :
    (guest true start).shell = false := by
  decide

theorem refusal_skips_command :
    (guest false start).commandRan = false := by
  decide

theorem user_command_keeps_argv :
    (guest true start).userArgv = true := by
  decide

theorem archdetect_stays_external :
    (guest true start).archdetectExternal = true := by
  decide

theorem verified_command_runs :
    (guest true start).commandRan = true := by
  decide

theorem command_keeps_forwarded_env :
    (guest true start).commandPath = true ∧ (guest true start).commandSubdir = true ∧
      (guest true start).checkPath = false ∧ (guest true start).checkSubdir = false := by
  decide

theorem guest_root_needs_no_host_cvmfs :
    (enterGuestRoot bareHost).cvmfsSeen = true ∧ (enterGuestRoot bareHost).chrooted = true ∧
      (enterGuestRoot bareHost).bashDouble = true := by
  decide

theorem command_keeps_forwarded_gcc :
    (guest true start).commandGcc = true ∧ (guest true start).checkGcc = false := by
  decide

theorem guest_root_leaves_host_cvmfs :
    (enterGuestRoot bareHost).hostCvmfs = false ∧ (enterGuestRoot bareHost).cvmfsSeen = true := by
  decide

theorem refused_user_namespace_skips :
    inNamespaceRoot true false false = .skipped := by
  decide

theorem refused_private_mount_skips :
    inNamespaceRoot false true false = .skipped := by
  decide

theorem required_tools_fail_refused_user_namespace :
    inNamespaceRoot true false true = .failed := by
  decide

theorem required_tools_fail_refused_private_mount :
    inNamespaceRoot false true true = .failed := by
  decide

theorem verified_reads_job_cpu_view :
    (guest true start).verified = true ∧ (guest true start).jobView = true := by
  decide

theorem command_gets_working_directory :
    (guest true start).commandPwd = true := by
  decide
