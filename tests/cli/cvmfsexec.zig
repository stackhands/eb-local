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
    const want = try std.fmt.allocPrint(fx.a, "argv=software.eessi.io\nargv=--\nargv={s}\nargv=dev\nargv=--json\nargv=GSL/2.8\nentered=1\n", .{buf[0..n]});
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
    try harness.expectIn(run, try record(&fx), "argv=env\nentered=1\n");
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
    try harness.expectIn(run, try record(&fx), "argv=env\nentered=1\n");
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
