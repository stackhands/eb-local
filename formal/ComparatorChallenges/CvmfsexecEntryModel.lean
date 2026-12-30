/-
src/cvmfsexec.zig
decide
inside
prefix
entryArgv
launch
src/main.zig
enterCvmfsexec
-/

inductive MountKind where
  | system
  | namespaced
  | mountrepo
  | absent
  | other
  deriving DecidableEq, Repr

inductive EntryChoice where
  | direct
  | enter
  | refuse
  deriving DecidableEq, Repr

def entryChoice (optedIn : Bool) (kind : MountKind) (inside : Bool) (repeated : Bool) : EntryChoice :=
  if !optedIn then EntryChoice.direct
  else if inside || repeated then EntryChoice.refuse
  else match kind with
    | MountKind.system => EntryChoice.direct
    | MountKind.namespaced => EntryChoice.refuse
    | MountKind.mountrepo => EntryChoice.enter
    | MountKind.absent => EntryChoice.enter
    | MountKind.other => EntryChoice.direct

def entryArgv (program repo self : Nat) (command : List Nat) : List Nat :=
  [program, repo, 0, self] ++ command

def innerOptedIn (argv : List Nat) : Bool :=
  match argv.drop 4 with
  | [] => false
  | first :: _ => first == 1

def launchStatus (child : Nat) : Nat := child
