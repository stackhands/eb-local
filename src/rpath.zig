//! RPATH wrappers for compilers that have no build environment module.
//! `eb-local dev` falls back to them when the loaded compiler family has no
//! buildenv installed, so a program still records the library directory of
//! every module it links against, as EasyBuild's own wrappers do, instead
//! of linking without run paths and needing LD_LIBRARY_PATH.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const storage = @import("storage.zig");
const testscratch = @import("testscratch.zig");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;

/// The commands wrapped when they are on PATH: compiler drivers, then
/// linkers. MPI wrappers call these by name, so they are covered too.
pub const names = [_][]const u8{
    "gcc",    "g++",  "c++", "cc",  "gfortran", "clang",     "clang++", "flang",  "flang-new",
    "icx",    "icpx", "ifx", "nvc", "nvc++",    "nvfortran", "ld",      "ld.bfd", "ld.gold",
    "ld.lld",
};

/// The compilers that find their linker themselves, so a wrapped `ld` on
/// PATH never sees their links, and the linker of theirs that EasyBuild's
/// GCC build environment does not wrap. A program they link has run paths
/// only when they are wrapped themselves.
pub const self_linking = [_][]const u8{ "clang", "clang++", "flang", "flang-new", "ld.lld" };

/// A directory holding this file is skipped when a wrapper looks for the
/// command it stands in for, so wrappers never call each other.
pub const marker = ".eb-local-rpath";

/// One native wrapper for every name: `eb-local` installs symlinks to itself
/// under `~/.cache/eb-local/rpath-<hash>/<name>` and dispatches by `argv[0]`
/// (or explicit `__rpath-wrap <name> -- <args...>`) without spawning any shell
/// or `xargs`.
///
/// It runs the next command of its own name on PATH. An empty entry is the
/// current directory, including the one a trailing colon names, as execvp
/// searches. When that command links, it adds a run path for each absolute
/// library directory named with -L or by the absolute path of an existing
/// `lib*.so` file, and for a compiler driver for each LIBRARY_PATH entry,
/// which EESSI's modules set and the driver passes to the linker; system and
/// compatibility-layer directories are left out, as the loader finds those
/// itself, and so are stub directories (`stubs/lib64` of a CUDA toolkit): a
/// stub is for the link only, and one on the run path is loaded in place of
/// the driver's library. Other `.so` names are commonly runtime-loaded
/// plugins, not link inputs that create a DT_NEEDED entry, so they are not
/// inferred here. The arguments of a response file, @FILE, count as arguments
/// of the command: Meson and CMake put a long link line in one, expanded in
/// Zig with GNU libiberty buildargv quoting rules. --disable-new-dtags writes
/// RPATH rather than RUNPATH, so LD_LIBRARY_PATH cannot override it, as in
/// EasyBuild.
const wrapper_abi_tag = "eb-local-rpath-native-v1";

/// True when `name` is one of the wrapped compiler or linker names.
pub fn isWrapperName(name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// The resolved target executable, cleaned `PATH`, and rewritten `argv` for one
/// RPATH wrapper invocation.
pub const WrapPlan = struct {
    real: []const u8,
    clean_path: ?[]const u8,
    argv: []const []const u8,
};

/// Errors returned while planning an RPATH wrapper invocation.
pub const WrapError = error{NotFound} || Allocator.Error;

fn normalizeDir(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var prev_slash = false;
    for (raw) |c| {
        if (c == '/') {
            if (prev_slash) continue;
            prev_slash = true;
        } else {
            prev_slash = false;
        }
        try out.append(a, c);
    }
    while (out.items.len > 1 and out.items[out.items.len - 1] == '/') {
        _ = out.pop();
    }
    return out.toOwnedSlice(a);
}

fn isStubDir(d: []const u8) bool {
    const suffixes = [_][]const u8{
        "/stubs",
        "/stubs/lib",
        "/stubs/lib64",
        "/lib/stubs",
        "/lib64/stubs",
    };
    for (suffixes) |s| {
        if (std.mem.endsWith(u8, d, s)) return true;
    }
    return false;
}

fn dropStubs(a: Allocator, list: []const u8) Allocator.Error!struct { kept: []const u8, dropped: bool } {
    var kept: std.ArrayList(u8) = .empty;
    var dropped = false;
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |e| {
        const norm = try normalizeDir(a, e);
        if (isStubDir(norm)) {
            dropped = true;
            continue;
        }
        if (kept.items.len > 0) try kept.append(a, ':');
        try kept.appendSlice(a, e);
    }
    return .{ .kept = try kept.toOwnedSlice(a), .dropped = dropped };
}

fn isLibSoName(base: []const u8) bool {
    if (!std.mem.startsWith(u8, base, "lib")) return false;
    if (std.mem.endsWith(u8, base, ".so")) return true;
    if (std.mem.indexOf(u8, base, ".so.")) |idx| {
        const rest = base[idx + 4 ..];
        return rest.len > 0 and std.ascii.isDigit(rest[0]);
    }
    return false;
}

fn isNonLinkingFlag(word: []const u8, linker: bool) bool {
    if (!linker) {
        const compiler_only = [_][]const u8{
            "-c",            "-S",        "-E",           "-M",           "-MM",
            "-fsyntax-only", "--analyze", "--precompile", "--preprocess", "-emit-ast",
            "-emit-pch",
        };
        for (compiler_only) |f| if (std.mem.eql(u8, word, f)) return true;
    } else if (std.mem.eql(u8, word, "-i")) {
        return true;
    }
    const common_flags = [_][]const u8{
        "-r",            "-Ur",         "--relocatable",      "-help",
        "--help-hidden", "--help-list", "--help-list-hidden", "-version",
        "--version",     "-qversion",   "-dumpversion",       "-dumpfullversion",
        "-dumpmachine",  "-###",
    };
    for (common_flags) |f| if (std.mem.eql(u8, word, f)) return true;
    return std.mem.startsWith(u8, word, "-print-") or std.mem.startsWith(u8, word, "--print-");
}

fn isInfoOnlyFlag(word: []const u8) bool {
    const exact = [_][]const u8{
        "-v",     "-V",           "--version",        "-qversion",
        "--help", "-dumpversion", "-dumpfullversion", "-dumpmachine",
        "-###",
    };
    for (exact) |f| if (std.mem.eql(u8, word, f)) return true;
    return std.mem.startsWith(u8, word, "--help=") or
        std.mem.startsWith(u8, word, "-print-") or
        std.mem.startsWith(u8, word, "--print-");
}

fn isSystemDir(d: []const u8) bool {
    return std.mem.eql(u8, d, "/lib") or std.mem.startsWith(u8, d, "/lib/") or
        std.mem.eql(u8, d, "/lib64") or std.mem.startsWith(u8, d, "/lib64/") or
        std.mem.eql(u8, d, "/usr") or std.mem.startsWith(u8, d, "/usr/");
}

fn isExecutableFile(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    if (!st.isReg()) return false;
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, path) catch return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, zp.ptr, linux.X_OK, 0)) == .SUCCESS;
}

/// Plan one wrapper invocation: locate the real tool after skipping `.eb-local-rpath`
/// directories, strip wrapper directories from `PATH`, strip CUDA/driver stub
/// directories from explicit run-path flags, and infer `-Wl,-rpath,...` / `-rpath`
/// flags when linking.
pub fn planWrap(
    a: Allocator,
    name: []const u8,
    raw_args: []const []const u8,
    path_env: ?[]const u8,
    library_path: ?[]const u8,
    eprefix_raw: ?[]const u8,
) WrapError!WrapPlan {
    const search_path = path_env orelse "/bin:/usr/bin";
    var clean_buf: std.ArrayList(u8) = .empty;
    var have_clean = false;
    var real: ?[]const u8 = null;

    var pit = std.mem.splitScalar(u8, search_path, ':');
    while (pit.next()) |raw_d| {
        const d = if (raw_d.len == 0) "." else raw_d;
        const m = try std.fs.path.join(a, &.{ d, marker });
        if (fsx.statAt(fsx.cwd, m, false)) |_| {
            continue;
        } else |_| {}
        if (have_clean) {
            try clean_buf.append(a, ':');
        } else {
            have_clean = true;
        }
        try clean_buf.appendSlice(a, raw_d);
        if (real == null) {
            const candidate = try std.fs.path.join(a, &.{ d, name });
            if (isExecutableFile(candidate)) real = candidate;
        }
    }
    const real_exe = real orelse return error.NotFound;
    const clean_path: ?[]const u8 = if (path_env != null) try clean_buf.toOwnedSlice(a) else null;

    const linker = std.mem.eql(u8, name, "ld") or std.mem.startsWith(u8, name, "ld.");
    var link = raw_args.len > 0;
    var info_only = true;
    var want_dir = false;
    var dirs: std.ArrayList([]const u8) = .empty;

    const Scanner = struct {
        fn scan(
            alloc: Allocator,
            word: []const u8,
            is_linker: bool,
            link_p: *bool,
            info_p: *bool,
            want_p: *bool,
            dirs_p: *std.ArrayList([]const u8),
        ) Allocator.Error!void {
            if (want_p.*) {
                try dirs_p.append(alloc, word);
                want_p.* = false;
                return;
            }
            if (isNonLinkingFlag(word, is_linker)) {
                link_p.* = false;
            } else if (std.mem.eql(u8, word, "-L") or std.mem.eql(u8, word, "--library-path")) {
                want_p.* = true;
            } else if (std.mem.startsWith(u8, word, "-L") and word.len > 2) {
                try dirs_p.append(alloc, word[2..]);
            } else if (std.mem.startsWith(u8, word, "--library-path=")) {
                try dirs_p.append(alloc, word["--library-path=".len..]);
            } else if (word.len >= 2 and word[0] == '/') {
                const base = std.fs.path.basename(word);
                if (isLibSoName(base)) {
                    if (fsx.statAt(fsx.cwd, word, true)) |st| {
                        if (st.isReg()) {
                            if (std.fs.path.dirname(word)) |parent| {
                                try dirs_p.append(alloc, parent);
                            }
                        }
                    } else |_| {}
                }
            }
            if (!isInfoOnlyFlag(word)) info_p.* = false;
        }
    };

    for (raw_args) |arg| {
        if (arg.len >= 2 and arg[0] == '@') {
            const rsp_path = arg[1..];
            const readable = if (fsx.statAt(fsx.cwd, rsp_path, true)) |st| st.isReg() else |_| false;
            if (readable) {
                if (expandAtFiles(a, &.{arg})) |words| {
                    info_only = false;
                    for (words) |w| try Scanner.scan(a, w, linker, &link, &info_only, &want_dir, &dirs);
                    continue;
                } else |_| {}
            }
        }
        try Scanner.scan(a, arg, linker, &link, &info_only, &want_dir, &dirs);
    }

    if (info_only) link = false;
    if (!link) {
        var out_argv: std.ArrayList([]const u8) = .empty;
        try out_argv.append(a, real_exe);
        try out_argv.appendSlice(a, raw_args);
        return .{ .real = real_exe, .clean_path = clean_path, .argv = try out_argv.toOwnedSlice(a) };
    }

    var filtered: std.ArrayList([]const u8) = .empty;
    var rpath_next = false;
    for (raw_args) |arg| {
        if (rpath_next) {
            rpath_next = false;
            const has_wl = !linker and std.mem.startsWith(u8, arg, "-Wl,");
            const v = if (linker) arg else if (has_wl) arg[4..] else arg;
            if ((linker or has_wl) and std.mem.indexOfScalar(u8, v, ',') == null) {
                const res = try dropStubs(a, v);
                if (res.dropped) {
                    if (res.kept.len == 0) {
                        if (filtered.items.len > 0) _ = filtered.pop();
                        continue;
                    }
                    const replacement = if (linker) res.kept else try std.fmt.allocPrint(a, "-Wl,{s}", .{res.kept});
                    try filtered.append(a, replacement);
                    continue;
                }
            }
            try filtered.append(a, arg);
            continue;
        }
        if ((!linker and (std.mem.eql(u8, arg, "-Wl,-rpath") or std.mem.eql(u8, arg, "-Wl,--rpath"))) or
            (linker and (std.mem.eql(u8, arg, "-rpath") or std.mem.eql(u8, arg, "--rpath"))))
        {
            rpath_next = true;
            try filtered.append(a, arg);
            continue;
        }
        var opt: ?[]const u8 = null;
        var val: []const u8 = "";
        if (!linker) {
            if (std.mem.startsWith(u8, arg, "-Wl,-rpath,")) {
                opt = "-Wl,-rpath,";
                val = arg["-Wl,-rpath,".len..];
            } else if (std.mem.startsWith(u8, arg, "-Wl,--rpath,")) {
                opt = "-Wl,--rpath,";
                val = arg["-Wl,--rpath,".len..];
            } else if (std.mem.startsWith(u8, arg, "-Wl,-rpath=")) {
                opt = "-Wl,-rpath=";
                val = arg["-Wl,-rpath=".len..];
            } else if (std.mem.startsWith(u8, arg, "-Wl,--rpath=")) {
                opt = "-Wl,--rpath=";
                val = arg["-Wl,--rpath=".len..];
            }
        } else {
            if (std.mem.startsWith(u8, arg, "-rpath=")) {
                opt = "-rpath=";
                val = arg["-rpath=".len..];
            } else if (std.mem.startsWith(u8, arg, "--rpath=")) {
                opt = "--rpath=";
                val = arg["--rpath=".len..];
            }
        }
        if (opt) |prefix| {
            if (std.mem.indexOfScalar(u8, val, ',') == null) {
                const res = try dropStubs(a, val);
                if (res.dropped) {
                    if (res.kept.len > 0) {
                        try filtered.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, res.kept }));
                    }
                    continue;
                }
            }
        }
        try filtered.append(a, arg);
    }

    if (!linker) {
        if (nonEmpty(library_path)) |lp| {
            var lit = std.mem.splitScalar(u8, lp, ':');
            while (lit.next()) |ldir| try dirs.append(a, ldir);
        }
    }

    const eprefix = if (nonEmpty(eprefix_raw)) |ep| try normalizeDir(a, ep) else "";
    var seen = std.StringHashMap(void).init(a);
    var extra: std.ArrayList([]const u8) = .empty;
    for (dirs.items) |raw_dir| {
        const d = try normalizeDir(a, raw_dir);
        if (d.len < 2 or d[0] != '/') continue;
        if (std.mem.indexOfAny(u8, d, ",:") != null) continue;
        if (isSystemDir(d)) continue;
        if (isStubDir(d)) continue;
        if (eprefix.len > 0) {
            if (std.mem.eql(u8, d, eprefix)) continue;
            if (std.mem.startsWith(u8, d, eprefix) and d.len > eprefix.len and d[eprefix.len] == '/') continue;
        }
        if (seen.contains(d)) continue;
        try seen.put(d, {});
        if (linker) {
            try extra.append(a, "-rpath");
            try extra.append(a, d);
        } else {
            try extra.append(a, try std.fmt.allocPrint(a, "-Wl,-rpath,{s}", .{d}));
        }
    }
    if (linker) {
        try extra.append(a, "--disable-new-dtags");
    } else {
        try extra.append(a, "-Wl,--disable-new-dtags");
    }

    var out_argv: std.ArrayList([]const u8) = .empty;
    try out_argv.append(a, real_exe);
    try out_argv.appendSlice(a, filtered.items);
    try out_argv.appendSlice(a, extra.items);
    return .{ .real = real_exe, .clean_path = clean_path, .argv = try out_argv.toOwnedSlice(a) };
}

/// Execute the wrapped compiler or linker directly via `execve`, never returning
/// on success. Returns 127 when the real executable cannot be found or exec'd.
pub fn execWrap(
    a: Allocator,
    env: *const std.process.Environ.Map,
    name: []const u8,
    raw_args: []const []const u8,
) u8 {
    const plan = planWrap(
        a,
        name,
        raw_args,
        env.get("PATH"),
        env.get("LIBRARY_PATH"),
        env.get("EESSI_EPREFIX"),
    ) catch |err| switch (err) {
        error.NotFound => {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "eb-local RPATH wrapper: no {s} on PATH after the wrappers\n", .{name}) catch "eb-local RPATH wrapper: tool not found\n";
            sys.writeAll(linux.STDERR_FILENO, msg) catch {};
            return 127;
        },
        error.OutOfMemory => {
            sys.writeAll(linux.STDERR_FILENO, "eb-local RPATH wrapper: out of memory\n") catch {};
            return 127;
        },
    };

    var envb: common.env.Builder = .init(a);
    var eit = env.iterator();
    while (eit.next()) |entry| {
        envb.set(entry.key_ptr.*, entry.value_ptr.*) catch return 127;
    }
    if (plan.clean_path) |cp| envb.set("PATH", cp) catch return 127;
    const envp = envb.envp() catch return 127;

    var exe_z: [sys.path_max:0]u8 = undefined;
    const exe_zp = sys.z(&exe_z, plan.real) catch return 127;
    const argv_z = a.allocSentinel(?[*:0]const u8, plan.argv.len, null) catch return 127;
    for (plan.argv, 0..) |w, i| {
        const dup = a.allocSentinel(u8, w.len, 0) catch return 127;
        @memcpy(dup, w);
        argv_z[i] = dup.ptr;
    }
    _ = linux.execve(exe_zp.ptr, argv_z.ptr, envp);
    var err_buf: [512]u8 = undefined;
    const emsg = std.fmt.bufPrint(&err_buf, "eb-local RPATH wrapper: cannot exec {s}\n", .{plan.real}) catch "eb-local RPATH wrapper: exec failed\n";
    sys.writeAll(linux.STDERR_FILENO, emsg) catch {};
    return 127;
}

/// `NoCacheDir` when the cache directory, `$XDG_CACHE_HOME`, else
/// `$HOME/.cache`, is unset, empty or relative; `Unsafe` when the wrappers'
/// directory is not one the caller owns, or a wrapper cannot be written.
pub const Error = error{ NoCacheDir, Unsafe } || sys.Error || Allocator.Error;

/// The effective user cache directory: absolute `$XDG_CACHE_HOME`, or
/// absolute `$HOME/.cache` when XDG_CACHE_HOME is unset or empty.
pub fn cacheHome(a: Allocator, env: *const std.process.Environ.Map) Error![]const u8 {
    const base = if (nonEmpty(env.get("XDG_CACHE_HOME"))) |x|
        try a.dupe(u8, x)
    else if (nonEmpty(env.get("HOME"))) |h|
        try std.fs.path.join(a, &.{ h, ".cache" })
    else
        return error.NoCacheDir;
    if (base.len == 0 or base[0] != '/') return error.NoCacheDir;
    return base;
}

/// The directory for the wrappers of `found`: below the user's cache
/// directory, named by the names it holds and the `eb-local` binary they
/// symlink to.
pub fn directory(a: Allocator, env: *const std.process.Environ.Map, found: []const []const u8) Error![]const u8 {
    const cache = try cacheHome(a, env);
    const base = try std.fs.path.join(a, &.{ cache, "eb-local" });
    var exe_buf: [sys.path_max]u8 = undefined;
    const self_exe = fsx.selfExe(&exe_buf) orelse "";
    var h = std.hash.Wyhash.init(0);
    h.update(wrapper_abi_tag);
    h.update("\x00");
    h.update(self_exe);
    h.update("\x00");
    for (found) |n| {
        h.update(n);
        h.update("\x00");
    }
    return std.fmt.allocPrint(a, "{s}/rpath-{x:0>16}", .{ base, h.final() });
}

/// The wrapped names on `path`, in `names` order.
pub fn present(a: Allocator, path: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (names) |n| {
        const hit = proc.which(a, n, path) catch null;
        if (hit) |p| {
            // A wrapper already on PATH is not a compiler.
            const dir = std.fs.path.dirname(p) orelse continue;
            const m = std.fs.path.join(a, &.{ dir, marker }) catch return error.OutOfMemory;
            if (fsx.statAt(fsx.cwd, m, false)) |_| continue else |_| {}
            try out.append(a, n);
        }
    }
    return out.items;
}

/// The names among `among` that no wrapper covers on `path`: the first of
/// each name is neither one of eb-local's wrappers nor one of EasyBuild's,
/// which it writes as `rpath_wrappers/NAME_wrapper/NAME`.
pub fn unwrapped(a: Allocator, path: []const u8, among: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    for (among) |n| {
        const hit = (try proc.which(a, n, path)) orelse continue;
        defer a.free(hit);
        const dir = std.fs.path.dirname(hit) orelse continue;
        const m = try std.fs.path.join(a, &.{ dir, marker });
        defer a.free(m);
        if (fsx.statAt(fsx.cwd, m, false)) |_| continue else |_| {}
        const parent = std.fs.path.dirname(dir) orelse "";
        const own = try std.fmt.allocPrint(a, "{s}_wrapper", .{n});
        defer a.free(own);
        if (std.mem.eql(u8, std.fs.path.basename(dir), own) and std.mem.eql(u8, std.fs.path.basename(parent), "rpath_wrappers")) continue;
        try out.append(a, n);
    }
    return out.toOwnedSlice(a);
}

/// Write the wrappers for `found` into `dir`, a directory the caller owns
/// and no one else can write; existing symlinks pointing to this `eb-local`
/// binary stay.
fn privateDir(path: []const u8) Error!void {
    const st = fsx.statAt(fsx.cwd, path, false) catch |e| switch (e) {
        error.NotFound => return,
        error.NotDir => return error.NotDir,
        else => return error.Unsafe,
    };
    if (st.isLink() or st.uid != linux.getuid()) return error.Unsafe;
    if (!st.isDir()) return error.NotDir;
    if (st.perm() & 0o022 == 0) return;
    const fd = fsx.openDir(fsx.cwd, path, false) catch return error.Unsafe;
    defer sys.close(fd);
    sys.fchmod(fd, 0o700) catch return error.Unsafe;
    const again = fsx.fstat(fd) catch return error.Unsafe;
    if (!again.isDir() or again.uid != linux.getuid() or again.perm() & 0o022 != 0) return error.Unsafe;
}

/// Write compiler wrappers for `found` into `dir`, which only the caller can write.
pub fn write(a: Allocator, dir: []const u8, found: []const []const u8) Error!void {
    if (std.fs.path.dirname(dir)) |parent| try privateDir(parent);
    if (std.fs.path.dirname(dir)) |parent| if (std.fs.path.dirname(parent)) |grand| try privateDir(grand);
    var first_missing: ?[]const u8 = null;
    {
        var probe: []const u8 = dir;
        while (probe.len > 1) {
            if (fsx.statAt(fsx.cwd, probe, false)) |st| {
                if (st.isLink()) return error.Unsafe;
                break;
            } else |err| switch (err) {
                error.NotFound => {
                    first_missing = probe;
                    probe = std.fs.path.dirname(probe) orelse break;
                },
                error.NotDir => return error.NotDir,
                else => return error.Unsafe,
            }
        }
    }
    errdefer if (first_missing) |missing| fsx.deleteTree(a, fsx.cwd, missing) catch {};
    common.atomic.makedirs(dir) catch |e| return e;
    const fd = fsx.openDir(fsx.cwd, dir, false) catch return error.Unsafe;
    defer sys.close(fd);
    sys.fchmod(fd, 0o700) catch return error.Unsafe;
    const st = fsx.fstat(fd) catch return error.Unsafe;
    if (!st.isDir() or st.uid != linux.getuid() or st.perm() & 0o022 != 0) return error.Unsafe;
    if (std.fs.path.dirname(dir)) |parent| try privateDir(parent);
    var exe_buf: [sys.path_max]u8 = undefined;
    const self_exe = fsx.selfExe(&exe_buf) orelse return error.Unsafe;
    for (found) |n| try putLink(try std.fs.path.join(a, &.{ dir, n }), self_exe);
    try put(a, try std.fs.path.join(a, &.{ dir, marker }), "", 0o600);
}

fn putLink(path: []const u8, target: []const u8) Error!void {
    if (comptime build_options.test_ops) {
        if (storage.takeWriteErrno()) |e| return storage.injectedSysError(e);
    }
    if (try sameLink(path, target)) return;
    return makeLink(path, target);
}

/// Whether `path` is this user's symbolic link to `target`. An absent path
/// is false; anything else at `path` is refused.
fn sameLink(path: []const u8, target: []const u8) Error!bool {
    const st = fsx.statAt(fsx.cwd, path, false) catch |err| switch (err) {
        error.NotFound => return false,
        else => return error.Unsafe,
    };
    if (!st.isLink() or st.uid != linux.getuid()) return error.Unsafe;
    var lbuf: [sys.path_max]u8 = undefined;
    var pzb: [sys.path_max:0]u8 = undefined;
    const pzp = try sys.z(&pzb, path);
    const rc = linux.readlinkat(linux.AT.FDCWD, pzp.ptr, &lbuf, lbuf.len);
    if (linux.errno(rc) != .SUCCESS) return error.Unsafe;
    if (!std.mem.eql(u8, lbuf[0..rc], target)) return error.Unsafe;
    return true;
}

/// Creates the link `path` to `target`. Two eb-local processes of one build
/// environment write the same directory at the same moment, so a link that
/// appears between the check and this call passes when it is this user's
/// link to `target`.
fn makeLink(path: []const u8, target: []const u8) Error!void {
    var tzb: [sys.path_max:0]u8 = undefined;
    var pzb: [sys.path_max:0]u8 = undefined;
    const tzp = try sys.z(&tzb, target);
    const pzp = try sys.z(&pzb, path);
    const rc = linux.symlinkat(tzp.ptr, linux.AT.FDCWD, pzp.ptr);
    switch (linux.errno(rc)) {
        .SUCCESS => return,
        .EXIST => {
            if (try sameLink(path, target)) return;
            return error.Unsafe;
        },
        .NOSPC => return error.NoSpace,
        .ACCES, .PERM, .ROFS => return error.AccessDenied,
        else => return error.Unsafe,
    }
}

fn put(a: Allocator, path: []const u8, bytes: []const u8, mode: u32) Error!void {
    if (comptime build_options.test_ops) {
        if (storage.takeWriteErrno()) |e| return storage.injectedSysError(e);
    }
    if (fsx.openRegular(fsx.cwd, path, false)) |f| {
        defer sys.close(f.fd);
        const old = fsx.readAll(a, f.fd, bytes.len + 1) catch null;
        if (old) |o| if (std.mem.eql(u8, o, bytes) and f.stat.perm() == mode and f.stat.uid == linux.getuid()) return;
    } else |_| {}
    var why: common.atomic.Why = .{};
    defer why.deinit(a);
    common.atomic.atomicWrite(a, path, bytes, .{ .mode = mode }, &why) catch return error.Unsafe;
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const x = v orelse return null;
    return if (x.len > 0) x else null;
}

test "the directory names its contents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", "/home/u");
    const one = try directory(a, &env, &.{"clang"});
    const two = try directory(a, &env, &.{ "clang", "ld" });
    try std.testing.expect(std.mem.startsWith(u8, one, "/home/u/.cache/eb-local/rpath-"));
    try std.testing.expect(!std.mem.eql(u8, one, two));
    try env.put("XDG_CACHE_HOME", "/xdg");
    try std.testing.expect(std.mem.startsWith(u8, try directory(a, &env, &.{"clang"}), "/xdg/eb-local/rpath-"));
    try env.put("XDG_CACHE_HOME", "relative");
    try std.testing.expectError(error.NoCacheDir, directory(a, &env, &.{"clang"}));
}

test "a wrapper that cannot be written frees the reason" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "rpath-put");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const link = try std.fs.path.join(a, &.{ root, "clang" });
    var tb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink((try sys.z(&tb, root)).ptr, (try sys.z(&lb, link)).ptr)));
    try std.testing.expectError(error.Unsafe, put(std.testing.allocator, link, wrapper_abi_tag, 0o700));
    try std.testing.expectError(error.Unsafe, putLink(link, "/nonexistent/eb-local"));
}

test "a link that another writer made first passes, and one to another target is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "rpath-race");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const link = try std.fs.path.join(a, &.{ root, "clang" });
    const target = "/nonexistent/eb-local";
    var tb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    // The state after another process won the race: the link is there when
    // symlinkat runs.
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink((try sys.z(&tb, target)).ptr, (try sys.z(&lb, link)).ptr)));
    try makeLink(link, target);
    try std.testing.expectError(error.Unsafe, makeLink(link, "/nonexistent/other"));
    try std.testing.expect(try sameLink(link, target));
    try std.testing.expect(!try sameLink(try std.fs.path.join(a, &.{ root, "absent" }), target));
}

test "two processes that write one wrapper directory both succeed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "rpath-two");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    var exe_buf: [sys.path_max]u8 = undefined;
    const self_exe = fsx.selfExe(&exe_buf) orelse return error.SkipZigTest;
    var round: usize = 0;
    while (round < 50) : (round += 1) {
        const dir = try std.fmt.allocPrint(a, "{s}/eb-local/rpath-{d}", .{ root, round });
        const pid: isize = @bitCast(linux.fork());
        if (pid < 0) return error.Unexpected;
        if (pid == 0) {
            var child = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            write(child.allocator(), dir, &names) catch linux.exit_group(1);
            linux.exit_group(0);
        }
        const mine = write(a, dir, &names);
        var status: i32 = 0;
        while (linux.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
        const word: u32 = @bitCast(status);
        const code = if (word & 0x7f == 0) linux.W.EXITSTATUS(word) else 0xff;
        try std.testing.expectEqual(@as(u32, 0), code);
        try mine;
        for (names) |n| try std.testing.expect(try sameLink(try std.fs.path.join(a, &.{ dir, n }), self_exe));
        _ = try fsx.statAt(fsx.cwd, try std.fs.path.join(a, &.{ dir, marker }), false);
    }
}

test "failed wrapper write leaves no marker or newly created directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "rpath-clean");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);

    // Pre-existing symlink at clang makes write() fail after makedirs:
    // marker must not be left behind to poison present/unwrapped.
    const bad_dir = try std.fs.path.join(a, &.{ root, "bad" });
    try common.atomic.makedirs(bad_dir);
    const link = try std.fs.path.join(a, &.{ bad_dir, "clang" });
    var tb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink((try sys.z(&tb, bad_dir)).ptr, (try sys.z(&lb, link)).ptr)));
    try std.testing.expectError(error.Unsafe, write(a, bad_dir, &.{"clang"}));
    const m = try std.fs.path.join(a, &.{ bad_dir, marker });
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, m, false));

    const real_base = try std.fs.path.join(a, &.{ root, "real-base" });
    try common.atomic.makedirs(real_base);
    const link_base = try std.fs.path.join(a, &.{ root, "eb-local" });
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink((try sys.z(&tb, real_base)).ptr, (try sys.z(&lb, link_base)).ptr)));
    const nested_dir = try std.fs.path.join(a, &.{ link_base, "rpath-link" });
    try std.testing.expectError(error.Unsafe, write(a, nested_dir, &.{"clang"}));
}

test "wrapper disables linking for llvm and intel info or analysis flags" {
    for ([_][]const u8{
        "--analyze",
        "--precompile",
        "-help",
        "--help-hidden",
        "-version",
        "-dumpmachine",
        "--print-search-dirs",
    }) |flag| {
        try std.testing.expect(isNonLinkingFlag(flag, false));
    }
}

test "a compiler is unwrapped unless a wrapper of eb-local's or EasyBuild's comes first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "rpath-test");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const files = [_][]const u8{
        "llvm/bin/clang",                        "llvm/bin/ld.lld",
        "eb/rpath_wrappers/clang_wrapper/clang", "eb/rpath_wrappers/other_wrapper/ld.lld",
        "ours/clang",                            "ours/" ++ marker,
    };
    for (files) |rel| {
        const path = try std.fs.path.join(a, &.{ root, rel });
        try common.atomic.makedirs(std.fs.path.dirname(path).?);
        const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
        defer sys.close(fd);
        try sys.writeAll(fd, "#!/bin/sh\n");
    }

    const cases = [_]struct { path: []const []const u8, want: []const []const u8 }{
        .{ .path = &.{"llvm/bin"}, .want = &.{ "clang", "ld.lld" } },
        .{ .path = &.{ "eb/rpath_wrappers/clang_wrapper", "llvm/bin" }, .want = &.{"ld.lld"} },
        .{ .path = &.{ "ours", "llvm/bin" }, .want = &.{"ld.lld"} },
        .{ .path = &.{ "eb/rpath_wrappers/other_wrapper", "llvm/bin" }, .want = &.{ "clang", "ld.lld" } },
        .{ .path = &.{}, .want = &.{} },
    };
    for (cases) |case| {
        var path: std.ArrayList(u8) = .empty;
        for (case.path, 0..) |d, i| {
            if (i > 0) try path.append(a, ':');
            try path.print(a, "{s}/{s}", .{ root, d });
        }
        const got = try unwrapped(std.testing.allocator, path.items, &self_linking);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqual(case.want.len, got.len);
        for (case.want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    }
}

test "wrapper recognizes --help=class flags as info-only" {
    try std.testing.expect(isInfoOnlyFlag("--help"));
    try std.testing.expect(isInfoOnlyFlag("--help=warnings"));
}

test "a shared object whose file name does not start with lib adds no run path" {
    const Io = struct {
        fn writeBytes(path: []const u8, bytes: []const u8, mode: u32) !void {
            const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, mode);
            defer sys.close(fd);
            try sys.writeAll(fd, bytes);
        }

        fn containsArg(argv: []const []const u8, want: []const u8) bool {
            for (argv) |arg| if (std.mem.eql(u8, arg, want)) return true;
            return false;
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "rpath-soname");
    defer fsx.deleteTree(std.testing.allocator, fsx.cwd, root) catch {};
    const wrap = try std.fs.path.join(a, &.{ root, "wrap" });
    const real = try std.fs.path.join(a, &.{ root, "real" });
    const lib64 = try std.fs.path.join(a, &.{ root, "lib64" });
    const ver = try std.fs.path.join(a, &.{ root, "ver" });
    try common.atomic.makedirs(wrap);
    try common.atomic.makedirs(real);
    try common.atomic.makedirs(lib64);
    try common.atomic.makedirs(ver);

    const real_gcc = try std.fs.path.join(a, &.{ real, "gcc" });
    try Io.writeBytes(real_gcc, "#!/bin/sh\n", 0o755);
    try Io.writeBytes(try std.fs.path.join(a, &.{ wrap, marker }), "", 0o644);

    const plugin = try std.fs.path.join(a, &.{ lib64, "plugin.so" });
    const libfoo = try std.fs.path.join(a, &.{ lib64, "libfoo.so" });
    const versioned = try std.fs.path.join(a, &.{ ver, "libdemo.so.1" });
    try Io.writeBytes(plugin, "", 0o644);
    try Io.writeBytes(libfoo, "", 0o644);
    try Io.writeBytes(versioned, "", 0o644);

    const path_env = try std.fmt.allocPrint(a, "{s}:{s}", .{ wrap, real });
    const lib64_flag = try std.fmt.allocPrint(a, "-Wl,-rpath,{s}", .{lib64});
    const ver_flag = try std.fmt.allocPrint(a, "-Wl,-rpath,{s}", .{ver});

    const plugin_plan = try planWrap(a, "gcc", &.{ "main.c", plugin }, path_env, null, null);
    try std.testing.expectEqualStrings(real_gcc, plugin_plan.real);
    try std.testing.expect(!Io.containsArg(plugin_plan.argv, lib64_flag));

    const lib_plan = try planWrap(a, "gcc", &.{ "main.c", libfoo }, path_env, null, null);
    try std.testing.expect(Io.containsArg(lib_plan.argv, lib64_flag));

    const ver_plan = try planWrap(a, "gcc", &.{ "main.c", versioned }, path_env, null, null);
    try std.testing.expect(Io.containsArg(ver_plan.argv, ver_flag));
}

test "write rolls back newly created parent on makedirs failure and keeps dangling symlink" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "rpath-makedirs-rb");
    try common.atomic.makedirs(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};

    const created_parent = try std.fs.path.join(a, &.{ root, "created-parent" });
    const overlong: [260]u8 = @splat('a');
    const bad_dir = try std.fs.path.join(a, &.{ created_parent, &overlong });
    try std.testing.expectError(error.NameTooLong, write(a, bad_dir, &.{"gcc"}));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, created_parent, false));

    const dangling = try std.fs.path.join(a, &.{ root, "dangling-link" });
    var zb_target: [sys.path_max:0]u8 = undefined;
    var zb_link: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zb_target, "/nonexistent/target")).ptr, fsx.cwd, (try sys.z(&zb_link, dangling)).ptr });
    const under_dangling = try std.fs.path.join(a, &.{ dangling, "eb-local", "rpath" });
    try std.testing.expectError(error.Unsafe, write(a, under_dangling, &.{"gcc"}));
    const lst = try fsx.statAt(fsx.cwd, dangling, false);
    try std.testing.expect(lst.isLink());
}

/// Why a response file could not be expanded. A missing file is not one of
/// these: it is left as the `@file` argument, which is what gcc does.
pub const ExpandError = error{
    Directory,
    NotRegular,
    ReadFailed,
    TooDeep,
    TooMany,
    TooBig,
    OutOfMemory,
};

const response_depth_limit = 64;
const response_file_limit = 2000;
/// How much of a response file is read at once. `buildargv` has no size
/// limit; the read stays in this buffer instead of holding the whole file.
const response_chunk = 1 << 16;

fn isResponseSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn doubleQuoteEscape(c: u8) bool {
    return c == '$' or c == '`' or c == '"' or c == '\\' or c == '\n';
}

/// gcc 15.2 `buildargv`. A NUL ends the text. Whitespace separates words.
/// A backslash followed by a newline is discarded. Outside quotes a
/// backslash keeps the next byte, and a trailing backslash is dropped.
/// Inside double quotes a backslash escapes only `$`, a backtick, `"`, `\`
/// and newline; the end of the text is that terminator too, so a trailing
/// backslash there is dropped. Inside single quotes a backslash is literal.
/// Quotes are removed. An empty string, or only whitespace, is no words. A
/// quoted empty word is kept. An unclosed quote runs to the end of the text
/// and is not an error.
pub fn responseWords(a: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    const stop = std.mem.indexOfScalar(u8, text, 0) orelse text.len;
    var reader = SliceIn{ .src = text[0..stop] };
    return responseWordsFrom(a, &reader);
}

const SliceIn = struct {
    src: []const u8,
    i: usize = 0,

    fn peek(self: *@This()) error{}!?u8 {
        if (self.i >= self.src.len) return null;
        return self.src[self.i];
    }

    fn bump(self: *@This()) void {
        self.i += 1;
    }
};

fn responseWordsFrom(a: Allocator, reader: anytype) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |w| a.free(w);
        out.deinit(a);
    }
    while (true) {
        while (try reader.peek()) |c| {
            if (!isResponseSpace(c)) break;
            reader.bump();
        }
        if (try reader.peek() == null) break;
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(a);
        var squote = false;
        var dquote = false;
        var bsquote = false;
        while (try reader.peek()) |c| {
            if (isResponseSpace(c) and !squote and !dquote and !bsquote) break;
            reader.bump();
            if (bsquote) {
                bsquote = false;
                if (c != '\n') try buf.append(a, c);
            } else if (c == '\\' and !squote) {
                const next = try reader.peek();
                if (!dquote or next == null or doubleQuoteEscape(next.?)) {
                    bsquote = true;
                } else try buf.append(a, c);
            } else if (squote) {
                if (c == '\'') squote = false else try buf.append(a, c);
            } else if (dquote) {
                if (c == '"') dquote = false else try buf.append(a, c);
            } else if (c == '\'') {
                squote = true;
            } else if (c == '"') {
                dquote = true;
            } else try buf.append(a, c);
        }
        try out.append(a, try buf.toOwnedSlice(a));
    }
    return try out.toOwnedSlice(a);
}

/// gcc's `writeargv`: one word a line, `""` for an empty word, and a
/// backslash before space, tab, newline and the quote characters. A word
/// that contains a newline is refused: gcc 15.2 `buildargv` deletes a
/// backslash-newline, so writing one would turn that word into an option.
/// The newline is not stripped.
pub fn writeResponse(a: Allocator, words: []const []const u8) (Allocator.Error || error{Newline})![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (words) |w| {
        if (std.mem.indexOfScalar(u8, w, '\n') != null) return error.Newline;
        if (w.len == 0) {
            try out.appendSlice(a, "\"\"");
        } else {
            for (w) |c| {
                if (isResponseSpace(c) or c == '\\' or c == '\'' or c == '"') try out.append(a, '\\');
                try out.append(a, c);
            }
        }
        try out.append(a, '\n');
    }
    return try out.toOwnedSlice(a);
}

/// The fields of a `-Wl,a,b,c` word, or null when `word` is not that form.
/// An empty field is kept, including the one after a trailing comma, so
/// `-rpath` consumes that empty operand and not the next argv word.
pub fn wlFields(a: Allocator, word: []const u8) Allocator.Error!?[]const []const u8 {
    const prefix = "-Wl,";
    if (!std.mem.startsWith(u8, word, prefix)) return null;
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var rest = word[prefix.len..];
    while (true) {
        if (std.mem.indexOfScalar(u8, rest, ',')) |at| {
            try out.append(a, rest[0..at]);
            rest = rest[at + 1 ..];
        } else {
            try out.append(a, rest);
            break;
        }
    }
    return try out.toOwnedSlice(a);
}

/// Replace each `@file` the way gcc does. A missing path stays as the
/// `@file` word. A directory, a non-regular file, a failed read, a nest past
/// the depth limit, or more than 2000 files is an error: the caller refuses
/// the link instead of dropping the word. The file is streamed, with no size
/// limit, as `buildargv` reads it. `StreamTooLong` is `TooBig`.
pub fn expandAtFiles(a: Allocator, words: []const []const u8) ExpandError![]const []const u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    var count: usize = 0;
    const expanded = try expandResponse(arena_state.allocator(), words, 0, &count);
    const out = try a.alloc([]const u8, expanded.len);
    var owned: usize = 0;
    errdefer {
        for (out[0..owned]) |w| a.free(w);
        a.free(out);
    }
    for (expanded) |w| {
        out[owned] = try a.dupe(u8, w);
        owned += 1;
    }
    return out;
}

fn expandResponse(a: Allocator, words: []const []const u8, depth: usize, count: *usize) ExpandError![]const []const u8 {
    if (depth > response_depth_limit) return error.TooDeep;
    var out: std.ArrayList([]const u8) = .empty;
    for (words) |w| {
        if (w.len < 2 or w[0] != '@') {
            try out.append(a, w);
            continue;
        }
        const loaded = loadResponse(a, w[1..], count) catch |e| switch (e) {
            error.PassThrough => {
                try out.append(a, w);
                continue;
            },
            error.Directory => return error.Directory,
            error.NotRegular => return error.NotRegular,
            error.ReadFailed => return error.ReadFailed,
            error.TooDeep => return error.TooDeep,
            error.TooMany => return error.TooMany,
            error.TooBig => return error.TooBig,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const inner = try expandResponse(a, loaded, depth + 1, count);
        try out.appendSlice(a, inner);
    }
    return try out.toOwnedSlice(a);
}

const LoadFailure = ExpandError || error{PassThrough};

fn mapRead(err: error{ OutOfMemory, ReadFailed, StreamTooLong }) ExpandError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooBig,
        error.ReadFailed => error.ReadFailed,
    };
}

fn loadResponse(a: Allocator, path: []const u8, count: *usize) LoadFailure![]const []const u8 {
    if (count.* == response_file_limit) return error.TooMany;
    count.* += 1;
    const st = fsx.statAt(fsx.cwd, path, true) catch |e| switch (e) {
        error.NotFound => return error.PassThrough,
        else => return error.ReadFailed,
    };
    if (st.isDir()) return error.Directory;
    if (!st.isReg()) return error.NotRegular;
    const opened = fsx.openRegular(fsx.cwd, path, true) catch |e| switch (e) {
        error.NotFound => return error.PassThrough,
        error.IsDir => return error.Directory,
        error.NotRegularFile, error.SymLink => return error.NotRegular,
        else => return error.ReadFailed,
    };
    defer sys.close(opened.fd);
    var reader = FdIn{ .fd = opened.fd };
    return responseWordsFrom(a, &reader) catch |e| return mapRead(e);
}

const FdIn = struct {
    fd: sys.fd_t,
    buf: [response_chunk]u8 = undefined,
    len: usize = 0,
    pos: usize = 0,
    eof: bool = false,

    fn peek(self: *@This()) error{ReadFailed}!?u8 {
        if (self.pos >= self.len) {
            if (self.eof) return null;
            while (true) {
                const rc = linux.read(self.fd, &self.buf, self.buf.len);
                switch (linux.errno(rc)) {
                    .SUCCESS => {},
                    .INTR => continue,
                    else => return error.ReadFailed,
                }
                if (rc == 0) {
                    self.eof = true;
                    return null;
                }
                self.len = rc;
                self.pos = 0;
                break;
            }
        }
        const c = self.buf[self.pos];
        if (c == 0) {
            self.eof = true;
            self.pos = self.len;
            return null;
        }
        return c;
    }

    fn bump(self: *@This()) void {
        self.pos += 1;
    }
};

fn freeWords(a: Allocator, words: []const []const u8) void {
    for (words) |w| a.free(w);
    a.free(words);
}

test "response words follow gcc quoting" {
    const a = std.testing.allocator;
    const words = try responseWords(a, "'has space.o' it\\'s.o \"foo\\bar.o\"\n");
    defer freeWords(a, words);
    try std.testing.expectEqual(@as(usize, 3), words.len);
    try std.testing.expectEqualStrings("has space.o", words[0]);
    try std.testing.expectEqualStrings("it's.o", words[1]);
    try std.testing.expectEqualStrings("foo\\bar.o", words[2]);
}

test "buildargv stops at NUL, joins a continued line, and keeps a quoted backslash" {
    const a = std.testing.allocator;
    const nul = try responseWords(a, "-rpath\x00junk /tmp/leak");
    defer freeWords(a, nul);
    try std.testing.expectEqual(@as(usize, 1), nul.len);
    try std.testing.expectEqualStrings("-rpath", nul[0]);
    const cont = try responseWords(a, "-rpa\\\nth /tmp/leak\n");
    defer freeWords(a, cont);
    try std.testing.expectEqual(@as(usize, 2), cont.len);
    try std.testing.expectEqualStrings("-rpath", cont[0]);
    try std.testing.expectEqualStrings("/tmp/leak", cont[1]);
    const quoted = try responseWords(a, "'keep\\slash.o' \"foo\\bar.o\"\n");
    defer freeWords(a, quoted);
    try std.testing.expectEqualStrings("keep\\slash.o", quoted[0]);
    try std.testing.expectEqualStrings("foo\\bar.o", quoted[1]);
    const blank = try responseWords(a, "");
    defer freeWords(a, blank);
    try std.testing.expectEqual(@as(usize, 0), blank.len);
    const trail = try responseWords(a, "\"foo\\");
    defer freeWords(a, trail);
    try std.testing.expectEqual(@as(usize, 1), trail.len);
    try std.testing.expectEqualStrings("foo", trail[0]);
    const before_nul = try responseWords(a, "\"bar\\\x00after");
    defer freeWords(a, before_nul);
    try std.testing.expectEqual(@as(usize, 1), before_nul.len);
    try std.testing.expectEqualStrings("bar", before_nul[0]);
}

test "a blank response file is no words and an empty word is kept" {
    const a = std.testing.allocator;
    const blank = try responseWords(a, " \n\t");
    defer freeWords(a, blank);
    try std.testing.expectEqual(@as(usize, 0), blank.len);
    const quoted = try responseWords(a, "\"\"\nhello.o\n");
    defer freeWords(a, quoted);
    try std.testing.expectEqual(@as(usize, 2), quoted.len);
    try std.testing.expectEqual(@as(usize, 0), quoted[0].len);
    try std.testing.expectEqualStrings("hello.o", quoted[1]);
}

test "writeResponse round trips through response words" {
    const a = std.testing.allocator;
    const src = [_][]const u8{ "a b", "foo\\bar", "it's", "" };
    const text = try writeResponse(a, &src);
    defer a.free(text);
    const back = try responseWords(a, text);
    defer freeWords(a, back);
    try std.testing.expectEqual(src.len, back.len);
    for (src, back) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "writeResponse refuses a newline instead of encoding it" {
    try std.testing.expectError(error.Newline, writeResponse(std.testing.allocator, &.{"\n-rpath=/tmp/evil"}));
}

test "a read that exceeds its limit is too big" {
    try std.testing.expectEqual(error.TooBig, mapRead(error.StreamTooLong));
    try std.testing.expectEqual(error.ReadFailed, mapRead(error.ReadFailed));
    try std.testing.expectEqual(error.OutOfMemory, mapRead(error.OutOfMemory));
}

test "wl fields split a linker list and keep empty fields" {
    const a = std.testing.allocator;
    const fields = (try wlFields(a, "-Wl,-z,now,-z,relro")).?;
    defer a.free(fields);
    try std.testing.expectEqual(@as(usize, 4), fields.len);
    try std.testing.expectEqualStrings("-z", fields[0]);
    try std.testing.expectEqualStrings("relro", fields[3]);
    try std.testing.expect((try wlFields(a, "-z,now")) == null);
    const trail = (try wlFields(a, "-Wl,-rpath,")).?;
    defer a.free(trail);
    try std.testing.expectEqual(@as(usize, 2), trail.len);
    try std.testing.expectEqualStrings("-rpath", trail[0]);
    try std.testing.expectEqual(@as(usize, 0), trail[1].len);
    const mid = (try wlFields(a, "-Wl,-z,,now,")).?;
    defer a.free(mid);
    try std.testing.expectEqual(@as(usize, 4), mid.len);
    try std.testing.expectEqualStrings("-z", mid[0]);
    try std.testing.expectEqual(@as(usize, 0), mid[1].len);
    try std.testing.expectEqualStrings("now", mid[2]);
    try std.testing.expectEqual(@as(usize, 0), mid[3].len);
}

test "expandAtFiles reads a nested response file and keeps a missing one" {
    const a = std.testing.allocator;
    const root = try testscratch.dir(a, "rpath-rsp");
    defer a.free(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const inner = try std.fs.path.join(a, &.{ root, "inner.rsp" });
    defer a.free(inner);
    const outer = try std.fs.path.join(a, &.{ root, "outer.rsp" });
    defer a.free(outer);
    const inner_text = "-Wl,-rpath,/tmp/leak\nhello.o\n";
    const ofd = try sys.openat(fsx.cwd, inner, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(ofd, inner_text);
    sys.close(ofd);
    const outer_text = try std.fmt.allocPrint(a, "@{s}\n", .{inner});
    defer a.free(outer_text);
    const ofd2 = try sys.openat(fsx.cwd, outer, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(ofd2, outer_text);
    sys.close(ofd2);
    const at = try std.fmt.allocPrint(a, "@{s}", .{outer});
    defer a.free(at);
    const words = try expandAtFiles(a, &.{ at, "tail.o" });
    defer freeWords(a, words);
    try std.testing.expectEqual(@as(usize, 3), words.len);
    try std.testing.expectEqualStrings("-Wl,-rpath,/tmp/leak", words[0]);
    try std.testing.expectEqualStrings("hello.o", words[1]);
    try std.testing.expectEqualStrings("tail.o", words[2]);
    const missing = try expandAtFiles(a, &.{"@/no/such/eb-local-response"});
    defer freeWords(a, missing);
    try std.testing.expectEqualStrings("@/no/such/eb-local-response", missing[0]);
    const dir_at = try std.fmt.allocPrint(a, "@{s}", .{root});
    defer a.free(dir_at);
    try std.testing.expectError(error.Directory, expandAtFiles(a, &.{dir_at}));
    try std.testing.expectError(error.NotRegular, expandAtFiles(a, &.{"@/dev/null"}));
    const hidden = try std.fs.path.join(a, &.{ root, "hidden.rsp" });
    defer a.free(hidden);
    const hfd = try sys.openat(fsx.cwd, hidden, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try sys.writeAll(hfd, "hello.o\n");
    sys.close(hfd);
    var zb: [sys.path_max:0]u8 = undefined;
    if (linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, hidden)).ptr, 0)) != .SUCCESS) return error.Unexpected;
    const hat = try std.fmt.allocPrint(a, "@{s}", .{hidden});
    defer a.free(hat);
    try std.testing.expectError(error.ReadFailed, expandAtFiles(a, &.{hat}));
}

test "a response file past 8MiB is still read" {
    const a = std.testing.allocator;
    const root = try testscratch.dir(a, "rpath-big");
    defer a.free(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const path = try std.fs.path.join(a, &.{ root, "big.rsp" });
    defer a.free(path);
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    var chunk: [response_chunk]u8 = @splat(' ');
    var left: usize = (8 << 20) + 1;
    while (left > 0) {
        const n = @min(left, chunk.len);
        try sys.writeAll(fd, chunk[0..n]);
        left -= n;
    }
    try sys.writeAll(fd, "hello.o\n");
    const at = try std.fmt.allocPrint(a, "@{s}", .{path});
    defer a.free(at);
    const words = try expandAtFiles(a, &.{at});
    defer freeWords(a, words);
    try std.testing.expectEqual(@as(usize, 1), words.len);
    try std.testing.expectEqualStrings("hello.o", words[0]);
}

test "wrapper strips its own directory from PATH so a shim like ccache does not recurse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "rpath-ccache");
    defer fsx.deleteTree(std.testing.allocator, fsx.cwd, root) catch {};
    const wrap = try std.fs.path.join(a, &.{ root, "wrap" });
    const ccache_dir = try std.fs.path.join(a, &.{ root, "ccache" });
    const real = try std.fs.path.join(a, &.{ root, "real" });
    const dep = try std.fs.path.join(a, &.{ root, "dep", "lib" });
    try common.atomic.makedirs(wrap);
    try common.atomic.makedirs(ccache_dir);
    try common.atomic.makedirs(real);
    try common.atomic.makedirs(dep);

    const writeBytes = struct {
        fn f(path: []const u8, bytes: []const u8, mode: u32) !void {
            const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, mode);
            defer sys.close(fd);
            try sys.writeAll(fd, bytes);
        }
    }.f;

    const shim_gcc = try std.fs.path.join(a, &.{ ccache_dir, "gcc" });
    const real_gcc = try std.fs.path.join(a, &.{ real, "gcc" });
    const libfoo = try std.fs.path.join(a, &.{ dep, "libfoo.so.3" });
    try writeBytes(try std.fs.path.join(a, &.{ wrap, marker }), "", 0o644);
    try writeBytes(libfoo, "", 0o644);
    try writeBytes(shim_gcc, "#!/bin/sh\n", 0o755);
    try writeBytes(real_gcc, "#!/bin/sh\n", 0o755);

    const path_env = try std.fmt.allocPrint(a, "{s}:{s}:{s}:/usr/bin:/bin", .{ wrap, ccache_dir, real });
    const plan = try planWrap(a, "gcc", &.{ "main.c", libfoo, "-o", "prog" }, path_env, null, null);
    try std.testing.expectEqualStrings(shim_gcc, plan.real);
    try std.testing.expect(plan.clean_path != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.clean_path.?, wrap) == null);
    try std.testing.expect(std.mem.indexOf(u8, plan.clean_path.?, ccache_dir) != null);
    const flag = try std.fmt.allocPrint(a, "-Wl,-rpath,{s}", .{dep});
    var count: usize = 0;
    for (plan.argv) |w| if (std.mem.eql(u8, w, flag)) {
        count += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), count);
}
