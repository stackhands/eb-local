//! Independent harness for `extendInside` and `extendBelow`.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Check = *const fn (Allocator, []const u8, []const u8) bool;

/// The testing allocator fails this call when `inside` or `below` does not free a formatted prefix.
pub fn check(inside: Check, below: Check) !void {
    const a = std.testing.allocator;
    try std.testing.expect(inside(a, "/", "/home/alice/eessi/versions/2026.06"));
    try std.testing.expect(inside(a, "/", "/"));
    try std.testing.expect(!inside(a, "/", "relative/eessi"));
    try std.testing.expect(!inside(a, "/", ""));
    try std.testing.expect(below(a, "/", "/usr/bin/eb"));
    try std.testing.expect(!below(a, "/", "/"));
    try std.testing.expect(!below(a, "/", ""));

    try std.testing.expect(inside(a, "/home/alice/eessi", "/home/alice/eessi"));
    try std.testing.expect(inside(a, "/home/alice/eessi", "/home/alice/eessi/versions"));
    try std.testing.expect(!inside(a, "/home/alice/eessi", "/home/alice/eessi-old"));
    try std.testing.expect(!inside(a, "/home/alice/eessi", "/home/alice"));
    try std.testing.expect(!below(a, "/home/alice/eessi", "/home/alice/eessi"));
    try std.testing.expect(below(a, "/home/alice/eessi", "/home/alice/eessi/versions"));
    try std.testing.expect(!below(a, "/home/alice/eessi", "/home/alice/eessi-old"));

    try std.testing.expect(inside(a, "/opt/software/", "/opt/software/"));
    try std.testing.expect(inside(a, "/opt/software/", "/opt/software/pkg"));
    try std.testing.expect(!inside(a, "/opt/software/", "/opt/software"));
    try std.testing.expect(!below(a, "/opt/software/", "/opt/software/pkg"));
    try std.testing.expect(below(a, "/opt/software", "/opt/software/pkg"));

    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const root = try std.fmt.allocPrint(a, "/opt/root-{d}", .{i});
        defer a.free(root);
        const child = try std.fmt.allocPrint(a, "{s}/pkg", .{root});
        defer a.free(child);
        const sibling = try std.fmt.allocPrint(a, "{s}-old", .{root});
        defer a.free(sibling);
        try std.testing.expect(inside(a, root, root));
        try std.testing.expect(inside(a, root, child));
        try std.testing.expect(!inside(a, root, sibling));
        try std.testing.expect(!below(a, root, root));
        try std.testing.expect(below(a, root, child));
        try std.testing.expect(!below(a, root, sibling));
    }
}
