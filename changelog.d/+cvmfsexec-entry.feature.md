`eb-local --cvmfsexec COMMAND` runs `cvmfsexec REPO -- eb-local COMMAND` when the CernVM-FS repository is absent or a mountrepo mount.
On a system mount the command runs in place, and inside a cvmfsexec namespace the entry refuses to enter again.
The entry returns the exit status of `cvmfsexec`.
`eb-local --help` lists `--cvmfsexec`.
Without `--cvmfsexec`, every other output and the exit status stay the same.
`zig build fuzz` also fuzzes the entry decision and argv in `src/cvmfsexec.zig`.
Lean 4 and Temporal Logic of Actions check the entry decision, the argv, the refusal to re-enter and the exit status.
`formal/ComparatorChallenges/` gains challenges for `CvmfsexecEntry`, `EnvApply`, `DevLock`, `StaticProbe` and `LmodProbe`.
