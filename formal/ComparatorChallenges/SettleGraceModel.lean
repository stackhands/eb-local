/-
  Data invariants for graceDeadline in src/main.zig.
-/

def graceBudget : Int := 500

def maxMillis : Int := 9223372036854775807

def graceDeadline (armed budget : Int) : Int :=
  armed + budget

def remaining (now armed budget : Int) : Int :=
  graceDeadline armed budget - now
