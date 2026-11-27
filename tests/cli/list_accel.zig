const std = @import("std");

const harness = @import("harness.zig");

const io = std.testing.io;
const Fixture = harness.Fixture;

fn install(fx: *Fixture, tree: []const u8, module: []const u8) !void {
    const slash = std.mem.indexOfScalar(u8, module, '/') orelse return error.BadModule;
    const name = module[0..slash];
    const version = module[slash + 1 ..];
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ tree, "software", name, version }));
    const lua_dir = try std.fs.path.join(fx.a, &.{ tree, "modules", "all", name });
    try std.Io.Dir.cwd().createDirPath(io, lua_dir);
    const lua = try std.fmt.allocPrint(fx.a, "{s}/{s}.lua", .{ lua_dir, version });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lua, .data = "-- m\n" });
}

fn expectWords(got: []const []const u8, want: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

const TargetJson = struct { label: []const u8, here: bool };
const ModuleJson = struct { name: []const u8, built: []const bool };

test "list includes an accelerator overlay and selects the loaded target" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const cpu = try std.fs.path.join(fx.a, &.{ fx.prefix, "versions", "2026.06", "software", "linux", "x86_64", "amd", "zen4" });
    const accel = try std.fs.path.join(fx.a, &.{ cpu, "accel", "nvidia", "cc90" });
    try install(&fx, cpu, "GSL/2.8");
    try install(&fx, cpu, "pigz/2.8");
    try install(&fx, accel, "CUDA/12.0");
    try install(&fx, accel, "GSL/2.8");

    const plain = try fx.runToolBare(&.{"list"}, &.{});
    try harness.expectExit(plain, 0);
    try harness.expectIn(plain, plain.stdout, "3 module(s) for 2 CPU target(s)");
    const plain_lines = try harness.stdoutLines(fx.a, plain.stdout);
    try expectWords(try harness.words(fx.a, plain_lines[1]), &.{ "MODULE", "zen4", "cc90" });
    try harness.expectIn(plain, plain.stdout, "CUDA/12.0");

    const cpu_node = try fx.runToolBare(&.{"list"}, &.{
        .{ "EESSI_VERSION", "2026.06" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
    });
    try harness.expectExit(cpu_node, 0);
    const cpu_lines = try harness.stdoutLines(fx.a, cpu_node.stdout);
    try expectWords(try harness.words(fx.a, cpu_lines[1]), &.{ "MODULE", "zen4*", "cc90" });
    try harness.expectIn(cpu_node, cpu_node.stdout, "Not built for this node's target, x86_64/amd/zen4 (*): CUDA/12.0.");

    const gpu = try fx.runToolBare(&.{ "list", "--json" }, &.{
        .{ "EESSI_VERSION", "2026.06" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
        .{ "EESSI_ACCELERATOR_TARGET", "accel/nvidia/cc90/" },
    });
    try harness.expectExit(gpu, 0);
    const Doc = struct {
        node_target: []const u8,
        targets: []const TargetJson,
        modules: []const ModuleJson,
        missing_on_node: []const []const u8,
    };
    const parsed = try std.json.parseFromSlice(Doc, fx.a, gpu.stdout, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("x86_64/amd/zen4/accel/nvidia/cc90", parsed.value.node_target);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.targets.len);
    try std.testing.expectEqualStrings("zen4", parsed.value.targets[0].label);
    try std.testing.expect(!parsed.value.targets[0].here);
    try std.testing.expectEqualStrings("cc90", parsed.value.targets[1].label);
    try std.testing.expect(parsed.value.targets[1].here);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.modules.len);
    try std.testing.expectEqualStrings("CUDA/12.0", parsed.value.modules[0].name);
    try std.testing.expectEqualStrings("GSL/2.8", parsed.value.modules[1].name);
    try std.testing.expectEqualStrings("pigz/2.8", parsed.value.modules[2].name);
    try std.testing.expectEqualSlices(bool, &.{ false, true }, parsed.value.modules[0].built);
    try std.testing.expectEqualSlices(bool, &.{ true, true }, parsed.value.modules[1].built);
    try std.testing.expectEqualSlices(bool, &.{ true, false }, parsed.value.modules[2].built);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.missing_on_node.len);
    try std.testing.expectEqualStrings("pigz/2.8", parsed.value.missing_on_node[0]);

    const missing = try fx.runToolBare(&.{ "list", "--missing" }, &.{
        .{ "EESSI_VERSION", "2026.06" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4/" },
        .{ "EESSI_ACCELERATOR_TARGET", "accel/nvidia/cc90/" },
    });
    try harness.expectExit(missing, 0);
    try harness.expectEqualBytes(missing, missing.stdout, "pigz/2.8\n");
}

test "uninstall short target ignores accelerator overlays" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const versions = try std.fs.path.join(fx.a, &.{ fx.prefix, "versions", "2026.06", "software", "linux", "x86_64", "amd" });
    const zen2 = try std.fs.path.join(fx.a, &.{ versions, "zen2" });
    const zen4 = try std.fs.path.join(fx.a, &.{ versions, "zen4" });
    try install(&fx, zen2, "GSL/2.8");
    try install(&fx, zen4, "GSL/2.8");
    try install(&fx, try std.fs.path.join(fx.a, &.{ zen2, "accel", "nvidia", "cc90" }), "CUDA/12.0");
    try install(&fx, try std.fs.path.join(fx.a, &.{ zen4, "accel", "nvidia", "cc90" }), "CUDA/12.0");
    const run = try fx.runToolBare(&.{ "uninstall", "--dry-run", "--target", "cc90", "CUDA/12.0" }, &.{});
    try harness.expectExit(run, 2);
    try harness.expectIn(run, run.stderr, "is not installed for target cc90");
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, "matches more than one") == null);
}
