<!-- Generated from docs/orgmode/reference/cli.org by docs/export.el; edit that file. -->

# The eb-local command

`eb-local` builds and installs software with EasyBuild on top of EESSI 2026.06, into a directory you or your project own, and prints the shell lines that load EESSI and what you installed.
This page describes the static binary on this branch's `main`.
The repository's shell shim delegates every command to this Zig program.

## Synopsis

```text
eb-local [OPTION]... <easyconfig> [eb options]
eb-local [OPTION]... --explain <easyconfig> [eb options]
eb-local [OPTION]... --variant perf|debug <easyconfig> [eb options]
eb-local [OPTION]... --cpu-target TARGET [--mask auto|cpuid|kvm|tcg] [--mask-allow-archspec-mismatch] [--no-audit] <easyconfig> [eb options]
eb-local eb [--] [eb options]
eb-local --explain eb [--] [eb options]
eb-local [OPTION]... env [--strict] [--json]
eb-local [OPTION]... dev [--strict] [--pure] [--replace] [--json] [--buildenv MODULE] [--static[=MODE]] [--envrc] [--lock | --locked] [MODULE...]
eb-local [OPTION]... leave
eb-local rpath-wrappers [--for FAMILY | --unwrapped]
eb-local check [--static] [--recursive] [--quiet] [--json] FILE...
eb-local check (--module NAME/VERSION... | --dev | --prefix DIR) [--static] [--recursive] [--quiet] [--json]
eb-local audit-isa PATH --target TARGET [--json] [--allow FILE] [--objdump PATH]
eb-local [OPTION]... submit [--on NAME,...] [--print] <easyconfig> [eb options]
eb-local [OPTION]... list [--json | --missing] [NAME[/VERSION]...]
eb-local [OPTION]... doctor [--json] [--strict] [--workspace PATH] [--cvmfs] [--cvmfs-parallel N] [--mpi] [--profiling] [--cpu-target TARGET]
eb-local lmod-cache --modulepath DIR[:DIR] --cache-dir DIR --timestamp FILE [--spider CMD] [--verify]
eb-local lmod-cache --prefix DIR [--eessi-version VER] [--update-cmd CMD] [--dry-run]
eb-local modulerc --module-tree DIR [--default MODULE]...
                   [--alias NAME=MODULE]... [--hide MODULE]... [--dry-run | --check] [--json]
eb-local [OPTION]... clean [--logs-older-than DAYS] [--no-logs] [--sources] [--workspaces]
                           [--dry-run] [--delete] [--json]
eb-local [OPTION]... config [--check | --env | --get KEY] [--json]
eb-local [OPTION]... profiles [--json]
eb-local [OPTION]... uninstall NAME/VERSION... [--target TARGET] [--dry-run] [--delete] [--usage-log FILE]
eb-local [OPTION]... restore NAME/VERSION... [--dry-run]
eb-local site [list | show NAME | install NAME | check FILE] [--set KEY=VALUE]... [--to FILE] [--force]
eb-local overlay materialize --overlay FILE --base PATH [--out-dir DIR] [--dry-run | --check]
eb-local overlay bump [--eb-stack PATH] [--] [eb-stack package bump options...]
eb-local overlay plan [--eb-stack PATH] [--] [eb-stack package plan options...]
eb-local mirror plan --target CPU... [--module NAME...] [--output FILE]
eb-local mirror sync --plan FILE DEST
eb-local mirror missing --plan FILE [--mirror DIR] [--output FILE]
eb-local mirror exec [--mirror DIR] [--] COMMAND...
eb-local help | -h | --help | --version
```

`OPTION` is one of `--profile NAME`, `--project DIR`, `--config FILE` and `--workstation`, which the options below describe.

`eb-local --help` prints:

```text
eb-local: install and build software on top of EESSI 2026.06, into a
directory you own.
  Global: --workstation forces managed recipe builds onto private local
          storage on this machine, even when Slurm is present.

  eb-local <easyconfig> [eb options]   build and install with EasyBuild
  eb-local --explain <easyconfig> [eb options]
                                       the commands that build runs, as shell lines,
                                       its checks as comments; creates and runs nothing
  eb-local --variant perf|debug <easyconfig> [eb options]
                                       build that easyconfig with debug symbols and frame
                                       pointers (perf) or unoptimised (debug), as a module
                                       whose version ends in -perf or -debug
  eb-local --cpu-target TARGET [--mask auto|cpuid|kvm|tcg] [--mask-allow-archspec-mismatch] [--no-audit] <easyconfig> [eb options]
                                       build for another CPU target on this machine: TARGET is
                                       an EESSI subdirectory (x86_64/amd/zen4) or its last
                                       component (zen4). The build sees that CPU through the
                                       route --mask picks, refuses to go on when the EESSI
                                       detection, archspec, gcc and CPUID do not all name the
                                       target, and audits the installed binaries for
                                       instructions the target lacks
  eb-local eb [--] [eb options]        load EESSI-extend and run eb; configured prefix, no Slurm job.
                                       At most one of EESSI_USER_INSTALL, EESSI_PROJECT_INSTALL,
                                       EESSI_SITE_INSTALL, EESSI_CVMFS_INSTALL may be set, and a
                                       present empty value counts as set; with none set,
                                       configuration selects a user or project install.
                                       eb runs only if the module's install path is in the
                                       tree that variable selects
  eb-local --explain eb [--] [eb options]
                                       the script eb runs, with its arguments; runs nothing
  eb-local env [--strict] [--json]       lines that make your installed modules visible;
                                       --strict exits when the EESSI init file is missing
                                       (also when EB_LOCAL_ENV_STRICT=1)
  eb-local dev [--strict] [--pure] [--replace] [--json] [--buildenv MODULE] [--static[=MODE]] [--envrc] [--lock | --locked] [MODULE...]
                                       the same, plus MODULEs and a build environment,
                                       so gcc, make, cmake and meson just work;
                                       --strict exits when the EESSI init file is missing
                                       (also when EB_LOCAL_ENV_STRICT=1);
                                       --buildenv names the build environment to load;
                                       --static links with the real compilers. MODE is
                                       exec, pie or musl; a bare flag is exec;
                                       --json prints the change as JSON, for env too;
                                       --envrc writes that line to .envrc for direnv;
                                       --pure purges loaded modules and LD_* first;
                                       --replace records prior state and replaces the
                                       modules loaded by an earlier --replace;
                                       --lock records what loads in eb-local.lock,
                                       --locked loads exactly that again
  eb-local leave                       lines that restore the state before dev --replace
  eb-local rpath-wrappers [--for FAMILY | --unwrapped]
                                       lines that put RPATH wrappers for the compilers
                                       on PATH first; dev uses them when no build
                                       environment exists for the loaded compilers.
                                       --unwrapped: only clang, clang++, flang,
                                       flang-new and ld.lld, where no wrapper comes
                                       first; dev adds them after a build environment
  eb-local check [--static] [--recursive] [--quiet] [--json] FILE...
                                       whether a program or library built here runs here:
                                       its architecture, loader, run paths and libraries;
                                       --static fails a loader, a needed library or a run path;
                                       --recursive audits resolved DT_NEEDED libraries too
  eb-local check (--module NAME/VERSION... | --dev | --prefix DIR) [--static] [--recursive] [--quiet] [--json]
                                       the same for every ELF file in those installations,
                                       the dev tree, or DIR; a file that is not ELF is skipped.
                                       --quiet prints a file only when it has a problem
  eb-local audit-isa PATH --target TARGET [--json] [--allow FILE] [--objdump PATH]
                                       every instruction under PATH that needs a CPU feature
                                       TARGET, an EESSI subdirectory such as x86_64/amd/zen3
                                       or aarch64/neoverse_n1, lacks, per ELF file, with counts;
                                       exit 1 when there is one. --allow FILE replaces the list
                                       of packages with run-time dispatch; --objdump names the
                                       disassembler
  eb-local submit [--on NAME,...] [--print] <easyconfig> [eb options]
                                       one batch job per node type the site file lists
                                       in build.node_types, each building the recipe for
                                       its CPU target; --print shows the jobs instead.
                                       Deprecated, and removed in 4.0.0: --explain
                                       prints an sbatch line for each node type
  eb-local list [--json | --missing] [NAME[/VERSION]...]
                                       what you installed, for which CPU targets, and
                                       what this node's target lacks; --json prints one
                                       line of JSON with schema_version 1; --missing
                                       lists only modules missing on this node's target
  eb-local doctor [--json] [--strict] [--workspace PATH] [--cvmfs] [--cvmfs-parallel N] [--mpi] [--profiling] [--cpu-target TARGET]
                                       what in this shell, node or configuration would
                                       stop a build or a module load; changes nothing;
                                       --json prints one line of JSON with schema_version 1.
                                       --strict exits 1 on warn lines as well as FAIL.
                                       --workspace probes PATH without starting a build.
                                       --cvmfs checks the CernVM-FS client and how it is mounted.
                                       --cvmfs-parallel N (1 to 8) reads repository
                                       metadata from N tasks inside an allocation.
                                       --mpi reports libfabric and UCX, and inside an
                                       allocation runs a two-rank hello per approved transport
                                       --profiling reports whether perf may sample and
                                       debuggers attach, and finds perf, valgrind and gdb
                                       --cpu-target TARGET reports whether this machine can
                                       present TARGET, and by which route
  eb-local lmod-cache --modulepath DIR[:DIR] --cache-dir DIR
                      --timestamp FILE [--spider CMD] [--verify]
                                       write Lmod's spiderT.lua for those module
                                       directories, and a timestamp one second
                                       older, so Lmod trusts the cache. A spider
                                       that fails leaves both files unchanged.
                                       --spider names the spider program;
                                       default: spider. --verify compares
                                       cached and uncached module inventories.
                                       Does not read the site file
  eb-local lmod-cache --prefix DIR [--eessi-version VER] [--update-cmd CMD]
                      [--dry-run]
                                       for every CPU target under DIR, refresh
                                       .lmod/cache with Lmod's cache updater
                                       (like EESSI's update_lmod_caches.sh).
                                       --dry-run lists targets; existing
                                       --modulepath mode is unchanged
  eb-local modulerc --module-tree DIR [--default MODULE]...
                     [--alias NAME=MODULE]... [--hide MODULE]... [--dry-run | --check] [--json]
                                       write DIR/.modulerc.lua with the
                                       defaults, aliases and hidden versions named;
                                       preserve other lines. --dry-run prints the file;
                                       --check reports drift and writes nothing;
                                       --json prints one line of JSON with schema_version 1
  eb-local clean [--logs-older-than DAYS] [--no-logs] [--sources] [--workspaces]
                 [--dry-run] [--delete] [--json]
                                       remove what eb-local left behind; --no-logs
                                       leaves the logs; --json prints one line of JSON
  eb-local config [--check | --env | --get KEY] [--json]
                                       the settings in force and where each came from;
                                       --check also reads every secret (values not shown);
                                       --env prints them as EB_LOCAL_* lines for export;
                                       --get prints one resolved key's value (secret sources only);
                                       --json is for the default output or --check, not --env or --get
  eb-local profiles [--json]           the profiles the configuration defines; --json
                                       prints one line of JSON with schema_version 1
  eb-local uninstall NAME/VERSION... [--target TARGET] [--dry-run] [--delete]
                                       [--usage-log FILE]
                                       remove an installation and its module file, for
                                       every CPU target (or only TARGET), to the trash with
                                       rtrash. --usage-log asks eb-keep-logs whether the
                                       prefix is in FILE, and removes nothing when that exits 2
  eb-local restore NAME/VERSION... [--dry-run]
                                       bring them back from the trash, read-only again
  eb-local site [list | show NAME | install NAME | check FILE] [--set KEY=VALUE]... [--to FILE] [--force]
                                       a site file from a template built in, or from a
                                       template file (a NAME with a slash); install
                                       writes config.toml beside this program, mode 644;
                                       site list takes --json for machine-readable output
  eb-local overlay materialize --overlay FILE --base PATH [--out-dir DIR] [--dry-run | --check]
                                       apply a digest-pinned overlay; writes a materialized
                                       easyconfig and provenance.toml, or refuses when the
                                       base digest changed; --dry-run validates and lists
                                       the outputs without writing them; --check reports drift
                                       and writes nothing
  eb-local overlay bump [--eb-stack PATH] [--] [eb-stack package bump options...]
  eb-local overlay plan [--eb-stack PATH] [--] [eb-stack package plan options...]
                                       run eb-stack package bump or plan by subprocess only
  eb-local mirror plan --target CPU... [--module NAME...] [--output FILE]
                                       where EESSI is mounted, list the paths that the
                                       named modules need for each CPU target
  eb-local mirror sync --plan FILE DEST
                                       copy them with rsync, or as a tar stream to - (stdout)
  eb-local mirror missing --plan FILE [--mirror DIR] [--output FILE]
                                       list the paths of a plan that a copy lacks, a plan
                                       that tops the copy up without rewriting it
  eb-local mirror exec [--mirror DIR] [--] COMMAND...
                                       run COMMAND with the copy read-only at the EESSI path,
                                       in a user namespace, on a host without CernVM-FS;
                                       EB_LOCAL_MIRROR names the copy without --mirror
  eb-local help | --version

Every configured command, including eb, takes --profile NAME, --project DIR
(a shared project directory instead of $HOME/eessi), --config FILE and
--workstation. The last forces managed builds onto this machine's disk.
Use env and dev with eval:

  eval "$(eb-local env)"
  eval "$(eb-local dev FFTW/3.3.10-GCC-15.2.0)"

Configuration: the site file (the first of config.toml beside this program
or its checkout root, /etc/eb-local/config.toml, eb-local.conf beside this
program or its checkout root, and /etc/eb-local.conf), then
~/.config/eb-local/config.toml,
then EB_LOCAL_* variables (EB_LOCAL_SECRET_NAME=SOURCE for a secret),
then options. Without sbatch on PATH or a nonempty SLURM_* variable,
managed builds use private workstation storage automatically. Otherwise
they use the allocation's own node-local mount; a successful build removes its workspace unless
EB_LOCAL_KEEP_WORK=1. Secrets reach eb's environment only, and logs
written during a build are cleaned of them. A build gets every secret,
unless build.secrets or EB_LOCAL_BUILD_SECRETS names the ones it gets.

--config FILE, or EB_LOCAL_CONFIG=FILE without it, is read in place of the
site file when root or this program's owner owns it, otherwise in place of
your ~/.config/eb-local/config.toml when you own it; the other file is
still read, and only a site file may set the storage settings.

The eb-local script in a source checkout resolves its real directory,
tries zig-out/bin/eb-local there, then searches each PATH directory for
another eb-local.
```

## Arguments

The first word names the command.
Without a command, the words go to `eb` in the order given, the easyconfig and `eb`'s own options, and eb-local builds.
`--profile`, `--project`, `--config`, `-h` and `--help` are eb-local's wherever they come, and `--explain` is eb-local's before the first word that goes to `eb`.
After `eb`, every word goes to `eb` except `-h` and `--help`; after `eb --`, every word does, so `eb-local eb -- --help` prints `eb`'s help.
`--env` as the first word is an alias for `env`.

## Options

| Option | Meaning |
|---|---|
| `--profile NAME` | Use the profile NAME, in place of `EB_LOCAL_PROFILE` and `default_profile`. |
| `--project DIR` | Install into, and load from, the project directory DIR instead of the prefix, as the `project` setting does. |
| `--workstation` | Force managed recipe builds to use private local workspace storage on this machine, even when Slurm is present. |
| `--config FILE` | Read FILE in place of the site file when root or the owner of this program owns it; otherwise in place of `~/.config/eb-local/config.toml`, when you own it. The other file is still read. |
| `--explain` | Before an easyconfig, or before `eb`: print what would run, and create and run nothing. |
| `--variant NAME` | Before an easyconfig: build it as the `perf` or `debug` variant, described in the `--variant` section below. Before `submit`: `submit` keeps the option and puts it on the batch command. Another command refuses it. |
| `--cpu-target TARGET` | Before an easyconfig: build for the CPU target TARGET on this machine, described in the `--cpu-target` section below. |
| `--mask ROUTE` | With `--cpu-target`: `auto`, `cpuid`, `kvm` or `tcg`. |
| `--mask-allow-archspec-mismatch` | With `--cpu-target` on the kvm or tcg route: accept an archspec name that differs from the target. archspec reports `aarch64` under qemu-user for lack of `evtstrm`, so an aarch64 `--mask tcg` build needs it. |
| `--no-audit` | With `--cpu-target`: skip the instruction audit after the build. |
| `-h`, `--help`, `help` | Print the usage on stdout and exit 0. |
| `--version` | Print the version line on stdout and exit 0. |
| `--json` | On `list`, `check`, `doctor`, `modulerc`, `clean`, `config`, `profiles`, and `site list`: print one line of JSON with `schema_version` 1 on stdout instead of the text report. Not with `config --env` or `config --get`. |

Each option that takes a value also takes it after an equals sign, as in `--profile=gpu`.
An empty value is refused either way, with `OPTION needs a value`.
`eb` applies `--profile`, `--project` and `--config` through the same configuration selection as `env`; `site`, `check` and `rpath-wrappers` take them and do not use them.

The version line names the program, its version, the target and optimize mode of the build, the Zig version, and the commit given to `zig build` as `-Dcommit`, or `unknown`.
Built with `zig build --release=safe -Dcommit=0123abc`, it prints:

```text
eb-local 3.6.0 (x86_64-linux-musl, safe, zig 0.17.1, 0123abc)
```

Between `v3.5.0` and `v3.6.0` the command line adds `--variant`, `--cpu-target`, `--mask`, `--mask-allow-archspec-mismatch`, `--no-audit`, `doctor --profiling` and the `audit-isa` command; no flag was removed or renamed.

## Commands

### A build

Build `<easyconfig>` with EasyBuild through EESSI-extend, for the CPU target of this node, and install it into the prefix, or into the project directory with `--project`.
A build runs only inside a Slurm job, in a workspace of its own in the job's node-local mount, `<storage.node_local_root>/<storage.node_local_mount>`.
Outside a job it builds nothing: it names the allocation the site suggests, and an `sbatch` line for each node type in `build.node_types`, and exits 2.
Its first line names the command that prints what it runs:

```text
eb-local: what this runs: eb-local --explain pigz-2.8-GCCcore-15.2.0.eb --robot
```

A build that succeeds removes its workspace, unless `EB_LOCAL_KEEP_WORK` is `1`, and ends with the line that makes what it installed visible:

```text
eb-local: done. To use the modules in a new shell or job:
  eval "$(eb-local env)"
```

A failed build keeps its workspace until the job ends.
A build exits with `eb`'s status.
In a shell without a module command, a build, `env` and `dev` source the first Lmod init they can read: `$LMOD_PKG/init/bash`, or `/usr/share/lmod/lmod/init/bash` with `LMOD_PKG` unset, then `/etc/profile.d/lmod.sh`, then EESSI's own, the one `eb-local eb` sources; `eb-local doctor` names the one a build would source.
In a shell whose module command finds no `stack.module` on `MODULEPATH`, such as one a distribution's Lmod package sets up, they first add EESSI's module directory, `init/modules` under `EESSI_CVMFS_REPO`, `/cvmfs/software.eessi.io` unless set.
Stopped by a signal, it removes the secret values from the logs and then stops with the same signal.

### `--explain`

Print the script a build runs, and create and run nothing, inside a Slurm job or outside one.
The output is, in order: comments that say where the build installs, the checks it makes first, and whether each secret reaches `eb`; the variables it sets for the script, with `W` standing for its workspace; a `set --` line with the script's arguments; and the script itself.
With `build.node_types` in the site file, the comments also hold an `sbatch` line for each node type, which runs the same build as a batch job there.

The script does what you would type to use EESSI-extend by hand: clear the install variables a login shell may carry, set one of `EESSI_USER_INSTALL` or `EESSI_PROJECT_INSTALL`, load `EESSI/2026.06`, then `EESSI-extend`, which reads that variable as it loads, check that the install path EESSI-extend set is in `<prefix>/versions`, and run `eb`.
With `W` set to a workspace a build made, which holds `build`, `cache`, `cargo`, `source-index` and `tmp`, such as one a failed build kept or one kept with `EB_LOCAL_KEEP_WORK=1`, `bash` runs the printed text as a build runs its script; the checks before it and the cleaning of logs after it are eb-local's own.

### `--variant`

`--variant perf` and `--variant debug` build the easyconfig named first, and only that one, with other compiler flags, and install it as its own module beside the optimised one.
eb-local copies the easyconfig into the workspace, with `eb --copy-ec` when it is given by name, appends a few lines to the copy, and builds the copy.

| Variant | Toolchain options added | Module version ends in |
|---|---|---|
| `perf` | `debug` (`-g`), and `-fno-omit-frame-pointer -mno-omit-leaf-frame-pointer` in the C, C++ and Fortran flags; the optimisation stays | `-perf` |
| `debug` | `debug` (`-g`) and `noopt` (`-O0`) | `-debug` |

The flags reach the C, C++ and Fortran compilers through EasyBuild's toolchain; Rust, Go and other compilers do not get them.
An easyconfig with the `SYSTEM` toolchain keeps its options and gets only the suffix.
Dependencies build as usual.
`--explain` shows the variant as `EB_LOCAL_VARIANT` and `EB_LOCAL_VARIANT_BLOCK`, the lines appended.
With another command, including `eb`, `env`, `config`, `profiles` and `dev`, it is refused: those would otherwise run as if it were not there, and `eb` would install the optimised module. `submit` keeps it and puts it on the batch command.
[Build software to profile or debug](../howto/build-for-profiling.md) uses both.

### `--cpu-target`

`--cpu-target TARGET` builds the easyconfig for another CPU target than this machine's, and installs it where EESSI-extend puts software for that target.
TARGET is an EESSI software subdirectory such as `x86_64/amd/zen4`, `x86_64/intel/icelake` or `aarch64/neoverse_n1`, or its last component when only one subdirectory ends in it (`zen4`; `generic` needs the architecture too).
[Build for another CPU target](../howto/build-for-another-cpu.md) walks through a build.

`--mask` picks how the build sees the target CPU.

| `--mask` | Route | Reaches |
|---|---|---|
| `auto` | `cpuid` when this host can present TARGET that way, else `kvm` for the same architecture, else `tcg`; the host's own target needs no mask |  |
| `cpuid` | CPUID faulting (x86\_64) or a masked `getauxval` (aarch64), and a `/proc/cpuinfo` of the target bound in a user and mount namespace | x86\_64 targets with a profile, on a host that traps CPUID (Intel since Linux 4.12, AMD since 6.17); aarch64 targets with a profile on an aarch64 host |
| `kvm` | `eb-local __vm-run --mode kvm`, a virtual machine with the target's CPU model | the host's architecture |
| `tcg` | `eb-local __vm-run --mode tcg`, an emulated CPU | any architecture, slowly |

The `kvm` and `tcg` routes refuse, naming `__vm-run`, in an eb-local that does not have the helper.

The profiles for the `cpuid` route are in `share/eb-local/mask/profiles.conf`, which `tools/mask/gen_profiles.py` writes from `tools/mask/targets.toml` and the CPUID rule files in `tools/mask/rules`.
They cover `x86_64/amd/zen2`, `zen3`, `zen4`, `x86_64/intel/skylake_avx512`, `cascadelake`, `icelake`, `sapphirerapids`, `aarch64/neoverse_n1` and `aarch64/generic`.
A mask only removes what the host has: `sapphirerapids` needs a host with AVX512-FP16 and AMX, so an AMD host refuses it.

The `cpuid` route runs the whole build in an unprivileged user and mount namespace that keeps your user id, with the target's `/proc/cpuinfo` bound over the real one, and a library in `LD_PRELOAD` that answers every CPUID as the target.
The library is compiled with the host's `cc` on first use into `$XDG_CACHE_HOME/eb-local/mask-KEY` (`~/.cache/eb-local/mask-KEY`), where KEY is a hash of its source, the compiler's target triple and the C library's version.
A host without CPUID faulting is refused; the build never falls back to a native one.
`--cpu-target` with the target this host already is needs no mask.

All routes set `EESSI_SOFTWARE_SUBDIR_OVERRIDE` to TARGET for the build, and run EasyBuild with the hooks of the EESSI stack plus one rule: GROMACS gets `-DGMX_SIMD` from TARGET (`AVX_512` for the AVX-512 targets, `AVX2_256` for zen2 and zen3), unless its configure options set it.
GROMACS chooses the SIMD level of a CPU with an Intel brand string by timing AVX-512 FMA loops, and a Zen 5 host measures one unit and picks `AVX2_256`, so without the rule the Ice Lake tree on such a host holds an AVX2 build.

Before `eb` starts, in the mask, the build checks and refuses to go on unless each of these names TARGET:

| Check | Source |
|---|---|
| `/dev/fd` exists | without it EESSI's `eessi_archdetect.sh` fails and EESSI picks the generic target |
| EESSI archdetect | `eessi_archdetect.sh cpupath`, first entry |
| archspec | `archspec.cpu.host()`, when the EESSI Python imports it |
| gcc | the `-march` (x86\_64) or `-mcpu` (aarch64) of `gcc -march=native` |
| CPUID vendor, faulting | a probe run in the mask |

After a successful build, `eb-local audit-isa DIR --target TARGET` runs on each directory the build installed, and a non-zero result fails the run; `--no-audit` skips it, and is required in an eb-local that has no `audit-isa`.
Each installed directory gets `easybuild/eb-local-build-mode.json`, with `cpu_target`, `route`, `profile`, `host_cpu`, `kernel`, `eb_local_version` and `isa_audit` (`pass`, `fail` or `skipped`).

`--explain` shows the route and the variables it sets, `EB_LOCAL_CPU_TARGET` and `EESSI_SOFTWARE_SUBDIR_OVERRIDE`.
The `sbatch` lines of `submit`, and the replay hints, carry `--cpu-target`, `--mask`, `--mask-allow-archspec-mismatch` and `--no-audit`.
`eb-local doctor --cpu-target TARGET` reports whether CPUID faulting works here, whether `/dev/kvm` and the Quick Emulator (QEMU) binaries exist, and which route `auto` would take.

### eb

Load EESSI and EESSI-extend in a bash with no profile and no rc file, and run `eb` with the arguments, with no Slurm job.
With no install variable set, it exports `EESSI_USER_INSTALL` for the configured `prefix`, or `EESSI_PROJECT_INSTALL` for the configured `project`, exactly as `env` does.
An install variable already in the environment remains authoritative.
`doctor` warns when that explicit variable selects a different mode or path from the configured destination; it does not warn when no install variable is exported because `eb` supplies the configuration itself.
EESSI-extend takes the install mode from the install variables, of which at most one of `EESSI_USER_INSTALL`, `EESSI_PROJECT_INSTALL`, `EESSI_SITE_INSTALL` and `EESSI_CVMFS_INSTALL` may be set; a present, empty one counts.
With more than one set, `eb` runs nothing and the command exits 3.

| Variable | Mode | Prefix | Process umask |
|---|---|---|---|
| `EESSI_USER_INSTALL` | user | created when the value is not empty | 077 |
| `EESSI_PROJECT_INSTALL` | project | not created; its owner sets the group and the setgid bit | 002 |
| `EESSI_SITE_INSTALL` | site | the init's site software path | 022 |
| `EESSI_CVMFS_INSTALL` | cvmfs | the EESSI software path | 022 |
| none | user or project | the configured `prefix` (by default `$HOME/eessi`) or `project` | 077 or 002 |

The module sets `EASYBUILD_UMASK` to the same end, with the sticky bit for a user prefix and the setgid bit for a project, and `eb` gets no `--umask`, so that value stands.
User installs therefore change from umask 022 in the 1.x script to 077 in the Zig program, and other users can no longer read them.
An argument of `eb`'s still overrides it: `--umask=022` is what a user-namespace build needs when Lmod, running as uid 0, skips a directory that others cannot search.
The module's help text says `$HOME/EESSI`; on EESSI 2026.06 it uses `$HOME/eessi`.
Before EESSI-extend loads, the script unsets host Rust and CMake wrappers, such as `RUSTC_WRAPPER` and `CMAKE_C_COMPILER_LAUNCHER`, and puts the compatibility layer's `usr/bin`, with its `ld`, first on `PATH`, even when `rustc` is not installed.
EasyBuild builds under `$WORKING_DIR/easybuild`; the module sets `WORKING_DIR` to `/tmp/$USER` when it is not set, and `eb` leaves it as you set it.
Downloaded source archives stay in `<install-prefix>/.eb-local/sources`, rather than below that temporary working directory, unless the shell already exports `EASYBUILD_SOURCEPATH`.
Configured `[eessi]` variables and `build.site_toolchains` reach the EESSI hooks; an exported variable of the same name takes precedence.
`--profile`, `--project` and `--config` select the same settings for `eb` as for `env`.

Once EESSI-extend has loaded, the script exits 2 before `eb` runs when the install path the module set is outside the tree the install variable selects, or when `EASYBUILD_INSTALLPATH_SOFTWARE` or `EASYBUILD_INSTALLPATH_MODULES` is set.
Otherwise the command exits with `eb`'s status.

With `EB_LOCAL_EESSI_EXTEND` set, not empty and not `0`, every argument of `eb-local` goes to `eb`, as after `eb-local eb --`.

### `--explain eb`

Print the configured environment exports and the script `eb` runs, after a `set --` line with its arguments, and run nothing.
With more than one install variable set, it prints nothing on stdout and exits 3.

### env

Print the shell lines that load EESSI and then EESSI-extend for the prefix, or the project directory, which puts the modules installed there on `MODULEPATH`.
Run them with `eval "$(eb-local env)"`.
When stdout is a terminal, it also says on stderr that the lines change nothing until the shell runs them.
When the shell that runs the lines has no `module` command, they return 1 before they unset or export anything, and that shell stays up unless it has errexit. `--strict` still exits the shell, and it checks the init file first.

| Option | Meaning |
|---|---|
| `--strict` | Check that the EESSI init file exists in the emitted lines and exit 2 if absent (also when `EB_LOCAL_ENV_STRICT=1`). The `exit` is in the lines, so it ends the shell that evaluates them: meant for a job script, not an interactive shell. |
| `--json` | Print, in place of the lines, the change they make to the environment, as one line of JSON. |

With `--json`, eb-local runs the lines in a bash child and prints how that shell's environment then differs from the caller's: `{"schema_version":1,"kind":"env","set":[{"name":...,"value":...}],"unset":[...]}`, both lists sorted by name. A shell that cannot evaluate POSIX lines applies it; in nushell:

```text
def --env --wrapped eb [...args] {
  let change = (^eb-local ...$args --json | from json)
  $change.set | reduce --fold {} {|var, acc| $acc | upsert $var.name $var.value } | load-env
  hide-env --ignore-errors ...$change.unset
}
eb env
eb dev FFTW/3.3.10-GCC-15.2.0
```

Only variables are in the change. Shell functions and aliases, such as Lmod's `module`, stay in the bash child, so a later `module load` in the other shell is not possible this way; name the modules on the `dev` line. What the lines print goes to stderr. If the lines fail in bash, nothing is printed and the status is 1.

### dev

Print the lines `env` prints, then the lines that load the modules `dev.modules` names and those named on the line, then a build environment, and that set `EB_LOCAL_DEV_PREFIX` to `<prefix>/dev/<EESSI version>/<CPU target>`, with the GPU target appended when EESSI found one.
When `rpath-wrappers` fails, the lines return its status before setting `EB_LOCAL_DEV_PREFIX`. Evaluating them in an interactive shell does not close that shell.
Static mode records the real compilers and puts a shim first on `PATH`.
The shim drops run-path flags on a link. A compile is left unchanged, except `musl`, which rewrites it through zig.
It also replaces `gfortran` and `ld`. The compiler runs `ld` from `PATH`, and in static mode the shim comes first, which is why `ld` is replaced: the build environment's wrapper would write the run path. A direct `gfortran` link is the same shim. The GCC build environment does not wrap `f77` or `f95`.
A bare `--static` is `exec` and adds `-static`.
`pie` adds `-fPIE` and `-static-pie`.
`musl` sets `CC` and `CXX` to zig with a musl target.
The lines refuse a build environment that is not the GCC one.
`musl` refuses Rust, because EESSI has no musl standard library for it.
A library module is refused when `musl` comes from configuration, and warned about when the flag is on the command.
The lines also set `PKG_CONFIG` to query static libraries, and they comment the Meson flags `--default-library=static --prefer-static`.

| Option | Meaning |
|---|---|
| `--strict` | Check that the EESSI init file exists in the emitted lines and exit 2 if absent (also when `EB_LOCAL_ENV_STRICT=1`). As for `env`, the `exit` ends the shell that evaluates the lines. |
| `--json` | Print the change the lines make to the environment as one line of JSON, as `env --json` does, with `kind` `dev`. |
| `--buildenv MODULE` | Load MODULE as the build environment whatever the compilers, as `dev.buildenv` does. |
| `--static[=MODE]` | Link with the real compilers. `MODE` is `exec`, `pie` or `musl`. A bare flag is `exec`. `exec` adds `-static`. `pie` adds `-fPIE` and `-static-pie`. `musl` uses zig for C and C++. |
| `--envrc` | Write the line that evaluates this `dev` to `.envrc` in the working directory, for direnv, and print nothing on stdout. |
| `--replace` | Record the state before the first replacement, and unload only modules recorded by the previous replacement before loading this dev. |

`dev --envrc MODULE...` writes three lines to `.envrc`:

```sh
# >>> eb-local dev >>> rerun `eb-local dev --envrc` to change these lines
eval "$(/path/to/eb-local dev MODULE...)"
# <<< eb-local dev <<<
```

The program is named by its own path, and `--config`, `--profile`, `--project` and `--buildenv` are repeated on the line. A block already in the file is replaced and every other line is kept; a file without one gets it appended. A begin line without its end line is refused. Run `direnv allow` once per change. direnv evaluates the file in bash and gives the calling shell the change, so the environment follows the directory in bash, zsh, fish, nushell and the other shells direnv has a hook for, and is taken back on leaving it. As with `--json`, only variables reach the calling shell.

| `--pure` | Before anything loads, run `module purge` and unset `LD_LIBRARY_PATH`, `LD_PRELOAD` and `LD_AUDIT`. |
|---|---|
| `--lock` | Run the lines in a bash child and write what loaded to `eb-local.lock` in the working directory; print nothing on stdout. |
| `--locked` | Print the lines that load exactly the modules of `eb-local.lock`, from a purged shell. Takes no MODULE. |

`dev --lock MODULE...` records what a dev environment resolved to: `stack.module`, the EESSI version, the CPU target (`EESSI_SOFTWARE_SUBDIR`), the accelerator target, and every loaded module with its version, in load order, the build environment among them. The file is one line of JSON with `kind` `dev-lock`. It is not written when the lines load no module.

`dev --locked` loads that list and nothing else: it purges first, as `--pure` does, and names every module in full, so Lmod resolves nothing. A lock written with another `stack.module` is refused. When the shell's CPU target is not the lock's, the lines say so and load none of its modules; node types with the same CPU target share their binaries, so a lock from one loads on the other. When the lock records an EESSI version and the shell's `EESSI_VERSION` is different, the lines say so and load none of its modules. A lock with no recorded version still loads. `--json` and `--envrc` work with `--locked`: `dev --envrc --locked` writes the locked line to `.envrc`.

Without `--pure`, the modules the shell already has stay loaded beside the ones `dev` names, and the loader variables stay as they are, with a warning for `LD_LIBRARY_PATH`. With it, the build environment is the stack, the named modules and the build environment only. Sticky modules survive `module purge`. A site that preloads a library for every process (XALT through `LD_PRELOAD`) loses that in this shell.

A `MODULE` starts with a letter or digit and holds letters, digits, `.`, `_`, `+`, `-` and single slashes, with none at the end.
With `LD_LIBRARY_PATH` set in the shell, `dev` warns on stderr.

### leave

Print shell lines that restore the state recorded by the first `dev --replace` in `EB_LOCAL_DEV_SAVED`.
Run them with `eval "$(eb-local leave)"`.
The current record is `eb-local-dev-v4`.
It stores every variable `dev` sets: the `eb-local-dev-v3` set, the compilers and flags, `EB_LOCAL_DEV_STATIC`, `EB_LOCAL_DEV_ZIG`, `LINKER`, `LD_RUN_PATH`, the install variables, and the Cargo linker variables, including the host `CARGO_TARGET_*` names.
`dev --static` unsets `LD_RUN_PATH`. `leave` restores the recorded value, or unsets it when it was unset.
The lines unload modules absent from the recorded prior list, reload that list in order, restore those variables, then unset `EB_LOCAL_DEV_SAVED`.
`eb-local-dev-v3`, `eb-local-dev-v2` and `eb-local-dev-v1` remain accepted.
`leave` restores what a record stored.
A `leave` of a `v1`, `v2` or `v3` record leaves `CC`, `CFLAGS` and the other v4-only names untouched.
A direct `leave` of a `v1` or `v2` record unsets the `v3` names that record did not store.
A promoted record records the live value of every name the dev script assigns or unsets that the older record did not store.
That is the install variables, `CMAKE_ARGS`, `EB_LOCAL_MESON_INSTALL_RPATH`, the language paths, the Cargo variables, and every name `dev --static` assigns, including `CC`, `CFLAGS`, `LDFLAGS`, `LD_RUN_PATH` and `EB_LOCAL_DEV_STATIC`.
`leave` restores a set value and unsets one that was unset.
A name the script never touches is `k`, and `leave` neither exports nor unsets that name.
A missing, malformed or unsupported record is refused.

### rpath-wrappers

Write RPATH wrappers for the compilers and linkers on `PATH` into a directory below `$XDG_CACHE_HOME/eb-local`, or `$HOME/.cache/eb-local` without it, and print the lines that put that directory first on `PATH` and name it in `EB_LOCAL_RPATH_WRAPPERS`.
The names it wraps are `gcc`, `g++`, `c++`, `cc`, `gfortran`, `clang`, `clang++`, `flang`, `flang-new`, `icx`, `icpx`, `ifx`, `nvc`, `nvc++`, `nvfortran`, `ld`, `ld.bfd`, `ld.gold` and `ld.lld`.

| Option | Meaning |
|---|---|
| `--for FAMILY` | Say on stderr that no build environment for the FAMILY compilers is available, as `dev` does. |
| `--unwrapped` | Wrap only the `clang`, `clang++`, `flang`, `flang-new` and `ld.lld` on `PATH` that no other wrapper comes before, and print nothing when there are none. |

Without `--unwrapped`, finding nothing to wrap is exit 1.

A wrapper adds a run path, when its command links, for each directory named with `-L` or `--library-path`, for the directory of each existing `lib*.so` or `lib*.so.N` file named by its absolute path, and for each `LIBRARY_PATH` entry when it wraps a compiler driver. The arguments in a response file, `@FILE`, count as its own; one it cannot read is passed on unchanged.

### \_\_vm-run

Internal: eb-local runs it for the builds that mask the CPU view, and it is not in `--help`; its options can change in any release.

```text
eb-local __vm-run --mode kvm|tcg --cpu-target TARGET [--memory MiB] [--cpus N]
                  [--share DIR] [--share-ro DIR] [--allow-archspec-mismatch] -- COMMAND [ARG...]
```

Run COMMAND, in the working directory, as the caller's user and group, with the environment variables EasyBuild and EESSI read, inside a virtual CPU that presents TARGET, an EESSI software subdirectory such as `x86_64/amd/zen4`, `x86_64/intel/icelake` or `aarch64/neoverse_n1`.
Before COMMAND starts, the guest checks that the CPU vendor, EESSI archdetect, archspec and `gcc -march=native` (`gcc -mcpu=native` on aarch64) all name TARGET, and that `/dev/fd` exists, and COMMAND does not run when one does not.
`--mode kvm` is for a target of the host's architecture and boots the host kernel under QEMU with KVM, a named CPU model and `enforce`; it never uses the host CPU.
`--mode tcg` is for a target of the other architecture and runs COMMAND in qemu user mode with `QEMU_CPU` set, on the EESSI compatibility layer of that architecture.
[Build under a virtual CPU with the Quick Emulator (QEMU)](../howto/build-under-qemu.md) describes both and what each needs.

| Option | Meaning |
|---|---|
| `--mode kvm`, `--mode tcg` | The kind of virtual CPU. |
| `--cpu-target TARGET` | The target to present; `x86_64/amd/zen2`, `zen3`, `zen4`, `x86_64/intel/haswell`, `skylake_avx512`, `cascadelake`, `icelake`, `sapphirerapids`, `aarch64/neoverse_n1`, `neoverse_v1` or `a64fx`. |
| `--memory MiB` | Guest memory under `kvm`, at least 256; default 8192. `tcg` has none to set. |
| `--cpus N` | Guest CPUs under `kvm`; default the CPUs this process may run on. |
| `--share DIR` | Also mount DIR writable in the guest, under `kvm`. The working directory and the directories named by `HOME`, `TMPDIR`, `XDG_CACHE_HOME`, `WORKING_DIR`, `EASYBUILD_PREFIX`, `EASYBUILD_BUILDPATH`, `EASYBUILD_INSTALLPATH`, `EASYBUILD_SOURCEPATH`, `EASYBUILD_REPOSITORYPATH` and the `EESSI_*_INSTALL` variables are mounted writable already. |
| `--share-ro DIR` | Also mount DIR read-only in the guest, under `kvm`, for a directory on a file system other than `/` that COMMAND needs. |
| `--allow-archspec-mismatch` | Run COMMAND although archspec names another CPU than TARGET, and say so on stderr. The other checks still refuse. |

The guest receives `PATH`, `HOME`, `USER`, `LOGNAME`, `LANG`, `LC_*`, `TERM`, `TZ`, `TMPDIR`, `MODULEPATH`, `LOADEDMODULES`, `_LMFILES_`, `LMOD*`, `XDG_*`, `EASYBUILD_*`, `EESSI_*`, `EB_*`, `SLURM_*`, `WORKING_DIR` and `SOURCE_DATE_EPOCH`, and no other variable; under `tcg` the compatibility layer's directories come first in `PATH`.

Exit status:

| Status | Meaning |
|---|---|
| 0 to 255 | COMMAND's own status, or 128 and the signal number when a signal ended it. |
| 2 | Refused before anything started: wrong options, an unknown target, a target the mode cannot present, a missing tool, or a share path, with the reason on stderr. |
| 125 | The VM or the emulation failed and COMMAND reported no status; the console log of a failed `kvm` run is kept and its path printed. |
| 126 | The guest refused: its CPU view does not name TARGET. COMMAND did not run, and stderr says which check failed. |

A share path is refused with status 2 before QEMU starts.
A relative path and an absolute path are checked the same way for `--share` and for `--share-ro`.
The raw path is refused when it contains a newline or a null byte (NUL), before the root check and before `..` can remove that byte.
`--share` and `--share-ro` print the same sentence for that refusal, `a share path contains a newline or a null byte (NUL)`, and the path is not in it.
A raw path that contains a newline or a null byte (NUL) and would normalise to `/` is the newline or null byte (NUL) refusal.
When the raw path has neither byte, the path is refused when the normalised path is `/` or `//`, or when a stat of that normalised path has the same device and inode as `/`.
That includes a symbolic link to `/`, a chain of such links, `/proc/self/root` and a bind mount of `/`.
A directory on another file system stays shareable when its device differs, even when its inode number equals the inode of `/`.
`$dir/link/..` is the normalised directory `$dir`. That `..` does not follow `link`.
`isDir` skips a path whose stat fails. `isDir` skips a missing component, a path through a regular file, a directory that cannot be searched, and a symbolic-link loop. The other shares stay, and the run does not exit 2 with an empty stderr.
`--share`, `--share-ro` and each directory named by `HOME`, `TMPDIR` and the other writable variables are checked the same way.
`openWritableShare` opens a writable user share with `O_PATH` and `O_DIRECTORY`, following a final symbolic link, and compares `fstat` of that descriptor with `/`.
Mode `0733` is search and write for the caller. Mode `0111` is search for every class. Mode `0751` is read, write and search for the owner, and search for other. `O_PATH` and `O_DIRECTORY` open all three.
`openShareDir` opens the host root, the job directory, each CVMFS repository `isDir` accepts, and each `--share-ro` the same way.
Each of those shares gets a `dir_fd` and a pin `/ebvm-pin/<tag>`. The parent of the pin is `/ebvm-pin`, outside the exported directory. The host tmpfs mount is the job directory's `pin` directory.
`spawnPinned` starts every `virtiofsd`.
`writeIdMap` writes the user id map `<uid> <uid> 1` and the group id map `<gid> <gid> 1`, so `virtiofsd` runs as the caller's uid.
The ids file sets the guest's `EBVM_UID` and `EBVM_GID` to the caller's ids, and the guest init passes them to `setpriv`.
Before `execve`, the child reads `PT_INTERP` of `virtiofsd`.
The child bind-mounts, from `/old`, the first missing component of the executable and of that interpreter.
An existing directory stays in place, so the pin stays visible.
Before QEMU starts, `fstat` of the job descriptor is compared with the job directory path.
A different device or inode prints `the job directory changed` and the run exits 2. The path is not in that sentence.
Before `virtiofsd` is executed, its child enters an unprivileged user namespace and mount namespace.
It mounts a private tmpfs, opens a directory descriptor on that tmpfs, and recreates every component of the pin path as a directory on it.
The share is bind-mounted there with `MS_BIND` and `MS_REC`, so a mount nested in the share stays visible.
The bind is kept only when its device and inode match the descriptor.
When that tree contains the host tmpfs mount, the child detaches the nested tmpfs with `MNT_DETACH` before `pivot_root`.
For the job directory the relative path is `pin`. For the host root the relative path is the job directory's `pin` directory.
A read-only share calls `bindReadonly` on the pin. `bindReadonly` marks the pin and every mount under it read-only.
`bindReadonly` calls `mount_setattr` with `AT_FDCWD`, the pin path, `AT_RECURSIVE` and `MOUNT_ATTR_RDONLY`.
`bindReadonly` remounts each of those mounts from `/proc/self/mountinfo` with `MS_BIND|MS_REMOUNT|MS_RDONLY` when `mount_setattr` returns `ENOSYS`, and `bindReadonly` keeps `nosuid`, `nodev` and `noexec` from that mount's options.
`bindReadonly` fails the pin when `mount_setattr` or a remount fails.
The tmpfs root stays writable. A write through the pin or through any mount under it returns `EROFS`. The guest mount option stays `ro`.
`virtiofsdArgv` leaves `--readonly` out of the `virtiofsd` command.
The child then calls `pivot_root` on that tmpfs, using the directory descriptor opened at mount time.
The previous root stays at `/old`.
`--shared-dir` is the pin path, and every component of it is a directory on the tmpfs, so replacing the job directory with a symbolic link does not change the directory `virtiofsd` opens.
`--socket-path` is `/old` plus the host socket path.
`virtiofsd` creates that socket before it canonicalises `--shared-dir`.
It does not receive the descriptor.
The descriptor stays `CLOEXEC` in the parent, so QEMU does not inherit it.
`virtiofsd`'s `--fd` option is the listening socket.
The guest mount name is the normalised path.
The read-only share of `/` is still the path `/`.
A mounts field that contains a newline or a null byte (NUL) prints `a mounts field contains a newline or a null byte (NUL)` and the run exits 2.
When the namespace, the bind or the pivot cannot be made, the run prints `a share needs a private mount namespace` and exits 2.
The path is not in that sentence.
Out of memory prints `out of memory` and exits 125.
When `virtiofsd` does not create the socket, the sentence names the socket and the share.
A failure to write a job file names that path.

A COMMAND that itself exits 2, 125 or 126 cannot be told from the helper's own statuses by the number alone; the helper's statuses come with a line on stderr that starts with `eb-local: vm-run:`.

### check

For each `FILE`, print its machine, its program interpreter (the loader), its `RPATH` or `RUNPATH`, and where each library it needs resolves, ignoring `LD_LIBRARY_PATH`, then one line for all of them:

```text
eb-local check: no problems
```

A problem is a line of its own, after `problem:`, below the line it concerns:

| Problem | When |
|---|---|
| `built for MACHINE; this node is MACHINE` | The file is for another architecture. |
| `the loader is the host's, not the compatibility layer's under DIR` | EESSI is loaded, and the file names a loader outside its compatibility layer. |
| `RUNPATH, which LD_LIBRARY_PATH overrides and the libraries' own dependencies ignore; link with --disable-new-dtags for RPATH` | The file records `RUNPATH` rather than `RPATH`. |
| `run paths into the TARGET software tree; this shell is TARGET: build it again on this node type` | A run path, or a directory in `LD_LIBRARY_PATH`, leads into the tree of a CPU target other than `$EESSI_SOFTWARE_SUBDIR`. |
| `NEEDED library LIBRARY cannot be resolved for FILE` | A path-named library does not exist, or no run path and none of the loader's directories holds a name. |
| `LIBRARY is found only through LD_LIBRARY_PATH` | The same, but a directory in `LD_LIBRARY_PATH` holds it. |
| `LIBRARY comes from the host, not from EESSI` | EESSI is loaded, and the library resolves outside it. |

By default, `check` follows only the libraries the file names directly; `--recursive` follows resolved `DT_NEEDED` shared libraries transitively and audits each unique resolved library once.

`--module NAME/VERSION`, `--dev` and `--prefix DIR` audit every ELF file in place of the files named on the line.
A file that is not ELF is skipped, and a symbolic link is not followed, so a link cannot point the audit outside the tree.
`--module` may be repeated, and further `NAME/VERSION` words after it name more modules.
Each must be installed. Every CPU target's installation is audited, and the module files are not: they are not ELF.
`--dev` reads `EB_LOCAL_DEV_PREFIX` when it is set, and otherwise `<prefix>/dev/$EESSI_VERSION/$EESSI_SOFTWARE_SUBDIR`, with `$EESSI_ACCELERATOR_TARGET` appended when that is set.
`--prefix` is any directory and does not read the site file.
The three are alternatives to naming files, and to each other.
`--quiet` prints a file only when it has a problem, and still ends with the summary line.
With no ELF file in the tree, and without `--quiet`, `check` says `eb-local check: no ELF files` and then `eb-local check: no problems`.

`--static` checks that a file has no program interpreter, no `DT_NEEDED` entry and no `DT_RPATH` or `DT_RUNPATH`.
A static position-independent executable may keep the dynamic tags a relocation needs.
A symbol such as `getaddrinfo`, and a `/cvmfs` string, is a warning.
A file with no symbol table says the symbol check was not possible, and the check looks for `nsswitch.conf`, `gconv-modules` and `locale-archive` instead.
`--json` prints one line of JSON with `schema_version` 1, `kind` `check`, `problem_count`, `unreadable`, `elf_count`, and a `files` array of `path`, `machine` and `problems`.
With `--static`, each file also has `static` and `warnings`.
The shape is in [check.schema.json](json/check.schema.json).

It exits 0 when there are no problems, 1 when there are, and 2 when a named file cannot be read or is not ELF, or when a file in a tree cannot be read.
A file that is not ELF is not a failure of a tree audit.
With `--json`, these codes are unchanged; only the summary on stdout is JSON.

### audit-isa

For each ELF file under `PATH`, an installed software prefix or one file, run `objdump` on it and print every instruction that needs a CPU feature the `TARGET` does not have, per file and feature, with a count, the address of the first one and its text.
`TARGET` is an EESSI software subdirectory: `x86_64/generic`, `x86_64/amd/zen2` to `zen5`, `x86_64/intel/haswell`, `skylake_avx512`, `cascadelake`, `icelake`, `sapphirerapids`, `aarch64/generic`, `neoverse_n1`, `neoverse_v1`, `neoverse_v2`, `a64fx`, `nvidia/grace`, `google/axion` and `aws/graviton2` to `graviton4`.
A trailing part of a subdirectory that only one ends with, such as `zen3` or `intel/icelake`, names it too.

```text
$ eb-local audit-isa /apps/software/GROMACS/2025.4 --target x86_64/amd/zen3
eb-local audit-isa: target x86_64/amd/zen3, 14 ELF files, 3790170 instructions
violation: avx512f x139682 in /apps/software/GROMACS/2025.4/lib64/libgromacs.so, first at 0x1a2b40: vaddps zmm0,zmm1,zmm2
eb-local audit-isa: 139682 zmm instructions
eb-local audit-isa: 139682 instruction(s) beyond x86_64/amd/zen3 in 1 file(s)
```

| Option | Meaning |
|---|---|
| `--target` | The CPU target to audit against. Required. |
| `--json` | One line of JSON with `schema_version` 1 and `kind` `audit-isa`. The shape is in [audit-isa.schema.json](json/audit-isa.schema.json). |
| `--allow FILE` | Replace the list of packages with run-time dispatch. One `PACKAGE feature[,feature...]` per line; `#` starts a comment. |
| `--objdump PATH` | The disassembler, a name on `PATH` or a path. Without it, the first candidate for the file's architecture that reads it. |

Each instruction's mnemonic, encoding (legacy, VEX, EVEX or XOP) and the widest vector register it names select the CPU features it needs from a table generated from the iced-x86 instruction database.
On aarch64 the table is a list of mnemonic and operand rules for SVE, SVE2, BF16, I8MM, dot product, atomics, crypto, half-precision and pointer authentication outside the hint space.
The features of each target come from archspec's `microarchitectures.json` and, for x86-64, from the features GCC's `-march` option enables for the same CPU.
The sources and their versions are in the header of `src/isa/targets.tsv`; `tools/isa_tables/gen.py` writes the tables.
The shadow-stack instructions `RDSSP` and `INCSSP`, which run as no-operations without a shadow stack, are not violations.
A feature the tables cannot judge, and a vector mnemonic they do not list, are printed as `unclassified` and never fail the audit.

Code that selects its instruction set at run time holds wider instructions behind a CPU check.
A violation on a listed feature in a file under `/software/PACKAGE/` is printed as `dispatch`, counted apart, and does not fail the audit.
The default list, from audits of EESSI trees, names TBB and libomp (RTM, WAITPKG), FFmpeg and x264 (FMA4, XOP), zlib's zlib-ng kernels (AVX-512), OpenSSL, libfabric's DSA provider, NumPy's dispatch kernels and others; `--allow` replaces it.

The audit reads which instructions the file holds, not the vector length an SVE program runs with.
It decodes executable sections linearly, so data inside one can show as an instruction.
It needs an `objdump` that reads the file's architecture: binutils' `objdump` (`objdump -i` lists `elf64-x86-64` or `elf64-littleaarch64`), `aarch64-linux-gnu-objdump`, or `llvm-objdump`.
Files of the other architecture, files that are not ELF, and symbolic links are skipped.

It exits 0 when no instruction exceeds the target, 1 when one does, and 2 when the command line is wrong, no disassembler reads the architecture, or `objdump` fails on a file.
With `--json` the codes are the same.

### submit

Send one batch job for each node type in `build.node_types`, each running this eb-local with the same easyconfig, options and configuration.
`submit` is deprecated, and is removed in 4.0.0; `--explain` prints the same jobs as `sbatch` lines.

| Option | Meaning |
|---|---|
| `--on NAME,...` | Only the node types named. |
| `--print` | Print the jobs, and submit nothing. |

`--on` and `--print` come before the easyconfig; the words after it go to `eb`.
It exits 1 when `sbatch` refuses a job, and 2 when the site file has no `build.node_types`.

### list

Print each module installed in the prefix, or the project directory, with a column for each CPU target it has a tree for, `x` where the module is built for that target and `-` where it is not.
With EESSI loaded, the column of this node's target is marked `*`, and the modules it lacks are named.
A directory under `accel/` is its own column.
The loaded software subdirectory plus `EESSI_ACCELERATOR_TARGET` is this node's target, and trailing slashes are ignored.
A `NAME` keeps the modules of that name, and a `NAME/VERSION` that module.

`--missing` prints only the sorted `NAME/VERSION` lines missing on the loaded target, or nothing when every matching module is built there, and exits 2 when EESSI is not loaded.
`--missing` and `--json` cannot be used together.
`--json` prints one line of JSON with `schema_version` 1, `kind` `list`, the `prefix`, `filters`, `empty`, CPU `targets`, `modules` with a `built` boolean per target, `missing_on_node`, and nullable `node_target` and `hint`.
The shape is in [list.schema.json](json/list.schema.json).

### doctor

Print one line for each check of what would stop a build, `eb-local eb` or a module load, each starting `ok`, `info`, `warn` or `FAIL`, then a line that says whether anything stops a build.
It checks the site file, the secrets a build reads (never their values), the prefix and its permissions, install variables and `LD_LIBRARY_PATH` left in the shell, the EESSI init `eb-local eb` sources, whether an explicitly exported install variable disagrees with the configured destination, the allocation's node-local mount, whether EESSI is loaded and your modules are on `MODULEPATH`, the Lmod init a build sources where the shell has no module command, eessi-arch-guard, and rtrash.
With `--workspace PATH`, it also creates, writes, renames, executes and removes a small probe in that existing directory.
With `--cpu-target TARGET`, it also reports whether this machine can present that CPU target: whether CPUID faulting works, whether `/dev/kvm` and the QEMU binaries exist, whether a mask profile exists for TARGET, and which route `--mask auto` takes.
It reports the file-system type, whether the storage is node-local or shared, free bytes and inodes, a `noexec` mount, and whether the effective `XDG_CACHE_HOME` (or `$HOME/.cache` when unset) is inside the workspace.
The check does not create a build workspace and never starts a build.
It names an entry of `PERL5LIB`, `PYTHONPATH`, `R_LIBS*`, `JULIA_LOAD_PATH`, `JULIA_DEPOT_PATH`, `NODE_PATH`, `CMAKE_PREFIX_PATH` or `PKG_CONFIG_PATH`, and a compiler-wrapper variable (`CC`, `CXX`, `FC`, `F77`, `F90`, `F95`, `CPP`, the `OMPI_`, `MPICH_` and `I_MPI_` forms, `RUSTC_WRAPPER`, `CARGO_BUILD_RUSTC_WRAPPER`, `RUSTC_WORKSPACE_WRAPPER`, `CARGO_TARGET_*_LINKER`, `R_MAKEVARS_USER`, `R_MAKEVARS_SITE`, `CCACHE_*`, `SCCACHE_*` and `CMAKE_*_COMPILER_LAUNCHER`), that resolves outside the approved prefixes. `RUSTFLAGS` and `CARGO_TARGET_*_RUSTFLAGS` are flag strings, not paths, so they are not named.
A relative entry and an empty entry in those lists are foreign too, because the approved prefixes are absolute paths. `doctor` shows an empty entry as `''`.
Julia's own entries are not: an empty entry of `JULIA_LOAD_PATH` or `JULIA_DEPOT_PATH` stands for Julia's defaults, and a load-path entry starting with `@`, such as `@stdlib`, is resolved by Julia.
A build keeps that entry unless `build.clear_foreign_prefixes` is set.
It reports the path `/etc/localtime` resolves to, warns when that file is its own bind mount, and warns about a host library directory a container runtime injected, including `/.singularity.d/libs` and a directory named by `APPTAINER_CONTAINLIBS` or `SINGULARITY_CONTAINLIBS`.
With `--cvmfs`, it also checks the CernVM-FS repository named by `EESSI_CVMFS_REPO`, or `/cvmfs/software.eessi.io`.
It reports whether that mount is present, a stale FUSE mount, or returning an input/output error.
It names the mount kind: `system` under `/cvmfs`, a cvmfsexec namespace, `mountrepo` outside `/cvmfs`, or `absent`.
A namespace needs a `cvmfs2` mount at `/cvmfs/<repository>`, a user namespace, and the variables cvmfsexec sets.
A mountrepo mount whose compatibility interpreter is missing is a warning. `env`, `dev` and `eb` refuse that mount.
It reports the HTTP proxy in force: `CVMFS_HTTP_PROXY` in the environment wins over `/etc/cvmfs/default.conf`, `default.local`, `domain.d` and `config.d`, and a value taken from the environment is named as one a host can inject.
`DIRECT` is direct mode.
When `cvmfs_config` is on `PATH`, it runs `cvmfs_config probe` and `cvmfs_config chksetup`; a stale mount skips the probe.
`--cvmfs-parallel N`, or `doctor.cvmfs_parallel` when the flag is omitted, reads repository metadata from N tasks, and only inside an allocation.
It uses `srun -n N stat` when `srun` is on `PATH`, and otherwise reads from N processes of its own.
A build does not run these checks and does not set a CernVM-FS variable.
With `--mpi`, it reports whether `fi_info` and `ucx_info` are on `PATH`, and any Slurm CPU or memory bind in `SLURM_CPU_BIND`, `SLURM_CPU_BIND_LIST` and `SLURM_MEM_BIND`.
Inside an allocation it compiles a two-rank hello with `mpicc` and runs it with `mpirun -np 2` for each transport in `doctor.mpi_transports`.
The hello for `ofi` is run with `OMPI_MCA_pml` set to cm and `OMPI_MCA_mtl` set to ofi.
The hello for `ucx` is run with `OMPI_MCA_pml` set to ucx and `OMPI_MCA_mtl` set to ^ofi.
Those variables are set only on that hello. A build does not set them, and it does not set `FI_PROVIDER`.
Outside an allocation the hello is not compiled.
With `--profiling`, it reports whether `perf` can sample your own processes: `kernel.perf_event_paranoid` of 2 or less is `ok`, more is `warn`.
It reports `kernel.yama.ptrace_scope`: 0 is `ok`, 1, where a debugger can start a program but not attach to one already running, is `info`, and 2 or 3 is `warn`.
It names `perf`, `valgrind` and `gdb` where they are on `PATH`, and says `module spider NAME` for each one that is not.
None of these lines is a `FAIL`, since a build needs none of them.
Where the shell has a module command, a build keeps it and its `MODULEPATH`, and adds EESSI's `init/modules` when no directory there holds `stack.module`, so doctor checks that one of them does.
Inside a job with EESSI loaded, it asks eessi-arch-guard, where that is on `PATH`, as a build asks it, and shows the target it selects; a guard that cannot select one is a `warn`, since a build's own run of it decides.
With a site file, what stops a build is a `FAIL`, and what stops only `eb-local eb` is a `warn`; without one, builds cannot run, so what stops `eb-local eb` is the `FAIL`.
It changes nothing, and exits 1 when a line says `FAIL`.

| Option | Meaning |
|---|---|
| `--json` | Print one JSON document instead of human-readable lines. |
| `--strict` | Exit 1 whenever a `warn` line appears as well as `FAIL`, setting `failed` to `true` in `--json`. |
| `--workspace PATH` | Probe the existing absolute directory PATH and report its storage and cache isolation. |
| `--cvmfs` | Check the CernVM-FS client and how the repository is mounted. Off unless this flag, or `--cvmfs-parallel`, is given. |
| `--cvmfs-parallel N` | Also read repository metadata from N tasks, 1 to 8, inside an allocation. Implies `--cvmfs`. |
| `--mpi` | Report libfabric, UCX and Slurm binding, and run a two-rank hello per site-approved transport inside an allocation. Off unless this flag is given. |
| `--profiling` | Report `kernel.perf_event_paranoid` and `kernel.yama.ptrace_scope`, and where `perf`, `valgrind` and `gdb` are on `PATH`. Off unless this flag is given. |

`--json` prints one line of JSON with `schema_version` 1, `kind` `doctor`, `site_file`, `failed`, `lines` (`level` and `text`), and `summary`.
The shape is in [doctor.schema.json](json/doctor.schema.json).
With `--json`, exit 1 still means `failed` is `true` (a `FAIL` line, or a `warn` line under `--strict`); scripts read `failed` in the document.

### lmod-cache

Write `spiderT.lua` in `--cache-dir` from Lmod's `spider -o spiderT`, for every directory in `--modulepath`, then set `--timestamp` one second older than that file.
Lmod treats a newer timestamp as a stale cache and does not show the modules the cache names.
A `spider` that cannot start, exits non-zero, or writes nothing leaves the cache and the timestamp as they were.
With `--verify`, the command first writes the candidate to a temporary directory inside `--cache-dir`.
It points a temporary `LMOD_RC` at the candidate and compares normalized output from `module --terse avail` with and without `LMOD_IGNORE_CACHE=yes`.
It atomically replaces `spiderT.lua` only when both inventories parse and match.
An inventory mismatch or parsing failure leaves the previous cache and timestamp unchanged.

With `--prefix`, the command walks every CPU target under the prefix (`versions/*/software/…` or `software/…`), prepends each accelerator's `modules/all` directory on that CPU (as EESSI's filesystem-layer `update_lmod_caches.sh` does), and runs Lmod's `update_lmod_system_cache_files` into `<cpu>/.lmod/cache`.
`--dry-run` lists each target, cache directory and colon-separated `MODULEPATH`; it changes no file.

It does not read the site file. `--profile`, `--project` and `--config` are accepted and ignored.

| Option | Meaning |
|---|---|
| `--modulepath DIR[:DIR]` | The module directories, separated by colons. Absolute. Required without `--prefix`. |
| `--cache-dir DIR` | The directory that receives `spiderT.lua`. Absolute. Required without `--prefix`. Created if it is missing. |
| `--timestamp FILE` | The timestamp file Lmod compares with the cache. Absolute. Required without `--prefix`. |
| `--spider CMD` | The `spider` program for single-target mode. Default: `spider` on `PATH`. |
| `--verify` | In single-target mode, compare the candidate cache inventory with uncached module discovery before replacing the cache. |
| `--prefix DIR` | Walk `DIR` for CPU targets and refresh each `.lmod/cache` with Lmod's cache updater. Absolute. |
| `--eessi-version VER` | With `--prefix`, only `DIR/versions/VER/software`; default is every `versions/*/software`. |
| `--update-cmd CMD` | Lmod's `update_lmod_system_cache_files` program. Default: `DIR/compat/linux/$(uname -m)/usr/share/Lmod/libexec/update_lmod_system_cache_files`. |
| `--dry-run` | With `--prefix`, list targets only. |

Exit 0 means both files were written or every prefix target was updated. Exit 2 is a missing, relative, or conflicting option. Exit 127 means `spider`, the cache updater, or `module` with `--verify` could not be started. With `--verify`, any inventory parsing or comparison failure exits 1; otherwise any other exit is `spider`'s or the cache updater's, and caches are left as they were on failure.

### modulerc

Write or update `.modulerc.lua` at the root of `--module-tree`.
The command adds only the defaults, aliases and hidden versions named explicitly; it never examines the tree to select a default.
Existing lines are preserved, and a line already present is not duplicated.

| Option | Meaning |
|---|---|
| `--module-tree DIR` | The absolute module tree containing `.modulerc.lua`. Required. |
| `--default MODULE` | Add `module_version("MODULE", "default")`. Repeatable. |
| `--alias NAME=MODULE` | Add `module_alias("NAME", "MODULE")`. Repeatable. |
| `--hide MODULE` | Add `hide_version("MODULE")`. Repeatable. |
| `--dry-run` | Print the complete resulting file and leave the tree unchanged. |
| `--check` | Print whether the requested directives would update the file, write nothing, and exit 1 when they would. |
| `--json` | Print one JSON document with `schema_version` 1 instead of text; see [modulerc.schema.json](json/modulerc.schema.json). |

At least one directive option is required.
`--dry-run` and `--check` cannot be used together.
`--json` works with write, `--dry-run` (including `content` in the JSON) and `--check` (keeping exit 1 on drift).
Any invalid UTF-8 byte in a path, directive, or `content` is replaced with the Unicode replacement character `U+FFFD`, so non-UTF-8 paths or contents do not round-trip.
Running the same command again produces identical file contents.
This command does not read the site file; `--profile`, `--project` and `--config` are accepted and ignored.

### overlay

Keep site recipe changes in a digest-pinned overlay file instead of copying an upstream easyconfig.
`materialize` applies `[replace]`, `[patches]`, and `[dependencies.add]` / `[dependencies.replace]` tables, refuses when `base_digest` no longer matches the base file, and writes `materialized-<name>` plus `provenance.toml`.

| Subcommand | Meaning |
|---|---|
| `materialize` | Read `--overlay FILE` and `--base PATH`; write outputs under `--out-dir` (default: beside the overlay). `--dry-run` validates the inputs and lists both output paths without creating them. `--check` compares the materialized recipe and provenance against disk without writing, exiting 0 when up to date and 1 when either would update. Exit 2 when the base digest drifted or both `--dry-run` and `--check` are given. |
| `bump` | Run `eb-stack package bump` with every argument after `--` (including `--help`, `--config`, `--profile`, and `--project`); `--eb-stack PATH` names the program when it is not on `PATH`. |
| `plan` | Run `eb-stack package plan` the same way. |

The overlay format is documented in [Recipe overlay file](recipe-overlay.md).
These commands do not read the site file.

### mirror

Use part of EESSI on a host that has no CernVM-FS mount.
`plan` runs where EESSI is mounted, `sync` copies what it lists, `missing` finds what a copy still lacks, and `exec` runs a command on the other host with the copy at the repository path.
`EESSI_CVMFS_REPO` and `EESSI_VERSION` choose the repository and version, by default `/cvmfs/software.eessi.io` and 2026.06.
`EB_LOCAL_MIRROR` names the copy for `missing` and `exec` when `--mirror` is not given.
These commands do not read the site file.

| Subcommand | Meaning |
|---|---|
| `plan` | For each `--target` CPU, such as `x86_64/intel/icelake`, load `EESSI/<version>` and then each `--module` with the repository's own Lmod, and list the paths they need, relative to the repository root: the `host_injections` link, the `defaults` tree through which the compatibility layer reaches the host's `/etc/resolv.conf` and `/etc/passwd`, the `init` tree of the version, the compatibility layer of the target's architecture without the subtrees only Gentoo's package tools read (`var/db/repos`, `var/cache`, `usr/share/doc`, `usr/share/gtk-doc`, `usr/share/info`, `usr/share/man`), Portage's root-only `*.portage_lockfile` files, the target's Lmod configuration without its spider cache, `EESSI-extend`, the module files Lmod loaded with the `.modulerc.lua`, `.modulerc`, `.version` and `default` files beside them, and every `EBROOT*` directory. `--output FILE` writes the list there instead of standard output. The target's architecture must be the host's, since its Lmod runs from the compatibility layer. |
| `sync` | Copy the paths that `--plan FILE` lists into `DEST` with `rsync -aHr --numeric-ids --files-from=FILE`, or write them to standard output as a tar stream when `DEST` is `-`. A plan line that is absolute or has a `.`, `..` or empty component is refused before anything is copied. A few files of the compatibility layer, such as `etc/ssl/private`, only root can read: rsync copies everything else and exits 23, the tar stream warns and exits 0. |
| `missing` | Print each path that `--plan FILE` lists and the copy `--mirror DIR` does not hold, in plan order, and on stderr how many of the plan's paths are absent. A path counts as held when it exists in the copy; a link counts as itself, as `sync` copies it. `--output FILE` writes the list there instead of standard output. Feed that list to `sync` to top up a copy that other jobs are reading: `sync` then copies only new paths and rewrites none they have open. Exits 1 when a path is absent and 0 when the copy holds them all. |
| `exec` | Run `COMMAND` with the directory `--mirror DIR`, or `EB_LOCAL_MIRROR`, mounted read-only at the repository path, mounts inside that directory included, under the caller's own uid, in a user and mount namespace of its own. The root it sees holds the host's top-level entries, so the working directory, home, `/tmp`, `/proc` and Slurm's environment are as outside. The command is its own process group; when `exec` has the controlling terminal, that group is the foreground for the command and `exec` takes the terminal back afterwards, so Ctrl-C reaches the command. The exit status is the command's, or 128 plus the signal that ended it; 127 when `COMMAND` is not on `PATH`. It refuses with status 2 when the repository is already mounted on the host, that is when its version's `init` directory exists there; an empty mount point at that path is covered. |

A malformed `--target`, one the version does not have, or one of another architecture than the host's, is refused with status 2.
Status 125 means Lmod failed to load a module, a namespace step failed (the message names it, such as `unshare`), the working directory could not be entered, or the plan could not be written.

`TERM` and `HUP` delivered to `exec` are forwarded to the command's process group, which is what a batch system sends at a time limit.
A signal that arrives while the mount is being prepared is not dropped: `exec` exits 128 plus that signal, without running the command, and removes the staging directory.
After the command itself has exited, `exec` ends any process still in the group and reaps it before unmounting, so a program the command started in the background does not keep running after the copy is gone.
The exit status stays the command's.
If the working directory cannot be entered, the message is `exec: cannot enter DIR: ...` and the status is 125.
The staging directory is a writable tmpfs, and the command is not run from there.

See [Use EESSI on a host without CernVM-FS](../howto/use-eessi-without-cvmfs.md).

### clean

Remove what eb-local left in the prefix, or the project directory: by default the build logs in `.eb-local/logs` older than `clean.logs_older_than_days`.

| Option | Meaning |
|---|---|
| `--logs-older-than DAYS` | The logs more than DAYS whole days old, in place of `clean.logs_older_than_days`; DAYS is at most 99999. |
| `--no-logs` | No logs. |
| `--sources` | The downloaded source archives in `.eb-local/sources` too. |
| `--workspaces` | Your build workspaces in the job's node-local mount too; only inside the Slurm job that made them. |
| `--dry-run` | Print what would be removed, and remove nothing. |
| `--delete` | Delete for good when `clean.trash` does not move files to the trash. |
| `--json` | Print one JSON document with `schema_version` 1 instead of text. |

Files go to the trash with `rtrash` as `clean.trash` says; workspaces are deleted.
A directory among the logs, such as the `reprod_*` copies of a failed build's easyconfig, easyblocks and hooks, goes whole once neither it nor anything in it is newer than the cutoff: the copies keep their originals' older times, and a file added to a directory makes the directory new.
`clean` never follows a symbolic link out of the installation directory.
With `clean.trash` `none`, or `auto` and no rtrash on `PATH`, it removes nothing without `--delete`, and exits 1.
If any item or build workspace cannot be removed, `clean` warns and exits 1. With `--json` the document is written before anything is removed, so `removed_items` and `removed_workspaces` are the counts it set out to remove, and a removal that then fails changes the exit status, not the document.
With `--json`, stdout holds one line of JSON with `schema_version` 1, `kind` `clean`, `prefix`, `dry_run`, `action` (`nothing`, `dry-run`, `trashed`, `deleted`, `workspaces-only` or `refused`), `items` (`path` and `kind`), `workspaces`, `removed_items` and `removed_workspaces`; see [clean.schema.json](json/clean.schema.json).
Any invalid UTF-8 byte in a path is replaced with the Unicode replacement character `U+FFFD`, so non-UTF-8 paths do not round-trip.

### config

Print every setting in force, with where its value came from: `default`, a file and line with its layer and profile, a variable, or an option.
[The configuration files](configuration.md) lists the settings.

| Option | Meaning |
|---|---|
| `--check` | Also read each secret, and print `ok`, or `FAILED:` and why, where the file that set it would be; never the value. |
| `--env` | Print the settings as `export EB_LOCAL_...` lines for a shell, with each secret's source and never its value. |
| `--get KEY` | Print the resolved value of KEY (one item per line for list keys; secret sources only), exiting 1 when unset or empty and 2 when KEY is unknown. |
| `--json` | Print one line of JSON instead of the table; with `--check`, secret rows include `status` (`listed`, `ok`, or `failed` with optional `detail`). Not with `--env` or `--get`. |

It exits 1 with `--check` when a secret cannot be read or the project directory cannot be used.
With `--json`, the same holds; the document has `check_failed` `true`.

`--json` without `--check` prints `schema_version` 1, `kind` `config`, `profile`, `check` (`false`), `check_failed` (`false`), `settings`, and `secrets` listed only (with `detail` set to `null`).
With `--check`, `check` is `true` and each secret row records whether it could be read.
The shape is in [config.schema.json](json/config.schema.json).

### profiles

Print each profile the configuration files define, with the layer and the file that define it, or `no profiles are defined`.

`--json` prints `schema_version` 1, `kind` `profiles`, and a `profiles` array of `name`, `layer` and `path`.
The shape is in [profiles.schema.json](json/profiles.schema.json).

### uninstall

Remove each installation `NAME/VERSION` names, for every CPU target, with its module files and the links EasyBuild makes to them from `modules/CLASS/`, and print what it removes.
EasyBuild leaves an installation read-only; `uninstall` makes its directories writable first.

| Option | Meaning |
|---|---|
| `--target TARGET` | Remove and check dependents only in the CPU tree matching TARGET (a full target such as `x86_64/amd/zen4`, or a short name when unique; an ambiguous short name exits 2 and lists the candidate trees). |
| `--dry-run` | Print what would be removed, and remove nothing. |
| `--delete` | Delete for good when `clean.trash` does not move files to the trash. |
| `--usage-log FILE` | Ask `eb-keep-logs` whether the install prefix is named in FILE, and remove nothing when that command exits 2. |

It removes nothing, and exits 2, when another module installed in the prefix loads one named and is not named too.
With `clean.trash` `none`, or `auto` and no rtrash on `PATH`, it removes nothing without `--delete`, and exits 1.

`--usage-log FILE` runs `eb-keep-logs used --prefix PREFIX --require-none FILE` after that dependents check and before anything is listed or removed.
PREFIX is the install prefix.
eb-local does not read FILE.
When that command exits 0, uninstall goes on as it would without the option, including a dry run.
When it exits 2, or any other status, or `eb-keep-logs` is not on `PATH` or cannot be run, uninstall removes nothing, exits 2, and prints what `eb-keep-logs` wrote.
Without `--usage-log`, uninstall does not run `eb-keep-logs`.
`restore` does not take the option, and uninstall takes it once.

### restore

Bring each `NAME/VERSION` that `uninstall` moved to the trash back, for every CPU target, with `rtrash restore`, and make it read-only again.

| Option | Meaning |
|---|---|
| `--dry-run` | Print what would come back, and restore nothing. |

One that is not in the trash for the prefix is exit 2, and so is a path in the trash more than once, as after two `uninstall` runs: it restores nothing, and names the `rtrash restore` command for that path.
`rtrash restore` on one path brings back read-only files in writable directories: rtrash moves a directory, and empties the trash, only when its directories are writable.

### site

Print or write a site file from a template: `slurm`, built in, or a template file of the site's own, named with a slash.

| Word or option | Meaning |
|---|---|
| `list` | Print each built-in template and its placeholders; `site` alone does the same. `--json` prints one line of JSON; see [site\_list.schema.json](json/site_list.schema.json). |
| `show NAME` | Print the site file the template NAME makes. |
| `install NAME` | Write that site file to `config.toml` beside this program, mode 644. |
| `check FILE` | Validate an existing site file as a site configuration layer without installing it. |
| `--set KEY=VALUE` | Fill the placeholder KEY; may be given more than once. |
| `--to FILE` | With `install`: write FILE instead. |
| `--force` | With `install`: replace a file that exists. |

`show` and `install` check that the file loads as a site file first.
A value with a quote, a backslash or a control character is refused.

## Exit status

| Status | Meaning |
|---|---|
| 0 | Done, or nothing to do. |
| 1 | `check` found a problem; `doctor` printed a `FAIL`; `config --check` could not read a secret or use the project directory; `lmod-cache --verify` failed or `lmod-cache --prefix` found no target; `modulerc --check` would update the file; `overlay materialize --check` would update the outputs; `clean` or `uninstall` had something to remove and no way to, or `clean` failed to remove some items or build workspaces; `audit-isa` found an instruction beyond the target; `rpath-wrappers` found nothing to wrap; `mirror missing` found a path of the plan absent from the copy; `submit`: `sbatch` refused a job. |
| 2 | Refused, with the reason on stderr after `eb-local:`, or the command line was wrong; a build outside a Slurm job; `check` could not read a file; `audit-isa` found no disassembler for the architecture or `objdump` failed. |
| 3 | `eb` or `--explain eb`: more than one install variable is set. |
| 125 | `mirror`: Lmod failed to load a module, a namespace step failed, the working directory could not be entered, or the plan or the list of missing paths could not be written. |
| 127 | `mirror exec`: the command is not on `PATH`. |
| N | A build or `eb`: `eb` exited N. |

Commands that take `--json` use the same exit codes as their text output.
Refusals and usage errors still print on stderr; only the report on stdout becomes one JSON line.
Any invalid UTF-8 byte in a path or string field is replaced with `U+FFFD`, so non-UTF-8 strings do not round-trip.
With `--json`, `check` still exits 1 for problems and 2 when a file cannot be read; `doctor` still exits 1 when `failed` is true in the document; `config --check --json` still exits 1 when `check_failed` is true.

## The POSIX shell shim

The repository's `eb-local` file is a short POSIX shell shim, not a second implementation.
It resolves its real directory, runs `zig-out/bin/eb-local` there when executable, then searches each `PATH` directory for another executable `eb-local`.
It skips a `PATH` entry that is the same file or has the shim's marker, so two shim copies stop with exit 127 instead of executing each other forever.
It delegates the arguments, environment, standard output, standard error and exit status unchanged; if no executable is found, it names the real directory, the Zig build path and every `PATH` directory searched, then exits 127.
All commands, configuration and behavior belong to the Zig program.

## See also

-   [The configuration files](configuration.md), for each setting.
-   [Refusals](refusals.md), for what each refusal means.
-   [Give a secret only to the builds that need it](../howto/scope-secrets.md).
-   [Where EESSI-extend installs](../explanation/install-variables.md).
-   [The API](api.md), for the code of each component.
