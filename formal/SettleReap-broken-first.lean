def reapBesideLeader (_sawZombie sawLive confirmZombie _foreignZombie : Bool) : Bool :=
  sawLive || confirmZombie

theorem first_zombie_is_collected :
    reapBesideLeader true false false false = true := by
  decide
