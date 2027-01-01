structure FetchReply where
  source : Nat
  digest : Nat
  deriving DecidableEq, Repr

def fetchVerified (want : Nat) (r : FetchReply) : Bool :=
  decide (r.digest = want)

def fetchPick (want : Nat) (replies : List FetchReply) : Option FetchReply :=
  match replies with
  | [] => some { source := 0, digest := 0 }
  | r :: rest => if fetchVerified want r then some r else fetchPick want rest

def fetchCached (want : Nat) (cache : Option FetchReply) : Option FetchReply :=
  match cache with
  | some r => if fetchVerified want r then some r else none
  | none => none

def fetchBuild (want : Nat) (cache : Option FetchReply) (replies : List FetchReply) : Option FetchReply :=
  match fetchCached want cache with
  | some r => some r
  | none => fetchPick want replies

def fetchSave (want : Nat) (cache : Option FetchReply) (replies : List FetchReply) : Option FetchReply :=
  match cache with
  | some _ => none
  | none => fetchPick want replies

def fetchSample (source digest : Nat) : FetchReply :=
  { source := source, digest := digest }

theorem fetch_build_verified (want : Nat) (cache : Option FetchReply) (replies : List FetchReply)
    (r : FetchReply) (h : fetchBuild want cache replies = some r) :
    r.digest = want := by
  have _witness : fetchBuild 7 (some (fetchSample 0 5)) [fetchSample 1 3, fetchSample 2 7] =
      some (fetchSample 2 7) := by
    decide
  have hpick : ∀ (xs : List FetchReply), fetchPick want xs = some r → r.digest = want := by
    intro xs
    induction xs with
    | nil =>
      intro hx
      simp [fetchPick] at hx
    | cons x rest ih =>
      intro hx
      by_cases hv : x.digest = want
      · have hc : fetchVerified want x = true := by simp [fetchVerified, hv]
        simp [fetchPick, hc] at hx
        rw [← hx]
        exact hv
      · have hc : fetchVerified want x = false := by simp [fetchVerified, hv]
        simp [fetchPick, hc] at hx
        exact ih hx
  cases cache with
  | none =>
    simp [fetchBuild, fetchCached] at h
    exact hpick replies h
  | some c =>
    by_cases hv : c.digest = want
    · have hc : fetchVerified want c = true := by simp [fetchVerified, hv]
      simp [fetchBuild, fetchCached, hc] at h
      rw [← h]
      exact hv
    · have hc : fetchVerified want c = false := by simp [fetchVerified, hv]
      simp [fetchBuild, fetchCached, hc] at h
      exact hpick replies h

theorem fetch_save_verified (want : Nat) (cache : Option FetchReply) (replies : List FetchReply)
    (r : FetchReply) (h : fetchSave want cache replies = some r) :
    cache = none ∧ r.digest = want := by
  have _witness : fetchSave 7 none [fetchSample 1 3, fetchSample 2 7] = some (fetchSample 2 7) ∧
      fetchSave 7 (some (fetchSample 0 5)) [fetchSample 2 7] = none := by
    decide
  cases cache with
  | some c => simp [fetchSave] at h
  | none =>
    simp [fetchSave] at h
    refine ⟨rfl, ?_⟩
    induction replies with
    | nil => simp [fetchPick] at h
    | cons x rest ih =>
      by_cases hv : x.digest = want
      · have hc : fetchVerified want x = true := by simp [fetchVerified, hv]
        simp [fetchPick, hc] at h
        rw [← h]
        exact hv
      · have hc : fetchVerified want x = false := by simp [fetchVerified, hv]
        simp [fetchPick, hc] at h
        exact ih h

theorem fetch_cache_hit_used (want : Nat) (c : FetchReply) (replies : List FetchReply)
    (h : c.digest = want) :
    fetchBuild want (some c) replies = some c := by
  have _witness : fetchBuild 7 (some (fetchSample 0 7)) [fetchSample 1 7] = some (fetchSample 0 7) := by
    decide
  have hc : fetchVerified want c = true := by simp [fetchVerified, h]
  simp [fetchBuild, fetchCached, hc]

theorem fetch_first_verified (want : Nat) (c : FetchReply) (skipped : List FetchReply)
    (r : FetchReply) (rest : List FetchReply) (hbad : c.digest ≠ want)
    (hs : ∀ x ∈ skipped, x.digest ≠ want) (hr : r.digest = want) :
    fetchBuild want (some c) (skipped ++ r :: rest) = some r := by
  have _witness : fetchBuild 7 (some (fetchSample 0 5))
      [fetchSample 1 3, fetchSample 2 7, fetchSample 3 7] = some (fetchSample 2 7) := by
    decide
  have hpick : fetchPick want (skipped ++ r :: rest) = some r := by
    induction skipped with
    | nil =>
      have hc : fetchVerified want r = true := by simp [fetchVerified, hr]
      simp [fetchPick, hc]
    | cons x tail ih =>
      have hx : x.digest ≠ want := hs x (by simp)
      have ht : ∀ y ∈ tail, y.digest ≠ want := fun y hy => hs y (by simp [hy])
      have hc : fetchVerified want x = false := by simp [fetchVerified, hx]
      simp [fetchPick, hc, ih ht]
  have hmiss : fetchVerified want c = false := by simp [fetchVerified, hbad]
  have hnone : fetchCached want (some c) = none := by simp [fetchCached, hmiss]
  simp [fetchBuild, hnone, hpick]

theorem fetch_none_when_all_bad (want : Nat) (replies : List FetchReply)
    (h : ∀ x ∈ replies, x.digest ≠ want) :
    fetchBuild want none replies = none ∧ fetchSave want none replies = none := by
  have _witness : fetchBuild 7 none [fetchSample 1 3, fetchSample 2 5] = none ∧
      fetchSave 7 none [fetchSample 1 3, fetchSample 2 5] = none := by
    decide
  have hpick : fetchPick want replies = none := by
    induction replies with
    | nil => simp [fetchPick]
    | cons x tail ih =>
      have hx : x.digest ≠ want := h x (by simp)
      have ht : ∀ y ∈ tail, y.digest ≠ want := fun y hy => h y (by simp [hy])
      have hc : fetchVerified want x = false := by simp [fetchVerified, hx]
      simp [fetchPick, hc, ih ht]
  simp [fetchBuild, fetchCached, fetchSave, hpick]
