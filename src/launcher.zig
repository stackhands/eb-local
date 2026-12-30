//! Native build and extend launchers.
//! `eb-local __build-launch` and `eb-local __extend-launch` run this code.
//! Lmod is executed directly through `zig_common.lmod`.
//! A test-ops build applies fixture module functions through `fixtureOp`.
//! That double does not start a shell.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const cli = common.cli;
const testscratch = @import("testscratch.zig");
const Allocator = std.mem.Allocator;
const Builder = common.env.Builder;

/// Lmod and each executed program receive this map as their environment.
pub const Env = struct {
    b: *Builder,

    /// The value of `name`, or null when it is unset.
    pub fn get(e: Env, name: []const u8) ?[]const u8 {
        return e.b.get(name);
    }

    /// Set `name` to `value`.
    pub fn set(e: Env, name: []const u8, value: []const u8) void {
        e.b.set(name, value) catch std.process.exit(1);
    }

    /// Remove `name`.
    pub fn unset(e: Env, name: []const u8) void {
        e.b.unset(name);
    }

    /// The environment block passed to a child process.
    pub fn envp(e: Env) proc.Envp {
        return e.b.envp() catch std.process.exit(1);
    }
};

/// `v` when it is a non-empty string, otherwise null.
pub fn nonempty(v: ?[]const u8) ?[]const u8 {
    const x = v orelse return null;
    return if (x.len == 0) null else x;
}

/// Format `f` into an allocated string, and exit with status 1 when allocation fails.
pub fn fmt(a: Allocator, comptime f: []const u8, args: anytype) []u8 {
    return std.fmt.allocPrint(a, f, args) catch std.process.exit(1);
}

fn say(comptime f: []const u8, args: anytype) void {
    cli.err("eb-local: " ++ f, args);
}

/// Whether `path` is a regular file the caller may execute.
pub fn isExec(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    if (!st.isReg()) return false;
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, path) catch return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, zp.ptr, linux.X_OK, 0)) == .SUCCESS;
}

/// Whether `path` is a regular file the caller may read.
pub fn isReadable(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    if (!st.isReg()) return false;
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, path) catch return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, zp.ptr, linux.R_OK, 0)) == .SUCCESS;
}

/// Whether `path` is a directory.
pub fn isDir(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.isDir();
}

fn isLink(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, false) catch return false;
    return st.isLink();
}

/// Whether `path` exists, without following a final symbolic link.
pub fn exists(path: []const u8) bool {
    _ = fsx.statAt(fsx.cwd, path, false) catch return false;
    return true;
}

/// The executable for `name` on `PATH`, or the absolute path of `name` when it contains a slash; null when no executable file is found.
pub fn which(a: Allocator, e: Env, name: []const u8) ?[]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        return proc.resolveExecutable(a, name, null) catch null;
    }
    return proc.which(a, name, e.get("PATH") orelse "/usr/bin:/bin") catch null;
}

/// `uname -m`, copied into `buf`.
pub fn machine(buf: *[64]u8) []const u8 {
    var u: linux.utsname = undefined;
    _ = linux.uname(&u);
    const name = std.mem.sliceTo(&u.machine, 0);
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return buf[0..n];
}

fn selfPath(buf: *[sys.path_max]u8) ?[]const u8 {
    const n = linux.readlinkat(linux.AT.FDCWD, "/proc/self/exe", buf, buf.len);
    if (linux.errno(n) != .SUCCESS or n == 0 or n >= buf.len) return null;
    return buf[0..n];
}

/// `readlink -m -- PATH`: resolve symbolic links of the existing prefix.
fn canonicalMissing(a: Allocator, path: []const u8) ?[]u8 {
    if (path.len == 0) return null;
    var buf: [sys.path_max]u8 = undefined;
    if (fsx.realpath(fsx.cwd, path, &buf)) |real| {
        return a.dupe(u8, real) catch null;
    } else |_| {}
    const abs = fsx.absPath(a, path) catch return null;
    var rest: std.ArrayList(u8) = .empty;
    var cur: []const u8 = abs;
    while (true) {
        if (fsx.realpath(fsx.cwd, cur, &buf)) |real| {
            if (rest.items.len == 0) return a.dupe(u8, real) catch null;
            if (std.mem.eql(u8, real, "/")) return fmt(a, "/{s}", .{rest.items});
            return fmt(a, "{s}/{s}", .{ real, rest.items });
        } else |_| {}
        const dir = std.fs.path.dirname(cur) orelse return null;
        const base = std.fs.path.basename(cur);
        if (rest.items.len == 0) {
            rest.appendSlice(a, base) catch return null;
        } else {
            const joined = fmt(a, "{s}/{s}", .{ base, rest.items });
            rest.clearRetainingCapacity();
            rest.appendSlice(a, joined) catch return null;
        }
        if (std.mem.eql(u8, dir, cur)) return null;
        cur = dir;
    }
}

const shell_startup = [_][]const u8{ "BASH_ENV", "ENV", "SHELLOPTS", "PS4", "BASHOPTS" };

/// Test builds keep one input for the EasyBuild fixture. Production
/// children inherit none of the test controls.
fn prepareExec(a: Allocator, e: Env) ![]const u8 {
    if (test_bridge) {
        const input = nonempty(e.get("EB_LOCAL_TEST_PRELUDE")) orelse nonempty(e.get("EB_LOCAL_TEST_LMOD_BRIDGE")) orelse "";
        const saved = try a.dupe(u8, input);
        e.unset("EB_LOCAL_TEST_LMOD_BRIDGE");
        e.unset("EB_LOCAL_TEST_PRELUDE");
        return saved;
    }
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    for (e.b.names.items) |name| {
        if (std.mem.startsWith(u8, name, "EB_LOCAL_TEST_")) try names.append(a, name);
    }
    for (names.items) |name| e.unset(name);
    return "";
}

fn execProgram(a: Allocator, e: Env, argv: []const []const u8) u8 {
    if (argv.len == 0) return 127;
    const fixture = prepareExec(a, e) catch return 1;
    for (shell_startup) |name| e.unset(name);
    var exe: []const u8 = which(a, e, argv[0]) orelse {
        say("{s}: command not found\n", .{argv[0]});
        return 127;
    };
    var argv_use = argv;
    if (test_bridge) {
        if (fixtureEb(a, e, exe, argv, fixture)) |plan| {
            if (plan.code) |code| return code;
            exe = plan.exe;
            argv_use = plan.argv;
        }
    }
    const zexe = a.dupeSentinel(u8, exe, 0) catch return 1;
    const zargv = a.allocSentinel(?[*:0]const u8, argv_use.len, null) catch return 1;
    for (argv_use, 0..) |arg, i| zargv[i] = (a.dupeSentinel(u8, arg, 0) catch return 1).ptr;
    const rc = linux.execve(zexe.ptr, zargv.ptr, e.envp());
    say("cannot run {s} ({s})\n", .{ exe, sys.describeErrno(linux.errno(rc)) });
    return 126;
}

/// Run `argv` and keep its output, or null when it cannot start.
pub fn runCaptured(a: Allocator, e: Env, argv: []const []const u8) ?proc.Result {
    const exe = which(a, e, argv[0]) orelse return null;
    return proc.run(a, exe, argv, e.envp(), .{
        .stdout_limit = 1 << 20,
        .stderr_limit = 64 << 10,
        .timeout_ms = 60_000,
        .exec_error = true,
    }) catch null;
}

fn trimNl(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and text[end - 1] == '\n') end -= 1;
    return text[0..end];
}

/// A builder filled with every variable in `env`.
pub fn builderFrom(a: Allocator, env: *const std.process.Environ.Map) Builder {
    var b: Builder = .init(a);
    var it = env.iterator();
    while (it.next()) |kv| b.set(kv.key_ptr.*, kv.value_ptr.*) catch std.process.exit(1);
    return b;
}

fn lmodBeside(a: Allocator, init_file: []const u8) ?[]u8 {
    const init_dir = std.fs.path.dirname(init_file) orelse return null;
    const pkg = std.fs.path.dirname(init_dir) orelse return null;
    const candidate = std.fs.path.join(a, &.{ pkg, "libexec", "lmod" }) catch return null;
    if (isExec(candidate)) return candidate;
    return null;
}

fn eessiLmod(a: Allocator, repo: []const u8, version: []const u8) ?[]u8 {
    var mbuf: [64]u8 = undefined;
    const arch = machine(&mbuf);
    const lmod_version = if (std.mem.eql(u8, version, "2023.06")) "2025.06" else version;
    const candidate = fmt(a, "{s}/versions/{s}/compat/linux/{s}/usr/share/Lmod/libexec/lmod", .{ repo, lmod_version, arch });
    if (isExec(candidate)) return candidate;
    return null;
}

fn oneSegment(v: []const u8) bool {
    if (v.len == 0 or std.mem.indexOf(u8, v, "..") != null) return false;
    for (v) |ch| switch (ch) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

fn stripTrailingSlashes(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    return path[0..end];
}

/// Record the Lmod executable the way Lmod's own init does.
fn bindLmod(a: Allocator, e: Env, lmod_cmd: []const u8) void {
    e.set("LMOD_CMD", lmod_cmd);
    if (e.get("LMOD_ROOT") == null) e.set("LMOD_ROOT", "");
    const lmod_dir = std.fs.path.dirname(lmod_cmd) orelse return;
    e.set("LMOD_DIR", lmod_dir);
    if (std.fs.path.dirname(lmod_dir)) |pkg| {
        e.set("LMOD_PKG", pkg);
        e.set("MODULESHOME", pkg);
    }
    _ = a;
}

const test_bridge = builtin.is_test or build_options.test_ops;

/// One Lmod operation, or null when Lmod cannot run.
/// A test-ops build applies a fixture module function as data.
pub fn lmodOp(a: Allocator, e: Env, lmod_cmd: []const u8, op: []const u8, args: []const []const u8) ?common.lmod.OpResult {
    var cause: ?anyerror = null;
    return lmodOpCause(a, e, lmod_cmd, op, args, &cause);
}

fn lmodOpCause(a: Allocator, e: Env, lmod_cmd: []const u8, op: []const u8, args: []const []const u8, cause: *?anyerror) ?common.lmod.OpResult {
    if (test_bridge) {
        if (e.get("EB_LOCAL_TEST_LMOD_BRIDGE") != null) {
            return fixtureOp(a, e, op, args) orelse {
                cause.* = error.FixtureUnreadable;
                return null;
            };
        }
    }
    return common.lmod.applyOp(a, lmod_cmd, e.b, op, args, .{ .stderr_limit = 256 << 10 }) catch |err| {
        cause.* = err;
        return null;
    };
}

fn lmodFailure(res: common.lmod.OpResult) u8 {
    const code = res.term.code();
    if (code == 0) return 1;
    return @intCast(@min(code, 255));
}

fn isEessiInit(init_file: []const u8) bool {
    return std.mem.endsWith(u8, init_file, "/init/lmod/bash") or std.mem.endsWith(u8, init_file, "/init/lmod/sh");
}

const EessiInitAt = struct { repo: []const u8, version: []const u8 };

/// The repository and version of an EESSI init at REPO/versions/VER/init/lmod/bash.
fn eessiInitAt(init_file: []const u8) ?EessiInitAt {
    const lmod_dir = std.fs.path.dirname(init_file) orelse return null;
    const init_parent = std.fs.path.dirname(lmod_dir) orelse return null;
    const version_dir = std.fs.path.dirname(init_parent) orelse return null;
    const versions = std.fs.path.dirname(version_dir) orelse return null;
    const repo = std.fs.path.dirname(versions) orelse return null;
    return .{ .repo = repo, .version = std.fs.path.basename(version_dir) };
}

fn eessiAlready(e: Env) bool {
    return std.mem.eql(u8, e.get("__Init_EESSI_Default_Modules") orelse "", "1");
}

/// The EESSI version an init at `version` selects, as EESSI's own init selects it.
fn eessiVersionFor(e: Env, version: []const u8) []const u8 {
    const default_version = nonempty(e.get("__EESSI_VERSION_USED_FOR_INIT")) orelse version;
    return if (eessiAlready(e)) version else (nonempty(e.get("EESSI_VERSION")) orelse default_version);
}

/// Reproduce EESSI's own Lmod init in Zig and return EESSI's Lmod executable, or null when `init_file` leads to no EESSI Lmod executable.
pub fn applyEessiInit(a: Allocator, e: Env, init_file: []const u8, quiet: bool) ?[]u8 {
    const at = eessiInitAt(init_file) orelse return null;
    const repo = at.repo;
    const already = eessiAlready(e);
    const eessi_version = eessiVersionFor(e, at.version);
    const lmod_cmd = eessiLmod(a, repo, eessi_version) orelse return null;

    const internal = nonempty(e.get("EESSI_CVMFS_REPO")) orelse "/cvmfs/software.eessi.io";
    // EESSI's init assigns EESSI_VERSION without exporting it.
    const version_exported = e.get("EESSI_VERSION") != null;
    if (version_exported) e.set("EESSI_VERSION", eessi_version);
    if (nonempty(e.get("__EESSI_VERSION_USED_FOR_INIT")) == null) e.set("__EESSI_VERSION_USED_FOR_INIT", eessi_version);
    const prepend = e.get("EESSI_DEFAULT_MODULES_PREPEND") orelse "";
    const append = e.get("EESSI_DEFAULT_MODULES_APPEND") orelse "";
    var defaults: std.ArrayList(u8) = .empty;
    if (prepend.len > 0) {
        defaults.appendSlice(a, prepend) catch return null;
        defaults.append(a, ':') catch return null;
    }
    defaults.appendSlice(a, fmt(a, "EESSI/{s}", .{eessi_version})) catch return null;
    if (append.len > 0) {
        defaults.append(a, ':') catch return null;
        defaults.appendSlice(a, append) catch return null;
    }
    e.set("LMOD_SYSTEM_DEFAULT_MODULES", defaults.items);
    if (!already) {
        if (nonempty(e.get("EESSI_NO_MODULE_PURGE_ON_INIT")) == null) {
            if (nonempty(e.get("LMOD_CMD"))) |prior| {
                if (proc.resolveExecutable(a, prior, e.get("PATH")) catch null) |resolved| {
                    if (lmodOp(a, e, resolved, "purge", &.{})) |res| {
                        const ok = !res.failed;
                        res.deinit(a);
                        if (ok and !quiet) cli.put(1, "Modules purged before initialising EESSI\n");
                    }
                }
            }
        }
        e.unset("__LMOD_REF_COUNT_MODULEPATH");
        e.unset("_ModuleTable001_");
        if (nonempty(e.get("PS1")) != null) {
            if (std.mem.eql(u8, e.get("EESSI_MODULE_UPDATE_PS1") orelse "", "0")) {
                e.unset("EESSI_MODULE_UPDATE_PS1");
            } else {
                e.set("EESSI_MODULE_UPDATE_PS1", "1");
            }
        }
        const extra = e.get("EESSI_EXTRA_MODULEPATH") orelse "";
        if (extra.len > 0) {
            e.set("MODULEPATH", fmt(a, "{s}/init/modules:{s}", .{ internal, extra }));
        } else {
            e.set("MODULEPATH", fmt(a, "{s}/init/modules", .{internal}));
        }
        bindLmod(a, e, lmod_cmd);
        if (lmodOp(a, e, lmod_cmd, "--initial_load", &.{ "--no_redirect", "restore" })) |res| {
            if (res.stderr.len > 0) cli.put(2, res.stderr);
            res.deinit(a);
        }
        if (!quiet) {
            cli.put(1, fmt(a, "EESSI has selected {s} as the compatible CPU target for EESSI/{s}\n", .{ e.get("EESSI_SOFTWARE_SUBDIR") orelse "", eessi_version }));
            if (nonempty(e.get("EESSI_ACCEL_SUBDIR"))) |acc| {
                cli.put(1, fmt(a, "EESSI has selected {s} as the compatible accelerator target for EESSI/{s}\n", .{ acc, eessi_version }));
            } else {
                cli.put(1, "EESSI did not identify an accelerator on the system\n");
            }
            cli.put(1, "(for debug information when loading the EESSI module, set the environment variable EESSI_MODULE_DEBUG_INIT)\n");
        }
    } else {
        bindLmod(a, e, lmod_cmd);
        if (lmodOp(a, e, lmod_cmd, "reset", &.{})) |res| res.deinit(a);
    }
    return lmod_cmd;
}

fn hostLmod(a: Allocator, e: Env, init_file: []const u8) ?[]u8 {
    return lmodBeside(a, init_file) orelse blk: {
        if (!std.mem.eql(u8, init_file, "/etc/profile.d/lmod.sh")) return null;
        break :blk (common.lmod.findCmd(a, common.env.Env.fromEnvp(e.envp())) catch null) orelse return null;
    };
}

/// Lmod's own init/bash sets LMOD_CMD and defines module.
fn applyHostLmod(a: Allocator, e: Env, init_file: []const u8) ?[]u8 {
    const lmod_cmd = hostLmod(a, e, init_file) orelse return null;
    bindLmod(a, e, lmod_cmd);
    return lmod_cmd;
}

/// Whether `locateLmod` can run Lmod from the readable init `init_file`.
/// `env` does not change, and a test-ops build installs no double.
pub fn runsLmodFrom(a: Allocator, env: *const std.process.Environ.Map, init_file: []const u8) bool {
    var builder = builderFrom(a, env);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    if (test_bridge and fixtureInit(a, e, init_file) != null) return true;
    if (isEessiInit(init_file)) {
        const at = eessiInitAt(init_file) orelse return false;
        return eessiLmod(a, at.repo, eessiVersionFor(e, at.version)) != null;
    }
    return hostLmod(a, e, init_file) != null;
}

fn hostLmodInit(a: Allocator, e: Env) []const u8 {
    const pkg = nonempty(e.get("LMOD_PKG")) orelse "/usr/share/lmod/lmod";
    return std.fs.path.join(a, &.{ pkg, "init", "bash" }) catch std.process.exit(1);
}

/// The EESSI Lmod init for `EESSI_CVMFS_REPO` and `EESSI_VERSION`.
/// A repository containing `..`, a version that is not one segment, or a version that starts with `.` gives an empty string.
pub fn eessiInitOf(a: Allocator, repo_value: ?[]const u8, ver_value: ?[]const u8) []const u8 {
    const repo_raw = repo_value orelse "";
    if (std.mem.indexOf(u8, repo_raw, "..") != null) return "";
    const repo = nonempty(repo_raw) orelse "/cvmfs/software.eessi.io";
    const ver = nonempty(ver_value) orelse "2026.06";
    if (!oneSegment(ver) or ver[0] == '.') return "";
    return fmt(a, "{s}/versions/{s}/init/lmod/bash", .{ repo, ver });
}

fn eessiInit(a: Allocator, e: Env) []const u8 {
    return eessiInitOf(a, e.get("EESSI_CVMFS_REPO"), e.get("EESSI_VERSION"));
}

fn lmodOrder(a: Allocator, e: Env) [3][]const u8 {
    const pkg_raw = e.get("LMOD_PKG") orelse "";
    const pkg = if (pkg_raw.len > 0 and std.mem.indexOf(u8, pkg_raw, "..") == null and std.mem.indexOfScalar(u8, pkg_raw, '\n') == null) pkg_raw else "";
    const host = if (pkg.len > 0) hostLmodInit(a, e) else "/usr/share/lmod/lmod/init/bash";
    const eessi = eessiInit(a, e);
    return if (pkg.len > 0) .{ host, eessi, "/etc/profile.d/lmod.sh" } else .{ eessi, host, "/etc/profile.d/lmod.sh" };
}

/// An empty entry of the Lmod init order is listed as `absent`.
pub fn listedInit(file: []const u8) []const u8 {
    return if (file.len == 0) "absent" else file;
}

/// Find Lmod in the order the caller-shell Lmod init selects an init, without a shell.
/// `tried` receives the order this search builds before it opens an init.
fn locateLmod(a: Allocator, e: Env, quiet_eessi: bool, tried: *[3][]const u8) ?[]u8 {
    if (test_bridge) {
        if (nonempty(e.get("EB_LOCAL_TEST_PRELUDE"))) |prelude| {
            if (fixtureAttach(a, e, prelude)) |lmod| return lmod;
        }
    }
    tried.* = lmodOrder(a, e);
    for (tried.*) |file| {
        if (file.len == 0 or !isReadable(file)) continue;
        if (isEessiInit(file)) {
            if (applyEessiInit(a, e, file, quiet_eessi)) |l| return l;
            if (test_bridge) {
                if (fixtureAttach(a, e, file)) |l| return l;
            }
        } else if (applyHostLmod(a, e, file)) |l| return l else if (test_bridge) {
            if (fixtureAttach(a, e, file)) |l| return l;
        }
    }
    return null;
}

/// Whether `init_file` defines Lmod's module command, without a shell.
/// True when `runsLmodFrom` holds, or when the init or a file it sources defines `module` as a function or alias.
pub fn probeInit(a: Allocator, env: *const std.process.Environ.Map, init_file: []const u8) bool {
    if (init_file.len == 0 or !isReadable(init_file)) return false;
    if (runsLmodFrom(a, env, init_file)) return true;
    var builder = builderFrom(a, env);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    const text = readText(a, init_file) orelse return false;
    if (textDefinesModule(text)) return true;
    return followSourceWith(a, e, text, textDefinesModule) != null;
}

/// The install variables a build clears. The test artifact can name another list.
fn installNames(a: Allocator, e: Env) []const []const u8 {
    if (test_bridge) {
        if (nonempty(e.get("EB_LOCAL_TEST_INSTALL_VARS"))) |value| {
            var names: std.ArrayList([]const u8) = .empty;
            var words = std.mem.tokenizeScalar(u8, value, ' ');
            while (words.next()) |word| {
                for (word) |ch| {
                    if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return &install_names;
                }
                names.append(a, word) catch return &install_names;
            }
            if (names.items.len == install_names.len) return names.items;
        }
    }
    return &install_names;
}

/// A fixture `unset` writes one line per call to CONTROL_ROOT/unset.log.
/// The groups are the four lines `env` prints, so a build and `env` share one list.
fn recordFixtureUnset(a: Allocator, e: Env, names: []const []const u8) void {
    const prelude = e.get("EB_LOCAL_TEST_PRELUDE") orelse return;
    const text = readText(a, prelude) orelse return;
    if (std.mem.indexOf(u8, text, "unset.log") == null) return;
    const root = e.get("CONTROL_ROOT") orelse return;
    const groups = [_]usize{ 4, 1, 3, 4 };
    var body: std.ArrayList(u8) = .empty;
    var next: usize = 0;
    for (groups) |size| {
        if (next >= names.len) break;
        const end = @min(names.len, next + size);
        for (names[next..end], 0..) |name, i| {
            if (i != 0) body.append(a, ' ') catch return;
            body.appendSlice(a, name) catch return;
        }
        body.append(a, '\n') catch return;
        next = end;
    }
    const path = fmt(a, "{s}/unset.log", .{root});
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch return;
    defer sys.close(fd);
    sys.writeAll(fd, body.items) catch return;
}

/// EESSI's Lmod for the extend launcher, or a test fixture's module function.
fn extendLmod(a: Allocator, e: Env, init: []const u8) ?[]u8 {
    if (test_bridge) {
        if (nonempty(e.get("EB_LOCAL_TEST_PRELUDE"))) |prelude| {
            if (fixtureDefines(a, prelude)) {
                if (fixtureAttach(a, e, init)) |l| return l;
            }
        }
    }
    if (applyEessiInit(a, e, init, false)) |l| return l;
    if (test_bridge) {
        if (fixtureAttach(a, e, init)) |l| return l;
    }
    return null;
}

const keep_names = [_][]const u8{
    "WORKING_DIR",    "TMPDIR",     "TMP",                  "TEMP",                 "EASYBUILD_BUILDPATH", "EASYBUILD_TMPDIR",
    "XDG_CACHE_HOME", "CARGO_HOME", "EASYBUILD_SOURCEPATH", "EASYBUILD_TMP_LOGDIR",
};

const install_names = [_][]const u8{
    "EESSI_CVMFS_INSTALL",               "EESSI_SITE_INSTALL",            "EESSI_USER_INSTALL",
    "EESSI_PROJECT_INSTALL",             "EESSI_SITE_SOFTWARE_PREFIX",    "EESSI_SOFTWARE_SUBDIR_OVERRIDE",
    "EESSI_ACCELERATOR_TARGET_OVERRIDE", "EESSI_OVERRIDE_GPU_CHECK",      "EASYBUILD_INSTALLPATH",
    "EASYBUILD_INSTALLPATH_SOFTWARE",    "EASYBUILD_INSTALLPATH_MODULES", "EASYBUILD_PREFIX",
};

const Saved = struct {
    values: [keep_names.len]?[]const u8,

    fn take(a: Allocator, e: Env) Saved {
        var s: Saved = undefined;
        for (keep_names, 0..) |name, i| {
            s.values[i] = if (e.get(name)) |v| (a.dupe(u8, v) catch std.process.exit(1)) else null;
        }
        return s;
    }

    fn restore(s: Saved, e: Env) void {
        for (keep_names, 0..) |name, i| {
            e.set(name, s.values[i] orelse "");
        }
    }

    fn get(s: Saved, name: []const u8) []const u8 {
        for (keep_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return s.values[i] orelse "";
        return "";
    }
};

fn loadModule(a: Allocator, e: Env, lmod_cmd: []const u8, name: []const u8) bool {
    const res = lmodOp(a, e, lmod_cmd, "load", &.{name}) orelse {
        say("could not load {s}:\n", .{name});
        return false;
    };
    defer res.deinit(a);
    if (!res.failed) return true;
    say("could not load {s}:\n", .{name});
    var it = std.mem.splitScalar(u8, trimNl(res.stderr), '\n');
    while (it.next()) |line| {
        if (line.len == 0) cli.err("\n", .{}) else cli.err("  {s}\n", .{line});
    }
    return false;
}

fn applyHostCa(e: Env) void {
    if (isReadable("/etc/ssl/certs/ca-certificates.crt")) return;
    const candidates = [_][]const u8{
        "/etc/pki/tls/certs/ca-bundle.crt",
        "/etc/ssl/ca-bundle.pem",
        "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
    };
    for (candidates) |path| {
        if (!isReadable(path)) continue;
        if (nonempty(e.get("SSL_CERT_FILE")) == null) e.set("SSL_CERT_FILE", path);
        if (nonempty(e.get("CARGO_HTTP_CAINFO")) == null) e.set("CARGO_HTTP_CAINFO", path);
        return;
    }
}

/// Whether `name` is a `CARGO_TARGET_*_LINKER` or `CARGO_TARGET_*_RUSTFLAGS` variable.
pub fn cargoTargetName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "CARGO_TARGET_")) return false;
    if (!(std.mem.endsWith(u8, name, "_LINKER") or std.mem.endsWith(u8, name, "_RUSTFLAGS"))) return false;
    for (name) |ch| switch (ch) {
        'A'...'Z', '0'...'9', '_' => {},
        else => return false,
    };
    return true;
}

fn rustcHost(a: Allocator, e: Env) []const u8 {
    const rustc = which(a, e, "rustc") orelse return "";
    const r = proc.run(a, rustc, &.{ rustc, "-vV" }, e.envp(), .{ .stdout_limit = 64 << 10, .stderr_limit = 0, .timeout_ms = 30_000 }) catch return "";
    if (r.term.code() != 0) return "";
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "host:")) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        _ = words.next();
        return words.next() orelse "";
    }
    return "";
}

/// `triple` with `-` turned into `_` and letters turned into capitals, for `CARGO_TARGET_` names.
pub fn tripleEnv(a: Allocator, triple: []const u8) []u8 {
    const out = a.dupe(u8, triple) catch std.process.exit(1);
    for (out) |*ch| {
        if (ch.* == '-') ch.* = '_' else ch.* = std.ascii.toUpper(ch.*);
    }
    return out;
}

fn applyCargoLinker(a: Allocator, e: Env) void {
    const drop = [_][]const u8{
        "RUSTC_WRAPPER",             "CARGO_BUILD_RUSTC_WRAPPER",   "RUSTC_WORKSPACE_WRAPPER",         "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS",
        "CMAKE_C_COMPILER_LAUNCHER", "CMAKE_CXX_COMPILER_LAUNCHER", "CMAKE_Fortran_COMPILER_LAUNCHER",
    };
    for (drop) |name| e.unset(name);
    var names: std.ArrayList([]const u8) = .empty;
    for (e.b.names.items) |name| if (cargoTargetName(name)) names.append(a, name) catch std.process.exit(1);
    for (names.items) |name| e.unset(name);
    const triple = rustcHost(a, e);
    const triple_env = tripleEnv(a, triple);
    const cc = nonempty(e.get("CC")) orelse "gcc";
    const mode = e.get("EB_LOCAL_DEV_STATIC") orelse "";
    if (std.mem.eql(u8, mode, "musl")) {
        e.unset("LINKER");
    } else {
        e.set("LINKER", cc);
        if (triple_env.len > 0) e.set(fmt(a, "CARGO_TARGET_{s}_LINKER", .{triple_env}), cc);
    }
    if ((std.mem.eql(u8, mode, "exec") or std.mem.eql(u8, mode, "pie")) and triple_env.len > 0) {
        e.set(fmt(a, "CARGO_TARGET_{s}_RUSTFLAGS", .{triple_env}), "-C target-feature=+crt-static");
    }
}

fn anyLinkOn(path: []const u8) bool {
    var link = path;
    while (link.len > 0 and !std.mem.eql(u8, link, "/")) {
        if (isLink(link)) return true;
        link = std.fs.path.dirname(link) orelse break;
    }
    return false;
}

fn firstLink(path: []const u8) ?[]const u8 {
    var link = path;
    while (link.len > 0 and !std.mem.eql(u8, link, "/")) {
        if (isLink(link)) return link;
        link = std.fs.path.dirname(link) orelse break;
    }
    return null;
}

fn collapseSlashes(a: Allocator, path: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |ch| {
        if (ch == '/' and out.items.len > 0 and out.items[out.items.len - 1] == '/') continue;
        out.append(a, ch) catch std.process.exit(1);
    }
    return out.items;
}

fn extendInside(a: Allocator, root: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return path.len > 0 and path[0] == '/';
    if (std.mem.eql(u8, path, root)) return true;
    const prefix = fmt(a, "{s}/", .{stripTrailingSlashes(root)});
    defer a.free(prefix);
    return std.mem.startsWith(u8, path, prefix);
}

fn extendBelow(a: Allocator, root: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return path.len > 1 and path[0] == '/';
    const prefix = fmt(a, "{s}/", .{root});
    defer a.free(prefix);
    return std.mem.startsWith(u8, path, prefix);
}

fn underVersions(installpath: []const u8, prefix: []const u8) bool {
    const head = std.fmt.allocPrint(std.heap.page_allocator, "{s}/versions/", .{prefix}) catch return false;
    return std.mem.startsWith(u8, installpath, head) and installpath.len > head.len;
}

/// Apply `export NAME=VALUE` and `unset NAME` lines from eessi-arch-guard --shell.
fn applyGuardDelta(a: Allocator, e: Env, text: []const u8) void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "export ")) {
            const body = line["export ".len..];
            const eq = std.mem.indexOfScalar(u8, body, '=') orelse continue;
            const name = body[0..eq];
            var value = body[eq + 1 ..];
            if (value.len >= 2 and value[0] == '\'' and value[value.len - 1] == '\'') {
                value = std.mem.replaceOwned(u8, a, value[1 .. value.len - 1], "'\"'\''", "'") catch value[1 .. value.len - 1];
            }
            if (common.env.validName(name)) e.set(name, value);
        } else if (std.mem.startsWith(u8, line, "unset ")) {
            var words = std.mem.tokenizeScalar(u8, line["unset ".len..], ' ');
            while (words.next()) |name| if (common.env.validName(name)) e.unset(name);
        }
    }
}

/// Run FILE directly with ARG and return its result, or null when FILE is not executable or does not start.
pub fn runExternal(a: Allocator, e: Env, file: []const u8, arg: []const u8) ?proc.Result {
    // EESSI's eessi_archdetect.sh is EESSI's own program.
    // Run that file directly. This launcher does not start a shell for it.
    if (!isExec(file)) return null;
    return proc.run(a, file, &.{ file, arg }, e.envp(), .{ .stdout_limit = 4096, .stderr_limit = 0, .timeout_ms = 60_000, .exec_error = true }) catch null;
}

fn forwarderGuard(a: Allocator, e: Env, plan: []const u8, installpath: []const u8, eb_args: []const []const u8) u8 {
    if (plan.len == 0 or !isExec(plan)) {
        const filter_add = nonempty(e.get("EB_LOCAL_RPATH_FILTER_ADD")) != null;
        const fwd = nonempty(e.get("EB_LOCAL_FWDCHECK_NAMES")) != null;
        const software = fmt(a, "{s}/software", .{installpath});
        if (filter_add or fwd or isDir(software)) {
            var need = filter_add or fwd;
            if (!need) {
                if (isLink(software) or isLink(fmt(a, "{s}/modules", .{installpath}))) need = true;
                if (!need) need = anyChildLink(a, software);
            }
            if (need) {
                say("{s} cannot be run, so the forwarder checks cannot be made; nothing was built.\n", .{if (plan.len > 0) plan else "this eb-local"});
                return 2;
            }
        }
    } else {
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, &.{ plan, "__plan-check", "--guard", "--installpath", installpath, "--" }) catch return 1;
        argv.appendSlice(a, eb_args) catch return 1;
        const r = proc.run(a, plan, argv.items, e.envp(), .{ .stdout_limit = 1 << 20, .stderr_limit = 64 << 10, .timeout_ms = 120_000 }) catch {
            return 1;
        };
        if (r.stderr.len > 0) cli.put(2, r.stderr);
        if (r.term.code() != 0) return @intCast(@min(r.term.code(), 255));
        if (nonempty(e.get("EB_LOCAL_RPATH_FILTER_ADD")) != null) e.set("EASYBUILD_RPATH_FILTER", trimNl(r.stdout));
    }
    for ([_][]const u8{ "EB_LOCAL_RPATH_FILTER_ADD", "EB_LOCAL_PLAN_CHECK", "EB_LOCAL_FWDCHECK_NAMES", "EB_LOCAL_FWDCHECK_MISSING", "EB_LOCAL_FWDCHECK_REPO", "EB_LOCAL_FWDCHECK_TREES" }) |name| e.unset(name);
    e.unset("eb_local_plan_check");
    return 0;
}

fn anyChildLink(a: Allocator, software: []const u8) bool {
    const fd = fsx.openDir(fsx.cwd, software, true) catch return false;
    defer sys.close(fd);
    var it = fsx.DirIter.init(a, fd) catch return false;
    defer it.deinit(a);
    while (it.next() catch null) |entry| {
        const child = fmt(a, "{s}/{s}", .{ software, entry.name });
        if (isLink(child)) return true;
        if (!isDir(child)) continue;
        const cfd = fsx.openDir(fsx.cwd, child, true) catch continue;
        defer sys.close(cfd);
        var cit = fsx.DirIter.init(a, cfd) catch continue;
        defer cit.deinit(a);
        while (cit.next() catch null) |grand| {
            if (isLink(fmt(a, "{s}/{s}", .{ child, grand.name }))) return true;
        }
    }
    return false;
}

fn besideEbPython(a: Allocator, e: Env) void {
    if (nonempty(e.get("EB_PYTHON")) != null) return;
    const launcher = which(a, e, "eb") orelse return;
    var buf: [sys.path_max]u8 = undefined;
    const real = fsx.realpath(fsx.cwd, launcher, &buf) catch return;
    const dir = std.fs.path.dirname(real) orelse return;
    const beside = std.fs.path.join(a, &.{ dir, "python" }) catch return;
    if (!isExec(beside)) return;
    const r = proc.run(a, beside, &.{ beside, "-c", "import easybuild.main" }, e.envp(), .{ .stdout_limit = 4096, .stderr_limit = 0, .timeout_ms = 30_000 }) catch return;
    if (r.term.code() == 0) e.set("EB_PYTHON", beside);
}

fn finishEb(a: Allocator, e: Env, eb_args: []const []const u8) u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, "eb") catch return 1;
    argv.appendSlice(a, eb_args) catch return 1;
    return execProgram(a, e, argv.items);
}

/// `eb-local __build-launch STACK EXTEND INSTALL_VAR PREFIX MODE EBARGS...`
pub fn buildLaunch(a: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    if (args.len < 5) {
        say("__build-launch takes STACK EXTEND INSTALL_VAR PREFIX MODE and eb's arguments\n", .{});
        return 2;
    }
    var builder = builderFrom(a, env);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    const stack = args[0];
    const extend_module = args[1];
    const install_var = args[2];
    const prefix = args[3];
    const mode = args[4];
    var eb_args = args[5..];

    const saved = Saved.take(a, e);
    var tried: [3][]const u8 = .{ "", "", "" };
    const lmod_cmd = locateLmod(a, e, true, &tried) orelse {
        say("no module command found; none of {s}, {s} or {s} defined one\n", .{ listedInit(tried[0]), listedInit(tried[1]), listedInit(tried[2]) });
        return 1;
    };
    bindLmod(a, e, lmod_cmd);

    const avail = lmodOp(a, e, lmod_cmd, "is-avail", &.{stack});
    const stack_avail = if (avail) |res| blk: {
        defer res.deinit(a);
        break :blk !res.failed;
    } else false;
    const repo = nonempty(e.get("EESSI_CVMFS_REPO")) orelse "/cvmfs/software.eessi.io";
    const eessi_modules = fmt(a, "{s}/init/modules", .{repo});
    if (!stack_avail and isDir(eessi_modules)) {
        if (lmodOp(a, e, lmod_cmd, "use", &.{eessi_modules})) |res| res.deinit(a);
    }
    if (lmodOp(a, e, lmod_cmd, "unload", &.{extend_module})) |res| res.deinit(a);

    const names = installNames(a, e);
    if (test_bridge) recordFixtureUnset(a, e, names);
    for (names) |name| e.unset(name);
    applyHostCa(e);
    saved.restore(e);
    e.set(install_var, prefix);

    if (!loadModule(a, e, lmod_cmd, stack)) return 1;
    saved.restore(e);

    if (which(a, e, "eessi-arch-guard")) |guard| {
        const build_path = saved.get("EASYBUILD_BUILDPATH");
        const work = if (std.mem.endsWith(u8, build_path, "/build")) build_path[0 .. build_path.len - "/build".len] else build_path;
        e.set("EESSI_ARCH_GUARD_WORKDIR", work);
        const r = proc.run(a, guard, &.{ guard, "--strict", "--shell" }, e.envp(), .{ .stdout_limit = 1 << 20, .stderr_limit = 64 << 10, .timeout_ms = 120_000 }) catch null;
        e.unset("EESSI_ARCH_GUARD_WORKDIR");
        if (r == null or r.?.term.code() != 0) {
            say("eessi-arch-guard could not select this node's target; nothing was built\n", .{});
            return 1;
        }
        applyGuardDelta(a, e, r.?.stdout);
        saved.restore(e);
    }

    if (!loadModule(a, e, lmod_cmd, extend_module)) return 1;
    saved.restore(e);

    const see = "See \"Where EESSI-extend installs\": https://stackhands.github.io/eb-local/explanation/install-variables.html";
    for ([_][]const u8{ "EESSI_USER_INSTALL", "EESSI_PROJECT_INSTALL", "EESSI_SITE_INSTALL", "EESSI_CVMFS_INSTALL" }) |v| {
        const want_set = std.mem.eql(u8, v, install_var);
        const got = e.get(v);
        const same = if (want_set) (got != null and std.mem.eql(u8, got.?, prefix)) else got == null;
        if (same) continue;
        const what = if (got) |val| fmt(a, "set {s}={s}", .{ v, val }) else fmt(a, "unset {s}", .{v});
        say("loading {s} {s}; this build still installs into {s}, but a shell that loads EESSI-extend by hand keeps the change, and its next load installs elsewhere.\n", .{ extend_module, what, prefix });
        cli.err("  A site Lmod hook that sets an install variable acts only on the next load. {s}\n", .{see});
    }

    for ([_][]const u8{ "EASYBUILD_INSTALLPATH_SOFTWARE", "EASYBUILD_INSTALLPATH_MODULES" }) |v| {
        if (e.get(v)) |val| {
            say("loading {s} set {s}={s}, which would put part of the install outside {s}/versions, the tree eb-local checked; nothing was built.\n", .{ extend_module, v, val, prefix });
            cli.err("  A site Lmod hook or a changed EESSI-extend set it. {s}\n", .{see});
            return 2;
        }
    }
    const installpath = e.get("EASYBUILD_INSTALLPATH") orelse "";
    if (std.mem.indexOf(u8, fmt(a, "/{s}/", .{installpath}), "/../") != null or !underVersions(installpath, prefix)) {
        say("loading {s} set the install path to {s}, outside {s}/versions, the tree eb-local checked; nothing was built.\n", .{ extend_module, if (installpath.len > 0) installpath else "nothing", prefix });
        cli.err("  {s} did not choose it: a site Lmod hook, a changed EESSI-extend, or a character such as - in EESSI_CVMFS_REPO, which EESSI-extend matches as a Lua pattern, did. {s}\n", .{ install_var, see });
        return 2;
    }
    if (firstLink(prefix) != null or firstLink(installpath) != null) {
        say("the install path {s} or {s} is a symbolic link; nothing was built.\n", .{ installpath, prefix });
        return 2;
    }
    const prefix_real = canonicalMissing(a, prefix) orelse "";
    const install_real = canonicalMissing(a, installpath) orelse "";
    if (prefix_real.len == 0 or install_real.len == 0 or !underVersions(install_real, prefix_real)) {
        say("loading {s} set the install path to {s}, outside {s}/versions, the tree eb-local checked; nothing was built.\n", .{ extend_module, if (installpath.len > 0) installpath else "nothing", prefix });
        cli.err("  {s} did not choose it: a site Lmod hook, a changed EESSI-extend, or a character such as - in EESSI_CVMFS_REPO, which EESSI-extend matches as a Lua pattern, did. {s}\n", .{ install_var, see });
        return 2;
    }

    if (nonempty(e.get("EB_LOCAL_SITE_TOOLCHAINS"))) |tools| {
        const ver = nonempty(e.get("EESSI_VERSION")) orelse {
            say("{s} set no EESSI_VERSION; cannot apply build.site_toolchains\n", .{stack});
            return 1;
        };
        const dotted = a.dupe(u8, ver) catch return 1;
        for (dotted) |*ch| if (ch.* == '.') {
            ch.* = '_';
        };
        e.set(fmt(a, "EESSI_SITE_TOP_LEVEL_TOOLCHAINS_{s}", .{dotted}), tools);
    }
    e.unset("EB_LOCAL_SITE_TOOLCHAINS");
    cli.put(1, fmt(a, "eb-local: installing into {s} ({s})\n", .{ prefix, mode }));
    const accel = nonempty(e.get("EESSI_ACCELERATOR_TARGET"));
    const build_path = saved.get("EASYBUILD_BUILDPATH");
    const space = if (std.mem.endsWith(u8, build_path, "/build")) build_path[0 .. build_path.len - "/build".len] else build_path;
    cli.put(1, fmt(a, "eb-local: target {s}{s}{s}, build space {s}\n", .{
        e.get("EESSI_SOFTWARE_SUBDIR") orelse "",
        if (accel != null) " + " else "",
        accel orelse "",
        space,
    }));

    if (nonempty(e.get("EB_LOCAL_VARIANT"))) |variant| {
        if (!variantOk(variant)) {
            say("variant name must be one path component\n", .{});
            return 2;
        }
        const vdir = fmt(a, "{s}/variant", .{space});
        common.atomic.makedirs(vdir) catch return 1;
        if (eb_args.len == 0) return 1;
        const ec = eb_args[0];
        eb_args = eb_args[1..];
        var base = ec;
        if (std.mem.indexOfScalar(u8, ec, '/') == null) {
            base = fmt(a, "{s}/base.eb", .{vdir});
            const eb = which(a, e, "eb") orelse {
                say("eb found no easyconfig {s} to make the {s} variant of; nothing was built\n", .{ ec, variant });
                return 1;
            };
            const r = proc.run(a, eb, &.{ eb, "--copy-ec", ec, base }, e.envp(), .{ .stdout_limit = 4096, .stderr_limit = 4096 }) catch null;
            if (r == null or r.?.term.code() != 0) {
                say("eb found no easyconfig {s} to make the {s} variant of; nothing was built\n", .{ ec, variant });
                return 1;
            }
        }
        var name = std.fs.path.basename(ec);
        if (std.mem.endsWith(u8, name, ".eb")) name = name[0 .. name.len - 3];
        const out = fmt(a, "{s}/{s}-{s}.eb", .{ vdir, name, variant });
        if (!copyVariant(a, base, out, e.get("EB_LOCAL_VARIANT_BLOCK") orelse "")) return 1;
        cli.put(1, fmt(a, "eb-local: building the {s} variant from {s}; its module version ends in -{s}\n", .{ variant, out, variant }));
        var next: std.ArrayList([]const u8) = .empty;
        next.append(a, out) catch return 1;
        next.appendSlice(a, eb_args) catch return 1;
        eb_args = next.items;
    }
    e.unset("EB_LOCAL_VARIANT");
    e.unset("EB_LOCAL_VARIANT_BLOCK");

    if (nonempty(e.get("EB_LOCAL_CPU_TARGET"))) |target| {
        e.set("EB_LOCAL_BASE_HOOKS", e.get("EASYBUILD_HOOKS") orelse "");
        e.set("EASYBUILD_HOOKS", e.get("EB_LOCAL_HOOKS_FILE") orelse "");
        const route = e.get("EB_LOCAL_MASK_ROUTE") orelse "";
        if (std.mem.eql(u8, route, "cpuid") or std.mem.eql(u8, route, "kvm") or std.mem.eql(u8, route, "tcg")) {
            const status = maskPreflight(a, e, target, route);
            if (status != 0) return status;
        }
    }

    const plan = e.get("EB_LOCAL_PLAN_CHECK") orelse "";
    if (plan.len > 0) {
        if (plan[0] != '/') {
            say("EB_LOCAL_PLAN_CHECK must be an absolute path; nothing was built.\n", .{});
            return 2;
        }
        if (std.mem.indexOf(u8, plan, "..") != null) {
            say("EB_LOCAL_PLAN_CHECK must not contain ..; nothing was built.\n", .{});
            return 2;
        }
    }
    const guard_status = forwarderGuard(a, e, plan, installpath, eb_args);
    if (guard_status != 0) return guard_status;

    besideEbPython(a, e);
    if (nonempty(e.get("EB_LOCAL_RUN_TOOL"))) |tool| {
        const tool_copy = a.dupe(u8, tool) catch return 1;
        e.unset("EB_LOCAL_RUN_TOOL");
        var argv: std.ArrayList([]const u8) = .empty;
        argv.append(a, tool_copy) catch return 1;
        argv.appendSlice(a, eb_args) catch return 1;
        return execProgram(a, e, argv.items);
    }
    return finishEb(a, e, eb_args);
}

fn variantOk(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    if (name[0] == '-' or name[0] == '.') return false;
    for (name) |ch| switch (ch) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '+', '-' => {},
        else => return false,
    };
    return true;
}

fn copyVariant(a: Allocator, base: []const u8, out: []const u8, block: []const u8) bool {
    const opened = fsx.openRegular(fsx.cwd, base, true) catch return false;
    defer sys.close(opened.fd);
    const body = fsx.readAll(a, opened.fd, 16 << 20) catch return false;
    const text = fmt(a, "{s}\n{s}\n", .{ body, block });
    const fd = sys.openat(fsx.cwd, out, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch return false;
    defer sys.close(fd);
    sys.writeAll(fd, text) catch return false;
    return true;
}

fn maskPreflight(a: Allocator, e: Env, target: []const u8, route: []const u8) u8 {
    const pf_fd: []const u8 = if (isDir("/dev/fd")) "yes" else "no";
    const init_dir = nonempty(e.get("EESSI_INIT_DIR_PATH")) orelse fmt(a, "{s}/init", .{nonempty(e.get("EESSI_PREFIX")) orelse "/nonexistent"});
    const archdetect = fmt(a, "{s}/eessi_archdetect.sh", .{init_dir});
    var ad: []const u8 = "";
    const saved_override = e.get("EESSI_SOFTWARE_SUBDIR_OVERRIDE");
    e.unset("EESSI_SOFTWARE_SUBDIR_OVERRIDE");
    if (runExternal(a, e, archdetect, "cpupath")) |r| {
        if (r.term.code() == 0) ad = trimNl(r.stdout);
    }
    if (saved_override) |v| e.set("EESSI_SOFTWARE_SUBDIR_OVERRIDE", v);

    var sp: []const u8 = "";
    if (runCaptured(a, e, &.{ "python3", "-c", "import archspec.cpu as c; print(c.host())" })) |r| {
        if (r.term.code() == 0) sp = trimNl(r.stdout);
    }
    const aarch = std.mem.startsWith(u8, target, "aarch64/");
    const flag = if (aarch) "-mcpu=native" else "-march=native";
    const key = if (aarch) "-mcpu=" else "-march=";
    var gcc_seen: []const u8 = "";
    if (runCaptured(a, e, &.{ "gcc", flag, "-Q", "--help=target" })) |r| {
        if (r.term.code() == 0) gcc_seen = gccTarget(r.stdout, key);
    }
    var probe: []const u8 = "";
    if (std.mem.eql(u8, route, "cpuid")) {
        const probe_bin = nonempty(e.get("EB_LOCAL_PROBE")) orelse "/nonexistent";
        if (runCaptured(a, e, &.{probe_bin})) |r| {
            if (r.term.code() == 0) probe = trimNl(r.stdout);
        }
    } else {
        probe = fmt(a, "vendor={s}", .{cpuVendor(a)});
    }
    var self_buf: [sys.path_max]u8 = undefined;
    const self = e.get("EB_LOCAL_SELF") orelse (selfPath(&self_buf) orelse return 1);
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(a, &.{ self, "__mask-preflight", target, route, pf_fd, ad, sp, gcc_seen, probe }) catch return 1;
    if (std.mem.eql(u8, e.get("EB_LOCAL_ALLOW_ARCHSPEC") orelse "", "1")) argv.append(a, "allow-archspec") catch return 1;
    const exe = which(a, e, self) orelse return 1;
    const r = proc.run(a, exe, argv.items, e.envp(), .{ .stdout_limit = 1 << 20, .stderr_limit = 64 << 10, .timeout_ms = 60_000 }) catch return 1;
    if (r.stdout.len > 0) cli.put(1, r.stdout);
    if (r.stderr.len > 0) cli.put(2, r.stderr);
    return if (r.term.code() == 0) 0 else 1;
}

fn gccTarget(text: []const u8, key: []const u8) []const u8 {
    var found: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        if (!std.mem.eql(u8, first, key)) continue;
        found = words.next() orelse "";
    }
    return found;
}

fn cpuVendor(a: Allocator) []const u8 {
    const opened = fsx.openRegular(fsx.cwd, "/proc/cpuinfo", true) catch return "";
    defer sys.close(opened.fd);
    const text = fsx.readAll(a, opened.fd, 1 << 20) catch return "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "vendor_id")) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return "";
}

/// `eb-local __extend-launch UMASK MODE EXTEND EBARGS...`
pub fn extendLaunch(a: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    if (args.len < 3) {
        say("__extend-launch takes UMASK MODE EXTEND and eb's arguments\n", .{});
        return 2;
    }
    var builder = builderFrom(a, env);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    const umask_bits = args[0];
    const mode = args[1];
    const extend_module = args[2];
    const eb_args = args[3..];
    e.unset("EB_LOCAL_EESSI_EXTEND");

    var repo = nonempty(e.get("EESSI_CVMFS_REPO")) orelse "/cvmfs/software.eessi.io";
    repo = stripTrailingSlashes(repo);
    const ver = nonempty(e.get("EESSI_VERSION")) orelse "2026.06";
    if (!oneSegment(ver)) {
        say("EESSI_VERSION must be one version segment; eb was not run.\n", .{});
        return 2;
    }
    if (std.mem.indexOf(u8, repo, "..") != null) {
        say("EESSI_CVMFS_REPO must not contain ..; eb was not run.\n", .{});
        return 2;
    }
    const init = fmt(a, "{s}/versions/{s}/init/lmod/bash", .{ repo, ver });
    if (!exists(init)) {
        say("missing {s}, the EESSI init; eb was not run.\n", .{init});
        cli.err("  Set EESSI_CVMFS_REPO or EESSI_VERSION if EESSI is elsewhere.\n", .{});
        return 2;
    }
    if (!isReadable(init)) {
        say("cannot read {s}, the EESSI init; eb was not run.\n", .{init});
        cli.err("  Set EESSI_CVMFS_REPO or EESSI_VERSION if EESSI is elsewhere.\n", .{});
        return 2;
    }
    if (isLink(init)) {
        say("{s} is a symbolic link; eb was not run.\n", .{init});
        return 2;
    }
    var real_buf: [sys.path_max]u8 = undefined;
    const init_real = fsx.realpath(fsx.cwd, init, &real_buf) catch "";
    if (init_real.len == 0 or !std.mem.eql(u8, init_real, init)) {
        say("{s} does not resolve to itself inside the EESSI repository; eb was not run.\n", .{init});
        return 2;
    }
    const init_prefix = fmt(a, "{s}/versions/", .{repo});
    if (!std.mem.startsWith(u8, init_real, init_prefix) or !std.mem.endsWith(u8, init_real, "/init/lmod/bash")) {
        say("{s} is not an EESSI init; eb was not run.\n", .{init});
        return 2;
    }
    const lmod_cmd = extendLmod(a, e, init) orelse {
        say("no module command found; {s} names no Lmod executable\n", .{init});
        return 2;
    };

    if (nonempty(e.get("EBLOCAL_EB_SOURCEPATH"))) |src| {
        if (e.get("EASYBUILD_SOURCEPATH") == null) e.set("EASYBUILD_SOURCEPATH", src);
        e.unset("EBLOCAL_EB_SOURCEPATH");
    }
    const bits = std.fmt.parseInt(u32, umask_bits, 8) catch {
        say("umask {s} is not an octal umask; eb was not run.\n", .{umask_bits});
        return 2;
    };
    _ = linux.syscall1(.umask, bits);

    if (std.mem.eql(u8, mode, "user")) {
        if (nonempty(e.get("EESSI_USER_INSTALL"))) |user_install| {
            if (firstLink(user_install)) |anc| {
                if (std.mem.eql(u8, anc, user_install)) {
                    say("EESSI_USER_INSTALL={s} is a symbolic link; eb was not run.\n", .{user_install});
                } else {
                    say("EESSI_USER_INSTALL={s} has a symbolic link at {s}; eb was not run.\n", .{ user_install, anc });
                }
                return 2;
            }
            if (exists(user_install) and !isDir(user_install)) {
                say("EESSI_USER_INSTALL={s} is not a directory; eb was not run.\n", .{user_install});
                return 2;
            }
            common.atomic.makedirs(user_install) catch {
                say("cannot create EESSI_USER_INSTALL={s}; eb was not run.\n", .{user_install});
                return 2;
            };
        }
    }

    applyHostCa(e);
    applyCargoLinker(a, e);

    var mbuf: [64]u8 = undefined;
    const arch = machine(&mbuf);
    const eprefix = nonempty(e.get("EESSI_EPREFIX")) orelse fmt(a, "{s}/versions/{s}/compat/linux/{s}", .{ repo, ver, arch });
    e.set("PATH", fmt(a, "{s}/usr/bin:{s}", .{ eprefix, e.get("PATH") orelse "" }));

    var root: []const u8 = "";
    var from: []const u8 = "EESSI_SOFTWARE_PATH";
    if (std.mem.eql(u8, mode, "user")) {
        from = "EESSI_USER_INSTALL";
        if (nonempty(e.get("EESSI_USER_INSTALL"))) |u| {
            root = u;
        } else {
            const home = stripTrailingSlashes(collapseSlashes(a, e.get("HOME") orelse ""));
            root = fmt(a, "{s}/eessi", .{home});
        }
    } else if (std.mem.eql(u8, mode, "project")) {
        from = "EESSI_PROJECT_INSTALL";
        root = e.get("EESSI_PROJECT_INSTALL") orelse "";
    } else if (std.mem.eql(u8, mode, "site")) {
        from = "EESSI_SITE_SOFTWARE_PATH";
        root = e.get("EESSI_SITE_SOFTWARE_PATH") orelse "";
    } else {
        root = e.get("EESSI_SOFTWARE_PATH") orelse "";
    }
    root = stripTrailingSlashes(collapseSlashes(a, root));
    if (root.len > 0 and isLink(root)) {
        say("{s}={s} is a symbolic link; eb was not run.\n", .{ from, root });
        return 2;
    }
    const see = "See \"Where EESSI-extend installs\": https://stackhands.github.io/eb-local/explanation/install-variables.html";
    for ([_][]const u8{ "EASYBUILD_INSTALLPATH_SOFTWARE", "EASYBUILD_INSTALLPATH_MODULES" }) |v| {
        if (e.get(v)) |val| {
            say("{s}={s} is set in this shell and would put part of this install outside {s}; nothing was built.\n", .{ v, val, root });
            cli.err("  Unset it: EasyBuild installs software and modules below the install path EESSI-extend sets. {s}\n", .{see});
            return 2;
        }
    }
    const installs = [_][]const u8{ "EESSI_USER_INSTALL", "EESSI_PROJECT_INSTALL", "EESSI_SITE_INSTALL", "EESSI_CVMFS_INSTALL" };
    var was: [4]?[]const u8 = undefined;
    for (installs, 0..) |v, i| was[i] = if (e.get(v)) |val| (a.dupe(u8, val) catch return 1) else null;
    if (nonempty(e.get("EBLOCAL_EB_SITE_TOOLCHAINS"))) |tools| {
        const dotted = a.dupe(u8, ver) catch return 1;
        for (dotted) |*ch| if (ch.* == '.') {
            ch.* = '_';
        };
        const name = fmt(a, "EESSI_SITE_TOP_LEVEL_TOOLCHAINS_{s}", .{dotted});
        if (e.get(name) == null) e.set(name, tools);
        e.unset("EBLOCAL_EB_SITE_TOOLCHAINS");
    }
    const plan = e.get("EB_LOCAL_PLAN_CHECK") orelse "";
    if (plan.len > 0) {
        if (plan[0] != '/') {
            say("EB_LOCAL_PLAN_CHECK must be an absolute path; eb was not run.\n", .{});
            return 2;
        }
        if (std.mem.indexOf(u8, plan, "..") != null) {
            say("EB_LOCAL_PLAN_CHECK must not contain ..; eb was not run.\n", .{});
            return 2;
        }
    }
    const plan_path = a.dupe(u8, plan) catch return 1;

    var eb_frozen: []const u8 = "";
    if (which(a, e, "eb")) |seen| {
        if (seen.len > 0 and seen[0] == '/') {
            var buf: [sys.path_max]u8 = undefined;
            if (fsx.realpath(fsx.cwd, seen, &buf)) |real| {
                if (isExec(real)) eb_frozen = a.dupe(u8, real) catch "";
            } else |_| {}
        }
    }
    e.set("LMOD_EXACT_MATCH", "no");
    var load_cause: ?anyerror = null;
    const loaded = lmodOpCause(a, e, lmod_cmd, "load", &.{extend_module}, &load_cause) orelse {
        say("could not load {s}: {s}\n", .{ extend_module, @errorName(load_cause orelse error.Unexpected) });
        return 1;
    };
    defer loaded.deinit(a);
    if (loaded.failed) {
        if (loaded.stderr.len > 0) cli.put(2, loaded.stderr);
        return lmodFailure(loaded);
    }
    if (loaded.stderr.len > 0) cli.put(2, loaded.stderr);

    for (installs, 0..) |v, i| {
        const now = e.get(v);
        const before = was[i];
        const same = if (now == null and before == null) true else if (now != null and before != null) std.mem.eql(u8, now.?, before.?) else false;
        if (same) continue;
        const what = if (now) |val| fmt(a, "set {s}={s}", .{ v, val }) else fmt(a, "unset {s}", .{v});
        say("loading EESSI-extend {s}; this install still goes under {s}, but a shell that loads EESSI-extend by hand keeps the change, and its next load installs elsewhere.\n", .{ what, root });
        cli.err("  A site Lmod hook that sets an install variable acts only on the next load. {s}\n", .{see});
    }
    for ([_][]const u8{ "EASYBUILD_INSTALLPATH_SOFTWARE", "EASYBUILD_INSTALLPATH_MODULES" }) |v| {
        if (e.get(v)) |val| {
            say("loading EESSI-extend set {s}={s}, which would put part of this install outside {s}; nothing was built.\n", .{ v, val, root });
            cli.err("  A site Lmod hook or a changed EESSI-extend set it. {s}\n", .{see});
            return 2;
        }
    }
    if (root.len == 0) {
        say("{s} is empty or not set, so where a {s} install goes cannot be checked; nothing was built.\n", .{ from, mode });
        cli.err("  The EESSI module that {s} loads sets it: check that EESSI_CVMFS_REPO and EESSI_VERSION name the EESSI you mean. {s}\n", .{ init, see });
        return 2;
    }
    var installpath = stripTrailingSlashes(collapseSlashes(a, e.get("EASYBUILD_INSTALLPATH") orelse ""));
    const inside = extendInside(a, root, installpath);
    if (std.mem.indexOf(u8, fmt(a, "/{s}/", .{installpath}), "/../") != null or !inside) {
        say("EESSI-extend set the install path to {s}, outside {s}, where a {s} install goes; nothing was built.\n", .{ if (installpath.len > 0) installpath else "nothing", root, mode });
        cli.err("  The install variable did not choose it: a site Lmod hook, a changed EESSI-extend, or a character such as - in EESSI_CVMFS_REPO, which EESSI-extend matches as a Lua pattern, did. {s}\n", .{see});
        return 2;
    }
    if (firstLink(root) != null or firstLink(installpath) != null) {
        say("the install path {s} or {s} is a symbolic link; nothing was built.\n", .{ installpath, root });
        return 2;
    }
    const root_real = canonicalMissing(a, root) orelse "";
    const install_real = canonicalMissing(a, installpath) orelse "";
    const real_inside = root_real.len > 0 and install_real.len > 0 and extendInside(a, root_real, install_real);
    if (!real_inside) {
        say("the install path {s} resolves outside {s}; nothing was built.\n", .{ if (installpath.len > 0) installpath else "nothing", root });
        return 2;
    }
    installpath = e.get("EASYBUILD_INSTALLPATH") orelse installpath;

    const guard_status = forwarderGuard(a, e, plan_path, installpath, eb_args);
    if (guard_status != 0) return guard_status;
    besideEbPython(a, e);

    var eb_exec = eb_frozen;
    if (eb_exec.len == 0) {
        if (which(a, e, "eb")) |now| {
            if (now.len > 0 and now[0] == '/') {
                var buf: [sys.path_max]u8 = undefined;
                if (fsx.realpath(fsx.cwd, now, &buf)) |real| {
                    if (isExec(real)) {
                        const in_root = extendBelow(a, root, real) or extendBelow(a, root_real, real);
                        const in_repo = std.mem.startsWith(u8, real, fmt(a, "{s}/versions/", .{repo}));
                        if (!in_root and !in_repo) {
                            say("eb resolves to {s}, outside {s} and the EESSI repository; nothing was built.\n", .{ real, root });
                            return 2;
                        }
                        eb_exec = a.dupe(u8, real) catch "";
                    }
                } else |_| {}
            }
        }
    }

    if (nonempty(e.get("EB_LOCAL_STAGED_REBUILD")) != null) {
        e.unset("EB_LOCAL_STAGED_REBUILD");
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, &.{ "eb-staged-rebuild", "run", "--software", fmt(a, "{s}/software", .{installpath}), "--modules", fmt(a, "{s}/modules", .{installpath}) }) catch return 1;
        argv.appendSlice(a, eb_args) catch return 1;
        return execProgram(a, e, argv.items);
    }
    var argv: std.ArrayList([]const u8) = .empty;
    if (eb_exec.len > 0) {
        argv.append(a, eb_exec) catch return 1;
    } else {
        argv.append(a, "eb") catch return 1;
    }
    argv.appendSlice(a, eb_args) catch return 1;
    return execProgram(a, e, argv.items);
}

fn readText(a: Allocator, path: []const u8) ?[]u8 {
    const opened = fsx.openRegular(fsx.cwd, path, true) catch return null;
    defer sys.close(opened.fd);
    return fsx.readAll(a, opened.fd, 1 << 20) catch null;
}

fn textHas(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

fn ident(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    return true;
}

fn fixtureDefines(a: Allocator, path: []const u8) bool {
    const text = readText(a, path) orelse return false;
    return textHas(text, "module()");
}

/// Whether text defines the shell function or alias module.
fn textDefinesModule(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0 or t[0] == '#') continue;
        if (std.mem.startsWith(u8, t, "function ")) {
            const rest = std.mem.trimStart(u8, t["function ".len..], " \t");
            if (std.mem.startsWith(u8, rest, "module")) {
                const after = rest["module".len..];
                if (after.len == 0 or after[0] == ' ' or after[0] == '\t' or after[0] == '(' or after[0] == '{') return true;
            }
        }
        if (std.mem.startsWith(u8, t, "module")) {
            const rest = std.mem.trimStart(u8, t["module".len..], " \t");
            if (std.mem.startsWith(u8, rest, "()")) return true;
        }
        if (std.mem.startsWith(u8, t, "alias ")) {
            const rest = std.mem.trimStart(u8, t["alias ".len..], " \t");
            if (std.mem.startsWith(u8, rest, "module=")) return true;
        }
    }
    return false;
}

fn installDouble(a: Allocator, e: Env) ?[]u8 {
    var self_buf: [sys.path_max]u8 = undefined;
    const self = selfPath(&self_buf) orelse return null;
    const tmp = nonempty(e.get("TMPDIR")) orelse "/tmp";
    const dir = fmt(a, "{s}/eb-local-lmod-{d}", .{ stripTrailingSlashes(tmp), linux.getpid() });
    const zdir = a.dupeSentinel(u8, dir, 0) catch return null;
    const made = linux.mkdirat(linux.AT.FDCWD, zdir.ptr, 0o700);
    if (linux.errno(made) != .SUCCESS and linux.errno(made) != .EXIST) return null;
    const link = fmt(a, "{s}/lmod", .{dir});
    if (!isExec(link)) {
        const zself = a.dupeSentinel(u8, self, 0) catch return null;
        const zlink = a.dupeSentinel(u8, link, 0) catch return null;
        if (linux.errno(linux.symlinkat(zself.ptr, linux.AT.FDCWD, zlink.ptr)) != .SUCCESS) return null;
    }
    return link;
}

fn followSource(a: Allocator, e: Env, text: []const u8) ?[]const u8 {
    return followSourceWith(a, e, text, fixtureText);
}

fn fixtureText(text: []const u8) bool {
    return textHas(text, "module()");
}

/// The first file `text` sources whose body `defines` accepts.
fn followSourceWith(a: Allocator, e: Env, text: []const u8, comptime defines: fn ([]const u8) bool) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        const rest = if (std.mem.startsWith(u8, trimmed, ". "))
            trimmed[". ".len..]
        else if (std.mem.startsWith(u8, trimmed, "source "))
            trimmed["source ".len..]
        else
            continue;
        var tok = std.mem.trim(u8, rest, " \t");
        if (tok.len >= 2 and ((tok[0] == '"' and tok[tok.len - 1] == '"') or (tok[0] == '\'' and tok[tok.len - 1] == '\''))) {
            tok = tok[1 .. tok.len - 1];
        }
        if (tok.len == 0 or std.mem.indexOfAny(u8, tok, " \t;`") != null) continue;
        const path = expandToken(a, e, tok);
        if (path.len == 0 or std.mem.indexOf(u8, path, "..") != null or std.mem.indexOfAny(u8, path, "$`") != null) continue;
        const body = readText(a, path) orelse continue;
        if (defines(body)) return path;
    }
    return null;
}

const FixtureInit = struct { path: []const u8, text: []const u8 };

/// The fixture file that defines `module()` for `path`: `path` itself or the file it sources.
fn fixtureInit(a: Allocator, e: Env, path: []const u8) ?FixtureInit {
    const text = readText(a, path) orelse return null;
    if (textHas(text, "module()")) return .{ .path = path, .text = text };
    const use_path = followSource(a, e, text) orelse return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (columnZero(line)) applySimpleLine(e, line);
    const use_text = readText(a, use_path) orelse return null;
    if (!textHas(use_text, "module()")) return null;
    return .{ .path = use_path, .text = use_text };
}

/// Attach the test Lmod double to the fixture file `path`.
/// The double reads that file as data and does not start a shell.
pub fn fixtureAttach(a: Allocator, e: Env, path: []const u8) ?[]u8 {
    const init = fixtureInit(a, e, path) orelse return null;
    e.set("EB_LOCAL_TEST_LMOD_BRIDGE", init.path);
    applyKnownInit(a, e, init.text);
    return installDouble(a, e);
}

fn applySimpleLine(e: Env, line: []const u8) void {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, "export ")) return;
    const rest = std.mem.trim(u8, trimmed["export ".len..], " \t");
    if (rest.len == 0 or rest[0] == '-') return;
    var toks = std.mem.tokenizeAny(u8, rest, " \t");
    while (toks.next()) |tok| {
        const eq = std.mem.indexOfScalar(u8, tok, '=') orelse continue;
        const name = tok[0..eq];
        var val = tok[eq + 1 ..];
        if (!ident(name) or std.mem.indexOfAny(u8, val, "$`") != null) continue;
        if (val.len >= 2 and ((val[0] == '"' and val[val.len - 1] == '"') or (val[0] == '\'' and val[val.len - 1] == '\''))) {
            val = val[1 .. val.len - 1];
        }
        if (std.mem.indexOfAny(u8, val, "$`") != null) continue;
        e.set(name, val);
    }
}

fn columnZero(line: []const u8) bool {
    return line.len == 0 or (line[0] != ' ' and line[0] != '\t');
}

fn applyKnownInit(a: Allocator, e: Env, text: []const u8) void {
    const repo = e.get("EESSI_CVMFS_REPO") orelse "";
    if (textHas(text, "EESSI_SOFTWARE_PATH=") and textHas(text, "EESSI_CVMFS_REPO")) {
        e.set("EESSI_SOFTWARE_PATH", fmt(a, "{s}/versions/2026.06/software/linux/x86_64/amd/zen4", .{repo}));
    }
    const skip_site = textHas(text, "FAKE_NO_SITE_PATH") and nonempty(e.get("FAKE_NO_SITE_PATH")) != null;
    if (!skip_site and textHas(text, "EESSI_SITE_SOFTWARE_PATH=") and textHas(text, "EESSI_CVMFS_REPO")) {
        e.set("EESSI_SITE_SOFTWARE_PATH", fmt(a, "{s}/host_injections/2026.06/software/linux/x86_64/amd/zen4", .{repo}));
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!columnZero(line)) continue;
        applySimpleLine(e, line);
    }
}

const InstallChoice = struct {
    control: ?[]const u8 = null,
    cvmfs_set: bool = false,
    site_set: bool = false,
    software: []const u8 = "",
    site_software: []const u8 = "",
    user: ?[]const u8 = null,
    project: ?[]const u8 = null,
    home: []const u8 = "",
    version: []const u8 = "2026.06",
    subdir: []const u8 = "x86_64/amd/zen4",
    short: bool = false,
};

/// Install path a fixture module load sets for EESSI-extend.
/// `control` is an explicit replacement such as `FAKE_INSTALLPATH` or `CONTROL_INSTALLPATH`.
pub fn fixtureInstallPath(a: Allocator, c: InstallChoice) []u8 {
    if (c.control) |p| if (p.len > 0) return a.dupe(u8, p) catch std.process.exit(1);
    if (c.cvmfs_set) return a.dupe(u8, c.software) catch std.process.exit(1);
    if (c.site_set) return a.dupe(u8, c.site_software) catch std.process.exit(1);
    const user = if (c.user) |u| (if (u.len > 0) u else null) else null;
    const project = if (c.project) |p| (if (p.len > 0) p else null) else null;
    const synthesized = user == null and project == null;
    const base = user orelse project orelse fmt(a, "{s}/eessi", .{c.home});
    const out = if (c.short)
        fmt(a, "{s}/versions/{s}", .{ base, c.version })
    else
        fmt(a, "{s}/versions/{s}/software/linux/{s}", .{ base, c.version, c.subdir });
    if (synthesized) a.free(base);
    return out;
}

fn choiceFrom(e: Env, text: []const u8) InstallChoice {
    const control_name = if (textHas(text, "FAKE_INSTALLPATH"))
        "FAKE_INSTALLPATH"
    else if (textHas(text, "CONTROL_INSTALLPATH"))
        "CONTROL_INSTALLPATH"
    else
        "";
    const branches = textHas(text, "EESSI_CVMFS_INSTALL+set") or textHas(text, "EESSI_SITE_INSTALL+set");
    return .{
        .control = if (control_name.len > 0) nonempty(e.get(control_name)) else null,
        .cvmfs_set = branches and e.get("EESSI_CVMFS_INSTALL") != null,
        .site_set = branches and e.get("EESSI_SITE_INSTALL") != null,
        .software = e.get("EESSI_SOFTWARE_PATH") orelse "",
        .site_software = e.get("EESSI_SITE_SOFTWARE_PATH") orelse "",
        .user = e.get("EESSI_USER_INSTALL"),
        .project = if (textHas(text, "EESSI_PROJECT_INSTALL")) e.get("EESSI_PROJECT_INSTALL") else null,
        .home = e.get("HOME") orelse "",
        .version = "2026.06",
        .subdir = nonempty(e.get("EESSI_SOFTWARE_SUBDIR")) orelse "x86_64/amd/zen4",
        .short = !textHas(text, "software/linux/"),
    };
}

fn isExtendName(name: []const u8) bool {
    return std.mem.eql(u8, name, "EESSI-extend") or std.mem.startsWith(u8, name, "EESSI-extend/");
}

fn moduleVisible(a: Allocator, modulepath: []const u8, name: []const u8) bool {
    var dirs = std.mem.splitScalar(u8, modulepath, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        if (exists(fmt(a, "{s}/{s}.lua", .{ dir, name }))) return true;
    }
    return false;
}

fn resultOf(a: Allocator, code: u8, stderr: []const u8) ?common.lmod.OpResult {
    return .{
        .term = .{ .exited = code },
        .changes = a.alloc(common.lmod.Change, 0) catch return null,
        .stderr = a.dupe(u8, stderr) catch return null,
        .failed = code != 0,
    };
}

const ToolStatus = struct {
    code: u8,
    stderr: []const u8,
};

fn runTool(a: Allocator, e: Env, argv: []const []const u8) ?ToolStatus {
    if (argv.len == 0) return .{ .code = 1, .stderr = "" };
    const exe = which(a, e, argv[0]) orelse return .{ .code = 1, .stderr = "" };
    const r = proc.run(a, exe, argv, e.envp(), .{
        .stdout_limit = 1 << 20,
        .stderr_limit = 256 << 10,
        .timeout_ms = 60_000,
        .exec_error = true,
    }) catch return .{ .code = 1, .stderr = "" };
    defer r.deinit(a);
    return .{
        .code = @intCast(@min(r.term.code(), 255)),
        .stderr = a.dupe(u8, r.stderr) catch "",
    };
}

fn runCapture(a: Allocator, e: Env, text: []const u8, op: []const u8, args: []const []const u8) ?ToolStatus {
    if (!textHas(text, "capture.py")) return null;
    const root = e.get("CONTROL_ROOT") orelse return null;
    const script = fmt(a, "{s}/capture.py", .{root});
    if (!isReadable(script)) return null;
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, "python3") catch return .{ .code = 1, .stderr = "" };
    argv.append(a, script) catch return .{ .code = 1, .stderr = "" };
    argv.append(a, op) catch return .{ .code = 1, .stderr = "" };
    if (!textHas(text, "local sub=$1")) argv.append(a, op) catch return .{ .code = 1, .stderr = "" };
    argv.appendSlice(a, args) catch return .{ .code = 1, .stderr = "" };
    return runTool(a, e, argv.items);
}

fn runProbe(a: Allocator, e: Env, text: []const u8) ?u8 {
    if (!textHas(text, "lmod-setup-probe")) return null;
    // A hooked double names PROBE_MODULE_LOAD and runs the probe only when that value is 1.
    // An init that calls the probe directly always runs it.
    if (textHas(text, "PROBE_MODULE_LOAD") and !std.mem.eql(u8, e.get("PROBE_MODULE_LOAD") orelse "", "1")) return null;
    const root = e.get("CONTROL_ROOT") orelse return null;
    const once = fmt(a, "{s}/probe.once", .{root});
    if (exists(once)) return null;
    const fd = sys.openat(fsx.cwd, once, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch return 1;
    sys.close(fd);
    const st = runTool(a, e, &.{"lmod-setup-probe"}) orelse return 1;
    return st.code;
}

fn applyAssignment(e: Env, spec: []const u8) void {
    const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return;
    const name = spec[0..eq];
    if (!ident(name)) return;
    e.set(name, spec[eq + 1 ..]);
}

fn secondArgGate(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t");
    const key = "\"$2\" = ";
    const at = std.mem.indexOf(u8, trimmed, key) orelse return null;
    var rest = std.mem.trim(u8, trimmed[at + key.len ..], " \t");
    if (rest.len >= 2 and rest[0] == '"') {
        const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
        return rest[1..end];
    }
    const end = std.mem.indexOfAny(u8, rest, " ];") orelse rest.len;
    if (end == 0) return null;
    return rest[0..end];
}

fn applyLoad(a: Allocator, e: Env, text: []const u8, name: []const u8) void {
    var gate: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.eql(u8, trimmed, "fi")) {
            gate = null;
            continue;
        }
        if (secondArgGate(line)) |want| {
            gate = want;
            continue;
        }
        if (columnZero(line)) continue;
        if (gate) |want| if (!std.mem.eql(u8, name, want)) continue;
        applySimpleLine(e, line);
    }
    if (textHas(text, "FAKE_LOADED=")) e.set("FAKE_LOADED", name);
    if (textHas(text, "EASYBUILD_PREFIX=")) {
        const user = e.get("USER") orelse "";
        const prefix = if (nonempty(e.get("WORKING_DIR"))) |work|
            fmt(a, "{s}/easybuild", .{work})
        else
            fmt(a, "/tmp/{s}/easybuild", .{user});
        e.set("EASYBUILD_PREFIX", prefix);
    }
    const gated = textHas(text, "EESSI-extend/*") or textHas(text, "EESSI-extend|") or textHas(text, "= EESSI-extend/");
    if (textHas(text, "EASYBUILD_INSTALLPATH=") and (!gated or isExtendName(name))) {
        e.set("EASYBUILD_INSTALLPATH", fixtureInstallPath(a, choiceFrom(e, text)));
        if (textHas(text, "FAKE_SETS")) if (nonempty(e.get("FAKE_SETS"))) |spec| applyAssignment(e, spec);
        if (textHas(text, "CONTROL_LOAD_SETS")) if (nonempty(e.get("CONTROL_LOAD_SETS"))) |spec| applyAssignment(e, spec);
    }
    if (textHas(text, "CONTROL_LOADED=")) {
        var acc: std.ArrayList(u8) = .empty;
        acc.appendSlice(a, e.get("CONTROL_LOADED") orelse "") catch return;
        acc.append(a, ' ') catch return;
        acc.appendSlice(a, name) catch return;
        e.set("CONTROL_LOADED", acc.items);
    }
}

fn fixtureLine(text: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, key)) continue;
        return std.mem.trim(u8, trimmed[key.len..], " \t");
    }
    return null;
}

fn notePlan(a: Allocator, e: Env, text: []const u8) void {
    if (!textHas(text, "note-plan-check")) return;
    const root = e.get("CONTROL_ROOT") orelse return;
    const path = fmt(a, "{s}/plan-seen", .{root});
    const val = e.get("eb_local_plan_check") orelse "unset";
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch return;
    defer sys.close(fd);
    sys.writeAll(fd, val) catch return;
    sys.writeAll(fd, "\n") catch return;
}

fn testPrelude(e: Env) ?[]const u8 {
    if (!test_bridge) return null;
    if (nonempty(e.get("EB_LOCAL_TEST_PRELUDE"))) |p| return p;
    return nonempty(e.get("BASH_ENV"));
}

/// Whether the caller already has a module command.
pub fn moduleAlreadyDefined(a: Allocator, e: Env) bool {
    if (e.get("BASH_FUNC_module%%") != null) return true;
    if (testPrelude(e)) |prelude| {
        if (textDefinesModule(readText(a, prelude) orelse "")) return true;
    }
    if (which(a, e, "module")) |cmd| {
        a.free(cmd);
        return true;
    }
    return false;
}

/// Attach the Lmod of the caller shell, or locate Lmod in the order lmod_init tries.
pub fn envLmod(a: Allocator, e: Env) ?[]u8 {
    if (test_bridge) {
        if (testPrelude(e)) |prelude| {
            if (fixtureAttach(a, e, prelude)) |l| return l;
        }
        if (e.get("BASH_FUNC_module%%")) |body| {
            const tmp = nonempty(e.get("TMPDIR")) orelse "/tmp";
            const file = fmt(a, "{s}/eb-local-module-{d}", .{ stripTrailingSlashes(tmp), linux.getpid() });
            const zfile = a.dupeSentinel(u8, file, 0) catch return null;
            const fd = sys.openat(fsx.cwd, file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600) catch return null;
            const text = fmt(a, "module() {s}\n", .{body});
            sys.writeAll(fd, text) catch {
                sys.close(fd);
                return null;
            };
            sys.close(fd);
            if (fixtureAttach(a, e, file)) |l| return l;
            _ = linux.unlinkat(linux.AT.FDCWD, zfile.ptr, 0);
        }
    } else if (e.get("BASH_FUNC_module%%") != null) {
        if (nonempty(e.get("LMOD_CMD"))) |cmd| {
            if (proc.resolveExecutable(a, cmd, e.get("PATH")) catch null) |resolved| return resolved;
        }
    }
    var tried: [3][]const u8 = undefined;
    return locateLmod(a, e, true, &tried);
}

/// Drop the test-ops Lmod double's scratch directory.
pub fn dropDouble(a: Allocator, e: Env) void {
    if (!test_bridge) return;
    const tmp = nonempty(e.get("TMPDIR")) orelse "/tmp";
    const dir = fmt(a, "{s}/eb-local-lmod-{d}", .{ stripTrailingSlashes(tmp), linux.getpid() });
    const link = fmt(a, "{s}/lmod", .{dir});
    const zlink = a.dupeSentinel(u8, link, 0) catch return;
    const zdir = a.dupeSentinel(u8, dir, 0) catch return;
    _ = linux.unlinkat(linux.AT.FDCWD, zlink.ptr, 0);
    _ = linux.unlinkat(linux.AT.FDCWD, zdir.ptr, linux.AT.REMOVEDIR);
    const file = fmt(a, "{s}/eb-local-module-{d}", .{ stripTrailingSlashes(tmp), linux.getpid() });
    const zfile = a.dupeSentinel(u8, file, 0) catch return;
    _ = linux.unlinkat(linux.AT.FDCWD, zfile.ptr, 0);
}

fn fixtureProbe(a: Allocator, e: Env, text: []const u8) ?u8 {
    const at = std.mem.indexOf(u8, text, "python3 '") orelse return null;
    const rest = text[at + "python3 '".len ..];
    const end = std.mem.indexOfScalar(u8, rest, '\'') orelse return null;
    const script = rest[0..end];
    if (!std.mem.endsWith(u8, script, "fd-probe.py")) return null;
    const st = runTool(a, e, &.{ "python3", script, "module" }) orelse return 1;
    return st.code;
}

fn fixtureLoaded(a: Allocator, e: Env, text: []const u8, op: []const u8, args: []const []const u8) void {
    if (!textHas(text, "LOADEDMODULES")) return;
    if (std.mem.eql(u8, op, "load")) {
        for (args) |name| {
            const cur = e.get("LOADEDMODULES") orelse "";
            if (textHas(text, "LOADEDMODULES=EESSI/2026.06:demo/1.0")) {
                e.set("LOADEDMODULES", "EESSI/2026.06:demo/1.0");
                return;
            }
            if (cur.len == 0) e.set("LOADEDMODULES", name) else e.set("LOADEDMODULES", fmt(a, "{s}:{s}", .{ cur, name }));
        }
    } else if (std.mem.eql(u8, op, "unload")) {
        const cur = e.get("LOADEDMODULES") orelse return;
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, cur, ':');
        while (it.next()) |m| {
            var drop = false;
            for (args) |name| if (std.mem.eql(u8, m, name)) {
                drop = true;
            };
            if (drop or m.len == 0) continue;
            if (out.items.len > 0) out.append(a, ':') catch return;
            out.appendSlice(a, m) catch return;
        }
        e.set("LOADEDMODULES", out.items);
    } else if (std.mem.eql(u8, op, "purge")) {
        e.set("LOADEDMODULES", "");
    }
}

/// Apply one module operation from the test fixture, or null when no fixture is set.
pub fn fixtureOp(a: Allocator, e: Env, op: []const u8, args: []const []const u8) ?common.lmod.OpResult {
    const path = e.get("EB_LOCAL_TEST_LMOD_BRIDGE") orelse return null;
    const text = readText(a, path) orelse return null;
    if (std.mem.eql(u8, op, "--initial_load")) {
        const restoring = args.len > 0 and std.mem.eql(u8, args[args.len - 1], "restore");
        if (restoring) if (fixtureLine(text, "restore-stderr ")) |msg| return resultOf(a, 1, fmt(a, "{s}\n", .{msg}));
        return resultOf(a, 0, "");
    }
    const strict = textHas(text, ".lua");
    if (textHas(text, "fd-probe.py")) {
        if (fixtureProbe(a, e, text)) |code| if (code != 0) return resultOf(a, code, "");
        if (textHas(text, "FAIL_WITH_BG") and std.mem.eql(u8, e.get("FAIL_WITH_BG") orelse "0", "1")) {
            if (e.get("BG_PID_FILE")) |bg| {
                const py = which(a, e, "python3") orelse return resultOf(a, 1, "");
                // The parent returns only after the child has replaced BG_PID_FILE with its pid.
                const body =
                    \\import os, time
                    \\pid = os.fork()
                    \\if pid == 0:
                    \\    for fd in (0, 1, 2):
                    \\        try: os.close(fd)
                    \\        except OSError: pass
                    \\    path = os.environ["BG_PID_FILE"]
                    \\    tmp = path + ".part"
                    \\    with open(tmp, "w") as fh:
                    \\        fh.write(str(os.getpid()))
                    \\        fh.flush()
                    \\        os.fsync(fh.fileno())
                    \\    os.replace(tmp, path)
                    \\    time.sleep(10)
                    \\    os._exit(0)
                    \\path = os.environ["BG_PID_FILE"]
                    \\for _ in range(50):
                    \\    try:
                    \\        if open(path).read().strip():
                    \\            break
                    \\    except FileNotFoundError:
                    \\        pass
                    \\    time.sleep(0.01)
                    \\
                ;
                _ = bg;
                const r = proc.run(a, py, &.{ py, "-c", body }, e.envp(), .{ .stdout_limit = 4096, .stderr_limit = 4096, .timeout_ms = 2000, .end_with_leader = true }) catch return resultOf(a, 1, "");
                r.deinit(a);
                return resultOf(a, 1, "");
            }
            return resultOf(a, 1, "");
        }
    }
    if (std.mem.eql(u8, op, "use")) {
        if (args.len == 0) return resultOf(a, 1, "");
        const cur = e.get("MODULEPATH") orelse "";
        if (cur.len == 0) e.set("MODULEPATH", args[0]) else e.set("MODULEPATH", fmt(a, "{s}:{s}", .{ args[0], cur }));
        return resultOf(a, 0, "");
    }
    if (std.mem.eql(u8, op, "is-avail")) {
        if (textHas(text, "= is-avail") and textHas(text, "return 1")) return resultOf(a, 1, "");
        if (!strict) {
            if (textHas(text, "return 99") and !textHas(text, "is-avail|load")) return resultOf(a, 99, "");
            return resultOf(a, 0, "");
        }
        const modulepath = e.get("MODULEPATH") orelse "";
        for (args) |name| if (!moduleVisible(a, modulepath, name)) return resultOf(a, 1, "");
        return resultOf(a, 0, "");
    }
    if (std.mem.eql(u8, op, "load")) {
        notePlan(a, e, text);
        if (textHas(text, "load-throws")) return null;
        if (fixtureLine(text, "load-status ")) |rest| {
            const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
            const code = std.fmt.parseInt(u8, rest[0..sp], 10) catch 1;
            const msg = if (sp < rest.len) rest[sp + 1 ..] else "";
            return resultOf(a, code, fmt(a, "{s}\n", .{msg}));
        }
        const name = if (args.len > 0) args[0] else "";
        if (textHas(text, "CONTROL_LOAD_FAILS") and std.mem.eql(u8, e.get("CONTROL_LOAD_FAILS") orelse "", name) and name.len > 0) {
            return resultOf(a, 1, fmt(a, "Lmod has detected the following error: The following module(s) are unknown: \"{s}\"\n    module --ignore_cache load \"{s}\"\n", .{ name, name }));
        }
        if (strict) {
            const modulepath = e.get("MODULEPATH") orelse "";
            if (modulepath.len > 0 and !moduleVisible(a, modulepath, name)) {
                return resultOf(a, 1, fmt(a, "Lmod has detected the following error: The following module(s) are unknown: \"{s}\"\n", .{name}));
            }
        }
        if (runProbe(a, e, text)) |code| if (code != 0) return resultOf(a, code, "");
        if (runCapture(a, e, text, op, args)) |st| if (st.code != 0) return resultOf(a, st.code, st.stderr);
        for (args) |one| {
            applyLoad(a, e, text, one);
            fixtureLoaded(a, e, text, op, &.{one});
        }
        return resultOf(a, 0, "");
    }
    fixtureLoaded(a, e, text, op, args);
    if (std.mem.eql(u8, op, "unload") and textHas(text, "restored-by-unload")) {
        if (e.get("CONTROL_CLEAR")) |list| {
            var words = std.mem.tokenizeAny(u8, list, " \t");
            while (words.next()) |word| if (ident(word)) e.set(word, "restored-by-unload");
        }
    }
    return resultOf(a, 0, "");
}

/// A program to exec, or a status when the fixture answers without one.
pub const ExecPlan = struct {
    exe: []const u8 = "",
    argv: []const []const u8 = &.{},
    code: ?u8 = null,
};

fn pathWithout(a: Allocator, path: []const u8, dir: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, path, ':');
    var first = true;
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, dir)) continue;
        if (!first) out.append(a, ':') catch std.process.exit(1);
        first = false;
        out.appendSlice(a, part) catch std.process.exit(1);
    }
    return out.items;
}

fn lastCall(text: []const u8, key: []const u8) ?usize {
    var pos: usize = 0;
    var found: ?usize = null;
    while (std.mem.indexOfPos(u8, text, pos, key)) |i| {
        if (i == 0 or !(std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_')) found = i;
        pos = i + key.len;
    }
    return found;
}

fn functionBody(text: []const u8) ?[]const u8 {
    const start = lastCall(text, "eb()") orelse return null;
    const brace = std.mem.indexOfScalarPos(u8, text, start, '{') orelse return null;
    var i = brace + 1;
    var depth: usize = 1;
    var marker: []const u8 = "";
    while (i < text.len) {
        if (marker.len > 0) {
            const nl = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
            const line = std.mem.trim(u8, text[i..nl], " \t\r");
            if (std.mem.eql(u8, line, marker)) marker = "";
            i = if (nl < text.len) nl + 1 else text.len;
            continue;
        }
        if (std.mem.startsWith(u8, text[i..], "<<'PY'") or std.mem.startsWith(u8, text[i..], "<<\"PY\"") or std.mem.startsWith(u8, text[i..], "<<PY")) {
            marker = "PY";
            const nl = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
            i = if (nl < text.len) nl + 1 else text.len;
            continue;
        }
        if (text[i] == '{') depth += 1;
        if (text[i] == '}') {
            depth -= 1;
            if (depth == 0) return text[brace + 1 .. i];
        }
        i += 1;
    }
    return null;
}

fn expandToken(a: Allocator, e: Env, tok: []const u8) []const u8 {
    const root = e.get("CONTROL_ROOT") orelse "";
    if (std.mem.eql(u8, tok, "$CONTROL_ROOT") or std.mem.eql(u8, tok, "${CONTROL_ROOT}")) return root;
    if (std.mem.indexOf(u8, tok, "$CONTROL_ROOT") != null or std.mem.indexOf(u8, tok, "${CONTROL_ROOT}") != null) {
        const with_brace = std.mem.replaceOwned(u8, a, tok, "${CONTROL_ROOT}", root) catch return tok;
        return std.mem.replaceOwned(u8, a, with_brace, "$CONTROL_ROOT", root) catch with_brace;
    }
    return tok;
}

const ParsedCmd = struct {
    args: []const []const u8,
    heredoc: ?[]const u8 = null,
};

fn parseCommand(a: Allocator, e: Env, body: []const u8, user: []const []const u8) ?ParsedCmd {
    const py_at = std.mem.indexOf(u8, body, "python3") orelse return null;
    const line_end = std.mem.indexOfScalarPos(u8, body, py_at, '\n') orelse body.len;
    const line = body[py_at..line_end];
    var here: ?[]const u8 = null;
    if (std.mem.indexOf(u8, line, "<<")) |_| {
        const after = std.mem.indexOfScalarPos(u8, body, line_end, '\n') orelse body.len;
        const start = if (line_end < body.len) line_end + 1 else body.len;
        const end_mark = std.mem.indexOfPos(u8, body, start, "\nPY") orelse return null;
        here = body[start..end_mark];
        _ = after;
    }
    var args: std.ArrayList([]const u8) = .empty;
    var i: usize = "python3".len;
    while (i < line.len) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i >= line.len or line[i] == ';' or std.mem.startsWith(u8, line[i..], "<<")) break;
        var tok: []const u8 = "";
        if (line[i] == '"' or line[i] == '\'') {
            const q = line[i];
            const close = std.mem.indexOfScalarPos(u8, line, i + 1, q) orelse line.len;
            tok = line[i + 1 .. close];
            i = if (close < line.len) close + 1 else line.len;
        } else {
            const begin = i;
            while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
            tok = line[begin..i];
        }
        if (std.mem.eql(u8, tok, "$@")) {
            if (user.len > 1) args.appendSlice(a, user[1..]) catch return null;
            continue;
        }
        if (std.mem.eql(u8, tok, "-") and here != null) continue;
        args.append(a, expandToken(a, e, tok)) catch return null;
    }
    return .{ .args = args.items, .heredoc = here };
}

fn writeBody(a: Allocator, e: Env, text: []const u8) ?[]u8 {
    const tmp = nonempty(e.get("TMPDIR")) orelse "/tmp";
    const path = fmt(a, "{s}/eb-local-eb-body.py", .{stripTrailingSlashes(tmp)});
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch return null;
    defer sys.close(fd);
    sys.writeAll(fd, text) catch return null;
    if (text.len == 0 or text[text.len - 1] != '\n') sys.writeAll(fd, "\n") catch return null;
    return path;
}

fn workspaceDirs(a: Allocator, e: Env) ?ExecPlan {
    const names = [_][]const u8{ "EASYBUILD_BUILDPATH", "TMPDIR", "XDG_CACHE_HOME", "CARGO_HOME", "WORKING_DIR" };
    for (names) |name| {
        const dir = e.get(name) orelse "";
        if (!isDir(dir)) {
            cli.err("missing workspace dir: {s}\n", .{dir});
            return .{ .code = 44 };
        }
        _ = a;
    }
    return .{ .code = 0 };
}

fn dieTerm() noreturn {
    _ = linux.kill(linux.getpid(), linux.SIG.TERM);
    var req = linux.timespec{ .sec = 2, .nsec = 0 };
    _ = linux.nanosleep(&req, null);
    linux.exit(143);
}

fn pythonPlan(a: Allocator, e: Env, parsed: ParsedCmd) ?ExecPlan {
    const py = which(a, e, "python3") orelse return null;
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, py) catch return null;
    if (parsed.heredoc) |doc| {
        const path = writeBody(a, e, doc) orelse return null;
        argv.append(a, path) catch return null;
    }
    argv.appendSlice(a, parsed.args) catch return null;
    return .{ .exe = py, .argv = argv.items };
}

/// A test shim named `eb` only existed to call a shell function.
/// Run the Python that function names, with argv.
/// This does not start a shell.
fn fixtureEb(a: Allocator, e: Env, exe: []const u8, argv: []const []const u8, prelude: []const u8) ?ExecPlan {
    const head = readText(a, exe) orelse return null;
    if (!textHas(head, "declare -F eb")) return null;
    if (prelude.len == 0) return .{ .code = 127 };
    const text = readText(a, prelude) orelse return .{ .code = 127 };
    const body = functionBody(text) orelse return .{ .code = 127 };
    const close = std.mem.indexOf(u8, text, body) orelse 0;
    if (std.mem.indexOfPos(u8, text, close + body.len, "unset -f eb") != null) {
        const dir = std.fs.path.dirname(exe) orelse return .{ .code = 127 };
        const saved = e.get("PATH") orelse "";
        const kept = a.dupe(u8, saved) catch return null;
        e.set("PATH", pathWithout(a, saved, dir));
        const alt = which(a, e, if (argv.len > 0) argv[0] else "eb");
        e.set("PATH", kept);
        if (alt == null or std.mem.eql(u8, alt.?, exe)) {
            cli.err("no eb double\n", .{});
            return .{ .code = 127 };
        }
        return .{ .exe = alt.?, .argv = argv };
    }
    if (textHas(body, "kill -TERM $$") and !textHas(body, "python3")) dieTerm();
    if (textHas(body, "missing workspace dir")) return workspaceDirs(a, e);
    const parsed = parseCommand(a, e, body, argv) orelse return .{ .code = 127 };
    return pythonPlan(a, e, parsed);
}

/// Resolve a test `eb` shim to the Python program its function names.
/// A release build returns null, and the caller runs `eb` itself.
pub fn resolveFixtureEb(a: Allocator, env: *const std.process.Environ.Map, argv: []const []const u8) ?ExecPlan {
    if (!test_bridge or argv.len == 0) return null;
    var builder = builderFrom(a, env);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    const exe = which(a, e, argv[0]) orelse return null;
    const prelude = if (e.get("EB_LOCAL_TEST_PRELUDE")) |p| a.dupe(u8, p) catch return null else "";
    return fixtureEb(a, e, exe, argv, prelude);
}

/// The test-ops Lmod entry.
/// An argv0 basename of `lmod` reaches this function.
pub fn lmodDouble(a: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    if (!test_bridge) return 2;
    var builder = builderFrom(a, env);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    const prelude = e.get("EB_LOCAL_TEST_LMOD_BRIDGE") orelse e.get("EB_LOCAL_TEST_PRELUDE") orelse return 2;
    if (e.get("EB_LOCAL_TEST_LMOD_BRIDGE") == null) {
        if (fixtureAttach(a, e, prelude) == null) return 2;
    }
    var rest = args;
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "python")) rest = rest[1..];
    if (rest.len == 0) return 2;
    var before = std.StringHashMap([]const u8).init(a);
    for (e.b.names.items) |name| {
        if (e.get(name)) |val| before.put(a.dupe(u8, name) catch return 1, a.dupe(u8, val) catch return 1) catch return 1;
    }
    const ran = fixtureOp(a, e, rest[0], rest[1..]) orelse return 1;
    defer ran.deinit(a);
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "import os\n") catch return 1;
    var seen = std.StringHashMap(void).init(a);
    for (e.b.names.items) |name| seen.put(name, {}) catch return 1;
    var old = before.iterator();
    while (old.next()) |kv| {
        if (seen.contains(kv.key_ptr.*)) continue;
        out.appendSlice(a, "del os.environ[") catch return 1;
        luaQuote(a, &out, kv.key_ptr.*);
        out.appendSlice(a, "]\n") catch return 1;
    }
    for (e.b.names.items) |name| {
        const val = e.get(name) orelse continue;
        if (before.get(name)) |prev| if (std.mem.eql(u8, prev, val)) continue;
        out.appendSlice(a, "os.environ[") catch return 1;
        luaQuote(a, &out, name);
        out.appendSlice(a, "] = ") catch return 1;
        luaQuote(a, &out, val);
        out.append(a, '\n') catch return 1;
    }
    cli.put(1, out.items);
    if (ran.stderr.len > 0) cli.put(2, ran.stderr);
    return @intCast(@min(ran.term.code(), 255));
}

fn luaQuote(a: Allocator, out: *std.ArrayList(u8), text: []const u8) void {
    out.append(a, '"') catch std.process.exit(1);
    for (text) |ch| {
        if (ch == '\\' or ch == '"') {
            out.append(a, '\\') catch std.process.exit(1);
            out.append(a, ch) catch std.process.exit(1);
        } else if (ch == '\n') {
            out.appendSlice(a, "\\n") catch std.process.exit(1);
        } else out.append(a, ch) catch std.process.exit(1);
    }
    out.append(a, '"') catch std.process.exit(1);
}

test "fixture install path honours control, then cvmfs, then site, then the user root" {
    const a = std.testing.allocator;
    const control = fixtureInstallPath(a, .{ .control = "/elsewhere", .cvmfs_set = true, .software = "/soft", .home = "/home/alice" });
    defer a.free(control);
    try std.testing.expectEqualStrings("/elsewhere", control);
    const cvmfs = fixtureInstallPath(a, .{ .cvmfs_set = true, .software = "/soft", .site_set = true, .site_software = "/site", .home = "/home/alice" });
    defer a.free(cvmfs);
    try std.testing.expectEqualStrings("/soft", cvmfs);
    const site = fixtureInstallPath(a, .{ .site_set = true, .site_software = "/site", .user = "/user", .home = "/home/alice" });
    defer a.free(site);
    try std.testing.expectEqualStrings("/site", site);
    const project = fixtureInstallPath(a, .{ .user = "", .project = "/proj", .home = "/home/alice", .short = true });
    defer a.free(project);
    try std.testing.expectEqualStrings("/proj/versions/2026.06", project);
    const home = fixtureInstallPath(a, .{ .home = "/home/alice" });
    defer a.free(home);
    try std.testing.expectEqualStrings("/home/alice/eessi/versions/2026.06/software/linux/x86_64/amd/zen4", home);
}

test "the launcher double names no shell" {
    const src = @embedFile("launcher.zig");
    const profile = "--" ++ "noprofile";
    const bridge = "bridge_" ++ "script";
    const bash = "/bin/" ++ "bash";
    try std.testing.expect(std.mem.indexOf(u8, src, profile) == null);
    try std.testing.expect(std.mem.indexOf(u8, src, bridge) == null);
    try std.testing.expect(std.mem.indexOf(u8, src, bash) == null);
}

test "the independent prefix harness frees every formatted prefix" {
    try @import("extend_prefix_harness.zig").check(extendInside, extendBelow);
}

test "an extend root of / holds every absolute install path" {
    const a = std.testing.allocator;
    try std.testing.expect(extendInside(a, "/", "/home/alice/eessi/versions/2026.06"));
    try std.testing.expect(extendInside(a, "/", "/"));
    try std.testing.expect(!extendInside(a, "/", "relative/eessi"));
    try std.testing.expect(!extendInside(a, "/", ""));
    try std.testing.expect(extendInside(a, "/home/alice/eessi", "/home/alice/eessi/versions"));
    try std.testing.expect(extendInside(a, "/home/alice/eessi", "/home/alice/eessi"));
    try std.testing.expect(!extendInside(a, "/home/alice/eessi", "/home/alice/eessi-old"));
    try std.testing.expect(extendBelow(a, "/", "/usr/bin/eb"));
    try std.testing.expect(!extendBelow(a, "/", "/"));
    try std.testing.expect(!extendBelow(a, "/home/alice/eessi", "/home/alice/eessi"));
}

test "a failed extend load keeps the nonzero Lmod status" {
    const a = std.testing.allocator;
    const failed = resultOf(a, 99, "") orelse return error.OutOfMemory;
    defer failed.deinit(a);
    try std.testing.expectEqual(@as(u8, 99), lmodFailure(failed));
    const flagged = resultOf(a, 0, "") orelse return error.OutOfMemory;
    defer flagged.deinit(a);
    try std.testing.expectEqual(@as(u8, 1), lmodFailure(flagged));
}

test "cargo target names are ASCII" {
    try std.testing.expect(cargoTargetName("CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER"));
    try std.testing.expect(!cargoTargetName("CARGO_TARGET_x86_64_LINKER"));
}

test "variantOk refuses a non-ASCII variant byte" {
    try std.testing.expect(variantOk("a+b"));
    try std.testing.expect(variantOk("A_1.2-3"));
    try std.testing.expect(!variantOk(""));
    try std.testing.expect(!variantOk(".hidden"));
    try std.testing.expect(!variantOk("-lead"));
    try std.testing.expect(!variantOk("a/b"));
    try std.testing.expect(!variantOk("\xC4\xB1"));
    try std.testing.expect(!variantOk("\xC4\xB0"));
    try std.testing.expect(!variantOk("\xD9\xA0"));
    try std.testing.expect(!variantOk("\xEF\xBC\x91"));
    try std.testing.expect(!variantOk("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
}

test "the EESSI Lmod init refuses a repository or version locateLmod does not try" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/cvmfs/software.eessi.io/versions/2026.06/init/lmod/bash", eessiInitOf(a, null, null));
    try std.testing.expectEqualStrings("/cvmfs/software.eessi.io/versions/2026.06/init/lmod/bash", eessiInitOf(a, "", ""));
    try std.testing.expectEqualStrings("/srv/eessi/versions/2025.06/init/lmod/bash", eessiInitOf(a, "/srv/eessi", "2025.06"));
    try std.testing.expectEqualStrings("", eessiInitOf(a, "/srv/../eessi", "2026.06"));
    try std.testing.expectEqualStrings("", eessiInitOf(a, "/srv/eessi", "1..2"));
    try std.testing.expectEqualStrings("", eessiInitOf(a, "/srv/eessi", "a/b"));
    try std.testing.expectEqualStrings("", eessiInitOf(a, "/srv/eessi", ".2026"));
    try std.testing.expectEqualStrings("", eessiInitOf(a, "/srv/eessi", "\xC4\xB1"));
    try std.testing.expectEqualStrings("", eessiInitOf(a, "/srv/eessi", "\xC4\xB0"));
    try std.testing.expectEqualStrings("", eessiInitOf(a, "/srv/eessi", "\xD9\xA0"));
    try std.testing.expectEqualStrings("", eessiInitOf(a, "/srv/eessi", "\xEF\xBC\x91"));
    try std.testing.expectEqualStrings("absent", listedInit(eessiInitOf(a, "/srv/eessi", "1..2")));
    try std.testing.expectEqualStrings("/srv/eessi/versions/2025.06/init/lmod/bash", listedInit(eessiInitOf(a, "/srv/eessi", "2025.06")));
}

test "the Lmod init order keeps a refused EESSI init empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("EESSI_CVMFS_REPO", "/srv/eessi");
    try env.put("EESSI_VERSION", ".2026");
    var builder = builderFrom(a, &env);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    const order = lmodOrder(a, e);
    try std.testing.expectEqualStrings("", order[0]);
    try std.testing.expectEqualStrings("/usr/share/lmod/lmod/init/bash", order[1]);
    try std.testing.expectEqualStrings("/etc/profile.d/lmod.sh", order[2]);
    e.set("LMOD_PKG", "/opt/lmod");
    e.set("EESSI_VERSION", "2025.06");
    const named = lmodOrder(a, e);
    try std.testing.expectEqualStrings("/opt/lmod/init/bash", named[0]);
    try std.testing.expectEqualStrings("/srv/eessi/versions/2025.06/init/lmod/bash", named[1]);
    try std.testing.expectEqualStrings("/etc/profile.d/lmod.sh", named[2]);
}

test "runsLmodFrom needs the Lmod executable locateLmod would run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-runs-lmod-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const env = std.process.Environ.Map.init(a);
    const init = fmt(a, "{s}/lmod/init/bash", .{root});
    try common.atomic.makedirs(fmt(a, "{s}/lmod/init", .{root}));
    const init_fd = try sys.openat(fsx.cwd, init, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try sys.writeAll(init_fd, "export LMOD_CMD=/opt/apps/lmod/lmod/libexec/lmod\n");
    sys.close(init_fd);
    try std.testing.expect(!runsLmodFrom(a, &env, init));
    try common.atomic.makedirs(fmt(a, "{s}/lmod/libexec", .{root}));
    const lmod_fd = try sys.openat(fsx.cwd, fmt(a, "{s}/lmod/libexec/lmod", .{root}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o755);
    sys.close(lmod_fd);
    try std.testing.expect(runsLmodFrom(a, &env, init));
    const eessi = fmt(a, "{s}/repo/versions/2026.06/init/lmod/bash", .{root});
    try common.atomic.makedirs(fmt(a, "{s}/repo/versions/2026.06/init/lmod", .{root}));
    const eessi_fd = try sys.openat(fsx.cwd, eessi, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    sys.close(eessi_fd);
    try std.testing.expect(!runsLmodFrom(a, &env, eessi));
}

fn probeTestFile(path: []const u8, data: []const u8, mode: u32) !void {
    const dir = std.fs.path.dirname(path) orelse return error.NoDir;
    try common.atomic.makedirs(dir);
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @intCast(mode));
    defer sys.close(fd);
    try sys.fchmod(fd, @intCast(mode));
    try sys.writeAll(fd, data);
}

test "doctor's Lmod probe finds Lmod beside an init and reads a fixture init" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "lmod-probe");
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("CONTROL_ROOT", root);

    const host_init = try std.fmt.allocPrint(a, "{s}/host/init/bash", .{root});
    try probeTestFile(host_init, "true\n", 0o644);
    try std.testing.expect(!probeInit(a, &env, host_init));

    const host_lmod = try std.fmt.allocPrint(a, "{s}/host/libexec/lmod", .{root});
    try probeTestFile(host_lmod, "lmod\n", 0o755);
    try std.testing.expect(probeInit(a, &env, host_init));

    const fixture_init = try std.fmt.allocPrint(a, "{s}/fixture/init/bash", .{root});
    try probeTestFile(fixture_init, "module() {\n    return 0\n}\n", 0o644);
    try std.testing.expect(probeInit(a, &env, fixture_init));

    const sourced = try std.fmt.allocPrint(a, "{s}/doubles.sh", .{root});
    try probeTestFile(sourced, "function module {\n    return 0\n}\n", 0o644);
    const sourced_init = try std.fmt.allocPrint(a, "{s}/sourced/init/bash", .{root});
    const sourced_text = try std.fmt.allocPrint(a, "source {s}\n", .{sourced});
    try probeTestFile(sourced_init, sourced_text, 0o644);
    try std.testing.expect(probeInit(a, &env, sourced_init));

    const alias_init = try std.fmt.allocPrint(a, "{s}/alias/init/bash", .{root});
    try probeTestFile(alias_init, "alias module=lmod\n", 0o644);
    try std.testing.expect(probeInit(a, &env, alias_init));

    const missing = try std.fmt.allocPrint(a, "{s}/absent/init/bash", .{root});
    try std.testing.expect(!probeInit(a, &env, missing));
}
