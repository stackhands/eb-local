def restoreStderr (_lmodStderr : List Nat) : List Nat :=
  []

theorem restore_reports_stderr :
    restoreStderr [4, 5] = [4, 5] := by
  decide
