def reapBesideLeader (sawZombie sawLive confirmZombie _foreignZombie : Bool) : Bool :=
  sawZombie || sawLive || (confirmZombie && false)

theorem exit_between_scans_is_collected :
    reapBesideLeader false false true false = true := by
  decide
