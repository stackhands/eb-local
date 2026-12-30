//! The opt-in cvmfsexec entry: `eb-local --cvmfsexec COMMAND...`.
//! This file decides whether to enter, builds the argv and passes the child's exit status on.
//! `src/main.zig` finds the program and starts it.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The first argument that asks for the cvmfsexec entry.
pub const flag = "--cvmfsexec";

/// The variable the entry sets for the command it starts inside cvmfsexec.
pub const entered_var = "EB_LOCAL_CVMFSEXEC_ENTERED";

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

/// True when this process already runs inside a cvmfsexec namespace.
/// `entered` is the value of `entered_var`, `cmdfd` the value of `CVMFSEXEC_CMDFD`,
/// and `host_ids` whether the uid map is the host identity map.
pub fn inside(entered: ?[]const u8, cmdfd: ?[]const u8, host_ids: bool) bool {
    if (set(entered)) return true;
    return !host_ids and set(cmdfd);
}

fn set(v: ?[]const u8) bool {
    const x = v orelse return false;
    return x.len > 0;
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
    try testing.expect(inside("1", null, true));
    try testing.expect(inside(null, "3", false));
    try testing.expect(!inside(null, "3", true));
    try testing.expect(!inside("", "", false));
    try testing.expect(!inside(null, null, false));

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
    const in_namespace = inside(if (bits & 2 != 0) "1" else null, if (bits & 4 != 0) "3" else null, bits & 8 == 0);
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
