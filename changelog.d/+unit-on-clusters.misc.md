`zig build unit` passes on a cluster compute node: the static-link CPU test compiles with the Zig that runs the build, named in `EB_LOCAL_TEST_ZIG`, rather than a `zig` on `PATH`, and the mode 0733 and 0751 share tests skip when `sudo -n` is unavailable, as the other tests that need root already do.

The pinned-share tests no longer fail on RHEL 9 hosts: their preload hook wrapped `realpath` through `dlsym`, which there resolves to the old `GLIBC_2.2.5` symbol that rejects a NULL buffer, so virtiofsd could not canonicalise its shared directory. The hook now always passes a buffer.
