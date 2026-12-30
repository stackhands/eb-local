//! Independent harness for the build launcher and the extend launcher.
//! The `eb` on `PATH` is a Zig program.
//! A program named `bash` records a call and must stay unused.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");

const harness = @import("harness.zig");

const io = std.testing.io;
const Fixture = harness.Fixture;

const module_fixture =
    \\module() {
    \\    if [ "$1" = load ]; then
    \\        export TMPDIR=/scratch/module
    \\        export EASYBUILD_INSTALLPATH="${EESSI_USER_INSTALL:-${EESSI_PROJECT_INSTALL:-$HOME/eessi}}/versions/2026.06/software/linux/x86_64/amd/zen4"
    \\        export EASYBUILD_PREFIX="${WORKING_DIR:-/tmp/$USER}/easybuild"
    \\        return 0
    \\    fi
    \\    return 99
    \\}
    \\
;

const extend_init =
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

fn field(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > name.len and std.mem.startsWith(u8, line, name) and line[name.len] == '=')
            return line[name.len + 1 ..];
    }
    return null;
}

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

fn prepare(fx: *Fixture, prelude: ?[]const u8) ![]const [2][]const u8 {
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
    if (prelude) |text| {
        const file = try fx.path(&.{"prelude.sh"});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = text });
        try pairs.append(fx.a, .{ "BASH_ENV", file });
    }
    return pairs.items;
}

test "a build restores the workspace and stays inside the checked tree" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try prepare(&fx, module_fixture);
    const run = try fx.runTool(&.{"recipe.eb"}, pairs);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    const record = try readAll(fx.a, try fx.path(&.{"launch-eb.txt"}));
    const tmp = field(record, "TMPDIR").?;
    try std.testing.expect(std.mem.indexOf(u8, tmp, fx.job) != null);
    try std.testing.expect(!std.mem.eql(u8, tmp, "/scratch/module"));
    const install = field(record, "EASYBUILD_INSTALLPATH").?;
    const versions = try std.fmt.allocPrint(fx.a, "{s}/versions/", .{fx.prefix});
    try std.testing.expect(std.mem.startsWith(u8, install, versions));
    try std.testing.expect(exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
    try std.testing.expectEqualStrings("recipe.eb", field(record, "argv").?);
}

test "an extend load uses the user umask and does not start bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const repo = try fx.path(&.{"repo"});
    const init = try fx.path(&.{ "repo", "versions", "2026.06", "init", "lmod", "bash" });
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "repo", "versions", "2026.06", "init", "lmod" }));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init, .data = extend_init });
    const home = try fx.path(&.{"home"});
    try std.Io.Dir.cwd().createDirPath(io, home);
    const user = try fx.path(&.{"user-eessi"});
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, try prepare(&fx, null));
    try pairs.append(fx.a, .{ "EESSI_CVMFS_REPO", repo });
    try pairs.append(fx.a, .{ "EESSI_VERSION", "2026.06" });
    try pairs.append(fx.a, .{ "EESSI_USER_INSTALL", user });
    try pairs.append(fx.a, .{ "HOME", home });
    try pairs.append(fx.a, .{ "SLURM_JOB_ID", "" });
    const run = try fx.runTool(&.{ "eb", "zlib.eb" }, pairs.items);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    const record = try readAll(fx.a, try fx.path(&.{"launch-eb.txt"}));
    try std.testing.expectEqualStrings("77", field(record, "umask").?);
    const install = field(record, "EASYBUILD_INSTALLPATH").?;
    const versions = try std.fmt.allocPrint(fx.a, "{s}/versions/", .{user});
    try std.testing.expect(std.mem.startsWith(u8, install, versions));
    try std.testing.expect(exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "an install path outside the checked tree does not run eb" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const repo = try fx.path(&.{"repo-out"});
    const init = try fx.path(&.{ "repo-out", "versions", "2026.06", "init", "lmod", "bash" });
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "repo-out", "versions", "2026.06", "init", "lmod" }));
    const outside = try std.fmt.allocPrint(fx.a, "{s}\nexport FAKE_INSTALLPATH=/outside/not-a-tree\n", .{extend_init});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init, .data = outside });
    const home = try fx.path(&.{"home"});
    try std.Io.Dir.cwd().createDirPath(io, home);
    const user = try fx.path(&.{"user-eessi"});
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, try prepare(&fx, null));
    try pairs.append(fx.a, .{ "EESSI_CVMFS_REPO", repo });
    try pairs.append(fx.a, .{ "EESSI_USER_INSTALL", user });
    try pairs.append(fx.a, .{ "HOME", home });
    try pairs.append(fx.a, .{ "SLURM_JOB_ID", "" });
    const run = try fx.runTool(&.{ "eb", "zlib.eb" }, pairs.items);
    try std.testing.expectEqual(@as(u8, 2), run.code);
    try std.testing.expect(!exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "explain prints the shell replay and runs nothing" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const home = try fx.path(&.{"home"});
    try std.Io.Dir.cwd().createDirPath(io, home);
    const user = try fx.path(&.{"user-eessi"});
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, try prepare(&fx, null));
    try pairs.append(fx.a, .{ "EESSI_USER_INSTALL", user });
    try pairs.append(fx.a, .{ "HOME", home });
    try pairs.append(fx.a, .{ "SLURM_JOB_ID", "" });
    const run = try fx.runTool(&.{ "--explain", "eb", "zlib.eb" }, pairs.items);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "set -eo pipefail") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "exec eb") != null);
    try std.testing.expect(!exists(try fx.path(&.{"eb-ran"})));
}

test "two install variables are refused" {
    var fx = try Fixture.init();
    defer fx.deinit();
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, try prepare(&fx, null));
    try pairs.append(fx.a, .{ "EESSI_USER_INSTALL", "/x" });
    try pairs.append(fx.a, .{ "EESSI_PROJECT_INSTALL", "/y" });
    try pairs.append(fx.a, .{ "SLURM_JOB_ID", "" });
    const run = try fx.runTool(&.{ "eb", "zlib.eb" }, pairs.items);
    try std.testing.expectEqual(@as(u8, 3), run.code);
    try std.testing.expect(!exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "eb-local stays the delegation shim and the launcher names no shell" {
    const root = try harness.absolutePath(std.testing.allocator, build_options.repo_root);
    defer std.testing.allocator.free(root);
    const shim_path = try std.fs.path.join(std.testing.allocator, &.{ root, "eb-local" });
    defer std.testing.allocator.free(shim_path);
    const shim = try readAll(std.testing.allocator, shim_path);
    defer std.testing.allocator.free(shim);
    try std.testing.expectEqual(@as(usize, 68), std.mem.count(u8, shim, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, shim, "# eb-local POSIX delegation shim\n") != null);
    const src_path = try std.fs.path.join(std.testing.allocator, &.{ root, "src", "launcher.zig" });
    defer std.testing.allocator.free(src_path);
    const src = try readAll(std.testing.allocator, src_path);
    defer std.testing.allocator.free(src);
    const profile = "--" ++ "noprofile";
    const bridge = "bridge_" ++ "script";
    const bash = "/bin/" ++ "bash";
    try std.testing.expect(std.mem.indexOf(u8, src, profile) == null);
    try std.testing.expect(std.mem.indexOf(u8, src, bridge) == null);
    try std.testing.expect(std.mem.indexOf(u8, src, bash) == null);
}

test "a refused EESSI version is an absent Lmod init for a build and for doctor" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withoutHostPaths(&outer, &.{ "/etc/profile.d/lmod.sh", "/usr/share/lmod" }, struct {
        fn body(fx: *Fixture) !void {
            const repo = try fx.path(&.{"repo"});
            const init = try fx.path(&.{ "repo", "versions", "2026.06", "init", "lmod", "bash" });
            try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(init).?);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init, .data = extend_init });
            const host = try fx.path(&.{"no-lmod"});
            const tools = try harness.privateTools(fx.a, try fx.path(&.{"tools"}), &harness.private_tool_names);
            const pairs = [_][2][]const u8{
                .{ "PATH", tools },
                .{ "LMOD_PKG", host },
                .{ "LMOD_CMD", "" },
                .{ "MODULESHOME", "" },
                .{ "EESSI_CVMFS_REPO", repo },
                .{ "EESSI_VERSION", ".2026" },
                .{ "SLURM_JOB_ID", "" },
            };
            const build = try fx.runTool(&.{"recipe.eb"}, &pairs);
            try harness.expectExit(build, 1);
            const listed = try std.fmt.allocPrint(fx.a, "eb-local: no module command found; none of {s}/init/bash, absent or /etc/profile.d/lmod.sh defined one\n", .{host});
            try harness.expectIn(build, build.stderr, listed);
            try harness.expectNotIn(build, build.stderr, init);
            const doctor = try fx.runTool(&.{"doctor"}, &pairs);
            const named = try std.fmt.allocPrint(fx.a, "none of {s}/init/bash, absent or /etc/profile.d/lmod.sh", .{host});
            try harness.expectIn(doctor, doctor.stdout, named);
            const applies = try std.fmt.allocPrint(fx.a, "builds apply {s}", .{init});
            try harness.expectNotIn(doctor, doctor.stdout, applies);
            const replay = try fx.runTool(&.{ "--explain", "recipe.eb" }, &pairs);
            try harness.expectIn(replay, replay.stdout, "eb_local_tried_1=${eb_local_first:-absent}");
            try harness.expectIn(replay, replay.stdout, "eb_local_tried_2=${eb_local_second:-absent}");
            try harness.expectIn(replay, replay.stdout, "eb_local_tried_3=${eb_local_profile_init:-absent}");
            try harness.expectIn(replay, replay.stdout, "none of ${eb_local_tried_1:-absent}, ${eb_local_tried_2:-absent} or ${eb_local_tried_3:-absent} defined one");
            try harness.expectNotIn(replay, replay.stdout, "eb_local_eessi_init=absent");
        }
    }.body);
}

fn doctorLmodProbe(fx: *Fixture) !void {
    const a = fx.a;
    const repo = try fx.path(&.{"repo"});
    const init = try fx.path(&.{ "repo", "versions", "2026.06", "init", "lmod", "bash" });
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "repo", "versions", "2026.06", "init", "lmod" }));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init, .data = extend_init });
    const host_init = try fx.path(&.{ "no-lmod", "init", "bash" });
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "no-lmod", "init" }));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = host_init, .data = "true\n" });
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(a, try prepare(fx, null));
    try pairs.append(a, .{ "EESSI_CVMFS_REPO", repo });
    try pairs.append(a, .{ "EESSI_VERSION", "2026.06" });
    try pairs.append(a, .{ "LMOD_PKG", try fx.path(&.{"no-lmod"}) });
    try pairs.append(a, .{ "LMOD_CMD", "" });
    try pairs.append(a, .{ "MODULESHOME", "" });
    try pairs.append(a, .{ "MODULEPATH", "" });
    try pairs.append(a, .{ "SLURM_JOB_ID", "" });
    const run = try fx.runTool(&.{"doctor"}, pairs.items);
    const want = try std.fmt.allocPrint(a, "info no module command in this shell; builds apply {s}\n", .{init});
    try harness.expectIn(run, run.stdout, want);
    const host_line = try std.fmt.allocPrint(a, "builds apply {s}", .{host_init});
    try harness.expectNotIn(run, run.stdout, host_line);
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "doctor names the EESSI init that defines module and starts no bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try harness.withoutHostPaths(&fx, &.{ "/etc/profile.d/lmod.sh", "/usr/share/lmod/lmod/init/bash" }, doctorLmodProbe);
}

fn doctorHostLmod(fx: *Fixture) !void {
    const a = fx.a;
    const host_init = try fx.path(&.{ "host-lmod", "init", "bash" });
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "host-lmod", "init" }));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = host_init, .data = "true\n" });
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "host-lmod", "libexec" }));
    const lmod = try fx.path(&.{ "host-lmod", "libexec", "lmod" });
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(a, build_options.lmod_double), lmod, .{});
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(a, try prepare(fx, null));
    try pairs.append(a, .{ "LMOD_PKG", try fx.path(&.{"host-lmod"}) });
    try pairs.append(a, .{ "LMOD_CMD", "" });
    try pairs.append(a, .{ "MODULESHOME", "" });
    try pairs.append(a, .{ "MODULEPATH", "" });
    try pairs.append(a, .{ "SLURM_JOB_ID", "" });
    const run = try fx.runTool(&.{"doctor"}, pairs.items);
    const want = try std.fmt.allocPrint(a, "info no module command in this shell; builds apply {s}\n", .{host_init});
    try harness.expectIn(run, run.stdout, want);
    try harness.expectNotIn(run, run.stdout, "defined one");
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "doctor names the host Lmod init beside Lmod and starts no bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try harness.withoutHostPaths(&fx, &.{ "/etc/profile.d/lmod.sh", "/usr/share/lmod/lmod/init/bash" }, doctorHostLmod);
}
