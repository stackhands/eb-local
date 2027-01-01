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

structure Probe where
  shell : Bool
  defining : Bool
  deriving DecidableEq, Repr

def probeInit (defines : Bool) : Probe := { shell := false, defining := defines }
