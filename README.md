<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="branding/logo/logo-dark.svg">
    <img src="branding/logo/logo-light.svg" alt="eb-local" width="420">
  </picture>
</p>

# Local builds with eb-local

Build your own code and install software on top of [EESSI](https://www.eessi.io) (the European Environment for Scientific Software Installations) 2026.06, without knowing EasyBuild's runtime library search path (RPATH) wrappers, `buildenv` or `LD_LIBRARY_PATH`.

Documentation: <https://stackhands.github.io/eb-local/>

<!-- docs:start -->
## When EESSI-extend alone is enough

eb-local loads EESSI's own `EESSI-extend` module unchanged and runs `eb`; the install goes where EESSI-extend puts it, with EESSI's hooks.
You can run `module load EESSI-extend` and `eb` directly if you build interactively on one node type and need none of the guardrails below ([Building on top of EESSI](https://www.eessi.io/docs/using_eessi/building_on_eessi/)).
eb-local adds what that leaves to each user:

- `eb-local dev` puts EasyBuild's RPATH compiler wrappers in front of your own `gcc` or `mpicc`, so a program you compile runs later with no modules loaded;
- a build works on a local disk, the node-local disk of a Slurm job or a workstation's own, and refuses shared scratch, tmpfs and RAM disks as a work directory, before it creates anything;
- `eb-local list` shows which CPU targets each module you installed was built for, since EESSI-extend keeps one tree per target;
- `eb-local uninstall` removes an install and its module file for every target, which EasyBuild leaves read-only and neither EasyBuild nor Lmod removes.

## Compile your own code

```sh
eval "$(eb-local dev FFTW/3.3.10-GCC-15.2.0)"
gcc -O2 -fopenmp prog.c -lfftw3 -o prog
./prog                      # runs in a new shell or a job, with no modules loaded
```

[Compile your code against EESSI](docs/orgmode/howto/compile.org) has the steps for each node type, other compilers and the checks; [Run paths, and one build per CPU target](docs/orgmode/explanation/run-paths.org) says why the program needs no `LD_LIBRARY_PATH`.

## Install software with EasyBuild

```sh
eb-local pigz-2.8-GCCcore-15.2.0.eb --robot   # on a workstation, or inside a Slurm job
```

Start a Slurm allocation on the target node type before building on a cluster, such as `salloc -p <partition> -n 16 -t 02:00:00` on nodes with a node-local disk.
You need no site file and no Slurm on a workstation, laptop, or CI runner with the EESSI mount. The build uses `$TMPDIR` when it is a local disk, or falls back to `$XDG_CACHE_HOME` or `~/.cache`, whenever `sbatch` is absent from `PATH` and no `SLURM_*` variable is set. Pass `--workstation` for the same mode where Slurm is installed.

[Install software on top of EESSI with EasyBuild](docs/orgmode/howto/install-software.org) has the steps, a build for a group, and what each failure means; [Load EESSI and the software you installed](docs/orgmode/howto/load-eessi.org) loads the modules in a new shell or job.

## EESSI-extend, without a Slurm job

```sh
eb-local eb -- pigz-2.8-GCCcore-15.2.0.eb --robot   # configured prefix, no Slurm job
```

`eb-local eb` runs the Zig launcher, which applies the EESSI init, loads `EESSI-extend`, and runs `eb` without a Slurm job: inside `eessi_container.sh`, on a laptop with the CernVM File System (CVMFS) mount, or anywhere else the EESSI init can be found.
It uses the configured prefix or project unless an install variable is already exported.
[Run EasyBuild through EESSI-extend without a site file](docs/orgmode/howto/eb-without-a-site-file.org) has the steps, and [Where EESSI-extend installs](docs/orgmode/explanation/install-variables.org) says where each install variable sends an install and what eb-local checks.
A build and `eb-local eb` run the Zig launcher.
`eb-local --explain RECIPE` and `eb-local --explain eb -- ARGS` print a shell replay of that launcher; [The eb-local command](docs/orgmode/reference/cli.org) documents both replays.

## Where things go

Installs go into `$HOME/eessi`, EESSI-extend's own default, the `prefix` setting or `--project DIR`; a build works in a new workspace on a local disk, its allocation's node-local mount or the workstation's own, and keeps source archives and logs in `<install-prefix>/.eb-local`.
[Where a build puts things, and why](docs/orgmode/explanation/where-things-go.org) says why, and [Refusals](docs/orgmode/reference/refusals.org) lists what a build refuses before it makes anything.

## A site's defaults

A site sets EasyBuild paths for every user with an Lmod hook that runs as `EESSI-extend` loads, and another default prefix with a login script and `prefix` in the site file.
[Set a site's EasyBuild defaults and default prefix](docs/orgmode/howto/set-site-defaults.org) has the steps, and [Where EESSI-extend installs](docs/orgmode/explanation/install-variables.org) says why a hook can set neither an install path nor the prefix.

## Build for every node type

A module is built for the CPU target of the node that built it; where the site file lists the node types in `[build.node_types]`, `eb-local --explain` prints an `sbatch` line for each that runs the same build there.
[Build for every node type](docs/orgmode/howto/build-for-every-node-type.org) has the steps, and `eb-local submit`, deprecated until 4.0.0.

## What you have, and what is wrong

Each CPU target has its own tree, so a module built on one node type is absent on another.
`eb-local list` prints a table of your installed modules across CPU targets, and `eb-local doctor` prints one diagnostic line for each prerequisite of a build, `eb-local eb`, or module load.
[Find what is wrong with a build or a module](docs/orgmode/howto/find-what-is-wrong.org) has the steps, and [The eb-local command](docs/orgmode/reference/cli.org) lists what `doctor` checks.

## What binds to a module

A binary built on EESSI records the absolute path of each library it uses, so existing binaries keep loading their original libraries even after you install a second copy of a module under the same name.
`eb-local providers` lists the modules with copies in more than one layer, and `eb-local consumers NAME/VERSION` lists the installed trees that bind to one.
`env`, `dev` and `doctor` say when your prefix shadows a lower layer, and `uninstall` refuses to remove a module that installed trees bind to by path.
[See what binds to a module before you remove or replace it](docs/orgmode/howto/see-what-binds-to-a-module.org) has the steps, and [Providers, consumers and shadows](docs/orgmode/explanation/providers-consumers-shadows.org) the reasons.

## Clean up

```sh
eb-local clean --dry-run                        # what would go
eb-local clean                                  # logs older than 30 days, to the trash with rtrash (needs --delete without it)
eb-local clean --sources                        # downloaded archives too
eb-local clean --workspaces --no-logs           # inside an allocation: its leftover workspaces
eb-local uninstall pigz/2.8-GCCcore-15.2.0      # for every CPU target, to the trash with rtrash
eb-local restore pigz/2.8-GCCcore-15.2.0        # back from the trash, read-only again
```

Without `rtrash` on `PATH`, `clean` and `uninstall` refuse and remove nothing unless you pass `--delete`, which deletes for good.
[Clean up after builds, and remove what you installed](docs/orgmode/howto/clean-up.org) has the steps, and [The eb-local command](docs/orgmode/reference/cli.org) the options.

## Other commands

- `eb-local check FILE...` prints a binary's loader, `RPATH` or `RUNPATH`, and where each library it needs resolves, ignoring `LD_LIBRARY_PATH`. It names the copy of a module a library comes from when `module load` gives another one, and where a module is now when the directory the binary recorded is gone: [Find which copy of a module a program loads](docs/orgmode/howto/find-which-copy-a-program-loads.org).
- `eb-local audit-isa PATH --target TARGET` disassembles the Executable and Linkable Format (ELF) files under PATH and reports every instruction that needs a CPU feature the EESSI target lacks, per file with counts.
- `eb-local rpath-wrappers` writes RPATH wrappers for the compilers and linkers on `PATH` and prints the lines that put them first.
- `eb-local lmod-cache` writes Lmod's spider cache and a timestamp one second older, so new modules show in `module avail`: [Refresh the Lmod spider cache](docs/orgmode/howto/refresh-the-module-cache.org).
- `eb-local modulerc` writes the defaults, aliases and hidden versions you name to a module tree's `.modulerc.lua`: [Set module defaults and aliases](docs/orgmode/howto/set-module-defaults-and-aliases.org).
- `eb-local overlay` applies a digest-pinned overlay of site changes to an upstream easyconfig: [Overlay a recipe](docs/orgmode/howto/overlay-a-recipe.org).
- `eb-local closure` exports, signs (`SSHSIG`), verifies, relocates, promotes, and runs self-contained software closures across prefixes and clusters, including `eb-stack` Request for Comments (RFC) 9162 Merkle ledger proofs: [Transfer and promote software closures](docs/orgmode/howto/transfer-closures.org).
- `eb-local site` lists, shows, installs and checks site-file templates: [Write the site file for a cluster](docs/orgmode/howto/write-a-site-file.org).
- `eb-local doctor --cvmfs` also checks the CernVM-FS client, and `--mpi` reports `libfabric` and `UCX` and, inside an allocation, runs a small Message Passing Interface (MPI) test; [The eb-local command](docs/orgmode/reference/cli.org) has both.
- `eb-local --cvmfsexec COMMAND...` runs that command inside `cvmfsexec` when the CernVM-FS repository is absent or a mountrepo mount: [The eb-local command](docs/orgmode/reference/cli.org).

## Configuration

Settings come from, lowest first: built-in defaults, the site file, a site profile, your file, your profile, `EB_LOCAL_*` variables, options.
`eb-local config` prints every setting and where it came from, and `eb-local profiles` the profiles; `eb-local config --env` prints the settings as variables for a job script, a container or CI.
[The configuration files](docs/orgmode/reference/configuration.org) lists the files, the profiles and every setting, [The environment variables](docs/orgmode/reference/environment.org) the variables, and [Write the site file for a cluster](docs/orgmode/howto/write-a-site-file.org) has the steps for a site file.

## Secrets

Builds that need credentials (such as a licence server or a private source mirror token) declare each secret's source in `[secrets]` as `env:VARIABLE` or `file:PATH`, leaving the secret value out of configuration. The deprecated third prefix listed in [the configuration reference](docs/orgmode/reference/configuration.org) is removed in 4.0.0.
A build gets every secret unless `build.secrets` names the ones it gets, and the logs written during it are cleaned of each value it gets.
[Give a secret only to the builds that need it](docs/orgmode/howto/scope-secrets.org) has the steps, and [What happens to a secret](docs/orgmode/explanation/secrets.org) says when a value is read, where it goes and what is cleaned.

## Install

On a cluster whose site installs eb-local, load its module.
Download the static binary for your architecture from a [release](https://github.com/stackhands/eb-local/releases), or build from source with Zig 0.17.1; [Install eb-local](docs/orgmode/howto/install.org) lists the steps and checks.
In a source checkout, `./eb-local` is a small shell shim that resolves its real directory, tries `zig-out/bin/eb-local` there, then searches each `PATH` directory for another `eb-local`.
The shim has no command behavior of its own.

## Contributing

[Contributing](docs/orgmode/contributing.org) documents the tests, news fragments, site acceptance scripts in `tests/site/`, and documentation build.

Alongside those site acceptance scripts and tests, `zig build formal` checks the Lean 4 proofs and the Temporal Logic of Actions models in `formal/`.
Install `elan` so that `lean` is on `PATH`.
`formal/lean-toolchain` pins `leanprover/lean4:v4.34.1`.
`elan` reads that pin from `formal/`.
The first Lean run needs the network to fetch that pin.
Install `java` for the Temporal Logic of Actions model checker.
From the top of the repository, pass the model checker jar with `-Dtla2tools=/path/to/tla2tools.jar`:

```bash
zig build formal -Dtla2tools=/path/to/tla2tools.jar
```

## License

Licensed under the Massachusetts Institute of Technology (MIT) license; see [LICENSE](https://github.com/stackhands/eb-local/blob/main/LICENSE).

## Lesson

The [stackhands lesson](https://supersurf.rgoswami.me/stackhands/) runs `eb-local` on a production cluster. Each step shows the command, the output it printed, and the EasyBuild, EESSI and Slurm commands that do the same job by hand. Its [reference page](https://supersurf.rgoswami.me/stackhands/reference.html) maps every command to an episode.

- [Project and personal builds with eb-local](https://supersurf.rgoswami.me/stackhands/02-user-builds-with-eb-local.html)
- [Sharing and relocating closures](https://supersurf.rgoswami.me/stackhands/06-sharing-and-relocating-closures.html)
- [A user request: GROMACS with PLUMED](https://supersurf.rgoswami.me/stackhands/08-user-request-gromacs-plumed.html)
- [Building for a CPU you are not on](https://supersurf.rgoswami.me/stackhands/09-building-for-another-cpu.html)
- [From scratch: adding eOn and a variant to an EESSI stack](https://supersurf.rgoswami.me/stackhands/07-from-scratch-eon.html)
- [No cluster: the same stack on your own Linux machine](https://supersurf.rgoswami.me/stackhands/10-on-your-own-machine.html)
- [Fix a base module locally, then give it back](https://supersurf.rgoswami.me/stackhands/11-fix-a-base-module-and-give-it-back.html)

<!-- stackhands:begin -->
## Part of stackhands

eb-local is one of the [stackhands](https://github.com/stackhands) tools for building, installing and maintaining an HPC software stack with EasyBuild on top of EESSI. See [supersurf.rgoswami.me](https://supersurf.rgoswami.me/) for the full stack walkthrough and comparison with stock EasyBuild, EESSI and Slurm.

| Tool | Job | Docs |
|---|---|---|
| [eb-stack](https://github.com/stackhands/eb-stack) | Turn conda-forge, Spack, PyPI, `CRAN` and Cargo recipes into easyconfigs; solve, shard and plan an EasyBuild build list | [docs](https://eb-stack.rgoswami.me/) |
| [eb-staged-rebuild](https://github.com/stackhands/eb-staged-rebuild) | Rebuild an installation beside the live one and swap it in, for a stack outside CernVM-FS that jobs read during the rebuild | [docs](https://stackhands.github.io/eb-staged-rebuild/) |
| [eessi-arch-guard](https://github.com/stackhands/eessi-arch-guard) | Reload EESSI and apply hardware-keyed [[env]] rules in a Slurm task that inherited a stack loaded for another CPU or GPU, as srun from a login shell does | [docs](https://stackhands.github.io/eessi-arch-guard/) |
| **eb-local** | Build on EESSI-extend inside a Slurm job's node-local disk, compile with RPATH, list/uninstall per CPU target, and export/promote/import signed relocatable module closures | [docs](https://stackhands.github.io/eb-local/) |
| [eb-keep-logs](https://github.com/stackhands/eb-keep-logs) | Keep a failed EasyBuild command's own output, which --tmp-logdir does not; rotate a pipeline's log tree | [docs](https://stackhands.github.io/eb-keep-logs/) |
| [eb-pipeline](https://github.com/stackhands/eb-pipeline) | Drive a site's EasyBuild builds and signed closure publication from one site file, through eb-stack, eb-local, eb-staged-rebuild and eb-keep-logs | [docs](https://stackhands.github.io/eb-pipeline/) |
| [rfc9162](https://github.com/stackhands/rfc9162) | Append-only Merkle logs hashed as RFC 9162, with tiled storage and signed checkpoints | [docs](https://stackhands.github.io/rfc9162/) |
| [zig-common](https://github.com/stackhands/zig-common) | The shared Zig library under the Zig tools: system calls, checked files, ELF/relocation/swap primitives, and child processes | [docs](https://stackhands.github.io/zig-common/) |
| [easybuild-workflow-template](https://github.com/stackhands/easybuild-workflow-template) | Content-addressed Snakemake workflow template for reproducible EasyBuild user prefixes and closure exports on EESSI | [docs](https://stackhands.github.io/easybuild-workflow-template/) |
<!-- stackhands:end -->
