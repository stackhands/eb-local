//! `eb-local readiness` and the `eb-local-readiness` binary: the EESSI client mount and local-module precedence.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;

const default_repo = "/cvmfs/software.eessi.io";
const default_mountinfo = "/proc/self/mountinfo";
const description = "Check the EESSI mount and local-module precedence";

/// The bytes one readiness run writes and the status it returns.
pub const Outcome = struct {
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    status: u8 = 0,
};

/// Run the readiness probe on `args` and write its result to standard output and standard error.
pub fn run(a: Allocator, env: *const Env, prog: []const u8, args: []const []const u8) u8 {
    var outcome: Outcome = .{};
    evaluate(a, env, prog, args, &outcome) catch {
        writeAll(2, "FAIL cannot allocate memory\n");
        return 1;
    };
    writeAll(1, outcome.stdout.items);
    writeAll(2, outcome.stderr.items);
    return outcome.status;
}

fn writeAll(fd: linux.fd_t, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
                rest = rest[rc..];
            },
            .INTR => continue,
            else => return,
        }
    }
}

fn say(a: Allocator, list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const line = try std.fmt.allocPrint(a, fmt ++ "\n", args);
    try list.appendSlice(a, line);
}

fn zpath(a: Allocator, path: []const u8) ![:0]u8 {
    return std.mem.concatWithSentinel(a, u8, &.{path}, 0);
}

fn hasNul(path: []const u8) bool {
    return std.mem.indexOfScalar(u8, path, 0) != null;
}

const Cp = struct {
    value: u21,
    len: usize,
};

fn decodeAt(s: []const u8, i: usize) Cp {
    const b0 = s[i];
    if (b0 < 0x80) return .{ .value = b0, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .value = b0, .len = 1 };
    if (i + n > s.len) return .{ .value = b0, .len = 1 };
    const v = std.unicode.utf8Decode(s[i .. i + n]) catch return .{ .value = b0, .len = 1 };
    return .{ .value = v, .len = n };
}

fn isSpace(c: u21) bool {
    return switch (c) {
        0x09...0x0d, 0x1c...0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

fn isLineBreak(c: u21) bool {
    return switch (c) {
        0x0a...0x0d, 0x1c...0x1e, 0x85, 0x2028, 0x2029 => true,
        else => false,
    };
}

fn codePoints(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        i += decodeAt(s, i).len;
        n += 1;
    }
    return n;
}

fn octal(b: u8) bool {
    return b >= '0' and b <= '7';
}

fn unescapeMount(a: Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] == '\\' and i + 3 < value.len and octal(value[i + 1]) and octal(value[i + 2]) and octal(value[i + 3])) {
            const code: u21 = @as(u21, value[i + 1] - '0') * 64 + @as(u21, value[i + 2] - '0') * 8 + (value[i + 3] - '0');
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(code, &buf);
            try out.appendSlice(a, buf[0..n]);
            i += 4;
            continue;
        }
        try out.append(a, value[i]);
        i += 1;
    }
    return out.items;
}

fn splitLines(a: Allocator, text: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const cp = decodeAt(text, i);
        if (isLineBreak(cp.value)) {
            try lines.append(a, text[start..i]);
            i += cp.len;
            if (cp.value == '\r' and i < text.len and text[i] == '\n') i += 1;
            start = i;
            continue;
        }
        i += cp.len;
    }
    if (start < text.len) try lines.append(a, text[start..]);
    return lines.items;
}

fn splitFields(a: Allocator, line: []const u8) ![]const []const u8 {
    var fields: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var start: ?usize = null;
    while (i < line.len) {
        const cp = decodeAt(line, i);
        if (isSpace(cp.value)) {
            if (start) |s| {
                try fields.append(a, line[s..i]);
                start = null;
            }
        } else if (start == null) {
            start = i;
        }
        i += cp.len;
    }
    if (start) |s| try fields.append(a, line[s..]);
    return fields.items;
}

fn statMode(a: Allocator, path: []const u8, follow: bool) ?u16 {
    if (hasNul(path)) return null;
    const z = zpath(a, path) catch return null;
    var x: linux.Statx = undefined;
    const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
    const rc = linux.statx(linux.AT.FDCWD, z.ptr, flags, .{ .TYPE = true }, &x);
    if (linux.errno(rc) != .SUCCESS) return null;
    return x.mode & linux.S.IFMT;
}

fn isDir(a: Allocator, path: []const u8) bool {
    const mode = statMode(a, path, true) orelse return false;
    return mode == linux.S.IFDIR;
}

fn readLink(a: Allocator, path: []const u8) ?[]u8 {
    if (hasNul(path)) return null;
    const z = zpath(a, path) catch return null;
    var cap: usize = 128;
    while (cap <= 1024 * 1024) : (cap *= 2) {
        const buf = a.alloc(u8, cap) catch return null;
        const rc = linux.readlinkat(linux.AT.FDCWD, z.ptr, buf.ptr, buf.len);
        if (linux.errno(rc) != .SUCCESS) return null;
        if (rc < buf.len) return buf[0..rc];
    }
    return null;
}

fn currentDir(a: Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const rc = linux.getcwd(&buf, buf.len);
    switch (linux.errno(rc)) {
        .SUCCESS => {
            if (rc == 0) return a.dupe(u8, "/");
            return a.dupe(u8, buf[0 .. rc - 1]);
        },
        // The getcwd syscall keeps the path in one page and returns ENAMETOOLONG past that. glibc then walks "..".
        .NAMETOOLONG => return currentDirWalk(a),
        else => return a.dupe(u8, "/"),
    }
}

fn sameFile(a: linux.Statx, b: linux.Statx) bool {
    return a.ino == b.ino and a.dev_major == b.dev_major and a.dev_minor == b.dev_minor;
}

fn statFd(dir: linux.fd_t) ?linux.Statx {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) != .SUCCESS) return null;
    return st;
}

fn statEntry(dir: linux.fd_t, path: [*:0]const u8) ?linux.Statx {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir, path, linux.AT.SYMLINK_NOFOLLOW, .{ .INO = true, .TYPE = true }, &st)) != .SUCCESS) return null;
    return st;
}

fn openDir(dir: linux.fd_t, path: [*:0]const u8) ?linux.fd_t {
    const rc = linux.openat(dir, path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

fn direntName(buf: []const u8, off: usize) [:0]const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr)));
}

fn scanParent(a: Allocator, parent: linux.fd_t, here: linux.Statx, indexed: bool) !?[]u8 {
    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(parent, &buf, buf.len);
        const err = linux.errno(n);
        if (err == .INTR) continue;
        if (err != .SUCCESS or n == 0) return null;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            if (ent.reclen == 0) return null;
            const name = direntName(&buf, off);
            const dir_ino = ent.ino;
            off += ent.reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            // CPython 3.12 os.getcwd calls glibc getcwd, which uses the directory index before it stats.
            // A same-filesystem bind mount has a different index, so it is not chosen while the real entry is present.
            if (indexed and dir_ino != here.ino) continue;
            const st = statEntry(parent, name.ptr) orelse continue;
            if ((st.mode & linux.S.IFMT) != linux.S.IFDIR) continue;
            if (sameFile(st, here)) return try a.dupe(u8, name);
        }
    }
}

fn nameInParent(a: Allocator, parent: linux.fd_t, here: linux.Statx) !?[]u8 {
    const parent_st = statFd(parent) orelse return null;
    const other_device = parent_st.dev_major != here.dev_major or parent_st.dev_minor != here.dev_minor;
    // glibc getcwd stats every entry when the parent device differs, and keeps the first device and inode match.
    if (try scanParent(a, parent, here, !other_device)) |name| return name;
    if (other_device) return null;
    if (linux.errno(linux.lseek(parent, 0, linux.SEEK.SET)) != .SUCCESS) return null;
    return scanParent(a, parent, here, false);
}

/// Rebuilds the working directory from directory descriptors and leaves the process working directory unchanged.
/// Each entry is matched without following a symbolic link.
/// CPython 3.12 os.getcwd calls glibc getcwd.
/// On the same device the directory index is preferred, so a same-filesystem bind mount is not chosen while that entry is present.
/// A parent on another device is the first entry with that device and inode.
fn currentDirWalk(a: Allocator) ![]u8 {
    var here_fd = openDir(linux.AT.FDCWD, ".") orelse return a.dupe(u8, "/");
    defer _ = linux.close(here_fd);
    const root_fd = openDir(linux.AT.FDCWD, "/") orelse return a.dupe(u8, "/");
    defer _ = linux.close(root_fd);
    const root = statFd(root_fd) orelse return a.dupe(u8, "/");

    var names: std.ArrayList([]u8) = .empty;
    var reached = false;
    var guard: usize = 0;
    while (guard < 4096) : (guard += 1) {
        const here = statFd(here_fd) orelse return a.dupe(u8, "/");
        if (sameFile(here, root)) {
            reached = true;
            break;
        }
        const parent_fd = openDir(here_fd, "..") orelse return a.dupe(u8, "/");
        const name = (nameInParent(a, parent_fd, here) catch |e| {
            _ = linux.close(parent_fd);
            return e;
        }) orelse {
            _ = linux.close(parent_fd);
            return a.dupe(u8, "/");
        };
        names.append(a, name) catch |e| {
            _ = linux.close(parent_fd);
            return e;
        };
        _ = linux.close(here_fd);
        here_fd = parent_fd;
    }
    if (!reached or names.items.len == 0) return a.dupe(u8, "/");
    var path: []const u8 = "/";
    var i = names.items.len;
    while (i > 0) {
        i -= 1;
        path = try joinPath(a, path, names.items[i]);
    }
    return try a.dupe(u8, path);
}

fn joinPath(a: Allocator, base: []const u8, name: []const u8) ![]u8 {
    if (std.mem.eql(u8, base, "/")) return std.mem.concat(a, u8, &.{ "/", name });
    return std.mem.concat(a, u8, &.{ base, "/", name });
}

fn pathJoin(a: Allocator, parts: []const []const u8) ![]const u8 {
    var path: []const u8 = "";
    for (parts) |part| {
        if (part.len > 0 and part[0] == '/') {
            path = part;
        } else if (path.len == 0 or path[path.len - 1] == '/') {
            path = try std.mem.concat(a, u8, &.{ path, part });
        } else {
            path = try std.mem.concat(a, u8, &.{ path, "/", part });
        }
    }
    return path;
}

fn pathSplit(path: []const u8) struct { head: []const u8, tail: []const u8 } {
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return .{ .head = "", .tail = path };
    var head = path[0 .. cut + 1];
    const tail = path[cut + 1 ..];
    if (head.len > 0) {
        var slash_only = true;
        for (head) |byte| if (byte != '/') {
            slash_only = false;
        };
        if (!slash_only) {
            while (head.len > 0 and head[head.len - 1] == '/') head = head[0 .. head.len - 1];
        }
    }
    return .{ .head = head, .tail = tail };
}

fn normPath(a: Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return a.dupe(u8, ".");
    const root: []const u8 = if (path[0] != '/')
        ""
    else if (path.len == 1 or path[1] != '/' or (path.len > 2 and path[2] == '/'))
        "/"
    else
        "//";
    var comps: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path[root.len..], '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        const dotdot = std.mem.eql(u8, comp, "..");
        const leading = root.len == 0 and comps.items.len == 0;
        const stacked = comps.items.len > 0 and std.mem.eql(u8, comps.items[comps.items.len - 1], "..");
        if (!dotdot or leading or stacked) {
            try comps.append(a, comp);
        } else if (comps.items.len > 0) {
            _ = comps.pop();
        }
    }
    if (comps.items.len == 0) return a.dupe(u8, if (root.len == 0) "." else root);
    const joined = try std.mem.join(a, "/", comps.items);
    if (root.len == 0) return joined;
    return std.mem.concat(a, u8, &.{ root, joined });
}

fn absPath(a: Allocator, path: []const u8) ![]u8 {
    if (path.len > 0 and path[0] == '/') return normPath(a, path);
    return normPath(a, try pathJoin(a, &.{ try currentDir(a), path }));
}

const Walk = struct {
    path: []const u8,
    ok: bool,
};

const LinkSeen = union(enum) { pending, resolved: []const u8 };

fn joinReal(a: Allocator, path_in: []const u8, rest_in: []const u8, seen: *std.StringHashMap(LinkSeen)) !Walk {
    var path = path_in;
    var rest = rest_in;
    if (rest.len > 0 and rest[0] == '/') {
        rest = rest[1..];
        path = "/";
    }
    while (rest.len > 0) {
        const cut = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const name = rest[0..cut];
        rest = if (cut == rest.len) rest[cut..] else rest[cut + 1 ..];
        if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
        if (std.mem.eql(u8, name, "..")) {
            if (path.len == 0) {
                path = "..";
            } else {
                const parts = pathSplit(path);
                path = if (std.mem.eql(u8, parts.tail, "..")) try pathJoin(a, &.{ parts.head, "..", ".." }) else parts.head;
            }
            continue;
        }
        const newpath = try pathJoin(a, &.{ path, name });
        const mode = statMode(a, newpath, false);
        const is_link = if (mode) |kind| kind == linux.S.IFLNK else false;
        if (!is_link) {
            path = newpath;
            continue;
        }
        if (seen.get(newpath)) |state| switch (state) {
            .resolved => |resolved| {
                path = resolved;
                continue;
            },
            // CPython 3.12 posixpath.realpath (non-strict) returns the unresolved remainder of a symlink loop.
            // CPython 3.13 and later keep the looping link as a plain component and resolve the rest.
            .pending => return .{ .path = try pathJoin(a, &.{ newpath, rest }), .ok = false },
        };
        try seen.put(newpath, .pending);
        const target = readLink(a, newpath) orelse {
            _ = seen.remove(newpath);
            path = newpath;
            continue;
        };
        const inner = try joinReal(a, path, target, seen);
        if (!inner.ok) return .{ .path = try pathJoin(a, &.{ inner.path, rest }), .ok = false };
        path = inner.path;
        try seen.put(newpath, .{ .resolved = path });
    }
    return .{ .path = path, .ok = true };
}

fn realPath(a: Allocator, filename: []const u8) ![]const u8 {
    var seen = std.StringHashMap(LinkSeen).init(a);
    defer seen.deinit();
    const walked = try joinReal(a, "", filename, &seen);
    return absPath(a, walked.path);
}

fn under(a: Allocator, path: []const u8, root: []const u8) !bool {
    const p = try realPath(a, path);
    const r = try realPath(a, root);
    return covers(p, r);
}

fn isAbsPath(path: []const u8) bool {
    return path.len > 0 and path[0] == '/';
}

fn commonSpelling(path: []const u8) bool {
    var i: usize = 0;
    if (path.len > 0 and path[0] == '/') {
        if (path.len > 1 and path[1] == '/') return false;
        if (path.len == 1) return true;
        i = 1;
    }
    if (path.len > 1 and path[path.len - 1] == '/') return false;
    while (i < path.len) {
        const end = std.mem.indexOfScalarPos(u8, path, i, '/') orelse path.len;
        const comp = path[i..end];
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) return false;
        if (end == path.len) return true;
        i = end + 1;
    }
    return true;
}

fn componentPrefix(path: []const u8, root: []const u8) bool {
    var pi: usize = if (isAbsPath(path)) 1 else 0;
    var ri: usize = if (isAbsPath(root)) 1 else 0;
    while (ri < root.len) {
        const rend = std.mem.indexOfScalarPos(u8, root, ri, '/') orelse root.len;
        const rcomp = root[ri..rend];
        ri = if (rend == root.len) root.len else rend + 1;
        var matched = false;
        while (pi <= path.len) {
            if (pi >= path.len) return false;
            const pend = std.mem.indexOfScalarPos(u8, path, pi, '/') orelse path.len;
            const pcomp = path[pi..pend];
            pi = if (pend == path.len) path.len + 1 else pend + 1;
            if (pcomp.len == 0 or std.mem.eql(u8, pcomp, ".")) continue;
            if (!std.mem.eql(u8, pcomp, rcomp)) return false;
            matched = true;
            break;
        }
        if (!matched) return false;
    }
    return true;
}

/// `path` is `root` or below it when CPython `os.path.commonpath` of the two equals `root`.
fn covers(path: []const u8, root: []const u8) bool {
    if (isAbsPath(path) != isAbsPath(root)) return false;
    if (!commonSpelling(root)) return false;
    return componentPrefix(path, root);
}

const Mount = struct {
    target: []const u8,
    fstype: []const u8,
    source: []const u8,
};

const MountLine = struct {
    target: []const u8,
    fstype: []const u8,
    source: []const u8,
};

fn parseMountLine(a: Allocator, line: []const u8) !?MountLine {
    const sep = std.mem.indexOf(u8, line, " - ") orelse return null;
    const fields = try splitFields(a, line[0..sep]);
    const after = try splitFields(a, line[sep + 3 ..]);
    if (fields.len < 6 or after.len == 0) return null;
    return .{
        .target = try unescapeMount(a, fields[4]),
        .fstype = after[0],
        .source = if (after.len > 1) try unescapeMount(a, after[1]) else "",
    };
}

fn deeper(candidate: []const u8, best: ?[]const u8) bool {
    const b = best orelse return true;
    return codePoints(candidate) >= codePoints(b);
}

fn mountFor(a: Allocator, path: []const u8, mountinfo: []const u8) !?Mount {
    var best: ?Mount = null;
    for (try splitLines(a, mountinfo)) |line| {
        const entry = (try parseMountLine(a, line)) orelse continue;
        const real_target = try realPath(a, entry.target);
        if (try under(a, path, entry.target)) {
            if (deeper(real_target, if (best) |b| b.target else null)) {
                best = .{ .target = real_target, .fstype = entry.fstype, .source = entry.source };
            }
        }
    }
    return best;
}

fn isCvmfsMount(fstype: []const u8, source: []const u8) bool {
    if (std.mem.eql(u8, fstype, "cvmfs") or std.mem.eql(u8, fstype, "fuse.cvmfs")) return true;
    if (std.mem.eql(u8, fstype, "fuse")) {
        return std.mem.eql(u8, source, "cvmfs2") or std.mem.startsWith(u8, source, "cvmfs2#") or std.mem.startsWith(u8, source, "cvmfs#");
    }
    return false;
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (s.len == 0) null else s;
}

fn defaultPrefix(env: *const Env) ?[]const u8 {
    const names = [_][]const u8{ "EB_LOCAL_PREFIX", "EESSI_SITE_SOFTWARE_PREFIX", "EESSI_PROJECT_INSTALL", "EESSI_USER_INSTALL" };
    for (names) |name| {
        if (nonEmpty(env.get(name))) |value| return value;
    }
    return null;
}

fn modulePaths(a: Allocator, modulepath: []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, modulepath, ':');
    while (it.next()) |path| {
        if (path.len > 0) try paths.append(a, path);
    }
    return paths.items;
}

fn firstUnder(a: Allocator, paths: []const []const u8, root: []const u8) !?usize {
    for (paths, 0..) |path, index| {
        if (try under(a, path, root)) return index;
    }
    return null;
}

const Order = enum { no_local, no_upstream, local_first, upstream_first };

fn precedence(local: ?usize, upstream: ?usize) Order {
    const l = local orelse return .no_local;
    const u = upstream orelse return .no_upstream;
    return if (l < u) .local_first else .upstream_first;
}

fn check(a: Allocator, out: *std.ArrayList(u8), repo: []const u8, prefix: ?[]const u8, modulepath: []const u8, mountinfo: []const u8) !bool {
    var failed = false;
    if (!isDir(a, repo)) {
        try say(a, out, "FAIL EESSI repository {s} is not a directory", .{repo});
        failed = true;
    } else if (try mountFor(a, repo, mountinfo)) |mount| {
        if (isCvmfsMount(mount.fstype, mount.source)) {
            try say(a, out, "ok   EESSI repository {s} is mounted with cvmfs", .{repo});
        } else {
            try say(a, out, "warn EESSI repository {s} is on {s}, not cvmfs; check the EESSI client or site bind mount", .{ repo, mount.fstype });
        }
    } else {
        try say(a, out, "warn EESSI repository {s} has no mount-table entry", .{repo});
    }

    const paths = try modulePaths(a, modulepath);
    const upstream = try firstUnder(a, paths, repo);
    if (prefix) |p| {
        const local = try firstUnder(a, paths, p);
        switch (precedence(local, upstream)) {
            .no_local => {
                try say(a, out, "FAIL no module directory under {s} is on MODULEPATH", .{p});
                failed = true;
            },
            .no_upstream => try say(a, out, "warn no module directory under {s} is on MODULEPATH", .{repo}),
            .local_first => try say(a, out, "ok   local modules precede EESSI on MODULEPATH", .{}),
            .upstream_first => {
                try say(a, out, "FAIL EESSI precedes local modules on MODULEPATH; an upstream module can hide the local install", .{});
                failed = true;
            },
        }
    } else {
        try say(a, out, "info no local prefix is selected; pass --prefix or set EB_LOCAL_PREFIX", .{});
    }
    return failed;
}

const errno_text = [_][]const u8{
    "Success",
    "Operation not permitted",
    "No such file or directory",
    "No such process",
    "Interrupted system call",
    "Input/output error",
    "No such device or address",
    "Argument list too long",
    "Exec format error",
    "Bad file descriptor",
    "No child processes",
    "Resource temporarily unavailable",
    "Cannot allocate memory",
    "Permission denied",
    "Bad address",
    "Block device required",
    "Device or resource busy",
    "File exists",
    "Invalid cross-device link",
    "No such device",
    "Not a directory",
    "Is a directory",
    "Invalid argument",
    "Too many open files in system",
    "Too many open files",
    "Inappropriate ioctl for device",
    "Text file busy",
    "File too large",
    "No space left on device",
    "Illegal seek",
    "Read-only file system",
    "Too many links",
    "Broken pipe",
    "Numerical argument out of domain",
    "Numerical result out of range",
    "Resource deadlock avoided",
    "File name too long",
    "No locks available",
    "Function not implemented",
    "Directory not empty",
    "Too many levels of symbolic links",
    "Unknown error 41",
    "No message of desired type",
    "Identifier removed",
    "Channel number out of range",
    "Level 2 not synchronized",
    "Level 3 halted",
    "Level 3 reset",
    "Link number out of range",
    "Protocol driver not attached",
    "No CSI structure available",
    "Level 2 halted",
    "Invalid exchange",
    "Invalid request descriptor",
    "Exchange full",
    "No anode",
    "Invalid request code",
    "Invalid slot",
    "Unknown error 58",
    "Bad font file format",
    "Device not a stream",
    "No data available",
    "Timer expired",
    "Out of streams resources",
    "Machine is not on the network",
    "Package not installed",
    "Object is remote",
    "Link has been severed",
    "Advertise error",
    "Srmount error",
    "Communication error on send",
    "Protocol error",
    "Multihop attempted",
    "RFS specific error",
    "Bad message",
    "Value too large for defined data type",
    "Name not unique on network",
    "File descriptor in bad state",
    "Remote address changed",
    "Can not access a needed shared library",
    "Accessing a corrupted shared library",
    ".lib section in a.out corrupted",
    "Attempting to link in too many shared libraries",
    "Cannot exec a shared library directly",
    "Invalid or incomplete multibyte or wide character",
    "Interrupted system call should be restarted",
    "Streams pipe error",
    "Too many users",
    "Socket operation on non-socket",
    "Destination address required",
    "Message too long",
    "Protocol wrong type for socket",
    "Protocol not available",
    "Protocol not supported",
    "Socket type not supported",
    "Operation not supported",
    "Protocol family not supported",
    "Address family not supported by protocol",
    "Address already in use",
    "Cannot assign requested address",
    "Network is down",
    "Network is unreachable",
    "Network dropped connection on reset",
    "Software caused connection abort",
    "Connection reset by peer",
    "No buffer space available",
    "Transport endpoint is already connected",
    "Transport endpoint is not connected",
    "Cannot send after transport endpoint shutdown",
    "Too many references: cannot splice",
    "Connection timed out",
    "Connection refused",
    "Host is down",
    "No route to host",
    "Operation already in progress",
    "Operation now in progress",
    "Stale file handle",
    "Structure needs cleaning",
    "Not a XENIX named type file",
    "No XENIX semaphores available",
    "Is a named type file",
    "Remote I/O error",
    "Disk quota exceeded",
    "No medium found",
    "Wrong medium type",
    "Operation canceled",
    "Required key not available",
    "Key has expired",
    "Key has been revoked",
    "Key was rejected by service",
    "Owner died",
    "State not recoverable",
    "Operation not possible due to RF-kill",
    "Memory page has hardware error",
};

// Python repr keeps a character whose general category is outside C* and Z*, and it keeps ASCII space.
// The ranges are Unicode 15.0, which Python 3.12 uses.
const nonprintable = [_][2]u21{
    .{ 0x0, 0x1F },        .{ 0x7F, 0xA0 },       .{ 0xAD, 0xAD },       .{ 0x378, 0x379 },
    .{ 0x380, 0x383 },     .{ 0x38B, 0x38B },     .{ 0x38D, 0x38D },     .{ 0x3A2, 0x3A2 },
    .{ 0x530, 0x530 },     .{ 0x557, 0x558 },     .{ 0x58B, 0x58C },     .{ 0x590, 0x590 },
    .{ 0x5C8, 0x5CF },     .{ 0x5EB, 0x5EE },     .{ 0x5F5, 0x605 },     .{ 0x61C, 0x61C },
    .{ 0x6DD, 0x6DD },     .{ 0x70E, 0x70F },     .{ 0x74B, 0x74C },     .{ 0x7B2, 0x7BF },
    .{ 0x7FB, 0x7FC },     .{ 0x82E, 0x82F },     .{ 0x83F, 0x83F },     .{ 0x85C, 0x85D },
    .{ 0x85F, 0x85F },     .{ 0x86B, 0x86F },     .{ 0x88F, 0x897 },     .{ 0x8E2, 0x8E2 },
    .{ 0x984, 0x984 },     .{ 0x98D, 0x98E },     .{ 0x991, 0x992 },     .{ 0x9A9, 0x9A9 },
    .{ 0x9B1, 0x9B1 },     .{ 0x9B3, 0x9B5 },     .{ 0x9BA, 0x9BB },     .{ 0x9C5, 0x9C6 },
    .{ 0x9C9, 0x9CA },     .{ 0x9CF, 0x9D6 },     .{ 0x9D8, 0x9DB },     .{ 0x9DE, 0x9DE },
    .{ 0x9E4, 0x9E5 },     .{ 0x9FF, 0xA00 },     .{ 0xA04, 0xA04 },     .{ 0xA0B, 0xA0E },
    .{ 0xA11, 0xA12 },     .{ 0xA29, 0xA29 },     .{ 0xA31, 0xA31 },     .{ 0xA34, 0xA34 },
    .{ 0xA37, 0xA37 },     .{ 0xA3A, 0xA3B },     .{ 0xA3D, 0xA3D },     .{ 0xA43, 0xA46 },
    .{ 0xA49, 0xA4A },     .{ 0xA4E, 0xA50 },     .{ 0xA52, 0xA58 },     .{ 0xA5D, 0xA5D },
    .{ 0xA5F, 0xA65 },     .{ 0xA77, 0xA80 },     .{ 0xA84, 0xA84 },     .{ 0xA8E, 0xA8E },
    .{ 0xA92, 0xA92 },     .{ 0xAA9, 0xAA9 },     .{ 0xAB1, 0xAB1 },     .{ 0xAB4, 0xAB4 },
    .{ 0xABA, 0xABB },     .{ 0xAC6, 0xAC6 },     .{ 0xACA, 0xACA },     .{ 0xACE, 0xACF },
    .{ 0xAD1, 0xADF },     .{ 0xAE4, 0xAE5 },     .{ 0xAF2, 0xAF8 },     .{ 0xB00, 0xB00 },
    .{ 0xB04, 0xB04 },     .{ 0xB0D, 0xB0E },     .{ 0xB11, 0xB12 },     .{ 0xB29, 0xB29 },
    .{ 0xB31, 0xB31 },     .{ 0xB34, 0xB34 },     .{ 0xB3A, 0xB3B },     .{ 0xB45, 0xB46 },
    .{ 0xB49, 0xB4A },     .{ 0xB4E, 0xB54 },     .{ 0xB58, 0xB5B },     .{ 0xB5E, 0xB5E },
    .{ 0xB64, 0xB65 },     .{ 0xB78, 0xB81 },     .{ 0xB84, 0xB84 },     .{ 0xB8B, 0xB8D },
    .{ 0xB91, 0xB91 },     .{ 0xB96, 0xB98 },     .{ 0xB9B, 0xB9B },     .{ 0xB9D, 0xB9D },
    .{ 0xBA0, 0xBA2 },     .{ 0xBA5, 0xBA7 },     .{ 0xBAB, 0xBAD },     .{ 0xBBA, 0xBBD },
    .{ 0xBC3, 0xBC5 },     .{ 0xBC9, 0xBC9 },     .{ 0xBCE, 0xBCF },     .{ 0xBD1, 0xBD6 },
    .{ 0xBD8, 0xBE5 },     .{ 0xBFB, 0xBFF },     .{ 0xC0D, 0xC0D },     .{ 0xC11, 0xC11 },
    .{ 0xC29, 0xC29 },     .{ 0xC3A, 0xC3B },     .{ 0xC45, 0xC45 },     .{ 0xC49, 0xC49 },
    .{ 0xC4E, 0xC54 },     .{ 0xC57, 0xC57 },     .{ 0xC5B, 0xC5C },     .{ 0xC5E, 0xC5F },
    .{ 0xC64, 0xC65 },     .{ 0xC70, 0xC76 },     .{ 0xC8D, 0xC8D },     .{ 0xC91, 0xC91 },
    .{ 0xCA9, 0xCA9 },     .{ 0xCB4, 0xCB4 },     .{ 0xCBA, 0xCBB },     .{ 0xCC5, 0xCC5 },
    .{ 0xCC9, 0xCC9 },     .{ 0xCCE, 0xCD4 },     .{ 0xCD7, 0xCDC },     .{ 0xCDF, 0xCDF },
    .{ 0xCE4, 0xCE5 },     .{ 0xCF0, 0xCF0 },     .{ 0xCF4, 0xCFF },     .{ 0xD0D, 0xD0D },
    .{ 0xD11, 0xD11 },     .{ 0xD45, 0xD45 },     .{ 0xD49, 0xD49 },     .{ 0xD50, 0xD53 },
    .{ 0xD64, 0xD65 },     .{ 0xD80, 0xD80 },     .{ 0xD84, 0xD84 },     .{ 0xD97, 0xD99 },
    .{ 0xDB2, 0xDB2 },     .{ 0xDBC, 0xDBC },     .{ 0xDBE, 0xDBF },     .{ 0xDC7, 0xDC9 },
    .{ 0xDCB, 0xDCE },     .{ 0xDD5, 0xDD5 },     .{ 0xDD7, 0xDD7 },     .{ 0xDE0, 0xDE5 },
    .{ 0xDF0, 0xDF1 },     .{ 0xDF5, 0xE00 },     .{ 0xE3B, 0xE3E },     .{ 0xE5C, 0xE80 },
    .{ 0xE83, 0xE83 },     .{ 0xE85, 0xE85 },     .{ 0xE8B, 0xE8B },     .{ 0xEA4, 0xEA4 },
    .{ 0xEA6, 0xEA6 },     .{ 0xEBE, 0xEBF },     .{ 0xEC5, 0xEC5 },     .{ 0xEC7, 0xEC7 },
    .{ 0xECF, 0xECF },     .{ 0xEDA, 0xEDB },     .{ 0xEE0, 0xEFF },     .{ 0xF48, 0xF48 },
    .{ 0xF6D, 0xF70 },     .{ 0xF98, 0xF98 },     .{ 0xFBD, 0xFBD },     .{ 0xFCD, 0xFCD },
    .{ 0xFDB, 0xFFF },     .{ 0x10C6, 0x10C6 },   .{ 0x10C8, 0x10CC },   .{ 0x10CE, 0x10CF },
    .{ 0x1249, 0x1249 },   .{ 0x124E, 0x124F },   .{ 0x1257, 0x1257 },   .{ 0x1259, 0x1259 },
    .{ 0x125E, 0x125F },   .{ 0x1289, 0x1289 },   .{ 0x128E, 0x128F },   .{ 0x12B1, 0x12B1 },
    .{ 0x12B6, 0x12B7 },   .{ 0x12BF, 0x12BF },   .{ 0x12C1, 0x12C1 },   .{ 0x12C6, 0x12C7 },
    .{ 0x12D7, 0x12D7 },   .{ 0x1311, 0x1311 },   .{ 0x1316, 0x1317 },   .{ 0x135B, 0x135C },
    .{ 0x137D, 0x137F },   .{ 0x139A, 0x139F },   .{ 0x13F6, 0x13F7 },   .{ 0x13FE, 0x13FF },
    .{ 0x1680, 0x1680 },   .{ 0x169D, 0x169F },   .{ 0x16F9, 0x16FF },   .{ 0x1716, 0x171E },
    .{ 0x1737, 0x173F },   .{ 0x1754, 0x175F },   .{ 0x176D, 0x176D },   .{ 0x1771, 0x1771 },
    .{ 0x1774, 0x177F },   .{ 0x17DE, 0x17DF },   .{ 0x17EA, 0x17EF },   .{ 0x17FA, 0x17FF },
    .{ 0x180E, 0x180E },   .{ 0x181A, 0x181F },   .{ 0x1879, 0x187F },   .{ 0x18AB, 0x18AF },
    .{ 0x18F6, 0x18FF },   .{ 0x191F, 0x191F },   .{ 0x192C, 0x192F },   .{ 0x193C, 0x193F },
    .{ 0x1941, 0x1943 },   .{ 0x196E, 0x196F },   .{ 0x1975, 0x197F },   .{ 0x19AC, 0x19AF },
    .{ 0x19CA, 0x19CF },   .{ 0x19DB, 0x19DD },   .{ 0x1A1C, 0x1A1D },   .{ 0x1A5F, 0x1A5F },
    .{ 0x1A7D, 0x1A7E },   .{ 0x1A8A, 0x1A8F },   .{ 0x1A9A, 0x1A9F },   .{ 0x1AAE, 0x1AAF },
    .{ 0x1ACF, 0x1AFF },   .{ 0x1B4D, 0x1B4F },   .{ 0x1B7F, 0x1B7F },   .{ 0x1BF4, 0x1BFB },
    .{ 0x1C38, 0x1C3A },   .{ 0x1C4A, 0x1C4C },   .{ 0x1C89, 0x1C8F },   .{ 0x1CBB, 0x1CBC },
    .{ 0x1CC8, 0x1CCF },   .{ 0x1CFB, 0x1CFF },   .{ 0x1F16, 0x1F17 },   .{ 0x1F1E, 0x1F1F },
    .{ 0x1F46, 0x1F47 },   .{ 0x1F4E, 0x1F4F },   .{ 0x1F58, 0x1F58 },   .{ 0x1F5A, 0x1F5A },
    .{ 0x1F5C, 0x1F5C },   .{ 0x1F5E, 0x1F5E },   .{ 0x1F7E, 0x1F7F },   .{ 0x1FB5, 0x1FB5 },
    .{ 0x1FC5, 0x1FC5 },   .{ 0x1FD4, 0x1FD5 },   .{ 0x1FDC, 0x1FDC },   .{ 0x1FF0, 0x1FF1 },
    .{ 0x1FF5, 0x1FF5 },   .{ 0x1FFF, 0x200F },   .{ 0x2028, 0x202F },   .{ 0x205F, 0x206F },
    .{ 0x2072, 0x2073 },   .{ 0x208F, 0x208F },   .{ 0x209D, 0x209F },   .{ 0x20C1, 0x20CF },
    .{ 0x20F1, 0x20FF },   .{ 0x218C, 0x218F },   .{ 0x2427, 0x243F },   .{ 0x244B, 0x245F },
    .{ 0x2B74, 0x2B75 },   .{ 0x2B96, 0x2B96 },   .{ 0x2CF4, 0x2CF8 },   .{ 0x2D26, 0x2D26 },
    .{ 0x2D28, 0x2D2C },   .{ 0x2D2E, 0x2D2F },   .{ 0x2D68, 0x2D6E },   .{ 0x2D71, 0x2D7E },
    .{ 0x2D97, 0x2D9F },   .{ 0x2DA7, 0x2DA7 },   .{ 0x2DAF, 0x2DAF },   .{ 0x2DB7, 0x2DB7 },
    .{ 0x2DBF, 0x2DBF },   .{ 0x2DC7, 0x2DC7 },   .{ 0x2DCF, 0x2DCF },   .{ 0x2DD7, 0x2DD7 },
    .{ 0x2DDF, 0x2DDF },   .{ 0x2E5E, 0x2E7F },   .{ 0x2E9A, 0x2E9A },   .{ 0x2EF4, 0x2EFF },
    .{ 0x2FD6, 0x2FEF },   .{ 0x2FFC, 0x3000 },   .{ 0x3040, 0x3040 },   .{ 0x3097, 0x3098 },
    .{ 0x3100, 0x3104 },   .{ 0x3130, 0x3130 },   .{ 0x318F, 0x318F },   .{ 0x31E4, 0x31EF },
    .{ 0x321F, 0x321F },   .{ 0xA48D, 0xA48F },   .{ 0xA4C7, 0xA4CF },   .{ 0xA62C, 0xA63F },
    .{ 0xA6F8, 0xA6FF },   .{ 0xA7CB, 0xA7CF },   .{ 0xA7D2, 0xA7D2 },   .{ 0xA7D4, 0xA7D4 },
    .{ 0xA7DA, 0xA7F1 },   .{ 0xA82D, 0xA82F },   .{ 0xA83A, 0xA83F },   .{ 0xA878, 0xA87F },
    .{ 0xA8C6, 0xA8CD },   .{ 0xA8DA, 0xA8DF },   .{ 0xA954, 0xA95E },   .{ 0xA97D, 0xA97F },
    .{ 0xA9CE, 0xA9CE },   .{ 0xA9DA, 0xA9DD },   .{ 0xA9FF, 0xA9FF },   .{ 0xAA37, 0xAA3F },
    .{ 0xAA4E, 0xAA4F },   .{ 0xAA5A, 0xAA5B },   .{ 0xAAC3, 0xAADA },   .{ 0xAAF7, 0xAB00 },
    .{ 0xAB07, 0xAB08 },   .{ 0xAB0F, 0xAB10 },   .{ 0xAB17, 0xAB1F },   .{ 0xAB27, 0xAB27 },
    .{ 0xAB2F, 0xAB2F },   .{ 0xAB6C, 0xAB6F },   .{ 0xABEE, 0xABEF },   .{ 0xABFA, 0xABFF },
    .{ 0xD7A4, 0xD7AF },   .{ 0xD7C7, 0xD7CA },   .{ 0xD7FC, 0xF8FF },   .{ 0xFA6E, 0xFA6F },
    .{ 0xFADA, 0xFAFF },   .{ 0xFB07, 0xFB12 },   .{ 0xFB18, 0xFB1C },   .{ 0xFB37, 0xFB37 },
    .{ 0xFB3D, 0xFB3D },   .{ 0xFB3F, 0xFB3F },   .{ 0xFB42, 0xFB42 },   .{ 0xFB45, 0xFB45 },
    .{ 0xFBC3, 0xFBD2 },   .{ 0xFD90, 0xFD91 },   .{ 0xFDC8, 0xFDCE },   .{ 0xFDD0, 0xFDEF },
    .{ 0xFE1A, 0xFE1F },   .{ 0xFE53, 0xFE53 },   .{ 0xFE67, 0xFE67 },   .{ 0xFE6C, 0xFE6F },
    .{ 0xFE75, 0xFE75 },   .{ 0xFEFD, 0xFF00 },   .{ 0xFFBF, 0xFFC1 },   .{ 0xFFC8, 0xFFC9 },
    .{ 0xFFD0, 0xFFD1 },   .{ 0xFFD8, 0xFFD9 },   .{ 0xFFDD, 0xFFDF },   .{ 0xFFE7, 0xFFE7 },
    .{ 0xFFEF, 0xFFFB },   .{ 0xFFFE, 0xFFFF },   .{ 0x1000C, 0x1000C }, .{ 0x10027, 0x10027 },
    .{ 0x1003B, 0x1003B }, .{ 0x1003E, 0x1003E }, .{ 0x1004E, 0x1004F }, .{ 0x1005E, 0x1007F },
    .{ 0x100FB, 0x100FF }, .{ 0x10103, 0x10106 }, .{ 0x10134, 0x10136 }, .{ 0x1018F, 0x1018F },
    .{ 0x1019D, 0x1019F }, .{ 0x101A1, 0x101CF }, .{ 0x101FE, 0x1027F }, .{ 0x1029D, 0x1029F },
    .{ 0x102D1, 0x102DF }, .{ 0x102FC, 0x102FF }, .{ 0x10324, 0x1032C }, .{ 0x1034B, 0x1034F },
    .{ 0x1037B, 0x1037F }, .{ 0x1039E, 0x1039E }, .{ 0x103C4, 0x103C7 }, .{ 0x103D6, 0x103FF },
    .{ 0x1049E, 0x1049F }, .{ 0x104AA, 0x104AF }, .{ 0x104D4, 0x104D7 }, .{ 0x104FC, 0x104FF },
    .{ 0x10528, 0x1052F }, .{ 0x10564, 0x1056E }, .{ 0x1057B, 0x1057B }, .{ 0x1058B, 0x1058B },
    .{ 0x10593, 0x10593 }, .{ 0x10596, 0x10596 }, .{ 0x105A2, 0x105A2 }, .{ 0x105B2, 0x105B2 },
    .{ 0x105BA, 0x105BA }, .{ 0x105BD, 0x105FF }, .{ 0x10737, 0x1073F }, .{ 0x10756, 0x1075F },
    .{ 0x10768, 0x1077F }, .{ 0x10786, 0x10786 }, .{ 0x107B1, 0x107B1 }, .{ 0x107BB, 0x107FF },
    .{ 0x10806, 0x10807 }, .{ 0x10809, 0x10809 }, .{ 0x10836, 0x10836 }, .{ 0x10839, 0x1083B },
    .{ 0x1083D, 0x1083E }, .{ 0x10856, 0x10856 }, .{ 0x1089F, 0x108A6 }, .{ 0x108B0, 0x108DF },
    .{ 0x108F3, 0x108F3 }, .{ 0x108F6, 0x108FA }, .{ 0x1091C, 0x1091E }, .{ 0x1093A, 0x1093E },
    .{ 0x10940, 0x1097F }, .{ 0x109B8, 0x109BB }, .{ 0x109D0, 0x109D1 }, .{ 0x10A04, 0x10A04 },
    .{ 0x10A07, 0x10A0B }, .{ 0x10A14, 0x10A14 }, .{ 0x10A18, 0x10A18 }, .{ 0x10A36, 0x10A37 },
    .{ 0x10A3B, 0x10A3E }, .{ 0x10A49, 0x10A4F }, .{ 0x10A59, 0x10A5F }, .{ 0x10AA0, 0x10ABF },
    .{ 0x10AE7, 0x10AEA }, .{ 0x10AF7, 0x10AFF }, .{ 0x10B36, 0x10B38 }, .{ 0x10B56, 0x10B57 },
    .{ 0x10B73, 0x10B77 }, .{ 0x10B92, 0x10B98 }, .{ 0x10B9D, 0x10BA8 }, .{ 0x10BB0, 0x10BFF },
    .{ 0x10C49, 0x10C7F }, .{ 0x10CB3, 0x10CBF }, .{ 0x10CF3, 0x10CF9 }, .{ 0x10D28, 0x10D2F },
    .{ 0x10D3A, 0x10E5F }, .{ 0x10E7F, 0x10E7F }, .{ 0x10EAA, 0x10EAA }, .{ 0x10EAE, 0x10EAF },
    .{ 0x10EB2, 0x10EFC }, .{ 0x10F28, 0x10F2F }, .{ 0x10F5A, 0x10F6F }, .{ 0x10F8A, 0x10FAF },
    .{ 0x10FCC, 0x10FDF }, .{ 0x10FF7, 0x10FFF }, .{ 0x1104E, 0x11051 }, .{ 0x11076, 0x1107E },
    .{ 0x110BD, 0x110BD }, .{ 0x110C3, 0x110CF }, .{ 0x110E9, 0x110EF }, .{ 0x110FA, 0x110FF },
    .{ 0x11135, 0x11135 }, .{ 0x11148, 0x1114F }, .{ 0x11177, 0x1117F }, .{ 0x111E0, 0x111E0 },
    .{ 0x111F5, 0x111FF }, .{ 0x11212, 0x11212 }, .{ 0x11242, 0x1127F }, .{ 0x11287, 0x11287 },
    .{ 0x11289, 0x11289 }, .{ 0x1128E, 0x1128E }, .{ 0x1129E, 0x1129E }, .{ 0x112AA, 0x112AF },
    .{ 0x112EB, 0x112EF }, .{ 0x112FA, 0x112FF }, .{ 0x11304, 0x11304 }, .{ 0x1130D, 0x1130E },
    .{ 0x11311, 0x11312 }, .{ 0x11329, 0x11329 }, .{ 0x11331, 0x11331 }, .{ 0x11334, 0x11334 },
    .{ 0x1133A, 0x1133A }, .{ 0x11345, 0x11346 }, .{ 0x11349, 0x1134A }, .{ 0x1134E, 0x1134F },
    .{ 0x11351, 0x11356 }, .{ 0x11358, 0x1135C }, .{ 0x11364, 0x11365 }, .{ 0x1136D, 0x1136F },
    .{ 0x11375, 0x113FF }, .{ 0x1145C, 0x1145C }, .{ 0x11462, 0x1147F }, .{ 0x114C8, 0x114CF },
    .{ 0x114DA, 0x1157F }, .{ 0x115B6, 0x115B7 }, .{ 0x115DE, 0x115FF }, .{ 0x11645, 0x1164F },
    .{ 0x1165A, 0x1165F }, .{ 0x1166D, 0x1167F }, .{ 0x116BA, 0x116BF }, .{ 0x116CA, 0x116FF },
    .{ 0x1171B, 0x1171C }, .{ 0x1172C, 0x1172F }, .{ 0x11747, 0x117FF }, .{ 0x1183C, 0x1189F },
    .{ 0x118F3, 0x118FE }, .{ 0x11907, 0x11908 }, .{ 0x1190A, 0x1190B }, .{ 0x11914, 0x11914 },
    .{ 0x11917, 0x11917 }, .{ 0x11936, 0x11936 }, .{ 0x11939, 0x1193A }, .{ 0x11947, 0x1194F },
    .{ 0x1195A, 0x1199F }, .{ 0x119A8, 0x119A9 }, .{ 0x119D8, 0x119D9 }, .{ 0x119E5, 0x119FF },
    .{ 0x11A48, 0x11A4F }, .{ 0x11AA3, 0x11AAF }, .{ 0x11AF9, 0x11AFF }, .{ 0x11B0A, 0x11BFF },
    .{ 0x11C09, 0x11C09 }, .{ 0x11C37, 0x11C37 }, .{ 0x11C46, 0x11C4F }, .{ 0x11C6D, 0x11C6F },
    .{ 0x11C90, 0x11C91 }, .{ 0x11CA8, 0x11CA8 }, .{ 0x11CB7, 0x11CFF }, .{ 0x11D07, 0x11D07 },
    .{ 0x11D0A, 0x11D0A }, .{ 0x11D37, 0x11D39 }, .{ 0x11D3B, 0x11D3B }, .{ 0x11D3E, 0x11D3E },
    .{ 0x11D48, 0x11D4F }, .{ 0x11D5A, 0x11D5F }, .{ 0x11D66, 0x11D66 }, .{ 0x11D69, 0x11D69 },
    .{ 0x11D8F, 0x11D8F }, .{ 0x11D92, 0x11D92 }, .{ 0x11D99, 0x11D9F }, .{ 0x11DAA, 0x11EDF },
    .{ 0x11EF9, 0x11EFF }, .{ 0x11F11, 0x11F11 }, .{ 0x11F3B, 0x11F3D }, .{ 0x11F5A, 0x11FAF },
    .{ 0x11FB1, 0x11FBF }, .{ 0x11FF2, 0x11FFE }, .{ 0x1239A, 0x123FF }, .{ 0x1246F, 0x1246F },
    .{ 0x12475, 0x1247F }, .{ 0x12544, 0x12F8F }, .{ 0x12FF3, 0x12FFF }, .{ 0x13430, 0x1343F },
    .{ 0x13456, 0x143FF }, .{ 0x14647, 0x167FF }, .{ 0x16A39, 0x16A3F }, .{ 0x16A5F, 0x16A5F },
    .{ 0x16A6A, 0x16A6D }, .{ 0x16ABF, 0x16ABF }, .{ 0x16ACA, 0x16ACF }, .{ 0x16AEE, 0x16AEF },
    .{ 0x16AF6, 0x16AFF }, .{ 0x16B46, 0x16B4F }, .{ 0x16B5A, 0x16B5A }, .{ 0x16B62, 0x16B62 },
    .{ 0x16B78, 0x16B7C }, .{ 0x16B90, 0x16E3F }, .{ 0x16E9B, 0x16EFF }, .{ 0x16F4B, 0x16F4E },
    .{ 0x16F88, 0x16F8E }, .{ 0x16FA0, 0x16FDF }, .{ 0x16FE5, 0x16FEF }, .{ 0x16FF2, 0x16FFF },
    .{ 0x187F8, 0x187FF }, .{ 0x18CD6, 0x18CFF }, .{ 0x18D09, 0x1AFEF }, .{ 0x1AFF4, 0x1AFF4 },
    .{ 0x1AFFC, 0x1AFFC }, .{ 0x1AFFF, 0x1AFFF }, .{ 0x1B123, 0x1B131 }, .{ 0x1B133, 0x1B14F },
    .{ 0x1B153, 0x1B154 }, .{ 0x1B156, 0x1B163 }, .{ 0x1B168, 0x1B16F }, .{ 0x1B2FC, 0x1BBFF },
    .{ 0x1BC6B, 0x1BC6F }, .{ 0x1BC7D, 0x1BC7F }, .{ 0x1BC89, 0x1BC8F }, .{ 0x1BC9A, 0x1BC9B },
    .{ 0x1BCA0, 0x1CEFF }, .{ 0x1CF2E, 0x1CF2F }, .{ 0x1CF47, 0x1CF4F }, .{ 0x1CFC4, 0x1CFFF },
    .{ 0x1D0F6, 0x1D0FF }, .{ 0x1D127, 0x1D128 }, .{ 0x1D173, 0x1D17A }, .{ 0x1D1EB, 0x1D1FF },
    .{ 0x1D246, 0x1D2BF }, .{ 0x1D2D4, 0x1D2DF }, .{ 0x1D2F4, 0x1D2FF }, .{ 0x1D357, 0x1D35F },
    .{ 0x1D379, 0x1D3FF }, .{ 0x1D455, 0x1D455 }, .{ 0x1D49D, 0x1D49D }, .{ 0x1D4A0, 0x1D4A1 },
    .{ 0x1D4A3, 0x1D4A4 }, .{ 0x1D4A7, 0x1D4A8 }, .{ 0x1D4AD, 0x1D4AD }, .{ 0x1D4BA, 0x1D4BA },
    .{ 0x1D4BC, 0x1D4BC }, .{ 0x1D4C4, 0x1D4C4 }, .{ 0x1D506, 0x1D506 }, .{ 0x1D50B, 0x1D50C },
    .{ 0x1D515, 0x1D515 }, .{ 0x1D51D, 0x1D51D }, .{ 0x1D53A, 0x1D53A }, .{ 0x1D53F, 0x1D53F },
    .{ 0x1D545, 0x1D545 }, .{ 0x1D547, 0x1D549 }, .{ 0x1D551, 0x1D551 }, .{ 0x1D6A6, 0x1D6A7 },
    .{ 0x1D7CC, 0x1D7CD }, .{ 0x1DA8C, 0x1DA9A }, .{ 0x1DAA0, 0x1DAA0 }, .{ 0x1DAB0, 0x1DEFF },
    .{ 0x1DF1F, 0x1DF24 }, .{ 0x1DF2B, 0x1DFFF }, .{ 0x1E007, 0x1E007 }, .{ 0x1E019, 0x1E01A },
    .{ 0x1E022, 0x1E022 }, .{ 0x1E025, 0x1E025 }, .{ 0x1E02B, 0x1E02F }, .{ 0x1E06E, 0x1E08E },
    .{ 0x1E090, 0x1E0FF }, .{ 0x1E12D, 0x1E12F }, .{ 0x1E13E, 0x1E13F }, .{ 0x1E14A, 0x1E14D },
    .{ 0x1E150, 0x1E28F }, .{ 0x1E2AF, 0x1E2BF }, .{ 0x1E2FA, 0x1E2FE }, .{ 0x1E300, 0x1E4CF },
    .{ 0x1E4FA, 0x1E7DF }, .{ 0x1E7E7, 0x1E7E7 }, .{ 0x1E7EC, 0x1E7EC }, .{ 0x1E7EF, 0x1E7EF },
    .{ 0x1E7FF, 0x1E7FF }, .{ 0x1E8C5, 0x1E8C6 }, .{ 0x1E8D7, 0x1E8FF }, .{ 0x1E94C, 0x1E94F },
    .{ 0x1E95A, 0x1E95D }, .{ 0x1E960, 0x1EC70 }, .{ 0x1ECB5, 0x1ED00 }, .{ 0x1ED3E, 0x1EDFF },
    .{ 0x1EE04, 0x1EE04 }, .{ 0x1EE20, 0x1EE20 }, .{ 0x1EE23, 0x1EE23 }, .{ 0x1EE25, 0x1EE26 },
    .{ 0x1EE28, 0x1EE28 }, .{ 0x1EE33, 0x1EE33 }, .{ 0x1EE38, 0x1EE38 }, .{ 0x1EE3A, 0x1EE3A },
    .{ 0x1EE3C, 0x1EE41 }, .{ 0x1EE43, 0x1EE46 }, .{ 0x1EE48, 0x1EE48 }, .{ 0x1EE4A, 0x1EE4A },
    .{ 0x1EE4C, 0x1EE4C }, .{ 0x1EE50, 0x1EE50 }, .{ 0x1EE53, 0x1EE53 }, .{ 0x1EE55, 0x1EE56 },
    .{ 0x1EE58, 0x1EE58 }, .{ 0x1EE5A, 0x1EE5A }, .{ 0x1EE5C, 0x1EE5C }, .{ 0x1EE5E, 0x1EE5E },
    .{ 0x1EE60, 0x1EE60 }, .{ 0x1EE63, 0x1EE63 }, .{ 0x1EE65, 0x1EE66 }, .{ 0x1EE6B, 0x1EE6B },
    .{ 0x1EE73, 0x1EE73 }, .{ 0x1EE78, 0x1EE78 }, .{ 0x1EE7D, 0x1EE7D }, .{ 0x1EE7F, 0x1EE7F },
    .{ 0x1EE8A, 0x1EE8A }, .{ 0x1EE9C, 0x1EEA0 }, .{ 0x1EEA4, 0x1EEA4 }, .{ 0x1EEAA, 0x1EEAA },
    .{ 0x1EEBC, 0x1EEEF }, .{ 0x1EEF2, 0x1EFFF }, .{ 0x1F02C, 0x1F02F }, .{ 0x1F094, 0x1F09F },
    .{ 0x1F0AF, 0x1F0B0 }, .{ 0x1F0C0, 0x1F0C0 }, .{ 0x1F0D0, 0x1F0D0 }, .{ 0x1F0F6, 0x1F0FF },
    .{ 0x1F1AE, 0x1F1E5 }, .{ 0x1F203, 0x1F20F }, .{ 0x1F23C, 0x1F23F }, .{ 0x1F249, 0x1F24F },
    .{ 0x1F252, 0x1F25F }, .{ 0x1F266, 0x1F2FF }, .{ 0x1F6D8, 0x1F6DB }, .{ 0x1F6ED, 0x1F6EF },
    .{ 0x1F6FD, 0x1F6FF }, .{ 0x1F777, 0x1F77A }, .{ 0x1F7DA, 0x1F7DF }, .{ 0x1F7EC, 0x1F7EF },
    .{ 0x1F7F1, 0x1F7FF }, .{ 0x1F80C, 0x1F80F }, .{ 0x1F848, 0x1F84F }, .{ 0x1F85A, 0x1F85F },
    .{ 0x1F888, 0x1F88F }, .{ 0x1F8AE, 0x1F8AF }, .{ 0x1F8B2, 0x1F8FF }, .{ 0x1FA54, 0x1FA5F },
    .{ 0x1FA6E, 0x1FA6F }, .{ 0x1FA7D, 0x1FA7F }, .{ 0x1FA89, 0x1FA8F }, .{ 0x1FABE, 0x1FABE },
    .{ 0x1FAC6, 0x1FACD }, .{ 0x1FADC, 0x1FADF }, .{ 0x1FAE9, 0x1FAEF }, .{ 0x1FAF9, 0x1FAFF },
    .{ 0x1FB93, 0x1FB93 }, .{ 0x1FBCB, 0x1FBEF }, .{ 0x1FBFA, 0x1FFFF }, .{ 0x2A6E0, 0x2A6FF },
    .{ 0x2B73A, 0x2B73F }, .{ 0x2B81E, 0x2B81F }, .{ 0x2CEA2, 0x2CEAF }, .{ 0x2EBE1, 0x2F7FF },
    .{ 0x2FA1E, 0x2FFFF }, .{ 0x3134B, 0x3134F }, .{ 0x323B0, 0xE00FF }, .{ 0xE01F0, 0x10FFFF },
};

fn isPrintable(c: u21) bool {
    var lo: usize = 0;
    var hi: usize = nonprintable.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const bounds = nonprintable[mid];
        if (c < bounds[0]) {
            hi = mid;
        } else if (c > bounds[1]) {
            lo = mid + 1;
        } else return false;
    }
    return true;
}

fn pyRepr(a: Allocator, s: []const u8) ![]u8 {
    const has_single = std.mem.indexOfScalar(u8, s, '\'') != null;
    const has_double = std.mem.indexOfScalar(u8, s, '"') != null;
    const quote: u8 = if (has_single and !has_double) '"' else '\'';
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, quote);
    var i: usize = 0;
    while (i < s.len) {
        const cp = decodeAt(s, i);
        const raw = s[i .. i + cp.len];
        i += cp.len;
        const c = cp.value;
        if (c == quote or c == '\\') {
            try out.append(a, '\\');
            try out.append(a, @intCast(c));
        } else if (c == '\n') {
            try out.appendSlice(a, "\\n");
        } else if (c == '\r') {
            try out.appendSlice(a, "\\r");
        } else if (c == '\t') {
            try out.appendSlice(a, "\\t");
        } else if (cp.len == 1 and raw[0] >= 0x80) {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "\\udc{x:0>2}", .{raw[0]}));
        } else if (isPrintable(c)) {
            try out.appendSlice(a, raw);
        } else if (c <= 0xff) {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "\\x{x:0>2}", .{c}));
        } else if (c <= 0xffff) {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "\\u{x:0>4}", .{c}));
        } else {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "\\U{x:0>8}", .{c}));
        }
    }
    try out.append(a, quote);
    return out.items;
}

/// Python standard error uses backslashreplace, so one invalid UTF-8 byte is `\udcXX`.
fn stderrText(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const cp = decodeAt(s, i);
        if (cp.len == 1 and s[i] >= 0x80) {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "\\udc{x:0>2}", .{s[i]}));
            i += 1;
            continue;
        }
        try out.appendSlice(a, s[i .. i + cp.len]);
        i += cp.len;
    }
    return out.items;
}

fn osError(a: Allocator, code: usize, path: []const u8) ![]u8 {
    const text = if (code < errno_text.len) errno_text[code] else try std.fmt.allocPrint(a, "Unknown error {d}", .{code});
    return std.fmt.allocPrint(a, "[Errno {d}] {s}: {s}", .{ code, text, try pyRepr(a, path) });
}

const Utf8Fault = struct {
    start: usize,
    end: usize,
    reason: []const u8,
};

fn cont(b: u8) bool {
    return b & 0xc0 == 0x80;
}

fn utf8Fault(s: []const u8) ?Utf8Fault {
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        var need: usize = 0;
        var lo: u8 = 0x80;
        var hi: u8 = 0xbf;
        if (b >= 0xc2 and b <= 0xdf) {
            need = 1;
        } else if (b == 0xe0) {
            need = 2;
            lo = 0xa0;
        } else if (b >= 0xe1 and b <= 0xec) {
            need = 2;
        } else if (b == 0xed) {
            need = 2;
            hi = 0x9f;
        } else if (b >= 0xee and b <= 0xef) {
            need = 2;
        } else if (b == 0xf0) {
            need = 3;
            lo = 0x90;
        } else if (b >= 0xf1 and b <= 0xf3) {
            need = 3;
        } else if (b == 0xf4) {
            need = 3;
            hi = 0x8f;
        } else {
            return .{ .start = i, .end = i + 1, .reason = "invalid start byte" };
        }
        var k: usize = 1;
        while (k <= need) : (k += 1) {
            if (i + k >= s.len) return .{ .start = i, .end = i + k, .reason = "unexpected end of data" };
            const c = s[i + k];
            const ok = if (k == 1) (c >= lo and c <= hi) else cont(c);
            if (!ok) return .{ .start = i, .end = i + k, .reason = "invalid continuation byte" };
        }
        i += need + 1;
    }
    return null;
}

fn utf8Error(a: Allocator, s: []const u8, f: Utf8Fault) ![]u8 {
    if (f.end == f.start + 1) {
        return std.fmt.allocPrint(a, "'utf-8' codec can't decode byte 0x{x:0>2} in position {d}: {s}", .{ s[f.start], f.start, f.reason });
    }
    return std.fmt.allocPrint(a, "'utf-8' codec can't decode bytes in position {d}-{d}: {s}", .{ f.start, f.end - 1, f.reason });
}

const ReadResult = union(enum) {
    text: []const u8,
    failure: []const u8,
};

fn readMountinfo(a: Allocator, path: []const u8) !ReadResult {
    if (hasNul(path)) return .{ .failure = "embedded null byte" };
    const z = try zpath(a, path);
    const opened = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
    const open_err = linux.errno(opened);
    if (open_err != .SUCCESS) return .{ .failure = try osError(a, @backingInt(open_err), path) };
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);

    var x: linux.Statx = undefined;
    const st = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &x);
    const st_err = linux.errno(st);
    if (st_err != .SUCCESS) return .{ .failure = try osError(a, @backingInt(st_err), path) };
    if (x.mode & linux.S.IFMT != linux.S.IFREG) return .{ .failure = "not a regular file" };

    var data: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                try data.appendSlice(a, buf[0..rc]);
            },
            .INTR => continue,
            else => |e| return .{ .failure = try osError(a, @backingInt(e), path) },
        }
    }
    if (utf8Fault(data.items)) |f| return .{ .failure = try utf8Error(a, data.items, f) };
    return .{ .text = data.items };
}

const Opt = enum { help_short, help, repo, prefix, mountinfo };

const opt_names = [_][]const u8{ "-h", "--help", "--repo", "--prefix", "--mountinfo" };

fn optOf(i: usize) Opt {
    return @fromBackingInt(@intCast(i));
}

fn isHelp(o: Opt) bool {
    return o == .help_short or o == .help;
}

fn optLabel(o: Opt) []const u8 {
    return if (isHelp(o)) "-h/--help" else opt_names[@backingInt(o)];
}

const Match = struct {
    opt: ?Opt,
    sep: bool = false,
    explicit: ?[]const u8 = null,
};

const Class = union(enum) {
    argument,
    end,
    options: []const Match,
};

const DigitRun = struct {
    first: u21,
    last: u21,
};

// Unicode 15.1 category Nd, the digits of Python 3.13 \d and int().
const digit_runs = [_]DigitRun{
    .{ .first = 0x30, .last = 0x39 },
    .{ .first = 0x660, .last = 0x669 },
    .{ .first = 0x6f0, .last = 0x6f9 },
    .{ .first = 0x7c0, .last = 0x7c9 },
    .{ .first = 0x966, .last = 0x96f },
    .{ .first = 0x9e6, .last = 0x9ef },
    .{ .first = 0xa66, .last = 0xa6f },
    .{ .first = 0xae6, .last = 0xaef },
    .{ .first = 0xb66, .last = 0xb6f },
    .{ .first = 0xbe6, .last = 0xbef },
    .{ .first = 0xc66, .last = 0xc6f },
    .{ .first = 0xce6, .last = 0xcef },
    .{ .first = 0xd66, .last = 0xd6f },
    .{ .first = 0xde6, .last = 0xdef },
    .{ .first = 0xe50, .last = 0xe59 },
    .{ .first = 0xed0, .last = 0xed9 },
    .{ .first = 0xf20, .last = 0xf29 },
    .{ .first = 0x1040, .last = 0x1049 },
    .{ .first = 0x1090, .last = 0x1099 },
    .{ .first = 0x17e0, .last = 0x17e9 },
    .{ .first = 0x1810, .last = 0x1819 },
    .{ .first = 0x1946, .last = 0x194f },
    .{ .first = 0x19d0, .last = 0x19d9 },
    .{ .first = 0x1a80, .last = 0x1a89 },
    .{ .first = 0x1a90, .last = 0x1a99 },
    .{ .first = 0x1b50, .last = 0x1b59 },
    .{ .first = 0x1bb0, .last = 0x1bb9 },
    .{ .first = 0x1c40, .last = 0x1c49 },
    .{ .first = 0x1c50, .last = 0x1c59 },
    .{ .first = 0xa620, .last = 0xa629 },
    .{ .first = 0xa8d0, .last = 0xa8d9 },
    .{ .first = 0xa900, .last = 0xa909 },
    .{ .first = 0xa9d0, .last = 0xa9d9 },
    .{ .first = 0xa9f0, .last = 0xa9f9 },
    .{ .first = 0xaa50, .last = 0xaa59 },
    .{ .first = 0xabf0, .last = 0xabf9 },
    .{ .first = 0xff10, .last = 0xff19 },
    .{ .first = 0x104a0, .last = 0x104a9 },
    .{ .first = 0x10d30, .last = 0x10d39 },
    .{ .first = 0x11066, .last = 0x1106f },
    .{ .first = 0x110f0, .last = 0x110f9 },
    .{ .first = 0x11136, .last = 0x1113f },
    .{ .first = 0x111d0, .last = 0x111d9 },
    .{ .first = 0x112f0, .last = 0x112f9 },
    .{ .first = 0x11450, .last = 0x11459 },
    .{ .first = 0x114d0, .last = 0x114d9 },
    .{ .first = 0x11650, .last = 0x11659 },
    .{ .first = 0x116c0, .last = 0x116c9 },
    .{ .first = 0x11730, .last = 0x11739 },
    .{ .first = 0x118e0, .last = 0x118e9 },
    .{ .first = 0x11950, .last = 0x11959 },
    .{ .first = 0x11c50, .last = 0x11c59 },
    .{ .first = 0x11d50, .last = 0x11d59 },
    .{ .first = 0x11da0, .last = 0x11da9 },
    .{ .first = 0x11f50, .last = 0x11f59 },
    .{ .first = 0x16a60, .last = 0x16a69 },
    .{ .first = 0x16ac0, .last = 0x16ac9 },
    .{ .first = 0x16b50, .last = 0x16b59 },
    .{ .first = 0x1d7ce, .last = 0x1d7ff },
    .{ .first = 0x1e140, .last = 0x1e149 },
    .{ .first = 0x1e2f0, .last = 0x1e2f9 },
    .{ .first = 0x1e4f0, .last = 0x1e4f9 },
    .{ .first = 0x1e950, .last = 0x1e959 },
    .{ .first = 0x1fbf0, .last = 0x1fbf9 },
};

fn decimalDigit(c: u21) ?u4 {
    if (c < 0x80) return if (c >= '0' and c <= '9') @intCast(c - '0') else null;
    for (digit_runs) |digits| {
        if (c >= digits.first and c <= digits.last) return @intCast((c - digits.first) % 10);
    }
    return null;
}

fn digitAt(s: []const u8, i: usize) ?Cp {
    const cp = decodeAt(s, i);
    if (cp.len == 1 and s[i] >= 0x80) return null;
    if (decimalDigit(cp.value) == null) return null;
    return cp;
}

fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    while (i < s.len) {
        const cp = digitAt(s, i) orelse return false;
        i += cp.len;
    }
    return true;
}

fn isNegativeNumber(s: []const u8) bool {
    if (s.len < 2 or s[0] != '-') return false;
    var rest = s[1..];
    // argparse matches ^-\d+$|^-\d*\.\d+$, and $ also matches before one final newline.
    if (rest[rest.len - 1] == '\n') rest = rest[0 .. rest.len - 1];
    if (isDigits(rest)) return true;
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return false;
    const whole = rest[0..dot];
    const frac = rest[dot + 1 ..];
    if (whole.len > 0 and !isDigits(whole)) return false;
    return isDigits(frac);
}

fn classify(a: Allocator, arg: []const u8) !Class {
    if (arg.len == 0 or arg[0] != '-') return .argument;
    for (opt_names, 0..) |name, i| {
        if (std.mem.eql(u8, arg, name)) {
            const one = try a.alloc(Match, 1);
            one[0] = .{ .opt = optOf(i) };
            return .{ .options = one };
        }
    }
    if (arg.len == 1) return .argument;
    const eq = std.mem.indexOfScalar(u8, arg, '=');
    const prefix = if (eq) |e| arg[0..e] else arg;
    const explicit: ?[]const u8 = if (eq) |e| arg[e + 1 ..] else null;
    if (eq != null) {
        for (opt_names, 0..) |name, i| {
            if (std.mem.eql(u8, prefix, name)) {
                const one = try a.alloc(Match, 1);
                one[0] = .{ .opt = optOf(i), .sep = true, .explicit = explicit };
                return .{ .options = one };
            }
        }
    }
    var found: std.ArrayList(Match) = .empty;
    if (arg[1] == '-') {
        for (opt_names, 0..) |name, i| {
            if (std.mem.startsWith(u8, name, prefix)) {
                try found.append(a, .{ .opt = optOf(i), .sep = eq != null, .explicit = explicit });
            }
        }
    } else {
        const short = arg[0..2];
        for (opt_names, 0..) |name, i| {
            if (std.mem.eql(u8, name, short)) {
                try found.append(a, .{ .opt = optOf(i), .sep = false, .explicit = arg[2..] });
            } else if (std.mem.startsWith(u8, name, prefix)) {
                try found.append(a, .{ .opt = optOf(i), .sep = eq != null, .explicit = explicit });
            }
        }
    }
    if (found.items.len > 0) return .{ .options = found.items };
    if (isNegativeNumber(arg)) return .argument;
    if (std.mem.indexOfScalar(u8, arg, ' ') != null) return .argument;
    const one = try a.alloc(Match, 1);
    one[0] = .{ .opt = null };
    return .{ .options = one };
}

const Parsed = struct {
    repo: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
    mountinfo: ?[]const u8 = null,
    help: bool = false,
    error_text: ?[]const u8 = null,
};

fn parseArgs(a: Allocator, args: []const []const u8) !Parsed {
    var parsed: Parsed = .{};
    const classes = try a.alloc(Class, args.len);
    var ended = false;
    for (args, 0..) |arg, i| {
        if (ended) {
            classes[i] = .argument;
        } else if (std.mem.eql(u8, arg, "--")) {
            classes[i] = .end;
            ended = true;
        } else {
            classes[i] = try classify(a, arg);
        }
    }
    var extras: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) {
        switch (classes[i]) {
            .argument, .end => {
                try extras.append(a, args[i]);
                i += 1;
                continue;
            },
            .options => |matches| {
                if (matches.len > 1) {
                    var names: std.ArrayList(u8) = .empty;
                    for (matches, 0..) |m, k| {
                        if (k > 0) try names.appendSlice(a, ", ");
                        try names.appendSlice(a, opt_names[@backingInt(m.opt.?)]);
                    }
                    parsed.error_text = try std.fmt.allocPrint(a, "ambiguous option: {s} could match {s}", .{ args[i], names.items });
                    return parsed;
                }
                const m = matches[0];
                const opt = m.opt orelse {
                    try extras.append(a, args[i]);
                    i += 1;
                    continue;
                };
                if (isHelp(opt)) {
                    if (m.explicit) |ex| {
                        if (opt == .help_short and ex.len > 0) {
                            if (m.sep or ex[0] == '-') {
                                parsed.error_text = try std.fmt.allocPrint(a, "argument -h/--help: ignored explicit argument {s}", .{try pyRepr(a, ex)});
                                return parsed;
                            }
                            parsed.help = true;
                            return parsed;
                        }
                        parsed.error_text = try std.fmt.allocPrint(a, "argument -h/--help: ignored explicit argument {s}", .{try pyRepr(a, ex)});
                        return parsed;
                    }
                    parsed.help = true;
                    return parsed;
                }
                var value: []const u8 = undefined;
                if (m.explicit) |ex| {
                    value = ex;
                    i += 1;
                } else {
                    if (i + 1 >= args.len or classes[i + 1] != .argument) {
                        parsed.error_text = try std.fmt.allocPrint(a, "argument {s}: expected one argument", .{optLabel(opt)});
                        return parsed;
                    }
                    value = args[i + 1];
                    i += 2;
                }
                switch (opt) {
                    .repo => parsed.repo = value,
                    .prefix => parsed.prefix = value,
                    .mountinfo => parsed.mountinfo = value,
                    .help_short, .help => unreachable,
                }
            },
        }
    }
    if (extras.items.len > 0) {
        parsed.error_text = try std.fmt.allocPrint(a, "unrecognized arguments: {s}", .{try std.mem.join(a, " ", extras.items)});
    }
    return parsed;
}

fn isIntSpace(c: u21) bool {
    return isSpace(c) and !(c >= 0x1c and c <= 0x1f);
}

fn trimInt(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const cp = decodeAt(text, start);
        if ((cp.len == 1 and text[start] >= 0x80) or !isIntSpace(cp.value)) break;
        start += cp.len;
    }
    var end = start;
    var i = start;
    while (i < text.len) {
        const cp = decodeAt(text, i);
        const blank = !(cp.len == 1 and text[i] >= 0x80) and isIntSpace(cp.value);
        i += cp.len;
        if (!blank) end = i;
    }
    return text[start..end];
}

/// Python int of a COLUMNS string, with one _ between digits and Unicode decimal digits.
/// A negative value becomes 0, and a value past maxInt(i64) / 4 saturates.
fn columnCount(text: []const u8) ?i64 {
    if (text.len == 0) return null;
    var i: usize = 0;
    const neg = text[0] == '-';
    if (text[0] == '+' or neg) i = 1;
    if (i >= text.len) return null;
    const cap: i64 = std.math.maxInt(i64) / 4;
    var seen = false;
    var prev_break = true;
    var value: i64 = 0;
    var capped = false;
    while (i < text.len) {
        if (text[i] == '_') {
            if (prev_break) return null;
            prev_break = true;
            i += 1;
            continue;
        }
        const cp = digitAt(text, i) orelse return null;
        i += cp.len;
        seen = true;
        prev_break = false;
        if (!capped and !neg) {
            const digit: i64 = decimalDigit(cp.value).?;
            if (value > @divFloor(cap - digit, 10)) {
                capped = true;
            } else {
                value = value * 10 + digit;
            }
        }
    }
    if (!seen or prev_break) return null;
    if (neg) return 0;
    return if (capped) cap else value;
}

fn terminalColumns(env: *const Env) i64 {
    if (env.get("COLUMNS")) |raw| {
        if (columnCount(trimInt(raw))) |n| if (n > 0) return n;
    }
    var ws: std.posix.winsize = undefined;
    const rc = linux.ioctl(1, linux.T.IOCGWINSZ, @intFromPtr(&ws));
    if (linux.errno(rc) == .SUCCESS and ws.col > 0) return ws.col;
    return 80;
}

const Formatter = struct {
    a: Allocator,
    prog: []const u8,
    width: i64,
    max_help_position: i64,
};

fn spaces(a: Allocator, n: i64) ![]u8 {
    const len: usize = if (n > 0) @intCast(n) else 0;
    const s = try a.alloc(u8, len);
    @memset(s, ' ');
    return s;
}

fn usageLines(f: Formatter, parts: []const []const u8, indent: []const u8, prefixed: bool) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var line: std.ArrayList([]const u8) = .empty;
    const indent_length: i64 = @intCast(indent.len);
    var line_len: i64 = if (prefixed) @as(i64, "usage: ".len) - 1 else indent_length - 1;
    for (parts) |part| {
        const plen: i64 = @intCast(codePoints(part));
        if (line_len + 1 + plen > f.width and line.items.len > 0) {
            try lines.append(f.a, try std.mem.concat(f.a, u8, &.{ indent, try std.mem.join(f.a, " ", line.items) }));
            line = .empty;
            line_len = indent_length - 1;
        }
        try line.append(f.a, part);
        line_len += plen + 1;
    }
    if (line.items.len > 0) try lines.append(f.a, try std.mem.concat(f.a, u8, &.{ indent, try std.mem.join(f.a, " ", line.items) }));
    if (prefixed and lines.items.len > 0) lines.items[0] = lines.items[0][indent.len..];
    return lines.items;
}

fn formatUsage(f: Formatter) ![]u8 {
    const opt_parts = [_][]const u8{ "[-h]", "[--repo REPO]", "[--prefix PREFIX]", "[--mountinfo MOUNTINFO]" };
    var usage = try std.fmt.allocPrint(f.a, "{s} {s}", .{ f.prog, try std.mem.join(f.a, " ", &opt_parts) });
    const prefix_len: i64 = "usage: ".len;
    // argparse measures the usage line in characters. A multibyte program name is one character per code point.
    const prog_len: i64 = @intCast(codePoints(f.prog));
    if (prefix_len + @as(i64, @intCast(codePoints(usage))) > f.width) {
        var lines: []const []const u8 = undefined;
        if (@as(f64, @floatFromInt(prefix_len + prog_len)) <= 0.75 * @as(f64, @floatFromInt(f.width))) {
            const indent = try spaces(f.a, prefix_len + prog_len + 1);
            const parts = [_][]const u8{ f.prog, opt_parts[0], opt_parts[1], opt_parts[2], opt_parts[3] };
            lines = try usageLines(f, &parts, indent, true);
        } else {
            const indent = try spaces(f.a, prefix_len);
            const wrapped = try usageLines(f, &opt_parts, indent, false);
            const all = try f.a.alloc([]const u8, wrapped.len + 1);
            all[0] = f.prog;
            @memcpy(all[1..], wrapped);
            lines = all;
        }
        usage = try std.mem.join(f.a, "\n", lines);
    }
    return std.fmt.allocPrint(f.a, "usage: {s}", .{usage});
}

fn isWrapSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn isWrapWord(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_';
}

fn isWrapLetter(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_';
}

fn isEmPunct(c: u8) bool {
    return isWrapWord(c) or c == '!' or c == '"' or c == '\'' or c == '&' or c == '.' or c == ',' or c == '?';
}

fn chunkIsSpace(s: []const u8) bool {
    if (s.len == 0) return true;
    for (s) |c| if (!isWrapSpace(c)) return false;
    return true;
}

// CPython textwrap breaks "local-module" after the hyphen, and argparse collapses ASCII whitespace before wrapping.
fn collapseSpaces(a: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var pending = false;
    while (i < text.len) {
        if (isWrapSpace(text[i])) {
            pending = out.items.len > 0;
            while (i < text.len and isWrapSpace(text[i])) i += 1;
            continue;
        }
        if (pending) try out.append(a, ' ');
        pending = false;
        try out.append(a, text[i]);
        i += 1;
    }
    return out.items;
}

fn emDashEnd(s: []const u8, i: usize) ?usize {
    if (i == 0 or !isEmPunct(s[i - 1])) return null;
    if (i + 1 >= s.len or s[i] != '-' or s[i + 1] != '-') return null;
    var j = i;
    while (j < s.len and s[j] == '-') j += 1;
    if (j < s.len and isWrapWord(s[j])) return j;
    return null;
}

fn hyphenBreak(s: []const u8, end: usize) bool {
    if (end == 0 or s[end - 1] != '-') return false;
    const h = end - 1;
    const two = h >= 2 and isWrapLetter(s[h - 2]) and isWrapLetter(s[h - 1]);
    const alt = h >= 3 and isWrapLetter(s[h - 3]) and s[h - 2] == '-' and isWrapLetter(s[h - 1]);
    if (!two and !alt) return false;
    if (h + 1 >= s.len or !isWrapLetter(s[h + 1])) return false;
    if (h + 2 < s.len and s[h + 2] == '-') return h + 3 < s.len and isWrapLetter(s[h + 3]);
    return h + 2 < s.len and isWrapLetter(s[h + 2]);
}

fn splitWrap(a: Allocator, text: []const u8) ![]const []const u8 {
    var chunks: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (isWrapSpace(text[i])) {
            var j = i + 1;
            while (j < text.len and isWrapSpace(text[j])) j += 1;
            try chunks.append(a, text[i..j]);
            i = j;
            continue;
        }
        if (emDashEnd(text, i)) |end| {
            try chunks.append(a, text[i..end]);
            i = end;
            continue;
        }
        var j = i + 1;
        while (j <= text.len) {
            if (hyphenBreak(text, j)) break;
            if (j == text.len or isWrapSpace(text[j])) break;
            if (emDashEnd(text, j) != null) break;
            j += 1;
        }
        try chunks.append(a, text[i..j]);
        i = j;
    }
    return chunks.items;
}

fn wrapText(a: Allocator, text: []const u8, width: i64) ![]const []const u8 {
    if (width < 1) return &.{};
    const normalized = try collapseSpaces(a, text);
    if (normalized.len == 0) return &.{};
    var chunks: std.ArrayList([]const u8) = .empty;
    try chunks.appendSlice(a, try splitWrap(a, normalized));
    std.mem.reverse([]const u8, chunks.items);
    const limit: usize = @intCast(width);
    var lines: std.ArrayList([]const u8) = .empty;
    while (chunks.items.len > 0) {
        var cur: std.ArrayList([]const u8) = .empty;
        var cur_len: usize = 0;
        if (chunkIsSpace(chunks.items[chunks.items.len - 1]) and lines.items.len > 0) {
            _ = chunks.pop();
            if (chunks.items.len == 0) break;
        }
        while (chunks.items.len > 0) {
            const piece = chunks.items[chunks.items.len - 1];
            if (cur_len + piece.len <= limit) {
                try cur.append(a, piece);
                cur_len += piece.len;
                _ = chunks.pop();
            } else break;
        }
        if (chunks.items.len > 0 and chunks.items[chunks.items.len - 1].len > limit) {
            const space_left: usize = if (limit < 1) 1 else limit - cur_len;
            const chunk = chunks.items[chunks.items.len - 1];
            var end: usize = space_left;
            if (chunk.len > space_left) {
                if (std.mem.lastIndexOfScalar(u8, chunk[0..space_left], '-')) |hyphen| {
                    if (hyphen > 0) {
                        var plain = false;
                        for (chunk[0..hyphen]) |c| if (c != '-') {
                            plain = true;
                        };
                        if (plain) end = hyphen + 1;
                    }
                }
            }
            try cur.append(a, chunk[0..end]);
            if (end == chunk.len) {
                _ = chunks.pop();
            } else {
                chunks.items[chunks.items.len - 1] = chunk[end..];
            }
        }
        if (cur.items.len > 0 and chunkIsSpace(cur.items[cur.items.len - 1])) _ = cur.pop();
        if (cur.items.len > 0) try lines.append(a, try std.mem.concat(a, u8, cur.items));
    }
    return lines.items;
}

fn formatHelp(f: Formatter) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(f.a, try formatUsage(f));
    try out.appendSlice(f.a, "\n\n");
    const desc_width = @max(f.width, 11);
    try out.appendSlice(f.a, try std.mem.join(f.a, "\n", try wrapText(f.a, description, desc_width)));
    try out.appendSlice(f.a, "\n\noptions:\n");
    const headers = [_][]const u8{ "-h, --help", "--repo REPO", "--prefix PREFIX", "--mountinfo MOUNTINFO" };
    const helps = [_][]const u8{
        "show this help message and exit",
        "EESSI repository (default: EESSI_CVMFS_REPO or /cvmfs/software.eessi.io)",
        "local installation prefix (default: the prefix selected by the environment)",
        "mount table to read (default: /proc/self/mountinfo)",
    };
    const action_max: i64 = 2 + "--mountinfo MOUNTINFO".len;
    const help_position = @min(action_max + 2, f.max_help_position);
    const help_width = @max(f.width - help_position, 11);
    const action_width = help_position - 2 - 2;
    for (headers, helps) |header, help| {
        const lines = try wrapText(f.a, help, help_width);
        try out.appendSlice(f.a, "  ");
        try out.appendSlice(f.a, header);
        if (@as(i64, @intCast(header.len)) <= action_width) {
            try out.appendSlice(f.a, try spaces(f.a, action_width - @as(i64, @intCast(header.len)) + 2));
        } else {
            try out.append(f.a, '\n');
            try out.appendSlice(f.a, try spaces(f.a, help_position));
        }
        try out.appendSlice(f.a, lines[0]);
        try out.append(f.a, '\n');
        for (lines[1..]) |line| {
            try out.appendSlice(f.a, try spaces(f.a, help_position));
            try out.appendSlice(f.a, line);
            try out.append(f.a, '\n');
        }
    }
    return out.items;
}

fn formatter(a: Allocator, env: *const Env, prog: []const u8) Formatter {
    const width = terminalColumns(env) - 2;
    return .{
        .a = a,
        .prog = prog,
        .width = width,
        .max_help_position = @min(24, @max(width - 20, 4)),
    };
}

fn evaluate(a: Allocator, env: *const Env, prog: []const u8, args: []const []const u8, outcome: *Outcome) !void {
    try evaluateRaw(a, env, prog, args, outcome);
    const text = try stderrText(a, outcome.stderr.items);
    outcome.stderr.clearRetainingCapacity();
    try outcome.stderr.appendSlice(a, text);
}

fn evaluateRaw(a: Allocator, env: *const Env, prog: []const u8, args: []const []const u8, outcome: *Outcome) !void {
    const parsed = try parseArgs(a, args);
    const f = formatter(a, env, prog);
    if (parsed.help) {
        try outcome.stdout.appendSlice(a, try formatHelp(f));
        outcome.status = 0;
        return;
    }
    if (parsed.error_text) |msg| {
        try say(a, &outcome.stderr, "{s}", .{try formatUsage(f)});
        try say(a, &outcome.stderr, "{s}: error: {s}", .{ prog, msg });
        outcome.status = 2;
        return;
    }
    const repo = parsed.repo orelse (nonEmpty(env.get("EESSI_CVMFS_REPO")) orelse default_repo);
    const prefix = parsed.prefix orelse defaultPrefix(env);
    const mountinfo_path = parsed.mountinfo orelse default_mountinfo;
    if (repo.len == 0) {
        try say(a, &outcome.stderr, "FAIL --repo must not be empty", .{});
        outcome.status = 2;
        return;
    }
    if (prefix) |p| if (p.len == 0) {
        try say(a, &outcome.stderr, "FAIL --prefix must not be empty", .{});
        outcome.status = 2;
        return;
    };
    const mountinfo = switch (try readMountinfo(a, mountinfo_path)) {
        .text => |t| t,
        .failure => |why| {
            try say(a, &outcome.stderr, "FAIL cannot read {s}: {s}", .{ mountinfo_path, why });
            outcome.status = 1;
            return;
        },
    };
    const failed = try check(a, &outcome.stdout, repo, prefix, env.get("MODULEPATH") orelse "", mountinfo);
    outcome.status = if (failed) 1 else 0;
}

const Fixture = struct {
    a: Allocator,
    root: []const u8,
    repo: []const u8,
    local: []const u8,
    upstream_modules: []const u8,
    local_modules: []const u8,
    mountinfo: []const u8,
    env: Env,

    fn init(a: Allocator) !Fixture {
        var stamp: [8]u8 = undefined;
        const got = linux.getrandom(&stamp, stamp.len, 0);
        if (linux.errno(got) != .SUCCESS) return error.Random;
        const root = try std.fmt.allocPrint(a, "/tmp/eb-local-readiness-{d}-{x}", .{ linux.getpid(), std.mem.readInt(u64, &stamp, .little) });
        try makeDirs(a, root);
        const real = try realPath(a, root);
        const repo = try joinPath(a, real, "eessi");
        const local = try joinPath(a, real, "local");
        const upstream_modules = try joinPath(a, repo, "init/modules");
        const local_modules = try joinPath(a, local, "versions/2026.06/modules/all");
        try makeDirs(a, upstream_modules);
        try makeDirs(a, local_modules);
        return .{
            .a = a,
            .root = real,
            .repo = repo,
            .local = local,
            .upstream_modules = upstream_modules,
            .local_modules = local_modules,
            .mountinfo = try joinPath(a, real, "mountinfo"),
            .env = .init(a),
        };
    }

    fn deinit(f: *Fixture) void {
        std.Io.Dir.cwd().deleteTree(std.testing.io, f.root) catch {};
    }

    fn write(f: *Fixture, path: []const u8, bytes: []const u8) !void {
        const z = try zpath(f.a, path);
        const rc = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
        if (linux.errno(rc) != .SUCCESS) return error.Open;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        writeAll(fd, bytes);
    }

    fn table(f: *Fixture, target: []const u8, fstype: []const u8, source: []const u8) !void {
        try f.write(f.mountinfo, try std.fmt.allocPrint(f.a, "81 1 0:81 / {s} rw,relatime - {s} {s} rw\n", .{ target, fstype, source }));
    }

    fn probe(f: *Fixture, modulepath: []const u8, args: []const []const u8) !Outcome {
        try f.env.put("MODULEPATH", modulepath);
        var outcome: Outcome = .{};
        try evaluate(f.a, &f.env, "eb-local-readiness", args, &outcome);
        return outcome;
    }

    fn standard(f: *Fixture, modulepath: []const u8) !Outcome {
        return f.probe(modulepath, &.{ "--repo", f.repo, "--prefix", f.local, "--mountinfo", f.mountinfo });
    }

    fn ordered(f: *Fixture) ![]const u8 {
        return std.fmt.allocPrint(f.a, "{s}:{s}", .{ f.local_modules, f.upstream_modules });
    }
};

fn makeDirs(a: Allocator, path: []const u8) !void {
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i < path.len and path[i] != '/') continue;
        const z = try zpath(a, path[0..i]);
        const rc = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o755);
        switch (linux.errno(rc)) {
            .SUCCESS, .EXIST => {},
            else => return error.Mkdir,
        }
    }
}

fn expectContains(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("missing {s} in {s}\n", .{ needle, hay });
        return error.TestExpectedContains;
    }
}

test "a ready client and local modules first exit 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.table(f.repo, "cvmfs", "source");
    const o = try f.standard(try f.ordered());
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "ok   EESSI repository {s} is mounted with cvmfs\nok   local modules precede EESSI on MODULEPATH\n", .{f.repo}), o.stdout.items);
    try std.testing.expectEqualStrings("", o.stderr.items);
}

test "upstream modules first is a failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.table(f.repo, "cvmfs", "source");
    const o = try f.standard(try std.fmt.allocPrint(f.a, "{s}:{s}", .{ f.upstream_modules, f.local_modules }));
    try std.testing.expectEqual(@as(u8, 1), o.status);
    try expectContains(o.stdout.items, "FAIL EESSI precedes local modules on MODULEPATH; an upstream module can hide the local install\n");
}

test "a site bind mount is a warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.table(f.repo, "ext4", "source");
    const o = try f.standard(try f.ordered());
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try expectContains(o.stdout.items, try std.fmt.allocPrint(f.a, "warn EESSI repository {s} is on ext4, not cvmfs; check the EESSI client or site bind mount\n", .{f.repo}));
}

test "an empty prefix or repo is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.table(f.repo, "cvmfs", "source");
    for ([_][]const u8{ "--prefix", "--repo" }) |flag| {
        const o = try f.probe(f.upstream_modules, &.{ "--repo", f.repo, "--mountinfo", f.mountinfo, flag, "" });
        try std.testing.expectEqual(@as(u8, 2), o.status);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "FAIL {s} must not be empty\n", .{flag}), o.stderr.items);
        try std.testing.expectEqualStrings("", o.stdout.items);
    }
}

test "a stacked cvmfs mount over autofs at the same path wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.write(f.mountinfo, try std.fmt.allocPrint(f.a, "80 1 0:80 / {s} rw,relatime - autofs systemd-1 rw\n81 80 0:81 / {s} rw,relatime - cvmfs cvmfs2 rw\n", .{ f.repo, f.repo }));
    const o = try f.standard(try f.ordered());
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try expectContains(o.stdout.items, "mounted with cvmfs");
    try std.testing.expect(std.mem.indexOf(u8, o.stdout.items, "autofs") == null);
}

test "a symlinked prefix and repo match the real MODULEPATH" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    const sym_local = try joinPath(f.a, f.root, "local-link");
    const sym_repo = try joinPath(f.a, f.root, "eessi-link");
    try link(f.a, f.local, sym_local);
    try link(f.a, f.repo, sym_repo);
    try f.table(f.repo, "cvmfs", "source");
    const o = try f.probe(try f.ordered(), &.{ "--repo", sym_repo, "--prefix", sym_local, "--mountinfo", f.mountinfo });
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try expectContains(o.stdout.items, try std.fmt.allocPrint(f.a, "ok   EESSI repository {s} is mounted with cvmfs", .{sym_repo}));
    try expectContains(o.stdout.items, "ok   local modules precede EESSI");
}

test "a relative path climbs the same number of parents as CPython" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    const cwd = try currentDir(f.a);
    defer {
        const back = zpath(f.a, cwd) catch unreachable;
        _ = linux.chdir(back.ptr);
    }
    const deep = try joinPath(f.a, f.root, "a/b/c/d");
    const rel_repo = try joinPath(f.a, f.root, "a/b/eessi");
    try makeDirs(f.a, deep);
    try makeDirs(f.a, try joinPath(f.a, rel_repo, "init/modules"));
    const into = try zpath(f.a, deep);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chdir(into.ptr)));
    const rels = [_][]const u8{ "../../x", "foo/../../..", "a/../../b/../../../c" };
    for (rels) |rel| {
        try std.testing.expectEqualStrings(try normPath(f.a, try pathJoin(f.a, &.{ deep, rel })), try realPath(f.a, rel));
    }
    try link(f.a, "../../x", try joinPath(f.a, deep, "link"));
    try std.testing.expectEqualStrings(try normPath(f.a, try pathJoin(f.a, &.{ deep, "../../x" })), try realPath(f.a, "link"));
    try f.table(rel_repo, "cvmfs", "cvmfs2");
    const modulepath = try std.fmt.allocPrint(f.a, "{s}:{s}", .{ f.local_modules, "../../eessi/init/modules" });
    const o = try f.probe(modulepath, &.{ "--repo", "../../eessi", "--prefix", f.local, "--mountinfo", f.mountinfo });
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "ok   EESSI repository ../../eessi is mounted with cvmfs\nok   local modules precede EESSI on MODULEPATH\n", .{}), o.stdout.items);
}

test "realpath agrees with the CPython cases for this tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixture.init(a);
    defer f.deinit();
    const dest = try joinPath(a, f.root, "dest");
    const target = try joinPath(a, f.root, "target");
    const loop = try joinPath(a, f.root, "loopL");
    const self_loop = try joinPath(a, f.root, "self");
    const rel = try joinPath(a, f.root, "rel");
    const broken = try joinPath(a, f.root, "broken");
    const file = try joinPath(a, f.root, "file");
    const filelink = try joinPath(a, f.root, "filelink");
    const aa = try joinPath(a, f.root, "A");
    const bb = try joinPath(a, f.root, "B");
    const chain = try joinPath(a, f.root, "chain");
    const mid = try joinPath(a, f.root, "mid");
    try makeDirs(a, dest);
    try link(a, dest, target);
    try link(a, "loopL/../target", loop);
    try link(a, "self", self_loop);
    try link(a, "../dest", rel);
    try link(a, "missing", broken);
    try f.write(file, "x");
    try link(a, file, filelink);
    try link(a, bb, aa);
    try link(a, aa, bb);
    try link(a, mid, chain);
    try link(a, dest, mid);
    const cases = [_]struct { p: []const u8, want: []const u8 }{
        .{ .p = loop, .want = target },
        .{ .p = target, .want = dest },
        .{ .p = self_loop, .want = self_loop },
        .{ .p = rel, .want = try joinPath(a, pathSplit(f.root).head, "dest") },
        .{ .p = broken, .want = try joinPath(a, f.root, "missing") },
        .{ .p = try joinPath(a, filelink, "extra"), .want = try joinPath(a, file, "extra") },
        .{ .p = try joinPath(a, f.root, "no/../dest"), .want = dest },
        .{ .p = try pathJoin(a, &.{ f.root, "dest", ".", "x", "..", "y" }), .want = try joinPath(a, dest, "y") },
        .{ .p = chain, .want = dest },
        .{ .p = try joinPath(a, self_loop, "extra"), .want = try joinPath(a, self_loop, "extra") },
        .{ .p = aa, .want = aa },
        .{ .p = try joinPath(a, f.repo, "init/../init/modules"), .want = f.upstream_modules },
        .{ .p = "", .want = try realPath(a, ".") },
    };
    for (cases) |c| {
        const got = try realPath(a, c.p);
        if (!std.mem.eql(u8, got, c.want)) {
            std.debug.print("realpath {s}\n got {s}\n want {s}\n", .{ c.p, got, c.want });
            return error.TestExpectedEqual;
        }
    }
}

test "a working directory past 4096 bytes still resolves a relative repository" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    var piece_buf: [200]u8 = undefined;
    @memset(&piece_buf, 'd');
    const piece = piece_buf[0..];
    const cwd = try currentDir(f.a);
    defer {
        const back = zpath(f.a, cwd) catch unreachable;
        _ = linux.chdir(back.ptr);
    }
    const root_z = try zpath(f.a, f.root);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chdir(root_z.ptr)));
    var dir = f.root;
    while (dir.len < 4200) {
        const name = try zpath(f.a, piece);
        const rc = linux.mkdirat(linux.AT.FDCWD, name.ptr, 0o755);
        try std.testing.expect(linux.errno(rc) == .SUCCESS or linux.errno(rc) == .EXIST);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chdir(name.ptr)));
        dir = try joinPath(f.a, dir, piece);
    }
    const repo = try joinPath(f.a, dir, "eessi");
    try makeDirs(f.a, "eessi/init/modules");
    try std.testing.expect(dir.len > 4096);
    try std.testing.expectEqualStrings(repo, try realPath(f.a, "eessi"));
    try f.table(repo, "cvmfs", "cvmfs2");
    const o = try f.probe("", &.{ "--repo", "eessi", "--prefix", f.local, "--mountinfo", f.mountinfo });
    try expectContains(o.stdout.items, "ok   EESSI repository eessi is mounted with cvmfs\n");
}

fn writeProc(path: []const u8, bytes: []const u8) bool {
    var zbuf: [96:0]u8 = undefined;
    if (path.len >= zbuf.len) return false;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    const fd_rc = linux.openat(linux.AT.FDCWD, &zbuf, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return false;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var rest = bytes;
    while (rest.len > 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return false;
                rest = rest[n..];
            },
            .INTR => continue,
            else => return false,
        }
    }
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

fn putByte(fd: i32, byte: u8) void {
    var buf = [1]u8{byte};
    while (true) {
        const n = linux.write(fd, &buf, 1);
        switch (linux.errno(n)) {
            .SUCCESS => return,
            .INTR => continue,
            else => return,
        }
    }
}

fn countFds() ?usize {
    const fd = openDir(linux.AT.FDCWD, "/proc/self/fd") orelse return null;
    defer _ = linux.close(fd);
    var buf: [8192]u8 align(8) = undefined;
    var count: usize = 0;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        const err = linux.errno(n);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return null;
        if (n == 0) return count;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            if (ent.reclen == 0) return null;
            const name = direntName(&buf, off);
            off += ent.reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            count += 1;
        }
    }
}

fn mkdirRel(name: [*:0]const u8) bool {
    const err = linux.errno(linux.mkdirat(linux.AT.FDCWD, name, 0o755));
    return err == .SUCCESS or err == .EXIST;
}

/// The child builds a working directory past one page through `entry` and requires `currentDir` to report `top`.
fn longThrough(a: Allocator, root: []const u8, entry: [*:0]const u8, top: []const u8) u8 {
    const root_z = zpath(a, root) catch return 1;
    if (linux.errno(linux.chdir(root_z.ptr)) != .SUCCESS) return 1;
    if (linux.errno(linux.chdir(entry)) != .SUCCESS) return 1;
    var piece: [180:0]u8 = undefined;
    @memset(piece[0..180], 'd');
    piece[180] = 0;
    var expect = joinPath(a, root, top) catch return 1;
    var n: usize = 0;
    while (expect.len < 4200 and n < 40) : (n += 1) {
        if (!mkdirRel(&piece)) return 1;
        if (linux.errno(linux.chdir(&piece)) != .SUCCESS) return 1;
        expect = joinPath(a, expect, piece[0..180]) catch return 1;
    }
    if (expect.len <= 4096) return 1;
    const dot = openDir(linux.AT.FDCWD, ".") orelse return 1;
    const before = statFd(dot) orelse return 1;
    _ = linux.close(dot);
    const fds = countFds() orelse return 1;
    const got = currentDir(a) catch return 1;
    if (!std.mem.eql(u8, got, expect)) return 1;
    const dot_after = openDir(linux.AT.FDCWD, ".") orelse return 1;
    const after = statFd(dot_after) orelse return 1;
    _ = linux.close(dot_after);
    if (!sameFile(before, after)) return 1;
    const fds_after = countFds() orelse return 1;
    if (fds != fds_after) return 1;
    return 0;
}

/// Returns whether `first` comes before `second` in the getdents order of the working directory.
fn listedBefore(first: []const u8, second: []const u8) ?bool {
    const fd = openDir(linux.AT.FDCWD, ".") orelse return null;
    defer _ = linux.close(fd);
    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        const err = linux.errno(n);
        if (err == .INTR) continue;
        if (err != .SUCCESS or n == 0) return null;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            if (ent.reclen == 0) return null;
            const name = direntName(&buf, off);
            off += ent.reclen;
            if (std.mem.eql(u8, name, first)) return true;
            if (std.mem.eql(u8, name, second)) return false;
        }
    }
}

fn indexedBindChild(root: []const u8, ready_w: i32, go_r: i32) u8 {
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return 2;
    putByte(ready_w, 'u');
    if (pipeByte(go_r) != 'g') return 2;
    if (linux.errno(linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS) return 2;
    var arena_impl: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = arena_impl.allocator();
    const root_z = zpath(a, root) catch return 1;
    if (linux.errno(linux.chdir(root_z.ptr)) != .SUCCESS) return 1;
    if (!mkdirRel("aaa") or !mkdirRel("shared") or !mkdirRel("elsewhere") or !mkdirRel("only")) return 1;
    if (linux.errno(linux.chdir("elsewhere")) != .SUCCESS) return 1;
    if (!mkdirRel("src")) return 1;
    if (linux.errno(linux.chdir(root_z.ptr)) != .SUCCESS) return 1;
    // getdents order depends on the filesystem, and the bind mount must come before the indexed entry.
    const aaa_first = listedBefore("aaa", "shared") orelse return 1;
    const mount_at: [:0]const u8 = if (aaa_first) "aaa" else "shared";
    const indexed: [:0]const u8 = if (aaa_first) "shared" else "aaa";
    if (linux.errno(linux.mount(indexed.ptr, mount_at.ptr, null, linux.MS.BIND, 0)) != .SUCCESS) return 2;
    if (linux.errno(linux.mount("elsewhere/src", "only", null, linux.MS.BIND, 0)) != .SUCCESS) return 2;
    // CPython 3.12 os.getcwd names the indexed entry, not the earlier bind mount.
    if (longThrough(a, root, mount_at.ptr, indexed) != 0) return 1;
    // CPython 3.12 os.getcwd names only when the source is not an entry of this parent.
    if (longThrough(a, root, "only", "only") != 0) return 1;
    // A parent on another device names the first matching entry, as glibc getcwd does.
    return crossDeviceAgrees(a, root);
}

const CrossSlot = struct {
    text: [4:0]u8,
    ino: u64,
};

fn crossDeviceAgrees(a: Allocator, root: []const u8) u8 {
    const root_z = zpath(a, root) catch return 1;
    if (linux.errno(linux.chdir(root_z.ptr)) != .SUCCESS) return 1;
    if (!mkdirRel("pfs") or !mkdirRel("sfs")) return 1;
    // A user namespace that cannot mount tmpfs has no fresh inode space to collide.
    if (linux.errno(linux.mount("tmpfs", "pfs", "tmpfs", 0, 0)) != .SUCCESS) return 2;
    if (linux.errno(linux.mount("tmpfs", "sfs", "tmpfs", 0, 0)) != .SUCCESS) return 1;
    if (linux.errno(linux.chdir("sfs")) != .SUCCESS) return 1;
    var src_name: [48][3:0]u8 = undefined;
    var src_ino: [48]u64 = undefined;
    var nsrc: usize = 0;
    while (nsrc < src_name.len) : (nsrc += 1) {
        var text: [3:0]u8 = [_:0]u8{ 's', '0', '0' };
        text[1] = '0' + @as(u8, @intCast(nsrc / 10));
        text[2] = '0' + @as(u8, @intCast(nsrc % 10));
        if (!mkdirRel(&text)) return 1;
        const fd = openDir(linux.AT.FDCWD, &text) orelse return 1;
        const st = statFd(fd) orelse {
            _ = linux.close(fd);
            return 1;
        };
        _ = linux.close(fd);
        src_name[nsrc] = text;
        src_ino[nsrc] = st.ino;
    }
    if (linux.errno(linux.chdir(root_z.ptr)) != .SUCCESS) return 1;
    if (linux.errno(linux.chdir("pfs")) != .SUCCESS) return 1;
    var made: usize = 0;
    while (made < 180) : (made += 1) {
        var text: [4:0]u8 = [_:0]u8{ 'c', '0', '0', '0' };
        text[1] = '0' + @as(u8, @intCast(made / 100));
        text[2] = '0' + @as(u8, @intCast((made / 10) % 10));
        text[3] = '0' + @as(u8, @intCast(made % 10));
        if (!mkdirRel(&text)) return 1;
    }
    var order: [180]CrossSlot = undefined;
    var seen: usize = 0;
    const dir = openDir(linux.AT.FDCWD, ".") orelse return 1;
    var buf: [8192]u8 align(8) = undefined;
    scan: while (seen < order.len) {
        const n = linux.getdents64(dir, &buf, buf.len);
        const err = linux.errno(n);
        if (err == .INTR) continue;
        if (err != .SUCCESS or n == 0) break :scan;
        var off: usize = 0;
        while (off < n and seen < order.len) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            if (ent.reclen == 0) {
                _ = linux.close(dir);
                return 1;
            }
            const name = direntName(&buf, off);
            const ino = ent.ino;
            off += ent.reclen;
            if (name.len != 4 or name[0] != 'c') continue;
            var text: [4:0]u8 = [_:0]u8{ 0, 0, 0, 0 };
            @memcpy(text[0..4], name[0..4]);
            order[seen] = .{ .text = text, .ino = ino };
            seen += 1;
        }
    }
    _ = linux.close(dir);
    if (linux.errno(linux.chdir(root_z.ptr)) != .SUCCESS) return 1;
    var chosen: ?usize = null;
    var earlier: ?usize = null;
    var later: ?usize = null;
    for (src_ino, 0..) |ino, si| {
        var pred: ?usize = null;
        var hit: ?usize = null;
        for (order[0..seen], 0..) |ent, idx| {
            if (ent.ino == ino) {
                hit = idx;
                break;
            }
            pred = idx;
        }
        if (pred != null and hit != null) {
            chosen = si;
            earlier = pred;
            later = hit;
            break;
        }
    }
    const si = chosen orelse return 1;
    const ei = earlier orelse return 1;
    const li = later orelse return 1;
    var spec: [7:0]u8 = .{ 's', 'f', 's', '/', 0, 0, 0 };
    @memcpy(spec[4..7], src_name[si][0..3]);
    var early_at: [8:0]u8 = .{ 'p', 'f', 's', '/', 0, 0, 0, 0 };
    var late_at: [8:0]u8 = .{ 'p', 'f', 's', '/', 0, 0, 0, 0 };
    @memcpy(early_at[4..8], order[ei].text[0..4]);
    @memcpy(late_at[4..8], order[li].text[0..4]);
    if (linux.errno(linux.mount(&spec, &early_at, null, linux.MS.BIND, 0)) != .SUCCESS) return 1;
    if (linux.errno(linux.mount(&spec, &late_at, null, linux.MS.BIND, 0)) != .SUCCESS) return 1;
    const parent = joinPath(a, root, "pfs") catch return 1;
    // The later entry keeps the covered index of the source, and glibc getcwd still takes the earlier entry.
    if (longThrough(a, parent, &order[li].text, order[ei].text[0..4]) != 0) return 4;
    return 0;
}

test "a long working directory names the indexed entry across a bind mount" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    var root_buf: [512]u8 = undefined;
    if (f.root.len >= root_buf.len) return error.TestUnexpectedResult;
    @memcpy(root_buf[0..f.root.len], f.root);
    const root = root_buf[0..f.root.len];

    var ready: [2]i32 = undefined;
    var go: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })));
    const rc = linux.fork();
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    if (rc == 0) {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        linux.exit_group(indexedBindChild(root, ready[1], go[0]));
    }
    _ = linux.close(ready[1]);
    _ = linux.close(go[0]);
    defer {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
    }
    const pid: linux.pid_t = @intCast(rc);
    if (pipeByte(ready[0]) != 'u') {
        var status: i32 = 0;
        _ = linux.waitpid(pid, &status, 0);
        const st: u32 = @bitCast(status);
        if (linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 2) return error.SkipZigTest;
        return error.TestUnexpectedResult;
    }
    var pbuf: [64]u8 = undefined;
    var text: [64]u8 = undefined;
    const setgroups = std.fmt.bufPrint(&pbuf, "/proc/{d}/setgroups", .{pid}) catch return error.TestUnexpectedResult;
    var mapped = writeProc(setgroups, "deny\n");
    if (mapped) {
        const uid_text = std.fmt.bufPrint(&text, "0 {d} 1\n", .{linux.getuid()}) catch return error.TestUnexpectedResult;
        const uid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/uid_map", .{pid}) catch return error.TestUnexpectedResult;
        mapped = writeProc(uid_map, uid_text);
    }
    if (mapped) {
        const gid_text = std.fmt.bufPrint(&text, "0 {d} 1\n", .{linux.getgid()}) catch return error.TestUnexpectedResult;
        const gid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/gid_map", .{pid}) catch return error.TestUnexpectedResult;
        mapped = writeProc(gid_map, gid_text);
    }
    putByte(go[1], if (mapped) 'g' else 'x');
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
    if (!mapped) return error.TestUnexpectedResult;
    const st: u32 = @bitCast(status);
    if (!linux.W.IFEXITED(st)) return error.TestUnexpectedResult;
    if (linux.W.EXITSTATUS(st) == 2) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(st));
}

test "a symlink loop leaves the remainder unresolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    const dest = try joinPath(f.a, f.root, "dest");
    const target = try joinPath(f.a, f.root, "target");
    const loop = try joinPath(f.a, f.root, "loopL");
    try makeDirs(f.a, dest);
    try link(f.a, dest, target);
    try link(f.a, "loopL/../target", loop);
    try std.testing.expectEqualStrings(target, try realPath(f.a, loop));
    try std.testing.expectEqualStrings(dest, try realPath(f.a, target));
    try f.table(f.repo, "cvmfs", "cvmfs2");
    const modulepath = try std.fmt.allocPrint(f.a, "{s}:{s}", .{ loop, f.upstream_modules });
    const o = try f.probe(modulepath, &.{ "--repo", f.repo, "--prefix", f.local, "--mountinfo", f.mountinfo });
    try std.testing.expectEqual(@as(u8, 1), o.status);
    try expectContains(o.stdout.items, try std.fmt.allocPrint(f.a, "FAIL no module directory under {s} is on MODULEPATH\n", .{f.local}));
}

test "a two-slash realpath uses CPython commonpath" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    const self = try joinPath(f.a, f.root, "self");
    try link(f.a, "self", self);
    const extra = try std.fmt.allocPrint(f.a, "{s}///extra", .{self});
    const child = try std.fmt.allocPrint(f.a, "{s}///extra/child", .{self});
    const only = try std.fmt.allocPrint(f.a, "{s}///", .{self});
    try std.testing.expectEqualStrings("//extra", try realPath(f.a, extra));
    try std.testing.expectEqualStrings("//extra/child", try realPath(f.a, child));
    try std.testing.expectEqualStrings("//", try realPath(f.a, only));
    try std.testing.expect(!try under(f.a, child, extra));
    try std.testing.expect(!try under(f.a, extra, extra));
    try std.testing.expect(!try under(f.a, only, only));
    try std.testing.expect(try under(f.a, child, "/extra"));
    try std.testing.expect(covers("/a/b", "/a"));
    try std.testing.expect(!covers("/ab", "/a"));
    try std.testing.expect(covers("//extra/child", "/extra"));
    try std.testing.expect(!covers("//extra/child", "//extra"));
    try std.testing.expect(!covers("//extra", "//extra"));
    try std.testing.expect(covers("//extra", "/extra"));
    try std.testing.expect(covers("/extra/child", "/extra"));
    try std.testing.expect(covers("/extra", "/extra"));
    try std.testing.expect(!covers("/extra/child", "//extra"));
    try std.testing.expect(!covers("//", "//"));
    try std.testing.expect(covers("/", "/"));
    try std.testing.expect(covers("//", "/"));
    try std.testing.expect(!covers("/", "//"));
    try std.testing.expect(covers("rel/child", "rel"));
    try std.testing.expect(!covers("rel/child", "rel/"));
    try std.testing.expect(!covers("/extra", "extra"));
    try std.testing.expect(!covers("extra", "/extra"));
    try std.testing.expect(try under(f.a, f.upstream_modules, f.repo));
    try f.table(f.repo, "cvmfs", "cvmfs2");
    const missed = try f.probe(child, &.{ "--repo", f.repo, "--prefix", extra, "--mountinfo", f.mountinfo });
    try std.testing.expectEqual(@as(u8, 1), missed.status);
    try expectContains(missed.stdout.items, "FAIL no module directory under");
    const hit = try f.probe(child, &.{ "--repo", f.repo, "--prefix", "/extra", "--mountinfo", f.mountinfo });
    try std.testing.expectEqual(@as(u8, 0), hit.status);
    try expectContains(hit.stdout.items, "warn no module directory under");
}

test "a mount path that decodes to a NUL byte stays unresolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.write(f.mountinfo, "81 1 0:81 / /mnt/a\\000b rw - cvmfs cvmfs2 rw\n");
    const o = try f.standard(try f.ordered());
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try expectContains(o.stdout.items, "has no mount-table entry");
    try std.testing.expectEqualStrings("", o.stderr.items);
}

test "a shorter real mount covers an earlier longer symlink mount" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    const alias = try joinPath(f.a, f.root, "longer-symlink-alias");
    try link(f.a, f.repo, alias);
    try f.write(f.mountinfo, try std.fmt.allocPrint(f.a, "80 1 0:80 / {s} rw,relatime - autofs systemd-1 rw\n81 80 0:81 / {s} rw,relatime - cvmfs cvmfs2 rw\n", .{ alias, f.repo }));
    const o = try f.standard(try f.ordered());
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try expectContains(o.stdout.items, "mounted with cvmfs");
    try std.testing.expect(std.mem.indexOf(u8, o.stdout.items, "autofs") == null);
}

test "an empty EESSI_CVMFS_REPO uses the default repository" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.write(f.mountinfo, "");
    try f.env.put("EESSI_CVMFS_REPO", "");
    try f.env.put("EB_LOCAL_PREFIX", "");
    const o = try f.probe("", &.{ "--mountinfo", f.mountinfo });
    try std.testing.expect(o.status != 2);
    try std.testing.expectEqualStrings("", o.stderr.items);
    try expectContains(o.stdout.items, default_repo);
    try expectContains(o.stdout.items, "info no local prefix is selected; pass --prefix or set EB_LOCAL_PREFIX\n");
}

test "a format character in a missing path is quoted like Python repr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    const path = try std.fmt.allocPrint(f.a, "{s}/\u{0600}", .{f.root});
    const o = try f.probe("", &.{ "--repo", f.repo, "--mountinfo", path });
    try std.testing.expectEqual(@as(u8, 1), o.status);
    const quoted = try std.fmt.allocPrint(f.a, "{s}/\\u0600", .{f.root});
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "FAIL cannot read {s}: [Errno 2] No such file or directory: '{s}'\n", .{ path, quoted }), o.stderr.items);
}

test "non-UTF-8 and FIFO mount tables fail cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    const bad = try joinPath(f.a, f.root, "bad-utf8-mountinfo");
    try f.write(bad, "22 1 0:21 / / rw - ext4 /dev/sda1 rw\n# \xff\n");
    const o = try f.probe("", &.{ "--repo", f.repo, "--mountinfo", bad });
    try std.testing.expectEqual(@as(u8, 1), o.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "FAIL cannot read {s}: 'utf-8' codec can't decode byte 0xff in position 39: invalid start byte\n", .{bad}), o.stderr.items);

    const fifo = try joinPath(f.a, f.root, "fifo-mountinfo");
    const z = try zpath(f.a, fifo);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, z.ptr, linux.S.IFIFO | 0o644, 0)));
    const p = try f.probe("", &.{ "--repo", f.repo, "--mountinfo", fifo });
    try std.testing.expectEqual(@as(u8, 1), p.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "FAIL cannot read {s}: not a regular file\n", .{fifo}), p.stderr.items);

    const missing = try joinPath(f.a, f.root, "absent");
    const m = try f.probe("", &.{ "--repo", f.repo, "--mountinfo", missing });
    try std.testing.expectEqual(@as(u8, 1), m.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "FAIL cannot read {s}: [Errno 2] No such file or directory: '{s}'\n", .{ missing, missing }), m.stderr.items);
}

test "fuse3 cvmfs2 and fuse.cvmfs mounts report cvmfs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    const cases = [_][2][]const u8{ .{ "fuse", "cvmfs2" }, .{ "fuse", "cvmfs2#software.eessi.io" }, .{ "fuse.cvmfs", "cvmfs2" }, .{ "fuse", "cvmfs#software.eessi.io" } };
    for (cases) |c| {
        try f.table(f.repo, c[0], c[1]);
        const o = try f.standard(try f.ordered());
        try std.testing.expectEqual(@as(u8, 0), o.status);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "ok   EESSI repository {s} is mounted with cvmfs\nok   local modules precede EESSI on MODULEPATH\n", .{f.repo}), o.stdout.items);
    }
}

test "a non-cvmfs fuse mount keeps the exact warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.table(f.repo, "fuse", "sshfs#host:/eessi");
    const o = try f.standard(try f.ordered());
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "warn EESSI repository {s} is on fuse, not cvmfs; check the EESSI client or site bind mount\nok   local modules precede EESSI on MODULEPATH\n", .{f.repo}), o.stdout.items);
}

test "a missing repository and a missing local module directory fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.table(f.repo, "cvmfs", "source");
    const gone = try joinPath(f.a, f.root, "gone");
    const o = try f.probe(f.upstream_modules, &.{ "--repo", gone, "--prefix", f.local, "--mountinfo", f.mountinfo });
    try std.testing.expectEqual(@as(u8, 1), o.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(f.a, "FAIL EESSI repository {s} is not a directory\nFAIL no module directory under {s} is on MODULEPATH\n", .{ gone, f.local }), o.stdout.items);
}

test "the environment selects the prefix in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.table(f.repo, "cvmfs", "source");
    try f.env.put("EESSI_USER_INSTALL", f.local);
    try f.env.put("EESSI_PROJECT_INSTALL", "");
    const o = try f.probe(try f.ordered(), &.{ "--repo", f.repo, "--mountinfo", f.mountinfo });
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try expectContains(o.stdout.items, "ok   local modules precede EESSI");
    try f.env.put("EB_LOCAL_PREFIX", try joinPath(f.a, f.root, "elsewhere"));
    const p = try f.probe(try f.ordered(), &.{ "--repo", f.repo, "--mountinfo", f.mountinfo });
    try std.testing.expectEqual(@as(u8, 1), p.status);
}

test "octal escapes in the mount table decode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/mnt/a b", try unescapeMount(a, "/mnt/a\\040b"));
    try std.testing.expectEqualStrings("\\", try unescapeMount(a, "\\134"));
    try std.testing.expectEqualStrings("\\\\", try unescapeMount(a, "\\\\134"));
    try std.testing.expectEqualStrings("\xc3\xbf", try unescapeMount(a, "\\377"));
    try std.testing.expectEqualStrings("\xc4\x80", try unescapeMount(a, "\\400"));
    try std.testing.expectEqualStrings("\\08", try unescapeMount(a, "\\08"));
    try std.testing.expectEqualStrings("\\04", try unescapeMount(a, "\\04"));
}

test "an invalid byte on standard error uses Python backslashreplace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    const o = try f.probe("", &.{"\x80"});
    try std.testing.expectEqual(@as(u8, 2), o.status);
    try expectContains(o.stderr.items, "unrecognized arguments: \\udc80\n");
}

test "the option parser keeps the argparse forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const joined = try parseArgs(a, &.{ "--repo=/r", "--pre", "/p", "--m=/m" });
    try std.testing.expectEqualStrings("/r", joined.repo.?);
    try std.testing.expectEqualStrings("/p", joined.prefix.?);
    try std.testing.expectEqualStrings("/m", joined.mountinfo.?);
    const negative = try parseArgs(a, &.{ "--repo", "-1" });
    try std.testing.expectEqualStrings("-1", negative.repo.?);
    const arabic = try parseArgs(a, &.{ "--repo", "-\u{661}" });
    try std.testing.expectEqualStrings("-\u{661}", arabic.repo.?);
    const fraction = try parseArgs(a, &.{ "--prefix", "-\u{ff11}.\u{1d7d1}" });
    try std.testing.expectEqualStrings("-\u{ff11}.\u{1d7d1}", fraction.prefix.?);
    const newline = try parseArgs(a, &.{ "--repo", "-1\n" });
    try std.testing.expectEqualStrings("-1\n", newline.repo.?);
    const superscript = try parseArgs(a, &.{ "--repo", "-\u{b2}" });
    try std.testing.expectEqualStrings("argument --repo: expected one argument", superscript.error_text.?);
    const missing = try parseArgs(a, &.{ "--repo", "--prefix", "/x" });
    try std.testing.expectEqualStrings("argument --repo: expected one argument", missing.error_text.?);
    const unknown = try parseArgs(a, &.{ "--bogus", "extra" });
    try std.testing.expectEqualStrings("unrecognized arguments: --bogus extra", unknown.error_text.?);
    const ambiguous = try parseArgs(a, &.{"--=x"});
    try std.testing.expectEqualStrings("ambiguous option: --=x could match --help, --repo, --prefix, --mountinfo", ambiguous.error_text.?);
    const ignored = try parseArgs(a, &.{"--help=1"});
    try std.testing.expectEqualStrings("argument -h/--help: ignored explicit argument '1'", ignored.error_text.?);
    try std.testing.expect((try parseArgs(a, &.{"-hx"})).help);
    try std.testing.expect((try parseArgs(a, &.{"--he"})).help);
}

test "a multibyte program name shares the usage line by character length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(arena.allocator());
    defer f.deinit();
    try f.env.put("COLUMNS", "60");
    const one = "é";
    var prog_buf: [60]u8 = undefined;
    for (0..30) |i| @memcpy(prog_buf[i * one.len ..][0..one.len], one);
    const prog = prog_buf[0..];
    var outcome: Outcome = .{};
    try evaluate(f.a, &f.env, prog, &.{"--help"}, &outcome);
    try std.testing.expectEqual(@as(u8, 0), outcome.status);
    const nl = std.mem.indexOfScalar(u8, outcome.stdout.items, '\n') orelse return error.TestExpectedEqual;
    const first = outcome.stdout.items[0..nl];
    try std.testing.expect(std.mem.indexOf(u8, first, "[-h]") != null);
}

test "help and usage errors use the 80-column layout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Env = .init(a);
    try env.put("COLUMNS", "80");
    var o: Outcome = .{};
    try evaluate(a, &env, "eb-local-readiness", &.{"--help"}, &o);
    try std.testing.expectEqual(@as(u8, 0), o.status);
    try std.testing.expectEqualStrings(
        \\usage: eb-local-readiness [-h] [--repo REPO] [--prefix PREFIX]
        \\                          [--mountinfo MOUNTINFO]
        \\
        \\Check the EESSI mount and local-module precedence
        \\
        \\options:
        \\  -h, --help            show this help message and exit
        \\  --repo REPO           EESSI repository (default: EESSI_CVMFS_REPO or
        \\                        /cvmfs/software.eessi.io)
        \\  --prefix PREFIX       local installation prefix (default: the prefix
        \\                        selected by the environment)
        \\  --mountinfo MOUNTINFO
        \\                        mount table to read (default: /proc/self/mountinfo)
        \\
    , o.stdout.items);
    var e: Outcome = .{};
    try evaluate(a, &env, "eb-local-readiness", &.{"--bogus"}, &e);
    try std.testing.expectEqual(@as(u8, 2), e.status);
    try std.testing.expectEqualStrings(
        \\usage: eb-local-readiness [-h] [--repo REPO] [--prefix PREFIX]
        \\                          [--mountinfo MOUNTINFO]
        \\eb-local-readiness: error: unrecognized arguments: --bogus
        \\
    , e.stderr.items);
    try env.put("COLUMNS", "20");
    var narrow: Outcome = .{};
    try evaluate(a, &env, "eb-local-readiness", &.{"--help"}, &narrow);
    try expectContains(narrow.stdout.items, "mount and local-\nmodule precedence\n");
    try env.put("COLUMNS", "30");
    var spaced: Outcome = .{};
    try evaluate(a, &env, "eb-local-readiness", &.{"--help"}, &spaced);
    try expectContains(spaced.stdout.items, "EESSI_CVMFS_REPO or \n");
}

test "COLUMNS follows Python int" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Env = .init(a);
    try std.testing.expectEqual(@as(?i64, 800), columnCount("8_00"));
    try std.testing.expectEqual(@as(?i64, 80), columnCount("\u{ff18}\u{660}"));
    try std.testing.expectEqual(@as(?i64, null), columnCount("8__0"));
    try std.testing.expectEqual(@as(?i64, null), columnCount("_80"));
    try std.testing.expectEqual(@as(?i64, null), columnCount("80_"));
    try std.testing.expectEqual(@as(?i64, 0), columnCount("-80"));
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64) / 4), columnCount("999999999999999999999"));
    try std.testing.expectEqualStrings("80", trimInt("\u{a0}80\u{3000}"));
    try env.put("COLUMNS", "80");
    var standard: Outcome = .{};
    try evaluate(a, &env, "eb-local-readiness", &.{"--help"}, &standard);
    try env.put("COLUMNS", "8_0");
    var separated: Outcome = .{};
    try evaluate(a, &env, "eb-local-readiness", &.{"--help"}, &separated);
    try std.testing.expectEqualStrings(standard.stdout.items, separated.stdout.items);
    try env.put("COLUMNS", "\u{ff18}\u{ff10}");
    var wide: Outcome = .{};
    try evaluate(a, &env, "eb-local-readiness", &.{"--help"}, &wide);
    try std.testing.expectEqualStrings(standard.stdout.items, wide.stdout.items);
    try env.put("COLUMNS", "999999999999999999999");
    var huge: Outcome = .{};
    try evaluate(a, &env, "eb-local readiness", &.{"--bogus"}, &huge);
    try std.testing.expectEqual(@as(u8, 2), huge.status);
    try std.testing.expectEqualStrings(
        \\usage: eb-local readiness [-h] [--repo REPO] [--prefix PREFIX] [--mountinfo MOUNTINFO]
        \\eb-local readiness: error: unrecognized arguments: --bogus
        \\
    , huge.stderr.items);
}

test "fuzz readiness input parsing never panics" {
    try std.testing.fuzz({}, struct {
        fn testOne(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [1024]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const bytes = buf[0..n];
            _ = try unescapeMount(a, bytes);
            if (utf8Fault(bytes)) |fault| _ = try utf8Error(a, bytes, fault);
            for (try splitLines(a, bytes)) |line| {
                if (try parseMountLine(a, line)) |entry| _ = isCvmfsMount(entry.fstype, entry.source);
            }
            _ = try modulePaths(a, bytes);
            var args: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, bytes, 0);
            while (it.next()) |arg| {
                if (args.items.len == 16) break;
                try args.append(a, arg);
            }
            _ = try parseArgs(a, args.items);
            _ = columnCount(trimInt(bytes));
            _ = try pyRepr(a, bytes);
            _ = try stderrText(a, bytes);
            _ = codePoints(bytes);
            if (!hasNul(bytes)) _ = try realPath(a, bytes);
            _ = covers(bytes, bytes);
            _ = covers(bytes, "/extra");
            _ = covers("//extra/child", bytes);
        }
    }.testOne, .{});
}

fn link(a: Allocator, target: []const u8, at: []const u8) !void {
    const t = try zpath(a, target);
    const l = try zpath(a, at);
    if (linux.errno(linux.symlinkat(t.ptr, linux.AT.FDCWD, l.ptr)) != .SUCCESS) return error.Link;
}
