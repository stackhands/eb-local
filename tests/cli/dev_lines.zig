//! Command-line tests for the caller-shell lines that used to live in src shell files.
//! The lines are Zig constants now, and these tests read those constants from the Zig sources.

const std = @import("std");
const build_options = @import("build_options");
const harness = @import("harness.zig");

const Fixture = harness.Fixture;
const Run = harness.Run;
const io = std.testing.io;

fn readAt(a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8 << 20));
}

/// Decode the Zig multiline constant named name in source.
fn constantOf(a: std.mem.Allocator, source: []const u8, name: []const u8) ![]u8 {
    const head = try std.fmt.allocPrint(a, "const {s} =\n", .{name});
    const at = std.mem.indexOf(u8, source, head) orelse return error.MissingConstant;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, source[at + head.len ..], '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (std.mem.eql(u8, trimmed, ";")) break;
        if (!std.mem.startsWith(u8, trimmed, "\\\\")) return error.BadConstant;
        try out.appendSlice(a, trimmed[2..]);
        try out.append(a, '\n');
    }
    return out.items;
}

fn sourceOf(a: std.mem.Allocator, rel: []const u8) ![]u8 {
    const path = try std.fs.path.join(a, &.{ build_options.repo_root, rel });
    return readAt(a, path);
}

fn evalShell(a: std.mem.Allocator, shell: []const u8, script: []const u8, env: *std.process.Environ.Map, cwd: []const u8) !Run {
    const flags: []const []const u8 = if (std.mem.eql(u8, shell, "zsh")) &.{ shell, "-f", "-c", script } else &.{ shell, "--noprofile", "--norc", "-c", script };
    const ran = try std.process.run(a, io, .{
        .argv = flags,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stdout = ran.stdout, .stderr = ran.stderr };
}

fn haveShell(a: std.mem.Allocator, shell: []const u8) bool {
    const path = std.fmt.allocPrint(a, "/bin/{s}", .{shell}) catch return false;
    return harness.exists(path);
}

test "dev prints the shared cargo linker lines" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const extend_src = try sourceOf(fx.a, "src/extend.zig");
    const snippet = try constantOf(fx.a, extend_src, "cargo_linker");
    const run = try fx.runWrapper(&.{"dev"}, &.{.{ "SLURM_JOB_ID", "" }});
    try harness.expectExit(run, 0);
    const needle = "export \"CARGO_TARGET_${_triple_env}_LINKER=${CC:-gcc}\"";
    try harness.expectIn(run, run.stdout, needle);
    try harness.expectIn(run, run.stdout, "export LINKER=\"${CC:-gcc}\"");
    try harness.expectNotIn(run, run.stdout, "eval \"export CARGO_TARGET_${_triple_env}_LINKER=");
    try harness.expectIn(run, run.stdout, snippet);
    try std.testing.expectEqual(@as(usize, 1), harness.countOf(snippet, needle));
    try std.testing.expect(!harness.exists(try std.fs.path.join(fx.a, &.{ build_options.repo_root, "src", "cargo-linker.sh" })));
}

const module_fn =
    \\set -u
    \\module() {
    \\  if [ "$1" = load ]; then
    \\    export EESSI_VERSION=2026.06
    \\    export EESSI_SOFTWARE_SUBDIR=x86_64/amd/zen4
    \\    export EESSI_ACCELERATOR_TARGET=
    \\  fi
    \\  return 0
    \\}
    \\
;

fn shellTools(fx: *Fixture) ![]u8 {
    const tools = try harness.privateTools(fx.a, try fx.path(&.{"shell-tools"}), &.{ "bash", "env", "chmod", "awk", "tr", "readlink", "mkdir", "uname" });
    // `rpath-wrappers` exits 1 when PATH names no compiler or linker.
    const compilers = [_][]const u8{
        "gcc",    "g++",  "c++", "cc",  "gfortran", "clang",     "clang++", "flang",  "flang-new",
        "icx",    "icpx", "ifx", "nvc", "nvc++",    "nvfortran", "ld",      "ld.bfd", "ld.gold",
        "ld.lld",
    };
    for (compilers) |name| try harness.linkOptionalTool(fx.a, tools, name);
    try harness.linkOptionalTool(fx.a, tools, "zsh");
    return tools;
}

fn evaluate(fx: *Fixture, shell: []const u8, stdout: []const u8, presets: []const [2][]const u8, names: []const []const u8) !Run {
    var script: std.ArrayList(u8) = .empty;
    try script.appendSlice(fx.a, module_fn);
    try script.appendSlice(fx.a, stdout);
    for (names) |name| {
        try script.print(fx.a, "printf '{s}=%s\\n' \"${{{s}-}}\"\n", .{ name, name });
    }
    var env = std.process.Environ.Map.init(fx.a);
    try env.put("PATH", try shellTools(fx));
    try env.put("HOME", fx.root);
    for (presets) |pair| try env.put(pair[0], pair[1]);
    return evalShell(fx.a, shell, script.items, &env, fx.root);
}

fn devStdout(fx: *Fixture) ![]u8 {
    const run = try fx.runWrapper(&.{"dev"}, &.{.{ "SLURM_JOB_ID", "" }});
    try harness.expectExit(run, 0);
    return run.stdout;
}

fn shells() []const []const u8 {
    return &.{ "bash", "zsh" };
}

test "unset library directories follow the dev prefix" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const stdout = try devStdout(&fx);
    const root = try std.fmt.allocPrint(fx.a, "{s}/dev/2026.06/x86_64/amd/zen4", .{fx.prefix});
    const julia = try std.fmt.allocPrint(fx.a, "JULIA_DEPOT_PATH={s}/julia:\n", .{root});
    const r = try std.fmt.allocPrint(fx.a, "R_LIBS_USER={s}/R/%p-library/%v\n", .{root});
    for (shells()) |shell| {
        if (!haveShell(fx.a, shell)) continue;
        const got = try evaluate(&fx, shell, stdout, &.{}, &.{ "JULIA_DEPOT_PATH", "R_LIBS_USER" });
        try harness.expectExit(got, 0);
        try harness.expectIn(got, got.stdout, julia);
        try harness.expectIn(got, got.stdout, r);

        const kept = try evaluate(&fx, shell, stdout, &.{ .{ "JULIA_DEPOT_PATH", "/chosen/depot" }, .{ "R_LIBS_USER", "/chosen/library" } }, &.{ "JULIA_DEPOT_PATH", "R_LIBS_USER" });
        try harness.expectExit(kept, 0);
        try harness.expectIn(kept, kept.stdout, "JULIA_DEPOT_PATH=/chosen/depot\n");
        try harness.expectIn(kept, kept.stdout, "R_LIBS_USER=/chosen/library\n");

        const empty = try evaluate(&fx, shell, stdout, &.{ .{ "JULIA_DEPOT_PATH", "" }, .{ "R_LIBS_USER", "" } }, &.{ "JULIA_DEPOT_PATH", "R_LIBS_USER" });
        try harness.expectExit(empty, 0);
        try harness.expectIn(empty, empty.stdout, "JULIA_DEPOT_PATH=\n");
        try harness.expectIn(empty, empty.stdout, "R_LIBS_USER=\n");
        try harness.expectNotIn(empty, empty.stdout, "/julia:");
        try harness.expectNotIn(empty, empty.stdout, "%p-library");
    }
    const main_src = try sourceOf(fx.a, "src/main.zig");
    const snippet = try constantOf(fx.a, main_src, "dev_lang_dirs");
    try std.testing.expectEqual(@as(usize, 1), harness.countOf(stdout, snippet));
    try std.testing.expectEqual(@as(usize, 0), harness.countOf(main_src, "@embedFile(\"dev-lang-dirs.sh\")"));
    try std.testing.expect(!harness.exists(try std.fs.path.join(fx.a, &.{ build_options.repo_root, "src", "dev-lang-dirs.sh" })));
}

test "unset python user base follows the dev prefix" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const stdout = try devStdout(&fx);
    const root = try std.fmt.allocPrint(fx.a, "{s}/dev/2026.06/x86_64/amd/zen4", .{fx.prefix});
    const want = try std.fmt.allocPrint(fx.a, "PYTHONUSERBASE={s}/python\n", .{root});
    for (shells()) |shell| {
        if (!haveShell(fx.a, shell)) continue;
        const unset = try evaluate(&fx, shell, stdout, &.{}, &.{"PYTHONUSERBASE"});
        try harness.expectExit(unset, 0);
        try harness.expectIn(unset, unset.stdout, want);
        const kept = try evaluate(&fx, shell, stdout, &.{.{ "PYTHONUSERBASE", "/chosen/python" }}, &.{"PYTHONUSERBASE"});
        try harness.expectExit(kept, 0);
        try harness.expectIn(kept, kept.stdout, "PYTHONUSERBASE=/chosen/python\n");
        const empty = try evaluate(&fx, shell, stdout, &.{.{ "PYTHONUSERBASE", "" }}, &.{"PYTHONUSERBASE"});
        try harness.expectExit(empty, 0);
        try harness.expectIn(empty, empty.stdout, "PYTHONUSERBASE=\n");
    }
}

test "unset go paths follow the dev prefix" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const stdout = try devStdout(&fx);
    const root = try std.fmt.allocPrint(fx.a, "{s}/dev/2026.06/x86_64/amd/zen4/go", .{fx.prefix});
    const gopath = try std.fmt.allocPrint(fx.a, "GOPATH={s}\n", .{root});
    const cache = try std.fmt.allocPrint(fx.a, "GOMODCACHE={s}\n", .{try std.fmt.allocPrint(fx.a, "{s}/pkg/mod", .{root})});
    for (shells()) |shell| {
        if (!haveShell(fx.a, shell)) continue;
        const unset = try evaluate(&fx, shell, stdout, &.{}, &.{ "GOPATH", "GOMODCACHE" });
        try harness.expectExit(unset, 0);
        try harness.expectIn(unset, unset.stdout, gopath);
        try harness.expectIn(unset, unset.stdout, cache);
        const kept = try evaluate(&fx, shell, stdout, &.{ .{ "GOPATH", "/chosen/go" }, .{ "GOMODCACHE", "/chosen/cache" } }, &.{ "GOPATH", "GOMODCACHE" });
        try harness.expectExit(kept, 0);
        try harness.expectIn(kept, kept.stdout, "GOPATH=/chosen/go\n");
        try harness.expectIn(kept, kept.stdout, "GOMODCACHE=/chosen/cache\n");
        const empty = try evaluate(&fx, shell, stdout, &.{ .{ "GOPATH", "" }, .{ "GOMODCACHE", "" } }, &.{ "GOPATH", "GOMODCACHE" });
        try harness.expectExit(empty, 0);
        try harness.expectIn(empty, empty.stdout, "GOPATH=\n");
        try harness.expectIn(empty, empty.stdout, "GOMODCACHE=\n");
    }
}

const GoCase = struct {
    name: []const u8,
    presets: []const [2][]const u8,
    want: []const u8,
};

test "go paths stay consistent and refresh for a new prefix" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const main_src = try sourceOf(fx.a, "src/main.zig");
    const snippet = try constantOf(fx.a, main_src, "dev_lang_dirs");
    const prefix = "/one/dev";
    const cases = [_]GoCase{
        .{ .name = "single caller GOPATH", .presets = &.{.{ "GOPATH", "/a" }}, .want = "/a|/a/pkg/mod|set" },
        .{ .name = "multiple caller GOPATH entries", .presets = &.{.{ "GOPATH", "/a:/b" }}, .want = "/a:/b|/a/pkg/mod|set" },
        .{ .name = "unset GOPATH", .presets = &.{}, .want = "/one/dev/go|/one/dev/go/pkg/mod|set" },
        .{ .name = "derived from cache", .presets = &.{.{ "GOMODCACHE", "/chosen/go/pkg/mod" }}, .want = "/chosen/go|/chosen/go/pkg/mod|set" },
        .{ .name = "custom cache", .presets = &.{.{ "GOMODCACHE", "/custom/cache" }}, .want = "/one/dev/go|/custom/cache|set" },
        .{ .name = "empty cache", .presets = &.{.{ "GOMODCACHE", "" }}, .want = "/one/dev/go||set" },
        .{ .name = "empty GOPATH", .presets = &.{.{ "GOPATH", "" }}, .want = "||unset" },
        .{ .name = "bare cache path", .presets = &.{.{ "GOMODCACHE", "/pkg/mod" }}, .want = "/one/dev/go|/pkg/mod|set" },
        .{ .name = "both custom", .presets = &.{ .{ "GOPATH", "/chosen/go" }, .{ "GOMODCACHE", "/chosen/cache" } }, .want = "/chosen/go|/chosen/cache|set" },
        .{ .name = "refresh generated pair", .presets = &.{ .{ "EB_LOCAL_DEV_PREFIX", "/two/dev" }, .{ "EB_LOCAL_DEV_GO_PREFIX", prefix }, .{ "GOPATH", "/one/dev/go" }, .{ "GOMODCACHE", "/one/dev/go/pkg/mod" } }, .want = "/two/dev/go|/two/dev/go/pkg/mod|set" },
        .{ .name = "keep changed generated cache", .presets = &.{ .{ "EB_LOCAL_DEV_PREFIX", "/two/dev" }, .{ "EB_LOCAL_DEV_GO_PREFIX", prefix }, .{ "GOPATH", "/one/dev/go" }, .{ "GOMODCACHE", "/custom/cache" } }, .want = "/two/dev/go|/custom/cache|set" },
    };
    const tail =
        \\printf "%s|%s|" "${GOPATH-}" "${GOMODCACHE-}"
        \\if [ "${GOMODCACHE+x}" = x ]; then printf set; else printf unset; fi
        \\
    ;
    const script = try std.fmt.allocPrint(fx.a, "set -u\n{s}{s}", .{ snippet, tail });
    for (cases) |c| {
        for (shells()) |shell| {
            if (!haveShell(fx.a, shell)) continue;
            var env = std.process.Environ.Map.init(fx.a);
            try env.put("PATH", try shellTools(&fx));
            try env.put("HOME", fx.root);
            try env.put("EB_LOCAL_DEV_PREFIX", prefix);
            for (c.presets) |pair| try env.put(pair[0], pair[1]);
            const got = try evalShell(fx.a, shell, script, &env, fx.root);
            if (got.code != 0 or !std.mem.eql(u8, got.stdout, c.want)) {
                std.debug.print("case {s} in {s}\n", .{ c.name, shell });
                try harness.expectEqualBytes(got, got.stdout, c.want);
            }
        }
    }
}

test "locked dev prints the same library lines" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try std.Io.Dir.cwd().createDirPath(io, fx.prefix);
    const init_dir = try fx.path(&.{ "lmod", "init" });
    try std.Io.Dir.cwd().createDirPath(io, init_dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try fx.path(&.{ "lmod", "init", "bash" }), .data = "module() { return 0; }\n" });
    const lmod = try fx.path(&.{"lmod"});
    const resolved = [_][2][]const u8{
        .{ "SLURM_JOB_ID", "" },
        .{ "LMOD_PKG", lmod },
        .{ "LOADEDMODULES", "EESSI/2026.06" },
        .{ "EESSI_VERSION", "2026.06" },
        .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" },
        .{ "EESSI_ACCELERATOR_TARGET", "" },
    };
    const made = try fx.runWrapper(&.{ "dev", "--lock" }, &resolved);
    try harness.expectExit(made, 0);
    const locked = try fx.runWrapper(&.{ "dev", "--locked" }, &resolved);
    try harness.expectExit(locked, 0);
    const root = try std.fmt.allocPrint(fx.a, "{s}/dev/2026.06/x86_64/amd/zen4", .{fx.prefix});
    const julia = try std.fmt.allocPrint(fx.a, "JULIA_DEPOT_PATH={s}/julia:\n", .{root});
    const r = try std.fmt.allocPrint(fx.a, "R_LIBS_USER={s}/R/%p-library/%v\n", .{root});
    for (shells()) |shell| {
        if (!haveShell(fx.a, shell)) continue;
        const got = try evaluate(&fx, shell, locked.stdout, &.{ .{ "EESSI_SOFTWARE_SUBDIR", "x86_64/amd/zen4" }, .{ "EESSI_VERSION", "2026.06" } }, &.{ "JULIA_DEPOT_PATH", "R_LIBS_USER" });
        try harness.expectExit(got, 0);
        try harness.expectIn(got, got.stdout, julia);
        try harness.expectIn(got, got.stdout, r);
    }
}
