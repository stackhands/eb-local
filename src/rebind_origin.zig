//! The run path of an ELF file, rewritten to reach a forwarder relative to
//! the file itself.
//!
//! `rebind` replaces the base directory of a forwarded module by the live
//! path in the files of a tree. A string inside a binary file keeps its
//! length, so that only works when the live path is no longer than the base
//! path. A run path has a second way to name a directory: `$ORIGIN`, the
//! directory of the file that holds the run path. A consumer and the
//! forwarder it should load are in one software tree, so the relative path
//! between them has a handful of components whatever the prefix is, and fits
//! where the absolute path does not.
//!
//! `originRunPath` takes the bytes of one ELF file and returns them with each
//! run-path entry at or below the base directory as `$ORIGIN/../..` up to
//! the software tree and down to the forwarder. The string keeps its length:
//! the rest is `/` after `$ORIGIN`, which the loader reads as one. It refuses
//! a file that names the base directory anywhere else, a run path that
//! another string of `.dynstr` shares its tail with, and a relative entry
//! that is still longer than the absolute one it replaces.

const std = @import("std");
const common = @import("zig_common");
const elf = common.elf;
const Allocator = std.mem.Allocator;

/// Refused, with the reason in the caller's `why`.
pub const Error = error{Refused} || Allocator.Error;

const origin = "$ORIGIN";

fn refuse(a: Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    why.* = try std.fmt.allocPrint(a, fmt, args);
    return error.Refused;
}

fn parts(a: Allocator, path: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |p| try out.append(a, p);
    return out.items;
}

/// The path from the directory `from` to `to`, both absolute: `..` for each
/// component of `from` below what the two share, then the rest of `to`.
/// `.` when they are the same directory.
pub fn relative(a: Allocator, from: []const u8, to: []const u8) Allocator.Error![]const u8 {
    const fp = try parts(a, from);
    const tp = try parts(a, to);
    var shared: usize = 0;
    while (shared < fp.len and shared < tp.len and std.mem.eql(u8, fp[shared], tp[shared])) shared += 1;
    var out: std.ArrayList(u8) = .empty;
    for (fp[shared..]) |_| {
        if (out.items.len > 0) try out.append(a, '/');
        try out.appendSlice(a, "..");
    }
    for (tp[shared..]) |p| {
        if (out.items.len > 0) try out.append(a, '/');
        try out.appendSlice(a, p);
    }
    if (out.items.len == 0) try out.append(a, '.');
    return out.items;
}

/// `entry` is `dir` or lies below it.
fn atOrBelow(entry: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, entry, dir)) return false;
    return entry.len == dir.len or entry[dir.len] == '/';
}

/// A run path with each entry at or below `base` led to `link` relative to
/// `file_dir`, at the length of `path`. Null when no entry names `base`.
pub fn rewritePath(a: Allocator, path: []const u8, file_dir: []const u8, base: []const u8, link: []const u8, why: *[]const u8) Error!?[]u8 {
    const rel = try relative(a, file_dir, link);
    var out: std.ArrayList(u8) = .empty;
    var pad_at: ?usize = null;
    var it = std.mem.splitScalar(u8, path, ':');
    var first = true;
    while (it.next()) |entry| {
        if (!first) try out.append(a, ':');
        first = false;
        if (!atOrBelow(entry, base)) {
            try out.appendSlice(a, entry);
            continue;
        }
        try out.appendSlice(a, origin);
        if (pad_at == null) pad_at = out.items.len;
        try out.append(a, '/');
        try out.appendSlice(a, rel);
        try out.appendSlice(a, entry[base.len..]);
    }
    const at = pad_at orelse return null;
    if (out.items.len > path.len)
        return refuse(a, why, "the run path has {d} byte(s) and the relative one needs {d}", .{ path.len, out.items.len });
    const pad = path.len - out.items.len;
    const padded = try a.alloc(u8, path.len);
    @memcpy(padded[0..at], out.items[0..at]);
    @memset(padded[at .. at + pad], '/');
    @memcpy(padded[at + pad ..], out.items[at..]);
    return padded;
}

/// The bytes of the ELF file `data`, which is in the directory `file_dir`,
/// with its run path rewritten by `rewritePath`. Null when the file does not
/// name `base`. Refused when it names `base` outside its run path.
pub fn originRunPath(a: Allocator, data: []const u8, file_dir: []const u8, base: []const u8, link: []const u8, why: *[]const u8) Error!?[]u8 {
    if (std.mem.indexOf(u8, data, base) == null) return null;
    const parsed = elf.parseBytes(a, data) catch return refuse(a, why, "it names the base directory and is not an ELF file this program reads", .{});
    const dynstr_at = parsed.dynstr_file_offset orelse return refuse(a, why, "it names the base directory and has no dynamic string table", .{});
    const dynstr_end = std.math.add(u64, dynstr_at, parsed.dynstr_size) catch return refuse(a, why, "its dynamic string table ends past the file", .{});
    if (dynstr_end > data.len) return refuse(a, why, "its dynamic string table ends past the file", .{});
    const table = data[@intCast(dynstr_at)..@intCast(dynstr_end)];

    const out = try a.dupe(u8, data);
    var changed = false;
    for ([_]?[]const u8{ parsed.rpath, parsed.runpath }) |maybe| {
        const path = maybe orelse continue;
        if (std.mem.indexOf(u8, path, base) == null) continue;
        const new = (try rewritePath(a, path, file_dir, base, link, why)) orelse continue;
        // Each place the table holds this string whole: after a NUL, or at
        // the start of the table, and up to a NUL.
        var from: usize = 0;
        var seen = false;
        while (std.mem.indexOfPos(u8, table, from, path)) |i| {
            from = i + 1;
            const end = i + path.len;
            if (i > 0 and table[i - 1] != 0) continue;
            if (end >= table.len or table[end] != 0) continue;
            const begin: usize = @intCast(dynstr_at + i);
            if (parsed.dynstrRangeAliased(begin, begin + path.len))
                return refuse(a, why, "another string of its dynamic string table shares the tail of the run path", .{});
            @memcpy(out[begin .. begin + path.len], new);
            seen = true;
        }
        if (!seen) return refuse(a, why, "its run path is not a whole string of the dynamic string table", .{});
        changed = true;
    }
    if (!changed) return refuse(a, why, "it names the base directory outside its run path", .{});
    if (std.mem.indexOf(u8, out, base) != null)
        return refuse(a, why, "it names the base directory outside its run path too", .{});
    return out;
}

test "relative goes up to what the two paths share and down again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("../../val/1.0", try relative(a, "/p/software/tool/1.0", "/p/software/val/1.0"));
    try std.testing.expectEqualStrings("../../../val/1.0", try relative(a, "/p/software/tool/1.0/bin", "/p/software/val/1.0"));
    try std.testing.expectEqualStrings(".", try relative(a, "/p/x", "/p/x/"));
    try std.testing.expectEqualStrings("lib", try relative(a, "/p/x", "/p/x/lib"));
    try std.testing.expectEqualStrings("../../q", try relative(a, "/a/b", "/q"));
}

test "rewritePath leads each base entry to the forwarder and keeps the length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const base = "/cvmfs/repo/versions/2026.06/software/val/1.0";
    const link = "/a/very/long/project/prefix/that/is/longer/than/the/base/software/val/1.0";
    const dir = "/a/very/long/project/prefix/that/is/longer/than/the/base/software/tool/1.0/bin";
    const path = "/opt/keep/lib:" ++ base ++ "/lib:" ++ base ++ "/lib64:/cvmfs/repo/versions/2026.06/software/val/1.0.1/lib";
    const got = (try rewritePath(a, path, dir, base, link, &why)).?;
    try std.testing.expectEqual(path.len, got.len);
    var squeezed: std.ArrayList(u8) = .empty;
    for (got, 0..) |ch, i| if (!(ch == '/' and i > 0 and got[i - 1] == '/')) try squeezed.append(a, ch);
    try std.testing.expectEqualStrings(
        "/opt/keep/lib:$ORIGIN/../../../val/1.0/lib:$ORIGIN/../../../val/1.0/lib64:/cvmfs/repo/versions/2026.06/software/val/1.0.1/lib",
        squeezed.items,
    );
    try std.testing.expect(std.mem.startsWith(u8, got, "/opt/keep/lib:$ORIGIN//"));

    try std.testing.expectEqual(@as(?[]u8, null), try rewritePath(a, "/opt/keep/lib", dir, base, link, &why));
    // A base path shorter than the relative one leaves no room.
    try std.testing.expectError(error.Refused, rewritePath(a, "/b/v", "/x/y/z/w/tool/bin", "/b/v", "/x/y/z/w/val", &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "the relative one needs") != null);
}

test "originRunPath leaves a file that does not name the base alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    try std.testing.expectEqual(@as(?[]u8, null), try originRunPath(a, "\x7fELF no path here", "/p/tool/bin", "/base/val", "/p/val", &why));
    try std.testing.expectError(error.Refused, originRunPath(a, "not an elf /base/val/lib\x00", "/p/tool/bin", "/base/val", "/p/val", &why));
}
