//! `eb-local closure`: signed, relocatable, verifiable EasyBuild software
//! closures for transfer between user prefixes, shared project directories,
//! clusters, and air-gapped hosts.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const cli = common.cli;
const proc = common.proc;
const atomic = common.atomic;
const state = common.state;
const relocate = common.relocate;
const swap = common.swap;
const dirseal = common.dirseal;
const simd = common.simd;
const config = @import("config.zig");
const secrets = @import("secrets.zig");
const elfcheck = @import("elfcheck.zig");
const mirror = @import("mirror.zig");
const jsonout = @import("jsonout.zig");
const testscratch = @import("testscratch.zig");
const closure_tar = @import("closure_tar.zig");
const closure_sig = @import("closure_sig.zig");
const closure_ledger = @import("closure_ledger.zig");
const closure_plan = @import("closure_plan.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

/// Exit code for a successful closure command.
pub const status_ok: u8 = 0;
/// Exit code when verification, I/O, or execution fails.
pub const status_failed: u8 = 1;
/// Exit code when arguments, permissions, or policy refuse an operation.
pub const status_refused: u8 = 2;

/// Archive path of the JSON manifest placed as entry 0 of every closure.
pub const manifest_path = "closure-manifest.json";

/// One `eb-local closure` action: the single source of both the action's own
/// `--help` text and its line in the `eb-local closure` usage.
const Action = struct {
    name: []const u8,
    /// Operands and options after the action name, on one line.
    synopsis: []const u8,
    /// One option per line, each indented two spaces.
    options: []const u8,
};

const actions = [_]Action{
    .{
        .name = "plan",
        .synopsis = "[MODULE...] [options]",
        .options =
        \\  --target CPU              resolve the modules of this CPU target
        \\  --have FILE               leave out what a `closure have` inventory already holds
        \\  --include-sources         report the sources export would bundle
        \\  --no-sources              leave sources out
        \\  --include-logs            report the redacted build logs export would bundle
        \\  --no-logs                 leave build logs out
        \\  --json                    print one line of JSON (closure-plan.schema.json)
        \\  -h, --help                print this help
        \\
        ,
    },
    .{
        .name = "have",
        .synopsis = "[options]",
        .options =
        \\  --target CPU              inventory the modules of this CPU target
        \\  -o, --output FILE         write the inventory to FILE instead of stdout
        \\  --json                    print one line of JSON (closure-have.schema.json)
        \\  -h, --help                print this help
        \\
        ,
    },
    .{
        .name = "export",
        .synopsis = "[MODULE...] -o|--output PATH [options]",
        .options =
        \\  -o, --output PATH         write the archive to PATH (required)
        \\  --format FMT              zst, gz, or tar
        \\  --target CPU              export the modules of this CPU target
        \\  --have FILE               leave out what a `closure have` inventory already holds
        \\  --include-sources         bundle sources that have source_urls
        \\  --no-sources              leave sources out
        \\  --include-logs            bundle build logs with secrets redacted
        \\  --no-logs                 leave build logs out
        \\  --grant FILE              signed grant that allows restricted packages
        \\  --sign KEY                sign the archive with this OpenSSH Ed25519 key
        \\  --ledger-proof FILE       record an eb-stack ledger inclusion proof
        \\  --json                    print one line of JSON
        \\  -h, --help                print this help
        \\
        ,
    },
    .{
        .name = "verify",
        .synopsis = "[ARCHIVE|CLOSURE_ID] [options]",
        .options =
        \\  --installed               recheck imported closures on disk instead of an archive
        \\  --expect sha256:ID        require this closure_id or archive SHA-256
        \\  --sig FILE                detached signature (default ARCHIVE.sig)
        \\  --allowed-signers FILE    trust signatures from these OpenSSH signers
        \\  --ledger-proof FILE       eb-stack ledger inclusion proof
        \\  --ledger-pubkey FILE      trust ledger heads signed by this key
        \\  --json                    print one line of JSON (closure-verify.schema.json)
        \\  -h, --help                print this help
        \\
        ,
    },
    .{
        .name = "import",
        .synopsis = "ARCHIVE [options]",
        .options =
        \\  --expect sha256:ID        require this closure_id or archive SHA-256
        \\  --mode MODE               auto, rewrite, or rebuild
        \\  --dest DIR                import into DIR instead of the configured prefix
        \\  --sig FILE                detached signature (default ARCHIVE.sig)
        \\  --allowed-signers FILE    trust signatures from these OpenSSH signers
        \\  --ledger-proof FILE       eb-stack ledger inclusion proof
        \\  --ledger-pubkey FILE      trust ledger heads signed by this key
        \\  --force                   replace modules already installed
        \\  --dry-run                 verify and report without writing
        \\  --no-elfcheck             skip the ELF audit after relocation
        \\  --json                    print one line of JSON (closure-import.schema.json)
        \\  -h, --help                print this help
        \\
        ,
    },
    .{
        .name = "promote",
        .synopsis = "[MODULE...] --project|--to PROJECT_DIR [options]",
        .options =
        \\  --project DIR, --to DIR   shared setgid project directory (required)
        \\  --mode MODE               auto, rewrite, or rebuild
        \\  --target CPU              promote the modules of this CPU target
        \\  --force                   replace modules already installed
        \\  --dry-run                 report without writing
        \\  --no-elfcheck             skip the ELF audit after relocation
        \\  --json                    print one line of JSON
        \\  -h, --help                print this help
        \\
        ,
    },
    .{
        .name = "publish",
        .synopsis = "MODULE --project|--to PROJECT_DIR [options] [-- RECIPE [eb options]]",
        .options =
        \\  --project DIR, --to DIR   shared project directory (required)
        \\  --target CPU              publish the module of this CPU target
        \\  --mode MODE               promote with auto, rewrite, or rebuild
        \\  --no-elfcheck             skip the ELF audit after relocation
        \\  --staged OPTION           pass OPTION to eb-staged-rebuild run; repeats
        \\  --json                    print one line of JSON
        \\  -h, --help                print this help
        \\
        \\When PROJECT_DIR does not have MODULE for its CPU target, the
        \\verified build in your prefix is promoted into it, as promote
        \\does. When it has, RECIPE is rebuilt beside the live tree with
        \\eb-staged-rebuild under EESSI-extend's project install, and the
        \\trees are exchanged; running jobs keep the files they hold open.
        \\The rebuild gets eb's --umask that gives the published tree's
        \\access to group and others, unless the eb options set --umask
        \\or --staged names a --prepare program.
        \\
        ,
    },
    .{
        .name = "list",
        .synopsis = "[options]",
        .options =
        \\  --json                    print one line of JSON (closure-list.schema.json)
        \\  -h, --help                print this help
        \\
        ,
    },
    .{
        .name = "sign",
        .synopsis = "ARCHIVE --key FILE [options]",
        .options =
        \\  -k, --key FILE            OpenSSH Ed25519 private key (required)
        \\  -o, --sig FILE            write the signature to FILE (default ARCHIVE.sig)
        \\  --namespace NS            SSHSIG namespace (default eb-local-closure-v1)
        \\  --json                    print one line of JSON
        \\  -h, --help                print this help
        \\
        ,
    },
    .{
        .name = "exec",
        .synopsis = "[options] ARCHIVE [--] COMMAND [ARG...]",
        .options = exec_options,
    },
    .{
        .name = "view",
        .synopsis = "[options] ARCHIVE [--] COMMAND [ARG...]",
        .options = exec_options,
    },
};

/// exec and view share one parser and so one set of options.
const exec_options =
    \\  --expect sha256:ID        require this closure_id or archive SHA-256
    \\  --sig FILE                detached signature (default ARCHIVE.sig)
    \\  --allowed-signers FILE    trust signatures from these OpenSSH signers
    \\  --ledger-proof FILE       eb-stack ledger inclusion proof
    \\  --ledger-pubkey FILE      trust ledger heads signed by this key
    \\  -h, --help                print this help (only before ARCHIVE)
    \\
;

const usage_text = blk: {
    var t: []const u8 =
        \\usage: eb-local closure <action> [options]
        \\
        \\Actions:
        \\
    ;
    for (actions) |act| {
        t = t ++ "  " ++ act.name ++ "        "[0 .. 8 - act.name.len] ++ act.synopsis ++ "\n";
    }
    break :blk t ++
        \\
        \\Run 'eb-local closure ACTION --help' for the options of one action.
        \\
    ;
};

fn actionUsage(comptime act: Action) []const u8 {
    return "usage: eb-local closure " ++ act.name ++ " " ++ act.synopsis ++ "\n\nOptions:\n" ++ act.options;
}

fn isHelp(x: []const u8) bool {
    return std.mem.eql(u8, x, "-h") or std.mem.eql(u8, x, "--help");
}

/// Print the help of one action to stdout; the exit code of `ACTION --help`.
pub fn printActionUsage(name: []const u8) u8 {
    inline for (actions) |act| {
        if (std.mem.eql(u8, act.name, name)) {
            _ = sys.writeAll(1, comptime actionUsage(act)) catch return status_failed;
            return status_ok;
        }
    }
    unreachable;
}

fn err(comptime fmt: []const u8, args: anytype) void {
    cli.err("eb-local: closure: " ++ fmt ++ "\n", args);
}

fn oom() u8 {
    err("out of memory", .{});
    return status_failed;
}

/// Execution context supplied by `main.zig` for `eb-local closure`.
pub const RunCtx = struct {
    a: Allocator,
    env: *const std.process.Environ.Map,
    envp: proc.Envp,
    cwd: []const u8,
    settings: config.Settings,
    prefix: []const u8,
    is_project: bool,
    tool_version: []const u8,
};

// ------------------------------------------------------------ manifest types

/// One archived filesystem entry recorded inside `closure-manifest.json`.
pub const ManifestEntry = struct {
    path: []const u8,
    kind: []const u8,
    mode: u32,
    size: u64,
    sha256: []const u8,
    linkname: []const u8 = "",
    prefix_offsets: []const u64 = &.{},
};

/// Metadata and relocation inventory for one module in `closure-manifest.json`.
pub const ManifestModule = struct {
    name: []const u8,
    version: []const u8,
    id: []const u8,
    eessi_version: []const u8,
    target: []const u8,
    rel_tree: []const u8,
    tree_sha256: []const u8,
    size_bytes: u64,
    file_count: usize,
    has_binary_prefix_refs: bool,
    elf_files: usize,
    text_files: usize,
    pycache_files: usize,
    symlinks: usize,
    max_shebang_len: usize,
    deps: []const []const u8 = &.{},
};

/// One EESSI version/target tree covered by `closure-manifest.json`.
pub const ManifestTree = struct {
    eessi_version: []const u8,
    target: []const u8,
    rel_root: []const u8,
};

/// Verified grant summary embedded when exporting restricted packages.
pub const ManifestGrant = struct {
    grantee: []const u8,
    expires_at: []const u8,
    packages: []const []const u8,
    issuer: []const u8 = "",
};

/// Canonical top-level JSON document stored as entry 0 of every closure archive.
pub const Manifest = struct {
    schema_version: u32 = 1,
    kind: []const u8 = "eb-local-closure-manifest",
    closure_id: []const u8,
    created_at: []const u8,
    tool_version: []const u8,
    source_prefix: []const u8,
    format: []const u8,
    include_sources: bool = false,
    include_logs: bool = false,
    used_eb_stack: bool = false,
    easystack_path: ?[]const u8 = null,
    grant: ?ManifestGrant = null,
    trees: []const ManifestTree = &.{},
    modules: []const ManifestModule = &.{},
    delta_required: []const closure_plan.DeltaReq = &.{},
    eessi_base_refs: []const closure_plan.BaseRef = &.{},
    external_deps: []const closure_plan.ExternalDep = &.{},
    host_warnings: []const closure_plan.HostDep = &.{},
    sources: []const []const u8 = &.{},
    entries: []const ManifestEntry = &.{},
};

/// Per-module tree hash recorded in a closure receipt.
pub const ReceiptModuleHash = struct {
    id: []const u8,
    tree_sha256: []const u8,
};

/// Receipt written atomically under `<prefix>/.eb-local/closures/<id>.json`.
pub const Receipt = struct {
    schema_version: u32 = 1,
    kind: []const u8 = "eb-local-closure-receipt",
    closure_id: []const u8,
    imported_at: []const u8,
    source_prefix: []const u8,
    dest_prefix: []const u8,
    mode_used: []const u8,
    archive_sha256: []const u8,
    signer: ?[]const u8 = null,
    ledger_verified: bool = false,
    modules: []const []const u8 = &.{},
    trees: []const ManifestTree = &.{},
    module_hashes: []const ReceiptModuleHash = &.{},
};

// ------------------------------------------------------------ entry point

/// Dispatch `eb-local closure <action> [options]` and return the process exit code.
pub fn run(rc: RunCtx, args: []const []const u8) u8 {
    if (args.len == 0 or std.mem.eql(u8, args[0], "help") or std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
        _ = sys.writeAll(1, usage_text) catch {};
        return if (args.len == 0) status_refused else status_ok;
    }
    const action = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, action, "plan")) return cmdPlan(rc, rest);
    if (std.mem.eql(u8, action, "have")) return cmdHave(rc, rest);
    if (std.mem.eql(u8, action, "export")) return cmdExport(rc, rest);
    if (std.mem.eql(u8, action, "verify")) return cmdVerify(rc, rest);
    if (std.mem.eql(u8, action, "import")) return cmdImport(rc, rest);
    if (std.mem.eql(u8, action, "promote")) return cmdPromote(rc, rest);
    if (std.mem.eql(u8, action, "list")) return cmdList(rc, rest);
    if (std.mem.eql(u8, action, "sign")) return cmdSign(rc, rest);
    if (std.mem.eql(u8, action, "exec") or std.mem.eql(u8, action, "view")) return cmdExec(rc, action, rest);

    err("unknown action '{s}' (expected plan, have, export, verify, import, promote, publish, list, sign, exec, or view)", .{action});
    return status_refused;
}

// ------------------------------------------------------------ helpers

fn optionValue(args: []const []const u8, i: *usize, name: []const u8) ?[]const u8 {
    const x = args[i.*];
    if (std.mem.eql(u8, x, name)) {
        if (i.* + 1 >= args.len) return null;
        i.* += 1;
        return args[i.*];
    }
    if (x.len > name.len + 1 and std.mem.startsWith(u8, x, name) and x[name.len] == '=') {
        return x[name.len + 1 ..];
    }
    return null;
}

fn isOption(x: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, x, name) or (x.len > name.len and std.mem.startsWith(u8, x, name) and x[name.len] == '=');
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (s.len == 0) null else s;
}

fn readFileAll(a: Allocator, path: []const u8, limit: usize) ![]u8 {
    const f = try fsx.openRegular(fsx.cwd, path, true);
    defer sys.close(f.fd);
    return try fsx.readAll(a, f.fd, limit);
}

fn writeAtomicFile(a: Allocator, path: []const u8, data: []const u8, mode: u32) !void {
    const parent = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) {
        try atomic.makedirs(parent);
    }
    const dfd = try fsx.openDir(fsx.cwd, parent, true);
    defer sys.close(dfd);
    try atomic.atomicWriteAt(a, dfd, base, data, mode);
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

fn utcNowIso(a: Allocator) ![]u8 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    const secs: u64 = if (ts.sec > 0) @intCast(ts.sec) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

fn expandHome(a: Allocator, raw: []const u8, env: *const std.process.Environ.Map) ![]const u8 {
    if (std.mem.startsWith(u8, raw, "~/")) {
        const h = nonEmpty(env.get("HOME")) orelse return raw;
        return std.fs.path.join(a, &.{ h, raw[2..] });
    }
    return raw;
}

fn resolveConfiguredSecrets(rc: RunCtx) []const secrets.Resolved {
    if (rc.settings.secrets.items.len == 0) return &.{};
    var f: secrets.Failure = .{};
    return secrets.resolve(rc.a, rc.settings.secrets.items, rc.env, rc.envp, .{
        .program = rc.settings.nimvault_program.value,
        .vault = rc.settings.nimvault_vault.value,
    }, &f) catch &.{};
}

fn loadAllowedSigners(rc: RunCtx, override_path: ?[]const u8) ![]closure_sig.AllowedSigner {
    const raw_path = override_path orelse rc.settings.closure_allowed_signers.value;
    if (raw_path.len == 0) return &.{};
    const p = try expandHome(rc.a, raw_path, rc.env);
    const text = try readFileAll(rc.a, p, 4 * 1024 * 1024);
    return try closure_sig.parseAllowedSigners(rc.a, text);
}

fn loadLedgerPubkeys(rc: RunCtx, override_path: ?[]const u8) ![][32]u8 {
    const raw_path = override_path orelse rc.settings.closure_ledger_pubkeys.value;
    if (raw_path.len == 0) return &.{};
    const p = try expandHome(rc.a, raw_path, rc.env);
    const text = try readFileAll(rc.a, p, 1024 * 1024);
    var out: std.ArrayList([32]u8) = .empty;
    // Try single PEM / key blob first.
    if (closure_ledger.parsePublicKey(rc.a, text)) |pk| {
        try out.append(rc.a, pk);
        return out.toOwnedSlice(rc.a);
    } else |_| {}
    // Otherwise parse line-by-line (hex or ssh-ed25519 lines).
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (closure_ledger.parsePublicKey(rc.a, line)) |pk| {
            try out.append(rc.a, pk);
        } else |_| {}
    }
    if (out.items.len == 0) return error.InvalidLedgerPubkey;
    return out.toOwnedSlice(rc.a);
}

fn loadHaveFile(a: Allocator, path: ?[]const u8) !?closure_plan.HaveDoc {
    const p = path orelse return null;
    const text = try readFileAll(a, p, 32 * 1024 * 1024);
    const parsed = try std.json.parseFromSlice(closure_plan.HaveDoc, a, text, .{ .ignore_unknown_fields = true });
    return parsed.value;
}

fn computeClosureId(entries: []const ManifestEntry) [64]u8 {
    var h = Sha256.init(.{});
    // The id covers the payload entries, not the manifest. source_prefix and
    // the recorded prefix offsets are manifest claims; a later edit of either
    // keeps this id, which is what `closure verify --expect` checks.
    h.update("eb-local-closure-v1\n");
    for (entries) |e| {
        var mb: [48]u8 = undefined;
        const meta = std.fmt.bufPrint(&mb, "{s}\t{o}\t{d}\t", .{ e.kind, e.mode, e.size }) catch unreachable;
        h.update(meta);
        h.update(e.path);
        h.update("\t");
        h.update(e.sha256);
        if (e.linkname.len > 0) {
            h.update("\t");
            h.update(e.linkname);
        }
        h.update("\n");
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

/// The manifest or receipt field a path check refused, and the rule it broke.
const BadField = struct {
    name: []const u8 = "",
    rule: []const u8 = "",
};

const rule_rel = "must be a relative path with no empty, '.' or '..' component";
const rule_component = "must be one path component that starts with neither '.' nor '-'";
const rule_abs = "must be an absolute, normalised path below '/'";
const rule_abs_any = "must be an absolute path";
const rule_id = "must be NAME/VERSION of the same entry";

/// True for a relative path that stays below the directory it is joined to:
/// not empty, not absolute, no empty, `.` or `..` component, no trailing
/// slash and no control character.
fn safeRelPath(p: []const u8) bool {
    closure_tar.validateArchivePath(p) catch return false;
    return true;
}

/// True for one path component a module name or version may be. `closure
/// plan` lists no name and no version that starts with a dot, so a leading
/// dot is refused with `.` and `..`; a leading dash is refused because the
/// value is also passed to programs as part of an argument.
fn safeComponent(s: []const u8) bool {
    if (s.len == 0 or s[0] == '.' or s[0] == '-') return false;
    for (s) |c| {
        if (c == '/' or c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

/// True for an absolute path in normal form that is not `/` itself.
fn safeAbsPath(p: []const u8) bool {
    if (p.len < 2 or p[0] != '/') return false;
    return safeRelPath(p[1..]);
}

fn badField(a: Allocator, bad: *BadField, rule: []const u8, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, UnsafeManifestField } {
    bad.* = .{ .name = std.fmt.allocPrint(a, fmt, args) catch return error.OutOfMemory, .rule = rule };
    return error.UnsafeManifestField;
}

/// Check a `NAME/VERSION` module id: two safe components around one slash.
fn safeModuleId(id: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, id, '/') orelse return false;
    return safeComponent(id[0..slash]) and safeComponent(id[slash + 1 ..]);
}

/// Check every manifest field that a command joins into a filesystem path.
/// `closure_id` covers the payload entries only, so these fields are not
/// bound by `--expect sha256:CLOSURE_ID` and are held to a form that cannot
/// leave the directory they are joined to. On refusal `bad` names the field.
fn checkManifestPaths(a: Allocator, m: Manifest, bad: *BadField) error{ OutOfMemory, UnsafeManifestField }!void {
    if (!safeAbsPath(m.source_prefix)) return badField(a, bad, rule_abs, "source_prefix", .{});
    if (m.easystack_path) |es| {
        if (!safeRelPath(es)) return badField(a, bad, rule_rel, "easystack_path", .{});
    }
    for (m.trees, 0..) |t, i| {
        if (!safeRelPath(t.rel_root)) return badField(a, bad, rule_rel, "trees[{d}].rel_root", .{i});
    }
    for (m.modules, 0..) |mod, i| {
        if (!safeComponent(mod.name)) return badField(a, bad, rule_component, "modules[{d}].name", .{i});
        if (!safeComponent(mod.version)) return badField(a, bad, rule_component, "modules[{d}].version", .{i});
        if (!safeRelPath(mod.rel_tree)) return badField(a, bad, rule_rel, "modules[{d}].rel_tree", .{i});
        const id_ok = mod.id.len == mod.name.len + 1 + mod.version.len and
            std.mem.startsWith(u8, mod.id, mod.name) and
            mod.id[mod.name.len] == '/' and
            std.mem.endsWith(u8, mod.id, mod.version);
        if (!id_ok) return badField(a, bad, rule_id, "modules[{d}].id", .{i});
    }
    for (m.delta_required, 0..) |req, i| {
        if (!safeModuleId(req.module)) return badField(a, bad, rule_id, "delta_required[{d}].module", .{i});
        if (req.rel_tree.len > 0) {
            if (!safeRelPath(req.rel_tree)) return badField(a, bad, rule_rel, "delta_required[{d}].rel_tree", .{i});
        } else {
            if (!safeComponent(req.eessi_version)) return badField(a, bad, rule_component, "delta_required[{d}].eessi_version", .{i});
            if (!safeRelPath(req.target)) return badField(a, bad, rule_rel, "delta_required[{d}].target", .{i});
        }
    }
    if (m.closure_id.len != 64) return badField(a, bad, rule_id, "closure_id", .{});
    for (m.closure_id) |c| if (!std.ascii.isHex(c)) return badField(a, bad, rule_id, "closure_id", .{});
    for (m.external_deps, 0..) |ext, i| {
        // A run path entry is recorded as the ELF file spells it, so it is
        // held to being absolute, not to a normal form; import only asks
        // whether it exists.
        var ext_ok = ext.path.len > 0 and ext.path[0] == '/';
        for (ext.path) |c| {
            if (c < 0x20 or c == 0x7f) ext_ok = false;
        }
        if (!ext_ok) return badField(a, bad, rule_abs_any, "external_deps[{d}].path", .{i});
    }
}

/// True when every field of a receipt that `closure verify --installed`
/// joins into a path has the form `checkManifestPaths` asks of a manifest.
fn receiptPathsSafe(rec: Receipt) bool {
    if (!safeAbsPath(rec.source_prefix) or !safeAbsPath(rec.dest_prefix)) return false;
    for (rec.trees) |t| {
        if (!safeRelPath(t.rel_root)) return false;
    }
    for (rec.modules) |id| {
        if (!safeModuleId(id)) return false;
    }
    return true;
}

fn entryKindStr(k: closure_tar.Kind) []const u8 {
    return switch (k) {
        .file => "file",
        .dir => "dir",
        .symlink => "symlink",
        .hardlink => "hardlink",
    };
}

fn entryDigestHex(e: closure_tar.Entry) [64]u8 {
    return switch (e.kind) {
        .file => sha256Hex(e.data),
        .symlink, .hardlink => sha256Hex(e.link_target),
        .dir => sha256Hex(""),
    };
}

/// Normalize `--expect [sha256:]<64-hex>` to lowercase 64-char hex, or null if malformed.
fn parseExpectDigest(a: Allocator, raw: []const u8) !?[]const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len > 7 and std.ascii.eqlIgnoreCase(s[0..7], "sha256:")) {
        s = s[7..];
    }
    if (s.len != 64) return null;
    const out = try a.alloc(u8, 64);
    for (s, 0..) |c, idx| {
        if (!std.ascii.isHex(c)) {
            a.free(out);
            return null;
        }
        out[idx] = std.ascii.toLower(c);
    }
    return out;
}

fn isPathByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == '+' or c == '~';
}

/// Find byte offsets where `source_prefix` appears inside `data` on a path
/// boundary. More than 256 matches is an error, not a silent truncation.
fn findPrefixOffsets(a: Allocator, data: []const u8, prefix: []const u8) ![]const u64 {
    if (prefix.len == 0 or data.len < prefix.len) return &.{};
    var offsets: std.ArrayList(u64) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, data, pos, prefix)) |idx| {
        const end = idx + prefix.len;
        const prev_ok = idx == 0 or !isPathByte(data[idx - 1]);
        const next_ok = end == data.len or data[end] == '/' or data[end] == 0;
        if (prev_ok and next_ok) {
            if (offsets.items.len == 256) return error.TooManyPrefixRefs;
            try offsets.append(a, @intCast(idx));
        }
        pos = end;
    }
    if (offsets.items.len == 0) return &.{};
    return offsets.toOwnedSlice(a);
}

// ------------------------------------------------------------ plan & have

fn cmdPlan(rc: RunCtx, args: []const []const u8) u8 {
    var target: ?[]const u8 = null;
    var have_path: ?[]const u8 = null;
    var include_sources = rc.settings.closure_include_sources.value;
    var include_logs = rc.settings.closure_include_logs.value;
    var json_flag = false;
    var modules: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (optionValue(args, &i, "--target")) |v| {
            target = v;
        } else if (optionValue(args, &i, "--have")) |v| {
            have_path = v;
        } else if (std.mem.eql(u8, x, "--include-sources")) {
            include_sources = true;
        } else if (std.mem.eql(u8, x, "--no-sources")) {
            include_sources = false;
        } else if (std.mem.eql(u8, x, "--include-logs")) {
            include_logs = true;
        } else if (std.mem.eql(u8, x, "--no-logs")) {
            include_logs = false;
        } else if (std.mem.eql(u8, x, "--json")) {
            json_flag = true;
        } else if (isOption(x, "--target") or isOption(x, "--have")) {
            err("plan: {s} needs a value", .{x});
            return status_refused;
        } else if (isHelp(x)) {
            return printActionUsage("plan");
        } else if (x.len > 0 and x[0] == '-') {
            err("plan: unknown option '{s}'", .{x});
            return status_refused;
        } else {
            modules.append(rc.a, x) catch return oom();
        }
    }

    const have_doc = loadHaveFile(rc.a, have_path) catch |e| {
        err("plan: cannot read --have file: {s}", .{@errorName(e)});
        return status_refused;
    };

    const plan = closure_plan.buildPlan(
        rc.a,
        rc.settings,
        rc.prefix,
        modules.items,
        target,
        have_doc,
        nonEmpty(rc.env.get("EESSI_CVMFS_REPO")),
        rc.env.get("PATH") orelse "/usr/bin:/bin",
        rc.envp,
    ) catch |e| {
        err("plan: failed to resolve closure: {s}", .{@errorName(e)});
        return status_failed;
    };

    if (json_flag) {
        const PlanModuleJson = struct {
            id: []const u8,
            eessi_version: []const u8,
            target: []const u8,
            tree_sha256: []const u8,
            size_bytes: u64,
            file_count: usize,
            has_binary_prefix_refs: bool,
            elf_files: usize,
            text_files: usize,
            pycache_files: usize,
            restricted: bool,
            restricted_reason: ?[]const u8,
            deps: []const []const u8,
        };
        var mods_json: std.ArrayList(PlanModuleJson) = .empty;
        for (plan.nodes) |n| {
            mods_json.append(rc.a, .{
                .id = n.id,
                .eessi_version = n.eessi_version,
                .target = n.target,
                .tree_sha256 = n.tree_sha256,
                .size_bytes = n.size_bytes,
                .file_count = n.file_count,
                .has_binary_prefix_refs = n.has_binary_prefix_refs,
                .elf_files = n.elf_files,
                .text_files = n.text_files,
                .pycache_files = n.pycache_files,
                .restricted = n.restricted,
                .restricted_reason = n.restricted_reason,
                .deps = n.deps,
            }) catch return oom();
        }
        const Report = struct {
            schema_version: u32 = jsonout.schema_version,
            kind: []const u8 = "closure-plan",
            prefix: []const u8,
            include_sources: bool,
            include_logs: bool,
            used_eb_stack: bool,
            modules: []const PlanModuleJson,
            delta_required: []const closure_plan.DeltaReq,
            eessi_base_refs: []const closure_plan.BaseRef,
            external_deps: []const closure_plan.ExternalDep,
            host_warnings: []const closure_plan.HostDep,
            missing: []const []const u8,
            restricted_blocked: []const []const u8,
            sources: []const []const u8,
        };
        jsonout.emit(rc.a, Report{
            .prefix = plan.prefix,
            .include_sources = include_sources,
            .include_logs = include_logs,
            .used_eb_stack = plan.used_eb_stack,
            .modules = mods_json.items,
            .delta_required = plan.delta_required,
            .eessi_base_refs = plan.eessi_base_refs,
            .external_deps = plan.external_deps,
            .host_warnings = plan.host_warnings,
            .missing = plan.missing,
            .restricted_blocked = plan.restricted_blocked,
            .sources = if (include_sources) plan.source_files else &.{},
        });
    } else {
        var out: std.ArrayList(u8) = .empty;
        out.appendSlice(rc.a, std.fmt.allocPrint(rc.a, "closure plan for {s}\n", .{plan.prefix}) catch return oom()) catch return oom();
        out.appendSlice(rc.a, std.fmt.allocPrint(rc.a, "  modules to bundle: {d} (delta skipped: {d}, base EESSI refs: {d}, external: {d}, host warnings: {d}, missing: {d})\n", .{
            plan.nodes.len, plan.delta_required.len, plan.eessi_base_refs.len, plan.external_deps.len, plan.host_warnings.len, plan.missing.len,
        }) catch return oom()) catch return oom();
        for (plan.nodes) |n| {
            out.appendSlice(rc.a, std.fmt.allocPrint(rc.a, "  + {s} [{s}/{s}] {d}B {d} files elf={d} bin_refs={s}{s}\n", .{
                n.id,
                n.eessi_version,
                n.target,
                n.size_bytes,
                n.file_count,
                n.elf_files,
                if (n.has_binary_prefix_refs) "yes" else "no",
                if (n.restricted) " RESTRICTED" else "",
            }) catch return oom()) catch return oom();
        }
        for (plan.delta_required) |d| {
            out.appendSlice(rc.a, std.fmt.allocPrint(rc.a, "  = {s} [{s}/{s}] (already present via --have)\n", .{ d.module, d.eessi_version, d.target }) catch return oom()) catch return oom();
        }
        for (plan.eessi_base_refs) |b| {
            out.appendSlice(rc.a, std.fmt.allocPrint(rc.a, "  ~ {s} [{s}/{s}] (base EESSI)\n", .{ b.module, b.eessi_version, b.target }) catch return oom()) catch return oom();
        }
        for (plan.external_deps) |ext| {
            out.appendSlice(rc.a, std.fmt.allocPrint(rc.a, "  @ {s} ({s}:{s}) (external: must exist at destination)\n", .{ ext.path, ext.module, ext.file }) catch return oom()) catch return oom();
        }
        for (plan.host_warnings) |hw| {
            out.appendSlice(rc.a, std.fmt.allocPrint(rc.a, "  ? warning: host library {s} needed by {s}:{s}\n", .{ hw.soname, hw.module, hw.file }) catch return oom()) catch return oom();
        }
        for (plan.missing) |m| {
            out.appendSlice(rc.a, std.fmt.allocPrint(rc.a, "  ! {s} (missing)\n", .{m}) catch return oom()) catch return oom();
        }
        _ = sys.writeAll(1, out.items) catch {};
    }

    if (plan.missing.len > 0 or plan.restricted_blocked.len > 0) return status_failed;
    return status_ok;
}

fn cmdHave(rc: RunCtx, args: []const []const u8) u8 {
    var target: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var json_flag = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (optionValue(args, &i, "--target")) |v| {
            target = v;
        } else if (optionValue(args, &i, "--output") orelse optionValue(args, &i, "-o")) |v| {
            output = v;
        } else if (std.mem.eql(u8, x, "--json")) {
            json_flag = true;
        } else if (isHelp(x)) {
            return printActionUsage("have");
        } else if (isOption(x, "--target") or isOption(x, "--output") or isOption(x, "-o")) {
            err("have: {s} needs a value", .{x});
            return status_refused;
        } else {
            err("have: unknown option '{s}'", .{x});
            return status_refused;
        }
    }

    const doc = closure_plan.buildHaveDoc(rc.a, rc.prefix, target) catch |e| {
        err("have: cannot scan {s}: {s}", .{ rc.prefix, @errorName(e) });
        return status_failed;
    };

    const rendered = jsonout.renderLine(rc.a, doc) catch return oom();
    if (output) |out_path| {
        writeAtomicFile(rc.a, out_path, rendered, 0o644) catch |e| {
            err("have: cannot write {s}: {s}", .{ out_path, @errorName(e) });
            return status_failed;
        };
        if (json_flag) _ = sys.writeAll(1, rendered) catch {};
    } else {
        _ = sys.writeAll(1, rendered) catch {};
    }
    return status_ok;
}

// ------------------------------------------------------------ export

fn collectDirTarEntries(
    a: Allocator,
    abs_root: []const u8,
    archive_prefix: []const u8,
    include_logs: bool,
    configured_secrets: []const secrets.Resolved,
    out: *std.ArrayList(closure_tar.Entry),
) !void {
    const Frame = struct { fd: sys.fd_t, arc: []const u8 };
    var stack: std.ArrayList(Frame) = .empty;
    defer {
        for (stack.items) |fr| sys.close(fr.fd);
        stack.deinit(a);
    }
    const root_fd = try fsx.openDir(fsx.cwd, abs_root, false);
    const root_st = try fsx.fstat(root_fd);
    try stack.append(a, .{ .fd = root_fd, .arc = archive_prefix });

    var nb: [sys.path_max:0]u8 = undefined;
    var lbuf: [sys.path_max]u8 = undefined;
    var dent_buf: [64 * 1024]u8 align(8) = undefined;
    const type_flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
    const Inode = struct { dev: u64, ino: u64 };
    var links = std.AutoHashMap(Inode, struct { nlink: u32, names: u32 }).init(a);
    defer links.deinit();

    while (stack.pop()) |dir| {
        defer sys.close(dir.fd);
        const dst = try fsx.fstat(dir.fd);
        if (dst.dev != root_st.dev) return error.ForeignMount;
        try out.append(a, .{
            .path = dir.arc,
            .kind = .dir,
            .mode = dst.perm() & 0o777,
        });
        var it = fsx.DirIter.initBorrowed(dir.fd, &dent_buf);
        while (try it.next()) |e| {
            if (e.name.len == 0 or std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            const c_arc = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir.arc, e.name });
            const st = try fsx.statAtFlags(dir.fd, e.name, type_flags, fsx.type_statx_mask);
            if (st.isDir()) {
                if (st.dev != root_st.dev) return error.ForeignMount;
                const child = try fsx.openDir(dir.fd, e.name, false);
                const cst = fsx.fstat(child) catch |stat_err| {
                    sys.close(child);
                    return stat_err;
                };
                if (cst.dev != st.dev or cst.ino != st.ino) {
                    sys.close(child);
                    return error.PathChanged;
                }
                stack.append(a, .{ .fd = child, .arc = c_arc }) catch |append_err| {
                    sys.close(child);
                    return append_err;
                };
            } else if (st.isLink()) {
                const zn = try sys.z(&nb, e.name);
                const n = try sys.call(linux.readlinkat, .{ dir.fd, zn.ptr, &lbuf, lbuf.len });
                if (n == lbuf.len) return error.NameTooLong;
                try out.append(a, .{
                    .path = c_arc,
                    .kind = .symlink,
                    .mode = 0o777,
                    .link_target = try a.dupe(u8, lbuf[0..n]),
                });
            } else if (st.isReg()) {
                const is_eb_log = isEasyBuildLog(c_arc);
                if (is_eb_log and !include_logs) continue;
                if (is_eb_log and (std.mem.endsWith(u8, e.name, ".gz") or std.mem.endsWith(u8, e.name, ".bz2") or std.mem.endsWith(u8, e.name, ".zst"))) {
                    return error.CompressedLog;
                }
                const rf = try fsx.openRegularNoAtime(dir.fd, e.name, false);
                defer {
                    fsx.adviseDontNeed(rf.fd);
                    sys.close(rf.fd);
                }
                const fst = try fsx.fstat(rf.fd);
                if (fst.dev != root_st.dev) return error.ForeignMount;
                const gop = try links.getOrPut(.{ .dev = fst.dev, .ino = fst.ino });
                if (!gop.found_existing) gop.value_ptr.* = .{ .nlink = fst.nlink, .names = 0 };
                gop.value_ptr.names += 1;
                var data = try fsx.readAll(a, rf.fd, 512 * 1024 * 1024);
                errdefer a.free(data);
                if (is_eb_log) {
                    const scrubbed = try closure_plan.scrubLogBytes(a, data, configured_secrets);
                    a.free(data);
                    data = scrubbed;
                }
                try out.append(a, .{
                    .path = c_arc,
                    .kind = .file,
                    .mode = fst.perm() & 0o777,
                    .data = data,
                });
            }
        }
    }
    var lit = links.iterator();
    while (lit.next()) |kv| {
        if (kv.value_ptr.nlink > 1 and kv.value_ptr.names != kv.value_ptr.nlink) return error.OutsideHardlink;
    }
}

fn isEasyBuildLog(arc_path: []const u8) bool {
    if (!simd.Finder.init("/easybuild/").contains(arc_path)) return false;
    const base = std.fs.path.basename(arc_path);
    return std.mem.startsWith(u8, base, "easybuild-") and
        (std.mem.endsWith(u8, base, ".log") or std.mem.endsWith(u8, base, ".log.gz") or
            std.mem.endsWith(u8, base, ".log.bz2") or std.mem.endsWith(u8, base, ".log.zst"));
}

const ExportResult = struct {
    closure_id: []const u8,
    archive_sha256: []const u8,
    output_path: []const u8,
    sig_path: ?[]const u8 = null,
    format: []const u8,
    module_count: usize,
    entry_count: usize,
    archive_bytes: usize,
    delta_skipped: usize,
};

fn performExport(
    rc: RunCtx,
    requested: []const []const u8,
    out_path: []const u8,
    fmt: config.ClosureFormat,
    target: ?[]const u8,
    have_path: ?[]const u8,
    include_sources: bool,
    include_logs: bool,
    grant_path: ?[]const u8,
    sign_key: ?[]const u8,
    ledger_proof_in: ?[]const u8,
) !ExportResult {
    const a = rc.a;
    const have_doc = try loadHaveFile(a, have_path);
    const plan = try closure_plan.buildPlan(
        a,
        rc.settings,
        rc.prefix,
        requested,
        target,
        have_doc,
        nonEmpty(rc.env.get("EESSI_CVMFS_REPO")),
        rc.env.get("PATH") orelse "/usr/bin:/bin",
        rc.envp,
    );

    if (plan.missing.len > 0) {
        err("export: missing requested/dependency modules: {s}", .{try std.mem.join(a, ", ", plan.missing)});
        return error.MissingModules;
    }
    if (plan.nodes.len == 0 and plan.delta_required.len == 0) {
        err("export: no installed modules matched under {s}", .{rc.prefix});
        return error.EmptyClosure;
    }

    const now_iso = try utcNowIso(a);
    var manifest_grant: ?ManifestGrant = null;
    if (plan.restricted_blocked.len > 0) {
        const gp = grant_path orelse {
            err("export: restricted package(s) ({s}) require a signed --grant FILE", .{try std.mem.join(a, ", ", plan.restricted_blocked)});
            return error.RestrictedPackage;
        };
        const grant_json = try readFileAll(a, gp, 1024 * 1024);
        const allowed = loadAllowedSigners(rc, null) catch |e| {
            err("export: cannot load closure.allowed_signers ({s})", .{@errorName(e)});
            return error.RestrictedPackage;
        };
        const verified = closure_plan.verifyGrant(a, grant_json, allowed, plan.restricted_blocked, now_iso) catch |e| {
            err("export: --grant verification failed ({s})", .{@errorName(e)});
            return error.RestrictedPackage;
        };
        manifest_grant = .{
            .grantee = verified.grantee,
            .expires_at = verified.expires_at,
            .packages = verified.packages,
            .issuer = verified.issuer,
        };
    }

    const configured_secrets: []const secrets.Resolved = if (include_logs and rc.settings.secrets.items.len > 0) blk: {
        var sf: secrets.Failure = .{};
        break :blk secrets.resolve(rc.a, rc.settings.secrets.items, rc.env, rc.envp, .{
            .program = rc.settings.nimvault_program.value,
            .vault = rc.settings.nimvault_vault.value,
        }, &sf) catch |e| {
            err("export: cannot resolve secrets for log scrubbing ({s})", .{@errorName(e)});
            return e;
        };
    } else resolveConfiguredSecrets(rc);

    // Gather all payload entries (excluding manifest which is prepended as entry 0).
    var entries: std.ArrayList(closure_tar.Entry) = .empty;
    var path_seen = std.StringHashMap(void).init(a);

    var m_modules: std.ArrayList(ManifestModule) = .empty;
    var m_trees: std.ArrayList(ManifestTree) = .empty;

    for (plan.trees) |t| {
        try m_trees.append(a, .{
            .eessi_version = t.eessi_version,
            .target = t.target,
            .rel_root = t.rel_root,
        });
        // Preserve .modulerc.lua if present in this tree.
        const mrc_abs = try std.fs.path.join(a, &.{ t.abs_root, "modules", "all", ".modulerc.lua" });
        if (fsx.openRegular(fsx.cwd, mrc_abs, false)) |mf| {
            defer sys.close(mf.fd);
            const data = try fsx.readAll(a, mf.fd, 4 * 1024 * 1024);
            const arc = try std.fmt.allocPrint(a, "{s}/modules/all/.modulerc.lua", .{t.rel_root});
            if (!path_seen.contains(arc)) {
                try path_seen.put(arc, {});
                try entries.append(a, .{ .path = arc, .kind = .file, .mode = mf.stat.perm() & 0o777, .data = data });
            }
        } else |_| {}
    }

    for (plan.nodes) |n| {
        try m_modules.append(a, .{
            .name = n.name,
            .version = n.version,
            .id = n.id,
            .eessi_version = n.eessi_version,
            .target = n.target,
            .rel_tree = n.rel_tree,
            .tree_sha256 = n.tree_sha256,
            .size_bytes = n.size_bytes,
            .file_count = n.file_count,
            .has_binary_prefix_refs = n.has_binary_prefix_refs,
            .elf_files = n.elf_files,
            .text_files = n.text_files,
            .pycache_files = n.pycache_files,
            .symlinks = n.symlinks,
            .max_shebang_len = n.max_shebang_len,
            .deps = n.deps,
        });

        // Software subtree.
        const sw_arc = try std.fmt.allocPrint(a, "{s}/software/{s}/{s}", .{ n.rel_tree, n.name, n.version });
        const sw_st = fsx.statAt(fsx.cwd, n.software_abs, false) catch |e| {
            err("export: cannot read {s} ({s})", .{ n.software_abs, @errorName(e) });
            return e;
        };
        if (!sw_st.isDir() or sw_st.isLink()) return error.SoftwareTreeNotDirectory;
        try collectDirTarEntries(a, n.software_abs, sw_arc, include_logs, configured_secrets, &entries);

        // Primary modulefile under modules/all/<name>/<ver>.lua.
        const mf_arc = try std.fmt.allocPrint(a, "{s}/modules/all/{s}/{s}.lua", .{ n.rel_tree, n.name, n.version });
        if (fsx.openRegular(fsx.cwd, n.modulefile_abs, false)) |mf| {
            defer sys.close(mf.fd);
            const data = try fsx.readAll(a, mf.fd, 16 * 1024 * 1024);
            if (!path_seen.contains(mf_arc)) {
                try path_seen.put(mf_arc, {});
                try entries.append(a, .{ .path = mf_arc, .kind = .file, .mode = mf.stat.perm() & 0o777, .data = data });
            }
        } else |_| {}

        // Category symlinks under modules/<cat>/<name>/<ver>.lua.
        for (n.category_links) |cl| {
            if (!safeRelPath(cl.rel_path)) return error.UnsafePath;
            if (cl.target.len == 0 or std.mem.indexOfScalar(u8, cl.target, 0) != null) return error.UnsafePath;
            const cl_arc = try std.fmt.allocPrint(a, "{s}/modules/{s}", .{ n.rel_tree, cl.rel_path });
            if (!safeRelPath(cl_arc)) return error.UnsafePath;
            // Category links are relative and step up to modules/all. `..` that
            // stays inside the archive is the link Lmod writes; one that leaves
            // the archive is refused. An absolute target must name this prefix.
            if (cl.target[0] == '/') {
                if (!(cl.target.len > rc.prefix.len and std.mem.startsWith(u8, cl.target, rc.prefix) and cl.target[rc.prefix.len] == '/')) return error.UnsafePath;
            }
            closure_tar.validateSymlinkTarget(cl_arc, cl.target, cl.target[0] == '/') catch return error.UnsafePath;
            if (!path_seen.contains(cl_arc)) {
                try path_seen.put(cl_arc, {});
                try entries.append(a, .{ .path = cl_arc, .kind = .symlink, .mode = 0o777, .link_target = cl.target });
            }
        }
    }

    // Optional source tarballs under sources/...
    var included_sources: std.ArrayList([]const u8) = .empty;
    if (include_sources) {
        const prefix_fd = try fsx.openDir(fsx.cwd, rc.prefix, false);
        defer sys.close(prefix_fd);
        for (plan.source_files) |rel| {
            if (!safeRelPath(rel)) return error.UnsafePath;
            if (fsx.openRegular(prefix_fd, rel, false)) |sf| {
                defer sys.close(sf.fd);
                const data = try fsx.readAll(a, sf.fd, 512 * 1024 * 1024);
                if (!path_seen.contains(rel)) {
                    try path_seen.put(rel, {});
                    try entries.append(a, .{ .path = rel, .kind = .file, .mode = sf.stat.perm() & 0o777, .data = data });
                    try included_sources.append(a, rel);
                }
            } else |_| {}
        }
    }

    // Optional `eb-stack` generated easystack + input hashes for `--mode rebuild`.
    var easystack_arc: ?[]const u8 = null;
    if (plan.easystack_yaml) |es_bytes| {
        const es_path = "closure-easystack.yaml";
        if (!path_seen.contains(es_path)) {
            try path_seen.put(es_path, {});
            try entries.append(a, .{ .path = es_path, .kind = .file, .mode = 0o644, .data = es_bytes });
            easystack_arc = es_path;
        }
    }
    if (plan.input_hashes) |h_bytes| {
        const h_path = "closure-input-hashes.txt";
        if (!path_seen.contains(h_path)) {
            try path_seen.put(h_path, {});
            try entries.append(a, .{ .path = h_path, .kind = .file, .mode = 0o644, .data = h_bytes });
        }
    }

    // Deterministic sort of all payload entries before manifest hashing.
    std.mem.sort(closure_tar.Entry, entries.items, {}, struct {
        fn lt(_: void, x: closure_tar.Entry, y: closure_tar.Entry) bool {
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.lt);

    var m_entries: std.ArrayList(ManifestEntry) = .empty;
    for (entries.items) |e| {
        const dhex = entryDigestHex(e);
        const offsets = if (e.kind == .file) try findPrefixOffsets(a, e.data, rc.prefix) else &.{};
        try m_entries.append(a, .{
            .path = e.path,
            .kind = entryKindStr(e.kind),
            .mode = e.mode,
            .size = if (e.kind == .file) e.data.len else 0,
            .sha256 = try a.dupe(u8, &dhex),
            .linkname = e.link_target,
            .prefix_offsets = offsets,
        });
    }

    const closure_id_arr = computeClosureId(m_entries.items);
    const closure_id = try a.dupe(u8, &closure_id_arr);

    const manifest = Manifest{
        .closure_id = closure_id,
        .created_at = now_iso,
        .tool_version = rc.tool_version,
        .source_prefix = rc.prefix,
        .format = config.closureFormatName(fmt),
        .include_sources = include_sources,
        .include_logs = include_logs,
        .used_eb_stack = plan.used_eb_stack,
        .easystack_path = easystack_arc,
        .grant = manifest_grant,
        .trees = m_trees.items,
        .modules = m_modules.items,
        .delta_required = plan.delta_required,
        .eessi_base_refs = plan.eessi_base_refs,
        .external_deps = plan.external_deps,
        .host_warnings = plan.host_warnings,
        .sources = included_sources.items,
        .entries = m_entries.items,
    };
    // An archive every reader would refuse is not written.
    var bad_field: BadField = .{};
    checkManifestPaths(a, manifest, &bad_field) catch |e| {
        if (e == error.UnsafeManifestField) err("export: manifest field {s} {s}", .{ bad_field.name, bad_field.rule });
        return e;
    };

    var m_buf: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(manifest, .{ .whitespace = .indent_2 }, &m_buf.writer);
    try m_buf.writer.writeByte('\n');
    const manifest_bytes = try m_buf.toOwnedSlice();

    // Entry 0 MUST be closure-manifest.json so stream verifiers see metadata first.
    var all_entries: std.ArrayList(closure_tar.Entry) = .empty;
    try all_entries.append(a, .{
        .path = manifest_path,
        .kind = .file,
        .mode = 0o644,
        .data = manifest_bytes,
    });
    try all_entries.appendSlice(a, entries.items);

    const tar_bytes = try closure_tar.writeDeterministicTar(a, all_entries.items);
    const tar_fmt: closure_tar.Format = switch (fmt) {
        .tar => .tar,
        .gz => .gz,
        .zst => .zst,
    };
    const archive_bytes: []u8 = closure_tar.compressBytes(a, tar_bytes, tar_fmt, rc.env.get("PATH") orelse "/usr/bin:/bin", rc.envp) catch |e| {
        err("export: compression failed ({s}); for zst install zstd or pass --format gz", .{@errorName(e)});
        return e;
    };

    if (std.fs.path.dirname(out_path)) |parent| {
        if (parent.len > 0) try atomic.makedirs(parent);
    }
    try writeAtomicFile(a, out_path, archive_bytes, 0o644);
    const archive_sha_arr = sha256Hex(archive_bytes);
    const archive_sha = try a.dupe(u8, &archive_sha_arr);

    // Optional detached SSHSIG signature (`<out_path>.sig`).
    var sig_path: ?[]const u8 = null;
    if (sign_key) |kp| {
        const sp = try std.fmt.allocPrint(a, "{s}.sig", .{out_path});
        const sig_armored = try closure_sig.signWithSshKeygen(
            a,
            kp,
            archive_bytes,
            closure_sig.default_namespace,
            rc.env.get("PATH") orelse "/usr/bin:/bin",
            rc.envp,
        );
        try writeAtomicFile(a, sp, sig_armored, 0o644);
        sig_path = sp;
    }

    // Optional detached ledger proof copy (`<out_path>.ledger-proof.json`).
    if (ledger_proof_in) |lp| {
        const lp_bytes = try readFileAll(a, lp, 4 * 1024 * 1024);
        const dest_lp = try std.fmt.allocPrint(a, "{s}.ledger-proof.json", .{out_path});
        try writeAtomicFile(a, dest_lp, lp_bytes, 0o644);
    }

    return .{
        .closure_id = closure_id,
        .archive_sha256 = archive_sha,
        .output_path = out_path,
        .sig_path = sig_path,
        .format = config.closureFormatName(fmt),
        .module_count = m_modules.items.len,
        .entry_count = m_entries.items.len,
        .archive_bytes = archive_bytes.len,
        .delta_skipped = plan.delta_required.len,
    };
}

fn cmdExport(rc: RunCtx, args: []const []const u8) u8 {
    var out_path: ?[]const u8 = null;
    var fmt = rc.settings.closure_format.value;
    var fmt_explicit = false;
    var target: ?[]const u8 = null;
    var have_path: ?[]const u8 = null;
    var include_sources = rc.settings.closure_include_sources.value;
    var include_logs = rc.settings.closure_include_logs.value;
    var grant_path: ?[]const u8 = null;
    var sign_key: ?[]const u8 = null;
    var ledger_proof: ?[]const u8 = null;
    var json_flag = false;
    var modules: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (optionValue(args, &i, "--output") orelse optionValue(args, &i, "-o")) |v| {
            out_path = v;
        } else if (optionValue(args, &i, "--format")) |v| {
            fmt = config.parseClosureFormat(v) orelse {
                err("export: --format must be zst, gz, or tar", .{});
                return status_refused;
            };
            fmt_explicit = true;
        } else if (optionValue(args, &i, "--target")) |v| {
            target = v;
        } else if (optionValue(args, &i, "--have")) |v| {
            have_path = v;
        } else if (optionValue(args, &i, "--grant")) |v| {
            grant_path = v;
        } else if (optionValue(args, &i, "--sign")) |v| {
            sign_key = v;
        } else if (optionValue(args, &i, "--ledger-proof")) |v| {
            ledger_proof = v;
        } else if (std.mem.eql(u8, x, "--include-sources")) {
            include_sources = true;
        } else if (std.mem.eql(u8, x, "--no-sources")) {
            include_sources = false;
        } else if (std.mem.eql(u8, x, "--include-logs")) {
            include_logs = true;
        } else if (std.mem.eql(u8, x, "--no-logs")) {
            include_logs = false;
        } else if (std.mem.eql(u8, x, "--json")) {
            json_flag = true;
        } else if (isOption(x, "--output") or isOption(x, "-o") or isOption(x, "--format") or isOption(x, "--target") or isOption(x, "--have") or isOption(x, "--grant") or isOption(x, "--sign") or isOption(x, "--ledger-proof")) {
            err("export: {s} needs a value", .{x});
            return status_refused;
        } else if (isHelp(x)) {
            return printActionUsage("export");
        } else if (x.len > 0 and x[0] == '-') {
            err("export: unknown option '{s}'", .{x});
            return status_refused;
        } else {
            modules.append(rc.a, x) catch return oom();
        }
    }

    const op = out_path orelse {
        err("export: --output / -o PATH is required", .{});
        return status_refused;
    };
    if (!fmt_explicit) {
        if (std.mem.endsWith(u8, op, ".tar.gz") or std.mem.endsWith(u8, op, ".tgz")) {
            fmt = .gz;
        } else if (std.mem.endsWith(u8, op, ".tar")) {
            fmt = .tar;
        } else if (std.mem.endsWith(u8, op, ".tar.zst") or std.mem.endsWith(u8, op, ".tzst")) {
            fmt = .zst;
        }
    }

    const res = performExport(rc, modules.items, op, fmt, target, have_path, include_sources, include_logs, grant_path, sign_key, ledger_proof) catch |e| switch (e) {
        error.MissingModules, error.EmptyClosure, error.RestrictedPackage => return status_refused,
        else => {
            err("export: failed ({s})", .{@errorName(e)});
            return status_failed;
        },
    };

    if (json_flag) {
        const Doc = struct {
            schema_version: u32 = jsonout.schema_version,
            kind: []const u8 = "closure-export",
            closure_id: []const u8,
            archive_sha256: []const u8,
            output: []const u8,
            sig: ?[]const u8,
            format: []const u8,
            module_count: usize,
            entry_count: usize,
            archive_bytes: usize,
            delta_skipped: usize,
        };
        jsonout.emit(rc.a, Doc{
            .closure_id = res.closure_id,
            .archive_sha256 = res.archive_sha256,
            .output = res.output_path,
            .sig = res.sig_path,
            .format = res.format,
            .module_count = res.module_count,
            .entry_count = res.entry_count,
            .archive_bytes = res.archive_bytes,
            .delta_skipped = res.delta_skipped,
        });
    } else {
        const line = std.fmt.allocPrint(rc.a, "exported closure {s} -> {s} ({d} modules, {d} entries, {d} bytes, sha256={s})\n", .{
            res.closure_id[0..@min(res.closure_id.len, 16)], res.output_path, res.module_count, res.entry_count, res.archive_bytes, res.archive_sha256,
        }) catch return oom();
        _ = sys.writeAll(1, line) catch {};
    }
    return status_ok;
}

// ------------------------------------------------------------ verify

const VerifiedArchive = struct {
    manifest: Manifest,
    entries: []closure_tar.Entry,
    archive_sha256: []const u8,
    detected_format: []const u8,
    expect_verified: bool = false,
    /// What the caller trusts that covers the whole archive file, and with it
    /// the manifest: "expect" for `--expect` with the SHA-256 of the file,
    /// "signature" for a signature of an allowed signer, "ledger" for a
    /// ledger entry of that SHA-256 under a trusted key. Null when the only
    /// match is on `closure_id`, which covers the payload entries alone.
    manifest_bound_by: ?[]const u8 = null,
    sig_verified: bool = false,
    sig_trusted: bool = false,
    signer: ?[]const u8 = null,
    ledger_verified: bool = false,
    ledger_trusted: bool = false,
    ledger_tree_size: ?u64 = null,
    ledger_root: ?[]const u8 = null,
};

fn verifyArchiveFile(
    rc: RunCtx,
    archive_path: []const u8,
    expect_raw: ?[]const u8,
    sig_override: ?[]const u8,
    allowed_override: ?[]const u8,
    ledger_proof_override: ?[]const u8,
    ledger_pubkey_override: ?[]const u8,
) !VerifiedArchive {
    const a = rc.a;
    const expect_hex: ?[]const u8 = if (expect_raw) |er|
        (try parseExpectDigest(a, er)) orelse return error.InvalidExpectDigest
    else
        null;

    const raw = try readFileAll(a, archive_path, 2 * 1024 * 1024 * 1024);
    const archive_sha_arr = sha256Hex(raw);
    const archive_sha = try a.dupe(u8, &archive_sha_arr);

    const detected = closure_tar.detectFormat(raw);
    const tar_bytes = try closure_tar.decompressBytes(a, raw, 2 * 1024 * 1024 * 1024);
    const entries = try closure_tar.parseTar(a, tar_bytes, .{});

    if (entries.len == 0 or !std.mem.eql(u8, entries[0].path, manifest_path) or entries[0].kind != .file) {
        return error.MissingManifest;
    }

    const parsed = std.json.parseFromSlice(Manifest, a, entries[0].data, .{ .ignore_unknown_fields = true }) catch return error.InvalidManifest;
    const manifest = parsed.value;
    if (manifest.schema_version != 1 or !std.mem.eql(u8, manifest.kind, "eb-local-closure-manifest")) {
        return error.InvalidManifest;
    }
    // Path fields are checked before any command joins one into a path.
    var bad: BadField = .{};
    checkManifestPaths(a, manifest, &bad) catch |e| {
        if (e == error.UnsafeManifestField) err("manifest field {s} {s}", .{ bad.name, bad.rule });
        return e;
    };

    // Verify exact 1:1 correspondence and SHA-256 of every archived entry.
    const payload_entries = entries[1..];
    if (payload_entries.len != manifest.entries.len) {
        return error.ManifestEntryCountMismatch;
    }
    for (payload_entries, manifest.entries) |actual, expected| {
        if (!std.mem.eql(u8, actual.path, expected.path)) return error.ManifestPathMismatch;
        if (!std.mem.eql(u8, entryKindStr(actual.kind), expected.kind)) return error.ManifestKindMismatch;
        if ((actual.mode & 0o7000) != 0 or (expected.mode & 0o7000) != 0) return error.ManifestModeMismatch;
        if ((actual.mode & 0o7777) != (expected.mode & 0o7777)) return error.ManifestModeMismatch;
        const got_link = switch (actual.kind) {
            .symlink, .hardlink => actual.link_target,
            else => "",
        };
        if (!std.mem.eql(u8, got_link, expected.linkname)) return error.ManifestLinkMismatch;
        if (actual.kind == .file and actual.data.len != expected.size) return error.ManifestSizeMismatch;
        const got_hex = entryDigestHex(actual);
        if (!std.mem.eql(u8, &got_hex, expected.sha256)) return error.ManifestDigestMismatch;
    }
    const recomputed_id = computeClosureId(manifest.entries);
    if (!std.mem.eql(u8, &recomputed_id, manifest.closure_id)) {
        return error.ClosureIdMismatch;
    }

    // Verify optional --expect sha256:ID against either closure_id or
    // archive_sha256. The SHA-256 of the file is asked first: it covers the
    // manifest, which closure_id does not.
    var expect_verified = false;
    var expect_archive = false;
    if (expect_hex) |exp| {
        if (std.mem.eql(u8, exp, archive_sha)) {
            expect_verified = true;
            expect_archive = true;
        } else if (std.mem.eql(u8, exp, manifest.closure_id)) {
            expect_verified = true;
        } else {
            return error.ExpectDigestMismatch;
        }
    }

    // Verify SSHSIG detached signature when provided or required by allowed_signers.
    const allowed = try loadAllowedSigners(rc, allowed_override);
    var sig_path = sig_override;
    if (sig_path == null) {
        const default_sp = try std.fmt.allocPrint(a, "{s}.sig", .{archive_path});
        if (fsx.statAt(fsx.cwd, default_sp, true)) |_| {
            sig_path = default_sp;
        } else |_| {}
    }

    var sig_verified = false;
    var sig_trusted = false;
    var signer: ?[]const u8 = null;
    if (sig_path) |sp| {
        const armored = try readFileAll(a, sp, 1024 * 1024);
        if (allowed.len > 0) {
            const matched = try closure_sig.verifyAllowed(a, armored, raw, closure_sig.default_namespace, allowed);
            signer = matched.principal;
            sig_verified = true;
            sig_trusted = true;
        } else {
            _ = try closure_sig.verifySshSig(a, armored, raw, closure_sig.default_namespace);
            signer = "(self-verified key; no allowed_signers)";
            sig_verified = true;
        }
    } else if (allowed.len > 0) {
        return error.MissingRequiredSignature;
    }

    // Verify optional eb-stack RFC 9162 Merkle ledger proof.
    const ledger_pks = try loadLedgerPubkeys(rc, ledger_pubkey_override);
    var lp_path = ledger_proof_override;
    if (lp_path == null) {
        const default_lp = try std.fmt.allocPrint(a, "{s}.ledger-proof.json", .{archive_path});
        if (fsx.statAt(fsx.cwd, default_lp, true)) |_| {
            lp_path = default_lp;
        } else |_| {}
    }

    var ledger_verified = false;
    var ledger_trusted = false;
    var ledger_on_archive = false;
    var ledger_tree_size: ?u64 = null;
    var ledger_root: ?[]const u8 = null;
    if (lp_path) |lpp| {
        const lp_json = try readFileAll(a, lpp, 4 * 1024 * 1024);
        var matched_ledger: ?closure_ledger.VerifiedLedger = null;
        if (ledger_pks.len > 0) {
            for (ledger_pks) |pk| {
                if (closure_ledger.verifyProofPacketJson(a, lp_json, pk, archive_sha, "archive_sha256")) |v| {
                    matched_ledger = v;
                    ledger_on_archive = true;
                    break;
                } else |_| {}
                if (closure_ledger.verifyProofPacketJson(a, lp_json, pk, manifest.closure_id, "closure_id")) |v| {
                    matched_ledger = v;
                    break;
                } else |_| {}
            }
            if (matched_ledger == null) return error.InvalidLedgerProof;
            ledger_trusted = true;
        } else {
            // Self-verify using the public key embedded in the signed head.
            const pkt = std.json.parseFromSlice(closure_ledger.ProofPacket, a, lp_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidLedgerProof;
            const pk = closure_ledger.parsePublicKey(a, pkt.value.head.public_key) catch return error.InvalidLedgerProof;
            if (closure_ledger.verifyProofPacketJson(a, lp_json, pk, archive_sha, "archive_sha256")) |v| {
                matched_ledger = v;
                ledger_on_archive = true;
            } else |_| {
                matched_ledger = closure_ledger.verifyProofPacketJson(a, lp_json, pk, manifest.closure_id, "closure_id") catch return error.InvalidLedgerProof;
            }
        }
        const v_opt = matched_ledger.?;
        ledger_verified = ledger_trusted;
        ledger_tree_size = v_opt.head_size;
        ledger_root = v_opt.head_root;
    } else if (ledger_pks.len > 0) {
        return error.MissingRequiredLedgerProof;
    }

    return .{
        .manifest = manifest,
        .entries = entries,
        .archive_sha256 = archive_sha,
        .detected_format = @tagName(detected),
        .expect_verified = expect_verified,
        .manifest_bound_by = if (expect_archive)
            "expect"
        else if (sig_trusted)
            "signature"
        else if (ledger_trusted and ledger_on_archive)
            "ledger"
        else
            null,
        .sig_verified = sig_verified,
        .sig_trusted = sig_trusted,
        .signer = signer,
        .ledger_verified = ledger_verified,
        .ledger_trusted = ledger_trusted,
        .ledger_tree_size = ledger_tree_size,
        .ledger_root = ledger_root,
    };
}

/// Say so when an archive passed the trust gate on `closure_id` alone. That
/// digest covers the payload entries; the manifest beside them (module
/// names, the source prefix, the paths import asks for) can differ between
/// two archives of one id, so the note names the digest that accepts this
/// file and no other.
fn noteUnboundManifest(action: []const u8, v: VerifiedArchive) void {
    if (v.manifest_bound_by != null) return;
    cli.err("eb-local: closure: note: {s}: the closure_id covers the payload entries, not the manifest; --expect sha256:{s} accepts this archive file only\n", .{ action, v.archive_sha256 });
}

fn verifyInstalledClosures(rc: RunCtx, filter_id: ?[]const u8, json_flag: bool) u8 {
    const a = rc.a;
    const dir = std.fs.path.join(a, &.{ rc.prefix, ".eb-local", "closures" }) catch return oom();
    var receipts: std.ArrayList(Receipt) = .empty;
    // A receipt whose tree or module names could leave the prefix is not read
    // further, and the verification fails on it.
    var unsafe_receipt: ?[]const u8 = null;
    if (fsx.openDir(fsx.cwd, dir, false)) |dfd| {
        defer sys.close(dfd);
        var dent_buf: [64 * 1024]u8 align(8) = undefined;
        var it = fsx.DirIter.initBorrowed(dfd, &dent_buf);
        while (it.next() catch return status_failed) |e| {
            if (!std.mem.endsWith(u8, e.name, ".json")) continue;
            const f = fsx.openRegularNoAtime(dfd, e.name, false) catch continue;
            defer {
                fsx.adviseDontNeed(f.fd);
                sys.close(f.fd);
            }
            const raw = fsx.readAll(a, f.fd, 4 * 1024 * 1024) catch continue;
            const parsed = std.json.parseFromSlice(Receipt, a, raw, .{ .ignore_unknown_fields = true }) catch continue;
            const rec = parsed.value;
            if (filter_id) |fid| {
                const clean = if (fid.len > 7 and std.ascii.eqlIgnoreCase(fid[0..7], "sha256:")) fid[7..] else fid;
                if (clean.len != rec.closure_id.len or !std.mem.eql(u8, rec.closure_id, clean)) continue;
            }
            if (!receiptPathsSafe(rec)) {
                unsafe_receipt = a.dupe(u8, e.name) catch return oom();
                continue;
            }
            receipts.append(a, rec) catch return oom();
        }
    } else |_| {}

    if (unsafe_receipt) |name| {
        if (json_flag) {
            const FailDoc = struct {
                schema_version: u32 = jsonout.schema_version,
                kind: []const u8 = "closure-verify",
                ok: bool = false,
                archive: []const u8,
                installed: bool = true,
                error_code: []const u8,
            };
            jsonout.emit(a, FailDoc{ .archive = filter_id orelse rc.prefix, .error_code = "UnsafeReceiptField" });
        } else {
            err("verify: receipt {s}/{s} names a tree or module that is not a path below the prefix", .{ dir, name });
        }
        return status_failed;
    }

    if (receipts.items.len == 0) {
        const err_code = "NoMatchingReceipt";
        if (json_flag) {
            const FailDoc = struct {
                schema_version: u32 = jsonout.schema_version,
                kind: []const u8 = "closure-verify",
                ok: bool = false,
                archive: []const u8,
                installed: bool = true,
                error_code: []const u8,
            };
            jsonout.emit(a, FailDoc{ .archive = filter_id orelse rc.prefix, .error_code = err_code });
        } else {
            err("verify: no imported closure receipts matched under {s}", .{rc.prefix});
        }
        return status_failed;
    }

    const discovered = closure_plan.discoverTrees(a, rc.prefix) catch &.{};
    var total_modules: usize = 0;
    var total_elfs: usize = 0;
    var first_id: []const u8 = receipts.items[0].closure_id;
    var fail_code: ?[]const u8 = null;

    for (receipts.items) |rec| {
        first_id = rec.closure_id;
        for (rec.modules) |mod_id| {
            const slash = std.mem.indexOfScalar(u8, mod_id, '/') orelse continue;
            const name = mod_id[0..slash];
            const ver = mod_id[slash + 1 ..];
            var found_sw: ?[]const u8 = null;
            var found_mf = false;
            if (rec.trees.len > 0) {
                for (rec.trees) |t| {
                    const sw = std.fmt.allocPrint(a, "{s}/{s}/software/{s}/{s}", .{ rc.prefix, t.rel_root, name, ver }) catch return oom();
                    const mf = std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}/{s}.lua", .{ rc.prefix, t.rel_root, name, ver }) catch return oom();
                    const sw_ok = if (fsx.statAt(fsx.cwd, sw, false)) |st| st.isDir() else |_| false;
                    const mf_ok = if (fsx.statAt(fsx.cwd, mf, false)) |st| st.isReg() else |_| false;
                    if (sw_ok and mf_ok) {
                        found_sw = sw;
                        found_mf = true;
                        break;
                    }
                }
            } else {
                for (discovered) |t| {
                    const sw = std.fmt.allocPrint(a, "{s}/software/{s}/{s}", .{ t.abs_root, name, ver }) catch return oom();
                    const mf = std.fmt.allocPrint(a, "{s}/modules/all/{s}/{s}.lua", .{ t.abs_root, name, ver }) catch return oom();
                    const sw_ok = if (fsx.statAt(fsx.cwd, sw, false)) |st| st.isDir() else |_| false;
                    const mf_ok = if (fsx.statAt(fsx.cwd, mf, false)) |st| st.isReg() else |_| false;
                    if (sw_ok and mf_ok) {
                        found_sw = sw;
                        found_mf = true;
                        break;
                    }
                }
            }
            if (!found_mf or found_sw == null) {
                fail_code = "InstalledModuleMissing";
                break;
            }
            const checked = auditStagedElfs(a, found_sw.?, rec.source_prefix, rec.dest_prefix) catch |e| {
                fail_code = @errorName(e);
                break;
            };
            total_elfs += checked;
            total_modules += 1;
        }
        if (fail_code != null) break;
    }

    if (fail_code) |fc| {
        if (json_flag) {
            const FailDoc = struct {
                schema_version: u32 = jsonout.schema_version,
                kind: []const u8 = "closure-verify",
                ok: bool = false,
                archive: []const u8,
                installed: bool = true,
                closure_id: []const u8,
                error_code: []const u8,
            };
            jsonout.emit(a, FailDoc{
                .archive = filter_id orelse rc.prefix,
                .closure_id = first_id,
                .error_code = fc,
            });
        } else {
            err("verify: FAILED for installed closure {s} ({s})", .{ first_id[0..@min(first_id.len, 16)], fc });
        }
        return status_failed;
    }

    if (json_flag) {
        const OkInstalledDoc = struct {
            schema_version: u32 = jsonout.schema_version,
            kind: []const u8 = "closure-verify",
            ok: bool = true,
            archive: []const u8,
            installed: bool = true,
            closure_id: []const u8,
            module_count: usize,
            installed_receipts: usize,
            elfs_checked: usize,
        };
        jsonout.emit(a, OkInstalledDoc{
            .archive = filter_id orelse rc.prefix,
            .closure_id = first_id,
            .module_count = total_modules,
            .installed_receipts = receipts.items.len,
            .elfs_checked = total_elfs,
        });
    } else {
        const msg = std.fmt.allocPrint(a, "OK: verified {d} installed closure(s) in {s} (modules={d}, elfs_checked={d})\n", .{
            receipts.items.len, rc.prefix, total_modules, total_elfs,
        }) catch return oom();
        _ = sys.writeAll(1, msg) catch {};
    }
    return status_ok;
}

fn cmdVerify(rc: RunCtx, args: []const []const u8) u8 {
    var archive: ?[]const u8 = null;
    var installed_flag = false;
    var expect_raw: ?[]const u8 = null;
    var sig_path: ?[]const u8 = null;
    var allowed_path: ?[]const u8 = null;
    var ledger_proof: ?[]const u8 = null;
    var ledger_pubkey: ?[]const u8 = null;
    var json_flag = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (optionValue(args, &i, "--expect")) |v| {
            expect_raw = v;
        } else if (optionValue(args, &i, "--sig")) |v| {
            sig_path = v;
        } else if (optionValue(args, &i, "--allowed-signers")) |v| {
            allowed_path = v;
        } else if (optionValue(args, &i, "--ledger-proof")) |v| {
            ledger_proof = v;
        } else if (optionValue(args, &i, "--ledger-pubkey")) |v| {
            ledger_pubkey = v;
        } else if (std.mem.eql(u8, x, "--installed")) {
            installed_flag = true;
        } else if (std.mem.eql(u8, x, "--json")) {
            json_flag = true;
        } else if (isHelp(x)) {
            return printActionUsage("verify");
        } else if (x.len > 0 and x[0] == '-') {
            err("verify: unknown option '{s}'", .{x});
            return status_refused;
        } else if (archive == null) {
            archive = x;
        } else {
            err("verify: expected at most one archive path or closure id", .{});
            return status_refused;
        }
    }

    if (installed_flag or archive == null) {
        return verifyInstalledClosures(rc, archive, json_flag);
    }

    const arch = archive.?;
    // If the positional argument is not a file on disk and looks like a receipt ID, recheck installed closures.
    const exists_on_disk = if (fsx.statAt(fsx.cwd, arch, true)) |_| true else |_| false;
    if (!exists_on_disk and expect_raw == null and sig_path == null and ledger_proof == null) {
        const clean = if (arch.len > 7 and std.ascii.eqlIgnoreCase(arch[0..7], "sha256:")) arch[7..] else arch;
        var all_hex = clean.len >= 8 and clean.len <= 64;
        for (clean) |c| {
            if (!std.ascii.isHex(c)) {
                all_hex = false;
                break;
            }
        }
        if (all_hex) {
            return verifyInstalledClosures(rc, arch, json_flag);
        }
    }

    const res = verifyArchiveFile(rc, arch, expect_raw, sig_path, allowed_path, ledger_proof, ledger_pubkey) catch |e| {
        if (json_flag) {
            const FailDoc = struct {
                schema_version: u32 = jsonout.schema_version,
                kind: []const u8 = "closure-verify",
                ok: bool = false,
                archive: []const u8,
                error_code: []const u8,
            };
            jsonout.emit(rc.a, FailDoc{ .archive = arch, .error_code = @errorName(e) });
        } else {
            err("verify: FAILED for {s} ({s})", .{ arch, @errorName(e) });
        }
        return status_failed;
    };

    if (json_flag) {
        const OkDoc = struct {
            schema_version: u32 = jsonout.schema_version,
            kind: []const u8 = "closure-verify",
            ok: bool = true,
            archive: []const u8,
            format: []const u8,
            closure_id: []const u8,
            archive_sha256: []const u8,
            source_prefix: []const u8,
            module_count: usize,
            entry_count: usize,
            expect_verified: bool,
            manifest_bound_by: ?[]const u8,
            sig_verified: bool,
            signer: ?[]const u8,
            ledger_verified: bool,
            ledger_tree_size: ?u64,
            ledger_root: ?[]const u8,
        };
        jsonout.emit(rc.a, OkDoc{
            .archive = arch,
            .format = res.detected_format,
            .closure_id = res.manifest.closure_id,
            .archive_sha256 = res.archive_sha256,
            .source_prefix = res.manifest.source_prefix,
            .module_count = res.manifest.modules.len,
            .entry_count = res.manifest.entries.len,
            .expect_verified = res.expect_verified,
            .manifest_bound_by = res.manifest_bound_by,
            .sig_verified = res.sig_verified,
            .signer = res.signer,
            .ledger_verified = res.ledger_verified,
            .ledger_tree_size = res.ledger_tree_size,
            .ledger_root = res.ledger_root,
        });
    } else {
        const msg = std.fmt.allocPrint(rc.a, "OK: {s} closure_id={s} modules={d} entries={d} expect={s} sig={s} ledger={s} manifest={s}\n", .{
            arch,
            res.manifest.closure_id[0..@min(res.manifest.closure_id.len, 16)],
            res.manifest.modules.len,
            res.manifest.entries.len,
            if (res.expect_verified) "matched" else "none",
            if (res.sig_verified) (res.signer orelse "verified") else "unsigned",
            if (res.ledger_verified) "verified" else "none",
            res.manifest_bound_by orelse "unbound",
        }) catch return oom();
        _ = sys.writeAll(1, msg) catch {};
    }
    return status_ok;
}

// ------------------------------------------------------------ import

fn categoryTargetOk(link_path: []const u8, target: []const u8) bool {
    if (target.len == 0 or target[0] == '/' or std.mem.indexOfScalar(u8, target, 0) != null) return false;
    const slash = std.mem.lastIndexOfScalar(u8, link_path, '/') orelse return false;
    var comps: [64][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, link_path[0..slash], '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..") or n == comps.len) return false;
        comps[n] = seg;
        n += 1;
    }
    it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (n == 0) return false;
            n -= 1;
            continue;
        }
        if (n == comps.len) return false;
        comps[n] = seg;
        n += 1;
    }
    var i: usize = 0;
    while (i + 1 < n) : (i += 1) {
        if (std.mem.eql(u8, comps[i], "modules") and std.mem.eql(u8, comps[i + 1], "all")) return true;
    }
    return false;
}

fn openNoFollow(root: sys.fd_t, rel: []const u8) !sys.fd_t {
    try closure_tar.validateArchivePath(rel);
    var cur = root;
    var owned = false;
    errdefer if (owned) sys.close(cur);
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        const next = try fsx.openDir(cur, seg, false);
        if (owned) sys.close(cur);
        cur = next;
        owned = true;
    }
    return cur;
}

fn chmodGroup(fd: sys.fd_t, gid: u32, dir: bool) void {
    const st = fsx.fstat(fd) catch return;
    if (!dir and st.nlink > 1) return;
    _ = linux.fchown(fd, std.math.maxInt(u32), gid);
    const owner_bits = (st.perm() >> 6) & 0o7;
    var new_mode: u32 = (st.perm() & 0o777) | (owner_bits << 3);
    if (dir) new_mode |= 0o2050;
    new_mode &= ~@as(u32, 0o002);
    _ = linux.fchmod(fd, new_mode);
}

fn chmodTree(fd: sys.fd_t, gid: u32, depth: u32) void {
    if (depth > 64) return;
    chmodGroup(fd, gid, true);
    var dent_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dent_buf);
    while (it.next() catch return) |e| {
        if (e.name.len == 0 or std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
        const st = fsx.statAt(fd, e.name, false) catch return;
        if (st.isLink()) continue;
        if (st.isDir()) {
            const child = fsx.openDir(fd, e.name, false) catch return;
            chmodTree(child, gid, depth + 1);
            sys.close(child);
        } else if (st.isReg()) {
            const f = fsx.openRegular(fd, e.name, false) catch return;
            chmodGroup(f.fd, gid, false);
            sys.close(f.fd);
        }
    }
}

/// `fchown` and `fchmod` every inode under `rel`, opened one component at a
/// time from `root` with `O_NOFOLLOW`. A symlink, `..`, or a path that leaves
/// `root` is left untouched. Other-write bits from the archive are cleared.
fn ensureGroupPermsFrom(root: sys.fd_t, rel: []const u8, gid: u32) void {
    closure_tar.validateArchivePath(rel) catch return;
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/');
    const parent_rel = if (slash) |k| rel[0..k] else "";
    const base = if (slash) |k| rel[k + 1 ..] else rel;
    var parent = root;
    var owned = false;
    defer if (owned) sys.close(parent);
    if (parent_rel.len > 0) {
        var it = std.mem.splitScalar(u8, parent_rel, '/');
        while (it.next()) |seg| {
            const next = fsx.openDir(parent, seg, false) catch return;
            if (owned) sys.close(parent);
            parent = next;
            owned = true;
        }
    }
    if (fsx.openDir(parent, base, false)) |dfd| {
        chmodTree(dfd, gid, 0);
        sys.close(dfd);
        return;
    } else |_| {}
    if (fsx.openRegular(parent, base, false)) |f| {
        chmodGroup(f.fd, gid, false);
        sys.close(f.fd);
    } else |_| {}
}

fn ensureGroupPerms(path: []const u8, gid: u32) void {
    const parent_path = std.fs.path.dirname(path) orelse return;
    const base = std.fs.path.basename(path);
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return;
    const parent = fsx.openDir(fsx.cwd, parent_path, false) catch return;
    defer sys.close(parent);
    ensureGroupPermsFrom(parent, base, gid);
}

fn checkDeltaRequirements(a: Allocator, dest_prefix: []const u8, reqs: []const closure_plan.DeltaReq) !void {
    for (reqs) |req| {
        const slash = std.mem.indexOfScalar(u8, req.module, '/') orelse return error.DeltaMissing;
        const name = req.module[0..slash];
        const ver = req.module[slash + 1 ..];
        const rel_tree = if (req.rel_tree.len > 0)
            req.rel_tree
        else
            try std.fmt.allocPrint(a, "versions/{s}/software/linux/{s}", .{ req.eessi_version, req.target });
        const sw = try std.fmt.allocPrint(a, "{s}/{s}/software/{s}/{s}", .{
            dest_prefix, rel_tree, name, ver,
        });
        const mf = try std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}/{s}.lua", .{
            dest_prefix, rel_tree, name, ver,
        });
        var tb: u64 = 0;
        var tf: usize = 0;
        const got = closure_plan.hashModuleTreeNormalized(a, sw, mf, dest_prefix, &tb, &tf) catch return error.DeltaMissing;
        if (!std.mem.eql(u8, &got, req.tree_sha256)) {
            err("import: delta prerequisite {s} [{s}/{s}] missing or digest mismatch in {s}", .{
                req.module, req.eessi_version, req.target, dest_prefix,
            });
            return error.DeltaMissing;
        }
    }
}

fn auditStagedElfs(a: Allocator, stage_root: []const u8, source_prefix: []const u8, dest_prefix: []const u8) !usize {
    const host_machine = elfcheck.hostMachine();
    var checked: usize = 0;
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(a);
    try stack.append(a, stage_root);

    while (stack.pop()) |dir| {
        const dfd = fsx.openDir(fsx.cwd, dir, false) catch return error.ElfCheckFailed;
        defer sys.close(dfd);
        var it = try fsx.DirIter.init(a, dfd);
        defer it.deinit(a);
        while (try it.next()) |e| {
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            const child = try std.fs.path.join(a, &.{ dir, e.name });
            const st = fsx.statAt(dfd, e.name, false) catch return error.ElfCheckFailed;
            if (st.isLink()) {
                var lbuf: [sys.path_max]u8 = undefined;
                var nb: [sys.path_max:0]u8 = undefined;
                const zn = sys.z(&nb, e.name) catch return error.UnsafePath;
                const nread = sys.call(linux.readlinkat, .{ dfd, zn.ptr, &lbuf, lbuf.len }) catch return error.UnsafePath;
                if (nread == lbuf.len) return error.NameTooLong;
                const target = lbuf[0..nread];
                if (!std.mem.startsWith(u8, child, stage_root) or child.len <= stage_root.len or child[stage_root.len] != '/') return error.UnsafePath;
                closure_tar.validateSymlinkTarget(child[stage_root.len + 1 ..], target, false) catch return error.UnsafePath;
                continue;
            }
            if (st.isDir()) {
                try stack.append(a, child);
                continue;
            }
            if (!st.isReg() or st.size < 64) continue;
            const rf = fsx.openRegular(dfd, e.name, false) catch return error.ElfCheckFailed;
            defer sys.close(rf.fd);
            var hdr: [4]u8 = undefined;
            const n = sys.read(rf.fd, &hdr) catch continue;
            if (n < 4 or !std.mem.eql(u8, &hdr, "\x7fELF")) continue;
            _ = linux.lseek(rf.fd, 0, linux.SEEK.SET);
            const info = elfcheck.parse(a, rf.fd) catch |pe| {
                err("import: post-relocation ELF check failed on {s} ({s})", .{ child, @errorName(pe) });
                return error.ElfCheckFailed;
            };
            checked += 1;
            if (info.machine != host_machine and info.machine != 0) {
                // Cross-arch closures may be imported onto shared storage; warn only.
                cli.err("eb-local: closure: note: {s} targets {s} (host {s})\n", .{
                    child, elfcheck.machineName(info.machine), elfcheck.machineName(host_machine),
                });
            }
            // Verify no stale source_prefix remains in RPATH/RUNPATH when prefixes differ.
            if (!std.mem.eql(u8, source_prefix, dest_prefix)) {
                for ([_]?[]const u8{ info.runpath, info.rpath }) |rp_opt| {
                    if (rp_opt) |rp| {
                        if (std.mem.indexOf(u8, rp, source_prefix) != null) {
                            err("import: stale source prefix remained in ELF RUNPATH/RPATH of {s}", .{child});
                            return error.StaleElfPrefix;
                        }
                    }
                }
            }
        }
    }
    return checked;
}

/// The directory an import makes its stage directory in.
const Staging = struct {
    /// Open on that directory for as long as the import runs.
    fd: sys.fd_t,
    /// The path it was opened by. The names above it can change while the
    /// import runs; `fd` cannot.
    path: []const u8,
    /// The directory to remove afterwards, when this import made it.
    made: ?[]const u8 = null,

    fn close(self: Staging) void {
        sys.close(self.fd);
        if (self.made) |p| sys.unlinkat(fsx.cwd, p, linux.AT.REMOVEDIR) catch {};
    }
};

/// True when `fd` is a directory the caller owns that neither its group nor
/// others can write: nobody else can rename, remove or add a name in it.
fn ownedAndPrivate(fd: sys.fd_t) bool {
    const st = fsx.fstat(fd) catch return false;
    return st.isDir() and st.uid == linux.getuid() and st.mode & 0o022 == 0;
}

/// Open the directory under `meta_dir` (`<prefix>/.eb-local`) that holds the
/// stage directories of the caller. It is `staging`, made 0700, when the
/// caller owns it and nobody else can write it. A `staging` of another
/// member of the project, or one its group can write, is left alone and a
/// fresh 0700 `staging-UID-RANDOM` beside it is used for this import and
/// removed after it. A stage directory in a directory others write can be
/// renamed away and replaced between two steps of the import.
fn openStaging(a: Allocator, meta_dir: []const u8) !Staging {
    const shared = try std.fs.path.join(a, &.{ meta_dir, "staging" });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(linux.AT.FDCWD, (try sys.z(&zb, shared)).ptr, 0o700);
    if (fsx.openDir(fsx.cwd, shared, false)) |fd| {
        if (ownedAndPrivate(fd)) {
            errdefer sys.close(fd);
            return .{ .fd = fd, .path = shared };
        }
        sys.close(fd);
    } else |_| {}
    const own = try fsx.mkdtemp(a, meta_dir, try std.fmt.allocPrint(a, "staging-{d}-", .{linux.getuid()}));
    errdefer sys.unlinkat(fsx.cwd, own, linux.AT.REMOVEDIR) catch {};
    const fd = try fsx.openDir(fsx.cwd, own, false);
    errdefer sys.close(fd);
    if (!ownedAndPrivate(fd)) {
        err("import: {s} is not a directory only the caller can write", .{own});
        return error.StagingNotPrivate;
    }
    return .{ .fd = fd, .path = own, .made = own };
}

/// Open `tmp` for the stage directory of a rebuild. `eb` reads the recipe
/// and the sources by path for as long as it runs, so the directory that
/// holds the stage directory must keep others from renaming it: the caller
/// owns it and nobody else writes it, or it is sticky, as `/tmp` is.
fn openRebuildStaging(a: Allocator, tmp: []const u8) !Staging {
    _ = a;
    const fd = fsx.openDir(fsx.cwd, tmp, true) catch |e| {
        err("import --mode rebuild: cannot open the temporary directory {s}: {s}", .{ tmp, sys.describe(e) });
        return e;
    };
    errdefer sys.close(fd);
    const st = try fsx.fstat(fd);
    if (!ownedAndPrivate(fd) and st.mode & 0o1000 == 0) {
        err("import --mode rebuild: {s} is writable by others and not sticky; set TMPDIR to a directory only you can write", .{tmp});
        return error.StagingNotPrivate;
    }
    return .{ .fd = fd, .path = tmp };
}

/// Fail unless `path` still names the directory open as `fd`. The stage
/// directory has a random name in a directory only the caller reads and
/// writes, so a `staging` renamed away or replaced leaves `path` naming
/// nothing; this check is made before each step that takes the path.
fn stageUnchanged(fd: sys.fd_t, path: []const u8) !void {
    const held = try fsx.fstat(fd);
    const named: ?fsx.Stat = fsx.statAt(fsx.cwd, path, false) catch null;
    if (named == null or named.?.dev != held.dev or named.?.ino != held.ino) {
        err("import: the stage directory {s} was replaced while the import ran", .{path});
        return error.StageDirectoryReplaced;
    }
}

/// Read the regular file `rel` below the stage directory open as
/// `stage_fd`. Every component is opened relative to the one before it with
/// `O_NOFOLLOW`, so the bytes come from a file of the stage directory and
/// never from the target of a symbolic link an archive planted in it.
fn readStagedFile(a: Allocator, stage_fd: sys.fd_t, rel: []const u8, limit: usize) ![]u8 {
    try closure_tar.validateArchivePath(rel);
    var cur = stage_fd;
    var owned = false;
    defer if (owned) sys.close(cur);
    var base = rel;
    if (std.mem.lastIndexOfScalar(u8, rel, '/')) |slash| {
        base = rel[slash + 1 ..];
        var it = std.mem.splitScalar(u8, rel[0..slash], '/');
        while (it.next()) |seg| {
            const next = try fsx.openDir(cur, seg, false);
            if (owned) sys.close(cur);
            cur = next;
            owned = true;
        }
    }
    const f = try fsx.openRegular(cur, base, false);
    defer sys.close(f.fd);
    return try fsx.readAll(a, f.fd, limit);
}

const ImportOutcome = struct {
    closure_id: []const u8,
    dest_prefix: []const u8,
    mode_used: []const u8,
    imported: []const []const u8,
    skipped: []const []const u8,
    relocated_files: usize = 0,
    pycache_removed: usize = 0,
    elfs_checked: usize = 0,
    dry_run: bool = false,
};

fn performImport(
    rc: RunCtx,
    archive_path: []const u8,
    dest_prefix: []const u8,
    is_project_dest: bool,
    mode_req: config.ClosureMode,
    expect_raw: ?[]const u8,
    sig_path: ?[]const u8,
    allowed_path: ?[]const u8,
    ledger_proof: ?[]const u8,
    ledger_pubkey: ?[]const u8,
    force: bool,
    dry_run: bool,
    skip_elfcheck: bool,
) !ImportOutcome {
    const a = rc.a;
    const verified = try verifyArchiveFile(rc, archive_path, expect_raw, sig_path, allowed_path, ledger_proof, ledger_pubkey);
    const manifest = verified.manifest;

    // #486 trust invariant: every import requires --expect sha256:ID, a signature
    // verified against allowed_signers, or a ledger proof verified against ledger_pubkeys.
    if (!verified.expect_verified and !verified.sig_trusted and !verified.ledger_trusted) {
        err("import: refusing unverified archive; pass --expect sha256:{s} or configure --allowed-signers / --ledger-pubkey", .{manifest.closure_id});
        return error.UnverifiedImport;
    }
    noteUnboundManifest("import", verified);

    try checkDeltaRequirements(a, dest_prefix, manifest.delta_required);

    // Verify external RUNPATH/RPATH dependencies exist at the destination.
    if (!force) {
        for (manifest.external_deps) |ext| {
            if (fsx.statAt(fsx.cwd, ext.path, true)) |_| {} else |_| {
                err("import: required external path {s} (from {s}:{s}) does not exist at destination (pass --force to override)", .{
                    ext.path, ext.module, ext.file,
                });
                return error.MissingExternalDep;
            }
        }
    }

    // Determine effective relocation mode.
    const same_prefix = std.mem.eql(u8, manifest.source_prefix, dest_prefix);
    var any_bin_refs = false;
    for (manifest.modules) |m| {
        if (m.has_binary_prefix_refs) any_bin_refs = true;
    }

    var effective_mode: []const u8 = "direct";
    if (!same_prefix) {
        switch (mode_req) {
            .rebuild => effective_mode = "rebuild",
            .rewrite => {
                if (any_bin_refs and dest_prefix.len > manifest.source_prefix.len) {
                    err("import: destination prefix ({d} B) is longer than source prefix ({d} B) and archive contains ELF binary prefix refs; use --mode rebuild or `eb-local closure exec`", .{
                        dest_prefix.len, manifest.source_prefix.len,
                    });
                    return error.PrefixTooLongForRewrite;
                }
                effective_mode = "rewrite";
            },
            .auto => {
                if (any_bin_refs and dest_prefix.len > manifest.source_prefix.len) {
                    if (manifest.include_sources and (proc.which(a, "eb", rc.env.get("PATH") orelse "/usr/bin:/bin") catch null) != null) {
                        effective_mode = "rebuild";
                    } else {
                        err("import: destination prefix ({d} B) is longer than source prefix ({d} B) and archive contains ELF binary prefix refs; use `eb-local closure exec` or export with --include-sources and import with --mode rebuild", .{
                            dest_prefix.len, manifest.source_prefix.len,
                        });
                        return error.PrefixTooLongForRewrite;
                    }
                } else {
                    effective_mode = "rewrite";
                }
            },
        }
    }

    // A receipt that only names the closure id is not proof the tree is the
    // one that was imported. Load the receipt (without following a symlink)
    // only to obtain the post-relocation per-module tree hashes recorded when
    // this closure_id was installed; every live tree on disk is still rehashed
    // below and must match either the archive hash or that recorded hash.
    var recorded_hashes: []const ReceiptModuleHash = &.{};
    if (!force) {
        const existing_receipt_path = try std.fmt.allocPrint(a, "{s}/.eb-local/closures/{s}.json", .{ dest_prefix, manifest.closure_id });
        if (fsx.openRegular(fsx.cwd, existing_receipt_path, false)) |rf| {
            defer sys.close(rf.fd);
            if (fsx.readAll(a, rf.fd, 4 * 1024 * 1024)) |rec_raw| {
                if (std.json.parseFromSlice(Receipt, a, rec_raw, .{ .ignore_unknown_fields = true })) |parsed_rec| {
                    if (std.mem.eql(u8, parsed_rec.value.closure_id, manifest.closure_id) and
                        std.mem.eql(u8, parsed_rec.value.dest_prefix, dest_prefix))
                    {
                        recorded_hashes = parsed_rec.value.module_hashes;
                    }
                } else |_| {}
            } else |_| {}
        } else |_| {}
    }

    // Check collisions and idempotency before acquiring writes.
    var to_import: std.ArrayList(ManifestModule) = .empty;
    var imported_names: std.ArrayList([]const u8) = .empty;
    var skipped_names: std.ArrayList([]const u8) = .empty;

    for (manifest.modules) |m| {
        const dst_sw = try std.fmt.allocPrint(a, "{s}/{s}/software/{s}/{s}", .{ dest_prefix, m.rel_tree, m.name, m.version });
        const dst_mf = try std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}/{s}.lua", .{ dest_prefix, m.rel_tree, m.name, m.version });
        const sw_exists = if (fsx.statAt(fsx.cwd, dst_sw, false)) |_| true else |_| false;
        const mf_exists = if (fsx.statAt(fsx.cwd, dst_mf, false)) |_| true else |_| false;
        if (sw_exists or mf_exists) {
            var tb: u64 = 0;
            var tf: usize = 0;
            const cur_dig = closure_plan.hashModuleTreeNormalized(a, dst_sw, dst_mf, dest_prefix, &tb, &tf) catch @as([64]u8, @splat(0));
            var matches_recorded = false;
            for (recorded_hashes) |rh| {
                if (std.mem.eql(u8, rh.id, m.id) and std.mem.eql(u8, &cur_dig, rh.tree_sha256)) {
                    matches_recorded = true;
                    break;
                }
            }
            if (std.mem.eql(u8, &cur_dig, m.tree_sha256) or matches_recorded) {
                try skipped_names.append(a, m.id);
                continue;
            }
            if (!force) {
                err("import: {s} already exists at {s} (pass --force to replace atomically)", .{ m.id, dst_sw });
                return error.TargetExists;
            }
        }
        try to_import.append(a, m);
        try imported_names.append(a, m.id);
    }

    if (!dry_run and to_import.items.len == 0 and recorded_hashes.len > 0) {
        return .{
            .closure_id = manifest.closure_id,
            .dest_prefix = dest_prefix,
            .mode_used = effective_mode,
            .imported = &.{},
            .skipped = skipped_names.items,
            .dry_run = false,
        };
    }

    // Import copies the bytes of each staged module file into the prefix, so
    // the archive must carry that file as a regular file. A symbolic link
    // there, which may point anywhere, would have import copy a file of the
    // caller's into a tree the whole group reads.
    if (!std.mem.eql(u8, effective_mode, "rebuild")) {
        var kinds = std.StringHashMap(closure_tar.Kind).init(a);
        defer kinds.deinit();
        for (verified.entries[1..]) |e| try kinds.put(e.path, e.kind);
        for (to_import.items) |m| {
            const mf_rel = try std.fmt.allocPrint(a, "{s}/modules/all/{s}/{s}.lua", .{ m.rel_tree, m.name, m.version });
            const mf_kind = kinds.get(mf_rel);
            if (mf_kind == null or mf_kind.? != .file) {
                err("import: the module file {s} of {s} is not a regular file in the archive", .{ mf_rel, m.id });
                return error.ModuleFileNotRegular;
            }
            const sw_rel = try std.fmt.allocPrint(a, "{s}/software/{s}/{s}", .{ m.rel_tree, m.name, m.version });
            if (kinds.get(sw_rel)) |sw_kind| {
                if (sw_kind != .dir) {
                    err("import: the installation {s} of {s} is not a directory in the archive", .{ sw_rel, m.id });
                    return error.SoftwareTreeNotDirectory;
                }
            } else return error.SoftwareTreeNotDirectory;
            const sw_prefix = try std.fmt.allocPrint(a, "{s}/", .{sw_rel});
            for (verified.entries[1..]) |ent| {
                if (!std.mem.startsWith(u8, ent.path, sw_prefix)) continue;
                if (ent.kind != .symlink) continue;
                if (ent.link_target.len == 0 or ent.link_target[0] == '/' or std.mem.indexOf(u8, ent.link_target, "..") != null) {
                    err("import: {s} is a symlink that leaves the staged installation", .{ent.path});
                    return error.UnsafePath;
                }
            }
        }
    }

    if (dry_run) {
        return .{
            .closure_id = manifest.closure_id,
            .dest_prefix = dest_prefix,
            .mode_used = effective_mode,
            .imported = imported_names.items,
            .skipped = skipped_names.items,
            .dry_run = true,
        };
    }

    // Ensure `<dest>/.eb-local/closures` exists and acquire lock.
    const meta_dir = try std.fs.path.join(a, &.{ dest_prefix, ".eb-local" });
    const closures_dir = try std.fs.path.join(a, &.{ meta_dir, "closures" });
    try atomic.makedirs(closures_dir);

    const dest_st = try fsx.statAt(fsx.cwd, dest_prefix, true);
    const use_group_lock = is_project_dest or (dest_st.mode & 0o2000 != 0);

    var user_lock: ?state.RootLock = null;
    var group_lock: ?state.GroupLock = null;
    if (use_group_lock) {
        group_lock = try state.GroupLock.acquire(a, meta_dir, dest_st.gid, 30_000);
    } else {
        user_lock = try state.RootLock.acquire(a, meta_dir, 30_000);
    }
    defer {
        if (group_lock) |gl| gl.release() catch {};
        if (user_lock) |ul| ul.release() catch {};
    }

    // Extract payload entries (skip entry 0 manifest) into a stage directory
    // nobody else can rename or replace. `.eb-local` of a project is
    // writable by its group, so the stage directory is made in a directory
    // only the caller reads and writes, opened below a descriptor on that
    // directory, and checked against its path before each step that takes
    // the path. A rebuild hands paths to `eb`, which reads them for as long
    // as it runs, and moves nothing out of the stage directory, so it
    // stages under TMPDIR.
    const rebuild = std.mem.eql(u8, effective_mode, "rebuild");
    const staging = if (rebuild)
        try openRebuildStaging(a, nonEmpty(rc.env.get("TMPDIR")) orelse "/tmp")
    else
        try openStaging(a, meta_dir);
    defer staging.close();

    const stage_dir = try fsx.mkdtemp(a, staging.path, if (rebuild) "eb-local-import." else "import-");
    const stage_name = std.fs.path.basename(stage_dir);
    defer fsx.deleteTree(a, staging.fd, stage_name) catch {};

    // Opened below the descriptor of the private directory: a stage
    // directory that mkdtemp made anywhere else is not found here.
    const stage_fd = try fsx.openDir(staging.fd, stage_name, false);
    defer sys.close(stage_fd);

    try closure_tar.extractEntriesAt(a, stage_fd, verified.entries[1..]);

    var relocated_files: usize = 0;
    var pycache_removed: usize = 0;
    var elfs_checked: usize = 0;

    if (std.mem.eql(u8, effective_mode, "rebuild")) {
        // Rebuild mode: invoke `eb` using embedded easystack (when present) or archived .eb recipes.
        const eb_exe = (try proc.which(a, "eb", rc.env.get("PATH") orelse "/usr/bin:/bin")) orelse {
            err("import --mode rebuild: `eb` is not on PATH", .{});
            return error.EbNotFound;
        };
        const staged_sources = try std.fs.path.join(a, &.{ stage_dir, "sources" });
        var used_easystack = false;
        if (manifest.easystack_path) |es_rel| {
            if (manifest.trees.len == 1) {
                const staged_es = try std.fs.path.join(a, &.{ stage_dir, es_rel });
                if (readStagedFile(a, stage_fd, es_rel, 32 * 1024 * 1024)) |_| {
                    var argv: std.ArrayList([]const u8) = .empty;
                    try argv.appendSlice(a, &.{
                        eb_exe,
                        try std.fmt.allocPrint(a, "--easystack={s}", .{staged_es}),
                        try std.fmt.allocPrint(a, "--installpath={s}/{s}", .{ dest_prefix, manifest.trees[0].rel_root }),
                        try std.fmt.allocPrint(a, "--sourcepath={s}", .{staged_sources}),
                    });
                    if (force) try argv.append(a, "--force");
                    try stageUnchanged(stage_fd, stage_dir);
                    const r = try proc.run(a, eb_exe, argv.items, rc.envp, .{
                        .stdout_limit = 4 * 1024 * 1024,
                        .stderr_limit = 4 * 1024 * 1024,
                        .timeout_ms = 3600_000,
                    });
                    if (r.term.code() != 0) {
                        err("import --mode rebuild: eb --easystack failed (exit {d})", .{r.term.code()});
                        return error.RebuildFailed;
                    }
                    used_easystack = true;
                } else |_| {}
            }
        }
        if (!used_easystack) {
            for (to_import.items) |m| {
                const eb_rel = try std.fmt.allocPrint(a, "{s}/software/{s}/{s}/easybuild", .{ m.rel_tree, m.name, m.version });
                const eb_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ stage_dir, eb_rel });
                const dfd = openNoFollow(stage_fd, eb_rel) catch {
                    err("import --mode rebuild: no archived easybuild/*.eb for {s}", .{m.id});
                    return error.MissingEasyconfig;
                };
                defer sys.close(dfd);
                var it = try fsx.DirIter.init(a, dfd);
                defer it.deinit(a);
                var eb_file: ?[]const u8 = null;
                while (try it.next()) |e| {
                    if (std.mem.endsWith(u8, e.name, ".eb")) {
                        const recipe = fsx.openRegular(dfd, e.name, false) catch continue;
                        sys.close(recipe.fd);
                        eb_file = try std.fs.path.join(a, &.{ eb_dir, e.name });
                        break;
                    }
                }
                const rec = eb_file orelse return error.MissingEasyconfig;
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.appendSlice(a, &.{
                    eb_exe,
                    rec,
                    try std.fmt.allocPrint(a, "--installpath={s}/{s}", .{ dest_prefix, m.rel_tree }),
                    try std.fmt.allocPrint(a, "--sourcepath={s}", .{staged_sources}),
                });
                if (force) try argv.append(a, "--force");
                try stageUnchanged(stage_fd, stage_dir);
                const r = try proc.run(a, eb_exe, argv.items, rc.envp, .{
                    .stdout_limit = 4 * 1024 * 1024,
                    .stderr_limit = 4 * 1024 * 1024,
                    .timeout_ms = 3600_000,
                });
                if (r.term.code() != 0) {
                    err("import --mode rebuild: eb failed for {s} (exit {d})", .{ m.id, r.term.code() });
                    return error.RebuildFailed;
                }
            }
        }
    } else {
        if (!same_prefix) {
            var why: []const u8 = "";
            try stageUnchanged(stage_fd, stage_dir);
            const pre_scan = relocate.scanTree(a, stage_dir, manifest.source_prefix, .{
                .mode = .elf_safe,
                .drop_stale_pycache = true,
                .allow_equal_len_slash_pad = true,
            }, &why) catch relocate.ScanReport{};
            // The staging tree is private until it is moved into place below,
            // so it is flushed once, not file by file.
            relocate.relocateTreePinned(a, stage_fd, stage_dir, manifest.source_prefix, dest_prefix, .{
                .mode = .elf_safe,
                .drop_stale_pycache = true,
                .allow_equal_len_slash_pad = true,
                .flush = .deferred,
            }, &why) catch |e| {
                err("import: relocation failed ({s}): {s}", .{ @errorName(e), why });
                return error.RelocationFailed;
            };
            relocated_files = pre_scan.elf_files + pre_scan.text_files + pre_scan.symlinks;
            pycache_removed = pre_scan.pycache_files;
        }

        if (!skip_elfcheck) {
            try stageUnchanged(stage_fd, stage_dir);
            elfs_checked = try auditStagedElfs(a, stage_dir, manifest.source_prefix, dest_prefix);
        }

        // Atomic software-before-modulefile commit with full rollback tracking.
        const CommittedSw = struct { dst: []const u8, backup: ?[]const u8 };
        var committed_sw: std.ArrayList(CommittedSw) = .empty;
        var committed_mf: std.ArrayList([]const u8) = .empty;
        var committed_ok = false;

        errdefer if (!committed_ok) {
            // Roll back modulefiles first (hides broken installs), then software dirs.
            for (committed_mf.items) |mf_p| {
                var zb: [sys.path_max:0]u8 = undefined;
                if (sys.z(&zb, mf_p)) |z| _ = linux.unlinkat(linux.AT.FDCWD, z.ptr, 0) else |_| {}
            }
            var idx = committed_sw.items.len;
            while (idx > 0) {
                idx -= 1;
                const rec = committed_sw.items[idx];
                fsx.deleteTree(a, fsx.cwd, rec.dst) catch {};
                if (rec.backup) |bk| {
                    var z1: [sys.path_max:0]u8 = undefined;
                    var z2: [sys.path_max:0]u8 = undefined;
                    if (sys.z(&z1, bk)) |za| {
                        if (sys.z(&z2, rec.dst)) |zb| {
                            _ = linux.renameat(linux.AT.FDCWD, za.ptr, linux.AT.FDCWD, zb.ptr);
                        } else |_| {}
                    } else |_| {}
                }
            }
        };

        // 1. Commit every software/<name>/<ver> directory first.
        for (to_import.items) |m| {
            const src_sw = try std.fmt.allocPrint(a, "{s}/{s}/software/{s}/{s}", .{ stage_dir, m.rel_tree, m.name, m.version });
            const dst_sw_parent = try std.fmt.allocPrint(a, "{s}/{s}/software/{s}", .{ dest_prefix, m.rel_tree, m.name });
            const dst_sw = try std.fmt.allocPrint(a, "{s}/{s}", .{ dst_sw_parent, m.version });
            try atomic.makedirs(dst_sw_parent);
            const sw_rel = try std.fmt.allocPrint(a, "{s}/software/{s}/{s}", .{ m.rel_tree, m.name, m.version });
            const sw_fd = openNoFollow(stage_fd, sw_rel) catch {
                err("import: {s} is not a directory inside the stage", .{sw_rel});
                return error.SoftwareTreeNotDirectory;
            };
            const stage_st = try fsx.fstat(stage_fd);
            const sw_st = try fsx.fstat(sw_fd);
            sys.close(sw_fd);
            if (sw_st.dev != stage_st.dev) return error.ForeignMount;
            if (use_group_lock) ensureGroupPermsFrom(stage_fd, sw_rel, dest_st.gid);

            {
                const exists_dst = if (fsx.statAt(fsx.cwd, dst_sw, false)) |_| true else |_| false;
                if (exists_dst) {
                    var rand_bytes: [6]u8 = @splat(0);
                    const gr = linux.getrandom(&rand_bytes, rand_bytes.len, 0);
                    if (linux.errno(gr) != .SUCCESS or gr < rand_bytes.len) {
                        var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
                        _ = linux.clock_gettime(.MONOTONIC, &ts);
                        var fallback: [8]u8 = undefined;
                        std.mem.writeInt(i64, &fallback, ts.nsec ^ (ts.sec << 20), .little);
                        @memcpy(&rand_bytes, fallback[0..6]);
                    }
                    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
                    const bk = try std.fmt.allocPrint(a, "{s}.staged.{d}.{s}", .{ dst_sw, linux.getpid(), rand_hex });
                    try stageUnchanged(stage_fd, stage_dir);
                    try moveDirectory(a, src_sw, bk);
                    const previous = priorInstall(dst_sw);
                    var swap_why: swap.Why = .{};
                    _ = swap.swapDirectories(a, dst_sw, bk, true, true, .{}, "closure", &swap_why) catch |se| {
                        err("import: atomic directory swap failed for {s}: {s}", .{ dst_sw, swap_why.msg });
                        dropUnlandedBackup(a, dst_sw, bk, se, previous);
                        return se;
                    };
                    try committed_sw.append(a, .{ .dst = dst_sw, .backup = bk });
                } else {
                    try stageUnchanged(stage_fd, stage_dir);
                    try moveDirectory(a, src_sw, dst_sw);
                    try committed_sw.append(a, .{ .dst = dst_sw, .backup = null });
                }
            }
        }

        // 2. Commit modulefiles under modules/all/<name>/<ver>.lua (makes modules visible).
        for (to_import.items) |m| {
            const mf_rel = try std.fmt.allocPrint(a, "{s}/modules/all/{s}/{s}.lua", .{ m.rel_tree, m.name, m.version });
            const dst_mf_parent = try std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}", .{ dest_prefix, m.rel_tree, m.name });
            const dst_mf = try std.fmt.allocPrint(a, "{s}/{s}.lua", .{ dst_mf_parent, m.version });
            try atomic.makedirs(dst_mf_parent);
            const mf_bytes = try readStagedFile(a, stage_fd, mf_rel, 16 * 1024 * 1024);
            try writeAtomicFile(a, dst_mf, mf_bytes, if (use_group_lock) @as(u32, 0o664) else 0o644);
            if (use_group_lock) ensureGroupPerms(dst_mf, dest_st.gid);
            try committed_mf.append(a, dst_mf);
        }

        // 3. Install category symlinks and `.modulerc.lua` from staged tree
        // (reading relocated symlink targets from stage_dir rather than pre-relocation archive entries).
        for (verified.entries[1..]) |e| {
            if (e.kind == .symlink and std.mem.indexOf(u8, e.path, "/modules/") != null and std.mem.indexOf(u8, e.path, "/modules/all/") == null) {
                closure_tar.validateArchivePath(e.path) catch return error.UnsafePath;
                const slash = std.mem.lastIndexOfScalar(u8, e.path, '/') orelse return error.UnsafePath;
                const parent_fd = openNoFollow(stage_fd, e.path[0..slash]) catch return error.UnsafePath;
                defer sys.close(parent_fd);
                var lbuf: [sys.path_max]u8 = undefined;
                var nb: [sys.path_max:0]u8 = undefined;
                const zn = try sys.z(&nb, e.path[slash + 1 ..]);
                const nread = try sys.call(linux.readlinkat, .{ parent_fd, zn.ptr, &lbuf, lbuf.len });
                if (nread == lbuf.len) return error.NameTooLong;
                const target_str = lbuf[0..nread];
                if (!categoryTargetOk(e.path, target_str)) return error.UnsafePath;
                const dst_link = try std.fs.path.join(a, &.{ dest_prefix, e.path });
                if (std.fs.path.dirname(dst_link)) |p| try atomic.makedirs(p);
                if (fsx.statAt(fsx.cwd, dst_link, false)) |st| {
                    if (!st.isLink()) return error.UnsafePath;
                    var zl: [sys.path_max:0]u8 = undefined;
                    _ = linux.unlinkat(linux.AT.FDCWD, (try sys.z(&zl, dst_link)).ptr, 0);
                } else |_| {}
                var zt: [sys.path_max:0]u8 = undefined;
                var zl: [sys.path_max:0]u8 = undefined;
                _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, target_str)).ptr, linux.AT.FDCWD, (try sys.z(&zl, dst_link)).ptr });
            } else if (e.kind == .file and std.mem.endsWith(u8, e.path, "/modules/all/.modulerc.lua")) {
                const dst_mrc = try std.fs.path.join(a, &.{ dest_prefix, e.path });
                if (fsx.statAt(fsx.cwd, dst_mrc, false)) |_| {
                    // Preserve existing destination .modulerc.lua rather than clobbering site defaults.
                } else |_| {
                    if (std.fs.path.dirname(dst_mrc)) |p| try atomic.makedirs(p);
                    const mrc_bytes = try readStagedFile(a, stage_fd, e.path, 4 * 1024 * 1024);
                    try writeAtomicFile(a, dst_mrc, mrc_bytes, if (use_group_lock) @as(u32, 0o664) else 0o644);
                }
            }
        }

        // The install is committed before backups are removed. A later cache
        // cleanup must not roll the new tree back onto a deleted backup.
        committed_ok = true;
        for (committed_sw.items) |rec| {
            if (rec.backup) |bk| fsx.deleteTree(a, fsx.cwd, bk) catch {};
        }
        for (manifest.trees) |t| {
            const cache_dir = std.fmt.allocPrint(a, "{s}/{s}/.lmod/cache", .{ dest_prefix, t.rel_root }) catch continue;
            if (fsx.statAt(fsx.cwd, cache_dir, false)) |st| {
                if (st.isDir()) {
                    const spider_lua = std.fs.path.join(a, &.{ cache_dir, "spiderT.lua" }) catch continue;
                    var zb: [sys.path_max:0]u8 = undefined;
                    if (sys.z(&zb, spider_lua)) |z| _ = linux.unlinkat(linux.AT.FDCWD, z.ptr, 0) else |_| {}
                }
            } else |_| {}
        }
    }

    // Record the post-relocation normalized digest of each installed module so
    // an idempotent re-import/re-promote verifies live disk bytes rather than
    // trusting a bare closure_id receipt.
    var mod_hashes: std.ArrayList(ReceiptModuleHash) = .empty;
    for (manifest.modules) |m| {
        const dst_sw = try std.fmt.allocPrint(a, "{s}/{s}/software/{s}/{s}", .{ dest_prefix, m.rel_tree, m.name, m.version });
        const dst_mf = try std.fmt.allocPrint(a, "{s}/{s}/modules/all/{s}/{s}.lua", .{ dest_prefix, m.rel_tree, m.name, m.version });
        var tb: u64 = 0;
        var tf: usize = 0;
        if (closure_plan.hashModuleTreeNormalized(a, dst_sw, dst_mf, dest_prefix, &tb, &tf)) |dig| {
            try mod_hashes.append(a, .{
                .id = m.id,
                .tree_sha256 = try a.dupe(u8, &dig),
            });
        } else |_| {}
    }

    // Write atomic receipt under `<dest>/.eb-local/closures/<closure_id>.json`.
    const receipt = Receipt{
        .closure_id = manifest.closure_id,
        .imported_at = try utcNowIso(a),
        .source_prefix = manifest.source_prefix,
        .dest_prefix = dest_prefix,
        .mode_used = effective_mode,
        .archive_sha256 = verified.archive_sha256,
        .signer = verified.signer,
        .ledger_verified = verified.ledger_verified,
        .modules = imported_names.items,
        .trees = manifest.trees,
        .module_hashes = mod_hashes.items,
    };
    const rec_bytes = try jsonout.renderLine(a, receipt);
    const rec_path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ closures_dir, manifest.closure_id });
    try writeAtomicFile(a, rec_path, rec_bytes, if (use_group_lock) @as(u32, 0o664) else 0o644);
    if (use_group_lock) ensureGroupPerms(rec_path, dest_st.gid);

    return .{
        .closure_id = manifest.closure_id,
        .dest_prefix = dest_prefix,
        .mode_used = effective_mode,
        .imported = imported_names.items,
        .skipped = skipped_names.items,
        .relocated_files = relocated_files,
        .pycache_removed = pycache_removed,
        .elfs_checked = elfs_checked,
        .dry_run = false,
    };
}

fn cmdImport(rc: RunCtx, args: []const []const u8) u8 {
    var archive: ?[]const u8 = null;
    var dest: []const u8 = rc.prefix;
    var dest_is_project = rc.is_project;
    var mode = rc.settings.closure_import_mode.value;
    var expect_raw: ?[]const u8 = null;
    var sig_path: ?[]const u8 = null;
    var allowed_path: ?[]const u8 = null;
    var ledger_proof: ?[]const u8 = null;
    var ledger_pubkey: ?[]const u8 = null;
    var force = false;
    var dry_run = false;
    var no_elfcheck = false;
    var json_flag = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (optionValue(args, &i, "--dest")) |v| {
            dest = v;
            dest_is_project = false;
        } else if (optionValue(args, &i, "--expect")) |v| {
            expect_raw = v;
        } else if (optionValue(args, &i, "--mode")) |v| {
            mode = std.meta.stringToEnum(config.ClosureMode, v) orelse {
                err("import: --mode must be auto, rewrite, or rebuild", .{});
                return status_refused;
            };
        } else if (optionValue(args, &i, "--sig")) |v| {
            sig_path = v;
        } else if (optionValue(args, &i, "--allowed-signers")) |v| {
            allowed_path = v;
        } else if (optionValue(args, &i, "--ledger-proof")) |v| {
            ledger_proof = v;
        } else if (optionValue(args, &i, "--ledger-pubkey")) |v| {
            ledger_pubkey = v;
        } else if (std.mem.eql(u8, x, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, x, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, x, "--no-elfcheck")) {
            no_elfcheck = true;
        } else if (std.mem.eql(u8, x, "--json")) {
            json_flag = true;
        } else if (isHelp(x)) {
            return printActionUsage("import");
        } else if (x.len > 0 and x[0] == '-') {
            err("import: unknown option '{s}'", .{x});
            return status_refused;
        } else if (archive == null) {
            archive = x;
        } else {
            err("import: expected one archive path", .{});
            return status_refused;
        }
    }

    const arch = archive orelse {
        err("import: archive path is required", .{});
        return status_refused;
    };

    const res = performImport(
        rc,
        arch,
        dest,
        dest_is_project,
        mode,
        expect_raw,
        sig_path,
        allowed_path,
        ledger_proof,
        ledger_pubkey,
        force,
        dry_run,
        no_elfcheck,
    ) catch |e| switch (e) {
        error.UnverifiedImport, error.InvalidExpectDigest, error.MissingExternalDep, error.PrefixTooLongForRewrite, error.TargetExists, error.DeltaMissing => return status_refused,
        else => {
            err("import: failed ({s})", .{@errorName(e)});
            return status_failed;
        },
    };

    if (json_flag) {
        const Doc = struct {
            schema_version: u32 = jsonout.schema_version,
            kind: []const u8 = "closure-import",
            closure_id: []const u8,
            dest_prefix: []const u8,
            mode_used: []const u8,
            imported: []const []const u8,
            skipped: []const []const u8,
            relocated_files: usize,
            pycache_removed: usize,
            elfs_checked: usize,
            dry_run: bool,
        };
        jsonout.emit(rc.a, Doc{
            .closure_id = res.closure_id,
            .dest_prefix = res.dest_prefix,
            .mode_used = res.mode_used,
            .imported = res.imported,
            .skipped = res.skipped,
            .relocated_files = res.relocated_files,
            .pycache_removed = res.pycache_removed,
            .elfs_checked = res.elfs_checked,
            .dry_run = res.dry_run,
        });
    } else {
        const msg = std.fmt.allocPrint(rc.a, "{s} closure {s} into {s} (mode={s}, imported={d}, skipped={d}, relocated={d}, pycache_removed={d}, elfs_checked={d})\n", .{
            if (res.dry_run) "would import" else "imported",
            res.closure_id[0..@min(res.closure_id.len, 16)],
            res.dest_prefix,
            res.mode_used,
            res.imported.len,
            res.skipped.len,
            res.relocated_files,
            res.pycache_removed,
            res.elfs_checked,
        }) catch return oom();
        _ = sys.writeAll(1, msg) catch {};
    }
    return status_ok;
}

// ------------------------------------------------------------ promote

fn cmdPromote(rc: RunCtx, args: []const []const u8) u8 {
    var to_dir: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var mode = rc.settings.closure_import_mode.value;
    var force = false;
    var dry_run = false;
    var no_elfcheck = false;
    var json_flag = false;
    var modules: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (optionValue(args, &i, "--to") orelse optionValue(args, &i, "--project")) |v| {
            to_dir = v;
        } else if (optionValue(args, &i, "--target")) |v| {
            target = v;
        } else if (optionValue(args, &i, "--mode")) |v| {
            mode = std.meta.stringToEnum(config.ClosureMode, v) orelse {
                err("promote: --mode must be auto, rewrite, or rebuild", .{});
                return status_refused;
            };
        } else if (std.mem.eql(u8, x, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, x, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, x, "--no-elfcheck")) {
            no_elfcheck = true;
        } else if (std.mem.eql(u8, x, "--json")) {
            json_flag = true;
        } else if (isHelp(x)) {
            return printActionUsage("promote");
        } else if (x.len > 0 and x[0] == '-') {
            err("promote: unknown option '{s}'", .{x});
            return status_refused;
        } else {
            modules.append(rc.a, x) catch return oom();
        }
    }

    const dst = to_dir orelse {
        err("promote: --project / --to PROJECT_DIR is required", .{});
        return status_refused;
    };
    const st = fsx.statAt(fsx.cwd, dst, true) catch {
        err("promote: destination project directory {s} does not exist", .{dst});
        return status_refused;
    };
    if (!st.isDir()) {
        err("promote: {s} is not a directory", .{dst});
        return status_refused;
    }
    if (st.mode & 0o002 != 0) {
        err("promote: {s} is world-writable; chmod o-w it before promoting", .{dst});
        return status_refused;
    }
    if (st.mode & 0o2000 == 0) {
        cli.err("eb-local: closure: note: {s} has no setgid bit; consider chmod g+s\n", .{dst});
    }

    const tmp_parent = nonEmpty(rc.env.get("TMPDIR")) orelse "/tmp";
    const tmp_dir = fsx.mkdtemp(rc.a, tmp_parent, "eb-local-promote.") catch return status_failed;
    defer fsx.deleteTree(rc.a, fsx.cwd, tmp_dir) catch {};
    const tmp_tar = std.fs.path.join(rc.a, &.{ tmp_dir, "promote.tar" }) catch return oom();

    // Uncompressed local tar eliminates compression overhead during local promote.
    const exp = performExport(rc, modules.items, tmp_tar, .tar, target, null, false, false, null, null, null) catch |e| switch (e) {
        error.MissingModules, error.EmptyClosure, error.RestrictedPackage => return status_refused,
        else => {
            err("promote: staging export failed ({s})", .{@errorName(e)});
            return status_failed;
        },
    };

    // The SHA-256 of the file just written binds the manifest as well as the payload.
    const res = performImport(rc, tmp_tar, dst, true, mode, exp.archive_sha256, null, null, null, null, force, dry_run, no_elfcheck) catch |e| switch (e) {
        error.UnverifiedImport, error.InvalidExpectDigest, error.MissingExternalDep, error.PrefixTooLongForRewrite, error.TargetExists, error.DeltaMissing => return status_refused,
        else => {
            err("promote: import into {s} failed ({s})", .{ dst, @errorName(e) });
            return status_failed;
        },
    };

    if (json_flag) {
        const Doc = struct {
            schema_version: u32 = jsonout.schema_version,
            kind: []const u8 = "closure-promote",
            closure_id: []const u8,
            source_prefix: []const u8,
            dest_prefix: []const u8,
            mode_used: []const u8,
            imported: []const []const u8,
            skipped: []const []const u8,
            relocated_files: usize,
            pycache_removed: usize,
            dry_run: bool,
        };
        jsonout.emit(rc.a, Doc{
            .closure_id = res.closure_id,
            .source_prefix = rc.prefix,
            .dest_prefix = res.dest_prefix,
            .mode_used = res.mode_used,
            .imported = res.imported,
            .skipped = res.skipped,
            .relocated_files = res.relocated_files,
            .pycache_removed = res.pycache_removed,
            .dry_run = res.dry_run,
        });
    } else {
        const msg = std.fmt.allocPrint(rc.a, "{s} {d} module(s) from {s} -> {s} (closure {s}, mode={s})\n", .{
            if (res.dry_run) "would promote" else "promoted",
            res.imported.len,
            rc.prefix,
            dst,
            res.closure_id[0..@min(res.closure_id.len, 16)],
            res.mode_used,
        }) catch return oom();
        _ = sys.writeAll(1, msg) catch {};
    }
    return status_ok;
}

// ------------------------------------------------------------ list / sign / exec

fn cmdList(rc: RunCtx, args: []const []const u8) u8 {
    var json_flag = false;
    for (args) |x| {
        if (std.mem.eql(u8, x, "--json")) {
            json_flag = true;
        } else if (isHelp(x)) {
            return printActionUsage("list");
        } else {
            err("list: unknown option '{s}'", .{x});
            return status_refused;
        }
    }

    const dir = std.fs.path.join(rc.a, &.{ rc.prefix, ".eb-local", "closures" }) catch return oom();
    var receipts: std.ArrayList(Receipt) = .empty;
    if (fsx.openDir(fsx.cwd, dir, false)) |dfd| {
        defer sys.close(dfd);
        var it = fsx.DirIter.init(rc.a, dfd) catch return oom();
        defer it.deinit(rc.a);
        while (it.next() catch null) |e| {
            if (!std.mem.endsWith(u8, e.name, ".json")) continue;
            const f = fsx.openRegular(dfd, e.name, false) catch continue;
            defer sys.close(f.fd);
            const raw = fsx.readAll(rc.a, f.fd, 4 * 1024 * 1024) catch continue;
            const parsed = std.json.parseFromSlice(Receipt, rc.a, raw, .{ .ignore_unknown_fields = true }) catch continue;
            receipts.append(rc.a, parsed.value) catch return oom();
        }
    } else |_| {}

    std.mem.sort(Receipt, receipts.items, {}, struct {
        fn lt(_: void, x: Receipt, y: Receipt) bool {
            return std.mem.order(u8, x.imported_at, y.imported_at) == .lt;
        }
    }.lt);

    if (json_flag) {
        const Doc = struct {
            schema_version: u32 = jsonout.schema_version,
            kind: []const u8 = "closure-list",
            prefix: []const u8,
            closures: []const Receipt,
        };
        jsonout.emit(rc.a, Doc{ .prefix = rc.prefix, .closures = receipts.items });
    } else {
        if (receipts.items.len == 0) {
            _ = sys.writeAll(1, "(no imported closures recorded)\n") catch {};
        } else {
            for (receipts.items) |rec| {
                const line = std.fmt.allocPrint(rc.a, "{s}  {s}  mode={s}  modules={d}  from={s}\n", .{
                    rec.closure_id[0..@min(rec.closure_id.len, 16)],
                    rec.imported_at,
                    rec.mode_used,
                    rec.modules.len,
                    rec.source_prefix,
                }) catch return oom();
                _ = sys.writeAll(1, line) catch {};
            }
        }
    }
    return status_ok;
}

fn cmdSign(rc: RunCtx, args: []const []const u8) u8 {
    var archive: ?[]const u8 = null;
    var key_path: ?[]const u8 = null;
    var sig_out: ?[]const u8 = null;
    var namespace: []const u8 = closure_sig.default_namespace;
    var json_flag = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (optionValue(args, &i, "--key") orelse optionValue(args, &i, "-k")) |v| {
            key_path = v;
        } else if (optionValue(args, &i, "--sig") orelse optionValue(args, &i, "-o")) |v| {
            sig_out = v;
        } else if (optionValue(args, &i, "--namespace")) |v| {
            namespace = v;
        } else if (std.mem.eql(u8, x, "--json")) {
            json_flag = true;
        } else if (isHelp(x)) {
            return printActionUsage("sign");
        } else if (x.len > 0 and x[0] == '-') {
            err("sign: unknown option '{s}'", .{x});
            return status_refused;
        } else if (archive == null) {
            archive = x;
        } else {
            err("sign: expected one archive path", .{});
            return status_refused;
        }
    }

    const arch = archive orelse {
        err("sign: archive path is required", .{});
        return status_refused;
    };
    const key = key_path orelse {
        err("sign: --key FILE (SSH Ed25519 private key) is required", .{});
        return status_refused;
    };
    const out_sig = sig_out orelse (std.fmt.allocPrint(rc.a, "{s}.sig", .{arch}) catch return oom());

    const arch_bytes = readFileAll(rc.a, arch, 2 * 1024 * 1024 * 1024) catch |e| {
        err("sign: cannot read {s}: {s}", .{ arch, @errorName(e) });
        return status_failed;
    };
    const armored = closure_sig.signWithSshKeygen(
        rc.a,
        key,
        arch_bytes,
        namespace,
        rc.env.get("PATH") orelse "/usr/bin:/bin",
        rc.envp,
    ) catch |e| {
        err("sign: ssh-keygen -Y sign failed ({s})", .{@errorName(e)});
        return status_failed;
    };
    writeAtomicFile(rc.a, out_sig, armored, 0o644) catch |e| {
        err("sign: cannot write {s}: {s}", .{ out_sig, @errorName(e) });
        return status_failed;
    };

    if (json_flag) {
        const Doc = struct {
            schema_version: u32 = jsonout.schema_version,
            kind: []const u8 = "closure-sign",
            archive: []const u8,
            sig: []const u8,
            namespace: []const u8,
        };
        jsonout.emit(rc.a, Doc{ .archive = arch, .sig = out_sig, .namespace = namespace });
    } else {
        const line = std.fmt.allocPrint(rc.a, "signed {s} -> {s} (namespace={s})\n", .{ arch, out_sig, namespace }) catch return oom();
        _ = sys.writeAll(1, line) catch {};
    }
    return status_ok;
}

/// `closure exec` and `closure view`; `name` is the action as typed, for its messages.
fn cmdExec(rc: RunCtx, name: []const u8, args: []const []const u8) u8 {
    var archive: ?[]const u8 = null;
    var expect_raw: ?[]const u8 = null;
    var sig_path: ?[]const u8 = null;
    var allowed_path: ?[]const u8 = null;
    var ledger_proof: ?[]const u8 = null;
    var ledger_pubkey: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (std.mem.eql(u8, x, "--")) {
            i += 1;
            break;
        }
        if (optionValue(args, &i, "--expect")) |v| {
            expect_raw = v;
        } else if (optionValue(args, &i, "--sig")) |v| {
            sig_path = v;
        } else if (optionValue(args, &i, "--allowed-signers")) |v| {
            allowed_path = v;
        } else if (optionValue(args, &i, "--ledger-proof")) |v| {
            ledger_proof = v;
        } else if (optionValue(args, &i, "--ledger-pubkey")) |v| {
            ledger_pubkey = v;
        } else if (isHelp(x)) {
            return printActionUsage(name);
        } else if (x.len > 0 and x[0] == '-') {
            err("{s}: unknown option '{s}'", .{ name, x });
            return status_refused;
        } else if (archive == null) {
            archive = x;
            // Remainder after archive (before or after `--`) is the command.
            i += 1;
            if (i < args.len and std.mem.eql(u8, args[i], "--")) i += 1;
            break;
        }
    }

    const arch = archive orelse {
        err("{s}: archive path is required", .{name});
        return status_refused;
    };
    const command = args[i..];
    if (command.len == 0) {
        err("{s}: name a command to run", .{name});
        return status_refused;
    }

    const verified = verifyArchiveFile(rc, arch, expect_raw, sig_path, allowed_path, ledger_proof, ledger_pubkey) catch |e| {
        err("{s}: archive verification failed ({s})", .{ name, @errorName(e) });
        return status_failed;
    };
    // #486 trust invariant: refuse to extract or execute an unverified closure.
    if (!verified.expect_verified and !verified.sig_trusted and !verified.ledger_trusted) {
        err("{s}: refusing unverified archive; pass --expect sha256:{s} or configure --allowed-signers / --ledger-pubkey", .{ name, verified.manifest.closure_id });
        return status_refused;
    }
    noteUnboundManifest(name, verified);

    const tmp_parent = nonEmpty(rc.env.get("TMPDIR")) orelse "/tmp";
    const staging = openRebuildStaging(rc.a, tmp_parent) catch return status_failed;
    defer staging.close();
    const extract_dir = fsx.mkdtemp(rc.a, staging.path, "eb-local-closure-exec.") catch return status_failed;
    const extract_name = std.fs.path.basename(extract_dir);
    defer fsx.deleteTree(rc.a, staging.fd, extract_name) catch {};
    const extract_fd = fsx.openDir(staging.fd, extract_name, false) catch return status_failed;
    defer sys.close(extract_fd);

    closure_tar.extractEntriesAt(rc.a, extract_fd, verified.entries[1..]) catch |e| {
        err("{s}: failed to extract closure ({s})", .{ name, @errorName(e) });
        return status_failed;
    };

    return mirror.execBindMounted(rc.a, rc.env, rc.envp, rc.cwd, verified.manifest.source_prefix, extract_dir, command);
}

/// Rename the directory `src` to `dst` in another parent. Linux asks for
/// write permission on a directory whose `..` entry changes, and EasyBuild
/// leaves an installation read-only, so a read-only `src` is made
/// owner-writable for the rename (its mode and access lists journaled
/// beside it) and sealed again through the same descriptor afterwards.
fn moveDirectory(a: Allocator, src: []const u8, dst: []const u8) !void {
    const fd = try dirseal.openDirLong(src, false);
    defer sys.close(fd);
    const parent_path = std.fs.path.dirname(src) orelse "/";
    const parent = try dirseal.openDirLong(parent_path, false);
    defer sys.close(parent);
    var why: []const u8 = "";
    var ticket = dirseal.arm(a, fd, parent, std.fs.path.basename(src), src, &why) catch |e| {
        err("import: cannot open {s} for the move: {s}", .{ src, why });
        return e;
    };
    var zsrc: [sys.path_max:0]u8 = undefined;
    var zdst: [sys.path_max:0]u8 = undefined;
    _ = sys.call(linux.renameat, .{
        linux.AT.FDCWD,
        (try sys.z(&zsrc, src)).ptr,
        linux.AT.FDCWD,
        (try sys.z(&zdst, dst)).ptr,
    }) catch |e| {
        if (ticket) |*t| dirseal.commit(a, fd, parent, t, src, &why) catch {};
        return e;
    };
    // The descriptor follows the directory; the journal stays in the old
    // parent, so the seal is committed against that parent and path.
    if (ticket) |*t| dirseal.commit(a, fd, parent, t, src, &why) catch |e| {
        err("import: cannot seal {s} again after the move: {s}", .{ dst, why });
        return e;
    };
}

test "moveDirectory moves a read-only directory to another parent and keeps its mode" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try testscratch.dir(a, "eb-local-move");
    const src = try std.fmt.allocPrint(a, "{s}/stage/eOn/1.0", .{root});
    const dst_parent = try std.fmt.allocPrint(a, "{s}/dest/eOn", .{root});
    const dst = try std.fmt.allocPrint(a, "{s}/1.0", .{dst_parent});
    var zb: [sys.path_max:0]u8 = undefined;
    defer {
        if (sys.z(&zb, dst)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        if (sys.z(&zb, src)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(src);
    try atomic.makedirs(dst_parent);
    {
        const f = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/bin", .{src}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o755);
        sys.close(f);
    }
    _ = try sys.result(linux.fchmodat(fsx.cwd, (try sys.z(&zb, src)).ptr, 0o555));

    // The plain rename is what promote did, and Linux refuses it.
    var z1: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.ACCES, linux.errno(linux.renameat(linux.AT.FDCWD, (try sys.z(&z1, src)).ptr, linux.AT.FDCWD, (try sys.z(&zb, dst)).ptr)));

    try moveDirectory(a, src, dst);
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, dst, false)).perm());
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/bin", .{dst}), false);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, src, false));
    const journal = try std.fmt.allocPrint(a, "{s}/stage/eOn/.1.0.ebsr-seal", .{root});
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, journal, false));
}

const PriorInstall = struct { dev: u64, ino: u64 };

fn priorInstall(path: []const u8) ?PriorInstall {
    const st = fsx.statAt(fsx.cwd, path, false) catch return null;
    if (!st.isDir()) return null;
    return .{ .dev = st.dev, .ino = st.ino };
}

fn sameInstall(path: []const u8, id: PriorInstall) bool {
    const now = priorInstall(path) orelse return false;
    return now.dev == id.dev and now.ino == id.ino;
}

/// Remove the backup only when the live device and inode still match the pair recorded before swapDirectories.
/// Every swap error follows that rule.
/// The backup stays whenever the live directory is no longer the previous install.
/// A missing previous install keeps the backup.
fn dropUnlandedBackup(a: Allocator, live: []const u8, bk: []const u8, se: swap.Error, previous: ?PriorInstall) void {
    _ = se;
    const id = previous orelse return;
    if (!sameInstall(live, id)) return;
    fsx.deleteTree(a, fsx.cwd, bk) catch {};
}

test "closure import swap of sealed directories writes nothing inside them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try testscratch.dir(a, "eb-local-swap");
    const live = try std.fmt.allocPrint(a, "{s}/live", .{root});
    const staged = try std.fmt.allocPrint(a, "{s}/staged", .{root});
    var zb: [sys.path_max:0]u8 = undefined;
    defer {
        if (sys.z(&zb, live)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        if (sys.z(&zb, staged)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(live);
    try atomic.makedirs(staged);
    {
        const kept = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{staged}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(kept);
        const old = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(old);
    }
    _ = try sys.result(linux.fchmodat(fsx.cwd, (try sys.z(&zb, live)).ptr, 0o555));
    _ = try sys.result(linux.fchmodat(fsx.cwd, (try sys.z(&zb, staged)).ptr, 0o555));

    var why: swap.Why = .{};
    _ = try swap.swapDirectories(a, live, staged, true, true, .{}, "closure", &why);

    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, live, false)).perm());
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, staged, false)).perm());
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{live}), false);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{staged}), false);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{staged}), false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/.swap-generation", .{live}), false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/.swap-generation", .{staged}), false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}.swap-intent", .{staged}), false));

    const live2 = try std.fmt.allocPrint(a, "{s}/live2", .{root});
    const staged2 = try std.fmt.allocPrint(a, "{s}/staged2", .{root});
    defer {
        if (sys.z(&zb, live2)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        if (sys.z(&zb, staged2)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
    }
    try atomic.makedirs(live2);
    try atomic.makedirs(staged2);
    {
        const kept = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{staged2}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(kept);
        const old = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live2}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(old);
    }
    _ = try sys.result(linux.fchmodat(fsx.cwd, (try sys.z(&zb, live2)).ptr, 0o555));
    _ = try sys.result(linux.fchmodat(fsx.cwd, (try sys.z(&zb, staged2)).ptr, 0o555));
    _ = try swap.swapDirectories(a, live2, staged2, false, true, .{}, "closure", &why);
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, live2, false)).perm());
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, staged2, false)).perm());
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{live2}), false);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{staged2}), false);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live2}), false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{staged2}), false));
}

test "closure import keeps the backup when a landed swap fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try testscratch.dir(a, "eb-local-swap-landed");
    const live = try std.fmt.allocPrint(a, "{s}/live", .{root});
    const bk = try std.fmt.allocPrint(a, "{s}/live.staged", .{root});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(live);
    try atomic.makedirs(bk);
    {
        const kept = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(kept);
        const old = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(old);
    }
    const previous = priorInstall(live);
    swap.armLandedFault(.exchange_fsync, 0);
    defer swap.disarmLandedFault();
    var why: swap.Why = .{};
    const outcome = swap.swapDirectories(a, live, bk, true, true, .{}, "closure", &why);
    try std.testing.expectError(error.NeedsIntervention, outcome);
    try std.testing.expect(swap.landedStop());
    dropUnlandedBackup(a, live, bk, error.NeedsIntervention, previous);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{live}), false);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{bk}), false);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), false));

    swap.disarmLandedFault();
    const spare = try std.fmt.allocPrint(a, "{s}/spare", .{root});
    try atomic.makedirs(spare);
    dropUnlandedBackup(a, spare, spare, error.Failed, priorInstall(spare));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, spare, false));
}

test "closure import removes the backup when NeedsIntervention comes before a rename" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try testscratch.dir(a, "eb-local-swap-prerename");
    const live = try std.fmt.allocPrint(a, "{s}/live", .{root});
    const bk = try std.fmt.allocPrint(a, "{s}/live.staged", .{root});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(live);
    try atomic.makedirs(bk);
    {
        const kept = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(kept);
        const old = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(old);
    }
    const previous = priorInstall(live);
    try std.testing.expect(previous != null);
    try atomic.makedirs(try std.fmt.allocPrint(a, "{s}.swap-intent", .{bk}));
    swap.disarmLandedFault();
    var why: swap.Why = .{};
    const outcome = swap.swapDirectories(a, live, bk, true, true, .{}, "closure", &why);
    try std.testing.expectError(error.NeedsIntervention, outcome);
    try std.testing.expect(!swap.landedStop());
    try std.testing.expect(std.mem.indexOf(u8, why.msg, "not a regular file") != null);
    try std.testing.expect(sameInstall(live, previous.?));
    dropUnlandedBackup(a, live, bk, error.NeedsIntervention, previous);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, bk, false));
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), false);
}

test "closure import keeps the backup when the live directory is no longer the previous install" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try testscratch.dir(a, "eb-local-swap-exchanged");
    const live = try std.fmt.allocPrint(a, "{s}/live", .{root});
    const bk = try std.fmt.allocPrint(a, "{s}/live.staged", .{root});
    const other = try std.fmt.allocPrint(a, "{s}/other", .{root});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(live);
    try atomic.makedirs(bk);
    try atomic.makedirs(other);
    {
        const old = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(old);
        const kept = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(kept);
    }
    swap.disarmLandedFault();
    const elsewhere = priorInstall(other);
    try std.testing.expect(elsewhere != null);
    try std.testing.expect(!swap.landedStop());
    dropUnlandedBackup(a, live, bk, error.NeedsIntervention, elsewhere);
    _ = try fsx.statAt(fsx.cwd, bk, false);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), false);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), false);
}

const IntentClearBlock = struct {
    intent: []const u8,
    parked: []const u8,
    fired: bool = false,
    blocked: bool = false,
};

/// After the exchange, replace the intent record with a directory.
/// unlinkIntent then cannot clear that record.
fn blockIntentClearAfterExchange(ctx: ?*anyopaque, step: []const u8) void {
    const b: *IntentClearBlock = @ptrCast(@alignCast(ctx.?));
    if (!std.mem.eql(u8, step, "closure.exchange.after")) return;
    b.fired = true;
    sys.renameat(fsx.cwd, b.intent, fsx.cwd, b.parked) catch return;
    atomic.makedirs(b.intent) catch return;
    b.blocked = true;
}

fn failClosureStagedToLive(_: ?*anyopaque, step: []const u8) bool {
    return std.mem.endsWith(u8, step, ".fallback.staged-to-live");
}

test "closure import keeps the backup when clearing the intent fails after the exchange" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try testscratch.dir(a, "eb-local-swap-intent-clear");
    const live = try std.fmt.allocPrint(a, "{s}/live", .{root});
    const bk = try std.fmt.allocPrint(a, "{s}/live.staged", .{root});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(live);
    try atomic.makedirs(bk);
    {
        const kept = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(kept);
        const old = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(old);
    }
    const previous = priorInstall(live);
    try std.testing.expect(previous != null);
    var block: IntentClearBlock = .{
        .intent = try std.fmt.allocPrint(a, "{s}.swap-intent", .{bk}),
        .parked = try std.fmt.allocPrint(a, "{s}/parked-intent", .{root}),
    };
    swap.disarmLandedFault();
    defer swap.disarmLandedFault();
    var why: swap.Why = .{};
    const faults: atomic.Faults = .{ .ctx = &block, .reach_fn = blockIntentClearAfterExchange };
    const outcome = swap.swapDirectories(a, live, bk, true, true, faults, "closure", &why);
    try std.testing.expect(block.fired);
    try std.testing.expect(block.blocked);
    try std.testing.expectError(error.NeedsIntervention, outcome);
    try std.testing.expect(!swap.landedStop());
    try std.testing.expect(std.mem.indexOf(u8, why.msg, "cannot clear swap intent") != null);
    try std.testing.expect(!sameInstall(live, previous.?));
    try std.testing.expect(sameInstall(bk, previous.?));
    dropUnlandedBackup(a, live, bk, error.NeedsIntervention, previous);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{bk}), false);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{live}), false);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), false));
}

test "closure import keeps both trees when a fallback rename has landed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try testscratch.dir(a, "eb-local-swap-partial");
    const live = try std.fmt.allocPrint(a, "{s}/live", .{root});
    const bk = try std.fmt.allocPrint(a, "{s}/live.staged", .{root});
    const hold = try std.fmt.allocPrint(a, "{s}{s}", .{ bk, swap.fallback_hold_suffix });
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(live);
    try atomic.makedirs(bk);
    {
        const kept = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(kept);
        const old = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(old);
    }
    const previous = priorInstall(live);
    try std.testing.expect(previous != null);
    swap.disarmLandedFault();
    defer swap.disarmLandedFault();
    var why: swap.Why = .{};
    const faults: atomic.Faults = .{ .fail_fn = failClosureStagedToLive };
    const outcome = swap.swapDirectories(a, live, bk, false, true, faults, "closure", &why);
    try std.testing.expectError(error.NeedsIntervention, outcome);
    try std.testing.expect(!swap.landedStop());
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, live, false));
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{hold}), false);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), false);
    dropUnlandedBackup(a, live, bk, error.NeedsIntervention, previous);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, live, false));
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{hold}), false);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), false);
}

/// Exchange two directories without holding their parent descriptors.
/// syncParent then sees an unsealed exchange.
fn unsealedExchange(first: [:0]const u8, second: [:0]const u8) linux.E {
    return linux.errno(linux.renameat2(linux.AT.FDCWD, first.ptr, linux.AT.FDCWD, second.ptr, .{ .EXCHANGE = true }));
}

fn failClosureExchangeAfter(_: ?*anyopaque, step: []const u8) bool {
    return std.mem.eql(u8, step, "closure.exchange.after");
}

test "closure import keeps the backup when Failed follows the exchange" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try testscratch.dir(a, "eb-local-swap-failed-after");
    const live = try std.fmt.allocPrint(a, "{s}/live", .{root});
    const bk = try std.fmt.allocPrint(a, "{s}/live.staged", .{root});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(live);
    try atomic.makedirs(bk);
    {
        const kept = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(kept);
        const old = try sys.openat(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        sys.close(old);
    }
    const previous = priorInstall(live);
    try std.testing.expect(previous != null);
    swap.disarmLandedFault();
    const saved = swap.ops.exchange;
    swap.ops.exchange = unsealedExchange;
    defer swap.ops.exchange = saved;
    defer swap.disarmLandedFault();
    var why: swap.Why = .{};
    const faults: atomic.Faults = .{ .fail_fn = failClosureExchangeAfter };
    const outcome = swap.swapDirectories(a, live, bk, true, true, faults, "closure", &why);
    try std.testing.expectError(error.Failed, outcome);
    try std.testing.expect(!swap.landedStop());
    try std.testing.expect(!sameInstall(live, previous.?));
    try std.testing.expect(sameInstall(bk, previous.?));
    dropUnlandedBackup(a, live, bk, error.Failed, previous);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{bk}), false);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{live}), false);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{live}), false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/kept", .{bk}), false));
    dropUnlandedBackup(a, live, bk, error.Refused, previous);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{bk}), false);
    dropUnlandedBackup(a, live, bk, error.Failed, null);
    _ = try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/old", .{bk}), false);
}

test "computeClosureId is deterministic and sensitive to entry changes" {
    const z64 = "0000000000000000000000000000000000000000000000000000000000000000";
    const a = [_]ManifestEntry{
        .{ .path = "a/file", .kind = "file", .mode = 0o644, .size = 3, .sha256 = z64 },
    };
    const b = [_]ManifestEntry{
        .{ .path = "a/file", .kind = "file", .mode = 0o755, .size = 3, .sha256 = z64 },
    };
    const h1 = computeClosureId(&a);
    const h2 = computeClosureId(&a);
    const h3 = computeClosureId(&b);
    try std.testing.expectEqualStrings(&h1, &h2);
    try std.testing.expect(!std.mem.eql(u8, &h1, &h3));
}

test "parseExpectDigest normalizes sha256 prefix and rejects bad lengths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hex_upper = "AABBCCDDEEFF00112233445566778899AABBCCDDEEFF00112233445566778899";
    const hex_lower = "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899";
    try std.testing.expectEqualStrings(hex_lower, (try parseExpectDigest(a, "sha256:" ++ hex_upper)).?);
    try std.testing.expectEqualStrings(hex_lower, (try parseExpectDigest(a, hex_lower)).?);
    try std.testing.expect((try parseExpectDigest(a, "sha256:short")) == null);
    try std.testing.expect((try parseExpectDigest(a, "not-hex")) == null);
}

test "findPrefixOffsets locates non-overlapping prefix occurrences" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const offs = try findPrefixOffsets(arena.allocator(), "abc/home/u/eb/bin:/home/u/eb/lib", "/home/u/eb");
    try std.testing.expectEqual(@as(usize, 1), offs.len);
    try std.testing.expectEqual(@as(u64, 18), offs[0]);
    const embedded = try findPrefixOffsets(arena.allocator(), "/opt/ebuild", "/opt/eb");
    try std.testing.expectEqual(@as(usize, 0), embedded.len);
}

test "checkManifestPaths names the field that could leave the prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mod: ManifestModule = .{
        .name = "App",
        .version = "1.0",
        .id = "App/1.0",
        .eessi_version = "2026.06",
        .target = "x86_64/amd/zen4",
        .rel_tree = "versions/2026.06/software/linux/x86_64/amd/zen4",
        .tree_sha256 = "",
        .size_bytes = 0,
        .file_count = 0,
        .has_binary_prefix_refs = false,
        .elf_files = 0,
        .text_files = 0,
        .pycache_files = 0,
        .symlinks = 0,
        .max_shebang_len = 0,
    };
    const good: Manifest = .{
        .closure_id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        .created_at = "",
        .tool_version = "",
        .source_prefix = "/home/user/eessi",
        .format = "tar",
        .easystack_path = "easystack/closure.yml",
        .trees = &.{.{ .eessi_version = "2026.06", .target = "x86_64/amd/zen4", .rel_root = mod.rel_tree }},
        .modules = &.{mod},
    };
    var bad: BadField = .{};
    try checkManifestPaths(a, good, &bad);

    var m = good;
    var edited = mod;
    edited.name = "../../../../home/victim/.config";
    m.modules = &.{edited};
    try std.testing.expectError(error.UnsafeManifestField, checkManifestPaths(a, m, &bad));
    try std.testing.expectEqualStrings("modules[0].name", bad.name);

    edited = mod;
    edited.version = ".hidden";
    m.modules = &.{edited};
    try std.testing.expectError(error.UnsafeManifestField, checkManifestPaths(a, m, &bad));
    try std.testing.expectEqualStrings("modules[0].version", bad.name);

    edited = mod;
    edited.rel_tree = "versions/../..";
    m.modules = &.{edited};
    try std.testing.expectError(error.UnsafeManifestField, checkManifestPaths(a, m, &bad));
    try std.testing.expectEqualStrings("modules[0].rel_tree", bad.name);

    edited = mod;
    edited.id = "Other/1.0";
    m.modules = &.{edited};
    try std.testing.expectError(error.UnsafeManifestField, checkManifestPaths(a, m, &bad));
    try std.testing.expectEqualStrings("modules[0].id", bad.name);

    m = good;
    m.trees = &.{.{ .eessi_version = "2026.06", .target = "t", .rel_root = "/etc" }};
    try std.testing.expectError(error.UnsafeManifestField, checkManifestPaths(a, m, &bad));
    try std.testing.expectEqualStrings("trees[0].rel_root", bad.name);

    for ([_][]const u8{ "relative/prefix", "/", "/home/../etc", "/home//user", "/home/user/", "" }) |sp| {
        m = good;
        m.source_prefix = sp;
        try std.testing.expectError(error.UnsafeManifestField, checkManifestPaths(a, m, &bad));
        try std.testing.expectEqualStrings("source_prefix", bad.name);
    }

    m = good;
    m.easystack_path = "../outside.yml";
    try std.testing.expectError(error.UnsafeManifestField, checkManifestPaths(a, m, &bad));
    try std.testing.expectEqualStrings("easystack_path", bad.name);

    m = good;
    m.delta_required = &.{.{ .eessi_version = "..", .target = "t", .module = "A/1", .tree_sha256 = "" }};
    try std.testing.expectError(error.UnsafeManifestField, checkManifestPaths(a, m, &bad));
    try std.testing.expectEqualStrings("delta_required[0].eessi_version", bad.name);

    m = good;
    m.external_deps = &.{.{ .module = "A/1", .file = "bin/a", .path = "opt/lib" }};
    try std.testing.expectError(error.UnsafeManifestField, checkManifestPaths(a, m, &bad));
    try std.testing.expectEqualStrings("external_deps[0].path", bad.name);
}

test "closure directory walks free their iterator buffers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-closure-walk-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const writeFile = struct {
        fn go(path: []const u8, text: []const u8) !void {
            if (std.fs.path.dirname(path)) |dir| try common.atomic.makedirs(dir);
            const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
            defer sys.close(fd);
            try sys.writeAll(fd, text);
        }
    }.go;

    const tree = try std.fs.path.join(setup, &.{ root, "tree" });
    try writeFile(try std.fs.path.join(setup, &.{ tree, "a.txt" }), "hello");
    const stage = try std.fs.path.join(setup, &.{ root, "stage" });
    try writeFile(try std.fs.path.join(setup, &.{ stage, "note" }), "x");
    const perms = try std.fs.path.join(setup, &.{ root, "perms" });
    try writeFile(try std.fs.path.join(setup, &.{ perms, "f" }), "p");
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, ".eb-local", "closures" }));
    try writeFile(try std.fs.path.join(setup, &.{ root, ".eb-local", "closures", "note.txt" }), "n");

    var bufs = try closure_plan.IterBufs.init(setup);
    const a = bufs.allocator();

    var entries: std.ArrayList(closure_tar.Entry) = .empty;
    try collectDirTarEntries(a, tree, "mod", false, &.{}, &entries);
    try std.testing.expect(entries.items.len >= 2);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    // Each index fails one allocation.
    // collectDirTarEntries borrows a stack buffer for its directory iterator,
    // so every OOM must unwind with zero live heap iterator buffers.
    var saw_collect_oom = false;
    var index: usize = 0;
    while (index < 10000) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
        var swept: std.ArrayList(closure_tar.Entry) = .empty;
        if (collectDirTarEntries(failing.allocator(), tree, "mod", false, &.{}, &swept)) |_| {
            try std.testing.expectEqual(@as(usize, 0), bufs.live);
            if (!failing.has_induced_failure) break;
        } else |walk_err| {
            try std.testing.expectEqual(@as(usize, 0), bufs.live);
            try std.testing.expectEqual(error.OutOfMemory, walk_err);
            saw_collect_oom = true;
        }
    } else return error.TestUnexpectedResult;
    try std.testing.expect(saw_collect_oom);

    // An error after a heap-allocated iterator exists (auditStagedElfs) must
    // still leave zero live buffers.
    const Gate = struct {
        child: Allocator,
        bufs: *closure_plan.IterBufs,
        err_after_iter: bool = false,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            } };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const p = self.child.rawAlloc(len, alignment, ret_addr) orelse {
                if (self.bufs.live > 0) self.err_after_iter = true;
                return null;
            };
            return p;
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };
    var saw_error_after_iter = false;
    index = 0;
    while (index < 10000) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
        var gate: Gate = .{ .child = failing.allocator(), .bufs = &bufs };
        if (auditStagedElfs(gate.allocator(), stage, "/old", "/new")) |_| {
            try std.testing.expectEqual(@as(usize, 0), bufs.live);
            if (!failing.has_induced_failure) break;
        } else |walk_err| {
            try std.testing.expectEqual(@as(usize, 0), bufs.live);
            try std.testing.expectEqual(error.OutOfMemory, walk_err);
            if (gate.err_after_iter) saw_error_after_iter = true;
        }
    } else return error.TestUnexpectedResult;
    try std.testing.expect(saw_error_after_iter);

    ensureGroupPerms(perms, linux.getgid());
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    try std.testing.expectEqual(@as(usize, 0), try auditStagedElfs(a, stage, "/old", "/new"));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    var map: std.process.Environ.Map = .init(setup);
    var b: common.env.Builder = .init(setup);
    const rc: RunCtx = .{
        .a = a,
        .env = &map,
        .envp = try b.envp(),
        .cwd = root,
        .settings = .{},
        .prefix = root,
        .is_project = false,
        .tool_version = "0",
    };
    // cmdList writes the human list to stdout.
    // The test runner owns that descriptor, so the list goes to
    // /dev/null for this call.
    const saved_out = linux.dup(1);
    try std.testing.expect(linux.errno(saved_out) == .SUCCESS);
    const sink = try sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    defer sys.close(sink);
    defer sys.close(@intCast(saved_out));
    try std.testing.expect(linux.errno(linux.dup2(sink, 1)) == .SUCCESS);
    defer _ = linux.dup2(@intCast(saved_out), 1);
    try std.testing.expectEqual(status_ok, cmdList(rc, &.{}));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
    try std.testing.expectEqual(status_failed, verifyInstalledClosures(rc, null, false));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
}

test "auditStagedElfs refuses a damaged ELF file and frees its buffers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-audit-bad-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const stage = try std.fs.path.join(setup, &.{ root, "stage" });
    const lib = try std.fs.path.join(setup, &.{ stage, "lib" });
    try common.atomic.makedirs(lib);
    var damaged = std.mem.zeroes([64]u8);
    @memcpy(damaged[0..4], "\x7fELF");
    const fd = try sys.openat(fsx.cwd, try std.fs.path.join(setup, &.{ lib, "bad.so" }), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, &damaged);

    var bufs = try closure_plan.IterBufs.init(setup);
    try std.testing.expectError(error.ElfCheckFailed, auditStagedElfs(bufs.allocator(), stage, "/old", "/new"));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
}
