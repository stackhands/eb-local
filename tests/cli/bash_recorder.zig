//! A program named `bash` on `PATH` during the launcher harness.
//! The build launcher and the extend launcher do not execute it.

const std = @import("std");

pub fn main(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    const env = init.environ_map;
    const marker = env.get("EB_LOCAL_BASH_MARKER") orelse return 97;
    std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = marker, .data = "bash\n" }) catch return 97;
    _ = a;
    return 97;
}
