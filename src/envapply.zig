//! Environment changes of env --json, dev --json and dev --lock, applied in Zig.
//! The caller-shell lines stay the text `main.zig` emits.
//! Lmod runs through zig_common.lmod.
//! External programs are spawned with argv.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const cli = common.cli;
const launcher = @import("launcher.zig");
const staticlink = @import("staticlink.zig");
const config = @import("config.zig");
const rpath = @import("rpath.zig");
const forward_map = @import("forward_map.zig");
const storage = @import("storage.zig");
const testscratch = @import("testscratch.zig");
const foreign = @import("foreign.zig");
const envundo = @import("envundo.zig");
const Allocator = std.mem.Allocator;
const Env = launcher.Env;

/// The environment change `apply` builds: plain env, dev, or a locked dev.
pub const Kind = enum { env, dev, locked };

/// One name and the value exported with it.
pub const Pair = struct {
    name: []const u8,
    value: []const u8,
};

/// The inputs of one env or dev environment change.
pub const Plan = struct {
    kind: Kind,
    strict: bool,
    pure: bool,
    load_extend: bool,
    stack_module: []const u8,
    extend_module: []const u8,
    install_var: []const u8,
    prefix: []const u8,
    prefix_exists: bool,
    install_names: []const []const u8,
    eessi: []const Pair,
    site_toolchains: []const u8 = "",
    hook_audit: ?[]const u8 = null,
    hook_map: []const u8 = "",
    saved_base: ?[]const u8 = null,
    replace_unload: []const []const u8 = &.{},
    mods: []const []const u8 = &.{},
    dev_buildenv: []const u8 = "",
    buildenv_chosen: bool = false,
    buildenv_for: []const []const u8 = &.{},
    buildenv_refused: []const bool = &.{},
    mode: staticlink.Mode = .off,
    musl_zig: []const u8 = "",
    replace: bool = false,
    lock_cpu: []const u8 = "",
    lock_version: []const u8 = "",
    lock_extend: ?[]const u8 = null,
    lock_mods: []const []const u8 = &.{},
    lock_buildenv: bool = false,
    self_exe: []const u8 = "eb-local",
    /// `build.clear_foreign_prefixes`: drop foreign entries from the dev shell.
    clear_foreign: bool = false,
    approved_prefixes: []const []const u8 = &.{},
};

const Local = struct {
    name: []const u8,
    value: ?[]const u8,
};

const S = struct {
    a: Allocator,
    e: Env,
    locals: std.ArrayList(Local) = .empty,
    lmod: ?[]const u8 = null,
    status: u8 = 0,
    failed: bool = false,
    self_exe: []const u8,

    fn localIndex(s: *S, name: []const u8) ?usize {
        for (s.locals.items, 0..) |l, i| if (std.mem.eql(u8, l.name, name)) return i;
        return null;
    }

    fn get(s: *S, name: []const u8) ?[]const u8 {
        if (s.localIndex(name)) |i| return s.locals.items[i].value;
        return s.e.get(name);
    }

    fn nonempty(s: *S, name: []const u8) ?[]const u8 {
        const v = s.get(name) orelse return null;
        return if (v.len == 0) null else v;
    }

    /// An exported name is updated in place.
    /// A name that is not exported stays local.
    fn assign(s: *S, name: []const u8, value: []const u8) void {
        if (s.localIndex(name)) |i| {
            s.locals.items[i].value = s.a.dupe(u8, value) catch std.process.exit(1);
            return;
        }
        if (s.e.get(name) != null) {
            s.e.set(name, value);
            return;
        }
        s.locals.append(s.a, .{ .name = s.a.dupe(u8, name) catch std.process.exit(1), .value = s.a.dupe(u8, value) catch std.process.exit(1) }) catch std.process.exit(1);
    }

    fn exportVar(s: *S, name: []const u8, value: []const u8) void {
        if (s.localIndex(name)) |i| {
            _ = s.locals.orderedRemove(i);
        }
        s.e.set(name, value);
    }

    fn unsetVar(s: *S, name: []const u8) void {
        if (s.localIndex(name)) |i| {
            s.locals.items[i].value = null;
            return;
        }
        s.e.unset(name);
    }

    fn declareLocal(s: *S, name: []const u8) void {
        if (s.localIndex(name) != null) return;
        s.locals.append(s.a, .{ .name = s.a.dupe(u8, name) catch std.process.exit(1), .value = null }) catch std.process.exit(1);
    }

    fn setLocal(s: *S, name: []const u8, value: []const u8) void {
        s.declareLocal(name);
        s.assign(name, value);
    }

    fn envp(s: *S) proc.Envp {
        return s.e.envp();
    }

    fn which(s: *S, name: []const u8) ?[]u8 {
        const path = s.get("PATH") orelse "/usr/bin:/bin";
        if (std.mem.indexOfScalar(u8, name, '/') != null) {
            return proc.resolveExecutable(s.a, name, null) catch null;
        }
        return proc.which(s.a, name, path) catch null;
    }

    fn fail(s: *S, code: u8) void {
        s.status = code;
        s.failed = true;
    }

    fn note(s: *S, code: u8) void {
        s.status = code;
    }
};

fn fmt(a: Allocator, comptime f: []const u8, args: anytype) []u8 {
    return std.fmt.allocPrint(a, f, args) catch std.process.exit(1);
}

fn say(comptime f: []const u8, args: anytype) void {
    cli.err("eb-local: " ++ f, args);
}

fn trimNl(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and (text[end - 1] == '\n' or text[end - 1] == '\r')) end -= 1;
    return text[0..end];
}

fn statusOf(code: u32) u8 {
    return @intCast(@min(code, 255));
}

fn moduleOp(s: *S, op: []const u8, args: []const []const u8, quiet: bool) u8 {
    const lmod = s.lmod orelse {
        s.note(127);
        return 127;
    };
    const res = launcher.lmodOp(s.a, s.e, lmod, op, args) orelse {
        s.note(1);
        return 1;
    };
    defer res.deinit(s.a);
    if (!quiet and res.stderr.len > 0) cli.put(2, res.stderr);
    const code: u8 = if (res.failed) (if (res.term.code() == 0) 1 else statusOf(res.term.code())) else 0;
    s.note(code);
    return code;
}

fn strictGate(s: *S) bool {
    const repo = s.nonempty("EESSI_CVMFS_REPO") orelse "/cvmfs/software.eessi.io";
    const ver = s.nonempty("EESSI_VERSION") orelse "2026.06";
    const init = fmt(s.a, "{s}/versions/{s}/init/lmod/bash", .{ repo, ver });
    const st = fsx.statAt(fsx.cwd, init, true) catch {
        say("missing {s}; mount EESSI with CVMFS, use the EESSI container, or set EESSI_CVMFS_REPO and EESSI_VERSION.\n", .{init});
        s.fail(2);
        return false;
    };
    if (!st.isReg() or !launcher.isReadable(init)) {
        say("cannot read {s}; mount EESSI with CVMFS, use the EESSI container, or set EESSI_CVMFS_REPO and EESSI_VERSION.\n", .{init});
        s.fail(2);
        return false;
    }
    return true;
}

fn attachLmod(s: *S) bool {
    if (launcher.moduleAlreadyDefined(s.a, s.e)) {
        if (s.nonempty("LMOD_CMD")) |cmd| {
            if (proc.resolveExecutable(s.a, cmd, s.get("PATH") orelse "/usr/bin:/bin") catch null) |resolved| {
                s.lmod = resolved;
                if (build_options.test_ops or @import("builtin").is_test) {
                    if (launcher.envLmod(s.a, s.e)) |found| s.lmod = found;
                }
                return true;
            }
        }
        s.lmod = launcher.envLmod(s.a, s.e);
    } else {
        s.lmod = launcher.envLmod(s.a, s.e);
    }
    if (s.lmod == null) {
        say("no module command found; the lines change nothing\n", .{});
        s.fail(1);
        return false;
    }
    return true;
}

fn unquote(s: *S, word: []const u8) []const u8 {
    const a = s.a;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < word.len) {
        const ch = word[i];
        if (ch == '$' and i + 1 < word.len and word[i + 1] == '\'') {
            i += 2;
            while (i < word.len and word[i] != '\'') {
                if (word[i] == '\\' and i + 1 < word.len) {
                    const n = word[i + 1];
                    const mapped: u8 = switch (n) {
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        else => n,
                    };
                    out.append(a, mapped) catch std.process.exit(1);
                    i += 2;
                    continue;
                }
                out.append(a, word[i]) catch std.process.exit(1);
                i += 1;
            }
            if (i < word.len) i += 1;
            continue;
        }
        if (ch == '\'') {
            i += 1;
            while (i < word.len and word[i] != '\'') : (i += 1) out.append(a, word[i]) catch std.process.exit(1);
            if (i < word.len) i += 1;
            continue;
        }
        if (ch == '"') {
            i += 1;
            while (i < word.len and word[i] != '"') {
                if (word[i] == '\\' and i + 1 < word.len) {
                    i += 1;
                    out.append(a, word[i]) catch std.process.exit(1);
                    i += 1;
                    continue;
                }
                if (word[i] == '$') {
                    if (expandRef(s, word, &i, &out)) continue;
                }
                out.append(a, word[i]) catch std.process.exit(1);
                i += 1;
            }
            if (i < word.len) i += 1;
            continue;
        }
        if (ch == '\\' and i + 1 < word.len) {
            out.append(a, word[i + 1]) catch std.process.exit(1);
            i += 2;
            continue;
        }
        if (ch == '$') {
            if (expandRef(s, word, &i, &out)) continue;
        }
        out.append(a, ch) catch std.process.exit(1);
        i += 1;
    }
    return out.items;
}

fn expandRef(s: *S, word: []const u8, i: *usize, out: *std.ArrayList(u8)) bool {
    const a = s.a;
    var j = i.* + 1;
    if (j >= word.len) return false;
    var braced = false;
    if (word[j] == '{') {
        braced = true;
        j += 1;
    }
    const start = j;
    while (j < word.len and (std.ascii.isAlphanumeric(word[j]) or word[j] == '_')) j += 1;
    if (j == start) return false;
    const name = word[start..j];
    if (braced) {
        if (j >= word.len or word[j] != '}') return false;
        j += 1;
    }
    out.appendSlice(a, s.get(name) orelse "") catch std.process.exit(1);
    i.* = j;
    return true;
}

fn applyDelta(s: *S, text: []const u8) void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "export ")) {
            const body = std.mem.trim(u8, line["export ".len..], " \t");
            const eq = std.mem.indexOfScalar(u8, body, '=') orelse continue;
            const name = body[0..eq];
            if (!common.env.validName(name)) continue;
            s.exportVar(name, unquote(s, body[eq + 1 ..]));
        } else if (std.mem.startsWith(u8, line, "unset ")) {
            var words = std.mem.tokenizeScalar(u8, line["unset ".len..], ' ');
            while (words.next()) |name| if (common.env.validName(name)) s.unsetVar(name);
        } else if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const name = line[0..eq];
            if (common.env.validName(name)) s.assign(name, unquote(s, line[eq + 1 ..]));
        }
    }
}

fn runArchGuard(s: *S, plan: Plan) bool {
    const guard = s.which("eessi-arch-guard") orelse {
        s.note(0);
        return true;
    };
    const r = proc.run(s.a, guard, &.{ guard, "--shell" }, s.envp(), .{
        .stdout_limit = 1 << 20,
        .stderr_limit = 64 << 10,
        .timeout_ms = 120_000,
        .end_with_leader = true,
    }) catch |err| {
        say("could not run eessi-arch-guard: {s}\n", .{@errorName(err)});
        s.fail(1);
        return false;
    };
    defer r.deinit(s.a);
    if (r.stderr.len > 0) cli.put(2, r.stderr);
    if (r.term.code() == 0) {
        applyDelta(s, trimNl(r.stdout));
        s.note(0);
        return true;
    }
    const code = statusOf(r.term.code());
    if (plan.saved_base) |base| {
        const saved = fmt(s.a, "{s}\nactive:{s}", .{ base, s.get("LOADEDMODULES") orelse "" });
        s.exportVar("EB_LOCAL_DEV_SAVED", saved);
        s.unsetVar("eb_local_dev_saved_base");
    }
    s.fail(code);
    return false;
}

fn prelude(s: *S, plan: Plan) bool {
    if (plan.pure) {
        _ = moduleOp(s, "purge", &.{}, true);
        s.unsetVar("LD_LIBRARY_PATH");
        s.unsetVar("LD_PRELOAD");
        s.unsetVar("LD_AUDIT");
    }
    _ = moduleOp(s, "unload", &.{plan.extend_module}, true);
    for (plan.install_names) |name| s.unsetVar(name);
    s.exportVar(plan.install_var, plan.prefix);
    for (plan.eessi) |v| s.exportVar(v.name, v.value);
    s.assign("eb_local_stack", plan.stack_module);
    const avail = moduleOp(s, "is-avail", &.{plan.stack_module}, true);
    if (avail != 0) {
        const repo = s.nonempty("EESSI_CVMFS_REPO") orelse "/cvmfs/software.eessi.io";
        const dir = fmt(s.a, "{s}/init/modules", .{repo});
        if (launcher.isDir(dir)) _ = moduleOp(s, "use", &.{dir}, true);
    }
    s.unsetVar("eb_local_stack");
    _ = moduleOp(s, "load", &.{plan.stack_module}, false);
    if (!runArchGuard(s, plan)) return false;
    if (plan.load_extend and plan.prefix_exists) _ = moduleOp(s, "load", &.{plan.extend_module}, false);
    if (plan.site_toolchains.len > 0) {
        if (s.nonempty("EESSI_VERSION")) |ver| {
            const dotted = s.a.dupe(u8, ver) catch std.process.exit(1);
            for (dotted) |*ch| if (ch.* == '.') {
                ch.* = '_';
            };
            s.exportVar(fmt(s.a, "EESSI_SITE_TOP_LEVEL_TOOLCHAINS_{s}", .{dotted}), plan.site_toolchains);
        }
        s.note(0);
    }
    if (plan.hook_audit) |audit| {
        s.exportVar("LD_AUDIT", audit);
        s.exportVar(forward_map.env_name, plan.hook_map);
        s.note(0);
    }
    return true;
}

fn dropRpathWrappers(s: *S) void {
    const wrappers = s.nonempty("EB_LOCAL_RPATH_WRAPPERS") orelse {
        s.note(0);
        return;
    };
    const path = s.get("PATH") orelse "";
    var kept: std.ArrayList(u8) = .empty;
    var rest = path;
    while (rest.len > 0) {
        const colon = std.mem.indexOfScalar(u8, rest, ':');
        const ent = if (colon) |c| rest[0..c] else rest;
        rest = if (colon) |c| rest[c + 1 ..] else "";
        if (std.mem.eql(u8, ent, wrappers)) continue;
        if (kept.items.len > 0) kept.append(s.a, ':') catch std.process.exit(1);
        kept.appendSlice(s.a, ent) catch std.process.exit(1);
    }
    s.assign("PATH", kept.items);
    s.exportVar("PATH", kept.items);
    s.unsetVar("EB_LOCAL_RPATH_WRAPPERS");
    s.note(0);
}

fn collapse(a: Allocator, path: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |ch| {
        if (ch == '/' and out.items.len > 0 and out.items[out.items.len - 1] == '/') continue;
        out.append(a, ch) catch std.process.exit(1);
    }
    var end = out.items.len;
    while (end > 0 and out.items[end - 1] == '/' and !(end == 1 and out.items[0] == '/')) end -= 1;
    return out.items[0..end];
}

fn under(dir: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, dir, prefix)) return true;
    if (std.mem.eql(u8, prefix, "/")) return std.mem.startsWith(u8, dir, "/");
    return std.mem.startsWith(u8, dir, prefix) and dir.len > prefix.len and dir[prefix.len] == '/';
}

fn installedRpath(s: *S) void {
    const cmake = s.get("CMAKE_ARGS") orelse "";
    const padded = fmt(s.a, " {s} ", .{cmake});
    if (std.mem.indexOf(u8, padded, " -DCMAKE_SKIP_RPATH=") == null and std.mem.indexOf(u8, padded, " -DCMAKE_SKIP_RPATH:") == null) {
        const next = if (cmake.len > 0) fmt(s.a, "-DCMAKE_SKIP_RPATH=ON {s}", .{cmake}) else "-DCMAKE_SKIP_RPATH=ON";
        s.exportVar("CMAKE_ARGS", next);
    } else {
        s.exportVar("CMAKE_ARGS", cmake);
    }
    var meson: std.ArrayList(u8) = .empty;
    var seen: std.ArrayList(u8) = .empty;
    seen.append(s.a, ':') catch std.process.exit(1);
    const eprefix = collapse(s.a, s.get("EESSI_EPREFIX") orelse "");
    const library = fmt(s.a, "{s}:", .{s.get("LIBRARY_PATH") orelse ""});
    var rest: []const u8 = library;
    while (rest.len > 0) {
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        const dir = collapse(s.a, rest[0..colon]);
        rest = if (colon < rest.len) rest[colon + 1 ..] else "";
        if (dir.len < 2 or dir[0] != '/') continue;
        if (std.mem.indexOfAny(u8, dir, ",:") != null) continue;
        if (under(dir, "/lib") or under(dir, "/lib64") or under(dir, "/usr")) continue;
        if (eprefix.len > 0 and under(dir, eprefix)) continue;
        const mark = fmt(s.a, ":{s}:", .{dir});
        if (std.mem.indexOf(u8, seen.items, mark) != null) continue;
        seen.appendSlice(s.a, dir) catch std.process.exit(1);
        seen.append(s.a, ':') catch std.process.exit(1);
        if (meson.items.len > 0) meson.append(s.a, ':') catch std.process.exit(1);
        meson.appendSlice(s.a, dir) catch std.process.exit(1);
    }
    s.exportVar("EB_LOCAL_MESON_INSTALL_RPATH", meson.items);
    s.note(0);
}

fn hostCa(s: *S) void {
    if (launcher.isReadable("/etc/ssl/certs/ca-certificates.crt")) {
        s.note(0);
        return;
    }
    for ([_][]const u8{
        "/etc/pki/tls/certs/ca-bundle.crt",
        "/etc/ssl/ca-bundle.pem",
        "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
    }) |path| {
        if (!launcher.isReadable(path)) continue;
        if (s.nonempty("SSL_CERT_FILE") == null) s.exportVar("SSL_CERT_FILE", path);
        if (s.nonempty("CARGO_HTTP_CAINFO") == null) s.exportVar("CARGO_HTTP_CAINFO", path);
        s.note(0);
        return;
    }
    s.note(0);
}

fn rustcHost(s: *S) []const u8 {
    const rustc = s.which("rustc") orelse return "";
    const r = proc.run(s.a, rustc, &.{ rustc, "-vV" }, s.envp(), .{ .stdout_limit = 64 << 10, .stderr_limit = 0, .timeout_ms = 30_000, .end_with_leader = true }) catch return "";
    defer r.deinit(s.a);
    if (r.term.code() != 0) return "";
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "host:")) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        _ = words.next();
        return s.a.dupe(u8, words.next() orelse "") catch std.process.exit(1);
    }
    return "";
}

fn cargoNote(s: *S) void {
    const base = s.get("eb_local_dev_saved_base") orelse return;
    var names: std.ArrayList([]const u8) = .empty;
    for (s.e.b.names.items) |name| if (launcher.cargoTargetName(name)) names.append(s.a, name) catch std.process.exit(1);
    var current = base;
    for (names.items) |name| current = noteCargo(s, current, name);
    const triple = rustcHost(s);
    const triple_env = launcher.tripleEnv(s.a, triple);
    if (triple_env.len > 0) {
        current = noteCargo(s, current, fmt(s.a, "CARGO_TARGET_{s}_LINKER", .{triple_env}));
        current = noteCargo(s, current, fmt(s.a, "CARGO_TARGET_{s}_RUSTFLAGS", .{triple_env}));
    }
    s.assign("eb_local_dev_saved_base", current);
}

fn noteCargo(s: *S, base: []const u8, name: []const u8) []const u8 {
    if (name.len == 0) return base;
    for (name, 0..) |ch, i| switch (ch) {
        'A'...'Z', '_' => {},
        '0'...'9' => if (i == 0) return base,
        else => return base,
    };
    const wrapped = fmt(s.a, "\n{s}\n", .{base});
    const key = fmt(s.a, "\n{s}:", .{name});
    if (std.mem.indexOf(u8, wrapped, key) != null) return base;
    if (s.get(name)) |value| {
        return fmt(s.a, "{s}\n{s}:s{s}", .{ base, name, hex(s.a, value) });
    }
    return fmt(s.a, "{s}\n{s}:u", .{ base, name });
}

fn hex(a: Allocator, value: []const u8) []const u8 {
    const digits = "0123456789abcdef";
    const out = a.alloc(u8, value.len * 2) catch std.process.exit(1);
    for (value, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0x0f];
    }
    return out;
}

fn cargoLinker(s: *S) void {
    for ([_][]const u8{
        "RUSTC_WRAPPER",             "CARGO_BUILD_RUSTC_WRAPPER",   "RUSTC_WORKSPACE_WRAPPER",         "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS",
        "CMAKE_C_COMPILER_LAUNCHER", "CMAKE_CXX_COMPILER_LAUNCHER", "CMAKE_Fortran_COMPILER_LAUNCHER",
    }) |name| s.unsetVar(name);
    var names: std.ArrayList([]const u8) = .empty;
    for (s.e.b.names.items) |name| if (launcher.cargoTargetName(name)) names.append(s.a, name) catch std.process.exit(1);
    for (names.items) |name| s.unsetVar(name);
    const triple = rustcHost(s);
    const triple_env = launcher.tripleEnv(s.a, triple);
    const cc = s.nonempty("CC") orelse "gcc";
    const mode = s.get("EB_LOCAL_DEV_STATIC") orelse "";
    if (std.mem.eql(u8, mode, "musl")) {
        s.unsetVar("LINKER");
    } else {
        s.exportVar("LINKER", cc);
        if (triple_env.len > 0) s.exportVar(fmt(s.a, "CARGO_TARGET_{s}_LINKER", .{triple_env}), cc);
    }
    if ((std.mem.eql(u8, mode, "exec") or std.mem.eql(u8, mode, "pie")) and triple_env.len > 0) {
        s.exportVar(fmt(s.a, "CARGO_TARGET_{s}_RUSTFLAGS", .{triple_env}), "-C target-feature=+crt-static");
    }
    s.note(0);
}

fn langDirs(s: *S) void {
    const prefix = s.get("EB_LOCAL_DEV_PREFIX") orelse "";
    if (std.mem.indexOfScalar(u8, prefix, ':') != null or std.mem.indexOfScalar(u8, prefix, '\n') != null) {
        s.note(0);
        return;
    }
    if (s.get("JULIA_DEPOT_PATH") == null and prefix.len > 0) s.exportVar("JULIA_DEPOT_PATH", fmt(s.a, "{s}/julia:", .{prefix}));
    if (s.get("R_LIBS_USER") == null and prefix.len > 0) s.exportVar("R_LIBS_USER", fmt(s.a, "{s}/R/%p-library/%v", .{prefix}));
    if (s.get("PYTHONUSERBASE") == null and prefix.len > 0) s.exportVar("PYTHONUSERBASE", fmt(s.a, "{s}/python", .{prefix}));
    if (s.nonempty("EB_LOCAL_DEV_GO_PREFIX")) |go| {
        if (std.mem.eql(u8, s.get("GOPATH") orelse "", fmt(s.a, "{s}/go", .{go}))) s.unsetVar("GOPATH");
        if (std.mem.eql(u8, s.get("GOMODCACHE") orelse "", fmt(s.a, "{s}/go/pkg/mod", .{go}))) s.unsetVar("GOMODCACHE");
    }
    if (prefix.len > 0) {
        const gopath = s.get("GOPATH");
        const gomod = s.get("GOMODCACHE");
        if (gopath == null and gomod == null) {
            s.assign("GOPATH", fmt(s.a, "{s}/go", .{prefix}));
            s.assign("GOMODCACHE", fmt(s.a, "{s}/pkg/mod", .{s.get("GOPATH") orelse ""}));
        } else if (gopath == null) {
            const cache = gomod.?;
            if (cache.len > "/pkg/mod".len and std.mem.endsWith(u8, cache, "/pkg/mod")) {
                s.assign("GOPATH", cache[0 .. cache.len - "/pkg/mod".len]);
            } else {
                s.assign("GOPATH", fmt(s.a, "{s}/go", .{prefix}));
            }
        } else if (gomod == null) {
            const gp = gopath.?;
            const first = gp[0 .. std.mem.indexOfScalar(u8, gp, ':') orelse gp.len];
            if (first.len > 0) s.assign("GOMODCACHE", fmt(s.a, "{s}/pkg/mod", .{first}));
        }
        if (s.get("GOPATH")) |g| s.exportVar("GOPATH", g);
        if (s.get("GOMODCACHE")) |g| s.exportVar("GOMODCACHE", g);
        s.exportVar("EB_LOCAL_DEV_GO_PREFIX", prefix);
    }
    s.note(0);
}

/// The cabal configuration text for the directories in `library_path` and `include_path`.
/// Cabal applies `ghc-options` only from a `program-default-options` section.
/// A top-level field of that name is ignored, and the section value is split on spaces.
pub fn cabalConfig(a: Allocator, library_path: []const u8, include_path: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "extra-lib-dirs:");
    try cabalDirs(a, &out, library_path);
    try out.appendSlice(a, "\nextra-include-dirs:");
    try cabalDirs(a, &out, include_path);
    try out.appendSlice(a, "\nprogram-default-options\n  ghc-options: -pgmc gcc -pgml gcc\n");
    return out.items;
}

fn cabalDirs(a: Allocator, out: *std.ArrayList(u8), list: []const u8) Allocator.Error!void {
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        if (std.mem.indexOfAny(u8, dir, "\"\\\n\r") != null) continue;
        try out.appendSlice(a, " \"");
        try out.appendSlice(a, dir);
        try out.append(a, '"');
    }
}

/// Whether `prefix` can hold the dev shell's language files.
pub fn devPrefixUsable(prefix: []const u8) bool {
    if (prefix.len == 0 or prefix[0] != '/') return false;
    return std.mem.indexOfScalar(u8, prefix, ':') == null and std.mem.indexOfScalar(u8, prefix, '\n') == null;
}

/// Write `<prefix>/cabal/config` and return its path, or null when it cannot be written.
pub fn writeCabal(a: Allocator, prefix: []const u8, library_path: []const u8, include_path: []const u8) ?[]const u8 {
    if (!devPrefixUsable(prefix)) return null;
    const dir = fmt(a, "{s}/cabal", .{prefix});
    common.atomic.makedirs(dir) catch {
        say("cannot create {s}; CABAL_CONFIG is not set\n", .{dir});
        return null;
    };
    const path = fmt(a, "{s}/config", .{dir});
    const body = cabalConfig(a, library_path, include_path) catch std.process.exit(1);
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, 0o644) catch {
        say("cannot write {s}; CABAL_CONFIG is not set\n", .{path});
        return null;
    };
    defer sys.close(fd);
    sys.writeAll(fd, body) catch {
        say("cannot write {s}; CABAL_CONFIG is not set\n", .{path});
        return null;
    };
    return path;
}

/// Drop foreign entries from `map` with `foreign.scrub`.
/// `install_prefix` and `extra` are approved, as is `EB_LOCAL_DEV_PREFIX`.
pub fn scrubForeign(a: Allocator, map: *std.process.Environ.Map, install_prefix: []const u8, extra: []const []const u8) Allocator.Error!void {
    var approved: std.ArrayList([]const u8) = .empty;
    try approved.appendSlice(a, extra);
    if (map.get("EB_LOCAL_DEV_PREFIX")) |d| if (d.len > 0) try approved.append(a, d);
    const prefs = try foreign.approvedPrefixes(a, map, approved.items, install_prefix);
    try foreign.scrub(a, map, prefs);
}

fn scrubDev(s: *S, plan: Plan) void {
    var map: std.process.Environ.Map = .init(s.a);
    var names: std.ArrayList([]const u8) = .empty;
    for (s.e.b.names.items) |name| {
        const value = s.e.b.get(name) orelse continue;
        map.put(name, value) catch std.process.exit(1);
        names.append(s.a, s.a.dupe(u8, name) catch std.process.exit(1)) catch std.process.exit(1);
    }
    scrubForeign(s.a, &map, plan.prefix, plan.approved_prefixes) catch std.process.exit(1);
    for (names.items) |name| {
        // `__dev-lang scrub` skips a name the shell cannot unset. dev --json skips it too.
        if (!envundo.validName(name)) continue;
        const before = s.e.b.get(name) orelse continue;
        if (map.get(name)) |after| {
            if (!std.mem.eql(u8, before, after)) s.exportVar(name, after);
        } else {
            s.unsetVar(name);
        }
    }
}

fn langGuards(s: *S) void {
    // These guards do not name a directory under the dev prefix, so a path-list
    // prefix still receives them. Cabal writes under that prefix, and
    // devPrefixUsable refuses a path list or a newline.
    const prefix = s.get("EB_LOCAL_DEV_PREFIX") orelse "";
    if (s.get("PYTHONNOUSERSITE") == null) s.exportVar("PYTHONNOUSERSITE", "1");
    if (s.get("UV_PYTHON_PREFERENCE") == null) s.exportVar("UV_PYTHON_PREFERENCE", "only-system");
    if (s.get("UV_PYTHON_DOWNLOADS") == null) s.exportVar("UV_PYTHON_DOWNLOADS", "never");
    if (s.get("npm_package_config_node_gyp_nodedir") == null) {
        if (s.nonempty("EBROOTNODEJS")) |node| s.exportVar("npm_package_config_node_gyp_nodedir", node);
    }
    if (s.nonempty("EBROOTGHC") != null and s.get("CABAL_CONFIG") == null and devPrefixUsable(prefix)) {
        if (writeCabal(s.a, prefix, s.get("LIBRARY_PATH") orelse "", s.get("C_INCLUDE_PATH") orelse "")) |path| {
            s.exportVar("CABAL_CONFIG", path);
        }
    }
}

/// `eb-local __dev-lang cabal` and `eb-local __dev-lang scrub INSTALL_PREFIX [APPROVED...]`:
/// the shell lines the dev shell evaluates for the cabal config and for
/// `build.clear_foreign_prefixes`.
pub fn devLangHelper(a: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    if (args.len == 0) {
        cli.err("eb-local: __dev-lang takes cabal or scrub\n", .{});
        return 2;
    }
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.eql(u8, args[0], "cabal")) {
        if (args.len != 1) {
            cli.err("eb-local: __dev-lang cabal takes no arguments\n", .{});
            return 2;
        }
        const ghc = env.get("EBROOTGHC") orelse "";
        const prefix = env.get("EB_LOCAL_DEV_PREFIX") orelse "";
        if (ghc.len > 0 and env.get("CABAL_CONFIG") == null and devPrefixUsable(prefix)) {
            if (writeCabal(a, prefix, env.get("LIBRARY_PATH") orelse "", env.get("C_INCLUDE_PATH") orelse "")) |path| {
                const quoted = common.pytext.shellQuote(a, path) catch std.process.exit(1);
                out.appendSlice(a, fmt(a, "export CABAL_CONFIG={s}\n", .{quoted})) catch std.process.exit(1);
            }
        }
    } else if (std.mem.eql(u8, args[0], "scrub")) {
        if (args.len < 2) {
            cli.err("eb-local: __dev-lang scrub takes INSTALL_PREFIX [APPROVED...]\n", .{});
            return 2;
        }
        var map = env.clone(a) catch std.process.exit(1);
        scrubForeign(a, &map, args[1], args[2..]) catch std.process.exit(1);
        var names: std.ArrayList([]const u8) = .empty;
        for (env.keys()) |k| names.append(a, k) catch std.process.exit(1);
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (names.items) |name| {
            const before = env.get(name) orelse continue;
            // A name the shell cannot unset is left unchanged, as dev --json leaves it.
            if (!envundo.validName(name)) continue;
            if (map.get(name)) |after| {
                if (std.mem.eql(u8, before, after)) continue;
                const quoted = common.pytext.shellQuote(a, after) catch std.process.exit(1);
                out.appendSlice(a, fmt(a, "export {s}={s}\n", .{ name, quoted })) catch std.process.exit(1);
            } else {
                out.appendSlice(a, fmt(a, "unset {s}\n", .{name})) catch std.process.exit(1);
            }
        }
    } else {
        cli.err("eb-local: __dev-lang takes cabal or scrub\n", .{});
        return 2;
    }
    cli.put(1, out.items);
    return 0;
}

fn devPrefix(s: *S, root: []const u8) void {
    const ver = s.get("EESSI_VERSION") orelse "";
    const sub = s.get("EESSI_SOFTWARE_SUBDIR") orelse "";
    const acc = s.get("EESSI_ACCELERATOR_TARGET") orelse "";
    const text = if (acc.len > 0) fmt(s.a, "{s}/{s}/{s}/{s}", .{ root, ver, sub, acc }) else fmt(s.a, "{s}/{s}/{s}", .{ root, ver, sub });
    s.exportVar("EB_LOCAL_DEV_PREFIX", text);
    s.note(0);
}

fn runSelf(s: *S, argv: []const []const u8) ?proc.Result {
    if (s.self_exe.len == 0 or s.self_exe[0] != '/') {
        s.self_exe = (proc.resolveExecutable(s.a, s.self_exe, s.get("PATH") orelse "/usr/bin:/bin") catch return null) orelse return null;
    }
    return proc.run(s.a, s.self_exe, argv, s.envp(), .{
        .stdout_limit = 1 << 20,
        .stderr_limit = 64 << 10,
        .timeout_ms = 60_000,
        .end_with_leader = true,
        .exec_error = true,
    }) catch null;
}

fn rpathWrappers(s: *S, args: []const []const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(s.a, s.self_exe) catch std.process.exit(1);
    argv.append(s.a, "rpath-wrappers") catch std.process.exit(1);
    argv.appendSlice(s.a, args) catch std.process.exit(1);
    const r = runSelf(s, argv.items) orelse {
        s.fail(1);
        return false;
    };
    defer r.deinit(s.a);
    if (r.stderr.len > 0) cli.put(2, r.stderr);
    if (r.term.code() != 0) {
        s.fail(statusOf(r.term.code()));
        return false;
    }
    applyDelta(s, r.stdout);
    s.note(0);
    return true;
}

fn familyOf(s: *S) []const u8 {
    var family: []const u8 = "gcc";
    for (config.families) |f| {
        if (s.nonempty(f.ebroot) != null) family = f.name;
    }
    return family;
}

fn pinPython(s: *S) void {
    if (!std.mem.eql(u8, s.get("EB_LOCAL_PIN_BUILDENV_PYTHON") orelse "", "1")) return;
    const eprefix = s.get("EPREFIX") orelse "";
    const python = fmt(s.a, "{s}/usr/bin/python3", .{eprefix});
    if (!launcher.isExec(python)) return;
    const root = s.nonempty("XDG_RUNTIME_DIR") orelse s.nonempty("XDG_CACHE_HOME") orelse fmt(s.a, "{s}/.cache", .{s.get("HOME") orelse ""});
    const dir = fmt(s.a, "{s}/eb-local/python-pin", .{root});
    common.atomic.makedirs(dir) catch {
        say("cannot create a private Python wrapper directory\n", .{});
        return;
    };
    const zdir = s.a.dupeSentinel(u8, dir, 0) catch std.process.exit(1);
    if (linux.errno(linux.fchmodat(linux.AT.FDCWD, zdir.ptr, 0o700)) != .SUCCESS) {
        say("cannot create a private Python wrapper directory\n", .{});
        return;
    }
    const link = fmt(s.a, "{s}/python3", .{dir});
    const zlink = s.a.dupeSentinel(u8, link, 0) catch std.process.exit(1);
    const zpy = s.a.dupeSentinel(u8, python, 0) catch std.process.exit(1);
    _ = linux.unlinkat(linux.AT.FDCWD, zlink.ptr, 0);
    if (linux.errno(linux.symlinkat(zpy.ptr, linux.AT.FDCWD, zlink.ptr)) != .SUCCESS) {
        say("cannot pin build environment Python\n", .{});
        return;
    }
    const path = s.get("PATH") orelse "";
    if (!(std.mem.eql(u8, path, dir) or std.mem.startsWith(u8, path, fmt(s.a, "{s}:", .{dir})))) {
        s.exportVar("PATH", fmt(s.a, "{s}:{s}", .{ dir, path }));
    }
}

fn buildenv(s: *S, plan: Plan, wrappers: bool) bool {
    if (plan.buildenv_chosen) {
        _ = moduleOp(s, "load", &.{plan.dev_buildenv}, false);
        pinPython(s);
        if (wrappers) return rpathWrappers(s, &.{"--unwrapped"});
        return true;
    }
    const family = familyOf(s);
    var buildenv_name: []const u8 = "";
    var level: []const u8 = "";
    for (config.families, 0..) |f, i| {
        if (!std.mem.eql(u8, f.name, family)) continue;
        if (i < plan.buildenv_for.len) buildenv_name = plan.buildenv_for[i];
        const refused = i < plan.buildenv_refused.len and plan.buildenv_refused[i];
        if (f.compiler.len > 0 and !refused) {
            if (s.nonempty(f.version)) |ver| level = fmt(s.a, "buildenv/default-{s}-{s}", .{ f.compiler, ver });
        }
    }
    if (std.mem.eql(u8, family, "gcc")) {
        if (moduleOp(s, "load", &.{plan.dev_buildenv}, false) != 0) {
            if (wrappers) {
                if (!rpathWrappers(s, &.{ "--for", family })) return false;
            }
        }
    } else if (buildenv_name.len > 0 and moduleOp(s, "is-avail", &.{buildenv_name}, true) == 0) {
        _ = moduleOp(s, "load", &.{buildenv_name}, false);
    } else if (level.len > 0 and moduleOp(s, "is-avail", &.{level}, true) == 0) {
        _ = moduleOp(s, "load", &.{level}, false);
    } else if (std.mem.eql(u8, family, "cuda")) {
        _ = moduleOp(s, "load", &.{plan.dev_buildenv}, false);
    } else if (wrappers) {
        if (!rpathWrappers(s, &.{ "--for", family })) return false;
    }
    pinPython(s);
    if (wrappers) return rpathWrappers(s, &.{"--unwrapped"});
    return true;
}

fn staticCache(s: *S, plan: Plan) bool {
    const root = s.nonempty("XDG_CACHE_HOME") orelse blk: {
        const home = s.get("HOME") orelse "";
        break :blk fmt(s.a, "{s}/.cache", .{home});
    };
    if (root.len == 0 or root[0] != '/') {
        say("dev --static needs an absolute HOME or XDG_CACHE_HOME\n", .{});
        s.fail(2);
        return false;
    }
    const dir = fmt(s.a, "{s}/eb-local/static-{s}", .{ root, @tagName(plan.mode) });
    s.setLocal("_eb_local_static_dir", dir);
    const prior = s.get("EB_LOCAL_DEV_STATIC");
    const prior_copy = if (prior) |v| (s.a.dupe(u8, v) catch std.process.exit(1)) else null;
    s.exportVar("EB_LOCAL_DEV_STATIC", @tagName(plan.mode));
    const r = runSelf(s, &.{ plan.self_exe, "__static-shims" });
    if (prior_copy) |v| s.exportVar("EB_LOCAL_DEV_STATIC", v) else s.unsetVar("EB_LOCAL_DEV_STATIC");
    const ran = r orelse {
        s.fail(2);
        return false;
    };
    defer ran.deinit(s.a);
    if (ran.stderr.len > 0) cli.put(2, ran.stderr);
    if (ran.term.code() != 0) {
        s.fail(2);
        return false;
    }
    s.note(0);
    return true;
}

fn realCompiler(s: *S, name: []const u8) ?[]const u8 {
    const path = fmt(s.a, "{s}:", .{s.get("PATH") orelse ""});
    var rest: []const u8 = path;
    while (rest.len > 0) {
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        var ent = rest[0..colon];
        rest = if (colon < rest.len) rest[colon + 1 ..] else "";
        if (ent.len == 0) ent = ".";
        const skip_rpath = fmt(s.a, "{s}/{s}", .{ ent, rpath.marker });
        const skip_static = fmt(s.a, "{s}/{s}", .{ ent, staticlink.marker });
        if (launcher.exists(skip_rpath) or launcher.exists(skip_static)) continue;
        const wrap = fmt(s.a, "/rpath_wrappers/{s}_wrapper", .{name});
        if (std.mem.indexOf(u8, ent, wrap)) |at| {
            const tail = ent[at + wrap.len ..];
            if (tail.len == 0 or tail[0] == '/') continue;
        }
        const file = fmt(s.a, "{s}/{s}", .{ ent, name });
        if (launcher.isExec(file)) return file;
    }
    return null;
}

fn staticProbe(s: *S, plan: Plan) bool {
    if (s.nonempty("EBROOTLLVMMINCOMPILERS") != null or s.nonempty("EBROOTINTELMINCOMPILERS") != null or s.nonempty("EBROOTNVHPC") != null) {
        say("dev --static refuses the loaded compilers because they are not the GCC ones\n", .{});
        return false;
    }
    if (plan.mode == .musl) {
        s.setLocal("_eb_local_zig", plan.musl_zig);
        var buf: [64]u8 = undefined;
        const m = launcher.machine(&buf);
        const spec = staticlink.targetCpu(m);
        if (spec.mcpu.len > 0) s.setLocal("_eb_local_zig_mcpu", fmt(s.a, "-mcpu={s}", .{spec.mcpu}));
        return true;
    }
    const cc = realCompiler(s, "gcc") orelse {
        say("dev --static found no gcc outside the run-path wrappers\n", .{});
        return false;
    };
    s.setLocal("_eb_local_cc", cc);
    if (realCompiler(s, "g++")) |cxx| s.setLocal("_eb_local_cxx", cxx);
    if (realCompiler(s, "gfortran")) |fc| s.setLocal("_eb_local_fc", fc);
    const cc_abs = if (cc.len > 0 and cc[0] == '/') cc else (proc.resolveExecutable(s.a, cc, null) catch null) orelse {
        say("dev --static refuses this compatibility layer because gcc -print-file-name=libc.a returned {s}\n", .{"libc.a"});
        return false;
    };
    const r = proc.run(s.a, cc_abs, &.{ cc, "-print-file-name=libc.a" }, s.envp(), .{
        .stdout_limit = 4096,
        .stderr_limit = 0,
        .timeout_ms = 30_000,
        .end_with_leader = true,
    }) catch null;
    const got = r orelse {
        say("dev --static refuses this compatibility layer because gcc -print-file-name=libc.a returned {s}\n", .{"libc.a"});
        return false;
    };
    defer got.deinit(s.a);
    const libc = if (got.term.code() == 0) trimNl(got.stdout) else "";
    const shown = if (libc.len == 0) "libc.a" else libc;
    if (std.mem.indexOfScalar(u8, shown, '/') == null) {
        say("dev --static refuses this compatibility layer because gcc -print-file-name=libc.a returned {s}\n", .{shown});
        return false;
    }
    return true;
}

fn appendFlag(s: *S, name: []const u8, flag: []const u8) void {
    const cur = s.get(name) orelse "";
    const padded = fmt(s.a, " {s} ", .{cur});
    const needle = fmt(s.a, " {s} ", .{flag});
    if (std.mem.indexOf(u8, padded, needle) != null) {
        s.exportVar(name, cur);
        return;
    }
    const next = if (cur.len > 0) fmt(s.a, "{s} {s}", .{ cur, flag }) else flag;
    s.exportVar(name, next);
}

fn staticExport(s: *S, plan: Plan) void {
    s.exportVar("EB_LOCAL_DEV_STATIC", @tagName(plan.mode));
    if (plan.mode == .musl) {
        const zig = s.get("_eb_local_zig") orelse plan.musl_zig;
        var buf: [64]u8 = undefined;
        const m = launcher.machine(&buf);
        const arch = staticlink.targetCpu(m).arch;
        const mcpu = s.get("_eb_local_zig_mcpu") orelse "";
        s.exportVar("EB_LOCAL_DEV_ZIG", zig);
        const suffix = if (mcpu.len > 0) fmt(s.a, " {s}", .{mcpu}) else "";
        s.exportVar("CC", fmt(s.a, "{s} cc -target {s}-linux-musl{s} -static", .{ zig, arch, suffix }));
        s.exportVar("CXX", fmt(s.a, "{s} c++ -target {s}-linux-musl{s} -static", .{ zig, arch, suffix }));
    } else {
        s.exportVar("CC", s.get("_eb_local_cc") orelse "");
        if (s.nonempty("_eb_local_cxx")) |cxx| s.exportVar("CXX", cxx);
        if (s.nonempty("_eb_local_fc")) |fc| {
            s.exportVar("FC", fc);
            s.exportVar("F77", fc);
            s.exportVar("F90", fc);
        }
    }
    s.unsetVar("LD_RUN_PATH");
    switch (plan.mode) {
        .off => {},
        .exec => {
            appendFlag(s, "LDFLAGS", "-static");
            appendCmake(s, "-DBUILD_SHARED_LIBS=OFF");
            appendCmake(s, "-DCMAKE_EXE_LINKER_FLAGS=-static");
        },
        .pie => {
            appendFlag(s, "CFLAGS", "-fPIE");
            appendFlag(s, "CXXFLAGS", "-fPIE");
            appendFlag(s, "FFLAGS", "-fPIE");
            appendFlag(s, "FCFLAGS", "-fPIE");
            const ld = s.get("LDFLAGS") orelse "";
            const padded = fmt(s.a, " {s} ", .{ld});
            if (std.mem.indexOf(u8, padded, " -static-pie ") == null) {
                s.exportVar("LDFLAGS", if (ld.len > 0) fmt(s.a, "{s} -fPIE -static-pie", .{ld}) else "-fPIE -static-pie");
            } else s.exportVar("LDFLAGS", ld);
            appendCmake(s, "-DBUILD_SHARED_LIBS=OFF");
            appendCmake(s, "-DCMAKE_EXE_LINKER_FLAGS=-fPIE;-static-pie");
        },
        .musl => appendCmake(s, "-DBUILD_SHARED_LIBS=OFF"),
    }
    s.exportVar("EB_LOCAL_MESON_INSTALL_RPATH", "");
    const pkg = s.get("PKG_CONFIG") orelse "";
    const padded = fmt(s.a, " {s} ", .{pkg});
    if (std.mem.indexOf(u8, padded, " --static ") == null) {
        if (pkg.len == 0) s.exportVar("PKG_CONFIG", "pkg-config --static") else s.exportVar("PKG_CONFIG", fmt(s.a, "{s} --static", .{pkg}));
    } else s.exportVar("PKG_CONFIG", pkg);
    const dir = s.get("_eb_local_static_dir") orelse "";
    const path = s.get("PATH") orelse "";
    var present = false;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |ent| if (std.mem.eql(u8, ent, dir)) {
        present = true;
    };
    if (!present) {
        s.exportVar("PATH", if (path.len > 0) fmt(s.a, "{s}:{s}", .{ dir, path }) else dir);
    }
    s.note(0);
}

fn appendCmake(s: *S, flag: []const u8) void {
    const cur = s.get("CMAKE_ARGS") orelse "";
    s.exportVar("CMAKE_ARGS", if (cur.len > 0) fmt(s.a, "{s} {s}", .{ cur, flag }) else flag);
}

const Snapshot = struct {
    names: []const []const u8,
    values: []const []const u8,
    modules: []const u8,
};

fn snapshot(s: *S) Snapshot {
    var names: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    for (s.e.b.names.items) |name| {
        names.append(s.a, s.a.dupe(u8, name) catch std.process.exit(1)) catch std.process.exit(1);
        values.append(s.a, s.a.dupe(u8, s.e.get(name) orelse "") catch std.process.exit(1)) catch std.process.exit(1);
    }
    return .{
        .names = names.items,
        .values = values.items,
        .modules = s.a.dupe(u8, s.get("LOADEDMODULES") orelse "") catch std.process.exit(1),
    };
}

fn restore(s: *S, snap: Snapshot) void {
    const cur = s.get("LOADEDMODULES") orelse "";
    var mods: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, cur, ':');
    while (it.next()) |m| if (m.len > 0) mods.append(s.a, m) catch std.process.exit(1);
    var i = mods.items.len;
    while (i > 0) {
        i -= 1;
        const m = mods.items[i];
        if (inList(snap.modules, m)) continue;
        _ = moduleOp(s, "unload", &.{m}, true);
    }
    var want = snap.modules;
    var have = s.get("LOADEDMODULES") orelse "";
    while (want.len > 0 and have.len > 0) {
        const wc = std.mem.indexOfScalar(u8, want, ':') orelse want.len;
        const hc = std.mem.indexOfScalar(u8, have, ':') orelse have.len;
        if (!std.mem.eql(u8, want[0..wc], have[0..hc])) break;
        want = if (wc < want.len) want[wc + 1 ..] else "";
        have = if (hc < have.len) have[hc + 1 ..] else "";
    }
    if (have.len > 0 or want.len > 0) {
        var rest: std.ArrayList([]const u8) = .empty;
        var hit = std.mem.splitScalar(u8, have, ':');
        while (hit.next()) |m| if (m.len > 0) rest.append(s.a, m) catch std.process.exit(1);
        var j = rest.items.len;
        while (j > 0) {
            j -= 1;
            _ = moduleOp(s, "unload", &.{rest.items[j]}, true);
        }
        var back = std.mem.splitScalar(u8, want, ':');
        while (back.next()) |m| if (m.len > 0) {
            _ = moduleOp(s, "load", &.{m}, true);
        };
    }
    var drop: std.ArrayList([]const u8) = .empty;
    for (s.e.b.names.items) |name| {
        var kept = false;
        for (snap.names) |old| if (std.mem.eql(u8, old, name)) {
            kept = true;
        };
        if (!kept) drop.append(s.a, name) catch std.process.exit(1);
    }
    for (drop.items) |name| s.e.unset(name);
    for (snap.names, snap.values) |name, value| s.e.set(name, value);
    s.locals.clearRetainingCapacity();
}

fn inList(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |m| if (std.mem.eql(u8, m, name)) return true;
    return false;
}

fn recordActive(s: *S, base: []const u8) void {
    s.exportVar("EB_LOCAL_DEV_SAVED", fmt(s.a, "{s}\nactive:{s}", .{ base, s.get("LOADEDMODULES") orelse "" }));
    s.unsetVar("eb_local_dev_saved_base");
}

fn devBody(s: *S, plan: Plan, snap: ?Snapshot) void {
    if (plan.mode != .off) {
        if (!staticCache(s, plan)) return;
    }
    if (plan.saved_base) |base| {
        s.setLocal("eb_local_dev_saved_base", base);
        if (plan.replace) {
            cargoNote(s);
            if (plan.replace_unload.len > 0) _ = moduleOp(s, "unload", plan.replace_unload, false);
        }
    }
    if (!prelude(s, plan)) return;
    if (plan.mods.len > 0) _ = moduleOp(s, "load", plan.mods, false);
    dropRpathWrappers(s);
    if (!buildenv(s, plan, plan.mode == .off)) return;
    if (plan.mode != .off) {
        if (!staticProbe(s, plan)) {
            if (snap) |held| restore(s, held);
            s.unsetVar("eb_local_dev_saved_base");
            s.fail(2);
            return;
        }
    }
    installedRpath(s);
    hostCa(s);
    devPrefix(s, fmt(s.a, "{s}/dev", .{plan.prefix}));
    if (plan.mode != .off) staticExport(s, plan);
    cargoLinker(s);
    if (plan.clear_foreign) scrubDev(s, plan);
    langDirs(s);
    langGuards(s);
    if (plan.replace) {
        if (s.get("eb_local_dev_saved_base")) |base| recordActive(s, base);
    }
}

fn lockedBody(s: *S, plan: Plan, snap: ?Snapshot) void {
    if (plan.mode != .off) {
        if (!staticCache(s, plan)) return;
    }
    if (plan.saved_base) |base| s.setLocal("eb_local_dev_saved_base", base);
    if (!prelude(s, plan)) return;
    const cpu = s.get("EESSI_SOFTWARE_SUBDIR") orelse "";
    if (!std.mem.eql(u8, cpu, plan.lock_cpu)) {
        say("eb-local.lock was written for the CPU target {s}, and this shell has {s}; its modules are not loaded.\n", .{ plan.lock_cpu, if (cpu.len > 0) cpu else "none" });
        s.note(0);
        return;
    }
    if (plan.lock_version.len > 0) {
        const ver = s.get("EESSI_VERSION") orelse "";
        if (!std.mem.eql(u8, ver, plan.lock_version)) {
            say("eb-local.lock was written for EESSI {s}, and this shell has {s}; its modules are not loaded.\n", .{ plan.lock_version, if (ver.len > 0) ver else "none" });
            s.note(0);
            return;
        }
    }
    if (plan.lock_extend) |m| _ = moduleOp(s, "load", &.{m}, false);
    if (plan.lock_mods.len > 0) _ = moduleOp(s, "load", plan.lock_mods, false);
    dropRpathWrappers(s);
    if (plan.mode == .off) {
        if (plan.lock_buildenv) {
            if (!rpathWrappers(s, &.{"--unwrapped"})) return;
        } else {
            const family = familyOf(s);
            if (!rpathWrappers(s, &.{ "--for", family })) return;
        }
    }
    if (plan.mode != .off) {
        if (!staticProbe(s, plan)) {
            if (snap) |held| restore(s, held);
            s.unsetVar("eb_local_dev_saved_base");
            s.fail(2);
            return;
        }
    }
    installedRpath(s);
    hostCa(s);
    devPrefix(s, fmt(s.a, "{s}/dev", .{plan.prefix}));
    if (plan.mode != .off) staticExport(s, plan);
    if (plan.saved_base != null) cargoNote(s);
    cargoLinker(s);
    if (plan.clear_foreign) scrubDev(s, plan);
    langDirs(s);
    langGuards(s);
}

/// Apply the env or dev environment changes and return the resulting environment as env -0 bytes.
pub fn apply(a: Allocator, env: *const std.process.Environ.Map, plan: Plan, status: *u8) ?[]const u8 {
    status.* = 1;
    var builder = launcher.builderFrom(a, env);
    defer builder.deinit();
    const e: Env = .{ .b = &builder };
    defer launcher.dropDouble(a, e);
    var s: S = .{ .a = a, .e = e, .self_exe = plan.self_exe };
    for ([_][]const u8{ "_eb_local_wrap", "eb_local_family", "eb_local_buildenv", "eb_local_level" }) |name| s.declareLocal(name);
    if (plan.strict) {
        if (!strictGate(&s)) {
            status.* = s.status;
            return null;
        }
    }
    const snap: ?Snapshot = if (plan.kind != .env and plan.mode != .off) snapshot(&s) else null;
    if (!attachLmod(&s)) {
        status.* = s.status;
        return null;
    }
    switch (plan.kind) {
        .env => {
            if (!prelude(&s, plan)) {
                status.* = s.status;
                return null;
            }
        },
        .dev => devBody(&s, plan, snap),
        .locked => lockedBody(&s, plan, snap),
    }
    if (s.failed) {
        status.* = s.status;
        return null;
    }
    if (plan.kind == .env and s.status != 0) {
        status.* = s.status;
        return null;
    }
    if (build_options.test_ops or @import("builtin").is_test) {
        if (env.get("EB_LOCAL_TEST_LMOD_BRIDGE") == null) builder.unset("EB_LOCAL_TEST_LMOD_BRIDGE");
    }
    var out: std.ArrayList(u8) = .empty;
    for (builder.names.items) |name| {
        const value = builder.get(name) orelse continue;
        out.appendSlice(a, name) catch std.process.exit(1);
        out.append(a, '=') catch std.process.exit(1);
        out.appendSlice(a, value) catch std.process.exit(1);
        out.append(a, 0) catch std.process.exit(1);
    }
    status.* = 0;
    return out.items;
}

test "env apply keeps a later export" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: std.process.Environ.Map = .init(a);
    try map.put("PATH", "/usr/bin:/bin");
    var b = launcher.builderFrom(a, &map);
    defer b.deinit();
    var s: S = .{ .a = a, .e = .{ .b = &b }, .self_exe = "eb-local" };
    s.assign("PROBE_LOCAL", "x");
    try std.testing.expect(b.get("PROBE_LOCAL") == null);
    s.exportVar("DEMO_KEY", "ok");
    try std.testing.expectEqualStrings("ok", b.get("DEMO_KEY").?);
}

fn env0Has(env0: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, env0, 0);
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (std.mem.eql(u8, entry[0..eq], name)) return true;
    }
    return false;
}

test "apply clears loader variables for a pure env and starts no bash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scratch = try testscratch.dir(a, "envapply-bash");
    defer storage.removeTree(a, scratch) catch {};
    const bindir = try std.fs.path.join(a, &.{ scratch, "bin" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, bindir);
    const bash = try std.fs.path.join(a, &.{ bindir, "bash" });
    const marker = try std.fs.path.join(a, &.{ scratch, "bash-ran" });
    const module_sh = try std.fs.path.join(a, &.{ scratch, "module.sh" });
    const bash_fd = try sys.openat(fsx.cwd, bash, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    try sys.writeAll(bash_fd, "#!/bin/sh\nprintf bash > \"$EB_LOCAL_TEST_BASH_MARKER\"\nexit 97\n");
    sys.close(bash_fd);
    const prelude_fd = try sys.openat(fsx.cwd, module_sh, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(prelude_fd, "module() { return 0; }\n");
    sys.close(prelude_fd);
    const zbash = try a.dupeSentinel(u8, bash, 0);
    try std.testing.expect(linux.errno(linux.fchmodat(linux.AT.FDCWD, zbash.ptr, 0o755)) == .SUCCESS);

    var map: std.process.Environ.Map = .init(a);
    const tools = try std.fs.path.join(a, &.{ scratch, "tools" });
    try testscratch.linkTools(a, tools, testscratch.callerPath(), &.{ "bash", "env", "chmod" });
    const host = try std.fs.path.join(a, &.{ scratch, "host" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, host);
    const host_rustc = try std.fs.path.join(a, &.{ host, "rustc" });
    const host_guard = try std.fs.path.join(a, &.{ host, "eessi-arch-guard" });
    const host_fd = try sys.openat(fsx.cwd, host_rustc, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    try sys.writeAll(host_fd, "#!/bin/sh\nprintf '%s\\n' 'host: x86_64-unknown-linux-gnu'\n");
    sys.close(host_fd);
    const guard_fd = try sys.openat(fsx.cwd, host_guard, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    try sys.writeAll(guard_fd, "#!/bin/sh\nprintf 'export HOST_GUARD=1\\n'\n");
    sys.close(guard_fd);
    const zrustc = try a.dupeSentinel(u8, host_rustc, 0);
    const zguard = try a.dupeSentinel(u8, host_guard, 0);
    try std.testing.expect(linux.errno(linux.fchmodat(linux.AT.FDCWD, zrustc.ptr, 0o755)) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.fchmodat(linux.AT.FDCWD, zguard.ptr, 0o755)) == .SUCCESS);
    try map.put("PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ bindir, tools }));
    const isolated = map.get("PATH").?;
    try std.testing.expect((try proc.which(a, "rustc", host)) != null);
    try std.testing.expect((try proc.which(a, "eessi-arch-guard", host)) != null);
    try std.testing.expect((try proc.which(a, "rustc", isolated)) == null);
    try std.testing.expect((try proc.which(a, "eessi-arch-guard", isolated)) == null);
    const bash_found = (try proc.which(a, "bash", isolated)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(bash, bash_found);
    try map.put("EB_LOCAL_TEST_PRELUDE", module_sh);
    try map.put("EB_LOCAL_TEST_BASH_MARKER", marker);
    try map.put("LD_LIBRARY_PATH", "from-host");
    try map.put("LD_PRELOAD", "from-host");
    try map.put("LD_AUDIT", "from-host");
    try map.put("EESSI_CVMFS_REPO", scratch);
    const plan: Plan = .{
        .kind = .env,
        .strict = false,
        .pure = true,
        .load_extend = false,
        .stack_module = "EESSI/2026.06",
        .extend_module = "EESSI-extend",
        .install_var = "EESSI_USER_INSTALL",
        .prefix = scratch,
        .prefix_exists = false,
        .install_names = &.{},
        .eessi = &.{},
    };
    var status: u8 = 1;
    const env0 = apply(a, &map, plan, &status) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), status);
    try std.testing.expect(env0Has(env0, "EESSI_USER_INSTALL"));
    try std.testing.expect(!env0Has(env0, "LD_LIBRARY_PATH"));
    try std.testing.expect(!env0Has(env0, "LD_PRELOAD"));
    try std.testing.expect(!env0Has(env0, "LD_AUDIT"));
    if (fsx.statAt(fsx.cwd, marker, true)) |_| return error.TestUnexpectedResult else |_| {}
}

test "runSelf resolves a relative executable before the spawn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: std.process.Environ.Map = .init(a);
    try map.put("PATH", "/usr/bin:/bin");
    var b = launcher.builderFrom(a, &map);
    defer b.deinit();
    var s: S = .{ .a = a, .e = .{ .b = &b }, .self_exe = "true" };
    const ran = runSelf(&s, &.{"true"}) orelse return error.TestUnexpectedResult;
    defer ran.deinit(a);
    try std.testing.expect(s.self_exe.len > 0 and s.self_exe[0] == '/');
    try std.testing.expect(std.mem.endsWith(u8, s.self_exe, "/true"));
    try std.testing.expectEqual(@as(u32, 0), ran.term.code());
}

test "runSelf leaves a missing executable unstarted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: std.process.Environ.Map = .init(a);
    try map.put("PATH", "/usr/bin:/bin");
    var b = launcher.builderFrom(a, &map);
    defer b.deinit();
    var s: S = .{ .a = a, .e = .{ .b = &b }, .self_exe = "eb-local-no-such-exe" };
    try std.testing.expect(runSelf(&s, &.{"eb-local-no-such-exe"}) == null);
    try std.testing.expectEqualStrings("eb-local-no-such-exe", s.self_exe);
}

const fixture_text = "module() { return 0; }\n# LOADEDMODULES\n\texport EESSI_SOFTWARE_SUBDIR=x86_64/amd/zen2\n\texport EESSI_VERSION=2026.06\n";

const stub_text =
    \\#!/bin/sh
    \\if [ "$1" = "__static-shims" ]; then
    \\  printf '%s' "$EB_LOCAL_DEV_STATIC" > "$STUB_MARK"
    \\  exit 0
    \\fi
    \\if [ "$1" = "rpath-wrappers" ]; then
    \\  printf '%s\n' 'export RPATH_STUB=1'
    \\  exit 0
    \\fi
    \\exit 1
    \\
;

const gcc_text =
    \\#!/bin/sh
    \\if [ "$1" = "-print-file-name=libc.a" ]; then
    \\  printf '%s\n' /lib/libc.a
    \\fi
    \\exit 0
    \\
;

const Stage = struct {
    root: []const u8,
    bin: []const u8,
    cache: []const u8,
    prelude: []const u8,
    stub: []const u8,
    stub_mark: []const u8,
    bash_mark: []const u8,
    gcc: []const u8,
    zig: []const u8,
};

fn writeFile(path: []const u8, body: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
}

fn makeDir(path: []const u8) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, path);
    const rc = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o755);
    if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) return error.TestUnexpectedResult;
}

fn fileMissing(path: []const u8) bool {
    return if (fsx.statAt(fsx.cwd, path, true)) |_| false else |_| true;
}

fn captured(env0: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, env0, 0);
    while (it.next()) |ent| {
        if (ent.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, ent, '=') orelse continue;
        if (std.mem.eql(u8, ent[0..eq], name)) return ent[eq + 1 ..];
    }
    return null;
}

fn stageOf(a: Allocator, tag: []const u8) !Stage {
    const root = try testscratch.dir(a, tag);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const cache = try std.fs.path.join(a, &.{ root, "cache" });
    try makeDir(bin);
    try makeDir(cache);
    const stage: Stage = .{
        .root = root,
        .bin = bin,
        .cache = cache,
        .prelude = try std.fs.path.join(a, &.{ root, "module.sh" }),
        .stub = try std.fs.path.join(a, &.{ bin, "eb-local" }),
        .stub_mark = try std.fs.path.join(a, &.{ root, "stub-mark" }),
        .bash_mark = try std.fs.path.join(a, &.{ root, "bash-mark" }),
        .gcc = try std.fs.path.join(a, &.{ bin, "gcc" }),
        .zig = try std.fs.path.join(a, &.{ root, "zig" }),
    };
    try writeFile(stage.prelude, fixture_text);
    try writeFile(stage.stub, stub_text);
    try writeFile(stage.gcc, gcc_text);
    try writeFile(stage.zig, "");
    const bash = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf x >> {s}\nexit 0\n", .{stage.bash_mark});
    try writeFile(try std.fs.path.join(a, &.{ bin, "bash" }), bash);
    return stage;
}

fn mapOf(a: Allocator, stage: Stage, home: []const u8, xdg: bool) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(a);
    try map.put("PATH", stage.bin);
    try map.put("HOME", home);
    try map.put("TMPDIR", stage.root);
    if (xdg) try map.put("XDG_CACHE_HOME", stage.cache);
    try map.put("EB_LOCAL_TEST_PRELUDE", stage.prelude);
    try map.put("STUB_MARK", stage.stub_mark);
    try map.put("LOADEDMODULES", "Host/1.0");
    try map.put("LD_RUN_PATH", "/keep");
    return map;
}

fn devPlan(stage: Stage, mode: staticlink.Mode) Plan {
    return .{
        .kind = .dev,
        .strict = false,
        .pure = false,
        .load_extend = false,
        .stack_module = "EESSI/2026.06",
        .extend_module = "EESSI-extend",
        .install_var = "EESSI_USER_INSTALL",
        .prefix = stage.root,
        .prefix_exists = false,
        .install_names = &.{},
        .eessi = &.{},
        .mode = mode,
        .self_exe = stage.stub,
        .buildenv_chosen = true,
        .dev_buildenv = "buildenv/default-foss-2026.1",
        .musl_zig = stage.zig,
    };
}

fn lockedPlan(stage: Stage, cpu: []const u8, version: []const u8) Plan {
    return .{
        .kind = .locked,
        .strict = false,
        .pure = true,
        .load_extend = false,
        .stack_module = "EESSI/2026.06",
        .extend_module = "EESSI-extend",
        .install_var = "EESSI_USER_INSTALL",
        .prefix = stage.root,
        .prefix_exists = false,
        .install_names = &.{},
        .eessi = &.{},
        .mode = .off,
        .self_exe = stage.stub,
        .lock_cpu = cpu,
        .lock_version = version,
        .lock_mods = &.{"Demo/1.0"},
    };
}

fn applyMap(a: Allocator, map: *std.process.Environ.Map, plan: Plan) struct { status: u8, env0: ?[]const u8 } {
    var status: u8 = 1;
    const env0 = apply(a, map, plan, &status);
    return .{ .status = status, .env0 = env0 };
}

test "devlock static cache refusal changes no name and starts no bash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "static-cache");
    var map = try mapOf(a, stage, "rel", false);
    const got = applyMap(a, &map, devPlan(stage, .exec));
    try std.testing.expectEqual(@as(u8, 2), got.status);
    try std.testing.expect(got.env0 == null);
    try std.testing.expect(fileMissing(stage.stub_mark));
    try std.testing.expect(fileMissing(stage.bash_mark));
    try std.testing.expectEqualStrings("Host/1.0", map.get("LOADEDMODULES").?);
    try std.testing.expectEqualStrings("/keep", map.get("LD_RUN_PATH").?);
}

test "devlock static exec exports the real compiler and drops the run path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "static-exec");
    var map = try mapOf(a, stage, stage.root, true);
    const got = applyMap(a, &map, devPlan(stage, .exec));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), got.status);
    try std.testing.expectEqualStrings("exec", captured(env0, "EB_LOCAL_DEV_STATIC").?);
    try std.testing.expectEqualStrings(stage.gcc, captured(env0, "CC").?);
    try std.testing.expectEqualStrings("-static", captured(env0, "LDFLAGS").?);
    try std.testing.expectEqualStrings("pkg-config --static", captured(env0, "PKG_CONFIG").?);
    try std.testing.expect(captured(env0, "LD_RUN_PATH") == null);
    const cmake = captured(env0, "CMAKE_ARGS").?;
    try std.testing.expect(std.mem.indexOf(u8, cmake, "-DCMAKE_SKIP_RPATH=ON") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmake, "-DBUILD_SHARED_LIBS=OFF") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmake, "-DCMAKE_EXE_LINKER_FLAGS=-static") != null);
    const dir = try std.fmt.allocPrint(a, "{s}/eb-local/static-exec:", .{stage.cache});
    try std.testing.expect(std.mem.startsWith(u8, captured(env0, "PATH").?, dir));
    const opened = try fsx.openRegular(fsx.cwd, stage.stub_mark, false);
    defer sys.close(opened.fd);
    try std.testing.expectEqualStrings("exec", try fsx.readAll(a, opened.fd, 64));
    try std.testing.expect(fileMissing(stage.bash_mark));
}

test "devlock static exec runs a gcc on a relative PATH entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "static-rel");
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const rel = try std.fs.path.relativeAlloc(a, cwd, null, cwd, stage.bin);
    try std.testing.expect(rel.len > 0 and rel[0] != '/');
    var map = try mapOf(a, stage, stage.root, true);
    try map.put("PATH", rel);
    const got = applyMap(a, &map, devPlan(stage, .exec));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), got.status);
    const cc = try std.fs.path.join(a, &.{ rel, "gcc" });
    try std.testing.expectEqualStrings(cc, captured(env0, "CC").?);
    try std.testing.expectEqualStrings("exec", captured(env0, "EB_LOCAL_DEV_STATIC").?);
}

test "devlock static pie keeps a flag that is already present" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "static-pie");
    var map = try mapOf(a, stage, stage.root, true);
    try map.put("CFLAGS", "-fPIE");
    try map.put("LDFLAGS", "-static-pie");
    const got = applyMap(a, &map, devPlan(stage, .pie));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), got.status);
    try std.testing.expectEqualStrings("pie", captured(env0, "EB_LOCAL_DEV_STATIC").?);
    try std.testing.expectEqualStrings("-fPIE", captured(env0, "CFLAGS").?);
    try std.testing.expectEqualStrings("-static-pie", captured(env0, "LDFLAGS").?);
    try std.testing.expectEqualStrings(stage.gcc, captured(env0, "CC").?);
    try std.testing.expect(captured(env0, "LD_RUN_PATH") == null);
    try std.testing.expect(fileMissing(stage.bash_mark));
}

test "devlock static musl names zig and a musl target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "static-musl");
    var map = try mapOf(a, stage, stage.root, true);
    const got = applyMap(a, &map, devPlan(stage, .musl));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), got.status);
    var machine_buf: [64]u8 = undefined;
    const spec = staticlink.targetCpu(launcher.machine(&machine_buf));
    const suffix = if (spec.mcpu.len > 0) try std.fmt.allocPrint(a, " -mcpu={s}", .{spec.mcpu}) else "";
    const cc = try std.fmt.allocPrint(a, "{s} cc -target {s}-linux-musl{s} -static", .{ stage.zig, spec.arch, suffix });
    const cxx = try std.fmt.allocPrint(a, "{s} c++ -target {s}-linux-musl{s} -static", .{ stage.zig, spec.arch, suffix });
    try std.testing.expectEqualStrings("musl", captured(env0, "EB_LOCAL_DEV_STATIC").?);
    try std.testing.expectEqualStrings(stage.zig, captured(env0, "EB_LOCAL_DEV_ZIG").?);
    try std.testing.expectEqualStrings(cc, captured(env0, "CC").?);
    try std.testing.expectEqualStrings(cxx, captured(env0, "CXX").?);
    try std.testing.expect(captured(env0, "LINKER") == null);
    try std.testing.expect(captured(env0, "LD_RUN_PATH") == null);
    const cmake = captured(env0, "CMAKE_ARGS").?;
    try std.testing.expect(std.mem.indexOf(u8, cmake, "-DBUILD_SHARED_LIBS=OFF") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmake, "-DCMAKE_EXE_LINKER_FLAGS=") == null);
    try std.testing.expect(fileMissing(stage.bash_mark));
}

test "devlock static family refusal writes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "static-family");
    var map = try mapOf(a, stage, stage.root, true);
    try map.put("EBROOTLLVMMINCOMPILERS", "/opt/llvm");
    const got = applyMap(a, &map, devPlan(stage, .exec));
    try std.testing.expectEqual(@as(u8, 2), got.status);
    try std.testing.expect(got.env0 == null);
    try std.testing.expect(fileMissing(stage.bash_mark));
    try std.testing.expectEqualStrings("/keep", map.get("LD_RUN_PATH").?);
}

test "devlock locked cpu mismatch loads none of the lock modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "lock-cpu");
    var map = try mapOf(a, stage, stage.root, true);
    const got = applyMap(a, &map, lockedPlan(stage, "x86_64/generic", "2026.06"));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), got.status);
    try std.testing.expectEqualStrings("EESSI/2026.06", captured(env0, "LOADEDMODULES").?);
    try std.testing.expect(captured(env0, "RPATH_STUB") == null);
    try std.testing.expect(fileMissing(stage.bash_mark));
}

test "devlock locked version mismatch loads none of the lock modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "lock-ver");
    var map = try mapOf(a, stage, stage.root, true);
    const got = applyMap(a, &map, lockedPlan(stage, "x86_64/amd/zen2", "2025.06"));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), got.status);
    try std.testing.expectEqualStrings("EESSI/2026.06", captured(env0, "LOADEDMODULES").?);
    try std.testing.expect(captured(env0, "RPATH_STUB") == null);
    try std.testing.expect(fileMissing(stage.bash_mark));
}

test "devlock locked match loads the named modules and an empty version still loads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "lock-match");
    var map = try mapOf(a, stage, stage.root, true);
    const matched = applyMap(a, &map, lockedPlan(stage, "x86_64/amd/zen2", "2026.06"));
    const env0 = matched.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), matched.status);
    try std.testing.expectEqualStrings("EESSI/2026.06:Demo/1.0", captured(env0, "LOADEDMODULES").?);
    try std.testing.expect(std.mem.indexOf(u8, captured(env0, "LOADEDMODULES").?, "Host/1.0") == null);
    try std.testing.expectEqualStrings("1", captured(env0, "RPATH_STUB").?);
    const prefix = try std.fmt.allocPrint(a, "{s}/dev/2026.06/x86_64/amd/zen2", .{stage.root});
    try std.testing.expectEqualStrings(prefix, captured(env0, "EB_LOCAL_DEV_PREFIX").?);
    try std.testing.expect(fileMissing(stage.bash_mark));

    var again = try mapOf(a, stage, stage.root, true);
    const empty = applyMap(a, &again, lockedPlan(stage, "x86_64/amd/zen2", ""));
    const env1 = empty.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), empty.status);
    try std.testing.expectEqualStrings("EESSI/2026.06:Demo/1.0", captured(env1, "LOADEDMODULES").?);
}

fn readSmall(a: Allocator, path: []const u8) ![]u8 {
    const opened = try fsx.openRegular(fsx.cwd, path, false);
    defer sys.close(opened.fd);
    return fsx.readAll(a, opened.fd, 1 << 16);
}

test "python and node guards still apply when the dev prefix is a path list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "lang-colon");
    var map = try mapOf(a, stage, stage.root, true);
    try map.put("EESSI_ACCELERATOR_TARGET", "gpu:x");
    try map.put("EBROOTNODEJS", "/stack/node js");
    try map.put("EBROOTGHC", "/stack/ghc");
    try map.put("LIBRARY_PATH", "/stack/lib");
    try map.put("C_INCLUDE_PATH", "/stack/include");
    const got = applyMap(a, &map, devPlan(stage, .off));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    const prefix = try std.fmt.allocPrint(a, "{s}/dev/2026.06/x86_64/amd/zen2/gpu:x", .{stage.root});
    try std.testing.expectEqualStrings(prefix, captured(env0, "EB_LOCAL_DEV_PREFIX").?);
    try std.testing.expectEqualStrings("1", captured(env0, "PYTHONNOUSERSITE").?);
    try std.testing.expectEqualStrings("only-system", captured(env0, "UV_PYTHON_PREFERENCE").?);
    try std.testing.expectEqualStrings("never", captured(env0, "UV_PYTHON_DOWNLOADS").?);
    try std.testing.expectEqualStrings("/stack/node js", captured(env0, "npm_package_config_node_gyp_nodedir").?);
    try std.testing.expect(captured(env0, "JULIA_DEPOT_PATH") == null);
    try std.testing.expect(captured(env0, "PYTHONUSERBASE") == null);
    try std.testing.expect(captured(env0, "CABAL_CONFIG") == null);
    const cabal = try std.fmt.allocPrint(a, "{s}/cabal/config", .{prefix});
    try std.testing.expect(fileMissing(cabal));

    var kept = try mapOf(a, stage, stage.root, true);
    try kept.put("EESSI_ACCELERATOR_TARGET", "gpu:x");
    try kept.put("PYTHONNOUSERSITE", "mine");
    try kept.put("UV_PYTHON_PREFERENCE", "managed");
    try kept.put("UV_PYTHON_DOWNLOADS", "automatic");
    try kept.put("EBROOTNODEJS", "/stack/nodejs");
    try kept.put("npm_package_config_node_gyp_nodedir", "/mine");
    const again = applyMap(a, &kept, devPlan(stage, .off));
    const env1 = again.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(prefix, captured(env1, "EB_LOCAL_DEV_PREFIX").?);
    try std.testing.expectEqualStrings("mine", captured(env1, "PYTHONNOUSERSITE").?);
    try std.testing.expectEqualStrings("managed", captured(env1, "UV_PYTHON_PREFERENCE").?);
    try std.testing.expectEqualStrings("automatic", captured(env1, "UV_PYTHON_DOWNLOADS").?);
    try std.testing.expectEqualStrings("/mine", captured(env1, "npm_package_config_node_gyp_nodedir").?);
}

test "dev sets the python and uv guards only when they are unset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "lang-guards");
    var map = try mapOf(a, stage, stage.root, true);
    const got = applyMap(a, &map, devPlan(stage, .off));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("1", captured(env0, "PYTHONNOUSERSITE").?);
    try std.testing.expectEqualStrings("only-system", captured(env0, "UV_PYTHON_PREFERENCE").?);
    try std.testing.expectEqualStrings("never", captured(env0, "UV_PYTHON_DOWNLOADS").?);
    try std.testing.expect(captured(env0, "npm_package_config_node_gyp_nodedir") == null);
    try std.testing.expect(captured(env0, "CABAL_CONFIG") == null);
    const cabal = try std.fmt.allocPrint(a, "{s}/dev/2026.06/x86_64/amd/zen2/cabal/config", .{stage.root});
    try std.testing.expect(fileMissing(cabal));

    var kept = try mapOf(a, stage, stage.root, true);
    try kept.put("PYTHONNOUSERSITE", "");
    try kept.put("UV_PYTHON_PREFERENCE", "managed");
    try kept.put("UV_PYTHON_DOWNLOADS", "automatic");
    const again = applyMap(a, &kept, devPlan(stage, .off));
    const env1 = again.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("", captured(env1, "PYTHONNOUSERSITE").?);
    try std.testing.expectEqualStrings("managed", captured(env1, "UV_PYTHON_PREFERENCE").?);
    try std.testing.expectEqualStrings("automatic", captured(env1, "UV_PYTHON_DOWNLOADS").?);
}

test "dev names the node-gyp headers when Node.js is loaded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "lang-node");
    var map = try mapOf(a, stage, stage.root, true);
    try map.put("EBROOTNODEJS", "/stack/nodejs");
    const got = applyMap(a, &map, devPlan(stage, .off));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/stack/nodejs", captured(env0, "npm_package_config_node_gyp_nodedir").?);

    var kept = try mapOf(a, stage, stage.root, true);
    try kept.put("EBROOTNODEJS", "/stack/nodejs");
    try kept.put("npm_package_config_node_gyp_nodedir", "/mine");
    const again = applyMap(a, &kept, lockedPlan(stage, "x86_64/amd/zen2", ""));
    const env1 = again.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/mine", captured(env1, "npm_package_config_node_gyp_nodedir").?);

    var blank = try mapOf(a, stage, stage.root, true);
    try blank.put("EBROOTNODEJS", "");
    const empty = applyMap(a, &blank, devPlan(stage, .off));
    const env2 = empty.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expect(captured(env2, "npm_package_config_node_gyp_nodedir") == null);

    var spaced = try mapOf(a, stage, stage.root, true);
    try spaced.put("EBROOTNODEJS", "/stack/node js");
    const wide = applyMap(a, &spaced, devPlan(stage, .off));
    const env3 = wide.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/stack/node js", captured(env3, "npm_package_config_node_gyp_nodedir").?);
}

test "dev writes the cabal config when GHC is loaded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "lang-cabal");
    var map = try mapOf(a, stage, stage.root, true);
    try map.put("EBROOTGHC", "/stack/ghc");
    try map.put("LIBRARY_PATH", "/stack/lib::/stack/my lib");
    try map.put("C_INCLUDE_PATH", "/stack/include");
    const got = applyMap(a, &map, devPlan(stage, .off));
    const env0 = got.env0 orelse return error.TestUnexpectedResult;
    const want = try std.fmt.allocPrint(a, "{s}/dev/2026.06/x86_64/amd/zen2/cabal/config", .{stage.root});
    try std.testing.expectEqualStrings(want, captured(env0, "CABAL_CONFIG").?);
    const body = try readSmall(a, want);
    try std.testing.expectEqualStrings("extra-lib-dirs: \"/stack/lib\" \"/stack/my lib\"\nextra-include-dirs: \"/stack/include\"\nprogram-default-options\n  ghc-options: -pgmc gcc -pgml gcc\n", body);

    var kept = try mapOf(a, stage, stage.root, true);
    try kept.put("EBROOTGHC", "/stack/ghc");
    try kept.put("CABAL_CONFIG", "/mine/cabal");
    const again = applyMap(a, &kept, devPlan(stage, .off));
    const env1 = again.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/mine/cabal", captured(env1, "CABAL_CONFIG").?);

    var blank_ghc = try mapOf(a, stage, stage.root, true);
    try blank_ghc.put("EBROOTGHC", "");
    const no_ghc = applyMap(a, &blank_ghc, devPlan(stage, .off));
    const env2 = no_ghc.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expect(captured(env2, "CABAL_CONFIG") == null);

    var blank_cfg = try mapOf(a, stage, stage.root, true);
    try blank_cfg.put("EBROOTGHC", "/stack/ghc");
    try blank_cfg.put("CABAL_CONFIG", "");
    const kept_empty = applyMap(a, &blank_cfg, devPlan(stage, .off));
    const env3 = kept_empty.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("", captured(env3, "CABAL_CONFIG").?);
}

test "dev scrubs foreign prefixes only when build.clear_foreign_prefixes is on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage = try stageOf(a, "lang-scrub");
    const inside = try std.fmt.allocPrint(a, "{s}/python-libs", .{stage.root});
    const mixed = try std.fmt.allocPrint(a, "/opt/host/python:{s}", .{inside});

    var off = try mapOf(a, stage, stage.root, true);
    try off.put("PYTHONPATH", mixed);
    try off.put("JULIA_DEPOT_PATH", "/opt/host/julia");
    try off.put("CC", "/opt/host/cc");
    try off.put("R_LIBS_SITE", "/opt/host/r");
    try off.put("R_LIBS_A.B", "/opt/host/r");
    const kept = applyMap(a, &off, devPlan(stage, .off));
    const env0 = kept.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(mixed, captured(env0, "PYTHONPATH").?);
    try std.testing.expectEqualStrings("/opt/host/julia", captured(env0, "JULIA_DEPOT_PATH").?);
    try std.testing.expectEqualStrings("/opt/host/cc", captured(env0, "CC").?);
    try std.testing.expectEqualStrings("/opt/host/r", captured(env0, "R_LIBS_SITE").?);
    try std.testing.expectEqualStrings("/opt/host/r", captured(env0, "R_LIBS_A.B").?);

    var on = try mapOf(a, stage, stage.root, true);
    try on.put("PYTHONPATH", mixed);
    try on.put("JULIA_DEPOT_PATH", "/opt/host/julia");
    try on.put("CC", "/opt/host/cc");
    try on.put("R_LIBS_SITE", "/opt/host/r");
    try on.put("R_LIBS_A.B", "/opt/host/r");
    var plan = devPlan(stage, .off);
    plan.clear_foreign = true;
    const scrubbed = applyMap(a, &on, plan);
    const env1 = scrubbed.env0 orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(inside, captured(env1, "PYTHONPATH").?);
    const depot = try std.fmt.allocPrint(a, "{s}/dev/2026.06/x86_64/amd/zen2/julia:", .{stage.root});
    try std.testing.expectEqualStrings(depot, captured(env1, "JULIA_DEPOT_PATH").?);
    try std.testing.expect(captured(env1, "CC") == null);
    try std.testing.expect(captured(env1, "R_LIBS_SITE") == null);
    try std.testing.expectEqualStrings("/opt/host/r", captured(env1, "R_LIBS_A.B").?);
}

test "cabal config skips entries it cannot quote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try cabalConfig(a, "/a:\"/b:/c", "");
    try std.testing.expectEqualStrings("extra-lib-dirs: \"/a\" \"/c\"\nextra-include-dirs:\nprogram-default-options\n  ghc-options: -pgmc gcc -pgml gcc\n", body);
    const skipped = try cabalConfig(a, "/ok:/bad\\dir:/has\nline", "");
    try std.testing.expectEqualStrings("extra-lib-dirs: \"/ok\"\nextra-include-dirs:\nprogram-default-options\n  ghc-options: -pgmc gcc -pgml gcc\n", skipped);
    try std.testing.expect(!devPrefixUsable(""));
    try std.testing.expect(!devPrefixUsable("rel"));
    try std.testing.expect(!devPrefixUsable("/a:/b"));
    try std.testing.expect(devPrefixUsable("/a b"));
}
