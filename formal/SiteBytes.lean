import ComparatorChallenges.SiteBytesModel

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
