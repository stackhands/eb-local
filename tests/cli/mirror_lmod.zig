//! Lmod stand-in for the mirror plan harness.
//! It records every argv and prints the python environment `zig_common.lmod` applies.
//! It is not a shell.

const std = @import("std");
const linux = std.os.linux;

/// Record argv and print the python environment `zig_common.lmod` applies.
pub fn main(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    const args = init.minimal.args.toSlice(a) catch return 1;
    const env = init.environ_map;
    const repo = env.get("EESSI_CVMFS_REPO") orelse return 2;
    if (std.fmt.allocPrint(a, "{s}/lmod-argv.txt", .{repo})) |path| {
        if (echoLine(a, args)) |line| appendFile(path, line);
    } else |_| {}
    if (!isPythonLoad(args)) return 0;
    const module = if (args.len > 3) args[3] else return 0;
    const version = env.get("EESSI_VERSION") orelse "2026.06";
    const target = env.get("EESSI_SOFTWARE_SUBDIR_OVERRIDE") orelse return 2;
    const root = std.fmt.allocPrint(a, "{s}/versions/{s}/software/linux/{s}", .{ repo, version, target }) catch return 1;
    const text = if (std.mem.startsWith(u8, module, "EESSI/"))
        std.fmt.allocPrint(a, "import os\nos.environ[\"EBROOTEESSI\"] = \"{s}/init\";\n", .{root}) catch return 1
    else
        std.fmt.allocPrint(a, "import os\nos.environ[\"EBROOTGCC\"] = \"{s}/GCC\";\nos.environ[\"_LMFILES_\"] = \"{s}/modules/all/{s}.lua\";\n", .{ root, root, module }) catch return 1;
    return if (writeFd(1, text)) 0 else 1;
}

fn isPythonLoad(args: []const []const u8) bool {
    return args.len >= 3 and std.mem.eql(u8, args[1], "python") and std.mem.eql(u8, args[2], "load");
}

fn echoLine(a: std.mem.Allocator, args: []const []const u8) ?[]u8 {
    var line: std.ArrayList(u8) = .empty;
    for (args, 0..) |arg, i| {
        if (i != 0) line.append(a, ' ') catch return null;
        line.appendSlice(a, arg) catch return null;
    }
    line.append(a, '\n') catch return null;
    return line.items;
}

fn appendFile(path: []const u8, data: []const u8) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = terminate(&buf, path) orelse return;
    const fd = linux.open(z, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, 0o644);
    if (linux.errno(fd) != .SUCCESS) return;
    _ = writeFd(@intCast(fd), data);
    _ = linux.close(@intCast(fd));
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
