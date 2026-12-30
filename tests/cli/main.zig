const std = @import("std");

const harness = @import("harness.zig");

test "command line harness builds a fixture" {
    var fx = try harness.Fixture.init();
    defer fx.deinit();
    try std.testing.expect(fx.root.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, fx.prefix, "owned prefix") != null);
}

test {
    _ = @import("list_doctor.zig");
    _ = @import("list_modes.zig");
    _ = @import("list_size.zig");
    _ = @import("list_accel.zig");
    _ = @import("overlay.zig");
    _ = @import("lmod_cache.zig");
    _ = @import("dev_lines.zig");
    _ = @import("launchers.zig");
    _ = @import("verify_fix.zig");
    _ = @import("verify_fix2.zig");
    _ = @import("lmod_probe.zig");
    _ = @import("mirror_load.zig");
    _ = @import("env_apply.zig");
    _ = @import("env_undo.zig");
    _ = @import("vm_guest.zig");
    _ = @import("release_hook.zig");
    _ = @import("site_shim_cwd.zig");
    _ = @import("readiness.zig");
    _ = @import("cvmfsexec.zig");
}
