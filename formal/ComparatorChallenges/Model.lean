/-
src/readiness.zig
unescapeMount, covers, deeper, isCvmfsMount, precedence, evaluate
-/

def octalDigit (b : Nat) : Bool :=
  decide (48 ≤ b ∧ b ≤ 55)

def unescape (bytes : List Nat) : List Nat :=
  match bytes with
  | 92 :: a :: b :: c :: rest =>
      if octalDigit a && octalDigit b && octalDigit c then
        ((a - 48) * 64 + (b - 48) * 8 + (c - 48)) :: unescape rest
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
