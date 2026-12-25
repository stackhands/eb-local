const std = @import("std");
const linux = std.os.linux;

const harness = @import("harness.zig");

const Fixture = harness.Fixture;
const io = std.testing.io;

fn writeFile(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn installTree(fx: *Fixture, version: []const u8, target: []const u8) ![]u8 {
    const tree = try std.fs.path.join(fx.a, &.{ fx.prefix, "versions", version, "software", "linux", target });
    try std.Io.Dir.cwd().createDirPath(io, tree);
    return tree;
}

fn addLua(fx: *Fixture, tree: []const u8, module: []const u8, lua: []const u8) !void {
    const slash = std.mem.indexOfScalar(u8, module, '/') orelse return error.BadModule;
    const name = module[0..slash];
    const ver = module[slash + 1 ..];
    const lua_dir = try std.fs.path.join(fx.a, &.{ tree, "modules", "all", name });
    try std.Io.Dir.cwd().createDirPath(io, lua_dir);
    try writeFile(try std.fmt.allocPrint(fx.a, "{s}/{s}.lua", .{ lua_dir, ver }), lua);
}

fn addModule(fx: *Fixture, tree: []const u8, module: []const u8, lua: []const u8) !void {
    const slash = std.mem.indexOfScalar(u8, module, '/') orelse return error.BadModule;
    const name = module[0..slash];
    const ver = module[slash + 1 ..];
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ tree, "software", name, ver }));
    try addLua(fx, tree, module, lua);
}

fn terminate(buf: *[std.Io.Dir.max_path_bytes:0]u8, path: []const u8) ![:0]const u8 {
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

fn linkHard(from: []const u8, to: []const u8) !void {
    var from_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    var to_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const from_z = try terminate(&from_buf, from);
    const to_z = try terminate(&to_buf, to);
    const rc = linux.linkat(linux.AT.FDCWD, from_z.ptr, linux.AT.FDCWD, to_z.ptr, 0);
    if (linux.errno(rc) != .SUCCESS) return error.LinkFailed;
}

const here = [_][2][]const u8{
    .{ "EESSI_VERSION", "2026.06" },
    .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
};

test "list --size reports bytes per target and sums them" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const zen2 = try installTree(&fx, "2026.06", "x86_64/amd/zen2");
    const zen4 = try installTree(&fx, "2026.06", "x86_64/amd/zen4");
    const lua = "mod\n";
    try addLua(&fx, zen2, "Bar/1.0", lua);
    try addModule(&fx, zen2, "Demo/1.0", lua);
    try addModule(&fx, zen4, "Demo/1.0", lua);
    try addModule(&fx, zen4, "Foo/2.0", lua);

    const outside_dir = try fx.path(&.{"outside"});
    try std.Io.Dir.cwd().createDirPath(io, outside_dir);
    var big: [50]u8 = undefined;
    @memset(&big, 'Z');
    const outside = try fx.path(&.{ "outside", "payload" });
    try writeFile(outside, &big);
    const bar_parent = try std.fs.path.join(fx.a, &.{ zen2, "software", "Bar" });
    try std.Io.Dir.cwd().createDirPath(io, bar_parent);
    const bar_link = try std.fs.path.join(fx.a, &.{ bar_parent, "1.0" });
    try std.Io.Dir.cwd().symLink(io, outside_dir, bar_link, .{});

    const demo_zen2 = try std.fs.path.join(fx.a, &.{ zen2, "software", "Demo", "1.0", "payload" });
    try writeFile(demo_zen2, "abcdefghij");
    const away = try std.fs.path.join(fx.a, &.{ zen2, "software", "Demo", "1.0", "away" });
    try std.Io.Dir.cwd().symLink(io, outside, away, .{});

    const demo_file = try std.fs.path.join(fx.a, &.{ zen4, "software", "Demo", "1.0", "ab" });
    try writeFile(demo_file, "ab");
    try linkHard(demo_file, try std.fs.path.join(fx.a, &.{ zen4, "software", "Demo", "1.0", "cd" }));

    const nested = try std.fs.path.join(fx.a, &.{ zen4, "software", "Foo", "2.0", "sub" });
    try std.Io.Dir.cwd().createDirPath(io, nested);
    try writeFile(try std.fs.path.join(fx.a, &.{ nested, "file" }), "xyz");

    const text = try fx.runToolBare(&.{ "list", "--size" }, &here);
    try harness.expectExit(text, 0);
    try harness.expectEqualBytes(text, text.stderr, "");
    const want = try std.fmt.allocPrint(fx.a,
        \\{s}: 3 module(s) for 2 CPU target(s), sizes in bytes
        \\MODULE    zen2  zen4*
        \\Bar/1.0   4     -
        \\Demo/1.0  14    6
        \\Foo/2.0   -     7
        \\total     18    13
        \\31 bytes in total.
        \\Not built for this node's target, x86_64/amd/zen4 (*): Bar/1.0.
        \\Build them in an allocation on this node type; each target needs its own build.
        \\
    , .{fx.prefix});
    try harness.expectEqualBytes(text, text.stdout, want);

    const filtered = try fx.runToolBare(&.{ "list", "--size", "Demo/" }, &here);
    try harness.expectExit(filtered, 0);
    try harness.expectIn(filtered, filtered.stdout, "1 module(s) for 2 CPU target(s), sizes in bytes");
    try harness.expectIn(filtered, filtered.stdout, "Demo/1.0  14    6");
    try harness.expectIn(filtered, filtered.stdout, "total     14    6");
    try harness.expectIn(filtered, filtered.stdout, "20 bytes in total.");
    try harness.expectNotIn(filtered, filtered.stdout, "Foo/2.0");

    const doc_run = try fx.runToolBare(&.{ "list", "--size", "--json" }, &here);
    try harness.expectExit(doc_run, 0);
    try harness.expectEqualBytes(doc_run, doc_run.stderr, "");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc_run.stdout, "\n"));
    const Doc = struct {
        schema_version: u32,
        kind: []const u8,
        empty: bool,
        total: u64,
        totals: []const u64,
        modules: []const struct { name: []const u8, bytes: []const ?u64 },
    };
    const parsed = try std.json.parseFromSlice(Doc, fx.a, doc_run.stdout, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 1), parsed.value.schema_version);
    try std.testing.expectEqualStrings("list-size", parsed.value.kind);
    try std.testing.expect(!parsed.value.empty);
    try std.testing.expectEqual(@as(u64, 31), parsed.value.total);
    try std.testing.expectEqualSlices(u64, &.{ 18, 13 }, parsed.value.totals);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.modules.len);
    try std.testing.expectEqualStrings("Bar/1.0", parsed.value.modules[0].name);
    try std.testing.expectEqual(@as(?u64, 4), parsed.value.modules[0].bytes[0]);
    try std.testing.expectEqual(@as(?u64, null), parsed.value.modules[0].bytes[1]);
    try std.testing.expectEqual(@as(?u64, 14), parsed.value.modules[1].bytes[0]);
    try std.testing.expectEqual(@as(?u64, 6), parsed.value.modules[1].bytes[1]);
    try std.testing.expectEqual(@as(?u64, null), parsed.value.modules[2].bytes[0]);
    try std.testing.expectEqual(@as(?u64, 7), parsed.value.modules[2].bytes[1]);

    const plain = try fx.runToolBare(&.{"list"}, &here);
    try harness.expectExit(plain, 0);
    try harness.expectIn(plain, plain.stdout, "3 module(s) for 2 CPU target(s)\n");
    try harness.expectNotIn(plain, plain.stdout, "sizes in bytes");
    try harness.expectNotIn(plain, plain.stdout, "bytes in total");
    try harness.expectIn(plain, plain.stdout, "Bar/1.0   x");
    try harness.expectIn(plain, plain.stdout, "Demo/1.0  x");

    const old_json = try fx.runToolBare(&.{ "list", "--json" }, &here);
    try harness.expectExit(old_json, 0);
    try harness.expectIn(old_json, old_json.stdout, "\"kind\":\"list\"");
    try harness.expectNotIn(old_json, old_json.stdout, "list-size");
    try harness.expectNotIn(old_json, old_json.stdout, "\"bytes\"");

    const conflict = try fx.runToolBare(&.{ "list", "--size", "--missing" }, &here);
    try harness.expectExit(conflict, 2);
    try harness.expectIn(conflict, conflict.stderr, "list takes --missing or --size, not both");
    try harness.expectEqualBytes(conflict, conflict.stdout, "");

    try harness.chmodPath(fx.prefix, 0o555);
    defer harness.chmodPath(fx.prefix, 0o755) catch {};
    const readonly = try fx.runToolBare(&.{ "list", "--size" }, &here);
    try harness.expectExit(readonly, 0);
    try harness.expectEqualBytes(readonly, readonly.stdout, want);
    try harness.expectEqualBytes(readonly, readonly.stderr, "");
}

test "list --size on an empty prefix matches list" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const sized = try fx.runToolBare(&.{ "list", "--size" }, &.{});
    try harness.expectExit(sized, 0);
    const want = try std.fmt.allocPrint(fx.a, "Nothing is installed in {s}.\n", .{fx.prefix});
    try harness.expectEqualBytes(sized, sized.stdout, want);
    const plain = try fx.runToolBare(&.{"list"}, &.{});
    try harness.expectEqualBytes(plain, plain.stdout, want);

    const doc_run = try fx.runToolBare(&.{ "list", "--json", "--size" }, &.{});
    try harness.expectExit(doc_run, 0);
    const Doc = struct { kind: []const u8, empty: bool, total: u64, totals: []const u64, modules: []const struct { name: []const u8 } };
    const parsed = try std.json.parseFromSlice(Doc, fx.a, doc_run.stdout, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("list-size", parsed.value.kind);
    try std.testing.expect(parsed.value.empty);
    try std.testing.expectEqual(@as(u64, 0), parsed.value.total);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.totals.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.modules.len);
}
