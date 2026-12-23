def reapBesideLeader (sawZombie _sawLive confirmZombie _foreignZombie : Bool) : Bool :=
  sawZombie || confirmZombie

theorem live_member_is_not_empty :
    reapBesideLeader false true false false = true := by
  decide
