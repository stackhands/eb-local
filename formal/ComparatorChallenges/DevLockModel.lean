/-
src/envapply.zig
staticCache
staticProbe
staticExport
lockedBody
-/

structure Dev where
  shell : Bool
  assigned : Bool
  lockLoaded : Bool
  staticExported : Bool
  restored : Bool
  deriving DecidableEq, Repr

def start : Dev := { shell := false, assigned := false, lockLoaded := false, staticExported := false, restored := false }

def cache (ok : Bool) (d : Dev) : Dev :=
  if ok then d else d

def afterCache (ok : Bool) (d : Dev) : Dev :=
  if ok then { d with assigned := true } else d

def lockStep (cpu : Bool) (version : Bool) (d : Dev) : Dev :=
  if cpu && version then { d with lockLoaded := true } else d

def probe (ok : Bool) (before : Dev) (after : Dev) : Dev :=
  if ok then { after with staticExported := true } else { before with restored := true }
