//! Independent harness for the extend launcher fixes.
//! The `eb` on `PATH` is a Zig program.
//! A program named `bash` records a call and must stay unused.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");

const harness = @import("harness.zig");

const io = std.testing.io;
const Fixture = harness.Fixture;

const base_init =
    \\export EESSI_SOFTWARE_PATH="$EESSI_CVMFS_REPO/versions/2026.06/software/linux/x86_64/amd/zen4"
    \\export EESSI_SITE_SOFTWARE_PATH="$EESSI_CVMFS_REPO/host_injections/2026.06/software/linux/x86_64/amd/zen4"
    \\module() {
    \\    if [ "$1" = load ]; then
    \\        export EASYBUILD_PREFIX="${WORKING_DIR:-/tmp/$USER}/easybuild"
    \\        export EASYBUILD_INSTALLPATH="${FAKE_INSTALLPATH:-${EESSI_USER_INSTALL:-$HOME/eessi}/versions/2026.06/software/linux/x86_64/amd/zen4}"
    \\        return 0
    \\    fi
    \\    return 99
    \\}
    \\
;

fn readAll(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var scratch: [4096]u8 = undefined;
    var reader = file.reader(io, &scratch);
    return reader.interface.allocRemaining(a, .limited(1 << 20));
}

fn exists(path: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, buf[0..path.len :0].ptr, linux.F_OK, 0)) == .SUCCESS;
}

fn machineName(buf: *[64]u8) []const u8 {
    var u: linux.utsname = undefined;
    _ = linux.uname(&u);
    const name = std.mem.sliceTo(&u.machine, 0);
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return buf[0..n];
}

fn prepare(fx: *Fixture) ![]const [2][]const u8 {
    const bin = try fx.path(&.{"launch-bin"});
    try std.Io.Dir.cwd().createDirPath(io, bin);
    const eb = try fx.path(&.{ "launch-bin", "eb" });
    std.Io.Dir.cwd().deleteFile(io, eb) catch {};
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(fx.a, build_options.launch_eb), eb, .{});
    const bash = try fx.path(&.{ "launch-bin", "bash" });
    std.Io.Dir.cwd().deleteFile(io, bash) catch {};
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(fx.a, build_options.bash_recorder), bash, .{});
    const marker = try fx.path(&.{"bash-ran"});
    std.Io.Dir.cwd().deleteFile(io, marker) catch {};
    std.Io.Dir.cwd().deleteFile(io, try fx.path(&.{"eb-ran"})) catch {};
    const old = fx.env.get("PATH") orelse "/usr/bin:/bin";
    const path = try std.fmt.allocPrint(fx.a, "{s}:{s}", .{ bin, old });
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.append(fx.a, .{ "PATH", path });
    try pairs.append(fx.a, .{ "EB_LOCAL_BASH_MARKER", marker });
    try pairs.append(fx.a, .{ "USER", "alice" });
    return pairs.items;
}

fn writeInit(fx: *Fixture, repo_name: []const u8, body: []const u8) ![]const u8 {
    const repo = try fx.path(&.{repo_name});
    const init_dir = try fx.path(&.{ repo_name, "versions", "2026.06", "init", "lmod" });
    try std.Io.Dir.cwd().createDirPath(io, init_dir);
    const init = try fx.path(&.{ repo_name, "versions", "2026.06", "init", "lmod", "bash" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init, .data = body });
    return repo;
}

fn extendPairs(fx: *Fixture, repo: []const u8, user: []const u8) ![]const [2][]const u8 {
    const home = try fx.path(&.{"home"});
    try std.Io.Dir.cwd().createDirPath(io, home);
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, try prepare(fx));
    try pairs.append(fx.a, .{ "EESSI_CVMFS_REPO", repo });
    try pairs.append(fx.a, .{ "EESSI_VERSION", "2026.06" });
    try pairs.append(fx.a, .{ "EESSI_USER_INSTALL", user });
    try pairs.append(fx.a, .{ "HOME", home });
    try pairs.append(fx.a, .{ "SLURM_JOB_ID", "" });
    return pairs.items;
}

test "a root of slash accepts an absolute install path" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const inside = try fx.path(&.{"inside-root"});
    try std.Io.Dir.cwd().createDirPath(io, inside);
    const body = try std.fmt.allocPrint(fx.a, "{s}export FAKE_INSTALLPATH={s}\n", .{ base_init, inside });
    const repo = try writeInit(&fx, "repo-slash", body);
    const pairs = try extendPairs(&fx, repo, "/");
    const run = try fx.runTool(&.{ "eb", "zlib.eb" }, pairs);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "a root of slash still rejects a dotdot install path" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const body = try std.fmt.allocPrint(fx.a, "{s}export FAKE_INSTALLPATH=/opt/../outside\n", .{base_init});
    const repo = try writeInit(&fx, "repo-dot", body);
    const pairs = try extendPairs(&fx, repo, "/");
    const run = try fx.runTool(&.{ "eb", "zlib.eb" }, pairs);
    try std.testing.expectEqual(@as(u8, 2), run.code);
    try std.testing.expect(!exists(try fx.path(&.{"eb-ran"})));
}

test "a root of slash rejects a relative install path" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const body = try std.fmt.allocPrint(fx.a, "{s}export FAKE_INSTALLPATH=relative/software\n", .{base_init});
    const repo = try writeInit(&fx, "repo-rel", body);
    const pairs = try extendPairs(&fx, repo, "/");
    const run = try fx.runTool(&.{ "eb", "zlib.eb" }, pairs);
    try std.testing.expectEqual(@as(u8, 2), run.code);
    try std.testing.expect(!exists(try fx.path(&.{"eb-ran"})));
}

test "the plan-check path is not visible to the extend module or the guard child" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const script = try fx.path(&.{"plan-check"});
    const guard_path = try fx.path(&.{"guard-saw"});
    const script_body = try std.fmt.allocPrint(fx.a,
        \\#!/bin/sh
        \\if [ -n "${{eb_local_plan_check+x}}" ]; then
        \\    printf '%s\n' "$eb_local_plan_check" > '{s}'
        \\else
        \\    printf 'unset\n' > '{s}'
        \\fi
        \\exit 0
    , .{ guard_path, guard_path });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script, .data = script_body });
    try harness.chmodPath(script, 0o755);
    const body = try std.fmt.allocPrint(fx.a, "{s}note-plan-check\n", .{base_init});
    const repo = try writeInit(&fx, "repo-plan", body);
    const user = try fx.path(&.{"user-eessi"});
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, try extendPairs(&fx, repo, user));
    try pairs.append(fx.a, .{ "EB_LOCAL_PLAN_CHECK", script });
    const run = try fx.runTool(&.{ "__extend-launch", "077", "user", "EESSI-extend", "zlib.eb" }, pairs.items);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    const seen = try readAll(fx.a, try fx.path(&.{"plan-seen"}));
    try std.testing.expectEqualStrings("unset\n", seen);
    const guard = try readAll(fx.a, try fx.path(&.{"guard-saw"}));
    try std.testing.expectEqualStrings("unset\n", guard);
    try std.testing.expect(exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "a failed extend load returns the Lmod status and prints stderr" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const body = try std.fmt.allocPrint(fx.a, "{s}load-status 17 module load failed\n", .{base_init});
    const repo = try writeInit(&fx, "repo-status", body);
    const user = try fx.path(&.{"user-eessi"});
    const pairs = try extendPairs(&fx, repo, user);
    const run = try fx.runTool(&.{ "eb", "zlib.eb" }, pairs);
    try std.testing.expectEqual(@as(u8, 17), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, "module load failed") != null);
    try std.testing.expect(!exists(try fx.path(&.{"eb-ran"})));
}

test "a thrown extend load prints the error and returns 1" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const body = try std.fmt.allocPrint(fx.a, "{s}load-throws\n", .{base_init});
    const repo = try writeInit(&fx, "repo-throw", body);
    const user = try fx.path(&.{"user-eessi"});
    const pairs = try extendPairs(&fx, repo, user);
    const run = try fx.runTool(&.{ "eb", "zlib.eb" }, pairs);
    try std.testing.expectEqual(@as(u8, 1), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, "could not load") != null);
    try std.testing.expect(!exists(try fx.path(&.{"eb-ran"})));
}

test "the initial EESSI restore prints stderr and the launch continues" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const body = try std.fmt.allocPrint(fx.a, "{s}restore-stderr restore could not find a collection\n", .{base_init});
    const repo = try writeInit(&fx, "repo-restore", body);
    var mbuf: [64]u8 = undefined;
    const arch = machineName(&mbuf);
    const lmod_dir = try std.fmt.allocPrint(fx.a, "{s}/versions/2026.06/compat/linux/{s}/usr/share/Lmod/libexec", .{ repo, arch });
    try std.Io.Dir.cwd().createDirPath(io, lmod_dir);
    const lmod = try std.fmt.allocPrint(fx.a, "{s}/lmod", .{lmod_dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lmod, .data = "#!/bin/sh\nexit 0\n" });
    try harness.chmodPath(lmod, 0o755);
    const init = try fx.path(&.{ "repo-restore", "versions", "2026.06", "init", "lmod", "bash" });
    const user = try fx.path(&.{"user-eessi"});
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, try extendPairs(&fx, repo, user));
    try pairs.append(fx.a, .{ "EB_LOCAL_TEST_LMOD_BRIDGE", init });
    const run = try fx.runTool(&.{ "eb", "zlib.eb" }, pairs.items);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, "restore could not find a collection") != null);
    try std.testing.expect(exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}
