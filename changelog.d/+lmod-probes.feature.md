Doctor's Lmod init probe runs in Zig and starts no Bash.
`initDefinesModule` calls `launcher.probeInit`.
`probeInit` is true when `runsLmodFrom` finds the Lmod executable, or when the init or a file it sources defines `module` as a function or alias.
Doctor names the first readable init that `probeInit` and `runsLmodFrom` both accept.
An init that only `probeInit` accepts is one where builds find no Lmod executable and stop.
`mirror` loads modules through `zig_common.lmod`.
Lean 4 and Temporal Logic of Actions check the probe order, that the probe starts no shell, and that a mirror load applies the module changes and reports an Lmod failure.
