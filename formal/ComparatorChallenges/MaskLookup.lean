import ComparatorChallenges.MaskLookupModel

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
