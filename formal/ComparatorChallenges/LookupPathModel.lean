/-
src/site_jobs.zig
lookup
isolatedPath
-/

inductive Cmd where
  | pigz
  | bash
  | env
  | chmod
  | guard
  deriving DecidableEq, Repr

structure PathDir where
  id : Nat
  names : List Cmd
  deriving DecidableEq, Repr

def holds (d : PathDir) (c : Cmd) : Bool := d.names.contains c

def lookup (c : Cmd) : List PathDir → Option Nat
  | [] => none
  | d :: rest => if holds d c then some d.id else lookup c rest

def isolatedPath (bin tools : PathDir) : List PathDir := [bin, tools]

def goneBin : PathDir := { id := 0, names := [] }

def toolDir : PathDir := { id := 1, names := [Cmd.bash, Cmd.env, Cmd.chmod] }

def heldBin : PathDir := { id := 0, names := [Cmd.pigz] }

def heldGuard : PathDir := { id := 0, names := [Cmd.guard] }
