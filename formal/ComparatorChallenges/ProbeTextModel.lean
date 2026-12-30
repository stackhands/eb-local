/-
src/readiness.zig
isPrintable, pyRepr, stderrText, formatUsage, usageLines
-/

-- Lean 4's prelude already declares Unit.
inductive Glyph where
  | plain
  | wide
  | format
  | invalid
  | escapedFormat
  | surrogate
  deriving DecidableEq, Repr

def quoteUnit : Glyph → Glyph
  | .format => .escapedFormat
  | .invalid => .surrogate
  | u => u

def quote (text : List Glyph) : List Glyph :=
  text.map quoteUnit

def stderrUnit : Glyph → Glyph
  | .invalid => .surrogate
  | u => u

def stderr (text : List Glyph) : List Glyph :=
  text.map stderrUnit

def stdout (text : List Glyph) : List Glyph :=
  text

def usageWidth (text : List Glyph) : Nat :=
  text.length
