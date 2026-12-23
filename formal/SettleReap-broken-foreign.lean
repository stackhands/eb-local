def reapBesideLeader (sawZombie sawLive confirmZombie foreignZombie : Bool) : Bool :=
  if foreignZombie then false else sawZombie || sawLive || confirmZombie

theorem foreign_zombie_keeps_a_live_member :
    reapBesideLeader false true false true = true := by
  decide
