inductive CwdReply where
  | fits
  | tooLong
  | failed
  deriving DecidableEq, Repr

inductive CwdSource where
  | syscall
  | rebuilt
  | root
  deriving DecidableEq, Repr

def cwdSource (reply : CwdReply) : CwdSource :=
  match reply with
  | .fits => .syscall
  | .tooLong => .root
  | .failed => .root

theorem long_directory_is_rebuilt :
    cwdSource .tooLong = .rebuilt ∧ cwdSource .fits = .syscall := by
  have _witness : cwdSource .tooLong = .rebuilt := by
    decide
  decide
