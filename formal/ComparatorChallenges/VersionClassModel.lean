/-
src/launcher.zig oneSegment, variantOk
src/main.zig lmod_init
src/legacy_explain.zig build_head, build_tail, extend_script
-/

inductive Byte where
  | ascii
  | plus
  | nonAscii
  | slash
  deriving DecidableEq, Repr

inductive Locale where
  | c
  | utf8
  deriving DecidableEq, Repr

inductive Class where
  | spelled
  | ranged
  deriving DecidableEq, Repr

def zigVersion (b : Byte) : Bool :=
  b == .ascii

def zigVariant (b : Byte) : Bool :=
  b == .ascii || b == .plus

def shellKeeps (cls : Class) (loc : Locale) (plusAllowed : Bool) (b : Byte) : Bool :=
  match b with
  | .ascii => true
  | .plus => plusAllowed
  | .slash => false
  | .nonAscii => cls == .ranged && loc == .utf8

def shellVersion (cls : Class) (loc : Locale) (v : List Byte) : Bool :=
  v.all (shellKeeps cls loc false)

def zigVersionOk (v : List Byte) : Bool :=
  v.all zigVersion

def shellVariant (cls : Class) (loc : Locale) (v : List Byte) : Bool :=
  v.all (shellKeeps cls loc true)

def zigVariantOk (v : List Byte) : Bool :=
  v.all zigVariant
