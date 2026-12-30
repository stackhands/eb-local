/-
src/readiness.zig, build.zig
isNegativeNumber, columnCount, fuzz
-/

inductive Glyph where
  | ascii
  | unicode
  | other
  deriving DecidableEq, Repr

def isDigit (g : Glyph) : Bool :=
  match g with
  | .ascii => true
  | .unicode => true
  | .other => false

def negativeNumber (gs : List Glyph) : Bool :=
  !gs.isEmpty && gs.all isDigit

inductive Token where
  | digit (n : Nat)
  | sep
  | other
  deriving DecidableEq, Repr

def scanColumns (seen : Bool) (afterSep : Bool) (value : Nat) : List Token → Option Nat
  | [] => if seen && !afterSep then some value else none
  | .sep :: rest => if afterSep then none else scanColumns seen true value rest
  | .digit n :: rest => scanColumns true false (value * 10 + n) rest
  | .other :: _ => none

def columns (ts : List Token) : Option Nat :=
  scanColumns false true 0 ts

def columnCap : Nat := 1000

def saturate (n : Nat) : Nat :=
  if n > columnCap then columnCap else n

structure Artifact where
  stripped : Bool
  llvm : Bool
  deriving DecidableEq, Repr

def fuzzArtifact : Artifact :=
  ⟨false, true⟩

def coverageReady (a : Artifact) : Bool :=
  !a.stripped && a.llvm
