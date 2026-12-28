//! `eb-local readiness` and `eb-local-readiness` report the same readiness.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");

const io = std.testing.io;

const Scene = struct {
    a: std.mem.Allocator,
    root: []const u8,
    repo: []const u8,
    local: []const u8,
    mountinfo: []const u8,
    modulepath: []const u8,
};

fn scene(a: std.mem.Allocator) !Scene {
    var stamp: [8]u8 = undefined;
    if (linux.errno(linux.getrandom(&stamp, stamp.len, 0)) != .SUCCESS) return error.Random;
    const made = try std.fmt.allocPrint(a, "/tmp/eb-local-readiness-cli-{d}-{x}", .{ linux.getpid(), std.mem.readInt(u64, &stamp, .little) });
    try std.Io.Dir.createDirAbsolute(io, made, .default_dir);
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.realPathFileAbsolute(io, made, &real_buf);
    const root = try a.dupe(u8, real_buf[0..n]);
    const repo = try std.fs.path.join(a, &.{ root, "eessi" });
    const local = try std.fs.path.join(a, &.{ root, "local" });
    const upstream = try std.fs.path.join(a, &.{ repo, "init", "modules" });
    const modules = try std.fs.path.join(a, &.{ local, "modules" });
    try std.Io.Dir.cwd().createDirPath(io, upstream);
    try std.Io.Dir.cwd().createDirPath(io, modules);
    const mountinfo = try std.fs.path.join(a, &.{ root, "mountinfo" });
    const table = try std.fmt.allocPrint(a, "81 1 0:81 / {s} rw,relatime - cvmfs cvmfs2 rw\n", .{repo});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = mountinfo, .data = table });
    return .{
        .a = a,
        .root = root,
        .repo = repo,
        .local = local,
        .mountinfo = mountinfo,
        .modulepath = try std.fmt.allocPrint(a, "{s}:{s}", .{ modules, upstream }),
    };
}

const Ran = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

fn runWith(s: Scene, argv: []const []const u8) !Ran {
    var env = try std.testing.environ.createMap(s.a);
    _ = env.swapRemove("EB_LOCAL_PREFIX");
    _ = env.swapRemove("EESSI_SITE_SOFTWARE_PREFIX");
    _ = env.swapRemove("EESSI_PROJECT_INSTALL");
    _ = env.swapRemove("EESSI_USER_INSTALL");
    _ = env.swapRemove("EESSI_CVMFS_REPO");
    _ = env.swapRemove("EB_LOCAL_EESSI_EXTEND");
    try env.put("MODULEPATH", s.modulepath);
    try env.put("COLUMNS", "80");
    const ran = try std.process.run(s.a, io, .{
        .argv = argv,
        .environ_map = &env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    return .{
        .code = switch (ran.term) {
            .exited => |c| c,
            else => 255,
        },
        .stdout = ran.stdout,
        .stderr = ran.stderr,
    };
}

test "eb-local readiness and eb-local-readiness print the same readiness" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try scene(a);
    defer std.Io.Dir.cwd().deleteTree(io, s.root) catch {};
    const sub = try runWith(s, &.{ build_options.suite_exe, "readiness", "--repo", s.repo, "--prefix", s.local, "--mountinfo", s.mountinfo });
    const own = try runWith(s, &.{ build_options.readiness_exe, "--repo", s.repo, "--prefix", s.local, "--mountinfo", s.mountinfo });
    const want = try std.fmt.allocPrint(a, "ok   EESSI repository {s} is mounted with cvmfs\nok   local modules precede EESSI on MODULEPATH\n", .{s.repo});
    try std.testing.expectEqual(@as(u8, 0), sub.code);
    try std.testing.expectEqual(@as(u8, 0), own.code);
    try std.testing.expectEqualStrings(want, sub.stdout);
    try std.testing.expectEqualStrings(want, own.stdout);
    try std.testing.expectEqualStrings("", sub.stderr);
    try std.testing.expectEqualStrings("", own.stderr);
}

test "readiness refuses an empty prefix with status 2 through both entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try scene(a);
    defer std.Io.Dir.cwd().deleteTree(io, s.root) catch {};
    const sub = try runWith(s, &.{ build_options.suite_exe, "readiness", "--repo", s.repo, "--prefix", "", "--mountinfo", s.mountinfo });
    const own = try runWith(s, &.{ build_options.readiness_exe, "--repo", s.repo, "--prefix", "", "--mountinfo", s.mountinfo });
    try std.testing.expectEqual(@as(u8, 2), sub.code);
    try std.testing.expectEqual(@as(u8, 2), own.code);
    try std.testing.expectEqualStrings("FAIL --prefix must not be empty\n", sub.stderr);
    try std.testing.expectEqualStrings("FAIL --prefix must not be empty\n", own.stderr);
}

test "readiness help names the entry it was run through" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try scene(a);
    defer std.Io.Dir.cwd().deleteTree(io, s.root) catch {};
    const sub = try runWith(s, &.{ build_options.suite_exe, "readiness", "--help" });
    const own = try runWith(s, &.{ build_options.readiness_exe, "--help" });
    try std.testing.expectEqual(@as(u8, 0), sub.code);
    try std.testing.expectEqual(@as(u8, 0), own.code);
    try std.testing.expect(std.mem.startsWith(u8, sub.stdout, "usage: eb-local readiness [-h] [--repo REPO] [--prefix PREFIX]\n"));
    try std.testing.expect(std.mem.startsWith(u8, own.stdout, "usage: eb-local-readiness [-h] [--repo REPO] [--prefix PREFIX]\n"));
}

test "a two-slash prefix follows CPython commonpath through both entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try scene(a);
    defer std.Io.Dir.cwd().deleteTree(io, s.root) catch {};
    const self = try std.fs.path.join(a, &.{ s.root, "self" });
    const link_name = try std.mem.concatWithSentinel(a, u8, &.{self}, 0);
    const link_target = try std.mem.concatWithSentinel(a, u8, &.{"self"}, 0);
    if (linux.errno(linux.symlinkat(link_target.ptr, linux.AT.FDCWD, link_name.ptr)) != .SUCCESS) return error.Link;
    const extra = try std.fmt.allocPrint(a, "{s}///extra", .{self});
    s.modulepath = try std.fmt.allocPrint(a, "{s}///extra/child", .{self});
    const missed_sub = try runWith(s, &.{ build_options.suite_exe, "readiness", "--repo", s.repo, "--prefix", extra, "--mountinfo", s.mountinfo });
    const missed_own = try runWith(s, &.{ build_options.readiness_exe, "--repo", s.repo, "--prefix", extra, "--mountinfo", s.mountinfo });
    try std.testing.expectEqual(@as(u8, 1), missed_sub.code);
    try std.testing.expectEqual(@as(u8, 1), missed_own.code);
    try std.testing.expectEqualStrings(missed_sub.stdout, missed_own.stdout);
    try std.testing.expect(std.mem.indexOf(u8, missed_sub.stdout, "FAIL no module directory under") != null);
    try std.testing.expectEqualStrings("", missed_sub.stderr);
    try std.testing.expectEqualStrings("", missed_own.stderr);
    const hit_sub = try runWith(s, &.{ build_options.suite_exe, "readiness", "--repo", s.repo, "--prefix", "/extra", "--mountinfo", s.mountinfo });
    const hit_own = try runWith(s, &.{ build_options.readiness_exe, "--repo", s.repo, "--prefix", "/extra", "--mountinfo", s.mountinfo });
    try std.testing.expectEqual(@as(u8, 0), hit_sub.code);
    try std.testing.expectEqual(@as(u8, 0), hit_own.code);
    try std.testing.expectEqualStrings(hit_sub.stdout, hit_own.stdout);
    try std.testing.expect(std.mem.indexOf(u8, hit_sub.stdout, "warn no module directory under") != null);
    try std.testing.expectEqualStrings("", hit_sub.stderr);
    try std.testing.expectEqualStrings("", hit_own.stderr);
}

test "the repository root no longer holds a Python eb-local-readiness" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "eb-local-readiness", "tests/test_readiness_probe.py" }) |name| {
        const path = try std.fs.path.join(a, &.{ build_options.repo_root, name });
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
    }
}
