//! The rewrite table of the loader hook: lines of `BASE_DIR<TAB>FORWARDER_DIR`.
//!
//! `eb-local forward-map` writes the table and the hook in
//! `forward_hook.zig` reads it, so the format has one parser. Nothing here
//! allocates on the read side: the hook has no heap and no C library. A table
//! that is too large or has one malformed line is no table at all, because a
//! hook that guesses can send a load to the wrong file.

const std = @import("std");

/// The largest table file the hook reads, in bytes.
pub const max_bytes: usize = 64 * 1024;
/// The most rows a table holds.
pub const max_entries: usize = 256;
/// The longest path a row names and the hook returns, with its final NUL.
pub const max_path: usize = 4096;
/// The first line `render` writes.
pub const header = "# eb-local forward-map 1";
/// The comment that names the CPU target a table is restricted to.
pub const target_key = "# target: ";
/// The name of the table beside the hook library.
pub const file_name = "forward.map";
/// The variable that names another table.
pub const env_name = "EB_LOCAL_FORWARD_MAP";

/// One row: a candidate path at or below `from` is looked up below `to`.
pub const Entry = struct { from: []const u8, to: []const u8 };

/// Why a text is not a table.
pub const ParseError = error{ TooLarge, TooMany, Malformed };

/// A parsed table. The rows are slices of the text given to `parse`.
pub const Table = struct {
    entries: [max_entries]Entry = undefined,
    len: usize = 0,

    /// The rows.
    pub fn rows(t: *const Table) []const Entry {
        return t.entries[0..t.len];
    }

    /// `name` with the first matching `from` replaced by its `to`, written to
    /// `out` with a final NUL, or null when no row matches or the result does
    /// not fit. A row matches at a path component boundary only:
    /// `/x/GSL/2.8` matches `/x/GSL/2.8` and `/x/GSL/2.8/lib/libgsl.so`, not
    /// `/x/GSL/2.80`.
    pub fn rewrite(t: *const Table, name: []const u8, out: []u8) ?[:0]const u8 {
        for (t.rows()) |e| {
            if (!covers(e.from, name)) continue;
            const rest = name[e.from.len..];
            const n = e.to.len + rest.len;
            if (n + 1 > out.len) return null;
            @memcpy(out[0..e.to.len], e.to);
            @memcpy(out[e.to.len..n], rest);
            out[n] = 0;
            return out[0..n :0];
        }
        return null;
    }
};

/// True when `path` has a `.` or `..` component.
fn hasDotComponent(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return true;
    return false;
}

/// True when `path` is `dir` or a path below it, and neither has `.` or `..`.
pub fn covers(dir: []const u8, path: []const u8) bool {
    if (hasDotComponent(path) or hasDotComponent(dir)) return false;
    if (path.len < dir.len) return false;
    if (!std.mem.eql(u8, path[0..dir.len], dir)) return false;
    return path.len == dir.len or path[dir.len] == '/';
}

/// A path a row can name: absolute, not `/`, no final slash, shorter than
/// `max_path`, and free of the bytes that end a field or a line.
pub fn usable(path: []const u8) bool {
    if (path.len < 2 or path.len >= max_path) return false;
    if (path[0] != '/' or path[path.len - 1] == '/') return false;
    if (hasDotComponent(path)) return false;
    for (path) |ch| if (ch == '\t' or ch == '\n' or ch == '\r' or ch == 0) return false;
    return true;
}

/// Read `text` into `table`. Empty lines and lines that start with `#` are
/// skipped; every other line is `FROM<TAB>TO` with two usable paths. On an
/// error the table is empty.
pub fn parse(text: []const u8, table: *Table) ParseError!void {
    table.len = 0;
    errdefer table.len = 0;
    if (text.len > max_bytes) return error.TooLarge;
    var at: usize = 0;
    while (at < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
        const line = text[at..end];
        at = end + 1;
        if (line.len == 0 or line[0] == '#') continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.Malformed;
        const from = line[0..tab];
        const to = line[tab + 1 ..];
        if (!usable(from) or !usable(to)) return error.Malformed;
        if (table.len == max_entries) return error.TooMany;
        table.entries[table.len] = .{ .from = from, .to = to };
        table.len += 1;
    }
}

/// The CPU target a table text says it is restricted to, or null.
pub fn targetOf(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] != '#') return null;
        if (std.mem.startsWith(u8, line, target_key)) return line[target_key.len..];
    }
    return null;
}

/// The text of a table: the header, the target when the table is restricted
/// to one, and a line per row. The rows are written as given; `fits` says
/// whether the hook accepts the result.
pub fn render(a: std.mem.Allocator, rows: []const Entry, target: ?[]const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, header ++ "\n");
    if (target) |t| {
        try out.appendSlice(a, target_key);
        try out.appendSlice(a, t);
        try out.append(a, '\n');
    }
    for (rows) |e| {
        try out.appendSlice(a, e.from);
        try out.append(a, '\t');
        try out.appendSlice(a, e.to);
        try out.append(a, '\n');
    }
    return out.items;
}

/// The hook accepts `text`: it parses, within the size and row limits.
pub fn fits(text: []const u8) bool {
    // A table is 8 KiB of slices; a caller on a small stack holds its own.
    const S = struct {
        var scratch: Table = .{};
    };
    parse(text, &S.scratch) catch return false;
    return true;
}

const testing = std.testing;

fn parsed(text: []const u8) ParseError!Table {
    var t: Table = .{};
    try parse(text, &t);
    return t;
}

test "render and parse agree, comments and the target line included" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_]Entry{
        .{ .from = "/cvmfs/repo/software/GSL/2.8", .to = "/project/mygroup/eb-overlay/software/GSL/2.8" },
        .{ .from = "/cvmfs/repo/software/zlib/1.3.1", .to = "/project/mygroup/eb-overlay/software/zlib/1.3.1" },
    };
    const text = try render(a, &rows, "x86_64/amd/zen4");
    try testing.expect(std.mem.startsWith(u8, text, header ++ "\n# target: x86_64/amd/zen4\n"));
    try testing.expectEqualStrings("x86_64/amd/zen4", targetOf(text).?);
    const t = try parsed(text);
    try testing.expectEqual(@as(usize, 2), t.len);
    try testing.expectEqualStrings(rows[1].from, t.rows()[1].from);
    try testing.expectEqualStrings(rows[1].to, t.rows()[1].to);
    try testing.expect(fits(text));
    const plain = try render(a, &rows, null);
    try testing.expect(targetOf(plain) == null);
    try testing.expectEqual(@as(usize, 0), (try parsed(header ++ "\n\n")).len);
}

test "a row matches at a path component boundary" {
    const t = try parsed("/x/GSL/2.8\t/y/GSL/2.8\n");
    var out: [max_path]u8 = undefined;
    try testing.expectEqualStrings("/y/GSL/2.8/lib/libgsl.so.28", t.rewrite("/x/GSL/2.8/lib/libgsl.so.28", &out).?);
    try testing.expectEqualStrings("/y/GSL/2.8", t.rewrite("/x/GSL/2.8", &out).?);
    try testing.expect(t.rewrite("/x/GSL/2.80/lib/libgsl.so.28", &out) == null);
    try testing.expect(t.rewrite("/x/GSL/2.8.1", &out) == null);
    try testing.expect(t.rewrite("/x/GSL/2.", &out) == null);
    try testing.expect(t.rewrite("libgsl.so.28", &out) == null);
    try testing.expect(t.rewrite("", &out) == null);
}

test "the first matching row wins and the result ends with a NUL" {
    const t = try parsed("/x/a/1\t/first\n/x/a/1\t/second\n");
    var out: [32]u8 = @splat('!');
    const got = t.rewrite("/x/a/1/f", &out).?;
    try testing.expectEqualStrings("/first/f", got);
    try testing.expectEqual(@as(u8, 0), out[got.len]);
}

test "a result that does not fit is no rewrite" {
    const t = try parsed("/x\t/a/longer/directory\n");
    var small: [24]u8 = undefined;
    try testing.expectEqualStrings("/a/longer/directory/f", t.rewrite("/x/f", &small).?);
    // 23 bytes and the NUL fill the 24; 24 bytes and the NUL do not fit.
    try testing.expectEqualStrings("/a/longer/directory/fg", t.rewrite("/x/fg", &small).?);
    try testing.expectEqualStrings("/a/longer/directory/fgh", t.rewrite("/x/fgh", &small).?);
    try testing.expect(t.rewrite("/x/fghi", &small) == null);
}

test "a malformed line empties the table" {
    const bad = [_][]const u8{
        "/x/a\t/y/a\nno-tab-here\n",
        "/x/a\t/y/a\nrelative\t/y/b\n",
        "/x/a\t/y/a\n/x/b\trelative\n",
        "/x/a\t/y/a\n/x/b\t/y/b\t/z\n",
        "/x/a\t/y/a\n/x/b/\t/y/b\n",
        "/x/a\t/y/a\n/\t/y/b\n",
        "/x/a\t/y/a\n/x/b\t\n",
        "/x/a\t/y/a\r\n",
        "/x/a\t/y/\x00a\n",
        " /x/a\t/y/a\n",
    };
    for (bad) |text| {
        var t: Table = .{};
        t.len = 7;
        try testing.expectError(error.Malformed, parse(text, &t));
        try testing.expectEqual(@as(usize, 0), t.len);
        try testing.expect(!fits(text));
    }
}

test "an oversized table is no table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var many: std.ArrayList(Entry) = .empty;
    for (0..max_entries + 1) |n| try many.append(a, .{
        .from = try std.fmt.allocPrint(a, "/x/m/{d}", .{n}),
        .to = try std.fmt.allocPrint(a, "/y/m/{d}", .{n}),
    });
    try testing.expectEqual(max_entries, (try parsed(try render(a, many.items[0..max_entries], null))).len);
    try testing.expectError(error.TooMany, parsed(try render(a, many.items, null)));
    try testing.expect(!fits(try render(a, many.items, null)));

    const big = try a.alloc(u8, max_bytes + 1);
    @memset(big, '\n');
    try testing.expectError(error.TooLarge, parsed(big));
    try testing.expectEqual(@as(usize, 0), (try parsed(big[0..max_bytes])).len);

    const long = try a.alloc(u8, max_path);
    @memset(long, 'p');
    long[0] = '/';
    try testing.expect(!usable(long));
    try testing.expect(usable(long[0 .. max_path - 1]));
    try testing.expectError(error.Malformed, parsed(try std.fmt.allocPrint(a, "{s}\t/y\n", .{long})));
}
