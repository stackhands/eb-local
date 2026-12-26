//! Guest setup of `eb-local __vm-run`.
//! The job document is NUL-separated data.
//! The guest reads it, checks the CPU view, and execs COMMAND with its own arguments.
//! A COMMAND that is itself a shell command still runs that shell.
//! EESSI's eessi_archdetect.sh stays an external Bash file.

const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const cli = common.cli;
const launcher = @import("launcher.zig");
const Allocator = std.mem.Allocator;
const Env = launcher.Env;

/// Exit status when the CPU view does not name the target.
pub const status_unverified: u8 = 126;
/// The first field of a guest job document.
pub const job_magic = "EBVMJOB1";

/// The environment, working directory and command read from a guest job document.
pub const JobDoc = struct {
    env: []const [2][]const u8,
    cwd: []const u8,
    command: []const []const u8,
};

fn field(a: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) return error.BadEnv;
    try out.appendSlice(a, bytes);
    try out.append(a, 0);
}

/// Encode the guest job as NUL-terminated records.
/// `E` carries a name and a value, `C` the working directory, and `A` one command word.
pub fn encodeJob(a: Allocator, env: []const [2][]const u8, extra: []const [2][]const u8, cwd: []const u8, command: []const []const u8) error{ BadEnv, OutOfMemory }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try field(a, &out, job_magic);
    for ([_][]const [2][]const u8{ env, extra }) |pairs| {
        for (pairs) |kv| {
            if (!common.env.validName(kv[0])) return error.BadEnv;
            try field(a, &out, "E");
            try field(a, &out, kv[0]);
            try field(a, &out, kv[1]);
        }
    }
    try field(a, &out, "C");
    try field(a, &out, cwd);
    for (command) |arg| {
        try field(a, &out, "A");
        try field(a, &out, arg);
    }
    return out.toOwnedSlice(a);
}

fn nextField(text: []const u8, at: *usize) ?[]const u8 {
    if (at.* >= text.len) return null;
    const end = std.mem.indexOfScalarPos(u8, text, at.*, 0) orelse return null;
    const got = text[at.*..end];
    at.* = end + 1;
    return got;
}

/// Decode a job document written by encodeJob.
pub fn decodeJob(a: Allocator, text: []const u8) error{ BadJob, OutOfMemory }!JobDoc {
    var at: usize = 0;
    const magic = nextField(text, &at) orelse return error.BadJob;
    if (!std.mem.eql(u8, magic, job_magic)) return error.BadJob;
    var env: std.ArrayList([2][]const u8) = .empty;
    var command: std.ArrayList([]const u8) = .empty;
    errdefer env.deinit(a);
    errdefer command.deinit(a);
    var cwd: ?[]const u8 = null;
    while (at < text.len) {
        const tag = nextField(text, &at) orelse return error.BadJob;
        if (std.mem.eql(u8, tag, "E")) {
            const name = nextField(text, &at) orelse return error.BadJob;
            const value = nextField(text, &at) orelse return error.BadJob;
            if (!common.env.validName(name)) return error.BadJob;
            try env.append(a, .{ name, value });
        } else if (std.mem.eql(u8, tag, "C")) {
            if (cwd != null) return error.BadJob;
            cwd = nextField(text, &at) orelse return error.BadJob;
        } else if (std.mem.eql(u8, tag, "A")) {
            try command.append(a, nextField(text, &at) orelse return error.BadJob);
        } else return error.BadJob;
    }
    const cwd_text = cwd orelse return error.BadJob;
    const owned_env = try env.toOwnedSlice(a);
    errdefer a.free(owned_env);
    const owned_command = try command.toOwnedSlice(a);
    return .{
        .env = owned_env,
        .cwd = cwd_text,
        .command = owned_command,
    };
}

fn say(comptime fmt: []const u8, args: anytype) void {
    cli.err("eb-local: vm-run: " ++ fmt ++ "\n", args);
}

fn readFile(a: Allocator, path: []const u8, limit: usize) ?[]u8 {
    const fd = sys.openat(fsx.cwd, path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch return null;
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch return null;
    if (!st.isReg()) return null;
    return fsx.readAll(a, fd, limit) catch null;
}

fn writeAt(a: Allocator, dir: []const u8, name: []const u8, bytes: []const u8) void {
    const path = launcher.fmt(a, "{s}/{s}", .{ dir, name });
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, 0o644) catch return;
    defer sys.close(fd);
    sys.writeAll(fd, bytes) catch {};
}

fn refuse(a: Allocator, e: Env, reason: []const u8) u8 {
    const dir = e.get("EBVM_DIR") orelse ".";
    const line = launcher.fmt(a, "{s}\n", .{reason});
    writeAt(a, dir, "refused", line);
    say("refused: {s}", .{reason});
    return status_unverified;
}

fn trimNl(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and (text[end - 1] == '\n' or text[end - 1] == '\r')) end -= 1;
    return text[0..end];
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return trimNl(text[0..end]);
}

/// The value of the first /proc/cpuinfo line whose key is `key`, or empty when no line matches.
pub fn cpuField(text: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var rest = line[key.len..];
        while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
        if (rest.len == 0 or rest[0] != ':') continue;
        rest = rest[1..];
        while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
        return trimNl(rest);
    }
    return "";
}

/// Whether `v` is four digits, `.`, and two digits.
pub fn versionShape(v: []const u8) bool {
    if (v.len != 7 or v[4] != '.') return false;
    for (v, 0..) |c, i| {
        if (i == 4) continue;
        if (c < '0' or c > '9') return false;
    }
    return true;
}

fn beforeColon(text: []const u8) []const u8 {
    const line = firstLine(text);
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return line;
    return line[0..colon];
}

/// The first `-march=` value of `gcc -Q --help=target`, or empty when that value is absent.
pub fn marchOf(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = raw;
        while (line.len > 0 and (line[0] == ' ' or line[0] == '\t')) line = line[1..];
        if (!std.mem.startsWith(u8, line, "-march=")) continue;
        var rest = line["-march=".len..];
        while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
        return trimNl(rest);
    }
    return "";
}

/// The first `-mcpu=` value of `gcc -mcpu=native -###`, without its feature suffix, or empty when that value is absent.
pub fn mcpuOf(text: []const u8) []const u8 {
    const key = "-mcpu=";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, key)) |at| {
        var rest = text[at + key.len ..];
        var n: usize = 0;
        while (n < rest.len) : (n += 1) {
            const c = rest[n];
            if (c == ' ' or c == '"' or c == '\'' or c == '\n' or c == '\t') break;
        }
        rest = rest[0..n];
        if (rest.len == 0) {
            from = at + key.len;
            continue;
        }
        if (std.mem.indexOfScalar(u8, rest, '+')) |plus| rest = rest[0..plus];
        return rest;
    }
    return "";
}

/// Whether `want` is one whitespace-separated word of `list`.
pub fn listed(list: []const u8, want: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, list, " \t\n");
    while (words.next()) |w| if (std.mem.eql(u8, w, want)) return true;
    return false;
}

fn exists(path: []const u8) bool {
    _ = fsx.statAt(fsx.cwd, path, true) catch return false;
    return true;
}

/// QEMU user mode shows the target's /proc/cpuinfo only to an emulated program, so a program on the job PATH reads it.
fn cpuView(a: Allocator, e: Env) []const u8 {
    if (launcher.runCaptured(a, e, &.{ "cat", "/proc/cpuinfo" })) |r| {
        if (r.stdout.len > 0) return r.stdout;
    }
    return readFile(a, "/proc/cpuinfo", 1 << 20) orelse "";
}

fn moduleLoad(a: Allocator, e: Env, lmod_cmd: []const u8, name: []const u8) void {
    if (launcher.lmodOp(a, e, lmod_cmd, "load", &.{name})) |res| res.deinit(a);
}

/// Check that every detector names the target.
/// Returns 0 when the guest may run COMMAND, and `status_unverified` when one does not.
pub fn verify(a: Allocator, e: Env) u8 {
    if (!exists("/dev/fd/0")) return refuse(a, e, "/dev/fd is missing, so EESSI archdetect would fall back to generic");
    const arch = e.get("EBVM_ARCH") orelse "";
    const target = e.get("EBVM_TARGET") orelse "";
    const want_vendor = e.get("EBVM_VENDOR") orelse "";
    const cpuinfo = cpuView(a, e);
    var vendor: []const u8 = "";
    if (std.mem.eql(u8, arch, "x86_64")) {
        vendor = cpuField(cpuinfo, "vendor_id");
    } else if (std.mem.eql(u8, arch, "aarch64")) {
        vendor = cpuField(cpuinfo, "CPU implementer");
    }
    if (!std.mem.eql(u8, vendor, want_vendor)) {
        return refuse(a, e, launcher.fmt(a, "the CPU vendor reads '{s}', {s} needs '{s}'", .{ vendor, target, want_vendor }));
    }
    e.unset("EESSI_SOFTWARE_SUBDIR_OVERRIDE");
    e.unset("EESSI_SOFTWARE_SUBDIR");
    e.unset("EESSI_PREFIX");
    e.unset("EESSI_VERSION_OVERRIDE");
    const version = e.get("EBVM_EESSI_VERSION") orelse "";
    if (!versionShape(version)) return refuse(a, e, "EBVM_EESSI_VERSION must look like 2026.06");
    const init = launcher.fmt(a, "/cvmfs/software.eessi.io/versions/{s}/init/bash", .{version});
    if (!launcher.isReadable(init)) {
        return refuse(a, e, launcher.fmt(a, "EESSI {s} is not readable at {s}", .{ version, init }));
    }
    const lmod_init = launcher.fmt(a, "/cvmfs/software.eessi.io/versions/{s}/init/lmod/bash", .{version});
    const lmod_cmd = launcher.applyEessiInit(a, e, lmod_init, true);
    const loaded = e.get("EESSI_SOFTWARE_SUBDIR") orelse "";
    if (loaded.len == 0) {
        return refuse(a, e, launcher.fmt(a, "EESSI {s} did not load", .{version}));
    }
    const prefix = e.get("EESSI_PREFIX") orelse "";
    const archdetect_path = launcher.fmt(a, "{s}/init/eessi_archdetect.sh", .{prefix});
    var archdetect: []const u8 = "";
    if (launcher.runExternal(a, e, archdetect_path, "cpupath")) |r| {
        archdetect = beforeColon(r.stdout);
    }
    if (!std.mem.eql(u8, archdetect, target)) {
        return refuse(a, e, launcher.fmt(a, "EESSI archdetect names '{s}', not {s}", .{ archdetect, target }));
    }
    const selected = e.get("EESSI_SOFTWARE_SUBDIR") orelse "";
    if (!std.mem.eql(u8, selected, target)) {
        return refuse(a, e, launcher.fmt(a, "EESSI selected '{s}', not {s}", .{ selected, target }));
    }
    var gcc_bin = e.get("EBVM_GCC_BIN") orelse "";
    if (gcc_bin.len == 0) {
        if (lmod_cmd) |l| moduleLoad(a, e, l, "GCCcore");
        e.set("EBVM_GCC_BIN", "gcc");
        gcc_bin = "gcc";
    }
    const tmp_root = launcher.nonempty(e.get("TMPDIR")) orelse "/tmp";
    const tmp = fsx.mkdtemp(a, tmp_root, "ebvm-probe-") catch return refuse(a, e, "no temporary directory for the compiler probe");
    defer fsx.deleteTree(a, fsx.cwd, tmp) catch {};
    var march: []const u8 = "";
    if (std.mem.eql(u8, arch, "x86_64")) {
        if (launcher.runCaptured(a, e, &.{ gcc_bin, "-march=native", "-Q", "--help=target" })) |r| {
            march = marchOf(r.stdout);
        }
    } else if (std.mem.eql(u8, arch, "aarch64")) {
        const src = launcher.fmt(a, "{s}/x.c", .{tmp});
        const obj = launcher.fmt(a, "{s}/x.o", .{tmp});
        writeAt(a, tmp, "x.c", "int main(void){return 0;}\n");
        if (launcher.runCaptured(a, e, &.{ gcc_bin, "-mcpu=native", "-###", "-c", src, "-o", obj })) |r| {
            march = mcpuOf(r.stdout);
            if (march.len == 0) march = mcpuOf(r.stderr);
        }
    }
    const gcc_list = e.get("EBVM_GCC") orelse "";
    if (std.mem.indexOfAny(u8, gcc_list, "*?[") != null) return refuse(a, e, "EBVM_GCC must be a list of march names");
    if (march.len == 0) {
        return refuse(a, e, launcher.fmt(a, "gcc native reads nothing, {s} needs one of: {s}", .{ target, gcc_list }));
    }
    if (!listed(gcc_list, march)) {
        const compiler = launcher.which(a, e, gcc_bin) orelse "none";
        return refuse(a, e, launcher.fmt(a, "gcc native reads '{s}' (compiler: {s}), {s} needs one of: {s}", .{ march, compiler, target, gcc_list }));
    }
    if (lmod_cmd) |l| moduleLoad(a, e, l, "EasyBuild");
    var spec: []const u8 = "";
    if (launcher.runCaptured(a, e, &.{ "python3", "-c", "import archspec.cpu as c; print(c.host().name)" })) |r| {
        spec = trimNl(r.stdout);
    }
    if (spec.len == 0) return refuse(a, e, "archspec is not importable after loading EasyBuild");
    const want_spec = e.get("EBVM_ARCHSPEC") orelse "";
    if (!std.mem.eql(u8, spec, want_spec)) {
        const allow = e.get("EBVM_ALLOW_ARCHSPEC") orelse "";
        if (std.mem.eql(u8, allow, "1")) {
            say("warning: archspec reads '{s}', {s} needs '{s}'; accepted by --allow-archspec-mismatch", .{ spec, target, want_spec });
        } else {
            return refuse(a, e, launcher.fmt(a, "archspec reads '{s}', {s} needs '{s}'", .{ spec, target, want_spec }));
        }
    }
    const msg = launcher.fmt(a, "vendor={s} archdetect={s} archspec={s} gcc={s}", .{ vendor, archdetect, spec, march });
    const dir = e.get("EBVM_DIR") orelse ".";
    writeAt(a, dir, "verified", launcher.fmt(a, "{s}\n", .{msg}));
    say("{s} presented: {s}", .{ target, msg });
    return 0;
}

fn execCommand(a: Allocator, e: Env, command: []const []const u8) u8 {
    if (command.len == 0) {
        say("the guest job names no command", .{});
        return 127;
    }
    const exe = launcher.which(a, e, command[0]) orelse {
        say("{s}: command not found", .{command[0]});
        return 127;
    };
    const zexe = a.dupeSentinel(u8, exe, 0) catch return 125;
    const zargv = a.allocSentinel(?[*:0]const u8, command.len, null) catch return 125;
    for (command, 0..) |arg, i| zargv[i] = (a.dupeSentinel(u8, arg, 0) catch return 125).ptr;
    const rc = linux.execve(zexe.ptr, zargv.ptr, e.envp());
    say("cannot run {s} ({s})", .{ exe, sys.describeErrno(linux.errno(rc)) });
    return 127;
}

/// `eb-local __vm-guest JOB`: apply the job document, verify the CPU view, and exec COMMAND with `PWD` naming the working directory.
pub fn run(a: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    if (args.len != 1) {
        say("__vm-guest takes JOB", .{});
        return 125;
    }
    const text = readFile(a, args[0], 16 << 20) orelse {
        say("cannot read the guest job", .{});
        return 125;
    };
    const job = decodeJob(a, text) catch {
        say("the guest job is not a job document", .{});
        return 125;
    };
    var builder = launcher.builderFrom(a, env);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    for (job.env) |kv| e.set(kv[0], kv[1]);
    var command_builder = launcher.builderFrom(a, env);
    defer command_builder.deinit();
    const command_env: Env = .{ .b = &command_builder };
    for (job.env) |kv| command_env.set(kv[0], kv[1]);
    const zcwd = a.dupeSentinel(u8, job.cwd, 0) catch return 125;
    if (linux.errno(linux.chdir(zcwd.ptr)) != .SUCCESS) {
        say("cannot enter the working directory", .{});
        return 127;
    }
    command_env.set("PWD", job.cwd);
    const checked = verify(a, e);
    if (checked != 0) return checked;
    return execCommand(a, command_env, job.command);
}

const testing = std.testing;

test "the job document keeps every word and the command argv" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try encodeJob(a, &.{ .{ "FOO", "a b$c" }, .{ "EBVM_VENDOR", "fake" } }, &.{.{ "EBVM_VENDOR", "AuthenticAMD" }}, "/home/u/it's", &.{ "bash", "-c", "a;b" });
    try testing.expect(std.mem.indexOf(u8, doc, "#!/bin/bash") == null);
    const job = try decodeJob(a, doc);
    try testing.expectEqual(@as(usize, 3), job.env.len);
    try testing.expectEqualStrings("FOO", job.env[0][0]);
    try testing.expectEqualStrings("a b$c", job.env[0][1]);
    try testing.expectEqualStrings("fake", job.env[1][1]);
    try testing.expectEqualStrings("EBVM_VENDOR", job.env[2][0]);
    try testing.expectEqualStrings("AuthenticAMD", job.env[2][1]);
    try testing.expectEqualStrings("/home/u/it's", job.cwd);
    try testing.expectEqual(@as(usize, 3), job.command.len);
    try testing.expectEqualStrings("bash", job.command[0]);
    try testing.expectEqualStrings("-c", job.command[1]);
    try testing.expectEqualStrings("a;b", job.command[2]);
}

test "a vendor that is not the CPU view is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = fsx.mkdtemp(a, "/tmp", "ebvm-refuse-") catch return error.SkipZigTest;
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    var map: std.process.Environ.Map = .init(a);
    try map.put("EBVM_DIR", dir);
    try map.put("EBVM_ARCH", "x86_64");
    try map.put("EBVM_TARGET", "x86_64/amd/zen4");
    try map.put("EBVM_VENDOR", "not-a-vendor");
    var builder = launcher.builderFrom(a, &map);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    try testing.expectEqual(status_unverified, verify(a, e));
    const refused = readFile(a, launcher.fmt(a, "{s}/refused", .{dir}), 4096) orelse return error.MissingRefusal;
    try testing.expect(std.mem.indexOf(u8, refused, "not-a-vendor") != null);

    const marker = launcher.fmt(a, "{s}/cmd-ran", .{dir});
    const cmd = launcher.fmt(a, "printf cmd > {s}", .{marker});
    const doc = try encodeJob(a, &.{
        .{ "EBVM_DIR", dir },
        .{ "EBVM_ARCH", "x86_64" },
        .{ "EBVM_TARGET", "x86_64/amd/zen4" },
        .{ "EBVM_VENDOR", "not-a-vendor" },
    }, &.{}, dir, &.{ "/bin/sh", "-c", cmd });
    const job_path = launcher.fmt(a, "{s}/job", .{dir});
    const fd = try sys.openat(fsx.cwd, job_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, 0o600);
    try sys.writeAll(fd, doc);
    sys.close(fd);
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        var env: std.process.Environ.Map = .init(a);
        linux.exit_group(run(a, &env, &.{job_path}));
    }
    var raw: i32 = 0;
    const pid: linux.pid_t = @intCast(rc);
    while (true) {
        const w = linux.wait4(pid, &raw, 0, null);
        switch (linux.errno(w)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    const code: u8 = if (linux.W.IFEXITED(@bitCast(raw))) linux.W.EXITSTATUS(@bitCast(raw)) else 255;
    try testing.expectEqual(status_unverified, code);
    try testing.expect(readFile(a, marker, 32) == null);
}

test "a job document rejects a shell script, a missing directory and a second directory" {
    const a = testing.allocator;
    try testing.expectError(error.BadJob, decodeJob(a, "#!/bin/bash\nexec \"$@\"\n"));
    try testing.expectError(error.BadJob, decodeJob(a, "EBVMJOB1\x00A\x00true\x00"));
    try testing.expectError(error.BadJob, decodeJob(a, "EBVMJOB1\x00C\x00/tmp\x00C\x00/var\x00"));
    try testing.expectError(error.BadEnv, encodeJob(a, &.{.{ "FOO", "a\x00b" }}, &.{}, "/tmp", &.{"true"}));
    const messy = try encodeJob(a, &.{.{ "FOO", "a\nb'$(x)" }}, &.{}, "/tmp", &.{ "bash", "-c", "printf %s \"$HOME\"" });
    defer a.free(messy);
    const job = try decodeJob(a, messy);
    defer a.free(job.env);
    defer a.free(job.command);
    try testing.expectEqualStrings("a\nb'$(x)", job.env[0][1]);
    try testing.expectEqualStrings("printf %s \"$HOME\"", job.command[2]);
}

test "a job document rejects a bad record" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.BadEnv, encodeJob(a, &.{.{ "A=B", "x" }}, &.{}, "/", &.{"true"}));
    try testing.expectError(error.BadJob, decodeJob(a, "nope\x00"));
    const doc = try encodeJob(a, &.{.{ "FOO", "1" }}, &.{}, "/work", &.{ "bash", "-c", "true" });
    const second = try std.mem.concat(a, u8, &.{ doc, "C\x00/other\x00" });
    try testing.expectError(error.BadJob, decodeJob(a, second));
    try testing.expectError(error.BadJob, decodeJob(a, "EBVMJOB1\x00E\x00BAD NAME\x001\x00C\x00/\x00A\x00true\x00"));
    const job = try decodeJob(a, doc);
    try testing.expectEqualStrings("bash", job.command[0]);
    try testing.expectEqualStrings("-c", job.command[1]);
    try testing.expectEqualStrings("true", job.command[2]);
}

test "a literal NUL job document is the guest record" {
    const literal = "EBVMJOB1\x00E\x00FOO\x00a b$c\x00C\x00/home/u/it's\x00A\x00bash\x00A\x00-c\x00A\x00a;b\x00";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const job = try decodeJob(a, literal);
    try testing.expect(std.mem.indexOf(u8, literal, "#!/bin/bash") == null);
    try testing.expectEqual(@as(usize, 1), job.env.len);
    try testing.expectEqualStrings("FOO", job.env[0][0]);
    try testing.expectEqualStrings("a b$c", job.env[0][1]);
    try testing.expectEqualStrings("/home/u/it's", job.cwd);
    try testing.expectEqual(@as(usize, 3), job.command.len);
    try testing.expectEqualStrings("bash", job.command[0]);
    try testing.expectEqualStrings("-c", job.command[1]);
    try testing.expectEqualStrings("a;b", job.command[2]);
    const encoded = try encodeJob(a, &.{.{ "FOO", "a b$c" }}, &.{}, "/home/u/it's", &.{ "bash", "-c", "a;b" });
    try testing.expectEqualSlices(u8, literal, encoded);
    try testing.expectError(error.BadJob, decodeJob(a, "EBVMJOB1\x00C\x00/a\x00C\x00/b\x00"));
    try testing.expectError(error.BadJob, decodeJob(a, "EBVMJOB1\x00E\x00ONLY"));
}

test "the guest refuses a missing directory and a missing job" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "ebvm-guest-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const missing = try encodeJob(a, &.{}, &.{}, "/no/such/ebvm-dir", &.{"true"});
    const path = try std.fs.path.join(a, &.{ root, "job" });
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, 0o600);
    defer sys.close(fd);
    try sys.writeAll(fd, missing);
    try testing.expectEqual(@as(u8, 127), run(a, &env, &.{path}));
    try testing.expectEqual(@as(u8, 125), run(a, &env, &.{try std.fs.path.join(a, &.{ root, "absent" })}));
    try testing.expectEqual(@as(u8, 125), run(a, &env, &.{}));
}

test "a shell command runs with the argv the job recorded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: std.process.Environ.Map = .init(a);
    try map.put("PATH", "/usr/bin:/bin");
    var builder = launcher.builderFrom(a, &map);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return error.ForkFailed;
    }
    if (rc == 0) {
        _ = linux.close(fds[0]);
        _ = linux.dup2(fds[1], 1);
        _ = linux.close(fds[1]);
        linux.exit_group(execCommand(a, e, &.{ "bash", "-c", "printf guest-shell" }));
    }
    _ = linux.close(fds[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var buf: [64]u8 = undefined;
    while (true) {
        const n = linux.read(fds[0], &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                try out.appendSlice(testing.allocator, buf[0..n]);
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
    _ = linux.close(fds[0]);
    var raw: i32 = 0;
    const pid: linux.pid_t = @intCast(rc);
    while (true) {
        const w = linux.wait4(pid, &raw, 0, null);
        switch (linux.errno(w)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    const code: u8 = if (linux.W.IFEXITED(@bitCast(raw))) linux.W.EXITSTATUS(@bitCast(raw)) else 255;
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("guest-shell", out.items);
}

test "cpuField reads vendor_id and CPU implementer" {
    try testing.expectEqualStrings("AuthenticAMD", cpuField("processor\t: 0\nvendor_id\t: AuthenticAMD\n", "vendor_id"));
    try testing.expectEqualStrings("0x41", cpuField("CPU implementer\t: 0x41\n", "CPU implementer"));
    try testing.expect(versionShape("2026.06"));
    try testing.expect(!versionShape("2026.6"));
    try testing.expectEqualStrings("znver4", marchOf("  -march=\t\t\tznver4\n"));
    try testing.expectEqualStrings("neoverse-n1", mcpuOf("\"-mcpu=neoverse-n1+sve\""));
    try testing.expect(listed("znver3 znver4", "znver4"));
    try testing.expect(listed("znver3\nznver4", "znver4"));
    try testing.expect(!listed("znver2 znver3", "znver4"));
}
