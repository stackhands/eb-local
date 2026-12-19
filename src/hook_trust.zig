//! Whether the loader hook of a prefix may be named in `LD_AUDIT`.
//!
//! The dynamic loader runs an audit library inside every process started from
//! a shell that names it, and the hook's table says where those processes load
//! their libraries from. Whoever can replace the hook, the table, or a
//! directory on the way to them therefore runs code as each user whose shell
//! names them. `eb-local env` and `eb-local dev` name a hook only when no one
//! but the caller and root can do that:
//!
//! - the hook, its table, their directory and every directory above it up to
//!   `/` belong to the caller or to root;
//! - none of them is writable by group or others, a directory with the sticky
//!   bit excepted, where only the owner of an entry renames or removes it;
//! - no component of the path is a symbolic link, and the hook and the table
//!   are regular files, opened without following a link;
//! - the hook has the bytes of the hook this program carries.
//!
//! A prefix that a group writes to cannot meet the rule, and gets no
//! `LD_AUDIT` from `env` and `dev`.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const fsx = common.fsx;
const sys = common.sys;
const Allocator = std.mem.Allocator;

/// What a refusal is about, which decides the remedy.
pub const Kind = enum {
    /// The hook on disk is not the one this program carries; writing it again helps.
    content,
    /// An owner, a mode or a file type; writing the hook again does not help.
    access,
};

/// Why a hook is not named in `LD_AUDIT`.
pub const Refusal = struct {
    kind: Kind,
    /// A clause that names the path and what is wrong with it.
    text: []const u8,
};

/// What is wrong with the owner or the mode of a file or directory.
pub const Fault = enum { owner, writable };

/// The fault of a file or directory with status `st`, for the caller `uid`.
/// The owner is the caller or root. Group and others have no write bit; with
/// `sticky_counts`, a directory with the sticky bit may have them.
pub fn fault(st: fsx.Stat, uid: linux.uid_t, sticky_counts: bool) ?Fault {
    if (st.uid != 0 and st.uid != uid) return .owner;
    if (st.mode & 0o022 == 0) return null;
    if (sticky_counts and st.isDir() and st.mode & 0o1000 != 0) return null;
    return .writable;
}

fn refuse(a: Allocator, kind: Kind, comptime fmt: []const u8, args: anytype) Refusal {
    return .{ .kind = kind, .text = std.fmt.allocPrint(a, fmt, args) catch @panic("out of memory") };
}

fn describe(a: Allocator, path: []const u8, st: fsx.Stat, f: Fault, uid: linux.uid_t) Refusal {
    return switch (f) {
        .owner => refuse(a, .access, "{s} is owned by uid {d}, not by you (uid {d}) or root", .{ path, st.uid, uid }),
        .writable => refuse(a, .access, "{s} is writable by group or others (mode {o})", .{ path, st.mode & 0o7777 }),
    };
}

fn posixAclForeign(bytes: []const u8, uid: linux.uid_t) bool {
    if (bytes.len < 4 or bytes.len % 8 != 4) return true;
    if (std.mem.readInt(u32, bytes[0..4], .little) != 2) return true;
    var mask: ?u16 = null;
    var i: usize = 4;
    while (i + 8 <= bytes.len) : (i += 8) {
        const tag = std.mem.readInt(u16, bytes[i..][0..2], .little);
        const perm = std.mem.readInt(u16, bytes[i + 2 ..][0..2], .little);
        if (tag == 0x10) mask = perm;
    }
    const mask_write = if (mask) |m| m & 2 != 0 else true;
    i = 4;
    while (i + 8 <= bytes.len) : (i += 8) {
        const tag = std.mem.readInt(u16, bytes[i..][0..2], .little);
        const perm = std.mem.readInt(u16, bytes[i + 2 ..][0..2], .little);
        const id = std.mem.readInt(u32, bytes[i + 4 ..][0..4], .little);
        if (perm & 2 == 0) continue;
        switch (tag) {
            0x01 => {},
            0x02 => if (mask_write and id != 0 and id != uid) return true,
            0x04, 0x08 => if (mask_write) return true,
            0x20 => return true,
            else => return true,
        }
    }
    return false;
}

fn xattrPresent(fd: sys.fd_t, name: [:0]const u8, buf: []u8) ?[]const u8 {
    const rc = linux.fgetxattr(fd, name.ptr, buf.ptr, buf.len);
    switch (linux.errno(rc)) {
        .SUCCESS => return buf[0..@intCast(rc)],
        .NODATA, .OPNOTSUPP, .NOSYS => return null,
        else => return buf[0..0],
    }
}

/// True when an ACL on `fd` grants write to someone other than the owner and root,
/// or the ACL cannot be read. No attribute is not a grant.
fn aclForeign(fd: sys.fd_t, uid: linux.uid_t) bool {
    var buf: [64 * 1024]u8 = undefined;
    if (xattrPresent(fd, "system.posix_acl_access", &buf)) |bytes| {
        if (bytes.len == 0) return true;
        if (posixAclForeign(bytes, uid)) return true;
    }
    const names = [_][:0]const u8{ "system.nfs4_acl", "system.gpfs_nfs4_acl" };
    for (names) |name| {
        if (xattrPresent(fd, name, &buf)) |_| return true;
    }
    return false;
}

fn openNoFollowDir(dir: sys.fd_t, name: []const u8) fsx.Error!sys.fd_t {
    return fsx.openDir(dir, name, false);
}

/// Null when the hook `lib` and the table `map` in `dir` meet the rule at the
/// top of this file for the caller `uid`, else the first thing that does not.
/// `dir` is absolute and names itself, as `storage.canonical` returns it.
/// `lib` and `map` are that directory plus one path component. `embedded` is
/// the hook this program carries.
pub fn refusal(a: Allocator, dir: []const u8, lib: []const u8, map: []const u8, embedded: []const u8, uid: linux.uid_t) ?Refusal {
    if (dir.len == 0 or dir[0] != '/') return refuse(a, .access, "{s} is not an absolute directory", .{dir});
    const lib_dir = std.fs.path.dirname(lib) orelse return refuse(a, .access, "{s} is not directly inside {s}", .{ lib, dir });
    const map_dir = std.fs.path.dirname(map) orelse return refuse(a, .access, "{s} is not directly inside {s}", .{ map, dir });
    if (!std.mem.eql(u8, lib_dir, dir) or !std.mem.eql(u8, map_dir, dir))
        return refuse(a, .access, "{s} is not directly inside {s}", .{ lib, dir });
    const lib_base = std.fs.path.basename(lib);
    const map_base = std.fs.path.basename(map);
    if (lib_base.len == 0 or map_base.len == 0 or std.mem.eql(u8, lib_base, ".") or std.mem.eql(u8, lib_base, "..") or std.mem.eql(u8, map_base, ".") or std.mem.eql(u8, map_base, ".."))
        return refuse(a, .access, "{s} is not directly inside {s}", .{ lib, dir });

    var deepest: ?Refusal = null;
    var fd = openNoFollowDir(fsx.cwd, "/") catch |e| return refuse(a, .access, "{s} cannot be read ({s})", .{ dir, @errorName(e) });
    var it = std.mem.splitScalar(u8, dir[1..], '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
            sys.close(fd);
            return refuse(a, .access, "{s} is not a directory", .{dir});
        }
        const at = dir[0 .. (@intFromPtr(part.ptr) - @intFromPtr(dir.ptr)) + part.len];
        const next = openNoFollowDir(fd, part) catch |e| {
            sys.close(fd);
            return refuse(a, .access, "{s} cannot be read ({s})", .{ dir, @errorName(e) });
        };
        sys.close(fd);
        fd = next;
        const st = fsx.fstat(fd) catch |e| {
            sys.close(fd);
            return refuse(a, .access, "{s} cannot be read ({s})", .{ at, @errorName(e) });
        };
        if (st.isLink()) {
            sys.close(fd);
            return refuse(a, .access, "{s} is a symbolic link", .{at});
        }
        if (!st.isDir()) {
            sys.close(fd);
            return refuse(a, .access, "{s} is not a directory", .{at});
        }
        // Every ancestor is checked. The refusal names the deepest one, which
        // is the directory the hook lives in when that directory is the one
        // a project makes group-writable. A fault closer to `/` still refuses.
        if (fault(st, uid, true)) |f| {
            deepest = describe(a, at, st, f, uid);
        } else if (aclForeign(fd, uid)) {
            deepest = refuse(a, .access, "{s} is writable by an ACL", .{at});
        }
    }
    if (deepest) |found| {
        sys.close(fd);
        return found;
    }
    defer sys.close(fd);
    const names = [_][]const u8{ lib_base, map_base };
    const paths = [_][]const u8{ lib, map };
    for (names, paths, 0..) |base, path, i| {
        const opened = sys.openat(fd, base, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch |e|
            return refuse(a, .access, "{s} is not a regular file that can be read ({s})", .{ path, @errorName(e) });
        defer sys.close(opened);
        const st = fsx.fstat(opened) catch |e| return refuse(a, .access, "{s} cannot be read ({s})", .{ path, @errorName(e) });
        if (!st.isReg()) return refuse(a, .access, "{s} is not a regular file that can be read (NotRegularFile)", .{path});
        if (fault(st, uid, false)) |f| return describe(a, path, st, f, uid);
        if (aclForeign(opened, uid)) return refuse(a, .access, "{s} is writable by an ACL", .{path});
        if (i != 0) continue;
        const bytes = fsx.readAll(a, opened, embedded.len + 1) catch return refuse(a, .content, "{s} is not the hook this eb-local carries", .{path});
        if (!std.mem.eql(u8, bytes, embedded)) return refuse(a, .content, "{s} is not the hook this eb-local carries", .{path});
    }
    return null;
}

// ---- tests ----------------------------------------------------------------

const testing = std.testing;

fn statOf(mode: u32, uid: linux.uid_t) fsx.Stat {
    const zero: fsx.Timestamp = .{ .sec = 0, .nsec = 0 };
    return .{ .mode = mode, .uid = uid, .gid = 0, .nlink = 1, .size = 0, .atime = zero, .mtime = zero };
}

test "the owner is the caller or root" {
    try testing.expectEqual(@as(?Fault, null), fault(statOf(fsx.S.IFREG | 0o755, 1000), 1000, false));
    try testing.expectEqual(@as(?Fault, null), fault(statOf(fsx.S.IFREG | 0o755, 0), 1000, false));
    try testing.expectEqual(@as(?Fault, .owner), fault(statOf(fsx.S.IFREG | 0o755, 1001), 1000, false));
    try testing.expectEqual(@as(?Fault, .owner), fault(statOf(fsx.S.IFDIR | 0o700, 1001), 1000, true));
}

test "group and others have no write bit, a sticky directory excepted" {
    try testing.expectEqual(@as(?Fault, .writable), fault(statOf(fsx.S.IFREG | 0o775, 1000), 1000, false));
    try testing.expectEqual(@as(?Fault, .writable), fault(statOf(fsx.S.IFREG | 0o757, 1000), 1000, false));
    try testing.expectEqual(@as(?Fault, .writable), fault(statOf(fsx.S.IFDIR | 0o775, 1000), 1000, true));
    try testing.expectEqual(@as(?Fault, .writable), fault(statOf(fsx.S.IFDIR | 0o2775, 0), 1000, true));
    try testing.expectEqual(@as(?Fault, null), fault(statOf(fsx.S.IFDIR | 0o1777, 0), 1000, true));
    try testing.expectEqual(@as(?Fault, null), fault(statOf(fsx.S.IFDIR | 0o750, 1000), 1000, true));
    // The sticky bit means nothing on a file, and nothing where it is not asked for.
    try testing.expectEqual(@as(?Fault, .writable), fault(statOf(fsx.S.IFREG | 0o1777, 1000), 1000, true));
    try testing.expectEqual(@as(?Fault, .writable), fault(statOf(fsx.S.IFDIR | 0o1777, 0), 1000, false));
}

test "a hook directory that does not exist is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = refusal(a, "/nonexistent-eb-local-hook/forward/x86_64", "/nonexistent-eb-local-hook/forward/x86_64/lib.so", "/nonexistent-eb-local-hook/forward/x86_64/forward.map", "hook", linux.getuid()).?;
    try testing.expectEqual(Kind.access, r.kind);
    try testing.expect(std.mem.startsWith(u8, r.text, "/nonexistent-eb-local-hook/forward/x86_64 cannot be read"));
}
