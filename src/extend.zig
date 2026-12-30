//! Run EasyBuild through EESSI-extend with no Slurm job.
//!
//! EESSI-extend reads EESSI_USER_INSTALL, EESSI_PROJECT_INSTALL,
//! EESSI_SITE_INSTALL and EESSI_CVMFS_INSTALL when it loads, and treats a
//! present empty value as set (`os.getenv(name) ~= nil`). This allows at
//! most one of those. The Zig launcher applies the init environment, loads
//! the module and execs eb. The module sets the hooks, the RPATH and
//! EASYBUILD_UMASK; nothing here replaces them.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const testscratch = @import("testscratch.zig");
const launcher = @import("launcher.zig");
const Allocator = std.mem.Allocator;

/// The install EESSI-extend makes, chosen by which install variable is set:
/// `EESSI_USER_INSTALL`, `EESSI_PROJECT_INSTALL`, `EESSI_SITE_INSTALL` or
/// `EESSI_CVMFS_INSTALL`.
pub const Mode = enum { user, project, site, cvmfs };

/// What `select` chose: the install mode, and the umask the launcher runs
/// with for it, the one EESSI-extend sets for that mode.
pub const Selection = struct {
    mode: Mode,
    /// Process umask, as octal digits: 077, 002 or 022.
    umask: []const u8,
};

/// `error.TooMany` when more than one install variable is set, a present
/// empty one included; `tooMany` says which.
pub const SelectError = error{TooMany};

const Name = struct {
    name: []const u8,
    mode: Mode,
    umask: []const u8,
};

/// The order is the order the refusal names them. A present empty value
/// counts: EESSI-extend uses the same test.
const names = [_]Name{
    .{ .name = "EESSI_USER_INSTALL", .mode = .user, .umask = "077" },
    .{ .name = "EESSI_PROJECT_INSTALL", .mode = .project, .umask = "002" },
    .{ .name = "EESSI_SITE_INSTALL", .mode = .site, .umask = "022" },
    .{ .name = "EESSI_CVMFS_INSTALL", .mode = .cvmfs, .umask = "022" },
};

/// The install variable that selects MODE.
pub fn variable(mode: Mode) []const u8 {
    for (names) |n| if (n.mode == mode) return n.name;
    unreachable;
}

/// `EB_LOCAL_EESSI_EXTEND` is how a caller that can pass only one program
/// (an eb-stack target's EasyBuild command) selects this launcher. Every
/// argument is then eb's. Empty and `0` leave the ordinary commands alone.
pub fn engaged(env: *const std.process.Environ.Map) bool {
    const v = env.get("EB_LOCAL_EESSI_EXTEND") orelse return false;
    return v.len != 0 and !std.mem.eql(u8, v, "0");
}

/// None of the four is a user install, and nothing is exported. On EESSI
/// 2026.06 the module's help text says `$HOME/EESSI`, and the loaded module
/// uses `$HOME/eessi` without requiring that directory to exist. Exporting
/// the uppercase path would make the module demand a directory it does not use.
pub fn select(env: *const std.process.Environ.Map) SelectError!Selection {
    var chosen: ?usize = null;
    for (names, 0..) |n, i| {
        if (env.get(n.name) != null) {
            if (chosen != null) return error.TooMany;
            chosen = i;
        }
    }
    const i = chosen orelse return .{ .mode = .user, .umask = "077" };
    return .{ .mode = names[i].mode, .umask = names[i].umask };
}

/// Why `select` refused: each install variable that is set, with its
/// value, and what EESSI-extend does with them. With a project and a user
/// variable it loads and makes a private user install; with a site or a
/// cvmfs one and another it refuses to load. One of them is usually left
/// from an earlier session.
pub fn tooMany(a: Allocator, env: *const std.process.Environ.Map) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var set: usize = 0;
    for (names) |n| {
        if (env.get(n.name) != null) set += 1;
    }
    try out.appendSlice(a, "eb-local: ");
    var shown: usize = 0;
    for (names) |n| {
        const v = env.get(n.name) orelse continue;
        if (shown > 0) try out.appendSlice(a, if (shown + 1 == set) " and " else ", ");
        try out.print(a, "{s}=", .{n.name});
        try appendQuoted(a, &out, v);
        shown += 1;
    }
    try out.appendSlice(a, if (set == 2) " are both set; " else " are all set; ");
    if (env.get("EESSI_CVMFS_INSTALL") != null) {
        try out.appendSlice(a, "EESSI-extend refuses to load with EESSI_CVMFS_INSTALL and any other install variable.\n");
    } else if (env.get("EESSI_SITE_INSTALL") != null) {
        try out.appendSlice(a, "EESSI-extend refuses to load with EESSI_SITE_INSTALL and a user or project install variable.\n");
    } else {
        try out.appendSlice(a, "EESSI-extend would make a private user install (umask 077) under ");
        try appendQuoted(a, &out, env.get("EESSI_USER_INSTALL").?);
        try out.appendSlice(a, ", not a project install under ");
        try appendQuoted(a, &out, env.get("EESSI_PROJECT_INSTALL").?);
        try out.appendSlice(a, ".\n");
    }
    try out.appendSlice(a,
        \\  Unset the one an earlier session left (a shell startup file, or eval "$(eb-local env)" for another prefix):
        \\  set at most one of EESSI_USER_INSTALL, EESSI_PROJECT_INSTALL, EESSI_SITE_INSTALL, EESSI_CVMFS_INSTALL; with none set, eb-local uses its configured prefix or project
        \\
    );
    return out.toOwnedSlice(a);
}

/// S as one shell word, as eb-local prints values elsewhere.
fn appendQuoted(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    const safe = s.len > 0 and for (s) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "_./:@%+,=-", ch) != null)) break false;
    } else true;
    if (safe) return out.appendSlice(a, s);
    try out.append(a, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, ch);
    }
    try out.append(a, '\'');
}

/// Drop the launcher switch, so a build that itself runs eb-local does not
/// enter this mode again. Install variables are left as the caller set them.
pub fn apply(env: *std.process.Environ.Map) void {
    const drop = [_][]const u8{ "EB_LOCAL_EESSI_EXTEND", "BASH_ENV", "ENV", "SHELLOPTS", "PS4", "BASHOPTS", "LD_PRELOAD", "LD_AUDIT" };
    for (drop) |name| _ = env.swapRemove(name);
}

/// The EESSI init the Zig launcher applies, with the launcher's defaults for an
/// unset or empty `EESSI_CVMFS_REPO` and `EESSI_VERSION`.
fn singleSegment(v: []const u8) bool {
    if (v.len == 0 or std.mem.indexOf(u8, v, "..") != null) return false;
    for (v) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

fn repoOk(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/') return false;
    var it = std.mem.splitScalar(u8, path, '/');
    var first = true;
    while (it.next()) |part| {
        if (first) {
            first = false;
            if (part.len == 0) continue;
        }
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Path of the EESSI Lmod init for `EESSI_CVMFS_REPO` and `EESSI_VERSION`.
pub fn initPath(a: Allocator, env: *const std.process.Environ.Map) Allocator.Error![]const u8 {
    const repo = env.get("EESSI_CVMFS_REPO") orelse "";
    const ver = env.get("EESSI_VERSION") orelse "";
    var base_repo = if (repo.len > 0) repo else "/cvmfs/software.eessi.io";
    while (base_repo.len > 1 and base_repo[base_repo.len - 1] == '/') base_repo = base_repo[0 .. base_repo.len - 1];
    if (!repoOk(base_repo)) base_repo = "/cvmfs/software.eessi.io";
    const prefix = if (std.mem.eql(u8, base_repo, "/")) "" else base_repo;
    const version = if (singleSegment(ver)) ver else "2026.06";
    return std.fmt.allocPrint(a, "{s}/versions/{s}/init/lmod/bash", .{ prefix, version });
}

/// Caller-shell lines that drop a host Cargo linker.
pub const cargo_linker =
    \\unset RUSTC_WRAPPER CARGO_BUILD_RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER RUSTFLAGS CARGO_ENCODED_RUSTFLAGS \
    \\  CMAKE_C_COMPILER_LAUNCHER CMAKE_CXX_COMPILER_LAUNCHER CMAKE_Fortran_COMPILER_LAUNCHER || true
    \\# [A-Z] follows the caller locale. Turkish counts i as uppercase.
    \\_eb_local_cargo_names=$(env | LC_ALL=C awk -F= '/^CARGO_TARGET_[A-Z0-9_]*_(LINKER|RUSTFLAGS)=/{print $1}')
    \\if [ -n "${_eb_local_cargo_names}" ]; then
    \\  while IFS= read -r _eb_local_cargo_name; do
    \\    [ -n "${_eb_local_cargo_name}" ] || continue
    \\    case ${_eb_local_cargo_name} in
    \\      *[!ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*)
    \\        continue
    \\        ;;
    \\      CARGO_TARGET_*_LINKER|CARGO_TARGET_*_RUSTFLAGS)
    \\        unset "${_eb_local_cargo_name}"
    \\        ;;
    \\    esac
    \\  done <<EOF
    \\${_eb_local_cargo_names}
    \\EOF
    \\fi
    \\unset _eb_local_cargo_names _eb_local_cargo_name
    \\_triple=""
    \\if _host=$(rustc -vV 2>/dev/null); then
    \\  _triple=$(printf '%s\n' "$_host" | awk '/^host:/{print $2}')
    \\fi
    \\# [:lower:] and [:upper:] follow the caller locale. Turkish leaves i as i.
    \\_triple_env=$(printf %s "${_triple}" | LC_ALL=C tr '[:lower:]-' '[:upper:]_')
    \\# musl's CC is several words. Cargo wants one program path, so leave the linker unset.
    \\# CC is quoted. A space or a `$` in the value stays literal, for exec, pie and a dynamic dev.
    \\if [ "${EB_LOCAL_DEV_STATIC-}" = musl ]; then
    \\  unset LINKER
    \\else
    \\  export LINKER="${CC:-gcc}"
    \\  if [ -n "${_triple_env}" ]; then
    \\    export "CARGO_TARGET_${_triple_env}_LINKER=${CC:-gcc}"
    \\  fi
    \\fi
    \\if { [ "${EB_LOCAL_DEV_STATIC-}" = exec ] || [ "${EB_LOCAL_DEV_STATIC-}" = pie ]; } && [ -n "${_triple_env-}" ]; then
    \\  export "CARGO_TARGET_${_triple_env}_RUSTFLAGS=-C target-feature=+crt-static"
    \\fi
;

/// Caller-shell lines that name the host's CA bundle.
pub const host_ca_bundle =
    \\if [ ! -r /etc/ssl/certs/ca-certificates.crt ]; then
    \\    for _eb_local_ca in /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem; do
    \\        if [ -r "$_eb_local_ca" ]; then
    \\            [ -n "${SSL_CERT_FILE-}" ] || export SSL_CERT_FILE="$_eb_local_ca"
    \\            [ -n "${CARGO_HTTP_CAINFO-}" ] || export CARGO_HTTP_CAINFO="$_eb_local_ca"
    \\            break
    \\        fi
    \\    done
    \\    unset _eb_local_ca
    \\fi
;

/// Set by eb-local closure publish only; removed from the caller's environment.
pub const staged_rebuild_var = "EB_LOCAL_STAGED_REBUILD";

/// Starts this program's Zig extend launcher with the umask, the mode, the EESSI-extend module and `eb_args`.
/// The caller frees the returned slice.
/// A duplicated program path is the only element the caller also frees.
pub fn commandLine(a: Allocator, sel: Selection, extend_module: []const u8, eb_args: []const []const u8) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(a);
    var buf: [sys.path_max]u8 = undefined;
    const n = linux.readlinkat(linux.AT.FDCWD, "/proc/self/exe", &buf, buf.len);
    const self = if (linux.errno(n) == .SUCCESS and n > 0 and n < buf.len) try a.dupe(u8, buf[0..n]) else "eb-local";
    try argv.appendSlice(a, &.{
        self, "__extend-launch", sel.umask, @tagName(sel.mode), extend_module,
    });
    try argv.appendSlice(a, eb_args);
    return try argv.toOwnedSlice(a);
}

// ---- tests ----------------------------------------------------------------

const testing = std.testing;

fn put(env: *std.process.Environ.Map, k: []const u8, v: []const u8) !void {
    try env.put(k, v);
}

test "a present empty install variable is that mode" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try put(&env, "EESSI_SITE_INSTALL", "");
    const site = try select(&env);
    try testing.expectEqual(Mode.site, site.mode);
    try testing.expectEqualStrings("022", site.umask);

    try put(&env, "EESSI_CVMFS_INSTALL", "");
    try testing.expectError(error.TooMany, select(&env));
    _ = env.swapRemove("EESSI_SITE_INSTALL");
    const cvmfs = try select(&env);
    try testing.expectEqual(Mode.cvmfs, cvmfs.mode);
    try testing.expectEqualStrings("022", cvmfs.umask);

    _ = env.swapRemove("EESSI_CVMFS_INSTALL");
    try put(&env, "EESSI_USER_INSTALL", "");
    const user = try select(&env);
    try testing.expectEqual(Mode.user, user.mode);
    try testing.expectEqualStrings("077", user.umask);

    try put(&env, "EESSI_PROJECT_INSTALL", "/project");
    try testing.expectError(error.TooMany, select(&env));
}

test "no install variable is a user install and exports nothing" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const sel = try select(&env);
    try testing.expectEqual(Mode.user, sel.mode);
    try testing.expectEqualStrings("077", sel.umask);
    apply(&env);
    try testing.expect(env.get("EESSI_USER_INSTALL") == null);
}

test "a project prefix is group-writable and a named user prefix is private" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try put(&env, "EESSI_PROJECT_INSTALL", "/project/eessi");
    const project = try select(&env);
    try testing.expectEqual(Mode.project, project.mode);
    try testing.expectEqualStrings("002", project.umask);
    _ = env.swapRemove("EESSI_PROJECT_INSTALL");
    try put(&env, "EESSI_USER_INSTALL", "/home/u/mine");
    const user = try select(&env);
    try testing.expectEqual(Mode.user, user.mode);
    try testing.expectEqualStrings("077", user.umask);
}

test "the launcher switch is only a non-empty value other than zero" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expect(!engaged(&env));
    try put(&env, "EB_LOCAL_EESSI_EXTEND", "");
    try testing.expect(!engaged(&env));
    try put(&env, "EB_LOCAL_EESSI_EXTEND", "0");
    try testing.expect(!engaged(&env));
    try put(&env, "EB_LOCAL_EESSI_EXTEND", "1");
    try testing.expect(engaged(&env));
}

test "eb arguments follow the mode, the umask and the module" {
    const sel: Selection = .{ .mode = .site, .umask = "022" };
    const argv = try commandLine(testing.allocator, sel, test_extend, &.{ "--robot", "zlib.eb" });
    defer {
        if (!std.mem.eql(u8, argv[0], "eb-local")) testing.allocator.free(argv[0]);
        testing.allocator.free(argv);
    }
    try testing.expectEqualStrings("__extend-launch", argv[1]);
    try testing.expectEqualStrings("022", argv[2]);
    try testing.expectEqualStrings("site", argv[3]);
    try testing.expectEqualStrings(test_extend, argv[4]);
    try testing.expectEqualStrings("--robot", argv[5]);
    try testing.expectEqualStrings("zlib.eb", argv[6]);
}

const test_extend = "EESSI-extend/2026.06-easybuild";

/// `true` when `path` is inside `root`.
fn underRoot(root: []const u8, path: []const u8) bool {
    return path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == '/';
}

const Run = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    env: std.process.Environ.Map,

    fn init() !Run {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const root = try testscratch.dir(a, "extend-test");
        var env = std.process.Environ.Map.init(testing.allocator);
        errdefer env.deinit();
        const home = try std.fs.path.join(a, &.{ root, "home" });
        try common.atomic.makedirs(home);
        const bin = try std.fs.path.join(a, &.{ root, "bin" });
        try common.atomic.makedirs(bin);
        const tools = try std.fs.path.join(a, &.{ root, "tools" });
        try testscratch.linkTools(a, tools, testscratch.callerPath(), &.{ "bash", "env", "chmod" });
        try env.put("HOME", home);
        try env.put("PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ bin, tools }));
        try env.put("EESSI_CVMFS_REPO", try std.fs.path.join(a, &.{ root, "repo" }));
        const search = env.get("PATH").?;
        try testing.expect((try proc.which(a, "rustc", search)) == null);
        try testing.expect((try proc.which(a, "eessi-arch-guard", search)) == null);
        return .{ .arena = arena, .root = root, .env = env };
    }

    fn deinit(self: *Run) void {
        fsx.deleteTree(self.arena.allocator(), fsx.cwd, self.root) catch {};
        self.env.deinit();
        self.arena.deinit();
    }

    fn write(self: *Run, rel: []const u8, text: []const u8, mode: u32) !void {
        const a = self.arena.allocator();
        const path = try std.fs.path.join(a, &.{ self.root, rel });
        if (std.fs.path.dirname(path)) |dir| try common.atomic.makedirs(dir);
        const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, mode);
        defer sys.close(fd);
        try sys.writeAll(fd, text);
        try sys.fchmod(fd, mode);
    }

    /// A repository whose init sets the trees the EESSI module sets and
    /// defines `module`, which on load sets the hooks, the EasyBuild umask,
    /// the EasyBuild prefix and the install path the real module sets.
    /// FAKE_INSTALLPATH replaces that install path, and FAKE_SETS, NAME=VALUE,
    /// is set after it is chosen, as a site load hook would; FAKE_NO_SITE_PATH
    /// leaves the site tree unset. `eb` prints the process umask and then the
    /// environment.
    fn fake(self: *Run, version: []const u8, eprefix: ?[]const u8) !void {
        var init_text: std.ArrayList(u8) = .empty;
        errdefer init_text.deinit(self.arena.allocator());
        const a = self.arena.allocator();
        try init_text.appendSlice(a,
            \\export EESSI_SOFTWARE_PATH="$EESSI_CVMFS_REPO/versions/2026.06/software/linux/x86_64/amd/zen4"
            \\[ -n "${FAKE_NO_SITE_PATH:-}" ] ||
            \\  export EESSI_SITE_SOFTWARE_PATH="$EESSI_CVMFS_REPO/host_injections/2026.06/software/linux/x86_64/amd/zen4"
            \\module() {
            \\  if [ "$1" = load ]; then
            \\    export FAKE_LOADED="$2"
            \\    export EASYBUILD_HOOKS=/eessi/init/easybuild/eb_hooks.py
            \\    export EASYBUILD_RPATH=1
            \\    export EASYBUILD_UMASK=from-the-module
            \\    export EASYBUILD_PREFIX="${WORKING_DIR:-/tmp/$USER}/easybuild"
            \\    if [ -n "${EESSI_CVMFS_INSTALL+set}" ]; then installpath=$EESSI_SOFTWARE_PATH
            \\    elif [ -n "${EESSI_SITE_INSTALL+set}" ]; then installpath=${EESSI_SITE_SOFTWARE_PATH-}
            \\    else installpath="${EESSI_USER_INSTALL:-${EESSI_PROJECT_INSTALL:-$HOME/eessi}}/versions/2026.06/software/linux/x86_64/amd/zen4"
            \\    fi
            \\    export EASYBUILD_INSTALLPATH="${FAKE_INSTALLPATH:-$installpath}"
            \\    [ -z "${FAKE_SETS:-}" ] || export "$FAKE_SETS"
            \\  fi
            \\}
            \\
        );
        if (eprefix) |e| try init_text.print(a, "export EESSI_EPREFIX={s}\n", .{e});
        const rel = try std.fmt.allocPrint(a, "repo/versions/{s}/init/lmod/bash", .{version});
        try self.write(rel, init_text.items, 0o644);
        try self.write("bin/eb",
            \\#!/bin/sh
            \\umask
            \\env
            \\
        , 0o755);
    }

    fn launch(self: *Run, eb_args: []const []const u8) !proc.Result {
        const a = self.arena.allocator();
        const sel = select(&self.env) catch |err| switch (err) {
            error.TooMany => return .{
                .term = .{ .exited = 3 },
                .stdout = try a.dupe(u8, ""),
                .stderr = try tooMany(a, &self.env),
            },
        };
        apply(&self.env);
        const argv = try commandLine(a, sel, test_extend, eb_args);
        const envp = try envBlock(a, &self.env);
        var out_pipe: [2]i32 = undefined;
        var err_pipe: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&out_pipe, .{})) != .SUCCESS) return error.Pipe;
        if (linux.errno(linux.pipe2(&err_pipe, .{})) != .SUCCESS) return error.Pipe;
        const pid = linux.fork();
        if (linux.errno(pid) != .SUCCESS) return error.Fork;
        if (pid == 0) {
            _ = linux.close(out_pipe[0]);
            _ = linux.close(err_pipe[0]);
            _ = linux.dup2(out_pipe[1], 1);
            _ = linux.dup2(err_pipe[1], 2);
            _ = linux.close(out_pipe[1]);
            _ = linux.close(err_pipe[1]);
            const code = launcher.extendLaunch(a, &self.env, argv[2..]);
            linux.exit(code);
        }
        _ = linux.close(out_pipe[1]);
        _ = linux.close(err_pipe[1]);
        const stdout = fsx.readAll(a, out_pipe[0], 1 << 20) catch try a.alloc(u8, 0);
        const stderr = fsx.readAll(a, err_pipe[0], 1 << 20) catch try a.alloc(u8, 0);
        _ = linux.close(out_pipe[0]);
        _ = linux.close(err_pipe[0]);
        var status: i32 = 0;
        _ = linux.waitpid(@intCast(pid), &status, 0);
        const raw: u32 = @bitCast(status);
        const term: proc.Term = if (linux.W.IFEXITED(raw)) .{ .exited = linux.W.EXITSTATUS(raw) } else .{ .exited = 255 };
        _ = envp;
        return .{ .term = term, .stdout = stdout, .stderr = stderr };
    }
};

fn envBlock(a: Allocator, map: *const std.process.Environ.Map) Allocator.Error!proc.Envp {
    var lines: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (lines.items) |line| a.free(line);
        lines.deinit(a);
    }
    var it = map.iterator();
    while (it.next()) |kv| {
        const line = try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }, 0);
        errdefer a.free(line);
        try lines.append(a, line);
    }
    var block: std.ArrayList(?[*:0]const u8) = .empty;
    errdefer block.deinit(a);
    for (lines.items) |line| try block.append(a, line.ptr);
    try block.append(a, null);
    const owned = try block.toOwnedSlice(a);
    lines.deinit(a);
    return @ptrCast(owned.ptr);
}

fn envVar(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > name.len and std.mem.startsWith(u8, line, name) and line[name.len] == '=')
            return line[name.len + 1 ..];
    }
    return null;
}

fn firstLine(text: []const u8) []const u8 {
    const n = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..n];
}

fn ok(r: proc.Result) !void {
    if (r.term.code() != 0) {
        std.debug.print("status {d}\n{s}\n", .{ r.term.code(), r.stderr });
        return error.TestUnexpectedResult;
    }
}

fn machine(buf: *[64]u8) []const u8 {
    var u: linux.utsname = undefined;
    _ = linux.uname(&u);
    const name = std.mem.sliceTo(&u.machine, 0);
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

/// The module installs into `$HOME/eessi` by default, though its help text
/// says `$HOME/EESSI`; neither is made.
fn noDefaultPrefix(r: *Run) !void {
    for ([_][]const u8{ "home/eessi", "home/EESSI" }) |rel| {
        const path = try std.fs.path.join(r.arena.allocator(), &.{ r.root, rel });
        try testing.expect(fsx.statAt(fsx.cwd, path, false) == error.NotFound);
    }
}

fn kept(text: []const u8) !void {
    try testing.expectEqualStrings("/eessi/init/easybuild/eb_hooks.py", envVar(text, "EASYBUILD_HOOKS").?);
    try testing.expectEqualStrings("1", envVar(text, "EASYBUILD_RPATH").?);
    try testing.expectEqualStrings("from-the-module", envVar(text, "EASYBUILD_UMASK").?);
    try testing.expect(envVar(text, "EESSI_EASYBUILD_HOOKS_OVERRIDE") == null);
}

test "without a version it loads the current EESSI" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const out = try r.launch(&.{});
    try ok(out);
    try kept(out.stdout);
    var arch_buf: [64]u8 = undefined;
    const compat = try std.fmt.allocPrint(r.arena.allocator(), "{s}/repo/versions/2026.06/compat/linux/{s}/usr/bin:", .{ r.root, machine(&arch_buf) });
    const path = envVar(out.stdout, "PATH").?;
    try testing.expect(std.mem.startsWith(u8, path, compat));
    try testing.expectEqualStrings("0077", firstLine(out.stdout));
}

test "an eb beside a python that imports easybuild runs with that python" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.write("bin/python", "#!/bin/sh\nexit 0\n", 0o755);
    const out = try r.launch(&.{});
    try ok(out);
    const beside = try std.fs.path.join(r.arena.allocator(), &.{ r.root, "bin", "python" });
    try testing.expectEqualStrings(beside, envVar(out.stdout, "EB_PYTHON").?);
}

test "a python beside eb that lacks easybuild or a set EB_PYTHON is left alone" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.write("bin/python", "#!/bin/sh\nexit 1\n", 0o755);
    const out = try r.launch(&.{});
    try ok(out);
    try testing.expect(envVar(out.stdout, "EB_PYTHON") == null);
    try r.write("bin/python", "#!/bin/sh\nexit 0\n", 0o755);
    try put(&r.env, "EB_PYTHON", "/opt/chosen/python");
    const kept_out = try r.launch(&.{});
    try ok(kept_out);
    try testing.expectEqualStrings("/opt/chosen/python", envVar(kept_out.stdout, "EB_PYTHON").?);
}

test "the configured EESSI-extend loads by its full name under a site's exact matching" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try put(&r.env, "LMOD_EXACT_MATCH", "yes");
    const out = try r.launch(&.{});
    try ok(out);
    try testing.expectEqualStrings(test_extend, envVar(out.stdout, "FAKE_LOADED").?);
    try testing.expectEqualStrings("no", envVar(out.stdout, "LMOD_EXACT_MATCH").?);
}

test "the compat layer comes from the init" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", "/opt/eessi-compat");
    const out = try r.launch(&.{});
    try ok(out);
    const path = envVar(out.stdout, "PATH").?;
    try testing.expect(std.mem.startsWith(u8, path, "/opt/eessi-compat/usr/bin:"));
}

test "a named user prefix is created private" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const prefix = try std.fs.path.join(r.arena.allocator(), &.{ r.root, "home/eessi-mine" });
    try r.env.put("EESSI_USER_INSTALL", prefix);
    const out = try r.launch(&.{});
    try ok(out);
    const st = try fsx.statAt(fsx.cwd, prefix, false);
    try testing.expect(st.isDir());
    try testing.expectEqual(@as(u32, 0o700), st.perm());
    try testing.expectEqualStrings(prefix, envVar(out.stdout, "EESSI_USER_INSTALL").?);
    try testing.expectEqualStrings("0077", firstLine(out.stdout));
    try kept(out.stdout);
}

test "with no install variable nothing is exported or created" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const out = try r.launch(&.{});
    try ok(out);
    try testing.expect(envVar(out.stdout, "EESSI_USER_INSTALL") == null);
    try testing.expectEqualStrings("0077", firstLine(out.stdout));
    try noDefaultPrefix(&r);
}

test "a project prefix is not created" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const project = try std.fs.path.join(r.arena.allocator(), &.{ r.root, "project" });
    try r.env.put("EESSI_PROJECT_INSTALL", project);
    const out = try r.launch(&.{});
    try ok(out);
    try testing.expect(fsx.statAt(fsx.cwd, project, false) == error.NotFound);
    try testing.expect(envVar(out.stdout, "EESSI_USER_INSTALL") == null);
    try testing.expectEqualStrings(project, envVar(out.stdout, "EESSI_PROJECT_INSTALL").?);
    try testing.expectEqualStrings("0002", firstLine(out.stdout));
    try kept(out.stdout);
}

test "an empty install variable is not a user prefix" {
    const Row = struct {
        variable: []const u8,
        umask: []const u8,
        echoed: bool,
        default_tree: bool,
        keep_module: bool,
    };
    const rows = [_]Row{
        .{ .variable = "EESSI_SITE_INSTALL", .umask = "0022", .echoed = true, .default_tree = false, .keep_module = true },
        .{ .variable = "EESSI_CVMFS_INSTALL", .umask = "0022", .echoed = true, .default_tree = false, .keep_module = false },
        .{ .variable = "EESSI_USER_INSTALL", .umask = "0077", .echoed = true, .default_tree = false, .keep_module = false },
    };
    for (rows) |row| {
        var r = try Run.init();
        defer r.deinit();
        try r.fake("2026.06", null);
        try r.env.put(row.variable, "");
        const out = try r.launch(&.{});
        try ok(out);
        if (row.default_tree) return error.TestUnexpectedResult else try noDefaultPrefix(&r);
        if (!std.mem.eql(u8, row.variable, "EESSI_USER_INSTALL")) {
            try testing.expect(envVar(out.stdout, "EESSI_USER_INSTALL") == null);
        }
        if (row.echoed) {
            try testing.expectEqualStrings("", envVar(out.stdout, row.variable).?);
        } else {
            try testing.expect(envVar(out.stdout, row.variable) == null);
        }
        try testing.expectEqualStrings(row.umask, firstLine(out.stdout));
        if (row.keep_module) try kept(out.stdout);
    }
}

test "an empty site install with a user prefix is refused" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.env.put("EESSI_SITE_INSTALL", "");
    try r.env.put("EESSI_USER_INSTALL", "/x");
    const out = try r.launch(&.{});
    try testing.expectEqual(@as(u32, 3), out.term.code());
    try noDefaultPrefix(&r);
}

test "two prefixes are refused" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.env.put("EESSI_USER_INSTALL", "/x");
    try r.env.put("EESSI_PROJECT_INSTALL", "/y");
    const out = try r.launch(&.{});
    try testing.expectEqual(@as(u32, 3), out.term.code());
    try testing.expectEqualStrings("", out.stdout);
    try testing.expect(std.mem.startsWith(u8, out.stderr, "eb-local: EESSI_USER_INSTALL=/x and EESSI_PROJECT_INSTALL=/y are both set; " ++
        "EESSI-extend would make a private user install (umask 077) under /x, not a project install under /y.\n"));
}

test "the refusal of several install variables names each and what EESSI-extend does" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try put(&env, "EESSI_USER_INSTALL", "/home/alice/eessi");
    try put(&env, "EESSI_SITE_INSTALL", "");
    const site = try tooMany(testing.allocator, &env);
    defer testing.allocator.free(site);
    try testing.expectEqualStrings(
        \\eb-local: EESSI_USER_INSTALL=/home/alice/eessi and EESSI_SITE_INSTALL='' are both set; EESSI-extend refuses to load with EESSI_SITE_INSTALL and a user or project install variable.
        \\  Unset the one an earlier session left (a shell startup file, or eval "$(eb-local env)" for another prefix):
        \\  set at most one of EESSI_USER_INSTALL, EESSI_PROJECT_INSTALL, EESSI_SITE_INSTALL, EESSI_CVMFS_INSTALL; with none set, eb-local uses its configured prefix or project
        \\
    , site);

    try put(&env, "EESSI_PROJECT_INSTALL", "/projects/a b");
    try put(&env, "EESSI_CVMFS_INSTALL", "1");
    const all = try tooMany(testing.allocator, &env);
    defer testing.allocator.free(all);
    try testing.expect(std.mem.startsWith(u8, all, "eb-local: EESSI_USER_INSTALL=/home/alice/eessi, EESSI_PROJECT_INSTALL='/projects/a b', " ++
        "EESSI_SITE_INSTALL='' and EESSI_CVMFS_INSTALL=1 are all set; " ++
        "EESSI-extend refuses to load with EESSI_CVMFS_INSTALL and any other install variable.\n"));
}

test "an install path outside the selected tree stops eb" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const a = r.arena.allocator();
    const mine = try std.fs.path.join(a, &.{ r.root, "home/mine" });
    try r.env.put("EESSI_USER_INSTALL", mine);
    for ([_][]const u8{ "/elsewhere/software", try std.fmt.allocPrint(a, "{s}/../other/versions", .{mine}), try std.fmt.allocPrint(a, "{s}-old/versions", .{mine}) }) |moved| {
        try r.env.put("FAKE_INSTALLPATH", moved);
        const out = try r.launch(&.{});
        try testing.expectEqual(@as(u32, 2), out.term.code());
        try testing.expectEqualStrings("", out.stdout);
        const said = try std.fmt.allocPrint(a, "eb-local: EESSI-extend set the install path to {s}, outside {s}, where a user install goes; nothing was built.\n" ++
            "  The install variable did not choose it: a site Lmod hook, a changed EESSI-extend, or a character such as - in EESSI_CVMFS_REPO, " ++
            "which EESSI-extend matches as a Lua pattern, did. See \"Where EESSI-extend installs\": https://stackhands.github.io/eb-local/explanation/install-variables.html\n", .{ moved, mine });
        try testing.expectEqualStrings(said, out.stderr);
    }
    try r.env.put("FAKE_INSTALLPATH", mine);
    try ok(try r.launch(&.{}));
}

test "an EasyBuild install path for software or modules alone stops eb" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.env.put("EASYBUILD_INSTALLPATH_MODULES", "/home/alice/old-modules");
    const out = try r.launch(&.{});
    try testing.expectEqual(@as(u32, 2), out.term.code());
    try testing.expectEqualStrings("", out.stdout);
    const said = try std.fmt.allocPrint(r.arena.allocator(), "eb-local: EASYBUILD_INSTALLPATH_MODULES=/home/alice/old-modules is set in this shell " ++
        "and would put part of this install outside {s}/home/eessi; nothing was built.\n" ++
        "  Unset it: EasyBuild installs software and modules below the install path EESSI-extend sets. " ++
        "See \"Where EESSI-extend installs\": https://stackhands.github.io/eb-local/explanation/install-variables.html\n", .{r.root});
    try testing.expectEqualStrings(said, out.stderr);

    _ = r.env.swapRemove("EASYBUILD_INSTALLPATH_MODULES");
    try r.env.put("FAKE_SETS", "EASYBUILD_INSTALLPATH_SOFTWARE=/home/alice/old-software");
    const hooked = try r.launch(&.{});
    try testing.expectEqual(@as(u32, 2), hooked.term.code());
    try testing.expectEqualStrings("", hooked.stdout);
    const hook_said = try std.fmt.allocPrint(r.arena.allocator(), "eb-local: loading EESSI-extend set EASYBUILD_INSTALLPATH_SOFTWARE=/home/alice/old-software, " ++
        "which would put part of this install outside {s}/home/eessi; nothing was built.\n" ++
        "  A site Lmod hook or a changed EESSI-extend set it. See \"Where EESSI-extend installs\": https://stackhands.github.io/eb-local/explanation/install-variables.html\n", .{r.root});
    try testing.expectEqualStrings(hook_said, hooked.stderr);
}

test "an install variable set as the module loads is reported and does not move the install" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.env.put("FAKE_SETS", "EESSI_USER_INSTALL=/home/alice/.local/eessi");
    const out = try r.launch(&.{});
    try ok(out);
    const default = try std.fs.path.join(r.arena.allocator(), &.{ r.root, "home/eessi" });
    try testing.expect(std.mem.startsWith(u8, envVar(out.stdout, "EASYBUILD_INSTALLPATH").?, default));
    const said = try std.fmt.allocPrint(r.arena.allocator(), "eb-local: loading EESSI-extend set EESSI_USER_INSTALL=/home/alice/.local/eessi; " ++
        "this install still goes under {s}, but a shell that loads EESSI-extend by hand keeps the change, and its next load installs elsewhere.\n" ++
        "  A site Lmod hook that sets an install variable acts only on the next load. See \"Where EESSI-extend installs\": https://stackhands.github.io/eb-local/explanation/install-variables.html\n", .{default});
    try testing.expectEqualStrings(said, out.stderr);
}

test "a site install with no site tree cannot be checked" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.env.put("EESSI_SITE_INSTALL", "1");
    try r.env.put("FAKE_NO_SITE_PATH", "1");
    const out = try r.launch(&.{});
    try testing.expectEqual(@as(u32, 2), out.term.code());
    try testing.expect(std.mem.startsWith(u8, out.stderr, "eb-local: EESSI_SITE_SOFTWARE_PATH is empty or not set, so where a site install goes cannot be checked; nothing was built.\n" ++
        "  The EESSI module that "));
    try testing.expect(std.mem.endsWith(u8, out.stderr, "/init/lmod/bash loads sets it: check that EESSI_CVMFS_REPO and EESSI_VERSION name the EESSI you mean. " ++
        "See \"Where EESSI-extend installs\": https://stackhands.github.io/eb-local/explanation/install-variables.html\n"));
}

test "the default user tree is $HOME/eessi as Lmod joins it" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const a = r.arena.allocator();
    const home = r.env.get("HOME").?;
    try r.env.put("FAKE_INSTALLPATH", try std.fmt.allocPrint(a, "{s}/eessi/versions/2026.06", .{home}));
    try r.env.put("HOME", try std.fmt.allocPrint(a, "{s}//", .{home}));
    try ok(try r.launch(&.{}));
}

test "a missing version is reported" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.env.put("EESSI_VERSION", "2025.06");
    const out = try r.launch(&.{});
    try testing.expectEqual(@as(u32, 2), out.term.code());
    const init = try initPath(r.arena.allocator(), &r.env);
    try testing.expect(std.mem.endsWith(u8, init, "/versions/2025.06/init/lmod/bash"));
    const said = try std.fmt.allocPrint(r.arena.allocator(), "eb-local: missing {s}, the EESSI init; eb was not run.\n" ++
        "  Set EESSI_CVMFS_REPO or EESSI_VERSION if EESSI is elsewhere.\n", .{init});
    try testing.expectEqualStrings(said, out.stderr);
}

test "the init path has the Zig launcher's defaults" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("EESSI_VERSION", "");
    const init = try initPath(testing.allocator, &env);
    defer testing.allocator.free(init);
    try testing.expectEqualStrings("/cvmfs/software.eessi.io/versions/2026.06/init/lmod/bash", init);

    try env.put("EESSI_CVMFS_REPO", "/cvmfs/software.eessi.io///");
    const trimmed = try initPath(testing.allocator, &env);
    defer testing.allocator.free(trimmed);
    try testing.expectEqualStrings("/cvmfs/software.eessi.io/versions/2026.06/init/lmod/bash", trimmed);
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const repo_with_slash = try std.fmt.allocPrint(r.arena.allocator(), "{s}/repo///", .{r.root});
    try r.env.put("EESSI_CVMFS_REPO", repo_with_slash);
    try r.env.put("EESSI_VERSION", "2025.06");
    const out = try r.launch(&.{});
    try testing.expectEqual(@as(u32, 2), out.term.code());
    const expected_init = try initPath(r.arena.allocator(), &r.env);
    const said = try std.fmt.allocPrint(r.arena.allocator(), "eb-local: missing {s}, the EESSI init; eb was not run.\n" ++
        "  Set EESSI_CVMFS_REPO or EESSI_VERSION if EESSI is elsewhere.\n", .{expected_init});
    try testing.expectEqualStrings(said, out.stderr);
}

test "the build directory is the caller's WORKING_DIR or one of the user's own" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.env.put("USER", "alice");
    const out = try r.launch(&.{});
    try ok(out);
    try testing.expect(envVar(out.stdout, "WORKING_DIR") == null);
    try testing.expectEqualStrings("/tmp/alice/easybuild", envVar(out.stdout, "EASYBUILD_PREFIX").?);

    try r.env.put("WORKING_DIR", "/local/alice");
    const chosen = try r.launch(&.{});
    try ok(chosen);
    try testing.expectEqualStrings("/local/alice", envVar(chosen.stdout, "WORKING_DIR").?);
    try testing.expectEqualStrings("/local/alice/easybuild", envVar(chosen.stdout, "EASYBUILD_PREFIX").?);
}

test "extend lookups of eb, rustc and eessi-arch-guard stay inside the fixture" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const a = r.arena.allocator();
    try r.write("host/rustc", "#!/bin/sh\nprintf '%s\\n' 'host: x86_64-unknown-linux-gnu'\n", 0o755);
    try r.write("host/eessi-arch-guard", "#!/bin/sh\nprintf 'export HOST_GUARD=1\\n'\n", 0o755);
    const host = try std.fs.path.join(a, &.{ r.root, "host" });
    const search = r.env.get("PATH").?;
    try testing.expect((try proc.which(a, "rustc", host)) != null);
    try testing.expect((try proc.which(a, "eessi-arch-guard", host)) != null);
    try testing.expect((try proc.which(a, "rustc", search)) == null);
    try testing.expect((try proc.which(a, "eessi-arch-guard", search)) == null);
    const eb = (try proc.which(a, "eb", search)) orelse return error.TestUnexpectedResult;
    const bin = try std.fs.path.join(a, &.{ r.root, "bin" });
    try testing.expect(underRoot(bin, eb));
    try testing.expect(!underRoot(host, eb));
    const out = try r.launch(&.{});
    try ok(out);
    try testing.expectEqualStrings("0077", firstLine(out.stdout));
    try testing.expect(envVar(out.stdout, "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER") == null);
    try testing.expect(envVar(out.stdout, "HOST_GUARD") == null);
}

test "eb includes the cargo linker file once" {
    const launcher_src = @embedFile("launcher.zig");
    try std.testing.expect(std.mem.indexOf(u8, launcher_src, "applyCargoLinker(a, e)") != null);
    try std.testing.expect(std.mem.endsWith(u8, cargo_linker, "fi"));
}

test "eb names the host CA bundle once, before eb runs" {
    const launcher_src = @embedFile("launcher.zig");
    try std.testing.expect(std.mem.indexOf(u8, launcher_src, "applyHostCa(e)") != null);
    try std.testing.expect(std.mem.endsWith(u8, host_ca_bundle, "fi"));
}

test "rustc is optional and a host wrapper does not reach eb" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.write("bin/rustc",
        \\#!/bin/sh
        \\printf '%s\n' 'rustc 1.0' 'host: x86_64-unknown-linux-gnu'
        \\
    , 0o755);
    const found = (try proc.which(r.arena.allocator(), "rustc", r.env.get("PATH").?)).?;
    try testing.expect(underRoot(r.root, found));
    try r.env.put("RUSTC_WRAPPER", "sccache");
    try r.env.put("CMAKE_C_COMPILER_LAUNCHER", "ccache");
    try r.env.put("CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS", "-C link-arg=-fuse-ld=mold");
    const out = try r.launch(&.{"--show-config"});
    try ok(out);
    try testing.expect(envVar(out.stdout, "RUSTC_WRAPPER") == null);
    try testing.expect(envVar(out.stdout, "CMAKE_C_COMPILER_LAUNCHER") == null);
    try testing.expect(envVar(out.stdout, "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS") == null);
    try testing.expectEqualStrings("gcc", envVar(out.stdout, "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER").?);
    try testing.expectEqualStrings("gcc", envVar(out.stdout, "LINKER").?);
}

test "without rustc the compat linker is still on PATH" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const eb = (try proc.which(r.arena.allocator(), "eb", r.env.get("PATH").?)).?;
    try testing.expect(underRoot(r.root, eb));
    const out = try r.launch(&.{});
    try ok(out);
    try testing.expect(envVar(out.stdout, "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER") == null);
    const path = envVar(out.stdout, "PATH").?;
    try testing.expect(std.mem.indexOf(u8, path, "/compat/linux/") != null);
}

test "a trailing or repeated slash in an install variable matches Lmod's normalized path" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    const a = r.arena.allocator();
    const mine = try std.fs.path.join(a, &.{ r.root, "home/mine" });
    try r.env.put("EESSI_USER_INSTALL", try std.fmt.allocPrint(a, "{s}/", .{mine}));
    try r.env.put("FAKE_INSTALLPATH", try std.fmt.allocPrint(a, "{s}/versions/2026.06/software/linux/x86_64/amd/zen4", .{mine}));
    try ok(try r.launch(&.{}));

    _ = r.env.swapRemove("EESSI_USER_INSTALL");
    const proj = try std.fs.path.join(a, &.{ r.root, "project" });
    try r.env.put("EESSI_PROJECT_INSTALL", try std.fmt.allocPrint(a, "{s}//", .{proj}));
    try r.env.put("FAKE_INSTALLPATH", try std.fmt.allocPrint(a, "{s}/versions/2026.06/software/linux/x86_64/amd/zen4/", .{proj}));
    try ok(try r.launch(&.{}));
}

test "a staged rebuild runs eb-staged-rebuild on the checked project tree instead of eb" {
    var r = try Run.init();
    defer r.deinit();
    try r.fake("2026.06", null);
    try r.write("bin/eb-staged-rebuild",
        \\#!/bin/sh
        \\printf 'staged:'
        \\printf ' %s' "$@"
        \\printf '\n'
        \\printf 'left:%s\n' "${EB_LOCAL_STAGED_REBUILD-unset}"
        \\
    , 0o755);
    const a = r.arena.allocator();
    const proj = try std.fs.path.join(a, &.{ r.root, "project" });
    try r.env.put("EESSI_PROJECT_INSTALL", proj);
    try r.env.put(staged_rebuild_var, "1");
    const out = try r.launch(&.{ "--verify", "--", "eOn-3.7.1.eb", "--robot" });
    try ok(out);
    const tree = try std.fmt.allocPrint(a, "{s}/versions/2026.06/software/linux/x86_64/amd/zen4", .{proj});
    const want = try std.fmt.allocPrint(a, "staged: run --software {s}/software --modules {s}/modules --verify -- eOn-3.7.1.eb --robot\n", .{ tree, tree });
    try testing.expect(std.mem.indexOf(u8, out.stdout, want) != null);
    try testing.expect(std.mem.indexOf(u8, out.stdout, "left:unset\n") != null);

    // Without the variable the same launcher runs eb.
    _ = r.env.swapRemove(staged_rebuild_var);
    const plain = try r.launch(&.{});
    try ok(plain);
    try testing.expect(std.mem.indexOf(u8, plain.stdout, "staged:") == null);
}
