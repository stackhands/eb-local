//! CernVM-FS checks for `eb-local doctor --cvmfs`.
//! A build does not call any of this, and it sets no client variable.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const elfcheck = @import("elfcheck.zig");
const mount_table = @import("mountinfo.zig");
const testscratch = @import("testscratch.zig");

const Allocator = std.mem.Allocator;

/// The repository path doctor stats, and the name `cvmfs_config probe` takes.
pub const Repo = struct {
    path: []const u8,
    name: []const u8,
};

/// What a stat of the repository mount means.
pub const Mount = enum { ok, enotconn, eio, absent };

/// Whether the client uses a proxy, talks directly, or has no setting.
pub const ProxyMode = enum { unset, direct, proxy };

/// The HTTP proxy the client would use, and the file or variable it came from.
pub const Proxy = struct {
    mode: ProxyMode = .unset,
    value: []const u8 = "",
    from: []const u8 = "",
    /// True when `CVMFS_HTTP_PROXY` in the process environment won over the files.
    host_injected: bool = false,
};

/// One run of `cvmfs_config` or `srun`.
pub const Tool = struct {
    present: bool = false,
    code: u32 = 0,
    timed_out: bool = false,
};

/// Why a parallel metadata read ran, or why it did not.
pub const ParallelKind = enum { off, stale, outside, srun_ok, srun_fail, srun_timeout, fork_ok, fork_fail };

/// A parallel metadata read, or why it did not run.
pub const Parallel = struct {
    kind: ParallelKind = .off,
    tasks: u8 = 0,
    code: u32 = 0,
};

/// True when `path` has an empty, `.`, or `..` component after the leading slash.
/// The kernel resolves those during `openat` and `stat`, so a prefix check on the
/// raw string is not a containment check.
fn repoPathUnsafe(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    var first = true;
    while (it.next()) |part| {
        if (first) {
            first = false;
            if (part.len == 0) continue;
        }
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

fn repoNameOk(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

/// `EESSI_CVMFS_REPO` when it is absolute and has no `.` or `..` component,
/// otherwise the public EESSI repository. A `..` component is not kept: `open`
/// and `stat` would resolve it outside `/cvmfs`.
pub fn repository(env: *const std.process.Environ.Map) Repo {
    const fallback = "/cvmfs/software.eessi.io";
    const fallback_name = "software.eessi.io";
    const raw = env.get("EESSI_CVMFS_REPO") orelse return .{ .path = fallback, .name = fallback_name };
    var path: []const u8 = if (raw.len > 0 and raw[0] == '/') raw else return .{ .path = fallback, .name = fallback_name };
    while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    if (repoPathUnsafe(path)) return .{ .path = fallback, .name = fallback_name };
    var name = std.fs.path.basename(path);
    if (!repoNameOk(name)) name = fallback_name;
    return .{ .path = path, .name = name };
}

/// `forced` is a test seam: `ENOTCONN`, `EIO`, `ABSENT` or `OK`. Otherwise stat `path`.
pub fn mountState(path: []const u8, forced: ?[]const u8) Mount {
    if (forced) |name| {
        if (std.mem.eql(u8, name, "OK")) return .ok;
        if (std.mem.eql(u8, name, "ENOTCONN")) return .enotconn;
        if (std.mem.eql(u8, name, "EIO")) return .eio;
        if (std.mem.eql(u8, name, "ABSENT")) return .absent;
        return .eio;
    }
    const walk: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT;
    if (fsx.statAtFlags(fsx.cwd, path, walk, fsx.type_statx_mask)) |st| {
        return if (st.isDir()) .ok else .absent;
    } else |_| {}
    var buf: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&buf, path) catch return .absent;
    var x: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z.ptr, walk, .{ .TYPE = true }, &x);
    return switch (linux.errno(rc)) {
        .SUCCESS => if (x.mode & fsx.S.IFMT == fsx.S.IFDIR) .ok else .absent,
        .NOENT, .NOTDIR => .absent,
        .NOTCONN => .enotconn,
        else => .eio,
    };
}

/// The effective `CVMFS_HTTP_PROXY`. A non-empty environment value wins.
/// Otherwise the last assignment in the client files wins, from
/// `default.conf` through `config.d/<repo>.local`. `DIRECT` is direct mode.
pub fn readProxy(a: Allocator, env: *const std.process.Environ.Map, config_root: []const u8, repo_name: []const u8) Allocator.Error!Proxy {
    if (env.get("CVMFS_HTTP_PROXY")) |v| {
        const value = std.mem.trim(u8, v, " \t");
        if (value.len > 0) return proxyFrom(a, value, "environment CVMFS_HTTP_PROXY", true);
    }
    const files = try configFiles(a, config_root, repo_name);
    var found: ?Proxy = null;
    for (files) |path| {
        const text = readFile(a, path) orelse continue;
        if (proxyLine(text)) |value| {
            found = if (value.len == 0) null else try proxyFrom(a, value, path, false);
        }
    }
    return found orelse .{};
}

fn proxyFrom(a: Allocator, value: []const u8, from: []const u8, host: bool) Allocator.Error!Proxy {
    const mode: ProxyMode = if (std.mem.eql(u8, value, "DIRECT")) .direct else .proxy;
    return .{
        .mode = mode,
        .value = try a.dupe(u8, value),
        .from = try a.dupe(u8, from),
        .host_injected = host,
    };
}

fn configFiles(a: Allocator, root: []const u8, repo_name: []const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(a, try std.fs.path.join(a, &.{ root, "default.conf" }));
    try list.append(a, try std.fs.path.join(a, &.{ root, "default.local" }));
    if (std.mem.indexOfScalar(u8, repo_name, '.')) |dot| {
        const domain = repo_name[dot + 1 ..];
        if (domain.len > 0) {
            try list.append(a, try std.fs.path.join(a, &.{ root, "domain.d", try std.fmt.allocPrint(a, "{s}.conf", .{domain}) }));
            try list.append(a, try std.fs.path.join(a, &.{ root, "domain.d", try std.fmt.allocPrint(a, "{s}.local", .{domain}) }));
        }
    }
    try list.append(a, try std.fs.path.join(a, &.{ root, "config.d", try std.fmt.allocPrint(a, "{s}.conf", .{repo_name}) }));
    try list.append(a, try std.fs.path.join(a, &.{ root, "config.d", try std.fmt.allocPrint(a, "{s}.local", .{repo_name}) }));
    return list.items;
}

fn readFile(a: Allocator, path: []const u8) ?[]const u8 {
    const opened = fsx.openRegular(fsx.cwd, path, true) catch return null;
    defer sys.close(opened.fd);
    return fsx.readAll(a, opened.fd, 1 << 20) catch null;
}

/// The last `CVMFS_HTTP_PROXY=` in a client file. Quotes around the value
/// are removed. A comment and a blank line are ignored.
fn proxyLine(text: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "export") and line.len > 6 and (line[6] == ' ' or line[6] == '\t'))
            line = std.mem.trim(u8, line[6..], " \t");
        const key = "CVMFS_HTTP_PROXY";
        if (!std.mem.startsWith(u8, line, key)) continue;
        var rest = std.mem.trim(u8, line[key.len..], " \t");
        if (rest.len == 0 or rest[0] != '=') continue;
        var value = std.mem.trim(u8, rest[1..], " \t");
        if (value.len > 0 and (value[0] == '"' or value[0] == '\'')) {
            const q = value[0];
            if (std.mem.indexOfScalarPos(u8, value, 1, q)) |end| {
                value = std.mem.trim(u8, value[1..end], " \t");
            } else continue;
        } else {
            if (std.mem.indexOfScalar(u8, value, '#')) |hash| value = std.mem.trimEnd(u8, value[0..hash], " \t");
        }
        found = value;
    }
    return found;
}

/// Run `argv[0]`, already an absolute path. A missing program is `present = false`.
pub fn runTool(a: Allocator, exe: ?[]const u8, argv: []const []const u8, envp: proc.Envp) Tool {
    const path = exe orelse return .{};
    const r = proc.run(a, path, argv, envp, .{
        .stdout_limit = 64 << 10,
        .stderr_limit = 4096,
        .timeout_ms = 20_000,
        .stdout_overflow = .truncate,
    }) catch |e| switch (e) {
        error.TimedOut => return .{ .present = true, .timed_out = true },
        else => return .{ .present = true, .code = 127 },
    };
    defer r.deinit(a);
    return .{ .present = true, .code = r.term.code() };
}

/// Read repository metadata from `tasks` processes. `srun`, when its path is
/// set, runs `srun -n N stat <repo>`. Otherwise this process forks.
/// A stale mount and a shell outside an allocation are not probed.
/// A `.` or `..` component is not opened. Forked readers are killed after 20s.
pub fn parallelProbe(a: Allocator, repo: []const u8, tasks: u8, in_job: bool, stale: bool, srun: ?[]const u8, envp: proc.Envp) Parallel {
    if (tasks == 0) return .{};
    if (stale) return .{ .kind = .stale, .tasks = tasks };
    if (!in_job) return .{ .kind = .outside, .tasks = tasks };
    if (repoPathUnsafe(repo)) return .{ .kind = .fork_fail, .tasks = tasks, .code = 1 };
    if (srun) |exe| {
        const n = std.fmt.allocPrint(a, "{d}", .{tasks}) catch return .{ .kind = .srun_fail, .tasks = tasks, .code = 127 };
        const tool = runTool(a, exe, &.{ exe, "-n", n, "stat", repo }, envp);
        if (tool.timed_out) return .{ .kind = .srun_timeout, .tasks = tasks };
        if (tool.code == 0) return .{ .kind = .srun_ok, .tasks = tasks };
        return .{ .kind = .srun_fail, .tasks = tasks, .code = tool.code };
    }
    const read = forkReads(repo, tasks);
    if (read.timed_out or read.failed != 0) return .{ .kind = .fork_fail, .tasks = tasks, .code = if (read.failed == 0) 1 else read.failed };
    return .{ .kind = .fork_ok, .tasks = tasks };
}

fn oneRead(path: []const u8) u8 {
    if (repoPathUnsafe(path)) return 1;
    var buf: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&buf, path) catch return 1;
    const opened = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return 1;
    const fd: i32 = @intCast(opened);
    var dents: [1024]u8 align(8) = undefined;
    const n = while (true) {
        const got = linux.getdents64(fd, &dents, dents.len);
        if (linux.errno(got) == .INTR) continue;
        break got;
    };
    _ = linux.close(fd);
    if (linux.errno(n) != .SUCCESS or n == 0) return 1;
    return 0;
}

const wnohang: i32 = 1;
const fork_budget_ms: i64 = 20_000;

const ForkRead = struct { failed: u32 = 0, timed_out: bool = false };
const Child = struct { pid: i32, pidfd: i32 };
const Wait = enum { running, ok, bad };

fn openPidfd(pid: i32) i32 {
    const rc = linux.pidfd_open(pid, 0);
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
}

fn closePidfd(fd: i32) void {
    if (fd >= 0) _ = linux.close(fd);
}

fn killViaPidfd(fd: i32) void {
    if (fd < 0) return;
    _ = linux.pidfd_send_signal(fd, .KILL, null, 0);
}

fn waitChild(pid: i32) Wait {
    while (true) {
        var raw: i32 = 0;
        const rc = linux.wait4(pid, &raw, wnohang, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return .running;
                const status: u32 = @bitCast(raw);
                if (linux.W.IFEXITED(status) and linux.W.EXITSTATUS(status) == 0) return .ok;
                return .bad;
            },
            .INTR => continue,
            else => return .bad,
        }
    }
}

fn settleOne(kid: Child, settled: *bool, open: *usize, failed: *u32) void {
    if (settled.*) return;
    switch (waitChild(kid.pid)) {
        .running => {},
        .ok => {
            settled.* = true;
            open.* -= 1;
            closePidfd(kid.pidfd);
        },
        .bad => {
            settled.* = true;
            open.* -= 1;
            failed.* += 1;
            closePidfd(kid.pidfd);
        },
    }
}

fn reapBatch(kids: []const Child, left_ms: *i64) ForkRead {
    var out: ForkRead = .{};
    var settled: [8]bool = @splat(false);
    var open: usize = kids.len;
    while (open > 0) {
        for (kids, 0..) |kid, i| settleOne(kid, &settled[i], &open, &out.failed);
        if (open == 0 or left_ms.* <= 0) break;
        const step: i64 = if (left_ms.* > 20) 20 else left_ms.*;
        var ts: linux.timespec = .{ .sec = 0, .nsec = @as(isize, @intCast(step)) * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
        left_ms.* -= step;
    }
    if (open == 0) return out;
    out.timed_out = true;
    for (kids, 0..) |kid, i| {
        if (!settled[i]) killViaPidfd(kid.pidfd);
    }
    var grace: i64 = 200;
    while (open > 0 and grace > 0) {
        for (kids, 0..) |kid, i| settleOne(kid, &settled[i], &open, &out.failed);
        if (open == 0) break;
        var gts: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
        _ = linux.nanosleep(&gts, null);
        grace -= 20;
    }
    for (kids, 0..) |kid, i| {
        if (settled[i]) continue;
        out.failed += 1;
        closePidfd(kid.pidfd);
    }
    return out;
}

fn forkReads(path: []const u8, n: u8) ForkRead {
    var out: ForkRead = .{};
    var kids: [8]Child = undefined;
    var started: usize = 0;
    var left_ms: i64 = fork_budget_ms;
    var i: u8 = 0;
    while (i < n) : (i += 1) {
        if (left_ms <= 0) {
            out.timed_out = true;
            out.failed += 1;
            continue;
        }
        if (started == kids.len) {
            const batch = reapBatch(kids[0..started], &left_ms);
            out.failed += batch.failed;
            if (batch.timed_out) out.timed_out = true;
            started = 0;
            if (out.timed_out) return out;
        }
        const pid: isize = @bitCast(linux.fork());
        if (pid == 0) linux.exit_group(oneRead(path));
        if (pid < 0) {
            out.failed += 1;
            continue;
        }
        const id: i32 = @intCast(pid);
        kids[started] = .{ .pid = id, .pidfd = openPidfd(id) };
        started += 1;
    }
    const batch = reapBatch(kids[0..started], &left_ms);
    out.failed += batch.failed;
    if (batch.timed_out) out.timed_out = true;
    return out;
}

const testing = std.testing;

fn scratch(a: Allocator) ![]u8 {
    return testscratch.dir(a, "cvmfs");
}

fn writeAt(path: []const u8, text: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, text);
}

test "the repository is EESSI unless EESSI_CVMFS_REPO is an absolute path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(arena.allocator());
    const pub_repo = repository(&env);
    try testing.expectEqualStrings("/cvmfs/software.eessi.io", pub_repo.path);
    try testing.expectEqualStrings("software.eessi.io", pub_repo.name);
    try env.put("EESSI_CVMFS_REPO", "relative/repo");
    try testing.expectEqualStrings("software.eessi.io", repository(&env).name);
    try env.put("EESSI_CVMFS_REPO", "/cvmfs/software.example/");
    const named = repository(&env);
    try testing.expectEqualStrings("/cvmfs/software.example", named.path);
    try testing.expectEqualStrings("software.example", named.name);
    try env.put("EESSI_CVMFS_REPO", "/cvmfs/software.eessi.io/../../etc");
    try testing.expectEqualStrings("/cvmfs/software.eessi.io", repository(&env).path);
    try env.put("EESSI_CVMFS_REPO", "/cvmfs/..");
    try testing.expectEqualStrings("software.eessi.io", repository(&env).name);
    try env.put("EESSI_CVMFS_REPO", "/cvmfs/./software.eessi.io");
    try testing.expectEqualStrings("/cvmfs/software.eessi.io", repository(&env).path);
}

test "a stat names a directory, a missing path and a forced stale mount" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try scratch(arena.allocator());
    defer fsx.deleteTree(arena.allocator(), fsx.cwd, root) catch {};
    try testing.expectEqual(Mount.ok, mountState(root, null));
    try testing.expectEqual(Mount.absent, mountState(try std.fmt.allocPrint(arena.allocator(), "{s}/missing", .{root}), null));
    try testing.expectEqual(Mount.enotconn, mountState(root, "ENOTCONN"));
    try testing.expectEqual(Mount.eio, mountState(root, "EIO"));
    try testing.expectEqual(Mount.absent, mountState(root, "ABSENT"));
}

test "the environment proxy wins, and a later client file wins over an earlier one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try scratch(a);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(try std.fs.path.join(a, &.{ root, "domain.d" }));
    try common.atomic.makedirs(try std.fs.path.join(a, &.{ root, "config.d" }));
    try writeAt(try std.fs.path.join(a, &.{ root, "default.local" }), "CVMFS_HTTP_PROXY=http://old:3128\n");
    try writeAt(try std.fs.path.join(a, &.{ root, "domain.d", "eessi.io.local" }), "export CVMFS_HTTP_PROXY=\"http://domain:3128\"\n");
    try writeAt(try std.fs.path.join(a, &.{ root, "config.d", "software.eessi.io.local" }), "# comment\nCVMFS_HTTP_PROXY=DIRECT\n");

    var env = std.process.Environ.Map.init(a);
    const from_file = try readProxy(a, &env, root, "software.eessi.io");
    try testing.expectEqual(ProxyMode.direct, from_file.mode);
    try testing.expect(!from_file.host_injected);
    try testing.expect(std.mem.endsWith(u8, from_file.from, "config.d/software.eessi.io.local"));

    try env.put("CVMFS_HTTP_PROXY", " http://host:3128 ");
    const from_env = try readProxy(a, &env, root, "software.eessi.io");
    try testing.expect(from_env.host_injected);
    try testing.expectEqualStrings("http://host:3128", from_env.value);
    try testing.expectEqualStrings("environment CVMFS_HTTP_PROXY", from_env.from);
    const File = struct { rel: []const u8, text: []const u8 };
    const Row = struct {
        files: []const File,
        mode: ProxyMode,
        value: []const u8,
    };
    const rows = [_]Row{
        .{
            .files = &.{
                .{ .rel = "default.conf", .text = "CVMFS_HTTP_PROXY=\"http://old:3128\"\n" },
                .{ .rel = "default.local", .text = "CVMFS_HTTP_PROXY=\"\"\n" },
            },
            .mode = .unset,
            .value = "",
        },
        .{
            .files = &.{
                .{ .rel = "default.conf", .text = "CVMFS_HTTP_PROXY=\"http://old:3128\"\n" },
                .{ .rel = "default.local", .text = "CVMFS_HTTP_PROXY=\"\"\n" },
                .{ .rel = "config.d/software.eessi.io.local", .text = "CVMFS_HTTP_PROXY=\"http://first:3128\"\nCVMFS_HTTP_PROXY=\n" },
            },
            .mode = .unset,
            .value = "",
        },
        .{
            .files = &.{
                .{ .rel = "default.local", .text = "export\tCVMFS_HTTP_PROXY=\"http://tab:3128\"\n" },
            },
            .mode = .proxy,
            .value = "http://tab:3128",
        },
        .{
            .files = &.{
                .{ .rel = "default.local", .text = "CVMFS_HTTP_PROXY=\" DIRECT \"\n" },
            },
            .mode = .direct,
            .value = "DIRECT",
        },
        .{
            .files = &.{
                .{ .rel = "default.local", .text = "CVMFS_HTTP_PROXY=\" \t \"\n" },
            },
            .mode = .unset,
            .value = "",
        },
    };
    for (rows, 0..) |row, n| {
        const dir = try std.fmt.allocPrint(a, "{s}/row-{d}", .{ root, n });
        try common.atomic.makedirs(dir);
        for (row.files) |file| {
            if (std.fs.path.dirname(file.rel)) |parent| {
                try common.atomic.makedirs(try std.fs.path.join(a, &.{ dir, parent }));
            }
            try writeAt(try std.fs.path.join(a, &.{ dir, file.rel }), file.text);
        }
        var row_env = std.process.Environ.Map.init(a);
        const got = try readProxy(a, &row_env, dir, "software.eessi.io");
        try testing.expectEqual(row.mode, got.mode);
        try testing.expectEqualStrings(row.value, got.value);
        try testing.expect(!got.host_injected);
    }
}

test "a parallel read uses srun when it is on PATH, and forks when it is not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try scratch(a);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const repo = try std.fs.path.join(a, &.{ root, "repo" });
    try common.atomic.makedirs(repo);
    const no_env: proc.Envp = &[_:null]?[*:0]const u8{};
    const forked = parallelProbe(a, repo, 2, true, false, null, no_env);
    try testing.expectEqual(ParallelKind.fork_ok, forked.kind);

    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    try common.atomic.makedirs(bin);
    const srun = try std.fs.path.join(a, &.{ bin, "srun" });
    const fd = try sys.openat(fsx.cwd, srun, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    try sys.writeAll(fd,
        \\#!/bin/sh
        \\dir=$(dirname "$0")
        \\printf '%s\n' "$@" > "$dir/argv"
        \\exit 0
        \\
    );
    _ = linux.fchmod(fd, 0o755);
    sys.close(fd);
    const found = (try proc.which(a, "srun", bin)).?;
    const ran = parallelProbe(a, repo, 2, true, false, found, no_env);
    try testing.expectEqual(ParallelKind.srun_ok, ran.kind);
    const recorded = readFile(a, try std.fs.path.join(a, &.{ bin, "argv" })).?;
    try testing.expect(std.mem.indexOf(u8, recorded, "-n\n2\nstat\n") != null);
    try testing.expect(std.mem.indexOf(u8, recorded, repo) != null);

    const outside = parallelProbe(a, repo, 2, false, false, null, no_env);
    try testing.expectEqual(ParallelKind.outside, outside.kind);
    const stale = parallelProbe(a, repo, 2, true, true, found, no_env);
    try testing.expectEqual(ParallelKind.stale, stale.kind);

    const many = parallelProbe(a, repo, 11, true, false, null, no_env);
    try testing.expectEqual(ParallelKind.fork_ok, many.kind);
    try testing.expectEqual(@as(u8, 11), many.tasks);
    const escaped = parallelProbe(a, "/cvmfs/../etc", 1, true, false, null, no_env);
    try testing.expectEqual(ParallelKind.fork_fail, escaped.kind);
}

test "readProxy ignores a FIFO client config file instead of blocking" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try scratch(a);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const fifo = try std.fs.path.join(a, &.{ root, "default.local" });
    var zbuf: [sys.path_max:0]u8 = undefined;
    const zfifo = try sys.z(&zbuf, fifo);
    try testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.mknodat(linux.AT.FDCWD, zfifo.ptr, 0o010600, 0)),
    );
    var env = std.process.Environ.Map.init(a);
    const got = try readProxy(a, &env, root, "software.eessi.io");
    try testing.expectEqual(ProxyMode.unset, got.mode);
}

/// How the repository is mounted, from the mount table and the user
/// namespace, not from an environment variable on its own.
pub const Kind = enum { system, namespace, mountrepo, absent, other };

/// A classified mount. `at` is the directory that holds the files when that
/// is not the configured repository path.
pub const View = struct {
    kind: Kind = .other,
    at: []const u8 = "",
};

/// The compat `bash` and its program interpreter. `missing` is true only
/// when `bash` is an ELF file and the interpreter path is not a file.
pub const Compat = struct {
    bash: []const u8 = "",
    interp: []const u8 = "",
    missing: bool = false,
};

fn statType(path: []const u8, follow: bool) ?fsx.Stat {
    const flags: u32 = linux.AT.STATX_DONT_SYNC | (if (follow) @as(u32, 0) else linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT);
    return fsx.statAtFlags(fsx.cwd, path, flags, fsx.type_statx_mask) catch null;
}

fn isDir(path: []const u8) bool {
    const st = statType(path, false) orelse return false;
    return st.isDir();
}

fn isReg(path: []const u8) bool {
    const st = statType(path, true) orelse return false;
    return st.isReg();
}

fn isCvmfsFuse(fstype: []const u8, source: []const u8) bool {
    return (std.mem.eql(u8, fstype, "fuse") and std.mem.eql(u8, source, "cvmfs2")) or std.mem.eql(u8, fstype, "fuse.cvmfs");
}

fn isMountrepoFuse(fstype: []const u8, source: []const u8) bool {
    return isCvmfsFuse(fstype, source) or (std.mem.eql(u8, fstype, "fuse") and std.mem.eql(u8, source, "/dev/fuse"));
}

fn underCvmfs(path: []const u8) bool {
    return std.mem.eql(u8, path, "/cvmfs") or std.mem.startsWith(u8, path, "/cvmfs/");
}

/// True when `text` is the host identity map, or cannot be read. Anything
/// else is a user namespace.
pub fn identityUidMap(text: []const u8) bool {
    const line = std.mem.trim(u8, text, " \t\r\n");
    if (line.len == 0) return true;
    if (std.mem.indexOfScalar(u8, line, '\n') != null) return false;
    var it = std.mem.tokenizeAny(u8, line, " \t");
    const first = it.next() orelse return true;
    const second = it.next() orelse return false;
    const third = it.next() orelse return false;
    if (it.next() != null) return false;
    return std.mem.eql(u8, first, "0") and std.mem.eql(u8, second, "0") and std.mem.eql(u8, third, "4294967295");
}

fn envSet(env: *const std.process.Environ.Map, name: []const u8) bool {
    const v = env.get(name) orelse return false;
    return v.len > 0;
}

/// Read live CernVM-FS client telemetry directly from kernel virtual xattrs
/// (`user.revision`, `user.version`, `user.proxy`, `user.host`, `user.nioerr`,
/// `user.expires`, `user.nclg`) on `repo_path` via `fgetxattr(2)` with zero
/// subprocess spawns. Returns `null` when the path is not a live CVMFS mount
/// exposing virtual xattrs.
pub fn readTelemetry(a: Allocator, repo_path: []const u8) ?common.fsprofile.CvmfsTelemetry {
    return (common.fsprofile.readCvmfsTelemetryPath(a, repo_path) catch return null) orelse null;
}

/// Classify `repo`. A cvmfsexec namespace needs a fuse mount of `cvmfs2` at
/// `/cvmfs/<name>`, a uid map that is not the identity, and the three
/// variables cvmfsexec sets. A mountrepo mount is a fuse mount whose target
/// ends in `/dist/cvmfs/<name>`, or the repository path itself when that
/// path is outside `/cvmfs` and the mount table calls it fuse.
pub fn classify(a: Allocator, repo: Repo, mount: Mount, mountinfo: []const u8, uid_map: []const u8, env: *const std.process.Environ.Map) Allocator.Error!View {
    if (repoPathUnsafe(repo.path) or !repoNameOk(repo.name)) return .{ .kind = .other };
    const entries = try mount_table.entries(a, mountinfo);
    const at_cvmfs = try std.fmt.allocPrint(a, "/cvmfs/{s}", .{repo.name});
    const namespace = !identityUidMap(uid_map) and envSet(env, "CVMFSMOUNT") and envSet(env, "CVMFSUMOUNT") and envSet(env, "CVMFSEXEC_CMDFD");
    if (namespace) for (entries) |e| {
        if (std.mem.eql(u8, e.target, at_cvmfs) and isCvmfsFuse(e.fstype, e.source))
            return .{ .kind = .namespace, .at = at_cvmfs };
    };
    const suffix = try std.fmt.allocPrint(a, "/dist/cvmfs/{s}", .{repo.name});
    for (entries) |e| {
        if (!isMountrepoFuse(e.fstype, e.source)) continue;
        if (std.mem.endsWith(u8, e.target, suffix) and isDir(e.target)) return .{ .kind = .mountrepo, .at = e.target };
    }
    if (!underCvmfs(repo.path)) for (entries) |e| {
        if (std.mem.eql(u8, e.target, repo.path) and isMountrepoFuse(e.fstype, e.source) and isDir(repo.path))
            return .{ .kind = .mountrepo, .at = repo.path };
    };
    // A live directory under `/cvmfs` is the system repository. A readable
    // mount table is not required: the table can be empty or unreadable in a
    // user namespace. `ENOTCONN` and `EIO` stay `.other`, so a stale mount is
    // not reported as a healthy system repo.
    if (underCvmfs(repo.path) and mount == .ok) return .{ .kind = .system, .at = repo.path };
    if (mount == .absent) return .{ .kind = .absent };
    return .{ .kind = .other, .at = repo.path };
}

/// Read `bash` and its `PT_INTERP`. A missing file, or a file that is not
/// ELF, is not a missing interpreter: the caller keeps working.
pub fn compatInterpreter(a: Allocator, bash: []const u8) Compat {
    const opened = fsx.openRegularNoAtime(fsx.cwd, bash, true) catch return .{};
    defer sys.close(opened.fd);
    const elf = elfcheck.parse(a, opened.fd) catch return .{ .bash = bash };
    const interp = elf.interp orelse return .{ .bash = bash };
    return .{ .bash = bash, .interp = interp, .missing = !isReg(interp) };
}

test "identity uid map is one host line and nothing else" {
    try testing.expect(identityUidMap(""));
    try testing.expect(identityUidMap("0 0 4294967295\n"));
    try testing.expect(!identityUidMap("1000 0 1\n"));
    try testing.expect(!identityUidMap("0 0 1\n"));
}

test "classify names a namespace only when the mount, the map and the variables agree" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repo: Repo = .{ .path = "/cvmfs/software.eessi.io", .name = "software.eessi.io" };
    const info =
        \\36 35 0:35 / /cvmfs/software.eessi.io rw - fuse cvmfs2 rw
        \\
    ;
    var env = std.process.Environ.Map.init(a);
    try env.put("CVMFSMOUNT", "/opt/cvmfsexec/mountrepo");
    try env.put("CVMFSUMOUNT", "/opt/cvmfsexec/umountrepo");
    try env.put("CVMFSEXEC_CMDFD", "3");
    const named = try classify(a, repo, .ok, info, "1000 0 1\n", &env);
    try testing.expectEqual(Kind.namespace, named.kind);

    const host = try classify(a, repo, .ok, info, "0 0 4294967295\n", &env);
    try testing.expectEqual(Kind.system, host.kind);

    var bare = std.process.Environ.Map.init(a);
    const no_vars = try classify(a, repo, .ok, info, "1000 0 1\n", &bare);
    try testing.expectEqual(Kind.system, no_vars.kind);

    const stale_mount = try classify(a, repo, .enotconn, info, "0 0 4294967295\n", &bare);
    try testing.expectEqual(Kind.other, stale_mount.kind);
    const dotdot: Repo = .{ .path = "/cvmfs/../etc", .name = "etc" };
    const escaped = try classify(a, dotdot, .ok, info, "0 0 4294967295\n", &bare);
    try testing.expectEqual(Kind.other, escaped.kind);

    const gone = try classify(a, repo, .absent, "", "0 0 4294967295\n", &bare);
    try testing.expectEqual(Kind.absent, gone.kind);
}

test "classify names a mountrepo fuse mount outside /cvmfs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try scratch(a);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const at = try std.fs.path.join(a, &.{ root, "dist", "cvmfs", "software.eessi.io" });
    try common.atomic.makedirs(at);
    const repo: Repo = .{ .path = "/cvmfs/software.eessi.io", .name = "software.eessi.io" };
    const info = try std.fmt.allocPrint(a, "40 1 0:40 / {s} rw - fuse /dev/fuse rw\n", .{at});
    var env = std.process.Environ.Map.init(a);
    const view = try classify(a, repo, .absent, info, "0 0 4294967295\n", &env);
    try testing.expectEqual(Kind.mountrepo, view.kind);
    try testing.expectEqualStrings(at, view.at);

    const cvmfs_at = try std.fs.path.join(a, &.{ root, "dist", "cvmfs", "fuse.example" });
    try common.atomic.makedirs(cvmfs_at);
    const cvmfs_repo: Repo = .{ .path = "/cvmfs/fuse.example", .name = "fuse.example" };
    const cvmfs_info = try std.fmt.allocPrint(a, "41 1 0:41 / {s} rw - fuse.cvmfs cvmfs2 rw\n", .{cvmfs_at});
    const cvmfs_view = try classify(a, cvmfs_repo, .absent, cvmfs_info, "0 0 4294967295\n", &env);
    try testing.expectEqual(Kind.mountrepo, cvmfs_view.kind);
    try testing.expectEqualStrings(cvmfs_at, cvmfs_view.at);
}
