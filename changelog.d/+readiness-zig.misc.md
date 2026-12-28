`eb-local readiness` checks the EESSI client mount and local-module precedence in Zig.
`zig build` installs the same probe as the `eb-local-readiness` binary, and a release ships `eb-local-readiness-VERSION-ARCH-linux-musl`.
The Python `eb-local-readiness` program and its Python test are gone.
The output lines and exit status 0, 1 and 2 stay as they were.
Zig unit tests and a command-line test cover the probe, and a native Zig fuzz test feeds arbitrary bytes to its input parsing.
Lean 4 and Temporal Logic of Actions check the mount-table escapes, the covering mount, the CVMFS mount kinds, the module order and the empty-option refusal.
A negative number after an option takes Unicode decimal digits, as argparse does.
`COLUMNS` follows Python `int`, with one `_` between digits, Unicode decimal digits and a saturated overflow.
`zig build fuzz --fuzz=10K` fuzzes the readiness input parsing from an unstripped LLVM build.
A relative path climbs one parent for each `..`, as Python `os.path.realpath` does.
A working directory longer than one page is rebuilt from directory descriptors, and the process working directory stays unchanged.
On the same device, the rebuilt name is the directory entry whose index matches, as glibc getcwd does.
CPython 3.12 os.getcwd calls glibc getcwd, so a same-filesystem bind mount is not used while that entry is present.
A parent on another device is the first directory entry with that device and inode.
glibc getcwd stats every entry there and keeps the first device and inode match.
A path is under a root only when CPython `os.path.commonpath` of the two real paths equals that root.
At a symbolic link loop, the real path follows CPython 3.12 `os.path.realpath`, where CPython 3.13 and later resolve the rest of the path.
A quoted path escapes each code point that CPython 3.12 `repr` escapes.
Standard error writes an invalid UTF-8 byte as `\udcXX`, and standard output keeps that byte.
The usage line is measured in code points, as argparse measures it.
