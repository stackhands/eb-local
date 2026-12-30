//! The Arm mask check of tools/mask/check_arm_mask.sh and the release preparation of tools/release-prepare.
//! `eb-local __site check-arm-mask` and `eb-local __site release-prepare` run this code.

const std = @import("std");
const common = @import("zig_common");
const fsx = common.fsx;
const launcher = @import("launcher.zig");
const site = @import("site.zig");
const fx = @import("site_fixtures.zig");
const testscratch = @import("testscratch.zig");
const sys = common.sys;
const Site = site.Site;
const Allocator = std.mem.Allocator;

fn f(a: Allocator, comptime fmt: []const u8, args: anytype) []u8 {
    return launcher.fmt(a, fmt, args);
}

fn blank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// The value of `key` in the `[target]` section of profiles.conf.
pub fn profile(text: []const u8, target: []const u8, key: []const u8) []const u8 {
    var in_sec = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == target.len + 2 and line[0] == '[' and line[line.len - 1] == ']' and std.mem.eql(u8, line[1 .. line.len - 1], target)) {
            in_sec = true;
            continue;
        }
        if (line.len > 0 and line[0] == '[') {
            in_sec = false;
            continue;
        }
        if (!in_sec) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        if (!std.mem.eql(u8, first, key)) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return line;
        var rest = line[eq + 1 ..];
        while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
        return rest;
    }
    return "";
}

/// Parse a C-style integer as bash arithmetic reads it.
pub fn parseWord(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    if (std.mem.startsWith(u8, text, "0x") or std.mem.startsWith(u8, text, "0X")) return std.fmt.parseInt(u64, text[2..], 16) catch null;
    if (text.len > 1 and text[0] == '0') return std.fmt.parseInt(u64, text[1..], 8) catch null;
    return std.fmt.parseInt(u64, text, 10) catch null;
}

/// The hwcap word the mask keeps: the host word and the profile's.
pub fn keptHwcap(host: u64, keep: u64) u64 {
    return host & keep;
}

fn hwcapOf(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "hwcap=0x")) continue;
        var i: usize = "hwcap=0x".len;
        while (i < line.len and std.ascii.isHex(line[i]) and !std.ascii.isUpper(line[i])) i += 1;
        if (i < line.len and line[i] == ' ') return line["hwcap=".len..i];
    }
    return "";
}

fn cpuPartOf(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "CPU part")) continue;
        var rest = line["CPU part".len..];
        while (rest.len > 0 and blank(rest[0])) rest = rest[1..];
        if (rest.len == 0 or rest[0] != ':') continue;
        rest = rest[1..];
        while (rest.len > 0 and blank(rest[0])) rest = rest[1..];
        return rest;
    }
    return "";
}

fn prefixed(text: []const u8, prefix: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) return line[prefix.len..];
    }
    return "";
}

fn beforePlus(text: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, text, '+') orelse text.len;
    return text[0..at];
}

fn gccQ(s: *Site, text: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        if (!std.mem.eql(u8, first, "-mcpu=")) continue;
        const second = words.next() orelse "";
        out.appendSlice(s.a, second) catch break;
        out.append(s.a, '\n') catch break;
    }
    return site.trimNl(out.items);
}

fn gccCc1(text: []const u8) []const u8 {
    const key = "-mcpu=";
    const at = std.mem.indexOf(u8, text, key) orelse return "";
    var i = at + key.len;
    while (i < text.len and text[i] != ' ' and text[i] != '"' and text[i] != '\'' and text[i] != '\n') i += 1;
    return text[at..i];
}

/// The readings taken inside the mask: CPU part, Features, hwcap and gcc's -mcpu.
pub fn armMaskInner(s: *Site) u8 {
    const work = if (s.args.len > 0) s.args[0] else ".";
    _ = s.run(&.{ "grep", "-m1", "CPU part", "/proc/cpuinfo" }, .inherit);
    _ = s.run(&.{ "grep", "-m1", "^Features", "/proc/cpuinfo" }, .inherit);
    _ = s.run(&.{f(s.a, "{s}/hwcap", .{work})}, .inherit);
    const q = s.run(&.{ "gcc", "-mcpu=native", "-Q", "--help=target", "-x", "c", "/dev/null", "-c", "-o", "/dev/null" }, .capture);
    var lines = std.mem.splitScalar(u8, q.stdout, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        if (!std.mem.eql(u8, first, "-mcpu=")) continue;
        s.say("gcc_q {s}\n", .{words.next() orelse ""});
    }
    const cc1 = s.run(&.{ "gcc", "-mcpu=native", "-###", "-c", f(s.a, "{s}/x.c", .{work}), "-o", "/dev/null" }, .capture_both);
    const both = f(s.a, "{s}{s}", .{ cc1.stdout, cc1.stderr });
    const got = gccCc1(both);
    if (got.len > 0) s.say("gcc_cc1 {s}\n", .{got});
    return 0;
}

/// Write the mask probe sources into WORK.
fn maskSources(s: *Site, work: []const u8) u8 {
    if (s.check(s.write(f(s.a, "{s}/hwcap.c", .{work}), fx.mask_hwcap)) != 0) return s.halted orelse 1;
    if (s.check(s.write(f(s.a, "{s}/x.c", .{work}), fx.mask_x)) != 0) return s.halted orelse 1;
    return 0;
}

/// Check the cpuid route's aarch64 mask on Arm silicon.
pub fn checkArmMask(s: *Site) u8 {
    s.errexit = true;
    if (s.args.len == 0 or s.args[0].len == 0) {
        s.warn("{s}: 1: usage: check_arm_mask.sh EB_LOCAL_BINARY [TARGET...]\n", .{s.label});
        return 1;
    }
    const eb = s.args[0];
    const machine = s.capture(&.{ "uname", "-m" });
    if (s.check(machine.code) != 0) return s.halted.?;
    if (!std.mem.eql(u8, machine.stdout, "aarch64")) {
        s.warn("check_arm_mask: this host is {s}, not aarch64\n", .{machine.stdout});
        return 2;
    }
    const profiles = f(s.a, "{s}/../../share/eb-local/mask/profiles.conf", .{s.here});
    const targets: []const []const u8 = if (s.args.len > 1) s.args[1..] else &.{ "aarch64/neoverse_n1", "aarch64/generic" };
    const work_r = s.capture(&.{ "mktemp", "-d" });
    if (s.check(work_r.code) != 0) return s.halted.?;
    const work = work_r.stdout;
    defer s.removeTree(work);
    if (maskSources(s, work) != 0) return s.halted.?;
    const hwcap = f(s.a, "{s}/hwcap", .{work});
    if (s.check(s.run(&.{ "cc", "-O1", "-o", hwcap, f(s.a, "{s}/hwcap.c", .{work}) }, .inherit).code) != 0) return s.halted.?;

    const part = s.capture(&.{ "grep", "-m1", "CPU part", "/proc/cpuinfo" });
    if (s.check(part.code) != 0) return s.halted.?;
    const feats = s.capture(&.{ "grep", "-m1", "^Features", "/proc/cpuinfo" });
    if (s.check(feats.code) != 0) return s.halted.?;
    s.say("host: {s}, {s}\n", .{ part.stdout, feats.stdout });
    const host_line = s.capture(&.{hwcap});
    if (s.check(host_line.code) != 0) return s.halted.?;
    s.say("host: {s}\n", .{host_line.stdout});
    const gcc_version = s.capture(&.{ "gcc", "-dumpfullversion" });
    if (s.check(gcc_version.code) != 0) return s.halted.?;
    const host_q = s.run(&.{ "gcc", "-mcpu=native", "-Q", "--help=target" }, .capture);
    if (s.check(host_q.code) != 0) return s.halted.?;
    s.say("host: gcc {s}, -mcpu={s}\n", .{ gcc_version.stdout, gccQ(s, host_q.stdout) });
    const host_hwcap = hwcapOf(host_line.stdout);

    var self_buf: [4096]u8 = undefined;
    const self = fsx.selfExe(&self_buf) orelse eb;
    const conf = s.read(profiles) orelse "";
    var fail: u8 = 0;
    for (targets) |t| {
        const cpu_part = profile(conf, t, "cpu_part");
        const gcc_cpu = profile(conf, t, "gcc_cpu");
        const keep = profile(conf, t, "hwcap");
        if (cpu_part.len == 0 or gcc_cpu.len == 0 or keep.len == 0) {
            s.warn("FAIL {s}: no profile in {s}\n", .{ t, profiles });
            fail = 1;
            continue;
        }
        s.say("=== {s}: CPU part {s}, -mcpu={s}, AT_HWCAP kept {s}\n", .{ t, cpu_part, gcc_cpu, keep });
        const out = s.capture(&.{ eb, "__mask-run", "--cpu-target", t, "--mask", "cpuid", "--", self, "__site", "arm-mask-inner", work });
        if (s.check(out.code) != 0) return s.halted.?;
        var lines = std.mem.splitScalar(u8, out.stdout, '\n');
        while (lines.next()) |l| s.say("  {s}\n", .{l});

        const got_part = cpuPartOf(out.stdout);
        const got_hwcap = hwcapOf(out.stdout);
        const got_q = prefixed(out.stdout, "gcc_q ");
        const got_cc1 = prefixed(out.stdout, "gcc_cc1 -mcpu=");
        if (!std.mem.eql(u8, got_part, cpu_part)) {
            s.warn("FAIL {s}: /proc/cpuinfo CPU part is '{s}', want {s}\n", .{ t, got_part, cpu_part });
            fail = 1;
        }
        const host_bits = parseWord(host_hwcap) orelse 0;
        const keep_bits = parseWord(keep) orelse 0;
        const want_hwcap = f(s.a, "0x{x}", .{keptHwcap(host_bits, keep_bits)});
        if (!std.mem.eql(u8, got_hwcap, want_hwcap)) {
            s.warn("FAIL {s}: masked AT_HWCAP is '{s}', want {s} (host {s} & {s})\n", .{ t, got_hwcap, want_hwcap, host_hwcap, keep });
            fail = 1;
        }
        const got_bits = parseWord(got_hwcap) orelse 0;
        if ((got_bits & ~keep_bits) != 0) {
            s.warn("FAIL {s}: masked AT_HWCAP {s} carries bits outside {s}\n", .{ t, got_hwcap, keep });
            fail = 1;
        }
        if (!std.mem.eql(u8, beforePlus(got_q), gcc_cpu)) {
            s.warn("FAIL {s}: gcc -mcpu=native -Q reports '{s}', want {s}\n", .{ t, got_q, gcc_cpu });
            fail = 1;
        }
        if (!std.mem.eql(u8, beforePlus(got_cc1), gcc_cpu)) {
            s.warn("FAIL {s}: compiling with gcc -mcpu=native passes -mcpu={s}, want {s}\n", .{ t, got_cc1, gcc_cpu });
            fail = 1;
        }
        if (fail == 0) s.say("ok   {s}\n", .{t});
    }
    return fail;
}

/// Whether `v` is X.Y.Z with decimal digits.
pub fn versionShape(v: []const u8) bool {
    var parts: u8 = 0;
    var digits: usize = 0;
    for (v) |c| {
        if (c == '.') {
            if (digits == 0) return false;
            parts += 1;
            digits = 0;
            continue;
        }
        if (c < '0' or c > '9') return false;
        digits += 1;
    }
    return parts == 2 and digits > 0;
}

/// The version build.zig.zon names.
pub fn zonVersion(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var i: usize = 0;
        while (i < line.len and line[i] == ' ') i += 1;
        if (!std.mem.startsWith(u8, line[i..], ".version = \"")) continue;
        const start = i + ".version = \"".len;
        var end = start;
        while (end < line.len and ((line[end] >= '0' and line[end] <= '9') or line[end] == '.')) end += 1;
        if (end + 2 == line.len and line[end] == '"' and line[end + 1] == ',') return line[start..end];
    }
    return "";
}

fn rewriteZon(a: Allocator, text: []const u8, old: []const u8, new: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(a, '\n') catch std.process.exit(1);
        first = false;
        var i: usize = 0;
        while (i < line.len and line[i] == ' ') i += 1;
        const head = f(a, ".version = \"{s}\",", .{old});
        if (std.mem.eql(u8, line[i..], head)) {
            out.appendSlice(a, line[0..i]) catch std.process.exit(1);
            out.appendSlice(a, f(a, ".version = \"{s}\",", .{new})) catch std.process.exit(1);
        } else out.appendSlice(a, line) catch std.process.exit(1);
    }
    return out.items;
}

fn rewriteMain(a: Allocator, text: []const u8, old: []const u8, new: []const u8) []u8 {
    const from = f(a, "pub const version = \"{s}\";", .{old});
    const to = f(a, "pub const version = \"{s}\";", .{new});
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(a, '\n') catch std.process.exit(1);
        first = false;
        out.appendSlice(a, if (std.mem.eql(u8, line, from)) to else line) catch std.process.exit(1);
    }
    return out.items;
}

fn replaceAll(a: Allocator, text: []const u8, from: []const u8, to: []const u8) []u8 {
    return std.mem.replaceOwned(u8, a, text, from, to) catch std.process.exit(1);
}

fn muslSuffix(rest: []const u8) bool {
    if (rest.len == 0 or rest[0] != '-') return false;
    var i: usize = 1;
    while (i < rest.len and ((rest[i] >= 'a' and rest[i] <= 'z') or (rest[i] >= '0' and rest[i] <= '9') or rest[i] == '_')) i += 1;
    if (i == 1) return false;
    const tail = rest[i..];
    return std.mem.startsWith(u8, tail, "-linux-musl: OK") or std.mem.startsWith(u8, tail, "-linux-musl: FAILED");
}

/// Rewrite the places in one line of a page where `old` is printed as the eb-local version.
pub fn rewritePageLine(a: Allocator, line: []const u8, old: []const u8, new: []const u8) []u8 {
    var cur: []u8 = a.dupe(u8, line) catch std.process.exit(1);
    if (std.mem.endsWith(u8, cur, old)) {
        const before = cur[0 .. cur.len - old.len];
        if (std.mem.endsWith(u8, before, "eb-local ")) {
            var j = before.len - "eb-local ".len;
            const spaces_end = j;
            while (j > 0 and before[j - 1] == ' ') j -= 1;
            if (j < spaces_end and j >= 2 and std.mem.eql(u8, before[j - 2 .. j], "ok")) {
                cur = f(a, "{s}{s}", .{ before, new });
            }
        }
    }
    const lead = f(a, "eb-local {s} (", .{old});
    if (std.mem.startsWith(u8, cur, lead)) cur = f(a, "eb-local {s} ({s}", .{ new, cur[lead.len..] });
    cur = replaceAll(a, cur, f(a, "v={s};", .{old}), f(a, "v={s};", .{new}));
    const dl = f(a, "eb-local-{s}", .{old});
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, cur, at, dl)) |hit| {
        out.appendSlice(a, cur[at..hit]) catch std.process.exit(1);
        if (muslSuffix(cur[hit + dl.len ..])) {
            out.appendSlice(a, f(a, "eb-local-{s}", .{new})) catch std.process.exit(1);
        } else out.appendSlice(a, dl) catch std.process.exit(1);
        at = hit + dl.len;
    }
    out.appendSlice(a, cur[at..]) catch std.process.exit(1);
    return out.items;
}

fn rewritePage(a: Allocator, text: []const u8, old: []const u8, new: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(a, '\n') catch std.process.exit(1);
        first = false;
        out.appendSlice(a, rewritePageLine(a, line, old, new)) catch std.process.exit(1);
    }
    return out.items;
}

fn editFile(s: *Site, path: []const u8, bytes: []const u8) u8 {
    return s.write(path, bytes);
}

/// Prepare the tree for the release `NEW_VERSION`.
pub fn releasePrepare(s: *Site) u8 {
    s.errexit = true;
    if (s.args.len == 0 or s.args[0].len == 0) {
        s.warn("{s}: 1: usage: tools/release-prepare NEW_VERSION\n", .{s.label});
        return 1;
    }
    const new = s.args[0];
    if (s.check(s.cd(f(s.a, "{s}/..", .{s.here}))) != 0) return s.halted.?;
    if (!versionShape(new)) {
        s.warn("release-prepare: '{s}' is not X.Y.Z\n", .{new});
        return 2;
    }
    const zon = s.read("build.zig.zon") orelse "";
    const old = zonVersion(zon);
    if (old.len == 0) {
        s.warn("release-prepare: build.zig.zon names no version\n", .{});
        return 2;
    }
    if (std.mem.eql(u8, old, new)) {
        s.warn("release-prepare: build.zig.zon already names {s}\n", .{new});
        return 2;
    }
    const main_zig = s.read("src/main.zig") orelse "";
    const want = f(s.a, "pub const version = \"{s}\";", .{old});
    var named = false;
    var lines = std.mem.splitScalar(u8, main_zig, '\n');
    while (lines.next()) |l| {
        if (std.mem.eql(u8, l, want)) named = true;
    }
    if (!named) {
        s.warn("release-prepare: src/main.zig does not name {s}\n", .{old});
        return 2;
    }
    const town = if (launcher.which(s.a, s.e, "towncrier") != null)
        s.run(&.{ "towncrier", "build", "--version", new, "--yes" }, .inherit)
    else
        s.run(&.{ "uvx", "towncrier", "build", "--version", new, "--yes" }, .inherit);
    if (s.check(town.code) != 0) return s.halted.?;
    if (s.check(editFile(s, "build.zig.zon", rewriteZon(s.a, s.read("build.zig.zon") orelse "", old, new))) != 0) return s.halted.?;
    if (s.check(editFile(s, "src/main.zig", rewriteMain(s.a, s.read("src/main.zig") orelse "", old, new))) != 0) return s.halted.?;
    const old_re = replaceAll(s.a, old, ".", "\\.");
    const pattern = f(s.a, "eb-local {s}( \\(|$)|v={s};|eb-local-{s}-", .{ old_re, old_re, old_re });
    const pages = s.run(&.{ "grep", "-rlE", pattern, "docs/orgmode", "tests/fixtures" }, .capture);
    var it = std.mem.splitScalar(u8, site.trimNl(pages.stdout), '\n');
    while (it.next()) |page| {
        if (page.len == 0) continue;
        const text = s.read(page) orelse continue;
        if (s.check(editFile(s, page, rewritePage(s.a, text, old, new))) != 0) return s.halted.?;
    }
    const overlay = s.read("tests/cli/overlay.zig") orelse "";
    const overlay_new = replaceAll(s.a, overlay, f(s.a, "\"eb-local {s} (", .{old}), f(s.a, "\"eb-local {s} (", .{new}));
    if (s.check(editFile(s, "tests/cli/overlay.zig", overlay_new)) != 0) return s.halted.?;
    s.say("release-prepare: {s} -> {s}\n", .{ old, new });
    const status = s.run(&.{ "git", "status", "--short" }, .capture);
    if (s.check(status.code) != 0) return s.halted.?;
    const codes = s.pipe(status.stdout, &.{ "awk", "{print $1}" }, .capture);
    const sorted = s.pipe(codes.stdout, &.{"sort"}, .capture);
    _ = s.pipe(sorted.stdout, &.{ "uniq", "-c" }, .inherit);
    return 0;
}

test "versionShape wants three decimal parts" {
    try std.testing.expect(versionShape("3.18.0"));
    try std.testing.expect(!versionShape("3.18"));
    try std.testing.expect(!versionShape("3..0"));
    try std.testing.expect(!versionShape("v3.18.0"));
}

test "rewritePageLine keeps a sentence about the old release" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("ok   eb-local 3.18.0", rewritePageLine(a, "ok   eb-local 3.17.4", "3.17.4", "3.18.0"));
    try std.testing.expectEqualStrings("eb-local 3.18.0 (abc)", rewritePageLine(a, "eb-local 3.17.4 (abc)", "3.17.4", "3.18.0"));
    try std.testing.expectEqualStrings("Release 3.17.4 is older", rewritePageLine(a, "Release 3.17.4 is older", "3.17.4", "3.18.0"));
    try std.testing.expectEqualStrings("eb-local-3.18.0-x86_64-linux-musl: OK", rewritePageLine(a, "eb-local-3.17.4-x86_64-linux-musl: OK", "3.17.4", "3.18.0"));
    try std.testing.expectEqualStrings("v=3.18.0;", rewritePageLine(a, "v=3.17.4;", "3.17.4", "3.18.0"));
}

test "profile reads one section" {
    const conf = "[a]\ncpu_part = 0xd0c\n[b]\ncpu_part = 0xd40\n";
    try std.testing.expectEqualStrings("0xd40", profile(conf, "b", "cpu_part"));
    try std.testing.expectEqualStrings("", profile(conf, "c", "cpu_part"));
}

test "keptHwcap drops bits outside the profile" {
    try std.testing.expectEqual(@as(u64, 0x5), keptHwcap(0xf, 0x5));
    try std.testing.expectEqual(@as(?u64, 255), parseWord("0xff"));
}

test "mask writers keep the develop here-document bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try testscratch.dir(a, "site-mask-fixtures");
    var s = try fx.testSite(a, dir);
    defer sys.close(s.out);
    defer s.removeTree(dir);
    s.errexit = true;
    try std.testing.expectEqual(@as(u8, 0), maskSources(&s, dir));
    try std.testing.expectEqualStrings(fx.developOf("mask_hwcap"), s.read(f(a, "{s}/hwcap.c", .{dir})) orelse return error.ReadFailed);
    try std.testing.expectEqualStrings(fx.developOf("mask_x"), s.read(f(a, "{s}/x.c", .{dir})) orelse return error.ReadFailed);
}
