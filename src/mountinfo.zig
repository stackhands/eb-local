//! One reading of `/proc/self/mountinfo`.
//! The mount point, the root and the source use the kernel's `\ooo` escapes.
//! Mount options stay as written: `mountOf` compares that field.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// One mount. `options` is null when the line has no sixth field before
/// the ` - ` separator.
pub const Entry = struct {
    root: []const u8,
    target: []const u8,
    options: ?[]const u8,
    fstype: []const u8,
    source: []const u8,
};

/// `\ooo` is three octal digits, the first at most `3`. Anything else, including
/// `\+40`, stays as written. A string with no backslash is returned as itself.
pub fn unescape(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    const buf = try a.alloc(u8, s.len);
    // Decoded output is never longer than `s`, so `buf` fits.
    return unescapeInto(s, buf) orelse unreachable;
}

/// Decode `src` into `dest` with the `\ooo` rules of `unescape`.
/// The slice is the bytes written. Null means `dest` is shorter than that
/// result. The decoded length is at most `src.len`.
pub fn unescapeInto(src: []const u8, dest: []u8) ?[]u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '\\' and i + 3 < src.len and octDigit(src[i + 1]) and octDigit(src[i + 2]) and octDigit(src[i + 3]) and src[i + 1] <= '3') {
            if (n >= dest.len) return null;
            dest[n] = ((src[i + 1] - '0') << 6) | ((src[i + 2] - '0') << 3) | (src[i + 3] - '0');
            n += 1;
            i += 4;
            continue;
        }
        if (n >= dest.len) return null;
        dest[n] = src[i];
        n += 1;
        i += 1;
    }
    return dest[0..n];
}

fn octDigit(c: u8) bool {
    return c >= '0' and c <= '7';
}

/// Every line with a mount point, a filesystem type and a source.
/// Optional fields after the mount options are ignored. A short line is skipped.
pub fn entries(a: Allocator, text: []const u8) Allocator.Error![]const Entry {
    var list: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const sep = std.mem.indexOf(u8, line, " - ") orelse continue;
        var head = std.mem.tokenizeScalar(u8, line[0..sep], ' ');
        var fields: [6][]const u8 = undefined;
        var n: usize = 0;
        while (head.next()) |f| {
            if (n < fields.len) fields[n] = f;
            n += 1;
        }
        if (n < 5) continue;
        var tail = std.mem.tokenizeScalar(u8, line[sep + 3 ..], ' ');
        const fstype = tail.next() orelse continue;
        const source = tail.next() orelse continue;
        try list.append(a, .{
            .root = try unescape(a, fields[3]),
            .target = try unescape(a, fields[4]),
            .options = if (n >= 6) fields[5] else null,
            .fstype = fstype,
            .source = try unescape(a, source),
        });
    }
    return list.items;
}

test "mountinfo unescape decodes octal and a bad sequence stays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\36 35 0:35 / /cvmfs/software.eessi.io rw,nosuid shared:1 - fuse cvmfs2 rw
        \\51 22 0:51 /mnt/with\040space /mnt/with\040space ro - tmpfs tmp\040fs ro
        \\52 22 0:52 / /mnt/lit\+40_1\1_0 rw - xfs /dev/sdb1 rw
        \\1 2 0:1 / /only-five - tmpfs tmpfs rw
        \\short
        \\
    ;
    const list = try entries(a, text);
    try std.testing.expectEqual(@as(usize, 4), list.len);
    try std.testing.expectEqualStrings("/cvmfs/software.eessi.io", list[0].target);
    try std.testing.expectEqualStrings("/", list[0].root);
    try std.testing.expectEqualStrings("rw,nosuid", list[0].options.?);
    try std.testing.expectEqualStrings("fuse", list[0].fstype);
    try std.testing.expectEqualStrings("cvmfs2", list[0].source);
    try std.testing.expectEqualStrings("/mnt/with space", list[1].target);
    try std.testing.expectEqualStrings("/mnt/with space", list[1].root);
    try std.testing.expectEqualStrings("tmp fs", list[1].source);
    try std.testing.expectEqualStrings("/mnt/lit\\+40_1\\1_0", list[2].target);
    try std.testing.expect(list[3].options == null);
    try std.testing.expectEqualStrings("/only-five", list[3].target);
    const coded = try unescape(a, "a\\011b\\012c\\134d\\040e");
    try std.testing.expectEqualStrings("a\tb\nc\\d e", coded);
    const plain = try unescape(a, "fuse");
    try std.testing.expectEqualStrings("fuse", plain);
    try std.testing.expectEqualStrings("\xff", try unescape(a, "\\377"));
    try std.testing.expectEqualStrings("\\400", try unescape(a, "\\400"));
    try std.testing.expectEqualStrings("\\+40", try unescape(a, "\\+40"));
    try std.testing.expectEqualStrings("\\04", try unescape(a, "\\04"));
    try std.testing.expectEqualStrings("\\ ", try unescape(a, "\\\\040"));
    var small: [1]u8 = undefined;
    try std.testing.expect(unescapeInto("ab", &small) == null);
    try std.testing.expect(unescapeInto("\\040\\040", &small) == null);
    var room: [4]u8 = undefined;
    try std.testing.expectEqualStrings(" ", unescapeInto("\\040", &room).?);
    try std.testing.expectEqualStrings("a b", unescapeInto("a\\040b", &room).?);
    var exact: [1]u8 = undefined;
    try std.testing.expectEqualStrings("\xff", unescapeInto("\\377", &exact).?);
}
