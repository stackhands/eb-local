//! Independent harness for env --json, dev --json and dev --lock.
//! A program named bash records a call and must stay unused.

const std = @import("std");
const build_options = @import("build_options");

const harness = @import("harness.zig");

const io = std.testing.io;
const Fixture = harness.Fixture;

const module_fixture =
    \\module() {
    \\    if [ "$1" = load ]; then
    \\        export EESSI_VERSION=2026.06
    \\        export EESSI_SOFTWARE_SUBDIR=x86_64/amd/zen4
    \\        export ENV_APPLY_MARK=zig-apply
    \\        return 0
    \\    fi
    \\    return 0
    \\}
    \\# LOADEDMODULES
    \\# A shell that sourced this file would run the next line.
    \\bash -c 'printf sourced'
    \\
;

const cargo_linker = "export \"CARGO_TARGET_${_triple_env}_LINKER=${CC:-gcc}\"";
const pure_unset = "unset LD_LIBRARY_PATH LD_PRELOAD LD_AUDIT";

fn readAll(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var scratch: [4096]u8 = undefined;
    var reader = file.reader(io, &scratch);
    return reader.interface.allocRemaining(a, .limited(1 << 20));
}

fn arm(fx: *Fixture, extra: []const [2][]const u8) ![]const [2][]const u8 {
    const bin = try fx.path(&.{"apply-bin"});
    try std.Io.Dir.cwd().createDirPath(io, bin);
    const bash = try fx.path(&.{ "apply-bin", "bash" });
    std.Io.Dir.cwd().deleteFile(io, bash) catch {};
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(fx.a, build_options.bash_recorder), bash, .{});
    const marker = try fx.path(&.{"bash-ran"});
    std.Io.Dir.cwd().deleteFile(io, marker) catch {};
    const prelude = try fx.path(&.{"module-fn.sh"});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = prelude, .data = module_fixture });
    const old = fx.env.get("PATH") orelse "/usr/bin:/bin";
    const path = try std.fmt.allocPrint(fx.a, "{s}:{s}", .{ bin, old });
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.append(fx.a, .{ "PATH", path });
    try pairs.append(fx.a, .{ "EB_LOCAL_BASH_MARKER", marker });
    try pairs.append(fx.a, .{ "EB_LOCAL_TEST_PRELUDE", prelude });
    try pairs.append(fx.a, .{ "LMOD_CMD", "" });
    try pairs.append(fx.a, .{ "SLURM_JOB_ID", "" });
    try pairs.append(fx.a, .{ "HOME", fx.root });
    try pairs.appendSlice(fx.a, extra);
    return pairs.items;
}

fn bashStayed(fx: *Fixture) !void {
    try std.testing.expect(!harness.exists(try fx.path(&.{"bash-ran"})));
}

fn clearBash(fx: *Fixture) !void {
    std.Io.Dir.cwd().deleteFile(io, try fx.path(&.{"bash-ran"})) catch {};
}

fn sourceNamesNoBash(fx: *Fixture) !void {
    const path = try std.fs.path.join(fx.a, &.{ build_options.repo_root, "src", "envapply.zig" });
    const src = try readAll(fx.a, try harness.absolutePath(fx.a, path));
    const bash = "/bin/" ++ "bash";
    try std.testing.expect(std.mem.indexOf(u8, src, bash) == null);
    try std.testing.expect(std.mem.indexOf(u8, module_fixture, "ENV_APPLY_MARK=zig-apply") != null);
}

test "env keeps the caller-shell lines and starts no bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try sourceNamesNoBash(&fx);
    const pairs = try arm(&fx, &.{});
    const first = try fx.runTool(&.{"env"}, pairs);
    try harness.expectExit(first, 0);
    try harness.expectIn(first, first.stdout, "eb_local_apply()");
    try harness.expectIn(first, first.stdout, "eb_local_stack=");
    try harness.expectIn(first, first.stdout, "module load EESSI/2026.06\n");
    try harness.expectNotIn(first, first.stdout, "\"kind\":\"env\"");
    try bashStayed(&fx);
    try clearBash(&fx);
    const second = try fx.runTool(&.{"env"}, pairs);
    try harness.expectExit(second, 0);
    try harness.expectEqualBytes(second, second.stdout, first.stdout);
    try bashStayed(&fx);
}

test "env --json applies the fixture in Zig and starts no bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try arm(&fx, &.{});
    const shell = try fx.runTool(&.{"env"}, pairs);
    try harness.expectExit(shell, 0);
    try bashStayed(&fx);
    try clearBash(&fx);
    const run = try fx.runTool(&.{ "env", "--json" }, pairs);
    try harness.expectExit(run, 0);
    try harness.expectIn(run, run.stdout, "\"schema_version\":1");
    try harness.expectIn(run, run.stdout, "\"kind\":\"env\"");
    try harness.expectIn(run, run.stdout, "\"name\":\"ENV_APPLY_MARK\",\"value\":\"zig-apply\"");
    const install = try std.fmt.allocPrint(fx.a, "\"name\":\"EESSI_USER_INSTALL\",\"value\":\"{s}\"", .{fx.prefix});
    try harness.expectIn(run, run.stdout, install);
    try harness.expectNotIn(run, run.stdout, "eb_local_apply()");
    try harness.expectNotIn(run, run.stdout, "eb_local_stack");
    try bashStayed(&fx);
    try clearBash(&fx);
    const again = try fx.runTool(&.{"env"}, pairs);
    try harness.expectExit(again, 0);
    try harness.expectEqualBytes(again, again.stdout, shell.stdout);
    try bashStayed(&fx);
}

test "dev keeps the caller-shell lines and starts no bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try arm(&fx, &.{});
    const first = try fx.runTool(&.{"dev"}, pairs);
    try harness.expectExit(first, 0);
    try harness.expectIn(first, first.stdout, "eb_local_apply()");
    try harness.expectIn(first, first.stdout, "module load EESSI/2026.06\n");
    try harness.expectIn(first, first.stdout, cargo_linker);
    try harness.expectIn(first, first.stdout, "export LINKER=\"${CC:-gcc}\"");
    try harness.expectNotIn(first, first.stdout, "\"kind\":\"dev\"");
    try bashStayed(&fx);
    try clearBash(&fx);
    const second = try fx.runTool(&.{"dev"}, pairs);
    try harness.expectExit(second, 0);
    try harness.expectEqualBytes(second, second.stdout, first.stdout);
    try bashStayed(&fx);
    try clearBash(&fx);
    const pure = try fx.runTool(&.{ "dev", "--pure" }, pairs);
    try harness.expectExit(pure, 0);
    try harness.expectIn(pure, pure.stdout, "module purge");
    try harness.expectIn(pure, pure.stdout, pure_unset);
    try harness.expectIn(pure, pure.stdout, cargo_linker);
    try bashStayed(&fx);
    try clearBash(&fx);
    const pure_again = try fx.runTool(&.{ "dev", "--pure" }, pairs);
    try harness.expectExit(pure_again, 0);
    try harness.expectEqualBytes(pure_again, pure_again.stdout, pure.stdout);
    try bashStayed(&fx);
}

test "dev --json applies the fixture in Zig and starts no bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try arm(&fx, &.{
        .{ "LD_LIBRARY_PATH", "/tmp/loader" },
        .{ "LD_PRELOAD", "/tmp/preload" },
        .{ "LD_AUDIT", "/tmp/audit" },
    });
    const run = try fx.runTool(&.{ "dev", "--json" }, pairs);
    try harness.expectExit(run, 0);
    try harness.expectIn(run, run.stdout, "\"schema_version\":1");
    try harness.expectIn(run, run.stdout, "\"kind\":\"dev\"");
    try harness.expectIn(run, run.stdout, "\"name\":\"ENV_APPLY_MARK\",\"value\":\"zig-apply\"");
    try harness.expectIn(run, run.stdout, "\"name\":\"EESSI_SOFTWARE_SUBDIR\",\"value\":\"x86_64/amd/zen4\"");
    try harness.expectNotIn(run, run.stdout, "eb_local_apply()");
    try harness.expectNotIn(run, run.stdout, "eb_local_stack");
    try bashStayed(&fx);
    try clearBash(&fx);
    const pure = try fx.runTool(&.{ "dev", "--pure", "--json" }, pairs);
    try harness.expectExit(pure, 0);
    try harness.expectIn(pure, pure.stdout, "\"kind\":\"dev\"");
    try harness.expectIn(pure, pure.stdout, "\"name\":\"ENV_APPLY_MARK\",\"value\":\"zig-apply\"");
    try harness.expectNotIn(pure, pure.stdout, "\"name\":\"LD_LIBRARY_PATH\"");
    try harness.expectNotIn(pure, pure.stdout, "\"name\":\"LD_PRELOAD\"");
    try harness.expectNotIn(pure, pure.stdout, "\"name\":\"LD_AUDIT\"");
    try harness.expectIn(pure, pure.stdout, "\"LD_LIBRARY_PATH\"");
    try harness.expectIn(pure, pure.stdout, "\"LD_PRELOAD\"");
    try harness.expectIn(pure, pure.stdout, "\"LD_AUDIT\"");
    try bashStayed(&fx);
}

test "dev --lock records the Zig environment and starts no bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try arm(&fx, &.{});
    const run = try fx.runTool(&.{ "dev", "--lock" }, pairs);
    try harness.expectExit(run, 0);
    try harness.expectEqualBytes(run, run.stdout, "");
    try harness.expectIn(run, run.stderr, "eb-local.lock");
    const lock_path = try std.fs.path.join(fx.a, &.{ fx.root, "eb-local.lock" });
    const lock = try readAll(fx.a, lock_path);
    try std.testing.expect(std.mem.indexOf(u8, lock, "\"schema_version\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, lock, "\"kind\":\"dev-lock\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lock, "\"cpu_target\":\"x86_64/amd/zen4\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lock, "\"eessi_version\":\"2026.06\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lock, "\"EESSI/2026.06\"") != null);
    try bashStayed(&fx);
}
