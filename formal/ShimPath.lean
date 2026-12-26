/-
tests/site/build-job.sh
tests/site/dev-tasks.sh
tests/site/guix-graft-under-dependents.sh
tests/site/lang-dev-tasks.sh
tests/site/nix-dev.sh
tests/site/replace-under-dependents.sh
tests/site/rtrash-job.sh
tests/site/spack-splice-under-dependents.sh
tests/site/static-dev.sh
tools/mask/check_arm_mask.sh
tools/release-prepare
shimPath
hasSlash
pathLookup
-/

/-- The prefix `./` that names an entry of the current directory. -/
def dotSlash : List Char := ['.', '/']

/-- True when `$0` contains a slash. -/
def hasSlash (arg0 : List Char) : Bool := arg0.contains '/'

/-- One PATH directory and the names it holds. -/
structure PathDir where
  dir : List Char
  names : List (List Char)
  deriving DecidableEq, Repr

/-- The path `dir/name`, or `./name` when `dir` is empty. -/
def joinDir (dir name : List Char) : List Char :=
  if dir.isEmpty then dotSlash ++ name else dir ++ ['/'] ++ name

/-- The first PATH directory that holds `name`, joined to `name`, or the empty path when none holds it. -/
def pathLookup (name : List Char) : List PathDir → List Char
  | [] => []
  | entry :: rest =>
    if entry.names.contains name then joinDir entry.dir name else pathLookup name rest

/-- The shim path from `$0`, the current-directory entries and the PATH directories. -/
def shimPath (arg0 : List Char) (cwd : List (List Char)) (path : List PathDir) : List Char :=
  if hasSlash arg0 then arg0
  else if cwd.contains arg0 then dotSlash ++ arg0
  else pathLookup arg0 path

theorem bare_name_in_cwd_resolves_here
    (name : List Char) (cwd : List (List Char)) (path : List PathDir)
    (bare : hasSlash name = false) (here : cwd.contains name = true) :
    shimPath name cwd path = dotSlash ++ name := by
  have _witness : shimPath ['d'] [['d']] [{ dir := ['p'], names := [['d']] }] = ['.', '/', 'd'] := by
    decide
  unfold shimPath
  rw [bare, here]
  rfl

theorem slashed_arg0_is_kept
    (arg0 : List Char) (cwd : List (List Char)) (path : List PathDir)
    (slash : hasSlash arg0 = true) :
    shimPath arg0 cwd path = arg0 := by
  have _witness : shimPath ['t', '/', 'd'] [['d']] [{ dir := ['p'], names := [['d']] }] = ['t', '/', 'd'] := by
    decide
  unfold shimPath
  rw [slash]
  rfl

theorem bare_name_absent_uses_path
    (name : List Char) (cwd : List (List Char)) (path : List PathDir)
    (bare : hasSlash name = false) (absent : cwd.contains name = false) :
    shimPath name cwd path = pathLookup name path := by
  have _witness : shimPath ['d'] [] [{ dir := ['p'], names := [['d']] }] = ['p', '/', 'd'] := by
    decide
  unfold shimPath
  rw [bare, absent]
  rfl
