//! Providers, consumers and shadows: which installed trees bind to which other
//! trees, and which layer of the module path hides which. A module name
//! (NAME/VERSION) can be installed in the user prefix, a project prefix, the
//! site tree and the EESSI base; each installed tree is a provider. A tree
//! that records another provider's path or name is its consumer.
//!
//! Allocators passed in are arena-style: nothing returned is freed one piece
//! at a time.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const elfcheck = @import("elfcheck.zig");
const closure_plan = @import("closure_plan.zig");
const cpumask = @import("cpumask.zig");
const storage = @import("storage.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Version of `eb-local-bindings.json`, of the scan cache and of the JSON
/// `providers` and `consumers` print.
pub const schema_version: u32 = 1;
/// The record a build writes in `easybuild/` of each tree it installs.
pub const bindings_file = "eb-local-bindings.json";
/// The EESSI version assumed for a base tree when nothing else names one.
pub const default_eessi_version = "2026.06";
/// What names the provider's identity in a record: its path and the
/// modification time of its module file. A content digest reads every byte of
/// the tree, which an install, `env` and `providers` do not pay for.
pub const identity_basis = "path+module-file-mtime";

/// Where a provider lives. The order is the order of `MODULEPATH`, highest first.
pub const Layer = enum { user, project, other, site, base };

/// How a tree points at another module.
pub const Kind = enum {
    /// A DT_RPATH or DT_RUNPATH entry into the provider.
    rpath,
    /// A DT_NEEDED entry resolved into the provider.
    needed,
    /// A PT_INTERP path into the provider.
    interp,
    /// The module file loads the provider by name.
    module,
    /// The archived easyconfig lists it, and nothing else shows the link.
    declared,
    /// A script interpreter path into the provider.
    shebang,
    /// Another text file or symbolic link names the provider path.
    text,
};
const kind_n = std.enums.values(Kind).len;

/// What a change of provider means for a consumer. `bypass` is a tree that
/// binds by path to the base copy of a name a forwarder covers.
pub const Group = enum { bypass, path, name, built_in };

/// The label `consumers` prints for `g`.
pub fn groupLabel(g: Group) []const u8 {
    return switch (g) {
        .bypass => "bypasses the forwarder",
        .path => "bound by path",
        .name => "follows the name",
        .built_in => "built in",
    };
}

/// The kind is bound to a path, so removing or replacing the provider breaks it.
pub fn pathKind(k: Kind) bool {
    return switch (k) {
        .rpath, .needed, .interp, .shebang, .text => true,
        .module, .declared => false,
    };
}

/// How many files, or declarations, show one kind of link.
pub const KindCount = struct { kind: []const u8, count: u32 };

/// One provider a tree points at: by path (`root` set) or by name.
pub const Bind = struct {
    /// `NAME/VERSION`. For a name binding from an easyconfig, the version is the recipe's.
    module: []const u8,
    /// The provider's `.../software/NAME/VERSION` directory; null for a name binding.
    root: ?[]const u8 = null,
    /// The layer the provider was in when the record was made.
    layer: ?[]const u8 = null,
    /// Modification time of the provider's module file, when it had one.
    provider_mtime: ?i64 = null,
    kinds: []const KindCount,
};

/// `easybuild/eb-local-bindings.json`.
pub const Record = struct {
    schema_version: u32 = schema_version,
    module: []const u8,
    target: []const u8,
    identity: []const u8 = identity_basis,
    /// Content-change key of the tree when the record was written; see `fingerprint`.
    key: []const u8 = "",
    binds: []const Bind,
};

const CacheDoc = struct {
    schema_version: u32 = schema_version,
    root: []const u8,
    key: []const u8,
    binds: []const Bind,
};

/// A prefix (with `versions/` below it) or, with `is_tree`, one target tree.
pub const Source = struct {
    path: []const u8,
    layer: Layer,
    is_tree: bool = false,
};

/// A base tree to look in besides those the sources imply.
pub const BaseTarget = struct { version: []const u8, target: []const u8 };

/// The layers an invocation knows, highest first, and the base repository.
pub const Stack = struct {
    repo: []const u8,
    sources: []const Source,
    extra_bases: []const BaseTarget = &.{},
};

/// A provider root with its module name, both slices of the path given.
pub const Root = struct { path: []const u8, module: []const u8 };

/// The `.../software/linux/TARGET/software/NAME/VERSION` directory a path
/// lies in, or null.
pub fn providerRoot(path: []const u8) ?Root {
    const key = "/software/linux/";
    const at = std.mem.indexOf(u8, path, key) orelse return null;
    const sw_key = "/software/";
    const sw = std.mem.indexOfPos(u8, path, at + key.len, sw_key) orelse return null;
    const name_start = sw + sw_key.len;
    const rest = path[name_start..];
    const s1 = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (s1 == 0) return null;
    const after_name = rest[s1 + 1 ..];
    const s2 = std.mem.indexOfScalar(u8, after_name, '/') orelse after_name.len;
    if (s2 == 0) return null;
    const end = name_start + s1 + 1 + s2;
    return .{ .path = path[0..end], .module = path[name_start..end] };
}

/// The target tree a provider root lies in.
pub fn treeOfRoot(r: Root) []const u8 {
    const off = @intFromPtr(r.module.ptr) - @intFromPtr(r.path.ptr);
    return r.path[0 .. off - "/software/".len];
}

/// The module file of a provider root, as `<tree>/modules/all/NAME/VERSION.lua`.
fn moduleFileOf(a: Allocator, root: []const u8) ?[]const u8 {
    const r = providerRoot(root) orelse return null;
    return std.fmt.allocPrint(a, "{s}/modules/all/{s}.lua", .{ treeOfRoot(r), r.module }) catch null;
}

fn mtimeOf(path: []const u8) ?i64 {
    const st = fsx.statAt(fsx.cwd, path, true) catch return null;
    if (!st.isReg()) return null;
    return st.mtime.sec;
}

/// The layer of a path, by the sources and repository of `st`.
pub fn layerOf(st: Stack, path: []const u8) Layer {
    if (std.mem.indexOf(u8, path, "/host_injections/") != null) return .site;
    for (st.sources) |s| if (storage.under(path, s.path)) return s.layer;
    if (storage.under(path, st.repo)) return .base;
    // A CernVM-FS repository laid out as EESSI that is not the base is one a
    // site builds on it, as the build bot does with EESSI_CVMFS_REPO_OVERRIDE.
    if (cvmfsVersionsRepo(path) != null) return .site;
    return .other;
}

/// The root `/cvmfs/NAME` of a path in a CernVM-FS repository laid out as
/// EESSI, `/cvmfs/NAME/versions/...`; null for any other path.
pub fn cvmfsVersionsRepo(path: []const u8) ?[]const u8 {
    const pre = "/cvmfs/";
    if (!std.mem.startsWith(u8, path, pre)) return null;
    const slash = std.mem.indexOfScalarPos(u8, path, pre.len, '/') orelse return null;
    if (slash == pre.len) return null;
    if (!std.mem.startsWith(u8, path[slash..], "/versions/")) return null;
    return path[0..slash];
}

/// The target tree of a `MODULEPATH` entry `TREE/modules/all` when TREE is a
/// `.../software/linux/TARGET` tree of a CernVM-FS repository laid out as
/// EESSI other than `repo`: a site repository whose modules the shell sees.
pub fn siteCvmfsTree(dir: []const u8, repo: []const u8) ?[]const u8 {
    const d = std.mem.trimEnd(u8, dir, "/");
    const suffix = "/modules/all";
    if (!std.mem.endsWith(u8, d, suffix)) return null;
    const tree = d[0 .. d.len - suffix.len];
    const root = cvmfsVersionsRepo(tree) orelse return null;
    if (storage.under(tree, repo) or std.mem.eql(u8, root, std.mem.trimEnd(u8, repo, "/"))) return null;
    if (std.mem.indexOf(u8, tree, "/software/linux/") == null) return null;
    return tree;
}

// ---- forwarders -----------------------------------------------------------

/// Where the target of a forwarder lies.
pub const TargetKind = enum {
    /// Below the base repository.
    base,
    /// A hidden generation, `software/NAME/.VERSION.ID`, in the same tree.
    generation,
    /// Anywhere else.
    other,
};

/// A module a local layer forwards: `software/NAME/VERSION` is a symbolic
/// link, so a consumer built in that layer records the local path and follows
/// the link when it is retargeted.
pub const Forwarder = struct {
    module: []const u8,
    layer: Layer,
    /// The target tree the link is in.
    tree: []const u8,
    /// The CPU target of `tree`; empty for a site tree.
    target: []const u8,
    /// The live path, `<tree>/software/NAME/VERSION`.
    link: []const u8,
    /// The text of the link.
    link_text: []const u8,
    /// The link text made absolute and normalised, without following any further link.
    resolved: []const u8,
    target_kind: TargetKind,
    target_present: bool,
    module_file: []const u8,
    module_present: bool,
    /// The `local root` the module file names.
    module_root: ?[]const u8,
    /// The base copy consumers can bind to instead of the link: the target
    /// itself for a base target, the same name in the base of the same CPU
    /// target for a generation that the base also has.
    base_root: ?[]const u8,

    /// The module file names the live path as its root.
    pub fn rootNamesLink(f: Forwarder) bool {
        const r = f.module_root orelse return false;
        return std.mem.eql(u8, std.mem.trimEnd(u8, r, "/"), f.link);
    }
};

/// The label of a target kind, as `providers` prints and `--json` carries it.
pub fn targetKindLabel(k: TargetKind) []const u8 {
    return @tagName(k);
}

/// The `local root = "..."` a module file names, or null.
fn moduleRootOf(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "local ")) line = std.mem.trimStart(u8, line["local ".len..], " \t");
        if (!std.mem.startsWith(u8, line, "root")) continue;
        var rest = std.mem.trimStart(u8, line["root".len..], " \t");
        if (rest.len == 0 or rest[0] != '=') continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t");
        if (rest.len < 2 or (rest[0] != '"' and rest[0] != '\'')) continue;
        const close = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse continue;
        return rest[1..close];
    }
    return null;
}

fn realOf(a: Allocator, path: []const u8) ?[]const u8 {
    var buf: [sys.path_max]u8 = undefined;
    const real = fsx.realpath(fsx.cwd, path, &buf) catch return null;
    return a.dupe(u8, real) catch null;
}

/// `target` in the spelling of the tree or of the repository when it names a
/// place in one of them by another path, such as one through a symbolic link
/// to the mount; `target` itself otherwise. A link written as
/// /scratch/p/software/val/.1.0.g1 in a tree known as /data/fs1/p is the
/// generation /data/fs1/p/software/val/.1.0.g1.
fn spelledAs(a: Allocator, target: []const u8, own_dir: []const u8, repo: []const u8) []const u8 {
    const parent = std.fs.path.dirname(target) orelse return target;
    if (std.mem.eql(u8, parent, own_dir) or storage.under(target, repo)) return target;
    const real_parent = realOf(a, parent) orelse return target;
    if (realOf(a, own_dir)) |real_own| {
        if (std.mem.eql(u8, real_parent, real_own))
            return std.fs.path.join(a, &.{ own_dir, std.fs.path.basename(target) }) catch target;
    }
    const real_repo = realOf(a, repo) orelse return target;
    const real_target = std.fs.path.join(a, &.{ real_parent, std.fs.path.basename(target) }) catch return target;
    if (!storage.under(real_target, real_repo)) return target;
    return std.fmt.allocPrint(a, "{s}{s}", .{ repo, real_target[real_repo.len..] }) catch target;
}

fn readLinkText(a: Allocator, abs: []const u8) ?[]const u8 {
    var zb: [sys.path_max:0]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const zp = sys.z(&zb, abs) catch return null;
    const n: isize = @bitCast(linux.readlinkat(linux.AT.FDCWD, zp.ptr, &buf, buf.len));
    if (n <= 0 or n >= buf.len) return null;
    return a.dupe(u8, buf[0..@intCast(n)]) catch null;
}

/// The forwarder at `<tree_root>/software/MODULE`, or null when that path is
/// not a symbolic link. `version` is the EESSI version of the tree, empty for
/// a tree outside `versions/`.
pub fn forwarderAt(a: Allocator, st: Stack, tree_root: []const u8, target: []const u8, version: []const u8, layer: Layer, module: []const u8) ?Forwarder {
    const link = std.fs.path.join(a, &.{ tree_root, "software", module }) catch return null;
    const s0 = fsx.statAt(fsx.cwd, link, false) catch return null;
    if (!s0.isLink()) return null;
    const text = readLinkText(a, link) orelse return null;
    const dir = std.fs.path.dirname(link) orelse "/";
    const full = if (text[0] == '/') text else (std.fs.path.join(a, &.{ dir, text }) catch return null);
    const lexical = normalized(a, full) orelse full;

    const slash = std.mem.indexOfScalar(u8, module, '/') orelse return null;
    const gen_prefix = std.fmt.allocPrint(a, ".{s}.", .{module[slash + 1 ..]}) catch return null;
    const own_dir = std.fs.path.join(a, &.{ tree_root, "software", module[0..slash] }) catch return null;
    const resolved = spelledAs(a, lexical, own_dir, st.repo);
    const parent = std.fs.path.dirname(resolved) orelse "";
    const kind: TargetKind = if (storage.under(resolved, st.repo))
        .base
    else if (std.mem.eql(u8, parent, own_dir) and std.mem.startsWith(u8, std.fs.path.basename(resolved), gen_prefix))
        .generation
    else
        .other;

    var base_root: ?[]const u8 = null;
    switch (kind) {
        .base => if (providerRoot(resolved)) |r| {
            if (std.mem.eql(u8, r.path, resolved)) base_root = resolved;
        },
        .generation => if (version.len > 0 and target.len > 0) {
            const cand = std.fmt.allocPrint(a, "{s}/versions/{s}/software/linux/{s}/software/{s}", .{ st.repo, version, target, module }) catch null;
            if (cand) |c| if (fsx.statAt(fsx.cwd, c, true)) |cs| {
                if (cs.isDir()) base_root = c;
            } else |_| {};
        },
        .other => {},
    }

    const mf = std.fmt.allocPrint(a, "{s}/modules/all/{s}.lua", .{ tree_root, module }) catch return null;
    var module_root: ?[]const u8 = null;
    var module_present = false;
    if (readSmall(a, mf)) |mtext| {
        module_present = true;
        module_root = moduleRootOf(mtext);
    }
    const target_present = if (fsx.statAt(fsx.cwd, resolved, true)) |_| true else |_| false;
    return .{
        .module = module,
        .layer = layer,
        .tree = tree_root,
        .target = target,
        .link = link,
        .link_text = text,
        .resolved = resolved,
        .target_kind = kind,
        .target_present = target_present,
        .module_file = mf,
        .module_present = module_present,
        .module_root = module_root,
        .base_root = base_root,
    };
}

/// The forwarders of one target tree, by module name. Directory listings and
/// `readlink` only: no file below an install is read.
pub fn forwardersOf(a: Allocator, st: Stack, t: Tree) []const Forwarder {
    var out: std.ArrayList(Forwarder) = .empty;
    const software = std.fs.path.join(a, &.{ t.abs_root, "software" }) catch return out.items;
    const sfd = fsx.openDir(fsx.cwd, software, false) catch return out.items;
    defer sys.close(sfd);
    var names: std.ArrayList([]const u8) = .empty;
    var it = fsx.DirIter.init(a, sfd) catch return out.items;
    while (it.next() catch null) |e| {
        if (e.name.len == 0 or e.name[0] == '.') continue;
        const s1 = fsx.statAt(sfd, e.name, false) catch continue;
        if (s1.isDir()) names.append(a, a.dupe(u8, e.name) catch continue) catch {};
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    for (names.items) |name| {
        const nfd = fsx.openDir(sfd, name, false) catch continue;
        defer sys.close(nfd);
        var vit = fsx.DirIter.init(a, nfd) catch continue;
        var versions: std.ArrayList([]const u8) = .empty;
        while (vit.next() catch null) |v| {
            if (v.name.len == 0 or v.name[0] == '.') continue;
            const s2 = fsx.statAt(nfd, v.name, false) catch continue;
            if (s2.isLink()) versions.append(a, a.dupe(u8, v.name) catch continue) catch {};
        }
        std.mem.sort([]const u8, versions.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        for (versions.items) |ver| {
            const module = std.fmt.allocPrint(a, "{s}/{s}", .{ name, ver }) catch continue;
            if (forwarderAt(a, st, t.abs_root, t.target, t.version, t.source.layer, module)) |f| out.append(a, f) catch {};
        }
    }
    return out.items;
}

/// The forwarders of every non-base tree of `st`, restricted to `target`.
pub fn listForwarders(a: Allocator, st: Stack, target: ?[]const u8) []const Forwarder {
    var out: std.ArrayList(Forwarder) = .empty;
    for (trees(a, st, target)) |t| out.appendSlice(a, forwardersOf(a, st, t)) catch {};
    return out.items;
}

/// The versions of `name` the base tree of EESSI `version` and CPU `target`
/// has as directories below `software/NAME`, as `NAME/VERSION`, sorted.
/// Hidden directories (generations) are left out.
pub fn baseModulesOf(a: Allocator, st: Stack, version: []const u8, target: []const u8, name: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const dir = std.fmt.allocPrint(a, "{s}/versions/{s}/software/linux/{s}/software/{s}", .{ st.repo, version, target, name }) catch return out.items;
    const dfd = fsx.openDir(fsx.cwd, dir, false) catch return out.items;
    defer sys.close(dfd);
    var it = fsx.DirIter.init(a, dfd) catch return out.items;
    while (it.next() catch null) |e| {
        if (e.name.len == 0 or e.name[0] == '.') continue;
        const s1 = fsx.statAt(dfd, e.name, true) catch continue;
        if (!s1.isDir()) continue;
        out.append(a, std.fmt.allocPrint(a, "{s}/{s}", .{ name, e.name }) catch continue) catch {};
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.items;
}

/// A target tree holds an install of its own: a real directory below
/// `software/NAME`, not a forwarder and not a hidden generation.
pub fn treeHasInstalls(a: Allocator, tree_root: []const u8) bool {
    const software = std.fs.path.join(a, &.{ tree_root, "software" }) catch return false;
    const sfd = fsx.openDir(fsx.cwd, software, false) catch return false;
    defer sys.close(sfd);
    var it = fsx.DirIter.init(a, sfd) catch return false;
    while (it.next() catch null) |e| {
        if (e.name.len == 0 or e.name[0] == '.') continue;
        const nfd = fsx.openDir(sfd, e.name, false) catch continue;
        defer sys.close(nfd);
        var vit = fsx.DirIter.init(a, nfd) catch continue;
        while (vit.next() catch null) |v| {
            if (v.name.len == 0 or v.name[0] == '.') continue;
            const s2 = fsx.statAt(nfd, v.name, false) catch continue;
            if (s2.isDir()) return true;
        }
    }
    return false;
}

/// `path` with every regular-expression metacharacter escaped.
pub fn regexEscape(a: Allocator, path: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |ch| {
        if (std.mem.indexOfScalar(u8, "\\.+*?()[]{}|^$", ch) != null) out.append(a, '\\') catch return path;
        out.append(a, ch) catch return path;
    }
    return out.items;
}

/// The regular expressions that make EasyBuild's RPATH wrapper skip the base
/// directory of each forwarded module, comma separated, or "" when there is
/// none. A base root with a comma in it cannot go in a comma-separated list
/// and is left out.
pub fn rpathFilterAdd(a: Allocator, fwds: []const Forwarder) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for (fwds) |f| {
        const root = f.base_root orelse continue;
        if (std.mem.indexOfScalar(u8, root, ',') != null) continue;
        var dup = false;
        for (seen.items) |x| if (std.mem.eql(u8, x, root)) {
            dup = true;
        };
        if (dup) continue;
        seen.append(a, root) catch continue;
        if (out.items.len > 0) out.append(a, ',') catch {};
        out.appendSlice(a, regexEscape(a, root)) catch {};
        out.appendSlice(a, "/.*") catch {};
    }
    return out.items;
}

/// The value `EASYBUILD_RPATH_FILTER` takes: `current` (EasyBuild's defaults
/// when none is set) followed by the expressions of `add`.
pub fn rpathFilterValue(a: Allocator, current: ?[]const u8, add: []const u8) []const u8 {
    if (add.len == 0) return current orelse "";
    const base = current orelse "/lib.*,/usr.*";
    if (base.len == 0) return add;
    return std.fmt.allocPrint(a, "{s},{s}", .{ base, add }) catch add;
}

/// A tree of `inst` sees the forwarder `f`: the same target tree, in the
/// forwarder's layer or one above it.
fn sees(inst: Installed, f: Forwarder) bool {
    if (!std.mem.eql(u8, inst.target, f.target)) return false;
    if (layerRank(inst.layer) > layerRank(f.layer)) return false;
    return !std.mem.eql(u8, inst.root, f.link);
}

fn bindTo(inst: Installed, root: []const u8) ?Bind {
    for (inst.binds) |b| if (b.root) |r| {
        if (std.mem.eql(u8, r, root)) return b;
    };
    return null;
}

/// The bind holds at least one kind that names a path, so removing or
/// replacing the provider breaks the tree.
pub fn bindPath(b: Bind) bool {
    for (b.kinds) |k| if (pathKind(std.meta.stringToEnum(Kind, k.kind) orelse continue)) return true;
    return false;
}

fn bindKind(b: Bind, kind: Kind) u32 {
    var n: u32 = 0;
    for (b.kinds) |k| if (std.mem.eql(u8, k.kind, @tagName(kind))) {
        n += k.count;
    };
    return n;
}

/// `inst` binds by path to the base copy `f` covers and does not load it
/// through the link. The run-path order decides: `needed` is attributed to
/// the first directory that holds the soname, so a tree whose `needed`
/// resolves into the base copy loads from it even when the link is in its
/// run path too. A tree that names both and has no `needed` evidence to tell
/// them apart counts as following the link.
pub fn bypasses(inst: Installed, f: Forwarder) bool {
    const base_root = f.base_root orelse return false;
    if (!sees(inst, f)) return false;
    const base = bindTo(inst, base_root) orelse return false;
    if (!bindPath(base)) return false;
    const local = bindTo(inst, f.link) orelse return true;
    if (!bindPath(local)) return true;
    return bindKind(base, .needed) > 0;
}

/// What `consumers` counts for a forwarded name.
pub const Coverage = struct {
    /// Trees that load it through the forwarder.
    through: u32 = 0,
    /// Trees that bind to the base copy directly: a rebuild follows a switch.
    direct: u32 = 0,
    /// Trees that follow the name only.
    name: u32 = 0,
    /// Trees that declare it without path evidence.
    built_in: u32 = 0,
};

/// The coverage of one forwarder from the consumers of its link and of its
/// base copy. A tree counts once, as a bypass first, then as loading through
/// the link, then by name, then as declared.
pub fn coverage(a: Allocator, of_link: []const Consumer, of_base: []const Consumer) Coverage {
    var seen: std.ArrayList([]const u8) = .empty;
    var c: Coverage = .{};
    for (of_base) |cn| {
        if (cn.group != .bypass) continue;
        seen.append(a, cn.root) catch {};
        c.direct += 1;
    }
    for ([_]Group{ .path, .name, .built_in }) |g| for (of_link) |cn| {
        if (cn.group != g) continue;
        var dup = false;
        for (seen.items) |x| if (std.mem.eql(u8, x, cn.root)) {
            dup = true;
        };
        if (dup) continue;
        seen.append(a, cn.root) catch {};
        switch (g) {
            .path => c.through += 1,
            .name => c.name += 1,
            .built_in => c.built_in += 1,
            .bypass => {},
        }
    };
    return c;
}

// ---- scanning -------------------------------------------------------------

const max_text: u64 = 1 << 20;

const FileHit = struct { root: []const u8, kind: Kind };

const Acc = struct {
    arena: Allocator,
    self_root: []const u8,
    map: std.StringHashMapUnmanaged([kind_n]u32) = .empty,

    fn put(acc: *Acc, root: []const u8, kind: Kind) void {
        const gop = acc.map.getOrPut(acc.arena, root) catch return;
        if (!gop.found_existing) {
            gop.key_ptr.* = acc.arena.dupe(u8, root) catch root;
            gop.value_ptr.* = std.mem.zeroes([kind_n]u32);
        }
        gop.value_ptr.*[@backingInt(kind)] += 1;
    }
};

/// The distinct (root, kind) pairs one file shows.
const FileSet = struct {
    a: Allocator,
    hits: std.ArrayList(FileHit) = .empty,

    fn add(fs: *FileSet, acc: *const Acc, root: []const u8, kind: Kind) void {
        if (std.mem.eql(u8, root, acc.self_root)) return;
        for (fs.hits.items) |h| if (h.kind == kind and std.mem.eql(u8, h.root, root)) return;
        fs.hits.append(fs.a, .{ .root = root, .kind = kind }) catch {};
    }
};

fn pathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '/' or c == '.' or c == '_' or c == '-' or c == '+' or c == '~' or c == '@';
}

fn normalized(a: Allocator, p: []const u8) ?[]const u8 {
    return fsx.normPath(a, p) catch null;
}

fn elfRefs(acc: *const Acc, fs: *FileSet, elf: elfcheck.Elf, file_abs: []const u8) void {
    const a = fs.a;
    const origin = std.fs.path.dirname(file_abs) orelse "/";
    const tokens = elfcheck.tokensFor(elf.bits, elf.machine);
    // Both run paths name their providers. The search for a needed library
    // takes DT_RPATH only when the file has no DT_RUNPATH, as the loader does.
    var lists: [2]?[]const []const u8 = .{ null, null };
    for ([_]?[]const u8{ elf.runpath, elf.rpath }, &lists) |rp, *list| {
        const entries = (elfcheck.runPathDirs(a, rp, origin, tokens) catch continue) orelse continue;
        var dirs: std.ArrayList([]const u8) = .empty;
        for (entries) |raw| {
            const p = std.mem.trim(u8, raw, " \t");
            if (p.len == 0 or p[0] != '/') continue;
            const norm = normalized(a, p) orelse continue;
            if (providerRoot(norm)) |r| fs.add(acc, r.path, .rpath);
            dirs.append(a, norm) catch {};
        }
        list.* = dirs.items;
    }
    if (elf.interp) |ip| if (normalized(a, ip)) |norm| {
        if (providerRoot(norm)) |r| fs.add(acc, r.path, .interp);
    };
    for (elf.needed) |so| {
        if (std.mem.indexOfScalar(u8, so, '/') != null) {
            const expanded = elfcheck.expandOrigin(a, so, origin) catch continue;
            const norm = normalized(a, expanded) orelse continue;
            if (providerRoot(norm)) |r| fs.add(acc, r.path, .needed);
            continue;
        }
        if (closure_plan.isCoreAbiSoname(so)) continue;
        // The loader takes the soname from the first run-path directory that
        // holds it, so that directory alone names the provider. A directory
        // outside every provider that holds it ends the search unattributed.
        const hit = elfcheck.resolveNeeded(so, .{ .runpath = lists[0], .rpath = lists[1] }, .any) orelse continue;
        if (providerRoot(hit.dir)) |r| fs.add(acc, r.path, .needed);
    }
}

fn textRefs(acc: *const Acc, fs: *FileSet, bytes: []const u8) void {
    var body = bytes;
    if (std.mem.startsWith(u8, bytes, "#!")) {
        const eol = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
        const line = std.mem.trim(u8, bytes[2..eol], " \t\r");
        const end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        if (end > 0 and line[0] == '/') {
            if (normalized(fs.a, line[0..end])) |norm| {
                if (providerRoot(norm)) |r| fs.add(acc, r.path, .shebang);
            }
        }
        body = bytes[eol..];
    }
    const key = "/software/linux/";
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, body, pos, key)) |i| {
        var s = i;
        while (s > 0 and pathChar(body[s - 1])) s -= 1;
        var e = i + key.len;
        while (e < body.len and pathChar(body[e])) e += 1;
        pos = e;
        if (body[s] != '/') continue;
        if (normalized(fs.a, body[s..e])) |norm| {
            if (providerRoot(norm)) |r| fs.add(acc, r.path, .text);
        }
    }
}

fn linkRefs(acc: *const Acc, fs: *FileSet, abs: []const u8) void {
    var zb: [sys.path_max:0]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const zp = sys.z(&zb, abs) catch return;
    const n: isize = @bitCast(linux.readlinkat(linux.AT.FDCWD, zp.ptr, &buf, buf.len));
    if (n <= 0 or n >= buf.len) return;
    const target = buf[0..@intCast(n)];
    const full = if (target[0] == '/') fs.a.dupe(u8, target) catch return else blk: {
        const dir = std.fs.path.dirname(abs) orelse "/";
        break :blk std.fs.path.join(fs.a, &.{ dir, target }) catch return;
    };
    if (normalized(fs.a, full)) |norm| {
        if (providerRoot(norm)) |r| fs.add(acc, r.path, .text);
    }
}

fn dependsMatch(have: []const u8, dep_name: []const u8, dep_version: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, have, '/') orelse return false;
    if (!std.mem.eql(u8, have[0..slash], dep_name)) return false;
    const ver = have[slash + 1 ..];
    if (std.mem.eql(u8, ver, dep_version)) return true;
    return std.mem.startsWith(u8, ver, dep_version) and ver.len > dep_version.len and ver[dep_version.len] == '-';
}

fn readSmall(a: Allocator, path: []const u8) ?[]u8 {
    const f = fsx.openRegular(fsx.cwd, path, false) catch return null;
    defer sys.close(f.fd);
    return fsx.readAll(a, f.fd, @intCast(max_text)) catch null;
}

fn kindIndex(name: []const u8) usize {
    const k = std.meta.stringToEnum(Kind, name) orelse return kind_n;
    return @backingInt(k);
}

fn kindCounts(a: Allocator, counts: [kind_n]u32) []const KindCount {
    var out: std.ArrayList(KindCount) = .empty;
    for (std.enums.values(Kind)) |k| {
        const n = counts[@backingInt(k)];
        if (n > 0) out.append(a, .{ .kind = @tagName(k), .count = n }) catch {};
    }
    return out.items;
}

/// What the tree `<tree>/software/NAME/VERSION` points at: by path, from its
/// ELF files, scripts, text files and symbolic links; by name, from its module
/// file and archived easyconfig. The result is sorted: path bindings by root,
/// then name bindings by module.
pub fn scanTree(a: Allocator, st: Stack, tree: []const u8, module: []const u8) []Bind {
    const self_root = std.fs.path.join(a, &.{ tree, "software", module }) catch return &.{};
    var scan_arena = std.heap.ArenaAllocator.init(a);
    const sa = scan_arena.allocator();
    var file_arena = std.heap.ArenaAllocator.init(a);
    defer file_arena.deinit();
    var acc: Acc = .{ .arena = sa, .self_root = self_root };

    var stack: std.ArrayList([]const u8) = .empty;
    if (fsx.statAt(fsx.cwd, self_root, false)) |s0| {
        if (s0.isDir()) stack.append(sa, self_root) catch {};
    } else |_| {}
    while (stack.pop()) |dir| {
        const dfd = fsx.openDir(fsx.cwd, dir, false) catch continue;
        defer sys.close(dfd);
        var it = fsx.DirIter.init(sa, dfd) catch continue;
        while (it.next() catch null) |e| {
            if (std.mem.eql(u8, dir, self_root) and std.mem.eql(u8, e.name, "easybuild")) continue;
            const abs = std.fs.path.join(sa, &.{ dir, e.name }) catch continue;
            const s1 = fsx.statAt(dfd, e.name, false) catch continue;
            _ = file_arena.reset(.retain_capacity);
            var fs: FileSet = .{ .a = file_arena.allocator() };
            if (s1.isDir()) {
                stack.append(sa, abs) catch {};
                continue;
            } else if (s1.isLink()) {
                linkRefs(&acc, &fs, abs);
            } else if (s1.isReg() and s1.size >= 4) {
                const rf = fsx.openRegular(dfd, e.name, false) catch continue;
                defer sys.close(rf.fd);
                var hdr: [4]u8 = undefined;
                const n = sys.read(rf.fd, &hdr) catch continue;
                if (n == 4 and std.mem.eql(u8, &hdr, "\x7fELF")) {
                    _ = linux.lseek(rf.fd, 0, linux.SEEK.SET);
                    if (elfcheck.parse(fs.a, rf.fd)) |elf| elfRefs(&acc, &fs, elf, abs) else |_| {}
                } else if (s1.size <= max_text) {
                    _ = linux.lseek(rf.fd, 0, linux.SEEK.SET);
                    if (fsx.readAll(fs.a, rf.fd, @intCast(max_text))) |bytes| textRefs(&acc, &fs, bytes) else |_| {}
                }
            } else continue;
            for (fs.hits.items) |h| acc.put(h.root, h.kind);
        }
    }

    var out: std.ArrayList(Bind) = .empty;
    var it = acc.map.iterator();
    while (it.next()) |kv| {
        const root = kv.key_ptr.*;
        const r = providerRoot(root) orelse continue;
        out.append(a, .{
            .module = a.dupe(u8, r.module) catch continue,
            .root = a.dupe(u8, root) catch continue,
            .layer = @tagName(layerOf(st, root)),
            .provider_mtime = if (moduleFileOf(a, root)) |mf| mtimeOf(mf) else null,
            .kinds = kindCounts(a, kv.value_ptr.*),
        }) catch {};
    }
    scan_arena.deinit();
    std.mem.sort(Bind, out.items, {}, struct {
        fn lt(_: void, x: Bind, y: Bind) bool {
            return std.mem.order(u8, x.root.?, y.root.?) == .lt;
        }
    }.lt);

    // Name bindings: the module file's loads, then easyconfig dependencies
    // that neither a load nor a path shows.
    var names: std.ArrayList(Bind) = .empty;
    const modfile = std.fmt.allocPrint(a, "{s}/modules/all/{s}.lua", .{ tree, module }) catch return out.items;
    if (readSmall(a, modfile)) |text| {
        if (closure_plan.parseLuaModuleDeps(a, text)) |deps| {
            for (deps) |d| {
                if (std.mem.eql(u8, d, module)) continue;
                names.append(a, nameBind(a, d, .module)) catch {};
            }
        } else |_| {}
    }
    const eb_dir = std.fs.path.join(a, &.{ self_root, "easybuild" }) catch return out.items;
    if (fsx.openDir(fsx.cwd, eb_dir, false)) |efd| {
        defer sys.close(efd);
        var eit = fsx.DirIter.init(a, efd) catch return finish(a, out, names);
        while (eit.next() catch null) |e| {
            if (!std.mem.endsWith(u8, e.name, ".eb")) continue;
            const path = std.fs.path.join(a, &.{ eb_dir, e.name }) catch continue;
            const text = readSmall(a, path) orelse continue;
            const deps = closure_plan.parseEasyconfigDeps(a, text) catch continue;
            const builds = closure_plan.parseEasyconfigBuildDeps(a, text) catch continue;
            for ([_][]const closure_plan.EbDepTuple{ deps, builds }) |list| for (list) |d| {
                if (declaredSeen(out.items, names.items, d.name, d.version)) continue;
                const full = std.fmt.allocPrint(a, "{s}/{s}", .{ d.name, d.version }) catch continue;
                names.append(a, nameBind(a, full, .declared)) catch {};
            };
        }
    } else |_| {}
    return finish(a, out, names);
}

fn nameBind(a: Allocator, module: []const u8, kind: Kind) Bind {
    const ks = a.alloc(KindCount, 1) catch return .{ .module = module, .kinds = &.{} };
    ks[0] = .{ .kind = @tagName(kind), .count = 1 };
    return .{ .module = module, .kinds = ks };
}

fn declaredSeen(paths: []const Bind, names: []const Bind, name: []const u8, version: []const u8) bool {
    for ([_][]const Bind{ paths, names }) |list| for (list) |b| {
        if (dependsMatch(b.module, name, version)) return true;
    };
    return false;
}

fn finish(a: Allocator, paths: std.ArrayList(Bind), names: std.ArrayList(Bind)) []Bind {
    std.mem.sort(Bind, names.items, {}, struct {
        fn lt(_: void, x: Bind, y: Bind) bool {
            return std.mem.order(u8, x.module, y.module) == .lt;
        }
    }.lt);
    var all: std.ArrayList(Bind) = .empty;
    all.appendSlice(a, paths.items) catch {};
    all.appendSlice(a, names.items) catch {};
    return all.items;
}

/// The text of a bindings record, one deterministic document.
pub fn recordJson(a: Allocator, module: []const u8, target: []const u8, key: []const u8, binds: []const Bind) []const u8 {
    return render(a, Record{ .module = module, .target = target, .key = key, .binds = binds });
}

fn render(a: Allocator, value: anytype) []const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &out.writer) catch return "";
    out.writer.writeAll("\n") catch return "";
    return out.toOwnedSlice() catch "";
}

/// Write the record of the tree `<tree>/software/NAME/VERSION` into its
/// `easybuild/` directory. The directory mode is restored afterwards, as
/// EasyBuild leaves an installation read-only. False when it cannot be written.
pub fn writeRecord(a: Allocator, st: Stack, tree: []const u8, module: []const u8, target: []const u8) bool {
    const eb_dir = std.fs.path.join(a, &.{ tree, "software", module, "easybuild" }) catch return false;
    const dstat = fsx.statAt(fsx.cwd, eb_dir, false) catch return false;
    if (!dstat.isDir()) return false;
    const key = fingerprint(a, tree, module, .record);
    const text = recordJson(a, module, target, &key, scanTree(a, st, tree, module));
    if (text.len == 0) return false;
    const path = std.fs.path.join(a, &.{ eb_dir, bindings_file }) catch return false;
    setMode(eb_dir, dstat.perm() | 0o200);
    const ok = cpumask.writeFile(a, path, text, 0o644);
    setMode(eb_dir, dstat.perm());
    return ok;
}

fn setMode(path: []const u8, mode: u32) void {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch return;
    _ = linux.fchmodat(linux.AT.FDCWD, z.ptr, @as(linux.mode_t, @intCast(mode)));
}

// ---- load, with the scan cache --------------------------------------------

/// Where a tree's bindings came from.
pub const Via = enum { file, cache, scan };

/// Which fields of a file go into a tree fingerprint.
pub const KeyKind = enum {
    /// Relative path, size, modification time and link target: what survives a
    /// copy that keeps times, a chmod, an ACL change and sealing.
    record,
    /// The record fields plus change time and mode: any inode change.
    scan,
};

/// One installed tree and what it points at.
pub const Installed = struct {
    module: []const u8,
    root: []const u8,
    layer: Layer,
    target: []const u8,
    binds: []const Bind,
    via: Via,
    /// The tree has a record whose key no longer matches the tree.
    record_stale: bool = false,
};

fn mix(fold: *[32]u8, rel: []const u8, s: fsx.Stat, kind: KeyKind, link: []const u8) void {
    var h = Sha256.init(.{});
    h.update(rel);
    h.update("\x00");
    h.update(link);
    h.update("\x00");
    const symlink = link.len > 0;
    const nums = [_]i64{ @intCast(s.size), if (symlink) 0 else s.mtime.sec, if (symlink) 0 else s.mtime.nsec };
    h.update(std.mem.sliceAsBytes(&nums));
    if (kind == .scan) {
        const more = [_]i64{ s.ctime.sec, s.ctime.nsec, @as(i64, s.mode) };
        h.update(std.mem.sliceAsBytes(&more));
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    for (fold, d) |*f, b| f.* ^= b;
}

fn linkText(buf: []u8, dfd: sys.fd_t, name: []const u8, s: fsx.Stat) []const u8 {
    if (s.mode & fsx.S.IFMT != fsx.S.IFLNK) return "";
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, name) catch return "?";
    const n: isize = @bitCast(linux.readlinkat(dfd, zp.ptr, buf.ptr, buf.len));
    if (n < 0) return "?";
    return buf[0..@intCast(n)];
}

/// The key of a tree: a SHA-256 of an order-independent fold over
/// the size and modification time of every file, and the target of every
/// symbolic link, below `<tree>/software/NAME/VERSION` other than its
/// `easybuild/` directory, of the `.eb` files in that directory, and of the
/// module file. With `.scan` the change time and mode of each file go in as
/// well. It reads no file content and costs one `lstat` for each file: a
/// change to a file, an added or removed file, or a changed link target
/// changes the key.
pub fn fingerprint(a: Allocator, tree: []const u8, module: []const u8, kind: KeyKind) [64]u8 {
    var fold = std.mem.zeroes([32]u8);
    var count: u64 = 0;
    const self_root = std.fs.path.join(a, &.{ tree, "software", module }) catch return std.mem.zeroes([64]u8);
    var stack: std.ArrayList([]const u8) = .empty;
    stack.append(a, self_root) catch {};
    while (stack.pop()) |dir| {
        const dfd = fsx.openDir(fsx.cwd, dir, false) catch continue;
        defer sys.close(dfd);
        var it = fsx.DirIter.init(a, dfd) catch continue;
        while (it.next() catch null) |e| {
            const top = std.mem.eql(u8, dir, self_root);
            const s1 = fsx.statAt(dfd, e.name, false) catch continue;
            if (top and std.mem.eql(u8, e.name, "easybuild")) {
                efingerprint(a, dir, &fold, &count, kind);
                continue;
            }
            const abs = std.fs.path.join(a, &.{ dir, e.name }) catch continue;
            if (s1.isDir()) {
                stack.append(a, abs) catch {};
                continue;
            }
            var lb: [sys.path_max]u8 = undefined;
            mix(&fold, abs[self_root.len..], s1, kind, linkText(&lb, dfd, e.name, s1));
            count += 1;
        }
    }
    if (std.fmt.allocPrint(a, "{s}/modules/all/{s}.lua", .{ tree, module })) |mf| {
        if (fsx.statAt(fsx.cwd, mf, true)) |ms| {
            mix(&fold, "MODULE", ms, kind, "");
            count += 1;
        } else |_| {}
    } else |_| {}
    var h = Sha256.init(.{});
    h.update(&fold);
    h.update(std.mem.asBytes(&count));
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

fn efingerprint(a: Allocator, self_root_dir: []const u8, fold: *[32]u8, count: *u64, kind: KeyKind) void {
    const eb = std.fs.path.join(a, &.{ self_root_dir, "easybuild" }) catch return;
    const dfd = fsx.openDir(fsx.cwd, eb, false) catch return;
    defer sys.close(dfd);
    var it = fsx.DirIter.init(a, dfd) catch return;
    while (it.next() catch null) |e| {
        if (!std.mem.endsWith(u8, e.name, ".eb")) continue;
        const s1 = fsx.statAt(dfd, e.name, false) catch continue;
        var rel: [sys.path_max]u8 = undefined;
        const name = std.fmt.bufPrint(&rel, "easybuild/{s}", .{e.name}) catch continue;
        mix(fold, name, s1, kind, "");
        count.* += 1;
    }
}

fn cachePath(a: Allocator, cache_dir: []const u8, root: []const u8) []const u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(root, &d, .{});
    const hex = std.fmt.bytesToHex(d[0..16].*, .lower);
    return std.fmt.allocPrint(a, "{s}/{s}.json", .{ cache_dir, &hex }) catch "";
}

/// The bindings of one tree: its record when it has one; else the scan cache
/// when the tree's fingerprint still matches; else a scan, whose result is
/// cached in `cache_dir` unless `write_cache` is false. A cache directory that cannot be written is added
/// to `unwritable` once.
pub fn loadBinds(
    a: Allocator,
    st: Stack,
    tree: []const u8,
    module: []const u8,
    cache_dir: []const u8,
    write_cache: bool,
    unwritable: *std.ArrayList([]const u8),
) struct { binds: []const Bind, via: Via, record_stale: bool = false } {
    const root = std.fs.path.join(a, &.{ tree, "software", module }) catch return .{ .binds = &.{}, .via = .scan };
    const rec_path = std.fs.path.join(a, &.{ root, "easybuild", bindings_file }) catch "";
    var stale = false;
    if (readSmall(a, rec_path)) |text| {
        if (std.json.parseFromSlice(Record, a, text, .{ .ignore_unknown_fields = true })) |p| {
            if (p.value.schema_version == schema_version) {
                const rk = fingerprint(a, tree, module, .record);
                if (std.mem.eql(u8, p.value.key, &rk)) return .{ .binds = p.value.binds, .via = .file };
                stale = true;
            }
        } else |_| {}
    }
    const key = fingerprint(a, tree, module, .scan);
    const cpath = cachePath(a, cache_dir, root);
    if (cpath.len > 0) if (readSmall(a, cpath)) |text| {
        if (std.json.parseFromSlice(CacheDoc, a, text, .{ .ignore_unknown_fields = true })) |p| {
            if (p.value.schema_version == schema_version and std.mem.eql(u8, p.value.key, &key) and std.mem.eql(u8, p.value.root, root))
                return .{ .binds = p.value.binds, .via = .cache, .record_stale = stale };
        } else |_| {}
    };
    const binds = scanTree(a, st, tree, module);
    if (!write_cache) return .{ .binds = binds, .via = .scan, .record_stale = stale };
    const doc = render(a, CacheDoc{ .root = root, .key = &key, .binds = binds });
    var ok = false;
    if (cpath.len > 0 and doc.len > 0) {
        if (common.atomic.makedirs(cache_dir)) |_| {
            ok = cpumask.writeFile(a, cpath, doc, 0o644);
        } else |_| {}
    }
    if (!ok) {
        for (unwritable.items) |d| if (std.mem.eql(u8, d, cache_dir)) return .{ .binds = binds, .via = .scan, .record_stale = stale };
        unwritable.append(a, cache_dir) catch {};
    }
    return .{ .binds = binds, .via = .scan, .record_stale = stale };
}

fn targetMatches(target: []const u8, wanted: ?[]const u8) bool {
    const raw = wanted orelse return true;
    const w = std.mem.trimEnd(u8, raw, "/");
    if (std.mem.eql(u8, target, w)) return true;
    return std.mem.indexOfScalar(u8, w, '/') == null and std.mem.eql(u8, std.fs.path.basename(target), w);
}

/// One target tree of a layer.
pub const Tree = struct {
    source: Source,
    abs_root: []const u8,
    target: []const u8,
    version: []const u8,
};

/// The target trees of every non-base source, in layer order, restricted to
/// `target`. Development trees are left out: they are not on `MODULEPATH`.
pub fn trees(a: Allocator, st: Stack, target: ?[]const u8) []const Tree {
    var out: std.ArrayList(Tree) = .empty;
    for (st.sources) |src| {
        if (src.is_tree) {
            const t = elfcheck.targetOf(src.path) orelse "";
            if (!targetMatches(t, target)) continue;
            out.append(a, .{ .source = src, .abs_root = src.path, .target = t, .version = "" }) catch {};
            continue;
        }
        const found = closure_plan.discoverTrees(a, src.path) catch continue;
        for (found) |t| {
            if (std.mem.startsWith(u8, t.rel_root, "dev/")) continue;
            if (!targetMatches(t.target, target)) continue;
            out.append(a, .{ .source = src, .abs_root = t.abs_root, .target = t.target, .version = t.eessi_version }) catch {};
        }
    }
    return out.items;
}

/// Every installed module of every non-base tree, with its bindings.
/// Scans and caches what has no record.
pub fn loadInstalled(a: Allocator, st: Stack, target: ?[]const u8, write_cache: bool, unwritable: *std.ArrayList([]const u8)) []const Installed {
    var out: std.ArrayList(Installed) = .empty;
    for (trees(a, st, target)) |t| {
        const mods = closure_plan.listTreeModules(a, .{ .eessi_version = t.version, .target = t.target, .abs_root = t.abs_root, .rel_root = "" }) catch continue;
        const cache_dir = std.fs.path.join(a, &.{ t.source.path, ".eb-local", "bindings" }) catch continue;
        for (mods) |m| {
            const root = std.fs.path.join(a, &.{ t.abs_root, "software", m }) catch continue;
            if (fsx.statAt(fsx.cwd, root, false)) |s0| {
                if (!s0.isDir()) continue;
            } else |_| continue;
            const got = loadBinds(a, st, t.abs_root, m, cache_dir, write_cache, unwritable);
            out.append(a, .{ .module = m, .root = root, .layer = t.source.layer, .target = t.target, .binds = got.binds, .via = got.via, .record_stale = got.record_stale }) catch {};
        }
    }
    return out.items;
}

// ---- providers ------------------------------------------------------------

/// One installed tree of a module name, in one layer, for one CPU target.
pub const Provider = struct {
    layer: Layer,
    source: []const u8,
    tree: []const u8,
    target: []const u8,
    module: []const u8,
    root: []const u8,
    /// Modification time of the module file; 0 when it cannot be read.
    mtime: i64,
    /// False for a provider only a binding names: its tree is gone.
    present: bool = true,
    /// Set when `root` is a symbolic link: the provider is a forwarder.
    forwarder: ?Forwarder = null,
};

/// The providers of one module for one target, highest layer first. The first is active.
pub const Entry = struct {
    module: []const u8,
    target: []const u8,
    providers: []Provider,
};

/// What `gather` looks for. `names` are NAME or NAME/VERSION; empty is every module.
pub const Filter = struct {
    names: []const []const u8 = &.{},
    target: ?[]const u8 = null,
};

fn nameWanted(module: []const u8, names: []const []const u8) bool {
    if (names.len == 0) return true;
    for (names) |n| {
        if (std.mem.eql(u8, module, n)) return true;
        if (std.mem.indexOfScalar(u8, n, '/') == null and module.len > n.len and std.mem.startsWith(u8, module, n) and module[n.len] == '/') return true;
    }
    return false;
}

/// The position of a layer on `MODULEPATH`, highest first: 0 is the first.
pub fn layerRank(l: Layer) u8 {
    return @backingInt(l);
}

/// The providers of each module, by CPU target. Local layers are listed;
/// the base is only looked at for the modules a local layer has or the filter
/// names, by one `stat` each, or one directory listing for a bare NAME. With
/// `only_multiple`, entries with one provider are dropped.
pub fn gather(a: Allocator, st: Stack, filter: Filter, only_multiple: bool) []Entry {
    var groups: std.ArrayList(Entry) = .empty;
    const Index = struct {
        fn find(list: []Entry, module: []const u8, target: []const u8) ?usize {
            for (list, 0..) |e, i| if (std.mem.eql(u8, e.module, module) and std.mem.eql(u8, e.target, target)) return i;
            return null;
        }
    };
    var lists: std.ArrayList(std.ArrayList(Provider)) = .empty;
    const local = trees(a, st, filter.target);
    var bases: std.ArrayList(BaseTarget) = .empty;
    for (local) |t| {
        if (t.target.len > 0 and t.version.len > 0) addBase(a, &bases, t.version, t.target);
        const mods = closure_plan.listTreeModules(a, .{ .eessi_version = t.version, .target = t.target, .abs_root = t.abs_root, .rel_root = "" }) catch continue;
        for (mods) |m| {
            if (!nameWanted(m, filter.names)) continue;
            const mf = std.fmt.allocPrint(a, "{s}/modules/all/{s}.lua", .{ t.abs_root, m }) catch continue;
            const p: Provider = .{
                .layer = t.source.layer,
                .source = t.source.path,
                .tree = t.abs_root,
                .target = t.target,
                .module = m,
                .root = std.fs.path.join(a, &.{ t.abs_root, "software", m }) catch continue,
                .mtime = mtimeOf(mf) orelse 0,
                .forwarder = forwarderAt(a, st, t.abs_root, t.target, t.version, t.source.layer, m),
            };
            addProvider(a, &groups, &lists, Index.find(groups.items, m, t.target), m, t.target, p);
        }
    }
    for (st.extra_bases) |b| if (targetMatches(b.target, filter.target)) addBase(a, &bases, b.version, b.target);
    for (bases.items) |b| {
        const tree = std.fmt.allocPrint(a, "{s}/versions/{s}/software/linux/{s}", .{ st.repo, b.version, b.target }) catch continue;
        var check: std.ArrayList([]const u8) = .empty;
        for (groups.items) |g| if (std.mem.eql(u8, g.target, b.target)) check.append(a, g.module) catch {};
        for (filter.names) |n| {
            if (std.mem.indexOfScalar(u8, n, '/') != null) {
                check.append(a, n) catch {};
                continue;
            }
            const dir = std.fmt.allocPrint(a, "{s}/modules/all/{s}", .{ tree, n }) catch continue;
            const dfd = fsx.openDir(fsx.cwd, dir, false) catch continue;
            defer sys.close(dfd);
            var it = fsx.DirIter.init(a, dfd) catch continue;
            while (it.next() catch null) |e| {
                if (!std.mem.endsWith(u8, e.name, ".lua") or e.name[0] == '.') continue;
                check.append(a, std.fmt.allocPrint(a, "{s}/{s}", .{ n, e.name[0 .. e.name.len - 4] }) catch continue) catch {};
            }
        }
        for (check.items) |m| {
            if (!nameWanted(m, filter.names)) continue;
            const root = std.fmt.allocPrint(a, "{s}/software/{s}", .{ tree, m }) catch continue;
            const idx = Index.find(groups.items, m, b.target);
            if (idx) |i| {
                var dup = false;
                for (lists.items[i].items) |p| {
                    if (std.mem.eql(u8, p.root, root)) dup = true;
                }
                if (dup) continue;
            }
            const mf = std.fmt.allocPrint(a, "{s}/modules/all/{s}.lua", .{ tree, m }) catch continue;
            const mt = mtimeOf(mf) orelse continue;
            addProvider(a, &groups, &lists, idx, m, b.target, .{
                .layer = .base,
                .source = st.repo,
                .tree = tree,
                .target = b.target,
                .module = m,
                .root = root,
                .mtime = mt,
            });
        }
    }
    var out: std.ArrayList(Entry) = .empty;
    for (groups.items, 0..) |g, i| {
        const items = lists.items[i].items;
        std.mem.sort(Provider, items, {}, struct {
            fn lt(_: void, x: Provider, y: Provider) bool {
                return layerRank(x.layer) < layerRank(y.layer);
            }
        }.lt);
        if (only_multiple and items.len < 2) continue;
        out.append(a, .{ .module = g.module, .target = g.target, .providers = items }) catch {};
    }
    std.mem.sort(Entry, out.items, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            const o = std.mem.order(u8, x.module, y.module);
            if (o != .eq) return o == .lt;
            return std.mem.order(u8, x.target, y.target) == .lt;
        }
    }.lt);
    return out.items;
}

fn addBase(a: Allocator, list: *std.ArrayList(BaseTarget), version: []const u8, target: []const u8) void {
    for (list.items) |b| if (std.mem.eql(u8, b.version, version) and std.mem.eql(u8, b.target, target)) return;
    list.append(a, .{ .version = version, .target = target }) catch {};
}

fn addProvider(a: Allocator, groups: *std.ArrayList(Entry), lists: *std.ArrayList(std.ArrayList(Provider)), idx: ?usize, module: []const u8, target: []const u8, p: Provider) void {
    if (idx) |i| {
        lists.items[i].append(a, p) catch {};
        return;
    }
    groups.append(a, .{ .module = module, .target = target, .providers = &.{} }) catch return;
    lists.append(a, .empty) catch return;
    lists.items[lists.items.len - 1].append(a, p) catch {};
}

/// A provider in `source` that hides a lower layer's copy.
pub const Shadow = struct {
    module: []const u8,
    target: []const u8,
    upper: Provider,
    /// The newest copy below.
    lower: Provider,
    /// The lower copy was modified after the shadowing one.
    lower_newer: bool,
};

/// The modules of the prefix `source` that a lower layer also has, for each CPU target.
pub fn shadows(a: Allocator, st: Stack, source: []const u8, target: ?[]const u8) []const Shadow {
    var out: std.ArrayList(Shadow) = .empty;
    for (gather(a, st, .{ .target = target }, true)) |e| {
        const top = e.providers[0];
        if (!std.mem.eql(u8, top.source, source)) continue;
        var newest = e.providers[1];
        for (e.providers[1..]) |p| if (p.mtime > newest.mtime) {
            newest = p;
        };
        out.append(a, .{ .module = e.module, .target = e.target, .upper = top, .lower = newest, .lower_newer = newest.mtime > top.mtime }) catch {};
    }
    return out.items;
}

// ---- consumers ------------------------------------------------------------

/// One tree that binds to a provider, and how.
pub const Consumer = struct {
    module: []const u8,
    root: []const u8,
    layer: Layer,
    target: []const u8,
    kinds: []const KindCount,
    via: Via,
    record_stale: bool = false,
    group: Group,
};

fn nameBound(b: Bind, module: []const u8) bool {
    if (b.kinds.len == 0) return false;
    if (std.mem.eql(u8, b.kinds[0].kind, "module")) return std.mem.eql(u8, b.module, module);
    const slash = std.mem.indexOfScalar(u8, b.module, '/') orelse return false;
    return dependsMatch(module, b.module[0..slash], b.module[slash + 1 ..]);
}

/// How `inst` binds to the provider `p`, or null. A name binding counts for
/// the active provider of its own CPU target only, as Lmod resolves it there.
pub fn matchConsumer(inst: Installed, p: Provider, active: bool, fwds: []const Forwarder) ?Consumer {
    if (std.mem.eql(u8, inst.root, p.root)) return null;
    var counts = std.mem.zeroes([kind_n]u32);
    var any = false;
    for (inst.binds) |b| {
        const hit = if (b.root) |r|
            std.mem.eql(u8, r, p.root)
        else
            active and std.mem.eql(u8, inst.target, p.target) and nameBound(b, p.module);
        if (!hit) continue;
        any = true;
        for (b.kinds) |k| counts[kindIndex(k.kind)] += k.count;
    }
    if (!any) return null;
    var group: Group = .built_in;
    if (counts[@backingInt(Kind.module)] > 0) group = .name;
    for (std.enums.values(Kind)) |k| {
        if (counts[@backingInt(k)] > 0 and pathKind(k)) group = .path;
    }
    if (group == .path) for (fwds) |f| {
        const base_root = f.base_root orelse continue;
        if (std.mem.eql(u8, base_root, p.root) and bypasses(inst, f)) group = .bypass;
    };
    return .{ .module = inst.module, .root = inst.root, .layer = inst.layer, .target = inst.target, .kinds = &.{}, .via = inst.via, .record_stale = inst.record_stale, .group = group };
}

/// `matchConsumer` with the kinds filled in from `a`. `fwds` are the
/// forwarders in view; a tree that binds to the base copy one of them covers,
/// and does not load it through the link, is in the `bypass` group.
pub fn consumersOf(a: Allocator, installed: []const Installed, p: Provider, active: bool, kind: ?Kind, fwds: []const Forwarder) []const Consumer {
    var out: std.ArrayList(Consumer) = .empty;
    for (installed) |inst| {
        var c = matchConsumer(inst, p, active, fwds) orelse continue;
        var counts = std.mem.zeroes([kind_n]u32);
        for (inst.binds) |b| {
            const hit = if (b.root) |r|
                std.mem.eql(u8, r, p.root)
            else
                active and std.mem.eql(u8, inst.target, p.target) and nameBound(b, p.module);
            if (!hit) continue;
            for (b.kinds) |k| counts[kindIndex(k.kind)] += k.count;
        }
        if (kind) |k| if (counts[@backingInt(k)] == 0) continue;
        c.kinds = kindCounts(a, counts);
        out.append(a, c) catch {};
    }
    std.mem.sort(Consumer, out.items, {}, struct {
        fn lt(_: void, x: Consumer, y: Consumer) bool {
            if (x.group != y.group) return @backingInt(x.group) < @backingInt(y.group);
            return std.mem.order(u8, x.root, y.root) == .lt;
        }
    }.lt);
    return out.items;
}

/// Providers a binding names whose tree is not in `known`: a removed provider
/// that consumers still point at.
pub fn orphans(a: Allocator, installed: []const Installed, module: []const u8, known: []const Provider, target: ?[]const u8) []Provider {
    var out: std.ArrayList(Provider) = .empty;
    for (installed) |inst| for (inst.binds) |b| {
        const root = b.root orelse continue;
        if (!std.mem.eql(u8, b.module, module)) continue;
        const r = providerRoot(root) orelse continue;
        const tr = treeOfRoot(r);
        const tgt = elfcheck.targetOf(root) orelse "";
        if (!targetMatches(tgt, target)) continue;
        var seen = false;
        for (known) |k| if (std.mem.eql(u8, k.root, root)) {
            seen = true;
        };
        for (out.items) |k| if (std.mem.eql(u8, k.root, root)) {
            seen = true;
        };
        if (seen) continue;
        out.append(a, .{ .layer = .other, .source = tr, .tree = tr, .target = tgt, .module = module, .root = root, .mtime = 0, .present = false }) catch {};
    };
    return out.items;
}

/// `YYYY-MM-DD HH:MM` in UTC.
pub fn formatTime(a: Allocator, secs: i64) []const u8 {
    if (secs <= 0) return "unknown";
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        day.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
    }) catch "unknown";
}

test "layerOf puts a site CernVM-FS repository laid out as EESSI in the site layer" {
    const st: Stack = .{ .repo = "/cvmfs/software.eessi.io", .sources = &.{} };
    const t = "/versions/2026.06/software/linux/x86_64/amd/zen5/software/SQLite/3.51.1-GCCcore-15.2.0";
    try std.testing.expectEqual(Layer.base, layerOf(st, "/cvmfs/software.eessi.io" ++ t));
    try std.testing.expectEqual(Layer.site, layerOf(st, "/cvmfs/software.example.org" ++ t));
    try std.testing.expectEqual(Layer.site, layerOf(st, "/cvmfs/software.eessi.io/host_injections/2026.06/software/linux/x86_64/amd/zen5/software/X/1"));
    try std.testing.expectEqual(Layer.other, layerOf(st, "/cvmfs/data.example.org/reference/x"));
    try std.testing.expectEqual(Layer.other, layerOf(st, "/opt/apps" ++ t));
}

test "siteCvmfsTree keeps MODULEPATH trees of other EESSI-shaped repositories" {
    const repo = "/cvmfs/software.eessi.io";
    const tree = "/cvmfs/software.example.org/versions/2026.06/software/linux/x86_64/amd/zen5";
    try std.testing.expectEqualStrings(tree, siteCvmfsTree(tree ++ "/modules/all", repo).?);
    try std.testing.expectEqualStrings(tree, siteCvmfsTree(tree ++ "/modules/all/", repo).?);
    try std.testing.expect(siteCvmfsTree("/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/amd/zen5/modules/all", repo) == null);
    try std.testing.expect(siteCvmfsTree("/cvmfs/software.eessi.io/host_injections/2026.06/software/linux/x86_64/amd/zen5/modules/all", repo) == null);
    try std.testing.expect(siteCvmfsTree("/cvmfs/software.eessi.io/versions/2026.06/init/modules", repo) == null);
    try std.testing.expect(siteCvmfsTree("/cvmfs/software.example.org/versions/2026.06/init/modules", repo) == null);
    try std.testing.expect(siteCvmfsTree("/home/u/eessi/versions/2026.06/software/linux/x86_64/amd/zen5/modules/all", repo) == null);
}

test "a forwarder written through a link to the mount is still the tree's generation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/forwarder-alias-test-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const tree = try std.fmt.allocPrint(a, "{s}/real/prefix", .{root});
    const repo = try std.fmt.allocPrint(a, "{s}/real/repo", .{root});
    const own = try std.fmt.allocPrint(a, "{s}/software/val", .{tree});
    try common.atomic.makedirs(try std.fmt.allocPrint(a, "{s}/.1.0.g1", .{own}));
    try common.atomic.makedirs(try std.fmt.allocPrint(a, "{s}/versions/2026.06/software/linux/x86_64/generic/software/val/1.0", .{repo}));
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    _ = linux.symlinkat((try sys.z(&zt, try std.fmt.allocPrint(a, "{s}/real", .{root}))).ptr, linux.AT.FDCWD, (try sys.z(&zl, try std.fmt.allocPrint(a, "{s}/alias", .{root}))).ptr);

    const by_alias = try std.fmt.allocPrint(a, "{s}/alias/prefix/software/val/.1.0.g1", .{root});
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/.1.0.g1", .{own}), spelledAs(a, by_alias, own, repo));
    const base_by_alias = try std.fmt.allocPrint(a, "{s}/alias/repo/versions/2026.06/software/linux/x86_64/generic/software/val/1.0", .{root});
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/versions/2026.06/software/linux/x86_64/generic/software/val/1.0", .{repo}), spelledAs(a, base_by_alias, own, repo));
    // A place in neither keeps its spelling, and so does a path that does not exist.
    const elsewhere = try std.fmt.allocPrint(a, "{s}/alias/other/val", .{root});
    try std.testing.expectEqualStrings(elsewhere, spelledAs(a, elsewhere, own, repo));

    _ = linux.symlinkat((try sys.z(&zt, by_alias)).ptr, linux.AT.FDCWD, (try sys.z(&zl, try std.fmt.allocPrint(a, "{s}/1.0", .{own}))).ptr);
    const f = forwarderAt(a, .{ .repo = repo, .sources = &.{} }, tree, "x86_64/generic", "2026.06", .user, "val/1.0") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(TargetKind.generation, f.target_kind);
    try std.testing.expect(f.base_root != null);
}

test "providerRoot finds NAME/VERSION below a target tree" {
    const r = providerRoot("/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/amd/zen4/software/zlib/1.3.1-GCCcore-15.2.0/lib/libz.so").?;
    try std.testing.expectEqualStrings("/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/amd/zen4/software/zlib/1.3.1-GCCcore-15.2.0", r.path);
    try std.testing.expectEqualStrings("zlib/1.3.1-GCCcore-15.2.0", r.module);
    try std.testing.expect(providerRoot("/usr/lib64") == null);
    try std.testing.expect(providerRoot("/home/u/software/eessi/versions/x") == null);
}

test "dependsMatch accepts the recipe version and its suffixed module version" {
    try std.testing.expect(dependsMatch("zlib/1.3.1-GCCcore-15.2.0", "zlib", "1.3.1"));
    try std.testing.expect(dependsMatch("zlib/1.3.1", "zlib", "1.3.1"));
    try std.testing.expect(!dependsMatch("zlib/1.3.10", "zlib", "1.3.1"));
    try std.testing.expect(!dependsMatch("bzip2/1.3.1", "zlib", "1.3.1"));
}

test "regexEscape escapes the dot and the plus of a path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/b/GCC\\+\\+/1\\.2", regexEscape(a, "/b/GCC++/1.2"));
}

test "rpathFilterValue extends a set value and the defaults, never replaces them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/lib.*,/usr.*,/x/.*", rpathFilterValue(a, null, "/x/.*"));
    try std.testing.expectEqualStrings("/opt/.*,/x/.*", rpathFilterValue(a, "/opt/.*", "/x/.*"));
    try std.testing.expectEqualStrings("/x/.*", rpathFilterValue(a, "", "/x/.*"));
    try std.testing.expectEqualStrings("/opt/.*", rpathFilterValue(a, "/opt/.*", ""));
}

test "moduleRootOf reads the local root of a module file" {
    try std.testing.expectEqualStrings("/p/software/zlib/1.3.1", moduleRootOf("-- m\nlocal root = \"/p/software/zlib/1.3.1\"\n").?);
    try std.testing.expectEqualStrings("/q", moduleRootOf("  root='/q'\n").?);
    try std.testing.expect(moduleRootOf("local rooted = \"/p\"\n") == null);
    try std.testing.expect(moduleRootOf("-- none\n") == null);
}

fn testKind(binds: []const Bind, module: []const u8, kind: Kind) u32 {
    for (binds) |b| if (b.root != null and std.mem.eql(u8, b.module, module)) return bindKind(b, kind);
    return 0;
}

test "scanTree attributes a needed library through DT_RPATH only when the file has no DT_RUNPATH" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try fsx.mkdtemp(a, "/tmp", "eb-local-providers-");
    defer fsx.deleteTree(a, fsx.cwd, top) catch {};
    const tree = try std.fs.path.join(a, &.{ top, "versions/2026.06/software/linux/x86_64/amd/zen4" });
    const old_lib = try std.fs.path.join(a, &.{ tree, "software/zold/1.0/lib" });
    const new_lib = try std.fs.path.join(a, &.{ tree, "software/znew/2.0/lib" });
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ old_lib, "libonly.so.1" }), .{});
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ old_lib, "libboth.so.1" }), .{});
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ new_lib, "libboth.so.1" }), .{});
    const needed = [_][]const u8{ "libonly.so.1", "libboth.so.1" };
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ tree, "software/app/1.0/bin/app" }), .{
        .needed = &needed,
        .rpath = old_lib,
        .runpath = new_lib,
    });
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ tree, "software/legacy/1.0/bin/app" }), .{
        .needed = &needed,
        .rpath = try std.fmt.allocPrint(a, "{s}:{s}", .{ old_lib, new_lib }),
    });
    const st: Stack = .{ .repo = top, .sources = &.{} };

    // DT_RUNPATH present: the loader ignores DT_RPATH, so nothing loads from
    // the tree only DT_RPATH names. Both entries still count as run paths.
    const with = scanTree(a, st, tree, "app/1.0");
    try std.testing.expectEqual(@as(u32, 1), testKind(with, "zold/1.0", .rpath));
    try std.testing.expectEqual(@as(u32, 1), testKind(with, "znew/2.0", .rpath));
    try std.testing.expectEqual(@as(u32, 0), testKind(with, "zold/1.0", .needed));
    try std.testing.expectEqual(@as(u32, 1), testKind(with, "znew/2.0", .needed));

    // DT_RPATH alone: its first directory that holds the name provides it.
    const without = scanTree(a, st, tree, "legacy/1.0");
    try std.testing.expectEqual(@as(u32, 1), testKind(without, "zold/1.0", .needed));
    try std.testing.expectEqual(@as(u32, 0), testKind(without, "znew/2.0", .needed));
    try std.testing.expectEqual(@as(u32, 1), testKind(without, "znew/2.0", .rpath));
}

test "scanTree expands $LIB in a run path by the class of the file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try fsx.mkdtemp(a, "/tmp", "eb-local-providers-");
    defer fsx.deleteTree(a, fsx.cwd, top) catch {};
    const tree = try std.fs.path.join(a, &.{ top, "versions/2026.06/software/linux/x86_64/amd/zen4" });
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ tree, "software/ztok/1.0/lib64/libtok.so.1" }), .{});
    const needed = [_][]const u8{"libtok.so.1"};
    const runpath = "$ORIGIN/../../../ztok/1.0/$LIB";
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ tree, "software/wide/1.0/bin/app" }), .{ .needed = &needed, .runpath = runpath });
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ tree, "software/narrow/1.0/bin/app" }), .{
        .wide = false,
        .machine = 3,
        .needed = &needed,
        .runpath = runpath,
    });
    const st: Stack = .{ .repo = top, .sources = &.{} };

    // A 64-bit file searches lib64, which holds the library.
    const wide = scanTree(a, st, tree, "wide/1.0");
    try std.testing.expectEqual(@as(u32, 1), testKind(wide, "ztok/1.0", .rpath));
    try std.testing.expectEqual(@as(u32, 1), testKind(wide, "ztok/1.0", .needed));
    // A 32-bit file searches lib, which does not.
    const narrow = scanTree(a, st, tree, "narrow/1.0");
    try std.testing.expectEqual(@as(u32, 1), testKind(narrow, "ztok/1.0", .rpath));
    try std.testing.expectEqual(@as(u32, 0), testKind(narrow, "ztok/1.0", .needed));
}
