<!-- Generated from docs/orgmode/explanation/dev-environment-lifecycle.org by docs/export.el; edit that file. -->

# The opt-in development environment lifecycle

The Zig front end keeps ordinary `eb-local dev` stacking behaviour.
It neither records the calling shell nor removes modules loaded by an earlier invocation.
Its lifecycle starts only when the caller evaluates `eb-local dev --replace`.

## One saved state

The first `dev --replace` records the state from before it changes the shell in the exported `EB_LOCAL_DEV_SAVED` variable.
The current record is `eb-local-dev-v4` and stores:

-   `LOADEDMODULES`, including its load order;
-   `PATH`;
-   whether `EB_LOCAL_DEV_PREFIX` and `EB_LOCAL_RPATH_WRAPPERS` were unset, empty or set, and their values when set;
-   the same presence and value information for `CMAKE_ARGS`, `EB_LOCAL_MESON_INSTALL_RPATH`, `LD_LIBRARY_PATH`, `LD_PRELOAD`, `LD_AUDIT`, `JULIA_DEPOT_PATH`, `R_LIBS_USER`, `PYTHONUSERBASE`, `GOPATH`, `GOMODCACHE` and `EB_LOCAL_DEV_GO_PREFIX`;
-   the compilers and flags `dev --static` sets (`CC`, `CXX`, `FC`, `F77`, `F90`, `CFLAGS`, `CXXFLAGS`, `FFLAGS`, `FCFLAGS`, `LDFLAGS`, `PKG_CONFIG`), `EB_LOCAL_DEV_STATIC`, `EB_LOCAL_DEV_ZIG` and `LINKER`, and `LD_RUN_PATH`, which `dev --static` unsets;
-   the install variables `env` clears, and the Cargo variables the linker script replaces, including the host `CARGO_TARGET_*` names recorded before that script runs.

Values that may contain shell syntax are encoded as data.
`leave` validates the record and quotes its output instead of evaluating text from the variable.
A malformed or unsupported record is an error.
The earlier `eb-local-dev-v3`, `eb-local-dev-v2` and `eb-local-dev-v1` records remain accepted.
A `leave` of a `v1`, `v2` or `v3` record leaves `CC`, `CFLAGS` and the other v4-only names untouched.
A direct `leave` of a `v1` or `v2` record unsets the `v3` names that record did not store.
A record promoted for a later `dev --replace` records the live value of every name the dev script assigns or unsets that the older record did not store.
That is the install variables, `CMAKE_ARGS`, `EB_LOCAL_MESON_INSTALL_RPATH`, the language paths, the Cargo variables, and every name `dev --static` assigns, including `CC`, `CFLAGS`, `LDFLAGS`, `LD_RUN_PATH` and `EB_LOCAL_DEV_STATIC`.
`leave` restores a set value and unsets one that was unset.
A name the script never touches is `k`, and `leave` neither exports nor unsets that name.

After the loads finish, `dev --replace` records the resulting module list in the same variable.
On a later `dev --replace` it unloads only modules in that resulting list that were absent before the lifecycle began.
It then performs the normal `dev` loads and replaces the resulting list in the record.
Modules that preceded the first entry are therefore not candidates for replacement.

## Leaving

`eb-local leave` prints shell code, like `env` and `dev`.
The caller leaves with:

```sh
eval "$(eb-local leave)"
```

The code unloads modules that are not in the recorded prior list, reloads the recorded modules in their prior order, and restores the recorded `PATH`, marker variables, build-system variables and loader variables.
It then unsets `EB_LOCAL_DEV_SAVED`.
Successful module operations restore the recorded module list rather than merely removing the modules named on the `dev` command line.

Leaving does not restore the working directory, shell options, aliases, functions or arbitrary variables changed after entry.
It does not remove files such as compiler wrappers from the cache.
Lmod policy still applies: a sticky module that Lmod refuses to unload prevents an exact module restoration, and a recorded module that is no longer available makes the emitted code fail.
Changes made by ordinary `dev` invocations outside the lifecycle have no saved state to restore.
