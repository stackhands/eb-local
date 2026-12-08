<!-- Generated from docs/orgmode/index.org by docs/export.el; edit that file. -->

# eb-local

<div class="sh-hero">
  <div class="sh-hero-brand">
    <img class="sh-hero-mark" src="_static/mark.svg" width="56" height="56" alt="" />
    <div>
      <p class="sh-hero-name">eb-local</p>
      <p class="sh-hero-sub">Build your own code with RPATH and install software on top of EESSI</p>
    </div>
  </div>
  <p class="sh-hero-tagline">Compile C/C++/Fortran/MPI code against EESSI libraries so binaries run without <code>LD_LIBRARY_PATH</code>, build EasyBuild recipes on node-local scratch across CPU targets, and list or uninstall user modules cleanly.</p>
  <div class="sh-hero-pills">
    <span>Static Zig binary</span>
    <span>RPATH dev shell</span>
    <span>Node-local disk guard</span>
    <span>Per-arch list &amp; uninstall</span>
    <span>Workstation &amp; Slurm</span>
  </div>
  <p class="sh-hero-flow">eb-local dev MODULE  ->  RPATH binary   |   eb-local RECIPE.eb  ->  node-local build  ->  eb-local env / list / uninstall</p>
</div>

eb-local builds your own code and installs software on top of the European Environment for Scientific Software Installations (EESSI) 2026.06 into a directory you or your project own.
It is one static Zig binary with zero runtime dependencies beyond EESSI on CVMFS (and a Slurm allocation for cluster builds).

```sh
eval "$(eb-local dev FFTW/3.3.10-GCC-15.2.0)"     # RPATH wrappers; binary runs with no modules loaded
eb-local pigz-2.8-GCCcore-15.2.0.eb --robot       # node-local build on workstation or Slurm allocation
eval "$(eb-local env)"                            # load installed modules in a new shell or job
```

## Why eb-local over stock EESSI-extend and manual EasyBuild

eb-local loads EESSI's own `EESSI-extend` module unchanged and runs `eb` with EESSI's hooks.
If you build interactively on one CPU type and need none of the guardrails below, `module load EESSI-extend && eb` produces the same install.

| Task or failure mode | Stock `EESSI-extend` / manual `eb` | `eb-local` |
|---|---|---|
| Compiling your own code against EESSI | Manual `LD_LIBRARY_PATH` breaks in new shells and jobs | `eb-local dev` wraps `gcc=/=mpicc` with EasyBuild's RPATH wrappers |
| Scratch disk safety | `eb` builds on shared scratch or RAM-backed `tmpfs` | Verifies filesystem before creating files; requires node-local disk |
| Tracking multi-arch installs | Separate trees per `EESSI_SOFTWARE_SUBDIR` with no overview | `eb-local list` shows installed modules per CPU target |
| Uninstalling read-only EB trees | Neither `eb` nor Lmod removes read-only installs or modules | `eb-local uninstall` removes tree and module file across targets |
| Running without Slurm or a site file | Hand-set `EESSI_*_INSTALL` variables | `eb-local eb -- ...` and `--workstation` work cleanly; `--explain` previews the script |

Read [Why eb-local over stock EESSI-extend and manual EasyBuild](explanation/vs-stock-eessi.md) for the full comparison.

## Choose where to start

| Need | Read |
|---|---|
| Walk through installing and loading software start to finish | [Tutorials](tutorials/index.md) |
| Compile your own C/C++/Fortran/MPI code with RPATH | [Compile your code against EESSI](howto/compile.md) |
| Install an EasyBuild recipe on a cluster or workstation | [Install software](howto/install-software.md), [Without a site file](howto/eb-without-a-site-file.md) |
| Build for every node type, another CPU, GPU modules, or profiling | [Every node type](howto/build-for-every-node-type.md), [Site GPU module](howto/build-against-a-site-gpu-module.md) |
| Diagnose failures, inspect targets, or uninstall cleanly | [Find what is wrong](howto/find-what-is-wrong.md), [Clean up](howto/clean-up.md) |
| Look up CLI flags, config keys, refusal codes, or Zig APIs | [CLI](reference/cli.md), [Refusals](reference/refusals.md), [API](reference/api.md) |

## Documentation map

These pages follow Diátaxis: tutorials for learning, how-to guides for specific tasks, explanation for design and trade-offs, and reference for exact commands, schemas, and APIs.

::::{grid} 1 1 2 2
:gutter: 2

:::{grid-item-card} Tutorials
:link: tutorials/index
:link-type: doc
:class-card: sd-shadow-sm

**Learn by doing.** Install software on top of EESSI and load it in a fresh shell from start to finish.
:::

:::{grid-item-card} How-to guides
:link: howto/index
:link-type: doc
:class-card: sd-shadow-sm

**Solve one task.** Recipes for RPATH compilation, multi-arch builds, GPU modules, overlays, secrets, Nix, and cleanup.
:::

:::{grid-item-card} Explanation
:link: explanation/index
:link-type: doc
:class-card: sd-shadow-sm

**Understand the model.** Compare against bare EESSI-extend, inspect RPATH mechanics, install variables, and secret scoping.
:::

:::{grid-item-card} Reference
:link: reference/index
:link-type: doc
:class-card: sd-shadow-sm

**Look up exact contracts.** CLI flags, site configuration, JSON schemas, environment scrubbing, refusal codes, and Zig API.
:::
::::

## How eb-local fits in stackhands

-   [eessi-arch-guard](https://stackhands.github.io/eessi-arch-guard/) runs inside `eb-local env` when present and reports target selection in `eb-local doctor`.
-   [easybuild-workflow-template](https://stackhands.github.io/easybuild-workflow-template/) drives `eb-local` under Snakemake into content-addressed prefixes.
-   [eb-stack](https://eb-stack.rgoswami.me/) generates EasyBuild recipes from foreign ecosystems for `eb-local` to build ([eb-local and eb-stack](explanation/eb-local-and-eb-stack.md)).
-   [supersurf.rgoswami.me](https://supersurf.rgoswami.me/) covers the complete researcher and site-operator workflow.

```{toctree}
:hidden:
:caption: Tutorials

tutorials/index
```

```{toctree}
:hidden:
:caption: How-to guides

howto/index
```

```{toctree}
:hidden:
:caption: Explanation

explanation/index
```

```{toctree}
:hidden:
:caption: Reference

reference/index
```

```{toctree}
:hidden:
:caption: Project

contributing
changelog
```
