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

def byteLength : Glyph → Nat
  | .wide => 2
  | .format => 2
  | _ => 1

def usageWidth : List Glyph → Nat
  | [] => 0
  | u :: rest => byteLength u + usageWidth rest

theorem quoted_format_character_is_escaped :
    quote [.plain, .format, .wide] = [.plain, .escapedFormat, .wide] := by
  decide

theorem stderr_replaces_invalid_byte :
    stderr [.plain, .invalid] = [.plain, .surrogate] ∧
    stdout [.plain, .invalid] = [.plain, .invalid] := by
  decide

theorem usage_width_counts_code_points :
    usageWidth [.wide, .wide, .plain] = 3 := by
  decide
