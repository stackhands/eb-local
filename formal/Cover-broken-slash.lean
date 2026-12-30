def commonUnder (path root : List Nat) : Bool :=
  root.isPrefixOf path

theorem two_slash_root_stays_open :
    commonUnder [47, 47, 97, 47, 98] [47, 47, 97] = false ∧
    commonUnder [47, 47, 97] [47, 47, 97] = false ∧
    commonUnder [47, 47, 97, 47, 98] [47, 97] = true ∧
    commonUnder [47, 97, 47, 98] [47, 97] = true ∧
    commonUnder [47, 97, 98] [47, 97] = false := by
  have _witness : commonUnder [47, 47, 97, 47, 98] [47, 47, 97] = false := by
    decide
  decide
