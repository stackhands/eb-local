//! Independent checks for `eb-local __vm-guest`.
//! The job bytes are written as NUL records here, not by `encodeJob`.
//! A recorder is bind-mounted on `/bin/bash` and `/usr/bin/bash`, so an absolute Bash exec is visible.
//! `eessi_archdetect.sh` stays an external Bash file.
//! Its interpreter is the only Bash start the guest setup may cause.
//! The parent writes `uid_map`, so the same code works where the kernel refuses that write from inside the new user namespace.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");

const harness = @import("harness.zig");

const io = std.testing.io;
const Fixture = harness.Fixture;

const guest_target = "x86_64/intel/guest";
const guest_march = "guestmarch";
const guest_spec = "guestcpu";
const guest_version = "2026.06";

const Mount = struct {
    src: []const u8,
    dst: []const u8,
};

const Cpu = struct {
    arch: []const u8,
    vendor: []const u8,
};

fn readAll(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = try zpath(&buf, path);
    const fd = linux.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return error.Open;
    defer _ = linux.close(@intCast(fd));
    var body: std.ArrayList(u8) = .empty;
    var tmp: [4096]u8 = undefined;
    while (body.items.len < (4 << 20)) {
        const n = linux.read(@intCast(fd), &tmp, tmp.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                try body.appendSlice(a, tmp[0..n]);
            },
            .INTR => continue,
            else => return error.Read,
        }
    }
    return body.items;
}

fn exists(path: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, buf[0..path.len :0].ptr, linux.F_OK, 0)) == .SUCCESS;
}

fn fileId(path: []const u8) !u64 {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    if (path.len + 1 > buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var x: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, buf[0..path.len :0].ptr, linux.AT.SYMLINK_NOFOLLOW, .{ .INO = true }, &x);
    if (linux.errno(rc) != .SUCCESS) return error.Stat;
    return x.ino;
}

fn hostCpu(a: std.mem.Allocator) !Cpu {
    var u: linux.utsname = undefined;
    if (linux.errno(linux.uname(&u)) != .SUCCESS) return error.Uname;
    const arch_raw = std.mem.sliceTo(&u.machine, 0);
    const arch = try a.dupe(u8, arch_raw);
    const key = if (std.mem.eql(u8, arch, "aarch64")) "CPU implementer" else "vendor_id";
    const text = try readAll(a, "/proc/cpuinfo");
    const vendor = cpuValue(text, key);
    if (vendor.len == 0) return error.Vendor;
    return .{ .arch = arch, .vendor = try a.dupe(u8, vendor) };
}

fn cpuValue(text: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var rest = line[key.len..];
        while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
        if (rest.len == 0 or rest[0] != ':') continue;
        rest = rest[1..];
        while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
        var end = rest.len;
        while (end > 0 and (rest[end - 1] == '\r' or rest[end - 1] == ' ' or rest[end - 1] == '\t')) end -= 1;
        return rest[0..end];
    }
    return "";
}

fn addField(a: std.mem.Allocator, buf: *std.ArrayList(u8), text: []const u8) !void {
    try buf.appendSlice(a, text);
    try buf.append(a, 0);
}

fn jobDocument(a: std.mem.Allocator, env: []const [2][]const u8, cwd: []const u8, command: []const []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try addField(a, &buf, "EBVMJOB1");
    for (env) |kv| {
        try addField(a, &buf, "E");
        try addField(a, &buf, kv[0]);
        try addField(a, &buf, kv[1]);
    }
    try addField(a, &buf, "C");
    try addField(a, &buf, cwd);
    for (command) |arg| {
        try addField(a, &buf, "A");
        try addField(a, &buf, arg);
    }
    return buf.toOwnedSlice(a);
}

fn linkDouble(fx: *Fixture, dir: []const u8, name: []const u8) !void {
    const link = try std.fs.path.join(fx.a, &.{ dir, name });
    std.Io.Dir.cwd().deleteFile(io, link) catch {};
    try std.Io.Dir.cwd().symLink(io, try harness.absolutePath(fx.a, build_options.vm_guest_double), link, .{});
}

fn prepareBin(fx: *Fixture) !void {
    const bin = try fx.path(&.{"guest-bin"});
    try std.Io.Dir.cwd().createDirPath(io, bin);
    try linkDouble(fx, bin, "python3");
    try linkDouble(fx, bin, "gcc");
    try linkDouble(fx, bin, "marker");
    const work = try fx.path(&.{"work"});
    try std.Io.Dir.cwd().createDirPath(io, work);
    const bash = try readAll(fx.a, "/bin/bash");
    const real = try fx.path(&.{"real-bash"});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = real, .data = bash });
    try harness.chmodPath(real, 0o755);
}

fn prepareCvmfs(fx: *Fixture, machine: []const u8) ![]u8 {
    const tree = try fx.path(&.{"cvmfs"});
    const base = try std.fs.path.join(fx.a, &.{ tree, "software.eessi.io", "versions", guest_version });
    const init = try std.fs.path.join(fx.a, &.{ base, "init" });
    try std.Io.Dir.cwd().createDirPath(io, init);
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ init, "lmod" }));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(fx.a, &.{ init, "bash" }), .data = "# eessi\n" });
    const script = try std.fs.path.join(fx.a, &.{ init, "eessi_archdetect.sh" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = script,
        .data = "#!/bin/bash\nprintf '" ++ guest_target ++ ":\\n'\n",
    });
    try harness.chmodPath(script, 0o755);
    const lmod_dir = try std.fs.path.join(fx.a, &.{ base, "compat", "linux", machine, "usr", "share", "Lmod", "libexec" });
    try std.Io.Dir.cwd().createDirPath(io, lmod_dir);
    try linkDouble(fx, lmod_dir, "lmod");
    return tree;
}

fn clearFile(path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

fn runGuest(fx: *Fixture, args: []const []const u8) !harness.Run {
    var env: std.process.Environ.Map = .init(fx.a);
    const bin = try fx.path(&.{"guest-bin"});
    try env.put("PATH", try std.fmt.allocPrint(fx.a, "{s}:/usr/bin:/bin", .{bin}));
    try env.put("HOME", fx.root);
    try env.put("TMPDIR", fx.job);
    try env.put("USER", "guest");
    try env.put("EB_LOCAL_BASH_LOG", try fx.path(&.{"bash-log"}));
    try env.put("EB_LOCAL_REAL_BASH", try fx.path(&.{"real-bash"}));
    try env.put("EB_LOCAL_MARKER", try fx.path(&.{"marker-out"}));
    try env.put("EB_LOCAL_SHELL_OUT", try fx.path(&.{"shell-out"}));
    const exe = try harness.absolutePath(fx.a, build_options.suite_exe);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(fx.a, exe);
    try argv.appendSlice(fx.a, args);
    const ran = try std.process.run(fx.a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = try fx.path(&.{"work"}) },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stdout = ran.stdout, .stderr = ran.stderr };
}

fn writeJob(fx: *Fixture, name: []const u8, bytes: []const u8) ![]u8 {
    const path = try fx.path(&.{name});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    return path;
}

fn bashLog(fx: *Fixture) ![]const u8 {
    const path = try fx.path(&.{"bash-log"});
    if (!exists(path)) return "";
    return readAll(fx.a, path);
}

fn assertNoBash(fx: *Fixture) !void {
    const log = try bashLog(fx);
    if (log.len != 0) {
        std.debug.print("bash log:\n{s}\n", .{log});
        return error.TestExpectedEqual;
    }
}

fn assertArchdetectOnly(fx: *Fixture) !void {
    const log = try bashLog(fx);
    var saw = false;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, "eessi_archdetect.sh") == null) {
            std.debug.print("unexpected bash: {s}\n", .{line});
            return error.TestExpectedEqual;
        }
        saw = true;
    }
    if (!saw) return error.TestExpectedEqual;
}

fn assertShellCommand(fx: *Fixture, command: []const []const u8) !void {
    const log = try bashLog(fx);
    var saw_arch = false;
    var saw_cmd = false;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, "eessi_archdetect.sh") != null) {
            saw_arch = true;
            continue;
        }
        if (try sameArgv(fx.a, line, command)) {
            saw_cmd = true;
            continue;
        }
        std.debug.print("unexpected bash: {s}\n", .{line});
        return error.TestExpectedEqual;
    }
    if (!saw_arch or !saw_cmd) {
        std.debug.print("bash log:\n{s}\n", .{log});
        return error.TestExpectedEqual;
    }
}

fn sameArgv(a: std.mem.Allocator, line: []const u8, command: []const []const u8) !bool {
    var got: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, line, 0x1f);
    while (it.next()) |part| try got.append(a, part);
    if (got.items.len != command.len) return false;
    for (got.items, command) |g, c| if (!std.mem.eql(u8, g, c)) return false;
    return true;
}

fn verifiedPairs(a: std.mem.Allocator, cpu: Cpu, dir: []const u8, gcc: []const u8) ![]const [2][]const u8 {
    const arch = cpu.arch;
    const vendor = cpu.vendor;
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(a, &.{
        .{ "EBVM_ARCH", arch },
        .{ "EBVM_TARGET", guest_target },
        .{ "EBVM_VENDOR", vendor },
        .{ "EBVM_ARCHSPEC", guest_spec },
        .{ "EBVM_GCC", guest_march },
        .{ "EBVM_EESSI_VERSION", guest_version },
        .{ "EBVM_ALLOW_ARCHSPEC", "0" },
        .{ "EBVM_GCC_BIN", gcc },
        .{ "EBVM_DIR", dir },
    });
    return pairs.items;
}

fn refusalBody(fx: *Fixture) !void {
    clearFile(try fx.path(&.{"bash-log"}));
    clearFile(try fx.path(&.{"marker-out"}));
    const missing = try runGuest(fx, &.{"__vm-guest"});
    try harness.expectExit(missing, 125);
    try harness.expectIn(missing, missing.stderr, "__vm-guest takes JOB");
    try assertNoBash(fx);

    clearFile(try fx.path(&.{"bash-log"}));
    const bad = try writeJob(fx, "bad.job", "not-a-job\x00");
    const broken = try runGuest(fx, &.{ "__vm-guest", bad });
    try harness.expectExit(broken, 125);
    try harness.expectIn(broken, broken.stderr, "the guest job is not a job document");
    try assertNoBash(fx);
    try std.testing.expect(!exists(try fx.path(&.{"marker-out"})));

    clearFile(try fx.path(&.{"bash-log"}));
    const cpu = try hostCpu(fx.a);
    const work = try fx.path(&.{"work"});
    const marker = try fx.path(&.{ "guest-bin", "marker" });
    const pairs = [_][2][]const u8{
        .{ "EBVM_ARCH", cpu.arch },
        .{ "EBVM_TARGET", guest_target },
        .{ "EBVM_VENDOR", "NotAVendor" },
        .{ "EBVM_DIR", work },
    };
    const bytes = try jobDocument(fx.a, &pairs, work, &.{ marker, "a;b" });
    try std.testing.expect(std.mem.indexOf(u8, bytes, "#!/bin/bash") == null);
    const path = try writeJob(fx, "vendor.job", bytes);
    const refused = try runGuest(fx, &.{ "__vm-guest", path });
    try harness.expectExit(refused, 126);
    const reason = try std.fmt.allocPrint(fx.a, "the CPU vendor reads '{s}', {s} needs 'NotAVendor'", .{ cpu.vendor, guest_target });
    try harness.expectIn(refused, refused.stderr, reason);
    const refused_text = try readAll(fx.a, try std.fs.path.join(fx.a, &.{ work, "refused" }));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(fx.a, "{s}\n", .{reason}), refused_text);
    try std.testing.expect(!exists(try fx.path(&.{"marker-out"})));
    try assertNoBash(fx);
}

fn verifiedBody(fx: *Fixture, command: []const []const u8, shell: bool) !void {
    clearFile(try fx.path(&.{"bash-log"}));
    clearFile(try fx.path(&.{"marker-out"}));
    clearFile(try fx.path(&.{"shell-out"}));
    const cpu = try hostCpu(fx.a);
    const work = try fx.path(&.{"work"});
    const gcc = try fx.path(&.{ "guest-bin", "gcc" });
    const pairs = try verifiedPairs(fx.a, cpu, work, gcc);
    const bytes = try jobDocument(fx.a, pairs, work, command);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "#!/bin/bash") == null);
    const path = try writeJob(fx, "run.job", bytes);
    const ran = try runGuest(fx, &.{ "__vm-guest", path });
    try harness.expectExit(ran, 0);
    const verified = try readAll(fx.a, try std.fs.path.join(fx.a, &.{ work, "verified" }));
    const want = try std.fmt.allocPrint(fx.a, "vendor={s} archdetect={s} archspec={s} gcc={s}\n", .{ cpu.vendor, guest_target, guest_spec, guest_march });
    try std.testing.expectEqualStrings(want, verified);
    try harness.expectIn(ran, ran.stderr, try std.fmt.allocPrint(fx.a, "{s} presented:", .{guest_target}));
    if (shell) {
        try assertShellCommand(fx, command);
        const out = try readAll(fx.a, try fx.path(&.{"shell-out"}));
        try std.testing.expectEqualStrings("a;b c", out);
    } else {
        try assertArchdetectOnly(fx);
        const marked = try readAll(fx.a, try fx.path(&.{"marker-out"}));
        var expect: std.ArrayList(u8) = .empty;
        for (command, 0..) |arg, i| {
            if (i != 0) try expect.append(fx.a, 0x1f);
            try expect.appendSlice(fx.a, arg);
        }
        try expect.append(fx.a, '\n');
        try std.testing.expectEqualSlices(u8, expect.items, marked);
    }
}

fn programBody(fx: *Fixture) !void {
    const marker = try fx.path(&.{ "guest-bin", "marker" });
    try verifiedBody(fx, &.{ marker, "a b$c", "a;b" }, false);
}

fn shellBody(fx: *Fixture) !void {
    const script = "printf %s \"$1\" > \"$EB_LOCAL_SHELL_OUT\"";
    try verifiedBody(fx, &.{ "bash", "-c", script, "_", "a;b c" }, true);
}

fn envBody(fx: *Fixture) !void {
    clearFile(try fx.path(&.{"bash-log"}));
    clearFile(try fx.path(&.{"marker-out"}));
    clearFile(try fx.path(&.{"shell-out"}));
    const cpu = try hostCpu(fx.a);
    const work = try fx.path(&.{"work"});
    const bin = try fx.path(&.{"guest-bin"});
    const forwarded_path = try std.fmt.allocPrint(fx.a, "{s}:/usr/bin:/bin:/forwarded-guest-path", .{bin});
    const forwarded_subdir = "forwarded/subdir";
    const base = try verifiedPairs(fx.a, cpu, work, "");
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, &.{
        .{ "PATH", forwarded_path },
        .{ "EESSI_SOFTWARE_SUBDIR", forwarded_subdir },
    });
    try pairs.appendSlice(fx.a, base);
    const script = "printf '%s\\n%s\\n%s' \"$PATH\" \"$EESSI_SOFTWARE_SUBDIR\" \"$EBVM_GCC_BIN\" > \"$EB_LOCAL_SHELL_OUT\"";
    const command = [_][]const u8{ "bash", "-c", script };
    const bytes = try jobDocument(fx.a, pairs.items, work, &command);
    const path = try writeJob(fx, "env.job", bytes);
    const ran = try runGuest(fx, &.{ "__vm-guest", path });
    try harness.expectExit(ran, 0);
    const verified = try readAll(fx.a, try std.fs.path.join(fx.a, &.{ work, "verified" }));
    const want_verified = try std.fmt.allocPrint(fx.a, "vendor={s} archdetect={s} archspec={s} gcc={s}\n", .{ cpu.vendor, guest_target, guest_spec, guest_march });
    try std.testing.expectEqualStrings(want_verified, verified);
    try assertShellCommand(fx, &command);
    const out = try readAll(fx.a, try fx.path(&.{"shell-out"}));
    const want = try std.fmt.allocPrint(fx.a, "{s}\n{s}\n", .{ forwarded_path, forwarded_subdir });
    try std.testing.expectEqualStrings(want, out);
}

fn forwardedBody(fx: *Fixture) !void {
    const cpu = try hostCpu(fx.a);
    const work = try fx.path(&.{"work"});
    const bin = try fx.path(&.{"guest-bin"});
    const forwarded_path = try std.fmt.allocPrint(fx.a, "{s}:/usr/bin:/bin:/forwarded-guest-path", .{bin});
    const forwarded_subdir = "forwarded/subdir";
    const forwarded_prefix = "forwarded-prefix";
    const forwarded_modules = "forwarded-modules";
    const out_path = try fx.path(&.{"env-out"});
    clearFile(out_path);
    const base = try verifiedPairs(fx.a, cpu, work, "");
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, base);
    try pairs.appendSlice(fx.a, &.{
        .{ "PATH", forwarded_path },
        .{ "EESSI_SOFTWARE_SUBDIR", forwarded_subdir },
        .{ "EESSI_PREFIX", forwarded_prefix },
        .{ "MODULEPATH", forwarded_modules },
        .{ "EB_LOCAL_ENV_OUT", out_path },
    });
    const command = [_][]const u8{"marker"};
    const bytes = try jobDocument(fx.a, pairs.items, work, &command);
    const path = try writeJob(fx, "forward.job", bytes);
    const ran = try runGuest(fx, &.{ "__vm-guest", path });
    try harness.expectExit(ran, 0);
    const text = try readAll(fx.a, out_path);
    const want = try std.fmt.allocPrint(fx.a, "PATH={s}\nEESSI_SOFTWARE_SUBDIR={s}\nEESSI_PREFIX={s}\nMODULEPATH={s}\nEBVM_GCC_BIN=\nPWD={s}\n", .{ forwarded_path, forwarded_subdir, forwarded_prefix, forwarded_modules, work });
    try std.testing.expectEqualStrings(want, text);
    const verified = try readAll(fx.a, try std.fs.path.join(fx.a, &.{ work, "verified" }));
    try std.testing.expect(verified.len > 0);
}

fn emulatedBody(fx: *Fixture) !void {
    clearFile(try fx.path(&.{"bash-log"}));
    clearFile(try fx.path(&.{"marker-out"}));
    const work = try fx.path(&.{"work"});
    const gcc = try fx.path(&.{ "guest-bin", "gcc" });
    const marker = try fx.path(&.{ "guest-bin", "marker" });
    const job_path = try std.fmt.allocPrint(fx.a, "{s}:{s}:/usr/bin:/bin", .{ try fx.path(&.{"emu-bin"}), try fx.path(&.{"guest-bin"}) });
    const emulated: Cpu = .{ .arch = "aarch64", .vendor = "emulated" };
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, try verifiedPairs(fx.a, emulated, work, gcc));
    try pairs.append(fx.a, .{ "PATH", job_path });
    const command = [_][]const u8{ marker, "a;b" };
    const bytes = try jobDocument(fx.a, pairs.items, work, &command);
    const path = try writeJob(fx, "emulated.job", bytes);
    const ran = try runGuest(fx, &.{ "__vm-guest", path });
    try harness.expectExit(ran, 0);
    const verified = try readAll(fx.a, try std.fs.path.join(fx.a, &.{ work, "verified" }));
    const want = try std.fmt.allocPrint(fx.a, "vendor=emulated archdetect={s} archspec={s} gcc={s}\n", .{ guest_target, guest_spec, guest_march });
    try std.testing.expectEqualStrings(want, verified);
    try assertArchdetectOnly(fx);
    try std.testing.expect(std.mem.startsWith(u8, try readAll(fx.a, try fx.path(&.{"marker-out"})), marker));
}

fn rootBody(fx: *Fixture) !void {
    const script = "/cvmfs/software.eessi.io/versions/" ++ guest_version ++ "/init/eessi_archdetect.sh";
    const text = try readAll(fx.a, script);
    const want = "#!/bin/bash\nprintf '" ++ guest_target ++ ":\\n'\n";
    try std.testing.expectEqualStrings(want, text);
    try std.testing.expect(exists("/proc/cpuinfo"));
    try std.testing.expect(exists("/dev/fd/0"));
    try std.testing.expect(exists("/tmp"));
    const double = try harness.absolutePath(fx.a, build_options.vm_guest_double);
    const bash_id = try fileId("/bin/bash");
    try std.testing.expectEqual(bash_id, try fileId("/usr/bin/bash"));
    try std.testing.expectEqual(bash_id, try fileId(double));
    try std.testing.expect(exists(try harness.absolutePath(fx.a, build_options.suite_exe)));
}

fn bashMounts(fx: *Fixture) ![2]Mount {
    const src = try harness.absolutePath(fx.a, build_options.vm_guest_double);
    return .{
        .{ .src = src, .dst = "/bin/bash" },
        .{ .src = src, .dst = "/usr/bin/bash" },
    };
}

test "vm-guest refuses a bad document and a foreign vendor without bash" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try prepareBin(&fx);
    const mounts = try bashMounts(&fx);
    try inNamespace(&fx, &mounts, refusalBody);
}

test "vm-guest runs a verified program and does not start bash for the setup" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try prepareBin(&fx);
    const cpu = try hostCpu(fx.a);
    const tree = try prepareCvmfs(&fx, cpu.arch);
    try inGuestRoot(&fx, tree, programBody);
}

test "vm-guest hands COMMAND the forwarded PATH and EESSI_SOFTWARE_SUBDIR" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try prepareBin(&fx);
    const cpu = try hostCpu(fx.a);
    const tree = try prepareCvmfs(&fx, cpu.arch);
    try inGuestRoot(&fx, tree, envBody);
}

test "vm-guest command prints the forwarded prefix, module path, gcc bin and working directory" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try prepareBin(&fx);
    const cpu = try hostCpu(fx.a);
    const tree = try prepareCvmfs(&fx, cpu.arch);
    try inGuestRoot(&fx, tree, forwardedBody);
}

test "vm-guest reads the CPU vendor through a program on the job PATH" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try prepareBin(&fx);
    const emu = try fx.path(&.{"emu-bin"});
    try std.Io.Dir.cwd().createDirPath(io, emu);
    try linkDouble(&fx, emu, "cat");
    const cpu = try hostCpu(fx.a);
    const tree = try prepareCvmfs(&fx, cpu.arch);
    try inGuestRoot(&fx, tree, emulatedBody);
}

test "vm-guest root shows the fixture cvmfs and both bash doubles" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try prepareBin(&fx);
    const cpu = try hostCpu(fx.a);
    const tree = try prepareCvmfs(&fx, cpu.arch);
    try inGuestRoot(&fx, tree, rootBody);
}

test "vm-guest runs a shell command as that shell" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try prepareBin(&fx);
    const cpu = try hostCpu(fx.a);
    const tree = try prepareCvmfs(&fx, cpu.arch);
    try inGuestRoot(&fx, tree, shellBody);
}

fn inGuestRoot(fx: *Fixture, tree: []const u8, body: anytype) !void {
    return inNamespaceRoot(fx, &.{}, tree, body);
}

fn inNamespace(fx: *Fixture, mounts: []const Mount, body: anytype) !void {
    return inNamespaceRoot(fx, mounts, null, body);
}

/// Run `body` in a child user and mount namespace after the parent writes the id map.
/// A report of `S` from `childEnter` goes to `harness.skipOrFail`.
fn inNamespaceRoot(fx: *Fixture, mounts: []const Mount, tree: ?[]const u8, body: anytype) !void {
    var ready: [2]i32 = .{ -1, -1 };
    var go: [2]i32 = .{ -1, -1 };
    var result: [2]i32 = .{ -1, -1 };
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    if (linux.errno(linux.pipe2(&result, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.Fork;
    if (rc == 0) childEnter(fx, mounts, tree, body, ready[1], go[0], result[1]);
    const pid: i32 = @intCast(rc);
    _ = linux.close(ready[1]);
    _ = linux.close(go[0]);
    _ = linux.close(result[1]);
    var report: [512]u8 = undefined;
    var mark: [1]u8 = .{0};
    const ready_ok = readByte(ready[0], &mark) and mark[0] == 'R';
    if (!ready_ok) {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        const msg = readPipe(result[0], &report);
        _ = linux.close(result[0]);
        _ = waitChild(pid);
        if (msg.len > 0 and msg[0] == 'S') return harness.skipOrFail(fx, msg[1..]);
        std.debug.print("namespace child failed before the id map: {s}\n", .{msg});
        return error.TestExpectedEqual;
    }
    _ = linux.close(ready[0]);
    if (!writeIdMap(pid)) {
        _ = linux.write(go[1], "X", 1);
        _ = linux.close(go[1]);
        _ = linux.close(result[0]);
        _ = waitChild(pid);
        return error.TestExpectedEqual;
    }
    _ = linux.write(go[1], "G", 1);
    _ = linux.close(go[1]);
    const msg = readPipe(result[0], &report);
    _ = linux.close(result[0]);
    const status = waitChild(pid);
    if (msg.len > 0 and msg[0] == 'S') return harness.skipOrFail(fx, msg[1..]);
    const raw: u32 = @bitCast(status);
    if (!linux.W.IFEXITED(raw)) {
        std.debug.print("namespace child signalled\n{s}\n", .{msg});
        return error.TestExpectedEqual;
    }
    if (msg.len == 0 or msg[0] != 'O') {
        std.debug.print("namespace child failed: {s}\n", .{msg});
        return error.TestExpectedEqual;
    }
}

/// Create the user and mount namespace, then run `body`.
/// A refused user namespace is `S` with "user namespace refused".
/// A refused recursive private mount of `/` is `S` with "recursive private mount of / refused".
fn childEnter(fx: *Fixture, mounts: []const Mount, tree: ?[]const u8, body: anytype, ready_w: i32, go_r: i32, result_w: i32) noreturn {
    const un = linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS);
    if (linux.errno(un) != .SUCCESS) {
        _ = linux.write(ready_w, "U", 1);
        childReport(result_w, 'S', "user namespace refused");
    }
    _ = linux.write(ready_w, "R", 1);
    var b: [1]u8 = undefined;
    if (!(readByte(go_r, &b) and b[0] == 'G')) childReport(result_w, 'F', "parent did not map ids");
    if (linux.errno(linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS)
        childReport(result_w, 'S', "recursive private mount of / refused");
    for (mounts) |m| {
        if (bindMount(m.src, m.dst)) |_| {} else |err| {
            std.debug.print("mount {s} on {s} failed: {s}\n", .{ m.src, m.dst, @errorName(err) });
            childReport(result_w, 'F', @errorName(err));
        }
    }
    if (tree) |t| {
        if (enterGuestRoot(fx, t)) |_| {} else |err| {
            std.debug.print("guest root failed: {s}\n", .{@errorName(err)});
            childReport(result_w, 'F', @errorName(err));
        }
    }
    if (body(fx)) |_| {} else |err| {
        std.debug.print("body failed: {s}\n", .{@errorName(err)});
        childReport(result_w, 'F', @errorName(err));
    }
    childReport(result_w, 'O', "");
}

fn childReport(fd: i32, tag: u8, text: []const u8) noreturn {
    var buf: [256]u8 = undefined;
    buf[0] = tag;
    const n = @min(text.len, buf.len - 1);
    @memcpy(buf[1..][0..n], text[0..n]);
    _ = writeAll(fd, buf[0 .. n + 1]);
    linux.exit_group(if (tag == 'O') 0 else 1);
}

const root_dirs = [_][]const u8{ "cvmfs", "bin", "usr", "lib", "lib64", "proc", "dev", "tmp" };

/// Mount a tmpfs root, bind the fixture tree at `/cvmfs`, install the bash double, and chroot.
/// `exposeTop` binds the top-level directory of the eb-local binary, of the bash double and of the working directory.
fn enterGuestRoot(fx: *Fixture, tree: []const u8) !void {
    const root = try fx.path(&.{"guest-root"});
    try std.Io.Dir.cwd().createDirPath(io, root);
    var rb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const zr = try zpath(&rb, root);
    if (linux.errno(linux.mount("tmpfs", zr, "tmpfs", 0, 0)) != .SUCCESS) return error.Tmpfs;
    for (root_dirs) |name| {
        try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(fx.a, &.{ root, name }));
    }
    for (root_dirs[1..]) |name| {
        const host = try std.fmt.allocPrint(fx.a, "/{s}", .{name});
        if (!exists(host)) continue;
        try bindTree(host, try std.fs.path.join(fx.a, &.{ root, name }));
    }
    try bindTree(tree, try std.fs.path.join(fx.a, &.{ root, "cvmfs" }));
    const double = try harness.absolutePath(fx.a, build_options.vm_guest_double);
    try bindMount(double, try std.fs.path.join(fx.a, &.{ root, "bin", "bash" }));
    try bindMount(double, try std.fs.path.join(fx.a, &.{ root, "usr", "bin", "bash" }));
    try exposeTop(fx, root, try harness.absolutePath(fx.a, build_options.suite_exe));
    try exposeTop(fx, root, double);
    var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_n = try std.Io.Dir.cwd().realPathFile(io, ".", &cwd_buf);
    const cwd = try fx.a.dupe(u8, cwd_buf[0..cwd_n]);
    try exposeTop(fx, root, cwd);
    if (linux.errno(linux.chroot(zr)) != .SUCCESS) return error.Chroot;
    var cb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (linux.errno(linux.chdir(try zpath(&cb, cwd))) != .SUCCESS) return error.Chdir;
}

/// Bind the host top-level directory of absolute `path` into `root` when that directory is not already present.
fn exposeTop(fx: *Fixture, root: []const u8, path: []const u8) !void {
    if (path.len < 2 or path[0] != '/') return error.Relative;
    const rest = path[1..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const top = rest[0..end];
    const dst = try std.fs.path.join(fx.a, &.{ root, top });
    if (exists(dst)) return;
    try std.Io.Dir.cwd().createDirPath(io, dst);
    try bindTree(try std.fmt.allocPrint(fx.a, "/{s}", .{top}), dst);
}

fn bindTree(src: []const u8, dst: []const u8) !void {
    var sb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sz = try zpath(&sb, src);
    const dz = try zpath(&db, dst);
    const rc = linux.mount(sz, dz, null, linux.MS.BIND | linux.MS.REC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Mount;
}

fn bindMount(src: []const u8, dst: []const u8) !void {
    var sb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sz = try zpath(&sb, src);
    const dz = try zpath(&db, dst);
    const rc = linux.mount(sz, dz, null, linux.MS.BIND, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Mount;
}

fn zpath(buf: *[std.Io.Dir.max_path_bytes]u8, path: []const u8) ![*:0]const u8 {
    if (path.len + 1 > buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf[0..path.len :0]);
}

fn readByte(fd: i32, out: *[1]u8) bool {
    while (true) {
        const n = linux.read(fd, out, 1);
        switch (linux.errno(n)) {
            .SUCCESS => return n == 1,
            .INTR => continue,
            else => return false,
        }
    }
}

fn waitChild(pid: i32) i32 {
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
    return status;
}

fn writeAll(fd: i32, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = linux.write(fd, bytes[off..].ptr, bytes.len - off);
        switch (linux.errno(n)) {
            .SUCCESS => off += n,
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

fn readPipe(fd: i32, buf: []u8) []const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const got = linux.read(fd, buf[n..].ptr, buf.len - n);
        switch (linux.errno(got)) {
            .SUCCESS => {
                if (got == 0) break;
                n += got;
            },
            .INTR => continue,
            else => break,
        }
    }
    return buf[0..n];
}

fn writeIdMap(pid: i32) bool {
    const uid = linux.getuid();
    const gid = linux.getgid();
    var pbuf: [96]u8 = undefined;
    var text: [96]u8 = undefined;
    const setgroups = std.fmt.bufPrint(&pbuf, "/proc/{d}/setgroups", .{pid}) catch return false;
    if (!writeProc(setgroups, "deny")) return false;
    const uid_text = std.fmt.bufPrint(&text, "{d} {d} 1\n", .{ uid, uid }) catch return false;
    const uid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/uid_map", .{pid}) catch return false;
    if (!writeProc(uid_map, uid_text)) return false;
    const gid_text = std.fmt.bufPrint(&text, "{d} {d} 1\n", .{ gid, gid }) catch return false;
    const gid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/gid_map", .{pid}) catch return false;
    return writeProc(gid_map, gid_text);
}

fn writeProc(path: []const u8, text: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = zpath(&buf, path) catch return false;
    const fd = linux.open(z, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return false;
    const ok = writeAll(@intCast(fd), text);
    _ = linux.close(@intCast(fd));
    return ok;
}
