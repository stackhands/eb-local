The site acceptance scripts, the Arm mask check and `tools/release-prepare` run in Zig.
Each of those files is a POSIX shim that execs `eb-local __site`.
`tools/release-prepare` runs `zig build` in this tree and then `zig-out/bin/eb-local __site release-prepare`.
A missing `zig` stops the hook with status 127, and a failed `zig build` stops the hook with the build status.
The shims keep their paths, and the batch jobs keep their `#SBATCH` directives.
A step inside cvmfsexec re-enters the Zig program with argv.
Lean 4 and Temporal Logic of Actions check that a shim keeps its argv and has no Bash fallback.
The site fixtures keep the newline after the last line of each here-document.
The static-dev mountrepo task takes the status of grep.
A failed lookup of pigz replaces pigz-path.
A shim run by a bare name from its own directory finds itself in that directory.
A bare shim name that starts with a dash and is absent from the current directory is found on PATH.
The mask shim reads `EB_LOCAL_SITE_BIN` and `EB_LOCAL_BIN` before an executable first argument whose basename is `eb-local`.
