//! Replacement measurements and the Nix development check for tests/site/.
//! `eb-local __site replace-under-dependents`, `eb-local __site guix-graft-under-dependents`, `eb-local __site spack-splice-under-dependents` and `eb-local __site nix-dev` run this code.

const std = @import("std");
const launcher = @import("launcher.zig");
const site = @import("site.zig");
const fx = @import("site_fixtures.zig");
const testscratch = @import("testscratch.zig");
const common = @import("zig_common");
const sys = common.sys;
const Site = site.Site;
const Allocator = std.mem.Allocator;

fn f(a: Allocator, comptime fmt: []const u8, args: anytype) []u8 {
    return launcher.fmt(a, fmt, args);
}

fn unbound(s: *Site, index: u8) u8 {
    s.warn("{s}: ${d}: unbound variable\n", .{ s.label, index });
    return 1;
}

/// The sizes after the work directory, or `fallback` when none are given.
pub fn sizesOf(args: []const []const u8, fallback: []const []const u8) []const []const u8 {
    if (args.len > 1) return args[1..];
    return fallback;
}

/// Whether `dump` from readelf -d has `(RPATH)` followed later by `needle`.
pub fn rpathNames(dump: []const u8, needle: []const u8) bool {
    const at = std.mem.indexOf(u8, dump, "(RPATH)") orelse return false;
    return std.mem.indexOfPos(u8, dump, at + "(RPATH)".len, needle) != null;
}

/// Whether `dump` names a Nix store glibc directory after `(RPATH)`.
pub fn rpathNixGlibc(dump: []const u8) bool {
    const at = std.mem.indexOf(u8, dump, "(RPATH)") orelse return false;
    const store = std.mem.indexOfPos(u8, dump, at + "(RPATH)".len, "/nix/store/") orelse return false;
    return std.mem.indexOfPos(u8, dump, store + "/nix/store/".len, "glibc-") != null;
}

/// The program interpreter that readelf -l reports.
pub fn interpreterOf(text: []const u8) []const u8 {
    const key = "Requesting program interpreter: ";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, key) orelse continue;
        const rest = line[at + key.len ..];
        const end = std.mem.lastIndexOfScalar(u8, rest, ']') orelse continue;
        return rest[0..end];
    }
    return "";
}

fn tempRoot(s: *Site) ?[]const u8 {
    const r = s.capture(&.{ "mktemp", "-d" });
    if (r.code != 0) return null;
    return r.stdout;
}

/// Run the Nix development check.
pub fn nixDev(s: *Site) u8 {
    s.errexit = true;
    const home = s.e.get("HOME") orelse {
        s.warn("{s}: HOME: unbound variable\n", .{s.label});
        return 1;
    };
    const nix_sh = f(s.a, "{s}/.nix-profile/etc/profile.d/nix.sh", .{home});
    if (launcher.isReadable(nix_sh)) {
        if (s.check(s.shell(f(s.a, ". {s}", .{site.quote(s.a, nix_sh)}))) != 0) return s.halted.?;
    }
    if (s.check(s.commandV("nix-shell").code) != 0) return s.halted.?;
    if (s.check(s.commandV("nix-build").code) != 0) return s.halted.?;
    const root = tempRoot(s) orelse return 1;
    defer s.removeTree(root);
    return nixBody(s, root);
}

/// The Nix derivation the unquoted here-document writes for ROOT, or null when an allocation fails.
fn nixFile(a: Allocator, root: []const u8) ?[]u8 {
    const with_root = std.mem.replaceOwned(u8, a, fx.nix_default, "${root}", root) catch return null;
    return std.mem.replaceOwned(u8, a, with_root, "\\$out", "$out") catch return null;
}

fn nixBody(s: *Site, root: []const u8) u8 {
    if (s.check(s.mkdirp(f(s.a, "{s}/lib", .{root}))) != 0) return s.halted.?;
    if (s.check(s.mkdirp(f(s.a, "{s}/src", .{root}))) != 0) return s.halted.?;
    if (s.check(s.write(f(s.a, "{s}/answer.c", .{root}), fx.nix_answer)) != 0) return s.halted.?;
    if (s.check(s.run(&.{ "/usr/bin/gcc", "-shared", "-fPIC", "-o", f(s.a, "{s}/lib/libanswer.so", .{root}), f(s.a, "{s}/answer.c", .{root}) }, .inherit).code) != 0) return s.halted.?;
    if (s.check(s.write(f(s.a, "{s}/src/t.c", .{root}), fx.nix_t)) != 0) return s.halted.?;
    const flags = f(s.a, "-L{s}/lib -lanswer -Wl,-rpath,{s}/lib -Wl,--disable-new-dtags", .{ root, root });
    const purity = s.capture(&.{ "nix-shell", "-p", "gcc", "--run", "printf %s \"${NIX_ENFORCE_PURITY-unset}\"" });
    if (s.check(purity.code) != 0) return s.halted.?;
    const impure = f(s.a, "{s}/impure", .{root});
    if (s.check(s.run(&.{ "nix-shell", "-p", "gcc", "--run", f(s.a, "gcc {s}/src/t.c {s} -o {s}", .{ root, flags, impure }) }, .inherit).code) != 0) return s.halted.?;
    const dump_r = s.capture(&.{ "readelf", "-d", impure });
    if (s.check(dump_r.code) != 0) return s.halted.?;
    const dump = dump_r.stdout;
    const lib = f(s.a, "{s}/lib", .{root});
    if (std.mem.indexOf(u8, dump, "(RUNPATH)") != null) {
        s.warn("impure shell recorded RUNPATH\n", .{});
        return 1;
    }
    if (!rpathNames(dump, lib)) {
        s.warn("impure shell dropped the outside directory\n", .{});
        return 1;
    }
    if (!rpathNixGlibc(dump)) {
        s.warn("impure shell omitted the Nix glibc directory\n", .{});
        return 1;
    }
    const prog = s.run(&.{ "readelf", "-l", impure }, .capture);
    if (s.check(prog.code) != 0) return s.halted.?;
    const interp = interpreterOf(prog.stdout);
    if (!std.mem.startsWith(u8, interp, "/nix/store/")) {
        s.warn("interpreter is {s}\n", .{interp});
        return 1;
    }
    if (s.check(s.run(&.{ "env", "-i", "PATH=/usr/bin:/bin", impure }, .inherit).code) != 0) return s.halted.?;
    const pure = f(s.a, "{s}/pure", .{root});
    if (s.check(s.run(&.{ "nix-shell", "--pure", "-p", "gcc", "--run", f(s.a, "gcc {s}/src/t.c {s} -o {s}", .{ root, flags, pure }) }, .inherit).code) != 0) return s.halted.?;
    const pdump_r = s.capture(&.{ "readelf", "-d", pure });
    if (s.check(pdump_r.code) != 0) return s.halted.?;
    if (std.mem.indexOf(u8, pdump_r.stdout, "(RUNPATH)") != null) {
        s.warn("pure shell recorded RUNPATH\n", .{});
        return 1;
    }
    if (!rpathNames(pdump_r.stdout, lib)) {
        s.warn("pure shell dropped the outside directory\n", .{});
        return 1;
    }
    const nix_file = nixFile(s.a, root) orelse return 1;
    if (s.check(s.write(f(s.a, "{s}/src/default.nix", .{root}), nix_file)) != 0) return s.halted.?;
    const sandbox = f(s.a, "{s}/sandbox.log", .{root});
    const code = s.runTo(&.{ "nix-build", f(s.a, "{s}/src/default.nix", .{root}), "--no-out-link" }, sandbox, false);
    if (code == 0) {
        s.warn("sandboxed nix-build linked the outside library\n", .{});
        return 1;
    }
    if (s.run(&.{ "grep", "-q", "cannot find -lanswer", sandbox }, .inherit).code != 0) {
        s.warn("sandbox log did not report the missing library\n", .{});
        s.warn("{s}", .{s.read(sandbox) orelse ""});
        return 1;
    }
    const ldd = s.run(&.{ "/usr/bin/ldd", "--version" }, .capture);
    if (s.check(ldd.code) != 0) return s.halted.?;
    const host = site.trimNl(s.pipe(ldd.stdout, &.{ "awk", "NR==1 { print $NF }" }, .capture).stdout);
    const glibc = s.pipe(f(s.a, "{s}\n", .{dump}), &.{ "sed", "-n", "s/.*glibc-\\([0-9.][0-9.]*\\).*/\\1/p" }, .capture);
    const nixglibc = site.firstLine(glibc.stdout);
    const nixv = s.run(&.{ "nix", "--version" }, .capture);
    if (s.check(nixv.code) != 0) return s.halted.?;
    const nix_version = site.trimNl(s.pipe(nixv.stdout, &.{ "awk", "NR==1 { print $NF }" }, .capture).stdout);
    s.say("nix-version:{s}\n", .{nix_version});
    s.say("host-glibc:{s}\n", .{host});
    s.say("nix-glibc:{s}\n", .{nixglibc});
    s.say("impure-rpath-kept:1\n", .{});
    s.say("pure-rpath-kept:1\n", .{});
    s.say("runpath-absent:1\n", .{});
    s.say("unloaded-exit:0\n", .{});
    s.say("sandbox-cannot-find:1\n", .{});
    s.say("nix-enforce-purity:{s}\n", .{purity.stdout});
    s.say("interpreter:{s}\n", .{interp});
    return 0;
}

const Tree = struct {
    repo: []const u8,
    b: []const u8,
    t: []const u8,
};

fn fixture(s: *Site, n: u32, dir: []const u8) Tree {
    if (site.isDir(dir)) {
        _ = s.run(&.{ "chmod", "-R", "u+w", dir }, .inherit);
        s.removeTree(dir);
    }
    const repo = f(s.a, "{s}/cvmfs/software.eessi.io", .{dir});
    const b = f(s.a, "{s}/versions/2026.06/software/linux/x86_64/amd/zen4", .{repo});
    const t = f(s.a, "{s}/projects/alice-materials-prefix/versions/2026.06/software/linux/x86_64/amd/zen4", .{dir});
    _ = s.run(&.{
        "mkdir",
        "-p",
        f(s.a, "{s}/src", .{dir}),
        f(s.a, "{s}/tmp", .{dir}),
        f(s.a, "{s}/software/val/1.0/lib", .{b}),
        f(s.a, "{s}/software/val/1.0/easybuild", .{b}),
        f(s.a, "{s}/modules/all/val", .{b}),
        f(s.a, "{s}/software/val/.1.0.g1/lib", .{t}),
        f(s.a, "{s}/modules/all/val", .{t}),
    }, .inherit);
    const site_toml = f(s.a, "{s}/site.toml", .{dir});
    _ = s.write(site_toml, "");
    _ = s.run(&.{ "chmod", "600", site_toml }, .inherit);
    _ = s.write(f(s.a, "{s}/src/val1.c", .{dir}), "int val(void) { return 1; }\n");
    _ = s.write(f(s.a, "{s}/src/val2.c", .{dir}), "int val(void) { return 2; }\n");
    _ = s.run(&.{ "cc", "-shared", "-fPIC", "-Wl,-soname,libval.so.1", "-o", f(s.a, "{s}/software/val/1.0/lib/libval.so.1", .{b}), f(s.a, "{s}/src/val1.c", .{dir}) }, .inherit);
    _ = s.run(&.{ "cc", "-shared", "-fPIC", "-Wl,-soname,libval.so.1", "-o", f(s.a, "{s}/software/val/.1.0.g1/lib/libval.so.1", .{t}), f(s.a, "{s}/src/val2.c", .{dir}) }, .inherit);
    _ = s.write(f(s.a, "{s}/modules/all/val/1.0.lua", .{b}), "-- module\n");
    _ = s.write(f(s.a, "{s}/src/t.c", .{dir}), "#include <stdio.h>\nint val(void);\nint main(void) { printf(\"val %d\\n\", val()); return 0; }\n");
    _ = s.mkdirp(f(s.a, "{s}/build", .{dir}));
    _ = s.run(&.{ "cc", "-o", f(s.a, "{s}/build/tool", .{dir}), f(s.a, "{s}/src/t.c", .{dir}), f(s.a, "{s}/software/val/1.0/lib/libval.so.1", .{b}), "-Wl,--disable-new-dtags", f(s.a, "-Wl,-rpath,{s}/software/val/1.0/lib", .{b}) }, .inherit);
    var i: u32 = 1;
    while (i <= n) : (i += 1) {
        const r = f(s.a, "{s}/software/tool{d}/1.0", .{ t, i });
        _ = s.run(&.{ "mkdir", "-p", f(s.a, "{s}/bin", .{r}), f(s.a, "{s}/lib/pkgconfig", .{r}), f(s.a, "{s}/easybuild", .{r}), f(s.a, "{s}/modules/all/tool{d}", .{ t, i }) }, .inherit);
        _ = s.run(&.{ "cp", f(s.a, "{s}/build/tool", .{dir}), f(s.a, "{s}/bin/tool", .{r}) }, .inherit);
        _ = s.write(f(s.a, "{s}/lib/pkgconfig/tool.pc", .{r}), f(s.a, "Name: tool\nVersion: 1.0\nDescription: tool\nLibs: -L{s}/software/val/1.0/lib -lval\n", .{b}));
        _ = s.write(f(s.a, "{s}/modules/all/tool{d}/1.0.lua", .{ t, i }), "-- module\n");
    }
    _ = s.run(&.{ "ln", "-s", f(s.a, "{s}/software/val/.1.0.g1", .{t}), f(s.a, "{s}/software/val/1.0", .{t}) }, .inherit);
    _ = s.write(f(s.a, "{s}/modules/all/val/1.0.lua", .{t}), f(s.a, "local root = \"{s}/software/val/1.0\"\nprepend_path(\"LD_LIBRARY_PATH\", pathJoin(root, \"lib\"))\n", .{t}));
    return .{ .repo = repo, .b = b, .t = t };
}

fn ebl(s: *Site, ebl_bin: []const u8, dir: []const u8, tree: Tree, args: []const []const u8) []const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(s.a, &.{
        "env",
        "-i",
        "PATH=/usr/bin:/bin",
        f(s.a, "HOME={s}", .{dir}),
        f(s.a, "TMPDIR={s}/tmp", .{dir}),
        f(s.a, "EB_LOCAL_CONFIG={s}/site.toml", .{dir}),
        f(s.a, "EB_LOCAL_PREFIX={s}/projects/alice-materials-prefix", .{dir}),
        f(s.a, "EESSI_CVMFS_REPO={s}", .{tree.repo}),
        "EESSI_VERSION=2026.06",
        "EESSI_SOFTWARE_SUBDIR=x86_64/amd/zen4",
        ebl_bin,
    }) catch std.process.exit(1);
    argv.appendSlice(s.a, args) catch std.process.exit(1);
    return argv.items;
}

fn loads(s: *Site, tree: Tree, n: u32, want: []const u8) u32 {
    var ok: u32 = 0;
    var i: u32 = 1;
    while (i <= n) : (i += 1) {
        const r = s.capture(&.{ "env", "-i", f(s.a, "{s}/software/tool{d}/1.0/bin/tool", .{ tree.t, i }) });
        if (std.mem.eql(u8, r.stdout, want)) ok += 1;
    }
    return ok;
}

fn headLines(text: []const u8, n: usize) []const u8 {
    var seen: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\n') {
            seen += 1;
            if (seen == n) return text[0 .. i + 1];
        }
    }
    return text;
}

/// Measure eb-local rebind, patchelf and Nixpkgs replaceDependencies under N dependents.
pub fn replaceUnderDependents(s: *Site) u8 {
    if (s.args.len < 1) return unbound(s, 1);
    if (s.args.len < 2) return unbound(s, 2);
    const ebl_bin = s.args[0];
    const w = s.args[1];
    _ = s.mkdirp(w);
    const have_nix = launcher.which(s.a, s.e, "nix-build") != null;
    var nixv: []const u8 = "no nix; its rows are left out";
    if (have_nix) {
        const nv = s.run(&.{ "nix", "--version" }, .capture);
        const nix_version = site.trimNl(s.pipe(nv.stdout, &.{ "awk", "{print $3}" }, .capture).stdout);
        const inst = s.run(&.{ "nix-instantiate", "--eval", "-E", "(import <nixpkgs> {}).lib.version" }, .capture);
        const pkgs = site.trimNl(s.pipe(inst.stdout, &.{ "tr", "-d", "\"" }, .capture).stdout);
        nixv = f(s.a, "nix {s}; nixpkgs {s}", .{ nix_version, pkgs });
    }
    const machine = s.capture(&.{ "uname", "-m" }).stdout;
    const cpus = s.capture(&.{"nproc"}).stdout;
    const ebl_version = s.capture(&.{ ebl_bin, "--version" }).stdout;
    const patchelf = s.capture(&.{ "patchelf", "--version" }).stdout;
    const fstype = s.capture(&.{ "stat", "-f", "-c", "%T", w }).stdout;
    s.say("host: {s}, {s} cpus; {s}; {s}; {s}; {s} file system\n", .{ machine, cpus, ebl_version, patchelf, nixv, fstype });
    s.say("method,N,rep,seconds,dependents_that_load_the_replacement,files_written,bytes_written,new_copies_of_dependents\n", .{});
    const salt = s.capture(&.{ "date", "+%s" }).stdout;
    const nix_expr = f(s.a, "{s}/replace-under-dependents.nix", .{s.here});
    for ([_]u32{ 10, 100, 1000 }) |n| {
        const dir = f(s.a, "{s}/fx-{d}", .{ w, n });
        var rep: u32 = 1;
        while (rep <= 3) : (rep += 1) {
            var tree = fixture(s, n, dir);
            var start = site.now(s);
            const rebind_out = f(s.a, "{s}/rebind.out", .{dir});
            var rc = s.runTo(ebl(s, ebl_bin, dir, tree, &.{ "rebind", "val/1.0" }), rebind_out, false);
            var end = site.now(s);
            if (rc != 0) s.warn("{s}", .{headLines(s.read(rebind_out) orelse "", 5)});
            const found = s.run(&.{ "find", f(s.a, "{s}/software", .{tree.t}), "-path", "*/tool*", "-type", "f", "(", "-name", "tool", "-o", "-name", "tool.pc", ")", "-printf", "%s\n" }, .capture);
            const bytes = site.trimNl(s.pipe(found.stdout, &.{ "awk", "{s+=$1} END{print s}" }, .capture).stdout);
            s.say("eb-local rebind (rc {d}),{d},{d},{s},{d},{d},{s},0\n", .{ rc, n, rep, site.elapsed(s, start, end), loads(s, tree, n, "val 2"), 2 * n, bytes });
            start = site.now(s);
            const tmp_link = f(s.a, "{s}/software/val/1.0.tmp", .{tree.t});
            if (s.run(&.{ "ln", "-sfn", f(s.a, "{s}/software/val/1.0", .{tree.b}), tmp_link }, .inherit).code == 0) {
                _ = s.run(&.{ "mv", "-T", tmp_link, f(s.a, "{s}/software/val/1.0", .{tree.t}) }, .inherit);
            }
            end = site.now(s);
            const back = loads(s, tree, n, "val 1");
            s.say("link switch after rebind (on the base again: {d}),{d},{d},{s},-,1,0,0\n", .{ back, n, rep, site.elapsed(s, start, end) });
            tree = fixture(s, n, dir);
            start = site.now(s);
            var i: u32 = 1;
            while (i <= n) : (i += 1) {
                _ = s.run(&.{ "patchelf", "--set-rpath", f(s.a, "{s}/software/val/1.0/lib", .{tree.t}), f(s.a, "{s}/software/tool{d}/1.0/bin/tool", .{ tree.t, i }) }, .inherit);
                _ = s.run(&.{ "sed", "-i", f(s.a, "s#{s}/software/val/1.0#{s}/software/val/1.0#g", .{ tree.b, tree.t }), f(s.a, "{s}/software/tool{d}/1.0/lib/pkgconfig/tool.pc", .{ tree.t, i }) }, .inherit);
            }
            end = site.now(s);
            s.say("patchelf and sed by hand,{d},{d},{s},{d},{d},{s},0\n", .{ n, rep, site.elapsed(s, start, end), loads(s, tree, n, "val 2"), 2 * n, bytes });
            if (!have_nix) continue;
            const n_text = f(s.a, "{d}", .{n});
            const salt_arg = f(s.a, "{s}-{d}-{d}", .{ salt, n, rep });
            const orig_log = f(s.a, "{s}/nix-orig-{d}.log", .{ w, n });
            _ = s.runTo(&.{ "nix-build", nix_expr, "--arg", "n", n_text, "--argstr", "salt", salt_arg, "-A", "orig", "-o", f(s.a, "{s}/orig-{d}", .{ w, n }), "-j", "8" }, orig_log, false);
            _ = s.runTo(&.{ "nix-build", nix_expr, "--arg", "n", n_text, "--argstr", "salt", salt_arg, "-A", "new", "-o", f(s.a, "{s}/new-{d}", .{ w, n }), "-j", "8" }, orig_log, true);
            const grafted = f(s.a, "{s}/grafted-{d}", .{ w, n });
            start = site.now(s);
            rc = s.runTo(&.{ "nix-build", nix_expr, "--arg", "n", n_text, "--argstr", "salt", salt_arg, "-A", "grafted", "-o", grafted, "-j", "8" }, f(s.a, "{s}/nix-graft-{d}.log", .{ w, n }), false);
            end = site.now(s);
            var ok: u32 = 0;
            var paths: std.ArrayList(u8) = .empty;
            i = 0;
            while (i < n) : (i += 1) {
                const tool = s.run(&.{f(s.a, "{s}/tool{d}/bin/tool", .{ grafted, i })}, .quiet);
                if (s.pipe(tool.stdout, &.{ "grep", "-q", "^val 2 " }, .quiet).code == 0) ok += 1;
                const real = s.capture(&.{ "readlink", "-f", f(s.a, "{s}/tool{d}", .{ grafted, i }) }).stdout;
                paths.appendSlice(s.a, real) catch return 1;
                paths.append(s.a, '\n') catch return 1;
            }
            const sorted = site.trimNl(s.pipe(paths.items, &.{ "sort", "-u" }, .capture).stdout);
            const listing = f(s.a, "{s}\n", .{sorted});
            const copies = site.wcLines(s, listing);
            var du_argv: std.ArrayList([]const u8) = .empty;
            du_argv.appendSlice(s.a, &.{ "du", "-sb" }) catch return 1;
            var words = std.mem.tokenizeAny(u8, sorted, " \t\n");
            var nfiles: u32 = 0;
            while (words.next()) |p| {
                du_argv.append(s.a, p) catch return 1;
                const files = s.run(&.{ "find", p, "-type", "f" }, .capture);
                nfiles += @intCast(std.mem.count(u8, files.stdout, "\n"));
            }
            const du = s.run(du_argv.items, .capture);
            const nbytes = site.trimNl(s.pipe(du.stdout, &.{ "awk", "{s+=$1} END{print s}" }, .capture).stdout);
            s.say("nixpkgs replaceDependencies (rc {d}),{d},{d},{s},{d},{d},{s},{s}\n", .{ rc, n, rep, site.elapsed(s, start, end), ok, nfiles, nbytes, copies });
        }
    }
    s.say("DONE\n", .{});
    return 0;
}

/// Measure a Guix graft under N dependents.
pub fn guixGraft(s: *Site) u8 {
    if (s.args.len < 1) return unbound(s, 1);
    const w = s.args[0];
    const sizes = sizesOf(s.args, &.{ "10", "100", "1000" });
    _ = s.mkdirp(w);
    const machine = s.capture(&.{ "uname", "-m" }).stdout;
    const cpus = s.capture(&.{"nproc"}).stdout;
    const gv = s.run(&.{ "guix", "--version" }, .capture);
    const guix_version = site.firstLine(gv.stdout);
    const desc = s.run(&.{ "guix", "describe" }, .quiet);
    const described = site.trimNl(s.pipe(desc.stdout, &.{ "tr", "\n", " " }, .capture).stdout);
    s.say("host: {s}, {s} cpus; {s}; {s}\n", .{ machine, cpus, guix_version, described });
    s.say("method,N,rep,seconds,dependents_that_load_the_replacement,files_in_new_outputs,bytes_in_new_outputs,new_copies_of_dependents\n", .{});
    const salt0 = s.capture(&.{ "date", "+%s" }).stdout;
    const bench = f(s.a, "{s}/guix-bench.scm", .{s.here});
    for (sizes) |n| {
        var rep: u32 = 1;
        while (rep <= 3) : (rep += 1) {
            s.set("BENCH_N", n);
            s.set("BENCH_SALT", f(s.a, "{s}-{s}-{d}", .{ salt0, n, rep }));
            const orig_out = f(s.a, "{s}/orig-{s}-{d}.out", .{ w, n, rep });
            const orig_log = f(s.a, "{s}/orig-{s}-{d}.log", .{ w, n, rep });
            if (s.runSplit(&.{ "guix", "build", "--no-grafts", "-f", bench }, orig_out, orig_log) != 0) {
                s.say("originals failed\n", .{});
                s.put(site.tail(s.read(orig_log) orelse "", 20));
                return 1;
            }
            _ = s.runSplit(&.{ "env", "BENCH_N=1", "BENCH_GRAFT=1", "guix", "build", "-f", bench }, "/dev/null", f(s.a, "{s}/warm-{s}-{d}.log", .{ w, n, rep }));
            const graft_out = f(s.a, "{s}/graft-{s}-{d}.out", .{ w, n, rep });
            const start = site.now(s);
            const rc = s.runSplit(&.{ "env", "BENCH_GRAFT=1", "guix", "build", "-f", bench }, graft_out, f(s.a, "{s}/graft-{s}-{d}.log", .{ w, n, rep }));
            const end = site.now(s);
            var ok: u64 = 0;
            var files: u64 = 0;
            var bytes: u64 = 0;
            var copies: u64 = 0;
            const orig_text = s.read(orig_out) orelse "";
            var lines = std.mem.splitScalar(u8, s.read(graft_out) orelse "", '\n');
            while (lines.next()) |raw| {
                const p = std.mem.trim(u8, raw, " \t");
                if (p.len == 0) continue;
                if (!site.isDir(p)) continue;
                if (lineListed(orig_text, p)) continue;
                copies += 1;
                const tool = s.run(&.{ "env", "-i", f(s.a, "{s}/bin/tool", .{p}) }, .quiet);
                if (std.mem.eql(u8, site.trimNl(tool.stdout), "val 2")) ok += 1;
                const fl = s.run(&.{ "find", p, "-type", "f" }, .capture);
                files += std.mem.count(u8, fl.stdout, "\n");
                const du = s.capture(&.{ "du", "-sb", p }).stdout;
                const tab = std.mem.indexOfScalar(u8, du, '\t') orelse du.len;
                bytes += std.fmt.parseInt(u64, std.mem.trim(u8, du[0..tab], " "), 10) catch 0;
            }
            s.say("guix graft (rc {d}),{s},{d},{s},{d},{d},{d},{d}\n", .{ rc, n, rep, site.elapsed(s, start, end), ok, files, bytes, copies });
        }
    }
    s.say("DONE\n", .{});
    return 0;
}

fn lineListed(text: []const u8, want: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, l, want)) return true;
    return false;
}

fn spackArgv(s: *Site, bin: []const u8, args: []const []const u8) []const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(s.a, bin) catch std.process.exit(1);
    argv.appendSlice(s.a, args) catch std.process.exit(1);
    return argv.items;
}

/// The Spack package file of benchtool `i`.
pub fn benchtool(a: Allocator, i: u32) []u8 {
    const n = launcher.fmt(a, "{d}", .{i});
    defer a.free(n);
    return std.mem.replaceOwned(u8, a, fx.spack_benchtool, "$i", n) catch std.process.exit(1);
}

/// Measure an explicit Spack splice under N dependents.
pub fn spackSplice(s: *Site) u8 {
    if (s.args.len < 1) return unbound(s, 1);
    const sizes = sizesOf(s.args, &.{ "10", "100" });
    _ = s.mkdirp(s.args[0]);
    const w = site.realpath(s.a, s.args[0]) orelse return 1;
    const spack_dir = f(s.a, "{s}/spack", .{w});
    if (!site.isDir(spack_dir)) {
        _ = s.run(&.{ "git", "clone", "-q", "--depth", "1", "--branch", "v1.2.2", "https://github.com/spack/spack", spack_dir }, .inherit);
    }
    const config = f(s.a, "{s}/config", .{w});
    s.set("SPACK_USER_CONFIG_PATH", config);
    s.set("SPACK_USER_CACHE_PATH", f(s.a, "{s}/cache", .{w}));
    const sp = f(s.a, "{s}/bin/spack", .{spack_dir});
    const repo = f(s.a, "{s}/repo/spack_repo/bench", .{w});
    if (!site.isDir(repo)) {
        _ = s.run(spackArgv(s, sp, &.{ "repo", "create", f(s.a, "{s}/repo", .{w}), "bench" }), .capture);
        _ = s.run(spackArgv(s, sp, &.{ "repo", "add", repo }), .capture);
    }
    var max: i64 = 0;
    for (sizes) |n| {
        const v = std.fmt.parseInt(i64, n, 10) catch 0;
        if (v > max) max = v;
    }
    _ = s.mkdirp(f(s.a, "{s}/packages/benchval", .{repo}));
    _ = s.write(f(s.a, "{s}/packages/benchval/package.py", .{repo}), fx.spack_benchval);
    var i: u32 = 0;
    while (i < max) : (i += 1) {
        const pkg = f(s.a, "{s}/packages/benchtool{d}", .{ repo, i });
        _ = s.mkdirp(pkg);
        _ = s.write(f(s.a, "{s}/package.py", .{pkg}), benchtool(s.a, i));
    }
    _ = s.run(spackArgv(s, sp, &.{ "compiler", "find" }), .quiet);
    s.say("host: {s}, {s} cpus; spack {s}\n", .{ s.capture(&.{ "uname", "-m" }).stdout, s.capture(&.{"nproc"}).stdout, s.capture(spackArgv(s, sp, &.{"--version"})).stdout });
    const install_val = f(s.a, "{s}/install-val.log", .{w});
    var code = s.runTo(spackArgv(s, sp, &.{ "install", "-j", "8", "benchval@1.0" }), install_val, false);
    if (code == 0) code = s.runTo(spackArgv(s, sp, &.{ "install", "-j", "8", "benchval@1.1" }), install_val, true);
    if (code != 0) {
        s.say("library install failed\n", .{});
        s.put(site.tail(s.read(install_val) orelse "", 20));
        return 1;
    }
    const new = site.firstLine(s.run(spackArgv(s, sp, &.{ "find", "--format", "{hash}", "benchval@1.1" }), .capture).stdout);
    s.say("method,N,seconds,dependents_that_load_the_replacement,files_in_new_prefixes,bytes_in_new_prefixes,new_copies_of_dependents\n", .{});
    for (sizes) |n| {
        _ = s.run(&.{ "rm", "-f", f(s.a, "{s}/concretizer.yaml", .{config}) }, .inherit);
        const count = std.fmt.parseInt(u32, n, 10) catch 0;
        var specs: std.ArrayList([]const u8) = .empty;
        var tools: std.ArrayList([]const u8) = .empty;
        i = 0;
        while (i < count) : (i += 1) {
            specs.append(s.a, f(s.a, "benchtool{d}^benchval@1.0", .{i})) catch return 1;
            tools.append(s.a, f(s.a, "benchtool{d}", .{i})) catch return 1;
        }
        var install: std.ArrayList([]const u8) = .empty;
        install.appendSlice(s.a, &.{ sp, "install", "-j", "8" }) catch return 1;
        install.appendSlice(s.a, specs.items) catch return 1;
        const install_log = f(s.a, "{s}/install-{s}.log", .{ w, n });
        if (s.runTo(install.items, install_log, false) != 0) {
            s.say("dependents install failed\n", .{});
            s.put(site.tail(s.read(install_log) orelse "", 20));
            return 1;
        }
        _ = s.mkdirp(config);
        _ = s.write(f(s.a, "{s}/concretizer.yaml", .{config}), f(s.a, "concretizer:\n  splice:\n    explicit:\n    - target: benchval@1.0\n      replacement: benchval@1.1/{s}\n", .{new}));
        var splice: std.ArrayList([]const u8) = .empty;
        splice.appendSlice(s.a, &.{ sp, "install", "-j", "8" }) catch return 1;
        splice.appendSlice(s.a, tools.items) catch return 1;
        var start = site.now(s);
        const rc = s.runTo(splice.items, f(s.a, "{s}/splice-{s}.log", .{ w, n }), false);
        var end = site.now(s);
        var ok: u64 = 0;
        var files: u64 = 0;
        var bytes: u64 = 0;
        var copies: u64 = 0;
        i = 0;
        while (i < count) : (i += 1) {
            const found = s.run(spackArgv(s, sp, &.{ "find", "--format", "{prefix}", f(s.a, "benchtool{d} ^benchval@1.1", .{i}) }), .quiet);
            const p = site.firstLine(site.trimNl(found.stdout));
            if (p.len == 0 or !site.isDir(p)) continue;
            copies += 1;
            const tool = s.run(&.{ "env", "-i", f(s.a, "{s}/bin/tool", .{p}) }, .quiet);
            if (std.mem.eql(u8, site.trimNl(tool.stdout), "val 2")) ok += 1;
            const fl = s.run(&.{ "find", p, "-type", "f" }, .capture);
            files += std.mem.count(u8, fl.stdout, "\n");
            const du = s.capture(&.{ "du", "-sb", p }).stdout;
            const tab = std.mem.indexOfScalar(u8, du, '\t') orelse du.len;
            bytes += std.fmt.parseInt(u64, std.mem.trim(u8, du[0..tab], " "), 10) catch 0;
        }
        s.say("spack explicit splice (rc {d}),{s},{s},{d},{d},{d},{d}\n", .{ rc, n, site.elapsed(s, start, end), ok, files, bytes, copies });
        var spec: std.ArrayList([]const u8) = .empty;
        spec.appendSlice(s.a, &.{ sp, "spec" }) catch return 1;
        spec.appendSlice(s.a, tools.items) catch return 1;
        start = site.now(s);
        _ = s.run(spec.items, .quiet);
        end = site.now(s);
        s.say("spack concretization alone for the same specs,{s},{s},-,0,0,0\n", .{ n, site.elapsed(s, start, end) });
    }
    s.say("DONE\n", .{});
    return 0;
}

test "rpathNames and rpathNixGlibc read the RPATH entry" {
    const dump = " (RPATH) Library rpath: [/tmp/x/lib:/nix/store/abc-glibc-2.44/lib]\n";
    try std.testing.expect(rpathNames(dump, "/tmp/x/lib"));
    try std.testing.expect(rpathNixGlibc(dump));
    try std.testing.expect(!rpathNixGlibc(" (RUNPATH) Library runpath: [/nix/store/abc-glibc-2.44/lib]\n"));
}

test "interpreterOf reads the program interpreter" {
    const text = "      [Requesting program interpreter: /nix/store/abc-glibc-2.44/lib/ld-linux-x86-64.so.2]\n";
    try std.testing.expectEqualStrings("/nix/store/abc-glibc-2.44/lib/ld-linux-x86-64.so.2", interpreterOf(text));
}

test "benchtool matches the unquoted shell heredoc" {
    const a = std.testing.allocator;
    const got = benchtool(a, 7);
    defer a.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "class Benchtool7(Package):") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "class Benchtool$i") == null);
    const c_src = "f.write('#include <stdio.h>\\nint val(void);\\nint main(void) { printf(\"val %d\\\\n\", val()); return 0; }\\n')";
    const pc = "f.write(\"Name: tool\\nVersion: 1.0\\nDescription: tool\\nLibs: -L%s -lval\\n\" % spec[\"benchval\"].prefix.lib)";
    try std.testing.expect(std.mem.indexOf(u8, got, c_src) != null);
    try std.testing.expect(std.mem.indexOf(u8, got, pc) != null);
}

test "sizesOf falls back when no size is given" {
    try std.testing.expectEqual(@as(usize, 2), sizesOf(&.{"w"}, &.{ "10", "100" }).len);
    try std.testing.expectEqualStrings("7", sizesOf(&.{ "w", "7" }, &.{ "10", "100" })[0]);
}

test "replacement writers keep the develop here-document bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try testscratch.dir(a, "site-replace-fixtures");
    var s = try fx.testSite(a, dir);
    defer sys.close(s.out);
    defer s.removeTree(dir);
    const tool = benchtool(a, 7);
    const tool_path = f(a, "{s}/benchtool.py", .{dir});
    try std.testing.expectEqual(@as(u8, 0), s.write(tool_path, tool));
    try std.testing.expectEqualStrings(fx.develop_benchtool7, s.read(tool_path) orelse return error.ReadFailed);
    const val_path = f(a, "{s}/benchval.py", .{dir});
    try std.testing.expectEqual(@as(u8, 0), s.write(val_path, fx.spack_benchval));
    try std.testing.expectEqualStrings(fx.developOf("spack_benchval"), s.read(val_path) orelse return error.ReadFailed);
    const answer_path = f(a, "{s}/answer.c", .{dir});
    try std.testing.expectEqual(@as(u8, 0), s.write(answer_path, fx.nix_answer));
    try std.testing.expectEqualStrings(fx.developOf("nix_answer"), s.read(answer_path) orelse return error.ReadFailed);
    const t_path = f(a, "{s}/t.c", .{dir});
    try std.testing.expectEqual(@as(u8, 0), s.write(t_path, fx.nix_t));
    try std.testing.expectEqualStrings(fx.developOf("nix_t"), s.read(t_path) orelse return error.ReadFailed);
    const nix = nixFile(a, "/tmp/r") orelse return error.OutOfMemory;
    const nix_path = f(a, "{s}/default.nix", .{dir});
    try std.testing.expectEqual(@as(u8, 0), s.write(nix_path, nix));
    const develop_nix =
        \\let pkgs = import <nixpkgs> {};
        \\in pkgs.stdenv.mkDerivation {
        \\  name = "answer-link";
        \\  src = ./.;
        \\  buildPhase = ''
        \\    gcc t.c -L/tmp/r/lib -lanswer -Wl,-rpath,/tmp/r/lib -Wl,--disable-new-dtags -o a.out
        \\  '';
        \\  installPhase = "mkdir -p $out";
        \\}
    ++ "\n";
    try std.testing.expectEqualStrings(develop_nix, s.read(nix_path) orelse return error.ReadFailed);
}

test "nixFile reports an allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expect(nixFile(failing.allocator(), "/tmp/r") == null);
}
