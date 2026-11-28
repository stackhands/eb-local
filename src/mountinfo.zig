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
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 3 < s.len) {
            const oct = s[i + 1 .. i + 4];
            if (oct[0] >= '0' and oct[0] <= '3' and oct[1] >= '0' and oct[1] <= '7' and oct[2] >= '0' and oct[2] <= '7') {
                const c: u8 = ((oct[0] - '0') << 6) | ((oct[1] - '0') << 3) | (oct[2] - '0');
                try out.append(a, c);
                i += 3;
                continue;
            }
        }
        try out.append(a, s[i]);
    }
    return out.items;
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
}
