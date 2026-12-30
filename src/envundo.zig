//! The undo record of `env --record` and the inverse that `env --undo` prints.
//! `EB_LOCAL_UNDO` holds, for each name the env lines change, the value
//! before those lines and the value they leave.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The variable that carries the undo record.
pub const undo_name = "EB_LOCAL_UNDO";

const header = "eb-local-undo-v1";

/// A variable's state: absent, or present with a value.
pub const Value = struct {
    present: bool,
    text: []const u8 = "",

    /// The absent state when `v` is null, otherwise the present text.
    pub fn of(v: ?[]const u8) Value {
        return if (v) |t| .{ .present = true, .text = t } else .{ .present = false };
    }

    /// Whether both are absent, or both are present with the same text.
    pub fn eql(x: Value, y: Value) bool {
        if (x.present != y.present) return false;
        if (!x.present) return true;
        return std.mem.eql(u8, x.text, y.text);
    }
};

/// One recorded name with its value before and after the env lines.
pub const Entry = struct {
    name: []const u8,
    original: Value,
    applied: Value,
};

/// What `env --undo` does with one recorded name.
pub const Decision = enum { restore, keep };

/// Restore a name only when its current value still equals the applied value.
pub fn decide(entry: Entry, current: Value) Decision {
    return if (current.eql(entry.applied)) .restore else .keep;
}

/// Whether `name` is a shell identifier that `export` and `unset` accept.
pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |ch, i| switch (ch) {
        'A'...'Z', 'a'...'z', '_' => {},
        '0'...'9' => if (i == 0) return false,
        else => return false,
    };
    return true;
}

fn hexEncode(a: Allocator, text: []const u8) Allocator.Error![]u8 {
    const digits = "0123456789abcdef";
    const out = try a.alloc(u8, text.len * 2);
    for (text, 0..) |ch, i| {
        out[i * 2] = digits[ch >> 4];
        out[i * 2 + 1] = digits[ch & 15];
    }
    return out;
}

fn nibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        else => null,
    };
}

fn encodeValue(a: Allocator, out: *std.ArrayList(u8), v: Value) Allocator.Error!void {
    if (!v.present) {
        try out.append(a, 'u');
        return;
    }
    try out.append(a, 's');
    try out.appendSlice(a, try hexEncode(a, v.text));
}

fn decodeValue(a: Allocator, text: []const u8) Allocator.Error!?Value {
    if (std.mem.eql(u8, text, "u")) return .{ .present = false };
    if (text.len == 0 or text[0] != 's') return null;
    const body = text[1..];
    if (body.len % 2 != 0) return null;
    const out = try a.alloc(u8, body.len / 2);
    var i: usize = 0;
    while (i < body.len) : (i += 2) {
        const high = nibble(body[i]) orelse return null;
        const low = nibble(body[i + 1]) orelse return null;
        const byte = high * 16 + low;
        if (byte == 0) return null;
        out[i / 2] = byte;
    }
    return .{ .present = true, .text = out };
}

/// The text of `EB_LOCAL_UNDO` for `entries`.
pub fn encode(a: Allocator, entries: []const Entry) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, header);
    for (entries) |e| {
        try out.append(a, '\n');
        try out.appendSlice(a, e.name);
        try out.append(a, ':');
        try encodeValue(a, &out, e.original);
        try out.append(a, ':');
        try encodeValue(a, &out, e.applied);
    }
    return out.items;
}

/// The entries of an `EB_LOCAL_UNDO` text, or null when the text is not a record.
pub fn decode(a: Allocator, text: []const u8) Allocator.Error!?[]Entry {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return null;
    if (!std.mem.eql(u8, first, header)) return null;
    var out: std.ArrayList(Entry) = .empty;
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, ':');
        const name = parts.next() orelse return null;
        const orig = parts.next() orelse return null;
        const appl = parts.next() orelse return null;
        if (parts.next() != null) return null;
        if (!validName(name) or std.mem.eql(u8, name, undo_name)) return null;
        for (out.items) |seen| if (std.mem.eql(u8, seen.name, name)) return null;
        const original = (try decodeValue(a, orig)) orelse return null;
        const applied = (try decodeValue(a, appl)) orelse return null;
        try out.append(a, .{ .name = name, .original = original, .applied = applied });
    }
    return out.items;
}

fn find(entries: []const Entry, name: []const u8) ?Entry {
    for (entries) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

fn lessEntry(_: void, x: Entry, y: Entry) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}

/// The record for one env change from `before` to `after`.
/// `prior` is an earlier record still in the shell. A name that record
/// holds keeps its earlier original while `before` still equals that
/// record's applied value. `skip` names are never recorded.
pub fn record(
    a: Allocator,
    before: *const std.process.Environ.Map,
    after: *const std.process.Environ.Map,
    prior: []const Entry,
    skip: *const fn ([]const u8) bool,
) Allocator.Error![]Entry {
    var names: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (before.keys()) |k| {
        if (seen.contains(k)) continue;
        try seen.put(a, k, {});
        try names.append(a, k);
    }
    for (after.keys()) |k| {
        if (seen.contains(k)) continue;
        try seen.put(a, k, {});
        try names.append(a, k);
    }
    for (prior) |e| {
        if (seen.contains(e.name)) continue;
        try seen.put(a, e.name, {});
        try names.append(a, e.name);
    }
    var out: std.ArrayList(Entry) = .empty;
    for (names.items) |name| {
        if (!validName(name) or std.mem.eql(u8, name, undo_name) or skip(name)) continue;
        const now = Value.of(before.get(name));
        const applied = Value.of(after.get(name));
        var original = now;
        if (find(prior, name)) |old| {
            if (now.eql(old.applied)) original = old.original;
        }
        if (original.eql(applied)) continue;
        try out.append(a, .{ .name = name, .original = original, .applied = applied });
    }
    std.mem.sort(Entry, out.items, {}, lessEntry);
    return out.items;
}

/// The entries of `env -0` bytes as a map.
pub fn mapOfEnv0(a: Allocator, env0: []const u8) Allocator.Error!std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(a);
    var it = std.mem.splitScalar(u8, env0, 0);
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (eq == 0) continue;
        try map.put(entry[0..eq], entry[eq + 1 ..]);
    }
    return map;
}

fn noSkip(_: []const u8) bool {
    return false;
}

test "a record round-trips unset, empty and set values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]Entry{
        .{ .name = "PATH", .original = .{ .present = true, .text = "/a:/b" }, .applied = .{ .present = true, .text = "/x:/a:/b" } },
        .{ .name = "EMPTY", .original = .{ .present = true, .text = "" }, .applied = .{ .present = false } },
        .{ .name = "NEW", .original = .{ .present = false }, .applied = .{ .present = true, .text = "it's\n" } },
    };
    const text = try encode(a, &entries);
    const back = (try decode(a, text)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), back.len);
    for (entries, back) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expect(want.original.eql(got.original));
        try std.testing.expect(want.applied.eql(got.applied));
    }
}

test "a malformed record is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try decode(a, "")) == null);
    try std.testing.expect((try decode(a, "eb-local-undo-v2")) == null);
    try std.testing.expect((try decode(a, "eb-local-undo-v1\nPATH:u")) == null);
    try std.testing.expect((try decode(a, "eb-local-undo-v1\nPATH:s0:u")) == null);
    try std.testing.expect((try decode(a, "eb-local-undo-v1\nPATH:s00:u")) == null);
    try std.testing.expect((try decode(a, "eb-local-undo-v1\n1PATH:u:u")) == null);
    try std.testing.expect((try decode(a, "eb-local-undo-v1\nEB_LOCAL_UNDO:u:u")) == null);
    try std.testing.expect((try decode(a, "eb-local-undo-v1\nA:u:u\nA:u:u")) == null);
    const ok = (try decode(a, "eb-local-undo-v1")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), ok.len);
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName("1PATH"));
    try std.testing.expect(!validName("R_LIBS_A.B"));
    try std.testing.expect(validName("PATH"));
    try std.testing.expect(validName("npm_package_config_node_gyp_nodedir"));
}

test "undo restores only a value that still equals the applied value" {
    const e: Entry = .{ .name = "X", .original = .{ .present = true, .text = "old" }, .applied = .{ .present = true, .text = "new" } };
    try std.testing.expectEqual(Decision.restore, decide(e, .{ .present = true, .text = "new" }));
    try std.testing.expectEqual(Decision.keep, decide(e, .{ .present = true, .text = "mine" }));
    try std.testing.expectEqual(Decision.keep, decide(e, .{ .present = false }));
    try std.testing.expectEqual(Decision.keep, decide(e, .{ .present = true, .text = "old" }));
    const gone: Entry = .{ .name = "Y", .original = .{ .present = true, .text = "was" }, .applied = .{ .present = false } };
    try std.testing.expectEqual(Decision.restore, decide(gone, .{ .present = false }));
    try std.testing.expectEqual(Decision.keep, decide(gone, .{ .present = true, .text = "" }));
}

test "record keeps the changed names and merges an earlier record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var before: std.process.Environ.Map = .init(a);
    try before.put("PATH", "/bin");
    try before.put("SAME", "1");
    try before.put("DROP", "d");
    var after: std.process.Environ.Map = .init(a);
    try after.put("PATH", "/eessi:/bin");
    try after.put("SAME", "1");
    try after.put("EESSI_VERSION", "2026.06");
    const first = try record(a, &before, &after, &.{}, noSkip);
    try std.testing.expectEqual(@as(usize, 3), first.len);
    try std.testing.expectEqualStrings("DROP", first[0].name);
    try std.testing.expect(!first[0].applied.present);
    try std.testing.expectEqualStrings("EESSI_VERSION", first[1].name);
    try std.testing.expect(!first[1].original.present);
    try std.testing.expectEqualStrings("PATH", first[2].name);

    var later: std.process.Environ.Map = .init(a);
    try later.put("PATH", "/eessi:/bin");
    try later.put("SAME", "1");
    try later.put("EESSI_VERSION", "mine");
    var next: std.process.Environ.Map = .init(a);
    try next.put("PATH", "/eessi2:/bin");
    try next.put("SAME", "1");
    try next.put("EESSI_VERSION", "2026.06");
    const second = try record(a, &later, &next, first, noSkip);
    const path = find(second, "PATH") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/bin", path.original.text);
    try std.testing.expectEqualStrings("/eessi2:/bin", path.applied.text);
    const ver = find(second, "EESSI_VERSION") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("mine", ver.original.text);
    const drop = find(second, "DROP") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("d", drop.original.text);
}
