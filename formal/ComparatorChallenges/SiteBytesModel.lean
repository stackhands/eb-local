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
