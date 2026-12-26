//! A site shim run as `sh NAME` from its own directory finds itself in that directory.
//! A recorder at `zig-out/bin/eb-local` prints the argv it receives.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const harness = @import("harness.zig");

const io = std.testing.io;

const recorder =
    \\#!/bin/sh
    \\printf 'tree\n'
    \\for arg in "$@"; do
    \\    printf '%s\n' "$arg"
    \\done
    \\exit 0
    \\
;

const shim_recorder =
    \\#!/bin/sh
    \\printf '%s\n' "$EB_LOCAL_SITE_SHIM"
    \\for arg in "$@"; do
    \\    printf '%s\n' "$arg"
    \\done
    \\exit 0
    \\
;

const fake_zig =
    \\#!/bin/sh
    \\mkdir -p "$3/bin"
    \\cat > "$3/bin/eb-local" <<'BIN'
    \\#!/bin/sh
    \\printf '%s\n' "$EB_LOCAL_SITE_SHIM"
    \\for arg in "$@"; do
    \\    printf '%s\n' "$arg"
    \\done
    \\exit 0
    \\BIN
    \\chmod 755 "$3/bin/eb-local"
    \\
;

const decoy =
    \\#!/bin/sh
    \\printf 'decoy\n'
    \\exit 9
    \\
;

const Shim = struct {
    path: []const u8,
    tool: []const u8,
};

const shims = [_]Shim{
    .{ .path = "tests/site/build-job.sh", .tool = "build-job" },
    .{ .path = "tests/site/dev-tasks.sh", .tool = "dev-tasks" },
    .{ .path = "tests/site/guix-graft-under-dependents.sh", .tool = "guix-graft-under-dependents" },
    .{ .path = "tests/site/lang-dev-tasks.sh", .tool = "lang-dev-tasks" },
    .{ .path = "tests/site/nix-dev.sh", .tool = "nix-dev" },
    .{ .path = "tests/site/replace-under-dependents.sh", .tool = "replace-under-dependents" },
    .{ .path = "tests/site/rtrash-job.sh", .tool = "rtrash-job" },
    .{ .path = "tests/site/spack-splice-under-dependents.sh", .tool = "spack-splice-under-dependents" },
    .{ .path = "tests/site/static-dev.sh", .tool = "static-dev" },
    .{ .path = "tools/mask/check_arm_mask.sh", .tool = "check-arm-mask" },
};

const release_shim = Shim{ .path = "tools/release-prepare", .tool = "release-prepare" };

const shim_tools = [_][]const u8{ "bash", "env", "chmod", "mkdir", "cat", "readlink" };

test "a site shim run by name from its own directory runs this tree's eb-local" {
    for (shims) |shim| try check(shim);
}

test "the shim lookup replays the Lean 4 ShimPath theorems" {
    for (shims) |shim| try replay(shim);
    try replay(release_shim);
}

fn check(shim: Shim) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tempRoot(a);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const src = try std.fs.path.join(a, &.{ build_options.repo_root, shim.path });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src, a, .limited(1 << 20));
    const copy = try std.fs.path.join(a, &.{ root, shim.path });
    try writeExe(copy, bytes);
    try writeExe(try std.fs.path.join(a, &.{ root, "zig-out/bin/eb-local" }), recorder);

    const tools = try harness.privateTools(a, try std.fs.path.join(a, &.{ root, "tools" }), &shim_tools);
    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("EB_LOCAL_SITE_BIN");
    _ = env.swapRemove("EB_LOCAL_BIN");
    _ = env.swapRemove("SLURM_SUBMIT_DIR");
    try env.put("PATH", tools);

    const ran = try std.process.run(a, io, .{
        .argv = &.{ "/bin/sh", std.fs.path.basename(shim.path), "a b", "c" },
        .cwd = .{ .path = std.fs.path.dirname(copy).? },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    if (code != 0) {
        std.debug.print("{s}: code {d}\nstdout={s}\nstderr={s}\n", .{ shim.path, code, ran.stdout, ran.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "tree\n__site\n{s}\na b\nc\n", .{shim.tool}), ran.stdout);
    try std.testing.expectEqualStrings("", ran.stderr);
}

const Form = enum {
    bare_in_cwd,
    slashed_relative,
    slashed_absolute,
    bare_on_path,
};

/// Runs one shim in each form the Lean 4 theorems state and checks which shim file it resolved.
fn replay(shim: Shim) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tempRoot(a);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const src = try std.fs.path.join(a, &.{ build_options.repo_root, shim.path });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src, a, .limited(1 << 20));
    const copy = try std.fs.path.join(a, &.{ root, shim.path });
    try writeExe(copy, bytes);
    try writeExe(try std.fs.path.join(a, &.{ root, "zig-out/bin/eb-local" }), shim_recorder);
    const fake = try std.fs.path.join(a, &.{ root, "fake" });
    try writeExe(try std.fs.path.join(a, &.{ fake, "zig" }), fake_zig);
    const empty = try std.fs.path.join(a, &.{ root, "empty" });
    try std.Io.Dir.cwd().createDirPath(io, empty);
    const name = std.fs.path.basename(shim.path);
    const dir = std.fs.path.dirname(copy).?;
    const decoys = try std.fs.path.join(a, &.{ root, "decoy" });
    try writeExe(try std.fs.path.join(a, &.{ decoys, name }), decoy);
    const tools = try harness.privateTools(a, try std.fs.path.join(a, &.{ root, "tools" }), &shim_tools);

    const want = try std.fmt.allocPrint(a, "{s}\n__site\n{s}\na b\nc\n", .{ copy, shim.tool });
    const forms = [_]Form{ .bare_in_cwd, .slashed_relative, .slashed_absolute, .bare_on_path };
    for (forms) |form| {
        var env = try std.testing.environ.createMap(a);
        _ = env.swapRemove("EB_LOCAL_SITE_BIN");
        _ = env.swapRemove("EB_LOCAL_BIN");
        _ = env.swapRemove("SLURM_SUBMIT_DIR");
        const relative = try std.fmt.allocPrint(a, "./{s}", .{name});
        var argv: [4][]const u8 = .{ "/bin/sh", name, "a b", "c" };
        var cwd: []const u8 = dir;
        var path = try std.fmt.allocPrint(a, "{s}:{s}", .{ fake, tools });
        switch (form) {
            .bare_in_cwd => {
                path = try std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ decoys, fake, tools });
            },
            .slashed_relative => {
                argv[1] = relative;
                path = try std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ decoys, fake, tools });
            },
            .slashed_absolute => {
                argv[1] = copy;
                cwd = empty;
            },
            .bare_on_path => {
                argv[0] = "/bin/bash";
                cwd = empty;
                path = try std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ dir, fake, tools });
            },
        }
        try env.put("PATH", path);
        const ran = try std.process.run(a, io, .{
            .argv = &argv,
            .cwd = .{ .path = cwd },
            .environ_map = &env,
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
        });
        const code: u8 = switch (ran.term) {
            .exited => |c| c,
            else => 255,
        };
        if (code != 0 or !std.mem.eql(u8, ran.stdout, want)) {
            std.debug.print("{s} {s}: code {d}\nstdout={s}\nstderr={s}\n", .{ shim.path, @tagName(form), code, ran.stdout, ran.stderr });
        }
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expectEqualStrings(want, ran.stdout);
        try std.testing.expectEqualStrings("", ran.stderr);
    }
}

const lookup_shells = [_][]const u8{ "/bin/sh", "/bin/bash" };

test "a bare name that starts with a dash resolves here and on PATH" {
    for (lookup_shells) |shell| {
        for (shims) |shim| {
            try dashLookup(shim, shell, false);
            try dashLookup(shim, shell, true);
        }
        try dashLookup(release_shim, shell, false);
        try dashLookup(release_shim, shell, true);
    }
}

test "a broken symlink named like the shim is the current-directory entry" {
    for (lookup_shells) |shell| {
        for (shims) |shim| try brokenSymlink(shim, shell);
        try brokenSymlink(release_shim, shell);
    }
}

test "the mask shim reads the tree and the site binaries before an eb-local argument" {
    for (lookup_shells) |shell| {
        for (std.enums.values(MaskCase)) |mask_case| try maskArgument(shell, mask_case);
    }
}

fn dashLookup(shim: Shim, shell: []const u8, on_path: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tempRoot(a);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const src = try std.fs.path.join(a, &.{ build_options.repo_root, shim.path });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src, a, .limited(1 << 20));
    const copy = try std.fs.path.join(a, &.{ root, shim.path });
    try writeExe(copy, bytes);
    const name = std.fs.path.basename(shim.path);
    const dashed = try std.fmt.allocPrint(a, "-{s}", .{name});
    const dir = std.fs.path.dirname(copy).?;
    const fake = try std.fs.path.join(a, &.{ root, "fake" });
    try writeExe(try std.fs.path.join(a, &.{ fake, "zig" }), fake_zig);
    try writeExe(try std.fs.path.join(a, &.{ root, "zig-out/bin/eb-local" }), shim_recorder);
    const empty = try std.fs.path.join(a, &.{ root, "empty" });
    try std.Io.Dir.cwd().createDirPath(io, empty);
    const pathbin = try std.fs.path.join(a, &.{ root, "pathbin" });
    try std.Io.Dir.cwd().createDirPath(io, pathbin);
    const tools = try harness.privateTools(a, try std.fs.path.join(a, &.{ root, "tools" }), &shim_tools);

    const cwd = if (on_path) empty else dir;
    if (on_path) {
        try std.Io.Dir.cwd().symLink(io, copy, try std.fs.path.join(a, &.{ pathbin, dashed }), .{});
    } else {
        try std.Io.Dir.cwd().symLink(io, name, try std.fs.path.join(a, &.{ dir, dashed }), .{});
    }

    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("EB_LOCAL_SITE_BIN");
    _ = env.swapRemove("EB_LOCAL_BIN");
    _ = env.swapRemove("SLURM_SUBMIT_DIR");
    const path = if (on_path)
        try std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ pathbin, fake, tools })
    else
        try std.fmt.allocPrint(a, "{s}:{s}", .{ fake, tools });
    try env.put("PATH", path);
    // POSIX `.` takes no arguments, so the positional parameters are set before the source.
    const cmd = "script=$1; set -- \"a b\" c; . \"$script\"";
    const ran = try std.process.run(a, io, .{
        .argv = &.{ shell, "-c", cmd, dashed, copy },
        .cwd = .{ .path = cwd },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    const want = try std.fmt.allocPrint(a, "{s}\n__site\n{s}\na b\nc\n", .{ copy, shim.tool });
    if (code != 0 or !std.mem.eql(u8, ran.stdout, want)) {
        std.debug.print("{s} {s} dash on_path {s}: code {d}\nstdout={s}\nstderr={s}\n", .{ shim.path, shell, if (on_path) "yes" else "no", code, ran.stdout, ran.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqualStrings(want, ran.stdout);
    try std.testing.expectEqualStrings("", ran.stderr);
}

fn brokenSymlink(shim: Shim, shell: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tempRoot(a);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const src = try std.fs.path.join(a, &.{ build_options.repo_root, shim.path });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src, a, .limited(1 << 20));
    const copy = try std.fs.path.join(a, &.{ root, shim.path });
    try writeExe(copy, bytes);
    const name = std.fs.path.basename(shim.path);
    const empty = try std.fs.path.join(a, &.{ root, "empty" });
    try std.Io.Dir.cwd().createDirPath(io, empty);
    try std.Io.Dir.cwd().symLink(io, "missing-target", try std.fs.path.join(a, &.{ empty, name }), .{});
    const decoys = try std.fs.path.join(a, &.{ root, "decoy" });
    try writeExe(try std.fs.path.join(a, &.{ decoys, name }), decoy);
    const fake = try std.fs.path.join(a, &.{ root, "fake" });
    try writeExe(try std.fs.path.join(a, &.{ fake, "zig" }), "#!/bin/sh\nprintf 'prefix=%s\\n' \"$3\"\nexit 1\n");
    const tools = try harness.privateTools(a, try std.fs.path.join(a, &.{ root, "tools" }), &shim_tools);
    try writeExe(try std.fs.path.join(a, &.{ root, "host", "eb-local" }), decoy);

    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("EB_LOCAL_SITE_BIN");
    _ = env.swapRemove("EB_LOCAL_BIN");
    _ = env.swapRemove("SLURM_SUBMIT_DIR");
    try env.put("PATH", try std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ decoys, fake, tools }));
    const cmd = try std.fmt.allocPrint(a, ". \"{s}\"", .{copy});
    const ran = try std.process.run(a, io, .{
        .argv = &.{ shell, "-c", cmd, name },
        .cwd = .{ .path = empty },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    const release = std.mem.eql(u8, shim.tool, "release-prepare");
    const marker = if (release)
        try std.fmt.allocPrint(a, "prefix={s}/zig-out\n", .{root})
    else
        try std.fmt.allocPrint(a, "real script directory: {s}\n", .{empty});
    if (code == 0 or std.mem.indexOf(u8, ran.stderr, marker) == null or std.mem.indexOf(u8, ran.stdout, "decoy") != null) {
        std.debug.print("{s} {s} broken: code {d}\nstdout={s}\nstderr={s}\n", .{ shim.path, shell, code, ran.stdout, ran.stderr });
    }
    try std.testing.expect(code != 0);
    try std.testing.expect(std.mem.indexOf(u8, ran.stderr, marker) != null);
    try std.testing.expect(std.mem.indexOf(u8, ran.stdout, "decoy") == null);
}

const MaskCase = enum {
    tree,
    site_bin,
    local_bin,
    argument,
    path,
};

fn taggedRecorder(a: std.mem.Allocator, tag: []const u8) ![]u8 {
    const template =
        \\#!/bin/sh
        \\printf '{s}\n'
        \\printf '%s\n' "$EB_LOCAL_SITE_SHIM"
        \\for arg in "$@"; do
        \\    printf '%s\n' "$arg"
        \\done
        \\exit 0
        \\
    ;
    return std.fmt.allocPrint(a, template, .{tag});
}

fn maskArgument(shell: []const u8, mask_case: MaskCase) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tempRoot(a);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const rel = "tools/mask/check_arm_mask.sh";
    const src = try std.fs.path.join(a, &.{ build_options.repo_root, rel });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src, a, .limited(1 << 20));
    const copy = try std.fs.path.join(a, &.{ root, rel });
    try writeExe(copy, bytes);
    const tree = try std.fs.path.join(a, &.{ root, "zig-out/bin/eb-local" });
    const site = try std.fs.path.join(a, &.{ root, "site" });
    const local = try std.fs.path.join(a, &.{ root, "local" });
    const argb = try std.fs.path.join(a, &.{ root, "arg", "eb-local" });
    const pathdir = try std.fs.path.join(a, &.{ root, "pathbin" });
    try writeExe(site, try taggedRecorder(a, "FROM-SITE"));
    try writeExe(local, try taggedRecorder(a, "FROM-LOCAL"));
    try writeExe(try std.fs.path.join(a, &.{ pathdir, "eb-local" }), try taggedRecorder(a, "FROM-PATH"));
    const tools = try harness.privateTools(a, try std.fs.path.join(a, &.{ root, "tools" }), &shim_tools);
    if (mask_case == .tree) try writeExe(tree, try taggedRecorder(a, "FROM-TREE"));
    const inspected = if (mask_case == .path) try std.fs.path.join(a, &.{ root, "arg", "other" }) else argb;
    try writeExe(inspected, try taggedRecorder(a, "FROM-ARG"));

    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("SLURM_SUBMIT_DIR");
    switch (mask_case) {
        .tree, .site_bin => {
            try env.put("EB_LOCAL_SITE_BIN", site);
            try env.put("EB_LOCAL_BIN", local);
        },
        .local_bin => {
            _ = env.swapRemove("EB_LOCAL_SITE_BIN");
            try env.put("EB_LOCAL_BIN", local);
        },
        .argument, .path => {
            _ = env.swapRemove("EB_LOCAL_SITE_BIN");
            _ = env.swapRemove("EB_LOCAL_BIN");
        },
    }
    try env.put("PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ pathdir, tools }));
    const ran = try std.process.run(a, io, .{
        .argv = &.{ shell, "check_arm_mask.sh", inspected, "target" },
        .cwd = .{ .path = std.fs.path.dirname(copy).? },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    const tag = switch (mask_case) {
        .tree => "FROM-TREE",
        .site_bin => "FROM-SITE",
        .local_bin => "FROM-LOCAL",
        .argument => "FROM-ARG",
        .path => "FROM-PATH",
    };
    const want = try std.fmt.allocPrint(a, "{s}\n{s}\n__site\ncheck-arm-mask\n{s}\ntarget\n", .{ tag, copy, inspected });
    if (code != 0 or !std.mem.eql(u8, ran.stdout, want)) {
        std.debug.print("mask {s} {s}: code {d}\nstdout={s}\nstderr={s}\n", .{ shell, @tagName(mask_case), code, ran.stdout, ran.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqualStrings(want, ran.stdout);
    try std.testing.expectEqualStrings("", ran.stderr);
}

fn writeExe(path: []const u8, text: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    try harness.chmodPath(path, 0o755);
}

fn tempRoot(a: std.mem.Allocator) ![]u8 {
    var stamp: [8]u8 = undefined;
    const got = linux.getrandom(&stamp, stamp.len, 0);
    if (linux.errno(got) != .SUCCESS or got != stamp.len) return error.Random;
    var hex_buf: [16]u8 = undefined;
    const charset = "0123456789abcdef";
    for (stamp, 0..) |byte, i| {
        hex_buf[i * 2] = charset[byte >> 4];
        hex_buf[i * 2 + 1] = charset[byte & 0xf];
    }
    const name = try std.fmt.allocPrint(a, "/tmp/eb-local-shim-cwd-{d}-{s}", .{ linux.getpid(), hex_buf });
    try std.Io.Dir.createDirAbsolute(io, name, .default_dir);
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.realPathFileAbsolute(io, name, &real_buf);
    return a.dupe(u8, real_buf[0..n]);
}
