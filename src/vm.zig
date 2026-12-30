//! `eb-local __vm-run`: run a command under a virtual CPU that presents an
//! EESSI CPU target. An internal helper, absent from `--help`.
//!
//! `--mode kvm` boots the host kernel under QEMU with KVM, a named CPU model
//! per target and `enforce`; the guest's root is the host's, read-only over
//! virtiofs, with /cvmfs and the build directories shared. `--mode tcg` runs
//! the command in qemu user mode with `QEMU_CPU` set, for a target of another
//! architecture. Before the command starts, the guest checks that EESSI
//! archdetect, archspec, `gcc -march=native` (or `-mcpu=native`), the CPU
//! vendor and /dev/fd all name the target, and the helper refuses when one
//! does not.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const build_options = @import("build_options");
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const elfinfo = common.elfinfo;
const cli = common.cli;
const proc = common.proc;
const Allocator = std.mem.Allocator;
const storage = @import("storage.zig");
const mount_table = @import("mountinfo.zig");
const hook_trust = @import("hook_trust.zig");

const vmguest = @import("vmguest.zig");

/// One parsed entry from `/run/ebvm/mounts`.
pub const MountEntry = struct {
    kind: []const u8,
    a: []const u8,
    b: []const u8,
    c: []const u8,
};

/// Parse one shell-single-quoted line written by `mountsFile` without invoking
/// any shell or `eval`. Returns `null` for blank or malformed lines.
pub fn parseMountsLine(a: Allocator, line: []const u8) Allocator.Error!?MountEntry {
    var fields: [4][]const u8 = .{ "", "", "", "" };
    var count: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
        if (i >= line.len) break;
        if (count >= fields.len) return null;
        var word: std.ArrayList(u8) = .empty;
        while (i < line.len and line[i] != ' ' and line[i] != '\t') {
            if (line[i] == '\'') {
                i += 1;
                while (i < line.len and line[i] != '\'') : (i += 1) {
                    try word.append(a, line[i]);
                }
                if (i >= line.len) return null; // Unterminated quote.
                i += 1;
            } else if (line[i] == '\\' and i + 1 < line.len) {
                i += 1;
                try word.append(a, line[i]);
                i += 1;
            } else {
                try word.append(a, line[i]);
                i += 1;
            }
        }
        fields[count] = try word.toOwnedSlice(a);
        count += 1;
    }
    if (count < 3) return null;
    return .{
        .kind = fields[0],
        .a = fields[1],
        .b = fields[2],
        .c = if (count >= 4) fields[3] else "",
    };
}

fn writeProcText(path: [*:0]const u8, text: []const u8) bool {
    const fd_rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return false;
    const fd: sys.fd_t = @intCast(fd_rc);
    defer sys.close(fd);
    sys.writeAll(fd, text) catch return false;
    return true;
}

fn enterUserNsRaw(inner_uid: linux.uid_t, outer_uid: linux.uid_t, inner_gid: linux.gid_t, outer_gid: linux.gid_t, mount_ns: bool) bool {
    const flags: u32 = @as(u32, linux.CLONE.NEWUSER) | (if (mount_ns) @as(u32, linux.CLONE.NEWNS) else 0);
    if (linux.errno(linux.unshare(flags)) != .SUCCESS) return false;
    _ = writeProcText("/proc/self/setgroups", "deny\n");
    var ubuf: [64]u8 = undefined;
    const umap = std.fmt.bufPrint(&ubuf, "{d} {d} 1\n", .{ inner_uid, outer_uid }) catch return false;
    if (!writeProcText("/proc/self/uid_map", umap)) return false;
    var gbuf: [64]u8 = undefined;
    const gmap = std.fmt.bufPrint(&gbuf, "{d} {d} 1\n", .{ inner_gid, outer_gid }) catch return false;
    if (!writeProcText("/proc/self/gid_map", gmap)) return false;
    return true;
}

/// First stage of `eb-local __vm-run --mode tcg` when the host has no
/// `binfmt_misc` entry for the emulator: enters a user+mount namespace,
/// registers the emulator in `binfmt_misc`, enters a nested user namespace
/// under the caller's uid/gid, and execs `__vm-guest` without `unshare`
/// or `tcg-ns.sh`.
pub fn runTcgNs(a: Allocator, env: *const std.process.Environ.Map) u8 {
    const arch = env.get("EBVM_ARCH") orelse return 125;
    const qemu = env.get("EBVM_QEMU_USER") orelse return 125;
    const cpu = env.get("EBVM_QEMU_CPU") orelse "";
    const uid_s = env.get("EBVM_UID") orelse return 125;
    const gid_s = env.get("EBVM_GID") orelse return 125;
    const job = env.get("EBVM_JOB") orelse return 125;
    const path = env.get("EBVM_PATH") orelse "/usr/bin:/bin";
    var self_buf: [sys.path_max]u8 = undefined;
    const self_exe = fsx.selfExe(&self_buf) orelse {
        err("cannot locate eb-local executable for __vm-guest", .{});
        return 125;
    };
    const want_uid = std.fmt.parseInt(linux.uid_t, uid_s, 10) catch return 125;
    const want_gid = std.fmt.parseInt(linux.gid_t, gid_s, 10) catch return 125;

    const caller_uid = linux.getuid();
    const caller_gid = linux.getgid();
    if (!enterUserNsRaw(0, caller_uid, 0, caller_gid, true)) {
        err("cannot enter user and mount namespace for binfmt_misc", .{});
        return 125;
    }
    if (linux.errno(linux.mount("none", "/proc/sys/fs/binfmt_misc", "binfmt_misc", 0, 0)) != .SUCCESS) {
        err("cannot mount binfmt_misc in a user namespace", .{});
        return 125;
    }
    const prefix = if (std.mem.eql(u8, arch, "aarch64"))
        ":qemu-aarch64:M::\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\xb7\\x00:\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:"
    else if (std.mem.eql(u8, arch, "x86_64"))
        ":qemu-x86_64:M::\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00:\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:"
    else
        return 125;
    const reg_line = std.fmt.allocPrint(a, "{s}{s}:OCF\n", .{ prefix, qemu }) catch return 125;
    if (!writeProcText("/proc/sys/fs/binfmt_misc/register", reg_line)) {
        err("cannot register {s}", .{qemu});
        return 125;
    }
    if (!enterUserNsRaw(want_uid, 0, want_gid, 0, false)) {
        err("cannot drop back to caller uid/gid in nested user namespace", .{});
        return 125;
    }
    var envb: common.env.Builder = .init(a);
    var eit = env.iterator();
    while (eit.next()) |e| envb.set(e.key_ptr.*, e.value_ptr.*) catch return 125;
    envb.set("QEMU_CPU", cpu) catch return 125;
    envb.set("PATH", path) catch return 125;
    const envp = envb.envp() catch return 125;
    const self_z = a.allocSentinel(u8, self_exe.len, 0) catch return 125;
    @memcpy(self_z, self_exe);
    const job_z = a.allocSentinel(u8, job.len, 0) catch return 125;
    @memcpy(job_z, job);
    const argv = [_:null]?[*:0]const u8{ self_z.ptr, "__vm-guest", job_z.ptr };
    _ = linux.execve(self_z.ptr, &argv, envp);
    err("cannot exec {s} __vm-guest {s}", .{ self_exe, job });
    return 125;
}

fn guestPoweroff() noreturn {
    linux.sync();
    _ = writeProcText("/proc/sysrq-trigger", "o\n");
    _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    while (true) {
        var ts: linux.timespec = .{ .sec = 30, .nsec = 0 };
        _ = linux.nanosleep(&ts, null);
    }
}

fn guestSymlink(target: [*:0]const u8, linkpath: [*:0]const u8) void {
    _ = linux.unlinkat(linux.AT.FDCWD, linkpath, 0);
    _ = linux.symlinkat(target, linux.AT.FDCWD, linkpath);
}

fn guestBringUpLoopback() void {
    const sock_rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(sock_rc) != .SUCCESS) return;
    const sock: sys.fd_t = @intCast(sock_rc);
    defer sys.close(sock);
    var ifr = std.mem.zeroes(linux.ifreq);
    @memcpy(ifr.ifrn.name[0..2], "lo");
    if (linux.errno(linux.ioctl(sock, linux.SIOCGIFFLAGS, @intFromPtr(&ifr))) != .SUCCESS) return;
    ifr.ifru.flags.UP = true;
    _ = linux.ioctl(sock, linux.SIOCSIFFLAGS, @intFromPtr(&ifr));
}

fn guestRawTty(path: [*:0]const u8) void {
    const fd_rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return;
    const fd: sys.fd_t = @intCast(fd_rc);
    defer sys.close(fd);
    var tio: linux.termios = undefined;
    if (linux.errno(linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&tio))) != .SUCCESS) return;
    tio.iflag.IGNBRK = false;
    tio.iflag.BRKINT = false;
    tio.iflag.PARMRK = false;
    tio.iflag.ISTRIP = false;
    tio.iflag.INLCR = false;
    tio.iflag.IGNCR = false;
    tio.iflag.ICRNL = false;
    tio.iflag.IXON = false;
    tio.oflag.OPOST = false;
    tio.lflag.ECHO = false;
    tio.lflag.ECHONL = false;
    tio.lflag.ICANON = false;
    tio.lflag.ISIG = false;
    tio.lflag.IEXTEN = false;
    _ = linux.ioctl(fd, linux.T.CSETS, @intFromPtr(&tio));
}

fn appendGuestLog(msg: []const u8) void {
    const fd_rc = linux.openat(linux.AT.FDCWD, "/run/ebvm/init.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644);
    if (linux.errno(fd_rc) != .SUCCESS) return;
    const fd: sys.fd_t = @intCast(fd_rc);
    defer sys.close(fd);
    sys.writeAll(fd, msg) catch {};
}

/// PID 1 of an `eb-local __vm-run --mode kvm` guest. Mounts virtual filesystems
/// and virtiofs shares via direct `mount(2)`, brings up `lo` and raw serial
/// consoles via `ioctl(2)`, parses `/run/ebvm/mounts` and `/run/ebvm/ids`
/// directly in Zig without any shell or `eval`, drops privileges to the
/// caller's uid/gid/groups, execs `__vm-guest` on the job document, records
/// the status, and powers off the VM.
pub fn runGuestInit(a: Allocator) u8 {
    // Nothing is mounted over, unlinked or powered off until the kernel
    // command line shows the guest that `kernelCmdline` starts. In the guest
    // /proc is not mounted yet, so it is mounted when the first read fails.
    const booted = readSmall(a, "/proc/cmdline") orelse blk: {
        _ = linux.mount("proc", "/proc", "proc", 0, 0);
        break :blk readSmall(a, "/proc/cmdline") orelse return 125;
    };
    if (!guestCmdline(booted)) return 125;
    _ = linux.mount("sys", "/sys", "sysfs", 0, 0);
    _ = linux.mount("dev", "/dev", "devtmpfs", 0, 0);
    // udev would create these; without /dev/fd EESSI's archdetect falls back to generic.
    guestSymlink("/proc/self/fd", "/dev/fd");
    guestSymlink("/proc/self/fd/0", "/dev/stdin");
    guestSymlink("/proc/self/fd/1", "/dev/stdout");
    guestSymlink("/proc/self/fd/2", "/dev/stderr");
    _ = linux.mkdirat(linux.AT.FDCWD, "/dev/pts", 0o755);
    _ = linux.mkdirat(linux.AT.FDCWD, "/dev/shm", 0o1777);
    _ = linux.mount("devpts", "/dev/pts", "devpts", 0, 0);
    _ = linux.mount("shm", "/dev/shm", "tmpfs", 0, 0);
    _ = linux.mount("tmp", "/tmp", "tmpfs", 0, 0);
    _ = linux.mount("run", "/run", "tmpfs", 0, 0);
    _ = linux.mkdirat(linux.AT.FDCWD, "/run/ebvm", 0o755);
    if (linux.errno(linux.mount("job", "/run/ebvm", "virtiofs", 0, 0)) != .SUCCESS) {
        guestPoweroff();
    }
    guestBringUpLoopback();
    guestRawTty("/dev/ttyS1");
    guestRawTty("/dev/ttyS2");

    if (readSmall(a, "/run/ebvm/mounts")) |mtext| {
        var lines = std.mem.splitScalar(u8, mtext, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const entry = (parseMountsLine(a, line) catch null) orelse continue;
            var az: [sys.path_max:0]u8 = undefined;
            var bz: [sys.path_max:0]u8 = undefined;
            const ap = sys.z(&az, entry.a) catch continue;
            const bp = sys.z(&bz, entry.b) catch continue;
            if (std.mem.eql(u8, entry.kind, "tmpfs")) {
                _ = linux.mount(ap.ptr, bp.ptr, "tmpfs", 0, 0);
            } else if (std.mem.eql(u8, entry.kind, "virtiofs")) {
                common.atomic.makedirs(entry.b) catch {};
                const flags: u32 = if (std.mem.eql(u8, entry.c, "ro")) linux.MS.RDONLY else 0;
                if (linux.errno(linux.mount(ap.ptr, bp.ptr, "virtiofs", flags, 0)) != .SUCCESS) {
                    const log_line = std.fmt.allocPrint(a, "mount of share {s} on {s} failed\n", .{ entry.a, entry.b }) catch "mount failed\n";
                    appendGuestLog(log_line);
                }
            }
        }
    }

    var uid: linux.uid_t = 0;
    var gid: linux.gid_t = 0;
    var saw_uid = false;
    var saw_gid = false;
    var groups: std.ArrayList(linux.gid_t) = .empty;
    if (readSmall(a, "/run/ebvm/ids")) |itext| {
        var lines = std.mem.splitScalar(u8, itext, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "EBVM_UID=")) {
                uid = std.fmt.parseInt(linux.uid_t, line["EBVM_UID=".len..], 10) catch {
                    _ = writeProcText("/run/ebvm/status", "1\n");
                    guestPoweroff();
                };
                saw_uid = true;
            } else if (std.mem.startsWith(u8, line, "EBVM_GID=")) {
                gid = std.fmt.parseInt(linux.gid_t, line["EBVM_GID=".len..], 10) catch {
                    _ = writeProcText("/run/ebvm/status", "1\n");
                    guestPoweroff();
                };
                saw_gid = true;
            } else if (std.mem.startsWith(u8, line, "EBVM_GROUPS=")) {
                const raw = std.mem.trim(u8, line["EBVM_GROUPS=".len..], "'\" ");
                var git = std.mem.splitScalar(u8, raw, ',');
                while (git.next()) |gs| {
                    if (gs.len == 0) continue;
                    if (std.fmt.parseInt(linux.gid_t, gs, 10)) |g| groups.append(a, g) catch {} else |_| {}
                }
            }
        }
    }
    if (!saw_uid or !saw_gid) {
        _ = writeProcText("/run/ebvm/status", "1\n");
        guestPoweroff();
    }

    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) == .SUCCESS) {
        const pid: linux.pid_t = @intCast(pid_rc);
        if (pid == 0) {
            _ = linux.setpgid(0, 0);
            if (groups.items.len > 0) {
                if (linux.errno(linux.syscall2(.setgroups, groups.items.len, @intFromPtr(groups.items.ptr))) != .SUCCESS) linux.exit_group(1);
            } else if (linux.errno(linux.syscall2(.setgroups, 0, 0)) != .SUCCESS) linux.exit_group(1);
            if (linux.errno(linux.setgid(gid)) != .SUCCESS) linux.exit_group(1);
            if (linux.errno(linux.setuid(uid)) != .SUCCESS) linux.exit_group(1);
            if (linux.getuid() != uid) linux.exit_group(1);
            const in_fd = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY }, 0);
            if (linux.errno(in_fd) == .SUCCESS) {
                _ = linux.dup2(@intCast(in_fd), linux.STDIN_FILENO);
                if (@as(sys.fd_t, @intCast(in_fd)) > 2) sys.close(@intCast(in_fd));
            }
            const out_fd = linux.openat(linux.AT.FDCWD, "/dev/ttyS1", .{ .ACCMODE = .WRONLY }, 0);
            if (linux.errno(out_fd) == .SUCCESS) {
                _ = linux.dup2(@intCast(out_fd), linux.STDOUT_FILENO);
                if (@as(sys.fd_t, @intCast(out_fd)) > 2) sys.close(@intCast(out_fd));
            }
            const err_fd = linux.openat(linux.AT.FDCWD, "/dev/ttyS2", .{ .ACCMODE = .WRONLY }, 0);
            if (linux.errno(err_fd) == .SUCCESS) {
                _ = linux.dup2(@intCast(err_fd), linux.STDERR_FILENO);
                if (@as(sys.fd_t, @intCast(err_fd)) > 2) sys.close(@intCast(err_fd));
            }
            const argv = [_:null]?[*:0]const u8{ "/run/ebvm/init", "__vm-guest", "/run/ebvm/job.sh" };
            const envp = [_:null]?[*:0]const u8{
                "PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            };
            _ = linux.execve("/run/ebvm/init", &argv, &envp);
            linux.exit_group(127);
        }
        _ = linux.setpgid(pid, pid);
        var st: i32 = 0;
        const waited = linux.waitpid(pid, &st, 0);
        if (linux.errno(waited) != .SUCCESS) {
            _ = linux.kill(-pid, .KILL);
            _ = writeProcText("/run/ebvm/status", "1\n");
            guestPoweroff();
        }
        _ = linux.kill(-pid, .KILL);
        var reap_n: u32 = 0;
        while (reap_n < 64) : (reap_n += 1) {
            var rst: i32 = 0;
            const rc = linux.waitpid(-pid, &rst, linux.W.NOHANG);
            const errn = linux.errno(rc);
            if (errn == .CHILD) break;
            if (errn != .SUCCESS and errn != .INTR) break;
        }
        const raw_st: u32 = @bitCast(st);
        const exit_code: u8 = if ((raw_st & 0x7f) == 0) @intCast((raw_st >> 8) & 0xff) else @intCast(128 + (raw_st & 0x7f));
        var sbuf: [16]u8 = undefined;
        const stext = std.fmt.bufPrint(&sbuf, "{d}\n", .{exit_code}) catch "1\n";
        _ = writeProcText("/run/ebvm/status", stext);
    }
    guestPoweroff();
}

/// Refused before anything started: usage, an unknown target, a target this
/// mode cannot present, a missing tool, or a share path.
pub const status_refused: u8 = 2;
/// The VM or emulator failed, so the command did not report a status.
pub const status_failed: u8 = 125;
/// The guest checked the CPU view and it does not name the target; the
/// command did not run.
pub const status_unverified: u8 = 126;

/// The kind of virtual CPU: KVM for the host's architecture, qemu user mode for the other.
pub const Mode = enum { kvm, tcg };
/// The CPU architectures a target can have.
pub const Arch = enum { x86_64, aarch64 };

/// The architecture this binary runs on.
pub const host_arch: Arch = switch (builtin.cpu.arch) {
    .aarch64 => .aarch64,
    else => .x86_64,
};

/// The mitigation bits a host that is not affected sets, so that a guest
/// kernel does not take the Safe-RET path on every kernel entry, and the
/// TSC-deadline timer.
const amd_bits = "srso-user-kernel-no=on,sbpb=on,ibpb-brtype=on,tsa-sq-no=on,tsa-l1-no=on,tsc-deadline=on";

/// An EESSI CPU target, what each detector must call it, and the QEMU CPU
/// that presents it.
pub const Target = struct {
    /// The EESSI software subdirectory.
    name: []const u8,
    arch: Arch,
    /// `vendor_id` on x86_64, `CPU implementer` on aarch64.
    vendor: []const u8,
    /// archspec's name for the CPU.
    archspec: []const u8,
    /// What `gcc -march=native` (x86_64) or `-mcpu=native` (aarch64) names,
    /// as space-separated alternatives.
    gcc: []const u8,
    /// The `-cpu` value, without `enforce`, under KVM.
    kvm: ?[]const u8 = null,
    kvm_refusal: []const u8 = "",
    /// The `-cpu` value in qemu user mode.
    tcg: ?[]const u8 = null,
    tcg_refusal: []const u8 = "",
};

const no_zen5 = "a Zen 5 guest needs a Zen 5 host: archspec reads zen5 only with cppc, tsc_adjust and flush_l1d, none of which survive into a KVM guest";
const no_avx512 = "TCG has no AVX-512, so the guest would be a zen3 or a haswell to every tool";
const no_arm_kvm = "KVM on Arm offers the host CPU only; use --mode tcg from an x86_64 host";
const no_x86_kvm = "an x86_64 target needs an x86_64 host under KVM, or --mode tcg from an aarch64 host";

/// Every target `__vm-run` knows. QEMU's EPYC-Milan lacks vaes and vpclmulqdq,
/// which a real Milan has and EESSI archdetect requires for amd/zen3 (its
/// spec line is "avx2 fma vaes"), so the zen3 line adds both.
pub const targets = [_]Target{
    .{ .name = "x86_64/amd/zen2", .arch = .x86_64, .vendor = "AuthenticAMD", .archspec = "zen2", .gcc = "znver2", .kvm = "EPYC-Rome," ++ amd_bits, .tcg = "EPYC-Rome" },
    .{ .name = "x86_64/amd/zen3", .arch = .x86_64, .vendor = "AuthenticAMD", .archspec = "zen3", .gcc = "znver3", .kvm = "EPYC-Milan,pcid=off,vaes=on,vpclmulqdq=on," ++ amd_bits, .tcg = "EPYC-Milan" },
    .{ .name = "x86_64/amd/zen4", .arch = .x86_64, .vendor = "AuthenticAMD", .archspec = "zen4", .gcc = "znver4", .kvm = "EPYC-Genoa,flush-l1d=on,la57=off,pcid=off," ++ amd_bits, .tcg_refusal = no_avx512 },
    .{ .name = "x86_64/amd/zen5", .arch = .x86_64, .vendor = "AuthenticAMD", .archspec = "zen5", .gcc = "znver5", .kvm_refusal = no_zen5, .tcg_refusal = no_avx512 },
    .{ .name = "x86_64/intel/haswell", .arch = .x86_64, .vendor = "GenuineIntel", .archspec = "haswell", .gcc = "haswell", .kvm = "Haswell-noTSX-IBRS,vendor=GenuineIntel,pcid=off", .tcg = "Haswell-noTSX-IBRS,vendor=GenuineIntel" },
    .{ .name = "x86_64/intel/skylake_avx512", .arch = .x86_64, .vendor = "GenuineIntel", .archspec = "skylake_avx512", .gcc = "skylake-avx512", .kvm = "Skylake-Server-v5,vendor=GenuineIntel,pcid=off,clflushopt=on", .tcg_refusal = no_avx512 },
    .{ .name = "x86_64/intel/cascadelake", .arch = .x86_64, .vendor = "GenuineIntel", .archspec = "cascadelake", .gcc = "cascadelake", .kvm = "Cascadelake-Server-v5,vendor=GenuineIntel,pcid=off,ibrs-all=off", .tcg_refusal = no_avx512 },
    .{ .name = "x86_64/intel/icelake", .arch = .x86_64, .vendor = "GenuineIntel", .archspec = "icelake", .gcc = "icelake-server", .kvm = "Icelake-Server-v7,vendor=GenuineIntel,hle=off,rtm=off,ibrs-all=off,la57=off,pcid=off,taa-no=off", .tcg_refusal = no_avx512 },
    .{ .name = "x86_64/intel/sapphirerapids", .arch = .x86_64, .vendor = "GenuineIntel", .archspec = "sapphirerapids", .gcc = "sapphirerapids", .kvm = "SapphireRapids-v4,vendor=GenuineIntel,pcid=off,la57=off", .tcg_refusal = no_avx512 },
    .{ .name = "aarch64/neoverse_n1", .arch = .aarch64, .vendor = "0x41", .archspec = "neoverse_n1", .gcc = "neoverse-n1", .kvm_refusal = no_arm_kvm, .tcg = "neoverse-n1" },
    .{ .name = "aarch64/neoverse_v1", .arch = .aarch64, .vendor = "0x41", .archspec = "neoverse_v1", .gcc = "neoverse-v1", .kvm_refusal = no_arm_kvm, .tcg = "neoverse-v1" },
    .{ .name = "aarch64/a64fx", .arch = .aarch64, .vendor = "0x46", .archspec = "a64fx", .gcc = "a64fx", .kvm_refusal = no_arm_kvm, .tcg = "a64fx" },
};

/// The target named `name`, an EESSI software subdirectory.
pub fn find(name: []const u8) ?*const Target {
    for (&targets) |*t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

/// What a mode does for a target on a host: the QEMU CPU, or the reason it
/// cannot.
pub const Plan = union(enum) {
    /// The `-cpu` value, `enforce` included.
    kvm: []const u8,
    /// The `QEMU_CPU` value.
    tcg: []const u8,
    refused: []const u8,
};

/// What `mode` does for target `t` on a `host`: the QEMU CPU, or why it cannot.
pub fn plan(a: Allocator, t: *const Target, mode: Mode, host: Arch) Allocator.Error!Plan {
    switch (mode) {
        .kvm => {
            if (t.arch != host) return .{ .refused = if (t.arch == .aarch64) no_arm_kvm else no_x86_kvm };
            const model = t.kvm orelse return .{ .refused = t.kvm_refusal };
            return .{ .kvm = try std.fmt.allocPrint(a, "{s},enforce", .{model}) };
        },
        .tcg => {
            if (t.arch == host) return .{ .refused = "--mode tcg is for a target of another architecture; use --mode kvm" };
            const model = t.tcg orelse return .{ .refused = t.tcg_refusal };
            return .{ .tcg = model };
        },
    }
}

/// A command line after `__vm-run`.
pub const Request = struct {
    mode: Mode,
    target: []const u8,
    memory_mib: u32 = 8192,
    cpus: ?u32 = null,
    share: []const []const u8 = &.{},
    share_ro: []const []const u8 = &.{},
    allow_archspec_mismatch: bool = false,
    command: []const []const u8,
};

/// The result of `parseArgs`.
pub const Parsed = union(enum) {
    ok: Request,
    /// The message for stderr.
    bad: []const u8,
};

fn optValue(args: []const []const u8, i: *usize, name: []const u8) ?[]const u8 {
    const x = args[i.*];
    if (std.mem.eql(u8, x, name)) {
        if (i.* + 1 >= args.len) return null;
        i.* += 1;
        return args[i.*];
    }
    if (x.len > name.len and std.mem.startsWith(u8, x, name) and x[name.len] == '=') return x[name.len + 1 ..];
    return null;
}

fn isOpt(x: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, x, name) or (x.len > name.len and std.mem.startsWith(u8, x, name) and x[name.len] == '=');
}

/// Parse `--mode kvm|tcg --cpu-target TARGET [--memory MiB] [--cpus N]
/// [--share DIR] [--share-ro DIR] [--allow-archspec-mismatch] -- COMMAND...`.
pub fn parseArgs(a: Allocator, args: []const []const u8) Allocator.Error!Parsed {
    var mode: ?Mode = null;
    var target: ?[]const u8 = null;
    var req: Request = .{ .mode = .kvm, .target = "", .command = &.{} };
    var share: std.ArrayList([]const u8) = .empty;
    var share_ro: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (std.mem.eql(u8, x, "--")) {
            i += 1;
            break;
        }
        if (isOpt(x, "--mode")) {
            const v = optValue(args, &i, "--mode") orelse return .{ .bad = "--mode needs kvm or tcg" };
            mode = std.meta.stringToEnum(Mode, v) orelse return .{ .bad = "--mode takes kvm or tcg" };
        } else if (isOpt(x, "--cpu-target")) {
            target = optValue(args, &i, "--cpu-target") orelse return .{ .bad = "--cpu-target needs a target" };
        } else if (isOpt(x, "--memory")) {
            const v = optValue(args, &i, "--memory") orelse return .{ .bad = "--memory needs a size in MiB" };
            req.memory_mib = std.fmt.parseInt(u32, v, 10) catch return .{ .bad = "--memory takes a number of MiB" };
            if (req.memory_mib < 256) return .{ .bad = "--memory takes at least 256 MiB" };
        } else if (isOpt(x, "--cpus")) {
            const v = optValue(args, &i, "--cpus") orelse return .{ .bad = "--cpus needs a number" };
            const n = std.fmt.parseInt(u32, v, 10) catch return .{ .bad = "--cpus takes a number" };
            if (n == 0) return .{ .bad = "--cpus takes at least 1" };
            req.cpus = n;
        } else if (isOpt(x, "--share")) {
            try share.append(a, optValue(args, &i, "--share") orelse return .{ .bad = "--share needs a directory" });
        } else if (isOpt(x, "--share-ro")) {
            try share_ro.append(a, optValue(args, &i, "--share-ro") orelse return .{ .bad = "--share-ro needs a directory" });
        } else if (std.mem.eql(u8, x, "--allow-archspec-mismatch")) {
            req.allow_archspec_mismatch = true;
        } else {
            return .{ .bad = try std.fmt.allocPrint(a, "__vm-run does not know '{s}'", .{x}) };
        }
    }
    req.mode = mode orelse return .{ .bad = "__vm-run needs --mode kvm|tcg" };
    req.target = target orelse return .{ .bad = "__vm-run needs --cpu-target TARGET" };
    if (i >= args.len) return .{ .bad = "__vm-run needs -- COMMAND [ARG...]" };
    req.command = args[i..];
    req.share = try share.toOwnedSlice(a);
    req.share_ro = try share_ro.toOwnedSlice(a);
    return .{ .ok = req };
}

/// One virtiofs share: a daemon serving `host`, a device tagged `tag`.
pub const Share = struct {
    tag: []const u8,
    host: []const u8,
    /// Where the guest mounts it; empty for the root and the job directory,
    /// which the kernel and the init mount.
    guest: []const u8 = "",
    readonly: bool = true,
    cache: []const u8 = "always",
    /// Open directory. The parent keeps `CLOEXEC` set, so QEMU does not
    /// inherit it. The virtiofsd child bind-mounts it and then executes
    /// virtiofsd, which does not inherit the descriptor. Null only for a
    /// caller that still passes the host path.
    dir_fd: ?fsx.fd_t = null,
    /// Absolute path virtiofsd opens when `dir_fd` is set. After
    /// `pivot_root`, every component of it is a directory on the private
    /// tmpfs. Empty for a path share.
    pin: []const u8 = "",
};

/// What the guest's kernel command line and QEMU need.
pub const KvmConfig = struct {
    qemu: []const u8,
    cpu: []const u8,
    cpus: u32,
    memory_mib: u32,
    kernel: []const u8,
    rundir: []const u8,
    shares: []const Share,
};

/// The vhost-user socket of share `tag` in the job directory.
fn pathToken(p: []const u8) bool {
    if (p.len < 2 or p[0] != '/' or p.len > 256) return false;
    if (std.mem.indexOf(u8, p, "..") != null) return false;
    for (p) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '/' or c == '-' or c == ',')) return false;
    }
    return true;
}

fn tagToken(tag: []const u8) bool {
    if (tag.len == 0 or tag.len > 64) return false;
    if (std.mem.eql(u8, tag, ".") or std.mem.eql(u8, tag, "..")) return false;
    for (tag) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-')) return false;
    }
    return true;
}

/// Absolute socket path `rundir/tag.sock` when both pieces are safe path tokens.
pub fn socketPath(a: Allocator, rundir: []const u8, tag: []const u8) ![]u8 {
    if (!pathToken(rundir) or !tagToken(tag)) return error.UnsafePath;
    return std.fmt.allocPrint(a, "{s}/{s}.sock", .{ rundir, tag });
}

/// Whether `text`, the content of /proc/cmdline, is a command line that
/// `kernelCmdline` writes: the root is the `hostroot` share and the init is
/// an absolute path whose last component is `init`.
pub fn guestCmdline(text: []const u8) bool {
    var root = false;
    var init = false;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, "root=hostroot")) root = true;
        if (std.mem.startsWith(u8, word, "init=/") and std.mem.endsWith(u8, word, "/init")) init = true;
    }
    return root and init;
}

/// The kernel command line: the host root over virtiofs, read-only, and the
/// init in the job directory. `rundir` is one absolute path token so it
/// cannot split the command line or replace `init=`.
pub fn kernelCmdline(a: Allocator, rundir: []const u8) ![]u8 {
    if (!pathToken(rundir)) return error.UnsafePath;
    return std.fmt.allocPrint(a, "console=ttyS0 rootfstype=virtiofs root=hostroot ro init={s}/init panic=-1 quiet", .{rundir});
}

/// A value QEMU splits on commas. Each comma in `value` is written twice,
/// so the value survives that split.
fn qemuOptComma(a: Allocator, value: []const u8) Allocator.Error![]u8 {
    const extra = std.mem.count(u8, value, ",");
    const out = try a.alloc(u8, value.len + extra);
    var i: usize = 0;
    for (value) |c| {
        out[i] = c;
        i += 1;
        if (c == ',') {
            out[i] = ',';
            i += 1;
        }
    }
    return out;
}

/// The QEMU command line. The CPU is the named model with `enforce`; no
/// argument names the host CPU. A `-chardev` socket `path` goes through
/// `qemuOptComma`. `-serial file:` takes the remainder as a path, so that
/// path keeps each comma. `-kernel` and `-append` are separate arguments.
pub fn qemuArgv(a: Allocator, cfg: KvmConfig) error{ UnsafePath, OutOfMemory }![]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    const fixed = [_][]const u8{ "-accel", "kvm", "-machine", "q35", "-display", "none", "-nodefaults", "-no-user-config", "-monitor", "none", "-no-reboot", "-cpu" };
    for (fixed) |x| try v.append(a, x);
    try v.append(a, cfg.cpu);
    try v.append(a, "-smp");
    try v.append(a, try std.fmt.allocPrint(a, "{d}", .{cfg.cpus}));
    try v.append(a, "-m");
    try v.append(a, try std.fmt.allocPrint(a, "{d}M", .{cfg.memory_mib}));
    try v.append(a, "-object");
    try v.append(a, try std.fmt.allocPrint(a, "memory-backend-memfd,id=mem,size={d}M,share=on", .{cfg.memory_mib}));
    try v.append(a, "-numa");
    try v.append(a, "node,memdev=mem");
    for (cfg.shares, 0..) |s, n| {
        try v.append(a, "-chardev");
        const sock = try qemuOptComma(a, try socketPath(a, cfg.rundir, s.tag));
        try v.append(a, try std.fmt.allocPrint(a, "socket,id=fs{d},path={s}", .{ n, sock }));
        try v.append(a, "-device");
        const tag = try qemuOptComma(a, s.tag);
        try v.append(a, try std.fmt.allocPrint(a, "vhost-user-fs-pci,chardev=fs{d},tag={s}", .{ n, tag }));
    }
    // ttyS0 is the console log; ttyS1 and ttyS2 carry the command's stdout and stderr.
    try v.append(a, "-serial");
    try v.append(a, try std.fmt.allocPrint(a, "file:{s}/console.log", .{cfg.rundir}));
    try v.append(a, "-chardev");
    try v.append(a, "file,id=so,path=/proc/self/fd/1,append=on");
    try v.append(a, "-serial");
    try v.append(a, "chardev:so");
    try v.append(a, "-chardev");
    try v.append(a, "file,id=se,path=/proc/self/fd/2,append=on");
    try v.append(a, "-serial");
    try v.append(a, "chardev:se");
    try v.append(a, "-kernel");
    try v.append(a, cfg.kernel);
    try v.append(a, "-append");
    try v.append(a, try kernelCmdline(a, cfg.rundir));
    return v.toOwnedSlice(a);
}

/// Where the virtiofsd child's `pivot_root` leaves the previous root.
/// The socket is created there, on the host path, before virtiofsd
/// canonicalises `--shared-dir`.
const pinned_old_root = "/old";

/// Root of every virtiofsd `--shared-dir` on the private tmpfs. The first
/// component is not a runtime directory (`usr`, `lib`, `lib64`, `bin`,
/// `sbin`, `dev`, `etc`), so the pin is not a directory `exposeRuntime`
/// would leave unmounted. Each share has its own leaf under this root, so
/// the parent of the exported directory is this root.
const pinned_share_root = "/ebvm-pin";

/// Host directory `mountPinned` uses when the pin's parent is not a
/// directory. `runKvm` sets it to the job directory's `pin` directory
/// before it forks virtiofsd. Tests leave it null.
var pinned_host_mount: ?[]const u8 = null;

fn sharePin(a: Allocator, tag: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ pinned_share_root, tag });
}

/// The virtiofsd command line for share `s`: no sandbox. A read-only share
/// is a read-only bind of `pin`, so this command leaves `--readonly` out.
/// When `dir_fd` is set, `--shared-dir` is `pin`. Every component of that
/// path is a directory on the private tmpfs that the child has made its
/// root. `--socket-path` is `pinned_old_root` plus the host socket path.
/// Otherwise `--shared-dir` is `host` and the socket path is the host path.
/// virtiofsd's `--fd` option is the listening socket.
pub fn virtiofsdArgv(a: Allocator, virtiofsd: []const u8, rundir: []const u8, s: Share) error{ UnconfinedShare, UnsafePath, OutOfMemory }![]const []const u8 {
    if (s.dir_fd == null) return error.UnconfinedShare;
    var v: std.ArrayList([]const u8) = .empty;
    try v.append(a, virtiofsd);
    const sock = try socketPath(a, rundir, s.tag);
    if (sock.len > 0 and sock[0] == '/') {
        try v.append(a, try std.fmt.allocPrint(a, "--socket-path={s}{s}", .{ pinned_old_root, sock }));
        try v.append(a, try std.fmt.allocPrint(a, "--shared-dir={s}", .{s.pin}));
    } else {
        try v.append(a, try std.fmt.allocPrint(a, "--socket-path={s}", .{sock}));
        try v.append(a, try std.fmt.allocPrint(a, "--shared-dir={s}", .{s.host}));
    }
    try v.append(a, "--sandbox=none");
    try v.append(a, try std.fmt.allocPrint(a, "--cache={s}", .{s.cache}));
    try v.append(a, "--log-level=error");
    return v.toOwnedSlice(a);
}

const MountWriteError = Allocator.Error || error{BadField};

/// One mounts record: each field is a single shell word, so a path may
/// contain spaces and quotes. A field `oneLinePath` rejects is refused
/// before it is quoted.
fn appendMount(a: Allocator, out: *std.ArrayList(u8), fields: []const []const u8) MountWriteError!void {
    for (fields) |f| if (!oneLinePath(f)) return error.BadField;
    for (fields, 0..) |f, i| {
        if (i != 0) try out.append(a, ' ');
        try out.appendSlice(a, try shellQuote(a, f));
    }
    try out.append(a, '\n');
}

/// The guest init's `mounts` file: one line per mount, parent paths first.
/// A newline or a NUL byte in any field fails the file. A carriage return
/// is kept.
pub fn mountsFile(a: Allocator, shares: []const Share, cvmfs_root: bool) MountWriteError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (cvmfs_root) try appendMount(a, &out, &.{ "tmpfs", "cvmfs", "/cvmfs" });
    for (shares) |s| {
        if (s.guest.len == 0) continue;
        try appendMount(a, &out, &.{ "virtiofs", s.tag, s.guest, if (s.readonly) "ro" else "rw" });
    }
    return out.toOwnedSlice(a);
}

/// `mountsFile`. A newline or a null byte (NUL) prints one fixed sentence
/// and does not include the field's bytes. That error stays
/// `error.BadField`, so the caller can exit 2. Out of memory stays
/// `error.OutOfMemory`, and `mountsOrStatus` prints the sentence.
fn mountsText(a: Allocator, shares: []const Share, cvmfs_root: bool) MountWriteError![]u8 {
    return mountsFile(a, shares, cvmfs_root) catch |e| switch (e) {
        error.BadField => {
            err("a mounts field contains a newline or a null byte (NUL)", .{});
            return error.BadField;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
}

const TextOrStatus = union(enum) { text: []u8, status: u8 };

/// The mounts file, or status 2 for a bad field, or status 125 after
/// printing `out of memory`.
fn mountsOrStatus(a: Allocator, shares: []const Share, cvmfs_root: bool) TextOrStatus {
    const text = mountsText(a, shares, cvmfs_root) catch |e| switch (e) {
        error.BadField => return .{ .status = status_refused },
        error.OutOfMemory => {
            err("out of memory", .{});
            return .{ .status = status_failed };
        },
    };
    return .{ .text = text };
}

/// The guest `ids` file: `EBVM_UID`, `EBVM_GID`, and `EBVM_GROUPS`.
fn guestIds(a: Allocator, uid: linux.uid_t, gid: linux.gid_t, groups: []const linux.gid_t) Allocator.Error![]u8 {
    var ids: std.ArrayList(u8) = .empty;
    errdefer ids.deinit(a);
    try ids.print(a, "EBVM_UID={d}\nEBVM_GID={d}\nEBVM_GROUPS=", .{ uid, gid });
    for (groups, 0..) |g, i| try ids.print(a, "{s}{d}", .{ if (i > 0) "," else "", g });
    try ids.append(a, '\n');
    return try ids.toOwnedSlice(a);
}

/// The ids file, or status 125 after printing `out of memory`.
fn idsOrStatus(a: Allocator, uid: linux.uid_t, gid: linux.gid_t, groups: []const linux.gid_t) TextOrStatus {
    const text = guestIds(a, uid, gid, groups) catch {
        err("out of memory", .{});
        return .{ .status = status_failed };
    };
    return .{ .text = text };
}

/// `result`, or status 125 after printing `out of memory`.
fn oomStatus(comptime T: type, result: anyerror!T) union(enum) { value: T, status: u8 } {
    if (result) |value| {
        return .{ .value = value };
    } else |e| {
        if (e == error.OutOfMemory) err("out of memory", .{}) else err("{s}", .{@errorName(e)});
        return .{ .status = status_failed };
    }
}

/// The value from `oomStatus`, or null when that call returned 125.
fn oomTake(comptime T: type, result: anyerror!T) ?T {
    return switch (oomStatus(T, result)) {
        .status => null,
        .value => |value| value,
    };
}

/// Drop each path that lies inside another one in the list, and repeats;
/// sorted shortest first so that a parent is mounted before its children
/// would be.
pub fn dedupePaths(a: Allocator, paths: []const []const u8) Allocator.Error![]const []const u8 {
    const sorted = try a.dupe([]const u8, paths);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            if (x.len != y.len) return x.len < y.len;
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var keep: std.ArrayList([]const u8) = .empty;
    outer: for (sorted) |p| {
        for (keep.items) |k| {
            if (std.mem.eql(u8, k, p)) continue :outer;
            if (std.mem.startsWith(u8, p, k) and p.len > k.len and (p[k.len] == '/' or std.mem.eql(u8, k, "/"))) continue :outer;
        }
        try keep.append(a, p);
    }
    return keep.toOwnedSlice(a);
}

/// Environment variables the command receives in the guest.
pub fn envForwarded(name: []const u8) bool {
    if (!common.env.validName(name)) return false;
    const exact = [_][]const u8{
        "PATH",       "HOME",          "USER",      "LOGNAME",        "LANG",            "TERM",          "TZ",                "TMPDIR",
        "MODULEPATH", "LOADEDMODULES", "_LMFILES_", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "SOURCE_DATE_EPOCH", "WORKING_DIR",
    };
    for (exact) |e| if (std.mem.eql(u8, name, e)) return true;
    const prefixes = [_][]const u8{ "LC_", "LMOD", "EASYBUILD_", "EESSI_", "EB_", "SLURM_" };
    if (std.mem.startsWith(u8, name, "EB_LOCAL_VM_")) return false;
    for (prefixes) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

/// The variables whose values name directories the command writes.
pub const writable_vars = [_][]const u8{
    "HOME",                  "TMPDIR",                "XDG_CACHE_HOME",       "WORKING_DIR",              "EASYBUILD_PREFIX",
    "EASYBUILD_BUILDPATH",   "EASYBUILD_INSTALLPATH", "EASYBUILD_SOURCEPATH", "EASYBUILD_REPOSITORYPATH", "EESSI_USER_INSTALL",
    "EESSI_PROJECT_INSTALL", "EESSI_SITE_INSTALL",
};

/// `s` in single quotes for a POSIX shell.
pub fn shellQuote(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '\'');
    for (s) |c| {
        if (c == '\'') {
            try out.appendSlice(a, "'\\''");
        } else try out.append(a, c);
    }
    try out.append(a, '\'');
    return out.toOwnedSlice(a);
}

/// The values the job document carries for the CPU check and the command.
pub const Job = struct {
    /// The job directory as the command sees it.
    dir: []const u8,
    cwd: []const u8,
    t: *const Target,
    eessi_version: []const u8,
    allow_archspec_mismatch: bool,
    gcc_bin: []const u8 = "",
    /// Name and value of every variable the command receives.
    env: []const [2][]const u8,
    command: []const []const u8,
};

/// The job document the guest reads: the environment, the working directory and the command.
pub fn jobDocument(a: Allocator, j: Job) error{ BadEnv, OutOfMemory }![]u8 {
    const arch = @tagName(j.t.arch);
    const pairs = [_][2][]const u8{
        .{ "EBVM_DIR", j.dir },
        .{ "EBVM_ARCH", arch },
        .{ "EBVM_TARGET", j.t.name },
        .{ "EBVM_VENDOR", j.t.vendor },
        .{ "EBVM_ARCHSPEC", j.t.archspec },
        .{ "EBVM_GCC", j.t.gcc },
        .{ "EBVM_EESSI_VERSION", j.eessi_version },
        .{ "EBVM_ALLOW_ARCHSPEC", if (j.allow_archspec_mismatch) "1" else "0" },
        .{ "EBVM_GCC_BIN", j.gcc_bin },
    };
    return vmguest.encodeJob(a, j.env, &pairs, j.cwd, j.command);
}

/// `eb-local __vm-guest JOB`: the guest setup, then COMMAND.
pub fn runGuest(a: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    return vmguest.run(a, env, args);
}

/// What the guest left in the job directory.
pub const Outcome = struct {
    /// The `refused` file, when the verification refused.
    refused: ?[]const u8 = null,
    /// The `status` file, when the guest init wrote one.
    status: ?[]const u8 = null,
};

/// The helper's exit status for what the guest reported. A refusal is 126
/// whatever else exists; a command's own status passes through; no report is
/// a VM failure.
pub fn exitStatus(o: Outcome) u8 {
    if (o.refused != null) return status_unverified;
    const text = std.mem.trim(u8, o.status orelse return status_failed, " \t\r\n");
    const n = std.fmt.parseInt(u16, text, 10) catch return status_failed;
    if (n > 255) return status_failed;
    return @intCast(n);
}

/// The status of a process the helper waited for: its exit code, or 128 plus
/// the signal.
pub fn termStatus(raw: u32) u8 {
    if (linux.W.IFEXITED(raw)) return linux.W.EXITSTATUS(raw);
    if (linux.W.IFSIGNALED(raw)) return @intCast(128 + @as(u32, @backingInt(linux.W.TERMSIG(raw))));
    return status_failed;
}

fn err(comptime fmt: []const u8, args: anytype) void {
    cli.err("eb-local: vm-run: " ++ fmt ++ "\n", args);
}

fn readSmall(a: Allocator, path: []const u8) ?[]u8 {
    const fd = sys.openat(fsx.cwd, path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch return null;
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch return null;
    if (!st.isReg()) return null;
    return fsx.readAll(a, fd, 1 << 20) catch null;
}

/// A regular file `name` in the directory `dir`, at most one mebibyte. The
/// guest writes these files, so a symbolic link is not followed and a FIFO
/// or a device is not read. Null for anything else.
fn readSmallAt(a: Allocator, dir: fsx.fd_t, name: []const u8) ?[]u8 {
    const fd = sys.openat(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true }, 0) catch return null;
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch return null;
    if (!st.isReg()) return null;
    return fsx.readAll(a, fd, 1 << 20) catch null;
}

/// Bytes of a failed guest's `console.log` printed after its path.
const console_tail_len: usize = 2000;

/// The last `console_tail_len` bytes of a regular file, or the whole file
/// when it is shorter. The read starts at the end, so a console log past
/// the one mebibyte `readSmall` accepts still yields its tail. Null when
/// the file cannot be read.
fn consoleTail(a: Allocator, path: []const u8) ?[]u8 {
    const fd = sys.openat(fsx.cwd, path, .{}, 0) catch return null;
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch return null;
    if (!st.isReg()) return null;
    const take: usize = if (st.size > console_tail_len) console_tail_len else @intCast(st.size);
    const offset: linux.off_t = if (st.size > console_tail_len) -@as(linux.off_t, @intCast(console_tail_len)) else 0;
    const whence: u32 = if (st.size > console_tail_len) linux.SEEK.END else linux.SEEK.SET;
    _ = sys.call(linux.lseek, .{ fd, offset, whence }) catch return null;
    const buf = a.alloc(u8, take) catch return null;
    var got: usize = 0;
    while (got < take) {
        const n = sys.read(fd, buf[got..]) catch {
            a.free(buf);
            return null;
        };
        if (n == 0) break;
        got += n;
    }
    if (got == take) return buf;
    const exact = a.dupe(u8, buf[0..got]) catch {
        a.free(buf);
        return null;
    };
    a.free(buf);
    return exact;
}

fn writeFile(path: []const u8, bytes: []const u8, mode: linux.mode_t) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, mode);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
    try sys.fchmod(fd, mode);
}

/// Create `name` in the directory `dir` and write `bytes`. The name must
/// not exist, and a symbolic link there is not followed, so the bytes land
/// in the directory the descriptor names whatever its path has become.
fn writeFileAt(dir: fsx.fd_t, name: []const u8, bytes: []const u8, mode: linux.mode_t) !void {
    const fd = try sys.openat(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, mode);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
    try sys.fchmod(fd, mode);
}

fn isDir(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.isDir();
}

fn executable(a: Allocator, path: []const u8) bool {
    const z = a.dupeSentinel(u8, path, 0) catch return false;
    return linux.errno(linux.access(z.ptr, 1)) == .SUCCESS;
}

/// An executable `name`: in `EB_LOCAL_QEMU_DIR` when that is set and holds
/// it, then in PATH, then in the usual places a distribution puts it.
fn locate(a: Allocator, env: *const std.process.Environ.Map, name: []const u8, extra: []const []const u8) ?[]const u8 {
    if (env.get("EB_LOCAL_QEMU_DIR")) |d| if (d.len > 0) {
        const p = std.fs.path.join(a, &.{ d, name }) catch return null;
        if (executable(a, p)) return p;
    };
    if (env.get("PATH")) |path| {
        if (proc.which(a, name, path) catch null) |p| return p;
    }
    for (extra) |d| {
        const p = std.fs.path.join(a, &.{ d, name }) catch return null;
        if (executable(a, p)) return p;
    }
    return null;
}

fn cpuCount() u32 {
    var set: linux.cpu_set_t = undefined;
    if (linux.errno(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &set)) != .SUCCESS) return 1;
    return @max(linux.CPU_COUNT(set), 1);
}

fn kernelPath(a: Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("EB_LOCAL_VM_KERNEL")) |k| if (k.len > 0) {
        const fd = sys.openat(fsx.cwd, k, .{}, 0) catch return null;
        sys.close(fd);
        return k;
    };
    var uts: linux.utsname = undefined;
    if (linux.errno(linux.uname(&uts)) != .SUCCESS) return null;
    const rel = std.mem.sliceTo(&uts.release, 0);
    const cands = [_][]const u8{
        std.fmt.allocPrint(a, "/lib/modules/{s}/vmlinuz", .{rel}) catch return null,
        std.fmt.allocPrint(a, "/boot/vmlinuz-{s}", .{rel}) catch return null,
        "/boot/vmlinuz",
    };
    for (cands) |p| {
        const fd = sys.openat(fsx.cwd, p, .{}, 0) catch continue;
        sys.close(fd);
        return p;
    }
    return null;
}

const Spawned = struct { pid: linux.pid_t };

fn spawn(a: Allocator, argv: []const []const u8, envp: proc.Envp) !Spawned {
    return spawnKeep(a, argv, envp, &.{});
}

/// `keep` has `CLOEXEC` cleared in the child, so the new program inherits
/// those descriptors. The parent leaves `CLOEXEC` set.
fn spawnKeep(a: Allocator, argv: []const []const u8, envp: proc.Envp, keep: []const linux.fd_t) !Spawned {
    const zargv = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |x, i| zargv[i] = (try a.dupeSentinel(u8, x, 0)).ptr;
    const rc = linux.fork();
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => return error.SpawnFailed,
    }
    if (rc == 0) {
        for (keep) |fd| clearCloexec(fd);
        // A child does not outlive the helper.
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
        _ = linux.execve(zargv[0].?, zargv.ptr, envp);
        cli.err("eb-local: vm-run: cannot run {s}\n", .{argv[0]});
        linux.exit_group(127);
    }
    return .{ .pid = @intCast(rc) };
}

fn clearCloexec(fd: linux.fd_t) void {
    const got = linux.fcntl(fd, linux.F.GETFD, 0);
    if (linux.errno(got) != .SUCCESS) return;
    _ = linux.fcntl(fd, linux.F.SETFD, got & ~@as(usize, linux.FD_CLOEXEC));
}

fn cloexecSet(fd: linux.fd_t) bool {
    const got = linux.fcntl(fd, linux.F.GETFD, 0);
    return linux.errno(got) == .SUCCESS and (got & linux.FD_CLOEXEC) != 0;
}

fn statMatches(path: []const u8, want: fsx.Stat) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.dev == want.dev and st.ino == want.ino;
}

const statfs_word = @Int(.signed, @bitSizeOf(usize));
const statfs_uword = @Int(.unsigned, @bitSizeOf(usize));

/// Native `fstatfs` layout. Each `statfs` word is the target word.
const KernelStatfs = extern struct {
    f_type: statfs_word,
    f_bsize: statfs_word,
    f_blocks: statfs_uword,
    f_bfree: statfs_uword,
    f_bavail: statfs_uword,
    f_files: statfs_uword,
    f_ffree: statfs_uword,
    f_fsid: [2]i32,
    f_namelen: statfs_word,
    f_frsize: statfs_word,
    f_flags: statfs_word,
    f_spare: [4]statfs_word,
};

const tmpfs_magic: statfs_word = 0x01021994;

fn isTmpfs(fd: linux.fd_t) bool {
    var st: KernelStatfs = std.mem.zeroes(KernelStatfs);
    const rc = linux.syscall2(
        .fstatfs,
        @as(linux.syscall_arg_t, @intCast(@as(u32, @bitCast(fd)))),
        @as(linux.syscall_arg_t, @intCast(@intFromPtr(&st))),
    );
    return linux.errno(rc) == .SUCCESS and st.f_type == tmpfs_magic;
}

fn mountRecursive(source: [*:0]const u8, target: [*:0]const u8) bool {
    return linux.errno(linux.mount(source, target, null, linux.MS.BIND | linux.MS.REC, 0)) == .SUCCESS;
}

const PinLeaf = struct {
    parent: linux.fd_t,
    close_parent: bool,
};

/// Create every component of absolute `pin_path` as a directory on the
/// tmpfs `tmp`. The returned descriptor is the parent of the final
/// component. `leaf` receives that component's name.
fn makePinTree(tmp: linux.fd_t, pin_path: []const u8, leaf: *[256:0]u8) ?PinLeaf {
    if (pin_path.len < 2 or pin_path[0] != '/') return null;
    var cur = tmp;
    var owned = false;
    var i: usize = 0;
    while (i < pin_path.len and pin_path[i] == '/') i += 1;
    while (i < pin_path.len) {
        const start = i;
        while (i < pin_path.len and pin_path[i] != '/') i += 1;
        const comp = pin_path[start..i];
        while (i < pin_path.len and pin_path[i] == '/') i += 1;
        const last = i >= pin_path.len;
        if (comp.len == 0 or comp.len >= leaf.len or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            if (owned) sys.close(cur);
            return null;
        }
        var name_buf: [sys.path_max:0]u8 = undefined;
        const name_z = sys.z(&name_buf, comp) catch {
            if (owned) sys.close(cur);
            return null;
        };
        const made = linux.mkdirat(cur, name_z.ptr, 0o700);
        const me = linux.errno(made);
        if (me != .SUCCESS and me != .EXIST) {
            if (owned) sys.close(cur);
            return null;
        }
        if (last) {
            @memcpy(leaf[0..comp.len], comp);
            leaf[comp.len] = 0;
            return .{ .parent = cur, .close_parent = owned };
        }
        const next = sys.openat(cur, comp, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch {
            if (owned) sys.close(cur);
            return null;
        };
        if (owned) sys.close(cur);
        cur = next;
        owned = true;
    }
    if (owned) sys.close(cur);
    return null;
}

/// Bind `share` onto `leaf` relative to `parent`. A direct bind of
/// `/proc/self/fd/N` is attempted first. Where that symlink is rejected,
/// `fsx.realpathFd` supplies the path. The bind is recursive, so a mount
/// nested in the share stays visible, and it is kept only when its device
/// and inode match `share`.
fn bindVerified(share: linux.fd_t, parent: linux.fd_t, leaf: [*:0]const u8) bool {
    const want = fsx.fstat(share) catch return false;
    if (linux.errno(linux.fchdir(parent)) != .SUCCESS) return false;
    const leaf_path = std.mem.span(leaf);
    var proc_buf: [64:0]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&proc_buf, "/proc/self/fd/{d}", .{share}, 0)) |link| {
        if (mountRecursive(link.ptr, leaf)) {
            if (statMatches(leaf_path, want)) return true;
            _ = linux.umount2(leaf, linux.MNT.DETACH);
        }
    } else |_| {}
    var tries: u8 = 0;
    while (tries < 8) : (tries += 1) {
        var path_buf: [sys.path_max]u8 = undefined;
        const linked = fsx.realpathFd(share, &path_buf) catch continue;
        var link_buf: [sys.path_max:0]u8 = undefined;
        const link_z = sys.z(&link_buf, linked) catch return false;
        if (!mountRecursive(link_z.ptr, leaf)) continue;
        if (statMatches(leaf_path, want)) return true;
        if (linux.errno(linux.umount2(leaf, linux.MNT.DETACH)) != .SUCCESS) return false;
    }
    return false;
}

fn bindOldTree(name: []const u8) bool {
    var src: [64:0]u8 = undefined;
    var dst: [64:0]u8 = undefined;
    const src_z = std.fmt.bufPrintSentinel(&src, "{s}/{s}", .{ pinned_old_root, name }, 0) catch return false;
    const dst_z = std.fmt.bufPrintSentinel(&dst, "/{s}", .{name}, 0) catch return false;
    if (fsx.statAt(fsx.cwd, src_z, true)) |_| {} else |_| return true;
    if (fsx.statAt(fsx.cwd, dst_z, false)) |_| return true else |_| {}
    if (linux.errno(linux.mkdirat(linux.AT.FDCWD, dst_z.ptr, 0o755)) != .SUCCESS) return false;
    return mountRecursive(src_z.ptr, dst_z.ptr);
}

/// Bind the runtime directories virtiofsd needs from the previous root.
/// A component that already exists on the tmpfs is left alone, so the pin
/// path is not covered. `/proc` is the previous proc, not a new one.
fn exposeRuntime() bool {
    const made = linux.mkdirat(linux.AT.FDCWD, "/proc", 0o555);
    const me = linux.errno(made);
    if (me != .SUCCESS and me != .EXIST) return false;
    var proc_src: [16:0]u8 = undefined;
    const proc_z = std.fmt.bufPrintSentinel(&proc_src, "{s}/proc", .{pinned_old_root}, 0) catch return false;
    if (!mountRecursive(proc_z.ptr, "/proc")) return false;
    const names = [_][]const u8{ "usr", "lib", "lib64", "bin", "sbin", "dev", "etc" };
    for (names) |name| if (!bindOldTree(name)) return false;
    return true;
}

fn pivotTmpfs(tmp: linux.fd_t) bool {
    if (linux.errno(linux.fchdir(tmp)) != .SUCCESS) return false;
    if (linux.errno(linux.pivot_root(".", "old")) != .SUCCESS) return false;
    if (linux.errno(linux.chdir("/")) != .SUCCESS) return false;
    return exposeRuntime();
}

fn hostOld(buf: *[sys.path_max]u8, path: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}", .{ pinned_old_root, path }) catch null;
}

fn pathExists(path: []const u8) bool {
    return if (fsx.statAt(fsx.cwd, path, false)) |_| true else |_| false;
}

/// `PT_INTERP` of an ELF file of either class and byte order, read through
/// `elfinfo` while `path` still resolves on the host. A static file, a file
/// that is not ELF and a loader path that is not absolute or does not fit
/// `buf` give null. The slice points at `buf`.
fn readInterpreter(path: []const u8, buf: []u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    const fd = sys.openat(fsx.cwd, path, .{}, 0) catch return null;
    defer sys.close(fd);
    const mapped = elfinfo.mapFile(std.heap.page_allocator, fd, std.math.maxInt(usize)) catch return null;
    defer mapped.deinit();
    const img = elfinfo.Image.parse(mapped.bytes) catch return null;
    const interp = (img.interpreter() catch return null) orelse return null;
    if (interp.len == 0 or interp[0] != '/' or interp.len >= buf.len) return null;
    @memcpy(buf[0..interp.len], interp);
    return buf[0..interp.len];
}

/// `mount_setattr`'s attribute block. `attr_set` carries `MOUNT_ATTR_RDONLY`.
const MountAttr = extern struct {
    attr_set: u64 = 0,
    attr_clr: u64 = 0,
    propagation: u64 = 0,
    userns_fd: u64 = 0,
};

/// Bind `src` onto `dst` when the two paths differ. Then mark every mount
/// at and under `dst` read-only. `mount_setattr` takes `AT_FDCWD`, `dst`,
/// `AT_RECURSIVE` and a `mount_attr` whose `attr_set` is `MOUNT_ATTR_RDONLY`.
/// The call passes a path, so the flags omit `AT_EMPTY_PATH`. `ENOSYS`
/// remounts each of those mounts from `/proc/self/mountinfo` with
/// `MS_BIND|MS_REMOUNT|MS_RDONLY`, and keeps `nosuid`, `nodev` and
/// `noexec` from that mount's options. Any other failure returns false,
/// and the caller fails the pin.
fn bindReadonly(src: [*:0]const u8, dst: [*:0]const u8) bool {
    const same = std.mem.eql(u8, std.mem.span(src), std.mem.span(dst));
    if (!same and !mountRecursive(src, dst)) return false;
    const marked = switch (setattrReadonly(dst)) {
        .ok => true,
        .enosys => remountTreeReadonly(dst),
        .fail => false,
    };
    if (marked) return true;
    if (!same) _ = linux.umount2(dst, linux.MNT.DETACH);
    return false;
}

const SetattrReadonly = enum { ok, enosys, fail };

/// `mount_setattr` on `dst` with `AT_RECURSIVE`. A test build can force
/// `ENOSYS` or `EPERM` through `EB_LOCAL_TEST_MOUNT_SETATTR`.
fn setattrReadonly(dst: [*:0]const u8) SetattrReadonly {
    const forced = forcedMountSetattr();
    var attr: MountAttr = .{ .attr_set = 1 };
    const rc: u64 = if (forced) |e|
        @bitCast(-@as(i64, @backingInt(e)))
    else
        linux.syscall5(
            .mount_setattr,
            @as(u32, @bitCast(@as(i32, linux.AT.FDCWD))),
            @intFromPtr(dst),
            linux.AT.RECURSIVE,
            @intFromPtr(&attr),
            @sizeOf(MountAttr),
        );
    return switch (linux.errno(rc)) {
        .SUCCESS => .ok,
        .NOSYS => .enosys,
        else => .fail,
    };
}

fn mountSetattrForce() *?linux.E {
    const Slot = struct {
        var value: ?linux.E = null;
    };
    return &Slot.value;
}

/// `EB_LOCAL_TEST_MOUNT_SETATTR` in a test build: `ENOSYS` or `EPERM`.
/// The unit test sets the slot in the child. A process that already has
/// the variable set is read from `/proc/self/environ`.
fn forcedMountSetattr() ?linux.E {
    if (comptime !(builtin.is_test or build_options.test_ops)) return null;
    if (mountSetattrForce().*) |forced| return forced;
    return environMountSetattr();
}

fn environMountSetattr() ?linux.E {
    const key = "EB_LOCAL_TEST_MOUNT_SETATTR=";
    const fd = sys.openat(fsx.cwd, "/proc/self/environ", .{}, 0) catch return null;
    defer sys.close(fd);
    var matched: usize = 0;
    var copying = false;
    var value: [16]u8 = undefined;
    var value_len: usize = 0;
    while (true) {
        var chunk: [1024]u8 = undefined;
        const n = linux.read(fd, &chunk, chunk.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return null,
        }
        if (n == 0) return null;
        for (chunk[0..n]) |b| {
            if (copying) {
                if (b == 0) {
                    if (std.mem.eql(u8, value[0..value_len], "ENOSYS")) return .NOSYS;
                    if (std.mem.eql(u8, value[0..value_len], "EPERM")) return .PERM;
                    return null;
                }
                if (value_len >= value.len) return null;
                value[value_len] = b;
                value_len += 1;
                continue;
            }
            if (b == 0) {
                matched = 0;
                continue;
            }
            if (matched < key.len and b == key[matched]) {
                matched += 1;
                if (matched == key.len) {
                    copying = true;
                    value_len = 0;
                }
            } else matched = if (b == key[0]) 1 else 0;
        }
    }
}

/// Remount every mount at and under `dst`. `dst` itself has to appear in
/// `/proc/self/mountinfo`. A missing leaf or a failed remount is a failure.
fn remountTreeReadonly(dst: [*:0]const u8) bool {
    var canon_buf: [sys.path_max]u8 = undefined;
    const abs = fsx.realpath(fsx.cwd, std.mem.span(dst), &canon_buf) catch return false;
    const mi = sys.openat(fsx.cwd, "/proc/self/mountinfo", .{}, 0) catch return false;
    defer sys.close(mi);
    var acc: [8192]u8 = undefined;
    var acc_len: usize = 0;
    var chunk: [4096]u8 = undefined;
    var saw_leaf = false;
    while (true) {
        const n = linux.read(mi, &chunk, chunk.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return false,
        }
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const rest = chunk[off..n];
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const piece = if (nl) |rel| rest[0..rel] else rest;
            if (acc_len + piece.len > acc.len) return false;
            @memcpy(acc[acc_len..][0..piece.len], piece);
            acc_len += piece.len;
            if (nl == null) break;
            if (!remountMountinfoLine(acc[0..acc_len], abs, &saw_leaf)) return false;
            acc_len = 0;
            off += nl.? + 1;
        }
    }
    if (acc_len > 0 and !remountMountinfoLine(acc[0..acc_len], abs, &saw_leaf)) return false;
    return saw_leaf;
}

fn remountMountinfoLine(line: []const u8, abs: []const u8, saw_leaf: *bool) bool {
    if (line.len == 0) return true;
    const point_raw = mountinfoField(line, 4) orelse return false;
    var plain: [sys.path_max]u8 = undefined;
    const point = mount_table.unescapeInto(point_raw, &plain) orelse return false;
    if (!storage.under(point, abs)) return true;
    if (std.mem.eql(u8, point, abs)) saw_leaf.* = true;
    const opts = mountinfoField(line, 5) orelse return false;
    return remountReadonly(point, opts);
}

fn mountinfoField(line: []const u8, index: usize) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    var i: usize = 0;
    while (it.next()) |field| {
        if (i == index) return field;
        i += 1;
    }
    return null;
}

fn remountReadonly(point: []const u8, opts: []const u8) bool {
    var zbuf: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zbuf, point) catch return false;
    var flags: u32 = linux.MS.BIND | linux.MS.REMOUNT | linux.MS.RDONLY;
    if (storage.hasMountOption(opts, "nosuid")) flags |= linux.MS.NOSUID;
    if (storage.hasMountOption(opts, "nodev")) flags |= linux.MS.NODEV;
    if (storage.hasMountOption(opts, "noexec")) flags |= linux.MS.NOEXEC;
    return linux.errno(linux.mount(null, z.ptr, null, flags, 0)) == .SUCCESS;
}

/// True when binding `prefix` would mount on `pin` or on a parent of it.
fn overlapsPin(prefix: []const u8, pin: []const u8) bool {
    if (pin.len == 0 or prefix.len == 0) return false;
    if (std.mem.startsWith(u8, pin, prefix) and (pin.len == prefix.len or pin[prefix.len] == '/')) return true;
    if (std.mem.startsWith(u8, prefix, pin) and (prefix.len == pin.len or prefix[pin.len] == '/')) return true;
    return false;
}

fn bindNewMount(prefix: []const u8) bool {
    var src_buf: [sys.path_max:0]u8 = undefined;
    var dst_buf: [sys.path_max:0]u8 = undefined;
    const src = std.fmt.bufPrintSentinel(&src_buf, "{s}{s}", .{ pinned_old_root, prefix }, 0) catch return false;
    const dst = sys.z(&dst_buf, prefix) catch return false;
    if (pathExists(prefix) or !pathExists(src)) return pathExists(prefix);
    if (isDir(src)) {
        if (linux.errno(linux.mkdirat(linux.AT.FDCWD, dst.ptr, 0o755)) != .SUCCESS) return false;
    } else {
        const created = sys.openat(fsx.cwd, prefix, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644) catch return false;
        sys.close(created);
    }
    return bindReadonly(src.ptr, dst.ptr);
}

/// After `pivot_root`, walk absolute `path`. At the first component that
/// is missing on the new root, bind that subtree from `pinned_old_root`,
/// read-only. An existing directory is left in place, so the pin is never
/// covered. `.` and `..` stop the walk. A path that is not absolute is
/// left for `execve`.
fn bindMissingSubtree(path: []const u8, pin: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return true;
    if (std.mem.eql(u8, path, pinned_old_root) or std.mem.startsWith(u8, path, pinned_old_root ++ "/")) return true;
    var i: usize = 0;
    while (i < path.len and path[i] == '/') i += 1;
    while (i < path.len) {
        const start = i;
        while (i < path.len and path[i] != '/') i += 1;
        const comp = path[start..i];
        while (i < path.len and path[i] == '/') i += 1;
        if (comp.len == 0) continue;
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
        const prefix = path[0 .. start + comp.len];
        if (pathExists(prefix)) continue;
        if (overlapsPin(prefix, pin)) return true;
        return bindNewMount(prefix);
    }
    return true;
}

/// `child` strictly inside `parent`, as a relative path. The parent `/`
/// yields the remainder of `child` without its leading slash.
fn pathInside(parent: []const u8, child: []const u8) ?[]const u8 {
    if (parent.len == 0 or child.len == 0 or child[0] != '/') return null;
    if (std.mem.eql(u8, parent, "/")) return if (child.len > 1) child[1..] else null;
    if (child.len <= parent.len + 1 or child[parent.len] != '/') return null;
    if (!std.mem.startsWith(u8, child, parent)) return null;
    return child[parent.len + 1 ..];
}

/// The recursive bind copies a tmpfs that sits inside the share. Detach
/// that copy before `pivot_root`. For the job directory the relative path
/// is `pin`. For the host root it is the job directory's `pin` path. A
/// share that does not contain the mount point stays as it is. `cwd` is
/// the parent of `leaf`.
fn detachNestedTmpfs(leaf: [*:0]const u8, share: linux.fd_t, mount_point: []const u8) bool {
    var share_buf: [sys.path_max]u8 = undefined;
    const share_path = fsx.realpathFd(share, &share_buf) catch return false;
    const rel = pathInside(share_path, mount_point) orelse return true;
    var nested: [sys.path_max:0]u8 = undefined;
    const nested_z = std.fmt.bufPrintSentinel(&nested, "{s}/{s}", .{ std.mem.span(leaf), rel }, 0) catch return false;
    return linux.errno(linux.umount2(nested_z.ptr, linux.MNT.DETACH)) == .SUCCESS;
}

/// Bind `fd` onto `pin_path` and make that private tmpfs the root. The
/// caller has already entered an unprivileged user and mount namespace and
/// had its id map written. The tmpfs is mounted on the parent of
/// `pin_path` when that parent is a directory. Otherwise it is mounted on
/// `host_mount` when that is a directory, and otherwise on a directory
/// this function creates under `/tmp` and removes after `pivot_root`.
/// Every component of `pin_path` is then created on that tmpfs. The bind
/// is recursive and is kept only when its device and inode match `fd`.
/// A tmpfs mount point inside that tree is detached before `pivot_root`.
/// A read-only share then marks the pin and every mount under it read-only
/// through `bindReadonly`. The tmpfs root stays writable. A write through
/// the pin or through any mount under it returns `EROFS`. `pivot_root`
/// uses the tmpfs descriptor,
/// so `--shared-dir` does not walk the host tree. The previous root stays
/// at `pinned_old_root` for the socket. A mismatch is not passed on.
fn mountPinned(fd: linux.fd_t, pin_path: []const u8, readonly: bool) bool {
    const host_mount = pinned_host_mount;
    if (pin_path.len < 2 or pin_path[0] != '/' or std.mem.indexOfScalar(u8, pin_path, 0) != null) return false;
    if (std.mem.eql(u8, pin_path, pinned_old_root) or std.mem.startsWith(u8, pin_path, pinned_old_root ++ "/")) return false;
    if (linux.errno(linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS) return false;
    const parent = std.fs.path.dirname(pin_path) orelse return false;
    var created_buf: [64:0]u8 = undefined;
    const created = !isDir(parent) and host_mount == null;
    const point: []const u8 = if (isDir(parent))
        parent
    else if (host_mount) |hm|
        if (isDir(hm)) hm else return false
    else blk: {
        var n: u32 = 0;
        while (n < 100) : (n += 1) {
            const name = std.fmt.bufPrintSentinel(&created_buf, "/tmp/ebvm.{d}.{d}", .{ linux.getpid(), n }, 0) catch return false;
            const me = linux.errno(linux.mkdirat(linux.AT.FDCWD, name.ptr, 0o700));
            if (me == .SUCCESS) break :blk name;
            if (me != .EXIST) return false;
        }
        return false;
    };
    var canon_buf: [sys.path_max]u8 = undefined;
    const point_canon = fsx.realpath(fsx.cwd, point, &canon_buf) catch return false;
    var point_buf: [sys.path_max:0]u8 = undefined;
    const point_z = sys.z(&point_buf, point) catch return false;
    if (linux.errno(linux.mount("tmpfs", point_z.ptr, "tmpfs", 0, 0)) != .SUCCESS) {
        if (created) _ = linux.rmdir(point_z.ptr);
        return false;
    }
    const tmp = sys.openat(fsx.cwd, point, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch return false;
    defer sys.close(tmp);
    if (!isTmpfs(tmp)) return false;
    if (linux.errno(linux.mkdirat(tmp, "old", 0o700)) != .SUCCESS) return false;
    var leaf: [256:0]u8 = undefined;
    const tree = makePinTree(tmp, pin_path, &leaf) orelse return false;
    defer if (tree.close_parent) sys.close(tree.parent);
    if (!bindVerified(fd, tree.parent, &leaf)) return false;
    if (!detachNestedTmpfs(&leaf, fd, point_canon)) return false;
    if (readonly and !bindReadonly(&leaf, &leaf)) return false;
    if (!pivotTmpfs(tmp)) return false;
    if (created) {
        var old_buf: [sys.path_max:0]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&old_buf, "{s}{s}", .{ pinned_old_root, point }, 0)) |old| {
            _ = linux.rmdir(old.ptr);
        } else |_| {}
    }
    return true;
}

fn writeIdMap(pid: linux.pid_t) bool {
    var pbuf: [64]u8 = undefined;
    var text: [64]u8 = undefined;
    const setgroups = std.fmt.bufPrint(&pbuf, "/proc/{d}/setgroups", .{pid}) catch return false;
    if (!writeText(setgroups, "deny")) return false;
    const uid = linux.getuid();
    const gid = linux.getgid();
    const uid_text = std.fmt.bufPrint(&text, "{d} {d} 1\n", .{ uid, uid }) catch return false;
    const uid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/uid_map", .{pid}) catch return false;
    if (!writeText(uid_map, uid_text)) return false;
    const gid_text = std.fmt.bufPrint(&text, "{d} {d} 1\n", .{ gid, gid }) catch return false;
    const gid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/gid_map", .{pid}) catch return false;
    return writeText(gid_map, gid_text);
}

const SpawnPinError = error{ PinFailed, ExecFailed, SpawnFailed, OutOfMemory };

/// Absolute host paths in these variables are opened after `pivot_root`,
/// so they are prefixed with `pinned_old_root`. `PATH` is not one of them:
/// the runtime directories are bind-mounted at their usual names.
const pinned_env_keys = [_][]const u8{
    "LD_PRELOAD",
    "LD_LIBRARY_PATH",
    "EBVM_PIN_LOG",
    "EBVM_PIN_READY",
    "EBVM_PIN_GO",
    "EBVM_PIN_SWAP_FROM",
    "EBVM_PIN_SWAP_TO",
    "EBVM_PIN_SWAP_EVIL",
};

fn prefixOldPath(a: Allocator, path: []const u8) Allocator.Error![]u8 {
    if (path.len == 0 or path[0] != '/') return a.dupe(u8, path);
    if (std.mem.eql(u8, path, pinned_old_root) or std.mem.startsWith(u8, path, pinned_old_root ++ "/")) return a.dupe(u8, path);
    return std.fmt.allocPrint(a, "{s}{s}", .{ pinned_old_root, path });
}

fn prefixOldList(a: Allocator, value: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, value, ':');
    var first = true;
    while (it.next()) |part| {
        if (!first) try out.append(a, ':');
        first = false;
        try out.appendSlice(a, try prefixOldPath(a, part));
    }
    return out.toOwnedSlice(a);
}

fn relocateEntry(a: Allocator, entry: []const u8) Allocator.Error![]const u8 {
    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return entry;
    const key = entry[0..eq];
    var listed = false;
    for (pinned_env_keys) |name| if (std.mem.eql(u8, key, name)) {
        listed = true;
    };
    if (!listed) return entry;
    const value = entry[eq + 1 ..];
    const moved = if (std.mem.eql(u8, key, "LD_PRELOAD") or std.mem.eql(u8, key, "LD_LIBRARY_PATH"))
        try prefixOldList(a, value)
    else
        try prefixOldPath(a, value);
    return std.fmt.allocPrint(a, "{s}={s}", .{ key, moved });
}

fn stripLoaderEnv(a: Allocator, envp: proc.Envp) Allocator.Error!proc.Envp {
    var n: usize = 0;
    while (envp[n] != null) n += 1;
    var kept: std.ArrayList([]const u8) = .empty;
    for (0..n) |i| {
        const entry = std.mem.span(envp[i].?);
        if (std.mem.startsWith(u8, entry, "LD_AUDIT=") or std.mem.startsWith(u8, entry, "LD_PROFILE=") or std.mem.startsWith(u8, entry, "LD_PRELOAD=")) continue;
        try kept.append(a, entry);
    }
    const out = try a.allocSentinel(?[*:0]const u8, kept.items.len, null);
    for (kept.items, 0..) |entry, i| out[i] = (try a.dupeSentinel(u8, entry, 0)).ptr;
    return out.ptr;
}

fn relocatePinnedEnv(a: Allocator, envp: proc.Envp) Allocator.Error!proc.Envp {
    var n: usize = 0;
    while (envp[n] != null) n += 1;
    var kept: std.ArrayList([]const u8) = .empty;
    for (0..n) |i| {
        const entry = std.mem.span(envp[i].?);
        if (std.mem.startsWith(u8, entry, "LD_AUDIT=") or std.mem.startsWith(u8, entry, "LD_PROFILE=")) continue;
        try kept.append(a, try relocateEntry(a, entry));
    }
    const out = try a.allocSentinel(?[*:0]const u8, kept.items.len, null);
    for (kept.items, 0..) |entry, i| out[i] = (try a.dupeSentinel(u8, entry, 0)).ptr;
    return out.ptr;
}

/// Fork virtiofsd. The child enters an unprivileged user and mount
/// namespace, bind-mounts `fd` onto `pin_path`, `pivot_root`s onto that
/// tmpfs, bind-mounts any missing prefix of the executable and of its
/// `PT_INTERP` from the previous root, and then executes the original
/// absolute path. `fd` stays `CLOEXEC` in the parent and in the child, so
/// the executed program and a later QEMU do not inherit it. The child does
/// not execute when the namespace, the bind or the pivot fails.
fn spawnPinned(a: Allocator, argv: []const []const u8, envp: proc.Envp, fd: linux.fd_t, pin_path: []const u8, readonly: bool) SpawnPinError!Spawned {
    const zargv = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |x, i| zargv[i] = (try a.dupeSentinel(u8, x, 0)).ptr;
    const child_env = try relocatePinnedEnv(a, envp);
    var ready: [2]i32 = undefined;
    var go: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.SpawnFailed;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) {
        _ = linux.close(ready[0]);
        _ = linux.close(ready[1]);
        return error.SpawnFailed;
    }
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) {
        _ = linux.close(ready[0]);
        _ = linux.close(ready[1]);
        _ = linux.close(go[0]);
        _ = linux.close(go[1]);
        return error.SpawnFailed;
    }
    if (rc == 0) {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
        if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) {
            putByte(ready[1], 'U');
            linux.exit_group(2);
        }
        putByte(ready[1], 'R');
        if (pipeByte(go[0]) != 'G') linux.exit_group(2);
        var interp_buf: [sys.path_max]u8 = undefined;
        const exe = std.mem.span(zargv[0].?);
        const interp = readInterpreter(exe, &interp_buf);
        if (!mountPinned(fd, pin_path, readonly)) {
            putByte(ready[1], 'F');
            linux.exit_group(2);
        }
        if (!bindMissingSubtree(exe, pin_path) or (if (interp) |p| !bindMissingSubtree(p, pin_path) else false)) {
            putByte(ready[1], 'E');
            linux.exit_group(127);
        }
        _ = linux.execve(zargv[0].?, zargv.ptr, child_env);
        putByte(ready[1], 'E');
        cli.err("eb-local: vm-run: cannot run {s}\n", .{argv[0]});
        linux.exit_group(127);
    }
    _ = linux.close(ready[1]);
    _ = linux.close(go[0]);
    const pid: linux.pid_t = @intCast(rc);
    const first = pipeByte(ready[0]);
    if (first != 'R') {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        _ = waitFor(pid);
        return error.PinFailed;
    }
    if (!writeIdMap(pid)) {
        putByte(go[1], 'X');
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        _ = waitFor(pid);
        return error.PinFailed;
    }
    putByte(go[1], 'G');
    const second = pipeByte(ready[0]);
    _ = linux.close(ready[0]);
    _ = linux.close(go[1]);
    if (second) |b| {
        _ = waitFor(pid);
        return if (b == 'E') error.ExecFailed else error.PinFailed;
    }
    var raw: i32 = 0;
    const waited = linux.wait4(pid, &raw, linux.W.NOHANG, null);
    if (linux.errno(waited) == .SUCCESS and waited != 0) return error.ExecFailed;
    return .{ .pid = pid };
}

fn waitFor(pid: linux.pid_t) u32 {
    var raw: i32 = 0;
    while (true) {
        const rc = linux.wait4(pid, &raw, 0, null);
        switch (linux.errno(rc)) {
            .SUCCESS => return @bitCast(raw),
            .INTR => continue,
            else => return 0xff00,
        }
    }
}

fn waitForSocket(path: []const u8) bool {
    var tries: u32 = 0;
    while (tries < 100) : (tries += 1) {
        if (fsx.statAt(fsx.cwd, path, true)) |_| return true else |_| {}
        var ts: linux.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
    return false;
}

/// True when `p` can be one field of a mounts line. A newline would split
/// that line, and a NUL byte would end the string. A carriage return
/// round-trips through the quoted field and the guest's read.
fn oneLinePath(p: []const u8) bool {
    return std.mem.indexOfAny(u8, p, "\n\x00") == null;
}

/// True when `p` is the filesystem root. `fsx.absPath` keeps two leading
/// slashes, and on Linux `//` is that same root.
fn isFilesystemRoot(p: []const u8) bool {
    return std.mem.eql(u8, p, "/") or std.mem.eql(u8, p, "//");
}

/// The absolute path a share mounts. A newline or a null byte (NUL) in
/// the raw path is `error.BadField` before `fsx.absPath` and before the
/// root check, so `..` cannot turn that byte into the root refusal. A
/// relative path and an absolute path are checked the same way. The
/// filesystem root, including `//` and any path that normalises to either,
/// is `error.RootShare` only when the raw path has neither byte. The root
/// test stats that normalised path, which is the path passed on. The same
/// device and inode as `/` is `error.RootShare`: a symbolic link to the
/// root, a chain of such links, `/proc/self/root` and a bind mount of `/`.
/// The inode alone is not compared, so the root of another file system
/// stays shareable. A stat failure leaves the path out of the root refusal. A carriage return is
/// kept.
fn resolvedMountPath(a: Allocator, p: []const u8) ![]u8 {
    if (!oneLinePath(p)) return error.BadField;
    const abs = try fsx.absPath(a, p);
    if (!oneLinePath(abs)) return error.BadField;
    if (isFilesystemRoot(abs)) return error.RootShare;
    const root = try fsx.statAt(fsx.cwd, "/", true);
    if (landsOnRoot(abs, root)) return error.RootShare;
    return abs;
}

/// True when a successful stat of `path` has the same device and inode as
/// `root`. Every stat error is false, so the caller can skip the path.
fn landsOnRoot(path: []const u8, root: fsx.Stat) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.dev == root.dev and st.ino == root.ino;
}

/// The directories to mount writable: the working directory, the caller's
/// `--share`s and the directories its environment names, each only when
/// it exists and no wider share contains it. A relative path is resolved
/// the same way as `--share-ro`. A newline or a null byte (NUL) in the
/// raw path is `error.BadField` before the root check, for a relative path
/// and for an absolute path. The absolute path is what is mounted. A path
/// that is the filesystem root, or whose normalised path has the same
/// device and inode as `/`, is `error.RootShare` and is not appended. A
/// stat failure leaves the path out of the root refusal. `isDir` skips a
/// missing component, a path through a file, a directory that cannot be
/// searched and a symbolic-link loop.
fn writableShares(a: Allocator, env: *const std.process.Environ.Map, cwd: []const u8, extra: []const []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(a, cwd);
    for (extra) |p| try list.append(a, p);
    for (writable_vars) |name| {
        const v = env.get(name) orelse continue;
        var it = std.mem.splitScalar(u8, v, ':');
        while (it.next()) |p| try list.append(a, p);
    }
    var ok: std.ArrayList([]const u8) = .empty;
    for (list.items) |p| {
        const abs = try resolvedMountPath(a, p);
        // Never append the root. `resolvedMountPath` already returns
        // `error.RootShare` for it; this keeps the root out of the set.
        if (isFilesystemRoot(abs)) return error.RootShare;
        // A missing component is skipped. `..` must not replace it with a
        // directory the raw path did not name.
        if (!isDir(p)) continue;
        try ok.append(a, abs);
    }
    return dedupePaths(a, ok.items);
}

/// Read-only `--share-ro` paths. A newline or a null byte (NUL) in the
/// raw path is an error before the root check, for a relative path and
/// for an absolute path, the same check as `writableShares`. A path whose
/// normalised stat is `/` is an error when the raw path has neither byte.
/// `isDir` skips a missing component, a path through a file, a directory
/// that cannot be searched and a symbolic-link loop, matching
/// `writableShares`. The value kept is the normalised path.
fn readOnlyShares(a: Allocator, paths: []const []const u8) ![]const []const u8 {
    var ok: std.ArrayList([]const u8) = .empty;
    for (paths) |p| {
        const abs = try resolvedMountPath(a, p);
        if (isFilesystemRoot(abs)) return error.RootShare;
        if (!isDir(p)) continue;
        try ok.append(a, abs);
    }
    return ok.toOwnedSlice(a);
}

/// Run `request` and return the helper's exit status.
pub fn run(a: Allocator, env: *const std.process.Environ.Map, cwd: []const u8, args: []const []const u8) u8 {
    const parsed = parseArgs(a, args) catch {
        err("out of memory", .{});
        return status_failed;
    };
    const req = switch (parsed) {
        .ok => |r| r,
        .bad => |m| {
            err("{s}", .{m});
            return status_refused;
        },
    };
    const t = find(req.target) orelse {
        var names: std.ArrayList(u8) = .empty;
        for (&targets) |*x| names.print(a, " {s}", .{x.name}) catch {};
        err("unknown target '{s}'; known:{s}", .{ req.target, names.items });
        return status_refused;
    };
    const chosen = oomTake(Plan, plan(a, t, req.mode, host_arch)) orelse return status_failed;
    switch (chosen) {
        .refused => |why| {
            err("{s} under --mode {s}: {s}", .{ t.name, @tagName(req.mode), why });
            return status_refused;
        },
        .kvm => |cpu| return runKvm(a, env, cwd, req, t, cpu),
        .tcg => |cpu| return runTcg(a, env, cwd, req, t, cpu),
    }
}

fn eessiVersion(env: *const std.process.Environ.Map) []const u8 {
    if (env.get("EESSI_VERSION")) |v| if (v.len > 0) return v;
    return "2026.06";
}

/// True when `v` can be the one directory name under
/// `/cvmfs/software.eessi.io/versions` that the helper and the guest build
/// their paths from: letters, digits, `.`, `_` and `-`, and neither `.`
/// nor `..`.
fn versionName(v: []const u8) bool {
    if (v.len == 0 or std.mem.eql(u8, v, ".") or std.mem.eql(u8, v, "..")) return false;
    for (v) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

/// Status 2 after one line when `EESSI_VERSION` is not a `versionName`,
/// else null.
fn versionRefused(env: *const std.process.Environ.Map) ?u8 {
    const v = eessiVersion(env);
    if (versionName(v)) return null;
    err("EESSI_VERSION is not a version name: it takes letters, digits, '.', '_' and '-'", .{});
    return status_refused;
}

/// True when `repo` is one directory name under `/cvmfs`. A newline or a
/// null byte is left for `mountsFile`, which refuses it with its own line.
fn repoName(repo: []const u8) bool {
    if (repo.len == 0 or std.mem.eql(u8, repo, ".") or std.mem.eql(u8, repo, "..")) return false;
    return std.mem.indexOfScalar(u8, repo, '/') == null;
}

/// `MemTotal` of a `/proc/meminfo` text, in MiB.
fn memTotalMib(text: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemTotal:")) continue;
        var words = std.mem.tokenizeAny(u8, line["MemTotal:".len..], " \t");
        const kib = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        return kib / 1024;
    }
    return null;
}

/// Status 2 after one line when the guest would be given more memory than
/// the host has, else null. A host whose total cannot be read refuses
/// nothing.
fn memoryRefused(a: Allocator, memory_mib: u32) ?u8 {
    const text = readSmall(a, "/proc/meminfo") orelse return null;
    const total = memTotalMib(text) orelse return null;
    if (memory_mib <= total) return null;
    err("--memory {d} is more than the {d} MiB this host has", .{ memory_mib, total });
    return status_refused;
}

/// The job directory and an `O_PATH` descriptor of it. The caller closes
/// the descriptor.
const Rundir = struct { path: []const u8, fd: fsx.fd_t };

/// True when only the caller `uid` and root can rename or replace an entry
/// of the directory `dir`: `dir` without its symbolic links, and every
/// directory above it up to `/`, belongs to the caller or to root and is
/// not writable by group or others, a directory with the sticky bit
/// excepted. QEMU, virtiofsd and the guest reach the job directory by its
/// path, so whoever can rename a component of that path chooses the init
/// and the job document the guest reads with the caller's writable shares.
fn privateParent(dir: []const u8, uid: linux.uid_t) bool {
    var buf: [sys.path_max]u8 = undefined;
    var at: []const u8 = fsx.realpath(fsx.cwd, dir, &buf) catch return false;
    while (true) {
        const st = fsx.statAt(fsx.cwd, at, false) catch return false;
        if (!st.isDir()) return false;
        if (hook_trust.fault(st, uid, true) != null) return false;
        if (std.mem.eql(u8, at, "/")) return true;
        at = std.fs.path.dirname(at) orelse return true;
    }
}

/// Open the job directory `path` without following a symbolic link. Null
/// unless it is a directory of the caller `uid` with no permission for
/// group or others, which is what `fsx.mkdtemp` creates.
fn openRundir(path: []const u8, uid: linux.uid_t) ?fsx.fd_t {
    const fd = sys.openat(fsx.cwd, path, .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true }, 0) catch return null;
    const st = fsx.fstat(fd) catch {
        sys.close(fd);
        return null;
    };
    if (!st.isDir() or st.uid != uid or st.mode & 0o077 != 0) {
        sys.close(fd);
        return null;
    }
    return fd;
}

/// A directory for the job: `EB_LOCAL_VM_DIR`, TMPDIR, /var/tmp or /tmp.
/// Under KVM it must be on the root file system, which the guest boots from.
/// A candidate `privateParent` refuses is named on stderr and skipped. The
/// directory is created with mode 0700 and opened at once; every file the
/// helper writes or reads in it goes through that descriptor.
fn makeRundir(a: Allocator, env: *const std.process.Environ.Map, need_root_fs: bool) ?Rundir {
    const root_dev = (fsx.statAt(fsx.cwd, "/", true) catch return null).dev;
    const uid = linux.geteuid();
    var cands: std.ArrayList([]const u8) = .empty;
    if (env.get("EB_LOCAL_VM_DIR")) |d| if (d.len > 0) cands.append(a, d) catch return null;
    if (env.get("TMPDIR")) |d| if (d.len > 0) cands.append(a, d) catch return null;
    cands.append(a, "/var/tmp") catch return null;
    cands.append(a, "/tmp") catch return null;
    for (cands.items) |d| {
        const st = fsx.statAt(fsx.cwd, d, true) catch continue;
        if (!st.isDir()) continue;
        if (need_root_fs and st.dev != root_dev) continue;
        if (std.mem.indexOfAny(u8, d, " \t\n") != null) continue;
        if (!privateParent(d, uid)) {
            err("{s} is not used for the job directory: it, or a directory above it, belongs to another user or is writable by group or others without the sticky bit", .{d});
            continue;
        }
        const path = fsx.mkdtemp(a, d, "eb-local-vm.") catch continue;
        const fd = openRundir(path, uid) orelse {
            err("the job directory changed", .{});
            return null;
        };
        return .{ .path = path, .fd = fd };
    }
    return null;
}

fn forwardedEnv(a: Allocator, env: *const std.process.Environ.Map, path_override: ?[]const u8) ![]const [2][]const u8 {
    var out: std.ArrayList([2][]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (!envForwarded(name) or !common.env.validName(name)) continue;
        var value = kv.value_ptr.*;
        if (path_override) |p| if (std.mem.eql(u8, name, "PATH")) {
            value = p;
        };
        try out.append(a, .{ name, value });
    }
    return out.toOwnedSlice(a);
}

fn envBlock(a: Allocator, env: *const std.process.Environ.Map, extra: []const [2][]const u8) !proc.Envp {
    var b: common.env.Builder = .init(a);
    var it = env.iterator();
    while (it.next()) |kv| try b.set(kv.key_ptr.*, kv.value_ptr.*);
    for (extra) |kv| try b.set(kv[0], kv[1]);
    return b.envp();
}

/// True when `Builder.envp` returns `error.InvalidArgument` for this pair.
fn envRejected(name: []const u8, value: []const u8) bool {
    return name.len == 0 or std.mem.indexOfScalar(u8, name, '=') != null or std.mem.indexOfScalar(u8, name, 0) != null or std.mem.indexOfScalar(u8, value, 0) != null;
}

/// The first key `envBlock` refuses, in map order and then `extra`.
fn offendingEnvKey(env: *const std.process.Environ.Map, extra: []const [2][]const u8) ?[]const u8 {
    var it = env.iterator();
    while (it.next()) |kv| if (envRejected(kv.key_ptr.*, kv.value_ptr.*)) return kv.key_ptr.*;
    for (extra) |pair| if (envRejected(pair[0], pair[1])) return pair[0];
    return null;
}

/// Status 125 after one line naming the key, or null when every entry can
/// be passed. The value is not in the line.
fn invalidEnvStatus(env: *const std.process.Environ.Map, extra: []const [2][]const u8) ?u8 {
    const key = offendingEnvKey(env, extra) orelse return null;
    err("invalid environment entry '{s}'", .{key});
    return status_failed;
}

fn cvmfsShares(a: Allocator, env: *const std.process.Environ.Map) Allocator.Error![]Share {
    var shares: std.ArrayList(Share) = .empty;
    const repos = if (env.get("EB_LOCAL_VM_CVMFS_REPOS")) |v| (if (v.len > 0) v else "software.eessi.io") else "software.eessi.io";
    var rit = std.mem.tokenizeAny(u8, repos, ": ,");
    var n: usize = 0;
    while (rit.next()) |repo| : (n += 1) {
        const guest = try std.fmt.allocPrint(a, "/cvmfs/{s}", .{repo});
        try shares.append(a, .{
            .tag = try std.fmt.allocPrint(a, "cvmfs{d}", .{n}),
            .host = guest,
            .guest = guest,
        });
    }
    return shares.toOwnedSlice(a);
}

const ShareFault = fsx.Error || Allocator.Error || error{ BadField, RootShare };

/// One fixed sentence for a share the run will not start. The path is not
/// in it. Out of memory is status 125, as `run` reports it.
fn shareFailure(e: ShareFault) u8 {
    switch (e) {
        error.BadField => {
            err("a share path contains a newline or a null byte (NUL)", .{});
            return status_refused;
        },
        error.RootShare => {
            err("a share resolves to the filesystem root", .{});
            return status_refused;
        },
        error.OutOfMemory => {
            err("out of memory", .{});
            return status_failed;
        },
        else => {
            err("a share path cannot be used", .{});
            return status_refused;
        },
    }
}

const HeldShare = struct {
    path: []const u8,
    fd: fsx.fd_t,
};

/// Open `path` with `O_PATH` and `O_DIRECTORY`, following a final symbolic
/// link. A directory that can be searched but not read still opens. The
/// caller closes the descriptor.
fn openShareDir(path: []const u8) !fsx.fd_t {
    return sys.openat(fsx.cwd, path, .{ .PATH = true, .DIRECTORY = true }, 0);
}

/// Open `path` with `O_PATH` and `O_DIRECTORY`, following a final symbolic
/// link, and refuse it when `fstat` of that descriptor is `/`. A directory
/// that can be searched but not read still opens. The caller closes the
/// descriptor. The virtiofsd child bind-mounts this same descriptor.
fn openWritableShare(path: []const u8) !fsx.fd_t {
    const fd = try openShareDir(path);
    errdefer sys.close(fd);
    const root = try fsx.statAt(fsx.cwd, "/", true);
    const st = try fsx.fstat(fd);
    if (st.dev == root.dev and st.ino == root.ino) return error.RootShare;
    return fd;
}

fn holdShare(a: Allocator, opened: *std.ArrayList(HeldShare), path: []const u8, fd: fsx.fd_t) bool {
    opened.append(a, .{ .path = path, .fd = fd }) catch {
        sys.close(fd);
        return false;
    };
    return true;
}

fn runKvm(a: Allocator, env: *const std.process.Environ.Map, cwd: []const u8, req: Request, t: *const Target, cpu: []const u8) u8 {
    if (invalidEnvStatus(env, &.{})) |code| return code;
    if (versionRefused(env)) |code| return code;
    if (memoryRefused(a, req.memory_mib)) |code| return code;
    // Refuse a bad share path before looking up QEMU, so the run fails
    // with a message when the path is the fault.
    const extra_rw = writableShares(a, env, cwd, req.share) catch |e| return shareFailure(e);
    // `isDir` skips a missing path, a path through a file, a directory that
    // cannot be searched and a symbolic-link loop, as `writableShares` does.
    // The normalised path is what is mounted otherwise.
    const extra_ro = readOnlyShares(a, req.share_ro) catch |e| return shareFailure(e);
    const cvmfs = cvmfsShares(a, env) catch {
        err("out of memory", .{});
        return status_failed;
    };
    const preview = mountsFile(a, cvmfs, false) catch |e| switch (e) {
        error.BadField => {
            err("a mounts field contains a newline or a null byte (NUL)", .{});
            return status_refused;
        },
        error.OutOfMemory => {
            err("out of memory", .{});
            return status_failed;
        },
    };
    a.free(preview);
    for (cvmfs) |s| if (!repoName(s.host["/cvmfs/".len..])) {
        err("EB_LOCAL_VM_CVMFS_REPOS takes repository names, each one directory under /cvmfs", .{});
        return status_refused;
    };

    // Open the normalised path and fstat that descriptor against `/`.
    // The virtiofsd child bind-mounts it onto a private tmpfs and passes
    // that path. The descriptor stays `CLOEXEC` in this process. The guest
    // mount name is the normalised path.
    var opened: std.ArrayList(HeldShare) = .empty;
    defer for (opened.items) |h| sys.close(h.fd);
    for (extra_rw) |p| {
        const fd = openWritableShare(p) catch |e| return shareFailure(e);
        opened.append(a, .{ .path = p, .fd = fd }) catch {
            sys.close(fd);
            err("out of memory", .{});
            return status_failed;
        };
    }

    const qemu_name = if (host_arch == .x86_64) "qemu-system-x86_64" else "qemu-system-aarch64";
    const qemu = locate(a, env, qemu_name, &.{ "/usr/bin", "/usr/local/bin" }) orelse {
        err("{s} not found: put it on PATH or set EB_LOCAL_QEMU_DIR to its directory", .{qemu_name});
        return status_refused;
    };
    const virtiofsd = if (env.get("EB_LOCAL_VIRTIOFSD")) |v| (if (v.len > 0) v else null) else null;
    const vfsd = virtiofsd orelse locate(a, env, "virtiofsd", &.{ "/usr/lib/virtiofsd", "/usr/libexec", "/usr/bin" }) orelse {
        err("virtiofsd not found: put it on PATH, in EB_LOCAL_QEMU_DIR, or set EB_LOCAL_VIRTIOFSD to its path", .{});
        return status_refused;
    };
    if (!executable(a, vfsd)) {
        err("virtiofsd is not executable at {s}", .{vfsd});
        return status_refused;
    }
    const kernel = kernelPath(a, env) orelse {
        err("no readable host kernel image: set EB_LOCAL_VM_KERNEL (it needs virtiofs and virtio-pci built in)", .{});
        return status_refused;
    };
    const kvm_z = switch (oomStatus([:0]u8, a.dupeSentinel(u8, "/dev/kvm", 0))) {
        .status => |code| return code,
        .value => |z| z,
    };
    if (linux.errno(linux.access(kvm_z.ptr, 6)) != .SUCCESS) {
        err("/dev/kvm is not readable and writable here; --mode kvm needs KVM", .{});
        return status_refused;
    }
    const job_dir = makeRundir(a, env, true) orelse {
        err("no directory for the job on the root file system: set EB_LOCAL_VM_DIR", .{});
        return status_refused;
    };
    const rundir = job_dir.path;
    const job_fd = job_dir.fd;
    const rw_count = opened.items.len;
    const root_fd = openShareDir("/") catch |e| return shareFailure(e);
    if (!holdShare(a, &opened, "/", root_fd)) {
        err("out of memory", .{});
        return status_failed;
    }
    if (!holdShare(a, &opened, rundir, job_fd)) {
        err("out of memory", .{});
        return status_failed;
    }
    var ro_held: std.ArrayList(HeldShare) = .empty;
    for (extra_ro) |p| {
        const fd = openShareDir(p) catch |e| return shareFailure(e);
        if (!holdShare(a, &opened, p, fd)) {
            err("out of memory", .{});
            return status_failed;
        }
        ro_held.append(a, .{ .path = p, .fd = fd }) catch {
            err("out of memory", .{});
            return status_failed;
        };
    }
    var cvmfs_held: std.ArrayList(Share) = .empty;
    for (cvmfs) |s| {
        if (!isDir(s.host)) continue;
        const fd = openShareDir(s.host) catch |e| return shareFailure(e);
        if (!holdShare(a, &opened, s.host, fd)) {
            err("out of memory", .{});
            return status_failed;
        }
        var pinned = s;
        pinned.dir_fd = fd;
        pinned.pin = sharePin(a, s.tag) catch {
            err("out of memory", .{});
            return status_failed;
        };
        cvmfs_held.append(a, pinned) catch {
            err("out of memory", .{});
            return status_failed;
        };
    }
    // The host tmpfs mount stays under the job directory. The pin path on
    // the tmpfs is `pinned_share_root`, whose first component is not a
    // runtime name, so the mount point is not created on the new root.
    const pin_host = std.fmt.allocPrint(a, "{s}/pin", .{rundir}) catch {
        err("out of memory", .{});
        return status_failed;
    };
    const made = linux.errno(linux.mkdirat(job_fd, "pin", 0o700));
    if (made != .SUCCESS and made != .EXIST) {
        err("a share needs a private mount namespace", .{});
        return status_refused;
    }

    // The shares: the host root, the job directory, EESSI, and what the build writes.
    var shares: std.ArrayList(Share) = .empty;
    const build = assemble: {
        const root_pin = sharePin(a, "hostroot") catch break :assemble false;
        shares.append(a, .{ .tag = "hostroot", .host = "/", .dir_fd = root_fd, .pin = root_pin }) catch break :assemble false;
        const job_pin = sharePin(a, "job") catch break :assemble false;
        shares.append(a, .{
            .tag = "job",
            .host = rundir,
            .readonly = false,
            .cache = "never",
            .dir_fd = job_fd,
            .pin = job_pin,
        }) catch break :assemble false;
        for (cvmfs_held.items) |s| shares.append(a, s) catch break :assemble false;
        for (opened.items[0..rw_count], 0..) |h, i| {
            const tag = std.fmt.allocPrint(a, "rw{d}", .{i}) catch break :assemble false;
            const pin = sharePin(a, tag) catch break :assemble false;
            shares.append(a, .{
                .tag = tag,
                .host = h.path,
                .guest = h.path,
                .readonly = false,
                .cache = "auto",
                .dir_fd = h.fd,
                .pin = pin,
            }) catch break :assemble false;
        }
        for (ro_held.items, 0..) |h, i| {
            const tag = std.fmt.allocPrint(a, "ro{d}", .{i}) catch break :assemble false;
            const pin = sharePin(a, tag) catch break :assemble false;
            shares.append(a, .{
                .tag = tag,
                .host = h.path,
                .guest = h.path,
                .readonly = true,
                .dir_fd = h.fd,
                .pin = pin,
            }) catch break :assemble false;
        }
        break :assemble true;
    };
    if (!build) {
        err("out of memory", .{});
        return status_failed;
    }

    const mount_text = switch (mountsOrStatus(a, shares.items, true)) {
        .status => |code| return code,
        .text => |text| text,
    };
    const uid = linux.getuid();
    const gid = linux.getgid();
    var groups_buf: [256]linux.gid_t = undefined;
    const ng = linux.getgroups(groups_buf.len, &groups_buf);
    const groups: []const linux.gid_t = if (linux.errno(ng) == .SUCCESS) groups_buf[0..ng] else &.{};
    const ids_bytes = switch (idsOrStatus(a, uid, gid, groups)) {
        .status => |code| return code,
        .text => |text| text,
    };

    const fwd = switch (oomStatus([]const [2][]const u8, forwardedEnv(a, env, null))) {
        .status => |code| return code,
        .value => |pairs| pairs,
    };
    const gcc_bin = if (env.get("EB_LOCAL_VM_GCC")) |v| v else "";
    const job = switch (oomStatus([]u8, jobDocument(a, .{
        .dir = "/run/ebvm",
        .cwd = cwd,
        .t = t,
        .eessi_version = eessiVersion(env),
        .allow_archspec_mismatch = req.allow_archspec_mismatch,
        .gcc_bin = gcc_bin,
        .env = fwd,
        .command = req.command,
    }))) {
        .status => |code| return code,
        .value => |text| text,
    };

    var self_buf: [sys.path_max]u8 = undefined;
    const self_exe = fsx.selfExe(&self_buf) orelse {
        err("cannot locate eb-local executable for guest init", .{});
        return status_failed;
    };
    var self_z: [sys.path_max:0]u8 = undefined;
    const self_zp = sys.z(&self_z, self_exe) catch {
        err("eb-local executable path is too long", .{});
        return status_failed;
    };
    _ = linux.unlinkat(job_fd, "init", 0);
    if (linux.errno(linux.symlinkat(self_zp.ptr, job_fd, "init")) != .SUCCESS) {
        err("cannot link guest init to {s}", .{self_exe});
        return status_failed;
    }

    const files = [_]struct { name: []const u8, bytes: []const u8, mode: linux.mode_t }{
        .{ .name = "job.sh", .bytes = job, .mode = 0o700 },
        .{ .name = "mounts", .bytes = mount_text, .mode = 0o600 },
        .{ .name = "ids", .bytes = ids_bytes, .mode = 0o600 },
    };
    for (files) |f| {
        const p = switch (oomStatus([]u8, std.fs.path.join(a, &.{ rundir, f.name }))) {
            .status => |code| return code,
            .value => |path| path,
        };
        writeFileAt(job_fd, f.name, f.bytes, f.mode) catch |e| {
            err("cannot write {s}: {s}", .{ p, sys.describe(sys.asError(e) orelse error.Unexpected) });
            return status_failed;
        };
    }

    const base_env = if (envBlock(a, env, &.{})) |value|
        value
    else |e| switch (e) {
        error.OutOfMemory => switch (oomStatus(void, error.OutOfMemory)) {
            .status => |code| return code,
            .value => unreachable,
        },
        error.InvalidArgument => {
            if (invalidEnvStatus(env, &.{})) |code| return code;
            err("invalid environment entry", .{});
            return status_failed;
        },
    };
    const share_env = switch (oomStatus(proc.Envp, stripLoaderEnv(a, base_env))) {
        .status => |code| return code,
        .value => |value| value,
    };
    var daemons: std.ArrayList(linux.pid_t) = .empty;
    defer {
        for (daemons.items) |pid| {
            _ = linux.kill(pid, .TERM);
            _ = waitFor(pid);
        }
    }
    pinned_host_mount = pin_host;
    defer pinned_host_mount = null;
    for (shares.items) |s| {
        const argv = virtiofsdArgv(a, vfsd, rundir, s) catch {
            err("out of memory", .{});
            return status_failed;
        };
        const fd = s.dir_fd orelse {
            err("a share needs a private mount namespace", .{});
            return status_refused;
        };
        const sp = spawnPinned(a, argv, share_env, fd, s.pin, s.readonly) catch |e| switch (e) {
            error.PinFailed => {
                err("a share needs a private mount namespace", .{});
                return status_refused;
            },
            error.OutOfMemory => {
                err("out of memory", .{});
                return status_failed;
            },
            error.ExecFailed, error.SpawnFailed => {
                err("cannot start virtiofsd", .{});
                return status_failed;
            },
        };
        switch (oomStatus(void, daemons.append(a, sp.pid))) {
            .status => |code| return code,
            .value => {},
        }
    }
    pinned_host_mount = null;
    for (shares.items) |s| {
        const sock = switch (oomStatus([]u8, socketPath(a, rundir, s.tag))) {
            .status => |code| return code,
            .value => |path| path,
        };
        if (!waitForSocket(sock)) {
            err("virtiofsd did not create {s}; sharing {s} failed", .{ sock, s.host });
            return status_failed;
        }
    }
    const job_now = fsx.fstat(job_fd) catch {
        err("the job directory changed", .{});
        return status_refused;
    };
    if (!statMatches(rundir, job_now)) {
        err("the job directory changed", .{});
        return status_refused;
    }

    const qargs = switch (oomStatus([]const []const u8, qemuArgv(a, .{
        .qemu = qemu,
        .cpu = cpu,
        .cpus = req.cpus orelse cpuCount(),
        .memory_mib = req.memory_mib,
        .kernel = kernel,
        .rundir = rundir,
        .shares = shares.items,
    }))) {
        .status => |code| return code,
        .value => |argv| argv,
    };
    var argv: std.ArrayList([]const u8) = .empty;
    switch (oomStatus(void, argv.append(a, qemu))) {
        .status => |code| return code,
        .value => {},
    }
    switch (oomStatus(void, argv.appendSlice(a, qargs))) {
        .status => |code| return code,
        .value => {},
    }
    const q = spawn(a, argv.items, base_env) catch |e| switch (e) {
        error.OutOfMemory => {
            err("out of memory", .{});
            return status_failed;
        },
        error.SpawnFailed => {
            err("cannot start QEMU", .{});
            return status_failed;
        },
    };
    const raw = waitFor(q.pid);

    const outcome: Outcome = .{
        .refused = readSmallAt(a, job_fd, "refused"),
        .status = readSmallAt(a, job_fd, "status"),
    };
    const code = exitStatus(outcome);
    if (code == status_failed) {
        err("the guest reported no status (QEMU {s}); console log: {s}/console.log", .{ if (termStatus(raw) == 0) "exited 0" else "failed", rundir });
        const console_path = oomTake([]u8, std.fs.path.join(a, &.{ rundir, "console.log" })) orelse return status_failed;
        if (consoleTail(a, console_path)) |tail| cli.err("{s}\n", .{tail});
        if (qemuRefusedModel(raw)) err("QEMU refused the CPU model {s}: this host lacks a feature it needs (enforce is on, and the helper never falls back to the host CPU)", .{cpu});
        return status_failed;
    }
    if (std.mem.eql(u8, env.get("EB_LOCAL_VM_KEEP") orelse "", "1")) {
        err("job directory kept: {s}", .{rundir});
    } else removeRundir(a, rundir, job_fd);
    return code;
}

/// Remove the job directory, unless its path names another directory than
/// the one `fd` holds; that one is left and named on stderr.
fn removeRundir(a: Allocator, rundir: []const u8, fd: fsx.fd_t) void {
    const held = fsx.fstat(fd) catch return;
    const now = fsx.statAt(fsx.cwd, rundir, false) catch return;
    if (now.dev != held.dev or now.ino != held.ino) {
        err("the job directory changed; {s} is not removed", .{rundir});
        return;
    }
    fsx.deleteTree(a, fsx.cwd, rundir) catch {};
}

fn qemuRefusedModel(raw: u32) bool {
    return linux.W.IFEXITED(raw) and linux.W.EXITSTATUS(raw) != 0;
}

/// The QEMU user-mode emulator for `arch`, which the tcg route runs the
/// target's programs under: `qemu-ARCH`, or `qemu-ARCH-static`, the name the
/// statically linked build carries on Arch Linux, Debian and Fedora.
pub fn userEmulator(a: Allocator, env: *const std.process.Environ.Map, arch: []const u8) ?[]const u8 {
    const dirs = [_][]const u8{ "/usr/bin", "/usr/local/bin" };
    const plain = std.fmt.allocPrint(a, "qemu-{s}", .{arch}) catch return null;
    if (locate(a, env, plain, &dirs)) |p| return p;
    const static = std.fmt.allocPrint(a, "qemu-{s}-static", .{arch}) catch return null;
    return locate(a, env, static, &dirs);
}

/// True when `path` can be the interpreter field of the binfmt_misc line
/// `tcg-ns.sh` writes: absolute, within the kernel's 127 bytes, and free
/// of the colon that ends the field and of white space and control bytes.
fn binfmtInterpreter(path: []const u8) bool {
    if (path.len == 0 or path.len > 127 or path[0] != '/') return false;
    for (path) |c| if (c == ':' or c <= ' ' or c == 0x7f) return false;
    return true;
}

fn runTcg(a: Allocator, env: *const std.process.Environ.Map, cwd: []const u8, req: Request, t: *const Target, cpu: []const u8) u8 {
    if (invalidEnvStatus(env, &.{})) |code| return code;
    if (versionRefused(env)) |code| return code;
    const arch = @tagName(t.arch);
    const qemu = userEmulator(a, env, arch) orelse {
        err("qemu-{s} (or qemu-{s}-static) not found: put it on PATH or set EB_LOCAL_QEMU_DIR to its directory", .{ arch, arch });
        return status_refused;
    };
    const version = eessiVersion(env);
    const compat = oomTake([]u8, std.fmt.allocPrint(a, "/cvmfs/software.eessi.io/versions/{s}/compat/linux/{s}", .{ version, arch })) orelse return status_failed;
    if (!isDir(compat)) {
        err("the EESSI {s} compat layer is not readable at {s}", .{ version, compat });
        return status_refused;
    }
    const job_dir = makeRundir(a, env, false) orelse {
        err("no directory for the job: set EB_LOCAL_VM_DIR", .{});
        return status_refused;
    };
    const rundir = job_dir.path;
    defer sys.close(job_dir.fd);
    const prefix_path = oomTake([]u8, std.fmt.allocPrint(a, "{s}/bin:{s}/usr/bin:{s}/sbin:{s}/usr/sbin", .{ compat, compat, compat, compat })) orelse return status_failed;
    const path = oomTake([]u8, std.fmt.allocPrint(a, "{s}:{s}", .{ prefix_path, env.get("PATH") orelse "/usr/bin:/bin" })) orelse return status_failed;
    var fwd: std.ArrayList([2][]const u8) = .empty;
    const pairs = oomTake([]const [2][]const u8, forwardedEnv(a, env, path)) orelse return status_failed;
    _ = oomTake(void, fwd.appendSlice(a, pairs)) orelse return status_failed;
    var has_path = false;
    for (fwd.items) |kv| if (std.mem.eql(u8, kv[0], "PATH")) {
        has_path = true;
    };
    if (!has_path) _ = oomTake(void, fwd.append(a, .{ "PATH", path })) orelse return status_failed;
    _ = oomTake(void, fwd.append(a, .{ "QEMU_CPU", cpu })) orelse return status_failed;
    const job = oomTake([]u8, jobDocument(a, .{
        .dir = rundir,
        .cwd = cwd,
        .t = t,
        .eessi_version = version,
        .allow_archspec_mismatch = req.allow_archspec_mismatch,
        .gcc_bin = env.get("EB_LOCAL_VM_GCC") orelse "",
        .env = fwd.items,
        .command = req.command,
    })) orelse return status_failed;
    const files = [_]struct { name: []const u8, bytes: []const u8, mode: linux.mode_t }{
        .{ .name = "job.sh", .bytes = job, .mode = 0o700 },
    };
    for (files) |f| {
        const p = oomTake([]u8, std.fs.path.join(a, &.{ rundir, f.name })) orelse return status_failed;
        writeFileAt(job_dir.fd, f.name, f.bytes, f.mode) catch |e| {
            err("cannot write {s}: {s}", .{ p, sys.describe(sys.asError(e) orelse error.Unexpected) });
            return status_failed;
        };
    }
    const job_path = oomTake([]u8, std.fs.path.join(a, &.{ rundir, "job.sh" })) orelse return status_failed;
    var guest_buf: [sys.path_max]u8 = undefined;
    const guest_raw = fsx.selfExe(&guest_buf) orelse {
        err("cannot locate eb-local executable for __vm-guest", .{});
        return status_failed;
    };
    const guest_exe = oomTake([]u8, a.dupe(u8, guest_raw)) orelse return status_failed;

    const registered = oomTake([]u8, std.fmt.allocPrint(a, "/proc/sys/fs/binfmt_misc/qemu-{s}", .{arch})) orelse return status_failed;
    const have_binfmt = if (fsx.statAt(fsx.cwd, registered, true)) |_| true else |_| false;
    var argv: std.ArrayList([]const u8) = .empty;
    var extra: std.ArrayList([2][]const u8) = .empty;
    _ = oomTake(void, extra.append(a, .{ "QEMU_CPU", cpu })) orelse return status_failed;
    if (have_binfmt) {
        _ = oomTake(void, argv.appendSlice(a, &.{ guest_exe, "__vm-guest", job_path })) orelse return status_failed;
        _ = oomTake(void, extra.append(a, .{ "PATH", path })) orelse return status_failed;
    } else {
        if (!binfmtInterpreter(qemu)) {
            err("the emulator path cannot be registered with binfmt_misc: it must be absolute, at most 127 bytes, and without a colon, a space or a newline", .{});
            return status_refused;
        }
        var self_buf: [sys.path_max]u8 = undefined;
        const self_exe = fsx.selfExe(&self_buf) orelse {
            err("cannot locate eb-local executable for __vm-tcg-ns", .{});
            return status_failed;
        };
        const self_dup = oomTake([]u8, a.dupe(u8, self_exe)) orelse return status_failed;
        _ = oomTake(void, argv.appendSlice(a, &.{ self_dup, "__vm-tcg-ns" })) orelse return status_failed;
        const uid_text = oomTake([]u8, std.fmt.allocPrint(a, "{d}", .{linux.getuid()})) orelse return status_failed;
        const gid_text = oomTake([]u8, std.fmt.allocPrint(a, "{d}", .{linux.getgid()})) orelse return status_failed;
        const idv = [_][2][]const u8{
            .{ "EBVM_ARCH", arch },
            .{ "EBVM_QEMU_USER", qemu },
            .{ "EBVM_QEMU_CPU", cpu },
            .{ "EBVM_UID", uid_text },
            .{ "EBVM_GID", gid_text },
            .{ "EBVM_JOB", job_path },
            .{ "EBVM_PATH", path },
        };
        _ = oomTake(void, extra.appendSlice(a, &idv)) orelse return status_failed;
    }
    const envp = if (envBlock(a, env, extra.items)) |value|
        value
    else |e| switch (e) {
        error.OutOfMemory => switch (oomStatus(void, error.OutOfMemory)) {
            .status => |code| return code,
            .value => unreachable,
        },
        error.InvalidArgument => {
            if (invalidEnvStatus(env, extra.items)) |code| return code;
            err("invalid environment entry", .{});
            return status_failed;
        },
    };
    const child = spawn(a, argv.items, envp) catch |e| switch (e) {
        error.OutOfMemory => {
            err("out of memory", .{});
            return status_failed;
        },
        error.SpawnFailed => {
            err("cannot start the emulation", .{});
            return status_failed;
        },
    };
    const raw = waitFor(child.pid);
    const refused = readSmallAt(a, job_dir.fd, "refused");
    var code = termStatus(raw);
    if (refused != null) code = status_unverified;
    removeRundir(a, rundir, job_dir.fd);
    return code;
}

const testing = std.testing;

fn testTarget(name: []const u8) *const Target {
    return find(name).?;
}

test "an AMD target keeps its model, the corrections and enforce" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zen4 = try plan(a, testTarget("x86_64/amd/zen4"), .kvm, .x86_64);
    try testing.expectEqualStrings("EPYC-Genoa,flush-l1d=on,la57=off,pcid=off,srso-user-kernel-no=on,sbpb=on,ibpb-brtype=on,tsa-sq-no=on,tsa-l1-no=on,tsc-deadline=on,enforce", zen4.kvm);
    const zen3 = try plan(a, testTarget("x86_64/amd/zen3"), .kvm, .x86_64);
    try testing.expectEqualStrings("EPYC-Milan,pcid=off,vaes=on,vpclmulqdq=on,srso-user-kernel-no=on,sbpb=on,ibpb-brtype=on,tsa-sq-no=on,tsa-l1-no=on,tsc-deadline=on,enforce", zen3.kvm);
    try testing.expect(std.mem.indexOf(u8, zen3.kvm, "vaes=on") != null);
    const zen2 = try plan(a, testTarget("x86_64/amd/zen2"), .kvm, .x86_64);
    try testing.expect(std.mem.startsWith(u8, zen2.kvm, "EPYC-Rome,srso-user-kernel-no=on"));
    try testing.expect(std.mem.endsWith(u8, zen2.kvm, ",enforce"));
}

test "an Intel target names the vendor and strips only non-ISA bits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "x86_64/intel/haswell", "x86_64/intel/skylake_avx512", "x86_64/intel/cascadelake", "x86_64/intel/icelake", "x86_64/intel/sapphirerapids" }) |name| {
        const p = try plan(a, testTarget(name), .kvm, .x86_64);
        try testing.expect(std.mem.indexOf(u8, p.kvm, "vendor=GenuineIntel") != null);
        try testing.expect(std.mem.endsWith(u8, p.kvm, ",enforce"));
    }
    const icelake = try plan(a, testTarget("x86_64/intel/icelake"), .kvm, .x86_64);
    try testing.expectEqualStrings("Icelake-Server-v7,vendor=GenuineIntel,hle=off,rtm=off,ibrs-all=off,la57=off,pcid=off,taa-no=off,enforce", icelake.kvm);
    const skylake = try plan(a, testTarget("x86_64/intel/skylake_avx512"), .kvm, .x86_64);
    try testing.expect(std.mem.indexOf(u8, skylake.kvm, "clflushopt=on") != null);
    const spr = try plan(a, testTarget("x86_64/intel/sapphirerapids"), .kvm, .x86_64);
    try testing.expect(std.mem.startsWith(u8, spr.kvm, "SapphireRapids"));
}

test "no target maps to the host CPU" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (&targets) |*t| {
        const p = try plan(a, t, .kvm, t.arch);
        switch (p) {
            .kvm => |cpu| {
                try testing.expect(!std.mem.startsWith(u8, cpu, "host"));
                try testing.expect(std.mem.endsWith(u8, cpu, ",enforce"));
            },
            else => {},
        }
        try testing.expect(t.kvm == null or !std.mem.startsWith(u8, t.kvm.?, "host"));
    }
}

test "aarch64 targets run under emulation with a named model" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("neoverse-n1", (try plan(a, testTarget("aarch64/neoverse_n1"), .tcg, .x86_64)).tcg);
    try testing.expectEqualStrings("neoverse-v1", (try plan(a, testTarget("aarch64/neoverse_v1"), .tcg, .x86_64)).tcg);
    try testing.expectEqualStrings("a64fx", (try plan(a, testTarget("aarch64/a64fx"), .tcg, .x86_64)).tcg);
}

test "a mode refuses what it cannot present" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // KVM on Arm offers the host CPU only; the other architecture is emulation.
    try testing.expect((try plan(a, testTarget("aarch64/neoverse_n1"), .kvm, .x86_64)) == .refused);
    try testing.expect((try plan(a, testTarget("aarch64/neoverse_n1"), .kvm, .aarch64)) == .refused);
    try testing.expect((try plan(a, testTarget("x86_64/amd/zen4"), .kvm, .aarch64)) == .refused);
    // TCG has no AVX-512 and the same architecture belongs to KVM.
    try testing.expect((try plan(a, testTarget("x86_64/amd/zen4"), .tcg, .aarch64)) == .refused);
    try testing.expect((try plan(a, testTarget("x86_64/amd/zen3"), .tcg, .x86_64)) == .refused);
    try testing.expectEqualStrings("EPYC-Milan", (try plan(a, testTarget("x86_64/amd/zen3"), .tcg, .aarch64)).tcg);
    // A Zen 5 guest needs a Zen 5 host.
    try testing.expect((try plan(a, testTarget("x86_64/amd/zen5"), .kvm, .x86_64)) == .refused);
}

test "the QEMU command line names the model with enforce, shares and the three serial ports" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shares = [_]Share{
        .{ .tag = "hostroot", .host = "/" },
        .{ .tag = "job", .host = "/var/tmp/j", .readonly = false },
    };
    const argv = try qemuArgv(a, .{
        .qemu = "qemu-system-x86_64",
        .cpu = "EPYC-Genoa,enforce",
        .cpus = 4,
        .memory_mib = 2048,
        .kernel = "/boot/vmlinuz",
        .rundir = "/var/tmp/j",
        .shares = &shares,
    });
    var cpu_at: ?usize = null;
    for (argv, 0..) |x, i| {
        try testing.expect(!std.mem.eql(u8, x, "host"));
        if (std.mem.eql(u8, x, "-cpu")) cpu_at = i;
    }
    try testing.expectEqualStrings("EPYC-Genoa,enforce", argv[cpu_at.? + 1]);
    var serial: usize = 0;
    var vfs: usize = 0;
    for (argv) |x| {
        if (std.mem.eql(u8, x, "-serial")) serial += 1;
        if (std.mem.startsWith(u8, x, "vhost-user-fs-pci,")) vfs += 1;
    }
    try testing.expectEqual(@as(usize, 3), serial);
    try testing.expectEqual(@as(usize, 2), vfs);
    try testing.expect(std.mem.indexOf(u8, argv[argv.len - 1], "root=hostroot ro init=/var/tmp/j/init") != null);
    try testing.expectEqualStrings("kvm", argv[1]);
    try testing.expectEqualStrings("-smp", argv[cpu_at.? + 2]);
    try testing.expectEqualStrings("4", argv[cpu_at.? + 3]);
    try testing.expectEqualStrings("-m", argv[cpu_at.? + 4]);
    try testing.expectEqualStrings("2048M", argv[cpu_at.? + 5]);
}

/// `qemu-system-x86_64`, or `qemu-system-x86`, when one is installed.
fn qemuSystemX86(a: Allocator) ?[]const u8 {
    const path = std.process.Environ.getPosix(testing.environ, "PATH") orelse "";
    const names = [_][]const u8{ "qemu-system-x86_64", "qemu-system-x86" };
    for (names) |name| if (proc.which(a, name, path) catch null) |bin| return bin;
    const dirs = [_][]const u8{ "/usr/bin", "/usr/local/bin" };
    for (names) |name| for (dirs) |dir| {
        const bin = std.fs.path.join(a, &.{ dir, name }) catch continue;
        if (executable(a, bin)) return bin;
    };
    return null;
}

test "a job directory comma is doubled in the QEMU socket path" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-comma-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const rundir = try std.fmt.allocPrint(a, "{s}/has,comma", .{parent});
    try common.atomic.makedirs(rundir);
    const shares = [_]Share{
        .{ .tag = "job", .host = rundir, .readonly = false },
    };
    const argv = try qemuArgv(a, .{
        .qemu = "qemu-system-x86_64",
        .cpu = "EPYC-Genoa,enforce",
        .cpus = 1,
        .memory_mib = 128,
        .kernel = "/boot/vmlinuz",
        .rundir = rundir,
        .shares = &shares,
    });
    const doubled = try std.fmt.allocPrint(a, "{s}/has,,comma/job.sock", .{parent});
    var socket_opt: ?[]const u8 = null;
    var serial_opt: ?[]const u8 = null;
    var device_opt: ?[]const u8 = null;
    var i: usize = 0;
    while (i + 1 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "-chardev") and std.mem.startsWith(u8, argv[i + 1], "socket,")) socket_opt = argv[i + 1];
        if (std.mem.eql(u8, argv[i], "-serial") and std.mem.startsWith(u8, argv[i + 1], "file:")) serial_opt = argv[i + 1];
        if (std.mem.eql(u8, argv[i], "-device")) device_opt = argv[i + 1];
        if (std.mem.eql(u8, argv[i], "-cpu")) try testing.expectEqualStrings("EPYC-Genoa,enforce", argv[i + 1]);
    }
    try testing.expect(socket_opt != null);
    try testing.expect(serial_opt != null);
    try testing.expect(device_opt != null);
    const socket = socket_opt.?;
    try testing.expect(std.mem.indexOf(u8, socket, ",,") != null);
    try testing.expect(std.mem.indexOf(u8, socket, doubled) != null);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "file:{s}/console.log", .{rundir}), serial_opt.?);
    try testing.expect(std.mem.indexOf(u8, serial_opt.?, ",,") == null);
    try testing.expect(std.mem.indexOf(u8, device_opt.?, ",,") == null);
    try testing.expect(std.mem.indexOf(u8, argv[argv.len - 1], rundir) != null);
    try testing.expect(std.mem.indexOf(u8, argv[argv.len - 1], ",,") == null);
    if (qemuSystemX86(a)) |bin| {
        const ran = try std.process.run(testing.allocator, std.testing.io, .{
            .argv = &.{ bin, "-machine", "none", "-display", "none", "-nodefaults", "-chardev", socket },
        });
        defer testing.allocator.free(ran.stdout);
        defer testing.allocator.free(ran.stderr);
        try testing.expect(std.mem.indexOf(u8, ran.stderr, "Invalid parameter") == null);
        const real_sock = try std.fmt.allocPrint(a, "{s}/job.sock", .{rundir});
        try testing.expect(std.mem.indexOf(u8, ran.stderr, real_sock) != null);
    }
}

test "virtiofsd refuses a share that is not pinned to a directory fd" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.UnconfinedShare, virtiofsdArgv(a, "/bin/virtiofsd", "/var/tmp/j", .{ .tag = "hostroot", .host = "/" }));
    const rw = try virtiofsdArgv(a, "/bin/virtiofsd", "/var/tmp/j", .{ .tag = "rw0", .host = "/home/u", .guest = "/home/u", .readonly = false, .cache = "auto", .dir_fd = 3, .pin = "/ebvm-pin/rw0" });
    for (rw) |x| try testing.expect(!std.mem.eql(u8, x, "--readonly"));
    try testing.expectEqualStrings("--cache=auto", rw[4]);
}

test "no virtiofs share argv carries --no-announce-submounts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shares = [_]Share{
        .{ .tag = "hostroot", .host = "/", .dir_fd = 3, .pin = "/ebvm-pin/hostroot" },
        .{ .tag = "rw0", .host = "/home/u", .guest = "/home/u", .readonly = false, .cache = "auto", .dir_fd = 4, .pin = "/ebvm-pin/rw0" },
        .{ .tag = "ro0", .host = "/data", .guest = "/data", .dir_fd = 5, .pin = "/ebvm-pin/ro0" },
    };
    for (shares) |s| {
        const argv = try virtiofsdArgv(a, "/bin/virtiofsd", "/var/tmp/j", s);
        for (argv) |arg| try testing.expect(!std.mem.eql(u8, arg, "--no-announce-submounts"));
    }
}

test "fstatfs uses the target word" {
    try testing.expectEqual(@sizeOf(usize), @sizeOf(statfs_word));
    try testing.expectEqual(@sizeOf(usize), @sizeOf(@TypeOf(@as(KernelStatfs, undefined).f_type)));
    try testing.expectEqual(@sizeOf(usize), @sizeOf(@TypeOf(@as(KernelStatfs, undefined).f_blocks)));
}

test "mounts list the tmpfs under /cvmfs first, then each guest path" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shares = [_]Share{
        .{ .tag = "hostroot", .host = "/" },
        .{ .tag = "cvmfs0", .host = "/cvmfs/software.eessi.io", .guest = "/cvmfs/software.eessi.io" },
        .{ .tag = "rw0", .host = "/home/u", .guest = "/home/u", .readonly = false },
    };
    const text = try mountsFile(a, &shares, true);
    try testing.expectEqualStrings("'tmpfs' 'cvmfs' '/cvmfs'\n'virtiofs' 'cvmfs0' '/cvmfs/software.eessi.io' 'ro'\n'virtiofs' 'rw0' '/home/u' 'rw'\n", text);
}

test "a guest mount keeps a path with a space and an apostrophe" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-share-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const dir = try std.fmt.allocPrint(a, "{s}/My Recipes/it's", .{parent});
    try common.atomic.makedirs(dir);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const got = try writableShares(a, &env, dir, &.{});
    const abs = try fsx.absPath(a, dir);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings(abs, got[0]);
    const text = try mountsFile(a, &.{.{ .tag = "rw0", .host = abs, .guest = abs, .readonly = false }}, false);
    try testing.expect(std.mem.indexOf(u8, text, try shellQuote(a, abs)) != null);
    const parsed = (try parseMountsLine(a, std.mem.trimEnd(u8, text, "\n"))).?;
    try testing.expectEqualStrings(abs, parsed.b);
    // A non-UTF-8 byte stays one field, the same way a non-ASCII path does.
    const raw = "/opt/caf\xc3\xa9/\xff x";
    const raw_text = try mountsFile(a, &.{.{ .tag = "rw0", .host = raw, .guest = raw, .readonly = false }}, false);
    const raw_parsed = (try parseMountsLine(a, std.mem.trimEnd(u8, raw_text, "\n"))).?;
    try testing.expectEqualSlices(u8, raw, raw_parsed.b);
}

fn expectMountPath(text: []const u8, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = (try parseMountsLine(arena.allocator(), std.mem.trimEnd(u8, text, "\n"))) orelse return error.TestUnexpectedResult;
    try testing.expectEqualSlices(u8, want, parsed.b);
}

test "the native Zig guest mounts parser returns every quoted field unchanged without eval" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-quote-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const marker = try std.fmt.allocPrint(a, "{s}/pwned", .{parent});
    // Apostrophe, dollar, backslash, backtick, and non-ASCII bytes, plus a command that must not run.
    const tag = "it's $\\`\xc3\xa9\xff";
    const guest = try std.fmt.allocPrint(a, "/opt/{s}/`touch {s}`/$(touch {s})", .{ tag, marker, marker });
    const text = try mountsFile(a, &.{.{ .tag = tag, .host = guest, .guest = guest, .readonly = false }}, true);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    const m0 = (try parseMountsLine(a, lines.next().?)).?;
    try testing.expectEqualStrings("tmpfs", m0.kind);
    try testing.expectEqualStrings("cvmfs", m0.a);
    try testing.expectEqualStrings("/cvmfs", m0.b);
    const m1 = (try parseMountsLine(a, lines.next().?)).?;
    try testing.expectEqualStrings("virtiofs", m1.kind);
    try testing.expectEqualSlices(u8, tag, m1.a);
    try testing.expectEqualSlices(u8, guest, m1.b);
    try testing.expectEqualStrings("rw", m1.c);
    try testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, marker, false));
}

test "a newline in a cvmfs repo or share writes no mounts line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The same shape `runKvm` builds from `EB_LOCAL_VM_CVMFS_REPOS`, and a share path.
    // `mountsFile` fails, so `runKvm` returns `status_refused` (2) before it writes the file.
    const repo = "software.eessi.io\n;touch /tmp/pwned;\n x";
    var rit = std.mem.tokenizeAny(u8, repo, ": ,");
    const first = rit.next() orelse return error.TestUnexpectedResult;
    const guest = try std.fmt.allocPrint(a, "/cvmfs/{s}", .{first});
    try testing.expectError(error.BadField, mountsFile(a, &.{.{ .tag = "cvmfs0", .host = guest, .guest = guest }}, true));
    const whole = try std.fmt.allocPrint(a, "/cvmfs/{s}", .{repo});
    try testing.expectError(error.BadField, mountsFile(a, &.{.{ .tag = "cvmfs0", .host = whole, .guest = whole }}, false));
    const share = "/home/u/My Recipes\n;touch /tmp/pwned;";
    try testing.expectError(error.BadField, mountsFile(a, &.{.{ .tag = "rw0", .host = share, .guest = share, .readonly = false }}, false));
    // A carriage return is not a newline. The quoted field keeps it.
    const cr_path = "/opt/a\rb";
    const cr_text = try mountsFile(a, &.{.{ .tag = "rw0", .host = cr_path, .guest = cr_path, .readonly = false }}, false);
    try expectMountPath(cr_text, cr_path);
    try testing.expectError(error.BadField, mountsFile(a, &.{.{ .tag = "rw\x00", .host = "/opt/a", .guest = "/opt/a", .readonly = false }}, false));
}

const refused_field = "eb-local: vm-run: a share path contains a newline or a null byte (NUL)\n";
const refused_writable = refused_field;
const refused_ro = refused_field;
const refused_mount = "eb-local: vm-run: a mounts field contains a newline or a null byte (NUL)\n";
const oom_sentence = "eb-local: vm-run: out of memory\n";

fn captureStatus(child: *const fn () u8) !struct { code: u8, stderr: []u8 } {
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
        _ = linux.dup2(fds[1], 2);
        _ = linux.close(fds[1]);
        linux.exit_group(child());
    }
    _ = linux.close(fds[1]);
    var stderr: std.ArrayList(u8) = .empty;
    errdefer stderr.deinit(testing.allocator);
    var buf: [256]u8 = undefined;
    while (true) {
        const n = linux.read(fds[0], &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                try stderr.appendSlice(testing.allocator, buf[0..n]);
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
    return .{ .code = code, .stderr = try stderr.toOwnedSlice(testing.allocator) };
}

fn oomMountsChild() u8 {
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    return switch (mountsOrStatus(failing.allocator(), &.{}, true)) {
        .status => |code| code,
        .text => 0,
    };
}

fn oomIdsChild() u8 {
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    return switch (idsOrStatus(failing.allocator(), 4, 5, &.{ 6, 7 })) {
        .status => |code| code,
        .text => 0,
    };
}

test "running out of memory while writing the mounts file prints out of memory" {
    const got = try captureStatus(oomMountsChild);
    defer testing.allocator.free(got.stderr);
    try testing.expectEqual(status_failed, got.code);
    try testing.expectEqualStrings(oom_sentence, got.stderr);
}

test "running out of memory while writing the ids file prints out of memory" {
    const got = try captureStatus(oomIdsChild);
    defer testing.allocator.free(got.stderr);
    try testing.expectEqual(status_failed, got.code);
    try testing.expectEqualStrings(oom_sentence, got.stderr);
}

fn oomJobChild() u8 {
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    return switch (oomStatus([]u8, jobDocument(failing.allocator(), .{
        .dir = "/run/ebvm",
        .cwd = "/",
        .t = &targets[0],
        .eessi_version = "2026.06",
        .allow_archspec_mismatch = false,
        .env = &.{},
        .command = &.{"true"},
    }))) {
        .status => |code| code,
        .value => 0,
    };
}

fn oomForwardChild() u8 {
    var env: std.process.Environ.Map = .init(std.heap.page_allocator);
    env.put("PATH", "/usr/bin") catch return 0;
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    return switch (oomStatus([]const [2][]const u8, forwardedEnv(failing.allocator(), &env, null))) {
        .status => |code| code,
        .value => 0,
    };
}

fn oomQemuChild() u8 {
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    return switch (oomStatus([]const []const u8, qemuArgv(failing.allocator(), .{
        .qemu = "qemu-system-x86_64",
        .cpu = "EPYC-Genoa,enforce",
        .cpus = 1,
        .memory_mib = 512,
        .kernel = "/boot/vmlinuz",
        .rundir = "/var/tmp/j",
        .shares = &.{},
    }))) {
        .status => |code| code,
        .value => 0,
    };
}

test "running out of memory while writing the job, the forwarded environment or the QEMU arguments prints out of memory" {
    const jobs = [_]*const fn () u8{ oomJobChild, oomForwardChild, oomQemuChild };
    for (jobs) |child| {
        const got = try captureStatus(child);
        defer testing.allocator.free(got.stderr);
        try testing.expectEqual(status_failed, got.code);
        try testing.expectEqualStrings(oom_sentence, got.stderr);
    }
}

fn oomDupeChild() u8 {
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    return switch (oomStatus([:0]u8, failing.allocator().dupeSentinel(u8, "/dev/kvm", 0))) {
        .status => |code| code,
        .value => 0,
    };
}

fn oomJoinChild() u8 {
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    return switch (oomStatus([]u8, std.fs.path.join(failing.allocator(), &.{ "/var/tmp/j", "job.sh" }))) {
        .status => |code| code,
        .value => 0,
    };
}

fn oomEnvChild() u8 {
    var env: std.process.Environ.Map = .init(std.heap.page_allocator);
    env.put("PATH", "/usr/bin") catch return 0;
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    const blocked = envBlock(failing.allocator(), &env, &.{});
    if (blocked) |_| {
        return 0;
    } else |e| switch (e) {
        error.OutOfMemory => return switch (oomStatus(void, error.OutOfMemory)) {
            .status => |code| code,
            .value => unreachable,
        },
        error.InvalidArgument => return 0,
    }
}

fn oomSockChild() u8 {
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    return switch (oomStatus([]u8, socketPath(failing.allocator(), "/var/tmp/j", "hostroot"))) {
        .status => |code| code,
        .value => 0,
    };
}

fn oomAppendChild() u8 {
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 0 });
    var argv: std.ArrayList([]const u8) = .empty;
    return switch (oomStatus(void, argv.append(failing.allocator(), "qemu-system-x86_64"))) {
        .status => |code| code,
        .value => 0,
    };
}

test "running out of memory while preparing the kvm path, a job file, the environment, a socket or a QEMU argument prints out of memory" {
    const jobs = [_]*const fn () u8{ oomDupeChild, oomJoinChild, oomEnvChild, oomSockChild, oomAppendChild };
    for (jobs) |child| {
        const got = try captureStatus(child);
        defer testing.allocator.free(got.stderr);
        try testing.expectEqual(status_failed, got.code);
        try testing.expectEqualStrings(oom_sentence, got.stderr);
    }
}

/// Run the KVM helper in a child with QEMU hidden, and return its status and stderr.
/// `run` enters `runKvm` on x86_64. Other hosts call `runKvm` directly so the
/// share checks still run.
fn captureKvm(cwd: []const u8, args: []const []const u8, extra_env: []const [2][]const u8) !struct { code: u8, stderr: []u8 } {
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
        _ = linux.dup2(fds[1], 2);
        _ = linux.close(fds[1]);
        var arena_impl: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        const a = arena_impl.allocator();
        var env: std.process.Environ.Map = .init(a);
        env.put("PATH", "/nonexistent") catch linux.exit_group(status_failed);
        env.put("EB_LOCAL_QEMU_DIR", "/nonexistent") catch linux.exit_group(status_failed);
        env.put("EB_LOCAL_VIRTIOFSD", "/nonexistent/virtiofsd") catch linux.exit_group(status_failed);
        env.put("EB_LOCAL_VM_KERNEL", "/nonexistent/vmlinuz") catch linux.exit_group(status_failed);
        for (extra_env) |kv| env.put(kv[0], kv[1]) catch linux.exit_group(status_failed);
        const code: u8 = if (host_arch == .x86_64) run(a, &env, cwd, args) else blk: {
            const parsed = parseArgs(a, args) catch linux.exit_group(status_failed);
            const req = switch (parsed) {
                .ok => |r| r,
                .bad => linux.exit_group(status_refused),
            };
            const t = find(req.target) orelse linux.exit_group(status_refused);
            break :blk runKvm(a, &env, cwd, req, t, "test");
        };
        linux.exit_group(code);
    }
    _ = linux.close(fds[1]);
    var stderr: std.ArrayList(u8) = .empty;
    errdefer stderr.deinit(testing.allocator);
    var buf: [512]u8 = undefined;
    while (true) {
        const n = linux.read(fds[0], &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                try stderr.appendSlice(testing.allocator, buf[0..n]);
            },
            .INTR => continue,
            else => {
                _ = linux.close(fds[0]);
                return error.ReadFailed;
            },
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
    return .{ .code = code, .stderr = try stderr.toOwnedSlice(testing.allocator) };
}

const invalid_env_line = "eb-local: vm-run: invalid environment entry 'EB_BAD'\n";

test "an invalid environment entry prints the key and exits 125" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-env-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    // A null byte (NUL) in the value is what `envBlock` rejects. The map
    // refuses '=' and NUL in a key. The line names the key only.
    const bad = [_][2][]const u8{.{ "EB_BAD", "secret\x00value" }};
    const kvm_args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--", "true" };
    const kvm = try captureKvm(parent, &kvm_args, &bad);
    defer testing.allocator.free(kvm.stderr);
    try testing.expectEqual(status_failed, kvm.code);
    try testing.expectEqualStrings(invalid_env_line, kvm.stderr);
    try testing.expect(std.mem.indexOf(u8, kvm.stderr, "secret") == null);
    const tcg_args = [_][]const u8{ "--mode", "tcg", "--cpu-target", "aarch64/neoverse_n1", "--", "true" };
    const tcg = try captureKvm(parent, &tcg_args, &bad);
    defer testing.allocator.free(tcg.stderr);
    try testing.expectEqual(status_failed, tcg.code);
    try testing.expectEqualStrings(invalid_env_line, tcg.stderr);
    try testing.expect(std.mem.indexOf(u8, tcg.stderr, "secret") == null);
}

fn expectRefused(cwd: []const u8, args: []const []const u8, extra_env: []const [2][]const u8, message: []const u8) !void {
    const got = try captureKvm(cwd, args, extra_env);
    defer testing.allocator.free(got.stderr);
    try testing.expectEqual(status_refused, got.code);
    try testing.expectEqualStrings(message, got.stderr);
}

test "a newline in a writable share fails the run with a message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-nl-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const dir = try std.fmt.allocPrint(a, "{s}/a\nb", .{parent});
    try common.atomic.makedirs(dir);
    var env: std.process.Environ.Map = .init(a);
    if (writableShares(a, &env, dir, &.{})) |_| return error.TestUnexpectedResult else |e| {
        try testing.expectEqualStrings("BadField", @errorName(e));
    }
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share", dir, "--", "true" };
    // The working directory is a normal path. The newline is the --share.
    // A continue in writableShares would boot, or stop later with a different message.
    try expectRefused(parent, &args, &.{}, refused_writable);
}

test "a newline in a read-only share fails the run with a message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-ro-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const dir = try std.fmt.allocPrint(a, "{s}/a\nb", .{parent});
    try common.atomic.makedirs(dir);
    try testing.expectError(error.BadField, resolvedMountPath(a, dir));
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share-ro", dir, "--", "true" };
    try expectRefused(parent, &args, &.{}, refused_ro);
    const nul = "/opt/a\x00b";
    try testing.expectError(error.BadField, resolvedMountPath(a, nul));
    const nul_args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share-ro", nul, "--", "true" };
    try expectRefused(parent, &nul_args, &.{}, refused_ro);
}

test "a newline in a cvmfs repo fails the run with a message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-repo-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--", "true" };
    const env = [_][2][]const u8{.{ "EB_LOCAL_VM_CVMFS_REPOS", "software.eessi.io\n;touch /tmp/pwned;" }};
    try expectRefused(parent, &args, &env, refused_mount);
}

test "a carriage return in a share path is kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-cr-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const dir = try std.fmt.allocPrint(a, "{s}/a\rb", .{parent});
    try common.atomic.makedirs(dir);
    var env: std.process.Environ.Map = .init(a);
    const got = try writableShares(a, &env, dir, &.{});
    const abs = try fsx.absPath(a, dir);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings(abs, got[0]);
    try testing.expectEqualStrings(abs, try resolvedMountPath(a, dir));
    const text = try mountsFile(a, &.{.{ .tag = "rw0", .host = abs, .guest = abs, .readonly = false }}, false);
    try expectMountPath(text, abs);
}

test "a newline component removed by .. fails the run" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-dot-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const sibling = try std.fmt.allocPrint(a, "{s}/sibling", .{parent});
    try common.atomic.makedirs(sibling);
    // The newline directory is not created. The raw path is not a directory.
    // `..` would drop that component. The raw newline is refused first, so
    // the clean sibling is not mounted.
    const input = try std.fmt.allocPrint(a, "{s}/bad\nname/../sibling", .{parent});
    try testing.expect(std.mem.indexOfScalar(u8, input, '\n') != null);
    try testing.expect(!isDir(input));
    try testing.expectError(error.BadField, resolvedMountPath(a, input));
    var env: std.process.Environ.Map = .init(a);
    if (writableShares(a, &env, input, &.{})) |_| return error.TestUnexpectedResult else |e| {
        try testing.expectEqualStrings("BadField", @errorName(e));
    }
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share", input, "--", "true" };
    try expectRefused(parent, &args, &.{}, refused_writable);
    const ro_args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share-ro", input, "--", "true" };
    try expectRefused(parent, &ro_args, &.{}, refused_ro);
}

const refused_root = "eb-local: vm-run: a share resolves to the filesystem root\n";

fn expectRootRefused(cwd: []const u8, args: []const []const u8, extra_env: []const [2][]const u8) !void {
    const got = try captureKvm(cwd, args, extra_env);
    defer testing.allocator.free(got.stderr);
    try testing.expectEqual(status_refused, got.code);
    try testing.expectEqualStrings(refused_root, got.stderr);
    try testing.expect(std.mem.indexOf(u8, got.stderr, "virtiofsd") == null);
}

fn expectShareKept(cwd: []const u8, args: []const []const u8) !void {
    const got = try captureKvm(cwd, args, &.{});
    defer testing.allocator.free(got.stderr);
    try testing.expectEqual(status_refused, got.code);
    try testing.expect(std.mem.indexOf(u8, got.stderr, "filesystem root") == null);
    const qemu_missing = std.mem.indexOf(u8, got.stderr, "virtiofsd") == null and std.mem.indexOf(u8, got.stderr, "not found") != null;
    const vfsd_missing = std.mem.eql(u8, got.stderr, "eb-local: vm-run: virtiofsd is not executable at /nonexistent/virtiofsd\n");
    try testing.expect(qemu_missing or vfsd_missing);
}

fn makeSymlink(target: []const u8, link: []const u8) !void {
    var tb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlinkat((try sys.z(&tb, target)).ptr, linux.AT.FDCWD, (try sys.z(&lb, link)).ptr)));
}

test "a filesystem root share is refused and a normal share is kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-root-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const normal = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    const beside = try std.fmt.allocPrint(a, "{s}/other", .{parent});
    const sub = try std.fmt.allocPrint(a, "{s}/sub", .{parent});
    try common.atomic.makedirs(normal);
    try common.atomic.makedirs(beside);
    try common.atomic.makedirs(sub);
    var env: std.process.Environ.Map = .init(a);

    // Passing case: two ordinary directories. dedupe does not drop either.
    const kept = try writableShares(a, &env, normal, &.{beside});
    const normal_abs = try fsx.absPath(a, normal);
    const beside_abs = try fsx.absPath(a, beside);
    try testing.expectEqual(@as(usize, 2), kept.len);
    // Neither path contains the other, so dedupe keeps both.
    var saw_normal = false;
    var saw_beside = false;
    for (kept) |p| {
        if (std.mem.eql(u8, p, normal_abs)) saw_normal = true;
        if (std.mem.eql(u8, p, beside_abs)) saw_beside = true;
    }
    try testing.expect(saw_normal);
    try testing.expect(saw_beside);

    // A real `..` whose every component exists still mounts the directory.
    const via = try std.fmt.allocPrint(a, "{s}/sub/../other", .{parent});
    try testing.expect(isDir(via));
    const via_got = try writableShares(a, &env, via, &.{});
    try testing.expectEqual(@as(usize, 1), via_got.len);
    try testing.expectEqualStrings(beside_abs, via_got[0]);

    // Inserting the root would drop every longer writable share.
    const hazard = try dedupePaths(a, &.{ "/", normal_abs });
    try testing.expectEqual(@as(usize, 1), hazard.len);
    try testing.expectEqualStrings("/", hazard[0]);

    // Each of these normalises to the filesystem root. The run exits 2
    // before virtiofsd. A normal share sits next to the bad path, and the
    // call fails, so dedupe never drops that share.
    const bad = [_][]const u8{ "/missing/..", "//missing/..", "//", "/./", "/" };
    for (bad) |p| {
        var share_args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share", p, "--", "true" };
        try expectRootRefused(normal, &share_args, &.{});
        var ro_args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share-ro", p, "--", "true" };
        try expectRootRefused(normal, &ro_args, &.{});
        if (writableShares(a, &env, normal, &.{p})) |_| return error.TestUnexpectedResult else |e| {
            try testing.expectEqualStrings("RootShare", @errorName(e));
        }
    }
    // A newline in the raw path is the field refusal, even when `..`
    // would leave the filesystem root.
    const nl = "/eb-local-no-such\ncomponent/../..";
    try testing.expectError(error.BadField, resolvedMountPath(a, nl));
    try expectRefused(normal, &.{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share", nl, "--", "true" }, &.{}, refused_field);
    try expectRefused(normal, &.{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share-ro", nl, "--", "true" }, &.{}, refused_field);
    // The working directory itself is the root, next to a normal share.
    var cwd_args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--share", normal, "--", "true" };
    try expectRootRefused("/", &cwd_args, &.{});
    if (writableShares(a, &env, "/", &.{normal})) |_| return error.TestUnexpectedResult else |e| {
        try testing.expectEqualStrings("RootShare", @errorName(e));
    }

    // A missing component is skipped, so the normal share stays.
    const sneaky = try std.fmt.allocPrint(a, "{s}/missing/../other", .{parent});
    try testing.expect(!isDir(sneaky));
    const skipped = try writableShares(a, &env, normal, &.{sneaky});
    try testing.expectEqual(@as(usize, 1), skipped.len);
    try testing.expectEqualStrings(normal_abs, skipped[0]);
}

fn kvmArgs(a: Allocator, flag: []const u8, path: []const u8) ![]const []const u8 {
    return try a.dupe([]const u8, &.{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", flag, path, "--", "true" });
}

test "a symlink to the root is refused for a writable and a read-only share" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-slink-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const normal = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(normal);
    const link = try std.fmt.allocPrint(a, "{s}/to-root", .{parent});
    try makeSymlink("/", link);
    // The link is a directory once followed, and its lexical path is not "/".
    try testing.expect(isDir(link));
    try testing.expect(!isFilesystemRoot(try fsx.absPath(a, link)));
    try testing.expectError(error.RootShare, resolvedMountPath(a, link));
    var env: std.process.Environ.Map = .init(a);
    if (writableShares(a, &env, normal, &.{link})) |_| return error.TestUnexpectedResult else |e| {
        try testing.expectEqualStrings("RootShare", @errorName(e));
    }
    try expectRootRefused(normal, try kvmArgs(a, "--share", link), &.{});
    try expectRootRefused(normal, try kvmArgs(a, "--share-ro", link), &.{});
}

test "a chain of symlinks to the root is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-chain-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const normal = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(normal);
    const first = try std.fmt.allocPrint(a, "{s}/first", .{parent});
    const second = try std.fmt.allocPrint(a, "{s}/second", .{parent});
    try makeSymlink("/", first);
    try makeSymlink(first, second);
    try testing.expect(isDir(second));
    try testing.expectError(error.RootShare, resolvedMountPath(a, second));
    try expectRootRefused(normal, try kvmArgs(a, "--share", second), &.{});
    try expectRootRefused(normal, try kvmArgs(a, "--share-ro", second), &.{});
}

test "proc self root is refused as a writable and a read-only share" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-proc-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const normal = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(normal);
    const proc_root = "/proc/self/root";
    try testing.expect(isDir(proc_root));
    try testing.expect(!isFilesystemRoot(try fsx.absPath(a, proc_root)));
    try testing.expectError(error.RootShare, resolvedMountPath(a, proc_root));
    try expectRootRefused(normal, try kvmArgs(a, "--share", proc_root), &.{});
    try expectRootRefused(normal, try kvmArgs(a, "--share-ro", proc_root), &.{});
}

test "a symlink to a normal directory is kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-oklink-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const normal = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    const beside = try std.fmt.allocPrint(a, "{s}/other", .{parent});
    try common.atomic.makedirs(normal);
    try common.atomic.makedirs(beside);
    const link = try std.fmt.allocPrint(a, "{s}/to-work", .{parent});
    try makeSymlink(normal, link);
    const link_abs = try fsx.absPath(a, link);
    try testing.expectEqualStrings(link_abs, try resolvedMountPath(a, link));
    var env: std.process.Environ.Map = .init(a);
    const got = try writableShares(a, &env, beside, &.{link});
    const beside_abs = try fsx.absPath(a, beside);
    var saw_link = false;
    var saw_beside = false;
    for (got) |p| {
        if (std.mem.eql(u8, p, link_abs)) saw_link = true;
        if (std.mem.eql(u8, p, beside_abs)) saw_beside = true;
    }
    try testing.expect(saw_link);
    try testing.expect(saw_beside);
    try expectShareKept(beside, try kvmArgs(a, "--share", link));
    try expectShareKept(beside, try kvmArgs(a, "--share-ro", link));
}

test "a second path to a normal directory is kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-bind-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const normal = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    const beside = try std.fmt.allocPrint(a, "{s}/other", .{parent});
    try common.atomic.makedirs(normal);
    try common.atomic.makedirs(beside);
    const fd = try fsx.openDir(fsx.cwd, normal, true);
    defer sys.close(fd);
    // /proc/self/fd/N is another path to the same directory, as a bind of
    // that directory is: the same device and inode, and not the root.
    const second = try std.fmt.allocPrint(a, "/proc/self/fd/{d}", .{fd});
    const root_st = try fsx.statAt(fsx.cwd, "/", true);
    const normal_st = try fsx.statAt(fsx.cwd, normal, true);
    const second_st = try fsx.statAt(fsx.cwd, second, true);
    try testing.expect(second_st.dev == normal_st.dev and second_st.ino == normal_st.ino);
    try testing.expect(second_st.dev != root_st.dev or second_st.ino != root_st.ino);
    const second_abs = try resolvedMountPath(a, second);
    var env: std.process.Environ.Map = .init(a);
    const got = try writableShares(a, &env, beside, &.{second});
    var saw = false;
    for (got) |p| if (std.mem.eql(u8, p, second_abs)) {
        saw = true;
    };
    try testing.expect(saw);
    // A directory on another file system stays shareable even when its
    // inode number is whatever that file system uses for its own root.
    const shm = try fsx.mkdtemp(a, "/dev/shm", "eb-local-shm-");
    defer fsx.deleteTree(a, fsx.cwd, shm) catch {};
    const shm_st = try fsx.statAt(fsx.cwd, shm, true);
    try testing.expect(shm_st.dev != root_st.dev);
    const shm_abs = try resolvedMountPath(a, shm);
    try testing.expectEqualStrings(try fsx.absPath(a, shm), shm_abs);
}

test "a writable variable that is a symlink to the root is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-home-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const normal = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(normal);
    const link = try std.fmt.allocPrint(a, "{s}/home-root", .{parent});
    try makeSymlink("/", link);
    var env: std.process.Environ.Map = .init(a);
    try env.put("HOME", link);
    if (writableShares(a, &env, normal, &.{})) |_| return error.TestUnexpectedResult else |e| {
        try testing.expectEqualStrings("RootShare", @errorName(e));
    }
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--", "true" };
    const home = [_][2][]const u8{.{ "HOME", link }};
    try expectRootRefused(normal, &args, &home);
}

fn makeFile(path: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    sys.close(fd);
}

fn chmodPath(path: []const u8, mode: linux.mode_t) !void {
    var buf: [sys.path_max:0]u8 = undefined;
    const rc = linux.fchmodat(linux.AT.FDCWD, (try sys.z(&buf, path)).ptr, mode);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
}

fn renamePath(old: []const u8, new: []const u8) !void {
    var ob: [sys.path_max:0]u8 = undefined;
    var nb: [sys.path_max:0]u8 = undefined;
    const rc = linux.renameat(linux.AT.FDCWD, (try sys.z(&ob, old)).ptr, linux.AT.FDCWD, (try sys.z(&nb, new)).ptr);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
}

fn expectSkipped(a: Allocator, normal: []const u8, bad: []const u8) !void {
    var env: std.process.Environ.Map = .init(a);
    const got = try writableShares(a, &env, normal, &.{bad});
    const normal_abs = try fsx.absPath(a, normal);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings(normal_abs, got[0]);
    try expectShareKept(normal, try kvmArgs(a, "--share", bad));
}

fn tempShare(a: Allocator, prefix: []const u8) !struct { parent: []u8, normal: []u8 } {
    const parent = try fsx.mkdtemp(a, "/tmp", prefix);
    const normal = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(normal);
    return .{ .parent = parent, .normal = normal };
}

test "a share through a regular file is skipped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tempShare(a, "eb-local-notdir-");
    defer fsx.deleteTree(a, fsx.cwd, dir.parent) catch {};
    const file = try std.fmt.allocPrint(a, "{s}/reg", .{dir.parent});
    const through = try std.fmt.allocPrint(a, "{s}/reg/child", .{dir.parent});
    try makeFile(file);
    try expectSkipped(a, dir.normal, through);
}

test "a share under an unsearchable directory is skipped" {
    if (linux.getuid() == 0) {
        std.debug.print("AccessDenied share: skipped, running as root\n", .{});
        return error.SkipZigTest;
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tempShare(a, "eb-local-eacces-");
    defer fsx.deleteTree(a, fsx.cwd, dir.parent) catch {};
    const locked = try std.fmt.allocPrint(a, "{s}/locked", .{dir.parent});
    const child = try std.fmt.allocPrint(a, "{s}/locked/child", .{dir.parent});
    try common.atomic.makedirs(child);
    try chmodPath(locked, 0);
    defer chmodPath(locked, 0o755) catch {};
    try expectSkipped(a, dir.normal, child);
}

test "a symbolic link loop is skipped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tempShare(a, "eb-local-loop-");
    defer fsx.deleteTree(a, fsx.cwd, dir.parent) catch {};
    const left = try std.fmt.allocPrint(a, "{s}/left", .{dir.parent});
    const right = try std.fmt.allocPrint(a, "{s}/right", .{dir.parent});
    try makeSymlink(right, left);
    try makeSymlink(left, right);
    try expectSkipped(a, dir.normal, left);
    var env: std.process.Environ.Map = .init(a);
    try env.put("HOME", left);
    const got = try writableShares(a, &env, dir.normal, &.{});
    const normal_abs = try fsx.absPath(a, dir.normal);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings(normal_abs, got[0]);
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--", "true" };
    const home = [_][2][]const u8{.{ "HOME", left }};
    const home_run = try captureKvm(dir.normal, &args, &home);
    defer testing.allocator.free(home_run.stderr);
    try testing.expectEqual(status_refused, home_run.code);
    try testing.expect(home_run.stderr.len != 0);
    try testing.expect(std.mem.indexOf(u8, home_run.stderr, "filesystem root") == null);
    const qemu_missing = std.mem.indexOf(u8, home_run.stderr, "virtiofsd") == null and std.mem.indexOf(u8, home_run.stderr, "not found") != null;
    const vfsd_missing = std.mem.eql(u8, home_run.stderr, "eb-local: vm-run: virtiofsd is not executable at /nonexistent/virtiofsd\n");
    try testing.expect(qemu_missing or vfsd_missing);
}

test "a link and .. keeps the normalised directory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tempShare(a, "eb-local-dotdot-");
    defer fsx.deleteTree(a, fsx.cwd, dir.parent) catch {};
    const payload = try std.fmt.allocPrint(a, "{s}/payload", .{dir.parent});
    try common.atomic.makedirs(payload);
    const link = try std.fmt.allocPrint(a, "{s}/to-usr", .{payload});
    try makeSymlink("/usr", link);
    const raw = try std.fmt.allocPrint(a, "{s}/to-usr/..", .{payload});
    const payload_abs = try fsx.absPath(a, payload);
    try testing.expectEqualStrings(payload_abs, try fsx.absPath(a, raw));
    try testing.expectEqualStrings(payload_abs, try resolvedMountPath(a, raw));
    var env: std.process.Environ.Map = .init(a);
    const got = try writableShares(a, &env, dir.normal, &.{raw});
    const normal_abs = try fsx.absPath(a, dir.normal);
    var saw_payload = false;
    var saw_normal = false;
    for (got) |p| {
        if (std.mem.eql(u8, p, payload_abs)) saw_payload = true;
        if (std.mem.eql(u8, p, normal_abs)) saw_normal = true;
    }
    try testing.expect(saw_payload);
    try testing.expect(saw_normal);
    try expectShareKept(dir.normal, try kvmArgs(a, "--share", raw));
}

fn sameInoChild(base: []const u8, ready_w: i32, go_r: i32) u8 {
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'R');
    if (pipeByte(go_r) != 'G') return 7;
    var base_buf: [sys.path_max]u8 = undefined;
    const tm = std.fmt.bufPrint(&base_buf, "{s}/tm", .{base}) catch return 3;
    var tm_zbuf: [sys.path_max:0]u8 = undefined;
    const tm_z = sys.z(&tm_zbuf, tm) catch return 3;
    if (linux.errno(linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS) return 3;
    if (linux.errno(linux.mount("tmpfs", tm_z.ptr, "tmpfs", 0, 0)) != .SUCCESS) return 4;
    var dir_buf: [sys.path_max]u8 = undefined;
    var n: u32 = 0;
    var matched: ?[]const u8 = null;
    const root = fsx.statAt(fsx.cwd, "/", true) catch return 8;
    while (n < 1024) : (n += 1) {
        const dir = std.fmt.bufPrint(&dir_buf, "{s}/d{d}", .{ tm, n }) catch return 8;
        var dz: [sys.path_max:0]u8 = undefined;
        const z = sys.z(&dz, dir) catch return 8;
        if (linux.errno(linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o755)) != .SUCCESS) return 8;
        const st = fsx.statAt(fsx.cwd, dir, true) catch return 8;
        if (st.dev != root.dev and st.ino == root.ino) {
            matched = dir;
            break;
        }
        // XFS uses 128 and btrfs 256 for the root inode. Past that number
        // without a match, the parent skips instead of failing the suite.
        if (st.ino > root.ino) return 2;
    }
    const dir = matched orelse return 2;
    var link_buf: [sys.path_max]u8 = undefined;
    var raw_buf: [sys.path_max]u8 = undefined;
    const link = std.fmt.bufPrint(&link_buf, "{s}/to-usr", .{dir}) catch return 9;
    const raw = std.fmt.bufPrint(&raw_buf, "{s}/to-usr/..", .{dir}) catch return 9;
    var tb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    if (linux.errno(linux.symlinkat((sys.z(&tb, "/usr") catch return 9).ptr, linux.AT.FDCWD, (sys.z(&lb, link) catch return 9).ptr)) != .SUCCESS) return 9;
    var arena_impl: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = arena_impl.allocator();
    const got = resolvedMountPath(a, raw) catch return 9;
    const want = fsx.absPath(a, dir) catch return 9;
    if (!std.mem.eql(u8, got, want)) return 10;
    const work = std.fmt.allocPrint(a, "{s}/work", .{base}) catch return 9;
    var env: std.process.Environ.Map = .init(a);
    const shares = writableShares(a, &env, work, &.{raw}) catch return 9;
    for (shares) |p| if (std.mem.eql(u8, p, want)) return 0;
    return 10;
}

fn writeText(path: []const u8, text: []const u8) bool {
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY }, 0) catch return false;
    defer sys.close(fd);
    sys.writeAll(fd, text) catch return false;
    return true;
}

fn pipeByte(fd: i32) ?u8 {
    var buf: [1]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &buf, 1);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return null;
                return buf[0];
            },
            .INTR => continue,
            else => return null,
        }
    }
}

fn putByte(fd: i32, b: u8) void {
    var buf = [1]u8{b};
    while (true) {
        const n = linux.write(fd, &buf, 1);
        switch (linux.errno(n)) {
            .SUCCESS => return,
            .INTR => continue,
            else => return,
        }
    }
}

fn isRootShare(a: Allocator, path: []const u8) bool {
    if (resolvedMountPath(a, path)) |_| {
        return false;
    } else |e| return e == error.RootShare;
}

fn bindRootChild(mnt: []const u8, raw: []const u8, ready_w: i32, go_r: i32) u8 {
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'R');
    if (pipeByte(go_r) != 'G') return 7;
    var mnt_buf: [sys.path_max:0]u8 = undefined;
    const mnt_z = sys.z(&mnt_buf, mnt) catch return 3;
    if (linux.errno(linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS) return 3;
    if (linux.errno(linux.mount("/", mnt_z.ptr, null, linux.MS.REC | linux.MS.BIND, 0)) != .SUCCESS) return 4;
    var arena_impl: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = arena_impl.allocator();
    if (!isRootShare(a, mnt)) return 5;
    if (!isRootShare(a, raw)) return 6;
    return 0;
}

test "a user namespace bind mount of / is a root share" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-userns-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const mnt = try std.fmt.allocPrint(a, "{s}/mnt", .{parent});
    const reg = try std.fmt.allocPrint(a, "{s}/reg", .{parent});
    try common.atomic.makedirs(mnt);
    try makeFile(reg);
    const raw = try std.fmt.allocPrint(a, "{s}/reg/../mnt", .{parent});
    var ready: [2]i32 = undefined;
    var go: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        linux.exit_group(bindRootChild(mnt, raw, ready[1], go[0]));
    }
    _ = linux.close(ready[1]);
    _ = linux.close(go[0]);
    const pid: linux.pid_t = @intCast(rc);
    const msg = pipeByte(ready[0]);
    if (msg == 'R') {
        var pbuf: [64]u8 = undefined;
        const setgroups = std.fmt.bufPrint(&pbuf, "/proc/{d}/setgroups", .{pid}) catch unreachable;
        var mapped = writeText(setgroups, "deny");
        if (mapped) {
            const uid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/uid_map", .{pid}) catch unreachable;
            const uid_text = std.fmt.allocPrint(a, "0 {d} 1\n", .{linux.getuid()}) catch "0 0 1\n";
            mapped = writeText(uid_map, uid_text);
        }
        if (mapped) {
            const gid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/gid_map", .{pid}) catch unreachable;
            const gid_text = std.fmt.allocPrint(a, "0 {d} 1\n", .{linux.getgid()}) catch "0 0 1\n";
            mapped = writeText(gid_map, gid_text);
        }
        putByte(go[1], if (mapped) 'G' else 'X');
    }
    _ = linux.close(ready[0]);
    _ = linux.close(go[1]);
    var raw_status: i32 = 0;
    while (true) {
        const w = linux.wait4(pid, &raw_status, 0, null);
        switch (linux.errno(w)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    const code: u8 = if (linux.W.IFEXITED(@bitCast(raw_status))) linux.W.EXITSTATUS(@bitCast(raw_status)) else 255;
    if (code == 2 or msg != 'R') {
        std.debug.print("user namespace bind: skipped, unshare is unavailable\n", .{});
        return error.SkipZigTest;
    }
    if (code != 0) {
        std.debug.print("user namespace bind: child status {d}\n", .{code});
        return error.TestUnexpectedResult;
    }
}

const preload_c =
    \\#define _GNU_SOURCE
    \\#include <dlfcn.h>
    \\#include <fcntl.h>
    \\#include <limits.h>
    \\#include <stdarg.h>
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\#include <string.h>
    \\#include <unistd.h>
    \\#include <sys/stat.h>
    \\
    \\typedef int (*openat_fn)(int, const char *, int, ...);
    \\typedef ssize_t (*readlink_fn)(const char *, char *, size_t);
    \\typedef ssize_t (*readlinkat_fn)(int, const char *, char *, size_t);
    \\
    \\static openat_fn real_openat;
    \\static readlink_fn real_readlink;
    \\static readlinkat_fn real_readlinkat;
    \\static int paused;
    \\static __thread int in_hook;
    \\
    \\static int is_proc_fd(const char *p) {
    \\    const char *fd;
    \\    if (!p) return 0;
    \\    fd = strstr(p, "/fd/");
    \\    if (!fd) return 0;
    \\    fd += 4;
    \\    if (*fd < '0' || *fd > '9') return 0;
    \\    while (*fd >= '0' && *fd <= '9') fd++;
    \\    return *fd == '\0';
    \\}
    \\
    \\static void pause_once(void) {
    \\    const char *ready;
    \\    const char *go;
    \\    int fd;
    \\    if (paused) return;
    \\    paused = 1;
    \\    ready = getenv("EBVM_PIN_READY");
    \\    go = getenv("EBVM_PIN_GO");
    \\    if (!ready || !go) return;
    \\    fd = open(ready, O_CREAT | O_WRONLY | O_TRUNC, 0644);
    \\    if (fd >= 0) close(fd);
    \\    while (access(go, F_OK) != 0) usleep(10000);
    \\}
    \\
    \\static int ends_with(const char *p, const char *suf) {
    \\    size_t n, m;
    \\    if (!p || !suf) return 0;
    \\    n = strlen(p);
    \\    m = strlen(suf);
    \\    if (n < m) return 0;
    \\    return memcmp(p + n - m, suf, m) == 0;
    \\}
    \\
    \\static int is_pin(const char *path) {
    \\    const char *watch;
    \\    const char *host;
    \\    if (!path) return 0;
    \\    watch = getenv("EBVM_PIN_WATCH");
    \\    if (watch && strcmp(path, watch) == 0) return 1;
    \\    host = getenv("EBVM_PIN_WATCH_HOST");
    \\    if (host && strcmp(path, host) == 0) return 1;
    \\    return ends_with(path, "/pin/d");
    \\}
    \\
    \\static void swap_job(void) {
    \\    const char *from;
    \\    const char *to;
    \\    const char *evil;
    \\    static int done;
    \\    if (done) return;
    \\    from = getenv("EBVM_PIN_SWAP_FROM");
    \\    to = getenv("EBVM_PIN_SWAP_TO");
    \\    evil = getenv("EBVM_PIN_SWAP_EVIL");
    \\    if (!from || !to || !evil) return;
    \\    done = 1;
    \\    if (rename(from, to) != 0) return;
    \\    symlink(evil, from);
    \\}
    \\
    \\static void note_marker(int dirfd) {
    \\    const char *log;
    \\    int fd;
    \\    char buf[16];
    \\    ssize_t n;
    \\    FILE *f;
    \\    log = getenv("EBVM_PIN_LOG");
    \\    if (!log) return;
    \\    fd = real_openat(dirfd, "MARKER", O_RDONLY, 0);
    \\    if (fd < 0) return;
    \\    n = read(fd, buf, sizeof buf - 1);
    \\    close(fd);
    \\    if (n <= 0) return;
    \\    buf[n] = 0;
    \\    f = fopen(log, "a");
    \\    if (!f) return;
    \\    if (strncmp(buf, "GOOD", 4) == 0) fprintf(f, "MARKER GOOD\\n");
    \\    else if (strncmp(buf, "EVIL", 4) == 0) fprintf(f, "MARKER EVIL\\n");
    \\    else fprintf(f, "MARKER OTHER\\n");
    \\    fclose(f);
    \\}
    \\
    \\static void note_dir(int fd, const char *path) {
    \\    const char *log;
    \\    struct statx sx;
    \\    FILE *f;
    \\    if (!path || path[0] != '/' || strcmp(path, "/") == 0) return;
    \\    if (strncmp(path, "/proc", 5) == 0) return;
    \\    log = getenv("EBVM_PIN_LOG");
    \\    if (!log) return;
    \\    memset(&sx, 0, sizeof sx);
    \\    if (statx(fd, "", AT_EMPTY_PATH, STATX_BASIC_STATS, &sx) != 0) return;
    \\    if (!S_ISDIR(sx.stx_mode)) return;
    \\    f = fopen(log, "a");
    \\    if (!f) return;
    \\    fprintf(f, "%u %u %llu %s\n", sx.stx_dev_major, sx.stx_dev_minor,
    \\            (unsigned long long)sx.stx_ino, path);
    \\    fclose(f);
    \\}
    \\
    \\ssize_t readlink(const char *path, char *buf, size_t n) {
    \\    ssize_t r;
    \\    if (!real_readlink) real_readlink = (readlink_fn)dlsym(RTLD_NEXT, "readlink");
    \\    r = real_readlink(path, buf, n);
    \\    if (r >= 0 && is_proc_fd(path)) pause_once();
    \\    return r;
    \\}
    \\
    \\ssize_t readlinkat(int dirfd, const char *path, char *buf, size_t n) {
    \\    ssize_t r;
    \\    if (!real_readlinkat) real_readlinkat = (readlinkat_fn)dlsym(RTLD_NEXT, "readlinkat");
    \\    r = real_readlinkat(dirfd, path, buf, n);
    \\    if (r >= 0 && is_proc_fd(path)) pause_once();
    \\    return r;
    \\}
    \\
    \\int openat(int dirfd, const char *path, int flags, ...) {
    \\    int mode = 0;
    \\    int fd;
    \\    if (flags & O_CREAT) {
    \\        va_list ap;
    \\        va_start(ap, flags);
    \\        mode = va_arg(ap, int);
    \\        va_end(ap);
    \\    }
    \\    if (!real_openat) real_openat = (openat_fn)dlsym(RTLD_NEXT, "openat");
    \\    if (in_hook) return real_openat(dirfd, path, flags, mode);
    \\    in_hook = 1;
    \\    if (is_pin(path)) swap_job();
    \\    fd = real_openat(dirfd, path, flags, mode);
    \\    if (fd >= 0) {
    \\        note_dir(fd, path);
    \\        if (is_pin(path)) note_marker(fd);
    \\    }
    \\    in_hook = 0;
    \\    return fd;
    \\}
    \\
    \\typedef char *(*realpath_fn)(const char *, char *);
    \\static realpath_fn real_realpath;
    \\
    \\/* dlsym can return the GLIBC_2.2.5 realpath, which refuses a NULL buffer
    \\   with EINVAL, so always hand it one. */
    \\static char *call_realpath(const char *path, char *resolved) {
    \\    char *buf;
    \\    char *r;
    \\    if (resolved) return real_realpath(path, resolved);
    \\    buf = malloc(PATH_MAX);
    \\    if (!buf) return NULL;
    \\    r = real_realpath(path, buf);
    \\    if (!r) free(buf);
    \\    return r;
    \\}
    \\
    \\static int swap_wanted(void) {
    \\    return getenv("EBVM_PIN_SWAP_FROM") && getenv("EBVM_PIN_SWAP_TO") && getenv("EBVM_PIN_SWAP_EVIL");
    \\}
    \\
    \\char *realpath(const char *path, char *resolved) {
    \\    char *r;
    \\    int fd;
    \\    if (!real_realpath) real_realpath = (realpath_fn)dlsym(RTLD_NEXT, "realpath");
    \\    if (!swap_wanted() || in_hook) return call_realpath(path, resolved);
    \\    in_hook = 1;
    \\    if (!real_openat) real_openat = (openat_fn)dlsym(RTLD_NEXT, "openat");
    \\    if (is_pin(path)) swap_job();
    \\    r = call_realpath(path, resolved);
    \\    if (r && is_pin(path)) {
    \\        fd = real_openat(AT_FDCWD, r, O_RDONLY | O_DIRECTORY, 0);
    \\        if (fd >= 0) {
    \\            note_dir(fd, path);
    \\            note_marker(fd);
    \\            close(fd);
    \\        }
    \\    }
    \\    in_hook = 0;
    \\    return r;
    \\}
;

fn fileExists(path: []const u8) bool {
    _ = fsx.statAt(fsx.cwd, path, false) catch return false;
    return true;
}

fn sleepMs(ms: i64) void {
    const nsec: @FieldType(linux.timespec, "nsec") = @intCast(ms * std.time.ns_per_ms);
    var ts: linux.timespec = .{ .sec = 0, .nsec = nsec };
    _ = linux.nanosleep(&ts, null);
}

fn exitCode(pid: linux.pid_t) u8 {
    const status = waitFor(pid);
    if (!linux.W.IFEXITED(status)) return 255;
    return linux.W.EXITSTATUS(status);
}

fn unshareWorks() bool {
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return false;
    if (rc == 0) {
        const u = linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS);
        linux.exit_group(if (linux.errno(u) == .SUCCESS) 0 else 2);
    }
    return exitCode(@intCast(rc)) == 0;
}

fn envField(text: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |s| {
        if (s.len <= name.len or s[name.len] != '=') continue;
        if (!std.mem.eql(u8, s[0..name.len], name)) continue;
        return s[name.len + 1 ..];
    }
    return null;
}

fn inheritedEnvp(a: Allocator) !proc.Envp {
    var env: std.process.Environ.Map = .init(a);
    const text = readSmall(a, "/proc/self/environ") orelse return error.Unexpected;
    defer a.free(text);
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |s| {
        if (s.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (eq == 0) continue;
        env.put(s[0..eq], s[eq + 1 ..]) catch continue;
    }
    return envBlock(a, &env, &.{});
}

fn programPath(a: Allocator, name: []const u8, extra: []const []const u8) ?[]const u8 {
    const text = readSmall(a, "/proc/self/environ") orelse return null;
    defer a.free(text);
    var env: std.process.Environ.Map = .init(a);
    if (envField(text, "PATH")) |p| env.put("PATH", p) catch return null;
    if (std.mem.eql(u8, name, "virtiofsd")) {
        if (envField(text, "EB_LOCAL_VIRTIOFSD")) |p| {
            if (p.len != 0 and executable(a, p)) return a.dupe(u8, p) catch null;
        }
    }
    var extras: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, name, "zig")) {
        if (envField(text, "HOME")) |home| if (home.len != 0) {
            extras.append(a, std.fmt.allocPrint(a, "{s}/zig", .{home}) catch return null) catch return null;
        };
    }
    for (extra) |d| extras.append(a, d) catch return null;
    return locate(a, &env, name, extras.items);
}

fn compileHook(a: Allocator, parent: []const u8) ![]const u8 {
    const src = try std.fmt.allocPrint(a, "{s}/hook.c", .{parent});
    const so = try std.fmt.allocPrint(a, "{s}/hook.so", .{parent});
    try writeFile(src, preload_c, 0o644);
    if (programPath(a, "cc", &.{ "/usr/bin", "/bin" })) |cc| {
        const argv = [_][]const u8{ cc, "-shared", "-fPIC", "-o", so, src, "-ldl" };
        if (try runInherited(a, &argv) != 0) {
            std.debug.print("pinned virtiofsd: open hook did not compile\n", .{});
            return error.TestUnexpectedResult;
        }
        return so;
    }
    const zig_bin = programPath(a, "zig", &.{}) orelse {
        std.debug.print("pinned virtiofsd: skipped, no compiler for the open hook\n", .{});
        return error.SkipZigTest;
    };
    const triple = if (host_arch == .x86_64) "x86_64-linux-gnu" else "aarch64-linux-gnu";
    const argv = [_][]const u8{ zig_bin, "cc", "-target", triple, "-shared", "-fPIC", "-o", so, src, "-ldl" };
    if (try runInherited(a, &argv) != 0) {
        std.debug.print("pinned virtiofsd: open hook did not compile\n", .{});
        return error.TestUnexpectedResult;
    }
    return so;
}

fn runInherited(a: Allocator, argv: []const []const u8) !u8 {
    const sp = try spawn(a, argv, try inheritedEnvp(a));
    return exitCode(sp.pid);
}

const Prepared = struct {
    parent: []u8,
    dir: []u8,
    kept: []u8,
    pin: []u8,
    fd: fsx.fd_t,
};

fn prepareSwap(a: Allocator, prefix: []const u8) !Prepared {
    const parent = try fsx.mkdtemp(a, "/tmp", prefix);
    errdefer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const dir = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(dir);
    const fd = try openWritableShare(dir);
    errdefer sys.close(fd);
    const kept = try std.fmt.allocPrint(a, "{s}/kept", .{parent});
    try renamePath(dir, kept);
    try makeSymlink("/", dir);
    const pin_root = try std.fmt.allocPrint(a, "{s}/pin", .{parent});
    try common.atomic.makedirs(pin_root);
    const pin = try std.fmt.allocPrint(a, "{s}/d", .{pin_root});
    return .{ .parent = parent, .dir = dir, .kept = kept, .pin = pin, .fd = fd };
}

fn replaceKept(a: Allocator, parent: []const u8, kept: []const u8) !void {
    const aside = try std.fmt.allocPrint(a, "{s}/aside", .{parent});
    try renamePath(kept, aside);
    try common.atomic.makedirs(kept);
}

fn logServes(text: []const u8, want: fsx.Stat, pin: []const u8) bool {
    var ok = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, ' ');
        const maj_s = parts.next() orelse continue;
        const min_s = parts.next() orelse continue;
        const ino_s = parts.next() orelse continue;
        const path = parts.rest();
        if (std.mem.indexOf(u8, path, pin) == null and !std.mem.endsWith(u8, path, "/pin/d")) continue;
        const maj = std.fmt.parseInt(u32, maj_s, 10) catch continue;
        const min = std.fmt.parseInt(u32, min_s, 10) catch continue;
        const ino = std.fmt.parseInt(u64, ino_s, 10) catch continue;
        const dev = (@as(u64, maj) << 32) | min;
        if (dev != want.dev or ino != want.ino) return false;
        ok = true;
    }
    return ok;
}

fn readFileSmall(path: []const u8, buf: []u8) ?[]const u8 {
    const fd = sys.openat(fsx.cwd, path, .{}, 0) catch return null;
    defer sys.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return buf[0..n];
}

fn ppidOf(pid: linux.pid_t) ?linux.pid_t {
    var path: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}) catch return null;
    var buf: [512]u8 = undefined;
    const text = readFileSmall(p, &buf) orelse return null;
    const r = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeAny(u8, text[r + 1 ..], " ");
    _ = it.next();
    const pp = it.next() orelse return null;
    return std.fmt.parseInt(linux.pid_t, pp, 10) catch null;
}

fn procInode(pid: linux.pid_t, want: fsx.Stat) bool {
    // `/proc/<pid>/root` is `/` for every process that has not pivoted, so it
    // cannot identify the share when the share is the host root.
    var buf: [80]u8 = undefined;
    var n: u32 = 0;
    while (n < 48) : (n += 1) {
        const p = std.fmt.bufPrint(&buf, "/proc/{d}/fd/{d}", .{ pid, n }) catch return false;
        if (statMatches(p, want)) return true;
    }
    return false;
}

fn treeServes(root_pid: linux.pid_t, want: fsx.Stat) bool {
    if (procInode(root_pid, want)) return true;
    const dirfd = fsx.openDir(fsx.cwd, "/proc", false) catch return false;
    defer sys.close(dirfd);
    var it = fsx.DirIter.init(std.heap.page_allocator, dirfd) catch return false;
    defer it.deinit(std.heap.page_allocator);
    while (it.next() catch null) |e| {
        const pid = std.fmt.parseInt(linux.pid_t, e.name, 10) catch continue;
        const pp = ppidOf(pid) orelse continue;
        const hit = if (pp == root_pid)
            true
        else if (ppidOf(pp)) |g|
            g == root_pid
        else
            false;
        if (hit and procInode(pid, want)) return true;
    }
    return false;
}

fn killServed(root_pid: linux.pid_t) void {
    const dirfd = fsx.openDir(fsx.cwd, "/proc", false) catch {
        _ = linux.kill(root_pid, .KILL);
        _ = waitFor(root_pid);
        return;
    };
    defer sys.close(dirfd);
    var it = fsx.DirIter.init(std.heap.page_allocator, dirfd) catch {
        _ = linux.kill(root_pid, .KILL);
        _ = waitFor(root_pid);
        return;
    };
    defer it.deinit(std.heap.page_allocator);
    var kids: [32]linux.pid_t = undefined;
    var n: usize = 0;
    while (it.next() catch null) |e| {
        const pid = std.fmt.parseInt(linux.pid_t, e.name, 10) catch continue;
        const pp = ppidOf(pid) orelse continue;
        const hit = if (pp == root_pid)
            true
        else if (ppidOf(pp)) |g|
            g == root_pid
        else
            false;
        if (hit and n < kids.len) {
            kids[n] = pid;
            n += 1;
        }
    }
    for (kids[0..n]) |k| _ = linux.kill(k, .KILL);
    _ = linux.kill(root_pid, .KILL);
    _ = waitFor(root_pid);
}

fn pinChild(fd: linux.fd_t, pin_path: []const u8, decoy: []const u8, replaced: []const u8, ready_w: i32, go_r: i32) u8 {
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'R');
    const go = pipeByte(go_r);
    if (go == null or go.? != 'G') return 7;
    if (!mountPinned(fd, pin_path, false)) return 4;
    const want = fsx.fstat(fd) catch return 5;
    if (!statMatches(pin_path, want)) return 6;
    if (statMatches(decoy, want)) return 8;
    if (statMatches(replaced, want)) return 8;
    if (!cloexecSet(fd)) return 9;
    return 0;
}

fn namespaceServe(
    vfsd: []const u8,
    pin_path: []const u8,
    sock: []const u8,
    host_path: []const u8,
    err_path: []const u8,
    fd: linux.fd_t,
    ready_w: i32,
    go_r: i32,
) u8 {
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'R');
    const go = pipeByte(go_r);
    if (go == null or go.? != 'G') return 7;
    if (!mountPinned(fd, pin_path, false)) return 4;
    const want = fsx.fstat(fd) catch return 5;
    if (!statMatches(pin_path, want)) return 6;
    putByte(ready_w, 'P');
    const swapped = pipeByte(go_r);
    if (swapped == null or swapped.? != 'S') return 7;
    if (statMatches(host_path, want)) return 8;
    var bin_buf: [sys.path_max:0]u8 = undefined;
    var sock_buf: [sys.path_max:0]u8 = undefined;
    var dir_buf: [sys.path_max:0]u8 = undefined;
    var path_buf: [32:0]u8 = undefined;
    const bin_z = std.fmt.bufPrintSentinel(&bin_buf, "{s}", .{vfsd}, 0) catch return 3;
    const sock_z = std.fmt.bufPrintSentinel(&sock_buf, "--socket-path={s}", .{sock}, 0) catch return 3;
    const dir_z = std.fmt.bufPrintSentinel(&dir_buf, "--shared-dir={s}", .{pin_path}, 0) catch return 3;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "PATH=/usr/bin:/bin", .{}, 0) catch return 3;
    const argv = [_:null]?[*:0]const u8{
        bin_z.ptr,
        sock_z.ptr,
        dir_z.ptr,
        "--sandbox=namespace".ptr,
        "--cache=never".ptr,
        "--log-level=error".ptr,
    };
    const envp = [_:null]?[*:0]const u8{path_z.ptr};
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return 12;
    if (rc == 0) {
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
        var err_buf: [sys.path_max]u8 = undefined;
        const err_use = hostOld(&err_buf, err_path) orelse linux.exit_group(3);
        const efd = sys.openat(fsx.cwd, err_use, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch linux.exit_group(12);
        _ = linux.dup2(efd, 2);
        _ = linux.close(efd);
        const nfd = sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch linux.exit_group(12);
        _ = linux.dup2(nfd, 1);
        _ = linux.close(nfd);
        _ = linux.execve(bin_z.ptr, &argv, &envp);
        linux.exit_group(127);
    }
    const vpid: linux.pid_t = @intCast(rc);
    var i: u32 = 0;
    while (i < 200) : (i += 1) {
        if (treeServes(vpid, want)) {
            killServed(vpid);
            return 0;
        }
        sleepMs(20);
    }
    killServed(vpid);
    return 11;
}

test "a read-only share that is not a directory is left out of the virtiofsd arguments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-roskip-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    var restore: ?[]const u8 = null;
    defer if (restore) |p| chmodPath(p, 0o755) catch {};
    const normal = try std.fmt.allocPrint(a, "{s}/kept-ro", .{parent});
    try common.atomic.makedirs(normal);
    const missing = try std.fmt.allocPrint(a, "{s}/missing-ro", .{parent});
    const file = try std.fmt.allocPrint(a, "{s}/reg-ro", .{parent});
    const through = try std.fmt.allocPrint(a, "{s}/reg-ro/child", .{parent});
    try makeFile(file);
    const left = try std.fmt.allocPrint(a, "{s}/loop-a", .{parent});
    const right = try std.fmt.allocPrint(a, "{s}/loop-b", .{parent});
    try makeSymlink(right, left);
    try makeSymlink(left, right);
    const link = try std.fmt.allocPrint(a, "{s}/to-kept", .{parent});
    try makeSymlink(normal, link);
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(a, missing);
    try paths.append(a, through);
    try paths.append(a, left);
    const locked_child = try std.fmt.allocPrint(a, "{s}/locked-ro/child", .{parent});
    if (linux.getuid() != 0) {
        try common.atomic.makedirs(locked_child);
        const locked = try std.fmt.allocPrint(a, "{s}/locked-ro", .{parent});
        try chmodPath(locked, 0);
        restore = locked;
        try paths.append(a, locked_child);
    }
    try paths.append(a, normal);
    try paths.append(a, link);
    const got = try readOnlyShares(a, paths.items);
    const normal_abs = try fsx.absPath(a, normal);
    const link_abs = try fsx.absPath(a, link);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings(normal_abs, got[0]);
    try testing.expectEqualStrings(link_abs, got[1]);
    const banned = [_][]const u8{ missing, through, left, locked_child };
    for (got) |p| {
        const dir_fd = try fsx.openDir(fsx.cwd, p, true);
        defer sys.close(dir_fd);
        const pin = "/ebvm-pin/ro0";
        const argv = try virtiofsdArgv(a, "/bin/virtiofsd", parent, .{
            .tag = "ro0",
            .host = p,
            .guest = p,
            .readonly = true,
            .dir_fd = dir_fd,
            .pin = pin,
        });
        const want = try std.fmt.allocPrint(a, "--shared-dir={s}", .{pin});
        var saw = false;
        for (argv) |arg| {
            for (banned) |bad| try testing.expect(std.mem.indexOf(u8, arg, bad) == null);
            if (std.mem.eql(u8, arg, want)) saw = true;
        }
        try testing.expect(saw);
    }
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, "--mode");
    try args.append(a, "kvm");
    try args.append(a, "--cpu-target");
    try args.append(a, "x86_64/amd/zen4");
    for (paths.items) |p| {
        try args.append(a, "--share-ro");
        try args.append(a, p);
    }
    try args.append(a, "--");
    try args.append(a, "true");
    try expectShareKept(normal, args.items);
}

test "a swapped writable share is pinned to the opened inode" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prep = try prepareSwap(a, "eb-local-pin-");
    defer fsx.deleteTree(a, fsx.cwd, prep.parent) catch {};
    defer sys.close(prep.fd);
    const root = try fsx.statAt(fsx.cwd, "/", true);
    try testing.expect(landsOnRoot(prep.dir, root));
    const want = try fsx.fstat(prep.fd);
    try testing.expect(want.dev != root.dev or want.ino != root.ino);
    try replaceKept(a, prep.parent, prep.kept);
    try testing.expect(!statMatches(prep.dir, want));
    try testing.expect(!statMatches(prep.kept, want));
    try testing.expect(cloexecSet(prep.fd));
    const argv = try virtiofsdArgv(a, "/bin/virtiofsd", prep.parent, .{
        .tag = "rw0",
        .host = prep.dir,
        .guest = prep.dir,
        .readonly = false,
        .cache = "auto",
        .dir_fd = prep.fd,
        .pin = prep.pin,
    });
    const shared = try std.fmt.allocPrint(a, "--shared-dir={s}", .{prep.pin});
    var saw = false;
    for (argv) |arg| {
        try testing.expect(std.mem.indexOf(u8, arg, "/proc/") == null);
        try testing.expect(std.mem.indexOf(u8, arg, prep.dir) == null);
        try testing.expect(std.mem.indexOf(u8, arg, prep.kept) == null);
        if (std.mem.eql(u8, arg, shared)) saw = true;
    }
    try testing.expect(saw);
    try testing.expectEqualStrings("--sandbox=none", argv[3]);
    const text = try mountsFile(a, &.{.{
        .tag = "rw0",
        .host = prep.dir,
        .guest = prep.dir,
        .readonly = false,
        .dir_fd = prep.fd,
        .pin = prep.pin,
    }}, false);
    try testing.expect(std.mem.indexOf(u8, text, prep.dir) != null);
    try testing.expect(std.mem.indexOf(u8, text, prep.pin) == null);
    try testing.expect(std.mem.indexOf(u8, text, "/proc/") == null);
    var ready: [2]i32 = .{ -1, -1 };
    var go: [2]i32 = .{ -1, -1 };
    defer {
        if (ready[0] >= 0) _ = linux.close(ready[0]);
        if (ready[1] >= 0) _ = linux.close(ready[1]);
        if (go[0] >= 0) _ = linux.close(go[0]);
        if (go[1] >= 0) _ = linux.close(go[1]);
    }
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
        linux.exit_group(pinChild(prep.fd, prep.pin, prep.dir, prep.kept, ready[1], go[0]));
    }
    _ = linux.close(ready[1]);
    ready[1] = -1;
    _ = linux.close(go[0]);
    go[0] = -1;
    const pid: linux.pid_t = @intCast(rc);
    const msg = pipeByte(ready[0]);
    if (msg == null or msg.? != 'R') {
        const code = exitCode(pid);
        if (code == 2 or msg == null) {
            std.debug.print("pinned share: skipped, unshare is unavailable\n", .{});
            return error.SkipZigTest;
        }
        std.debug.print("pinned share: child status {d}\n", .{code});
        return error.TestUnexpectedResult;
    }
    if (!writeIdMap(pid)) {
        putByte(go[1], 'X');
        _ = exitCode(pid);
        return error.TestUnexpectedResult;
    }
    putByte(go[1], 'G');
    const code = exitCode(pid);
    if (code != 0) {
        std.debug.print("pinned share: child status {d}\n", .{code});
        return error.TestUnexpectedResult;
    }
    try testing.expect(cloexecSet(prep.fd));
    const still = try fsx.fstat(prep.fd);
    try testing.expect(still.dev == want.dev and still.ino == want.ino);
}

test "virtiofsd serves the pinned inode after the host path is replaced" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vfsd = programPath(a, "virtiofsd", &.{ "/usr/libexec", "/usr/lib/virtiofsd", "/usr/lib", "/usr/bin" }) orelse {
        std.debug.print("pinned virtiofsd: skipped, virtiofsd is not installed\n", .{});
        return error.SkipZigTest;
    };
    if (!unshareWorks()) {
        std.debug.print("pinned virtiofsd: skipped, unshare is unavailable\n", .{});
        return error.SkipZigTest;
    }
    const prep = try prepareSwap(a, "eb-local-vfs-");
    defer fsx.deleteTree(a, fsx.cwd, prep.parent) catch {};
    defer sys.close(prep.fd);
    const want = try fsx.fstat(prep.fd);
    const so = try compileHook(a, prep.parent);
    const log_path = try std.fmt.allocPrint(a, "{s}/open.log", .{prep.parent});
    const ready_path = try std.fmt.allocPrint(a, "{s}/ready", .{prep.parent});
    const go_path = try std.fmt.allocPrint(a, "{s}/go", .{prep.parent});
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const envp = try envBlock(a, &env, &.{
        .{ "LD_PRELOAD", so },
        .{ "EBVM_PIN_LOG", log_path },
        .{ "EBVM_PIN_READY", ready_path },
        .{ "EBVM_PIN_GO", go_path },
    });
    const base = try virtiofsdArgv(a, vfsd, prep.parent, .{
        .tag = "rw0",
        .host = prep.dir,
        .guest = prep.dir,
        .readonly = false,
        .cache = "never",
        .dir_fd = prep.fd,
        .pin = prep.pin,
    });
    var argv_list: std.ArrayList([]const u8) = .empty;
    for (base) |arg| try argv_list.append(a, arg);
    try argv_list.append(a, "--inode-file-handles=prefer");
    const sp = spawnPinned(a, argv_list.items, envp, prep.fd, prep.pin, false) catch |e| {
        std.debug.print("pinned virtiofsd: spawn {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    defer {
        writeFile(go_path, "1", 0o644) catch {};
        _ = linux.kill(sp.pid, .KILL);
        _ = waitFor(sp.pid);
    }
    var swapped = false;
    var served = false;
    var i: u32 = 0;
    while (i < 300) : (i += 1) {
        if (!swapped and fileExists(ready_path)) {
            try replaceKept(a, prep.parent, prep.kept);
            swapped = true;
            try writeFile(go_path, "1", 0o644);
        }
        if (!swapped and i == 40) {
            try replaceKept(a, prep.parent, prep.kept);
            swapped = true;
        }
        if (swapped) {
            if (readSmall(a, log_path)) |text| {
                defer a.free(text);
                if (logServes(text, want, prep.pin)) {
                    served = true;
                    break;
                }
            }
        }
        sleepMs(15);
    }
    if (!served) {
        if (readSmall(a, log_path)) |text| {
            defer a.free(text);
            const n = @min(text.len, 400);
            std.debug.print("pinned virtiofsd log: {s}\n", .{text[0..n]});
        } else std.debug.print("pinned virtiofsd: no open log\n", .{});
        return error.TestUnexpectedResult;
    }
    try testing.expect(!statMatches(prep.kept, want));
    try testing.expect(statMatches(try std.fmt.allocPrint(a, "{s}/aside", .{prep.parent}), want));
    try testing.expect(cloexecSet(prep.fd));
}

test "virtiofsd namespace mode serves the pinned inode" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vfsd = programPath(a, "virtiofsd", &.{ "/usr/libexec", "/usr/lib/virtiofsd", "/usr/lib", "/usr/bin" }) orelse {
        std.debug.print("pinned virtiofsd namespace: skipped, virtiofsd is not installed\n", .{});
        return error.SkipZigTest;
    };
    const prep = try prepareSwap(a, "eb-local-ns-");
    defer fsx.deleteTree(a, fsx.cwd, prep.parent) catch {};
    defer sys.close(prep.fd);
    const sock = try std.fmt.allocPrint(a, "{s}/ns.sock", .{prep.parent});
    const err_path = try std.fmt.allocPrint(a, "{s}/vfs.err", .{prep.parent});
    var ready: [2]i32 = .{ -1, -1 };
    var go: [2]i32 = .{ -1, -1 };
    defer {
        if (ready[0] >= 0) _ = linux.close(ready[0]);
        if (ready[1] >= 0) _ = linux.close(ready[1]);
        if (go[0] >= 0) _ = linux.close(go[0]);
        if (go[1] >= 0) _ = linux.close(go[1]);
    }
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
        linux.exit_group(namespaceServe(vfsd, prep.pin, sock, prep.kept, err_path, prep.fd, ready[1], go[0]));
    }
    _ = linux.close(ready[1]);
    ready[1] = -1;
    _ = linux.close(go[0]);
    go[0] = -1;
    const pid: linux.pid_t = @intCast(rc);
    const first = pipeByte(ready[0]);
    if (first == null or first.? != 'R') {
        const code = exitCode(pid);
        if (code == 2 or first == null) {
            std.debug.print("pinned virtiofsd namespace: skipped, unshare is unavailable\n", .{});
            return error.SkipZigTest;
        }
        std.debug.print("pinned virtiofsd namespace: child status {d}\n", .{code});
        return error.TestUnexpectedResult;
    }
    if (!writeIdMap(pid)) {
        putByte(go[1], 'X');
        _ = exitCode(pid);
        return error.TestUnexpectedResult;
    }
    putByte(go[1], 'G');
    const second = pipeByte(ready[0]);
    if (second == null or second.? != 'P') {
        const code = exitCode(pid);
        std.debug.print("pinned virtiofsd namespace: pin status {d}\n", .{code});
        return error.TestUnexpectedResult;
    }
    try replaceKept(a, prep.parent, prep.kept);
    putByte(go[1], 'S');
    const code = exitCode(pid);
    if (code != 0) {
        if (readSmall(a, err_path)) |text| {
            defer a.free(text);
            const n = @min(text.len, 500);
            std.debug.print("pinned virtiofsd namespace stderr: {s}\n", .{text[0..n]});
        }
        std.debug.print("pinned virtiofsd namespace: child status {d}\n", .{code});
        return error.TestUnexpectedResult;
    }
    const want = try fsx.fstat(prep.fd);
    try testing.expect(!statMatches(prep.kept, want));
    try testing.expect(cloexecSet(prep.fd));
}

fn runUserNs(label: []const u8, ctx: *anyopaque, body: *const fn (*anyopaque, i32, i32) u8) !void {
    var ready: [2]i32 = .{ -1, -1 };
    var go: [2]i32 = .{ -1, -1 };
    defer {
        if (ready[0] >= 0) _ = linux.close(ready[0]);
        if (ready[1] >= 0) _ = linux.close(ready[1]);
        if (go[0] >= 0) _ = linux.close(go[0]);
        if (go[1] >= 0) _ = linux.close(go[1]);
    }
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
        linux.exit_group(body(ctx, ready[1], go[0]));
    }
    _ = linux.close(ready[1]);
    ready[1] = -1;
    _ = linux.close(go[0]);
    go[0] = -1;
    const pid: linux.pid_t = @intCast(rc);
    const msg = pipeByte(ready[0]);
    if (msg == null or msg.? != 'R') {
        const code = exitCode(pid);
        if (code == 2 or msg == null) {
            std.debug.print("{s}: skipped, unshare is unavailable\n", .{label});
            return error.SkipZigTest;
        }
        std.debug.print("{s}: child status {d}\n", .{ label, code });
        return error.TestUnexpectedResult;
    }
    if (!writeIdMap(pid)) {
        putByte(go[1], 'X');
        _ = exitCode(pid);
        return error.TestUnexpectedResult;
    }
    putByte(go[1], 'G');
    const code = exitCode(pid);
    if (code != 0) {
        std.debug.print("{s}: child status {d}\n", .{ label, code });
        return error.TestUnexpectedResult;
    }
}

const JobSwap = struct {
    fd: linux.fd_t,
    pin: []const u8,
    job: []const u8,
    job_real: []const u8,
    evil: []const u8,
    evil_marker: []const u8,
};

fn pivotSwapRun(ctx: *anyopaque, ready_w: i32, go_r: i32) u8 {
    const c: *JobSwap = @ptrCast(@alignCast(ctx));
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'R');
    const go = pipeByte(go_r);
    if (go == null or go.? != 'G') return 7;
    if (!mountPinned(c.fd, c.pin, false)) return 4;
    const root_fd = sys.openat(fsx.cwd, "/", .{ .DIRECTORY = true }, 0) catch return 5;
    if (!isTmpfs(root_fd)) {
        sys.close(root_fd);
        return 5;
    }
    sys.close(root_fd);
    var from_buf: [sys.path_max:0]u8 = undefined;
    var to_buf: [sys.path_max:0]u8 = undefined;
    var evil_buf: [sys.path_max:0]u8 = undefined;
    const from = std.fmt.bufPrintSentinel(&from_buf, "{s}{s}", .{ pinned_old_root, c.job }, 0) catch return 3;
    const to = std.fmt.bufPrintSentinel(&to_buf, "{s}{s}", .{ pinned_old_root, c.job_real }, 0) catch return 3;
    const evil_z = std.fmt.bufPrintSentinel(&evil_buf, "{s}{s}", .{ pinned_old_root, c.evil }, 0) catch return 3;
    if (linux.errno(linux.renameat(linux.AT.FDCWD, from.ptr, linux.AT.FDCWD, to.ptr)) != .SUCCESS) return 10;
    if (linux.errno(linux.symlinkat(evil_z.ptr, linux.AT.FDCWD, from.ptr)) != .SUCCESS) return 11;
    var pin_buf: [sys.path_max]u8 = undefined;
    var evil_m: [sys.path_max]u8 = undefined;
    const pin_marker = std.fmt.bufPrint(&pin_buf, "{s}/MARKER", .{c.pin}) catch return 3;
    const evil_marker = std.fmt.bufPrint(&evil_m, "{s}{s}", .{ pinned_old_root, c.evil_marker }) catch return 3;
    var good: [16]u8 = undefined;
    var bad: [16]u8 = undefined;
    const good_text = readFileSmall(pin_marker, &good) orelse return 6;
    if (!std.mem.startsWith(u8, good_text, "GOOD")) return 12;
    const bad_text = readFileSmall(evil_marker, &bad) orelse return 15;
    if (!std.mem.startsWith(u8, bad_text, "EVIL")) return 16;
    const want = fsx.fstat(c.fd) catch return 13;
    if (!statMatches(c.pin, want)) return 14;
    return 0;
}

const NestedShare = struct {
    fd: linux.fd_t,
    share: []const u8,
    pin: []const u8,
};

fn nestedShareRun(ctx: *anyopaque, ready_w: i32, go_r: i32) u8 {
    const c: *NestedShare = @ptrCast(@alignCast(ctx));
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'R');
    const go = pipeByte(go_r);
    if (go == null or go.? != 'G') return 7;
    var nested_buf: [sys.path_max]u8 = undefined;
    const nested = std.fmt.bufPrint(&nested_buf, "{s}/nested", .{c.share}) catch return 3;
    var nz: [sys.path_max:0]u8 = undefined;
    const nested_z = sys.z(&nz, nested) catch return 3;
    if (linux.errno(linux.mkdirat(linux.AT.FDCWD, nested_z.ptr, 0o755)) != .SUCCESS) return 9;
    var covered_buf: [sys.path_max]u8 = undefined;
    const covered = std.fmt.bufPrint(&covered_buf, "{s}/MARKER", .{nested}) catch return 3;
    writeFile(covered, "covered\n", 0o644) catch return 9;
    if (linux.errno(linux.mount("tmpfs", nested_z.ptr, "tmpfs", 0, 0)) != .SUCCESS) return 9;
    writeFile(covered, "visible\n", 0o644) catch return 9;
    if (!mountPinned(c.fd, c.pin, false)) return 4;
    var pin_buf: [sys.path_max]u8 = undefined;
    const pin_marker = std.fmt.bufPrint(&pin_buf, "{s}/nested/MARKER", .{c.pin}) catch return 3;
    var got: [32]u8 = undefined;
    const text = readFileSmall(pin_marker, &got) orelse return 6;
    if (!std.mem.startsWith(u8, text, "visible")) return 12;
    const want = fsx.fstat(c.fd) catch return 5;
    if (!statMatches(c.pin, want)) return 14;
    return 0;
}

const ModePin = struct {
    fd: linux.fd_t,
    pin: []const u8,
};

fn modePinRun(ctx: *anyopaque, ready_w: i32, go_r: i32) u8 {
    const c: *ModePin = @ptrCast(@alignCast(ctx));
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'R');
    const go = pipeByte(go_r);
    if (go == null or go.? != 'G') return 7;
    if (!mountPinned(c.fd, c.pin, false)) return 4;
    var pin_buf: [sys.path_max]u8 = undefined;
    const pin_marker = std.fmt.bufPrint(&pin_buf, "{s}/MARKER", .{c.pin}) catch return 3;
    var got: [16]u8 = undefined;
    const text = readFileSmall(pin_marker, &got) orelse return 6;
    if (!std.mem.startsWith(u8, text, "GOOD")) return 12;
    const want = fsx.fstat(c.fd) catch return 5;
    if (!statMatches(c.pin, want)) return 14;
    return 0;
}

fn refuseBoth(cwd: []const u8, flag: []const u8, path: []const u8) !void {
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", flag, path, "--", "true" };
    try expectRefused(cwd, &args, &.{}, refused_field);
}

test "a newline or a NUL in a relative or absolute share is refused before the root check" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-rel-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const relative_nl = "bad\nname";
    const relative_nul = "bad\x00name";
    const root_nl = "/\n/..";
    const root_slashes = "//\n/..";
    const absolute_nul = "/opt/a\x00b";
    for ([_][]const u8{ relative_nl, relative_nul, root_nl, root_slashes, absolute_nul }) |p| {
        try testing.expectError(error.BadField, resolvedMountPath(a, p));
    }
    const flags = [_][]const u8{ "--share", "--share-ro" };
    const paths = [_][]const u8{ relative_nl, relative_nul, root_nl, root_slashes, absolute_nul };
    for (flags) |flag| {
        for (paths) |p| try refuseBoth(parent, flag, p);
    }
}

fn relativeKeepRun(ctx: *anyopaque, ready_w: i32, go_r: i32) u8 {
    _ = ready_w;
    _ = go_r;
    const c: *const [4][]const u8 = @ptrCast(@alignCast(ctx));
    var z: [sys.path_max:0]u8 = undefined;
    const pz = sys.z(&z, c[0]) catch return 3;
    if (linux.errno(linux.chdir(pz.ptr)) != .SUCCESS) return 2;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    const got = writableShares(a, &env, c[3], &.{c[1]}) catch return 4;
    var saw_other = false;
    var saw_dir = false;
    for (got) |p| {
        if (std.mem.eql(u8, p, c[3])) saw_other = true;
        if (std.mem.eql(u8, p, c[2])) saw_dir = true;
    }
    if (!saw_other or !saw_dir) return 5;
    const ro = readOnlyShares(a, &.{c[1]}) catch return 6;
    if (ro.len != 1 or !std.mem.eql(u8, ro[0], c[2])) return 7;
    return 0;
}

test "a relative share is kept as its absolute path for both flags" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-relkeep-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const name = "relshare";
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ parent, name });
    const other = try std.fmt.allocPrint(a, "{s}/other", .{parent});
    try common.atomic.makedirs(dir);
    try common.atomic.makedirs(other);
    // `other` is not an ancestor of the relative share, so dedupe keeps both.
    var paths = [_][]const u8{ parent, name, dir, other };
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) linux.exit_group(relativeKeepRun(&paths, -1, -1));
    const code = exitCode(@intCast(rc));
    if (code != 0) {
        std.debug.print("relative share: child status {d}\n", .{code});
        return error.TestUnexpectedResult;
    }
}

test "a nested mount in a writable share stays visible after the pin" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-nest-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const share = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(share);
    const fd = try openWritableShare(share);
    defer sys.close(fd);
    const pin_root = try std.fmt.allocPrint(a, "{s}/pin", .{parent});
    try common.atomic.makedirs(pin_root);
    const pin = try std.fmt.allocPrint(a, "{s}/d", .{pin_root});
    var ctx = NestedShare{ .fd = fd, .share = share, .pin = pin };
    try runUserNs("nested mount", &ctx, nestedShareRun);
}

fn prepareJob(a: Allocator, prefix: []const u8) !struct {
    root: []u8,
    job: []u8,
    work: []u8,
    pin: []u8,
    evil: []u8,
    evil_marker: []u8,
    fd: fsx.fd_t,
} {
    const root = try fsx.mkdtemp(a, "/tmp", prefix);
    errdefer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const job = try std.fmt.allocPrint(a, "{s}/job", .{root});
    const work = try std.fmt.allocPrint(a, "{s}/work", .{job});
    try common.atomic.makedirs(work);
    const marker = try std.fmt.allocPrint(a, "{s}/MARKER", .{work});
    try writeFile(marker, "GOOD\n", 0o644);
    const fd = try openWritableShare(work);
    const evil = try std.fmt.allocPrint(a, "{s}/evil", .{root});
    const evil_dir = try std.fmt.allocPrint(a, "{s}/pin/d", .{evil});
    try common.atomic.makedirs(evil_dir);
    const evil_marker = try std.fmt.allocPrint(a, "{s}/MARKER", .{evil_dir});
    try writeFile(evil_marker, "EVIL\n", 0o644);
    const pin_root = try std.fmt.allocPrint(a, "{s}/pin", .{job});
    try common.atomic.makedirs(pin_root);
    const pin = try std.fmt.allocPrint(a, "{s}/d", .{pin_root});
    return .{ .root = root, .job = job, .work = work, .pin = pin, .evil = evil, .evil_marker = evil_marker, .fd = fd };
}

test "a pivot keeps the pinned inode after the job directory is replaced by a symlink" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const job = try prepareJob(a, "eb-local-pivot-");
    defer fsx.deleteTree(a, fsx.cwd, job.root) catch {};
    defer sys.close(job.fd);
    const argv = try virtiofsdArgv(a, "/bin/virtiofsd", job.root, .{
        .tag = "rw0",
        .host = job.work,
        .guest = job.work,
        .readonly = false,
        .cache = "auto",
        .dir_fd = job.fd,
        .pin = job.pin,
    });
    try testing.expect(std.mem.startsWith(u8, argv[1], "--socket-path=/old/"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "--shared-dir={s}", .{job.pin}), argv[2]);
    try testing.expect(std.mem.indexOf(u8, argv[2], "/old") == null);
    try testing.expectEqualStrings("--sandbox=none", argv[3]);
    const job_real = try std.fmt.allocPrint(a, "{s}.real", .{job.job});
    var ctx = JobSwap{
        .fd = job.fd,
        .pin = job.pin,
        .job = job.job,
        .job_real = job_real,
        .evil = job.evil,
        .evil_marker = job.evil_marker,
    };
    try runUserNs("pivot swap", &ctx, pivotSwapRun);
}

fn chownNobody(a: Allocator, path: []const u8) !void {
    const argv = [_][]const u8{ "/usr/bin/sudo", "-n", "chown", "nobody:nogroup", path };
    if (try runInherited(a, &argv) != 0) return error.TestUnexpectedResult;
}

fn sudoRemove(a: Allocator, path: []const u8) void {
    const argv = [_][]const u8{ "/usr/bin/sudo", "-n", "rm", "-rf", path };
    _ = runInherited(a, &argv) catch {};
}

fn modeShare(a: Allocator, prefix: []const u8, mode: linux.mode_t, flag_mode: []const u8) !void {
    // The share is chowned to nobody, which takes root.
    if (!sudoOk(a)) {
        std.debug.print("mode {s}: skipped, sudo is unavailable\n", .{flag_mode});
        return error.SkipZigTest;
    }
    const parent = try fsx.mkdtemp(a, "/tmp", prefix);
    defer sudoRemove(a, parent);
    const dir = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(dir);
    const marker = try std.fmt.allocPrint(a, "{s}/MARKER", .{dir});
    try writeFile(marker, "GOOD\n", 0o644);
    try chmodPath(dir, mode);
    try chownNobody(a, dir);
    const fd = openWritableShare(dir) catch |e| {
        std.debug.print("mode {s}: open {s}\n", .{ flag_mode, @errorName(e) });
        return error.TestUnexpectedResult;
    };
    defer sys.close(fd);
    const st = try fsx.fstat(fd);
    const link = try std.fmt.allocPrint(a, "{s}/link", .{parent});
    try makeSymlink(dir, link);
    const lfd = try openWritableShare(link);
    defer sys.close(lfd);
    const lst = try fsx.fstat(lfd);
    try testing.expect(lst.dev == st.dev and lst.ino == st.ino);
    const pin_root = try std.fmt.allocPrint(a, "{s}/pin", .{parent});
    try common.atomic.makedirs(pin_root);
    const pin = try std.fmt.allocPrint(a, "{s}/d", .{pin_root});
    var ctx = ModePin{ .fd = fd, .pin = pin };
    try runUserNs("mode share", &ctx, modePinRun);
    try expectShareKept(parent, try kvmArgs(a, "--share", dir));
}

test "a mode 0733 share opens with O_PATH and is pinned" {
    if (linux.getuid() == 0) {
        std.debug.print("mode 0733: skipped, running as root\n", .{});
        return error.SkipZigTest;
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try modeShare(arena.allocator(), "eb-local-m0733-", 0o733, "0733");
}

test "a mode 0751 share opens with O_PATH and is pinned" {
    if (linux.getuid() == 0) {
        std.debug.print("mode 0751: skipped, running as root\n", .{});
        return error.SkipZigTest;
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try modeShare(arena.allocator(), "eb-local-m0751-", 0o751, "0751");
}

test "virtiofsd serves the pinned inode after the job directory is replaced by a symlink" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vfsd = programPath(a, "virtiofsd", &.{ "/usr/libexec", "/usr/lib/virtiofsd", "/usr/lib", "/usr/bin" }) orelse {
        std.debug.print("pinned virtiofsd swap: skipped, virtiofsd is not installed\n", .{});
        return error.SkipZigTest;
    };
    if (!unshareWorks()) {
        std.debug.print("pinned virtiofsd swap: skipped, unshare is unavailable\n", .{});
        return error.SkipZigTest;
    }
    const job = try prepareJob(a, "eb-local-evil-");
    defer fsx.deleteTree(a, fsx.cwd, job.root) catch {};
    defer sys.close(job.fd);
    const want = try fsx.fstat(job.fd);
    const so = try compileHook(a, job.root);
    const log_path = try std.fmt.allocPrint(a, "{s}/open.log", .{job.root});
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const job_real = try std.fmt.allocPrint(a, "{s}.real", .{job.job});
    const envp = try envBlock(a, &env, &.{
        .{ "LD_PRELOAD", so },
        .{ "EBVM_PIN_LOG", log_path },
        .{ "EBVM_PIN_WATCH", job.pin },
        .{ "EBVM_PIN_SWAP_FROM", job.job },
        .{ "EBVM_PIN_SWAP_TO", job_real },
        .{ "EBVM_PIN_SWAP_EVIL", job.evil },
    });
    const argv = try virtiofsdArgv(a, vfsd, job.root, .{
        .tag = "rw0",
        .host = job.work,
        .guest = job.work,
        .readonly = false,
        .cache = "never",
        .dir_fd = job.fd,
        .pin = job.pin,
    });
    const sp = spawnPinned(a, argv, envp, job.fd, job.pin, false) catch |e| {
        std.debug.print("pinned virtiofsd swap: spawn {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    defer {
        _ = linux.kill(sp.pid, .KILL);
        _ = waitFor(sp.pid);
    }
    var served = false;
    var i: u32 = 0;
    while (i < 300) : (i += 1) {
        if (readSmall(a, log_path)) |text| {
            defer a.free(text);
            if (std.mem.indexOf(u8, text, "MARKER EVIL") != null) {
                std.debug.print("pinned virtiofsd swap log: {s}\n", .{text});
                return error.TestUnexpectedResult;
            }
            if (std.mem.indexOf(u8, text, "MARKER GOOD") != null and logServes(text, want, job.pin)) {
                served = true;
                break;
            }
        }
        sleepMs(15);
    }
    if (!served) {
        if (readSmall(a, log_path)) |text| {
            defer a.free(text);
            const n = @min(text.len, 400);
            std.debug.print("pinned virtiofsd swap log: {s}\n", .{text[0..n]});
        } else std.debug.print("pinned virtiofsd swap: no open log\n", .{});
        return error.TestUnexpectedResult;
    }
    const logged = readSmall(a, log_path) orelse "";
    defer if (logged.len != 0) a.free(logged);
    try testing.expect(std.mem.indexOf(u8, logged, "MARKER EVIL") == null);
}

fn requireVirtiofsd(a: Allocator) ![]const u8 {
    const vfsd = programPath(a, "virtiofsd", &.{ "/usr/libexec", "/usr/lib/virtiofsd", "/usr/lib", "/usr/bin" }) orelse {
        std.debug.print("pinned virtiofsd: skipped, virtiofsd is not installed\n", .{});
        return error.SkipZigTest;
    };
    if (!unshareWorks()) {
        std.debug.print("pinned virtiofsd: skipped, unshare is unavailable\n", .{});
        return error.SkipZigTest;
    }
    return vfsd;
}

fn sudoOk(a: Allocator) bool {
    const argv = [_][]const u8{ "/usr/bin/sudo", "-n", "true" };
    const rc = runInherited(a, &argv) catch return false;
    return rc == 0;
}

fn sudoExec(a: Allocator, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, "/usr/bin/sudo");
    try argv.append(a, "-n");
    try argv.appendSlice(a, args);
    if (try runInherited(a, argv.items) != 0) return error.TestUnexpectedResult;
}

fn stopDaemon(pid: linux.pid_t) void {
    _ = linux.kill(pid, .KILL);
    _ = waitFor(pid);
}

fn localPin(a: Allocator, parent: []const u8) ![]u8 {
    const pin_root = try std.fmt.allocPrint(a, "{s}/pin", .{parent});
    try common.atomic.makedirs(pin_root);
    return std.fmt.allocPrint(a, "{s}/d", .{pin_root});
}

fn copyVirtiofsd(a: Allocator, vfsd: []const u8, dir: []const u8) ![]u8 {
    try common.atomic.makedirs(dir);
    const dst = try std.fmt.allocPrint(a, "{s}/virtiofsd", .{dir});
    const argv = [_][]const u8{ "/bin/cp", "-a", vfsd, dst };
    if (try runInherited(a, &argv) != 0) return error.TestUnexpectedResult;
    return dst;
}

fn patchEqual(a: Allocator, path: []const u8, from: []const u8, to: []const u8) !void {
    try testing.expectEqual(from.len, to.len);
    const fd = try sys.openat(fsx.cwd, path, .{}, 0);
    const bytes = try fsx.readAll(a, fd, 8 << 20);
    sys.close(fd);
    const at = std.mem.indexOf(u8, bytes, from) orelse return error.TestUnexpectedResult;
    @memcpy(bytes[at..][0..to.len], to);
    try writeFile(path, bytes, 0o755);
}

fn compileShared(a: Allocator, parent: []const u8, name: []const u8, src_text: []const u8) ![]const u8 {
    const src = try std.fmt.allocPrint(a, "{s}/{s}.c", .{ parent, name });
    const so = try std.fmt.allocPrint(a, "{s}/{s}.so", .{ parent, name });
    try writeFile(src, src_text, 0o644);
    if (programPath(a, "cc", &.{ "/usr/bin", "/bin" })) |cc| {
        const argv = [_][]const u8{ cc, "-shared", "-fPIC", "-o", so, src, "-ldl" };
        if (try runInherited(a, &argv) != 0) return error.TestUnexpectedResult;
        return so;
    }
    const zig_bin = programPath(a, "zig", &.{}) orelse return error.SkipZigTest;
    const triple = if (host_arch == .x86_64) "x86_64-linux-gnu" else "aarch64-linux-gnu";
    const argv = [_][]const u8{ zig_bin, "cc", "-target", triple, "-shared", "-fPIC", "-o", so, src, "-ldl" };
    if (try runInherited(a, &argv) != 0) return error.TestUnexpectedResult;
    return so;
}

fn serveShare(a: Allocator, vfsd: []const u8, rundir: []const u8, host: []const u8, fd: fsx.fd_t, pin: []const u8, readonly: bool, envp: proc.Envp) !linux.pid_t {
    const argv = try virtiofsdArgv(a, vfsd, rundir, .{
        .tag = if (readonly) "ro0" else "job",
        .host = host,
        .guest = if (readonly) host else "",
        .readonly = readonly,
        .cache = "never",
        .dir_fd = fd,
        .pin = pin,
    });
    const sp = spawnPinned(a, argv, envp, fd, pin, readonly) catch |e| {
        std.debug.print("pinned share spawn {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    return sp.pid;
}

test "virtiofsd outside the runtime directories serves the share" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vfsd = try requireVirtiofsd(a);
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-out-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const share = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(share);
    const fd = try openWritableShare(share);
    defer sys.close(fd);
    const pin = try localPin(a, parent);
    const copy_dir = try std.fmt.allocPrint(a, "/tmp/eb-out-{s}", .{std.fs.path.basename(parent)});
    defer fsx.deleteTree(a, fsx.cwd, copy_dir) catch {};
    const copy = try copyVirtiofsd(a, vfsd, copy_dir);
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const envp = try envBlock(a, &env, &.{});
    const pid = try serveShare(a, copy, parent, share, fd, pin, false, envp);
    defer stopDaemon(pid);
    const sock = try socketPath(a, parent, "job");
    if (!waitForSocket(sock)) return error.TestUnexpectedResult;
}

const guest_create_c =
    \\#define _GNU_SOURCE
    \\#include <fcntl.h>
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\#include <unistd.h>
    \\__attribute__((constructor)) static void ebvm_guest_create(void) {
    \\    const char *dir = getenv("EBVM_PIN_CREATE");
    \\    const char *us = getenv("EBVM_PIN_UID");
    \\    const char *gs = getenv("EBVM_PIN_GID");
    \\    char path[4096];
    \\    unsigned long uid;
    \\    unsigned long gid;
    \\    int fd;
    \\    if (!dir || !us || !gs) return;
    \\    uid = strtoul(us, 0, 10);
    \\    gid = strtoul(gs, 0, 10);
    \\    if (setresgid((gid_t)-1, (gid_t)gid, (gid_t)-1) != 0) return;
    \\    if (setresuid((uid_t)-1, (uid_t)uid, (uid_t)-1) != 0) return;
    \\    if (snprintf(path, sizeof path, "%s/guest-created", dir) >= (int)sizeof path) return;
    \\    fd = open(path, O_CREAT | O_WRONLY | O_EXCL, 0644);
    \\    if (fd < 0) return;
    \\    if (setresuid((uid_t)-1, 0, (uid_t)-1) == 0) {
    \\        char root_bytes[] = {'r','o','o','t',10};
    \\        write(fd, root_bytes, 5);
    \\    } else {
    \\        char ok_bytes[] = {'o','k',10};
    \\        write(fd, ok_bytes, 3);
    \\    }
    \\    close(fd);
    \\}
;

test "virtiofsd creates a guest file as the caller uid" {
    if (linux.getuid() == 0) {
        std.debug.print("guest create: skipped, running as root\n", .{});
        return error.SkipZigTest;
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vfsd = try requireVirtiofsd(a);
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-id-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const share = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(share);
    const fd = try openWritableShare(share);
    defer sys.close(fd);
    const pin = try localPin(a, parent);
    const so = try compileShared(a, parent, "guest", guest_create_c);
    const uid_s = try std.fmt.allocPrint(a, "{d}", .{linux.getuid()});
    const gid_s = try std.fmt.allocPrint(a, "{d}", .{linux.getgid()});
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const envp = try envBlock(a, &env, &.{
        .{ "LD_PRELOAD", so },
        .{ "EBVM_PIN_CREATE", pin },
        .{ "EBVM_PIN_UID", uid_s },
        .{ "EBVM_PIN_GID", gid_s },
    });
    const pid = try serveShare(a, vfsd, parent, share, fd, pin, false, envp);
    defer stopDaemon(pid);
    const sock = try socketPath(a, parent, "job");
    if (!waitForSocket(sock)) return error.TestUnexpectedResult;
    const created = try std.fmt.allocPrint(a, "{s}/guest-created", .{share});
    var body: [8]u8 = undefined;
    const text = readFileSmall(created, &body) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("ok\n", text);
    var zbuf: [sys.path_max:0]u8 = undefined;
    var sx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, (try sys.z(&zbuf, created)).ptr, 0, .{ .UID = true, .GID = true }, &sx);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try testing.expectEqual(linux.getuid(), sx.uid);
    try testing.expectEqual(linux.getgid(), sx.gid);
}

fn realPath(a: Allocator, path: []const u8) ![]u8 {
    var cur = try a.dupe(u8, path);
    var n: u8 = 0;
    while (n < 8) : (n += 1) {
        var buf: [sys.path_max]u8 = undefined;
        var z: [sys.path_max:0]u8 = undefined;
        const rc = linux.readlink((try sys.z(&z, cur)).ptr, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS) return cur;
        const target = buf[0..rc];
        if (target[0] == '/') cur = try a.dupe(u8, target) else cur = try std.fs.path.join(a, &.{ std.fs.path.dirname(cur) orelse "/", target });
    }
    return error.TestUnexpectedResult;
}

/// The glibc loader for `arch`.
/// x86_64 names `/lib64/ld-linux-x86-64.so.2`.
/// aarch64 names `/lib/ld-linux-aarch64.so.1`.
fn glibcLoader(arch: @TypeOf(builtin.cpu.arch)) ?[]const u8 {
    return switch (arch) {
        .x86_64 => "/lib64/ld-linux-x86-64.so.2",
        .aarch64 => "/lib/ld-linux-aarch64.so.1",
        else => null,
    };
}

/// `PT_INTERP` of `vfsd`, or the glibc loader for this cpu when the file
/// has none. The slice points at `buf`.
fn virtiofsdInterpreter(vfsd: []const u8, buf: []u8) ?[]const u8 {
    return readInterpreter(vfsd, buf);
}

/// True when `path` is not an absolute runtime loader. A relative path, a
/// non-canonical path, or anything other than a glibc loader is outside.
fn interpreterOutsideRuntime(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/') return true;
    if (std.mem.indexOf(u8, path, "//") != null or std.mem.indexOf(u8, path, "/../") != null or std.mem.indexOf(u8, path, "/./") != null) return true;
    if (std.mem.endsWith(u8, path, "/..") or std.mem.endsWith(u8, path, "/.")) return true;
    const loaders = [_][]const u8{
        "/lib64/ld-linux-x86-64.so.2",
        "/usr/lib64/ld-linux-x86-64.so.2",
        "/lib/ld-linux-x86-64.so.2",
        "/usr/lib/ld-linux-x86-64.so.2",
        "/lib/ld-linux-aarch64.so.1",
        "/usr/lib/ld-linux-aarch64.so.1",
        "/lib64/ld-linux-aarch64.so.1",
    };
    for (loaders) |loader| if (std.mem.eql(u8, path, loader)) return false;
    const rest = path[1..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse return true;
    const name = rest[0..end];
    if (name.len == 0) return true;
    const runtime = [_][]const u8{ "usr", "lib", "lib64", "bin", "sbin" };
    for (runtime) |dir| if (std.mem.eql(u8, name, dir)) return false;
    return true;
}

/// A path of the same length as `host`, under `/opt`, with the same
/// basename. `/lib64/ld-linux-x86-64.so.2` becomes
/// `/opt/x/ld-linux-x86-64.so.2`. `/lib/ld-linux-aarch64.so.1` becomes
/// `/opt/ld-linux-aarch64.so.1`. Null when that directory is shorter than
/// `/opt/` or the result is still a runtime directory.
fn relocatedInterpreter(host: []const u8, buf: []u8) ?[]const u8 {
    if (host.len == 0 or host[0] != '/' or host.len > buf.len) return null;
    const base = std.fs.path.basename(host);
    if (base.len == 0 or base.len == host.len) return null;
    const dir_len = host.len - base.len;
    if (dir_len < 5) return null;
    @memcpy(buf[0..5], "/opt/");
    if (dir_len > 5) {
        var i: usize = 5;
        while (i < dir_len - 1) : (i += 1) buf[i] = 'x';
        buf[dir_len - 1] = '/';
    }
    @memcpy(buf[dir_len..][0..base.len], base);
    const out = buf[0..host.len];
    if (!interpreterOutsideRuntime(out)) return null;
    return out;
}

test "glibc loader paths follow the cpu architecture" {
    try testing.expectEqualStrings("/lib64/ld-linux-x86-64.so.2", glibcLoader(.x86_64).?);
    try testing.expectEqualStrings("/lib/ld-linux-aarch64.so.1", glibcLoader(.aarch64).?);
    try testing.expect(glibcLoader(.arm) == null);
    switch (builtin.cpu.arch) {
        .x86_64 => try testing.expectEqualStrings("/lib64/ld-linux-x86-64.so.2", glibcLoader(builtin.cpu.arch).?),
        .aarch64 => try testing.expectEqualStrings("/lib/ld-linux-aarch64.so.1", glibcLoader(builtin.cpu.arch).?),
        else => try testing.expect(glibcLoader(builtin.cpu.arch) == null),
    }
    var buf: [sys.path_max]u8 = undefined;
    const x86 = relocatedInterpreter("/lib64/ld-linux-x86-64.so.2", &buf).?;
    try testing.expectEqualStrings("/opt/x/ld-linux-x86-64.so.2", x86);
    try testing.expect(interpreterOutsideRuntime(x86));
    const arm = relocatedInterpreter("/lib/ld-linux-aarch64.so.1", &buf).?;
    try testing.expectEqualStrings("/opt/ld-linux-aarch64.so.1", arm);
    try testing.expectEqual(arm.len, "/lib/ld-linux-aarch64.so.1".len);
    try testing.expect(interpreterOutsideRuntime(arm));
    try testing.expect(relocatedInterpreter("/x/y", &buf) == null);
}

test "virtiofsd with an interpreter outside the runtime directories serves the share" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vfsd = try requireVirtiofsd(a);
    if (!sudoOk(a)) {
        std.debug.print("interpreter bind: skipped, sudo is unavailable\n", .{});
        return error.SkipZigTest;
    }
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-interp-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    var host_buf: [sys.path_max]u8 = undefined;
    const host_interp = virtiofsdInterpreter(vfsd, &host_buf) orelse {
        std.debug.print("interpreter bind: skipped, this architecture has no glibc loader\n", .{});
        return error.SkipZigTest;
    };
    if (!pathExists(host_interp)) {
        std.debug.print("interpreter bind: skipped, loader {s} is absent\n", .{host_interp});
        return error.SkipZigTest;
    }
    var moved_buf: [sys.path_max]u8 = undefined;
    const interp = relocatedInterpreter(host_interp, &moved_buf) orelse {
        std.debug.print("interpreter bind: skipped, loader {s} cannot move outside the runtime directories\n", .{host_interp});
        return error.SkipZigTest;
    };
    try testing.expectEqual(host_interp.len, interp.len);
    try testing.expect(interpreterOutsideRuntime(interp));
    const real = try realPath(a, host_interp);
    const interp_dir = std.fs.path.dirname(interp) orelse return error.TestUnexpectedResult;
    try sudoExec(a, &.{ "mkdir", "-p", interp_dir });
    try sudoExec(a, &.{ "cp", "-a", real, interp });
    defer sudoRemove(a, interp);
    try sudoExec(a, &.{ "chmod", "755", interp });
    const share = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(share);
    const fd = try openWritableShare(share);
    defer sys.close(fd);
    const pin = try localPin(a, parent);
    const copy_dir = try std.fmt.allocPrint(a, "/usr/local/eb-vfs-{s}", .{std.fs.path.basename(parent)});
    defer sudoRemove(a, copy_dir);
    const spec = try std.fmt.allocPrint(a, "{d}:{d}", .{ linux.getuid(), linux.getgid() });
    try sudoExec(a, &.{ "mkdir", "-p", copy_dir });
    try sudoExec(a, &.{ "chown", spec, copy_dir });
    const copy = try copyVirtiofsd(a, vfsd, copy_dir);
    try patchEqual(a, copy, host_interp, interp);
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const envp = try envBlock(a, &env, &.{});
    const pid = try serveShare(a, copy, parent, share, fd, pin, false, envp);
    defer stopDaemon(pid);
    const sock = try socketPath(a, parent, "job");
    if (!waitForSocket(sock)) return error.TestUnexpectedResult;
}

fn runtimeRundir(a: Allocator, root: []const u8) !void {
    const vfsd = try requireVirtiofsd(a);
    if (!sudoOk(a)) {
        std.debug.print("runtime rundir: skipped, sudo is unavailable\n", .{});
        return error.SkipZigTest;
    }
    try testing.expect(!isDir(pinned_share_root));
    const scratch = try fsx.mkdtemp(a, "/tmp", "eb-local-rt-");
    defer fsx.deleteTree(a, fsx.cwd, scratch) catch {};
    const rundir = try std.fmt.allocPrint(a, "{s}/eb-{s}", .{ root, std.fs.path.basename(scratch) });
    defer sudoRemove(a, rundir);
    const spec = try std.fmt.allocPrint(a, "{d}:{d}", .{ linux.getuid(), linux.getgid() });
    try sudoExec(a, &.{ "mkdir", "-p", rundir });
    try sudoExec(a, &.{ "chown", spec, rundir });
    const share = try std.fmt.allocPrint(a, "{s}/work", .{scratch});
    try common.atomic.makedirs(share);
    const fd = try openWritableShare(share);
    defer sys.close(fd);
    const pin = try std.fmt.allocPrint(a, "{s}/job", .{pinned_share_root});
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const envp = try envBlock(a, &env, &.{});
    const pid = try serveShare(a, vfsd, rundir, share, fd, pin, false, envp);
    defer stopDaemon(pid);
    const sock = try socketPath(a, rundir, "job");
    if (!waitForSocket(sock)) return error.TestUnexpectedResult;
    try testing.expect(!isDir(pinned_share_root));
}

test "a job socket under /usr still starts virtiofsd" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try runtimeRundir(arena.allocator(), "/usr/local");
}

test "a job socket under /lib still starts virtiofsd" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try runtimeRundir(arena.allocator(), "/lib");
}

fn swappedShare(a: Allocator, readonly: bool) !void {
    const vfsd = try requireVirtiofsd(a);
    try testing.expect(!isDir(pinned_share_root));
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-swap-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const share = try std.fmt.allocPrint(a, "{s}/share", .{parent});
    try common.atomic.makedirs(share);
    try writeFile(try std.fmt.allocPrint(a, "{s}/MARKER", .{share}), "GOOD\n", 0o644);
    const fd = try openWritableShare(share);
    defer sys.close(fd);
    const want = try fsx.fstat(fd);
    const evil = try std.fmt.allocPrint(a, "{s}/evil", .{parent});
    try common.atomic.makedirs(evil);
    try writeFile(try std.fmt.allocPrint(a, "{s}/MARKER", .{evil}), "EVIL\n", 0o644);
    const socks = try std.fmt.allocPrint(a, "{s}/socks", .{parent});
    try common.atomic.makedirs(socks);
    const pin = try std.fmt.allocPrint(a, "{s}/{s}", .{ pinned_share_root, if (readonly) "ro0" else "job" });
    const aside = try std.fmt.allocPrint(a, "{s}.real", .{share});
    const so = try compileHook(a, parent);
    const log_path = try std.fmt.allocPrint(a, "{s}/open.log", .{parent});
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const envp = try envBlock(a, &env, &.{
        .{ "LD_PRELOAD", so },
        .{ "EBVM_PIN_LOG", log_path },
        .{ "EBVM_PIN_WATCH", pin },
        .{ "EBVM_PIN_WATCH_HOST", share },
        .{ "EBVM_PIN_SWAP_FROM", share },
        .{ "EBVM_PIN_SWAP_TO", aside },
        .{ "EBVM_PIN_SWAP_EVIL", evil },
    });
    const tag = if (readonly) "ro0" else "job";
    const argv = try virtiofsdArgv(a, vfsd, socks, .{
        .tag = tag,
        .host = share,
        .guest = if (readonly) share else "",
        .readonly = readonly,
        .cache = "never",
        .dir_fd = fd,
        .pin = pin,
    });
    try testing.expect(std.mem.startsWith(u8, argv[1], "--socket-path=/old/"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "--shared-dir={s}", .{pin}), argv[2]);
    for (argv) |arg| try testing.expect(!std.mem.eql(u8, arg, "--readonly"));
    const sp = spawnPinned(a, argv, envp, fd, pin, readonly) catch |e| {
        std.debug.print("swapped share spawn {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    defer stopDaemon(sp.pid);
    var served = false;
    var i: u32 = 0;
    while (i < 300) : (i += 1) {
        if (readSmall(a, log_path)) |text| {
            defer a.free(text);
            if (std.mem.indexOf(u8, text, "MARKER EVIL") != null) return error.TestUnexpectedResult;
            if (std.mem.indexOf(u8, text, "MARKER GOOD") != null and logServes(text, want, pin)) {
                served = true;
                break;
            }
        }
        sleepMs(15);
    }
    if (!served) {
        if (readSmall(a, log_path)) |text| {
            defer a.free(text);
            const n = @min(text.len, 400);
            std.debug.print("swapped share log: {s}\n", .{text[0..n]});
        } else std.debug.print("swapped share: no open log\n", .{});
        return error.TestUnexpectedResult;
    }
    try testing.expect(!statMatches(share, want));
    try testing.expect(statMatches(aside, want));
    try testing.expect(!isDir(pinned_share_root));
}

test "virtiofsd serves the job share after its directory is replaced by a symlink" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try swappedShare(arena.allocator(), false);
}

test "virtiofsd serves a read-only share after its directory is replaced by a symlink" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try swappedShare(arena.allocator(), true);
}

const ro_write_c =
    \\#define _GNU_SOURCE
    \\#include <errno.h>
    \\#include <fcntl.h>
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\#include <unistd.h>
    \\__attribute__((constructor)) static void ebvm_ro_write(void) {
    \\    const char *pin = getenv("EBVM_PIN_WRITE");
    \\    const char *root = getenv("EBVM_PIN_ROOT");
    \\    const char *log = getenv("EBVM_PIN_LOG");
    \\    char path[4096];
    \\    int fd;
    \\    int lfd;
    \\    int pin_err;
    \\    int root_ok;
    \\    if (!pin || !root || !log) return;
    \\    fd = open(root, O_CREAT | O_WRONLY | O_EXCL, 0644);
    \\    root_ok = fd >= 0;
    \\    if (fd >= 0) close(fd);
    \\    if (snprintf(path, sizeof path, "%s/ebvm-ro-probe", pin) >= (int)sizeof path) return;
    \\    fd = open(path, O_CREAT | O_WRONLY | O_EXCL, 0644);
    \\    pin_err = fd < 0 ? errno : 0;
    \\    if (fd >= 0) close(fd);
    \\    lfd = open(log, O_CREAT | O_WRONLY | O_TRUNC, 0644);
    \\    if (lfd < 0) return;
    \\    if (root_ok && pin_err == EROFS)
    \\        write(lfd, "EROFS\n", 6);
    \\    else
    \\        write(lfd, "other\n", 6);
    \\    close(lfd);
    \\}
;

const nested_pin_c =
    \\#define _GNU_SOURCE
    \\#include <fcntl.h>
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\#include <string.h>
    \\#include <unistd.h>
    \\__attribute__((constructor)) static void ebvm_nested_pin(void) {
    \\    const char *nested = getenv("EBVM_PIN_NEST");
    \\    const char *renamed = getenv("EBVM_PIN_RENAME");
    \\    const char *marker = getenv("EBVM_PIN_MARKER");
    \\    const char *log = getenv("EBVM_PIN_LOG");
    \\    char buf[8];
    \\    int fd;
    \\    int lfd;
    \\    int n;
    \\    int sealed;
    \\    int good;
    \\    if (!nested || !renamed || !marker || !log) return;
    \\    sealed = rename(nested, renamed) != 0;
    \\    fd = open(marker, O_RDONLY);
    \\    good = 0;
    \\    if (fd >= 0) {
    \\        n = (int)read(fd, buf, 5);
    \\        good = n == 5 && memcmp(buf, "GOOD\n", 5) == 0;
    \\        close(fd);
    \\    }
    \\    lfd = open(log, O_CREAT | O_WRONLY | O_TRUNC, 0644);
    \\    if (lfd < 0) return;
    \\    if (sealed && good)
    \\        write(lfd, "SEALED\n", 7);
    \\    else
    \\        write(lfd, "ESCAPE\n", 7);
    \\    close(lfd);
    \\}
;

fn pollLog(path: []const u8, want: []const u8) !void {
    var buf: [32]u8 = undefined;
    var i: u32 = 0;
    while (i < 300) : (i += 1) {
        if (readFileSmall(path, &buf)) |text| {
            if (text.len == 0) {
                sleepMs(15);
                continue;
            }
            if (std.mem.eql(u8, text, want)) return;
            std.debug.print("pin log: {s}\n", .{text});
            return error.TestUnexpectedResult;
        }
        sleepMs(15);
    }
    std.debug.print("pin log missing: {s}\n", .{path});
    return error.TestUnexpectedResult;
}

test "virtiofsd 1.10.0 creates the socket for a read-only share" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vfsd = try requireVirtiofsd(a);
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-ro-sock-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const share = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(share);
    const fd = try openWritableShare(share);
    defer sys.close(fd);
    const pin = try localPin(a, parent);
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const envp = try envBlock(a, &env, &.{});
    const pid = try serveShare(a, vfsd, parent, share, fd, pin, true, envp);
    defer stopDaemon(pid);
    const sock = try socketPath(a, parent, "ro0");
    if (!waitForSocket(sock)) return error.TestUnexpectedResult;
}

const RoCase = struct {
    fd: linux.fd_t,
    share: []const u8,
    pin: []const u8,
    nested_rel: []const u8,
    host_nested: []const u8,
    mount_nested: bool,
    seam: ?[*:0]const u8,
    expect_fail: bool,
};

fn createResult(path: []const u8) linux.E {
    var zbuf: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zbuf, path) catch return .NAMETOOLONG;
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    const opened = linux.errno(rc);
    if (opened == .SUCCESS) {
        _ = linux.close(@intCast(rc));
        _ = linux.unlinkat(linux.AT.FDCWD, z.ptr, 0);
    }
    return opened;
}

fn mountNestedTmpfs(share: []const u8) bool {
    var dir_buf: [sys.path_max]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "{s}/nested", .{share}) catch return false;
    var zbuf: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zbuf, dir) catch return false;
    if (linux.errno(linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o755)) != .SUCCESS) return false;
    return linux.errno(linux.mount("tmpfs", z.ptr, "tmpfs", 0, 0)) == .SUCCESS;
}

fn roCaseRun(ctx: *anyopaque, ready_w: i32, go_r: i32) u8 {
    const c: *RoCase = @ptrCast(@alignCast(ctx));
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'R');
    const go = pipeByte(go_r);
    if (go == null or go.? != 'G') return 7;
    if (c.mount_nested and !mountNestedTmpfs(c.share)) return 9;
    if (c.seam) |name| {
        const text = std.mem.span(name);
        mountSetattrForce().* = if (std.mem.eql(u8, text, "ENOSYS"))
            .NOSYS
        else if (std.mem.eql(u8, text, "EPERM"))
            .PERM
        else
            null;
    }
    const pinned = mountPinned(c.fd, c.pin, true);
    if (c.expect_fail) return if (pinned) 8 else 0;
    if (!pinned) return 4;
    var nested_buf: [sys.path_max]u8 = undefined;
    const nested = std.fmt.bufPrint(&nested_buf, "{s}/{s}/ebvm-ro-probe", .{ c.pin, c.nested_rel }) catch return 3;
    if (createResult(nested) != .ROFS) return 12;
    const parent = std.fs.path.dirname(c.pin) orelse return 3;
    var parent_buf: [sys.path_max]u8 = undefined;
    const parent_probe = std.fmt.bufPrint(&parent_buf, "{s}/ebvm-parent-probe", .{parent}) catch return 3;
    if (createResult(parent_probe) != .SUCCESS) return 13;
    var host_buf: [sys.path_max]u8 = undefined;
    const host = std.fmt.bufPrint(&host_buf, "{s}{s}/ebvm-host-probe", .{ pinned_old_root, c.host_nested }) catch return 3;
    if (createResult(host) != .SUCCESS) return 14;
    return 0;
}

fn roShare(a: Allocator, prefix: []const u8, nested_rel: []const u8, host_nested: ?[]const u8, mount_nested: bool, seam: ?[*:0]const u8, expect_fail: bool) !void {
    const parent = try fsx.mkdtemp(a, "/tmp", prefix);
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const share = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(share);
    const fd = if (host_nested == null) try openWritableShare(share) else try openShareDir("/");
    defer sys.close(fd);
    const pin_root = try std.fmt.allocPrint(a, "{s}/pin", .{parent});
    try common.atomic.makedirs(pin_root);
    const pin = try std.fmt.allocPrint(a, "{s}/d", .{pin_root});
    const nested_host = host_nested orelse try std.fmt.allocPrint(a, "{s}/nested", .{share});
    var ctx = RoCase{
        .fd = fd,
        .share = if (host_nested == null) share else "/",
        .pin = pin,
        .nested_rel = nested_rel,
        .host_nested = nested_host,
        .mount_nested = mount_nested,
        .seam = seam,
        .expect_fail = expect_fail,
    };
    try runUserNs(prefix, &ctx, roCaseRun);
}

test "a nested tmpfs under a read-only share pin returns EROFS" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try roShare(arena.allocator(), "eb-local-ro-nest-", "nested", null, true, null, false);
}

test "a host-root rbind keeps a nested mount read-only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try roShare(arena.allocator(), "eb-local-ro-root-", "dev/shm", "/dev/shm", false, null, false);
}

test "a read-only share pin returns EROFS when mount_setattr is ENOSYS" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try roShare(arena.allocator(), "eb-local-ro-old-", "nested", null, true, "ENOSYS", false);
}

test "a failed recursive remount fails the read-only pin" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try roShare(arena.allocator(), "eb-local-ro-fail-", "nested", null, false, "EPERM", true);
}

const OptCase = struct { path: []const u8 };

fn lineHasOpts(line: []const u8, point: []const u8, names: []const []const u8) ?bool {
    if (line.len == 0) return null;
    const point_raw = mountinfoField(line, 4) orelse return null;
    var plain: [sys.path_max]u8 = undefined;
    const got = mount_table.unescapeInto(point_raw, &plain) orelse return null;
    if (!std.mem.eql(u8, got, point)) return null;
    const opts = mountinfoField(line, 5) orelse return false;
    for (names) |name| if (!storage.hasMountOption(opts, name)) return false;
    return true;
}

fn mountOptsInclude(point: []const u8, names: []const []const u8) bool {
    const mi = sys.openat(fsx.cwd, "/proc/self/mountinfo", .{}, 0) catch return false;
    defer sys.close(mi);
    var acc: [8192]u8 = undefined;
    var acc_len: usize = 0;
    var chunk: [4096]u8 = undefined;
    var found = false;
    while (true) {
        const n = linux.read(mi, &chunk, chunk.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return false,
        }
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const rest = chunk[off..n];
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const piece = if (nl) |rel| rest[0..rel] else rest;
            if (acc_len + piece.len > acc.len) return false;
            @memcpy(acc[acc_len..][0..piece.len], piece);
            acc_len += piece.len;
            if (nl == null) break;
            if (lineHasOpts(acc[0..acc_len], point, names)) |ok| {
                if (!ok) return false;
                found = true;
            }
            acc_len = 0;
            off += nl.? + 1;
        }
    }
    if (acc_len > 0) {
        if (lineHasOpts(acc[0..acc_len], point, names)) |ok| {
            if (!ok) return false;
            found = true;
        }
    }
    return found;
}

fn optCaseRun(ctx: *anyopaque, ready_w: i32, go_r: i32) u8 {
    const c: *OptCase = @ptrCast(@alignCast(ctx));
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'R');
    const go = pipeByte(go_r);
    if (go == null or go.? != 'G') return 7;
    var zbuf: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zbuf, c.path) catch return 3;
    const flags: u32 = linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC;
    if (linux.errno(linux.mount("tmpfs", z.ptr, "tmpfs", flags, 0)) != .SUCCESS) return 9;
    mountSetattrForce().* = .NOSYS;
    if (!bindReadonly(z.ptr, z.ptr)) return 4;
    var canon: [sys.path_max]u8 = undefined;
    const abs = fsx.realpath(fsx.cwd, c.path, &canon) catch return 3;
    const names = [_][]const u8{ "ro", "nosuid", "nodev", "noexec" };
    if (!mountOptsInclude(abs, &names)) return 15;
    return 0;
}

test "remount path and option checks are the shared helpers" {
    const lacks = struct {
        fn check(text: []const u8, left: []const u8, right: []const u8) !void {
            const needle = try std.mem.concat(testing.allocator, u8, &.{ left, right });
            defer testing.allocator.free(needle);
            try testing.expect(std.mem.indexOf(u8, text, needle) == null);
        }
    }.check;
    try testing.expect(storage.under("/a/b", "/a"));
    try testing.expect(storage.under("/a", "/a"));
    try testing.expect(storage.under("/a/", "/a"));
    try testing.expect(storage.under("/a/b/", "/a"));
    try testing.expect(storage.under("/a", "/a/"));
    try testing.expect(storage.under("/a/b", "/a/"));
    try testing.expect(!storage.under("/ab", "/a"));
    try testing.expect(storage.under("/x", "/"));
    try testing.expect(storage.under("/", "/"));
    try testing.expect(!storage.under("", "/"));
    try testing.expect(!storage.under("relative", "/"));

    try testing.expect(storage.hasMountOption("nosuid,nodev,noexec", "nosuid"));
    try testing.expect(storage.hasMountOption("rw,nosuid,nodev", "nosuid"));
    try testing.expect(storage.hasMountOption("rw,nodev,nosuid", "nosuid"));
    try testing.expect(storage.hasMountOption(",nosuid,", "nosuid"));
    try testing.expect(storage.hasMountOption("nosuid,,nodev", "nodev"));
    try testing.expect(!storage.hasMountOption("nosuidextra,nodev", "nosuid"));
    try testing.expect(!storage.hasMountOption("xnosuid", "nosuid"));
    try testing.expect(!storage.hasMountOption("rw,nodev", "noexec"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a b", try mount_table.unescape(a, "a\\040b"));
    try testing.expectEqualStrings("a\tb\nc\\d e", try mount_table.unescape(a, "a\\011b\\012c\\134d\\040e"));
    try testing.expectEqualStrings("\xff", try mount_table.unescape(a, "\\377"));
    try testing.expectEqualStrings("\\400", try mount_table.unescape(a, "\\400"));
    try testing.expectEqualStrings("\\+40", try mount_table.unescape(a, "\\+40"));
    try testing.expectEqualStrings("\\04", try mount_table.unescape(a, "\\04"));
    try testing.expectEqualStrings("\\ ", try mount_table.unescape(a, "\\\\040"));
    try testing.expectEqualStrings("fuse", try mount_table.unescape(a, "fuse"));

    const text = @embedFile("vm.zig");
    try lacks(text, "fn path", "IsUnder(");
    try lacks(text, "fn mount", "Opt(");
    try lacks(text, "fn unescape", "Mount(");
    try lacks(text, "fn oct", "Digit(");
}

test "an ENOSYS remount keeps nosuid, nodev and noexec" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-ro-opt-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/m", .{parent});
    try common.atomic.makedirs(path);
    var ctx = OptCase{ .path = path };
    try runUserNs("nosuid remount", &ctx, optCaseRun);
}

test "a write through a read-only share pin returns EROFS" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vfsd = try requireVirtiofsd(a);
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-erofs-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const share = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(share);
    const fd = try openWritableShare(share);
    defer sys.close(fd);
    const pin = try localPin(a, parent);
    const so = try compileShared(a, parent, "erofs", ro_write_c);
    const log_path = try std.fmt.allocPrint(a, "{s}/erofs.log", .{parent});
    const root_write = try std.fmt.allocPrint(a, "{s}/root-write", .{std.fs.path.dirname(pin).?});
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const envp = try envBlock(a, &env, &.{
        .{ "LD_PRELOAD", so },
        .{ "EBVM_PIN_LOG", log_path },
        .{ "EBVM_PIN_WRITE", pin },
        .{ "EBVM_PIN_ROOT", root_write },
    });
    const pid = try serveShare(a, vfsd, parent, share, fd, pin, true, envp);
    defer stopDaemon(pid);
    try pollLog(log_path, "EROFS\n");
    const sock = try socketPath(a, parent, "ro0");
    if (!waitForSocket(sock)) return error.TestUnexpectedResult;
    try testing.expect(!fileExists(try std.fmt.allocPrint(a, "{s}/ebvm-ro-probe", .{share})));
}

test "a nested pin tmpfs inside the job share is detached" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vfsd = try requireVirtiofsd(a);
    try testing.expect(!isDir(pinned_share_root));
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-nest-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const share = try std.fmt.allocPrint(a, "{s}/share", .{parent});
    try common.atomic.makedirs(share);
    try writeFile(try std.fmt.allocPrint(a, "{s}/MARKER", .{share}), "GOOD\n", 0o644);
    const pin_host = try std.fmt.allocPrint(a, "{s}/pin", .{share});
    try common.atomic.makedirs(pin_host);
    const fd = try openWritableShare(share);
    defer sys.close(fd);
    const pin = try std.fmt.allocPrint(a, "{s}/job", .{pinned_share_root});
    const so = try compileShared(a, parent, "nest", nested_pin_c);
    const log_path = try std.fmt.allocPrint(a, "{s}/nest.log", .{parent});
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const envp = try envBlock(a, &env, &.{
        .{ "LD_PRELOAD", so },
        .{ "EBVM_PIN_LOG", log_path },
        .{ "EBVM_PIN_NEST", "/ebvm-pin/job/pin/ebvm-pin" },
        .{ "EBVM_PIN_RENAME", "/ebvm-pin/job/pin/renamed" },
        .{ "EBVM_PIN_MARKER", "/ebvm-pin/job/MARKER" },
    });
    const prev = pinned_host_mount;
    pinned_host_mount = pin_host;
    defer pinned_host_mount = prev;
    const pid = try serveShare(a, vfsd, parent, share, fd, pin, false, envp);
    defer stopDaemon(pid);
    try pollLog(log_path, "SEALED\n");
    const sock = try socketPath(a, parent, "job");
    if (!waitForSocket(sock)) return error.TestUnexpectedResult;
    try testing.expect(!isDir(pinned_share_root));
}

test "a directory with the root inode on another device stays shareable" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-ino-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const tm = try std.fmt.allocPrint(a, "{s}/tm", .{parent});
    const work = try std.fmt.allocPrint(a, "{s}/work", .{parent});
    try common.atomic.makedirs(tm);
    try common.atomic.makedirs(work);
    var ready: [2]i32 = undefined;
    var go: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        linux.exit_group(sameInoChild(parent, ready[1], go[0]));
    }
    _ = linux.close(ready[1]);
    _ = linux.close(go[0]);
    const pid: linux.pid_t = @intCast(rc);
    const msg = pipeByte(ready[0]);
    if (msg == 'R') {
        var pbuf: [64]u8 = undefined;
        var mapped = writeText(std.fmt.bufPrint(&pbuf, "/proc/{d}/setgroups", .{pid}) catch unreachable, "deny");
        if (mapped) {
            const uid_text = std.fmt.allocPrint(a, "0 {d} 1\n", .{linux.getuid()}) catch "0 0 1\n";
            mapped = writeText(std.fmt.bufPrint(&pbuf, "/proc/{d}/uid_map", .{pid}) catch unreachable, uid_text);
        }
        if (mapped) {
            const gid_text = std.fmt.allocPrint(a, "0 {d} 1\n", .{linux.getgid()}) catch "0 0 1\n";
            mapped = writeText(std.fmt.bufPrint(&pbuf, "/proc/{d}/gid_map", .{pid}) catch unreachable, gid_text);
        }
        putByte(go[1], if (mapped) 'G' else 'X');
    }
    _ = linux.close(ready[0]);
    _ = linux.close(go[1]);
    var raw_status: i32 = 0;
    while (true) {
        const w = linux.wait4(pid, &raw_status, 0, null);
        switch (linux.errno(w)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    const code: u8 = if (linux.W.IFEXITED(@bitCast(raw_status))) linux.W.EXITSTATUS(@bitCast(raw_status)) else 255;
    if (msg != 'R') {
        std.debug.print("other device inode: skipped, unshare is unavailable\n", .{});
        return error.SkipZigTest;
    }
    if (code == 2) {
        std.debug.print("other device inode: skipped, tmpfs inode did not reach the root inode\n", .{});
        return error.SkipZigTest;
    }
    if (code != 0) {
        std.debug.print("other device inode: child status {d}\n", .{code});
        return error.TestUnexpectedResult;
    }
}

test "a job directory is made only where no other user can rename it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const uid = linux.geteuid();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-rundir-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    // A test host whose /tmp does not meet the rule has nothing to compare.
    if (!privateParent(parent, uid)) return;
    const shared = try std.fmt.allocPrint(a, "{s}/shared", .{parent});
    const below = try std.fmt.allocPrint(a, "{s}/below", .{shared});
    const private = try std.fmt.allocPrint(a, "{s}/private", .{parent});
    try common.atomic.makedirs(below);
    try common.atomic.makedirs(private);
    try chmodPath(below, 0o755);
    try chmodPath(private, 0o700);
    // Group-writable with the set-group-ID bit, as a project prefix is.
    try chmodPath(shared, 0o2775);
    try testing.expect(!privateParent(shared, uid));
    try testing.expect(!privateParent(below, uid));
    try chmodPath(shared, 0o777);
    try testing.expect(!privateParent(shared, uid));
    try chmodPath(shared, 0o1777);
    try testing.expect(privateParent(shared, uid));
    try chmodPath(shared, 0o755);
    try testing.expect(privateParent(shared, uid));
    try testing.expect(privateParent(below, uid));
    // A link to the shared directory is judged as that directory.
    try chmodPath(shared, 0o2775);
    const link = try std.fmt.allocPrint(a, "{s}/link", .{private});
    try makeSymlink(shared, link);
    try testing.expect(!privateParent(link, uid));
    try testing.expect(!privateParent("/nonexistent-eb-local-rundir", uid));

    var env: std.process.Environ.Map = .init(a);
    try env.put("EB_LOCAL_VM_DIR", shared);
    try env.put("TMPDIR", private);
    const made = makeRundir(a, &env, false) orelse return error.TestUnexpectedResult;
    defer sys.close(made.fd);
    try testing.expect(std.mem.startsWith(u8, made.path, try std.fmt.allocPrint(a, "{s}/eb-local-vm.", .{private})));
    const st = try fsx.fstat(made.fd);
    try testing.expect(st.isDir());
    try testing.expectEqual(@as(u32, 0o700), st.perm());
    try testing.expect(statMatches(made.path, st));
}

test "the job directory descriptor refuses a link, another owner's mode and a file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const uid = linux.geteuid();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-rundir-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const real = try std.fmt.allocPrint(a, "{s}/real", .{parent});
    const link = try std.fmt.allocPrint(a, "{s}/link", .{parent});
    const file = try std.fmt.allocPrint(a, "{s}/file", .{parent});
    try common.atomic.makedirs(real);
    try chmodPath(real, 0o700);
    try makeSymlink(real, link);
    try makeFile(file);
    const fd = openRundir(real, uid) orelse return error.TestUnexpectedResult;
    sys.close(fd);
    try testing.expect(openRundir(link, uid) == null);
    try testing.expect(openRundir(file, uid) == null);
    try testing.expect(openRundir(real, uid +% 1) == null);
    try chmodPath(real, 0o750);
    try testing.expect(openRundir(real, uid) == null);
    try chmodPath(real, 0o700);
}

test "a job file is created through the directory descriptor and never through a link" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-jobfile-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const job = try std.fmt.allocPrint(a, "{s}/job", .{parent});
    const moved = try std.fmt.allocPrint(a, "{s}/moved", .{parent});
    const victim = try std.fmt.allocPrint(a, "{s}/victim", .{parent});
    try common.atomic.makedirs(job);
    try chmodPath(job, 0o700);
    const fd = openRundir(job, linux.geteuid()) orelse return error.TestUnexpectedResult;
    defer sys.close(fd);
    // The path names another directory; the descriptor still names the first.
    try renamePath(job, moved);
    try common.atomic.makedirs(job);
    try writeFileAt(fd, "job.sh", "echo ok\n", 0o700);
    try testing.expect(!fileExists(try std.fmt.allocPrint(a, "{s}/job.sh", .{job})));
    const written = readSmall(a, try std.fmt.allocPrint(a, "{s}/job.sh", .{moved})) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("echo ok\n", written);
    try testing.expectEqual(@as(u32, 0o700), (try fsx.statAt(fd, "job.sh", false)).perm());
    // A name that exists is not opened, and a link is not followed.
    try testing.expectError(error.Exists, writeFileAt(fd, "job.sh", "again\n", 0o700));
    try makeSymlink(victim, try std.fmt.allocPrint(a, "{s}/init", .{moved}));
    try testing.expectError(error.Exists, writeFileAt(fd, "init", "#!/bin/bash\n", 0o755));
    try testing.expect(!fileExists(victim));
    // The directory the path names is left when it is not the one held.
    removeRundir(a, job, fd);
    try testing.expect(isDir(job));
    try renamePath(job, victim);
    try renamePath(moved, job);
    removeRundir(a, job, fd);
    try testing.expect(!isDir(job));
}

test "a guest report is read only from a regular file in the job directory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-report-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const fd = openRundir(parent, linux.geteuid()) orelse return error.TestUnexpectedResult;
    defer sys.close(fd);
    const outside = try std.fmt.allocPrint(a, "{s}.outside", .{parent});
    try writeFile(outside, "0\n", 0o600);
    defer _ = linux.unlinkat(linux.AT.FDCWD, (a.dupeSentinel(u8, outside, 0) catch unreachable).ptr, 0);
    try writeFileAt(fd, "status", "7\n", 0o600);
    try testing.expectEqualStrings("7\n", readSmallAt(a, fd, "status").?);
    try makeSymlink(outside, try std.fmt.allocPrint(a, "{s}/refused", .{parent}));
    try testing.expect(readSmallAt(a, fd, "refused") == null);
    var fifo_buf: [sys.path_max:0]u8 = undefined;
    const fifo = try sys.z(&fifo_buf, try std.fmt.allocPrint(a, "{s}/verified", .{parent}));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    try testing.expect(readSmallAt(a, fd, "verified") == null);
    try testing.expect(readSmallAt(a, fd, "missing") == null);
}

test "an EESSI version is one directory name" {
    try testing.expect(versionName("2026.06"));
    try testing.expect(versionName("2025.06-001_rc"));
    for ([_][]const u8{ "", ".", "..", "../../../tmp/x", "2026.06/..", "2026.06 x", "2026.06\n", "$(id)", "a'b" }) |bad| try testing.expect(!versionName(bad));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-version-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--", "true" };
    const env = [_][2][]const u8{.{ "EESSI_VERSION", "../../../tmp/x" }};
    try expectRefused(parent, &args, &env, "eb-local: vm-run: EESSI_VERSION is not a version name: it takes letters, digits, '.', '_' and '-'\n");
}

test "a cvmfs repository is one directory name under /cvmfs" {
    try testing.expect(repoName("software.eessi.io"));
    try testing.expect(repoName("dev.eessi.io"));
    for ([_][]const u8{ "", ".", "..", "../etc", "a/b", "/etc" }) |bad| try testing.expect(!repoName(bad));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-repo-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--", "true" };
    const env = [_][2][]const u8{.{ "EB_LOCAL_VM_CVMFS_REPOS", "software.eessi.io:../home" }};
    try expectRefused(parent, &args, &env, "eb-local: vm-run: EB_LOCAL_VM_CVMFS_REPOS takes repository names, each one directory under /cvmfs\n");
}

test "guest memory is at most the host's" {
    try testing.expectEqual(@as(?u64, 64000), memTotalMib("MemTotal:       65536000 kB\nMemFree:        1024 kB\n"));
    try testing.expectEqual(@as(?u64, null), memTotalMib("MemFree: 1 kB\n"));
    try testing.expectEqual(@as(?u64, null), memTotalMib("MemTotal: lots kB\n"));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try fsx.mkdtemp(a, "/tmp", "eb-local-memory-");
    defer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const total = memTotalMib(readSmall(a, "/proc/meminfo") orelse return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    const args = [_][]const u8{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--memory", "4294967295", "--", "true" };
    const want = try std.fmt.allocPrint(a, "eb-local: vm-run: --memory 4294967295 is more than the {d} MiB this host has\n", .{total});
    try expectRefused(parent, &args, &.{}, want);
}

test "a binfmt_misc interpreter is an absolute path without a colon or white space" {
    try testing.expect(binfmtInterpreter("/usr/bin/qemu-aarch64-static"));
    for ([_][]const u8{ "", "qemu-aarch64", "/opt/a:b/qemu-aarch64", "/opt/a b/qemu-aarch64", "/opt/a\nb/qemu-aarch64" }) |bad| try testing.expect(!binfmtInterpreter(bad));
    var long: [128]u8 = @splat('x');
    long[0] = '/';
    try testing.expect(binfmtInterpreter(long[0..127]));
    try testing.expect(!binfmtInterpreter(&long));
}

test "paths inside another share are dropped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kept = try dedupePaths(a, &.{ "/home/u/work", "/home/u", "/var/lib/builds/x", "/home/u", "/home/uu" });
    try testing.expectEqual(@as(usize, 3), kept.len);
    try testing.expectEqualStrings("/home/u", kept[0]);
    try testing.expectEqualStrings("/home/uu", kept[1]);
    try testing.expectEqualStrings("/var/lib/builds/x", kept[2]);
}

test "arguments: the stable command line and the optional extras" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try parseArgs(a, &.{ "--mode", "kvm", "--cpu-target", "x86_64/amd/zen4", "--memory", "4096", "--cpus=2", "--", "eb-local", "--flag", "x" });
    try testing.expectEqual(Mode.kvm, ok.ok.mode);
    try testing.expectEqualStrings("x86_64/amd/zen4", ok.ok.target);
    try testing.expectEqual(@as(u32, 4096), ok.ok.memory_mib);
    try testing.expectEqual(@as(?u32, 2), ok.ok.cpus);
    try testing.expectEqual(@as(usize, 3), ok.ok.command.len);
    try testing.expectEqualStrings("--flag", ok.ok.command[1]);
    const share = try parseArgs(a, &.{ "--mode=tcg", "--cpu-target=aarch64/neoverse_n1", "--share", "/a", "--share-ro=/b", "--allow-archspec-mismatch", "--", "true" });
    try testing.expectEqual(Mode.tcg, share.ok.mode);
    try testing.expectEqualStrings("/a", share.ok.share[0]);
    try testing.expectEqualStrings("/b", share.ok.share_ro[0]);
    try testing.expect(share.ok.allow_archspec_mismatch);
}

test "arguments: each missing or wrong piece is named" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { args: []const []const u8, text: []const u8 }{
        .{ .args = &.{ "--cpu-target", "x", "--", "true" }, .text = "--mode" },
        .{ .args = &.{ "--mode", "kvm", "--", "true" }, .text = "--cpu-target" },
        .{ .args = &.{ "--mode", "kvm", "--cpu-target", "x" }, .text = "COMMAND" },
        .{ .args = &.{ "--mode", "kvm", "--cpu-target", "x", "--" }, .text = "COMMAND" },
        .{ .args = &.{ "--mode", "vm", "--cpu-target", "x", "--", "true" }, .text = "kvm or tcg" },
        .{ .args = &.{ "--mode", "kvm", "--cpu-target", "x", "--memory", "lots", "--", "true" }, .text = "MiB" },
        .{ .args = &.{ "--mode", "kvm", "--cpu-target", "x", "--cpus", "0", "--", "true" }, .text = "--cpus" },
        .{ .args = &.{ "--mode", "kvm", "--cpu-target", "x", "--bogus", "--", "true" }, .text = "--bogus" },
    };
    for (cases) |c| {
        const p = try parseArgs(a, c.args);
        try testing.expect(p == .bad);
        try testing.expect(std.mem.indexOf(u8, p.bad, c.text) != null);
    }
}

test "exit status: the command's own, 126 for a refusal, 125 for no report" {
    try testing.expectEqual(@as(u8, 0), exitStatus(.{ .status = "0\n" }));
    try testing.expectEqual(@as(u8, 7), exitStatus(.{ .status = "7\n" }));
    try testing.expectEqual(@as(u8, 137), exitStatus(.{ .status = "137" }));
    try testing.expectEqual(status_unverified, exitStatus(.{ .refused = "archspec reads x86_64_v4", .status = "0" }));
    try testing.expectEqual(status_failed, exitStatus(.{}));
    try testing.expectEqual(status_failed, exitStatus(.{ .status = "banana" }));
    try testing.expectEqual(status_failed, exitStatus(.{ .status = "300" }));
    try testing.expectEqual(@as(u8, 3), termStatus(3 << 8));
    try testing.expectEqual(@as(u8, 137), termStatus(9));
}

test "the job document names the target and keeps the command argv" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc_bytes = try jobDocument(a, .{
        .dir = "/run/ebvm",
        .cwd = "/home/u/it's",
        .t = testTarget("x86_64/amd/zen4"),
        .eessi_version = "2025.06",
        .allow_archspec_mismatch = false,
        .env = &.{ .{ "EBVM_VENDOR", "fake" }, .{ "FOO", "a b$c" } },
        .command = &.{ "eb", "--robot", "a;b" },
    });
    try testing.expect(std.mem.indexOf(u8, doc_bytes, "#!/bin/bash") == null);
    const doc = try vmguest.decodeJob(a, doc_bytes);
    try testing.expectEqual(@as(usize, 11), doc.env.len);
    try testing.expectEqualStrings("EBVM_VENDOR", doc.env[0][0]);
    try testing.expectEqualStrings("fake", doc.env[0][1]);
    try testing.expectEqualStrings("FOO", doc.env[1][0]);
    try testing.expectEqualStrings("a b$c", doc.env[1][1]);
    try testing.expectEqualStrings("EBVM_TARGET", doc.env[4][0]);
    try testing.expectEqualStrings("x86_64/amd/zen4", doc.env[4][1]);
    var vendor: []const u8 = "";
    var gcc: []const u8 = "";
    for (doc.env) |kv| {
        if (std.mem.eql(u8, kv[0], "EBVM_VENDOR")) vendor = kv[1];
        if (std.mem.eql(u8, kv[0], "EBVM_GCC")) gcc = kv[1];
    }
    try testing.expectEqualStrings("AuthenticAMD", vendor);
    try testing.expectEqualStrings("znver4", gcc);
    try testing.expectEqualStrings("/home/u/it's", doc.cwd);
    try testing.expectEqual(@as(usize, 3), doc.command.len);
    try testing.expectEqualStrings("eb", doc.command[0]);
    try testing.expectEqualStrings("--robot", doc.command[1]);
    try testing.expectEqualStrings("a;b", doc.command[2]);
}

test "only the named variables reach the guest" {
    try testing.expect(envForwarded("PATH"));
    try testing.expect(envForwarded("EASYBUILD_PREFIX"));
    try testing.expect(envForwarded("EESSI_USER_INSTALL"));
    try testing.expect(envForwarded("LC_ALL"));
    try testing.expect(!envForwarded("SSH_AUTH_SOCK"));
    try testing.expect(!envForwarded("DISPLAY"));
    try testing.expect(!envForwarded("EB_LOCAL_VM_KERNEL"));
}

test "a console log past one mebibyte yields its final bytes" {
    const a = testing.allocator;
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-vmlog-");
    defer a.free(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const path = try std.fs.path.join(a, &.{ root, "console.log" });
    defer a.free(path);
    const marker = "TAIL-MARKER\n";
    const total = (1 << 20) + 80;
    const body = try a.alloc(u8, total);
    defer a.free(body);
    @memset(body, 'x');
    @memcpy(body[0..4], "HEAD");
    @memcpy(body[total - marker.len ..], marker);
    try writeFile(path, body, 0o644);

    const tail = consoleTail(a, path);
    try testing.expect(tail != null);
    const got = tail.?;
    defer a.free(got);
    try testing.expectEqual(console_tail_len, got.len);
    try testing.expect(std.mem.endsWith(u8, got, marker));
    try testing.expect(std.mem.indexOf(u8, got, "HEAD") == null);
}

test "a console log within one mebibyte keeps its final bytes" {
    const a = testing.allocator;
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-vmlog-");
    defer a.free(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const path = try std.fs.path.join(a, &.{ root, "console.log" });
    defer a.free(path);

    try writeFile(path, "short\n", 0o644);
    const whole = consoleTail(a, path).?;
    defer a.free(whole);
    try testing.expectEqualStrings("short\n", whole);

    var mid: [5000]u8 = undefined;
    @memset(&mid, 'm');
    @memcpy(mid[mid.len - 6 ..], "MIDDLE");
    try writeFile(path, &mid, 0o644);
    const tail = consoleTail(a, path).?;
    defer a.free(tail);
    try testing.expectEqual(console_tail_len, tail.len);
    try testing.expect(std.mem.endsWith(u8, tail, "MIDDLE"));
}

test "the guest setup reads every detector from data" {
    try testing.expectEqualStrings("GenuineIntel", vmguest.cpuField("vendor_id\t: GenuineIntel\n", "vendor_id"));
    try testing.expectEqualStrings("znver4", vmguest.marchOf("  -march=\t\tznver4\n"));
    try testing.expectEqualStrings("neoverse-v1", vmguest.mcpuOf("-mcpu=neoverse-v1+sve"));
    try testing.expect(vmguest.listed("znver2 znver3", "znver3"));
    try testing.expect(!vmguest.listed("znver2 znver3", "znver4"));
}

test {
    _ = vmguest;
}

test "readInterpreter reads the loader of either class and byte order" {
    const elfcheck = @import("elfcheck.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "eb-local-interp-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    var buf: [sys.path_max]u8 = undefined;
    const Case = struct { name: []const u8, wide: bool, endian: std.builtin.Endian };
    for ([_]Case{
        .{ .name = "elf64-le", .wide = true, .endian = .little },
        .{ .name = "elf64-be", .wide = true, .endian = .big },
        .{ .name = "elf32-le", .wide = false, .endian = .little },
        .{ .name = "elf32-be", .wide = false, .endian = .big },
    }) |case| {
        const path = try std.fs.path.join(a, &.{ dir, case.name });
        try elfcheck.writeFixture(a, path, .{ .wide = case.wide, .endian = case.endian, .interp = "/lib/ld-fix.so.2" });
        try testing.expectEqualStrings("/lib/ld-fix.so.2", readInterpreter(path, &buf).?);
    }
    // No PT_INTERP, a relative loader, a loader longer than the buffer, a
    // file that is not ELF and a relative path all give null.
    const static = try std.fs.path.join(a, &.{ dir, "static" });
    try elfcheck.writeFixture(a, static, .{});
    try testing.expect(readInterpreter(static, &buf) == null);
    const relative = try std.fs.path.join(a, &.{ dir, "relative" });
    try elfcheck.writeFixture(a, relative, .{ .interp = "lib/ld-fix.so.2" });
    try testing.expect(readInterpreter(relative, &buf) == null);
    var small: [8]u8 = undefined;
    try testing.expect(readInterpreter(try std.fs.path.join(a, &.{ dir, "elf64-le" }), &small) == null);
    const text = try std.fs.path.join(a, &.{ dir, "text" });
    try writeFile(text, "#!/bin/sh\nexit 0\n", 0o644);
    try testing.expect(readInterpreter(text, &buf) == null);
    try testing.expect(readInterpreter("elf64-le", &buf) == null);
}

test "stripLoaderEnv drops dynamic-loader injection variables while relocatePinnedEnv keeps test LD_PRELOAD" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("LD_PRELOAD", "/tmp/hook.so");
    try env.put("LD_AUDIT", "/tmp/audit.so");
    try env.put("LD_PROFILE", "libc.so.6");
    const raw = try envBlock(a, &env, &.{});

    const stripped = try stripLoaderEnv(a, raw);
    var saw_path = false;
    var i: usize = 0;
    while (stripped[i]) |entry_ptr| : (i += 1) {
        const entry = std.mem.span(entry_ptr);
        if (std.mem.eql(u8, entry, "PATH=/usr/bin:/bin")) saw_path = true;
        try testing.expect(!std.mem.startsWith(u8, entry, "LD_PRELOAD="));
        try testing.expect(!std.mem.startsWith(u8, entry, "LD_AUDIT="));
        try testing.expect(!std.mem.startsWith(u8, entry, "LD_PROFILE="));
    }
    try testing.expect(saw_path);

    const relocated = try relocatePinnedEnv(a, raw);
    var saw_preload = false;
    i = 0;
    while (relocated[i]) |entry_ptr| : (i += 1) {
        const entry = std.mem.span(entry_ptr);
        if (std.mem.eql(u8, entry, "LD_PRELOAD=/old/tmp/hook.so")) saw_preload = true;
        try testing.expect(!std.mem.startsWith(u8, entry, "LD_AUDIT="));
        try testing.expect(!std.mem.startsWith(u8, entry, "LD_PROFILE="));
    }
    try testing.expect(saw_preload);
}

test "the guest command line is the one kernelCmdline writes" {
    const a = std.testing.allocator;
    const ours = try kernelCmdline(a, "/run/user/1000/eb-local-vm.abc");
    defer a.free(ours);
    try std.testing.expect(guestCmdline(ours));
    try std.testing.expect(guestCmdline("console=ttyS0 root=hostroot ro init=/job/init quiet\n"));
    // A host or container command line.
    try std.testing.expect(!guestCmdline("BOOT_IMAGE=/vmlinuz root=UUID=1234 ro quiet"));
    try std.testing.expect(!guestCmdline("root=hostroot ro"));
    try std.testing.expect(!guestCmdline("root=/dev/sda1 init=/sbin/init"));
    try std.testing.expect(!guestCmdline("root=hostroot init=/sbin/systemd"));
    try std.testing.expect(!guestCmdline("xroot=hostroot init=/job/init"));
    try std.testing.expect(!guestCmdline(""));
}
