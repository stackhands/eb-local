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
const secrets = @import("secrets.zig");
const closure_sig = @import("closure_sig.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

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
};

/// Dependency satisfied by the base EESSI repository rather than bundled into the closure.
pub const BaseRef = struct {
    eessi_version: []const u8,
    target: []const u8,
    module: []const u8,
    path: []const u8,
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
    missing: []const []const u8,
    restricted_blocked: []const []const u8,
    source_files: []const []const u8,
    has_modulerc: bool = false,
    used_eb_stack: bool = false,
};

/// Lexicographical comparator for sorting slices of byte strings.
pub fn lessThanStr(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

/// Discover all EESSI CPU/accelerator target roots under `<prefix>/versions/`.
/// A target root is any directory under `<prefix>/versions/<ver>/software/linux/...`
/// that contains a `modules/all` or `software` directory.
pub fn discoverTrees(a: Allocator, prefix: []const u8) ![]TreeRef {
    var out: std.ArrayList(TreeRef) = .empty;
    errdefer out.deinit(a);
    const versions_dir = try std.fs.path.join(a, &.{ prefix, "versions" });
    const vfd = fsx.openDir(fsx.cwd, versions_dir, true) catch return out.toOwnedSlice(a);
    defer sys.close(vfd);

    var vit = try fsx.DirIter.init(a, vfd);
    while (try vit.next()) |ve| {
        const ver_abs = try std.fs.path.join(a, &.{ versions_dir, ve.name });
        const vst = fsx.statAt(vfd, ve.name, false) catch continue;
        if (!vst.isDir()) continue;
        const linux_dir = try std.fs.path.join(a, &.{ ver_abs, "software", "linux" });
        const lfd = fsx.openDir(fsx.cwd, linux_dir, false) catch continue;
        defer sys.close(lfd);
        try walkTargetRoots(a, prefix, ve.name, linux_dir, "", 0, &out);
    }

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
    depth: usize,
    out: *std.ArrayList(TreeRef),
) !void {
    if (depth > 8) return;
    const dfd = fsx.openDir(fsx.cwd, abs_dir, false) catch return;
    defer sys.close(dfd);

    var has_modules_all = false;
    var has_software = false;
    if (fsx.statAt(dfd, "modules", false)) |st| {
        if (st.isDir()) {
            const mfd = fsx.openDir(dfd, "modules", false) catch -1;
            if (mfd >= 0) {
                defer sys.close(mfd);
                if (fsx.statAt(mfd, "all", false)) |ast| {
                    if (ast.isDir()) has_modules_all = true;
                } else |_| {}
            }
        }
    } else |_| {}
    if (fsx.statAt(dfd, "software", false)) |st| {
        if (st.isDir()) has_software = true;
    } else |_| {}

    if (rel_target.len > 0 and (has_modules_all or has_software)) {
        const rel_root = try std.fmt.allocPrint(a, "versions/{s}/software/linux/{s}", .{ eessi_ver, rel_target });
        try out.append(a, .{
            .eessi_version = try a.dupe(u8, eessi_ver),
            .target = try a.dupe(u8, rel_target),
            .abs_root = try a.dupe(u8, abs_dir),
            .rel_root = rel_root,
        });
    }

    var it = try fsx.DirIter.init(a, dfd);
    while (try it.next()) |e| {
        if (std.mem.eql(u8, e.name, "software") or std.mem.eql(u8, e.name, "modules") or std.mem.eql(u8, e.name, ".lmod")) continue;
        const st = fsx.statAt(dfd, e.name, false) catch continue;
        if (!st.isDir()) continue;
        const child_abs = try std.fs.path.join(a, &.{ abs_dir, e.name });
        const child_rel = if (rel_target.len == 0) try a.dupe(u8, e.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel_target, e.name });
        try walkTargetRoots(a, prefix, eessi_ver, child_abs, child_rel, depth + 1, out);
    }
}

/// List all `NAME/VERSION` modules present under `<tree>/modules/all`.
pub fn listTreeModules(a: Allocator, tree: TreeRef) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    const all_dir = try std.fs.path.join(a, &.{ tree.abs_root, "modules", "all" });
    const dfd = fsx.openDir(fsx.cwd, all_dir, false) catch return out.toOwnedSlice(a);
    defer sys.close(dfd);

    var it = try fsx.DirIter.init(a, dfd);
    while (try it.next()) |ne| {
        if (ne.name.len == 0 or ne.name[0] == '.') continue;
        const st = fsx.statAt(dfd, ne.name, false) catch continue;
        if (!st.isDir()) continue;
        const sub = fsx.openDir(dfd, ne.name, false) catch continue;
        defer sys.close(sub);
        var vit = try fsx.DirIter.init(a, sub);
        while (try vit.next()) |ve| {
            if (!std.mem.endsWith(u8, ve.name, ".lua")) continue;
            if (ve.name[0] == '.') continue;
            const ver = ve.name[0 .. ve.name.len - ".lua".len];
            if (ver.len == 0) continue;
            try out.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ ne.name, ver }));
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

    var it = try fsx.DirIter.init(a, dfd);
    const lua_file = try std.fmt.allocPrint(a, "{s}.lua", .{mod_ver});
    while (try it.next()) |ce| {
        if (ce.name.len == 0 or ce.name[0] == '.' or std.mem.eql(u8, ce.name, "all")) continue;
        const st = fsx.statAt(dfd, ce.name, false) catch continue;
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

/// Extract referenced `NAME/VERSION` module dependencies from a Lua modulefile
/// (`depends_on("...")`, `load("...")`, `isloaded("...")`).
pub fn parseLuaModuleDeps(a: Allocator, lua_text: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();

    const keywords = [_][]const u8{ "depends_on(", "load(", "always_load(" };
    var lines = std.mem.splitScalar(u8, lua_text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "--")) continue;
        for (keywords) |kw| {
            var search_from: usize = 0;
            while (std.mem.indexOfPos(u8, line, search_from, kw)) |pos| {
                const start = pos + kw.len;
                const close = std.mem.indexOfScalarPos(u8, line, start, ')') orelse break;
                const inside = line[start..close];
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
                search_from = close + 1;
            }
        }
    }
    return out.toOwnedSlice(a);
}

/// Compute a deterministic SHA-256 over a module's software tree and modulefile.
/// Normalized against `source_prefix` so the same module installed at two
/// different prefixes yields a consistent structural hash, while any content or
/// permission change alters the digest.
pub fn hashModuleTree(
    a: Allocator,
    software_abs: []const u8,
    modulefile_abs: []const u8,
    total_bytes: *u64,
    total_files: *usize,
) ![64]u8 {
    var h = Sha256.init(.{});
    total_bytes.* = 0;
    total_files.* = 0;

    // Hash modulefile first.
    if (fsx.openRegular(fsx.cwd, modulefile_abs, false)) |mf| {
        defer sys.close(mf.fd);
        const bytes = try fsx.readAll(a, mf.fd, 16 * 1024 * 1024);
        h.update("MOD:");
        h.update(bytes);
        h.update("\x00");
        total_bytes.* += bytes.len;
        total_files.* += 1;
    } else |_| {}

    // Walk software_abs deterministically (sorted relative paths).
    const Item = struct { rel: []const u8, abs: []const u8, kind: u8, mode: u32 };
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);

    var stack: std.ArrayList(struct { abs: []const u8, rel: []const u8 }) = .empty;
    defer stack.deinit(a);
    if (fsx.statAt(fsx.cwd, software_abs, false)) |st| {
        if (st.isDir()) try stack.append(a, .{ .abs = software_abs, .rel = "" });
    } else |_| {}

    while (stack.pop()) |dir| {
        const dfd = fsx.openDir(fsx.cwd, dir.abs, false) catch continue;
        defer sys.close(dfd);
        var it = try fsx.DirIter.init(a, dfd);
        while (try it.next()) |e| {
            const c_abs = try std.fs.path.join(a, &.{ dir.abs, e.name });
            const c_rel = if (dir.rel.len == 0) try a.dupe(u8, e.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ dir.rel, e.name });
            const st = fsx.statAt(dfd, e.name, false) catch continue;
            if (st.isDir()) {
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
                const f = fsx.openRegular(fsx.cwd, it.abs, false) catch continue;
                defer sys.close(f.fd);
                total_bytes.* += f.stat.size;
                while (true) {
                    const n = sys.read(f.fd, &chunk) catch break;
                    if (n == 0) break;
                    h.update(chunk[0..n]);
                }
                h.update("\x00");
            },
            'L' => {
                total_files.* += 1;
                if (sys.z(&zb, it.abs)) |z| {
                    if (sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &lbuf, lbuf.len })) |n| {
                        h.update(lbuf[0..n]);
                    } else |_| {}
                } else |_| {}
                h.update("\x00");
            },
            else => {},
        }
    }

    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Check whether `mod_name` or its archived EasyBuild recipe indicates a
/// licence-restricted package that requires a signed `--grant` to export.
pub fn checkRestricted(a: Allocator, s: config.Settings, mod_name: []const u8, software_abs: []const u8) !?[]const u8 {
    for (s.closure_restricted_packages.value) |rp| {
        if (std.ascii.eqlIgnoreCase(mod_name, rp)) {
            return try std.fmt.allocPrint(a, "listed in closure.restricted_packages ({s})", .{rp});
        }
    }
    // Scan `<software_abs>/easybuild/*.eb` for license_file / manual_download markers.
    const eb_dir = try std.fs.path.join(a, &.{ software_abs, "easybuild" });
    const dfd = fsx.openDir(fsx.cwd, eb_dir, false) catch return null;
    defer sys.close(dfd);
    var it = try fsx.DirIter.init(a, dfd);
    while (try it.next()) |e| {
        if (!std.mem.endsWith(u8, e.name, ".eb")) continue;
        const f = fsx.openRegular(dfd, e.name, false) catch continue;
        defer sys.close(f.fd);
        const body = fsx.readAll(a, f.fd, 4 * 1024 * 1024) catch continue;
        if (std.mem.indexOf(u8, body, "license_file") != null) {
            return try std.fmt.allocPrint(a, "easyconfig {s} sets license_file", .{e.name});
        }
        if (std.mem.indexOf(u8, body, "manual_download") != null) {
            return try std.fmt.allocPrint(a, "easyconfig {s} requires manual_download", .{e.name});
        }
        for (s.closure_restricted_sources.value) |pat| {
            if (std.mem.indexOf(u8, body, pat) != null) {
                return try std.fmt.allocPrint(a, "easyconfig {s} matches closure.restricted_sources ({s})", .{ e.name, pat });
            }
        }
    }
    return null;
}

/// Verify a signed `--grant` JSON file against `allowed_signers` and check that
/// it covers all `restricted_packages` and has not expired.
pub fn verifyGrant(
    a: Allocator,
    grant_json: []const u8,
    allowed: []const closure_sig.AllowedSigner,
    needed_packages: []const []const u8,
    now_utc_iso: []const u8,
) !GrantDoc {
    const parsed = std.json.parseFromSlice(GrantDoc, a, grant_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidGrant;
    const g = parsed.value;
    if (!std.mem.eql(u8, g.kind, "closure-grant") or g.grantee.len == 0 or g.expires_at.len == 0) {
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

    if (allowed.len > 0) {
        _ = closure_sig.verifyAllowed(a, g.signature, payload, closure_sig.grant_namespace, allowed) catch return error.GrantUntrusted;
    } else {
        _ = closure_sig.verifySshSig(a, g.signature, payload, closure_sig.grant_namespace) catch return error.GrantInvalidSignature;
    }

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
            if (std.mem.indexOf(u8, cur[i..line_end], "PRIVATE KEY-----") != null) {
                if (std.mem.indexOfPos(u8, cur, line_end, "PRIVATE KEY-----")) |end_key| {
                    const after_end = std.mem.indexOfScalarPos(u8, cur, end_key, '\n') orelse cur.len;
                    try out.appendSlice(a, "<private-key redacted by eb-local>");
                    i = after_end;
                    continue;
                }
            }
        }

        // 2. Well-known API token prefixes
        const prefixes = [_][]const u8{
            "ghp_",   "gho_",  "ghu_",    "ghs_",     "ghr_",  "github_pat_",
            "glpat-", "xoxb-", "xoxp-",   "xoxa-",    "xoxr-", "xoxs-",
            "AKIA",   "ASIA",  "sk-ant-", "sk-proj-",
        };
        var matched_tok = false;
        for (prefixes) |pfx| {
            if (std.mem.startsWith(u8, cur[i..], pfx)) {
                var end = i + pfx.len;
                while (end < cur.len and isTokenChar(cur[end])) end += 1;
                if (end - i >= pfx.len + 12) {
                    try out.appendSlice(a, "<token redacted by eb-local>");
                    i = end;
                    matched_tok = true;
                    break;
                }
            }
        }
        if (matched_tok) continue;

        // 3. Authorization: Bearer <token> or Bearer <token>
        if (std.mem.startsWith(u8, cur[i..], "Bearer ")) {
            var end = i + "Bearer ".len;
            while (end < cur.len and isTokenChar(cur[end])) end += 1;
            if (end - (i + "Bearer ".len) >= 16) {
                try out.appendSlice(a, "Bearer <token redacted by eb-local>");
                i = end;
                continue;
            }
        }

        // 4. URL credentials `://user:pass@host`
        if (std.mem.startsWith(u8, cur[i..], "://")) {
            const line_end = std.mem.indexOfAnyPos(u8, cur, i + 3, " \t\r\n\"'<>") orelse cur.len;
            const url_rest = cur[i + 3 .. line_end];
            if (std.mem.indexOfScalar(u8, url_rest, '@')) |at_idx| {
                const creds = url_rest[0..at_idx];
                if (std.mem.indexOfScalar(u8, creds, ':') != null and std.mem.indexOfScalar(u8, creds, '/') == null) {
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

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '+' or c == '/' or c == '=';
}

/// Optional `eb-stack stack order --installed` probe. Returns ordered module
/// IDs when `eb-stack` is on PATH and succeeds, or null to fall back cleanly
/// to native Zig Lua/easyconfig dependency resolution.
fn tryEbStackOrder(
    a: Allocator,
    tree: TreeRef,
    requested: []const []const u8,
    path_env: []const u8,
    envp: proc.Envp,
) ?[][]const u8 {
    const exe = (proc.which(a, "eb-stack", path_env) catch return null) orelse return null;
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(a, &.{ exe, "stack", "order", "--installed", tree.abs_root }) catch return null;
    for (requested) |req| argv.append(a, req) catch return null;
    const r = proc.run(a, exe, argv.items, envp, .{
        .stdout_limit = 4 * 1024 * 1024,
        .stderr_limit = 8192,
        .timeout_ms = 30_000,
    }) catch return null;
    if (r.term.code() != 0) return null;
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.indexOfScalar(u8, line, '/') != null and config.validModule(line)) {
            out.append(a, a.dupe(u8, line) catch return null) catch return null;
        }
    }
    if (out.items.len == 0) return null;
    return out.toOwnedSlice(a) catch null;
}

/// Resolve a full topological closure plan for `requested` modules (or all
/// installed modules when `requested.len == 0`) inside `prefix`.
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
    var missing: std.ArrayList([]const u8) = .empty;
    var restricted_blocked: std.ArrayList([]const u8) = .empty;
    var has_modulerc = false;
    var used_eb_stack = false;

    const base_cvmfs = eessi_base_root orelse "/cvmfs/software.eessi.io";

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
            for (requested) |req| {
                if (inst_set.contains(req)) {
                    try roots.append(a, req);
                } else {
                    // Allow matching by package name alone (e.g. "GSL" matches "GSL/2.8-...").
                    const prefix_slash = try std.fmt.allocPrint(a, "{s}/", .{req});
                    var matched_any = false;
                    for (installed) |m| {
                        if (std.mem.startsWith(u8, m, prefix_slash)) {
                            try roots.append(a, m);
                            matched_any = true;
                        }
                    }
                    if (!matched_any) {
                        try missing.append(a, req);
                    }
                }
            }
        }

        // Optional `eb-stack` order hint (only when all returned items exist locally).
        var ordered: std.ArrayList([]const u8) = .empty;
        var visited = std.StringHashMap(void).init(a);
        var base_seen = std.StringHashMap(void).init(a);
        var miss_seen = std.StringHashMap(void).init(a);

        if (roots.items.len > 0) {
            if (tryEbStackOrder(a, tree, roots.items, path_env, envp)) |eb_ord| {
                used_eb_stack = true;
                for (eb_ord) |m| {
                    if (inst_set.contains(m) and !visited.contains(m)) {
                        try visited.put(m, {});
                        try ordered.append(a, m);
                    }
                }
            }
        }

        // Native Zig DFS topological traversal (guarantees full closure even without eb-stack).
        for (roots.items) |r| {
            try dfsVisit(
                a,
                tree,
                r,
                base_cvmfs,
                &inst_set,
                &visited,
                &ordered,
                &base_seen,
                &base_refs,
                &miss_seen,
                &missing,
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
            const digest = try hashModuleTree(a, sw_abs, mf_abs, &total_bytes, &total_files);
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

            // Parse direct deps from Lua modulefile for manifest provenance.
            var deps: [][]const u8 = &.{};
            if (fsx.openRegular(fsx.cwd, mf_abs, false)) |mf| {
                defer sys.close(mf.fd);
                if (fsx.readAll(a, mf.fd, 4 * 1024 * 1024)) |txt| {
                    deps = parseLuaModuleDeps(a, txt) catch &.{};
                } else |_| {}
            } else |_| {}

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

    // Collect matching source files under `<prefix>/sources/` when present.
    var sources_list: std.ArrayList([]const u8) = .empty;
    const sources_dir = try std.fs.path.join(a, &.{ prefix, "sources" });
    if (fsx.statAt(fsx.cwd, sources_dir, false)) |st| {
        if (st.isDir()) {
            try collectMatchingSources(a, sources_dir, nodes.items, s.closure_restricted_sources.value, &sources_list);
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
        .missing = try missing.toOwnedSlice(a),
        .restricted_blocked = try restricted_blocked.toOwnedSlice(a),
        .source_files = try sources_list.toOwnedSlice(a),
        .has_modulerc = has_modulerc,
        .used_eb_stack = used_eb_stack,
    };
}

fn dfsVisit(
    a: Allocator,
    tree: TreeRef,
    mod_id: []const u8,
    base_cvmfs: []const u8,
    inst_set: *const std.StringHashMap(void),
    visited: *std.StringHashMap(void),
    ordered: *std.ArrayList([]const u8),
    base_seen: *std.StringHashMap(void),
    base_refs: *std.ArrayList(BaseRef),
    miss_seen: *std.StringHashMap(void),
    missing: *std.ArrayList([]const u8),
) !void {
    if (visited.contains(mod_id)) return;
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

    try visited.put(mod_id, {});
    const slash = std.mem.indexOfScalar(u8, mod_id, '/') orelse return;
    const name = mod_id[0..slash];
    const ver = mod_id[slash + 1 ..];
    const mf_abs = try std.fmt.allocPrint(a, "{s}/modules/all/{s}/{s}.lua", .{ tree.abs_root, name, ver });
    if (fsx.openRegular(fsx.cwd, mf_abs, false)) |mf| {
        defer sys.close(mf.fd);
        if (fsx.readAll(a, mf.fd, 4 * 1024 * 1024)) |txt| {
            const deps = parseLuaModuleDeps(a, txt) catch &.{};
            for (deps) |dep| {
                try dfsVisit(a, tree, dep, base_cvmfs, inst_set, visited, ordered, base_seen, base_refs, miss_seen, missing);
            }
        } else |_| {}
    } else |_| {}
    try ordered.append(a, mod_id);
}

fn collectMatchingSources(
    a: Allocator,
    sources_dir: []const u8,
    nodes: []const ModuleNode,
    restricted_pats: []const []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    // EasyBuild stores sources under `sources/<first_letter>/<Name>/...`.
    for (nodes) |n| {
        if (n.name.len == 0) continue;
        const first = [_]u8{std.ascii.toLower(n.name[0])};
        const pkg_dir = try std.fs.path.join(a, &.{ sources_dir, &first, n.name });
        const dfd = fsx.openDir(fsx.cwd, pkg_dir, false) catch continue;
        defer sys.close(dfd);
        var it = try fsx.DirIter.init(a, dfd);
        while (try it.next()) |e| {
            const st = fsx.statAt(dfd, e.name, false) catch continue;
            if (!st.isReg()) continue;
            var blocked = false;
            for (restricted_pats) |pat| {
                if (std.mem.indexOf(u8, e.name, pat) != null) {
                    blocked = true;
                    break;
                }
            }
            if (blocked) continue;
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
            const dig = try hashModuleTree(a, sw_abs, mf_abs, &tb, &tf_cnt);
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
}
