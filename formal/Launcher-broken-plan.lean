def extendBeforeLoad (env : List String) : List String :=
  "eb_local_plan_check" :: "LMOD_EXACT_MATCH" :: env

theorem extend_load_hides_plan_check :
    (extendBeforeLoad ["PATH"]).contains "eb_local_plan_check" = false := by
  decide
