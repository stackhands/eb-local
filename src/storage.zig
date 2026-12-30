//! Where a build may write: the allocation's own node-local mount, and a
//! durable installation prefix that is neither node-local nor shared
//! scratch. Mounts are read from /proc/self/mountinfo.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const build_options = @import("build_options");
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const mount_table = @import("mountinfo.zig");
const testscratch = @import("testscratch.zig");
const Allocator = std.mem.Allocator;

const dent_buf_len: usize = 64 * 1024;
/// lstat-equivalent flags: do not follow, do not trigger autofs, do not
/// flush cached attributes. Paired with `fsx.meta_statx_mask` so a cleanup
/// walk does not ask a metadata server for size or timestamps.
const stat_walk_flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;

const Dent = struct {
    name: []u8,
    ino: u64,
};

fn lessIno(_: void, x: Dent, y: Dent) bool {
    if (x.ino != y.ino) return x.ino < y.ino;
    return std.mem.lessThan(u8, x.name, y.name);
}

/// Why a path was refused: in `message`, what was refused and why, as one
/// clause; in `fix`, what changes that, naming the setting, variable or
/// command, and for a setting its value and where it was set.
pub const Refusal = struct {
    message: []const u8 = "",
    fix: []const u8 = "",
};

/// `error.Refused` when a path may not be used, with what and why in the
/// `Refusal`.
pub const Error = error{Refused} || Allocator.Error;

fn refuse(a: Allocator, r: *Refusal, comptime what: []const u8, what_args: anytype, comptime fix: []const u8, fix_args: anytype) Error {
    const message = try std.fmt.allocPrint(a, what, what_args);
    // Not errdefer: every return is an error, and r keeps the message.
    const fixed = std.fmt.allocPrint(a, fix, fix_args) catch |e| {
        a.free(message);
        return e;
    };
    r.* = .{ .message = message, .fix = fixed };
    return error.Refused;
}

/// Format `e` with its kernel errno when it maps to `sys.Error`, otherwise
/// return the Zig error name.
pub fn describeError(e: anyerror) []const u8 {
    return if (sys.asError(e)) |se| sys.describe(se) else @errorName(e);
}

/// A line of `/proc/self/mountinfo`: where the file system is mounted, its
/// type, and its mount options. The lines are split by `mount_table.entries`.
pub const Mount = struct {
    target: []const u8,
    fstype: []const u8,
    options: []const u8,
};

/// The mount `path` lies on: the last entry (a later mount covers an
/// earlier one) whose target is `path` or a parent of it.
/// A line with no mount-options field is skipped.
pub fn mountOf(a: Allocator, text: []const u8, path: []const u8) Allocator.Error!?Mount {
    var best: ?Mount = null;
    const list = try mount_table.entries(a, text);
    for (list) |e| {
        const options = e.options orelse continue;
        const target = e.target;
        const inside = std.mem.eql(u8, target, "/") or std.mem.eql(u8, path, target) or
            (std.mem.startsWith(u8, path, target) and path.len > target.len and path[target.len] == '/');
        if (!inside) continue;
        if (best) |b| if (target.len < b.target.len) continue;
        best = .{ .target = target, .fstype = e.fstype, .options = options };
    }
    return best;
}

const Seen = struct { dev: u64, ino: u64, end_idx: usize };

fn pathOf(a: Allocator, parts: []const []const u8) Allocator.Error![]const u8 {
    if (parts.len == 0) return "/";
    var out: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        try out.append(a, '/');
        try out.appendSlice(a, p);
    }
    return out.items;
}

fn readLink(a: Allocator, path: []const u8) (Allocator.Error || error{ NameTooLong, Unexpected })![]const u8 {
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, path) catch return error.NameTooLong;
    var buf: [sys.path_max]u8 = undefined;
    const n = linux.readlinkat(linux.AT.FDCWD, zp.ptr, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS or n == 0) return error.Unexpected;
    // `n == buf.len` is truncation. Keeping the link's own name would hide a
    // target that points outside the prefix.
    if (n >= buf.len) return error.NameTooLong;
    return try a.dupe(u8, buf[0..n]);
}

fn existsDir(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, false) catch return false;
    return st.isDir();
}

/// `path` made absolute and normal as `readlink -m` does. A symbolic link is
/// resolved even when its target does not exist yet, so `link/..` is the
/// parent of the link's target and a dangling link onto shared scratch is
/// visible to the prefix check. A link cycle is kept as a literal component,
/// which is what `readlink -m` prints, instead of being walked forever.
pub fn canonical(a: Allocator, path: []const u8, cwd: []const u8) (Allocator.Error || error{ NameTooLong, Unexpected })![]const u8 {
    const abs = if (path.len > 0 and path[0] == '/') path else try std.fs.path.join(a, &.{ cwd, path });
    var pending: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, abs, '/');
    while (it.next()) |part| try pending.append(a, part);
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.ArrayList(Seen) = .empty;
    var links: usize = 0;
    var missing = false;
    var idx: usize = 0;
    while (idx < pending.items.len) {
        while (seen.items.len > 0 and seen.items[seen.items.len - 1].end_idx <= idx) _ = seen.pop();
        const part = pending.items[idx];
        if (part.len == 0 or std.mem.eql(u8, part, ".")) {
            idx += 1;
            continue;
        }
        if (std.mem.eql(u8, part, "..")) {
            if (out.items.len > 0) _ = out.pop();
            if (missing and existsDir(try pathOf(a, out.items))) missing = false;
            idx += 1;
            continue;
        }
        if (missing) {
            try out.append(a, part);
            idx += 1;
            continue;
        }
        const next = try pathOf(a, try joined(a, out.items, part));
        const st = fsx.statAt(fsx.cwd, next, false) catch {
            missing = true;
            try out.append(a, part);
            idx += 1;
            continue;
        };
        if (!st.isLink()) {
            try out.append(a, part);
            idx += 1;
            continue;
        }
        var loop = false;
        for (seen.items) |s| if (s.dev == st.dev and s.ino == st.ino) {
            loop = true;
            break;
        };
        if (loop or links >= 40) {
            // The same link again in its own expansion, or more links than
            // Linux will follow: readlink -m stops and keeps the name.
            missing = true;
            try out.append(a, part);
            idx += 1;
            continue;
        }
        links += 1;
        const target = try readLink(a, next);
        var extra: std.ArrayList([]const u8) = .empty;
        if (target.len > 0 and target[0] == '/') {
            out.clearRetainingCapacity();
            missing = false;
        }
        var ti = std.mem.tokenizeScalar(u8, target, '/');
        while (ti.next()) |c| try extra.append(a, c);
        const delta: isize = @as(isize, @intCast(extra.items.len)) - 1;
        for (seen.items) |*s| {
            s.end_idx = @intCast(@as(isize, @intCast(s.end_idx)) + delta);
        }
        try seen.append(a, .{ .dev = st.dev, .ino = st.ino, .end_idx = idx + extra.items.len });
        // The link component is replaced by its target; idx stays so the
        // target is what the next iteration reads.
        var neu: std.ArrayList([]const u8) = .empty;
        try neu.appendSlice(a, pending.items[0..idx]);
        try neu.appendSlice(a, extra.items);
        try neu.appendSlice(a, pending.items[idx + 1 ..]);
        pending = neu;
    }
    return pathOf(a, out.items);
}

fn joined(a: Allocator, parts: []const []const u8, last: []const u8) Allocator.Error![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(a, parts);
    try all.append(a, last);
    return all.items;
}

/// Whether `path` is `root` or below it, compared by whole components; both
/// are already canonical.
fn trimTrailingSlash(p: []const u8) []const u8 {
    if (p.len <= 1) return p;
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') end -= 1;
    return p[0..end];
}

/// True when `path` is `root` or a path below it, by whole components.
pub fn under(path: []const u8, root: []const u8) bool {
    const r = trimTrailingSlash(root);
    const p = trimTrailingSlash(path);
    if (std.mem.eql(u8, r, "/")) return p.len > 0 and p[0] == '/';
    if (std.mem.eql(u8, p, r)) return true;
    return std.mem.startsWith(u8, p, r) and p.len > r.len and p[r.len] == '/';
}

/// The allocation's node-local mount that `jobRoot` checked.
pub const JobRoot = struct {
    path: []const u8,
};

/// storage.node_local_mount unless the site sets it: the user, a dot and
/// the job id.
pub const default_mount = "%u.%j";

/// The site file's node-local settings, each with where it was set, as
/// `eb-local config` shows it.
pub const NodeLocal = struct {
    root: []const u8,
    root_from: []const u8 = "default",
    mount: []const u8 = default_mount,
    mount_from: []const u8 = "default",
    fstype: []const u8 = "xfs",
    fstype_from: []const u8 = "default",
};

// What changes a refusal of the job's mount, for Refusal.fix.
const where_fix = "storage.node_local_root, {s} [{s}], and storage.node_local_mount, {s} [{s}], name it; " ++
    "build in an allocation that has a node-local disk, or set them in the site file to where Slurm mounts your job's node-local disk";
const job_fix = "eb-local finds the job's node-local mount by it; run eb-local inside the allocation, " ++
    "from salloc, srun or sbatch, and leave SLURM_JOB_ID as Slurm sets it";
const user_fix = "eb-local puts your user name, as id -un prints it, for %u in storage.node_local_mount, {s} [{s}]; " ++
    "run eb-local as a user that has one";
const pattern_fix = "Set it in the site file to one file name of letters, digits, '.', '_', '-', " ++
    "%u (the user) and %j (the job id), with %j in it";
const link_fix = "A link could lead a build onto another job's or shared storage, so none is followed; ";
const owner_fix = "storage.node_local_mount, {s} [{s}], names your job's own mount below storage.node_local_root, {s} [{s}], " ++
    "with %u for your user name and %j for the job id; set them in the site file to where Slurm mounts your job's node-local disk";
const mountinfo_fix = "eb-local reads the mount table to check that the job's mount is node-local; run it where /proc is mounted";
const fstype_fix = "A build's workspace must be on node-local disk, not shared or memory-backed storage; " ++
    "storage.node_local_fstype, {s} [{s}], names the nodes' file system: set it in the site file if their disks use another, " ++
    "or build in an allocation that has a node-local disk";
const own_mount_fix = "Each job's workspace must be a mount made for the job, which goes with it; " ++ where_fix;
const rw_fix = "A build writes its workspace there; build in an allocation whose node-local disk is writable, and tell the site";

fn whereArgs(nl: NodeLocal) struct { []const u8, []const u8, []const u8, []const u8 } {
    return .{ nl.root, nl.root_from, nl.mount, nl.mount_from };
}

/// A storage.node_local_mount: one file name of letters, digits, '.', '_',
/// '-', %u (the user) and %j (the job id). It must hold %j, so that each
/// allocation has a mount of its own.
pub fn validMountPattern(p: []const u8) bool {
    if (p.len == 0 or p.len > 255 or std.mem.indexOf(u8, p, "%j") == null) return false;
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        const c = p[i];
        if (c == '%') {
            if (i + 1 == p.len or (p[i + 1] != 'u' and p[i + 1] != 'j')) return false;
            i += 1;
        } else if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    }
    return true;
}

fn mountName(a: Allocator, pattern: []const u8, user: []const u8, job_id: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '%' and i + 1 < pattern.len) {
            const with: ?[]const u8 = switch (pattern[i + 1]) {
                'u' => user,
                'j' => job_id,
                else => null,
            };
            if (with) |w| {
                try out.appendSlice(a, w);
                i += 1;
                continue;
            }
        }
        try out.append(a, pattern[i]);
    }
    return out.toOwnedSlice(a);
}

/// The allocation's node-local mount: <root>/<mount>, the mount name with
/// the user and the job id filled in, an owned, writable, canonical
/// directory that is its own mount of `nl.fstype`.
pub fn jobRoot(
    a: Allocator,
    nl: NodeLocal,
    job_id: []const u8,
    user: []const u8,
    mountinfo: []const u8,
    uid: linux.uid_t,
    r: *Refusal,
) Error!JobRoot {
    const job_ok = job_id.len > 0 and job_id[0] != '0' and for (job_id) |c| {
        if (!std.ascii.isDigit(c)) break false;
    } else true;
    if (!job_ok) return refuse(a, r, "SLURM_JOB_ID={s} is not a Slurm job id", .{job_id}, job_fix, .{});
    if (user.len == 0 or std.mem.indexOfAny(u8, user, "/\x00") != null or std.mem.eql(u8, user, "..") or std.mem.eql(u8, user, "."))
        return refuse(a, r, "the user name \"{s}\" cannot be part of a path", .{user}, user_fix, .{ nl.mount, nl.mount_from });
    if (!validMountPattern(nl.mount))
        return refuse(a, r, "storage.node_local_mount, {s} [{s}], is not a mount name", .{ nl.mount, nl.mount_from }, pattern_fix, .{});
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ nl.root, try mountName(a, nl.mount, user, job_id) });
    const st = fsx.statAt(fsx.cwd, path, false) catch |e| return switch (e) {
        error.NotFound => refuse(a, r, "the node-local mount {s} does not exist", .{path}, where_fix, whereArgs(nl)),
        else => refuse(a, r, "the node-local mount {s} cannot be read ({s})", .{ path, describeError(e) }, where_fix, whereArgs(nl)),
    };
    if (st.isLink()) return refuse(a, r, "the node-local mount {s} is a symbolic link", .{path}, link_fix ++
        "build in an allocation whose node-local mount is a directory of its own", .{});
    if (!st.isDir()) return refuse(a, r, "the node-local mount {s} is not a directory", .{path}, where_fix, whereArgs(nl));
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, path) catch return refuse(a, r, "the node-local mount {s} is too long a path", .{path}, where_fix, whereArgs(nl));
    if (linux.errno(linux.faccessat(linux.AT.FDCWD, zp.ptr, linux.W_OK | linux.X_OK, 0)) != .SUCCESS)
        return refuse(a, r, "the node-local mount {s} is not writable by you", .{path}, where_fix, whereArgs(nl));
    var buf: [sys.path_max]u8 = undefined;
    const real = fsx.realpath(fsx.cwd, path, &buf) catch |e|
        return refuse(a, r, "the node-local mount {s} cannot be resolved ({s})", .{ path, describeError(e) }, where_fix, whereArgs(nl));
    if (!std.mem.eql(u8, real, path)) {
        var root_buf: [sys.path_max]u8 = undefined;
        const real_root = fsx.realpath(fsx.cwd, nl.root, &root_buf) catch nl.root;
        return refuse(a, r, "the node-local mount {s} is reached through a symbolic link, as {s}", .{ path, real }, link_fix ++
            "set storage.node_local_root, {s} [{s}], in the site file to the directory itself, {s}", .{ nl.root, nl.root_from, real_root });
    }
    if (st.uid != uid)
        return refuse(a, r, "the node-local mount {s} belongs to uid {d}, not to you (uid {d})", .{ path, st.uid, uid }, owner_fix, .{ nl.mount, nl.mount_from, nl.root, nl.root_from });
    const pinned = sys.openat(fsx.cwd, path, .{
        .PATH = true,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |e|
        return refuse(a, r, "the node-local mount {s} cannot be opened ({s})", .{ path, describeError(e) }, where_fix, whereArgs(nl));
    defer sys.close(pinned);
    const live = fsx.fstat(pinned) catch |e|
        return refuse(a, r, "the node-local mount {s} cannot be read ({s})", .{ path, describeError(e) }, where_fix, whereArgs(nl));
    if (live.dev != st.dev or live.ino != st.ino or live.uid != uid)
        return refuse(a, r, "the node-local mount {s} changed while it was checked", .{path}, where_fix, whereArgs(nl));
    if ((live.dev >> 32) == 7)
        return refuse(a, r, "the node-local mount {s} is a loop device, not a node disk", .{path}, fstype_fix, .{ nl.fstype, nl.fstype_from });
    if (fsx.fstatfs(pinned)) |sfs| {
        if (sfs.fs_type == 0x187)
            return refuse(a, r, "the node-local mount {s} is an automounter stub", .{path}, where_fix, whereArgs(nl));
        if (sfs.flags & 1 != 0)
            return refuse(a, r, "the node-local mount {s} is mounted read-only", .{path}, rw_fix, .{});
    } else |_| {}
    const m = (try mountOf(a, mountinfo, path)) orelse
        return refuse(a, r, "no mount in /proc/self/mountinfo holds the node-local mount {s}", .{path}, mountinfo_fix, .{});
    if (!std.mem.eql(u8, m.fstype, nl.fstype))
        return refuse(a, r, "the node-local mount {s} is on {s}, not {s}", .{ path, m.fstype, nl.fstype }, fstype_fix, .{ nl.fstype, nl.fstype_from });
    if (!std.mem.eql(u8, m.target, path))
        return refuse(a, r, "the node-local mount {s} is not a mount of its own but part of {s}", .{ path, m.target }, own_mount_fix, whereArgs(nl));
    var opts = std.mem.tokenizeScalar(u8, m.options, ',');
    while (opts.next()) |o| {
        if (std.mem.eql(u8, o, "rw")) return .{ .path = path };
    }
    return refuse(a, r, "the node-local mount {s} is not mounted read-write ({s})", .{ path, m.options }, rw_fix, .{});
}

/// A workspace eb-local made: a real directory of the caller named
/// eb-local.XXXXXXXX directly in the job mount.
pub fn ownWorkspace(job_root: []const u8, path: []const u8, uid: linux.uid_t) bool {
    if (!std.mem.startsWith(u8, path, job_root) or path.len != job_root.len + 1 + "eb-local.".len + 8) return false;
    const name = path[job_root.len + 1 ..];
    if (path[job_root.len] != '/' or !std.mem.startsWith(u8, name, "eb-local.")) return false;
    for (name["eb-local.".len..]) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    const root_st = fsx.statAt(fsx.cwd, job_root, false) catch return false;
    const st = fsx.statAt(fsx.cwd, path, false) catch return false;
    if (!st.isDir() or st.uid != uid or st.mount_root) return false;
    return st.sameMount(root_st);
}

/// Remove `path` and everything under it that is on `dev`. A mount point,
/// whose device or `STATX_MNT_ID` differs (including same-device bind mounts),
/// is left in place, as `rm --one-file-system` does.
/// Symbolic links are removed, not followed.
pub fn removeTreeDevice(a: Allocator, path: []const u8, dev: u64) (fsx.Error || Allocator.Error)!void {
    const st = try fsx.statAt(fsx.cwd, path, false);
    if (st.dev != dev) return;
    if (st.mount_root) return error.Busy;
    try removeOnMount(a, fsx.cwd, path, st, true);
}

/// Remove `path` and everything under it on its own file system, as
/// `removeTreeDevice` does for the device and mount `path` is on.
pub fn removeTree(a: Allocator, path: []const u8) (fsx.Error || Allocator.Error)!void {
    const st = try fsx.statAt(fsx.cwd, path, false);
    if (st.mount_root) return error.Busy;
    try removeOnMount(a, fsx.cwd, path, st, true);
}

fn removeOnMount(a: Allocator, dir: sys.fd_t, name: []const u8, root_st: fsx.Stat, is_root: bool) (fsx.Error || Allocator.Error)!void {
    const st = try fsx.statAt(dir, name, false);
    if (!st.sameMount(root_st)) return;
    if (!is_root and st.mount_root) return;
    if (!st.isDir()) {
        try sys.unlinkat(dir, name, 0);
        return;
    }
    var dir_buf: [dent_buf_len]u8 align(8) = undefined;
    var batch = common.uring.BatchStat.initForProfile(common.fsprofile.probeFd(a, dir) catch common.fsprofile.defaultsFor(.unknown));
    defer batch.deinit();
    try removeDirOnMount(a, dir, name, st, root_st, is_root, &batch, &dir_buf);
}

fn removeDirOnMount(
    a: Allocator,
    dir: sys.fd_t,
    name: []const u8,
    st: fsx.Stat,
    root_st: fsx.Stat,
    is_root: bool,
    batch: *common.uring.BatchStat,
    dir_buf: []align(8) u8,
) (fsx.Error || Allocator.Error)!void {
    const fd = fsx.openDir(dir, name, false) catch |e| blk: {
        if (e == error.AccessDenied and st.uid == linux.getuid()) {
            fsx.chmodNoFollow(dir, name, @intCast((st.mode & 0o7777) | 0o700)) catch {};
            break :blk try fsx.openDir(dir, name, false);
        }
        return e;
    };
    const fd_st = fsx.fstat(fd) catch |e| {
        sys.close(fd);
        return e;
    };
    if (!fd_st.sameMount(root_st) or (!is_root and fd_st.mount_root)) {
        sys.close(fd);
        return;
    }
    if (fd_st.uid == linux.getuid() and (fd_st.mode & 0o700) != 0o700) {
        sys.fchmod(fd, @intCast((fd_st.mode & 0o7777) | 0o700)) catch {};
    }
    {
        defer sys.close(fd);
        var dents: std.ArrayList(Dent) = .empty;
        defer {
            for (dents.items) |d| a.free(d.name);
            dents.deinit(a);
        }
        // Drain the iterator before any recursive call: one buffer is shared
        // for the whole walk.
        {
            var it = fsx.DirIter.initBorrowed(fd, dir_buf);
            while (try it.next()) |e| {
                try dents.append(a, .{ .name = try a.dupe(u8, e.name), .ino = e.ino });
            }
        }
        if (dents.items.len > 0) {
            std.mem.sort(Dent, dents.items, {}, lessIno);
            const name_slices = try a.alloc([]const u8, dents.items.len);
            defer a.free(name_slices);
            for (dents.items, name_slices) |d, *slot| slot.* = d.name;
            const stats = try a.alloc(common.uring.StatOutcome, dents.items.len);
            defer a.free(stats);
            try batch.statxAllWithFlags(a, fd, name_slices, stat_walk_flags, fsx.meta_statx_mask, stats);

            var files: std.ArrayList([]const u8) = .empty;
            defer files.deinit(a);
            const DirChild = struct { name: []const u8, st: fsx.Stat };
            var dirs: std.ArrayList(DirChild) = .empty;
            defer dirs.deinit(a);
            for (dents.items, stats) |dent, outcome| {
                const child_st = switch (outcome) {
                    .ok => |cst| cst,
                    .err => |err| switch (err) {
                        error.NotFound => continue,
                        else => return err,
                    },
                };
                if (!child_st.sameMount(root_st) or child_st.mount_root) continue;
                if (child_st.isDir()) {
                    try dirs.append(a, .{ .name = dent.name, .st = child_st });
                } else {
                    try files.append(a, dent.name);
                }
            }
            if (files.items.len > 0) try unlinkFiles(a, fd, fd_st, files.items, batch);
            for (dirs.items) |child| {
                try removeDirOnMount(a, fd, child.name, child.st, root_st, false, batch, dir_buf);
            }
        }
    }
    sys.unlinkat(dir, name, linux.AT.REMOVEDIR) catch |err| switch (err) {
        error.NotEmpty, error.Busy => {
            try detachNestedMounts(dir, name, root_st);
            try sys.unlinkat(dir, name, linux.AT.REMOVEDIR);
        },
        else => return err,
    };
}

/// Unmount child mount roots left behind by the one-file-system walk, then
/// remove those directories. `umount2` is aimed at the child fd only.
fn detachNestedMounts(dir: sys.fd_t, name: []const u8, root_st: fsx.Stat) (fsx.Error || Allocator.Error)!void {
    const fd = try fsx.openDir(dir, name, false);
    defer sys.close(fd);
    var buf: [8192]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &buf);
    while (try it.next()) |e| {
        var name_buf: [256]u8 = undefined;
        if (e.name.len == 0 or e.name.len > name_buf.len) continue;
        @memcpy(name_buf[0..e.name.len], e.name);
        const child_name = name_buf[0..e.name.len];
        const st = fsx.statAt(fd, child_name, false) catch continue;
        if (!st.mount_root or st.sameMount(root_st)) continue;
        const child = fsx.openDir(fd, child_name, false) catch continue;
        var proc_buf: [64]u8 = undefined;
        if (std.fmt.bufPrint(&proc_buf, "/proc/self/fd/{d}\x00", .{child})) |proc_path| {
            _ = linux.umount2(@ptrCast(proc_path.ptr), 2);
        } else |_| {}
        sys.close(child);
        sys.unlinkat(fd, child_name, linux.AT.REMOVEDIR) catch {};
    }
}

/// Batched `unlinkat` of non-directory children. `NotFound` is a race with a
/// name that vanished after `statx`. `AccessDenied` widens the directory once
/// and retries those names, matching the chmod-on-EACCES open path.
fn unlinkFiles(
    a: Allocator,
    fd: sys.fd_t,
    fd_st: fsx.Stat,
    names: []const []const u8,
    batch: *common.uring.BatchStat,
) (fsx.Error || Allocator.Error)!void {
    const outcomes = try a.alloc(common.uring.UnlinkOutcome, names.len);
    defer a.free(outcomes);
    try batch.unlinkAtAll(a, fd, names, 0, outcomes);
    for (outcomes) |outcome| switch (outcome) {
        .ok => {},
        .err => |err| switch (err) {
            error.NotFound, error.AccessDenied => {},
            else => return err,
        },
    };
    var widened = false;
    for (names, outcomes) |child_name, outcome| {
        switch (outcome) {
            .ok => {},
            .err => |err| switch (err) {
                error.NotFound => {},
                error.AccessDenied => {
                    if (!widened) {
                        sys.fchmod(fd, @intCast((fd_st.mode & 0o7777) | 0o700)) catch {};
                        widened = true;
                    }
                    sys.unlinkat(fd, child_name, 0) catch |e2| switch (e2) {
                        error.NotFound => {},
                        else => return e2,
                    };
                },
                else => unreachable,
            },
        }
    }
}

/// A new eb-local.XXXXXXXX directory, mode 0700, in `job_root`.
pub fn makeWorkspace(a: Allocator, job_root: []const u8) (fsx.Error || Allocator.Error)![]const u8 {
    return makeNamedWorkspace(a, job_root, "eb-local.");
}

fn makeNamedWorkspace(a: Allocator, job_root: []const u8, prefix_name: []const u8) (fsx.Error || Allocator.Error)![]const u8 {
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        var raw: [8]u8 = undefined;
        if (linux.getrandom(&raw, raw.len, 0) != raw.len) return error.Unexpected;
        var name: [8]u8 = undefined;
        for (raw, 0..) |b, i| name[i] = alphabet[b % alphabet.len];
        const path = try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ job_root, prefix_name, name });
        var zb: [sys.path_max:0]u8 = undefined;
        const zp = try sys.z(&zb, path);
        // mkdir applies the process umask. With umask 0777 the directory
        // would be mode 000 and could not be opened to correct it, so the
        // umask is cleared for this one call. eb-local is one thread.
        const previous: linux.mode_t = @intCast(linux.syscall1(.umask, 0));
        const rc = linux.mkdirat(linux.AT.FDCWD, zp.ptr, 0o700);
        _ = linux.syscall1(.umask, previous);
        if (sys.result(rc)) |made| {
            if (made != null) return path;
        } else |e| if (e != error.Exists) return e;
    }
    return error.Exists;
}

/// A newly created workspace directory and its held `.eb-local.lock` descriptor.
pub const LockedWorkspace = struct {
    path: []const u8,
    lock: ?sys.fd_t,
};

/// Create a workspace directory in `job_root` whose `.eb-local.lock` and
/// subdirectories exist and are locked before `eb-local.XXXXXXXX` becomes
/// visible to `clean --workspaces`.
pub fn makeLockedWorkspace(a: Allocator, job_root: []const u8, subdirs: []const []const u8) (fsx.Error || Allocator.Error)!LockedWorkspace {
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        const staging = try makeNamedWorkspace(a, job_root, ".eb-local-init.");
        const suffix = staging[job_root.len + 1 + ".eb-local-init.".len ..];
        const final_path = try std.fmt.allocPrint(a, "{s}/eb-local.{s}", .{ job_root, suffix });
        if (fsx.statAt(fsx.cwd, final_path, false)) |_| {
            try removeTree(a, staging);
            continue;
        } else |err| if (err != error.NotFound) {
            try removeTree(a, staging);
            return err;
        }
        var lock: ?sys.fd_t = null;
        errdefer {
            releaseLockAfterError(&lock);
            removeTree(a, staging) catch {};
        }
        const lock_path = try std.fmt.allocPrint(a, "{s}/.eb-local.lock", .{staging});
        lock = acquireOptionalLock(lock_path);
        if (lock == null) {
            sys.last_errno = .BUSY;
            return error.Busy;
        }
        const stage = try fsx.openDir(fsx.cwd, staging, false);
        defer sys.close(stage);
        for (subdirs) |sub| {
            if (!subdirNameOk(sub)) return error.InvalidArgument;
            try mkdirNoFollow(stage, sub);
        }
        sys.renameat(fsx.cwd, staging, fsx.cwd, final_path) catch |err| switch (err) {
            error.Exists, error.NotEmpty => {
                releaseLockAfterError(&lock);
                try removeTree(a, staging);
                continue;
            },
            else => return err,
        };
        return .{ .path = final_path, .lock = lock };
    }
    return error.Exists;
}

test "makeLockedWorkspace locks workspace before publishing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-ws-stage-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    var locked_ws = try makeLockedWorkspace(a, root, &.{ "build", "tmp" });
    defer {
        releaseLock(&locked_ws.lock) catch unreachable;
        removeTree(a, locked_ws.path) catch {};
    }
    try testing.expect(!tryLockFree(try std.fmt.allocPrint(a, "{s}/.eb-local.lock", .{locked_ws.path})));
}

/// Capacity available to an unprivileged caller.
pub const Capacity = struct {
    bytes: u64,
    /// Free inodes; meaningful only while `inodes_counted` is true.
    inodes: u64,
    /// False for a file system with no inode table to run out of. btrfs
    /// allocates inodes on demand and statfs reports zero total and zero
    /// free there, which is not a full file system.
    inodes_counted: bool = true,

    /// Whether nothing more can be written: no free bytes, or no free
    /// inodes on a file system that counts them.
    pub fn exhausted(self: Capacity) bool {
        return self.bytes == 0 or (self.inodes_counted and self.inodes == 0);
    }
};

test "a file system that does not count inodes is not full at zero free inodes" {
    try testing.expect((Capacity{ .bytes = 0, .inodes = 10 }).exhausted());
    try testing.expect((Capacity{ .bytes = 4096, .inodes = 0 }).exhausted());
    try testing.expect(!(Capacity{ .bytes = 4096, .inodes = 0, .inodes_counted = false }).exhausted());
    try testing.expect((Capacity{ .bytes = 0, .inodes = 0, .inodes_counted = false }).exhausted());
    try testing.expect(!(Capacity{ .bytes = 4096, .inodes = 1 }).exhausted());
}

const StatFs = fsx.StatFs;

/// Free bytes and inodes from one `statfs` result.
/// Available blocks are a signed long. A used-up quota is negative, and
/// those blocks count as no free bytes. An unsigned read would report
/// those blocks as free space, and the build would start.
fn capacityOf(stat: StatFs) Capacity {
    const avail: i64 = @bitCast(stat.blocks_available);
    const bytes: u64 = if (avail < 0) 0 else blk: {
        const size: u64 = @intCast(if (stat.fragment_size > 0) stat.fragment_size else stat.block_size);
        break :blk std.math.mul(u64, stat.blocks_available, size) catch std.math.maxInt(u64);
    };
    return .{
        .bytes = bytes,
        .inodes = stat.files_free,
        .inodes_counted = stat.files != 0,
    };
}

test "a negative available-block count is no free space" {
    var stat = StatFs{
        .fs_type = 0,
        .block_size = 4096,
        .blocks = 100,
        .blocks_free = 10,
        .blocks_available = 0,
        .files = 8,
        .files_free = 3,
        .fsid = .{ 1, 2 },
        .name_max = 255,
        .fragment_size = 4096,
        .flags = 0,
        .spare = .{ 0, 0, 0, 0 },
    };
    stat.blocks_available = @bitCast(@as(i64, -1));
    const full = capacityOf(stat);
    try testing.expectEqual(@as(u64, 0), full.bytes);
    try testing.expect(full.exhausted());
    stat.blocks_available = @bitCast(@as(i64, -100));
    const quota = capacityOf(stat);
    try testing.expectEqual(@as(u64, 0), quota.bytes);
    try testing.expect(quota.exhausted());
    stat.blocks_available = 4;
    const open = capacityOf(stat);
    try testing.expectEqual(@as(u64, 4 * 4096), open.bytes);
    try testing.expect(!open.exhausted());
}

test "a negative available-block count is no free bytes for every signed pattern" {
    var stat = StatFs{
        .fs_type = 0,
        .block_size = 512,
        .blocks = 1000,
        .blocks_free = 40,
        .blocks_available = 0,
        .files = 10,
        .files_free = 9,
        .fsid = .{ 3, 4 },
        .name_max = 255,
        .fragment_size = 4096,
        .flags = 0,
        .spare = .{ 0, 0, 0, 0 },
    };
    const negative = [_]i64{ -2, -100, std.math.minInt(i64), @as(i64, @bitCast(@as(u64, 1) << 63)) };
    for (negative) |count| {
        stat.blocks_available = @bitCast(count);
        const got = capacityOf(stat);
        try testing.expectEqual(@as(u64, 0), got.bytes);
        try testing.expect(got.exhausted());
        try testing.expectEqual(@as(u64, 9), got.inodes);
        try testing.expect(got.inodes_counted);
    }
    stat.blocks_available = 3;
    stat.fragment_size = 0;
    const by_block = capacityOf(stat);
    try testing.expectEqual(@as(u64, 3 * 512), by_block.bytes);
    try testing.expect(!by_block.exhausted());
}

/// Free bytes and inodes on the file system containing `path`.
pub fn capacity(path: []const u8) sys.Error!Capacity {
    return capacityOf(try fsx.statfs(path));
}

/// Whether a mount option is present as one whole comma-separated word.
pub fn hasMountOption(options: []const u8, wanted: []const u8) bool {
    var words = std.mem.splitScalar(u8, options, ',');
    while (words.next()) |word| if (std.mem.eql(u8, word, wanted)) return true;
    return false;
}

/// Operational storage class for a workspace. Configured shared roots,
/// network/parallel file systems (GPFS, Lustre, BeeGFS, CephFS, WekaFS, NFS,
/// CIFS/SMB, CVMFS, SSHFS, GlusterFS, VirtioFS, 9p, AFS), and desktop virtual
/// FUSE mounts (GVFS) are classified as `"shared"` so they are never treated
/// as node-local scratch disks.
pub fn workspaceClass(path: []const u8, fstype: []const u8, shared_roots: []const []const u8) []const u8 {
    for (shared_roots) |root| if (under(path, root)) return "shared";
    const kind = common.fsprofile.classifyMount(fstype, "", path);
    const prof = common.fsprofile.defaultsFor(kind);
    return if (prof.isShared() or prof.locality == .virtual_desktop_fuse) "shared" else "node-local";
}

test "workspaceClass classifies parallel, network, CVMFS, and GVFS mounts as shared" {
    try testing.expectEqualStrings("shared", workspaceClass("/scratch/u", "gpfs", &.{}));
    try testing.expectEqualStrings("shared", workspaceClass("/lustre/u", "lustre", &.{}));
    try testing.expectEqualStrings("shared", workspaceClass("/mnt/weka", "fuse.wekafs", &.{}));
    try testing.expectEqualStrings("shared", workspaceClass("/mnt/ceph", "fuse.ceph", &.{}));
    try testing.expectEqualStrings("shared", workspaceClass("/cvmfs/software.eessi.io", "fuse.cvmfs", &.{}));
    try testing.expectEqualStrings("shared", workspaceClass("/run/user/1000/gvfs/sftp:host=x", "fuse.gvfsd-fuse", &.{}));
    try testing.expectEqualStrings("shared", workspaceClass("/mnt/vm", "virtiofs", &.{}));
    try testing.expectEqualStrings("shared", workspaceClass("/mnt/smb", "smb2", &.{}));
    try testing.expectEqualStrings("node-local", workspaceClass("/local/u.42", "xfs", &.{}));
    try testing.expectEqualStrings("node-local", workspaceClass("/tmp/work", "ext4", &.{}));
    try testing.expectEqualStrings("shared", workspaceClass("/shared/work", "xfs", &.{"/shared"}));
}

/// Result of creating, writing, renaming, executing and removing one probe.
pub const WorkspaceProbe = struct {
    created: bool = false,
    written: bool = false,
    renamed: bool = false,
    executed: bool = false,
    removed: bool = false,
};

fn doctorProbeName(a: Allocator, token: u64) Allocator.Error![]u8 {
    return std.fmt.allocPrint(a, ".eb-local-doctor-{x:0>16}.probe", .{token});
}

test "a doctor workspace probe name keeps sixteen hex digits" {
    const a = std.testing.allocator;
    const zero = try doctorProbeName(a, 0);
    defer a.free(zero);
    try std.testing.expectEqualStrings(".eb-local-doctor-0000000000000000.probe", zero);
    const small = try doctorProbeName(a, 0xab);
    defer a.free(small);
    try std.testing.expectEqualStrings(".eb-local-doctor-00000000000000ab.probe", small);
    const full = try doctorProbeName(a, 0xffffffffffffffff);
    defer a.free(full);
    try std.testing.expectEqualStrings(".eb-local-doctor-ffffffffffffffff.probe", full);
    try std.testing.expectEqual(zero.len, small.len);
    try std.testing.expectEqual(zero.len, full.len);
}

/// Exercise the file operations a build workspace needs. `execute_result` is
/// a test seam; null executes the renamed probe.
pub fn probeWorkspace(
    io: std.Io,
    a: Allocator,
    path: []const u8,
    execute_result: ?bool,
) (fsx.Error || sys.Error || common.proc.Error || Allocator.Error)!WorkspaceProbe {
    _ = io;
    const dir = try fsx.openDir(fsx.cwd, path, false);
    defer sys.close(dir);
    var random: [8]u8 = undefined;
    if (linux.getrandom(&random, random.len, 0) != random.len) return error.Unexpected;
    const first = try doctorProbeName(a, std.mem.readInt(u64, &random, .little));
    const renamed = try std.fmt.allocPrint(a, "{s}.run", .{first});
    var real_buf: [sys.path_max]u8 = undefined;
    const real_dir = if (std.fs.path.isAbsolute(path)) path else try fsx.realpath(fsx.cwd, path, &real_buf);
    const absolute = try std.fs.path.join(a, &.{ real_dir, renamed });
    var result: WorkspaceProbe = .{};
    const fd = try sys.openat(dir, first, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o700);
    result.created = true;
    var current = first;
    defer sys.unlinkat(dir, current, 0) catch {};
    sys.writeAll(fd, "#!/bin/sh\nexit 0\n") catch |err| {
        sys.close(fd);
        return err;
    };
    try closeWritten(fd);
    result.written = true;
    try sys.renameat(dir, first, dir, renamed);
    current = renamed;
    result.renamed = true;
    result.executed = execute_result orelse blk: {
        // Fast-path: check kernel mount flags via fstatfs(2) ST_NOEXEC
        // before spawning any child process.
        if (fsx.fstatfs(dir)) |sfs| {
            const flags: u64 = @bitCast(sfs.flags);
            if ((flags & common.fsprofile.ST.noexec) != 0) break :blk false;
        } else |_| {}
        const empty_env: common.proc.Envp = &[_:null]?[*:0]const u8{};
        const ran = common.proc.run(a, absolute, &.{absolute}, empty_env, .{
            .stdout_limit = 4096,
            .stderr_limit = 4096,
            .timeout_ms = 30_000,
            .exec_error = true,
        }) catch |err| switch (err) {
            error.AccessDenied => break :blk false,
            else => return err,
        };
        defer ran.deinit(a);
        break :blk ran.term.code() == 0;
    };
    try sys.unlinkat(dir, renamed, 0);
    result.removed = true;
    return result;
}

/// Default milliseconds to wait on a contended `flock` lock.
pub const default_lock_timeout_ms: u32 = 300_000;

/// Outcome of acquiring a bounded exclusive lock.
pub const LockResult = union(enum) {
    held: sys.fd_t,
    unlocked,
    failed,
};

/// Outcome of acquiring a bounded exclusive lock with signal cancellation.
pub const CancelLockResult = union(enum) {
    held: sys.fd_t,
    unlocked,
    canceled,
    failed,
};

/// `flock` lock mode: shared for target-scoped prefix coordination, exclusive
/// for prefix-wide operations and per-target serialization.
pub const LockMode = enum {
    exclusive,
    shared,
};

/// Build lock scope selected by `EB_LOCAL_LOCK_SCOPE`: `target` (default)
/// serializes builds per EESSI target under `.eb-local/locks/` while holding
/// a shared lock on `.eb-local/.lock`; `prefix` forces a single exclusive lock
/// on `.eb-local/.lock`.
pub const LockScope = enum {
    target,
    prefix,
};

const lock_signals = [_]linux.SIG{ .INT, .TERM, .HUP, .QUIT };
var lock_canceled = std.atomic.Value(bool).init(false);
var lock_signal = std.atomic.Value(u32).init(0);

fn onLockSignal(sig: linux.SIG, _: *const linux.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    _ = lock_signal.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
    lock_canceled.store(true, .seq_cst);
}

/// Captures non-ignored termination signals while waiting on a contended lock
/// so `acquireBoundedLockCancel` aborts immediately and the caller can clean up.
pub const LockCancel = struct {
    old: [lock_signals.len]linux.Sigaction,

    /// Install cancellation handlers for non-ignored termination signals.
    pub fn hold() LockCancel {
        var lc: LockCancel = .{ .old = undefined };
        var during = linux.sigemptyset();
        for (lock_signals) |sig| linux.sigaddset(&during, sig);
        const act: linux.Sigaction = .{
            .handler = .{ .sigaction = onLockSignal },
            .mask = during,
            .flags = linux.SA.SIGINFO,
        };
        lock_signal.store(0, .seq_cst);
        lock_canceled.store(false, .seq_cst);
        for (lock_signals, 0..) |sig, i| {
            _ = linux.sigaction(sig, null, &lc.old[i]);
            if (lc.old[i].handler.handler != linux.SIG.IGN) _ = linux.sigaction(sig, &act, null);
        }
        return lc;
    }

    /// Restore the signal actions that were in effect before `hold`.
    pub fn release(lc: *const LockCancel) void {
        for (lock_signals, 0..) |sig, i| _ = linux.sigaction(sig, &lc.old[i], null);
    }

    /// Return the first guarded signal received since `hold`, or `null`.
    pub fn received(_: *const LockCancel) ?linux.SIG {
        const v = lock_signal.load(.seq_cst);
        return if (v == 0) null else @fromBackingInt(@intCast(v));
    }

    /// Return the atomic cancellation flag observed by `lockExclusiveCancel`.
    pub fn flag(_: *const LockCancel) *const std.atomic.Value(bool) {
        return &lock_canceled;
    }
};

/// Resolve the lock wait timeout in milliseconds from `EB_LOCAL_LOCK_TIMEOUT_MS`.
pub fn lockTimeoutMs(env: ?*const std.process.Environ.Map, err_msg: *[]const u8) ?u32 {
    const map = env orelse return default_lock_timeout_ms;
    const raw = map.get("EB_LOCAL_LOCK_TIMEOUT_MS") orelse return default_lock_timeout_ms;
    if (raw.len == 0) return default_lock_timeout_ms;
    for (raw) |ch| if (!std.ascii.isDigit(ch)) {
        err_msg.* = "EB_LOCAL_LOCK_TIMEOUT_MS must be a positive integer of milliseconds";
        return null;
    };
    const ms = std.fmt.parseInt(u32, raw, 10) catch {
        err_msg.* = "EB_LOCAL_LOCK_TIMEOUT_MS must be a positive integer of milliseconds";
        return null;
    };
    if (ms == 0) {
        err_msg.* = "EB_LOCAL_LOCK_TIMEOUT_MS must be a positive integer of milliseconds";
        return null;
    }
    return ms;
}

/// Resolve the lock scope from `EB_LOCAL_LOCK_SCOPE` (`target` or `prefix`).
/// Empty or unset defaults to `.target`.
pub fn lockScope(env: ?*const std.process.Environ.Map, err_msg: *[]const u8) ?LockScope {
    const map = env orelse return .target;
    const raw = map.get("EB_LOCAL_LOCK_SCOPE") orelse return .target;
    if (raw.len == 0 or std.mem.eql(u8, raw, "target")) return .target;
    if (std.mem.eql(u8, raw, "prefix")) return .prefix;
    err_msg.* = "EB_LOCAL_LOCK_SCOPE must be 'target' or 'prefix'";
    return null;
}

fn validTargetPath(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, "/");
    if (trimmed.len == 0) return null;
    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return null;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return null;
        for (seg) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-')
                return null;
        }
    }
    return trimmed;
}

/// Encode `(cpu_subdir, accel_target)` as an injective, path-safe lock
/// filename under `<prefix>/.eb-local/locks/`. Returns `null` when the CPU
/// target is unknown or malformed (or when a non-empty accelerator target is
/// malformed), so the caller falls back to the exclusive prefix lock.
pub fn targetLockKey(a: Allocator, cpu_subdir: ?[]const u8, accel_target: ?[]const u8) ?[]const u8 {
    const cpu = validTargetPath(cpu_subdir orelse return null) orelse return null;
    const accel: ?[]const u8 = if (accel_target) |raw| blk: {
        const trimmed = std.mem.trim(u8, raw, "/");
        if (trimmed.len == 0) break :blk null;
        break :blk validTargetPath(trimmed) orelse return null;
    } else null;

    const extra: usize = if (accel) |ac| 1 + ac.len else 0;
    const total = cpu.len + extra + ".lock".len;
    if (total > 240) return null;

    const out = a.alloc(u8, total) catch return null;
    var pos: usize = 0;
    for (cpu) |ch| {
        out[pos] = if (ch == '/') '+' else ch;
        pos += 1;
    }
    if (accel) |ac| {
        out[pos] = '@';
        pos += 1;
        for (ac) |ch| {
            out[pos] = if (ch == '/') '+' else ch;
            pos += 1;
        }
    }
    @memcpy(out[pos..][0..".lock".len], ".lock");
    return out;
}

/// Clear holder metadata written to an exclusively held lock descriptor before
/// releasing it so a later shared holder does not expose a stale PID.
pub fn clearLockHolder(fd: sys.fd_t) void {
    _ = linux.ftruncate(fd, 0);
}

fn lockNowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn flockSharedCancel(fd: sys.fd_t, timeout_ms: ?u64, cancel: ?*const std.atomic.Value(bool)) common.state.LockCancelError!void {
    const deadline: ?i64 = if (timeout_ms) |ms| lockNowMs() + @as(i64, @intCast(ms)) else null;
    if (deadline == null and cancel == null) {
        _ = try sys.call(linux.flock, .{ fd, @as(i32, std.posix.LOCK.SH) });
        return;
    }
    while (true) {
        if (cancel) |c| if (c.load(.seq_cst)) return error.Canceled;
        const rc = linux.flock(fd, std.posix.LOCK.SH | std.posix.LOCK.NB);
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            .AGAIN => {},
            else => {
                _ = sys.result(rc) catch |e| return e;
                return error.Unexpected;
            },
        }
        var sleep_ms: i64 = 20;
        if (deadline) |dl| {
            const left = dl - lockNowMs();
            if (left <= 0) return error.TimedOut;
            sleep_ms = @min(left, 20);
        }
        var ts: linux.timespec = .{ .sec = 0, .nsec = @intCast(sleep_ms * std.time.ns_per_ms) };
        _ = linux.nanosleep(&ts, null);
    }
}

fn flockModeCancel(fd: sys.fd_t, mode: LockMode, timeout_ms: ?u64, cancel: ?*const std.atomic.Value(bool)) common.state.LockCancelError!void {
    return switch (mode) {
        .exclusive => common.state.lockExclusiveCancel(fd, timeout_ms, cancel),
        .shared => flockSharedCancel(fd, timeout_ms, cancel),
    };
}

/// Set in `main` from `EB_LOCAL_TEST_FLOCK_ERRNO`, only in the test artifact,
/// so a test can emulate `ENOLCK` or `EOPNOTSUPP` from `flock`.
pub var test_flock_errno: ?linux.E = null;

/// True when this filesystem has no `flock`. `ENOLCK` is a full lock table,
/// not a missing feature: the caller must fail closed instead of continuing
/// unlocked. The `EB_LOCAL_TEST_FLOCK_ERRNO` seam still injects `ENOLCK` as
/// unlocked so the existing concurrency check can observe that path.
pub fn flockUnsupported(e: sys.Error) bool {
    if (sys.last_errno == .NOLCK) return false;
    return e == error.Unsupported or sys.last_errno == .OPNOTSUPP or sys.last_errno == .NOSYS;
}

/// Record best-effort holder identity (`pid`, `host`, optional `slurm_job_id`)
/// inside an already-locked file descriptor so contending jobs can report who
/// holds the lock. Errors are ignored so lock acquisition never fails on it.
pub fn writeLockHolder(fd: sys.fd_t, slurm_job_id: ?[]const u8) void {
    var u: linux.utsname = undefined;
    const host: []const u8 = if (linux.errno(linux.uname(&u)) == .SUCCESS)
        std.mem.sliceTo(&u.nodename, 0)
    else
        "";
    var buf: [256]u8 = undefined;
    const line: []const u8 = blk: {
        if (slurm_job_id) |jid| {
            if (jid.len > 0) {
                if (host.len > 0) {
                    break :blk std.fmt.bufPrint(&buf, "pid={d} host={s} slurm_job_id={s}\n", .{ linux.getpid(), host, jid }) catch return;
                }
                break :blk std.fmt.bufPrint(&buf, "pid={d} slurm_job_id={s}\n", .{ linux.getpid(), jid }) catch return;
            }
        }
        if (host.len > 0) {
            break :blk std.fmt.bufPrint(&buf, "pid={d} host={s}\n", .{ linux.getpid(), host }) catch return;
        }
        break :blk std.fmt.bufPrint(&buf, "pid={d}\n", .{linux.getpid()}) catch return;
    };
    _ = linux.ftruncate(fd, 0);
    _ = linux.pwrite(fd, line.ptr, line.len, 0);
}

/// Read the single-line printable ASCII holder identity stored in a lock file.
/// Returns an empty slice if unreadable, empty, or containing control bytes.
pub fn readLockHolder(fd: sys.fd_t, buf: []u8) []const u8 {
    if (buf.len == 0) return "";
    const cap = @min(buf.len, 160);
    const rc = linux.pread(fd, buf.ptr, cap, 0);
    if (linux.errno(rc) != .SUCCESS) return "";
    const n: usize = @intCast(rc);
    if (n == 0) return "";
    const first_line = std.mem.sliceTo(buf[0..n], '\n');
    const trimmed = std.mem.trim(u8, first_line, " \t\r");
    if (trimmed.len == 0) return "";
    for (trimmed) |ch| {
        if (ch < 0x20 or ch >= 0x7f) return "";
    }
    return trimmed;
}

/// Open `lock_path` without following symlinks and hold an exclusive lock
/// via `common.state.lockExclusive` with a bounded timeout. When `notify` is
/// true and another process holds the lock, prints one waiting line on
/// stderr before waiting. When `flock` is unsupported (`ENOTSUP`,
/// `EOPNOTSUPP`, `ENOSYS`), prints one warning on stderr when `notify` is
/// true and returns `.unlocked`. `ENOLCK` is a hard failure.
pub fn acquireBoundedLock(a: Allocator, lock_path: []const u8, timeout_ms: u32, notify: bool, err_msg: *[]const u8) LockResult {
    return switch (acquireBoundedLockCancel(a, lock_path, timeout_ms, notify, null, err_msg)) {
        .held => |fd| .{ .held = fd },
        .unlocked => .unlocked,
        .canceled => unreachable,
        .failed => .failed,
    };
}

/// Like `acquireBoundedLock`, also returning `.canceled` when `cancel` is set
/// while waiting on a contended lock via `common.state.lockExclusiveCancel`.
pub fn acquireBoundedLockCancel(
    a: Allocator,
    lock_path: []const u8,
    timeout_ms: u32,
    notify: bool,
    cancel: ?*const std.atomic.Value(bool),
    err_msg: *[]const u8,
) CancelLockResult {
    return acquireBoundedLockModeCancel(a, lock_path, .exclusive, timeout_ms, notify, cancel, err_msg);
}

/// Like `acquireBoundedLockCancel`, acquiring either an exclusive (`LOCK_EX`)
/// or shared (`LOCK_SH`) `flock` lock. Holder metadata is written only for
/// exclusive acquisitions so shared holders never race on file truncation.
pub fn acquireBoundedLockModeCancel(
    a: Allocator,
    lock_path: []const u8,
    mode: LockMode,
    timeout_ms: u32,
    notify: bool,
    cancel: ?*const std.atomic.Value(bool),
    err_msg: *[]const u8,
) CancelLockResult {
    if (cancel) |c| if (c.load(.seq_cst)) return .canceled;
    const raw_fd = sys.openat(fsx.cwd, lock_path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o600) catch |err| {
        err_msg.* = std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, sys.describe(err) }) catch "cannot lock file";
        return .failed;
    };
    const fd = sys.keepAboveStdio(raw_fd) catch |err| {
        sys.close(raw_fd);
        err_msg.* = std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, sys.describe(err) }) catch "cannot lock file";
        return .failed;
    };
    const st = fsx.fstat(fd) catch |err| {
        sys.close(fd);
        err_msg.* = std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, sys.describe(err) }) catch "cannot lock file";
        return .failed;
    };
    // A second name for the inode means the descriptor may be another file
    // of the caller, linked here by someone who can write the directory. The
    // chmod and the holder record below would then land on that file.
    if (!st.isReg() or st.uid != linux.geteuid() or st.nlink != 1) {
        sys.close(fd);
        err_msg.* = std.fmt.allocPrint(a, "cannot lock {s}: not a regular file owned by you with a single link", .{lock_path}) catch "cannot lock file";
        return .failed;
    }
    sys.fchmod(fd, 0o600) catch |err| {
        sys.close(fd);
        err_msg.* = std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, sys.describe(err) }) catch "cannot lock file";
        return .failed;
    };
    if (comptime build_options.test_ops) {
        if (test_flock_errno) |flock_errno| {
            if (notify) common.cli.err("eb-local: warning: cannot lock {s} ({s}); continuing unlocked\n", .{ lock_path, sys.describeErrno(flock_errno) });
            sys.close(fd);
            return .unlocked;
        }
    }
    if (cancel) |c| if (c.load(.seq_cst)) {
        sys.close(fd);
        return .canceled;
    };
    if (flockModeCancel(fd, mode, 0, null)) |_| {
        if (!lockNamesFd(fd, lock_path)) {
            sys.close(fd);
            err_msg.* = std.fmt.allocPrint(a, "cannot lock {s}: the lock file changed", .{lock_path}) catch "cannot lock file";
            return .failed;
        }
        if (mode == .exclusive) writeLockHolder(fd, null);
        return .{ .held = fd };
    } else |err| switch (err) {
        error.TimedOut => {
            if (cancel) |c| if (c.load(.seq_cst)) {
                sys.close(fd);
                return .canceled;
            };
            var holder_buf: [160]u8 = undefined;
            if (notify) {
                const holder = readLockHolder(fd, &holder_buf);
                if (holder.len > 0) {
                    common.cli.err("eb-local: waiting for lock {s}; another eb-local run holds it ({s})\n", .{ lock_path, holder });
                } else {
                    common.cli.err("eb-local: waiting for lock {s}; another eb-local run holds it\n", .{lock_path});
                }
            }
            flockModeCancel(fd, mode, timeout_ms, cancel) catch |wait_err| switch (wait_err) {
                error.Canceled => {
                    sys.close(fd);
                    return .canceled;
                },
                error.TimedOut => {
                    const holder = readLockHolder(fd, &holder_buf);
                    sys.close(fd);
                    if (holder.len > 0) {
                        err_msg.* = std.fmt.allocPrint(
                            a,
                            "timed out after {d} ms waiting for lock {s} (held by {s}); set EB_LOCAL_LOCK_TIMEOUT_MS to wait longer",
                            .{ timeout_ms, lock_path, holder },
                        ) catch "timed out waiting for lock";
                    } else {
                        err_msg.* = std.fmt.allocPrint(
                            a,
                            "timed out after {d} ms waiting for lock {s}; set EB_LOCAL_LOCK_TIMEOUT_MS to wait longer",
                            .{ timeout_ms, lock_path },
                        ) catch "timed out waiting for lock";
                    }
                    return .failed;
                },
                else => |se| {
                    if (flockUnsupported(se)) {
                        if (notify) common.cli.err("eb-local: warning: cannot lock {s} ({s}); continuing unlocked\n", .{ lock_path, sys.describe(se) });
                        sys.close(fd);
                        return .unlocked;
                    }
                    const msg = sys.describe(se);
                    sys.close(fd);
                    err_msg.* = std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, msg }) catch "cannot lock file";
                    return .failed;
                },
            };
            if (!lockNamesFd(fd, lock_path)) {
                sys.close(fd);
                err_msg.* = std.fmt.allocPrint(a, "cannot lock {s}: the lock file changed", .{lock_path}) catch "cannot lock file";
                return .failed;
            }
            if (mode == .exclusive) writeLockHolder(fd, null);
            return .{ .held = fd };
        },
        error.Canceled => unreachable,
        else => |se| {
            if (flockUnsupported(se)) {
                if (notify) common.cli.err("eb-local: warning: cannot lock {s} ({s}); continuing unlocked\n", .{ lock_path, sys.describe(se) });
                sys.close(fd);
                return .unlocked;
            }
            const msg = sys.describe(se);
            sys.close(fd);
            err_msg.* = std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, msg }) catch "cannot lock file";
            return .failed;
        },
    }
}

/// Acquire a non-blocking exclusive lock on `path` without printing errors,
/// returning null when it cannot be opened or locked.
pub fn acquireOptionalLock(path: []const u8) ?sys.fd_t {
    const raw_fd = sys.openat(fsx.cwd, path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o600) catch return null;
    const fd = sys.keepAboveStdio(raw_fd) catch {
        sys.close(raw_fd);
        return null;
    };
    const st = fsx.fstat(fd) catch {
        sys.close(fd);
        return null;
    };
    if (!st.isReg() or st.uid != linux.geteuid() or st.nlink != 1) {
        sys.close(fd);
        return null;
    }
    sys.fchmod(fd, 0o600) catch {
        sys.close(fd);
        return null;
    };
    common.state.lockExclusive(fd, 0) catch {
        sys.close(fd);
        return null;
    };
    if (!lockNamesFd(fd, path)) {
        sys.close(fd);
        return null;
    }
    return fd;
}

fn lockNamesFd(fd: sys.fd_t, path: []const u8) bool {
    const held = fsx.fstat(fd) catch return false;
    const named = fsx.statAt(fsx.cwd, path, false) catch return false;
    return held.isReg() and named.isReg() and held.dev == named.dev and held.ino == named.ino and held.nlink != 0;
}

fn subdirNameOk(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\\\x00") == null;
}

fn mkdirNoFollow(parent: sys.fd_t, name: []const u8) sys.Error!void {
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, name) catch return error.NameTooLong;
    const previous: linux.mode_t = @intCast(linux.syscall1(.umask, 0));
    const rc = linux.mkdirat(parent, zp.ptr, 0o700);
    _ = linux.syscall1(.umask, previous);
    if (sys.result(rc)) |_| {} else |e| if (e != error.Exists) return e;
    const st = try fsx.statAt(parent, name, false);
    if (!st.isDir() or st.isLink()) return error.NotDir;
}

/// Set in `main` from `EB_LOCAL_TEST_RELEASE_ERRNO`, only in the test
/// artifact, and by unit tests, so the `LOCK_UN` of every release fails
/// with that errno.
pub var test_release_errno: ?linux.E = null;

fn releaseFlock(fd: sys.fd_t, op: i32) usize {
    if (comptime build_options.test_ops or builtin.is_test) {
        if (test_release_errno) |e| return @bitCast(-@as(isize, @backingInt(e)));
    }
    return linux.flock(fd, op);
}

/// Release a lock descriptor returned by `acquireBoundedLock` or
/// `acquireOptionalLock`. The descriptor is closed whatever `LOCK_UN`
/// returns; a failed `LOCK_UN` is then returned, as Python's
/// `fcntl.flock` raises it, with `sys.last_errno` its errno.
pub fn releaseLock(lock: *?sys.fd_t) sys.Error!void {
    const fd = lock.* orelse return;
    lock.* = null;
    const released = sys.call(releaseFlock, .{ fd, @as(i32, std.posix.LOCK.UN) });
    const errno = sys.last_errno;
    sys.close(fd);
    _ = released catch |err| {
        sys.last_errno = errno;
        return err;
    };
}

/// `releaseLock` in cleanup after another failure. A failed release is
/// dropped and `sys.last_errno` is put back, so the earlier failure's
/// errno is the one its message describes.
pub fn releaseLockAfterError(lock: *?sys.fd_t) void {
    const kept = sys.last_errno;
    releaseLock(lock) catch {};
    sys.last_errno = kept;
}

/// Set in `main` from `EB_LOCAL_TEST_CLOSE_ERRNO`, only in the test
/// artifact, so each `closeWritten` after the first
/// `test_close_after` closes its descriptor and then fails with that
/// errno. `testErrno` refuses EINTR, which `closeWritten` counts as a
/// success.
pub var test_close_errno: ?linux.E = null;

/// Set in `main` from `EB_LOCAL_TEST_CLOSE_AFTER`: how many calls of
/// `closeWritten` succeed before `test_close_errno` applies.
pub var test_close_after: u32 = 0;

/// Set in `main` from `EB_LOCAL_TEST_CLOSE_COUNT`: how many calls of
/// `closeWritten` fail once `test_close_errno` applies; the calls after
/// them succeed. Null fails every one.
pub var test_close_count: ?u32 = null;

/// Set in `main` from `EB_LOCAL_TEST_FSYNC_ERRNO`, only in the test
/// artifact, so each `fsyncWritten` after the first `test_fsync_after`
/// fails with that errno without syncing. `testErrno` refuses EINTR,
/// which `fsyncWritten` would retry without end.
pub var test_fsync_errno: ?linux.E = null;

/// Set in `main` from `EB_LOCAL_TEST_FSYNC_AFTER`: how many calls of
/// `fsyncWritten` succeed before `test_fsync_errno` applies.
pub var test_fsync_after: u32 = 0;

/// Set in `main` from `EB_LOCAL_TEST_FSYNC_COUNT`: how many calls of
/// `fsyncWritten` fail once `test_fsync_errno` applies; the calls after
/// them succeed. Null fails every one.
pub var test_fsync_count: ?u32 = null;

/// Set in `main` from `EB_LOCAL_TEST_PREFIX_ERRNO`, only in the test
/// artifact. The prefix writability check fails with this errno.
pub var test_prefix_errno: ?linux.E = null;

/// Set in `main` from `EB_LOCAL_TEST_LOGS_ERRNO`. The logs-directory
/// writability check fails with this errno.
pub var test_logs_errno: ?linux.E = null;

/// Set in `main` from `EB_LOCAL_TEST_REDACT_ERRNO`. Replacing a log
/// during redaction fails with this errno.
pub var test_redact_errno: ?linux.E = null;

/// Set in `main` from `EB_LOCAL_TEST_WORKSPACE_ERRNO`. Creating a
/// directory inside a new workspace fails with this errno, and the
/// workspace is removed.
pub var test_workspace_errno: ?linux.E = null;

/// Set in `main` from `EB_LOCAL_TEST_WRITE_ERRNO`. The next durable
/// write fails with this errno. One write, then it is clear.
pub var test_write_errno: ?linux.E = null;

/// The next `EB_LOCAL_TEST_WRITE_ERRNO`, or null. A release build
/// cannot see it.
pub fn takeWriteErrno() ?linux.E {
    if (comptime !(build_options.test_ops or builtin.is_test)) return null;
    const e = test_write_errno orelse return null;
    test_write_errno = null;
    return e;
}

/// `e` as the `sys.Error` a failed write returns, with `last_errno` set
/// so the message names that errno.
pub fn injectedSysError(e: linux.E) sys.Error {
    sys.last_errno = e;
    return switch (e) {
        .NOSPC => error.NoSpace,
        .ROFS => error.ReadOnly,
        else => error.Unexpected,
    };
}

/// The errno a close or fsync hook names, as `EIO` for `.IO`. Null for a
/// name that is not an errno and for EINTR, which neither call reports.
pub fn testErrno(name: []const u8) ?linux.E {
    if (!std.mem.startsWith(u8, name, "E")) return null;
    const e = std.meta.stringToEnum(linux.E, name[1..]) orelse return null;
    return if (e == .INTR) null else e;
}

fn injected(errno: ?linux.E, after: *u32, count: *?u32) ?linux.E {
    const e = errno orelse return null;
    if (after.* > 0) {
        after.* -= 1;
        return null;
    }
    if (count.*) |*left| {
        if (left.* == 0) return null;
        left.* -= 1;
    }
    return e;
}

fn closeFd(fd: sys.fd_t) usize {
    const rc = linux.close(fd);
    if (comptime build_options.test_ops or builtin.is_test) {
        if (injected(test_close_errno, &test_close_after, &test_close_count)) |e| return @bitCast(-@as(isize, @backingInt(e)));
    }
    return rc;
}

fn fsyncFd(fd: sys.fd_t) usize {
    if (comptime build_options.test_ops or builtin.is_test) {
        if (injected(test_fsync_errno, &test_fsync_after, &test_fsync_count)) |e| return @bitCast(-@as(isize, @backingInt(e)));
    }
    return linux.fsync(fd);
}

/// Close a descriptor this process wrote a file through. A failed close
/// is returned, with `sys.last_errno` its errno, because NFS and some
/// quota setups report a lost write only there. Linux frees the
/// descriptor whatever close returns, so it is not closed again, and
/// EINTR is not an error.
pub fn closeWritten(fd: sys.fd_t) sys.Error!void {
    _ = try sys.result(closeFd(fd));
}

/// fsync(2) of a file this process wrote, or of the directory that names
/// it. A failure is returned, with `sys.last_errno` its errno.
pub fn fsyncWritten(fd: sys.fd_t) sys.Error!void {
    _ = try sys.call(fsyncFd, .{fd});
}

/// True when `path` is absent or an unlocked regular file this process can lock.
/// `ENOLCK` is not free: the lock table is full, so the name may still be held.
pub fn tryLockFree(path: []const u8) bool {
    const fd = sys.openat(fsx.cwd, path, .{
        .ACCMODE = .RDWR,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |e| switch (e) {
        error.NotFound => return true,
        else => return false,
    };
    var probe: ?sys.fd_t = fd;
    defer if (probe) |held| sys.close(held);
    const st = fsx.fstat(fd) catch return false;
    if (!st.isReg()) return false;
    common.state.lockExclusive(fd, 0) catch |e| switch (e) {
        error.TimedOut => return false,
        else => |se| return flockUnsupported(se),
    };
    releaseLock(&probe) catch return false;
    return true;
}

// ---- tests ----------------------------------------------------------------

const testing = std.testing;

test "acquireBoundedLock uses state.lockExclusive with bounded timeout" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "bounded-lock");
    try common.atomic.makedirs(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};

    var msg: []const u8 = "";
    const lock_path = try std.fs.path.join(a, &.{ root, ".test.lock" });
    var holder: ?sys.fd_t = switch (acquireBoundedLock(a, lock_path, 50, false, &msg)) {
        .held => |fd| fd,
        else => return error.TestUnexpectedResult,
    };
    defer releaseLock(&holder) catch unreachable;

    var msg2: []const u8 = "";
    try testing.expectEqual(LockResult.failed, acquireBoundedLock(a, lock_path, 5, false, &msg2));
    try testing.expect(std.mem.indexOf(u8, msg2, "timed out after 5 ms") != null);
    try testing.expect(std.mem.indexOf(u8, msg2, "held by pid=") != null);
    try testing.expect(std.mem.indexOf(u8, msg2, "EB_LOCAL_LOCK_TIMEOUT_MS") != null);

    // Updating holder metadata with a Slurm job id surfaces it in timeout errors.
    writeLockHolder(holder.?, "123456");
    var msg3: []const u8 = "";
    try testing.expectEqual(LockResult.failed, acquireBoundedLock(a, lock_path, 5, false, &msg3));
    try testing.expect(std.mem.indexOf(u8, msg3, "slurm_job_id=123456") != null);

    // Control bytes in a lock file are rejected by readLockHolder.
    const bad_bytes = "pid=1 \x1b[31mevil\n";
    _ = linux.ftruncate(holder.?, 0);
    _ = linux.pwrite(holder.?, bad_bytes.ptr, bad_bytes.len, 0);
    var holder_buf: [160]u8 = undefined;
    try testing.expectEqualStrings("", readLockHolder(holder.?, &holder_buf));

    try releaseLock(&holder);
    var again: ?sys.fd_t = switch (acquireBoundedLock(a, lock_path, 50, false, &msg2)) {
        .held => |fd| fd,
        else => return error.TestUnexpectedResult,
    };
    try releaseLock(&again);

    sys.last_errno = .NOLCK;
    try testing.expect(!flockUnsupported(error.Unexpected));
    sys.last_errno = .OPNOTSUPP;
    try testing.expect(flockUnsupported(error.Unsupported));
    sys.last_errno = .NOSYS;
    try testing.expect(flockUnsupported(error.Unexpected));

    var bad_env = std.process.Environ.Map.init(a);
    try bad_env.put("EB_LOCAL_LOCK_TIMEOUT_MS", "+100");
    try testing.expect(lockTimeoutMs(&bad_env, &msg) == null);
    try bad_env.put("EB_LOCAL_LOCK_TIMEOUT_MS", "1_000");
    try testing.expect(lockTimeoutMs(&bad_env, &msg) == null);

    const fifo_lock = try std.fs.path.join(a, &.{ root, ".fifo.lock" });
    var zbuf: [sys.path_max:0]u8 = undefined;
    const zfifo = try sys.z(&zbuf, fifo_lock);
    try testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.mknodat(linux.AT.FDCWD, zfifo.ptr, 0o010600, 0)),
    );
    var fifo_msg: []const u8 = "";
    try testing.expectEqual(LockResult.failed, acquireBoundedLock(a, fifo_lock, 40, false, &fifo_msg));
    try testing.expect(std.mem.indexOf(u8, fifo_msg, "not a regular file") != null);
    try testing.expect(acquireOptionalLock(fifo_lock) == null);
    try testing.expect(!tryLockFree(fifo_lock));

    var held_for_cancel: ?sys.fd_t = switch (acquireBoundedLock(a, lock_path, 50, false, &msg)) {
        .held => |fd| fd,
        else => return error.TestUnexpectedResult,
    };
    defer releaseLock(&held_for_cancel) catch unreachable;
    var cancel = std.atomic.Value(bool).init(true);
    try testing.expectEqual(CancelLockResult.canceled, acquireBoundedLockCancel(a, lock_path, 5000, false, &cancel, &msg2));
}

test "a lock path that is a second link to another file is refused and the file is left alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "linked-lock");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};

    // A file of the caller, readable by the group, with content to lose.
    const victim = try std.fs.path.join(a, &.{ root, "results.dat" });
    const content = "keep these bytes\n";
    const vfd = try sys.openat(fsx.cwd, victim, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o640);
    try sys.writeAll(vfd, content);
    try sys.fchmod(vfd, 0o640);
    sys.close(vfd);

    // The lock name is made a second link to it, as a member of a group that
    // writes the directory can do.
    const lock_path = try std.fs.path.join(a, &.{ root, ".linked.lock" });
    var zv: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    const zvictim = try sys.z(&zv, victim);
    const zlock = try sys.z(&zl, lock_path);
    try testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.linkat(linux.AT.FDCWD, zvictim.ptr, linux.AT.FDCWD, zlock.ptr, 0)),
    );

    var msg: []const u8 = "";
    try testing.expectEqual(LockResult.failed, acquireBoundedLock(a, lock_path, 40, false, &msg));
    try testing.expect(std.mem.indexOf(u8, msg, "not a regular file owned by you with a single link") != null);
    try testing.expect(acquireOptionalLock(lock_path) == null);

    // Neither the mode nor the content of the file moved.
    const after = try fsx.statAt(fsx.cwd, victim, false);
    try testing.expectEqual(@as(u32, 0o640), after.perm());
    try testing.expectEqual(@as(u64, content.len), @as(u64, @intCast(after.size)));
    try testing.expectEqual(@as(u64, 2), @as(u64, @intCast(after.nlink)));

    // With the second name gone the same path locks as any other.
    try sys.unlinkat(fsx.cwd, lock_path, 0);
    var held: ?sys.fd_t = switch (acquireBoundedLock(a, lock_path, 40, false, &msg)) {
        .held => |fd| fd,
        else => return error.TestUnexpectedResult,
    };
    try releaseLock(&held);
}

test "shared and exclusive bounded locks coordinate and targetLockKey encodes targets safely" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "shared-lock");
    try common.atomic.makedirs(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};

    const lock_path = try std.fs.path.join(a, &.{ root, ".lock" });
    var msg: []const u8 = "";

    // Two shared locks coexist, while an exclusive lock waits and times out.
    var sh1: ?sys.fd_t = switch (acquireBoundedLockModeCancel(a, lock_path, .shared, 50, false, null, &msg)) {
        .held => |fd| fd,
        else => return error.TestUnexpectedResult,
    };
    defer releaseLock(&sh1) catch unreachable;
    var sh2: ?sys.fd_t = switch (acquireBoundedLockModeCancel(a, lock_path, .shared, 50, false, null, &msg)) {
        .held => |fd| fd,
        else => return error.TestUnexpectedResult,
    };
    defer releaseLock(&sh2) catch unreachable;

    var ex_msg: []const u8 = "";
    try testing.expectEqual(CancelLockResult.failed, acquireBoundedLockModeCancel(a, lock_path, .exclusive, 10, false, null, &ex_msg));
    try testing.expect(std.mem.indexOf(u8, ex_msg, "timed out after 10 ms") != null);

    try releaseLock(&sh1);
    try releaseLock(&sh2);

    // An exclusive lock blocks a shared lock until released.
    var ex: ?sys.fd_t = switch (acquireBoundedLockModeCancel(a, lock_path, .exclusive, 50, false, null, &msg)) {
        .held => |fd| fd,
        else => return error.TestUnexpectedResult,
    };
    var sh_msg: []const u8 = "";
    try testing.expectEqual(CancelLockResult.failed, acquireBoundedLockModeCancel(a, lock_path, .shared, 10, false, null, &sh_msg));
    try testing.expect(std.mem.indexOf(u8, sh_msg, "held by pid=") != null);
    clearLockHolder(ex.?);
    try releaseLock(&ex);

    var sh3: ?sys.fd_t = switch (acquireBoundedLockModeCancel(a, lock_path, .shared, 50, false, null, &msg)) {
        .held => |fd| fd,
        else => return error.TestUnexpectedResult,
    };
    try releaseLock(&sh3);

    // Target lock key encoding and sanitization.
    try testing.expectEqualStrings("x86_64+amd+zen4.lock", targetLockKey(a, "x86_64/amd/zen4/", null).?);
    try testing.expectEqualStrings("x86_64+amd+zen2@nvidia+cc80.lock", targetLockKey(a, "x86_64/amd/zen2", "nvidia/cc80").?);
    try testing.expectEqualStrings("x86_64+intel+sapphirerapids@nvidia+cc90.lock", targetLockKey(a, "x86_64/intel/sapphirerapids", "/nvidia/cc90/").?);
    try testing.expect(targetLockKey(a, null, null) == null);
    try testing.expect(targetLockKey(a, "", null) == null);
    try testing.expect(targetLockKey(a, "../escape", null) == null);
    try testing.expect(targetLockKey(a, "x86_64/amd/zen4", "../bad") == null);
    try testing.expect(targetLockKey(a, "x86_64//zen4", null) == null);

    var scope_env = std.process.Environ.Map.init(a);
    try testing.expectEqual(LockScope.target, lockScope(&scope_env, &msg).?);
    try scope_env.put("EB_LOCAL_LOCK_SCOPE", "prefix");
    try testing.expectEqual(LockScope.prefix, lockScope(&scope_env, &msg).?);
    try scope_env.put("EB_LOCAL_LOCK_SCOPE", "target");
    try testing.expectEqual(LockScope.target, lockScope(&scope_env, &msg).?);
    try scope_env.put("EB_LOCAL_LOCK_SCOPE", "invalid");
    try testing.expect(lockScope(&scope_env, &msg) == null);
}

test "lock descriptors stay above closed stdio slots" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-lock-stdio-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const lock_a = try std.fs.path.join(a, &.{ root, "a.lock" });
    const lock_b = try std.fs.path.join(a, &.{ root, "b.lock" });

    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.TestUnexpectedResult;
    if (pid == 0) {
        _ = linux.close(1);
        var msg: []const u8 = "";
        var fd_a: ?sys.fd_t = switch (acquireBoundedLock(a, lock_a, 100, false, &msg)) {
            .held => |fd| fd,
            else => linux.exit_group(10),
        };
        if (fd_a.? <= 2) linux.exit_group(11);
        const fd_b = acquireOptionalLock(lock_b) orelse linux.exit_group(12);
        if (fd_b <= 2) linux.exit_group(13);
        var ws = makeLockedWorkspace(a, root, &.{"tmp"}) catch linux.exit_group(14);
        if (ws.lock == null or ws.lock.? <= 2) linux.exit_group(15);
        releaseLock(&ws.lock) catch linux.exit_group(16);
        removeTree(a, ws.path) catch {};
        var opt: ?sys.fd_t = fd_b;
        releaseLock(&opt) catch linux.exit_group(17);
        releaseLock(&fd_a) catch linux.exit_group(18);
        linux.exit_group(0);
    }
    var raw: i32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid), &raw, 0, null)) == .INTR) {}
    const status: u32 = @bitCast(raw);
    try testing.expect(linux.W.IFEXITED(status));
    try testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(status));
}

fn isOpen(fd: sys.fd_t) bool {
    return linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)) != .BADF;
}

test "a failed release closes the descriptor and returns its errno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-lock-release-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const lock_path = try std.fs.path.join(a, &.{ root, ".lock" });
    defer test_release_errno = null;

    var lock = acquireOptionalLock(lock_path);
    const fd = lock.?;
    test_release_errno = .IO;
    sys.last_errno = .SUCCESS;
    try testing.expectError(error.Unexpected, releaseLock(&lock));
    test_release_errno = null;
    try testing.expectEqual(linux.E.IO, sys.last_errno);
    try testing.expectEqualStrings("[Errno 5] Input/output error", sys.describe(error.Unexpected));
    try testing.expect(lock == null);
    try testing.expect(!isOpen(fd));
    try testing.expect(tryLockFree(lock_path));

    lock = acquireOptionalLock(lock_path);
    const fd2 = lock.?;
    test_release_errno = .IO;
    sys.last_errno = .ACCES;
    releaseLockAfterError(&lock);
    test_release_errno = null;
    try testing.expectEqual(linux.E.ACCES, sys.last_errno);
    try testing.expectEqualStrings("[Errno 13] Permission denied", sys.describe(error.AccessDenied));
    try testing.expect(lock == null);
    try testing.expect(!isOpen(fd2));
    try testing.expect(tryLockFree(lock_path));

    test_release_errno = .IO;
    try testing.expect(!tryLockFree(lock_path));
    test_release_errno = null;
    try testing.expect(tryLockFree(lock_path));
}

test "the mount a path lies on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const info =
        \\22 1 0:21 / / rw,relatime - xfs /dev/sda1 rw
        \\40 22 0:40 / /local rw,nosuid - xfs /dev/nvme0n1 rw
        \\41 40 0:41 / /local/u.123 rw,nosuid shared:5 - xfs /dev/nvme0n1 rw
        \\50 22 0:50 / /home rw - gpfs home rw
        \\51 22 0:51 / /mnt/with\040space ro - tmpfs tmpfs ro
        \\52 22 0:52 / /mnt/lit\+40_1\1_0 rw - xfs /dev/sdb1 rw
    ;
    const m = (try mountOf(a, info, "/local/u.123")).?;
    try testing.expectEqualStrings("/local/u.123", m.target);
    try testing.expectEqualStrings("xfs", m.fstype);
    try testing.expectEqualStrings("/local", (try mountOf(a, info, "/local/u.123x")).?.target);
    try testing.expectEqualStrings("/local", (try mountOf(a, info, "/local/u.1234")).?.target);
    try testing.expectEqualStrings("gpfs", (try mountOf(a, info, "/home/u/x")).?.fstype);
    try testing.expectEqualStrings("/mnt/with space", (try mountOf(a, info, "/mnt/with space/a")).?.target);
    try testing.expectEqualStrings("/mnt/lit\\+40_1\\1_0", (try mountOf(a, info, "/mnt/lit\\+40_1\\1_0/a")).?.target);
    try testing.expectEqualStrings("/", (try mountOf(a, info, "/etc")).?.target);
}

test "describeError preserves sys.Error text and falls back to error name" {
    sys.last_errno = .SUCCESS;
    try testing.expectEqualStrings("[Errno 2] No such file or directory", describeError(error.NotFound));
    try testing.expectEqualStrings("OutOfMemory", describeError(error.OutOfMemory));
}

test "canonical paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/no/such/place", try canonical(a, "/no/such/./x/../place", "/"));
    try testing.expectEqualStrings("/tmp/a/b", try canonical(a, "a/b", "/tmp"));
    // link/.. is the parent of the link's target, as readlink -m has it.
    const root = try testscratch.dir(a, "canonical-test");
    try common.atomic.makedirs(try std.fmt.allocPrint(a, "{s}/deep/target", .{root}));
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    _ = linux.symlinkat((try sys.z(&zt, try std.fmt.allocPrint(a, "{s}/deep/target", .{root}))).ptr, linux.AT.FDCWD, (try sys.z(&zl, try std.fmt.allocPrint(a, "{s}/lnk", .{root}))).ptr);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/deep/eessi", .{root}), try canonical(a, try std.fmt.allocPrint(a, "{s}/lnk/../eessi", .{root}), "/"));
    try testing.expect(under("/a/b", "/a"));
    try testing.expect(under("/a", "/a"));
    try testing.expect(!under("/ab", "/a"));
    try testing.expect(under("/a/b", "/"));
    try testing.expect(under("/", "/"));
    try testing.expect(!under("", "/"));
    try testing.expect(under("/scratch/job", "/scratch/"));
    try testing.expect(!under("/scratch2/job", "/scratch/"));
}

test "canonical matches readlink -m, including a link whose target is missing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "canonical-m");
    try common.atomic.makedirs(try std.fmt.allocPrint(a, "{s}/deep/target", .{root}));
    try common.atomic.makedirs(try std.fmt.allocPrint(a, "{s}/scratch/real", .{root}));
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const link = struct {
        fn at(allocator: Allocator, from: []const u8, to: []const u8) !void {
            var zf: [sys.path_max:0]u8 = undefined;
            var zt: [sys.path_max:0]u8 = undefined;
            _ = linux.symlinkat((try sys.z(&zt, to)).ptr, linux.AT.FDCWD, (try sys.z(&zf, from)).ptr);
            _ = allocator;
        }
    }.at;
    try link(a, try std.fmt.allocPrint(a, "{s}/lnk", .{root}), try std.fmt.allocPrint(a, "{s}/deep/target", .{root}));
    try link(a, try std.fmt.allocPrint(a, "{s}/dangling", .{root}), try std.fmt.allocPrint(a, "{s}/missing/target", .{root}));
    try link(a, try std.fmt.allocPrint(a, "{s}/rel", .{root}), "missing/target");
    try link(a, try std.fmt.allocPrint(a, "{s}/loop", .{root}), try std.fmt.allocPrint(a, "{s}/loop", .{root}));
    try link(a, try std.fmt.allocPrint(a, "{s}/a", .{root}), try std.fmt.allocPrint(a, "{s}/b", .{root}));
    try link(a, try std.fmt.allocPrint(a, "{s}/b", .{root}), try std.fmt.allocPrint(a, "{s}/a", .{root}));
    try link(a, try std.fmt.allocPrint(a, "{s}/toscratch", .{root}), try std.fmt.allocPrint(a, "{s}/scratch/not-yet", .{root}));
    // Each path below root, and what GNU readlink -m prints for it: the
    // contract of canonical. The host's readlink is not asked, because uutils
    // readlink, /usr/bin/readlink on Ubuntu 26.04, exits 1 on a link cycle
    // where GNU readlink -m keeps the name.
    const cases = [_][2][]const u8{
        .{ "lnk/../eessi", "deep/eessi" },
        .{ "dangling/../eessi", "missing/eessi" },
        .{ "dangling", "missing/target" },
        .{ "rel/../eessi", "missing/eessi" },
        .{ "loop/x", "loop/x" },
        .{ "a/x", "a/x" },
        .{ "no/such/./x/../place", "no/such/place" },
        .{ "toscratch/sources", "scratch/not-yet/sources" },
        .{ "deep/target/../../scratch/real", "scratch/real" },
        .{ "lnk/../../lnk/sub", "deep/target/sub" },
    };
    for (cases) |case| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, case[0] });
        const want = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, case[1] });
        const got = try canonical(a, path, "/");
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("canonical {s}\nreadlink  {s}\npath      {s}\n", .{ got, want, path });
            return error.TestUnexpectedResult;
        }
    }
    // The dangling link names scratch even though scratch/not-yet does not exist.
    const resolved = try canonical(a, try std.fmt.allocPrint(a, "{s}/toscratch/sources", .{root}), "/");
    try testing.expect(under(resolved, try std.fmt.allocPrint(a, "{s}/scratch", .{root})));
}

test "a workspace is private even when the umask clears every bit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "umask-ws");
    try common.atomic.makedirs(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const old: linux.mode_t = @intCast(linux.syscall1(.umask, 0o777));
    defer _ = linux.syscall1(.umask, old);
    const path = try makeWorkspace(a, root);
    try testing.expectEqual(@as(u32, 0o700), (try fsx.statAt(fsx.cwd, path, false)).perm());
}

test "a workspace that cannot be made says why, and leaves the umask as it was" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "no-ws");
    try common.atomic.makedirs(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const old: linux.mode_t = @intCast(linux.syscall1(.umask, 0o027));
    defer _ = linux.syscall1(.umask, old);
    try testing.expectError(error.NotFound, makeWorkspace(a, try std.fmt.allocPrint(a, "{s}/gone", .{root})));
    const file = try std.fmt.allocPrint(a, "{s}/file", .{root});
    sys.close(try sys.openat(fsx.cwd, file, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600));
    try testing.expectError(error.NotDir, makeWorkspace(a, file));
    const long = try a.alloc(u8, sys.path_max);
    @memset(long, 'x');
    try testing.expectError(error.NameTooLong, makeWorkspace(a, long));
    try testing.expectEqual(@as(usize, 0o027), linux.syscall1(.umask, 0o027));
}

test "removeTree stays on one device" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "one-fs");
    const nested = try std.fmt.allocPrint(a, "{s}/sub", .{root});
    const file = try std.fmt.allocPrint(a, "{s}/sub/f", .{root});
    try common.atomic.makedirs(nested);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    sys.close(fd);
    const dev = (try fsx.statAt(fsx.cwd, root, false)).dev;
    try removeTreeDevice(a, root, dev +% 1);
    try testing.expect((try fsx.statAt(fsx.cwd, file, false)).isReg());
    try removeTree(a, root);
    try testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, root, false));
}

test "the job mount is refused when another user owns it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = try testscratch.dir(a, "storage-test");
    const job = try std.fmt.allocPrint(a, "{s}/u.42", .{nodes});
    try common.atomic.makedirs(job);
    defer fsx.deleteTree(a, fsx.cwd, nodes) catch {};
    const info = try std.fmt.allocPrint(a, "1 0 0:1 / / rw - ext4 /dev/x rw\n2 1 0:2 / {s} rw,relatime - xfs /dev/y rw\n", .{job});
    var r: Refusal = .{};
    const ok = try jobRoot(a, .{ .root = nodes }, "42", "u", info, linux.getuid(), &r);
    try testing.expectEqualStrings(job, ok.path);
    try testing.expectError(error.Refused, jobRoot(a, .{ .root = nodes }, "42", "u", info, linux.getuid() + 1, &r));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "the node-local mount {s} belongs to uid {d}, not to you (uid {d})", .{ job, linux.getuid(), linux.getuid() + 1 }), r.message);
    try testing.expectError(error.Refused, jobRoot(a, .{ .root = nodes, .fstype = "gpfs" }, "42", "u", info, linux.getuid(), &r));
    try testing.expectError(error.Refused, jobRoot(a, .{ .root = nodes }, "042", "u", info, linux.getuid(), &r));
    try testing.expectError(error.Refused, jobRoot(a, .{ .root = nodes, .mount = "job-%j" }, "42", "u", info, linux.getuid(), &r));
    try testing.expectError(error.Refused, jobRoot(a, .{ .root = nodes, .mount = "%u" }, "42", "u", info, linux.getuid(), &r));
    try testing.expect(std.mem.indexOf(u8, r.message, "node_local_mount") != null);
}

test "a refused job mount says what, why, and the setting that changes it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = try testscratch.dir(a, "refusal-test");
    const job = try std.fmt.allocPrint(a, "{s}/u.42", .{nodes});
    try common.atomic.makedirs(job);
    defer fsx.deleteTree(a, fsx.cwd, nodes) catch {};
    const nl: NodeLocal = .{ .root = nodes, .root_from = "site /etc/eb-local/config.toml:3", .fstype_from = "site /etc/eb-local/config.toml:5" };
    const uid = linux.getuid();
    const table = struct {
        fn of(allocator: Allocator, target: []const u8, options: []const u8, fstype: []const u8) ![]const u8 {
            return std.fmt.allocPrint(allocator, "1 0 0:1 / / rw - ext4 /dev/x rw\n2 1 0:2 / {s} {s} - {s} /dev/y rw\n", .{ target, options, fstype });
        }
    }.of;
    var r: Refusal = .{};
    const where = try std.fmt.allocPrint(a, "storage.node_local_root, {s} [site /etc/eb-local/config.toml:3], and storage.node_local_mount, %u.%j [default], name it; " ++
        "build in an allocation that has a node-local disk, or set them in the site file to where Slurm mounts your job's node-local disk", .{nodes});

    try testing.expectError(error.Refused, jobRoot(a, nl, "43", "u", try table(a, job, "rw", "xfs"), uid, &r));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "the node-local mount {s}/u.43 does not exist", .{nodes}), r.message);
    try testing.expectEqualStrings(where, r.fix);

    try testing.expectError(error.Refused, jobRoot(a, nl, "42", "u", try table(a, job, "rw", "gpfs"), uid, &r));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "the node-local mount {s} is on gpfs, not xfs", .{job}), r.message);
    try testing.expect(std.mem.indexOf(u8, r.fix, "storage.node_local_fstype, xfs [site /etc/eb-local/config.toml:5], names the nodes' file system") != null);

    try testing.expectError(error.Refused, jobRoot(a, nl, "42", "u", try table(a, nodes, "rw", "xfs"), uid, &r));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "the node-local mount {s} is not a mount of its own but part of {s}", .{ job, nodes }), r.message);
    try testing.expect(std.mem.endsWith(u8, r.fix, where));

    try testing.expectError(error.Refused, jobRoot(a, nl, "42", "u", try table(a, job, "ro,relatime", "xfs"), uid, &r));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "the node-local mount {s} is not mounted read-write (ro,relatime)", .{job}), r.message);

    try testing.expectError(error.Refused, jobRoot(a, nl, "4x2", "u", "", uid, &r));
    try testing.expectEqualStrings("SLURM_JOB_ID=4x2 is not a Slurm job id", r.message);
    try testing.expect(std.mem.indexOf(u8, r.fix, "run eb-local inside the allocation") != null);

    // A link in the root is named with the directory it leads to; the job's
    // own mount as a link is refused without one.
    const link = try std.fmt.allocPrint(a, "{s}-link", .{nodes});
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    var zlink_buf: [sys.path_max:0]u8 = undefined;
    const zlink = try sys.z(&zlink_buf, link);
    _ = linux.symlinkat((try sys.z(&zt, nodes)).ptr, linux.AT.FDCWD, zlink.ptr);
    defer _ = linux.unlinkat(linux.AT.FDCWD, zlink.ptr, 0);
    try testing.expectError(error.Refused, jobRoot(a, .{ .root = link }, "42", "u", try table(a, job, "rw", "xfs"), uid, &r));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "the node-local mount {s}/u.42 is reached through a symbolic link, as {s}", .{ link, job }), r.message);
    try testing.expect(std.mem.endsWith(u8, r.fix, try std.fmt.allocPrint(a, "set storage.node_local_root, {s} [default], in the site file to the directory itself, {s}", .{ link, nodes })));
    const alias = try std.fmt.allocPrint(a, "{s}/u.44", .{nodes});
    _ = linux.symlinkat((try sys.z(&zt, job)).ptr, linux.AT.FDCWD, (try sys.z(&zl, alias)).ptr);
    try testing.expectError(error.Refused, jobRoot(a, nl, "44", "u", try table(a, alias, "rw", "xfs"), uid, &r));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "the node-local mount {s} is a symbolic link", .{alias}), r.message);
}

test "the allocation's mount name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("u.42", try mountName(a, default_mount, "u", "42"));
    try testing.expectEqualStrings("job-42", try mountName(a, "job-%j", "u", "42"));
    try testing.expectEqualStrings("u_42_u", try mountName(a, "%u_%j_%u", "u", "42"));
    // A user name is filled in, never read as a pattern.
    try testing.expectEqualStrings("a%jb.42", try mountName(a, default_mount, "a%jb", "42"));
    for ([_][]const u8{ default_mount, "%j", "job-%j", "slurm.%j.%u" }) |ok|
        try testing.expect(validMountPattern(ok));
    for ([_][]const u8{ "", "%u", "u.42", "%u/%j", "../%j", "%x%j", "%j%", "%%j", "%j %u", "%j/" }) |bad|
        try testing.expect(!validMountPattern(bad));
}

test "removeTree removes read-only subdirectories owned by the caller" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "ro-tree");
    const ro_dir = try std.fmt.allocPrint(a, "{s}/sub dir", .{root});
    const file = try std.fmt.allocPrint(a, "{s}/read-only.txt", .{ro_dir});
    try common.atomic.makedirs(ro_dir);
    defer removeTree(a, root) catch {};
    const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o444);
    sys.close(fd);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.fchmodat(linux.AT.FDCWD, (try sys.z(&zb, ro_dir)).ptr, 0o555);
    _ = linux.fchmodat(linux.AT.FDCWD, (try sys.z(&zb, root)).ptr, 0o555);
    try removeTree(a, root);
    try testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, root, false));
}

fn testStorageFdCount() !usize {
    const dir = try sys.openat(linux.AT.FDCWD, "/proc/self/fd", .{ .DIRECTORY = true }, 0);
    defer sys.close(dir);
    var count: usize = 0;
    var dents: [4096]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(dir, &dents, dents.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var pos: usize = 0;
        while (pos < n) {
            const d: *align(1) const linux.dirent64 = @ptrCast(dents[pos..].ptr);
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(dents[pos + @offsetOf(linux.dirent64, "name") ..].ptr)));
            pos += d.reclen;
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) count += 1;
        }
    }
    return count - 1;
}

test "probeWorkspace leaves parent /proc/self/fd count unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-probe-ws-");
    defer removeTree(a, root) catch {};

    const before = try testStorageFdCount();
    const res = try probeWorkspace(testing.io, a, root, null);
    try testing.expect(res.executed);
    try testing.expectEqual(before, try testStorageFdCount());
}
