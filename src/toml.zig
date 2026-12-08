//! The part of TOML 1.0 that eb-local's configuration uses: tables
//! (`[a.b]`), dotted keys, basic and literal strings, integers, booleans and
//! arrays, which may span lines. Floats, dates, inline tables and arrays of
//! tables are refused by name rather than misread. A duplicate key, a table
//! defined twice, or a key used both as a value and as a table is an error
//! naming its line.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// A value as the file wrote it: one of the kinds this parser accepts.
pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    boolean: bool,
    array: []const Value,
    table: *Table,

    /// The kind of `v` with its article, as an error message names it:
    /// "a string", "an integer".
    pub fn kindName(v: Value) []const u8 {
        return switch (v) {
            .string => "a string",
            .int => "an integer",
            .boolean => "a boolean",
            .array => "an array",
            .table => "a table",
        };
    }
};

/// One key of a table, its value, and the line that set it.
pub const Entry = struct {
    key: []const u8,
    value: Value,
    line: usize,
};

/// A table's keys in the order the file gives them.
pub const Table = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Defined by a `[header]` (not only implied by a dotted name).
    explicit: bool = false,
    /// Defined via dotted keys (cannot be reopened by `[header]`).
    dotted: bool = false,
    line: usize = 0,

    /// The entry for `key`, or null when the table has none.
    pub fn get(t: *const Table, key: []const u8) ?*const Entry {
        for (t.entries.items) |*e| if (std.mem.eql(u8, e.key, key)) return e;
        return null;
    }

    fn getMut(t: *Table, key: []const u8) ?*Entry {
        for (t.entries.items) |*e| if (std.mem.eql(u8, e.key, key)) return e;
        return null;
    }
};

/// Where and why the text is not accepted.
pub const Diagnostic = struct {
    line: usize = 0,
    message: []const u8 = "",
};

/// `error.Invalid` when the text is not accepted, with the line and reason
/// in the `Diagnostic`.
pub const Error = error{Invalid} || Allocator.Error;

/// Deepest nesting of arrays accepted.
pub const max_depth = 32;
/// Most keys and array items, counted together, one file may hold.
pub const max_entries = 10_000;

const Parser = struct {
    a: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    diag: *Diagnostic,
    depth: usize = 0,
    entries: usize = 0,

    /// A configuration file has no use for more; a bigger one is a mistake.
    fn count(p: *Parser) Error!void {
        p.entries += 1;
        if (p.entries > max_entries) return p.fail("more than {d} keys and array items", .{max_entries});
    }

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        p.diag.* = .{ .line = p.line, .message = try std.fmt.allocPrint(p.a, fmt, args) };
        return error.Invalid;
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    fn skipSpace(p: *Parser) void {
        while (p.peek()) |c| {
            if (c != ' ' and c != '\t') break;
            p.pos += 1;
        }
    }

    /// A control byte the reader refuses in a string or a comment. Tab is allowed.
    fn controlChar(c: u8) bool {
        return std.ascii.isControl(c) and c != '\t';
    }

    /// A `#` comment runs to the end of the line. Tab is allowed. A bare
    /// carriage return, the delete character, or any other control byte is
    /// refused. A carriage return followed by a line feed stays for the caller.
    fn skipComment(p: *Parser) Error!void {
        if (p.peek() != '#') return;
        while (p.peek()) |c| {
            if (c == '\n') return;
            if (c == '\r' and p.pos + 1 < p.src.len and p.src[p.pos + 1] == '\n') return;
            if (controlChar(c)) return p.fail("a control character is in a comment", .{});
            p.pos += 1;
        }
    }

    /// The rest of the line holds nothing but blanks and a comment.
    fn endOfLine(p: *Parser) Error!void {
        p.skipSpace();
        try p.skipComment();
        if (p.peek()) |c| {
            if (c == '\r' and p.pos + 1 < p.src.len and p.src[p.pos + 1] == '\n') {
                p.pos += 2;
            } else if (c == '\n') {
                p.pos += 1;
            } else {
                return p.fail("unexpected '{c}' after the value", .{c});
            }
            p.line += 1;
        }
    }

    /// Blanks, comments and newlines, inside an array.
    fn skipWhitespaceAndNewlines(p: *Parser) Error!void {
        while (p.peek()) |c| {
            switch (c) {
                ' ', '\t', '\r' => p.pos += 1,
                '\n' => {
                    p.pos += 1;
                    p.line += 1;
                },
                '#' => try p.skipComment(),
                else => return,
            }
        }
    }

    fn bareKeyChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
    }

    /// One part of a key: bare, or a basic or literal string.
    fn keyPart(p: *Parser) Error![]const u8 {
        p.skipSpace();
        const c = p.peek() orelse return p.fail("a key is missing", .{});
        if (c == '"') return p.basicString(false);
        if (c == '\'') return p.literalString();
        const start = p.pos;
        while (p.peek()) |d| {
            if (!bareKeyChar(d)) break;
            p.pos += 1;
        }
        if (p.pos == start) {
            if (c >= 0x80 or c < 0x20 or c == 0x7f) return p.fail("byte 0x{x:0>2} cannot start a key", .{c});
            return p.fail("'{c}' cannot start a key", .{c});
        }
        return p.src[start..p.pos];
    }

    /// A dotted key: one or more parts joined by '.'.
    fn key(p: *Parser) Error![]const []const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        try parts.append(p.a, try p.keyPart());
        while (true) {
            p.skipSpace();
            if (p.peek() != '.') break;
            p.pos += 1;
            try parts.append(p.a, try p.keyPart());
        }
        return parts.items;
    }

    fn skipLineEndingBackslash(p: *Parser) bool {
        var look = p.pos;
        while (look < p.src.len and (p.src[look] == ' ' or p.src[look] == '\t')) look += 1;
        if (look < p.src.len and p.src[look] == '\r' and look + 1 < p.src.len and p.src[look + 1] == '\n') {
            look += 2;
        } else if (look < p.src.len and p.src[look] == '\n') {
            look += 1;
        } else {
            return false;
        }
        p.pos = look;
        p.line += 1;
        while (p.pos < p.src.len) {
            const c = p.src[p.pos];
            if (c == ' ' or c == '\t') {
                p.pos += 1;
            } else if (c == '\n') {
                p.pos += 1;
                p.line += 1;
            } else if (c == '\r' and p.pos + 1 < p.src.len and p.src[p.pos + 1] == '\n') {
                p.pos += 2;
                p.line += 1;
            } else {
                break;
            }
        }
        return true;
    }

    fn basicString(p: *Parser, allow_multiline: bool) Error![]const u8 {
        p.pos += 1; // opening quote
        const multiline = p.pos + 1 < p.src.len and p.src[p.pos] == '"' and p.src[p.pos + 1] == '"';
        if (multiline) {
            if (!allow_multiline) return p.fail("multi-line strings are not supported", .{});
            p.pos += 2;
            // TOML 1.0 trims a single newline immediately after opening `"""`.
            if (p.peek() == '\r' and p.pos + 1 < p.src.len and p.src[p.pos + 1] == '\n') {
                p.pos += 2;
                p.line += 1;
            } else if (p.peek() == '\n') {
                p.pos += 1;
                p.line += 1;
            }
        }
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            const c = p.peek() orelse return p.fail("a string is not closed", .{});
            p.pos += 1;
            switch (c) {
                '"' => {
                    if (!multiline) return out.items;
                    var extra: usize = 0;
                    while (p.peek() == '"' and extra < 5) : (extra += 1) p.pos += 1;
                    const total = 1 + extra;
                    if (total < 3) {
                        try out.appendNTimes(p.a, '"', total);
                    } else if (total <= 5) {
                        try out.appendNTimes(p.a, '"', total - 3);
                        return out.items;
                    } else {
                        return p.fail("too many quotes in a multi-line string", .{});
                    }
                },
                '\n' => {
                    if (!multiline) return p.fail("a string is not closed on its line", .{});
                    try out.append(p.a, '\n');
                    p.line += 1;
                },
                '\r' => {
                    if (p.peek() == '\n') {
                        if (multiline) {
                            p.pos += 1;
                            try out.appendSlice(p.a, "\r\n");
                            p.line += 1;
                        } else {
                            return p.fail("a string is not closed on its line", .{});
                        }
                    } else {
                        return p.fail("a control character is in a string", .{});
                    }
                },
                '\\' => {
                    if (multiline and p.skipLineEndingBackslash()) continue;
                    const e = p.peek() orelse return p.fail("a string is not closed", .{});
                    p.pos += 1;
                    switch (e) {
                        '"' => try out.append(p.a, '"'),
                        '\\' => try out.append(p.a, '\\'),
                        'n' => try out.append(p.a, '\n'),
                        't' => try out.append(p.a, '\t'),
                        'r' => try out.append(p.a, '\r'),
                        'b' => try out.append(p.a, 0x08),
                        'f' => try out.append(p.a, 0x0c),
                        'u', 'U' => {
                            const n: usize = if (e == 'u') 4 else 8;
                            if (p.pos + n > p.src.len) return p.fail("a \\{c} escape is cut short", .{e});
                            const digits = p.src[p.pos .. p.pos + n];
                            for (digits) |hd| if (!std.ascii.isHex(hd)) return p.fail("a \\{c} escape is not hexadecimal", .{e});
                            const cp = std.fmt.parseInt(u21, digits, 16) catch
                                return p.fail("a \\{c} escape is not hexadecimal", .{e});
                            p.pos += n;
                            var buf: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(cp, &buf) catch
                                return p.fail("\\{c} names no Unicode scalar value", .{e});
                            try out.appendSlice(p.a, buf[0..len]);
                        },
                        else => return p.fail("'\\{c}' is not an escape TOML knows", .{e}),
                    }
                },
                else => {
                    if (controlChar(c)) return p.fail("a control character is in a string", .{});
                    try out.append(p.a, c);
                },
            }
        }
    }

    fn literalString(p: *Parser) Error![]const u8 {
        p.pos += 1;
        if (p.pos + 1 < p.src.len and p.src[p.pos] == '\'' and p.src[p.pos + 1] == '\'')
            return p.fail("multi-line strings are not supported", .{});
        const start = p.pos;
        while (true) {
            const c = p.peek() orelse return p.fail("a string is not closed", .{});
            if (c == '\'') {
                p.pos += 1;
                return p.src[start .. p.pos - 1];
            }
            if (c == '\n') return p.fail("a string is not closed on its line", .{});
            if (c == '\r' and p.pos + 1 < p.src.len and p.src[p.pos + 1] == '\n') return p.fail("a string is not closed on its line", .{});
            if (controlChar(c)) return p.fail("a control character is in a string", .{});
            p.pos += 1;
        }
    }

    fn value(p: *Parser) Error!Value {
        p.skipSpace();
        const c = p.peek() orelse return p.fail("a value is missing", .{});
        switch (c) {
            '"' => return .{ .string = try p.basicString(true) },
            '\'' => return .{ .string = try p.literalString() },
            '[' => return p.array(),
            '{' => return p.fail("inline tables are not supported; use a [table]", .{}),
            else => {},
        }
        const start = p.pos;
        while (p.peek()) |d| {
            if (d == ' ' or d == '\t' or d == '\n' or d == '\r' or d == '#' or d == ',' or d == ']') break;
            p.pos += 1;
        }
        const word = p.src[start..p.pos];
        if (word.len == 0) return p.fail("a value is missing", .{});
        if (std.mem.eql(u8, word, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, word, "false")) return .{ .boolean = false };
        if (isInteger(word)) {
            return .{ .int = std.fmt.parseInt(i64, word, 10) catch return p.fail("{s} is out of range", .{word}) };
        }
        if (std.mem.indexOfAny(u8, word, ".eE") != null and std.mem.indexOfAny(u8, word, "0123456789") != null)
            return p.fail("{s}: floating-point values are not supported", .{word});
        if (std.mem.indexOfAny(u8, word, "-:") != null and word.len >= 8 and std.ascii.isDigit(word[0]))
            return p.fail("{s}: dates and times are not supported", .{word});
        return p.fail("{s} is not a value (strings are quoted)", .{word});
    }

    /// A TOML decimal integer: an optional sign, then one digit, or a
    /// non-zero digit followed by digits and single underscores. `1_000`
    /// is 1000. `_1`, `1_`, `1__0`, `01` and `0_1` are not integers.
    /// Hexadecimal, octal and binary forms stay unsupported.
    fn isInteger(word: []const u8) bool {
        var digits = word;
        if (digits.len > 0 and (digits[0] == '+' or digits[0] == '-')) digits = digits[1..];
        if (digits.len == 0) return false;
        if (digits.len == 1) return std.ascii.isDigit(digits[0]);
        // No leading zero, and an underscore sits between two digits.
        if (digits[0] == '0' or digits[0] == '_' or digits[digits.len - 1] == '_') return false;
        var underscore = false;
        for (digits) |d| {
            if (d == '_') {
                if (underscore) return false;
                underscore = true;
                continue;
            }
            if (!std.ascii.isDigit(d)) return false;
            underscore = false;
        }
        return true;
    }

    fn array(p: *Parser) Error!Value {
        p.pos += 1; // [
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > max_depth) return p.fail("arrays are nested more than {d} deep", .{max_depth});
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            try p.skipWhitespaceAndNewlines();
            if (p.peek() == ']') {
                p.pos += 1;
                return .{ .array = items.items };
            }
            try items.append(p.a, try p.value());
            try p.count();
            try p.skipWhitespaceAndNewlines();
            const c = p.peek() orelse return p.fail("an array is not closed", .{});
            if (c == ',') {
                p.pos += 1;
            } else if (c != ']') {
                return p.fail("'{c}' in an array: items are separated by commas", .{c});
            }
        }
    }

    /// The table a dotted path names below `root`, made when missing. A path
    /// through a value that is not a table, or adding dotted keys to a table
    /// already defined by `[header]`, is refused.
    fn descend(p: *Parser, root: *Table, path: []const []const u8, via_dotted: bool) Error!*Table {
        var t = root;
        for (path) |part| {
            if (t.getMut(part)) |e| {
                switch (e.value) {
                    .table => |sub| {
                        if (via_dotted and sub.explicit)
                            return p.fail("'{s}' is already a table (line {d})", .{ part, sub.line });
                        if (via_dotted) sub.dotted = true;
                        t = sub;
                    },
                    else => return p.fail("'{s}' is already {s} (line {d}), not a table", .{ part, e.value.kindName(), e.line }),
                }
            } else {
                const sub = try p.a.create(Table);
                sub.* = .{ .dotted = via_dotted, .line = p.line };
                try t.entries.append(p.a, .{ .key = part, .value = .{ .table = sub }, .line = p.line });
                t = sub;
            }
        }
        return t;
    }

    fn header(p: *Parser, root: *Table) Error!*Table {
        const line = p.line;
        p.pos += 1; // [
        if (p.peek() == '[') return p.fail("arrays of tables are not supported", .{});
        const path = try p.key();
        p.skipSpace();
        if (p.peek() != ']') return p.fail("a table header is not closed with ']'", .{});
        p.pos += 1;
        const parent = try p.descend(root, path[0 .. path.len - 1], false);
        const last = path[path.len - 1];
        const t: *Table = blk: {
            if (parent.getMut(last)) |e| {
                switch (e.value) {
                    .table => |t| {
                        if (t.explicit or t.dotted) return p.fail("table [{s}] is defined twice (first on line {d})", .{ joined(p.a, path), t.line });
                        t.explicit = true;
                        t.line = line;
                        break :blk t;
                    },
                    else => return p.fail("'{s}' is already {s} (line {d}), not a table", .{ last, e.value.kindName(), e.line }),
                }
            }
            const t = try p.a.create(Table);
            t.* = .{ .explicit = true, .line = line };
            try parent.entries.append(p.a, .{ .key = last, .value = .{ .table = t }, .line = line });
            break :blk t;
        };
        // Bookkeeping first, so an error above names this line.
        try p.endOfLine();
        return t;
    }

    fn keyValue(p: *Parser, current: *Table) Error!void {
        const path = try p.key();
        p.skipSpace();
        if (p.peek() != '=') return p.fail("'=' is missing after the key", .{});
        p.pos += 1;
        const line = p.line;
        const v = try p.value();
        // An array may span lines; the key's own line names the tables its
        // dotted path implies and any error about the key.
        const after = p.line;
        p.line = line;
        const parent = try p.descend(current, path[0 .. path.len - 1], true);
        const last = path[path.len - 1];
        if (parent.get(last)) |e|
            return p.fail("'{s}' is set twice (first on line {d})", .{ joined(p.a, path), e.line });
        try parent.entries.append(p.a, .{ .key = last, .value = v, .line = line });
        try p.count();
        p.line = after;
        try p.endOfLine();
    }
};

fn joined(a: Allocator, parts: []const []const u8) []const u8 {
    return std.mem.join(a, ".", parts) catch "?";
}

fn lineAtOffset(src: []const u8, offset: usize) usize {
    var line: usize = 1;
    for (src[0..offset]) |ch| if (ch == '\n') {
        line += 1;
    };
    return line;
}

fn invalidUtf8Offset(src: []const u8) ?usize {
    var i: usize = 0;
    while (i < src.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(src[i]) catch return i;
        if (i + seq_len > src.len) return i;
        _ = std.unicode.utf8Decode(src[i .. i + seq_len]) catch return i;
        i += seq_len;
    }
    return null;
}

/// Parse `src`. Everything is allocated with `a` (an arena is expected).
pub fn parse(a: Allocator, src: []const u8, diag: *Diagnostic) Error!*Table {
    const root = try a.create(Table);
    root.* = .{ .explicit = true };
    var p: Parser = .{ .a = a, .src = src, .diag = diag };
    if (std.mem.startsWith(u8, src, "\xef\xbb\xbf")) return p.fail("the file starts with a UTF-8 BOM", .{});
    if (std.mem.indexOfScalar(u8, src, 0)) |nul| {
        p.line = lineAtOffset(src, nul);
        return p.fail("the file holds a NUL byte", .{});
    }
    if (invalidUtf8Offset(src)) |bad| {
        p.line = lineAtOffset(src, bad);
        return p.fail("the file is not UTF-8", .{});
    }
    var current = root;
    while (p.pos < src.len) {
        p.skipSpace();
        const c = p.peek() orelse break;
        switch (c) {
            '\n' => {
                p.pos += 1;
                p.line += 1;
            },
            '\r', '#' => try p.endOfLine(),
            '[' => current = try p.header(root),
            else => try p.keyValue(current),
        }
    }
    return root;
}

// ---- tests ----------------------------------------------------------------

fn parseOk(a: Allocator, src: []const u8) !*Table {
    var d: Diagnostic = .{};
    return parse(a, src, &d) catch |e| {
        std.debug.print("unexpected error on line {d}: {s}\n", .{ d.line, d.message });
        return e;
    };
}

fn expectInvalid(src: []const u8, line: usize, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{};
    try std.testing.expectError(error.Invalid, parse(arena.allocator(), src, &d));
    std.testing.expectEqual(line, d.line) catch |e| {
        std.debug.print("message: {s}\n", .{d.message});
        return e;
    };
    if (std.mem.indexOf(u8, d.message, needle) == null) {
        std.debug.print("message '{s}' lacks '{s}'\n", .{ d.message, needle });
        return error.TestUnexpectedResult;
    }
}

test "tables, dotted keys, strings, integers, booleans and arrays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try parseOk(arena.allocator(),
        \\# site
        \\default_profile = "mine"   # comment
        \\[storage]
        \\node_local_root = "/local"
        \\shared_scratch = [
        \\  "/scratch", # one
        \\  '/work',
        \\]
        \\[profile.gpu]
        \\dev.modules = ["CUDA/13.3.0"]
        \\clean.logs_older_than_days = 7
        \\keep = true
        \\"quoted key" = "tab\there é"
    );
    try std.testing.expectEqualStrings("mine", t.get("default_profile").?.value.string);
    const storage = t.get("storage").?.value.table;
    try std.testing.expectEqualStrings("/local", storage.get("node_local_root").?.value.string);
    const scratch = storage.get("shared_scratch").?.value.array;
    try std.testing.expectEqual(@as(usize, 2), scratch.len);
    try std.testing.expectEqualStrings("/work", scratch[1].string);
    const gpu = t.get("profile").?.value.table.get("gpu").?.value.table;
    try std.testing.expectEqualStrings("CUDA/13.3.0", gpu.get("dev").?.value.table.get("modules").?.value.array[0].string);
    try std.testing.expectEqual(@as(i64, 7), gpu.get("clean").?.value.table.get("logs_older_than_days").?.value.int);
    const grouped = try parseOk(arena.allocator(), "a = 1_000\nb = +1_2_3\nc = -1_000\nd = 0\ne = +0\nf = -0\n");
    try std.testing.expectEqual(@as(i64, 1000), grouped.get("a").?.value.int);
    try std.testing.expectEqual(@as(i64, 123), grouped.get("b").?.value.int);
    try std.testing.expectEqual(@as(i64, -1000), grouped.get("c").?.value.int);
    try std.testing.expectEqual(@as(i64, 0), grouped.get("d").?.value.int);
    try std.testing.expectEqual(@as(i64, 0), grouped.get("e").?.value.int);
    try std.testing.expectEqual(@as(i64, 0), grouped.get("f").?.value.int);
    try std.testing.expect(gpu.get("keep").?.value.boolean);
    try std.testing.expectEqualStrings("tab\there \u{e9}", gpu.get("quoted key").?.value.string);
    try std.testing.expectEqual(@as(usize, 10), gpu.get("dev").?.line);
}

test "every refusal names its line" {
    try expectInvalid("a = 1\na = 2\n", 2, "set twice (first on line 1)");
    try expectInvalid("[a]\nx = 1\n[a]\n", 3, "defined twice");
    try expectInvalid("a = 1\n[a]\n", 2, "already an integer");
    try expectInvalid("a.b = 1\na.b.c = 2\n", 2, "not a table");
    try expectInvalid("x = 1.5\n", 1, "floating-point");
    try expectInvalid("x = 2026-11-14\n", 1, "dates");
    try expectInvalid("x = { a = 1 }\n", 1, "inline tables");
    try expectInvalid("[[x]]\n", 1, "arrays of tables");
    try expectInvalid("x = bare\n", 1, "strings are quoted");
    try expectInvalid("x = \"open\n", 1, "not closed");
    try expectInvalid("x = \"a\\q\"\n", 1, "escape");
    try expectInvalid("x = \"\\u+041\"\n", 1, "not hexadecimal");
    try expectInvalid("x = \"\\u0_41\"\n", 1, "not hexadecimal");
    try expectInvalid("x = 1 2\n", 1, "after the value");
    try expectInvalid("ok = 1\nx = [1 2]\n", 2, "commas");
    try expectInvalid("x = 012\n", 1, "not a value");
    try expectInvalid("x = 1_\n", 1, "not a value");
    try expectInvalid("x = _1\n", 1, "not a value");
    try expectInvalid("x = 1__0\n", 1, "not a value");
    try expectInvalid("x = 0_1\n", 1, "not a value");
    try expectInvalid("x = +\n", 1, "not a value");
    try expectInvalid("x = 99999999999999999999\n", 1, "out of range");
    try expectInvalid("= 1\n", 1, "cannot start a key");
    try expectInvalid("x = '''a'''\n", 1, "multi-line");
    try expectInvalid("x = \"a\x01\"\n", 1, "control character");
    try expectInvalid("x = \"a\x7f\"\n", 1, "control character");
    try expectInvalid("x = 'a\x7f'\n", 1, "control character");
    try expectInvalid("x = 1\x00\n", 1, "NUL");
    try expectInvalid("x = [[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]\n", 1, "nested");
    try expectInvalid("a.b = 1\n[a]\nc = 2\n", 2, "defined twice");
    try expectInvalid("[a]\nb.c = 1\n[a.b]\nd = 2\n", 3, "defined twice");
    try expectInvalid("[a.b]\nx = 1\n[a]\nb.y = 2\n", 4, "already a table");
}

test "an empty file and a file of comments are empty tables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try parseOk(arena.allocator(), "")).entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), (try parseOk(arena.allocator(), "# x\n\n  # y\r\n")).entries.items.len);
}

test "multi-line basic strings follow TOML 1.0 newline and backslash rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try parseOk(
        a,
        "a = \"\"\"\nline1\nline2\n\"\"\"\n" ++
            "b = \"\"\"hello \\\n   \tworld\"\"\"\n" ++
            "c = \"\"\"a \"b\" \"\"c\"\"\"\"\"\n" ++
            "d = \"\"\"\r\nkept\r\n\"\"\"\n" ++
            "after = 42\n",
    );
    try std.testing.expectEqualStrings("line1\nline2\n", t.get("a").?.value.string);
    try std.testing.expectEqualStrings("hello world", t.get("b").?.value.string);
    try std.testing.expectEqualStrings("a \"b\" \"\"c\"\"", t.get("c").?.value.string);
    try std.testing.expectEqualStrings("kept\r\n", t.get("d").?.value.string);
    try std.testing.expectEqual(@as(i64, 42), t.get("after").?.value.int);
    try std.testing.expectEqual(@as(usize, 11), t.get("after").?.line);

    try expectInvalid("x = \"\"\"too\"\"\"\"\"\"many\"\"\"\n", 1, "too many quotes");
    try expectInvalid("x = \"\"\"unclosed\n", 2, "not closed");
    try expectInvalid("x = \"\"\"bad\rline\"\"\"\n", 1, "control character");
    try expectInvalid("\"\"\"k\"\"\" = 1\n", 1, "multi-line");
}

test "a control character in a comment is refused on its line" {
    // A bare carriage return is not a newline. It must not hide the next key.
    try expectInvalid("# note\rprefix = \"/tmp\"\n", 1, "control character");
    try expectInvalid("prefix = \"/tmp\" # note\rscratch = \"/work\"\n", 1, "control character");
    try expectInvalid("prefix = \"/tmp\" # note\x7f\n", 1, "control character");
    try expectInvalid("prefix = \"/tmp\"\n#\x01\n", 2, "control character");
    try expectInvalid("a = [\n1, # \x1f\n2,\n]\n", 2, "control character");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const crlf = try parseOk(a, "prefix = \"/tmp\" # note\r\nscratch = \"/work\"\n");
    try std.testing.expectEqualStrings("/tmp", crlf.get("prefix").?.value.string);
    try std.testing.expectEqualStrings("/work", crlf.get("scratch").?.value.string);
    const tab = try parseOk(a, "a = 1 #\tstill a comment\nb = 2\n");
    try std.testing.expectEqual(@as(i64, 1), tab.get("a").?.value.int);
    try std.testing.expectEqual(@as(i64, 2), tab.get("b").?.value.int);
}

test "malformed BOM, CRLF unclosed strings, and later-line NUL or non-UTF-8 report exact lines" {
    try expectInvalid("\xef\xbb\xbfprefix = \"/tmp/p\"\n", 1, "UTF-8 BOM");
    try expectInvalid("a = 1\nb = 2\nc = 3\x00\n", 3, "NUL byte");
    try expectInvalid("a = 1\nb = 2\n# \xff\n", 3, "not UTF-8");
    try expectInvalid("a = \"unclosed\r\n", 1, "not closed on its line");
    try expectInvalid("a = 'unclosed\r\n", 1, "not closed on its line");
}

test "a control byte in a comment is rejected with its line, and CRLF still ends the comment" {
    // Vertical tab, form feed, and escape are controls. None of them ends the comment.
    try expectInvalid("a = 1\nb = 2\n# note\x0b\nc = 3\n", 3, "control character");
    try expectInvalid("#\x0c\n", 1, "control character");
    try expectInvalid("a = 1\n#\x1b keep\nb = 2\n", 2, "control character");
    // A bare carriage return must not hide the following key inside the comment.
    try expectInvalid("a = 1\n# note\rb = 2\n", 2, "control character");
    try expectInvalid("a = 1\n# note\x7f\nb = 2\n", 2, "control character");
    // The shared control check still rejects a control byte inside a string.
    try expectInvalid("a = \"bad\x01\"\n", 1, "control character");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const crlf = try parseOk(a, "a = 1\n# note\r\nb = 2\n");
    try std.testing.expectEqual(@as(i64, 1), crlf.get("a").?.value.int);
    try std.testing.expectEqual(@as(i64, 2), crlf.get("b").?.value.int);
    try std.testing.expectEqual(@as(usize, 3), crlf.get("b").?.line);
    const tab = try parseOk(a, "#\tkept\na = 4\n");
    try std.testing.expectEqual(@as(i64, 4), tab.get("a").?.value.int);
}
