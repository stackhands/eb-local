//! Fixture, command launch, and host-path isolation for the Zig command-line tests.
//! The child calls unshare.
//! The parent writes `setgroups`, `uid_map`, and `gid_map` for that child, mapping its own ids, so the same code works where the kernel refuses that write from inside the new user namespace.
//! The child then hides or overlays paths and runs the test body.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");

const io = std.testing.io;

pub const Run = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
};

pub const Fixture = struct {
    arena_ptr: *std.heap.ArenaAllocator,
    a: std.mem.Allocator,
    root: []u8,
    nodes: []u8,
    job: []u8,
    prefix: []u8,
    config: []u8,
    eessi_modules: []u8,
    user: []u8,
    env: std.process.Environ.Map,

    pub fn init() !Fixture {
        const gpa = std.testing.allocator;
        const arena_ptr = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena_ptr);
        arena_ptr.* = .init(gpa);
        errdefer arena_ptr.deinit();
        const a = arena_ptr.allocator();

        var env = try std.testing.environ.createMap(a);
        // The shell doubles are not part of this harness.
        _ = env.swapRemove("BASH_ENV");
        // Strip inherited SLURM_* variables so tests running inside srun/sbatch
        // do not leak host cluster state into workstation-mode cases.
        var slurm_keys: std.ArrayList([]const u8) = .empty;
        for (env.keys()) |k| {
            if (std.mem.startsWith(u8, k, "SLURM_")) try slurm_keys.append(a, k);
        }
        for (slurm_keys.items) |k| _ = env.swapRemove(k);
        for ([_][]const u8{
            "EESSI_USER_INSTALL",
            "EESSI_PROJECT_INSTALL",
            "EESSI_SITE_INSTALL",
            "EESSI_CVMFS_INSTALL",
        }) |name| _ = env.swapRemove(name);

        const user = try currentUser(a);
        var stamp: [8]u8 = undefined;
        const got = linux.getrandom(&stamp, stamp.len, 0);
        if (linux.errno(got) != .SUCCESS or got != stamp.len) return error.Random;
        var hex_buf: [16]u8 = undefined;
        const charset = "0123456789abcdef";
        for (stamp, 0..) |byte, i| {
            hex_buf[i * 2] = charset[byte >> 4];
            hex_buf[i * 2 + 1] = charset[byte & 0xf];
        }
        const root_name = try std.fmt.allocPrint(a, "/tmp/eb-local-storage-{d}-{s}", .{ linux.getpid(), hex_buf });
        try std.Io.Dir.createDirAbsolute(io, root_name, .default_dir);
        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const real_n = try std.Io.Dir.realPathFileAbsolute(io, root_name, &real_buf);
        const root = try a.dupe(u8, real_buf[0..real_n]);

        const nodes = try join(a, &.{ root, "node-mounts" });
        const job = try std.fmt.allocPrint(a, "{s}/{s}.123", .{ nodes, user });
        try std.Io.Dir.cwd().createDirPath(io, job);
        const prefix = try join(a, &.{ root, "durable", "owned prefix" });
        const config = try join(a, &.{ root, "site.conf" });
        const shared = try join(a, &.{ root, "shared" });
        const site_text = try std.fmt.allocPrint(a,
            \\# test site
            \\node_local_root = {s}
            \\node_local_fstype = xfs
            \\shared_scratch = /scratch /work {s}
            \\allocation_hint = salloc -n 16 -t 02:00:00
            \\
        , .{ nodes, shared });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config, .data = site_text });
        try chmodPath(config, 0o600);

        const eessi_modules = try join(a, &.{ root, "init", "modules" });
        const eessi_dir = try join(a, &.{ eessi_modules, "EESSI" });
        try std.Io.Dir.cwd().createDirPath(io, eessi_dir);
        const lua = try join(a, &.{ eessi_dir, "2026.06.lua" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lua, .data = "-- module\n" });

        try env.put("CONTROL_ROOT", root);
        try env.put("CONTROL_JOB_ROOT", job);
        try env.put("CONTROL_PATH_NAMES", "WORKING_DIR TMPDIR TMP TEMP EASYBUILD_BUILDPATH EASYBUILD_TMPDIR XDG_CACHE_HOME CARGO_HOME EASYBUILD_SOURCEPATH EASYBUILD_TMP_LOGDIR");
        try env.put("EB_LOCAL_PREFIX", prefix);
        try env.put("SLURM_JOB_ID", "123");
        try env.put("TMPDIR", job);
        try env.put("EB_LOCAL_CONFIG", config);
        try env.put("XDG_CONFIG_HOME", try join(a, &.{ root, "xdg" }));
        try env.put("EESSI_ARCH_GUARD", "0");
        // The launcher runs eessi-arch-guard when PATH names one.
        // This directory has the host executables the fixture calls and no guard.
        const tools = try join(a, &.{ root, "private-tools" });
        try env.put("PATH", try hostTools(a, tools));
        try env.put("EESSI_CVMFS_REPO", "/nonexistent/eb-local-eessi");
        try env.put("LMOD_CMD", "/usr/share/lmod/lmod/libexec/lmod");
        try env.put("MODULEPATH", eessi_modules);

        return .{
            .arena_ptr = arena_ptr,
            .a = a,
            .root = root,
            .nodes = nodes,
            .job = job,
            .prefix = prefix,
            .config = config,
            .eessi_modules = eessi_modules,
            .user = user,
            .env = env,
        };
    }

    pub fn deinit(self: *Fixture) void {
        std.Io.Dir.cwd().deleteTree(io, self.root) catch {};
        const gpa = self.arena_ptr.child_allocator;
        self.arena_ptr.deinit();
        gpa.destroy(self.arena_ptr);
    }

    pub fn path(self: *Fixture, parts: []const []const u8) ![]u8 {
        var list: std.ArrayList([]const u8) = .empty;
        try list.append(self.a, self.root);
        try list.appendSlice(self.a, parts);
        return join(self.a, list.items);
    }

    pub fn runTool(self: *Fixture, args: []const []const u8, overrides: []const [2][]const u8) !Run {
        var env = try self.env.clone(self.a);
        for (overrides) |pair| try env.put(pair[0], pair[1]);
        try command(self.a, &env);
        return spawnTool(self.a, self.root, args, &env);
    }

    /// Run the test-ops binary from the same environment the Python `run_list` helper builds.
    /// `runTool` copies the caller environment and the fixture map, so a host `EESSI_VERSION`, `EESSI_SOFTWARE_SUBDIR` or `EESSI_ACCELERATOR_TARGET` would change the list mode cases.
    /// This map sets `PATH`, `HOME`, an empty `EB_LOCAL_CONFIG`, and `EB_LOCAL_PREFIX`, then the overrides.
    /// It sets no `CONTROL_*` variable, so `command` returns before it writes a mount table.
    pub fn runToolBare(self: *Fixture, args: []const []const u8, overrides: []const [2][]const u8) !Run {
        var env = std.process.Environ.Map.init(self.a);
        try env.put("PATH", try hostTools(self.a, try self.path(&.{"bare-tools"})));
        try env.put("HOME", self.root);
        try env.put("EB_LOCAL_CONFIG", "");
        try env.put("EB_LOCAL_PREFIX", self.prefix);
        for (overrides) |pair| try env.put(pair[0], pair[1]);
        try command(self.a, &env);
        return spawnTool(self.a, self.root, args, &env);
    }

    /// Run the test-ops binary with the module stand-in sourced and the Zig `eb` first on `PATH`.
    /// `BASH_ENV` is recorded and then moved to `EB_LOCAL_TEST_PRELUDE`, which is the seam the test-ops binary sources.
    /// A release build drops `BASH_ENV` before bash can read it.
    pub fn runWrapper(self: *Fixture, args: []const []const u8, overrides: []const [2][]const u8) !Run {
        var env = try self.env.clone(self.a);
        for (overrides) |pair| try env.put(pair[0], pair[1]);
        const prelude = try join(self.a, &.{ self.root, "prelude" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = prelude, .data = stand_ins });
        try env.put("BASH_ENV", prelude);
        try env.put("CONTROL_ROOT", self.root);
        try env.put("CONTROL_CLEAR", control_clear);
        const bin = try join(self.a, &.{ self.root, "doubles-bin" });
        try std.Io.Dir.cwd().createDirPath(io, bin);
        const link = try join(self.a, &.{ bin, "eb" });
        const double = try absolutePath(self.a, build_options.eb_double);
        std.Io.Dir.cwd().deleteFile(io, link) catch {};
        try std.Io.Dir.cwd().symLink(io, double, link, .{});
        const old_path = env.get("PATH") orelse "/usr/bin:/bin";
        try env.put("PATH", try std.fmt.allocPrint(self.a, "{s}:{s}", .{ bin, old_path }));
        try command(self.a, &env);
        return spawnTool(self.a, self.root, args, &env);
    }

    /// Clear the shell variables the doctor-without-workspace comparison must not inherit, then apply overrides.
    pub fn runToolClean(self: *Fixture, args: []const []const u8, overrides: []const [2][]const u8) !Run {
        var env = try self.env.clone(self.a);
        const cleared = [_][]const u8{
            "PERL5LIB",                    "PYTHONPATH",                   "R_LIBS",
            "R_LIBS_USER",                 "CMAKE_PREFIX_PATH",            "PKG_CONFIG_PATH",
            "LD_LIBRARY_PATH",             "LD_PRELOAD",                   "LD_AUDIT",
            "JULIA_LOAD_PATH",             "JULIA_DEPOT_PATH",             "NODE_PATH",
            "CARGO_BUILD_RUSTC_WRAPPER",   "RUSTC_WORKSPACE_WRAPPER",      "RUSTC_WRAPPER",
            "CCACHE_DIR",                  "SCCACHE_DIR",                  "CMAKE_C_COMPILER_LAUNCHER",
            "CMAKE_CXX_COMPILER_LAUNCHER", "CMAKE_CUDA_COMPILER_LAUNCHER", "R_MAKEVARS_USER",
            "R_MAKEVARS_SITE",             "RUSTFLAGS",
        };
        for (cleared) |name| try env.put(name, "");
        var cargo: std.ArrayList([]const u8) = .empty;
        for (env.keys()) |key| {
            if (std.mem.startsWith(u8, key, "CARGO_TARGET_") and
                (std.mem.endsWith(u8, key, "_LINKER") or std.mem.endsWith(u8, key, "_RUSTFLAGS")))
                try cargo.append(self.a, key);
        }
        for (cargo.items) |key| try env.put(key, "");
        for (overrides) |pair| try env.put(pair[0], pair[1]);
        try command(self.a, &env);
        return spawnTool(self.a, self.root, args, &env);
    }

    pub fn install(self: *Fixture, target: []const u8, module: []const u8) !void {
        const slash = std.mem.indexOfScalar(u8, module, '/') orelse return error.BadModule;
        const name = module[0..slash];
        const version = module[slash + 1 ..];
        const tree = try join(self.a, &.{ self.prefix, "versions", "2026.06", "software", "linux", target });
        try std.Io.Dir.cwd().createDirPath(io, try join(self.a, &.{ tree, "software", name, version }));
        const lua_dir = try join(self.a, &.{ tree, "modules", "all", name });
        try std.Io.Dir.cwd().createDirPath(io, lua_dir);
        const lua = try std.fmt.allocPrint(self.a, "{s}/{s}.lua", .{ lua_dir, version });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lua, .data = "-- module\n" });
    }

    pub fn twoTargets(self: *Fixture) !void {
        try self.install("x86_64/amd/zen2", "GSL/2.8-GCC-15.2.0");
        try self.install("x86_64/amd/zen2", "pigz/2.8-GCCcore-15.2.0");
        try self.install("x86_64/amd/zen4", "GSL/2.8-GCC-15.2.0");
    }

    pub fn requireTools(self: *Fixture) bool {
        const raw = self.env.get("EB_LOCAL_REQUIRE_TOOLS") orelse return false;
        const v = std.mem.trim(u8, raw, " \t\r\n");
        if (v.len == 0 or std.mem.eql(u8, v, "0")) return false;
        return !std.ascii.eqlIgnoreCase(v, "false");
    }

    /// Run the test-ops binary from the caller environment plus explicit overrides, in `cwd`.
    /// `runTool` copies the fixture map, which adds a site file, `SLURM_JOB_ID`, `XDG_CONFIG_HOME`, `MODULEPATH` and a mount table.
    /// `runToolBare` builds a four-variable map and drops the caller environment.
    /// Overlay and lmod-cache start from the caller environment.
    /// Python's runner starts there too when `env` is omitted.
    /// This helper leaves `BASH_ENV` unchanged and writes no mount table.
    pub fn runCallerEnv(self: *Fixture, cwd: []const u8, args: []const []const u8, overrides: []const [2][]const u8) !Run {
        var env = try std.testing.environ.createMap(self.a);
        for (overrides) |pair| try env.put(pair[0], pair[1]);
        return spawnTool(self.a, cwd, args, &env);
    }

    /// Run the test-ops binary with `stdout_path` open as standard output and capture standard error.
    /// The caller environment is kept, plus `overrides`, and the working directory is `cwd`.
    /// The overlay short-write cases pass `/dev/full` here so the result line fails in the child.
    pub fn runCallerEnvStdoutFile(self: *Fixture, cwd: []const u8, args: []const []const u8, overrides: []const [2][]const u8, stdout_path: []const u8) !Run {
        var env = try std.testing.environ.createMap(self.a);
        for (overrides) |pair| try env.put(pair[0], pair[1]);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.a, try absolutePath(self.a, build_options.suite_exe));
        try argv.appendSlice(self.a, args);
        const full = try std.Io.Dir.openFileAbsolute(io, stdout_path, .{ .mode = .write_only });
        var child = std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = .{ .path = cwd },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .{ .file = full },
            .stderr = .pipe,
        }) catch |err| {
            full.close(io);
            return err;
        };
        full.close(io);
        const err_file = child.stderr orelse return error.NoStderr;
        var scratch: [4096]u8 = undefined;
        var reader = err_file.readerStreaming(io, &scratch);
        const stderr = try reader.interface.allocRemaining(self.a, .limited(2 << 20));
        const term = try child.wait(io);
        const code: u8 = switch (term) {
            .exited => |c| c,
            else => 255,
        };
        return .{ .code = code, .stdout = "", .stderr = stderr };
    }
};

fn currentUser(a: std.mem.Allocator) ![]u8 {
    const ran = try std.process.run(a, io, .{
        .argv = &.{ "/usr/bin/id", "-un" },
        .stdout_limit = .limited(256),
        .stderr_limit = .limited(1024),
    });
    defer a.free(ran.stderr);
    errdefer a.free(ran.stdout);
    if (ran.term != .exited or ran.term.exited != 0) return error.NoUser;
    const name = std.mem.trim(u8, ran.stdout, " \r\n");
    if (name.len == 0) return error.NoUser;
    const out = try a.dupe(u8, name);
    a.free(ran.stdout);
    return out;
}

fn join(a: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    return std.fs.path.join(a, parts);
}

pub fn chmodPath(path: []const u8, mode: linux.mode_t) !void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = try terminate(&buf, path);
    if (linux.errno(linux.chmod(z, mode)) != .SUCCESS) return error.Chmod;
}

fn terminate(buf: *[std.Io.Dir.max_path_bytes]u8, path: []const u8) ![*:0]const u8 {
    if (path.len + 1 > buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf[0..path.len :0]);
}

fn command(a: std.mem.Allocator, env: *std.process.Environ.Map) !void {
    // Same translation as tests/binary.py: the test-ops binary sources this
    // path, and the build removes BASH_ENV before bash starts.
    if (env.get("BASH_ENV")) |prelude| if (prelude.len > 0) {
        try env.put("EB_LOCAL_TEST_PRELUDE", prelude);
        _ = env.swapRemove("BASH_ENV");
    };
    const job = env.get("CONTROL_JOB_ROOT") orelse return;
    if (job.len == 0) return;
    const root = env.get("CONTROL_ROOT") orelse return;
    const target = if (env.get("CONTROL_MOUNT_TARGET")) |v| (if (v.len > 0) v else job) else job;
    const fstype = if (env.get("CONTROL_FSTYPE")) |v| (if (v.len > 0) v else "xfs") else "xfs";
    const options = if (env.get("CONTROL_MOUNT_OPTIONS")) |v| (if (v.len > 0) v else "rw,relatime") else "rw,relatime";
    const escaped = try escapeMount(a, target);
    const text = try std.fmt.allocPrint(a, "1 0 0:1 / / rw - ext4 /dev/root rw\n2 1 0:2 / {s} {s} - {s} /dev/node rw\n", .{ escaped, options, fstype });
    const table = try join(a, &.{ root, "mountinfo" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = table, .data = text });
    try env.put("EB_LOCAL_TEST_MOUNTINFO", table);
    if (env.get("CONTROL_OWNER")) |owner| if (owner.len > 0) {
        const uid = try std.fmt.allocPrint(a, "{d}", .{linux.getuid() + 1});
        try env.put("EB_LOCAL_TEST_UID", uid);
    };
}

fn escapeMount(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |c| switch (c) {
        ' ', '\t', '\n', '\\' => {
            const digits = "01234567";
            try out.append(a, '\\');
            try out.append(a, digits[(c >> 6) & 7]);
            try out.append(a, digits[(c >> 3) & 7]);
            try out.append(a, digits[c & 7]);
        },
        else => try out.append(a, c),
    };
    return out.items;
}

pub fn absolutePath(a: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return a.dupe(u8, path);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(io, path, &buf);
    return a.dupe(u8, buf[0..n]);
}

fn spawnTool(a: std.mem.Allocator, cwd: []const u8, args: []const []const u8, env: *const std.process.Environ.Map) !Run {
    var argv: std.ArrayList([]const u8) = .empty;
    // addOptionPath records a path relative to the build root. The child
    // changes directory, so the executable path has to be absolute.
    try argv.append(a, try absolutePath(a, build_options.suite_exe));
    try argv.appendSlice(a, args);
    const ran = try std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdout_limit = .limited(8 << 20),
        .stderr_limit = .limited(2 << 20),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stdout = ran.stdout, .stderr = ran.stderr };
}

pub fn expectExit(run: Run, code: u8) !void {
    if (run.code == code) return;
    printRun(run);
    return error.TestExpectedEqual;
}

pub fn expectIn(run: Run, haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("missing {s}\n", .{needle});
    printRun(run);
    return error.TestExpectedEqual;
}

pub fn expectNotIn(run: Run, haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) return;
    std.debug.print("unexpected {s}\n", .{needle});
    printRun(run);
    return error.TestExpectedEqual;
}

pub fn expectEqualBytes(run: Run, got: []const u8, want: []const u8) !void {
    if (std.mem.eql(u8, got, want)) return;
    std.debug.print("bytes differ: got {d} want {d}\n", .{ got.len, want.len });
    printRun(run);
    return error.TestExpectedEqual;
}

fn printRun(run: Run) void {
    std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ run.code, run.stdout, run.stderr });
}

pub fn stdoutLines(a: std.mem.Allocator, stdout: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start <= stdout.len) {
        if (std.mem.indexOfScalarPos(u8, stdout, start, '\n')) |nl| {
            try list.append(a, stdout[start..nl]);
            start = nl + 1;
            if (start == stdout.len) break;
        } else {
            if (start < stdout.len) try list.append(a, stdout[start..]);
            break;
        }
    }
    return list.items;
}

pub fn words(a: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, line, " \t");
    while (it.next()) |w| try list.append(a, w);
    return list.items;
}

pub fn rstrip(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, " \t\r\n");
}

pub fn countOf(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

pub fn exists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn kindOf(path: []const u8) ?std.Io.File.Kind {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return st.kind;
}

fn anyPresent(paths: []const []const u8) bool {
    for (paths) |p| if (exists(p)) return true;
    return false;
}

pub fn skipOrFail(fx: *Fixture, reason: []const u8) !void {
    if (fx.requireTools()) {
        std.debug.print("required capability missing: {s}\n", .{reason});
        return error.TestUnexpectedResult;
    }
    std.debug.print("skip: {s}\n", .{reason});
    return error.SkipZigTest;
}

const NsKind = enum { hide, inject_site };

/// Names `module unload` would restore in the environment fixture.
/// The build unsets these itself immediately after unload, so the stand-in does not export them.
/// The environment fixture publishes the same names in `CONTROL_CLEAR`.
const control_clear = "EESSI_CVMFS_INSTALL EESSI_SITE_INSTALL EESSI_USER_INSTALL EESSI_PROJECT_INSTALL EESSI_SITE_SOFTWARE_PREFIX EESSI_SOFTWARE_SUBDIR_OVERRIDE EESSI_ACCELERATOR_TARGET_OVERRIDE EESSI_OVERRIDE_GPU_CHECK EASYBUILD_INSTALLPATH EASYBUILD_INSTALLPATH_SOFTWARE EASYBUILD_INSTALLPATH_MODULES EASYBUILD_PREFIX";

/// Shell functions a build actually calls.
/// `module load` must return 0 and set `EASYBUILD_INSTALLPATH` under the prefix the Zig launcher just exported.
/// Every other subcommand returns 99.
/// `module unload` is allowed to fail (`|| true`).
/// `module is-avail` runs inside a conditional.
/// `eb` is a Zig program on `PATH`, not a function, because the build execs it.
const stand_ins =
    \\module() {
    \\    if [ "$1" = load ]; then
    \\        export EASYBUILD_INSTALLPATH="${EESSI_USER_INSTALL:-${EESSI_PROJECT_INSTALL:-$HOME/eessi}}/versions/2026.06/software/linux/x86_64/amd/zen4"
    \\        return 0
    \\    fi
    \\    return 99
    \\}
;

/// Run `body` where none of `paths` is visible.
///
/// When every path is already absent, `body` runs in this process.
/// That is the continuous-integration case: the image has no site file.
/// When one exists, a child is forked.
/// The child creates a user namespace and a mount namespace.
/// The parent writes `setgroups`, `uid_map`, and `gid_map` so the child keeps the caller's own ids.
/// The child makes `/` a recursive private mount and hides the paths.
/// An empty tmpfs covers the directory `/etc/eb-local`, where `config.toml` lives, when that directory is hidden and the call omits no plain file.
/// A plain file directly under `/etc`, such as `/etc/eb-local.conf`, is omitted from a copy of `/etc` that is then bind-mounted over `/etc`.
/// When the directory is hidden in that same copy, the copy omits `/etc/eb-local` and no tmpfs is mounted on it.
/// The copy keeps regular files, symlinks, and directories, and skips a path it cannot read.
/// Outside `/etc`, an empty tmpfs covers a directory, or the directory that holds a file, with everything else in it.
///
/// A refused user namespace or mount is a skip.
/// `EB_LOCAL_REQUIRE_TOOLS=1` turns that skip into a failure, which is the native form of the Python step's grep for "skipped".
pub fn withoutHostPaths(fx: *Fixture, paths: []const []const u8, body: anytype) !void {
    if (!anyPresent(paths)) return body(fx);
    return forkNamespace(fx, paths, .hide, body);
}

/// Run `body` where `/etc/eb-local/config.toml` is a site file this test wrote.
pub fn withInjectedSiteFile(fx: *Fixture, body: anytype) !void {
    return forkNamespace(fx, &.{}, .inject_site, body);
}

fn forkNamespace(fx: *Fixture, paths: []const []const u8, kind: NsKind, body: anytype) !void {
    var ready: [2]i32 = .{ -1, -1 };
    var go: [2]i32 = .{ -1, -1 };
    var result: [2]i32 = .{ -1, -1 };
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    if (linux.errno(linux.pipe2(&result, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return skipOrFail(fx, "fork failed");
    if (rc == 0) childEnter(fx, paths, kind, body, ready[1], go[0], result[1]);
    const pid: i32 = @intCast(rc);
    _ = linux.close(ready[1]);
    _ = linux.close(go[0]);
    _ = linux.close(result[1]);
    var mark: [1]u8 = .{0};
    const ready_ok = readByte(ready[0], &mark) and mark[0] == 'R';
    if (!ready_ok) {
        _ = linux.close(ready[0]);
        _ = linux.close(go[1]);
        const msg = readPipe(result[0]);
        _ = linux.close(result[0]);
        _ = waitChild(pid);
        if (msg.len > 0 and msg[0] == 'S') return skipOrFail(fx, msg[1..]);
        std.debug.print("namespace child failed before the id map: {s}\n", .{msg});
        return error.TestExpectedEqual;
    }
    _ = linux.close(ready[0]);
    if (!writeIdMap(pid)) {
        _ = linux.write(go[1], "X", 1);
        _ = linux.close(go[1]);
        _ = linux.close(result[0]);
        _ = waitChild(pid);
        return error.TestExpectedEqual;
    }
    _ = linux.write(go[1], "G", 1);
    _ = linux.close(go[1]);
    const msg = readPipe(result[0]);
    _ = linux.close(result[0]);
    const status = waitChild(pid);
    const raw: u32 = @bitCast(status);
    if (!linux.W.IFEXITED(raw)) {
        std.debug.print("namespace child signalled\n{s}\n", .{msg});
        return error.TestExpectedEqual;
    }
    if (msg.len == 0) return error.TestExpectedEqual;
    switch (msg[0]) {
        'O' => return,
        'S' => return skipOrFail(fx, msg[1..]),
        else => {
            std.debug.print("namespace child failed: {s}\n", .{msg[1..]});
            return error.TestExpectedEqual;
        },
    }
}

fn readByte(fd: i32, out: *[1]u8) bool {
    while (true) {
        const n = linux.read(fd, out, 1);
        switch (linux.errno(n)) {
            .SUCCESS => return n == 1,
            .INTR => continue,
            else => return false,
        }
    }
}

fn waitChild(pid: i32) i32 {
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
    return status;
}

fn childEnter(fx: *Fixture, paths: []const []const u8, kind: NsKind, body: anytype, ready_w: i32, go_r: i32, result_w: i32) noreturn {
    const un = linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS);
    if (linux.errno(un) != .SUCCESS) {
        _ = linux.write(ready_w, "U", 1);
        childReport(result_w, 'S', "user namespace refused");
    }
    _ = linux.write(ready_w, "R", 1);
    var b: [1]u8 = undefined;
    if (!(readByte(go_r, &b) and b[0] == 'G')) childReport(result_w, 'F', "parent did not map ids");
    if (linux.errno(linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS)
        childReport(result_w, 'S', "recursive private mount of / refused");
    const setup_err = switch (kind) {
        .hide => hideHostPaths(fx, paths),
        .inject_site => injectSiteFile(fx),
    };
    if (setup_err) |_| {} else |err| {
        switch (err) {
            error.Skip => childReport(result_w, 'S', "mount refused"),
            else => childReport(result_w, 'F', @errorName(err)),
        }
    }
    if (body(fx)) |_| {} else |err| {
        std.debug.print("body failed: {s}\n", .{@errorName(err)});
        childReport(result_w, 'F', @errorName(err));
    }
    childReport(result_w, 'O', "");
}

fn childReport(fd: i32, tag: u8, text: []const u8) noreturn {
    var buf: [512]u8 = undefined;
    buf[0] = tag;
    const n = @min(text.len, buf.len - 1);
    @memcpy(buf[1..][0..n], text[0..n]);
    _ = writeAll(fd, buf[0 .. n + 1]);
    linux.exit_group(if (tag == 'O') 0 else 1);
}

fn writeAll(fd: i32, bytes: []const u8) bool {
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

fn readPipe(fd: i32) []const u8 {
    const storage = struct {
        var buf: [512]u8 = undefined;
    };
    var n: usize = 0;
    while (n < storage.buf.len) {
        const got = linux.read(fd, storage.buf[n..].ptr, storage.buf.len - n);
        switch (linux.errno(got)) {
            .SUCCESS => {
                if (got == 0) break;
                n += got;
            },
            .INTR => continue,
            else => break,
        }
    }
    return storage.buf[0..n];
}

fn writeIdMap(pid: i32) bool {
    const uid = linux.getuid();
    const gid = linux.getgid();
    var pbuf: [96]u8 = undefined;
    var text: [96]u8 = undefined;
    const setgroups = std.fmt.bufPrint(&pbuf, "/proc/{d}/setgroups", .{pid}) catch return false;
    if (!writeFile(setgroups, "deny")) return false;
    const uid_text = std.fmt.bufPrint(&text, "{d} {d} 1\n", .{ uid, uid }) catch return false;
    const uid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/uid_map", .{pid}) catch return false;
    if (!writeFile(uid_map, uid_text)) return false;
    const gid_text = std.fmt.bufPrint(&text, "{d} {d} 1\n", .{ gid, gid }) catch return false;
    const gid_map = std.fmt.bufPrint(&pbuf, "/proc/{d}/gid_map", .{pid}) catch return false;
    return writeFile(gid_map, gid_text);
}

fn writeFile(path: []const u8, text: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = terminate(&buf, path) catch return false;
    const fd = linux.open(z, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return false;
    const ok = writeAll(@intCast(fd), text);
    _ = linux.close(@intCast(fd));
    return ok;
}

pub const HostHide = enum { skip, tmpfs, omit_file };

/// How one host path is hidden.
/// A path under the directory `/etc/eb-local` selects an empty tmpfs on that directory when the call hides nothing else.
/// Adding a plain file changes the mechanism: the bind-mounted copy of `/etc` drops the directory, and tmpfs stays unmounted.
/// A plain file directly under `/etc`, including `/etc/eb-local` when that path itself is a file and `/etc/eb-local.conf`, is left out of the `/etc` copy.
pub fn hostHideAction(path: []const u8, etc_eb_local_is_directory: bool, path_is_file: bool) HostHide {
    if ((std.mem.eql(u8, path, "/etc/eb-local") or std.mem.startsWith(u8, path, "/etc/eb-local/")) and etc_eb_local_is_directory)
        return .tmpfs;
    const rest = if (std.mem.startsWith(u8, path, "/etc/")) path["/etc/".len..] else return .skip;
    if (std.mem.indexOfScalar(u8, rest, '/') == null and path_is_file) return .omit_file;
    return .skip;
}

pub fn pathIsDir(path: []const u8) bool {
    return kindOf(path) == .directory;
}

pub fn pathIsFile(path: []const u8) bool {
    return kindOf(path) == .file;
}

pub fn pathIsFileOrLink(path: []const u8) bool {
    const k = kindOf(path) orelse return false;
    return k == .file or k == .sym_link;
}

fn hideHostPaths(fx: *Fixture, paths: []const []const u8) !void {
    var hide_dir = false;
    var files: std.ArrayList([]const u8) = .empty;
    var covers: std.ArrayList([]const u8) = .empty;
    const etc_dir = pathIsDir("/etc/eb-local");
    const etc_link = kindOf("/etc/eb-local") == .sym_link;
    for (paths) |p| {
        if (!exists(p)) continue;
        if (etc_link and (std.mem.eql(u8, p, "/etc/eb-local") or std.mem.startsWith(u8, p, "/etc/eb-local/"))) {
            try files.append(fx.a, "/etc/eb-local");
            continue;
        }
        switch (hostHideAction(p, etc_dir, pathIsFileOrLink(p))) {
            .tmpfs => hide_dir = true,
            .omit_file => try files.append(fx.a, p),
            .skip => {
                if (std.mem.startsWith(u8, p, "/etc/") and p.len > "/etc/".len) {
                    try files.append(fx.a, p);
                } else {
                    try covers.append(fx.a, if (pathIsDir(p)) p else std.fs.path.dirname(p).?);
                }
            },
        }
    }
    for (covers.items) |dir| {
        // An earlier cover can already hide this one.
        if (!exists(dir)) continue;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir_z = try terminate(&buf, dir);
        if (linux.errno(linux.mount("tmpfs", dir_z, "tmpfs", 0, 0)) != .SUCCESS) return error.Skip;
    }
    if (files.items.len == 0) {
        if (!hide_dir) return;
        if (linux.errno(linux.mount("tmpfs", "/etc/eb-local", "tmpfs", 0, 0)) != .SUCCESS) return error.Skip;
        return;
    }
    var omit: std.ArrayList([]const u8) = .empty;
    try omit.appendSlice(fx.a, files.items);
    if (hide_dir) try omit.append(fx.a, "/etc/eb-local");
    try overlayEtc(fx, omit.items, null);
}

const InjectedSite =
    \\project = "/opt/eb-local-hostile-project"
    \\
;

fn injectSiteFile(fx: *Fixture) !void {
    // A host legacy file must not sit beside the injected config.toml.
    // `/etc/eb-local` is omitted too: when that path is a plain file, copying
    // it would block the directory the injected `config.toml` is written into.
    try overlayEtc(fx, &.{ "/etc/eb-local.conf", "/etc/eb-local" }, InjectedSite);
}

/// Reap a child that exits before it asks for an id map.
/// The parent does not write `uid_map` for that pid.
pub fn parentReapsChildThatExitsBeforeReady(fx: *Fixture) !void {
    return reapEarlyChild(fx, false);
}

/// Reap a child that asks for an id map and then exits before reading the reply.
/// The parent still returns.
pub fn parentReapsChildThatExitsAfterReady(fx: *Fixture) !void {
    return reapEarlyChild(fx, true);
}

fn reapEarlyChild(fx: *Fixture, signal_ready: bool) !void {
    _ = fx;
    var ready: [2]i32 = .{ -1, -1 };
    var go: [2]i32 = .{ -1, -1 };
    var result: [2]i32 = .{ -1, -1 };
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    if (linux.errno(linux.pipe2(&result, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.Fork;
    if (rc == 0) {
        if (signal_ready) _ = linux.write(ready[1], "R", 1);
        linux.exit_group(1);
    }
    const pid: i32 = @intCast(rc);
    _ = linux.close(ready[1]);
    _ = linux.close(go[0]);
    _ = linux.close(result[1]);
    var mark: [1]u8 = .{0};
    const ready_ok = readByte(ready[0], &mark) and mark[0] == 'R';
    _ = linux.close(ready[0]);
    if (!ready_ok) {
        _ = linux.close(go[1]);
        _ = linux.close(result[0]);
        _ = waitChild(pid);
        return;
    }
    if (!writeIdMap(pid)) {
        _ = linux.write(go[1], "X", 1);
    } else {
        _ = linux.write(go[1], "G", 1);
    }
    _ = linux.close(go[1]);
    _ = linux.close(result[0]);
    _ = waitChild(pid);
}

fn overlayEtc(fx: *Fixture, omit: []const []const u8, site_text: ?[]const u8) !void {
    const scratch = try join(fx.a, &.{ fx.root, "etc-mask" });
    std.Io.Dir.cwd().createDirPath(io, scratch) catch return error.Skip;
    var zbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const scratch_z = try terminate(&zbuf, scratch);
    if (linux.errno(linux.mount("tmpfs", scratch_z, "tmpfs", 0, 0)) != .SUCCESS) return error.Skip;
    const tree = try join(fx.a, &.{ scratch, "etc" });
    try std.Io.Dir.cwd().createDirPath(io, tree);
    try copyTree(fx.a, "/etc", tree, omit);
    if (site_text) |text| {
        const dir = try join(fx.a, &.{ tree, "eb-local" });
        try std.Io.Dir.cwd().createDirPath(io, dir);
        const file = try join(fx.a, &.{ dir, "config.toml" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = text });
        try chmodPath(file, 0o644);
    }
    var tbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tree_z = try terminate(&tbuf, tree);
    if (linux.errno(linux.mount(tree_z, "/etc", null, linux.MS.BIND, 0)) != .SUCCESS) return error.Skip;
}

fn omitted(path: []const u8, omit: []const []const u8) bool {
    for (omit) |item| {
        if (std.mem.eql(u8, path, item)) return true;
        if (item.len < path.len and std.mem.startsWith(u8, path, item) and path[item.len] == '/') return true;
    }
    return false;
}

fn copyTree(a: std.mem.Allocator, src: []const u8, dst: []const u8, omit: []const []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(io, src, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return) |ent| {
        if (ent.name.len == 0 or std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
        const from = join(a, &.{ src, ent.name }) catch continue;
        if (omitted(from, omit)) continue;
        const to = join(a, &.{ dst, ent.name }) catch continue;
        const kind = if (ent.kind == .unknown) (kindOf(from) orelse continue) else ent.kind;
        switch (kind) {
            .directory => {
                std.Io.Dir.cwd().createDirPath(io, to) catch continue;
                copyMode(from, to);
                copyTree(a, from, to, omit) catch {};
            },
            .file => copyFile(a, from, to),
            .sym_link => copyLink(from, to),
            else => {},
        }
    }
}

fn copyFile(a: std.mem.Allocator, from: []const u8, to: []const u8) void {
    const data = std.Io.Dir.cwd().readFileAlloc(io, from, a, .limited(32 << 20)) catch return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = to, .data = data }) catch return;
    copyMode(from, to);
}

fn copyLink(from: []const u8, to: []const u8) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.readLinkAbsolute(io, from, &buf) catch return;
    std.Io.Dir.cwd().symLink(io, buf[0..n], to, .{}) catch return;
}

fn copyMode(from: []const u8, to: []const u8) void {
    const st = std.Io.Dir.cwd().statFile(io, from, .{ .follow_symlinks = false }) catch return;
    chmodPath(to, st.permissions.toMode() & 0o7777) catch {};
}

/// `ModeGuard` stores the mode `readonlyDir` restores.
pub const ModeGuard = struct {
    path: []const u8,
    previous: linux.mode_t,

    /// Restore the mode captured when the directory was made read-only.
    pub fn restore(self: ModeGuard) void {
        chmodPath(self.path, self.previous) catch {};
    }
};

/// Make `path` mode 0555 until `restore` runs.
/// A read-only output directory is how the overlay tests refuse a write without a mount.
pub fn readonlyDir(path: []const u8) !ModeGuard {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return error.Stat;
    const previous = st.permissions.toMode() & 0o7777;
    try chmodPath(path, 0o555);
    return .{ .path = path, .previous = previous };
}

/// Create a symlink at `link_path` that points at an absent `target_path`.
pub fn danglingSymlink(link_path: []const u8, target_path: []const u8) !void {
    if (exists(target_path)) return error.TargetExists;
    try std.Io.Dir.cwd().symLink(io, target_path, link_path, .{});
}

/// Skip, or fail under `EB_LOCAL_REQUIRE_TOOLS`, when the process is root.
/// Mode 0555 does not stop root from creating a file.
pub fn requireNonRoot(fx: *Fixture) !void {
    if (linux.getuid() == 0) return skipOrFail(fx, "a read-only directory does not stop root");
}

/// The bash, env and chmod names a private tools directory links.
pub const private_tool_names = [_][]const u8{ "bash", "env", "chmod" };

const host_tool_names = [_][]const u8{
    "sh",         "rm",      "mkdir",   "cat",      "stat",     "python3",  "touch",
    "awk",        "tr",      "uname",   "readlink", "cp",       "mv",       "ln",
    "ls",         "sleep",   "ps",      "kill",     "grep",     "sed",      "mktemp",
    "head",       "od",      "zsh",     "true",     "false",    "id",       "date",
    "sort",       "uniq",    "wc",      "tee",      "dirname",  "basename", "gzip",
    "tar",        "install", "diff",    "realpath", "which",    "locale",   "getconf",
    "perl",       "gcc",     "cc",      "c++",      "g++",      "gfortran", "ld",
    "as",         "ar",      "ranlib",  "readelf",  "objdump",  "cmake",    "make",
    "pkg-config", "git",     "find",    "xargs",    "cut",      "paste",    "file",
    "dash",       "nice",    "timeout", "setsid",   "hostname", "whoami",   "getent",
    "strip",      "nm",      "strings", "nproc",    "lscpu",    "clang",    "clang++",
    "bzip2",      "xz",      "unzip",   "patch",    "ninja",    "cmp",      "unshare",
    "mount",
};

fn hostTools(a: std.mem.Allocator, tools: []const u8) ![]u8 {
    const path = try privateTools(a, tools, &private_tool_names);
    for (host_tool_names) |name| try linkOptionalTool(a, tools, name);
    return path;
}

fn callerExecutable(a: std.mem.Allocator, search: []const u8, name: []const u8) ![]u8 {
    var it = std.mem.splitScalar(u8, search, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = try std.fs.path.join(a, &.{ dir, name });
        const st = std.Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = true }) catch continue;
        if (st.kind == .file and (st.permissions.toMode() & 0o111) != 0) return absolutePath(a, full);
    }
    return error.ToolMissing;
}

/// Create TOOLS and link each name in NAMES to the executable the caller's PATH finds for it.
pub fn privateTools(a: std.mem.Allocator, tools: []const u8, names: []const []const u8) ![]u8 {
    try std.Io.Dir.cwd().createDirPath(io, tools);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    const search = env.get("PATH") orelse "/usr/bin:/bin";
    for (names) |name| {
        const target = try callerExecutable(a, search, name);
        const link = try std.fs.path.join(a, &.{ tools, name });
        var zt: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
        var zl: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
        if (target.len >= zt.len or link.len >= zl.len) return error.NameTooLong;
        @memcpy(zt[0..target.len], target);
        zt[target.len] = 0;
        @memcpy(zl[0..link.len], link);
        zl[link.len] = 0;
        const rc = linux.symlinkat(zt[0..target.len :0].ptr, linux.AT.FDCWD, zl[0..link.len :0].ptr);
        const err = linux.errno(rc);
        if (err != .SUCCESS and err != .EXIST) return error.LinkFailed;
    }
    return a.dupe(u8, tools);
}

/// Link NAME into TOOLS when the caller's PATH finds it, and leave TOOLS as it is otherwise.
pub fn linkOptionalTool(a: std.mem.Allocator, tools: []const u8, name: []const u8) !void {
    _ = privateTools(a, tools, &.{name}) catch |err| switch (err) {
        error.ToolMissing => return,
        else => return err,
    };
}
