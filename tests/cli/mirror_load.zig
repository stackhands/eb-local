//! Mirror plan loads modules through the Zig Lmod double.
//! The double records `python load` and must not be asked to start a shell.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const harness = @import("harness.zig");

const io = std.testing.io;
const Fixture = harness.Fixture;

const version = "2026.06";

fn layOut(fx: *Fixture) !struct { repo: []u8, arch: []const u8, target: []u8 } {
    const a = fx.a;
    const repo = try fx.path(&.{"repo"});
    const arch = @tagName(builtin.cpu.arch);
    const target = try std.fmt.allocPrint(a, "{s}/intel/icelake", .{arch});
    const versions = try fx.path(&.{ "repo", "versions", version });
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/init", .{versions}));
    const lmod_dir = try std.fmt.allocPrint(a, "{s}/compat/linux/{s}/usr/share/Lmod/libexec", .{ versions, arch });
    try std.Io.Dir.cwd().createDirPath(io, lmod_dir);
    const lmod = try std.fmt.allocPrint(a, "{s}/lmod", .{lmod_dir});
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(a, build_options.lmod_double), lmod, .{});
    const compat = try std.fmt.allocPrint(a, "{s}/compat/linux/{s}", .{ versions, arch });
    for ([_][]const u8{ "var/db/pkg/sys-libs", "usr/lib64", "usr/share/man/man1", "bin" }) |rel| {
        try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/{s}", .{ compat, rel }));
    }
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/var/db/repos/gentoo", .{compat}));
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/var/db/.pkg.portage_lockfile", .{compat}),
        .data = "",
    });
    const tree = try std.fmt.allocPrint(a, "{s}/software/linux/{s}", .{ versions, target });
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/modules/all/EESSI-extend", .{tree}));
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/.lmod/cache", .{tree}));
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/.lmod/lmodrc.lua", .{tree}),
        .data = "-- rc\n",
    });
    try std.Io.Dir.cwd().symLink(io, "/opt/eessi", try fx.path(&.{ "repo", "host_injections" }), .{});
    try std.Io.Dir.cwd().createDirPath(io, try fx.path(&.{ "repo", "defaults", "compat", "etc" }));
    try std.Io.Dir.cwd().symLink(io, "/etc/resolv.conf", try fx.path(&.{ "repo", "defaults", "compat", "etc", "resolv.conf" }), .{});
    return .{ .repo = repo, .arch = arch, .target = target };
}

fn planEnv(repo: []const u8) [2][2][]const u8 {
    return .{
        .{ "EESSI_CVMFS_REPO", repo },
        .{ "EESSI_VERSION", version },
    };
}

fn expectPythonLoad(a: std.mem.Allocator, repo: []const u8, needle: []const u8) !void {
    const log_path = try std.fmt.allocPrint(a, "{s}/mirror-lmod-argv", .{repo});
    const log = try std.Io.Dir.cwd().readFileAlloc(io, log_path, a, .limited(1 << 20));
    var saw = false;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, log, "\n"), '\n');
    while (lines.next()) |line| {
        var tok = std.mem.tokenizeScalar(u8, line, ' ');
        _ = tok.next() orelse return error.Argv;
        try std.testing.expectEqualStrings("python", tok.next() orelse return error.Argv);
        try std.testing.expectEqualStrings("load", tok.next() orelse return error.Argv);
        if (std.mem.indexOf(u8, line, needle) != null) saw = true;
        try std.testing.expect(std.mem.indexOf(u8, line, " bash ") == null);
    }
    try std.testing.expect(saw);
}

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

test "mirror plan loads modules through zig_common.lmod and starts no shell" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a;
    const laid = try layOut(&fx);
    const env = planEnv(laid.repo);
    const run = try fx.runToolBare(&.{ "mirror", "plan", "--target", laid.target, "--module", "foss/2026.1", "--module=FFTW/3.3.10" }, &env);
    try harness.expectExit(run, 0);
    const compat = try std.fmt.allocPrint(a, "versions/{s}/compat/linux/{s}", .{ version, laid.arch });
    const tree = try std.fmt.allocPrint(a, "versions/{s}/software/linux/{s}", .{ version, laid.target });
    var expected = [_][]const u8{
        "defaults",
        "host_injections",
        try std.fmt.allocPrint(a, "init/modules/EESSI/{s}.lua", .{version}),
        try std.fmt.allocPrint(a, "{s}/bin", .{compat}),
        try std.fmt.allocPrint(a, "{s}/usr/lib64", .{compat}),
        try std.fmt.allocPrint(a, "{s}/usr/share/Lmod", .{compat}),
        try std.fmt.allocPrint(a, "{s}/var/db/pkg", .{compat}),
        try std.fmt.allocPrint(a, "versions/{s}/init", .{version}),
        try std.fmt.allocPrint(a, "{s}/.lmod/lmodrc.lua", .{tree}),
        try std.fmt.allocPrint(a, "{s}/modules/all/EESSI-extend", .{tree}),
        try std.fmt.allocPrint(a, "{s}/modules/all/FFTW/3.3.10.lua", .{tree}),
        try std.fmt.allocPrint(a, "{s}/modules/all/foss/2026.1.lua", .{tree}),
        try std.fmt.allocPrint(a, "{s}/software/FFTW/3.3.10", .{tree}),
        try std.fmt.allocPrint(a, "{s}/software/foss/2026.1", .{tree}),
    };
    std.mem.sort([]const u8, &expected, {}, lessStr);
    var text: std.ArrayList(u8) = .empty;
    for (expected) |p| try text.print(a, "{s}\n", .{p});
    try std.testing.expectEqualStrings(text.items, run.stdout);
    try harness.expectIn(run, run.stderr, "14 paths for 1 target(s)");
    try expectPythonLoad(a, laid.repo, "EESSI/2026.06");
    try expectPythonLoad(a, laid.repo, "foss/2026.1");
}

test "mirror plan reports an Lmod load failure from zig_common.lmod" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const laid = try layOut(&fx);
    const env = planEnv(laid.repo);
    const run = try fx.runToolBare(&.{ "mirror", "plan", "--target", laid.target, "--module", "broken/1" }, &env);
    try harness.expectExit(run, 125);
    try harness.expectIn(run, run.stderr, "Lmod could not load");
    try harness.expectIn(run, run.stderr, "cannot be loaded");
    try std.testing.expectEqualStrings("", run.stdout);
    try expectPythonLoad(fx.a, laid.repo, "broken/1");
}
