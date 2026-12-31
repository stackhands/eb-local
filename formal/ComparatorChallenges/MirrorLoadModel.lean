/-
src/mirror.zig
lmodLoad
-/

inductive Change where
  | set (name value : String)
  | unset (name : String)
  deriving DecidableEq, Repr

def apply (env : List (String × String)) (c : Change) : List (String × String) :=
  match c with
  | .set n v => (n, v) :: env.filter (fun p => p.fst != n)
  | .unset n => env.filter (fun p => p.fst != n)

def applyAll (env : List (String × String)) (cs : List Change) : List (String × String) :=
  cs.foldl apply env

def lastError (cs : List Change) : Bool :=
  cs.any fun c =>
    match c with
    | .set n _ => n == "__LMOD_LAST_ERROR"
    | .unset _ => false

structure Load where
  shell : Bool
  env : List (String × String)
  reported : Bool
  deriving DecidableEq, Repr

def lmodLoad (status : Nat) (cs : List Change) : Load :=
  let env := applyAll [] cs
  let failed := status != 0 || lastError cs
  { shell := false, env := env, reported := failed }
