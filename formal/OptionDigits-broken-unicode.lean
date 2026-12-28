inductive Glyph where
  | ascii
  | unicode
  | other
  deriving DecidableEq, Repr

def isDigit (g : Glyph) : Bool :=
  match g with
  | .ascii => true
  | .unicode => false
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

theorem unicode_negative_number_is_value :
    negativeNumber [.unicode] = true ∧
    negativeNumber [.ascii, .unicode] = true ∧
    negativeNumber [.other] = false ∧
    negativeNumber [] = false := by
  have _witness : negativeNumber [.ascii] = true := by
    decide
  decide

theorem single_underscore_separates_columns :
    columns [.digit 8, .sep, .digit 0] = some 80 ∧
    columns [.digit 8, .sep, .sep, .digit 0] = none ∧
    columns [.sep, .digit 8] = none ∧
    columns [.digit 8, .sep] = none := by
  have _witness : columns [.digit 4, .sep, .digit 2] = some 42 := by
    decide
  decide

theorem columns_overflow_saturates :
    saturate 99999 = columnCap ∧ saturate 80 = 80 := by
  have _witness : saturate 1001 = columnCap := by
    decide
  decide

theorem fuzz_artifact_keeps_coverage :
    coverageReady fuzzArtifact = true := by
  have _witness : coverageReady ⟨false, true⟩ = true := by
    decide
  decide
