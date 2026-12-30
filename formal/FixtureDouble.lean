/-
src/launcher.zig
fixtureInstallPath
fixtureOp
-/

structure Choice where
  control : Option Nat
  cvmfs : Bool
  software : Nat
  deriving DecidableEq, Repr

def installPath (c : Choice) : Nat :=
  match c.control with
  | some p => p
  | none => if c.cvmfs then c.software else 0

theorem control_install_is_honoured :
    installPath { control := some 7, cvmfs := true, software := 3 } = 7 := by
  decide

theorem cvmfs_install_uses_software :
    installPath { control := none, cvmfs := true, software := 3 } = 3 := by
  decide

inductive FixtureOp where
  | use
  | isAvail
  | load
  | unload
  | other
  deriving DecidableEq, Repr

inductive Effect where
  | assign
  | tool
  | shell
  deriving DecidableEq, Repr

def fixtureOp (op : FixtureOp) : List Effect :=
  match op with
  | .use => [.assign]
  | .isAvail => []
  | .load => [.tool, .assign]
  | .unload => [.assign]
  | .other => []

def fixtureOps : List FixtureOp := [.use, .isAvail, .load, .unload, .other]

def startsShell (op : FixtureOp) : Bool :=
  (fixtureOp op).any (fun e => e == .shell)

theorem load_starts_no_shell :
    fixtureOps.all (fun op => !startsShell op) = true := by
  decide
