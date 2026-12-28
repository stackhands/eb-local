//! The release hook builds this tree and then runs `zig-out/bin/eb-local`.
//! A fake `zig` on `PATH` writes that binary, so the test does not rebuild the project.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const harness = @import("harness.zig");

const io = std.testing.io;

const tree_out = "tree\n__site\nrelease-prepare\n1.2.3\n";
const build_out = "zig build output\n";

const fake_zig =
    \\#!/bin/sh
    \\[ "$1" = "build" ] || exit 91
    \\[ "$2" = "--prefix" ] || exit 92
    \\printf 'zig build output\n'
    \\if [ "${FAKE_ZIG_FAIL-}" = 1 ]; then
    \\    exit 7
    \\fi
    \\mkdir -p "$3/bin"
    \\cat > "$3/bin/eb-local" <<'BIN'
    \\#!/bin/sh
    \\printf 'tree\n'
    \\for arg in "$@"; do
    \\    printf '%s\n' "$arg"
    \\done
    \\exit 0
    \\BIN
    \\chmod 755 "$3/bin/eb-local"
;

const Case = struct {
    stale: bool = false,
    path_binary: bool = false,
    named: bool = false,
    with_zig: bool = true,
    fail: bool = false,
    by_name: bool = false,
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

test "an absent binary is built from this tree" {
    try check(.{ .code = 0, .stdout = tree_out, .stderr = build_out });
}

test "a stale binary is rebuilt" {
    try check(.{ .stale = true, .code = 0, .stdout = tree_out, .stderr = build_out });
}

test "a PATH binary is not used" {
    try check(.{ .path_binary = true, .code = 0, .stdout = tree_out, .stderr = build_out });
}

test "a named EB_LOCAL_SITE_BIN or EB_LOCAL_BIN is not used" {
    try check(.{ .named = true, .code = 0, .stdout = tree_out, .stderr = build_out });
}

test "a hook run by name from tools/ builds this tree" {
    try check(.{ .stale = true, .by_name = true, .code = 0, .stdout = tree_out, .stderr = build_out });
}

test "a missing zig stops with 127" {
    try check(.{
        .stale = true,
        .with_zig = false,
        .code = 127,
        .stdout = "",
        .stderr = "release-prepare: zig not found\n",
    });
}

test "a failed build stops with the build status 7" {
    try check(.{
        .stale = true,
        .fail = true,
        .code = 7,
        .stdout = "",
        .stderr = build_out,
    });
}

fn check(case: Case) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tempRoot(a);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const tools = try join(a, root, "tools");
    const fake = try join(a, root, "fake");
    const other = try join(a, root, "other");
    try std.Io.Dir.cwd().createDirPath(io, tools);
    try std.Io.Dir.cwd().createDirPath(io, fake);
    try std.Io.Dir.cwd().createDirPath(io, other);

    const shim_src = try std.fs.path.join(a, &.{ build_options.repo_root, "tools/release-prepare" });
    const shim_bytes = try std.Io.Dir.cwd().readFileAlloc(io, shim_src, a, .limited(1 << 20));
    const shim = try join(a, tools, "release-prepare");
    try writeExe(shim, shim_bytes);

    if (case.with_zig) try writeExe(try join(a, fake, "zig"), fake_zig);
    if (case.stale) try writeExe(try join(a, root, "zig-out/bin/eb-local"), try labeled(a, "stale"));
    if (case.path_binary) try writeExe(try join(a, other, "eb-local"), try labeled(a, "other"));
    const named = try join(a, other, "named-eb-local");
    if (case.named) try writeExe(named, try labeled(a, "other"));

    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("EB_LOCAL_SITE_BIN");
    _ = env.swapRemove("EB_LOCAL_BIN");
    _ = env.swapRemove("FAKE_ZIG_FAIL");
    const host_tools = try harness.privateTools(a, try join(a, root, "host-tools"), &.{ "bash", "env", "chmod", "mkdir", "cat", "readlink" });
    const path = if (!case.with_zig)
        other
    else if (case.named)
        try std.fmt.allocPrint(a, "{s}:{s}", .{ fake, host_tools })
    else
        try std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ fake, other, host_tools });
    try env.put("PATH", path);
    if (case.fail) try env.put("FAKE_ZIG_FAIL", "1");
    if (case.named) {
        try env.put("EB_LOCAL_SITE_BIN", named);
        try env.put("EB_LOCAL_BIN", named);
    }

    const ran = try std.process.run(a, io, .{
        .argv = if (case.by_name) &.{ "/bin/sh", "release-prepare", "1.2.3" } else &.{ shim, "1.2.3" },
        .cwd = .{ .path = if (case.by_name) tools else root },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    if (code != case.code) {
        std.debug.print("code {d}\nstdout={s}\nstderr={s}\n", .{ code, ran.stdout, ran.stderr });
    }
    try std.testing.expectEqual(case.code, code);
    try std.testing.expectEqualStrings(case.stdout, ran.stdout);
    try std.testing.expectEqualStrings(case.stderr, ran.stderr);
}

fn labeled(a: std.mem.Allocator, label: []const u8) ![]u8 {
    return std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\printf '{s}\n'
        \\for arg in "$@"; do
        \\    printf '%s\n' "$arg"
        \\done
        \\exit 0
        \\
    , .{label});
}

fn writeExe(path: []const u8, text: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    try harness.chmodPath(path, 0o755);
}

fn join(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ dir, name });
}

fn tempRoot(a: std.mem.Allocator) ![]u8 {
    var stamp: [8]u8 = undefined;
    const got = linux.getrandom(&stamp, stamp.len, 0);
    if (linux.errno(got) != .SUCCESS or got != stamp.len) return error.Random;
    var hex_buf: [16]u8 = undefined;
    const charset = "0123456789abcdef";
    for (stamp, 0..) |byte, i| {
        hex_buf[i * 2] = charset[byte >> 4];
        hex_buf[i * 2 + 1] = charset[byte & 0xf];
    }
    const name = try std.fmt.allocPrint(a, "/tmp/eb-local-release-{d}-{s}", .{ linux.getpid(), hex_buf });
    try std.Io.Dir.createDirAbsolute(io, name, .default_dir);
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.realPathFileAbsolute(io, name, &real_buf);
    return a.dupe(u8, real_buf[0..n]);
}
