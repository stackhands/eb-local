<!-- Generated from docs/orgmode/howto/use-eessi-without-cvmfs.org by docs/export.el; edit that file. -->

# Use EESSI on a host without CernVM-FS

EESSI's programs name their loader and libraries by the absolute path `/cvmfs/software.eessi.io`, so a copy of its files works only at that path.
On a cluster without a CernVM-FS client, and without root, `eb-local mirror` copies the part of EESSI that some modules need and runs commands with the copy mounted there.

## Before you start

-   A host where EESSI 2026.06 is mounted, of the same CPU architecture as the cluster: `plan` runs EESSI's Lmod from its compatibility layer.
-   eb-local on both hosts.
    The release binary is static, so one file serves both.
-   On the cluster, unprivileged user namespaces, which most distributions allow.
    Once a copy exists, `eb-local mirror exec --mirror DIR -- true` checks it: where they are disabled it exits 125 and names the step, for example
    `eb-local: mirror: exec: unshare: ...` followed by `this kernel or site does not let an unprivileged user create a user namespace`.
-   Space for the copy: the foss toolchain, EasyBuild and EESSI-extend for two CPU targets take about 10 GB, of which the compatibility layer is 1.4 GB.

## Find the CPU targets

EESSI chooses binaries for the CPU of the node that loads it, so the copy needs the target of every node type that will run the software.
On a compute node of each partition:

```bash
srun -p PARTITION -n1 -t 2 lscpu | grep 'Model name'
```

Name the matching subdirectory of `/cvmfs/software.eessi.io/versions/2026.06/software/linux`: an Intel Xeon Gold 6248R is `x86_64/intel/cascadelake`, a Xeon Platinum 8358 is `x86_64/intel/icelake`.

## Plan the copy

On the host with EESSI, list what the modules need for each target:

```bash
eb-local mirror plan \
  --target x86_64/intel/cascadelake --target x86_64/intel/icelake \
  --module foss/2026.1 --module EasyBuild/5.4.2 --module EESSI-extend/2026.06-easybuild \
  --output cluster.plan
```

```text
eb-local: mirror plan: N paths for 2 target(s) of EESSI 2026.06
```

The plan is a list of paths under the repository root, one per line, which you can read before copying anything:

```text
defaults
host_injections
init/modules/EESSI/2026.06.lua
versions/2026.06/compat/linux/x86_64/bin
versions/2026.06/compat/linux/x86_64/etc
...
versions/2026.06/compat/linux/x86_64/usr/share/Lmod
...
versions/2026.06/compat/linux/x86_64/var/db/pkg
...
versions/2026.06/init
versions/2026.06/software/linux/x86_64/intel/cascadelake/.lmod/SitePackage.lua
versions/2026.06/software/linux/x86_64/intel/cascadelake/.lmod/lmodrc.lua
versions/2026.06/software/linux/x86_64/intel/cascadelake/modules/all/EESSI-extend
versions/2026.06/software/linux/x86_64/intel/cascadelake/modules/all/EasyBuild/5.4.2.lua
...
versions/2026.06/software/linux/x86_64/intel/cascadelake/software/OpenMPI/5.0.10-GCC-15.2.0
```

Each `--module` is loaded the way a job loads it, so its dependencies come with it.
The compatibility layer comes without the subtrees only Gentoo's package tools read: the ebuild repository `var/db/repos`, about a hundred thousand small files, the package cache and the documentation pages.
The directories that hold them are listed entry by entry, as above.
Beside each module file the plan takes the `.modulerc.lua`, `.modulerc`, `.version` and `default` files that pick a default version, so `module load foss` resolves as it does on the real mount.
A module that is not in the plan is absent from the copy, and a build that needs it builds it into your own prefix.

## Copy it

When the cluster can reach the EESSI host, copy with rsync:

```bash
eb-local mirror sync --plan cluster.plan cluster:/project/eessi-mirror
```

When neither host can reach the other, stream it through a machine that reaches both:

```bash
ssh eessi-host eb-local mirror sync --plan cluster.plan - | ssh cluster tar -C /project/eessi-mirror -xf -
```

A few files of the compatibility layer, such as `etc/ssl/private`, only root can read; users cannot read them on the real mount either.
rsync copies everything else and exits 23; the tar stream warns and exits 0.

## Run from the copy

Prefix the command with `eb-local mirror exec`:

```bash
eb-local mirror exec --mirror /project/eessi-mirror -- bash -c '
  source /cvmfs/software.eessi.io/versions/2026.06/init/lmod/bash
  module load foss/2026.1
  mpirun --version'
```

The command runs under your own uid with the copy read-only at `/cvmfs/software.eessi.io`; everything else on the host is where it was:

```text
$ eb-local mirror exec --mirror /project/eessi-mirror -- touch /cvmfs/software.eessi.io/versions/x
touch: cannot touch '/cvmfs/software.eessi.io/versions/x': Read-only file system
$ eb-local mirror exec --mirror /project/eessi-mirror -- sh -c 'exit 7'; echo $?
7
```

The command is put in its own process group.
On a terminal that group is in the foreground, so Ctrl-C reaches the command, and `exec` takes the terminal back when the command has finished.
A `TERM` or `HUP` sent to `exec`, as a batch system does when time runs out, goes to the whole group.
When the command exits, `exec` stops anything it left running in the background and reaps it before the copy is unmounted; the status is still the command's.

A signal that arrives while `exec` is preparing the mount stops it before the command runs.
It exits 128 plus the signal and removes its staging directory.

If `exec` cannot enter the working directory, it prints `eb-local: mirror: exec: cannot enter DIR: ...` and exits 125.
The command is not started in the staging directory, which is a writable tmpfs.

To build into your own prefix on top of the copy, run eb-local itself under `exec`, in a Slurm job on the node type the software is for:

```bash
srun -p PARTITION -c 16 -t 2:00:00 \
  eb-local mirror exec --mirror /project/eessi-mirror -- eb-local RECIPE.eb
```

The modules it installs load from the same `exec`, as [Load EESSI and the software you installed](load-eessi.md) describes.

## What the copy does not do

-   The copy is read-only, so EasyBuild installs into a prefix outside it, such as one under your home or project directory, which `exec` leaves writable.
-   `host_injections` is copied as the symlink EESSI ships, which points at a directory of the host, `/opt/eessi` by default.
    Software that needs files a site installs there, such as the CUDA libraries for GPU builds, finds them only if that directory exists on the cluster.
-   Inside `exec` your supplementary groups and files owned by other users show as `65534`: an unprivileged user namespace maps only your own uid and gid.
    The kernel still checks access with your real groups, so only programs that compare group ids themselves see a difference.
-   A library that a module's programs link to but that no loaded module names is absent; plan with the module that provides it as another `--module`.
