//! The `eb-stack` program the overlay bump and plan tests execute.
//! It prints each argument on its own line and then exits 0.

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
    return 0;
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
