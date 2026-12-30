The pigz-path test looks up pigz on a PATH of its test bin and a private tools directory.
After the test's pigz removes itself, that lookup finds no pigz.
The extend, env, shim, release-hook and launcher tests use the same private tools directory.
The dev-line tests evaluate their caller-shell lines on that private tools directory.
That directory also links awk, tr, readlink, mkdir and uname.
When zsh is installed, that directory links zsh too.
It also links the compilers and linkers that `rpath-wrappers` looks up, when this host has them.
The uninstall, clean, forward, doctor, extend, env and dev command-line tests use a private tools directory.
The dev lifecycle, the dev build environment, the environment selection and the env-scrub checks use that directory too.
The storage fixture, the dev static checks and the Zig command-line fixtures use that directory too, so a host eessi-arch-guard stays off their PATH.
A host rtrash, eb-keep-logs, eb-staged-rebuild, rustc, module or eessi-arch-guard stays off that PATH.
Lean 4, Temporal Logic of Actions and Comparator check that a failed lookup stays failed on that PATH.
