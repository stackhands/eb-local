//! The opt-in cvmfsexec entry: `eb-local --cvmfsexec COMMAND...`.
//! This file decides whether to enter, orders the lookup of the program, builds the argv and passes the child's exit status on.
//! `src/main.zig` probes for the program and starts it.
const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

/// The first argument that asks for the cvmfsexec entry.
pub const flag = "--cvmfsexec";

/// The variable the entry sets for the command it starts inside cvmfsexec.
pub const entered_var = "EB_LOCAL_CVMFSEXEC_ENTERED";

/// The value of `entered_var` when the origin of the entry cannot be read.
pub const entered_opaque = "1";

/// How the repository is mounted, in the order of `cvmfs.Kind`.
pub const Kind = enum { system, namespace, mountrepo, absent, other };

/// What the entry does with the requested command.
pub const Entry = enum {
    /// Run the command in this process.
    direct,
    /// Start the command inside cvmfsexec.
    enter,
    /// Refuse to enter cvmfsexec again.
    refuse,
};

/// True when the first of `args` is `flag`.
pub fn requested(args: []const []const u8) bool {
    return args.len > 0 and std.mem.eql(u8, args[0], flag);
}

/// The process that started an entry: its boot id, the inode of its user
/// namespace, its pid and its start time.
pub const Origin = struct {
    boot: [boot_len]u8,
    ns: u64,
    pid: u32,
    start: u64,
};

const boot_len = 36;
const walk_limit = 4096;

/// What `entered_var` says about this process.
pub const Mark = enum {
    /// The variable is unset or empty.
    unset,
    /// The value applies to this process: every non-empty value except a foreign one.
    held,
    /// Another boot, or an unrelated process in the recorded user namespace.
    foreign,
};

/// Whether this process descends from the origin of an entry.
pub const Lineage = enum { descendant, unrelated, unknown };

/// `BOOT:NS:PID:START` on `a`, or `entered_opaque` without an origin.
pub fn formatMark(a: Allocator, origin: ?Origin) Allocator.Error![]const u8 {
    const o = origin orelse return entered_opaque;
    const boot: []const u8 = &o.boot;
    return std.fmt.allocPrint(a, "{s}:{d}:{d}:{d}", .{ boot, o.ns, o.pid, o.start });
}

/// The origin in a valid `BOOT:NS:PID:START` value, or null for any other `text`.
pub fn parseMark(text: []const u8) ?Origin {
    var it = std.mem.splitScalar(u8, text, ':');
    const boot = parseBoot(it.next() orelse return null) orelse return null;
    const ns = decimal(it.next() orelse return null) orelse return null;
    const pid = decimal(it.next() orelse return null) orelse return null;
    const start = decimal(it.next() orelse return null) orelse return null;
    if (it.next() != null) return null;
    if (ns == 0 or pid == 0 or pid > std.math.maxInt(i32)) return null;
    return .{ .boot = boot, .ns = ns, .pid = @intCast(pid), .start = start };
}

fn parseBoot(text: []const u8) ?[boot_len]u8 {
    if (text.len != boot_len) return null;
    for (text) |ch| if (ch != '-' and !std.ascii.isHex(ch)) return null;
    return text[0..boot_len].*;
}

fn decimal(text: []const u8) ?u64 {
    if (text.len == 0 or text.len > 20) return null;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u64, text, 10) catch null;
}

/// What the value `entered` means for the process that `probe` describes.
/// `probe.here()` is that process and `probe.lineage(origin)` its descent from `origin`.
/// Another boot is foreign.
/// Another user namespace on the same boot is held.
/// In the origin's user namespace a descendant is held, and so is an unknown descent.
/// A malformed value is held, and so is a recorded one when `probe.here()` is null.
pub fn readMark(entered: ?[]const u8, probe: anytype) Mark {
    const text = entered orelse return .unset;
    if (text.len == 0) return .unset;
    const origin = parseMark(text) orelse return .held;
    const here = probe.here() orelse return .held;
    if (!std.mem.eql(u8, &origin.boot, &here.boot)) return .foreign;
    if (origin.ns != here.ns) return .held;
    return switch (probe.lineage(origin)) {
        .descendant, .unknown => .held,
        .unrelated => .foreign,
    };
}

/// True when `mark` is held, or when `cmdfd` is non-empty and `host_ids` is false.
/// `mark` is what `readMark` made of `entered_var`, `cmdfd` the value of `CVMFSEXEC_CMDFD`,
/// and `host_ids` whether the uid map is the host identity map.
pub fn inside(mark: Mark, cmdfd: ?[]const u8, host_ids: bool) bool {
    if (mark == .held) return true;
    return !host_ids and set(cmdfd);
}

fn set(v: ?[]const u8) bool {
    const x = v orelse return false;
    return x.len > 0;
}

const Proc = struct { pid: u32, parent: u32, start: u64 };

/// The pid, parent pid and start time in the text of `/proc/PID/stat`.
fn parseStat(text: []const u8) ?Proc {
    const open = std.mem.indexOfScalar(u8, text, ' ') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    const pid = decimal(text[0..open]) orelse return null;
    var it = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    _ = it.next() orelse return null;
    const parent = decimal(it.next() orelse return null) orelse return null;
    for (0..17) |_| _ = it.next() orelse return null;
    const start = decimal(it.next() orelse return null) orelse return null;
    if (pid > std.math.maxInt(i32) or parent > std.math.maxInt(i32)) return null;
    return .{ .pid = @intCast(pid), .parent = @intCast(parent), .start = start };
}

const Read = union(enum) { text: []const u8, gone, failed };

fn readSmall(path: [*:0]const u8, buf: []u8) Read {
    const opened = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    switch (linux.errno(opened)) {
        .SUCCESS => {},
        .NOENT, .SRCH => return .gone,
        else => return .failed,
    }
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    const got = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(got) != .SUCCESS) return .failed;
    return .{ .text = buf[0..got] };
}

const Seen = union(enum) { proc: Proc, gone, failed };

fn statOf(pid: u32) Seen {
    var path: [32]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&path, "/proc/{d}/stat", .{pid}, 0) catch return .failed;
    var buf: [1024]u8 = undefined;
    switch (readSmall(z.ptr, &buf)) {
        .text => |text| {
            const p = parseStat(text) orelse return .failed;
            return .{ .proc = p };
        },
        .gone => return .gone,
        .failed => return .failed,
    }
}

/// This process as `/proc` shows it, for `readMark`.
pub const Self = struct {
    /// The origin of this process, or null when `/proc` does not give it.
    pub fn here(_: Self) ?Origin {
        var buf: [1024]u8 = undefined;
        const boot_text = switch (readSmall("/proc/sys/kernel/random/boot_id", &buf)) {
            .text => |text| text,
            .gone, .failed => return null,
        };
        const boot = parseBoot(std.mem.trim(u8, boot_text, " \n")) orelse return null;
        var x: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, "/proc/self/ns/user", 0, .{ .INO = true }, &x)) != .SUCCESS) return null;
        if (x.ino == 0) return null;
        const self = selfProc() orelse return null;
        return .{ .boot = boot, .ns = x.ino, .pid = self.pid, .start = self.start };
    }

    /// Whether `origin` is an ancestor of this process.
    pub fn lineage(_: Self, origin: Origin) Lineage {
        const self = selfProc() orelse return .unknown;
        switch (statOf(origin.pid)) {
            .gone => return .unrelated,
            .failed => return .unknown,
            .proc => |p| if (p.start != origin.start) return .unrelated,
        }
        var pid = self.parent;
        for (0..walk_limit) |_| {
            if (pid == 0) return .unrelated;
            if (pid == origin.pid) return .descendant;
            pid = switch (statOf(pid)) {
                .proc => |p| p.parent,
                .gone, .failed => return .unknown,
            };
        }
        return .unknown;
    }

    fn selfProc() ?Proc {
        var buf: [1024]u8 = undefined;
        return switch (readSmall("/proc/self/stat", &buf)) {
            .text => |text| parseStat(text),
            .gone, .failed => null,
        };
    }
};

/// The cvmfsexec program for `named`, the value of `CVMFSEXEC`.
/// `probe.checkout`, `probe.itself` and `probe.onPath` each return a program or null,
/// and `probe.present` is true when the working directory holds that name.
/// The checkout comes first, then the program itself, then `PATH` for a bare name
/// that the working directory lacks. Without `named` the name `cvmfsexec` is looked up on `PATH`.
pub fn lookup(named: ?[]const u8, probe: anytype) ?[]const u8 {
    const name = named orelse "";
    if (name.len == 0) return probe.onPath("cvmfsexec");
    if (probe.checkout(name)) |exe| return exe;
    if (probe.itself(name)) |exe| return exe;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    if (probe.present(name)) return null;
    return probe.onPath(name);
}

/// The entry for `args`, the arguments after the program name.
/// Without `flag` the command runs in this process whatever the mount.
pub fn decide(args: []const []const u8, kind: Kind, in_namespace: bool) Entry {
    if (!requested(args)) return .direct;
    if (in_namespace or kind == .namespace or requested(args[1..])) return .refuse;
    return switch (kind) {
        .mountrepo, .absent => .enter,
        .system, .other => .direct,
        .namespace => .refuse,
    };
}

/// The four leading words of every cvmfsexec command: `PROGRAM REPO -- SELF`.
pub fn prefix(program: []const u8, repo: []const u8, self: []const u8) [4][]const u8 {
    return .{ program, repo, "--", self };
}

/// `PROGRAM REPO -- SELF COMMAND...` on `a`.
pub fn entryArgv(a: Allocator, program: []const u8, repo: []const u8, self: []const u8, command: []const []const u8) Allocator.Error![]const []const u8 {
    const head = prefix(program, repo, self);
    const argv = try a.alloc([]const u8, head.len + command.len);
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..], command);
    return argv;
}

/// Start `command` inside cvmfsexec through `runner.run(argv)` and return that status unchanged.
pub fn launch(a: Allocator, program: []const u8, repo: []const u8, self: []const u8, command: []const []const u8, runner: anytype) Allocator.Error!u8 {
    const argv = try entryArgv(a, program, repo, self, command);
    return runner.run(argv);
}

const testing = std.testing;
const kinds = [_]Kind{ .system, .namespace, .mountrepo, .absent, .other };

test "the entry follows the mount kind" {
    const args = [_][]const u8{ flag, "env" };
    try testing.expectEqual(Entry.direct, decide(&args, .system, false));
    try testing.expectEqual(Entry.refuse, decide(&args, .namespace, false));
    try testing.expectEqual(Entry.enter, decide(&args, .mountrepo, false));
    try testing.expectEqual(Entry.enter, decide(&args, .absent, false));
    try testing.expectEqual(Entry.direct, decide(&args, .other, false));
}

test "without the flag every mount kind runs in place" {
    for (kinds) |kind| {
        try testing.expectEqual(Entry.direct, decide(&.{"env"}, kind, false));
        try testing.expectEqual(Entry.direct, decide(&.{ "env", flag }, kind, true));
        try testing.expectEqual(Entry.direct, decide(&.{}, kind, false));
    }
}

test "the entry does not re-enter a namespace" {
    for (kinds) |kind| {
        try testing.expectEqual(Entry.refuse, decide(&.{ flag, "env" }, kind, true));
        try testing.expectEqual(Entry.refuse, decide(&.{ flag, flag, "env" }, kind, false));
    }
    try testing.expect(inside(.held, null, true));
    try testing.expect(inside(.unset, "3", false));
    try testing.expect(!inside(.unset, "3", true));
    try testing.expect(!inside(.unset, "", false));
    try testing.expect(!inside(.unset, null, false));
    try testing.expect(!inside(.foreign, null, true));
    try testing.expect(inside(.foreign, "3", false));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const argv = try entryArgv(arena.allocator(), "/opt/cvmfsexec", "software.eessi.io", "/bin/eb-local", &.{"env"});
    try testing.expectEqual(Entry.direct, decide(argv[4..], .absent, true));
}

test "the entry argv is cvmfsexec REPO -- eb-local COMMAND" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const argv = try entryArgv(arena.allocator(), "/opt/cv/cvmfsexec", "software.eessi.io", "/opt/eb local/eb-local", &.{ "dev", "--json", "GSL/2.8" });
    const want = [_][]const u8{ "/opt/cv/cvmfsexec", "software.eessi.io", "--", "/opt/eb local/eb-local", "dev", "--json", "GSL/2.8" };
    try testing.expectEqual(want.len, argv.len);
    for (want, argv) |w, got| try testing.expectEqualStrings(w, got);
    const bare = try entryArgv(arena.allocator(), "c", "r", "s", &.{});
    try testing.expectEqual(@as(usize, 4), bare.len);
}

const Recorder = struct {
    status: u8,
    seen: *usize,

    /// Record the length of `argv` and return the chosen status.
    pub fn run(r: Recorder, argv: []const []const u8) u8 {
        r.seen.* = argv.len;
        return r.status;
    }
};

test "launch passes the child exit status through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var seen: usize = 0;
    for ([_]u8{ 0, 1, 2, 97, 127, 255 }) |status| {
        const got = try launch(arena.allocator(), "c", "r", "s", &.{"env"}, Recorder{ .status = status, .seen = &seen });
        try testing.expectEqual(status, got);
        try testing.expectEqual(@as(usize, 5), seen);
    }
}

const boot_one = "2832c977-717c-4ef8-90a8-e834d2a11f28";
const boot_two = "9f0e1d2c-3b4a-4958-8776-655443322110";
const origin_text = boot_one ++ ":4026531837:4242:900";

fn originAt(boot: []const u8, ns: u64, pid: u32) Origin {
    return .{ .boot = parseBoot(boot).?, .ns = ns, .pid = pid, .start = 900 };
}

const Fixed = struct {
    at: ?Origin,
    descent: Lineage,

    /// The chosen process.
    pub fn here(f: Fixed) ?Origin {
        return f.at;
    }

    /// The chosen descent.
    pub fn lineage(f: Fixed, _: Origin) Lineage {
        return f.descent;
    }
};

test "a mark round-trips and other text is no mark" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const origin = originAt(boot_one, 4026531837, 4242);
    try testing.expectEqualStrings(origin_text, try formatMark(a, origin));
    try testing.expectEqualStrings(entered_opaque, try formatMark(a, null));
    try testing.expectEqual(origin, parseMark(origin_text).?);
    const bad_marks = [_][]const u8{
        "1",
        "yes",
        ":::",
        boot_one,
        boot_one ++ ":1:2",
        origin_text ++ ":5",
        boot_one ++ ":0:2:3",
        boot_one ++ ":1:0:3",
        boot_one ++ ":1:4294967296:3",
        boot_one ++ ":+1:2:3",
        boot_one ++ ":1_0:2:3",
        boot_one ++ ":1:2:99999999999999999999",
        "zz32c977-717c-4ef8-90a8-e834d2a11f28:1:2:3",
    };
    for (bad_marks) |bad| try testing.expect(parseMark(bad) == null);
}

test "a mark holds under its entry and lapses elsewhere" {
    const same = originAt(boot_one, 4026531837, 5000);
    const moved = originAt(boot_one, 4026532500, 7);
    const other = originAt(boot_two, 4026531837, 5000);
    const Row = struct { text: ?[]const u8, at: ?Origin, descent: Lineage, want: Mark };
    const rows = [_]Row{
        .{ .text = null, .at = same, .descent = .descendant, .want = .unset },
        .{ .text = "", .at = same, .descent = .descendant, .want = .unset },
        .{ .text = "1", .at = other, .descent = .unrelated, .want = .held },
        .{ .text = "garbled", .at = same, .descent = .unrelated, .want = .held },
        .{ .text = origin_text, .at = null, .descent = .unrelated, .want = .held },
        .{ .text = origin_text, .at = other, .descent = .descendant, .want = .foreign },
        .{ .text = origin_text, .at = moved, .descent = .unrelated, .want = .held },
        .{ .text = origin_text, .at = same, .descent = .descendant, .want = .held },
        .{ .text = origin_text, .at = same, .descent = .unknown, .want = .held },
        .{ .text = origin_text, .at = same, .descent = .unrelated, .want = .foreign },
    };
    for (rows) |row| try testing.expectEqual(row.want, readMark(row.text, Fixed{ .at = row.at, .descent = row.descent }));
}

test "this process reads its own origin and descent" {
    const p = parseStat("4242 (a b) c) S 17 4242 4242 0 -1 4194304 103 0 0 0 0 0 0 0 20 0 1 0 21012523 3362816 413\n").?;
    try testing.expectEqual(Proc{ .pid = 4242, .parent = 17, .start = 21012523 }, p);
    try testing.expect(parseStat("4242 (a) S 17") == null);
    try testing.expect(parseStat("") == null);

    const self: Self = .{};
    const me = self.here() orelse return;
    try testing.expectEqual(Lineage.unrelated, self.lineage(me));
    var reused = me;
    reused.start += 1;
    try testing.expectEqual(Lineage.unrelated, self.lineage(reused));
    const parent: u32 = switch (statOf(me.pid)) {
        .proc => |q| q.parent,
        .gone, .failed => return error.TestUnexpectedResult,
    };
    if (parent == 0) return;
    switch (statOf(parent)) {
        .proc => |q| {
            var up = me;
            up.pid = q.pid;
            up.start = q.start;
            try testing.expectEqual(Lineage.descendant, self.lineage(up));
        },
        .gone, .failed => {},
    }
}

const Places = struct {
    in_checkout: bool = false,
    as_itself: bool = false,
    is_present: bool = false,
    as_path: bool = false,

    /// "checkout" when chosen.
    pub fn checkout(p: Places, _: []const u8) ?[]const u8 {
        return if (p.in_checkout) "checkout" else null;
    }

    /// "itself" when chosen.
    pub fn itself(p: Places, _: []const u8) ?[]const u8 {
        return if (p.as_itself) "itself" else null;
    }

    /// Whether the working directory holds the name.
    pub fn present(p: Places, _: []const u8) bool {
        return p.is_present;
    }

    /// "default" for the name cvmfsexec and "path" for another, when chosen.
    pub fn onPath(p: Places, name: []const u8) ?[]const u8 {
        if (!p.as_path) return null;
        return if (std.mem.eql(u8, name, "cvmfsexec")) "default" else "path";
    }
};

fn expectFound(want: ?[]const u8, got: ?[]const u8) !void {
    try testing.expectEqualStrings(want orelse "none", got orelse "none");
}

test "the lookup tries the checkout, the program and then PATH" {
    const all: Places = .{ .in_checkout = true, .as_itself = true, .is_present = true, .as_path = true };
    try expectFound("default", lookup(null, all));
    try expectFound("default", lookup("", all));
    try expectFound(null, lookup(null, Places{}));
    try expectFound("checkout", lookup("cv", all));
    try expectFound("itself", lookup("cv", Places{ .as_itself = true, .is_present = true, .as_path = true }));
    try expectFound("itself", lookup("./cv", Places{ .as_itself = true, .as_path = true }));
    try expectFound("path", lookup("cv", Places{ .as_path = true }));
    try expectFound(null, lookup("cv", Places{ .is_present = true, .as_path = true }));
    try expectFound(null, lookup("./cv", Places{ .as_path = true }));
    try expectFound(null, lookup("/opt/cv", Places{ .as_path = true }));
    try expectFound(null, lookup("cv", Places{}));
}

const fuzz_limit = 512;
const fuzz_args = 16;

fn seed(comptime body: []const u8) []const u8 {
    const framed = comptime framed: {
        var out: [4 + body.len]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], @intCast(body.len), .little);
        @memcpy(out[4..], body);
        break :framed out;
    };
    return &framed;
}

/// Each input is a mount-kind byte, a bits byte, a child status, then the NUL-separated command.
/// Bit 1 puts `flag` before the command, bit 2 sets `entered_var`, bit 4 sets `CVMFSEXEC_CMDFD`, and bit 8 drops the host uid map.
const fuzz_seeds = [_][]const u8{
    seed("\x03\x01\x00env\x00--json"),
    seed("\x02\x01\x61dev\x00GSL/2.8"),
    seed("\x01\x01\x02eb"),
    seed("\x00\x01\x00env"),
    seed("\x03\x03\x00env"),
    seed("\x03\x01\x00--cvmfsexec\x00env"),
    seed("\x04\x00\xffenv\x00--cvmfsexec"),
    seed(""),
};

fn byteAt(raw: []const u8, i: usize) u8 {
    return if (i < raw.len) raw[i] else 0;
}

const FuzzSample = struct {
    kind: Kind,
    bits: u8,
    status: u8,
    args: []const []const u8,
    in_namespace: bool,
    entry: Entry,
};

/// Bytes after the little-endian length prefix, capped by the bytes that follow it.
fn corpusBody(framed: []const u8) []const u8 {
    if (framed.len < 4) return "";
    const len = std.mem.readInt(u32, framed[0..4], .little);
    const rest = framed[4..];
    return rest[0..@min(@as(usize, len), rest.len)];
}

/// The mount kind, bits, child status, arguments and decision `fuzzEntry` reads from `raw`.
fn fuzzSample(a: Allocator, raw: []const u8) Allocator.Error!FuzzSample {
    const kind = kinds[byteAt(raw, 0) % kinds.len];
    const bits = byteAt(raw, 1);
    const status = byteAt(raw, 2);
    const rest = if (raw.len > 3) raw[3..] else "";
    var list: std.ArrayList([]const u8) = .empty;
    if (bits & 1 != 0) try list.append(a, flag);
    var it = std.mem.splitScalar(u8, rest, 0);
    while (it.next()) |arg| {
        if (list.items.len == fuzz_args) break;
        try list.append(a, arg);
    }
    const args = try a.alloc([]const u8, list.items.len);
    @memcpy(args, list.items);
    const in_namespace = inside(if (bits & 2 != 0) .held else .unset, if (bits & 4 != 0) "3" else null, bits & 8 == 0);
    return .{
        .kind = kind,
        .bits = bits,
        .status = status,
        .args = args,
        .in_namespace = in_namespace,
        .entry = decide(args, kind, in_namespace),
    };
}

fn fuzzEntry(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [fuzz_limit]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sample = try fuzzSample(a, raw);
    const args = sample.args;
    const entry = sample.entry;
    const in_namespace = sample.in_namespace;
    const kind = sample.kind;
    const status = sample.status;

    if (!requested(args)) {
        try testing.expectEqual(Entry.direct, entry);
        return;
    }
    const command = args[1..];
    if (in_namespace or kind == .namespace or requested(command)) {
        try testing.expectEqual(Entry.refuse, entry);
        return;
    }
    const unmounted = kind == .mountrepo or kind == .absent;
    try testing.expectEqual(if (unmounted) Entry.enter else Entry.direct, entry);
    if (entry != .enter) return;

    const argv = try entryArgv(a, "/opt/cvmfsexec", "software.eessi.io", "/bin/eb-local", command);
    try testing.expectEqual(command.len + 4, argv.len);
    try testing.expectEqualStrings("/opt/cvmfsexec", argv[0]);
    try testing.expectEqualStrings("software.eessi.io", argv[1]);
    try testing.expectEqualStrings("--", argv[2]);
    try testing.expectEqualStrings("/bin/eb-local", argv[3]);
    for (command, argv[4..]) |want, got| try testing.expectEqualStrings(want, got);
    for (kinds) |inner| try testing.expectEqual(Entry.direct, decide(argv[4..], inner, true));

    var seen: usize = 0;
    try testing.expectEqual(status, try launch(a, "/opt/cvmfsexec", "software.eessi.io", "/bin/eb-local", command, Recorder{ .status = status, .seen = &seen }));
    try testing.expectEqual(argv.len, seen);
}

test "fuzz the cvmfsexec entry decision and argv" {
    try std.testing.fuzz({}, fuzzEntry, .{ .corpus = &fuzz_seeds });
}

test "each fuzz seed decodes to one entry" {
    const Row = struct {
        kind: Kind,
        bits: u8,
        status: u8,
        args: []const []const u8,
        entry: Entry,
        launches: bool,
    };
    const rows = [_]Row{
        .{ .kind = .absent, .bits = 1, .status = 0, .args = &.{ flag, "env", "--json" }, .entry = .enter, .launches = true },
        .{ .kind = .mountrepo, .bits = 1, .status = 0x61, .args = &.{ flag, "dev", "GSL/2.8" }, .entry = .enter, .launches = true },
        .{ .kind = .namespace, .bits = 1, .status = 2, .args = &.{ flag, "eb" }, .entry = .refuse, .launches = false },
        .{ .kind = .system, .bits = 1, .status = 0, .args = &.{ flag, "env" }, .entry = .direct, .launches = false },
        .{ .kind = .absent, .bits = 3, .status = 0, .args = &.{ flag, "env" }, .entry = .refuse, .launches = false },
        .{ .kind = .absent, .bits = 1, .status = 0, .args = &.{ flag, flag, "env" }, .entry = .refuse, .launches = false },
        .{ .kind = .other, .bits = 0, .status = 0xff, .args = &.{ "env", flag }, .entry = .direct, .launches = false },
        .{ .kind = .system, .bits = 0, .status = 0, .args = &.{""}, .entry = .direct, .launches = false },
    };
    try testing.expectEqual(rows.len, fuzz_seeds.len);
    var launches: usize = 0;
    var namespace_refuse = false;
    var inside_refuse = false;
    var repeated_refuse = false;
    for (fuzz_seeds, rows) |framed, row| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const sample = try fuzzSample(a, corpusBody(framed));
        try testing.expectEqual(row.kind, sample.kind);
        try testing.expectEqual(row.bits, sample.bits);
        try testing.expectEqual(row.status, sample.status);
        try testing.expectEqual(row.entry, sample.entry);
        try testing.expectEqual(row.args.len, sample.args.len);
        for (row.args, sample.args) |want, got| try testing.expectEqualStrings(want, got);
        if (row.entry == .refuse) {
            if (sample.kind == .namespace) namespace_refuse = true;
            if (sample.in_namespace) inside_refuse = true;
            if (sample.args.len > 1 and requested(sample.args[1..])) repeated_refuse = true;
        }
        if (!row.launches) {
            try testing.expect(sample.entry != .enter);
            continue;
        }
        launches += 1;
        const command = sample.args[1..];
        const argv = try entryArgv(a, "/opt/cvmfsexec", "software.eessi.io", "/bin/eb-local", command);
        try testing.expectEqual(command.len + 4, argv.len);
        try testing.expectEqualStrings("/opt/cvmfsexec", argv[0]);
        try testing.expectEqualStrings("software.eessi.io", argv[1]);
        try testing.expectEqualStrings("--", argv[2]);
        try testing.expectEqualStrings("/bin/eb-local", argv[3]);
        for (command, argv[4..]) |want, got| try testing.expectEqualStrings(want, got);
        var seen: usize = 0;
        try testing.expectEqual(sample.status, try launch(a, "/opt/cvmfsexec", "software.eessi.io", "/bin/eb-local", command, Recorder{ .status = sample.status, .seen = &seen }));
        try testing.expectEqual(argv.len, seen);
    }
    try testing.expectEqual(@as(usize, 2), launches);
    try testing.expect(namespace_refuse);
    try testing.expect(inside_refuse);
    try testing.expect(repeated_refuse);
}

const mark_kinds = 4;
const places_kinds = 4;
const lineages = [_]Lineage{ .descendant, .unrelated, .unknown };

/// Each input is a mark byte, a place byte, a bits byte, a lookup byte, then the text.
/// The mark byte picks no mark, a recorded origin, `1` or the text itself.
/// The place byte puts this process in the origin's namespace, in another one, on another boot or nowhere readable.
/// Bits 0-1 pick the descent, bit 4 sets `CVMFSEXEC_CMDFD` and bit 8 drops the host uid map.
/// Bits 1, 2, 4 and 8 of the lookup byte offer the checkout, the program, a present name and `PATH`.
const scope_seeds = [_][]const u8{
    seed("\x01\x00\x00\x08cv"),
    seed("\x01\x00\x05\x0fcv"),
    seed("\x01\x01\x01\x0ecv"),
    seed("\x01\x02\x08\x08./cv"),
    seed("\x01\x03\x01\x0ccv"),
    seed("\x01\x00\x02\x00"),
    seed("\x02\x02\x01\x08"),
    seed("\x03\x02\x01\x00" ++ origin_text),
    seed("\x03\x02\x01\x08garbled"),
    seed("\x00\x00\x0d\x02cv"),
    seed("\x03\x00\x00\x00"),
    seed(""),
};

const ScopeSample = struct {
    mark: Mark,
    in_namespace: bool,
    found: ?[]const u8,
    places: Places,
    name: []const u8,
};

/// The mark, the inside bit and the lookup `fuzzScope` reads from `raw`.
fn scopeSample(raw: []const u8) ScopeSample {
    const bits = byteAt(raw, 2);
    const look = byteAt(raw, 3);
    const text = if (raw.len > 4) raw[4..] else "";
    const entered: ?[]const u8 = switch (byteAt(raw, 0) % mark_kinds) {
        0 => null,
        1 => origin_text,
        2 => entered_opaque,
        else => text,
    };
    const at: ?Origin = switch (byteAt(raw, 1) % places_kinds) {
        0 => originAt(boot_one, 4026531837, 5000),
        1 => originAt(boot_one, 4026532500, 7),
        2 => originAt(boot_two, 4026531837, 5000),
        else => null,
    };
    const mark = readMark(entered, Fixed{ .at = at, .descent = lineages[(bits & 3) % lineages.len] });
    const places: Places = .{ .in_checkout = look & 1 != 0, .as_itself = look & 2 != 0, .is_present = look & 4 != 0, .as_path = look & 8 != 0 };
    return .{
        .mark = mark,
        .in_namespace = inside(mark, if (bits & 4 != 0) "3" else null, bits & 8 == 0),
        .found = lookup(text, places),
        .places = places,
        .name = text,
    };
}

fn fuzzScope(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [fuzz_limit]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const sample = scopeSample(raw);
    const kind = byteAt(raw, 0) % mark_kinds;
    const place = byteAt(raw, 1) % places_kinds;
    const bits = byteAt(raw, 2);
    const descent = lineages[(bits & 3) % lineages.len];

    if (kind == 0) try testing.expectEqual(Mark.unset, sample.mark);
    if (kind == 2) try testing.expectEqual(Mark.held, sample.mark);
    if (kind == 3 and sample.name.len > 0 and parseMark(sample.name) == null) try testing.expectEqual(Mark.held, sample.mark);
    if (kind == 1) {
        const lapsed = place == 2 or (place == 0 and descent == .unrelated);
        try testing.expectEqual(if (lapsed) Mark.foreign else Mark.held, sample.mark);
    }
    const want_inside = sample.mark == .held or (bits & 4 != 0 and bits & 8 != 0);
    try testing.expectEqual(want_inside, sample.in_namespace);
    if (sample.in_namespace) try testing.expectEqual(Entry.refuse, decide(&.{ flag, "env" }, .absent, sample.in_namespace));

    if (parseMark(sample.name)) |origin| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqual(origin, parseMark(try formatMark(arena.allocator(), origin)).?);
    }

    const p = sample.places;
    const by_path: ?[]const u8 = if (!p.as_path) null else if (std.mem.eql(u8, sample.name, "cvmfsexec")) "default" else "path";
    const slashed = std.mem.indexOfScalar(u8, sample.name, '/') != null;
    var want: ?[]const u8 = null;
    if (sample.name.len == 0) {
        want = if (p.as_path) "default" else null;
    } else if (p.in_checkout) {
        want = "checkout";
    } else if (p.as_itself) {
        want = "itself";
    } else if (!slashed and !p.is_present) {
        want = by_path;
    }
    try expectFound(want, sample.found);
}

test "fuzz the cvmfsexec mark and lookup" {
    try std.testing.fuzz({}, fuzzScope, .{ .corpus = &scope_seeds });
}

test "each scope fuzz seed decodes to one mark and lookup" {
    const Row = struct { mark: Mark, in_namespace: bool, found: ?[]const u8 };
    const rows = [_]Row{
        .{ .mark = .held, .in_namespace = true, .found = "path" },
        .{ .mark = .foreign, .in_namespace = false, .found = "checkout" },
        .{ .mark = .held, .in_namespace = true, .found = "itself" },
        .{ .mark = .foreign, .in_namespace = false, .found = null },
        .{ .mark = .held, .in_namespace = true, .found = null },
        .{ .mark = .held, .in_namespace = true, .found = null },
        .{ .mark = .held, .in_namespace = true, .found = "default" },
        .{ .mark = .foreign, .in_namespace = false, .found = null },
        .{ .mark = .held, .in_namespace = true, .found = "path" },
        .{ .mark = .unset, .in_namespace = true, .found = "itself" },
        .{ .mark = .unset, .in_namespace = false, .found = null },
        .{ .mark = .unset, .in_namespace = false, .found = null },
    };
    try testing.expectEqual(rows.len, scope_seeds.len);
    var unset_null = false;
    var unset_empty = false;
    var held_opaque = false;
    var held_garbled = false;
    var held_unreadable = false;
    var foreign_other_boot = false;
    var held_other_ns = false;
    var held_descendant = false;
    var held_unknown = false;
    var foreign_unrelated = false;
    var inside_held = false;
    var cmdfd_on_host = false;
    var off_host_no_cmdfd = false;
    var off_host_cmdfd = false;
    var empty_path_hit = false;
    var empty_path_miss = false;
    var saw_checkout = false;
    var saw_itself = false;
    var slash_skips_path = false;
    var present_blocks = false;
    var bare_path_hit = false;
    var bare_path_miss = false;
    for (scope_seeds, rows) |framed, row| {
        const raw = corpusBody(framed);
        const sample = scopeSample(raw);
        try testing.expectEqual(row.mark, sample.mark);
        try testing.expectEqual(row.in_namespace, sample.in_namespace);
        try expectFound(row.found, sample.found);
        const kind = byteAt(raw, 0) % mark_kinds;
        const place = byteAt(raw, 1) % places_kinds;
        const bits = byteAt(raw, 2);
        const places = sample.places;
        const slashed = std.mem.indexOfScalar(u8, sample.name, '/') != null;
        if (kind == 0 and sample.mark == .unset) unset_null = true;
        if (kind == 3 and sample.name.len == 0 and sample.mark == .unset) unset_empty = true;
        if (kind == 2 and sample.mark == .held) held_opaque = true;
        if (kind == 3 and sample.name.len > 0 and parseMark(sample.name) == null and sample.mark == .held) held_garbled = true;
        if (kind == 1 and place == 3 and sample.mark == .held) held_unreadable = true;
        if (place == 2 and sample.mark == .foreign) foreign_other_boot = true;
        if (kind == 1 and place == 1 and sample.mark == .held) held_other_ns = true;
        if (kind == 1 and place == 0 and (bits & 3) == 0 and sample.mark == .held) held_descendant = true;
        if (kind == 1 and place == 0 and (bits & 3) == 2 and sample.mark == .held) held_unknown = true;
        if (kind == 1 and place == 0 and (bits & 3) == 1 and sample.mark == .foreign) foreign_unrelated = true;
        if (sample.mark == .held and sample.in_namespace) inside_held = true;
        if (sample.mark != .held and (bits & 8) == 0 and (bits & 4) != 0 and !sample.in_namespace) cmdfd_on_host = true;
        if (sample.mark != .held and (bits & 8) != 0 and (bits & 4) == 0 and !sample.in_namespace) off_host_no_cmdfd = true;
        if (sample.mark != .held and (bits & 8) != 0 and (bits & 4) != 0 and sample.in_namespace) off_host_cmdfd = true;
        if (sample.name.len == 0 and places.as_path and sample.found != null) empty_path_hit = true;
        if (sample.name.len == 0 and !places.as_path and sample.found == null) empty_path_miss = true;
        if (sample.found != null and std.mem.eql(u8, sample.found.?, "checkout")) saw_checkout = true;
        if (sample.found != null and std.mem.eql(u8, sample.found.?, "itself")) saw_itself = true;
        if (slashed and places.as_path and sample.found == null) slash_skips_path = true;
        if (!slashed and sample.name.len > 0 and places.is_present and !places.in_checkout and !places.as_itself and places.as_path and sample.found == null) present_blocks = true;
        if (!slashed and sample.name.len > 0 and !places.is_present and !places.in_checkout and !places.as_itself and places.as_path and sample.found != null) bare_path_hit = true;
        if (!slashed and sample.name.len > 0 and !places.is_present and !places.in_checkout and !places.as_itself and !places.as_path and sample.found == null) bare_path_miss = true;
    }
    try testing.expect(unset_null and unset_empty and held_opaque and held_garbled);
    try testing.expect(held_unreadable and foreign_other_boot and held_other_ns and held_descendant and held_unknown and foreign_unrelated);
    try testing.expect(inside_held and cmdfd_on_host and off_host_no_cmdfd and off_host_cmdfd);
    try testing.expect(empty_path_hit and empty_path_miss and saw_checkout and saw_itself);
    try testing.expect(slash_skips_path and present_blocks and bare_path_hit and bare_path_miss);
}
