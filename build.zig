const std = @import("std");

fn addEnvUndoLake(b: *std.Build, step: *std.Build.Step, pin: *std.Build.Step, file: []const u8) void {
    const run = b.addSystemCommand(&.{ "lake", "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.expectExitCode(0);
    run.step.dependOn(pin);
    step.dependOn(&run.step);
}

fn addEnvUndoBroken(b: *std.Build, step: *std.Build.Step, pin: *std.Build.Step, file: []const u8) void {
    const run = b.addSystemCommand(&.{ "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.expectExitCode(1);
    run.expectStdOutMatch("error");
    run.step.dependOn(pin);
    step.dependOn(&run.step);
}

fn addLakeLean(b: *std.Build, step: *std.Build.Step, dep: *std.Build.Step, file: []const u8) void {
    const run = b.addSystemCommand(&.{ "lake", "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(dep);
    run.expectExitCode(0);
    step.dependOn(&run.step);
}

fn addDirBufferLean(b: *std.Build, step: *std.Build.Step, pin: *std.Build.Step, file: []const u8, broken: bool) void {
    const run = b.addSystemCommand(&.{ "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(pin);
    if (broken) {
        run.expectExitCode(1);
        run.expectStdOutMatch("Tactic `decide` proved that the proposition");
    }
    step.dependOn(&run.step);
}

fn addDirBufferTlc(
    b: *std.Build,
    step: *std.Build.Step,
    jar: []const u8,
    config: []const u8,
    metadir: []const u8,
    exit_code: u8,
    violation: []const u8,
) void {
    const run = b.addSystemCommand(&.{
        "java",
        "-cp",
        jar,
        "tlc2.TLC",
        "-workers",
        "1",
        "-nowarning",
        "-noGenerateSpecTE",
        "-metadir",
        metadir,
        "-config",
        config,
        "formal/DirBuffer.tla",
    });
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    if (exit_code != 0) run.expectExitCode(exit_code);
    if (violation.len != 0) run.expectStdOutMatch(violation);
    step.dependOn(&run.step);
}

fn addTlc(
    b: *std.Build,
    step: *std.Build.Step,
    jar: []const u8,
    spec: []const u8,
    config: []const u8,
    metadir: []const u8,
    exit_code: u8,
    violation: []const u8,
) void {
    const run = b.addSystemCommand(&.{
        "java",
        "-cp",
        jar,
        "tlc2.TLC",
        "-workers",
        "1",
        "-nowarning",
        "-noGenerateSpecTE",
        "-metadir",
        metadir,
        "-config",
        config,
        spec,
    });
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    if (exit_code != 0) run.expectExitCode(exit_code);
    if (violation.len != 0) run.expectStdOutMatch(violation);
    step.dependOn(&run.step);
}

fn addAgedTlc(
    b: *std.Build,
    step: *std.Build.Step,
    jar: []const u8,
    config: []const u8,
    metadir: []const u8,
    exit_code: u8,
    violation: []const u8,
) void {
    const run = b.addSystemCommand(&.{
        "java",
        "-cp",
        jar,
        "tlc2.TLC",
        "-workers",
        "1",
        "-nowarning",
        "-noGenerateSpecTE",
        "-metadir",
        metadir,
        "-config",
        config,
        "formal/Aged.tla",
    });
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    if (exit_code != 0) run.expectExitCode(exit_code);
    if (violation.len != 0) run.expectStdOutMatch(violation);
    step.dependOn(&run.step);
}

/// The mask sources and data that cpumask.zig embeds, as imports of `mod`.
fn addMaskFiles(b: *std.Build, mod: *std.Build.Module) void {
    const files = [_][2][]const u8{
        .{ "mask_profiles", "share/eb-local/mask/profiles.conf" },
        .{ "mask_cpuidmask_c", "share/eb-local/mask/cpuidmask.c" },
        .{ "mask_armmask_c", "share/eb-local/mask/armmask.c" },
        .{ "mask_probe_c", "share/eb-local/mask/cpuid-probe.c" },
        .{ "mask_hooks_py", "share/eb-local/mask/eb_local_hooks.py" },
    };
    for (files) |f| mod.addAnonymousImport(f[0], .{ .root_source_file = b.path(f[1]) });
}

/// The loader hook as a shared object with no C library: `eb-local
/// forward-map --write` puts a copy beside the table it writes, so the binary
/// embeds it. It is built for Linux on the architecture of the binary.
fn forwardHook(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const hook_target = b.resolveTargetQuery(.{
        .cpu_arch = target.result.cpu.arch,
        .os_tag = .linux,
        .abi = .none,
        .cpu_model = .baseline,
    });
    const hook_mod = b.createModule(.{
        .root_source_file = b.path("src/forward_hook.zig"),
        .target = hook_target,
        .optimize = .small,
        .strip = true,
        .pic = true,
        .single_threaded = true,
        .stack_protector = false,
        .stack_check = false,
    });
    return b.addLibrary(.{ .name = "eb-local-forward", .linkage = .dynamic, .root_module = hook_mod });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .abi = .musl, .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const commit = b.option([]const u8, "commit", "Commit the binary is built from") orelse "unknown";
    // Debug info carries absolute build paths; a release binary leaves it
    // out so two builds of one commit are byte-identical.
    const strip = b.option(bool, "strip", "Leave out debug info (default: on for release builds)") orelse (optimize != .debug);

    // The test artifact may read its mount table from EB_LOCAL_TEST_MOUNTINFO;
    // a release build never can.
    const test_ops = b.option(bool, "test-ops", "Let tests supply the mount table (test artifacts only)") orelse false;
    if (test_ops and optimize != .debug) @panic("-Dtest-ops is for test builds only");

    const options = b.addOptions();
    options.addOption([]const u8, "commit", commit);
    options.addOption(bool, "test_ops", test_ops);

    const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = common.module("zig_common") },
            .{ .name = "build_options", .module = options.createModule() },
        },
    });
    addMaskFiles(b, mod);
    const hook = forwardHook(b, target);
    mod.addAnonymousImport("forward_hook_so", .{ .root_source_file = hook.getEmittedBin() });
    const exe = b.addExecutable(.{ .name = "eb-local", .root_module = mod, .linkage = .static });
    b.installArtifact(exe);
    // The readiness probe under its own name, built from the same Zig module.
    const readiness_mod = b.createModule(.{
        .root_source_file = b.path("src/readiness_main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const readiness_exe = b.addExecutable(.{ .name = "eb-local-readiness", .root_module = readiness_mod, .linkage = .static });
    b.installArtifact(readiness_exe);
    // The hook as a file too, for LD_AUDIT and --depaudit set by hand.
    b.installArtifact(hook);
    // The sources and profiles the binary embeds, for reading and for builds
    // that compile the preload library by hand.
    b.installDirectory(.{ .source_dir = b.path("share/eb-local/mask"), .install_dir = .prefix, .install_subdir = "share/eb-local/mask" });

    // The Zig autodoc site, into <prefix>/docs, which the documentation
    // serves at api/. A compile of its own: asking the installed binary for
    // docs would add -femit-docs to every build of it.
    const doc_exe = b.addExecutable(.{ .name = "eb-local", .root_module = mod });
    const docs = b.addInstallDirectory(.{
        .source_dir = doc_exe.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate the Zig autodoc site").dependOn(&docs.step);

    const formal = b.step("formal", "Check the Lean 4 proofs and the Temporal Logic of Actions models in formal/");
    // elan reads formal/lean-toolchain from the working directory.
    // One lean --version installs the pin before any proof run starts.
    const lean_pin = b.addSystemCommand(&.{ "lean", "--version" });
    lean_pin.setCwd(b.path("formal"));
    lean_pin.has_side_effects = true;
    lean_pin.expectExitCode(0);
    lean_pin.expectStdOutMatch("version 4.34.1,");
    formal.dependOn(&lean_pin.step);
    addDirBufferLean(b, formal, &lean_pin.step, "DirBuffer-borrowed.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "DirBuffer-fresh.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Aged-broken.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Aged-return.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Aged-borrowed.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Aged-replace.lean", true);
    const tla_jar = b.option([]const u8, "tla2tools", "Path to tla2tools.jar") orelse "tla2tools.jar";
    addDirBufferTlc(b, formal, tla_jar, "formal/DirBuffer.cfg", ".zig-cache/tlc-dirbuffer", 0, "");
    addDirBufferTlc(b, formal, tla_jar, "formal/DirBuffer-broken.cfg", ".zig-cache/tlc-dirbuffer-broken", 12, "Invariant RecordedNameStays is violated");
    addDirBufferTlc(b, formal, tla_jar, "formal/DirBuffer-broken-buffer.cfg", ".zig-cache/tlc-dirbuffer-buffer", 12, "Invariant OneBuffer is violated");
    addAgedTlc(b, formal, tla_jar, "formal/Aged.cfg", ".zig-cache/tlc-aged", 0, "");
    addAgedTlc(b, formal, tla_jar, "formal/Aged-broken.cfg", ".zig-cache/tlc-aged-broken", 12, "Invariant AgedRecordsChildren is violated");
    addAgedTlc(b, formal, tla_jar, "formal/Aged-broken-listed.cfg", ".zig-cache/tlc-aged-broken-listed", 12, "Invariant ListedStays is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "SettleGrace-broken.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SettleGrace-broken-until.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SettleGrace-broken-fits.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SettleReap-broken.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SettleReap-broken-first.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SettleReap-broken-live.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SettleReap-broken-none.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SettleReap-broken-foreign.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SettleReap-broken-ignores.lean", true);
    addTlc(b, formal, tla_jar, "formal/SettleGrace.tla", "formal/SettleGrace.cfg", ".zig-cache/tlc-settle", 0, "");
    addTlc(b, formal, tla_jar, "formal/SettleGrace.tla", "formal/SettleGrace-broken.cfg", ".zig-cache/tlc-settle-broken", 12, "Invariant GraceSurvivesClassify is violated");
    addTlc(b, formal, tla_jar, "formal/SettleReap.tla", "formal/SettleReap.cfg", ".zig-cache/tlc-reap", 0, "");
    addTlc(b, formal, tla_jar, "formal/SettleReap.tla", "formal/SettleReap-broken.cfg", ".zig-cache/tlc-reap-broken", 12, "Invariant ExitBetweenScansIsReaped is violated");
    addTlc(b, formal, tla_jar, "formal/SettleReap.tla", "formal/SettleReap-broken-foreign.cfg", ".zig-cache/tlc-reap-foreign", 12, "Invariant LiveParentStays is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-broken.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-limit.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-broken-chunk.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-broken-bytes.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-broken-model.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-broken-empty.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-broken-overlap.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-broken-triple.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-broken-exact.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ModuleHash-broken-every.lean", true);
    addTlc(b, formal, tla_jar, "formal/ModuleHash.tla", "formal/ModuleHash.cfg", ".zig-cache/tlc-modulehash", 0, "");
    addTlc(b, formal, tla_jar, "formal/ModuleHash.tla", "formal/ModuleHash-broken.cfg", ".zig-cache/tlc-modulehash-broken", 12, "Invariant NormalizedMatches is violated");
    addTlc(b, formal, tla_jar, "formal/ModuleHash.tla", "formal/ModuleHash-broken-limit.cfg", ".zig-cache/tlc-modulehash-limit", 12, "Invariant LimitHolds is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "ReparentReport-broken.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ReparentReport-broken-seen.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ReparentReport-broken-poll.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ReparentReport-broken-lost.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ReparentReport-broken-reports.lean", true);
    addTlc(b, formal, tla_jar, "formal/ReparentReport.tla", "formal/ReparentReport.cfg", ".zig-cache/tlc-reparent", 0, "");
    addTlc(b, formal, tla_jar, "formal/ReparentReport.tla", "formal/ReparentReport-broken.cfg", ".zig-cache/tlc-reparent-broken", 12, "Invariant WorkerReportsReparent is violated");
    addTlc(b, formal, tla_jar, "formal/ReparentReport.tla", "formal/ReparentReport-broken-report.cfg", ".zig-cache/tlc-reparent-report", 12, "Invariant WorkerReportsReparent is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "Launcher-broken-restore.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Launcher-broken-build.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Launcher-broken-dotdot.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Launcher-broken-extend.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Launcher-broken-slash.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Launcher-broken-status.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Launcher-broken-plan.lean", true);
    addTlc(b, formal, tla_jar, "formal/Launcher.tla", "formal/Launcher.cfg", ".zig-cache/tlc-launcher", 0, "");
    addTlc(b, formal, tla_jar, "formal/Launcher.tla", "formal/Launcher-broken-restore.cfg", ".zig-cache/tlc-launcher-restore", 12, "Invariant KeptRestored is violated");
    addTlc(b, formal, tla_jar, "formal/Launcher.tla", "formal/Launcher-broken-outside.cfg", ".zig-cache/tlc-launcher-outside", 12, "Invariant OutsideRefused is violated");
    addTlc(b, formal, tla_jar, "formal/Launcher.tla", "formal/Launcher-broken-slash.cfg", ".zig-cache/tlc-launcher-slash", 12, "Invariant SlashRootAccepted is violated");
    addTlc(b, formal, tla_jar, "formal/Launcher.tla", "formal/Launcher-broken-plan.cfg", ".zig-cache/tlc-launcher-plan", 12, "Invariant PlanUnseen is violated");
    addTlc(b, formal, tla_jar, "formal/Launcher.tla", "formal/Launcher-broken-status.cfg", ".zig-cache/tlc-launcher-status", 12, "Invariant FailedLoadStatus is violated");
    addTlc(b, formal, tla_jar, "formal/Launcher.tla", "formal/Launcher-broken-stderr.cfg", ".zig-cache/tlc-launcher-stderr", 12, "Invariant StderrReported is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "Launcher-broken-stderr.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-doctor.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-repo.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-version.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-dot.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-default.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-failure.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-named.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-skip.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-first.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodInits-broken-replay.lean", true);
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits.cfg", ".zig-cache/tlc-lmodinits", 0, "");
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits-broken-doctor.cfg", ".zig-cache/tlc-lmodinits-doctor", 12, "Invariant DoctorMatchesLocate is violated");
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits-broken-repo.cfg", ".zig-cache/tlc-lmodinits-repo", 12, "Invariant RejectedAbsent is violated");
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits-broken-version.cfg", ".zig-cache/tlc-lmodinits-version", 12, "Invariant RejectedAbsent is violated");
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits-broken-dot.cfg", ".zig-cache/tlc-lmodinits-dot", 12, "Invariant RejectedAbsent is violated");
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits-broken-default.cfg", ".zig-cache/tlc-lmodinits-default", 12, "Invariant UnsetDefault is violated");
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits-broken-failure.cfg", ".zig-cache/tlc-lmodinits-failure", 12, "Invariant FailureListsLocated is violated");
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits-broken-first.cfg", ".zig-cache/tlc-lmodinits-first", 12, "Invariant DoctorNamesFirst is violated");
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits-broken-replay.cfg", ".zig-cache/tlc-lmodinits-replay", 12, "Invariant ReplayListsRecorded is violated");
    addTlc(b, formal, tla_jar, "formal/LmodInits.tla", "formal/LmodInits-broken-runs.cfg", ".zig-cache/tlc-lmodinits-runs", 12, "Invariant DoctorPickRuns is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "VersionClass-broken-version.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VersionClass-broken-variant.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VersionClass-broken-nonascii.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VersionClass-broken-nonascii-variant.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VersionClass-broken-ascii.lean", true);
    addTlc(b, formal, tla_jar, "formal/VersionClass.tla", "formal/VersionClass.cfg", ".zig-cache/tlc-versionclass", 0, "");
    addTlc(b, formal, tla_jar, "formal/VersionClass.tla", "formal/VersionClass-broken-version.cfg", ".zig-cache/tlc-versionclass-version", 12, "Invariant VersionAgrees is violated");
    addTlc(b, formal, tla_jar, "formal/VersionClass.tla", "formal/VersionClass-broken-variant.cfg", ".zig-cache/tlc-versionclass-variant", 12, "Invariant VariantAgrees is violated");
    addTlc(b, formal, tla_jar, "formal/VersionClass.tla", "formal/VersionClass-broken-nonascii.cfg", ".zig-cache/tlc-versionclass-nonascii", 12, "Invariant NonAsciiRefused is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "FixtureDouble-broken-control.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "FixtureDouble-broken-shell.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "FixtureDouble-broken-cvmfs.lean", true);
    addTlc(b, formal, tla_jar, "formal/FixtureDouble.tla", "formal/FixtureDouble.cfg", ".zig-cache/tlc-fixture", 0, "");
    addTlc(b, formal, tla_jar, "formal/FixtureDouble.tla", "formal/FixtureDouble-broken-shell.cfg", ".zig-cache/tlc-fixture-shell", 12, "Invariant NoShell is violated");
    addTlc(b, formal, tla_jar, "formal/FixtureDouble.tla", "formal/FixtureDouble-broken-fixture.cfg", ".zig-cache/tlc-fixture-apply", 12, "Invariant ReachExec is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "ListSize-broken.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ListSize-broken-link.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ListSize-broken-inode.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ListSize-broken-device.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ListSize-broken-bind.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ListSize-broken-absent.lean", true);
    addTlc(b, formal, tla_jar, "formal/ListSize.tla", "formal/ListSize.cfg", ".zig-cache/tlc-list-size", 0, "");
    addTlc(b, formal, tla_jar, "formal/ListSize.tla", "formal/ListSize-broken.cfg", ".zig-cache/tlc-list-size-broken", 12, "Invariant WritesNothing is violated");
    addTlc(b, formal, tla_jar, "formal/ListSize.tla", "formal/ListSize-broken-total.cfg", ".zig-cache/tlc-list-size-broken-total", 12, "Invariant TotalIsSum is violated");
    addTlc(b, formal, tla_jar, "formal/ListSize.tla", "formal/ListSize-broken-link.cfg", ".zig-cache/tlc-list-size-broken-link", 12, "Invariant LinkSkipped is violated");
    addTlc(b, formal, tla_jar, "formal/ListSize.tla", "formal/ListSize-broken-inode.cfg", ".zig-cache/tlc-list-size-broken-inode", 12, "Invariant HardLinkOnce is violated");
    addTlc(b, formal, tla_jar, "formal/ListSize.tla", "formal/ListSize-broken-device.cfg", ".zig-cache/tlc-list-size-broken-device", 12, "Invariant MountSkipped is violated");
    addTlc(b, formal, tla_jar, "formal/ListSize.tla", "formal/ListSize-broken-bind.cfg", ".zig-cache/tlc-list-size-broken-bind", 12, "Invariant BindMountSkipped is violated");
    addTlc(b, formal, tla_jar, "formal/ListSize.tla", "formal/ListSize-broken-absent.cfg", ".zig-cache/tlc-list-size-broken-absent", 12, "Invariant AbsentExcluded is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "LmodProbe-broken-skip.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodProbe-broken-unreadable.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodProbe-broken-order.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LmodProbe-broken-shell.lean", true);
    addTlc(b, formal, tla_jar, "formal/LmodProbe.tla", "formal/LmodProbe.cfg", ".zig-cache/tlc-lmodprobe", 0, "");
    addTlc(b, formal, tla_jar, "formal/LmodProbe.tla", "formal/LmodProbe-broken-shell.cfg", ".zig-cache/tlc-lmodprobe-shell", 12, "Invariant NoShell is violated");
    addTlc(b, formal, tla_jar, "formal/LmodProbe.tla", "formal/LmodProbe-broken-order.cfg", ".zig-cache/tlc-lmodprobe-order", 12, "Invariant NamesFirstDefining is violated");
    addTlc(b, formal, tla_jar, "formal/LmodProbe.tla", "formal/LmodProbe-broken-unreadable.cfg", ".zig-cache/tlc-lmodprobe-unreadable", 12, "Invariant NamesFirstDefining is violated");
    addTlc(b, formal, tla_jar, "formal/LmodProbe.tla", "formal/LmodProbe-broken-defines.cfg", ".zig-cache/tlc-lmodprobe-defines", 12, "Invariant NamesFirstDefining is violated");
    addTlc(b, formal, tla_jar, "formal/LmodProbe.tla", "formal/LmodProbe-broken-type.cfg", ".zig-cache/tlc-lmodprobe-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "MirrorLoad-broken-shell.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MirrorLoad-broken-order.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MirrorLoad-broken-unset.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MirrorLoad-broken-error.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MirrorLoad-broken-nonzero.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MirrorLoad-broken-success.lean", true);
    addTlc(b, formal, tla_jar, "formal/MirrorLoad.tla", "formal/MirrorLoad.cfg", ".zig-cache/tlc-mirrorload", 0, "");
    addTlc(b, formal, tla_jar, "formal/MirrorLoad.tla", "formal/MirrorLoad-broken-shell.cfg", ".zig-cache/tlc-mirrorload-shell", 12, "Invariant NoShell is violated");
    addTlc(b, formal, tla_jar, "formal/MirrorLoad.tla", "formal/MirrorLoad-broken-apply.cfg", ".zig-cache/tlc-mirrorload-apply", 12, "Invariant ChangesApplied is violated");
    addTlc(b, formal, tla_jar, "formal/MirrorLoad.tla", "formal/MirrorLoad-broken-failure.cfg", ".zig-cache/tlc-mirrorload-failure", 12, "Invariant FailureReported is violated");
    addTlc(b, formal, tla_jar, "formal/MirrorLoad.tla", "formal/MirrorLoad-broken-success.cfg", ".zig-cache/tlc-mirrorload-success", 12, "Invariant SuccessReported is violated");
    addTlc(b, formal, tla_jar, "formal/MirrorLoad.tla", "formal/MirrorLoad-broken-type.cfg", ".zig-cache/tlc-mirrorload-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "EnvApply-broken-pure.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "EnvApply-broken-guard.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "EnvApply-broken-shell.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "EnvApply-broken-assign.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "EnvApply-broken-restore.lean", true);
    addTlc(b, formal, tla_jar, "formal/EnvApply.tla", "formal/EnvApply.cfg", ".zig-cache/tlc-envapply", 0, "");
    addTlc(b, formal, tla_jar, "formal/EnvApply.tla", "formal/EnvApply-broken-pure.cfg", ".zig-cache/tlc-envapply-pure", 12, "Invariant PureClearsLoader is violated");
    addTlc(b, formal, tla_jar, "formal/EnvApply.tla", "formal/EnvApply-broken-guard.cfg", ".zig-cache/tlc-envapply-guard", 12, "Invariant GuardFailureSkipsExtend is violated");
    addTlc(b, formal, tla_jar, "formal/EnvApply.tla", "formal/EnvApply-broken-shell.cfg", ".zig-cache/tlc-envapply-shell", 12, "Invariant NoShell is violated");
    addTlc(b, formal, tla_jar, "formal/EnvApply.tla", "formal/EnvApply-broken-assign.cfg", ".zig-cache/tlc-envapply-assign", 12, "Invariant AssignmentStaysUnexported is violated");
    addTlc(b, formal, tla_jar, "formal/EnvApply.tla", "formal/EnvApply-broken-restore.cfg", ".zig-cache/tlc-envapply-restore", 12, "Invariant ProbeFailureRestores is violated");
    addTlc(b, formal, tla_jar, "formal/EnvApply.tla", "formal/EnvApply-broken-type.cfg", ".zig-cache/tlc-envapply-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "DevLock-broken-cache.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "DevLock-broken-cpu.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "DevLock-broken-version.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "DevLock-broken-probe.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "DevLock-broken-load.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "DevLock-broken-shell.lean", true);
    addTlc(b, formal, tla_jar, "formal/DevLock.tla", "formal/DevLock.cfg", ".zig-cache/tlc-devlock", 0, "");
    addTlc(b, formal, tla_jar, "formal/DevLock.tla", "formal/DevLock-broken-cache.cfg", ".zig-cache/tlc-devlock-cache", 12, "Invariant CacheRefusalSkipsAssign is violated");
    addTlc(b, formal, tla_jar, "formal/DevLock.tla", "formal/DevLock-broken-cpu.cfg", ".zig-cache/tlc-devlock-cpu", 12, "Invariant CpuMismatchSkipsLock is violated");
    addTlc(b, formal, tla_jar, "formal/DevLock.tla", "formal/DevLock-broken-version.cfg", ".zig-cache/tlc-devlock-version", 12, "Invariant VersionMismatchSkipsLock is violated");
    addTlc(b, formal, tla_jar, "formal/DevLock.tla", "formal/DevLock-broken-probe.cfg", ".zig-cache/tlc-devlock-probe", 12, "Invariant ProbeFailureRestores is violated");
    addTlc(b, formal, tla_jar, "formal/DevLock.tla", "formal/DevLock-broken-load.cfg", ".zig-cache/tlc-devlock-load", 12, "Invariant MatchLoadsLock is violated");
    addTlc(b, formal, tla_jar, "formal/DevLock.tla", "formal/DevLock-broken-shell.cfg", ".zig-cache/tlc-devlock-shell", 12, "Invariant NoShell is violated");
    addTlc(b, formal, tla_jar, "formal/DevLock.tla", "formal/DevLock-broken-type.cfg", ".zig-cache/tlc-devlock-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "StaticProbe-broken.lean", true);
    addTlc(b, formal, tla_jar, "formal/StaticProbe.tla", "formal/StaticProbe.cfg", ".zig-cache/tlc-staticprobe", 0, "");
    addTlc(b, formal, tla_jar, "formal/StaticProbe.tla", "formal/StaticProbe-broken.cfg", ".zig-cache/tlc-staticprobe-broken", 12, "Invariant RelativeCompilerRuns is violated");
    addTlc(b, formal, tla_jar, "formal/StaticProbe.tla", "formal/StaticProbe-broken-type.cfg", ".zig-cache/tlc-staticprobe-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-shell.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-refusal.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-argv.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-arch.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-verified.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-env.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-root.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-gcc.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-host.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-skip.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-require.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-view.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "VmGuest-broken-pwd.lean", true);
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest.cfg", ".zig-cache/tlc-vmguest", 0, "");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-shell.cfg", ".zig-cache/tlc-vmguest-shell", 12, "Invariant NoShell is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-refusal.cfg", ".zig-cache/tlc-vmguest-refusal", 12, "Invariant RefusalSkipsCommand is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-argv.cfg", ".zig-cache/tlc-vmguest-argv", 12, "Invariant UserCommandKeepsArgv is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-arch.cfg", ".zig-cache/tlc-vmguest-arch", 12, "Invariant ArchdetectStaysExternal is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-verified.cfg", ".zig-cache/tlc-vmguest-verified", 12, "Invariant VerifiedCommandRuns is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-env.cfg", ".zig-cache/tlc-vmguest-env", 12, "Invariant CommandKeepsForwardedEnv is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-root.cfg", ".zig-cache/tlc-vmguest-root", 12, "Invariant GuestRootShowsCvmfs is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-gcc.cfg", ".zig-cache/tlc-vmguest-gcc", 12, "Invariant CommandKeepsForwardedGcc is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-host.cfg", ".zig-cache/tlc-vmguest-host", 12, "Invariant GuestRootLeavesHost is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-skip.cfg", ".zig-cache/tlc-vmguest-skip", 12, "Invariant RefusedNamespaceSkips is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-require.cfg", ".zig-cache/tlc-vmguest-require", 12, "Invariant RequiredToolsFailRefusal is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-view.cfg", ".zig-cache/tlc-vmguest-view", 12, "Invariant VerifiedReadsJobView is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-pwd.cfg", ".zig-cache/tlc-vmguest-pwd", 12, "Invariant CommandGetsWorkingDirectory is violated");
    addTlc(b, formal, tla_jar, "formal/VmGuest.tla", "formal/VmGuest-broken-type.cfg", ".zig-cache/tlc-vmguest-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "SiteShim-broken-argv.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteShim-broken-zig.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteShim-broken-fallback.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteShim-broken-setting.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteShim-broken-repo.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteShim-broken-tally.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteShim-broken-release.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteShim-broken-mask.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteShim-broken-scratch.lean", true);
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim.cfg", ".zig-cache/tlc-siteshim", 0, "");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-argv.cfg", ".zig-cache/tlc-siteshim-argv", 12, "Invariant ShimKeepsArgv is violated");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-zig.cfg", ".zig-cache/tlc-siteshim-zig", 12, "Invariant ShimRunsZig is violated");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-fallback.cfg", ".zig-cache/tlc-siteshim-fallback", 12, "Invariant MissingHasNoFallback is violated");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-setting.cfg", ".zig-cache/tlc-siteshim-setting", 12, "Invariant SettingStripsQuotes is violated");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-repo.cfg", ".zig-cache/tlc-siteshim-repo", 12, "Invariant UnderRepoNeedsSlash is violated");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-tally.cfg", ".zig-cache/tlc-siteshim-tally", 12, "Invariant FailureTallyExitsNonzero is violated");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-release.cfg", ".zig-cache/tlc-siteshim-release", 12, "Invariant ReleaseRefusesSameVersion is violated");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-mask.cfg", ".zig-cache/tlc-siteshim-mask", 12, "Invariant MaskKeepsOnlyProfileBits is violated");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-scratch.cfg", ".zig-cache/tlc-siteshim-scratch", 12, "Invariant ScratchRemovedOnExit is violated");
    addTlc(b, formal, tla_jar, "formal/SiteShim.tla", "formal/SiteShim-broken-type.cfg", ".zig-cache/tlc-siteshim-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "SiteBytes-broken-fixture.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteBytes-broken-mountrepo.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteBytes-broken-pigz.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SiteBytes-broken-early.lean", true);
    addTlc(b, formal, tla_jar, "formal/SiteBytes.tla", "formal/SiteBytes.cfg", ".zig-cache/tlc-sitebytes", 0, "");
    addTlc(b, formal, tla_jar, "formal/SiteBytes.tla", "formal/SiteBytes-broken-fixture.cfg", ".zig-cache/tlc-sitebytes-fixture", 12, "Invariant FixtureKeepsNewline is violated");
    addTlc(b, formal, tla_jar, "formal/SiteBytes.tla", "formal/SiteBytes-broken-mountrepo.cfg", ".zig-cache/tlc-sitebytes-mountrepo", 12, "Invariant MountrepoFollowsGrep is violated");
    addTlc(b, formal, tla_jar, "formal/SiteBytes.tla", "formal/SiteBytes-broken-pigz.cfg", ".zig-cache/tlc-sitebytes-pigz", 12, "Invariant FailedLookupReplacesPigzPath is violated");
    addTlc(b, formal, tla_jar, "formal/SiteBytes.tla", "formal/SiteBytes-broken-early.cfg", ".zig-cache/tlc-sitebytes-early", 12, "Invariant EarlyPigzFailureKeepsPath is violated");
    addTlc(b, formal, tla_jar, "formal/SiteBytes.tla", "formal/SiteBytes-broken-type.cfg", ".zig-cache/tlc-sitebytes-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "ReleaseHook-broken-tree.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ReleaseHook-broken-stop.lean", true);
    addTlc(b, formal, tla_jar, "formal/ReleaseHook.tla", "formal/ReleaseHook.cfg", ".zig-cache/tlc-releasehook", 0, "");
    addTlc(b, formal, tla_jar, "formal/ReleaseHook.tla", "formal/ReleaseHook-broken-tree.cfg", ".zig-cache/tlc-releasehook-tree", 12, "Invariant ReleaseHookRunsThisTree is violated");
    addTlc(b, formal, tla_jar, "formal/ReleaseHook.tla", "formal/ReleaseHook-broken-stop.cfg", ".zig-cache/tlc-releasehook-stop", 12, "Invariant ReleaseHookStopsWithoutBuild is violated");
    addTlc(b, formal, tla_jar, "formal/ReleaseHook.tla", "formal/ReleaseHook-broken-type.cfg", ".zig-cache/tlc-releasehook-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "ShimPath-broken-cwd.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ShimPath-broken-slash.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ShimPath-broken-path.lean", true);
    addTlc(b, formal, tla_jar, "formal/ShimPath.tla", "formal/ShimPath.cfg", ".zig-cache/tlc-shimpath", 0, "");
    addTlc(b, formal, tla_jar, "formal/ShimPath.tla", "formal/ShimPath-broken-cwd.cfg", ".zig-cache/tlc-shimpath-cwd", 12, "Invariant BareNameInCwdResolvesHere is violated");
    addTlc(b, formal, tla_jar, "formal/ShimPath.tla", "formal/ShimPath-broken-slash.cfg", ".zig-cache/tlc-shimpath-slash", 12, "Invariant SlashedArg0IsKept is violated");
    addTlc(b, formal, tla_jar, "formal/ShimPath.tla", "formal/ShimPath-broken-path.cfg", ".zig-cache/tlc-shimpath-path", 12, "Invariant BareNameAbsentUsesPath is violated");
    addTlc(b, formal, tla_jar, "formal/ShimPath.tla", "formal/ShimPath-broken-type.cfg", ".zig-cache/tlc-shimpath-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "MaskLookup-broken-order.lean", true);
    addTlc(b, formal, tla_jar, "formal/MaskLookup.tla", "formal/MaskLookup.cfg", ".zig-cache/tlc-masklookup", 0, "");
    addTlc(b, formal, tla_jar, "formal/MaskLookup.tla", "formal/MaskLookup-broken-order.cfg", ".zig-cache/tlc-masklookup-order", 12, "Invariant MaskArgumentFollowsSiteBinaries is violated");
    addTlc(b, formal, tla_jar, "formal/MaskLookup.tla", "formal/MaskLookup-broken-args.cfg", ".zig-cache/tlc-masklookup-args", 12, "Invariant MaskForwardsArguments is violated");
    addTlc(b, formal, tla_jar, "formal/MaskLookup.tla", "formal/MaskLookup-broken-type.cfg", ".zig-cache/tlc-masklookup-type", 12, "Invariant TypeOK is violated");

    for ([_][]const u8{ "ComparatorChallenges/EnvUndoModel.lean", "EnvUndo.lean", "DevLang.lean", "ComparatorChallenges/EnvUndo.lean", "ComparatorChallenges/DevLang.lean" }) |file| {
        addEnvUndoLake(b, formal, &lean_pin.step, file);
    }
    for ([_][]const u8{
        "EnvUndo-broken-restore.lean",      "EnvUndo-broken-keep.lean",          "EnvUndo-broken-report.lean",      "EnvUndo-broken-idempotent.lean",
        "DevLang-broken-unset.lean",        "DevLang-broken-user.lean",          "DevLang-broken-node-absent.lean", "DevLang-broken-node-loaded.lean",
        "DevLang-broken-cabal-absent.lean", "DevLang-broken-cabal-user.lean",    "DevLang-broken-cabal-write.lean", "DevLang-broken-scrub-off.lean",
        "DevLang-broken-scrub-on.lean",     "DevLang-broken-cabal-section.lean",
    }) |file| {
        addEnvUndoBroken(b, formal, &lean_pin.step, file);
    }
    addTlc(b, formal, tla_jar, "formal/EnvUndo.tla", "formal/EnvUndo.cfg", ".zig-cache/tlc-envundo", 0, "");
    addTlc(b, formal, tla_jar, "formal/EnvUndo.tla", "formal/EnvUndo-broken-restore.cfg", ".zig-cache/tlc-envundo-restore", 12, "Invariant RestoresUnchanged is violated");
    addTlc(b, formal, tla_jar, "formal/EnvUndo.tla", "formal/EnvUndo-broken-keep.cfg", ".zig-cache/tlc-envundo-keep", 12, "Invariant KeepsLaterChange is violated");
    addTlc(b, formal, tla_jar, "formal/EnvUndo.tla", "formal/EnvUndo-broken-report.cfg", ".zig-cache/tlc-envundo-report", 12, "Invariant ReportsLaterChange is violated");
    addTlc(b, formal, tla_jar, "formal/EnvUndo.tla", "formal/EnvUndo-broken-type.cfg", ".zig-cache/tlc-envundo-type", 12, "Invariant TypeOK is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang.cfg", ".zig-cache/tlc-devlang", 0, "");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-unset.cfg", ".zig-cache/tlc-devlang-unset", 12, "Invariant PythonGuarded is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-user.cfg", ".zig-cache/tlc-devlang-user", 12, "Invariant UserPythonStays is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-node-loaded.cfg", ".zig-cache/tlc-devlang-node-loaded", 12, "Invariant NodeGuarded is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-node-absent.cfg", ".zig-cache/tlc-devlang-node-absent", 12, "Invariant NodeUntouchedWithoutModule is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-cabal-absent.cfg", ".zig-cache/tlc-devlang-cabal-absent", 12, "Invariant CabalNeedsGhcModule is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-cabal-write.cfg", ".zig-cache/tlc-devlang-cabal-write", 12, "Invariant CabalWrittenWhenLoaded is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-cabal-user.cfg", ".zig-cache/tlc-devlang-cabal-user", 12, "Invariant CabalKeepsUserConfig is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-cabal-section.cfg", ".zig-cache/tlc-devlang-cabal-section", 12, "Invariant CabalGhcOptionsInSection is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-scrub.cfg", ".zig-cache/tlc-devlang-scrub", 12, "Invariant ForeignScrubFollowsSetting is violated");
    addTlc(b, formal, tla_jar, "formal/DevLang.tla", "formal/DevLang-broken-type.cfg", ".zig-cache/tlc-devlang-type", 12, "Invariant TypeOK is violated");
    const lookup_model = b.addSystemCommand(&.{ "lake", "build", "ComparatorChallenges.LookupPathModel" });
    lookup_model.setCwd(b.path("formal"));
    lookup_model.has_side_effects = true;
    lookup_model.step.dependOn(&lean_pin.step);
    addLakeLean(b, formal, &lookup_model.step, "LookupPath.lean");
    addLakeLean(b, formal, &lookup_model.step, "ComparatorChallenges/LookupPath.lean");
    addDirBufferLean(b, formal, &lean_pin.step, "LookupPath-broken-host.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LookupPath-broken-bin.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LookupPath-broken-guard.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "LookupPath-broken-guard-bin.lean", true);
    addTlc(b, formal, tla_jar, "formal/LookupPath.tla", "formal/LookupPath.cfg", ".zig-cache/tlc-lookuppath", 0, "");
    addTlc(b, formal, tla_jar, "formal/LookupPath.tla", "formal/LookupPath-broken-host.cfg", ".zig-cache/tlc-lookuppath-host", 12, "Invariant FailedLookupStaysFailed is violated");
    addTlc(b, formal, tla_jar, "formal/LookupPath.tla", "formal/LookupPath-broken-bin.cfg", ".zig-cache/tlc-lookuppath-bin", 12, "Invariant BinPigzIsFound is violated");
    addTlc(b, formal, tla_jar, "formal/LookupPath.tla", "formal/LookupPath-broken-guard.cfg", ".zig-cache/tlc-lookuppath-guard", 12, "Invariant FailedGuardLookupStaysFailed is violated");
    addTlc(b, formal, tla_jar, "formal/LookupPath.tla", "formal/LookupPath-broken-guard-bin.cfg", ".zig-cache/tlc-lookuppath-guard-bin", 12, "Invariant BinGuardIsFound is violated");
    addTlc(b, formal, tla_jar, "formal/LookupPath.tla", "formal/LookupPath-broken-type.cfg", ".zig-cache/tlc-lookuppath-type", 12, "Invariant TypeOK is violated");
    const session_model = b.addSystemCommand(&.{ "lake", "build", "ComparatorChallenges.SessionEnvModel" });
    session_model.setCwd(b.path("formal"));
    session_model.has_side_effects = true;
    session_model.step.dependOn(&lean_pin.step);
    addLakeLean(b, formal, &session_model.step, "SessionEnv.lean");
    addLakeLean(b, formal, &session_model.step, "ComparatorChallenges/SessionEnv.lean");
    addDirBufferLean(b, formal, &lean_pin.step, "SessionEnv-broken-narrowed.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SessionEnv-broken-recorded.lean", true);
    addTlc(b, formal, tla_jar, "formal/SessionEnv.tla", "formal/SessionEnv.cfg", ".zig-cache/tlc-sessionenv", 0, "");
    addTlc(b, formal, tla_jar, "formal/SessionEnv.tla", "formal/SessionEnv-broken-narrowed.cfg", ".zig-cache/tlc-sessionenv-narrowed", 12, "Invariant SessionEnvSurvivesNarrowedPath is violated");
    addTlc(b, formal, tla_jar, "formal/SessionEnv.tla", "formal/SessionEnv-broken-recorded.cfg", ".zig-cache/tlc-sessionenv-recorded", 12, "Invariant SessionEnvKeepsRecorded is violated");
    addTlc(b, formal, tla_jar, "formal/SessionEnv.tla", "formal/SessionEnv-broken-type.cfg", ".zig-cache/tlc-sessionenv-type", 12, "Invariant TypeOK is violated");
    const inner_stack_model = b.addSystemCommand(&.{ "lake", "build", "ComparatorChallenges.InnerEbStackModel" });
    inner_stack_model.setCwd(b.path("formal"));
    inner_stack_model.has_side_effects = true;
    inner_stack_model.step.dependOn(&lean_pin.step);
    addLakeLean(b, formal, &inner_stack_model.step, "InnerEbStack.lean");
    addLakeLean(b, formal, &inner_stack_model.step, "ComparatorChallenges/InnerEbStack.lean");
    addDirBufferLean(b, formal, &lean_pin.step, "InnerEbStack-broken-dropped.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "InnerEbStack-broken-other.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "InnerEbStack-broken-skip.lean", true);
    addTlc(b, formal, tla_jar, "formal/InnerEbStack.tla", "formal/InnerEbStack.cfg", ".zig-cache/tlc-innerebstack", 0, "");
    addTlc(b, formal, tla_jar, "formal/InnerEbStack.tla", "formal/InnerEbStack-broken-dropped.cfg", ".zig-cache/tlc-innerebstack-dropped", 12, "Invariant InnerPathHoldsResolvedEbStack is violated");
    addTlc(b, formal, tla_jar, "formal/InnerEbStack.tla", "formal/InnerEbStack-broken-skip.cfg", ".zig-cache/tlc-innerebstack-skip", 12, "Invariant InnerRunHasNoSkip is violated");
    addTlc(b, formal, tla_jar, "formal/InnerEbStack.tla", "formal/InnerEbStack-broken-type.cfg", ".zig-cache/tlc-innerebstack-type", 12, "Invariant TypeOK is violated");
    for ([_][]const u8{ "CvmfsexecEntry", "EnvApply", "DevLock", "StaticProbe", "LmodProbe", "CvmfsexecScope", "ShimPath", "MaskLookup", "SiteBytes", "SiteShim", "Launcher", "LmodInits", "ListSize", "VmGuest", "MirrorLoad", "MountInfo", "ClosureSwap", "SettleGrace", "SettleReap", "FixtureDouble", "ReleaseHook", "ReparentReport", "VersionClass", "Aged", "ModuleHash", "DirBuffer", "SourceFetch", "ChallengeDiscovery" }) |name| {
        const model = b.addSystemCommand(&.{ "lake", "build", b.fmt("ComparatorChallenges.{s}Model", .{name}) });
        model.setCwd(b.path("formal"));
        model.has_side_effects = true;
        model.step.dependOn(&lean_pin.step);
        addLakeLean(b, formal, &model.step, b.fmt("{s}.lean", .{name}));
        addLakeLean(b, formal, &model.step, b.fmt("ComparatorChallenges/{s}.lean", .{name}));
    }
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecEntry-broken-kind.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecEntry-broken-optin.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecEntry-broken-argv.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecEntry-broken-reenter.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecEntry-broken-status.lean", true);
    addTlc(b, formal, tla_jar, "formal/CvmfsexecEntry.tla", "formal/CvmfsexecEntry.cfg", ".zig-cache/tlc-cvmfsexecentry", 0, "");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecEntry.tla", "formal/CvmfsexecEntry-broken-kind.cfg", ".zig-cache/tlc-cvmfsexecentry-kind", 12, "Invariant EntryFollowsMountKind is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecEntry.tla", "formal/CvmfsexecEntry-broken-optin.cfg", ".zig-cache/tlc-cvmfsexecentry-optin", 12, "Invariant NoOptInRunsInPlace is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecEntry.tla", "formal/CvmfsexecEntry-broken-argv.cfg", ".zig-cache/tlc-cvmfsexecentry-argv", 12, "Invariant EntryArgvWrapsCommand is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecEntry.tla", "formal/CvmfsexecEntry-broken-reenter.cfg", ".zig-cache/tlc-cvmfsexecentry-reenter", 12, "Invariant NoReentry is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecEntry.tla", "formal/CvmfsexecEntry-broken-status.cfg", ".zig-cache/tlc-cvmfsexecentry-status", 12, "Invariant ChildStatusPassesThrough is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecEntry.tla", "formal/CvmfsexecEntry-broken-type.cfg", ".zig-cache/tlc-cvmfsexecentry-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecScope-broken-descendant.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecScope-broken-foreign.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecScope-broken-unreadable.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecScope-broken-cmdfd.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecScope-broken-order.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecScope-broken-path.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CvmfsexecScope-broken-slash.lean", true);
    addTlc(b, formal, tla_jar, "formal/CvmfsexecScope.tla", "formal/CvmfsexecScope.cfg", ".zig-cache/tlc-cvmfsexecscope", 0, "");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecScope.tla", "formal/CvmfsexecScope-broken-descendant.cfg", ".zig-cache/tlc-cvmfsexecscope-descendant", 12, "Invariant MarkHoldsUnderEntry is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecScope.tla", "formal/CvmfsexecScope-broken-foreign.cfg", ".zig-cache/tlc-cvmfsexecscope-foreign", 12, "Invariant ForeignMarkLapses is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecScope.tla", "formal/CvmfsexecScope-broken-unreadable.cfg", ".zig-cache/tlc-cvmfsexecscope-unreadable", 12, "Invariant UnreadableMarkHolds is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecScope.tla", "formal/CvmfsexecScope-broken-cmdfd.cfg", ".zig-cache/tlc-cvmfsexecscope-cmdfd", 12, "Invariant CmdfdNeedsUserNamespace is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecScope.tla", "formal/CvmfsexecScope-broken-order.cfg", ".zig-cache/tlc-cvmfsexecscope-order", 12, "Invariant LookupKeepsLocalOrder is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecScope.tla", "formal/CvmfsexecScope-broken-path.cfg", ".zig-cache/tlc-cvmfsexecscope-path", 12, "Invariant BareAbsentNameUsesPath is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecScope.tla", "formal/CvmfsexecScope-broken-slash.cfg", ".zig-cache/tlc-cvmfsexecscope-slash", 12, "Invariant SlashedNameSkipsPath is violated");
    addTlc(b, formal, tla_jar, "formal/CvmfsexecScope.tla", "formal/CvmfsexecScope-broken-type.cfg", ".zig-cache/tlc-cvmfsexecscope-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "MountInfo-broken-escape.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MountInfo-broken-bad.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MountInfo-broken-scan.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MountInfo-broken-buffer.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MountInfo-broken-skip.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MountInfo-broken-fields.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MountInfo-broken-caller.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "MountInfo-broken-vm.lean", true);
    addTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo.cfg", ".zig-cache/tlc-mountinfo", 0, "");
    addTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-escape.cfg", ".zig-cache/tlc-mountinfo-escape", 12, "Invariant EscapeDecoded is violated");
    addTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-bad.cfg", ".zig-cache/tlc-mountinfo-bad", 12, "Invariant BadEscapeStays is violated");
    addTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-buffer.cfg", ".zig-cache/tlc-mountinfo-buffer", 12, "Invariant BufferLimit is violated");
    addTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-skip.cfg", ".zig-cache/tlc-mountinfo-skip", 12, "Invariant LinesKeptInOrder is violated");
    addTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-options.cfg", ".zig-cache/tlc-mountinfo-options", 12, "Invariant OptionsFollowSixthField is violated");
    addTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-caller.cfg", ".zig-cache/tlc-mountinfo-caller", 12, "Invariant CallerUsesShared is violated");
    addTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-read.cfg", ".zig-cache/tlc-mountinfo-read", 12, "Invariant CallerReadsItsLines is violated");
    addTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-type.cfg", ".zig-cache/tlc-mountinfo-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "SourceFetch-broken-build.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SourceFetch-broken-save.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SourceFetch-broken-hit.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SourceFetch-broken-order.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "SourceFetch-broken-none.lean", true);
    addTlc(b, formal, tla_jar, "formal/SourceFetch.tla", "formal/SourceFetch.cfg", ".zig-cache/tlc-sourcefetch", 0, "");
    addTlc(b, formal, tla_jar, "formal/SourceFetch.tla", "formal/SourceFetch-broken-build.cfg", ".zig-cache/tlc-sourcefetch-build", 12, "Invariant BuildOnlyVerified is violated");
    addTlc(b, formal, tla_jar, "formal/SourceFetch.tla", "formal/SourceFetch-broken-cache.cfg", ".zig-cache/tlc-sourcefetch-cache", 12, "Invariant CacheOnlyVerified is violated");
    addTlc(b, formal, tla_jar, "formal/SourceFetch.tla", "formal/SourceFetch-broken-fallback.cfg", ".zig-cache/tlc-sourcefetch-fallback", 12, "Invariant FallbackFindsVerified is violated");
    addTlc(b, formal, tla_jar, "formal/SourceFetch.tla", "formal/SourceFetch-broken-hit.cfg", ".zig-cache/tlc-sourcefetch-hit", 12, "Invariant VerifiedHitSkipsSources is violated");
    addTlc(b, formal, tla_jar, "formal/SourceFetch.tla", "formal/SourceFetch-broken-type.cfg", ".zig-cache/tlc-sourcefetch-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "ChallengeDiscovery-broken-found.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ChallengeDiscovery-broken-others.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ChallengeDiscovery-broken-order.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ChallengeDiscovery-broken-empty.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ChallengeDiscovery-broken-orphan.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ChallengeDiscovery-broken-checked.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ChallengeDiscovery-broken-build.lean", true);
    addTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery.cfg", ".zig-cache/tlc-challengediscovery", 0, "");
    addTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-found.cfg", ".zig-cache/tlc-challengediscovery-found", 12, "Invariant EveryChallengeFound is violated");
    addTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-others.cfg", ".zig-cache/tlc-challengediscovery-others", 12, "Invariant OnlyChallengesFound is violated");
    addTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-empty.cfg", ".zig-cache/tlc-challengediscovery-empty", 12, "Invariant EmptyRefused is violated");
    addTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-orphan.cfg", ".zig-cache/tlc-challengediscovery-orphan", 12, "Invariant OrphanRefused is violated");
    addTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-checked.cfg", ".zig-cache/tlc-challengediscovery-checked", 12, "Invariant CheckedEqualsDisk is violated");
    addTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-build.cfg", ".zig-cache/tlc-challengediscovery-build", 12, "Invariant BuiltBeforeCheck is violated");
    addTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-type.cfg", ".zig-cache/tlc-challengediscovery-type", 12, "Invariant TypeOK is violated");

    const comparator_mode = b.option([]const u8, "comparator-mode", "auto, comparator or fallback") orelse "auto";
    if (!std.mem.eql(u8, comparator_mode, "auto") and !std.mem.eql(u8, comparator_mode, "comparator") and !std.mem.eql(u8, comparator_mode, "fallback")) {
        std.debug.print("-Dcomparator-mode must be auto, comparator or fallback, found {s}\n", .{comparator_mode});
        std.process.exit(1);
    }
    const comparator_mod = b.createModule(.{
        .root_source_file = b.path("formal/comparator_check.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const comparator_run = b.addRunArtifact(b.addExecutable(.{ .name = "comparator-check", .root_module = comparator_mod }));
    comparator_run.addArg(comparator_mode);
    comparator_run.setCwd(b.path("formal"));
    comparator_run.has_side_effects = true;
    comparator_run.expectExitCode(0);
    comparator_run.step.dependOn(&lean_pin.step);
    const comparator_unit = b.addRunArtifact(b.addTest(.{ .root_module = comparator_mod }));
    const comparator = b.step("comparator", "Check the Lean 4 solutions against formal/ComparatorChallenges/");
    comparator.dependOn(&comparator_unit.step);
    comparator.dependOn(&comparator_run.step);
    formal.dependOn(comparator);
    const lake_model = b.addSystemCommand(&.{ "lake", "build", "ComparatorChallenges" });
    lake_model.setCwd(b.path("formal"));
    lake_model.has_side_effects = true;
    lake_model.step.dependOn(&lean_pin.step);
    formal.dependOn(&lake_model.step);
    const readiness_lean = [_][]const u8{
        "Readiness.lean",
        "ComparatorChallenges/Readiness.lean",
        "RealPath.lean",
        "ComparatorChallenges/RealPath.lean",
        "OptionDigits.lean",
        "ComparatorChallenges/OptionDigits.lean",
        "CwdName.lean",
        "ComparatorChallenges/CwdName.lean",
        "ProbeText.lean",
        "ComparatorChallenges/ProbeText.lean",
    };
    for (readiness_lean) |file| {
        const run = b.addSystemCommand(&.{ "lake", "env", "lean", file });
        run.setCwd(b.path("formal"));
        run.has_side_effects = true;
        run.step.dependOn(&lake_model.step);
        formal.dependOn(&run.step);
    }
    addDirBufferLean(b, formal, &lean_pin.step, "Readiness-broken-octal.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Readiness-broken-under.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Readiness-broken-mount.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Readiness-broken-fuse.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Readiness-broken-order.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Readiness-broken-empty.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "Cover-broken-slash.lean", true);
    const lake_all = b.addSystemCommand(&.{ "lake", "build" });
    lake_all.setCwd(b.path("formal"));
    lake_all.has_side_effects = true;
    lake_all.step.dependOn(&lean_pin.step);
    const comparator_bin = b.graph.environ_map.get("COMPARATOR") orelse "comparator";
    if (b.findProgram(.{ .names = &.{comparator_bin} }) != null) {
        const readiness_comparator = b.addSystemCommand(&.{ "lake", "env", comparator_bin, "ComparatorChallenges/Readiness.json" });
        readiness_comparator.setCwd(b.path("formal"));
        readiness_comparator.has_side_effects = true;
        readiness_comparator.step.dependOn(&lake_all.step);
        comparator.dependOn(&readiness_comparator.step);
        const more_challenges = [_][]const u8{ "ComparatorChallenges/RealPath.json", "ComparatorChallenges/OptionDigits.json", "ComparatorChallenges/CwdName.json", "ComparatorChallenges/ProbeText.json" };
        for (more_challenges) |challenge| {
            const run = b.addSystemCommand(&.{ "lake", "env", comparator_bin, challenge });
            run.setCwd(b.path("formal"));
            run.has_side_effects = true;
            run.step.dependOn(&lake_all.step);
            comparator.dependOn(&run.step);
        }
    }
    addTlc(b, formal, tla_jar, "formal/Readiness.tla", "formal/Readiness.cfg", ".zig-cache/tlc-readiness", 0, "");
    addTlc(b, formal, tla_jar, "formal/Readiness.tla", "formal/Readiness-broken-octal.cfg", ".zig-cache/tlc-readiness-octal", 12, "Invariant OctalEscapeDecodes is violated");
    addTlc(b, formal, tla_jar, "formal/Readiness.tla", "formal/Readiness-broken-under.cfg", ".zig-cache/tlc-readiness-under", 12, "Invariant UnderStopsAtBoundary is violated");
    addTlc(b, formal, tla_jar, "formal/Readiness.tla", "formal/Readiness-broken-mount.cfg", ".zig-cache/tlc-readiness-mount", 12, "Invariant LaterEqualMountWins is violated");
    addTlc(b, formal, tla_jar, "formal/Readiness.tla", "formal/Readiness-broken-fuse.cfg", ".zig-cache/tlc-readiness-fuse", 12, "Invariant FuseCvmfsRecognized is violated");
    addTlc(b, formal, tla_jar, "formal/Readiness.tla", "formal/Readiness-broken-order.cfg", ".zig-cache/tlc-readiness-order", 12, "Invariant LocalFirstPasses is violated");
    addTlc(b, formal, tla_jar, "formal/Readiness.tla", "formal/Readiness-broken-empty.cfg", ".zig-cache/tlc-readiness-empty", 12, "Invariant EmptyOptionRefused is violated");
    addTlc(b, formal, tla_jar, "formal/Readiness.tla", "formal/Readiness-broken-type.cfg", ".zig-cache/tlc-readiness-type", 12, "Invariant TypeOK is violated");
    addTlc(b, formal, tla_jar, "formal/Cover.tla", "formal/Cover.cfg", ".zig-cache/tlc-cover", 0, "");
    addTlc(b, formal, tla_jar, "formal/Cover.tla", "formal/Cover-broken-slash.cfg", ".zig-cache/tlc-cover-slash", 12, "Invariant TwoSlashRootStaysOpen is violated");
    addTlc(b, formal, tla_jar, "formal/Cover.tla", "formal/Cover-broken-type.cfg", ".zig-cache/tlc-cover-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "RealPath-broken-loop.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "RealPath-broken-climb.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "RealPath-broken-cwd.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "OptionDigits-broken-unicode.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "OptionDigits-broken-underscore.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "OptionDigits-broken-overflow.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "OptionDigits-broken-fuzz.lean", true);
    addTlc(b, formal, tla_jar, "formal/OptionDigits.tla", "formal/OptionDigits.cfg", ".zig-cache/tlc-optiondigits", 0, "");
    addTlc(b, formal, tla_jar, "formal/OptionDigits.tla", "formal/OptionDigits-broken-unicode.cfg", ".zig-cache/tlc-optiondigits-unicode", 12, "Invariant UnicodeNegativeIsValue is violated");
    addTlc(b, formal, tla_jar, "formal/OptionDigits.tla", "formal/OptionDigits-broken-underscore.cfg", ".zig-cache/tlc-optiondigits-underscore", 12, "Invariant SingleUnderscoreSeparates is violated");
    addTlc(b, formal, tla_jar, "formal/OptionDigits.tla", "formal/OptionDigits-broken-overflow.cfg", ".zig-cache/tlc-optiondigits-overflow", 12, "Invariant OverflowSaturates is violated");
    addTlc(b, formal, tla_jar, "formal/OptionDigits.tla", "formal/OptionDigits-broken-fuzz.cfg", ".zig-cache/tlc-optiondigits-fuzz", 12, "Invariant FuzzArtifactKeepsCoverage is violated");
    addTlc(b, formal, tla_jar, "formal/OptionDigits.tla", "formal/OptionDigits-broken-type.cfg", ".zig-cache/tlc-optiondigits-type", 12, "Invariant TypeOK is violated");
    addTlc(b, formal, tla_jar, "formal/RealPath.tla", "formal/RealPath.cfg", ".zig-cache/tlc-realpath", 0, "");
    addTlc(b, formal, tla_jar, "formal/RealPath.tla", "formal/RealPath-broken-loop.cfg", ".zig-cache/tlc-realpath-loop", 12, "Invariant LoopRemainderStaysLexical is violated");
    addTlc(b, formal, tla_jar, "formal/RealPath.tla", "formal/RealPath-broken-type.cfg", ".zig-cache/tlc-realpath-type", 12, "Invariant TypeOK is violated");
    addTlc(b, formal, tla_jar, "formal/Climb.tla", "formal/Climb.cfg", ".zig-cache/tlc-climb", 0, "");
    addTlc(b, formal, tla_jar, "formal/Climb.tla", "formal/Climb-broken-climb.cfg", ".zig-cache/tlc-climb-climb", 12, "Invariant ParentStepsKeepCount is violated");
    addTlc(b, formal, tla_jar, "formal/Climb.tla", "formal/Climb-broken-cwd.cfg", ".zig-cache/tlc-climb-cwd", 12, "Invariant LongDirectoryIsRebuilt is violated");
    addTlc(b, formal, tla_jar, "formal/Climb.tla", "formal/Climb-broken-type.cfg", ".zig-cache/tlc-climb-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "CwdName-broken-index.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CwdName-broken-fallback.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "CwdName-broken-device.lean", true);
    addTlc(b, formal, tla_jar, "formal/CwdName.tla", "formal/CwdName.cfg", ".zig-cache/tlc-cwdname", 0, "");
    addTlc(b, formal, tla_jar, "formal/CwdName.tla", "formal/CwdName-broken-index.cfg", ".zig-cache/tlc-cwdname-index", 12, "Invariant IndexedEntryWinsOverEarlierMount is violated");
    addTlc(b, formal, tla_jar, "formal/CwdName.tla", "formal/CwdName-broken-fallback.cfg", ".zig-cache/tlc-cwdname-fallback", 12, "Invariant MountIsUsedWhenIndexMisses is violated");
    addTlc(b, formal, tla_jar, "formal/CwdName.tla", "formal/CwdName-broken-device.cfg", ".zig-cache/tlc-cwdname-device", 12, "Invariant OtherDeviceTakesFirstMatch is violated");
    addTlc(b, formal, tla_jar, "formal/CwdName.tla", "formal/CwdName-broken-type.cfg", ".zig-cache/tlc-cwdname-type", 12, "Invariant TypeOK is violated");
    addDirBufferLean(b, formal, &lean_pin.step, "ProbeText-broken-quote.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ProbeText-broken-stderr.lean", true);
    addDirBufferLean(b, formal, &lean_pin.step, "ProbeText-broken-width.lean", true);
    addTlc(b, formal, tla_jar, "formal/ProbeText.tla", "formal/ProbeText.cfg", ".zig-cache/tlc-probetext", 0, "");
    addTlc(b, formal, tla_jar, "formal/ProbeText.tla", "formal/ProbeText-broken-quote.cfg", ".zig-cache/tlc-probetext-quote", 12, "Invariant QuotedFormatIsEscaped is violated");
    addTlc(b, formal, tla_jar, "formal/ProbeText.tla", "formal/ProbeText-broken-stderr.cfg", ".zig-cache/tlc-probetext-stderr", 12, "Invariant StderrReplacesInvalidByte is violated");
    addTlc(b, formal, tla_jar, "formal/ProbeText.tla", "formal/ProbeText-broken-width.cfg", ".zig-cache/tlc-probetext-width", 12, "Invariant UsageWidthCountsCodePoints is violated");
    addTlc(b, formal, tla_jar, "formal/ProbeText.tla", "formal/ProbeText-broken-type.cfg", ".zig-cache/tlc-probetext-type", 12, "Invariant TypeOK is violated");

    const formal_dir = b.path("formal");
    const lean_broken_files = [_][]const u8{
        "broken-exchanged.lean",
        "broken-failed.lean",
        "broken-landed.lean",
        "broken-prerename.lean",
        "broken-refused.lean",
        "broken-intent.lean",
        "broken-failed-after.lean",
    };
    const lean_broken_marks = [_][]const u8{
        "dropUnlandedBackup SwapError.needsIntervention false false = false",
        "dropUnlandedBackup SwapError.failed false true = true",
        "dropUnlandedBackup SwapError.failed true false = false",
        "dropUnlandedBackup SwapError.needsIntervention false true = true",
        "dropUnlandedBackup SwapError.refused false true = true",
        "removesBackup intentClearAfterExchange = false",
        "removesBackup failedAfterExchange = false",
    };
    for (lean_broken_files, lean_broken_marks) |file, mark| {
        const lean_broken = b.addSystemCommand(&.{ "lean", file });
        lean_broken.setCwd(formal_dir);
        lean_broken.has_side_effects = true;
        lean_broken.step.dependOn(&lean_pin.step);
        lean_broken.expectExitCode(1);
        lean_broken.expectStdOutMatch(mark);
        formal.dependOn(&lean_broken.step);
    }
    const tla_good = b.addSystemCommand(&.{ "java", "-XX:+UseParallelGC", "-cp", tla_jar, "tlc2.TLC", "-workers", "1", "-nowarning", "-noGenerateSpecTE", "-config", "ClosureSwap.cfg", "-metadir", "../.zig-cache/tlc-closure-good", "ClosureSwap.tla" });
    tla_good.setCwd(formal_dir);
    tla_good.has_side_effects = true;
    tla_good.expectExitCode(0);
    formal.dependOn(&tla_good.step);
    const TlaBroken = struct { cfg: []const u8, meta: []const u8, mark: []const u8 };
    const tla_broken = [_]TlaBroken{
        .{ .cfg = "ClosureSwap-broken.cfg", .meta = "../.zig-cache/tlc-closure-broken", .mark = "Invariant PreviousInstallRemains is violated." },
        .{ .cfg = "ClosureSwap-broken-live.cfg", .meta = "../.zig-cache/tlc-closure-broken-live", .mark = "Invariant LiveIsNewAfterExchange is violated." },
        .{ .cfg = "ClosureSwap-broken-prerename.cfg", .meta = "../.zig-cache/tlc-closure-broken-prerename", .mark = "Invariant UnlandedBackupRemoved is violated." },
        .{ .cfg = "ClosureSwap-broken-intent.cfg", .meta = "../.zig-cache/tlc-closure-broken-intent", .mark = "Invariant PreviousInstallRemains is violated." },
        .{ .cfg = "ClosureSwap-broken-failed-after.cfg", .meta = "../.zig-cache/tlc-closure-broken-failed-after", .mark = "Invariant PreviousInstallRemains is violated." },
    };
    for (tla_broken) |broken| {
        const tla_run = b.addSystemCommand(&.{ "java", "-XX:+UseParallelGC", "-cp", tla_jar, "tlc2.TLC", "-workers", "1", "-nowarning", "-noGenerateSpecTE", "-config", broken.cfg, "-metadir", broken.meta, "ClosureSwap.tla" });
        tla_run.setCwd(formal_dir);
        tla_run.has_side_effects = true;
        tla_run.expectExitCode(12);
        tla_run.expectStdOutMatch(broken.mark);
        formal.dependOn(&tla_run.step);
    }

    // The installed binary imports zig-common with its test seams off.
    // Unit tests import it with those seams on.
    // A landed flush fault can then stop a swap.
    const unit_common = b.dependency("zig_common", .{
        .target = target,
        .optimize = optimize,
        .@"test-ops" = true,
    });
    const unit_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = unit_common.module("zig_common") },
            .{ .name = "build_options", .module = options.createModule() },
        },
    });
    addMaskFiles(b, unit_mod);
    unit_mod.addAnonymousImport("forward_hook_so", .{ .root_source_file = hook.getEmittedBin() });
    // Zig 0.17.1 fuzz coverage records no program counters unless the test binary uses LLVM.
    // Zig 0.17.1's self-hosted backend emits an empty fuzz coverage map, so ` zig build test --fuzz ` stops with pcs_len zero.
    // LLVM emits the counters the fuzzer reads.
    const unit = b.addTest(.{ .root_module = unit_mod, .use_llvm = true });
    const run_unit = b.addRunArtifact(unit);
    // Tests that compile with `zig cc` use this Zig, not whichever is on PATH.
    run_unit.setEnvironmentVariable("EB_LOCAL_TEST_ZIG", b.graph.zig_exe);
    b.step("unit", "Run the unit tests").dependOn(&run_unit.step);

    // The fuzz artifact keeps its debug info and goes through LLVM, so Zig 0.17.1 writes the coverage map the fuzzer reads.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/readiness.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .strip = false,
    });
    const fuzz_test = b.addTest(.{ .name = "readiness-fuzz", .root_module = fuzz_mod, .use_llvm = true });
    const run_fuzz = b.addRunArtifact(fuzz_test);
    const fuzz_step = b.step("fuzz", "Run the readiness and cvmfsexec entry tests from unstripped LLVM builds, fuzzing under --fuzz");
    fuzz_step.dependOn(&run_fuzz.step);
    const entry_fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/cvmfsexec.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .strip = false,
    });
    const entry_fuzz_test = b.addTest(.{ .name = "cvmfsexec-fuzz", .root_module = entry_fuzz_mod, .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(entry_fuzz_test).step);

    // The 1.x command-line suite needs the test artifact. With -Dtest-ops it
    // runs against this binary; without, against a debug build of its own
    // that has the test seams, so plain zig build test runs it too. Its
    // stdio is inherited: unittest reports on stderr even when the suite
    // passes, which a capturing step shows as a failed command, and a
    // capturing step is cached on the binary alone, so an edited test would
    // not run. It runs in the build root: -s tests is relative, and zig
    // build may be started in a subdirectory.
    const suite_exe = if (test_ops) exe else blk: {
        const suite_options = b.addOptions();
        suite_options.addOption([]const u8, "commit", commit);
        suite_options.addOption(bool, "test_ops", true);
        const suite_common = b.dependency("zig_common", .{ .target = target, .optimize = .Debug });
        const suite_mod = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "zig_common", .module = suite_common.module("zig_common") },
                .{ .name = "build_options", .module = suite_options.createModule() },
            },
        });
        addMaskFiles(b, suite_mod);
        suite_mod.addAnonymousImport("forward_hook_so", .{ .root_source_file = hook.getEmittedBin() });
        break :blk b.addExecutable(.{ .name = "eb-local", .root_module = suite_mod, .linkage = .static });
    };
    const suite = b.addSystemCommand(&.{ "bash", "-c", "EB_LOCAL_BIN=\"$(realpath \"$0\")\" exec python3 -m unittest discover -s tests" });
    suite.addArtifactArg(suite_exe);
    suite.setCwd(b.path("."));
    suite.stdio = .inherit;

    // Command-line tests written in Zig. They run the same test-ops binary
    // the Python suite runs, and zig build test runs them too.
    const double_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/double.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const double_exe = b.addExecutable(.{ .name = "eb-double", .root_module = double_mod });
    const eb_stack_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/eb_stack_double.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const eb_stack_exe = b.addExecutable(.{ .name = "eb-stack-double", .root_module = eb_stack_mod });
    const cli_options = b.addOptions();
    cli_options.addOptionPath("suite_exe", suite_exe.getEmittedBin());
    cli_options.addOptionPath("readiness_exe", readiness_exe.getEmittedBin());
    cli_options.addOptionPath("eb_double", double_exe.getEmittedBin());
    cli_options.addOptionPath("eb_stack_double", eb_stack_exe.getEmittedBin());
    cli_options.addOptionPathDirectory("repo_root", b.path("."));
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/main.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "build_options", .module = cli_options.createModule() },
        },
    });
    const cli_tests = b.addTest(.{ .root_module = cli_mod });
    const cli_run = b.addRunArtifact(cli_tests);
    cli_run.has_side_effects = true;
    cli_run.step.dependOn(&suite_exe.step);
    cli_run.step.dependOn(&readiness_exe.step);
    cli_run.step.dependOn(&double_exe.step);
    cli_run.step.dependOn(&eb_stack_exe.step);
    cli_run.setCwd(b.path("."));

    const cli_step = b.step("cli", "Run the command-line tests written in Zig");
    cli_step.dependOn(&cli_run.step);

    const test_step = b.step("test", "Run the unit tests and the command-line suite against the binary");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&suite.step);
    test_step.dependOn(cli_step);

    const lmod_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/lmod_double.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const lmod_exe = b.addExecutable(.{ .name = "lmod-double", .root_module = lmod_mod });
    cli_options.addOptionPath("lmod_double", lmod_exe.getEmittedBin());
    cli_run.step.dependOn(&lmod_exe.step);
    const launch_eb_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/launch_eb.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const launch_eb_exe = b.addExecutable(.{ .name = "launch-eb", .root_module = launch_eb_mod });
    cli_options.addOptionPath("launch_eb", launch_eb_exe.getEmittedBin());
    cli_run.step.dependOn(&launch_eb_exe.step);
    const bash_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/bash_recorder.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const bash_exe = b.addExecutable(.{ .name = "bash-recorder", .root_module = bash_mod });
    cli_options.addOptionPath("bash_recorder", bash_exe.getEmittedBin());
    cli_run.step.dependOn(&bash_exe.step);
    const mirror_lmod_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/mirror_lmod.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const mirror_lmod_exe = b.addExecutable(.{ .name = "mirror-lmod", .root_module = mirror_lmod_mod });
    cli_options.addOptionPath("mirror_lmod", mirror_lmod_exe.getEmittedBin());
    cli_run.step.dependOn(&mirror_lmod_exe.step);
    const guest_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/vm_guest_double.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const guest_exe = b.addExecutable(.{ .name = "vm-guest-double", .root_module = guest_mod });
    cli_options.addOptionPath("vm_guest_double", guest_exe.getEmittedBin());
    cli_run.step.dependOn(&guest_exe.step);
    const cvmfsexec_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli/cvmfsexec_double.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const cvmfsexec_exe = b.addExecutable(.{ .name = "cvmfsexec-double", .root_module = cvmfsexec_mod });
    cli_options.addOptionPath("cvmfsexec_double", cvmfsexec_exe.getEmittedBin());
    cli_run.step.dependOn(&cvmfsexec_exe.step);
}
