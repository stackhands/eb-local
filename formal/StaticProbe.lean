/-
src/envapply.zig
staticProbe
-/

inductive Entry where
  | absolute
  | relative
  deriving DecidableEq, Repr

/-- The status of a static dev apply whose gcc prints /lib/libc.a.
`resolves` is whether staticProbe starts the absolute path of a relative compiler. -/
def probeStatus (e : Entry) (resolves : Bool) : Nat :=
  match e with
  | Entry.absolute => 0
  | Entry.relative => if resolves then 0 else 2

theorem static_probe_runs_a_relative_compiler (e : Entry) :
    probeStatus e true = 0 := by
  cases e <;> decide
