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
    | MountKind.absent => EntryChoice.direct
    | MountKind.other => EntryChoice.direct

def entryArgv (program repo self : Nat) (command : List Nat) : List Nat :=
  [program, repo, 0, self] ++ command

def innerOptedIn (argv : List Nat) : Bool :=
  match argv.drop 4 with
  | [] => false
  | first :: _ => first == 1

def launchStatus (child : Nat) : Nat := child

theorem entry_follows_mount_kind :
    entryChoice true MountKind.system false false = EntryChoice.direct ∧
        entryChoice true MountKind.namespaced false false = EntryChoice.refuse ∧
        entryChoice true MountKind.mountrepo false false = EntryChoice.enter ∧
        entryChoice true MountKind.absent false false = EntryChoice.enter ∧
        entryChoice true MountKind.other false false = EntryChoice.direct := by
  decide

theorem no_opt_in_runs_in_place :
    entryChoice false MountKind.absent false false = EntryChoice.direct ∧
        entryChoice false MountKind.mountrepo true false = EntryChoice.direct := by
  decide

theorem entry_argv_wraps_command :
    entryArgv 10 20 30 [40, 50] = [10, 20, 0, 30, 40, 50] := by
  decide

theorem entry_does_not_reenter :
    entryChoice true MountKind.absent true false = EntryChoice.refuse ∧
        entryChoice true MountKind.mountrepo false true = EntryChoice.refuse ∧
        entryChoice (innerOptedIn (entryArgv 10 20 30 [40])) MountKind.absent true false = EntryChoice.direct := by
  decide

theorem child_status_passes_through :
    launchStatus 37 = 37 ∧ launchStatus 0 = 0 := by
  decide
