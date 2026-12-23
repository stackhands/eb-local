/-
  Data invariants for reapBesideLeader in src/main.zig.
-/

def reapBesideLeader (sawZombie sawLive confirmZombie : Bool) : Bool :=
  sawZombie || sawLive || confirmZombie

theorem exit_between_scans_is_collected :
    reapBesideLeader false false true = true := by
  decide

theorem first_zombie_is_collected :
    reapBesideLeader true false false = true := by
  decide

theorem live_member_is_not_empty :
    reapBesideLeader false true false = true := by
  decide

theorem no_member_is_empty :
    reapBesideLeader false false false = false := by
  decide
