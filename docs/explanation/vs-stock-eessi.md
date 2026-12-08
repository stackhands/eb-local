<!-- Generated from docs/orgmode/explanation/vs-stock-eessi.org by docs/export.el; edit that file. -->

# Why eb-local over stock EESSI-extend and manual EasyBuild

EESSI ships the `EESSI-extend` module so researchers can install additional software on top of EESSI with EasyBuild.
`eb-local` loads `EESSI-extend` unchanged and runs `eb` with EESSI's own hooks; it adds the safety checks, RPATH developer shell, and per-architecture lifecycle management that stock `EESSI-extend` leaves to each user.

## When stock EESSI-extend alone is enough

If you build interactively on a single CPU architecture, already manage your own node-local scratch path, never compile standalone C/C++/Fortran/MPI code against EESSI libraries, and rarely uninstall packages, running `module load EESSI-extend` and `eb RECIPE.eb --robot` produces the same EasyBuild installation.

## Where stock EESSI-extend and manual `eb` workflows stop

| Problem | Stock `module load EESSI-extend && eb` | `eb-local` |
|---|---|---|
| Compiling your own C/C++/Fortran/MPI code against EESSI | Users manually set `LD_LIBRARY_PATH`, `CPATH`, and `LIBRARY_PATH`, and binaries break in a new shell or Slurm job unless the exact modules are reloaded | `eval "$(eb-local dev FFTW/3.3.10-GCC-15.2.0)"` wraps `gcc=/=mpicc` with EasyBuild's RPATH wrappers so compiled executables run in fresh shells and batch jobs without `LD_LIBRARY_PATH` |
| Building on shared scratch, tmpfs, or RAM disks | `eb` happily fills slow network filesystems or exhausts node RAM (`tmpfs`) mid-compile | Checks the build filesystem before creating any file and refuses shared scratch, `tmpfs`, and RAM disks; enforces node-local disk inside Slurm jobs or local cache on workstations |
| Heterogeneous CPU targets (zen2, zen4, aarch64) | `EESSI-extend` keeps one directory tree per `EESSI_SOFTWARE_SUBDIR`; users lose track of which modules exist for which partition | `eb-local list` reports every installed module alongside the CPU targets it was built for; `eb-local doctor` checks readiness and reports `eessi-arch-guard`'s selected target |
| Removing an installation cleanly | EasyBuild marks installed trees read-only; neither `eb` nor Lmod provides an uninstall command across CPU targets | `eb-local uninstall` removes both the read-only software directory and its module file cleanly across every target |
| Rebuilding on workstations, laptops, or containers | Users hand-wire `EESSI_USER_INSTALL`, `EESSI_PROJECT_INSTALL`, and `EASYBUILD_BUILDPATH` | `eb-local eb -- RECIPE.eb --robot` and `--workstation` configure EESSI-extend cleanly without Slurm or a site file; `--explain` prints the exact script before running |
| Handling tokens, private mirrors, and recipe overlays | Credentials leak into build logs or environment dumps | Scopes secrets narrowly ([Secrets](secrets.md)) and supports clean recipe overlays ([Overlay a recipe](../howto/overlay-a-recipe.md)) |

## How `eb-local` fits in stackhands

-   [eessi-arch-guard](https://stackhands.github.io/eessi-arch-guard/) runs inside `eb-local env` (`eessi-arch-guard --shell`) when installed, and `eb-local doctor` displays the target the guard chooses.
-   [easybuild-workflow-template](https://stackhands.github.io/easybuild-workflow-template/) drives `eb-local` from Snakemake into content-addressed prefixes keyed on the recipe, local sources, and `EESSI_SOFTWARE_SUBDIR`.
-   [eb-stack](https://eb-stack.rgoswami.me/) generates EasyBuild recipes from conda-forge, Spack, PyPI, CRAN, and Cargo that `eb-local` installs directly ([eb-local and eb-stack](eb-local-and-eb-stack.md)).
-   [zig-common](https://stackhands.github.io/zig-common/) provides the descriptor-checked filesystem and child-process primitives inside the static binary.

## See also

-   [Compile your code against EESSI](../howto/compile.md) for `eb-local dev` workflows.
-   [Install software on top of EESSI with EasyBuild](../howto/install-software.md) for cluster and workstation builds.
-   [Run paths, and one build per CPU target](run-paths.md) and [Where EESSI-extend installs](install-variables.md).
-   [supersurf.rgoswami.me](https://supersurf.rgoswami.me/) for the end-to-end walkthrough across every `stackhands` tool.
