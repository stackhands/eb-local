//! Dependency closure discovery, deterministic module-tree hashing,
//! restricted-package / signed-grant gating, and build-log secret scrubbing
//! for `eb-local closure`.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const relocate = common.relocate;
const config = @import("config.zig");
const elfcheck = @import("elfcheck.zig");
const secrets = @import("secrets.zig");
const closure_sig = @import("closure_sig.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

const dent_buf_len: usize = 64 * 1024;
const hash_chunk_len: usize = 64 * 1024;
const module_byte_limit: u64 = 16 * 1024 * 1024;

fn statType(dir: sys.fd_t, path: []const u8) !fsx.Stat {
    const flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
    return fsx.statAtFlags(dir, path, flags, fsx.type_statx_mask);
}

/// One discovered EESSI software/module target subtree under a prefix.
pub const TreeRef = struct {
    eessi_version: []const u8,
    target: []const u8,
    /// Absolute path to `<prefix>/versions/<ver>/software/linux/<target>` (or accel subdir).
    abs_root: []const u8,
    /// Path relative to `<prefix>` (e.g. `versions/2026.06/software/linux/x86_64/amd/zen4`).
    rel_root: []const u8,
};

/// Category module symlink preserved alongside `modules/all/<name>/<ver>.lua`.
pub const CategoryLink = struct {
    category: []const u8,
    /// Relative path inside `modules/<category>/`, e.g. `bio/SAMtools/1.20.lua` or `chem/ORCA/6.0.lua`.
    rel_path: []const u8,
    target: []const u8,
};

/// Planned module entry with deterministic tree digest, relocation scan, and restriction state.
pub const ModuleNode = struct {
    name: []const u8,
    version: []const u8,
    /// `name/version`
    id: []const u8,
    eessi_version: []const u8,
    target: []const u8,
    rel_tree: []const u8,
    software_abs: []const u8,
    modulefile_abs: []const u8,
    category_links: []const CategoryLink = &.{},
    tree_sha256: []const u8,
    size_bytes: u64 = 0,
    file_count: usize = 0,
    has_binary_prefix_refs: bool = false,
    elf_files: usize = 0,
    text_files: usize = 0,
    pycache_files: usize = 0,
    symlinks: usize = 0,
    max_shebang_len: usize = 0,
    restricted: bool = false,
    restricted_reason: ?[]const u8 = null,
    deps: []const []const u8 = &.{},
};

/// Prerequisite module omitted from a delta archive because `--have` already provides it.
pub const DeltaReq = struct {
    eessi_version: []const u8,
    target: []const u8,
    module: []const u8,
    tree_sha256: []const u8,
    rel_tree: []const u8 = "",
};

/// Dependency satisfied by the base EESSI repository rather than bundled into the closure.
pub const BaseRef = struct {
    eessi_version: []const u8,
    target: []const u8,
    module: []const u8,
    path: []const u8,
};

/// External path referenced by an ELF `DT_RUNPATH`/`DT_RPATH` outside the
/// closure prefix, `/cvmfs`, and standard host library paths; must exist at
/// the destination prefix's host.
pub const ExternalDep = struct {
    module: []const u8,
    file: []const u8,
    path: []const u8,
};

/// Non-core host shared library (`DT_NEEDED`) not satisfied inside the closure
/// or `/cvmfs`; surfaced as a portability warning during planning.
pub const HostDep = struct {
    module: []const u8,
    file: []const u8,
    soname: []const u8,
};

/// One installed module digest reported by `eb-local closure have`.
pub const HaveEntry = struct {
    eessi_version: []const u8,
    target: []const u8,
    module: []const u8,
    tree_sha256: []const u8,
};

/// Inventory document emitted by `eb-local closure have` and consumed by `--have`.
pub const HaveDoc = struct {
    schema_version: u32 = 1,
    kind: []const u8 = "closure-have",
    prefix: []const u8,
    entries: []const HaveEntry,
};

/// Signed grant permitting export of otherwise restricted packages.
pub const GrantDoc = struct {
    schema_version: u32 = 1,
    kind: []const u8 = "closure-grant",
    grantee: []const u8,
    packages: []const []const u8,
    expires_at: []const u8,
    issuer: []const u8 = "",
    signature: []const u8 = "",
};

/// Resolved topological closure plan produced by `buildPlan`.
pub const Plan = struct {
    prefix: []const u8,
    requested: []const []const u8,
    trees: []const TreeRef,
    nodes: []const ModuleNode,
    delta_required: []const DeltaReq,
    eessi_base_refs: []const BaseRef,
    external_deps: []const ExternalDep = &.{},
    host_warnings: []const HostDep = &.{},
    missing: []const []const u8,
    restricted_blocked: []const []const u8,
    source_files: []const []const u8,
    easystack_yaml: ?[]const u8 = null,
    input_hashes: ?[]const u8 = null,
    has_modulerc: bool = false,
    used_eb_stack: bool = false,
};

/// Lexicographical comparator for sorting slices of byte strings.
pub fn lessThanStr(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

/// Discover all EESSI CPU/accelerator target roots under `<prefix>/versions/`
/// and dev prefix trees under `<prefix>/dev/<ver>/<target>/`.
/// A target root is any directory containing `modules/all` or `software`.
pub fn discoverTrees(a: Allocator, prefix: []const u8) ![]TreeRef {
    var out: std.ArrayList(TreeRef) = .empty;
    errdefer out.deinit(a);

    const versions_dir = try std.fs.path.join(a, &.{ prefix, "versions" });
    if (fsx.openDir(fsx.cwd, versions_dir, true)) |vfd| {
        defer sys.close(vfd);
        var vbuf: [dent_buf_len]u8 align(8) = undefined;
        var vit = fsx.DirIter.initBorrowed(vfd, &vbuf);
        while (try vit.next()) |ve| {
            const ver_abs = try std.fs.path.join(a, &.{ versions_dir, ve.name });
            const vst = statType(vfd, ve.name) catch continue;
            if (!vst.isDir()) continue;
            const linux_dir = try std.fs.path.join(a, &.{ ver_abs, "software", "linux" });
            const lfd = fsx.openDir(fsx.cwd, linux_dir, false) catch continue;
            sys.close(lfd);
            try walkTargetRoots(a, prefix, ve.name, linux_dir, "", "versions", true, 0, &out);
        }
    } else |_| {}

    // Dev prefixes live under `<prefix>/dev/<ver>/<target>/` (with `modules/all` or `software`).
    const dev_dir = try std.fs.path.join(a, &.{ prefix, "dev" });
    if (fsx.openDir(fsx.cwd, dev_dir, true)) |dfd| {
        defer sys.close(dfd);
        var dbuf: [dent_buf_len]u8 align(8) = undefined;
        var dit = fsx.DirIter.initBorrowed(dfd, &dbuf);
        while (try dit.next()) |de| {
            const ver_abs = try std.fs.path.join(a, &.{ dev_dir, de.name });
            const dst = statType(dfd, de.name) catch continue;
            if (!dst.isDir()) continue;
            try walkTargetRoots(a, prefix, de.name, ver_abs, "", "dev", false, 0, &out);
        }
    } else |_| {}

    std.mem.sort(TreeRef, out.items, {}, struct {
        fn lt(_: void, x: TreeRef, y: TreeRef) bool {
            return std.mem.order(u8, x.rel_root, y.rel_root) == .lt;
        }
    }.lt);
    return out.toOwnedSlice(a);
}

fn walkTargetRoots(
    a: Allocator,
    prefix: []const u8,
    eessi_ver: []const u8,
    abs_dir: []const u8,
    rel_target: []const u8,
    root_kind: []const u8,
    has_software_linux: bool,
    depth: usize,
    out: *std.ArrayList(TreeRef),
) !void {
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    try walkTargetRootsBuf(a, prefix, eessi_ver, abs_dir, rel_target, root_kind, has_software_linux, depth, out, &dent_buf);
}

fn walkTargetRootsBuf(
    a: Allocator,
    prefix: []const u8,
    eessi_ver: []const u8,
    abs_dir: []const u8,
    rel_target: []const u8,
    root_kind: []const u8,
    has_software_linux: bool,
    depth: usize,
    out: *std.ArrayList(TreeRef),
    dent_buf: []align(8) u8,
) !void {
    if (depth > 8) return;
    const dfd = fsx.openDir(fsx.cwd, abs_dir, false) catch return;
    defer sys.close(dfd);

    var has_modules_all = false;
    var has_software = false;
    if (statType(dfd, "modules")) |st| {
        if (st.isDir()) {
            const mfd = fsx.openDir(dfd, "modules", false) catch -1;
            if (mfd >= 0) {
                defer sys.close(mfd);
                if (statType(mfd, "all")) |ast| {
                    if (ast.isDir()) has_modules_all = true;
                } else |_| {}
            }
        }
    } else |_| {}
    if (statType(dfd, "software")) |st| {
        if (st.isDir()) has_software = true;
    } else |_| {}

    if (rel_target.len > 0 and (has_modules_all or has_software)) {
        const rel_root = if (has_software_linux)
            try std.fmt.allocPrint(a, "{s}/{s}/software/linux/{s}", .{ root_kind, eessi_ver, rel_target })
        else
            try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ root_kind, eessi_ver, rel_target });
        try out.append(a, .{
            .eessi_version = try a.dupe(u8, eessi_ver),
            .target = try a.dupe(u8, rel_target),
            .abs_root = try a.dupe(u8, abs_dir),
            .rel_root = rel_root,
        });
    }

    var kids: std.ArrayList([]u8) = .empty;
    defer {
        for (kids.items) |n| a.free(n);
        kids.deinit(a);
    }
    var it = fsx.DirIter.initBorrowed(dfd, dent_buf);
    while (try it.next()) |e| {
        if (std.mem.eql(u8, e.name, "software") or std.mem.eql(u8, e.name, "modules")) continue;
        // No component of a CPU target starts with a dot. A hidden
        // directory holds a tool's state, and a rebuild generation in it
        // has a `software` directory of its own.
        if (e.name.len == 0 or e.name[0] == '.') continue;
        const st = statType(dfd, e.name) catch continue;
        if (!st.isDir()) continue;
        try kids.append(a, try a.dupe(u8, e.name));
    }
    for (kids.items) |name| {
        const child_abs = try std.fs.path.join(a, &.{ abs_dir, name });
        const child_rel = if (rel_target.len == 0) try a.dupe(u8, name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel_target, name });
        try walkTargetRootsBuf(a, prefix, eessi_ver, child_abs, child_rel, root_kind, has_software_linux, depth + 1, out, dent_buf);
    }
}

/// List all `NAME/VERSION` modules present under `<tree>/modules/all`.
pub fn listTreeModules(a: Allocator, tree: TreeRef) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    const all_dir = try std.fs.path.join(a, &.{ tree.abs_root, "modules", "all" });
    const dfd = fsx.openDir(fsx.cwd, all_dir, false) catch return out.toOwnedSlice(a);
    defer sys.close(dfd);

    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    {
        var it = fsx.DirIter.initBorrowed(dfd, &dent_buf);
        while (try it.next()) |ne| {
            if (ne.name.len == 0 or ne.name[0] == '.') continue;
            const st = statType(dfd, ne.name) catch continue;
            if (!st.isDir()) continue;
            try names.append(a, try a.dupe(u8, ne.name));
        }
    }
    for (names.items) |name| {
        const sub = fsx.openDir(dfd, name, false) catch continue;
        defer sys.close(sub);
        var vit = fsx.DirIter.initBorrowed(sub, &dent_buf);
        while (try vit.next()) |ve| {
            if (!std.mem.endsWith(u8, ve.name, ".lua")) continue;
            if (ve.name[0] == '.') continue;
            const ver = ve.name[0 .. ve.name.len - ".lua".len];
            if (ver.len == 0) continue;
            try out.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ name, ver }));
        }
    }
    std.mem.sort([]const u8, out.items, {}, lessThanStr);
    return out.toOwnedSlice(a);
}

/// Find category symlinks under `<tree>/modules/<cat>/<name>/<ver>.lua` (where
/// `<cat>` is any subdirectory of `modules/` other than `all`).
pub fn findCategoryLinks(a: Allocator, tree: TreeRef, mod_name: []const u8, mod_ver: []const u8) ![]CategoryLink {
    var out: std.ArrayList(CategoryLink) = .empty;
    errdefer out.deinit(a);
    const mods_dir = try std.fs.path.join(a, &.{ tree.abs_root, "modules" });
    const dfd = fsx.openDir(fsx.cwd, mods_dir, false) catch return out.toOwnedSlice(a);
    defer sys.close(dfd);

    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(dfd, &dent_buf);
    const lua_file = try std.fmt.allocPrint(a, "{s}.lua", .{mod_ver});
    while (try it.next()) |ce| {
        if (ce.name.len == 0 or ce.name[0] == '.' or std.mem.eql(u8, ce.name, "all")) continue;
        const st = statType(dfd, ce.name) catch continue;
        if (!st.isDir()) continue;
        const link_abs = try std.fs.path.join(a, &.{ mods_dir, ce.name, mod_name, lua_file });
        const lst = fsx.statAt(fsx.cwd, link_abs, false) catch continue;
        if (!lst.isLink()) continue;
        var zb: [sys.path_max:0]u8 = undefined;
        var buf: [sys.path_max]u8 = undefined;
        const z = sys.z(&zb, link_abs) catch continue;
        const n = sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &buf, buf.len }) catch continue;
        try out.append(a, .{
            .category = try a.dupe(u8, ce.name),
            .rel_path = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ ce.name, mod_name, lua_file }),
            .target = try a.dupe(u8, buf[0..n]),
        });
    }
    std.mem.sort(CategoryLink, out.items, {}, struct {
        fn lt(_: void, x: CategoryLink, y: CategoryLink) bool {
            return std.mem.order(u8, x.rel_path, y.rel_path) == .lt;
        }
    }.lt);
    return out.toOwnedSlice(a);
}

/// Strip single-line Lua `-- ...` comments outside string literals so
/// `depends_on(...)` / `load(...)` calls spanning multiple lines are parsed cleanly.
fn stripLuaComments(a: Allocator, src: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < src.len) {
        const c = src[i];
        if (quote != 0) {
            try out.append(a, c);
            if (c == '\\' and i + 1 < src.len) {
                i += 1;
                try out.append(a, src[i]);
            } else if (c == quote) {
                quote = 0;
            }
            i += 1;
        } else if (c == '"' or c == '\'') {
            quote = c;
            try out.append(a, c);
            i += 1;
        } else if (c == '-' and i + 1 < src.len and src[i + 1] == '-') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
        } else {
            try out.append(a, c);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

/// Extract referenced `NAME/VERSION` module dependencies from a Lua modulefile
/// (`depends_on("...")`, `load("...")`, `always_load("...")`), including multi-line calls.
pub fn parseLuaModuleDeps(a: Allocator, lua_text: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();

    const cleaned = try stripLuaComments(a, lua_text);
    defer a.free(cleaned);

    const keywords = [_][]const u8{ "depends_on(", "load(", "always_load(" };
    var search_from: usize = 0;
    while (search_from < cleaned.len) {
        var best_pos: ?usize = null;
        var best_len: usize = 0;
        for (keywords) |kw| {
            var from = search_from;
            while (std.mem.indexOfPos(u8, cleaned, from, kw)) |pos| {
                // Ensure keyword is not part of a longer identifier (e.g. `isloaded(` or `my_load(`).
                if (pos > 0) {
                    const prev = cleaned[pos - 1];
                    if (std.ascii.isAlphanumeric(prev) or prev == '_') {
                        from = pos + kw.len;
                        continue;
                    }
                }
                if (best_pos == null or pos < best_pos.?) {
                    best_pos = pos;
                    best_len = kw.len;
                }
                break;
            }
        }
        const pos = best_pos orelse break;
        const start = pos + best_len;
        var j = start;
        var q_scan: u8 = 0;
        var close: ?usize = null;
        while (j < cleaned.len) : (j += 1) {
            const ch = cleaned[j];
            if (q_scan != 0) {
                if (ch == '\\' and j + 1 < cleaned.len) {
                    j += 1;
                } else if (ch == q_scan) {
                    q_scan = 0;
                }
            } else if (ch == '"' or ch == '\'') {
                q_scan = ch;
            } else if (ch == ')') {
                close = j;
                break;
            }
        }
        const end_paren = close orelse break;
        const inside = cleaned[start..end_paren];
        // Parse all quoted strings inside depends_on("A/1", "B/2")
        var i: usize = 0;
        while (i < inside.len) : (i += 1) {
            if (inside[i] == '"' or inside[i] == '\'') {
                const q = inside[i];
                const s0 = i + 1;
                const s1 = std.mem.indexOfScalarPos(u8, inside, s0, q) orelse break;
                const tok = inside[s0..s1];
                if (std.mem.indexOfScalar(u8, tok, '/') != null and config.validModule(tok)) {
                    if (!seen.contains(tok)) {
                        const dup = try a.dupe(u8, tok);
                        try seen.put(dup, {});
                        try out.append(a, dup);
                    }
                }
                i = s1;
            }
        }
        search_from = end_paren + 1;
    }
    return out.toOwnedSlice(a);
}

fn updateHashNormalized(h: *Sha256, data: []const u8, source_prefix: ?[]const u8) void {
    const pfx = source_prefix orelse {
        h.update(data);
        return;
    };
    if (pfx.len == 0) {
        h.update(data);
        return;
    }
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, data, pos, pfx)) |idx| {
        h.update(data[pos..idx]);
        h.update("<PREFIX>");
        pos = idx + pfx.len;
    }
    h.update(data[pos..]);
}

fn hashFdRaw(h: *Sha256, fd: sys.fd_t, chunk: []u8, limit: u64) !u64 {
    var total: u64 = 0;
    while (true) {
        const n = try sys.read(fd, chunk);
        if (n == 0) return total;
        total += n;
        if (total > limit) return error.StreamTooLong;
        h.update(chunk[0..n]);
    }
}

fn hashFdCarry(h: *Sha256, fd: sys.fd_t, pfx: []const u8, window: []u8, limit: u64) !u64 {
    var carry: usize = 0;
    var total: u64 = 0;
    while (true) {
        const room = @min(hash_chunk_len, window.len - carry);
        std.debug.assert(room > 0);
        const n = try sys.read(fd, window[carry..][0..room]);
        if (n == 0) {
            if (carry > 0) h.update(window[0..carry]);
            return total;
        }
        total += n;
        if (total > limit) return error.StreamTooLong;
        const span = carry + n;
        const data = window[0..span];
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, data, pos, pfx)) |idx| {
            h.update(data[pos..idx]);
            h.update("<PREFIX>");
            pos = idx + pfx.len;
        }
        const rem = span - pos;
        const keep = @min(rem, pfx.len - 1);
        const flush_end = span - keep;
        if (flush_end > pos) h.update(data[pos..flush_end]);
        if (keep > 0) std.mem.copyForwards(u8, window[0..keep], data[flush_end..span]);
        carry = keep;
    }
}

fn hashFdNormalized(a: Allocator, h: *Sha256, fd: sys.fd_t, prefix: ?[]const u8, limit: u64) !u64 {
    var chunk: [hash_chunk_len]u8 = undefined;
    const pfx = prefix orelse "";
    if (pfx.len == 0 or pfx.len > limit) return hashFdRaw(h, fd, &chunk, limit);
    if (pfx.len < chunk.len) return hashFdCarry(h, fd, pfx, &chunk, limit);
    const window = try a.alloc(u8, (pfx.len - 1) + hash_chunk_len);
    defer a.free(window);
    return hashFdCarry(h, fd, pfx, window, limit);
}

/// Compute a deterministic SHA-256 over a module's software tree and modulefile.
/// When `source_prefix` is non-null, occurrences of `source_prefix` in modulefiles,
/// symlink targets, and text files are normalized to `<PREFIX>` so identical
/// modules installed at two different prefixes yield the same structural hash.
/// The module file is read in 64 KiB chunks, and the digest is unchanged.
/// A module file longer than 16 MiB is refused.
pub fn hashModuleTreeNormalized(
    a: Allocator,
    software_abs: []const u8,
    modulefile_abs: []const u8,
    source_prefix: ?[]const u8,
    total_bytes: *u64,
    total_files: *usize,
) ![64]u8 {
    var h = Sha256.init(.{});
    total_bytes.* = 0;
    total_files.* = 0;

    // Hash modulefile first.
    if (fsx.openRegular(fsx.cwd, modulefile_abs, false)) |mf| {
        defer sys.close(mf.fd);
        h.update("MOD:");
        const n = try hashFdNormalized(a, &h, mf.fd, source_prefix, module_byte_limit);
        h.update("\x00");
        total_bytes.* += n;
        total_files.* += 1;
    } else |e| switch (e) {
        error.NotFound => {},
        else => return e,
    }

    // Walk software_abs deterministically (sorted relative paths).
    const Item = struct { rel: []const u8, abs: []const u8, kind: u8, mode: u32 };
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);

    var stack: std.ArrayList(struct { abs: []const u8, rel: []const u8 }) = .empty;
    defer stack.deinit(a);
    var seen = std.AutoHashMap(u128, void).init(a);
    defer seen.deinit();
    var root_dev: u64 = 0;
    if (fsx.statAt(fsx.cwd, software_abs, false)) |st| {
        if (st.isDir()) {
            root_dev = st.dev;
            try seen.put((@as(u128, st.dev) << 64) | st.ino, {});
            try stack.append(a, .{ .abs = software_abs, .rel = "" });
        }
    } else |e| switch (e) {
        error.NotFound => {},
        else => return e,
    }

    while (stack.pop()) |dir| {
        const dfd = try fsx.openDir(fsx.cwd, dir.abs, false);
        defer sys.close(dfd);
        var it = try fsx.DirIter.init(a, dfd);
        defer it.deinit(a);
        while (try it.next()) |e| {
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            const c_abs = try std.fs.path.join(a, &.{ dir.abs, e.name });
            const c_rel = if (dir.rel.len == 0) try a.dupe(u8, e.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ dir.rel, e.name });
            const st = try fsx.statAt(dfd, e.name, false);
            if (st.isDir()) {
                if (st.dev != root_dev) return error.ForeignMount;
                const key = (@as(u128, st.dev) << 64) | st.ino;
                if (seen.contains(key)) continue;
                try seen.put(key, {});
                try items.append(a, .{ .rel = c_rel, .abs = c_abs, .kind = 'D', .mode = st.perm() & 0o777 });
                try stack.append(a, .{ .abs = c_abs, .rel = c_rel });
            } else if (st.isLink()) {
                try items.append(a, .{ .rel = c_rel, .abs = c_abs, .kind = 'L', .mode = 0o777 });
            } else if (st.isReg()) {
                try items.append(a, .{ .rel = c_rel, .abs = c_abs, .kind = 'F', .mode = st.perm() & 0o777 });
            }
        }
    }

    std.mem.sort(Item, items.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return std.mem.order(u8, x.rel, y.rel) == .lt;
        }
    }.lt);

    var zb: [sys.path_max:0]u8 = undefined;
    var lbuf: [sys.path_max]u8 = undefined;
    var chunk: [64 * 1024]u8 = undefined;

    for (items.items) |it| {
        var mb: [16]u8 = undefined;
        const mstr = std.fmt.bufPrint(&mb, "{c}:{o}:", .{ it.kind, it.mode }) catch unreachable;
        h.update(mstr);
        h.update(it.rel);
        h.update("\x00");
        switch (it.kind) {
            'F' => {
                total_files.* += 1;
                const f = try fsx.openRegular(fsx.cwd, it.abs, false);
                defer sys.close(f.fd);
                total_bytes.* += f.stat.size;
                // Normalize occurrences of source_prefix (works for both text and
                // binary files like .pyc / ELF with literal prefix paths).
                if (source_prefix) |pfx| {
                    if (pfx.len > 0 and pfx.len < chunk.len) {
                        var carry: usize = 0;
                        while (true) {
                            const n = try sys.read(f.fd, chunk[carry..]);
                            if (n == 0) {
                                if (carry > 0) h.update(chunk[0..carry]);
                                break;
                            }
                            const total = carry + n;
                            const data = chunk[0..total];
                            var pos: usize = 0;
                            while (std.mem.indexOfPos(u8, data, pos, pfx)) |idx| {
                                h.update(data[pos..idx]);
                                h.update("<PREFIX>");
                                pos = idx + pfx.len;
                            }
                            const rem = total - pos;
                            const keep = @min(rem, pfx.len - 1);
                            const flush_end = total - keep;
                            if (flush_end > pos) h.update(data[pos..flush_end]);
                            if (keep > 0) std.mem.copyForwards(u8, chunk[0..keep], data[flush_end..total]);
                            carry = keep;
                        }
                    } else {
                        while (true) {
                            const n = try sys.read(f.fd, &chunk);
                            if (n == 0) break;
                            h.update(chunk[0..n]);
                        }
                    }
                } else {
                    while (true) {
                        const n = try sys.read(f.fd, &chunk);
                        if (n == 0) break;
                        h.update(chunk[0..n]);
                    }
                }
                h.update("\x00");
            },
            'L' => {
                total_files.* += 1;
                const z = try sys.z(&zb, it.abs);
                const n = try sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &lbuf, lbuf.len });
                updateHashNormalized(&h, lbuf[0..n], source_prefix);
                h.update("\x00");
            },
            else => {},
        }
    }

    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Compute a deterministic SHA-256 over a module's software tree and modulefile
/// without prefix normalization.
pub fn hashModuleTree(
    a: Allocator,
    software_abs: []const u8,
    modulefile_abs: []const u8,
    total_bytes: *u64,
    total_files: *usize,
) ![64]u8 {
    return hashModuleTreeNormalized(a, software_abs, modulefile_abs, null, total_bytes, total_files);
}

/// Check whether an easyconfig body sets a non-empty Python list assignment
/// like `sources = ['foo.tar.gz']` (ignores commented lines starting with `#`).
pub fn hasNonEmptyListAssign(body: []const u8, key: []const u8) bool {
    var lines = std.mem.splitScalar(u8, body, '\n');
    var nonempty = false;
    var in_list = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!in_list and (line.len == 0 or line[0] == '#')) continue;
        if (in_list) {
            if (std.mem.indexOfScalar(u8, line, ']') != null or std.mem.indexOfScalar(u8, line, ')') != null) {
                in_list = false;
            }
            if (std.mem.indexOfScalar(u8, line, '\'') != null or std.mem.indexOfScalar(u8, line, '"') != null) nonempty = true;
            continue;
        }
        if (!std.mem.startsWith(u8, line, key)) continue;
        var rest = std.mem.trim(u8, line[key.len..], " \t");
        const plus = std.mem.startsWith(u8, rest, "+=");
        if (plus) rest = std.mem.trim(u8, rest[2..], " \t") else if (rest.len == 0 or rest[0] != '=') continue else rest = std.mem.trim(u8, rest[1..], " \t");
        if (rest.len == 0) continue;
        if (!plus and (std.mem.eql(u8, rest, "[]") or std.mem.eql(u8, rest, "()") or std.mem.eql(u8, rest, "None"))) continue;
        if (std.mem.eql(u8, rest, "[") or std.mem.eql(u8, rest, "(")) {
            in_list = true;
            continue;
        }
        nonempty = true;
    }
    return nonempty;
}

/// Check whether `closure.restricted_sources` contains an explicit override
/// (`!Name` or `allow:Name`, case-insensitive) for `mod_name` or `filename`.
fn isRestrictedSourceOverridden(pats: []const []const u8, target: []const u8) bool {
    for (pats) |pat| {
        const inner = if (std.mem.startsWith(u8, pat, "!"))
            pat[1..]
        else if (std.mem.startsWith(u8, pat, "allow:"))
            pat["allow:".len..]
        else
            continue;
        if (inner.len > 0 and std.ascii.eqlIgnoreCase(inner, target)) return true;
    }
    return false;
}

/// Check whether `mod_name` or its archived EasyBuild recipe indicates a
/// licence-restricted package that requires a signed `--grant` to export.
pub fn checkRestricted(a: Allocator, s: config.Settings, mod_name: []const u8, software_abs: []const u8) !?[]const u8 {
    for (s.closure_restricted_packages.value) |rp| {
        if (std.ascii.eqlIgnoreCase(mod_name, rp)) {
            return try std.fmt.allocPrint(a, "listed in closure.restricted_packages ({s})", .{rp});
        }
    }
    const overridden = isRestrictedSourceOverridden(s.closure_restricted_sources.value, mod_name);

    // Scan `<software_abs>/easybuild/*.eb` for license_file / manual_download /
    // download_instructions markers and site restricted_sources overrides.
    const eb_dir = try std.fs.path.join(a, &.{ software_abs, "easybuild" });
    const dfd = fsx.openDir(fsx.cwd, eb_dir, false) catch |err| switch (err) {
        error.NotFound => return null,
        else => return try std.fmt.allocPrint(a, "easybuild directory of {s} cannot be read ({s})", .{ mod_name, @errorName(err) }),
    };
    defer sys.close(dfd);
    var it = try fsx.DirIter.init(a, dfd);
    defer it.deinit(a);
    while (try it.next()) |e| {
        if (!std.mem.endsWith(u8, e.name, ".eb")) continue;
        const f = fsx.openRegular(dfd, e.name, false) catch {
            return try std.fmt.allocPrint(a, "easyconfig {s} cannot be opened", .{e.name});
        };
        defer sys.close(f.fd);
        const body = fsx.readAll(a, f.fd, 4 * 1024 * 1024) catch {
            return try std.fmt.allocPrint(a, "easyconfig {s} cannot be read", .{e.name});
        };
        if (std.mem.indexOf(u8, body, "license_file") != null) {
            return try std.fmt.allocPrint(a, "easyconfig {s} sets license_file", .{e.name});
        }
        if (std.mem.indexOf(u8, body, "manual_download") != null) {
            return try std.fmt.allocPrint(a, "easyconfig {s} requires manual_download", .{e.name});
        }
        if (!overridden and std.mem.indexOf(u8, body, "download_instructions") != null) {
            return try std.fmt.allocPrint(a, "easyconfig {s} sets download_instructions", .{e.name});
        }
        for (s.closure_restricted_sources.value) |pat| {
            if (pat.len == 0 or pat[0] == '!' or std.mem.startsWith(u8, pat, "allow:")) continue;
            if (std.mem.indexOf(u8, body, pat) != null) {
                return try std.fmt.allocPrint(a, "easyconfig {s} matches closure.restricted_sources ({s})", .{ e.name, pat });
            }
        }
    }
    return null;
}

/// True when the module's archived `.eb` recipe declares `sources` without
/// `source_urls` or sets `download_instructions`, unless overridden by a site
/// `closure.restricted_sources` allow rule (`!Name` / `allow:Name`).
pub fn hasRestrictedSourceRecipe(a: Allocator, s: config.Settings, mod_name: []const u8, software_abs: []const u8) bool {
    if (isRestrictedSourceOverridden(s.closure_restricted_sources.value, mod_name)) return false;
    const eb_dir = std.fs.path.join(a, &.{ software_abs, "easybuild" }) catch return true;
    const dfd = fsx.openDir(fsx.cwd, eb_dir, false) catch |err| switch (err) {
        error.NotFound => return false,
        else => return true,
    };
    defer sys.close(dfd);
    var it = fsx.DirIter.init(a, dfd) catch return true;
    defer it.deinit(a);
    while (it.next() catch return true) |e| {
        if (!std.mem.endsWith(u8, e.name, ".eb")) continue;
        const f = fsx.openRegular(dfd, e.name, false) catch return true;
        defer sys.close(f.fd);
        const body = fsx.readAll(a, f.fd, 4 * 1024 * 1024) catch return true;
        if (std.mem.indexOf(u8, body, "download_instructions") != null) return true;
        if (hasNonEmptyListAssign(body, "sources") and !hasNonEmptyListAssign(body, "source_urls")) return true;
    }
    return false;
}

/// Verify a signed `--grant` JSON file against `allowed_signers` and check that
/// it covers all `restricted_packages` and has not expired.
fn isValidRfc3339Utc(s: []const u8) bool {
    if (s.len != 20) return false;
    if (s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != 'Z') return false;
    const digit_pos = [_]usize{ 0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18 };
    for (digit_pos) |idx| {
        if (!std.ascii.isDigit(s[idx])) return false;
    }
    const month = std.fmt.parseInt(u8, s[5..7], 10) catch return false;
    const day = std.fmt.parseInt(u8, s[8..10], 10) catch return false;
    const hour = std.fmt.parseInt(u8, s[11..13], 10) catch return false;
    const min = std.fmt.parseInt(u8, s[14..16], 10) catch return false;
    const sec = std.fmt.parseInt(u8, s[17..19], 10) catch return false;
    return month >= 1 and month <= 12 and day >= 1 and day <= 31 and hour <= 23 and min <= 59 and sec <= 60;
}

/// Verify a signed closure grant JSON document against allowed signers, required packages, and current UTC time.
pub fn verifyGrant(
    a: Allocator,
    grant_json: []const u8,
    allowed: []const closure_sig.AllowedSigner,
    needed_packages: []const []const u8,
    now_utc_iso: []const u8,
) !GrantDoc {
    const parsed = std.json.parseFromSlice(GrantDoc, a, grant_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidGrant;
    const g = parsed.value;
    if (!std.mem.eql(u8, g.kind, "closure-grant") or g.grantee.len == 0 or !isValidRfc3339Utc(g.expires_at)) {
        return error.InvalidGrant;
    }
    // RFC 3339 UTC lexicographical comparison (`YYYY-MM-DDTHH:MM:SSZ`).
    if (std.mem.order(u8, g.expires_at, now_utc_iso) == .lt) {
        return error.GrantExpired;
    }
    if (g.signature.len == 0) return error.GrantUnsigned;

    // Canonical grant payload covered by SSHSIG (without signature field).
    const payload = try std.fmt.allocPrint(a, "closure-grant-v1\ngrantee={s}\nexpires_at={s}\npackages={s}\n", .{
        g.grantee,
        g.expires_at,
        try std.mem.join(a, ",", g.packages),
    });
    defer a.free(payload);

    if (allowed.len == 0) return error.GrantUntrusted;
    _ = closure_sig.verifyAllowed(a, g.signature, payload, closure_sig.grant_namespace, allowed) catch return error.GrantUntrusted;

    for (needed_packages) |pkg| {
        var covered = false;
        for (g.packages) |gp| {
            if (std.mem.eql(u8, gp, "*") or std.ascii.eqlIgnoreCase(gp, pkg)) {
                covered = true;
                break;
            }
        }
        if (!covered) return error.GrantDoesNotCoverPackage;
    }
    return g;
}

/// Built-in token/private-key scrubber applied to staged EasyBuild logs BEFORE
/// hashing and archiving, layered on top of configured `secrets.redactText`.
pub fn scrubLogBytes(a: Allocator, raw: []const u8, configured_secrets: []const secrets.Resolved) Allocator.Error![]u8 {
    var cur: []const u8 = raw;
    if (configured_secrets.len > 0) {
        if (try secrets.redactText(a, cur, configured_secrets)) |redacted| {
            cur = redacted;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    var i: usize = 0;
    while (i < cur.len) {
        // 1. PEM private key blocks: -----BEGIN ... PRIVATE KEY----- ... -----END ... PRIVATE KEY-----
        if (std.mem.startsWith(u8, cur[i..], "-----BEGIN ")) {
            const line_end = std.mem.indexOfScalarPos(u8, cur, i, '\n') orelse cur.len;
            const begin_line = cur[i..line_end];
            if (containsIgnoreCase(begin_line, "PRIVATE KEY")) {
                var end_after: ?usize = null;
                var scan = i;
                while (std.mem.indexOfPos(u8, cur, scan, "-----END ")) |end_marker| {
                    const end_nl = std.mem.indexOfScalarPos(u8, cur, end_marker, '\n') orelse cur.len;
                    const end_line = cur[end_marker..end_nl];
                    if (containsIgnoreCase(end_line, "PRIVATE KEY")) {
                        end_after = end_nl;
                        break;
                    }
                    scan = if (end_nl < cur.len) end_nl + 1 else end_nl;
                    if (scan >= cur.len) break;
                }
                try out.appendSlice(a, "<private-key redacted by eb-local>");
                i = end_after orelse cur.len;
                continue;
            }
        }

        // 2. Well-known API token prefixes
        const prefixes = [_][]const u8{
            "ghp_",   "gho_",    "ghu_",     "ghs_",  "ghr_",   "github_pat_",
            "glpat-", "glrt-",   "glptt-",   "gldt-", "glcbt-", "npm_",
            "xoxb-",  "xoxp-",   "xoxa-",    "xoxr-", "xoxs-",  "AKIA",
            "ASIA",   "sk-ant-", "sk-proj-", "sk-",
        };
        var matched_tok = false;
        for (prefixes) |pfx| {
            if (std.mem.startsWith(u8, cur[i..], pfx)) {
                var end = i + pfx.len;
                while (end < cur.len and isTokenChar(cur[end])) end += 1;
                try out.appendSlice(a, "<token redacted by eb-local>");
                i = end;
                matched_tok = true;
                break;
            }
        }
        if (matched_tok) continue;

        // 3. Authorization: Bearer <token> or Bearer <token>
        if (startsWithIgnoreCase(cur[i..], "bearer") or startsWithIgnoreCase(cur[i..], "basic")) {
            const scheme: usize = if (startsWithIgnoreCase(cur[i..], "bearer")) 6 else 5;
            var end = i + scheme;
            while (end < cur.len and (cur[end] == ' ' or cur[end] == '\t')) end += 1;
            const tok = end;
            while (end < cur.len and isTokenChar(cur[end])) end += 1;
            if (end > tok) {
                try out.appendSlice(a, "<token redacted by eb-local>");
                i = end;
                continue;
            }
        }

        // 4. URL credentials. The last '@' before whitespace is the host
        // separator, so a slash or a second '@' inside the userinfo is still redacted.
        if (std.mem.startsWith(u8, cur[i..], "://")) {
            const line_end = std.mem.indexOfAnyPos(u8, cur, i + 3, " \t\r\n\"'<>") orelse cur.len;
            const url_rest = cur[i + 3 .. line_end];
            if (std.mem.lastIndexOfScalar(u8, url_rest, '@')) |at_idx| {
                if (at_idx > 0) {
                    try out.appendSlice(a, "://<credentials redacted by eb-local>@");
                    i = i + 3 + at_idx + 1;
                    continue;
                }
            }
        }

        try out.append(a, cur[i]);
        i += 1;
    }

    return out.toOwnedSlice(a);
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '+' or c == '/' or c == '=';
}

const EbStackOrderResult = struct {
    order: [][]const u8,
    easystack_yaml: ?[]const u8 = null,
    input_hashes: ?[]const u8 = null,
};

/// Invoke `eb-stack stack order --easyconfigs ... --root ... --installed ...
/// --out ... --hashes-out ... --easystack-out ...` over the archived `.eb`
/// recipes in `tree`. Returns ordered local module IDs, easystack YAML, and
/// input hashes when `eb-stack` succeeds, or null to fall back cleanly to
/// native Zig three-graph dependency resolution.
fn tryEbStackOrder(
    a: Allocator,
    tree: TreeRef,
    installed: []const []const u8,
    requested: []const []const u8,
    base_cvmfs: []const u8,
    path_env: []const u8,
    envp: proc.Envp,
) ?EbStackOrderResult {
    const exe = (proc.which(a, "eb-stack", path_env) catch return null) orelse return null;

    const tmp_dir = fsx.mkdtemp(a, "/tmp", "eb-local-order-") catch return null;
    defer fsx.deleteTree(a, fsx.cwd, tmp_dir) catch {};

    const ec_dir = std.fs.path.join(a, &.{ tmp_dir, "easyconfigs" }) catch return null;
    {
        var zb: [sys.path_max:0]u8 = undefined;
        const z = sys.z(&zb, ec_dir) catch return null;
        _ = sys.call(linux.mkdirat, .{ linux.AT.FDCWD, z.ptr, @as(u32, 0o700) }) catch return null;
    }

    var eb_to_mod = std.StringHashMap([]const u8).init(a);
    defer eb_to_mod.deinit();
    var ec_count: usize = 0;

    for (installed) |mod_id| {
        const slash = std.mem.indexOfScalar(u8, mod_id, '/') orelse continue;
        const name = mod_id[0..slash];
        const ver = mod_id[slash + 1 ..];
        const eb_dir = std.fmt.allocPrint(a, "{s}/software/{s}/{s}/easybuild", .{ tree.abs_root, name, ver }) catch continue;
        const dfd = fsx.openDir(fsx.cwd, eb_dir, false) catch continue;
        defer sys.close(dfd);
        var it = fsx.DirIter.init(a, dfd) catch continue;
        defer it.deinit(a);
        while (it.next() catch null) |e| {
            if (!std.mem.endsWith(u8, e.name, ".eb")) continue;
            if (eb_to_mod.contains(e.name)) continue;
            const src_eb = std.fs.path.join(a, &.{ eb_dir, e.name }) catch continue;
            const dst_eb = std.fs.path.join(a, &.{ ec_dir, e.name }) catch continue;
            var z1: [sys.path_max:0]u8 = undefined;
            var z2: [sys.path_max:0]u8 = undefined;
            const zs = sys.z(&z1, src_eb) catch continue;
            const zd = sys.z(&z2, dst_eb) catch continue;
            _ = sys.call(linux.symlinkat, .{ zs.ptr, linux.AT.FDCWD, zd.ptr }) catch continue;
            eb_to_mod.put(a.dupe(u8, e.name) catch continue, mod_id) catch continue;
            ec_count += 1;
        }
    }
    if (ec_count == 0) return null;

    const order_out = std.fs.path.join(a, &.{ tmp_dir, "order.txt" }) catch return null;
    const hashes_out = std.fs.path.join(a, &.{ tmp_dir, "hashes.txt" }) catch return null;
    const easystack_out = std.fs.path.join(a, &.{ tmp_dir, "easystack.yaml" }) catch return null;

    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(a, &.{
        exe,
        "stack",
        "order",
        "--easyconfigs",
        ec_dir,
        "--out",
        order_out,
        "--hashes-out",
        hashes_out,
        "--easystack-out",
        easystack_out,
    }) catch return null;

    const base_mods = std.fmt.allocPrint(a, "{s}/{s}/modules/all", .{ base_cvmfs, tree.rel_root }) catch return null;
    if (fsx.statAt(fsx.cwd, base_mods, true)) |st| {
        if (st.isDir()) {
            argv.appendSlice(a, &.{ "--installed", base_mods }) catch return null;
        }
    } else |_| {}

    for (requested) |req| {
        const root_arg = if (std.mem.indexOfScalar(u8, req, '/')) |sl| req[0..sl] else req;
        argv.appendSlice(a, &.{ "--root", root_arg }) catch return null;
    }

    const r = proc.run(a, exe, argv.items, envp, .{
        .stdout_limit = 4 * 1024 * 1024,
        .stderr_limit = 8192,
        .timeout_ms = 30_000,
    }) catch return null;
    if (r.term.code() != 0) return null;

    const order_file = fsx.openRegular(fsx.cwd, order_out, false) catch return null;
    defer sys.close(order_file.fd);
    const order_text = fsx.readAll(a, order_file.fd, 4 * 1024 * 1024) catch return null;

    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, order_text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const base = std.fs.path.basename(line);
        if (eb_to_mod.get(base)) |mod_id| {
            out.append(a, mod_id) catch return null;
        } else if (std.mem.indexOfScalar(u8, line, '/') != null and config.validModule(line)) {
            out.append(a, a.dupe(u8, line) catch return null) catch return null;
        }
    }
    if (out.items.len == 0) return null;

    const es_yaml: ?[]const u8 = blk: {
        const ef = fsx.openRegular(fsx.cwd, easystack_out, false) catch break :blk null;
        defer sys.close(ef.fd);
        break :blk fsx.readAll(a, ef.fd, 4 * 1024 * 1024) catch null;
    };
    const hashes_txt: ?[]const u8 = blk: {
        const hf = fsx.openRegular(fsx.cwd, hashes_out, false) catch break :blk null;
        defer sys.close(hf.fd);
        break :blk fsx.readAll(a, hf.fd, 4 * 1024 * 1024) catch null;
    };

    return .{
        .order = out.toOwnedSlice(a) catch return null,
        .easystack_yaml = es_yaml,
        .input_hashes = hashes_txt,
    };
}

/// `(name, version)` dependency pair extracted from an EasyBuild `.eb` recipe.
pub const EbDepTuple = struct { name: []const u8, version: []const u8 };

/// Extract `toolchain` and `dependencies` `(name, version)` pairs from an
/// archived EasyBuild `.eb` recipe (graph 2 of three-graph closure resolution).
pub fn parseEasyconfigDeps(a: Allocator, eb_text: []const u8) ![]EbDepTuple {
    var out: std.ArrayList(EbDepTuple) = .empty;
    errdefer out.deinit(a);
    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();

    // 1. Parse `toolchain = {'name': '...', 'version': '...'}` when not system.
    if (findAssignValue(eb_text, "toolchain")) |tc_val| {
        const tc_name = extractQuotedAfterKey(tc_val, "name");
        const tc_ver = extractQuotedAfterKey(tc_val, "version");
        if (tc_name != null and tc_ver != null and !std.mem.eql(u8, tc_name.?, "system") and !std.mem.eql(u8, tc_name.?, "dummy")) {
            const key = try std.fmt.allocPrint(a, "{s}/{s}", .{ tc_name.?, tc_ver.? });
            if (!seen.contains(key)) {
                try seen.put(key, {});
                try out.append(a, .{ .name = try a.dupe(u8, tc_name.?), .version = try a.dupe(u8, tc_ver.?) });
            }
        }
    }

    // 2. Parse `dependencies = [ ('Name', 'Ver', ...), ... ]` (may span multiple lines).
    if (findBracketBlock(eb_text, "dependencies")) |block| try appendTuples(a, block, &seen, &out);
    return out.toOwnedSlice(a);
}

/// Append each `('Name', 'Version', ...)` tuple of a bracketed easyconfig list
/// to `out`, once per `Name/Version`.
fn appendTuples(a: Allocator, block: []const u8, seen: *std.StringHashMap(void), out: *std.ArrayList(EbDepTuple)) !void {
    var i: usize = 0;
    while (i < block.len) : (i += 1) {
        if (block[i] != '(') continue;
        const close = std.mem.indexOfScalarPos(u8, block, i + 1, ')') orelse break;
        const tup = block[i + 1 .. close];
        var q1_end: usize = 0;
        const n_opt = nextQuotedString(tup, 0, &q1_end);
        var q2_end: usize = 0;
        const v_opt = if (n_opt != null) nextQuotedString(tup, q1_end, &q2_end) else null;
        if (n_opt != null and v_opt != null and n_opt.?.len > 0 and v_opt.?.len > 0) {
            const key = try std.fmt.allocPrint(a, "{s}/{s}", .{ n_opt.?, v_opt.? });
            if (!seen.contains(key)) {
                try seen.put(key, {});
                try out.append(a, .{ .name = try a.dupe(u8, n_opt.?), .version = try a.dupe(u8, v_opt.?) });
            }
        }
        i = close;
    }
}

/// Extract the `(name, version)` pairs of `builddependencies` from an archived
/// EasyBuild `.eb` recipe.
pub fn parseEasyconfigBuildDeps(a: Allocator, eb_text: []const u8) ![]EbDepTuple {
    var out: std.ArrayList(EbDepTuple) = .empty;
    errdefer out.deinit(a);
    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();
    if (findBracketBlock(eb_text, "builddependencies")) |block| try appendTuples(a, block, &seen, &out);
    return out.toOwnedSlice(a);
}

fn findAssignValue(text: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (!std.mem.startsWith(u8, line, key)) continue;
        const rest = std.mem.trim(u8, line[key.len..], " \t");
        if (rest.len == 0 or rest[0] != '=') continue;
        return std.mem.trim(u8, rest[1..], " \t");
    }
    return null;
}

fn findBracketBlock(text: []const u8, key: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const raw = text[pos..nl];
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len > 0 and trimmed[0] != '#' and std.mem.startsWith(u8, trimmed, key)) {
            const after = std.mem.trim(u8, trimmed[key.len..], " \t");
            if (after.len > 0 and after[0] == '=') {
                if (std.mem.indexOfScalarPos(u8, text, pos, '[')) |lb| {
                    var depth: usize = 0;
                    var j = lb;
                    var q_lit: u8 = 0;
                    while (j < text.len) : (j += 1) {
                        const ch = text[j];
                        if (q_lit != 0) {
                            if (ch == '\\' and j + 1 < text.len) {
                                j += 1;
                            } else if (ch == q_lit) {
                                q_lit = 0;
                            }
                        } else if (ch == '\'' or ch == '"') {
                            q_lit = ch;
                        } else if (ch == '#') {
                            while (j < text.len and text[j] != '\n') : (j += 1) {}
                        } else if (ch == '[') {
                            depth += 1;
                        } else if (ch == ']') {
                            depth -= 1;
                            if (depth == 0) return text[lb + 1 .. j];
                        }
                    }
                }
            }
        }
        if (nl == text.len) break;
        pos = nl + 1;
    }
    return null;
}

fn extractQuotedAfterKey(slice: []const u8, key: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, slice, pos, key)) |idx| {
        const after_key = idx + key.len;
        if (std.mem.indexOfScalarPos(u8, slice, after_key, ':')) |colon| {
            var end: usize = 0;
            if (nextQuotedString(slice, colon + 1, &end)) |val| return val;
        }
        pos = after_key;
    }
    return null;
}

fn nextQuotedString(s: []const u8, start: usize, end_out: *usize) ?[]const u8 {
    var i = start;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\'' or s[i] == '"') {
            const q = s[i];
            const s0 = i + 1;
            const s1 = std.mem.indexOfScalarPos(u8, s, s0, q) orelse return null;
            end_out.* = s1 + 1;
            return s[s0..s1];
        }
    }
    return null;
}

/// Extract `<Name>/<Version>` from a path of the form `.../software/<Name>/<Ver>[/...]`.
pub fn extractModuleFromSoftwarePath(a: Allocator, path: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const needle = "/software/";
    var search_from: usize = prefix.len;
    while (std.mem.indexOfPos(u8, path, search_from, needle)) |pos| {
        const rest = path[pos + needle.len ..];
        // Skip `/software/linux/...` directory segment; we want `<tree>/software/<Name>/<Ver>`.
        if (std.mem.startsWith(u8, rest, "linux/")) {
            search_from = pos + needle.len;
            continue;
        }
        const s1 = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        const name = rest[0..s1];
        if (name.len == 0) return null;
        const after = rest[s1 + 1 ..];
        const s2 = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
        const ver = after[0..s2];
        if (ver.len == 0) return null;
        const mod_id = std.fmt.allocPrint(a, "{s}/{s}", .{ name, ver }) catch return null;
        if (config.validModule(mod_id)) return mod_id;
        return null;
    }
    return null;
}

/// Core POSIX/glibc/compiler-runtime SONAMEs always provided by Linux hosts or
/// the EESSI compatibility layer, excluded from `host_warnings`.
pub fn isCoreAbiSoname(soname: []const u8) bool {
    const core_prefixes = [_][]const u8{
        "libc.so",        "libm.so",        "libmvec.so",
        "libpthread.so",  "libdl.so",       "librt.so",
        "ld-linux",       "ld-musl",        "linux-vdso.so",
        "libgcc_s.so",    "libstdc++.so",   "libresolv.so",
        "libutil.so",     "libanl.so",      "libcrypt.so",
        "libnsl.so",      "libatomic.so",   "libgomp.so",
        "libquadmath.so", "libgfortran.so",
    };
    for (core_prefixes) |p| {
        if (std.mem.startsWith(u8, soname, p)) return true;
    }
    return false;
}

const ElfGraphScan = struct {
    local_deps: [][]const u8,
    externals: []ExternalDep,
    host_libs: []HostDep,
};

/// Graph 3: scan ELF binaries under `sw_abs` for `DT_RUNPATH`/`DT_RPATH` and
/// `DT_NEEDED`, classifying edges as local closure members, `/cvmfs` base
/// paths, external paths, or host shared-library warnings.
fn scanModuleElfGraph(
    a: Allocator,
    prefix: []const u8,
    base_cvmfs: []const u8,
    mod_id: []const u8,
    sw_abs: []const u8,
    inst_set: *const std.StringHashMap(void),
) !ElfGraphScan {
    var local_deps: std.ArrayList([]const u8) = .empty;
    var externals: std.ArrayList(ExternalDep) = .empty;
    var host_libs: std.ArrayList(HostDep) = .empty;

    var dep_seen = std.StringHashMap(void).init(a);
    var ext_seen = std.StringHashMap(void).init(a);
    var host_seen = std.StringHashMap(void).init(a);

    var stack: std.ArrayList(struct { abs: []const u8, rel: []const u8 }) = .empty;
    defer stack.deinit(a);
    var elf_seen = std.AutoHashMap(u128, void).init(a);
    defer elf_seen.deinit();
    if (fsx.statAt(fsx.cwd, sw_abs, false)) |st| {
        if (st.isDir()) {
            try elf_seen.put((@as(u128, st.dev) << 64) | st.ino, {});
            try stack.append(a, .{ .abs = sw_abs, .rel = "" });
        }
    } else |_| {}

    const own_dirs = [_][]const u8{
        try std.fs.path.join(a, &.{ sw_abs, "lib" }),
        try std.fs.path.join(a, &.{ sw_abs, "lib64" }),
    };

    while (stack.pop()) |dir| {
        const dfd = fsx.openDir(fsx.cwd, dir.abs, false) catch continue;
        defer sys.close(dfd);
        var it = try fsx.DirIter.init(a, dfd);
        defer it.deinit(a);
        while (try it.next()) |e| {
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            const c_abs = try std.fs.path.join(a, &.{ dir.abs, e.name });
            const c_rel = if (dir.rel.len == 0) try a.dupe(u8, e.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ dir.rel, e.name });
            const st = fsx.statAt(dfd, e.name, false) catch continue;
            if (st.isDir()) {
                const key = (@as(u128, st.dev) << 64) | st.ino;
                if (elf_seen.contains(key)) continue;
                elf_seen.put(key, {}) catch continue;
                try stack.append(a, .{ .abs = c_abs, .rel = c_rel });
                continue;
            }
            if (!st.isReg() or st.size < 64) continue;
            const rf = fsx.openRegular(dfd, e.name, false) catch continue;
            defer sys.close(rf.fd);
            var hdr: [4]u8 = undefined;
            const n = sys.read(rf.fd, &hdr) catch continue;
            if (n < 4 or !std.mem.eql(u8, &hdr, "\x7fELF")) continue;
            _ = linux.lseek(rf.fd, 0, linux.SEEK.SET);
            const elf = elfcheck.parse(a, rf.fd) catch continue;

            const origin = std.fs.path.dirname(c_abs) orelse sw_abs;
            const tokens = elfcheck.tokensFor(elf.bits, elf.machine);
            // Every entry of both run paths is an edge. The search for a
            // needed library takes DT_RPATH only when the file has no
            // DT_RUNPATH, as the loader does.
            var lists: [2]?[]const []const u8 = .{ null, null };
            for ([_]?[]const u8{ elf.runpath, elf.rpath }, &lists) |rp, *list| {
                const entries = (try elfcheck.runPathDirs(a, rp, origin, tokens)) orelse continue;
                var dirs: std.ArrayList([]const u8) = .empty;
                for (entries) |raw_p| {
                    const p = std.mem.trim(u8, raw_p, " \t");
                    if (p.len == 0) continue;
                    try dirs.append(a, p);
                    if (std.mem.startsWith(u8, p, prefix)) {
                        if (extractModuleFromSoftwarePath(a, p, prefix)) |dep_mod| {
                            if (!std.mem.eql(u8, dep_mod, mod_id) and inst_set.contains(dep_mod) and !dep_seen.contains(dep_mod)) {
                                try dep_seen.put(dep_mod, {});
                                try local_deps.append(a, dep_mod);
                            }
                        }
                    } else if (std.mem.startsWith(u8, p, base_cvmfs) or std.mem.startsWith(u8, p, "/cvmfs/")) {
                        // Satisfied by immutable base EESSI repository.
                    } else if (elfcheck.isHostPath(p)) {
                        // Standard host system path; DT_NEEDED flags non-core host libs below.
                    } else if (p[0] == '/') {
                        if (!ext_seen.contains(p)) {
                            const p_dup = try a.dupe(u8, p);
                            try ext_seen.put(p_dup, {});
                            try externals.append(a, .{
                                .module = mod_id,
                                .file = c_rel,
                                .path = p_dup,
                            });
                        }
                    }
                }
                list.* = dirs.items;
            }

            // Classify DT_NEEDED entries not satisfied by closure/EESSI/core ABI as host warnings.
            // The module's own library directories stand in for the loader's defaults.
            const paths: elfcheck.SearchPaths = .{ .runpath = lists[0], .rpath = lists[1], .defaults = &own_dirs };
            for (elf.needed) |soname| {
                if (isCoreAbiSoname(soname)) continue;
                const found = if (std.mem.indexOfScalar(u8, soname, '/') != null) blk: {
                    // A name with a slash is a path the loader opens as it is.
                    const path = try elfcheck.expandOrigin(a, soname, origin);
                    _ = fsx.statAt(fsx.cwd, path, true) catch break :blk false;
                    break :blk true;
                } else elfcheck.resolveNeeded(soname, paths, .any) != null;
                if (!found and !host_seen.contains(soname)) {
                    const s_dup = try a.dupe(u8, soname);
                    try host_seen.put(s_dup, {});
                    try host_libs.append(a, .{
                        .module = mod_id,
                        .file = c_rel,
                        .soname = s_dup,
                    });
                }
            }
        }
    }

    return .{
        .local_deps = try local_deps.toOwnedSlice(a),
        .externals = try externals.toOwnedSlice(a),
        .host_libs = try host_libs.toOwnedSlice(a),
    };
}

/// Resolve a full topological closure plan for `requested` modules (or all
/// installed modules when `requested.len == 0`) inside `prefix` across all
/// three dependency graphs: Lua modulefiles, `easybuild/*.eb` records (via
/// `eb-stack stack order --installed --hashes-out --easystack-out` when on
/// PATH), and ELF `DT_RUNPATH`/`DT_RPATH`/`DT_NEEDED` headers.
pub fn buildPlan(
    a: Allocator,
    s: config.Settings,
    prefix: []const u8,
    requested: []const []const u8,
    target_filter: ?[]const u8,
    have_doc: ?HaveDoc,
    eessi_base_root: ?[]const u8,
    path_env: []const u8,
    envp: proc.Envp,
) !Plan {
    const all_trees = try discoverTrees(a, prefix);
    var trees: std.ArrayList(TreeRef) = .empty;
    for (all_trees) |t| {
        if (target_filter) |tf| {
            if (!std.mem.eql(u8, t.target, tf) and !std.mem.eql(u8, std.fs.path.basename(t.target), tf)) continue;
        }
        try trees.append(a, t);
    }

    var nodes: std.ArrayList(ModuleNode) = .empty;
    var delta_reqs: std.ArrayList(DeltaReq) = .empty;
    var base_refs: std.ArrayList(BaseRef) = .empty;
    var external_deps: std.ArrayList(ExternalDep) = .empty;
    var host_warnings: std.ArrayList(HostDep) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var restricted_blocked: std.ArrayList([]const u8) = .empty;
    var has_modulerc = false;
    var used_eb_stack = false;
    var easystack_yaml: ?[]const u8 = null;
    var input_hashes: ?[]const u8 = null;

    const base_cvmfs = eessi_base_root orelse "/cvmfs/software.eessi.io";

    var requested_matched = try a.alloc(bool, requested.len);
    @memset(requested_matched, false);

    for (trees.items) |tree| {
        // Check `.modulerc.lua` presence in `<tree>/modules/all`.
        const mrc = try std.fs.path.join(a, &.{ tree.abs_root, "modules", "all", ".modulerc.lua" });
        if (fsx.statAt(fsx.cwd, mrc, false)) |st| {
            if (st.isReg()) has_modulerc = true;
        } else |_| {}

        const installed = try listTreeModules(a, tree);
        var inst_set = std.StringHashMap(void).init(a);
        for (installed) |m| try inst_set.put(m, {});

        // Seed roots for this tree.
        var roots: std.ArrayList([]const u8) = .empty;
        if (requested.len == 0) {
            try roots.appendSlice(a, installed);
        } else {
            for (requested, 0..) |req, req_idx| {
                if (inst_set.contains(req)) {
                    try roots.append(a, req);
                    requested_matched[req_idx] = true;
                } else {
                    const prefix_slash = try std.fmt.allocPrint(a, "{s}/", .{req});
                    for (installed) |m| {
                        if (std.mem.startsWith(u8, m, prefix_slash)) {
                            try roots.append(a, m);
                            requested_matched[req_idx] = true;
                        }
                    }
                }
            }
        }

        // Optional `eb-stack stack order --installed --hashes-out --easystack-out` probe.
        var ordered: std.ArrayList([]const u8) = .empty;
        var visited = std.StringHashMap(void).init(a);
        var base_seen = std.StringHashMap(void).init(a);
        var miss_seen = std.StringHashMap(void).init(a);

        if (roots.items.len > 0) {
            if (tryEbStackOrder(a, tree, installed, roots.items, base_cvmfs, path_env, envp)) |eb_res| {
                used_eb_stack = true;
                if (easystack_yaml == null) easystack_yaml = eb_res.easystack_yaml;
                if (input_hashes == null) input_hashes = eb_res.input_hashes;
                for (eb_res.order) |m| {
                    if (inst_set.contains(m) and !visited.contains(m)) {
                        try visited.put(m, {});
                        try ordered.append(a, m);
                    }
                }
            }
        }

        // Native Zig three-graph DFS (Lua modulefiles + easybuild/*.eb + ELF RUNPATH/NEEDED).
        // Guarantees full transitive closure even without eb-stack or when Lua omits an ELF dep.
        var dfs_done = std.StringHashMap(void).init(a);
        for (roots.items) |r| {
            try dfsVisit(
                a,
                prefix,
                tree,
                r,
                base_cvmfs,
                installed,
                &inst_set,
                &dfs_done,
                &visited,
                &ordered,
                &base_seen,
                &base_refs,
                &miss_seen,
                &missing,
                &external_deps,
                &host_warnings,
            );
        }

        for (ordered.items) |mod_id| {
            const slash = std.mem.indexOfScalar(u8, mod_id, '/') orelse continue;
            const name = mod_id[0..slash];
            const ver = mod_id[slash + 1 ..];
            const sw_abs = try std.fs.path.join(a, &.{ tree.abs_root, "software", name, ver });
            const mf_abs = try std.fmt.allocPrint(a, "{s}/modules/all/{s}/{s}.lua", .{ tree.abs_root, name, ver });

            var total_bytes: u64 = 0;
            var total_files: usize = 0;
            const digest = try hashModuleTreeNormalized(a, sw_abs, mf_abs, prefix, &total_bytes, &total_files);
            const digest_slice = try a.dupe(u8, &digest);

            // Delta check: if destination already has this exact `(eessi_ver, target, module, tree_sha256)`, omit from payload!
            if (have_doc) |hd| {
                var matched_have = false;
                for (hd.entries) |he| {
                    if (std.mem.eql(u8, he.eessi_version, tree.eessi_version) and
                        std.mem.eql(u8, he.target, tree.target) and
                        std.mem.eql(u8, he.module, mod_id) and
                        std.mem.eql(u8, he.tree_sha256, digest_slice))
                    {
                        matched_have = true;
                        break;
                    }
                }
                if (matched_have) {
                    try delta_reqs.append(a, .{
                        .eessi_version = tree.eessi_version,
                        .target = tree.target,
                        .module = mod_id,
                        .tree_sha256 = digest_slice,
                        .rel_tree = tree.rel_root,
                    });
                    continue;
                }
            }

            // Scan prefix references for smart relocation planning.
            var scan_why: []const u8 = "";
            const scan_rep = if (fsx.statAt(fsx.cwd, sw_abs, false)) |st|
                (if (st.isDir()) relocate.scanTree(a, sw_abs, prefix, .{ .mode = .elf_safe }, &scan_why) catch relocate.ScanReport{} else relocate.ScanReport{})
            else |_|
                relocate.ScanReport{};

            // Gather direct deps from Lua + easybuild/*.eb + ELF RUNPATH for manifest provenance.
            const deps = try collectDirectModuleDeps(a, prefix, base_cvmfs, tree, mod_id, sw_abs, mf_abs, installed, &inst_set);

            const cat_links = try findCategoryLinks(a, tree, name, ver);
            const restricted_why = try checkRestricted(a, s, name, sw_abs);
            if (restricted_why != null) {
                try restricted_blocked.append(a, name);
            }

            try nodes.append(a, .{
                .name = name,
                .version = ver,
                .id = mod_id,
                .eessi_version = tree.eessi_version,
                .target = tree.target,
                .rel_tree = tree.rel_root,
                .software_abs = sw_abs,
                .modulefile_abs = mf_abs,
                .category_links = cat_links,
                .tree_sha256 = digest_slice,
                .size_bytes = total_bytes,
                .file_count = total_files,
                .has_binary_prefix_refs = scan_rep.has_binary_prefix_refs,
                .elf_files = scan_rep.elf_files,
                .text_files = scan_rep.text_files,
                .pycache_files = scan_rep.pycache_files,
                .symlinks = scan_rep.symlinks,
                .max_shebang_len = scan_rep.max_shebang_len,
                .restricted = restricted_why != null,
                .restricted_reason = restricted_why,
                .deps = deps,
            });
        }
    }

    // Collect requested modules that matched on zero discovered trees.
    for (requested, 0..) |req, req_idx| {
        if (!requested_matched[req_idx]) {
            try missing.append(a, req);
        }
    }

    // Collect matching unrestricted source files under `<prefix>/sources/` when present.
    var sources_list: std.ArrayList([]const u8) = .empty;
    const sources_dir = try std.fs.path.join(a, &.{ prefix, "sources" });
    if (fsx.statAt(fsx.cwd, sources_dir, false)) |st| {
        if (st.isDir()) {
            try collectMatchingSources(a, s, sources_dir, nodes.items, &sources_list);
        }
    } else |_| {}
    std.mem.sort([]const u8, sources_list.items, {}, lessThanStr);

    return .{
        .prefix = prefix,
        .requested = requested,
        .trees = try trees.toOwnedSlice(a),
        .nodes = try nodes.toOwnedSlice(a),
        .delta_required = try delta_reqs.toOwnedSlice(a),
        .eessi_base_refs = try base_refs.toOwnedSlice(a),
        .external_deps = try external_deps.toOwnedSlice(a),
        .host_warnings = try host_warnings.toOwnedSlice(a),
        .missing = try missing.toOwnedSlice(a),
        .restricted_blocked = try restricted_blocked.toOwnedSlice(a),
        .source_files = try sources_list.toOwnedSlice(a),
        .easystack_yaml = easystack_yaml,
        .input_hashes = input_hashes,
        .has_modulerc = has_modulerc,
        .used_eb_stack = used_eb_stack,
    };
}

/// The toolchain named by an `.eb` recipe, or null for `system` and
/// `dummy`.
fn recipeToolchain(eb_text: []const u8) ?EbDepTuple {
    const tc_val = findAssignValue(eb_text, "toolchain") orelse return null;
    const name = extractQuotedAfterKey(tc_val, "name") orelse return null;
    const ver = extractQuotedAfterKey(tc_val, "version") orelse return null;
    if (std.mem.eql(u8, name, "system") or std.mem.eql(u8, name, "dummy")) return null;
    return .{ .name = name, .version = ver };
}

/// Tier of an id for `name/version` and an optional toolchain.
/// 1 is exactly `name/version-toolchain`.
/// 2 starts with `name/version-toolchain-`.
/// 4 is another valid id that starts with `name/version-`.
/// This function returns only tier 4 when there is no toolchain.
/// The bare id, tier 3, is chosen by the caller.
/// The first tier that has a candidate in a source wins.
/// The installed set is read before the base tree.
/// A bare installed id beats a toolchain id found only on the base tree.
/// The bare id is used when no installed id carries the toolchain.
fn ebDepTier(id: []const u8, exact: []const u8, tc: ?EbDepTuple) ?u8 {
    if (!config.validModule(id)) return null;
    if (!(id.len > exact.len and std.mem.startsWith(u8, id, exact) and id[exact.len] == '-')) return null;
    if (tc) |t| {
        const rest = id[exact.len + 1 ..];
        const mark = t.name.len + 1 + t.version.len;
        if (rest.len >= mark and std.mem.startsWith(u8, rest, t.name) and rest[t.name.len] == '-' and std.mem.startsWith(u8, rest[t.name.len + 1 ..], t.version)) {
            if (rest.len == mark) return 1;
            if (rest[mark] == '-') return 2;
        }
    }
    return 4;
}

/// Match an `(name, version)` tuple from an `.eb` recipe against installed
/// local modules or base modules.
/// A tuple `validModule` refuses is dropped before any directory is read,
/// and a warning is written.
/// Tier 1 is the id `name/version-toolchain`.
/// Tier 2 is an id that starts with `name/version-toolchain-`.
/// Tier 3 is the bare `name/version` id, when it is installed or has a
/// `.lua` file on the base tree.
/// Tier 4 is the first other valid `name/version-` id.
/// A system or dummy recipe uses tier 3 and then tier 4.
/// Within one tier, the first candidate in the existing walk wins.
/// The first tier that has a candidate in a source wins.
/// The installed set is read before the base tree.
/// A bare installed id beats a toolchain id found only on the base tree.
/// The bare id is used when no installed id carries the toolchain.
fn resolveEbDepModule(
    a: Allocator,
    tree: TreeRef,
    base_cvmfs: []const u8,
    dep: EbDepTuple,
    installed: []const []const u8,
    inst_set: *const std.StringHashMap(void),
    toolchain: ?EbDepTuple,
) !?[]const u8 {
    const exact = try std.fmt.allocPrint(a, "{s}/{s}", .{ dep.name, dep.version });
    errdefer a.free(exact);
    if (!config.validModule(exact)) {
        common.cli.err("eb-local: refusing dependency {s}, which is not a module name\n", .{exact});
        a.free(exact);
        return null;
    }
    var best: ?[]const u8 = null;
    var best_tier: u8 = 9;
    var fallback: ?[]const u8 = null;
    for (installed) |cand| {
        const tier = ebDepTier(cand, exact, toolchain) orelse continue;
        if (tier < 3 and (best == null or tier < best_tier)) {
            best = cand;
            best_tier = tier;
        } else if (tier == 4 and fallback == null) {
            fallback = cand;
        }
    }
    if (best) |id| {
        a.free(exact);
        return id;
    }
    if (inst_set.contains(exact)) return exact;
    if (fallback) |id| {
        a.free(exact);
        return id;
    }
    // Check the base module tree.
    // The same tiers, in directory order.
    var owned_best: ?[]const u8 = null;
    var owned_tier: u8 = 9;
    var owned_fallback: ?[]const u8 = null;
    errdefer if (owned_best) |p| a.free(p);
    errdefer if (owned_fallback) |p| a.free(p);
    const base_dir = try std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}", .{ base_cvmfs, tree.rel_root, dep.name });
    defer a.free(base_dir);
    if (fsx.openDir(fsx.cwd, base_dir, true)) |dfd| {
        defer sys.close(dfd);
        var it = try fsx.DirIter.init(a, dfd);
        defer it.deinit(a);
        while (try it.next()) |e| {
            if (!std.mem.endsWith(u8, e.name, ".lua")) continue;
            const v = e.name[0 .. e.name.len - ".lua".len];
            const id = try std.fmt.allocPrint(a, "{s}/{s}", .{ dep.name, v });
            const tier = ebDepTier(id, exact, toolchain) orelse {
                a.free(id);
                continue;
            };
            if (tier < 3 and (owned_best == null or tier < owned_tier)) {
                if (owned_best) |old| a.free(old);
                owned_best = id;
                owned_tier = tier;
            } else if (tier == 4 and owned_fallback == null) {
                owned_fallback = id;
            } else a.free(id);
        }
    } else |_| {}
    if (owned_best) |id| {
        if (owned_fallback) |fb| a.free(fb);
        a.free(exact);
        return id;
    }
    const base_exact = try std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}/{s}.lua", .{ base_cvmfs, tree.rel_root, dep.name, dep.version });
    defer a.free(base_exact);
    if (fsx.statAt(fsx.cwd, base_exact, true)) |_| {
        if (owned_fallback) |fb| a.free(fb);
        return exact;
    } else |_| {}
    if (owned_fallback) |id| {
        a.free(exact);
        return id;
    }
    a.free(exact);
    return null;
}

/// Collect direct dependencies across all three graphs (Lua modulefile,
/// `easybuild/*.eb`, and ELF `DT_RUNPATH`/`DT_RPATH`).
fn collectDirectModuleDeps(
    a: Allocator,
    prefix: []const u8,
    base_cvmfs: []const u8,
    tree: TreeRef,
    mod_id: []const u8,
    sw_abs: []const u8,
    mf_abs: []const u8,
    installed: []const []const u8,
    inst_set: *const std.StringHashMap(void),
) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var seen = std.StringHashMap(void).init(a);

    // Graph 1: Lua modulefile `depends_on` / `load` / `always_load`.
    if (fsx.openRegular(fsx.cwd, mf_abs, false)) |mf| {
        defer sys.close(mf.fd);
        if (fsx.readAll(a, mf.fd, 4 * 1024 * 1024)) |txt| {
            for (parseLuaModuleDeps(a, txt) catch &.{}) |d| {
                if (!seen.contains(d)) {
                    try seen.put(d, {});
                    try out.append(a, d);
                }
            }
        } else |_| {}
    } else |_| {}

    // Graph 2: archived `easybuild/*.eb` toolchain & dependencies.
    const eb_dir = try std.fs.path.join(a, &.{ sw_abs, "easybuild" });
    if (fsx.openDir(fsx.cwd, eb_dir, false)) |dfd| {
        defer sys.close(dfd);
        var it = try fsx.DirIter.init(a, dfd);
        defer it.deinit(a);
        while (try it.next()) |e| {
            if (!std.mem.endsWith(u8, e.name, ".eb")) continue;
            const f = fsx.openRegular(dfd, e.name, false) catch continue;
            defer sys.close(f.fd);
            const body = fsx.readAll(a, f.fd, 4 * 1024 * 1024) catch continue;
            const tc = recipeToolchain(body);
            for (parseEasyconfigDeps(a, body) catch &.{}) |tup| {
                // A dependency whose name and version are the recipe toolchain is resolved
                // with no suffix.
                const prefer: ?EbDepTuple = blk: {
                    const t = tc orelse break :blk null;
                    if (std.mem.eql(u8, tup.name, t.name) and std.mem.eql(u8, tup.version, t.version)) break :blk null;
                    break :blk t;
                };
                if (try resolveEbDepModule(a, tree, base_cvmfs, tup, installed, inst_set, prefer)) |resolved| {
                    if (!std.mem.eql(u8, resolved, mod_id) and !seen.contains(resolved)) {
                        try seen.put(resolved, {});
                        try out.append(a, resolved);
                    }
                }
            }
        }
    } else |_| {}

    // Graph 3: ELF DT_RUNPATH/DT_RPATH local module edges.
    const elf_scan = scanModuleElfGraph(a, prefix, base_cvmfs, mod_id, sw_abs, inst_set) catch ElfGraphScan{
        .local_deps = &.{},
        .externals = &.{},
        .host_libs = &.{},
    };
    for (elf_scan.local_deps) |d| {
        if (!seen.contains(d)) {
            try seen.put(d, {});
            try out.append(a, d);
        }
    }

    return out.toOwnedSlice(a);
}

fn dfsVisit(
    a: Allocator,
    prefix: []const u8,
    tree: TreeRef,
    mod_id: []const u8,
    base_cvmfs: []const u8,
    installed: []const []const u8,
    inst_set: *const std.StringHashMap(void),
    dfs_done: *std.StringHashMap(void),
    visited: *std.StringHashMap(void),
    ordered: *std.ArrayList([]const u8),
    base_seen: *std.StringHashMap(void),
    base_refs: *std.ArrayList(BaseRef),
    miss_seen: *std.StringHashMap(void),
    missing: *std.ArrayList([]const u8),
    external_deps: *std.ArrayList(ExternalDep),
    host_warnings: *std.ArrayList(HostDep),
) !void {
    if (dfs_done.contains(mod_id)) return;
    if (!inst_set.contains(mod_id)) {
        // Check if satisfied by base EESSI installation.
        const slash = std.mem.indexOfScalar(u8, mod_id, '/') orelse return;
        const name = mod_id[0..slash];
        const ver = mod_id[slash + 1 ..];
        const base_lua = try std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}/{s}.lua", .{ base_cvmfs, tree.rel_root, name, ver });
        if (fsx.statAt(fsx.cwd, base_lua, true)) |_| {
            if (!base_seen.contains(mod_id)) {
                try base_seen.put(mod_id, {});
                try base_refs.append(a, .{
                    .eessi_version = tree.eessi_version,
                    .target = tree.target,
                    .module = mod_id,
                    .path = base_lua,
                });
            }
        } else |_| {
            if (!miss_seen.contains(mod_id)) {
                try miss_seen.put(mod_id, {});
                try missing.append(a, mod_id);
            }
        }
        return;
    }

    try dfs_done.put(mod_id, {});
    const slash = std.mem.indexOfScalar(u8, mod_id, '/') orelse return;
    const name = mod_id[0..slash];
    const ver = mod_id[slash + 1 ..];
    const sw_abs = try std.fs.path.join(a, &.{ tree.abs_root, "software", name, ver });
    const mf_abs = try std.fmt.allocPrint(a, "{s}/modules/all/{s}/{s}.lua", .{ tree.abs_root, name, ver });

    // Record ELF external paths and host library warnings while gathering edges.
    const elf_scan = scanModuleElfGraph(a, prefix, base_cvmfs, mod_id, sw_abs, inst_set) catch ElfGraphScan{
        .local_deps = &.{},
        .externals = &.{},
        .host_libs = &.{},
    };
    try external_deps.appendSlice(a, elf_scan.externals);
    try host_warnings.appendSlice(a, elf_scan.host_libs);

    const direct_deps = try collectDirectModuleDeps(a, prefix, base_cvmfs, tree, mod_id, sw_abs, mf_abs, installed, inst_set);
    for (direct_deps) |dep| {
        try dfsVisit(
            a,
            prefix,
            tree,
            dep,
            base_cvmfs,
            installed,
            inst_set,
            dfs_done,
            visited,
            ordered,
            base_seen,
            base_refs,
            miss_seen,
            missing,
            external_deps,
            host_warnings,
        );
    }
    if (!visited.contains(mod_id)) {
        try visited.put(mod_id, {});
        try ordered.append(a, mod_id);
    }
}

fn collectMatchingSources(
    a: Allocator,
    s: config.Settings,
    sources_dir: []const u8,
    nodes: []const ModuleNode,
    out: *std.ArrayList([]const u8),
) !void {
    const restricted_pats = s.closure_restricted_sources.value;
    // EasyBuild stores sources under `sources/<first_letter>/<Name>/...`.
    for (nodes) |n| {
        if (n.name.len == 0) continue;
        // Skip sources whose recipe declares no `source_urls` or sets `download_instructions`
        // unless overridden by a site `!Name` / `allow:Name` entry in `closure.restricted_sources`.
        if (hasRestrictedSourceRecipe(a, s, n.name, n.software_abs)) continue;
        const first = [_]u8{std.ascii.toLower(n.name[0])};
        const pkg_dir = try std.fs.path.join(a, &.{ sources_dir, &first, n.name });
        const dfd = fsx.openDir(fsx.cwd, pkg_dir, false) catch continue;
        defer sys.close(dfd);
        var it = try fsx.DirIter.init(a, dfd);
        defer it.deinit(a);
        while (try it.next()) |e| {
            const st = fsx.statAt(dfd, e.name, false) catch continue;
            if (!st.isReg()) continue;
            if (!isRestrictedSourceOverridden(restricted_pats, e.name)) {
                var blocked = false;
                for (restricted_pats) |pat| {
                    if (pat.len == 0 or pat[0] == '!' or std.mem.startsWith(u8, pat, "allow:")) continue;
                    if (std.mem.indexOf(u8, e.name, pat) != null) {
                        blocked = true;
                        break;
                    }
                }
                if (blocked) continue;
            }
            const rel = try std.fmt.allocPrint(a, "sources/{s}/{s}/{s}", .{ &first, n.name, e.name });
            try out.append(a, rel);
        }
    }
}

/// Produce a `HaveDoc` inventory for every module installed under `prefix`.
pub fn buildHaveDoc(a: Allocator, prefix: []const u8, target_filter: ?[]const u8) !HaveDoc {
    const trees = try discoverTrees(a, prefix);
    var entries: std.ArrayList(HaveEntry) = .empty;
    for (trees) |t| {
        if (target_filter) |tf| {
            if (!std.mem.eql(u8, t.target, tf) and !std.mem.eql(u8, std.fs.path.basename(t.target), tf)) continue;
        }
        const mods = try listTreeModules(a, t);
        for (mods) |m| {
            const slash = std.mem.indexOfScalar(u8, m, '/') orelse continue;
            const name = m[0..slash];
            const ver = m[slash + 1 ..];
            const sw_abs = try std.fs.path.join(a, &.{ t.abs_root, "software", name, ver });
            const mf_abs = try std.fmt.allocPrint(a, "{s}/modules/all/{s}/{s}.lua", .{ t.abs_root, name, ver });
            var tb: u64 = 0;
            var tf_cnt: usize = 0;
            const dig = try hashModuleTreeNormalized(a, sw_abs, mf_abs, prefix, &tb, &tf_cnt);
            try entries.append(a, .{
                .eessi_version = t.eessi_version,
                .target = t.target,
                .module = m,
                .tree_sha256 = try a.dupe(u8, &dig),
            });
        }
    }
    return .{
        .prefix = prefix,
        .entries = try entries.toOwnedSlice(a),
    };
}

test "parseLuaModuleDeps extracts depends_on and load entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lua =
        \\-- EasyBuild modulefile
        \\depends_on("GCCcore/15.2.0")
        \\if not ( isloaded("zlib/1.3.1-GCCcore-15.2.0") ) then
        \\    load("zlib/1.3.1-GCCcore-15.2.0")
        \\end
        \\depends_on("FFTW/3.3.10-GCC-15.2.0", "OpenBLAS/0.3.29-GCC-15.2.0")
    ;
    const deps = try parseLuaModuleDeps(arena.allocator(), lua);
    try std.testing.expectEqual(@as(usize, 4), deps.len);
    try std.testing.expectEqualStrings("GCCcore/15.2.0", deps[0]);
    try std.testing.expectEqualStrings("zlib/1.3.1-GCCcore-15.2.0", deps[1]);
    try std.testing.expectEqualStrings("FFTW/3.3.10-GCC-15.2.0", deps[2]);
    try std.testing.expectEqualStrings("OpenBLAS/0.3.29-GCC-15.2.0", deps[3]);
}

test "scrubLogBytes removes configured secrets, tokens, URL creds, and PEM private keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\export MY_TOKEN=super-secret-value-123
        \\curl -H "Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9" https://alice:hunter2@repo.example/pkg.tar.gz
        \\token ghp_0123456789abcdef0123456789abcdef0123
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\b3BlbnNzaC1rZXktdjEAAAAABG5vbmU=
        \\-----END OPENSSH PRIVATE KEY-----
        \\done
    ;
    const configured = [_]secrets.Resolved{.{ .name = "MY_TOKEN", .value = "super-secret-value-123" }};
    const clean = try scrubLogBytes(a, raw, &configured);
    try std.testing.expect(std.mem.indexOf(u8, clean, "super-secret-value-123") == null);
    try std.testing.expect(std.mem.indexOf(u8, clean, "eyJhbGci") == null);
    try std.testing.expect(std.mem.indexOf(u8, clean, "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, clean, "ghp_0123") == null);
    try std.testing.expect(std.mem.indexOf(u8, clean, "b3BlbnNza") == null);
    try std.testing.expect(std.mem.indexOf(u8, clean, "done") != null);
}

test "verifyGrant checks signature, expiry, and package coverage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(0x55));
    const payload = "closure-grant-v1\ngrantee=alice@site.example\nexpires_at=2027-01-01T00:00:00Z\npackages=ORCA\n";
    const sig = try closure_sig.signRaw(a, kp, payload, closure_sig.grant_namespace);
    const allowed = try closure_sig.parseAllowedSigners(a, try closure_sig.formatAllowedSignerLine(a, "admin@site.example", kp.public_key.bytes));

    const grant = GrantDoc{
        .grantee = "alice@site.example",
        .packages = &.{"ORCA"},
        .expires_at = "2027-01-01T00:00:00Z",
        .issuer = "admin@site.example",
        .signature = sig,
    };
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(grant, .{}, &out.writer);
    const json = try out.toOwnedSlice();

    const ok = try verifyGrant(a, json, allowed, &.{"ORCA"}, "2026-12-08T12:00:00Z");
    try std.testing.expectEqualStrings("alice@site.example", ok.grantee);
    try std.testing.expectError(error.GrantExpired, verifyGrant(a, json, allowed, &.{"ORCA"}, "2028-01-01T00:00:00Z"));
    try std.testing.expectError(error.GrantDoesNotCoverPackage, verifyGrant(a, json, allowed, &.{"VASP"}, "2026-12-08T12:00:00Z"));

    // Malformed expires_at (non-RFC3339 UTC) is rejected
    const bad_grant = GrantDoc{
        .grantee = "alice@site.example",
        .packages = &.{"ORCA"},
        .expires_at = "9999-forever",
        .issuer = "admin@site.example",
        .signature = sig,
    };
    var bad_out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(bad_grant, .{}, &bad_out.writer);
    try std.testing.expectError(error.InvalidGrant, verifyGrant(a, try bad_out.toOwnedSlice(), allowed, &.{"ORCA"}, "2026-12-08T12:00:00Z"));

    // Truncated PEM header followed by a second PEM private key must still redact the second key
    const two_pems =
        \\-----BEGIN RSA PRIVATE KEY-----
        \\truncated-first-key-body
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\second-secret-key-body
        \\-----END OPENSSH PRIVATE KEY-----
        \\after
    ;
    const scrubbed = try scrubLogBytes(a, two_pems, &.{});
    try std.testing.expect(std.mem.indexOf(u8, scrubbed, "second-secret-key-body") == null);
    try std.testing.expect(std.mem.indexOf(u8, scrubbed, "after") != null);
}

test "parseEasyconfigDeps reads toolchain and multi-line dependencies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const eb =
        \\easyblock = 'ConfigureMake'
        \\name = 'App'
        \\version = '2.0'
        \\toolchain = {'name': 'GCCcore', 'version': '15.2.0'}
        \\dependencies = [
        \\    ('zlib', '1.3.1'),
        \\    ('LibA', '1.0', '-extra'),
        \\]
    ;
    const deps = try parseEasyconfigDeps(arena.allocator(), eb);
    try std.testing.expectEqual(@as(usize, 3), deps.len);
    try std.testing.expectEqualStrings("GCCcore", deps[0].name);
    try std.testing.expectEqualStrings("15.2.0", deps[0].version);
    try std.testing.expectEqualStrings("zlib", deps[1].name);
    try std.testing.expectEqualStrings("1.3.1", deps[1].version);
    try std.testing.expectEqualStrings("LibA", deps[2].name);
    try std.testing.expectEqualStrings("1.0", deps[2].version);
}

test "hasNonEmptyListAssign detects missing source_urls" {
    const restricted_eb =
        \\name = 'VASP'
        \\sources = ['vasp.6.4.2.tgz']
        \\# source_urls = ['https://example.invalid']
    ;
    try std.testing.expect(hasNonEmptyListAssign(restricted_eb, "sources"));
    try std.testing.expect(!hasNonEmptyListAssign(restricted_eb, "source_urls"));

    const open_eb =
        \\name = 'zlib'
        \\sources = ['zlib-1.3.1.tar.gz']
        \\source_urls = ['https://zlib.net']
    ;
    try std.testing.expect(hasNonEmptyListAssign(open_eb, "sources"));
    try std.testing.expect(hasNonEmptyListAssign(open_eb, "source_urls"));
}

test "extractModuleFromSoftwarePath parses local software paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pfx = "/home/u/eessi";
    const path = "/home/u/eessi/versions/2026.06/software/linux/x86_64/amd/zen4/software/LibA/1.0-GCCcore-15.2.0/lib";
    try std.testing.expectEqualStrings("LibA/1.0-GCCcore-15.2.0", extractModuleFromSoftwarePath(arena.allocator(), path, pfx).?);
    try std.testing.expect(extractModuleFromSoftwarePath(arena.allocator(), "/opt/vendor/lib", pfx) == null);
    try std.testing.expect(isCoreAbiSoname("libc.so.6"));
    try std.testing.expect(!isCoreAbiSoname("libcuda.so.1"));
}

test "the ELF graph takes a needed library from DT_RPATH only when the file has no DT_RUNPATH" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try fsx.mkdtemp(a, "/tmp", "eb-local-elfgraph-");
    defer fsx.deleteTree(a, fsx.cwd, top) catch {};
    const prefix = try std.fs.path.join(a, &.{ top, "prefix" });
    const old_dir = try std.fs.path.join(a, &.{ top, "ext/old" });
    const new_dir = try std.fs.path.join(a, &.{ top, "ext/new" });
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ old_dir, "libonly.so.1" }), .{});
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ new_dir, "libfar.so.1" }), .{});
    const needed = [_][]const u8{ "libonly.so.1", "libfar.so.1", "libc.so.6" };
    const both = try std.fs.path.join(a, &.{ prefix, "software/app/1.0" });
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ both, "bin/app" }), .{ .needed = &needed, .rpath = old_dir, .runpath = new_dir });
    const legacy = try std.fs.path.join(a, &.{ prefix, "software/legacy/1.0" });
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ legacy, "bin/app" }), .{
        .needed = &needed,
        .rpath = try std.fmt.allocPrint(a, "{s}:{s}", .{ old_dir, new_dir }),
    });
    var inst = std.StringHashMap(void).init(a);

    // DT_RUNPATH present: the loader ignores DT_RPATH, so the library only
    // DT_RPATH reaches is a host library. Both entries stay external paths.
    const with = try scanModuleElfGraph(a, prefix, "/cvmfs/software.eessi.io", "app/1.0", both, &inst);
    try std.testing.expectEqual(@as(usize, 1), with.host_libs.len);
    try std.testing.expectEqualStrings("libonly.so.1", with.host_libs[0].soname);
    try std.testing.expectEqualStrings("bin/app", with.host_libs[0].file);
    try std.testing.expectEqual(@as(usize, 2), with.externals.len);
    try std.testing.expectEqualStrings(new_dir, with.externals[0].path);
    try std.testing.expectEqualStrings(old_dir, with.externals[1].path);

    // DT_RPATH alone reaches both.
    const without = try scanModuleElfGraph(a, prefix, "/cvmfs/software.eessi.io", "legacy/1.0", legacy, &inst);
    try std.testing.expectEqual(@as(usize, 0), without.host_libs.len);
    try std.testing.expectEqual(@as(usize, 2), without.externals.len);
}

test "the ELF graph opens a needed library named with a slash as a path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try fsx.mkdtemp(a, "/tmp", "eb-local-elfgraph-");
    defer fsx.deleteTree(a, fsx.cwd, top) catch {};
    const prefix = try std.fs.path.join(a, &.{ top, "prefix" });
    const sw = try std.fs.path.join(a, &.{ prefix, "software/app/1.0" });
    const abs = try std.fs.path.join(a, &.{ top, "ext/libabs.so.1" });
    const gone = try std.fs.path.join(a, &.{ top, "ext/libgone.so.1" });
    try elfcheck.writeFixture(a, abs, .{});
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ sw, "priv/libpriv.so.1" }), .{});
    const needed = [_][]const u8{ abs, "$ORIGIN/../priv/libpriv.so.1", gone };
    try elfcheck.writeFixture(a, try std.fs.path.join(a, &.{ sw, "bin/app" }), .{ .needed = &needed });
    var inst = std.StringHashMap(void).init(a);

    // The two paths that exist are satisfied; the one that does not is named.
    const scan = try scanModuleElfGraph(a, prefix, "/cvmfs/software.eessi.io", "app/1.0", sw, &inst);
    try std.testing.expectEqual(@as(usize, 1), scan.host_libs.len);
    try std.testing.expectEqualStrings(gone, scan.host_libs[0].soname);
}

test "discoverTrees reads no hidden directory as a CPU target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = try fsx.mkdtemp(a, "/tmp", "eb-local-trees-");
    defer fsx.deleteTree(a, fsx.cwd, prefix) catch {};
    const zen4 = try std.fs.path.join(a, &.{ prefix, "versions/2026.06/software/linux/x86_64/amd/zen4" });
    for ([_][]const u8{
        "software/demo/1",
        "modules/all/demo",
        // The generation of a rebuild run, in the state directory of the tree.
        ".eb-staged-rebuild/generations/fix/software/demo/1",
        ".eb-staged-rebuild/generations/fix/modules/all/demo",
        ".lmod/cache/software",
    }) |rel| try common.atomic.makedirs(try std.fs.path.join(a, &.{ zen4, rel }));
    // A second target beside it is still found.
    try common.atomic.makedirs(try std.fs.path.join(a, &.{ prefix, "versions/2026.06/software/linux/x86_64/generic/software" }));

    const found = try discoverTrees(a, prefix);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("x86_64/amd/zen4", found[0].target);
    try std.testing.expectEqualStrings(zen4, found[0].abs_root);
    try std.testing.expectEqualStrings("x86_64/generic", found[1].target);
}

const tree_rel = "versions/2026.06/software/linux/x86_64";

fn scratchTree(a: Allocator, root: []const u8) !TreeRef {
    return .{
        .eessi_version = "2026.06",
        .target = "x86_64",
        .abs_root = try std.fs.path.join(a, &.{ root, tree_rel }),
        .rel_root = tree_rel,
    };
}

fn writeBytes(path: []const u8, bytes: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

fn readBytes(a: Allocator, path: []const u8) ![]u8 {
    const f = try fsx.openRegular(fsx.cwd, path, false);
    defer sys.close(f.fd);
    return fsx.readAll(a, f.fd, 4 * 1024 * 1024);
}

fn expectChildExit(comptime body: fn () u8) !void {
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.Unexpected;
    if (pid == 0) linux.exit_group(body());
    var status: i32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
    const word: u32 = @bitCast(status);
    const code = if (word & 0x7f == 0) linux.W.EXITSTATUS(word) else 0xff;
    if (code != 0) std.debug.print("child status {d} code {d}\n", .{ word, code });
    try std.testing.expectEqual(@as(u32, 0), code);
}

var refusal_dir: []const u8 = "";

fn refusalChild() u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    var wb: [sys.path_max]u8 = undefined;
    const warn = std.fmt.bufPrint(&wb, "{s}/warn.txt", .{refusal_dir}) catch return 2;
    const fd = sys.openat(fsx.cwd, warn, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch return 3;
    if (linux.errno(linux.dup2(fd, 2)) != .SUCCESS) return 4;
    const tree = TreeRef{
        .eessi_version = "2026.06",
        .target = "x86_64",
        .abs_root = std.fmt.allocPrint(a, "{s}/{s}", .{ refusal_dir, tree_rel }) catch return 5,
        .rel_root = tree_rel,
    };
    var inst = std.StringHashMap(void).init(a);
    const bad = [_]EbDepTuple{
        .{ .name = "..", .version = "1.0" },
        .{ .name = "Foo", .version = ".." },
        .{ .name = "Foo", .version = "../marker" },
        .{ .name = ".", .version = "1.0" },
        .{ .name = "Foo", .version = "." },
        .{ .name = "*", .version = "1" },
    };
    for (bad, 0..) |dep, i| {
        const got = resolveEbDepModule(a, tree, refusal_dir, dep, &.{}, &inst, null) catch return 6;
        if (got != null) return 10 + @as(u8, @intCast(i));
    }
    return 0;
}

test "a dependency name or version with dot-dot is not a module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-mod-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const tree = try scratchTree(a, root);
    const modules = try std.fs.path.join(a, &.{ root, tree.rel_root, "modules" });
    try common.atomic.makedirs(modules);
    try writeBytes(try std.fs.path.join(a, &.{ modules, "1.0.lua" }), "-- name\n");
    const foo = try std.fs.path.join(a, &.{ modules, "all", "Foo" });
    try common.atomic.makedirs(foo);
    try writeBytes(try std.fs.path.join(a, &.{ foo, "...lua" }), "-- version\n");
    var inst = std.StringHashMap(void).init(a);
    const bad = [_]EbDepTuple{
        .{ .name = "..", .version = "1.0" },
        .{ .name = "Foo", .version = ".." },
        .{ .name = "Foo", .version = "../marker" },
        .{ .name = ".", .version = "1.0" },
        .{ .name = "Foo", .version = "." },
        .{ .name = "*", .version = "1" },
    };
    for (bad) |dep| {
        const got = try resolveEbDepModule(a, tree, root, dep, &.{}, &inst, null);
        try std.testing.expect(got == null);
    }

    refusal_dir = root;
    try expectChildExit(refusalChild);
    const warn = try readBytes(a, try std.fs.path.join(a, &.{ root, "warn.txt" }));
    const notes = [_][]const u8{
        "refusing dependency ../1.0",
        "refusing dependency Foo/..",
        "refusing dependency Foo/../marker",
        "refusing dependency ./1.0",
        "refusing dependency Foo/.",
        "refusing dependency */1",
    };
    for (notes) |note| try std.testing.expect(std.mem.indexOf(u8, warn, note) != null);
}

test "a recipe follows its toolchain when two installs share a version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-tc-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const tree = try scratchTree(a, root);
    const installed = [_][]const u8{
        "Py/3.11.5-GCCcore-12.3.0",
        "Py/3.11.5-GCCcore-13.2.0",
    };
    var inst = std.StringHashMap(void).init(a);
    for (installed) |id| try inst.put(id, {});
    const tc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const listed = try resolveEbDepModule(a, tree, root, .{ .name = "Py", .version = "3.11.5" }, &installed, &inst, tc);
    try std.testing.expectEqualStrings("Py/3.11.5-GCCcore-13.2.0", listed.?);

    const sw = try std.fs.path.join(a, &.{ tree.abs_root, "software", "App", "1.0" });
    const eb_dir = try std.fs.path.join(a, &.{ sw, "easybuild" });
    try common.atomic.makedirs(eb_dir);
    try writeBytes(try std.fs.path.join(a, &.{ eb_dir, "App-1.0.eb" }),
        \\name = 'App'
        \\version = '1.0'
        \\toolchain = {'name': 'GCCcore', 'version': '13.2.0'}
        \\dependencies = [('Py', '3.11.5')]
        \\
    );
    const deps = try collectDirectModuleDeps(a, root, root, tree, "App/1.0", sw, "/no/such/module.lua", &installed, &inst);
    try std.testing.expectEqual(@as(usize, 1), deps.len);
    try std.testing.expectEqualStrings("Py/3.11.5-GCCcore-13.2.0", deps[0]);

    const py = try std.fs.path.join(a, &.{ root, tree.rel_root, "modules", "all", "Py" });
    try common.atomic.makedirs(py);
    try writeBytes(try std.fs.path.join(a, &.{ py, "3.11.5-GCCcore-12.3.0.lua" }), "-- old\n");
    try writeBytes(try std.fs.path.join(a, &.{ py, "3.11.5-GCCcore-13.2.0.lua" }), "-- new\n");
    var none = std.StringHashMap(void).init(a);
    const from_base = try resolveEbDepModule(a, tree, root, .{ .name = "Py", .version = "3.11.5" }, &.{}, &none, tc);
    try std.testing.expectEqualStrings("Py/3.11.5-GCCcore-13.2.0", from_base.?);
}

fn plantLua(a: Allocator, root: []const u8, tree: TreeRef, id: []const u8) !void {
    const slash = std.mem.indexOfScalar(u8, id, '/') orelse return error.TestUnexpectedResult;
    const dir = try std.fs.path.join(a, &.{ root, tree.rel_root, "modules", "all", id[0..slash] });
    try common.atomic.makedirs(dir);
    const file = try std.fmt.allocPrint(a, "{s}.lua", .{id[slash + 1 ..]});
    try writeBytes(try std.fs.path.join(a, &.{ dir, file }), "-- module\n");
}

fn expectInstall(a: Allocator, tree: TreeRef, root: []const u8, dep: EbDepTuple, installed: []const []const u8, tc: ?EbDepTuple, want: []const u8) !void {
    var inst = std.StringHashMap(void).init(a);
    for (installed) |id| try inst.put(id, {});
    const got = try resolveEbDepModule(a, tree, root, dep, installed, &inst, tc) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(want, got);
}

fn expectBase(a: Allocator, tree: TreeRef, root: []const u8, dep: EbDepTuple, ids: []const []const u8, tc: ?EbDepTuple, want: []const u8) !void {
    for (ids) |id| try plantLua(a, root, tree, id);
    var none = std.StringHashMap(void).init(a);
    const got = try resolveEbDepModule(a, tree, root, dep, &.{}, &none, tc) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(want, got);
}

test "a toolchain id beats a bare id, a version suffix and a longer version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-tier-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const tree = try scratchTree(a, root);
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };
    const bare_and_tc = [_][]const u8{ "Foo/1.0", "Foo/1.0-GCCcore-13.2.0" };
    try expectInstall(a, tree, root, foo, &bare_and_tc, gcc, "Foo/1.0-GCCcore-13.2.0");
    try expectBase(a, tree, root, foo, &bare_and_tc, gcc, "Foo/1.0-GCCcore-13.2.0");

    const scipy = EbDepTuple{ .name = "SciPy-bundle", .version = "2024.05" };
    const scipy_ids = [_][]const u8{ "SciPy-bundle/2024.05", "SciPy-bundle/2024.05-gfbf-2024a" };
    const gfbf = EbDepTuple{ .name = "gfbf", .version = "2024a" };
    try expectInstall(a, tree, root, scipy, &scipy_ids, gfbf, "SciPy-bundle/2024.05-gfbf-2024a");
    try expectBase(a, tree, root, scipy, &scipy_ids, gfbf, "SciPy-bundle/2024.05-gfbf-2024a");

    const numpy = EbDepTuple{ .name = "numpy", .version = "1.26.4" };
    const numpy_ids = [_][]const u8{
        "numpy/1.26.4-GCCcore-12.3.0-Python-3.11.3",
        "numpy/1.26.4-GCCcore-13.2.0-Python-3.11.3",
    };
    const numpy_want = "numpy/1.26.4-GCCcore-13.2.0-Python-3.11.3";
    try expectInstall(a, tree, root, numpy, &numpy_ids, gcc, numpy_want);
    try expectBase(a, tree, root, numpy, &numpy_ids, gcc, numpy_want);

    const wrong_first = [_][]const u8{ "Foo/1.0-1-GCCcore-13.2.0", "Foo/1.0-GCCcore-13.2.0" };
    const exact_first = [_][]const u8{ "Foo/1.0-GCCcore-13.2.0", "Foo/1.0-1-GCCcore-13.2.0" };
    const dotted = [_][]const u8{ "Foo/1.0-GCCcore-13.2.0.1", "Foo/1.0-GCCcore-13.2.0" };
    try expectInstall(a, tree, root, foo, &wrong_first, gcc, "Foo/1.0-GCCcore-13.2.0");
    try expectInstall(a, tree, root, foo, &exact_first, gcc, "Foo/1.0-GCCcore-13.2.0");
    try expectInstall(a, tree, root, foo, &dotted, gcc, "Foo/1.0-GCCcore-13.2.0");

    const foss_ids = [_][]const u8{ "Bar/2.0-GCCcore-13.2.0", "Bar/2.0-foss-2024a" };
    const foss = EbDepTuple{ .name = "foss", .version = "2024a" };
    try expectInstall(a, tree, root, .{ .name = "Bar", .version = "2.0" }, &foss_ids, foss, "Bar/2.0-foss-2024a");
    try expectBase(a, tree, root, .{ .name = "Bar", .version = "2.0" }, &foss_ids, foss, "Bar/2.0-foss-2024a");

    const system_ids = [_][]const u8{ "Foo/1.0-system-", "Foo/1.0" };
    try expectInstall(a, tree, root, foo, &system_ids, null, "Foo/1.0");
    try expectBase(a, tree, root, foo, &system_ids, null, "Foo/1.0");

    const sw = try std.fs.path.join(a, &.{ tree.abs_root, "software", "App", "1.0" });
    const eb_dir = try std.fs.path.join(a, &.{ sw, "easybuild" });
    try common.atomic.makedirs(eb_dir);
    try writeBytes(try std.fs.path.join(a, &.{ eb_dir, "App-1.0.eb" }),
        \\name = 'App'
        \\version = '1.0'
        \\toolchain = {'name': 'system', 'version': 'system'}
        \\dependencies = [('Foo', '1.0')]
        \\
    );
    var sys_inst = std.StringHashMap(void).init(a);
    for (system_ids) |id| try sys_inst.put(id, {});
    const deps = try collectDirectModuleDeps(a, root, root, tree, "App/1.0", sw, "/no/such/module.lua", &system_ids, &sys_inst);
    try std.testing.expectEqual(@as(usize, 1), deps.len);
    try std.testing.expectEqualStrings("Foo/1.0", deps[0]);
}

test "resolveEbDepModule pins the source order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-src-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const tree = try scratchTree(a, root);
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };
    try plantLua(a, root, tree, "Foo/1.0-GCCcore-13.2.0");
    const bare = [_][]const u8{"Foo/1.0"};
    try expectInstall(a, tree, root, foo, &bare, gcc, "Foo/1.0");
    const older = [_][]const u8{"Foo/1.0-GCCcore-12.3.0"};
    try expectInstall(a, tree, root, foo, &older, gcc, "Foo/1.0-GCCcore-12.3.0");
    const numpy = EbDepTuple{ .name = "numpy", .version = "1.26.4" };
    const numpy_old = "numpy/1.26.4-GCCcore-12.3.0-Python-3.11.3";
    try plantLua(a, root, tree, "numpy/1.26.4-GCCcore-13.2.0-Python-3.11.3");
    const numpy_installed = [_][]const u8{numpy_old};
    try expectInstall(a, tree, root, numpy, &numpy_installed, gcc, numpy_old);
}

fn expectBorrowed(a: Allocator, tree: TreeRef, root: []const u8, dep: EbDepTuple, installed: []const []const u8, tc: ?EbDepTuple, want: []const u8) !void {
    var inst = std.StringHashMap(void).init(a);
    defer inst.deinit();
    for (installed) |id| try inst.put(id, {});
    const got = try resolveEbDepModule(a, tree, root, dep, installed, &inst, tc) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(want, got);
}

test "resolveEbDepModule frees the exact buffer on a borrowed return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-exact-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const tree = try scratchTree(setup, root);
    const gpa = std.testing.allocator;
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };
    const tier1 = [_][]const u8{"Foo/1.0-GCCcore-13.2.0"};
    try expectBorrowed(gpa, tree, root, foo, &tier1, gcc, tier1[0]);
    const tier2 = [_][]const u8{"Foo/1.0-GCCcore-13.2.0-Python-3.11.3"};
    try expectBorrowed(gpa, tree, root, foo, &tier2, gcc, tier2[0]);
    const tier4 = [_][]const u8{"Foo/1.0-foss-2023a"};
    try expectBorrowed(gpa, tree, root, foo, &tier4, gcc, tier4[0]);
    var bare_set = std.StringHashMap(void).init(gpa);
    defer bare_set.deinit();
    try bare_set.put("Foo/1.0", {});
    const bare = try resolveEbDepModule(gpa, tree, root, foo, &.{}, &bare_set, gcc) orelse return error.TestUnexpectedResult;
    defer gpa.free(bare);
    try std.testing.expectEqualStrings("Foo/1.0", bare);
    try plantLua(setup, root, tree, "Foo/1.0-GCCcore-13.2.0");
    var base_set = std.StringHashMap(void).init(gpa);
    defer base_set.deinit();
    const from_base = try resolveEbDepModule(gpa, tree, root, foo, &.{}, &base_set, gcc) orelse return error.TestUnexpectedResult;
    defer gpa.free(from_base);
    try std.testing.expectEqualStrings("Foo/1.0-GCCcore-13.2.0", from_base);
    var none = std.StringHashMap(void).init(gpa);
    defer none.deinit();
    const refused = try resolveEbDepModule(gpa, tree, root, .{ .name = "..", .version = "1.0" }, &.{}, &none, null);
    try std.testing.expect(refused == null);
}

test "resolveEbDepModule frees owned base ids when allocation fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-walk-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const tree = try scratchTree(setup, root);
    // Two toolchain ids and two other ids, plus one unrelated file.
    // Whichever entry is last, both owned ids are already set, so the
    // allocation of that entry's id fails while both are still owned.
    const planted = [_][]const u8{
        "Foo/1.0-GCCcore-13.2.0",
        "Foo/1.0-GCCcore-13.2.0-Python-3.11.3",
        "Foo/1.0-foss-2023a",
        "Foo/1.0-gompi-2023a",
        "Foo/2.0",
    };
    for (planted) |id| try plantLua(setup, root, tree, id);
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };

    var index: usize = 0;
    while (index < 10000) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        var inst = std.StringHashMap(void).init(failing.allocator());
        defer inst.deinit();
        if (resolveEbDepModule(failing.allocator(), tree, root, foo, &.{}, &inst, gcc)) |got| {
            if (!failing.has_induced_failure) {
                const id = got orelse return error.TestUnexpectedResult;
                try std.testing.expect(std.mem.startsWith(u8, id, "Foo/1.0-GCCcore-13.2.0"));
            }
            if (got) |id| failing.allocator().free(id);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        if (!failing.has_induced_failure) break;
    } else return error.TestUnexpectedResult;
}

test "resolveEbDepModule frees a tier-4 base id when allocation fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-walk4-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const tree = try scratchTree(setup, root);
    // No toolchain id is planted, so the walk ends with only the
    // fallback owned and the sweep reaches the base_exact allocation.
    try plantLua(setup, root, tree, "Foo/1.0-foss-2023a");
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };

    var index: usize = 0;
    while (index < 10000) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        var inst = std.StringHashMap(void).init(failing.allocator());
        defer inst.deinit();
        if (resolveEbDepModule(failing.allocator(), tree, root, foo, &.{}, &inst, gcc)) |got| {
            const id = got orelse return error.TestUnexpectedResult;
            defer failing.allocator().free(id);
            if (!failing.has_induced_failure) try std.testing.expectEqualStrings("Foo/1.0-foss-2023a", id);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        if (!failing.has_induced_failure) break;
    } else return error.TestUnexpectedResult;
}

/// Counts the live allocations as long as a `DirIter` buffer. The walks
/// run on an arena, which hides a buffer nobody frees from the leak check.
pub const IterBufs = struct {
    child: Allocator,
    len: usize,
    live: usize = 0,
    peak: usize = 0,

    /// Init builds the counter and records the buffer length of one
    /// directory iterator from child.
    pub fn init(child: Allocator) !IterBufs {
        var probe = try fsx.DirIter.init(child, fsx.cwd);
        defer probe.deinit(child);
        return .{ .child = child, .len = probe.buf.len };
    }

    /// An allocator that counts live directory-iterator buffers.
    pub fn allocator(self: *IterBufs) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn track(self: *IterBufs, old_len: usize, new_len: usize) void {
        if (old_len == self.len) self.live -= 1;
        if (new_len == self.len) {
            self.live += 1;
            if (self.live > self.peak) self.peak = self.live;
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *IterBufs = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.track(0, len);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *IterBufs = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.track(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *IterBufs = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.track(memory.len, new_len);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *IterBufs = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.track(memory.len, 0);
    }
};

test "the closure-plan directory walks free their buffers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-walkbuf-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const tree = try scratchTree(setup, root);
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, "dev", "2026.06", "x86_64", "modules", "all" }));
    try plantLua(setup, root, tree, "Foo/1.0");
    try plantLua(setup, root, tree, "Bar/2.0");
    const cat = try std.fs.path.join(setup, &.{ tree.abs_root, "modules", "tools", "Foo" });
    try common.atomic.makedirs(cat);
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    const link = try std.fs.path.join(setup, &.{ cat, "1.0.lua" });
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, "../../all/Foo/1.0.lua")).ptr, linux.AT.FDCWD, (try sys.z(&zl, link)).ptr });
    const sw = try std.fs.path.join(setup, &.{ tree.abs_root, "software", "Foo", "1.0" });
    const eb_dir = try std.fs.path.join(setup, &.{ sw, "easybuild" });
    try common.atomic.makedirs(eb_dir);
    try writeBytes(try std.fs.path.join(setup, &.{ eb_dir, "Foo-1.0.eb" }),
        \\name = 'Foo'
        \\version = '1.0'
        \\dependencies = [('Bar', '2.0')]
        \\
    );
    const sources = try std.fs.path.join(setup, &.{ root, "sources" });
    const pkg = try std.fs.path.join(setup, &.{ sources, "f", "Foo" });
    try common.atomic.makedirs(pkg);
    try writeBytes(try std.fs.path.join(setup, &.{ pkg, "foo-1.0.tar.gz" }), "x");
    const mf = try std.fs.path.join(setup, &.{ tree.abs_root, "modules", "all", "Foo", "1.0.lua" });
    const s: config.Settings = .{};

    var bufs = try IterBufs.init(setup);
    const a = bufs.allocator();

    const trees = try discoverTrees(a, root);
    try std.testing.expectEqual(@as(usize, 2), trees.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const mods = try listTreeModules(a, tree);
    try std.testing.expectEqual(@as(usize, 2), mods.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const links = try findCategoryLinks(a, tree, "Foo", "1.0");
    try std.testing.expectEqual(@as(usize, 1), links.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    var tb: u64 = 0;
    var tf: usize = 0;
    _ = try hashModuleTreeNormalized(a, sw, mf, null, &tb, &tf);
    try std.testing.expectEqual(@as(usize, 2), tf);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    try std.testing.expect(try checkRestricted(a, s, "Foo", sw) == null);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    try std.testing.expect(!hasRestrictedSourceRecipe(a, s, "Foo", sw));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const installed = [_][]const u8{"Foo/1.0"};
    var inst = std.StringHashMap(void).init(setup);
    for (installed) |id| try inst.put(id, {});
    const deps = try collectDirectModuleDeps(a, root, root, tree, "Foo/1.0", sw, "/no/such/module.lua", &installed, &inst);
    try std.testing.expectEqual(@as(usize, 1), deps.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const node = ModuleNode{
        .name = "Foo",
        .version = "1.0",
        .id = "Foo/1.0",
        .eessi_version = tree.eessi_version,
        .target = tree.target,
        .rel_tree = tree.rel_root,
        .software_abs = sw,
        .modulefile_abs = mf,
        .tree_sha256 = "",
    };
    var srcs: std.ArrayList([]const u8) = .empty;
    try collectMatchingSources(a, s, sources, &.{node}, &srcs);
    try std.testing.expectEqual(@as(usize, 1), srcs.items.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
}

test "the first installed id in one tier wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-tie-i-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const tree = try scratchTree(a, root);
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };
    const ids = [_][]const u8{
        "Foo/1.0-GCCcore-13.2.0-Python-3.11.3",
        "Foo/1.0-GCCcore-13.2.0-Python-3.12.3",
    };
    try expectInstall(a, tree, root, foo, &ids, gcc, ids[0]);
}

fn firstBaseTier(a: Allocator, root: []const u8, tree: TreeRef, dep: EbDepTuple, tc: EbDepTuple) ![]const u8 {
    const exact = try std.fmt.allocPrint(a, "{s}/{s}", .{ dep.name, dep.version });
    const base_dir = try std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}", .{ root, tree.rel_root, dep.name });
    const dfd = try fsx.openDir(fsx.cwd, base_dir, true);
    defer sys.close(dfd);
    var it = try fsx.DirIter.init(a, dfd);
    defer it.deinit(a);
    var count: usize = 0;
    var first: ?[]const u8 = null;
    while (try it.next()) |e| {
        if (!std.mem.endsWith(u8, e.name, ".lua")) continue;
        const v = e.name[0 .. e.name.len - ".lua".len];
        const id = try std.fmt.allocPrint(a, "{s}/{s}", .{ dep.name, v });
        const tier = ebDepTier(id, exact, tc) orelse continue;
        if (tier < 3) {
            count += 1;
            if (first == null) first = id;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    return first orelse error.TestUnexpectedResult;
}

test "the first base-tree id in one tier wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-tie-b-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const tree = try scratchTree(a, root);
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };
    const ids = [_][]const u8{
        "Foo/1.0-GCCcore-13.2.0-Python-3.11.3",
        "Foo/1.0-GCCcore-13.2.0-Python-3.12.3",
    };
    for (ids) |id| try plantLua(a, root, tree, id);
    const want = try firstBaseTier(a, root, tree, foo, gcc);
    try expectBase(a, tree, root, foo, &ids, gcc, want);
}

fn hashLine(a: Allocator, name: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
    var hex: [64]u8 = undefined;
    const digits = "0123456789abcdef";
    for (digest, 0..) |byte, n| {
        hex[n * 2] = digits[byte >> 4];
        hex[n * 2 + 1] = digits[byte & 0xf];
    }
    return std.fmt.allocPrint(a, "{s}  {s}\n", .{ hex, name });
}

fn buildOrderDouble(a: Allocator, bin_dir: []const u8) !void {
    const zig_exe = std.process.Environ.getPosix(std.testing.environ, "EB_LOCAL_TEST_ZIG") orelse {
        std.debug.print("EB_LOCAL_TEST_ZIG is unset\n", .{});
        return error.TestUnexpectedResult;
    };
    const dest = try std.fmt.allocPrint(a, "{s}/eb-stack", .{bin_dir});
    const emit = try std.fmt.allocPrint(a, "-femit-bin={s}", .{dest});
    const home = std.process.Environ.getPosix(std.testing.environ, "HOME") orelse "/tmp";
    const path = std.process.Environ.getPosix(std.testing.environ, "PATH") orelse "/usr/bin:/bin";
    const home_z = try std.fmt.allocPrintSentinel(a, "HOME={s}", .{home}, 0);
    const path_z = try std.fmt.allocPrintSentinel(a, "PATH={s}", .{path}, 0);
    var env_buf = [_:null]?[*:0]const u8{ home_z.ptr, path_z.ptr, null };
    const argv = [_][]const u8{ zig_exe, "build-exe", "tests/cli/eb_stack_double.zig", emit };
    const built = try proc.run(std.testing.allocator, zig_exe, &argv, &env_buf, .{
        .stderr_limit = 1 << 20,
        .timeout_ms = 120_000,
    });
    defer built.deinit(std.testing.allocator);
    switch (built.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("double build failed\n{s}\n", .{built.stderr});
            return error.TestUnexpectedResult;
        },
        .signaled => return error.TestUnexpectedResult,
    }
}

fn orderEnv(a: Allocator, log_path: []const u8) !struct { kv: [:0]u8, buf: [2:null]?[*:0]const u8 } {
    const kv = try std.fmt.allocPrintSentinel(a, "EB_STACK_DOUBLE_LOG={s}", .{log_path}, 0);
    return .{ .kv = kv, .buf = [_:null]?[*:0]const u8{ kv.ptr, null } };
}

test "tryEbStackOrder maps recipes and keeps installed, root and hashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-order-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const bin_dir = try std.fs.path.join(a, &.{ root, "bin" });
    try common.atomic.makedirs(bin_dir);
    try buildOrderDouble(a, bin_dir);

    const tree = try scratchTree(a, root);
    const eb_dir = try std.fs.path.join(a, &.{ tree.abs_root, "software", "Foo", "1.0", "easybuild" });
    try common.atomic.makedirs(eb_dir);
    try writeBytes(try std.fs.path.join(a, &.{ eb_dir, "Foo-1.0.eb" }), "name = 'Foo'\nversion = '1.0'\n");
    const with_mods = try std.fs.path.join(a, &.{ root, "with" });
    try common.atomic.makedirs(try std.fs.path.join(a, &.{ with_mods, tree.rel_root, "modules", "all" }));
    const without_mods = try std.fs.path.join(a, &.{ root, "without" });
    try common.atomic.makedirs(without_mods);

    const installed = [_][]const u8{"Foo/1.0"};
    const requested = [_][]const u8{"Foo/1.0"};
    const log_on = try std.fs.path.join(a, &.{ root, "on.log" });
    var env_on = try orderEnv(a, log_on);
    var bufs = try IterBufs.init(a);
    const on = tryEbStackOrder(bufs.allocator(), tree, &installed, &requested, with_mods, bin_dir, &env_on.buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
    try std.testing.expectEqual(@as(usize, 1), on.order.len);
    try std.testing.expectEqualStrings("Foo/1.0", on.order[0]);
    const want_hash = try hashLine(a, "Foo-1.0.eb");
    const got_hash = on.input_hashes orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(want_hash, got_hash);
    const got_yaml = on.easystack_yaml orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("easy_stack:\n  - Foo-1.0.eb\n", got_yaml);
    const log = try readBytes(a, log_on);
    const mods = try std.fmt.allocPrint(a, "{s}/{s}/modules/all", .{ with_mods, tree.rel_root });
    const installed_line = try std.fmt.allocPrint(a, "--installed\n{s}\n", .{mods});
    try std.testing.expect(std.mem.indexOf(u8, log, installed_line) != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "--root\nFoo\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "--root\nFoo/1.0\n") == null);

    const log_off = try std.fs.path.join(a, &.{ root, "off.log" });
    var env_off = try orderEnv(a, log_off);
    const off = tryEbStackOrder(a, tree, &installed, &requested, without_mods, bin_dir, &env_off.buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Foo/1.0", off.order[0]);
    const quiet = try readBytes(a, log_off);
    try std.testing.expect(std.mem.indexOf(u8, quiet, "--installed\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, quiet, "--root\nFoo\n") != null);
}

test "eb-stack 0.10.0 fixture pairs each ordered recipe with a hash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const order = try readBytes(a, "tests/fixtures/closure/order.txt");
    const hashes = try readBytes(a, "tests/fixtures/closure/hashes.txt");
    const yaml = try readBytes(a, "tests/fixtures/closure/easystack.yaml");
    const rows = [_][]const u8{
        "tests/fixtures/closure/ecs/numpy-1.26.4.eb",
        "tests/fixtures/closure/ecs/SciPy-bundle-2024.05.eb",
        "tests/fixtures/closure/ecs/GCCcore-15.2.0.eb",
    };
    const keys = [_][]const u8{
        "964d003a4b7dfee70a02a3c095a2b35ceec42d5f7754ce6311f3d8945e9fd567  numpy-1.26.4-system-Python-3.11.3\n",
        "73802761aef40deea290df899cce408ff67b4828e98c6d5902b62847a0d5a088  SciPy-bundle-2024.05-system\n",
        "58b57d98b1f682db15efddf387d60f8fac544b17da30ab07a5688bdbb22803e2  GCCcore-15.2.0-system\n",
    };
    for (rows) |row| try std.testing.expect(std.mem.indexOf(u8, order, row) != null);
    for (keys) |key| try std.testing.expect(std.mem.indexOf(u8, hashes, key) != null);
    try std.testing.expectEqualStrings("easyconfigs:\n- numpy-1.26.4.eb\n- SciPy-bundle-2024.05.eb\n- GCCcore-15.2.0.eb\n", yaml);
}

test "the first tier 4 installed id wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-tie-4-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const tree = try scratchTree(a, root);
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };
    const ids = [_][]const u8{
        "Foo/1.0-foss-2023a",
        "Foo/1.0-gompi-2023a",
    };
    try expectInstall(a, tree, root, foo, &ids, gcc, ids[0]);
}

fn firstBaseTier4(a: Allocator, root: []const u8, tree: TreeRef, dep: EbDepTuple, tc: EbDepTuple) ![]const u8 {
    const exact = try std.fmt.allocPrint(a, "{s}/{s}", .{ dep.name, dep.version });
    const base_dir = try std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}", .{ root, tree.rel_root, dep.name });
    const dfd = try fsx.openDir(fsx.cwd, base_dir, true);
    defer sys.close(dfd);
    var it = try fsx.DirIter.init(a, dfd);
    defer it.deinit(a);
    var count: usize = 0;
    var first: ?[]const u8 = null;
    while (try it.next()) |e| {
        if (!std.mem.endsWith(u8, e.name, ".lua")) continue;
        const v = e.name[0 .. e.name.len - ".lua".len];
        const id = try std.fmt.allocPrint(a, "{s}/{s}", .{ dep.name, v });
        const tier = ebDepTier(id, exact, tc) orelse continue;
        if (tier == 4) {
            count += 1;
            if (first == null) first = id;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    return first orelse error.TestUnexpectedResult;
}

test "the first tier 4 base-tree id wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-tie-4b-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const tree = try scratchTree(a, root);
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };
    const ids = [_][]const u8{
        "Foo/1.0-foss-2023a",
        "Foo/1.0-gompi-2023a",
    };
    for (ids) |id| try plantLua(a, root, tree, id);
    const want = try firstBaseTier4(a, root, tree, foo, gcc);
    try expectBase(a, tree, root, foo, &ids, gcc, want);
}

test "resolveEbDepModule frees the exact buffer when nothing matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-none-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const tree = try scratchTree(setup, root);
    const gpa = std.testing.allocator;
    var none = std.StringHashMap(void).init(gpa);
    defer none.deinit();
    const got = try resolveEbDepModule(gpa, tree, root, .{ .name = "Foo", .version = "1.0" }, &.{}, &none, .{ .name = "GCCcore", .version = "13.2.0" });
    try std.testing.expect(got == null);
}

test "resolveEbDepModule frees every base-tree id it does not return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-walk-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const tree = try scratchTree(setup, root);
    const gpa = std.testing.allocator;
    const gcc = EbDepTuple{ .name = "GCCcore", .version = "13.2.0" };
    const foo = EbDepTuple{ .name = "Foo", .version = "1.0" };
    const ids = [_][]const u8{
        "Foo/2.0",
        "Foo/1.0-foss-2023a",
        "Foo/1.0-gompi-2023a",
        "Foo/1.0-GCCcore-13.2.0-a",
        "Foo/1.0-GCCcore-13.2.0-b",
        "Foo/1.0-GCCcore-13.2.0-c",
        "Foo/1.0-GCCcore-13.2.0",
    };
    for (ids) |id| try plantLua(setup, root, tree, id);
    var none = std.StringHashMap(void).init(gpa);
    defer none.deinit();
    const best = try resolveEbDepModule(gpa, tree, root, foo, &.{}, &none, gcc) orelse return error.TestUnexpectedResult;
    defer gpa.free(best);
    try std.testing.expectEqualStrings("Foo/1.0-GCCcore-13.2.0", best);
    try plantLua(setup, root, tree, "Foo/1.0");
    const bare = try resolveEbDepModule(gpa, tree, root, foo, &.{}, &none, null) orelse return error.TestUnexpectedResult;
    defer gpa.free(bare);
    try std.testing.expectEqualStrings("Foo/1.0", bare);
}

fn wholeModuleDigest(body: []const u8, prefix: ?[]const u8) [64]u8 {
    var h = Sha256.init(.{});
    h.update("MOD:");
    updateHashNormalized(&h, body, prefix);
    h.update("\x00");
    var raw: [32]u8 = undefined;
    h.final(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

fn digestOfModule(a: Allocator, body: []const u8, prefix: ?[]const u8) ![64]u8 {
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-modhash-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const mf = try std.fs.path.join(a, &.{ root, "mod.lua" });
    try writeBytes(mf, body);
    const sw = try std.fs.path.join(a, &.{ root, "missing-software" });
    var tb: u64 = 0;
    var tf: usize = 0;
    const dig = try hashModuleTreeNormalized(a, sw, mf, prefix, &tb, &tf);
    try std.testing.expectEqual(@as(u64, body.len), tb);
    try std.testing.expectEqual(@as(usize, 1), tf);
    return dig;
}

fn writeExact(path: []const u8, size: u64) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.Unexpected;
}

fn digestZeros(len: usize) [64]u8 {
    var h = Sha256.init(.{});
    h.update("MOD:");
    var buf: [hash_chunk_len]u8 = undefined;
    @memset(&buf, 0);
    var left = len;
    while (left > 0) {
        const n = @min(left, buf.len);
        h.update(buf[0..n]);
        left -= n;
    }
    h.update("\x00");
    var raw: [32]u8 = undefined;
    h.final(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

const HashCap = struct {
    child: Allocator,
    cap: usize,
    peak: usize = 0,

    fn allocator(self: *HashCap) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *HashCap = @ptrCast(@alignCast(ctx));
        if (len > self.cap) return null;
        const p = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        if (len > self.peak) self.peak = len;
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *HashCap = @ptrCast(@alignCast(ctx));
        if (new_len > self.cap) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > self.peak) self.peak = new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *HashCap = @ptrCast(@alignCast(ctx));
        if (new_len > self.cap) return null;
        const p = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > self.peak) self.peak = new_len;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *HashCap = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "a chunked module file keeps the whole-file digest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fixed = [_]struct { body: []const u8, prefix: ?[]const u8 }{
        .{ .body = "", .prefix = null },
        .{ .body = "module load Foo", .prefix = null },
        .{ .body = "PRE/bin", .prefix = "PRE" },
        .{ .body = "no prefix here", .prefix = "PRE" },
        .{ .body = "aaa", .prefix = "aa" },
        .{ .body = "aaaa", .prefix = "aa" },
        .{ .body = "PRE", .prefix = "" },
        .{ .body = "xPREyPREz", .prefix = "PRE" },
    };
    for (fixed) |case| {
        const dig = try digestOfModule(a, case.body, case.prefix);
        try std.testing.expectEqual(wholeModuleDigest(case.body, case.prefix), dig);
    }

    const pfx = "PRE";
    const straddling = try a.alloc(u8, hash_chunk_len + pfx.len);
    @memset(straddling, 'x');
    std.mem.copyForwards(u8, straddling[hash_chunk_len - 1 ..][0..pfx.len], pfx);
    const dig_s = try digestOfModule(a, straddling, pfx);
    try std.testing.expectEqual(wholeModuleDigest(straddling, pfx), dig_s);

    const many_a = try a.alloc(u8, hash_chunk_len + 3);
    @memset(many_a, 'a');
    const dig_a = try digestOfModule(a, many_a, "aa");
    try std.testing.expectEqual(wholeModuleDigest(many_a, "aa"), dig_a);

    const long_pfx = try a.alloc(u8, hash_chunk_len);
    @memset(long_pfx, 'p');
    const long_body = try a.alloc(u8, long_pfx.len + 2);
    @memcpy(long_body[0..long_pfx.len], long_pfx);
    long_body[long_pfx.len] = 'Z';
    long_body[long_pfx.len + 1] = 'Q';
    const dig_l = try digestOfModule(a, long_body, long_pfx);
    try std.testing.expectEqual(wholeModuleDigest(long_body, long_pfx), dig_l);

    const same_a = try digestOfModule(a, "AAA/bin", "AAA");
    const same_b = try digestOfModule(a, "BBB/bin", "BBB");
    try std.testing.expectEqual(same_a, same_b);
    try std.testing.expectEqual(wholeModuleDigest("AAA/bin", "AAA"), same_a);
}

test "a chunked module hash still folds the software tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-modtree-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const sw = try std.fs.path.join(a, &.{ root, "sw" });
    try common.atomic.makedirs(sw);
    const tool = try std.fs.path.join(a, &.{ sw, "tool" });
    const tool_body = "PRE/bin";
    try writeBytes(tool, tool_body);
    const mf = try std.fs.path.join(a, &.{ root, "mod.lua" });
    const mod_body = "prepend-path PATH PRE/bin";
    try writeBytes(mf, mod_body);
    const prefix: []const u8 = "PRE";
    var tb: u64 = 0;
    var tf: usize = 0;
    const dig = try hashModuleTreeNormalized(a, sw, mf, prefix, &tb, &tf);
    try std.testing.expectEqual(@as(usize, 2), tf);
    try std.testing.expectEqual(@as(u64, mod_body.len + tool_body.len), tb);

    const st = try fsx.statAt(fsx.cwd, tool, false);
    var mb: [16]u8 = undefined;
    const mstr = std.fmt.bufPrint(&mb, "{c}:{o}:", .{ @as(u8, 'F'), st.perm() & 0o777 }) catch unreachable;
    var h = Sha256.init(.{});
    h.update("MOD:");
    updateHashNormalized(&h, mod_body, prefix);
    h.update("\x00");
    h.update(mstr);
    h.update("tool");
    h.update("\x00");
    updateHashNormalized(&h, tool_body, prefix);
    h.update("\x00");
    var raw: [32]u8 = undefined;
    h.final(&raw);
    try std.testing.expectEqual(std.fmt.bytesToHex(raw, .lower), dig);
}

test "a module file of 16 MiB is hashed and one extra byte is refused" {
    try std.testing.expectEqual(@as(u64, 16 * 1024 * 1024), module_byte_limit);
    try std.testing.expectEqual(@as(usize, 64 * 1024), hash_chunk_len);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-modcap-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const mf = try std.fs.path.join(a, &.{ root, "mod.lua" });
    const sw = try std.fs.path.join(a, &.{ root, "missing-software" });
    const limit: u64 = 16 * 1024 * 1024;
    try writeExact(mf, limit);
    var tb: u64 = 0;
    var tf: usize = 0;
    const dig = try hashModuleTreeNormalized(a, sw, mf, null, &tb, &tf);
    try std.testing.expectEqual(limit, tb);
    try std.testing.expectEqual(@as(usize, 1), tf);
    try std.testing.expectEqual(digestZeros(@intCast(limit)), dig);
    try writeExact(mf, limit + 1);
    try std.testing.expectError(error.StreamTooLong, hashModuleTreeNormalized(a, sw, mf, null, &tb, &tf));

    const body = try a.alloc(u8, @intCast(limit));
    @memset(body, 'Q');
    const dig_q = try digestOfModule(a, body, body);
    try std.testing.expectEqual(wholeModuleDigest(body, body), dig_q);

    const huge = try a.alloc(u8, @intCast(limit + 1));
    @memset(huge, 'Q');
    const dig_h = try digestOfModule(a, "abc", huge);
    try std.testing.expectEqual(wholeModuleDigest("abc", huge), dig_h);
}

test "hashing a module file does not allocate the whole file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pfx = "PRE";
    const body = try a.alloc(u8, hash_chunk_len + pfx.len);
    @memset(body, 'x');
    std.mem.copyForwards(u8, body[hash_chunk_len - 1 ..][0..pfx.len], pfx);
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-modcapalloc-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const mf = try std.fs.path.join(a, &.{ root, "mod.lua" });
    try writeBytes(mf, body);
    const sw = try std.fs.path.join(a, &.{ root, "missing-software" });
    var cap = HashCap{ .child = a, .cap = hash_chunk_len };
    var tb: u64 = 0;
    var tf: usize = 0;
    const dig = try hashModuleTreeNormalized(cap.allocator(), sw, mf, pfx, &tb, &tf);
    try std.testing.expect(cap.peak <= hash_chunk_len);
    try std.testing.expect(cap.peak < body.len);
    try std.testing.expectEqual(@as(u64, body.len), tb);
    try std.testing.expectEqual(wholeModuleDigest(body, pfx), dig);
}
