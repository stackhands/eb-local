//! Stand-in for the programs the lmod-cache command-line tests launch.
//! The role is the base name of the path it was started as.
//! `spider` prints a cache line, `spider-malformed` prints a bad candidate, and `spider-failing` fails on standard error.
//! `update_lmod_system_cache_files` appends its own path and its arguments to `EB_LOCAL_UPDATE_LOG`.
//! `module` records `LMOD_IGNORE_CACHE`, `LMOD_RC` and `MODULEPATH`, then reports a cached or uncached inventory.
//! `lmod` answers `python load` for a mirror plan and records that argv.

const std = @import("std");
const linux = std.os.linux;

/// Answer the role named by the executable and return its status.
pub fn main(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    const args = init.minimal.args.toSlice(a) catch return 1;
    if (args.len == 0) return 1;
    const role = std.fs.path.basename(args[0]);
    const env = init.environ_map;
    if (std.mem.eql(u8, role, "spider")) {
        return if (writeFd(1, "spider-cache\n")) 0 else 1;
    }
    if (std.mem.eql(u8, role, "spider-malformed")) {
        return if (writeFd(1, "malformed candidate\n")) 0 else 1;
    }
    if (std.mem.eql(u8, role, "spider-failing")) {
        _ = writeFd(2, "spider-failed\n");
        return 9;
    }
    if (std.mem.eql(u8, role, "update_lmod_system_cache_files")) {
        const line = echoLine(a, args[0], args[1..]) catch return 1;
        if (env.get("EB_LOCAL_UPDATE_LOG")) |path| appendFile(path, line);
        return 0;
    }
    if (std.mem.eql(u8, role, "module")) return runModule(a, env);
    if (std.mem.eql(u8, role, "lmod")) return runPlanLmod(a, args, env);
    return 2;
}

/// Answer `python load` for `mirror plan` and record the argv.
fn runPlanLmod(a: std.mem.Allocator, args: []const []const u8, env: *std.process.Environ.Map) u8 {
    if (args.len < 3 or !std.mem.eql(u8, args[1], "python") or !std.mem.eql(u8, args[2], "load")) {
        _ = writeFd(2, "expected python load\n");
        return 2;
    }
    const repo = env.get("EESSI_CVMFS_REPO") orelse {
        _ = writeFd(2, "missing repository\n");
        return 1;
    };
    const line = echoLine(a, args[0], args[1..]) catch return 1;
    const log_path = std.fmt.allocPrint(a, "{s}/mirror-lmod-argv", .{repo}) catch return 1;
    appendFile(log_path, line);

    const version = env.get("EESSI_VERSION") orelse return 1;
    const target = env.get("EESSI_SOFTWARE_SUBDIR_OVERRIDE") orelse return 1;
    const tree = std.fmt.allocPrint(a, "{s}/versions/{s}/software/linux/{s}", .{ repo, version, target }) catch return 1;
    const modules_all = std.fmt.allocPrint(a, "{s}/modules/all", .{tree}) catch return 1;
    var files: std.ArrayList([]const u8) = .empty;
    const existing = env.get("_LMFILES_") orelse "";
    if (existing.len > 0) {
        var it = std.mem.splitScalar(u8, existing, ':');
        while (it.next()) |f| if (f.len > 0) files.append(a, f) catch return 1;
    }
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "import os\n") catch return 1;
    for (args[3..]) |name| {
        if (std.mem.eql(u8, name, "broken/1")) {
            _ = writeFd(2, "Lmod has detected the following error: \"broken/1\" cannot be loaded\n");
            out.appendSlice(a, "os.environ[\"__LMOD_LAST_ERROR\"] = \"cannot load\";\n") catch return 1;
            return if (writeFd(1, out.items)) 1 else 1;
        }
        if (std.mem.startsWith(u8, name, "EESSI/")) {
            const stmt = std.fmt.allocPrint(a, "os.environ[\"MODULEPATH\"] = \"{s}\";\n", .{modules_all}) catch return 1;
            out.appendSlice(a, stmt) catch return 1;
            files.append(a, std.fmt.allocPrint(a, "{s}/init/modules/{s}.lua", .{ repo, name }) catch return 1) catch return 1;
            continue;
        }
        const modulepath = env.get("MODULEPATH") orelse "";
        if (!std.mem.eql(u8, modulepath, modules_all)) {
            const msg = std.fmt.allocPrint(a, "Lmod has detected the following error: \"{s}\" cannot be loaded\n", .{name}) catch return 1;
            _ = writeFd(2, msg);
            out.appendSlice(a, "os.environ[\"__LMOD_LAST_ERROR\"] = \"cannot load\";\n") catch return 1;
            return if (writeFd(1, out.items)) 1 else 1;
        }
        const slash = std.mem.indexOfScalar(u8, name, '/') orelse name.len;
        var upper: std.ArrayList(u8) = .empty;
        for (name[0..slash]) |c| upper.append(a, std.ascii.toUpper(c)) catch return 1;
        const root = std.fmt.allocPrint(a, "{s}/software/{s}", .{ tree, name }) catch return 1;
        const stmt = std.fmt.allocPrint(a, "os.environ[\"EBROOT{s}\"] = \"{s}\";\n", .{ upper.items, root }) catch return 1;
        out.appendSlice(a, stmt) catch return 1;
        files.append(a, std.fmt.allocPrint(a, "{s}/{s}.lua", .{ modules_all, name }) catch return 1) catch return 1;
    }
    var joined: std.ArrayList(u8) = .empty;
    for (files.items, 0..) |f, i| {
        if (i != 0) joined.append(a, ':') catch return 1;
        joined.appendSlice(a, f) catch return 1;
    }
    const files_stmt = std.fmt.allocPrint(a, "os.environ[\"_LMFILES_\"] = \"{s}\";\n", .{joined.items}) catch return 1;
    out.appendSlice(a, files_stmt) catch return 1;
    out.appendSlice(a, "del os.environ[\"UNSET_ME\"];\n") catch return 1;
    return if (writeFd(1, out.items)) 0 else 1;
}

fn runModule(a: std.mem.Allocator, env: *std.process.Environ.Map) u8 {
    const ignore = env.get("LMOD_IGNORE_CACHE");
    const ignore_log = ignore orelse "unset";
    const lmod_rc = env.get("LMOD_RC") orelse "";
    const modulepath = env.get("MODULEPATH") orelse "";
    const log_line = std.fmt.allocPrint(a, "{s}|{s}|{s}\n", .{ ignore_log, lmod_rc, modulepath }) catch return 1;
    if (env.get("EB_LOCAL_MODULE_LOG")) |path| appendFile(path, log_line);
    if (ignore != null and std.mem.eql(u8, ignore.?, "yes")) {
        const text = env.get("EB_LOCAL_UNCACHED_INVENTORY") orelse "";
        const line = std.fmt.allocPrint(a, "{s}\n", .{text}) catch return 1;
        return if (writeFd(2, line)) 0 else 1;
    }
    const parent = std.fs.path.dirname(lmod_rc) orelse ".";
    const candidate = std.fs.path.join(a, &.{ parent, "spiderT.lua" }) catch return 1;
    const body = readFile(a, candidate) orelse return 7;
    if (body.len == 0) return 7;
    if (std.mem.indexOf(u8, body, "malformed candidate") != null) return 8;
    const text = env.get("EB_LOCAL_CACHED_INVENTORY") orelse "";
    const line = std.fmt.allocPrint(a, "{s}\n", .{text}) catch return 1;
    return if (writeFd(2, line)) 0 else 1;
}

fn echoLine(a: std.mem.Allocator, argv0: []const u8, rest: []const []const u8) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(a, argv0);
    try line.append(a, ' ');
    for (rest, 0..) |arg, i| {
        if (i != 0) try line.append(a, ' ');
        try line.appendSlice(a, arg);
    }
    try line.append(a, '\n');
    return line.toOwnedSlice(a);
}

fn readFile(a: std.mem.Allocator, path: []const u8) ?[]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = terminate(&buf, path) orelse return null;
    const fd = linux.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    var body: std.ArrayList(u8) = .empty;
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(@intCast(fd), &tmp, tmp.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                body.appendSlice(a, tmp[0..n]) catch return null;
            },
            .INTR => continue,
            else => return null,
        }
    }
    return body.items;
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
