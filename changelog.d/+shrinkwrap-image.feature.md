`eb-local shrinkwrap MODULE... --cpu TARGET --out IMAGE` loads the modules
for one CPU target where EESSI is mounted, writes a `cvmfs_shrinkwrap` spec
of what they and their dependencies use, exports it in a node-local
workspace and packs it into a read-only squashfs `IMAGE` with
`IMAGE.manifest` beside it; `--dry-run` prints the spec. `eb-local
image-exec IMAGE --container SIF -- CMD...` runs a command with the image
mounted at `/cvmfs/software.eessi.io` through `singularity` or `apptainer`,
and `--verify` checks the image against its manifest first. `eb-local
doctor --shrinkwrap` reports `cvmfs_shrinkwrap`, `mksquashfs`, the
container runtimes, `squashfuse`, `/dev/fuse` and user namespaces.
