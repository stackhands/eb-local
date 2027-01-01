/-
.github/workflows/workstation.yml
.github/workflows/arm-mask.yml
restore the cached pigz source
fetch the pigz source, checked
cache the verified pigz source
-/

structure FetchReply where
  source : Nat
  digest : Nat
  deriving DecidableEq, Repr

def fetchVerified (want : Nat) (r : FetchReply) : Bool :=
  decide (r.digest = want)

def fetchPick (want : Nat) (replies : List FetchReply) : Option FetchReply :=
  match replies with
  | [] => none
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
