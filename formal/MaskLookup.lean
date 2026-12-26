/-
tools/mask/check_arm_mask.sh
maskBinary
-/

/-- The binary the mask shim can run. -/
inductive Source where
  | zigOut
  | siteBin
  | localBin
  | argument
  | path
  | none
  deriving DecidableEq, Repr

/-- The chosen binary and the arguments forwarded to it. -/
structure Run where
  source : Source
  args : List Nat
  deriving DecidableEq, Repr

/-- The mask shim's choice among zig-out/bin/eb-local, EB_LOCAL_SITE_BIN, EB_LOCAL_BIN, an eb-local first argument and PATH. -/
def maskBinary (zigOut siteBin localBin argument onPath : Bool) (args : List Nat) : Run :=
  { source :=
      if zigOut then .zigOut
      else if siteBin then .siteBin
      else if localBin then .localBin
      else if argument then .argument
      else if onPath then .path
      else .none,
    args := args }

theorem mask_argument_follows_site_binaries
    (zigOut siteBin localBin argument onPath : Bool) (args : List Nat) :
    maskBinary zigOut siteBin localBin argument onPath args =
      { source :=
          if zigOut then .zigOut
          else if siteBin then .siteBin
          else if localBin then .localBin
          else if argument then .argument
          else if onPath then .path
          else .none,
        args := args } := by
  have _witness : (maskBinary false true true true true [1]).source = .siteBin := by
    decide
  cases zigOut <;> cases siteBin <;> cases localBin <;> cases argument <;> cases onPath <;> rfl
