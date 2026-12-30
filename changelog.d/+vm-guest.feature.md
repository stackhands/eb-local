The guest setup of `__vm-run` runs in Zig.
Zig reads the job document, checks the CPU view, and execs COMMAND with its own arguments.
A COMMAND that is itself a shell command still runs that shell.
Lean 4 and Temporal Logic of Actions check that a refused guest skips COMMAND and that the guest setup starts no shell.
COMMAND receives the environment of the job document, so the PATH and EESSI variables that the CPU check writes stay in that check.
COMMAND also receives `PWD`, which names the working directory.
The verified guest tests run inside a root built under the fixture, so they need no host `/cvmfs`.
A refused user namespace or recursive private mount of `/` skips the guest tests unless `EB_LOCAL_REQUIRE_TOOLS=1`.
The CPU check reads `/proc/cpuinfo` through `cat` on the job PATH, so QEMU user mode supplies the target CPU view.
The CPU check reads that file directly when `cat` fails to start or prints nothing.
