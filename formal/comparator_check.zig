//! Checks each Comparator challenge in `formal/ComparatorChallenges/`
//! against its solution module.
//! Comparator runs when it is installed. Otherwise the fallback exports
//! the challenge and the solution with `ExportStatement.lean` and compares
//! the exported statements and the axioms the solution uses.
//! Run from `formal/`.
const std = @import("std");
const Io = std.Io;

/// A challenge file is a `*.json` name in `ComparatorChallenges/`, which is `formal/ComparatorChallenges/` when the working directory is `formal/`.
fn challengeJson(name: []const u8) bool {
    return name.len > ".json".len and std.mem.endsWith(u8, name, ".json") and name[0] != '.';
}

const permitted = [_][]const u8{ "propext", "Quot.sound", "Classical.choice" };

const Config = struct {
    challenge_module: []const u8,
    solution_module: []const u8,
    theorem_names: []const []const u8,
    definition_names: []const []const u8 = &.{},
    permitted_axioms: []const []const u8,
    enable_nanoda: bool = false,
};

const Mode = enum { auto, comparator, fallback };

const Ctx = struct {
    gpa: std.mem.Allocator,
    io: Io,
    env: *std.process.Environ.Map,
};

fn run(ctx: Ctx, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(ctx.gpa, ctx.io, .{ .argv = argv, .environ_map = ctx.env });
}

fn runChecked(ctx: Ctx, argv: []const []const u8) ![]u8 {
    const res = try run(ctx, argv);
    if (!res.term.success()) {
        std.debug.print("comparator-check: {s} failed\n{s}{s}", .{ argv[0], res.stdout, res.stderr });
        return error.CommandFailed;
    }
    return res.stdout;
}

fn executable(ctx: Ctx, path: []const u8) bool {
    Io.Dir.cwd().access(ctx.io, path, .{ .execute = true }) catch return false;
    return true;
}

fn findProgram(ctx: Ctx, name: []const u8) !?[]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null) {
        return if (executable(ctx, name)) name else null;
    }
    const path = ctx.env.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fs.path.join(ctx.gpa, &.{ dir, name });
        if (executable(ctx, candidate)) return candidate;
    }
    return null;
}

fn readConfig(ctx: Ctx, path: []const u8) !Config {
    const bytes = try Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(64 * 1024));
    return std.json.parseFromSliceLeaky(Config, ctx.gpa, bytes, .{ .ignore_unknown_fields = true });
}

fn isPermitted(axiom: []const u8) bool {
    for (permitted) |p| if (std.mem.eql(u8, p, axiom)) return true;
    return false;
}

fn checkConfigAxioms(cfg: Config) !void {
    for (cfg.permitted_axioms) |a| {
        if (!isPermitted(a)) {
            std.debug.print("comparator-check: {s} permits {s}, which is outside propext, Quot.sound and Classical.choice\n", .{ cfg.challenge_module, a });
            return error.AxiomNotPermitted;
        }
    }
}

fn runComparator(ctx: Ctx, comparator: []const u8, path: []const u8) !void {
    const out = try runChecked(ctx, &.{ "lake", "env", comparator, path });
    std.debug.print("{s}", .{out});
    std.debug.print("comparator-check: Comparator accepted {s}\n", .{path});
}

fn exportModule(ctx: Ctx, module: []const u8, theorems: []const []const u8, out_path: []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.gpa);
    try argv.appendSlice(ctx.gpa, &.{ "lake", "env", "lean", "--run", "ExportStatement.lean", module });
    try argv.appendSlice(ctx.gpa, theorems);
    const text = try runChecked(ctx, argv.items);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out_path, .data = text });
    return text;
}

fn statementLines(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "axiom ")) continue;
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn checkSolutionAxioms(cfg: Config, text: []const u8) !void {
    var theorems: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "theorem ")) theorems += 1;
        if (!std.mem.startsWith(u8, line, "axiom ")) continue;
        const axiom = line["axiom ".len..];
        var allowed = false;
        for (cfg.permitted_axioms) |a| {
            if (std.mem.eql(u8, a, axiom)) allowed = true;
        }
        if (!allowed or !isPermitted(axiom)) {
            std.debug.print("comparator-check: {s} uses the axiom {s}\n", .{ cfg.solution_module, axiom });
            return error.AxiomNotPermitted;
        }
    }
    if (theorems != cfg.theorem_names.len) {
        std.debug.print("comparator-check: {s} exported {d} theorems, {d} were challenged\n", .{ cfg.solution_module, theorems, cfg.theorem_names.len });
        return error.MissingTheorem;
    }
}

fn runFallback(ctx: Ctx, cfg: Config, index: usize) !void {
    const dir = "../.zig-cache/comparator-fallback";
    try Io.Dir.cwd().createDirPath(ctx.io, dir);
    const challenge_out = try std.fmt.allocPrint(ctx.gpa, "{s}/{d}-challenge.txt", .{ dir, index });
    const solution_out = try std.fmt.allocPrint(ctx.gpa, "{s}/{d}-solution.txt", .{ dir, index });
    const challenge = try exportModule(ctx, cfg.challenge_module, cfg.theorem_names, challenge_out);
    const solution = try exportModule(ctx, cfg.solution_module, cfg.theorem_names, solution_out);
    const want = try statementLines(ctx.gpa, challenge);
    const got = try statementLines(ctx.gpa, solution);
    if (!std.mem.eql(u8, want, got)) {
        std.debug.print("comparator-check: {s} does not state the theorems of {s}\n", .{ cfg.solution_module, cfg.challenge_module });
        return error.StatementMismatch;
    }
    try checkSolutionAxioms(cfg, solution);
    std.debug.print("comparator-check: fallback accepted {s} against {s}\n", .{ cfg.solution_module, cfg.challenge_module });
}

/// Every `ComparatorChallenges/*.json`, sorted by file name.
/// The build sets the working directory to `formal/`, so the scan is `formal/ComparatorChallenges/*.json`.
fn discoverChallenges(ctx: Ctx) ![]const []const u8 {
    return discoverIn(ctx, "ComparatorChallenges");
}

/// Every challenge `*.json` directly in `dir_path`, sorted by file name.
/// An empty result is `error.MissingChallenge`.
fn discoverIn(ctx: Ctx, dir_path: []const u8) ![]const []const u8 {
    var dir = try Io.Dir.cwd().openDir(ctx.io, dir_path, .{ .iterate = true });
    defer dir.close(ctx.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |ent| {
        if (!challengeJson(ent.name)) continue;
        if (ent.kind == .directory) continue;
        try names.append(ctx.gpa, try ctx.gpa.dupe(u8, ent.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.less);
    var paths: std.ArrayList([]const u8) = .empty;
    for (names.items) |name| {
        try paths.append(ctx.gpa, try std.fs.path.join(ctx.gpa, &.{ dir_path, name }));
    }
    if (paths.items.len == 0) {
        std.debug.print("comparator-check: formal/ComparatorChallenges holds no JSON challenge\n", .{});
        return error.MissingChallenge;
    }
    return paths.items;
}

/// `comparator-check [auto|comparator|fallback]`.
pub fn main(init: std.process.Init) !void {
    const ctx: Ctx = .{ .gpa = init.arena.allocator(), .io = init.io, .env = init.environ_map };
    const args = try init.minimal.args.toSlice(ctx.gpa);
    var mode: Mode = .auto;
    if (args.len > 2) return error.Usage;
    if (args.len == 2) mode = std.meta.stringToEnum(Mode, args[1]) orelse return error.Usage;

    const named = ctx.env.get("COMPARATOR") orelse "comparator";
    const comparator = if (mode == .fallback) null else try findProgram(ctx, named);
    if (mode == .comparator and comparator == null) {
        std.debug.print("comparator-check: {s} is absent from PATH\n", .{named});
        return error.ComparatorMissing;
    }

    _ = try runChecked(ctx, &.{ "lake", "build", "EnvUndo", "DevLang", "LookupPath", "SessionEnv", "ComparatorChallenges" });
    const configs = try discoverChallenges(ctx);
    for (configs, 0..) |path, i| {
        const cfg = try readConfig(ctx, path);
        try checkConfigAxioms(cfg);
        _ = try runChecked(ctx, &.{ "lake", "build", cfg.challenge_module, cfg.solution_module });
        if (comparator) |c| {
            try runComparator(ctx, c, path);
        } else {
            try runFallback(ctx, cfg, i);
        }
    }
}

test "statement lines drop the axiom lines" {
    const gpa = std.testing.allocator;
    const got = try statementLines(gpa, "theorem t\ntype x\naxiom propext\nend\n");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("theorem t\ntype x\nend\n\n", got);
}

test "only propext, Quot.sound and Classical.choice are permitted" {
    try std.testing.expect(isPermitted("propext"));
    try std.testing.expect(isPermitted("Quot.sound"));
    try std.testing.expect(isPermitted("Classical.choice"));
    try std.testing.expect(!isPermitted("sorryAx"));
}

test "a challenge file is a JSON name in ComparatorChallenges" {
    try std.testing.expect(challengeJson("EnvUndo.json"));
    try std.testing.expect(!challengeJson("EnvUndo.lean"));
    try std.testing.expect(challengeJson("LookupPath.json"));
    try std.testing.expect(!challengeJson("LookupPath.lean"));
    try std.testing.expect(challengeJson("SessionEnv.json"));
    try std.testing.expect(!challengeJson("SessionEnv.lean"));
    try std.testing.expect(!challengeJson(".hidden.json"));
    try std.testing.expect(!challengeJson("json"));
}

test "challenge json files are discovered in name order and an empty set is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    const ctx: Ctx = .{ .gpa = a, .io = std.testing.io, .env = &env };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try std.testing.expectError(error.MissingChallenge, discoverIn(ctx, dir_path));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.json", .data = "{}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.json", .data = "{}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "skip.md", .data = "x\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".hidden.json", .data = "{}\n" });
    try tmp.dir.createDirPath(std.testing.io, "dir.json");
    const found = try discoverIn(ctx, dir_path);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expect(std.mem.endsWith(u8, found[0], "/a.json"));
    try std.testing.expect(std.mem.endsWith(u8, found[1], "/b.json"));
}
