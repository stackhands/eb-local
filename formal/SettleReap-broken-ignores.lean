def reapBesideLeader (sawZombie sawLive confirmZombie foreignZombie : Bool) : Bool :=
  if foreignZombie then false else sawZombie || sawLive || confirmZombie

theorem ignores_foreign_zombie
    (sawZombie sawLive confirmZombie foreignZombie : Bool) :
    reapBesideLeader sawZombie sawLive confirmZombie foreignZombie =
      (sawZombie || sawLive || confirmZombie) := by
  decide +revert
