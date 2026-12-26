/-
src/site_fixtures.zig
fixture
src/site_dev.zig
sMountrepo
src/site_jobs.zig
pigzThroughModule
lookupBytes
-/

def newline : Nat := 10

def multiline (lines : List (List Nat)) : List Nat :=
  match lines with
  | [] => []
  | l :: rest => rest.foldl (fun acc line => acc ++ [newline] ++ line) l

def heredoc (lines : List (List Nat)) : List Nat :=
  lines.foldl (fun acc line => acc ++ line ++ [newline]) []

def fixture (lines : List (List Nat)) : List Nat := multiline lines ++ [newline]

def mountrepoStatus (_doctor grep : Nat) : Nat := grep

structure Lookup where
  status : Nat
  output : List Nat
  deriving DecidableEq, Repr

def lookupBytes (l : Lookup) : List Nat :=
  if l.output.isEmpty && l.status != 0 then [] else l.output ++ [newline]

def pigzPath (before : List Nat) (early : Nat) (l : Lookup) : List Nat :=
  if early != 0 then before else lookupBytes l

theorem fixture_keeps_heredoc_newline :
    fixture [[97], [98, 99]] = heredoc [[97], [98, 99]] ∧
    fixture [[97]] = [97, 10] := by
  decide

theorem mountrepo_status_is_grep :
    mountrepoStatus 1 0 = 0 ∧ mountrepoStatus 0 1 = 1 ∧ mountrepoStatus 3 2 = 2 := by
  decide

theorem failed_lookup_replaces_pigz_path :
    pigzPath [47, 111, 10] 0 { status := 1, output := [] } = [] ∧
    pigzPath [47, 111, 10] 0 { status := 0, output := [47, 112] } = [47, 112, 10] := by
  decide

theorem early_pigz_failure_keeps_path :
    pigzPath [47, 111, 10] 5 { status := 1, output := [] } = [47, 111, 10] := by
  decide
