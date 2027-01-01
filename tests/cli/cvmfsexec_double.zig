//! A stand-in for `cvmfsexec` on PATH during the cvmfsexec entry tests.
//! It records its arguments and `EB_LOCAL_CVMFSEXEC_ENTERED` in `CONTROL_ROOT/cvmfsexec.txt`.
//! With `CVMFSEXEC_DOUBLE_REENTER` set it starts `SELF --cvmfsexec --version` and returns that status.
//! With `CVMFSEXEC_DOUBLE_SELF` set it also records the path it was started by.
//! Otherwise it exits with `CVMFSEXEC_DOUBLE_STATUS`, or 0.

const std = @import("std");

/// Record the arguments and `EB_LOCAL_CVMFSEXEC_ENTERED`, then return the status of the re-entry run or the configured status.
pub fn main(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    const args = init.minimal.args.toSlice(a) catch return 1;
    const env = init.environ_map;
    const root = env.get("CONTROL_ROOT") orelse return 1;
    var body: std.ArrayList(u8) = .empty;
    for (args[1..]) |arg| {
        body.appendSlice(a, "argv=") catch return 1;
        body.appendSlice(a, arg) catch return 1;
        body.append(a, '\n') catch return 1;
    }
    body.appendSlice(a, "entered=") catch return 1;
    body.appendSlice(a, env.get("EB_LOCAL_CVMFSEXEC_ENTERED") orelse "") catch return 1;
    body.append(a, '\n') catch return 1;
    if (env.get("CVMFSEXEC_DOUBLE_SELF")) |own| if (own.len > 0) {
        body.appendSlice(a, "self=") catch return 1;
        body.appendSlice(a, args[0]) catch return 1;
        body.append(a, '\n') catch return 1;
    };
    const record = std.fs.path.join(a, &.{ root, "cvmfsexec.txt" }) catch return 1;
    std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = record, .data = body.items }) catch return 1;
    if (env.get("CVMFSEXEC_DOUBLE_REENTER")) |again| if (again.len > 0) {
        if (args.len < 4) return 1;
        const ran = std.process.run(a, init.io, .{
            .argv = &.{ args[3], "--cvmfsexec", "--version" },
            .environ_map = env,
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
        }) catch return 1;
        const inner = std.fs.path.join(a, &.{ root, "cvmfsexec-inner.txt" }) catch return 1;
        std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = inner, .data = ran.stderr }) catch return 1;
        return switch (ran.term) {
            .exited => |code| code,
            else => 255,
        };
    };
    const status = env.get("CVMFSEXEC_DOUBLE_STATUS") orelse return 0;
    return std.fmt.parseInt(u8, status, 10) catch 1;
}
