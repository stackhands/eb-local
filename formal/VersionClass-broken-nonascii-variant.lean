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

def shellVariant (_cls : Class) (_loc : Locale) (v : List Byte) : Bool :=
  v.all (shellKeeps .ranged .utf8 true)

def zigVariantOk (v : List Byte) : Bool :=
  v.all zigVariant

theorem spelled_version_matches_zig (loc : Locale) (v : List Byte) :
    shellVersion .spelled loc v = zigVersionOk v := by
  unfold shellVersion zigVersionOk
  congr 1
  funext b
  cases b <;> cases loc <;> rfl

theorem spelled_variant_matches_zig (loc : Locale) (v : List Byte) :
    shellVariant .spelled loc v = zigVariantOk v := by
  unfold shellVariant zigVariantOk
  congr 1
  funext b
  cases b <;> cases loc <;> rfl

theorem utf8_nonascii_version_is_refused :
    shellVersion .spelled .utf8 [.nonAscii] = false ∧ zigVersionOk [.nonAscii] = false := by
  decide

theorem utf8_nonascii_variant_is_refused :
    shellVariant .spelled .utf8 [.nonAscii] = false ∧ zigVariantOk [.nonAscii] = false := by
  decide

theorem ascii_version_is_kept :
    shellVersion .spelled .utf8 [.ascii, .ascii] = true ∧ zigVersionOk [.ascii, .ascii] = true := by
  decide
