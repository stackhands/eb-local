import ComparatorChallenges.ShimPathModel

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
