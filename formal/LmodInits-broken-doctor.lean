/-
src/launcher.zig locateLmod, eessiInit, buildLaunch
src/main.zig lmodInits, doctor, explainBuild
src/legacy_explain.zig build_head
-/

inductive Repo where
  | unset
  | empty
  | plain
  | dotdot
  | relative
  deriving DecidableEq, Repr

inductive Ver where
  | unset
  | empty
  | plain
  | dotdot
  | slash
  | leadingDot
  deriving DecidableEq, Repr

inductive Entry where
  | absent
  | eessi (repo : Repo) (ver : Ver)
  | host
  | profile
  deriving DecidableEq, Repr

def repoRejected (repo : Repo) : Bool :=
  repo == .dotdot

def verRejected (ver : Ver) : Bool :=
  ver == .dotdot || ver == .slash || ver == .leadingDot

def eessiInit (repo : Repo) (ver : Ver) : Entry :=
  if repoRejected repo then .absent
  else
    let r := if repo == .unset || repo == .empty then Repo.plain else repo
    let v := if ver == .unset || ver == .empty then Ver.plain else ver
    if verRejected v then .absent else .eessi r v

def lmodInitsEessi (repo : Repo) (ver : Ver) : Entry :=
  let r := if repo == .dotdot || repo == .unset || repo == .empty then Repo.plain else repo
  let v := if verRejected ver || ver == .unset || ver == .empty then Ver.plain else ver
  .eessi r v

def order (named : Bool) (eessi : Entry) : List Entry :=
  if named then [.host, eessi, .profile] else [eessi, .host, .profile]

def listed (file : Entry) : Entry :=
  file

def failureListing (named : Bool) (repo : Repo) (ver : Ver) : List Entry :=
  (order named (eessiInit repo ver)).map listed

/-- Whether the init at this entry is readable, its shell defines module, and the build launcher can run Lmod from it. -/
def defines (file : Entry) (readable : List Entry) : Bool :=
  file != .absent && readable.contains file

def doctorNames (order : List Entry) (readable : List Entry) : Entry :=
  match order.find? (fun f => defines f readable) with
  | some f => f
  | none => .absent

theorem doctor_eessi_is_locate_eessi :
    lmodInitsEessi .dotdot .plain = eessiInit .dotdot .plain := by
  decide

theorem rejected_repo_is_absent :
    eessiInit .dotdot .plain = .absent := by
  decide

theorem rejected_version_is_absent :
    eessiInit .plain .dotdot = .absent ∧ eessiInit .plain .slash = .absent := by
  decide

theorem leading_dot_version_is_absent :
    eessiInit .plain .leadingDot = .absent := by
  decide

theorem unset_values_use_defaults :
    eessiInit .unset .unset = .eessi .plain .plain := by
  decide

theorem failure_lists_located_order :
    failureListing false .plain .leadingDot = [.absent, .host, .profile] := by
  decide

theorem failure_lists_named_order :
    failureListing true .dotdot .plain = [.host, .absent, .profile] := by
  decide

theorem doctor_skips_absent_eessi :
    doctorNames (order false (lmodInitsEessi .plain .leadingDot)) [.eessi .plain .plain, .host] = .host := by
  decide

theorem doctor_names_first_defining_init :
    doctorNames (order false (lmodInitsEessi .plain .plain)) [.eessi .plain .plain, .host] = .eessi .plain .plain := by
  decide

def replayListing (recorded _later : List Entry) : List Entry :=
  recorded

theorem replay_failure_lists_recorded_order :
    replayListing (order false (eessiInit .plain .plain)) (order false (eessiInit .plain .dotdot)) = [.eessi .plain .plain, .host, .profile] := by
  decide
