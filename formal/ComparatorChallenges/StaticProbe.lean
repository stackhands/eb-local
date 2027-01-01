import ComparatorChallenges.StaticProbeModel

theorem static_probe_runs_a_relative_compiler (e : Entry) :
    probeStatus e true = 0 := by
  cases e <;> decide
