//! Site acceptance, replacement and release tools behind the POSIX shims.
//! `eb-local __site NAME ARGS...` runs the Zig body of one shim.
//! External programs start with argv.
//! A shim other than tools/release-prepare looks for zig-out/bin/eb-local, then EB_LOCAL_SITE_BIN, then EB_LOCAL_BIN, then an eb-local on PATH whose first four lines omit the delegation-shim marker.
//! tools/release-prepare builds this tree and runs that tree's zig-out/bin/eb-local.
//! The mask shim accepts an eb-local passed as its first argument after EB_LOCAL_SITE_BIN and EB_LOCAL_BIN and before an eb-local on PATH.
//! A bash session carries the module function and the shell text that eb-local env and dev emit.

const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const cli = common.cli;
const launcher = @import("launcher.zig");
const jobs = @import("site_jobs.zig");
const dev = @import("site_dev.zig");
const replace = @import("site_replace.zig");
const tools = @import("site_tools.zig");
const Allocator = std.mem.Allocator;
const Env = launcher.Env;
const fd_t = sys.fd_t;

/// The result of one external program.
pub const Ran = struct {
    code: u8,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

/// Where the output of an external program goes.
pub const Sink = enum {
    inherit,
    capture,
    capture_both,
    quiet,
};

/// A bash process that keeps the module function and evaluated shell text.
pub const Session = struct {
    pid: linux.pid_t,
    cmd: fd_t,
    reply: fd_t,
    dir: []const u8,
    seq: u32 = 0,
    pending: std.ArrayList([]const u8) = .empty,
};

/// The state one site tool runs with.
pub const Site = struct {
    a: Allocator,
    e: Env,
    args: []const []const u8,
    shim: []const u8,
    here: []const u8,
    label: []const u8,
    out: fd_t = 1,
    err: fd_t = 2,
    errexit: bool = false,
    halted: ?u8 = null,
    session: ?*Session = null,
    scratch: ?[]const u8 = null,

    /// Write `bytes` to the current standard output.
    pub fn put(s: *Site, bytes: []const u8) void {
        cli.put(s.out, bytes);
    }

    /// Write formatted text to the current standard output.
    pub fn say(s: *Site, comptime f: []const u8, args: anytype) void {
        cli.put(s.out, launcher.fmt(s.a, f, args));
    }

    /// Write formatted text to the current standard error.
    pub fn warn(s: *Site, comptime f: []const u8, args: anytype) void {
        cli.put(s.err, launcher.fmt(s.a, f, args));
    }

    /// Stop the tool with status `code`.
    pub fn halt(s: *Site, code: u8) void {
        if (s.halted == null) s.halted = code;
    }

    /// Whether the tool has stopped.
    pub fn stopped(s: *Site) bool {
        return s.halted != null;
    }

    /// Stop with `code` when errexit is on and `code` is not 0.
    pub fn check(s: *Site, code: u8) u8 {
        if (code != 0 and s.errexit) s.halt(code);
        return code;
    }

    /// The value of `name`, or null after stopping the tool when it is unset or empty.
    pub fn require(s: *Site, name: []const u8, message: []const u8) ?[]const u8 {
        if (launcher.nonempty(s.e.get(name))) |v| return v;
        s.warn("{s}: {s}: {s}\n", .{ s.label, name, message });
        s.halt(1);
        return null;
    }

    /// Set `name` in the environment and in the bash session.
    pub fn set(s: *Site, name: []const u8, value: []const u8) void {
        s.e.set(name, value);
        if (s.session) |ss| ss.pending.append(s.a, launcher.fmt(s.a, "export {s}={s}\n", .{ name, quote(s.a, value) })) catch s.halt(1);
    }

    /// Remove `name` from the environment and from the bash session.
    pub fn unset(s: *Site, name: []const u8) void {
        s.e.unset(name);
        if (s.session) |ss| ss.pending.append(s.a, launcher.fmt(s.a, "unset {s}\n", .{name})) catch s.halt(1);
    }

    /// Change the working directory of this process and of the bash session.
    pub fn cd(s: *Site, dir: []const u8) u8 {
        var zb: [sys.path_max:0]u8 = undefined;
        const z = sys.z(&zb, dir) catch return 1;
        if (linux.errno(linux.chdir(z.ptr)) != .SUCCESS) {
            s.warn("{s}: cd: {s}: No such file or directory\n", .{ s.label, dir });
            return 1;
        }
        if (s.session) |ss| ss.pending.append(s.a, launcher.fmt(s.a, "cd -- {s} || return 1\n", .{quote(s.a, dir)})) catch s.halt(1);
        return 0;
    }

    /// Run `argv` and send its output where `sink` says.
    pub fn run(s: *Site, argv: []const []const u8, sink: Sink) Ran {
        return s.runWith(s.e, argv, sink, null, null);
    }

    /// Run `argv` with environment `env`, optional stdin bytes and optional output descriptors.
    pub fn runWith(s: *Site, env: Env, argv: []const []const u8, sink: Sink, input: ?[]const u8, fds: ?[2]fd_t) Ran {
        const exe = launcher.which(s.a, env, argv[0]) orelse {
            if (sink != .quiet) s.warn("{s}: {s}: command not found\n", .{ s.label, argv[0] });
            return .{ .code = 127 };
        };
        var opts: proc.Options = .{
            .timeout_ms = null,
            .new_session = false,
            .stdout_limit = 64 << 20,
            .stderr_limit = 16 << 20,
            .exec_error = true,
            .stdin = input,
        };
        const out_fd = if (fds) |f| f[0] else s.out;
        const err_fd = if (fds) |f| f[1] else s.err;
        switch (sink) {
            .inherit => {
                opts.stdout_fd = out_fd;
                opts.stderr_fd = err_fd;
            },
            .capture => opts.stderr_fd = err_fd,
            .capture_both => {},
            .quiet => {
                opts.stdout_limit = 1 << 20;
                opts.stderr_limit = 0;
            },
        }
        const r = proc.run(s.a, exe, argv, env.envp(), opts) catch |err| {
            const code: u8 = if (err == error.NotFound) 127 else 126;
            if (sink != .quiet) s.warn("{s}: {s}: {s}\n", .{ s.label, argv[0], describeErr(err) });
            return .{ .code = code };
        };
        return .{ .code = @intCast(@min(r.term.code(), 255)), .stdout = r.stdout, .stderr = r.stderr };
    }

    /// Run `argv` and return its standard output without trailing newlines.
    pub fn capture(s: *Site, argv: []const []const u8) Ran {
        var r = s.run(argv, .capture);
        r.stdout = trimNl(r.stdout);
        return r;
    }

    /// Feed `input` to `argv` and return the result.
    pub fn pipe(s: *Site, input: []const u8, argv: []const []const u8, sink: Sink) Ran {
        return s.runWith(s.e, argv, sink, input, null);
    }

    /// Run `argv` with standard output and standard error written to `path`.
    pub fn runTo(s: *Site, argv: []const []const u8, path: []const u8, append: bool) u8 {
        const fd = openOut(path, append) orelse return 1;
        defer sys.close(fd);
        return s.runWith(s.e, argv, .inherit, null, .{ fd, fd }).code;
    }

    /// Run `argv` with standard output written to `out_path` and standard error to `err_path`.
    pub fn runSplit(s: *Site, argv: []const []const u8, out_path: []const u8, err_path: []const u8) u8 {
        const o = openOut(out_path, false) orelse return 1;
        defer sys.close(o);
        const e = openOut(err_path, false) orelse return 1;
        defer sys.close(e);
        return s.runWith(s.e, argv, .inherit, null, .{ o, e }).code;
    }

    /// Write `bytes` to `path`, replacing it.
    pub fn write(s: *Site, path: []const u8, bytes: []const u8) u8 {
        const fd = openOut(path, false) orelse {
            s.warn("{s}: {s}: cannot write\n", .{ s.label, path });
            return 1;
        };
        defer sys.close(fd);
        sys.writeAll(fd, bytes) catch return 1;
        return 0;
    }

    /// The bytes of `path`, or null when it cannot be read.
    pub fn read(s: *Site, path: []const u8) ?[]u8 {
        const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY }, 0) catch return null;
        defer sys.close(fd);
        return fsx.readAll(s.a, fd, 64 << 20) catch null;
    }

    /// Create `path` and its parents.
    pub fn mkdirp(s: *Site, path: []const u8) u8 {
        return s.run(&.{ "mkdir", "-p", path }, .inherit).code;
    }

    /// Remove `path` and everything under it.
    pub fn removeTree(s: *Site, path: []const u8) void {
        if (!launcher.exists(path)) return;
        fsx.deleteTree(s.a, fsx.cwd, path) catch {};
    }

    /// A private scratch directory for this tool.
    pub fn scratchDir(s: *Site) []const u8 {
        if (s.scratch) |d| return d;
        const base = launcher.nonempty(s.e.get("TMPDIR")) orelse "/tmp";
        const d = fsx.mkdtemp(s.a, base, "eb-local-site-") catch {
            s.halt(1);
            return base;
        };
        s.scratch = d;
        return d;
    }

    /// Start a bash session whose output goes to the current descriptors.
    pub fn openSession(s: *Site) bool {
        const bash = launcher.which(s.a, s.e, "bash") orelse {
            s.warn("{s}: bash: command not found\n", .{s.label});
            return false;
        };
        const dir = fsx.mkdtemp(s.a, s.scratchDir(), "session-") catch return false;
        var cmd_pipe: [2]i32 = undefined;
        var rep_pipe: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&cmd_pipe, .{ .CLOEXEC = true })) != .SUCCESS) return false;
        if (linux.errno(linux.pipe2(&rep_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
            sys.close(cmd_pipe[0]);
            sys.close(cmd_pipe[1]);
            return false;
        }
        const envp = s.e.envp();
        const zbash = s.a.dupeSentinel(u8, bash, 0) catch return false;
        const zdriver = s.a.dupeSentinel(u8, session_driver, 0) catch return false;
        const argv = [_:null]?[*:0]const u8{ zbash.ptr, "--noprofile", "--norc", "-c", zdriver.ptr };
        const pid_rc = linux.fork();
        if (linux.errno(pid_rc) != .SUCCESS) return false;
        const pid: linux.pid_t = @intCast(pid_rc);
        if (pid == 0) {
            const hi_cmd = linux.fcntl(cmd_pipe[0], linux.F.DUPFD, 10);
            const hi_rep = linux.fcntl(rep_pipe[1], linux.F.DUPFD, 10);
            _ = linux.dup2(@intCast(hi_cmd), 0);
            _ = linux.dup2(@intCast(hi_rep), 4);
            _ = linux.dup2(s.out, 1);
            _ = linux.dup2(s.err, 2);
            _ = linux.execve(zbash.ptr, &argv, envp);
            linux.exit(127);
        }
        sys.close(cmd_pipe[0]);
        sys.close(rep_pipe[1]);
        const ss = s.a.create(Session) catch return false;
        ss.* = .{ .pid = pid, .cmd = cmd_pipe[1], .reply = rep_pipe[0], .dir = dir };
        s.session = ss;
        return true;
    }

    /// End the bash session.
    pub fn closeSession(s: *Site) void {
        const ss = s.session orelse return;
        sys.writeAll(ss.cmd, "quit\n") catch {};
        sys.close(ss.cmd);
        sys.close(ss.reply);
        var status: i32 = 0;
        _ = linux.waitpid(ss.pid, &status, 0);
        s.removeTree(ss.dir);
        s.session = null;
    }

    /// Run shell text in the bash session and copy the session's exported environment back.
    pub fn shell(s: *Site, text: []const u8) u8 {
        if (s.session == null and !s.openSession()) return 127;
        const ss = s.session.?;
        ss.seq += 1;
        const path = launcher.fmt(s.a, "{s}/cmd-{d}", .{ ss.dir, ss.seq });
        var body: std.ArrayList(u8) = .empty;
        for (ss.pending.items) |p| body.appendSlice(s.a, p) catch return 1;
        ss.pending.clearRetainingCapacity();
        body.appendSlice(s.a, text) catch return 1;
        body.append(s.a, '\n') catch return 1;
        if (s.write(path, body.items) != 0) return 1;
        sys.writeAll(ss.cmd, launcher.fmt(s.a, "{s}\n", .{path})) catch return 1;
        const frame = readFrame(s.a, ss.reply) orelse return 1;
        const nl1 = std.mem.indexOfScalar(u8, frame, '\n') orelse return 1;
        const code = std.fmt.parseInt(u8, frame[0..nl1], 10) catch 1;
        const rest = frame[nl1 + 1 ..];
        const nl2 = std.mem.indexOfScalar(u8, rest, '\n') orelse return code;
        const cwd = rest[0..nl2];
        if (cwd.len > 0) {
            var zb: [sys.path_max:0]u8 = undefined;
            if (sys.z(&zb, cwd)) |z| {
                _ = linux.chdir(z.ptr);
            } else |_| {}
        }
        s.adoptEnv(rest[nl2 + 1 ..]);
        return code;
    }

    /// Run shell text in the bash session and return its standard output without trailing newlines.
    pub fn shellCapture(s: *Site, text: []const u8) Ran {
        const path = launcher.fmt(s.a, "{s}/capture-{d}", .{ s.scratchDir(), if (s.session) |ss| ss.seq + 1 else 0 });
        const wrapped = launcher.fmt(s.a, "{{\n{s}\n}} > {s}", .{ text, quote(s.a, path) });
        const code = s.shell(wrapped);
        const got = s.read(path) orelse "";
        return .{ .code = code, .stdout = trimNl(got) };
    }

    /// Replace the environment with the NUL-separated `NAME=value` records in `block`.
    pub fn adoptEnv(s: *Site, block: []const u8) void {
        var fresh = common.env.Builder.init(s.a);
        var it = std.mem.splitScalar(u8, block, 0);
        while (it.next()) |rec| {
            if (rec.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, rec, '=') orelse continue;
            if (eq == 0) continue;
            fresh.set(rec[0..eq], rec[eq + 1 ..]) catch return;
        }
        var gone: std.ArrayList([]const u8) = .empty;
        for (s.e.b.names.items) |n| {
            if (fresh.get(n) == null) gone.append(s.a, s.a.dupe(u8, n) catch return) catch return;
        }
        for (gone.items) |n| s.e.b.unset(n);
        for (fresh.names.items) |n| s.e.b.set(n, fresh.get(n).?) catch return;
    }

    /// Evaluate the shell text that `argv` prints, as `eval "$(argv)"` does.
    pub fn evalOf(s: *Site, argv: []const []const u8) u8 {
        const r = s.run(argv, .capture);
        return s.shell(launcher.fmt(s.a, "eval {s}", .{quote(s.a, trimNl(r.stdout))}));
    }

    /// Run `module ARGS...` in the bash session.
    pub fn module(s: *Site, args: []const []const u8) u8 {
        var body: std.ArrayList(u8) = .empty;
        body.appendSlice(s.a, "module") catch return 1;
        for (args) |arg| {
            body.append(s.a, ' ') catch return 1;
            body.appendSlice(s.a, quote(s.a, arg)) catch return 1;
        }
        return s.shell(body.items);
    }

    /// What `command -v NAME` prints in the bash session.
    pub fn commandV(s: *Site, name: []const u8) Ran {
        return s.shellCapture(launcher.fmt(s.a, "command -v {s}", .{quote(s.a, name)}));
    }
};

fn describeErr(err: anyerror) []const u8 {
    if (sys.asError(err)) |e| return sys.describe(e);
    return @errorName(err);
}

const session_driver =
    \\exec 3<&0
    \\exec 0</dev/null
    \\set +e
    \\set -o pipefail
    \\__site_env=$(command -v env)
    \\while IFS= read -r __site_cmd <&3; do
    \\  [ "$__site_cmd" = quit ] && break
    \\  . "$__site_cmd"
    \\  __site_st=$?
    \\  printf '%s\n' "$__site_st" >&4
    \\  pwd -P >&4
    \\  "$__site_env" -0 >&4
    \\  printf '\0' >&4
    \\done
;

fn readFrame(a: Allocator, fd: fd_t) ?[]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var lines: u8 = 0;
    var prev_zero = false;
    var byte: [1]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &byte) catch return null;
        if (n == 0) return null;
        buf.append(a, byte[0]) catch return null;
        if (lines < 2) {
            if (byte[0] == '\n') lines += 1;
            continue;
        }
        if (byte[0] == 0) {
            if (prev_zero) return buf.items;
            prev_zero = true;
        } else prev_zero = false;
    }
}

fn openOut(path: []const u8, append: bool) ?fd_t {
    if (append) return sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch null;
    return sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch null;
}

/// `text` as one single-quoted shell word.
pub fn quote(a: Allocator, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    out.append(a, '\'') catch std.process.exit(1);
    for (text) |c| {
        if (c == '\'') {
            out.appendSlice(a, "'\\''") catch std.process.exit(1);
        } else out.append(a, c) catch std.process.exit(1);
    }
    out.append(a, '\'') catch std.process.exit(1);
    return out.toOwnedSlice(a) catch std.process.exit(1);
}

/// `text` without its trailing newlines.
pub fn trimNl(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and text[end - 1] == '\n') end -= 1;
    return text[0..end];
}

/// The first line of `text`.
pub fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..end];
}

/// The last `n` lines of `text`, each prefixed with four spaces.
pub fn tailIndented(a: Allocator, text: []const u8, n: usize) []u8 {
    const body = trimNl(text);
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(a);
    if (body.len > 0) {
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |l| lines.append(a, l) catch std.process.exit(1);
    }
    const start = if (lines.items.len > n) lines.items.len - n else 0;
    var out: std.ArrayList(u8) = .empty;
    for (lines.items[start..]) |l| {
        out.appendSlice(a, "    ") catch std.process.exit(1);
        out.appendSlice(a, l) catch std.process.exit(1);
        out.append(a, '\n') catch std.process.exit(1);
    }
    return out.toOwnedSlice(a) catch std.process.exit(1);
}

/// The last `n` lines of `text`.
pub fn tail(text: []const u8, n: usize) []const u8 {
    if (n == 0) return "";
    var end = text.len;
    if (end > 0 and text[end - 1] == '\n') end -= 1;
    var seen: usize = 0;
    var i = end;
    while (i > 0) : (i -= 1) {
        if (text[i - 1] == '\n') {
            seen += 1;
            if (seen == n) return text[i..];
        }
    }
    return text;
}

/// Whether `path` is a directory.
pub fn isDir(path: []const u8) bool {
    return launcher.isDir(path);
}

/// Whether `path` exists, following links.
pub fn exists(path: []const u8) bool {
    _ = fsx.statAt(fsx.cwd, path, true) catch return false;
    return true;
}

/// The resolved path of `path`, or null.
pub fn realpath(a: Allocator, path: []const u8) ?[]u8 {
    var buf: [sys.path_max]u8 = undefined;
    const real = fsx.realpath(fsx.cwd, path, &buf) catch return null;
    return a.dupe(u8, real) catch null;
}

/// `date +%s.%N`.
pub fn now(s: *Site) []const u8 {
    return s.capture(&.{ "date", "+%s.%N" }).stdout;
}

/// The seconds from `a` to `b` with three decimals, as awk prints them.
pub fn elapsed(s: *Site, a: []const u8, b: []const u8) []const u8 {
    return s.capture(&.{ "awk", "-v", launcher.fmt(s.a, "a={s}", .{a}), "-v", launcher.fmt(s.a, "b={s}", .{b}), "BEGIN{printf \"%.3f\", b-a}" }).stdout;
}

/// The count of lines `wc -l` prints for `text`.
pub fn wcLines(s: *Site, text: []const u8) []const u8 {
    return trimNl(s.pipe(text, &.{ "wc", "-l" }, .capture).stdout);
}

/// The EESSI repository that EESSI_CVMFS_REPO names, or /cvmfs/software.eessi.io.
pub fn eessiRepo(e: Env) []const u8 {
    return launcher.nonempty(e.get("EESSI_CVMFS_REPO")) orelse "/cvmfs/software.eessi.io";
}

/// Whether `found` lies under `repo`.
pub fn underRepo(repo: []const u8, found: []const u8) bool {
    return found.len > repo.len and std.mem.startsWith(u8, found, repo) and found[repo.len] == '/';
}

/// The exit status of a run with `fail` failed checks.
pub fn failStatus(fail: u32) u8 {
    return if (fail == 0) 0 else 1;
}

/// Run the site tool `args[0]` and return its exit status.
pub fn main(a: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    if (args.len == 0) {
        cli.put(2, "eb-local: __site needs a tool name\n");
        return 2;
    }
    const b = a.create(common.env.Builder) catch return 1;
    b.* = launcher.builderFrom(a, env);
    const e: Env = .{ .b = b };
    const shim = e.get("EB_LOCAL_SITE_SHIM") orelse "";
    e.unset("EB_LOCAL_SITE_SHIM");
    const here = if (shim.len > 0) (std.fs.path.dirname(shim) orelse ".") else ".";
    const name = args[0];
    var s: Site = .{
        .a = a,
        .e = e,
        .args = args[1..],
        .shim = shim,
        .here = here,
        .label = if (shim.len > 0) std.fs.path.basename(shim) else name,
    };
    const probe = e.get("EB_LOCAL_TEST_SITE_PROBE");
    e.unset("EB_LOCAL_TEST_SITE_PROBE");
    const code: u8 = if (std.mem.eql(u8, name, "build-job"))
        jobs.buildJob(&s, probe)
    else if (std.mem.eql(u8, name, "rtrash-job"))
        jobs.rtrashJob(&s, probe)
    else if (std.mem.eql(u8, name, "dev-tasks"))
        dev.devTasks(&s, probe)
    else if (std.mem.eql(u8, name, "lang-dev-tasks"))
        dev.langDevTasks(&s, probe)
    else if (std.mem.eql(u8, name, "static-dev"))
        dev.staticDev(&s)
    else if (std.mem.eql(u8, name, "static-ns"))
        dev.staticNs(&s)
    else if (std.mem.eql(u8, name, "nix-dev"))
        replace.nixDev(&s)
    else if (std.mem.eql(u8, name, "replace-under-dependents"))
        replace.replaceUnderDependents(&s)
    else if (std.mem.eql(u8, name, "guix-graft-under-dependents"))
        replace.guixGraft(&s)
    else if (std.mem.eql(u8, name, "spack-splice-under-dependents"))
        replace.spackSplice(&s)
    else if (std.mem.eql(u8, name, "check-arm-mask"))
        tools.checkArmMask(&s)
    else if (std.mem.eql(u8, name, "arm-mask-inner"))
        tools.armMaskInner(&s)
    else if (std.mem.eql(u8, name, "release-prepare"))
        tools.releasePrepare(&s)
    else blk: {
        s.warn("eb-local: __site: unknown tool {s}\n", .{name});
        break :blk 2;
    };
    s.closeSession();
    if (s.scratch) |d| s.removeTree(d);
    return s.halted orelse code;
}

test "quote keeps a single quote inside one shell word" {
    const a = std.testing.allocator;
    const q = quote(a, "it's");
    defer a.free(q);
    try std.testing.expectEqualStrings("'it'\\''s'", q);
}

test "underRepo needs a slash after the repository" {
    try std.testing.expect(underRepo("/cvmfs/x", "/cvmfs/x/bin/cc"));
    try std.testing.expect(!underRepo("/cvmfs/x", "/cvmfs/xy/bin/cc"));
    try std.testing.expect(!underRepo("/cvmfs/x", ""));
}

test "tailIndented keeps the last lines" {
    const a = std.testing.allocator;
    const t = tailIndented(a, "a\nb\nc\n", 2);
    defer a.free(t);
    try std.testing.expectEqualStrings("    b\n    c\n", t);
    try std.testing.expectEqualStrings("b\nc\n", tail("a\nb\nc\n", 2));
}
