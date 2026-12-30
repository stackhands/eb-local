The build and extend launchers of `eb-local` run in Zig.
`buildCommand` and `extend.commandLine` start this program's own launcher entry.
`env` and `dev` print Zig constants for their caller-shell lines, and the build launcher and the extend launcher apply those settings in Zig.
`doctor` names the first readable init whose shell defines `module` and from which the build launcher can run Lmod, in the order the build launcher tries the Lmod inits, and the note says the build applies it.
The build launcher applies the first readable init from which it can run Lmod, whatever that init's shell defines, and `doctor` considers only an init whose shell defines `module`.
The test-ops Lmod double for the build launcher and the extend launcher is Zig.
Fixture module effects and the Python named by an `eb` shim run with argv, and that double starts no shell.
An extend root of `/` holds every absolute install path that does not contain `/../`.
A failed extend load prints Lmod's stderr and returns the nonzero Lmod status.
The extend load does not see `eb_local_plan_check`.
The initial EESSI restore prints Lmod's stderr.
Lean 4 and Temporal Logic of Actions check that a control install path wins, that a fixture load starts no shell, that an extend root of `/` accepts an absolute install path, that a failed extend load keeps the Lmod status, that the extend load does not see `eb_local_plan_check`, and that the initial EESSI restore prints Lmod's stderr.
The `env` and `dev` lines and both replays classify `EESSI_VERSION` with a spelled ASCII class, and the build replay classifies `EB_LOCAL_VARIANT` with a spelled ASCII class, so a caller locale does not keep a byte that the Zig launcher refuses.
