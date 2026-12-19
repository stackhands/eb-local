//! eb-local's settings, layered lowest first: built-in defaults, the site
//! file, a site profile, the user file, a user profile, EB_LOCAL_* variables,
//! command-line options. Every value keeps where it came from. The storage
//! settings come only from the site layer: a user cannot point builds at a
//! shared file system. Secrets are named sources, never values.
const std = @import("std");
const toml = @import("toml.zig");
const storage = @import("storage.zig");
const staticlink = @import("staticlink.zig");
const Allocator = std.mem.Allocator;

/// What `clean` and `uninstall` do with what they remove: `rtrash` moves it
/// to the trash, and stops when rtrash is not on `PATH`; `none` removes
/// nothing without `--delete`; `auto` is `rtrash` when rtrash is on `PATH`,
/// else `none`.
pub const Trash = enum { auto, rtrash, none };

/// What `env`, `dev` and `doctor` do when the selected prefix has modules that
/// shadow a lower layer: `ignore` says nothing, `warn` reports them, `fail`
/// also stops `env` and `dev`.
pub const Shadows = enum { ignore, warn, fail };
/// `[forwarders] missing`: what a build does when it depends on a listed
/// module that has no forwarder.
pub const ForwardMissing = enum { ignore, warn, fail };
/// `[forwarders] hook`: whether the environments `env` and `dev` print load
/// the loader hook. `off` sets nothing; `env` exports `LD_AUDIT` and
/// `EB_LOCAL_FORWARD_MAP` when the prefix holds the files `forward-map
/// --write` makes.
pub const ForwardHook = enum { off, env };

/// Where managed builds put their workspace. `auto` uses a Slurm
/// allocation when one is configured, and a workstation otherwise.
pub const StorageMode = enum { auto, local };

/// Default archive compression for `eb-local closure export`.
pub const ClosureFormat = enum { zst, gz, tar };

/// Parse a closure archive format name (`tar.zst`/`zst`, `tar.gz`/`gz`, or `tar`).
pub fn parseClosureFormat(v: []const u8) ?ClosureFormat {
    if (std.mem.eql(u8, v, "tar.zst") or std.mem.eql(u8, v, "zst")) return .zst;
    if (std.mem.eql(u8, v, "tar.gz") or std.mem.eql(u8, v, "gz")) return .gz;
    if (std.mem.eql(u8, v, "tar")) return .tar;
    return null;
}

/// Canonical string form of a `ClosureFormat` (`tar.zst`, `tar.gz`, or `tar`).
pub fn closureFormatName(f: ClosureFormat) []const u8 {
    return switch (f) {
        .zst => "tar.zst",
        .gz => "tar.gz",
        .tar => "tar",
    };
}

/// Default prefix-relocation strategy for `eb-local closure import` and `promote`.
pub const ClosureMode = enum { auto, rewrite, rebuild };

/// A value and where it came from, as `eb-local config` shows it: `default`,
/// a file and line with its layer and profile, a variable or an option.
pub fn Setting(comptime T: type) type {
    return struct {
        value: T,
        from: []const u8 = "default",
    };
}

/// A node type: a name, and the sbatch options that place a job on it.
pub const NodeType = struct {
    name: []const u8,
    /// sbatch options, words separated by spaces.
    sbatch: []const u8,
    /// The file and line that set this node type.
    from: []const u8 = "",
};

/// A node type's name: what --on names and a job name carries.
pub fn validNodeTypeName(n: []const u8) bool {
    if (n.len == 0 or n.len > 32) return false;
    for (n) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return false;
    return true;
}

/// sbatch options eb-local passes as separate words, never through a shell:
/// options only, and characters that need no quoting.
pub fn validSbatchOptions(v: []const u8) bool {
    if (v.len == 0 or v.len > 512) return false;
    var words = std.mem.tokenizeScalar(u8, v, ' ');
    var any = false;
    while (words.next()) |w| {
        any = true;
        for (w) |ch| if (!(std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-_=:,./+%@", ch) != null)) return false;
    }
    if (!any) return false;
    var first = std.mem.tokenizeScalar(u8, v, ' ');
    return first.next().?[0] == '-';
}

/// A secret: the variable eb receives, and where its value is read from.
/// The value itself is read only for a build, by `secrets.resolve`.
pub const Secret = struct {
    /// The variable eb receives.
    name: []const u8,
    /// env:VAR, file:PATH or nimvault:ENTRY.
    source: []const u8,
    from: []const u8,
};

/// An EESSI setting exported before the stack loads, such as
/// EESSI_IGNORE_LMOD_ERROR_ZEN4_GCC1220. Not a secret: config shows it.
pub const EessiVar = struct {
    name: []const u8,
    value: []const u8,
    from: []const u8,
};

/// Every setting in force, each with where it came from. The defaults here
/// are the built-in ones; `load` puts the files, variables and options on top.
pub const Settings = struct {
    profile: ?[]const u8 = null,
    /// EESSI-extend's own default, so `eb-local eb` and EESSI-extend loaded
    /// by hand install into the same tree.
    prefix: Setting([]const u8) = .{ .value = "~/eessi" },
    project: Setting(?[]const u8) = .{ .value = null },
    stack_module: Setting([]const u8) = .{ .value = "EESSI/2026.06" },
    extend_module: Setting([]const u8) = .{ .value = "EESSI-extend/2026.06-easybuild" },
    dev_buildenv: Setting([]const u8) = .{ .value = "buildenv/default-foss-2026.1" },
    /// The build environment for each compiler family other than GCC, used
    /// when dev.buildenv is left at its default; "" means none exists and
    /// eb-local's RPATH wrappers stand in.
    buildenv_for: [families.len]Setting([]const u8) = .{
        .{ .value = "buildenv/default-foss-2026.1-CUDA-13.3.0" },
        .{ .value = "buildenv/default-lfoss-2026.1" },
        .{ .value = "buildenv/default-intel-2026.1" },
        .{ .value = "" },
    },
    dev_modules: Setting([]const []const u8) = .{ .value = &.{} },
    /// `dev --static`. `off` keeps the usual compilers. `exec`, `pie` and
    /// `musl` link a static program.
    dev_static: Setting(staticlink.Mode) = .{ .value = .off },
    /// The zig program `dev --static=musl` runs. Empty uses zig on PATH.
    dev_zig: Setting([]const u8) = .{ .value = "" },
    allocation_hint: Setting([]const u8) = .{ .value = "" },
    /// NAME/VERSION toolchains the EESSI hooks accept besides foss and lfoss.
    site_toolchains: Setting([]const []const u8) = .{ .value = &.{} },
    /// Node types `eb-local submit` sends a build to: a name and the sbatch
    /// options that place a job on that node type. Site file only.
    node_types: Setting([]const NodeType) = .{ .value = &.{} },
    /// Where the site file listed them as `[build.targets]`, their name
    /// before 3.2.0, which is read until 4.0.0.
    node_types_old_key: ?[]const u8 = null,
    trash: Setting(Trash) = .{ .value = .auto },
    /// `[env] shadows`: how a module that hides a lower layer's copy is reported.
    env_shadows: Setting(Shadows) = .{ .value = .warn },
    /// `[forwarders] names`: the modules a site forwards, as NAME,
    /// NAME/VERSION-PREFIX or NAME/VERSION; see `forwardMatches`.
    forwarders_names: Setting([]const []const u8) = .{ .value = &.{} },
    /// `[forwarders] missing`: how a listed module without a forwarder is reported.
    forwarders_missing: Setting(ForwardMissing) = .{ .value = .warn },
    /// `[forwarders] hook`: see `ForwardHook`.
    forwarders_hook: Setting(ForwardHook) = .{ .value = .off },
    /// `[tools] eb_staged_rebuild`: the eb-staged-rebuild program that `adopt`,
    /// `takeover` and `giveback` run. Empty uses the first on PATH.
    tools_eb_staged_rebuild: Setting([]const u8) = .{ .value = "" },
    logs_older_than_days: Setting(u32) = .{ .value = 30 },
    storage_mode: Setting(StorageMode) = .{ .value = .auto },
    node_local_root: Setting([]const u8) = .{ .value = "" },
    /// Each allocation's mount below node_local_root: %u the user, %j the job id.
    node_local_mount: Setting([]const u8) = .{ .value = storage.default_mount },
    node_local_fstype: Setting([]const u8) = .{ .value = "xfs" },
    shared_scratch: Setting([]const []const u8) = .{ .value = &.{} },
    /// The nimvault program; empty means the first on PATH.
    nimvault_program: Setting([]const u8) = .{ .value = "" },
    /// The vault nimvault reads (its --vault); empty leaves nimvault to find
    /// one from NIMVAULT_VAULT_REPO or the current directory.
    nimvault_vault: Setting([]const u8) = .{ .value = "" },
    secrets: std.ArrayList(Secret) = .empty,
    /// The secrets a build gets, by name. Null, when nothing sets
    /// build.secrets, is every secret.
    build_secrets: Setting(?[]const []const u8) = .{ .value = null },
    /// Drop path entries and compiler wrappers that resolve outside the
    /// approved prefixes. Off unless a file or EB_LOCAL_BUILD_CLEAR_FOREIGN_PREFIXES sets it.
    clear_foreign_prefixes: Setting(bool) = .{ .value = false },
    /// Absolute prefixes, besides EESSI and the install prefix, that doctor
    /// and a clearing build treat as approved. Site file only.
    approved_prefixes: Setting([]const []const u8) = .{ .value = &.{} },
    /// How many tasks `doctor --cvmfs` uses for a metadata read. 0 runs none.
    /// `--cvmfs-parallel` overrides it. Off, and the flag, stay off unless set.
    cvmfs_parallel: Setting(u8) = .{ .value = 0 },
    /// Transports `doctor --mpi` may hello inside an allocation: `ofi`, `ucx`.
    /// Site file only. Empty runs no hello. A build never reads this.
    mpi_transports: Setting([]const []const u8) = .{ .value = &.{} },
    /// Default archive format for `closure export`.
    closure_format: Setting(ClosureFormat) = .{ .value = .zst },
    /// Default prefix relocation mode for `closure import` and `promote`.
    closure_import_mode: Setting(ClosureMode) = .{ .value = .auto },
    /// Whether `closure export` bundles EasyBuild source tarballs by default.
    closure_include_sources: Setting(bool) = .{ .value = false },
    /// Whether `closure export` bundles scrubbed EasyBuild logs by default.
    closure_include_logs: Setting(bool) = .{ .value = false },
    /// Software names that require a signed `--grant` to export. Site file only.
    closure_restricted_packages: Setting([]const []const u8) = .{ .value = &.{} },
    /// Source filename prefixes/globs excluded without `--grant`. Site file only.
    closure_restricted_sources: Setting([]const []const u8) = .{ .value = &.{} },
    /// Path to an OpenSSH `allowed_signers` file for `closure verify`/`import`.
    closure_allowed_signers: Setting([]const u8) = .{ .value = "" },
    /// Path to a trusted Ed25519 ledger public key file for `closure verify --ledger`.
    closure_ledger_pubkeys: Setting([]const u8) = .{ .value = "" },
    /// Set when the site layer assigned the matching key. Later layers cannot widen it.
    site_build_secrets: bool = false,
    site_clear_foreign: bool = false,
    site_shadows: ?Shadows = null,
    site_forward_names: bool = false,
    site_forward_missing: ?ForwardMissing = null,
    site_forward_hook: ?ForwardHook = null,
    site_closure_signers: bool = false,
    site_closure_ledger: bool = false,
    site_nimvault_program: bool = false,
    site_nimvault_vault: bool = false,
    site_staged_rebuild: bool = false,
    site_dev_zig: bool = false,
    eessi: std.ArrayList(EessiVar) = .empty,
};

/// The compiler families dev tells apart after the modules load, each by the
/// EBROOT variable of its compiler module, in rising precedence. GCC is the
/// rest and uses dev.buildenv. The names are EasyBuild's: a hyphen in the
/// software name becomes "min", so llvm-compilers sets EBROOTLLVMMINCOMPILERS.
///
/// `compiler` is the software name of the family's compiler module and
/// `version` the variable that module sets to its version. Together they name
/// the build environment a site installs at the compiler's own toolchain
/// level, `buildenv/default-<compiler>-<version>`, which dev tries when the
/// family's configured build environment is not installed. CUDA is not a
/// toolchain and has none.
pub const families = [_]struct { name: []const u8, ebroot: []const u8, env: []const u8, compiler: []const u8 = "", version: []const u8 = "" }{
    .{ .name = "cuda", .ebroot = "EBROOTCUDA", .env = "EB_LOCAL_DEV_BUILDENV_FOR_CUDA" },
    .{ .name = "llvm", .ebroot = "EBROOTLLVMMINCOMPILERS", .env = "EB_LOCAL_DEV_BUILDENV_FOR_LLVM", .compiler = "llvm-compilers", .version = "EBVERSIONLLVMMINCOMPILERS" },
    .{ .name = "intel", .ebroot = "EBROOTINTELMINCOMPILERS", .env = "EB_LOCAL_DEV_BUILDENV_FOR_INTEL", .compiler = "intel-compilers", .version = "EBVERSIONINTELMINCOMPILERS" },
    .{ .name = "nvhpc", .ebroot = "EBROOTNVHPC", .env = "EB_LOCAL_DEV_BUILDENV_FOR_NVHPC", .compiler = "NVHPC", .version = "EBVERSIONNVHPC" },
};

/// The `EBROOT` name EasyBuild writes for `software`. `convert_name` replaces
/// `+` with `plus`, `-` with `min` and drops `.`, then the result is
/// uppercased. `llvm-compilers` is `EBROOTLLVMMINCOMPILERS`.
pub fn ebRoot(a: Allocator, software: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "EBROOT");
    for (software) |ch| switch (ch) {
        '+' => try out.appendSlice(a, "PLUS"),
        '-' => try out.appendSlice(a, "MIN"),
        '.' => {},
        else => try out.append(a, std.ascii.toUpper(ch)),
    };
    return out.toOwnedSlice(a);
}

/// The EB_LOCAL_DEV_BUILDENV_FOR_* word for "no build environment".
pub const no_buildenv = "none";

/// Whose file a source is. Only the site layer may set the storage settings,
/// `build.site_toolchains` and `build.node_types`.
pub const Layer = enum { site, user };

/// EB_LOCAL_SECRET_NAME=SOURCE names where the secret NAME comes from.
pub const secret_env_prefix = "EB_LOCAL_SECRET_";

/// One configuration file, already read and trusted.
pub const Source = struct {
    path: []const u8,
    text: []const u8,
    layer: Layer,
};

/// Values from the command line, which `load` puts above every other layer.
/// The program sets `profile`, `project` and `buildenv` from `--profile`,
/// `--project` and `--buildenv`; no option sets `prefix`.
pub const Overrides = struct {
    profile: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
    project: ?[]const u8 = null,
    buildenv: ?[]const u8 = null,
    /// `dev --static` and `dev --static=MODE`. Null leaves `dev.static`.
    static_mode: ?[]const u8 = null,
};

/// Why the configuration was refused, filled in when `error.Invalid` is
/// returned: one message naming the file and line, or the variable.
pub const Diagnostic = struct {
    message: []const u8 = "",
};

/// `error.Invalid` when a file, variable or option is refused, with the
/// reason in the `Diagnostic`.
pub const Error = error{Invalid} || Allocator.Error;

/// Module names as Lmod writes them. Anything else could change the meaning
/// of the lines env and dev print for eval.
pub fn validModule(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return false;
    var prev_slash = false;
    for (name) |c| {
        if (c == '/') {
            if (prev_slash) return false;
            prev_slash = true;
            continue;
        }
        prev_slash = false;
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '+' or c == '-')) return false;
    }
    if (prev_slash) return false;
    // ".." as a path part.
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return false;
    return true;
}

/// A variable name a secret may set: a shell name that is not one the build
/// depends on for its paths or loader.
pub fn validSecretName(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    const refused = [_][]const u8{ "PATH", "HOME", "USER", "SHELL", "TMPDIR", "MODULEPATH", "PYTHONPATH", "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS" };
    for (refused) |r| if (std.mem.eql(u8, name, r)) return false;
    const refused_prefixes = [_][]const u8{ "LD_", "EESSI_", "EASYBUILD_", "LMOD_", "SLURM_", "EB_LOCAL_", "BASH_FUNC_" };
    for (refused_prefixes) |r| if (std.mem.startsWith(u8, name, r)) return false;
    return true;
}

/// The EESSI variables eb-local sets or clears itself: where an install
/// goes and which CPU or GPU target is used. [eessi] cannot set them.
pub const eessi_owned = [_][]const u8{
    "EESSI_CVMFS_INSTALL",               "EESSI_SITE_INSTALL",         "EESSI_USER_INSTALL",
    "EESSI_PROJECT_INSTALL",             "EESSI_SITE_SOFTWARE_PREFIX", "EESSI_SOFTWARE_SUBDIR_OVERRIDE",
    "EESSI_ACCELERATOR_TARGET_OVERRIDE", "EESSI_OVERRIDE_GPU_CHECK",
};

/// A name [eessi] may set: EESSI_ and a shell name, not one eb-local owns
/// or one build.site_toolchains sets.
pub fn validEessiName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "EESSI_") or name.len == "EESSI_".len) return false;
    if (std.mem.startsWith(u8, name, "EESSI_SITE_TOP_LEVEL_TOOLCHAINS")) return false;
    if (!validEnvName(name)) return false;
    for (eessi_owned) |o| if (std.mem.eql(u8, name, o)) return false;
    return true;
}

/// A value [eessi] may give: at most 4096 bytes, with no line break or NUL.
pub fn validEessiValue(v: []const u8) bool {
    return v.len <= 4096 and std.mem.indexOfAny(u8, v, "\n\r\x00") == null;
}

/// What `checkSecretSource` found.
pub const SourceCheck = union(enum) {
    ok,
    /// Not env:, file: or nimvault:, as when a value is written in its place.
    unknown,
    /// One of those, and what is wrong with the rest of it.
    refused: []const u8,
};

/// Whether a secret may name `source`: `env:` and a variable name, `file:`
/// and an absolute or `~/` path, or `nimvault:` and an entry that does not
/// start with `-`. None may hold a line break or NUL.
pub fn checkSecretSource(source: []const u8) SourceCheck {
    inline for (.{ "env:", "file:", "nimvault:" }) |kind| {
        if (std.mem.startsWith(u8, source, kind)) {
            const rest = source[kind.len..];
            if (std.mem.indexOfAny(u8, rest, "\n\r\x00") != null) return .{ .refused = "a source may not hold a line break or NUL" };
            if (comptime std.mem.eql(u8, kind, "env:")) {
                if (!validEnvName(rest)) return .{ .refused = "env: takes a variable name of letters, digits and _, not starting with a digit" };
            } else if (comptime std.mem.eql(u8, kind, "file:")) {
                if (!std.mem.startsWith(u8, rest, "/") and !std.mem.startsWith(u8, rest, "~/"))
                    return .{ .refused = "file: takes an absolute path or one starting ~/" };
            } else if (rest.len == 0) {
                return .{ .refused = "nimvault: takes an entry" };
            } else if (rest[0] == '-') {
                return .{ .refused = "a nimvault entry may not start with -, since nimvault would read it as an option" };
            }
            return .ok;
        }
    }
    return .unknown;
}

/// Whether a build gets the secret `name`: build.secrets names it, or
/// nothing sets build.secrets.
pub fn buildGets(s: Settings, name: []const u8) bool {
    const names = s.build_secrets.value orelse return true;
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The secrets a build gets, in the order the configuration defines them.
pub fn buildSecrets(a: Allocator, s: Settings) Allocator.Error![]Secret {
    var out: std.ArrayList(Secret) = .empty;
    errdefer out.deinit(a);
    for (s.secrets.items) |sec| if (buildGets(s, sec.name)) try out.append(a, sec);
    return out.toOwnedSlice(a);
}

/// The variable whose value would bring a secret the build does not get
/// into its environment under another name: the one an `env:` source
/// names. Null for a secret the build gets, another kind of source, or a
/// variable a secret may not set, such as PATH, which the build needs.
pub fn withheldSource(s: Settings, sec: Secret) ?[]const u8 {
    if (buildGets(s, sec.name) or !std.mem.startsWith(u8, sec.source, "env:")) return null;
    const name = sec.source["env:".len..];
    return if (validSecretName(name)) name else null;
}

fn validEnvName(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

/// NAME/VERSION, each part letters, digits, '.', '_' or '-'.
pub fn validToolchain(tc: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, tc, '/') orelse return false;
    for ([_][]const u8{ tc[0..slash], tc[slash + 1 ..] }) |part| {
        if (part.len == 0) return false;
        for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    }
    return true;
}

/// An entry of `forwarders.names`: a module name, or a name and a version
/// part, with letters, digits and `. _ + -` only. A version part does not
/// end in `.` or `-`, so the boundary rule of `forwardMatches` has one reading.
pub fn validForwardEntry(entry: []const u8) bool {
    var parts = std.mem.splitScalar(u8, entry, '/');
    const name = parts.next().?;
    const version = parts.next();
    if (parts.next() != null) return false;
    for ([_]?[]const u8{ name, version }) |maybe| {
        const part = maybe orelse continue;
        if (part.len == 0 or !std.ascii.isAlphanumeric(part[0])) return false;
        for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '+' or c == '-')) return false;
    }
    if (version) |v| if (v[v.len - 1] == '.' or v[v.len - 1] == '-') return false;
    return true;
}

/// A `forwarders.names` entry covers `module` (NAME/VERSION). A bare NAME
/// covers every version. NAME/V covers the version V exactly, and every
/// version that starts with V followed by `.` or `-`: `OpenSSL/3` covers
/// `OpenSSL/3`, `OpenSSL/3.5.1` and `OpenSSL/3-GCCcore-15.2.0`, not
/// `OpenSSL/30`. The name matches exactly, case included.
pub fn forwardMatches(entry: []const u8, module: []const u8) bool {
    const mslash = std.mem.indexOfScalar(u8, module, '/') orelse return false;
    const mname = module[0..mslash];
    const mver = module[mslash + 1 ..];
    const eslash = std.mem.indexOfScalar(u8, entry, '/') orelse return std.mem.eql(u8, entry, mname);
    if (!std.mem.eql(u8, entry[0..eslash], mname)) return false;
    const want = entry[eslash + 1 ..];
    if (std.mem.eql(u8, want, mver)) return true;
    return mver.len > want.len and std.mem.startsWith(u8, mver, want) and (mver[want.len] == '.' or mver[want.len] == '-');
}

/// The first entry of `names` that covers `module`, or null.
pub fn forwardEntryFor(names: []const []const u8, module: []const u8) ?[]const u8 {
    for (names) |n| if (forwardMatches(n, module)) return n;
    return null;
}

/// The JSON list the EESSI hooks read, [{"name": N, "version": V}, ...];
/// the parts were checked by validToolchain, so nothing needs escaping.
pub fn toolchainsJson(a: Allocator, tcs: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    for (tcs, 0..) |tc, i| {
        const slash = std.mem.indexOfScalar(u8, tc, '/').?;
        if (i > 0) try out.appendSlice(a, ", ");
        try out.print(a, "{{\"name\": \"{s}\", \"version\": \"{s}\"}}", .{ tc[0..slash], tc[slash + 1 ..] });
    }
    try out.append(a, ']');
    return out.toOwnedSlice(a);
}

test "site toolchains" {
    try std.testing.expect(validToolchain("intel/2026.1"));
    try std.testing.expect(validToolchain("nvidia-compilers/26.3"));
    for ([_][]const u8{ "intel", "/2026.1", "intel/", "a/b/c", "intel/2026.1\"", "in tel/1" }) |bad|
        try std.testing.expect(!validToolchain(bad));
    const j = try toolchainsJson(std.testing.allocator, &.{ "intel/2026.1", "NVHPC/26.3" });
    defer std.testing.allocator.free(j);
    try std.testing.expectEqualStrings("[{\"name\": \"intel\", \"version\": \"2026.1\"}, {\"name\": \"NVHPC\", \"version\": \"26.3\"}]", j);
}

/// An absolute path, or one under HOME written ~/..., without a trailing
/// slash or a control character.
fn validHomePath(path: []const u8) bool {
    if (std.mem.startsWith(u8, path, "~/")) {
        if (path.len < 3 or path[path.len - 1] == '/') return false;
        return std.mem.indexOfAny(u8, path, "\t\n\r\x00") == null;
    }
    return validAbsolute(path);
}

fn validAbsolute(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/' or path[path.len - 1] == '/') return false;
    return std.mem.indexOfAny(u8, path, " \t\n\r\x00") == null;
}

/// `..` as its own path component. `foreign` drops such a prefix rather than
/// resolving it, so a site file that spells one does not approve the directory.
fn hasParentComponent(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return true;
    return false;
}

/// Newline, CR, or NUL still break an eval line after shell quoting.
/// Quotes, `$`, and spaces do not: the value is passed through `shellQuote`.
fn safeEvalText(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\n\r\x00") == null;
}

fn namesIn(have: []const []const u8, want: []const []const u8) bool {
    for (want) |name| {
        var found = false;
        for (have) |old| if (std.mem.eql(u8, old, name)) {
            found = true;
        };
        if (!found) return false;
    }
    return true;
}

/// True when removing empty and `.` components leaves `/`. `foreign` drops
/// such a prefix, so `/.` and `/./.` would approve nothing while naming the root.
fn isRootEquivalent(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        return false;
    }
    return true;
}

const Loader = struct {
    a: Allocator,
    s: *Settings,
    diag: *Diagnostic,

    fn fail(l: *Loader, comptime fmt: []const u8, args: anytype) Error {
        l.diag.message = try std.fmt.allocPrint(l.a, fmt, args);
        return error.Invalid;
    }

    fn where(l: *Loader, src: Source, line: usize, profile: ?[]const u8) Error![]const u8 {
        const layer = @tagName(src.layer);
        return if (profile) |p|
            std.fmt.allocPrint(l.a, "{s} profile {s}, {s}:{d}", .{ layer, p, src.path, line })
        else
            std.fmt.allocPrint(l.a, "{s} {s}:{d}", .{ layer, src.path, line });
    }

    fn string(l: *Loader, src: Source, e: *const toml.Entry, name: []const u8) Error![]const u8 {
        return switch (e.value) {
            .string => |v| v,
            else => l.fail("{s}:{d}: {s} must be a string, not {s}", .{ src.path, e.line, name, e.value.kindName() }),
        };
    }

    fn module(l: *Loader, src: Source, e: *const toml.Entry, name: []const u8) Error![]const u8 {
        const v = try l.string(src, e, name);
        if (!validModule(v)) return l.fail("{s}:{d}: {s} '{s}' is not a module name", .{ src.path, e.line, name, v });
        return v;
    }

    fn boolean(l: *Loader, src: Source, e: *const toml.Entry, name: []const u8) Error!bool {
        return switch (e.value) {
            .boolean => |b| b,
            else => l.fail("{s}:{d}: {s} must be true or false", .{ src.path, e.line, name }),
        };
    }

    fn stringList(l: *Loader, src: Source, e: *const toml.Entry, name: []const u8) Error![]const []const u8 {
        const items = switch (e.value) {
            .array => |v| v,
            else => return l.fail("{s}:{d}: {s} must be an array of strings", .{ src.path, e.line, name }),
        };
        var out: std.ArrayList([]const u8) = .empty;
        for (items) |item| switch (item) {
            .string => |v| try out.append(l.a, v),
            else => return l.fail("{s}:{d}: {s} must be an array of strings", .{ src.path, e.line, name }),
        };
        return out.items;
    }

    fn table(l: *Loader, src: Source, e: *const toml.Entry, name: []const u8) Error!*toml.Table {
        return switch (e.value) {
            .table => |t| t,
            else => l.fail("{s}:{d}: {s} must be a table", .{ src.path, e.line, name }),
        };
    }

    /// The keys a profile and a file's top level share.
    fn apply(l: *Loader, src: Source, t: *const toml.Table, profile: ?[]const u8) Error!void {
        for (t.entries.items) |*e| {
            const k = e.key;
            const from = try l.where(src, e.line, profile);
            if (std.mem.eql(u8, k, "prefix")) {
                const v = try l.string(src, e, "prefix");
                if (v.len == 0) return l.fail("{s}:{d}: prefix cannot be empty", .{ src.path, e.line });
                if (!safeEvalText(v)) return l.fail("{s}:{d}: prefix contains a character that would change an eval line", .{ src.path, e.line });
                l.s.prefix = .{ .value = v, .from = from };
            } else if (std.mem.eql(u8, k, "project")) {
                const v = try l.string(src, e, "project");
                if (v.len == 0) return l.fail("{s}:{d}: project cannot be empty", .{ src.path, e.line });
                if (!safeEvalText(v)) return l.fail("{s}:{d}: project contains a character that would change an eval line", .{ src.path, e.line });
                l.s.project = .{ .value = v, .from = from };
            } else if (std.mem.eql(u8, k, "stack")) {
                const sub = try l.table(src, e, "stack");
                for (sub.entries.items) |*f| {
                    const ff = try l.where(src, f.line, profile);
                    if (std.mem.eql(u8, f.key, "module")) {
                        l.s.stack_module = .{ .value = try l.module(src, f, "stack.module"), .from = ff };
                    } else if (std.mem.eql(u8, f.key, "extend")) {
                        l.s.extend_module = .{ .value = try l.module(src, f, "stack.extend"), .from = ff };
                    } else return l.fail("{s}:{d}: unknown key stack.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "dev")) {
                const sub = try l.table(src, e, "dev");
                for (sub.entries.items) |*f| {
                    const ff = try l.where(src, f.line, profile);
                    if (std.mem.eql(u8, f.key, "buildenv")) {
                        l.s.dev_buildenv = .{ .value = try l.module(src, f, "dev.buildenv"), .from = ff };
                    } else if (std.mem.eql(u8, f.key, "buildenv_for")) {
                        const per = try l.table(src, f, "dev.buildenv_for");
                        for (per.entries.items) |*g| {
                            const i = for (families, 0..) |fam, i| {
                                if (std.mem.eql(u8, fam.name, g.key)) break i;
                            } else return l.fail("{s}:{d}: unknown key dev.buildenv_for.{s} (cuda, llvm, intel or nvhpc)", .{ src.path, g.line, g.key });
                            const v = try l.string(src, g, "dev.buildenv_for");
                            if (v.len > 0 and !validModule(v)) return l.fail("{s}:{d}: dev.buildenv_for.{s} '{s}' is not a module name", .{ src.path, g.line, g.key, v });
                            l.s.buildenv_for[i] = .{ .value = v, .from = try l.where(src, g.line, profile) };
                        }
                    } else if (std.mem.eql(u8, f.key, "modules")) {
                        const mods = try l.stringList(src, f, "dev.modules");
                        for (mods) |m| if (!validModule(m)) return l.fail("{s}:{d}: dev.modules: '{s}' is not a module name", .{ src.path, f.line, m });
                        l.s.dev_modules = .{ .value = mods, .from = ff };
                    } else if (std.mem.eql(u8, f.key, "static")) {
                        const v = try l.string(src, f, "dev.static");
                        const mode = staticlink.parseMode(v) orelse return l.fail("{s}:{d}: dev.static is off, exec, pie or musl", .{ src.path, f.line });
                        l.s.dev_static = .{ .value = mode, .from = ff };
                    } else if (std.mem.eql(u8, f.key, "zig")) {
                        if (l.s.site_dev_zig) continue;
                        const v = try l.string(src, f, "dev.zig");
                        if (v.len > 0 and !validAbsolute(v)) return l.fail("{s}:{d}: dev.zig must be an absolute path", .{ src.path, f.line });
                        l.s.dev_zig = .{ .value = v, .from = ff };
                        if (src.layer == .site and profile == null and v.len > 0) l.s.site_dev_zig = true;
                    } else return l.fail("{s}:{d}: unknown key dev.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "build")) {
                const sub = try l.table(src, e, "build");
                var node_types_line: ?usize = null;
                for (sub.entries.items) |*f| {
                    if (std.mem.eql(u8, f.key, "allocation_hint")) {
                        const v = try l.string(src, f, "build.allocation_hint");
                        if (!safeEvalText(v)) return l.fail("{s}:{d}: build.allocation_hint contains a character that would change an eval line", .{ src.path, f.line });
                        l.s.allocation_hint = .{ .value = v, .from = try l.where(src, f.line, profile) };
                    } else if (std.mem.eql(u8, f.key, "site_toolchains")) {
                        if (src.layer != .site or profile != null)
                            return l.fail("{s}:{d}: build.site_toolchains is a site setting; a user file or a profile cannot change it", .{ src.path, f.line });
                        const v = try l.stringList(src, f, "build.site_toolchains");
                        for (v) |tc| if (!validToolchain(tc))
                            return l.fail("{s}:{d}: build.site_toolchains: '{s}' is not NAME/VERSION", .{ src.path, f.line, tc });
                        l.s.site_toolchains = .{ .value = v, .from = try l.where(src, f.line, null) };
                    } else if (std.mem.eql(u8, f.key, "node_types") or std.mem.eql(u8, f.key, "targets")) {
                        const old = std.mem.eql(u8, f.key, "targets");
                        const key = if (old) "build.targets" else "build.node_types";
                        if (src.layer != .site or profile != null)
                            return l.fail("{s}:{d}: {s} is a site setting; a user file or a profile cannot change it", .{ src.path, f.line, key });
                        if (node_types_line) |first|
                            return l.fail("{s}:{d}: build.targets is the old name of build.node_types, which line {d} sets; keep one", .{ src.path, f.line, first });
                        node_types_line = f.line;
                        const per = try l.table(src, f, key);
                        var list: std.ArrayList(NodeType) = .empty;
                        for (per.entries.items) |*g| {
                            if (!validNodeTypeName(g.key)) return l.fail("{s}:{d}: {s}.{s}: a node type's name is letters, digits, - and _", .{ src.path, g.line, key, g.key });
                            const v = try l.string(src, g, key);
                            if (!validSbatchOptions(v))
                                return l.fail("{s}:{d}: {s}.{s}: sbatch options, separated by spaces, with no quotes, $, ; or other shell characters", .{ src.path, g.line, key, g.key });
                            try list.append(l.a, .{ .name = g.key, .sbatch = v, .from = try l.where(src, g.line, null) });
                        }
                        l.s.node_types = .{ .value = list.items, .from = try l.where(src, f.line, null) };
                        l.s.node_types_old_key = if (old) l.s.node_types.from else null;
                    } else if (std.mem.eql(u8, f.key, "secrets")) {
                        const v = try l.stringList(src, f, "build.secrets");
                        for (v) |name| if (!validSecretName(name))
                            return l.fail("{s}:{d}: build.secrets: {s} is not a variable name a secret may set", .{ src.path, f.line, name });
                        if (l.s.site_build_secrets) {
                            const site = l.s.build_secrets.value orelse &.{};
                            if (!namesIn(site, v))
                                return l.fail("{s}:{d}: build.secrets cannot add a name the site file did not list", .{ src.path, f.line });
                        }
                        l.s.build_secrets = .{ .value = v, .from = try l.where(src, f.line, profile) };
                        if (src.layer == .site and profile == null) l.s.site_build_secrets = true;
                    } else if (std.mem.eql(u8, f.key, "clear_foreign_prefixes")) {
                        const on = try l.boolean(src, f, "build.clear_foreign_prefixes");
                        if (!(l.s.site_clear_foreign and !on)) {
                            l.s.clear_foreign_prefixes = .{ .value = on, .from = try l.where(src, f.line, profile) };
                            if (src.layer == .site and profile == null and on) l.s.site_clear_foreign = true;
                        }
                    } else return l.fail("{s}:{d}: unknown key build.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "doctor")) {
                const sub = try l.table(src, e, "doctor");
                for (sub.entries.items) |*f| {
                    if (std.mem.eql(u8, f.key, "approved_prefixes")) {
                        if (src.layer != .site or profile != null)
                            return l.fail("{s}:{d}: doctor.approved_prefixes is a site setting; a user file or a profile cannot change it", .{ src.path, f.line });
                        const v = try l.stringList(src, f, "doctor.approved_prefixes");
                        for (v) |p| {
                            if (!validAbsolute(p))
                                return l.fail("{s}:{d}: doctor.approved_prefixes takes absolute paths without a trailing slash", .{ src.path, f.line });
                            if (hasParentComponent(p))
                                return l.fail("{s}:{d}: doctor.approved_prefixes path '{s}' has a '..' component", .{ src.path, f.line, p });
                            if (isRootEquivalent(p))
                                return l.fail("{s}:{d}: doctor.approved_prefixes path '{s}' is the root directory", .{ src.path, f.line, p });
                        }
                        l.s.approved_prefixes = .{ .value = v, .from = try l.where(src, f.line, null) };
                    } else if (std.mem.eql(u8, f.key, "cvmfs_parallel")) {
                        const v = switch (f.value) {
                            .int => |n| n,
                            else => return l.fail("{s}:{d}: doctor.cvmfs_parallel must be an integer from 0 to 8", .{ src.path, f.line }),
                        };
                        if (v < 0 or v > 8) return l.fail("{s}:{d}: doctor.cvmfs_parallel must be an integer from 0 to 8", .{ src.path, f.line });
                        l.s.cvmfs_parallel = .{ .value = @intCast(v), .from = try l.where(src, f.line, profile) };
                    } else if (std.mem.eql(u8, f.key, "mpi_transports")) {
                        if (src.layer != .site or profile != null)
                            return l.fail("{s}:{d}: doctor.mpi_transports is a site setting; a user file or a profile cannot change it", .{ src.path, f.line });
                        const v = try l.stringList(src, f, "doctor.mpi_transports");
                        for (v) |name| if (std.meta.stringToEnum(enum { ofi, ucx }, name) == null)
                            return l.fail("{s}:{d}: doctor.mpi_transports takes ofi or ucx", .{ src.path, f.line });
                        l.s.mpi_transports = .{ .value = v, .from = try l.where(src, f.line, null) };
                    } else return l.fail("{s}:{d}: unknown key doctor.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "clean")) {
                const sub = try l.table(src, e, "clean");
                for (sub.entries.items) |*f| {
                    const ff = try l.where(src, f.line, profile);
                    if (std.mem.eql(u8, f.key, "trash")) {
                        const v = try l.string(src, f, "clean.trash");
                        const t2 = std.meta.stringToEnum(Trash, v) orelse return l.fail("{s}:{d}: clean.trash is auto, rtrash or none", .{ src.path, f.line });
                        l.s.trash = .{ .value = t2, .from = ff };
                    } else if (std.mem.eql(u8, f.key, "logs_older_than_days")) {
                        const v = switch (f.value) {
                            .int => |n| n,
                            else => return l.fail("{s}:{d}: clean.logs_older_than_days must be an integer", .{ src.path, f.line }),
                        };
                        if (v < 0 or v > 99999) return l.fail("{s}:{d}: clean.logs_older_than_days is out of range", .{ src.path, f.line });
                        l.s.logs_older_than_days = .{ .value = @intCast(v), .from = ff };
                    } else return l.fail("{s}:{d}: unknown key clean.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "env")) {
                const sub = try l.table(src, e, "env");
                for (sub.entries.items) |*f| {
                    const ff = try l.where(src, f.line, profile);
                    if (std.mem.eql(u8, f.key, "shadows")) {
                        const v = try l.string(src, f, "env.shadows");
                        const sh = std.meta.stringToEnum(Shadows, v) orelse return l.fail("{s}:{d}: env.shadows is ignore, warn or fail", .{ src.path, f.line });
                        if (l.s.site_shadows) |floor| if (@backingInt(sh) < @backingInt(floor)) continue;
                        l.s.env_shadows = .{ .value = sh, .from = ff };
                        if (src.layer == .site and profile == null) l.s.site_shadows = sh;
                    } else return l.fail("{s}:{d}: unknown key env.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "forwarders")) {
                const sub = try l.table(src, e, "forwarders");
                for (sub.entries.items) |*f| {
                    const ff = try l.where(src, f.line, profile);
                    if (std.mem.eql(u8, f.key, "names")) {
                        if (l.s.site_forward_names) continue;
                        const v = try l.stringList(src, f, "forwarders.names");
                        for (v) |n| if (!validForwardEntry(n)) return l.fail("{s}:{d}: forwarders.names: '{s}' is not NAME, NAME/VERSION-PREFIX or NAME/VERSION", .{ src.path, f.line, n });
                        l.s.forwarders_names = .{ .value = v, .from = ff };
                        if (src.layer == .site and profile == null) l.s.site_forward_names = true;
                    } else if (std.mem.eql(u8, f.key, "missing")) {
                        const v = try l.string(src, f, "forwarders.missing");
                        const m = std.meta.stringToEnum(ForwardMissing, v) orelse return l.fail("{s}:{d}: forwarders.missing is ignore, warn or fail", .{ src.path, f.line });
                        if (l.s.site_forward_missing) |floor| if (@backingInt(m) < @backingInt(floor)) continue;
                        l.s.forwarders_missing = .{ .value = m, .from = ff };
                        if (src.layer == .site and profile == null) l.s.site_forward_missing = m;
                    } else if (std.mem.eql(u8, f.key, "hook")) {
                        const v = try l.string(src, f, "forwarders.hook");
                        const h = std.meta.stringToEnum(ForwardHook, v) orelse return l.fail("{s}:{d}: forwarders.hook is off or env", .{ src.path, f.line });
                        if (l.s.site_forward_hook == .off and h == .env) continue;
                        l.s.forwarders_hook = .{ .value = h, .from = ff };
                        if (src.layer == .site and profile == null) l.s.site_forward_hook = h;
                    } else return l.fail("{s}:{d}: unknown key forwarders.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "tools")) {
                const sub = try l.table(src, e, "tools");
                for (sub.entries.items) |*f| {
                    const ff = try l.where(src, f.line, profile);
                    if (std.mem.eql(u8, f.key, "eb_staged_rebuild")) {
                        if (l.s.site_staged_rebuild) continue;
                        const v = try l.string(src, f, "tools.eb_staged_rebuild");
                        if (v.len > 0 and !validAbsolute(v)) return l.fail("{s}:{d}: tools.eb_staged_rebuild must be an absolute path", .{ src.path, f.line });
                        l.s.tools_eb_staged_rebuild = .{ .value = v, .from = ff };
                        if (src.layer == .site and profile == null and v.len > 0) l.s.site_staged_rebuild = true;
                    } else return l.fail("{s}:{d}: unknown key tools.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "nimvault")) {
                const sub = try l.table(src, e, "nimvault");
                for (sub.entries.items) |*f| {
                    const ff = try l.where(src, f.line, profile);
                    if (std.mem.eql(u8, f.key, "program")) {
                        if (l.s.site_nimvault_program) continue;
                        const v = try l.string(src, f, "nimvault.program");
                        if (!validAbsolute(v)) return l.fail("{s}:{d}: nimvault.program must be an absolute path", .{ src.path, f.line });
                        l.s.nimvault_program = .{ .value = v, .from = ff };
                        if (src.layer == .site and profile == null) l.s.site_nimvault_program = true;
                    } else if (std.mem.eql(u8, f.key, "vault")) {
                        if (l.s.site_nimvault_vault) continue;
                        const v = try l.string(src, f, "nimvault.vault");
                        if (!validHomePath(v)) return l.fail("{s}:{d}: nimvault.vault must be an absolute path or start with ~/", .{ src.path, f.line });
                        l.s.nimvault_vault = .{ .value = v, .from = ff };
                        if (src.layer == .site and profile == null) l.s.site_nimvault_vault = true;
                    } else return l.fail("{s}:{d}: unknown key nimvault.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "secrets")) {
                const sub = try l.table(src, e, "secrets");
                for (sub.entries.items) |*f| {
                    if (!validSecretName(f.key)) return l.fail("{s}:{d}: secret {s}: not a variable name a secret may set", .{ src.path, f.line, f.key });
                    const v = try l.string(src, f, "a secret");
                    switch (checkSecretSource(v)) {
                        .ok => {},
                        .unknown => return l.fail("{s}:{d}: secret {s}: a source is env:VAR, file:PATH or nimvault:ENTRY; a value is never written in a configuration file", .{ src.path, f.line, f.key }),
                        .refused => |why| return l.fail("{s}:{d}: secret {s}: {s}", .{ src.path, f.line, f.key, why }),
                    }
                    const ff = try l.where(src, f.line, profile);
                    // A later layer replaces a secret of the same name.
                    for (l.s.secrets.items, 0..) |old, i| if (std.mem.eql(u8, old.name, f.key)) {
                        _ = l.s.secrets.orderedRemove(i);
                        break;
                    };
                    try l.s.secrets.append(l.a, .{ .name = f.key, .source = v, .from = ff });
                }
            } else if (std.mem.eql(u8, k, "eessi")) {
                const sub = try l.table(src, e, "eessi");
                for (sub.entries.items) |*f| {
                    if (!validEessiName(f.key))
                        return l.fail("{s}:{d}: eessi.{s}: [eessi] sets EESSI_* variables other than the install and target ones eb-local sets and the toolchain list build.site_toolchains sets", .{ src.path, f.line, f.key });
                    const v = try l.string(src, f, "an [eessi] value");
                    if (!validEessiValue(v)) return l.fail("{s}:{d}: eessi.{s}: one line of at most 4096 bytes", .{ src.path, f.line, f.key });
                    const ff = try l.where(src, f.line, profile);
                    for (l.s.eessi.items, 0..) |old, i| if (std.mem.eql(u8, old.name, f.key)) {
                        _ = l.s.eessi.orderedRemove(i);
                        break;
                    };
                    try l.s.eessi.append(l.a, .{ .name = f.key, .value = v, .from = ff });
                }
            } else if (std.mem.eql(u8, k, "storage")) {
                if (src.layer != .site or profile != null)
                    return l.fail("{s}:{d}: [storage] is a site setting; a user file or a profile cannot change it", .{ src.path, e.line });
                const sub = try l.table(src, e, "storage");
                for (sub.entries.items) |*f| {
                    const ff = try l.where(src, f.line, null);
                    if (std.mem.eql(u8, f.key, "mode")) {
                        const v = try l.string(src, f, "storage.mode");
                        l.s.storage_mode = .{
                            .value = std.meta.stringToEnum(StorageMode, v) orelse
                                return l.fail("{s}:{d}: storage.mode is \"auto\" or \"local\"", .{ src.path, f.line }),
                            .from = ff,
                        };
                    } else if (std.mem.eql(u8, f.key, "node_local_root")) {
                        const v = try l.string(src, f, "storage.node_local_root");
                        if (!validAbsolute(v)) return l.fail("{s}:{d}: storage.node_local_root must be one absolute path without a trailing slash", .{ src.path, f.line });
                        l.s.node_local_root = .{ .value = v, .from = ff };
                    } else if (std.mem.eql(u8, f.key, "node_local_mount")) {
                        const v = try l.string(src, f, "storage.node_local_mount");
                        if (!storage.validMountPattern(v))
                            return l.fail("{s}:{d}: storage.node_local_mount must be one file name of letters, digits, '.', '_', '-', %u (the user) and %j (the job id), with %j in it", .{ src.path, f.line });
                        l.s.node_local_mount = .{ .value = v, .from = ff };
                    } else if (std.mem.eql(u8, f.key, "node_local_fstype")) {
                        const v = try l.string(src, f, "storage.node_local_fstype");
                        for (v) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '.'))
                            return l.fail("{s}:{d}: storage.node_local_fstype must be a file system type name", .{ src.path, f.line });
                        if (v.len == 0) return l.fail("{s}:{d}: storage.node_local_fstype is empty", .{ src.path, f.line });
                        l.s.node_local_fstype = .{ .value = v, .from = ff };
                    } else if (std.mem.eql(u8, f.key, "shared_scratch")) {
                        const v = try l.stringList(src, f, "storage.shared_scratch");
                        for (v) |p| if (!validAbsolute(p)) return l.fail("{s}:{d}: storage.shared_scratch takes absolute paths without a trailing slash", .{ src.path, f.line });
                        l.s.shared_scratch = .{ .value = v, .from = ff };
                    } else return l.fail("{s}:{d}: unknown key storage.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "closure")) {
                const sub = try l.table(src, e, "closure");
                for (sub.entries.items) |*f| {
                    const ff = try l.where(src, f.line, profile);
                    if (std.mem.eql(u8, f.key, "format")) {
                        const v = try l.string(src, f, "closure.format");
                        const parsed = parseClosureFormat(v) orelse
                            return l.fail("{s}:{d}: closure.format is tar.zst, tar.gz or tar", .{ src.path, f.line });
                        l.s.closure_format = .{ .value = parsed, .from = ff };
                    } else if (std.mem.eql(u8, f.key, "import_mode")) {
                        const v = try l.string(src, f, "closure.import_mode");
                        const parsed = std.meta.stringToEnum(ClosureMode, v) orelse
                            return l.fail("{s}:{d}: closure.import_mode is auto, rewrite or rebuild", .{ src.path, f.line });
                        l.s.closure_import_mode = .{ .value = parsed, .from = ff };
                    } else if (std.mem.eql(u8, f.key, "include_sources")) {
                        l.s.closure_include_sources = .{ .value = try l.boolean(src, f, "closure.include_sources"), .from = ff };
                    } else if (std.mem.eql(u8, f.key, "include_logs")) {
                        l.s.closure_include_logs = .{ .value = try l.boolean(src, f, "closure.include_logs"), .from = ff };
                    } else if (std.mem.eql(u8, f.key, "restricted_packages")) {
                        if (src.layer != .site or profile != null)
                            return l.fail("{s}:{d}: closure.restricted_packages is a site setting; a user file or a profile cannot change it", .{ src.path, f.line });
                        const v = try l.stringList(src, f, "closure.restricted_packages");
                        for (v) |name| if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t\n\r\x00/") != null)
                            return l.fail("{s}:{d}: closure.restricted_packages takes software names", .{ src.path, f.line });
                        l.s.closure_restricted_packages = .{ .value = v, .from = try l.where(src, f.line, null) };
                    } else if (std.mem.eql(u8, f.key, "restricted_sources")) {
                        if (src.layer != .site or profile != null)
                            return l.fail("{s}:{d}: closure.restricted_sources is a site setting; a user file or a profile cannot change it", .{ src.path, f.line });
                        const v = try l.stringList(src, f, "closure.restricted_sources");
                        for (v) |pat| if (pat.len == 0 or std.mem.indexOfAny(u8, pat, "\n\r\x00") != null)
                            return l.fail("{s}:{d}: closure.restricted_sources takes non-empty patterns", .{ src.path, f.line });
                        l.s.closure_restricted_sources = .{ .value = v, .from = try l.where(src, f.line, null) };
                    } else if (std.mem.eql(u8, f.key, "allowed_signers")) {
                        if (src.layer != .site or profile != null)
                            return l.fail("{s}:{d}: closure.allowed_signers is a site setting; a user file or a profile cannot change it", .{ src.path, f.line });
                        const v = try l.string(src, f, "closure.allowed_signers");
                        if (v.len > 0 and !validHomePath(v))
                            return l.fail("{s}:{d}: closure.allowed_signers must be an absolute path or start with ~/", .{ src.path, f.line });
                        l.s.closure_allowed_signers = .{ .value = v, .from = try l.where(src, f.line, null) };
                        l.s.site_closure_signers = true;
                    } else if (std.mem.eql(u8, f.key, "ledger_pubkeys")) {
                        if (src.layer != .site or profile != null)
                            return l.fail("{s}:{d}: closure.ledger_pubkeys is a site setting; a user file or a profile cannot change it", .{ src.path, f.line });
                        const v = try l.string(src, f, "closure.ledger_pubkeys");
                        if (v.len > 0 and !validHomePath(v))
                            return l.fail("{s}:{d}: closure.ledger_pubkeys must be an absolute path or start with ~/", .{ src.path, f.line });
                        l.s.closure_ledger_pubkeys = .{ .value = v, .from = try l.where(src, f.line, null) };
                        l.s.site_closure_ledger = true;
                    } else return l.fail("{s}:{d}: unknown key closure.{s}", .{ src.path, f.line, f.key });
                }
            } else if (std.mem.eql(u8, k, "default_profile") or std.mem.eql(u8, k, "profile")) {
                if (profile != null) return l.fail("{s}:{d}: {s} cannot be set inside a profile", .{ src.path, e.line, k });
            } else return l.fail("{s}:{d}: unknown key {s}", .{ src.path, e.line, k });
        }
    }
};

fn profileTable(t: *const toml.Table, name: []const u8) ?*const toml.Table {
    const profiles = t.get("profile") orelse return null;
    const pt = switch (profiles.value) {
        .table => |x| x,
        else => return null,
    };
    const e = pt.get(name) orelse return null;
    return switch (e.value) {
        .table => |x| x,
        else => null,
    };
}

/// Profile names a file defines.
pub fn profileNames(a: Allocator, t: *const toml.Table) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const profiles = t.get("profile") orelse return out.items;
    switch (profiles.value) {
        .table => |pt| for (pt.entries.items) |e| try out.append(a, e.key),
        else => {},
    }
    return out.items;
}

fn defaultProfile(l: *Loader, src: Source, t: *const toml.Table) Error!?[]const u8 {
    const e = t.get("default_profile") orelse return null;
    return try l.string(src, e, "default_profile");
}

/// The configuration in `sources` (site first, then user), with `env` and
/// `cli` on top.
pub fn load(
    a: Allocator,
    sources: []const Source,
    env: *const std.process.Environ.Map,
    cli: Overrides,
    diag: *Diagnostic,
) Error!Settings {
    var s: Settings = .{};
    var l: Loader = .{ .a = a, .s = &s, .diag = diag };
    var tables: std.ArrayList(*toml.Table) = .empty;
    for (sources) |src| {
        var td: toml.Diagnostic = .{};
        const t = toml.parse(a, src.text, &td) catch |e| switch (e) {
            error.Invalid => return l.fail("{s}:{d}: {s}", .{ src.path, td.line, td.message }),
            error.OutOfMemory => return error.OutOfMemory,
        };
        try tables.append(a, t);
    }

    // The profile: an option, then EB_LOCAL_PROFILE, then the last default_profile.
    // Every default_profile is checked for type even when overridden.
    var file_default: ?[]const u8 = null;
    for (sources, tables.items) |src, t| {
        if (try defaultProfile(&l, src, t)) |p| file_default = p;
    }
    const cli_profile = if (cli.profile) |p| (if (p.len == 0) null else p) else null;
    var profile: ?[]const u8 = cli_profile orelse env.get("EB_LOCAL_PROFILE") orelse file_default;
    if (profile) |p| {
        if (p.len == 0) profile = null;
    }

    // Every profile is checked, selected or not, so a mistake in one shows
    // the first time the file is read rather than the first time it is used.
    for (sources, tables.items) |src, t| {
        if (t.get("profile")) |pe| {
            const pt = try l.table(src, pe, "profile");
            for (pt.entries.items) |*e| {
                const body = try l.table(src, e, "a profile");
                var scratch: Settings = .{};
                var check: Loader = .{ .a = a, .s = &scratch, .diag = diag };
                try check.apply(src, body, e.key);
            }
        }
    }

    var found = profile == null;
    for (sources, tables.items) |src, t| {
        try l.apply(src, t, null);
        if (profile) |p| if (profileTable(t, p)) |pt| {
            found = true;
            try l.apply(src, pt, p);
        };
    }
    if (!found) {
        var names: std.ArrayList([]const u8) = .empty;
        for (tables.items) |t| try names.appendSlice(a, try profileNames(a, t));
        return l.fail("no profile '{s}' (defined: {s})", .{ profile.?, if (names.items.len == 0) "none" else try std.mem.join(a, ", ", names.items) });
    }
    s.profile = profile;

    // Every scalar key has an EB_LOCAL_* form; storage has none.
    if (env.get("EB_LOCAL_PREFIX")) |v| if (v.len > 0) {
        s.prefix = .{ .value = v, .from = "environment EB_LOCAL_PREFIX" };
    };
    if (env.get("EB_LOCAL_PROJECT")) |v| if (v.len > 0) {
        s.project = .{ .value = v, .from = "environment EB_LOCAL_PROJECT" };
    };
    inline for (.{
        .{ "EB_LOCAL_STACK_MODULE", "stack_module" },
        .{ "EB_LOCAL_STACK_EXTEND", "extend_module" },
        .{ "EB_LOCAL_DEV_BUILDENV", "dev_buildenv" },
    }) |pair| {
        if (env.get(pair[0])) |v| if (v.len > 0) {
            if (!validModule(v)) return l.fail("{s}: '{s}' is not a module name", .{ pair[0], v });
            @field(s, pair[1]) = .{ .value = v, .from = "environment " ++ pair[0] };
        };
    }
    inline for (families, 0..) |f, i| {
        if (env.get(f.env)) |v| if (v.len > 0) {
            const none = std.mem.eql(u8, v, no_buildenv);
            if (!none and !validModule(v)) return l.fail("{s}: '{s}' is not a module name", .{ f.env, v });
            s.buildenv_for[i] = .{ .value = if (none) "" else v, .from = "environment " ++ f.env };
        };
    }
    // An empty variable is ignored, as in 1.x, except by the settings an empty
    // value means something to (no modules, no hint, nimvault's own program
    // and vault): it empties those, so the lines config --env writes carry a
    // value a profile cleared.
    if (env.get("EB_LOCAL_DEV_MODULES")) |v| {
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, v, " \t");
        while (it.next()) |m| {
            if (!validModule(m)) return l.fail("EB_LOCAL_DEV_MODULES: '{s}' is not a module name", .{m});
            try out.append(a, m);
        }
        s.dev_modules = .{ .value = out.items, .from = "environment EB_LOCAL_DEV_MODULES" };
    }
    if (env.get("EB_LOCAL_DEV_STATIC")) |v| if (v.len > 0) {
        const mode = staticlink.parseMode(v) orelse return l.fail("EB_LOCAL_DEV_STATIC is off, exec, pie or musl", .{});
        s.dev_static = .{ .value = mode, .from = "environment EB_LOCAL_DEV_STATIC" };
    };
    if (env.get("EB_LOCAL_DEV_ZIG")) |v| if (v.len > 0 and !s.site_dev_zig) {
        if (!validAbsolute(v)) return l.fail("EB_LOCAL_DEV_ZIG must be an absolute path", .{});
        s.dev_zig = .{ .value = v, .from = "environment EB_LOCAL_DEV_ZIG" };
    };
    if (env.get("EB_LOCAL_BUILD_ALLOCATION_HINT")) |v| {
        if (!safeEvalText(v)) return l.fail("EB_LOCAL_BUILD_ALLOCATION_HINT contains a character that would change an eval line", .{});
        s.allocation_hint = .{ .value = v, .from = "environment EB_LOCAL_BUILD_ALLOCATION_HINT" };
    }
    // EB_LOCAL_TRASH is the 1.x name.
    inline for (.{ "EB_LOCAL_TRASH", "EB_LOCAL_CLEAN_TRASH" }) |name| {
        if (env.get(name)) |v| if (v.len > 0) {
            const t = std.meta.stringToEnum(Trash, v) orelse return l.fail("{s} is auto, rtrash or none", .{name});
            s.trash = .{ .value = t, .from = "environment " ++ name };
        };
    }
    if (env.get("EB_LOCAL_ENV_SHADOWS")) |v| if (v.len > 0) {
        const sh = std.meta.stringToEnum(Shadows, v) orelse return l.fail("EB_LOCAL_ENV_SHADOWS is ignore, warn or fail", .{});
        const keep = if (s.site_shadows) |floor| @backingInt(sh) >= @backingInt(floor) else true;
        if (keep) s.env_shadows = .{ .value = sh, .from = "environment EB_LOCAL_ENV_SHADOWS" };
    };
    // An empty EB_LOCAL_FORWARDERS_NAMES empties the list, as an empty
    // EB_LOCAL_DEV_MODULES empties its own.
    if (env.get("EB_LOCAL_FORWARDERS_NAMES")) |v| {
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, v, " \t");
        while (it.next()) |n| {
            if (!validForwardEntry(n)) return l.fail("EB_LOCAL_FORWARDERS_NAMES: '{s}' is not NAME, NAME/VERSION-PREFIX or NAME/VERSION", .{n});
            try out.append(a, n);
        }
        // The environment is the operator's override of the site file, including
        // an empty list. A user config file still cannot replace the site list.
        s.forwarders_names = .{ .value = out.items, .from = "environment EB_LOCAL_FORWARDERS_NAMES" };
    }
    if (env.get("EB_LOCAL_FORWARDERS_MISSING")) |v| if (v.len > 0) {
        const m = std.meta.stringToEnum(ForwardMissing, v) orelse return l.fail("EB_LOCAL_FORWARDERS_MISSING is ignore, warn or fail", .{});
        s.forwarders_missing = .{ .value = m, .from = "environment EB_LOCAL_FORWARDERS_MISSING" };
    };
    if (env.get("EB_LOCAL_FORWARDERS_HOOK")) |v| if (v.len > 0) {
        const h = std.meta.stringToEnum(ForwardHook, v) orelse return l.fail("EB_LOCAL_FORWARDERS_HOOK is off or env", .{});
        if (!(s.site_forward_hook == .off and h == .env)) s.forwarders_hook = .{ .value = h, .from = "environment EB_LOCAL_FORWARDERS_HOOK" };
    };
    if (env.get("EB_LOCAL_CLEAN_LOGS_OLDER_THAN_DAYS")) |v| if (v.len > 0) {
        const n = std.fmt.parseInt(u32, v, 10) catch return l.fail("EB_LOCAL_CLEAN_LOGS_OLDER_THAN_DAYS must be a number of days", .{});
        if (n > 99999) return l.fail("EB_LOCAL_CLEAN_LOGS_OLDER_THAN_DAYS is out of range", .{});
        s.logs_older_than_days = .{ .value = n, .from = "environment EB_LOCAL_CLEAN_LOGS_OLDER_THAN_DAYS" };
    };

    if (env.get("EB_LOCAL_TOOLS_EB_STAGED_REBUILD")) |v| if (!s.site_staged_rebuild) {
        if (v.len > 0 and !validAbsolute(v)) return l.fail("EB_LOCAL_TOOLS_EB_STAGED_REBUILD must be an absolute path", .{});
        s.tools_eb_staged_rebuild = .{ .value = v, .from = "environment EB_LOCAL_TOOLS_EB_STAGED_REBUILD" };
    };
    if (env.get("EB_LOCAL_NIMVAULT_PROGRAM")) |v| if (!s.site_nimvault_program) {
        if (v.len > 0 and !validAbsolute(v)) return l.fail("EB_LOCAL_NIMVAULT_PROGRAM must be an absolute path", .{});
        s.nimvault_program = .{ .value = v, .from = "environment EB_LOCAL_NIMVAULT_PROGRAM" };
    };
    if (env.get("EB_LOCAL_NIMVAULT_VAULT")) |v| if (!s.site_nimvault_vault) {
        if (v.len > 0 and !validHomePath(v)) return l.fail("EB_LOCAL_NIMVAULT_VAULT must be an absolute path or start with ~/", .{});
        s.nimvault_vault = .{ .value = v, .from = "environment EB_LOCAL_NIMVAULT_VAULT" };
    };
    // EB_LOCAL_SECRET_NAME=SOURCE adds or replaces the secret NAME, in name
    // order so the result does not depend on the order of the environment.
    {
        var names: std.ArrayList([]const u8) = .empty;
        for (env.keys()) |k| if (std.mem.startsWith(u8, k, secret_env_prefix)) try names.append(a, k);
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        for (names.items) |k| {
            const name = k[secret_env_prefix.len..];
            const v = env.get(k).?;
            if (v.len == 0) continue;
            if (!validSecretName(name)) return l.fail("{s}: {s} is not a variable name a secret may set", .{ k, name });
            switch (checkSecretSource(v)) {
                .ok => {},
                .unknown => return l.fail("{s}: a source is env:VAR, file:PATH or nimvault:ENTRY; a value is never written in a variable", .{k}),
                .refused => |why| return l.fail("{s}: {s}", .{ k, why }),
            }
            for (s.secrets.items, 0..) |old, i| if (std.mem.eql(u8, old.name, name)) {
                _ = s.secrets.orderedRemove(i);
                break;
            };
            try s.secrets.append(a, .{ .name = name, .source = v, .from = try std.fmt.allocPrint(a, "environment {s}", .{k}) });
        }
    }
    // EB_LOCAL_BUILD_SECRETS="NAME ..." names the secrets a build gets;
    // empty, it names none.
    if (env.get("EB_LOCAL_BUILD_SECRETS")) |v| {
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, v, " \t");
        while (it.next()) |name| {
            if (!validSecretName(name)) return l.fail("EB_LOCAL_BUILD_SECRETS: {s} is not a variable name a secret may set", .{name});
            try names.append(a, name);
        }
        if (s.site_build_secrets) {
            const site = s.build_secrets.value orelse &.{};
            if (namesIn(site, names.items)) s.build_secrets = .{ .value = names.items, .from = "environment EB_LOCAL_BUILD_SECRETS" };
        } else s.build_secrets = .{ .value = names.items, .from = "environment EB_LOCAL_BUILD_SECRETS" };
    }
    if (env.get("EB_LOCAL_BUILD_CLEAR_FOREIGN_PREFIXES")) |v| if (v.len > 0) {
        const on = std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
        const off = std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false");
        if (!on and !off) return l.fail("EB_LOCAL_BUILD_CLEAR_FOREIGN_PREFIXES is true or false", .{});
        if (!(s.site_clear_foreign and !on)) s.clear_foreign_prefixes = .{ .value = on, .from = "environment EB_LOCAL_BUILD_CLEAR_FOREIGN_PREFIXES" };
    };
    if (env.get("EB_LOCAL_DOCTOR_CVMFS_PARALLEL")) |v| if (v.len > 0) {
        const n = std.fmt.parseInt(u8, v, 10) catch return l.fail("EB_LOCAL_DOCTOR_CVMFS_PARALLEL is an integer from 0 to 8", .{});
        if (n > 8) return l.fail("EB_LOCAL_DOCTOR_CVMFS_PARALLEL is an integer from 0 to 8", .{});
        s.cvmfs_parallel = .{ .value = n, .from = "environment EB_LOCAL_DOCTOR_CVMFS_PARALLEL" };
    };
    if (env.get("EB_LOCAL_CLOSURE_FORMAT")) |v| if (v.len > 0) {
        const parsed = parseClosureFormat(v) orelse return l.fail("EB_LOCAL_CLOSURE_FORMAT is tar.zst, tar.gz or tar", .{});
        s.closure_format = .{ .value = parsed, .from = "environment EB_LOCAL_CLOSURE_FORMAT" };
    };
    if (env.get("EB_LOCAL_CLOSURE_IMPORT_MODE")) |v| if (v.len > 0) {
        const parsed = std.meta.stringToEnum(ClosureMode, v) orelse return l.fail("EB_LOCAL_CLOSURE_IMPORT_MODE is auto, rewrite or rebuild", .{});
        s.closure_import_mode = .{ .value = parsed, .from = "environment EB_LOCAL_CLOSURE_IMPORT_MODE" };
    };
    if (env.get("EB_LOCAL_CLOSURE_ALLOWED_SIGNERS")) |v| if (!s.site_closure_signers) {
        if (v.len > 0 and !validHomePath(v)) return l.fail("EB_LOCAL_CLOSURE_ALLOWED_SIGNERS must be an absolute path or start with ~/", .{});
        if (v.len == 0) return l.fail("EB_LOCAL_CLOSURE_ALLOWED_SIGNERS cannot clear a trust root; set it in the site file", .{});
        s.closure_allowed_signers = .{ .value = v, .from = "environment EB_LOCAL_CLOSURE_ALLOWED_SIGNERS" };
    };
    if (env.get("EB_LOCAL_CLOSURE_LEDGER_PUBKEYS")) |v| if (!s.site_closure_ledger) {
        if (v.len > 0 and !validHomePath(v)) return l.fail("EB_LOCAL_CLOSURE_LEDGER_PUBKEYS must be an absolute path or start with ~/", .{});
        if (v.len == 0) return l.fail("EB_LOCAL_CLOSURE_LEDGER_PUBKEYS cannot clear a trust root; set it in the site file", .{});
        s.closure_ledger_pubkeys = .{ .value = v, .from = "environment EB_LOCAL_CLOSURE_LEDGER_PUBKEYS" };
    };
    // A present empty value clears an [eessi] setting. `config --env` exports
    // that empty value so a profile's clear survives where the files are
    // still read and no profile is selected. Unset leaves the file value.
    // A non-empty value does too: env and dev print the file value over it.
    for (s.eessi.items) |*item| {
        const v = env.get(item.name) orelse continue;
        if (v.len != 0) continue;
        item.value = v;
        item.from = try std.fmt.allocPrint(a, "environment {s}", .{item.name});
    }
    if (s.build_secrets.value) |names| for (names) |name| {
        for (s.secrets.items) |sec| {
            if (std.mem.eql(u8, sec.name, name)) break;
        } else return l.fail("build.secrets [{s}] names {s}, but no secret {s} is defined: add it to [secrets], or set " ++
            secret_env_prefix ++ "{s}=SOURCE", .{ s.build_secrets.from, name, name, name });
    };

    if (cli.prefix) |v| if (v.len > 0) {
        if (!safeEvalText(v)) return l.fail("prefix contains a character that would change an eval line", .{});
        s.prefix = .{ .value = v, .from = "option" };
    };
    if (cli.project) |v| if (v.len > 0) {
        if (!safeEvalText(v)) return l.fail("project contains a character that would change an eval line", .{});
        s.project = .{ .value = v, .from = "option --project" };
    };
    if (cli.buildenv) |v| {
        if (!validModule(v)) return l.fail("--buildenv: '{s}' is not a module name", .{v});
        s.dev_buildenv = .{ .value = v, .from = "option --buildenv" };
    }
    if (cli.static_mode) |v| {
        const mode = staticlink.parseMode(v) orelse return l.fail("--static takes exec, pie or musl", .{});
        s.dev_static = .{ .value = mode, .from = "option --static" };
    }
    return s;
}

/// The 1.x site file: `key = value` lines, parsed, never sourced. Kept so a
/// site's existing eb-local.conf keeps working. Each setting becomes a
/// dotted TOML key on the line it is on, so that `eb-local config` and the
/// errors name that line.
pub fn legacyToToml(a: Allocator, text: []const u8, diag: *Diagnostic) Error![]const u8 {
    if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) {
        diag.message = try std.fmt.allocPrint(a, "line 1: the file starts with a UTF-8 BOM", .{});
        return error.Invalid;
    }
    const tables = [_][]const u8{ "storage", "stack", "build", "dev", "clean" };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| {
        n += 1;
        if (n > 1) try out.append(a, '\n');
        if (std.mem.indexOfScalar(u8, raw, 0) != null) {
            diag.message = try std.fmt.allocPrint(a, "line {d}: the file holds a NUL byte", .{n});
            return error.Invalid;
        }
        if (!std.unicode.utf8ValidateSlice(raw)) {
            diag.message = try std.fmt.allocPrint(a, "line {d}: the file is not UTF-8", .{n});
            return error.Invalid;
        }
        const no_comment = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
        const line = std.mem.trim(u8, no_comment, " \t\r");
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            diag.message = try std.fmt.allocPrint(a, "line {d}: cannot read the line '{s}'", .{ n, line });
            return error.Invalid;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        // (table index, TOML key) for each 1.x setting.
        const Map = struct { k: []const u8, t: usize, name: []const u8, list: bool = false };
        const map = [_]Map{
            .{ .k = "node_local_root", .t = 0, .name = "node_local_root" },
            .{ .k = "node_local_mount", .t = 0, .name = "node_local_mount" },
            .{ .k = "node_local_fstype", .t = 0, .name = "node_local_fstype" },
            .{ .k = "shared_scratch", .t = 0, .name = "shared_scratch", .list = true },
            .{ .k = "stack_module", .t = 1, .name = "module" },
            .{ .k = "extend_module", .t = 1, .name = "extend" },
            .{ .k = "allocation_hint", .t = 2, .name = "allocation_hint" },
            .{ .k = "dev_buildenv", .t = 3, .name = "buildenv" },
            .{ .k = "trash", .t = 4, .name = "trash" },
        };
        const m = for (map) |m| {
            if (std.mem.eql(u8, m.k, key)) break m;
        } else {
            diag.message = try std.fmt.allocPrint(a, "line {d}: unknown setting '{s}'", .{ n, key });
            return error.Invalid;
        };
        try out.print(a, "{s}.{s} = ", .{ tables[m.t], m.name });
        if (m.list) {
            try out.append(a, '[');
            var it = std.mem.tokenizeAny(u8, value, " \t");
            var first = true;
            while (it.next()) |p| {
                if (!first) try out.appendSlice(a, ", ");
                first = false;
                try appendQuoted(a, &out, p);
            }
            try out.append(a, ']');
        } else {
            try appendQuoted(a, &out, value);
        }
    }
    try out.append(a, '\n');
    return out.toOwnedSlice(a);
}

fn appendQuoted(a: Allocator, buf: *std.ArrayList(u8), v: []const u8) Allocator.Error!void {
    try buf.append(a, '"');
    for (v) |c| {
        if (c == '"' or c == '\\') try buf.append(a, '\\');
        try buf.append(a, c);
    }
    try buf.append(a, '"');
}

// ---- tests ----------------------------------------------------------------

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,

    fn init() Fixture {
        return .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .env = std.process.Environ.Map.init(std.testing.allocator) };
    }
    fn deinit(t: *Fixture) void {
        t.env.deinit();
        t.arena.deinit();
    }
    fn load(t: *Fixture, sources: []const Source, cli: Overrides) !Settings {
        var d: Diagnostic = .{};
        return config_load(t.arena.allocator(), sources, &t.env, cli, &d) catch |e| {
            std.debug.print("{s}\n", .{d.message});
            return e;
        };
    }
    fn refuse(t: *Fixture, sources: []const Source, needle: []const u8) !void {
        var d: Diagnostic = .{};
        try std.testing.expectError(error.Invalid, config_load(t.arena.allocator(), sources, &t.env, .{}, &d));
        if (std.mem.indexOf(u8, d.message, needle) == null) {
            std.debug.print("message '{s}' lacks '{s}'\n", .{ d.message, needle });
            return error.TestUnexpectedResult;
        }
    }
};
const config_load = load;

const site_text =
    \\[storage]
    \\node_local_root = "/local"
    \\shared_scratch = ["/scratch", "/work"]
    \\[stack]
    \\module = "EESSI/2026.06"
    \\[profile.gpu]
    \\dev.modules = ["CUDA/13.3.0"]
    \\build.allocation_hint = "salloc -p gpu"
;
const user_text =
    \\default_profile = "mine"
    \\[profile.mine]
    \\prefix = "/home/u/eessi"
    \\dev.modules = ["FFTW/3.3.10-GCC-15.2.0"]
    \\[profile.group]
    \\project = "/path/to/project/eessi"
    \\[profile.group.secrets]
    \\LM_LICENSE_FILE = "nimvault:licences/flexlm"
    \\[secrets]
    \\SOURCE_TOKEN = "env:MY_TOKEN"
;

test "layers, profiles and where each value came from" {
    var t = Fixture.init();
    defer t.deinit();
    const sources = [_]Source{
        .{ .path = "/etc/eb-local/config.toml", .text = site_text, .layer = .site },
        .{ .path = "/home/u/.config/eb-local/config.toml", .text = user_text, .layer = .user },
    };
    const s = try t.load(&sources, .{});
    try std.testing.expectEqualStrings("mine", s.profile.?);
    try std.testing.expectEqualStrings("/home/u/eessi", s.prefix.value);
    try std.testing.expectEqualStrings("user profile mine, /home/u/.config/eb-local/config.toml:3", s.prefix.from);
    try std.testing.expectEqualStrings("FFTW/3.3.10-GCC-15.2.0", s.dev_modules.value[0]);
    try std.testing.expectEqualStrings("/local", s.node_local_root.value);
    try std.testing.expectEqual(@as(usize, 1), s.secrets.items.len);
    try std.testing.expectEqualStrings("SOURCE_TOKEN", s.secrets.items[0].name);

    const g = try t.load(&sources, .{ .profile = "group" });
    try std.testing.expectEqualStrings("/path/to/project/eessi", g.project.value.?);
    try std.testing.expectEqual(@as(usize, 2), g.secrets.items.len);

    const gpu = try t.load(&sources, .{ .profile = "gpu" });
    try std.testing.expectEqualStrings("CUDA/13.3.0", gpu.dev_modules.value[0]);
    try std.testing.expectEqualStrings("salloc -p gpu", gpu.allocation_hint.value);
}

test "the environment overrides files and options override the environment" {
    var t = Fixture.init();
    defer t.deinit();
    const sources = [_]Source{.{ .path = "u.toml", .text = user_text, .layer = .user }};
    try t.env.put("EB_LOCAL_PREFIX", "/env/prefix");
    try t.env.put("EB_LOCAL_DEV_MODULES", "GSL/2.8-GCC-15.2.0 CMake/3.31.11-GCCcore-15.2.0");
    try t.env.put("EB_LOCAL_TRASH", "none");
    var s = try t.load(&sources, .{});
    try std.testing.expectEqualStrings("/env/prefix", s.prefix.value);
    try std.testing.expectEqualStrings("environment EB_LOCAL_PREFIX", s.prefix.from);
    try std.testing.expectEqual(@as(usize, 2), s.dev_modules.value.len);
    try std.testing.expectEqual(Trash.none, s.trash.value);
    s = try t.load(&sources, .{ .prefix = "/opt/prefix", .buildenv = "buildenv/mine" });
    try std.testing.expectEqualStrings("/opt/prefix", s.prefix.value);
    try std.testing.expectEqualStrings("buildenv/mine", s.dev_buildenv.value);
    try t.env.put("EB_LOCAL_PROFILE", "group");
    s = try t.load(&sources, .{});
    try std.testing.expectEqualStrings("group", s.profile.?);
}

test "an empty variable empties a setting that may be empty and is ignored by one that may not" {
    var t = Fixture.init();
    defer t.deinit();
    const sources = [_]Source{
        .{ .path = "/etc/eb-local/config.toml", .text = site_text, .layer = .site },
        .{ .path = "u.toml", .text = "[nimvault]\nprogram = \"/opt/nimvault/bin/nimvault\"\nvault = \"~/vault\"\n[tools]\neb_staged_rebuild = \"/opt/esr/bin/eb-staged-rebuild\"\n", .layer = .user },
    };
    for ([_][]const u8{
        "EB_LOCAL_DEV_MODULES",    "EB_LOCAL_BUILD_ALLOCATION_HINT",   "EB_LOCAL_NIMVAULT_PROGRAM",
        "EB_LOCAL_NIMVAULT_VAULT", "EB_LOCAL_PREFIX",                  "EB_LOCAL_STACK_MODULE",
        "EB_LOCAL_CLEAN_TRASH",    "EB_LOCAL_TOOLS_EB_STAGED_REBUILD",
    }) |name| try t.env.put(name, "");
    const s = try t.load(&sources, .{ .profile = "gpu" });
    try std.testing.expectEqual(@as(usize, 0), s.dev_modules.value.len);
    try std.testing.expectEqualStrings("environment EB_LOCAL_DEV_MODULES", s.dev_modules.from);
    try std.testing.expectEqualStrings("", s.allocation_hint.value);
    try std.testing.expectEqualStrings("environment EB_LOCAL_BUILD_ALLOCATION_HINT", s.allocation_hint.from);
    try std.testing.expectEqualStrings("", s.nimvault_program.value);
    try std.testing.expectEqualStrings("", s.nimvault_vault.value);
    try std.testing.expectEqualStrings("", s.tools_eb_staged_rebuild.value);
    try std.testing.expectEqualStrings("~/eessi", s.prefix.value);
    try std.testing.expectEqualStrings("EESSI/2026.06", s.stack_module.value);
    try std.testing.expectEqual(Trash.auto, s.trash.value);
}

test "tools.eb_staged_rebuild is an absolute path, layered and set by the environment" {
    var t = Fixture.init();
    defer t.deinit();
    const bare = try t.load(&.{}, .{});
    try std.testing.expectEqualStrings("", bare.tools_eb_staged_rebuild.value);
    const user = [_]Source{.{ .path = "u.toml", .text = "[tools]\neb_staged_rebuild = \"/opt/esr/bin/eb-staged-rebuild\"\n", .layer = .user }};
    var s = try t.load(&user, .{});
    try std.testing.expectEqualStrings("/opt/esr/bin/eb-staged-rebuild", s.tools_eb_staged_rebuild.value);
    try std.testing.expectEqualStrings("user u.toml:2", s.tools_eb_staged_rebuild.from);
    try t.env.put("EB_LOCAL_TOOLS_EB_STAGED_REBUILD", "/usr/local/bin/eb-staged-rebuild");
    s = try t.load(&user, .{});
    try std.testing.expectEqualStrings("/usr/local/bin/eb-staged-rebuild", s.tools_eb_staged_rebuild.value);
    try std.testing.expectEqualStrings("environment EB_LOCAL_TOOLS_EB_STAGED_REBUILD", s.tools_eb_staged_rebuild.from);
    try t.env.put("EB_LOCAL_TOOLS_EB_STAGED_REBUILD", "relative/tool");
    var d: Diagnostic = .{};
    try std.testing.expectError(error.Invalid, config_load(t.arena.allocator(), &user, &t.env, .{}, &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message, "EB_LOCAL_TOOLS_EB_STAGED_REBUILD must be an absolute path") != null);
    try t.env.put("EB_LOCAL_TOOLS_EB_STAGED_REBUILD", "");
    try t.refuse(&.{.{ .path = "u.toml", .text = "[tools]\neb_staged_rebuild = \"eb-staged-rebuild\"\n", .layer = .user }}, "u.toml:2: tools.eb_staged_rebuild must be an absolute path");
    try t.refuse(&.{.{ .path = "u.toml", .text = "[tools]\nother = 1\n", .layer = .user }}, "unknown key tools.other");
}

test "refusals" {
    var t = Fixture.init();
    defer t.deinit();
    const r = struct {
        fn one(tt: *Fixture, text: []const u8, layer: Layer, needle: []const u8) !void {
            try tt.refuse(&.{.{ .path = "c.toml", .text = text, .layer = layer }}, needle);
        }
    };
    try r.one(&t, "[storage]\nnode_local_root = \"/x\"\n", .user, "site setting");
    try r.one(&t, "[profile.p.storage]\nnode_local_root = \"/x\"\n", .site, "site setting");
    try r.one(&t, "[profile.unused]\ncolour = 1\n", .user, "unknown key colour");
    try r.one(&t, "[secrets]\nTOKEN = \"hunter2\"\n", .user, "never written");
    try r.one(&t, "[secrets]\nLD_PRELOAD = \"env:X\"\n", .user, "not a variable name");
    try r.one(&t, "[secrets]\nPATH = \"env:X\"\n", .user, "not a variable name");
    try r.one(&t, "[secrets]\nSHELLOPTS = \"env:X\"\n", .user, "not a variable name");
    try r.one(&t, "[secrets]\nBASHOPTS = \"env:X\"\n", .user, "not a variable name");
    try r.one(&t, "[secrets]\nT = \"file:relative\"\n", .user, "c.toml:2: secret T: file: takes an absolute path or one starting ~/");
    try r.one(&t, "[secrets]\nT = \"env:1X\"\n", .user, "c.toml:2: secret T: env: takes a variable name");
    try r.one(&t, "[secrets]\nT = \"env:\"\n", .user, "c.toml:2: secret T: env: takes a variable name");
    try r.one(&t, "[secrets]\nT = \"nimvault:\"\n", .user, "c.toml:2: secret T: nimvault: takes an entry");
    try r.one(&t, "[secrets]\nT = \"nimvault:--recipient\"\n", .user, "c.toml:2: secret T: a nimvault entry may not start with -");
    try r.one(&t, "[secrets]\nT = \"nimvault:a\\nb\"\n", .user, "c.toml:2: secret T: a source may not hold a line break or NUL");
    try r.one(&t, "[stack]\nmodule = \"EESSI;rm -rf ~\"\n", .user, "not a module name");
    try r.one(&t, "[dev]\nmodules = [\"$(id)\"]\n", .user, "not a module name");
    try r.one(&t, "[dev]\nmodules = \"GSL\"\n", .user, "array of strings");
    try r.one(&t, "[clean]\ntrash = \"bin\"\n", .user, "auto, rtrash or none");
    try r.one(&t, "[clean]\nlogs_older_than_days = -1\n", .user, "out of range");
    try r.one(&t, "colour = \"blue\"\n", .user, "unknown key colour");
    try r.one(&t, "[stack]\nmodule = 1\n", .user, "must be a string");
    try r.one(&t, "default_profile = \"nope\"\n", .user, "no profile 'nope'");
    try r.one(&t, "[storage]\nnode_local_root = \"relative\"\n", .site, "absolute");
    try r.one(&t, "x = 1\nx = 2\n", .user, "c.toml:2");
    try r.one(&t, "[build]\nsecrets = \"TOKEN\"\n", .user, "build.secrets must be an array of strings");
    try r.one(&t, "[build]\nsecrets = [\"PATH\"]\n", .user, "c.toml:2: build.secrets: PATH is not a variable name a secret may set");
    try r.one(&t, "[build]\nsecrets = [\"TOKEN\"]\n", .user, "build.secrets [user c.toml:2] names TOKEN, but no secret TOKEN is defined");
    try r.one(&t, "prefix = \"\"\n", .user, "c.toml:1: prefix cannot be empty");
    try r.one(&t, "project = \"\"\n", .user, "c.toml:1: project cannot be empty");
    t.env.put("EB_LOCAL_STACK_MODULE", "a b") catch unreachable;
    try r.one(&t, "", .user, "EB_LOCAL_STACK_MODULE");
}

test "a refused secret source says what is wrong with it" {
    for ([_][]const u8{ "env:MY_TOKEN", "file:/run/token", "file:~/.secrets/token", "nimvault:licences/flexlm" }) |source|
        try std.testing.expectEqual(.ok, std.meta.activeTag(checkSecretSource(source)));
    for ([_][]const u8{ "hunter2", "", "ENV:X", "vault:x" }) |source|
        try std.testing.expectEqual(.unknown, std.meta.activeTag(checkSecretSource(source)));

    var t = Fixture.init();
    defer t.deinit();
    try t.env.put("EB_LOCAL_SECRET_T", "nimvault:-x");
    try t.refuse(&.{}, "EB_LOCAL_SECRET_T: a nimvault entry may not start with -, since nimvault would read it as an option");
    try t.env.put("EB_LOCAL_SECRET_T", "file:token");
    try t.refuse(&.{}, "EB_LOCAL_SECRET_T: file: takes an absolute path or one starting ~/");
    try t.env.put("EB_LOCAL_SECRET_T", "hunter2");
    try t.refuse(&.{}, "EB_LOCAL_SECRET_T: a source is env:VAR, file:PATH or nimvault:ENTRY; a value is never written in a variable");
    try t.env.put("EB_LOCAL_SECRET_T", "env:MY_TOKEN");
    const s = try t.load(&.{}, .{});
    try std.testing.expectEqualStrings("env:MY_TOKEN", s.secrets.items[0].source);
}

test "build.secrets names the secrets a build gets" {
    var t = Fixture.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const text =
        \\[build]
        \\secrets = []
        \\[secrets]
        \\SOURCE_TOKEN = "env:MY_TOKEN"
        \\MIRROR_PASSWORD = "env:MY_MIRROR"
        \\[profile.licensed]
        \\build.secrets = ["LM_LICENSE_FILE", "SOURCE_TOKEN"]
        \\[profile.licensed.secrets]
        \\LM_LICENSE_FILE = "nimvault:licences/flexlm"
    ;
    const sources = [_]Source{.{ .path = "u.toml", .text = text, .layer = .user }};

    // With nothing setting it, a build gets every secret.
    var s = try t.load(&.{.{ .path = "u.toml", .text = user_text, .layer = .user }}, .{ .profile = "group" });
    try std.testing.expect(s.build_secrets.value == null);
    try std.testing.expectEqualStrings("default", s.build_secrets.from);
    try std.testing.expectEqual(@as(usize, 2), (try buildSecrets(a, s)).len);

    s = try t.load(&sources, .{});
    try std.testing.expectEqualStrings("user u.toml:2", s.build_secrets.from);
    try std.testing.expectEqual(@as(usize, 0), (try buildSecrets(a, s)).len);
    try std.testing.expect(!buildGets(s, "SOURCE_TOKEN"));

    s = try t.load(&sources, .{ .profile = "licensed" });
    try std.testing.expectEqualStrings("user profile licensed, u.toml:7", s.build_secrets.from);
    const got = try buildSecrets(a, s);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("SOURCE_TOKEN", got[0].name);
    try std.testing.expectEqualStrings("LM_LICENSE_FILE", got[1].name);
    try std.testing.expect(!buildGets(s, "MIRROR_PASSWORD"));

    try t.env.put("EB_LOCAL_BUILD_SECRETS", " MIRROR_PASSWORD\tSOURCE_TOKEN ");
    s = try t.load(&sources, .{ .profile = "licensed" });
    try std.testing.expectEqualStrings("environment EB_LOCAL_BUILD_SECRETS", s.build_secrets.from);
    try std.testing.expect(buildGets(s, "MIRROR_PASSWORD") and buildGets(s, "SOURCE_TOKEN") and !buildGets(s, "LM_LICENSE_FILE"));
    try t.env.put("EB_LOCAL_BUILD_SECRETS", "");
    s = try t.load(&sources, .{ .profile = "licensed" });
    try std.testing.expectEqual(@as(usize, 0), (try buildSecrets(a, s)).len);

    // Only the profile defines LM_LICENSE_FILE.
    try t.env.put("EB_LOCAL_BUILD_SECRETS", "LM_LICENSE_FILE");
    try t.refuse(&sources, "build.secrets [environment EB_LOCAL_BUILD_SECRETS] names LM_LICENSE_FILE, but no secret LM_LICENSE_FILE " ++
        "is defined: add it to [secrets], or set EB_LOCAL_SECRET_LM_LICENSE_FILE=SOURCE");
    try t.env.put("EB_LOCAL_BUILD_SECRETS", "SOURCE_TOKEN LD_PRELOAD");
    try t.refuse(&sources, "EB_LOCAL_BUILD_SECRETS: LD_PRELOAD is not a variable name a secret may set");
}

test "a build without a secret goes without the variable its env: source names" {
    var t = Fixture.init();
    defer t.deinit();
    const text =
        \\[build]
        \\secrets = ["SOURCE_TOKEN"]
        \\[secrets]
        \\SOURCE_TOKEN = "env:MY_TOKEN"
        \\MIRROR_PASSWORD = "env:MY_MIRROR"
        \\LM_LICENSE_FILE = "nimvault:licences/flexlm"
        \\SEARCH_PATH = "env:PATH"
    ;
    const sources = [_]Source{.{ .path = "u.toml", .text = text, .layer = .user }};
    const withheld = struct {
        fn all(tt: *Fixture, from: []const Source) ![]const u8 {
            const s = try tt.load(from, .{});
            var out: std.ArrayList(u8) = .empty;
            for (s.secrets.items) |sec| if (withheldSource(s, sec)) |name| try out.print(tt.arena.allocator(), "{s} ", .{name});
            return out.items;
        }
    };
    try std.testing.expectEqualStrings("MY_MIRROR ", try withheld.all(&t, &sources));
    try t.env.put("EB_LOCAL_BUILD_SECRETS", "MIRROR_PASSWORD");
    try std.testing.expectEqualStrings("MY_TOKEN ", try withheld.all(&t, &sources));
    try t.env.put("EB_LOCAL_BUILD_SECRETS", "");
    try std.testing.expectEqualStrings("MY_TOKEN MY_MIRROR ", try withheld.all(&t, &sources));
}

test "storage.node_local_mount" {
    var t = Fixture.init();
    defer t.deinit();
    var s = try t.load(&.{}, .{});
    try std.testing.expectEqualStrings("%u.%j", s.node_local_mount.value);
    try std.testing.expectEqualStrings("default", s.node_local_mount.from);
    s = try t.load(&.{.{ .path = "site.toml", .text = "[storage]\nnode_local_mount = \"job-%j\"\n", .layer = .site }}, .{});
    try std.testing.expectEqualStrings("job-%j", s.node_local_mount.value);
    try std.testing.expectEqualStrings("site site.toml:2", s.node_local_mount.from);
    for ([_][]const u8{ "%u", "../%j", "%u/%j", "%j;id" }) |bad| {
        const text = try std.fmt.allocPrint(t.arena.allocator(), "[storage]\nnode_local_mount = \"{s}\"\n", .{bad});
        try t.refuse(&.{.{ .path = "c.toml", .text = text, .layer = .site }}, "storage.node_local_mount must be one file name");
    }
    try t.refuse(&.{.{ .path = "c.toml", .text = "[storage]\nnode_local_mount = \"%j\"\n", .layer = .user }}, "site setting");
}

test "dev.buildenv_for from the environment" {
    var t = Fixture.init();
    defer t.deinit();
    try t.env.put("EB_LOCAL_DEV_BUILDENV_FOR_CUDA", "none");
    try t.env.put("EB_LOCAL_DEV_BUILDENV_FOR_NVHPC", "buildenv/site-nvhpc-26.7");
    const s = try t.load(&.{}, .{});
    try std.testing.expectEqualStrings("", s.buildenv_for[0].value);
    try std.testing.expectEqualStrings("environment EB_LOCAL_DEV_BUILDENV_FOR_CUDA", s.buildenv_for[0].from);
    try std.testing.expectEqualStrings("buildenv/site-nvhpc-26.7", s.buildenv_for[3].value);
    try t.env.put("EB_LOCAL_DEV_BUILDENV_FOR_LLVM", "x;y");
    try t.refuse(&.{}, "EB_LOCAL_DEV_BUILDENV_FOR_LLVM");
}

test "dev.buildenv_for per compiler family" {
    var t = Fixture.init();
    defer t.deinit();
    const text =
        \\[dev.buildenv_for]
        \\nvhpc = "buildenv/site-nvhpc-26.7"
        \\llvm = ""
    ;
    const s = try t.load(&.{.{ .path = "site.toml", .text = text, .layer = .site }}, .{});
    try std.testing.expectEqualStrings("buildenv/default-foss-2026.1-CUDA-13.3.0", s.buildenv_for[0].value);
    try std.testing.expectEqualStrings("default", s.buildenv_for[0].from);
    try std.testing.expectEqualStrings("", s.buildenv_for[1].value);
    try std.testing.expectEqualStrings("buildenv/site-nvhpc-26.7", s.buildenv_for[3].value);
    try std.testing.expectEqualStrings("site site.toml:2", s.buildenv_for[3].from);
    try t.refuse(&.{.{ .path = "c.toml", .text = "[dev.buildenv_for]\nrocm = \"x\"\n", .layer = .user }}, "unknown key dev.buildenv_for.rocm");
    try t.refuse(&.{.{ .path = "c.toml", .text = "[dev.buildenv_for]\nllvm = \"a;b\"\n", .layer = .user }}, "not a module name");
}

test "family EBROOT names are the ones EasyBuild writes" {
    const a = std.testing.allocator;
    const cases = [_]struct { software: []const u8, ebroot: []const u8 }{
        .{ .software = "CUDA", .ebroot = families[0].ebroot },
        .{ .software = "llvm-compilers", .ebroot = families[1].ebroot },
        .{ .software = "intel-compilers", .ebroot = families[2].ebroot },
        .{ .software = "NVHPC", .ebroot = families[3].ebroot },
    };
    for (cases) |c| {
        const got = try ebRoot(a, c.software);
        defer a.free(got);
        try std.testing.expectEqualStrings(c.ebroot, got);
    }
    const dotted = try ebRoot(a, "foo.bar");
    defer a.free(dotted);
    try std.testing.expectEqualStrings("EBROOTFOOBAR", dotted);
    const plus = try ebRoot(a, "C++");
    defer a.free(plus);
    try std.testing.expectEqualStrings("EBROOTCPLUSPLUS", plus);
}

test "[eessi] settings layer like secrets and refuse the ones eb-local owns" {
    var t = Fixture.init();
    defer t.deinit();
    const site =
        \\[eessi]
        \\EESSI_IGNORE_LMOD_ERROR_ZEN4_GCC1220 = '{"a": "b"}'
        \\EESSI_OVERRIDE_TOOLCHAIN_CHECK = "1"
    ;
    const user =
        \\[profile.mine.eessi]
        \\EESSI_OVERRIDE_TOOLCHAIN_CHECK = ""
    ;
    const sources = [_]Source{
        .{ .path = "site.toml", .text = site, .layer = .site },
        .{ .path = "user.toml", .text = user, .layer = .user },
    };
    var s = try t.load(&sources, .{});
    try std.testing.expectEqual(@as(usize, 2), s.eessi.items.len);
    try std.testing.expectEqualStrings("EESSI_IGNORE_LMOD_ERROR_ZEN4_GCC1220", s.eessi.items[0].name);
    try std.testing.expectEqualStrings("{\"a\": \"b\"}", s.eessi.items[0].value);
    try std.testing.expectEqualStrings("site site.toml:2", s.eessi.items[0].from);
    s = try t.load(&sources, .{ .profile = "mine" });
    try std.testing.expectEqual(@as(usize, 2), s.eessi.items.len);
    try std.testing.expectEqualStrings("", s.eessi.items[1].value);
    try std.testing.expectEqualStrings("user profile mine, user.toml:2", s.eessi.items[1].from);

    const r = struct {
        fn one(tt: *Fixture, text: []const u8, needle: []const u8) !void {
            try tt.refuse(&.{.{ .path = "c.toml", .text = text, .layer = .site }}, needle);
        }
    };
    try r.one(&t, "[eessi]\nEESSI_USER_INSTALL = \"/x\"\n", "install and target");
    try r.one(&t, "[eessi]\nEESSI_SOFTWARE_SUBDIR_OVERRIDE = \"x86_64/generic\"\n", "install and target");
    try r.one(&t, "[eessi]\nPATH = \"/x\"\n", "install and target");
    try r.one(&t, "[eessi]\nEESSI_SITE_TOP_LEVEL_TOOLCHAINS_2026_06 = \"[]\"\n", "build.site_toolchains");
    try r.one(&t, "[eessi]\nEESSI_ = \"x\"\n", "install and target");
    try r.one(&t, "[eessi]\nEESSI_X = 1\n", "must be a string");
    try r.one(&t, "[eessi]\nEESSI_X = \"a\\nb\"\n", "one line");
}

test "a present empty [eessi] variable clears the file and an unset one does not" {
    var t = Fixture.init();
    defer t.deinit();
    const sources = [_]Source{
        .{ .path = "site.toml", .text = "[eessi]\nEESSI_OVERRIDE_TOOLCHAIN_CHECK = \"1\"\n", .layer = .site },
        .{ .path = "user.toml", .text = "[profile.cleared.eessi]\nEESSI_OVERRIDE_TOOLCHAIN_CHECK = \"\"\n[profile.keep.eessi]\nEESSI_OVERRIDE_TOOLCHAIN_CHECK = \"9\"\n", .layer = .user },
    };
    // `config --env` selects no profile and exports the clear as an empty variable.
    try t.env.put("EB_LOCAL_PROFILE", "");
    const kept = try t.load(&sources, .{});
    try std.testing.expect(kept.profile == null);
    try std.testing.expectEqualStrings("1", kept.eessi.items[0].value);
    try std.testing.expectEqualStrings("site site.toml:2", kept.eessi.items[0].from);

    try t.env.put("EESSI_OVERRIDE_TOOLCHAIN_CHECK", "from-env");
    const nonempty = try t.load(&sources, .{});
    try std.testing.expectEqualStrings("1", nonempty.eessi.items[0].value);
    try std.testing.expectEqualStrings("site site.toml:2", nonempty.eessi.items[0].from);

    try t.env.put("EESSI_OVERRIDE_TOOLCHAIN_CHECK", "");
    const cleared = try t.load(&sources, .{});
    try std.testing.expectEqualStrings("", cleared.eessi.items[0].value);
    try std.testing.expectEqualStrings("environment EESSI_OVERRIDE_TOOLCHAIN_CHECK", cleared.eessi.items[0].from);

    const over_profile = try t.load(&sources, .{ .profile = "keep" });
    try std.testing.expectEqualStrings("", over_profile.eessi.items[0].value);
    try std.testing.expectEqualStrings("environment EESSI_OVERRIDE_TOOLCHAIN_CHECK", over_profile.eessi.items[0].from);
}

test "clear_foreign_prefixes is off unless set, and approved prefixes are site-only" {
    var t = Fixture.init();
    defer t.deinit();
    const none = [_]Source{};
    const bare = try t.load(&none, .{});
    try std.testing.expect(!bare.clear_foreign_prefixes.value);
    try std.testing.expectEqual(@as(usize, 0), bare.approved_prefixes.value.len);

    const site =
        \\[build]
        \\clear_foreign_prefixes = true
        \\[doctor]
        \\approved_prefixes = ["/site/software"]
    ;
    var s = try t.load(&.{.{ .path = "site.toml", .text = site, .layer = .site }}, .{});
    try std.testing.expect(s.clear_foreign_prefixes.value);
    try std.testing.expectEqualStrings("/site/software", s.approved_prefixes.value[0]);
    try std.testing.expectEqualStrings("site site.toml:4", s.approved_prefixes.from);

    try t.env.put("EB_LOCAL_BUILD_CLEAR_FOREIGN_PREFIXES", "false");
    s = try t.load(&.{.{ .path = "site.toml", .text = site, .layer = .site }}, .{});
    try std.testing.expect(s.clear_foreign_prefixes.value);
    try std.testing.expectEqualStrings("site site.toml:2", s.clear_foreign_prefixes.from);

    try t.refuse(&.{.{ .path = "user.toml", .text = "[doctor]\napproved_prefixes = [\"/opt/host\"]\n", .layer = .user }}, "site setting");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[doctor]\napproved_prefixes = [\"/opt/host/\"]\n", .layer = .site }}, "trailing slash");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[doctor]\napproved_prefixes = [\"/opt/host/../etc\"]\n", .layer = .site }}, "'..' component");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[doctor]\napproved_prefixes = [\"/..\"]\n", .layer = .site }}, "'..' component");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[doctor]\napproved_prefixes = [\"/.\"]\n", .layer = .site }}, "root directory");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[doctor]\napproved_prefixes = [\"/./.\"]\n", .layer = .site }}, "root directory");
    try t.env.put("EB_LOCAL_BUILD_CLEAR_FOREIGN_PREFIXES", "maybe");
    try t.refuse(&none, "true or false");
}

test "a dot segment or a doubled slash stays approved, and each refusal names its check" {
    var t = Fixture.init();
    defer t.deinit();
    const Row = struct {
        path: []const u8,
        // `validAbsolute` or `isRootEquivalent` when that check refuses the
        // path. Null when the path is stored as written.
        refused_by: ?[]const u8,
    };
    // `validAbsolute` refuses a path shorter than two characters or ending
    // in a slash, so `/`, `/./`, and `//` never reach `isRootEquivalent`.
    // `/.` passes that check. Only an empty component and `.` remain, so
    // `isRootEquivalent` is the refusal. `/.//.` and `//.` are the same case.
    const rows = [_]Row{
        .{ .path = "/opt/host", .refused_by = null },
        .{ .path = "/opt/./host", .refused_by = null },
        .{ .path = "/opt//host", .refused_by = null },
        .{ .path = "/", .refused_by = "validAbsolute" },
        .{ .path = "/./", .refused_by = "validAbsolute" },
        .{ .path = "//", .refused_by = "validAbsolute" },
        .{ .path = "/.", .refused_by = "isRootEquivalent" },
        .{ .path = "/.//.", .refused_by = "isRootEquivalent" },
        .{ .path = "//.", .refused_by = "isRootEquivalent" },
    };
    for (rows) |row| {
        const text = try std.fmt.allocPrint(t.arena.allocator(), "[doctor]\napproved_prefixes = [\"{s}\"]\n", .{row.path});
        const sources = [_]Source{.{ .path = "site.toml", .text = text, .layer = .site }};
        if (row.refused_by) |check| {
            const needle = if (std.mem.eql(u8, check, "validAbsolute"))
                "without a trailing slash"
            else if (std.mem.eql(u8, check, "isRootEquivalent"))
                "is the root directory"
            else
                unreachable;
            try t.refuse(&sources, needle);
        } else {
            const s = try t.load(&sources, .{});
            try std.testing.expectEqual(@as(usize, 1), s.approved_prefixes.value.len);
            try std.testing.expectEqualStrings(row.path, s.approved_prefixes.value[0]);
            try std.testing.expectEqualStrings("site site.toml:2", s.approved_prefixes.from);
        }
    }
}

test "doctor.cvmfs_parallel is 0 unless set, and stays between 0 and 8" {
    var t = Fixture.init();
    defer t.deinit();
    const none = [_]Source{};
    const bare = try t.load(&none, .{});
    try std.testing.expectEqual(@as(u8, 0), bare.cvmfs_parallel.value);

    const user =
        \\[profile.mine.doctor]
        \\cvmfs_parallel = 2
    ;
    var s = try t.load(&.{.{ .path = "user.toml", .text = user, .layer = .user }}, .{ .profile = "mine" });
    try std.testing.expectEqual(@as(u8, 2), s.cvmfs_parallel.value);
    try std.testing.expectEqualStrings("user profile mine, user.toml:2", s.cvmfs_parallel.from);

    try t.env.put("EB_LOCAL_DOCTOR_CVMFS_PARALLEL", "1");
    s = try t.load(&.{.{ .path = "user.toml", .text = user, .layer = .user }}, .{ .profile = "mine" });
    try std.testing.expectEqual(@as(u8, 1), s.cvmfs_parallel.value);
    try std.testing.expectEqualStrings("environment EB_LOCAL_DOCTOR_CVMFS_PARALLEL", s.cvmfs_parallel.from);

    try t.refuse(&.{.{ .path = "user.toml", .text = "[doctor]\ncvmfs_parallel = 9\n", .layer = .user }}, "0 to 8");
    try t.env.put("EB_LOCAL_DOCTOR_CVMFS_PARALLEL", "many");
    try t.refuse(&none, "0 to 8");
}

test "env.shadows is warn unless set, and is ignore, warn or fail" {
    var t = Fixture.init();
    defer t.deinit();
    const none = [_]Source{};
    const bare = try t.load(&none, .{});
    try std.testing.expectEqual(Shadows.warn, bare.env_shadows.value);

    var s = try t.load(&.{.{ .path = "user.toml", .text = "[env]\nshadows = \"fail\"\n", .layer = .user }}, .{});
    try std.testing.expectEqual(Shadows.fail, s.env_shadows.value);
    try std.testing.expectEqualStrings("user user.toml:2", s.env_shadows.from);
    s = try t.load(&.{.{ .path = "site.toml", .text = "[env]\nshadows = \"ignore\"\n", .layer = .site }}, .{});
    try std.testing.expectEqual(Shadows.ignore, s.env_shadows.value);

    try t.env.put("EB_LOCAL_ENV_SHADOWS", "fail");
    s = try t.load(&none, .{});
    try std.testing.expectEqual(Shadows.fail, s.env_shadows.value);
    try std.testing.expectEqualStrings("environment EB_LOCAL_ENV_SHADOWS", s.env_shadows.from);

    try t.refuse(&.{.{ .path = "user.toml", .text = "[env]\nshadows = \"loud\"\n", .layer = .user }}, "ignore, warn or fail");
    try t.refuse(&.{.{ .path = "user.toml", .text = "[env]\nmode = \"x\"\n", .layer = .user }}, "unknown key env.mode");
    try t.env.put("EB_LOCAL_ENV_SHADOWS", "loud");
    try t.refuse(&none, "ignore, warn or fail");
}

test "forwarders names match a name, a version prefix at . or -, or a version" {
    try std.testing.expect(forwardMatches("GSL", "GSL/2.8-GCC-15.2.0"));
    try std.testing.expect(!forwardMatches("GSL", "GSL2/1.0"));
    try std.testing.expect(!forwardMatches("gsl", "GSL/2.8"));
    try std.testing.expect(forwardMatches("OpenSSL/3", "OpenSSL/3"));
    try std.testing.expect(forwardMatches("OpenSSL/3", "OpenSSL/3.5.1"));
    try std.testing.expect(forwardMatches("OpenSSL/3", "OpenSSL/3-GCCcore-15.2.0"));
    try std.testing.expect(!forwardMatches("OpenSSL/3", "OpenSSL/30"));
    try std.testing.expect(!forwardMatches("OpenSSL/3", "OpenSSL/31.0"));
    try std.testing.expect(forwardMatches("zlib/1.3.1", "zlib/1.3.1"));
    try std.testing.expect(!forwardMatches("zlib/1.3.1", "zlib/1.3.10"));
    try std.testing.expect(!forwardMatches("zlib/1.3.1", "zlib/1.3"));
    try std.testing.expect(!forwardMatches("zlib/1.3", "zlib2/1.3"));
    for ([_][]const u8{ "GSL", "OpenSSL/3", "zlib/1.3.1", "a_b+c/1.0-x" }) |ok| try std.testing.expect(validForwardEntry(ok));
    for ([_][]const u8{ "", "/", "GSL/", "/3", "a/b/c", "OpenSSL/3.", "OpenSSL/3-", "GS L", "GSL*", "../x", "GSL/.." }) |bad| try std.testing.expect(!validForwardEntry(bad));
}

test "forwarders names and missing are layered, validated and set by the environment" {
    var t = Fixture.init();
    defer t.deinit();
    const none = [_]Source{};
    const bare = try t.load(&none, .{});
    try std.testing.expectEqual(@as(usize, 0), bare.forwarders_names.value.len);
    try std.testing.expectEqual(ForwardMissing.warn, bare.forwarders_missing.value);

    const site = "[forwarders]\nnames = [\"GSL\", \"OpenSSL/3\"]\nmissing = \"fail\"\n";
    var s = try t.load(&.{.{ .path = "site.toml", .text = site, .layer = .site }}, .{});
    try std.testing.expectEqual(@as(usize, 2), s.forwarders_names.value.len);
    try std.testing.expectEqualStrings("OpenSSL/3", s.forwarders_names.value[1]);
    try std.testing.expectEqualStrings("site site.toml:2", s.forwarders_names.from);
    try std.testing.expectEqual(ForwardMissing.fail, s.forwarders_missing.value);
    try std.testing.expectEqualStrings("site site.toml:3", s.forwarders_missing.from);

    s = try t.load(&.{
        .{ .path = "site.toml", .text = site, .layer = .site },
        .{ .path = "user.toml", .text = "[forwarders]\nnames = [\"zlib/1.3.1\"]\n", .layer = .user },
    }, .{});
    try std.testing.expectEqual(@as(usize, 2), s.forwarders_names.value.len);
    try std.testing.expectEqualStrings("OpenSSL/3", s.forwarders_names.value[1]);
    try std.testing.expectEqual(ForwardMissing.fail, s.forwarders_missing.value);

    try t.env.put("EB_LOCAL_FORWARDERS_NAMES", "GSL zlib/1");
    try t.env.put("EB_LOCAL_FORWARDERS_MISSING", "ignore");
    s = try t.load(&none, .{});
    try std.testing.expectEqual(@as(usize, 2), s.forwarders_names.value.len);
    try std.testing.expectEqual(ForwardMissing.ignore, s.forwarders_missing.value);
    try std.testing.expectEqualStrings("environment EB_LOCAL_FORWARDERS_NAMES", s.forwarders_names.from);
    try t.env.put("EB_LOCAL_FORWARDERS_NAMES", "");
    s = try t.load(&.{.{ .path = "site.toml", .text = site, .layer = .site }}, .{});
    try std.testing.expectEqual(@as(usize, 0), s.forwarders_names.value.len);
    try std.testing.expectEqualStrings("environment EB_LOCAL_FORWARDERS_NAMES", s.forwarders_names.from);

    try t.env.put("EB_LOCAL_FORWARDERS_NAMES", "GSL/");
    try t.refuse(&none, "not NAME, NAME/VERSION-PREFIX or NAME/VERSION");
    try t.env.put("EB_LOCAL_FORWARDERS_NAMES", "");
    try t.env.put("EB_LOCAL_FORWARDERS_MISSING", "loud");
    try t.refuse(&none, "ignore, warn or fail");
    try t.env.put("EB_LOCAL_FORWARDERS_MISSING", "");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[forwarders]\nnames = [\"OpenSSL/3.\"]\n", .layer = .site }}, "site.toml:2: forwarders.names: 'OpenSSL/3.' is not");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[forwarders]\nmissing = \"loud\"\n", .layer = .site }}, "site.toml:2: forwarders.missing is ignore, warn or fail");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[forwarders]\nnames = \"GSL\"\n", .layer = .site }}, "forwarders.names must be an array of strings");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[forwarders]\nwho = 1\n", .layer = .site }}, "unknown key forwarders.who");
}

test "forwarders hook is off unless a file or the environment says env" {
    var t = Fixture.init();
    defer t.deinit();
    const none = [_]Source{};
    try std.testing.expectEqual(ForwardHook.off, (try t.load(&none, .{})).forwarders_hook.value);
    var s = try t.load(&.{.{ .path = "site.toml", .text = "[forwarders]\nhook = \"env\"\n", .layer = .site }}, .{});
    try std.testing.expectEqual(ForwardHook.env, s.forwarders_hook.value);
    try std.testing.expectEqualStrings("site site.toml:2", s.forwarders_hook.from);
    try t.env.put("EB_LOCAL_FORWARDERS_HOOK", "off");
    s = try t.load(&.{.{ .path = "site.toml", .text = "[forwarders]\nhook = \"env\"\n", .layer = .site }}, .{});
    try std.testing.expectEqual(ForwardHook.off, s.forwarders_hook.value);
    try std.testing.expectEqualStrings("environment EB_LOCAL_FORWARDERS_HOOK", s.forwarders_hook.from);
    try t.env.put("EB_LOCAL_FORWARDERS_HOOK", "build");
    try t.refuse(&none, "EB_LOCAL_FORWARDERS_HOOK is off or env");
    try t.env.put("EB_LOCAL_FORWARDERS_HOOK", "");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[forwarders]\nhook = \"on\"\n", .layer = .site }}, "site.toml:2: forwarders.hook is off or env");
}

test "doctor.mpi_transports is a site list of ofi and ucx" {
    var t = Fixture.init();
    defer t.deinit();
    const none = [_]Source{};
    const bare = try t.load(&none, .{});
    try std.testing.expectEqual(@as(usize, 0), bare.mpi_transports.value.len);

    const site =
        \\[doctor]
        \\mpi_transports = ["ofi", "ucx"]
    ;
    const s = try t.load(&.{.{ .path = "site.toml", .text = site, .layer = .site }}, .{});
    try std.testing.expectEqualStrings("ofi", s.mpi_transports.value[0]);
    try std.testing.expectEqualStrings("ucx", s.mpi_transports.value[1]);
    try std.testing.expectEqualStrings("site site.toml:2", s.mpi_transports.from);
    try t.refuse(&.{.{ .path = "user.toml", .text = "[doctor]\nmpi_transports = [\"ofi\"]\n", .layer = .user }}, "site setting");
    try t.refuse(&.{.{ .path = "site.toml", .text = "[doctor]\nmpi_transports = [\"tcp\"]\n", .layer = .site }}, "ofi or ucx");
}

test "module names" {
    for ([_][]const u8{ "EESSI/2026.06", "buildenv/default-foss-2026.1", "R/4.6.1-gfbf-2026.1", "Python-bundle-PyPI/2025.04-GCCcore-14.2.0", "g++/1" }) |ok|
        try std.testing.expect(validModule(ok));
    for ([_][]const u8{ "", "/x", "x/", "a//b", "../x", "a/../b", "-x", "a b", "a;b", "$(id)", "a`b`", "a\nb" }) |bad|
        try std.testing.expect(!validModule(bad));
}

test "the 1.x site file" {
    var t = Fixture.init();
    defer t.deinit();
    const a = t.arena.allocator();
    var d: Diagnostic = .{};
    const text = try legacyToToml(a,
        \\# site
        \\node_local_root = /local
        \\node_local_mount = job-%j
        \\node_local_fstype = xfs
        \\shared_scratch = /scratch /work
        \\allocation_hint = salloc -p cpu -n 16 -t 02:00:00
        \\stack_module = stack/mine
        \\extend_module = EESSI-extend/2026.06-easybuild
        \\trash = none
    , &d);
    const s = try t.load(&.{.{ .path = "eb-local.conf", .text = text, .layer = .site }}, .{});
    try std.testing.expectEqualStrings("/local", s.node_local_root.value);
    try std.testing.expectEqualStrings("job-%j", s.node_local_mount.value);
    try std.testing.expectEqual(@as(usize, 2), s.shared_scratch.value.len);
    try std.testing.expectEqualStrings("salloc -p cpu -n 16 -t 02:00:00", s.allocation_hint.value);
    try std.testing.expectEqual(Trash.none, s.trash.value);
    try std.testing.expectEqualStrings("stack/mine", s.stack_module.value);
    try std.testing.expectError(error.Invalid, legacyToToml(a, "source_me = $(touch x)\n", &d));

    // Each setting is where its own line is, whatever its table and order.
    try std.testing.expectEqualStrings("site eb-local.conf:2", s.node_local_root.from);
    try std.testing.expectEqualStrings("site eb-local.conf:6", s.allocation_hint.from);
    try std.testing.expectEqualStrings("site eb-local.conf:9", s.trash.from);
    const reordered = try legacyToToml(a,
        \\allocation_hint = salloc -n 16
        \\
        \\# the node-local disk
        \\node_local_root = /local   # each job's mount is below it
        \\node_local_mount = job-%j
    , &d);
    const r = try t.load(&.{.{ .path = "eb-local.conf", .text = reordered, .layer = .site }}, .{});
    try std.testing.expectEqualStrings("site eb-local.conf:1", r.allocation_hint.from);
    try std.testing.expectEqualStrings("site eb-local.conf:4", r.node_local_root.from);
    try std.testing.expectEqualStrings("site eb-local.conf:5", r.node_local_mount.from);
}

test "legacyToToml rejects UTF-8 BOM and NUL or non-UTF-8 in comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostic = .{};
    try std.testing.expectError(error.Invalid, legacyToToml(a, "\xef\xbb\xbfnode_local_root = /local\n", &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message, "line 1: the file starts with a UTF-8 BOM") != null);
    try std.testing.expectError(error.Invalid, legacyToToml(a, "node_local_root = /local\n# bad \x00\n", &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message, "line 2: the file holds a NUL byte") != null);
    try std.testing.expectError(error.Invalid, legacyToToml(a, "node_local_root = /local\n# bad \xff\n", &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message, "line 2: the file is not UTF-8") != null);
}

test "each node type is where its own line is" {
    var t = Fixture.init();
    defer t.deinit();
    const site =
        \\[build]
        \\allocation_hint = "salloc -p cpu -n 16"
        \\
        \\[build.node_types]
        \\cpu = "-p cpu -n 16 -t 02:00:00"
        \\gpu = "-p gpu -n 16 -t 02:00:00 --gpus=1"
    ;
    const s = try t.load(&.{.{ .path = "site.toml", .text = site, .layer = .site }}, .{});
    try std.testing.expectEqual(@as(usize, 2), s.node_types.value.len);
    try std.testing.expectEqualStrings("cpu", s.node_types.value[0].name);
    try std.testing.expectEqualStrings("site site.toml:5", s.node_types.value[0].from);
    try std.testing.expectEqualStrings("gpu", s.node_types.value[1].name);
    try std.testing.expectEqualStrings("site site.toml:6", s.node_types.value[1].from);
    try std.testing.expect(s.node_types_old_key == null);
}

test "build.targets is read as build.node_types until 4.0.0, and not with it" {
    var t = Fixture.init();
    defer t.deinit();
    const old =
        \\[build.targets]
        \\cpu = "-p cpu -n 16 -t 02:00:00"
    ;
    const s = try t.load(&.{.{ .path = "site.toml", .text = old, .layer = .site }}, .{});
    try std.testing.expectEqual(@as(usize, 1), s.node_types.value.len);
    try std.testing.expectEqualStrings("-p cpu -n 16 -t 02:00:00", s.node_types.value[0].sbatch);
    try std.testing.expectEqualStrings("site site.toml:1", s.node_types_old_key.?);
    const both =
        \\[build.node_types]
        \\cpu = "-p cpu"
        \\[build.targets]
        \\gpu = "-p gpu"
    ;
    try t.refuse(&.{.{ .path = "site.toml", .text = both, .layer = .site }}, "site.toml:3: build.targets is the old name of build.node_types, which line 1 sets; keep one");
    try t.refuse(&.{.{ .path = "user.toml", .text = old, .layer = .user }}, "user.toml:1: build.targets is a site setting");
}

test "build.node_types" {
    try std.testing.expect(validSbatchOptions("-p cpu -n 16 -t 02:00:00 --constraint=local-disk"));
    try std.testing.expect(!validSbatchOptions("-p cpu; rm -rf ~"));
    try std.testing.expect(!validSbatchOptions("-p '$(id)'"));
    try std.testing.expect(!validSbatchOptions("cpu"));
    try std.testing.expect(!validSbatchOptions(" "));
    try std.testing.expect(validNodeTypeName("gpu_cc90"));
    try std.testing.expect(!validNodeTypeName("a b"));
    try std.testing.expect(!validNodeTypeName(""));
}

test "default_profile must be a string even when overridden" {
    var t = Fixture.init();
    defer t.deinit();
    const sources = [_]Source{.{
        .path = "c.toml",
        .text = "default_profile = 123\n[profile.mine]\nprefix = \"/tmp/p\"\n",
        .layer = .user,
    }};
    try t.refuse(&sources, "c.toml:1: default_profile must be a string, not an integer");
    var d: Diagnostic = .{};
    try std.testing.expectError(error.Invalid, config_load(t.arena.allocator(), &sources, &t.env, .{ .profile = "mine" }, &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message, "c.toml:1: default_profile must be a string, not an integer") != null);
    try t.env.put("EB_LOCAL_PROFILE", "mine");
    try t.refuse(&sources, "c.toml:1: default_profile must be a string, not an integer");
    try t.env.put("EB_LOCAL_PROFILE", "");
    try t.refuse(&sources, "c.toml:1: default_profile must be a string, not an integer");
}
