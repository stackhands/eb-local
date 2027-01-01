const std = @import("std");
const harness = @import("harness.zig");

const Fixture = harness.Fixture;
const Run = harness.Run;
const io = std.testing.io;

fn expectCode(run: Run, code: u8) !void {
    try harness.expectExit(run, code);
}

fn expectHas(run: Run, needle: []const u8) !void {
    try harness.expectIn(run, run.stdout, needle);
}

fn expectLacks(run: Run, needle: []const u8) !void {
    try harness.expectNotIn(run, run.stdout, needle);
}

fn expectEnds(run: Run, suffix: []const u8) !void {
    if (std.mem.endsWith(u8, harness.rstrip(run.stdout), suffix)) return;
    std.debug.print("stdout does not end with {s}\n", .{suffix});
    std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ run.code, run.stdout, run.stderr });
    return error.TestExpectedEqual;
}

fn expectWords(fx: *Fixture, run: Run, line: []const u8, want: []const []const u8) !void {
    const got = try harness.words(fx.a, line);
    var same = got.len == want.len;
    if (same) for (got, want) |g, w| {
        if (!std.mem.eql(u8, g, w)) same = false;
    };
    if (same) return;
    std.debug.print("words differ in: {s}\n", .{line});
    std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ run.code, run.stdout, run.stderr });
    return error.TestExpectedEqual;
}

fn lineAt(fx: *Fixture, run: Run, index: usize) ![]const u8 {
    const lines = try harness.stdoutLines(fx.a, run.stdout);
    if (index >= lines.len) {
        std.debug.print("stdout has {d} lines, wanted {d}\n{s}\n", .{ lines.len, index, run.stdout });
        return error.TestExpectedEqual;
    }
    return lines[index];
}

fn lastLine(fx: *Fixture, run: Run) ![]const u8 {
    const lines = try harness.stdoutLines(fx.a, run.stdout);
    if (lines.len == 0) return error.TestExpectedEqual;
    return lines[lines.len - 1];
}

fn noTrailingBlank(run: Run) !void {
    var start: usize = 0;
    while (start < run.stdout.len) {
        const nl = std.mem.indexOfScalarPos(u8, run.stdout, start, '\n') orelse run.stdout.len;
        const line = run.stdout[start..nl];
        if (!std.mem.eql(u8, line, harness.rstrip(line))) {
            std.debug.print("a line ends in a blank: {s}\n", .{line});
            return error.TestExpectedEqual;
        }
        if (nl == run.stdout.len) break;
        start = nl + 1;
    }
}

fn shlexQuote(a: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len == 0) return a.dupe(u8, "''");
    const safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./-_";
    for (text) |c| if (std.mem.indexOfScalar(u8, safe, c) == null) {
        var out: std.ArrayList(u8) = .empty;
        try out.append(a, '\'');
        for (text) |ch| {
            if (ch == '\'') try out.appendSlice(a, "'\"'\"'") else try out.append(a, ch);
        }
        try out.append(a, '\'');
        return out.items;
    };
    return a.dupe(u8, text);
}

fn writeAt(fx: *Fixture, parts: []const []const u8, data: []const u8) ![]u8 {
    const path = try fx.path(parts);
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    return path;
}

fn withoutSiteFile(fx: *Fixture, extra: []const [2][]const u8) !Run {
    const xdg = try fx.path(&.{"xdg"});
    const repo = try fx.path(&.{"repo"});
    const empty_bin = try fx.path(&.{"empty-bin"});
    try std.Io.Dir.cwd().createDirPath(io, empty_bin);
    var list: std.ArrayList([2][]const u8) = .empty;
    try list.append(fx.a, .{ "EB_LOCAL_CONFIG", "" });
    try list.append(fx.a, .{ "XDG_CONFIG_HOME", xdg });
    try list.append(fx.a, .{ "SLURM_JOB_ID", "" });
    try list.append(fx.a, .{ "PATH", empty_bin });
    try list.append(fx.a, .{ "EESSI_CVMFS_REPO", repo });
    try list.appendSlice(fx.a, extra);
    return fx.runTool(&.{"doctor"}, list.items);
}

fn doctorExpected(fx: *Fixture) ![]u8 {
    const repo = try harness.absolutePath(fx.a, build_options.repo_root);
    const path = try std.fs.path.join(fx.a, &.{ repo, "tests/fixtures/doctor-without-workspace.txt" });
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, fx.a, .limited(1 << 20));
    var tz_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tz_n = try std.Io.Dir.realPathFileAbsolute(io, "/etc/localtime", &tz_buf);
    const tz = tz_buf[0..tz_n];
    const root = try replaceAll(fx.a, raw, "{root}", fx.root);
    const user = try replaceAll(fx.a, root, "{user}", fx.user);
    const zone = try replaceAll(fx.a, user, "{timezone}", tz);
    return replaceAll(fx.a, zone, "{eessi_repo}", "/nonexistent/eb-local-eessi");
}

fn replaceAll(a: std.mem.Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| {
        try out.appendSlice(a, haystack[i..at]);
        try out.appendSlice(a, replacement);
        i = at + needle.len;
    }
    try out.appendSlice(a, haystack[i..]);
    return out.items;
}

const build_options = @import("build_options");

test "list shows each module for each target" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.twoTargets();
    const run = try fx.runTool(&.{"list"}, &.{.{ "SLURM_JOB_ID", "" }});
    try expectCode(run, 0);
    const lines = try harness.stdoutLines(fx.a, run.stdout);
    try harness.expectIn(run, lines[0], "2 module(s) for 2 CPU target(s)");
    try expectWords(&fx, run, lines[1], &.{ "MODULE", "zen2", "zen4" });
    try expectWords(&fx, run, lines[2], &.{ "GSL/2.8-GCC-15.2.0", "x", "x" });
    try expectWords(&fx, run, lines[3], &.{ "pigz/2.8-GCCcore-15.2.0", "x", "-" });
    try harness.expectIn(run, lines[lines.len - 1], "Load EESSI");
    try noTrailingBlank(run);
}

test "list names what this nodes target lacks" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.twoTargets();
    const run = try fx.runTool(&.{"list"}, &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
        .{ "EESSI_VERSION", "2026.06" },
    });
    try expectCode(run, 0);
    try expectWords(&fx, run, try lineAt(&fx, run, 1), &.{ "MODULE", "zen2", "zen4*" });
    try expectHas(run, "Not built for this node's target, x86_64/amd/zen4 (*): pigz/2.8-GCCcore-15.2.0.");
    const other = try fx.runTool(&.{"list"}, &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/intel/icelake" },
    });
    try harness.expectIn(other, other.stdout, "Nothing is built for this node's target, x86_64/intel/icelake");
}

test "list narrows to names and versions" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.twoTargets();
    const filters = [_][]const u8{ "GSL", "GSL/2.8-GCC-15.2.0" };
    for (filters) |filter| {
        const run = try fx.runTool(&.{ "list", filter }, &.{.{ "SLURM_JOB_ID", "" }});
        try expectCode(run, 0);
        try expectHas(run, "1 module(s)");
        try expectLacks(run, "pigz");
    }
    const partial = try fx.runTool(&.{ "list", "GS" }, &.{.{ "SLURM_JOB_ID", "" }});
    try harness.expectIn(partial, partial.stdout, "Nothing that matches");
    const all = try fx.runTool(&.{ "list", "--all" }, &.{.{ "SLURM_JOB_ID", "" }});
    try expectCode(all, 2);
}

test "list without missing is unchanged raw bytes" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.twoTargets();
    const run = try fx.runTool(&.{"list"}, &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
        .{ "EESSI_VERSION", "2026.06" },
    });
    const expected = try std.fmt.allocPrint(fx.a,
        \\{s}: 2 module(s) for 2 CPU target(s)
        \\MODULE                   zen2  zen4*
        \\GSL/2.8-GCC-15.2.0       x     x
        \\pigz/2.8-GCCcore-15.2.0  x     -
        \\Not built for this node's target, x86_64/amd/zen4 (*): pigz/2.8-GCCcore-15.2.0.
        \\Build them in an allocation on this node type; each target needs its own build.
        \\
    , .{fx.prefix});
    try expectCode(run, 0);
    try harness.expectEqualBytes(run, run.stdout, expected);
    try harness.expectEqualBytes(run, run.stderr, "");
}

test "list missing prints only missing modules for this node" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.twoTargets();
    const here = &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
        .{ "EESSI_VERSION", "2026.06" },
    };
    const missing = try fx.runTool(&.{ "list", "--missing" }, here);
    try expectCode(missing, 0);
    try harness.expectEqualBytes(missing, missing.stdout, "pigz/2.8-GCCcore-15.2.0\n");

    const filtered = try fx.runTool(&.{ "list", "--missing", "GSL" }, here);
    try expectCode(filtered, 0);
    try harness.expectEqualBytes(filtered, filtered.stdout, "");
    try harness.expectEqualBytes(filtered, filtered.stderr, "");

    const empty_target = try fx.runTool(&.{ "list", "--missing" }, &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/intel/icelake" },
        .{ "EESSI_VERSION", "2026.06" },
    });
    try expectCode(empty_target, 0);
    try harness.expectEqualBytes(empty_target, empty_target.stdout, "GSL/2.8-GCC-15.2.0\npigz/2.8-GCCcore-15.2.0\n");

    const no_eessi = try fx.runTool(&.{ "list", "--missing" }, &.{.{ "SLURM_JOB_ID", "" }});
    try expectCode(no_eessi, 2);
    try harness.expectIn(no_eessi, no_eessi.stderr, "needs EESSI loaded");

    const conflict = try fx.runTool(&.{ "list", "--missing", "--json" }, &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
    });
    try expectCode(conflict, 2);
    try harness.expectIn(conflict, conflict.stderr, "--missing or --json");
}

test "list matches software subdir with trailing slash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.twoTargets();
    const env = &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4/" },
        .{ "EESSI_VERSION", "2026.06" },
    };
    const missing = try fx.runTool(&.{ "list", "--missing" }, env);
    try expectCode(missing, 0);
    try harness.expectEqualBytes(missing, missing.stdout, "pigz/2.8-GCCcore-15.2.0\n");
    const listing = try fx.runTool(&.{"list"}, env);
    try expectCode(listing, 0);
    try expectWords(&fx, listing, try lineAt(&fx, listing, 1), &.{ "MODULE", "zen2", "zen4*" });
}

test "list of an empty prefix and a symlinked tree" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const run = try fx.runTool(&.{"list"}, &.{.{ "SLURM_JOB_ID", "" }});
    try expectCode(run, 0);
    try expectHas(run, "Nothing is installed");
    const elsewhere = try fx.path(&.{"elsewhere"});
    try std.Io.Dir.cwd().createDirPath(io, fx.prefix);
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ elsewhere, "versions" }));
    try std.Io.Dir.cwd().symLink(io, try std.fs.path.join(fx.a, &.{ elsewhere, "versions" }), try std.fs.path.join(fx.a, &.{ fx.prefix, "versions" }), .{});
    const real = try std.fs.path.join(fx.a, &.{ elsewhere, "versions", "2026.06", "software", "linux", "x86_64", "amd", "zen2" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ real, "software" }));
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ real, "modules", "all", "x" }));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(fx.a, &.{ real, "modules", "all", "x", "1.lua" }), .data = "" });
    const again = try fx.runTool(&.{"list"}, &.{.{ "SLURM_JOB_ID", "" }});
    try harness.expectIn(again, again.stdout, "Nothing is installed");
}

test "doctor in a good allocation finds nothing that stops a build" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const run = try fx.runTool(&.{"doctor"}, &.{});
    try expectCode(run, 0);
    const space = try std.fmt.allocPrint(fx.a, "ok   Slurm job 123: build space {s}", .{fx.job});
    try expectHas(run, space);
    try expectHas(run, "does not exist yet; the first build creates it");
    try expectLacks(run, "FAIL");
    try expectEnds(run, "Nothing above stops a build.");
    try std.testing.expect(!harness.exists(fx.prefix));
}

test "doctor without workspace is byte identical" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const run = try fx.runToolClean(&.{"doctor"}, &.{.{ "PATH", "" }});
    const expected = try doctorExpected(&fx);
    try expectCode(run, 0);
    try harness.expectEqualBytes(run, run.stdout, expected);
    try harness.expectEqualBytes(run, run.stderr, "");
}

test "doctor rejects duplicate workspace flag" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const ws1 = try fx.path(&.{"ws1"});
    const ws2 = try fx.path(&.{"ws2"});
    try std.Io.Dir.cwd().createDirPath(io, ws1);
    try std.Io.Dir.cwd().createDirPath(io, ws2);
    const run = try fx.runTool(&.{ "doctor", "--workspace", ws1, "--workspace", ws2 }, &.{.{ "SLURM_JOB_ID", "" }});
    try expectCode(run, 2);
    try harness.expectEqualBytes(run, run.stdout, "");
    try harness.expectIn(run, run.stderr, "doctor takes one --workspace");
}

test "doctor reports an xalt only preload as info" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const xalt = "/opt/xalt/current/lib64/libxalt_init.so:";
    const run = try fx.runTool(&.{"doctor"}, &.{.{ "LD_PRELOAD", xalt }});
    try expectCode(run, 0);
    try expectHas(run, "info LD_PRELOAD loads only XALT's libxalt_init.so");
    try expectLacks(run, "warn LD_PRELOAD is set");
    const mixed = try std.fmt.allocPrint(fx.a, "{s}/home/u/other.so", .{xalt});
    const again = try fx.runTool(&.{"doctor"}, &.{.{ "LD_PRELOAD", mixed }});
    try harness.expectIn(again, again.stdout, "warn LD_PRELOAD is set");
    try harness.expectNotIn(again, again.stdout, "XALT");
}

test "doctor names variables left in the shell" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const run = try fx.runTool(&.{"doctor"}, &.{
        .{ "EASYBUILD_INSTALLPATH", "/elsewhere" },
        .{ "LD_LIBRARY_PATH", "/host/lib" },
        .{ "EESSI_USER_INSTALL", fx.prefix },
    });
    try expectCode(run, 0);
    try expectHas(run, "warn EASYBUILD_INSTALLPATH=/elsewhere is set in this shell");
    try expectHas(run, "warn LD_LIBRARY_PATH is set");
    try expectHas(run, "ok   EESSI_USER_INSTALL names your prefix");
}

test "doctor takes what eessi extend set for eb local env as its own" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try std.Io.Dir.cwd().createDirPath(io, fx.prefix);
    const install = try std.fs.path.join(fx.a, &.{ fx.prefix, "versions", "2026.06", "software", "linux", "x86_64", "amd", "zen4" });
    const shell = [_][2][]const u8{
        .{ "EESSI_USER_INSTALL", fx.prefix },
        .{ "EASYBUILD_INSTALLPATH", install },
        .{ "EASYBUILD_PREFIX", "/tmp/u/easybuild" },
        .{ "LOADEDMODULES", "EESSI/2026.06:EasyBuild/5.4.2:EESSI-extend/2026.06-easybuild" },
    };
    const run = try fx.runTool(&.{"doctor"}, &shell);
    try expectCode(run, 0);
    try expectLacks(run, "warn EASYBUILD");
    try expectHas(run, "ok   EASYBUILD_INSTALLPATH is in your prefix, as EESSI-extend sets it when eb-local env loads it\n");
    try expectHas(run, "ok   EASYBUILD_PREFIX is EESSI-extend's own, set when eb-local env loads it\n");
    const changes = [_][2][]const u8{
        .{ "LOADEDMODULES", "EESSI/2026.06" },
        .{ "EASYBUILD_INSTALLPATH", "/elsewhere" },
    };
    for (changes) |change| {
        // The changed key is also in the first four. The later put wins in runTool
        // because overrides are applied in order.
        var list: std.ArrayList([2][]const u8) = .empty;
        try list.appendSlice(fx.a, &shell);
        try list.append(fx.a, change);
        const again = try fx.runTool(&.{"doctor"}, list.items);
        try expectCode(again, 0);
        try harness.expectIn(again, again.stdout, "warn EASYBUILD_PREFIX=/tmp/u/easybuild is set in this shell");
        try harness.expectIn(again, again.stdout, "warn EASYBUILD_INSTALLPATH=");
    }
}

test "doctor says what is wrong with the node local mount and what to change" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const run = try fx.runTool(&.{"doctor"}, &.{.{ "CONTROL_FSTYPE", "tmpfs" }});
    try expectCode(run, 1);
    const text = try std.fmt.allocPrint(fx.a, "FAIL Slurm job 123: the node-local mount {s} is on tmpfs, not xfs; builds refuse it. A build's workspace must be on node-local disk, not shared or memory-backed storage; storage.node_local_fstype, xfs [site {s}:3], names the nodes' file system", .{ fx.job, fx.config });
    try expectHas(run, text);
}

test "doctor names where a refused prefix and its storage were set" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const shared = try fx.path(&.{ "shared", "install" });
    const run = try fx.runTool(&.{"doctor"}, &.{.{ "EB_LOCAL_PREFIX", shared }});
    try expectCode(run, 1);
    const parent = try fx.path(&.{"shared"});
    const text = try std.fmt.allocPrint(fx.a, "FAIL the install prefix {s} [environment EB_LOCAL_PREFIX] is under {s}, shared scratch in storage.shared_scratch [site {s}:4]; builds refuse it. Installs, sources and logs must outlive the job and not be on shared scratch; set a prefix on durable storage you own with prefix in your eb-local configuration, EB_LOCAL_PREFIX, or --project DIR for a project\n", .{ shared, parent, fx.config });
    try expectHas(run, text);
}

test "doctor refuses a prefix under a linked node local root" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const real = try fx.path(&.{"real-nodes"});
    try std.Io.Dir.cwd().createDirPath(io, real);
    const link = try fx.path(&.{"nodes-link"});
    try std.Io.Dir.cwd().symLink(io, real, link, .{});
    const prefix = try std.fs.path.join(fx.a, &.{ real, "install" });
    const site = try writeAt(&fx, &.{"linked-root.toml"}, try std.fmt.allocPrint(fx.a,
        \\[storage]
        \\node_local_root = "{s}"
        \\node_local_mount = "%u.%j"
        \\node_local_fstype = "xfs"
        \\shared_scratch = ["/scratch"]
        \\
    , .{link}));
    try harness.chmodPath(site, 0o644);
    const run = try fx.runTool(&.{ "--config", site, "doctor" }, &.{
        .{ "EB_LOCAL_PREFIX", prefix },
        .{ "SLURM_JOB_ID", "" },
    });
    try expectCode(run, 1);
    const lead = try std.fmt.allocPrint(fx.a, "FAIL the install prefix {s} [environment EB_LOCAL_PREFIX] is under {s}, ", .{ prefix, real });
    try expectHas(run, lead);
    try expectHas(run, "node-local storage below storage.node_local_root");
    try std.testing.expectEqual(@as(usize, 1), harness.countOf(run.stdout, "FAIL the install prefix"));
}

test "doctor fails on a project directory others can write" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const project = try fx.path(&.{ "durable", "project" });
    try std.Io.Dir.cwd().createDirPath(io, project);
    try harness.chmodPath(project, 0o2777);
    const bad = try fx.runTool(&.{ "doctor", "--project", project }, &.{});
    try expectCode(bad, 1);
    try expectHas(bad, "FAIL project directory");
    try expectHas(bad, "writable by others");
    try harness.chmodPath(project, 0o770);
    const warn = try fx.runTool(&.{ "doctor", "--project", project }, &.{});
    try expectCode(warn, 0);
    try expectHas(warn, "warn project directory");
    try expectHas(warn, "chmod g+s");
}

test "doctor outside an allocation and with modules off modulepath" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.install("x86_64/amd/zen2", "GSL/2.8-GCC-15.2.0");
    const off = try std.fmt.allocPrint(fx.a, "/somewhere/else:{s}", .{fx.eessi_modules});
    const run = try fx.runTool(&.{"doctor"}, &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "SLURM_CLUSTER_NAME", "cluster" },
        .{ "MODULEPATH", off },
    });
    try expectCode(run, 0);
    try expectHas(run, "info not in a Slurm job");
    try expectHas(run, "warn your modules are not on MODULEPATH");
    const inside = try std.fs.path.join(fx.a, &.{ fx.prefix, "versions", "2026.06", "software", "linux", "x86_64", "amd", "zen2", "modules", "all" });
    const on = try std.fmt.allocPrint(fx.a, "/somewhere/else:{s}:{s}", .{ fx.eessi_modules, inside });
    const seen = try fx.runTool(&.{"doctor"}, &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "SLURM_CLUSTER_NAME", "cluster" },
        .{ "MODULEPATH", on },
    });
    try harness.expectIn(seen, seen.stdout, "ok   your modules are on MODULEPATH");
    const extra = try fx.runTool(&.{ "doctor", "extra" }, &.{});
    try expectCode(extra, 2);
}

test "doctor fails where no directory on modulepath holds the eessi module" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withoutHostPaths(&outer, &.{ "/etc/eb-local/config.toml", "/etc/eb-local.conf" }, struct {
        fn body(fx: *Fixture) !void {
            const repo = try fx.path(&.{"repo"});
            const paths = [_][]const u8{ "", "/somewhere/else" };
            for (paths) |modulepath| {
                const run = try fx.runTool(&.{"doctor"}, &.{
                    .{ "MODULEPATH", modulepath },
                    .{ "EESSI_CVMFS_REPO", repo },
                });
                try expectCode(run, 1);
                const text = try std.fmt.allocPrint(fx.a, "FAIL no directory on MODULEPATH in this shell holds stack.module, EESSI/2026.06 [default], so builds, env and dev cannot load it; module use {s}/init/modules adds EESSI's module directory\n", .{repo});
                try expectHas(run, text);
                try expectEnds(run, "Something above says FAIL; builds stop there.");
            }
            const tcl = try fx.path(&.{"tcl"});
            try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ tcl, "EESSI" }));
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(fx.a, &.{ tcl, "EESSI", "2026.06" }), .data = "#%Module\n" });
            const modulepath = try std.fmt.allocPrint(fx.a, "/somewhere/else:{s}", .{tcl});
            const plain = try fx.runTool(&.{"doctor"}, &.{.{ "MODULEPATH", modulepath }});
            try expectCode(plain, 0);
            try expectLacks(plain, "holds stack.module");
            const named = try fx.runTool(&.{"doctor"}, &.{
                .{ "MODULEPATH", modulepath },
                .{ "EB_LOCAL_STACK_MODULE", "EESSI" },
            });
            try expectCode(named, 0);
            try expectLacks(named, "holds stack.module");
            const custom = try fx.runTool(&.{"doctor"}, &.{.{ "EB_LOCAL_STACK_MODULE", "site/eessi" }});
            try harness.expectIn(custom, custom.stdout, "holds stack.module, site/eessi [environment EB_LOCAL_STACK_MODULE], so");
            const no_module = try fx.runTool(&.{"doctor"}, &.{
                .{ "LMOD_CMD", "" },
                .{ "MODULESHOME", "" },
                .{ "MODULEPATH", "" },
            });
            try harness.expectNotIn(no_module, no_module.stdout, "holds stack.module");
            const bare = try withoutSiteFile(fx, &.{.{ "MODULEPATH", "" }});
            try harness.expectIn(bare, bare.stdout, "warn no directory on MODULEPATH in this shell holds stack.module");
        }
    }.body);
}

test "doctor fails on a secret every build would stop on" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withoutHostPaths(&outer, &.{ "/etc/eb-local/config.toml", "/etc/eb-local.conf" }, struct {
        fn body(fx: *Fixture) !void {
            const secret = [_][2][]const u8{.{ "EB_LOCAL_SECRET_MY_LICENCE_KEY", "env:MY_LICENCE_SRC" }};
            const run = try fx.runTool(&.{"doctor"}, &secret);
            try expectCode(run, 1);
            try expectHas(run, "FAIL secret MY_LICENCE_KEY: MY_LICENCE_SRC is not set");
            try expectHas(run, "every build stops there, whether or not it uses MY_LICENCE_KEY. Name in build.secrets the secrets builds need, or in EB_LOCAL_BUILD_SECRETS those one build needs\n");
            try expectEnds(run, "Something above says FAIL; builds stop there.");
            const build = try fx.runWrapper(&.{"recipe.eb"}, &secret);
            try expectCode(build, 2);
            try harness.expectIn(build, build.stderr, "MY_LICENCE_SRC is not set");

            const value = "licence-value-27000";
            var with_value: std.ArrayList([2][]const u8) = .empty;
            try with_value.append(fx.a, .{ "MY_LICENCE_SRC", value });
            try with_value.appendSlice(fx.a, &secret);
            const ok = try fx.runTool(&.{"doctor"}, with_value.items);
            try expectCode(ok, 0);
            try expectHas(ok, "ok   secret MY_LICENCE_KEY can be read from env:MY_LICENCE_SRC");
            try harness.expectNotIn(ok, ok.stdout, value);
            try harness.expectNotIn(ok, ok.stderr, value);
            try expectEnds(ok, "Nothing above stops a build.");

            var short: std.ArrayList([2][]const u8) = .empty;
            try short.append(fx.a, .{ "MY_LICENCE_SRC", "x7q" });
            try short.appendSlice(fx.a, &secret);
            const brief = try fx.runTool(&.{"doctor"}, short.items);
            try expectCode(brief, 0);
            try expectHas(brief, "warn secret MY_LICENCE_KEY from env:MY_LICENCE_SRC is shorter than 4 bytes");
            try harness.expectNotIn(brief, brief.stdout, "x7q");
            try harness.expectNotIn(brief, brief.stderr, "x7q");

            const no_site = try withoutSiteFile(fx, &secret);
            try harness.expectIn(no_site, no_site.stdout, "warn secret MY_LICENCE_KEY: MY_LICENCE_SRC is not set");
        }
    }.body);
}

test "doctor without a site file judges eb local eb" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withoutHostPaths(&outer, &.{ "/etc/eb-local/config.toml", "/etc/eb-local.conf" }, struct {
        fn body(fx: *Fixture) !void {
            const init = try fx.path(&.{ "repo", "versions", "2026.06", "init", "lmod", "bash" });
            const run = try withoutSiteFile(fx, &.{});
            try expectCode(run, 1);
            try expectHas(run, "ok   builds use a private workspace on this workstation's local disk");
            const missing = try std.fmt.allocPrint(fx.a, "FAIL {s} is missing, so `eb-local eb` stops", .{init});
            try expectHas(run, missing);
            try std.testing.expectEqual(@as(usize, 2), harness.countOf(run.stdout, "FAIL"));

            try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(init).?);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init, .data = "" });
            const ready = try withoutSiteFile(fx, &.{});
            try expectCode(ready, 0);
            try expectLacks(ready, "FAIL");
            const sources = try std.fmt.allocPrint(fx.a, "ok   `eb-local eb` applies {s}", .{init});
            try expectHas(ready, sources);
            const quoted = try shlexQuote(fx.a, fx.prefix);
            const exported = try std.fmt.allocPrint(fx.a, "ok   `eb-local eb` exports EESSI_USER_INSTALL={s}, the prefix selected by configuration", .{quoted});
            try expectHas(ready, exported);
            try expectEnds(ready, "Nothing above stops a build.");

            const project = try fx.path(&.{"project"});
            const absent = try withoutSiteFile(fx, &.{.{ "EESSI_PROJECT_INSTALL", project }});
            try expectCode(absent, 1);
            const refused = try std.fmt.allocPrint(fx.a, "FAIL EESSI_PROJECT_INSTALL={s} is not a directory, so EESSI-extend refuses to load and `eb-local eb` stops", .{project});
            try expectHas(absent, refused);
            try std.Io.Dir.cwd().createDirPath(io, project);
            const made = try withoutSiteFile(fx, &.{
                .{ "EB_LOCAL_PROJECT", project },
                .{ "EESSI_PROJECT_INSTALL", project },
            });
            try expectCode(made, 0);
            const project_ok = try std.fmt.allocPrint(fx.a, "ok   `eb-local eb` makes a project install: EESSI_PROJECT_INSTALL={s}", .{project});
            try expectHas(made, project_ok);

            const both = try withoutSiteFile(fx, &.{
                .{ "EESSI_USER_INSTALL", "/home/alice/eessi" },
                .{ "EESSI_SITE_INSTALL", "" },
            });
            try expectCode(both, 1);
            try expectHas(both, "FAIL more than one of EESSI_USER_INSTALL");
            try expectHas(both, "so `eb-local eb` refuses to run");
        }
    }.body);
}

test "doctor warns only for an explicit install that mismatches configuration" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withoutHostPaths(&outer, &.{ "/etc/eb-local/config.toml", "/etc/eb-local.conf" }, struct {
        fn body(fx: *Fixture) !void {
            const init = try fx.path(&.{ "repo", "versions", "2026.06", "init", "lmod", "bash" });
            try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(init).?);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init, .data = "" });
            const project = try fx.path(&.{"project"});
            try std.Io.Dir.cwd().createDirPath(io, project);
            const other = try fx.path(&.{"other"});
            const quoted = try shlexQuote(fx.a, fx.prefix);
            const matching = [_][]const [2][]const u8{
                &.{},
                &.{.{ "EESSI_USER_INSTALL", fx.prefix }},
                &.{ .{ "EB_LOCAL_PROJECT", project }, .{ "EESSI_PROJECT_INSTALL", project } },
            };
            for (matching) |extra| {
                const run = try withoutSiteFile(fx, extra);
                try expectCode(run, 0);
                try expectLacks(run, "does not match configured");
            }
            const modes = [_]struct { extra: []const [2][]const u8, mode: []const u8 }{
                .{ .extra = &.{.{ "EESSI_USER_INSTALL", other }}, .mode = "user" },
                .{ .extra = &.{.{ "EESSI_PROJECT_INSTALL", project }}, .mode = "project" },
                .{ .extra = &.{.{ "EESSI_SITE_INSTALL", "" }}, .mode = "site" },
                .{ .extra = &.{.{ "EESSI_CVMFS_INSTALL", "" }}, .mode = "cvmfs" },
            };
            for (modes) |case| {
                const run = try withoutSiteFile(fx, case.extra);
                try expectCode(run, 0);
                const text = try std.fmt.allocPrint(fx.a, ", a {s} install that does not match configured EESSI_USER_INSTALL={s};", .{ case.mode, quoted });
                try expectHas(run, text);
                try expectHas(run, "warn `eb-local eb` keeps explicitly exported ");
            }
        }
    }.body);
}

test "doctor with a site file judges builds and warns for eb local eb" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const repo = try fx.path(&.{"repo"});
    const run = try fx.runTool(&.{"doctor"}, &.{
        .{ "EESSI_CVMFS_REPO", repo },
        .{ "EESSI_USER_INSTALL", fx.prefix },
        .{ "EESSI_SITE_INSTALL", "" },
    });
    try expectCode(run, 0);
    try expectLacks(run, "FAIL");
    try expectHas(run, "is missing, so `eb-local eb` stops");
    try expectHas(run, "warn more than one of EESSI_USER_INSTALL");
    try expectEnds(run, "Nothing above stops a build.");
    const project = try fx.path(&.{"project"});
    const again = try fx.runTool(&.{"doctor"}, &.{
        .{ "EESSI_CVMFS_REPO", repo },
        .{ "EESSI_PROJECT_INSTALL", project },
    });
    try expectCode(again, 0);
    const text = try std.fmt.allocPrint(fx.a, "warn EESSI_PROJECT_INSTALL={s} is not a directory, so EESSI-extend refuses to load and `eb-local eb` stops", .{project});
    try expectHas(again, text);
}

test "doctor strict promotes warn lines to failures" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const warned = try fx.runToolClean(&.{"doctor"}, &.{.{ "LD_LIBRARY_PATH", "/host/lib" }});
    try expectCode(warned, 0);
    try harness.expectEqualBytes(warned, warned.stderr, "");
    try harness.expectIn(warned, warned.stdout, "warn LD_LIBRARY_PATH is set");
    try std.testing.expect(std.mem.endsWith(u8, warned.stdout, "Nothing above stops a build.\n"));

    const repo = try fx.path(&.{"repo"});
    const init = try std.fs.path.join(fx.a, &.{ repo, "versions", "2026.06", "init", "lmod", "bash" });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(init).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init, .data = "" });
    const tools = try fx.path(&.{"tools-bin"});
    try std.Io.Dir.cwd().createDirPath(io, tools);
    const rtrash = try std.fs.path.join(fx.a, &.{ tools, "rtrash" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = rtrash, .data = "#!/bin/sh\nexit 0\n" });
    try harness.chmodPath(rtrash, 0o755);
    const path = fx.env.get("PATH") orelse "/usr/bin:/bin";
    const tools_path = try std.fmt.allocPrint(fx.a, "{s}:{s}", .{ tools, path });
    const quiet = [_][2][]const u8{
        .{ "EESSI_CVMFS_REPO", repo },
        .{ "PATH", tools_path },
    };
    const ok_strict = try fx.runToolClean(&.{ "doctor", "--strict" }, &quiet);
    try expectCode(ok_strict, 0);
    try expectEnds(ok_strict, "Nothing above stops a build.");

    var noisy: std.ArrayList([2][]const u8) = .empty;
    try noisy.appendSlice(fx.a, &quiet);
    try noisy.append(fx.a, .{ "LD_LIBRARY_PATH", "/host/lib" });
    const warn_strict = try fx.runToolClean(&.{ "doctor", "--strict" }, noisy.items);
    try expectCode(warn_strict, 1);
    try expectHas(warn_strict, "warn LD_LIBRARY_PATH is set");
    try expectEnds(warn_strict, "Something above says warn (--strict); warnings fail under --strict.");

    const json_strict = try fx.runToolClean(&.{ "doctor", "--strict", "--json" }, noisy.items);
    try expectCode(json_strict, 1);
    const Doc = struct {
        failed: bool,
        summary: []const u8,
        lines: []const struct { level: []const u8, text: []const u8 },
    };
    const parsed = try std.json.parseFromSlice(Doc, fx.a, json_strict.stdout, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(parsed.value.failed);
    try std.testing.expectEqualStrings("Something above says warn (--strict); warnings fail under --strict.", parsed.value.summary);
    var saw_warn = false;
    for (parsed.value.lines) |line| if (std.mem.eql(u8, line.level, "warn")) {
        saw_warn = true;
    };
    try std.testing.expect(saw_warn);

    const fail_strict = try fx.runToolClean(&.{ "doctor", "--strict" }, &.{
        .{ "SLURM_JOB_ID", "bogus" },
        .{ "LD_LIBRARY_PATH", "/host/lib" },
    });
    try expectCode(fail_strict, 1);
    try expectEnds(fail_strict, "Something above says FAIL; builds stop there.");
}

test "doctor recognizes symlinked modulepath under prefix" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const real_prefix = try fx.path(&.{"real-prefix"});
    const mod_dir = try std.fs.path.join(fx.a, &.{ real_prefix, "versions", "2026.06", "software", "linux", "x86_64", "amd", "zen4", "modules", "all" });
    try std.Io.Dir.cwd().createDirPath(io, mod_dir);
    const sym_prefix = try fx.path(&.{"sym-prefix"});
    try std.Io.Dir.cwd().symLink(io, real_prefix, sym_prefix, .{});
    const sym_mod = try std.fs.path.join(fx.a, &.{ sym_prefix, "versions", "2026.06", "software", "linux", "x86_64", "amd", "zen4", "modules", "all" });
    const modulepath = try std.fmt.allocPrint(fx.a, "{s}:{s}", .{ fx.eessi_modules, sym_mod });
    const run = try fx.runTool(&.{"doctor"}, &.{
        .{ "SLURM_JOB_ID", "" },
        .{ "EB_LOCAL_PREFIX", real_prefix },
        .{ "MODULEPATH", modulepath },
    });
    try expectCode(run, 0);
    try expectHas(run, "ok   your modules are on MODULEPATH");
    try expectLacks(run, "your modules are not on MODULEPATH");
}

test "doctor reads the site file installed at /etc/eb-local/config.toml" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withInjectedSiteFile(&outer, struct {
        fn body(fx: *Fixture) !void {
            const xdg = try fx.path(&.{"xdg"});
            const run = try fx.runTool(&.{"doctor"}, &.{
                .{ "EB_LOCAL_CONFIG", "" },
                .{ "XDG_CONFIG_HOME", xdg },
                .{ "SLURM_JOB_ID", "" },
            });
            try expectHas(run, "site file /etc/eb-local/config.toml");
            try expectHas(run, "/opt/eb-local-hostile-project");
        }
    }.body);
}

test "doctor fails only on a secret builds get" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const secret = [_][2][]const u8{
        .{ "EB_LOCAL_SECRET_MY_LICENCE_KEY", "env:MY_LICENCE_SRC" },
        .{ "EB_LOCAL_SECRET_MIRROR_TOKEN", "env:MY_MIRROR" },
    };
    var named: std.ArrayList([2][]const u8) = .empty;
    try named.append(fx.a, .{ "EB_LOCAL_BUILD_SECRETS", "MIRROR_TOKEN" });
    try named.append(fx.a, .{ "MY_MIRROR", "mirror-token-value" });
    try named.appendSlice(fx.a, &secret);

    const run = try fx.runTool(&.{"doctor"}, named.items);
    try expectCode(run, 0);
    try expectHas(run, "warn secret MY_LICENCE_KEY: MY_LICENCE_SRC is not set [environment EB_LOCAL_SECRET_MY_LICENCE_KEY]; builds do not read it, as build.secrets [environment EB_LOCAL_BUILD_SECRETS] does not name it, but one that names it stops there\n");
    try expectHas(run, "ok   secret MIRROR_TOKEN can be read from env:MY_MIRROR\n");
    try expectEnds(run, "Nothing above stops a build.");

    const build = try fx.runWrapper(&.{"recipe.eb"}, named.items);
    try expectCode(build, 0);
    const record_path = try fx.path(&.{"eb.json"});
    const record = try std.Io.Dir.cwd().readFileAlloc(io, record_path, fx.a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, record, "\"argv\":[\"recipe.eb\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, record, "\"saw_mirror_token\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, record, "\"saw_licence_key\":false") != null);

    var licence: std.ArrayList([2][]const u8) = .empty;
    try licence.append(fx.a, .{ "EB_LOCAL_BUILD_SECRETS", "MY_LICENCE_KEY" });
    try licence.append(fx.a, .{ "MY_MIRROR", "mirror-token-value" });
    try licence.appendSlice(fx.a, &secret);
    const fail = try fx.runTool(&.{"doctor"}, licence.items);
    try expectCode(fail, 1);
    try expectHas(fail, "FAIL secret MY_LICENCE_KEY: MY_LICENCE_SRC is not set [environment EB_LOCAL_SECRET_MY_LICENCE_KEY]; every build stops there, as build.secrets [environment EB_LOCAL_BUILD_SECRETS] names MY_LICENCE_KEY\n");
    try expectHas(fail, "info secret MIRROR_TOKEN can be read from env:MY_MIRROR; builds do not get it, as build.secrets [environment EB_LOCAL_BUILD_SECRETS] does not name it\n");
    const combined = try std.mem.concat(fx.a, u8, &.{ fail.stdout, fail.stderr });
    try harness.expectNotIn(fail, combined, "mirror-token-value");
}

test "injected site file leaves out a host legacy conf" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withInjectedSiteFile(&outer, struct {
        fn body(fx: *Fixture) !void {
            const text = std.Io.Dir.cwd().readFileAlloc(io, "/etc/eb-local/config.toml", fx.a, .limited(1 << 16)) catch return error.TestExpectedEqual;
            try std.testing.expect(std.mem.indexOf(u8, text, "/opt/eb-local-hostile-project") != null);
            try std.testing.expect(!harness.exists("/etc/eb-local.conf"));
            const xdg = try fx.path(&.{"xdg"});
            const run = try fx.runTool(&.{"doctor"}, &.{
                .{ "EB_LOCAL_CONFIG", "" },
                .{ "XDG_CONFIG_HOME", xdg },
                .{ "SLURM_JOB_ID", "" },
            });
            try expectHas(run, "site file /etc/eb-local/config.toml");
            try expectLacks(run, "/etc/eb-local.conf");
            try expectHas(run, "/opt/eb-local-hostile-project");
        }
    }.body);
}

test "a site directory is covered and a plain site file is left out of the copy" {
    try std.testing.expectEqual(harness.HostHide.tmpfs, harness.hostHideAction("/etc/eb-local/config.toml", true, true));
    try std.testing.expectEqual(harness.HostHide.tmpfs, harness.hostHideAction("/etc/eb-local", true, false));
    try std.testing.expectEqual(harness.HostHide.omit_file, harness.hostHideAction("/etc/eb-local.conf", true, true));
    try std.testing.expectEqual(harness.HostHide.omit_file, harness.hostHideAction("/etc/eb-local", false, true));
    try std.testing.expectEqual(harness.HostHide.skip, harness.hostHideAction("/etc/eb-local/config.toml", false, true));

    var outer = try Fixture.init();
    defer outer.deinit();
    if (harness.pathIsDir("/etc/eb-local")) {
        try harness.withoutHostPaths(&outer, &.{ "/etc/eb-local/config.toml", "/etc/eb-local.conf" }, struct {
            fn body(fx: *Fixture) !void {
                _ = fx;
                try std.testing.expect(!harness.exists("/etc/eb-local/config.toml"));
                try std.testing.expect(!harness.exists("/etc/eb-local.conf"));
            }
        }.body);
    } else if (harness.pathIsFile("/etc/eb-local")) {
        try harness.withoutHostPaths(&outer, &.{"/etc/eb-local"}, struct {
            fn body(fx: *Fixture) !void {
                _ = fx;
                try std.testing.expect(!harness.exists("/etc/eb-local"));
            }
        }.body);
    }
    if (harness.pathIsFile("/etc/eb-local.conf") and !harness.pathIsDir("/etc/eb-local")) {
        try harness.withoutHostPaths(&outer, &.{"/etc/eb-local.conf"}, struct {
            fn body(fx: *Fixture) !void {
                _ = fx;
                try std.testing.expect(!harness.exists("/etc/eb-local.conf"));
            }
        }.body);
    }
}

test "a path outside etc is hidden with its directory and nothing beside it" {
    var outer = try Fixture.init();
    defer outer.deinit();
    const names = [_][]const u8{ "module-dir/init/bash", "module-dir/init/zsh", "whole-dir/file", "kept/file" };
    for (names) |name| {
        const file = try outer.path(&.{name});
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(file).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "data" });
    }
    const hidden = [_][]const u8{
        try outer.path(&.{"whole-dir"}),
        try outer.path(&.{"whole-dir/file"}),
        try outer.path(&.{"module-dir/init/bash"}),
        try outer.path(&.{"absent"}),
    };
    try harness.withoutHostPaths(&outer, &hidden, struct {
        fn body(fx: *Fixture) !void {
            try std.testing.expect(!harness.exists(try fx.path(&.{"whole-dir/file"})));
            try std.testing.expect(!harness.exists(try fx.path(&.{"module-dir/init/bash"})));
            try std.testing.expect(!harness.exists(try fx.path(&.{"module-dir/init/zsh"})));
            try std.testing.expect(harness.exists(try fx.path(&.{"kept/file"})));
        }
    }.body);
    for (names) |name| try std.testing.expect(harness.exists(try outer.path(&.{name})));
}

test "parent reaps a namespace child that exits before the id map" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const before = std.os.linux.getuid();
    try harness.parentReapsChildThatExitsBeforeReady(&fx);
    try harness.parentReapsChildThatExitsAfterReady(&fx);
    try std.testing.expectEqual(before, std.os.linux.getuid());
}

test "etc config.toml beats a legacy conf when both exist" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withInjectedSiteFile(&outer, struct {
        fn body(fx: *Fixture) !void {
            const conf = "/etc/eb-local.conf";
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = conf, .data = "node_local_root = /local/from-legacy-conf\n" });
            try harness.chmodPath(conf, 0o644);
            try std.testing.expect(harness.exists(conf));
            const xdg = try fx.path(&.{"xdg"});
            const run = try fx.runTool(&.{ "config", "--json" }, &.{
                .{ "EB_LOCAL_CONFIG", "" },
                .{ "XDG_CONFIG_HOME", xdg },
                .{ "SLURM_JOB_ID", "" },
            });
            try expectCode(run, 0);
            try expectHas(run, "/opt/eb-local-hostile-project");
            try expectHas(run, "/etc/eb-local/config.toml");
            try expectLacks(run, "/local/from-legacy-conf");
        }
    }.body);
}

test "xdg config overlays project while the site toml still beats a legacy conf" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withInjectedSiteFile(&outer, struct {
        fn body(fx: *Fixture) !void {
            const conf = "/etc/eb-local.conf";
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = conf, .data = "node_local_root = /local/from-legacy-conf\n" });
            try harness.chmodPath(conf, 0o644);
            const site = "/etc/eb-local/config.toml";
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = site, .data = "project = \"/opt/eb-local-hostile-project\"\n\n[storage]\nnode_local_root = \"/local/from-site-toml\"\n" });
            try harness.chmodPath(site, 0o644);
            const xdg = try fx.path(&.{"xdg"});
            const user_dir = try std.fs.path.join(fx.a, &.{ xdg, "eb-local" });
            try std.Io.Dir.cwd().createDirPath(io, user_dir);
            const user_file = try std.fs.path.join(fx.a, &.{ user_dir, "config.toml" });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = user_file, .data = "project = \"/opt/from-xdg\"\n" });
            try harness.chmodPath(user_file, 0o600);
            const run = try fx.runTool(&.{ "config", "--json" }, &.{
                .{ "EB_LOCAL_CONFIG", "" },
                .{ "XDG_CONFIG_HOME", xdg },
                .{ "SLURM_JOB_ID", "" },
            });
            try expectCode(run, 0);
            try expectHas(run, "/opt/from-xdg");
            try expectHas(run, "/etc/eb-local/config.toml");
            try expectHas(run, "/local/from-site-toml");
            try expectLacks(run, "/local/from-legacy-conf");
        }
    }.body);
}

test "withoutHostPaths hides injected site files and symlinks" {
    var outer = try Fixture.init();
    defer outer.deinit();
    try harness.withInjectedSiteFile(&outer, struct {
        fn body(fx: *Fixture) !void {
            const init = try fx.path(&.{ "repo", "versions", "2026.06", "init", "lmod", "bash" });
            try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(init).?);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init, .data = "" });

            // With /etc/eb-local/config.toml visible, the explicit-install check sees its project setting.
            const exposed = try withoutSiteFile(fx, &.{.{ "EESSI_USER_INSTALL", fx.prefix }});
            try expectHas(exposed, "/opt/eb-local-hostile-project");
            try expectHas(exposed, "does not match configured");

            // Hiding only /etc/eb-local/config.toml covers /etc/eb-local with a tmpfs.
            try harness.withoutHostPaths(fx, &.{ "/etc/eb-local/config.toml", "/etc/eb-local.conf" }, struct {
                fn hidden(inner: *Fixture) !void {
                    try std.testing.expect(!harness.exists("/etc/eb-local/config.toml"));
                    const clean = try withoutSiteFile(inner, &.{.{ "EESSI_USER_INSTALL", inner.prefix }});
                    try expectCode(clean, 0);
                    try expectLacks(clean, "/opt/eb-local-hostile-project");
                    try expectLacks(clean, "does not match configured");
                }
            }.hidden);

            // Adding /etc/eb-local.conf exercises selective omission and the /etc overlay.
            const conf = "/etc/eb-local.conf";
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = conf, .data = "project = /opt/from-legacy\n" });
            try harness.chmodPath(conf, 0o644);

            try harness.withoutHostPaths(fx, &.{"/etc/eb-local.conf"}, struct {
                fn onlyConf(inner: *Fixture) !void {
                    _ = inner;
                    try std.testing.expect(!harness.exists("/etc/eb-local.conf"));
                    try std.testing.expect(harness.exists("/etc/eb-local/config.toml"));
                }
            }.onlyConf);

            try harness.withoutHostPaths(fx, &.{ "/etc/eb-local/config.toml", "/etc/eb-local.conf" }, struct {
                fn bothHidden(inner: *Fixture) !void {
                    _ = inner;
                    try std.testing.expect(!harness.exists("/etc/eb-local/config.toml"));
                    try std.testing.expect(!harness.exists("/etc/eb-local.conf"));
                }
            }.bothHidden);

            // Re-injecting drops a pre-existing /etc/eb-local.conf and a plain file at /etc/eb-local.
            try std.Io.Dir.cwd().deleteTree(io, "/etc/eb-local");
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "/etc/eb-local", .data = "not a directory\n" });
            try harness.withInjectedSiteFile(fx, struct {
                fn reinjected(inner: *Fixture) !void {
                    _ = inner;
                    try std.testing.expect(!harness.exists("/etc/eb-local.conf"));
                    try std.testing.expect(harness.exists("/etc/eb-local/config.toml"));
                }
            }.reinjected);

            // Symlinks at /etc/eb-local and /etc/eb-local.conf are hidden too.
            const target_dir = try fx.path(&.{"link-site-dir"});
            try std.Io.Dir.cwd().createDirPath(io, target_dir);
            try std.Io.Dir.cwd().writeFile(io, .{
                .sub_path = try std.fs.path.join(fx.a, &.{ target_dir, "config.toml" }),
                .data = "project = \"/opt/from-linked-dir\"\n",
            });
            const target_conf = try fx.path(&.{"link-site.conf"});
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_conf, .data = "project = /opt/from-linked-conf\n" });
            try std.Io.Dir.cwd().deleteFile(io, "/etc/eb-local");
            try std.Io.Dir.cwd().deleteFile(io, "/etc/eb-local.conf");
            try std.Io.Dir.cwd().symLink(io, target_dir, "/etc/eb-local", .{});
            try std.Io.Dir.cwd().symLink(io, target_conf, "/etc/eb-local.conf", .{});

            try harness.withoutHostPaths(fx, &.{ "/etc/eb-local/config.toml", "/etc/eb-local.conf" }, struct {
                fn linksHidden(inner: *Fixture) !void {
                    _ = inner;
                    try std.testing.expect(!harness.exists("/etc/eb-local/config.toml"));
                    try std.testing.expect(!harness.exists("/etc/eb-local"));
                    try std.testing.expect(!harness.exists("/etc/eb-local.conf"));
                }
            }.linksHidden);
        }
    }.body);
}
