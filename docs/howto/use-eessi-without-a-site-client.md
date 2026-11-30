<!-- Generated from docs/orgmode/howto/use-eessi-without-a-site-client.org by docs/export.el; edit that file. -->

# Use EESSI on a cluster without a CernVM-FS client

On a cluster whose nodes have no CernVM-FS client, mounting EESSI in each job, with cvmfsexec for example, makes every job download the software it uses into a cache of its own.
On a shared home or project file system those caches are many small files written at once, by every job.
`eb-local shrinkwrap` makes one read-only image instead: the part of `software.eessi.io` that a set of modules and their dependencies use, for one CPU target, as a squashfs file on shared storage.
Each job mounts that image at `/cvmfs/software.eessi.io` with `eb-local image-exec`, which reads one file and downloads nothing.

## Before you start

-   One place where EESSI 2026.06 is mounted, with the native client or inside cvmfsexec, and with network access to EESSI's Stratum 1 servers.
    `shrinkwrap` loads the modules there to find what they need.
-   `cvmfs_shrinkwrap`, from the `cvmfs-shrinkwrap` package of the CernVM-FS repositories for EL and Debian, and `mksquashfs`, from `squashfs-tools`, on `PATH` there.
    The package needs `cvmfs-libs` beside it; neither needs root to run.
-   The public keys of the `eessi.io` domain, which the client package installs in `/etc/cvmfs/keys/eessi.io`.
    Without that directory, name another with `--keys-dir DIR`.
-   On the nodes that run the jobs: `singularity` or `apptainer`, and a small container image on shared storage, such as one `singularity pull` wrote once.
    EESSI brings its own compatibility layer, so the container's own system does not matter.
-   What the modules are, their full names, and the CPU target of the nodes, as an EESSI subdirectory such as `x86_64/intel/cascadelake`.

`eb-local doctor --shrinkwrap` reports each of these programs:

```bash
eb-local doctor --shrinkwrap
```

Among its lines:

```text
ok   cvmfs_shrinkwrap is /usr/bin/cvmfs_shrinkwrap: eb-local shrinkwrap exports with it
ok   mksquashfs is /usr/bin/mksquashfs: eb-local shrinkwrap packs images with it
ok   singularity is /usr/bin/singularity: eb-local image-exec mounts images with it
ok   apptainer is /usr/bin/apptainer: eb-local image-exec uses it when singularity is not on PATH
ok   squashfuse is /usr/bin/squashfuse: an image can be mounted in an unprivileged mount namespace
ok   /dev/fuse can be opened, for an unprivileged squashfuse mount
ok   user namespaces are allowed (user.max_user_namespaces 188824)
```

## Steps

1.  See what the image will hold.
    `--dry-run` loads the modules for the target and prints the spec, and writes nothing:

    ```bash
    eb-local shrinkwrap Ninja/1.13.2-GCCcore-15.2.0 --cpu x86_64/intel/cascadelake \
        --out /home/alice/images/eessi-2026.06-cascadelake-ninja-v1.sqfs --dry-run
    ```

    ```text
    /init/modules/EESSI/2026.06.lua
    /versions/2026.06/compat/linux/x86_64/*
    /versions/2026.06/init/*
    /versions/2026.06/software/linux/x86_64/intel/cascadelake/.lmod/SitePackage.lua
    /versions/2026.06/software/linux/x86_64/intel/cascadelake/.lmod/lmodrc.lua
    /versions/2026.06/software/linux/x86_64/intel/cascadelake/modules/all/GCCcore/15.2.0.lua
    /versions/2026.06/software/linux/x86_64/intel/cascadelake/modules/all/Ninja/1.13.2-GCCcore-15.2.0.lua
    /versions/2026.06/software/linux/x86_64/intel/cascadelake/software/GCCcore/15.2.0/*
    /versions/2026.06/software/linux/x86_64/intel/cascadelake/software/Ninja/1.13.2-GCCcore-15.2.0/*
    ```

    Each line is a path in the repository, the format the spec of [CernVM-FS shrinkwrap](https://cvmfs.readthedocs.io/en/stable/cpt-shrinkwrap.html) takes: `/DIR/*` is that directory and everything below it, and a path without `*` is that one file.
    The init directory and the compatibility layer are always there; each module the load leaves loaded adds its installation directory, from its `EBROOT` variable, and its module file.
    Here Ninja's runtime dependency `GCCcore/15.2.0` comes in with it, and `/init/modules/EESSI/2026.06.lua` is the EESSI module file the init loads.
    The compatibility layer and `GCCcore` are most of the image: about 2.7 GB and 3.7 GB before compression, 3.8 GB packed.
    [The eb-local command](../reference/cli.md) says what goes in and what is left out.

2.  Inside an allocation on a node with a node-local disk, or on a machine of your own with `--workstation`, export and pack the image:

    ```bash
    eb-local shrinkwrap Ninja/1.13.2-GCCcore-15.2.0 --cpu x86_64/intel/cascadelake \
        --out /home/alice/images/eessi-2026.06-cascadelake-ninja-v1.sqfs
    ```

    ```text
    eb-local: exporting 9 spec line(s) of software.eessi.io into /local/alice.21/eb-local.boVjsDeI/tree
    eb-local: packing /local/alice.21/eb-local.boVjsDeI/tree/software.eessi.io into /home/alice/images/eessi-2026.06-cascadelake-ninja-v1.sqfs
    eb-local: wrote /home/alice/images/eessi-2026.06-cascadelake-ninja-v1.sqfs, 3849224192 bytes, sha256 2bfa5fb334aec852c874e709b10ce1f1588be2529f6eca8ed465cdc2778cc96d, and /home/alice/images/eessi-2026.06-cascadelake-ninja-v1.sqfs.manifest
    ```

    Between those lines, `cvmfs_shrinkwrap` and `mksquashfs` print their own.
    `cvmfs_shrinkwrap` downloads what the spec names from EESSI's Stratum 1 servers, through the client's proxy where it has one; this export took about half an hour, and the workspace held twice the image's unpacked size while it ran, the tree and the download cache.

    The exported tree is many small files, so it is made in a workspace on node-local disk, as a build's is, and removed afterwards; only the image is written to `--out`, which may be on shared storage.
    The manifest beside it, `IMAGE.manifest`, is JSON: the spec, the modules asked for and every module the load left loaded, the EESSI version, the CPU target, the image's size and its SHA-256.
    An image is never replaced: a job that is running may have it mounted.
    For new modules, write a new image with a new name, such as the next version number.

3.  Run the software from the image in a batch job:

    ```bash
    #!/bin/bash
    #SBATCH -p cpu -n 1 -t 00:10:00
    image=/home/alice/images/eessi-2026.06-cascadelake-ninja-v1.sqfs
    compat=/cvmfs/software.eessi.io/versions/2026.06/compat/linux/x86_64
    eb-local image-exec "$image" --container /home/alice/images/client.sif -- "$compat/bin/bash" -c '
        export PATH=/cvmfs/software.eessi.io/versions/2026.06/compat/linux/x86_64/bin:$PATH
        source /cvmfs/software.eessi.io/versions/2026.06/init/lmod/bash
        module load Ninja/1.13.2-GCCcore-15.2.0
        ninja --version'
    ```

    The command runs the compatibility layer's `bash`, and puts its `bin` first on `PATH`, because EESSI's init runs `bash` by name: a small container such as Alpine has none.

    `image-exec` runs `singularity exec --bind IMAGE:/cvmfs/software.eessi.io:image-src=/ SIF CMD...`, or `apptainer` where `singularity` is not on `PATH`.
    `image-src=/` mounts the image's root, which is the repository's, at `/cvmfs/software.eessi.io`.
    It also sets `EESSI_SOFTWARE_SUBDIR_OVERRIDE` to the CPU target in the manifest, unless the job sets it, since the image holds only that target.
    Each job reads the image from shared storage as it needs it; nothing is downloaded or written there.
    `--verify` first compares the image's SHA-256 with its manifest; it reads the whole image, so leave it out of jobs that start often.

## Check that it worked

The EESSI module says which target it selected, and the last line is Ninja's:

```text
Module for EESSI/2026.06 loaded successfully
EESSI has selected x86_64/intel/cascadelake as the compatible CPU target for EESSI/2026.06
EESSI did not identify an accelerator on the system
(for debug information when loading the EESSI module, set the environment variable EESSI_MODULE_DEBUG_INIT)
1.13.2
```

Inside the container, `module --terse avail` lists only `EESSI/2026.06`, `GCCcore/15.2.0` and `Ninja/1.13.2-GCCcore-15.2.0`.

`jq .loaded IMAGE.manifest` lists every module the image holds.

## If it fails

| Message | Cause | What to do |
|---|---|---|
| `eb-local: cvmfs_shrinkwrap is not on PATH; nothing was exported.` | The `cvmfs-shrinkwrap` package is not installed here. | Install it with `cvmfs-libs`, or unpack both packages into a directory of your own and put its `usr/bin` on `PATH` and `usr/lib64` on `LD_LIBRARY_PATH`. |
| `eb-local: /cvmfs/software.eessi.io/versions/2026.06/init/lmod/bash cannot be read, so EESSI 2026.06 is not mounted at /cvmfs/software.eessi.io; nothing was exported.` | EESSI is not mounted where `shrinkwrap` runs. | Run it on a host with the client, or inside cvmfsexec. |
| `eb-local: the node-local mount /local/alice.21 is on nfs, not xfs; nothing was exported.` | The workspace would be on shared storage. | Run it in an allocation with a node-local disk, or with `--workstation` on a machine with a local disk. |
| `eb-local: /home/alice/images/eessi-2026.06-cascadelake-ninja-v1.sqfs exists; nothing was exported.` | An image of that name is there. | Name a new one. |
| `eb-local: neither singularity nor apptainer is on PATH; nothing was run.` | No container runtime on this node. | Load the site's module for one, or ask the site; `eb-local doctor --shrinkwrap` reports what it finds. |
| `sh: line 1: unknown_path_for_bash: command not found` and `Error found in sourcing script` for `lmod_eessi_archdetect_wrapper.sh` | The container has no `bash` on `PATH`, so EESSI's CPU detection does not run and the EESSI module selects no target. | Put the compatibility layer's `bin` first on `PATH` inside the container, as the job above does. |
| `FATAL:   while loading data bind images` from `singularity` | The runtime cannot mount a squashfs image as this user: without its setuid starter, it needs `squashfuse` and `/dev/fuse`. | `eb-local doctor --shrinkwrap` shows which is missing; ask the site for one of them. |

## Related

-   [Load EESSI and the software you installed](load-eessi.md)
-   [Find what is wrong with a build or a module](find-what-is-wrong.md)
-   [The eb-local command](../reference/cli.md): `shrinkwrap`, `image-exec` and `doctor --shrinkwrap`
-   [CernVM-FS shrinkwrap](https://cvmfs.readthedocs.io/en/stable/cpt-shrinkwrap.html)
