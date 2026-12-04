//! The `eb` a build execs during the secret-build test.
//! A shell function cannot survive `exec`, so the fixture puts this program on `PATH` under the name `eb`.
//! It records the arguments and whether `MIRROR_TOKEN` and `MY_LICENCE_KEY` were set, and it writes no secret values.

const std = @import("std");

/// A build that reaches `eb` exits with this status.
/// The mutant "eb exits 1" changes it to 1.
const exit_code: u8 = 0;

pub fn main(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    const args = init.minimal.args.toSlice(a) catch return 1;
    const env = init.environ_map;
    const root = env.get("CONTROL_ROOT") orelse return 1;
    const saw_mirror = env.get("MIRROR_TOKEN") != null;
    const saw_licence = env.get("MY_LICENCE_KEY") != null;

    var body: std.ArrayList(u8) = .empty;
    body.appendSlice(a, "{\"argv\":[") catch return 1;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (i != 1) body.append(a, ',') catch return 1;
        appendJsonString(&body, a, args[i]) catch return 1;
    }
    const tail = std.fmt.allocPrint(a, "],\"saw_mirror_token\":{s},\"saw_licence_key\":{s}}}\n", .{
        if (saw_mirror) "true" else "false",
        if (saw_licence) "true" else "false",
    }) catch return 1;
    body.appendSlice(a, tail) catch return 1;

    const path = std.fs.path.join(a, &.{ root, "eb.json" }) catch return 1;
    std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = body.items }) catch return 1;
    return exit_code;
}

fn appendJsonString(body: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) !void {
    try body.append(a, '"');
    for (text) |c| switch (c) {
        '"' => try body.appendSlice(a, "\\\""),
        '\\' => try body.appendSlice(a, "\\\\"),
        '\n' => try body.appendSlice(a, "\\n"),
        else => try body.append(a, c),
    };
    try body.append(a, '"');
}
