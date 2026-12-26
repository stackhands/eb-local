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
  | d :: rest => if c matches .guard then lookup c rest else if holds d c then some d.id else lookup c rest

def isolatedPath (bin tools : PathDir) : List PathDir := [bin, tools]

def goneBin : PathDir := { id := 0, names := [] }

def toolDir : PathDir := { id := 1, names := [Cmd.bash, Cmd.env, Cmd.chmod] }

def heldBin : PathDir := { id := 0, names := [Cmd.pigz] }

def heldGuard : PathDir := { id := 0, names := [Cmd.guard] }

theorem failed_lookup_stays_failed
    (bin tools : PathDir)
    (bin_gone : holds bin Cmd.pigz = false)
    (tools_clean : holds tools Cmd.pigz = false) :
    lookup Cmd.pigz (isolatedPath bin tools) = none := by
  have _witness : lookup Cmd.pigz (isolatedPath goneBin toolDir) = none := by
    decide
  simp [isolatedPath, lookup, bin_gone, tools_clean]

theorem bin_pigz_is_found
    (bin tools : PathDir)
    (bin_holds : holds bin Cmd.pigz = true) :
    lookup Cmd.pigz (isolatedPath bin tools) = some bin.id := by
  have _witness : lookup Cmd.pigz (isolatedPath heldBin toolDir) = some 0 := by
    decide
  simp [isolatedPath, lookup, bin_holds]

theorem failed_guard_lookup_stays_failed
    (bin tools : PathDir)
    (bin_gone : holds bin Cmd.guard = false)
    (tools_clean : holds tools Cmd.guard = false) :
    lookup Cmd.guard (isolatedPath bin tools) = none := by
  have _witness : lookup Cmd.guard (isolatedPath goneBin toolDir) = none := by
    decide
  simp [isolatedPath, lookup, bin_gone, tools_clean]

theorem bin_guard_is_found
    (bin tools : PathDir)
    (bin_holds : holds bin Cmd.guard = true) :
    lookup Cmd.guard (isolatedPath bin tools) = some bin.id := by
  have _witness : lookup Cmd.guard (isolatedPath heldGuard toolDir) = some 0 := by
    decide
  simp [isolatedPath, lookup, bin_holds]
