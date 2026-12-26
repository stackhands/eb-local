`eb-local env --record` prints the `env` lines and ends `eb_local_apply` with `export EB_LOCAL_UNDO`, the original and applied value of each name those lines change.
`eb-local env --undo` restores each recorded name whose current value still equals the applied value.
A name changed afterwards is left alone, named on stderr, and kept in `EB_LOCAL_UNDO`.
`env --undo` rewrites `EB_LOCAL_UNDO` with the names it left alone, or unsets `EB_LOCAL_UNDO` when every recorded name was restored.
`eb-local env` without `--record` or `--undo` prints what it printed before.
`env --record --json` adds `EB_LOCAL_UNDO` to the `env --json` document.
`env --undo --json` prints one document of kind `env-undo`.
`eb-local dev` sets `PYTHONNOUSERSITE=1`, `UV_PYTHON_PREFERENCE=only-system` and `UV_PYTHON_DOWNLOADS=never` when those variables are unset.
With a Node.js module loaded, `dev` sets `npm_package_config_node_gyp_nodedir` to `EBROOTNODEJS` unless that variable is set.
A dev prefix that contains a colon or a newline still sets those three variables and `npm_package_config_node_gyp_nodedir`.
With a Glasgow Haskell Compiler (GHC) module loaded and `CABAL_CONFIG` unset, `dev` writes a cabal config under `EB_LOCAL_DEV_PREFIX` and sets `CABAL_CONFIG` to it.
The cabal config writes `program-default-options`, then a line indented by two spaces, `ghc-options: -pgmc gcc -pgml gcc`.
When `build.clear_foreign_prefixes` is on, `dev` drops foreign prefixes from the dev shell before those language defaults.
Lean 4 and Temporal Logic of Actions check the undo rule and the dev shell's language defaults.
`formal/ComparatorChallenges/` restates those Lean 4 theorems for Comparator.
