//! Batch-job acceptance for tests/site/build-job.sh and tests/site/rtrash-job.sh.
//! `eb-local __site build-job` and `eb-local __site rtrash-job` run this code.

const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const launcher = @import("launcher.zig");
const site = @import("site.zig");
const fx = @import("site_fixtures.zig");
const testscratch = @import("testscratch.zig");
const Site = site.Site;
const Allocator = std.mem.Allocator;

const Tally = struct {
    pass: u32 = 0,
    fail: u32 = 0,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

/// The value the last `key = value` line of `config` gives, without one surrounding quote on each side.
pub fn setting(config: []const u8, key: []const u8) []const u8 {
    var found: []const u8 = "";
    var lines = std.mem.splitScalar(u8, config, '\n');
    while (lines.next()) |line| {
        var i: usize = 0;
        while (i < line.len and isSpace(line[i])) i += 1;
        if (!std.mem.startsWith(u8, line[i..], key)) continue;
        i += key.len;
        while (i < line.len and isSpace(line[i])) i += 1;
        if (i >= line.len or line[i] != '=') continue;
        i += 1;
        while (i < line.len and isSpace(line[i])) i += 1;
        const start = i;
        while (i < line.len and !isSpace(line[i]) and line[i] != '#') i += 1;
        found = line[start..i];
    }
    if (found.len > 0 and (found[0] == '"' or found[0] == '\'')) found = found[1..];
    if (found.len > 0 and (found[found.len - 1] == '"' or found[found.len - 1] == '\'')) found = found[0 .. found.len - 1];
    return found;
}

/// `mount` with every %u replaced by `user` and every %j by `job`.
pub fn expandMount(a: Allocator, mount: []const u8, user: []const u8, job: []const u8) []u8 {
    const with_user = std.mem.replaceOwned(u8, a, mount, "%u", user) catch std.process.exit(1);
    return std.mem.replaceOwned(u8, a, with_user, "%j", job) catch std.process.exit(1);
}

fn joinArgs(a: Allocator, argv: []const []const u8) []u8 {
    return std.mem.join(a, " ", argv) catch std.process.exit(1);
}

fn tally(s: *Site, t: *Tally, ok: bool, label: []const u8) void {
    if (ok) {
        s.say("PASS {s}\n", .{label});
        t.pass += 1;
    } else {
        s.say("FAIL {s}\n", .{label});
        t.fail += 1;
    }
}

fn checkRun(s: *Site, t: *Tally, argv: []const []const u8) void {
    const r = s.run(argv, .inherit);
    tally(s, t, r.code == 0, joinArgs(s.a, argv));
}

fn checkTest(s: *Site, t: *Tally, ok: bool, argv: []const []const u8) void {
    tally(s, t, ok, joinArgs(s.a, argv));
}

fn workspaces(s: *Site, job: []const u8) u32 {
    const fd = sys.openat(fsx.cwd, job, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch return 0;
    defer sys.close(fd);
    var it = fsx.DirIter.init(s.a, fd) catch return 0;
    defer it.deinit(s.a);
    var n: u32 = 0;
    while (it.next() catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, "eb-local.")) n += 1;
    }
    return n;
}

fn num(a: Allocator, n: u32) []u8 {
    return launcher.fmt(a, "{d}", .{n});
}

const EnvPair = struct {
    name: []const u8,
    value: []const u8,
};

/// The environment names and values, copied so a later restore can undo a module load.
fn snapshotEnv(s: *Site) []const EnvPair {
    var list: std.ArrayList(EnvPair) = .empty;
    for (s.e.b.names.items) |name| {
        const value = s.e.get(name) orelse continue;
        list.append(s.a, .{
            .name = s.a.dupe(u8, name) catch std.process.exit(1),
            .value = s.a.dupe(u8, value) catch std.process.exit(1),
        }) catch std.process.exit(1);
    }
    return list.toOwnedSlice(s.a) catch std.process.exit(1);
}

fn pairHas(saved: []const EnvPair, name: []const u8) bool {
    for (saved) |pair| if (std.mem.eql(u8, pair.name, name)) return true;
    return false;
}

fn isExportedFunction(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "BASH_FUNC_");
}

/// The bash function that the environment name `BASH_FUNC_NAME%%` carries, or null.
pub fn exportedFunctionName(name: []const u8) ?[]const u8 {
    if (!isExportedFunction(name)) return null;
    const rest = name["BASH_FUNC_".len..];
    const func = if (std.mem.endsWith(u8, rest, "%%") or std.mem.endsWith(u8, rest, "()"))
        rest[0 .. rest.len - 2]
    else
        return null;
    if (func.len == 0 or std.ascii.isDigit(func[0])) return null;
    for (func) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == ':' or c == '.' or c == '-')) return null;
    }
    return func;
}

/// The bash text that puts the exported function `name` back to `value`, or drops it when `value` is null.
/// Bash rejects `export BASH_FUNC_NAME%%=...`, so the function is defined and exported again.
/// `export -f --` keeps a name that starts with a hyphen from being read as an option.
pub fn exportedFunctionRestore(a: Allocator, name: []const u8, value: ?[]const u8) ?[]u8 {
    const func = exportedFunctionName(name) orelse return null;
    const v = value orelse return launcher.fmt(a, "unset -f -- {s}\n", .{func});
    if (!std.mem.startsWith(u8, v, "()")) return null;
    return launcher.fmt(a, "{s}{s}\nexport -f -- {s}\n", .{ func, v, func });
}

fn queueFunction(s: *Site, name: []const u8, value: ?[]const u8) void {
    if (value) |v| s.e.set(name, v) else s.e.unset(name);
    const ss = s.session orelse return;
    const text = exportedFunctionRestore(s.a, name, value) orelse return;
    ss.pending.append(s.a, text) catch s.halt(1);
}

/// Put `saved` back, including in the bash session on its next command.
fn restoreEnv(s: *Site, saved: []const EnvPair) void {
    var drop: std.ArrayList([]const u8) = .empty;
    for (s.e.b.names.items) |name| {
        if (!pairHas(saved, name)) drop.append(s.a, s.a.dupe(u8, name) catch return) catch return;
    }
    for (drop.items) |name| {
        if (isExportedFunction(name)) queueFunction(s, name, null) else s.unset(name);
    }
    for (saved) |pair| {
        const cur = s.e.get(pair.name);
        if (cur != null and std.mem.eql(u8, cur.?, pair.value)) continue;
        if (isExportedFunction(pair.name)) queueFunction(s, pair.name, pair.value) else s.set(pair.name, pair.value);
    }
}

/// The bytes the redirection `command -v pigz > pigz-path` leaves for a finished lookup.
/// A lookup that prints nothing leaves an empty file.
pub fn lookupBytes(a: Allocator, found: site.Ran) []u8 {
    if (found.stdout.len == 0 and found.code != 0) return launcher.fmt(a, "", .{});
    return launcher.fmt(a, "{s}\n", .{found.stdout});
}

/// Evaluate `eb-local env`, load pigz, run it, and record `command -v pigz`.
/// The environment and the module function return to what they were before.
fn pigzThroughModule(s: *Site, el: []const u8, pigz_path: []const u8) u8 {
    const saved = snapshotEnv(s);
    defer restoreEnv(s, saved);
    const loaded = s.evalOf(&.{ el, "env" });
    if (loaded != 0) return loaded;
    const mod = s.module(&.{ "load", "pigz/2.8-GCCcore-15.2.0" });
    if (mod != 0) return mod;
    const ran = s.run(&.{ "pigz", "--version" }, .inherit).code;
    if (ran != 0) return ran;
    _ = s.shell("hash -d pigz 2>/dev/null || true");
    const found = s.commandV("pigz");
    const wrote = s.write(pigz_path, lookupBytes(s.a, found));
    if (wrote != 0) return wrote;
    return found.code;
}

/// Evaluate `eb-local env`, load pigz, and require `command -v pigz` to print `want`.
/// The environment and the module function return to what they were before.
fn moduleResolvesPigz(s: *Site, el: []const u8, want: []const u8) u8 {
    const saved = snapshotEnv(s);
    defer restoreEnv(s, saved);
    const loaded = s.evalOf(&.{ el, "env" });
    if (loaded != 0) return loaded;
    const mod = s.module(&.{ "load", "pigz/2.8-GCCcore-15.2.0" });
    if (mod != 0) return mod;
    const found = s.commandV("pigz");
    if (found.code != 0) return found.code;
    return if (std.mem.eql(u8, found.stdout, want)) 0 else 1;
}

/// Run the build-job acceptance, or print the setting probe.
pub fn buildJob(s: *Site, probe: ?[]const u8) u8 {
    if (probe) |p| {
        if (std.mem.eql(u8, p, "setting")) {
            const cfg = s.e.get("EB_LOCAL_CONFIG") orelse "";
            const text = s.read(cfg) orelse return 2;
            s.say("{s}|{s}\n", .{ setting(text, "node_local_root"), setting(text, "node_local_mount") });
            return 0;
        }
    }
    s.errexit = true;
    if (s.check(s.module(&.{"purge"})) != 0) return 1;
    const t_root = s.require("EB_LOCAL_TEST_ROOT", "set EB_LOCAL_TEST_ROOT") orelse return 1;
    const submit = launcher.nonempty(s.e.get("SLURM_SUBMIT_DIR")) orelse ".";
    const here = blk: {
        if (site.realpath(s.a, launcher.fmt(s.a, "{s}/tests/site/build-job.sh", .{submit}))) |real| break :blk std.fs.path.dirname(real) orelse ".";
        break :blk s.here;
    };
    const el = launcher.nonempty(s.e.get("EB_LOCAL_BIN")) orelse launcher.fmt(s.a, "{s}/../../eb-local", .{here});
    const config = launcher.fmt(s.a, "{s}/eb-local.conf", .{t_root});
    const prefix = launcher.fmt(s.a, "{s}/eessi", .{t_root});
    s.set("EB_LOCAL_CONFIG", config);
    s.set("EB_LOCAL_PREFIX", prefix);
    const text = s.read(config) orelse {
        s.warn("sed: can't read {s}: No such file or directory\n", .{config});
        return 2;
    };
    var mount = setting(text, "node_local_mount");
    if (mount.len == 0) mount = "%u.%j";
    const user = s.capture(&.{ "id", "-un" });
    if (s.check(user.code) != 0) return user.code;
    const job_id = s.e.get("SLURM_JOB_ID") orelse "";
    const job = launcher.fmt(s.a, "{s}/{s}", .{ setting(text, "node_local_root"), expandMount(s.a, mount, user.stdout, job_id) });
    var t: Tally = .{};

    s.say("== build pigz\n", .{});
    var rc = s.run(&.{ el, "pigz-2.8-GCCcore-15.2.0.eb", "--robot" }, .inherit).code;
    checkTest(s, &t, rc == 0, &.{ "test", num(s.a, rc), "-eq", "0" });
    var ws = workspaces(s, job);
    checkTest(s, &t, ws == 0, &.{ "test", num(s.a, ws), "-eq", "0" });

    s.say("== use it through env, and with no modules\n", .{});
    const pigz_path = launcher.fmt(s.a, "{s}/pigz-path", .{t_root});
    rc = pigzThroughModule(s, el, pigz_path);
    checkTest(s, &t, rc == 0, &.{ "test", num(s.a, rc), "-eq", "0" });
    const pigz_bin = site.trimNl(s.read(pigz_path) orelse "");
    checkRun(s, &t, &.{ "env", "-i", "PATH=/usr/bin:/bin", pigz_bin, "--version" });

    s.say("== a failed build keeps its workspace; clean removes it\n", .{});
    rc = s.run(&.{ el, "no-such-easyconfig-1.0.eb" }, .inherit).code;
    checkTest(s, &t, rc != 0, &.{ "test", num(s.a, rc), "-ne", "0" });
    ws = workspaces(s, job);
    checkTest(s, &t, ws == 1, &.{ "test", num(s.a, ws), "-eq", "1" });
    checkRun(s, &t, &.{ el, "clean", "--workspaces", "--no-logs" });
    ws = workspaces(s, job);
    checkTest(s, &t, ws == 0, &.{ "test", num(s.a, ws), "-eq", "0" });

    s.say("== clean of old logs without rtrash\n", .{});
    const probe_dir = launcher.fmt(s.a, "{s}/.eb-local/logs/probe", .{prefix});
    if (s.check(s.mkdirp(probe_dir)) != 0) return 1;
    const log = launcher.fmt(s.a, "{s}/old.log", .{probe_dir});
    if (s.check(s.write(log, "old\n")) != 0) return 1;
    if (s.check(s.run(&.{ "touch", "-d", "40 days ago", log, probe_dir }, .inherit).code) != 0) return 1;
    checkRun(s, &t, &.{ el, "clean", "--dry-run" });
    rc = s.run(&.{ "env", "EB_LOCAL_TRASH=none", el, "clean" }, .inherit).code;
    checkTest(s, &t, rc == 1, &.{ "test", num(s.a, rc), "-eq", "1" });
    checkTest(s, &t, site.exists(log), &.{ "test", "-e", log });
    checkRun(s, &t, &.{ "env", "EB_LOCAL_TRASH=none", el, "clean", "--delete" });
    checkTest(s, &t, !site.exists(log), &.{ "test", "!", "-e", log });

    s.say("== development tasks on a compute node\n", .{});
    const dev_tasks = launcher.fmt(s.a, "{s}/dev-tasks.sh", .{here});
    const bin_env = launcher.fmt(s.a, "EB_LOCAL_BIN={s}", .{el});
    const dev_argv: []const []const u8 = if (launcher.isExec(dev_tasks))
        &.{ "env", bin_env, dev_tasks }
    else
        &.{ "env", bin_env, "/bin/sh", dev_tasks };
    const dev_rc = s.run(dev_argv, .inherit).code;
    tally(s, &t, dev_rc == 0, joinArgs(s.a, dev_argv));

    s.say("passed {d}, failed {d}\n", .{ t.pass, t.fail });
    return site.failStatus(t.fail);
}

/// The pigz installation directory and module file under `root`/eessi/versions.
pub fn pigzPaths(s: *Site, root: []const u8) [2][]const u8 {
    const versions = launcher.fmt(s.a, "{s}/eessi/versions", .{root});
    const inst = s.capture(&.{ "find", versions, "-type", "d", "-path", "*/software/pigz/2.8-GCCcore-15.2.0", "-print", "-quit" });
    if (s.check(inst.code) != 0) return .{ "", "" };
    const mod = s.capture(&.{ "find", versions, "-type", "f", "-path", "*/modules/all/pigz/2.8-GCCcore-15.2.0.lua", "-print", "-quit" });
    if (s.check(mod.code) != 0) return .{ "", "" };
    return .{ inst.stdout, mod.stdout };
}

fn writable(path: []const u8) bool {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, z.ptr, linux.W_OK, 0)) == .SUCCESS;
}

/// Run the rtrash-job acceptance, or print the pigz-paths probe.
pub fn rtrashJob(s: *Site, probe: ?[]const u8) u8 {
    if (probe) |p| {
        if (std.mem.eql(u8, p, "pigz-paths")) {
            const root = s.e.get("EB_LOCAL_TEST_ROOT") orelse "";
            const got = pigzPaths(s, root);
            s.say("{s}|{s}\n", .{ got[0], got[1] });
            return 0;
        }
    }
    s.errexit = true;
    if (s.check(s.module(&.{"purge"})) != 0) return 1;
    const raw_root = s.require("EB_LOCAL_TEST_ROOT", "set EB_LOCAL_TEST_ROOT") orelse return 1;
    const resolved = s.capture(&.{ "readlink", "-f", raw_root });
    if (s.check(resolved.code) != 0) return resolved.code;
    const t_root = resolved.stdout;
    const el = s.require("EB_LOCAL_BIN", "set EB_LOCAL_BIN") orelse return 1;
    const rt = s.require("RTRASH", "set RTRASH to an rtrash binary") orelse return 1;
    const rt_dir = std.fs.path.dirname(rt) orelse ".";
    s.set("XDG_DATA_HOME", launcher.fmt(s.a, "{s}/xdg", .{t_root}));
    s.set("PATH", launcher.fmt(s.a, "{s}:{s}", .{ rt_dir, s.e.get("PATH") orelse "" }));
    const prefix = launcher.fmt(s.a, "{s}/eessi", .{t_root});
    s.set("EB_LOCAL_CONFIG", launcher.fmt(s.a, "{s}/eb-local.conf", .{t_root}));
    s.set("EB_LOCAL_PREFIX", prefix);
    if (s.check(s.run(&.{ el, "--version" }, .inherit).code) != 0) return s.halted.?;
    if (s.check(s.run(&.{ "rtrash", "--version" }, .inherit).code) != 0) return s.halted.?;
    var t: Tally = .{};
    if (s.check(s.cd(t_root)) != 0) return 1;

    s.say("== build pigz\n", .{});
    checkRun(s, &t, &.{ el, "pigz-2.8-GCCcore-15.2.0.eb", "--robot" });
    const paths = pigzPaths(s, t_root);
    if (s.stopped()) return s.halted.?;
    const inst = paths[0];
    const mod = paths[1];
    if (inst.len == 0 or mod.len == 0) return 1;
    checkTest(s, &t, !writable(inst), &.{ "test", "!", "-w", inst });

    s.say("== clean of an old log, and of a directory with nothing newer, goes to the trash\n", .{});
    const log = launcher.fmt(s.a, "{s}/.eb-local/logs/old.log", .{prefix});
    const dir = launcher.fmt(s.a, "{s}/.eb-local/logs/reprod_20250101000000_1", .{prefix});
    const dir_old = launcher.fmt(s.a, "{s}/old.eb", .{dir});
    if (s.check(s.mkdirp(dir)) != 0) return 1;
    if (s.check(s.write(log, "old\n")) != 0) return 1;
    if (s.check(s.write(dir_old, "old\n")) != 0) return 1;
    if (s.check(s.run(&.{ "touch", "-d", "40 days ago", log, dir_old, dir }, .inherit).code) != 0) return 1;
    checkRun(s, &t, &.{ el, "clean" });
    checkTest(s, &t, !site.exists(log), &.{ "test", "!", "-e", log });
    checkTest(s, &t, !site.exists(dir), &.{ "test", "!", "-e", dir });
    const listed = s.run(&.{ "rtrash", "list" }, .capture);
    const found = s.pipe(listed.stdout, &.{ "grep", "-qF", log }, .inherit).code == 0;
    tally(s, &t, found, launcher.fmt(s.a, "grep -qF {s} /dev/fd/63", .{log}));
    checkRun(s, &t, &.{ "rtrash", "restore", log });
    checkRun(s, &t, &.{ "rtrash", "restore", dir });
    checkTest(s, &t, site.exists(log), &.{ "test", "-e", log });
    checkTest(s, &t, site.exists(dir_old), &.{ "test", "-e", dir_old });

    s.say("== uninstall goes to the trash, restore brings it back\n", .{});
    checkRun(s, &t, &.{ el, "uninstall", "pigz/2.8-GCCcore-15.2.0" });
    checkTest(s, &t, !site.exists(inst), &.{ "test", "!", "-e", inst });
    checkTest(s, &t, !site.exists(mod), &.{ "test", "!", "-e", mod });
    checkRun(s, &t, &.{ el, "restore", "pigz/2.8-GCCcore-15.2.0" });
    checkTest(s, &t, site.exists(mod), &.{ "test", "-e", mod });
    const perm = s.capture(&.{ "find", inst, "-perm", "/222" });
    checkTest(s, &t, perm.stdout.len == 0, &.{ "test", "-z", perm.stdout });
    checkRun(s, &t, &.{ "env", "-i", "PATH=/usr/bin:/bin", launcher.fmt(s.a, "{s}/bin/pigz", .{inst}), "--version" });
    const rc = moduleResolvesPigz(s, el, launcher.fmt(s.a, "{s}/bin/pigz", .{inst}));
    checkTest(s, &t, rc == 0, &.{ "test", num(s.a, rc), "-eq", "0" });

    s.say("== the trash empties, an installation in it too\n", .{});
    checkRun(s, &t, &.{ el, "uninstall", "pigz/2.8-GCCcore-15.2.0" });
    checkRun(s, &t, &.{ "rtrash", "empty" });
    const after = s.run(&.{ "rtrash", "list" }, .quiet);
    const after_text = site.trimNl(after.stdout);
    checkTest(s, &t, after_text.len == 0, &.{ "test", "-z", after_text });

    s.say("passed {d}, failed {d}\n", .{ t.pass, t.fail });
    return site.failStatus(t.fail);
}

test "setting strips optional quotes from TOML and legacy lines" {
    const toml = "[storage]\nnode_local_root = \"/local\"\nnode_local_mount = \"%u.%j\"\n";
    try std.testing.expectEqualStrings("/local", setting(toml, "node_local_root"));
    try std.testing.expectEqualStrings("%u.%j", setting(toml, "node_local_mount"));
    const legacy = "node_local_root = /local/scratch\n  node_local_mount = %j # slot\nnode_local_root = '/later'\n";
    try std.testing.expectEqualStrings("/later", setting(legacy, "node_local_root"));
    try std.testing.expectEqualStrings("%j", setting(legacy, "node_local_mount"));
    try std.testing.expectEqualStrings("", setting(legacy, "missing"));
}

test "expandMount fills the user and the job" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("alice.42", expandMount(arena.allocator(), "%u.%j", "alice", "42"));
}

test "exportedFunctionRestore defines and exports the function again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = "() {  echo hi\n}";
    try std.testing.expectEqualStrings("module() {  echo hi\n}\nexport -f -- module\n", exportedFunctionRestore(a, "BASH_FUNC_module%%", saved).?);
    try std.testing.expectEqualStrings("-x() {  echo hi\n}\nexport -f -- -x\n", exportedFunctionRestore(a, "BASH_FUNC_-x%%", saved).?);
    try std.testing.expectEqualStrings("unset -f -- module\n", exportedFunctionRestore(a, "BASH_FUNC_module%%", null).?);
    try std.testing.expect(exportedFunctionRestore(a, "BASH_FUNC_a b%%", saved) == null);
    try std.testing.expect(exportedFunctionRestore(a, "BASH_FUNC_module%%", "plain") == null);
    try std.testing.expect(exportedFunctionName("PATH") == null);
}

test "a failed command -v still replaces pigz-path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try testscratch.dir(a, "site-pigz-path");
    var s = try fx.testSite(a, dir);
    defer sys.close(s.out);
    defer s.removeTree(dir);
    defer s.closeSession();
    const bin = launcher.fmt(a, "{s}/bin", .{dir});
    const tools = launcher.fmt(a, "{s}/tools", .{dir});
    const host = launcher.fmt(a, "{s}/host", .{dir});
    try std.testing.expectEqual(@as(u8, 0), s.mkdirp(bin));
    try std.testing.expectEqual(@as(u8, 0), s.mkdirp(tools));
    try std.testing.expectEqual(@as(u8, 0), s.mkdirp(host));
    const search = s.e.get("PATH") orelse "/usr/bin:/bin";
    try testscratch.linkTools(a, tools, search, &.{ "bash", "env", "chmod" });
    try fx.testScript(&s, launcher.fmt(a, "{s}/pigz", .{host}), "#!/bin/sh\nexit 0\n");
    s.set("PATH", launcher.fmt(a, "{s}:{s}", .{ bin, tools }));
    const el = launcher.fmt(a, "{s}/eb-local", .{dir});
    try fx.testScript(&s, el, "#!/bin/sh\nprintf '%s\\n' 'module() { return 0; }'\n");
    const pigz = launcher.fmt(a, "{s}/pigz", .{bin});
    const pigz_path = launcher.fmt(a, "{s}/pigz-path", .{dir});

    try fx.testScript(&s, pigz, "#!/bin/sh\nexit 0\n");
    try std.testing.expectEqual(@as(u8, 0), s.write(pigz_path, "/old/pigz\n"));
    try std.testing.expectEqual(@as(u8, 0), pigzThroughModule(&s, el, pigz_path));
    try std.testing.expectEqualStrings(launcher.fmt(a, "{s}\n", .{pigz}), s.read(pigz_path) orelse return error.ReadFailed);

    try fx.testScript(&s, pigz, "#!/bin/sh\nexit 5\n");
    try std.testing.expectEqual(@as(u8, 0), s.write(pigz_path, "/old/pigz\n"));
    try std.testing.expectEqual(@as(u8, 5), pigzThroughModule(&s, el, pigz_path));
    try std.testing.expectEqualStrings("/old/pigz\n", s.read(pigz_path) orelse return error.ReadFailed);

    try fx.testScript(&s, pigz, "#!/bin/sh\n/bin/rm -f \"$0\"\nexit 0\n");
    try std.testing.expectEqual(@as(u8, 0), s.write(pigz_path, "/old/pigz\n"));
    try std.testing.expectEqual(@as(u8, 1), pigzThroughModule(&s, el, pigz_path));
    try std.testing.expectEqualStrings("", s.read(pigz_path) orelse return error.ReadFailed);
    try std.testing.expect(launcher.which(a, s.e, "pigz") == null);
    try std.testing.expect(site.exists(launcher.fmt(a, "{s}/pigz", .{host})));
}

test "the session still answers after PATH drops env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try testscratch.dir(a, "site-session-env");
    var s = try fx.testSite(a, dir);
    defer sys.close(s.out);
    defer s.removeTree(dir);
    defer s.closeSession();
    const bin = launcher.fmt(a, "{s}/bin", .{dir});
    try std.testing.expectEqual(@as(u8, 0), s.mkdirp(bin));
    try std.testing.expectEqual(@as(u8, 0), s.shell("true"));
    try std.testing.expect(s.session != null);
    s.set("PATH", bin);
    try std.testing.expect(launcher.which(a, s.e, "env") == null);
    try std.testing.expectEqual(@as(u8, 0), s.shell("export SITE_SESSION_MARK=kept"));
    try std.testing.expectEqualStrings(bin, s.e.get("PATH") orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("kept", s.e.get("SITE_SESSION_MARK") orelse return error.TestUnexpectedResult);
}
