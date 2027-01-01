import ComparatorChallenges.AgedModel

theorem aged_keeps_older (c : Child) (cutoff : Nat) (h : c.newest < cutoff) :
    agedKeeps c cutoff = true := by
  simp [agedKeeps, h]

theorem aged_skips_newer (c : Child) (cutoff : Nat) (h : cutoff ≤ c.newest) :
    agedKeeps c cutoff = false := by
  simp [agedKeeps]
  omega

theorem aged_records_clean_children :
    agedRecords cleanChildren 2 = cleanChildren := by
  decide

theorem aged_records_sub :
    (agedRecords cleanChildren 2).any (fun c => c.dir) = true := by
  decide

theorem aged_appends_listed_children :
    (agedRun false true 2 agedInit).recorded = prior ++ childEntries := by
  decide

theorem aged_keeps_prior :
    (agedRun false true 2 agedInit).recorded.take prior.length = prior := by
  decide

theorem aged_listing_survives_scan :
    (agedScan (agedDrain true agedInit)).listed.map (readEntry (agedScan (agedDrain true agedInit)).buf)
      = Names childEntries := by
  decide

theorem aged_records_six :
    (agedRun false true 2 agedInit).recorded.length = 6 := by
  decide

theorem aged_records_sub_directory :
    (agedRun false true 2 agedInit).recorded.any (fun e => e.dir && e.name == .sub) = true := by
  decide

theorem aged_drain_keeps_recorded (copy : Bool) (s : Aged) :
    (agedDrain copy s).recorded = s.recorded := by
  rfl

theorem aged_scan_keeps_listed (s : Aged) :
    (agedScan s).listed = s.listed := by
  rfl

theorem aged_append_keeps_prior (cutoff : Nat) (s : Aged) :
    (agedAppend cutoff s).recorded.take s.recorded.length = s.recorded := by
  simp [agedAppend]
