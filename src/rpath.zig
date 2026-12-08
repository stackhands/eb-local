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

/// One script for every name: it runs the next command of its own name on
/// PATH. An empty entry is the current directory, including the one a
/// trailing colon names, as execvp searches. When that command links, it
/// adds a run path for each absolute
/// library directory named with -L or by the absolute path of an existing
/// `lib*.so` file, and for
/// a compiler driver for each LIBRARY_PATH entry, which EESSI's modules set
/// and the driver passes to the linker; system and compatibility-layer
/// directories are left out, as the loader finds those itself, and so are
/// stub directories (`stubs/lib64` of a CUDA toolkit): a stub is for the
/// link only, and one on the run path is loaded in place of the driver's
/// library. Other `.so`
/// names are commonly runtime-loaded plugins, not link inputs that create a
/// DT_NEEDED entry, so they are not inferred here. The arguments of a
/// response file, @FILE, count as arguments of the command: Meson and CMake
/// put a long link line in one. --disable-new-dtags writes RPATH rather
/// than RUNPATH, so LD_LIBRARY_PATH cannot override it, as in EasyBuild.
pub const script =
    \\#!/bin/bash
    \\# RPATH wrapper written by eb-local; see `eb-local help`.
    \\name=${0##*/}
    \\real=
    \\# read drops a trailing colon, so an empty entry would disappear. Split
    \\# on colons and keep every one. An empty entry is the current directory.
    \\# An unset PATH is the default command search path, not the current directory.
    \\path_dirs=()
    \\if [ -n "${PATH+x}" ]; then _eb_path_rest="${PATH}:"; else _eb_path_rest="/bin:/usr/bin:"; fi
    \\while [ -n "$_eb_path_rest" ]; do
    \\    path_dirs+=("${_eb_path_rest%%:*}")
    \\    _eb_path_rest="${_eb_path_rest#*:}"
    \\done
    \\unset _eb_path_rest
    \\clean_path=
    \\have_clean=0
    \\for raw_d in "${path_dirs[@]}"; do
    \\    d=$raw_d
    \\    [ -n "$d" ] || d=.
    \\    if [ -e "$d/.eb-local-rpath" ]; then
    \\        continue
    \\    fi
    \\    if [ $have_clean = 0 ]; then
    \\        clean_path=$raw_d
    \\        have_clean=1
    \\    else
    \\        clean_path="$clean_path:$raw_d"
    \\    fi
    \\    if [ -z "$real" ] && [ -f "$d/$name" ] && [ -x "$d/$name" ]; then
    \\        real=$d/$name
    \\    fi
    \\done
    \\if [ -z "$real" ]; then
    \\    echo "eb-local RPATH wrapper: no $name on PATH after the wrappers" >&2
    \\    exit 127
    \\fi
    \\if [ -n "${PATH+x}" ]; then export PATH="$clean_path"; fi
    \\case $name in ld | ld.*) linker=1 ;; *) linker=0 ;; esac
    \\link=1 info_only=1 want_dir=0
    \\[ $# -eq 0 ] && link=0
    \\dirs=()
    \\scan() {
    \\    local arg=$1
    \\    if [ $want_dir = 1 ]; then
    \\        dirs+=("$arg")
    \\        want_dir=0
    \\        return
    \\    fi
    \\    case $arg in
    \\        -c | -S | -E | -M | -MM | -fsyntax-only | --analyze | --precompile | --preprocess | -emit-ast | -emit-pch) [ $linker = 0 ] && link=0 ;;
    \\        -i) [ $linker = 1 ] && link=0 ;;
    \\        -r | -Ur | --relocatable | -help | --help-hidden | --help-list | --help-list-hidden | -version | --version | -qversion | -dumpversion | -dumpfullversion | -dumpmachine | -print-* | --print-* | '-###') link=0 ;;
    \\        -L | --library-path) want_dir=1 ;;
    \\        -L*) dirs+=("${arg#-L}") ;;
    \\        --library-path=*) dirs+=("${arg#--library-path=}") ;;
    \\        # The file name must start with lib. A directory named lib is not enough.
    \\        # lib64/plugin.so is a plugin, so this arm does not record its parent.
    \\        # The wrapper appends each inferred run path after the original arguments.
    \\        # An earlier -L directory written as a run path comes before a later inferred parent that is also written.
    \\        # A run path in the original arguments comes before every inferred run path.
    \\        # The inferred parent is searched first only when it is the earliest DT_RPATH entry.
    \\        /?*)
    \\            case ${arg##*/} in
    \\                lib*.so | lib*.so.[0-9]*) [ -f "$arg" ] && dirs+=("${arg%/*}") ;;
    \\            esac
    \\            ;;
    \\    esac
    \\    case $arg in
    \\        -v | -V | --version | -qversion | --help | --help=* | -dumpversion | -dumpfullversion | -dumpmachine | -print-* | --print-* | '-###') ;;
    \\        *) info_only=0 ;;
    \\    esac
    \\}
    \\for arg in "$@"; do
    \\    case $arg in
    \\        @?*)
    \\            # A response file holds more arguments, quoted as a shell
    \\            # would; xargs splits them the same way. One that cannot be
    \\            # read is passed on untouched, as the driver reads it.
    \\            if [ -r "${arg#@}" ] && command -v xargs >/dev/null 2>&1; then
    \\                info_only=0
    \\                while IFS= read -r -d '' word; do
    \\                    scan "$word"
    \\                done < <(xargs printf '%s\0' < "${arg#@}" 2>/dev/null)
    \\                continue
    \\            fi
    \\            ;;
    \\    esac
    \\    scan "$arg"
    \\done
    \\# A stub directory is for the link only. One on the run path is loaded in
    \\# place of the real library (the CUDA toolkit's stub libcuda.so in place of
    \\# the driver's), so run paths the command passes itself lose such entries:
    \\# -Wl,-rpath,LIST and -Wl,-rpath=LIST from a compiler driver, -rpath LIST
    \\# and -rpath=LIST to a linker, and the -Wl,-rpath -Wl,LIST pair. A value
    \\# holding a comma, and arguments inside a response file, pass unchanged.
    \\stub_dir() {
    \\    local d=$1
    \\    while [[ $d == *//* ]]; do d=${d//\/\//\/}; done
    \\    while [ "${d%/}" != "$d" ] && [ "$d" != / ]; do d=${d%/}; done
    \\    case $d in */stubs | */stubs/lib | */stubs/lib64 | */lib/stubs | */lib64/stubs) return 0 ;; esac
    \\    return 1
    \\}
    \\# Sets kept to LIST without stub directories and dropped to 1 when one went.
    \\drop_stubs() {
    \\    local rest="$1:" e
    \\    kept= dropped=0
    \\    while [ -n "$rest" ]; do
    \\        e=${rest%%:*}
    \\        rest=${rest#*:}
    \\        if stub_dir "$e"; then dropped=1; continue; fi
    \\        kept=${kept:+$kept:}$e
    \\    done
    \\}
    \\args=()
    \\rpath_next=0
    \\for arg in "$@"; do
    \\    if [ $rpath_next = 1 ]; then
    \\        rpath_next=0
    \\        if [ $linker = 1 ]; then v=$arg; else v=${arg#-Wl,}; fi
    \\        if { [ $linker = 1 ] || [ "$v" != "$arg" ]; } && [[ $v != *,* ]]; then
    \\            drop_stubs "$v"
    \\            if [ $dropped = 1 ]; then
    \\                if [ -z "$kept" ]; then unset 'args[${#args[@]}-1]'; continue; fi
    \\                if [ $linker = 1 ]; then arg=$kept; else arg=-Wl,$kept; fi
    \\            fi
    \\        fi
    \\        args+=("$arg")
    \\        continue
    \\    fi
    \\    opt= v=
    \\    case $linker:$arg in
    \\        0:-Wl,-rpath | 0:-Wl,--rpath | 1:-rpath | 1:--rpath) rpath_next=1 ;;
    \\        0:-Wl,-rpath,*) opt=-Wl,-rpath, v=${arg#-Wl,-rpath,} ;;
    \\        0:-Wl,--rpath,*) opt=-Wl,--rpath, v=${arg#-Wl,--rpath,} ;;
    \\        0:-Wl,-rpath=* | 0:-Wl,--rpath=* | 1:-rpath=* | 1:--rpath=*) opt=${arg%%=*}= v=${arg#*=} ;;
    \\    esac
    \\    if [ -n "$opt" ] && [[ $v != *,* ]]; then
    \\        drop_stubs "$v"
    \\        if [ $dropped = 1 ]; then
    \\            [ -n "$kept" ] && args+=("$opt$kept")
    \\            continue
    \\        fi
    \\    fi
    \\    args+=("$arg")
    \\done
    \\[ $info_only = 1 ] && link=0
    \\[ $link = 1 ] || exec "$real" "$@"
    \\if [ $linker = 0 ] && [ -n "${LIBRARY_PATH-}" ]; then
    \\    IFS=: read -r -a library_dirs <<< "$LIBRARY_PATH"
    \\    dirs+=("${library_dirs[@]}")
    \\fi
    \\extra=()
    \\seen=:
    \\eprefix=${EESSI_EPREFIX-}
    \\while [[ $eprefix == *//* ]]; do eprefix=${eprefix//\/\//\/}; done
    \\while [ "${eprefix%/}" != "$eprefix" ] && [ "$eprefix" != / ]; do eprefix=${eprefix%/}; done
    \\for d in "${dirs[@]}"; do
    \\    while [[ $d == *//* ]]; do d=${d//\/\//\/}; done
    \\    while [ "${d%/}" != "$d" ] && [ "$d" != / ]; do d=${d%/}; done
    \\    case $d in /?*) ;; *) continue ;; esac
    \\    case $d in *,* | *:*) continue ;; esac
    \\    case $d in /lib | /lib/* | /lib64 | /lib64/* | /usr | /usr/*) continue ;; esac
    \\    case $d in */stubs | */stubs/lib | */stubs/lib64 | */lib/stubs | */lib64/stubs) continue ;; esac
    \\    if [ -n "$eprefix" ]; then
    \\        case $d in "$eprefix" | "$eprefix"/*) continue ;; esac
    \\    fi
    \\    case $seen in *":$d:"*) continue ;; esac
    \\    seen=$seen$d:
    \\    if [ $linker = 1 ]; then extra+=(-rpath "$d"); else extra+=("-Wl,-rpath,$d"); fi
    \\done
    \\if [ $linker = 1 ]; then extra+=(--disable-new-dtags); else extra+=("-Wl,--disable-new-dtags"); fi
    \\exec "$real" "${args[@]}" "${extra[@]}"
    \\
;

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
/// directory, named by the names it holds and the script it writes.
pub fn directory(a: Allocator, env: *const std.process.Environ.Map, found: []const []const u8) Error![]const u8 {
    const cache = try cacheHome(a, env);
    const base = try std.fs.path.join(a, &.{ cache, "eb-local" });
    var h = std.hash.Wyhash.init(0);
    h.update(script);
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
/// and no one else can write; existing wrappers with the same bytes stay.
pub fn write(a: Allocator, dir: []const u8, found: []const []const u8) Error!void {
    if (std.fs.path.dirname(dir)) |parent| {
        if (fsx.statAt(fsx.cwd, parent, false)) |pst| {
            if (!pst.isDir() or pst.uid != linux.getuid()) return error.Unsafe;
        } else |_| {}
    }
    var first_missing: ?[]const u8 = null;
    {
        var probe: []const u8 = dir;
        while (probe.len > 1) {
            if (fsx.statAt(fsx.cwd, probe, false)) |_| break else |_| {}
            first_missing = probe;
            probe = std.fs.path.dirname(probe) orelse break;
        }
    }
    errdefer if (first_missing) |missing| fsx.deleteTree(a, fsx.cwd, missing) catch {};
    common.atomic.makedirs(dir) catch |e| return e;
    const st = try fsx.statAt(fsx.cwd, dir, false);
    if (!st.isDir() or st.uid != linux.getuid()) return error.Unsafe;
    if (std.fs.path.dirname(dir)) |parent| {
        const pst = try fsx.statAt(fsx.cwd, parent, false);
        if (!pst.isDir() or pst.uid != linux.getuid()) return error.Unsafe;
    }
    {
        var zb: [sys.path_max:0]u8 = undefined;
        const zp = try sys.z(&zb, dir);
        if (linux.errno(linux.fchmodat(linux.AT.FDCWD, zp.ptr, 0o700)) != .SUCCESS) return error.Unsafe;
    }
    for (found) |n| try put(a, try std.fs.path.join(a, &.{ dir, n }), script, 0o700);
    try put(a, try std.fs.path.join(a, &.{ dir, marker }), "", 0o600);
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
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/rpath-put-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const link = try std.fs.path.join(a, &.{ root, "clang" });
    var tb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink((try sys.z(&tb, root)).ptr, (try sys.z(&lb, link)).ptr)));
    try std.testing.expectError(error.Unsafe, put(std.testing.allocator, link, script, 0o700));
}

test "failed wrapper write leaves no marker or newly created directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/rpath-clean-{d}", .{ cwd, linux.getpid() });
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

test "wrapper script disables linking for llvm and intel info or analysis flags" {
    for ([_][]const u8{
        "--analyze",
        "--precompile",
        "-help",
        "--help-hidden",
        "-version",
        "-dumpmachine",
        "--print-*",
    }) |flag| {
        try std.testing.expect(std.mem.indexOf(u8, script, flag) != null);
    }
}

test "a compiler is unwrapped unless a wrapper of eb-local's or EasyBuild's comes first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/rpath-test-{d}", .{ cwd, linux.getpid() });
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

test "wrapper script recognizes --help=class flags as info-only" {
    try std.testing.expect(std.mem.indexOf(u8, script, "--help | --help=*") != null);
}

test "a shared object whose file name does not start with lib adds no run path" {
    const Io = struct {
        fn writeBytes(path: []const u8, bytes: []const u8, mode: u32) !void {
            const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, mode);
            defer sys.close(fd);
            try sys.writeAll(fd, bytes);
        }

        fn wrapStdout(exe: []const u8, argv: []const []const u8, envp: proc.Envp) ![]u8 {
            const r = try proc.run(std.testing.allocator, exe, argv, envp, .{
                .stdout_limit = 1 << 16,
                .stderr_limit = 4096,
                .timeout_ms = 10_000,
            });
            defer std.testing.allocator.free(r.stderr);
            errdefer std.testing.allocator.free(r.stdout);
            switch (r.term) {
                .exited => |code| if (code != 0) {
                    std.debug.print("wrapper exit {d} stderr:\n{s}\n", .{ code, r.stderr });
                    return error.TestUnexpectedResult;
                },
                .signaled => |sig| {
                    std.debug.print("wrapper signal {d} stderr:\n{s}\n", .{ sig, r.stderr });
                    return error.TestUnexpectedResult;
                },
            }
            return r.stdout;
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/rpath-soname-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(std.testing.allocator, fsx.cwd, root) catch {};
    const wrap = try std.fs.path.join(a, &.{ root, "wrap" });
    const real = try std.fs.path.join(a, &.{ root, "real" });
    const lib64 = try std.fs.path.join(a, &.{ root, "lib64" });
    const ver = try std.fs.path.join(a, &.{ root, "ver" });
    try common.atomic.makedirs(wrap);
    try common.atomic.makedirs(real);
    try common.atomic.makedirs(lib64);
    try common.atomic.makedirs(ver);

    const wrap_gcc = try std.fs.path.join(a, &.{ wrap, "gcc" });
    const real_gcc = try std.fs.path.join(a, &.{ real, "gcc" });
    try Io.writeBytes(wrap_gcc, script, 0o755);
    try Io.writeBytes(real_gcc, "#!/bin/bash\nprintf '%s\\n' \"$@\"\n", 0o755);
    try Io.writeBytes(try std.fs.path.join(a, &.{ wrap, marker }), "", 0o644);

    const plugin = try std.fs.path.join(a, &.{ lib64, "plugin.so" });
    const libfoo = try std.fs.path.join(a, &.{ lib64, "libfoo.so" });
    const versioned = try std.fs.path.join(a, &.{ ver, "libdemo.so.1" });
    try Io.writeBytes(plugin, "", 0o644);
    try Io.writeBytes(libfoo, "", 0o644);
    try Io.writeBytes(versioned, "", 0o644);

    var envb: common.env.Builder = .init(std.testing.allocator);
    defer envb.deinit();
    try envb.set("PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ wrap, real }));
    const envp = try envb.envp();

    const plugin_out = try Io.wrapStdout(wrap_gcc, &.{ wrap_gcc, "main.c", plugin }, envp);
    defer std.testing.allocator.free(plugin_out);
    const lib64_flag = try std.fmt.allocPrint(a, "-Wl,-rpath,{s}", .{lib64});
    if (std.mem.indexOf(u8, plugin_out, lib64_flag) != null) {
        std.debug.print("unexpected run path in:\n{s}\n", .{plugin_out});
    }
    try std.testing.expect(std.mem.indexOf(u8, plugin_out, lib64_flag) == null);

    const lib_out = try Io.wrapStdout(wrap_gcc, &.{ wrap_gcc, "main.c", libfoo }, envp);
    defer std.testing.allocator.free(lib_out);
    try std.testing.expect(std.mem.indexOf(u8, lib_out, lib64_flag) != null);

    const ver_out = try Io.wrapStdout(wrap_gcc, &.{ wrap_gcc, "main.c", versioned }, envp);
    defer std.testing.allocator.free(ver_out);
    const ver_flag = try std.fmt.allocPrint(a, "-Wl,-rpath,{s}", .{ver});
    try std.testing.expect(std.mem.indexOf(u8, ver_out, ver_flag) != null);
}

test "write rolls back newly created parent on makedirs failure and keeps dangling symlink" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/rpath-makedirs-rb-{d}", .{ here, linux.getpid() });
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
    try std.testing.expectError(error.NotFound, write(a, under_dangling, &.{"gcc"}));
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
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/rpath-rsp-{d}", .{ cwd, linux.getpid() });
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
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/rpath-big-{d}", .{ cwd, linux.getpid() });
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
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/rpath-ccache-{d}", .{ cwd, linux.getpid() });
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

    const wrap_gcc = try std.fs.path.join(a, &.{ wrap, "gcc" });
    const shim_gcc = try std.fs.path.join(a, &.{ ccache_dir, "gcc" });
    const real_gcc = try std.fs.path.join(a, &.{ real, "gcc" });
    const libfoo = try std.fs.path.join(a, &.{ dep, "libfoo.so.3" });
    try writeBytes(wrap_gcc, script, 0o755);
    try writeBytes(try std.fs.path.join(a, &.{ wrap, marker }), "", 0o644);
    try writeBytes(libfoo, "", 0o644);
    // Simulate ccache: searches PATH from the start, skipping only its own directory.
    const shim_src = try std.fmt.allocPrint(a,
        \\#!/bin/bash
        \\self="{s}"
        \\IFS=: read -r -a ds <<< "$PATH"
        \\for d in "${{ds[@]}}"; do
        \\    [ "$d" = "$self" ] && continue
        \\    if [ -x "$d/gcc" ]; then exec "$d/gcc" "$@"; fi
        \\done
        \\exit 127
        \\
    , .{ccache_dir});
    try writeBytes(shim_gcc, shim_src, 0o755);
    try writeBytes(real_gcc, "#!/bin/bash\nprintf '%s\\n' \"$@\"\n", 0o755);

    var envb: common.env.Builder = .init(std.testing.allocator);
    defer envb.deinit();
    try envb.set("PATH", try std.fmt.allocPrint(a, "{s}:{s}:{s}:/usr/bin:/bin", .{ wrap, ccache_dir, real }));
    const envp = try envb.envp();

    const r = try proc.run(std.testing.allocator, wrap_gcc, &.{ wrap_gcc, "main.c", libfoo, "-o", "prog" }, envp, .{
        .stdout_limit = 1 << 16,
        .stderr_limit = 4096,
        .timeout_ms = 10_000,
    });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    const exit_code: u8 = switch (r.term) {
        .exited => |code| code,
        .signaled => 255,
    };
    try std.testing.expectEqual(@as(u8, 0), exit_code);
    const flag = try std.fmt.allocPrint(a, "-Wl,-rpath,{s}", .{dep});
    const first = std.mem.indexOf(u8, r.stdout, flag);
    try std.testing.expect(first != null);
    // Flag must appear exactly once (no wrapper re-entry through ccache).
    try std.testing.expect(std.mem.indexOfPos(u8, r.stdout, first.? + flag.len, flag) == null);
}
