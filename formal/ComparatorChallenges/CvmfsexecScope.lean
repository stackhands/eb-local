import ComparatorChallenges.CvmfsexecScopeModel

theorem mark_holds_under_its_entry :
    readMark MarkValue.recorded MarkPlace.otherNamespace = MarkState.held ∧
        readMark MarkValue.recorded MarkPlace.descendant = MarkState.held ∧
        insideRule MarkState.held false true = true := by
  decide

theorem foreign_mark_lapses :
    readMark MarkValue.recorded MarkPlace.otherBoot = MarkState.foreign ∧
        readMark MarkValue.recorded MarkPlace.unrelated = MarkState.foreign ∧
        insideRule MarkState.foreign false true = false := by
  decide

theorem unreadable_mark_holds :
    readMark MarkValue.garbled MarkPlace.otherBoot = MarkState.held ∧
        readMark MarkValue.recorded MarkPlace.unreadable = MarkState.held := by
  decide

theorem cmdfd_counts_in_user_namespace :
    readMark MarkValue.unset MarkPlace.descendant = MarkState.absent ∧
        insideRule MarkState.absent true false = true ∧
        insideRule MarkState.foreign true false = true ∧
        insideRule MarkState.absent true true = false ∧
        insideRule MarkState.absent false false = false := by
  decide

theorem lookup_keeps_local_order :
    lookupSource true false true true true true = LookupSource.checkout ∧
        lookupSource true false false true true true = LookupSource.itself ∧
        lookupSource true true false true true true = LookupSource.itself ∧
        lookupSource false false true true true true = LookupSource.onPath := by
  decide

theorem bare_absent_name_uses_path :
    lookupSource true false false false false true = LookupSource.onPath ∧
        lookupSource true false false false true true = LookupSource.missing ∧
        lookupSource true false false false false false = LookupSource.missing := by
  decide

theorem slashed_name_skips_path :
    lookupSource true true false false false true = LookupSource.missing ∧
        lookupSource true true false false true true = LookupSource.missing := by
  decide
