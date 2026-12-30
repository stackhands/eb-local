import ComparatorChallenges.EnvUndoModel

open EbLocal

/-
src/envapply.zig
langGuards
scrubDev
writeCabal
cabalConfig
-/

theorem guard_fills_unset :
    guard .unset = .guard := by
  decide

theorem guard_keeps_user :
    guard .user = .user := by
  decide

theorem node_needs_module (s : Slot) :
    nodeDir false s = s := by
  cases s <;> rfl

theorem node_fills_unset :
    nodeDir true .unset = .guard := by
  decide

theorem cabal_needs_ghc (s : Slot) :
    (cabal false s).written = false ∧ (cabal false s).config = s := by
  cases s <;> exact ⟨rfl, rfl⟩

theorem cabal_keeps_user :
    (cabal true .user).written = false ∧ (cabal true .user).config = .user := by
  decide

theorem cabal_writes_when_loaded :
    (cabal true .unset).written = true ∧ (cabal true .unset).config = .guard := by
  decide

theorem cabal_ghc_options_in_section :
    ghcOptionsPlaces (cabalPlaces .top cabalLayout) = [.programDefaultOptions] := by
  decide

theorem scrub_off_unchanged (p : Paths) :
    scrub false p = p := by
  cases p <;> rfl

theorem scrub_on_cleans (p : Paths) :
    scrub true p = .clean := by
  cases p <;> rfl
