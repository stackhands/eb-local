<!-- Generated from docs/orgmode/howto/build-a-static-binary.org by docs/export.el; edit that file. -->

# Build a static binary

`eb-local dev --static` loads the same modules and build environment as `dev`, then points the compilers at a static link.
The program keeps no loader and no run path, so it can run where `/cvmfs` is not mounted.
These steps build a C program, a C++ program and a small Rust program, and check each one.
[Run paths, and one build per CPU target](../explanation/run-paths.md) says what the static link leaves out.

## Before you start

-   eb-local on `PATH`, and EESSI 2026.06.
    The mount may be the system mount at `/cvmfs/software.eessi.io`, or a cvmfsexec namespace.
    A `mountrepo` mount outside `/cvmfs` is not enough: the compilers' interpreter lives under `/cvmfs`.
-   A compiler module such as `GCCcore/15.2.0`.
    `--static` refuses a build environment that is not the GCC one.
-   For `--static=musl`, zig on `PATH` or `dev.zig` in the configuration.

## Link a C or C++ program

1.  Load the compiler module and ask for a static link:

    ```bash
    eval "$(eb-local dev --static GCCcore/15.2.0)"
    ```

    `exec` is the default, and it adds `-static`.
    `--static=pie` adds `-fPIE` and `-static-pie`.
    This gcc does not imply `-fPIE` from `-static-pie` alone, so the lines pass both.
    The lines export the real `gcc` and put a shim first on `PATH`.
    The shim drops `-rpath` flags when the command is a link.

2.  Compile:

    ```bash
    gcc -O2 -o hello hello.c
    g++ -O2 -o hello++ hello.cc
    ```

    A library module that provides only a shared object fails here, at link time, and the linker names the missing archive.

3.  Check the program, then run it with a clean environment:

    ```bash
    eb-local check --static hello
    env -i PATH=/usr/bin:/bin ./hello
    ```

    The check fails a loader, a needed library or a run path.
    It warns when the file names `getaddrinfo`, `gethostbyname`, `getpwnam`, `getpwuid`, `getgrnam`, `iconv_open`, `setlocale`, `newlocale` or `dlopen`.
    A stripped file has no symbol table. The check says so, and it looks for `nsswitch.conf`, `gconv-modules` and `locale-archive` instead.
    Those lookups still read the compatibility prefix. Outside the mount they fail.
    The build environment also adds `-march=native`. Set `CFLAGS=-O2` before the compile when the program has to run on another CPU.

## Link a Rust program

Load the Rust module the same way. The lines are the same static link, and `cargo` then uses the real `gcc` with `+crt-static`:

```bash
eval "$(eb-local dev --static Rust/1.94.1-GCCcore-15.2.0)"
cargo build --release
eb-local check --static target/release/hello
```

Do not point Cargo at `rust-lld`. The wrapper's run path makes that static position-independent executable crash. The real `gcc` does not.

## Link C and C++ with musl

```bash
eval "$(eb-local dev --static=musl GCCcore/15.2.0)"
```

`CC` and `CXX` run zig with a musl target and `-static`.
Fortran is unchanged, because the flag is only for C and C++.
The command refuses when a Rust module is loaded. EESSI Rust has no musl standard library.
A library module was built for glibc. Configuration that selects `musl` refuses it. The flag on the command warns and continues.

## CMake, Meson and pkg-config

The lines add `-DBUILD_SHARED_LIBS=OFF` and a static `CMAKE_EXE_LINKER_FLAGS` to `CMAKE_ARGS`, and they keep `-DCMAKE_SKIP_RPATH=ON`.
They empty `EB_LOCAL_MESON_INSTALL_RPATH` and comment the Meson flags `--default-library=static --prefer-static`.
`PKG_CONFIG` becomes `pkg-config --static`.

## Related

-   [Compile your code against EESSI](compile.md)
-   [Load EESSI and the software you installed](load-eessi.md)
-   [Refusals](../reference/refusals.md)
