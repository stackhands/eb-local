//! Doctor's Lmod init probe and mirror's module load.
//! An init file is data: a shell that sourced it would write a marker, and that marker must stay absent.
//! A program named `bash` records a call and must stay unused.
//! `mirror plan` runs a Zig Lmod and applies the python environment `zig_common.lmod` understands.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const build_options = @import("build_options");

const harness = @import("harness.zig");

const io = std.testing.io;
const Fixture = harness.Fixture;

const eessi_defines =
    \\module() {
    \\    return 0
    \\}
    \\
;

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

fn exists(path: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, buf[0..path.len :0].ptr, linux.F_OK, 0)) == .SUCCESS;
}

fn readAll(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var scratch: [4096]u8 = undefined;
    var reader = file.reader(io, &scratch);
    return reader.interface.allocRemaining(a, .limited(1 << 20));
}

fn bashFront(fx: *Fixture) ![]const [2][]const u8 {
    const a = fx.a;
    const bin = try fx.path(&.{"probe-bin"});
    try std.Io.Dir.cwd().createDirPath(io, bin);
    const bash = try fx.path(&.{ "probe-bin", "bash" });
    std.Io.Dir.cwd().deleteFile(io, bash) catch {};
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(a, build_options.bash_recorder), bash, .{});
    const marker = try fx.path(&.{"bash-ran"});
    std.Io.Dir.cwd().deleteFile(io, marker) catch {};
    const old = fx.env.get("PATH") orelse "/usr/bin:/bin";
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.append(a, .{ "PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ bin, old }) });
    try pairs.append(a, .{ "EB_LOCAL_BASH_MARKER", marker });
    try pairs.append(a, .{ "LMOD_CMD", "" });
    try pairs.append(a, .{ "MODULESHOME", "" });
    try pairs.append(a, .{ "MODULEPATH", "" });
    try pairs.append(a, .{ "SLURM_JOB_ID", "" });
    return pairs.items;
}

fn writeExec(path: []const u8, data: []const u8) !void {
    const dir = std.fs.path.dirname(path) orelse return error.NoDir;
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn linkLmod(fx: *Fixture, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const lmod = try std.fs.path.join(fx.a, &.{ dir, "lmod" });
    std.Io.Dir.cwd().deleteFile(io, lmod) catch {};
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(fx.a, build_options.lmod_double), lmod, .{});
}

fn markerLine(a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "printf ran > {s}\n", .{path});
}

fn doctorNamesFirst(fx: *Fixture) !void {
    const a = fx.a;
    const host = try fx.path(&.{"host-first"});
    const host_init = try fx.path(&.{ "host-first", "init", "bash" });
    const host_mark = try fx.path(&.{"host-executed"});
    try writeExec(host_init, try markerLine(a, host_mark));
    try linkLmod(fx, try fx.path(&.{ "host-first", "libexec" }));

    const repo = try fx.path(&.{"eessi-later"});
    const eessi_init = try fx.path(&.{ "eessi-later", "versions", "2026.06", "init", "lmod", "bash" });
    const eessi_mark = try fx.path(&.{"eessi-executed"});
    const eessi_body = try std.mem.concat(a, u8, &.{ try markerLine(a, eessi_mark), eessi_defines });
    try writeExec(eessi_init, eessi_body);

    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(a, try bashFront(fx));
    try pairs.append(a, .{ "LMOD_PKG", host });
    try pairs.append(a, .{ "EESSI_CVMFS_REPO", repo });
    try pairs.append(a, .{ "EESSI_VERSION", "2026.06" });
    const run = try fx.runTool(&.{"doctor"}, pairs.items);
    const want = try std.fmt.allocPrint(a, "info no module command in this shell; builds apply {s}\n", .{host_init});
    try harness.expectIn(run, run.stdout, want);
    try harness.expectNotIn(run, run.stdout, try std.fmt.allocPrint(a, "builds apply {s}", .{eessi_init}));
    try std.testing.expect(!exists(host_mark));
    try std.testing.expect(!exists(eessi_mark));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "doctor names the first init that defines module and does not execute it" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try harness.withoutHostPaths(&fx, &.{ "/etc/profile.d/lmod.sh", "/usr/share/lmod/lmod/init/bash" }, doctorNamesFirst);
}

fn doctorReadsFixture(fx: *Fixture) !void {
    const a = fx.a;
    const host = try fx.path(&.{"host-data"});
    const host_init = try fx.path(&.{ "host-data", "init", "bash" });
    const defined = try fx.path(&.{"defined.sh"});
    const outer_mark = try fx.path(&.{"outer-executed"});
    const inner_mark = try fx.path(&.{"inner-executed"});
    const outer = try std.fmt.allocPrint(a, "printf ran > {s}\n. {s}\n", .{ outer_mark, defined });
    try writeExec(host_init, outer);
    const inner = try std.fmt.allocPrint(a, "printf ran > {s}\nmodule() {{\n    return 0\n}}\n", .{inner_mark});
    try writeExec(defined, inner);

    const repo = try fx.path(&.{"eessi-data"});
    const eessi_init = try fx.path(&.{ "eessi-data", "versions", "2026.06", "init", "lmod", "bash" });
    try writeExec(eessi_init, eessi_defines);

    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(a, try bashFront(fx));
    try pairs.append(a, .{ "LMOD_PKG", host });
    try pairs.append(a, .{ "EESSI_CVMFS_REPO", repo });
    try pairs.append(a, .{ "EESSI_VERSION", "2026.06" });
    const run = try fx.runTool(&.{"doctor"}, pairs.items);
    const want = try std.fmt.allocPrint(a, "info no module command in this shell; builds apply {s}\n", .{host_init});
    try harness.expectIn(run, run.stdout, want);
    try harness.expectNotIn(run, run.stdout, try std.fmt.allocPrint(a, "builds apply {s}", .{eessi_init}));
    try std.testing.expect(!exists(outer_mark));
    try std.testing.expect(!exists(inner_mark));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "doctor reads a sourced fixture init as data" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try harness.withoutHostPaths(&fx, &.{ "/etc/profile.d/lmod.sh", "/usr/share/lmod/lmod/init/bash" }, doctorReadsFixture);
}

fn doctorSkipsUnreadable(fx: *Fixture) !void {
    const a = fx.a;
    const host = try fx.path(&.{"host-closed"});
    const host_init = try fx.path(&.{ "host-closed", "init", "bash" });
    try writeExec(host_init, "module() {\n    return 0\n}\n");
    try linkLmod(fx, try fx.path(&.{ "host-closed", "libexec" }));
    try harness.chmodPath(host_init, 0);

    const repo = try fx.path(&.{"eessi-open"});
    const eessi_init = try fx.path(&.{ "eessi-open", "versions", "2026.06", "init", "lmod", "bash" });
    const eessi_mark = try fx.path(&.{"eessi-open-executed"});
    try writeExec(eessi_init, try std.mem.concat(a, u8, &.{ try markerLine(a, eessi_mark), eessi_defines }));

    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(a, try bashFront(fx));
    try pairs.append(a, .{ "LMOD_PKG", host });
    try pairs.append(a, .{ "EESSI_CVMFS_REPO", repo });
    try pairs.append(a, .{ "EESSI_VERSION", "2026.06" });
    const run = try fx.runTool(&.{"doctor"}, pairs.items);
    const want = try std.fmt.allocPrint(a, "info no module command in this shell; builds apply {s}\n", .{eessi_init});
    try harness.expectIn(run, run.stdout, want);
    try harness.expectNotIn(run, run.stdout, try std.fmt.allocPrint(a, "builds apply {s}", .{host_init}));
    try std.testing.expect(!exists(eessi_mark));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "doctor skips an unreadable init and names the next defining one" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try harness.withoutHostPaths(&fx, &.{ "/etc/profile.d/lmod.sh", "/usr/share/lmod/lmod/init/bash" }, doctorSkipsUnreadable);
}

fn prepareBuild(fx: *Fixture, prelude: []const u8) ![]const [2][]const u8 {
    const a = fx.a;
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(a, try bashFront(fx));
    const eb = try fx.path(&.{ "probe-bin", "eb" });
    std.Io.Dir.cwd().deleteFile(io, eb) catch {};
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(a, build_options.launch_eb), eb, .{});
    try pairs.append(a, .{ "USER", "alice" });
    const file = try fx.path(&.{"prelude.sh"});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = prelude });
    try pairs.append(a, .{ "BASH_ENV", file });
    return pairs.items;
}

test "a test-ops build reads the fixture init as data and starts no bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const marker = try fx.path(&.{"executed-init"});
    const prelude = try std.mem.concat(fx.a, u8, &.{ try markerLine(fx.a, marker), module_fixture });
    const run = try fx.runTool(&.{"recipe.eb"}, try prepareBuild(&fx, prelude));
    try harness.expectExit(run, 0);
    try std.testing.expect(exists(try fx.path(&.{"eb-ran"})));
    try std.testing.expect(!exists(marker));
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

fn mirrorTree(fx: *Fixture) !void {
    const a = fx.a;
    const repo = try fx.path(&.{"mirror-repo"});
    const ver = "2026.06";
    const arch = @tagName(builtin.cpu.arch);
    const target = try std.fmt.allocPrint(a, "{s}/intel/icelake", .{arch});
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "mirror-repo", "versions", ver, "init" }));
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "mirror-repo", "versions", ver, "software", "linux", arch, "intel", "icelake", "modules", "all" }));
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "mirror-repo", "versions", ver, "compat", "linux", arch, "usr", "share", "Lmod", "libexec" }));
    const lmod = try fx.path(&.{ "mirror-repo", "versions", ver, "compat", "linux", arch, "usr", "share", "Lmod", "libexec", "lmod" });
    std.Io.Dir.cwd().deleteFile(io, lmod) catch {};
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(a, build_options.mirror_lmod), lmod, .{});
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(a, try bashFront(fx));
    try pairs.append(a, .{ "EESSI_CVMFS_REPO", repo });
    try pairs.append(a, .{ "EESSI_VERSION", ver });
    const run = try fx.runTool(&.{ "mirror", "plan", "--target", target, "--module", "GCC/13.2.0" }, pairs.items);
    try harness.expectExit(run, 0);
    const lua = try std.fmt.allocPrint(a, "versions/2026.06/software/linux/{s}/intel/icelake/modules/all/GCC/13.2.0.lua", .{arch});
    const root = try std.fmt.allocPrint(a, "versions/2026.06/software/linux/{s}/intel/icelake/GCC", .{arch});
    try harness.expectIn(run, run.stdout, lua);
    try harness.expectIn(run, run.stdout, root);
    const log = try readAll(a, try fx.path(&.{ "mirror-repo", "lmod-argv.txt" }));
    try std.testing.expect(std.mem.indexOf(u8, log, " python load EESSI/2026.06\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, " python load GCC/13.2.0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "bash") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, " -c ") == null);
    try std.testing.expect(!exists(try fx.path(&.{"bash-ran"})));
}

test "mirror plan loads a module through zig_common.lmod and starts no bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try mirrorTree(&fx);
}

fn columnFn(src: []const u8, name: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, src, name) orelse return null;
    if (at != 0 and src[at - 1] != '\n') return null;
    const rest = src[at..];
    const next = std.mem.indexOf(u8, rest[name.len..], "\nfn ") orelse return rest;
    return rest[0 .. name.len + next];
}

test "the probe and the mirror load name no shell" {
    const a = std.testing.allocator;
    const root = try harness.absolutePath(a, build_options.repo_root);
    defer a.free(root);
    const main_path = try std.fs.path.join(a, &.{ root, "src", "main.zig" });
    defer a.free(main_path);
    const main_src = try readAll(a, main_path);
    defer a.free(main_src);
    const probe = columnFn(main_src, "fn initDefinesModule(") orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, probe, "launcher.probeInit") != null);
    try std.testing.expect(std.mem.indexOf(u8, probe, "bash") == null);
    try std.testing.expect(std.mem.indexOf(u8, probe, "proc.run") == null);

    const mirror_path = try std.fs.path.join(a, &.{ root, "src", "mirror.zig" });
    defer a.free(mirror_path);
    const mirror_src = try readAll(a, mirror_path);
    defer a.free(mirror_src);
    const load = columnFn(mirror_src, "fn lmodLoad(") orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, load, "common.lmod.applyOp") != null);
    try std.testing.expect(std.mem.indexOf(u8, load, "bash") == null);
    try std.testing.expect(std.mem.indexOf(u8, load, "proc.run") == null);
    try std.testing.expect(std.mem.indexOf(u8, load, "parseLmodPython") == null);

    const shim_path = try std.fs.path.join(a, &.{ root, "eb-local" });
    defer a.free(shim_path);
    const shim = try readAll(a, shim_path);
    defer a.free(shim);
    try std.testing.expectEqual(@as(usize, 68), std.mem.count(u8, shim, "\n"));
}
