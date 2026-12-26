/-
src/main.zig
initDefinesModule
src/launcher.zig
probeInit
-/

inductive Init where
  | host
  | profile
  | eessi
  deriving DecidableEq, Repr

structure Candidate where
  init : Init
  readable : Bool
  defines : Bool
  deriving DecidableEq, Repr

def firstDefining : List Candidate -> Option Init
  | [] => none
  | c :: rest => if c.readable && c.defines then some c.init else firstDefining rest

def host : Candidate := { init := .host, readable := true, defines := false }
def profile : Candidate := { init := .profile, readable := false, defines := true }
def eessi : Candidate := { init := .eessi, readable := true, defines := true }

theorem doctor_skips_init_without_module :
    firstDefining [host, eessi] = some .eessi := by
  decide

theorem doctor_skips_unreadable_init :
    firstDefining [profile, eessi] = some .eessi := by
  decide

theorem doctor_names_first_defining_init :
    firstDefining [{ init := .host, readable := true, defines := true }, eessi] = some .host := by
  decide

structure Probe where
  shell : Bool
  defining : Bool
  deriving DecidableEq, Repr

def probeInit (defines : Bool) : Probe := { shell := false, defining := defines }

theorem probe_starts_no_shell :
    (probeInit true).shell = false := by
  decide
