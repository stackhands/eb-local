//! `eb-local __plan-check`: the decision a build takes from EasyBuild's
//! own plan, and the run-path filter value.
//!
//! The Zig launcher runs this program with `--guard`, which runs `eb -D ARGS` once and reads that plan.
//! The plan lists each module a run touches with a marker: blank for a module the
//! run installs, `x` for one already installed, `R` for `--rebuild` and `F`
//! for `--force`. Two rules read it.
//!
//! - An install directory that is a symbolic link, or that is reached through
//!   one below `software/`, must not be installed into. EasyBuild cleans an
//!   install directory through the path, which empties the tree behind a link,
//!   and a linked `software/NAME` sends the whole install into another tree. A
//!   plan that names such a directory with any marker but `x` stops the run.
//! - A module that `[forwarders] names` lists, that the base provides for the
//!   CPU target and that the plan marks `x`, with no forwarder or install in
//!   the prefix or the trees below it, would bind a consumer to the base path
//!   for good. The run stops (`fail`) or says so and goes on (`warn`).
//!
//! The matching rule for a listed name is `config.forwardMatches`; no other
//! copy of it exists. Exit status 0 lets the run go on, 2 refuses it.
const std = @import("std");
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const cli = common.cli;
const config = @import("config.zig");
const providers = @import("providers.zig");
const launcher = @import("launcher.zig");
const Allocator = std.mem.Allocator;

/// What a plan line says about its module.
pub const Mark = enum {
    /// Blank: the run installs it.
    install,
    /// `x`: it is installed and the run leaves it.
    present,
    /// `R`: `--rebuild`.
    rebuild,
    /// `F`: `--force`.
    force,
    /// Any other byte. A run that does not leave the module alone is not
    /// treated as one that does.
    other,

    /// Whether the run writes into the module's install directory.
    pub fn writes(m: Mark) bool {
        return m != .present;
    }
};

/// One module line of a plan.
pub const Entry = struct {
    mark: Mark,
    /// `NAME/VERSION`, the directory below `software/`.
    module: []const u8,
    /// The easyconfig the line names, as printed.
    spec: []const u8 = "",
};

fn markOf(c: u8) Mark {
    return switch (c) {
        ' ' => .install,
        'x' => .present,
        'R' => .rebuild,
        'F' => .force,
        else => .other,
    };
}

/// The `NAME/VERSION` in the text after `(module: `. A flat naming scheme
/// prints it alone. A hierarchical one prints `SUBDIR | NAME/VERSION`: the
/// module's place in the hierarchy, then the short name (EasyBuild 5.4.2,
/// `easybuild/tools/robot.py`, `dry_run`). The short name is the last column.
/// Empty when the column is blank.
pub fn moduleName(column: []const u8) []const u8 {
    const whole = std.mem.trim(u8, column, " \t");
    var last: []const u8 = "";
    var parts = std.mem.splitSequence(u8, whole, " | ");
    while (parts.next()) |raw| last = std.mem.trim(u8, raw, " \t");
    return last;
}

/// The module of one plan line, or null for a line that is not a module line:
/// ` * [S] PATH (module: NAME/VERSION)`. The last `(module: ` that a `)`
/// closes names the module. A trailing carriage return is ignored.
pub fn parseLine(line_in: []const u8) ?Entry {
    const line = std.mem.trimEnd(u8, line_in, "\r");
    const head = " * [";
    if (line.len < head.len + 2 or !std.mem.startsWith(u8, line, head)) return null;
    if (line[head.len + 1] != ']' or line.len < head.len + 3 or line[head.len + 2] != ' ') return null;
    const key = "(module: ";
    var end = line.len;
    while (std.mem.lastIndexOf(u8, line[0..end], key)) |at| {
        const from = at + key.len;
        if (std.mem.indexOfScalarPos(u8, line, from, ')')) |close| {
            const module = moduleName(line[from..close]);
            if (module.len == 0) return null;
            const spec = std.mem.trim(u8, line[head.len + 3 .. at], " ");
            return .{ .mark = markOf(line[head.len]), .module = module, .spec = spec };
        }
        end = at;
    }
    return null;
}

/// Every module line of `text`, in order.
pub fn parse(a: Allocator, text: []const u8) Allocator.Error![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (parseLine(line)) |e| try out.append(a, e);
    }
    return out.items;
}

/// What the check asks of the file system. `isLink` is lstat, `isDir` is stat.
pub const Probe = struct {
    ctx: *const anyopaque,
    is_link: *const fn (ctx: *const anyopaque, path: []const u8) bool,
    is_dir: *const fn (ctx: *const anyopaque, path: []const u8) bool,
};

fn realIsLink(_: *const anyopaque, path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, false) catch |e| return e != error.NotFound;
    return st.isLink();
}

fn realIsDir(_: *const anyopaque, path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.isDir();
}

var no_ctx: u8 = 0;

/// The probe of the real file system.
pub const real_probe: Probe = .{ .ctx = &no_ctx, .is_link = realIsLink, .is_dir = realIsDir };

/// What a listed module without a forwarder does to the build.
pub const Missing = enum { warn, fail };

/// What the checks read: the layer, the target, the base and the policy.
pub const Options = struct {
    /// The selected layer's tree for the CPU target, where `software/NAME/VERSION` lives.
    installpath: []const u8,
    /// The CPU target, `x86_64/amd/zen4`. Empty switches the names rule off.
    target: []const u8 = "",
    /// The EESSI version. Empty switches the names rule off.
    eessi_version: []const u8 = "",
    /// The base repository root.
    repo: []const u8 = "",
    /// More trees, colon separated: those below the selected layer.
    trees: []const u8 = "",
    /// `forwarders.names`, separated by white space. Empty switches the names rule off.
    names: []const u8 = "",
    missing: Missing = .warn,
};

/// What the check says: text for standard error, and whether it stops the run.
pub const Verdict = struct {
    refuse: bool = false,
    text: []const u8 = "",
    /// The link that stopped the run: the install directory, or the directory
    /// above it that is one. Empty for any other verdict.
    linked: []const u8 = "",
};

/// The exit status that reports a linked install directory, named on standard
/// output; the Zig launcher prints the refusal, and `--explain` shows it.
pub const linked_status: u8 = 3;

/// The message for a plan that installs into the linked directory `install`.
pub fn linkedMessage(a: Allocator, install: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "eb-local: {s} is a symbolic link, and this run would install into it. EasyBuild cleans an install directory through the path, which empties the tree behind the link. A forwarded name is rebuilt with the staged-rebuild tool; nothing was built.\n", .{install});
}

fn covered(a: Allocator, trees: []const []const u8, module: []const u8, probe: Probe) Allocator.Error!bool {
    for (trees) |tree| {
        const at = try std.fs.path.join(a, &.{ tree, "software", module });
        if (probe.is_link(probe.ctx, at) or probe.is_dir(probe.ctx, at)) return true;
    }
    return false;
}

/// The first symbolic link on the way from `software/` down to the install
/// directory of `module`: `software/NAME`, then `software/NAME/VERSION`, one
/// lstat per component. Null when every component names itself.
fn moduleEscapes(module: []const u8) bool {
    if (module.len == 0 or module[0] == '/') return true;
    var it = std.mem.splitScalar(u8, module, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, 0) != null) return true;
    }
    return false;
}

/// The install component of `module` that is a symbolic link, if one is.
pub fn linkedComponent(a: Allocator, installpath: []const u8, module: []const u8, probe: Probe) Allocator.Error!?[]const u8 {
    const software = try std.fmt.allocPrint(a, "{s}/software", .{installpath});
    if (probe.is_link(probe.ctx, software)) return software;
    if (module.len == 0) return null;
    if (moduleEscapes(module)) return try std.fmt.allocPrint(a, "{s}/software/{s}", .{ installpath, module });
    var end: usize = 0;
    while (end < module.len) {
        end = std.mem.indexOfScalarPos(u8, module, end + 1, '/') orelse module.len;
        const at = try std.fmt.allocPrint(a, "{s}/software/{s}", .{ installpath, module[0..end] });
        if (probe.is_link(probe.ctx, at)) return at;
    }
    return null;
}

/// Decide a plan. An install directory that is a link, or that a link above
/// it leads to, refuses first. Then the names rule collects each listed module
/// the base provides that has no forwarder.
pub fn decide(a: Allocator, o: Options, entries: []const Entry, probe: Probe) Allocator.Error!Verdict {
    for (entries) |e| {
        if (!e.mark.writes()) continue;
        if (try linkedComponent(a, o.installpath, e.module, probe)) |link| return .{ .refuse = true, .text = try linkedMessage(a, link), .linked = link };
    }
    if (o.names.len == 0 or o.target.len == 0 or o.eessi_version.len == 0) return .{};
    if (o.repo.len == 0) return .{ .refuse = true, .text = try std.fmt.allocPrint(a, "eb-local: the forwarder check has no repository, so the base tree was not read; nothing was built.\n", .{}) };
    var names: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeAny(u8, o.names, " \t\n");
    while (words.next()) |w| try names.append(a, w);
    if (names.items.len == 0) return .{};

    var trees: std.ArrayList([]const u8) = .empty;
    try trees.append(a, o.installpath);
    const tail = try std.fmt.allocPrint(a, "/software/linux/{s}", .{o.target});
    var more = std.mem.splitScalar(u8, o.trees, ':');
    while (more.next()) |t| {
        if (t.len > 0 and std.mem.endsWith(u8, t, tail)) try trees.append(a, t);
    }
    const base = try std.fmt.allocPrint(a, "{s}/versions/{s}/software/linux/{s}/software", .{ o.repo, o.eessi_version, o.target });

    var seen: std.ArrayList([]const u8) = .empty;
    var list: std.ArrayList(u8) = .empty;
    for (entries) |e| {
        if (e.mark != .present) continue;
        const in_base = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, e.module });
        if (!probe.is_dir(probe.ctx, in_base)) continue;
        var dup = false;
        for (seen.items) |m| if (std.mem.eql(u8, m, e.module)) {
            dup = true;
        };
        if (dup) continue;
        const entry = config.forwardEntryFor(names.items, e.module) orelse continue;
        if (try covered(a, trees.items, e.module, probe)) continue;
        try seen.append(a, e.module);
        try list.print(a, "\n  {s} (base copy {s}; forwarders.names entry {s}; no forwarder for it in this prefix or below it)", .{ e.module, in_base, entry });
    }
    if (seen.items.len == 0) return .{};
    var out: std.ArrayList(u8) = .empty;
    if (o.missing == .fail) {
        try out.print(a, "eb-local: this build depends on {d} module(s) the site forwards (forwarders.names) that have no forwarder for CPU target {s}:{s}\n", .{ seen.items.len, o.target, list.items });
        try out.print(a, "A consumer built now would record the base path and never follow a take over. Each name has to be adopted as a forwarder for {s} first; nothing was built.\n", .{o.target});
        return .{ .refuse = true, .text = out.items };
    }
    try out.print(a, "eb-local: warning: this build depends on {d} module(s) the site forwards (forwarders.names) that have no forwarder for CPU target {s}:{s}\n", .{ seen.items.len, o.target, list.items });
    try out.print(a, "A consumer built now records the base path and never follows a take over. Each name has to be adopted as a forwarder for {s} first; the build proceeds.\n", .{o.target});
    return .{ .text = out.items };
}

const usage = "usage: eb-local __plan-check --installpath DIR [--target ARCH] [--eessi-version V] [--repo DIR] [--trees A:B] [--names \"N ...\"] [--missing fail|warn] < PLAN\n       eb-local __plan-check --filter-add REGEX[,REGEX...]\n       eb-local __plan-check --guard --installpath DIR [-- EB_ARGS...]\n";

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (s.len > 0) s else null;
}

const LinkScan = enum { none, link, failed };

/// `software` itself, then one level of children and their children.
/// A missing `software` directory is none. Any other error is failed.
fn softwareLinkScan(a: Allocator, installpath: []const u8) LinkScan {
    const sw = std.fs.path.join(a, &.{ installpath, "software" }) catch return .failed;
    const top = fsx.statAt(fsx.cwd, sw, false) catch |e| switch (e) {
        error.NotFound => return .none,
        else => return .failed,
    };
    if (top.isLink()) return .link;
    if (!top.isDir()) return .none;
    const sw_fd = fsx.openDir(fsx.cwd, sw, false) catch return .failed;
    defer sys.close(sw_fd);
    var it = fsx.DirIter.init(a, sw_fd) catch return .failed;
    defer it.deinit(a);
    while (true) {
        const e = (it.next() catch return .failed) orelse break;
        const st = fsx.statAt(sw_fd, e.name, false) catch return .failed;
        if (st.isLink()) return .link;
        if (!st.isDir()) continue;
        const sub_fd = fsx.openDir(sw_fd, e.name, false) catch return .failed;
        defer sys.close(sub_fd);
        var vit = fsx.DirIter.init(a, sub_fd) catch return .failed;
        defer vit.deinit(a);
        while (true) {
            const kid = (vit.next() catch return .failed) orelse break;
            const kst = fsx.statAt(sub_fd, kid.name, false) catch return .failed;
            if (kst.isLink()) return .link;
        }
    }
    return .none;
}

fn isPlanOnlyArg(arg: []const u8) bool {
    const flags = [_][]const u8{
        "-D", "--dry-run", "--dry-run-short", "-x", "--extended-dry-run", "-h", "--help", "--version",
    };
    for (flags) |f| if (std.mem.eql(u8, arg, f)) return true;
    return false;
}

fn runGuard(a: Allocator, env: *const std.process.Environ.Map, installpath: []const u8, eb_args: []const []const u8) u8 {
    const linked = switch (softwareLinkScan(a, installpath)) {
        .link => true,
        .none => false,
        .failed => {
            cli.err("eb-local: cannot read {s}/software; nothing was built.\n", .{installpath});
            return 2;
        },
    };
    const fwd_names = nonEmpty(env.get("EB_LOCAL_FWDCHECK_NAMES")) orelse "";
    const policy = fwd_names.len > 0;
    const filter_add = nonEmpty(env.get("EB_LOCAL_RPATH_FILTER_ADD"));
    const updated_filter: ?[]const u8 = if (filter_add) |add| blk: {
        const value = providers.rpathFilterValue(a, env.get("EASYBUILD_RPATH_FILTER"), add);
        cli.put(1, value);
        break :blk value;
    } else null;

    if (nonEmpty(env.get("EB_LOCAL_RUN_TOOL")) != null) return 0;
    if (!linked and !policy) return 0;
    for (eb_args) |arg| if (isPlanOnlyArg(arg)) return 0;

    const eb_exe = proc.which(a, "eb", env.get("PATH") orelse "") catch null;
    var plan_text: []const u8 = "";
    var plan_ok = false;
    if (eb_exe) |exe| {
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, &.{ exe, "-D" }) catch {
            cli.err("eb-local: __plan-check: out of memory\n", .{});
            return 2;
        };
        argv.appendSlice(a, eb_args) catch {
            cli.err("eb-local: __plan-check: out of memory\n", .{});
            return 2;
        };
        // EESSI-extend already exports EASYBUILD_INSTALLPATH. Passing
        // --installpath again makes `eb -D` a different command from the one
        // the build runs. The guard still receives --installpath itself.
        var envb: common.env.Builder = .init(a);
        var eit = env.iterator();
        while (eit.next()) |e| envb.set(e.key_ptr.*, e.value_ptr.*) catch return 2;
        if (updated_filter) |f| envb.set("EASYBUILD_RPATH_FILTER", f) catch return 2;
        envb.set("EASYBUILD_INSTALLPATH", installpath) catch return 2;
        envb.set("EASYBUILD_PREFIX", installpath) catch return 2;
        const envp = envb.envp() catch return 2;
        var run_exe: []const u8 = exe;
        var run_argv: []const []const u8 = argv.items;
        if (launcher.resolveFixtureEb(a, env, argv.items)) |resolved| {
            if (resolved.code) |code| {
                plan_ok = code == 0;
                plan_text = "";
            } else if (resolved.exe.len > 0) {
                run_exe = resolved.exe;
                run_argv = resolved.argv;
            }
        }
        if (!plan_ok) {
            if (proc.run(a, run_exe, run_argv, envp, .{
                .stdout_limit = 64 << 20,
                .stderr_limit = 64 << 10,
                .timeout_ms = 600_000,
            })) |ran| {
                if (ran.term.code() == 0) {
                    plan_text = ran.stdout;
                    plan_ok = true;
                }
            } else |_| {}
        }
    }
    if (!plan_ok) {
        if (linked or policy) {
            cli.err("eb-local: eb -D could not make the plan of this run, and {s}/software holds a symbolic link or a forwarder rule is in force, so nothing says the run stays out of the tree behind it. Run eb -D with the same arguments to see its error; nothing was built.\n", .{installpath});
            return 2;
        }
        plan_text = "";
    }
    if (linked and std.mem.indexOf(u8, plan_text, " * [") == null) {
        cli.err("eb-local: eb -D printed a plan that names no module, and {s}/software holds a symbolic link, so nothing says the run stays out of the tree behind it. Run eb -D with the same arguments to see what it prints; nothing was built.\n", .{installpath});
        return 2;
    }

    const target = nonEmpty(env.get("EB_LOCAL_CPU_TARGET")) orelse (nonEmpty(env.get("EESSI_SOFTWARE_SUBDIR")) orelse "");
    const missing_str = nonEmpty(env.get("EB_LOCAL_FWDCHECK_MISSING")) orelse "warn";
    const o: Options = .{
        .installpath = installpath,
        .target = target,
        .eessi_version = nonEmpty(env.get("EESSI_VERSION")) orelse "",
        .repo = nonEmpty(env.get("EB_LOCAL_FWDCHECK_REPO")) orelse "",
        .trees = nonEmpty(env.get("EB_LOCAL_FWDCHECK_TREES")) orelse "",
        .names = fwd_names,
        .missing = if (std.mem.eql(u8, missing_str, "fail")) .fail else .warn,
    };
    const entries = parse(a, plan_text) catch {
        cli.err("eb-local: __plan-check: out of memory\n", .{});
        return 1;
    };
    const verdict = decide(a, o, entries, real_probe) catch {
        cli.err("eb-local: __plan-check: out of memory\n", .{});
        return 1;
    };
    if (verdict.linked.len > 0) {
        cli.err("eb-local: {s} is a symbolic link, and this run would install into it. EasyBuild cleans an install directory through the path, which empties the tree behind the link. A forwarded name is rebuilt with the staged-rebuild tool; nothing was built.\n", .{verdict.linked});
        return 2;
    }
    if (verdict.text.len > 0) cli.put(2, verdict.text);
    return if (verdict.refuse) 2 else 0;
}

/// `__plan-check`. The first form reads `eb -D` output on standard input and
/// prints the refusal or the warning on standard error: status 0 lets the run
/// go on, 2 refuses it, 1 is a failure of the check. The second form prints
/// the value EASYBUILD_RPATH_FILTER takes, from the environment given, with
/// the expressions of its argument added, and reads no input. The third form
/// (`--guard`) runs the entire forwarder/symlink guard natively in Zig.
pub fn run(a: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    var o: Options = .{ .installpath = "" };
    var filter_add: ?[]const u8 = null;
    var guard_mode = false;
    var guard_args: []const []const u8 = &.{};
    var have_installpath = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--guard")) {
            guard_mode = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            guard_args = args[i + 1 ..];
            break;
        }
        if (i + 1 >= args.len) {
            cli.err("eb-local: __plan-check: {s} needs a value\n{s}", .{ arg, usage });
            return 1;
        }
        const value = args[i + 1];
        i += 1;
        if (std.mem.eql(u8, arg, "--installpath")) {
            o.installpath = value;
            have_installpath = true;
        } else if (std.mem.eql(u8, arg, "--target")) {
            o.target = value;
        } else if (std.mem.eql(u8, arg, "--eessi-version")) {
            o.eessi_version = value;
        } else if (std.mem.eql(u8, arg, "--repo")) {
            o.repo = value;
        } else if (std.mem.eql(u8, arg, "--trees")) {
            o.trees = value;
        } else if (std.mem.eql(u8, arg, "--names")) {
            o.names = value;
        } else if (std.mem.eql(u8, arg, "--missing")) {
            o.missing = if (std.mem.eql(u8, value, "fail")) .fail else .warn;
        } else if (std.mem.eql(u8, arg, "--filter-add")) {
            filter_add = value;
        } else {
            cli.err("eb-local: __plan-check: unknown option {s}\n{s}", .{ arg, usage });
            return 1;
        }
    }
    if (guard_mode) {
        if (!have_installpath) {
            cli.err("eb-local: __plan-check --guard needs --installpath\n{s}", .{usage});
            return 1;
        }
        return runGuard(a, env, o.installpath, guard_args);
    }
    if (filter_add) |add| {
        const value = providers.rpathFilterValue(a, env.get("EASYBUILD_RPATH_FILTER"), add);
        cli.put(1, value);
        return 0;
    }
    if (!have_installpath) {
        cli.err("eb-local: __plan-check needs --installpath\n{s}", .{usage});
        return 1;
    }
    const text = fsx.readAll(a, 0, 256 << 20) catch |e| {
        cli.err("eb-local: __plan-check cannot read the plan ({s})\n", .{@errorName(e)});
        return 1;
    };
    const entries = parse(a, text) catch {
        cli.err("eb-local: __plan-check: out of memory\n", .{});
        return 1;
    };
    const verdict = decide(a, o, entries, real_probe) catch {
        cli.err("eb-local: __plan-check: out of memory\n", .{});
        return 1;
    };
    if (verdict.linked.len > 0) {
        cli.put(1, std.fmt.allocPrint(a, "{s}\n", .{verdict.linked}) catch "");
        return linked_status;
    }
    if (verdict.text.len > 0) cli.put(2, verdict.text);
    return if (verdict.refuse) 2 else 0;
}

// ---- tests ----------------------------------------------------------------

const testing = std.testing;

test "the four markers and the module name" {
    const blank = parseLine(" * [ ] /ec/zlib-1.3.1.eb (module: zlib/1.3.1)").?;
    try testing.expectEqual(Mark.install, blank.mark);
    try testing.expectEqualStrings("zlib/1.3.1", blank.module);
    try testing.expectEqual(Mark.present, parseLine(" * [x] /ec/a.eb (module: a/1)").?.mark);
    try testing.expectEqual(Mark.rebuild, parseLine(" * [R] /ec/a.eb (module: a/1)").?.mark);
    try testing.expectEqual(Mark.force, parseLine(" * [F] /ec/a.eb (module: a/1)").?.mark);
    try testing.expectEqual(Mark.other, parseLine(" * [?] /ec/a.eb (module: a/1)").?.mark);
    try testing.expect(Mark.install.writes() and Mark.rebuild.writes() and Mark.force.writes() and Mark.other.writes());
    try testing.expect(!Mark.present.writes());
}

test "the easyconfig of a plan line" {
    const e = parseLine(" * [ ] /ec/some dir/zlib-1.3.1.eb (module: zlib/1.3.1)").?;
    try testing.expectEqualStrings("/ec/some dir/zlib-1.3.1.eb", e.spec);
}

test "lines that are not plan lines" {
    try testing.expect(parseLine("") == null);
    try testing.expect(parseLine("== Temporary log file in case of crash /tmp/x") == null);
    try testing.expect(parseLine("Dry run: printing build status of easyconfigs and dependencies") == null);
    try testing.expect(parseLine("CFGS=/ec") == null);
    try testing.expect(parseLine(" * [x] /ec/a.eb") == null);
    try testing.expect(parseLine(" * [x] /ec/a.eb (module: a/1") == null);
    try testing.expect(parseLine(" * [x]/ec/a.eb (module: a/1)") == null);
    try testing.expect(parseLine("   * [x] /ec/a.eb (module: a/1)") == null);
    try testing.expect(parseLine(" * [xx] /ec/a.eb (module: a/1)") == null);
    try testing.expect(parseLine(" * [x] /ec/a.eb (module: )") == null);
    try testing.expect(parseLine(" * [x] /ec/a.eb (module:a/1)") == null);
}

test "the last module column that a parenthesis closes names the module" {
    const e = parseLine(" * [ ] /ec/(module: odd)/a.eb (module: a/1)").?;
    try testing.expectEqualStrings("a/1", e.module);
    const f = parseLine(" * [ ] /ec/a.eb (module: a/2) trailing (module: broken").?;
    try testing.expectEqualStrings("a/2", f.module);
}

test "a hierarchical module column names the short name last" {
    try testing.expectEqualStrings("zlib/1.3.1", parseLine(" * [x] /ec/z.eb (module: Core | zlib/1.3.1)").?.module);
    try testing.expectEqualStrings("zlib/1.3.1", parseLine(" * [R] /ec/z.eb (module: Compiler/GCCcore/12.3.0 | zlib/1.3.1)").?.module);
    try testing.expectEqualStrings("zlib/1.3.1", parseLine(" * [ ] /ec/z.eb (module: Compiler/intel | zlib/1.3.1)").?.module);
    try testing.expectEqualStrings("zlib/1.3.1", moduleName(" zlib/1.3.1 "));
    try testing.expectEqualStrings("", moduleName("  "));
}

test "a plan with CRLF line ends and an empty plan" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const crlf = try parse(arena.allocator(), "Dry run: x\r\n * [x] /ec/a.eb (module: a/1)\r\n * [R] /ec/b.eb (module: b/2)\r\n");
    try testing.expectEqual(@as(usize, 2), crlf.len);
    try testing.expectEqualStrings("a/1", crlf[0].module);
    try testing.expectEqualStrings("b/2", crlf[1].module);
    try testing.expectEqual(Mark.rebuild, crlf[1].mark);
    try testing.expectEqual(@as(usize, 0), (try parse(arena.allocator(), "")).len);
    try testing.expectEqual(@as(usize, 0), (try parse(arena.allocator(), "\n\n")).len);
}

test "a plan of 5000 lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..5000) |n| try text.print(a, " * [{c}] /ec/pkg{d}-1.0.eb (module: pkg{d}/1.0)\n", .{ @as(u8, if (n % 2 == 0) 'x' else ' '), n, n });
    const entries = try parse(a, text.items);
    try testing.expectEqual(@as(usize, 5000), entries.len);
    try testing.expectEqualStrings("pkg4999/1.0", entries[4999].module);
    try testing.expectEqual(Mark.install, entries[4999].mark);
    try testing.expectEqual(Mark.present, entries[4998].mark);
}

/// A file system of listed paths for the decisions.
const Fake = struct {
    links: []const []const u8 = &.{},
    dirs: []const []const u8 = &.{},

    fn has(list: []const []const u8, path: []const u8) bool {
        for (list) |p| if (std.mem.eql(u8, p, path)) return true;
        return false;
    }
    fn isLink(ctx: *const anyopaque, path: []const u8) bool {
        const self: *const Fake = @ptrCast(@alignCast(ctx));
        return has(self.links, path);
    }
    fn isDir(ctx: *const anyopaque, path: []const u8) bool {
        const self: *const Fake = @ptrCast(@alignCast(ctx));
        return has(self.dirs, path);
    }
    fn probe(self: *const Fake) Probe {
        return .{ .ctx = self, .is_link = isLink, .is_dir = isDir };
    }
};

test "a plan that installs into a linked directory refuses; x leaves it alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fake: Fake = .{ .links = &.{"/p/software/zlib/1.3.1"} };
    const o: Options = .{ .installpath = "/p" };
    for ([_][]const u8{ " ", "R", "F" }) |mark| {
        const line = try std.fmt.allocPrint(a, " * [{s}] /ec/z.eb (module: zlib/1.3.1)\n", .{mark});
        const v = try decide(a, o, try parse(a, line), fake.probe());
        try testing.expect(v.refuse);
        try testing.expectEqualStrings("eb-local: /p/software/zlib/1.3.1 is a symbolic link, and this run would install into it. EasyBuild cleans an install directory through the path, which empties the tree behind the link. A forwarded name is rebuilt with the staged-rebuild tool; nothing was built.\n", v.text);
        try testing.expectEqualStrings("/p/software/zlib/1.3.1", v.linked);
    }
    const kept = try decide(a, o, try parse(a, " * [x] /ec/z.eb (module: zlib/1.3.1)\n"), fake.probe());
    try testing.expect(!kept.refuse);
    try testing.expectEqualStrings("", kept.text);
}

test "a hierarchical column reaches the linked directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fake: Fake = .{ .links = &.{"/p/software/zlib/1.3.1"} };
    const v = try decide(a, .{ .installpath = "/p" }, try parse(a, " * [ ] /ec/z.eb (module: Core | zlib/1.3.1)\n"), fake.probe());
    try testing.expect(v.refuse);
}

test "a link at the NAME level refuses, and names the link" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fake: Fake = .{ .links = &.{"/p/software/zlib"} };
    const o: Options = .{ .installpath = "/p" };
    for ([_][]const u8{ " ", "R", "F" }) |mark| {
        const line = try std.fmt.allocPrint(a, " * [{s}] /ec/z.eb (module: zlib/1.3.1)\n", .{mark});
        const v = try decide(a, o, try parse(a, line), fake.probe());
        try testing.expect(v.refuse);
        try testing.expectEqualStrings("/p/software/zlib", v.linked);
        try testing.expect(std.mem.startsWith(u8, v.text, "eb-local: /p/software/zlib is a symbolic link, and this run would install into it."));
    }
    // A name the run leaves alone, and another name, pass.
    try testing.expect(!(try decide(a, o, try parse(a, " * [x] /ec/z.eb (module: zlib/1.3.1)\n"), fake.probe())).refuse);
    try testing.expect(!(try decide(a, o, try parse(a, " * [ ] /ec/z.eb (module: zlibng/1.3.1)\n"), fake.probe())).refuse);
    try testing.expect((try linkedComponent(a, "/p", "zlibng/1.3.1", fake.probe())) == null);
    try testing.expect((try linkedComponent(a, "/p", "", fake.probe())) == null);
}

const base_zlib = "/repo/versions/2026.06/software/linux/x86_64/amd/zen4/software/zlib/1.3.1";

fn names_options(missing: Missing) Options {
    return .{
        .installpath = "/p/versions/2026.06/software/linux/x86_64/amd/zen4",
        .target = "x86_64/amd/zen4",
        .eessi_version = "2026.06",
        .repo = "/repo",
        .trees = "/q/software/linux/x86_64/amd/zen4:/r/software/linux/x86_64/intel/icelake",
        .names = "zlib GSL/2",
        .missing = missing,
    };
}

test "a listed module the base provides, with no forwarder, warns or fails" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fake: Fake = .{ .dirs = &.{base_zlib} };
    const plan = try parse(a, " * [x] /ec/z.eb (module: zlib/1.3.1)\n * [x] /ec/z2.eb (module: zlib/1.3.1)\n * [ ] /ec/n.eb (module: new/1)\n");
    const warned = try decide(a, names_options(.warn), plan, fake.probe());
    try testing.expect(!warned.refuse);
    try testing.expectEqualStrings(
        "eb-local: warning: this build depends on 1 module(s) the site forwards (forwarders.names) that have no forwarder for CPU target x86_64/amd/zen4:\n" ++
            "  zlib/1.3.1 (base copy " ++ base_zlib ++ "; forwarders.names entry zlib; no forwarder for it in this prefix or below it)\n" ++
            "A consumer built now records the base path and never follows a take over. Each name has to be adopted as a forwarder for x86_64/amd/zen4 first; the build proceeds.\n",
        warned.text,
    );
    const failed = try decide(a, names_options(.fail), plan, fake.probe());
    try testing.expect(failed.refuse);
    try testing.expectEqualStrings(
        "eb-local: this build depends on 1 module(s) the site forwards (forwarders.names) that have no forwarder for CPU target x86_64/amd/zen4:\n" ++
            "  zlib/1.3.1 (base copy " ++ base_zlib ++ "; forwarders.names entry zlib; no forwarder for it in this prefix or below it)\n" ++
            "A consumer built now would record the base path and never follow a take over. Each name has to be adopted as a forwarder for x86_64/amd/zen4 first; nothing was built.\n",
        failed.text,
    );
}

test "a forwarder or an install in the prefix or a tree below it covers the name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan = try parse(a, " * [x] /ec/z.eb (module: zlib/1.3.1)\n");
    const own: Fake = .{ .dirs = &.{base_zlib}, .links = &.{"/p/versions/2026.06/software/linux/x86_64/amd/zen4/software/zlib/1.3.1"} };
    try testing.expectEqualStrings("", (try decide(a, names_options(.fail), plan, own.probe())).text);
    const below: Fake = .{ .dirs = &.{ base_zlib, "/q/software/linux/x86_64/amd/zen4/software/zlib/1.3.1" } };
    try testing.expectEqualStrings("", (try decide(a, names_options(.fail), plan, below.probe())).text);
    // A tree of another CPU target does not count.
    const other: Fake = .{ .dirs = &.{ base_zlib, "/r/software/linux/x86_64/intel/icelake/software/zlib/1.3.1" } };
    try testing.expect((try decide(a, names_options(.fail), plan, other.probe())).refuse);
}

test "the names rule needs a base copy, an entry and an x marker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fake: Fake = .{ .dirs = &.{base_zlib} };
    // Not in the base for this target.
    try testing.expectEqualStrings("", (try decide(a, names_options(.fail), try parse(a, " * [x] /ec/g.eb (module: GSL/2.8)\n"), fake.probe())).text);
    // Not listed.
    const other_only: Fake = .{ .dirs = &.{"/repo/versions/2026.06/software/linux/x86_64/amd/zen4/software/other/1"} };
    try testing.expectEqualStrings("", (try decide(a, names_options(.fail), try parse(a, " * [x] /ec/o.eb (module: other/1)\n"), other_only.probe())).text);
    // Installed by this run.
    try testing.expectEqualStrings("", (try decide(a, names_options(.fail), try parse(a, " * [ ] /ec/z.eb (module: zlib/1.3.1)\n"), fake.probe())).text);
    // No names, no target or no version: the rule is off.
    var off = names_options(.fail);
    off.names = "";
    try testing.expectEqualStrings("", (try decide(a, off, try parse(a, " * [x] /ec/z.eb (module: zlib/1.3.1)\n"), fake.probe())).text);
    off = names_options(.fail);
    off.target = "";
    try testing.expectEqualStrings("", (try decide(a, off, try parse(a, " * [x] /ec/z.eb (module: zlib/1.3.1)\n"), fake.probe())).text);
}

test "an entry with a version part follows config.forwardMatches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gsl = "/repo/versions/2026.06/software/linux/x86_64/amd/zen4/software/GSL/2.8-GCC-15.2.0";
    const fake: Fake = .{ .dirs = &.{gsl} };
    const hit = try decide(a, names_options(.fail), try parse(a, " * [x] /ec/g.eb (module: GSL/2.8-GCC-15.2.0)\n"), fake.probe());
    try testing.expect(hit.refuse);
    var o = names_options(.fail);
    o.names = "GSL/2";
    const covered_v = try decide(a, o, try parse(a, " * [x] /ec/g.eb (module: GSL/2.8-GCC-15.2.0)\n"), fake.probe());
    try testing.expect(covered_v.refuse);
    try testing.expect(std.mem.indexOf(u8, covered_v.text, "entry GSL/2;") != null);
    o.names = "GSL/20";
    try testing.expect(!(try decide(a, o, try parse(a, " * [x] /ec/g.eb (module: GSL/2.8-GCC-15.2.0)\n"), fake.probe())).refuse);
}
