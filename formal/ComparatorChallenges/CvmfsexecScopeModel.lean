/-
src/cvmfsexec.zig
readMark
inside
lookup
src/main.zig
cvmfsexecProgram
enterCvmfsexec
-/

inductive MarkValue where
  | unset
  | garbled
  | recorded
  deriving DecidableEq, Repr

inductive MarkPlace where
  | otherBoot
  | otherNamespace
  | descendant
  | unrelated
  | unreadable
  deriving DecidableEq, Repr

inductive MarkState where
  | absent
  | held
  | foreign
  deriving DecidableEq, Repr

def placeHolds (place : MarkPlace) : Bool :=
  match place with
  | MarkPlace.otherBoot => false
  | MarkPlace.otherNamespace => true
  | MarkPlace.descendant => true
  | MarkPlace.unrelated => false
  | MarkPlace.unreadable => true

def readMark (value : MarkValue) (place : MarkPlace) : MarkState :=
  match value with
  | MarkValue.unset => MarkState.absent
  | MarkValue.garbled => MarkState.held
  | MarkValue.recorded => if placeHolds place then MarkState.held else MarkState.foreign

def insideRule (mark : MarkState) (cmdfd : Bool) (hostIds : Bool) : Bool :=
  mark == MarkState.held || (!hostIds && cmdfd)

inductive LookupSource where
  | checkout
  | itself
  | onPath
  | missing
  deriving DecidableEq, Repr

def lookupSource (named slashed checkout itself present onPath : Bool) : LookupSource :=
  if !named then (if onPath then LookupSource.onPath else LookupSource.missing)
  else if checkout then LookupSource.checkout
  else if itself then LookupSource.itself
  else if slashed || present then LookupSource.missing
  else if onPath then LookupSource.onPath else LookupSource.missing
