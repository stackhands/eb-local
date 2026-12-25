//! The `eb` the launcher harness execs.
//! It records the umask, the arguments and the install path, and it touches a ran file.

const std = @import("std");
const linux = std.os.linux;

pub fn main(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    const args = init.minimal.args.toSlice(a) catch return 1;
    const env = init.environ_map;
    const root = env.get("CONTROL_ROOT") orelse return 1;
    const previous = linux.syscall1(.umask, 0);
    _ = linux.syscall1(.umask, previous);
    var body: std.ArrayList(u8) = .empty;
    const head = std.fmt.allocPrint(a, "umask={o}\n", .{previous}) catch return 1;
    body.appendSlice(a, head) catch return 1;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        body.appendSlice(a, "argv=") catch return 1;
        body.appendSlice(a, args[i]) catch return 1;
        body.append(a, '\n') catch return 1;
    }
    for ([_][]const u8{ "TMPDIR", "EASYBUILD_INSTALLPATH", "EASYBUILD_PREFIX", "EESSI_USER_INSTALL" }) |name| {
        body.appendSlice(a, name) catch return 1;
        body.append(a, '=') catch return 1;
        body.appendSlice(a, env.get(name) orelse "") catch return 1;
        body.append(a, '\n') catch return 1;
    }
    const record = std.fs.path.join(a, &.{ root, "launch-eb.txt" }) catch return 1;
    std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = record, .data = body.items }) catch return 1;
    const ran = std.fs.path.join(a, &.{ root, "eb-ran" }) catch return 1;
    std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = ran, .data = "ran\n" }) catch return 1;
    return 0;
}
