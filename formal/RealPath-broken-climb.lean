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
      | some .up => acc ++ [.up, .up]
      | some .down => acc.dropLast

def climb (steps : List Climb) : List Climb :=
  steps.foldl climbStep []

theorem parent_steps_keep_their_count :
    climb [.up, .up] = [.up, .up] ∧
    climb [.up, .up, .up] = [.up, .up, .up] ∧
    climb [.down, .up, .up, .up] = [.up, .up] := by
  have _witness : climb [.up, .up] = [.up, .up] := by
    decide
  decide
