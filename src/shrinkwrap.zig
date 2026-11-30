//! `eb-local shrinkwrap` and `eb-local image-exec`: a read-only image of the
//! part of EESSI that a set of modules uses, for nodes without a CernVM-FS
//! client. The closure comes from the environment a module load leaves;
//! the spec is what `cvmfs_shrinkwrap` reads; the manifest records what an
//! image holds and its digest. Nothing here runs a program.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const Allocator = std.mem.Allocator;

/// The EESSI version an image is made from unless `--eessi-version` names another.
pub const default_version = "2026.06";

/// The Stratum 1 servers of `software.eessi.io` that the generated client
/// configuration names, as EESSI's own client configuration lists them.
pub const server_url = "http://aws-eu-central-s1.eessi.science/cvmfs/@fqrn@;http://azure-us-east-s1.eessi.science/cvmfs/@fqrn@;http://ral-uk-s1.eessi.science:8000/cvmfs/@fqrn@";

/// The directory of public keys for the `eessi.io` domain where the client
/// package installs them.
pub const default_keys_dir = "/etc/cvmfs/keys/eessi.io";

/// The bash lines that load the modules in a clean environment and print it.
/// `$1` is the EESSI init file; the rest are the modules. What the init and
/// the module command print goes to stderr; stdout carries only `env -0`.
pub const load_script =
    \\exec 3>&1 1>&2
    \\_eb_local_init=$1
    \\shift
    \\. "$_eb_local_init"
    \\type module >/dev/null 2>&1 || exit 3
    \\module load "$@" || exit 4
    \\env -0 >&3
    \\
;

/// An `EBROOT*` variable of a loaded module: its name and the directory.
pub const Root = struct {
    name: []const u8,
    path: []const u8,
};

/// What a module load left in the environment that the closure needs.
pub const Loaded = struct {
    /// `EESSI_SOFTWARE_SUBDIR`: the CPU target the init selected.
    software_subdir: []const u8 = "",
    /// `LOADEDMODULES`, in load order.
    modules: []const []const u8 = &.{},
    /// Every `EBROOT*` variable, sorted by name.
    roots: []const Root = &.{},
    /// `_LMFILES_`: the module file of each loaded module.
    module_files: []const []const u8 = &.{},
};

fn rootLess(_: void, x: Root, y: Root) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}

fn strLess(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn colonList(a: Allocator, value: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, value, ':');
    while (it.next()) |item| try out.append(a, item);
    return out.items;
}

/// The closure's part of `env -0` output: the values point into `env0`.
pub fn parseEnv0(a: Allocator, env0: []const u8) Allocator.Error!Loaded {
    var out: Loaded = .{};
    var roots: std.ArrayList(Root) = .empty;
    var it = std.mem.splitScalar(u8, env0, 0);
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const key = entry[0..eq];
        const value = entry[eq + 1 ..];
        if (std.mem.startsWith(u8, key, "EBROOT") and key.len > "EBROOT".len) {
            if (value.len > 0) try roots.append(a, .{ .name = key, .path = value });
        } else if (std.mem.eql(u8, key, "_LMFILES_")) {
            out.module_files = try colonList(a, value);
        } else if (std.mem.eql(u8, key, "LOADEDMODULES")) {
            out.modules = try colonList(a, value);
        } else if (std.mem.eql(u8, key, "EESSI_SOFTWARE_SUBDIR")) {
            out.software_subdir = value;
        }
    }
    std.mem.sort(Root, roots.items, {}, rootLess);
    out.roots = roots.items;
    return out;
}

/// Whether `wanted`, a name or a name and version, is among `loaded`.
pub fn isLoaded(loaded: []const []const u8, wanted: []const u8) bool {
    for (loaded) |m| {
        if (std.mem.eql(u8, m, wanted)) return true;
        if (std.mem.startsWith(u8, m, wanted) and m.len > wanted.len and m[wanted.len] == '/') return true;
    }
    return false;
}

/// `path` relative to `repo`, starting with `/`, or null when it is not
/// below `repo`. The repository itself is not below it.
pub fn relative(repo: []const u8, path: []const u8) ?[]const u8 {
    var p = path;
    while (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    if (!std.mem.startsWith(u8, p, repo) or p.len <= repo.len + 1 or p[repo.len] != '/') return null;
    const rel = p[repo.len..];
    var parts = std.mem.splitScalar(u8, rel[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    }
    return rel;
}

fn covers(tree: []const u8, rel: []const u8) bool {
    return std.mem.eql(u8, tree, rel) or (std.mem.startsWith(u8, rel, tree) and rel.len > tree.len and rel[tree.len] == '/');
}

/// What the closure is made from.
pub const Input = struct {
    /// The repository's mount point, such as `/cvmfs/software.eessi.io`.
    repo: []const u8,
    /// The EESSI version, such as `2026.06`.
    version: []const u8,
    /// The CPU target, such as `x86_64/intel/cascadelake`.
    target: []const u8,
    /// The regular files directly in the target's `.lmod` directory.
    lmod_files: []const []const u8 = &.{},
    /// What the module load left.
    loaded: Loaded,
};

/// A path of the load that is outside the repository, so no image can hold it.
pub const Outside = struct {
    /// The variable that named it: an `EBROOT*` name or `_LMFILES_`.
    what: []const u8 = "",
    path: []const u8 = "",
};

/// The spec lines of the closure, sorted, each once: `/DIR/*` for a tree
/// (the init directory, the compat layer of the target's architecture and
/// each `EBROOT*`), `/FILE` for a file (each module file and each file
/// of the target's `.lmod` directory). A line inside a tree is left out.
/// `error.Outside`, with `outside` set, when a root or module file is not
/// in the repository.
pub fn spec(a: Allocator, in: Input, outside: *Outside) (Allocator.Error || error{Outside})![]const []const u8 {
    const base = try std.fmt.allocPrint(a, "/versions/{s}", .{in.version});
    const arch = if (std.mem.indexOfScalar(u8, in.target, '/')) |slash| in.target[0..slash] else in.target;
    var trees: std.ArrayList([]const u8) = .empty;
    try trees.append(a, try std.fmt.allocPrint(a, "{s}/init", .{base}));
    try trees.append(a, try std.fmt.allocPrint(a, "{s}/compat/linux/{s}", .{ base, arch }));
    for (in.loaded.roots) |r| {
        const rel = relative(in.repo, r.path) orelse {
            outside.* = .{ .what = r.name, .path = r.path };
            return error.Outside;
        };
        try trees.append(a, rel);
    }
    var files: std.ArrayList([]const u8) = .empty;
    for (in.lmod_files) |name| {
        try files.append(a, try std.fmt.allocPrint(a, "{s}/software/linux/{s}/.lmod/{s}", .{ base, in.target, name }));
    }
    for (in.loaded.module_files) |f| {
        const rel = relative(in.repo, f) orelse {
            outside.* = .{ .what = "_LMFILES_", .path = f };
            return error.Outside;
        };
        try files.append(a, rel);
    }

    std.mem.sort([]const u8, trees.items, {}, strLess);
    var kept: std.ArrayList([]const u8) = .empty;
    for (trees.items) |t| {
        const inside = for (kept.items) |k| {
            if (covers(k, t)) break true;
        } else false;
        if (!inside) try kept.append(a, t);
    }
    var lines: std.ArrayList([]const u8) = .empty;
    for (kept.items) |t| try lines.append(a, try std.fmt.allocPrint(a, "{s}/*", .{t}));
    for (files.items) |f| {
        const inside = for (kept.items) |k| {
            if (covers(k, f)) break true;
        } else false;
        if (!inside) try lines.append(a, f);
    }
    std.mem.sort([]const u8, lines.items, {}, strLess);
    var unique: std.ArrayList([]const u8) = .empty;
    for (lines.items) |l| {
        if (unique.items.len > 0 and std.mem.eql(u8, unique.items[unique.items.len - 1], l)) continue;
        try unique.append(a, l);
    }
    return unique.items;
}

/// The spec file: one line each, ending in a newline.
pub fn specText(a: Allocator, lines: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines) |l| {
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    return out.items;
}

/// The libcvmfs configuration `cvmfs_shrinkwrap -f` reads: the repository,
/// its servers and keys, the proxy, a private cache, and maps that make
/// every file the caller's own, so no part of the export needs root.
pub fn sourceConfig(a: Allocator, repo_name: []const u8, proxy: []const u8, keys_dir: []const u8, cache: []const u8, uid_map: []const u8, gid_map: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a,
        \\CVMFS_REPOSITORIES={s}
        \\CVMFS_REPOSITORY_NAME={s}
        \\CVMFS_SERVER_URL="{s}"
        \\CVMFS_HTTP_PROXY="{s}"
        \\CVMFS_KEYS_DIR={s}
        \\CVMFS_CACHE_BASE={s}
        \\CVMFS_SHARED_CACHE=no
        \\CVMFS_UID_MAP={s}
        \\CVMFS_GID_MAP={s}
        \\
    , .{ repo_name, repo_name, server_url, proxy, keys_dir, cache, uid_map, gid_map });
}

/// What `IMAGE.manifest` holds, as JSON.
pub const Manifest = struct {
    schema_version: u32 = 1,
    kind: []const u8 = "eessi_image",
    /// The image's file name, without a directory.
    image: []const u8,
    /// Its size in bytes.
    size: u64,
    /// Its SHA-256, in lower-case hexadecimal.
    sha256: []const u8,
    /// The repository name, such as `software.eessi.io`.
    repository: []const u8,
    eessi_version: []const u8,
    cpu_target: []const u8,
    /// The modules asked for.
    modules: []const []const u8,
    /// Every module the load left loaded, dependencies among them.
    loaded: []const []const u8,
    /// The spec lines the image was exported with.
    spec: []const []const u8,
    /// The eb-local version that made it.
    eb_local: []const u8,
};

/// The manifest as indented JSON with a newline at the end.
pub fn renderManifest(a: Allocator, m: Manifest) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    std.json.Stringify.value(m, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeAll("\n") catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// A manifest from its JSON, or `error.NotManifest` for a document of
/// another kind or schema version.
pub fn parseManifest(a: Allocator, text: []const u8) (Allocator.Error || error{NotManifest})!Manifest {
    const m = std.json.parseFromSliceLeaky(Manifest, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotManifest,
    };
    if (m.schema_version != 1 or !std.mem.eql(u8, m.kind, "eessi_image")) return error.NotManifest;
    return m;
}

/// The SHA-256 and size of an open file, read from its start.
pub const Digest = struct {
    hex: [64]u8,
    size: u64,
};

/// Read `fd` to its end and return its SHA-256 in hexadecimal and its size.
pub fn digestFd(fd: sys.fd_t) sys.Error!Digest {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [1 << 16]u8 = undefined;
    var size: u64 = 0;
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) break;
        h.update(buf[0..n]);
        size += n;
    }
    var raw: [32]u8 = undefined;
    h.final(&raw);
    var out: Digest = .{ .hex = undefined, .size = size };
    const digits = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        out.hex[2 * i] = digits[b >> 4];
        out.hex[2 * i + 1] = digits[b & 15];
    }
    return out;
}

/// The SHA-256 and size of the regular file at `path`.
pub fn digestPath(path: []const u8) fsx.Error!Digest {
    const opened = try fsx.openRegular(fsx.cwd, path, true);
    defer sys.close(opened.fd);
    return digestFd(opened.fd);
}

/// The `--bind` value that mounts `image` at `mount_point`: its root
/// directory, `image-src=/`, is the repository's root.
pub fn bindValue(a: Allocator, image: []const u8, mount_point: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}:{s}:image-src=/", .{ image, mount_point });
}

const testing = std.testing;

fn fixtureEnv() []const u8 {
    return "PATH=/usr/bin\x00" ++
        "EBROOTNINJA=/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/intel/cascadelake/software/Ninja/1.13.2-GCCcore-15.2.0\x00" ++
        "EBROOTGCCCORE=/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/intel/cascadelake/software/GCCcore/15.2.0/\x00" ++
        "EBROOTEMPTY=\x00" ++
        "LOADEDMODULES=EESSI/2026.06:GCCcore/15.2.0:Ninja/1.13.2-GCCcore-15.2.0\x00" ++
        "_LMFILES_=/cvmfs/software.eessi.io/versions/2026.06/init/modules/EESSI/2026.06.lua:" ++
        "/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/intel/cascadelake/modules/all/GCCcore/15.2.0.lua:" ++
        "/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/intel/cascadelake/modules/all/Ninja/1.13.2-GCCcore-15.2.0.lua\x00" ++
        "EESSI_SOFTWARE_SUBDIR=x86_64/intel/cascadelake\x00";
}

test "the closure is the init, the compat layer, each root and each module file outside them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try parseEnv0(a, fixtureEnv());
    try testing.expectEqualStrings("x86_64/intel/cascadelake", loaded.software_subdir);
    try testing.expectEqual(@as(usize, 2), loaded.roots.len);
    try testing.expect(isLoaded(loaded.modules, "Ninja"));
    try testing.expect(isLoaded(loaded.modules, "Ninja/1.13.2-GCCcore-15.2.0"));
    try testing.expect(!isLoaded(loaded.modules, "Nin"));
    var outside: Outside = .{};
    const lines = try spec(a, .{
        .repo = "/cvmfs/software.eessi.io",
        .version = "2026.06",
        .target = "x86_64/intel/cascadelake",
        .lmod_files = &.{ "lmodrc.lua", "SitePackage.lua" },
        .loaded = loaded,
    }, &outside);
    const t = "/versions/2026.06/software/linux/x86_64/intel/cascadelake";
    const want = [_][]const u8{
        "/versions/2026.06/compat/linux/x86_64/*",
        "/versions/2026.06/init/*",
        t ++ "/.lmod/SitePackage.lua",
        t ++ "/.lmod/lmodrc.lua",
        t ++ "/modules/all/GCCcore/15.2.0.lua",
        t ++ "/modules/all/Ninja/1.13.2-GCCcore-15.2.0.lua",
        t ++ "/software/GCCcore/15.2.0/*",
        t ++ "/software/Ninja/1.13.2-GCCcore-15.2.0/*",
    };
    try testing.expectEqual(want.len, lines.len);
    for (want, lines) |w, l| try testing.expectEqualStrings(w, l);
}

test "a root outside the repository is named, and a root inside another is left out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outside: Outside = .{};
    const roots = [_]Root{.{ .name = "EBROOTMINE", .path = "/home/alice/eessi/versions/2026.06/software/x" }};
    try testing.expectError(error.Outside, spec(a, .{
        .repo = "/cvmfs/software.eessi.io",
        .version = "2026.06",
        .target = "aarch64/neoverse_v1",
        .loaded = .{ .roots = &roots },
    }, &outside));
    try testing.expectEqualStrings("EBROOTMINE", outside.what);
    const nested = [_]Root{
        .{ .name = "EBROOTA", .path = "/r/versions/2026.06/software/linux/aarch64/neoverse_v1/software/A/1" },
        .{ .name = "EBROOTB", .path = "/r/versions/2026.06/software/linux/aarch64/neoverse_v1/software/A/1/sub" },
        .{ .name = "EBROOTC", .path = "/r/versions/2026.06/compat/linux/aarch64/usr" },
    };
    const lines = try spec(a, .{ .repo = "/r", .version = "2026.06", .target = "aarch64/neoverse_v1", .loaded = .{ .roots = &nested } }, &outside);
    try testing.expectEqual(@as(usize, 3), lines.len);
    try testing.expectEqualStrings("/versions/2026.06/compat/linux/aarch64/*", lines[0]);
    try testing.expectEqualStrings("/versions/2026.06/init/*", lines[1]);
    try testing.expectEqualStrings("/versions/2026.06/software/linux/aarch64/neoverse_v1/software/A/1/*", lines[2]);
    try testing.expect(relative("/r", "/r") == null);
    try testing.expect(relative("/r", "/rx/a") == null);
    try testing.expect(relative("/r", "/r/a/../b") == null);
    try testing.expectEqualStrings("/a/b", relative("/r", "/r/a/b//").?);
}

test "a manifest survives rendering and parsing, and another document is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: Manifest = .{
        .image = "eessi-2026.06-cascadelake-v1.sqfs",
        .size = 3395584,
        .sha256 = "abababababababababababababababababababababababababababababababab",
        .repository = "software.eessi.io",
        .eessi_version = "2026.06",
        .cpu_target = "x86_64/intel/cascadelake",
        .modules = &.{"Ninja/1.13.2-GCCcore-15.2.0"},
        .loaded = &.{ "EESSI/2026.06", "Ninja/1.13.2-GCCcore-15.2.0" },
        .spec = &.{ "/versions/2026.06/init/*", "/versions/2026.06/compat/linux/x86_64/*" },
        .eb_local = "3.6.0",
    };
    const text = try renderManifest(a, m);
    const back = try parseManifest(a, text);
    try testing.expectEqualStrings(m.image, back.image);
    try testing.expectEqual(m.size, back.size);
    try testing.expectEqualStrings(m.sha256, back.sha256);
    try testing.expectEqualStrings(m.cpu_target, back.cpu_target);
    try testing.expectEqual(m.spec.len, back.spec.len);
    for (m.spec, back.spec) |x, y| try testing.expectEqualStrings(x, y);
    for (m.loaded, back.loaded) |x, y| try testing.expectEqualStrings(x, y);
    try testing.expectError(error.NotManifest, parseManifest(a, "{\"schema_version\":1,\"kind\":\"doctor\"}"));
    try testing.expectError(error.NotManifest, parseManifest(a, "not json"));
}

test "the digest of a file is its SHA-256" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "eb-local-digest-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const path = try std.fs.path.join(a, &.{ dir, "f" });
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(fd, "abc");
    sys.close(fd);
    const d = try digestPath(path);
    try testing.expectEqual(@as(u64, 3), d.size);
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &d.hex);
}
