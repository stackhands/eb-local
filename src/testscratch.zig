//! Unit-test scratch directories.
//! Honors `ZIG_TEST_TMPDIR`, then `TMPDIR`, then `<cwd>/.zig-cache`.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;

const Allocator = std.mem.Allocator;

var seq: std.atomic.Value(u32) = .init(0);

/// Base directory for one test tree. A missing or empty candidate is skipped.
pub fn scratchRoot(buf: *[sys.path_max]u8) []const u8 {
    const process_env = common.env.Env.fromEnvp(std.testing.environ.block.slice.ptr);
    const candidates = [_]?[]const u8{
        process_env.get("ZIG_TEST_TMPDIR"),
        process_env.get("TMPDIR"),
    };
    for (candidates) |maybe| {
        const cand = maybe orelse continue;
        if (cand.len == 0) continue;
        if (fsx.realpath(fsx.cwd, cand, buf)) |real| return real else |_| {}
    }
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = fsx.realpath(fsx.cwd, ".", &cwd_buf) catch ".";
    const cache = std.fmt.bufPrint(buf, "{s}/.zig-cache", .{here}) catch return here;
    var zb: [sys.path_max:0]u8 = undefined;
    if (sys.z(&zb, cache)) |z| {
        _ = linux.mkdirat(fsx.cwd, z.ptr, 0o755);
    } else |_| {}
    return cache;
}

/// `<scratchRoot>/eb-local-TAG-PID-N`, created mode 0755 by `makedirs`.
/// The counter keeps two trees in one process from sharing a path.
pub fn dir(a: Allocator, tag: []const u8) ![]u8 {
    var buf: [sys.path_max]u8 = undefined;
    const base = scratchRoot(&buf);
    const n = seq.fetchAdd(1, .monotonic);
    const path = try std.fmt.allocPrint(a, "{s}/eb-local-{s}-{d}-{d}", .{ base, tag, linux.getpid(), n });
    try common.atomic.makedirs(path);
    return path;
}
