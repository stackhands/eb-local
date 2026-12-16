//! The `eb-stack` program the overlay bump and plan tests execute.
//! It prints each argument on its own line and then exits 0.
//! The test double writes the files named by `--out`, `--hashes-out` and
//! `--easystack-out`.
//! Each hash line is the sha256 of the recipe file name, two spaces, and
//! that name.
//! `EB_STACK_DOUBLE_LOG`, when set, is a path that receives the same
//! argument text.

const std = @import("std");
const linux = std.os.linux;

pub fn main(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    const args = init.minimal.args.toSlice(a) catch return 1;
    var body: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        body.appendSlice(a, args[i]) catch return 1;
        body.append(a, '\n') catch return 1;
    }
    if (!writeFd(1, body.items)) return 1;
    if (isStackOrder(args) and flag(args, "--out") != null) {
        if (!writeOrder(a, init.io, args)) return 1;
    }
    if (init.environ_map.get("EB_STACK_DOUBLE_LOG")) |path| {
        if (!writeFile(init.io, path, body.items)) return 1;
    }
    return 0;
}

fn isStackOrder(args: []const []const u8) bool {
    var stack = false;
    var order = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "stack")) stack = true;
        if (std.mem.eql(u8, arg, "order")) order = true;
    }
    return stack and order;
}

fn flag(args: []const []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], name)) return args[i + 1];
    }
    return null;
}

fn writeOrder(a: std.mem.Allocator, io: std.Io, args: []const []const u8) bool {
    const ec = flag(args, "--easyconfigs") orelse return false;
    const out = flag(args, "--out") orelse return false;
    const hashes = flag(args, "--hashes-out") orelse return false;
    const easy = flag(args, "--easystack-out") orelse return false;
    const names = ebNames(a, io, ec) catch return false;
    var order: std.ArrayList(u8) = .empty;
    var hash_txt: std.ArrayList(u8) = .empty;
    var stack_yml: std.ArrayList(u8) = .empty;
    stack_yml.appendSlice(a, "easy_stack:\n") catch return false;
    for (names) |name| {
        order.appendSlice(a, name) catch return false;
        order.append(a, '\n') catch return false;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
        var hex: [64]u8 = undefined;
        const digits = "0123456789abcdef";
        for (digest, 0..) |byte, n| {
            hex[n * 2] = digits[byte >> 4];
            hex[n * 2 + 1] = digits[byte & 0xf];
        }
        hash_txt.appendSlice(a, &hex) catch return false;
        hash_txt.appendSlice(a, "  ") catch return false;
        hash_txt.appendSlice(a, name) catch return false;
        hash_txt.append(a, '\n') catch return false;
        stack_yml.appendSlice(a, "  - ") catch return false;
        stack_yml.appendSlice(a, name) catch return false;
        stack_yml.append(a, '\n') catch return false;
    }
    return writeFile(io, out, order.items) and writeFile(io, hashes, hash_txt.items) and writeFile(io, easy, stack_yml.items);
}

fn ebNames(a: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![][]const u8 {
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (!std.mem.endsWith(u8, ent.name, ".eb")) continue;
        try names.append(a, try a.dupe(u8, ent.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.less);
    return try names.toOwnedSlice(a);
}

fn writeFile(io: std.Io, path: []const u8, bytes: []const u8) bool {
    const f = std.Io.Dir.createFileAbsolute(io, path, .{}) catch return false;
    defer f.close(io);
    return writeFd(f.handle, bytes);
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
