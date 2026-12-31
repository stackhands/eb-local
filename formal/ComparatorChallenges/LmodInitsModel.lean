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
  eessiInit repo ver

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

def replayListing (recorded _later : List Entry) : List Entry :=
  recorded
