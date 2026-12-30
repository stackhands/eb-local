/-
  Data invariants for reapBesideLeader in src/main.zig.
-/

def reapBesideLeader (sawZombie sawLive confirmZombie foreignZombie : Bool) : Bool :=
  if sawZombie then true
  else if sawLive then true
  else if confirmZombie then true
  else if foreignZombie then false
  else false

theorem exit_between_scans_is_collected :
    reapBesideLeader false false true false = true := by
  decide

theorem first_zombie_is_collected :
    reapBesideLeader true false false false = true := by
  decide

theorem live_member_is_not_empty :
    reapBesideLeader false true false false = true := by
  decide

theorem no_member_is_empty :
    reapBesideLeader false false false false = false := by
  decide

theorem foreign_zombie_keeps_a_live_member :
    reapBesideLeader false true false true = true := by
  decide

theorem ignores_foreign_zombie
    (sawZombie sawLive confirmZombie foreignZombie : Bool) :
    reapBesideLeader sawZombie sawLive confirmZombie foreignZombie =
      (sawZombie || sawLive || confirmZombie) := by
  decide +revert
