//! `dev --static`: compiler lines, flags and the link shim.
//! The cache check and the shim install run before the dev prelude, because
//! they do not need the compilers. The family, gcc and libc probes run after
//! the modules and the build environment, so the real compilers are the ones
//! those put on `PATH`. The files on `PATH` are a two-line POSIX script.
//! Filtering the link arguments is done here, with the response-file parser
//! in `rpath.zig`, so a shell never has to read `@file` itself.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const rpath = @import("rpath.zig");
const testscratch = @import("testscratch.zig");
const Allocator = std.mem.Allocator;

/// `off` leaves `dev` as it is. `exec` passes `-static`. `pie` passes
/// `-fPIE` and `-static-pie`. `musl` uses zig for C and C++.
pub const Mode = enum { off, exec, pie, musl };

/// A directory holding this file is the static shim, which a search skips.
pub const marker = ".eb-local-static";

/// Compilers and `ld` that `dev --static` puts first on `PATH`.
/// The GCC build environment wraps `gfortran` for F77, F90 and FC.
/// It does not wrap `f77` or `f95`.
pub const shim_names = [_][]const u8{ "gcc", "g++", "cc", "c++", "gfortran", "ld" };

/// `exec`, `pie`, `musl` or `off`, or null when `text` is not one of them.
pub fn parseMode(text: []const u8) ?Mode {
    return std.meta.stringToEnum(Mode, text);
}

/// One row is one `uname -m`. `targetCpu` and the shell functions
/// `eb_local_zig_arch` and `eb_local_zig_mcpu` both read it. Plain
/// `arm-linux-musl` is armv7-a with NEON. Plain `x86-linux-musl` emits
/// `cmov` and `movss`. armv8l, x86_64, aarch64 and ppc64le keep the target
/// CPU. zig 0.17.1 names the armv7 features `neon`, `d32` and `vfp3d16`.
/// A 32-bit armv8 runs the plain arm target, which is armv7 with a hard float.
const CpuRow = struct {
    uname: []const u8,
    arch: []const u8,
    mcpu: []const u8 = "",
    rust: []const u8 = "",
};

const cpu_rows = [_]CpuRow{
    .{ .uname = "armv6l", .arch = "arm", .mcpu = "arm1176jzf_s", .rust = "arm-unknown-linux-musleabihf" },
    .{ .uname = "armv7l", .arch = "arm", .mcpu = "cortex_a9-neon-d32+vfp3d16", .rust = "armv7-unknown-linux-musleabihf" },
    .{ .uname = "armv8l", .arch = "arm", .rust = "armv7-unknown-linux-musleabihf" },
    .{ .uname = "i386", .arch = "x86", .mcpu = "i586", .rust = "i586-unknown-linux-musl" },
    .{ .uname = "i586", .arch = "x86", .mcpu = "i586", .rust = "i586-unknown-linux-musl" },
    .{ .uname = "i686", .arch = "x86", .mcpu = "i686", .rust = "i686-unknown-linux-musl" },
    .{ .uname = "ppc64le", .arch = "powerpc64le", .rust = "powerpc64le-unknown-linux-musl" },
};

/// `uname -m` as the zig arch, the `-mcpu` that machine can run, and the
/// musl Rust triple when it is not `{arch}-unknown-linux-musl`.
const TargetCpu = struct {
    arch: []const u8,
    mcpu: []const u8 = "",
    rust: []const u8 = "",
};

/// The zig arch, the `-mcpu` value, and the musl Rust triple for `machine`.
pub fn targetCpu(machine: []const u8) TargetCpu {
    for (cpu_rows) |row| if (std.mem.eql(u8, machine, row.uname))
        return .{ .arch = row.arch, .mcpu = row.mcpu, .rust = row.rust };
    return .{ .arch = machine };
}

/// The shell functions, written from `cpu_rows`, so the `-mcpu` the script
/// prints is the one `targetCpu` returns.
fn appendMachineShell(a: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    try out.appendSlice(a,
        \\eb_local_zig_arch() {
        \\    local machine
        \\    machine=$(uname -m)
        \\    case $machine in
        \\
    );
    for (cpu_rows, 0..) |row, i| {
        var seen = false;
        for (cpu_rows[0..i]) |prev| if (std.mem.eql(u8, prev.arch, row.arch)) {
            seen = true;
        };
        if (seen) continue;
        try out.appendSlice(a, "        ");
        var first = true;
        for (cpu_rows) |peer| {
            if (!std.mem.eql(u8, peer.arch, row.arch)) continue;
            if (!first) try out.append(a, '|');
            first = false;
            try out.appendSlice(a, peer.uname);
        }
        try out.print(a, ") machine={s} ;;\n", .{row.arch});
    }
    try out.appendSlice(a,
        \\    esac
        \\    printf '%s\n' "$machine"
        \\}
        \\eb_local_zig_mcpu() {
        \\    case $(uname -m) in
        \\
    );
    var i: usize = 0;
    while (i < cpu_rows.len) {
        if (cpu_rows[i].mcpu.len == 0) {
            i += 1;
            continue;
        }
        const mcpu = cpu_rows[i].mcpu;
        var j = i + 1;
        while (j < cpu_rows.len and std.mem.eql(u8, cpu_rows[j].mcpu, mcpu)) : (j += 1) {}
        try out.appendSlice(a, "        ");
        for (cpu_rows[i..j], 0..) |row, k| {
            if (k != 0) try out.append(a, '|');
            try out.appendSlice(a, row.uname);
        }
        try out.print(a, ") printf '%s\\n' -mcpu={s} ;;\n", .{mcpu});
        i = j;
    }
    try out.appendSlice(a,
        \\    esac
        \\}
        \\
    );
}

/// `machine` as a zig arch name. zig 0.17.1 accepts `arm-linux-musl` and
/// rejects `armv7l-linux-musl`.
fn zigArchName(machine: []const u8) []const u8 {
    return targetCpu(machine).arch;
}

/// The musl Rust triple for `machine`. A known triple is returned as it
/// stands. Anything else is `{arch}-unknown-linux-musl` written into `buf`.
pub fn muslTriple(machine: []const u8, buf: []u8) []const u8 {
    const spec = targetCpu(machine);
    if (spec.rust.len != 0) return spec.rust;
    const suffix = "-unknown-linux-musl";
    if (spec.arch.len + suffix.len > buf.len) return "x86_64-unknown-linux-musl";
    @memcpy(buf[0..spec.arch.len], spec.arch);
    @memcpy(buf[spec.arch.len..][0..suffix.len], suffix);
    return buf[0 .. spec.arch.len + suffix.len];
}

const family_guard =
    \\if [ -n "${EBROOTLLVMMINCOMPILERS-}" ] || [ -n "${EBROOTINTELMINCOMPILERS-}" ] || [ -n "${EBROOTNVHPC-}" ]; then
    \\    echo "eb-local: dev --static refuses the loaded compilers because they are not the GCC ones" >&2
    \\    return 1
    \\fi
    \\
;

const real_head =
    \\_eb_local_real() {
    \\    _eb_local_name=$1
    \\    _eb_local_rest="${PATH-}:"
    \\    while [ -n "$_eb_local_rest" ]; do
    \\        _eb_local_ent=${_eb_local_rest%%:*}
    \\        _eb_local_rest=${_eb_local_rest#*:}
    \\        [ -n "$_eb_local_ent" ] || _eb_local_ent=.
    \\
;

const real_tail =
    \\            continue
    \\        fi
    \\        case $_eb_local_ent in
    \\            */rpath_wrappers/"$_eb_local_name"_wrapper|*/rpath_wrappers/"$_eb_local_name"_wrapper/*) continue ;;
    \\        esac
    \\        if [ -f "$_eb_local_ent/$_eb_local_name" ] && [ -x "$_eb_local_ent/$_eb_local_name" ]; then
    \\            printf '%s\n' "$_eb_local_ent/$_eb_local_name"
    \\            return 0
    \\        fi
    \\    done
    \\    return 1
    \\}
    \\
;

const static_locals =
    \\local _eb_local_cc _eb_local_cxx _eb_local_fc _eb_local_libc _eb_local_zig _eb_local_zig_mcpu _eb_local_static_root _eb_local_static_dir
    \\
;

const static_done =
    \\_eb_local_static_done() {
    \\    unset -f _eb_local_real eb_local_zig_arch eb_local_zig_mcpu _eb_local_static_checks _eb_local_static_done
    \\    unset _eb_local_cc _eb_local_cxx _eb_local_fc _eb_local_libc _eb_local_zig _eb_local_zig_mcpu _eb_local_static_root _eb_local_static_dir
    \\}
    \\
;

const glibc_probe =
    \\if ! _eb_local_cc=$(_eb_local_real gcc); then
    \\    echo "eb-local: dev --static found no gcc outside the run-path wrappers" >&2
    \\    return 1
    \\fi
    \\if _eb_local_cxx=$(_eb_local_real g++); then :; fi
    \\if _eb_local_fc=$(_eb_local_real gfortran); then :; fi
    \\_eb_local_libc=$("$_eb_local_cc" -print-file-name=libc.a 2>/dev/null || true)
    \\case ${_eb_local_libc:-libc.a} in
    \\    */*) ;;
    \\    *)
    \\        echo "eb-local: dev --static refuses this compatibility layer because gcc -print-file-name=libc.a returned ${_eb_local_libc:-libc.a}" >&2
    \\        return 1
    \\        ;;
    \\esac
    \\unset _eb_local_libc
    \\
;

const glibc_export =
    \\export CC="$_eb_local_cc"
    \\if [ -n "${_eb_local_cxx-}" ]; then export CXX="$_eb_local_cxx"; fi
    \\if [ -n "${_eb_local_fc-}" ]; then
    \\    export FC="$_eb_local_fc"
    \\    export F77="$_eb_local_fc"
    \\    export F90="$_eb_local_fc"
    \\fi
    \\
;

const exec_flags =
    \\case " ${LDFLAGS-} " in
    \\    *" -static "*) ;;
    \\    *) LDFLAGS="${LDFLAGS:+$LDFLAGS }-static" ;;
    \\esac
    \\export LDFLAGS
    \\CMAKE_ARGS="${CMAKE_ARGS:+$CMAKE_ARGS }-DBUILD_SHARED_LIBS=OFF"
    \\CMAKE_ARGS="${CMAKE_ARGS:+$CMAKE_ARGS }-DCMAKE_EXE_LINKER_FLAGS=-static"
    \\export CMAKE_ARGS
    \\
;

const pie_flags =
    \\case " ${CFLAGS-} " in
    \\    *" -fPIE "*) ;;
    \\    *) CFLAGS="${CFLAGS:+$CFLAGS }-fPIE" ;;
    \\esac
    \\export CFLAGS
    \\case " ${CXXFLAGS-} " in
    \\    *" -fPIE "*) ;;
    \\    *) CXXFLAGS="${CXXFLAGS:+$CXXFLAGS }-fPIE" ;;
    \\esac
    \\export CXXFLAGS
    \\case " ${FFLAGS-} " in
    \\    *" -fPIE "*) ;;
    \\    *) FFLAGS="${FFLAGS:+$FFLAGS }-fPIE" ;;
    \\esac
    \\export FFLAGS
    \\case " ${FCFLAGS-} " in
    \\    *" -fPIE "*) ;;
    \\    *) FCFLAGS="${FCFLAGS:+$FCFLAGS }-fPIE" ;;
    \\esac
    \\export FCFLAGS
    \\case " ${LDFLAGS-} " in
    \\    *" -static-pie "*) ;;
    \\    *) LDFLAGS="${LDFLAGS:+$LDFLAGS }-fPIE -static-pie" ;;
    \\esac
    \\export LDFLAGS
    \\CMAKE_ARGS="${CMAKE_ARGS:+$CMAKE_ARGS }-DBUILD_SHARED_LIBS=OFF"
    \\CMAKE_ARGS="${CMAKE_ARGS:+$CMAKE_ARGS }-DCMAKE_EXE_LINKER_FLAGS=-fPIE;-static-pie"
    \\export CMAKE_ARGS
    \\
;

const musl_cmake =
    \\CMAKE_ARGS="${CMAKE_ARGS:+$CMAKE_ARGS }-DBUILD_SHARED_LIBS=OFF"
    \\export CMAKE_ARGS
    \\
;

const pkg_and_meson =
    \\EB_LOCAL_MESON_INSTALL_RPATH=
    \\export EB_LOCAL_MESON_INSTALL_RPATH
    \\# meson --default-library=static --prefer-static
    \\case " ${PKG_CONFIG-} " in
    \\    *" --static "*) ;;
    \\    "  ") PKG_CONFIG="pkg-config --static" ;;
    \\    *) PKG_CONFIG="${PKG_CONFIG} --static" ;;
    \\esac
    \\export PKG_CONFIG
    \\
;

/// The cache check and the shim install. Emitted before the dev prelude, so
/// a relative cache or a refused shim returns 2 before any name is changed.
/// The mode reaches `__static-shims` on that command only. The locals stay
/// for the probes and the exports; no function is defined here, so a prelude
/// return does not leave one behind.
pub fn cacheLines(a: Allocator, mode: Mode) Allocator.Error![]const u8 {
    if (mode == .off) return a.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, static_locals);
    var exe_buf: [sys.path_max]u8 = undefined;
    const exe = fsx.selfExe(&exe_buf);
    const exe_q = if (exe) |p| try common.pytext.shellQuote(a, p) else "eb-local";
    defer if (exe != null) a.free(exe_q);
    try out.print(a,
        \\_eb_local_static_root=${{XDG_CACHE_HOME:-${{HOME:-}}/.cache}}
        \\case $_eb_local_static_root in
        \\    /*) ;;
        \\    *)
        \\        echo "eb-local: dev --static needs an absolute HOME or XDG_CACHE_HOME" >&2
        \\        return 2
        \\        ;;
        \\esac
        \\_eb_local_static_dir=$_eb_local_static_root/eb-local/static-{s}
        \\EB_LOCAL_DEV_STATIC={s} {s} __static-shims || return 2
        \\
    , .{ @tagName(mode), @tagName(mode), exe_q });
    return try out.toOwnedSlice(a);
}

/// The family, gcc and libc probes. They run after the modules, because
/// they read the compilers those put on `PATH`. musl records zig instead of
/// asking gcc for `libc.a`. `zig_quoted` is that program, already
/// shell-quoted. One exit then runs `on_fail` and returns 2, before the
/// rpath settings and the exports, so the caller can put back the names the
/// prelude already changed.
pub fn probeLines(a: Allocator, mode: Mode, zig_quoted: ?[]const u8, on_fail: []const u8) Allocator.Error![]const u8 {
    if (mode == .off) return a.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, static_done);
    try out.appendSlice(a, "_eb_local_static_checks() {\n");
    try out.appendSlice(a, family_guard);
    try out.appendSlice(a, real_head);
    try out.print(a, "        if [ -e \"$_eb_local_ent/{s}\" ] || [ -e \"$_eb_local_ent/{s}\" ]; then\n", .{ rpath.marker, marker });
    try out.appendSlice(a, real_tail);
    if (mode == .musl) {
        const zig = zig_quoted orelse "zig";
        try appendMachineShell(a, &out);
        try out.print(a,
            \\_eb_local_zig={s}
            \\_eb_local_zig_mcpu=$(eb_local_zig_mcpu)
            \\
        , .{zig});
    } else try out.appendSlice(a, glibc_probe);
    try out.appendSlice(a,
        \\unset -f _eb_local_real
        \\return 0
        \\}
        \\if ! _eb_local_static_checks; then
        \\    _eb_local_static_done
        \\
    );
    if (on_fail.len > 0) try out.appendSlice(a, on_fail);
    try out.appendSlice(a,
        \\    unset eb_local_dev_saved_base
        \\    return 2
        \\fi
        \\
    );
    return try out.toOwnedSlice(a);
}

/// The exports. They run after `installed_rpath_settings`, so the meson
/// rpath those lines built is emptied here and the static cmake flags are
/// appended after `-DCMAKE_SKIP_RPATH=ON`.
pub fn exportLines(a: Allocator, mode: Mode) Allocator.Error![]const u8 {
    if (mode == .off) return a.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "export EB_LOCAL_DEV_STATIC={s}\n\n", .{@tagName(mode)});
    if (mode == .musl) {
        try out.appendSlice(a,
            \\export EB_LOCAL_DEV_ZIG="$_eb_local_zig"
            \\export CC="$_eb_local_zig cc -target $(eb_local_zig_arch)-linux-musl${_eb_local_zig_mcpu:+ $_eb_local_zig_mcpu} -static"
            \\export CXX="$_eb_local_zig c++ -target $(eb_local_zig_arch)-linux-musl${_eb_local_zig_mcpu:+ $_eb_local_zig_mcpu} -static"
            \\unset -f eb_local_zig_arch eb_local_zig_mcpu
            \\unset _eb_local_zig_mcpu
            \\
        );
    } else try out.appendSlice(a, glibc_export);
    // gcc copies LD_RUN_PATH into DT_RUNPATH when the link has no -Wl,-rpath.
    // The shim drops that flag, so the variable has to be gone before gcc runs.
    try out.appendSlice(a, "unset LD_RUN_PATH\n");
    switch (mode) {
        .off => {},
        .exec => try out.appendSlice(a, exec_flags),
        .pie => try out.appendSlice(a, pie_flags),
        .musl => try out.appendSlice(a, musl_cmake),
    }
    try out.appendSlice(a, pkg_and_meson);
    try out.appendSlice(a,
        \\case ":${PATH-}:" in
        \\    *":$_eb_local_static_dir:"*) ;;
        \\    *) PATH="$_eb_local_static_dir${PATH:+:$PATH}" ;;
        \\esac
        \\export PATH
        \\_eb_local_static_done
        \\
    );
    return try out.toOwnedSlice(a);
}

/// The cache lines, the probes and the exports, in that order. `dev` inserts
/// the rpath settings between the probes and the exports.
pub fn lines(a: Allocator, mode: Mode, zig_quoted: ?[]const u8, on_fail: []const u8) Allocator.Error![]const u8 {
    const cache = try cacheLines(a, mode);
    defer a.free(cache);
    const probes = try probeLines(a, mode, zig_quoted, on_fail);
    defer a.free(probes);
    const exports = try exportLines(a, mode);
    defer a.free(exports);
    return try std.fmt.allocPrint(a, "{s}{s}{s}", .{ cache, probes, exports });
}

/// The link arguments with run-path options removed. `@file` is expanded
/// first, including a file named from `-Wl` or `-Xlinker`, so a nested
/// `-rpath` is dropped rather than handed to the linker. A response file
/// gcc would refuse is an error.
pub fn filtered(a: Allocator, tool: []const u8, args: []const []const u8) rpath.ExpandError![]const []const u8 {
    const ld = std.mem.eql(u8, tool, "ld");
    const expanded = try rpath.expandAtFiles(a, args);
    defer {
        for (expanded) |w| a.free(w);
        a.free(expanded);
    }
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |w| a.free(w);
        out.deinit(a);
    }
    var i: usize = 0;
    while (i < expanded.len) {
        if (linkerWord(expanded[i])) {
            var link: std.ArrayList([]const u8) = .empty;
            defer {
                for (link.items) |word| a.free(word);
                link.deinit(a);
            }
            while (i < expanded.len and linkerWord(expanded[i])) {
                if (std.mem.eql(u8, expanded[i], "-Xlinker")) {
                    i += 1;
                    if (i >= expanded.len) break;
                    try appendLinkerWord(a, &link, expanded[i]);
                    i += 1;
                } else {
                    if (try rpath.wlFields(a, expanded[i])) |fields| {
                        defer a.free(fields);
                        for (fields) |field| try appendLinkerWord(a, &link, field);
                    }
                    i += 1;
                }
            }
            if (try emitLink(a, &out, link.items, ld)) dropForwarded(expanded, &i);
            continue;
        }
        const w = expanded[i];
        if (dropName(w)) {
            i += 1;
            dropOperand(expanded, &i);
            continue;
        }
        if (dropWhole(w, ld, false)) {
            i += 1;
            continue;
        }
        try out.append(a, try a.dupe(u8, w));
        i += 1;
    }
    return try out.toOwnedSlice(a);
}

fn linkerWord(w: []const u8) bool {
    return std.mem.eql(u8, w, "-Xlinker") or std.mem.startsWith(u8, w, "-Wl,");
}

/// The operand of a bare run-path flag, including `ld -rpath`. `-Xlinker`
/// introduces that operand, and a following `-Wl,…` word is the operand itself.
fn dropOperand(args: []const []const u8, i: *usize) void {
    if (i.* >= args.len) return;
    if (std.mem.eql(u8, args[i.*], "-Xlinker")) {
        i.* += 1;
        if (i.* < args.len) i.* += 1;
        return;
    }
    i.* += 1;
}

/// The next driver word after a `-Wl` or `-Xlinker` group that ended on
/// `-rpath`. gcc forwards a path, a `-l` name, or the value of `-Xlinker`.
/// `-o`, `-L…`, `-static`, `-shared`, `-pie`, `-f…` and `-pthread` stay.
fn dropForwarded(args: []const []const u8, i: *usize) void {
    if (i.* >= args.len) return;
    const w = args[i.*];
    if (std.mem.eql(u8, w, "-Xlinker")) {
        i.* += 1;
        if (i.* < args.len) i.* += 1;
        return;
    }
    if (w.len == 0 or w[0] != '-' or std.mem.startsWith(u8, w, "-l")) i.* += 1;
}

fn appendLinkerWord(a: Allocator, link: *std.ArrayList([]const u8), word: []const u8) rpath.ExpandError!void {
    if (word.len >= 2 and word[0] == '@') {
        const inner = try rpath.expandAtFiles(a, &.{word});
        defer {
            for (inner) |w| a.free(w);
            a.free(inner);
        }
        for (inner) |w| try link.append(a, try a.dupe(u8, w));
        return;
    }
    try link.append(a, try a.dupe(u8, word));
}

fn emitLink(a: Allocator, out: *std.ArrayList([]const u8), words: []const []const u8, ld: bool) Allocator.Error!bool {
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(a);
    var pending = false;
    for (words) |w| {
        if (pending) {
            pending = false;
            continue;
        }
        if (dropName(w)) {
            pending = true;
            continue;
        }
        if (dropWhole(w, ld, true)) continue;
        try kept.append(a, w);
    }
    if (kept.items.len == 0) return pending;
    var comma = false;
    for (kept.items) |w| if (std.mem.indexOfScalar(u8, w, ',') != null) {
        comma = true;
        break;
    };
    if (comma) {
        for (kept.items) |w| {
            try out.append(a, try a.dupe(u8, "-Xlinker"));
            try out.append(a, try a.dupe(u8, w));
        }
        return pending;
    }
    var joined: std.ArrayList(u8) = .empty;
    try joined.appendSlice(a, "-Wl");
    for (kept.items) |w| {
        try joined.append(a, ',');
        try joined.appendSlice(a, w);
    }
    try out.append(a, try joined.toOwnedSlice(a));
    return pending;
}

fn dropName(w: []const u8) bool {
    return std.mem.eql(u8, w, "-rpath") or std.mem.eql(u8, w, "--rpath") or std.mem.eql(u8, w, "-R");
}

/// Clang's remark switches. Anything else that starts with `-R` is a run path,
/// including `-Rfile…`, `-Rfiles/…` and `-Rpass/…`.
fn clangRemark(w: []const u8) bool {
    const stems = [_][]const u8{ "-Rpass-missed", "-Rpass-analysis", "-Rpass" };
    for (stems) |stem| {
        if (std.mem.eql(u8, w, stem)) return true;
        if (w.len > stem.len and std.mem.startsWith(u8, w, stem) and w[stem.len] == '=') return true;
    }
    return false;
}

/// `-rpath=`, `--rpath=` and `--enable-new-dtags` are run-path flags.
/// `--enable-new-dtags` selects `DT_RUNPATH`, so the shim drops it.
/// `--disable-new-dtags` stays. A compiler keeps Clang's remark flags.
/// Inside a linker list, and on the `ld` shim, every `-R…` word is a run path.
fn dropWhole(w: []const u8, ld: bool, in_link: bool) bool {
    if (std.mem.startsWith(u8, w, "-rpath=")) return true;
    if (std.mem.startsWith(u8, w, "--rpath=")) return true;
    if (std.mem.eql(u8, w, "--enable-new-dtags")) return true;
    if (w.len < 3 or w[0] != '-' or w[1] != 'R') return false;
    if (!ld and !in_link and clangRemark(w)) return false;
    return true;
}

fn compiling(tool: []const u8, args: []const []const u8) bool {
    if (std.mem.eql(u8, tool, "ld")) return false;
    if (args.len == 0) return true;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "-E") or std.mem.eql(u8, arg, "-S") or std.mem.eql(u8, arg, "-M") or std.mem.eql(u8, arg, "-MM")) return true;
    }
    return false;
}

const long_argv = 32 * 1024;

fn stop(code: u8, msg: []const u8) noreturn {
    var buf: [240]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "eb-local: {s}\n", .{msg}) catch "eb-local: static link failed\n";
    _ = linux.write(2, line.ptr, line.len);
    linux.exit_group(code);
}

/// What was already at a path the shim install wanted to create or replace.
pub const Fault = error{
    Symlink,
    Directory,
    RegularFile,
    UidMismatch,
};

/// Write the shims into the caller's cache. A symlink, a directory, a
/// regular file or another user's directory is refused, and the write
/// itself does not follow a symlink.
pub fn install(a: Allocator, env: *const std.process.Environ.Map) (rpath.Error || Fault || common.atomic.Error)!void {
    const mode_text = env.get("EB_LOCAL_DEV_STATIC") orelse return error.Unsafe;
    const mode = parseMode(mode_text) orelse return error.Unsafe;
    if (mode == .off) return error.Unsafe;
    const cache = try rpath.cacheHome(a, env);
    const parent = try std.fs.path.join(a, &.{ cache, "eb-local" });
    const dir = try std.fmt.allocPrint(a, "{s}/static-{s}", .{ parent, @tagName(mode) });
    if (try pathIsLink(parent) or try pathIsLink(dir)) return error.Symlink;
    try privateAncestor(parent);
    try ensureDir(dir);
    try privateAncestor(parent);
    var exe_buf: [sys.path_max]u8 = undefined;
    const exe = fsx.selfExe(&exe_buf) orelse return error.Unsafe;
    const exe_q = try common.pytext.shellQuote(a, exe);
    try putShim(a, try std.fs.path.join(a, &.{ dir, marker }), "", 0o600);
    for (shim_names) |name| {
        const text = try std.fmt.allocPrint(a, "#!/bin/sh\nexec {s} __static-link {s} \"$@\"\n", .{ exe_q, name });
        try putShim(a, try std.fs.path.join(a, &.{ dir, name }), text, 0o700);
    }
}

fn pathIsLink(path: []const u8) (rpath.Error || Fault)!bool {
    const st = fsx.statAt(fsx.cwd, path, false) catch |e| switch (e) {
        error.NotFound => return false,
        else => return error.Unsafe,
    };
    return st.isLink();
}

fn privateAncestor(path: []const u8) (rpath.Error || Fault)!void {
    const st = fsx.statAt(fsx.cwd, path, false) catch |e| switch (e) {
        error.NotFound => return,
        else => return error.Unsafe,
    };
    if (directoryFault(st)) |e| return e;
    if (st.perm() & 0o022 == 0) return;
    const fd = fsx.openDir(fsx.cwd, path, false) catch return error.Unsafe;
    defer sys.close(fd);
    sys.fchmod(fd, 0o700) catch |e| return e;
    const again = fsx.fstat(fd) catch |e| return e;
    if (directoryFault(again)) |fault| return fault;
    if (again.perm() & 0o022 != 0) return error.Unsafe;
}

fn directoryFault(st: anytype) ?Fault {
    if (st.isLink()) return error.Symlink;
    if (!st.isDir()) return error.RegularFile;
    if (st.uid != linux.getuid()) return error.UidMismatch;
    return null;
}

fn ensureDir(dir: []const u8) (rpath.Error || Fault)!void {
    if (fsx.statAt(fsx.cwd, dir, false)) |st| {
        if (directoryFault(st)) |e| return e;
    } else |_| {
        common.atomic.makedirs(dir) catch |e| return e;
    }
    const fd = try fsx.openDir(fsx.cwd, dir, false);
    defer sys.close(fd);
    try sys.fchmod(fd, 0o700);
    const st = try fsx.fstat(fd);
    if (directoryFault(st)) |e| return e;
    if (st.perm() & 0o022 != 0) return error.Unsafe;
}

fn putShim(a: Allocator, path: []const u8, bytes: []const u8, mode: u32) (rpath.Error || Fault || common.atomic.Error)!void {
    if (fsx.statAt(fsx.cwd, path, false)) |st| {
        if (st.isLink()) return error.Symlink;
        if (st.isDir()) return error.Directory;
    } else |_| {}
    if (fsx.openRegular(fsx.cwd, path, false)) |f| {
        defer sys.close(f.fd);
        const old = fsx.readAll(a, f.fd, bytes.len + 1) catch null;
        if (old) |o| {
            defer a.free(o);
            if (o.len == bytes.len and std.mem.eql(u8, o, bytes) and f.stat.perm() == mode and f.stat.uid == linux.getuid()) return;
        }
    } else |_| {}
    var why: common.atomic.Why = .{};
    defer why.deinit(a);
    // A full disk or a directory the caller cannot write is that error.
    // A symlink or a directory standing where the shim goes is its own fault.
    try common.atomic.atomicWrite(a, path, bytes, .{ .mode = mode }, &why);
}

/// Replace this process with the real tool. A compile is passed through.
/// musl rewrites C and C++ through zig. A link drops run-path options and,
/// except for `ld` and musl, appends the mode's static flag.
pub fn execTool(a: Allocator, env: *const std.process.Environ.Map, envp: proc.Envp, tool: []const u8, args: []const []const u8) noreturn {
    const mode = parseMode(env.get("EB_LOCAL_DEV_STATIC") orelse "exec") orelse stop(2, "EB_LOCAL_DEV_STATIC is not a static mode");
    if (mode == .musl and cOrCxx(tool)) {
        const use = if (compiling(tool, args)) args else filterOrStop(a, tool, args);
        execZig(a, env, envp, tool, use, !compiling(tool, args));
    }
    const real = findReal(a, env, tool) orelse stop(127, "the static shim found no real compiler on PATH");
    if (compiling(tool, args)) {
        var full = a.alloc([]const u8, args.len + 1) catch stop(2, "out of memory");
        full[0] = real;
        @memcpy(full[1..], args);
        execAt(a, envp, tool, full);
    }
    const kept = filterOrStop(a, tool, args);
    const with_flag = appendMode(a, mode, tool, kept);
    const packed_args = packLong(a, env, mode, with_flag);
    const full = a.alloc([]const u8, packed_args.len + 1) catch stop(2, "out of memory");
    full[0] = real;
    @memcpy(full[1..], packed_args);
    execAt(a, envp, tool, full);
}

fn cOrCxx(tool: []const u8) bool {
    return std.mem.eql(u8, tool, "gcc") or std.mem.eql(u8, tool, "g++") or std.mem.eql(u8, tool, "cc") or std.mem.eql(u8, tool, "c++");
}

fn filterOrStop(a: Allocator, tool: []const u8, args: []const []const u8) []const []const u8 {
    return filtered(a, tool, args) catch |e| switch (e) {
        error.Directory => stop(2, "a response file is a directory"),
        error.NotRegular => stop(2, "a response file is not a regular file"),
        error.ReadFailed => stop(2, "a response file could not be read"),
        error.TooDeep => stop(2, "response files are nested too deeply"),
        error.TooMany => stop(2, "too many response files"),
        error.TooBig => stop(2, "a response file is too large"),
        error.OutOfMemory => stop(2, "out of memory"),
    };
}

fn refusesStatic(arg: []const u8) bool {
    if (std.mem.eql(u8, arg, "-shared") or std.mem.eql(u8, arg, "-Bdynamic") or std.mem.eql(u8, arg, "-Wl,-shared") or std.mem.eql(u8, arg, "-Wl,-Bdynamic")) return true;
    return std.mem.startsWith(u8, arg, "-Wl,") and std.mem.indexOf(u8, arg, "-Bdynamic") != null;
}

fn appendMode(a: Allocator, mode: Mode, tool: []const u8, args: []const []const u8) []const []const u8 {
    if (std.mem.eql(u8, tool, "ld") or mode != .exec and mode != .pie) return args;
    for (args) |arg| if (refusesStatic(arg)) stop(2, "a static link refuses -shared or -Bdynamic");
    const extra: []const []const u8 = if (mode == .pie) &.{ "-fPIE", "-static-pie" } else &.{"-static"};
    const out = a.alloc([]const u8, args.len + extra.len) catch stop(2, "out of memory");
    @memcpy(out[0..args.len], args);
    @memcpy(out[args.len..], extra);
    return out;
}

fn packLong(a: Allocator, env: *const std.process.Environ.Map, mode: Mode, args: []const []const u8) []const []const u8 {
    // gcc 15.2 buildargv deletes a backslash-newline, so a newline inside a
    // response file can come back as an option. Refuse it; do not delete it.
    for (args) |w| if (std.mem.indexOfScalar(u8, w, '\n') != null) stop(2, "a link argument contains a newline");
    var total: usize = 0;
    for (args) |w| total +|= w.len +| 1;
    if (total < long_argv) return args;
    const cache = rpath.cacheHome(a, env) catch stop(2, "no cache directory for a long link line");
    const dir = std.fmt.allocPrint(a, "{s}/eb-local/static-{s}", .{ cache, @tagName(mode) }) catch stop(2, "out of memory");
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    const path = std.fmt.allocPrint(a, "{s}/.args-{d}-{d}", .{ dir, linux.getpid(), ts.nsec }) catch stop(2, "out of memory");
    const text = rpath.writeResponse(a, args) catch |e| switch (e) {
        error.OutOfMemory => stop(2, "out of memory"),
        error.Newline => stop(2, "a link argument contains a newline"),
    };
    var why: common.atomic.Why = .{};
    defer why.deinit(a);
    common.atomic.atomicWrite(a, path, text, .{ .mode = 0o600 }, &why) catch stop(2, "cannot write the response file for a long link line");
    const at = std.fmt.allocPrint(a, "@{s}", .{path}) catch stop(2, "out of memory");
    const out = a.alloc([]const u8, 1) catch stop(2, "out of memory");
    out[0] = at;
    return out;
}

fn findReal(a: Allocator, env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const path = env.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |ent| {
        const dir = if (ent.len == 0) "." else ent;
        if (dirMarked(a, dir)) continue;
        if (isWrapperDir(dir, name)) continue;
        const cand = std.fs.path.join(a, &.{ dir, name }) catch return null;
        if (executableFile(cand)) return cand;
    }
    return null;
}

fn dirMarked(a: Allocator, dir: []const u8) bool {
    const marks = [_][]const u8{ rpath.marker, marker };
    for (marks) |one| {
        const p = std.fs.path.join(a, &.{ dir, one }) catch return false;
        if (fsx.statAt(fsx.cwd, p, false)) |_| return true else |_| {}
    }
    return false;
}

fn isWrapperDir(dir: []const u8, name: []const u8) bool {
    const base = std.fs.path.basename(dir);
    const parent = std.fs.path.basename(std.fs.path.dirname(dir) orelse return false);
    const suffix = "_wrapper";
    if (!std.mem.endsWith(u8, base, suffix)) return false;
    if (!std.mem.eql(u8, parent, "rpath_wrappers")) return false;
    return std.mem.eql(u8, base[0 .. base.len - suffix.len], name);
}

fn executableFile(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    if (!st.isReg()) return false;
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, path) catch return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, zp.ptr, linux.X_OK, 0)) == .SUCCESS;
}

fn execZig(a: Allocator, env: *const std.process.Environ.Map, envp: proc.Envp, tool: []const u8, args: []const []const u8, link: bool) noreturn {
    const zig = env.get("EB_LOCAL_DEV_ZIG") orelse "zig";
    const uts = std.posix.uname();
    const machine = std.mem.sliceTo(&uts.machine, 0);
    const driver = if (std.mem.eql(u8, tool, "g++") or std.mem.eql(u8, tool, "c++")) "c++" else "cc";
    const argv = muslArgv(a, zig, driver, machine, link, args) catch stop(2, "out of memory");
    execAt(a, envp, tool, argv);
}

/// `zig DRIVER -target ARCH-linux-musl [-mcpu=CPU] [-static]`, then `args`.
fn muslArgv(a: Allocator, zig: []const u8, driver: []const u8, machine: []const u8, link: bool, args: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const spec = targetCpu(machine);
    const target = try std.fmt.allocPrint(a, "{s}-linux-musl", .{spec.arch});
    const mcpu: ?[]const u8 = if (spec.mcpu.len == 0) null else try std.fmt.allocPrint(a, "-mcpu={s}", .{spec.mcpu});
    const extra: usize = @intFromBool(mcpu != null) + @intFromBool(link);
    const argv = try a.alloc([]const u8, 4 + extra + args.len);
    argv[0] = zig;
    argv[1] = driver;
    argv[2] = "-target";
    argv[3] = target;
    var i: usize = 4;
    if (mcpu) |flag| {
        argv[i] = flag;
        i += 1;
    }
    if (link) {
        argv[i] = "-static";
        i += 1;
    }
    @memcpy(argv[i..], args);
    return argv;
}

fn execAt(a: Allocator, envp: proc.Envp, tool: []const u8, argv: []const []const u8) noreturn {
    const zargv = a.allocSentinel(?[*:0]const u8, argv.len, null) catch stop(2, "out of memory");
    for (argv, 0..) |x, i| zargv[i] = (a.dupeSentinel(u8, x, 0) catch stop(2, "out of memory")).ptr;
    _ = linux.execve(zargv[0].?, zargv.ptr, cleanEnv(a, envp, tool));
    stop(127, "cannot run the real tool");
}

/// Strip `eb-local` static/RPATH shim directories from `PATH` so a compiler
/// shim ahead of the real binary (such as `ccache`) cannot search `PATH` and
/// re-enter this wrapper in an infinite loop.
fn cleanPath(a: Allocator, path: []const u8, name: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |ent| {
        const dir = if (ent.len == 0) "." else ent;
        if (dirMarked(a, dir) or isWrapperDir(dir, name)) continue;
        if (!first) out.append(a, ':') catch stop(2, "out of memory");
        out.appendSlice(a, ent) catch stop(2, "out of memory");
        first = false;
    }
    return out.toOwnedSlice(a) catch stop(2, "out of memory");
}

/// `LD_RUN_PATH` is not passed to the real compiler (after `-Wl,-rpath` is
/// dropped, gcc would record it as `DT_RUNPATH` on a `-static-pie` link),
/// and wrapper directories are removed from `PATH` so a shim such as `ccache`
/// cannot loop back into `__static-link`.
fn cleanEnv(a: Allocator, envp: proc.Envp, tool: []const u8) proc.Envp {
    const run_prefix = "LD_RUN_PATH=";
    const path_prefix = "PATH=";
    var n: usize = 0;
    while (envp[n] != null) n += 1;
    const out = a.allocSentinel(?[*:0]const u8, n, null) catch stop(2, "out of memory");
    var w: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const entry = envp[i].?;
        const span = std.mem.span(entry);
        if (std.mem.startsWith(u8, span, run_prefix)) continue;
        if (std.mem.startsWith(u8, span, path_prefix)) {
            const cleaned = cleanPath(a, span[path_prefix.len..], tool);
            const joined = std.fmt.allocPrintSentinel(a, "PATH={s}", .{cleaned}, 0) catch stop(2, "out of memory");
            out[w] = joined.ptr;
        } else {
            out[w] = entry;
        }
        w += 1;
    }
    out[w] = null;
    return out.ptr;
}

/// The software name of a module, the part before the first slash.
pub fn software(module: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, module, '/')) |i| return module[0..i];
    return module;
}

/// True when `module` is Rust's own module.
pub fn isRust(module: []const u8) bool {
    return std.mem.eql(u8, software(module), "Rust");
}

/// True when musl mode should not link `module`. Compiler and
/// build-environment modules are glibc too, but they are the toolchain the
/// flag is for. Rust is refused on its own.
pub fn muslLibrary(module: []const u8) bool {
    const name = software(module);
    const toolchain = [_][]const u8{ "GCCcore", "GCC", "foss", "gompi", "gfbf", "buildenv", "binutils" };
    for (toolchain) |one| if (std.mem.eql(u8, name, one)) return false;
    if (isRust(module)) return false;
    return true;
}

test "zig arch names map the 32-bit Arm uname names to arm" {
    try std.testing.expectEqualStrings("arm", zigArchName("armv6l"));
    try std.testing.expectEqualStrings("arm", zigArchName("armv7l"));
    try std.testing.expectEqualStrings("arm", zigArchName("armv8l"));
    try std.testing.expectEqualStrings("powerpc64le", zigArchName("ppc64le"));
    try std.testing.expectEqualStrings("x86", zigArchName("i686"));
    try std.testing.expectEqualStrings("x86", zigArchName("i586"));
    try std.testing.expectEqualStrings("x86", zigArchName("i386"));
    try std.testing.expectEqualStrings("aarch64", zigArchName("aarch64"));
    try std.testing.expectEqualStrings("x86_64", zigArchName("x86_64"));
    try std.testing.expectEqualStrings("arm1176jzf_s", targetCpu("armv6l").mcpu);
    try std.testing.expectEqualStrings("cortex_a9-neon-d32+vfp3d16", targetCpu("armv7l").mcpu);
    try std.testing.expectEqualStrings("i586", targetCpu("i386").mcpu);
    try std.testing.expectEqualStrings("i586", targetCpu("i586").mcpu);
    try std.testing.expectEqualStrings("i686", targetCpu("i686").mcpu);
    for ([_][]const u8{ "armv8l", "x86_64", "aarch64", "ppc64le" }) |machine|
        try std.testing.expectEqual(@as(usize, 0), targetCpu(machine).mcpu.len);
    try std.testing.expectEqualStrings("arm-unknown-linux-musleabihf", targetCpu("armv6l").rust);
    try std.testing.expectEqualStrings("armv7-unknown-linux-musleabihf", targetCpu("armv7l").rust);
    try std.testing.expectEqualStrings("armv7-unknown-linux-musleabihf", targetCpu("armv8l").rust);
    try std.testing.expectEqualStrings("i586-unknown-linux-musl", targetCpu("i386").rust);
    try std.testing.expectEqualStrings("i686-unknown-linux-musl", targetCpu("i686").rust);
    try std.testing.expectEqualStrings("powerpc64le-unknown-linux-musl", targetCpu("ppc64le").rust);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("x86_64-unknown-linux-musl", muslTriple("x86_64", &buf));
    try std.testing.expectEqualStrings("aarch64-unknown-linux-musl", muslTriple("aarch64", &buf));
    try std.testing.expectEqualStrings("armv7-unknown-linux-musleabihf", muslTriple("armv7l", &buf));
    try std.testing.expectEqualStrings("arm-unknown-linux-musleabihf", muslTriple("armv6l", &buf));
}

fn toolText(a: Allocator, argv: []const []const u8) ![]u8 {
    const ran = try std.process.run(a, std.testing.io, .{
        .argv = argv,
        .expand_arg0 = .expand,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 16),
    });
    defer a.free(ran.stderr);
    errdefer a.free(ran.stdout);
    if (!ran.term.success()) {
        std.debug.print("{s} failed:\n{s}\n", .{ argv[0], ran.stderr });
        return error.TestUnexpectedResult;
    }
    return ran.stdout;
}

fn toolCannotRead(stderr: []const u8) bool {
    const needles = [_][]const u8{
        "can't disassemble",
        "architecture UNKNOWN",
        "file format not recognized",
    };
    for (needles) |n| {
        if (std.mem.indexOf(u8, stderr, n) != null) return true;
    }
    return false;
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.indexOfScalar(u8, trimmed, '\n')) |i| return trimmed[0..i];
    return trimmed;
}

/// stdout when the tool reads the object.
/// Null means the tool is absent or it cannot read that object.
fn toolTextIfReadable(a: Allocator, argv: []const []const u8) !?[]u8 {
    const ran = std.process.run(a, std.testing.io, .{
        .argv = argv,
        .expand_arg0 = .expand,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 16),
    }) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("{s} is not on PATH\n", .{argv[0]});
            return null;
        },
        else => return err,
    };
    if (ran.term.success()) {
        a.free(ran.stderr);
        return ran.stdout;
    }
    defer a.free(ran.stdout);
    defer a.free(ran.stderr);
    const refused = toolCannotRead(ran.stderr) or toolCannotRead(ran.stdout);
    if (refused) {
        const src = if (toolCannotRead(ran.stderr)) ran.stderr else ran.stdout;
        const line = firstLine(src);
        const shown = if (line.len == 0) "no output" else line;
        std.debug.print("{s} cannot read this object: {s}\n", .{ argv[0], shown });
        return null;
    }
    std.debug.print("{s} failed:\n{s}\n", .{ argv[0], ran.stderr });
    return error.TestUnexpectedResult;
}

test "one musl object per uname stays inside that cpu" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try testscratch.dir(a, "mcpu-test");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const src = try std.fmt.allocPrint(a, "{s}/t.c", .{dir});
    const fd = try sys.openat(fsx.cwd, src, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, "int pick(int a, int b) { return a < b ? a : b; }\nfloat addf(float a, float b) { return a + b; }\n");
    const rows = [_][]const u8{ "armv6l", "armv7l", "i386", "i586", "i686" };
    // `zig build unit` names the Zig running it, which need not be on PATH.
    const zig = std.process.Environ.getPosix(std.testing.environ, "EB_LOCAL_TEST_ZIG") orelse "zig";
    for (rows) |machine| {
        const obj = try std.fmt.allocPrint(a, "{s}/{s}.o", .{ dir, machine });
        const argv = try muslArgv(a, zig, "cc", machine, false, &.{ "-c", "-O1", src, "-o", obj });
        const built = try toolText(a, argv);
        a.free(built);
        const spec = targetCpu(machine);
        // `readelf -A` runs only for arm objects. `objdump -d` runs only for
        // i386, i586 and i686. A tool that cannot read the object names that
        // error, and the CPU checks for it stop.
        if (std.mem.eql(u8, spec.arch, "arm")) {
            const attr = try toolTextIfReadable(a, &.{ "readelf", "-A", obj }) orelse return error.SkipZigTest;
            try std.testing.expect(std.mem.indexOf(u8, attr, "NEON") == null);
            try std.testing.expect(std.mem.indexOf(u8, attr, "Advanced_SIMD") == null);
            if (std.mem.eql(u8, machine, "armv6l")) {
                try std.testing.expect(std.mem.indexOf(u8, attr, "Tag_CPU_arch: v6\n") != null);
                try std.testing.expect(std.mem.indexOf(u8, attr, "Tag_FP_arch: VFPv2\n") != null);
            } else {
                try std.testing.expect(std.mem.indexOf(u8, attr, "Tag_FP_arch: VFPv3-D16\n") != null);
            }
        } else {
            const dump = try toolTextIfReadable(a, &.{ "objdump", "-d", obj }) orelse return error.SkipZigTest;
            try std.testing.expect(std.mem.indexOf(u8, dump, "movss") == null);
            if (!std.mem.eql(u8, machine, "i686"))
                try std.testing.expect(std.mem.indexOf(u8, dump, "cmov") == null);
        }
    }
}

test "parseMode accepts the three link modes" {
    try std.testing.expectEqual(Mode.exec, parseMode("exec").?);
    try std.testing.expectEqual(Mode.pie, parseMode("pie").?);
    try std.testing.expectEqual(Mode.musl, parseMode("musl").?);
    try std.testing.expect(parseMode("off") != null);
    try std.testing.expect(parseMode("lld") == null);
}

test "exec lines name the real compiler, -static and the shim marker" {
    const text = try lines(std.testing.allocator, .exec, null, "");
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "export EB_LOCAL_DEV_STATIC=exec\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "-static") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "PKG_CONFIG=\"pkg-config --static\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "--default-library=static --prefer-static") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "-DCMAKE_EXE_LINKER_FLAGS=-static") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, marker) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, rpath.marker) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "rpath_wrappers") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "EBROOTNVHPC") != null);
}

test "pie lines pass -fPIE with -static-pie" {
    const text = try lines(std.testing.allocator, .pie, null, "");
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "CFLAGS=\"${CFLAGS:+$CFLAGS }-fPIE\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "CXXFLAGS=\"${CXXFLAGS:+$CXXFLAGS }-fPIE\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "FFLAGS=\"${FFLAGS:+$FFLAGS }-fPIE\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "FCFLAGS=\"${FCFLAGS:+$FCFLAGS }-fPIE\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "eval ") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "-static-pie") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "-DCMAKE_EXE_LINKER_FLAGS=-fPIE;-static-pie") != null);
}

test "static lines unset LD_RUN_PATH" {
    for ([_]Mode{ .exec, .pie, .musl }) |mode| {
        const text = try lines(std.testing.allocator, mode, "'/opt/zig'", "");
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "unset LD_RUN_PATH\n") != null);
    }
    const off = try lines(std.testing.allocator, .off, null, "");
    defer std.testing.allocator.free(off);
    try std.testing.expect(std.mem.indexOf(u8, off, "unset LD_RUN_PATH\n") == null);
}

test "static exports follow a successful shim install" {
    const text = try lines(std.testing.allocator, .exec, null, "");
    defer std.testing.allocator.free(text);
    const shims = std.mem.indexOf(u8, text, "__static-shims") orelse return error.TestUnexpectedResult;
    const cache = std.mem.indexOf(u8, text, "needs an absolute HOME or XDG_CACHE_HOME") orelse return error.TestUnexpectedResult;
    for ([_][]const u8{ "export CC=", "export LDFLAGS", "export PKG_CONFIG", "unset LD_RUN_PATH\n", "export EB_LOCAL_DEV_STATIC=" }) |late| {
        const at = std.mem.indexOf(u8, text, late) orelse return error.TestUnexpectedResult;
        try std.testing.expect(cache < at);
        try std.testing.expect(shims < at);
    }
    // The mode is passed to the shim command and exported only after it returns.
    try std.testing.expect(std.mem.indexOf(u8, text, "EB_LOCAL_DEV_STATIC=exec ") != null);
}

test "a cache directory fault names a symlink, a file, or another user's directory" {
    const Fake = struct {
        link: bool = false,
        dir: bool = true,
        uid: linux.uid_t,
        fn isLink(self: @This()) bool {
            return self.link;
        }
        fn isDir(self: @This()) bool {
            return self.dir;
        }
    };
    const me = linux.getuid();
    try std.testing.expectEqual(error.Symlink, directoryFault(Fake{ .link = true, .uid = me }).?);
    try std.testing.expectEqual(error.RegularFile, directoryFault(Fake{ .dir = false, .uid = me }).?);
    try std.testing.expectEqual(error.UidMismatch, directoryFault(Fake{ .uid = me +% 1 }).?);
    try std.testing.expect(directoryFault(Fake{ .uid = me }) == null);
}

test "a cache failure returns before the probes, which share one restore" {
    const restore = "export CMAKE_ARGS=kept\nunset EASYBUILD_PREFIX\n";
    const text = try lines(std.testing.allocator, .exec, null, restore);
    defer std.testing.allocator.free(text);
    const cache_msg = std.mem.indexOf(u8, text, "needs an absolute HOME or XDG_CACHE_HOME") orelse return error.TestUnexpectedResult;
    const cache_ret = std.mem.indexOfPos(u8, text, cache_msg, "return 2\n") orelse return error.TestUnexpectedResult;
    const shims = std.mem.indexOf(u8, text, "__static-shims || return 2") orelse return error.TestUnexpectedResult;
    const checks = std.mem.indexOf(u8, text, "_eb_local_static_checks() {") orelse return error.TestUnexpectedResult;
    const restore_at = std.mem.indexOf(u8, text, restore) orelse return error.TestUnexpectedResult;
    const probe_ret = std.mem.indexOfPos(u8, text, restore_at, "return 2\n") orelse return error.TestUnexpectedResult;
    const export_cc = std.mem.indexOf(u8, text, "export CC=") orelse return error.TestUnexpectedResult;
    try std.testing.expect(cache_msg < cache_ret);
    try std.testing.expect(cache_ret < shims);
    try std.testing.expect(shims < checks);
    try std.testing.expect(std.mem.indexOf(u8, text[0..checks], restore) == null);
    try std.testing.expect(checks < restore_at);
    try std.testing.expect(restore_at < probe_ret);
    try std.testing.expect(probe_ret < export_cc);
    try std.testing.expect(std.mem.indexOfPos(u8, text, probe_ret + 1, "return 2\n") == null);
    for ([_][]const u8{ "return 1\n", "found no gcc" }) |probe| {
        const at = std.mem.indexOf(u8, text, probe) orelse return error.TestUnexpectedResult;
        try std.testing.expect(checks < at and at < probe_ret);
    }
}

test "fchmodat failure is the kernel I/O error" {
    ensureDir("/proc/self/fd") catch |err| {
        const io = sys.asError(err) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("[Errno 1] Operation not permitted", sys.describe(io));
        try std.testing.expect(!std.mem.eql(u8, @errorName(err), "Unsafe"));
        return;
    };
    return error.TestUnexpectedResult;
}

test "a shim write returns the write error and refuses a symlink or directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "static-shim");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const link = try std.fs.path.join(a, &.{ root, "gcc" });
    var tb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink((try sys.z(&tb, root)).ptr, (try sys.z(&lb, link)).ptr)));
    try std.testing.expectError(error.Symlink, putShim(a, link, "x", 0o700));
    const as_dir = try std.fs.path.join(a, &.{ root, "ld" });
    try common.atomic.makedirs(as_dir);
    try std.testing.expectError(error.Directory, putShim(a, as_dir, "x", 0o700));
    const as_file = try std.fs.path.join(a, &.{ root, "cache" });
    sys.close(try sys.openat(fsx.cwd, as_file, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644));
    try std.testing.expectError(error.RegularFile, ensureDir(as_file));
    const ro = try std.fs.path.join(a, &.{ root, "ro" });
    try common.atomic.makedirs(ro);
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(linux.AT.FDCWD, (try sys.z(&zb, ro)).ptr, 0o555)));
    defer if (sys.z(&zb, ro)) |zp| {
        _ = linux.fchmodat(linux.AT.FDCWD, zp.ptr, 0o700);
    } else |_| {};
    const blocked = try std.fs.path.join(a, &.{ ro, "gcc" });
    try std.testing.expectError(error.AccessDenied, putShim(std.testing.allocator, blocked, "#!/bin/sh\n", 0o700));
}

test "musl lines point CC at zig and do not ask gcc for libc.a" {
    const text = try lines(std.testing.allocator, .musl, "'/opt/zig'", "");
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "_eb_local_zig='/opt/zig'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "export CC=\"$_eb_local_zig cc -target $(eb_local_zig_arch)-linux-musl${_eb_local_zig_mcpu:+ $_eb_local_zig_mcpu} -static\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "c++ -target $(eb_local_zig_arch)-linux-musl${_eb_local_zig_mcpu:+ $_eb_local_zig_mcpu} -static") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "armv6l) printf '%s\\n' -mcpu=arm1176jzf_s") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "armv7l) printf '%s\\n' -mcpu=cortex_a9-neon-d32+vfp3d16") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "i386|i586) printf '%s\\n' -mcpu=i586") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "i686) printf '%s\\n' -mcpu=i686") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "unset -f eb_local_zig_arch eb_local_zig_mcpu\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ppc64le) machine=powerpc64le") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "i386|i586|i686) machine=x86") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "armv6l|armv7l|armv8l) machine=arm") != null);
    var copies: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "eb_local_zig_arch() {")) |at| {
        copies += 1;
        from = at + 1;
    }
    try std.testing.expectEqual(@as(usize, 1), copies);
    try std.testing.expect(std.mem.indexOf(u8, text, "__static-shims") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "#!/bin/bash") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "print-file-name=libc.a") == null);
}

test "an empty -Wl,-rpath, operand does not consume the next word" {
    const a = std.testing.allocator;
    const kept = try filtered(a, "gcc", &.{ "hello.o", "-Wl,-rpath,", "-o", "hello" });
    defer {
        for (kept) |w| a.free(w);
        a.free(kept);
    }
    try std.testing.expectEqual(@as(usize, 3), kept.len);
    try std.testing.expectEqualStrings("hello.o", kept[0]);
    try std.testing.expectEqualStrings("-o", kept[1]);
    try std.testing.expectEqualStrings("hello", kept[2]);
    const obj = try filtered(a, "gcc", &.{ "-Wl,-rpath,", "hello.o" });
    defer {
        for (obj) |w| a.free(w);
        a.free(obj);
    }
    try std.testing.expectEqual(@as(usize, 1), obj.len);
    try std.testing.expectEqualStrings("hello.o", obj[0]);
    const word = try filtered(a, "gcc", &.{ "-Wl,-rpath,", "-Wl,/tmp/OBJ" });
    defer {
        for (word) |w| a.free(w);
        a.free(word);
    }
    try std.testing.expectEqual(@as(usize, 1), word.len);
    try std.testing.expectEqualStrings("-Wl,/tmp/OBJ", word[0]);
}

test "cleanPath strips marked shim and wrapper directories so ccache cannot recurse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "static-clean-path");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const shim_dir = try std.fs.path.join(a, &.{ root, "static" });
    const rpath_dir = try std.fs.path.join(a, &.{ root, "rpath" });
    const wrap_dir = try std.fs.path.join(a, &.{ root, "rpath_wrappers", "gcc_wrapper" });
    try common.atomic.makedirs(shim_dir);
    try common.atomic.makedirs(rpath_dir);
    try common.atomic.makedirs(wrap_dir);
    try putShim(a, try std.fs.path.join(a, &.{ shim_dir, marker }), "", 0o600);
    try putShim(a, try std.fs.path.join(a, &.{ rpath_dir, rpath.marker }), "", 0o600);
    const raw = try std.fmt.allocPrint(a, "{s}:{s}:{s}:/usr/lib/ccache/bin:/usr/bin:/bin", .{ shim_dir, rpath_dir, wrap_dir });
    try std.testing.expectEqualStrings("/usr/lib/ccache/bin:/usr/bin:/bin", cleanPath(a, raw, "gcc"));
}

fn expectWords(tool: []const u8, args: []const []const u8, want: []const []const u8) !void {
    const a = std.testing.allocator;
    const kept = try filtered(a, tool, args);
    defer {
        for (kept) |w| a.free(w);
        a.free(kept);
    }
    try std.testing.expectEqual(want.len, kept.len);
    for (want, kept) |exp, got| try std.testing.expectEqualStrings(exp, got);
}

test "a dangling -Wl,-rpath drops a forwarded operand and keeps an option" {
    try expectWords("gcc", &.{ "hello.o", "-Wl,-rpath", "-o", "x" }, &.{ "hello.o", "-o", "x" });
    try expectWords("gcc", &.{ "hello.o", "-Wl,-rpath", "-L/d", "-o", "hello" }, &.{ "hello.o", "-L/d", "-o", "hello" });
    try expectWords("gcc", &.{ "hello.o", "-Wl,-rpath", "/path", "-o", "hello" }, &.{ "hello.o", "-o", "hello" });
    try expectWords("gcc", &.{ "hello.o", "-Wl,-rpath", "-lx", "-o", "hello" }, &.{ "hello.o", "-o", "hello" });
    try expectWords("gcc", &.{ "hello.o", "-Wl,-rpath", "-l" }, &.{"hello.o"});
    try expectWords("gcc", &.{ "-Wl,-rpath", "-static", "-shared", "-pie", "-fPIC", "-pthread" }, &.{ "-static", "-shared", "-pie", "-fPIC", "-pthread" });
    try expectWords("gcc", &.{ "hello.o", "-Wl,-rpath", "-Xlinker", "/path", "-o", "x" }, &.{ "hello.o", "-o", "x" });
    try expectWords("gcc", &.{ "hello.o", "-Xlinker", "-rpath", "-o", "x" }, &.{ "hello.o", "-o", "x" });
    try expectWords("ld", &.{ "hello.o", "-rpath", "-o", "x" }, &.{ "hello.o", "x" });
}

test "a link drops run paths and keeps a compile flag that looks like one" {
    const a = std.testing.allocator;
    const kept = try filtered(a, "gcc", &.{ "hello.o", "-Wl,-z,now,-z,relro", "-Wl,-rpath,/tmp/leak", "-Rpass", "-Rpass=inline", "--disable-new-dtags", "-Xlinker", "-rpath", "-Xlinker", "/tmp/leak2", "-Xlinker", "--disable-new-dtags" });
    defer {
        for (kept) |w| a.free(w);
        a.free(kept);
    }
    try std.testing.expectEqualStrings("hello.o", kept[0]);
    try std.testing.expectEqualStrings("-Wl,-z,now,-z,relro", kept[1]);
    try std.testing.expectEqualStrings("-Rpass", kept[2]);
    try std.testing.expectEqualStrings("-Rpass=inline", kept[3]);
    try std.testing.expectEqualStrings("--disable-new-dtags", kept[4]);
    try std.testing.expectEqualStrings("-Wl,--disable-new-dtags", kept[5]);
    try std.testing.expectEqual(@as(usize, 6), kept.len);
}

test "a library module is anything other than the toolchain or Rust" {
    try std.testing.expect(muslLibrary("OpenBLAS/0.3.28-GCC-15.2.0"));
    try std.testing.expect(!muslLibrary("GCCcore/15.2.0"));
    try std.testing.expect(!muslLibrary("buildenv/default-foss-2026.1"));
    try std.testing.expect(!muslLibrary("Rust/1.94.1-GCCcore-15.2.0"));
    try std.testing.expect(isRust("Rust/1.94.1-GCCcore-15.2.0"));
}

fn expectAbsent(words: []const []const u8, text: []const u8) !void {
    for (words) |w| try std.testing.expect(std.mem.indexOf(u8, w, text) == null);
}

test "a split -Wl or -Xlinker run path drops its operand" {
    const a = std.testing.allocator;
    const kept = try filtered(a, "gcc", &.{
        "hello.o",
        "-Wl,-rpath",
        "-Wl,/tmp/LEAK",
        "-Wl,--rpath",
        "-Wl,/tmp/LONG",
        "-Wl,-R",
        "-Wl,/tmp/RDIR",
        "-Wl,-rpath",
        "-Xlinker",
        "/tmp/MIX",
        "-Wl,-rpath,/tmp/COMBINED",
        "-Xlinker",
        "-rpath",
        "-Xlinker",
        "/tmp/PURE",
        "-rpath",
        "-Wl,/tmp/BARE",
        "-rpath",
        "-Xlinker",
        "/tmp/XBARE",
        "--enable-new-dtags",
        "-Wl,-Rfiles/lib",
        "-Wl,-Rpass",
    });
    defer {
        for (kept) |w| a.free(w);
        a.free(kept);
    }
    try std.testing.expectEqualStrings("hello.o", kept[0]);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    for ([_][]const u8{ "/tmp/LEAK", "/tmp/LONG", "/tmp/RDIR", "/tmp/MIX", "/tmp/COMBINED", "/tmp/PURE", "/tmp/BARE", "/tmp/XBARE", "/tmp", "rpath", "RUNPATH", "--enable-new-dtags" }) |gone| {
        try expectAbsent(kept, gone);
    }
}

test "gcc keeps clang remarks and ld drops every -R word" {
    const a = std.testing.allocator;
    const gcc = try filtered(a, "gcc", &.{ "-Rpass", "-Rpass=inline", "-Rpass-missed", "-Rpass-missed=x", "-Rpass-analysis", "-Rpass-analysis=y", "-Rfile", "-Rfiles/lib", "-Rpass/lib", "hello.o" });
    defer {
        for (gcc) |w| a.free(w);
        a.free(gcc);
    }
    try std.testing.expectEqualStrings("-Rpass", gcc[0]);
    try std.testing.expectEqualStrings("-Rpass=inline", gcc[1]);
    try std.testing.expectEqualStrings("-Rpass-missed", gcc[2]);
    try std.testing.expectEqualStrings("-Rpass-missed=x", gcc[3]);
    try std.testing.expectEqualStrings("-Rpass-analysis", gcc[4]);
    try std.testing.expectEqualStrings("-Rpass-analysis=y", gcc[5]);
    try std.testing.expectEqualStrings("hello.o", gcc[6]);
    try std.testing.expectEqual(@as(usize, 7), gcc.len);
    try expectAbsent(gcc, "/lib");
    try expectAbsent(gcc, "-Rfile");
    const ld = try filtered(a, "ld", &.{ "-Rpass", "-Rpass=inline", "-Rfile/secret/lib", "-Rpass/lib", "hello.o" });
    defer {
        for (ld) |w| a.free(w);
        a.free(ld);
    }
    try std.testing.expectEqualStrings("hello.o", ld[0]);
    try std.testing.expectEqual(@as(usize, 1), ld.len);
    try expectAbsent(ld, "-R");
    try expectAbsent(ld, "/secret");
}

test "a response file drops a split, continued, or NUL-truncated run path" {
    const a = std.testing.allocator;
    const root = try testscratch.dir(a, "static-rsp");
    defer a.free(root);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const split = try std.fs.path.join(a, &.{ root, "split.rsp" });
    defer a.free(split);
    const cont = try std.fs.path.join(a, &.{ root, "cont.rsp" });
    defer a.free(cont);
    const nul = try std.fs.path.join(a, &.{ root, "nul.rsp" });
    defer a.free(nul);
    const sfd = try sys.openat(fsx.cwd, split, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(sfd, "-Wl,-rpath\n/tmp/LEAK\nhello.o\n");
    sys.close(sfd);
    const cfd = try sys.openat(fsx.cwd, cont, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(cfd, "-rpa\\\nth\n/tmp/CONT\nhello.o\n");
    sys.close(cfd);
    const nfd = try sys.openat(fsx.cwd, nul, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(nfd, "-rpath\x00junk\n/tmp/NULLEAK\nhello.o\n");
    sys.close(nfd);
    const split_at = try std.fmt.allocPrint(a, "@{s}", .{split});
    defer a.free(split_at);
    const cont_at = try std.fmt.allocPrint(a, "@{s}", .{cont});
    defer a.free(cont_at);
    const nul_at = try std.fmt.allocPrint(a, "@{s}", .{nul});
    defer a.free(nul_at);
    const split_kept = try filtered(a, "gcc", &.{split_at});
    defer {
        for (split_kept) |w| a.free(w);
        a.free(split_kept);
    }
    try std.testing.expectEqualStrings("hello.o", split_kept[0]);
    try expectAbsent(split_kept, "/tmp/LEAK");
    try expectAbsent(split_kept, "rpath");
    const cont_kept = try filtered(a, "gcc", &.{cont_at});
    defer {
        for (cont_kept) |w| a.free(w);
        a.free(cont_kept);
    }
    try std.testing.expectEqualStrings("hello.o", cont_kept[0]);
    try expectAbsent(cont_kept, "/tmp/CONT");
    try expectAbsent(cont_kept, "rpath");
    const nul_kept = try filtered(a, "gcc", &.{nul_at});
    defer {
        for (nul_kept) |w| a.free(w);
        a.free(nul_kept);
    }
    try std.testing.expectEqual(@as(usize, 0), nul_kept.len);
}

test "the static shim names gfortran and not f77 or f95" {
    var fortran = false;
    var f77 = false;
    var f95 = false;
    for (shim_names) |name| {
        if (std.mem.eql(u8, name, "gfortran")) fortran = true;
        if (std.mem.eql(u8, name, "f77")) f77 = true;
        if (std.mem.eql(u8, name, "f95")) f95 = true;
    }
    try std.testing.expect(fortran);
    try std.testing.expect(!f77);
    try std.testing.expect(!f95);
}
