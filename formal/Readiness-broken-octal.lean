def octalDigit (b : Nat) : Bool :=
  decide (48 ≤ b ∧ b ≤ 55)

def unescape (bytes : List Nat) : List Nat :=
  match bytes with
  | 92 :: a :: b :: c :: rest =>
      if octalDigit a && octalDigit b && octalDigit c then
        let v := (a - 48) * 64 + (b - 48) * 8 + (c - 48)
        (if v > 255 then 0 else v) :: unescape rest
      else
        92 :: unescape (a :: b :: c :: rest)
  | x :: rest => x :: unescape rest
  | [] => []

def under (path root : List Nat) : Bool :=
  root.isPrefixOf path

def splitSlash : List Nat → List (List Nat)
  | [] => [[]]
  | 47 :: rest => [] :: splitSlash rest
  | b :: rest =>
      match splitSlash rest with
      | [] => [[b]]
      | h :: t => (b :: h) :: t

def pathComps (path : List Nat) : List (List Nat) :=
  (splitSlash path).filter fun p => !p.isEmpty && p != [46]

def pathAbs (path : List Nat) : Bool :=
  match path with
  | 47 :: _ => true
  | _ => false

def joinTail : List (List Nat) → List Nat
  | [] => []
  | p :: rest => 47 :: (p ++ joinTail rest)

def joinSlash : List (List Nat) → List Nat
  | [] => []
  | p :: rest => p ++ joinTail rest

def canonicalSpelling (path : List Nat) : List Nat :=
  let c := pathComps path
  if pathAbs path then 47 :: joinSlash c else joinSlash c

def commonSpelling (path : List Nat) : Bool :=
  path == canonicalSpelling path

def commonUnder (path root : List Nat) : Bool :=
  if pathAbs path != pathAbs root then false
  else if commonSpelling root == false then false
  else (pathComps root).isPrefixOf (pathComps path)

structure Entry where
  depth : Nat
  cvmfs : Bool
  deriving DecidableEq, Repr

def pick (entries : List Entry) : Option Entry :=
  entries.foldl
    (fun best e =>
      match best with
      | none => some e
      | some b => if b.depth ≤ e.depth then some e else some b)
    none

inductive Fs where
  | cvmfs
  | fuseCvmfs
  | fuse
  | other
  deriving DecidableEq, Repr

inductive Src where
  | cvmfs2
  | cvmfs2Hash
  | cvmfsHash
  | other
  deriving DecidableEq, Repr

def isCvmfs (fs : Fs) (src : Src) : Bool :=
  match fs with
  | .cvmfs => true
  | .fuseCvmfs => true
  | .fuse =>
      match src with
      | .other => false
      | _ => true
  | .other => false

def precedenceStatus (localAt upstreamAt : Option Nat) : Nat :=
  match localAt, upstreamAt with
  | none, _ => 1
  | some _, none => 0
  | some l, some u => if l < u then 0 else 1

def emptyStatus (repoEmpty prefixEmpty : Bool) : Nat :=
  if repoEmpty || prefixEmpty then 2 else 0

theorem octal_escape_decodes :
    unescape [92, 48, 52, 48] = [32] ∧
    unescape [92, 51, 55, 55] = [255] ∧
    unescape [92, 52, 48, 48] = [256] ∧
    unescape [92, 48, 56] = [92, 48, 56] := by
  have _witness : unescape [92, 49, 51, 52] = [92] := by
    decide
  decide

theorem under_stops_at_component_boundary (x y : Nat) :
    under [x, y] [x] = true ∧ under [x] [x] = true ∧ under [x] [x, y] = false := by
  have _witness : under [1, 2] [1] = true ∧ under [12] [1] = false := by
    decide
  simp [under]

theorem two_slash_root_stays_open :
    commonUnder [47, 47, 97, 47, 98] [47, 47, 97] = false ∧
    commonUnder [47, 47, 97] [47, 47, 97] = false ∧
    commonUnder [47, 47, 97, 47, 98] [47, 97] = true ∧
    commonUnder [47, 97, 47, 98] [47, 97] = true ∧
    commonUnder [47, 97, 98] [47, 97] = false := by
  have _witness : commonUnder [47, 47, 97, 47, 98] [47, 47, 97] = false := by
    decide
  decide

theorem later_equal_mount_wins :
    pick [⟨2, false⟩, ⟨2, true⟩] = some ⟨2, true⟩ ∧
    pick [⟨3, true⟩, ⟨2, false⟩] = some ⟨3, true⟩ ∧
    pick [⟨1, false⟩, ⟨3, true⟩, ⟨2, false⟩] = some ⟨3, true⟩ := by
  have _witness : pick [⟨0, false⟩, ⟨0, true⟩] = some ⟨0, true⟩ := by
    decide
  decide

theorem fuse_cvmfs_is_cvmfs (src : Src) :
    isCvmfs .cvmfs src = true ∧
    isCvmfs .fuseCvmfs src = true ∧
    isCvmfs .fuse src = (src != .other) ∧
    isCvmfs .other src = false := by
  have _witness : isCvmfs .fuse .cvmfs2 = true := by
    decide
  cases src <;> decide

theorem local_before_upstream_passes (l u : Nat) :
    precedenceStatus (some l) (some u) = (if l < u then 0 else 1) ∧
    precedenceStatus none (some u) = 1 ∧
    precedenceStatus (some l) none = 0 := by
  have _witness : precedenceStatus (some 0) (some 1) = 0 ∧ precedenceStatus (some 1) (some 0) = 1 := by
    decide
  simp [precedenceStatus]

theorem empty_option_exits_two (repoEmpty prefixEmpty : Bool) :
    emptyStatus repoEmpty prefixEmpty = 2 ↔ (repoEmpty = true ∨ prefixEmpty = true) := by
  have _witness : emptyStatus true false = 2 := by
    decide
  cases repoEmpty <;> cases prefixEmpty <;> decide
