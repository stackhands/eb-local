/-
  Data invariants for reapBesideLeader in src/main.zig.
-/

def reapBesideLeader (sawZombie sawLive confirmZombie foreignZombie : Bool) : Bool :=
  if sawZombie then true
  else if sawLive then true
  else if confirmZombie then true
  else if foreignZombie then false
  else false
