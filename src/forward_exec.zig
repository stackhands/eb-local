//! `eb-local forward-exec`: run a command where the base directory of each
//! forwarded module holds the tree its forwarder points at.
//!
//! A program of the base stack names the base path of a library and never
//! sees a forwarder. In a user and mount namespace the forwarder's target is
//! bound read-only over the base directory, so every process in the
//! namespace maps the target's files under the base path. The namespace and
//! the mounts are `mirror.enterBound`; nothing on the host changes.
//!
//! Processes in different user namespaces may not open each other's
//! `/proc/PID` files, which shared-memory transports between the ranks of an
//! MPI program on one node do. With a share key, the tasks of one node use
//! one namespace: the first makes it and records itself in a state file, the
//! others join it with setns(2). No process holds the namespace open. The
//! kernel keeps it while a member lives, and a later task joins through any
//! recorded member that is still alive; when none is, it makes a new one.
//!
//! The state file is `KEY@NODE.ns` in a directory only this user can write.
//! Every task takes an exclusive flock(2) on it before it reads, so tasks
//! that start together make one namespace, not one each. It records the
//! digest of the mounts, the inode numbers of the two namespaces and the
//! process ids of members. A task joins only a namespace recorded with its
//! own digest, checks the inode numbers on the descriptors it opened, and
//! after joining checks that each base directory is the tree it expects.

const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const cli = common.cli;
const proc = common.proc;
const atomic = common.atomic;
const mirror = @import("mirror.zig");
const closure_plan = @import("closure_plan.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Refused before anything ran.
pub const status_refused: u8 = 2;
/// A namespace step failed.
pub const status_failed: u8 = 125;

const state_header = "eb-local forward-exec 1";
/// The most members a state file records. Members that are gone leave the
/// record when a task joins; a task past the limit joins and is not recorded.
const max_members = 512;
const max_state = 16 * 1024;

/// What `run` needs.
pub const Options = struct {
    /// The mounts: each forwarder target over its base directory.
    binds: []const mirror.BindOver,
    /// The key tasks share a namespace under, or null for a namespace per task.
    share: ?[]const u8 = null,
    /// The directory the state files are in. It is made when it is absent.
    runtime_dir: []const u8 = "",
    command: []const []const u8,
    cwd: []const u8,
};

fn err(comptime fmt: []const u8, args: anytype) void {
    cli.err("eb-local: forward-exec: " ++ fmt ++ "\n", args);
}

fn cstr(a: Allocator, s: []const u8) [*:0]const u8 {
    return (a.dupeSentinel(u8, s, 0) catch @panic("out of memory")).ptr;
}

/// A share key is a file name: letters, digits, `.`, `_` and `-`, at most 100 bytes.
pub fn validKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 100 or key[0] == '.') return false;
    for (key) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return false;
    return true;
}

/// The digest of a mount list, as the state file records it.
pub fn digest(binds: []const mirror.BindOver) [64]u8 {
    var h = Sha256.init(.{});
    for (binds) |b| {
        h.update(b.target);
        h.update("\x00");
        h.update(b.source);
        h.update("\x00");
    }
    var raw: [32]u8 = undefined;
    h.final(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

/// What a state file records.
pub const State = struct {
    digest: []const u8 = "",
    user_ino: u64 = 0,
    mnt_ino: u64 = 0,
    members: []const linux.pid_t = &.{},
};

/// Read a state file. Null for anything that is not one.
pub fn parseState(a: Allocator, text: []const u8) ?State {
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, lines.next() orelse return null, state_header)) return null;
    var st: State = .{};
    var members: std.ArrayList(linux.pid_t) = .empty;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var words = std.mem.splitScalar(u8, line, ' ');
        const key = words.next() orelse return null;
        const value = words.next() orelse return null;
        if (words.next() != null) return null;
        if (std.mem.eql(u8, key, "digest")) {
            st.digest = value;
        } else if (std.mem.eql(u8, key, "user")) {
            st.user_ino = std.fmt.parseInt(u64, value, 10) catch return null;
        } else if (std.mem.eql(u8, key, "mnt")) {
            st.mnt_ino = std.fmt.parseInt(u64, value, 10) catch return null;
        } else if (std.mem.eql(u8, key, "member")) {
            const pid = std.fmt.parseInt(linux.pid_t, value, 10) catch return null;
            if (pid <= 0) return null;
            members.append(a, pid) catch return null;
        } else return null;
    }
    if (st.digest.len != 64 or st.user_ino == 0 or st.mnt_ino == 0) return null;
    st.members = members.items;
    return st;
}

/// The text of a state file.
pub fn renderState(a: Allocator, st: State) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}\ndigest {s}\nuser {d}\nmnt {d}\n", .{ state_header, st.digest, st.user_ino, st.mnt_ino });
    for (st.members) |pid| try out.print(a, "member {d}\n", .{pid});
    return out.items;
}

fn nodeName(a: Allocator) []const u8 {
    var uts: linux.utsname = undefined;
    if (linux.errno(linux.uname(&uts)) != .SUCCESS) return "node";
    const name = std.mem.sliceTo(&uts.nodename, 0);
    const out = a.dupe(u8, name) catch return "node";
    for (out) |*ch| if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '.' and ch.* != '-') {
        ch.* = '_';
    };
    return if (out.len == 0) "node" else out;
}

/// The directory of the state files, open, after a check that it is a
/// directory of this user that no one else can write.
fn openRuntimeDir(dir: []const u8) ?sys.fd_t {
    atomic.makedirs(dir) catch {};
    const fd = fsx.openDir(fsx.cwd, dir, false) catch return null;
    const st = fsx.fstat(fd) catch {
        sys.close(fd);
        return null;
    };
    if (!st.isDir() or st.uid != linux.getuid() or st.mode & 0o022 != 0) {
        sys.close(fd);
        return null;
    }
    return fd;
}

/// The state file, open and locked. A file that was removed between the
/// open and the lock is opened again.
fn lockState(dir: sys.fd_t, name: []const u8) ?sys.fd_t {
    if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.indexOfScalar(u8, name, 0) != null) return null;
    var tries: u8 = 0;
    while (tries < 8) : (tries += 1) {
        const fd = sys.openat(dir, name, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true }, 0o600) catch return null;
        while (true) {
            switch (linux.errno(linux.flock(fd, std.posix.LOCK.EX))) {
                .SUCCESS => break,
                .INTR => continue,
                else => {
                    sys.close(fd);
                    return null;
                },
            }
        }
        const mine = fsx.fstat(fd) catch {
            sys.close(fd);
            return null;
        };
        const there = fsx.statAt(dir, name, false) catch {
            sys.close(fd);
            continue;
        };
        if (mine.isReg() and mine.uid == linux.getuid() and mine.dev == there.dev and mine.ino == there.ino) return fd;
        sys.close(fd);
    }
    return null;
}

fn writeState(a: Allocator, fd: sys.fd_t, st: State) bool {
    const text = renderState(a, st) catch return false;
    if (linux.errno(linux.lseek(fd, 0, linux.SEEK.SET)) != .SUCCESS) return false;
    const old = fsx.readAll(a, fd, max_state) catch null;
    if (linux.errno(linux.lseek(fd, 0, linux.SEEK.SET)) != .SUCCESS) return false;
    sys.writeAll(fd, text) catch {
        if (old) |prev| {
            if (linux.errno(linux.lseek(fd, 0, linux.SEEK.SET)) == .SUCCESS) sys.writeAll(fd, prev) catch {};
            _ = linux.ftruncate(fd, @intCast(prev.len));
        }
        return false;
    };
    if (linux.errno(linux.ftruncate(fd, @intCast(text.len))) != .SUCCESS) return false;
    _ = linux.fsync(fd);
    return true;
}

fn readState(a: Allocator, fd: sys.fd_t) ?State {
    if (linux.errno(linux.lseek(fd, 0, linux.SEEK.SET)) != .SUCCESS) return null;
    const text = fsx.readAll(a, fd, max_state) catch return null;
    return parseState(a, text);
}

fn alive(a: Allocator, pid: linux.pid_t) bool {
    const path = std.fmt.allocPrint(a, "/proc/{d}", .{pid}) catch return true;
    _ = fsx.statAt(fsx.cwd, path, false) catch return false;
    return true;
}

fn openNs(a: Allocator, pid: linux.pid_t, kind: []const u8, want_ino: u64) ?sys.fd_t {
    const path = std.fmt.allocPrint(a, "/proc/{d}/ns/{s}", .{ pid, kind }) catch return null;
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY }, 0) catch return null;
    const st = fsx.fstat(fd) catch {
        sys.close(fd);
        return null;
    };
    if (st.ino != want_ino) {
        sys.close(fd);
        return null;
    }
    return fd;
}

fn nsIno(kind: []const u8) u64 {
    var buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/proc/self/ns/{s}", .{kind}) catch return 0;
    const st = fsx.statAt(fsx.cwd, path, true) catch return 0;
    return st.ino;
}

const Identity = struct { dev: u64, ino: u64 };

fn identities(a: Allocator, binds: []const mirror.BindOver) ?[]const Identity {
    const out = a.alloc(Identity, binds.len) catch return null;
    for (binds, 0..) |b, i| {
        const st = fsx.statAt(fsx.cwd, b.source, true) catch return null;
        out[i] = .{ .dev = st.dev, .ino = st.ino };
    }
    return out;
}

const Joined = enum {
    /// This process is a member of the recorded namespace.
    yes,
    /// No recorded member can be joined; this process is where it was.
    no,
    /// This process left its namespace and the one it is in is not usable.
    broken,
};

fn join(a: Allocator, st: State, binds: []const mirror.BindOver, want: []const Identity) Joined {
    for (st.members) |pid| {
        const user = openNs(a, pid, "user", st.user_ino) orelse continue;
        defer sys.close(user);
        const mnt = openNs(a, pid, "mnt", st.mnt_ino) orelse continue;
        defer sys.close(mnt);
        if (linux.errno(linux.setns(user, linux.CLONE.NEWUSER)) != .SUCCESS) continue;
        const rc = linux.setns(mnt, linux.CLONE.NEWNS);
        if (linux.errno(rc) != .SUCCESS) {
            err("joined the user namespace of process {d} and not its mount namespace: {s}", .{ pid, sys.describeErrno(linux.errno(rc)) });
            return .broken;
        }
        for (binds, want) |b, w| {
            const got = fsx.statAt(fsx.cwd, b.target, true) catch {
                err("the shared namespace of process {d} has no {s}", .{ pid, b.target });
                return .broken;
            };
            if (got.dev != w.dev or got.ino != w.ino) {
                err("the shared namespace of process {d} does not hold {s} at {s}", .{ pid, b.source, b.target });
                return .broken;
            }
        }
        return .yes;
    }
    return .no;
}

/// Remove the state files of other keys whose members are all gone.
fn prune(a: Allocator, dir: sys.fd_t, keep: []const u8) void {
    var it = fsx.DirIter.init(a, dir) catch return;
    defer it.deinit(a);
    var names: std.ArrayList([]const u8) = .empty;
    while (it.next() catch null) |e| {
        if (!std.mem.endsWith(u8, e.name, ".ns") or std.mem.eql(u8, e.name, keep)) continue;
        names.append(a, a.dupe(u8, e.name) catch continue) catch {};
    }
    for (names.items) |name| {
        const fd = sys.openat(dir, name, .{ .ACCMODE = .RDWR, .NOFOLLOW = true }, 0) catch continue;
        defer sys.close(fd);
        if (linux.errno(linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB)) != .SUCCESS) continue;
        if (readState(a, fd)) |st| {
            var live = false;
            for (st.members) |pid| if (alive(a, pid)) {
                live = true;
            };
            if (live) continue;
        }
        sys.unlinkat(dir, name, 0) catch {};
    }
}

fn reportFailure(f: mirror.Failure) u8 {
    err("{s}{s}{s}: {s}", .{ f.step, if (f.path.len > 0) " " else "", f.path, sys.describeErrno(f.errno) });
    if (f.namespaceRefused())
        err("this kernel or site does not let an unprivileged user create a user namespace, so the base directories cannot be covered; the loader hook (eb-local forward-map) needs no namespace", .{});
    return status_failed;
}

fn exec(a: Allocator, exe: []const u8, command: []const []const u8, envp: proc.Envp) u8 {
    const zargv = a.allocSentinel(?[*:0]const u8, command.len, null) catch {
        err("out of memory", .{});
        return status_failed;
    };
    for (command, 0..) |x, n| zargv[n] = cstr(a, x);
    const e = linux.execve(cstr(a, exe), zargv.ptr, envp);
    err("cannot run {s}: {s}", .{ exe, sys.describeErrno(linux.errno(e)) });
    return 127;
}

/// Run the command of `o` with its mounts in place. Returns only when the
/// command could not be started.
pub fn run(a: Allocator, env: *const std.process.Environ.Map, envp: proc.Envp, o: Options) u8 {
    if (o.command.len == 0) {
        err("name a command to run", .{});
        return status_refused;
    }
    const exe = (proc.resolveExecutable(a, o.command[0], env.get("PATH") orelse "/usr/bin:/bin") catch null) orelse {
        err("{s} is not on PATH", .{o.command[0]});
        return 127;
    };
    if (o.binds.len == 0) return exec(a, exe, o.command, envp);

    var state_fd: ?sys.fd_t = null;
    var state_name: []const u8 = "";
    var dir_fd: ?sys.fd_t = null;
    if (o.share) |key| share: {
        if (!validKey(key)) {
            err("the share key is not a file name", .{});
            return status_refused;
        }
        dir_fd = openRuntimeDir(o.runtime_dir) orelse {
            err("warning: {s} is not a directory of this user that only it can write, so this task gets a namespace of its own; tasks in separate user namespaces cannot use shared memory between them", .{o.runtime_dir});
            break :share;
        };
        state_name = std.fmt.allocPrint(a, "{s}@{s}.ns", .{ key, nodeName(a) }) catch break :share;
        state_fd = lockState(dir_fd.?, state_name) orelse {
            err("warning: cannot lock {s}/{s}, so this task gets a namespace of its own; tasks in separate user namespaces cannot use shared memory between them", .{ o.runtime_dir, state_name });
            break :share;
        };
    }
    const sum = digest(o.binds);
    var members: std.ArrayList(linux.pid_t) = .empty;
    if (state_fd) |fd| {
        if (readState(a, fd)) |st| if (std.mem.eql(u8, st.digest, &sum)) {
            const want = identities(a, o.binds) orelse {
                err("a forwarder target of the selection does not exist", .{});
                return status_failed;
            };
            switch (join(a, st, o.binds, want)) {
                .broken => return status_failed,
                .yes => {
                    for (st.members) |pid| if (alive(a, pid)) members.append(a, pid) catch {};
                    if (members.items.len < max_members) {
                        members.append(a, linux.getpid()) catch {};
                        _ = writeState(a, fd, .{ .digest = &sum, .user_ino = st.user_ino, .mnt_ino = st.mnt_ino, .members = members.items });
                    }
                    sys.close(fd);
                    // setns(2) to a mount namespace moves the working directory to its root.
                    const rc = linux.chdir(cstr(a, o.cwd));
                    if (linux.errno(rc) != .SUCCESS) {
                        err("cannot enter {s}: {s}", .{ o.cwd, sys.describeErrno(linux.errno(rc)) });
                        return status_failed;
                    }
                    return exec(a, exe, o.command, envp);
                },
                .no => {},
            }
        };
        prune(a, dir_fd.?, state_name);
    }
    if (mirror.enterBound(a, o.binds)) |f| return reportFailure(f);
    if (state_fd) |fd| {
        members.append(a, linux.getpid()) catch {};
        if (!writeState(a, fd, .{ .digest = &sum, .user_ino = nsIno("user"), .mnt_ino = nsIno("mnt"), .members = members.items }))
            err("warning: cannot record the namespace in {s}/{s}; later tasks make their own", .{ o.runtime_dir, state_name });
        sys.close(fd);
    }
    return exec(a, exe, o.command, envp);
}

const testing = std.testing;

test "a state file round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sum = digest(&.{.{ .target = "/base/GSL/2.8", .source = "/project/mygroup/eb-overlay/GSL/.2.8.g1" }});
    const text = try renderState(a, .{ .digest = &sum, .user_ino = 4026532001, .mnt_ino = 4026532002, .members = &.{ 10, 11 } });
    const st = parseState(a, text).?;
    try testing.expectEqualStrings(&sum, st.digest);
    try testing.expectEqual(@as(u64, 4026532001), st.user_ino);
    try testing.expectEqual(@as(u64, 4026532002), st.mnt_ino);
    try testing.expectEqualSlices(linux.pid_t, &.{ 10, 11 }, st.members);
}

test "what is not a state file is null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sum = digest(&.{});
    try testing.expect(parseState(a, "") == null);
    try testing.expect(parseState(a, "something else\n") == null);
    try testing.expect(parseState(a, state_header ++ "\n") == null);
    try testing.expect(parseState(a, try std.fmt.allocPrint(a, "{s}\ndigest {s}\nuser 1\n", .{ state_header, &sum })) == null);
    try testing.expect(parseState(a, try std.fmt.allocPrint(a, "{s}\ndigest {s}\nuser 1\nmnt 2\nmember 0\n", .{ state_header, &sum })) == null);
    try testing.expect(parseState(a, try std.fmt.allocPrint(a, "{s}\ndigest {s}\nuser 1\nmnt 2\nwho 3\n", .{ state_header, &sum })) == null);
    try testing.expect(parseState(a, try std.fmt.allocPrint(a, "{s}\ndigest {s}\nuser 1\nmnt 2\n", .{ state_header, &sum })) != null);
}

test "the digest follows the mounts and their order" {
    const one = digest(&.{.{ .target = "/b/a", .source = "/s/a" }});
    const other = digest(&.{.{ .target = "/b/a", .source = "/s/a2" }});
    const split = digest(&.{.{ .target = "/b/a/", .source = "s/a" }});
    try testing.expect(!std.mem.eql(u8, &one, &other));
    try testing.expect(!std.mem.eql(u8, &one, &split));
    try testing.expectEqualStrings(&one, &digest(&.{.{ .target = "/b/a", .source = "/s/a" }}));
}

test "a share key is a plain file name" {
    try testing.expect(validKey("slurm-1234"));
    try testing.expect(validKey("a.b_c-9"));
    try testing.expect(!validKey(""));
    try testing.expect(!validKey(".hidden"));
    try testing.expect(!validKey("a/b"));
    try testing.expect(!validKey("a b"));
    const long: [101]u8 = @splat('x');
    try testing.expect(!validKey(&long));
}

test "pruning state files frees its iterator buffer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-prune-walk-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    for ([_][]const u8{ "gone.ns", "keep.ns" }) |name| {
        const fd = try sys.openat(fsx.cwd, try std.fs.path.join(setup, &.{ root, name }), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, "not a state file\n");
    }
    const dfd = try fsx.openDir(fsx.cwd, root, false);
    defer sys.close(dfd);

    var bufs = try closure_plan.IterBufs.init(setup);
    prune(bufs.allocator(), dfd, "keep.ns");
    try testing.expectEqual(@as(usize, 0), bufs.live);
    try testing.expectError(error.NotFound, fsx.statAt(dfd, "gone.ns", false));
    _ = try fsx.statAt(dfd, "keep.ns", false);
}

test "prune frees its directory buffer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-prune-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const writeFile = struct {
        fn go(path: []const u8, text: []const u8) !void {
            if (std.fs.path.dirname(path)) |dir| try atomic.makedirs(dir);
            const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
            defer sys.close(fd);
            try sys.writeAll(fd, text);
        }
    }.go;
    const gone = [_][]const u8{ "gone-a.ns", "gone-b.ns", "gone-c.ns" };
    const plant = struct {
        fn go(write: anytype, a: Allocator, dir: []const u8, drop: []const []const u8) !void {
            try write(try std.fs.path.join(a, &.{ dir, "keep.ns" }), "not a state file\n");
            try write(try std.fs.path.join(a, &.{ dir, "note.txt" }), "leave me\n");
            for (drop) |name| try write(try std.fs.path.join(a, &.{ dir, name }), "not a state file\n");
        }
    }.go;

    var bufs = try closure_plan.IterBufs.init(setup);
    try plant(writeFile, setup, root, &gone);
    {
        const fd = try fsx.openDir(fsx.cwd, root, false);
        defer sys.close(fd);
        prune(bufs.allocator(), fd, "keep.ns");
    }
    try testing.expectEqual(@as(usize, 0), bufs.live);
    try testing.expect(bufs.peak >= 1);
    try testing.expect((try fsx.statAt(fsx.cwd, try std.fs.path.join(setup, &.{ root, "keep.ns" }), false)).isReg());
    try testing.expect((try fsx.statAt(fsx.cwd, try std.fs.path.join(setup, &.{ root, "note.txt" }), false)).isReg());
    for (gone) |name| try testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fs.path.join(setup, &.{ root, name }), false));

    const Gate = struct {
        child: Allocator,
        bufs: *closure_plan.IterBufs,
        err_after_iter: bool = false,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            } };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const p = self.child.rawAlloc(len, alignment, ret_addr) orelse {
                if (self.bufs.live > 0) self.err_after_iter = true;
                return null;
            };
            return p;
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    // Fail one allocation at each index.
    // The buffer is free again after a failure and after success.
    var saw_error_after_iter = false;
    var index: usize = 0;
    while (index < 10000) : (index += 1) {
        try plant(writeFile, setup, root, &gone);
        var failing = std.testing.FailingAllocator.init(bufs.allocator(), .{ .fail_index = index });
        var gate: Gate = .{ .child = failing.allocator(), .bufs = &bufs };
        const fd = try fsx.openDir(fsx.cwd, root, false);
        defer sys.close(fd);
        prune(gate.allocator(), fd, "keep.ns");
        try testing.expectEqual(@as(usize, 0), bufs.live);
        if (gate.err_after_iter) saw_error_after_iter = true;
        if (!failing.has_induced_failure) break;
    } else return error.TestUnexpectedResult;
    try testing.expect(saw_error_after_iter);
}

test "prune copies a name before the next directory read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-prune-long-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const dfd = try fsx.openDir(fsx.cwd, root, false);
    defer sys.close(dfd);
    const keep_fd = try sys.openat(dfd, "keep.ns", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(keep_fd);
    try sys.writeAll(keep_fd, "not a state file\n");

    // A directory read fills 64 KiB.
    // A 188 byte name fills about 208 bytes of that buffer.
    // 400 names take a second read, which overwrites the first.
    const n: usize = 400;
    const nameOf = struct {
        fn go(buf: *[188]u8, i: usize) []const u8 {
            @memset(buf, 'x');
            buf[0] = 'g';
            buf[1] = '0' + @as(u8, @intCast(i / 100));
            buf[2] = '0' + @as(u8, @intCast((i / 10) % 10));
            buf[3] = '0' + @as(u8, @intCast(i % 10));
            buf[4] = '-';
            buf[185] = '.';
            buf[186] = 'n';
            buf[187] = 's';
            return buf;
        }
    }.go;

    var i: usize = 0;
    while (i < n) : (i += 1) {
        var buf: [188]u8 = undefined;
        const fd = try sys.openat(dfd, nameOf(&buf, i), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        defer sys.close(fd);
        try sys.writeAll(fd, "not a state file\n");
    }

    var bufs = try closure_plan.IterBufs.init(setup);
    prune(bufs.allocator(), dfd, "keep.ns");
    try testing.expectEqual(@as(usize, 0), bufs.live);
    _ = try fsx.statAt(dfd, "keep.ns", false);
    i = 0;
    while (i < n) : (i += 1) {
        var buf: [188]u8 = undefined;
        try testing.expectError(error.NotFound, fsx.statAt(dfd, nameOf(&buf, i), false));
    }
}
