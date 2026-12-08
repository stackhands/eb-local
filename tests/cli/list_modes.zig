const std = @import("std");
const harness = @import("harness.zig");

const Fixture = harness.Fixture;
const Run = harness.Run;
const io = std.testing.io;

fn expectCode(run: Run, code: u8) !void {
    try harness.expectExit(run, code);
}

fn addDemo(fx: *Fixture, versions_root: []const u8, version: []const u8, target: []const u8, mod_ver: []const u8) !void {
    const tree = try std.fs.path.join(fx.a, &.{ versions_root, version, "software", "linux", target });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ tree, "software", "Demo", mod_ver }));
    const lua_dir = try std.fs.path.join(fx.a, &.{ tree, "modules", "all", "Demo" });
    try std.Io.Dir.cwd().createDirPath(io, lua_dir);
    const lua = try std.fmt.allocPrint(fx.a, "{s}/{s}.lua", .{ lua_dir, mod_ver });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lua, .data = "-- demo\n" });
}

fn jsonObject(fx: *Fixture, run: Run) !std.json.Parsed(std.json.Value) {
    try expectCode(run, 0);
    return std.json.parseFromSlice(std.json.Value, fx.a, run.stdout, .{});
}

fn field(obj: std.json.ObjectMap, key: []const u8) !std.json.Value {
    return obj.get(key) orelse error.TestExpectedEqual;
}

fn expectString(value: std.json.Value, want: []const u8) !void {
    switch (value) {
        .string => |got| try std.testing.expectEqualStrings(want, got),
        else => return error.TestExpectedEqual,
    }
}

fn expectBool(value: std.json.Value, want: bool) !void {
    switch (value) {
        .bool => |got| try std.testing.expectEqual(want, got),
        else => return error.TestExpectedEqual,
    }
}

fn expectStringList(value: std.json.Value, want: []const []const u8) !void {
    switch (value) {
        .array => |got| {
            try std.testing.expectEqual(want.len, got.items.len);
            for (want, got.items) |w, item| try expectString(item, w);
        },
        else => return error.TestExpectedEqual,
    }
}

fn expectTargets(value: std.json.Value, want: []const struct { label: []const u8, here: bool }) !void {
    const items = switch (value) {
        .array => |got| got.items,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqual(want.len, items.len);
    for (want, 0..) |w, i| {
        const obj = switch (items[i]) {
            .object => |got| got,
            else => return error.TestExpectedEqual,
        };
        // Python compares each target dict with `==`, so an extra key fails.
        try std.testing.expectEqual(@as(usize, 2), obj.count());
        try expectString(try field(obj, "label"), w.label);
        try expectBool(try field(obj, "here"), w.here);
    }
}

test "list missing needs a loaded target and refuses json or a bad filter" {
    var fx = try Fixture.init();
    defer fx.deinit();

    const no_target = try fx.runToolBare(&.{ "list", "--missing" }, &.{
        .{ "EESSI_SOFTWARE_SUBDIR", "" },
    });
    try expectCode(no_target, 2);
    try harness.expectIn(no_target, no_target.stderr, "list --missing needs EESSI loaded");

    const both = try fx.runToolBare(&.{ "list", "--missing", "--json" }, &.{});
    try expectCode(both, 2);
    try harness.expectIn(both, both.stderr, "list takes --missing or --json, not both");

    const filters = [_][]const u8{ "bad;name", "../escape/1.0", "Foo//1.0" };
    for (filters) |filter| {
        const refused = try fx.runToolBare(&.{ "list", filter }, &.{});
        if (refused.code != 2 or std.mem.indexOf(u8, refused.stderr, "is not a module name") == null) {
            std.debug.print("filter {s}\n", .{filter});
            try expectCode(refused, 2);
            try harness.expectIn(refused, refused.stderr, "is not a module name");
        }
    }
}

test "list labels columns by version when trees span versions" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const versions = try std.fs.path.join(fx.a, &.{ fx.prefix, "versions" });
    try addDemo(&fx, versions, "2025.06", "x86_64/amd/zen4", "1.0");
    try addDemo(&fx, versions, "2026.06", "x86_64/amd/zen4", "2.0");
    const here = [_][2][]const u8{
        .{ "EESSI_VERSION", "2026.06" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
    };

    const text = try fx.runToolBare(&.{"list"}, &here);
    try expectCode(text, 0);
    try harness.expectIn(text, text.stdout, "2025.06:x86_64/amd/zen4  2026.06:x86_64/amd/zen4*");
    try harness.expectIn(text, text.stdout, "Demo/1.0  x");
    try harness.expectIn(text, text.stdout, "Demo/2.0  -");

    const only_missing = try fx.runToolBare(&.{ "list", "--missing" }, &here);
    try expectCode(only_missing, 0);
    try harness.expectEqualBytes(only_missing, only_missing.stdout, "Demo/1.0\n");

    const doc_run = try fx.runToolBare(&.{ "list", "--json" }, &here);
    const parsed = try jsonObject(&fx, doc_run);
    defer parsed.deinit();
    const doc = switch (parsed.value) {
        .object => |got| got,
        else => return error.TestExpectedEqual,
    };
    try expectTargets(try field(doc, "targets"), &.{
        .{ .label = "2025.06:x86_64/amd/zen4", .here = false },
        .{ .label = "2026.06:x86_64/amd/zen4", .here = true },
    });
    try expectStringList(try field(doc, "missing_on_node"), &.{"Demo/1.0"});
}

test "list ignores a symlinked versions directory without error" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const real_ver = try fx.path(&.{"real-versions"});
    try addDemo(&fx, real_ver, "2026.06", "x86_64/amd/zen4", "1.0");
    try std.Io.Dir.cwd().createDirPath(io, fx.prefix);
    const link = try std.fs.path.join(fx.a, &.{ fx.prefix, "versions" });
    try std.Io.Dir.cwd().symLink(io, real_ver, link, .{});

    const got = try fx.runToolBare(&.{"list"}, &.{});
    try expectCode(got, 0);
    const want = try std.fmt.allocPrint(fx.a, "Nothing is installed in {s}.\n", .{fx.prefix});
    try harness.expectEqualBytes(got, got.stdout, want);
}

test "list json reports missing on node when the node target has no tree" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const versions = try std.fs.path.join(fx.a, &.{ fx.prefix, "versions" });
    try addDemo(&fx, versions, "2026.06", "x86_64/amd/zen2", "1.0");
    const elsewhere = [_][2][]const u8{
        .{ "EESSI_VERSION", "2026.06" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
    };

    const missing_cli = try fx.runToolBare(&.{ "list", "--missing" }, &elsewhere);
    try expectCode(missing_cli, 0);
    try harness.expectEqualBytes(missing_cli, missing_cli.stdout, "Demo/1.0\n");

    const doc_run = try fx.runToolBare(&.{ "list", "--json" }, &elsewhere);
    const parsed = try jsonObject(&fx, doc_run);
    defer parsed.deinit();
    const doc = switch (parsed.value) {
        .object => |got| got,
        else => return error.TestExpectedEqual,
    };
    try expectString(try field(doc, "node_target"), "x86_64/amd/zen4");
    try expectStringList(try field(doc, "missing_on_node"), &.{"Demo/1.0"});
    const hint = try field(doc, "hint");
    switch (hint) {
        .string => |got| try harness.expectIn(doc_run, got, "Nothing is built for this node's target, x86_64/amd/zen4, yet"),
        else => return error.TestExpectedEqual,
    }
}

test "list accepts a trailing slash module filter" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const versions = try std.fs.path.join(fx.a, &.{ fx.prefix, "versions" });
    try addDemo(&fx, versions, "2026.06", "x86_64/amd/zen4", "1.0");
    const run = try fx.runToolBare(&.{ "list", "Demo/" }, &.{});
    try expectCode(run, 0);
    try harness.expectIn(run, run.stdout, "Demo/1.0");
}
