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

/// Null when the hook `lib` and the table `map` in `dir` meet the rule at the
/// top of this file for the caller `uid`, else the first thing that does not.
/// `dir` is absolute and names itself, as `storage.canonical` returns it.
/// `embedded` is the hook this program carries.
pub fn refusal(a: Allocator, dir: []const u8, lib: []const u8, map: []const u8, embedded: []const u8, uid: linux.uid_t) ?Refusal {
    var at: []const u8 = dir;
    while (true) {
        const st = fsx.statAt(fsx.cwd, at, false) catch |e| return refuse(a, .access, "{s} cannot be read ({s})", .{ at, @errorName(e) });
        if (st.isLink()) return refuse(a, .access, "{s} is a symbolic link", .{at});
        if (!st.isDir()) return refuse(a, .access, "{s} is not a directory", .{at});
        if (fault(st, uid, true)) |f| return describe(a, at, st, f, uid);
        if (std.mem.eql(u8, at, "/")) break;
        at = std.fs.path.dirname(at) orelse break;
    }
    for ([_][]const u8{ lib, map }, 0..) |path, i| {
        const opened = fsx.openRegular(fsx.cwd, path, false) catch |e| return refuse(a, .access, "{s} is not a regular file that can be read ({s})", .{ path, @errorName(e) });
        defer sys.close(opened.fd);
        if (fault(opened.stat, uid, false)) |f| return describe(a, path, opened.stat, f, uid);
        if (i != 0) continue;
        // The bytes of the descriptor whose owner and mode were read.
        const bytes = fsx.readAll(a, opened.fd, embedded.len + 1) catch return refuse(a, .content, "{s} is not the hook this eb-local carries", .{path});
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
