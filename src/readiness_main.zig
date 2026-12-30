//! The `eb-local-readiness` binary: the same probe as `eb-local readiness`.

const std = @import("std");
const readiness = @import("readiness.zig");

/// Run the readiness probe with the arguments after the program name.
pub fn main(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    const argv = init.minimal.args.toSlice(a) catch return 1;
    const prog = if (argv.len > 0) std.fs.path.basename(argv[0]) else "eb-local-readiness";
    const rest = if (argv.len > 0) argv[1..] else argv;
    const args = a.alloc([]const u8, rest.len) catch return 1;
    for (rest, 0..) |arg, i| args[i] = arg;
    return readiness.run(a, init.environ_map, prog, args);
}
