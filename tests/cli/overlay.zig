//! Command-line tests for `eb-local overlay`.
//! Each test keeps the Python method name as a sentence.
//! A loop names the case it is on when an assertion fails.
//! Recipes that Python executed are compared as exact bytes.

const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");
const harness = @import("harness.zig");

const Fixture = harness.Fixture;
const Run = harness.Run;
const io = std.testing.io;

const demo = "easyblock = 'ConfigureMake'\nname = 'demo'\nversion = '1.0'\n";

fn digestOf(data: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn pinned(a: std.mem.Allocator, base: []const u8, rest: []const u8) ![]u8 {
    const digest = digestOf(base);
    return std.fmt.allocPrint(a, "overlay_version = 1\nbase_digest = \"{s}\"\n{s}", .{ digest, rest });
}

fn writeAt(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn readAt(a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8 << 20));
}

fn join(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ dir, name });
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

fn isLink(path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .sym_link;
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

fn putBase(fx: *Fixture, root: []const u8, base: []const u8, rest: []const u8) !void {
    try writeAt(try join(fx.a, root, "base.eb"), base);
    try writeAt(try join(fx.a, root, "site.overlay.toml"), try pinned(fx.a, base, rest));
}

fn mat(fx: *Fixture, root: []const u8, out_dir: []const u8, extra: []const []const u8) !Run {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(fx.a, &.{
        "overlay",   "materialize",
        "--overlay", "site.overlay.toml",
        "--base",    "base.eb",
        "--out-dir", out_dir,
    });
    try args.appendSlice(fx.a, extra);
    return fx.runCallerEnv(root, args.items, &.{});
}

test "default output and status are unchanged raw bytes" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "raw");
    const base = demo;
    try putBase(&fx, root, base, "");

    const got = try mat(&fx, root, "out", &.{});
    try expectCode("write", got, 0);
    try expectBytes("write stdout", got.stdout, "wrote out/materialized-base.eb and out/provenance.toml\n");
    try expectBytes("write stderr", got.stderr, "");

    const dry = try mat(&fx, root, "dry-out", &.{"--dry-run"});
    try expectCode("dry", dry, 0);
    try expectBytes("dry stdout", dry.stdout, "would write dry-out/materialized-base.eb and dry-out/provenance.toml\n");
    try expectBytes("dry stderr", dry.stderr, "");
    try std.testing.expect(!harness.exists(try join(fx.a, root, "dry-out")));
}

test "check reports drift without creating outputs" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "drift");
    try putBase(&fx, root, demo, "");

    const missing = try mat(&fx, root, "out", &.{"--check"});
    try expectBytes("missing", missing.stdout, "would update out/materialized-base.eb and out/provenance.toml\n");
    try expectBytes("missing stderr", missing.stderr, "");
    try expectCode("missing", missing, 1);
    try std.testing.expect(!harness.exists(try join(fx.a, root, "out")));

    const wrote = try mat(&fx, root, "out", &.{});
    try expectCode("wrote", wrote, 0);

    const current = try mat(&fx, root, "out", &.{"--check"});
    try expectCode("current", current, 0);
    try expectBytes("current", current.stdout, "up to date out/materialized-base.eb and out/provenance.toml\n");
    try expectBytes("current stderr", current.stderr, "");

    const recipe = try join(fx.a, root, "out/materialized-base.eb");
    try writeAt(recipe, "edited by hand\n");
    const drifted_recipe = try mat(&fx, root, "out", &.{"--check"});
    try expectCode("drifted recipe", drifted_recipe, 1);
    try expectBytes("drifted recipe", drifted_recipe.stdout, "would update out/materialized-base.eb and out/provenance.toml\n");
    try expectBytes("drifted recipe stderr", drifted_recipe.stderr, "");
    try expectBytes("hand edit", try readAt(fx.a, recipe), "edited by hand\n");

    const wrote_again = try mat(&fx, root, "out", &.{});
    try expectCode("wrote again", wrote_again, 0);
    const prov = try join(fx.a, root, "out/provenance.toml");
    try writeAt(prov, "edited provenance\n");
    const drifted_prov = try mat(&fx, root, "out", &.{"--check"});
    try expectCode("drifted provenance", drifted_prov, 1);
    try expectBytes("drifted provenance", drifted_prov.stdout, "would update out/materialized-base.eb and out/provenance.toml\n");
    try expectBytes("drifted provenance stderr", drifted_prov.stderr, "");
    try expectBytes("prov edit", try readAt(fx.a, prov), "edited provenance\n");

    const both = try mat(&fx, root, "out", &.{ "--dry-run", "--check" });
    try expectCode("both", both, 2);
    try expectBytes("both stdout", both.stdout, "");
    try harness.expectIn(both, both.stderr, "--dry-run or --check, not both");

    try writeAt(try join(fx.a, root, "base.eb"), "changed upstream\n");
    const stale = try mat(&fx, root, "out", &.{"--check"});
    try expectCode("stale base", stale, 2);
    try harness.expectIn(stale, stale.stderr, "base digest");
}

test "check refuses symlinked outputs" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const base = demo;
    const names = [_][]const u8{ "materialized-base.eb", "provenance.toml" };
    for (names) |name| {
        const root = try work(&fx, name);
        try putBase(&fx, root, base, "");
        const outside = try join(fx.a, root, "outside.txt");
        try writeAt(outside, "external\n");
        const out_dir = try join(fx.a, root, "out");
        try std.Io.Dir.cwd().createDirPath(io, out_dir);
        try std.Io.Dir.cwd().symLink(io, outside, try join(fx.a, out_dir, name), .{});
        const got = try mat(&fx, root, "out", &.{"--check"});
        try expectCode(name, got, 2);
        try expectBytes(name, got.stdout, "");
        try harness.expectIn(got, got.stderr, "symlink");
        const dry = try mat(&fx, root, "out", &.{"--dry-run"});
        try expectCode(name, dry, 2);
        try expectBytes(name, dry.stdout, "");
        try harness.expectIn(dry, dry.stderr, "symlink is not followed");
        try expectBytes(name, try readAt(fx.a, outside), "external\n");
    }
}

test "materialize refuses readonly and symlinks" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try harness.requireNonRoot(&fx);
    const root = try work(&fx, "ro");
    try putBase(&fx, root, demo, "");

    const ro_out = try join(fx.a, root, "ro-out");
    try std.Io.Dir.cwd().createDirPath(io, ro_out);
    const guard = try harness.readonlyDir(ro_out);
    const got_ro = try fx.runCallerEnv(root, &.{
        "overlay",   "materialize",
        "--overlay", "site.overlay.toml",
        "--base",    "base.eb",
        "--out-dir", ro_out,
    }, &.{});
    guard.restore();
    try expectCode("readonly", got_ro, 1);
    try expectBytes("readonly stdout", got_ro.stdout, "");
    try harness.expectIn(got_ro, got_ro.stderr, "cannot write");
    try std.testing.expectEqual(@as(usize, 0), (try listNames(fx.a, ro_out)).len);

    const names = [_][]const u8{ "materialized-base.eb", "provenance.toml" };
    for (names) |name| {
        const sym_out = try join(fx.a, root, try std.fmt.allocPrint(fx.a, "sym-{s}", .{name}));
        try std.Io.Dir.cwd().createDirPath(io, sym_out);
        const outside = try join(fx.a, root, try std.fmt.allocPrint(fx.a, "outside-{s}", .{name}));
        try harness.danglingSymlink(try join(fx.a, sym_out, name), outside);
        const got_sym = try fx.runCallerEnv(root, &.{
            "overlay",   "materialize",
            "--overlay", "site.overlay.toml",
            "--base",    "base.eb",
            "--out-dir", sym_out,
        }, &.{});
        try expectCode(name, got_sym, 1);
        try expectBytes(name, got_sym.stdout, "");
        try harness.expectIn(got_sym, got_sym.stderr, "symlink");
        try std.testing.expect(!harness.exists(outside));
        if (std.mem.eql(u8, name, "provenance.toml")) {
            try std.testing.expect(!harness.exists(try join(fx.a, sym_out, "materialized-base.eb")));
        }
    }
}

test "enospc on materialize write keeps destination clean" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "enospc");
    try putBase(&fx, root, demo, "");
    const target = try join(fx.a, root, "out");
    const got = try fx.runCallerEnv(root, &.{
        "overlay",   "materialize",
        "--overlay", "site.overlay.toml",
        "--base",    "base.eb",
        "--out-dir", target,
    }, &.{.{ "EB_LOCAL_TEST_WRITE_ERRNO", "ENOSPC" }});
    try expectCode("enospc", got, 1);
    try expectBytes("enospc stdout", got.stdout, "");
    try std.testing.expect(std.mem.trim(u8, got.stderr, " \t\r\n").len != 0);
    try harness.expectIn(got, got.stderr, "No space left on device");
    try std.testing.expect(!harness.exists(target));
}

test "dotdot out dir creates only the normalized directory" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "dotdot");
    try putBase(&fx, root, demo, "");
    const got = try mat(&fx, root, "a/b/../../c", &.{});
    try expectCode("dotdot", got, 0);
    try expectBytes("dotdot", got.stdout, "wrote c/materialized-base.eb and c/provenance.toml\n");
    try std.testing.expect(!harness.exists(try join(fx.a, root, "a")));
    try std.testing.expect(harness.pathIsFile(try join(fx.a, root, "c/materialized-base.eb")));
    try std.testing.expect(harness.pathIsFile(try join(fx.a, root, "c/provenance.toml")));

    const failed = try join(fx.a, root, "failed");
    try std.Io.Dir.cwd().createDirPath(io, failed);
    const got_fail = try fx.runCallerEnv(root, &.{
        "overlay",   "materialize",
        "--overlay", "site.overlay.toml",
        "--base",    "base.eb",
        "--out-dir", "failed/a/b/../../c",
    }, &.{.{ "EB_LOCAL_TEST_WRITE_ERRNO", "ENOSPC" }});
    try expectCode("dotdot enospc", got_fail, 1);
    try harness.expectIn(got_fail, got_fail.stderr, "No space left on device");
    try std.testing.expectEqual(@as(usize, 0), (try listNames(fx.a, failed)).len);
}

test "dry run validates and writes nothing" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "dry");
    try putBase(&fx, root, demo, "");
    const got = try mat(&fx, root, "out", &.{"--dry-run"});
    try expectCode("dry", got, 0);
    try expectBytes("dry", got.stdout, "would write out/materialized-base.eb and out/provenance.toml\n");
    try expectBytes("dry stderr", got.stderr, "");
    try std.testing.expect(!harness.exists(try join(fx.a, root, "out")));
}

test "pinned overlay without edits is byte identical" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "pin");
    const base_path = try join(fx.a, root, "base.eb");
    const content = demo;
    try writeAt(base_path, content);
    const overlay = try join(fx.a, root, "site.overlay.toml");
    const text = try pinned(fx.a, content, "rationale = \"pin only\"\n");
    try writeAt(overlay, text);
    const out = try join(fx.a, root, "out");
    try std.Io.Dir.cwd().createDirPath(io, out);
    const repo = try harness.absolutePath(fx.a, build_options.repo_root);
    const got = try fx.runCallerEnv(repo, &.{
        "overlay",   "materialize",
        "--overlay", overlay,
        "--base",    base_path,
        "--out-dir", out,
    }, &.{});
    try expectCode("pin", got, 0);
    const recipe = try join(fx.a, out, "materialized-base.eb");
    try expectBytes("recipe", try readAt(fx.a, recipe), content);
    try harness.expectIn(got, got.stdout, "provenance.toml");
    try harness.expectIn(got, got.stdout, recipe);
}

test "replaces parameters and records provenance" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const repo = try harness.absolutePath(fx.a, build_options.repo_root);
    const base = try join(fx.a, repo, "tests/fixtures/recipe_overlay/base.eb");
    const content = try readAt(fx.a, base);
    const root = try work(&fx, "prov");
    const overlay = try join(fx.a, root, "site.overlay.toml");
    const digest = digestOf(content);
    const text = try std.fmt.allocPrint(fx.a,
        \\overlay_version = 1
        \\base_easyconfig = "base.eb"
        \\base_digest = "{s}"
        \\rationale = "site MPI"
        \\
        \\[replace]
        \\preconfigopts = "--with-slurm"
        \\
        \\[patches]
        \\site = "site-mpi.patch"
        \\
        \\[dependencies.add]
        \\zlib = "('zlib', '1.2.13-GCCcore-13.3.0')"
        \\
    , .{digest});
    try writeAt(overlay, text);
    const got = try fx.runCallerEnv(repo, &.{
        "overlay",   "materialize",
        "--overlay", overlay,
        "--base",    base,
        "--out-dir", root,
    }, &.{});
    try expectCode("replace", got, 0);
    const recipe = try readAt(fx.a, try join(fx.a, root, "materialized-base.eb"));
    try harness.expectIn(got, recipe, "preconfigopts = --with-slurm");
    try harness.expectIn(got, recipe, "('site', 'site-mpi.patch')");
    try harness.expectIn(got, recipe, "('zlib', '1.2.13-GCCcore-13.3.0')");
    const prov = try readAt(fx.a, try join(fx.a, root, "provenance.toml"));
    try harness.expectIn(got, prov, "rationale = \"\"\"");
    try harness.expectIn(got, prov, "site MPI");
    try harness.expectIn(got, prov, &digest);
}

test "add typed pic assignments for kokkos variants" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const arches = [_][]const u8{ "zen4", "icelake" };
    for (arches) |architecture| {
        const root = try work(&fx, architecture);
        const base = try std.fmt.allocPrint(fx.a, "name = 'Kokkos'\nversion = '4.5.01'\nkokkos_arch = '{s}'\n", .{architecture});
        const rest =
            \\
            \\[add]
            \\versionsuffix = "-PIC"
            \\
            \\[add.toolchainopts]
            \\pic = true
            \\
        ;
        try putBase(&fx, root, base, rest);
        const got = try mat(&fx, root, "out", &.{});
        try expectCode(architecture, got, 0);
        const want = try std.fmt.allocPrint(fx.a, "name = 'Kokkos'\nversion = '4.5.01'\nkokkos_arch = '{s}'\nversionsuffix = '-PIC'\ntoolchainopts = {{'pic': True}}\n", .{architecture});
        const recipe = try readAt(fx.a, try join(fx.a, root, "out/materialized-base.eb"));
        try expectBytes(architecture, recipe, want);
        try std.testing.expect(std.mem.indexOf(u8, recipe, "kokkos_pic.py") == null);
    }
}

test "add refuses invalid names before assignment lookup" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const base = "name = 'Kokkos'\n";
    const cases = [_]struct { name: []const u8, message: []const u8 }{
        .{ .name = "foo bar", .message = "invalid Python identifier" },
        .{ .name = "class", .message = "Python keyword" },
        .{ .name = "x' = 1", .message = "invalid Python identifier" },
        .{ .name = "x\" = 1", .message = "invalid Python identifier" },
        .{ .name = "x\nname", .message = "invalid Python identifier" },
        .{ .name = "x; name", .message = "invalid Python identifier" },
    };
    for (cases, 0..) |case, index| {
        const label = case.name;
        const root = try work(&fx, try std.fmt.allocPrint(fx.a, "badname-{d}", .{index}));
        try writeAt(try join(fx.a, root, "base.eb"), base);
        var escaped: std.ArrayList(u8) = .empty;
        for (case.name) |ch| switch (ch) {
            '\\' => try escaped.appendSlice(fx.a, "\\\\"),
            '"' => try escaped.appendSlice(fx.a, "\\\""),
            '\n' => try escaped.appendSlice(fx.a, "\\n"),
            else => try escaped.append(fx.a, ch),
        };
        const overlay = try std.fmt.allocPrint(fx.a, "overlay_version = 1\nbase_digest = \"{s}\"\n\n[add]\n\"{s}\" = \"value\"\n", .{ digestOf(base), escaped.items });
        try writeAt(try join(fx.a, root, "site.overlay.toml"), overlay);
        const out_name = try std.fmt.allocPrint(fx.a, "out-{d}", .{index});
        const got = try mat(&fx, root, out_name, &.{});
        try expectCode(label, got, 2);
        try expectBytes(label, got.stdout, "");
        try harness.expectIn(got, got.stderr, case.message);
        try harness.expectNotIn(got, got.stderr, "already has parameter");
        try std.testing.expect(!harness.exists(try join(fx.a, root, out_name)));
    }
}

test "add refuses newline strings and existing assignments" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const base = "name = 'Kokkos'\n";
    const cases = [_]struct { assignment: []const u8, message: []const u8 }{
        .{ .assignment = "versionsuffix = \"line\\nsecond\"\n", .message = "must not contain a newline" },
        .{ .assignment = "name = \"Other\"\n", .message = "already has parameter 'name'; use [replace]" },
    };
    for (cases, 0..) |case, index| {
        const root = try work(&fx, try std.fmt.allocPrint(fx.a, "addref-{d}", .{index}));
        try writeAt(try join(fx.a, root, "base.eb"), base);
        const overlay = try std.fmt.allocPrint(fx.a, "overlay_version = 1\nbase_digest = \"{s}\"\n\n[add]\n{s}", .{ digestOf(base), case.assignment });
        try writeAt(try join(fx.a, root, "site.overlay.toml"), overlay);
        const out_name = try std.fmt.allocPrint(fx.a, "out-{d}", .{index});
        const got = try mat(&fx, root, out_name, &.{});
        try expectCode(case.message, got, 2);
        try expectBytes(case.message, got.stdout, "");
        try harness.expectIn(got, got.stderr, case.message);
        try std.testing.expect(!harness.exists(try join(fx.a, root, out_name)));
    }
}

test "add emits quote and backslash strings safely" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "quotes");
    const base = "name = 'Kokkos'\n";
    try writeAt(try join(fx.a, root, "base.eb"), base);
    const snippet = "configopts = \"quote ' and backslash \\\\\"\n";
    const overlay = try std.fmt.allocPrint(fx.a, "overlay_version = 1\nbase_digest = \"{s}\"\n\n[add]\n{s}", .{ digestOf(base), snippet });
    try writeAt(try join(fx.a, root, "site.overlay.toml"), overlay);
    const got = try mat(&fx, root, "out", &.{});
    try expectCode("quotes", got, 0);
    const want = "name = 'Kokkos'\nconfigopts = 'quote \\' and backslash \\\\'\n";
    try expectBytes("quotes", try readAt(fx.a, try join(fx.a, root, "out/materialized-base.eb")), want);
}

test "replace typo still fails" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "typo");
    const base = "versionsuffix = ''\n";
    const rest = "\n[replace]\nversionsufix = \"'-PIC'\"\n";
    try putBase(&fx, root, base, rest);
    const got = try mat(&fx, root, "out", &.{});
    try expectCode("typo", got, 2);
    try harness.expectIn(got, got.stderr, "has no parameter 'versionsufix' to replace");
    try std.testing.expect(!harness.exists(try join(fx.a, root, "out")));
}

test "replace multiline parameter consumes all continuation lines" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "multi");
    const base = "easyblock = 'ConfigureMake'\nconfigopts = (\n    '--with-foo '\n    '--with-bar'\n)\nname = 'demo'\n";
    const rest = "\n[replace]\nconfigopts = \"'--with-baz'\"\n";
    try putBase(&fx, root, base, rest);
    const got = try mat(&fx, root, "out", &.{});
    try expectCode("multi", got, 0);
    const want = "easyblock = 'ConfigureMake'\nconfigopts = '--with-baz'\nname = 'demo'\n";
    try expectBytes("multi", try readAt(fx.a, try join(fx.a, root, "out/materialized-base.eb")), want);
}

test "append to array with trailing inline comment stays valid python" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const bodies = [_][]const u8{
        "dependencies = [\n    ('zlib', '1.3'), # compression\n]\n",
        "dependencies = [\n    ('zlib', '1.3') # compression\n]\n",
    };
    const want = "dependencies = [\n    ('zlib', '1.3'), # compression\n    ('pkg', '1.0'),\n]\n";
    const rest = "\n[dependencies.add]\npkg = \"('pkg', '1.0')\"\n";
    for (bodies, 0..) |body, index| {
        const label = try std.fmt.allocPrint(fx.a, "append-{d}", .{index});
        const root = try work(&fx, label);
        try putBase(&fx, root, body, rest);
        const got = try mat(&fx, root, "out", &.{});
        try expectCode(label, got, 0);
        try expectBytes(label, try readAt(fx.a, try join(fx.a, root, "out/materialized-base.eb")), want);
    }
}

test "refuses when base digest changed" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "digest");
    const base = try join(fx.a, root, "base.eb");
    try writeAt(base, "easyblock = 'ConfigureMake'\n");
    const overlay = try join(fx.a, root, "site.overlay.toml");
    try writeAt(overlay, "overlay_version = 1\nbase_digest = \"0000000000000000000000000000000000000000000000000000000000000000\"\n");
    const repo = try harness.absolutePath(fx.a, build_options.repo_root);
    const got = try fx.runCallerEnv(repo, &.{
        "overlay",   "materialize",
        "--overlay", overlay,
        "--base",    base,
    }, &.{});
    try expectCode("digest", got, 2);
    try harness.expectIn(got, got.stderr, "base digest");
}

test "bump and plan forward global options after double dash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const stack = try harness.absolutePath(fx.a, build_options.eb_stack_double);
    const extra = [_][]const u8{ "--help", "-h", "--config", "site.toml", "--profile", "gpu", "--project", "/proj", "--" };
    const actions = [_][]const u8{ "bump", "plan" };
    for (actions) |action| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(fx.a, &.{ "overlay", action, "--eb-stack", stack, "--" });
        try args.appendSlice(fx.a, &extra);
        const root = try work(&fx, action);
        const got = try fx.runCallerEnv(root, args.items, &.{});
        try expectCode(action, got, 0);
        try expectBytes(action, got.stderr, "");
        var want: std.ArrayList(u8) = .empty;
        try want.appendSlice(fx.a, "package\n");
        try want.appendSlice(fx.a, action);
        try want.append(fx.a, '\n');
        for (extra) |arg| {
            try want.appendSlice(fx.a, arg);
            try want.append(fx.a, '\n');
        }
        try expectBytes(action, got.stdout, want.items);
    }

    const root = try work(&fx, "help");
    const help_run = try fx.runCallerEnv(root, &.{ "overlay", "bump", "--eb-stack", stack, "--help" }, &.{});
    try expectCode("help", help_run, 0);
    try harness.expectIn(help_run, help_run.stdout, "eb-local overlay bump");
}

test "bump forwards to eb stack" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const stack = try harness.absolutePath(fx.a, build_options.eb_stack_double);
    const root = try work(&fx, "forward");
    const got = try fx.runCallerEnv(root, &.{
        "overlay",    "bump",
        "--eb-stack", stack,
        "--",         "--easyconfig",
        "foo.eb",
    }, &.{});
    try expectCode("forward", got, 0);
    const joined = try std.mem.replaceOwned(u8, fx.a, got.stdout, "\n", " ");
    try harness.expectIn(got, joined, "package bump");
}

test "materialize reports diagnostics when edits fail" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const cases = [_]struct { base: []const u8, section: []const u8, err: []const u8 }{
        .{ .base = "name = 'demo'\n", .section = "[replace]\nunknown_param = \"'--foo'\"\n", .err = "eb-local: easyconfig has no parameter 'unknown_param' to replace" },
        .{ .base = "patches = [\n    'a.patch',\n", .section = "[patches]\nsite = \"site.patch\"\n", .err = "eb-local: easyconfig patches list has no closing bracket" },
        .{ .base = "dependencies = [('other', '1.0')]\n", .section = "[dependencies.replace]\nunknown_dep = \"('unknown_dep', '2.0')\"\n", .err = "eb-local: easyconfig has no dependency 'unknown_dep' to replace" },
        .{ .base = "dependencies = [('zlib', '1.0'\n", .section = "[dependencies.replace]\nzlib = \"('zlib', '1.2')\"\n", .err = "eb-local: easyconfig dependency 'zlib' has no closing parenthesis" },
    };
    for (cases, 0..) |case, index| {
        const root = try work(&fx, try std.fmt.allocPrint(fx.a, "diag-{d}", .{index}));
        try putBase(&fx, root, case.base, case.section);
        const got = try fx.runCallerEnv(root, &.{
            "overlay",   "materialize",
            "--overlay", "site.overlay.toml",
            "--base",    "base.eb",
        }, &.{});
        try expectCode(case.err, got, 2);
        try expectBytes(case.err, got.stdout, "");
        try harness.expectIn(got, got.stderr, case.err);
    }
}

test "materialize edits keep valid python" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const rows = [_]struct { base: []const u8, fragment: []const u8, expected: []const u8 }{
        .{
            .base = "name = 'demo'   \nversion = '1.0'\r\n",
            .fragment = "[replace]\nname = \"'custom'\"\nversion = \"'2.0'\"\n",
            .expected = "name = 'custom'\nversion = '2.0'\n",
        },
        .{
            .base = "dependencies = [\n    ('zlib', '1.3'),\n]\n",
            .fragment = "[dependencies.add]\npkg = \"('pkg', '1.0')\"\n",
            .expected = "dependencies = [\n    ('zlib', '1.3'),\n    ('pkg', '1.0'),\n]\n",
        },
        .{
            .base = "patches = [\n    # [note]\n    ('fix-[1].patch', 1),\n    ('a]b.patch', 1),\n]\n",
            .fragment = "[patches]\nsite = \"site.patch\"\n",
            .expected = "patches = [\n    # [note]\n    ('fix-[1].patch', 1),\n    ('a]b.patch', 1),\n    ('site', 'site.patch'),\n]\n",
        },
    };
    for (rows, 0..) |row, index| {
        const label = try std.fmt.allocPrint(fx.a, "edit-{d}", .{index});
        const root = try work(&fx, label);
        try putBase(&fx, root, row.base, row.fragment);
        const got = try mat(&fx, root, "out", &.{});
        try expectCode(label, got, 0);
        try expectBytes(label, try readAt(fx.a, try join(fx.a, root, "out/materialized-base.eb")), row.expected);
    }
}

test "materialize dependency replace ignores strings and comments" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "deps");
    const missing_dep = "description = \"needs ('zlib', '0.9')\"\ndependencies = [('other', '1.0')]\n";
    try writeAt(try join(fx.a, root, "missing.eb"), missing_dep);
    const missing_ov = try std.fmt.allocPrint(fx.a, "overlay_version = 1\nbase_digest = \"{s}\"\n[dependencies.replace]\nzlib = \"('zlib', '1.2')\"\n", .{digestOf(missing_dep)});
    try writeAt(try join(fx.a, root, "missing.toml"), missing_ov);
    const got_missing = try fx.runCallerEnv(root, &.{
        "overlay",   "materialize",
        "--overlay", "missing.toml",
        "--base",    "missing.eb",
    }, &.{});
    try expectCode("missing dep", got_missing, 2);
    try harness.expectIn(got_missing, got_missing.stderr, "has no dependency 'zlib' to replace");

    const real_dep = "description = \"('zlib', '0.9')\"\ndependencies = [('zlib', ('1.0', True))]\n";
    try writeAt(try join(fx.a, root, "real.eb"), real_dep);
    const real_ov = try std.fmt.allocPrint(fx.a, "overlay_version = 1\nbase_digest = \"{s}\"\n[dependencies.replace]\nzlib = \"('zlib', '1.2')\"\n", .{digestOf(real_dep)});
    try writeAt(try join(fx.a, root, "real.toml"), real_ov);
    const got_real = try fx.runCallerEnv(root, &.{
        "overlay",   "materialize",
        "--overlay", "real.toml",
        "--base",    "real.eb",
        "--out-dir", "out",
    }, &.{});
    try expectCode("real dep", got_real, 0);
    const want = "description = \"('zlib', '0.9')\"\ndependencies = [('zlib', '1.2')]\n";
    try expectBytes("real dep", try readAt(fx.a, try join(fx.a, root, "out/materialized-real.eb")), want);
}

test "materialize replace and append ignore triple quoted docstrings" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "docstring");
    const base = "\"\"\" header\nname = 'docstring'\npatches = [\n\"\"\"\nname = 'real'\npatches = ['real.patch']\n";
    const rest = "[replace]\nname = \"'custom'\"\n[patches]\nsite = \"site.patch\"\n";
    try putBase(&fx, root, base, rest);
    const got = try mat(&fx, root, "out", &.{});
    try expectCode("docstring", got, 0);
    const want =
        \\""" header
        \\name = 'docstring'
        \\patches = [
        \\"""
        \\name = 'custom'
        \\patches = ['real.patch',
        \\    ('site', 'site.patch')]
        \\
    ;
    try expectBytes("docstring", try readAt(fx.a, try join(fx.a, root, "out/materialized-base.eb")), want);
}

test "materialize missing inputs exit two raw bytes" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "missing");
    const base = "name = 'demo'\n";
    try putBase(&fx, root, base, "");
    const missing_ov = try fx.runCallerEnv(root, &.{
        "overlay",   "materialize",
        "--overlay", "missing.toml",
        "--base",    "base.eb",
        "--check",
    }, &.{});
    try expectCode("missing overlay", missing_ov, 2);
    try expectBytes("missing overlay stdout", missing_ov.stdout, "");
    try expectBytes("missing overlay stderr", missing_ov.stderr, "eb-local: cannot read missing.toml: FileNotFound\n");

    const missing_base = try fx.runCallerEnv(root, &.{
        "overlay",   "materialize",
        "--overlay", "site.overlay.toml",
        "--base",    "missing.eb",
        "--check",
    }, &.{});
    try expectCode("missing base", missing_base, 2);
    try expectBytes("missing base stdout", missing_base.stdout, "");
    try expectBytes("missing base stderr", missing_base.stderr, "eb-local: cannot read missing.eb: FileNotFound\n");
}

test "materialize leaves no partial outputs when provenance write fails" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "partial");
    const base = "name = 'demo'\nversion = '1.0'\n";
    const rest = "[replace]\nversion = \"'2.0'\"\n";
    try putBase(&fx, root, base, rest);

    const out_dir = try join(fx.a, root, "out");
    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    const prev = try join(fx.a, out_dir, "materialized-base.eb");
    try writeAt(prev, "previous\n");
    try std.Io.Dir.cwd().createDirPath(io, try join(fx.a, out_dir, "provenance.toml"));
    const got = try mat(&fx, root, "out", &.{});
    try expectCode("previous", got, 1);
    try expectBytes("previous", try readAt(fx.a, prev), "previous\n");

    const fresh = try join(fx.a, root, "fresh-out");
    try std.Io.Dir.cwd().createDirPath(io, fresh);
    try std.Io.Dir.cwd().createDirPath(io, try join(fx.a, fresh, "provenance.toml"));
    const got_fresh = try mat(&fx, root, "fresh-out", &.{});
    try expectCode("fresh", got_fresh, 1);
    try std.testing.expect(!harness.exists(try join(fx.a, fresh, "materialized-base.eb")));
}

test "unknown overlay keys are refused with exit two" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "unknown");
    const base = "name = 'demo'\nversion = '1.0'\n";
    try writeAt(try join(fx.a, root, "base.eb"), base);
    const digest = digestOf(base);
    const cases = [_]struct { text: []const u8, needle: []const u8 }{
        .{ .text = try std.fmt.allocPrint(fx.a, "overlay_version = 1\nbase_digest = \"{s}\"\n[replaces]\nversion = \"'2.0'\"\n", .{digest}), .needle = "unknown key replaces" },
        .{ .text = try std.fmt.allocPrint(fx.a, "overlay_version = 1\nbase_digest = \"{s}\"\n[dependencies.remove]\nzlib = \"1\"\n", .{digest}), .needle = "unknown key dependencies.remove" },
    };
    for (cases) |case| {
        try writeAt(try join(fx.a, root, "site.overlay.toml"), case.text);
        const out_dir = try join(fx.a, root, "out");
        const got = try fx.runCallerEnv(root, &.{
            "overlay",   "materialize",
            "--overlay", "site.overlay.toml",
            "--base",    "base.eb",
            "--out-dir", out_dir,
        }, &.{});
        try expectCode(case.needle, got, 2);
        try expectBytes(case.needle, got.stdout, "");
        try harness.expectIn(got, got.stderr, case.needle);
        try std.testing.expect(!harness.exists(out_dir));
    }
}

test "version line is unchanged" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "version");
    const got = try fx.runCallerEnv(root, &.{"--version"}, &.{});
    try expectCode("version", got, 0);
    const version_prefix = "eb-local 3.11.1 (" ++ @tagName(builtin.cpu.arch) ++ "-linux-musl";
    if (!std.mem.startsWith(u8, got.stdout, version_prefix)) {
        std.debug.print("version stdout:\n{s}\n", .{got.stdout});
        return error.TestExpectedEqual;
    }
}

test "unreadable existing outputs exit two" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const base = "name = 'demo'\n";
    const names = [_][]const u8{ "materialized-base.eb", "provenance.toml" };
    for (names) |bad_name| {
        const root = try work(&fx, bad_name);
        try putBase(&fx, root, base, "");
        try std.Io.Dir.cwd().createDirPath(io, try join(fx.a, root, bad_name));
        const got = try mat(&fx, root, ".", &.{"--check"});
        try expectCode(bad_name, got, 2);
        try expectBytes(bad_name, got.stdout, "");
        const needle = try std.fmt.allocPrint(fx.a, "eb-local: cannot read ./{s}:", .{bad_name});
        try harness.expectIn(got, got.stderr, needle);
        const dry = try mat(&fx, root, ".", &.{"--dry-run"});
        try expectCode(bad_name, dry, 2);
        try expectBytes(bad_name, dry.stdout, "");
        const dry_needle = try std.fmt.allocPrint(fx.a, "eb-local: cannot read ./{s}: IsDir", .{bad_name});
        try harness.expectIn(dry, dry.stderr, dry_needle);
    }
}

test "provenance toml escapes rationale triple quotes and backslashes" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "rationale");
    const base = "name = 'demo'\n";
    const rationale = "keep \\ and \"\"\" and trailing \"";
    var escaped: std.ArrayList(u8) = .empty;
    for (rationale) |ch| switch (ch) {
        '\\' => try escaped.appendSlice(fx.a, "\\\\"),
        '"' => try escaped.appendSlice(fx.a, "\\\""),
        else => try escaped.append(fx.a, ch),
    };
    const overlay = try std.fmt.allocPrint(fx.a, "overlay_version = 1\nbase_digest = \"{s}\"\nrationale = \"{s}\"\n", .{ digestOf(base), escaped.items });
    try writeAt(try join(fx.a, root, "base.eb"), base);
    try writeAt(try join(fx.a, root, "site.overlay.toml"), overlay);
    const got = try mat(&fx, root, "out", &.{});
    try expectCode("rationale", got, 0);
    const prov = try readAt(fx.a, try join(fx.a, root, "out/provenance.toml"));
    const overlay_digest = digestOf(overlay);
    const base_digest = digestOf(base);
    const want = try std.fmt.allocPrint(fx.a,
        \\provenance_version = 1
        \\base_easyconfig = "base.eb"
        \\base_digest = "{s}"
        \\overlay_file = "site.overlay.toml"
        \\overlay_digest = "{s}"
        \\materialized_easyconfig = "materialized-base.eb"
        \\rationale = """
        \\keep \\ and \"\"\" and trailing \"
        \\"""
        \\
    , .{ base_digest, overlay_digest });
    try expectBytes("provenance", prov, want);
}

test "equality comparison does not mask parameter or array assignment" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "eq");
    const base = "configopts == '--ignore'\nconfigopts = '--old'\ndependencies == []\ndependencies = [\n    ('zlib', '1.3'),\n]\n";
    const rest = "\n[replace]\nconfigopts = \"'--new'\"\n\n[dependencies.add]\npkg = \"('pkg', '1.0')\"\n";
    try putBase(&fx, root, base, rest);
    const got = try mat(&fx, root, "out", &.{});
    try expectCode("equality", got, 0);
    const recipe = try readAt(fx.a, try join(fx.a, root, "out/materialized-base.eb"));
    try harness.expectIn(got, recipe, "configopts == '--ignore'\n");
    try harness.expectIn(got, recipe, "configopts = '--new'\n");
    try harness.expectIn(got, recipe, "dependencies == []\n");
    try harness.expectIn(got, recipe, "('pkg', '1.0')");
}

test "malformed overlay reports file and line" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const root = try work(&fx, "malformed");
    const base = "name = 'Demo'\nversion = '1.0'\n";
    try writeAt(try join(fx.a, root, "base.eb"), base);
    const digest = digestOf(base);
    const dup = try std.fmt.allocPrint(fx.a, "base_digest = \"{s}\"\nrationale = \"a\"\nrationale = \"b\"\n", .{digest});
    const unknown = try std.fmt.allocPrint(fx.a, "base_digest = \"{s}\"\n[bogus]\nx = \"1\"\n", .{digest});
    const badver = try std.fmt.allocPrint(fx.a, "overlay_version = 2\nbase_digest = \"{s}\"\n", .{digest});
    const cases = [_]struct { name: []const u8, payload: []const u8, needle: []const u8 }{
        .{ .name = "trunc.overlay.toml", .payload = "overlay_version = 1\n[replace\n", .needle = "trunc.overlay.toml:2:" },
        .{ .name = "dup.overlay.toml", .payload = dup, .needle = "dup.overlay.toml:3:" },
        .{ .name = "unknown.overlay.toml", .payload = unknown, .needle = "unknown.overlay.toml:2: unknown key bogus" },
        .{ .name = "badver.overlay.toml", .payload = badver, .needle = "badver.overlay.toml:1: overlay_version must be 1" },
        .{ .name = "baddigest.overlay.toml", .payload = "overlay_version = 1\nbase_digest = \"short\"\n", .needle = "baddigest.overlay.toml:2: base_digest must be a SHA-256 hex digest" },
    };
    for (cases) |case| {
        try writeAt(try join(fx.a, root, case.name), case.payload);
        const got = try fx.runCallerEnv(root, &.{
            "overlay",   "materialize",
            "--overlay", case.name,
            "--base",    "base.eb",
            "--out-dir", "out",
        }, &.{});
        try expectCode(case.name, got, 2);
        try expectBytes(case.name, got.stdout, "");
        try harness.expectIn(got, got.stderr, case.needle);
        try std.testing.expect(!harness.exists(try join(fx.a, root, "out")));
    }
}

test "stdout enospc reports error on stderr" {
    var fx = try Fixture.init();
    defer fx.deinit();
    if (!harness.exists("/dev/full")) return harness.skipOrFail(&fx, "/dev/full is required");
    const modes = [_]struct { name: []const u8, extra: []const []const u8 }{
        .{ .name = "dry-run", .extra = &.{"--dry-run"} },
        .{ .name = "check", .extra = &.{"--check"} },
        .{ .name = "write", .extra = &.{} },
    };
    for (modes) |mode| {
        const root = try work(&fx, mode.name);
        try putBase(&fx, root, demo, "");
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(fx.a, &.{
            "overlay",   "materialize",
            "--overlay", "site.overlay.toml",
            "--base",    "base.eb",
            "--out-dir", "out",
        });
        try args.appendSlice(fx.a, mode.extra);
        const got = try fx.runCallerEnvStdoutFile(root, args.items, &.{}, "/dev/full");
        try expectCode(mode.name, got, 1);
        try harness.expectIn(got, got.stderr, "cannot write the result:");
    }
}
