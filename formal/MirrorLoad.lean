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

theorem mirror_load_starts_no_shell :
    (lmodLoad 0 [.set "EBROOTGCC" "/opt/gcc"]).shell = false := by
  decide

theorem mirror_load_applies_in_order :
    (lmodLoad 0 [.set "ROOT" "/opt", .set "ROOT" "/opt/gcc"]).env = [("ROOT", "/opt/gcc")] := by
  decide

theorem mirror_load_unsets :
    (lmodLoad 0 [.set "OLD" "1", .unset "OLD"]).env = [] := by
  decide

theorem mirror_load_reports_last_error :
    (lmodLoad 0 [.set "__LMOD_LAST_ERROR" "missing"]).reported = true := by
  decide

theorem mirror_load_reports_nonzero :
    (lmodLoad 1 [.set "ROOT" "/opt"]).reported = true := by
  decide

theorem mirror_load_reports_success :
    (lmodLoad 0 [.set "ROOT" "/opt"]).reported = false := by
  decide
