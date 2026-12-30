def reapBesideLeader (_sawZombie _sawLive _confirmZombie _foreignZombie : Bool) : Bool :=
  true

theorem no_member_is_empty :
    reapBesideLeader false false false false = false := by
  decide
