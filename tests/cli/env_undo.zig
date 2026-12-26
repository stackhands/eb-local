//! Command-line tests for env --record, env --undo and the dev shell's language guards.

const std = @import("std");
const harness = @import("harness.zig");

const Fixture = harness.Fixture;
const Run = harness.Run;
const io = std.testing.io;

const module_fixture =
    \\module() {
    \\    if [ "$1" = load ]; then
    \\        export EESSI_VERSION=2026.06
    \\        export EESSI_SOFTWARE_SUBDIR=x86_64/amd/zen4
    \\        export UNDO_MARK=applied
    \\        return 0
    \\    fi
    \\    return 0
    \\}
    \\# LOADEDMODULES
    \\
;

fn arm(fx: *Fixture, extra: []const [2][]const u8) ![]const [2][]const u8 {
    const prelude = try fx.path(&.{"undo-module.sh"});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = prelude, .data = module_fixture });
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.append(fx.a, .{ "EB_LOCAL_TEST_PRELUDE", prelude });
    try pairs.append(fx.a, .{ "LMOD_CMD", "" });
    try pairs.append(fx.a, .{ "SLURM_JOB_ID", "" });
    try pairs.append(fx.a, .{ "HOME", fx.root });
    try pairs.append(fx.a, .{ "UNDO_MARK", "before" });
    try pairs.appendSlice(fx.a, extra);
    return pairs.items;
}

fn shellRun(fx: *Fixture, script: []const u8) !Run {
    var env = std.process.Environ.Map.init(fx.a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", fx.root);
    try env.put("UNDO_MARK", "before");
    const ran = try std.process.run(fx.a, io, .{
        .argv = &.{ "bash", "--noprofile", "--norc", "-c", script },
        .cwd = .{ .path = fx.root },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stdout = ran.stdout, .stderr = ran.stderr };
}

fn nibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        else => null,
    };
}

fn appliedText(fx: *Fixture, text: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, text, "u")) return null;
    if (text.len < 1 or text[0] != 's' or (text.len - 1) % 2 != 0) return error.TestUnexpectedResult;
    const body = text[1..];
    const out = try fx.a.alloc(u8, body.len / 2);
    var i: usize = 0;
    while (i < body.len) : (i += 2) {
        const high = nibble(body[i]) orelse return error.TestUnexpectedResult;
        const low = nibble(body[i + 1]) orelse return error.TestUnexpectedResult;
        out[i / 2] = high * 16 + low;
    }
    return out;
}

/// The undo process sees the values the env lines would have applied, so a
/// name still equal to its applied value is restored. `mark` replaces UNDO_MARK.
fn withApplied(fx: *Fixture, base: []const [2][]const u8, record: []const u8, mark: []const u8) ![]const [2][]const u8 {
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(fx.a, base);
    var lines = std.mem.splitScalar(u8, record, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        const first = std.mem.indexOfScalar(u8, line, ':') orelse return error.TestUnexpectedResult;
        const second = std.mem.indexOfScalarPos(u8, line, first + 1, ':') orelse return error.TestUnexpectedResult;
        const name = line[0..first];
        if (std.mem.eql(u8, name, "UNDO_MARK")) continue;
        if (try appliedText(fx, line[second + 1 ..])) |text| try pairs.append(fx.a, .{ name, text });
    }
    try pairs.append(fx.a, .{ "EB_LOCAL_UNDO", record });
    try pairs.append(fx.a, .{ "UNDO_MARK", mark });
    return pairs.items;
}

fn recordOf(fx: *Fixture, pairs: []const [2][]const u8) ![]const u8 {
    const run = try fx.runTool(&.{ "env", "--record", "--json" }, pairs);
    try harness.expectExit(run, 0);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, fx.a, run.stdout, .{});
    const set = parsed.object.get("set") orelse return error.TestUnexpectedResult;
    for (set.array.items) |item| {
        const name = item.object.get("name").?.string;
        if (std.mem.eql(u8, name, "EB_LOCAL_UNDO")) return item.object.get("value").?.string;
    }
    return error.TestUnexpectedResult;
}

test "plain env prints no undo record" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try arm(&fx, &.{});
    const plain = try fx.runTool(&.{"env"}, pairs);
    try harness.expectExit(plain, 0);
    try harness.expectNotIn(plain, plain.stdout, "EB_LOCAL_UNDO");
    try harness.expectNotIn(plain, plain.stderr, "EB_LOCAL_UNDO");
    const json = try fx.runTool(&.{ "env", "--json" }, pairs);
    try harness.expectExit(json, 0);
    try harness.expectNotIn(json, json.stdout, "EB_LOCAL_UNDO");

    const recorded = try fx.runTool(&.{ "env", "--record" }, pairs);
    try harness.expectExit(recorded, 0);
    try harness.expectIn(recorded, recorded.stdout, "    export EB_LOCAL_UNDO=");
    const at = std.mem.indexOf(u8, recorded.stdout, "    export EB_LOCAL_UNDO=") orelse return error.TestUnexpectedResult;
    const close = std.mem.indexOfPos(u8, recorded.stdout, at, "\n}\neb_local_apply\n") orelse return error.TestUnexpectedResult;
    const stripped = try std.mem.concat(fx.a, u8, &.{ recorded.stdout[0..at], recorded.stdout[close + 1 ..] });
    try harness.expectEqualBytes(recorded, stripped, plain.stdout);
}

test "env --undo restores the recorded values" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try arm(&fx, &.{});
    const recorded = try fx.runTool(&.{ "env", "--record" }, pairs);
    try harness.expectExit(recorded, 0);
    const record = try recordOf(&fx, pairs);
    try std.testing.expect(std.mem.startsWith(u8, record, "eb-local-undo-v1\n"));
    try std.testing.expect(std.mem.indexOf(u8, record, "\nUNDO_MARK:s6265666f7265:s6170706c696564") != null);

    const undo_pairs = try withApplied(&fx, pairs, record, "applied");
    const undo = try fx.runTool(&.{ "env", "--undo" }, undo_pairs);
    try harness.expectExit(undo, 0);
    try harness.expectIn(undo, undo.stdout, "export UNDO_MARK=before\n");
    try harness.expectIn(undo, undo.stdout, "unset EB_LOCAL_UNDO\n");

    const script = try std.mem.concat(fx.a, u8, &.{
        module_fixture,
        recorded.stdout,
        "\nprintf 'after=%s\\n' \"$UNDO_MARK\"\n",
        undo.stdout,
        "\nprintf 'undone=%s\\n' \"$UNDO_MARK\"\n",
        "printf 'record=%s\\n' \"${EB_LOCAL_UNDO-none}\"\n",
    });
    const ran = try shellRun(&fx, script);
    try harness.expectExit(ran, 0);
    try harness.expectIn(ran, ran.stdout, "after=applied\n");
    try harness.expectIn(ran, ran.stdout, "undone=before\n");
    try harness.expectIn(ran, ran.stdout, "record=none\n");
}

test "env --undo leaves a name changed afterwards and reports it" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try arm(&fx, &.{});
    const record = try recordOf(&fx, pairs);
    const undo_pairs = try withApplied(&fx, pairs, record, "mine");
    const undo = try fx.runTool(&.{ "env", "--undo" }, undo_pairs);
    try harness.expectExit(undo, 0);
    try harness.expectNotIn(undo, undo.stdout, "export UNDO_MARK=");
    try harness.expectNotIn(undo, undo.stdout, "unset UNDO_MARK");
    try harness.expectIn(undo, undo.stderr, "UNDO_MARK changed after env --record; left as it is");
    try harness.expectIn(undo, undo.stdout, "export EB_LOCAL_UNDO=");

    const json = try fx.runTool(&.{ "env", "--undo", "--json" }, undo_pairs);
    try harness.expectExit(json, 0);
    try harness.expectIn(json, json.stdout, "\"kind\":\"env-undo\"");
    try harness.expectIn(json, json.stdout, "\"skipped\":[\"UNDO_MARK\"]");
    try std.testing.expectEqual(@as(usize, 1), harness.countOf(json.stdout, "\n"));
}

test "env --record merges an earlier record" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try arm(&fx, &.{});
    const first = try recordOf(&fx, pairs);
    try std.testing.expect(std.mem.indexOf(u8, first, "\nUNDO_MARK:s6265666f7265:") != null);
    var again: std.ArrayList([2][]const u8) = .empty;
    try again.appendSlice(fx.a, try withApplied(&fx, pairs, first, "applied"));
    try again.append(fx.a, .{ "EESSI_VERSION", "mine" });
    const second = try recordOf(&fx, again.items);
    try std.testing.expect(std.mem.indexOf(u8, second, "\nUNDO_MARK:s6265666f7265:") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "\nEESSI_VERSION:s6d696e65:") != null);
}

test "env --undo needs a record and refuses --record and --strict" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const pairs = try arm(&fx, &.{});
    const missing = try fx.runTool(&.{ "env", "--undo" }, pairs);
    try std.testing.expect(missing.code != 0);
    try harness.expectIn(missing, missing.stderr, "there is no recorded env to undo");
    const both = try fx.runTool(&.{ "env", "--record", "--undo" }, pairs);
    try std.testing.expect(both.code != 0);
    try harness.expectIn(both, both.stderr, "env takes --record or --undo, not both");
    const strict = try fx.runTool(&.{ "env", "--undo", "--strict" }, pairs);
    try std.testing.expect(strict.code != 0);
    try harness.expectIn(strict, strict.stderr, "env --undo does not take --strict");
}

test "dev lines set the language guards" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const dev = try fx.runWrapper(&.{"dev"}, &.{.{ "SLURM_JOB_ID", "" }});
    try harness.expectExit(dev, 0);
    try harness.expectNotIn(dev, dev.stdout, "__dev-lang scrub");
    const script = try std.mem.concat(fx.a, u8, &.{
        module_fixture,
        "export EBROOTNODEJS=/stack/nodejs EBROOTGHC=/stack/ghc LIBRARY_PATH=/stack/lib C_INCLUDE_PATH=/stack/include\n",
        dev.stdout,
        "\nprintf 'py=%s\\n' \"$PYTHONNOUSERSITE\"\n",
        "printf 'uv=%s,%s\\n' \"$UV_PYTHON_PREFERENCE\" \"$UV_PYTHON_DOWNLOADS\"\n",
        "printf 'node=%s\\n' \"$npm_package_config_node_gyp_nodedir\"\n",
        "printf 'cabal=%s\\n' \"$CABAL_CONFIG\"\n",
        "cat \"$CABAL_CONFIG\"\n",
    });
    const ran = try shellRun(&fx, script);
    try harness.expectExit(ran, 0);
    try harness.expectIn(ran, ran.stdout, "py=1\n");
    try harness.expectIn(ran, ran.stdout, "uv=only-system,never\n");
    try harness.expectIn(ran, ran.stdout, "node=/stack/nodejs\n");
    const cabal = try std.fmt.allocPrint(fx.a, "cabal={s}/dev/2026.06/x86_64/amd/zen4/cabal/config\n", .{fx.prefix});
    try harness.expectIn(ran, ran.stdout, cabal);
    try harness.expectIn(ran, ran.stdout, "extra-lib-dirs: \"/stack/lib\"\n");
    try harness.expectIn(ran, ran.stdout, "extra-include-dirs: \"/stack/include\"\n");
    try harness.expectIn(ran, ran.stdout, "program-default-options\n  ghc-options: -pgmc gcc -pgml gcc\n");
}

test "dev lines scrub foreign prefixes when build.clear_foreign_prefixes is on" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const dev = try fx.runWrapper(&.{"dev"}, &.{ .{ "SLURM_JOB_ID", "" }, .{ "EB_LOCAL_BUILD_CLEAR_FOREIGN_PREFIXES", "true" } });
    try harness.expectExit(dev, 0);
    try harness.expectIn(dev, dev.stdout, "__dev-lang scrub");
    const inside = try std.fmt.allocPrint(fx.a, "{s}/libs", .{fx.prefix});
    const script = try std.mem.concat(fx.a, u8, &.{
        module_fixture,
        "export PYTHONPATH='/opt/host/py:",
        inside,
        "'\n",
        dev.stdout,
        "\nprintf 'pp=%s\\n' \"${PYTHONPATH-none}\"\n",
    });
    const ran = try shellRun(&fx, script);
    try harness.expectExit(ran, 0);
    const want = try std.fmt.allocPrint(fx.a, "pp={s}\n", .{inside});
    try harness.expectIn(ran, ran.stdout, want);
}

fn jsonSet(fx: *Fixture, run: Run, name: []const u8) !?[]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, fx.a, run.stdout, .{});
    const set = parsed.object.get("set") orelse return error.TestUnexpectedResult;
    for (set.array.items) |item| {
        const found = item.object.get("name") orelse continue;
        if (!std.mem.eql(u8, found.string, name)) continue;
        const value = item.object.get("value") orelse return error.TestUnexpectedResult;
        return value.string;
    }
    return null;
}

fn jsonDropped(fx: *Fixture, run: Run, name: []const u8) !bool {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, fx.a, run.stdout, .{});
    const unset = parsed.object.get("unset") orelse return error.TestUnexpectedResult;
    for (unset.array.items) |item| if (std.mem.eql(u8, item.string, name)) return true;
    return false;
}

test "dev shell and dev --json set node-gyp when the dev prefix is a path list" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const overrides = [_][2][]const u8{
        .{ "SLURM_JOB_ID", "" },
        .{ "EESSI_ACCELERATOR_TARGET", "gpu:x" },
        .{ "EBROOTNODEJS", "/stack/node js" },
        .{ "EBROOTGHC", "/stack/ghc" },
        .{ "LIBRARY_PATH", "/stack/lib" },
        .{ "C_INCLUDE_PATH", "/stack/include" },
    };
    const dev = try fx.runWrapper(&.{"dev"}, &overrides);
    try harness.expectExit(dev, 0);
    const script = try std.mem.concat(fx.a, u8, &.{
        module_fixture,
        "export EESSI_ACCELERATOR_TARGET='gpu:x'\n",
        "export EBROOTNODEJS='/stack/node js'\n",
        "export EBROOTGHC=/stack/ghc LIBRARY_PATH=/stack/lib C_INCLUDE_PATH=/stack/include\n",
        dev.stdout,
        "\nprintf 'py=%s\\n' \"$PYTHONNOUSERSITE\"\n",
        "printf 'node=%s\\n' \"$npm_package_config_node_gyp_nodedir\"\n",
        "printf 'julia=%s\\n' \"${JULIA_DEPOT_PATH-none}\"\n",
        "printf 'cabal=%s\\n' \"${CABAL_CONFIG-none}\"\n",
    });
    const ran = try shellRun(&fx, script);
    try harness.expectExit(ran, 0);
    try harness.expectIn(ran, ran.stdout, "py=1\n");
    try harness.expectIn(ran, ran.stdout, "node=/stack/node js\n");
    try harness.expectIn(ran, ran.stdout, "julia=none\n");
    try harness.expectIn(ran, ran.stdout, "cabal=none\n");

    const json = try fx.runWrapper(&.{ "dev", "--json" }, &overrides);
    try harness.expectExit(json, 0);
    try std.testing.expectEqualStrings("/stack/node js", (try jsonSet(&fx, json, "npm_package_config_node_gyp_nodedir")).?);
    try std.testing.expectEqualStrings("1", (try jsonSet(&fx, json, "PYTHONNOUSERSITE")).?);
    try std.testing.expect((try jsonSet(&fx, json, "JULIA_DEPOT_PATH")) == null);
    try std.testing.expect((try jsonSet(&fx, json, "CABAL_CONFIG")) == null);
}

test "dev shell and dev --json scrub the same foreign names" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const inside = try std.fmt.allocPrint(fx.a, "{s}/libs", .{fx.prefix});
    const mixed = try std.fmt.allocPrint(fx.a, "/opt/host/py:{s}", .{inside});
    const off_env = [_][2][]const u8{
        .{ "SLURM_JOB_ID", "" },
        .{ "PYTHONPATH", mixed },
        .{ "CC", "/opt/host/cc" },
        .{ "R_LIBS_SITE", "/opt/host/r" },
    };
    const off = try fx.runWrapper(&.{"dev"}, &off_env);
    try harness.expectExit(off, 0);
    try harness.expectNotIn(off, off.stdout, "__dev-lang scrub");
    const off_json = try fx.runWrapper(&.{ "dev", "--json" }, &off_env);
    try harness.expectExit(off_json, 0);
    try std.testing.expect((try jsonSet(&fx, off_json, "PYTHONPATH")) == null);
    try std.testing.expect(!(try jsonDropped(&fx, off_json, "CC")));
    try std.testing.expect(!(try jsonDropped(&fx, off_json, "R_LIBS_SITE")));

    const on_env = [_][2][]const u8{
        .{ "SLURM_JOB_ID", "" },
        .{ "EB_LOCAL_BUILD_CLEAR_FOREIGN_PREFIXES", "true" },
        .{ "PYTHONPATH", mixed },
        .{ "CC", "/opt/host/cc" },
        .{ "R_LIBS_SITE", "/opt/host/r" },
    };
    const on = try fx.runWrapper(&.{"dev"}, &on_env);
    try harness.expectExit(on, 0);
    try harness.expectIn(on, on.stdout, "__dev-lang scrub");
    const script = try std.mem.concat(fx.a, u8, &.{
        module_fixture,
        "export PYTHONPATH='",
        mixed,
        "'\nexport CC=/opt/host/cc R_LIBS_SITE=/opt/host/r\n",
        on.stdout,
        "\nprintf 'pp=%s\\n' \"${PYTHONPATH-none}\"\n",
        "printf 'cc=%s\\n' \"${CC-none}\"\n",
        "printf 'r=%s\\n' \"${R_LIBS_SITE-none}\"\n",
    });
    const ran = try shellRun(&fx, script);
    try harness.expectExit(ran, 0);
    const want = try std.fmt.allocPrint(fx.a, "pp={s}\n", .{inside});
    try harness.expectIn(ran, ran.stdout, want);
    try harness.expectIn(ran, ran.stdout, "cc=none\n");
    try harness.expectIn(ran, ran.stdout, "r=none\n");

    const on_json = try fx.runWrapper(&.{ "dev", "--json" }, &on_env);
    try harness.expectExit(on_json, 0);
    try std.testing.expectEqualStrings(inside, (try jsonSet(&fx, on_json, "PYTHONPATH")).?);
    try std.testing.expect(try jsonDropped(&fx, on_json, "CC"));
    try std.testing.expect(try jsonDropped(&fx, on_json, "R_LIBS_SITE"));
}
