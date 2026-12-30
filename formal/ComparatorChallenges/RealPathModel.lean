/-
src/readiness.zig
realPath
joinReal
currentDir
-/

inductive Step where
  | loop
  | up
  | link
  deriving DecidableEq, Repr

def push (acc : List Step) (step : Step) : List Step :=
  match step with
  | .up =>
      match acc with
      | [] => []
      | _ :: earlier => earlier
  | other => other :: acc

def norm (steps : List Step) : List Step :=
  (steps.foldl push []).reverse

def loopRemainder (rest : List Step) : List Step :=
  norm (.loop :: rest)

inductive Climb where
  | up
  | down
  deriving DecidableEq, Repr

def climbStep (acc : List Climb) (step : Climb) : List Climb :=
  match step with
  | .down => acc ++ [.down]
  | .up =>
      match acc.getLast? with
      | none => [.up]
      | some .up => acc ++ [.up]
      | some .down => acc.dropLast

def climb (steps : List Climb) : List Climb :=
  steps.foldl climbStep []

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
  | .tooLong => .rebuilt
  | .failed => .root
