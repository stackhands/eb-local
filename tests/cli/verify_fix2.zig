//! Independent harness for the extend prefix replay and the explain banners.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");

const harness = @import("harness.zig");

const io = std.testing.io;
const Fixture = harness.Fixture;

fn exists(path: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, buf[0..path.len :0].ptr, linux.F_OK, 0)) == .SUCCESS;
}

fn prepare(fx: *Fixture) ![]const [2][]const u8 {
    const bin = try fx.path(&.{"replay-bin"});
    try std.Io.Dir.cwd().createDirPath(io, bin);
    const eb = try fx.path(&.{ "replay-bin", "eb" });
    std.Io.Dir.cwd().deleteFile(io, eb) catch {};
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(fx.a, build_options.launch_eb), eb, .{});
    const bash = try fx.path(&.{ "replay-bin", "bash" });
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

const clean_bash = "\n# The shell replay runs in a clean bash (no profile, no rc file):\n";

fn scriptAfterSet(stdout: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, stdout, "\nset --") orelse return null;
    return stdout[at..];
}

test "explain eb names the Zig launcher and assigns the plan check after module load" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const home = try fx.path(&.{"home"});
    try std.Io.Dir.cwd().createDirPath(io, home);
    const user = try fx.path(&.{"user-eessi"});
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, try prepare(&fx));
    try pairs.append(fx.a, .{ "EESSI_USER_INSTALL", user });
    try pairs.append(fx.a, .{ "HOME", home });
    try pairs.append(fx.a, .{ "SLURM_JOB_ID", "" });
    const run = try fx.runTool(&.{ "--explain", "eb", "zlib.eb" }, pairs.items);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.startsWith(u8, run.stdout, "# eb-local --explain eb: eb-local eb runs the Zig launcher. The printed text is a shell replay of that launcher"));
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, clean_bash) != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "$SCRIPT") == null);
    const script = scriptAfterSet(run.stdout) orelse return error.MissingScript;
    const load_at = std.mem.indexOf(u8, script, "module load \"$extend_module\"") orelse return error.MissingLoad;
    const plan_at = std.mem.indexOf(u8, script, "\neb_local_plan_check=$eb_frozen_plan\n") orelse return error.MissingPlan;
    try std.testing.expect(load_at < plan_at);
    try std.testing.expect(std.mem.indexOf(u8, script[0..load_at], "eb_local_plan_check=") == null);
    try std.testing.expect(!exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "explain build names the Zig launcher and prints a shell replay" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try prepare(&fx);
    const run = try fx.runTool(&.{ "--explain", "recipe.eb" }, pairs);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.startsWith(u8, run.stdout, "# eb-local --explain: a build runs the Zig launcher. The printed text is a shell replay of that launcher"));
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "The build itself runs this program's Zig launcher. The shell replay below takes the same steps.") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, clean_bash) != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "$SCRIPT") == null);
    try std.testing.expect(scriptAfterSet(run.stdout) != null);
    try std.testing.expect(!exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "help says a build and eb-local eb print a shell replay of the Zig launcher" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try prepare(&fx);
    const run = try fx.runTool(&.{"--help"}, pairs);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "a shell replay of the Zig launcher a build runs") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "a shell replay of the Zig launcher eb-local eb runs; runs nothing") != null);
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}
