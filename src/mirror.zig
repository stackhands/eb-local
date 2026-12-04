//! `eb-local mirror`: a partial copy of EESSI for a machine without CernVM-FS.
//!
//! `plan` runs where EESSI is mounted. For each CPU target it starts the
//! repository's own Lmod in its python mode, loads the EESSI module, then
//! the named modules, and lists, relative to the repository root, every
//! path they need: the root's `host_injections` link, the root's `defaults`
//! tree, through which the compatibility layer reaches the host's
//! `/etc/resolv.conf`, `/etc/passwd` and the like, the version's init
//! tree, the compatibility layer of the target's architecture without the
//! subtrees only Gentoo's package tools read (`var/db/repos`, `var/cache`,
//! `usr/share/doc`, `usr/share/gtk-doc`, `usr/share/info`, `usr/share/man`),
//! the target's Lmod configuration without its spider cache, `EESSI-extend`,
//! the module files Lmod loaded with the `.modulerc.lua`, `.modulerc`,
//! `.version` and `default` files beside them, and every `EBROOT*`
//! directory they set.
//!
//! `sync` copies the paths of a plan with rsync, or writes them to standard
//! output as a tar stream for hosts that cannot reach each other. The
//! compatibility layer holds a few root-only files, such as
//! `etc/ssl/private`, that no user can read on the real mount either; tar
//! warns and goes on, and rsync exits 23 after copying everything else.
//!
//! `exec` runs a command with a copy mounted read-only at the repository
//! path. EESSI's binaries name their loader and libraries by that absolute
//! path, so the copy cannot be used from anywhere else. The command runs
//! under the caller's own uid in a user and mount namespace whose root is a
//! tmpfs holding bind mounts of the host's top-level entries, so nothing on
//! the host changes and no privilege is needed.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const cli = common.cli;
const proc = common.proc;
const Allocator = std.mem.Allocator;

/// Refused before anything ran: usage, a malformed, absent or foreign target, a
/// missing repository, mirror or tool, or a repository path already present.
pub const status_refused: u8 = 2;
/// Lmod failed to load a module, a namespace step failed, or a file could
/// not be written.
pub const status_failed: u8 = 125;

pub const default_repo = "/cvmfs/software.eessi.io";
pub const default_version = "2026.06";

const usage =
    \\usage: eb-local mirror plan --target CPU [--target CPU ...] [--module NAME ...] [--output FILE]
    \\       eb-local mirror sync --plan FILE DEST
    \\       eb-local mirror exec --mirror DIR [--] COMMAND [ARGUMENT ...]
    \\
    \\EESSI_CVMFS_REPO and EESSI_VERSION choose the repository path and version
    \\(default /cvmfs/software.eessi.io and 2026.06). DEST of sync is a directory,
    \\an rsync destination such as host:/path, or - for a tar stream on stdout.
    \\
;

fn err(comptime fmt: []const u8, args: anytype) void {
    cli.err("eb-local: mirror: " ++ fmt ++ "\n", args);
}

fn oom() u8 {
    err("out of memory", .{});
    return status_failed;
}

/// Run `eb-local mirror ARGS` and return its exit status. `exec` and `sync`
/// replace or wrap this process; `plan` returns.
pub fn run(a: Allocator, env: *const std.process.Environ.Map, envp: proc.Envp, cwd: []const u8, args: []const []const u8) u8 {
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        cli.err("{s}", .{usage});
        return if (args.len == 0) status_refused else 0;
    }
    const repo = repository(env) orelse {
        err("EESSI_CVMFS_REPO must be an absolute path other than /", .{});
        return status_refused;
    };
    const version = nonEmpty(env.get("EESSI_VERSION")) orelse default_version;
    const action = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, action, "plan")) return cmdPlan(a, env, cwd, repo, version, rest);
    if (std.mem.eql(u8, action, "sync")) return cmdSync(a, env, envp, repo, rest);
    if (std.mem.eql(u8, action, "exec")) return cmdExec(a, env, envp, cwd, repo, rest);
    err("unknown action '{s}'; use plan, sync or exec", .{action});
    return status_refused;
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (s.len == 0) null else s;
}

/// `EESSI_CVMFS_REPO` without trailing slashes, or the public repository.
/// Null when it is relative, `/`, or has a `.` or `..` component.
pub fn repository(env: *const std.process.Environ.Map) ?[]const u8 {
    var path = nonEmpty(env.get("EESSI_CVMFS_REPO")) orelse default_repo;
    while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    if (path.len < 2 or path[0] != '/') return null;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    }
    return path;
}

// ---------------------------------------------------------------- options

/// The value of option `name` at `args[i]`, as `--name VALUE` or
/// `--name=VALUE`. Advances `i` past a separate value.
fn optionValue(args: []const []const u8, i: *usize, name: []const u8) ?[]const u8 {
    const x = args[i.*];
    if (std.mem.eql(u8, x, name)) {
        if (i.* + 1 >= args.len) return null;
        i.* += 1;
        return args[i.*];
    }
    if (x.len > name.len + 1 and std.mem.startsWith(u8, x, name) and x[name.len] == '=') return x[name.len + 1 ..];
    return null;
}

fn isOption(x: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, x, name) or (std.mem.startsWith(u8, x, name) and x.len > name.len and x[name.len] == '=');
}

// ---------------------------------------------------------------- plan

/// One statement of Lmod's python output: a variable set, or removed when
/// `value` is null.
pub const Change = struct {
    name: []const u8,
    value: ?[]const u8,
};

/// Read a string Lmod quoted at `text[pos.*]` with Lua's `%q`: `"` or `'`,
/// where a backslash followed by up to three decimal digits is that byte,
/// `\r`, `\n`, `\t` and `\0`-style letters are their control bytes, and a
/// backslash before any other byte, a newline included, makes it literal.
fn quoted(a: Allocator, text: []const u8, pos: *usize) Allocator.Error!?[]u8 {
    if (pos.* >= text.len) return null;
    const q = text[pos.*];
    if (q != '"' and q != '\'') return null;
    var out: std.ArrayList(u8) = .empty;
    var i = pos.* + 1;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch == '\\') {
            i += 1;
            if (i >= text.len) return null;
            if (std.ascii.isDigit(text[i])) {
                var v: u16 = 0;
                var n: usize = 0;
                while (n < 3 and i < text.len and std.ascii.isDigit(text[i])) : (n += 1) {
                    v = v * 10 + (text[i] - '0');
                    i += 1;
                }
                if (v > 255) return null;
                i -= 1;
                try out.append(a, @intCast(v));
            } else {
                try out.append(a, switch (text[i]) {
                    'a' => 0x07,
                    'b' => 0x08,
                    'f' => 0x0c,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'v' => 0x0b,
                    else => text[i],
                });
            }
        } else if (ch == q) {
            pos.* = i + 1;
            return try out.toOwnedSlice(a);
        } else {
            try out.append(a, ch);
        }
    }
    return null;
}

fn skipSpaces(text: []const u8, pos: *usize) void {
    while (pos.* < text.len and text[pos.*] == ' ') pos.* += 1;
}

fn expect(text: []const u8, pos: *usize, word: []const u8) bool {
    if (!std.mem.startsWith(u8, text[pos.*..], word)) return false;
    pos.* += word.len;
    return true;
}

/// The variable changes in `lmod python` output, in order. A statement it
/// cannot read is skipped up to the end of its line.
pub fn parseLmodPython(a: Allocator, text: []const u8) Allocator.Error![]Change {
    var out: std.ArrayList(Change) = .empty;
    var pos: usize = 0;
    while (pos < text.len) {
        const line_start = pos;
        const del = expect(text, &pos, "del os.environ[");
        const set = !del and expect(text, &pos, "os.environ[");
        parsed: {
            if (!del and !set) break :parsed;
            const name = (try quoted(a, text, &pos)) orelse break :parsed;
            if (!expect(text, &pos, "]")) break :parsed;
            if (del) {
                try out.append(a, .{ .name = name, .value = null });
            } else {
                skipSpaces(text, &pos);
                if (!expect(text, &pos, "=")) break :parsed;
                skipSpaces(text, &pos);
                const value = (try quoted(a, text, &pos)) orelse break :parsed;
                try out.append(a, .{ .name = name, .value = value });
            }
        }
        // Go on after the statement, or after the line it could not read.
        if (pos == line_start or (pos < text.len and text[pos] != '\n' and text[pos] != ';')) {
            pos = if (std.mem.indexOfScalarPos(u8, text, pos, '\n')) |nl| nl + 1 else text.len;
        } else {
            while (pos < text.len and (text[pos] == ';' or text[pos] == '\n')) pos += 1;
        }
    }
    return out.toOwnedSlice(a);
}

test "parseLmodPython reads sets, removals and Lua %q escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\import os
        \\os.environ["EBROOTGCC"] = "/cvmfs/r/versions/v/software/GCC/15.2.0";
        \\del os.environ["OLD"];
        \\os.environ['Q'] = 'say \'hi\'';
        \\os.environ["__LMOD_LAST_ERROR"] = "two\
        \\lines";
        \\garbage
        \\os.environ["LAST"] = "x";
        \\os.environ["CTL"] = "a\9b\0091\r\\";
        \\
    ;
    const got = try parseLmodPython(a, text);
    try std.testing.expectEqual(@as(usize, 6), got.len);
    try std.testing.expectEqualStrings("EBROOTGCC", got[0].name);
    try std.testing.expectEqualStrings("/cvmfs/r/versions/v/software/GCC/15.2.0", got[0].value.?);
    try std.testing.expectEqualStrings("OLD", got[1].name);
    try std.testing.expect(got[1].value == null);
    try std.testing.expectEqualStrings("say 'hi'", got[2].value.?);
    try std.testing.expectEqualStrings("two\nlines", got[3].value.?);
    try std.testing.expectEqualStrings("LAST", got[4].name);
    try std.testing.expectEqualStrings("a\tb\t1\r\\", got[5].value.?);
}

/// The architecture part of a target such as `x86_64/intel/icelake`.
fn targetArch(target: []const u8) ?[]const u8 {
    const slash = std.mem.indexOfScalar(u8, target, '/') orelse return null;
    if (slash == 0 or slash + 1 >= target.len) return null;
    if (std.mem.indexOf(u8, target, "..") != null) return null;
    return target[0..slash];
}

/// Run Lmod once with `env` and apply what it set to `env`.
fn lmodLoad(a: Allocator, lmod: []const u8, env: *common.env.Builder, modules: []const []const u8, target: []const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(a, &.{ lmod, "python", "load" }) catch return false;
    argv.appendSlice(a, modules) catch return false;
    const block = env.envp() catch {
        err("cannot pass the Lmod environment", .{});
        return false;
    };
    const r = proc.run(a, lmod, argv.items, block, .{ .stdout_limit = 16 << 20, .stderr_limit = 64 << 10, .timeout_ms = 600_000 }) catch |e| {
        err("{s}: cannot run {s}: {s}", .{ target, lmod, @errorName(e) });
        return false;
    };
    const changes = parseLmodPython(a, r.stdout) catch return false;
    var failed = r.term.code() != 0;
    for (changes) |c| {
        if (std.mem.eql(u8, c.name, "__LMOD_LAST_ERROR") and c.value != null) failed = true;
        if (c.value) |v| env.set(c.name, v) catch return false else env.unset(c.name);
    }
    if (failed) {
        err("{s}: Lmod could not load {s}:\n{s}", .{ target, std.mem.join(a, " ", modules) catch "", std.mem.trim(u8, r.stderr, "\n") });
        return false;
    }
    return true;
}

/// Append the repository-relative form of `path` to `out`, or warn that it
/// lies outside the repository.
fn addPath(a: Allocator, out: *std.ArrayList([]const u8), repo: []const u8, path: []const u8) Allocator.Error!void {
    if (path.len == 0) return;
    if (path.len > repo.len + 1 and std.mem.startsWith(u8, path, repo) and path[repo.len] == '/') {
        try out.append(a, try a.dupe(u8, path[repo.len + 1 ..]));
    } else {
        err("plan: {s} is outside {s} and is left out", .{ path, repo });
    }
}

/// Subtrees of the compatibility layer that only Gentoo's package tools
/// read: the ebuild repository, the package cache and the documentation.
/// The ebuild repository alone is about a hundred thousand small files.
pub const compat_left_out = [_][]const u8{
    "usr/share/doc",
    "usr/share/gtk-doc",
    "usr/share/info",
    "usr/share/man",
    "var/cache",
    "var/db/repos",
};

/// Append `rel`, a directory relative to the repository root, so that a
/// recursive copy of the entries takes all of it but the subtrees `left_out`
/// names relative to `rel`: a directory holding one of them is listed entry
/// by entry instead of whole.
fn addTreeExcept(a: Allocator, out: *std.ArrayList([]const u8), repo: []const u8, rel: []const u8, left_out: []const []const u8) bool {
    var holds = false;
    for (left_out) |x| {
        if (x.len > 0) holds = true;
    }
    if (!holds) {
        out.append(a, rel) catch return false;
        return true;
    }
    const dir = std.fmt.allocPrint(a, "{s}/{s}", .{ repo, rel }) catch return false;
    const fd = fsx.openDir(fsx.cwd, dir, false) catch {
        err("plan: cannot open {s}", .{dir});
        return false;
    };
    defer sys.close(fd);
    var it = fsx.DirIter.init(a, fd) catch return false;
    while (it.next() catch {
        err("plan: cannot read {s}", .{dir});
        return false;
    }) |e| {
        const child = std.fmt.allocPrint(a, "{s}/{s}", .{ rel, e.name }) catch return false;
        var skip = false;
        var below: std.ArrayList([]const u8) = .empty;
        for (left_out) |x| {
            if (std.mem.eql(u8, x, e.name)) skip = true;
            if (x.len > e.name.len and std.mem.startsWith(u8, x, e.name) and x[e.name.len] == '/')
                below.append(a, x[e.name.len + 1 ..]) catch return false;
        }
        if (skip) continue;
        if (below.items.len > 0) {
            if (!addTreeExcept(a, out, repo, child, below.items)) return false;
        } else {
            out.append(a, child) catch return false;
        }
    }
    return true;
}

/// The paths one target needs, relative to the repository root.
fn targetPaths(a: Allocator, env: *const std.process.Environ.Map, repo: []const u8, version: []const u8, target: []const u8, modules: []const []const u8, out: *std.ArrayList([]const u8)) bool {
    // cmdPlan checked the target's form, architecture and presence.
    const arch = targetArch(target).?;
    const software = std.fmt.allocPrint(a, "{s}/versions/{s}/software/linux/{s}", .{ repo, version, target }) catch return false;
    const all = std.fmt.allocPrint(a, "{s}/modules/all", .{software}) catch return false;
    const lmod = std.fmt.allocPrint(a, "{s}/versions/{s}/compat/linux/{s}/usr/share/Lmod/libexec/lmod", .{ repo, version, arch }) catch return false;

    // A clean environment, as EESSI's init sets it, so the caller's modules
    // and EESSI settings do not reach the plan.
    var b: common.env.Builder = .init(a);
    b.set("HOME", env.get("HOME") orelse "/") catch return false;
    b.set("PATH", "/usr/bin:/bin") catch return false;
    b.set("TERM", "dumb") catch return false;
    b.set("MODULEPATH", std.fmt.allocPrint(a, "{s}/init/modules", .{repo}) catch return false) catch return false;
    b.set("EESSI_CVMFS_REPO", repo) catch return false;
    b.set("EESSI_VERSION", version) catch return false;
    b.set("EESSI_SOFTWARE_SUBDIR_OVERRIDE", target) catch return false;
    b.set("LMOD_SYSTEM_DEFAULT_MODULES", std.fmt.allocPrint(a, "EESSI/{s}", .{version}) catch return false) catch return false;

    // The EESSI module puts the target's tree on MODULEPATH, which Lmod
    // reads once per run, so the named modules load in a second run.
    const eessi = std.fmt.allocPrint(a, "EESSI/{s}", .{version}) catch return false;
    if (!lmodLoad(a, lmod, &b, &.{eessi}, target)) return false;
    if (modules.len > 0 and !lmodLoad(a, lmod, &b, modules, target)) return false;

    const compat = std.fmt.allocPrint(a, "versions/{s}/compat/linux/{s}", .{ version, arch }) catch return false;
    if (!addTreeExcept(a, out, repo, compat, &compat_left_out)) return false;
    for (b.names.items) |name| {
        const value = b.get(name) orelse continue;
        if (std.mem.startsWith(u8, name, "EBROOT")) {
            addPath(a, out, repo, value) catch return false;
        } else if (std.mem.startsWith(u8, name, "_LMFILES_")) {
            var files = std.mem.splitScalar(u8, value, ':');
            while (files.next()) |f| {
                addPath(a, out, repo, f) catch return false;
                // The files that pick a default version, so a load without
                // one resolves as it does on the real mount.
                const dir = std.fs.path.dirname(f) orelse continue;
                for ([_][]const u8{ ".modulerc.lua", ".modulerc", ".version", "default" }) |meta| {
                    const m = std.fmt.allocPrint(a, "{s}/{s}", .{ dir, meta }) catch return false;
                    if (fsx.statAt(fsx.cwd, m, false)) |_| addPath(a, out, repo, m) catch return false else |_| {}
                }
            }
        }
    }
    // Lmod's configuration for the target, without the spider cache: the
    // cache names every module of the full tree, most of them absent here.
    const dot_lmod = std.fmt.allocPrint(a, "{s}/.lmod", .{software}) catch return false;
    if (fsx.openDir(fsx.cwd, dot_lmod, false)) |fd| {
        defer sys.close(fd);
        var it = fsx.DirIter.init(a, fd) catch return false;
        while (it.next() catch null) |e| {
            if (std.mem.eql(u8, e.name, "cache")) continue;
            addPath(a, out, repo, std.fmt.allocPrint(a, "{s}/{s}", .{ dot_lmod, e.name }) catch return false) catch return false;
        }
    } else |_| {}
    // eb-local loads EESSI-extend to install on top of the mirror.
    const extend = std.fmt.allocPrint(a, "{s}/EESSI-extend", .{all}) catch return false;
    if (isDir(extend)) addPath(a, out, repo, extend) catch return false;
    return true;
}

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// Sort `paths` and drop repeats and every path under another listed one,
/// which a recursive copy of that one already takes.
pub fn reducePaths(a: Allocator, paths: []const []const u8) Allocator.Error![]const []const u8 {
    const sorted = try a.dupe([]const u8, paths);
    std.mem.sort([]const u8, sorted, {}, lessStr);
    var out: std.ArrayList([]const u8) = .empty;
    for (sorted) |p| {
        if (out.items.len > 0) {
            const last = out.items[out.items.len - 1];
            if (std.mem.eql(u8, p, last)) continue;
            if (p.len > last.len and std.mem.startsWith(u8, p, last) and p[last.len] == '/') continue;
        }
        try out.append(a, p);
    }
    return out.toOwnedSlice(a);
}

test "reducePaths keeps one entry per subtree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try reducePaths(arena.allocator(), &.{ "v/init/a", "v/init", "v/sw/GCC", "v/init", "v/sw/GCCcore", "v/sw/GCC/x" });
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("v/init", got[0]);
    try std.testing.expectEqualStrings("v/sw/GCC", got[1]);
    try std.testing.expectEqualStrings("v/sw/GCCcore", got[2]);
}

fn cmdPlan(a: Allocator, env: *const std.process.Environ.Map, cwd: []const u8, repo: []const u8, version: []const u8, args: []const []const u8) u8 {
    var targets: std.ArrayList([]const u8) = .empty;
    var modules: std.ArrayList([]const u8) = .empty;
    var output: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (optionValue(args, &i, "--target")) |v| {
            targets.append(a, v) catch return oom();
        } else if (optionValue(args, &i, "--module")) |v| {
            modules.append(a, v) catch return oom();
        } else if (optionValue(args, &i, "--output")) |v| {
            output = v;
        } else if (isOption(x, "--target") or isOption(x, "--module") or isOption(x, "--output")) {
            err("plan: {s} needs a value", .{x});
            return status_refused;
        } else {
            err("plan: unknown argument '{s}'", .{x});
            return status_refused;
        }
    }
    if (targets.items.len == 0) {
        err("plan: name at least one --target, such as x86_64/intel/icelake", .{});
        return status_refused;
    }
    const init_dir = std.fmt.allocPrint(a, "{s}/versions/{s}/init", .{ repo, version }) catch return oom();
    if (!isDir(init_dir)) {
        err("plan: {s} is missing; run plan where EESSI {s} is mounted", .{ init_dir, version });
        return status_refused;
    }
    for (targets.items) |t| {
        const arch = targetArch(t) orelse {
            err("plan: a target is a path such as x86_64/intel/icelake, not '{s}'", .{t});
            return status_refused;
        };
        if (!std.mem.eql(u8, arch, @tagName(builtin.cpu.arch))) {
            err("plan: {s} needs a {s} host to run its Lmod; this one is {s}", .{ t, arch, @tagName(builtin.cpu.arch) });
            return status_refused;
        }
        const all = std.fmt.allocPrint(a, "{s}/versions/{s}/software/linux/{s}/modules/all", .{ repo, version, t }) catch return oom();
        if (!isDir(all)) {
            err("plan: EESSI {s} has no target {s}", .{ version, t });
            return status_refused;
        }
    }
    var paths: std.ArrayList([]const u8) = .empty;
    const link = std.fmt.allocPrint(a, "{s}/host_injections", .{repo}) catch return oom();
    if (fsx.statAt(fsx.cwd, link, false)) |st| {
        if (st.isLink()) paths.append(a, "host_injections") catch return oom();
    } else |_| {}
    // The compatibility layer's etc/resolv.conf, nsswitch.conf, hosts and
    // passwd are links into defaults/compat, whose links name the host's own
    // files; without it a program on the copy cannot resolve a host name.
    const defaults = std.fmt.allocPrint(a, "{s}/defaults", .{repo}) catch return oom();
    if (isDir(defaults)) paths.append(a, "defaults") catch return oom();
    paths.append(a, std.fmt.allocPrint(a, "versions/{s}/init", .{version}) catch return oom()) catch return oom();
    for (targets.items) |t| {
        if (!targetPaths(a, env, repo, version, t, modules.items, &paths)) return status_failed;
    }
    const reduced = reducePaths(a, paths.items) catch return oom();
    var text: std.ArrayList(u8) = .empty;
    for (reduced) |p| text.print(a, "{s}\n", .{p}) catch return oom();
    if (output) |o| {
        const abs = if (o.len > 0 and o[0] == '/') o else std.fmt.allocPrint(a, "{s}/{s}", .{ cwd, o }) catch return oom();
        const dir = std.fs.path.dirname(abs) orelse "/";
        const dfd = fsx.openDir(fsx.cwd, dir, true) catch |e| {
            err("plan: cannot open {s}: {s}", .{ dir, sys.describe(e) });
            return status_failed;
        };
        defer sys.close(dfd);
        common.atomic.atomicWriteAt(a, dfd, std.fs.path.basename(abs), text.items, 0o644) catch |e| {
            err("plan: cannot write {s}: {s}", .{ abs, @errorName(e) });
            return status_failed;
        };
    } else {
        sys.writeAll(1, text.items) catch return status_failed;
    }
    cli.err("eb-local: mirror plan: {d} paths for {d} target(s) of EESSI {s}\n", .{ reduced.len, targets.items.len, version });
    return 0;
}

// ---------------------------------------------------------------- sync

/// True for a line a plan may hold: relative, without `.` or `..`
/// components or empty ones, so a copy stays inside the repository.
pub fn safePlanPath(p: []const u8) bool {
    if (p.len == 0 or p[0] == '/') return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return std.mem.indexOfAny(u8, p, "\n\x00") == null;
}

test "safePlanPath refuses absolute, dotted and empty components" {
    try std.testing.expect(safePlanPath("versions/2026.06/init"));
    try std.testing.expect(safePlanPath("host_injections"));
    try std.testing.expect(!safePlanPath("/etc"));
    try std.testing.expect(!safePlanPath("versions/../../etc"));
    try std.testing.expect(!safePlanPath("versions//init"));
    try std.testing.expect(!safePlanPath(""));
}

fn cmdSync(a: Allocator, env: *const std.process.Environ.Map, envp: proc.Envp, repo: []const u8, args: []const []const u8) u8 {
    var plan_file: ?[]const u8 = null;
    var dest: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (optionValue(args, &i, "--plan")) |v| {
            plan_file = v;
        } else if (isOption(x, "--plan")) {
            err("sync: --plan needs a file", .{});
            return status_refused;
        } else if (x.len > 1 and x[0] == '-') {
            err("sync: unknown option '{s}'", .{x});
            return status_refused;
        } else if (dest != null) {
            err("sync: name one destination", .{});
            return status_refused;
        } else {
            dest = x;
        }
    }
    const pf = plan_file orelse {
        err("sync: --plan names the file mirror plan wrote", .{});
        return status_refused;
    };
    const d = dest orelse {
        err("sync: name a destination directory, an rsync destination, or - for a tar stream", .{});
        return status_refused;
    };
    const opened = fsx.openRegular(fsx.cwd, pf, true) catch |e| {
        err("sync: cannot open {s}: {s}", .{ pf, sys.describe(e) });
        return status_refused;
    };
    defer sys.close(opened.fd);
    const text = fsx.readAll(a, opened.fd, 16 << 20) catch {
        err("sync: cannot read {s}", .{pf});
        return status_refused;
    };
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (!safePlanPath(line)) {
            err("sync: {s} lists '{s}', which is not a path inside the repository", .{ pf, line });
            return status_refused;
        }
        count += 1;
    }
    if (count == 0) {
        err("sync: {s} lists no paths", .{pf});
        return status_refused;
    }
    const path_env = env.get("PATH") orelse "/usr/bin:/bin";
    const files_from = std.fmt.allocPrint(a, "--files-from={s}", .{pf}) catch return oom();
    const src = std.fmt.allocPrint(a, "{s}/", .{repo}) catch return oom();
    const argv: []const []const u8 = if (std.mem.eql(u8, d, "-"))
        &.{ "tar", "-C", repo, "--numeric-owner", "--ignore-failed-read", "-cf", "-", "-T", pf }
    else
        &.{ "rsync", "-aHr", "--numeric-ids", files_from, src, std.fmt.allocPrint(a, "{s}/", .{d}) catch return oom() };
    const exe = (proc.resolveExecutable(a, argv[0], path_env) catch return oom()) orelse {
        err("sync: {s} is not on PATH", .{argv[0]});
        return status_refused;
    };
    return execOrStatus(a, exe, argv, envp);
}

/// Replace this process with `exe`; the status when that fails.
fn execOrStatus(a: Allocator, exe: []const u8, argv: []const []const u8, envp: proc.Envp) u8 {
    const zargv = a.allocSentinel(?[*:0]const u8, argv.len, null) catch return oom();
    for (argv, 0..) |x, n| zargv[n] = (a.dupeSentinel(u8, x, 0) catch return oom()).ptr;
    const zexe = a.dupeSentinel(u8, exe, 0) catch return oom();
    const rc = linux.execve(zexe.ptr, zargv.ptr, envp);
    err("cannot run {s}: {s}", .{ exe, sys.describeErrno(linux.errno(rc)) });
    return 127;
}

// ---------------------------------------------------------------- exec

const statfs_word = @Int(.signed, @bitSizeOf(usize));
const statfs_uword = @Int(.unsigned, @bitSizeOf(usize));

/// Native `statfs` layout. Each word is the target word.
const KernelStatfs = extern struct {
    f_type: statfs_word,
    f_bsize: statfs_word,
    f_blocks: statfs_uword,
    f_bfree: statfs_uword,
    f_bavail: statfs_uword,
    f_files: statfs_uword,
    f_ffree: statfs_uword,
    f_fsid: [2]i32,
    f_namelen: statfs_word,
    f_frsize: statfs_word,
    f_flags: statfs_word,
    f_spare: [4]statfs_word,
};

/// `ST_*` flag of statfs and the `MS_*` flag a remount must repeat, since a
/// user namespace may not clear a flag the mount was locked with.
const locked_flags = [_][2]u32{
    .{ 2, linux.MS.NOSUID },
    .{ 4, linux.MS.NODEV },
    .{ 8, linux.MS.NOEXEC },
    .{ 1024, linux.MS.NOATIME },
    .{ 2048, linux.MS.NODIRATIME },
    .{ 4096, linux.MS.RELATIME },
};

/// Make the bind mount at `z` read-only, keeping its locked flags.
fn remountReadonly(point: [*:0]const u8) linux.E {
    var st: KernelStatfs = std.mem.zeroes(KernelStatfs);
    const src = linux.syscall2(.statfs, @intFromPtr(point), @intFromPtr(&st));
    if (linux.errno(src) != .SUCCESS) return linux.errno(src);
    var flags: u32 = linux.MS.BIND | linux.MS.REMOUNT | linux.MS.RDONLY;
    const have: u64 = @bitCast(@as(i64, st.f_flags));
    for (locked_flags) |pair| if (have & pair[0] != 0) {
        flags |= pair[1];
    };
    return linux.errno(linux.mount(null, point, null, flags, 0));
}

fn isDir(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.isDir();
}

fn writeText(path: [*:0]const u8, text: []const u8) linux.E {
    const fd = sys.openat(fsx.cwd, std.mem.span(path), .{ .ACCMODE = .WRONLY }, 0) catch |e|
        return if (e == error.AccessDenied) .ACCES else .IO;
    defer sys.close(fd);
    sys.writeAll(fd, text) catch return .PERM;
    return .SUCCESS;
}

/// A namespace step that failed, and the errno it failed with.
const Failure = struct {
    step: []const u8,
    path: []const u8 = "",
    errno: linux.E,
};

fn fail(step: []const u8, path: []const u8, e: linux.E) Failure {
    return .{ .step = step, .path = path, .errno = e };
}

fn cstr(a: Allocator, s: []const u8) [*:0]const u8 {
    return (a.dupeSentinel(u8, s, 0) catch @panic("out of memory")).ptr;
}

/// Mirror every entry of host directory `host` into `new`, which is on the
/// tmpfs: a directory or file by a recursive bind of the host's, a link by
/// a link with the same target. The entry named `skip` is left out.
fn populate(a: Allocator, host: []const u8, new: []const u8, skip: []const u8) ?Failure {
    const fd = fsx.openDir(fsx.cwd, host, false) catch return fail("open", host, .ACCES);
    defer sys.close(fd);
    var it = fsx.DirIter.init(a, fd) catch return fail("read", host, .NOMEM);
    while (it.next() catch return fail("read", host, .IO)) |e| {
        if (std.mem.eql(u8, e.name, skip)) continue;
        const src = std.fmt.allocPrint(a, "{s}/{s}", .{ if (std.mem.eql(u8, host, "/")) "" else host, e.name }) catch return fail("path", host, .NOMEM);
        const dst = std.fmt.allocPrint(a, "{s}/{s}", .{ new, e.name }) catch return fail("path", new, .NOMEM);
        const kind = fsx.entryType(fd, e) catch continue;
        if (kind == fsx.DT.LNK) {
            var buf: [sys.path_max]u8 = undefined;
            const n = linux.readlinkat(fd, cstr(a, e.name), &buf, buf.len);
            if (linux.errno(n) != .SUCCESS) return fail("readlink", src, linux.errno(n));
            const target = buf[0..n];
            const rc = linux.symlinkat(cstr(a, target), linux.AT.FDCWD, cstr(a, dst));
            if (linux.errno(rc) != .SUCCESS) return fail("symlink", dst, linux.errno(rc));
            continue;
        }
        if (kind == fsx.DT.DIR) {
            const rc = linux.mkdirat(linux.AT.FDCWD, cstr(a, dst), 0o755);
            if (linux.errno(rc) != .SUCCESS) return fail("mkdir", dst, linux.errno(rc));
        } else {
            const made = sys.openat(fsx.cwd, dst, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644) catch return fail("create", dst, .IO);
            sys.close(made);
        }
        const rc = linux.mount(cstr(a, src), cstr(a, dst), null, linux.MS.BIND | linux.MS.REC, 0);
        // A host entry this user may not bind, such as a root-only mount,
        // stays an empty placeholder.
        if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .ACCES and linux.errno(rc) != .PERM)
            return fail("bind", src, linux.errno(rc));
    }
    return null;
}

/// Build the new root at `root`: the host's tree, with `mirror` bound
/// read-only at `repo`. Every directory on the way to `repo` that the host
/// has is rebuilt on the tmpfs from the host's entries, so the mirror can be
/// placed without writing to the host.
fn buildRoot(a: Allocator, root: []const u8, repo: []const u8, mirror: []const u8) ?Failure {
    var host: []const u8 = "/";
    var new: []const u8 = root;
    var parts = std.mem.splitScalar(u8, repo[1..], '/');
    var from_host = true;
    while (parts.next()) |part| {
        if (from_host) {
            if (populate(a, host, new, part)) |f| return f;
        }
        host = std.fmt.allocPrint(a, "{s}/{s}", .{ if (std.mem.eql(u8, host, "/")) "" else host, part }) catch return fail("path", host, .NOMEM);
        new = std.fmt.allocPrint(a, "{s}/{s}", .{ new, part }) catch return fail("path", new, .NOMEM);
        const rc = linux.mkdirat(linux.AT.FDCWD, cstr(a, new), 0o755);
        if (linux.errno(rc) != .SUCCESS) return fail("mkdir", new, linux.errno(rc));
        from_host = from_host and isDir(host);
    }
    const target = cstr(a, new);
    const rc = linux.mount(cstr(a, mirror), target, null, linux.MS.BIND | linux.MS.REC, 0);
    if (linux.errno(rc) != .SUCCESS) return fail("bind", mirror, linux.errno(rc));
    const ro = remountReadonly(target);
    if (ro != .SUCCESS) return fail("read-only remount", new, ro);
    return null;
}

/// Enter a user and mount namespace that maps the caller's uid and gid to
/// themselves.
fn enterNamespace(a: Allocator) ?Failure {
    const uid = linux.getuid();
    const gid = linux.getgid();
    const rc = linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS);
    if (linux.errno(rc) != .SUCCESS) return fail("unshare", "", linux.errno(rc));
    var e = writeText("/proc/self/setgroups", "deny");
    if (e != .SUCCESS) return fail("write", "/proc/self/setgroups", e);
    e = writeText("/proc/self/uid_map", std.fmt.allocPrint(a, "{d} {d} 1\n", .{ uid, uid }) catch return fail("map", "", .NOMEM));
    if (e != .SUCCESS) return fail("write", "/proc/self/uid_map", e);
    e = writeText("/proc/self/gid_map", std.fmt.allocPrint(a, "{d} {d} 1\n", .{ gid, gid }) catch return fail("map", "", .NOMEM));
    if (e != .SUCCESS) return fail("write", "/proc/self/gid_map", e);
    const priv = linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0);
    if (linux.errno(priv) != .SUCCESS) return fail("make / private", "/", linux.errno(priv));
    return null;
}

fn report(f: Failure) u8 {
    err("exec: {s}{s}{s}: {s}", .{ f.step, if (f.path.len > 0) " " else "", f.path, sys.describeErrno(f.errno) });
    if (std.mem.eql(u8, f.step, "unshare") or std.mem.startsWith(u8, f.path, "/proc/self/"))
        err("exec: this kernel or site does not let an unprivileged user create a user namespace", .{});
    return status_failed;
}

/// The command `exec` waits for, so a signal to the parent reaches it.
var child_pid: std.atomic.Value(i32) = .init(0);

fn passOn(sig: linux.SIG) callconv(.c) void {
    const pid = child_pid.load(.acquire);
    if (pid > 0) _ = linux.kill(pid, sig);
}

fn cmdExec(a: Allocator, env: *const std.process.Environ.Map, envp: proc.Envp, cwd: []const u8, repo: []const u8, args: []const []const u8) u8 {
    var mirror_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (std.mem.eql(u8, x, "--")) {
            i += 1;
            break;
        }
        if (optionValue(args, &i, "--mirror")) |v| {
            mirror_arg = v;
        } else if (isOption(x, "--mirror")) {
            err("exec: --mirror needs a directory", .{});
            return status_refused;
        } else if (x.len > 0 and x[0] == '-') {
            err("exec: unknown option '{s}'", .{x});
            return status_refused;
        } else break;
    }
    const command = args[i..];
    if (command.len == 0) {
        err("exec: name a command to run", .{});
        return status_refused;
    }
    const m = mirror_arg orelse {
        err("exec: --mirror names the directory sync filled", .{});
        return status_refused;
    };
    var mbuf: [sys.path_max]u8 = undefined;
    const mirror = a.dupe(u8, fsx.realpath(fsx.cwd, m, &mbuf) catch {
        err("exec: {s} does not exist", .{m});
        return status_refused;
    }) catch return oom();
    const versions = std.fmt.allocPrint(a, "{s}/versions", .{mirror}) catch return oom();
    if (!isDir(versions)) {
        err("exec: {s} holds no versions directory; fill it with eb-local mirror sync", .{mirror});
        return status_refused;
    }
    if (isDir(repo)) {
        err("exec: {s} is already present on this host; run the command without a mirror", .{repo});
        return status_refused;
    }
    const path_env = env.get("PATH") orelse "/usr/bin:/bin";
    const exe = (proc.resolveExecutable(a, command[0], path_env) catch return oom()) orelse {
        err("exec: {s} is not on PATH", .{command[0]});
        return 127;
    };
    const tmp_parent = nonEmpty(env.get("TMPDIR")) orelse "/tmp";
    const root = fsx.mkdtemp(a, tmp_parent, "eb-local-mirror.") catch |e| {
        err("exec: cannot create a directory under {s}: {s}", .{ tmp_parent, @errorName(e) });
        return status_failed;
    };
    const root_z = cstr(a, root);
    defer _ = linux.rmdir(root_z);

    if (enterNamespace(a)) |f| return report(f);
    const tm = linux.mount("tmpfs", root_z, "tmpfs", linux.MS.NOSUID | linux.MS.NODEV, @intFromPtr("mode=0755"));
    if (linux.errno(tm) != .SUCCESS) return report(fail("mount tmpfs", root, linux.errno(tm)));
    defer _ = linux.umount2(root_z, linux.MNT.DETACH);
    // The staging directory sits under the host's /tmp, which the new root
    // binds whole; an unbindable tmpfs is left out of that bind, so the
    // command sees no second, writable view of its own root.
    const ub = linux.mount(null, root_z, null, linux.MS.UNBINDABLE, 0);
    if (linux.errno(ub) != .SUCCESS) return report(fail("make unbindable", root, linux.errno(ub)));
    if (buildRoot(a, root, repo, mirror)) |f| return report(f);

    const zargv = a.allocSentinel(?[*:0]const u8, command.len, null) catch return oom();
    for (command, 0..) |x, n| zargv[n] = cstr(a, x);
    const exe_z = cstr(a, exe);
    const cwd_z = cstr(a, cwd);

    // The parent waits and then removes the tmpfs and its mount point. A
    // terminal's interrupt goes to the command, as with system(); a TERM or
    // HUP sent to the parent alone, as a batch system sends at a time limit,
    // is passed to the command, so the parent still outlives it and cleans up.
    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    const pass: linux.Sigaction = .{ .handler = .{ .handler = passOn }, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART };
    const parent = linux.getpid();
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return report(fail("fork", "", linux.errno(rc)));
    if (rc == 0) {
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
        // A parent that died before the line above leaves no one to clean up.
        if (linux.getppid() != parent) linux.exit_group(status_failed);
        if (linux.errno(linux.chroot(root_z)) != .SUCCESS) linux.exit_group(status_failed);
        if (linux.errno(linux.chdir(cwd_z)) != .SUCCESS) _ = linux.chdir("/");
        const e = linux.execve(exe_z, zargv.ptr, envp);
        err("exec: cannot run {s}: {s}", .{ exe, sys.describeErrno(linux.errno(e)) });
        linux.exit_group(127);
    }
    child_pid.store(@intCast(rc), .release);
    defer child_pid.store(0, .release);
    var old: [4]linux.Sigaction = undefined;
    _ = linux.sigaction(.INT, &ign, &old[0]);
    _ = linux.sigaction(.QUIT, &ign, &old[1]);
    _ = linux.sigaction(.TERM, &pass, &old[2]);
    _ = linux.sigaction(.HUP, &pass, &old[3]);
    defer _ = linux.sigaction(.INT, &old[0], null);
    defer _ = linux.sigaction(.QUIT, &old[1], null);
    defer _ = linux.sigaction(.TERM, &old[2], null);
    defer _ = linux.sigaction(.HUP, &old[3], null);
    var raw: i32 = 0;
    while (true) {
        const w = linux.errno(linux.wait4(@intCast(rc), &raw, 0, null));
        if (w == .SUCCESS) break;
        if (w != .INTR) return report(fail("wait", "", w));
    }
    const st: u32 = @bitCast(raw);
    if (linux.W.IFEXITED(st)) return linux.W.EXITSTATUS(st);
    if (linux.W.IFSIGNALED(st)) return @truncate(128 + @as(u32, @intCast(@backingInt(linux.W.TERMSIG(st)))));
    return status_failed;
}
