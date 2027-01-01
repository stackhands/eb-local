//! Command-line tests for `eb-local --cvmfsexec`.

const std = @import("std");
const build_options = @import("build_options");
const harness = @import("harness.zig");

const io = std.testing.io;
const Fixture = harness.Fixture;
const Pair = [2][]const u8;

const repo = "/cvmfs/software.eessi.io";
const refusal = "eb-local: --cvmfsexec does not enter cvmfsexec again from inside a cvmfsexec namespace\n";
const repeated = "eb-local: --cvmfsexec is repeated\n";

fn expectStderr(run: harness.Run, line: []const u8) !void {
    try harness.expectExit(run, 2);
    try harness.expectEqualBytes(run, run.stderr, line);
    try harness.expectEqualBytes(run, run.stdout, "");
}

fn prepare(fx: *Fixture) ![]const u8 {
    const bin = try fx.path(&.{"cvmfsexec-bin"});
    try std.Io.Dir.cwd().createDirPath(io, bin);
    const link = try fx.path(&.{ "cvmfsexec-bin", "cvmfsexec" });
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(fx.a, build_options.cvmfsexec_double), link, .{});
    for ([_][]const u8{ "CVMFSEXEC", "CVMFSMOUNT", "CVMFSUMOUNT", "CVMFSEXEC_CMDFD", "EB_LOCAL_CVMFSEXEC_ENTERED", "EB_LOCAL_EESSI_EXTEND" }) |name| {
        _ = fx.env.swapRemove(name);
    }
    try fx.env.put("EESSI_CVMFS_REPO", repo);
    try fx.env.put("PATH", bin);
    try fx.env.put("EB_LOCAL_TEST_UID_MAP", try write(fx, "host-uid-map", "0 0 4294967295\n"));
    return bin;
}

fn write(fx: *Fixture, name: []const u8, data: []const u8) ![]const u8 {
    const path = try fx.path(&.{name});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    return path;
}

fn record(fx: *Fixture) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, try fx.path(&.{"cvmfsexec.txt"}), fx.a, .limited(1 << 20));
}

fn forget(fx: *Fixture) !void {
    std.Io.Dir.cwd().deleteFile(io, try fx.path(&.{"cvmfsexec.txt"})) catch {};
}

fn entered(fx: *Fixture) !bool {
    return harness.exists(try fx.path(&.{"cvmfsexec.txt"}));
}

/// The value of `EB_LOCAL_CVMFSEXEC_ENTERED` that the stand-in recorded.
fn recordedMark(fx: *Fixture) ![]const u8 {
    const text = try record(fx);
    const key = "\nentered=";
    const at = (std.mem.indexOf(u8, text, key) orelse return error.TestUnexpectedResult) + key.len;
    const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse return error.TestUnexpectedResult;
    return text[at..end];
}

/// The boot id, user namespace, pid and start time of a recorded mark.
fn markFields(mark: []const u8) ![4][]const u8 {
    var fields: [4][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, mark, ':');
    for (&fields) |*field| field.* = it.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(it.next() == null);
    return fields;
}

fn expectInPlace(fx: *Fixture, overrides: []const Pair) !void {
    const plain = try fx.runTool(&.{"--version"}, overrides);
    const asked = try fx.runTool(&.{ "--cvmfsexec", "--version" }, overrides);
    try harness.expectExit(asked, plain.code);
    try harness.expectEqualBytes(asked, asked.stdout, plain.stdout);
    try harness.expectEqualBytes(asked, asked.stderr, plain.stderr);
    try std.testing.expect(!try entered(fx));
}

test "--cvmfsexec runs the command inside cvmfsexec when CVMFS is absent" {
    var fx = try Fixture.init();
    defer fx.deinit();
    _ = try prepare(&fx);
    const run = try fx.runTool(&.{ "--cvmfsexec", "dev", "--json", "GSL/2.8" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" },
        .{ "CVMFSEXEC_DOUBLE_STATUS", "37" },
    });
    try harness.expectExit(run, 37);
    const self = try harness.absolutePath(fx.a, build_options.suite_exe);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.realPathFileAbsolute(io, self, &buf);
    const mark = try recordedMark(&fx);
    const fields = try markFields(mark);
    try std.testing.expectEqual(@as(usize, 36), fields[0].len);
    const want = try std.fmt.allocPrint(fx.a, "argv=software.eessi.io\nargv=--\nargv={s}\nargv=dev\nargv=--json\nargv=GSL/2.8\nentered={s}\n", .{ buf[0..n], mark });
    try harness.expectEqualBytes(run, try record(&fx), want);
}

test "--cvmfsexec enters from a mountrepo mount and stays in place on a system mount" {
    var fx = try Fixture.init();
    defer fx.deinit();
    _ = try prepare(&fx);
    try expectInPlace(&fx, &.{.{ "EB_LOCAL_TEST_CVMFS_ERRNO", "OK" }});
    try expectInPlace(&fx, &.{.{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ENOTCONN" }});
    const at = try fx.path(&.{ "dist", "cvmfs", "software.eessi.io" });
    try std.Io.Dir.cwd().createDirPath(io, at);
    const run = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "OK" },
        .{ "CONTROL_MOUNT_TARGET", at },
        .{ "CONTROL_FSTYPE", "fuse.cvmfs" },
        .{ "CVMFSEXEC_DOUBLE_STATUS", "5" },
    });
    try harness.expectExit(run, 5);
    try harness.expectIn(run, try record(&fx), "argv=env\nentered=");
}

test "--cvmfsexec refuses to re-enter a namespace" {
    var fx = try Fixture.init();
    defer fx.deinit();
    _ = try prepare(&fx);
    const ids = try write(&fx, "ns-uid-map", "1000 0 1\n");
    const named = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "OK" },
        .{ "EB_LOCAL_TEST_UID_MAP", ids },
        .{ "CONTROL_MOUNT_TARGET", repo },
        .{ "CONTROL_FSTYPE", "fuse.cvmfs" },
        .{ "CVMFSMOUNT", "/opt/cvmfsexec/mountrepo" },
        .{ "CVMFSUMOUNT", "/opt/cvmfsexec/umountrepo" },
        .{ "CVMFSEXEC_CMDFD", "3" },
    });
    try expectStderr(named, refusal);
    const marked = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" },
        .{ "EB_LOCAL_CVMFSEXEC_ENTERED", "1" },
    });
    try expectStderr(marked, refusal);
    const cmdfd = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" },
        .{ "EB_LOCAL_TEST_UID_MAP", ids },
        .{ "CVMFSEXEC_CMDFD", "3" },
    });
    try expectStderr(cmdfd, refusal);
    const twice = try fx.runTool(&.{ "--cvmfsexec", "--cvmfsexec", "env" }, &.{.{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" }});
    try expectStderr(twice, repeated);
    const twice_ns = try fx.runTool(&.{ "--cvmfsexec", "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "OK" },
        .{ "EB_LOCAL_TEST_UID_MAP", ids },
        .{ "CONTROL_MOUNT_TARGET", repo },
        .{ "CONTROL_FSTYPE", "fuse.cvmfs" },
        .{ "CVMFSMOUNT", "/opt/cvmfsexec/mountrepo" },
        .{ "CVMFSUMOUNT", "/opt/cvmfsexec/umountrepo" },
        .{ "CVMFSEXEC_CMDFD", "3" },
    });
    try expectStderr(twice_ns, repeated);
    try std.testing.expect(!try entered(&fx));

    const inner = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" },
        .{ "CVMFSEXEC_DOUBLE_REENTER", "1" },
    });
    try harness.expectExit(inner, 2);
    const said = try std.Io.Dir.cwd().readFileAlloc(io, try fx.path(&.{"cvmfsexec-inner.txt"}), fx.a, .limited(1 << 20));
    try harness.expectEqualBytes(inner, said, refusal);
}

test "CVMFSEXEC_CMDFD on the host uid map still enters" {
    var fx = try Fixture.init();
    defer fx.deinit();
    _ = try prepare(&fx);
    const run = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" },
        .{ "CVMFSEXEC_CMDFD", "3" },
        .{ "CVMFSEXEC_DOUBLE_STATUS", "5" },
    });
    try harness.expectExit(run, 5);
    try harness.expectIn(run, try record(&fx), "argv=env\nentered=");
}

test "--cvmfsexec finds cvmfsexec through CVMFSEXEC and refuses without one" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const bin = try prepare(&fx);
    const empty = try fx.path(&.{"empty-bin"});
    try std.Io.Dir.cwd().createDirPath(io, empty);
    const missing = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" },
        .{ "PATH", empty },
    });
    try harness.expectExit(missing, 2);
    try harness.expectIn(missing, missing.stderr, "cvmfsexec is not on PATH");
    const wrong = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" },
        .{ "CVMFSEXEC", empty },
    });
    try harness.expectExit(wrong, 2);
    try harness.expectIn(wrong, wrong.stderr, "names no cvmfsexec program");
    const checkout = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" },
        .{ "PATH", empty },
        .{ "CVMFSEXEC", bin },
        .{ "CVMFSEXEC_DOUBLE_STATUS", "9" },
    });
    try harness.expectExit(checkout, 9);
    try forget(&fx);
    const program = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{
        .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" },
        .{ "PATH", empty },
        .{ "CVMFSEXEC", try fx.path(&.{ "cvmfsexec-bin", "cvmfsexec" }) },
        .{ "CVMFSEXEC_DOUBLE_STATUS", "11" },
    });
    try harness.expectExit(program, 11);
}

test "without --cvmfsexec an absent CVMFS starts no cvmfsexec" {
    var fx = try Fixture.init();
    defer fx.deinit();
    _ = try prepare(&fx);
    const run = try fx.runTool(&.{"--version"}, &.{.{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" }});
    try harness.expectExit(run, 0);
    try std.testing.expect(!try entered(&fx));
    const help = try fx.runTool(&.{"--help"}, &.{});
    try harness.expectExit(help, 0);
    try harness.expectIn(help, help.stdout, "eb-local --cvmfsexec COMMAND...");
}

test "an inherited cvmfsexec mark counts only under its entry" {
    var fx = try Fixture.init();
    defer fx.deinit();
    _ = try prepare(&fx);
    const absent: Pair = .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" };
    const first = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{absent});
    try harness.expectExit(first, 0);
    const mark = try recordedMark(&fx);
    const f = try markFields(mark);
    try forget(&fx);

    const ns = try std.fmt.parseInt(u64, f[1], 10);
    const moved = try std.fmt.allocPrint(fx.a, "{s}:{d}:{s}:{s}", .{ f[0], ns + 1, f[2], f[3] });
    const held_marks = [_][]const u8{ moved, "garbled", try std.fmt.allocPrint(fx.a, "{s}:x", .{mark}) };
    for (held_marks) |held| {
        try expectStderr(try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{ absent, .{ "EB_LOCAL_CVMFSEXEC_ENTERED", held } }), refusal);
    }
    try std.testing.expect(!try entered(&fx));

    const boot: []const u8 = if (std.mem.eql(u8, f[0], "00000000-0000-4000-8000-000000000000")) "11111111-1111-4111-8111-111111111111" else "00000000-0000-4000-8000-000000000000";
    const elsewhere = try std.fmt.allocPrint(fx.a, "{s}:{s}:{s}:{s}", .{ boot, f[1], f[2], f[3] });
    const sibling = try std.fmt.allocPrint(fx.a, "{s}:{s}:{d}:{s}", .{ f[0], f[1], std.os.linux.getpid(), "18446744073709551615" });
    const lapsed_marks = [_][]const u8{ elsewhere, mark, sibling };
    for (lapsed_marks) |lapsed| {
        const run = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{ absent, .{ "EB_LOCAL_CVMFSEXEC_ENTERED", lapsed }, .{ "CVMFSEXEC_DOUBLE_STATUS", "6" } });
        try harness.expectExit(run, 6);
        const again = try markFields(try recordedMark(&fx));
        try harness.expectEqualBytes(run, again[0], f[0]);
        try harness.expectEqualBytes(run, again[1], f[1]);
        try forget(&fx);
    }
}

test "a bare CVMFSEXEC name absent from the working directory is looked up on PATH" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const bin = try prepare(&fx);
    const double = try harness.absolutePath(fx.a, build_options.cvmfsexec_double);
    const on_path = try std.fs.path.join(fx.a, &.{ bin, "cv-tool" });
    try std.Io.Dir.cwd().symLink(io, double, on_path, .{});
    const absent: Pair = .{ "EB_LOCAL_TEST_CVMFS_ERRNO", "ABSENT" };
    const own: Pair = .{ "CVMFSEXEC_DOUBLE_SELF", "1" };
    const named: Pair = .{ "CVMFSEXEC", "cv-tool" };
    const missing = "eb-local: CVMFSEXEC={s} names no cvmfsexec program\n";

    const found = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{ absent, own, named });
    try harness.expectExit(found, 0);
    try harness.expectIn(found, try record(&fx), try std.fmt.allocPrint(fx.a, "self={s}\n", .{on_path}));
    try forget(&fx);

    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ bin, "sub" }));
    try std.Io.Dir.cwd().symLink(io, double, try std.fs.path.join(fx.a, &.{ bin, "sub", "cv-tool" }), .{});
    const absent_names = [_][]const u8{ "./cv-tool", "sub/cv-tool", "cv-none" };
    for (absent_names) |name| {
        try expectStderr(try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{ absent, .{ "CVMFSEXEC", name } }), try std.fmt.allocPrint(fx.a, missing, .{name}));
    }

    const blocked = try write(&fx, "cv-plain", "not a program\n");
    try harness.chmodPath(blocked, 0o644);
    try std.Io.Dir.cwd().symLink(io, double, try std.fs.path.join(fx.a, &.{ bin, "cv-plain" }), .{});
    try expectStderr(try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{ absent, .{ "CVMFSEXEC", "cv-plain" } }), try std.fmt.allocPrint(fx.a, missing, .{"cv-plain"}));
    try std.testing.expect(!try entered(&fx));

    const here = try fx.path(&.{"cv-tool"});
    try std.Io.Dir.cwd().symLink(io, double, here, .{});
    const local = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{ absent, own, named });
    try harness.expectExit(local, 0);
    try harness.expectIn(local, try record(&fx), try std.fmt.allocPrint(fx.a, "self={s}\n", .{here}));
    try forget(&fx);

    const checkout = try fx.path(&.{"cv-dir"});
    try std.Io.Dir.cwd().createDirPath(io, checkout);
    const within = try fx.path(&.{ "cv-dir", "cvmfsexec" });
    try std.Io.Dir.cwd().symLink(io, double, within, .{});
    try std.Io.Dir.cwd().symLink(io, double, try std.fs.path.join(fx.a, &.{ bin, "cv-dir" }), .{});
    const dir = try fx.runTool(&.{ "--cvmfsexec", "env" }, &.{ absent, own, .{ "CVMFSEXEC", "cv-dir" } });
    try harness.expectExit(dir, 0);
    try harness.expectIn(dir, try record(&fx), try std.fmt.allocPrint(fx.a, "self={s}\n", .{within}));
}
