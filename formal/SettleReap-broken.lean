def reapBesideLeader (sawZombie sawLive confirmZombie : Bool) : Bool :=
  sawZombie || sawLive || (confirmZombie && false)

theorem exit_between_scans_is_collected :
    reapBesideLeader false false true = true := by
  decide
