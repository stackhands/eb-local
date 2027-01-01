import ComparatorChallenges.LmodProbeModel

theorem doctor_skips_init_without_module :
    firstDefining [host, eessi] = some .eessi := by
  decide

theorem doctor_skips_unreadable_init :
    firstDefining [profile, eessi] = some .eessi := by
  decide

theorem doctor_names_first_defining_init :
    firstDefining [{ init := .host, readable := true, defines := true }, eessi] = some .host := by
  decide

theorem probe_starts_no_shell :
    (probeInit true).shell = false := by
  decide
