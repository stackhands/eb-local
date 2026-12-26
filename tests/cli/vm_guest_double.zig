//! Stand-in for the programs `__vm-guest` runs while it checks the CPU view.
//! `lmod` answers the EESSI restore with the fixed target and prefix and puts `/check-only/bin` in front of PATH.
//! `gcc` and `python3` answer the march and archspec probes.
//! `cat` prints an emulated `/proc/cpuinfo` whose CPU implementer is `emulated`.
//! `marker` records the argv it was exec'd with.
//! When `EB_LOCAL_ENV_OUT` is set, `marker` also records the PATH, EESSI_SOFTWARE_SUBDIR, EESSI_PREFIX, MODULEPATH, EBVM_GCC_BIN and PWD of its environment there.
//! `bash` records its argv, then execs `EB_LOCAL_REAL_BASH` when that path is set.
//! The archdetect script is EESSI's own Bash file, so its interpreter is this program only when the guest execs that file.

const std = @import("std");
const linux = std.os.linux;

const target = "x86_64/intel/guest";
const march = "guestmarch";
const spec = "guestcpu";
const prefix = "/cvmfs/software.eessi.io/versions/2026.06";
const emulated_vendor = "emulated";

/// Answer as the program named by argv[0].
pub fn main(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    const args = init.minimal.args.toSlice(a) catch return 1;
    if (args.len == 0) return 1;
    const role = std.fs.path.basename(args[0]);
    const env = init.environ_map;
    if (std.mem.eql(u8, role, "lmod")) return runLmod(a, env, args);
    if (std.mem.eql(u8, role, "gcc")) return runGcc(args);
    if (std.mem.eql(u8, role, "python3")) return if (writeFd(1, spec ++ "\n")) 0 else 1;
    if (std.mem.eql(u8, role, "cat")) return runCat(args);
    if (std.mem.eql(u8, role, "marker")) return runMarker(a, env, args);
    if (std.mem.eql(u8, role, "bash") or std.mem.eql(u8, role, "sh")) return runBash(a, env, args);
    return 2;
}

fn runLmod(a: std.mem.Allocator, env: *std.process.Environ.Map, args: []const []const u8) u8 {
    for (args) |arg| {
        if (!std.mem.eql(u8, arg, "restore")) continue;
        const prior = env.get("PATH") orelse "";
        const text = std.fmt.allocPrint(a, "os.environ[\"EESSI_SOFTWARE_SUBDIR\"] = \"" ++ target ++ "\"\nos.environ[\"EESSI_PREFIX\"] = \"" ++ prefix ++ "\"\nos.environ[\"PATH\"] = \"/check-only/bin:{s}\"\n", .{prior}) catch return 1;
        return if (writeFd(1, text)) 0 else 1;
    }
    return 0;
}

fn runGcc(args: []const []const u8) u8 {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-march=native")) {
            return if (writeFd(1, "  -march=\t\t" ++ march ++ "\n")) 0 else 1;
        }
        if (std.mem.eql(u8, arg, "-mcpu=native")) {
            return if (writeFd(1, "\"-mcpu=" ++ march ++ "+sve\"\n")) 0 else 1;
        }
    }
    return 0;
}

fn runCat(args: []const []const u8) u8 {
    if (args.len != 2 or !std.mem.eql(u8, args[1], "/proc/cpuinfo")) return 1;
    return if (writeFd(1, "processor\t: 0\nCPU implementer\t: " ++ emulated_vendor ++ "\n")) 0 else 1;
}

fn runMarker(a: std.mem.Allocator, env: *std.process.Environ.Map, args: []const []const u8) u8 {
    if (env.get("EB_LOCAL_ENV_OUT")) |path| {
        const body = envDump(a, env) catch return 1;
        if (!writeFile(path, body)) return 1;
    }
    const path = env.get("EB_LOCAL_MARKER") orelse return 1;
    const line = joinArgs(a, args) catch return 1;
    return if (writeFile(path, line)) 0 else 1;
}

fn envDump(a: std.mem.Allocator, env: *std.process.Environ.Map) ![]u8 {
    const names = [_][]const u8{ "PATH", "EESSI_SOFTWARE_SUBDIR", "EESSI_PREFIX", "MODULEPATH", "EBVM_GCC_BIN", "PWD" };
    var body: std.ArrayList(u8) = .empty;
    for (names) |name| {
        try body.appendSlice(a, name);
        try body.append(a, '=');
        if (env.get(name)) |value| try body.appendSlice(a, value);
        try body.append(a, '\n');
    }
    return body.toOwnedSlice(a);
}

fn runBash(a: std.mem.Allocator, env: *std.process.Environ.Map, args: []const []const u8) u8 {
    if (env.get("EB_LOCAL_BASH_LOG")) |path| {
        const line = joinArgs(a, args) catch return 97;
        if (!appendFile(path, line)) return 97;
    }
    const real = env.get("EB_LOCAL_REAL_BASH") orelse return 0;
    const exe = a.dupeSentinel(u8, real, 0) catch return 97;
    const zargv = a.allocSentinel(?[*:0]const u8, args.len, null) catch return 97;
    for (args, 0..) |arg, i| zargv[i] = (a.dupeSentinel(u8, arg, 0) catch return 97).ptr;
    const envp = envBlock(a, env) catch return 97;
    const rc = linux.execve(exe, zargv, envp);
    _ = rc;
    return 97;
}

fn envBlock(a: std.mem.Allocator, env: *std.process.Environ.Map) ![:null]const ?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |kv| {
        const line = try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }, 0);
        try list.append(a, line);
    }
    return list.toOwnedSliceSentinel(a, null);
}

fn joinArgs(a: std.mem.Allocator, args: []const []const u8) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    for (args, 0..) |arg, i| {
        if (i != 0) try line.append(a, 0x1f);
        try line.appendSlice(a, arg);
    }
    try line.append(a, '\n');
    return line.toOwnedSlice(a);
}

fn writeFile(path: []const u8, data: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = terminate(&buf, path) orelse return false;
    const fd = linux.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(fd) != .SUCCESS) return false;
    const ok = writeFd(@intCast(fd), data);
    _ = linux.close(@intCast(fd));
    return ok;
}

fn appendFile(path: []const u8, data: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = terminate(&buf, path) orelse return false;
    const fd = linux.open(z, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, 0o644);
    if (linux.errno(fd) != .SUCCESS) return false;
    const ok = writeFd(@intCast(fd), data);
    _ = linux.close(@intCast(fd));
    return ok;
}

fn terminate(buf: *[std.Io.Dir.max_path_bytes]u8, path: []const u8) ?[*:0]const u8 {
    if (path.len + 1 > buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf[0..path.len :0]);
}

fn writeFd(fd: i32, bytes: []const u8) bool {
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
