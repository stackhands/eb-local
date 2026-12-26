# Comparator challenges

`formal/ComparatorChallenges/EnvUndoModel.lean` is the vocabulary for the env undo and dev language theorems.
`formal/ComparatorChallenges/LookupPathModel.lean` is the vocabulary for the lookup PATH.
`formal/ComparatorChallenges/SessionEnvModel.lean` is the vocabulary for the env path the site session records.
Another Comparator challenge keeps its own model file beside it.
Each challenge module imports it and states its theorems with `sorry`.
`formal/EnvUndo.lean` and `formal/DevLang.lean` import the same vocabulary and Lean 4 checks those statements.
`formal/LookupPath.lean` imports `formal/ComparatorChallenges/LookupPathModel.lean`.
`formal/SessionEnv.lean` imports `formal/ComparatorChallenges/SessionEnvModel.lean`.
[Comparator](https://github.com/leanprover/comparator) checks that both modules state the same theorems.
It also checks that the solution uses only `propext`, `Quot.sound` and `Classical.choice`.

| Challenge | Theorems |
|---|---|
| `EnvUndo.lean` | `undo_restores_unchanged`, `undo_keeps_later_change`, `undo_reports_later_change`, `undo_is_idempotent` |
| `DevLang.lean` | `guard_fills_unset`, `guard_keeps_user`, `node_needs_module`, `node_fills_unset`, `cabal_needs_ghc`, `cabal_keeps_user`, `cabal_writes_when_loaded`, `cabal_ghc_options_in_section`, `scrub_off_unchanged`, `scrub_on_cleans` |
| `LookupPath.lean` | `failed_lookup_stays_failed`, `bin_pigz_is_found`, `failed_guard_lookup_stays_failed`, `bin_guard_is_found` |
| `SessionEnv.lean` | `session_env_survives_narrowed_path`, `session_env_keeps_recorded` |

Each `.json` file names the challenge module, the solution module, the theorem names and the permitted axioms.
`formal/comparator_check.zig` reads every `formal/ComparatorChallenges/*.json` and refuses an empty challenge set.

## Run the check

```sh
zig build comparator
```

`zig build formal` runs the same check in the same step as the existing Lean 4 and Temporal Logic of Actions checks.

Install `comparator`, `landrun` and `lean4export` on `PATH` to use Comparator.
Lean 4.34.1 is the pinned toolchain, so use the standalone Comparator.
`COMPARATOR` names another Comparator binary.

The same check by hand, from `formal/`:

```sh
lake build
lake env comparator ComparatorChallenges/EnvUndo.json
```

## Fallback

`formal/comparator_check.zig` uses its fallback when `comparator` is absent from `PATH`.
The fallback builds both modules with `lake build`.
It then exports each challenged theorem from the challenge module and from the solution module with `formal/ExportStatement.lean`.
The export lists the theorem's type, the declarations that type uses, and the axioms Lean 4 used for that theorem.
The fallback compares the two statements line by line and refuses any axiom outside the permitted list.
The exports are written to `.zig-cache/comparator-fallback/`.

`zig build comparator -Dcomparator-mode=fallback` forces the fallback.
`zig build comparator -Dcomparator-mode=comparator` requires `comparator` on `PATH`.

The fallback trusts the Lean kernel that built the solution.
Comparator is the stronger check and is used whenever it is installed.
