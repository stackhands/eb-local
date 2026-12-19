//! Command-line tests for `eb-local lmod-cache`.
//! Each test keeps the Python method name as a sentence.
//! A loop names the case it is on when an assertion fails.
//! Timestamp checks use nanosecond modification times.

const std = @import("std");
const build_options = @import("build_options");
const harness = @import("harness.zig");

const Fixture = harness.Fixture;
const Run = harness.Run;
const io = std.testing.io;

const Target = struct {
    args: []const []const u8,
    cache: []const u8,
    stamp: []const u8,
    spider: []const u8,
};

fn writeAt(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn readAt(a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8 << 20));
}

fn work(fx: *Fixture, name: []const u8) ![]u8 {
    const root = try fx.path(&.{name});
    try std.Io.Dir.cwd().createDirPath(io, root);
    return root;
}

fn expectBytes(label: []const u8, got: []const u8, want: []const u8) !void {
    if (std.mem.eql(u8, got, want)) return;
    std.debug.print("{s} differs, got {d} bytes, want {d}\ngot:\n{s}\nwant:\n{s}\n", .{ label, got.len, want.len, got, want });
    return error.TestExpectedEqual;
}

fn expectCode(label: []const u8, run: Run, code: u8) !void {
    if (run.code == code) return;
    std.debug.print("case {s}\n", .{label});
    try harness.expectExit(run, code);
}

fn mtimeNs(path: []const u8) !i96 {
    const st = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = true });
    return st.mtime.nanoseconds;
}

fn listNames(a: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var list: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (ent.name.len == 0 or std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
        try list.append(a, try a.dupe(u8, ent.name));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.less);
    return list.items;
}

fn isLink(path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .sym_link;
}

fn linkRole(fx: *Fixture, dir: []const u8, name: []const u8) ![]u8 {
    const dest = try std.fs.path.join(fx.a, &.{ dir, name });
    const src = try harness.absolutePath(fx.a, build_options.lmod_double);
    std.Io.Dir.cwd().deleteFile(io, dest) catch {};
    try std.Io.Dir.cwd().symLink(io, src, dest, .{});
    return dest;
}

fn callerPath(fx: *Fixture) ![]const u8 {
    var env = try std.testing.environ.createMap(fx.a);
    return env.get("PATH") orelse "/usr/bin:/bin";
}

fn findBash(fx: *Fixture) ![]u8 {
    var it = std.mem.tokenizeScalar(u8, try callerPath(fx), ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = try std.fs.path.join(fx.a, &.{ dir, "bash" });
        if (std.Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = true })) |st| {
            if (st.kind == .file and (st.permissions.toMode() & 0o111) != 0) return full;
        } else |_| {}
    }
    return error.NoBash;
}

fn singleTarget(fx: *Fixture, root: []const u8, role: []const u8) !Target {
    const spider = try linkRole(fx, root, role);
    const modules = try std.fs.path.join(fx.a, &.{ root, "modules" });
    try std.Io.Dir.cwd().createDirPath(io, modules);
    const cache = try std.fs.path.join(fx.a, &.{ root, "cache" });
    const stamp = try std.fs.path.join(fx.a, &.{ root, "system.txt" });
    const args = try fx.a.dupe([]const u8, &.{
        "lmod-cache",
        "--modulepath",
        modules,
        "--cache-dir",
        cache,
        "--timestamp",
        stamp,
        "--spider",
        spider,
    });
    return .{ .args = args, .cache = cache, .stamp = stamp, .spider = spider };
}

fn verifyOverrides(fx: *Fixture, root: []const u8, cached: []const u8, uncached: []const u8) ![4][2][]const u8 {
    _ = try linkRole(fx, root, "module");
    const path = try std.fmt.allocPrint(fx.a, "{s}:{s}", .{ root, try callerPath(fx) });
    const log = try std.fs.path.join(fx.a, &.{ root, "module.log" });
    return .{
        .{ "PATH", path },
        .{ "EB_LOCAL_MODULE_LOG", log },
        .{ "EB_LOCAL_CACHED_INVENTORY", cached },
        .{ "EB_LOCAL_UNCACHED_INVENTORY", uncached },
    };
}

fn runCache(fx: *Fixture, cwd: []const u8, args: []const []const u8, overrides: []const [2][]const u8) !Run {
    return fx.runCallerEnv(cwd, args, overrides);
}

fn withVerify(fx: *Fixture, args: []const []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(fx.a, args);
    try list.append(fx.a, "--verify");
    return list.items;
}

test "a successful spider leaves the timestamp older than the cache" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "spider-ok");
    const t = try singleTarget(&fx, root, "spider");
    const got = try runCache(&fx, root, t.args, &.{});
    try expectCode("spider", got, 0);
    const body = try readAt(fx.a, try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" }));
    try expectBytes("body", body, "spider-cache\n");
    try std.testing.expect(try mtimeNs(t.stamp) < try mtimeNs(try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })));
    try harness.expectIn(got, got.stdout, "spiderT.lua");
    try harness.expectIn(got, got.stdout, "older than it");
    try std.testing.expect(!harness.exists(try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua.new" })));
}

test "without verify stdout stderr and status are unchanged" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "status");
    const t = try singleTarget(&fx, root, "spider");
    const got = try runCache(&fx, root, t.args, &.{});
    const expected = try std.fmt.allocPrint(fx.a, "wrote {s}/spiderT.lua; {s} is older than it\n", .{ t.cache, t.stamp });
    try expectCode("status", got, 0);
    try expectBytes("stdout", got.stdout, expected);
    try expectBytes("stderr", got.stderr, "");
}

test "verify installs a candidate with the same normalized inventory" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "verify-same");
    const t = try singleTarget(&fx, root, "spider");
    const env = try verifyOverrides(&fx, root, "/modules:\nGSL/2.8 (D)\npigz/2.8\n", "pigz/2.8\nGSL/2.8 (D)\n");
    const got = try runCache(&fx, root, try withVerify(&fx, t.args), &env);
    try expectCode("verify", got, 0);
    try expectBytes("cache", try readAt(fx.a, try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })), "spider-cache\n");
    const calls_text = try readAt(fx.a, try std.fs.path.join(fx.a, &.{ root, "module.log" }));
    var calls = std.mem.splitScalar(u8, std.mem.trimEnd(u8, calls_text, "\n"), '\n');
    const first = calls.next() orelse return error.TestExpectedEqual;
    const second = calls.next() orelse return error.TestExpectedEqual;
    try std.testing.expect(calls.next() == null);
    try std.testing.expect(std.mem.startsWith(u8, first, "unset|"));
    try std.testing.expect(std.mem.startsWith(u8, second, "yes|"));
    var cached = std.mem.splitScalar(u8, first, '|');
    var uncached = std.mem.splitScalar(u8, second, '|');
    _ = cached.next();
    _ = uncached.next();
    const cached_rc = cached.next() orelse return error.TestExpectedEqual;
    const uncached_rc = uncached.next() orelse return error.TestExpectedEqual;
    const cached_path = cached.next() orelse return error.TestExpectedEqual;
    const uncached_path = uncached.next() orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(cached_rc, uncached_rc);
    try std.testing.expectEqualStrings(cached_path, uncached_path);
    try std.testing.expectEqualStrings(try std.fs.path.join(fx.a, &.{ root, "modules" }), cached_path);
    const names = try listNames(fx.a, t.cache);
    for (names) |name| try std.testing.expect(!std.mem.startsWith(u8, name, ".eb-local-verify-"));
    try std.testing.expect(try mtimeNs(t.stamp) < try mtimeNs(try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })));
    const mismatch = try verifyOverrides(&fx, root, "/modules:\nGSL/2.8 (D)\npigz/2.8\n", "pigz/2.8\nGSL/2.8\n");
    const rejected = try runCache(&fx, root, try withVerify(&fx, t.args), &mismatch);
    try expectCode("verify default marker", rejected, 1);
    try harness.expectIn(rejected, rejected.stderr, "inventories differ; the cache was not changed");
    try expectBytes("cache kept", try readAt(fx.a, try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })), "spider-cache\n");
}

test "verify accepts lmod terse category headers and loaded markers" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "terse");
    const t = try singleTarget(&fx, root, "spider");
    const env = try verifyOverrides(
        &fx,
        root,
        "/modules:\nGSL/\nGSL/2.7\nGSL/2.8 (L,D)\nGSL/default -> GSL/2.8 (H)\npigz/\npigz/2.8 (L)\n",
        "/modules:\nGSL/\nGSL/2.7\nGSL/2.8 (D)\nGSL/default -> GSL/2.8 (H)\npigz/\npigz/2.8\n",
    );
    const got = try runCache(&fx, root, try withVerify(&fx, t.args), &env);
    try expectCode("terse", got, 0);
    try expectBytes("cache", try readAt(fx.a, try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })), "spider-cache\n");
    try std.testing.expect(try mtimeNs(t.stamp) < try mtimeNs(try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })));

    const bad_env = try verifyOverrides(&fx, root, "Lmod has detected the following error:\n", "GSL/2.8\n");
    const bad = try runCache(&fx, root, try withVerify(&fx, t.args), &bad_env);
    try expectCode("terse bad", bad, 1);
    try harness.expectIn(bad, bad.stderr, "cannot parse the candidate cache inventory");
}

test "verify accepts lmod terse modulerc aliases" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "alias");
    const t = try singleTarget(&fx, root, "spider");
    const env = try verifyOverrides(
        &fx,
        root,
        "/modules:\nGSL/\nGSL/2.8\nGSL/default(@GSL/2.8)\na13(@a/13.2.345)\n",
        "a13(@a/13.2.345)\n/modules:\nGSL/default(@GSL/2.8)\nGSL/2.8\n",
    );
    const got = try runCache(&fx, root, try withVerify(&fx, t.args), &env);
    try expectCode("alias", got, 0);
    try expectBytes("cache", try readAt(fx.a, try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })), "spider-cache\n");
    try std.testing.expect(try mtimeNs(t.stamp) < try mtimeNs(try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })));

    const bad_env = try verifyOverrides(&fx, root, "GSL/default(@\n", "GSL/2.8\n");
    const bad = try runCache(&fx, root, try withVerify(&fx, t.args), &bad_env);
    try expectCode("alias bad", bad, 1);
    try harness.expectIn(bad, bad.stderr, "cannot parse the candidate cache inventory");
}

test "verify refuses a bad candidate" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const rows = [_]struct { live: []const u8, candidate: []const u8, role: ?[]const u8, sentence: []const u8 }{
        .{ .live = "GSL/2.7\n", .candidate = "GSL/2.7\nGSL/2.8\n", .role = null, .sentence = "inventories differ; the cache was not changed" },
        .{ .live = "ignored\n", .candidate = "ignored\n", .role = "spider-malformed", .sentence = "cannot parse the candidate cache inventory" },
    };
    for (rows, 0..) |row, index| {
        const root = try work(&fx, try std.fmt.allocPrint(fx.a, "bad-{d}", .{index}));
        const role = row.role orelse "spider";
        const t = try singleTarget(&fx, root, role);
        try std.Io.Dir.cwd().createDirPath(io, t.cache);
        const previous = try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" });
        try writeAt(previous, "previous\n");
        try writeAt(t.stamp, "old\n");
        const before_stamp = try mtimeNs(t.stamp);
        const env = try verifyOverrides(&fx, root, row.live, row.candidate);
        const got = try runCache(&fx, root, try withVerify(&fx, t.args), &env);
        try expectCode(row.sentence, got, 1);
        try harness.expectIn(got, got.stderr, row.sentence);
        try expectBytes(row.sentence, try readAt(fx.a, previous), "previous\n");
        try expectBytes(row.sentence, try readAt(fx.a, t.stamp), "old\n");
        try std.testing.expectEqual(before_stamp, try mtimeNs(t.stamp));
        const names = try listNames(fx.a, t.cache);
        try std.testing.expectEqual(@as(usize, 1), names.len);
        try std.testing.expectEqualStrings("spiderT.lua", names[0]);
    }
}

test "verify cleans missing cache dir and reports missing module command" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const bash = findBash(&fx) catch return harness.skipOrFail(&fx, "bash is not on PATH");
    const root = try work(&fx, "no-module");
    const t = try singleTarget(&fx, root, "spider");
    try std.testing.expect(!harness.exists(t.cache));
    const only_bash = try std.fs.path.join(fx.a, &.{ root, "only-bash" });
    try std.Io.Dir.cwd().createDirPath(io, only_bash);
    try std.Io.Dir.cwd().symLink(io, bash, try std.fs.path.join(fx.a, &.{ only_bash, "bash" }), .{});
    const got = try runCache(&fx, root, try withVerify(&fx, t.args), &.{
        .{ "PATH", only_bash },
        .{ "LMOD_CMD", "" },
    });
    try expectCode("missing module", got, 127);
    try harness.expectIn(got, got.stderr, "module command not found");
    try std.testing.expect(!harness.exists(t.cache));
    try std.testing.expect(!harness.exists(t.stamp));
}

test "a failed spider leaves the previous cache" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "fail-spider");
    const spider = try linkRole(&fx, root, "spider-failing");
    const cache = try std.fs.path.join(fx.a, &.{ root, "cache" });
    try std.Io.Dir.cwd().createDirPath(io, cache);
    const previous = try std.fs.path.join(fx.a, &.{ cache, "spiderT.lua" });
    try writeAt(previous, "previous\n");
    const stamp = try std.fs.path.join(fx.a, &.{ root, "system.txt" });
    try writeAt(stamp, "old\n");
    const before_cache = try mtimeNs(previous);
    const before_stamp = try mtimeNs(stamp);
    const modules = try std.fs.path.join(fx.a, &.{ root, "modules" });
    const got = try runCache(&fx, root, &.{
        "lmod-cache",
        "--modulepath",
        modules,
        "--cache-dir",
        cache,
        "--timestamp",
        stamp,
        "--spider",
        spider,
    }, &.{});
    try expectCode("failed spider", got, 9);
    try expectBytes("previous", try readAt(fx.a, previous), "previous\n");
    try std.testing.expectEqual(before_cache, try mtimeNs(previous));
    try std.testing.expectEqual(before_stamp, try mtimeNs(stamp));
    try harness.expectIn(got, got.stderr, "the cache was not changed");
    try harness.expectIn(got, got.stderr, "spider-failed");
}

test "a relative cache directory is refused" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "relative");
    const got = try runCache(&fx, root, &.{
        "lmod-cache",
        "--modulepath",
        "/modules",
        "--cache-dir",
        "cache",
        "--timestamp",
        "/tmp/stamp",
    }, &.{});
    try expectCode("relative", got, 2);
    try harness.expectIn(got, got.stderr, "not an absolute path");
}

test "verify ignores caller shell startup variables" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "startup");
    const t = try singleTarget(&fx, root, "spider");
    const env = try verifyOverrides(&fx, root, "GSL/2.8\n", "GSL/2.8\n");
    const startup = try std.fs.path.join(fx.a, &.{ root, "bash_env.sh" });
    try writeAt(startup, "echo 'injected noise on stdout'\n");
    const overrides = [_][2][]const u8{
        env[0],
        env[1],
        env[2],
        env[3],
        .{ "BASH_ENV", startup },
        .{ "SHELLOPTS", "xtrace" },
    };
    const got = try runCache(&fx, root, try withVerify(&fx, t.args), &overrides);
    try expectCode("startup", got, 0);
    try std.testing.expect(harness.exists(try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })));
    try std.testing.expect(harness.exists(t.stamp));
}

test "prefix cannot be combined with single target options" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "prefix-mix");
    const log = try std.fs.path.join(fx.a, &.{ root, "calls.log" });
    const updater = try linkRole(&fx, root, "update_lmod_system_cache_files");
    const cpu = try std.fs.path.join(fx.a, &.{ root, "versions/2026.06/software/linux/x86_64/amd/zen4" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ cpu, "modules/all" }));
    const cache = try std.fs.path.join(fx.a, &.{ cpu, ".lmod/cache" });
    try std.Io.Dir.cwd().createDirPath(io, cache);
    const previous = try std.fs.path.join(fx.a, &.{ cache, "spiderT.lua" });
    try writeAt(previous, "previous\n");
    const stamp = try std.fs.path.join(fx.a, &.{ cache, "timestamp" });
    try writeAt(stamp, "old\n");
    const flags = [_][2][]const u8{
        .{ "--modulepath", try std.fs.path.join(fx.a, &.{ cpu, "modules/all" }) },
        .{ "--cache-dir", cache },
        .{ "--timestamp", stamp },
    };
    for (flags) |flag| {
        const got = try runCache(&fx, root, &.{
            "lmod-cache",
            "--prefix",
            root,
            flag[0],
            flag[1],
            "--update-cmd",
            updater,
        }, &.{.{ "EB_LOCAL_UPDATE_LOG", log }});
        try expectCode(flag[0], got, 2);
        try expectBytes(flag[0], got.stdout, "");
        try expectBytes(flag[0], got.stderr, "eb-local: lmod-cache takes either --prefix or --modulepath, --cache-dir and --timestamp\n");
        try std.testing.expect(!harness.exists(log));
        try expectBytes(flag[0], try readAt(fx.a, previous), "previous\n");
        try expectBytes(flag[0], try readAt(fx.a, stamp), "old\n");
    }
}

test "mode specific options are rejected when used in the other mode" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "modes");
    const log = try std.fs.path.join(fx.a, &.{ root, "calls.log" });
    const updater = try linkRole(&fx, root, "update_lmod_system_cache_files");
    const spider = try linkRole(&fx, root, "spider");
    const cpu = try std.fs.path.join(fx.a, &.{ root, "versions/2026.06/software/linux/x86_64/amd/zen4" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ cpu, "modules/all" }));
    const cache = try std.fs.path.join(fx.a, &.{ root, "cache" });
    const stamp = try std.fs.path.join(fx.a, &.{ root, "timestamp" });
    const env = [_][2][]const u8{.{ "EB_LOCAL_UPDATE_LOG", log }};

    const bad_prefix = try runCache(&fx, root, &.{
        "lmod-cache",
        "--prefix",
        root,
        "--spider",
        spider,
        "--update-cmd",
        updater,
    }, &env);
    try expectCode("bad prefix", bad_prefix, 2);
    try expectBytes("bad prefix", bad_prefix.stdout, "");
    try harness.expectIn(bad_prefix, bad_prefix.stderr, "--spider applies only with --modulepath");
    try std.testing.expect(!harness.exists(log));

    const flags = [_][2][]const u8{
        .{ "--eessi-version", "2026.06" },
        .{ "--update-cmd", updater },
    };
    const modules = try std.fs.path.join(fx.a, &.{ cpu, "modules/all" });
    for (flags) |flag| {
        const bad_single = try runCache(&fx, root, &.{
            "lmod-cache",
            "--modulepath",
            modules,
            "--cache-dir",
            cache,
            "--timestamp",
            stamp,
            "--spider",
            spider,
            flag[0],
            flag[1],
        }, &env);
        try expectCode(flag[0], bad_single, 2);
        try expectBytes(flag[0], bad_single.stdout, "");
        try harness.expectIn(bad_single, bad_single.stderr, "apply only with --prefix");
        try std.testing.expect(!harness.exists(cache));
        try std.testing.expect(!harness.exists(stamp));
        try std.testing.expect(!harness.exists(log));
    }
}

test "prefix dry run lists cpu and accelerator module trees" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "dry-prefix");
    const base = try std.fs.path.join(fx.a, &.{ root, "versions/2026.06/software/linux/x86_64/amd/zen4" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ base, "modules/all" }));
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ base, "accel/nvidia/cc90/modules/all" }));
    const got = try runCache(&fx, root, &.{ "lmod-cache", "--prefix", root, "--dry-run" }, &.{});
    try expectCode("dry prefix", got, 0);
    try harness.expectIn(got, got.stdout, base);
    try harness.expectIn(got, got.stdout, "modules/all");
    try harness.expectIn(got, got.stdout, "accel/nvidia/cc90/modules/all");
}

test "prefix invokes lmods cache updater for each target" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "update");
    const log = try std.fs.path.join(fx.a, &.{ root, "calls.log" });
    const updater = try linkRole(&fx, root, "update_lmod_system_cache_files");
    const cpu = try std.fs.path.join(fx.a, &.{ root, "versions/2026.06/software/linux/x86_64/amd/zen4" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ cpu, "modules/all" }));
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ cpu, "accel/nvidia/cc90/modules/all" }));
    const got = try runCache(&fx, root, &.{
        "lmod-cache",
        "--prefix",
        root,
        "--update-cmd",
        updater,
    }, &.{.{ "EB_LOCAL_UPDATE_LOG", log }});
    try expectCode("update", got, 0);
    const text = try readAt(fx.a, log);
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \t\r\n"), '\n');
    const line = lines.next() orelse return error.TestExpectedEqual;
    try std.testing.expect(lines.next() == null);
    try harness.expectIn(got, line, "modules/all");
    try harness.expectIn(got, line, "accel/nvidia/cc90/modules/all");
    const needle = try std.fmt.allocPrint(fx.a, "-d {s}/.lmod/cache", .{cpu});
    try harness.expectIn(got, line, needle);
}

test "timestamp failure restores previous cache and removes created dir" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "stamp-fail");
    const spider = try linkRole(&fx, root, "spider");
    const modules = try std.fs.path.join(fx.a, &.{ root, "modules" });
    try std.Io.Dir.cwd().createDirPath(io, modules);

    const new_cache = try std.fs.path.join(fx.a, &.{ root, "missing/cache" });
    const bad_stamp = try std.fs.path.join(fx.a, &.{ root, "no-such-dir/timestamp" });
    const got_new = try runCache(&fx, root, &.{
        "lmod-cache",
        "--modulepath",
        modules,
        "--cache-dir",
        new_cache,
        "--timestamp",
        bad_stamp,
        "--spider",
        spider,
    }, &.{});
    try expectCode("new cache", got_new, 1);
    try std.testing.expect(!harness.exists(std.fs.path.dirname(new_cache).?));

    const existing = try std.fs.path.join(fx.a, &.{ root, "existing-cache" });
    try std.Io.Dir.cwd().createDirPath(io, existing);
    const previous = try std.fs.path.join(fx.a, &.{ existing, "spiderT.lua" });
    try writeAt(previous, "previous\n");
    const stamp_dir = try std.fs.path.join(fx.a, &.{ root, "stamp-is-dir" });
    try std.Io.Dir.cwd().createDirPath(io, stamp_dir);
    const got_existing = try runCache(&fx, root, &.{
        "lmod-cache",
        "--modulepath",
        modules,
        "--cache-dir",
        existing,
        "--timestamp",
        stamp_dir,
        "--spider",
        spider,
    }, &.{});
    try expectCode("existing", got_existing, 1);
    try expectBytes("existing", try readAt(fx.a, previous), "previous\n");
    const names = try listNames(fx.a, existing);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("spiderT.lua", names[0]);
}

test "verify writes atomically refuses symlink and rolls back on timestamp failure" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "atomic");
    const t = try singleTarget(&fx, root, "spider");
    const modules = try std.fs.path.join(fx.a, &.{ root, "modules" });
    const env = try verifyOverrides(&fx, root, "GSL/2.8\n", "GSL/2.8\n");

    const new_cache = try std.fs.path.join(fx.a, &.{ root, "verify-missing/cache" });
    const bad_stamp = try std.fs.path.join(fx.a, &.{ root, "no-such-dir/timestamp" });
    const got_new = try runCache(&fx, root, &.{
        "lmod-cache",
        "--modulepath",
        modules,
        "--cache-dir",
        new_cache,
        "--timestamp",
        bad_stamp,
        "--spider",
        t.spider,
        "--verify",
    }, &env);
    try expectCode("verify new", got_new, 1);
    try std.testing.expect(!harness.exists(std.fs.path.dirname(new_cache).?));

    const existing = try std.fs.path.join(fx.a, &.{ root, "verify-existing" });
    try std.Io.Dir.cwd().createDirPath(io, existing);
    const previous = try std.fs.path.join(fx.a, &.{ existing, "spiderT.lua" });
    try writeAt(previous, "previous\n");
    const stamp_dir = try std.fs.path.join(fx.a, &.{ root, "verify-stamp-dir" });
    try std.Io.Dir.cwd().createDirPath(io, stamp_dir);
    const got_existing = try runCache(&fx, root, &.{
        "lmod-cache",
        "--modulepath",
        modules,
        "--cache-dir",
        existing,
        "--timestamp",
        stamp_dir,
        "--spider",
        t.spider,
        "--verify",
    }, &env);
    try expectCode("verify existing", got_existing, 1);
    try expectBytes("verify existing", try readAt(fx.a, previous), "previous\n");

    const sym_cache = try std.fs.path.join(fx.a, &.{ root, "verify-symlink" });
    try std.Io.Dir.cwd().createDirPath(io, sym_cache);
    const target = try std.fs.path.join(fx.a, &.{ root, "outside-cache.lua" });
    try writeAt(target, "outside\n");
    const link = try std.fs.path.join(fx.a, &.{ sym_cache, "spiderT.lua" });
    try std.Io.Dir.cwd().symLink(io, target, link, .{});
    const sym_stamp = try std.fs.path.join(fx.a, &.{ root, "sym-stamp" });
    const got_sym = try runCache(&fx, root, &.{
        "lmod-cache",
        "--modulepath",
        modules,
        "--cache-dir",
        sym_cache,
        "--timestamp",
        sym_stamp,
        "--spider",
        t.spider,
        "--verify",
    }, &env);
    try expectCode("symlink", got_sym, 1);
    try harness.expectIn(got_sym, got_sym.stderr, "symlink");
    try std.testing.expect(isLink(link));
    try expectBytes("outside", try readAt(fx.a, target), "outside\n");
}

test "eessi version rejects path traversal" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "version");
    const prefix = try std.fs.path.join(fx.a, &.{ root, "prefix" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ prefix, "versions" }));
    const escaped = try std.fs.path.join(fx.a, &.{ root, "escape/software/linux/x86_64/amd/zen4/modules/all" });
    try std.Io.Dir.cwd().createDirPath(io, escaped);
    const log = try std.fs.path.join(fx.a, &.{ root, "calls.log" });
    const updater = try linkRole(&fx, root, "update_lmod_system_cache_files");
    const bad = [_][]const u8{ "../../escape", "2026.06/extra", ".", ".." };
    for (bad) |version| {
        const got = try runCache(&fx, root, &.{
            "lmod-cache",
            "--prefix",
            prefix,
            "--eessi-version",
            version,
            "--update-cmd",
            updater,
        }, &.{.{ "EB_LOCAL_UPDATE_LOG", log }});
        try expectCode(version, got, 2);
        try expectBytes(version, got.stdout, "");
        try harness.expectIn(got, got.stderr, "--eessi-version");
        try std.testing.expect(!harness.exists(log));
    }
}

test "timestamp symlink is refused without clobbering target" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "stamp-link");
    const t = try singleTarget(&fx, root, "spider");
    const outside = try std.fs.path.join(fx.a, &.{ root, "outside-stamp" });
    try writeAt(outside, "keep-me\n");
    try std.Io.Dir.cwd().symLink(io, outside, t.stamp, .{});
    const got = try runCache(&fx, root, t.args, &.{});
    try expectCode("stamp link", got, 1);
    try harness.expectIn(got, got.stderr, "symlink");
    try std.testing.expect(isLink(t.stamp));
    try expectBytes("outside", try readAt(fx.a, outside), "keep-me\n");
    try std.testing.expect(!harness.exists(try std.fs.path.join(fx.a, &.{ t.cache, "spiderT.lua" })));
}
