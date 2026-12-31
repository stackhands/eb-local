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
