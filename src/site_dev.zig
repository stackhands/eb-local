//! Development-task acceptance for tests/site/dev-tasks.sh, tests/site/lang-dev-tasks.sh and tests/site/static-dev.sh.
//! `eb-local __site dev-tasks`, `eb-local __site lang-dev-tasks`, `eb-local __site static-dev` and `eb-local __site static-ns` run this code.

const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const launcher = @import("launcher.zig");
const site = @import("site.zig");
const cvmfsexec = @import("cvmfsexec.zig");
const fx = @import("site_fixtures.zig");
const testscratch = @import("testscratch.zig");
const Site = site.Site;
const Allocator = std.mem.Allocator;

const Body = *const fn (*Dev) void;

const Dev = struct {
    s: *Site,
    w: []const u8,
    el: []const u8,
};

fn f(a: Allocator, comptime fmt: []const u8, args: anytype) []u8 {
    return launcher.fmt(a, fmt, args);
}

fn ok(d: *Dev, code: u8) bool {
    return d.s.check(code) == 0 and !d.s.stopped();
}

fn cmd(d: *Dev, argv: []const []const u8) bool {
    if (d.s.stopped()) return false;
    return ok(d, d.s.run(argv, .inherit).code);
}

fn put(d: *Dev, path: []const u8, bytes: []const u8) bool {
    if (d.s.stopped()) return false;
    return ok(d, d.s.write(path, bytes));
}

fn cd(d: *Dev, dir: []const u8) bool {
    if (d.s.stopped()) return false;
    return ok(d, d.s.cd(dir));
}

fn mkdirp(d: *Dev, dir: []const u8) bool {
    if (d.s.stopped()) return false;
    return ok(d, d.s.mkdirp(dir));
}

fn evalDev(d: *Dev, mods: []const []const u8) bool {
    if (d.s.stopped()) return false;
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(d.s.a, d.el) catch return false;
    argv.append(d.s.a, "dev") catch return false;
    argv.appendSlice(d.s.a, mods) catch return false;
    return ok(d, d.s.evalOf(argv.items));
}

fn bare(d: *Dev, argv: []const []const u8) []const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    all.appendSlice(d.s.a, &.{ "env", "-i", f(d.s.a, "HOME={s}", .{d.s.e.get("HOME") orelse ""}), "PATH=/usr/bin:/bin" }) catch std.process.exit(1);
    all.appendSlice(d.s.a, argv) catch std.process.exit(1);
    return all.items;
}

fn eessiRunpath(d: *Dev, file: []const u8, needle: []const u8) bool {
    if (d.s.stopped()) return false;
    const dump = d.s.run(&.{ "readelf", "-d", file }, .capture);
    const tags = d.s.pipe(dump.stdout, &.{ "grep", "-E", "RPATH|RUNPATH" }, .capture);
    const pattern = f(d.s.a, "{s}/.*/{s}/", .{ site.eessiRepo(d.s.e), needle });
    const hit = d.s.pipe(tags.stdout, &.{ "grep", "-q", pattern }, .inherit);
    var code = hit.code;
    if (code == 0 and tags.code != 0) code = tags.code;
    if (code == 0 and dump.code != 0) code = dump.code;
    return ok(d, code);
}

/// Whether `dump` from readelf -d has a DT_RPATH entry naming `needle` and no DT_RUNPATH entry.
pub fn rpathNotRunpath(dump: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, dump, "(RUNPATH)") != null) return false;
    const at = std.mem.indexOf(u8, dump, "(RPATH)") orelse return false;
    return std.mem.indexOfPos(u8, dump, at + "(RPATH)".len, needle) != null;
}

fn checkRpath(d: *Dev, file: []const u8, needle: []const u8) bool {
    if (d.s.stopped()) return false;
    const dump = d.s.capture(&.{ "readelf", "-d", file });
    if (!ok(d, dump.code)) return false;
    return ok(d, if (rpathNotRunpath(dump.stdout, needle)) 0 else 1);
}

fn fromEessi(d: *Dev, name: []const u8) bool {
    if (d.s.stopped()) return false;
    const found = d.s.commandV(name).stdout;
    if (site.underRepo(site.eessiRepo(d.s.e), found)) return true;
    d.s.say("{s} is {s}, not EESSI's\n", .{ name, found });
    return ok(d, 1);
}

fn loaded(d: *Dev, name: []const u8) bool {
    if (d.s.stopped()) return false;
    return ok(d, d.s.module(&.{ "is-loaded", name }));
}

fn findFirst(d: *Dev, root: []const u8, pattern: []const u8) []const u8 {
    const r = d.s.capture(&.{ "find", root, "-name", pattern, "-print", "-quit" });
    _ = ok(d, r.code);
    return r.stdout;
}

const TaskStyle = struct {
    purge: bool,
    tail: usize,
};

fn task(d: *Dev, name: []const u8, body: Body, style: TaskStyle, pass: *u32, fail: *u32) void {
    const s = d.s;
    const log = f(s.a, "{s}/{s}.log", .{ d.w, name });
    const fd = sys.openat(fsx.cwd, log, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch -1;
    s.closeSession();
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        if (fd >= 0) sys.close(fd);
        s.say("FAIL {s} (see {s})\n", .{ name, log });
        fail.* += 1;
        return;
    }
    if (pid_rc == 0) {
        if (fd >= 0) {
            s.out = fd;
            s.err = fd;
        }
        s.errexit = style.purge;
        s.halted = null;
        if (style.purge) {
            _ = s.check(s.shell("module purge >/dev/null 2>&1"));
            s.unset("LD_LIBRARY_PATH");
        }
        if (!s.stopped()) body(d);
        const code = s.halted orelse 0;
        s.closeSession();
        if (s.scratch) |dir| s.removeTree(dir);
        linux.exit(code);
    }
    if (fd >= 0) sys.close(fd);
    var status: i32 = 0;
    _ = linux.waitpid(@intCast(pid_rc), &status, 0);
    const raw: u32 = @bitCast(status);
    const code: u8 = if (linux.W.IFEXITED(raw)) linux.W.EXITSTATUS(raw) else 1;
    if (code == 0) {
        s.say("PASS {s}\n", .{name});
        pass.* += 1;
    } else {
        s.say("FAIL {s} (see {s})\n", .{ name, log });
        s.put(site.tailIndented(s.a, s.read(log) orelse "", style.tail));
        fail.* += 1;
    }
}

fn tEnv(d: *Dev) void {
    const s = d.s;
    if (!ok(d, s.evalOf(&.{ d.el, "env" }))) return;
    if (!loaded(d, "EESSI/2026.06")) return;
    if (launcher.nonempty(s.e.get("EESSI_SOFTWARE_SUBDIR")) == null) {
        _ = ok(d, 1);
        return;
    }
    const user = s.capture(&.{ "readlink", "-m", s.e.get("EESSI_USER_INSTALL") orelse "" });
    const prefix = s.capture(&.{ "readlink", "-m", s.e.get("EB_LOCAL_PREFIX") orelse "" });
    _ = ok(d, if (std.mem.eql(u8, user.stdout, prefix.stdout)) 0 else 1);
}

fn tFftw(d: *Dev) void {
    if (!evalDev(d, &.{"FFTW/3.3.10-GCC-15.2.0"})) return;
    if (!loaded(d, "buildenv/default-foss-2026.1")) return;
    if (!cd(d, d.w)) return;
    if (!put(d, "fft.c", fx.dev_fft)) return;
    if (!cmd(d, &.{ "gcc", "-O2", "-fopenmp", "fft.c", "-lfftw3", "-o", "fft" })) return;
    if (!eessiRunpath(d, "fft", "FFTW")) return;
    _ = cmd(d, bare(d, &.{"./fft"}));
}

fn tMpi(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{})) return;
    if (!fromEessi(d, "mpicc")) return;
    if (!cd(d, d.w)) return;
    if (!put(d, "mpi.c", fx.dev_mpi)) return;
    if (!cmd(d, &.{ "mpicc", "-O2", "mpi.c", "-o", "mpi" })) return;
    if (!eessiRunpath(d, "mpi", "OpenMPI")) return;
    const ldd = s.run(bare(d, &.{ "ldd", "./mpi" }), .capture);
    const grep = s.pipe(ldd.stdout, &.{ "grep", "not found" }, .inherit);
    var pipe_code = grep.code;
    if (pipe_code == 0 and ldd.code != 0) pipe_code = ldd.code;
    _ = ok(d, if (pipe_code == 0) 1 else 0);
}

/// The words of CMAKE_ARGS as `read -r -a` splits them.
pub fn cmakeArgs(a: Allocator, text: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t\n");
    while (it.next()) |w| out.append(a, w) catch std.process.exit(1);
    return out.items;
}

fn tCmakeGsl(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{ "GSL/2.8-GCC-15.2.0", "CMake/3.31.11-GCCcore-15.2.0" })) return;
    if (!fromEessi(d, "cmake")) return;
    const src = f(s.a, "{s}/gsl-src", .{d.w});
    if (!mkdirp(d, src)) return;
    if (!cd(d, src)) return;
    if (!put(d, "CMakeLists.txt", fx.dev_cmake_gsl)) return;
    if (!put(d, "bessel.c", fx.dev_bessel)) return;
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(s.a, "cmake") catch return;
    argv.appendSlice(s.a, cmakeArgs(s.a, s.e.get("CMAKE_ARGS") orelse "")) catch return;
    argv.appendSlice(s.a, &.{ "-S", ".", "-B", "build", f(s.a, "-DCMAKE_INSTALL_PREFIX={s}/gsl-install", .{d.w}) }) catch return;
    if (!cmd(d, argv.items)) return;
    if (!cmd(d, &.{ "cmake", "--build", "build" })) return;
    if (!cmd(d, &.{ "cmake", "--install", "build" })) return;
    const bessel = f(s.a, "{s}/gsl-install/bin/bessel", .{d.w});
    if (!eessiRunpath(d, bessel, "GSL")) return;
    _ = cmd(d, bare(d, &.{bessel}));
}

fn tPythonVenv(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{"Python/3.14.2-GCCcore-15.2.0"})) return;
    if (!fromEessi(d, "python")) return;
    const venv = f(s.a, "{s}/venv", .{d.w});
    if (!cmd(d, &.{ "python", "-m", "venv", venv })) return;
    if (!cmd(d, &.{ f(s.a, "{s}/bin/pip", .{venv}), "install", "--quiet", "--no-cache-dir", "--no-binary", "msgpack", "msgpack" })) return;
    _ = cmd(d, bare(d, &.{ f(s.a, "{s}/bin/python", .{venv}), "-c", "import msgpack; assert msgpack.unpackb(msgpack.packb([1, 2])) == [1, 2]; print(\"msgpack\", msgpack.version)" }));
}

fn tSetuptools(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{ "GSL/2.8-GCC-15.2.0", "Python/3.14.2-GCCcore-15.2.0" })) return;
    if (!fromEessi(d, "python")) return;
    const src = f(s.a, "{s}/gslj0-setup", .{d.w});
    if (!mkdirp(d, src)) return;
    if (!cd(d, src)) return;
    if (!put(d, "gslj0.c", fx.dev_gslj0)) return;
    if (!put(d, "setup.py", fx.dev_setup)) return;
    const venv = f(s.a, "{s}/venv-setup", .{d.w});
    if (!cmd(d, &.{ "python", "-m", "venv", venv })) return;
    if (!cmd(d, &.{ f(s.a, "{s}/bin/pip", .{venv}), "install", "--quiet", "--no-cache-dir", "." })) return;
    const so = findFirst(d, f(s.a, "{s}/lib", .{venv}), "gslj0*.so");
    if (s.stopped()) return;
    if (!ok(d, if (so.len > 0) 0 else 1)) return;
    if (!checkRpath(d, so, "GSL")) return;
    _ = cmd(d, bare(d, &.{ f(s.a, "{s}/bin/python", .{venv}), "-c", "import gslj0; print(gslj0.j0(5.0))" }));
}

fn tMeson(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{ "GSL/2.8-GCC-15.2.0", "Python/3.14.2-GCCcore-15.2.0" })) return;
    if (!fromEessi(d, "python")) return;
    const src = f(s.a, "{s}/gslj0-meson", .{d.w});
    if (!mkdirp(d, src)) return;
    if (!cd(d, src)) return;
    if (!put(d, "gslj0.c", fx.dev_gslj0)) return;
    if (!put(d, "pyproject.toml", fx.dev_meson_pyproject)) return;
    if (!put(d, "meson.build", fx.dev_meson_build)) return;
    const venv = f(s.a, "{s}/venv-meson", .{d.w});
    if (!cmd(d, &.{ "python", "-m", "venv", venv })) return;
    if (!cmd(d, &.{ f(s.a, "{s}/bin/pip", .{venv}), "install", "--quiet", "--no-cache-dir", "." })) return;
    const so = findFirst(d, f(s.a, "{s}/lib", .{venv}), "gslj0*.so");
    if (s.stopped()) return;
    if (!ok(d, if (so.len > 0) 0 else 1)) return;
    if (!checkRpath(d, so, "GSL")) return;
    _ = cmd(d, bare(d, &.{ f(s.a, "{s}/bin/python", .{venv}), "-c", "import gslj0; print(gslj0.j0(5.0))" }));
}

fn tSkbuild(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{ "GSL/2.8-GCC-15.2.0", "Python/3.14.2-GCCcore-15.2.0", "CMake/3.31.11-GCCcore-15.2.0" })) return;
    if (!fromEessi(d, "python")) return;
    if (!fromEessi(d, "cmake")) return;
    const src = f(s.a, "{s}/gslj0-skbuild", .{d.w});
    if (!mkdirp(d, src)) return;
    if (!cd(d, src)) return;
    if (!put(d, "gslj0.c", fx.dev_gslj0)) return;
    if (!put(d, "pyproject.toml", fx.dev_skbuild_pyproject)) return;
    if (!put(d, "CMakeLists.txt", fx.dev_skbuild_cmake)) return;
    const venv = f(s.a, "{s}/venv-skbuild", .{d.w});
    if (!cmd(d, &.{ "python", "-m", "venv", venv })) return;
    if (!cmd(d, &.{ f(s.a, "{s}/bin/pip", .{venv}), "install", "--quiet", "--no-cache-dir", "." })) return;
    const so = findFirst(d, f(s.a, "{s}/lib", .{venv}), "gslj0*.so");
    if (s.stopped()) return;
    if (!ok(d, if (so.len > 0) 0 else 1)) return;
    if (!checkRpath(d, so, "GSL")) return;
    _ = cmd(d, bare(d, &.{ f(s.a, "{s}/bin/python", .{venv}), "-c", "import gslj0; print(gslj0.j0(5.0))" }));
}

fn tRPackage(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{"R/4.6.1-gfbf-2026.1"})) return;
    if (!fromEessi(d, "Rscript")) return;
    const rlib = f(s.a, "{s}/rlib", .{d.w});
    if (!mkdirp(d, rlib)) return;
    if (!cmd(d, &.{ "Rscript", "-e", f(s.a, "install.packages('digest', lib='{s}', repos='https://cloud.r-project.org', quiet=TRUE)", .{rlib}) })) return;
    _ = cmd(d, &.{ "env", f(s.a, "R_LIBS={s}", .{rlib}), "Rscript", "-e", "library(digest); stopifnot(digest(\"a\", algo=\"md5\", serialize=FALSE) == \"0cc175b9c0f1b6a831c399e269772661\"); cat(\"digest ok\\n\")" });
}

fn tRefusal(d: *Dev) void {
    const s = d.s;
    const refused = f(s.a, "{s}/refused.out", .{d.w});
    const code = s.runTo(&.{ d.el, "dev", "GSL;touch /tmp/eb-local-injected" }, refused, false);
    if (!ok(d, if (code == 0) 1 else 0)) return;
    if (!ok(d, if (site.exists("/tmp/eb-local-injected")) 1 else 0)) return;
    _ = cmd(d, &.{ "grep", "-q", "is not a module name", refused });
}

fn defaultEl(s: *Site) []const u8 {
    return launcher.nonempty(s.e.get("EB_LOCAL_BIN")) orelse f(s.a, "{s}/../../eb-local", .{s.here});
}

fn prepareWork(s: *Site, t: []const u8) []const u8 {
    s.set("EB_LOCAL_CONFIG", f(s.a, "{s}/eb-local.conf", .{t}));
    s.set("EB_LOCAL_PREFIX", f(s.a, "{s}/eessi", .{t}));
    const w = f(s.a, "{s}/work", .{t});
    s.removeTree(w);
    _ = s.mkdirp(w);
    return w;
}

/// The development tasks that check DT_RPATH of a built Python extension.
pub const wheel_tasks = [_][]const u8{ "setuptools-gsl", "meson-python-gsl", "scikit-build-gsl" };

/// Run the development tasks, or the from-eessi probe.
pub fn devTasks(s: *Site, probe: ?[]const u8) u8 {
    if (probe) |p| {
        if (std.mem.eql(u8, p, "from-eessi")) {
            var d: Dev = .{ .s = s, .w = "", .el = "" };
            const name = if (s.args.len > 0) s.args[0] else "";
            return if (fromEessi(&d, name)) 0 else 1;
        }
        if (std.mem.eql(u8, p, "rpath")) {
            if (s.args.len < 2) return 2;
            const dump = s.capture(&.{ "readelf", "-d", s.args[0] });
            if (dump.code != 0) return 1;
            return if (rpathNotRunpath(dump.stdout, s.args[1])) 0 else 1;
        }
        if (std.mem.eql(u8, p, "wheel-tasks")) {
            for (wheel_tasks) |name| s.say("{s} rpath\n", .{name});
            return 0;
        }
    }
    const t = s.require("EB_LOCAL_TEST_ROOT", "set EB_LOCAL_TEST_ROOT to a scratch directory") orelse return 1;
    const el = defaultEl(s);
    const w = prepareWork(s, t);
    var d: Dev = .{ .s = s, .w = w, .el = el };
    var pass: u32 = 0;
    var fail: u32 = 0;
    const style: TaskStyle = .{ .purge = true, .tail = 5 };
    task(&d, "env", tEnv, style, &pass, &fail);
    task(&d, "fftw-openmp", tFftw, style, &pass, &fail);
    task(&d, "mpi", tMpi, style, &pass, &fail);
    task(&d, "cmake-gsl", tCmakeGsl, style, &pass, &fail);
    task(&d, "python-venv", tPythonVenv, style, &pass, &fail);
    const wheel_bodies = [_]Body{ tSetuptools, tMeson, tSkbuild };
    for (wheel_tasks, wheel_bodies) |name, body| task(&d, name, body, style, &pass, &fail);
    task(&d, "r-package", tRPackage, style, &pass, &fail);
    task(&d, "refusal", tRefusal, style, &pass, &fail);
    s.say("passed {d}, failed {d}\n", .{ pass, fail });
    return site.failStatus(fail);
}

/// The variables cargo_linker unsets before it reads the host triple.
pub const cargo_drop = [_][]const u8{ "RUSTC_WRAPPER", "CARGO_BUILD_RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER", "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS" };

/// The variables the language tasks unset before they load their modules.
pub const lang_unset = [_][2][]const u8{
    .{ "node", "NODE_PATH" },
    .{ "r-makevars", "R_MAKEVARS_USER" },
    .{ "r-makevars", "R_MAKEVARS_SITE" },
    .{ "python-venv", "PYTHONPATH" },
    .{ "python-venv", "CC" },
    .{ "python-venv", "CXX" },
};

/// The module each language task loads.
pub const lang_modules = [_][2][]const u8{
    .{ "cargo", "Rust/1.94.1-GCCcore-15.2.0" },
    .{ "julia", "Julia/1.13.2" },
    .{ "node", "nodejs/24.16.0-GCCcore-15.2.0" },
    .{ "r-makevars", "R/4.6.1-gfbf-2026.1" },
    .{ "python-venv", "Python/3.14.2-GCCcore-15.2.0" },
};

fn unsetFor(d: *Dev, name: []const u8) void {
    for (lang_unset) |pair| {
        if (std.mem.eql(u8, pair[0], name)) d.s.unset(pair[1]);
    }
}

fn langModule(name: []const u8) []const u8 {
    for (lang_modules) |pair| {
        if (std.mem.eql(u8, pair[0], name)) return pair[1];
    }
    return "";
}

fn cargoLinker(d: *Dev) bool {
    const s = d.s;
    for (cargo_drop) |n| s.unset(n);
    var names: std.ArrayList([]const u8) = .empty;
    for (s.e.b.names.items) |n| {
        if (launcher.cargoTargetName(n)) names.append(s.a, s.a.dupe(u8, n) catch return false) catch return false;
    }
    for (names.items) |n| s.unset(n);
    const cc = launcher.nonempty(s.e.get("CC")) orelse "gcc";
    s.set("LINKER", cc);
    const rustc = s.run(&.{ "rustc", "-vV" }, .capture);
    const host = s.pipe(rustc.stdout, &.{ "awk", "/^host:/{print $2}" }, .capture);
    if (rustc.code != 0 and !ok(d, rustc.code)) return false;
    const triple_env = launcher.tripleEnv(s.a, site.trimNl(host.stdout));
    s.set(f(s.a, "CARGO_TARGET_{s}_LINKER", .{triple_env}), cc);
    return true;
}

fn tCargo(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{langModule("cargo")})) return;
    if (!loaded(d, "buildenv/default-foss-2026.1")) return;
    if (!fromEessi(d, "rustc")) return;
    if (!fromEessi(d, "cargo")) return;
    if (!fromEessi(d, "gcc")) return;
    if (!cargoLinker(d)) return;
    s.set("CARGO_HOME", f(s.a, "{s}/cargo-home", .{d.w}));
    const hello = f(s.a, "{s}/hello", .{d.w});
    if (!mkdirp(d, f(s.a, "{s}/src", .{hello}))) return;
    if (!put(d, f(s.a, "{s}/Cargo.toml", .{hello}), fx.lang_cargo)) return;
    if (!put(d, f(s.a, "{s}/src/main.rs", .{hello}), "fn main() { println!(\"ok\"); }\n")) return;
    const back = currentDir(s);
    if (!cd(d, hello)) return;
    const built = cmd(d, &.{ "cargo", "build", "--offline" });
    _ = s.cd(back);
    if (!built) return;
    const bin = f(s.a, "{s}/target/debug/hello", .{hello});
    if (!eessiRunpath(d, bin, "GCCcore")) return;
    _ = cmd(d, bare(d, &.{bin}));
}

fn currentDir(s: *Site) []const u8 {
    return site.realpath(s.a, ".") orelse ".";
}

fn tJulia(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{langModule("julia")})) return;
    if (!loaded(d, "buildenv/default-foss-2026.1")) return;
    if (!fromEessi(d, "julia")) return;
    if (!fromEessi(d, "gcc")) return;
    if (launcher.nonempty(s.e.get("JULIA_DEPOT_PATH")) == null) {
        s.set("JULIA_DEPOT_PATH", f(s.a, "{s}/julia", .{s.e.get("EB_LOCAL_DEV_PREFIX") orelse ""}));
    }
    const depot = s.e.get("JULIA_DEPOT_PATH") orelse "";
    const first = if (std.mem.indexOfScalar(u8, depot, ':')) |c| depot[0..c] else depot;
    if (!mkdirp(d, first)) return;
    const answer_c = f(s.a, "{s}/answer.c", .{d.w});
    const lib = f(s.a, "{s}/libanswer.so", .{d.w});
    if (!put(d, answer_c, "int answer(void) { return 42; }\n")) return;
    if (!cmd(d, &.{ "gcc", "-shared", "-fPIC", "-o", lib, answer_c })) return;
    if (!eessiRunpath(d, lib, "GCCcore")) return;
    const jl = std.mem.replaceOwned(u8, s.a, fx.lang_answer_jl, "$W", d.w) catch return;
    const jl_path = f(s.a, "{s}/answer.jl", .{d.w});
    if (!put(d, jl_path, jl)) return;
    _ = cmd(d, &.{ "julia", jl_path });
}

fn tNode(d: *Dev) void {
    const s = d.s;
    if (!evalDev(d, &.{langModule("node")})) return;
    if (!loaded(d, "buildenv/default-foss-2026.1")) return;
    if (!fromEessi(d, "node")) return;
    if (!fromEessi(d, "gcc")) return;
    unsetFor(d, "node");
    const node = s.commandV("node").stdout;
    const real = s.capture(&.{ "readlink", "-f", node });
    if (!ok(d, real.code)) return;
    const bin_dir = std.fs.path.dirname(real.stdout) orelse ".";
    const root = std.fs.path.dirname(bin_dir) orelse ".";
    const addon_c = f(s.a, "{s}/addon.c", .{d.w});
    const addon = f(s.a, "{s}/addon.node", .{d.w});
    if (!put(d, addon_c, fx.lang_addon)) return;
    if (!cmd(d, &.{ "gcc", "-shared", "-fPIC", f(s.a, "-I{s}/include/node", .{root}), "-o", addon, addon_c })) return;
    if (!eessiRunpath(d, addon, "GCCcore")) return;
    _ = cmd(d, bare(d, &.{ node, "-e", f(s.a, "const a = require('{s}'); if (a.answer !== 42) process.exit(1)", .{addon}) }));
}

fn tRMakevars(d: *Dev) void {
    const s = d.s;
    unsetFor(d, "r-makevars");
    if (!evalDev(d, &.{langModule("r-makevars")})) return;
    if (!loaded(d, "buildenv/default-foss-2026.1")) return;
    if (!fromEessi(d, "R")) return;
    const cc = s.capture(&.{ "R", "CMD", "config", "CC" });
    if (!ok(d, cc.code)) return;
    if (!(std.mem.eql(u8, cc.stdout, "gcc") or std.mem.startsWith(u8, cc.stdout, "gcc "))) {
        s.say("R CC is {s}\n", .{cc.stdout});
        _ = ok(d, 1);
        return;
    }
    const pkga = f(s.a, "{s}/pkga", .{d.w});
    const rlib = f(s.a, "{s}/rlib", .{d.w});
    if (!mkdirp(d, f(s.a, "{s}/src", .{pkga}))) return;
    if (!mkdirp(d, rlib)) return;
    if (!put(d, f(s.a, "{s}/DESCRIPTION", .{pkga}), fx.lang_description)) return;
    if (!put(d, f(s.a, "{s}/NAMESPACE", .{pkga}), "useDynLib(pkga)\n")) return;
    if (!put(d, f(s.a, "{s}/src/pkga.c", .{pkga}), "void pkga_noop(void) {}\n")) return;
    if (!cmd(d, &.{ "R", "CMD", "INSTALL", f(s.a, "--library={s}", .{rlib}), pkga })) return;
    const so = findFirst(d, f(s.a, "{s}/pkga/libs", .{rlib}), "*.so");
    if (s.stopped()) return;
    if (!ok(d, if (so.len > 0) 0 else 1)) return;
    if (!eessiRunpath(d, so, "GCCcore")) return;
    const rscript = s.commandV("Rscript").stdout;
    _ = cmd(d, bare(d, &.{ rscript, "-e", f(s.a, "dyn.load('{s}'); cat('pkga ok\\n')", .{so}) }));
}

fn tLangPython(d: *Dev) void {
    const s = d.s;
    unsetFor(d, "python-venv");
    if (!evalDev(d, &.{langModule("python-venv")})) return;
    if (!loaded(d, "buildenv/default-foss-2026.1")) return;
    if (!fromEessi(d, "python")) return;
    if (!fromEessi(d, "gcc")) return;
    const py = f(s.a, "{s}/py", .{d.w});
    if (!cmd(d, &.{ "python", "-m", "venv", py })) return;
    const pybin = f(s.a, "{s}/bin/python", .{py});
    const cc = s.capture(&.{ pybin, "-c", "import sysconfig; print(sysconfig.get_config_var(\"CC\").split()[0])" });
    if (!ok(d, cc.code)) return;
    if (!std.mem.eql(u8, cc.stdout, "gcc")) {
        s.say("venv CC is {s}\n", .{cc.stdout});
        _ = ok(d, 1);
        return;
    }
    const inc = s.capture(&.{ pybin, "-c", "import sysconfig; print(sysconfig.get_config_var(\"INCLUDEPY\"))" });
    if (!ok(d, inc.code)) return;
    const ext_c = f(s.a, "{s}/ext.c", .{d.w});
    const ext = f(s.a, "{s}/ext.so", .{d.w});
    if (!put(d, ext_c, fx.lang_ext)) return;
    if (!cmd(d, &.{ cc.stdout, "-shared", "-fPIC", f(s.a, "-I{s}", .{inc.stdout}), "-o", ext, ext_c })) return;
    if (!eessiRunpath(d, ext, "GCCcore")) return;
    _ = cmd(d, bare(d, &.{ pybin, "-c", f(s.a, "import sys; sys.path.insert(0, '{s}'); import ext; assert ext.answer() == 42", .{d.w}) }));
}

/// Run the language development tasks, or print the plan probe.
pub fn langDevTasks(s: *Site, probe: ?[]const u8) u8 {
    if (probe) |p| {
        if (std.mem.eql(u8, p, "plan")) {
            for (lang_modules) |pair| s.say("{s} {s}\n", .{ pair[0], pair[1] });
            s.say("cargo-linker CARGO_TARGET_{s}_LINKER\n", .{launcher.tripleEnv(s.a, "x86_64-unknown-linux-gnu")});
            s.say("julia JULIA_DEPOT_PATH\n", .{});
            for (lang_unset) |pair| s.say("unset {s}\n", .{pair[1]});
            s.say("bare env -i\n", .{});
            return 0;
        }
    }
    const t = s.require("EB_LOCAL_TEST_ROOT", "set EB_LOCAL_TEST_ROOT to a scratch directory") orelse return 1;
    const el = defaultEl(s);
    const w = prepareWork(s, t);
    var d: Dev = .{ .s = s, .w = w, .el = el };
    var pass: u32 = 0;
    var fail: u32 = 0;
    const style: TaskStyle = .{ .purge = true, .tail = 5 };
    task(&d, "cargo", tCargo, style, &pass, &fail);
    task(&d, "julia", tJulia, style, &pass, &fail);
    task(&d, "node", tNode, style, &pass, &fail);
    task(&d, "r-makevars", tRMakevars, style, &pass, &fail);
    task(&d, "python-venv", tLangPython, style, &pass, &fail);
    s.say("passed {d}, failed {d}\n", .{ pass, fail });
    return site.failStatus(fail);
}

var static_cv: []const u8 = "";

/// The argv that runs one static-link step of the site tool `self` inside `cvmfsexec`.
pub fn namespaceArgv(self: []const u8, step: []const u8, w: []const u8, el: []const u8) [9][]const u8 {
    const head = cvmfsexec.prefix("./cvmfsexec", "software.eessi.io", self);
    return .{ head[0], head[1], head[2], head[3], "__site", "static-ns", step, w, el };
}

fn inNamespace(d: *Dev, step: []const u8) u8 {
    const s = d.s;
    const back = currentDir(s);
    if (s.cd(static_cv) != 0) return 1;
    var exe_buf: [sys.path_max]u8 = undefined;
    const self = fsx.selfExe(&exe_buf) orelse d.el;
    const argv = namespaceArgv(self, step, d.w, d.el);
    const code = s.run(&argv, .inherit).code;
    _ = s.cd(back);
    return code;
}

fn sCExec(d: *Dev) void {
    d.s.halted = inNamespace(d, "c-exec");
}

fn sCPie(d: *Dev) void {
    d.s.halted = inNamespace(d, "c-pie");
}

fn sRust(d: *Dev) void {
    d.s.halted = inNamespace(d, "rust");
}

fn sDoctor(d: *Dev) void {
    d.s.halted = inNamespace(d, "doctor-namespace");
}

/// Run one static-link step inside a cvmfsexec namespace.
/// `args` are the step name, the work directory and the eb-local binary.
/// Shell text from `eb-local dev` is evaluated in the module session.
/// The compilers, cargo and `eb-local check` then start with argv.
pub fn staticNs(s: *Site) u8 {
    if (s.args.len < 3) return 2;
    const step = s.args[0];
    const w = s.args[1];
    const el = s.args[2];
    if (std.mem.eql(u8, step, "c-exec")) {
        if (s.evalOf(&.{ el, "dev", "--static", "GCCcore/15.2.0" }) != 0) return 1;
        const c_bin = f(s.a, "{s}/hello-c", .{w});
        const cxx_bin = f(s.a, "{s}/hello-cxx", .{w});
        const c_rc = s.run(&.{ "gcc", "-O2", "-o", c_bin, f(s.a, "{s}/src/hello.c", .{w}) }, .inherit).code;
        if (c_rc != 0) return c_rc;
        const cxx_rc = s.run(&.{ "g++", "-O2", "-o", cxx_bin, f(s.a, "{s}/src/hello.cc", .{w}) }, .inherit).code;
        if (cxx_rc != 0) return cxx_rc;
        return s.run(&.{ el, "check", "--static", c_bin, cxx_bin }, .inherit).code;
    }
    if (std.mem.eql(u8, step, "c-pie")) {
        if (s.evalOf(&.{ el, "dev", "--static=pie", "GCCcore/15.2.0" }) != 0) return 1;
        const bin = f(s.a, "{s}/hello-pie", .{w});
        const rc = s.run(&.{ "gcc", "-O2", "-o", bin, f(s.a, "{s}/src/hello.c", .{w}) }, .inherit).code;
        if (rc != 0) return rc;
        return s.run(&.{ el, "check", "--static", bin }, .inherit).code;
    }
    if (std.mem.eql(u8, step, "rust")) {
        if (s.evalOf(&.{ el, "dev", "--static", "Rust/1.94.1-GCCcore-15.2.0" }) != 0) return 1;
        if (s.cd(f(s.a, "{s}/src/hello-rs", .{w})) != 0) return 1;
        const built = s.run(&.{ "cargo", "build", "--release" }, .inherit).code;
        if (built != 0) return built;
        const hello = f(s.a, "{s}/hello-rs", .{w});
        const copied = s.run(&.{ "cp", "-f", "target/release/hello", hello }, .inherit).code;
        if (copied != 0) return copied;
        return s.run(&.{ el, "check", "--static", hello }, .inherit).code;
    }
    if (std.mem.eql(u8, step, "doctor-namespace")) {
        // The inner shell does not set pipefail, so the pipeline status is grep's.
        const doctor = s.run(&.{ el, "doctor", "--cvmfs" }, .capture);
        return s.pipe(doctor.stdout, &.{ "grep", "-F", "mount kind is a cvmfsexec namespace" }, .inherit).code;
    }
    return 2;
}

fn sOutside(d: *Dev) void {
    const s = d.s;
    if (s.cd(d.w) != 0) {
        s.halted = 1;
        return;
    }
    for ([_][]const u8{ "hello-c", "hello-cxx", "hello-pie", "hello-rs" }) |b| {
        const prog = s.run(&.{ "readelf", "-lW", b }, .capture);
        if (s.pipe(prog.stdout, &.{ "grep", "-E", "INTERP|Requesting" }, .inherit).code == 0) {
            s.halted = 1;
            return;
        }
        const dyn = s.run(&.{ "readelf", "-dW", b }, .capture);
        if (s.pipe(dyn.stdout, &.{ "grep", "-E", "NEEDED|RPATH|RUNPATH" }, .inherit).code == 0) {
            s.halted = 1;
            return;
        }
        const ran = s.run(&.{ "env", "-i", "PATH=/usr/bin:/bin", f(s.a, "./{s}", .{b}) }, .capture).code;
        if (ran != 0) {
            s.halted = ran;
            return;
        }
    }
}

fn sMountrepo(d: *Dev) void {
    const s = d.s;
    if (s.cd(static_cv) != 0) {
        s.halted = 1;
        return;
    }
    defer {
        _ = s.run(&.{ "./umountrepo", "software.eessi.io" }, .inherit);
        _ = s.run(&.{ "./umountrepo", "cvmfs-config.cern.ch" }, .inherit);
    }
    var code = s.run(&.{ "./mountrepo", "cvmfs-config.cern.ch" }, .inherit).code;
    if (code != 0) {
        s.halted = code;
        return;
    }
    code = s.run(&.{ "./mountrepo", "software.eessi.io" }, .inherit).code;
    if (code != 0) {
        s.halted = code;
        return;
    }
    const repo = f(s.a, "EESSI_CVMFS_REPO={s}/dist/cvmfs/software.eessi.io", .{static_cv});
    const doctor = s.run(&.{ "env", repo, d.el, "doctor", "--cvmfs" }, .capture);
    const grep = s.pipe(doctor.stdout, &.{ "grep", "-F", "mount kind is mountrepo" }, .inherit).code;
    if (grep != 0) {
        s.halted = grep;
        return;
    }
    if (s.run(&.{ "env", repo, d.el, "env" }, .capture).code != 2) {
        s.halted = 1;
        return;
    }
    if (s.run(&.{ "env", repo, d.el, "dev", "GCCcore/15.2.0" }, .capture).code != 2) {
        s.halted = 1;
        return;
    }
}

/// Run the static-link and mountrepo acceptance.
pub fn staticDev(s: *Site) u8 {
    const t = s.require("EB_LOCAL_TEST_ROOT", "set EB_LOCAL_TEST_ROOT to a scratch directory") orelse return 1;
    const el = s.require("EB_LOCAL_BIN", "set EB_LOCAL_BIN to the eb-local program") orelse return 1;
    static_cv = s.require("CVMFSEXEC", "set CVMFSEXEC to a cvmfsexec checkout") orelse return 1;
    s.set("CVMFS_HTTP_PROXY", launcher.nonempty(s.e.get("CVMFS_HTTP_PROXY")) orelse "DIRECT");
    const w = f(s.a, "{s}/work", .{t});
    s.removeTree(w);
    _ = s.mkdirp(f(s.a, "{s}/src/hello-rs/src", .{w}));
    _ = s.write(f(s.a, "{s}/src/hello.c", .{w}), fx.static_hello_c);
    _ = s.write(f(s.a, "{s}/src/hello.cc", .{w}), fx.static_hello_cc);
    _ = s.write(f(s.a, "{s}/src/hello-rs/Cargo.toml", .{w}), fx.static_cargo);
    _ = s.write(f(s.a, "{s}/src/hello-rs/src/main.rs", .{w}), fx.static_main_rs);
    var d: Dev = .{ .s = s, .w = w, .el = el };
    var pass: u32 = 0;
    var fail: u32 = 0;
    const st: TaskStyle = .{ .purge = false, .tail = 8 };
    task(&d, "c-exec", sCExec, st, &pass, &fail);
    task(&d, "c-pie", sCPie, st, &pass, &fail);
    task(&d, "rust", sRust, st, &pass, &fail);
    task(&d, "doctor-namespace", sDoctor, st, &pass, &fail);
    task(&d, "outside-runs", sOutside, st, &pass, &fail);
    task(&d, "mountrepo", sMountrepo, st, &pass, &fail);
    s.say("{d} passed, {d} failed\n", .{ pass, fail });
    return site.failStatus(fail);
}

test "rpathNotRunpath wants DT_RPATH and no DT_RUNPATH" {
    const rpath = " 0x000000000000000f (RPATH)            Library rpath: [/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/amd/zen4/software/GSL/2.8/lib]\n";
    const runpath = " 0x000000000000001d (RUNPATH)          Library runpath: [/cvmfs/software.eessi.io/GSL/lib]\n";
    try std.testing.expect(rpathNotRunpath(rpath, "GSL"));
    try std.testing.expect(!rpathNotRunpath(runpath, "GSL"));
    try std.testing.expect(!rpathNotRunpath(rpath ++ runpath, "GSL"));
}

test "cmakeArgs splits on whitespace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = cmakeArgs(arena.allocator(), " -DA=1  -DB=2\t");
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("-DB=2", got[1]);
}

test "language tasks name their modules" {
    try std.testing.expectEqualStrings("Julia/1.13.2", langModule("julia"));
    try std.testing.expectEqualStrings("", langModule("missing"));
}

test "cvmfsexec runs the site tool with argv" {
    const argv = namespaceArgv("/opt/eb-local/zig-out/bin/eb-local", "c-exec", "/scratch/work", "/usr/local/bin/eb local");
    try std.testing.expectEqualStrings("./cvmfsexec", argv[0]);
    try std.testing.expectEqualStrings("software.eessi.io", argv[1]);
    try std.testing.expectEqualStrings("--", argv[2]);
    try std.testing.expectEqualStrings("/opt/eb-local/zig-out/bin/eb-local", argv[3]);
    try std.testing.expectEqualStrings("__site", argv[4]);
    try std.testing.expectEqualStrings("static-ns", argv[5]);
    try std.testing.expectEqualStrings("c-exec", argv[6]);
    try std.testing.expectEqualStrings("/scratch/work", argv[7]);
    try std.testing.expectEqualStrings("/usr/local/bin/eb local", argv[8]);
    for (argv) |word| {
        try std.testing.expect(!std.mem.eql(u8, word, "bash"));
        try std.testing.expect(!std.mem.eql(u8, word, "-c"));
    }
}

test "development writers keep the develop here-document bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try testscratch.dir(a, "site-dev-fixtures");
    var s = try fx.testSite(a, dir);
    defer sys.close(s.out);
    defer s.removeTree(dir);
    var d: Dev = .{ .s = &s, .w = dir, .el = "eb-local" };
    const rows = [_]struct { file: []const u8, bytes: []const u8, develop: []const u8 }{
        .{ .file = "gslj0.c", .bytes = fx.dev_gslj0, .develop = fx.developOf("dev_gslj0") },
        .{ .file = "fft.c", .bytes = fx.dev_fft, .develop = fx.developOf("dev_fft") },
        .{ .file = "mpi.c", .bytes = fx.dev_mpi, .develop = fx.developOf("dev_mpi") },
        .{ .file = "CMakeLists.txt", .bytes = fx.dev_cmake_gsl, .develop = fx.developOf("dev_cmake_gsl") },
        .{ .file = "bessel.c", .bytes = fx.dev_bessel, .develop = fx.developOf("dev_bessel") },
        .{ .file = "setup.py", .bytes = fx.dev_setup, .develop = fx.developOf("dev_setup") },
        .{ .file = "meson-pyproject.toml", .bytes = fx.dev_meson_pyproject, .develop = fx.developOf("dev_meson_pyproject") },
        .{ .file = "meson.build", .bytes = fx.dev_meson_build, .develop = fx.developOf("dev_meson_build") },
        .{ .file = "skbuild-pyproject.toml", .bytes = fx.dev_skbuild_pyproject, .develop = fx.developOf("dev_skbuild_pyproject") },
        .{ .file = "skbuild-CMakeLists.txt", .bytes = fx.dev_skbuild_cmake, .develop = fx.developOf("dev_skbuild_cmake") },
        .{ .file = "Cargo.toml", .bytes = fx.lang_cargo, .develop = fx.developOf("lang_cargo") },
        .{ .file = "addon.c", .bytes = fx.lang_addon, .develop = fx.developOf("lang_addon") },
        .{ .file = "DESCRIPTION", .bytes = fx.lang_description, .develop = fx.developOf("lang_description") },
        .{ .file = "ext.c", .bytes = fx.lang_ext, .develop = fx.developOf("lang_ext") },
    };
    for (rows) |row| {
        const path = f(a, "{s}/{s}", .{ dir, row.file });
        try std.testing.expect(put(&d, path, row.bytes));
        const got = s.read(path) orelse return error.ReadFailed;
        try std.testing.expectEqualStrings(row.develop, got);
    }
    const jl = try std.mem.replaceOwned(u8, a, fx.lang_answer_jl, "$W", "/tmp/w");
    const jl_path = f(a, "{s}/answer.jl", .{dir});
    try std.testing.expect(put(&d, jl_path, jl));
    try std.testing.expectEqualStrings("ccall((:answer, \"/tmp/w/libanswer.so\"), Cint, ()) == 42 || error(\"answer\")\n", s.read(jl_path) orelse return error.ReadFailed);
}

test "static-dev writes the develop here-document bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try testscratch.dir(a, "site-static-fixtures");
    var s = try fx.testSite(a, dir);
    defer sys.close(s.out);
    defer s.removeTree(dir);
    const back = currentDir(&s);
    defer _ = s.cd(back);
    const cv = f(a, "{s}/cv", .{dir});
    try std.testing.expectEqual(@as(u8, 0), s.mkdirp(cv));
    try fx.testScript(&s, f(a, "{s}/cvmfsexec", .{cv}), "#!/bin/sh\nexit 1\n");
    try fx.testScript(&s, f(a, "{s}/mountrepo", .{cv}), "#!/bin/sh\nexit 1\n");
    try fx.testScript(&s, f(a, "{s}/umountrepo", .{cv}), "#!/bin/sh\nexit 0\n");
    const el = f(a, "{s}/eb-local", .{dir});
    try fx.testScript(&s, el, "#!/bin/sh\nexit 1\n");
    s.set("EB_LOCAL_TEST_ROOT", dir);
    s.set("EB_LOCAL_BIN", el);
    s.set("CVMFSEXEC", cv);
    const saved = static_cv;
    defer static_cv = saved;
    _ = staticDev(&s);
    const w = f(a, "{s}/work", .{dir});
    try std.testing.expectEqualStrings(fx.developOf("static_hello_c"), s.read(f(a, "{s}/src/hello.c", .{w})) orelse return error.ReadFailed);
    try std.testing.expectEqualStrings(fx.developOf("static_hello_cc"), s.read(f(a, "{s}/src/hello.cc", .{w})) orelse return error.ReadFailed);
    try std.testing.expectEqualStrings(fx.developOf("static_cargo"), s.read(f(a, "{s}/src/hello-rs/Cargo.toml", .{w})) orelse return error.ReadFailed);
    try std.testing.expectEqualStrings(fx.developOf("static_main_rs"), s.read(f(a, "{s}/src/hello-rs/src/main.rs", .{w})) orelse return error.ReadFailed);
}

fn mountrepoCase(a: Allocator, doctor_line: []const u8, doctor_code: u8) !?u8 {
    const dir = try testscratch.dir(a, "site-mountrepo");
    var s = try fx.testSite(a, dir);
    defer sys.close(s.out);
    defer s.removeTree(dir);
    const back = currentDir(&s);
    defer _ = s.cd(back);
    try fx.testScript(&s, f(a, "{s}/mountrepo", .{dir}), "#!/bin/sh\nexit 0\n");
    try fx.testScript(&s, f(a, "{s}/umountrepo", .{dir}), "#!/bin/sh\nexit 0\n");
    const el = f(a, "{s}/eb-local", .{dir});
    try fx.testScript(&s, el, f(a,
        \\#!/bin/sh
        \\case "$1" in
        \\doctor)
        \\  if [ -n '{s}' ]; then printf '%s\n' '{s}'; fi
        \\  exit {d}
        \\  ;;
        \\env|dev) exit 2 ;;
        \\esac
        \\exit 0
        \\
    , .{ doctor_line, doctor_line, doctor_code }));
    const saved = static_cv;
    defer static_cv = saved;
    static_cv = dir;
    var d: Dev = .{ .s = &s, .w = dir, .el = el };
    sMountrepo(&d);
    return s.halted;
}

test "sMountrepo takes the grep status when doctor fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(?u8, null), try mountrepoCase(a, "mount kind is mountrepo", 1));
    try std.testing.expectEqual(@as(?u8, null), try mountrepoCase(a, "mount kind is mountrepo", 0));
    try std.testing.expectEqual(@as(?u8, 1), try mountrepoCase(a, "", 1));
    try std.testing.expectEqual(@as(?u8, 1), try mountrepoCase(a, "", 0));
}
