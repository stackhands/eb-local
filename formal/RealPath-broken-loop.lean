inductive Step where
  | loop
  | up
  | link
  | dir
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

def follow (steps : List Step) : List Step :=
  match steps with
  | [] => []
  | [.link] => [.dir]
  | step :: rest => step :: follow rest

def loopRemainder (rest : List Step) : List Step :=
  follow (norm (.loop :: rest))

theorem loop_remainder_stays_lexical :
    loopRemainder [.up, .link] = [.link] ∧
    loopRemainder [] = [.loop] ∧
    loopRemainder [.up] = [] := by
  have _witness : loopRemainder [.link] = [.loop, .link] := by
    decide
  decide
