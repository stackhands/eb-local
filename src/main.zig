//! eb-local: install and build software on top of EESSI into a directory you
//! own. Configuration is layered TOML (see config.zig); secrets come from the
//! environment, owner-only files or nimvault (see secrets.zig).
const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const cli = common.cli;
/// The part of TOML the configuration files are written in.
pub const toml = @import("toml.zig");
/// The settings in force, and where each came from.
pub const config = @import("config.zig");
/// Where a secret's value comes from, and its removal from the logs.
pub const secrets = @import("secrets.zig");
/// The site file templates `eb-local site` renders.
pub const sites = @import("sites.zig");
/// Where a build may write: the allocation's node-local mount and the prefix.
pub const storage = @import("storage.zig");
const testscratch = @import("testscratch.zig");
/// The RPATH wrappers `dev` writes for compilers without a build environment.
pub const rpath = @import("rpath.zig");
/// `eb-local check`: what a program needs, and where it finds it.
pub const elfcheck = @import("elfcheck.zig");
/// `eb-local audit-isa`: instructions a CPU target cannot run.
pub const isa_audit = @import("isa_audit.zig");
/// `eb-local eb`: EasyBuild through EESSI-extend, without a site file.
pub const extend = @import("extend.zig");
/// `eb-local __build-launch` and `__extend-launch` run Lmod and eb with no shell.
pub const launcher = @import("launcher.zig");
const envapply = @import("envapply.zig");
const envundo = @import("envundo.zig");
const legacy_explain = @import("legacy_explain.zig");
/// `eb-local lmod-cache`: the spider cache Lmod trusts.
pub const lmodcache = @import("lmodcache.zig");
/// `eb-local modulerc`: operator-selected Lmod defaults, aliases and hides.
pub const modulerc = @import("modulerc.zig");
/// Foreign prefixes and container binds `doctor` reports.
pub const foreign = @import("foreign.zig");
/// CernVM-FS checks for `doctor --cvmfs`. A build does not call them.
pub const cvmfs = @import("cvmfs.zig");
/// `eb-local --cvmfsexec`: the requested command inside cvmfsexec when the repository is absent or a mountrepo mount.
pub const cvmfsexec = @import("cvmfsexec.zig");
/// `dev --static`: real compilers, static flags and the link shim.
pub const staticlink = @import("staticlink.zig");
/// MPI transport checks for `doctor --mpi`. A build does not call them.
pub const mpi = @import("mpi.zig");
/// `--cpu-target`: targets, profiles, routes and the preflight decision.
pub const cpumask = @import("cpumask.zig");
/// `eb-local overlay`: declarative site overlays for upstream easyconfigs.
pub const recipe_overlay = @import("recipe_overlay.zig");
/// `eb-local __vm-run`: a command under a virtual CPU that presents a target.
pub const vm = @import("vm.zig");
/// `eb-local __site`: the site acceptance, replacement and release tools behind the POSIX shims.
pub const site_shim = @import("site.zig");
/// `eb-local __plan-check`: what the Zig launcher decides from `eb -D`.
pub const plan_check = @import("plan_check.zig");
/// `eb-local mirror`: a partial EESSI copy for a host without CernVM-FS.
pub const mirror = @import("mirror.zig");
/// `eb-local readiness`: the EESSI client mount and local-module precedence.
pub const readiness = @import("readiness.zig");
/// The rewrite table of the loader hook, which `forward-map` writes.
pub const forward_map = @import("forward_map.zig");
/// Whether `env` and `dev` may name the loader hook of a prefix in `LD_AUDIT`.
pub const hook_trust = @import("hook_trust.zig");
/// The run path of an ELF file led to a forwarder relative to the file, for `rebind`.
pub const rebind_origin = @import("rebind_origin.zig");
/// `eb-local forward-exec`: a command with forwarder targets over the base directories.
pub const forward_exec = @import("forward_exec.zig");
/// Deterministic PAX tar + gzip/zstd codec for `eb-local closure`.
pub const closure_tar = @import("closure_tar.zig");
/// Pure-Zig OpenSSH SSHSIG Ed25519 signature verifier/signer for closures.
pub const closure_sig = @import("closure_sig.zig");
/// Pure-Zig RFC 9162 Merkle ledger proof verifier for closures.
pub const closure_ledger = @import("closure_ledger.zig");
/// Closure dependency planning, hashing, grant verification, and log scrubbing.
pub const closure_plan = @import("closure_plan.zig");
/// `eb-local closure`: signed, relocatable software closure export/import/promote/exec.
pub const closure = @import("closure.zig");
/// Providers, consumers and shadows: what binds to which installed module.
pub const providers = @import("providers.zig");
/// `--json` for scriptable commands.
const jsonout = @import("jsonout.zig");
const Allocator = std.mem.Allocator;

const tool = "eb-local";
/// The version `eb-local --version` prints, and the release it is.
pub const version = "3.18.0";
const dent_buf_len: usize = 64 * 1024;

const usage_text =
    \\eb-local: install and build software on top of EESSI 2026.06, into a
    \\directory you own.
    \\  Global: --workstation forces managed recipe builds onto private local
    \\          storage on this machine, even when Slurm is present.
    \\
    \\  eb-local <easyconfig> [eb options]   build and install with EasyBuild
    \\  eb-local --explain <easyconfig> [eb options]
    \\                                       a shell replay of the Zig launcher a build runs,
    \\                                       its checks as comments; creates and runs nothing
    \\  eb-local --variant perf|debug <easyconfig> [eb options]
    \\                                       build that easyconfig with debug symbols and frame
    \\                                       pointers (perf) or unoptimised (debug), as a module
    \\                                       whose version ends in -perf or -debug
    \\  eb-local --cpu-target TARGET [--mask auto|cpuid|kvm|tcg] [--mask-allow-archspec-mismatch] [--no-audit | --audit-allow FILE] <easyconfig> [eb options]
    \\                                       build for another CPU target on this machine: TARGET is
    \\                                       an EESSI subdirectory (x86_64/amd/zen4) or its last
    \\                                       component (zen4). The build sees that CPU through the
    \\                                       route --mask picks, refuses to go on when the EESSI
    \\                                       detection, archspec, gcc and CPUID do not all name the
    \\                                       target, and audits the installed binaries for
    \\                                       instructions the target lacks
    \\                                       (--audit-allow FILE adds packages with run-time
    \\                                       dispatch to that audit's list)
    \\  eb-local eb [--] [eb options]        load EESSI-extend and run eb; configured prefix, no Slurm job.
    \\                                       At most one of EESSI_USER_INSTALL, EESSI_PROJECT_INSTALL,
    \\                                       EESSI_SITE_INSTALL, EESSI_CVMFS_INSTALL may be set, and a
    \\                                       present empty value counts as set; with none set,
    \\                                       configuration selects a user or project install.
    \\                                       eb runs only if the module's install path is in the
    \\                                       tree that variable selects
    \\  eb-local --explain eb [--] [eb options]
    \\                                       a shell replay of the Zig launcher eb-local eb runs; runs nothing
    \\  eb-local env [--strict] [--json] [--record | --undo]
    \\                                       lines that make your installed modules visible;
    \\                                       --strict exits when the EESSI init file is missing
    \\                                       (also when EB_LOCAL_ENV_STRICT=1);
    \\                                       --record also exports EB_LOCAL_UNDO, the values before and after;
    \\                                       --undo restores each recorded name that still has its applied value
    \\  eb-local dev [--strict] [--pure] [--replace] [--json] [--buildenv MODULE] [--static[=MODE]] [--envrc] [--lock | --locked] [MODULE...]
    \\                                       the same, plus MODULEs and a build environment,
    \\                                       so gcc, make, cmake and meson just work;
    \\                                       --strict exits when the EESSI init file is missing
    \\                                       (also when EB_LOCAL_ENV_STRICT=1);
    \\                                       --buildenv names the build environment to load;
    \\                                       --static links with the real compilers. MODE is
    \\                                       exec, pie or musl; a bare flag is exec;
    \\                                       --json prints the change as JSON, for env too;
    \\                                       --envrc writes that line to .envrc for direnv;
    \\                                       --pure purges loaded modules and LD_* first;
    \\                                       --replace records prior state and replaces the
    \\                                       modules loaded by an earlier --replace;
    \\                                       --lock records what loads in eb-local.lock,
    \\                                       --locked loads exactly that again
    \\  eb-local leave                       lines that restore the state before dev --replace
    \\  eb-local rpath-wrappers [--for FAMILY | --unwrapped]
    \\                                       lines that put RPATH wrappers for the compilers
    \\                                       on PATH first; dev uses them when no build
    \\                                       environment exists for the loaded compilers.
    \\                                       --unwrapped: only clang, clang++, flang,
    \\                                       flang-new and ld.lld, where no wrapper comes
    \\                                       first; dev adds them after a build environment
    \\  eb-local check [--static | --strict] [--recursive] [--quiet] [--json] FILE...
    \\                                       whether a program or library built here runs here:
    \\                                       its architecture, loader, run paths and libraries,
    \\                                       and which copy of a module each library comes from;
    \\                                       --static fails a loader, a needed library or a run path;
    \\                                       --strict fails a library of a copy that module load
    \\                                       does not give;
    \\                                       --recursive audits resolved DT_NEEDED libraries too
    \\  eb-local check (--module NAME/VERSION... | --dev | --prefix DIR) [--static | --strict] [--recursive] [--quiet] [--json]
    \\                                       the same for every ELF file in those installations,
    \\                                       the dev tree, or DIR; a file that is not ELF is skipped.
    \\                                       --quiet prints a file only when it has a problem
    \\  eb-local audit-isa PATH --target TARGET [--json] [--allow FILE] [--also-allow FILE] [--objdump PATH]
    \\                                       every instruction under PATH that needs a CPU feature
    \\                                       TARGET, an EESSI subdirectory such as x86_64/amd/zen3
    \\                                       or aarch64/neoverse_n1, lacks, per ELF file, with counts;
    \\                                       exit 1 when there is one. --allow FILE replaces the list
    \\                                       of packages with run-time dispatch and --also-allow FILE
    \\                                       adds to it; --objdump names the disassembler
    \\  eb-local submit [--on NAME,...] [--print] <easyconfig> [eb options]
    \\                                       one batch job per node type the site file lists
    \\                                       in build.node_types, each building the recipe for
    \\                                       its CPU target; --print shows the jobs instead.
    \\                                       Deprecated, and removed in 4.0.0: --explain
    \\                                       prints an sbatch line for each node type
    \\  eb-local list [--json] [--size] [NAME[/VERSION]...]
    \\  eb-local list --missing [NAME[/VERSION]...]
    \\                                       what you installed, for which CPU targets, and
    \\                                       what this node's target lacks; --json prints one
    \\                                       line of JSON with schema_version 1; --size prints
    \\                                       the bytes each module occupies on each target;
    \\                                       --json with --size prints one JSON document;
    \\                                       --missing lists only modules missing on this
    \\                                       node's target
    \\  eb-local providers [--json] [--target TARGET] [--prefix DIR]... [NAME[/VERSION]...]
    \\                                       every provider of each module across the layers on
    \\                                       MODULEPATH (user, project, site, base), the active one
    \\                                       marked, with its modification time and consumer count;
    \\                                       a symbolic-link provider shows as forwarder -> TARGET;
    \\                                       without names, only modules with more than one provider.
    \\                                       --prefix names another prefix to read; it repeats
    \\  eb-local consumers NAME/VERSION [--json] [--target TARGET] [--provider DIR] [--kind KIND] [--prefix DIR]...
    \\                                       the installed trees that bind to NAME/VERSION, grouped by
    \\                                       what a change of provider means for them: bypasses the
    \\                                       forwarder, bound by path, follows the name, built in;
    \\                                       a forwarded name ends with a coverage line.
    \\                                       --provider DIR names one provider; --kind filters by
    \\                                       rpath, needed, interp, module, declared, shebang or text
    \\  eb-local adopt NAME/VERSION [--reason TEXT] [--end-condition TEXT] [--target TARGET] [--dry-run] [--explain] [--json]
    \\  eb-local adopt --all-listed [--reason TEXT] [--end-condition TEXT] [--target TARGET] [--dry-run] [--explain] [--json]
    \\                                       make the selected layer's software/NAME/VERSION a link to
    \\                                       the base stack's tree for this CPU target, with eb-staged-rebuild
    \\                                       forward; refuses when the base lacks the module, when the layer
    \\                                       holds a real directory there, and when it is a forwarder already.
    \\                                       --all-listed adopts each base module that forwarders.names
    \\                                       lists and a tree of the prefix uses, or that an entry names as
    \\                                       NAME/VERSION; with --dry-run it prints the commands only
    \\  eb-local takeover EASYCONFIG.eb [--end-condition TEXT] [--run-id ID] [--dry-run] [--explain] [-- ARG...]
    \\                                       prints what a switch of the forwarder reaches (its coverage
    \\                                       line), then builds the easyconfig into a hidden generation
    \\                                       with eb-staged-rebuild run and swaps the link, in the environment
    \\                                       a build gets; ARG... go to eb-staged-rebuild run
    \\  eb-local giveback NAME/VERSION [--reason TEXT] [--expect-lib-change] [--target TARGET] [--dry-run] [--explain] [--json]
    \\                                       point the forwarder at the base tree again, after the same
    \\                                       coverage line and the end condition recorded with the take over
    \\  eb-local rebind NAME/VERSION [--only NAME/VERSION]... [--target TARGET] [--dry-run] [--json]
    \\                                       rewrite the trees of the selected layer that recorded the base
    \\                                       directory of the forwarded NAME/VERSION, so that their files
    \\                                       name the forwarder and follow its next switch with no rebuild;
    \\                                       --only restricts it to the trees named, --dry-run counts the
    \\                                       files and changes nothing
    \\  eb-local forward-map [--write] [--target TARGET] [--explain] [--json]
    \\                                       the table of the loader hook for the selected layer: a line
    \\                                       BASE_DIR<TAB>FORWARDER_DIR for each forwarder that stands in
    \\                                       front of a base copy. With the hook in LD_AUDIT, a load that
    \\                                       a base-built library or plugin makes from the base directory
    \\                                       goes to the forwarder. --write puts the hook and the table in
    \\                                       the layer; --explain prints the variables and the linker flag
    \\  eb-local forward-exec [--target TARGET] [--share KEY | --no-share] [--dry-run] [--explain] [--] COMMAND [ARGUMENT...]
    \\                                       run COMMAND in a user and mount namespace where each forwarder
    \\                                       of the selected layer that points away from the base has its
    \\                                       target bound read-only over the base directory, so programs of
    \\                                       the base stack map it too. Tasks of one Slurm job or PMIx
    \\                                       namespace on a node share one namespace; --share names another
    \\                                       key. --dry-run and --explain print the bwrap and unshare lines
    \\  eb-local doctor [--json] [--strict] [--workspace PATH] [--cvmfs] [--cvmfs-parallel N] [--mpi] [--profiling] [--cpu-target TARGET]
    \\                                       what in this shell, node or configuration would
    \\                                       stop a build or a module load; changes nothing;
    \\                                       --json prints one line of JSON with schema_version 1.
    \\                                       --strict exits 1 on warn lines as well as FAIL.
    \\                                       --workspace probes PATH without starting a build.
    \\                                       --cvmfs checks the CernVM-FS client and how it is mounted.
    \\                                       --cvmfs-parallel N (1 to 8) reads repository
    \\                                       metadata from N tasks inside an allocation.
    \\                                       --mpi reports libfabric and UCX, and inside an
    \\                                       allocation runs a two-rank hello per approved transport
    \\                                       --profiling reports whether perf may sample and
    \\                                       debuggers attach, and finds perf, valgrind and gdb
    \\                                       --cpu-target TARGET reports whether this machine can
    \\                                       present TARGET, and by which route
    \\  eb-local lmod-cache --modulepath DIR[:DIR] --cache-dir DIR
    \\                      --timestamp FILE [--spider CMD] [--verify]
    \\                                       write Lmod's spiderT.lua for those module
    \\                                       directories, and a timestamp one second
    \\                                       older, so Lmod trusts the cache. A spider
    \\                                       that fails leaves both files unchanged.
    \\                                       --spider names the spider program;
    \\                                       default: spider. --verify compares
    \\                                       cached and uncached module inventories.
    \\                                       Does not read the site file
    \\  eb-local lmod-cache --prefix DIR [--eessi-version VER] [--update-cmd CMD]
    \\                      [--dry-run]
    \\                                       for every CPU target under DIR, refresh
    \\                                       .lmod/cache with Lmod's cache updater
    \\                                       (like EESSI's update_lmod_caches.sh).
    \\                                       --dry-run lists targets; existing
    \\                                       --modulepath mode is unchanged
    \\  eb-local modulerc --module-tree DIR [--default MODULE]...
    \\                     [--alias NAME=MODULE]... [--hide MODULE]... [--dry-run | --check] [--json]
    \\                                       write DIR/.modulerc.lua with the
    \\                                       defaults, aliases and hidden versions named;
    \\                                       preserve other lines. --dry-run prints the file;
    \\                                       --check reports drift and writes nothing;
    \\                                       --json prints one line of JSON with schema_version 1
    \\  eb-local clean [--logs-older-than DAYS] [--no-logs] [--sources] [--workspaces]
    \\                 [--dry-run] [--delete] [--json]
    \\                                       remove what eb-local left behind; --no-logs
    \\                                       leaves the logs; --json prints one line of JSON
    \\  eb-local config [--check | --env | --get KEY] [--json]
    \\                                       the settings in force and where each came from;
    \\                                       --check also reads every secret (values not shown);
    \\                                       --env prints them as EB_LOCAL_* lines for export;
    \\                                       --get prints one resolved key's value (secret sources only);
    \\                                       --json is for the default output or --check, not --env or --get
    \\  eb-local profiles [--json]           the profiles the configuration defines; --json
    \\                                       prints one line of JSON with schema_version 1
    \\  eb-local uninstall NAME/VERSION... [--target TARGET] [--dry-run] [--delete]
    \\                                       [--usage-log FILE] [--prefix DIR]... [--force-with-consumers]
    \\                                       remove an installation and its module file, for
    \\                                       every CPU target (or only TARGET), to the trash with
    \\                                       rtrash. --usage-log asks eb-keep-logs whether the
    \\                                       prefix is in FILE, and removes nothing when that exits 2.
    \\                                       It also removes nothing while an installed tree in this
    \\                                       prefix or a --prefix binds to it by path, unless
    \\                                       --force-with-consumers
    \\  eb-local restore NAME/VERSION... [--dry-run]
    \\                                       bring them back from the trash, read-only again
    \\  eb-local site [list | show NAME | install NAME | check FILE] [--set KEY=VALUE]... [--to FILE] [--force]
    \\                                       a site file from a template built in, or from a
    \\                                       template file (a NAME with a slash); install
    \\                                       writes config.toml beside this program, mode 644;
    \\                                       site list takes --json for machine-readable output
    \\  eb-local overlay materialize --overlay FILE --base PATH [--out-dir DIR] [--dry-run | --check]
    \\                                       apply a digest-pinned overlay; writes a materialized
    \\                                       easyconfig and provenance.toml, or refuses when the
    \\                                       base digest changed; --dry-run validates and lists
    \\                                       the outputs without writing them; --check reports drift
    \\                                       and writes nothing
    \\  eb-local overlay bump [--eb-stack PATH] [--] [eb-stack package bump options...]
    \\  eb-local overlay plan [--eb-stack PATH] [--] [eb-stack package plan options...]
    \\                                       run eb-stack package bump or plan by subprocess only
    \\  eb-local mirror plan --target CPU... [--module NAME...] [--output FILE]
    \\                                       where EESSI is mounted, list the paths that the
    \\                                       named modules need for each CPU target
    \\  eb-local mirror sync --plan FILE DEST
    \\                                       copy them with rsync, or as a tar stream to - (stdout)
    \\  eb-local mirror missing --plan FILE [--mirror DIR] [--output FILE]
    \\                                       list the paths of a plan that a copy lacks, a plan
    \\                                       that tops the copy up without rewriting it
    \\  eb-local mirror exec [--mirror DIR] [--] COMMAND...
    \\                                       run COMMAND with the copy read-only at the EESSI path,
    \\                                       in a user namespace, on a host without CernVM-FS;
    \\                                       EB_LOCAL_MIRROR names the copy without --mirror
    \\  eb-local readiness [--repo PATH] [--prefix PATH] [--mountinfo FILE]
    \\                                       check the EESSI client mount and that local
    \\                                       modules precede EESSI on MODULEPATH
    \\  eb-local closure <plan|have|export|verify|import|promote|publish|list|sign|exec|view> [options]
    \\                                       package, sign, verify, relocate, promote, or execute
    \\                                       self-contained software closures across user prefixes,
    \\                                       shared project trees, and air-gapped hosts;
    \\                                       closure ACTION --help lists the options of one
    \\                                       action
    \\  eb-local closure publish MODULE --to DIR [--target CPU] [--mode M] [--no-elfcheck]
    \\        [--staged OPT]... [--json] [-- RECIPE [eb options]]
    \\                                       promote MODULE into a project tree, or rebuild it
    \\                                       there beside the live tree with eb-staged-rebuild
    \\  eb-local help | --version
    \\
    \\Every configured command, including eb, takes --profile NAME, --project DIR
    \\(a shared project directory instead of $HOME/eessi), --config FILE and
    \\--workstation. The last forces managed builds onto this machine's disk.
    \\Use env and dev with eval:
    \\
    \\  eval "$(eb-local env)"
    \\  eval "$(eb-local dev FFTW/3.3.10-GCC-15.2.0)"
    \\
    \\Configuration: the site file (the first of config.toml beside this program
    \\or its checkout root, /etc/eb-local/config.toml, eb-local.conf beside this
    \\program or its checkout root, and /etc/eb-local.conf), then
    \\~/.config/eb-local/config.toml,
    \\then EB_LOCAL_* variables (EB_LOCAL_SECRET_NAME=SOURCE for a secret),
    \\then options. Without sbatch on PATH or a nonempty SLURM_* variable,
    \\managed builds use private workstation storage automatically. Otherwise
    \\they use the allocation's own node-local mount; a successful build removes its workspace unless
    \\EB_LOCAL_KEEP_WORK=1. Secrets reach eb's environment only, and logs
    \\written during a build are cleaned of them. A build gets every secret,
    \\unless build.secrets or EB_LOCAL_BUILD_SECRETS names the ones it gets.
    \\
    \\--config FILE, or EB_LOCAL_CONFIG=FILE without it, is read in place of the
    \\site file when root or this program's owner owns it, otherwise in place of
    \\your ~/.config/eb-local/config.toml when you own it; the other file is
    \\still read, and only a site file may set the storage settings.
    \\
    \\The eb-local script in a source checkout resolves its real directory,
    \\tries zig-out/bin/eb-local there, then searches each PATH directory for
    \\another eb-local.
    \\
;

const cvmfsexec_help =
    \\  eb-local --cvmfsexec COMMAND...      run COMMAND inside cvmfsexec when the
    \\                                       CernVM-FS repository is absent or a
    \\                                       mountrepo mount
    \\
;

/// What `help`, `-h` and `--help` print: `usage_text` with the `--cvmfsexec` entry.
/// A build without an easyconfig prints `usage_text` alone.
const help_text = blk: {
    @setEvalBranchQuota(200_000);
    const at = std.mem.indexOf(u8, usage_text, "  eb-local help | --version\n") orelse @compileError("usage is missing the help line");
    break :blk usage_text[0..at] ++ cvmfsexec_help ++ usage_text[at..];
};

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    cli.die(tool, fmt, args);
}

fn oom() noreturn {
    die("out of memory", .{});
}

fn warn(comptime fmt: []const u8, args: anytype) void {
    cli.err(tool ++ ": " ++ fmt ++ "\n", args);
}

/// The list of what a command would change did not reach standard output, so
/// the command changes nothing.
fn unlisted(done: []const u8) u8 {
    warn("standard output is not writable; nothing was {s}", .{done});
    return 1;
}

var stdout: cli.Stdout = .{ .tool = tool };

/// Set in main from EB_LOCAL_TEST_STDOUT_WRITES, only in the test artifact:
/// that many writes to standard output succeed, and the next one and every
/// one after it fail as a full disk would, so a test can fail the write that
/// follows any given one.
var test_stdout_writes: ?usize = null;

fn emit(bytes: []const u8) bool {
    if (comptime build_options.test_ops) {
        if (test_stdout_writes) |left| {
            if (left == 0) {
                stdout.fd = sys.openat(linux.AT.FDCWD, "/dev/full", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0) catch stdout.fd;
                test_stdout_writes = null;
            } else {
                test_stdout_writes = left - 1;
            }
        }
    }
    return stdout.write(bytes);
}

/// `fmt` and a newline in `buf`, or on `a` when `buf` is too small. Running
/// out of memory is an error to the caller, not a failed write.
fn formatLine(a: Allocator, buf: []u8, comptime fmt: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
    if (std.fmt.bufPrint(buf, fmt ++ "\n", args)) |s| return s else |_| {}
    return std.fmt.allocPrint(a, fmt ++ "\n", args);
}

fn say(comptime fmt: []const u8, args: anytype) void {
    if (stdout.failed) return;
    var buf: [4096]u8 = undefined;
    const s = formatLine(std.heap.page_allocator, &buf, fmt, args) catch oom();
    defer if (@intFromPtr(s.ptr) != @intFromPtr(&buf)) std.heap.page_allocator.free(s);
    _ = emit(s);
}

test "formatLine reports running out of memory instead of a failed write" {
    var small: [4]u8 = undefined;
    var big: [64]u8 = undefined;

    var never = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectEqualStrings("fits\n", try formatLine(never.allocator(), &big, "{s}", .{"fits"}));
    try std.testing.expect(!never.has_induced_failure);
    try std.testing.expectError(error.OutOfMemory, formatLine(never.allocator(), &small, "{s}", .{"too long for it"}));
    try std.testing.expect(never.has_induced_failure);

    var plenty = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const heap = try formatLine(plenty.allocator(), &small, "{s}", .{"too long for it"});
    defer std.testing.allocator.free(heap);
    try std.testing.expectEqualStrings("too long for it\n", heap);
}

const Ctx = struct {
    a: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    envp: proc.Envp,
    cwd: []const u8,
    argv0: []const u8 = "",
};

// ---- shell output ---------------------------------------------------------

fn q(a: Allocator, s: []const u8) []const u8 {
    return common.pytext.shellQuote(a, s) catch oom();
}

fn str(a: Allocator, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(a, f, args) catch oom();
}

const install_vars = [_][]const u8{
    "EESSI_CVMFS_INSTALL",               "EESSI_SITE_INSTALL",            "EESSI_USER_INSTALL",
    "EESSI_PROJECT_INSTALL",             "EESSI_SITE_SOFTWARE_PREFIX",    "EESSI_SOFTWARE_SUBDIR_OVERRIDE",
    "EESSI_ACCELERATOR_TARGET_OVERRIDE", "EESSI_OVERRIDE_GPU_CHECK",      "EASYBUILD_INSTALLPATH",
    "EASYBUILD_INSTALLPATH_SOFTWARE",    "EASYBUILD_INSTALLPATH_MODULES", "EASYBUILD_PREFIX",
};

/// How many names each `unset` line `env` and a build print takes, in the
/// order of `install_vars`: four names, one name, three names, four names.
const install_unset_groups = [_]usize{ 4, 1, 3, 4 };

comptime {
    var n: usize = 0;
    for (install_unset_groups) |size| n += size;
    std.debug.assert(n == install_vars.len);
}

/// The names `env` and a build unset: `install_vars`. The test artifact
/// takes another list of as many names from EB_LOCAL_TEST_INSTALL_VARS, so a
/// test sees both read one list.
fn installNames(a: Allocator, c: Ctx) []const []const u8 {
    if (build_options.test_ops) if (nonEmpty(c.env.get("EB_LOCAL_TEST_INSTALL_VARS"))) |value| {
        var names: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeScalar(u8, value, ' ');
        while (words.next()) |word| {
            for (word) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return &install_vars;
            names.append(a, word) catch oom();
        }
        if (names.items.len == install_vars.len) return names.items;
    };
    return &install_vars;
}

/// The `unset` lines for `names`, grouped as `install_unset_groups` says.
fn installUnsetLines(a: Allocator, names: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var next: usize = 0;
    for (install_unset_groups) |size| {
        out.appendSlice(a, "unset") catch oom();
        for (names[next .. next + size]) |name| out.print(a, " {s}", .{name}) catch oom();
        out.append(a, '\n') catch oom();
        next += size;
    }
    return out.items;
}

/// What, left in a shell, sends a later load of EESSI-extend, or eb after
/// it, somewhere else: EESSI-extend sets the other install variables itself.
const leftover_vars = [_][]const u8{
    "EESSI_USER_INSTALL",             "EESSI_PROJECT_INSTALL",         "EESSI_SITE_INSTALL", "EESSI_CVMFS_INSTALL",
    "EASYBUILD_INSTALLPATH_SOFTWARE", "EASYBUILD_INSTALLPATH_MODULES",
};

const Place = struct {
    prefix: []const u8,
    project: bool,
};

/// The configured user or project install selected by `place`. Env, builds,
/// eb and doctor all use this value, so they cannot disagree about the
/// variable that names the configured prefix.
const ConfiguredInstall = struct {
    prefix: []const u8,
    mode: extend.Mode,

    fn variable(self: ConfiguredInstall) []const u8 {
        return extend.variable(self.mode);
    }

    fn exportLine(self: ConfiguredInstall, a: Allocator) []const u8 {
        return str(a, "export {s}={s}\n", .{ self.variable(), q(a, self.prefix) });
    }

    fn setting(self: ConfiguredInstall) []const u8 {
        return if (self.mode == .project) "project" else "prefix";
    }
};

fn configuredInstall(p: Place) ConfiguredInstall {
    return .{ .prefix = p.prefix, .mode = if (p.project) .project else .user };
}

fn matchesConfiguredInstall(c: Ctx, configured: ConfiguredInstall, selected: extend.Selection, value: []const u8) bool {
    if (selected.mode != configured.mode) return false;
    const explicit = storage.canonical(c.a, value, c.cwd) catch return false;
    return std.mem.eql(u8, explicit, configured.prefix);
}

/// What `eb-local env` set, if NAME=VALUE is that: its install variable,
/// naming P's prefix, or, when the extension env loads for a prefix that
/// exists is loaded, the install path it chose in the prefix's versions
/// tree, or the EasyBuild prefix it sets beside that path.
fn ownInstallVar(c: Ctx, s: config.Settings, p: Place, name: []const u8, value: []const u8) ?[]const u8 {
    const mine = configuredInstall(p).variable();
    if (std.mem.eql(u8, name, mine)) {
        return if (std.mem.eql(u8, storage.canonical(c.a, value, c.cwd) catch oom(), p.prefix)) "names your prefix, as eb-local env sets it" else null;
    }
    const is_path = std.mem.eql(u8, name, "EASYBUILD_INSTALLPATH");
    if (!is_path and !std.mem.eql(u8, name, "EASYBUILD_PREFIX")) return null;
    if (!moduleLoaded(c, s.extend_module.value)) return null;
    const installpath = nonEmpty(c.env.get("EASYBUILD_INSTALLPATH")) orelse return null;
    const versions = std.fs.path.join(c.a, &.{ p.prefix, "versions" }) catch oom();
    const path = storage.canonical(c.a, installpath, c.cwd) catch oom();
    if (!storage.under(path, versions) or std.mem.eql(u8, path, versions)) return null;
    return if (is_path) "is in your prefix, as EESSI-extend sets it when eb-local env loads it" else "is EESSI-extend's own, set when eb-local env loads it";
}

fn isModule(module: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, module, name)) return true;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
    return std.mem.startsWith(u8, module, name) and module.len > name.len and module[name.len] == '/';
}

/// Whether Lmod lists MODULE, a name or a name and version, as loaded.
fn moduleLoaded(c: Ctx, module: []const u8) bool {
    var it = std.mem.splitScalar(u8, c.env.get("LOADEDMODULES") orelse "", ':');
    while (it.next()) |m| if (isModule(m, module)) return true;
    return false;
}

test "isModule matches an unversioned name or the exact configured module" {
    try std.testing.expect(isModule("EESSI/2026.06", "EESSI"));
    try std.testing.expect(isModule("EESSI/2026.06", "EESSI/2026.06"));
    try std.testing.expect(!isModule("EESSI/2026.06/debug", "EESSI/2026.06"));
}

/// Before `env` or `dev` lines run, optionally refuse when CVMFS has not mounted EESSI.
const env_strict_prelude =
    \\repo=${EESSI_CVMFS_REPO:-/cvmfs/software.eessi.io}
    \\ver=${EESSI_VERSION:-2026.06}
    \\init=${repo}/versions/${ver}/init/lmod/bash
    \\if [[ ! -e $init ]]; then
    \\  echo "eb-local: missing ${init}; mount EESSI with CVMFS, use the EESSI container, or set EESSI_CVMFS_REPO and EESSI_VERSION." >&2
    \\  exit 2
    \\elif [[ ! -f $init || ! -r $init ]]; then
    \\  echo "eb-local: cannot read ${init}; mount EESSI with CVMFS, use the EESSI container, or set EESSI_CVMFS_REPO and EESSI_VERSION." >&2
    \\  exit 2
    \\fi
    \\
;

/// `dev --pure`: start from no loaded modules and no loader variables, so
/// what the shell had before does not reach the build environment. Sticky
/// modules stay, as `module purge` leaves them.
const pure_prelude =
    \\module purge >/dev/null 2>&1 || true
    \\unset LD_LIBRARY_PATH LD_PRELOAD LD_AUDIT
    \\
;

/// The wrapper makes a missing module command fail the evaluated lines without
/// ending an interactive shell or applying a partial environment.
const module_missing =
    \\type module >/dev/null 2>&1 || {
    \\    echo "eb-local: no module command found; the lines change nothing" >&2
    \\    return 1
    \\}
    \\
;

fn environmentLines(c: Ctx, s: config.Settings, p: Place, pure: bool, setup: []const u8) []const u8 {
    return environmentPrelude(c, s, p, pure, setup, true);
}

/// `load_extend` is false when a dev lock already names the extension, so the
/// prelude does not load it again. The lock loads that module once, inside
/// the CPU target guard.
fn environmentPrelude(c: Ctx, s: config.Settings, p: Place, pure: bool, setup: []const u8, load_extend: bool) []const u8 {
    const a = c.a;
    const install = configuredInstall(p);
    var out: std.ArrayList(u8) = .empty;
    const add = struct {
        fn f(al: Allocator, o: *std.ArrayList(u8), text: []const u8) void {
            o.appendSlice(al, text) catch oom();
            // A Zig multiline string does not keep a newline after its last line.
            if (text.len > 0 and text[text.len - 1] != '\n') o.append(al, '\n') catch oom();
        }
    }.f;
    add(a, &out, lmod_init);
    add(a, &out, module_missing);
    add(a, &out, setup);
    if (pure) add(a, &out, pure_prelude);
    add(a, &out, str(a, "module unload {s} >/dev/null 2>&1 || true\n", .{q(a, s.extend_module.value)}));
    add(a, &out, installUnsetLines(a, installNames(a, c)));
    add(a, &out, install.exportLine(a));
    // [eessi] settings before the stack loads: the EESSI module and its
    // hooks read them then.
    for (s.eessi.items) |v| add(a, &out, str(a, "export {s}={s}\n", .{ v.name, q(a, v.value) }));
    add(a, &out, str(a, "eb_local_stack={s}\n", .{q(a, s.stack_module.value)}));
    add(a, &out, eessi_modules ++ "unset eb_local_stack\n");
    // Lmod finds every module of a load before it loads any, and the
    // extension is on MODULEPATH only once the stack is loaded, so each has
    // a load of its own. EESSI-extend refuses an install directory that does
    // not exist; before the first install there are no modules of yours to
    // show, so the stack is loaded alone.
    add(a, &out, str(a, "module load {s}\n", .{q(a, s.stack_module.value)}));
    // Tasks run with the CPU target eessi-arch-guard selects, which can be
    // below the one EESSI detects; where the guard is installed, it moves the
    // stack there before EESSI-extend reads its install path.
    add(a, &out,
        \\if command -v eessi-arch-guard >/dev/null 2>&1; then
        \\    if _eb_local_arch_delta=$(eessi-arch-guard --shell); then
        \\        eval "$_eb_local_arch_delta"
        \\        unset _eb_local_arch_delta
        \\    else
        \\        local _eb_local_arch_status=$?
        \\        unset _eb_local_arch_delta
        \\        if [ -n "${eb_local_dev_saved_base+x}" ]; then
        \\            EB_LOCAL_DEV_SAVED=$(printf '%s\nactive:%s' "$eb_local_dev_saved_base" "${LOADEDMODULES-}")
        \\            export EB_LOCAL_DEV_SAVED
        \\            unset eb_local_dev_saved_base
        \\        fi
        \\        return "$_eb_local_arch_status"
        \\    fi
        \\fi
        \\
    );
    if (load_extend) {
        const exists_dir = if (fsx.statAt(fsx.cwd, p.prefix, true)) |st| st.isDir() else |_| false;
        if (exists_dir) add(a, &out, str(a, "module load {s}\n", .{q(a, s.extend_module.value)}));
    }
    // build.site_toolchains under the version the stack set, as a build
    // exports it, so eb run by hand after env or dev accepts them too.
    if (s.site_toolchains.value.len > 0) {
        const json = config.toolchainsJson(a, s.site_toolchains.value) catch oom();
        add(a, &out, str(a,
            \\if [ -n "${{EESSI_VERSION-}}" ]; then
            \\    export "EESSI_SITE_TOP_LEVEL_TOOLCHAINS_$(printf %s "$EESSI_VERSION" | tr . _)="{s}
            \\fi
            \\
        , .{q(a, json)}));
    }
    // Last, after every module is loaded: the loader hook is then in the
    // processes started from the shell, not in the ones that set it up.
    add(a, &out, hookEnvLines(c, s, p, pure));
    return out.items;
}

/// Run `body` in one function so a guard can return without exiting the
/// evaluating shell. Strict setup remains outside the wrapper.
fn shellApply(a: Allocator, body: []const u8) []const u8 {
    const nl = if (body.len == 0 or body[body.len - 1] != '\n') "\n" else "";
    return str(a,
        \\eb_local_apply() {{
        \\    local _eb_local_wrap eb_local_family eb_local_buildenv eb_local_level
        \\{s}{s}}}
        \\eb_local_apply
        \\_eb_local_status=$?
        \\unset -f eb_local_apply
        \\eval "unset _eb_local_status; (exit $_eb_local_status)"
        \\
    , .{ body, nl });
}

fn emittedLines(a: Allocator, strict: bool, body: []const u8) []const u8 {
    const applied = shellApply(a, body);
    if (!strict) return applied;
    return str(a, "{s}{s}", .{ env_strict_prelude, applied });
}

fn nowSecs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

fn isTerminal(fd: sys.fd_t) bool {
    var t: linux.termios = undefined;
    return linux.errno(linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&t))) == .SUCCESS;
}

fn evalHint(words: []const u8) void {
    if (isTerminal(1)) {
        warn("these lines change nothing until the shell runs them:", .{});
        cli.err("  eval \"$(eb-local {s})\"\n", .{words});
    }
}

/// The command that reproduces this environment: the config file, profile,
/// project and (for dev) buildenv that selected it, shell-quoted, options
/// before the command. A hint that drops them tells the reader to eval a
/// different environment.
fn replay(a: Allocator, command: []const u8, s: config.Settings, g: Global, canonical_prefix: []const u8, extra: []const []const u8) []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (g.config_file) |p| parts.appendSlice(a, &.{ "--config", q(a, p) }) catch oom();
    if (s.profile) |p| parts.appendSlice(a, &.{ "--profile", q(a, p) }) catch oom();
    if (s.project.value != null) parts.appendSlice(a, &.{ "--project", q(a, canonical_prefix) }) catch oom();
    parts.append(a, command) catch oom();
    if (std.mem.eql(u8, command, "--explain")) {
        if (g.variant) |v| parts.appendSlice(a, &.{ "--variant", v }) catch oom();
        parts.appendSlice(a, maskOptionWords(a, g)) catch oom();
    }
    if (std.mem.eql(u8, command, "dev")) {
        if (g.pure) parts.append(a, "--pure") catch oom();
        if (g.replace) parts.append(a, "--replace") catch oom();
        if (g.locked) parts.append(a, "--locked") catch oom();
        if (g.buildenv) |p| parts.appendSlice(a, &.{ "--buildenv", q(a, p) }) catch oom();
        if (g.static_mode) |m| {
            if (std.mem.eql(u8, m, "exec")) parts.append(a, "--static") catch oom() else parts.append(a, str(a, "--static={s}", .{m})) catch oom();
        }
        for (extra) |m| parts.append(a, q(a, m)) catch oom();
    }
    return std.mem.join(a, " ", parts.items) catch oom();
}

// ---- configuration files --------------------------------------------------

fn selfExe(buf: *[sys.path_max]u8) ?[]const u8 {
    const n = linux.readlinkat(linux.AT.FDCWD, "/proc/self/exe", buf, buf.len);
    if (linux.errno(n) != .SUCCESS or n == 0 or n >= buf.len) return null;
    return buf[0..n];
}

fn selfDir(a: Allocator) []const u8 {
    var buf: [sys.path_max]u8 = undefined;
    const exe = selfExe(&buf) orelse return "/";
    return a.dupe(u8, std.fs.path.dirname(exe) orelse "/") catch oom();
}

/// Directory containing the invoked symlink (e.g. `~/.local/bin` when
/// `~/.local/bin/eb-local -> ../opt/eb-local-<ver>/bin/eb-local`), when it
/// differs from `self_dir`. Only trusted when the link entry is owned by root
/// or `selfOwner()` and resolves to the same device and inode as `/proc/self/exe`.
fn invokeDir(c: Ctx, self_dir: []const u8) ?[]const u8 {
    if (c.argv0.len == 0) return null;
    const invoked: []const u8 = if (std.mem.indexOfScalar(u8, c.argv0, '/') != null) blk: {
        if (c.argv0[0] == '/') break :blk c.argv0;
        break :blk std.fs.path.join(c.a, &.{ c.cwd, c.argv0 }) catch oom();
    } else (proc.which(c.a, c.argv0, c.env.get("PATH") orelse "/usr/bin:/bin") catch null) orelse return null;

    var exe_buf: [sys.path_max]u8 = undefined;
    const exe = selfExe(&exe_buf) orelse return null;
    const self_st = fsx.statAt(fsx.cwd, exe, true) catch return null;
    const link_st = fsx.statAt(fsx.cwd, invoked, false) catch return null;
    const owner = selfOwner();
    if (link_st.uid != 0 and link_st.uid != owner) return null;
    const target_st = fsx.statAt(fsx.cwd, invoked, true) catch return null;
    if (target_st.dev != self_st.dev or target_st.ino != self_st.ino) return null;

    const raw_parent = std.fs.path.dirname(invoked) orelse return null;
    var parent_buf: [sys.path_max]u8 = undefined;
    const parent = fsx.realpath(fsx.cwd, raw_parent, &parent_buf) catch raw_parent;
    if (std.mem.eql(u8, parent, self_dir)) return null;
    return c.a.dupe(u8, parent) catch oom();
}

/// Set in main from EB_LOCAL_TEST_SELF_OWNER, only in the test artifact,
/// so a test can make this program look installed by another account.
var test_self_owner: ?linux.uid_t = null;

fn selfOwner() linux.uid_t {
    if (comptime build_options.test_ops) {
        if (test_self_owner) |u| return u;
    }
    var buf: [sys.path_max]u8 = undefined;
    const exe = selfExe(&buf) orelse return 0;
    const st = fsx.statAt(fsx.cwd, exe, true) catch return 0;
    return st.uid;
}

const Trust = enum { site, user };

/// Read a configuration file that may steer builds: a regular file, not a
/// symbolic link, not writable by group or others, owned by root or this
/// program's owner (a site file) or by the caller (a user file). A site
/// file the caller owns is refused unless the caller owns the program too:
/// only the site file sets the storage settings and build.site_toolchains.
/// A file that fails is an error, never skipped.
fn readTrusted(c: Ctx, path: []const u8, kind: Trust) []const u8 {
    const opened = openConfig(path);
    defer sys.close(opened.fd);
    const uid = opened.stat.uid;
    switch (kind) {
        .site => {
            const owner = selfOwner();
            if (uid != 0 and uid != owner)
                die("{s} is owned by uid {d} and is not used: a site file belongs to root or to this program's owner (uid {d})", .{ path, uid, owner });
        },
        .user => if (uid != linux.getuid())
            die("{s} is owned by uid {d} and is not used: your configuration file belongs to you (uid {d})", .{ path, uid, linux.getuid() }),
    }
    return fsx.readAll(c.a, opened.fd, 1 << 20) catch |e| die("cannot read {s} ({s})", .{ path, storage.describeError(e) });
}

const Opened = struct { fd: sys.fd_t, stat: fsx.Stat };

/// A configuration file: a regular file, not a symbolic link, not writable
/// by group or others. A file that fails is an error, never skipped.
fn openConfig(path: []const u8) Opened {
    const lst = fsx.statAt(fsx.cwd, path, false) catch |e| die("cannot open {s} ({s})", .{ path, storage.describeError(e) });
    if (lst.isLink()) die("{s} is a symbolic link; a configuration file must be a regular file", .{path});
    const opened = fsx.openRegular(fsx.cwd, path, false) catch |e| die("cannot open {s} ({s})", .{ path, storage.describeError(e) });
    if (opened.stat.mode & 0o022 != 0) die("{s} is writable by group or others and is not used; chmod go-w it", .{path});
    return .{ .fd = opened.fd, .stat = opened.stat };
}

/// The layer a file named with --config or EB_LOCAL_CONFIG belongs to: a
/// site file when root or this program's owner owns it, a user file when
/// the caller does. Only a site file may set [storage], so a user cannot
/// point builds at a shared file system by naming a file of their own.
fn explicitTrust(path: []const u8) Trust {
    const opened = openConfig(path);
    defer sys.close(opened.fd);
    const uid = opened.stat.uid;
    if (uid == 0 or uid == selfOwner()) return .site;
    if (uid == linux.getuid()) return .user;
    die("{s} is owned by uid {d} and is not used", .{ path, uid });
}

fn exists(path: []const u8) bool {
    _ = fsx.statAt(fsx.cwd, path, false) catch return false;
    return true;
}

fn sourceFrom(c: Ctx, path: []const u8, kind: Trust) config.Source {
    const raw = readTrusted(c, path, kind);
    const layer: config.Layer = if (kind == .site) .site else .user;
    if (std.mem.endsWith(u8, path, ".toml")) return .{ .path = path, .text = raw, .layer = layer };
    var d: config.Diagnostic = .{};
    const text = config.legacyToToml(c.a, raw, &d) catch |e| switch (e) {
        error.Invalid => die("{s}: {s}", .{ path, d.message }),
        error.OutOfMemory => oom(),
    };
    return .{ .path = path, .text = text, .layer = layer };
}

const Global = struct {
    profile: ?[]const u8 = null,
    project: ?[]const u8 = null,
    config_file: ?[]const u8 = null,
    buildenv: ?[]const u8 = null,
    /// Print a shell replay of the Zig launcher a build or `eb-local eb` runs, and run nothing.
    explain: bool = false,
    /// Force a managed build to use this machine's private local storage.
    workstation: bool = false,
    /// `--variant NAME`: build the named easyconfig as that variant.
    variant: ?[]const u8 = null,
    /// `--cpu-target TARGET`: build for this CPU target.
    cpu_target: ?[]const u8 = null,
    /// `--mask`: how `--cpu-target` presents the target.
    mask: cpumask.Mode = .auto,
    /// `--no-audit`: skip the instruction audit after a `--cpu-target` build.
    no_audit: bool = false,
    /// `--audit-allow FILE`: packages with run-time dispatch, added to the audit's own list.
    audit_allow: ?[]const u8 = null,
    /// `--mask-allow-archspec-mismatch`: the kvm and tcg routes accept an archspec name that differs from the target's.
    mask_allow_archspec: bool = false,
    /// `env --strict`: refuse to print load lines when the EESSI init path is absent.
    env_strict: bool = false,
    /// `env --record`: also export `EB_LOCAL_UNDO`.
    env_record: bool = false,
    /// `env --undo`: print the inverse of `EB_LOCAL_UNDO`.
    env_undo: bool = false,
    /// One line of JSON on stdout instead of the human report.
    json_out: bool = false,
    /// `dev --envrc`: write the dev line to `.envrc` here, for direnv.
    envrc: bool = false,
    /// `dev --pure`: purge the loaded modules and the loader variables first.
    pure: bool = false,
    /// `dev --replace`: remember the caller and replace an earlier recorded dev.
    replace: bool = false,
    /// `dev --lock`: write what the dev lines load to `eb-local.lock`.
    lock: bool = false,
    /// `dev --locked`: load the modules of `eb-local.lock`, and only those.
    locked: bool = false,
    /// `dev --static[=MODE]`. Null leaves dev.static. A bare flag is exec.
    static_mode: ?[]const u8 = null,
    /// `takeover`: the program the Zig launcher runs in place of eb, with the
    /// build's arguments.
    run_tool: ?[]const u8 = null,
    /// `takeover`: the words after the options that rerun it, for a batch job.
    run_replay: []const []const u8 = &.{},
};

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const x = v orelse return null;
    return if (x.len > 0) x else null;
}

/// When the binary sits at `<checkout>/zig-out/bin/eb-local`, the
/// checkout directory `<checkout>`, else `null`.
fn checkoutRoot(dir: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, std.fs.path.basename(dir), "bin")) return null;
    const zig_out = std.fs.path.dirname(dir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(zig_out), "zig-out")) return null;
    const root = std.fs.path.dirname(zig_out) orelse return null;
    return if (root.len > 0) root else null;
}

/// Ordered site-layer candidates for a binary in `dir` (and optionally invoked
/// via a trusted symlink in `invoke_dir`). A build inside
/// `<checkout>/zig-out/bin` also checks `<checkout>` before `/etc`.
fn siteConfigCandidates(a: Allocator, dir: []const u8, invoke_dir: ?[]const u8) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    const distinct_invoke: ?[]const u8 = if (invoke_dir) |id|
        (if (id.len > 0 and !std.mem.eql(u8, id, dir)) id else null)
    else
        null;
    list.append(a, std.fs.path.join(a, &.{ dir, "config.toml" }) catch oom()) catch oom();
    if (distinct_invoke) |id| {
        list.append(a, std.fs.path.join(a, &.{ id, "config.toml" }) catch oom()) catch oom();
    }
    if (checkoutRoot(dir)) |root| {
        list.append(a, std.fs.path.join(a, &.{ root, "config.toml" }) catch oom()) catch oom();
    }
    list.append(a, "/etc/eb-local/config.toml") catch oom();
    list.append(a, std.fs.path.join(a, &.{ dir, "eb-local.conf" }) catch oom()) catch oom();
    if (distinct_invoke) |id| {
        list.append(a, std.fs.path.join(a, &.{ id, "eb-local.conf" }) catch oom()) catch oom();
    }
    if (checkoutRoot(dir)) |root| {
        list.append(a, std.fs.path.join(a, &.{ root, "eb-local.conf" }) catch oom()) catch oom();
    }
    list.append(a, "/etc/eb-local.conf") catch oom();
    return list.items;
}

/// The configuration files in force, site first.
fn configSources(c: Ctx, g: Global) []const config.Source {
    var sources: std.ArrayList(config.Source) = .empty;
    const explicit = g.config_file orelse nonEmpty(c.env.get("EB_LOCAL_CONFIG"));
    const explicit_trust: ?Trust = if (explicit) |path| blk: {
        if (!exists(path)) die("the configuration file {s} does not exist", .{path});
        break :blk explicitTrust(path);
    } else null;
    // The site file: a named one the site owns replaces the installed one.
    if (explicit_trust == .site) {
        sources.append(c.a, sourceFrom(c, explicit.?, .site)) catch oom();
    } else {
        const self_dir = selfDir(c.a);
        for (siteConfigCandidates(c.a, self_dir, invokeDir(c, self_dir))) |p| if (exists(p)) {
            sources.append(c.a, sourceFrom(c, p, .site)) catch oom();
            break;
        };
    }
    // The user file: a named one the caller owns replaces the usual one.
    if (explicit_trust == .user) {
        sources.append(c.a, sourceFrom(c, explicit.?, .user)) catch oom();
    } else {
        const user_file: ?[]const u8 = if (nonEmpty(c.env.get("XDG_CONFIG_HOME"))) |x|
            std.fs.path.join(c.a, &.{ x, "eb-local", "config.toml" }) catch oom()
        else if (nonEmpty(c.env.get("HOME"))) |h|
            std.fs.path.join(c.a, &.{ h, ".config", "eb-local", "config.toml" }) catch oom()
        else
            null;
        if (user_file) |p| if (exists(p)) sources.append(c.a, sourceFrom(c, p, .user)) catch oom();
    }
    return sources.items;
}

fn loadSettings(c: Ctx, g: Global) config.Settings {
    var d: config.Diagnostic = .{};
    return config.load(c.a, configSources(c, g), c.env, .{ .profile = g.profile, .project = g.project, .buildenv = g.buildenv, .static_mode = g.static_mode }, &d) catch |e| switch (e) {
        error.Invalid => die("{s}", .{d.message}),
        error.OutOfMemory => oom(),
    };
}

/// The installation directory, absolute even before it exists. A project
/// directory that cannot be used stops eb-local.
fn place(c: Ctx, s: config.Settings) Place {
    if (s.project.value) |p| if (!projectUsable(c, p)) std.process.exit(2);
    return locate(c, s);
}

/// Whether the project directory p can be used; what is wrong with it goes
/// to stderr.
fn projectUsable(c: Ctx, p: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, p, true) catch {
        warn("project directory {s} does not exist.", .{p});
        cli.err("  The project owner creates it once, with the project group and g+s:\n", .{});
        const qp = q(c.a, p);
        cli.err("  mkdir -p {s} && chgrp <group> {s} && chmod 2770 {s}\n", .{ qp, qp, qp });
        return false;
    };
    if (!st.isDir()) {
        warn("project directory {s} is not a directory", .{p});
        return false;
    }
    // Anyone could then put module files there that the group loads.
    if (st.mode & 0o002 != 0) {
        warn("project directory {s} is writable by others and is not used; chmod o-w it", .{p});
        return false;
    }
    // Without it, each member's installs carry that member's own group.
    if (st.mode & 0o2000 == 0) warn("project directory {s} has no setgid bit, so installs keep the installer's group; chmod g+s it", .{p});
    return true;
}

/// The installation directory place gives, without checking a project
/// directory.
fn locate(c: Ctx, s: config.Settings) Place {
    if (s.project.value) |p| return .{ .prefix = storage.canonical(c.a, p, c.cwd) catch oom(), .project = true };
    var raw = s.prefix.value;
    if (std.mem.startsWith(u8, raw, "~/") or std.mem.eql(u8, raw, "~")) {
        const home = nonEmpty(c.env.get("HOME")) orelse die("prefix {s} needs HOME", .{raw});
        raw = std.mem.concat(c.a, u8, &.{ home, raw[1..] }) catch oom();
        if (std.mem.eql(u8, s.prefix.from, "default")) {
            if (legacyPrefix(c, home, raw)) |old| return .{ .prefix = old, .project = false };
        }
    }
    return .{ .prefix = storage.canonical(c.a, raw, c.cwd) catch oom(), .project = false };
}

/// eb-local 2.x installed into ~/.local/eessi by default. Where
/// that tree holds an install and the new default does not exist, it stays
/// in use, so installed modules do not disappear; set `prefix` to choose
/// for good. An empty ~/.local/eessi holds nothing to keep.
fn legacyPrefix(c: Ctx, home: []const u8, default_prefix: []const u8) ?[]const u8 {
    if (isDir(default_prefix)) return null;
    const old = std.fs.path.join(c.a, &.{ home, ".local", "eessi" }) catch oom();
    const versions = std.fs.path.join(c.a, &.{ old, "versions" }) catch oom();
    const own = std.fs.path.join(c.a, &.{ old, ".eb-local" }) catch oom();
    if (!isDir(versions) and !isDir(own)) return null;
    warn("using {s}, the default before eb-local 3.0; EESSI-extend and `eb-local eb` use {s}.", .{ old, default_prefix });
    cli.err("  Keep it with prefix = \"~/.local/eessi\" in ~/.config/eb-local/config.toml, or move it to {s}.\n", .{default_prefix});
    return storage.canonical(c.a, old, c.cwd) catch oom();
}

// ---- env, dev, config, profiles -------------------------------------------

fn envStrict(c: Ctx, g: Global) bool {
    if (g.env_strict) return true;
    const v = c.env.get("EB_LOCAL_ENV_STRICT") orelse return false;
    return v.len > 0 and !std.mem.eql(u8, v, "0") and !std.mem.eql(u8, v, "false");
}

/// One variable of an `EnvChange`.
const EnvVar = struct {
    name: []const u8,
    value: []const u8,
};

/// `env --json` and `dev --json`: what the lines change in the environment of
/// the shell that evaluates them, for a shell that cannot evaluate them.
/// Shell functions and aliases (Lmod's `module`) are not variables and are
/// not in it.
const EnvChange = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8,
    /// Variables the lines add or change, by name.
    set: []const EnvVar,
    /// Variables the lines remove, by name.
    unset: []const []const u8,
};

/// Variables bash keeps for itself; they say nothing about the lines.
const shell_own = [_][]const u8{ "_", "SHLVL", "PWD", "OLDPWD", "BASH_EXECUTION_STRING" };

fn shellOwn(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "BASH_FUNC_")) return true;
    for (shell_own) |own| if (std.mem.eql(u8, name, own)) return true;
    return false;
}

fn envVarLess(_: void, x: EnvVar, y: EnvVar) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}

fn envPlan(c: Ctx, s: config.Settings, p: Place, g: Global, kind: envapply.Kind, pure: bool, load_extend: bool, lines: []const u8) envapply.Plan {
    const a = c.a;
    const install = configuredInstall(p);
    const eessi = a.alloc(envapply.Pair, s.eessi.items.len) catch oom();
    for (s.eessi.items, 0..) |v, i| eessi[i] = .{ .name = v.name, .value = v.value };
    var self_buf: [sys.path_max]u8 = undefined;
    const exe = selfExe(&self_buf) orelse tool;
    var plan: envapply.Plan = .{
        .kind = kind,
        .strict = envStrict(c, g),
        .pure = pure,
        .load_extend = load_extend,
        .stack_module = s.stack_module.value,
        .extend_module = s.extend_module.value,
        .install_var = install.variable(),
        .prefix = p.prefix,
        .prefix_exists = if (fsx.statAt(fsx.cwd, p.prefix, true)) |st| st.isDir() else |_| false,
        .install_names = installNames(a, c),
        .eessi = eessi,
        .self_exe = a.dupe(u8, exe) catch oom(),
        .dev_buildenv = s.dev_buildenv.value,
        .buildenv_chosen = !std.mem.eql(u8, s.dev_buildenv.from, "default"),
    };
    if (s.site_toolchains.value.len > 0) plan.site_toolchains = config.toolchainsJson(a, s.site_toolchains.value) catch oom();
    plan.clear_foreign = s.clear_foreign_prefixes.value;
    plan.approved_prefixes = s.approved_prefixes.value;
    const hook = lines;
    if (hook.len > 0) {
        var emitted = std.mem.splitScalar(u8, hook, '\n');
        const lines_iter = &emitted;
        while (lines_iter.next()) |line| {
            if (!std.mem.startsWith(u8, line, "export ")) continue;
            const body = line["export ".len..];
            const eq = std.mem.indexOfScalar(u8, body, '=') orelse continue;
            const name = body[0..eq];
            const value = unquoteShell(a, body[eq + 1 ..]);
            if (std.mem.eql(u8, name, "LD_AUDIT")) plan.hook_audit = value;
            if (std.mem.eql(u8, name, forward_map.env_name)) plan.hook_map = value;
        }
    }
    const names = a.alloc([]const u8, s.buildenv_for.len) catch oom();
    const refused = a.alloc(bool, s.buildenv_for.len) catch oom();
    for (s.buildenv_for, 0..) |b, i| {
        names[i] = b.value;
        refused[i] = b.value.len == 0 and !std.mem.eql(u8, b.from, "default");
    }
    plan.buildenv_for = names;
    plan.buildenv_refused = refused;
    return plan;
}

/// The bytes of one shell word after its quotes and backslashes are removed.
fn unquoteShell(a: Allocator, word: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < word.len) {
        const ch = word[i];
        if (ch == '\'') {
            i += 1;
            while (i < word.len and word[i] != '\'') : (i += 1) out.append(a, word[i]) catch oom();
            if (i < word.len) i += 1;
            continue;
        }
        if (ch == '"') {
            i += 1;
            while (i < word.len and word[i] != '"') : (i += 1) {
                if (word[i] == '\\' and i + 1 < word.len) i += 1;
                out.append(a, word[i]) catch oom();
            }
            if (i < word.len) i += 1;
            continue;
        }
        if (ch == '\\' and i + 1 < word.len) {
            out.append(a, word[i + 1]) catch oom();
            i += 2;
            continue;
        }
        out.append(a, ch) catch oom();
        i += 1;
    }
    return out.items;
}

/// Apply `plan` and return the environment as `env -0` bytes.
/// Null when the changes fail. `status` is that failure status, or zero when the environment is captured.
fn applyEnvPlan(c: Ctx, kind: []const u8, plan: envapply.Plan, status: *u8) ?[]const u8 {
    const env0 = envapply.apply(c.a, c.env, plan, status) orelse {
        warn("the {s} environment failed (status {d}); nothing is written", .{ kind, status.* });
        return null;
    };
    return env0;
}

fn replaceUnload(c: Ctx, saved: DevSaved) []const []const u8 {
    const current = c.env.get("LOADEDMODULES") orelse "";
    var out: std.ArrayList([]const u8) = .empty;
    var active = std.mem.splitScalar(u8, saved.active, ':');
    while (active.next()) |module| {
        if (module.len == 0 or moduleInList(saved.prior, module) or !moduleInList(current, module)) continue;
        out.append(c.a, module) catch oom();
    }
    return out.items;
}

fn lockedMods(a: Allocator, s: config.Settings, modules: []const []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (modules) |m| {
        if (isModule(m, s.stack_module.value) or isModule(m, s.extend_module.value)) continue;
        out.append(a, m) catch oom();
    }
    return out.items;
}

/// The value of `name` in the output of `env -0`, or "" when it is not set.
fn env0Value(env0: []const u8, name: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, env0, 0);
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (std.mem.eql(u8, entry[0..eq], name)) return entry[eq + 1 ..];
    }
    return "";
}

fn testSelfFdCount() !usize {
    const dir = try sys.openat(linux.AT.FDCWD, "/proc/self/fd", .{ .DIRECTORY = true }, 0);
    defer sys.close(dir);
    var count: usize = 0;
    var dents: [4096]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(dir, &dents, dents.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var pos: usize = 0;
        while (pos < n) {
            const d: *align(1) const linux.dirent64 = @ptrCast(dents[pos..].ptr);
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(dents[pos + @offsetOf(linux.dirent64, "name") ..].ptr)));
            pos += d.reclen;
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) count += 1;
        }
    }
    return count - 1;
}

test "applyEnvPlan keeps descriptors on failure and success" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const scratch = try testscratch.dir(a, "envapply");
    defer storage.removeTree(a, scratch) catch {};
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);

    const prelude = try std.fs.path.join(a, &.{ scratch, "module.sh" });
    const fd = try sys.openat(fsx.cwd, prelude, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try sys.writeAll(fd, "module() { return 0; }\n");
    sys.close(fd);

    var map: std.process.Environ.Map = .init(a);
    const tools = try std.fs.path.join(a, &.{ scratch, "tools" });
    try testscratch.linkTools(a, tools, testscratch.callerPath(), &.{ "bash", "env", "chmod" });
    try map.put("PATH", tools);
    try map.put("TMPDIR", scratch);
    try map.put("EB_LOCAL_TEST_PRELUDE", prelude);
    try map.put("DEMO_KEY", "ok");
    try map.put("EESSI_CVMFS_REPO", scratch);
    const ctx: Ctx = .{
        .a = a,
        .io = std.testing.io,
        .cwd = cwd,
        .env = &map,
        .envp = envpOf(a, &map),
    };
    var plan: envapply.Plan = .{
        .kind = .env,
        .strict = true,
        .pure = false,
        .load_extend = false,
        .stack_module = "EESSI",
        .extend_module = "EESSI-extend",
        .install_var = "EESSI_USER_INSTALL",
        .prefix = scratch,
        .prefix_exists = true,
        .install_names = &.{},
        .eessi = &.{},
    };

    const before = try testSelfFdCount();
    const failed_res = blk: {
        const saved_rc = linux.fcntl(2, linux.F.DUPFD_CLOEXEC, @as(usize, 3));
        if (linux.errno(saved_rc) != .SUCCESS) return error.Unexpected;
        const saved_err: sys.fd_t = @intCast(saved_rc);
        defer sys.close(saved_err);
        const null_fd = try sys.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
        defer sys.close(null_fd);
        _ = linux.dup2(null_fd, 2);
        defer _ = linux.dup2(saved_err, 2);
        var status: u8 = 0;
        const result = applyEnvPlan(ctx, "env", plan, &status);
        try std.testing.expectEqual(@as(u8, 2), status);
        break :blk result;
    };
    try std.testing.expect(failed_res == null);
    try std.testing.expectEqual(before, try testSelfFdCount());

    plan.strict = false;
    var status: u8 = 1;
    const ok = applyEnvPlan(ctx, "env", plan, &status) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), status);
    try std.testing.expectEqualStrings("ok", env0Value(ok, "DEMO_KEY"));
    try std.testing.expectEqualStrings(scratch, env0Value(ok, "EESSI_USER_INSTALL"));
    try std.testing.expectEqual(before, try testSelfFdCount());
}

fn emitEnvChange(c: Ctx, kind: []const u8, plan: envapply.Plan) u8 {
    const a = c.a;
    var status: u8 = 1;
    const env0 = applyEnvPlan(c, kind, plan, &status) orelse return status;
    var set: std.ArrayList(EnvVar) = .empty;
    var after: std.StringHashMapUnmanaged(void) = .empty;
    var it = std.mem.splitScalar(u8, env0, 0);
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const name = entry[0..eq];
        const value = entry[eq + 1 ..];
        if (name.len == 0 or shellOwn(name)) continue;
        after.put(a, name, {}) catch oom();
        if (c.env.get(name)) |before| {
            if (std.mem.eql(u8, before, value)) continue;
        }
        set.append(a, .{ .name = name, .value = value }) catch oom();
    }
    var unset: std.ArrayList([]const u8) = .empty;
    var before_it = c.env.iterator();
    while (before_it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (shellOwn(name) or after.contains(name)) continue;
        unset.append(a, name) catch oom();
    }
    std.mem.sort(EnvVar, set.items, {}, envVarLess);
    std.mem.sort([]const u8, unset.items, {}, lessThanStr);
    jsonout.emit(a, EnvChange{ .kind = kind, .set = set.items, .unset = unset.items });
    return 0;
}

fn cmdEnv(c: Ctx, s: config.Settings, g: Global) u8 {
    if (g.env_record and g.env_undo) die("env takes --record or --undo, not both", .{});
    if (g.env_undo) {
        if (g.env_strict) die("env --undo does not take --strict", .{});
        return cmdEnvUndo(c, g);
    }
    refuseOutsideCvmfs(c, s);
    const p = place(c, s);
    if (!shadowGate(c, s, g, p, "env")) return 1;
    const lines = emittedLines(c.a, envStrict(c, g), environmentLines(c, s, p, false, ""));
    if (g.env_record) return cmdEnvRecord(c, s, g, p, lines);
    if (g.json_out) return emitEnvChange(c, "env", envPlan(c, s, p, g, .env, false, true, lines));
    evalHint(replay(c.a, "env", s, g, p.prefix, &.{}));
    return if (emit(lines)) 0 else 1;
}

/// The `EB_LOCAL_UNDO` text for the env change `env0` describes.
fn undoRecord(c: Ctx, env0: []const u8) []const u8 {
    const a = c.a;
    const after = envundo.mapOfEnv0(a, env0) catch oom();
    const prior: []const envundo.Entry = if (c.env.get(envundo.undo_name)) |text|
        (envundo.decode(a, text) catch oom()) orelse die("EB_LOCAL_UNDO is not a record eb-local can read; unset it and run env --record again", .{})
    else
        &.{};
    const entries = envundo.record(a, c.env, &after, prior, shellOwn) catch oom();
    return envundo.encode(a, entries) catch oom();
}

/// `lines` with `export EB_LOCAL_UNDO` as the last step of `eb_local_apply`,
/// so a failed apply records nothing.
fn withUndoRecord(a: Allocator, lines: []const u8, record: []const u8) []const u8 {
    const marker = "}\neb_local_apply\n";
    const at = std.mem.lastIndexOf(u8, lines, marker) orelse die("env --record cannot place EB_LOCAL_UNDO in the env lines", .{});
    return str(a, "{s}    export EB_LOCAL_UNDO={s}\n{s}", .{ lines[0..at], q(a, record), lines[at..] });
}

fn cmdEnvRecord(c: Ctx, s: config.Settings, g: Global, p: Place, lines: []const u8) u8 {
    const a = c.a;
    var status: u8 = 1;
    const env0 = applyEnvPlan(c, "env", envPlan(c, s, p, g, .env, false, true, lines), &status) orelse return status;
    const record = undoRecord(c, env0);
    if (g.json_out) return emitRecordedEnvChange(c, env0, record);
    evalHint(str(a, "{s} --record", .{replay(a, "env", s, g, p.prefix, &.{})}));
    return if (emit(withUndoRecord(a, lines, record))) 0 else 1;
}

/// `env --record --json`: the `env --json` document with `EB_LOCAL_UNDO` in `set`.
fn emitRecordedEnvChange(c: Ctx, env0: []const u8, record: []const u8) u8 {
    const a = c.a;
    var set: std.ArrayList(EnvVar) = .empty;
    var after: std.StringHashMapUnmanaged(void) = .empty;
    var it = std.mem.splitScalar(u8, env0, 0);
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const name = entry[0..eq];
        const value = entry[eq + 1 ..];
        if (name.len == 0 or shellOwn(name)) continue;
        after.put(a, name, {}) catch oom();
        if (std.mem.eql(u8, name, envundo.undo_name)) continue;
        if (c.env.get(name)) |before| {
            if (std.mem.eql(u8, before, value)) continue;
        }
        set.append(a, .{ .name = name, .value = value }) catch oom();
    }
    after.put(a, envundo.undo_name, {}) catch oom();
    set.append(a, .{ .name = envundo.undo_name, .value = record }) catch oom();
    var unset: std.ArrayList([]const u8) = .empty;
    var before_it = c.env.iterator();
    while (before_it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (shellOwn(name) or after.contains(name)) continue;
        unset.append(a, name) catch oom();
    }
    std.mem.sort(EnvVar, set.items, {}, envVarLess);
    std.mem.sort([]const u8, unset.items, {}, lessThanStr);
    jsonout.emit(a, EnvChange{ .kind = "env", .set = set.items, .unset = unset.items });
    return 0;
}

/// `env --undo --json`: the inverse of `EB_LOCAL_UNDO` and the names it leaves alone.
const UndoChange = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "env-undo",
    /// Variables the inverse sets back, by name.
    set: []const EnvVar,
    /// Variables the inverse removes, by name.
    unset: []const []const u8,
    /// Recorded names whose current value is no longer the applied value.
    skipped: []const []const u8,
};

/// `env --undo`: restore each recorded name whose current value still equals
/// its applied value. A name changed afterwards is left alone, reported on
/// stderr and kept in `EB_LOCAL_UNDO`.
fn cmdEnvUndo(c: Ctx, g: Global) u8 {
    const a = c.a;
    const text = c.env.get(envundo.undo_name) orelse
        die("there is no recorded env to undo; run eb-local env --record first", .{});
    const entries = (envundo.decode(a, text) catch oom()) orelse
        die("EB_LOCAL_UNDO is not a record eb-local can read", .{});
    var out: std.ArrayList(u8) = .empty;
    var set: std.ArrayList(EnvVar) = .empty;
    var unset: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList(envundo.Entry) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    for (entries) |e| {
        const current = envundo.Value.of(c.env.get(e.name));
        switch (envundo.decide(e, current)) {
            .keep => {
                warn("{s} changed after env --record; left as it is", .{e.name});
                kept.append(a, e) catch oom();
                skipped.append(a, e.name) catch oom();
            },
            .restore => {
                if (e.original.present) {
                    out.appendSlice(a, str(a, "export {s}={s}\n", .{ e.name, q(a, e.original.text) })) catch oom();
                    set.append(a, .{ .name = e.name, .value = e.original.text }) catch oom();
                } else {
                    out.appendSlice(a, str(a, "unset {s}\n", .{e.name})) catch oom();
                    unset.append(a, e.name) catch oom();
                }
            },
        }
    }
    if (kept.items.len > 0) {
        const rest = envundo.encode(a, kept.items) catch oom();
        out.appendSlice(a, str(a, "export EB_LOCAL_UNDO={s}\n", .{q(a, rest)})) catch oom();
        set.append(a, .{ .name = envundo.undo_name, .value = rest }) catch oom();
    } else {
        out.appendSlice(a, "unset EB_LOCAL_UNDO\n") catch oom();
        unset.append(a, envundo.undo_name) catch oom();
    }
    if (g.json_out) {
        std.mem.sort(EnvVar, set.items, {}, envVarLess);
        std.mem.sort([]const u8, unset.items, {}, lessThanStr);
        std.mem.sort([]const u8, skipped.items, {}, lessThanStr);
        jsonout.emit(a, UndoChange{ .set = set.items, .unset = unset.items, .skipped = skipped.items });
        return 0;
    }
    evalHint("env --undo");
    return if (emit(out.items)) 0 else 1;
}

const dev_saved_names_v3 = [_][]const u8{
    "PATH",
    "EB_LOCAL_DEV_PREFIX",
    "EB_LOCAL_RPATH_WRAPPERS",
    "CMAKE_ARGS",
    "EB_LOCAL_MESON_INSTALL_RPATH",
    "LD_LIBRARY_PATH",
    "LD_PRELOAD",
    "LD_AUDIT",
    "JULIA_DEPOT_PATH",
    "R_LIBS_USER",
    "PYTHONUSERBASE",
    "GOPATH",
    "GOMODCACHE",
    "EB_LOCAL_DEV_GO_PREFIX",
};

/// Names `dev` sets beyond the v3 record: compilers and flags, the static
/// mode, the install variables `env` clears, and the Cargo variables the
/// linker script replaces. `LD_RUN_PATH` is recorded with them: static mode
/// unsets it, and `leave` restores or unsets it as it does the others. Host
/// `CARGO_TARGET_*` names are appended when the record is written, because
/// the triple is known only in the shell.
const dev_saved_static = [_][]const u8{
    "CC",                  "CXX",              "FC",
    "F77",                 "F90",              "CFLAGS",
    "CXXFLAGS",            "FFLAGS",           "FCFLAGS",
    "LDFLAGS",             "LD_RUN_PATH",      "PKG_CONFIG",
    "EB_LOCAL_DEV_STATIC", "EB_LOCAL_DEV_ZIG", "LINKER",
};

const dev_saved_cargo = [_][]const u8{
    "SSL_CERT_FILE",
    "CARGO_HTTP_CAINFO",
    "RUSTC_WRAPPER",
    "CARGO_BUILD_RUSTC_WRAPPER",
    "RUSTC_WORKSPACE_WRAPPER",
    "RUSTFLAGS",
    "CARGO_ENCODED_RUSTFLAGS",
    "CMAKE_C_COMPILER_LAUNCHER",
    "CMAKE_CXX_COMPILER_LAUNCHER",
    "CMAKE_Fortran_COMPILER_LAUNCHER",
};

const dev_saved_names = dev_saved_names_v3 ++ dev_saved_static ++ install_vars ++ dev_saved_cargo;

const dev_saved_names_v2 = [_][]const u8{
    "PATH",
    "EB_LOCAL_DEV_PREFIX",
    "EB_LOCAL_RPATH_WRAPPERS",
    "CMAKE_ARGS",
    "EB_LOCAL_MESON_INSTALL_RPATH",
    "LD_LIBRARY_PATH",
    "LD_PRELOAD",
    "LD_AUDIT",
};

const dev_saved_names_v1 = [_][]const u8{
    "PATH",
    "EB_LOCAL_DEV_PREFIX",
    "EB_LOCAL_RPATH_WRAPPERS",
    "LD_LIBRARY_PATH",
    "LD_PRELOAD",
    "LD_AUDIT",
};

const SavedVar = struct {
    present: bool,
    /// The old record never stored this name. `leave` does not export or unset it.
    skip: bool = false,
    value: []const u8 = "",
};

const SavedEntry = struct {
    name: []const u8,
    value: SavedVar,
};

const DevSaved = struct {
    prior: []const u8,
    active: []const u8,
    values: []const SavedEntry,
    base: []const u8,
};

fn validModuleList(text: []const u8) bool {
    if (text.len == 0) return true;
    var it = std.mem.splitScalar(u8, text, ':');
    while (it.next()) |module| {
        if (!config.validModule(module)) return false;
    }
    return true;
}

fn moduleInList(list: []const u8, wanted: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |module| {
        if (std.mem.eql(u8, module, wanted)) return true;
    }
    return false;
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        else => null,
    };
}

fn hexEncode(a: Allocator, text: []const u8) []const u8 {
    const digits = "0123456789abcdef";
    const out = a.alloc(u8, text.len * 2) catch oom();
    for (text, 0..) |ch, i| {
        out[i * 2] = digits[ch >> 4];
        out[i * 2 + 1] = digits[ch & 15];
    }
    return out;
}

fn hexDecode(a: Allocator, text: []const u8) ?[]const u8 {
    if (text.len % 2 != 0) return null;
    const out = a.alloc(u8, text.len / 2) catch oom();
    var i: usize = 0;
    while (i < text.len) : (i += 2) {
        const high = hexNibble(text[i]) orelse return null;
        const low = hexNibble(text[i + 1]) orelse return null;
        const byte = high * 16 + low;
        if (byte == 0) return null;
        out[i / 2] = byte;
    }
    return out;
}

fn savedValue(c: Ctx, line: []const u8, name: []const u8) SavedVar {
    if (!std.mem.startsWith(u8, line, name) or line.len <= name.len or line[name.len] != ':')
        die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
    const encoded = line[name.len + 1 ..];
    if (std.mem.eql(u8, encoded, "u")) return .{ .present = false };
    // `k` is a name the old record never stored. The shell's value stays.
    if (std.mem.eql(u8, encoded, "k")) return .{ .present = false, .skip = true };
    if (encoded.len == 0 or encoded[0] != 's')
        die("EB_LOCAL_DEV_SAVED contains an invalid value", .{});
    return .{
        .present = true,
        .value = hexDecode(c.a, encoded[1..]) orelse
            die("EB_LOCAL_DEV_SAVED contains an invalid value", .{}),
    };
}

fn savedName(line: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse
        die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
    const name = line[0..colon];
    if (name.len == 0) die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
    for (name, 0..) |ch, i| {
        const ok = switch (ch) {
            'A'...'Z', 'a'...'z', '_' => true,
            '0'...'9' => i > 0,
            else => false,
        };
        if (!ok) die("EB_LOCAL_DEV_SAVED contains an invalid value", .{});
    }
    return name;
}

fn overlaySaved(c: Ctx, lines: []const []const u8, old: []const []const u8) []const SavedEntry {
    // A v1 or v2 record still clears the names those versions grew into
    // (CMAKE_ARGS, the language paths). Names only a v4 record stores are
    // left alone, so leaving an older snapshot does not unset CC, CFLAGS,
    // PKG_CONFIG, RUSTFLAGS or EESSI_USER_INSTALL.
    const entries = c.a.alloc(SavedEntry, dev_saved_names_v3.len) catch oom();
    for (dev_saved_names_v3, 0..) |name, i| {
        entries[i] = .{ .name = name, .value = .{ .present = false } };
        for (old, 0..) |old_name, j| {
            if (std.mem.eql(u8, name, old_name))
                entries[i].value = savedValue(c, lines[j + 2], old_name);
        }
    }
    return entries;
}

fn listedName(name: []const u8, table: []const []const u8) bool {
    for (table) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

fn savedStaticName(name: []const u8) bool {
    return listedName(name, &dev_saved_static);
}

/// A name the emitted dev script assigns or unsets. The tables are the ones
/// the emitters walk: `dev_saved_names_v3` (prefix, cmake, meson, language
/// paths), `dev_saved_static`, `install_vars` (`installUnsetLines`), and
/// `dev_saved_cargo` (the Cargo linker). A name in none of them stays `k`.
fn scriptAssigns(name: []const u8) bool {
    return listedName(name, &dev_saved_names_v3) or savedStaticName(name) or
        listedName(name, &install_vars) or listedName(name, &dev_saved_cargo);
}

/// A v1, v2 or v3 record rewritten as v4, so a later `dev --replace` can
/// append Cargo lines and `leave` can still parse it. Values the old record
/// stored are copied as they stand. A name `scriptAssigns` reports that the
/// old record never stored is sampled from the live shell (`s` or `u`),
/// because the script changes it and `leave` has to put the pre-enter value
/// back. A name the script never touches is a skip marker (`k`), and `leave`
/// neither exports nor unsets that name.
fn promotedBase(c: Ctx, lines: []const []const u8, old: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(c.a, "eb-local-dev-v4\n") catch oom();
    out.appendSlice(c.a, lines[1]) catch oom();
    for (dev_saved_names) |name| {
        out.append(c.a, '\n') catch oom();
        out.appendSlice(c.a, name) catch oom();
        out.append(c.a, ':') catch oom();
        var copied = false;
        for (old, 0..) |old_name, j| {
            if (!std.mem.eql(u8, name, old_name)) continue;
            const line = lines[j + 2];
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse
                die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
            out.appendSlice(c.a, line[colon + 1 ..]) catch oom();
            copied = true;
            break;
        }
        if (!copied) {
            if (scriptAssigns(name)) {
                if (c.env.get(name)) |value| {
                    out.append(c.a, 's') catch oom();
                    out.appendSlice(c.a, hexEncode(c.a, value)) catch oom();
                } else out.append(c.a, 'u') catch oom();
            } else out.append(c.a, 'k') catch oom();
        }
    }
    return out.items;
}

fn parseDevSaved(c: Ctx, text: []const u8) DevSaved {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| lines.append(c.a, line) catch oom();
    if (lines.items.len == 0)
        die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
    const v4 = std.mem.eql(u8, lines.items[0], "eb-local-dev-v4");
    const old: []const []const u8 = if (v4)
        &dev_saved_names
    else if (std.mem.eql(u8, lines.items[0], "eb-local-dev-v3"))
        &dev_saved_names_v3
    else if (std.mem.eql(u8, lines.items[0], "eb-local-dev-v2"))
        &dev_saved_names_v2
    else if (std.mem.eql(u8, lines.items[0], "eb-local-dev-v1"))
        &dev_saved_names_v1
    else
        die("EB_LOCAL_DEV_SAVED has an unsupported version", .{});
    if (!v4 and lines.items.len != old.len + 3)
        die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
    if (v4 and lines.items.len < dev_saved_names.len + 3)
        die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
    if (!std.mem.startsWith(u8, lines.items[1], "prior:"))
        die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
    const prior = lines.items[1]["prior:".len..];
    if (!validModuleList(prior))
        die("EB_LOCAL_DEV_SAVED contains an invalid prior module list", .{});
    const values: []const SavedEntry = if (!v4)
        overlaySaved(c, lines.items, old)
    else blk: {
        var entries: std.ArrayList(SavedEntry) = .empty;
        for (dev_saved_names, 0..) |name, i|
            entries.append(c.a, .{ .name = name, .value = savedValue(c, lines.items[i + 2], name) }) catch oom();
        var i: usize = dev_saved_names.len + 2;
        while (i + 1 < lines.items.len) : (i += 1) {
            const name = savedName(lines.items[i]);
            for (entries.items) |old_entry| if (std.mem.eql(u8, old_entry.name, name))
                die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
            entries.append(c.a, .{ .name = name, .value = savedValue(c, lines.items[i], name) }) catch oom();
        }
        break :blk entries.items;
    };
    const active_line = lines.items[lines.items.len - 1];
    if (!std.mem.startsWith(u8, active_line, "active:"))
        die("EB_LOCAL_DEV_SAVED is not a state eb-local can restore", .{});
    const active = active_line["active:".len..];
    if (!validModuleList(active))
        die("EB_LOCAL_DEV_SAVED contains an invalid active module list", .{});
    const marker = std.mem.lastIndexOf(u8, text, "\nactive:") orelse unreachable;
    const base = if (v4) text[0..marker] else promotedBase(c, lines.items, old);
    return .{ .prior = prior, .active = active, .values = values, .base = base };
}

fn newDevSaved(c: Ctx) DevSaved {
    const prior = c.env.get("LOADEDMODULES") orelse "";
    if (!validModuleList(prior))
        die("LOADEDMODULES contains a module name that cannot be recorded", .{});
    const values = c.a.alloc(SavedEntry, dev_saved_names.len) catch oom();
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(c.a, "eb-local-dev-v4\nprior:") catch oom();
    out.appendSlice(c.a, prior) catch oom();
    for (dev_saved_names, 0..) |name, i| {
        out.append(c.a, '\n') catch oom();
        out.appendSlice(c.a, name) catch oom();
        out.append(c.a, ':') catch oom();
        if (c.env.get(name)) |value| {
            values[i] = .{ .name = name, .value = .{ .present = true, .value = value } };
            out.append(c.a, 's') catch oom();
            out.appendSlice(c.a, hexEncode(c.a, value)) catch oom();
        } else {
            values[i] = .{ .name = name, .value = .{ .present = false } };
            out.append(c.a, 'u') catch oom();
        }
    }
    return .{ .prior = prior, .active = "", .values = values, .base = out.items };
}

const dev_saved_lang = [_][]const u8{
    "PYTHONNOUSERSITE",
    "UV_PYTHON_PREFERENCE",
    "UV_PYTHON_DOWNLOADS",
    "npm_package_config_node_gyp_nodedir",
    "CABAL_CONFIG",
};

fn savedBaseHas(base: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, base, '\n');
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, line[0..colon], name)) return true;
    }
    return false;
}

fn noteSaved(c: Ctx, out: *std.ArrayList(u8), base: []const u8, name: []const u8) void {
    if (!envundo.validName(name) or savedBaseHas(base, name)) return;
    out.append(c.a, '\n') catch oom();
    out.appendSlice(c.a, name) catch oom();
    out.append(c.a, ':') catch oom();
    if (c.env.get(name)) |value| {
        out.append(c.a, 's') catch oom();
        out.appendSlice(c.a, hexEncode(c.a, value)) catch oom();
    } else out.append(c.a, 'u') catch oom();
}

/// `saved` with the language guards, and with the names `build.clear_foreign_prefixes`
/// may scrub, recorded as they are now, so `leave` restores them.
fn withLangSaved(c: Ctx, s: config.Settings, saved: DevSaved) DevSaved {
    const a = c.a;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, saved.base) catch oom();
    var values: std.ArrayList(SavedEntry) = .empty;
    values.appendSlice(a, saved.values) catch oom();
    var names: std.ArrayList([]const u8) = .empty;
    names.appendSlice(a, &dev_saved_lang) catch oom();
    if (s.clear_foreign_prefixes.value) {
        names.appendSlice(a, &foreign.path_lists) catch oom();
        var extra: std.ArrayList([]const u8) = .empty;
        for (c.env.keys()) |k| if (foreign.scrubbedName(k)) extra.append(a, k) catch oom();
        std.mem.sort([]const u8, extra.items, {}, lessThanStr);
        names.appendSlice(a, extra.items) catch oom();
    }
    for (names.items) |name| {
        if (!envundo.validName(name) or savedBaseHas(out.items, name)) continue;
        noteSaved(c, &out, out.items, name);
        const v = c.env.get(name);
        values.append(a, .{ .name = name, .value = if (v) |t| .{ .present = true, .value = t } else .{ .present = false } }) catch oom();
    }
    return .{ .prior = saved.prior, .active = saved.active, .values = values.items, .base = out.items };
}

fn currentDevSaved(c: Ctx) DevSaved {
    return if (c.env.get("EB_LOCAL_DEV_SAVED")) |text| parseDevSaved(c, text) else newDevSaved(c);
}

fn moduleRestoreLines(c: Ctx, saved: DevSaved) []const u8 {
    const current = c.env.get("LOADEDMODULES") orelse "";
    if (!validModuleList(current))
        die("LOADEDMODULES contains a module name that cannot be restored", .{});
    var out: std.ArrayList(u8) = .empty;
    var wrote_unload = false;
    var it = std.mem.splitScalar(u8, current, ':');
    while (it.next()) |module| {
        if (module.len == 0 or moduleInList(saved.prior, module)) continue;
        if (!wrote_unload) {
            out.appendSlice(c.a, "module unload") catch oom();
            wrote_unload = true;
        }
        out.appendSlice(c.a, str(c.a, " {s}", .{q(c.a, module)})) catch oom();
    }
    if (wrote_unload) out.append(c.a, '\n') catch oom();
    if (saved.prior.len > 0) {
        out.appendSlice(c.a, "module load") catch oom();
        it = std.mem.splitScalar(u8, saved.prior, ':');
        while (it.next()) |module|
            out.appendSlice(c.a, str(c.a, " {s}", .{q(c.a, module)})) catch oom();
        out.append(c.a, '\n') catch oom();
    }
    return out.items;
}

/// The exports and unsets `leave` prints for `saved`, without clearing
/// `EB_LOCAL_DEV_SAVED`. A static probe does not use this: it restores the
/// shell the script started in, which is not the saved record.
fn applySavedLines(c: Ctx, saved: DevSaved) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(c.a, moduleRestoreLines(c, saved)) catch oom();
    for (saved.values) |entry| {
        if (entry.value.skip) continue;
        if (entry.value.present) {
            out.appendSlice(c.a, str(c.a, "export {s}={s}\n", .{ entry.name, q(c.a, entry.value.value) })) catch oom();
        } else {
            out.appendSlice(c.a, str(c.a, "unset {s}\n", .{entry.name})) catch oom();
        }
    }
    return out.items;
}

fn leaveBody(c: Ctx, saved: DevSaved) []const u8 {
    return str(c.a, "{s}unset EB_LOCAL_DEV_SAVED\n", .{applySavedLines(c, saved)});
}

fn cmdLeave(c: Ctx) u8 {
    const text = c.env.get("EB_LOCAL_DEV_SAVED") orelse
        die("there is no recorded dev environment to leave", .{});
    const saved = parseDevSaved(c, text);
    const out = leaveBody(c, saved);
    evalHint("leave");
    return if (emit(out)) 0 else 1;
}

test "a promoted v3 record records the live value of every name the script assigns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "eb-local-dev-v3\nprior:\n");
    for (dev_saved_names_v3) |name| try text.print(a, "{s}:u\n", .{name});
    try text.appendSlice(a, "active:Demo/1.0");
    var map: std.process.Environ.Map = .init(a);
    try map.put("CC", "from-module");
    try map.put("CFLAGS", "from-module");
    try map.put("LINKER", "from-module");
    try map.put("LD_RUN_PATH", "/keep/run");
    const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(a, &map), .cwd = "/" };
    const saved = parseDevSaved(c, text.items);
    const encoded = hexEncode(a, "from-module");
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nCC:s") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nCFLAGS:s") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nLINKER:s") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, encoded) != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nCC:k\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nLD_RUN_PATH:s") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, hexEncode(a, "/keep/run")) != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nLDFLAGS:u\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nEB_LOCAL_DEV_STATIC:u\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nRUSTFLAGS:u\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nRUSTFLAGS:k\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nEESSI_USER_INSTALL:u\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nEESSI_USER_INSTALL:k\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nEASYBUILD_PREFIX:u\n") != null);
    const round = try std.fmt.allocPrint(a, "{s}\nactive:Demo/1.0", .{saved.base});
    const again = parseDevSaved(c, round);
    const lines = leaveBody(c, again);
    for ([_][]const u8{ "CC", "CFLAGS", "LINKER" }) |name| {
        const exported = try std.fmt.allocPrint(a, "export {s}=", .{name});
        try std.testing.expect(std.mem.indexOf(u8, lines, exported) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, lines, "from-module") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "export LD_RUN_PATH=") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "/keep/run") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "unset LDFLAGS\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "unset EB_LOCAL_DEV_STATIC\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "unset RUSTFLAGS\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "export RUSTFLAGS=") == null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "unset EESSI_USER_INSTALL\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "unset EASYBUILD_PREFIX\n") != null);
}

test "a promoted v1 record samples cmake, language paths, cargo and install names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "eb-local-dev-v1\nprior:\n");
    for (dev_saved_names_v1) |name| try text.print(a, "{s}:u\n", .{name});
    try text.appendSlice(a, "active:");
    var map: std.process.Environ.Map = .init(a);
    try map.put("CMAKE_ARGS", "-DKEEP=1");
    try map.put("JULIA_DEPOT_PATH", "/keep/julia");
    try map.put("RUSTFLAGS", "-Ckeep");
    try map.put("EASYBUILD_PREFIX", "/keep/prefix");
    const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(a, &map), .cwd = "/" };
    const saved = parseDevSaved(c, text.items);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nCMAKE_ARGS:s") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, hexEncode(a, "-DKEEP=1")) != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nJULIA_DEPOT_PATH:s") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, hexEncode(a, "/keep/julia")) != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nRUSTFLAGS:s") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, hexEncode(a, "-Ckeep")) != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nEASYBUILD_PREFIX:s") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, hexEncode(a, "/keep/prefix")) != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nEB_LOCAL_MESON_INSTALL_RPATH:u\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nPYTHONUSERBASE:u\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nRUSTC_WRAPPER:u\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved.base, "\nEESSI_USER_INSTALL:u\n") != null);
    for ([_][]const u8{ "CMAKE_ARGS", "JULIA_DEPOT_PATH", "RUSTFLAGS", "EASYBUILD_PREFIX", "EB_LOCAL_MESON_INSTALL_RPATH", "EESSI_USER_INSTALL" }) |name| {
        const marker = try std.fmt.allocPrint(a, "\n{s}:k\n", .{name});
        try std.testing.expect(std.mem.indexOf(u8, saved.base, marker) == null);
    }
    const round = try std.fmt.allocPrint(a, "{s}\nactive:", .{saved.base});
    const lines = leaveBody(c, parseDevSaved(c, round));
    try std.testing.expect(std.mem.indexOf(u8, lines, "export CMAKE_ARGS=") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "-DKEEP=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "export JULIA_DEPOT_PATH=") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "export RUSTFLAGS=") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "export EASYBUILD_PREFIX=") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "unset EB_LOCAL_MESON_INSTALL_RPATH\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "unset PYTHONUSERBASE\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "unset RUSTC_WRAPPER\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "unset EESSI_USER_INSTALL\n") != null);
}

test "leave restores LD_RUN_PATH when it was set and unsets it when it was not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: std.process.Environ.Map = .init(a);
    try map.put("LD_RUN_PATH", "/keep/run");
    const set_ctx: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(a, &map), .cwd = "/" };
    const set_saved = newDevSaved(set_ctx);
    const set_round = try std.fmt.allocPrint(a, "{s}\nactive:", .{set_saved.base});
    const set_lines = leaveBody(set_ctx, parseDevSaved(set_ctx, set_round));
    try std.testing.expect(std.mem.indexOf(u8, set_lines, "export LD_RUN_PATH=") != null);
    try std.testing.expect(std.mem.indexOf(u8, set_lines, "/keep/run") != null);

    var bare: std.process.Environ.Map = .init(a);
    const bare_ctx: Ctx = .{ .a = a, .io = std.testing.io, .env = &bare, .envp = envpOf(a, &bare), .cwd = "/" };
    const bare_saved = newDevSaved(bare_ctx);
    const bare_round = try std.fmt.allocPrint(a, "{s}\nactive:", .{bare_saved.base});
    const bare_lines = leaveBody(bare_ctx, parseDevSaved(bare_ctx, bare_round));
    try std.testing.expect(std.mem.indexOf(u8, bare_lines, "unset LD_RUN_PATH\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bare_lines, "export LD_RUN_PATH=") == null);
}

/// The first and last line of the lines `dev --envrc` owns in `.envrc`.
/// What stands outside them is the user's and is kept.
const envrc_begin = "# >>> eb-local dev >>>";
const envrc_end = "# <<< eb-local dev <<<";

/// Write `eval "$(eb-local WORDS)"` between the markers of `.envrc` in the
/// working directory, for direnv: it evaluates the file in bash and gives the
/// calling shell the change, whatever that shell is, and takes it back on
/// leaving the directory. A block already there is replaced; other lines
/// stay. The program is named by its own path, since a shell that direnv
/// starts need not have eb-local on PATH.
fn writeEnvrc(c: Ctx, words: []const u8) u8 {
    const a = c.a;
    var buf: [sys.path_max]u8 = undefined;
    const exe = selfExe(&buf) orelse "eb-local";
    const block = str(a, "{s} rerun `eb-local dev --envrc` to change these lines\neval \"$({s} {s})\"\n{s}\n", .{ envrc_begin, q(a, exe), words, envrc_end });
    var exists_already = false;
    const old: []const u8 = if (fsx.openRegular(fsx.cwd, ".envrc", true)) |opened| blk: {
        defer sys.close(opened.fd);
        exists_already = true;
        break :blk fsx.readAll(a, opened.fd, 1 << 20) catch |e| die("cannot read .envrc ({s})", .{storage.describeError(e)});
    } else |_| "";
    const text = if (std.mem.indexOf(u8, old, envrc_begin)) |at| blk: {
        const rest = std.mem.indexOfPos(u8, old, at, envrc_end) orelse
            die(".envrc has `{s}` without `{s}`; remove that line or add the end line, then run this again", .{ envrc_begin, envrc_end });
        var end = rest + envrc_end.len;
        if (end < old.len and old[end] == '\n') end += 1;
        break :blk str(a, "{s}{s}{s}", .{ old[0..at], block, old[end..] });
    } else if (old.len == 0)
        block
    else
        str(a, "{s}{s}{s}", .{ old, if (old[old.len - 1] == '\n') "" else "\n", block });
    if (exists_already) {
        // Written beside the old file and renamed over it, with its mode.
        fsx.replaceContents(a, fsx.cwd, ".envrc", text) catch |e| die("cannot write .envrc ({s})", .{storage.describeError(e)});
    } else {
        const fd = sys.openat(fsx.cwd, ".envrc", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o644) catch |e|
            die("cannot create .envrc ({s})", .{storage.describeError(e)});
        sys.writeAll(fd, text) catch |e| die("cannot write .envrc ({s})", .{storage.describeError(e)});
        storage.closeWritten(fd) catch |e| die("cannot write .envrc ({s})", .{storage.describeError(e)});
    }
    cli.err("eb-local: wrote .envrc in {s}; run `direnv allow` there to load it\n", .{c.cwd});
    return 0;
}

/// The file `dev --lock` writes and `dev --locked` reads, in the working directory.
const lock_name = "eb-local.lock";

/// What a dev environment resolved to: enough for a later shell to load the
/// same modules, and to notice that it cannot.
const DevLock = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "dev-lock",
    /// `stack.module` when the lock was written.
    stack: []const u8,
    eessi_version: []const u8 = "",
    /// EESSI_SOFTWARE_SUBDIR: the CPU target the modules were resolved for.
    /// Nodes with the same CPU share it, whatever their accelerator.
    cpu_target: []const u8,
    accelerator_target: []const u8 = "",
    /// LOADEDMODULES in load order: every module, each with its version.
    modules: []const []const u8,
};

/// Close `fd` when it is still open, remove `tmp`, and restore `sys.last_errno`.
fn dropUnpublished(fd: ?sys.fd_t, tmp: []const u8) void {
    const kept = sys.last_errno;
    if (fd) |open_fd| sys.close(open_fd);
    sys.unlinkat(fsx.cwd, tmp, 0) catch {};
    sys.last_errno = kept;
}

fn cwdTempName(a: Allocator, name: []const u8, pid: linux.pid_t, token: u48) []u8 {
    return std.fmt.allocPrint(a, ".{s}.{d}.{x:0>12}.tmp", .{ name, pid, token }) catch oom();
}

fn recordTempName(a: Allocator, name: []const u8, token: u48) []u8 {
    return std.fmt.allocPrint(a, ".{s}.{x:0>12}.tmp", .{ name, token }) catch oom();
}

test "a working-directory temporary name keeps twelve hex digits" {
    const a = std.testing.allocator;
    const zero = cwdTempName(a, "eb-local.lock", 42, 0);
    defer a.free(zero);
    try std.testing.expectEqualStrings(".eb-local.lock.42.000000000000.tmp", zero);
    const small = cwdTempName(a, "eb-local.lock", 42, 0xab);
    defer a.free(small);
    try std.testing.expectEqualStrings(".eb-local.lock.42.0000000000ab.tmp", small);
    const full = cwdTempName(a, "eb-local.lock", 42, 0xffffffffffff);
    defer a.free(full);
    try std.testing.expectEqualStrings(".eb-local.lock.42.ffffffffffff.tmp", full);
    try std.testing.expectEqual(zero.len, small.len);
    try std.testing.expectEqual(zero.len, full.len);
}

test "a workspace-root temporary name keeps twelve hex digits" {
    const a = std.testing.allocator;
    const zero = recordTempName(a, "workspace-roots-1000", 0);
    defer a.free(zero);
    try std.testing.expectEqualStrings(".workspace-roots-1000.000000000000.tmp", zero);
    const small = recordTempName(a, "workspace-roots-1000", 0xab);
    defer a.free(small);
    try std.testing.expectEqualStrings(".workspace-roots-1000.0000000000ab.tmp", small);
    const full = recordTempName(a, "workspace-roots-1000", 0xffffffffffff);
    defer a.free(full);
    try std.testing.expectEqualStrings(".workspace-roots-1000.ffffffffffff.tmp", full);
    try std.testing.expectEqual(zero.len, small.len);
    try std.testing.expectEqual(zero.len, full.len);
}

/// Create `name` in the working directory, or replace it.
/// The bytes are written beside the final name and that name changes only
/// after the write, sync and close have succeeded. A failure removes the
/// temporary file and leaves a file that was already there.
fn writeCwdFile(a: Allocator, name: []const u8, text: []const u8) void {
    const existing: ?fsx.Stat = fsx.statAt(fsx.cwd, name, false) catch |e| switch (e) {
        error.NotFound => null,
        else => die("cannot write {s} ({s})", .{ name, storage.describeError(e) }),
    };
    if (existing) |st| if (!st.isReg()) {
        const why: sys.Error = if (st.isLink()) error.SymLink else if (st.isDir()) error.IsDir else error.NotRegularFile;
        die("cannot write {s} ({s})", .{ name, storage.describeError(why) });
    };
    var rnd: [6]u8 = undefined;
    _ = sys.call(linux.getrandom, .{ &rnd, rnd.len, @as(u32, 0) }) catch |e|
        die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
    const tmp = cwdTempName(a, name, linux.getpid(), std.mem.readInt(u48, &rnd, .little));
    const mode: linux.mode_t = if (existing) |st| @intCast(st.perm()) else 0o644;
    const fd = sys.openat(fsx.cwd, tmp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, mode) catch |e| die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
    if (existing) |st| {
        const now = fsx.fstat(fd) catch |e| {
            dropUnpublished(fd, tmp);
            die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
        };
        if (now.uid != st.uid or now.gid != st.gid) {
            sys.fchown(fd, st.uid, st.gid) catch |e| switch (e) {
                error.AccessDenied => {},
                else => {
                    dropUnpublished(fd, tmp);
                    die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
                },
            };
        }
        sys.fchmod(fd, mode) catch |e| {
            dropUnpublished(fd, tmp);
            die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
        };
    }
    sys.writeAll(fd, text) catch |e| {
        dropUnpublished(fd, tmp);
        die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
    };
    storage.fsyncWritten(fd) catch |e| {
        dropUnpublished(fd, tmp);
        die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
    };
    storage.closeWritten(fd) catch |e| {
        dropUnpublished(null, tmp);
        die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
    };
    sys.renameat(fsx.cwd, tmp, fsx.cwd, name) catch |e| {
        dropUnpublished(null, tmp);
        die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
    };
    const dir = fsx.openDir(fsx.cwd, ".", false) catch |e|
        die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
    storage.fsyncWritten(dir) catch |e| {
        sys.close(dir);
        die("cannot write {s} ({s})", .{ name, storage.describeError(e) });
    };
    sys.close(dir);
}

/// `dev --lock`: apply the dev environment and record what loaded.
fn writeLock(c: Ctx, s: config.Settings, plan: envapply.Plan) u8 {
    const a = c.a;
    var status: u8 = 1;
    const env0 = applyEnvPlan(c, "dev", plan, &status) orelse return status;
    var modules: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, env0Value(env0, "LOADEDMODULES"), ':');
    while (it.next()) |m| {
        if (m.len > 0) modules.append(a, m) catch oom();
    }
    const cpu = env0Value(env0, "EESSI_SOFTWARE_SUBDIR");
    if (cpu.len == 0 or modules.items.len == 0) {
        warn("the dev lines loaded no module or set no EESSI_SOFTWARE_SUBDIR, so there is nothing to lock; {s} is not written", .{lock_name});
        return 1;
    }
    const text = jsonout.renderLine(a, DevLock{
        .stack = s.stack_module.value,
        .eessi_version = env0Value(env0, "EESSI_VERSION"),
        .cpu_target = cpu,
        .accelerator_target = env0Value(env0, "EESSI_ACCELERATOR_TARGET"),
        .modules = modules.items,
    }) catch oom();
    writeCwdFile(a, lock_name, text);
    cli.err("eb-local: wrote {s}: {d} modules for {s}; `eb-local dev --locked` loads them again\n", .{ lock_name, modules.items.len, cpu });
    return 0;
}

/// A CPU target as EESSI names one: path parts of letters, digits, `_`, `.` and `-`.
fn validTarget(text: []const u8) bool {
    var parts = std.mem.splitScalar(u8, text, '/');
    var any = false;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |ch| {
            if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '-')) return false;
        }
        any = true;
    }
    return any;
}

fn lockedModule(modules: []const []const u8, wanted: []const u8) ?[]const u8 {
    for (modules) |m| if (isModule(m, wanted)) return m;
    return null;
}

fn hasBuildenvModule(s: config.Settings, modules: []const []const u8) bool {
    for (modules) |m| {
        if (std.mem.startsWith(u8, m, "buildenv/")) return true;
        if (std.mem.eql(u8, m, s.dev_buildenv.value)) return true;
        for (s.buildenv_for) |b| if (b.value.len > 0 and std.mem.eql(u8, m, b.value)) return true;
    }
    return false;
}

/// Shell that stores `eb-local rpath-wrappers ARGS` in `name` and returns
/// that command's status when it fails. The lines run inside `eb_local_apply`,
/// so a failure returns from that function instead of exiting the shell.
/// `eval "$(...)"` would discard the status and let the function continue.
fn rpathCapture(a: Allocator, exe: []const u8, args: []const u8, name: []const u8) []const u8 {
    return str(a, "{s}=$({s} rpath-wrappers {s}) || return $?\n", .{ name, exe, args });
}

/// The `rpath-wrappers` lines for a locked dev shell. Each command is
/// captured and checked before it is evaluated, so a failure leaves
/// `EB_LOCAL_RPATH_WRAPPERS` unset. The caller exports
/// `EB_LOCAL_DEV_PREFIX` only after these lines, which return on failure.
/// A lock with no build environment runs only `--for`. That wraps every
/// name in `rpath.names`, and `rpath.self_linking` is a subset, so a
/// following `--unwrapped` is not needed. Capturing it before `--for` is
/// on `PATH` would miss `.eb-local-rpath`, wrap those compilers again,
/// and leave the first directory behind after `drop_rpath_wrappers`.
fn lockedRpathWrapperLines(c: Ctx, s: config.Settings, modules: []const []const u8) []const u8 {
    const a = c.a;
    var exe_buf: [sys.path_max]u8 = undefined;
    const exe = q(a, selfExe(&exe_buf) orelse tool);
    if (hasBuildenvModule(s, modules)) {
        const cap_unwrapped = rpathCapture(a, exe, "--unwrapped", "_eb_local_unwrapped");
        return str(a, "{s}{s}{s}", .{
            \\local _eb_local_unwrapped
            \\
            ,
            cap_unwrapped,
            \\eval "$_eb_local_unwrapped"
            \\unset _eb_local_unwrapped
            \\
        });
    }
    return str(a, "{s}{s}unset eb_local_family\n", .{
        familyDetectLines(a),
        rpathEval(a, str(a, "{s} rpath-wrappers --for \"$eb_local_family\"", .{exe})),
    });
}

/// `dev --locked`: the lines that load exactly the modules of `eb-local.lock`,
/// from a purged shell, and that load nothing when this shell's CPU target is
/// not the lock's, or when the lock records an EESSI version and this shell's
/// is different. The same binaries serve every node with that CPU target, so
/// a lock written on one node type loads on another that shares it. A lock
/// with no recorded version still loads.
fn lockedLines(c: Ctx, s: config.Settings, g: Global, installed: Place) u8 {
    const a = c.a;
    const opened = fsx.openRegular(fsx.cwd, lock_name, true) catch
        die("there is no {s} here; write one with `eb-local dev --lock MODULE...`", .{lock_name});
    defer sys.close(opened.fd);
    const text = fsx.readAll(a, opened.fd, 1 << 20) catch |e| die("cannot read {s} ({s})", .{ lock_name, storage.describeError(e) });
    const lock = std.json.parseFromSliceLeaky(DevLock, a, text, .{ .ignore_unknown_fields = true }) catch
        die("{s} is not a lock eb-local wrote; write it again with `eb-local dev --lock MODULE...`", .{lock_name});
    if (!std.mem.eql(u8, lock.kind, "dev-lock") or lock.schema_version != jsonout.schema_version)
        die("{s} is not a dev lock of this eb-local (kind {s}, schema {d})", .{ lock_name, lock.kind, lock.schema_version });
    if (!validTarget(lock.cpu_target)) die("{s} names no usable CPU target", .{lock_name});
    if (lock.modules.len == 0) die("{s} lists no modules", .{lock_name});
    for (lock.modules) |m| {
        if (!config.validModule(m)) die("{s} lists '{s}', which is not a module name", .{ lock_name, m });
    }
    if (!std.mem.eql(u8, lock.stack, s.stack_module.value))
        die("{s} was written with the stack {s}; this configuration loads {s}. Write the lock again, or select that stack", .{ lock_name, lock.stack, s.stack_module.value });
    const locked_extend = lockedModule(lock.modules, s.extend_module.value);
    // The cache check and the shim install run before the prelude, so a
    // failure there returns 2 with the shell untouched. The family, gcc and
    // libc probes run after the modules and restore the shell the script
    // started in, without publishing it. The rpath settings and the prefix
    // export follow those probes, the same way `dev` does.
    const mode = s.dev_static.value;
    const static_saved: ?DevSaved = if (mode == .off) null else withLangSaved(c, s, newDevSaved(c));
    const guard: ?StaticGuard = if (mode == .off) null else staticGuard(c);
    var out: std.ArrayList(u8) = .empty;
    if (guard) |held| out.appendSlice(a, held.open) catch oom();
    if (mode != .off) out.appendSlice(a, staticCacheLines(c, mode)) catch oom();
    if (static_saved) |saved| out.appendSlice(a, str(a, "local eb_local_dev_saved_base={s}\n", .{q(a, saved.base)})) catch oom();
    // Skip the prelude's extension load when the lock already names it. The
    // extension is then loaded once inside the target guard, and the stack
    // is left off the locked module line because the prelude loaded it.
    out.appendSlice(a, environmentPrelude(c, s, installed, true, "", locked_extend == null)) catch oom();
    out.appendSlice(a, str(a,
        \\if [ "${{EESSI_SOFTWARE_SUBDIR-}}" != {s} ]; then
        \\    echo "eb-local: {s} was written for the CPU target "{s}", and this shell has ${{EESSI_SOFTWARE_SUBDIR:-none}}; its modules are not loaded." >&2
        \\
    , .{ q(a, lock.cpu_target), lock_name, q(a, lock.cpu_target) })) catch oom();
    // The stack module can keep its name across an EESSI release, and the
    // CPU subdir often does too. The version is what says these modules
    // were resolved for another release. An empty one is a lock from before
    // the field was recorded, and still loads.
    if (lock.eessi_version.len > 0) out.appendSlice(a, str(a,
        \\elif [ "${{EESSI_VERSION-}}" != {s} ]; then
        \\    echo "eb-local: {s} was written for EESSI "{s}", and this shell has ${{EESSI_VERSION:-none}}; its modules are not loaded." >&2
        \\
    , .{ q(a, lock.eessi_version), lock_name, q(a, lock.eessi_version) })) catch oom();
    out.appendSlice(a, "else\n") catch oom();
    // Lmod resolves every name on one load line before loading any of them,
    // and the extension is on MODULEPATH only after the stack. Load a
    // recorded extension on its own line first.
    if (locked_extend) |m| out.appendSlice(a, str(a, "module load {s}\n", .{q(a, m)})) catch oom();
    var loaded: usize = 0;
    for (lock.modules) |m| {
        if (isModule(m, s.stack_module.value) or isModule(m, s.extend_module.value)) continue;
        if (loaded == 0) out.appendSlice(a, "module load") catch oom();
        out.appendSlice(a, str(a, " {s}", .{q(a, m)})) catch oom();
        loaded += 1;
    }
    if (loaded > 0) out.append(a, '\n') catch oom();
    out.appendSlice(a, drop_rpath_wrappers) catch oom();
    if (mode == .musl) refuseMuslModules(c, s, lock.modules);
    if (mode == .off) out.appendSlice(a, lockedRpathWrapperLines(c, s, lock.modules)) catch oom();
    if (guard) |held| out.appendSlice(a, staticProbeLines(c, s, mode, held.on_fail)) catch oom();
    out.appendSlice(a, installed_rpath_settings) catch oom();
    appendShell(a, &out, host_ca_bundle);
    const dev_root = std.fs.path.join(a, &.{ installed.prefix, "dev" }) catch oom();
    out.appendSlice(a, str(a, "export EB_LOCAL_DEV_PREFIX={s}\"/${{EESSI_VERSION-}}/${{EESSI_SOFTWARE_SUBDIR-}}${{EESSI_ACCELERATOR_TARGET:+/$EESSI_ACCELERATOR_TARGET}}\"\n", .{q(a, dev_root)})) catch oom();
    if (mode != .off) out.appendSlice(a, staticExportLines(c, mode)) catch oom();
    appendShell(a, &out, dev_cargo_note);
    appendShell(a, &out, extend.cargo_linker);
    devLangLines(a, s, installed.prefix, &out);
    out.appendSlice(a, "fi\n") catch oom();
    const lines = emittedLines(a, envStrict(c, g), out.items);
    if (g.json_out) {
        var plan = envPlan(c, s, installed, g, .locked, true, locked_extend == null, lines);
        plan.mode = mode;
        if (mode == .musl) plan.musl_zig = muslZig(c, s);
        if (static_saved) |saved| plan.saved_base = saved.base;
        plan.lock_cpu = lock.cpu_target;
        plan.lock_version = lock.eessi_version;
        plan.lock_extend = locked_extend;
        plan.lock_mods = lockedMods(a, s, lock.modules);
        plan.lock_buildenv = hasBuildenvModule(s, lock.modules);
        return emitEnvChange(c, "dev", plan);
    }
    evalHint("dev --locked");
    if (!emit(lines)) return 1;
    staticHint(mode);
    return 0;
}

fn replacePrelude(c: Ctx, saved: DevSaved) []const u8 {
    const current = c.env.get("LOADEDMODULES") orelse "";
    if (!validModuleList(current))
        die("LOADEDMODULES contains a module name that cannot be replaced", .{});
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(c.a, str(c.a, "local eb_local_dev_saved_base={s}\n", .{q(c.a, saved.base)})) catch oom();
    // Before the stack and the caller's modules load, so a name a module
    // sets is not recorded as the caller's.
    appendShell(c.a, &out, dev_cargo_note);
    var wrote_unload = false;
    var it = std.mem.splitScalar(u8, saved.active, ':');
    while (it.next()) |module| {
        if (module.len == 0 or moduleInList(saved.prior, module) or !moduleInList(current, module)) continue;
        if (!wrote_unload) {
            out.appendSlice(c.a, "module unload") catch oom();
            wrote_unload = true;
        }
        out.appendSlice(c.a, str(c.a, " {s}", .{q(c.a, module)})) catch oom();
    }
    if (wrote_unload) out.append(c.a, '\n') catch oom();
    return out.items;
}

/// The machine name uname reports, for a zig target and a musl triple.
fn hostArch(buf: *[65]u8) []const u8 {
    var u: linux.utsname = undefined;
    if (linux.errno(linux.uname(&u)) != .SUCCESS) return "x86_64";
    const name = std.mem.sliceTo(&u.machine, 0);
    if (name.len == 0 or name.len > buf.len) return "x86_64";
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

fn stackVersion(s: config.Settings) []const u8 {
    const m = s.stack_module.value;
    if (std.mem.lastIndexOfScalar(u8, m, '/')) |i| if (i + 1 < m.len) return m[i + 1 ..];
    return "2026.06";
}

/// The family `--static` refuses, when `module` names one. GCC and CUDA stay.
fn staticFamily(module: []const u8) ?[]const u8 {
    if (llvmToolchain(module)) |tc| return tc;
    for ([_][]const u8{ "intel", "NVHPC" }) |name| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, module, from, name)) |at| {
            const end = at + name.len;
            const before_ok = at == 0 or module[at - 1] == '/' or module[at - 1] == '-';
            const after_ok = end == module.len or module[end] == '/' or module[end] == '-';
            if (before_ok and after_ok) return name;
            from = at + 1;
        }
    }
    return null;
}

fn refuseStaticBuildenv(s: config.Settings) void {
    if (std.mem.eql(u8, s.dev_buildenv.from, "default")) return;
    if (staticFamily(s.dev_buildenv.value)) |fam|
        die("dev --static refuses --buildenv {s}; it is the {s} family", .{ s.dev_buildenv.value, fam });
}

fn refuseMuslModules(c: Ctx, s: config.Settings, extra: []const []const u8) void {
    var arch_buf: [65]u8 = undefined;
    const arch = hostArch(&arch_buf);
    var triple_buf: [96]u8 = undefined;
    const triple = staticlink.muslTriple(arch, &triple_buf);
    var libs: std.ArrayList([]const u8) = .empty;
    const note_one = struct {
        fn f(ctx: Ctx, module: []const u8, rust_triple: []const u8, found: *std.ArrayList([]const u8)) void {
            if (staticlink.isRust(module)) die("EESSI Rust has no {s} standard library", .{rust_triple});
            if (staticlink.muslLibrary(module)) found.append(ctx.a, module) catch oom();
        }
    }.f;
    for (s.dev_modules.value) |m| note_one(c, m, triple, &libs);
    for (extra) |m| {
        var again = false;
        for (s.dev_modules.value) |old| if (std.mem.eql(u8, old, m)) {
            again = true;
        };
        if (!again) note_one(c, m, triple, &libs);
    }
    if (libs.items.len == 0) return;
    const list = std.mem.join(c.a, " ", libs.items) catch oom();
    if (std.mem.eql(u8, s.dev_static.from, "option --static")) {
        warn("dev --static=musl links C and C++ with musl, and {s} was built for glibc", .{list});
    } else die("dev --static=musl refuses {s}, which was built for glibc; pass --static=musl to link it anyway", .{list});
}

fn muslZig(c: Ctx, s: config.Settings) []const u8 {
    if (s.dev_zig.value.len > 0) {
        if (!isFile(s.dev_zig.value)) die("dev --static=musl cannot run {s}", .{s.dev_zig.value});
        return s.dev_zig.value;
    }
    const path = c.env.get("PATH") orelse "";
    return (proc.which(c.a, "zig", path) catch null) orelse
        die("dev --static=musl needs zig on PATH, or dev.zig", .{});
}

/// The live shell, recorded before a static script changes it. The module
/// list and every exported name are taken when the script starts, not from
/// `EB_LOCAL_DEV_SAVED`. `env` and `od` are absolute so a probe that replaces
/// `PATH` can still read them. `od -v` keeps a repeated 16-byte line, which
/// POSIX od otherwise prints as `*`. A failure here returns before the prelude.
const static_open =
    \\local _eb_local_mods_prior=${LOADEDMODULES-}
    \\local _eb_local_snap
    \\_eb_local_snap=$(set -o pipefail; @@ENV@@ -0 | @@OD@@ -An -v -tx1) || return 2
    \\
;

/// Probe failure. Modules the script added are unloaded newest first, then
/// modules it removed are loaded so `LOADEDMODULES` is the snapshot list.
/// The saved environment is applied after that, which puts back names a
/// module export set and did not undo. The awk reads the hex in the C
/// locale, so a byte above 127 stays one byte. The two functions exist only
/// for this exit and are removed before it returns.
const static_on_fail =
    \\_eb_local_restore_modules() {
    \\    local _eb_local_cur _eb_local_mod _eb_local_want _eb_local_have
    \\    local _eb_local_w _eb_local_h _eb_local_want_rest _eb_local_have_rest
    \\    _eb_local_cur=${LOADEDMODULES-}
    \\    while [ -n "$_eb_local_cur" ]; do
    \\        case $_eb_local_cur in
    \\            *:*) _eb_local_mod=${_eb_local_cur##*:}; _eb_local_cur=${_eb_local_cur%:*} ;;
    \\            *) _eb_local_mod=$_eb_local_cur; _eb_local_cur= ;;
    \\        esac
    \\        [ -n "$_eb_local_mod" ] || continue
    \\        case ":${1}:" in
    \\            *":${_eb_local_mod}:"*) ;;
    \\            *) module unload "$_eb_local_mod" || true ;;
    \\        esac
    \\    done
    \\    _eb_local_want=$1
    \\    _eb_local_have=${LOADEDMODULES-}
    \\    while [ -n "$_eb_local_want" ] && [ -n "$_eb_local_have" ]; do
    \\        case $_eb_local_want in
    \\            *:*) _eb_local_w=${_eb_local_want%%:*}; _eb_local_want_rest=${_eb_local_want#*:} ;;
    \\            *) _eb_local_w=$_eb_local_want; _eb_local_want_rest= ;;
    \\        esac
    \\        case $_eb_local_have in
    \\            *:*) _eb_local_h=${_eb_local_have%%:*}; _eb_local_have_rest=${_eb_local_have#*:} ;;
    \\            *) _eb_local_h=$_eb_local_have; _eb_local_have_rest= ;;
    \\        esac
    \\        [ "$_eb_local_w" = "$_eb_local_h" ] || break
    \\        _eb_local_want=$_eb_local_want_rest
    \\        _eb_local_have=$_eb_local_have_rest
    \\    done
    \\    if [ -n "$_eb_local_have" ] || [ -n "$_eb_local_want" ]; then
    \\        _eb_local_cur=$_eb_local_have
    \\        while [ -n "$_eb_local_cur" ]; do
    \\            case $_eb_local_cur in
    \\                *:*) _eb_local_mod=${_eb_local_cur##*:}; _eb_local_cur=${_eb_local_cur%:*} ;;
    \\                *) _eb_local_mod=$_eb_local_cur; _eb_local_cur= ;;
    \\            esac
    \\            [ -n "$_eb_local_mod" ] || continue
    \\            module unload "$_eb_local_mod" || true
    \\        done
    \\        _eb_local_cur=$_eb_local_want
    \\        while [ -n "$_eb_local_cur" ]; do
    \\            case $_eb_local_cur in
    \\                *:*) _eb_local_mod=${_eb_local_cur%%:*}; _eb_local_cur=${_eb_local_cur#*:} ;;
    \\                *) _eb_local_mod=$_eb_local_cur; _eb_local_cur= ;;
    \\            esac
    \\            [ -n "$_eb_local_mod" ] || continue
    \\            module load "$_eb_local_mod" || true
    \\        done
    \\    fi
    \\}
    \\_eb_local_restore_env() {
    \\    eval "$(
    \\        {
    \\            printf '%s\n' "$1"
    \\            printf '%s\n' ---
    \\            @@ENV@@ -0 | @@OD@@ -An -v -tx1
    \\        } | LC_ALL=C @@AWK@@ '
    \\function hexval(s,    i, c, v) {
    \\    v = 0
    \\    for (i = 1; i <= length(s); i++) {
    \\        c = substr(s, i, 1)
    \\        v = v * 16 + index("0123456789abcdef", tolower(c)) - 1
    \\    }
    \\    return v
    \\}
    \\function shellq(s,    i, c, o) {
    \\    o = "$'\''"
    \\    for (i = 1; i <= length(s); i++) {
    \\        c = substr(s, i, 1)
    \\        if (c == "\\") o = o "\\\\"
    \\        else if (c == "'\''") o = o "\\'\''"
    \\        else if (c == "\n") o = o "\\n"
    \\        else if (c == "\r") o = o "\\r"
    \\        else o = o c
    \\    }
    \\    return o "'\''"
    \\}
    \\function consider(rec,    eq, name, val) {
    \\    eq = index(rec, "=")
    \\    if (eq <= 1) return
    \\    name = substr(rec, 1, eq - 1)
    \\    val = substr(rec, eq + 1)
    \\    if (name !~ /^[A-Za-z_][A-Za-z0-9_]*$/) return
    \\    if (phase == 1) snap[name] = val
    \\    else cur[name] = 1
    \\}
    \\function feed(    i) {
    \\    for (i = 1; i <= NF; i++) {
    \\        if ($i == "00") {
    \\            if (rec != "") consider(rec)
    \\            rec = ""
    \\        } else if ($i ~ /^[0-9a-fA-F][0-9a-fA-F]$/) {
    \\            rec = rec sprintf("%c", hexval($i))
    \\        }
    \\    }
    \\}
    \\BEGIN { phase = 1; rec = "" }
    \\$0 == "---" { if (rec != "") consider(rec); rec = ""; phase = 2; next }
    \\{ feed() }
    \\END {
    \\    if (rec != "") consider(rec)
    \\    for (name in cur) if (!(name in snap)) printf "unset %s\n", name
    \\    for (name in snap) printf "export %s=%s\n", name, shellq(snap[name])
    \\}
    \\'
    \\    )"
    \\}
    \\_eb_local_restore_modules "$_eb_local_mods_prior"
    \\_eb_local_restore_env "$_eb_local_snap"
    \\unset -f _eb_local_restore_modules _eb_local_restore_env
    \\
;

const StaticGuard = struct {
    open: []const u8,
    on_fail: []const u8,
};

fn toolBin(c: Ctx, name: []const u8, fallback: []const u8) []const u8 {
    return (proc.which(c.a, name, c.env.get("PATH") orelse "") catch null) orelse fallback;
}

fn fillTools(a: Allocator, template: []const u8, env_bin: []const u8, od_bin: []const u8, awk_bin: []const u8) []const u8 {
    const with_env = std.mem.replaceOwned(u8, a, template, "@@ENV@@", env_bin) catch oom();
    const with_od = std.mem.replaceOwned(u8, a, with_env, "@@OD@@", od_bin) catch oom();
    return std.mem.replaceOwned(u8, a, with_od, "@@AWK@@", awk_bin) catch oom();
}

/// One restore for `dev --static` and `dev --locked --static`. The snapshot
/// is the calling shell. `currentDevSaved` stays the record `--replace`
/// publishes after the probes succeed.
fn staticGuard(c: Ctx) StaticGuard {
    const env_bin = q(c.a, toolBin(c, "env", "/usr/bin/env"));
    const od_bin = q(c.a, toolBin(c, "od", "/usr/bin/od"));
    const awk_bin = q(c.a, toolBin(c, "awk", "/usr/bin/awk"));
    return .{
        .open = fillTools(c.a, static_open, env_bin, od_bin, awk_bin),
        .on_fail = fillTools(c.a, static_on_fail, env_bin, od_bin, awk_bin),
    };
}

fn staticCacheLines(c: Ctx, mode: staticlink.Mode) []const u8 {
    return staticlink.cacheLines(c.a, mode) catch oom();
}

fn staticProbeLines(c: Ctx, s: config.Settings, mode: staticlink.Mode, on_fail: []const u8) []const u8 {
    const zig_q: ?[]const u8 = if (mode == .musl) q(c.a, muslZig(c, s)) else null;
    return staticlink.probeLines(c.a, mode, zig_q, on_fail) catch oom();
}

fn staticExportLines(c: Ctx, mode: staticlink.Mode) []const u8 {
    return staticlink.exportLines(c.a, mode) catch oom();
}

fn staticHint(mode: staticlink.Mode) void {
    if (mode == .off) return;
    warn("verify the program with eb-local check --static BIN.", .{});
    cli.err("  A static glibc can still open nsswitch, locales, iconv and shared objects, and those fail outside the mount.\n", .{});
    cli.err("  -march=native follows the build environment. Set CFLAGS=-O2 before the build for a portable CPU.\n", .{});
}

fn uidMapText(c: Ctx) []const u8 {
    var path: []const u8 = "/proc/self/uid_map";
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_UID_MAP"))) |p| path = p;
    }
    const fd = sys.openat(fsx.cwd, path, .{}, 0) catch return "";
    defer sys.close(fd);
    return fsx.readAll(c.a, fd, 1 << 16) catch "";
}

fn mountView(c: Ctx) cvmfs.View {
    const repo = cvmfs.repository(c.env);
    const mount = cvmfs.mountState(repo.path, cvmfsMountOverride(c));
    return cvmfs.classify(c.a, repo, mount, mountinfoSoft(c), uidMapText(c), c.env) catch oom();
}

fn compatBash(c: Ctx, s: config.Settings, at: []const u8) []const u8 {
    var buf: [65]u8 = undefined;
    const arch = hostArch(&buf);
    const ver = if (nonEmpty(c.env.get("EESSI_VERSION"))) |v| v else stackVersion(s);
    return std.fs.path.join(c.a, &.{ at, "versions", ver, "compat", "linux", arch, "bin", "bash" }) catch oom();
}

const Mountrepo = struct { at: []const u8, interp: []const u8, name: []const u8 };

/// A mountrepo mount whose compat interpreter is not a file, or null.
fn mountrepoProblem(c: Ctx, s: config.Settings) ?Mountrepo {
    const view = mountView(c);
    if (view.kind != .mountrepo) return null;
    const repo = cvmfs.repository(c.env);
    const at = if (view.at.len > 0) view.at else repo.path;
    const compat = cvmfs.compatInterpreter(c.a, compatBash(c, s, at));
    if (!compat.missing) return null;
    return .{ .at = at, .interp = compat.interp, .name = repo.name };
}

fn cvmfsexecKind(kind: cvmfs.Kind) cvmfsexec.Kind {
    return switch (kind) {
        .system => .system,
        .namespace => .namespace,
        .mountrepo => .mountrepo,
        .absent => .absent,
        .other => .other,
    };
}

const CvmfsexecProbe = struct {
    a: Allocator,
    path: []const u8,

    /// The program in the checkout `named`.
    pub fn checkout(p: CvmfsexecProbe, named: []const u8) ?[]const u8 {
        const within = std.fs.path.join(p.a, &.{ named, "cvmfsexec" }) catch oom();
        return proc.resolveExecutable(p.a, within, null) catch oom();
    }

    /// `named` as the program, in the working directory when it has no slash.
    pub fn itself(p: CvmfsexecProbe, named: []const u8) ?[]const u8 {
        const at = if (std.mem.indexOfScalar(u8, named, '/') == null) str(p.a, "./{s}", .{named}) else named;
        return proc.resolveExecutable(p.a, at, null) catch oom();
    }

    /// False only when the working directory has no entry `named`.
    pub fn present(_: CvmfsexecProbe, named: []const u8) bool {
        _ = fsx.statAt(fsx.cwd, named, false) catch |err| return err != error.NotFound;
        return true;
    }

    /// `name` on PATH.
    pub fn onPath(p: CvmfsexecProbe, name: []const u8) ?[]const u8 {
        return proc.which(p.a, name, p.path) catch oom();
    }
};

/// The cvmfsexec program in the order of `cvmfsexec.lookup`.
fn cvmfsexecProgram(c: Ctx) []const u8 {
    const named = nonEmpty(c.env.get("CVMFSEXEC"));
    const probe: CvmfsexecProbe = .{ .a = c.a, .path = c.env.get("PATH") orelse "" };
    if (cvmfsexec.lookup(named, probe)) |exe| return exe;
    if (named) |name| die("CVMFSEXEC={s} names no cvmfsexec program", .{name});
    die("cvmfsexec is not on PATH; set CVMFSEXEC to a cvmfsexec checkout", .{});
}

const CvmfsexecRunner = struct {
    a: Allocator,
    envp: proc.Envp,

    /// Run `argv` on this terminal and return its status.
    pub fn run(r: CvmfsexecRunner, argv: []const []const u8) u8 {
        return stop(runAttached(r.a, argv, r.envp));
    }
};

/// `eb-local --cvmfsexec COMMAND...`: the status of COMMAND inside cvmfsexec,
/// or null when COMMAND runs in this process.
fn enterCvmfsexec(c: Ctx, args: []const []const u8) ?u8 {
    const a = c.a;
    const kind = cvmfsexecKind(mountView(c).kind);
    const self_probe: cvmfsexec.Self = .{};
    const mark = cvmfsexec.readMark(c.env.get(cvmfsexec.entered_var), self_probe);
    const in_namespace = cvmfsexec.inside(mark, c.env.get("CVMFSEXEC_CMDFD"), cvmfs.identityUidMap(uidMapText(c)));
    switch (cvmfsexec.decide(args, kind, in_namespace)) {
        .direct => return null,
        .refuse => {
            if (cvmfsexec.requested(args[1..])) die("--cvmfsexec is repeated", .{});
            die("--cvmfsexec does not enter cvmfsexec again from inside a cvmfsexec namespace", .{});
        },
        .enter => {},
    }
    const program = cvmfsexecProgram(c);
    var exe_buf: [sys.path_max]u8 = undefined;
    const self = selfExe(&exe_buf) orelse die("cannot find this program's own path", .{});
    var env = c.env.clone(a) catch oom();
    env.put(cvmfsexec.entered_var, cvmfsexec.formatMark(a, self_probe.here()) catch oom()) catch oom();
    const runner: CvmfsexecRunner = .{ .a = a, .envp = envpOf(a, &env) };
    return cvmfsexec.launch(a, program, cvmfs.repository(c.env).name, self, args[1..], runner) catch oom();
}

fn refuseOutsideCvmfs(c: Ctx, s: config.Settings) void {
    if (mountrepoProblem(c, s)) |p|
        die("EESSI is mounted at {s} but its programs need {s}; run inside `cvmfsexec {s} -- ...` (or bind {s} to /cvmfs/{s})", .{ p.at, p.interp, p.name, p.at, p.name });
}

const dev_cargo_note =
    \\# The Cargo linker lines that follow replace these variables.
    \\# eb_local_dev_saved_base is set only for dev --replace.
    \\if [ -n "${eb_local_dev_saved_base+x}" ]; then
    \\    _eb_local_cargo_hex() {
    \\        printf '%s' "$1" | od -v -An -tx1 | tr -d ' \n'
    \\    }
    \\    _eb_local_cargo_note() {
    \\        _eb_local_cargo_name=$1
    \\        # An explicit ASCII set. [A-Z] matches i under a Turkish locale.
    \\        case ${_eb_local_cargo_name} in
    \\            [ABCDEFGHIJKLMNOPQRSTUVWXYZ_][ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*) ;;
    \\            *) return 0 ;;
    \\        esac
    \\        case "
    \\${eb_local_dev_saved_base}
    \\" in
    \\            *"
    \\${_eb_local_cargo_name}:"*)
    \\                return 0
    \\                ;;
    \\        esac
    \\        _eb_local_cargo_present=
    \\        eval "_eb_local_cargo_present=\${${_eb_local_cargo_name}+x}"
    \\        if [ -n "${_eb_local_cargo_present}" ]; then
    \\            _eb_local_cargo_value=
    \\            eval "_eb_local_cargo_value=\"\${${_eb_local_cargo_name}}\""
    \\            _eb_local_cargo_encoded=$(_eb_local_cargo_hex "$_eb_local_cargo_value")
    \\            eb_local_dev_saved_base="${eb_local_dev_saved_base}
    \\${_eb_local_cargo_name}:s${_eb_local_cargo_encoded}"
    \\        else
    \\            eb_local_dev_saved_base="${eb_local_dev_saved_base}
    \\${_eb_local_cargo_name}:u"
    \\        fi
    \\    }
    \\    _eb_local_cargo_saved=$(env | LC_ALL=C awk -F= '/^CARGO_TARGET_[A-Z0-9_]*_(LINKER|RUSTFLAGS)=/{print $1}')
    \\    if [ -n "${_eb_local_cargo_saved}" ]; then
    \\        while IFS= read -r _eb_local_cargo_name; do
    \\            [ -n "${_eb_local_cargo_name}" ] || continue
    \\            _eb_local_cargo_note "${_eb_local_cargo_name}"
    \\        done <<EOF
    \\${_eb_local_cargo_saved}
    \\EOF
    \\    fi
    \\    _eb_local_triple=""
    \\    if _eb_local_host=$(rustc -vV 2>/dev/null); then
    \\        _eb_local_triple=$(printf '%s\n' "$_eb_local_host" | awk '/^host:/{print $2}')
    \\    fi
    \\    # [:lower:] and [:upper:] follow the caller locale. Turkish leaves i as i.
    \\    _eb_local_triple_env=$(printf '%s' "${_eb_local_triple}" | LC_ALL=C tr '[:lower:]-' '[:upper:]_')
    \\    if [ -n "${_eb_local_triple_env}" ]; then
    \\        _eb_local_cargo_note "CARGO_TARGET_${_eb_local_triple_env}_LINKER"
    \\        _eb_local_cargo_note "CARGO_TARGET_${_eb_local_triple_env}_RUSTFLAGS"
    \\    fi
    \\    unset -f _eb_local_cargo_hex _eb_local_cargo_note
    \\    unset _eb_local_cargo_name _eb_local_cargo_present _eb_local_cargo_value _eb_local_cargo_encoded \
    \\        _eb_local_cargo_saved _eb_local_triple _eb_local_host _eb_local_triple_env
    \\fi
;

const record_active_modules =
    \\EB_LOCAL_DEV_SAVED=$(printf '%s\nactive:%s' "$eb_local_dev_saved_base" "${LOADEDMODULES-}")
    \\unset eb_local_dev_saved_base
    \\export EB_LOCAL_DEV_SAVED
    \\
;

fn cmdDev(c: Ctx, s: config.Settings, g: Global, extra: []const []const u8) u8 {
    const a = c.a;
    refuseOutsideCvmfs(c, s);
    const mode = s.dev_static.value;
    if (mode != .off) refuseStaticBuildenv(s);
    if (mode == .musl) {
        refuseMuslModules(c, s, extra);
        _ = muslZig(c, s);
    }
    // A module is loaded once, where it is first named; a chosen build
    // environment only last. Left at the default, the build environment that
    // comes last depends on the compilers, so one named here stays.
    const chosen = !std.mem.eql(u8, s.dev_buildenv.from, "default");
    var mods: std.ArrayList([]const u8) = .empty;
    for ([_][]const []const u8{ s.dev_modules.value, extra }) |names| for (names) |m| {
        if (chosen and std.mem.eql(u8, m, s.dev_buildenv.value)) continue;
        for (mods.items) |seen| {
            if (std.mem.eql(u8, seen, m)) break;
        } else mods.append(a, m) catch oom();
    };
    const installed = place(c, s);
    if (!shadowGate(c, s, g, installed, "dev")) return 1;
    if (g.replace and (g.lock or g.locked))
        die("dev --replace does not go with --lock or --locked", .{});
    if (g.locked) {
        if (extra.len > 0) die("dev --locked loads the modules of {s}; name none on the line", .{lock_name});
        if (g.envrc) return writeEnvrc(c, replay(a, "dev", s, g, installed.prefix, extra));
        return lockedLines(c, s, g, installed);
    }
    if (g.envrc) return writeEnvrc(c, replay(a, "dev", s, g, installed.prefix, extra));
    if (!g.json_out and !g.lock) evalHint(replay(a, "dev", s, g, installed.prefix, extra));
    var out: std.ArrayList(u8) = .empty;
    // The cache check and the shim install return 2 before the prelude
    // changes a name. The family, gcc and libc probes run after the modules,
    // because they read those compilers, and their one exit restores the
    // shell the script started in without publishing a record. On --replace
    // that record is still `currentDevSaved`, and it is exported only after
    // the probes succeed. The rpath settings, the CA bundle and the prefix
    // export run only after those probes; the static exports follow the
    // rpath settings. A dynamic dev emits none of the static lines, so its
    // script is unchanged.
    const guard: ?StaticGuard = if (mode == .off) null else staticGuard(c);
    const static_saved: ?DevSaved = if (mode == .off) null else withLangSaved(c, s, if (g.replace) currentDevSaved(c) else newDevSaved(c));
    if (guard) |held| out.appendSlice(a, held.open) catch oom();
    if (mode != .off) out.appendSlice(a, staticCacheLines(c, mode)) catch oom();
    const setup = if (g.replace) blk: {
        const saved = if (static_saved) |saved| saved else withLangSaved(c, s, currentDevSaved(c));
        break :blk replacePrelude(c, saved);
    } else if (static_saved) |saved|
        str(a, "local eb_local_dev_saved_base={s}\n", .{q(a, saved.base)})
    else
        "";
    out.appendSlice(a, environmentLines(c, s, installed, g.pure, setup)) catch oom();
    // The modules the program uses first, the build environment last, so
    // its wrappers come first on PATH. When the program links, they record
    // a run path for each directory on LIBRARY_PATH, which the modules set
    // in either order, so the program runs without LD_LIBRARY_PATH.
    if (mods.items.len > 0) {
        out.appendSlice(a, "module load") catch oom();
        for (mods.items) |m| out.appendSlice(a, str(a, " {s}", .{q(a, m)})) catch oom();
        out.append(a, '\n') catch oom();
    }
    // A previous dev may have put RPATH wrappers first on PATH. Drop that
    // directory before this dev chooses again, or a later build environment
    // stays hidden behind the wrappers.
    out.appendSlice(a, drop_rpath_wrappers) catch oom();
    out.appendSlice(a, buildenvLines(c, s, mode == .off)) catch oom();
    if (guard) |held| out.appendSlice(a, staticProbeLines(c, s, mode, held.on_fail)) catch oom();
    out.appendSlice(a, installed_rpath_settings) catch oom();
    appendShell(a, &out, host_ca_bundle);
    // A program linked here belongs to this shell's CPU (and GPU) target, so
    // its install directory names them; the shell fills them in once EESSI
    // has picked them.
    const dev_root = std.fs.path.join(a, &.{ installed.prefix, "dev" }) catch oom();
    out.appendSlice(a, str(a, "export EB_LOCAL_DEV_PREFIX={s}\"/${{EESSI_VERSION-}}/${{EESSI_SOFTWARE_SUBDIR-}}${{EESSI_ACCELERATOR_TARGET:+/$EESSI_ACCELERATOR_TARGET}}\"\n", .{q(a, dev_root)})) catch oom();
    if (mode != .off) out.appendSlice(a, staticExportLines(c, mode)) catch oom();
    // Same bytes as eb: extend.cargo_linker.
    // Host Cargo names were recorded in the replace prelude, before modules.
    appendShell(a, &out, extend.cargo_linker);
    devLangLines(a, s, installed.prefix, &out);
    if (g.replace) out.appendSlice(a, record_active_modules) catch oom();
    const lines = emittedLines(a, envStrict(c, g), out.items);
    if (g.lock or g.json_out) {
        var plan = envPlan(c, s, installed, g, .dev, g.pure, true, lines);
        plan.mode = mode;
        if (mode == .musl) plan.musl_zig = muslZig(c, s);
        plan.mods = mods.items;
        plan.replace = g.replace;
        if (g.replace) {
            const saved = if (static_saved) |saved| saved else withLangSaved(c, s, currentDevSaved(c));
            plan.saved_base = saved.base;
            plan.replace_unload = replaceUnload(c, saved);
        } else if (static_saved) |saved| plan.saved_base = saved.base;
        if (g.lock) return writeLock(c, s, plan);
        return emitEnvChange(c, "dev", plan);
    }
    if (!emit(lines)) return 1;
    staticHint(mode);
    if (!g.pure and nonEmpty(c.env.get("LD_LIBRARY_PATH")) != null) {
        warn("LD_LIBRARY_PATH is set in this shell; programs built here do not need it,", .{});
        cli.err("  and it can mix host libraries into EESSI's. Unset it unless you know you need it.\n", .{});
    }
    // Only the GCC build environment is known to lack LLVM wrappers; a site's
    // own buildenv may wrap clang under any name.
    // With the default, buildenvLines picks the build environment for the
    // compilers; a chosen GCC one is loaded as it is, so say what it misses.
    if (!std.mem.eql(u8, s.dev_buildenv.from, "default") and gccBuildenv(s.dev_buildenv.value)) {
        for (mods.items) |m| if (llvmToolchain(m)) |tc| {
            warn("{s} belongs to the {s} toolchain, but {s} wraps only the GCC compilers;", .{ m, tc, s.dev_buildenv.value });
            cli.err("  clang and flang get no run paths for its libraries. Name an lfoss build environment with --buildenv.\n", .{});
            break;
        };
    }
    return 0;
}

/// A build environment of the GCC toolchains, as EasyBuild names them.
fn gccBuildenv(module: []const u8) bool {
    if (llvmToolchain(module) != null) return false;
    for ([_][]const u8{ "foss", "gompi", "gfbf", "GCC", "GCCcore" }) |tc| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, module, from, tc)) |at| {
            const end = at + tc.len;
            const before_ok = at == 0 or module[at - 1] == '/' or module[at - 1] == '-';
            const after_ok = end == module.len or module[end] == '/' or module[end] == '-';
            if (before_ok and after_ok) return true;
            from = at + 1;
        }
    }
    return false;
}

/// The LLVM toolchain of the lfoss hierarchy a module name belongs to, as
/// EasyBuild names it in the module's version suffix, if any.
fn llvmToolchain(module: []const u8) ?[]const u8 {
    for ([_][]const u8{ "llvm-compilers", "lompi", "lfbf", "lfoss", "lmpflf" }) |tc| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, module, from, tc)) |at| {
            const end = at + tc.len;
            const before_ok = at == 0 or module[at - 1] == '/' or module[at - 1] == '-';
            const after_ok = end == module.len or module[end] == '/' or module[end] == '-';
            if (before_ok and after_ok) return tc;
            from = at + 1;
        }
    }
    return null;
}

test "onlyXalt is XALT's init library and nothing else" {
    try std.testing.expect(onlyXalt("/opt/xalt/current/lib64/libxalt_init.so:"));
    try std.testing.expect(onlyXalt("/opt/xalt/lib64/libxalt_init.so /usr/lib/xalt/libxalt_init.so.1"));
    try std.testing.expect(!onlyXalt(""));
    try std.testing.expect(!onlyXalt(":"));
    try std.testing.expect(!onlyXalt("/opt/xalt/lib64/libxalt_init.so:/home/u/hack.so"));
    try std.testing.expect(!onlyXalt("/home/u/libxalt.so"));
}

test "llvmToolchain names the lfoss hierarchy and nothing else" {
    try std.testing.expectEqualStrings("lfoss", llvmToolchain("ScaLAPACK/2.2.2-lfoss-2026.1-fb").?);
    try std.testing.expectEqualStrings("lompi", llvmToolchain("FFTW.MPI/3.3.10-lompi-2026.1").?);
    try std.testing.expectEqualStrings("llvm-compilers", llvmToolchain("llvm-compilers/21.1.8").?);
    try std.testing.expectEqualStrings("lfbf", llvmToolchain("lfbf/2026.1").?);
    try std.testing.expect(llvmToolchain("FFTW/3.3.10-GCC-15.2.0") == null);
    try std.testing.expect(llvmToolchain("buildenv/default-foss-2026.1") == null);
    try std.testing.expect(llvmToolchain("Xlfossy/1.0") == null);
    try std.testing.expectEqualStrings("lmpflf", llvmToolchain("X/1.0-lmpflf-2026.1").?);
}

test "gccBuildenv names the GCC build environments only" {
    try std.testing.expect(gccBuildenv("buildenv/default-foss-2026.1"));
    try std.testing.expect(gccBuildenv("buildenv/default-foss-2026.1-CUDA-13.3.0"));
    try std.testing.expect(gccBuildenv("buildenv/default-GCC-15.2.0"));
    try std.testing.expect(gccBuildenv("buildenv/foss-2026.1"));
    try std.testing.expect(gccBuildenv("foss/2026.1"));
    try std.testing.expect(gccBuildenv("GCCcore/15.2.0"));
    try std.testing.expect(!gccBuildenv("mygcc/1.0"));
    try std.testing.expect(!gccBuildenv("buildenv/default-lfoss-2026.1"));
    try std.testing.expect(!gccBuildenv("buildenv/site-llvm"));
    try std.testing.expect(!gccBuildenv("buildenv/default-intel-2026.1"));
}

/// Remove the wrapper directory a previous `dev` prepended. The new dev
/// adds its own afterwards when it still needs wrappers.
const drop_rpath_wrappers =
    \\if [ -n "${EB_LOCAL_RPATH_WRAPPERS-}" ]; then
    \\    _eb_local_path=
    \\    _eb_local_rest=$PATH
    \\    while [ -n "$_eb_local_rest" ]; do
    \\        case $_eb_local_rest in
    \\            *:*) _eb_local_ent=${_eb_local_rest%%:*}; _eb_local_rest=${_eb_local_rest#*:} ;;
    \\            *) _eb_local_ent=$_eb_local_rest; _eb_local_rest= ;;
    \\        esac
    \\        if [ "$_eb_local_ent" != "$EB_LOCAL_RPATH_WRAPPERS" ]; then
    \\            _eb_local_path=${_eb_local_path:+$_eb_local_path:}$_eb_local_ent
    \\        fi
    \\    done
    \\    PATH=$_eb_local_path
    \\    export PATH
    \\    unset EB_LOCAL_RPATH_WRAPPERS _eb_local_path _eb_local_rest _eb_local_ent
    \\fi
    \\
;

/// A Zig multiline string does not keep a newline after its last line.
fn appendShell(a: Allocator, out: *std.ArrayList(u8), text: []const u8) void {
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') out.append(a, '\n') catch oom();
    out.appendSlice(a, text) catch oom();
    if (text.len == 0 or text[text.len - 1] != '\n') out.append(a, '\n') catch oom();
}

/// Name the host's CA bundle for the tools that take it from a variable:
/// `extend.host_ca_bundle`, the lines `eb` and every build also run.
const host_ca_bundle = extend.host_ca_bundle;

/// Build-system settings that preserve run paths supplied by compiler
/// wrappers when a project is installed.
const installed_rpath_settings =
    \\case " ${CMAKE_ARGS-} " in
    \\    *" -DCMAKE_SKIP_RPATH="* | *" -DCMAKE_SKIP_RPATH:"*) ;;
    \\    *) CMAKE_ARGS="-DCMAKE_SKIP_RPATH=ON${CMAKE_ARGS:+ $CMAKE_ARGS}" ;;
    \\esac
    \\export CMAKE_ARGS
    \\EB_LOCAL_MESON_INSTALL_RPATH=
    \\_eb_local_seen=:
    \\_eb_local_eprefix=${EESSI_EPREFIX-}
    \\while [[ $_eb_local_eprefix == *//* ]]; do _eb_local_eprefix=${_eb_local_eprefix//\/\//\/}; done
    \\while [ "${_eb_local_eprefix%/}" != "$_eb_local_eprefix" ] && [ "$_eb_local_eprefix" != / ]; do _eb_local_eprefix=${_eb_local_eprefix%/}; done
    \\_eb_local_rest=${LIBRARY_PATH-}:
    \\while [ -n "$_eb_local_rest" ]; do
    \\    _eb_local_dir=${_eb_local_rest%%:*}
    \\    _eb_local_rest=${_eb_local_rest#*:}
    \\    while [[ $_eb_local_dir == *//* ]]; do _eb_local_dir=${_eb_local_dir//\/\//\/}; done
    \\    while [ "${_eb_local_dir%/}" != "$_eb_local_dir" ] && [ "$_eb_local_dir" != / ]; do _eb_local_dir=${_eb_local_dir%/}; done
    \\    case $_eb_local_dir in /?*) ;; *) continue ;; esac
    \\    case $_eb_local_dir in *,* | *:*) continue ;; esac
    \\    case $_eb_local_dir in /lib | /lib/* | /lib64 | /lib64/* | /usr | /usr/*) continue ;; esac
    \\    if [ -n "$_eb_local_eprefix" ]; then
    \\        case $_eb_local_dir in "$_eb_local_eprefix" | "$_eb_local_eprefix"/*) continue ;; esac
    \\    fi
    \\    case $_eb_local_seen in *":$_eb_local_dir:"*) continue ;; esac
    \\    _eb_local_seen=$_eb_local_seen$_eb_local_dir:
    \\    EB_LOCAL_MESON_INSTALL_RPATH=${EB_LOCAL_MESON_INSTALL_RPATH:+$EB_LOCAL_MESON_INSTALL_RPATH:}$_eb_local_dir
    \\done
    \\export EB_LOCAL_MESON_INSTALL_RPATH
    \\unset _eb_local_seen _eb_local_eprefix _eb_local_rest _eb_local_dir
    \\
;

/// Propagate an rpath wrapper failure through the shell function that applies
/// generated dev lines, so later exports do not report a successful dev.
fn rpathEval(a: Allocator, command: []const u8) []const u8 {
    return str(a, "_eb_local_wrap=$({s}) || return $?\neval \"$_eb_local_wrap\"\nunset _eb_local_wrap\n", .{command});
}

fn familyDetectLines(a: Allocator) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "eb_local_family=gcc\n") catch oom();
    for (config.families) |f|
        out.appendSlice(a, str(a, "if [ -n \"${{{s}-}}\" ]; then eb_local_family={s}; fi\n", .{ f.ebroot, f.name })) catch oom();
    return out.items;
}

/// The lines that load the build environment. A dev.buildenv the caller
/// chose is loaded as it is. The default depends on the compilers the
/// modules brought in, which only the shell knows after it loads them: the
/// family's buildenv when Lmod has it, else the one at the compiler's own
/// toolchain level (buildenv/default-NVHPC-26.9) when the site installed
/// that, else the GCC one for CUDA (nvcc links through gcc), else eb-local's
/// RPATH wrappers, so nothing links without run paths. A family the site set
/// to "none" goes to the wrappers without asking Lmod. Whichever loads, a clang that no wrapper covers then
/// gets one: the LLVM module sets EBROOTLLVM, not llvm-compilers' variable,
/// so its clang comes with the GCC build environment, which does not wrap it.
fn buildenvLines(c: Ctx, s: config.Settings, wrappers: bool) []const u8 {
    const a = c.a;
    const gcc = q(a, s.dev_buildenv.value);
    var exe_buf: [sys.path_max]u8 = undefined;
    const exe = q(a, selfExe(&exe_buf) orelse tool);
    const unwrapped = if (wrappers) rpathEval(a, str(a, "{s} rpath-wrappers --unwrapped", .{exe})) else "";
    const pin_python =
        \\if [ "${EB_LOCAL_PIN_BUILDENV_PYTHON-}" = 1 ] && [ -x "${EPREFIX-}/usr/bin/python3" ]; then
        \\    _eb_local_python_root=${XDG_RUNTIME_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}}
        \\    _eb_local_python_dir=$_eb_local_python_root/eb-local/python-pin
        \\    if mkdir -p "$_eb_local_python_dir" && chmod 700 "$_eb_local_python_dir"; then
        \\        if ln -sfn "$EPREFIX/usr/bin/python3" "$_eb_local_python_dir/python3"; then
        \\            case $PATH in "$_eb_local_python_dir"|"$_eb_local_python_dir":*) ;; *) PATH="$_eb_local_python_dir:$PATH" ;; esac
        \\            export PATH
        \\        else
        \\            echo "eb-local: cannot pin build environment Python" >&2
        \\        fi
        \\    else
        \\        echo "eb-local: cannot create a private Python wrapper directory" >&2
        \\    fi
        \\    unset _eb_local_python_root _eb_local_python_dir
        \\fi
        \\
    ;
    if (!std.mem.eql(u8, s.dev_buildenv.from, "default")) return str(a, "module load {s}\n{s}{s}", .{ gcc, pin_python, unwrapped });
    var out: std.ArrayList(u8) = .empty;
    const add = struct {
        fn f(al: Allocator, o: *std.ArrayList(u8), text: []const u8) void {
            o.appendSlice(al, text) catch oom();
            // A Zig multiline string does not keep a newline after its last line.
            if (text.len > 0 and text[text.len - 1] != '\n') o.append(al, '\n') catch oom();
        }
    }.f;
    add(a, &out, familyDetectLines(a));
    add(a, &out, "case $eb_local_family in\n");
    for (config.families, s.buildenv_for) |f, b| {
        // "none" from a site or the environment means the wrappers, with no
        // level build environment tried; the built-in "none" (NVHPC) does try.
        const refused = b.value.len == 0 and !std.mem.eql(u8, b.from, "default");
        const level = if (f.compiler.len == 0 or refused)
            "''"
        else
            str(a, "${{{s}:+buildenv/default-{s}-${s}}}", .{ f.version, f.compiler, f.version });
        add(a, &out, str(a, "    {s}) eb_local_buildenv={s} eb_local_level={s} ;;\n", .{ f.name, if (b.value.len == 0) "''" else q(a, b.value), level }));
    }
    add(a, &out, "    *) eb_local_buildenv= eb_local_level= ;;\nesac\n");
    // No build environment for the family, or a GCC one this stack lacks,
    // as on a partial copy of EESSI: eb-local's wrappers stand in and say so.
    const family_wrappers = if (wrappers) rpathEval(a, str(a, "{s} rpath-wrappers --for \"$eb_local_family\"", .{exe})) else ":";
    add(a, &out, str(a,
        \\if [ "$eb_local_family" = gcc ]; then
        \\    if ! module load {s}; then
        \\    {s}
        \\    fi
        \\elif [ -n "$eb_local_buildenv" ] && module is-avail "$eb_local_buildenv" >/dev/null 2>&1; then
        \\    module load "$eb_local_buildenv"
        \\elif [ -n "$eb_local_level" ] && module is-avail "$eb_local_level" >/dev/null 2>&1; then
        \\    module load "$eb_local_level"
        \\elif [ "$eb_local_family" = cuda ]; then
        \\    module load {s}
        \\else
        \\    {s}
        \\fi
        \\unset eb_local_family eb_local_buildenv eb_local_level
        \\
    , .{ gcc, family_wrappers, gcc, family_wrappers }));
    add(a, &out, pin_python);
    add(a, &out, unwrapped);
    return out.items;
}

/// With `only_unwrapped`, the wrappers are for the compilers that find
/// their linker themselves, where no wrapper of eb-local's or of a build
/// environment's comes first on PATH, and none at all is fine.
fn cmdRpathWrappers(c: Ctx, family: []const u8, only_unwrapped: bool) u8 {
    const a = c.a;
    const path = c.env.get("PATH") orelse "";
    const found = (if (only_unwrapped) rpath.unwrapped(a, path, &rpath.self_linking) else rpath.present(a, path)) catch oom();
    if (found.len == 0) {
        if (only_unwrapped) return 0;
        warn("no compiler or linker on PATH to wrap", .{});
        return 1;
    }
    const dir = rpath.directory(a, c.env, found) catch |e| switch (e) {
        error.NoCacheDir => die("rpath-wrappers needs an absolute XDG_CACHE_HOME or HOME", .{}),
        else => die("cannot work out the wrapper directory ({s})", .{storage.describeError(e)}),
    };
    rpath.write(a, dir, found) catch |e| die("cannot write RPATH wrappers in {s} ({s})", .{ dir, storage.describeError(e) });
    const names = std.mem.join(a, " ", found) catch oom();
    if (only_unwrapped) {
        warn("the build environment does not wrap {s};", .{names});
        cli.err("  RPATH wrappers for it come first ({s}), so what it links has run paths.\n", .{dir});
    } else if (family.len > 0) {
        warn("no build environment module for the {s} compilers is available;", .{family});
        cli.err("  RPATH wrappers for {s} stand in for it ({s}).\n", .{ names, dir });
    }
    return if (emit(str(a, "export PATH={s}:\"$PATH\"\nexport EB_LOCAL_RPATH_WRAPPERS={s}\n", .{ q(a, dir), q(a, dir) }))) 0 else 1;
}

// ---- check ----------------------------------------------------------------

const CheckFileJson = struct {
    path: []const u8,
    machine: []const u8,
    problems: std.ArrayList([]const u8) = .empty,
    /// Set by `check --static`. Absent from the ordinary check JSON.
    static_ok: bool = false,
    warnings: std.ArrayList([]const u8) = .empty,
    findings: std.ArrayList(CheckFindingJson) = .empty,
};

/// One finding about the copy of a module a needed library comes from.
const CheckFindingJson = struct {
    library: []const u8,
    /// `forwarder`, `broken-forwarder`, `old-copy`, `bypass`, `moved` or `gone`.
    kind: []const u8,
    module: []const u8,
    /// The software directory the run path names.
    root: []const u8,
    layer: []const u8,
    /// The copy `module load` gives, or the one that holds the library.
    other_root: ?[]const u8,
    other_layer: ?[]const u8,
    forwarder: ?ForwarderJson,
    fix: ?[]const u8,
    text: []const u8,
};

const StaticFileOut = struct {
    path: []const u8,
    machine: []const u8,
    static: bool,
    warnings: []const []const u8,
    problems: []const []const u8,
};

const StaticCheckReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "check",
    problem_count: usize,
    unreadable: bool,
    elf_count: usize,
    files: []const StaticFileOut,
};

const CheckFileOut = struct {
    path: []const u8,
    machine: []const u8,
    problems: []const []const u8,
    findings: []const CheckFindingJson,
};

const CheckReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "check",
    problem_count: usize,
    unreadable: bool,
    elf_count: usize,
    files: []const CheckFileOut,
    warning_count: usize,
};

/// The layers `check` matches libraries against, and the layer `rebind` and
/// `adopt` work on.
const CheckLayers = struct {
    lookup: providers.Lookup,
    /// The selected prefix; null when the layers come from the environment alone.
    prefix: ?[]const u8,
    layer: providers.Layer,
    eessi_version: []const u8,

    fn subject(l: *const CheckLayers, file: []const u8) providers.Subject {
        return .{ .file = file, .prefix = l.prefix, .layer = l.layer, .eessi_version = l.eessi_version };
    }
};

const CheckQueueItem = struct {
    path: []const u8,
    loader_root: ?[]const u8 = null,
    inherited_rpath: []const []const u8 = &.{},
};

const Check = struct {
    problems: usize = 0,
    json: bool = false,
    recursive: bool = false,
    /// `check --static`: fail a loader, a needed library or a run path.
    static_check: bool = false,
    /// `check --strict`: a library of a copy `module load` does not give is a problem.
    strict: bool = false,
    warnings: usize = 0,
    /// Read the configuration for the selected prefix. `check --prefix` does
    /// not, and takes the layers the environment names.
    configured: bool = true,
    g: Global = .{},
    settings: ?config.Settings = null,
    layers: ?*CheckLayers = null,
    files: std.ArrayList(CheckFileJson) = .empty,
    audited: std.StringHashMapUnmanaged(void) = .empty,
    queued: std.StringHashMapUnmanaged(void) = .empty,
    queue: std.ArrayList(CheckQueueItem) = .empty,

    fn canonicalKey(a: Allocator, path: []const u8) []const u8 {
        var buf: [sys.path_max]u8 = undefined;
        return a.dupe(u8, fsx.realpath(fsx.cwd, path, &buf) catch path) catch oom();
    }

    fn isAudited(k: *Check, a: Allocator, path: []const u8) bool {
        return k.audited.contains(canonicalKey(a, path));
    }

    fn markAudited(k: *Check, a: Allocator, path: []const u8) void {
        k.audited.put(a, canonicalKey(a, path), {}) catch oom();
    }

    fn enqueue(k: *Check, a: Allocator, path: []const u8, loader_root: ?[]const u8, inherited_rpath: []const []const u8) void {
        if (!k.recursive) return;
        const key = canonicalKey(a, path);
        if (k.audited.contains(key) or k.queued.contains(key)) return;
        k.queued.put(a, key, {}) catch oom();
        k.queue.append(a, .{
            .path = a.dupe(u8, path) catch oom(),
            .loader_root = loader_root,
            .inherited_rpath = inherited_rpath,
        }) catch oom();
    }

    fn beginFile(k: *Check, a: Allocator, path: []const u8, machine: []const u8) void {
        if (!k.json) return;
        k.files.append(a, .{ .path = path, .machine = machine, .problems = .empty }) catch oom();
    }

    fn problem(k: *Check, a: Allocator, comptime fmt: []const u8, args: anytype) void {
        if (!k.json) say("  problem: " ++ fmt, args);
        k.problems += 1;
        if (!k.json) return;
        const msg = std.fmt.allocPrint(a, fmt, args) catch oom();
        if (k.files.items.len == 0) return;
        k.files.items[k.files.items.len - 1].problems.append(a, msg) catch oom();
    }

    /// The layers, made at the first library that lies in a software directory
    /// or whose run path names one, so a file with neither reads no
    /// configuration and lists no tree.
    fn layersOf(k: *Check, c: Ctx) *CheckLayers {
        if (k.layers) |known| return known;
        const a = c.a;
        var p: ?Place = null;
        if (k.configured) {
            if (k.settings == null) k.settings = loadSettings(c, k.g);
            p = locate(c, k.settings.?);
        }
        const node: ?[]const u8 = if (nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR"))) |raw| nonEmpty(std.mem.trimEnd(u8, raw, "/")) else null;
        const layer: providers.Layer = if (p) |pl| (if (pl.project) .project else .user) else .user;
        const made = a.create(CheckLayers) catch oom();
        made.* = .{
            .lookup = .{ .st = providerStackFor(c, p, &.{}, null), .node_target = node },
            .prefix = if (p) |pl| storage.canonical(a, pl.prefix, c.cwd) catch oom() else null,
            .layer = layer,
            .eessi_version = nonEmpty(c.env.get("EESSI_VERSION")) orelse providers.default_eessi_version,
        };
        k.layers = made;
        return made;
    }

    /// The findings for the library `lib` that the loader takes from `dir`.
    fn loaded(k: *Check, c: Ctx, shown: *bool, quiet: bool, path: []const u8, machine: []const u8, real: []const u8, lib: []const u8, dir: []const u8) void {
        if (providers.namedSoftwareDir(c.a, dir) == null) return;
        const l = k.layersOf(c);
        for (providers.loadedFindings(c.a, &l.lookup, l.subject(real), dir)) |f| k.finding(c, shown, quiet, path, machine, lib, f);
    }

    /// The finding for the library `lib` that no directory of `dirs` holds.
    fn missing(k: *Check, c: Ctx, shown: *bool, quiet: bool, path: []const u8, machine: []const u8, real: []const u8, lib: []const u8, dirs: []const []const u8) void {
        var named = false;
        for (dirs) |d| if (providers.namedSoftwareDir(c.a, d)) |sd| {
            if (std.mem.startsWith(u8, sd.rest, "lib")) named = true;
        };
        if (!named) return;
        const l = k.layersOf(c);
        if (providers.missingFinding(c.a, &l.lookup, l.subject(real), lib, dirs)) |f| k.finding(c, shown, quiet, path, machine, lib, f);
    }

    /// Print and record one finding. An old copy is a warning, and a problem
    /// with `--strict`. The others are notes: a moved or missing module
    /// explains the problem line above it, and a forwarder or a bypass changes
    /// nothing about what loads today, so `--quiet` leaves those two out.
    fn finding(k: *Check, c: Ctx, shown: *bool, quiet: bool, path: []const u8, machine: []const u8, lib: []const u8, f: providers.LibraryFinding) void {
        const a = c.a;
        const text = findingText(a, lib, f);
        const fix = k.fixText(c, f);
        const informs = f.kind == .forwarder or f.kind == .bypass;
        if (f.kind == .old_copy and k.strict) {
            showHeader(shown, path, machine);
            k.problem(a, "{s}", .{text});
        } else if (f.kind == .old_copy) {
            k.warnings += 1;
            if (!k.json) {
                showHeader(shown, path, machine);
                say("  warning: {s}", .{text});
            }
        } else if (!k.json and !(quiet and informs)) {
            showHeader(shown, path, machine);
            say("  note: {s}", .{text});
        }
        if (!k.json and !(quiet and informs)) if (fix) |how| say("  fix: {s}", .{how});
        if (!k.json or k.files.items.len == 0) return;
        k.files.items[k.files.items.len - 1].findings.append(a, .{
            .library = lib,
            .kind = findingLabel(f.kind),
            .module = f.module,
            .root = f.root,
            .layer = @tagName(f.layer),
            .other_root = if (f.other) |o| o.root else null,
            .other_layer = if (f.other) |o| @tagName(o.layer) else null,
            .forwarder = forwarderJson(f.forwarder),
            .fix = fix,
            .text = text,
        }) catch oom();
    }

    /// The one command that repairs `f`, or what to do in its place; null
    /// when nothing does. `rebind` and `adopt` are named with the layer and
    /// the CPU target they need to reach the tree.
    fn fixText(k: *Check, c: Ctx, f: providers.LibraryFinding) ?[]const u8 {
        const a = c.a;
        switch (f.fix) {
            .none => return null,
            .rebuild => return str(a, "build it again with {s} loaded", .{f.module}),
            .rebind, .adopt => {
                const l = k.layersOf(c);
                const target = if (f.other) |o| o.target else "";
                const on_node = if (l.lookup.node_target) |t| std.mem.eql(u8, t, target) else false;
                return str(a, "eb-local{s} {s} {s}{s}", .{
                    if (k.g.project) |dir| str(a, " --project {s}", .{q(a, dir)}) else "",
                    @tagName(f.fix),
                    f.module,
                    if (on_node) "" else str(a, " --target {s}", .{target}),
                });
            },
        }
    }
};

/// The name of a finding in `check --json`.
fn findingLabel(kind: providers.FindingKind) []const u8 {
    return switch (kind) {
        .forwarder => "forwarder",
        .broken_forwarder => "broken-forwarder",
        .old_copy => "old-copy",
        .bypass => "bypass",
        .moved => "moved",
        .gone => "gone",
    };
}

/// The sentence `check` prints for a finding about the needed library `lib`.
fn findingText(a: Allocator, lib: []const u8, f: providers.LibraryFinding) []const u8 {
    switch (f.kind) {
        .forwarder => {
            const fw = f.forwarder.?;
            return str(a, "{s} loads through the forwarder {s} -> {s} ({s})", .{ lib, fw.link, fw.resolved, providers.targetKindLabel(fw.target_kind) });
        },
        .broken_forwarder => {
            const fw = f.forwarder.?;
            return str(a, "{s}: the forwarder {s} leads to {s}, which does not exist", .{ lib, fw.link, fw.resolved });
        },
        .old_copy => {
            const top = f.other.?;
            return str(a, "{s}: this file runs the {s} copy of {s}, {s}, while module load {s} gives the {s} copy, {s}", .{ lib, @tagName(f.layer), f.module, f.root, f.module, @tagName(top.layer), top.root });
        },
        .bypass => {
            const top = f.other.?;
            return str(a, "{s}: this file names the {s} copy of {s}, {s}, and not the forwarder module load {s} gives, {s}; it keeps this copy when the forwarder is switched", .{ lib, @tagName(f.layer), f.module, f.root, f.module, top.root });
        },
        .moved => {
            const now = f.other.?;
            return str(a, "{s}: {s} moved; {s} is gone, and the {s} copy is {s}", .{ lib, f.module, f.root, @tagName(now.layer), now.root });
        },
        .gone => return str(a, "{s}: {s} is gone, and no layer this invocation knows has {s}", .{ lib, f.root, f.module }),
    }
}

/// A needed library found for `check`: its path and the list that gave it.
const NeededHit = struct { path: []const u8, dir: []const u8, why: []const u8 };

/// The name `check` prints for a list of the loader's search.
fn searchLabel(source: elfcheck.Source) []const u8 {
    return switch (source) {
        .rpath, .inherited_rpath => "RPATH",
        .ld_library_path => "LD_LIBRARY_PATH",
        .runpath => "RUNPATH",
        .default => "the loader's directories",
    };
}

/// The first regular file named `name` in `paths`, in the order of the loader.
fn findNeeded(a: Allocator, name: []const u8, paths: elfcheck.SearchPaths) ?NeededHit {
    const hit = elfcheck.resolveNeeded(name, paths, .regular) orelse return null;
    return .{ .path = std.fs.path.join(a, &.{ hit.dir, name }) catch oom(), .dir = hit.dir, .why = searchLabel(hit.source) };
}

fn isFile(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.isReg();
}

fn isDir(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.isDir();
}

fn resolveRootPath(a: Allocator, root: []const u8, path: []const u8) []const u8 {
    if (std.mem.eql(u8, root, "/") or storage.under(path, root)) return path;
    return std.fs.path.join(a, &.{ root, path }) catch oom();
}

/// The directories the loader under `root` searches last: those its
/// ld.so.conf names, one level of `include DIR/*.conf` deep, then its
/// built-in ones. The loader reads a cache built from the same list.
fn loaderDirs(a: Allocator, root: []const u8) []const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    var includes: std.ArrayList([]const u8) = .empty;
    const conf = std.fs.path.join(a, &.{ root, "etc/ld.so.conf" }) catch oom();
    if (readSmall(a, conf)) |text| elfcheck.parseLdSoConf(a, text, &dirs, &includes) catch oom();
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    for (includes.items) |pat| {
        // Only the DIR/*.SUFFIX (or *.SUFFIX under etc/) form; anything else is skipped.
        const slash = std.mem.lastIndexOfScalar(u8, pat, '/');
        const base = if (slash) |s| pat[s + 1 ..] else pat;
        if (!std.mem.startsWith(u8, base, "*") or std.mem.indexOfAny(u8, base[1..], "*?[") != null) continue;
        const dir = if (slash) |s| blk: {
            const raw_dir = if (s == 0) "/" else pat[0..s];
            break :blk if (raw_dir[0] == '/')
                resolveRootPath(a, root, raw_dir)
            else
                std.fs.path.join(a, &.{ root, "etc", raw_dir }) catch oom();
        } else std.fs.path.join(a, &.{ root, "etc" }) catch oom();
        const fd = fsx.openDir(fsx.cwd, dir, true) catch continue;
        defer sys.close(fd);
        var names: std.ArrayList([]const u8) = .empty;
        var it = fsx.DirIter.initBorrowed(fd, &dent_buf);
        while (it.next() catch null) |e| if (std.mem.endsWith(u8, e.name, base[1..]))
            names.append(a, a.dupe(u8, e.name) catch oom()) catch oom();
        std.mem.sort([]const u8, names.items, {}, lessThanStr);
        var none: std.ArrayList([]const u8) = .empty;
        for (names.items) |n| {
            const p = std.fs.path.join(a, &.{ dir, n }) catch oom();
            if (readSmall(a, p)) |text| elfcheck.parseLdSoConf(a, text, &dirs, &none) catch oom();
        }
    }
    for (dirs.items) |*d| d.* = resolveRootPath(a, root, d.*);
    for ([_][]const u8{ "lib64", "usr/lib64", "lib", "usr/lib" }) |sub|
        dirs.append(a, std.fs.path.join(a, &.{ root, sub }) catch oom()) catch oom();
    return dirs.items;
}

fn lessThanStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn readSmall(a: Allocator, path: []const u8) ?[]const u8 {
    const f = fsx.openRegular(fsx.cwd, path, true) catch return null;
    defer sys.close(f.fd);
    return fsx.readAll(a, f.fd, 64 * 1024) catch null;
}

fn checkStatus(c: Ctx, k: *Check, unreadable: bool, elfs: usize) u8 {
    if (k.json) {
        const a = c.a;
        var outs: std.ArrayList(CheckFileOut) = .empty;
        for (k.files.items) |f| {
            outs.append(a, .{ .path = f.path, .machine = f.machine, .problems = f.problems.items, .findings = f.findings.items }) catch oom();
        }
        if (k.static_check) {
            var static_outs: std.ArrayList(StaticFileOut) = .empty;
            for (k.files.items) |f| {
                static_outs.append(a, .{
                    .path = f.path,
                    .machine = f.machine,
                    .static = f.static_ok,
                    .warnings = f.warnings.items,
                    .problems = f.problems.items,
                }) catch oom();
            }
            jsonout.emit(a, StaticCheckReport{
                .problem_count = k.problems,
                .unreadable = unreadable,
                .elf_count = elfs,
                .files = static_outs.items,
            });
        } else {
            const report: CheckReport = .{
                .problem_count = k.problems,
                .unreadable = unreadable,
                .elf_count = elfs,
                .files = outs.items,
                .warning_count = k.warnings,
            };
            jsonout.emit(a, report);
        }
    } else if (k.problems > 0 and k.warnings > 0) {
        say("eb-local check: {d} problem(s), {d} warning(s)", .{ k.problems, k.warnings });
    } else if (k.problems > 0) {
        say("eb-local check: {d} problem(s)", .{k.problems});
    } else if (unreadable) {
        return 2;
    } else if (k.warnings > 0) {
        say("eb-local check: no problems, {d} warning(s)", .{k.warnings});
    } else say("eb-local check: no problems", .{});
    if (k.problems > 0) return 1;
    if (unreadable) return 2;
    return 0;
}

var suppress_check_stdout: bool = false;

/// Print the header for `path` once, so a quiet audit still names the file
/// a problem belongs to.
fn showHeader(shown: *bool, path: []const u8, machine: []const u8) void {
    if (suppress_check_stdout or shown.*) return;
    say("{s}: {s}", .{ path, machine });
    shown.* = true;
}

/// The report `check` prints for one ELF file already parsed. `quiet`
/// skips the lines that are not problems; the problem lines are the same
/// either way.
fn reportElf(
    c: Ctx,
    k: *Check,
    path: []const u8,
    elf: elfcheck.Elf,
    notes: ?elfcheck.StaticNotes,
    quiet: bool,
    inherited_loader_root: ?[]const u8,
    inherited_rpath: []const []const u8,
) void {
    const a = c.a;
    const raw_target = nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR"));
    const target = if (raw_target) |rt| blk: {
        const trimmed = std.mem.trimEnd(u8, rt, "/");
        break :blk if (trimmed.len > 0) trimmed else rt;
    } else null;
    const raw_eprefix = nonEmpty(c.env.get("EESSI_EPREFIX"));
    const eprefix = if (raw_eprefix) |ep| blk: {
        const trimmed = std.mem.trimEnd(u8, ep, "/");
        break :blk if (trimmed.len > 0) trimmed else ep;
    } else null;
    const machine = elfcheck.machineName(elf.machine);
    if (k.json) k.beginFile(a, path, machine);
    var shown = false;
    if (!quiet) showHeader(&shown, path, machine);
    if (elf.machine != elfcheck.hostMachine()) {
        showHeader(&shown, path, machine);
        k.problem(a, "built for {s}; this node is {s}", .{ machine, elfcheck.machineName(elfcheck.hostMachine()) });
    }
    if (k.static_check) {
        reportStatic(c, k, elf, notes, quiet, machine, path, &shown);
        return;
    }
    var buf: [sys.path_max]u8 = undefined;
    const real = fsx.realpath(fsx.cwd, path, &buf) catch path;
    const origin = a.dupe(u8, std.fs.path.dirname(real) orelse "/") catch oom();
    if (elf.interp) |interp| {
        if (!quiet) say("  loader   {s}", .{interp});
        if (eprefix) |ep| if (!storage.under(interp, ep)) {
            showHeader(&shown, path, machine);
            k.problem(a, "the loader is the host's, not the compatibility layer's under {s}", .{ep});
        };
    }
    if (elf.rpath) |r| if (!quiet) say("  RPATH    {s}", .{r});
    if (elf.runpath) |r| {
        if (!quiet) say("  RUNPATH  {s}", .{r});
        showHeader(&shown, path, machine);
        k.problem(a, "RUNPATH, which LD_LIBRARY_PATH overrides and the libraries' own dependencies ignore; link with --disable-new-dtags for RPATH", .{});
    }
    if (elf.interp == null and elf.needed.len == 0) {
        if (!quiet) say("  static: no loader and no libraries", .{});
        return;
    }

    // The loader reads DT_RPATH only when the object has no DT_RUNPATH, then
    // LD_LIBRARY_PATH, then DT_RUNPATH.
    const tokens = elfcheck.tokensFor(elf.bits, elf.machine);
    const own_runpath = elfcheck.runPathDirs(a, elf.runpath, origin, tokens) catch oom();
    const own_rpath = if (own_runpath == null) elfcheck.runPathDirs(a, elf.rpath, origin, tokens) catch oom() else null;
    const env_dirs = (elfcheck.runPathDirs(a, c.env.get("LD_LIBRARY_PATH"), origin, tokens) catch oom()) orelse &.{};

    var seen_targets: std.ArrayList([]const u8) = .empty;
    for ([_][]const []const u8{ own_rpath orelse &.{}, env_dirs, own_runpath orelse &.{} }) |list| for (list) |d| {
        const t = elfcheck.targetOf(d) orelse continue;
        const want = target orelse continue;
        if (std.mem.eql(u8, t, want)) continue;
        for (seen_targets.items) |s0| {
            if (std.mem.eql(u8, s0, t)) break;
        } else {
            seen_targets.append(a, t) catch oom();
            showHeader(&shown, path, machine);
            k.problem(a, "run paths into the {s} software tree; this shell is {s}: build it again on this node type", .{ t, want });
        }
    };

    // DT_RPATH of the objects that loaded this one is searched after its own
    // DT_RPATH and before LD_LIBRARY_PATH, and only when this object has no
    // DT_RUNPATH. What this object passes down is its own DT_RPATH, when the
    // loader reads it, then what it inherited.
    var child_rpath_list: std.ArrayList([]const u8) = .empty;
    if (own_rpath) |list| child_rpath_list.appendSlice(a, list) catch oom();
    child_rpath_list.appendSlice(a, inherited_rpath) catch oom();

    // The loader's own directories: <root>/lib64 and the rest, where
    // <root> is the compatibility layer for its loader, / for the host's.
    // Shared objects inherit the loading executable's loader root when they
    // have no PT_INTERP of their own.
    const effective_loader_root: ?[]const u8 = if (elf.interp) |i|
        elfcheck.loaderRoot(i)
    else if (inherited_loader_root) |lr|
        lr
    else
        eprefix;
    const root = effective_loader_root orelse "/";
    const clean_paths: elfcheck.SearchPaths = .{
        .rpath = own_rpath,
        .runpath = own_runpath,
        .inherited_rpath = if (own_runpath == null) inherited_rpath else &.{},
        .defaults = loaderDirs(a, root),
    };
    var env_paths = clean_paths;
    env_paths.ld_library_path = env_dirs;
    // The run path in the order of the loader, for a library it does not find.
    var run_dirs: std.ArrayList([]const u8) = .empty;
    if (own_rpath) |list| run_dirs.appendSlice(a, list) catch oom();
    run_dirs.appendSlice(a, clean_paths.inherited_rpath) catch oom();
    if (own_runpath) |list| run_dirs.appendSlice(a, list) catch oom();

    for (elf.needed) |n| {
        if (std.mem.indexOfScalar(u8, n, '/') != null) {
            const needed_path = elfcheck.expandOrigin(a, n, origin) catch oom();
            if (!quiet) {
                if (std.mem.eql(u8, needed_path, n))
                    say("  needs    {s}", .{n})
                else
                    say("  needs    {s} => {s}", .{ n, needed_path });
            }
            if (!isFile(needed_path)) {
                showHeader(&shown, path, machine);
                k.problem(a, "NEEDED library {s} cannot be resolved for {s}", .{ n, path });
            } else k.enqueue(a, needed_path, effective_loader_root, child_rpath_list.items);
            continue;
        }
        // The job may run without this shell's LD_LIBRARY_PATH, so the
        // pick without it is the one that counts.
        const clean = findNeeded(a, n, clean_paths);
        const with = findNeeded(a, n, env_paths);
        const h = clean orelse {
            showHeader(&shown, path, machine);
            if (with) |w| {
                if (!quiet) say("  needs    {s} => {s}   [LD_LIBRARY_PATH]", .{ n, w.path });
                k.problem(a, "{s} is found only through LD_LIBRARY_PATH", .{n});
            } else {
                if (!quiet) say("  needs    {s} => not found", .{n});
                k.problem(a, "NEEDED library {s} cannot be resolved for {s}", .{ n, path });
            }
            k.missing(c, &shown, quiet, path, machine, real, n, run_dirs.items);
            continue;
        };
        if (!quiet) say("  needs    {s} => {s}   [{s}]", .{ n, h.path, h.why });
        if (!quiet) if (with) |w| if (!std.mem.eql(u8, w.path, h.path))
            say("           LD_LIBRARY_PATH in this shell picks {s} instead", .{w.path});
        if (eprefix != null and elfcheck.isHostPath(h.path)) {
            showHeader(&shown, path, machine);
            k.problem(a, "{s} comes from the host, not from EESSI", .{n});
        }
        k.loaded(c, &shown, quiet, path, machine, real, n, h.dir);
        k.enqueue(a, h.path, effective_loader_root, child_rpath_list.items);
    }
}

fn staticWarning(k: *Check, a: Allocator, quiet: bool, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrint(a, fmt, args) catch oom();
    if (k.json) {
        if (k.files.items.len > 0) k.files.items[k.files.items.len - 1].warnings.append(a, msg) catch oom();
        return;
    }
    if (!quiet and !suppress_check_stdout) say("  warning: {s}", .{msg});
}

/// `check --static`. A static position-independent executable may keep the
/// dynamic tags a relocation needs. A loader, a needed library or a run path
/// is a problem. Symbol and `/cvmfs` notes are warnings.
fn reportStatic(
    c: Ctx,
    k: *Check,
    elf: elfcheck.Elf,
    notes: ?elfcheck.StaticNotes,
    quiet: bool,
    machine: []const u8,
    path: []const u8,
    shown: *bool,
) void {
    const a = c.a;
    var passed = true;
    if (elf.interp) |interp| {
        if (!quiet) say("  loader   {s}", .{interp});
        showHeader(shown, path, machine);
        k.problem(a, "PT_INTERP {s}", .{interp});
        passed = false;
    }
    for (elf.needed) |n| {
        showHeader(shown, path, machine);
        k.problem(a, "DT_NEEDED {s}", .{n});
        passed = false;
    }
    if (elf.rpath) |r| {
        if (!quiet) say("  RPATH    {s}", .{r});
        showHeader(shown, path, machine);
        k.problem(a, "DT_RPATH {s}", .{r});
        passed = false;
    }
    if (elf.runpath) |r| {
        if (!quiet) say("  RUNPATH  {s}", .{r});
        showHeader(shown, path, machine);
        k.problem(a, "DT_RUNPATH {s}", .{r});
        passed = false;
    }
    if (k.json and k.files.items.len > 0) k.files.items[k.files.items.len - 1].static_ok = passed;
    if (!quiet and passed) say("  static: no loader, no libraries and no run path", .{});
    if (notes) |n| {
        if (n.cvmfs_count > 0) {
            const sample = if (n.cvmfs_first.len > 0) n.cvmfs_first[0] else "/cvmfs";
            staticWarning(k, a, quiet, "the file contains {d} /cvmfs strings, including {s}", .{ n.cvmfs_count, sample });
        }
        if (n.symtab) {
            for (n.symbols) |sym| staticWarning(k, a, quiet, "the symbol {s} is present; it can fail outside the CernVM-FS mount", .{sym});
        } else {
            staticWarning(k, a, quiet, "the symbol check was not possible", .{});
            for (n.markers) |mark| staticWarning(k, a, quiet, "the file contains the baked path marker {s}", .{mark});
        }
    } else staticWarning(k, a, quiet, "the symbol check was not possible", .{});
}

/// Open `path` and report it. A tree audit (`skip_non_elf`) skips a file
/// that is not ELF32 or ELF64 in either byte order; naming the file does not.
/// True when an ELF file was audited.
fn auditFile(
    c: Ctx,
    k: *Check,
    path: []const u8,
    quiet: bool,
    skip_non_elf: bool,
    unreadable: *bool,
    inherited_loader_root: ?[]const u8,
    inherited_rpath: []const []const u8,
) bool {
    const opened = fsx.openRegular(fsx.cwd, path, !skip_non_elf) catch |e| {
        warn("cannot open {s} ({s})", .{ path, storage.describeError(e) });
        unreadable.* = true;
        return false;
    };
    defer sys.close(opened.fd);
    const elf = elfcheck.parse(c.a, opened.fd) catch |e| {
        if (skip_non_elf and (e == error.NotElf or e == error.Unsupported)) return false;
        switch (e) {
            error.NotElf => warn("{s} is not an ELF file", .{path}),
            error.Unsupported => warn("{s} is not a supported ELF file", .{path}),
            else => warn("cannot read {s} as ELF ({s})", .{ path, @errorName(e) }),
        }
        unreadable.* = true;
        return false;
    };
    k.markAudited(c.a, path);
    if (k.static_check) {
        const notes = elfcheck.staticNotes(c.a, opened.fd) catch |e| {
            warn("cannot read {s} as ELF ({s})", .{ path, @errorName(e) });
            unreadable.* = true;
            reportElf(c, k, path, elf, null, quiet or k.json, inherited_loader_root, inherited_rpath);
            return true;
        };
        reportElf(c, k, path, elf, notes, quiet or k.json, inherited_loader_root, inherited_rpath);
        return true;
    }
    reportElf(c, k, path, elf, null, quiet or k.json, inherited_loader_root, inherited_rpath);
    return true;
}

fn drainCheckQueue(c: Ctx, k: *Check, quiet: bool, unreadable: *bool, elfs: *usize) void {
    var idx: usize = 0;
    while (idx < k.queue.items.len) : (idx += 1) {
        const item = k.queue.items[idx];
        if (k.isAudited(c.a, item.path)) continue;
        if (auditFile(c, k, item.path, quiet, false, unreadable, item.loader_root, item.inherited_rpath)) elfs.* += 1;
    }
}

fn cmdCheck(c: Ctx, g: Global, files: []const []const u8, quiet: bool, recursive: bool, static_check: bool, strict: bool) u8 {
    const json = g.json_out;
    if (files.len == 0) die("check needs one or more programs or libraries", .{});
    suppress_check_stdout = json;
    defer suppress_check_stdout = false;
    var k: Check = .{ .json = json, .recursive = recursive, .static_check = static_check, .strict = strict, .g = g };
    var unreadable = false;
    var elfs: usize = 0;
    for (files) |f| {
        if (k.isAudited(c.a, f)) continue;
        if (auditFile(c, &k, f, quiet, false, &unreadable, null, &.{})) elfs += 1;
    }
    drainCheckQueue(c, &k, quiet, &unreadable, &elfs);
    return checkStatus(c, &k, unreadable, elfs);
}

/// How deep a tree audit walks. A module or dev tree is far shallower.
const check_walk_max = 64;

/// Every regular file under `root`, not through a symbolic link. A file
/// that is not ELF is skipped. `elfs` counts the files that were audited.
fn walkElfs(c: Ctx, root: []const u8, quiet: bool, k: *Check, unreadable: *bool, elfs: *usize, depth: usize) void {
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    walkElfsOn(c, root, quiet, k, unreadable, elfs, depth, &dent_buf);
}

fn walkElfsOn(c: Ctx, root: []const u8, quiet: bool, k: *Check, unreadable: *bool, elfs: *usize, depth: usize, dent_buf: []align(8) u8) void {
    if (depth > check_walk_max) {
        warn("{s} is too deep to check", .{root});
        unreadable.* = true;
        return;
    }
    const fd = fsx.openDir(fsx.cwd, root, false) catch |e| {
        warn("cannot open {s} ({s})", .{ root, storage.describeError(e) });
        unreadable.* = true;
        return;
    };
    defer sys.close(fd);
    var names: std.ArrayList([]const u8) = .empty;
    {
        var it = fsx.DirIter.initBorrowed(fd, dent_buf);
        while (true) {
            const entry = it.next() catch |e| {
                warn("cannot read {s} ({s})", .{ root, storage.describeError(e) });
                unreadable.* = true;
                break;
            } orelse break;
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            names.append(c.a, c.a.dupe(u8, entry.name) catch oom()) catch oom();
        }
    }
    std.mem.sort([]const u8, names.items, {}, lessThanStr);
    for (names.items) |name| {
        const st = fsx.statAt(fd, name, false) catch |e| {
            const path = std.fs.path.join(c.a, &.{ root, name }) catch oom();
            warn("cannot stat {s} ({s})", .{ path, storage.describeError(e) });
            unreadable.* = true;
            continue;
        };
        if (st.isLink()) continue;
        const path = std.fs.path.join(c.a, &.{ root, name }) catch oom();
        if (st.isDir()) {
            walkElfsOn(c, path, quiet, k, unreadable, elfs, depth + 1, dent_buf);
        } else if (st.isReg()) {
            if (auditFile(c, k, path, quiet, true, unreadable, null, &.{})) elfs.* += 1;
        }
    }
}

/// The dev tree `dev` names: `EB_LOCAL_DEV_PREFIX` when the shell set it,
/// otherwise `<prefix>/dev/$EESSI_VERSION/$EESSI_SOFTWARE_SUBDIR`, with
/// `$EESSI_ACCELERATOR_TARGET` appended when that is set.
fn devTree(c: Ctx, s: config.Settings) []const u8 {
    if (nonEmpty(c.env.get("EB_LOCAL_DEV_PREFIX"))) |raw|
        return storage.canonical(c.a, raw, c.cwd) catch oom();
    const eessi_version = nonEmpty(c.env.get("EESSI_VERSION")) orelse
        die("check --dev needs EB_LOCAL_DEV_PREFIX, or EESSI_VERSION and EESSI_SOFTWARE_SUBDIR", .{});
    const sub = nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR")) orelse
        die("check --dev needs EB_LOCAL_DEV_PREFIX, or EESSI_VERSION and EESSI_SOFTWARE_SUBDIR", .{});
    const dev_root = storage.canonical(c.a, std.fs.path.join(c.a, &.{ place(c, s).prefix, "dev" }) catch oom(), c.cwd) catch oom();
    const base = std.fs.path.join(c.a, &.{ dev_root, eessi_version, sub }) catch oom();
    const raw = if (nonEmpty(c.env.get("EESSI_ACCELERATOR_TARGET"))) |accel|
        std.fs.path.join(c.a, &.{ base, accel }) catch oom()
    else
        base;
    const resolved = storage.canonical(c.a, raw, c.cwd) catch oom();
    if (!storage.under(resolved, dev_root) or std.mem.eql(u8, resolved, dev_root))
        die("check --dev: {s} leaves {s}", .{ resolved, dev_root });
    return resolved;
}

const CheckMode = enum { module, dev, prefix };

/// Audit every ELF file in the installations `--module` names, in the dev
/// tree, or under `--prefix`. `s` is set for a module or the dev tree.
fn cmdCheckTree(c: Ctx, g: Global, s: ?config.Settings, mode: CheckMode, modules: []const []const u8, prefix_dir: []const u8, quiet: bool, recursive: bool, static_check: bool, strict: bool) u8 {
    const a = c.a;
    const json = g.json_out;
    var roots: std.ArrayList([]const u8) = .empty;
    switch (mode) {
        .prefix => {
            const dir = storage.canonical(a, prefix_dir, c.cwd) catch oom();
            if (!isDir(dir)) die("check --prefix needs a directory; {s} is not one", .{dir});
            roots.append(a, dir) catch oom();
        },
        .dev => {
            const dir = devTree(c, s.?);
            if (!isDir(dir)) die("check --dev: {s} is not a directory", .{dir});
            roots.append(a, dir) catch oom();
        },
        .module => {
            if (modules.len == 0) die("check --module needs NAME/VERSION, as module avail shows it", .{});
            const p = place(c, s.?);
            const versions = std.fs.path.join(a, &.{ p.prefix, "versions" }) catch oom();
            if (fsx.statAt(fsx.cwd, versions, false)) |st| {
                if (st.isLink() or !literalPath(c, versions)) die("{s} is reached through a symbolic link; check leaves it alone.", .{versions});
            } else |_| die("nothing is installed in {s}", .{p.prefix});
            var found: Found = .{};
            for (modules) |m| {
                if (!config.validModule(m)) die("'{s}' is not a module name", .{m});
                var parts = std.mem.splitScalar(u8, m, '/');
                const name = parts.next().?;
                const ver = parts.next() orelse die("check --module needs NAME/VERSION; '{s}' has no version", .{m});
                if (parts.next() != null) die("check --module needs NAME/VERSION; '{s}' has more parts", .{m});
                const before = found.installs.items.len;
                findInstalls(c, versions, name, ver, null, &found, 0);
                if (found.installs.items.len == before) die("{s} is not installed in {s}", .{ m, p.prefix });
            }
            for (found.installs.items) |dir| {
                for (roots.items) |seen| {
                    if (std.mem.eql(u8, seen, dir)) break;
                } else roots.append(a, dir) catch oom();
            }
        },
    }
    suppress_check_stdout = json;
    defer suppress_check_stdout = false;
    var k: Check = .{ .json = json, .recursive = recursive, .static_check = static_check, .strict = strict, .g = g, .settings = s, .configured = mode != .prefix };
    var unreadable = false;
    var elfs: usize = 0;
    for (roots.items) |root| walkElfs(c, root, quiet, &k, &unreadable, &elfs, 0);
    drainCheckQueue(c, &k, quiet, &unreadable, &elfs);
    if (elfs == 0 and !quiet and !unreadable and !json) say("eb-local check: no ELF files", .{});
    return checkStatus(c, &k, unreadable, elfs);
}

const ConfigSetting = struct { key: []const u8, value: []const u8, from: []const u8 };
const ConfigSecretJson = struct { name: []const u8, source: []const u8, from: []const u8, status: []const u8, detail: ?[]const u8 = null };
const ConfigReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "config",
    profile: []const u8,
    check: bool,
    settings: []const ConfigSetting,
    secrets: []const ConfigSecretJson,
    check_failed: bool,
};

fn cmdConfig(c: Ctx, s: config.Settings, check: bool, json: bool) u8 {
    const a = c.a;
    const p = locate(c, s);
    var settings: std.ArrayList(ConfigSetting) = .empty;
    var secrets_json: std.ArrayList(ConfigSecretJson) = .empty;
    const row = struct {
        fn f(st: *std.ArrayList(ConfigSetting), al: Allocator, json_out: bool, key: []const u8, value: []const u8, from: []const u8) void {
            if (json_out) {
                st.append(al, .{ .key = key, .value = value, .from = from }) catch oom();
            } else {
                say("{s: <28} {s}   [{s}]", .{ key, value, from });
            }
        }
    }.f;
    const profile = s.profile orelse "(none)";
    if (json) settings.append(a, .{ .key = "profile", .value = profile, .from = "option" }) catch oom() else say("{s: <28} {s}", .{ "profile", profile });
    if (p.project) row(&settings, a, json, "project", p.prefix, s.project.from) else row(&settings, a, json, "prefix", p.prefix, s.prefix.from);
    row(&settings, a, json, "stack.module", s.stack_module.value, s.stack_module.from);
    row(&settings, a, json, "stack.extend", s.extend_module.value, s.extend_module.from);
    row(&settings, a, json, "dev.buildenv", s.dev_buildenv.value, s.dev_buildenv.from);
    for (config.families, s.buildenv_for) |f, b|
        row(&settings, a, json, str(a, "dev.buildenv_for.{s}", .{f.name}), if (b.value.len == 0) "(none: RPATH wrappers)" else b.value, b.from);
    const mods = std.mem.join(a, " ", s.dev_modules.value) catch oom();
    row(&settings, a, json, "dev.modules", if (mods.len == 0) "(none)" else mods, s.dev_modules.from);
    row(&settings, a, json, "dev.static", @tagName(s.dev_static.value), s.dev_static.from);
    row(&settings, a, json, "dev.zig", if (s.dev_zig.value.len == 0) "(zig on PATH)" else s.dev_zig.value, s.dev_zig.from);
    row(&settings, a, json, "build.allocation_hint", if (s.allocation_hint.value.len == 0) "(none)" else s.allocation_hint.value, s.allocation_hint.from);
    const tcs = std.mem.join(a, " ", s.site_toolchains.value) catch oom();
    row(&settings, a, json, "build.site_toolchains", if (tcs.len == 0) "(none)" else tcs, s.site_toolchains.from);
    const types = nodeTypes(s);
    if (types.len == 0) row(&settings, a, json, "build.node_types", "(none)", s.node_types.from);
    for (types) |t| row(&settings, a, json, str(a, "build.node_types.{s}", .{t.name}), t.sbatch, t.from);
    if (s.build_secrets.value) |names| {
        row(&settings, a, json, "build.secrets", if (names.len == 0) "(none)" else std.mem.join(a, " ", names) catch oom(), s.build_secrets.from);
    } else row(&settings, a, json, "build.secrets", "(every secret)", s.build_secrets.from);
    row(&settings, a, json, "build.clear_foreign_prefixes", if (s.clear_foreign_prefixes.value) "true" else "false", s.clear_foreign_prefixes.from);
    const approved = std.mem.join(a, " ", s.approved_prefixes.value) catch oom();
    row(&settings, a, json, "doctor.approved_prefixes", if (approved.len == 0) "(none)" else approved, s.approved_prefixes.from);
    row(&settings, a, json, "doctor.cvmfs_parallel", str(a, "{d}", .{s.cvmfs_parallel.value}), s.cvmfs_parallel.from);
    const transports = std.mem.join(a, " ", s.mpi_transports.value) catch oom();
    row(&settings, a, json, "doctor.mpi_transports", if (transports.len == 0) "(none)" else transports, s.mpi_transports.from);
    row(&settings, a, json, "clean.trash", @tagName(s.trash.value), s.trash.from);
    row(&settings, a, json, "env.shadows", @tagName(s.env_shadows.value), s.env_shadows.from);
    const forwarded = std.mem.join(a, " ", s.forwarders_names.value) catch oom();
    row(&settings, a, json, "forwarders.names", if (forwarded.len == 0) "(none)" else forwarded, s.forwarders_names.from);
    row(&settings, a, json, "forwarders.missing", @tagName(s.forwarders_missing.value), s.forwarders_missing.from);
    row(&settings, a, json, "forwarders.hook", @tagName(s.forwarders_hook.value), s.forwarders_hook.from);
    row(&settings, a, json, "clean.logs_older_than_days", str(a, "{d}", .{s.logs_older_than_days.value}), s.logs_older_than_days.from);
    row(&settings, a, json, "tools.eb_staged_rebuild", if (s.tools_eb_staged_rebuild.value.len == 0) "(eb-staged-rebuild on PATH)" else s.tools_eb_staged_rebuild.value, s.tools_eb_staged_rebuild.from);
    row(&settings, a, json, "nimvault.program", if (s.nimvault_program.value.len == 0) "(nimvault on PATH)" else s.nimvault_program.value, s.nimvault_program.from);
    row(&settings, a, json, "nimvault.vault", if (s.nimvault_vault.value.len == 0) "(nimvault finds it)" else s.nimvault_vault.value, s.nimvault_vault.from);
    row(&settings, a, json, "storage.mode", @tagName(s.storage_mode.value), s.storage_mode.from);
    row(&settings, a, json, "storage.node_local_root", if (s.node_local_root.value.len == 0) "(not set)" else s.node_local_root.value, s.node_local_root.from);
    row(&settings, a, json, "storage.node_local_mount", s.node_local_mount.value, s.node_local_mount.from);
    row(&settings, a, json, "storage.node_local_fstype", s.node_local_fstype.value, s.node_local_fstype.from);
    const scratch = std.mem.join(a, " ", s.shared_scratch.value) catch oom();
    row(&settings, a, json, "storage.shared_scratch", if (scratch.len == 0) "(none)" else scratch, s.shared_scratch.from);
    row(&settings, a, json, "closure.format", config.closureFormatName(s.closure_format.value), s.closure_format.from);
    row(&settings, a, json, "closure.import_mode", @tagName(s.closure_import_mode.value), s.closure_import_mode.from);
    row(&settings, a, json, "closure.include_sources", if (s.closure_include_sources.value) "true" else "false", s.closure_include_sources.from);
    row(&settings, a, json, "closure.include_logs", if (s.closure_include_logs.value) "true" else "false", s.closure_include_logs.from);
    const rpkgs = std.mem.join(a, " ", s.closure_restricted_packages.value) catch oom();
    row(&settings, a, json, "closure.restricted_packages", if (rpkgs.len == 0) "(none)" else rpkgs, s.closure_restricted_packages.from);
    const rsrcs = std.mem.join(a, " ", s.closure_restricted_sources.value) catch oom();
    row(&settings, a, json, "closure.restricted_sources", if (rsrcs.len == 0) "(none)" else rsrcs, s.closure_restricted_sources.from);
    row(&settings, a, json, "closure.allowed_signers", if (s.closure_allowed_signers.value.len == 0) "(none)" else s.closure_allowed_signers.value, s.closure_allowed_signers.from);
    row(&settings, a, json, "closure.ledger_pubkeys", if (s.closure_ledger_pubkeys.value.len == 0) "(none)" else s.closure_ledger_pubkeys.value, s.closure_ledger_pubkeys.from);
    if (s.eessi.items.len == 0) {
        if (!json) say("{s: <28} (none)", .{"eessi"});
    } else for (s.eessi.items) |v| row(&settings, a, json, str(a, "eessi.{s}", .{v.name}), q(a, v.value), v.from);
    var failed = false;
    if (s.secrets.items.len == 0) {
        if (!json) say("{s: <28} (none)", .{"secrets"});
    } else if (!json) say("secrets (values are never shown)", .{});
    for (s.secrets.items) |sec| {
        if (!check) {
            if (json)
                secrets_json.append(a, .{ .name = sec.name, .source = sec.source, .from = sec.from, .status = "listed" }) catch oom()
            else
                say("  {s: <26} {s}   [{s}]", .{ sec.name, sec.source, sec.from });
            continue;
        }
        var f: secrets.Failure = .{};
        if (secrets.resolve(a, &.{sec}, c.env, c.envp, nimvaultOf(s), &f)) |_| {
            if (json)
                secrets_json.append(a, .{ .name = sec.name, .source = sec.source, .from = sec.from, .status = "ok" }) catch oom()
            else
                say("  {s: <26} {s}   ok", .{ sec.name, sec.source });
        } else |e| switch (e) {
            error.Unavailable => {
                if (json)
                    secrets_json.append(a, .{ .name = sec.name, .source = sec.source, .from = sec.from, .status = "failed", .detail = f.message }) catch oom()
                else
                    say("  {s: <26} {s}   FAILED: {s}", .{ sec.name, sec.source, f.message });
                failed = true;
            },
            error.OutOfMemory => oom(),
        }
    }
    // Every other command stops on a project directory it cannot use; config
    // shows the settings first, so the profile that names it can be read.
    if (s.project.value) |dir| {
        if (!projectUsable(c, dir) and check) failed = true;
    }
    if (json) {
        jsonout.emit(a, ConfigReport{
            .profile = profile,
            .check = check,
            .settings = settings.items,
            .secrets = secrets_json.items,
            .check_failed = failed,
        });
    }
    return if (failed) 1 else 0;
}

fn nimvaultOf(s: config.Settings) secrets.Nimvault {
    return .{ .program = s.nimvault_program.value, .vault = s.nimvault_vault.value };
}

/// The settings in force as EB_LOCAL_* lines, empty ones included, so the
/// same configuration can travel in the environment of a job, a container or
/// CI. Storage and build.site_toolchains have no variable: only the site file
/// sets them. A profile sets nothing else, so the lines hold all of the
/// profile in force and select none: in a job that still has the files, the
/// default profile would otherwise apply beneath them, and where the profile
/// is not defined, naming it would stop eb-local.
fn cmdConfigEnv(c: Ctx, s: config.Settings) u8 {
    const a = c.a;
    var out: std.ArrayList(u8) = .empty;
    const line = struct {
        fn f(al: Allocator, o: *std.ArrayList(u8), name: []const u8, v: []const u8) void {
            o.appendSlice(al, str(al, "export {s}={s}\n", .{ name, q(al, v) })) catch oom();
        }
    }.f;
    out.appendSlice(a, "# eb-local configuration; storage and build.site_toolchains come only from the site file\n") catch oom();
    out.appendSlice(a, "# every setting of the profile in force is below, so no profile is selected beneath them\n") catch oom();
    line(a, &out, "EB_LOCAL_PROFILE", "");
    // The same absolute path `eb-local env` would use. A relative prefix, a
    // ~/ prefix and a symbolic link must not be re-resolved from another
    // directory, or followed onto a different tree, when the lines are sourced.
    const p = place(c, s);
    if (p.project) line(a, &out, "EB_LOCAL_PROJECT", p.prefix) else line(a, &out, "EB_LOCAL_PREFIX", p.prefix);
    line(a, &out, "EB_LOCAL_STACK_MODULE", s.stack_module.value);
    line(a, &out, "EB_LOCAL_STACK_EXTEND", s.extend_module.value);
    // Left at its default, dev.buildenv lets dev choose by compiler family;
    // exporting the default would turn that choice off.
    if (!std.mem.eql(u8, s.dev_buildenv.from, "default")) line(a, &out, "EB_LOCAL_DEV_BUILDENV", s.dev_buildenv.value);
    for (config.families, s.buildenv_for) |f, b| if (!std.mem.eql(u8, b.from, "default"))
        line(a, &out, f.env, if (b.value.len == 0) config.no_buildenv else b.value);
    line(a, &out, "EB_LOCAL_DEV_MODULES", std.mem.join(a, " ", s.dev_modules.value) catch oom());
    line(a, &out, "EB_LOCAL_DEV_STATIC", @tagName(s.dev_static.value));
    if (s.dev_zig.value.len > 0) line(a, &out, "EB_LOCAL_DEV_ZIG", s.dev_zig.value);
    line(a, &out, "EB_LOCAL_BUILD_ALLOCATION_HINT", s.allocation_hint.value);
    line(a, &out, "EB_LOCAL_CLEAN_TRASH", @tagName(s.trash.value));
    line(a, &out, "EB_LOCAL_ENV_SHADOWS", @tagName(s.env_shadows.value));
    line(a, &out, "EB_LOCAL_FORWARDERS_NAMES", std.mem.join(a, " ", s.forwarders_names.value) catch oom());
    line(a, &out, "EB_LOCAL_FORWARDERS_MISSING", @tagName(s.forwarders_missing.value));
    line(a, &out, "EB_LOCAL_FORWARDERS_HOOK", @tagName(s.forwarders_hook.value));
    line(a, &out, "EB_LOCAL_CLEAN_LOGS_OLDER_THAN_DAYS", str(a, "{d}", .{s.logs_older_than_days.value}));
    line(a, &out, "EB_LOCAL_TOOLS_EB_STAGED_REBUILD", s.tools_eb_staged_rebuild.value);
    line(a, &out, "EB_LOCAL_NIMVAULT_PROGRAM", s.nimvault_program.value);
    line(a, &out, "EB_LOCAL_NIMVAULT_VAULT", s.nimvault_vault.value);
    for (s.secrets.items) |sec| line(a, &out, str(a, "{s}{s}", .{ config.secret_env_prefix, sec.name }), sec.source);
    if (s.build_secrets.value) |names| line(a, &out, "EB_LOCAL_BUILD_SECRETS", std.mem.join(a, " ", names) catch oom());
    line(a, &out, "EB_LOCAL_BUILD_CLEAR_FOREIGN_PREFIXES", if (s.clear_foreign_prefixes.value) "true" else "false");
    line(a, &out, "EB_LOCAL_DOCTOR_CVMFS_PARALLEL", str(a, "{d}", .{s.cvmfs_parallel.value}));
    line(a, &out, "EB_LOCAL_CLOSURE_FORMAT", config.closureFormatName(s.closure_format.value));
    line(a, &out, "EB_LOCAL_CLOSURE_IMPORT_MODE", @tagName(s.closure_import_mode.value));
    if (s.closure_allowed_signers.value.len > 0) line(a, &out, "EB_LOCAL_CLOSURE_ALLOWED_SIGNERS", s.closure_allowed_signers.value);
    if (s.closure_ledger_pubkeys.value.len > 0) line(a, &out, "EB_LOCAL_CLOSURE_LEDGER_PUBKEYS", s.closure_ledger_pubkeys.value);
    // [eessi] settings are environment for EESSI already; they travel as
    // themselves. An empty one is a profile clearing a site setting; the
    // clear has to be exported or the site value stays in the job.
    for (s.eessi.items) |e| line(a, &out, e.name, e.value);
    return if (emit(out.items)) 0 else 1;
}

/// Print the resolved value(s) of one configuration key for scripts and
/// hooks; secrets print only their source, never their value. Exits 1 when
/// an optional or list key has no value, and 2 when `key` is unknown.
fn cmdConfigGet(c: Ctx, s: config.Settings, key: []const u8) u8 {
    const a = c.a;
    const p = locate(c, s);
    const scalar = struct {
        fn put(v: []const u8) u8 {
            if (v.len == 0) return 1;
            say("{s}", .{v});
            return 0;
        }
    }.put;
    const list = struct {
        fn put(items: []const []const u8) u8 {
            if (items.len == 0) return 1;
            for (items) |item| say("{s}", .{item});
            return 0;
        }
    }.put;

    if (std.mem.eql(u8, key, "profile")) {
        return if (s.profile) |pr| scalar(pr) else 1;
    } else if (std.mem.eql(u8, key, "project")) {
        return if (p.project) scalar(p.prefix) else 1;
    } else if (std.mem.eql(u8, key, "prefix")) {
        return if (!p.project) scalar(p.prefix) else 1;
    } else if (std.mem.eql(u8, key, "stack.module")) {
        return scalar(s.stack_module.value);
    } else if (std.mem.eql(u8, key, "stack.extend")) {
        return scalar(s.extend_module.value);
    } else if (std.mem.eql(u8, key, "dev.buildenv")) {
        return scalar(s.dev_buildenv.value);
    } else if (std.mem.startsWith(u8, key, "dev.buildenv_for.")) {
        const fam = key["dev.buildenv_for.".len..];
        for (config.families, s.buildenv_for) |f, b| {
            if (std.mem.eql(u8, f.name, fam)) return scalar(b.value);
        }
        die("unknown configuration key '{s}'", .{key});
    } else if (std.mem.eql(u8, key, "dev.modules")) {
        return list(s.dev_modules.value);
    } else if (std.mem.eql(u8, key, "dev.static")) {
        return scalar(@tagName(s.dev_static.value));
    } else if (std.mem.eql(u8, key, "dev.zig")) {
        return scalar(s.dev_zig.value);
    } else if (std.mem.eql(u8, key, "build.allocation_hint")) {
        return scalar(s.allocation_hint.value);
    } else if (std.mem.eql(u8, key, "build.site_toolchains")) {
        return list(s.site_toolchains.value);
    } else if (std.mem.startsWith(u8, key, "build.node_types.")) {
        const name = key["build.node_types.".len..];
        if (!config.validNodeTypeName(name)) die("unknown configuration key '{s}'", .{key});
        for (nodeTypes(s)) |t| {
            if (std.mem.eql(u8, t.name, name)) return scalar(t.sbatch);
        }
        return 1;
    } else if (std.mem.eql(u8, key, "build.secrets")) {
        if (s.build_secrets.value) |names| return list(names);
        if (s.secrets.items.len == 0) return 1;
        for (s.secrets.items) |sec| say("{s}", .{sec.name});
        return 0;
    } else if (std.mem.eql(u8, key, "build.clear_foreign_prefixes")) {
        return scalar(if (s.clear_foreign_prefixes.value) "true" else "false");
    } else if (std.mem.eql(u8, key, "doctor.approved_prefixes")) {
        return list(s.approved_prefixes.value);
    } else if (std.mem.eql(u8, key, "doctor.cvmfs_parallel")) {
        return scalar(str(a, "{d}", .{s.cvmfs_parallel.value}));
    } else if (std.mem.eql(u8, key, "doctor.mpi_transports")) {
        return list(s.mpi_transports.value);
    } else if (std.mem.eql(u8, key, "clean.trash")) {
        return scalar(@tagName(s.trash.value));
    } else if (std.mem.eql(u8, key, "env.shadows")) {
        return scalar(@tagName(s.env_shadows.value));
    } else if (std.mem.eql(u8, key, "forwarders.names")) {
        return list(s.forwarders_names.value);
    } else if (std.mem.eql(u8, key, "forwarders.missing")) {
        return scalar(@tagName(s.forwarders_missing.value));
    } else if (std.mem.eql(u8, key, "forwarders.hook")) {
        return scalar(@tagName(s.forwarders_hook.value));
    } else if (std.mem.eql(u8, key, "clean.logs_older_than_days")) {
        return scalar(str(a, "{d}", .{s.logs_older_than_days.value}));
    } else if (std.mem.eql(u8, key, "tools.eb_staged_rebuild")) {
        return scalar(s.tools_eb_staged_rebuild.value);
    } else if (std.mem.eql(u8, key, "nimvault.program")) {
        return scalar(s.nimvault_program.value);
    } else if (std.mem.eql(u8, key, "nimvault.vault")) {
        return scalar(s.nimvault_vault.value);
    } else if (std.mem.eql(u8, key, "storage.node_local_root")) {
        return scalar(s.node_local_root.value);
    } else if (std.mem.eql(u8, key, "storage.node_local_mount")) {
        return scalar(s.node_local_mount.value);
    } else if (std.mem.eql(u8, key, "storage.node_local_fstype")) {
        return scalar(s.node_local_fstype.value);
    } else if (std.mem.eql(u8, key, "storage.shared_scratch")) {
        return list(s.shared_scratch.value);
    } else if (std.mem.eql(u8, key, "closure.format")) {
        return scalar(config.closureFormatName(s.closure_format.value));
    } else if (std.mem.eql(u8, key, "closure.import_mode")) {
        return scalar(@tagName(s.closure_import_mode.value));
    } else if (std.mem.eql(u8, key, "closure.include_sources")) {
        return scalar(if (s.closure_include_sources.value) "true" else "false");
    } else if (std.mem.eql(u8, key, "closure.include_logs")) {
        return scalar(if (s.closure_include_logs.value) "true" else "false");
    } else if (std.mem.eql(u8, key, "closure.restricted_packages")) {
        return list(s.closure_restricted_packages.value);
    } else if (std.mem.eql(u8, key, "closure.restricted_sources")) {
        return list(s.closure_restricted_sources.value);
    } else if (std.mem.eql(u8, key, "closure.allowed_signers")) {
        return scalar(s.closure_allowed_signers.value);
    } else if (std.mem.eql(u8, key, "closure.ledger_pubkeys")) {
        return scalar(s.closure_ledger_pubkeys.value);
    } else if (std.mem.startsWith(u8, key, "eessi.")) {
        const name = key["eessi.".len..];
        if (name.len == 0) die("unknown configuration key '{s}'", .{key});
        for (s.eessi.items) |v| {
            if (std.mem.eql(u8, v.name, name)) return scalar(v.value);
        }
        return 1;
    } else if (std.mem.startsWith(u8, key, "secrets.")) {
        const name = key["secrets.".len..];
        if (!config.validSecretName(name)) die("unknown configuration key '{s}'", .{key});
        for (s.secrets.items) |sec| {
            if (std.mem.eql(u8, sec.name, name)) return scalar(sec.source);
        }
        return 1;
    }
    die("unknown configuration key '{s}'", .{key});
}

const SiteTemplateJson = struct { name: []const u8, placeholders: []const []const u8 };
const SiteListReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "site_list",
    templates: []const SiteTemplateJson,
};

const SiteOpts = struct {
    words: std.ArrayList([]const u8) = .empty,
    sets: std.ArrayList(sites.Set) = .empty,
    to: ?[]const u8 = null,
    force: bool = false,
    json: bool = false,
};

/// The template `eb-local site` renders: one built in, or a site's own
/// template file, named with a slash so that it is never taken for a
/// built-in name. The file is read as a configuration file is.
fn siteTemplate(c: Ctx, name: []const u8) sites.Template {
    if (std.mem.indexOfScalar(u8, name, '/') == null)
        return sites.find(name) orelse die("no site template '{s}' (eb-local site list shows them; a template file is named with a slash, as ./{s})", .{ name, name });
    const opened = openConfig(name);
    defer sys.close(opened.fd);
    const text = fsx.readAll(c.a, opened.fd, 1 << 20) catch |e| die("cannot read {s} ({s})", .{ name, storage.describeError(e) });
    return .{ .name = name, .text = text };
}

fn checkSiteConfig(a: Allocator, path: []const u8, text: []const u8) void {
    var empty = std.process.Environ.Map.init(a);
    var cd: config.Diagnostic = .{};
    _ = config.load(a, &.{.{ .path = path, .text = text, .layer = .site }}, &empty, .{}, &cd) catch |e| switch (e) {
        error.Invalid => die("{s}", .{cd.message}),
        error.OutOfMemory => oom(),
    };
}

fn cmdSite(c: Ctx, o: SiteOpts) u8 {
    const a = c.a;
    const w = o.words.items;
    const action = if (w.len > 0) w[0] else "list";
    if (std.mem.eql(u8, action, "list")) {
        if (w.len > 1 or o.sets.items.len > 0 or o.to != null or o.force) die("site list takes nothing else", .{});
        if (o.json) {
            var templates: std.ArrayList(SiteTemplateJson) = .empty;
            for (sites.all) |t| {
                const names = sites.placeholders(a, t.text) catch oom();
                templates.append(a, .{ .name = t.name, .placeholders = names }) catch oom();
            }
            jsonout.emit(a, SiteListReport{ .templates = templates.items });
            return 0;
        }
        for (sites.all) |t| {
            const names = sites.placeholders(a, t.text) catch oom();
            say("{s: <12} placeholders: {s}", .{ t.name, if (names.len == 0) "none" else std.mem.join(a, ", ", names) catch oom() });
        }
        return 0;
    }
    if (std.mem.eql(u8, action, "check")) {
        if (w.len != 2) die("site check takes one configuration file", .{});
        if (o.sets.items.len > 0 or o.to != null or o.force)
            die("site check takes only a configuration file", .{});
        const path = w[1];
        const opened = openConfig(path);
        defer sys.close(opened.fd);
        const raw = fsx.readAll(a, opened.fd, 1 << 20) catch |e| die("cannot read {s} ({s})", .{ path, storage.describeError(e) });
        const text = if (std.mem.endsWith(u8, path, ".toml")) raw else blk: {
            var ld: config.Diagnostic = .{};
            break :blk config.legacyToToml(a, raw, &ld) catch |e| switch (e) {
                error.Invalid => die("{s}: {s}", .{ path, ld.message }),
                error.OutOfMemory => oom(),
            };
        };
        checkSiteConfig(a, path, text);
        say("site file {s} is valid", .{path});
        return 0;
    }
    const show = std.mem.eql(u8, action, "show");
    if (!show and !std.mem.eql(u8, action, "install")) die("site takes list, show NAME or install NAME (or check FILE); got '{s}'", .{action});
    if (w.len != 2) die("site {s} takes one template, a name (eb-local site list shows them) or a file", .{action});
    if (show and (o.to != null or o.force)) die("site show prints the file; --to and --force are for install", .{});
    const t = siteTemplate(c, w[1]);
    var d: sites.Diagnostic = .{};
    const text = sites.render(a, t, o.sets.items, &d) catch |e| switch (e) {
        error.Invalid => die("{s}", .{d.message}),
        error.OutOfMemory => oom(),
    };
    const self_dir = selfDir(a);
    const target = o.to orelse std.fs.path.join(a, &.{ invokeDir(c, self_dir) orelse self_dir, "config.toml" }) catch oom();
    // The file must load as the site file it is about to become. A refusal
    // names the template's line, which is the rendered file's: no value
    // holds a newline, and the target is not written yet.
    const label = std.fmt.allocPrint(a, "template {s}", .{t.name}) catch oom();
    checkSiteConfig(a, label, text);
    if (show) {
        return if (emit(text)) 0 else 1;
    }
    if (fsx.statAt(fsx.cwd, target, false)) |st| {
        if (st.isDir()) {
            const clean = std.mem.trimEnd(u8, target, "/");
            die("{s} is a directory; pass a file path such as {s}/config.toml", .{ target, if (clean.len > 0) clean else "" });
        }
        if (st.isLink()) die("{s} is a symbolic link; pass a regular file path", .{target});
    } else |_| {}
    if (exists(target) and !o.force) die("{s} exists; --force replaces it", .{target});
    var why: common.atomic.Why = .{};
    defer why.deinit(a);
    if (comptime build_options.test_ops) {
        if (storage.takeWriteErrno()) |e|
            die("cannot write {s}: {s}", .{ target, sys.describeErrno(e) });
    }
    common.atomic.atomicWrite(a, target, text, .{ .mode = 0o644 }, &why) catch |e|
        die("cannot write {s}: {s}", .{ target, if (why.msg.len > 0) why.msg else storage.describeError(e) });
    say("wrote {s} from template {s}; eb-local config shows what it sets", .{ target, t.name });
    return 0;
}

const ProfileRow = struct { name: []const u8, layer: []const u8, path: []const u8 };
const ProfilesReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "profiles",
    profiles: []const ProfileRow,
};

fn cmdProfiles(c: Ctx, g: Global) u8 {
    const a = c.a;
    const sources = configSources(c, g);
    // Loading checks every profile in every file.
    var d: config.Diagnostic = .{};
    _ = config.load(a, sources, c.env, .{ .profile = g.profile, .project = g.project, .buildenv = g.buildenv }, &d) catch |e| switch (e) {
        error.Invalid => die("{s}", .{d.message}),
        error.OutOfMemory => oom(),
    };
    var rows: std.ArrayList(ProfileRow) = .empty;
    var count: usize = 0;
    for (sources) |src| {
        var td: toml.Diagnostic = .{};
        const t = toml.parse(a, src.text, &td) catch continue;
        for (config.profileNames(a, t) catch oom()) |name| {
            count += 1;
            if (g.json_out)
                rows.append(a, .{ .name = name, .layer = @tagName(src.layer), .path = src.path }) catch oom()
            else
                say("{s: <20} {s} {s}", .{ name, @tagName(src.layer), src.path });
        }
    }
    if (g.json_out) {
        jsonout.emit(a, ProfilesReport{ .profiles = rows.items });
        return 0;
    }
    if (count == 0) say("no profiles are defined", .{});
    return 0;
}

// ---- running programs -----------------------------------------------------

const Run = union(enum) {
    exit: u8,
    signal: linux.SIG,
    /// The process group was still occupied when the SIGKILL deadline
    /// passed. Callers must not clean logs as though it had been reaped.
    unreaped,
};

/// An exit code as it is. A signal is raised again, with the disposition this
/// process was started with: the default kills the process, so a shell and
/// Slurm see the signal rather than exit 128+n and carry on, and an ignored
/// signal (nohup) stays ignored.
fn stop(run: Run) u8 {
    switch (run) {
        .exit => |c| return c,
        .unreaped => return 1,
        .signal => |sig| {
            var cur: linux.Sigaction = undefined;
            _ = linux.sigaction(sig, null, &cur);
            const ignored = cur.handler.handler == linux.SIG.IGN;
            if (!ignored) {
                const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
                _ = linux.sigaction(sig, &dfl, null);
                var set = linux.sigemptyset();
                linux.sigaddset(&set, sig);
                _ = linux.sigprocmask(linux.SIG.UNBLOCK, &set, null);
                _ = linux.kill(linux.getpid(), sig);
            }
            return @intCast(@min(255, 128 + @as(u32, @backingInt(sig))));
        },
    }
}

/// The signals that stop a program run on a terminal or in a job, and that
/// eb-local passes on to the program it waits for.
const passed_on = [_]linux.SIG{ .INT, .TERM, .HUP, .QUIT };

/// The `si_code` of a signal the kernel sent itself, as the terminal does
/// for Ctrl-C to the whole foreground process group.
const si_kernel: i32 = 0x80;

/// The program being waited for, 0 for none, whether it leads a dedicated
/// non-TTY process group, and the first signal of `passed_on` received while
/// a `Guard` was held. Atomics only: the handler can run between any two
/// instructions.
var waited_pid = std.atomic.Value(linux.pid_t).init(0);
var waited_pgroup = std.atomic.Value(bool).init(false);
var first_signal = std.atomic.Value(u32).init(0);

/// Grace deadline in milliseconds for cooperative descendants in a signalled
/// non-TTY process group to flush logs and exit on `SIGCHLD` before `SIGKILL`.
/// Half a second accommodates Python and Lua signal teardown without delaying
/// interactive cancellation past sub-second responsiveness when a descendant
/// ignores `SIGINT`, `SIGTERM`, or `SIGHUP`.
const group_settle_grace_ms: i64 = 500;
var test_group_grace_ms: i64 = 0;

/// How long to keep sending SIGKILL and reaping after the grace period.
/// This is the bound `proc.stopGroup` uses. A child in uninterruptible
/// sleep can sit with SIGKILL pending, and a blocking wait never
/// returns. A member forked after one signal can miss that signal.
/// Reaching this deadline without ECHILD is a timeout, not an empty group.
const group_kill_reap_ms: i64 = 10_000;

/// Pause between kill attempts, so a late fork is signalled again soon.
const group_kill_slice_ms: i64 = 10;

/// Most `wait4` calls in one `reapPending` pass. `EINTR` and a reaped pid
/// are retries. A signal storm or a stream of exiting children returns
/// `.busy` at this cap, or at the deadline, so the caller can pause.
const reap_pass_cap: u32 = 64;

fn monotonicMs() i64 {
    if (comptime build_options.test_ops) {
        if (settle_probe) |probe| {
            if (probe.clock) |clock| return clock.load(.acquire);
        }
    }
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

/// Stand-in for `wait4(-pgid, WNOHANG)` and the group scan, compiled only
/// into a `-Dtest-ops` build. `phase` 0 makes `wait4` report a live child;
/// `phase` 1 makes it report `ECHILD`. While installed, the scan reports no
/// live member. `entered` is written once `settleGroup` commits to waiting,
/// and a byte on `wake` releases that wait. After the first `SIGKILL`,
/// `script` replaces `phase` one result at a time. `script_from_start`
/// uses `script` before that signal as well. `eintr` is `EINTR` and
/// `reaped` is a collected pid. Both are retries, so one pass may read
/// several of them. `clock`, when set, replaces the monotonic clock, and
/// `pauseUntil` jumps it to the wake time.
const ProbeStep = enum { live, empty, unknown, eintr, reaped };

const SettleProbe = struct {
    phase: *std.atomic.Value(u8),
    entered: i32,
    wake: i32,
    told: std.atomic.Value(u8) = .init(0),
    /// When false, the grace loop keeps its own deadline instead of
    /// blocking on `wake`. `phase` still stands in for `wait4`.
    hold: bool = true,
    /// Skip the grace wait and go straight to SIGKILL.
    force_kill: bool = false,
    /// `wait4` results after the first SIGKILL, in order. Empty keeps `phase`.
    /// The last entry repeats. `eintr` and `reaped` stay in the reap loop.
    script: []const ProbeStep = &.{},
    /// Apply `script` to the grace reaps as well, before the first SIGKILL.
    script_from_start: bool = false,
    script_i: std.atomic.Value(u32) = .init(0),
    /// SIGKILL calls that returned something other than EINTR.
    kills: std.atomic.Value(u32) = .init(0),
    /// Block inside the post-kill reap with this 1-based index until
    /// `release` is set. 0 disables the barrier.
    barrier_at: u32 = 0,
    release: std.atomic.Value(u8) = .init(0),
    /// 0 off, 1 armed, 2 consumed. Armed turns the next scripted empty
    /// result into one live result: a member forked after SIGKILL.
    late: std.atomic.Value(u8) = .init(0),
    /// SIGKILL count when that late member was observed.
    kills_at_fork: std.atomic.Value(u32) = .init(0),
    /// Times an unexpected reap errno was reported.
    reported: std.atomic.Value(u32) = .init(0),
    /// Times the kill deadline passed on a live child or a busy reap.
    timeouts: std.atomic.Value(u32) = .init(0),
    /// Override `group_settle_grace_ms` when non-negative. `force_kill` wins.
    grace_ms: i64 = -1,
    /// Override `group_kill_reap_ms` when positive.
    kill_ms: i64 = 0,
    /// Monotonic milliseconds. Null uses the real clock.
    clock: ?*std.atomic.Value(i64) = null,
    open_cost_ms: i64 = 0,
    /// `wait4` reads observed through the probe.
    wait_calls: std.atomic.Value(u32) = .init(0),
    /// Most `wait4` reads inside one `reapPending` call.
    max_pass_waits: std.atomic.Value(u32) = .init(0),
    /// `wait4` reads in the latest `reapPending` call.
    last_pass_waits: std.atomic.Value(u32) = .init(0),
    /// `reapPending` calls that read `wait4` at least once.
    passes: std.atomic.Value(u32) = .init(0),
};

var settle_probe: ?*SettleProbe = null;
/// While this is the unreaped leader, `nextWait` does not reap it, so its
/// process-group id cannot be reused by `kill(-pgid)`.
var held_leader: linux.pid_t = 0;
var settle_entered_fd: i32 = -1;

fn noteSettleEntered() void {
    if (settle_entered_fd < 0) return;
    _ = linux.write(settle_entered_fd, "e", 1);
}

const Reap = union(enum) {
    /// `wait4` returned ECHILD: no matching child remains.
    empty,
    /// A child of this process is still in the group.
    live,
    /// `wait4` failed with an errno other than EINTR or ECHILD.
    unknown: linux.E,
    /// The pass stopped on `EINTR` or a reaped pid. The cap or the
    /// deadline was reached, and the group is not drained.
    busy,
};

const GroupEnd = enum { drained, timed_out };

/// One `wait4` result. `.retry` is a reaped zombie or EINTR; the caller
/// calls `wait4` again. Only ECHILD is an empty group.
const WaitRead = union(enum) { retry, reap: Reap };

fn readWait(rc: usize) WaitRead {
    switch (linux.errno(rc)) {
        .SUCCESS => {
            if (rc == 0) return .{ .reap = .live };
            return .retry;
        },
        .INTR => return .retry,
        .CHILD => return .{ .reap = .empty },
        else => |e| return .{ .reap = .{ .unknown = e } },
    }
}

fn probeForceKill() bool {
    if (comptime !build_options.test_ops) return false;
    const probe = settle_probe orelse return false;
    return probe.force_kill;
}

fn probeUsesScript(probe: *SettleProbe) bool {
    if (probe.script.len == 0) return false;
    if (probe.script_from_start) return true;
    return probe.kills.load(.acquire) != 0;
}

fn probeRead(probe: *SettleProbe) WaitRead {
    const seen = probe.wait_calls.fetchAdd(1, .monotonic);
    if (seen == 0) if (probe.clock) |clock| {
        if (probe.open_cost_ms > 0) clock.store(clock.load(.acquire) + probe.open_cost_ms, .release);
    };
    // A retry script that ignored the cap would spin. Stop so the test
    // fails instead of hanging.
    if (seen >= 1_000_000) return .{ .reap = .empty };
    if (!probeUsesScript(probe)) {
        const reap: Reap = if (probe.phase.load(.acquire) == 0) .live else .empty;
        return .{ .reap = reap };
    }
    const n = probe.script.len;
    const i = probe.script_i.fetchAdd(1, .acq_rel);
    var step: ProbeStep = if (i < n) probe.script[i] else probe.script[n - 1];
    if (step == .empty and probe.late.load(.acquire) == 1) {
        if (probe.late.cmpxchgStrong(1, 2, .acq_rel, .acquire) == null) {
            probe.kills_at_fork.store(probe.kills.load(.acquire), .release);
            step = .live;
        }
    }
    if (probe.barrier_at != 0 and i + 1 == probe.barrier_at) {
        _ = linux.write(probe.entered, "b", 1);
        while (probe.release.load(.acquire) == 0) {
            var pfd = [1]linux.pollfd{.{ .fd = probe.wake, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.errno(linux.poll(&pfd, 1, 1000)) == .INTR) continue;
        }
        var drain = [1]linux.pollfd{.{ .fd = probe.wake, .events = linux.POLL.IN, .revents = 0 }};
        const got = linux.poll(&drain, 1, 0);
        if (linux.errno(got) == .SUCCESS and got > 0) {
            var buf: [16]u8 = undefined;
            while (linux.errno(linux.read(probe.wake, &buf, buf.len)) == .INTR) {}
        }
    }
    return switch (step) {
        .live => .{ .reap = .live },
        .empty => .{ .reap = .empty },
        .unknown => .{ .reap = .{ .unknown = .IO } },
        .eintr, .reaped => .retry,
    };
}

fn waitExceptLeader(pgid: linux.pid_t, raw: *i32) WaitRead {
    var info: linux.siginfo_t = undefined;
    const rc = linux.waitid(.PGID, @intCast(pgid), &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
    switch (linux.errno(rc)) {
        .CHILD => return .{ .reap = .empty },
        .INTR => return .retry,
        .SUCCESS => {},
        else => |e| return .{ .reap = .{ .unknown = e } },
    }
    const zpid = info.fields.common.first.piduid.pid;
    if (zpid == 0 or zpid == held_leader) {
        // waitid keeps returning the unreaped leader. Another zombie in the
        // group is reaped by pid; a live member stays until it exits.
        return reapBesideLeader(pgid, raw);
    }
    return readWait(linux.wait4(zpid, raw, 0, null));
}

/// `waitid` keeps returning that leader, so the other member is read from `/proc`.
/// `wait4` does not block.
fn reapBesideLeader(pgid: linux.pid_t, raw: *i32) WaitRead {
    if (otherGroupZombie(pgid, held_leader)) |pid| return readWait(linux.wait4(pid, raw, linux.W.NOHANG, null));
    if (proc.groupAlive(pgid)) return .{ .reap = .live };
    if (otherGroupZombie(pgid, held_leader)) |pid| return readWait(linux.wait4(pid, raw, linux.W.NOHANG, null));
    return .{ .reap = .empty };
}

/// A zombie in `pgid` other than `leader`, or null when the scan finds none.
/// `wait4` on another process's child returns `ECHILD`, which is an empty group.
fn otherGroupZombie(pgid: linux.pid_t, leader: linux.pid_t) ?linux.pid_t {
    const self_pid: linux.pid_t = @intCast(linux.getpid());
    const dir = sys.openat(linux.AT.FDCWD, "/proc", .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null;
    defer sys.close(dir);
    var dents: [16 * 1024]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(dir, &dents, @intCast(dents.len));
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) return null;
        var pos: usize = 0;
        while (pos < n) {
            const rec = fsx.direntAt(&dents, pos, n) catch return null;
            pos = rec.next;
            const name = rec.name;
            if (name.len == 0 or !std.ascii.isDigit(name[0])) continue;
            const pid = std.fmt.parseInt(linux.pid_t, name, 10) catch continue;
            if (pid == leader) continue;
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch continue;
            const fd = sys.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0) catch continue;
            var buf: [512]u8 = undefined;
            const got = sys.read(fd, &buf) catch 0;
            sys.close(fd);
            const stat = buf[0..got];
            const close_paren = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
            var fields = std.mem.tokenizeScalar(u8, stat[close_paren + 1 ..], ' ');
            const state = fields.next() orelse continue;
            const ppid = std.fmt.parseInt(linux.pid_t, fields.next() orelse continue, 10) catch continue;
            const pgrp = std.fmt.parseInt(linux.pid_t, fields.next() orelse continue, 10) catch continue;
            if (pgrp == pgid and ppid == self_pid and (state[0] == 'Z' or state[0] == 'X')) return pid;
        }
    }
}

fn nextWait(pgid: linux.pid_t, raw: *i32) WaitRead {
    if (comptime build_options.test_ops) {
        if (settle_probe) |probe| return probeRead(probe);
    }
    if (held_leader > 0) return waitExceptLeader(pgid, raw);
    return readWait(linux.wait4(-pgid, raw, linux.W.NOHANG, null));
}

fn noteReapPass(calls: u32) void {
    if (comptime !build_options.test_ops) return;
    const probe = settle_probe orelse return;
    _ = probe.passes.fetchAdd(1, .monotonic);
    probe.last_pass_waits.store(calls, .monotonic);
    const prev = probe.max_pass_waits.load(.monotonic);
    if (calls > prev) probe.max_pass_waits.store(calls, .monotonic);
}

/// Reap zombies in `pgid` without blocking. One pass calls `wait4` at
/// most `reap_pass_cap` times. After `EINTR` and after each reaped pid
/// it checks `deadline`. The cap or the deadline returns `.busy`, which
/// is not an empty group.
fn reapPending(pgid: linux.pid_t, deadline: i64) Reap {
    if (pgid <= 0) return .empty;
    var calls: u32 = 0;
    var raw: i32 = 0;
    var result: Reap = .busy;
    while (calls < reap_pass_cap) {
        calls += 1;
        switch (nextWait(pgid, &raw)) {
            .reap => |r| {
                result = r;
                break;
            },
            .retry => if (monotonicMs() >= deadline) break,
        }
    }
    noteReapPass(calls);
    return result;
}

/// Report an unexpected `wait4` errno once per settle. EINTR is retried in
/// `readWait` and is not an unknown result.
fn noteUnknown(noted: *bool, pgid: linux.pid_t, reap: Reap) void {
    const err = switch (reap) {
        .unknown => |e| e,
        else => return,
    };
    if (noted.*) return;
    noted.* = true;
    if (comptime build_options.test_ops) {
        if (settle_probe) |probe| _ = probe.reported.fetchAdd(1, .monotonic);
    }
    // A test binary's stderr is captured, and zig build prints "failed
    // command" for that capture even when every test passed.
    if (@import("builtin").is_test) return;
    warn("cannot reap process group {d} ({s})", .{ pgid, sys.describeErrno(err) });
}

/// Reap exited children in `pgid` in bounded passes. True only when a
/// child of this process is still in `pgid`. A pass that returns `.busy`
/// pauses and tries again until `ECHILD`, a live child, an unexpected
/// errno, or the deadline.
fn reapGroupState(pgid: linux.pid_t) bool {
    const deadline = monotonicMs() + group_kill_reap_ms;
    while (true) {
        const reap = reapPending(pgid, deadline);
        if (reap == .live) return true;
        if (reap != .busy) return false;
        if (monotonicMs() >= deadline) return false;
        pauseUntil(null, @min(deadline, monotonicMs() + group_kill_slice_ms));
    }
}

fn settleScan(pgid: linux.pid_t) bool {
    if (comptime build_options.test_ops) {
        if (settle_probe != null) return false;
    }
    return proc.groupAlive(pgid);
}

/// Block until the test releases the probe. True when the probe handled the
/// wait, so the caller checks `wait4` again. A probe with `hold` false
/// does not handle it, and the caller waits out the grace deadline.
fn probeWait() bool {
    if (comptime !build_options.test_ops) return false;
    const probe = settle_probe orelse return false;
    if (!probe.hold) return false;
    if (probe.told.swap(1, .acq_rel) == 0) {
        _ = linux.write(probe.entered, "e", 1);
    }
    var pfd = [1]linux.pollfd{.{ .fd = probe.wake, .events = linux.POLL.IN, .revents = 0 }};
    while (linux.errno(linux.poll(&pfd, 1, -1)) == .INTR) {}
    var buf: [16]u8 = undefined;
    while (linux.errno(linux.read(probe.wake, &buf, buf.len)) == .INTR) {}
    return true;
}

fn drainSignalFd(sfd: sys.fd_t) void {
    var buf: [8 * @sizeOf(linux.signalfd_siginfo)]u8 align(@alignOf(linux.signalfd_siginfo)) = undefined;
    while (true) {
        const rc = linux.read(sfd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return,
            .INTR => continue,
            else => return,
        }
    }
}

/// Wait until `until` (monotonic milliseconds), or until `SIGCHLD` is
/// readable on `sfd`. `EINTR` retries. A failed poll sleeps instead, so a
/// missing signalfd cannot spin. A null `sfd` always sleeps, so a signal
/// storm cannot skip the pause between reap passes.
fn pauseUntil(sfd: ?sys.fd_t, until: i64) void {
    if (comptime build_options.test_ops) {
        if (settle_probe) |probe| {
            if (probe.clock) |clock| {
                const now = clock.load(.acquire);
                if (now < until) clock.store(until, .release);
                return;
            }
        }
    }
    while (true) {
        const rem = until - monotonicMs();
        if (rem <= 0) return;
        if (sfd) |fd| {
            var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            const rc = linux.poll(&pfd, 1, @intCast(rem));
            switch (linux.errno(rc)) {
                .INTR => continue,
                .SUCCESS => {
                    drainSignalFd(fd);
                    return;
                },
                else => {},
            }
        }
        const left = until - monotonicMs();
        if (left <= 0) return;
        const sec = @divTrunc(left, 1000);
        var ts: linux.timespec = .{
            .sec = @intCast(sec),
            .nsec = @intCast((left - sec * 1000) * 1_000_000),
        };
        if (linux.errno(linux.nanosleep(&ts, &ts)) == .INTR) continue;
        return;
    }
}

/// Send one SIGKILL, retrying EINTR until `deadline`. False means the
/// deadline passed during those retries. Other errnos count as one attempt:
/// the group may already be gone, and the following reap decides.
fn sendKill(pgid: linux.pid_t, deadline: i64) bool {
    while (true) {
        const kr = linux.kill(-pgid, .KILL);
        if (linux.errno(kr) != .INTR) {
            if (comptime build_options.test_ops) {
                if (settle_probe) |probe| _ = probe.kills.fetchAdd(1, .release);
            }
            return true;
        }
        if (monotonicMs() >= deadline) return false;
    }
}

fn killBudgetMs() i64 {
    if (comptime build_options.test_ops) {
        if (settle_probe) |probe| if (probe.kill_ms > 0) return probe.kill_ms;
    }
    return group_kill_reap_ms;
}

/// Send SIGKILL to process group `pgid` and reap until `wait4` returns
/// `ECHILD`, or the kill deadline passes. Each pass signals the group
/// again, so a member forked after the previous `SIGKILL` is killed too.
/// `wait4` does not block. `EINTR` or a reaped pid stops the pass at
/// `reap_pass_cap` or at the deadline and returns `.busy`. The loop
/// pauses before the next pass. The last reap result is kept. At the
/// deadline one more bounded reap runs. `ECHILD` is `.drained`. Anything
/// else is `.timed_out`: a diagnostic is printed, and the caller must
/// not clean logs or otherwise treat the group as empty.
fn reapKilledGroup(pgid: linux.pid_t, sfd: ?sys.fd_t, noted: *bool) GroupEnd {
    if (pgid <= 0) return .drained;
    const deadline = monotonicMs() + killBudgetMs();
    var last: Reap = .live;
    while (true) {
        if (!sendKill(pgid, deadline)) break;
        last = reapPending(pgid, deadline);
        if (last == .empty) return .drained;
        noteUnknown(noted, pgid, last);
        const now = monotonicMs();
        if (now >= deadline) break;
        const until = @min(deadline, now + group_kill_slice_ms);
        // A busy pass is a storm of `EINTR` or exiting children. Sleep
        // even when `SIGCHLD` is already readable, so the next pass does
        // not start at once.
        if (last == .busy) {
            pauseUntil(null, until);
        } else {
            pauseUntil(sfd, until);
        }
    }
    last = reapPending(pgid, deadline);
    if (last == .empty) return .drained;
    noteUnknown(noted, pgid, last);
    if (last == .live or last == .busy) noteLiveTimeout(pgid);
    return .timed_out;
}

fn noteLiveTimeout(pgid: linux.pid_t) void {
    if (comptime build_options.test_ops) {
        if (settle_probe) |probe| _ = probe.timeouts.fetchAdd(1, .monotonic);
    }
    // See noteUnknown: a passing test must not write this to stderr.
    if (@import("builtin").is_test) return;
    warn("a descendant is still in process group {d} after SIGKILL; it was not reaped", .{pgid});
}

fn graceBudgetMs() i64 {
    const override = test_group_grace_ms;
    if (comptime build_options.test_ops) {
        if (settle_probe) |probe| {
            if (probe.force_kill) return 0;
            if (probe.grace_ms >= 0) return probe.grace_ms;
        }
        if (override > 0) return override;
    }
    return group_settle_grace_ms;
}

fn graceDeadline(armed_ms: i64, budget_ms: i64) i64 {
    return armed_ms + budget_ms;
}

/// Wait on `SIGCHLD` via `signalfd` and `poll` for `group_settle_grace_ms`
/// after the wait is armed, so reparented descendants in `pgid` can exit,
/// then `SIGKILL` and reap until none remain or `group_kill_reap_ms` passes.
/// Classification before the wait is armed does not spend that grace.
/// Only `ECHILD` ends the wait. Any other `wait4` error stays in that
/// bounded retry. Each reap pass stops at `reap_pass_cap` or at its
/// deadline and returns `.busy` rather than spinning. The grace loop
/// pauses between those passes. Grace expiry is not an empty group: it
/// goes on to `SIGKILL`. The kill deadline without `ECHILD` is `.timed_out`.
fn settleGroup(pgid: linux.pid_t) GroupEnd {
    if (pgid <= 0) return .drained;
    var noted = false;
    const skip_grace = probeForceKill();
    // wait4 is authoritative for children of this process. The /proc scan
    // can miss a live member, and returning then orphans it when stop()
    // re-raises the signal. Only ECHILD means no child remains.
    const opened = reapPending(pgid, std.math.maxInt(i64));
    noteUnknown(&noted, pgid, opened);
    if (opened == .empty and !settleScan(pgid)) return .drained;

    var chld = linux.sigemptyset();
    linux.sigaddset(&chld, .CHLD);
    var old_mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &chld, &old_mask);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);

    const sfd_rc = linux.signalfd(-1, &chld, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC);
    const sfd: ?sys.fd_t = if (linux.errno(sfd_rc) == .SUCCESS) @intCast(sfd_rc) else null;
    defer if (sfd) |fd| sys.close(fd);
    noteSettleEntered();
    const grace_deadline = graceDeadline(monotonicMs(), graceBudgetMs());

    while (true) {
        if (sfd) |fd| drainSignalFd(fd);
        const pending = reapPending(pgid, grace_deadline);
        noteUnknown(&noted, pgid, pending);
        if (pending == .empty and !settleScan(pgid)) return .drained;
        if (skip_grace) break;
        const rem = grace_deadline - monotonicMs();
        if (rem <= 0) break;
        if (pending == .live and probeWait()) continue;
        if (pending == .live and sfd != null) {
            var pfd = [1]linux.pollfd{.{ .fd = sfd.?, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&pfd, 1, @intCast(rem));
        } else {
            pauseUntil(null, @min(grace_deadline, monotonicMs() + group_kill_slice_ms));
        }
    }

    const after = reapPending(pgid, grace_deadline);
    noteUnknown(&noted, pgid, after);
    if (after == .empty and !settleScan(pgid)) return .drained;
    while (linux.errno(linux.kill(-pgid, .CONT)) == .INTR) {}
    return reapKilledGroup(pgid, sfd, &noted);
}

fn selfPgrp() linux.pid_t {
    const rc: isize = @bitCast(linux.getpgid(0));
    return if (rc > 0) @intCast(rc) else 0;
}

/// Whether standard input, output or error is a controlling terminal whose
/// foreground process group is `pgrp`.
fn isForegroundTty(pgrp: linux.pid_t) bool {
    if (pgrp <= 0) return false;
    for ([_]sys.fd_t{ 0, 1, 2 }) |fd| {
        var fg: linux.pid_t = 0;
        if (linux.errno(linux.ioctl(fd, linux.T.IOCGPGRP, @intFromPtr(&fg))) == .SUCCESS and fg == pgrp)
            return true;
    }
    return false;
}

fn passOn(sig: linux.SIG, info: *const linux.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    _ = first_signal.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
    // From the terminal, the signal reached the program too.
    if (info.code == si_kernel) return;
    const pid = waited_pid.load(.seq_cst);
    if (pid <= 0) return;
    if (waited_pgroup.load(.seq_cst)) {
        proc.killGroup(pid, sig);
        return;
    }
    const self_pid: linux.pid_t = @intCast(linux.getpid());
    if (info.code <= 0 and info.fields.common.first.piduid.pid == self_pid) return;
    const pgrp = selfPgrp();
    if (pgrp == self_pid) {
        proc.killGroup(pgrp, sig);
    } else {
        _ = linux.kill(pid, sig);
    }
}

/// Block `passed_on` while a guard is held, so that a signal is either seen
/// by the check that follows or comes after the step the check decides.
fn blockPassedOn() linux.sigset_t {
    var block = linux.sigemptyset();
    for (passed_on) |sig| linux.sigaddset(&block, sig);
    var prev: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &block, &prev);
    return prev;
}

fn restoreMask(prev: *const linux.sigset_t) void {
    _ = linux.sigprocmask(linux.SIG.SETMASK, prev, null);
}

/// While a guard is held, a signal of `passed_on` does not stop eb-local.
/// One another process sent, as `kill PID` does, is passed on to the program
/// eb-local waits for; one from the terminal is not, as it reached that
/// program too, which shares the foreground process group. The first is
/// remembered, so that the caller can finish with what the program left
/// behind, release the guard and raise it again with `stop`.
const Guard = struct {
    old: [passed_on.len]linux.Sigaction,

    fn hold() Guard {
        var g: Guard = .{ .old = undefined };
        var during = linux.sigemptyset();
        for (passed_on) |sig| linux.sigaddset(&during, sig);
        const act: linux.Sigaction = .{ .handler = .{ .sigaction = passOn }, .mask = during, .flags = linux.SA.SIGINFO | linux.SA.RESTART };
        first_signal.store(0, .seq_cst);
        for (passed_on, 0..) |sig, i| {
            _ = linux.sigaction(sig, null, &g.old[i]);
            // One ignored, as nohup ignores SIGHUP, stays ignored, here and
            // in the program.
            if (g.old[i].handler.handler != linux.SIG.IGN) _ = linux.sigaction(sig, &act, null);
        }
        return g;
    }

    fn release(g: *const Guard) void {
        for (passed_on, 0..) |sig, i| _ = linux.sigaction(sig, &g.old[i], null);
    }

    fn received(_: *const Guard) ?linux.SIG {
        const v = first_signal.load(.seq_cst);
        return if (v == 0) null else @fromBackingInt(@intCast(v));
    }

    /// Run a program on this terminal and wait for it to exit.
    /// `error.ForkFailed` is a `fork` that did not start the program.
    fn run(g: *const Guard, a: Allocator, argv: []const []const u8, envp: proc.Envp) error{ForkFailed}!Run {
        const zargv = a.allocSentinel(?[*:0]const u8, argv.len, null) catch oom();
        for (argv, 0..) |x, i| zargv[i] = (a.dupeSentinel(u8, x, 0) catch oom()).ptr;
        // Blocked until this process knows the child, and the child has the
        // dispositions this process started with (nohup's, an ignored
        // SIGINT), so that the handler never runs in the child.
        var block = linux.sigemptyset();
        for (passed_on) |sig| linux.sigaddset(&block, sig);
        var mask: linux.sigset_t = undefined;
        _ = linux.sigprocmask(linux.SIG.BLOCK, &block, &mask);
        if (g.received()) |sig| {
            _ = linux.sigprocmask(linux.SIG.SETMASK, &mask, null);
            return .{ .signal = sig };
        }
        const self_pgrp = selfPgrp();
        const own_group = !isForegroundTty(self_pgrp);
        var prev_subreaper: c_int = 0;
        const set_subreaper = own_group and
            linux.errno(linux.prctl(@backingInt(linux.PR.GET_CHILD_SUBREAPER), @intFromPtr(&prev_subreaper), 0, 0, 0)) == .SUCCESS and
            prev_subreaper == 0 and
            linux.errno(linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0)) == .SUCCESS;
        defer if (set_subreaper) {
            _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 0, 0, 0, 0);
        };
        const pid: isize = @bitCast(linux.fork());
        if (pid == 0) {
            if (own_group) _ = linux.setpgid(0, 0);
            for (passed_on, 0..) |sig, i| _ = linux.sigaction(sig, &g.old[i], null);
            _ = linux.sigprocmask(linux.SIG.SETMASK, &mask, null);
            const rc = linux.execve(zargv[0].?, zargv.ptr, envp);
            cli.err("eb-local: cannot run {s} ({s})\n", .{ argv[0], sys.describeErrno(linux.errno(rc)) });
            linux.exit_group(127);
        }
        if (pid > 0) {
            if (own_group) _ = linux.setpgid(@intCast(pid), @intCast(pid));
            waited_pgroup.store(own_group, .seq_cst);
            waited_pid.store(@intCast(pid), .seq_cst);
        }
        _ = linux.sigprocmask(linux.SIG.SETMASK, &mask, null);
        if (pid < 0) return error.ForkFailed;
        // Waited for without reaping, so that its pid cannot be reused
        // before the handler forgets it.
        var info: linux.siginfo_t = undefined;
        var child_seen = false;
        while (true) {
            const rc = linux.waitid(.PID, @intCast(pid), &info, linux.W.EXITED | linux.W.NOWAIT, null);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    child_seen = true;
                    break;
                },
                .INTR => continue,
                else => break,
            }
        }
        waited_pid.store(0, .seq_cst);
        waited_pgroup.store(false, .seq_cst);
        if (own_group and child_seen) {
            // Settle while the leader is still a zombie. Its pid is not
            // reusable, so kill(-pgid) cannot hit a process that reused it.
            held_leader = @intCast(pid);
            const clean_exit = info.code == @backingInt(linux.CLD.EXITED) and g.received() == null;
            const end: ?GroupEnd = if (!clean_exit) settleGroup(@intCast(pid)) else blk: {
                _ = reapGroupState(@intCast(pid));
                break :blk null;
            };
            held_leader = 0;
            if (end == .timed_out) {
                var discarded: i32 = 0;
                while (linux.errno(linux.wait4(@intCast(pid), &discarded, linux.W.NOHANG, null)) == .INTR) {}
                return .unreaped;
            }
        }
        var raw: i32 = 0;
        while (true) {
            const rc = linux.wait4(@intCast(pid), &raw, 0, null);
            switch (linux.errno(rc)) {
                .SUCCESS => break,
                .INTR => continue,
                else => return .{ .exit = 1 },
            }
        }
        const status: u32 = @bitCast(raw);
        if (linux.W.IFEXITED(status)) return .{ .exit = linux.W.EXITSTATUS(status) };
        if (linux.W.IFSIGNALED(status)) return .{ .signal = linux.W.TERMSIG(status) };
        return .{ .exit = 1 };
    }
};

/// Run a program on this terminal and wait for it, holding a `Guard`. A
/// signal eb-local received is the result, whatever the program did with
/// it, so that the caller cleans up and raises it again.
fn runAttached(a: Allocator, argv: []const []const u8, envp: proc.Envp) Run {
    const guard = Guard.hold();
    defer guard.release();
    const ran = guard.run(a, argv, envp) catch die("cannot start {s}", .{argv[0]});
    return if (guard.received()) |sig| .{ .signal = sig } else ran;
}

fn envpOf(a: Allocator, map: *const std.process.Environ.Map) proc.Envp {
    var b: common.env.Builder = .init(a);
    var it = map.iterator();
    while (it.next()) |kv| b.set(kv.key_ptr.*, kv.value_ptr.*) catch oom();
    return b.envp() catch oom();
}

/// The line for eessi-arch-guard, whose target builds, env and dev load
/// EESSI for. Inside a job with EESSI loaded the guard is asked as a build
/// asks it, strictly, with a private directory that is removed after.
fn noteGuard(c: Ctx, out: *std.ArrayList(u8), json_lines: ?*std.ArrayList(DoctorLine)) void {
    const a = c.a;
    const guard = (proc.which(a, "eessi-arch-guard", c.env.get("PATH") orelse "") catch null) orelse
        return note(a, out, json_lines, "info", "eessi-arch-guard is not on PATH; builds, env and dev load EESSI for the target EESSI detects", .{});
    if (std.mem.eql(u8, c.env.get("EESSI_ARCH_GUARD") orelse "", "0"))
        return note(a, out, json_lines, "info", "eessi-arch-guard is on PATH, and EESSI_ARCH_GUARD=0 turns it off", .{});
    const loaded = nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR")) orelse "";
    if (nonEmpty(c.env.get("SLURM_JOB_ID")) == null or loaded.len == 0)
        return note(a, out, json_lines, "info", "eessi-arch-guard is on PATH; builds, env and dev load EESSI for the target it selects, which doctor shows inside a job with EESSI loaded", .{});
    const tmp = nonEmpty(c.env.get("TMPDIR")) orelse "/tmp";
    const base = if (fsx.statAt(fsx.cwd, tmp, true)) |st| (if (st.isDir()) tmp else "/tmp") else |_| "/tmp";
    const dir = storage.makeWorkspace(a, base) catch
        return note(a, out, json_lines, "warn", "eessi-arch-guard was not asked: doctor could not make a private directory in {s}", .{base});
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    var env = c.env.clone(a) catch oom();
    env.put("EESSI_ARCH_GUARD_WORKDIR", dir) catch oom();
    const r = proc.run(a, guard, &.{ guard, "--strict", "--shell" }, envpOf(a, &env), .{ .stdout_limit = 1 << 20, .stderr_limit = 64 << 10, .timeout_ms = 120_000 }) catch |e|
        return note(a, out, json_lines, "warn", "eessi-arch-guard could not be run: {s}", .{@errorName(e)});
    if (r.term.code() != 0) {
        var lines = std.mem.splitScalar(u8, std.mem.trim(u8, r.stderr, " \n"), '\n');
        const why = lines.first();
        return note(a, out, json_lines, "warn", "eessi-arch-guard cannot select a target here (exit {d}{s}{s}); builds stop when it cannot, and EESSI_ARCH_GUARD=0 turns it off", .{ r.term.code(), if (why.len > 0) ": " else "", why });
    }
    const chosen = shellExport(a, r.stdout, "EESSI_SOFTWARE_SUBDIR") orelse loaded;
    if (std.mem.eql(u8, chosen, loaded)) {
        note(a, out, json_lines, "ok  ", "eessi-arch-guard selects {s}, the target EESSI is loaded for", .{chosen});
    } else note(a, out, json_lines, "ok  ", "eessi-arch-guard selects {s} here, not {s}, which EESSI is loaded for; builds, env and dev use {s}", .{ chosen, loaded, chosen });
}

/// The value `export NAME=VALUE` gives NAME in the output of
/// eessi-arch-guard --shell, without the quotes Python's shlex.quote adds.
fn shellExport(a: Allocator, text: []const u8, name: []const u8) ?[]const u8 {
    const head = str(a, "export {s}=", .{name});
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, head)) continue;
        const v = line[head.len..];
        if (v.len >= 2 and v[0] == '\'' and v[v.len - 1] == '\'')
            return std.mem.replaceOwned(u8, a, v[1 .. v.len - 1], "'\"'\"'", "'") catch oom();
        return v;
    }
    return null;
}

test "the value eessi-arch-guard --shell gives a variable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "export EESSI_ARCH_GUARD_RELOADED='x86_64/amd/zen4->x86_64/amd/zen2'\nexport EESSI_SOFTWARE_SUBDIR=x86_64/amd/zen2\nunset EESSI_ARCHDETECT_OPTIONS\n";
    try std.testing.expectEqualStrings("x86_64/amd/zen2", shellExport(a, text, "EESSI_SOFTWARE_SUBDIR").?);
    try std.testing.expectEqualStrings("x86_64/amd/zen4->x86_64/amd/zen2", shellExport(a, text, "EESSI_ARCH_GUARD_RELOADED").?);
    try std.testing.expectEqualStrings("it's", shellExport(a, "export X='it'\"'\"'s'\n", "X").?);
    try std.testing.expect(shellExport(a, text, "EESSI_ARCHDETECT_OPTIONS") == null);
    try std.testing.expect(shellExport(a, text, "EESSI_SOFTWARE") == null);
}

/// Your user name, for %u in storage.node_local_mount. `undone` is what the
/// command does not do when there is none.
fn userName(c: Ctx, s: config.Settings, undone: []const u8) []const u8 {
    // A static binary has no NSS; id(1) asks the system's.
    const id = (proc.which(c.a, "id", c.env.get("PATH") orelse "/usr/bin:/bin") catch null) orelse "/usr/bin/id";
    const failed = "cannot tell your user name: {s} -un {s}; {s}.\n" ++
        "  eb-local puts it for %u in storage.node_local_mount, {s} [{s}]; run eb-local where id -un prints your user name.";
    const r = proc.run(c.a, id, &.{ id, "-un" }, c.envp, .{ .stdout_limit = 4096, .timeout_ms = 10_000 }) catch |e|
        die(failed, .{ id, str(c.a, "could not run ({s})", .{@errorName(e)}), undone, s.node_local_mount.value, s.node_local_mount.from });
    if (r.term.code() != 0) die(failed, .{ id, str(c.a, "failed with status {d}", .{r.term.code()}), undone, s.node_local_mount.value, s.node_local_mount.from });
    return std.mem.trim(u8, r.stdout, " \n");
}

fn mountinfoText(c: Ctx) []const u8 {
    var path: []const u8 = "/proc/self/mountinfo";
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_MOUNTINFO"))) |p| path = p;
    }
    const fd = sys.openat(fsx.cwd, path, .{}, 0) catch |e| die("cannot read {s} ({s})", .{ path, storage.describeError(e) });
    defer sys.close(fd);
    return fsx.readAll(c.a, fd, 8 << 20) catch |e| die("cannot read {s} ({s})", .{ path, storage.describeError(e) });
}

/// The caller's uid. Only the test artifact lets EB_LOCAL_TEST_UID stand in,
/// so that a test can make its own directory look like another user's.
fn callerUid(c: Ctx) linux.uid_t {
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_UID"))) |v| return std.fmt.parseInt(linux.uid_t, v, 10) catch linux.getuid();
    }
    return linux.getuid();
}

fn tmpdirUid(c: Ctx, actual: linux.uid_t) linux.uid_t {
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_TMPDIR_UID"))) |v| return std.fmt.parseInt(linux.uid_t, v, 10) catch actual;
    }
    return actual;
}

fn nodeLocal(s: config.Settings) storage.NodeLocal {
    return .{
        .root = s.node_local_root.value,
        .root_from = s.node_local_root.from,
        .mount = s.node_local_mount.value,
        .mount_from = s.node_local_mount.from,
        .fstype = s.node_local_fstype.value,
        .fstype_from = s.node_local_fstype.from,
    };
}

/// The allocation's node-local mount. A refusal says what was refused and
/// why, then what to change; `undone` is what the command then did not do.
fn checkedJobRoot(c: Ctx, s: config.Settings, undone: []const u8) []const u8 {
    if (s.node_local_root.value.len == 0)
        die("no site file sets storage.node_local_root, the directory that holds each job's node-local mount; {s}.\n" ++
            "  Set it in the site file, which eb-local site install slurm --set node_local_root=DIR writes, or name a site file " ++
            "that root or this program's owner owns with --config FILE or EB_LOCAL_CONFIG=FILE. To build deliberately on this machine, pass --workstation.", .{undone});
    var r: storage.Refusal = .{};
    const job_id = c.env.get("SLURM_JOB_ID") orelse "";
    const jr = storage.jobRoot(c.a, nodeLocal(s), job_id, userName(c, s, undone), mountinfoText(c), callerUid(c), &r) catch |e| switch (e) {
        error.Refused => die("{s}; {s}.\n  {s}.", .{ r.message, undone, r.fix }),
        error.OutOfMemory => oom(),
    };
    return jr.path;
}

fn slurmEnvironment(c: Ctx) bool {
    var it = c.env.iterator();
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv.key_ptr.*, "SLURM_") and kv.value_ptr.*.len > 0) return true;
    }
    return false;
}

fn schedulerPresent(c: Ctx) bool {
    return slurmEnvironment(c) or (proc.which(c.a, "sbatch", c.env.get("PATH") orelse "") catch null) != null;
}

fn localStorage(s: config.Settings, c: Ctx, g: Global) bool {
    return g.workstation or s.storage_mode.value == .local or !schedulerPresent(c);
}

fn localFilesystemAllowed(c: Ctx, s: config.Settings, path: []const u8, soft: bool) bool {
    const info = if (soft) mountinfoSoft(c) else mountinfoText(c);
    const m = storage.mountOf(c.a, info, path) catch oom() orelse return false;
    if (std.mem.eql(u8, m.fstype, "tmpfs") or std.mem.eql(u8, m.fstype, "ramfs"))
        return false;
    if (std.mem.eql(u8, storage.workspaceClass(path, m.fstype, s.shared_scratch.value), "shared"))
        return false;
    for (s.shared_scratch.value) |shared| {
        const canonical_shared = storage.canonical(c.a, shared, c.cwd) catch oom();
        if (storage.under(path, canonical_shared)) return false;
    }
    return true;
}

const PrivateChild = union(enum) {
    fd: sys.fd_t,
    missing,
    refused: []const u8,
};

fn openPrivateChild(c: Ctx, parent: sys.fd_t, name: []const u8, path: []const u8, create: bool) PrivateChild {
    var made = false;
    if (fsx.statAt(parent, name, false)) |st| {
        if (st.isLink()) return .{ .refused = str(c.a, "workstation workspace parent {s} is a symbolic link", .{path}) };
    } else |e| switch (e) {
        error.NotFound => {
            if (!create) return .missing;
            var zbuf: [sys.path_max:0]u8 = undefined;
            const zname = sys.z(&zbuf, name) catch return .{ .refused = str(c.a, "workstation workspace parent {s} is too long", .{path}) };
            const previous: linux.mode_t = @intCast(linux.syscall1(.umask, 0));
            const rc = linux.mkdirat(parent, zname.ptr, 0o700);
            _ = linux.syscall1(.umask, previous);
            if (sys.result(rc)) |_| made = true else |se| if (se != error.Exists)
                return .{ .refused = str(c.a, "cannot create workstation workspace parent {s} ({s})", .{ path, storage.describeError(se) }) };
        },
        else => return .{ .refused = str(c.a, "cannot inspect workstation workspace parent {s} ({s})", .{ path, storage.describeError(e) }) },
    }
    const fd = sys.openat(parent, name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch |e|
        return .{ .refused = str(c.a, "cannot securely open workstation workspace parent {s} ({s})", .{ path, storage.describeError(e) }) };
    const st = fsx.fstat(fd) catch |e| {
        sys.close(fd);
        return .{ .refused = str(c.a, "cannot inspect workstation workspace parent {s} ({s})", .{ path, storage.describeError(e) }) };
    };
    if (!st.isDir() or st.uid != callerUid(c) or st.mode & 0o022 != 0) {
        sys.close(fd);
        return .{ .refused = str(c.a, "workstation workspace parent {s} must be a directory you own and must not be writable by group or others", .{path}) };
    }
    if (made or st.perm() != 0o700) sys.fchmod(fd, 0o700) catch |e| {
        sys.close(fd);
        return .{ .refused = str(c.a, "cannot make workstation workspace parent {s} private ({s})", .{ path, storage.describeError(e) }) };
    };
    return .{ .fd = fd };
}

const LocalRoot = struct {
    path: []const u8,
    capacity_path: []const u8,
    refused_fstype: ?[]const u8 = null,
    refused_reason: ?[]const u8 = null,
};

/// Select and securely validate every eb-local-owned workspace parent.
/// Doctor calls this with create=false; builds call it with create=true.
fn checkedLocalRoot(c: Ctx, s: config.Settings, undone: []const u8, create: bool, soft: bool) LocalRoot {
    const a = c.a;
    var base: ?[]const u8 = null;
    var first: []const u8 = "eb-local";
    if (nonEmpty(c.env.get("TMPDIR"))) |tmp| {
        if (std.fs.path.isAbsolute(tmp)) {
            if (fsx.statAt(fsx.cwd, tmp, false)) |st| {
                const owner = tmpdirUid(c, st.uid);
                const owner_ok = owner == callerUid(c) or owner == 0;
                const writable_ok = st.mode & 0o022 == 0 or st.mode & 0o1000 != 0;
                if (st.isDir() and owner_ok and writable_ok) {
                    const canonical_tmp = storage.canonical(a, tmp, c.cwd) catch oom();
                    if (localFilesystemAllowed(c, s, canonical_tmp, soft)) {
                        base = canonical_tmp;
                        first = std.fmt.allocPrint(a, "eb-local-{d}", .{callerUid(c)}) catch oom();
                    }
                }
            } else |_| {}
        }
    }
    if (base == null) {
        const cache = rpath.cacheHome(a, c.env) catch
            die("a workstation build needs an absolute XDG_CACHE_HOME or HOME; {s}.", .{undone});
        if (create) common.atomic.makedirs(cache) catch |e|
            die("cannot create workstation cache directory {s} ({s}); {s}.", .{ cache, storage.describeError(e), undone });
        base = storage.canonical(a, cache, c.cwd) catch oom();
    }
    const first_path = std.fs.path.join(a, &.{ base.?, first }) catch oom();
    const root = std.fs.path.join(a, &.{ first_path, "work" }) catch oom();
    if (!localFilesystemAllowed(c, s, base.?, soft)) {
        const info = if (soft) mountinfoSoft(c) else mountinfoText(c);
        const m = storage.mountOf(a, info, base.?) catch oom();
        if (!create) return .{
            .path = root,
            .capacity_path = nearestExistingParent(base.?),
            .refused_fstype = if (m) |mount| mount.fstype else "an unknown file system",
        };
        die("workstation workspace directory {s} is on {s}, which is memory-backed, network or shared storage; {s}.\n" ++
            "  Set XDG_CACHE_HOME to a directory on this workstation's local disk.", .{ base.?, if (m) |mount| mount.fstype else "an unknown file system", undone });
    }
    if (!create) {
        if (fsx.statAt(fsx.cwd, base.?, false)) |_| {} else |_| {
            return .{ .path = root, .capacity_path = nearestExistingParent(base.?) };
        }
    }
    const base_fd = sys.openat(fsx.cwd, base.?, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch |e| {
        const why = str(a, "cannot open workstation workspace directory {s} ({s})", .{ base.?, storage.describeError(e) });
        if (!create) return .{ .path = root, .capacity_path = nearestExistingParent(base.?), .refused_reason = why };
        die("{s}; {s}.", .{ why, undone });
    };
    defer sys.close(base_fd);
    const first_result = openPrivateChild(c, base_fd, first, first_path, create);
    const first_fd = switch (first_result) {
        .fd => |fd| fd,
        .missing => return .{ .path = std.fs.path.join(a, &.{ first_path, "work" }) catch oom(), .capacity_path = base.? },
        .refused => |why| {
            if (!create) return .{ .path = root, .capacity_path = base.?, .refused_reason = why };
            die("{s}; {s}.", .{ why, undone });
        },
    };
    defer sys.close(first_fd);
    const work_result = openPrivateChild(c, first_fd, "work", root, create);
    const work_fd = switch (work_result) {
        .fd => |fd| fd,
        .missing => return .{ .path = root, .capacity_path = first_path },
        .refused => |why| {
            if (!create) return .{ .path = root, .capacity_path = first_path, .refused_reason = why };
            die("{s}; {s}.", .{ why, undone });
        },
    };
    sys.close(work_fd);
    return .{ .path = root, .capacity_path = root };
}

fn nearestExistingParent(path: []const u8) []const u8 {
    var current = path;
    while (true) {
        if (fsx.statAt(fsx.cwd, current, false)) |st| {
            if (st.isDir()) return current;
        } else |_| {}
        if (std.mem.eql(u8, current, "/")) return "/";
        current = std.fs.path.dirname(current) orelse "/";
    }
}

fn checkedWorkspaceRoot(c: Ctx, s: config.Settings, g: Global, undone: []const u8) []const u8 {
    return if (localStorage(s, c, g)) checkedLocalRoot(c, s, undone, true, false).path else checkedJobRoot(c, s, undone);
}

/// Where the prefix in force was set, as `eb-local config` shows it.
fn prefixFrom(s: config.Settings, p: Place) []const u8 {
    return if (p.project) s.project.from else s.prefix.from;
}

/// What to change when a prefix is refused.
const prefix_fix = "set a prefix on durable storage you own with prefix in your eb-local configuration, EB_LOCAL_PREFIX, or --project DIR for a project";

/// Why a prefix is refused when it, or a tree below it, is on refused storage.
const outlive = "Installs, sources and logs must outlive the job and not be on shared scratch";

/// A tree a build writes nothing to, with the setting that names it.
const RefusedTree = struct { path: []const u8, what: []const u8 };

/// Shared scratch and the node-local root, as configured and, when
/// `resolved`, as the kernel resolves them, so that an alias (a symbolic
/// link to shared scratch) is refused as the tree itself is.
fn refusedTrees(c: Ctx, s: config.Settings, resolved: bool) []const RefusedTree {
    const a = c.a;
    const scratch = str(a, "shared scratch in storage.shared_scratch [{s}]", .{s.shared_scratch.from});
    const local = str(a, "node-local storage below storage.node_local_root [{s}]", .{s.node_local_root.from});
    var configured: std.ArrayList(RefusedTree) = .empty;
    for (s.shared_scratch.value) |r| configured.append(a, .{ .path = r, .what = scratch }) catch oom();
    if (s.node_local_root.value.len > 0) configured.append(a, .{ .path = s.node_local_root.value, .what = local }) catch oom();
    if (!resolved) return configured.items;
    var out: std.ArrayList(RefusedTree) = .empty;
    for (configured.items) |t| {
        out.append(a, t) catch oom();
        out.append(a, .{ .path = storage.canonical(a, t.path, c.cwd) catch oom(), .what = t.what }) catch oom();
    }
    return out.items;
}

const Durable = struct {
    sources: []const u8,
    logs: []const u8,
};

/// Sources and logs live beside the installation, and must stay there.
/// `undone` is what the command does not do when one leads elsewhere.
fn durableDirs(c: Ctx, prefix: []const u8, undone: []const u8) Durable {
    const root = std.fs.path.join(c.a, &.{ prefix, ".eb-local" }) catch oom();
    const d: Durable = .{
        .sources = std.fs.path.join(c.a, &.{ root, "sources" }) catch oom(),
        .logs = std.fs.path.join(c.a, &.{ root, "logs" }) catch oom(),
    };
    for ([_][]const u8{ d.sources, d.logs }) |p| {
        const resolved = storage.canonical(c.a, p, c.cwd) catch oom();
        if (!storage.under(resolved, prefix) or std.mem.eql(u8, resolved, prefix))
            die("{s} leads to {s}, not to a directory inside the install prefix {s}; {s}.\n" ++
                "  Sources and logs stay in the durable prefix, beside the installs: replace the symbolic link in {s} with a directory, or " ++ prefix_fix ++ ".", .{ p, resolved, prefix, undone, p });
    }
    return d;
}

/// The prefix lock file is made when a command first takes the lock. One that
/// is there and is not a regular file would stop the command only after its
/// list is out, so it is refused before anything is written.
fn refuseIrregularPrefixLock(c: Ctx, prefix: []const u8) void {
    const lock_path = std.fs.path.join(c.a, &.{ prefix, ".eb-local", ".lock" }) catch oom();
    const st = fsx.statAt(fsx.cwd, lock_path, false) catch return;
    if (!st.isReg()) die("cannot lock {s}: not a regular file", .{lock_path});
}

fn prefixLockPath(c: Ctx, prefix: []const u8) []const u8 {
    return std.fs.path.join(c.a, &.{ prefix, ".eb-local", ".lock" }) catch oom();
}

/// Release `lock`, the lock file at `lock_path`, at the end of a command
/// that exits `code`. After a success a failed release is reported with
/// its errno and the command exits 1. After a failure, a failed write to
/// standard output among them, it is dropped and `sys.last_errno` is put
/// back, so the failure already reported stands.
fn endLock(code: u8, lock: *?sys.fd_t, lock_path: []const u8) u8 {
    if (code != 0 or stdout.failed) {
        storage.releaseLockAfterError(lock);
        return if (code != 0) code else 1;
    }
    storage.releaseLock(lock) catch |e| {
        warn("cannot release the lock on {s}: {s}", .{ lock_path, sys.describe(e) });
        return 1;
    };
    return 0;
}

fn acquirePrefixLock(c: Ctx, prefix: []const u8) ?sys.fd_t {
    const a = c.a;
    var err_msg: []const u8 = "";
    const timeout_ms = storage.lockTimeoutMs(c.env, &err_msg) orelse die("{s}", .{err_msg});
    const dir = std.fs.path.join(a, &.{ prefix, ".eb-local" }) catch oom();
    common.atomic.makedirs(dir) catch |e| die("cannot create {s} ({s})", .{ dir, sys.describe(e) });
    const lock_path = prefixLockPath(c, prefix);
    return switch (storage.acquireBoundedLock(a, lock_path, timeout_ms, true, &err_msg)) {
        .held => |fd| blk: {
            if (nonEmpty(c.env.get("SLURM_JOB_ID"))) |job| storage.writeLockHolder(fd, job);
            break :blk fd;
        },
        .unlocked => null,
        .failed => die("{s}", .{err_msg}),
    };
}

/// The stop when the checked node-local mount takes no workspace.
fn workspaceFailed(a: Allocator, job_root: []const u8, e: anyerror) noreturn {
    if (e == error.OutOfMemory) oom();
    die("cannot make a build workspace in {s} ({s}); nothing was built.\n" ++
        "  The directory passed eb-local's checks, so it may be full or have changed since; df {s} shows its free space.", .{ job_root, storage.describeError(e), q(a, job_root) });
}

// ---- clean ----------------------------------------------------------------

const CleanOpts = struct {
    logs: bool = true,
    logs_days: ?u32 = null,
    sources: bool = false,
    workspaces: bool = false,
    dry_run: bool = false,
    delete: bool = false,
};

const Target = struct { path: []const u8, dir: bool = false };

const Collect = struct {
    c: Ctx,
    out: std.ArrayList(Target) = .empty,

    /// The directory `path` to collect from, never reached through a
    /// symbolic link; null when there is none.
    fn top(path: []const u8) ?fsx.Stat {
        const st = fsx.statAt(fsx.cwd, path, false) catch return null;
        if (st.isLink()) die("{s} is reached through a symbolic link; clean leaves it alone.", .{path});
        if (!st.isDir()) return null;
        var buf: [sys.path_max]u8 = undefined;
        const real = fsx.realpath(fsx.cwd, path, &buf) catch return null;
        if (!std.mem.eql(u8, real, path)) die("{s} is reached through a symbolic link; clean leaves it alone.", .{path});
        return st;
    }

    /// Regular files below `path`, on its file system, never through a
    /// symbolic link.
    fn files(self: *Collect, path: []const u8) void {
        const st = top(path) orelse return;
        var dent_buf: [dent_buf_len]u8 align(8) = undefined;
        self.walk(path, st.dev, 0, &dent_buf);
    }

    fn walk(self: *Collect, path: []const u8, dev: u64, depth: usize, dent_buf: []align(8) u8) void {
        if (depth > 16) return;
        const fd = fsx.openDir(fsx.cwd, path, false) catch return;
        defer sys.close(fd);
        const Child = struct { path: []const u8, dir: bool, reg: bool };
        var kids: std.ArrayList(Child) = .empty;
        defer kids.deinit(self.c.a);
        {
            var it = fsx.DirIter.initBorrowed(fd, dent_buf);
            while (it.next() catch null) |e| {
                const st = fsx.statAt(fd, e.name, false) catch continue;
                if (st.dev != dev) continue;
                const child = std.fs.path.join(self.c.a, &.{ path, e.name }) catch oom();
                kids.append(self.c.a, .{ .path = child, .dir = st.isDir(), .reg = st.isReg() }) catch oom();
            }
        }
        for (kids.items) |child| {
            if (child.dir) {
                self.walk(child.path, dev, depth + 1, dent_buf);
            } else if (child.reg) {
                self.out.append(self.c.a, .{ .path = child.path }) catch oom();
            }
        }
    }

    /// The files and directories in `path` with nothing in them modified
    /// since `cutoff`, each whole: EasyBuild copies a build's easyconfig,
    /// easyblocks and hooks into reprod_<time>_<pid>/ with their own older
    /// times, so a file's age is not its build's. A directory holding
    /// another file system, or one clean cannot read through, stays.
    fn aged(self: *Collect, path: []const u8, cutoff: i64) void {
        const st = top(path) orelse return;
        const fd = fsx.openDir(fsx.cwd, path, false) catch return;
        defer sys.close(fd);
        var dent_buf: [dent_buf_len]u8 align(8) = undefined;
        const Item = struct { child: []const u8, dir: bool, newest: i64 };
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(self.c.a);
        {
            var it = fsx.DirIter.initBorrowed(fd, &dent_buf);
            while (it.next() catch null) |e| {
                const est = fsx.statAt(fd, e.name, false) catch continue;
                if (est.dev != st.dev or !(est.isDir() or est.isReg())) continue;
                const child = std.fs.path.join(self.c.a, &.{ path, e.name }) catch oom();
                items.append(self.c.a, .{ .child = child, .dir = est.isDir(), .newest = est.mtime.sec }) catch oom();
            }
        }
        for (items.items) |*item| {
            if (item.dir and !newestBelowOn(self.c, item.child, st.dev, &item.newest, 0, &dent_buf)) continue;
            if (item.newest >= cutoff) continue;
            self.out.append(self.c.a, .{ .path = item.child, .dir = item.dir }) catch oom();
        }
    }
};

/// Raises `newest` to the latest modification below `path`; false when
/// something there is on another file system or cannot be read.
fn newestBelow(c: Ctx, path: []const u8, dev: u64, newest: *i64, depth: usize) bool {
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    return newestBelowOn(c, path, dev, newest, depth, &dent_buf);
}

fn newestBelowOn(c: Ctx, path: []const u8, dev: u64, newest: *i64, depth: usize, dent_buf: []align(8) u8) bool {
    if (depth > 16) return false;
    const fd = fsx.openDir(fsx.cwd, path, false) catch return false;
    defer sys.close(fd);
    const Child = struct { path: []const u8, dir: bool, mtime: i64 };
    var kids: std.ArrayList(Child) = .empty;
    defer kids.deinit(c.a);
    {
        var it = fsx.DirIter.initBorrowed(fd, dent_buf);
        while (it.next() catch return false) |e| {
            const st = fsx.statAt(fd, e.name, false) catch return false;
            if (st.dev != dev) return false;
            const child = std.fs.path.join(c.a, &.{ path, e.name }) catch oom();
            kids.append(c.a, .{ .path = child, .dir = st.isDir(), .mtime = st.mtime.sec }) catch oom();
        }
    }
    for (kids.items) |child| {
        newest.* = @max(newest.*, child.mtime);
        if (child.dir and !newestBelowOn(c, child.path, dev, newest, depth + 1, dent_buf)) return false;
    }
    return true;
}

fn removeEmptyDirs(c: Ctx, path: []const u8, dev: u64, depth: usize) void {
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    removeEmptyDirsOn(c, path, dev, depth, &dent_buf);
}

fn removeEmptyDirsOn(c: Ctx, path: []const u8, dev: u64, depth: usize, dent_buf: []align(8) u8) void {
    if (depth > 16) return;
    const here = fsx.statAt(fsx.cwd, path, false) catch return;
    if (here.dev != dev or !here.isDir()) return;
    const fd = fsx.openDir(fsx.cwd, path, false) catch return;
    defer sys.close(fd);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(c.a);
    {
        var it = fsx.DirIter.initBorrowed(fd, dent_buf);
        while (it.next() catch null) |e| {
            const st = fsx.statAt(fd, e.name, false) catch continue;
            if (st.dev != dev or !st.isDir()) continue;
            names.append(c.a, c.a.dupe(u8, e.name) catch oom()) catch oom();
        }
    }
    for (names.items) |name| {
        removeEmptyDirsOn(c, std.fs.path.join(c.a, &.{ path, name }) catch oom(), dev, depth + 1, dent_buf);
        sys.unlinkat(fd, name, linux.AT.REMOVEDIR) catch {};
    }
}

const CleanItemJson = struct { path: []const u8, kind: []const u8 };
const CleanReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "clean",
    prefix: []const u8,
    dry_run: bool,
    action: []const u8,
    items: []const CleanItemJson,
    workspaces: []const []const u8,
    removed_items: usize,
    removed_workspaces: usize,
};

const WorkspaceRootRecord = struct {
    path: []const u8,
    dir_fd: ?sys.fd_t = null,
    name: []const u8 = "",
};

fn workspaceRegistryName(a: Allocator, root: []const u8) []const u8 {
    return std.fmt.allocPrint(a, "{x}", .{std.hash.Wyhash.hash(0, root)}) catch oom();
}

fn openWorkspaceRegistryDir(c: Ctx, prefix: []const u8, create: bool) PrivateChild {
    const state = std.fs.path.join(c.a, &.{ prefix, ".eb-local" }) catch oom();
    const state_fd = sys.openat(fsx.cwd, state, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch |e| switch (e) {
        error.NotFound => return .missing,
        else => return .{ .refused = str(c.a, "cannot open durable state directory {s} ({s})", .{ state, storage.describeError(e) }) },
    };
    defer sys.close(state_fd);
    const name = std.fmt.allocPrint(c.a, "workspace-roots-{d}", .{callerUid(c)}) catch oom();
    const path = std.fs.path.join(c.a, &.{ state, name }) catch oom();
    return switch (openPrivateChild(c, state_fd, name, path, create)) {
        .refused => |why| .{ .refused = str(c.a, "{s}; the workspace-root registry was not opened.", .{why}) },
        else => |got| got,
    };
}

fn workspaceRegistryDir(c: Ctx, prefix: []const u8, create: bool) ?sys.fd_t {
    return switch (openWorkspaceRegistryDir(c, prefix, create)) {
        .fd => |fd| fd,
        .missing => null,
        .refused => |why| die("{s}", .{why}),
    };
}

/// Set in main from EB_LOCAL_TEST_RECORD_OPEN_ERRNO, only in the test
/// artifact, so the temporary file of a workspace-root record is not
/// created and the open fails with that errno.
var test_record_open_errno: ?linux.E = null;

/// Write the registry entry for `root` and return null, or return why it
/// was not written, so the caller removes the workspace before it reports
/// that. Every failure, the registry and an entry that cannot be used
/// included, is returned. The entry is written to a temporary file in the
/// registry and renamed over the entry once the write, fsync and close
/// succeed. A failure before the rename removes only the temporary file,
/// so an entry that older workspaces under `root` were recorded in is
/// kept. A failed sync of the registry after the rename leaves the new
/// entry, which names the same root as any it replaced.
fn recordWorkspaceRoot(c: Ctx, prefix: []const u8, root: []const u8) ?[]const u8 {
    const dir = switch (openWorkspaceRegistryDir(c, prefix, true)) {
        .fd => |fd| fd,
        .missing => return str(c.a, "cannot create the workspace-root registry", .{}),
        .refused => |why| return why,
    };
    defer sys.close(dir);
    const name = workspaceRegistryName(c.a, root);
    if (fsx.statAt(dir, name, false)) |st| {
        if (!st.isReg() or st.uid != callerUid(c) or st.mode & 0o077 != 0)
            return str(c.a, "workstation workspace-root registry entry {s} must be a private regular file you own", .{name});
    } else |e| if (e != error.NotFound) return str(c.a, "cannot inspect workstation workspace-root registry ({s})", .{storage.describeError(e)});
    writeWorkspaceRecord(c.a, dir, name, root) catch |e|
        return str(c.a, "cannot record workstation workspace root {s} ({s})", .{ root, storage.describeError(e) });
    return null;
}

fn writeWorkspaceRecord(a: Allocator, dir: sys.fd_t, name: []const u8, root: []const u8) sys.Error!void {
    var rnd: [6]u8 = undefined;
    _ = try sys.call(linux.getrandom, .{ &rnd, rnd.len, @as(u32, 0) });
    const tmp = recordTempName(a, name, std.mem.readInt(u48, &rnd, .little));
    if (comptime build_options.test_ops) if (test_record_open_errno) |e| {
        _ = try sys.result(@bitCast(-@as(isize, @backingInt(e))));
    };
    const fd = try sys.openat(dir, tmp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o600);
    errdefer {
        const kept = sys.last_errno;
        sys.unlinkat(dir, tmp, 0) catch {};
        sys.last_errno = kept;
    }
    {
        errdefer sys.close(fd);
        try sys.writeAll(fd, root);
        try storage.fsyncWritten(fd);
    }
    try storage.closeWritten(fd);
    try sys.renameat(dir, tmp, dir, name);
    try storage.fsyncWritten(dir);
}

fn recordedWorkspaceRoots(c: Ctx, prefix: []const u8) []const WorkspaceRootRecord {
    const dir = workspaceRegistryDir(c, prefix, false) orelse return &.{};
    var out: std.ArrayList(WorkspaceRootRecord) = .empty;
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(dir, &dent_buf);
    while (it.next() catch null) |entry| {
        // `recordWorkspaceRoot` names its temporary files with a leading dot.
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        const fd = sys.openat(dir, entry.name, .{ .NOFOLLOW = true, .CLOEXEC = true }, 0) catch continue;
        const st = fsx.fstat(fd) catch {
            sys.close(fd);
            continue;
        };
        if (!st.isReg() or st.uid != callerUid(c) or st.mode & 0o077 != 0) {
            sys.close(fd);
            continue;
        }
        const root = fsx.readAll(c.a, fd, sys.path_max) catch {
            sys.close(fd);
            continue;
        };
        sys.close(fd);
        if (!std.fs.path.isAbsolute(root)) continue;
        out.append(c.a, .{ .path = root, .dir_fd = dir, .name = c.a.dupe(u8, entry.name) catch oom() }) catch oom();
    }
    if (out.items.len == 0) sys.close(dir);
    return out.items;
}

fn rootHasOwnWorkspace(c: Ctx, root: []const u8) bool {
    const fd = fsx.openDir(fsx.cwd, root, false) catch return false;
    defer sys.close(fd);
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dent_buf);
    while (it.next() catch null) |entry| {
        const full = std.fs.path.join(c.a, &.{ root, entry.name }) catch oom();
        if (storage.ownWorkspace(root, full, callerUid(c))) return true;
    }
    return false;
}

fn forgetWorkspaceRootIfEmpty(c: Ctx, prefix: []const u8, root: []const u8) void {
    if (rootHasOwnWorkspace(c, root)) return;
    const dir = workspaceRegistryDir(c, prefix, false) orelse return;
    defer sys.close(dir);
    sys.unlinkat(dir, workspaceRegistryName(c.a, root), 0) catch {};
}

/// Write the one JSON document `clean --json` prints, and say whether it got out.
fn emitCleanJson(a: Allocator, prefix: []const u8, dry_run: bool, action: []const u8, targets: []const Target, spaces: []const []const u8, removed_items: usize, removed_workspaces: usize) bool {
    var items: std.ArrayList(CleanItemJson) = .empty;
    for (targets) |t| items.append(a, .{ .path = t.path, .kind = if (t.dir) "dir" else "file" }) catch oom();
    const line = jsonout.renderLine(a, CleanReport{
        .prefix = prefix,
        .dry_run = dry_run,
        .action = action,
        .items = items.items,
        .workspaces = spaces,
        .removed_items = removed_items,
        .removed_workspaces = removed_workspaces,
    }) catch oom();
    return emit(line);
}

/// What `clean` would remove: the files and directories under the prefix, and
/// the build workspaces of this job that no build holds.
const CleanPlan = struct {
    targets: []const Target,
    spaces: []const []const u8,
    /// Recorded workspace roots whose directory no longer exists.
    gone: []const WorkspaceRootRecord,

    /// Whether everything in `self` is still in `now`.
    fn holds(self: CleanPlan, now: CleanPlan) bool {
        for (self.targets) |t| {
            const found = for (now.targets) |u| {
                if (u.dir == t.dir and std.mem.eql(u8, u.path, t.path)) break true;
            } else false;
            if (!found) return false;
        }
        for (self.spaces) |w| {
            const found = for (now.spaces) |v| {
                if (std.mem.eql(u8, v, w)) break true;
            } else false;
            if (!found) return false;
        }
        return true;
    }
};

/// Recorded workspace roots that are gone are forgotten once the list is out.
fn forgetGoneRoots(plan: CleanPlan) void {
    for (plan.gone) |record| if (record.dir_fd) |dir| sys.unlinkat(dir, record.name, 0) catch {};
}

fn cleanPlan(c: Ctx, o: CleanOpts, d: Durable, roots: []const WorkspaceRootRecord, aged_before: i64) CleanPlan {
    const a = c.a;
    var collect: Collect = .{ .c = c };
    if (o.logs) collect.aged(d.logs, aged_before);
    if (o.sources) collect.files(d.sources);
    var spaces: std.ArrayList([]const u8) = .empty;
    var gone: std.ArrayList(WorkspaceRootRecord) = .empty;
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    for (roots) |record| {
        const jr = record.path;
        const fd = fsx.openDir(fsx.cwd, jr, false) catch |e| switch (e) {
            error.NotFound => {
                gone.append(a, record) catch oom();
                continue;
            },
            else => die("cannot read {s} ({s})", .{ jr, storage.describeError(e) }),
        };
        defer sys.close(fd);
        var it = fsx.DirIter.initBorrowed(fd, &dent_buf);
        while (it.next() catch null) |e| {
            const full = std.fs.path.join(a, &.{ jr, e.name }) catch oom();
            if (storage.ownWorkspace(jr, full, callerUid(c))) {
                const ws_lock = std.fs.path.join(a, &.{ full, ".eb-local.lock" }) catch oom();
                if (storage.tryLockFree(ws_lock)) spaces.append(a, full) catch oom();
            }
        }
    }
    return .{ .targets = collect.out.items, .spaces = spaces.items, .gone = gone.items };
}

fn cmdClean(c: Ctx, s: config.Settings, g: Global, o: CleanOpts, json: bool) u8 {
    const a = c.a;
    const p = place(c, s);
    const d = durableDirs(c, p.prefix, "nothing was removed");
    var roots: std.ArrayList(WorkspaceRootRecord) = .empty;
    if (o.workspaces) {
        roots.appendSlice(a, recordedWorkspaceRoots(c, p.prefix)) catch oom();
        if (nonEmpty(c.env.get("SLURM_JOB_ID")) != null and s.node_local_root.value.len > 0) {
            roots.append(a, .{ .path = checkedJobRoot(c, s, "nothing was removed") }) catch oom();
        } else if (localStorage(s, c, g) and roots.items.len == 0) {
            const local = checkedLocalRoot(c, s, "nothing was removed", false, false).path;
            if (fsx.statAt(fsx.cwd, local, false)) |st| {
                if (st.isDir()) roots.append(a, .{ .path = local }) catch oom();
            } else |_| {}
        } else if (roots.items.len == 0 and nonEmpty(c.env.get("SLURM_JOB_ID")) != null) {
            die("clean --workspaces found no recorded workstation roots and is not inside a Slurm job that made workspaces; nothing was removed.", .{});
        }
    }
    defer if (roots.items.len > 0 and roots.items[0].dir_fd != null) sys.close(roots.items[0].dir_fd.?);
    var trash = s.trash.value;
    const rtrash = proc.which(a, "rtrash", c.env.get("PATH") orelse "") catch null;
    switch (trash) {
        .auto => trash = if (rtrash != null) .rtrash else .none,
        .rtrash => if (rtrash == null) die("clean.trash is rtrash, but rtrash is not on PATH.", .{}),
        .none => {},
    }
    // find -mtime +N: more than N whole days old.
    const days: i64 = o.logs_days orelse s.logs_older_than_days.value;
    const aged_before: i64 = nowSecs() - (days + 1) * 86400 + 1;
    if (!o.dry_run and (o.logs or o.sources)) refuseIrregularPrefixLock(c, p.prefix);
    const plan = cleanPlan(c, o, d, roots.items, aged_before);
    const targets = plan.targets;
    const spaces = plan.spaces;
    if (targets.len == 0 and spaces.len == 0) {
        if (json) {
            if (!emitCleanJson(a, p.prefix, o.dry_run, "nothing", targets, spaces, 0, 0)) return unlisted("removed");
        } else {
            say("eb-local: nothing to clean in {s}", .{p.prefix});
            if (stdout.failed) return unlisted("removed");
        }
        if (!o.dry_run) for (roots.items) |record| if (record.dir_fd) |dir| {
            if (!rootHasOwnWorkspace(c, record.path)) sys.unlinkat(dir, record.name, 0) catch {};
        };
        return 0;
    }
    if (!json) {
        for (targets) |t| say("  {s}{s}", .{ t.path, if (t.dir) "/" else "" });
        for (spaces) |w| say("  {s}/ (build workspace)", .{w});
        if (stdout.failed) return unlisted("removed");
    }
    if (o.dry_run) {
        if (json) {
            _ = emitCleanJson(a, p.prefix, true, "dry-run", targets, spaces, 0, 0);
        } else {
            say("eb-local: dry run, nothing removed ({d} item(s), {d} workspace(s))", .{ targets.len, spaces.len });
        }
        return 0;
    }
    if (targets.len > 0 and trash != .rtrash and !o.delete) {
        notTrashed(s);
        if (json and !emitCleanJson(a, p.prefix, false, "refused", targets, spaces, 0, 0)) return unlisted("removed");
        forgetGoneRoots(plan);
        return 1;
    }
    // With `--json` the document is the list. It says what clean is about to
    // remove, so it is written, and has reached standard output, before the
    // first removal; a removal that then fails is a warning and exit status 1.
    if (json) {
        const planned = if (targets.len == 0) "workspaces-only" else if (trash == .rtrash) "trashed" else "deleted";
        if (!emitCleanJson(a, p.prefix, false, planned, targets, spaces, targets.len, spaces.len)) return unlisted("removed");
    }
    forgetGoneRoots(plan);
    // The list is out. Only now does clean hold the prefix lock, which makes
    // `.eb-local/.lock`, and check that the lock did not wait through a change
    // to what it listed.
    var prefix_lock: ?sys.fd_t = null;
    defer {
        if (prefix_lock) |fd| storage.clearLockHolder(fd);
        storage.releaseLockAfterError(&prefix_lock);
    }
    if (o.logs or o.sources) {
        const eb_local_dir = std.fs.path.join(a, &.{ p.prefix, ".eb-local" }) catch oom();
        if (fsx.statAt(fsx.cwd, eb_local_dir, false)) |st| {
            if (st.isDir()) prefix_lock = acquirePrefixLock(c, p.prefix);
        } else |_| {}
    }
    if (!plan.holds(cleanPlan(c, o, d, roots.items, aged_before))) {
        warn("what clean listed changed while it waited for the prefix lock; nothing was removed. Run it again.", .{});
        return 1;
    }
    // Build workspaces are disposable scratch; they are deleted, not trashed.
    var removed_ws: usize = 0;
    for (spaces) |w| {
        if (storage.removeTree(a, w)) |_| {
            removed_ws += 1;
        } else |e| warn("cannot remove {s} ({s})", .{ w, storage.describeError(e) });
    }
    for (roots.items) |record| if (record.dir_fd) |dir| {
        if (!rootHasOwnWorkspace(c, record.path)) sys.unlinkat(dir, record.name, 0) catch {};
    };
    var removed_items: usize = 0;
    if (targets.len > 0) {
        if (trash == .rtrash) {
            // EasyBuild reprod directories and sealed trees may be read-only;
            // rtrash needs directories writable to move them into the trash
            // and later empty it, just as uninstall does.
            for (targets) |t| if (t.dir) makeWritable(c, t.path, 0);
            var argv: std.ArrayList([]const u8) = .empty;
            argv.appendSlice(a, &.{ rtrash.?, "put" }) catch oom();
            for (targets) |t| if (t.dir) {
                argv.append(a, "-r") catch oom();
                break;
            };
            argv.append(a, "--") catch oom();
            for (targets) |t| argv.append(a, t.path) catch oom();
            const run = runAttached(a, argv.items, c.envp);
            switch (run) {
                .exit => |rc| if (rc != 0) die("rtrash put exited {d}", .{rc}),
                .signal => return stop(run),
                .unreaped => return 1,
            }
            removed_items = targets.len;
        } else {
            for (targets) |t| {
                if (t.dir) {
                    if (storage.removeTree(a, t.path)) |_| {
                        removed_items += 1;
                    } else |e| warn("cannot remove {s} ({s})", .{ t.path, storage.describeError(e) });
                } else {
                    if (sys.unlinkat(fsx.cwd, t.path, 0)) |_| {
                        removed_items += 1;
                    } else |e| warn("cannot remove {s} ({s})", .{ t.path, storage.describeError(e) });
                }
            }
        }
        for ([_][]const u8{ d.logs, d.sources }) |dir| {
            const st = fsx.statAt(fsx.cwd, dir, false) catch continue;
            removeEmptyDirs(c, dir, st.dev, 0);
        }
    }
    // Nothing is left to change, so no report below can stop a later step.
    if (!json) {
        if (spaces.len > 0) say("eb-local: removed {d} build workspace(s)", .{removed_ws});
        if (targets.len > 0 and trash == .rtrash) {
            say("eb-local: moved {d} item(s) to the trash (rtrash list, rtrash restore)", .{targets.len});
        } else if (targets.len > 0) {
            say("eb-local: deleted {d} item(s)", .{removed_items});
        }
    }
    const code: u8 = if (removed_ws < spaces.len or removed_items < targets.len) 1 else 0;
    if (prefix_lock) |fd| storage.clearLockHolder(fd);
    return endLock(code, &prefix_lock, prefixLockPath(c, p.prefix));
}

// ---- build ----------------------------------------------------------------

const lmod_init =
    \\if ! type module >/dev/null 2>&1; then
    \\    if [ -n "${ZSH_VERSION-}" ]; then
    \\        eb_local_shell=zsh
    \\    elif [ -n "${BASH_VERSION-}" ]; then
    \\        eb_local_shell=bash
    \\    else
    \\        eb_local_shell=sh
    \\    fi
    \\    eb_local_profile_init=
    \\    if [ "$eb_local_shell" = bash ]; then
    \\        eb_local_profile_init=/etc/profile.d/lmod.sh
    \\    fi
    \\    # One path segment. A slash or `..` would source a file outside the repository.
    \\    # The letters are spelled out. A range follows the caller locale and would keep a version Zig refuses.
    \\    eb_local_eessi_ver=${EESSI_VERSION:-2026.06}
    \\    case "$eb_local_eessi_ver" in
    \\        *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]*|*..*|.*) eb_local_eessi_ver= ;;
    \\    esac
    \\    case "${EESSI_CVMFS_REPO-}" in
    \\        *..*) eb_local_eessi_ver= ;;
    \\    esac
    \\    eb_local_eessi_init=
    \\    if [ -n "$eb_local_eessi_ver" ]; then
    \\        eb_local_eessi_init="${EESSI_CVMFS_REPO:-/cvmfs/software.eessi.io}/versions/${eb_local_eessi_ver}/init/lmod/$eb_local_shell"
    \\    fi
    \\    # An explicit LMOD_PKG is the init the caller named. When it is unset, the
    \\    # repository init comes before the host default, which does not know that
    \\    # repository and would hide it. A package path with `..` is not sourced.
    \\    eb_local_pkg=${LMOD_PKG-}
    \\    case $eb_local_pkg in
    \\        *'
    \\'*|*..*) eb_local_pkg= ;;
    \\    esac
    \\    eb_local_host_init="${eb_local_pkg:-/usr/share/lmod/lmod}/init/$eb_local_shell"
    \\    if [ -n "$eb_local_pkg" ]; then
    \\        eb_local_first="$eb_local_host_init"
    \\        eb_local_second="$eb_local_eessi_init"
    \\    else
    \\        eb_local_first="$eb_local_eessi_init"
    \\        eb_local_second="$eb_local_host_init"
    \\    fi
    \\    for eb_local_init in "$eb_local_first" "$eb_local_second" "$eb_local_profile_init"; do
    \\        # shellcheck source=/dev/null
    \\        if [ -n "$eb_local_init" ] && [ -f "$eb_local_init" ] && [ -r "$eb_local_init" ]; then
    \\            . "$eb_local_init" >/dev/null || :
    \\            type module >/dev/null 2>&1 && break
    \\        fi
    \\    done
    \\    unset eb_local_init eb_local_profile_init eb_local_shell eb_local_eessi_ver eb_local_eessi_init \
    \\        eb_local_pkg eb_local_host_init eb_local_first eb_local_second
    \\fi
    \\
;

/// The dev shell's calls to `__dev-lang`: the foreign-prefix scrub before the
/// language defaults when `build.clear_foreign_prefixes` is on, and the cabal
/// config after them when a GHC module is loaded.
fn devLangLines(a: Allocator, s: config.Settings, install_prefix: []const u8, out: *std.ArrayList(u8)) void {
    var exe_buf: [sys.path_max]u8 = undefined;
    const exe = q(a, selfExe(&exe_buf) orelse tool);
    if (s.clear_foreign_prefixes.value) {
        var args: std.ArrayList(u8) = .empty;
        args.appendSlice(a, q(a, install_prefix)) catch oom();
        for (s.approved_prefixes.value) |one| args.appendSlice(a, str(a, " {s}", .{q(a, one)})) catch oom();
        appendShell(a, out, str(a, "local _eb_local_scrub\n_eb_local_scrub=$({s} __dev-lang scrub {s}) || return $?\neval \"${{_eb_local_scrub}}\"\nunset _eb_local_scrub\n", .{ exe, args.items }));
    }
    appendShell(a, out, dev_lang_dirs);
    appendShell(a, out, str(a, "if [ -n \"${{EBROOTGHC-}}\" ] && [ -z \"${{CABAL_CONFIG+x}}\" ]; then\n    local _eb_local_cabal\n    _eb_local_cabal=$({s} __dev-lang cabal) || return $?\n    eval \"${{_eb_local_cabal}}\"\n    unset _eb_local_cabal\nfi\n", .{exe}));
}

const dev_lang_dirs =
    \\# A prefix that is a path list, or that contains a newline, would add a
    \\# directory the caller did not name. Skip the exports. Do not return: these
    \\# lines run inside eb_local_apply, and a return would leave the rest of that
    \\# function unrun.
    \\eb_local_dev_prefix_ok=1
    \\case ${EB_LOCAL_DEV_PREFIX-} in
    \\  *:*) eb_local_dev_prefix_ok= ;;
    \\esac
    \\case ${EB_LOCAL_DEV_PREFIX-} in
    \\  *'
    \\'*) eb_local_dev_prefix_ok= ;;
    \\esac
    \\if [ -n "${eb_local_dev_prefix_ok}" ]; then
    \\# A caller who set either variable, even to empty, keeps that value.
    \\# ${name+x} and ${name-} do not trip nounset when the variable is unset.
    \\if [ -z "${JULIA_DEPOT_PATH+x}" ] && [ -n "${EB_LOCAL_DEV_PREFIX-}" ]; then
    \\  # A trailing colon keeps Julia's bundled depots after this one.
    \\  export JULIA_DEPOT_PATH="${EB_LOCAL_DEV_PREFIX}/julia:"
    \\fi
    \\if [ -z "${R_LIBS_USER+x}" ] && [ -n "${EB_LOCAL_DEV_PREFIX-}" ]; then
    \\  # R expands %p to its platform and %v to major.minor, its own library layout.
    \\  export R_LIBS_USER="${EB_LOCAL_DEV_PREFIX}/R/%p-library/%v"
    \\fi
    \\if [ -z "${PYTHONUSERBASE+x}" ] && [ -n "${EB_LOCAL_DEV_PREFIX-}" ]; then
    \\  # pip's user install writes under this directory, per Python version.
    \\  export PYTHONUSERBASE="${EB_LOCAL_DEV_PREFIX}/python"
    \\fi
    \\if [ -n "${EB_LOCAL_DEV_GO_PREFIX-}" ]; then
    \\  case ${GOPATH-} in "${EB_LOCAL_DEV_GO_PREFIX}/go") unset GOPATH ;; esac
    \\  case ${GOMODCACHE-} in "${EB_LOCAL_DEV_GO_PREFIX}/go/pkg/mod") unset GOMODCACHE ;; esac
    \\fi
    \\if [ -n "${EB_LOCAL_DEV_PREFIX-}" ]; then
    \\  if [ -z "${GOPATH+x}" ] && [ -z "${GOMODCACHE+x}" ]; then
    \\    GOPATH="${EB_LOCAL_DEV_PREFIX}/go"
    \\    GOMODCACHE="${GOPATH}/pkg/mod"
    \\  elif [ -z "${GOPATH+x}" ]; then
    \\    case ${GOMODCACHE} in
    \\      ?*/pkg/mod) GOPATH=${GOMODCACHE%/pkg/mod} ;;
    \\      *) GOPATH="${EB_LOCAL_DEV_PREFIX}/go" ;;
    \\    esac
    \\  elif [ -z "${GOMODCACHE+x}" ] && [ -n "${GOPATH%%:*}" ]; then
    \\    GOMODCACHE="${GOPATH%%:*}/pkg/mod"
    \\  fi
    \\  export GOPATH
    \\  if [ -n "${GOMODCACHE+x}" ]; then export GOMODCACHE; fi
    \\  export EB_LOCAL_DEV_GO_PREFIX="${EB_LOCAL_DEV_PREFIX}"
    \\fi
    \\fi
    \\unset eb_local_dev_prefix_ok
    \\# These do not name a directory under the dev prefix, so a path-list prefix still sets them.
    \\if [ -z "${PYTHONNOUSERSITE+x}" ]; then
    \\  export PYTHONNOUSERSITE=1
    \\fi
    \\if [ -z "${UV_PYTHON_PREFERENCE+x}" ]; then
    \\  export UV_PYTHON_PREFERENCE=only-system
    \\fi
    \\if [ -z "${UV_PYTHON_DOWNLOADS+x}" ]; then
    \\  export UV_PYTHON_DOWNLOADS=never
    \\fi
    \\if [ -z "${npm_package_config_node_gyp_nodedir+x}" ] && [ -n "${EBROOTNODEJS-}" ]; then
    \\  export npm_package_config_node_gyp_nodedir="${EBROOTNODEJS}"
    \\fi
;

test "language guards stay outside the dev prefix check" {
    const at = std.mem.indexOf(u8, dev_lang_dirs, "unset eb_local_dev_prefix_ok") orelse return error.TestUnexpectedResult;
    const head = dev_lang_dirs[0..at];
    const tail = dev_lang_dirs[at..];
    try std.testing.expect(std.mem.indexOf(u8, head, "export PYTHONNOUSERSITE=1") == null);
    try std.testing.expect(std.mem.indexOf(u8, head, "JULIA_DEPOT_PATH") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "export PYTHONNOUSERSITE=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "export UV_PYTHON_PREFERENCE=only-system") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "export UV_PYTHON_DOWNLOADS=never") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "npm_package_config_node_gyp_nodedir=\"${EBROOTNODEJS}\"") != null);
}

const eessi_modules =
    \\if ! module is-avail "$eb_local_stack" >/dev/null 2>&1 &&
    \\    [ -d "${EESSI_CVMFS_REPO:-/cvmfs/software.eessi.io}/init/modules" ]; then
    \\    module use "${EESSI_CVMFS_REPO:-/cvmfs/software.eessi.io}/init/modules" || :
    \\fi
    \\
;

/// The order `locateLmod` tries.
/// The EESSI entry follows the rules of `launcher.eessiInitOf`, so a refused repository or version is an empty string.
/// Doctor names the first readable file in this order whose shell defines `module` and from which the build launcher can run Lmod.
/// A usable `LMOD_PKG` puts the package init ahead of EESSI's init, and
/// an unset, empty or `..` `LMOD_PKG`, or one with a newline, puts EESSI's init first.
fn lmodInits(a: Allocator, env: *const std.process.Environ.Map) [3][]const u8 {
    const raw = env.get("LMOD_PKG") orelse "";
    const named = raw.len > 0 and std.mem.indexOf(u8, raw, "..") == null and std.mem.indexOfScalar(u8, raw, '\n') == null;
    const host = std.fs.path.join(a, &.{ if (named) raw else "/usr/share/lmod/lmod", "init", "bash" }) catch oom();
    const eessi = launcher.eessiInitOf(a, env.get("EESSI_CVMFS_REPO"), env.get("EESSI_VERSION"));
    if (named) return .{ host, eessi, "/etc/profile.d/lmod.sh" };
    return .{ eessi, host, "/etc/profile.d/lmod.sh" };
}

/// Whether a directory on `modulepath` holds the module `name`: a Lua file,
/// a Tcl file, or for a name without a version, a directory of versions.
fn onModulePath(a: Allocator, modulepath: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, modulepath, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const file = std.fs.path.join(a, &.{ dir, name }) catch oom();
        const lua = std.fmt.allocPrint(a, "{s}.lua", .{file}) catch oom();
        for ([_][]const u8{ lua, file }) |path| if (fsx.statAt(fsx.cwd, path, true)) |_| return true else |_| {};
    }
    return false;
}

fn readable(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    if (!st.isReg()) return false;
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, path) catch return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, zp.ptr, linux.R_OK, 0)) == .SUCCESS;
}

/// Whether `file` defines Lmod's module command.
fn initDefinesModule(c: Ctx, env: *const std.process.Environ.Map, file: []const u8) bool {
    return launcher.probeInit(c.a, env, file);
}

fn variantBlock(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "perf")) return variant_perf;
    if (std.mem.eql(u8, name, "debug")) return variant_debug;
    return null;
}

const variant_perf =
    \\# eb-local --variant perf: debug symbols and frame pointers for profilers.
    \\local_variant_flags = '-fno-omit-frame-pointer -mno-omit-leaf-frame-pointer'
    \\if toolchain['name'].lower() != 'system':
    \\    toolchainopts = dict(locals().get('toolchainopts') or {})
    \\    toolchainopts['debug'] = True
    \\    for local_key in ('extra_cflags', 'extra_cxxflags', 'extra_fflags', 'extra_fcflags', 'extra_f90flags'):
    \\        toolchainopts[local_key] = ' '.join(x for x in (toolchainopts.get(local_key), local_variant_flags) if x)
    \\versionsuffix = (locals().get('versionsuffix') or '') + '-perf'
;

const variant_debug =
    \\# eb-local --variant debug: no optimisation and debug symbols, for debuggers and valgrind.
    \\if toolchain['name'].lower() != 'system':
    \\    toolchainopts = dict(locals().get('toolchainopts') or {})
    \\    toolchainopts['debug'] = True
    \\    toolchainopts['noopt'] = True
    \\versionsuffix = (locals().get('versionsuffix') or '') + '-debug'
;

/// What a bash that a build starts would act on first: bash runs BASH_ENV,
/// and SHELLOPTS=xtrace prints the commands into the job log.
const shell_startup = [_][]const u8{ "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS" };

/// Host loader settings, which select libraries ahead of the toolchain's
/// RPATH.
const host_loader = [_][]const u8{ "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT" };

/// Whether `value`, an LD_PRELOAD list split on ':' or ' ', names only
/// XALT's libxalt_init.so: the usage tracker sites preload for every
/// login. A build leaves it out like any preload, without a warning.
fn onlyXalt(value: []const u8) bool {
    var seen = false;
    var it = std.mem.tokenizeAny(u8, value, ": ");
    while (it.next()) |entry| {
        if (!std.mem.startsWith(u8, std.fs.path.basename(entry), "libxalt_init.")) return false;
        seen = true;
    }
    return seen;
}

/// The variables a build sets for the Zig launcher: build and temporary space in
/// the workspace `work`, sources and logs beside the install.
fn buildVariables(a: Allocator, work: []const u8, d: Durable) [11][2][]const u8 {
    const tmp = std.fs.path.join(a, &.{ work, "tmp" }) catch oom();
    return .{
        .{ "WORKING_DIR", std.fs.path.join(a, &.{ work, "source-index" }) catch oom() },
        .{ "TMPDIR", tmp },
        .{ "TMP", tmp },
        .{ "TEMP", tmp },
        .{ "EASYBUILD_BUILDPATH", std.fs.path.join(a, &.{ work, "build" }) catch oom() },
        .{ "EASYBUILD_TMPDIR", tmp },
        .{ "XDG_CACHE_HOME", std.fs.path.join(a, &.{ work, "cache" }) catch oom() },
        .{ "CARGO_HOME", std.fs.path.join(a, &.{ work, "cargo" }) catch oom() },
        .{ "EASYBUILD_SOURCEPATH", d.sources },
        .{ "EASYBUILD_TMP_LOGDIR", d.logs },
        .{ "LMOD_EXACT_MATCH", "no" },
    };
}

fn buildUmask(p: Place) u32 {
    return if (configuredInstall(p).mode == .project) 0o002 else 0o077;
}

/// The command a build runs: this program's Zig launcher, with the stack,
/// the extension, the install variable, the prefix and the mode as its first
/// five arguments, and eb's after them.
fn buildCommand(a: Allocator, c: Ctx, s: config.Settings, p: Place, args: []const []const u8) []const []const u8 {
    _ = c;
    const self = planCheckPath(a) orelse "eb-local";
    const install = configuredInstall(p);
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(a, &.{
        self,                   "__build-launch",
        s.stack_module.value,   s.extend_module.value,
        install.variable(),     install.prefix,
        @tagName(install.mode),
    }) catch oom();
    argv.appendSlice(a, args) catch oom();
    return argv.items;
}

// ---- --cpu-target ---------------------------------------------------------

/// The route chosen for a `--cpu-target` build.
const MaskPlan = struct {
    subdir: []const u8,
    route: cpumask.Route,
    profile: ?cpumask.Profile,
    /// Pass `--allow-archspec-mismatch` to `__vm-run` and the preflight.
    allow_archspec: bool = false,
};

/// The words that run COMMAND in a virtual machine presenting `subdir`: this
/// program's `__vm-run` helper with the route as its mode.
fn vmPrefix(a: Allocator, self_exe: []const u8, route: cpumask.Route, subdir: []const u8, allow_archspec: bool) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    out.appendSlice(a, &.{ self_exe, "__vm-run", "--mode", @tagName(route), "--cpu-target", subdir }) catch oom();
    if (allow_archspec) out.append(a, "--allow-archspec-mismatch") catch oom();
    out.append(a, "--") catch oom();
    return out.items;
}

/// What a build says when `__vm-run` ends with one of its own statuses, or
/// null for any other status. 2 is a refused request, 125 a virtual machine
/// that did not run the command, 126 a guest CPU that did not read as the
/// target. A build command that exits with one of these is reported the same
/// way, because the helper's statuses and the command's share one range.
fn vmStatusMessage(a: Allocator, route: cpumask.Route, subdir: []const u8, code: u8) ?[]const u8 {
    return switch (code) {
        2 => str(a, "the {s} route refused the request for {s}; the line above says why", .{ @tagName(route), subdir }),
        125 => str(a, "the {s} route could not run the build for {s}: the virtual machine failed to start or reported no status; its console log is named above", .{ @tagName(route), subdir }),
        126 => str(a, "the {s} guest did not read as {s}, so the build command did not run{s}", .{
            @tagName(route),
            subdir,
            if (route == .tcg) "; if the line above is an archspec name under qemu-user, --mask-allow-archspec-mismatch accepts it" else "",
        }),
        else => null,
    };
}

test "vmPrefix names the helper, mode, target and the opt-in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = vmPrefix(a, "/bin/eb-local", .kvm, "x86_64/intel/icelake", false);
    const want_plain = [_][]const u8{ "/bin/eb-local", "__vm-run", "--mode", "kvm", "--cpu-target", "x86_64/intel/icelake", "--" };
    try std.testing.expectEqual(want_plain.len, plain.len);
    for (want_plain, plain) |w, g| try std.testing.expectEqualStrings(w, g);
    const opt = vmPrefix(a, "/bin/eb-local", .tcg, "aarch64/neoverse_n1", true);
    const want_opt = [_][]const u8{ "/bin/eb-local", "__vm-run", "--mode", "tcg", "--cpu-target", "aarch64/neoverse_n1", "--allow-archspec-mismatch", "--" };
    try std.testing.expectEqual(want_opt.len, opt.len);
    for (want_opt, opt) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "vmStatusMessage maps the helper's own statuses and passes others" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(vmStatusMessage(a, .kvm, "x86_64/amd/zen4", 2) != null);
    try std.testing.expect(vmStatusMessage(a, .kvm, "x86_64/amd/zen4", 125) != null);
    const m126 = vmStatusMessage(a, .tcg, "aarch64/neoverse_n1", 126).?;
    try std.testing.expect(std.mem.indexOf(u8, m126, "--mask-allow-archspec-mismatch") != null);
    try std.testing.expect(std.mem.indexOf(u8, vmStatusMessage(a, .kvm, "x86_64/amd/zen4", 126).?, "--mask-allow-archspec-mismatch") == null);
    try std.testing.expect(vmStatusMessage(a, .kvm, "x86_64/amd/zen4", 0) == null);
    try std.testing.expect(vmStatusMessage(a, .kvm, "x86_64/amd/zen4", 1) == null);
}

/// Whether this binary has the `__vm-run` helper the kvm and tcg routes call.
/// The helper is dispatched before argument parsing and is not a `Command`, so
/// it is present whenever `vm.zig` is part of this program.
fn vmHelperKnown() bool {
    return @hasDecl(vm, "run");
}

test "the build that includes vm.zig offers the kvm and tcg routes" {
    try std.testing.expect(vmHelperKnown());
}

/// Whether this binary has the `audit-isa` command the audit step calls.
fn auditKnown() bool {
    return subcommand("audit-isa") != null;
}

/// The EESSI subdirectory this host detects, from the archdetect script of
/// the EESSI version the build uses, or null when it cannot run.
fn hostSubdir(c: Ctx) ?[]const u8 {
    const repo = nonEmpty(c.env.get("EESSI_CVMFS_REPO")) orelse "/cvmfs/software.eessi.io";
    const ver = nonEmpty(c.env.get("EESSI_VERSION")) orelse "2026.06";
    const script = str(c.a, "{s}/versions/{s}/init/eessi_archdetect.sh", .{ repo, ver });
    if (!exists(script)) return null;
    const bash = (proc.which(c.a, "bash", c.env.get("PATH") orelse "/usr/bin:/bin") catch null) orelse return null;
    const r = proc.run(c.a, bash, &.{ bash, "--noprofile", "--norc", script, "cpupath" }, c.envp, .{ .stdout_limit = 4096, .timeout_ms = 60_000 }) catch return null;
    if (r.term.code() != 0) return null;
    const out = std.mem.trim(u8, r.stdout, " \t\r\n");
    return c.a.dupe(u8, out[0 .. std.mem.indexOfScalar(u8, out, ':') orelse out.len]) catch oom();
}

/// The route for `--cpu-target`, or the reason there is none.
fn maskDecide(c: Ctx, g: Global, want_audit: bool) MaskPlan {
    const text = g.cpu_target.?;
    const subdir = switch (cpumask.resolveTarget(c.a, text)) {
        .subdir => |sd| sd,
        .refused => |m| die("--cpu-target {s}: {s}", .{ text, m }),
    };
    if (want_audit and !g.no_audit and !auditKnown())
        die("--cpu-target audits the installed tree with `eb-local audit-isa`, which this build of eb-local does not have; nothing was built. Give --no-audit to build without the audit.", .{});
    const profile = cpumask.findProfile(cpumask.builtinProfiles(c.a), subdir);
    const host = cpumask.readHost(c.a, hostSubdir(c), vmHelperKnown()) orelse die("--cpu-target works on x86_64 and aarch64 machines only", .{});
    return switch (cpumask.choose(c.a, g.mask, subdir, profile, host)) {
        .route => |r| blk: {
            if (g.mask_allow_archspec and r != .kvm and r != .tcg)
                die("--mask-allow-archspec-mismatch applies to the kvm and tcg routes; {s} builds with the {s} route", .{ subdir, @tagName(r) });
            break :blk .{ .subdir = subdir, .route = r, .profile = profile, .allow_archspec = g.mask_allow_archspec };
        },
        .refuse => |m| die("--cpu-target {s}: {s}; nothing was built.", .{ subdir, m }),
    };
}

/// What a masked build adds to its command and environment.
const Masked = struct {
    vars: []const [2][]const u8,
    /// The words in front of the build command.
    prefix: []const []const u8,
};

/// Make the files `plan` needs in `dir` and the command words and variables
/// that apply them, or the reason they cannot be made.
fn maskMaterialize(c: Ctx, plan: MaskPlan, dir: []const u8) union(enum) { ok: Masked, failed: []const u8 } {
    const a = c.a;
    common.atomic.makedirs(dir) catch |e| return .{ .failed = str(a, "cannot create {s} ({s})", .{ dir, sys.describe(e) }) };
    var exe_buf: [sys.path_max]u8 = undefined;
    const self_exe = a.dupe(u8, selfExe(&exe_buf) orelse return .{ .failed = "cannot find this program's own path" }) catch oom();
    const hooks = str(a, "{s}/eb_local_hooks.py", .{dir});
    if (!cpumask.writeFile(a, hooks, cpumask.hooks_py, 0o644)) return .{ .failed = str(a, "cannot write {s}", .{hooks}) };
    var libs: cpumask.Libs = .{ .preload = "", .probe = "", .dir = "" };
    var rules_path: []const u8 = "";
    var prefix: []const []const u8 = &.{};
    if (plan.route == .kvm or plan.route == .tcg) {
        prefix = vmPrefix(a, self_exe, plan.route, plan.subdir, plan.allow_archspec);
    }
    if (plan.route == .cpuid) {
        const profile = plan.profile.?;
        const cache = rpath.cacheHome(a, c.env) catch return .{ .failed = "the cpuid route keeps its compiled library under $XDG_CACHE_HOME or $HOME/.cache, and neither is set" };
        var why: []const u8 = "";
        libs = cpumask.ensureLibs(a, c.envp, c.env.get("PATH") orelse "/usr/bin:/bin", cache, &why) orelse return .{ .failed = why };
        const host_text = cpumask.readFile(a, "/proc/cpuinfo", 4 << 20) orelse return .{ .failed = "cannot read /proc/cpuinfo" };
        const fake = str(a, "{s}/cpuinfo", .{dir});
        if (!cpumask.writeFile(a, fake, cpumask.maskedCpuinfo(a, profile, host_text), 0o644)) return .{ .failed = str(a, "cannot write {s}", .{fake}) };
        if (profile.arch == .x86_64) {
            rules_path = str(a, "{s}/rules", .{dir});
            if (!cpumask.writeFile(a, rules_path, cpumask.rulesFile(a, profile), 0o644)) return .{ .failed = str(a, "cannot write {s}", .{rules_path}) };
        }
        prefix = cpumask.namespaceWords(a, self_exe, fake);
    }
    const vars = cpumask.maskVariables(a, plan.profile orelse .{ .subdir = plan.subdir, .arch = cpumask.archOf(plan.subdir) orelse .x86_64 }, libs, rules_path, hooks, self_exe, plan.route, plan.allow_archspec);
    return .{ .ok = .{ .vars = vars, .prefix = prefix } };
}

/// The profile a preflight in a virtual machine uses for a target that has no
/// cpuid profile (neoverse_v1, a64fx): the names the guest checks come from the
/// `__vm-run` target table. `gcc_seen` is what `gcc -mcpu=native` printed; the
/// table lists alternatives for a CPU GCC names more than one way, and the one
/// seen is the one compared.
fn vmOnlyProfile(subdir: []const u8, route: cpumask.Route, gcc_seen: []const u8) ?cpumask.Profile {
    if (route != .kvm and route != .tcg) return null;
    const t = vm.find(subdir) orelse return null;
    const seen = std.mem.trim(u8, gcc_seen, " \t\r\n");
    const seen_cpu = seen[0 .. std.mem.indexOfScalar(u8, seen, '+') orelse seen.len];
    var pick: []const u8 = t.gcc[0 .. std.mem.indexOfScalar(u8, t.gcc, ' ') orelse t.gcc.len];
    var alts = std.mem.tokenizeScalar(u8, t.gcc, ' ');
    while (alts.next()) |alt| if (std.mem.eql(u8, alt, seen_cpu) or std.mem.eql(u8, alt, seen)) {
        pick = alt;
    };
    return .{
        .subdir = t.name,
        .arch = switch (t.arch) {
            .x86_64 => .x86_64,
            .aarch64 => .aarch64,
        },
        .vendor = t.vendor,
        .gcc_march = pick,
        .gcc_cpu = pick,
    };
}

test "a virtual machine preflight has a profile for a target that has no cpuid profile" {
    const v1 = vmOnlyProfile("aarch64/neoverse_v1", .tcg, "neoverse-v1+sm4+crc") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("neoverse-v1", v1.gcc_cpu);
    try std.testing.expect(v1.arch == .aarch64);
    const fx = vmOnlyProfile("aarch64/a64fx", .tcg, "a64fx+crc+crypto") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("a64fx", fx.gcc_cpu);
    try std.testing.expectEqualStrings("0x46", fx.vendor);
    try std.testing.expect(vmOnlyProfile("aarch64/a64fx", .cpuid, "a64fx") == null);
    try std.testing.expect(vmOnlyProfile("x86_64/amd/zen9", .kvm, "") == null);
}

/// `__mask-preflight TARGET ROUTE DEVFD ARCHDETECT ARCHSPEC GCC PROBE`: what the
/// build saw inside the mask, checked against the target. Prints one
/// line per check and exits 1 when any fails.
fn cmdMaskPreflight(c: Ctx, args: []const []const u8) u8 {
    if (args.len != 7 and args.len != 8) die("__mask-preflight takes TARGET ROUTE DEVFD ARCHDETECT ARCHSPEC GCC PROBE [allow-archspec]", .{});
    const a = c.a;
    const target = args[0];
    const route = std.meta.stringToEnum(cpumask.Route, args[1]) orelse die("__mask-preflight: unknown route {s}", .{args[1]});
    const profile = cpumask.findProfile(cpumask.builtinProfiles(a), target) orelse
        vmOnlyProfile(target, route, args[5]) orelse die("no mask profile for {s}", .{target});
    var obs: cpumask.Observed = .{ .devfd = std.mem.eql(u8, args[2], "yes"), .archspec_allowed = args.len == 8 and std.mem.eql(u8, args[7], "allow-archspec") };
    if (args[3].len > 0) obs.archdetect = args[3];
    if (args[4].len > 0) obs.archspec = std.mem.trim(u8, args[4], " \t\r\n");
    if (args[5].len > 0) obs.gcc = std.mem.trim(u8, args[5], " \t\r\n");
    var it = std.mem.tokenizeAny(u8, args[6], " \t\r\n");
    while (it.next()) |tok| {
        const eq = std.mem.indexOfScalar(u8, tok, '=') orelse continue;
        if (std.mem.eql(u8, tok[0..eq], "vendor")) obs.vendor = tok[eq + 1 ..];
        if (std.mem.eql(u8, tok[0..eq], "faulting")) obs.faulting = std.mem.eql(u8, tok[eq + 1 ..], "on");
    }
    const findings = cpumask.preflight(a, profile, route, obs);
    for (findings) |f| {
        if (f.ok) say("eb-local: preflight ok: {s}", .{f.text}) else say("eb-local: preflight FAILED: {s}", .{f.text});
    }
    if (cpumask.refused(findings)) {
        cli.err("eb-local: the build does not see {s}; nothing was built.\n", .{target});
        return 1;
    }
    return 0;
}

/// `__mask-run [--cpu-target T] [--mask M] -- COMMAND...`: run COMMAND the way
/// a `--cpu-target` build runs eb, with the same view of the CPU and no build.
fn cmdMaskRun(c: Ctx, g: Global, args: []const []const u8) u8 {
    if (g.cpu_target == null) die("__mask-run needs --cpu-target", .{});
    if (args.len == 0) die("__mask-run needs a command after --", .{});
    const a = c.a;
    const plan = maskDecide(c, g, false);
    const tmp = nonEmpty(c.env.get("TMPDIR")) orelse "/tmp";
    const dir = fsx.mkdtemp(a, tmp, "eb-local-mask-") catch |e| die("cannot make a directory in {s} ({s})", .{ tmp, @errorName(e) });
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const masked = switch (maskMaterialize(c, plan, dir)) {
        .ok => |m| m,
        .failed => |why| die("{s}", .{why}),
    };
    var env = c.env.clone(a) catch oom();
    for (masked.vars) |kv| env.put(kv[0], kv[1]) catch oom();
    const argv = std.mem.concat(a, []const u8, &.{ masked.prefix, args }) catch oom();
    const exe = if (argv[0].len > 0 and argv[0][0] == '/') argv[0] else (proc.which(a, argv[0], c.env.get("PATH") orelse "/usr/bin:/bin") catch null) orelse die("{s}: not found", .{argv[0]});
    const full = a.dupe([]const u8, argv) catch oom();
    full[0] = exe;
    return switch (runAttached(a, full, envpOf(a, &env))) {
        .exit => |code| code,
        .signal, .unreaped => 1,
    };
}

/// `doctor --cpu-target TARGET`: whether this machine can present TARGET, and
/// by which route.
/// True when no route builds the target here, or the route it would take
/// lacks a program.
fn reportCpuTarget(c: Ctx, text: []const u8, out: *std.ArrayList(u8), json_lines: ?*std.ArrayList(DoctorLine)) bool {
    const a = c.a;
    const path_env = c.env.get("PATH") orelse "";
    const host = cpumask.readHost(a, hostSubdir(c), vmHelperKnown()) orelse {
        note(a, out, json_lines, "warn", "--cpu-target works on x86_64 and aarch64 machines only", .{});
        return true;
    };
    note(a, out, json_lines, "info", "host: {s}, {s}, kernel {s}", .{ @tagName(host.arch), cpumask.hostModel(a), cpumask.kernelRelease(a) });
    if (host.subdir) |h| note(a, out, json_lines, "info", "EESSI detects this host as {s}", .{h}) else note(a, out, json_lines, "info", "the EESSI archdetect script was not found; the host's own target is not known", .{});
    if (host.arch == .x86_64) {
        if (host.faulting) {
            note(a, out, json_lines, "ok  ", "CPUID faulting is available: the cpuid route can present another x86_64 CPU", .{});
        } else note(a, out, json_lines, "info", "CPUID faulting is not available (AMD CPUs need Linux 6.17 or later); the cpuid route is out", .{});
    } else note(a, out, json_lines, "info", "aarch64 has no CPUID trap; the cpuid route masks getauxval and /proc/cpuinfo", .{});
    if (host.kvm) {
        note(a, out, json_lines, "ok  ", "/dev/kvm is usable: the kvm route can run a CPU model of this architecture", .{});
    } else note(a, out, json_lines, "info", "/dev/kvm is not usable by this user; the kvm route is out", .{});
    for ([_][]const u8{ "qemu-system-x86_64", "qemu-system-aarch64" }) |name| {
        if (proc.which(a, name, path_env) catch null) |exe| {
            note(a, out, json_lines, "ok  ", "{s}: {s}", .{ name, exe });
        } else note(a, out, json_lines, "info", "{s} is not on PATH; the kvm route on a host of that architecture needs it, there or in EB_LOCAL_QEMU_DIR", .{name});
    }
    for ([_][]const u8{ "x86_64", "aarch64" }) |arch_name| {
        if (vm.userEmulator(a, c.env, arch_name)) |exe| {
            note(a, out, json_lines, "ok  ", "qemu-{s} (user mode): {s}", .{ arch_name, exe });
        } else note(a, out, json_lines, "info", "no qemu-{s} or qemu-{s}-static; the tcg route to that architecture is out", .{ arch_name, arch_name });
    }
    for ([_][]const u8{ "cc", "unshare", "mount" }) |name| {
        if (proc.which(a, name, path_env) catch null) |exe| {
            note(a, out, json_lines, "ok  ", "{s}: {s}", .{ name, exe });
        } else note(a, out, json_lines, "warn", "{s} is not on PATH; the cpuid route needs it", .{name});
    }
    if (vmHelperKnown()) note(a, out, json_lines, "ok  ", "this eb-local has the virtual machine routes (__vm-run)", .{}) else note(a, out, json_lines, "info", "this eb-local has no __vm-run helper: the kvm and tcg routes refuse", .{});
    if (auditKnown()) note(a, out, json_lines, "ok  ", "this eb-local has audit-isa", .{}) else note(a, out, json_lines, "info", "this eb-local has no audit-isa: a --cpu-target build needs --no-audit", .{});
    const subdir = switch (cpumask.resolveTarget(a, text)) {
        .subdir => |sd| sd,
        .refused => |m| {
            note(a, out, json_lines, "warn", "{s}", .{m});
            return true;
        },
    };
    const profile = cpumask.findProfile(cpumask.builtinProfiles(a), subdir);
    if (profile != null) {
        note(a, out, json_lines, "ok  ", "a mask profile exists for {s}", .{subdir});
    } else note(a, out, json_lines, "info", "no mask profile exists for {s}; only the virtual machine routes can present it", .{subdir});
    switch (cpumask.choose(a, .auto, subdir, profile, host)) {
        .route => |r| {
            // The kvm route starts the QEMU system emulator of the host's
            // architecture; without it `__vm-run` refuses with status 2.
            const qemu_name = if (host.arch == .x86_64) "qemu-system-x86_64" else "qemu-system-aarch64";
            const qemu_dir = c.env.get("EB_LOCAL_QEMU_DIR") orelse "";
            const qemu_missing = qemu_dir.len == 0 and (proc.which(a, qemu_name, path_env) catch null) == null;
            const target_arch = if (std.mem.startsWith(u8, subdir, "aarch64/")) "aarch64" else "x86_64";
            if (r == .tcg and vm.userEmulator(a, c.env, target_arch) == null) {
                note(a, out, json_lines, "warn", "--mask auto takes the tcg route for {s}, and neither qemu-{s} nor qemu-{s}-static is on PATH or in EB_LOCAL_QEMU_DIR: a build refuses until one is", .{ subdir, target_arch, target_arch });
                return true;
            } else if (r == .kvm and qemu_missing) {
                note(a, out, json_lines, "warn", "--mask auto takes the kvm route for {s}, and {s} is not on PATH: a build refuses until it is, or until EB_LOCAL_QEMU_DIR names its directory", .{ subdir, qemu_name });
                return true;
            } else note(a, out, json_lines, "ok  ", "--mask auto builds {s} by the {s} route", .{ subdir, @tagName(r) });
            return false;
        },
        .refuse => |m| {
            note(a, out, json_lines, "warn", "{s} cannot be built here: {s}", .{ subdir, m });
            return true;
        },
    }
}

/// The software directories (NAME/VERSION) below the tree for `subdir` that
/// this build made, by the time their directories were created.
fn installedSince(c: Ctx, prefix: []const u8, subdir: ?[]const u8, started: i64) []const []const u8 {
    const a = c.a;
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    var trees: std.ArrayList([]const u8) = .empty;
    findTreesOn(c, std.fs.path.join(a, &.{ prefix, "versions" }) catch oom(), &trees, 0, false, &dent_buf);
    var out: std.ArrayList([]const u8) = .empty;
    for (trees.items) |tree| {
        if (subdir) |want| if (!std.mem.eql(u8, treeTarget(tree), want)) continue;
        const software = std.fs.path.join(a, &.{ tree, "software" }) catch oom();
        const sfd = fsx.openDir(fsx.cwd, software, false) catch continue;
        defer sys.close(sfd);
        var name_paths: std.ArrayList([]const u8) = .empty;
        defer name_paths.deinit(a);
        {
            var names = fsx.DirIter.initBorrowed(sfd, &dent_buf);
            while (names.next() catch null) |n| {
                if (n.name.len == 0 or n.name[0] == '.' or !isDirAt(sfd, n.name)) continue;
                const name_path = std.fs.path.join(a, &.{ software, a.dupe(u8, n.name) catch oom() }) catch oom();
                name_paths.append(a, name_path) catch oom();
            }
        }
        for (name_paths.items) |name_path| {
            const nfd = fsx.openDir(fsx.cwd, name_path, false) catch continue;
            defer sys.close(nfd);
            var vers = fsx.DirIter.initBorrowed(nfd, &dent_buf);
            while (vers.next() catch null) |v| {
                if (v.name.len == 0 or v.name[0] == '.' or !isDirAt(nfd, v.name)) continue;
                const vp = std.fs.path.join(a, &.{ name_path, a.dupe(u8, v.name) catch oom() }) catch oom();
                const st = fsx.statAt(fsx.cwd, vp, false) catch continue;
                // A forwarder is a link to a tree this build did not make.
                if (st.isLink()) continue;
                if (st.ctime.sec >= started - 1) out.append(a, vp) catch oom();
            }
        }
    }
    return out.items;
}

/// After a successful `--cpu-target` build: audit what it installed for
/// instructions the target lacks, and write the provenance record into each
/// installed directory. Returns false when the audit fails.
fn maskAfterBuild(c: Ctx, g: Global, plan: MaskPlan, prefix: []const u8, started: i64) bool {
    const a = c.a;
    const installed = installedSince(c, prefix, plan.subdir, started);
    var exe_buf: [sys.path_max]u8 = undefined;
    const self_exe = selfExe(&exe_buf) orelse "";
    var failed = false;
    const model = cpumask.hostModel(a);
    const kernel = cpumask.kernelRelease(a);
    if (installed.len == 0) warn("--cpu-target {s}: the build installed nothing new below {s}, so there is nothing to audit or record", .{ plan.subdir, prefix });
    for (installed) |dir| {
        var audit: []const u8 = "skipped";
        if (!g.no_audit) {
            say("eb-local: auditing {s} for instructions {s} lacks", .{ dir, plan.subdir });
            var argv: std.ArrayList([]const u8) = .empty;
            argv.appendSlice(a, &.{ self_exe, "audit-isa", dir, "--target", plan.subdir }) catch oom();
            if (g.audit_allow) |f| argv.appendSlice(a, &.{ "--also-allow", f }) catch oom();
            const rc = switch (runAttached(a, argv.items, c.envp)) {
                .exit => |code| code,
                .signal, .unreaped => 1,
            };
            audit = if (rc == 0) "pass" else "fail";
            if (rc != 0) {
                failed = true;
                cli.err("eb-local: the ISA audit of {s} for {s} failed\n", .{ dir, plan.subdir });
            }
        }
        const eb_dir = std.fs.path.join(a, &.{ dir, "easybuild" }) catch oom();
        if (!isDir(eb_dir)) continue;
        const text = cpumask.provenanceJson(a, .{
            .target = plan.subdir,
            .route = plan.route,
            .profile = if (plan.profile) |pr| pr.subdir else "",
            .host_cpu = model,
            .kernel = kernel,
            .version = version,
            .audit = audit,
        });
        // EasyBuild leaves an installation read-only; the record goes in and the mode goes back.
        const eb_fd = sys.openat(fsx.cwd, eb_dir, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch {
            warn("cannot open {s} to record the build mode; it is not a directory", .{eb_dir});
            continue;
        };
        defer sys.close(eb_fd);
        const old_mode: ?u32 = if (fsx.fstat(eb_fd)) |st| st.perm() else |_| null;
        if (old_mode) |m| if (linux.errno(linux.fchmod(eb_fd, @intCast(m | 0o200))) != .SUCCESS) {
            warn("cannot write the build-mode record in {s}", .{eb_dir});
            continue;
        };
        if (!cpumask.writeProvenance(a, eb_dir, text)) warn("cannot write the build-mode record in {s}", .{eb_dir});
        if (old_mode) |m| _ = linux.fchmod(eb_fd, @intCast(m));
    }
    return !failed;
}

/// A build runs the Zig launcher. The printed text is a shell replay of
/// that launcher, after the variables eb-local sets for it and a `set --`
/// line with its arguments, and the checks eb-local makes first as comments.
/// Nothing is created and nothing runs, so it also works outside an
/// allocation. $W stands for the workspace a build makes in the selected
/// local workspace root.
fn explainBuild(c: Ctx, s: config.Settings, g: Global, args: []const []const u8, mask_plan: ?MaskPlan) u8 {
    const a = c.a;
    const p = place(c, s);
    const install = configuredInstall(p);
    const d = durableDirs(c, p.prefix, "a build would stop here");
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "# eb-local --explain: a build runs the Zig launcher. The printed text is a shell replay of that launcher, with its environment and arguments. Nothing was created or run.\n") catch oom();
    out.print(a, "# Installs as a {s} install into {s} (prefix from {s}).\n", .{
        @tagName(install.mode), install.prefix, if (install.mode == .project) s.project.from else s.prefix.from,
    }) catch oom();
    if (localStorage(s, c, g)) {
        out.appendSlice(a, "# Checks first: a private workspace on this workstation's local disk,\n") catch oom();
    } else if (nonEmpty(c.env.get("SLURM_JOB_ID"))) |job| {
        out.print(a, "# Checks first: Slurm job {s}, its own node-local {s} mount under {s},\n", .{ job, s.node_local_fstype.value, s.node_local_root.value }) catch oom();
    } else {
        out.appendSlice(a, "# Checks first: a Slurm job (there is none here, so a build would stop now),\n") catch oom();
        if (s.allocation_hint.value.len > 0) out.print(a, "#   for example: {s}\n", .{s.allocation_hint.value}) catch oom();
        if (s.node_local_root.value.len > 0)
            out.print(a, "#   then its own node-local {s} mount under {s},\n", .{ s.node_local_fstype.value, s.node_local_root.value }) catch oom();
    }
    out.appendSlice(a, "#   and a prefix, sources and logs that are not on shared or node-local scratch.\n") catch oom();
    const jobs = batchLines(c, s, g, p, args);
    if (jobs.len > 0) {
        out.appendSlice(a, "# On each node type the site file lists in [build.node_types], the same build as a batch job:\n") catch oom();
        for (jobs) |line| out.print(a, "#   {s}\n", .{line}) catch oom();
    }
    out.appendSlice(a, "# W is a new private workspace eb-local makes there; it is removed after a good build.\n") catch oom();
    for (s.secrets.items) |sec| {
        if (config.buildGets(s, sec.name)) {
            out.print(a, "# {s} reaches eb's environment from {s}; logs are cleaned of it afterwards.\n", .{ sec.name, sec.source }) catch oom();
        } else {
            out.print(a, "# {s} stays out of eb's environment and is not read: build.secrets [{s}] does not name it.", .{ sec.name, s.build_secrets.from }) catch oom();
            if (config.withheldSource(s, sec)) |name| out.print(a, " {s}, the variable it comes from, stays out too.", .{name}) catch oom();
            out.append(a, '\n') catch oom();
        }
    }
    out.appendSlice(a, "# The Zig launcher gets this environment without the install variables and") catch oom();
    for (shell_startup ++ host_loader) |name| out.print(a, " {s}", .{name}) catch oom();
    if (s.clear_foreign_prefixes.value)
        out.appendSlice(a, ",\n# and, because build.clear_foreign_prefixes is set, without entries of PERL5LIB, PYTHONPATH, R_LIBS*, JULIA_LOAD_PATH, JULIA_DEPOT_PATH, NODE_PATH, CMAKE_PREFIX_PATH and PKG_CONFIG_PATH outside the approved prefixes, and without a compiler-wrapper, Cargo linker or Makevars variable that resolves outside them") catch oom();
    out.appendSlice(a, ",\n# and with these:\n") catch oom();
    for (buildVariables(a, "$W", d)) |kv| {
        if (std.mem.startsWith(u8, kv[1], "$W/")) {
            out.print(a, "export {s}=\"{s}\"\n", .{ kv[0], kv[1] }) catch oom();
        } else {
            out.print(a, "export {s}={s}\n", .{ kv[0], q(a, kv[1]) }) catch oom();
        }
    }
    for (s.eessi.items) |v| out.print(a, "export {s}={s}\n", .{ v.name, q(a, v.value) }) catch oom();
    if (s.site_toolchains.value.len > 0)
        out.print(a, "export EB_LOCAL_SITE_TOOLCHAINS={s}\n", .{q(a, config.toolchainsJson(a, s.site_toolchains.value) catch oom())}) catch oom();
    if (g.variant) |v| {
        out.print(a, "export EB_LOCAL_VARIANT={s}\n", .{q(a, v)}) catch oom();
        out.print(a, "export EB_LOCAL_VARIANT_BLOCK={s}\n", .{q(a, variantBlock(v).?)}) catch oom();
    }
    const fwd_filter = forwarderFilter(c, p, if (mask_plan) |m| m.subdir else nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR")));
    if (fwd_filter.add.len > 0) {
        out.print(a, "# {d} forwarded module(s) in the selected prefix: the Zig launcher sets EASYBUILD_RPATH_FILTER={s}\n", .{ fwd_filter.count, q(a, filterValue(c, fwd_filter)) }) catch oom();
        out.appendSlice(a, "# A value EESSI-extend or the caller sets is kept and extended, never replaced.\n") catch oom();
        out.print(a, "export EB_LOCAL_RPATH_FILTER_ADD={s}\n", .{q(a, fwd_filter.add)}) catch oom();
    }
    if (g.run_tool) |tool_path| out.print(a, "# A take over: in place of eb, the Zig launcher runs {s} with the arguments below, and makes no plan with eb -D.\nexport EB_LOCAL_RUN_TOOL={s}\n", .{ q(a, tool_path), q(a, tool_path) }) catch oom();
    if (planCheckPath(a)) |exe| out.print(a, "# The forwarder checks run `{s} __plan-check` on the plan of one eb -D run.\nexport EB_LOCAL_PLAN_CHECK={s}\n", .{ exe, q(a, exe) }) catch oom();
    if (forwardPolicy(c, s, p)) |fp| {
        out.print(a, "# forwarders.names [{s}] lists {d} entries and forwarders.missing is {s} [{s}]: before eb runs, the Zig launcher plans the build with eb -D\n", .{ s.forwarders_names.from, s.forwarders_names.value.len, fp.missing, s.forwarders_missing.from }) catch oom();
        out.appendSlice(a, "# and takes each module the plan marks x that the base provides for this CPU target, that a listed entry covers and that has no forwarder\n") catch oom();
        out.appendSlice(a, "# in this prefix or below it. With fail the build stops with status 2; with warn it prints the list on stderr and goes on.\n") catch oom();
        for (fp.pairs()) |kv| out.print(a, "export {s}={s}\n", .{ kv[0], q(a, kv[1]) }) catch oom();
    } else if (s.forwarders_names.value.len > 0) {
        out.print(a, "# forwarders.names [{s}] lists {d} entries and forwarders.missing is ignore [{s}]: no plan is made for it.\n", .{ s.forwarders_names.from, s.forwarders_names.value.len, s.forwarders_missing.from }) catch oom();
    }
    if (mask_plan) |m| {
        out.print(a, "# --cpu-target {s}: the {s} route", .{ m.subdir, @tagName(m.route) }) catch oom();
        switch (m.route) {
            .native => out.appendSlice(a, "; this host already is the target, so nothing is masked.\n") catch oom(),
            .cpuid => out.appendSlice(a, ".\n# The build runs in a user and mount namespace that keeps your uid, with a /proc/cpuinfo\n# of the target bound over the real one, and a preload library (compiled with this host's cc\n# on first use) that answers every CPUID as the target. Before eb starts, EESSI archdetect,\n# archspec, gcc -march=native and the CPUID vendor must all name the target.\n") catch oom(),
            .kvm, .tcg => out.print(a, ".\n# The build runs in a virtual machine: eb-local __vm-run --mode {s} --cpu-target {s} -- COMMAND...\n", .{ @tagName(m.route), m.subdir }) catch oom(),
        }
        out.print(a, "export EESSI_SOFTWARE_SUBDIR_OVERRIDE={s}\n", .{q(a, m.subdir)}) catch oom();
        out.print(a, "export EB_LOCAL_CPU_TARGET={s}\n", .{q(a, m.subdir)}) catch oom();
        if (!g.no_audit) {
            out.print(a, "# After a successful build: eb-local audit-isa DIR --target {s}", .{m.subdir}) catch oom();
            if (g.audit_allow) |f| out.print(a, " --also-allow {s}", .{q(a, f)}) catch oom();
            out.appendSlice(a, ", for each installed directory.\n") catch oom();
        }
        out.appendSlice(a, "# Each installed directory gets easybuild/eb-local-build-mode.json: route, profile, host CPU, kernel, eb-local version, audit result.\n") catch oom();
    }
    out.print(a, "umask {o:0>3}\n", .{buildUmask(p)}) catch oom();
    const argv = buildCommand(a, c, s, p, args);
    out.appendSlice(a, "# The build itself runs this program's Zig launcher. The shell replay below takes the same steps.\n#  ") catch oom();
    for (argv) |x| out.print(a, " {s}", .{qSingleLine(a, x)}) catch oom();
    const bash = (proc.which(a, "bash", c.env.get("PATH") orelse "/usr/bin:/bin") catch null) orelse "/bin/bash";
    out.print(a, "\n# The shell replay runs in a clean bash (no profile, no rc file):\n#   {s} --noprofile --norc -c \"$REPLAY\"", .{bash}) catch oom();
    out.print(a, " {s}", .{qSingleLine(a, "eb-local")}) catch oom();
    for (argv[2..]) |x| out.print(a, " {s}", .{qSingleLine(a, x)}) catch oom();
    out.appendSlice(a, "\n# where REPLAY is the shell replay after the next line.\nset --") catch oom();
    for (argv[2..]) |x| out.print(a, " {s}", .{qSingleLine(a, x)}) catch oom();
    out.append(a, '\n') catch oom();
    out.appendSlice(a, legacy_explain.build_head) catch oom();
    out.append(a, '\n') catch oom();
    out.appendSlice(a, installUnsetLines(a, installNames(a, c))) catch oom();
    out.appendSlice(a, legacy_explain.build_tail) catch oom();
    out.append(a, '\n') catch oom();
    return if (emit(out.items)) 0 else 1;
}

/// A test capacity, `BYTES:INODES`, or `BYTES:INODES:uncounted` for a file
/// system that reports no inode table.
fn capacityOverride(value: []const u8) ?storage.Capacity {
    const suffix = ":uncounted";
    const counted = !std.mem.endsWith(u8, value, suffix);
    const pair = if (counted) value else value[0 .. value.len - suffix.len];
    const split = std.mem.indexOfScalar(u8, pair, ':') orelse return null;
    return .{
        .bytes = std.fmt.parseInt(u64, pair[0..split], 10) catch return null,
        .inodes = std.fmt.parseInt(u64, pair[split + 1 ..], 10) catch return null,
        .inodes_counted = counted,
    };
}

fn prefixCapacityOverride(c: Ctx) ?storage.Capacity {
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_PREFIX_CAPACITY"))) |value| return capacityOverride(value);
    }
    return null;
}

fn prefixCapacity(c: Ctx, path: []const u8) ?storage.Capacity {
    return prefixCapacityOverride(c) orelse (storage.capacity(path) catch null);
}

/// The durable directories of a build, refused when a link leads them, or
/// the trees below the prefix, onto storage that does not outlive the job.
/// It makes nothing, so it runs before the prefix exists as well as after.
fn buildTrees(c: Ctx, refused: []const RefusedTree, prefix: []const u8) Durable {
    const d = durableDirs(c, prefix, "nothing was built");
    // The trees a build writes below the prefix must not lead onto refused
    // storage either, through a symbolic link made later.
    for ([_][]const u8{ "versions", ".eb-local" }) |sub| {
        const path = std.fs.path.join(c.a, &.{ prefix, sub }) catch oom();
        const resolved = storage.canonical(c.a, path, c.cwd) catch oom();
        for (refused) |t| if (storage.under(resolved, t.path))
            die("{s} leads to {s}, under {s}, {s}; nothing was built.\n  " ++ outlive ++ ": replace the symbolic link in {s} with a directory, or " ++ prefix_fix ++ ".", .{ path, resolved, t.path, t.what, path });
    }
    return d;
}

/// The program the Zig launcher calls for the forwarder checks: this one.
/// Null when its own path cannot be read; the launcher then refuses to go on.
fn planCheckPath(a: Allocator) ?[]const u8 {
    var buf: [sys.path_max]u8 = undefined;
    return a.dupe(u8, selfExe(&buf) orelse return null) catch oom();
}

const ForwardFilter = struct {
    /// Comma-separated regular expressions, "" when no forwarder needs one.
    add: []const u8,
    count: usize,
};

/// The run-path filter entries for the forwarders a build in the selected
/// prefix has below it: those of the selected layer and the layers under it,
/// for `cpu_target` (every target when null).
fn forwarderFilter(c: Ctx, p: Place, cpu_target: ?[]const u8) ForwardFilter {
    const st = providerStackFor(c, p, &.{}, null);
    const selected: providers.Layer = if (p.project) .project else .user;
    var keep: std.ArrayList(providers.Forwarder) = .empty;
    for (providers.listForwarders(c.a, st, cpu_target)) |f| {
        if (providers.layerRank(f.layer) >= providers.layerRank(selected)) keep.append(c.a, f) catch oom();
    }
    const add = providers.rpathFilterAdd(c.a, keep.items);
    return .{ .add = add, .count = if (add.len == 0) 0 else std.mem.count(u8, add, ",") + 1 };
}

/// The value the Zig launcher gives EASYBUILD_RPATH_FILTER, from what the
/// caller's environment holds now. The launcher extends whatever is set once
/// EESSI-extend has loaded.
fn filterValue(c: Ctx, f: ForwardFilter) []const u8 {
    return providers.rpathFilterValue(c.a, c.env.get("EASYBUILD_RPATH_FILTER"), f.add);
}

/// What the Zig launcher's forwarded-names check reads: the policy of
/// `[forwarders]`, the base repository, and the target trees of the selected
/// layer and the layers under it, colon separated. Null when the policy has
/// no names or `missing` is `ignore`: the launcher then runs no plan for it.
const ForwardPolicy = struct {
    names: []const u8,
    missing: []const u8,
    repo: []const u8,
    trees: []const u8,

    fn pairs(self: ForwardPolicy) [4][2][]const u8 {
        return .{
            .{ "EB_LOCAL_FWDCHECK_NAMES", self.names },
            .{ "EB_LOCAL_FWDCHECK_MISSING", self.missing },
            .{ "EB_LOCAL_FWDCHECK_REPO", self.repo },
            .{ "EB_LOCAL_FWDCHECK_TREES", self.trees },
        };
    }
};

const forward_policy_vars = [_][]const u8{ "EB_LOCAL_FWDCHECK_NAMES", "EB_LOCAL_FWDCHECK_MISSING", "EB_LOCAL_FWDCHECK_REPO", "EB_LOCAL_FWDCHECK_TREES" };

fn forwardPolicy(c: Ctx, s: config.Settings, p: Place) ?ForwardPolicy {
    if (s.forwarders_names.value.len == 0 or s.forwarders_missing.value == .ignore) return null;
    const st = providerStackFor(c, p, &.{}, null);
    const selected: providers.Layer = if (p.project) .project else .user;
    var trees: std.ArrayList(u8) = .empty;
    for (providers.trees(c.a, st, null)) |t| {
        if (providers.layerRank(t.source.layer) < providers.layerRank(selected)) continue;
        if (std.mem.indexOfScalar(u8, t.abs_root, ':') != null) continue;
        if (trees.items.len > 0) trees.append(c.a, ':') catch oom();
        trees.appendSlice(c.a, t.abs_root) catch oom();
    }
    return .{
        .names = std.mem.join(c.a, " ", s.forwarders_names.value) catch oom(),
        .missing = @tagName(s.forwarders_missing.value),
        .repo = st.repo,
        .trees = trees.items,
    };
}

fn cmdBuild(c: Ctx, s: config.Settings, g: Global, args: []const []const u8) u8 {
    const a = c.a;
    if (args.len == 0) {
        cli.err("{s}", .{usage_text});
        return 2;
    }
    if (g.variant != null and !std.mem.endsWith(u8, args[0], ".eb"))
        die("--variant needs the easyconfig as the first argument; got '{s}'", .{args[0]});
    const mask_plan: ?MaskPlan = if (g.cpu_target != null) maskDecide(c, g, true) else null;
    if (g.explain) return explainBuild(c, s, g, args, mask_plan);
    if (!localStorage(s, c, g) and nonEmpty(c.env.get("SLURM_JOB_ID")) == null) {
        warn("not inside a Slurm job: SLURM_JOB_ID is unset or empty; nothing was built.", .{});
        if (s.node_local_root.value.len == 0) {
            cli.err("  Slurm is present, but no site file sets storage.node_local_root, the directory\n", .{});
            cli.err("  that holds each job's node-local mount. Install the site file, or explicitly\n", .{});
            var command: std.ArrayList([]const u8) = .empty;
            command.append(a, "eb-local") catch oom();
            appendConfigurationOptions(c, s, g, locate(c, s), &command);
            command.append(a, "--workstation") catch oom();
            for (args) |arg| command.append(a, qSingleLine(a, arg)) catch oom();
            cli.err("  opt in to this machine's local disk with: {s}", .{std.mem.join(a, " ", command.items) catch oom()});
            cli.err("\n", .{});
            return 2;
        }
        cli.err("  Software is built for the CPU of the node that runs eb-local, so build\n", .{});
        cli.err("  inside an allocation on the node type that will run it{s}\n", .{if (s.allocation_hint.value.len > 0) ", for example:" else ""});
        if (s.allocation_hint.value.len > 0) cli.err("  {s}\n", .{s.allocation_hint.value});
        const jobs = batchLines(c, s, g, place(c, s), args);
        if (jobs.len > 0) cli.err("  or as a batch job, on each node type the site file lists:\n", .{});
        for (jobs) |line| cli.err("  {s}\n", .{line});
        return 2;
    }
    const job_root = checkedWorkspaceRoot(c, s, g, "nothing was built");
    var p = place(c, s);
    // The process umask EESSI-extend gives the install, as `eb-local eb`
    // sets it: 002 for a project, so that every member can write the
    // directories builds share, and 077 for a user. What eb-local makes
    // there takes it too.
    _ = linux.syscall1(.umask, buildUmask(p));
    const refused = refusedTrees(c, s, true);
    for (refused) |t| if (storage.under(p.prefix, t.path))
        die("the install prefix {s} [{s}] is under {s}, {s}; nothing was built.\n  " ++ outlive ++ "; " ++ prefix_fix ++ ".", .{ p.prefix, prefixFrom(s, p), t.path, t.what });
    {
        // Said before the prefix exists, so a standard output that cannot take
        // it leaves nothing behind; the canonical form is what realpath gives
        // once the prefix is made.
        const shown_prefix = storage.canonical(a, p.prefix, c.cwd) catch oom();
        _ = buildTrees(c, refused, shown_prefix);
        var shown: std.ArrayList(u8) = .empty;
        if (g.run_tool != null) {
            shown.appendSlice(a, replay(a, g.run_replay[0], s, g, shown_prefix, &.{})) catch oom();
            for (g.run_replay[1..]) |x| shown.print(a, " {s}", .{q(a, x)}) catch oom();
            shown.appendSlice(a, " --explain") catch oom();
        } else {
            shown.appendSlice(a, replay(a, "--explain", s, g, shown_prefix, &.{})) catch oom();
            for (args) |x| shown.print(a, " {s}", .{q(a, x)}) catch oom();
        }
        say("eb-local: what this runs: eb-local {s}", .{shown.items});
        if (stdout.failed) return unlisted("built");
    }
    common.atomic.makedirs(p.prefix) catch |e| die("installation prefix {s} is not writable ({s})", .{ p.prefix, storage.describeError(e) });
    {
        var zb: [sys.path_max:0]u8 = undefined;
        const zp = sys.z(&zb, p.prefix) catch |e| die("installation prefix {s} is not writable ({s})", .{ p.prefix, storage.describeError(e) });
        const acc_err = linux.errno(linux.faccessat(linux.AT.FDCWD, zp.ptr, linux.W_OK | linux.X_OK, 0));
        if (comptime build_options.test_ops) {
            if (storage.test_prefix_errno) |e|
                die("installation prefix {s} is not writable ({s})", .{ p.prefix, sys.describeErrno(e) });
        }
        if (acc_err != .SUCCESS)
            die("installation prefix {s} is not writable ({s})", .{ p.prefix, sys.describeErrno(acc_err) });
        var buf: [sys.path_max]u8 = undefined;
        p.prefix = a.dupe(u8, fsx.realpath(fsx.cwd, p.prefix, &buf) catch |e| die("cannot resolve installation prefix {s} ({s})", .{ p.prefix, storage.describeError(e) })) catch oom();
    }
    if (prefixCapacity(c, p.prefix)) |cap| {
        if (cap.exhausted())
            die("installation prefix {s} has no space left on device ({d} free bytes, {d} free inodes)", .{ p.prefix, cap.bytes, cap.inodes });
    }
    const d = buildTrees(c, refused, p.prefix);

    // Secrets before the workspace and the build, so a missing one stops
    // the build with nothing but the installation directory made.
    var failure: secrets.Failure = .{};
    const wanted = config.buildSecrets(a, s) catch oom();
    for (wanted) |w| if (std.mem.startsWith(u8, w.source, "nimvault:"))
        warn("secret {s}: the nimvault: source is deprecated and is removed in 4.0.0; use file: or env:", .{w.name});
    const values = secrets.resolve(a, wanted, c.env, c.envp, nimvaultOf(s), &failure) catch |e| switch (e) {
        error.Unavailable => die("{s}", .{failure.message}),
        error.OutOfMemory => oom(),
    };
    for (values) |v| if (v.value.len < secrets.min_redacted_len)
        warn("secret {s} is shorter than {d} bytes and is not removed from logs", .{ v.name, secrets.min_redacted_len });

    const guard = Guard.hold();
    const ws_held = storage.makeLockedWorkspace(a, job_root, &.{ "build", "tmp", "cache", "cargo", "source-index" }) catch |e| workspaceFailed(a, job_root, e);
    const work = ws_held.path;
    var ws_lock: ?sys.fd_t = ws_held.lock;
    defer storage.releaseLockAfterError(&ws_lock);
    const ws_lock_path = std.fs.path.join(a, &.{ work, ".eb-local.lock" }) catch oom();
    if (comptime build_options.test_ops) {
        if (storage.test_workspace_errno) |e| {
            if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
            die("cannot create {s} ({s})", .{ d.sources, storage.describeError(storage.injectedSysError(e)) });
        }
    }
    common.atomic.makedirs(d.sources) catch |e| {
        if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
        die("cannot create {s} ({s})", .{ d.sources, storage.describeError(e) });
    };
    common.atomic.makedirs(d.logs) catch |e| {
        if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
        die("cannot create {s} ({s})", .{ d.logs, storage.describeError(e) });
    };
    {
        var zb: [sys.path_max:0]u8 = undefined;
        const zl = sys.z(&zb, d.logs) catch |e| {
            if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
            die("logs directory {s} is not writable ({s})", .{ d.logs, storage.describeError(e) });
        };
        if (comptime build_options.test_ops) {
            if (storage.test_logs_errno) |e| {
                if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
                die("logs directory {s} is not writable ({s})", .{ d.logs, sys.describeErrno(e) });
            }
        }
        _ = sys.call(linux.faccessat, .{ linux.AT.FDCWD, zl.ptr, linux.W_OK | linux.X_OK, 0 }) catch |e| {
            if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
            die("logs directory {s} is not writable ({s})", .{ d.logs, storage.describeError(e) });
        };
        if (values.len > 0) {
            // Logs may hold a secret until they are cleaned after the build.
            // chmod the directory fd so a swapped symlink is not the target.
            const logs_fd = sys.openat(fsx.cwd, d.logs, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch |e| {
                if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
                die("cannot make {s} private before a build with secrets ({s})", .{ d.logs, storage.describeError(e) });
            };
            defer sys.close(logs_fd);
            sys.fchmod(logs_fd, 0o700) catch |e| {
                if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
                die("cannot make {s} private before a build with secrets ({s})", .{ d.logs, storage.describeError(e) });
            };
        }
    }
    const started: i64 = nowSecs();
    // File times have one-second resolution, so a log written in the second before
    // the build began can carry a time one second below `started`; redaction reaches back that far.
    const redact_since = started - 1;

    for (leftover_vars) |v| if (c.env.get(v)) |val| {
        if (ownInstallVar(c, s, p, v, val) == null)
            warn("{s}={s} is set in this shell; this build clears it, but EESSI-extend or eb run by hand would use it", .{ v, q(a, val) });
    };
    var prefix_lock: ?sys.fd_t = null;
    var prefix_lock_exclusive: bool = true;
    var target_lock: ?sys.fd_t = null;
    var target_lock_path: []const u8 = "";
    {
        var lock_err: []const u8 = "";
        const timeout_ms = storage.lockTimeoutMs(c.env, &lock_err) orelse {
            if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
            die("{s}", .{lock_err});
        };
        const lock_scope = storage.lockScope(c.env, &lock_err) orelse {
            if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
            die("{s}", .{lock_err});
        };
        const cpu_target: ?[]const u8 = if (mask_plan) |m| m.subdir else nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR"));
        const accel_target: ?[]const u8 = nonEmpty(c.env.get("EESSI_ACCELERATOR_TARGET"));
        const target_key: ?[]const u8 = if (lock_scope == .target) storage.targetLockKey(a, cpu_target, accel_target) else null;
        prefix_lock_exclusive = target_key == null;

        const dir = std.fs.path.join(a, &.{ p.prefix, ".eb-local" }) catch oom();
        common.atomic.makedirs(dir) catch |e| {
            if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
            die("cannot create {s} ({s})", .{ dir, sys.describe(e) });
        };
        const lock_path = std.fs.path.join(a, &.{ dir, ".lock" }) catch oom();
        const lock_cancel = blk_lc: {
            var block = linux.sigemptyset();
            for (passed_on) |sig| linux.sigaddset(&block, sig);
            var prev_mask: linux.sigset_t = undefined;
            _ = linux.sigprocmask(linux.SIG.BLOCK, &block, &prev_mask);
            if (guard.received()) |sig| {
                _ = linux.sigprocmask(linux.SIG.SETMASK, &prev_mask, null);
                if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
                guard.release();
                return stop(.{ .signal = sig });
            }
            const lc = storage.LockCancel.hold();
            _ = linux.sigprocmask(linux.SIG.SETMASK, &prev_mask, null);
            break :blk_lc lc;
        };
        const lock_start_ms = monotonicMs();
        const prefix_mode: storage.LockMode = if (prefix_lock_exclusive) .exclusive else .shared;
        const acquired = storage.acquireBoundedLockModeCancel(a, lock_path, prefix_mode, timeout_ms, true, lock_cancel.flag(), &lock_err);
        var target_acquired: storage.CancelLockResult = .unlocked;
        if (acquired == .held) {
            prefix_lock = acquired.held;
            if (prefix_lock_exclusive) {
                if (nonEmpty(c.env.get("SLURM_JOB_ID"))) |job| storage.writeLockHolder(acquired.held, job);
            } else if (target_key) |key| {
                const locks_dir = std.fs.path.join(a, &.{ dir, "locks" }) catch oom();
                if (common.atomic.makedirs(locks_dir)) |_| {
                    target_lock_path = std.fs.path.join(a, &.{ locks_dir, key }) catch oom();
                    const elapsed_ms = monotonicMs() - lock_start_ms;
                    const rem_ms: u32 = if (elapsed_ms <= 0)
                        timeout_ms
                    else if (elapsed_ms >= timeout_ms)
                        0
                    else
                        timeout_ms - @as(u32, @intCast(elapsed_ms));
                    target_acquired = storage.acquireBoundedLockModeCancel(a, target_lock_path, .exclusive, rem_ms, true, lock_cancel.flag(), &lock_err);
                    if (target_acquired == .held) {
                        target_lock = target_acquired.held;
                        if (nonEmpty(c.env.get("SLURM_JOB_ID"))) |job| storage.writeLockHolder(target_acquired.held, job);
                    }
                } else |e| {
                    lock_err = str(a, "cannot create {s} ({s})", .{ locks_dir, sys.describe(e) });
                    target_acquired = .failed;
                }
            }
        }
        var post_block = linux.sigemptyset();
        for (passed_on) |sig| linux.sigaddset(&post_block, sig);
        var post_mask: linux.sigset_t = undefined;
        _ = linux.sigprocmask(linux.SIG.BLOCK, &post_block, &post_mask);
        const canceled_sig = lock_cancel.received();
        lock_cancel.release();
        if (canceled_sig) |sig| _ = first_signal.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
        _ = linux.sigprocmask(linux.SIG.SETMASK, &post_mask, null);
        if (acquired == .canceled or target_acquired == .canceled) {
            storage.releaseLockAfterError(&target_lock);
            storage.releaseLockAfterError(&prefix_lock);
            const sig = canceled_sig orelse guard.received() orelse .TERM;
            if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
            guard.release();
            return stop(.{ .signal = sig });
        }
        if (acquired == .failed or target_acquired == .failed) {
            storage.releaseLockAfterError(&target_lock);
            storage.releaseLockAfterError(&prefix_lock);
            if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
            die("{s}", .{lock_err});
        }
    }
    defer {
        if (target_lock) |fd| storage.clearLockHolder(fd);
        storage.releaseLockAfterError(&target_lock);
        if (prefix_lock_exclusive) if (prefix_lock) |fd| storage.clearLockHolder(fd);
        storage.releaseLockAfterError(&prefix_lock);
    }
    if (localStorage(s, c, g)) if (recordWorkspaceRoot(c, p.prefix, job_root)) |why| {
        if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
        die("{s}", .{why});
    };
    var env = c.env.clone(a) catch oom();
    for (install_vars) |v| _ = env.swapRemove(v);
    _ = env.swapRemove("EB_LOCAL_SITE_TOOLCHAINS");
    _ = env.swapRemove("EB_LOCAL_VARIANT");
    _ = env.swapRemove("EB_LOCAL_VARIANT_BLOCK");
    for (forward_policy_vars) |name| _ = env.swapRemove(name);
    for ([_][]const u8{ "EB_LOCAL_RPATH_FILTER_ADD", "EB_LOCAL_CPU_TARGET", "EB_LOCAL_MASK_ROUTE", "EB_LOCAL_ALLOW_ARCHSPEC", "EB_LOCAL_PROBE", "EB_LOCAL_SELF", "EB_LOCAL_HOOKS_FILE", "EB_LOCAL_BASE_HOOKS", "EB_LOCAL_PLAN_CHECK", "EB_LOCAL_RUN_TOOL" }) |name| _ = env.swapRemove(name);
    for (shell_startup) |name| _ = env.swapRemove(name);
    for (s.secrets.items) |sec| if (config.withheldSource(s, sec)) |name| {
        _ = env.swapRemove(name);
    };
    var dropped_loader = false;
    for (host_loader) |name| {
        const quiet = std.mem.eql(u8, name, "LD_PRELOAD") and onlyXalt(env.get(name) orelse "");
        if (env.swapRemove(name) and !quiet) dropped_loader = true;
    }
    if (dropped_loader) {
        warn("LD_LIBRARY_PATH, LD_PRELOAD or LD_AUDIT was set; a build does not pass them to eb,", .{});
        cli.err("  because they mix host libraries into the toolchain.\n", .{});
    }
    if (s.clear_foreign_prefixes.value) {
        const prefs = foreign.approvedPrefixes(a, c.env, s.approved_prefixes.value, p.prefix) catch oom();
        foreign.scrub(a, &env, prefs) catch oom();
    }
    if (s.site_toolchains.value.len > 0)
        env.put("EB_LOCAL_SITE_TOOLCHAINS", config.toolchainsJson(a, s.site_toolchains.value) catch oom()) catch oom();
    if (g.variant) |v| {
        env.put("EB_LOCAL_VARIANT", v) catch oom();
        env.put("EB_LOCAL_VARIANT_BLOCK", variantBlock(v).?) catch oom();
    }
    for (buildVariables(a, work, d)) |kv| env.put(kv[0], kv[1]) catch oom();
    for (s.eessi.items) |v| env.put(v.name, v.value) catch oom();
    for (values) |v| env.put(v.name, v.value) catch oom();
    _ = env.swapRemove("EB_LOCAL_RPATH_FILTER_ADD");
    const fwd_filter = forwarderFilter(c, p, if (mask_plan) |m| m.subdir else nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR")));
    if (fwd_filter.add.len > 0) {
        env.put("EB_LOCAL_RPATH_FILTER_ADD", fwd_filter.add) catch oom();
        say("eb-local: {d} forwarded module(s): EASYBUILD_RPATH_FILTER={s}", .{ fwd_filter.count, filterValue(c, fwd_filter) });
        for (args) |x| if (std.mem.startsWith(u8, x, "--rpath-filter"))
            warn("{s} on the command line replaces the EASYBUILD_RPATH_FILTER above; consumers built now can record the base path of a forwarded module", .{x});
    }
    if (forwardPolicy(c, s, p)) |fp| for (fp.pairs()) |kv| env.put(kv[0], kv[1]) catch oom();
    if (planCheckPath(a)) |exe| env.put("EB_LOCAL_PLAN_CHECK", exe) catch oom();
    if (g.run_tool) |tool_path| env.put("EB_LOCAL_RUN_TOOL", tool_path) catch oom();
    var wrap: []const []const u8 = &.{};
    if (mask_plan) |m| {
        switch (maskMaterialize(c, m, std.fs.path.join(a, &.{ work, "mask" }) catch oom())) {
            .ok => |masked| {
                for (masked.vars) |kv| env.put(kv[0], kv[1]) catch oom();
                wrap = masked.prefix;
            },
            .failed => |why| {
                if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
                die("--cpu-target {s}: {s}; nothing was built.", .{ m.subdir, why });
            },
        }
        say("eb-local: --cpu-target {s}, {s} route{s}", .{ m.subdir, @tagName(m.route), if (m.route == .cpuid) " (CPUID faulting, namespaced /proc/cpuinfo)" else "" });
    }

    if (guard.received()) |sig| {
        if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch {};
        guard.release();
        return stop(.{ .signal = sig });
    }
    // The guard stays until the logs are clean: a signal stops the build, but
    // eb-local first waits for EasyBuild, which writes them, to exit. Logs
    // are cleaned only after the process group is reaped. A SIGKILL timeout
    // leaves them in place.
    const build_argv = std.mem.concat(a, []const u8, &.{ wrap, buildCommand(a, c, s, p, args) }) catch oom();
    const ran = guard.run(a, build_argv, envpOf(a, &env)) catch die("cannot start {s}", .{build_argv[0]});
    var rc: u8 = if (guard.received() != null) 1 else switch (ran) {
        .exit => |code| code,
        .signal => 1,
        .unreaped => 1,
    };
    if (mask_plan) |m| if ((m.route == .kvm or m.route == .tcg) and rc != 0) {
        if (vmStatusMessage(a, m.route, m.subdir, rc)) |why| warn("--cpu-target {s}: {s}", .{ m.subdir, why });
    };
    var audit_failed = false;
    if (mask_plan) |m| if (rc == 0) {
        if (!maskAfterBuild(c, g, m, p.prefix, started)) {
            audit_failed = true;
            rc = 1;
        }
    };

    if (rc == 0) recordBindings(c, p, started);

    // Redaction requires ECHILD. A descendant still alive after the SIGKILL
    // deadline can write a secret into a log that was just cleaned, so a
    // timed-out reap leaves the logs alone and the build exits 1.
    if (ran == .unreaped) {
        if (values.len > 0)
            warn("build logs were not cleaned of secrets, because a descendant may still write them", .{});
    } else if (values.len > 0) {
        var report: secrets.RedactReport = .{};
        const tools: secrets.Tools = .{ .path = c.env.get("PATH") orelse "/usr/bin:/bin", .envp = c.envp };
        secrets.redactTree(a, d.logs, redact_since, values, .all, tools, &report) catch |e| warn("cannot check {s} for secret values ({s}); inspect it before sharing", .{ d.logs, storage.describeError(e) });
        // EasyBuild keeps a copy of its log in each installation's easybuild/.
        const versions = std.fs.path.join(a, &.{ p.prefix, "versions" }) catch oom();
        secrets.redactTree(a, versions, redact_since, values, .easybuild_dirs, tools, &report) catch |e| warn("cannot check {s} for secret values ({s}); inspect it before sharing", .{ versions, storage.describeError(e) });
        for (report.too_deep.items) |f| warn("{s} is too deep to check for secret values; inspect it before sharing", .{f});
        if (report.files > 0) say("eb-local: removed secret values from {d} log file(s)", .{report.files});
        for (report.too_large.items) |f| warn("{s} is too large to check for secret values; inspect it before sharing", .{f});
        for (report.unchecked.items) |f| warn("cannot check {s} for secret values ({s}); inspect it before sharing", .{ f.path, f.why });
        for (report.unchanged.items) |f| warn("cannot remove secret values from {s} ({s}); remove them before sharing", .{ f.path, f.why });
    }

    const keep = std.mem.eql(u8, c.env.get("EB_LOCAL_KEEP_WORK") orelse "", "1");
    // The workspace goes only once what was said about the logs has reached
    // standard output; until then it stays, as after a failed build. Its
    // lock is released after the last line, so a failed write is reported
    // and a failed release after it is not.
    const remove = rc == 0 and !keep and !stdout.failed;
    if (!remove) {
        if (localStorage(s, c, g))
            warn("build workspace kept at {s};", .{work})
        else
            warn("build workspace kept at {s}; it goes when the allocation ends,", .{work});
        cli.err("  or now with: eb-local clean --workspaces --no-logs\n", .{});
    }
    if (rc == 0) {
        say("", .{});
        say("eb-local: done. To use the modules in a new shell or job:", .{});
        say("  eval \"$(eb-local {s})\"", .{replay(a, "env", s, g, p.prefix, &.{})});
    }
    var released: u8 = 0;
    if (remove) {
        const mask = blockPassedOn();
        released = endLock(if (guard.received() != null) 1 else 0, &ws_lock, ws_lock_path);
        restoreMask(&mask);
        if (storage.ownWorkspace(job_root, work, callerUid(c))) storage.removeTree(a, work) catch |e| {
            if (localStorage(s, c, g))
                warn("cannot remove {s} ({s}); run eb-local clean --workspaces", .{ work, @errorName(e) })
            else
                warn("cannot remove {s} ({s}); it goes when the allocation ends", .{ work, @errorName(e) });
        };
        if (localStorage(s, c, g)) forgetWorkspaceRootIfEmpty(c, p.prefix, job_root);
    }
    const mask = blockPassedOn();
    const ended: Run = if (guard.received()) |sig| .{ .signal = sig } else ran;
    const code: u8 = switch (ended) {
        .exit => |x| if (x != 0) x else if (audit_failed) 1 else released,
        .signal => 1,
        .unreaped => 1,
    };
    if (target_lock) |fd| storage.clearLockHolder(fd);
    if (prefix_lock_exclusive) if (prefix_lock) |fd| storage.clearLockHolder(fd);
    const after_ws = endLock(code, &ws_lock, ws_lock_path);
    const after_target = endLock(after_ws, &target_lock, target_lock_path);
    const final = endLock(after_target, &prefix_lock, prefixLockPath(c, p.prefix));
    restoreMask(&mask);
    const late: Run = if (guard.received()) |sig| .{ .signal = sig } else ended;
    guard.release();
    return if (late == .signal) stop(late) else final;
}

// ---- list -----------------------------------------------------------------

/// Each installation tree EESSI-extend made below PATH: one per EESSI version
/// and CPU target, holding software/ and modules/. Symbolic links are not
/// followed. With `accel`, a tree's `accel/` overlay is another tree, the
/// same way EESSI lays out a GPU target under the CPU directory.
fn findTrees(c: Ctx, path: []const u8, out: *std.ArrayList([]const u8), depth: usize, accel: bool) void {
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    findTreesOn(c, path, out, depth, accel, &dent_buf);
}

fn findTreesOn(c: Ctx, path: []const u8, out: *std.ArrayList([]const u8), depth: usize, accel: bool, dent_buf: []align(8) u8) void {
    if (depth > 12) return;
    const fd = fsx.openDir(fsx.cwd, path, false) catch return;
    defer sys.close(fd);
    if (isDirAt(fd, "software") and isDirAt(fd, "modules")) {
        out.append(c.a, path) catch oom();
        // software/ and modules/ hold the installation. Only accel/ is another tree.
        if (accel and isDirAt(fd, "accel"))
            findTreesOn(c, std.fs.path.join(c.a, &.{ path, "accel" }) catch oom(), out, depth + 1, true, dent_buf);
        return;
    }
    var kids: std.ArrayList([]const u8) = .empty;
    defer kids.deinit(c.a);
    {
        var it = fsx.DirIter.initBorrowed(fd, dent_buf);
        while (it.next() catch null) |e| {
            if (!isDirAt(fd, e.name)) continue;
            kids.append(c.a, std.fs.path.join(c.a, &.{ path, e.name }) catch oom()) catch oom();
        }
    }
    for (kids.items) |child| findTreesOn(c, child, out, depth + 1, accel, dent_buf);
}

/// The target a tree is for: what follows software/linux/ in its path.
fn treeTarget(tree: []const u8) []const u8 {
    const key = "/software/linux/";
    const i = std.mem.lastIndexOf(u8, tree, key) orelse return tree;
    return tree[i + key.len ..];
}

/// The EESSI version a tree is for: the directory below versions/.
fn treeVersion(versions: []const u8, tree: []const u8) []const u8 {
    if (tree.len <= versions.len + 1) return "";
    const rest = tree[versions.len + 1 ..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
}

/// NAME/VERSION of every module file in a tree's modules/all.
fn treeModules(c: Ctx, tree: []const u8, out: *std.ArrayList([]const u8)) void {
    const all = std.fs.path.join(c.a, &.{ tree, "modules", "all" }) catch oom();
    const fd = fsx.openDir(fsx.cwd, all, false) catch return;
    defer sys.close(fd);
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    var mod_names: std.ArrayList([]const u8) = .empty;
    defer mod_names.deinit(c.a);
    {
        var names = fsx.DirIter.initBorrowed(fd, &dent_buf);
        while (names.next() catch null) |n| {
            if (n.name.len == 0 or n.name[0] == '.' or !isDirAt(fd, n.name)) continue;
            mod_names.append(c.a, c.a.dupe(u8, n.name) catch oom()) catch oom();
        }
    }
    for (mod_names.items) |name| {
        const nfd = fsx.openDir(fd, name, false) catch continue;
        defer sys.close(nfd);
        var files = fsx.DirIter.initBorrowed(nfd, &dent_buf);
        while (files.next() catch null) |f| {
            if (f.name.len == 0 or f.name[0] == '.' or !std.mem.endsWith(u8, f.name, ".lua")) continue;
            const st = fsx.statAt(nfd, f.name, false) catch continue;
            if (!st.isReg()) continue;
            out.append(c.a, str(c.a, "{s}/{s}", .{ name, f.name[0 .. f.name.len - 4] })) catch oom();
        }
    }
}

const Listed = struct {
    module: []const u8,
    at: std.ArrayList(usize) = .empty,
    // Null is a target where the module is not built.
    bytes: []?u64 = &.{},
};

fn listedLess(_: void, x: Listed, y: Listed) bool {
    return std.mem.lessThan(u8, x.module, y.module);
}

fn validListFilter(filter: []const u8) bool {
    if (std.mem.endsWith(u8, filter, "/"))
        return filter.len > 1 and config.validModule(filter[0 .. filter.len - 1]);
    return config.validModule(filter);
}

fn matchesFilter(module: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |f| {
        if (std.mem.eql(u8, module, f)) return true;
        if (std.mem.endsWith(u8, f, "/")) {
            if (f.len > 1 and std.mem.startsWith(u8, module, f)) return true;
        } else if (module.len > f.len and std.mem.startsWith(u8, module, f) and module[f.len] == '/') {
            return true;
        }
    }
    return false;
}

test "matchesFilter matches NAME, NAME/, and NAME/VERSION" {
    try std.testing.expect(matchesFilter("demo/1.0", &.{"demo"}));
    try std.testing.expect(matchesFilter("demo/1.0", &.{"demo/"}));
    try std.testing.expect(matchesFilter("demo/1.0", &.{"demo/1.0"}));
    try std.testing.expect(!matchesFilter("demo2/1.0", &.{"demo/"}));
    try std.testing.expect(!matchesFilter("demo/1.0", &.{"/"}));
}

const ListTargetJson = struct { label: []const u8, here: bool };
const ListModuleJson = struct { name: []const u8, built: []const bool };
const ListSizeModuleJson = struct { name: []const u8, bytes: []const ?u64 };
const ListSizeReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "list-size",
    prefix: []const u8,
    filters: []const []const u8,
    empty: bool,
    targets: []const ListTargetJson,
    modules: []const ListSizeModuleJson,
    totals: []const u64,
    total: u64,
    node_target: ?[]const u8 = null,
};
const ListReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "list",
    prefix: []const u8,
    filters: []const []const u8,
    empty: bool,
    targets: []const ListTargetJson,
    modules: []const ListModuleJson,
    node_target: ?[]const u8 = null,
    missing_on_node: []const []const u8,
    hint: ?[]const u8 = null,
};

/// `listedSizeTotal` is the sum of the sizes `list --size` prints for one row or one target.
fn listedSizeTotal(parts: []const u64) u64 {
    var n: u64 = 0;
    for (parts) |part| n = std.math.add(u64, n, part) catch die("list --size: the byte total does not fit", .{});
    return n;
}

fn decimalWidth(n: u64) usize {
    var width: usize = 1;
    var rest = n;
    while (rest >= 10) : (rest /= 10) width += 1;
    return width;
}

fn listedBytes(row: Listed, target: usize) ?u64 {
    if (target >= row.bytes.len) return null;
    return row.bytes[target];
}

const FileId = struct { dev: u64, ino: u64 };

fn countNewFile(seen: *std.AutoHashMap(FileId, void), total: *u64, st: fsx.Stat) void {
    const slot = seen.getOrPut(.{ .dev = st.dev, .ino = st.ino }) catch oom();
    if (slot.found_existing) return;
    total.* = listedSizeTotal(&.{ total.*, st.size });
}

/// `moduleBytes` is the bytes of the regular files in `software/NAME/VERSION`
/// plus the module file. Symbolic links are not followed. A second name of
/// one inode counts once. A child on another mount is not counted, including
/// a same-device bind mount. Files in the module directory are counted when
/// that directory is itself a mount root.
fn moduleBytes(c: Ctx, tree: []const u8, module: []const u8) u64 {
    const slash = std.mem.indexOfScalar(u8, module, '/') orelse return 0;
    const name = module[0..slash];
    const ver = module[slash + 1 ..];
    var total: u64 = 0;
    var seen = std.AutoHashMap(FileId, void).init(c.a);
    defer seen.deinit();
    const lua = std.fs.path.join(c.a, &.{ tree, "modules", "all", name, str(c.a, "{s}.lua", .{ver}) }) catch oom();
    if (fsx.statAt(fsx.cwd, lua, false)) |st| {
        if (st.isReg()) countNewFile(&seen, &total, st);
    } else |_| {}
    const root = std.fs.path.join(c.a, &.{ tree, "software", name, ver }) catch oom();
    if (fsx.statAt(fsx.cwd, root, false)) |st| {
        if (st.isDir()) {
            seen.put(.{ .dev = st.dev, .ino = st.ino }, {}) catch oom();
            measureModuleTree(c, root, st, &seen, &total);
        }
    } else |_| {}
    return total;
}

const PendingDir = struct { path: []const u8, depth: usize };

/// True when `child` is on the module directory's mount.
/// Another device, another mount id, or a child mount root is not.
fn onModuleMount(root: fsx.Stat, child: fsx.Stat) bool {
    return child.sameMount(root) and !child.mount_root;
}

fn measureModuleTree(c: Ctx, root: []const u8, root_st: fsx.Stat, seen: *std.AutoHashMap(FileId, void), total: *u64) void {
    var pending: std.ArrayList(PendingDir) = .empty;
    defer pending.deinit(c.a);
    pending.append(c.a, .{ .path = root, .depth = 0 }) catch oom();
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    while (pending.pop()) |frame| {
        const fd = fsx.openDir(fsx.cwd, frame.path, false) catch |e| {
            warn("cannot open {s} ({s})", .{ frame.path, storage.describeError(e) });
            continue;
        };
        defer sys.close(fd);
        var it = fsx.DirIter.initBorrowed(fd, &dent_buf);
        while (true) {
            const entry = it.next() catch |e| {
                warn("cannot read {s} ({s})", .{ frame.path, storage.describeError(e) });
                break;
            } orelse break;
            if (entry.name.len == 0 or std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            const st = fsx.statAt(fd, entry.name, false) catch |e| {
                const child = std.fs.path.join(c.a, &.{ frame.path, entry.name }) catch oom();
                warn("cannot stat {s} ({s})", .{ child, storage.describeError(e) });
                continue;
            };
            if (st.isLink()) continue;
            // A child on another mount, including a same-device bind mount, is not this module's files.
            if (!onModuleMount(root_st, st)) continue;
            if (st.isDir()) {
                const child = std.fs.path.join(c.a, &.{ frame.path, entry.name }) catch oom();
                if (frame.depth >= check_walk_max) {
                    warn("{s} is too deep to measure", .{child});
                    continue;
                }
                const slot = seen.getOrPut(.{ .dev = st.dev, .ino = st.ino }) catch oom();
                if (slot.found_existing) continue;
                pending.append(c.a, .{ .path = child, .depth = frame.depth + 1 }) catch oom();
            } else if (st.isReg()) {
                countNewFile(seen, total, st);
            }
        }
    }
}

test "onModuleMount skips another device and a same-device bind mount" {
    const sample = struct {
        fn s(dev: u64, mnt: u64, mount_root: bool) fsx.Stat {
            return .{
                .mode = 0,
                .uid = 0,
                .gid = 0,
                .nlink = 1,
                .size = 0,
                .atime = .{ .sec = 0, .nsec = 0 },
                .mtime = .{ .sec = 0, .nsec = 0 },
                .dev = dev,
                .mnt_id = mnt,
                .mnt_id_valid = true,
                .mount_root = mount_root,
                .mount_root_known = true,
            };
        }
    }.s;
    const root = sample(1, 7, true);
    try std.testing.expect(onModuleMount(root, sample(1, 7, false)));
    try std.testing.expect(!onModuleMount(root, sample(2, 8, false)));
    try std.testing.expect(!onModuleMount(root, sample(1, 9, true)));
    try std.testing.expect(!onModuleMount(root, sample(1, 9, false)));
}

test "listedSizeTotal is the sum of the listed sizes" {
    try std.testing.expectEqual(@as(u64, 20), listedSizeTotal(&.{ 12, 0, 8 }));
    try std.testing.expectEqual(@as(u64, 0), listedSizeTotal(&.{}));
    try std.testing.expectEqual(@as(u64, 31), listedSizeTotal(&.{ 4, 14, 6, 7 }));
}

/// What is installed in the prefix, for which CPU targets, and what the
/// target of this node lacks. With `with_size`, each cell is the bytes that
/// module occupies on that target.
fn cmdList(c: Ctx, s: config.Settings, filters: []const []const u8, json: bool, missing_only: bool, with_size: bool) u8 {
    const a = c.a;
    const p = place(c, s);
    const versions = std.fs.path.join(a, &.{ p.prefix, "versions" }) catch oom();
    var trees: std.ArrayList([]const u8) = .empty;
    if (literalPath(c, versions)) findTrees(c, versions, &trees, 0, true);
    std.mem.sort([]const u8, trees.items, {}, lessThanStr);

    var several_versions = false;
    for (trees.items) |t| {
        if (!std.mem.eql(u8, treeVersion(versions, t), treeVersion(versions, trees.items[0]))) several_versions = true;
    }
    // A column for each tree, named by the last part of its target unless
    // two trees would share that name.
    var labels: std.ArrayList([]const u8) = .empty;
    for (trees.items) |t| {
        const target = treeTarget(t);
        const short = std.fs.path.basename(target);
        var clash = false;
        for (trees.items) |u| {
            if (u.ptr != t.ptr and std.mem.eql(u8, std.fs.path.basename(treeTarget(u)), short)) clash = true;
        }
        const base = if (clash) target else short;
        labels.append(a, if (several_versions) str(a, "{s}:{s}", .{ treeVersion(versions, t), base }) else base) catch oom();
    }

    var rows: std.ArrayList(Listed) = .empty;
    for (trees.items, 0..) |t, ti| {
        var mods: std.ArrayList([]const u8) = .empty;
        treeModules(c, t, &mods);
        for (mods.items) |m| {
            if (!matchesFilter(m, filters)) continue;
            const row = for (rows.items) |*r| {
                if (std.mem.eql(u8, r.module, m)) break r;
            } else blk: {
                rows.append(a, .{ .module = m }) catch oom();
                break :blk &rows.items[rows.items.len - 1];
            };
            row.at.append(a, ti) catch oom();
            if (with_size) {
                if (row.bytes.len != trees.items.len) {
                    const cells = a.alloc(?u64, trees.items.len) catch oom();
                    @memset(cells, null);
                    row.bytes = cells;
                }
                if (row.bytes[ti] == null) row.bytes[ti] = moduleBytes(c, t, m);
            }
        }
    }
    std.mem.sort(Listed, rows.items, {}, listedLess);

    // This node's target, when EESSI is loaded. An accelerator overlay is
    // its own tree, so the loaded target is the CPU subdirectory plus
    // EESSI_ACCELERATOR_TARGET when that names one.
    const raw_here = nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR"));
    const here_target = if (raw_here) |ht| blk: {
        const trimmed = std.mem.trimEnd(u8, ht, "/");
        break :blk if (trimmed.len > 0) trimmed else ht;
    } else null;
    const raw_accel = nonEmpty(c.env.get("EESSI_ACCELERATOR_TARGET"));
    const accel_target = if (raw_accel) |av| blk: {
        const trimmed = std.mem.trim(u8, av, "/");
        break :blk if (trimmed.len > 0) trimmed else null;
    } else null;
    const node_target = if (here_target) |ht| blk: {
        if (accel_target) |ac| break :blk str(a, "{s}/{s}", .{ ht, ac });
        break :blk ht;
    } else null;
    const here_version = nonEmpty(c.env.get("EESSI_VERSION"));
    var here: ?usize = null;
    if (node_target) |nt| for (trees.items, 0..) |t, ti| {
        if (!std.mem.eql(u8, treeTarget(t), nt)) continue;
        if (here_version) |hv| if (!std.mem.eql(u8, treeVersion(versions, t), hv)) continue;
        here = ti;
    };

    if (missing_only) {
        if (here_target == null) die("list --missing needs EESSI loaded (eval \"$(eb-local env)\") to know this node's CPU target", .{});
        var out: std.ArrayList(u8) = .empty;
        for (rows.items) |r| {
            if (here == null or std.mem.indexOfScalar(usize, r.at.items, here.?) == null) {
                out.appendSlice(a, r.module) catch oom();
                out.append(a, '\n') catch oom();
            }
        }
        return if (emit(out.items)) 0 else 1;
    }

    if (with_size) return emitListSize(c, p.prefix, filters, trees.items, labels.items, rows.items, here, node_target, json);

    if (json) {
        var missing_on_node: std.ArrayList([]const u8) = .empty;
        var hint: ?[]const u8 = null;
        if (here) |hi| {
            for (rows.items) |r| if (std.mem.indexOfScalar(usize, r.at.items, hi) == null)
                missing_on_node.append(a, r.module) catch oom();
        } else if (node_target) |nt| {
            for (rows.items) |r| missing_on_node.append(a, r.module) catch oom();
            if (rows.items.len > 0)
                hint = str(a, "Nothing is built for this node's target, {s}, yet; build in an allocation on this node type.", .{nt});
        } else {
            hint = "Load EESSI (eval \"$(eb-local env)\") to see what this node's CPU target lacks.";
        }
        var targets: std.ArrayList(ListTargetJson) = .empty;
        for (labels.items, 0..) |l, li|
            targets.append(a, .{ .label = l, .here = here != null and here.? == li }) catch oom();
        var modules: std.ArrayList(ListModuleJson) = .empty;
        for (rows.items) |r| {
            var built: std.ArrayList(bool) = .empty;
            for (0..labels.items.len) |li|
                built.append(a, std.mem.indexOfScalar(usize, r.at.items, li) != null) catch oom();
            modules.append(a, .{ .name = r.module, .built = built.items }) catch oom();
        }
        jsonout.emit(a, ListReport{
            .prefix = p.prefix,
            .filters = filters,
            .empty = trees.items.len == 0 or rows.items.len == 0,
            .targets = targets.items,
            .modules = modules.items,
            .node_target = node_target,
            .missing_on_node = missing_on_node.items,
            .hint = hint,
        });
        return 0;
    }

    var out: std.ArrayList(u8) = .empty;
    const add = struct {
        fn f(al: Allocator, o: *std.ArrayList(u8), text: []const u8) void {
            o.appendSlice(al, text) catch oom();
        }
    }.f;
    if (trees.items.len == 0 or rows.items.len == 0) {
        add(a, &out, str(a, "Nothing{s} is installed in {s}.\n", .{ if (filters.len > 0) " that matches" else "", p.prefix }));
        return if (emit(out.items)) 0 else 1;
    }

    var width: usize = "MODULE".len;
    for (rows.items) |r| width = @max(width, r.module.len);
    add(a, &out, str(a, "{s}: {d} module(s) for {d} CPU target(s)\n", .{ p.prefix, rows.items.len, trees.items.len }));
    add(a, &out, "MODULE");
    for (0..width - "MODULE".len + 2) |_| add(a, &out, " ");
    for (labels.items, 0..) |l, li| add(a, &out, str(a, "{s}{s}  ", .{ l, if (here != null and here.? == li) "*" else "" }));
    while (out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    add(a, &out, "\n");
    for (rows.items) |r| {
        add(a, &out, r.module);
        for (0..width - r.module.len + 2) |_| add(a, &out, " ");
        for (labels.items, 0..) |l, li| {
            const has = std.mem.indexOfScalar(usize, r.at.items, li) != null;
            add(a, &out, if (has) "x" else "-");
            const cell = l.len + @as(usize, if (here != null and here.? == li) 1 else 0);
            for (0..cell + 1) |_| add(a, &out, " ");
        }
        // No trailing blanks on a row.
        while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
        add(a, &out, "\n");
    }
    if (here) |hi| {
        var missing: std.ArrayList([]const u8) = .empty;
        for (rows.items) |r| if (std.mem.indexOfScalar(usize, r.at.items, hi) == null) missing.append(a, r.module) catch oom();
        if (missing.items.len == 0) {
            add(a, &out, str(a, "Every module listed is built for this node's target, {s} (*).\n", .{node_target.?}));
        } else {
            add(a, &out, str(a, "Not built for this node's target, {s} (*): {s}.\n", .{ node_target.?, std.mem.join(a, ", ", missing.items) catch oom() }));
            add(a, &out, "Build them in an allocation on this node type; each target needs its own build.\n");
        }
    } else if (node_target) |nt| {
        add(a, &out, str(a, "Nothing is built for this node's target, {s}, yet; build in an allocation on this node type.\n", .{nt}));
    } else {
        add(a, &out, "Load EESSI (eval \"$(eb-local env)\") to see what this node's CPU target lacks.\n");
    }
    return if (emit(out.items)) 0 else 1;
}

fn appendPadded(a: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) void {
    out.appendSlice(a, text) catch oom();
    const pad = if (text.len < width) width - text.len else 0;
    for (0..pad + 2) |_| out.append(a, ' ') catch oom();
}

fn trimTrailingSpaces(out: *std.ArrayList(u8)) void {
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
}

/// The size listing. Each cell is the bytes of that module on that target,
/// or `-` where it is not built. The total is the sum of the listed sizes.
fn emitListSize(
    c: Ctx,
    prefix: []const u8,
    filters: []const []const u8,
    trees: []const []const u8,
    labels: []const []const u8,
    rows: []const Listed,
    here: ?usize,
    node_target: ?[]const u8,
    json: bool,
) u8 {
    const a = c.a;
    const empty = trees.len == 0 or rows.len == 0;
    var totals = a.alloc(u64, labels.len) catch oom();
    @memset(totals, 0);
    var col_w = a.alloc(usize, labels.len) catch oom();
    for (labels, 0..) |label, li| {
        col_w[li] = label.len + @as(usize, if (here != null and here.? == li) 1 else 0);
    }
    var name_w: usize = @max("MODULE".len, "total".len);
    for (rows) |row| {
        name_w = @max(name_w, row.module.len);
        for (labels, 0..) |_, li| {
            if (listedBytes(row, li)) |n| {
                totals[li] = listedSizeTotal(&.{ totals[li], n });
                col_w[li] = @max(col_w[li], decimalWidth(n));
            } else col_w[li] = @max(col_w[li], 1);
        }
    }
    for (totals, 0..) |n, li| col_w[li] = @max(col_w[li], decimalWidth(n));
    const grand = listedSizeTotal(totals);

    if (json) {
        var targets: std.ArrayList(ListTargetJson) = .empty;
        for (labels, 0..) |label, li|
            targets.append(a, .{ .label = label, .here = here != null and here.? == li }) catch oom();
        var modules: std.ArrayList(ListSizeModuleJson) = .empty;
        for (rows) |row| {
            var bytes: std.ArrayList(?u64) = .empty;
            for (0..labels.len) |li| bytes.append(a, listedBytes(row, li)) catch oom();
            modules.append(a, .{ .name = row.module, .bytes = bytes.items }) catch oom();
        }
        jsonout.emit(a, ListSizeReport{
            .prefix = prefix,
            .filters = filters,
            .empty = empty,
            .targets = targets.items,
            .modules = modules.items,
            .totals = totals,
            .total = grand,
            .node_target = node_target,
        });
        return 0;
    }

    var out: std.ArrayList(u8) = .empty;
    const add = struct {
        fn f(al: Allocator, o: *std.ArrayList(u8), text: []const u8) void {
            o.appendSlice(al, text) catch oom();
        }
    }.f;
    if (empty) {
        add(a, &out, str(a, "Nothing{s} is installed in {s}.\n", .{ if (filters.len > 0) " that matches" else "", prefix }));
        return if (emit(out.items)) 0 else 1;
    }

    add(a, &out, str(a, "{s}: {d} module(s) for {d} CPU target(s), sizes in bytes\n", .{ prefix, rows.len, trees.len }));
    appendPadded(a, &out, "MODULE", name_w);
    for (labels, 0..) |label, li| {
        const marked = if (here != null and here.? == li) str(a, "{s}*", .{label}) else label;
        appendPadded(a, &out, marked, col_w[li]);
    }
    trimTrailingSpaces(&out);
    add(a, &out, "\n");
    for (rows) |row| {
        appendPadded(a, &out, row.module, name_w);
        for (labels, 0..) |_, li| {
            var buf: [20]u8 = undefined;
            const cell = if (listedBytes(row, li)) |n| std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable else "-";
            appendPadded(a, &out, cell, col_w[li]);
        }
        trimTrailingSpaces(&out);
        add(a, &out, "\n");
    }
    appendPadded(a, &out, "total", name_w);
    for (totals, 0..) |n, li| {
        const cell = str(a, "{d}", .{n});
        appendPadded(a, &out, cell, col_w[li]);
    }
    trimTrailingSpaces(&out);
    add(a, &out, "\n");
    add(a, &out, str(a, "{d} bytes in total.\n", .{grand}));
    if (here) |hi| {
        var missing: std.ArrayList([]const u8) = .empty;
        for (rows) |row| if (listedBytes(row, hi) == null) missing.append(a, row.module) catch oom();
        if (missing.items.len == 0) {
            add(a, &out, str(a, "Every module listed is built for this node's target, {s} (*).\n", .{node_target.?}));
        } else {
            add(a, &out, str(a, "Not built for this node's target, {s} (*): {s}.\n", .{ node_target.?, std.mem.join(a, ", ", missing.items) catch oom() }));
            add(a, &out, "Build them in an allocation on this node type; each target needs its own build.\n");
        }
    } else if (node_target) |nt| {
        add(a, &out, str(a, "Nothing is built for this node's target, {s}, yet; build in an allocation on this node type.\n", .{nt}));
    } else {
        add(a, &out, "Load EESSI (eval \"$(eb-local env)\") to see what this node's CPU target lacks.\n");
    }
    return if (emit(out.items)) 0 else 1;
}

// ---- providers, consumers, shadows ----------------------------------------

/// The options `providers` and `consumers` take.
const ProvOpts = struct {
    prefixes: std.ArrayList([]const u8) = .empty,
    target: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    kind: ?providers.Kind = null,
};

fn sourceRank(_: void, x: providers.Source, y: providers.Source) bool {
    return @backingInt(x.layer) < @backingInt(y.layer);
}

/// The layers this invocation knows: the selected prefix, the prefixes named
/// with `--prefix`, the user and project installs and the site tree the shell
/// names, and the EESSI base. Highest layer first. Without `p`, the layers
/// the shell names and the base.
fn providerStackFor(c: Ctx, p: ?Place, extra: []const []const u8, target: ?[]const u8) providers.Stack {
    const a = c.a;
    var sources: std.ArrayList(providers.Source) = .empty;
    const add = struct {
        fn f(c2: Ctx, list: *std.ArrayList(providers.Source), path: []const u8, layer: providers.Layer, is_tree: bool) void {
            const canon = storage.canonical(c2.a, path, c2.cwd) catch oom();
            for (list.items) |x| if (std.mem.eql(u8, x.path, canon)) return;
            list.append(c2.a, .{ .path = canon, .layer = layer, .is_tree = is_tree }) catch oom();
        }
    }.f;
    if (p) |selected| add(c, &sources, selected.prefix, if (selected.project) .project else .user, false);
    for (extra) |d| add(c, &sources, d, .other, false);
    if (nonEmpty(c.env.get("EESSI_USER_INSTALL"))) |v| add(c, &sources, v, .user, false);
    if (nonEmpty(c.env.get("EESSI_PROJECT_INSTALL"))) |v| add(c, &sources, v, .project, false);
    if (nonEmpty(c.env.get("EESSI_SITE_SOFTWARE_PATH"))) |v| add(c, &sources, v, .site, true);
    // A site CernVM-FS repository built on EESSI joins the stack through the
    // trees of it the shell has on MODULEPATH.
    const repo = cvmfs.repository(c.env).path;
    var mp = std.mem.tokenizeScalar(u8, c.env.get("MODULEPATH") orelse "", ':');
    while (mp.next()) |d| if (providers.siteCvmfsTree(d, repo)) |t| add(c, &sources, t, .site, true);
    std.mem.sort(providers.Source, sources.items, {}, sourceRank);
    var bases: std.ArrayList(providers.BaseTarget) = .empty;
    const ver = nonEmpty(c.env.get("EESSI_VERSION"));
    if (ver) |v| if (nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR"))) |t| bases.append(a, .{ .version = v, .target = std.mem.trimEnd(u8, t, "/") }) catch oom();
    if (target) |t| if (std.mem.indexOfScalar(u8, t, '/') != null)
        bases.append(a, .{ .version = ver orelse providers.default_eessi_version, .target = std.mem.trimEnd(u8, t, "/") }) catch oom();
    return .{ .repo = repo, .sources = sources.items, .extra_bases = bases.items };
}

fn warnUnwritable(dirs: []const []const u8) void {
    for (dirs) |d| warn("cannot write the scan cache in {s}; trees without a bindings record are scanned again on each run", .{d});
}

fn prefixNames(a: Allocator, st: providers.Stack) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (st.sources) |src| out.append(a, src.path) catch oom();
    return out.items;
}

const ForwarderJson = struct {
    link: []const u8,
    target: []const u8,
    target_kind: []const u8,
};

fn forwarderJson(f: ?providers.Forwarder) ?ForwarderJson {
    const fw = f orelse return null;
    return .{ .link = fw.link_text, .target = fw.resolved, .target_kind = providers.targetKindLabel(fw.target_kind) };
}

const ProviderJson = struct {
    layer: []const u8,
    active: bool,
    source: []const u8,
    tree: []const u8,
    root: []const u8,
    mtime: i64,
    present: bool,
    consumers: usize,
    forwarder: ?ForwarderJson,
    /// On the base copy of a module `forwarders.names` lists: `listed` with no
    /// forwarder in the layers shown, `forwarded` with one. Null elsewhere.
    forward_policy: ?[]const u8,
};
const ProvEntryJson = struct { module: []const u8, target: []const u8, providers: []const ProviderJson };
const ProvReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "providers",
    filters: []const []const u8,
    only_multiple: bool,
    consumers_counted_in: []const []const u8,
    modules: []const ProvEntryJson,
};

/// Every provider of each module across the layers, the active one marked.
fn cmdProviders(c: Ctx, s: config.Settings, g: Global, names: []const []const u8, o: ProvOpts) u8 {
    const a = c.a;
    const p = place(c, s);
    const st = providerStackFor(c, p, o.prefixes.items, o.target);
    const entries = providers.gather(a, st, .{ .names = names, .target = o.target }, names.len == 0);
    var unwritable: std.ArrayList([]const u8) = .empty;
    const installed = if (entries.len > 0) providers.loadInstalled(a, st, o.target, true, &unwritable) else &[_]providers.Installed{};
    warnUnwritable(unwritable.items);
    const fwds = if (entries.len > 0) providers.listForwarders(a, st, o.target) else &[_]providers.Forwarder{};
    const counted = prefixNames(a, st);

    var json_entries: std.ArrayList(ProvEntryJson) = .empty;
    var out: std.ArrayList(u8) = .empty;
    if (names.len == 0) {
        out.appendSlice(a, "Modules with more than one provider; name a module to list one that has a single provider (* marks the active one):\n") catch oom();
    } else {
        out.appendSlice(a, "Providers of the modules named, highest layer first (* marks the active one):\n") catch oom();
    }
    for (entries) |e| {
        var rows: std.ArrayList(ProviderJson) = .empty;
        out.print(a, "{s}  [{s}]\n", .{ e.module, if (e.target.len == 0) "site tree" else e.target }) catch oom();
        const in_list = config.forwardEntryFor(s.forwarders_names.value, e.module) != null;
        var has_forwarder = false;
        for (e.providers) |pr| if (pr.forwarder != null) {
            has_forwarder = true;
        };
        for (e.providers, 0..) |pr, i| {
            const n = providers.consumersOf(a, installed, pr, i == 0, null, fwds).len;
            const policy: ?[]const u8 = if (in_list and pr.layer == .base) (if (has_forwarder) "forwarded" else "listed") else null;
            rows.append(a, .{
                .layer = @tagName(pr.layer),
                .active = i == 0,
                .source = pr.source,
                .tree = pr.tree,
                .root = pr.root,
                .mtime = pr.mtime,
                .present = pr.present,
                .consumers = n,
                .forwarder = forwarderJson(pr.forwarder),
                .forward_policy = policy,
            }) catch oom();
            out.print(a, "  {s} {s: <7} {s}  {d: >4} consumer(s)  {s}", .{ if (i == 0) "*" else " ", @tagName(pr.layer), providers.formatTime(a, pr.mtime), n, pr.root }) catch oom();
            if (pr.forwarder) |f| out.print(a, "  forwarder -> {s} ({s})", .{ f.resolved, providers.targetKindLabel(f.target_kind) }) catch oom();
            if (policy) |pol| if (std.mem.eql(u8, pol, "listed")) out.appendSlice(a, "  [listed, not forwarded]") catch oom();
            out.append(a, '\n') catch oom();
        }
        json_entries.append(a, .{ .module = e.module, .target = e.target, .providers = rows.items }) catch oom();
    }
    if (entries.len == 0) {
        if (names.len == 0) {
            out.appendSlice(a, "none: no module in the layers this invocation knows has two providers.\n") catch oom();
        } else {
            out.appendSlice(a, "none: no provider of the names given in the layers this invocation knows.\n") catch oom();
        }
    }
    out.print(a, "Consumers are counted in: {s}. The base is not scanned.\n", .{std.mem.join(a, ", ", counted) catch oom()}) catch oom();
    if (g.json_out) {
        jsonout.emit(a, ProvReport{ .filters = names, .only_multiple = names.len == 0, .consumers_counted_in = counted, .modules = json_entries.items });
        return 0;
    }
    return if (emit(out.items)) 0 else 1;
}

const ConsumerJson = struct {
    module: []const u8,
    root: []const u8,
    layer: []const u8,
    target: []const u8,
    group: []const u8,
    label: []const u8,
    kinds: []const providers.KindCount,
    source: []const u8,
    record_stale: bool,
    /// The tree bypasses the forwarder, and an active loader hook sends its
    /// loads from the base copy to the forwarder.
    covered_by_hook: bool,
};
const ConsProviderJson = struct {
    root: []const u8,
    layer: []const u8,
    target: []const u8,
    active: bool,
    present: bool,
    mtime: i64,
    identity: []const u8 = providers.identity_basis,
    forwarder: ?ForwarderJson,
    consumers: []const ConsumerJson,
};

/// What the scan does not determine, as the coverage line says it.
const plugin_note = "Consumers that load the library as a plugin of another program (Python extensions, MPI components) get the copy the host process loaded first; this scan does not determine them.";

/// The coverage line of `consumers`, and of the commands that switch a forwarder.
fn coverageText(a: Allocator, link: []const u8, cov: providers.Coverage) []const u8 {
    return str(a, "Coverage of {s}: {d} load it through the forwarder, {d} bind to the base copy directly (a rebuild follows a switch), {d} follow the name only, {d} have it compiled in. {s}\n", .{ link, cov.through, cov.direct, cov.name, cov.built_in, plugin_note });
}

const CoverageJson = struct {
    link: []const u8,
    target: []const u8,
    through_forwarder: u32,
    bind_base_directly: u32,
    follow_name: u32,
    compiled_in: u32,
    /// How many of `bind_base_directly` an active loader hook covers.
    covered_by_hook: u32,
    not_determined: []const u8 = plugin_note,
};
/// The loader hook that is active for the processes started from this shell.
const ConsHookJson = struct {
    library: []const u8,
    active_by: []const u8,
};
const ConsReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "consumers",
    module: []const u8,
    kind_filter: ?[]const u8,
    consumers_counted_in: []const []const u8,
    providers: []const ConsProviderJson,
    coverage: []const CoverageJson,
    /// Null when no loader hook is active.
    hook: ?ConsHookJson,
};

/// The installed trees that bind to NAME/VERSION, per provider.
fn cmdConsumers(c: Ctx, s: config.Settings, g: Global, module: []const u8, o: ProvOpts) u8 {
    const a = c.a;
    const p = place(c, s);
    const st = providerStackFor(c, p, o.prefixes.items, o.target);
    const entries = providers.gather(a, st, .{ .names = &.{module}, .target = o.target }, false);
    var unwritable: std.ArrayList([]const u8) = .empty;
    const installed = providers.loadInstalled(a, st, o.target, true, &unwritable);
    warnUnwritable(unwritable.items);

    const fwds = providers.listForwarders(a, st, o.target);
    const hook_table = activeHookTable(c, s, p);
    const Row = struct { pr: providers.Provider, active: bool };
    var rows: std.ArrayList(Row) = .empty;
    var known: std.ArrayList(providers.Provider) = .empty;
    for (entries) |e| for (e.providers, 0..) |pr, i| {
        known.append(a, pr) catch oom();
        rows.append(a, .{ .pr = pr, .active = i == 0 }) catch oom();
    };
    if (o.provider) |dir| {
        const canon = storage.canonical(a, dir, c.cwd) catch oom();
        const root = providers.providerRoot(canon);
        if (root == null or !std.mem.eql(u8, root.?.path, canon) or !std.mem.eql(u8, root.?.module, module))
            die("--provider takes the .../software/{s} directory of a provider of {s}; got {s}", .{ module, module, dir });
        var picked: ?Row = null;
        for (rows.items) |r| if (std.mem.eql(u8, r.pr.root, canon)) {
            picked = r;
        };
        rows.clearRetainingCapacity();
        if (picked) |r| {
            rows.append(a, r) catch oom();
        } else {
            const tr = providers.treeOfRoot(root.?);
            rows.append(a, .{ .pr = .{
                .layer = providers.layerOf(st, canon),
                .source = tr,
                .tree = tr,
                .target = elfcheck.targetOf(canon) orelse "",
                .module = module,
                .root = canon,
                .mtime = 0,
                .present = isDir(canon),
            }, .active = false }) catch oom();
        }
    } else {
        for (providers.orphans(a, installed, module, known.items, o.target)) |orph| rows.append(a, .{ .pr = orph, .active = false }) catch oom();
    }
    const counted = prefixNames(a, st);

    var out: std.ArrayList(u8) = .empty;
    var json_rows: std.ArrayList(ConsProviderJson) = .empty;
    if (rows.items.len == 0) out.print(a, "{s} has no provider in the layers this invocation knows.\n", .{module}) catch oom();
    for (rows.items) |r| {
        const cons = providers.consumersOf(a, installed, r.pr, r.active, o.kind, fwds);
        out.print(a, "{s} [{s}] {s}{s} {s}", .{
            module,
            @tagName(r.pr.layer),
            if (r.active) "active, " else "",
            if (r.pr.present) providers.formatTime(a, r.pr.mtime) else "provider tree is gone",
            r.pr.root,
        }) catch oom();
        if (r.pr.forwarder) |f| out.print(a, "  forwarder -> {s} ({s})", .{ f.resolved, providers.targetKindLabel(f.target_kind) }) catch oom();
        out.append(a, '\n') catch oom();
        var cj: std.ArrayList(ConsumerJson) = .empty;
        if (cons.len == 0) out.appendSlice(a, "  no consumers\n") catch oom();
        var last: ?providers.Group = null;
        for (cons) |cn| {
            if (last == null or last.? != cn.group) {
                var n: usize = 0;
                for (cons) |x| if (x.group == cn.group) {
                    n += 1;
                };
                out.print(a, "  {s} ({d})\n", .{ providers.groupLabel(cn.group), n }) catch oom();
                last = cn.group;
            }
            var kinds: std.ArrayList(u8) = .empty;
            for (cn.kinds, 0..) |k, i| kinds.print(a, "{s}{s} {d}", .{ if (i == 0) "" else ", ", k.kind, k.count }) catch oom();
            var covered = false;
            if (cn.group == .bypass) for (fwds) |f| {
                if (f.base_root == null or !std.mem.eql(u8, f.base_root.?, r.pr.root)) continue;
                if (hookCovers(hook_table, f)) covered = true;
            };
            out.print(a, "    {s: <7} {s}  {s}  {s}  via: {s}{s}{s}\n", .{ @tagName(cn.layer), cn.module, kinds.items, cn.root, @tagName(cn.via), if (cn.record_stale) " (record stale)" else "", if (covered) "  [covered by the loader hook]" else "" }) catch oom();
            cj.append(a, .{
                .module = cn.module,
                .root = cn.root,
                .layer = @tagName(cn.layer),
                .target = cn.target,
                .group = @tagName(cn.group),
                .label = providers.groupLabel(cn.group),
                .kinds = cn.kinds,
                .source = @tagName(cn.via),
                .record_stale = cn.record_stale,
                .covered_by_hook = covered,
            }) catch oom();
        }
        json_rows.append(a, .{
            .root = r.pr.root,
            .layer = @tagName(r.pr.layer),
            .target = r.pr.target,
            .active = r.active,
            .present = r.pr.present,
            .mtime = r.pr.mtime,
            .forwarder = forwarderJson(r.pr.forwarder),
            .consumers = cj.items,
        }) catch oom();
    }
    var cov_json: std.ArrayList(CoverageJson) = .empty;
    var cov_text: std.ArrayList(u8) = .empty;
    for (rows.items) |r| {
        const f = r.pr.forwarder orelse continue;
        const base_root = f.base_root orelse "";
        const of_link = providers.consumersOf(a, installed, r.pr, r.active, null, fwds);
        const base_pr: providers.Provider = .{ .layer = .base, .source = "", .tree = "", .target = f.target, .module = f.module, .root = base_root, .mtime = 0 };
        const of_base = if (base_root.len > 0) providers.consumersOf(a, installed, base_pr, false, null, fwds) else &[_]providers.Consumer{};
        const cov = providers.coverage(a, of_link, of_base);
        const hooked: u32 = if (hookCovers(hook_table, f)) cov.direct else 0;
        cov_json.append(a, .{ .link = f.link, .target = f.target, .through_forwarder = cov.through, .bind_base_directly = cov.direct, .follow_name = cov.name, .compiled_in = cov.built_in, .covered_by_hook = hooked }) catch oom();
        cov_text.appendSlice(a, coverageText(a, f.link, cov)) catch oom();
        if (hooked > 0) cov_text.print(a, "The loader hook covers the {d} that bind to the base copy directly: in a process that loads the hook, their loads from the base directory go to the forwarder and follow a switch without a rebuild.\n", .{hooked}) catch oom();
    }
    if (g.json_out) {
        jsonout.emit(a, ConsReport{
            .module = module,
            .kind_filter = if (o.kind) |k| @tagName(k) else null,
            .consumers_counted_in = counted,
            .providers = json_rows.items,
            .coverage = cov_json.items,
            .hook = if (hook_table != null) .{ .library = hookFiles(c, p).lib, .active_by = hookActiveBy(c, s, hookFiles(c, p)).? } else null,
        });
        return 0;
    }
    out.print(a, "Consumers are counted in: {s}. The base is not scanned.\n", .{std.mem.join(a, ", ", counted) catch oom()}) catch oom();
    out.appendSlice(a, cov_text.items) catch oom();
    return if (emit(out.items)) 0 else 1;
}

// ---- the loader hook and the mount ----------------------------------------

/// The loader hook, as `zig build` makes it for the architecture of this binary.
const forward_hook_so = @embedFile("forward_hook_so");
const hook_lib_name = "libeb-local-forward.so";
const hook_write = "eb-local forward-map --write";

/// Where `forward-map --write` puts the hook and its table in a prefix. The
/// directory is named for the architecture: a prefix that nodes of two
/// architectures share holds a hook for each.
const HookFiles = struct {
    dir: []const u8,
    lib: []const u8,
    map: []const u8,
};

fn hookFiles(c: Ctx, p: Place) HookFiles {
    const a = c.a;
    const prefix = storage.canonical(a, p.prefix, c.cwd) catch oom();
    const dir = str(a, "{s}/.eb-local/forward/{s}", .{ prefix, @tagName(@import("builtin").cpu.arch) });
    return .{ .dir = dir, .lib = str(a, "{s}/{s}", .{ dir, hook_lib_name }), .map = str(a, "{s}/{s}", .{ dir, forward_map.file_name }) };
}

/// The selected prefix as the only layer above the base. The table and the
/// mounts are those of one prefix, so they do not change with the install
/// variables of the shell that asks.
fn layerStack(c: Ctx, p: Place) providers.Stack {
    const sources = c.a.alloc(providers.Source, 1) catch oom();
    sources[0] = .{ .path = storage.canonical(c.a, p.prefix, c.cwd) catch oom(), .layer = if (p.project) .project else .user };
    return .{ .repo = cvmfs.repository(c.env).path, .sources = sources };
}

/// `--target` of `forward-map` and `forward-exec`, as a subdirectory. Null
/// selects every CPU-target tree of the prefix: no detection runs.
fn mapTarget(c: Ctx, explicit: ?[]const u8) ?[]const u8 {
    const t = explicit orelse return null;
    return switch (cpumask.resolveTarget(c.a, t)) {
        .subdir => |sd| sd,
        .refused => |m| die("--target {s}: {s}", .{ t, m }),
    };
}

/// The base directory a forwarder stands in front of: the one `providers`
/// found, else the same name in the base tree of the forwarder's own tree.
fn forwardBase(a: Allocator, st: providers.Stack, f: providers.Forwarder) ?[]const u8 {
    if (f.base_root) |r| return r;
    const at = std.mem.lastIndexOf(u8, f.tree, "/versions/") orelse return null;
    const cand = str(a, "{s}{s}/software/{s}", .{ st.repo, f.tree[at..], f.module });
    return if (isDir(cand)) cand else null;
}

const MapRowJson = struct {
    module: []const u8,
    target: []const u8,
    base: []const u8,
    forwarder: []const u8,
};

/// The table of a prefix: a row per forwarder that has a base copy.
const MapPlan = struct {
    rows: []const forward_map.Entry,
    detail: []const MapRowJson,
    /// The forwarders left out, each with the reason.
    skipped: []const []const u8,
    text: []const u8,
};

fn forwardMapPlan(c: Ctx, st: providers.Stack, target: ?[]const u8) MapPlan {
    const a = c.a;
    var rows: std.ArrayList(forward_map.Entry) = .empty;
    var detail: std.ArrayList(MapRowJson) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    for (providers.listForwarders(a, st, target)) |f| {
        const base = forwardBase(a, st, f) orelse {
            skipped.append(a, str(a, "{s} [{s}]: the base has no copy, so no load names a base path", .{ f.module, f.target })) catch oom();
            continue;
        };
        if (!forward_map.usable(base) or !forward_map.usable(f.link)) {
            skipped.append(a, str(a, "{s} [{s}]: a path with a tab or a line break, or of {d} bytes or more, cannot be a row", .{ f.module, f.target, forward_map.max_path })) catch oom();
            continue;
        }
        var dup = false;
        for (rows.items) |r| if (std.mem.eql(u8, r.from, base)) {
            dup = true;
        };
        if (dup) continue;
        rows.append(a, .{ .from = base, .to = f.link }) catch oom();
        detail.append(a, .{ .module = f.module, .target = f.target, .base = base, .forwarder = f.link }) catch oom();
    }
    return .{ .rows = rows.items, .detail = detail.items, .skipped = skipped.items, .text = forward_map.render(a, rows.items, target) catch oom() };
}

fn readLimit(a: Allocator, path: []const u8, limit: usize) ?[]const u8 {
    const f = fsx.openRegular(fsx.cwd, path, true) catch return null;
    defer sys.close(f.fd);
    return fsx.readAll(a, f.fd, limit) catch null;
}

/// The hook and the table of a prefix, as they are on disk.
const HookState = struct {
    lib_present: bool = false,
    /// The hook on disk is the one this binary carries.
    lib_current: bool = false,
    map_text: ?[]const u8 = null,
    map_parses: bool = false,
    map_rows: usize = 0,
    /// The table is not what the forwarders on disk make, for the target it names.
    stale: bool = false,

    fn label(h: HookState) []const u8 {
        if (h.map_text == null) return "missing";
        if (!h.map_parses) return "malformed";
        return if (h.stale) "stale" else "current";
    }
};

fn hookState(c: Ctx, st: providers.Stack, files: HookFiles) HookState {
    const a = c.a;
    var h: HookState = .{};
    if (readLimit(a, files.lib, 8 << 20)) |bytes| {
        h.lib_present = true;
        h.lib_current = std.mem.eql(u8, bytes, forward_hook_so);
    } else h.lib_present = isFile(files.lib);
    const text = readLimit(a, files.map, forward_map.max_bytes + 1) orelse {
        // A table past the limit is there, and is no table.
        if (isFile(files.map)) h.map_text = "";
        return h;
    };
    h.map_text = text;
    const table = a.create(forward_map.Table) catch oom();
    table.* = .{};
    if (forward_map.parse(text, table)) |_| {
        h.map_parses = true;
        h.map_rows = table.len;
    } else |_| {}
    h.stale = !std.mem.eql(u8, text, forwardMapPlan(c, st, forward_map.targetOf(text)).text);
    return h;
}

/// Why `env` and `dev` do not name the hook of this prefix in `LD_AUDIT`, or
/// null when it meets the rule of `hook_trust`.
fn hookRefusal(c: Ctx, files: HookFiles) ?hook_trust.Refusal {
    return hook_trust.refusal(c.a, files.dir, files.lib, files.map, forward_hook_so, callerUid(c));
}

const hook_rule = "eb-local env and eb-local dev name a hook in LD_AUDIT only where you or root own the hook, its table and every directory above them and no one else can write to any of them, because the loader runs the hook in every process of the shell";

/// What to do about a refusal.
fn hookRemedy(r: hook_trust.Refusal) []const u8 {
    return switch (r.kind) {
        .content => "Write the hook again with: " ++ hook_write,
        .access => hook_rule ++ ". A prefix that a group writes to cannot meet that; there, eb-local forward-exec reaches the same consumers",
    };
}

/// Why processes started from here load the hook of this prefix: `LD_AUDIT`
/// names it, or `forwarders.hook` makes `env` and `dev` export it. Null when
/// neither holds.
fn hookActiveBy(c: Ctx, s: config.Settings, files: HookFiles) ?[]const u8 {
    if (nonEmpty(c.env.get("LD_AUDIT"))) |v| {
        var it = std.mem.tokenizeAny(u8, v, ": ");
        while (it.next()) |entry| if (std.mem.eql(u8, entry, files.lib)) return "LD_AUDIT in this shell";
    }
    if (s.forwarders_hook.value == .env) return str(c.a, "forwarders.hook = env [{s}]", .{s.forwarders_hook.from});
    return null;
}

/// The table an active hook of this prefix reads, parsed: the file
/// `EB_LOCAL_FORWARD_MAP` names in this shell when `LD_AUDIT` loads the hook
/// here, else the one beside the hook. Null when the hook is not active, is
/// missing, or has no table it accepts.
fn activeHookTable(c: Ctx, s: config.Settings, p: Place) ?*const forward_map.Table {
    const a = c.a;
    const files = hookFiles(c, p);
    const by = hookActiveBy(c, s, files) orelse return null;
    if (!isFile(files.lib)) return null;
    // The setting loads a hook only through `env` and `dev`, which name none
    // that fails the rule.
    if (!std.mem.startsWith(u8, by, "LD_AUDIT") and hookRefusal(c, files) != null) return null;
    const path = nonEmpty(c.env.get(forward_map.env_name)) orelse files.map;
    const text = readLimit(a, path, forward_map.max_bytes + 1) orelse return null;
    const table = a.create(forward_map.Table) catch oom();
    table.* = .{};
    forward_map.parse(text, table) catch return null;
    return table;
}

/// The hook's table sends a load from the base copy of `f` to its link.
fn hookCovers(table: ?*const forward_map.Table, f: providers.Forwarder) bool {
    const t = table orelse return false;
    const base = f.base_root orelse return false;
    for (t.rows()) |row| if (std.mem.eql(u8, row.from, base)) return std.mem.eql(u8, row.to, f.link);
    return false;
}

/// The value `LD_AUDIT` gets: the hook first, then each auditor the shell
/// already named, in its order and without a second copy of the hook. The
/// loader takes a colon-separated list and asks the auditors in that order.
fn auditValue(a: Allocator, lib: []const u8, current: ?[]const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, lib) catch oom();
    var it = std.mem.tokenizeScalar(u8, current orelse "", ':');
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry, lib)) continue;
        out.append(a, ':') catch oom();
        out.appendSlice(a, entry) catch oom();
    }
    return out.items;
}

test "auditValue puts the hook first and keeps the auditors the shell named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/p/hook.so", auditValue(a, "/p/hook.so", null));
    try std.testing.expectEqualStrings("/p/hook.so", auditValue(a, "/p/hook.so", "/p/hook.so"));
    try std.testing.expectEqualStrings("/p/hook.so:/opt/spindle.so", auditValue(a, "/p/hook.so", "/opt/spindle.so"));
    try std.testing.expectEqualStrings("/p/hook.so:/a.so:/b.so", auditValue(a, "/p/hook.so", "/a.so:/p/hook.so::/b.so"));
}

/// The lines `env` and `dev` add when `forwarders.hook` is `env`, or "" with
/// the reason on standard error: a file is missing, or the hook fails the
/// rule of `hook_trust`. `pure` drops the auditors the shell named, as the
/// lines before these unset `LD_AUDIT`.
fn hookEnvLines(c: Ctx, s: config.Settings, p: Place, pure: bool) []const u8 {
    if (s.forwarders_hook.value != .env) return "";
    const a = c.a;
    const files = hookFiles(c, p);
    const h = hookState(c, layerStack(c, p), files);
    if (!h.lib_present or h.map_text == null) {
        warn("forwarders.hook is env [{s}] and {s} is missing, so the lines set no LD_AUDIT; write it with: {s}", .{ s.forwarders_hook.from, if (h.lib_present) files.map else files.lib, hook_write });
        return "";
    }
    if (hookRefusal(c, files)) |r| {
        warn("forwarders.hook is env [{s}] and {s}, so the lines set no LD_AUDIT. {s}.", .{ s.forwarders_hook.from, r.text, hookRemedy(r) });
        return "";
    }
    if (!h.map_parses) {
        warn("forwarders.hook is env [{s}] and the hook accepts no table in {s}, so it rewrites nothing; write it again with: {s}", .{ s.forwarders_hook.from, files.map, hook_write });
    } else if (h.stale) {
        warn("{s} is not what the forwarders of {s} make; the hook follows the table until this runs: {s}", .{ files.map, p.prefix, hook_write });
    }
    const audit = auditValue(a, files.lib, if (pure) null else c.env.get("LD_AUDIT"));
    return str(a, "export LD_AUDIT={s}\nexport {s}={s}\n", .{ q(a, audit), forward_map.env_name, q(a, files.map) });
}

/// Write the hook and the table of `plan`. The hook is replaced only when
/// its bytes differ, and both by a rename, so a process that has either
/// mapped or open keeps the file it has.
fn writeHookFiles(c: Ctx, p: Place, files: HookFiles, plan: MapPlan) void {
    const a = c.a;
    if (!forward_map.fits(plan.text)) die("the table of {s} has {d} rows in {d} bytes, past what the hook reads ({d} rows, {d} bytes); nothing was written. --target restricts it to one CPU target.", .{ p.prefix, plan.rows.len, plan.text.len, forward_map.max_entries, forward_map.max_bytes });
    _ = linux.syscall1(.umask, buildUmask(p));
    common.atomic.makedirs(files.dir) catch |e| die("cannot make {s} ({s})", .{ files.dir, storage.describeError(e) });
    const current = if (readLimit(a, files.lib, 8 << 20)) |bytes| std.mem.eql(u8, bytes, forward_hook_so) else false;
    // Each file goes through a temporary name with a random part, made with
    // O_EXCL: a name another writer of the directory can predict lets that
    // writer hold the place and stop every later write.
    const dir = fsx.openDir(fsx.cwd, files.dir, false) catch |e| die("cannot open {s} ({s})", .{ files.dir, storage.describeError(e) });
    defer sys.close(dir);
    for ([_]struct { path: []const u8, name: []const u8, data: []const u8, mode: u32, skip: bool }{
        .{ .path = files.lib, .name = hook_lib_name, .data = forward_hook_so, .mode = 0o755, .skip = current },
        .{ .path = files.map, .name = forward_map.file_name, .data = plan.text, .mode = 0o644, .skip = false },
    }) |w| {
        if (w.skip) continue;
        var why: common.atomic.Why = .{};
        defer why.deinit(a);
        common.atomic.atomicWriteAtWhy(a, dir, w.name, w.data, w.mode, &why) catch |e|
            die("cannot write {s}: {s}", .{ w.path, if (why.msg.len > 0) why.msg else storage.describeError(e) });
    }
}

/// After a forwarder was added: a table that exists is written again for the
/// target it names, so the hook covers the new name. The line goes to
/// standard error, which leaves standard output to the program that ran.
fn refreshForwardMap(c: Ctx, p: Place) void {
    const files = hookFiles(c, p);
    const text = readLimit(c.a, files.map, forward_map.max_bytes + 1) orelse return;
    const plan = forwardMapPlan(c, layerStack(c, p), forward_map.targetOf(text));
    if (std.mem.eql(u8, text, plan.text)) return;
    if (!forward_map.fits(plan.text)) {
        warn("{s} is stale and its new table is past what the hook reads; see: eb-local forward-map --explain", .{files.map});
        return;
    }
    writeHookFiles(c, p, files, plan);
    cli.err("eb-local: wrote {s} again: {d} row(s) for the loader hook\n", .{ files.map, plan.rows.len });
}

const ForwardMapEnv = struct { LD_AUDIT: []const u8, EB_LOCAL_FORWARD_MAP: []const u8 };
const ForwardMapReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "forward-map",
    prefix: []const u8,
    /// The CPU target the table is restricted to; null for every target tree.
    target: ?[]const u8,
    hook: []const u8,
    map: []const u8,
    written: bool,
    /// The table on disk against the forwarders: missing, current, stale or malformed.
    state: []const u8,
    hook_present: bool,
    hook_current: bool,
    rows: []const MapRowJson,
    skipped: []const []const u8,
    environment: ForwardMapEnv,
    linker_flag: []const u8,
    /// `forwarders.hook`.
    setting: []const u8,
};

/// `forward-map`: the table of the selected prefix, on standard output or,
/// with `--write`, beside a copy of the hook.
fn cmdForwardMap(c: Ctx, s: config.Settings, g: Global, o: ForwardOpts) u8 {
    const a = c.a;
    const p = place(c, s);
    const st = layerStack(c, p);
    const target = mapTarget(c, o.target);
    const files = hookFiles(c, p);
    const plan = forwardMapPlan(c, st, target);
    const write = o.write and !o.explain;
    if (write) writeHookFiles(c, p, files, plan);
    const h = hookState(c, st, files);
    const flag = str(a, "-Wl,--depaudit={s}", .{files.lib});
    if (g.json_out) {
        jsonout.emit(a, ForwardMapReport{
            .prefix = st.sources[0].path,
            .target = target,
            .hook = files.lib,
            .map = files.map,
            .written = write,
            .state = h.label(),
            .hook_present = h.lib_present,
            .hook_current = h.lib_current,
            .rows = plan.detail,
            .skipped = plan.skipped,
            .environment = .{ .LD_AUDIT = files.lib, .EB_LOCAL_FORWARD_MAP = files.map },
            .linker_flag = flag,
            .setting = @tagName(s.forwarders_hook.value),
        });
        return 0;
    }
    const exports = str(a, "export LD_AUDIT={s}\nexport {s}={s}\n", .{ q(a, files.lib), forward_map.env_name, q(a, files.map) });
    var out: std.ArrayList(u8) = .empty;
    if (o.explain) {
        out.appendSlice(a, "# eb-local forward-map --explain: the table, the files and the variables. Nothing was written.\n") catch oom();
        out.print(a, "# {d} forwarder(s) of {s}, for {s}, stand in front of a base copy. A load from the base directory goes to the forwarder:\n", .{ plan.rows.len, st.sources[0].path, target orelse "every CPU target" }) catch oom();
        for (plan.detail) |r| out.print(a, "#   {s} [{s}]  {s} -> {s}\n", .{ r.module, r.target, r.base, r.forwarder }) catch oom();
        for (plan.skipped) |line| out.print(a, "#   left out: {s}\n", .{line}) catch oom();
        out.print(a, "# --write puts the hook at {s} ({d} bytes) and the table at {s}.\n", .{ files.lib, forward_hook_so.len, files.map }) catch oom();
        out.print(a, "# On disk the hook is {s} and the table is {s}.\n", .{ if (!h.lib_present) "missing" else if (h.lib_current) "current" else "not the one this eb-local carries", h.label() }) catch oom();
        const refused: ?hook_trust.Refusal = if (s.forwarders_hook.value == .env and h.lib_present and h.map_text != null) hookRefusal(c, files) else null;
        out.print(a, "# forwarders.hook is {s} [{s}]: eb-local env and eb-local dev {s}.\n", .{ @tagName(s.forwarders_hook.value), s.forwarders_hook.from, if (s.forwarders_hook.value != .env or refused != null) "set neither variable" else "export the two variables below" }) catch oom();
        if (refused) |r| out.print(a, "# They set neither because {s}. {s}.\n", .{ r.text, hookRemedy(r) }) catch oom();
        out.appendSlice(a, "# The dynamic loader of every process that has these variables loads the hook. A set-user-ID program ignores it.\n") catch oom();
        out.appendSlice(a, exports) catch oom();
        out.print(a, "# A program linked with this flag loads the hook without the variables, and reads {s} beside the hook:\n#   {s}\n", .{ forward_map.file_name, flag }) catch oom();
        return if (emit(out.items)) 0 else 1;
    }
    for (plan.skipped) |line| warn("left out of the table: {s}", .{line});
    if (!write) return if (emit(plan.text)) 0 else 1;
    out.print(a, "eb-local: wrote the loader hook {s} and its table of {d} row(s), {s}.\n", .{ files.lib, plan.rows.len, files.map }) catch oom();
    if (s.forwarders_hook.value == .env) {
        if (hookRefusal(c, files)) |r| {
            out.print(a, "eb-local: forwarders.hook is env [{s}] and {s}, so eb-local env and eb-local dev set no LD_AUDIT. {s}.\n", .{ s.forwarders_hook.from, r.text, hookRemedy(r) }) catch oom();
        } else {
            out.print(a, "eb-local: forwarders.hook is env [{s}]: eb-local env and eb-local dev export LD_AUDIT and {s}.\n", .{ s.forwarders_hook.from, forward_map.env_name }) catch oom();
        }
    } else {
        out.appendSlice(a, "eb-local: to load it in a shell or a job, set both variables, or set forwarders.hook to env and use eb-local env:\n") catch oom();
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, exports, "\n"), '\n');
        while (lines.next()) |line| out.print(a, "  {s}\n", .{line}) catch oom();
    }
    return if (emit(out.items)) 0 else 1;
}

/// `doctor`: the loader hook of the selected prefix, when something asks for
/// it: `forwarders.hook`, an `LD_AUDIT` that names a hook, or its files on disk.
fn doctorHook(c: Ctx, s: config.Settings, p: Place, out: *std.ArrayList(u8), lines: ?*std.ArrayList(DoctorLine)) void {
    const a = c.a;
    const files = hookFiles(c, p);
    const by = hookActiveBy(c, s, files);
    var foreign_hook: ?[]const u8 = null;
    if (nonEmpty(c.env.get("LD_AUDIT"))) |v| {
        var it = std.mem.tokenizeAny(u8, v, ": ");
        while (it.next()) |entry| {
            if (std.mem.eql(u8, std.fs.path.basename(entry), hook_lib_name) and !std.mem.eql(u8, entry, files.lib)) foreign_hook = entry;
        }
    }
    const h = hookState(c, layerStack(c, p), files);
    if (by == null and foreign_hook == null and !h.lib_present and h.map_text == null) return;
    if (foreign_hook) |lib| {
        if (!isFile(lib)) note(a, out, lines, "warn", "LD_AUDIT names the loader hook {s}, which does not exist; the loader reports it on standard error in every process and loads nothing", .{lib});
    }
    const why = by orelse {
        if (h.lib_present or h.map_text != null) note(a, out, lines, "info", "the loader hook of {s} is written ({s}) and nothing loads it: forwarders.hook is off [{s}] and LD_AUDIT does not name it", .{ p.prefix, files.dir, s.forwarders_hook.from });
        return;
    };
    if (!h.lib_present) {
        note(a, out, lines, "warn", "the loader hook {s} is missing ({s}); consumers that reach a forwarded module through a base library get the base copy. Write it with: {s}", .{ files.lib, why, hook_write });
    } else if (hookLoadFault(c, files.lib)) |fault| {
        note(a, out, lines, "warn", "the loader hook {s} cannot be loaded ({s}): {s}. Write it again with: {s}", .{ files.lib, why, fault, hook_write });
    } else if (hookRefusal(c, files)) |r| {
        note(a, out, lines, "warn", "the loader hook {s} is not trusted ({s}): {s}. {s}", .{ files.lib, why, r.text, hookRemedy(r) });
    } else if (!h.lib_current) {
        note(a, out, lines, "info", "the loader hook {s} is not the one this eb-local carries; {s} replaces it", .{ files.lib, hook_write });
    }
    const in_env = std.mem.startsWith(u8, why, "LD_AUDIT");
    if (h.lib_present and h.map_text != null) {
        if (hookRefusal(c, files)) |r| {
            if (!in_env) {
                note(a, out, lines, "warn", "eb-local env and eb-local dev set no LD_AUDIT ({s}): {s}. {s}", .{ why, r.text, hookRemedy(r) });
            } else if (r.kind == .access) {
                note(a, out, lines, "warn", "LD_AUDIT loads a loader hook that someone else can replace: {s}. Unset LD_AUDIT. {s}", .{ r.text, hookRemedy(r) });
            }
        }
    }
    if (h.map_text == null) {
        note(a, out, lines, "warn", "the loader hook has no table: {s} is missing ({s}), so it rewrites nothing. Write it with: {s}", .{ files.map, why, hook_write });
    } else if (!h.map_parses) {
        note(a, out, lines, "warn", "the loader hook accepts no table in {s}: it is malformed or past {d} rows or {d} bytes, so it rewrites nothing. Write it again with: {s}", .{ files.map, forward_map.max_entries, forward_map.max_bytes, hook_write });
    } else if (h.stale) {
        note(a, out, lines, "warn", "{s} is stale: it is not what the forwarders of {s} make, so the hook misses or misdirects a name. Write it again with: {s}", .{ files.map, p.prefix, hook_write });
    } else if (h.map_rows == 0 and in_env) {
        note(a, out, lines, "warn", "LD_AUDIT loads the loader hook in every process and its table {s} is empty: {s} has no forwarder with a base copy. Unset LD_AUDIT, or adopt a name", .{ files.map, p.prefix });
    } else if (h.map_rows == 0) {
        note(a, out, lines, "info", "the loader hook's table {s} is empty: {s} has no forwarder with a base copy", .{ files.map, p.prefix });
    } else {
        note(a, out, lines, "ok  ", "the loader hook {s} has a current table of {d} row(s) ({s})", .{ files.lib, h.map_rows, why });
    }
    if (nonEmpty(c.env.get(forward_map.env_name))) |named| {
        if (!std.mem.eql(u8, named, files.map)) note(a, out, lines, "info", "{s} names {s}, not the table beside the hook; the hook reads the one the variable names", .{ forward_map.env_name, named });
    }
}

/// Why the dynamic loader refuses `lib` as an audit library, from one run of
/// `true` with `LD_AUDIT` set: the loader names a library it cannot use on
/// standard error and goes on. Null when it loads, or when the run could not
/// be made.
fn hookLoadFault(c: Ctx, lib: []const u8) ?[]const u8 {
    const a = c.a;
    const fd = sys.openat(fsx.cwd, lib, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch return "the loader hook cannot be opened";
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch return "the loader hook cannot be inspected";
    if (!st.isReg() or st.size != forward_hook_so.len) return "the loader hook is not the file this eb-local carries";
    const body = fsx.readAll(a, fd, forward_hook_so.len) catch return "the loader hook cannot be read";
    if (!std.mem.eql(u8, body, forward_hook_so)) return "the loader hook is not the file this eb-local carries";
    const probe = "/bin/true";
    var env = std.process.Environ.Map.init(a);
    env.put("PATH", "/usr/bin:/bin") catch oom();
    env.put("LD_AUDIT", lib) catch oom();
    const r = proc.run(a, probe, &.{probe}, envpOf(a, &env), .{ .stdout_limit = 4096, .stderr_limit = 8192, .timeout_ms = 10_000 }) catch return "the loader probe could not be run";
    const text = std.mem.trim(u8, r.stderr, " \n");
    if (std.mem.indexOf(u8, text, lib) == null) return null;
    return a.dupe(u8, text) catch oom();
}

/// The directory of the state files of shared namespaces: one that is local
/// to the node where there is one.
fn forwardRuntimeDir(c: Ctx) []const u8 {
    if (nonEmpty(c.env.get("XDG_RUNTIME_DIR"))) |d| {
        if (d[0] == '/' and isDir(d)) return str(c.a, "{s}/eb-local-forward", .{std.mem.trimEnd(u8, d, "/")});
    }
    const uid = linux.getuid();
    if (isDir("/dev/shm")) return str(c.a, "/dev/shm/eb-local-forward-{d}", .{uid});
    return str(c.a, "{s}/eb-local-forward-{d}", .{ nonEmpty(c.env.get("TMPDIR")) orelse "/tmp", uid });
}

/// The share key when none is given: the tasks of one Slurm job, else of one
/// PMIx namespace, share a namespace on a node.
fn forwardShareKey(c: Ctx) ?[]const u8 {
    for ([_][2][]const u8{ .{ "SLURM_JOB_ID", "slurm" }, .{ "PMIX_NAMESPACE", "pmix" } }) |kv| {
        const v = nonEmpty(c.env.get(kv[0])) orelse continue;
        const key = std.fmt.allocPrint(c.a, "{s}-{s}", .{ kv[1], v[0..@min(v.len, 80)] }) catch oom();
        for (key) |*ch| if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '.' and ch.* != '_' and ch.* != '-') {
            ch.* = '_';
        };
        return key;
    }
    return null;
}

/// `forward-exec`: a command in a namespace where each forwarder of the
/// selected prefix that points away from the base has its target bound
/// read-only over the base directory.
fn cmdForwardExec(c: Ctx, s: config.Settings, o: ForwardOpts) u8 {
    const a = c.a;
    // `locate`, not `place`: a wrapper that runs once per task prints no
    // advice about the project directory.
    const p = locate(c, s);
    const st = layerStack(c, p);
    const target = mapTarget(c, o.target);
    var binds: std.ArrayList(mirror.BindOver) = .empty;
    var notes: std.ArrayList(u8) = .empty;
    for (providers.listForwarders(a, st, target)) |f| {
        if (f.target_kind == .base) {
            notes.print(a, "# {s} [{s}]: points at the base; no mount\n", .{ f.module, f.target }) catch oom();
            continue;
        }
        const base = forwardBase(a, st, f) orelse {
            notes.print(a, "# {s} [{s}]: the base has no copy; nothing to cover\n", .{ f.module, f.target }) catch oom();
            continue;
        };
        if (!f.target_present) {
            warn("forwarder {s} [{s}] points at {s}, which does not exist; {s} stays the base copy", .{ f.module, f.target, f.resolved, base });
            continue;
        }
        notes.print(a, "# {s} [{s}]: {s} over {s}\n", .{ f.module, f.target, f.resolved, base }) catch oom();
        binds.append(a, .{ .target = base, .source = f.resolved }) catch oom();
    }
    if (o.share) |k| if (!forward_exec.validKey(k)) die("--share takes a key of letters, digits, '.', '_' and '-', at most 100 bytes; got '{s}'", .{k});
    const share: ?[]const u8 = if (o.no_share) null else (o.share orelse forwardShareKey(c));
    const runtime_dir = forwardRuntimeDir(c);
    if (o.explain or o.dry_run) {
        if (o.extra.len == 0) die("forward-exec takes a command: eb-local forward-exec [OPTION]... [--] COMMAND [ARGUMENT]...", .{});
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "# eb-local forward-exec {s}: what it would run. Nothing was run.\n", .{if (o.explain) "--explain" else "--dry-run"}) catch oom();
        out.print(a, "# {d} forwarder(s) of {s}, for {s}, point away from the base. Each target is bound read-only over the base directory, in a user and mount namespace:\n", .{ binds.items.len, st.sources[0].path, target orelse "every CPU target" }) catch oom();
        out.appendSlice(a, notes.items) catch oom();
        const cmd = commandText(a, o.extra);
        if (binds.items.len == 0) {
            out.print(a, "# With no mount to make, the command runs as it is:\n{s}\n", .{cmd}) catch oom();
            return if (emit(out.items)) 0 else 1;
        }
        if (share) |k| {
            out.print(a, "# Tasks that start with the share key {s} on one node use one namespace, recorded in {s}/{s}@NODE.ns;\n# --no-share gives each task its own, and tasks in separate user namespaces cannot use shared memory between them.\n", .{ k, runtime_dir, k }) catch oom();
        } else out.appendSlice(a, "# This task gets a namespace of its own: no share key (--share KEY, SLURM_JOB_ID or PMIX_NAMESPACE).\n") catch oom();
        out.appendSlice(a, "# The same mounts with bubblewrap, a namespace per call:\nbwrap --dev-bind / /") catch oom();
        for (binds.items) |b| out.print(a, " --ro-bind {s} {s}", .{ q(a, b.source), q(a, b.target) }) catch oom();
        out.print(a, " -- {s}\n", .{cmd}) catch oom();
        out.appendSlice(a, "# The same with util-linux, a namespace per call; the mounts stay writable where the target is:\nunshare --user --map-root-user --mount sh -c '") catch oom();
        for (binds.items) |_| out.appendSlice(a, "mount --bind \"$1\" \"$2\" && shift 2 && ") catch oom();
        out.appendSlice(a, "exec \"$@\"' sh") catch oom();
        for (binds.items) |b| out.print(a, " {s} {s}", .{ q(a, b.source), q(a, b.target) }) catch oom();
        out.print(a, " {s}\n", .{cmd}) catch oom();
        return if (emit(out.items)) 0 else 1;
    }
    if (share == null and binds.items.len > 0) {
        for ([_][]const u8{ "PMIX_NAMESPACE", "PMIX_RANK", "PMI_RANK", "OMPI_COMM_WORLD_SIZE" }) |name| if (c.env.get(name) != null) {
            warn("forward-exec: {s} is set and this task gets a user namespace of its own. Tasks in separate user namespaces cannot open each other's /proc files, so an MPI library loses its shared-memory transport between the ranks of a node. Share one namespace (drop --no-share), or use the loader hook: eb-local forward-map --explain", .{name});
            break;
        };
    }
    return forward_exec.run(a, c.env, c.envp, .{
        .binds = binds.items,
        .share = share,
        .runtime_dir = runtime_dir,
        .command = o.extra,
        .cwd = c.cwd,
    });
}

// ---- adopt, takeover and giveback -----------------------------------------

/// The options of `adopt`, `takeover` and `giveback`.
const ForwardOpts = struct {
    /// `NAME/VERSION` of `adopt` and `giveback`.
    module: ?[]const u8 = null,
    /// The easyconfig of `takeover`.
    easyconfig: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    end_condition: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    target: ?[]const u8 = null,
    dry_run: bool = false,
    explain: bool = false,
    all_listed: bool = false,
    expect_lib_change: bool = false,
    /// `forward-map --write`.
    write: bool = false,
    /// `forward-exec --share KEY`.
    share: ?[]const u8 = null,
    /// `forward-exec --no-share`.
    no_share: bool = false,
    /// `rebind --only NAME/VERSION`, each a consumer tree to rewrite.
    only: []const []const u8 = &.{},
    /// Arguments after `--`, for the other tool; the command of `forward-exec`.
    extra: []const []const u8 = &.{},
};

const stage_tool = "eb-staged-rebuild";

/// Where one CPU target's trees are, in the selected layer and in the base
/// stack.
const ForwardPlace = struct {
    layer: providers.Layer,
    prefix: []const u8,
    version: []const u8,
    target: []const u8,
    /// `PREFIX/versions/VERSION/software/linux/TARGET`.
    tree: []const u8,
    software: []const u8,
    modules: []const u8,
    repo: []const u8,
    /// The same tree in the base repository.
    base_tree: []const u8,

    fn base(self: ForwardPlace, a: Allocator, module: []const u8) []const u8 {
        return str(a, "{s}/software/{s}", .{ self.base_tree, module });
    }
    fn baseModuleFile(self: ForwardPlace, a: Allocator, module: []const u8) []const u8 {
        return str(a, "{s}/modules/all/{s}.lua", .{ self.base_tree, module });
    }
    fn live(self: ForwardPlace, a: Allocator, module: []const u8) []const u8 {
        return str(a, "{s}/software/{s}", .{ self.tree, module });
    }
};

/// The CPU target a forwarding command works for: `--target`, else the
/// subdirectory of the loaded EESSI, else what EESSI's detection says here.
fn forwardTarget(c: Ctx, explicit: ?[]const u8) []const u8 {
    if (explicit) |t| return switch (cpumask.resolveTarget(c.a, t)) {
        .subdir => |sd| sd,
        .refused => |m| die("--target {s}: {s}", .{ t, m }),
    };
    if (nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR"))) |t| return std.mem.trimEnd(u8, t, "/");
    if (hostSubdir(c)) |t| return t;
    die("the CPU target is unknown: EESSI_SOFTWARE_SUBDIR is not set and EESSI's detection did not run; give --target TARGET", .{});
}

fn forwardPlace(c: Ctx, p: Place, target: []const u8) ForwardPlace {
    const a = c.a;
    const prefix = storage.canonical(a, p.prefix, c.cwd) catch oom();
    const eessi_version = nonEmpty(c.env.get("EESSI_VERSION")) orelse providers.default_eessi_version;
    const repo = cvmfs.repository(c.env).path;
    const rel = str(a, "versions/{s}/software/linux/{s}", .{ eessi_version, target });
    const tree = str(a, "{s}/{s}", .{ prefix, rel });
    return .{
        .layer = if (p.project) .project else .user,
        .prefix = prefix,
        .version = eessi_version,
        .target = target,
        .tree = tree,
        .software = str(a, "{s}/software", .{tree}),
        .modules = str(a, "{s}/modules", .{tree}),
        .repo = repo,
        .base_tree = str(a, "{s}/{s}", .{ repo, rel }),
    };
}

/// The words of `forward` for one module: the layer's software and module
/// trees, the base tree and module file, and the base repository as the
/// trusted root.
fn forwardArgv(a: Allocator, program: []const u8, fp: ForwardPlace, module: []const u8, o: ForwardOpts, json: bool, reason: []const u8) []const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    v.appendSlice(a, &.{
        program,         "forward",
        "--software",    fp.software,
        "--modules",     fp.modules,
        "--module",      module,
        "--to",          fp.base(a, module),
        "--module-file", fp.baseModuleFile(a, module),
        "--base-root",   fp.repo,
        "--reason",      reason,
    }) catch oom();
    if (o.end_condition) |e| v.appendSlice(a, &.{ "--end-condition", e }) catch oom();
    if (o.expect_lib_change) v.append(a, "--expect-lib-change") catch oom();
    if (o.dry_run) v.append(a, "--dry-run") catch oom();
    if (json) v.append(a, "--json") catch oom();
    return v.items;
}

fn commandText(a: Allocator, argv: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (argv, 0..) |x, i| out.print(a, "{s}{s}", .{ if (i == 0) "" else " ", q(a, x) }) catch oom();
    return out.items;
}

/// The eb-staged-rebuild program: the setting, else the first on PATH.
const StageTool = struct {
    /// What a command line starts with.
    path: []const u8,
    /// Why it cannot run; empty when it can.
    why: []const u8,
};

fn stageTool(c: Ctx, s: config.Settings) StageTool {
    const a = c.a;
    if (s.tools_eb_staged_rebuild.value.len > 0) {
        const path = s.tools_eb_staged_rebuild.value;
        const st = fsx.statAt(fsx.cwd, path, true) catch return .{ .path = path, .why = str(a, "tools.eb_staged_rebuild [{s}] names {s}, which does not exist", .{ s.tools_eb_staged_rebuild.from, path }) };
        if (!st.isReg() or st.mode & 0o111 == 0) return .{ .path = path, .why = str(a, "tools.eb_staged_rebuild [{s}] names {s}, which is not an executable file", .{ s.tools_eb_staged_rebuild.from, path }) };
        return .{ .path = path, .why = "" };
    }
    if (proc.which(a, stage_tool, c.env.get("PATH") orelse "") catch null) |found| return .{ .path = found, .why = "" };
    return .{ .path = stage_tool, .why = stage_tool ++ " is not on PATH; set tools.eb_staged_rebuild or EB_LOCAL_TOOLS_EB_STAGED_REBUILD to its path" };
}

/// The refusal for a missing tool: why, and each command that would have run.
fn missingStageTool(why: []const u8, commands: []const []const u8) u8 {
    cli.err("eb-local: {s}. The command that would have run:\n", .{why});
    for (commands) |cmd| cli.err("  {s}\n", .{cmd});
    return 2;
}

/// `--explain`: the command, and the environment it gets.
fn explainForward(c: Ctx, what: []const u8, st: StageTool, commands: []const []const u8) u8 {
    var out: std.ArrayList(u8) = .empty;
    out.print(c.a, "# eb-local --explain {s}: the command it runs. Nothing was run.\n", .{what}) catch oom();
    if (st.why.len > 0) out.print(c.a, "# {s}.\n", .{st.why}) catch oom();
    out.appendSlice(c.a, "# The environment is the one eb-local was started with; it sets nothing.\n") catch oom();
    for (commands) |cmd| out.print(c.a, "{s}\n", .{cmd}) catch oom();
    return if (emit(out.items)) 0 else 1;
}

/// The coverage of the forwarder of `module` in the selected layer, from the
/// consumers of its link and of its base copy, as `consumers` counts them.
const ForwardCoverage = struct {
    forwarder: providers.Forwarder,
    coverage: providers.Coverage,
};

fn forwardCoverage(c: Ctx, st: providers.Stack, fp: ForwardPlace, module: []const u8) ?ForwardCoverage {
    const a = c.a;
    const entries = providers.gather(a, st, .{ .names = &.{module}, .target = fp.target }, false);
    var unwritable: std.ArrayList([]const u8) = .empty;
    const installed = providers.loadInstalled(a, st, fp.target, true, &unwritable);
    warnUnwritable(unwritable.items);
    const fwds = providers.listForwarders(a, st, fp.target);
    for (entries) |e| for (e.providers, 0..) |pr, i| {
        const f = pr.forwarder orelse continue;
        if (pr.layer != fp.layer or !std.mem.eql(u8, pr.target, fp.target)) continue;
        return .{ .forwarder = f, .coverage = coverageOf(a, installed, fwds, pr, i == 0, f) };
    };
    return null;
}

/// What the switch of a forwarder reaches.
fn coverageOf(a: Allocator, installed: []const providers.Installed, fwds: []const providers.Forwarder, pr: providers.Provider, active: bool, f: providers.Forwarder) providers.Coverage {
    const base_root = f.base_root orelse "";
    const of_link = providers.consumersOf(a, installed, pr, active, null, fwds);
    const base_pr: providers.Provider = .{ .layer = .base, .source = "", .tree = "", .target = f.target, .module = f.module, .root = base_root, .mtime = 0 };
    const of_base = if (base_root.len > 0) providers.consumersOf(a, installed, base_pr, false, null, fwds) else &[_]providers.Consumer{};
    return providers.coverage(a, of_link, of_base);
}

/// The recorded end condition of the forwarder of `module`, when the
/// program's `forward --list --json` reports one. A version of the program
/// without that listing gives none.
fn recordedEndCondition(c: Ctx, program: []const u8, fp: ForwardPlace, module: []const u8) ?[]const u8 {
    const a = c.a;
    const r = proc.run(a, program, &.{ program, "forward", "--list", "--json", "--software", fp.software, "--modules", fp.modules }, c.envp, .{ .stdout_limit = 4 << 20, .timeout_ms = 60_000 }) catch return null;
    if (r.term.code() != 0) return null;
    const doc = std.json.parseFromSliceLeaky(std.json.Value, a, r.stdout, .{}) catch return null;
    const list: []const std.json.Value = switch (doc) {
        .array => |arr| arr.items,
        .object => |obj| if (obj.get("forwarders")) |fw| switch (fw) {
            .array => |arr| arr.items,
            else => return null,
        } else return null,
        else => return null,
    };
    for (list) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const m = switch (obj.get("module") orelse continue) {
            .string => |t| t,
            else => continue,
        };
        if (!std.mem.eql(u8, m, module)) continue;
        return switch (obj.get("end_condition") orelse return null) {
            .string => |t| if (t.len > 0) t else null,
            else => null,
        };
    }
    return null;
}

/// The coverage line and, when the program recorded one, the end condition,
/// before a switch. With `--json` they go to standard error, so standard
/// output stays the document of the program.
fn sayCoverage(c: Ctx, fp: ForwardPlace, module: []const u8, cov: ForwardCoverage, program: ?[]const u8, json: bool) void {
    const text = coverageText(c.a, cov.forwarder.link, cov.coverage);
    if (json) cli.err("{s}", .{text}) else say("{s}", .{std.mem.trimEnd(u8, text, "\n")});
    if (program) |t| if (recordedEndCondition(c, t, fp, module)) |e| {
        if (json) cli.err("End condition recorded for {s}: {s}\n", .{ module, e }) else say("End condition recorded for {s}: {s}", .{ module, e });
    };
}

fn validForwardModule(x: []const u8) bool {
    return config.validModule(x) and std.mem.indexOfScalar(u8, x, '/') != null and !std.mem.endsWith(u8, x, "/");
}

/// What `adopt` finds at the live path of a module.
const LiveState = union(enum) {
    missing,
    forwarder: providers.Forwarder,
    directory,
    other,
};

fn liveState(c: Ctx, st: providers.Stack, fp: ForwardPlace, module: []const u8) LiveState {
    if (providers.forwarderAt(c.a, st, fp.tree, fp.target, fp.version, fp.layer, module)) |f| return .{ .forwarder = f };
    const sx = fsx.statAt(fsx.cwd, fp.live(c.a, module), false) catch return .missing;
    return if (sx.isDir()) .directory else .other;
}

/// The reason the base cannot be forwarded to, or null.
fn baseLacks(c: Ctx, fp: ForwardPlace, module: []const u8) ?[]const u8 {
    const dir = fp.base(c.a, module);
    if (!isDir(dir)) return str(c.a, "the base stack does not provide {s} for CPU target {s}: {s} is not a directory", .{ module, fp.target, dir });
    const file = fp.baseModuleFile(c.a, module);
    if (!isFile(file)) return str(c.a, "the base stack does not provide {s} for CPU target {s}: its module file {s} does not exist", .{ module, fp.target, file });
    return null;
}

fn cmdAdopt(c: Ctx, s: config.Settings, g: Global, o: ForwardOpts) u8 {
    const a = c.a;
    const p = place(c, s);
    const target = forwardTarget(c, o.target);
    const fp = forwardPlace(c, p, target);
    const st = providerStackFor(c, p, &.{}, target);
    const esr = stageTool(c, s);
    if (o.all_listed) return adoptAllListed(c, s, g, o, p, fp, st, esr);
    const module = o.module orelse die("adopt takes NAME/VERSION, or --all-listed", .{});
    if (baseLacks(c, fp, module)) |why| die("{s}; nothing was changed.", .{why});
    switch (liveState(c, st, fp, module)) {
        .missing => {},
        .forwarder => |f| die("{s} [{s}] in {s} is already a forwarder: {s} leads to {s}; nothing was changed.", .{ module, target, fp.prefix, f.link, f.resolved }),
        .directory => die("{s} [{s}] in {s} is a real directory, {s}, not a forwarder. A name is adopted before anything is installed under it. A directory is converted in a drained window, with its users stopped, by the {s} option --convert-directory; nothing was changed.", .{ module, target, fp.prefix, fp.live(a, module), stage_tool }),
        .other => die("{s} is neither missing, a directory nor a link; nothing was changed.", .{fp.live(a, module)}),
    }
    const reason = o.reason orelse str(a, "adopted from the base stack for CPU target {s} by eb-local adopt", .{target});
    const argv = forwardArgv(a, esr.path, fp, module, o, g.json_out, reason);
    const text = commandText(a, argv);
    if (o.explain) return explainForward(c, "adopt", esr, &.{text});
    if (esr.why.len > 0) return missingStageTool(esr.why, &.{text});
    makeForwardTrees(c, p, fp, o.dry_run);
    const status = stop(runAttached(a, argv, c.envp));
    if (status == 0 and !o.dry_run) refreshForwardMap(c, p);
    return status;
}

/// The directories `forward` writes into. It makes none of its own, and a
/// layer that has installed nothing for a target has neither.
fn makeForwardTrees(c: Ctx, p: Place, fp: ForwardPlace, dry_run: bool) void {
    if (dry_run) return;
    _ = linux.syscall1(.umask, buildUmask(p));
    for ([_][]const u8{ fp.software, str(c.a, "{s}/all", .{fp.modules}) }) |dir| {
        common.atomic.makedirs(dir) catch |e| die("cannot make {s} ({s})", .{ dir, storage.describeError(e) });
    }
}

/// Whether a tree of the prefix binds to `base_root`, or names `module`.
fn prefixUses(installed: []const providers.Installed, fp: ForwardPlace, base_root: []const u8, module: []const u8) bool {
    for (installed) |inst| {
        if (!std.mem.eql(u8, inst.target, fp.target) or !storage.under(inst.root, fp.prefix)) continue;
        for (inst.binds) |b| {
            if (b.root) |r| {
                if (std.mem.eql(u8, r, base_root)) return true;
            } else if (std.mem.eql(u8, b.module, module)) return true;
        }
    }
    return false;
}

/// `adopt --all-listed`: each module of the base that `forwarders.names`
/// lists, that a tree of the prefix uses or that an entry names exactly.
fn adoptAllListed(c: Ctx, s: config.Settings, g: Global, o: ForwardOpts, p: Place, fp: ForwardPlace, st: providers.Stack, esr: StageTool) u8 {
    const a = c.a;
    if (o.module != null) die("adopt takes NAME/VERSION or --all-listed, not both", .{});
    const names = s.forwarders_names.value;
    if (names.len == 0) die("adopt --all-listed reads forwarders.names [{s}], which lists nothing", .{s.forwarders_names.from});
    var unwritable: std.ArrayList([]const u8) = .empty;
    const installed = providers.loadInstalled(a, st, fp.target, true, &unwritable);
    warnUnwritable(unwritable.items);
    var chosen: std.ArrayList([]const u8) = .empty;
    for (names) |entry| {
        const slash = std.mem.indexOfScalar(u8, entry, '/');
        const name = if (slash) |i| entry[0..i] else entry;
        for (providers.baseModulesOf(a, st, fp.version, fp.target, name)) |module| {
            if (!config.forwardMatches(entry, module)) continue;
            var seen = false;
            for (chosen.items) |m| if (std.mem.eql(u8, m, module)) {
                seen = true;
            };
            if (seen) continue;
            const exact = std.mem.eql(u8, entry, module);
            if (exact or prefixUses(installed, fp, fp.base(a, module), module)) chosen.append(a, module) catch oom();
        }
    }
    if (chosen.items.len == 0) {
        say("eb-local: no module that forwarders.names lists is used by a tree of {s} for {s}, or named there as NAME/VERSION; nothing to adopt.", .{ fp.prefix, fp.target });
        return 0;
    }
    var commands: std.ArrayList([]const u8) = .empty;
    var todo: std.ArrayList([]const u8) = .empty;
    var plain = o;
    plain.dry_run = false;
    for (chosen.items) |module| {
        const reason = o.reason orelse str(a, "adopted from the base stack for CPU target {s} by eb-local adopt", .{fp.target});
        const text = commandText(a, forwardArgv(a, esr.path, fp, module, plain, g.json_out, reason));
        if (baseLacks(c, fp, module)) |why| {
            say("# {s}: {s}", .{ module, why });
            continue;
        }
        switch (liveState(c, st, fp, module)) {
            .missing => {},
            .forwarder => |f| {
                say("# {s}: already a forwarder, {s} leads to {s}", .{ module, f.link, f.resolved });
                continue;
            },
            .directory, .other => {
                say("# {s}: {s} is a real directory; a name is adopted before anything is installed under it", .{ module, fp.live(a, module) });
                continue;
            },
        }
        todo.append(a, module) catch oom();
        commands.append(a, text) catch oom();
    }
    if (o.dry_run or o.explain) {
        if (o.explain) return explainForward(c, "adopt --all-listed", esr, commands.items);
        for (commands.items) |cmd| say("{s}", .{cmd});
        return 0;
    }
    if (esr.why.len > 0) return missingStageTool(esr.why, commands.items);
    makeForwardTrees(c, p, fp, false);
    var status: u8 = 0;
    for (todo.items) |module| {
        const reason = o.reason orelse str(a, "adopted from the base stack for CPU target {s} by eb-local adopt", .{fp.target});
        const rc = stop(runAttached(a, forwardArgv(a, esr.path, fp, module, plain, g.json_out, reason), c.envp));
        if (rc == 0) say("eb-local: adopted {s} [{s}]", .{ module, fp.target }) else {
            say("eb-local: adopt of {s} [{s}] failed with status {d}", .{ module, fp.target, rc });
            status = rc;
        }
    }
    refreshForwardMap(c, p);
    return status;
}

// ---- rebind ---------------------------------------------------------------

/// One tree `rebind` looked at.
const RebindTreeJson = struct {
    module: []const u8,
    root: []const u8,
    /// `rebound`, `would-rebind`, `refused` or `failed`.
    state: []const u8,
    elf_files: usize,
    text_files: usize,
    symlinks: usize,
    pycache_files: usize,
    /// How the run paths of the ELF files name the forwarder: `absolute`, or
    /// `origin` when the live path is longer than the base path and each
    /// entry is `$ORIGIN` and a relative path. Null for a tree with no ELF
    /// file that names the base directory, and for one that was refused.
    run_path: ?[]const u8,
    /// Why a tree was refused or failed; null otherwise.
    reason: ?[]const u8,
};
const RebindReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "rebind",
    module: []const u8,
    target: []const u8,
    forwarder: []const u8,
    base: []const u8,
    dry_run: bool,
    trees: []const RebindTreeJson,
};

/// The options of the relocation `rebind` runs. The `easybuild` directory of
/// a tree holds the log and the recipe of its build, which say what the build
/// did, and stays as it is; `consumers` does not read it for paths either.
const rebind_relocate: common.relocate.Options = .{
    .mode = .elf_safe,
    .drop_stale_pycache = true,
    .allow_equal_len_slash_pad = true,
    .skip_names = &.{"easybuild"},
};

/// One ELF file of a tree and the bytes it gets. `dir_dev` and `dir_ino`
/// are the directory the plan read the file in: the write goes to that
/// directory or not at all.
const OriginFile = struct { path: []const u8, bytes: []const u8, dir_dev: u64, dir_ino: u64 };

/// The ELF files below `root` that name `base`, each with its run path led
/// to `link` relative to the file. Null, with the reason in `why`, when a
/// file cannot take that: `rebind` then changes nothing in the tree. The
/// walk leaves out what the relocation leaves out: a directory named
/// `easybuild` and Python bytecode.
fn originPlan(a: Allocator, root: []const u8, base: []const u8, link: []const u8, why: *[]const u8) ?[]const OriginFile {
    return originPlanOn(a, std.heap.page_allocator, root, base, link, why);
}

/// Same walk as `originPlan`. `pages` backs the scratch arena and each file
/// read. The caller keeps one copy of each planned path and its bytes.
fn originPlanOn(a: Allocator, pages: Allocator, root: []const u8, base: []const u8, link: []const u8, why: *[]const u8) ?[]const OriginFile {
    var out: std.ArrayList(OriginFile) = .empty;
    // A path on the caller stays until that arena dies.
    // Paths that are not kept die with scratch.
    var scratch = std.heap.ArenaAllocator.init(pages);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    var stack: std.ArrayList([]const u8) = .empty;
    stack.append(sa, root) catch oom();
    while (stack.pop()) |dir| {
        const dfd = fsx.openDir(fsx.cwd, dir, false) catch |e| {
            why.* = str(a, "cannot open {s} ({s})", .{ dir, sys.describe(e) });
            return null;
        };
        defer sys.close(dfd);
        const dir_st = fsx.fstat(dfd) catch |e| {
            why.* = str(a, "cannot read {s} ({s})", .{ dir, sys.describe(e) });
            return null;
        };
        var it = fsx.DirIter.initBorrowed(dfd, &dent_buf);
        while (it.next() catch null) |e| {
            const abs = std.fs.path.join(sa, &.{ dir, e.name }) catch oom();
            const st = fsx.statAt(dfd, e.name, false) catch continue;
            if (st.isDir()) {
                if (!std.mem.eql(u8, e.name, "easybuild")) stack.append(sa, abs) catch oom();
                continue;
            }
            if (!st.isReg() or st.size < 4 or common.relocate.isPycachePath(e.name)) continue;
            const rf = fsx.openRegular(dfd, e.name, false) catch continue;
            defer sys.close(rf.fd);
            var file_arena = std.heap.ArenaAllocator.init(pages);
            defer file_arena.deinit();
            const fa = file_arena.allocator();
            const data = fsx.readAll(fa, rf.fd, rebind_relocate.max_bytes) catch |err| {
                why.* = str(a, "cannot read {s} ({s})", .{ abs, @errorName(err) });
                return null;
            };
            if (std.mem.indexOf(u8, data, base) == null or std.mem.indexOfScalar(u8, data, 0) == null) continue;
            if (st.mode & 0o6000 != 0) {
                why.* = str(a, "{s} is set-user-ID or set-group-ID, and the loader ignores $ORIGIN in such a program", .{abs});
                return null;
            }
            var file_why: []const u8 = "";
            const planned = rebind_origin.originRunPath(fa, data, dir, base, link, &file_why) catch |err| switch (err) {
                error.OutOfMemory => oom(),
                error.Refused => {
                    why.* = str(a, "{s}: {s}", .{ abs, file_why });
                    return null;
                },
            } orelse continue;
            const path = a.dupe(u8, abs) catch oom();
            const bytes = a.dupe(u8, planned) catch oom();
            out.append(a, .{ .path = path, .bytes = bytes, .dir_dev = dir_st.dev, .dir_ino = dir_st.ino }) catch oom();
        }
    }
    return out.items;
}

/// Replace `file.path` by its new bytes, by a rename, with the owner, mode
/// and ACLs of the file kept. A read-only directory is opened for the
/// rename and closed again. The directory is opened once, without
/// following a link, and must be the one the plan read: its mode is
/// changed through that descriptor and the file is written below
/// `/proc/self/fd/N` of it, so a path whose directory was replaced by a
/// link after the plan leads no write and no chmod anywhere else.
fn writeOriginFile(a: Allocator, file: OriginFile, why: *[]const u8) bool {
    const dir = std.fs.path.dirname(file.path) orelse return false;
    const dfd = fsx.openDir(fsx.cwd, dir, false) catch |e| {
        why.* = str(a, "cannot open {s} ({s})", .{ dir, sys.describe(e) });
        return false;
    };
    defer sys.close(dfd);
    const dstat = fsx.fstat(dfd) catch |e| {
        why.* = str(a, "cannot read {s} ({s})", .{ dir, sys.describe(e) });
        return false;
    };
    if (dstat.dev != file.dir_dev or dstat.ino != file.dir_ino) {
        why.* = str(a, "{s} is not the directory that was read for the plan", .{dir});
        return false;
    }
    const sealed = dstat.perm() & 0o200 == 0;
    if (sealed) sys.fchmod(dfd, @intCast(dstat.perm() | 0o200)) catch {};
    defer if (sealed) sys.fchmod(dfd, @intCast(dstat.perm())) catch {};
    const base = std.fs.path.basename(file.path);
    const named = fsx.statAt(dfd, base, false) catch |e| {
        why.* = str(a, "cannot replace {s}: {s}", .{ file.path, storage.describeError(e) });
        return false;
    };
    var w: common.atomic.Why = .{};
    // Write through the directory descriptor. `/proc/self/fd/N/name` is not a
    // directory open: the fd symlink is the directory, and a path open of it
    // with NOFOLLOW returns ENOTDIR.
    common.atomic.atomicWriteAtWhy(a, dfd, base, file.bytes, named.perm(), &w) catch {
        why.* = str(a, "cannot replace {s}: {s}", .{ file.path, if (w.msg.len > 0) w.msg else storage.describeError(error.Unexpected) });
        return false;
    };
    return true;
}

/// Rewrite the trees of the selected prefix that bind to the base copy of a
/// forwarded module, so that they name the forwarder: in each file the base
/// directory becomes the live path, as a build after the forwarder existed
/// would have recorded it.
fn cmdRebind(c: Ctx, s: config.Settings, g: Global, o: ForwardOpts) u8 {
    const a = c.a;
    const p = place(c, s);
    const module = o.module orelse die("rebind takes NAME/VERSION", .{});
    const target = forwardTarget(c, o.target);
    const fp = forwardPlace(c, p, target);
    const st = providerStackFor(c, p, &.{}, target);
    switch (liveState(c, st, fp, module)) {
        .forwarder => {},
        .missing => die("{s} [{s}] in {s} is not a forwarder: {s} does not exist; nothing was changed.", .{ module, target, fp.prefix, fp.live(a, module) }),
        .directory, .other => die("{s} [{s}] in {s} is not a forwarder: {s} is a real directory; nothing was changed.", .{ module, target, fp.prefix, fp.live(a, module) }),
    }
    const fwds = providers.listForwarders(a, st, target);
    var found: ?providers.Forwarder = null;
    for (fwds) |f| if (f.layer == fp.layer and std.mem.eql(u8, f.module, module) and std.mem.eql(u8, f.target, target)) {
        found = f;
    };
    const f = found orelse die("{s} [{s}] has no forwarder in {s}; nothing was changed.", .{ module, target, fp.prefix });
    const base = f.base_root orelse die("the base stack has no {s} for {s}, so no tree can bind to a base copy of it; nothing was changed.", .{ module, target });

    // The prefix lock, as a build and uninstall take it: the trees are listed
    // and rewritten under it, so no build installs into one meanwhile.
    var prefix_lock: ?sys.fd_t = if (o.dry_run) null else acquirePrefixLock(c, p.prefix);
    defer {
        if (prefix_lock) |fd| storage.clearLockHolder(fd);
        storage.releaseLockAfterError(&prefix_lock);
    }
    var unwritable: std.ArrayList([]const u8) = .empty;
    const installed = providers.loadInstalled(a, st, target, true, &unwritable);
    warnUnwritable(unwritable.items);
    for (o.only) |want| {
        var seen = false;
        for (installed) |inst| if (std.mem.eql(u8, inst.module, want)) {
            seen = true;
        };
        if (!seen) die("--only {s}: no such tree is installed for {s} in the layers this invocation knows; nothing was changed.", .{ want, target });
    }

    var rows: std.ArrayList(RebindTreeJson) = .empty;
    var out: std.ArrayList(u8) = .empty;
    var elsewhere: usize = 0;
    var bad: usize = 0;
    for (installed) |inst| {
        if (!providers.bypasses(inst, f)) continue;
        if (o.only.len > 0) {
            var picked = false;
            for (o.only) |want| if (std.mem.eql(u8, inst.module, want)) {
                picked = true;
            };
            if (!picked) continue;
        }
        if (inst.layer != fp.layer or !isBelow(inst.root, fp.prefix)) {
            elsewhere += 1;
            warn("{s} at {s} binds to the base copy and is not in {s}; select its prefix to rebind it.", .{ inst.module, inst.root, fp.prefix });
            continue;
        }
        var why: []const u8 = "";
        const scan = common.relocate.scanTree(a, inst.root, base, rebind_relocate, &why) catch {
            bad += 1;
            rows.append(a, .{ .module = inst.module, .root = inst.root, .state = "failed", .elf_files = 0, .text_files = 0, .symlinks = 0, .pycache_files = 0, .run_path = null, .reason = why }) catch oom();
            out.print(a, "{s}  {s}\n  failed: {s}\n", .{ inst.module, inst.root, why }) catch oom();
            continue;
        };
        var row: RebindTreeJson = .{ .module = inst.module, .root = inst.root, .state = "would-rebind", .elf_files = scan.elf_files, .text_files = scan.text_files, .symlinks = scan.symlinks, .pycache_files = scan.pycache_files, .run_path = if (scan.elf_files > 0) "absolute" else null, .reason = null };
        // A path inside a binary file keeps its length. When the live path is
        // longer than the base path, the run path of each ELF file gets
        // entries relative to the file; anything else in a binary is refused.
        var origin_files: []const OriginFile = &.{};
        var origin_why: ?[]const u8 = null;
        if (scan.has_binary_prefix_refs and f.link.len > base.len) {
            if (scan.binary_files != scan.elf_files) {
                origin_why = str(a, "the forwarder path is {d} byte(s) longer than the base path, and a file that is binary and not ELF names the base path", .{f.link.len - base.len});
            } else {
                var plan_why: []const u8 = "";
                if (originPlan(a, inst.root, base, f.link, &plan_why)) |files| {
                    origin_files = files;
                    row.run_path = "origin";
                } else origin_why = str(a, "the forwarder path is {d} byte(s) longer than the base path, and a run path relative to the file does not serve: {s}", .{ f.link.len - base.len, plan_why });
            }
        }
        const how: []const u8 = if (origin_files.len > 0) "; the run paths name the forwarder relative to each file ($ORIGIN), as its path is longer than the base path" else "";
        const counts = str(a, "{d} ELF file(s), {d} other binary file(s), {d} text file(s), {d} link(s), {d} bytecode file(s) dropped", .{ scan.elf_files, scan.binary_files - scan.elf_files, scan.text_files, scan.symlinks, scan.pycache_files });
        if (origin_why) |reason| {
            bad += 1;
            row.state = "refused";
            row.run_path = null;
            row.reason = str(a, "{s}; the loader hook (eb-local forward-map --write) or a rebuild reaches this tree", .{reason});
            out.print(a, "{s}  {s}\n  refused: {s}\n", .{ inst.module, inst.root, row.reason.? }) catch oom();
        } else if (o.dry_run) {
            out.print(a, "{s}  {s}\n  would rewrite {s}{s}\n", .{ inst.module, inst.root, counts, how }) catch oom();
        } else {
            var wrote = true;
            for (origin_files) |file| if (!writeOriginFile(a, file, &why)) {
                wrote = false;
                break;
            };
            if (!wrote) {
                bad += 1;
                row.state = "failed";
                row.reason = str(a, "{s}. Files rewritten before this one name the forwarder and the others still name the base copy; both load a complete library, and a second run goes on from here", .{why});
                out.print(a, "{s}  {s}\n  failed: {s}\n", .{ inst.module, inst.root, row.reason.? }) catch oom();
                rows.append(a, row) catch oom();
                continue;
            }
            common.relocate.relocateTree(a, inst.root, base, f.link, rebind_relocate, &why) catch {
                bad += 1;
                row.state = "failed";
                row.reason = str(a, "{s}. Files rewritten before this one name the forwarder and the others still name the base copy; both load a complete library, and a second run goes on from here", .{why});
                out.print(a, "{s}  {s}\n  failed: {s}\n", .{ inst.module, inst.root, row.reason.? }) catch oom();
                rows.append(a, row) catch oom();
                continue;
            };
            row.state = "rebound";
            const root = providers.providerRoot(inst.root);
            if (root) |r| _ = providers.writeRecord(a, st, providers.treeOfRoot(r), inst.module, inst.target);
            out.print(a, "{s}  {s}\n  rewrote {s}{s}\n", .{ inst.module, inst.root, counts, how }) catch oom();
        }
        rows.append(a, row) catch oom();
    }
    if (g.json_out) {
        jsonout.emit(a, RebindReport{ .module = module, .target = target, .forwarder = f.link, .base = base, .dry_run = o.dry_run, .trees = rows.items });
        return if (bad > 0) 1 else 0;
    }
    if (rows.items.len == 0) {
        out.print(a, "eb-local: no tree of {s} binds to the base copy of {s} [{s}] directly{s}; nothing to rebind.\n", .{ fp.prefix, module, target, if (elsewhere > 0) " (trees of other prefixes do, see above)" else "" }) catch oom();
    } else {
        var done: usize = 0;
        for (rows.items) |r| if (std.mem.eql(u8, r.state, "rebound") or std.mem.eql(u8, r.state, "would-rebind")) {
            done += 1;
        };
        out.print(a, "eb-local: {s} {d} of {d} tree(s) that bound to {s}: they name {s}, and follow the next switch of the forwarder. A process that is already running keeps the files it mapped.\n", .{ if (o.dry_run) "would rebind" else "rebound", done, rows.items.len, base, f.link }) catch oom();
    }
    if (!emit(out.items)) return 1;
    return if (bad > 0) 1 else 0;
}

/// `path` is `dir` or lies below it.
fn isBelow(path: []const u8, dir: []const u8) bool {
    const d = std.mem.trimEnd(u8, dir, "/");
    if (!std.mem.startsWith(u8, path, d)) return false;
    return path.len == d.len or path[d.len] == '/';
}

fn cmdGiveback(c: Ctx, s: config.Settings, g: Global, o: ForwardOpts) u8 {
    const a = c.a;
    const p = place(c, s);
    const module = o.module orelse die("giveback takes NAME/VERSION", .{});
    const target = forwardTarget(c, o.target);
    const fp = forwardPlace(c, p, target);
    const st = providerStackFor(c, p, &.{}, target);
    const esr = stageTool(c, s);
    if (baseLacks(c, fp, module)) |why| die("{s}; nothing was changed.", .{why});
    switch (liveState(c, st, fp, module)) {
        .forwarder => {},
        .missing => die("{s} [{s}] in {s} is not a forwarder: {s} does not exist; there is nothing to give back.", .{ module, target, fp.prefix, fp.live(a, module) }),
        .directory, .other => die("{s} [{s}] in {s} is not a forwarder: {s} is a real directory; there is nothing to give back.", .{ module, target, fp.prefix, fp.live(a, module) }),
    }
    const reason = o.reason orelse str(a, "given back to the base stack for CPU target {s} by eb-local giveback", .{target});
    const argv = forwardArgv(a, esr.path, fp, module, o, g.json_out, reason);
    const text = commandText(a, argv);
    if (o.explain) return explainForward(c, "giveback", esr, &.{text});
    if (forwardCoverage(c, st, fp, module)) |cov| sayCoverage(c, fp, module, cov, if (esr.why.len == 0) esr.path else null, g.json_out);
    if (esr.why.len > 0) return missingStageTool(esr.why, &.{text});
    return stop(runAttached(a, argv, c.envp));
}

/// NAME/VERSION of the module an easyconfig installs, from the plan `eb -D`
/// prints through `eb-local eb`: the entry whose easyconfig has the file name
/// given, else the last one.
fn moduleOfEasyconfig(c: Ctx, s: config.Settings, g: Global, p: Place, ec: []const u8) []const u8 {
    const a = c.a;
    var self_buf: [sys.path_max]u8 = undefined;
    const self = a.dupe(u8, selfExe(&self_buf) orelse die("cannot find this program's own path", .{})) catch oom();
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, self) catch oom();
    if (g.config_file) |f| argv.appendSlice(a, &.{ "--config", storage.canonical(a, f, c.cwd) catch oom() }) catch oom();
    if (s.profile) |pr| argv.appendSlice(a, &.{ "--profile", pr }) catch oom();
    if (p.project) argv.appendSlice(a, &.{ "--project", p.prefix }) catch oom();
    argv.appendSlice(a, &.{ "eb", "--", "-D", ec }) catch oom();
    const r = proc.run(a, self, argv.items, c.envp, .{ .stdout_limit = 64 << 20, .stderr_limit = 8192, .timeout_ms = 600_000 }) catch |e|
        die("cannot ask eb for the module of {s} ({s}); nothing was run.", .{ ec, @errorName(e) });
    if (r.term.code() != 0) die("eb -D {s} ended with status {d}, so the module it installs is unknown; nothing was run.\n{s}", .{ ec, r.term.code(), std.mem.trim(u8, r.stderr, "\n") });
    const entries = plan_check.parse(a, r.stdout) catch oom();
    if (entries.len == 0) die("eb -D {s} printed no module, so the module it installs is unknown; nothing was run.", .{ec});
    const want = std.fs.path.basename(ec);
    for (entries) |e| if (std.mem.eql(u8, std.fs.path.basename(e.spec), want)) return e.module;
    return entries[entries.len - 1].module;
}

fn cmdTakeover(c: Ctx, s: config.Settings, g: Global, o: ForwardOpts) u8 {
    const a = c.a;
    const ec = o.easyconfig orelse die("takeover takes one EASYCONFIG.eb", .{});
    const p = place(c, s);
    const esr = stageTool(c, s);
    const target = forwardTarget(c, null);
    const fp = forwardPlace(c, p, target);
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(a, &.{ "run", "--software", fp.software, "--modules", fp.modules }) catch oom();
    if (o.run_id) |id| argv.appendSlice(a, &.{ "--run-id", id }) catch oom();
    if (o.end_condition) |e| argv.appendSlice(a, &.{ "--end-condition", e }) catch oom();
    if (o.dry_run) argv.append(a, "--dry-run") catch oom();
    argv.appendSlice(a, o.extra) catch oom();
    argv.appendSlice(a, &.{ "--", ec }) catch oom();
    const tail = argv.items;
    var replay_words: std.ArrayList([]const u8) = .empty;
    replay_words.appendSlice(a, &.{ "takeover", ec }) catch oom();
    if (o.run_id) |id| replay_words.appendSlice(a, &.{ "--run-id", id }) catch oom();
    if (o.end_condition) |e| replay_words.appendSlice(a, &.{ "--end-condition", e }) catch oom();
    if (o.dry_run) replay_words.append(a, "--dry-run") catch oom();
    if (o.extra.len > 0) {
        replay_words.append(a, "--") catch oom();
        replay_words.appendSlice(a, o.extra) catch oom();
    }
    var g2 = g;
    g2.run_tool = esr.path;
    g2.run_replay = replay_words.items;
    if (o.explain) {
        if (esr.why.len > 0) cli.err("eb-local: {s}\n", .{esr.why});
        return explainBuild(c, s, g2, tail, null);
    }
    const st = providerStackFor(c, p, &.{}, target);
    const module = moduleOfEasyconfig(c, s, g, p, ec);
    switch (liveState(c, st, fp, module)) {
        .forwarder => {},
        else => die("{s} [{s}] in {s} is not a forwarder, so there is nothing to take over. Adopt it first, before anything is installed under it: eb-local adopt {s}; nothing was run.", .{ module, target, fp.prefix, module }),
    }
    if (forwardCoverage(c, st, fp, module)) |cov| sayCoverage(c, fp, module, cov, null, false);
    if (esr.why.len > 0) {
        var shown: std.ArrayList([]const u8) = .empty;
        shown.append(a, esr.path) catch oom();
        shown.appendSlice(a, tail) catch oom();
        return missingStageTool(esr.why, &.{commandText(a, shown.items)});
    }
    return cmdBuild(c, s, g2, tail);
}

/// The shadows of the selected prefix, from directory listings and one `stat`
/// per module in a lower layer; no ELF file is read. Prints the one-line
/// notice, and returns false, after saying why, when `env.shadows` is `fail`
/// and there are any.
fn shadowGate(c: Ctx, s: config.Settings, g: Global, p: Place, command: []const u8) bool {
    if (s.env_shadows.value == .ignore) return true;
    const st = providerStackFor(c, p, &.{}, null);
    const found = providers.shadows(c.a, st, p.prefix, null);
    if (found.len == 0) return true;
    var newer: usize = 0;
    for (found) |f| if (f.lower_newer) {
        newer += 1;
    };
    const how = replay(c.a, "providers", s, g, p.prefix, &.{});
    warn("{d} module(s) in {s} shadow a copy in a lower layer, {d} of them with a newer lower copy; see them with: eb-local {s}", .{ found.len, p.prefix, newer, how });
    if (s.env_shadows.value == .fail) {
        warn("env.shadows is fail [{s}], so {s} prints nothing; remove the shadowing modules, or set env.shadows to warn or ignore", .{ s.env_shadows.from, command });
        return false;
    }
    return true;
}

/// `doctor`: each shadow of the selected prefix, those with a newer lower copy named as such.
fn doctorShadows(c: Ctx, s: config.Settings, p: Place, out: *std.ArrayList(u8), lines: ?*std.ArrayList(DoctorLine)) bool {
    if (s.env_shadows.value == .ignore) return false;
    const a = c.a;
    const st = providerStackFor(c, p, &.{}, null);
    var failed = false;
    for (providers.shadows(a, st, p.prefix, null)) |f| {
        const level: []const u8 = if (s.env_shadows.value == .fail) "FAIL" else "warn";
        if (f.lower_newer) {
            note(a, out, lines, level, "{s} [{s}] in {s} shadows the {s} copy, which is newer ({s} against {s}); remove yours or rebuild it. eb-local providers {s}", .{
                f.module, f.target, p.prefix, @tagName(f.lower.layer), providers.formatTime(a, f.lower.mtime), providers.formatTime(a, f.upper.mtime), f.module,
            });
        } else {
            note(a, out, lines, level, "{s} [{s}] in {s} shadows the {s} copy; eb-local providers {s} lists both", .{ f.module, f.target, p.prefix, @tagName(f.lower.layer), f.module });
        }
        if (s.env_shadows.value == .fail) failed = true;
    }
    return failed;
}

/// `doctor`: the forwarders of the selected prefix that cannot work, and the
/// trees that go around the ones that can. Directory listings and `readlink`
/// find the forwarders; the bindings of the installed trees are read only when
/// there is one.
fn doctorForwarders(c: Ctx, s: config.Settings, p: Place, out: *std.ArrayList(u8), lines: ?*std.ArrayList(DoctorLine)) void {
    const a = c.a;
    const st = providerStackFor(c, p, &.{}, null);
    const prefix = storage.canonical(a, p.prefix, c.cwd) catch return;
    var mine: std.ArrayList(providers.Tree) = .empty;
    for (providers.trees(a, st, null)) |t| {
        if (std.mem.eql(u8, t.source.path, prefix)) mine.append(a, t) catch oom();
    }
    var fwds: std.ArrayList(providers.Forwarder) = .empty;
    for (mine.items) |t| fwds.appendSlice(a, providers.forwardersOf(a, st, t)) catch oom();
    const names_active = s.forwarders_names.value.len > 0 and s.forwarders_missing.value != .ignore;
    if (fwds.items.len == 0 and !names_active) return;
    for (fwds.items) |f| {
        const where = if (f.target.len == 0) "site tree" else f.target;
        if (!f.target_present) {
            note(a, out, lines, "warn", "forwarder {s} [{s}] in {s} points at {s}, which does not exist; a load of the name finds nothing", .{ f.module, where, prefix, f.resolved });
        } else if (f.target_kind == .other) {
            note(a, out, lines, "warn", "forwarder {s} [{s}] in {s} points at {s}, which is neither the base repository nor a generation of this tree; whoever can write the target decides what every consumer runs", .{ f.module, where, prefix, f.resolved });
        }
        if (!f.module_present) {
            note(a, out, lines, "warn", "forwarder {s} [{s}] in {s} has no module file {s}; the name is not on MODULEPATH from this layer", .{ f.module, where, prefix, f.module_file });
        } else if (!f.rootNamesLink()) {
            note(a, out, lines, "warn", "forwarder {s} [{s}] in {s}: its module file {s} names the root {s}, not {s}; consumers record that path instead of the link", .{ f.module, where, prefix, f.module_file, f.module_root orelse "(none)", f.link });
        }
    }
    for (fwds.items) |f| for (mine.items) |t| {
        if (std.mem.eql(u8, t.target, f.target) or t.target.len == 0 or f.target.len == 0) continue;
        if (providers.forwarderAt(a, st, t.abs_root, t.target, t.version, t.source.layer, f.module) != null) continue;
        if (!providers.treeHasInstalls(a, t.abs_root)) continue;
        note(a, out, lines, "warn", "{s} is forwarded in the {s} tree of {s} and not in the {s} tree, which has installs; consumers built there record the base path and do not follow a switch", .{ f.module, f.target, prefix, t.target });
    };
    var unwritable: std.ArrayList([]const u8) = .empty;
    const installed = providers.loadInstalled(a, st, null, false, &unwritable);
    warnUnwritable(unwritable.items);
    for (fwds.items) |f| {
        const base_root = f.base_root orelse continue;
        for (installed) |inst| {
            if (!providers.bypasses(inst, f)) continue;
            note(a, out, lines, "warn", "{s} bypasses the forwarder for {s}: it records the base path {s}, so a switch of the forwarder does not reach it until it is rebuilt", .{ inst.root, f.module, base_root });
        }
    }
    if (names_active) doctorForwardedNames(c, s, p, st, mine.items, installed, prefix, out, lines);
}

/// `[forwarders] names` against the CPU-target trees of the selected prefix
/// that have installs. For each entry and tree: a name the base provides that
/// some tree of the prefix binds to by path, with no forwarder (and no install
/// of its own) in the prefix or the layers under it, is a warning; an entry
/// that covers nothing the base provides for the target is noted, because a
/// misspelt entry switches the policy off for that name.
fn doctorForwardedNames(c: Ctx, s: config.Settings, p: Place, st: providers.Stack, mine: []const providers.Tree, installed: []const providers.Installed, prefix: []const u8, out: *std.ArrayList(u8), lines: ?*std.ArrayList(DoctorLine)) void {
    const a = c.a;
    const selected: providers.Layer = if (p.project) .project else .user;
    for (mine) |t| {
        if (t.target.len == 0 or t.version.len == 0) continue;
        if (!providers.treeHasInstalls(a, t.abs_root)) continue;
        // A site tree is named by its path and carries no CPU target of its own,
        // so the target is read off the end of the path.
        const suffix = str(a, "/software/linux/{s}", .{t.target});
        var below: std.ArrayList(providers.Tree) = .empty;
        for (providers.trees(a, st, null)) |u| {
            if (providers.layerRank(u.source.layer) < providers.layerRank(selected)) continue;
            if (std.mem.eql(u8, u.target, t.target) or std.mem.endsWith(u8, u.abs_root, suffix)) below.append(a, u) catch oom();
        }
        for (s.forwarders_names.value) |entry| {
            const slash = std.mem.indexOfScalar(u8, entry, '/');
            const name = if (slash) |i| entry[0..i] else entry;
            var matched = false;
            for (providers.baseModulesOf(a, st, t.version, t.target, name)) |module| {
                if (!config.forwardMatches(entry, module)) continue;
                matched = true;
                const base_root = str(a, "{s}/versions/{s}/software/linux/{s}/software/{s}", .{ st.repo, t.version, t.target, module });
                var covered = false;
                for (below.items) |u| {
                    const at = str(a, "{s}/software/{s}", .{ u.abs_root, module });
                    const sx = fsx.statAt(fsx.cwd, at, false) catch continue;
                    if (sx.isLink() or sx.isDir()) covered = true;
                }
                if (covered) continue;
                var n: usize = 0;
                var first: []const u8 = "";
                for (installed) |inst| {
                    if (!std.mem.eql(u8, inst.target, t.target) or !storage.under(inst.root, prefix)) continue;
                    for (inst.binds) |b| {
                        const r = b.root orelse continue;
                        if (!std.mem.eql(u8, r, base_root) or !providers.bindPath(b)) continue;
                        if (n == 0) first = inst.root;
                        n += 1;
                        break;
                    }
                }
                if (n == 0) continue;
                note(a, out, lines, "warn", "{s} [{s}] is in forwarders.names ({s}) and the base provides it, but {s} has no forwarder for it and {d} tree(s) there bind to the base path {s}, for example {s}; they do not follow a take over until the name is adopted as a forwarder for {s} and they are rebuilt", .{ module, t.target, entry, prefix, n, base_root, first, t.target });
            }
            if (!matched) note(a, out, lines, "info", "forwarders.names entry {s} matches no module in the base for {s} (EESSI {s}); an entry that matches nothing switches the policy off for that name, so check the spelling", .{ entry, t.target, t.version });
        }
    }
}

/// After a successful build: `easybuild/eb-local-bindings.json` in each tree
/// it installed. A record that cannot be written is a warning.
fn recordBindings(c: Ctx, p: Place, started: i64) void {
    const a = c.a;
    const st = providerStackFor(c, p, &.{}, null);
    for (installedSince(c, p.prefix, null, started)) |dir| {
        const r = providers.providerRoot(dir) orelse continue;
        if (!std.mem.eql(u8, r.path, dir)) continue;
        const tree = providers.treeOfRoot(r);
        if (!providers.writeRecord(a, st, tree, r.module, treeTarget(tree)))
            warn("cannot write {s}/easybuild/{s}; consumers of it are found by scanning", .{ dir, providers.bindings_file });
    }
}

/// Names the installed trees that bind by path to what uninstall would remove.
/// True when there are any and `--force-with-consumers` is absent.
fn consumersBlock(c: Ctx, p: Place, found: Found, o: UninstallOpts) bool {
    if (o.force_with_consumers) return false;
    const a = c.a;
    const st = providerStackFor(c, p, o.prefixes, null);
    var unwritable: std.ArrayList([]const u8) = .empty;
    var blocked = false;
    for (found.installs.items) |d| {
        const r = providers.providerRoot(d) orelse continue;
        const target = elfcheck.targetOf(d);
        const installed = providers.loadInstalled(a, st, target, false, &unwritable);
        const prov: providers.Provider = .{ .layer = providers.layerOf(st, d), .source = p.prefix, .tree = providers.treeOfRoot(r), .target = target orelse "", .module = r.module, .root = d, .mtime = 0 };
        for (providers.consumersOf(a, installed, prov, false, null, &.{})) |cn| {
            if (cn.group != .path or listed(found.installs.items, cn.root)) continue;
            if (!blocked) warn("these installed trees bind to what you named by path, and would stop working; uninstall them in the same command, or pass --force-with-consumers:", .{});
            blocked = true;
            warn("  {s} ({s})", .{ cn.root, @tagName(cn.layer) });
        }
    }
    warnUnwritable(unwritable.items);
    return blocked;
}

// ---- doctor ---------------------------------------------------------------

const DoctorLine = struct {
    level: []const u8,
    text: []const u8,
};

const DoctorReport = struct {
    schema_version: u32 = jsonout.schema_version,
    kind: []const u8 = "doctor",
    site_file: bool,
    failed: bool,
    lines: []const DoctorLine,
    summary: []const u8,
};

fn doctorLevel(kind: []const u8) []const u8 {
    return std.mem.trim(u8, kind, " ");
}

fn mountinfoSoft(c: Ctx) []const u8 {
    var path: []const u8 = "/proc/self/mountinfo";
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_MOUNTINFO"))) |p| path = p;
    }
    const fd = sys.openat(fsx.cwd, path, .{}, 0) catch return "";
    defer sys.close(fd);
    return fsx.readAll(c.a, fd, 8 << 20) catch "";
}

fn reportForeign(c: Ctx, s: config.Settings, prefix: []const u8, out: *std.ArrayList(u8), json_lines: ?*std.ArrayList(DoctorLine)) void {
    const a = c.a;
    const prefs = foreign.approvedPrefixes(a, c.env, s.approved_prefixes.value, prefix) catch oom();
    const found = foreign.scan(a, c.env, prefs, s.clear_foreign_prefixes.value, mountinfoSoft(c)) catch oom();
    for (found) |f| switch (f.code) {
        .none => note(a, out, json_lines, "info", "no PERL5LIB, PYTHONPATH, R_LIBS*, JULIA_LOAD_PATH, JULIA_DEPOT_PATH, NODE_PATH, CMAKE_PREFIX_PATH or PKG_CONFIG_PATH entry, and no compiler-wrapper, Cargo linker or Makevars variable, points outside the approved prefixes", .{}),
        .list_keep => note(a, out, json_lines, "warn", "{s} entry {s} is outside the approved prefixes; a build keeps it until build.clear_foreign_prefixes is set", .{ f.name, f.path }),
        .list_drop => note(a, out, json_lines, "warn", "{s} entry {s} is outside the approved prefixes; a build drops it because build.clear_foreign_prefixes is set", .{ f.name, f.path }),
        .wrap_keep => note(a, out, json_lines, "warn", "{s} resolves to {s}, outside the approved prefixes; a build keeps it until build.clear_foreign_prefixes is set", .{ f.name, f.path }),
        .wrap_drop => note(a, out, json_lines, "warn", "{s} resolves to {s}, outside the approved prefixes; a build unsets it because build.clear_foreign_prefixes is set", .{ f.name, f.path }),
        .timezone => note(a, out, json_lines, "info", "timezone target {s}", .{f.path}),
        .timezone_bind => note(a, out, json_lines, "warn", "/etc/localtime is a bind mount of {s}; the runtime injected the host timezone", .{f.path}),
        .host_lib => note(a, out, json_lines, "warn", "runtime-injected host library directory {s}", .{f.path}),
        .host_none => note(a, out, json_lines, "info", "no runtime-injected host library directory was found", .{}),
    };
}

fn note(a: Allocator, out: *std.ArrayList(u8), json_lines: ?*std.ArrayList(DoctorLine), kind: []const u8, comptime fmt: []const u8, args: anytype) void {
    const text = str(a, fmt, args);
    if (json_lines) |lines| {
        lines.append(a, .{ .level = doctorLevel(kind), .text = text }) catch oom();
        return;
    }
    out.appendSlice(a, kind) catch oom();
    out.appendSlice(a, " ") catch oom();
    out.appendSlice(a, text) catch oom();
    out.appendSlice(a, "\n") catch oom();
}

const DoctorOpts = struct {
    /// `--strict`: treat `warn` lines as failures alongside `FAIL`.
    strict: bool = false,
    /// `--cvmfs`: check the client. Off unless the flag asks.
    cvmfs: bool = false,
    /// `--cvmfs-parallel`. Null uses `doctor.cvmfs_parallel`.
    parallel: ?u8 = null,
    /// `--mpi`: report fabrics and, in an allocation, run the hello. Off unless the flag asks.
    mpi: bool = false,
    /// `--profiling`: report what perf, valgrind and debuggers may do here.
    profiling: bool = false,
    /// `--cpu-target TARGET`: report whether this machine can present TARGET.
    cpu_target: ?[]const u8 = null,
    /// `--workspace`: exercise and describe this existing build workspace.
    workspace: ?[]const u8 = null,
};

fn workspaceCapacityOverride(c: Ctx) ?storage.Capacity {
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_WORKSPACE_CAPACITY"))) |value| return capacityOverride(value);
    }
    return null;
}

fn workspaceExecuteOverride(c: Ctx) ?bool {
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_WORKSPACE_EXEC"))) |value| {
            if (std.mem.eql(u8, value, "ok")) return true;
            if (std.mem.eql(u8, value, "fail")) return false;
        }
    }
    return null;
}

/// Create, write, rename, execute and remove a probe, then describe the
/// workspace's mount, capacity and effective user cache. A build is not run.
fn reportWorkspace(c: Ctx, s: config.Settings, raw_path: []const u8, out: *std.ArrayList(u8), json_lines: ?*std.ArrayList(DoctorLine)) bool {
    const a = c.a;
    if (!std.fs.path.isAbsolute(raw_path)) {
        note(a, out, json_lines, "FAIL", "workspace {s} is not an absolute path", .{raw_path});
        return true;
    }
    const path = storage.canonical(a, raw_path, c.cwd) catch {
        note(a, out, json_lines, "FAIL", "workspace {s} cannot be resolved", .{raw_path});
        return true;
    };
    const stat = fsx.statAt(fsx.cwd, path, true) catch |err| {
        note(a, out, json_lines, "FAIL", "workspace {s} cannot be read ({s})", .{ path, storage.describeError(err) });
        return true;
    };
    if (!stat.isDir()) {
        note(a, out, json_lines, "FAIL", "workspace {s} is not a directory", .{path});
        return true;
    }
    const mount = (storage.mountOf(a, mountinfoSoft(c), path) catch null) orelse {
        note(a, out, json_lines, "FAIL", "workspace {s} is not covered by a readable mount table entry", .{path});
        return true;
    };
    var failed = false;
    const probe: ?storage.WorkspaceProbe = storage.probeWorkspace(c.io, a, path, workspaceExecuteOverride(c)) catch |err| blk: {
        note(a, out, json_lines, "FAIL", "workspace {s} probe could not complete ({s})", .{ path, storage.describeError(err) });
        failed = true;
        break :blk null;
    };
    if (probe) |p| {
        if (p.created and p.written and p.renamed and p.executed and p.removed) {
            note(a, out, json_lines, "ok  ", "workspace {s}: created, wrote, renamed, executed and removed a probe", .{path});
        } else {
            note(a, out, json_lines, "FAIL", "workspace {s}: probe create={s}, write={s}, rename={s}, execute={s}, remove={s}", .{
                path,
                if (p.created) "ok" else "failed",
                if (p.written) "ok" else "failed",
                if (p.renamed) "ok" else "failed",
                if (p.executed) "ok" else "failed",
                if (p.removed) "ok" else "failed",
            });
            failed = true;
        }
    }
    // The workspace path is canonical. A shared root is whatever the site
    // file wrote, so a link or a dot component has to be resolved before the
    // comparison or the workspace looks node-local.
    var shared: std.ArrayList([]const u8) = .empty;
    for (s.shared_scratch.value) |root| shared.append(a, storage.canonical(a, root, c.cwd) catch oom()) catch oom();
    const class = storage.workspaceClass(path, mount.fstype, shared.items);
    note(a, out, json_lines, "info", "workspace {s}: {s} file system, classified {s}", .{ path, mount.fstype, class });
    const available: ?storage.Capacity = workspaceCapacityOverride(c) orelse storage.capacity(path) catch |err| blk: {
        note(a, out, json_lines, "FAIL", "workspace {s}: free bytes and inodes cannot be read ({s})", .{ path, storage.describeError(err) });
        failed = true;
        break :blk null;
    };
    if (available) |free| {
        if (free.exhausted()) {
            note(a, out, json_lines, "FAIL", "workspace {s} has no space left on device ({d} free bytes, {d} free inodes)", .{ path, free.bytes, free.inodes });
            failed = true;
        } else if (free.inodes_counted) {
            note(a, out, json_lines, "info", "workspace {s}: {d} free bytes, {d} free inodes", .{ path, free.bytes, free.inodes });
        } else note(a, out, json_lines, "info", "workspace {s}: {d} free bytes; this file system does not count inodes", .{ path, free.bytes });
    }
    if (storage.hasMountOption(mount.options, "noexec")) {
        note(a, out, json_lines, "FAIL", "workspace {s}: mount {s} has noexec", .{ path, mount.target });
        failed = true;
    } else note(a, out, json_lines, "ok  ", "workspace {s}: mount {s} does not have noexec", .{ path, mount.target });
    if (rpath.cacheHome(a, c.env)) |cache| {
        const canonical_cache = storage.canonical(a, cache, c.cwd) catch cache;
        if (storage.under(canonical_cache, path)) {
            note(a, out, json_lines, "ok  ", "effective XDG cache {s} is private to workspace {s}", .{ canonical_cache, path });
        } else note(a, out, json_lines, "warn", "effective XDG cache {s} is outside workspace {s}", .{ canonical_cache, path });
    } else |_| note(a, out, json_lines, "warn", "effective XDG cache is unavailable: XDG_CACHE_HOME, or HOME for its .cache, must be absolute", .{});
    return failed;
}

fn cvmfsConfigRoot(c: Ctx) []const u8 {
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_CVMFS_CONFIG"))) |p| return p;
    }
    return "/etc/cvmfs";
}

fn cvmfsMountOverride(c: Ctx) ?[]const u8 {
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_CVMFS_ERRNO"))) |v| return v;
    }
    return null;
}

/// The CernVM-FS client: the mount, the proxy in force, `cvmfs_config` when
/// it is on PATH, and an optional metadata read. Returns whether a line said
/// FAIL. A build does not run this.
fn reportCvmfs(c: Ctx, s: config.Settings, tasks: u8, out: *std.ArrayList(u8), json_lines: ?*std.ArrayList(DoctorLine)) bool {
    const a = c.a;
    const repo = cvmfs.repository(c.env);
    const mount = cvmfs.mountState(repo.path, cvmfsMountOverride(c));
    var failed = false;
    switch (mount) {
        .ok => {
            note(a, out, json_lines, "ok  ", "CernVM-FS repository {s} is mounted", .{repo.path});
            if (cvmfs.readTelemetry(a, repo.path)) |t| {
                if (t.revision) |rev| {
                    note(
                        a,
                        out,
                        json_lines,
                        "info",
                        "CernVM-FS xattr telemetry: revision={d} version={s} proxy={s} catalogs={d}",
                        .{ rev, t.version orelse "?", t.proxy orelse "?", t.loaded_catalogs orelse 0 },
                    );
                }
                if (t.io_errors) |nerr| if (nerr > 0) {
                    note(a, out, json_lines, "warn", "CernVM-FS client reports {d} I/O error(s) via user.nioerr xattr", .{nerr});
                };
            }
        },
        .enotconn => {
            note(a, out, json_lines, "FAIL", "CernVM-FS repository {s} is a stale FUSE mount: transport endpoint is not connected", .{repo.path});
            failed = true;
        },
        .eio => note(a, out, json_lines, "warn", "CernVM-FS repository {s} returned an input/output error", .{repo.path}),
        .absent => note(a, out, json_lines, "info", "CernVM-FS repository {s} is not mounted", .{repo.path}),
    }
    const view = cvmfs.classify(a, repo, mount, mountinfoSoft(c), uidMapText(c), c.env) catch oom();
    switch (view.kind) {
        .system => note(a, out, json_lines, "info", "CernVM-FS mount kind is system", .{}),
        .namespace => note(a, out, json_lines, "info", "CernVM-FS mount kind is a cvmfsexec namespace", .{}),
        .mountrepo => note(a, out, json_lines, "info", "CernVM-FS mount kind is mountrepo outside /cvmfs, at {s}", .{view.at}),
        .absent => note(a, out, json_lines, "info", "CernVM-FS mount kind is absent", .{}),
        .other => {},
    }
    if (mountrepoProblem(c, s)) |p| {
        note(a, out, json_lines, "warn", "EESSI is mounted at {s} but its programs need {s}; run inside `cvmfsexec {s} -- ...` (or bind {s} to /cvmfs/{s})", .{ p.at, p.interp, p.name, p.at, p.name });
    }
    const proxy = cvmfs.readProxy(a, c.env, cvmfsConfigRoot(c), repo.name) catch oom();
    switch (proxy.mode) {
        .unset => note(a, out, json_lines, "info", "CernVM-FS HTTP proxy is unset", .{}),
        .direct => if (proxy.host_injected) {
            note(a, out, json_lines, "warn", "CernVM-FS HTTP proxy mode is direct, from environment CVMFS_HTTP_PROXY; a host can inject this", .{});
        } else note(a, out, json_lines, "info", "CernVM-FS HTTP proxy mode is direct, from {s}", .{proxy.from}),
        .proxy => if (proxy.host_injected) {
            note(a, out, json_lines, "warn", "CernVM-FS HTTP proxy {s}, from environment CVMFS_HTTP_PROXY; a host can inject this", .{proxy.value});
        } else note(a, out, json_lines, "info", "CernVM-FS HTTP proxy {s}, from {s}", .{ proxy.value, proxy.from }),
    }
    const path_env = c.env.get("PATH") orelse "";
    if (proc.which(a, "cvmfs_config", path_env) catch null) |exe| {
        if (mount == .enotconn) {
            note(a, out, json_lines, "info", "cvmfs_config probe was not run; the mount is stale", .{});
        } else {
            const probe = cvmfs.runTool(a, exe, &.{ exe, "probe", repo.name }, c.envp);
            if (probe.timed_out) {
                note(a, out, json_lines, "warn", "cvmfs_config probe {s} timed out", .{repo.name});
            } else if (probe.code == 0) {
                note(a, out, json_lines, "ok  ", "cvmfs_config probe {s} exited 0", .{repo.name});
            } else note(a, out, json_lines, "warn", "cvmfs_config probe {s} exited {d}", .{ repo.name, probe.code });
        }
        const check = cvmfs.runTool(a, exe, &.{ exe, "chksetup" }, c.envp);
        if (check.timed_out) {
            note(a, out, json_lines, "warn", "cvmfs_config chksetup timed out", .{});
        } else if (check.code == 0) {
            note(a, out, json_lines, "ok  ", "cvmfs_config chksetup exited 0", .{});
        } else note(a, out, json_lines, "warn", "cvmfs_config chksetup exited {d}", .{check.code});
    } else note(a, out, json_lines, "info", "cvmfs_config is not on PATH, so probe and chksetup were not run", .{});
    if (tasks > 0) {
        const srun = proc.which(a, "srun", path_env) catch null;
        const ran = cvmfs.parallelProbe(a, repo.path, tasks, nonEmpty(c.env.get("SLURM_JOB_ID")) != null, mount == .enotconn, srun, c.envp);
        switch (ran.kind) {
            .off => {},
            .stale => note(a, out, json_lines, "info", "parallel metadata read was not run; the mount is stale", .{}),
            .outside => note(a, out, json_lines, "info", "parallel metadata read of {d} tasks runs only inside an allocation", .{ran.tasks}),
            .srun_ok => note(a, out, json_lines, "ok  ", "srun -n {d} read metadata of {s}", .{ ran.tasks, repo.path }),
            .srun_fail => note(a, out, json_lines, "warn", "srun -n {d} read metadata of {s} and exited {d}", .{ ran.tasks, repo.path, ran.code }),
            .srun_timeout => note(a, out, json_lines, "warn", "srun -n {d} read metadata of {s} and timed out", .{ ran.tasks, repo.path }),
            .fork_ok => note(a, out, json_lines, "ok  ", "parallel metadata read of {d} tasks on {s}", .{ ran.tasks, repo.path }),
            .fork_fail => note(a, out, json_lines, "warn", "parallel metadata read of {d} tasks on {s}: {d} failed", .{ ran.tasks, repo.path, ran.code }),
        }
    }
    return failed;
}

fn bindWord(c: Ctx, name: []const u8) []const u8 {
    return nonEmpty(c.env.get(name)) orelse "unset";
}

/// libfabric, UCX and Slurm binding, then a two-rank hello for each
/// site-approved transport. The hello's variables are not put in this
/// process, and a build does not set them. Nothing here is a FAIL.
/// A kernel setting under /proc/sys, as a number, or null when it cannot be
/// read. Test builds read EB_LOCAL_TEST_PROC_SYS in place of /proc/sys.
fn procSysNumber(c: Ctx, rel: []const u8) ?i64 {
    var root: []const u8 = "/proc/sys";
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_PROC_SYS"))) |p| root = p;
    }
    const path = std.fs.path.join(c.a, &.{ root, rel }) catch oom();
    const text = readSmall(c.a, path) orelse return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t\n"), 10) catch null;
}

/// The doctor level for kernel.perf_event_paranoid N: 2 and below let a user
/// sample their own processes; above 2, as some distributions set it, perf
/// needs privileges.
fn perfParanoidLevel(n: i64) []const u8 {
    return if (n <= 2) "ok  " else "warn";
}

/// The doctor level for kernel.yama.ptrace_scope N: 0 lets a debugger attach
/// to any of the user's processes, 1 only to its own children, 2 and 3 to
/// none without privileges.
fn ptraceScopeLevel(n: i64) []const u8 {
    return switch (n) {
        0 => "ok  ",
        1 => "info",
        else => "warn",
    };
}

fn reportProfiling(c: Ctx, out: *std.ArrayList(u8), json_lines: ?*std.ArrayList(DoctorLine)) void {
    const a = c.a;
    if (procSysNumber(c, "kernel/perf_event_paranoid")) |n| {
        if (n <= 2) {
            note(a, out, json_lines, perfParanoidLevel(n), "perf can sample your own processes (kernel.perf_event_paranoid {d})", .{n});
        } else note(a, out, json_lines, perfParanoidLevel(n), "perf cannot sample unprivileged processes (kernel.perf_event_paranoid {d}); ask the administrators for 2 or less", .{n});
    } else note(a, out, json_lines, "info", "kernel.perf_event_paranoid cannot be read", .{});
    if (procSysNumber(c, "kernel/yama/ptrace_scope")) |n| {
        const level = ptraceScopeLevel(n);
        switch (n) {
            0 => note(a, out, json_lines, level, "debuggers can attach to your running processes (kernel.yama.ptrace_scope 0)", .{}),
            1 => note(a, out, json_lines, level, "gdb and other debuggers can start a program but not attach to a running one you did not start under them (kernel.yama.ptrace_scope 1)", .{}),
            else => note(a, out, json_lines, level, "debuggers cannot attach to processes without privileges (kernel.yama.ptrace_scope {d}); starting a program under valgrind still works", .{n}),
        }
    } else note(a, out, json_lines, "info", "no Yama ptrace restriction", .{});
    const path_env = c.env.get("PATH") orelse "";
    for ([_][]const u8{ "perf", "valgrind", "gdb" }) |name| {
        if (proc.which(a, name, path_env) catch null) |exe| {
            note(a, out, json_lines, "ok  ", "{s}: {s}", .{ name, exe });
        } else note(a, out, json_lines, "info", "{s} is not on PATH; `module spider {s}` finds a module where the stack has one", .{ name, name });
    }
}

test "profiling levels follow the kernel settings" {
    try std.testing.expectEqualStrings("ok  ", perfParanoidLevel(-1));
    try std.testing.expectEqualStrings("ok  ", perfParanoidLevel(2));
    try std.testing.expectEqualStrings("warn", perfParanoidLevel(3));
    try std.testing.expectEqualStrings("warn", perfParanoidLevel(4));
    try std.testing.expectEqualStrings("ok  ", ptraceScopeLevel(0));
    try std.testing.expectEqualStrings("info", ptraceScopeLevel(1));
    try std.testing.expectEqualStrings("warn", ptraceScopeLevel(2));
    try std.testing.expectEqualStrings("warn", ptraceScopeLevel(3));
}

test "variant blocks are known by name only" {
    try std.testing.expect(std.mem.indexOf(u8, variantBlock("perf").?, "-fno-omit-frame-pointer") != null);
    try std.testing.expect(std.mem.endsWith(u8, variantBlock("perf").?, "+ '-perf'"));
    try std.testing.expect(std.mem.indexOf(u8, variantBlock("debug").?, "toolchainopts['noopt'] = True") != null);
    try std.testing.expect(std.mem.endsWith(u8, variantBlock("debug").?, "+ '-debug'"));
    try std.testing.expect(variantBlock("asan") == null);
    try std.testing.expect(std.mem.indexOf(u8, @embedFile("launcher.zig"), "EB_LOCAL_VARIANT_BLOCK") != null);
}

fn reportMpi(c: Ctx, s: config.Settings, out: *std.ArrayList(u8), json_lines: ?*std.ArrayList(DoctorLine)) void {
    const a = c.a;
    const path_env = c.env.get("PATH") orelse "";
    if (proc.which(a, "fi_info", path_env) catch null) |exe| {
        const info = mpi.summarize(a, exe, &.{ exe, "-l" }, c.envp);
        if (info.timed_out) {
            note(a, out, json_lines, "warn", "fi_info timed out", .{});
        } else if (info.code != 0) {
            note(a, out, json_lines, "warn", "fi_info exited {d}", .{info.code});
        } else note(a, out, json_lines, "info", "fi_info: {s}", .{info.line});
    } else note(a, out, json_lines, "info", "fi_info is not on PATH", .{});
    if (proc.which(a, "ucx_info", path_env) catch null) |exe| {
        const info = mpi.summarize(a, exe, &.{ exe, "-v" }, c.envp);
        if (info.timed_out) {
            note(a, out, json_lines, "warn", "ucx_info timed out", .{});
        } else if (info.code != 0) {
            note(a, out, json_lines, "warn", "ucx_info exited {d}", .{info.code});
        } else note(a, out, json_lines, "info", "ucx_info: {s}", .{info.line});
    } else note(a, out, json_lines, "info", "ucx_info is not on PATH", .{});
    const cpu = bindWord(c, "SLURM_CPU_BIND");
    const list = bindWord(c, "SLURM_CPU_BIND_LIST");
    const mem = bindWord(c, "SLURM_MEM_BIND");
    if (std.mem.eql(u8, cpu, "unset") and std.mem.eql(u8, list, "unset") and std.mem.eql(u8, mem, "unset")) {
        note(a, out, json_lines, "info", "no Slurm CPU or memory bind is set", .{});
    } else note(a, out, json_lines, "info", "Slurm bind SLURM_CPU_BIND={s} SLURM_CPU_BIND_LIST={s} SLURM_MEM_BIND={s}", .{ cpu, list, mem });

    if (nonEmpty(c.env.get("SLURM_JOB_ID")) == null) {
        note(a, out, json_lines, "info", "MPI hello was not compiled; this shell is not inside an allocation", .{});
        return;
    }
    if (s.mpi_transports.value.len == 0) {
        note(a, out, json_lines, "info", "no site-approved MPI transport is configured", .{});
        return;
    }
    const mpicc = proc.which(a, "mpicc", path_env) catch null;
    const mpirun = proc.which(a, "mpirun", path_env) catch null;
    if (mpicc == null) {
        note(a, out, json_lines, "info", "mpicc is not on PATH, so the MPI hello was not compiled", .{});
        return;
    }
    const tmp = nonEmpty(c.env.get("TMPDIR")) orelse "/tmp";
    const base = if (fsx.statAt(fsx.cwd, tmp, true)) |st| (if (st.isDir()) tmp else "/tmp") else |_| "/tmp";
    const work = storage.makeWorkspace(a, base) catch {
        note(a, out, json_lines, "warn", "MPI hello was not compiled; {s} could not be created", .{base});
        return;
    };
    defer fsx.deleteTree(a, fsx.cwd, work) catch {};
    var seen_ofi = false;
    var seen_ucx = false;
    for (s.mpi_transports.value) |name| {
        const transport = mpi.parseTransport(name) orelse continue;
        switch (transport) {
            .ofi => {
                if (seen_ofi) continue;
                seen_ofi = true;
            },
            .ucx => {
                if (seen_ucx) continue;
                seen_ucx = true;
            },
        }
        const hello = mpi.runHello(a, transport, mpicc, mpirun, work, c.env, c.envp) catch oom();
        const label = @tagName(transport);
        if (hello.source_error) |msg| {
            note(a, out, json_lines, "warn", "MPI hello could not be written ({s})", .{msg});
            return;
        }
        if (hello.missing_compiler) {
            note(a, out, json_lines, "info", "mpicc is not on PATH, so the MPI hello was not compiled", .{});
            return;
        }
        if (hello.compile_timeout) {
            note(a, out, json_lines, "warn", "mpicc for {s} timed out", .{label});
            continue;
        }
        if (hello.compile_code != 0) {
            note(a, out, json_lines, "warn", "mpicc for {s} exited {d}", .{ label, hello.compile_code });
            continue;
        }
        if (hello.missing_launcher) {
            note(a, out, json_lines, "info", "mpirun is not on PATH, so the MPI hello was not run", .{});
            return;
        }
        if (hello.run_timeout) {
            note(a, out, json_lines, "warn", "mpirun for {s} timed out", .{label});
            continue;
        }
        if (hello.run_code != 0) {
            note(a, out, json_lines, "warn", "mpirun for {s} exited {d}", .{ label, hello.run_code });
            continue;
        }
        if (hello.ranks.len != 2 or hello.ranks[0].size != 2 or hello.ranks[1].size != 2) {
            note(a, out, json_lines, "warn", "MPI {s} hello did not report two ranks", .{label});
            continue;
        }
        if (mpi.sharedCpu(hello.ranks)) {
            note(a, out, json_lines, "warn", "MPI {s} hello ranks share cpu {d} with {s}", .{ label, hello.ranks[0].cpu, hello.override_text });
            continue;
        }
        const cpus = std.fmt.allocPrint(a, "{d},{d}", .{ hello.ranks[0].cpu, hello.ranks[1].cpu }) catch oom();
        note(a, out, json_lines, "ok  ", "MPI {s} hello size {d} on cpus {s} with {s}", .{ label, hello.ranks[0].size, cpus, hello.override_text });
    }
}

fn hasDoctorWarning(out: []const u8, json_lines: []const DoctorLine, json: bool) bool {
    if (json) {
        for (json_lines) |l| if (std.mem.eql(u8, l.level, "warn")) return true;
        return false;
    }
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "warn ")) return true;
    }
    return false;
}

/// Everything about this shell, this node and the configuration that would
/// make a build, `eb-local eb` or a module load go wrong, one line each: ok,
/// info, warn or FAIL. Changes nothing; exits 1 when a line says FAIL. A
/// build needs a site file and `eb-local eb` does not, so without one what
/// stops `eb-local eb` is a FAIL, and with one what stops a build is.
fn cmdDoctor(c: Ctx, s: config.Settings, g: Global, opts: DoctorOpts) u8 {
    const a = c.a;
    var out: std.ArrayList(u8) = .empty;
    var json_lines: std.ArrayList(DoctorLine) = .empty;
    const lines_ptr: ?*std.ArrayList(DoctorLine) = if (g.json_out) &json_lines else null;
    var failed = false;
    note(a, &out, lines_ptr, "ok  ", "eb-local {s}", .{version});

    // Configuration.
    const sources = configSources(c, g);
    for (sources) |src| note(a, &out, lines_ptr, "ok  ", "{s} file {s}", .{ @tagName(src.layer), src.path });
    const local = localStorage(s, c, g);
    const site = s.node_local_root.value.len > 0;
    if (local) {
        note(a, &out, lines_ptr, "ok  ", "builds use a private workspace on this workstation's local disk", .{});
    } else if (site) {
        note(a, &out, lines_ptr, "ok  ", "builds use the allocation's own {s} mount {s}/{s}", .{ s.node_local_fstype.value, s.node_local_root.value, s.node_local_mount.value });
    } else {
        note(a, &out, lines_ptr, "info", "no workspace storage is configured for this Slurm job; set storage.node_local_root or storage.mode = \"local\"", .{});
    }

    // A build reads each secret it gets before it starts, so one of those
    // that cannot be read stops it, whether or not eb uses it. The values
    // are read as a build reads them and never shown.
    for (s.secrets.items) |sec| {
        const gets = config.buildGets(s, sec.name);
        var f: secrets.Failure = .{};
        if (secrets.resolve(a, &.{sec}, c.env, c.envp, nimvaultOf(s), &f)) |values| {
            if (values[0].value.len < secrets.min_redacted_len) {
                note(a, &out, lines_ptr, "warn", "secret {s} from {s} is shorter than {d} bytes and is not removed from logs", .{ sec.name, sec.source, secrets.min_redacted_len });
            } else if (gets) {
                note(a, &out, lines_ptr, "ok  ", "secret {s} can be read from {s}", .{ sec.name, sec.source });
            } else note(a, &out, lines_ptr, "info", "secret {s} can be read from {s}; builds do not get it, as build.secrets [{s}] does not name it", .{ sec.name, sec.source, s.build_secrets.from });
        } else |e| switch (e) {
            error.Unavailable => if (!gets) {
                note(a, &out, lines_ptr, "warn", "{s} [{s}]; builds do not read it, as build.secrets [{s}] does not name it, but one that names it stops there", .{ f.message, sec.from, s.build_secrets.from });
            } else {
                if (s.build_secrets.value == null) {
                    note(a, &out, lines_ptr, if (site) "FAIL" else "warn", "{s} [{s}]; every build stops there, whether or not it uses {s}. " ++
                        "Name in build.secrets the secrets builds need, or in EB_LOCAL_BUILD_SECRETS those one build needs", .{ f.message, sec.from, sec.name });
                } else note(a, &out, lines_ptr, if (site) "FAIL" else "warn", "{s} [{s}]; every build stops there, as build.secrets [{s}] names {s}", .{ f.message, sec.from, s.build_secrets.from, sec.name });
                if (site) failed = true;
            },
            error.OutOfMemory => oom(),
        }
    }

    // Where installs go.
    const p = locate(c, s);
    note(a, &out, lines_ptr, "ok  ", "installs go to {s}: a {s} install, prefix from {s}", .{ p.prefix, if (p.project) "project" else "user", if (p.project) s.project.from else s.prefix.from });
    // The prefix is already canonical. Include the resolved roots a build
    // refuses, and report a path once when the written form and the resolved
    // form are the same directory.
    var reported: std.ArrayList([]const u8) = .empty;
    for (refusedTrees(c, s, true)) |t| {
        if (t.path.len == 0 or !storage.under(p.prefix, t.path)) continue;
        const seen = for (reported.items) |old| {
            if (std.mem.eql(u8, old, t.path)) break true;
        } else false;
        if (seen) continue;
        reported.append(a, t.path) catch oom();
        note(a, &out, lines_ptr, "FAIL", "the install prefix {s} [{s}] is under {s}, {s}; builds refuse it. " ++ outlive ++ "; " ++ prefix_fix, .{ p.prefix, prefixFrom(s, p), t.path, t.what });
        failed = true;
    }
    if (fsx.statAt(fsx.cwd, p.prefix, true)) |st| {
        var zb: [sys.path_max:0]u8 = undefined;
        const acc_err: ?linux.E = if (sys.z(&zb, p.prefix)) |zp| blk: {
            const err = linux.errno(linux.faccessat(linux.AT.FDCWD, zp.ptr, linux.W_OK | linux.X_OK, 0));
            break :blk if (err == .SUCCESS) null else err;
        } else |_| .NAMETOOLONG;
        if (!st.isDir()) {
            note(a, &out, lines_ptr, "FAIL", "{s} is not a directory", .{p.prefix});
            failed = true;
        } else if (acc_err) |ae| {
            note(a, &out, lines_ptr, "FAIL", "you cannot write to {s} ({s})", .{ p.prefix, sys.describeErrno(ae) });
            failed = true;
        } else if (prefixCapacity(c, p.prefix)) |cap| {
            if (cap.exhausted()) {
                note(a, &out, lines_ptr, "FAIL", "installation prefix {s} has no space left on device ({d} free bytes, {d} free inodes)", .{ p.prefix, cap.bytes, cap.inodes });
                failed = true;
            }
        }
        if (p.project and st.isDir()) {
            if (st.mode & 0o002 != 0) {
                note(a, &out, lines_ptr, "FAIL", "project directory {s} is writable by others; anyone could add modules the group loads. chmod o-w it", .{p.prefix});
                failed = true;
            }
            if (st.mode & 0o2000 == 0) note(a, &out, lines_ptr, "warn", "project directory {s} has no setgid bit, so installs keep the installer's group; chmod g+s it", .{p.prefix});
        }
    } else |_| {
        if (p.project) {
            note(a, &out, lines_ptr, "FAIL", "project directory {s} does not exist; the project owner creates it with the project group and chmod 2770", .{p.prefix});
            failed = true;
        } else {
            var ancestor: []const u8 = p.prefix;
            while (ancestor.len > 1) {
                if (fsx.statAt(fsx.cwd, ancestor, true)) |_| break else |_| {}
                ancestor = std.fs.path.dirname(ancestor) orelse "/";
            }
            var zb: [sys.path_max:0]u8 = undefined;
            const acc_err: ?linux.E = if (sys.z(&zb, ancestor)) |zp| blk: {
                const err = linux.errno(linux.faccessat(linux.AT.FDCWD, zp.ptr, linux.W_OK | linux.X_OK, 0));
                break :blk if (err == .SUCCESS) null else err;
            } else |_| .NAMETOOLONG;
            if (acc_err) |ae| {
                note(a, &out, lines_ptr, "FAIL", "installation prefix {s} cannot be created under {s} ({s})", .{ p.prefix, ancestor, sys.describeErrno(ae) });
                failed = true;
            } else if (prefixCapacity(c, ancestor)) |cap| {
                if (cap.exhausted()) {
                    note(a, &out, lines_ptr, "FAIL", "installation prefix {s} has no space left on device ({d} free bytes, {d} free inodes)", .{ p.prefix, cap.bytes, cap.inodes });
                    failed = true;
                } else note(a, &out, lines_ptr, "info", "{s} does not exist yet; the first build creates it", .{p.prefix});
            } else note(a, &out, lines_ptr, "info", "{s} does not exist yet; the first build creates it", .{p.prefix});
        }
    }

    if (doctorShadows(c, s, p, &out, lines_ptr)) failed = true;
    doctorForwarders(c, s, p, &out, lines_ptr);
    doctorHook(c, s, p, &out, lines_ptr);

    // What this shell carries.
    var leftovers: usize = 0;
    for (install_vars) |v| if (c.env.get(v)) |val| {
        if (ownInstallVar(c, s, p, v, val)) |why| {
            note(a, &out, lines_ptr, "ok  ", "{s} {s}", .{ v, why });
            continue;
        }
        leftovers += 1;
        note(a, &out, lines_ptr, "warn", "{s}={s} is set in this shell; eb-local builds clear it, but EESSI-extend or eb run by hand would use it", .{ v, val });
    };
    if (leftovers == 0) note(a, &out, lines_ptr, "ok  ", "no other EESSI or EasyBuild install variable is set in this shell", .{});

    // What eb-local eb needs: the EESSI init, and at most one install variable.
    const eb_stop = if (site) "warn" else "FAIL";
    const init = extend.initPath(a, c.env) catch oom();
    if (fsx.statAt(fsx.cwd, init, true)) |st| {
        if (!st.isReg()) {
            note(a, &out, lines_ptr, eb_stop, "{s} is not a regular file, so `eb-local eb` stops; set EESSI_CVMFS_REPO or EESSI_VERSION if EESSI is elsewhere", .{init});
            if (!site) failed = true;
        } else if (!readable(init)) {
            note(a, &out, lines_ptr, eb_stop, "{s} cannot be read, so `eb-local eb` stops; set EESSI_CVMFS_REPO or EESSI_VERSION if EESSI is elsewhere", .{init});
            if (!site) failed = true;
        } else {
            note(a, &out, lines_ptr, "ok  ", "`eb-local eb` applies {s}", .{init});
        }
    } else |_| {
        note(a, &out, lines_ptr, eb_stop, "{s} is missing, so `eb-local eb` stops; set EESSI_CVMFS_REPO or EESSI_VERSION if EESSI is elsewhere", .{init});
        if (!site) failed = true;
    }
    if (extend.select(c.env)) |sel| {
        const name = extend.variable(sel.mode);
        if (c.env.get(name)) |v| {
            // `eb-local eb` creates a user prefix, but EESSI-extend refuses
            // to load for a project directory that is not there.
            if (sel.mode == .project and !isDir(v)) {
                note(a, &out, lines_ptr, eb_stop, "EESSI_PROJECT_INSTALL={s} is not a directory, so EESSI-extend refuses to load and `eb-local eb` stops; the project owner creates it with the project group and chmod 2770", .{q(a, v)});
                if (!site) failed = true;
            } else {
                const configured = configuredInstall(p);
                if (matchesConfiguredInstall(c, configured, sel, v)) {
                    note(a, &out, lines_ptr, "ok  ", "`eb-local eb` makes a {s} install: {s}={s}", .{ @tagName(sel.mode), name, q(a, v) });
                } else {
                    note(a, &out, lines_ptr, "warn", "`eb-local eb` keeps explicitly exported {s}={s}, a {s} install that does not match configured {s}={s}; unset {s} to use configuration", .{
                        name,
                        q(a, v),
                        @tagName(sel.mode),
                        configured.variable(),
                        q(a, configured.prefix),
                        name,
                    });
                }
            }
        } else {
            const install = configuredInstall(p);
            note(a, &out, lines_ptr, "ok  ", "`eb-local eb` exports {s}={s}, the {s} selected by configuration", .{
                install.variable(),
                q(a, install.prefix),
                install.setting(),
            });
        }
    } else |_| {
        note(a, &out, lines_ptr, eb_stop, "more than one of EESSI_USER_INSTALL, EESSI_PROJECT_INSTALL, EESSI_SITE_INSTALL, EESSI_CVMFS_INSTALL is set, so `eb-local eb` refuses to run", .{});
        if (!site) failed = true;
    }
    for ([_][]const u8{ "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT" }) |v| if (nonEmpty(c.env.get(v))) |value| {
        if (std.mem.eql(u8, v, "LD_PRELOAD") and onlyXalt(value))
            note(a, &out, lines_ptr, "info", "LD_PRELOAD loads only XALT's libxalt_init.so, the site's usage tracker; builds leave it out", .{})
        else
            note(a, &out, lines_ptr, "warn", "{s} is set; programs built with eb-local dev do not need it, and it can mix host libraries into EESSI's", .{v});
    };
    reportForeign(c, s, p.prefix, &out, lines_ptr);

    // The allocation.
    if (local) {
        const lr = checkedLocalRoot(c, s, "doctor checks no further", false, true);
        if (lr.refused_reason) |why| {
            note(a, &out, lines_ptr, "FAIL", "{s}; builds refuse it", .{why});
            failed = true;
        } else if (lr.refused_fstype) |fstype| {
            note(a, &out, lines_ptr, "FAIL", "workstation workspace directory {s} is on {s}, which is memory-backed, network or shared storage; builds refuse it. Set XDG_CACHE_HOME to a directory on this workstation's local disk", .{ lr.path, fstype });
            failed = true;
        } else if (workspaceCapacityOverride(c) orelse storage.capacity(lr.capacity_path) catch null) |cap| {
            if (cap.exhausted()) {
                note(a, &out, lines_ptr, "FAIL", "workstation build space {s} has no space left on device ({d} free bytes, {d} free inodes)", .{ lr.path, cap.bytes, cap.inodes });
                failed = true;
            } else if (cap.inodes_counted) {
                note(a, &out, lines_ptr, "ok  ", "workstation build space {s}: {d} free bytes, {d} free inodes", .{ lr.path, cap.bytes, cap.inodes });
            } else note(a, &out, lines_ptr, "ok  ", "workstation build space {s}: {d} free bytes; this file system does not count inodes", .{ lr.path, cap.bytes });
        } else {
            note(a, &out, lines_ptr, "FAIL", "workstation build space {s}: free bytes and inodes cannot be read", .{lr.path});
            failed = true;
        }
    } else if (nonEmpty(c.env.get("SLURM_JOB_ID"))) |job| {
        if (s.node_local_root.value.len > 0) {
            var r: storage.Refusal = .{};
            if (storage.jobRoot(a, nodeLocal(s), job, userName(c, s, "doctor checks no further"), mountinfoSoft(c), callerUid(c), &r)) |jr| {
                note(a, &out, lines_ptr, "ok  ", "Slurm job {s}: build space {s}", .{ job, jr.path });
            } else |e| switch (e) {
                error.Refused => {
                    note(a, &out, lines_ptr, "FAIL", "Slurm job {s}: {s}; builds refuse it. {s}", .{ job, r.message, r.fix });
                    failed = true;
                },
                error.OutOfMemory => oom(),
            }
        }
    } else {
        note(a, &out, lines_ptr, "info", "not in a Slurm job; builds need one on the node type that will run the software{s}{s}", .{ if (s.allocation_hint.value.len > 0) ", for example: " else "", s.allocation_hint.value });
    }

    // Modules and the stack.
    if (nonEmpty(c.env.get("EESSI_SOFTWARE_SUBDIR"))) |sub| {
        note(a, &out, lines_ptr, "ok  ", "EESSI {s} is loaded for {s}", .{ c.env.get("EESSI_VERSION") orelse "?", sub });
    } else note(a, &out, lines_ptr, "info", "EESSI is not loaded in this shell; eval \"$(eb-local env)\" loads it with your modules", .{});
    noteGuard(c, &out, lines_ptr);
    const versions = std.fs.path.join(a, &.{ p.prefix, "versions" }) catch oom();
    if (fsx.statAt(fsx.cwd, versions, false)) |_| {
        const mp = c.env.get("MODULEPATH") orelse "";
        var seen = false;
        var it = std.mem.splitScalar(u8, mp, ':');
        while (it.next()) |d| {
            if (d.len == 0) continue;
            const resolved = storage.canonical(a, d, c.cwd) catch d;
            if (storage.under(resolved, p.prefix)) {
                seen = true;
                break;
            }
        }
        if (seen) note(a, &out, lines_ptr, "ok  ", "your modules are on MODULEPATH", .{}) else note(a, &out, lines_ptr, "warn", "your modules are not on MODULEPATH in this shell; eval \"$(eb-local env)\"", .{});
    } else |_| {}
    if (nonEmpty(c.env.get("LMOD_CMD")) == null and nonEmpty(c.env.get("MODULESHOME")) == null) {
        const inits = lmodInits(a, c.env);
        // The init must define the module command, and the build launcher must find an Lmod executable for that init.
        var env = c.env.clone(a) catch oom();
        for (shell_startup) |name| _ = env.swapRemove(name);
        var defined: ?[]const u8 = null;
        var shell_only: ?[]const u8 = null;
        var any_readable = false;
        for (inits) |file| {
            if (!readable(file)) continue;
            any_readable = true;
            if (initDefinesModule(c, &env, file)) {
                if (launcher.runsLmodFrom(a, c.env, file)) {
                    defined = file;
                    break;
                }
                if (shell_only == null) shell_only = file;
            }
        }
        if (defined) |file| {
            note(a, &out, lines_ptr, "info", "no module command in this shell; builds apply {s}", .{file});
        } else if (shell_only) |file| {
            note(a, &out, lines_ptr, if (site) "FAIL" else "warn", "no module command in this shell; {s} defines one, but builds find no Lmod executable for it and stop there", .{file});
            if (site) failed = true;
        } else if (!any_readable) {
            note(a, &out, lines_ptr, if (site) "FAIL" else "warn", "no module command in this shell, and none of {s}, {s} or {s} can be read; builds stop there, and the module commands env and dev print do not run", .{ launcher.listedInit(inits[0]), launcher.listedInit(inits[1]), launcher.listedInit(inits[2]) });
            if (site) failed = true;
        } else {
            note(a, &out, lines_ptr, if (site) "FAIL" else "warn", "no module command in this shell, and none of {s}, {s} or {s} defined one; builds stop there, and the module commands env and dev print do not run", .{ launcher.listedInit(inits[0]), launcher.listedInit(inits[1]), launcher.listedInit(inits[2]) });
            if (site) failed = true;
        }
    } else if (!onModulePath(a, c.env.get("MODULEPATH") orelse "", s.stack_module.value)) {
        // A build keeps the shell's module command, and with it MODULEPATH,
        // and applies no init that would put EESSI's modules there; it adds
        // EESSI's module directory when that holds the stack.
        const repo = nonEmpty(c.env.get("EESSI_CVMFS_REPO")) orelse "/cvmfs/software.eessi.io";
        const eessi_dir = std.fs.path.join(a, &.{ repo, "init", "modules" }) catch oom();
        if (onModulePath(a, eessi_dir, s.stack_module.value)) {
            note(a, &out, lines_ptr, "info", "no directory on MODULEPATH in this shell holds stack.module, {s} [{s}]; builds, env and dev add {s}, which does", .{ s.stack_module.value, s.stack_module.from, eessi_dir });
        } else {
            note(a, &out, lines_ptr, if (site) "FAIL" else "warn", "no directory on MODULEPATH in this shell holds stack.module, {s} [{s}], so builds, env and dev cannot load it; module use {s}/init/modules adds EESSI's module directory", .{ s.stack_module.value, s.stack_module.from, repo });
            if (site) failed = true;
        }
    }
    if (nonEmpty(c.env.get("LMOD_EXACT_MATCH"))) |exact| {
        if (lmodExactMatchEnabled(exact)) {
            note(a, &out, lines_ptr, "warn", "LMOD_EXACT_MATCH={s} is set; bare `module load {s}` fails in manual shells, so builds and `eb-local eb` export LMOD_EXACT_MATCH=no", .{ exact, s.extend_module.value });
        }
    }
    if (proc.which(a, "rtrash", c.env.get("PATH") orelse "") catch null) |_| {
        note(a, &out, lines_ptr, "ok  ", "rtrash is on PATH: clean and uninstall move files to the trash", .{});
    } else note(a, &out, lines_ptr, "warn", "rtrash is not on PATH: clean and uninstall remove nothing unless given --delete", .{});

    if (opts.cvmfs) {
        const tasks = opts.parallel orelse s.cvmfs_parallel.value;
        if (reportCvmfs(c, s, tasks, &out, lines_ptr)) failed = true;
    }
    if (opts.mpi) reportMpi(c, s, &out, lines_ptr);
    if (opts.profiling) reportProfiling(c, &out, lines_ptr);
    const target_out = if (opts.cpu_target) |t| reportCpuTarget(c, t, &out, lines_ptr) else false;
    if (opts.workspace) |workspace| {
        if (reportWorkspace(c, s, workspace, &out, lines_ptr)) failed = true;
    }

    const warned = hasDoctorWarning(out.items, json_lines.items, g.json_out);
    const strict_fail = opts.strict and warned;
    const any_failed = failed or strict_fail;
    const managed_build = site or local;
    const summary = if (failed)
        (if (managed_build) "Something above says FAIL; builds stop there." else "Something above says FAIL; `eb-local eb` stops there, and `eb-local RECIPE` needs a site file.")
    else if (strict_fail)
        "Something above says warn (--strict); warnings fail under --strict."
    else if (target_out)
        "The --cpu-target build stops at the warn line above; nothing else stops a build for this machine's own CPU."
    else if (managed_build)
        "Nothing above stops a build."
    else
        "Nothing above stops `eb-local eb`; `eb-local RECIPE` needs a site file.";
    if (g.json_out) {
        jsonout.emit(a, DoctorReport{
            .site_file = site,
            .failed = any_failed,
            .lines = json_lines.items,
            .summary = summary,
        });
        return if (any_failed) 1 else 0;
    }
    out.appendSlice(a, "\n") catch oom();
    out.appendSlice(a, summary) catch oom();
    out.appendSlice(a, "\n") catch oom();
    if (!emit(out.items)) return 1;
    return if (any_failed) 1 else 0;
}

/// Whether an `LMOD_EXACT_MATCH` value enables exact module matching.
fn lmodExactMatchEnabled(value: []const u8) bool {
    return std.ascii.eqlIgnoreCase(value, "yes") or
        std.ascii.eqlIgnoreCase(value, "true") or
        std.ascii.eqlIgnoreCase(value, "on") or
        std.mem.eql(u8, value, "1");
}

// ---- submit ---------------------------------------------------------------

const SubmitOpts = struct {
    /// Comma-separated target names; empty means every configured target.
    on: []const u8 = "",
    /// Print the scripts and sbatch commands; create and submit nothing.
    print: bool = false,
};

/// A job name part: letters, digits, '.', '-' and '_' kept, the rest '_'.
fn jobNamePart(a: Allocator, s: []const u8) []const u8 {
    const out = a.dupe(u8, s[0..@min(s.len, 64)]) catch oom();
    for (out) |*ch| if (!(std.ascii.isAlphanumeric(ch.*) or ch.* == '.' or ch.* == '-' or ch.* == '_')) {
        ch.* = '_';
    };
    return out;
}

fn qSingleLine(a: Allocator, s: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, s, "\n\r") == null) return q(a, s);
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "$'") catch oom();
    for (s) |ch| switch (ch) {
        '\\' => out.appendSlice(a, "\\\\") catch oom(),
        '\'' => out.appendSlice(a, "\\'") catch oom(),
        '\n' => out.appendSlice(a, "\\n") catch oom(),
        '\r' => out.appendSlice(a, "\\r") catch oom(),
        '\t' => out.appendSlice(a, "\\t") catch oom(),
        0...8, 11...12, 14...31, 127 => out.print(a, "\\x{x:0>2}", .{ch}) catch oom(),
        else => out.append(a, ch) catch oom(),
    };
    out.append(a, '\'') catch oom();
    return out.items;
}

/// Append the global options that selected this configuration.
fn appendConfigurationOptions(c: Ctx, s: config.Settings, g: Global, p: Place, line: *std.ArrayList([]const u8)) void {
    const a = c.a;
    if (g.config_file) |f| line.appendSlice(a, &.{ "--config", qSingleLine(a, storage.canonical(a, f, c.cwd) catch oom()) }) catch oom();
    if (s.profile) |pr| line.appendSlice(a, &.{ "--profile", qSingleLine(a, pr) }) catch oom();
    if (p.project) line.appendSlice(a, &.{ "--project", qSingleLine(a, p.prefix) }) catch oom();
    if (g.variant) |v| line.appendSlice(a, &.{ "--variant", v }) catch oom();
    line.appendSlice(a, maskOptionWords(a, g)) catch oom();
}

/// `--cpu-target`, `--mask` and `--no-audit` as the command line that
/// reproduces them, empty without a target.
fn maskOptionWords(a: Allocator, g: Global) []const []const u8 {
    const t = g.cpu_target orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    out.appendSlice(a, &.{ "--cpu-target", qSingleLine(a, t) }) catch oom();
    if (g.mask != .auto) out.appendSlice(a, &.{ "--mask", @tagName(g.mask) }) catch oom();
    if (g.mask_allow_archspec) out.append(a, "--mask-allow-archspec-mismatch") catch oom();
    if (g.no_audit) out.append(a, "--no-audit") catch oom();
    if (g.audit_allow) |f| out.appendSlice(a, &.{ "--audit-allow", qSingleLine(a, f) }) catch oom();
    return out.items;
}

/// The command a batch job runs to build: this program, the options that
/// chose this configuration, and the recipe with its eb options as given.
fn jobCommand(c: Ctx, s: config.Settings, g: Global, p: Place, args: []const []const u8) []const u8 {
    const a = c.a;
    var self_buf: [sys.path_max]u8 = undefined;
    const self = selfExe(&self_buf) orelse die("cannot find this program's own path", .{});
    var line: std.ArrayList([]const u8) = .empty;
    line.appendSlice(a, &.{ "exec", qSingleLine(a, self) }) catch oom();
    appendConfigurationOptions(c, s, g, p, &line);
    for (if (g.run_tool != null) g.run_replay else args) |x| line.append(a, qSingleLine(a, x)) catch oom();
    return std.mem.join(a, " ", line.items) catch oom();
}

/// An sbatch line for each node type the site file lists, which runs the
/// build as a batch job there. The job runs, and writes its output as
/// JOBNAME-JOBID.out, in the directory eb-local runs in, as a job of submit
/// runs there.
fn batchLines(c: Ctx, s: config.Settings, g: Global, p: Place, args: []const []const u8) []const []const u8 {
    const a = c.a;
    const types = nodeTypes(s);
    if (types.len == 0) return &.{};
    const wrap = qSingleLine(a, jobCommand(c, s, g, p, args));
    const recipe = jobNamePart(a, std.fs.path.basename(args[0]));
    var lines: std.ArrayList([]const u8) = .empty;
    const dir = qSingleLine(a, c.cwd);
    for (types) |t| lines.append(a, str(a, "sbatch {s} --job-name=eb-local-{s}-{s} --chdir={s} --output=%x-%j.out --wrap={s}", .{ t.sbatch, t.name, recipe, dir, wrap })) catch oom();
    return lines.items;
}

/// The node types the site file lists, with a warning where it lists them
/// under their old name.
fn nodeTypes(s: config.Settings) []const config.NodeType {
    if (s.node_types_old_key) |where|
        warn("{s}: [build.targets] is now [build.node_types]; eb-local reads the old name until 4.0.0", .{where});
    return s.node_types.value;
}

fn sbatchValue(a: Allocator, v: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, v, "\n\r") != null)
        die("#SBATCH directive value {s} has a newline; #SBATCH directives are single lines", .{qSingleLine(a, v)});
    // An apostrophe starts a quote in the scheduler's directive scanner,
    // the same way a double quote does, even when the path has no space.
    if (std.mem.indexOfAny(u8, v, " \t\"\\'") == null) return v;
    var out: std.ArrayList(u8) = .empty;
    out.append(a, '"') catch oom();
    for (v) |ch| switch (ch) {
        '"', '\\' => {
            out.append(a, '\\') catch oom();
            out.append(a, ch) catch oom();
        },
        else => out.append(a, ch) catch oom(),
    };
    out.append(a, '"') catch oom();
    return out.items;
}

/// One batch job per configured node type, each running this eb-local with
/// the same recipe, options and configuration inside its own allocation, so
/// a module is built for every CPU target the site has.
fn cmdSubmit(c: Ctx, s: config.Settings, g: Global, args: []const []const u8, o: SubmitOpts) u8 {
    const a = c.a;
    warn("submit is deprecated and is removed in 4.0.0; eb-local --explain RECIPE prints an sbatch line for each node type", .{});
    if (args.len == 0) die("submit needs an easyconfig: eb-local submit [--on NAME,...] [--print] RECIPE [eb options]", .{});
    const all = nodeTypes(s);
    if (all.len == 0) die("no build.node_types in the site file, so there is nothing to submit to; build inside an allocation with eb-local RECIPE", .{});
    var chosen: std.ArrayList(config.NodeType) = .empty;
    if (o.on.len == 0) {
        chosen.appendSlice(a, all) catch oom();
    } else {
        var names = std.mem.splitScalar(u8, o.on, ',');
        while (names.next()) |n| {
            const t = for (all) |cand| {
                if (std.mem.eql(u8, cand.name, n)) break cand;
            } else {
                var known: std.ArrayList([]const u8) = .empty;
                for (all) |k| known.append(a, k.name) catch oom();
                die("--on {s}: no such node type; the site has {s}", .{ n, std.mem.join(a, ", ", known.items) catch oom() });
            };
            for (chosen.items) |already| {
                if (std.mem.eql(u8, already.name, t.name)) break;
            } else chosen.append(a, t) catch oom();
        }
    }
    const p = place(c, s);
    if (std.mem.indexOfAny(u8, p.prefix, "\n\r") != null)
        die("installation prefix {s} has a newline; #SBATCH directives are single lines", .{qSingleLine(a, p.prefix)});
    if (std.mem.indexOfAny(u8, c.cwd, "\n\r") != null)
        die("working directory {s} has a newline; #SBATCH directives are single lines", .{qSingleLine(a, c.cwd)});
    const sbatch = (proc.which(a, "sbatch", c.env.get("PATH") orelse "") catch null) orelse
        if (o.print) "sbatch" else die("sbatch is not on PATH", .{});
    const command = jobCommand(c, s, g, p, args);

    const root = std.fs.path.join(a, &.{ p.prefix, ".eb-local" }) catch oom();
    const jobs = std.fs.path.join(a, &.{ root, "jobs" }) catch oom();
    const logs = std.fs.path.join(a, &.{ root, "logs" }) catch oom();
    const recipe = jobNamePart(a, std.fs.path.basename(args[0]));
    const stamp = submitStamp(a, c);
    var plan: std.ArrayList(SubmitJob) = .empty;
    for (chosen.items) |t| {
        const log_out = sbatchValue(a, str(a, "{s}/submit-{s}-%j.out", .{ logs, t.name }));
        const chdir_val = sbatchValue(a, c.cwd);
        const script = str(a,
            \\#!/bin/bash
            \\#SBATCH --job-name=eb-local-{s}-{s}
            \\#SBATCH --output={s}
            \\#SBATCH --chdir={s}
            \\{s}
            \\
        , .{ t.name, recipe, log_out, chdir_val, command });
        const preferred = std.fs.path.join(a, &.{ jobs, str(a, "{s}-{s}-{s}.sh", .{ stamp, t.name, recipe }) }) catch oom();
        // `--print` only stats. A real submit reserves below, and the plan
        // names that reserved path.
        const path = if (o.print) chooseSubmitPath(a, preferred) else "";
        const argv: []const []const u8 = if (o.print) submitArgv(a, sbatch, t.sbatch, path) else &.{};
        plan.append(a, .{
            .name = t.name,
            .script = script,
            .preferred = preferred,
            .options = t.sbatch,
            .path = path,
            .argv = argv,
        }) catch oom();
    }
    if (o.print) {
        for (plan.items) |job| {
            say("# {s}: {s}", .{ job.name, std.mem.join(a, " ", job.argv) catch oom() });
            if (!emit(job.script)) return 1;
        }
        return 0;
    }
    // Reserve each final path before the plan is printed. The line then
    // names the file sbatch receives, including a -2, -3, ... suffix when
    // the preferred name is taken. The body is written after the plan.
    const jobs_missing = firstMissingAncestor(jobs);
    const logs_missing = firstMissingAncestor(logs);
    common.atomic.makedirs(jobs) catch |e| die("cannot create {s} ({s})", .{ jobs, storage.describeError(e) });
    common.atomic.makedirs(logs) catch |e| die("cannot create {s} ({s})", .{ logs, storage.describeError(e) });
    var fault: SubmitFault = .{ .kind = .create, .path = jobs, .err = error.Unexpected };
    if (submitReserved(c, plan.items, sbatch, jobs, logs, jobs_missing, logs_missing, &fault)) |status| {
        return status;
    } else |err| switch (err) {
        error.PlanNotPrinted => return unlisted("submitted"),
        error.OutOfMemory => oom(),
        error.SubmitFailed => raiseSubmitFault(fault),
    }
}

/// The stamp in a retained submit script's name. The test artifact may pin
/// it, so a collision can be forced; a release build always uses seconds and
/// the process id.
fn submitStamp(a: Allocator, c: Ctx) []const u8 {
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_SUBMIT_STAMP"))) |s| {
            if (std.mem.indexOfAny(u8, s, "/\x00") == null) return s;
        }
    }
    return str(a, "{d}.{d}", .{ nowSecs(), linux.getpid() });
}

/// A free path for `--print`, which must not create a file. A real submit
/// reserves with `reserveSubmitScript` instead, so the printed name is the
/// file that was created.
fn chooseSubmitPath(a: Allocator, preferred: []const u8) []const u8 {
    var n: usize = 0;
    while (n < 1000) : (n += 1) {
        const path = if (n == 0) preferred else submitScriptSuffix(a, preferred, n + 1);
        if (!exists(path)) return path;
    }
    die("cannot write {s}: the name and its suffixes are already taken", .{preferred});
}

/// `sbatch` plus its options and the script path, as separate words.
fn submitArgv(a: Allocator, sbatch: []const u8, options: []const u8, path: []const u8) []const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, sbatch) catch oom();
    var words = std.mem.tokenizeScalar(u8, options, ' ');
    while (words.next()) |w| argv.append(a, w) catch oom();
    argv.append(a, path) catch oom();
    return argv.items;
}

/// `preferred` with `-N` before a trailing `.sh`, for the Nth collision.
fn submitScriptSuffix(a: Allocator, path: []const u8, n: usize) []const u8 {
    if (std.mem.endsWith(u8, path, ".sh"))
        return str(a, "{s}-{d}.sh", .{ path[0 .. path.len - 3], n });
    return str(a, "{s}-{d}", .{ path, n });
}

/// The nearest missing ancestor of `path`, including `path` when it is missing.
fn firstMissingAncestor(path: []const u8) ?[]const u8 {
    var probe: []const u8 = path;
    var missing: ?[]const u8 = null;
    while (probe.len > 1) {
        if (exists(probe)) break;
        missing = probe;
        probe = std.fs.path.dirname(probe) orelse break;
    }
    return missing;
}

fn pathCovers(parent: []const u8, child: []const u8) bool {
    if (std.mem.eql(u8, parent, child)) return true;
    return child.len > parent.len and child[parent.len] == '/' and std.mem.startsWith(u8, child, parent);
}

const SubmitJob = struct {
    name: []const u8,
    script: []const u8,
    preferred: []const u8,
    options: []const u8,
    path: []const u8,
    argv: []const []const u8,
};

const SubmitFault = struct {
    kind: enum { create, mode, taken, open, write, start },
    path: []const u8,
    err: anyerror,
};

fn raiseSubmitFault(f: SubmitFault) noreturn {
    switch (f.kind) {
        .create => die("cannot create {s} ({s})", .{ f.path, storage.describeError(f.err) }),
        .mode => die("cannot set the mode of {s} ({s})", .{ f.path, storage.describeError(f.err) }),
        .taken => die("cannot write {s}: the name and its suffixes are already taken", .{f.path}),
        .open => die("cannot open {s} ({s})", .{ f.path, storage.describeError(f.err) }),
        .write => die("cannot write {s} ({s})", .{ f.path, storage.describeError(f.err) }),
        .start => die("cannot start {s}", .{f.path}),
    }
}

const ExclusiveOpen = union(enum) {
    fd: sys.fd_t,
    busy,
    fail: SubmitFault,
};

/// Reserve, write, and submit `plan`. An error removes every script this
/// call reserved and has not handed to sbatch. `error.PlanNotPrinted` also
/// removes directories this call created, and only those.
fn submitReserved(
    c: Ctx,
    plan: []SubmitJob,
    sbatch: []const u8,
    jobs_dir: []const u8,
    logs_dir: []const u8,
    jobs_missing: ?[]const u8,
    logs_missing: ?[]const u8,
    fault: *SubmitFault,
) error{ SubmitFailed, PlanNotPrinted, OutOfMemory }!u8 {
    const a = c.a;
    var handed: usize = 0;
    var rollback_dirs = false;
    var created: std.ArrayList([]const u8) = .empty;
    errdefer {
        // Cleanup runs before the failure is described. A failed unlink
        // must not replace the errno of the write, sync or close.
        const kept = sys.last_errno;
        defer sys.last_errno = kept;
        if (rollback_dirs) {
            undoSubmitReserve(a, jobs_dir, logs_dir, jobs_missing, logs_missing, created.items);
        } else {
            dropUnsubmitted(plan, handed);
            if (handed == 0) {
                for (created.items) |p| sys.unlinkat(fsx.cwd, p, 0) catch {};
            }
        }
    }
    for (plan) |*job| {
        if (plantSubmitRace(c, job.preferred)) |planted| created.append(a, planted) catch return error.OutOfMemory;
        job.path = reserveSubmitScript(a, job.preferred, fault) catch return error.SubmitFailed;
        created.append(a, job.path) catch return error.OutOfMemory;
        job.argv = submitArgv(a, sbatch, job.options, job.path);
    }
    {
        var plan_text: std.ArrayList(u8) = .empty;
        for (plan) |job| {
            const line = std.mem.join(a, " ", job.argv) catch return error.OutOfMemory;
            plan_text.print(a, "eb-local: {s}: {s}\n", .{ job.name, line }) catch return error.OutOfMemory;
        }
        if (!emit(plan_text.items)) {
            rollback_dirs = true;
            return error.PlanNotPrinted;
        }
    }
    var failed = false;
    const guard = Guard.hold();
    defer guard.release();
    for (plan, 0..) |job, index| {
        if (guard.received()) |sig| {
            dropUnsubmitted(plan, index);
            guard.release();
            return stop(.{ .signal = sig });
        }
        writeReservedScript(job.path, job.script, fault) catch return error.SubmitFailed;
        if (guard.received()) |sig| {
            dropUnsubmitted(plan, index);
            guard.release();
            return stop(.{ .signal = sig });
        }
        const ran = guard.run(a, job.argv, c.envp) catch {
            fault.* = .{ .kind = .start, .path = job.argv[0], .err = error.Unexpected };
            return error.SubmitFailed;
        };
        switch (ran) {
            .exit => |code| {
                if (code != 0) {
                    if (guard.received()) |sig| {
                        dropUnsubmitted(plan, index);
                        guard.release();
                        return stop(.{ .signal = sig });
                    }
                    warn("sbatch refused the {s} job (exit {d})", .{ job.name, code });
                    failed = true;
                }
                // sbatch ran. This script stays, including when sbatch refused it.
                handed = index + 1;
                if (guard.received()) |sig| {
                    dropUnsubmitted(plan, index + 1);
                    guard.release();
                    return stop(.{ .signal = sig });
                }
            },
            .signal => |sig| {
                dropUnsubmitted(plan, index);
                guard.release();
                return stop(.{ .signal = guard.received() orelse sig });
            },
            .unreaped => {
                failed = true;
            },
        }
    }
    if (guard.received()) |sig| {
        guard.release();
        return stop(.{ .signal = sig });
    }
    say("", .{});
    say("eb-local: each job writes {s}/submit-TARGET-JOBID.out; eb-local list shows the result per target.", .{logs_dir});
    return if (failed) 1 else 0;
}

/// Drop reserved scripts and directories this call created for a plan that
/// was not printed. Only this call's files are unlinked. Directories it
/// created are removed with `rmdir`, deepest first, and a directory that
/// another submit has filled is left in place.
fn undoSubmitReserve(
    a: Allocator,
    jobs_dir: []const u8,
    logs_dir: []const u8,
    jobs_missing: ?[]const u8,
    logs_missing: ?[]const u8,
    created: []const []const u8,
) void {
    for (created) |p| sys.unlinkat(fsx.cwd, p, 0) catch {};
    removeCreatedSubmitDirs(a, jobs_dir, logs_dir, jobs_missing, logs_missing);
}

/// Directories this call created, deepest first. Each removal is `rmdir`:
/// `ENOTEMPTY` leaves the directory and whatever another submit put in it.
/// This never walks the directory.
fn removeCreatedSubmitDirs(
    a: Allocator,
    jobs_dir: []const u8,
    logs_dir: []const u8,
    jobs_missing: ?[]const u8,
    logs_missing: ?[]const u8,
) void {
    var dirs: std.ArrayList([]const u8) = .empty;
    appendCreatedChain(a, &dirs, jobs_dir, jobs_missing);
    appendCreatedChain(a, &dirs, logs_dir, logs_missing);
    std.mem.sort([]const u8, dirs.items, {}, deeperPath);
    for (dirs.items) |dir| sys.unlinkat(fsx.cwd, dir, linux.AT.REMOVEDIR) catch {};
}

fn deeperPath(_: void, lhs: []const u8, rhs: []const u8) bool {
    return lhs.len > rhs.len;
}

fn appendCreatedChain(a: Allocator, dirs: *std.ArrayList([]const u8), target: []const u8, top: ?[]const u8) void {
    const root = top orelse return;
    var probe: []const u8 = target;
    while (pathCovers(root, probe)) {
        var seen = false;
        for (dirs.items) |have| {
            if (std.mem.eql(u8, have, probe)) {
                seen = true;
                break;
            }
        }
        if (!seen) dirs.append(a, probe) catch oom();
        if (std.mem.eql(u8, probe, root)) break;
        probe = std.fs.path.dirname(probe) orelse break;
    }
}

/// Unlink reserved scripts from `from` on. Those jobs were not submitted.
fn dropUnsubmitted(jobs: anytype, from: usize) void {
    if (from >= jobs.len) return;
    for (jobs[from..]) |job| {
        if (job.path.len == 0) continue;
        sys.unlinkat(fsx.cwd, job.path, 0) catch {};
    }
}

/// Create an empty `path` with mode 0700. `busy` when that final path already
/// exists, is a directory, or is a symbolic link: the caller then tries
/// another name. `O_EXCL` is what makes the collision visible.
fn openExclusive(path: []const u8) ExclusiveOpen {
    const fd = sys.openat(fsx.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, 0o700) catch |e| switch (e) {
        error.Exists, error.SymLink, error.IsDir => return .busy,
        else => return .{ .fail = .{ .kind = .create, .path = path, .err = e } },
    };
    sys.fchmod(fd, 0o700) catch |e| {
        sys.close(fd);
        sys.unlinkat(fsx.cwd, path, 0) catch {};
        return .{ .fail = .{ .kind = .mode, .path = path, .err = e } };
    };
    return .{ .fd = fd };
}

/// Create `path` and write `body` with mode 0700. False when that final path
/// already exists, is a directory, or is a symbolic link.
fn createExclusiveScript(path: []const u8, body: []const u8) bool {
    switch (openExclusive(path)) {
        .busy => return false,
        .fail => |f| raiseSubmitFault(f),
        .fd => |fd| {
            sys.writeAll(fd, body) catch |e| {
                sys.close(fd);
                sys.unlinkat(fsx.cwd, path, 0) catch {};
                die("cannot write {s} ({s})", .{ path, storage.describeError(e) });
            };
            sys.close(fd);
            return true;
        },
    }
}

/// Reserve `preferred`, or that path with a `-2`, `-3`, ... suffix, with
/// `O_EXCL` and mode 0700. The file is empty until `writeReservedScript`.
/// An earlier job's script is never replaced.
fn reserveSubmitScript(a: Allocator, preferred: []const u8, fault: *SubmitFault) error{SubmitFailed}![]const u8 {
    var n: usize = 0;
    while (n < 1000) : (n += 1) {
        const path = if (n == 0) preferred else submitScriptSuffix(a, preferred, n + 1);
        switch (openExclusive(path)) {
            .busy => {},
            .fd => |fd| {
                sys.close(fd);
                return path;
            },
            .fail => |f| {
                fault.* = f;
                return error.SubmitFailed;
            },
        }
    }
    fault.* = .{ .kind = .taken, .path = preferred, .err = error.Unexpected };
    return error.SubmitFailed;
}

/// Write `body` into a file `reserveSubmitScript` already created.
/// The bytes are synced and the close is checked. NFS reports a lost
/// write from those calls, so either failure is `error.SubmitFailed`
/// and the script is not handed to sbatch.
fn writeReservedScript(path: []const u8, body: []const u8, fault: *SubmitFault) error{SubmitFailed}!void {
    const fd = sys.openat(fsx.cwd, path, .{
        .ACCMODE = .WRONLY,
        .TRUNC = true,
        .NOFOLLOW = true,
    }, 0) catch |e| {
        fault.* = .{ .kind = .open, .path = path, .err = e };
        return error.SubmitFailed;
    };
    sys.writeAll(fd, body) catch |e| {
        sys.close(fd);
        fault.* = .{ .kind = .write, .path = path, .err = e };
        return error.SubmitFailed;
    };
    storage.fsyncWritten(fd) catch |e| {
        sys.close(fd);
        fault.* = .{ .kind = .write, .path = path, .err = e };
        return error.SubmitFailed;
    };
    storage.closeWritten(fd) catch |e| {
        fault.* = .{ .kind = .write, .path = path, .err = e };
        return error.SubmitFailed;
    };
}

/// Write `script` at `preferred`, or at that path with a `-2`, `-3`, ...
/// suffix when the final path is already taken. An earlier job's script is
/// never replaced.
fn retainSubmitScript(a: Allocator, preferred: []const u8, script: []const u8) []const u8 {
    var fault: SubmitFault = undefined;
    const path = reserveSubmitScript(a, preferred, &fault) catch raiseSubmitFault(fault);
    writeReservedScript(path, script, &fault) catch {
        const kept = sys.last_errno;
        sys.unlinkat(fsx.cwd, path, 0) catch {};
        sys.last_errno = kept;
        raiseSubmitFault(fault);
    };
    return path;
}

/// Test builds only. Plant `preferred` before the exclusive create: another
/// process took that name after a stat and before `O_EXCL`. Returns the
/// planted path when this call created it.
fn plantSubmitRace(c: Ctx, preferred: []const u8) ?[]const u8 {
    if (comptime !build_options.test_ops) return null;
    const flag = nonEmpty(c.env.get("EB_LOCAL_TEST_SUBMIT_RACE")) orelse return null;
    if (std.mem.indexOfAny(u8, flag, "/\x00") != null) return null;
    if (exists(preferred)) return null;
    if (!createExclusiveScript(preferred, "#!/bin/bash\n# raced\n")) return null;
    return preferred;
}

fn readRetainedScript(a: Allocator, path: []const u8) ![]const u8 {
    const opened = try fsx.openRegular(fsx.cwd, path, true);
    defer sys.close(opened.fd);
    return fsx.readAll(a, opened.fd, 1 << 16);
}

test "an sbatch directive value quotes an apostrophe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No space, tab, double quote, or backslash: those already take the
    // quoted form. An apostrophe alone still has to be quoted.
    try std.testing.expectEqualStrings("\"/home/o'brien/work\"", sbatchValue(a, "/home/o'brien/work"));
}

test "a forced collision keeps both retained submit scripts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "submit-collision");
    defer fsx.deleteTree(std.testing.allocator, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const preferred = try std.fmt.allocPrint(a, "{s}/1700000000.42-cpu-recipe.sh", .{root});
    const first = retainSubmitScript(a, preferred, "#!/bin/bash\n# first\n");
    const second = retainSubmitScript(a, preferred, "#!/bin/bash\n# second\n");
    try std.testing.expectEqualStrings(preferred, first);
    const suffixed = try std.fmt.allocPrint(a, "{s}/1700000000.42-cpu-recipe-2.sh", .{root});
    try std.testing.expectEqualStrings(suffixed, second);
    try std.testing.expectEqualStrings("#!/bin/bash\n# first\n", try readRetainedScript(a, first));
    try std.testing.expectEqualStrings("#!/bin/bash\n# second\n", try readRetainedScript(a, second));
    const st = try fsx.statAt(fsx.cwd, first, false);
    try std.testing.expectEqual(@as(u32, 0o700), st.perm());
}

test "a candidate created between the stat and the exclusive create is not submitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "submit-race");
    defer fsx.deleteTree(std.testing.allocator, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const preferred = try std.fmt.allocPrint(a, "{s}/1700000000.42-cpu-recipe.sh", .{root});
    const chosen = chooseSubmitPath(a, preferred);
    try std.testing.expectEqualStrings(preferred, chosen);
    try std.testing.expect(createExclusiveScript(preferred, "#!/bin/bash\n# raced\n"));
    var fault: SubmitFault = .{ .kind = .create, .path = preferred, .err = error.Unexpected };
    const reserved = try reserveSubmitScript(a, preferred, &fault);
    const suffixed = try std.fmt.allocPrint(a, "{s}/1700000000.42-cpu-recipe-2.sh", .{root});
    try std.testing.expectEqualStrings(suffixed, reserved);
    const script = "#!/bin/bash\n# second\n";
    try writeReservedScript(reserved, script, &fault);
    try std.testing.expectEqualStrings(reserved, suffixed);
    try std.testing.expectEqualStrings("#!/bin/bash\n# raced\n", try readRetainedScript(a, preferred));
    try std.testing.expectEqualStrings(script, try readRetainedScript(a, reserved));
    const st = try fsx.statAt(fsx.cwd, reserved, false);
    try std.testing.expectEqual(@as(u32, 0o700), st.perm());
}

test "failure after reservation leaves no reserved files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "submit-reserve-fail");
    defer fsx.deleteTree(std.testing.allocator, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const keep = try std.fmt.allocPrint(a, "{s}/keep.txt", .{root});
    try std.testing.expect(createExclusiveScript(keep, "foreign\n"));
    const first = try std.fmt.allocPrint(a, "{s}/job.sh", .{root});
    const second = try std.fmt.allocPrint(a, "{s}/job.sh/next.sh", .{root});
    var jobs = [_]SubmitJob{
        .{ .name = "cpu", .script = "#!/bin/bash\n", .preferred = first, .options = "", .path = "", .argv = &.{} },
        .{ .name = "gpu", .script = "#!/bin/bash\n", .preferred = second, .options = "", .path = "", .argv = &.{} },
    };
    var map: std.process.Environ.Map = .init(a);
    const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(a, &map), .cwd = root };
    var fault: SubmitFault = .{ .kind = .create, .path = first, .err = error.Unexpected };
    try std.testing.expectError(error.SubmitFailed, submitReserved(c, &jobs, "sbatch", root, root, null, null, &fault));
    try std.testing.expect(!exists(first));
    try std.testing.expect(!exists(second));
    try std.testing.expectEqualStrings("foreign\n", try readRetainedScript(a, keep));
    try std.testing.expect(exists(root));
}

test "rollback with a foreign file in a newly created directory keeps that file and directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "submit-rollback");
    defer fsx.deleteTree(std.testing.allocator, fsx.cwd, root) catch {};
    try common.atomic.makedirs(root);
    const jobs = try std.fmt.allocPrint(a, "{s}/fresh/jobs", .{root});
    const logs = try std.fmt.allocPrint(a, "{s}/fresh/logs", .{root});
    const jobs_missing = firstMissingAncestor(jobs);
    const logs_missing = firstMissingAncestor(logs);
    try common.atomic.makedirs(jobs);
    try common.atomic.makedirs(logs);
    const own = try std.fmt.allocPrint(a, "{s}/own.sh", .{jobs});
    const kept = try std.fmt.allocPrint(a, "{s}/foreign.sh", .{jobs});
    try std.testing.expect(createExclusiveScript(kept, "theirs\n"));
    var plan = [_]SubmitJob{
        .{ .name = "cpu", .script = "#!/bin/bash\n", .preferred = own, .options = "", .path = "", .argv = &.{} },
    };
    var map: std.process.Environ.Map = .init(a);
    const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(a, &map), .cwd = root };
    const saved = stdout;
    const full_fd = try sys.openat(linux.AT.FDCWD, "/dev/full", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    defer sys.close(full_fd);
    const quiet = try sys.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    defer sys.close(quiet);
    stdout = .{ .tool = tool, .fd = full_fd, .err_fd = quiet };
    defer stdout = saved;
    var fault: SubmitFault = .{ .kind = .create, .path = own, .err = error.Unexpected };
    try std.testing.expectError(error.PlanNotPrinted, submitReserved(c, &plan, "/no/such/sbatch", jobs, logs, jobs_missing, logs_missing, &fault));
    try std.testing.expect(!exists(own));
    try std.testing.expectEqualStrings("theirs\n", try readRetainedScript(a, kept));
    try std.testing.expect(exists(jobs));
    try std.testing.expect(!exists(logs));
    const fresh = try std.fmt.allocPrint(a, "{s}/fresh", .{root});
    try std.testing.expect(exists(fresh));
}

// ---- uninstall ------------------------------------------------------------

const UninstallOpts = struct {
    dry_run: bool = false,
    delete: bool = false,
    /// A usage log `eb-keep-logs used` reads. Null leaves uninstall as it was.
    usage_log: ?[]const u8 = null,
    /// Limit removal and dependent checks to CPU target trees matching this name.
    target: ?[]const u8 = null,
    /// `--force-with-consumers`: remove a provider that installed trees bind to.
    force_with_consumers: bool = false,
    /// `--prefix`: other prefixes whose trees count as consumers.
    prefixes: []const []const u8 = &.{},
};

fn matchesTarget(tree: []const u8, wanted: ?[]const u8) bool {
    const raw = wanted orelse return true;
    const w = std.mem.trimEnd(u8, raw, "/");
    const t = treeTarget(tree);
    if (std.mem.indexOfScalar(u8, w, '/') != null) return std.mem.eql(u8, t, w);
    return std.mem.eql(u8, std.fs.path.basename(t), w);
}

test "matchesTarget accepts null, full target paths, and short target names" {
    const tree = "/prefix/versions/2026.06/software/linux/x86_64/amd/zen4";
    try std.testing.expect(matchesTarget(tree, null));
    try std.testing.expect(matchesTarget(tree, "x86_64/amd/zen4"));
    try std.testing.expect(matchesTarget(tree, "x86_64/amd/zen4/"));
    try std.testing.expect(matchesTarget(tree, "zen4"));
    try std.testing.expect(!matchesTarget(tree, "zen2"));
    try std.testing.expect(!matchesTarget(tree, "x86_64/amd/zen2"));
    try std.testing.expect(!matchesTarget(tree, "/"));
}

const Found = struct {
    installs: std.ArrayList([]const u8) = .empty,
    modules: std.ArrayList([]const u8) = .empty,
};

fn isDirAt(dir: sys.fd_t, name: []const u8) bool {
    const st = fsx.statAt(dir, name, false) catch return false;
    return st.isDir();
}

/// The path names itself: no component is a symbolic link.
fn literalPath(c: Ctx, path: []const u8) bool {
    var buf: [sys.path_max]u8 = undefined;
    const real = fsx.realpath(fsx.cwd, path, &buf) catch return false;
    _ = c;
    return std.mem.eql(u8, real, path);
}

/// Below `path`, never through a symbolic link, the target roots (a
/// directory holding both software/ and modules/, one per CPU target as
/// EESSI-extend lays them out), and in each, software/NAME/VERSION,
/// modules/all/NAME/VERSION.lua and the links to it from the other
/// modules/ directories. Installed software is never searched.
fn findInstalls(c: Ctx, path: []const u8, name: []const u8, ver: []const u8, target: ?[]const u8, found: *Found, depth: usize) void {
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    findInstallsOn(c, path, name, ver, target, found, depth, &dent_buf);
}

fn findInstallsOn(c: Ctx, path: []const u8, name: []const u8, ver: []const u8, target: ?[]const u8, found: *Found, depth: usize, dent_buf: []align(8) u8) void {
    if (depth > 12) return;
    const fd = fsx.openDir(fsx.cwd, path, false) catch return;
    defer sys.close(fd);
    if (isDirAt(fd, "software") and isDirAt(fd, "modules")) {
        if (!matchesTarget(path, target)) return;
        const dir = std.fs.path.join(c.a, &.{ path, "software", name, ver }) catch oom();
        if (fsx.statAt(fsx.cwd, dir, false)) |st| {
            if (st.isDir() and literalPath(c, dir)) found.installs.append(c.a, dir) catch oom();
        } else |_| {}
        const file = std.fs.path.join(c.a, &.{ path, "modules", "all", name, str(c.a, "{s}.lua", .{ver}) }) catch oom();
        if (fsx.statAt(fsx.cwd, file, false)) |st| {
            if (st.isReg() and literalPath(c, file)) found.modules.append(c.a, file) catch oom();
        } else |_| {}
        findClassLinks(c, path, name, ver, file, found, dent_buf);
        return;
    }
    var kids: std.ArrayList([]const u8) = .empty;
    defer kids.deinit(c.a);
    {
        var it = fsx.DirIter.initBorrowed(fd, dent_buf);
        while (it.next() catch null) |e| {
            const st = fsx.statAt(fd, e.name, false) catch continue;
            if (!st.isDir()) continue;
            kids.append(c.a, std.fs.path.join(c.a, &.{ path, e.name }) catch oom()) catch oom();
        }
    }
    for (kids.items) |child| findInstallsOn(c, child, name, ver, target, found, depth + 1, dent_buf);
}

/// EasyBuild links modules/<class>/NAME/VERSION.lua to `file`, the module
/// file in modules/all, by its absolute path. A link whose target names
/// `file`, or that leads to it, goes with it, and so does one an earlier
/// uninstall left dangling; a link to anything else stays.
fn findClassLinks(c: Ctx, root: []const u8, name: []const u8, ver: []const u8, file: []const u8, found: *Found, dent_buf: []align(8) u8) void {
    const modules = std.fs.path.join(c.a, &.{ root, "modules" }) catch oom();
    const fd = fsx.openDir(fsx.cwd, modules, false) catch return;
    defer sys.close(fd);
    var it = fsx.DirIter.initBorrowed(fd, dent_buf);
    while (it.next() catch null) |e| {
        if (std.mem.eql(u8, e.name, "all") or !isDirAt(fd, e.name)) continue;
        const parent = std.fs.path.join(c.a, &.{ modules, e.name, name }) catch oom();
        const link = std.fs.path.join(c.a, &.{ parent, str(c.a, "{s}.lua", .{ver}) }) catch oom();
        const st = fsx.statAt(fsx.cwd, link, false) catch continue;
        if (!st.isLink() or !literalPath(c, parent)) continue;
        var zb: [sys.path_max:0]u8 = undefined;
        var buf: [sys.path_max]u8 = undefined;
        const n: isize = @bitCast(linux.readlinkat(linux.AT.FDCWD, (sys.z(&zb, link) catch continue).ptr, &buf, buf.len));
        if (n <= 0 or n >= buf.len) continue;
        const named = std.fs.path.resolveAllocPosix(c.a, &.{ parent, buf[0..@intCast(n)] }) catch oom();
        var real: [sys.path_max]u8 = undefined;
        const leads = fsx.realpath(fsx.cwd, link, &real) catch "";
        if (std.mem.eql(u8, named, file) or std.mem.eql(u8, leads, file)) found.modules.append(c.a, link) catch oom();
    }
}

/// Below `path`, in each target root's modules/all, the module files that
/// load one of `wanted` (NAME/VERSION), other than those in `skip`. A file
/// reached through a symbolic link is not read.
fn findDependents(c: Ctx, path: []const u8, wanted: []const []const u8, skip: []const []const u8, target: ?[]const u8, out: *std.ArrayList([]const u8), depth: usize) void {
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    findDependentsOn(c, path, wanted, skip, target, out, depth, &dent_buf);
}

fn findDependentsOn(c: Ctx, path: []const u8, wanted: []const []const u8, skip: []const []const u8, target: ?[]const u8, out: *std.ArrayList([]const u8), depth: usize, dent_buf: []align(8) u8) void {
    if (depth > 12) return;
    const fd = fsx.openDir(fsx.cwd, path, false) catch return;
    defer sys.close(fd);
    if (isDirAt(fd, "software") and isDirAt(fd, "modules")) {
        if (!matchesTarget(path, target)) return;
        const all = std.fs.path.join(c.a, &.{ path, "modules", "all" }) catch oom();
        const afd = fsx.openDir(fsx.cwd, all, false) catch return;
        defer sys.close(afd);
        var mod_names: std.ArrayList([]const u8) = .empty;
        defer mod_names.deinit(c.a);
        {
            var names = fsx.DirIter.initBorrowed(afd, dent_buf);
            while (names.next() catch null) |n| {
                mod_names.append(c.a, c.a.dupe(u8, n.name) catch oom()) catch oom();
            }
        }
        for (mod_names.items) |name| {
            const nfd = fsx.openDir(afd, name, false) catch continue;
            defer sys.close(nfd);
            var files = fsx.DirIter.initBorrowed(nfd, dent_buf);
            while (files.next() catch null) |f| {
                if (!std.mem.endsWith(u8, f.name, ".lua")) continue;
                const file = std.fs.path.join(c.a, &.{ all, name, f.name }) catch oom();
                if (listed(skip, file)) continue;
                const opened = fsx.openRegular(nfd, f.name, false) catch continue;
                defer sys.close(opened.fd);
                const text = fsx.readAll(c.a, opened.fd, 1 << 20) catch continue;
                if (loadsAny(text, wanted)) out.append(c.a, file) catch oom();
            }
        }
        return;
    }
    var kids: std.ArrayList([]const u8) = .empty;
    defer kids.deinit(c.a);
    {
        var it = fsx.DirIter.initBorrowed(fd, dent_buf);
        while (it.next() catch null) |e| {
            const st = fsx.statAt(fd, e.name, false) catch continue;
            if (!st.isDir()) continue;
            kids.append(c.a, std.fs.path.join(c.a, &.{ path, e.name }) catch oom()) catch oom();
        }
    }
    for (kids.items) |child| findDependentsOn(c, child, wanted, skip, target, out, depth + 1, dent_buf);
}

fn listed(xs: []const []const u8, x: []const u8) bool {
    for (xs) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

/// Whether a Lua module file loads one of `wanted`. EasyBuild writes a
/// dependency as depends_on("NAME/VERSION") or, guarded by isloaded,
/// load("NAME/VERSION"), one call to a line.
fn loadsAny(text: []const u8, wanted: []const []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        for ([_][]const u8{ "depends_on(", "load(" }) |call| {
            if (!std.mem.startsWith(u8, line, call)) continue;
            const after = line[call.len..];
            if (after.len < 2 or (after[0] != '"' and after[0] != '\'')) continue;
            const quote = after[0];
            const rest = after[1..];
            const end = std.mem.indexOfScalar(u8, rest, quote) orelse continue;
            if (listed(wanted, rest[0..end])) return true;
        }
    }
    return false;
}

test "loadsAny reads the dependency lines EasyBuild writes" {
    const lua =
        \\help([==[ load("GSL/2.8-GCC-15.2.0") in the help text ]==])
        \\depends_on("FFTW/3.3.10-GCC-15.2.0")
        \\if not ( isloaded("pigz/2.8-GCCcore-15.2.0") ) then
        \\    load("pigz/2.8-GCCcore-15.2.0")
        \\end
    ;
    try std.testing.expect(loadsAny(lua, &.{"FFTW/3.3.10-GCC-15.2.0"}));
    try std.testing.expect(loadsAny(lua, &.{"pigz/2.8-GCCcore-15.2.0"}));
    try std.testing.expect(!loadsAny(lua, &.{"GSL/2.8-GCC-15.2.0"}));
    try std.testing.expect(!loadsAny(lua, &.{"FFTW/3.3.10"}));
}

/// EasyBuild installs are read-only; the owner may make them writable again.
/// Only the directories, which rtrash needs writable to move a directory
/// and to empty the trash; the files keep their read-only modes, in the
/// trash too.
fn makeWritable(c: Ctx, path: []const u8, depth: usize) void {
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    makeWritableOn(c, path, depth, &dent_buf);
}

fn makeWritableOn(c: Ctx, path: []const u8, depth: usize, dent_buf: []align(8) u8) void {
    if (depth > 64) return;
    const st = fsx.statAt(fsx.cwd, path, false) catch return;
    if (!st.isDir() or st.uid != linux.getuid()) return;
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, path) catch return;
    _ = linux.fchmodat(linux.AT.FDCWD, zp.ptr, @intCast((st.mode & 0o7777) | 0o200));
    const fd = fsx.openDir(fsx.cwd, path, false) catch return;
    defer sys.close(fd);
    var kids: std.ArrayList([]const u8) = .empty;
    defer kids.deinit(c.a);
    {
        var it = fsx.DirIter.initBorrowed(fd, dent_buf);
        while (it.next() catch null) |e| kids.append(c.a, std.fs.path.join(c.a, &.{ path, e.name }) catch oom()) catch oom();
    }
    for (kids.items) |child| makeWritableOn(c, child, depth + 1, dent_buf);
}

/// Takes write permission from everyone, as EasyBuild does to an
/// installation (EESSI-extend sets EASYBUILD_READ_ONLY_INSTALLDIR); a
/// symbolic link is not followed.
/// Why clean or uninstall removed nothing without --delete: clean.trash
/// is none, or it is auto and rtrash is not on PATH.
fn notTrashed(s: config.Settings) void {
    if (s.trash.value == .none) {
        warn("clean.trash is none [{s}]; nothing removed. Pass --delete to delete for good, or set clean.trash to auto or rtrash.", .{s.trash.from});
    } else warn("rtrash is not installed; nothing removed. Install rtrash, or pass --delete to delete for good.", .{});
}

fn makeReadOnly(c: Ctx, path: []const u8, depth: usize) void {
    var dent_buf: [dent_buf_len]u8 align(8) = undefined;
    makeReadOnlyOn(c, path, depth, &dent_buf);
}

fn makeReadOnlyOn(c: Ctx, path: []const u8, depth: usize, dent_buf: []align(8) u8) void {
    if (depth > 64) return;
    const st = fsx.statAt(fsx.cwd, path, false) catch return;
    if (st.isLink() or st.uid != linux.getuid()) return;
    if (st.isDir()) {
        const fd = fsx.openDir(fsx.cwd, path, false) catch return;
        defer sys.close(fd);
        var kids: std.ArrayList([]const u8) = .empty;
        defer kids.deinit(c.a);
        {
            var it = fsx.DirIter.initBorrowed(fd, dent_buf);
            while (it.next() catch null) |e| kids.append(c.a, std.fs.path.join(c.a, &.{ path, e.name }) catch oom()) catch oom();
        }
        for (kids.items) |child| makeReadOnlyOn(c, child, depth + 1, dent_buf);
    }
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = sys.z(&zb, path) catch return;
    _ = linux.fchmodat(linux.AT.FDCWD, zp.ptr, @intCast(st.mode & 0o7555));
}

/// What `uninstall` would remove, or null after it has said why it removes
/// nothing, which is exit status 2.
fn uninstallPlan(c: Ctx, p: Place, versions: []const u8, modules: []const []const u8, o: UninstallOpts) ?Found {
    const a = c.a;
    if (o.target) |raw_target| {
        const trimmed = std.mem.trimEnd(u8, raw_target, "/");
        if (std.mem.indexOfScalar(u8, trimmed, '/') == null) {
            var trees: std.ArrayList([]const u8) = .empty;
            findTrees(c, versions, &trees, 0, false);
            std.mem.sort([]const u8, trees.items, {}, lessThanStr);
            var matched: std.ArrayList([]const u8) = .empty;
            for (trees.items) |tree| {
                if (matchesTarget(tree, trimmed)) matched.append(a, tree) catch oom();
            }
            if (matched.items.len > 1) {
                die("--target '{s}' matches more than one CPU tree: {s}; pass the full target", .{
                    raw_target,
                    std.mem.join(a, ", ", matched.items) catch oom(),
                });
            }
        }
    }
    var found: Found = .{};
    for (modules, 0..) |m, idx| {
        if (listed(modules[0..idx], m)) continue;
        var parts = std.mem.splitScalar(u8, m, '/');
        const name = parts.next().?;
        const ver = parts.next() orelse die("uninstall needs NAME/VERSION; '{s}' has no version", .{m});
        if (parts.next() != null) die("uninstall needs NAME/VERSION; '{s}' has more parts", .{m});
        const before = found.installs.items.len + found.modules.items.len;
        findInstalls(c, versions, name, ver, o.target, &found, 0);
        if (found.installs.items.len + found.modules.items.len == before) {
            if (o.target) |t| die("{s} is not installed for target {s} in {s}", .{ m, t, p.prefix });
            die("{s} is not installed in {s}", .{ m, p.prefix });
        }
    }
    // A module another installed module loads stays, unless that one goes
    // in the same command; Lmod would otherwise fail to load the dependent.
    var dependents: std.ArrayList([]const u8) = .empty;
    findDependents(c, versions, modules, found.modules.items, o.target, &dependents, 0);
    if (dependents.items.len > 0) {
        warn("these installed modules load what you named; uninstall them in the same command, or keep it:", .{});
        for (dependents.items) |f| warn("  {s}", .{f});
        return null;
    }
    // Consumers bind to a provider's path: removing it breaks them.
    if (consumersBlock(c, p, found, o)) return null;
    // The usage log is eb-keep-logs' to read. Exit 2 from
    // `used --require-none` means the prefix is named there, or the log
    // could not be read; either way nothing is removed. Without the
    // option this is not consulted.
    if (o.usage_log) |log| if (usageRefuses(c, p.prefix, log)) return null;
    return found;
}

/// Whether `now` names exactly what `self` names. A module file or link added
/// since is not listed, so removing the installation would leave it dangling.
fn foundUnchanged(self: Found, now: Found) bool {
    for ([_][2][]const []const u8{
        .{ self.installs.items, now.installs.items },
        .{ self.modules.items, now.modules.items },
    }) |pair| {
        for (pair[0]) |x| if (!listed(pair[1], x)) return false;
        for (pair[1]) |y| if (!listed(pair[0], y)) return false;
    }
    return true;
}

fn cmdUninstall(c: Ctx, s: config.Settings, modules: []const []const u8, o: UninstallOpts) u8 {
    const a = c.a;
    if (modules.len == 0) die("uninstall needs NAME/VERSION, as module avail shows it", .{});
    const p = place(c, s);
    const versions = std.fs.path.join(a, &.{ p.prefix, "versions" }) catch oom();
    if (fsx.statAt(fsx.cwd, versions, false)) |st| {
        if (st.isLink() or !literalPath(c, versions)) die("{s} is reached through a symbolic link; uninstall leaves it alone.", .{versions});
    } else |_| die("nothing is installed in {s}", .{p.prefix});
    const found = uninstallPlan(c, p, versions, modules, o) orelse return 2;
    for (found.installs.items) |d| {
        if (!storage.under(d, versions)) die("{s} is outside {s}", .{ d, versions });
        say("  {s}/", .{d});
    }
    for (found.modules.items) |f| say("  {s}", .{f});
    if (stdout.failed) return unlisted("removed");
    if (o.dry_run) {
        say("eb-local: dry run, nothing removed", .{});
        return 0;
    }
    var trash = s.trash.value;
    const rtrash = proc.which(a, "rtrash", c.env.get("PATH") orelse "") catch null;
    switch (trash) {
        .auto => trash = if (rtrash != null) .rtrash else .none,
        .rtrash => if (rtrash == null) die("clean.trash is rtrash, but rtrash is not on PATH.", .{}),
        .none => {},
    }
    if (trash != .rtrash and !o.delete) {
        notTrashed(s);
        return 1;
    }
    // The list is out. Only now does uninstall take the prefix lock, which
    // makes `.eb-local/.lock`, and check under it that what it listed is
    // still installed and still safe to remove.
    var prefix_lock: ?sys.fd_t = acquirePrefixLock(c, p.prefix);
    defer {
        if (prefix_lock) |fd| storage.clearLockHolder(fd);
        storage.releaseLockAfterError(&prefix_lock);
    }
    const again = uninstallPlan(c, p, versions, modules, o) orelse return 2;
    if (!foundUnchanged(found, again)) {
        warn("what uninstall listed changed while it waited for the prefix lock; nothing was removed. Run it again.", .{});
        return 1;
    }
    for (found.installs.items) |d| makeWritable(c, d, 0);
    if (trash == .rtrash) {
        // rtrash put follows rm(1): a directory needs -r. The installations
        // go first, so a refusal leaves every module file in place.
        for ([_][]const []const u8{ found.installs.items, found.modules.items }) |list| {
            if (list.len == 0) continue;
            var argv: std.ArrayList([]const u8) = .empty;
            argv.appendSlice(a, &.{ rtrash.?, "put", "-r", "--" }) catch oom();
            argv.appendSlice(a, list) catch oom();
            const run = runAttached(a, argv.items, c.envp);
            switch (run) {
                .exit => |rc| if (rc != 0) die("rtrash put exited {d}; nothing after it was moved", .{rc}),
                .signal => {
                    storage.releaseLockAfterError(&prefix_lock);
                    return stop(run);
                },
                .unreaped => return 1,
            }
        }
    } else {
        for (found.installs.items) |d| fsx.deleteTree(a, fsx.cwd, d) catch |e| die("cannot remove {s} ({s})", .{ d, storage.describeError(e) });
        for (found.modules.items) |f| sys.unlinkat(fsx.cwd, f, 0) catch |e| die("cannot remove {s} ({s})", .{ f, storage.describeError(e) });
    }
    // The NAME directories they leave empty.
    for ([_][]const []const u8{ found.installs.items, found.modules.items }) |list| for (list) |x| {
        const parent = std.fs.path.dirname(x) orelse continue;
        sys.unlinkat(fsx.cwd, parent, linux.AT.REMOVEDIR) catch {};
    };
    // Nothing is left to change, so this report cannot stop a later step.
    if (trash == .rtrash) {
        say("eb-local: moved {d} installation(s) and {d} module file(s) to the trash (eb-local restore brings them back)", .{ found.installs.items.len, found.modules.items.len });
    } else {
        say("eb-local: deleted {d} installation(s) and {d} module file(s)", .{ found.installs.items.len, found.modules.items.len });
    }
    if (prefix_lock) |fd| storage.clearLockHolder(fd);
    return endLock(0, &prefix_lock, prefixLockPath(c, p.prefix));
}

/// Relay lines `eb-keep-logs` wrote, without interpreting them.
fn relayChild(text: []const u8) void {
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, text, "\n"), '\n');
    while (lines.next()) |line| if (line.len > 0) cli.err("  {s}\n", .{line});
}

/// True when uninstall must stop: `eb-keep-logs used --prefix PREFIX
/// --require-none FILE` is missing, cannot be run, or exits non-zero.
/// Exit 2 is the refusal that command documents.
fn usageRefuses(c: Ctx, prefix: []const u8, log: []const u8) bool {
    const bin = (proc.which(c.a, "eb-keep-logs", c.env.get("PATH") orelse "") catch oom()) orelse {
        warn("eb-keep-logs is not on PATH, so the usage log cannot be read; nothing was removed.", .{});
        return true;
    };
    const r = proc.run(c.a, bin, &.{ bin, "used", "--prefix", prefix, "--require-none", log }, c.envp, .{
        .stdout_limit = 1 << 20,
        .stderr_limit = 64 << 10,
        .timeout_ms = 120_000,
    }) catch |e| {
        warn("cannot run eb-keep-logs ({s}); nothing was removed.", .{@errorName(e)});
        return true;
    };
    defer r.deinit(c.a);
    if (r.term.code() == 0) return false;
    if (r.term.code() == 2) {
        warn("eb-keep-logs used --prefix {s} --require-none exited 2; nothing was removed.", .{prefix});
    } else {
        warn("eb-keep-logs used exited {d}; nothing was removed.", .{r.term.code()});
    }
    relayChild(r.stderr);
    relayChild(r.stdout);
    return true;
}

// ---- restore --------------------------------------------------------------

/// An entry of `rtrash list --json`.
const Trashed = struct { original: []const u8, trash_dir: []const u8 };

fn trashList(c: Ctx, rtrash: []const u8) []Trashed {
    const r = proc.run(c.a, rtrash, &.{ rtrash, "list", "--json" }, c.envp, .{ .stdout_limit = 64 << 20, .stderr_limit = 4096, .timeout_ms = 120_000 }) catch |e|
        die("cannot run rtrash list ({s})", .{@errorName(e)});
    if (r.term.code() != 0) die("rtrash list --json exited {d}: {s}", .{ r.term.code(), std.mem.trim(u8, r.stderr, " \n") });
    return std.json.parseFromSliceLeaky([]Trashed, c.a, r.stdout, .{ .ignore_unknown_fields = true }) catch
        die("cannot read what rtrash list --json printed", .{});
}

/// A directory holding both software/ and modules/, as findInstalls takes
/// a target root, named without a symbolic link.
fn targetRoot(c: Ctx, path: []const u8) bool {
    if (!literalPath(c, path)) return false;
    const fd = fsx.openDir(fsx.cwd, path, false) catch return false;
    defer sys.close(fd);
    return isDirAt(fd, "software") and isDirAt(fd, "modules");
}

/// What `restore` would bring back, in the order it comes back: installations,
/// module files in `modules/all`, and EasyBuild's links to them.
const Restoring = [3]std.ArrayList(Trashed);

fn restorePlan(c: Ctx, p: Place, versions: []const u8, rtrash: []const u8, modules: []const []const u8) Restoring {
    const a = c.a;
    const entries = trashList(c, rtrash);
    var found = [_]std.ArrayList(Trashed){ .empty, .empty, .empty };
    for (modules, 0..) |m, idx| {
        if (listed(modules[0..idx], m)) continue;
        var parts = std.mem.splitScalar(u8, m, '/');
        const name = parts.next().?;
        const ver = parts.next() orelse die("restore needs NAME/VERSION; '{s}' has no version", .{m});
        if (parts.next() != null) die("restore needs NAME/VERSION; '{s}' has more parts", .{m});
        const install_tail = str(a, "/software/{s}/{s}", .{ name, ver });
        const module_tail = str(a, "/{s}/{s}.lua", .{ name, ver });
        const before = found[0].items.len + found[1].items.len + found[2].items.len;
        for (entries) |e| {
            var root: []const u8 = undefined;
            var kind: usize = 0;
            if (std.mem.endsWith(u8, e.original, install_tail)) {
                root = e.original[0 .. e.original.len - install_tail.len];
            } else if (std.mem.endsWith(u8, e.original, module_tail)) {
                const class = e.original[0 .. e.original.len - module_tail.len];
                const dir = std.fs.path.dirname(class) orelse continue;
                if (!std.mem.eql(u8, std.fs.path.basename(dir), "modules")) continue;
                root = std.fs.path.dirname(dir) orelse continue;
                kind = if (std.mem.eql(u8, std.fs.path.basename(class), "all")) 1 else 2;
            } else continue;
            if (storage.under(root, versions) and targetRoot(c, root)) found[kind].append(a, e) catch oom();
        }
        if (found[0].items.len + found[1].items.len + found[2].items.len == before) die("{s} is not in the trash for {s}", .{ m, p.prefix });
    }
    for (found) |list| for (list.items, 0..) |e, i| {
        for (list.items[i + 1 ..]) |o| if (std.mem.eql(u8, e.original, o.original))
            die("{s} is in the trash more than once; restore the one you want with: rtrash restore {s}", .{ e.original, q(a, e.original) });
        if (fsx.statAt(fsx.cwd, e.original, false)) |_| {
            die("{s} exists; restore replaces nothing, so nothing was restored", .{e.original});
        } else |_| {}
    };
    return found;
}

/// Whether everything `self` names is still in `now`.
fn restoringHolds(self: Restoring, now: Restoring) bool {
    for (self, 0..) |list, kind| for (list.items) |e| {
        const there = for (now[kind].items) |f| {
            if (std.mem.eql(u8, e.original, f.original) and std.mem.eql(u8, e.trash_dir, f.trash_dir)) break true;
        } else false;
        if (!there) return false;
    };
    return true;
}

/// Brings back from the trash what uninstall moved there, for every CPU
/// target, and makes each installation read-only again: rtrash restore
/// alone brings one back with the writable directories rtrash needs.
fn cmdRestore(c: Ctx, s: config.Settings, modules: []const []const u8, dry_run: bool) u8 {
    const a = c.a;
    if (modules.len == 0) die("restore needs NAME/VERSION, as uninstall took it", .{});
    const p = place(c, s);
    const versions = std.fs.path.join(a, &.{ p.prefix, "versions" }) catch oom();
    if (fsx.statAt(fsx.cwd, versions, false)) |st| {
        if (st.isLink() or !literalPath(c, versions)) die("{s} is reached through a symbolic link; restore leaves it alone.", .{versions});
    } else |_| die("nothing was installed in {s}", .{p.prefix});
    const rtrash = (proc.which(a, "rtrash", c.env.get("PATH") orelse "") catch null) orelse
        die("restore brings back what uninstall moved to the trash with rtrash, and rtrash is not on PATH.", .{});
    const found = restorePlan(c, p, versions, rtrash, modules);
    for (found, 0..) |list, kind| for (list.items) |e| say("  {s}{s}", .{ e.original, if (kind == 0) "/" else "" });
    if (stdout.failed) return unlisted("restored");
    if (dry_run) {
        say("eb-local: dry run, nothing restored", .{});
        return 0;
    }
    // The list is out. Only now does restore take the prefix lock, which makes
    // `.eb-local/.lock`, and check under it that the trash still holds what it
    // listed and that nothing is in the way.
    var prefix_lock: ?sys.fd_t = acquirePrefixLock(c, p.prefix);
    defer {
        if (prefix_lock) |fd| storage.clearLockHolder(fd);
        storage.releaseLockAfterError(&prefix_lock);
    }
    if (!restoringHolds(found, restorePlan(c, p, versions, rtrash, modules))) {
        warn("what restore listed changed while it waited for the prefix lock; nothing was restored. Run it again.", .{});
        return 1;
    }
    // rtrash restore takes no --; every path is absolute.
    for (found, 0..) |list, kind| for (list.items) |e| {
        const run = runAttached(a, &.{ rtrash, "restore", str(a, "--trash-dir={s}", .{e.trash_dir}), e.original }, c.envp);
        switch (run) {
            .exit => |rc| if (rc != 0) die("rtrash restore exited {d}; nothing after {s} was restored", .{ rc, e.original }),
            .signal => {
                storage.releaseLockAfterError(&prefix_lock);
                return stop(run);
            },
            .unreaped => return 1,
        }
        if (kind == 0 and literalPath(c, e.original)) makeReadOnly(c, e.original, 0);
    };
    say("eb-local: restored {d} installation(s), read-only again, and {d} module file(s)", .{ found[0].items.len, found[1].items.len + found[2].items.len });
    if (prefix_lock) |fd| storage.clearLockHolder(fd);
    return endLock(0, &prefix_lock, prefixLockPath(c, p.prefix));
}

// ---- entry ----------------------------------------------------------------

const Command = enum { build, eb, env, dev, leave, clean, config, profiles, uninstall, restore, site, @"rpath-wrappers", check, @"audit-isa", list, doctor, @"lmod-cache", modulerc, overlay, submit, closure, providers, consumers, adopt, takeover, giveback, rebind, @"forward-map", @"forward-exec" };

/// The command a word names, other than the default build.
fn subcommand(word: []const u8) ?Command {
    const cmd = std.meta.stringToEnum(Command, word) orelse return null;
    return if (cmd == .build) null else cmd;
}

/// Run the command the arguments name, and return its exit status. With
/// `EB_LOCAL_EESSI_EXTEND` set, not empty and not `0`, every argument is
/// eb's, as for `eb-local eb --`.
pub fn main(init: std.process.Init) u8 {
    return stdout.finish(runMain(init));
}

fn runMain(init: std.process.Init) u8 {
    const a = init.arena.allocator();
    var argv_all = init.minimal.args.toSlice(a) catch die("cannot read the arguments", .{});
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = a.dupe(u8, fsx.realpath(fsx.cwd, ".", &cwd_buf) catch "/") catch oom();
    const c: Ctx = .{
        .a = a,
        .io = init.io,
        .env = init.environ_map,
        .envp = init.minimal.environ.block.slice.ptr,
        .cwd = cwd,
        .argv0 = if (argv_all.len > 0) argv_all[0] else "",
    };
    if (comptime build_options.test_ops) {
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_STDOUT_WRITES"))) |v| test_stdout_writes = std.fmt.parseInt(usize, v, 10) catch null;
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_SELF_OWNER"))) |v| test_self_owner = std.fmt.parseInt(linux.uid_t, v, 10) catch null;
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_FLOCK_ERRNO"))) |v| {
            if (std.mem.eql(u8, v, "ENOLCK")) {
                storage.test_flock_errno = .NOLCK;
            } else if (std.mem.eql(u8, v, "ENOTSUP") or std.mem.eql(u8, v, "EOPNOTSUPP")) {
                storage.test_flock_errno = .OPNOTSUPP;
            } else if (std.mem.eql(u8, v, "ENOSYS")) {
                storage.test_flock_errno = .NOSYS;
            }
        }
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_RELEASE_ERRNO"))) |v| {
            if (std.mem.startsWith(u8, v, "E")) storage.test_release_errno = std.meta.stringToEnum(linux.E, v[1..]);
        }
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_CLOSE_ERRNO"))) |v| storage.test_close_errno = storage.testErrno(v);
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_CLOSE_AFTER"))) |v| storage.test_close_after = std.fmt.parseInt(u32, v, 10) catch 0;
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_CLOSE_COUNT"))) |v| storage.test_close_count = std.fmt.parseInt(u32, v, 10) catch null;
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_FSYNC_ERRNO"))) |v| storage.test_fsync_errno = storage.testErrno(v);
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_FSYNC_AFTER"))) |v| storage.test_fsync_after = std.fmt.parseInt(u32, v, 10) catch 0;
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_FSYNC_COUNT"))) |v| storage.test_fsync_count = std.fmt.parseInt(u32, v, 10) catch null;
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_RECORD_OPEN_ERRNO"))) |v| test_record_open_errno = storage.testErrno(v);
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_PREFIX_ERRNO"))) |v| storage.test_prefix_errno = storage.testErrno(v);
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_LOGS_ERRNO"))) |v| storage.test_logs_errno = storage.testErrno(v);
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_REDACT_ERRNO"))) |v| storage.test_redact_errno = storage.testErrno(v);
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_WORKSPACE_ERRNO"))) |v| storage.test_workspace_errno = storage.testErrno(v);
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_WRITE_ERRNO"))) |v| storage.test_write_errno = storage.testErrno(v);
        if (nonEmpty(c.env.get("EB_LOCAL_TEST_GROUP_GRACE_MS"))) |v| test_group_grace_ms = std.fmt.parseInt(i64, v, 10) catch 0;
    }
    if (comptime build_options.test_ops) {
        if (argv_all.len > 1 and std.mem.eql(u8, std.fs.path.basename(argv_all[0]), "lmod")) {
            const rest = a.alloc([]const u8, argv_all.len - 1) catch die("out of memory", .{});
            for (argv_all[1..], 0..) |arg, n| rest[n] = arg;
            return launcher.lmodDouble(a, c.env, rest);
        }
    }
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__build-launch")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch die("out of memory", .{});
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return launcher.buildLaunch(a, c.env, rest);
    }
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__extend-launch")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch die("out of memory", .{});
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return launcher.extendLaunch(a, c.env, rest);
    }
    // PID 1 inside a KVM guest (`init=<rundir>/init` symlinked to eb-local) or
    // explicit `__vm-init` / `__vm-tcg-ns` / `__vm-guest` internal VM helpers.
    if (linux.getpid() == 1 or (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__vm-init"))) {
        return vm.runGuestInit(a);
    }
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__vm-tcg-ns")) {
        return vm.runTcgNs(a, c.env);
    }
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__site")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch die("out of memory", .{});
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return site_shim.main(a, c.env, rest);
    }
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__vm-guest")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch die("out of memory", .{});
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return vm.runGuest(a, c.env, rest);
    }
    if (argv_all.len > 0 and std.mem.eql(u8, std.fs.path.basename(argv_all[0]), "eb-local-readiness")) {
        const rest = a.alloc([]const u8, argv_all.len - 1) catch oom();
        for (argv_all[1..], 0..) |arg, idx| rest[idx] = arg;
        return readiness.run(a, c.env, "eb-local-readiness", rest);
    }
    if (argv_all.len > 0) {
        const invoked = std.fs.path.basename(argv_all[0]);
        if (rpath.isWrapperName(invoked)) {
            const raw_args = a.alloc([]const u8, argv_all.len - 1) catch oom();
            for (argv_all[1..], 0..) |arg, idx| raw_args[idx] = arg;
            return rpath.execWrap(a, c.env, invoked, raw_args);
        }
    }
    if (argv_all.len >= 2 and std.mem.eql(u8, argv_all[1], "__rpath-wrap")) {
        if (argv_all.len < 3) return 2;
        const tool_name = argv_all[2];
        const rest = if (argv_all.len >= 4 and std.mem.eql(u8, argv_all[3], "--")) argv_all[4..] else argv_all[3..];
        const raw_args = a.alloc([]const u8, rest.len) catch oom();
        for (rest, 0..) |arg, idx| raw_args[idx] = arg;
        return rpath.execWrap(a, c.env, tool_name, raw_args);
    }
    // A single program name, then eb's own arguments: an eb-stack target.
    if (extend.engaged(c.env)) {
        const raw = argv_all[1..];
        const forwarded = a.alloc([]const u8, raw.len) catch oom();
        for (raw, 0..) |arg, n| forwarded[n] = arg;
        return cmdExtend(c, loadSettings(c, .{}), forwarded);
    }

    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], cvmfsexec.flag)) {
        const rest = a.alloc([]const u8, argv_all.len - 1) catch oom();
        for (argv_all[1..], 0..) |arg, n| rest[n] = arg;
        if (enterCvmfsexec(c, rest)) |status| return status;
        const kept = a.alloc([:0]const u8, argv_all.len - 1) catch oom();
        kept[0] = argv_all[0];
        @memcpy(kept[1..], argv_all[2..]);
        argv_all = kept;
    }
    // The internal helper `__vm-run` is not a documented command: it has no
    // place in the help, and its options are its own.
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__vm-run")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch oom();
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return vm.run(a, c.env, cwd, rest);
    }
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__mask-ns")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch oom();
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return cpumask.runMaskNs(a, c.env, c.envp, rest);
    }
    // The internal helper `__plan-check` is what the Zig launcher calls with
    // the plan `eb -D` printed; it is not a documented command either.
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__plan-check")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch oom();
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return plan_check.run(a, c.env, rest);
    }
    // `readiness` takes options of its own, and none of the configuration.
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "readiness")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch oom();
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return readiness.run(a, c.env, "eb-local readiness", rest);
    }
    // `mirror` takes options of its own, and none of the configuration.
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "mirror")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch oom();
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return mirror.run(a, c.env, c.envp, cwd, rest);
    }
    // The static shims call back into this program. They are not commands.
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__dev-lang")) {
        const rest = a.alloc([]const u8, argv_all.len - 2) catch oom();
        for (argv_all[2..], 0..) |arg, n| rest[n] = arg;
        return envapply.devLangHelper(a, c.env, rest);
    }
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__static-shims")) {
        staticlink.install(a, c.env) catch |e| switch (e) {
            error.Symlink => die("refusing to write a static shim: found a symlink", .{}),
            error.Directory => die("refusing to write a static shim: found a directory", .{}),
            error.RegularFile => die("refusing to write the static shims: found a regular file", .{}),
            error.UidMismatch => die("refusing to write the static shims: found a directory owned by another user", .{}),
            error.Unsafe => die("refusing to write the static shims", .{}),
            error.NoCacheDir => die("dev --static needs an absolute HOME or XDG_CACHE_HOME", .{}),
            else => die("cannot write the static shims ({s})", .{storage.describeError(e)}),
        };
        return 0;
    }
    if (argv_all.len > 1 and std.mem.eql(u8, argv_all[1], "__static-link")) {
        if (argv_all.len < 3) die("a static shim needs the tool it stands in for", .{});
        const rest = a.alloc([]const u8, argv_all.len - 3) catch oom();
        for (argv_all[3..], 0..) |arg, n| rest[n] = arg;
        staticlink.execTool(a, c.env, c.envp, argv_all[2], rest);
    }

    var args: []const [:0]const u8 = argv_all[1..];
    var command: Command = .build;
    // The helpers a build calls on this program itself; they are not part of its interface.
    var hidden: enum { none, mask_run, mask_preflight } = .none;
    if (args.len > 0) {
        const first: []const u8 = args[0];
        if (std.mem.eql(u8, first, "__mask-run") or std.mem.eql(u8, first, "__mask-preflight")) {
            hidden = if (first[7] == 'r') .mask_run else .mask_preflight;
            args = args[1..];
        }
    }
    if (args.len > 0 and hidden == .none) {
        const first: []const u8 = args[0];
        if (std.mem.eql(u8, first, "help") or std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help")) {
            return if (emit(help_text)) 0 else 1;
        }
        if (std.mem.eql(u8, first, "--version")) {
            return if (emit(comptime cli.versionLine(tool, version, build_options.commit))) 0 else 1;
        }
        if (std.meta.stringToEnum(Command, first)) |cmd| {
            // A build has no word of its own: the easyconfig is the command.
            // The word would reach EasyBuild as an easyconfig name.
            if (cmd == .build) die("build is not a command: give the easyconfig, as in eb-local RECIPE.eb", .{});
            command = cmd;
            args = args[1..];
        } else if (std.mem.eql(u8, first, "--env")) {
            command = .env;
            args = args[1..];
        }
    }

    var g: Global = .{};
    var rest: std.ArrayList([]const u8) = .empty;
    var clean: CleanOpts = .{};
    var uninstall: UninstallOpts = .{};
    var submit: SubmitOpts = .{};
    var check = false;
    var check_quiet = false;
    var check_recursive = false;
    var check_static = false;
    var check_strict = false;
    var check_dev = false;
    var check_prefix: ?[]const u8 = null;
    var check_modules: std.ArrayList([]const u8) = .empty;
    var audit_target: ?[]const u8 = null;
    var audit_allow: ?[]const u8 = null;
    var audit_also_allow: ?[]const u8 = null;
    var audit_objdump: ?[]const u8 = null;
    var as_env = false;
    var config_get: ?[]const u8 = null;
    var site: SiteOpts = .{};
    var family: []const u8 = "";
    var only_unwrapped = false;
    var cache: lmodcache.Options = .{};
    var module_tree: []const u8 = "";
    var module_defaults: std.ArrayList([]const u8) = .empty;
    var module_aliases: std.ArrayList(modulerc.Alias) = .empty;
    var module_hidden: std.ArrayList([]const u8) = .empty;
    var modulerc_dry_run = false;
    var modulerc_check = false;
    var doctor_strict = false;
    var doctor_cvmfs = false;
    var doctor_parallel: ?u8 = null;
    var doctor_mpi = false;
    var doctor_profiling = false;
    var doctor_cpu_target: ?[]const u8 = null;
    var doctor_workspace: ?[]const u8 = null;
    var list_missing = false;
    var list_size = false;
    var prov: ProvOpts = .{};
    var fwd: ForwardOpts = .{};
    var rebind_only: std.ArrayList([]const u8) = .empty;
    var fwd_extra: std.ArrayList([]const u8) = .empty;
    var fwd_passthrough = false;
    var overlay_action: []const u8 = "";
    var overlay_materialize: recipe_overlay.MaterializeOptions = .{};
    var overlay_eb_stack: []const u8 = "";
    var overlay_forward: std.ArrayList([]const u8) = .empty;
    var overlay_passthrough = false;
    var i: usize = 0;
    const value = struct {
        fn get(xs: []const [:0]const u8, idx: *usize, opt: []const u8) []const u8 {
            if (idx.* + 1 >= xs.len or xs[idx.* + 1].len == 0) die("{s} needs a value", .{opt});
            idx.* += 1;
            return xs[idx.*];
        }
    }.get;
    const joined = struct {
        /// The value of OPT=VALUE when X is that; empty, as after a space, it is refused.
        fn get(x: []const u8, opt: []const u8) ?[]const u8 {
            if (!std.mem.startsWith(u8, x, opt) or x.len == opt.len or x[opt.len] != '=') return null;
            if (x.len == opt.len + 1) die("{s} needs a value", .{opt});
            return x[opt.len + 1 ..];
        }
    }.get;
    while (i < args.len) : (i += 1) {
        const x: []const u8 = args[i];
        if (hidden == .mask_run and std.mem.eql(u8, x, "--")) {
            for (args[i + 1 ..]) |arg| rest.append(a, arg) catch oom();
            break;
        }
        if (command == .eb and std.mem.eql(u8, x, "--")) {
            // eb's own --help, and any option eb-local also knows, is eb's.
            for (args[i..]) |arg| rest.append(a, arg) catch oom();
            break;
        }
        if ((command == .takeover or command == .@"forward-exec") and fwd_passthrough) {
            fwd_extra.append(a, x) catch oom();
            continue;
        }
        if (command == .overlay and overlay_passthrough) {
            overlay_forward.append(a, x) catch oom();
            continue;
        }
        if (command == .closure) {
            if (std.mem.eql(u8, x, "--")) {
                for (args[i..]) |arg| rest.append(a, arg) catch oom();
                break;
            }
            const is_promote = rest.items.len > 0 and std.mem.eql(u8, rest.items[0], "promote");
            if (!is_promote and std.mem.eql(u8, x, "--project")) {
                g.project = value(args, &i, "--project");
                continue;
            } else if (!is_promote and joined(x, "--project") != null) {
                g.project = joined(x, "--project");
                continue;
            } else if (std.mem.eql(u8, x, "--profile")) {
                g.profile = value(args, &i, "--profile");
                continue;
            } else if (joined(x, "--profile")) |v| {
                g.profile = v;
                continue;
            } else if (std.mem.eql(u8, x, "--config")) {
                g.config_file = value(args, &i, "--config");
                continue;
            } else if (joined(x, "--config")) |v| {
                g.config_file = v;
                continue;
            }
            rest.append(a, x) catch oom();
            continue;
        }
        if (std.mem.eql(u8, x, "-h") or std.mem.eql(u8, x, "--help")) {
            return if (emit(help_text)) 0 else 1;
        } else if (std.mem.eql(u8, x, "--project")) {
            g.project = value(args, &i, "--project");
        } else if (joined(x, "--project")) |v| {
            g.project = v;
        } else if (std.mem.eql(u8, x, "--profile")) {
            g.profile = value(args, &i, "--profile");
        } else if (joined(x, "--profile")) |v| {
            g.profile = v;
        } else if (std.mem.eql(u8, x, "--config")) {
            g.config_file = value(args, &i, "--config");
        } else if (joined(x, "--config")) |v| {
            g.config_file = v;
        } else if (std.mem.eql(u8, x, "--workstation")) {
            g.workstation = true;
        } else if (std.mem.eql(u8, x, "--env") and command == .build and rest.items.len == 0) {
            command = .env;
        } else if (std.mem.eql(u8, x, "--explain") and command == .build and rest.items.len == 0) {
            g.explain = true;
        } else if ((std.mem.eql(u8, x, "--variant") or joined(x, "--variant") != null) and command == .build and rest.items.len == 0) {
            const v = if (joined(x, "--variant")) |j| j else value(args, &i, "--variant");
            if (variantBlock(v) == null) die("--variant takes perf or debug", .{});
            g.variant = v;
        } else if ((std.mem.eql(u8, x, "--cpu-target") or joined(x, "--cpu-target") != null) and command == .build and rest.items.len == 0) {
            g.cpu_target = if (joined(x, "--cpu-target")) |j| j else value(args, &i, "--cpu-target");
        } else if ((std.mem.eql(u8, x, "--mask") or joined(x, "--mask") != null) and command == .build and rest.items.len == 0) {
            const v = if (joined(x, "--mask")) |j| j else value(args, &i, "--mask");
            g.mask = std.meta.stringToEnum(cpumask.Mode, v) orelse die("--mask takes auto, cpuid, kvm or tcg", .{});
        } else if (std.mem.eql(u8, x, "--mask-allow-archspec-mismatch") and command == .build and rest.items.len == 0) {
            g.mask_allow_archspec = true;
        } else if (std.mem.eql(u8, x, "--no-audit") and command == .build and rest.items.len == 0) {
            g.no_audit = true;
        } else if ((std.mem.eql(u8, x, "--audit-allow") or joined(x, "--audit-allow") != null) and command == .build and rest.items.len == 0) {
            if (g.audit_allow != null) die("--audit-allow is given once", .{});
            const v = if (joined(x, "--audit-allow")) |j| j else value(args, &i, "--audit-allow");
            // The audit runs after the build, from whatever directory that leaves; the list is read now.
            const abs = fsx.absPath(a, v) catch |e| switch (e) {
                error.OutOfMemory => oom(),
                else => |se| die("--audit-allow: cannot resolve {s} ({s})", .{ v, sys.describe(se) }),
            };
            const fh = fsx.openRegular(fsx.cwd, abs, true) catch |e| die("--audit-allow: cannot read {s} ({s})", .{ abs, sys.describe(e) });
            sys.close(fh.fd);
            g.audit_allow = abs;
        } else if (command == .build and rest.items.len == 0 and subcommand(x) != null) {
            // Global options may come first: eb-local --profile gpu dev.
            command = subcommand(x).?;
        } else switch (command) {
            .build, .eb => rest.append(a, x) catch oom(),
            .closure => unreachable,
            .@"rpath-wrappers" => {
                if (std.mem.eql(u8, x, "--for") or joined(x, "--for") != null) {
                    family = if (joined(x, "--for")) |v| v else value(args, &i, "--for");
                    for (family) |ch| if (!std.ascii.isAlphanumeric(ch)) die("--for takes a compiler family name", .{});
                } else if (std.mem.eql(u8, x, "--unwrapped")) {
                    only_unwrapped = true;
                } else die("rpath-wrappers takes only --for FAMILY or --unwrapped; got '{s}'", .{x});
            },
            .check => {
                if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (std.mem.eql(u8, x, "--static")) {
                    check_static = true;
                } else if (joined(x, "--static") != null) {
                    die("check --static takes no value", .{});
                } else if (std.mem.eql(u8, x, "--strict")) {
                    check_strict = true;
                } else if (std.mem.eql(u8, x, "--quiet")) {
                    check_quiet = true;
                } else if (std.mem.eql(u8, x, "--recursive")) {
                    check_recursive = true;
                } else if (std.mem.eql(u8, x, "--dev")) {
                    check_dev = true;
                } else if (std.mem.eql(u8, x, "--prefix")) {
                    if (check_prefix != null) die("check takes one --prefix", .{});
                    check_prefix = value(args, &i, "--prefix");
                } else if (joined(x, "--prefix")) |v| {
                    if (check_prefix != null) die("check takes one --prefix", .{});
                    check_prefix = v;
                } else if (std.mem.eql(u8, x, "--module")) {
                    check_modules.append(a, value(args, &i, "--module")) catch oom();
                } else if (joined(x, "--module")) |v| {
                    check_modules.append(a, v) catch oom();
                } else if (x.len > 0 and x[0] == '-') {
                    die("check does not know '{s}'", .{x});
                } else if (check_modules.items.len > 0) {
                    check_modules.append(a, x) catch oom();
                } else rest.append(a, x) catch oom();
            },
            .@"audit-isa" => {
                if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (std.mem.eql(u8, x, "--target")) {
                    if (audit_target != null) die("audit-isa takes one --target", .{});
                    audit_target = value(args, &i, "--target");
                } else if (joined(x, "--target")) |v| {
                    if (audit_target != null) die("audit-isa takes one --target", .{});
                    audit_target = v;
                } else if (std.mem.eql(u8, x, "--allow")) {
                    if (audit_allow != null) die("audit-isa takes one --allow", .{});
                    audit_allow = value(args, &i, "--allow");
                } else if (joined(x, "--allow")) |v| {
                    if (audit_allow != null) die("audit-isa takes one --allow", .{});
                    audit_allow = v;
                } else if (std.mem.eql(u8, x, "--also-allow")) {
                    if (audit_also_allow != null) die("audit-isa takes one --also-allow", .{});
                    audit_also_allow = value(args, &i, "--also-allow");
                } else if (joined(x, "--also-allow")) |v| {
                    if (audit_also_allow != null) die("audit-isa takes one --also-allow", .{});
                    audit_also_allow = v;
                } else if (std.mem.eql(u8, x, "--objdump")) {
                    if (audit_objdump != null) die("audit-isa takes one --objdump", .{});
                    audit_objdump = value(args, &i, "--objdump");
                } else if (joined(x, "--objdump")) |v| {
                    if (audit_objdump != null) die("audit-isa takes one --objdump", .{});
                    audit_objdump = v;
                } else if (x.len > 0 and x[0] == '-') {
                    die("audit-isa does not know '{s}'", .{x});
                } else rest.append(a, x) catch oom();
            },
            .env => {
                if (std.mem.eql(u8, x, "--strict")) {
                    g.env_strict = true;
                } else if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (std.mem.eql(u8, x, "--record")) {
                    g.env_record = true;
                } else if (std.mem.eql(u8, x, "--undo")) {
                    g.env_undo = true;
                } else die("env takes only --project, --profile, --config and --strict; got '{s}'", .{x});
            },
            .leave => die("leave takes no arguments; got '{s}'", .{x}),
            .profiles => {
                if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else die("profiles takes only --project, --profile, --config and --json; got '{s}'", .{x});
            },
            .doctor => {
                if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (std.mem.eql(u8, x, "--strict")) {
                    doctor_strict = true;
                } else if (std.mem.eql(u8, x, "--cvmfs")) {
                    doctor_cvmfs = true;
                } else if (std.mem.eql(u8, x, "--cvmfs-parallel") or joined(x, "--cvmfs-parallel") != null) {
                    const v = if (joined(x, "--cvmfs-parallel")) |got| got else value(args, &i, "--cvmfs-parallel");
                    const n = std.fmt.parseInt(u8, v, 10) catch die("--cvmfs-parallel needs a number from 1 to 8", .{});
                    if (n < 1 or n > 8) die("--cvmfs-parallel needs a number from 1 to 8", .{});
                    doctor_parallel = n;
                    doctor_cvmfs = true;
                } else if (std.mem.eql(u8, x, "--mpi")) {
                    doctor_mpi = true;
                } else if (std.mem.eql(u8, x, "--profiling")) {
                    doctor_profiling = true;
                } else if (std.mem.eql(u8, x, "--cpu-target")) {
                    doctor_cpu_target = value(args, &i, "--cpu-target");
                } else if (joined(x, "--cpu-target")) |v| {
                    doctor_cpu_target = v;
                } else if (std.mem.eql(u8, x, "--workspace")) {
                    if (doctor_workspace != null) die("doctor takes one --workspace", .{});
                    doctor_workspace = value(args, &i, "--workspace");
                } else if (joined(x, "--workspace")) |v| {
                    if (doctor_workspace != null) die("doctor takes one --workspace", .{});
                    doctor_workspace = v;
                } else die("doctor takes --json, --strict, --workspace, --cvmfs, --cvmfs-parallel, --mpi, --profiling and --cpu-target; got '{s}'", .{x});
            },
            .@"lmod-cache" => {
                if (std.mem.eql(u8, x, "--modulepath")) {
                    cache.modulepath = value(args, &i, "--modulepath");
                } else if (joined(x, "--modulepath")) |v| {
                    cache.modulepath = v;
                } else if (std.mem.eql(u8, x, "--cache-dir")) {
                    cache.cache_dir = value(args, &i, "--cache-dir");
                } else if (joined(x, "--cache-dir")) |v| {
                    cache.cache_dir = v;
                } else if (std.mem.eql(u8, x, "--timestamp")) {
                    cache.timestamp = value(args, &i, "--timestamp");
                } else if (joined(x, "--timestamp")) |v| {
                    cache.timestamp = v;
                } else if (std.mem.eql(u8, x, "--spider")) {
                    cache.spider = value(args, &i, "--spider");
                } else if (joined(x, "--spider")) |v| {
                    cache.spider = v;
                } else if (std.mem.eql(u8, x, "--prefix")) {
                    cache.prefix = value(args, &i, "--prefix");
                } else if (joined(x, "--prefix")) |v| {
                    cache.prefix = v;
                } else if (std.mem.eql(u8, x, "--eessi-version")) {
                    cache.eessi_version = value(args, &i, "--eessi-version");
                } else if (joined(x, "--eessi-version")) |v| {
                    cache.eessi_version = v;
                } else if (std.mem.eql(u8, x, "--update-cmd")) {
                    cache.update_cmd = value(args, &i, "--update-cmd");
                } else if (joined(x, "--update-cmd")) |v| {
                    cache.update_cmd = v;
                } else if (std.mem.eql(u8, x, "--dry-run")) {
                    cache.dry_run = true;
                } else if (std.mem.eql(u8, x, "--verify")) {
                    cache.verify = true;
                } else die("lmod-cache does not know '{s}'", .{x});
            },
            .modulerc => {
                if (std.mem.eql(u8, x, "--module-tree")) {
                    module_tree = value(args, &i, "--module-tree");
                } else if (joined(x, "--module-tree")) |v| {
                    module_tree = v;
                } else if (std.mem.eql(u8, x, "--default") or joined(x, "--default") != null) {
                    const m = if (joined(x, "--default")) |v| v else value(args, &i, "--default");
                    if (!config.validModule(m)) die("'{s}' is not a module name", .{m});
                    module_defaults.append(a, m) catch oom();
                } else if (std.mem.eql(u8, x, "--alias") or joined(x, "--alias") != null) {
                    const spec = if (joined(x, "--alias")) |v| v else value(args, &i, "--alias");
                    const equal = std.mem.indexOfScalar(u8, spec, '=') orelse die("--alias needs NAME=MODULE", .{});
                    if (equal == 0 or equal + 1 == spec.len) die("--alias needs NAME=MODULE", .{});
                    const alias_name = spec[0..equal];
                    const alias_target = spec[equal + 1 ..];
                    if (!config.validModule(alias_name)) die("'{s}' is not a module name", .{alias_name});
                    if (!config.validModule(alias_target)) die("'{s}' is not a module name", .{alias_target});
                    module_aliases.append(a, .{ .name = alias_name, .target = alias_target }) catch oom();
                } else if (std.mem.eql(u8, x, "--hide") or joined(x, "--hide") != null) {
                    const m = if (joined(x, "--hide")) |v| v else value(args, &i, "--hide");
                    if (!config.validModule(m)) die("'{s}' is not a module name", .{m});
                    module_hidden.append(a, m) catch oom();
                } else if (std.mem.eql(u8, x, "--dry-run")) {
                    modulerc_dry_run = true;
                } else if (std.mem.eql(u8, x, "--check")) {
                    modulerc_check = true;
                } else if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else die("modulerc does not know '{s}'", .{x});
            },
            .overlay => {
                if (std.mem.eql(u8, x, "--")) {
                    overlay_passthrough = true;
                } else if (std.mem.eql(u8, x, "--overlay")) {
                    overlay_materialize.overlay_path = value(args, &i, "--overlay");
                } else if (joined(x, "--overlay")) |v| {
                    overlay_materialize.overlay_path = v;
                } else if (std.mem.eql(u8, x, "--base")) {
                    overlay_materialize.base_path = value(args, &i, "--base");
                } else if (joined(x, "--base")) |v| {
                    overlay_materialize.base_path = v;
                } else if (std.mem.eql(u8, x, "--out-dir")) {
                    overlay_materialize.out_dir = value(args, &i, "--out-dir");
                } else if (joined(x, "--out-dir")) |v| {
                    overlay_materialize.out_dir = v;
                } else if (std.mem.eql(u8, x, "--dry-run")) {
                    overlay_materialize.dry_run = true;
                } else if (std.mem.eql(u8, x, "--check")) {
                    overlay_materialize.check = true;
                } else if (std.mem.eql(u8, x, "--eb-stack")) {
                    overlay_eb_stack = value(args, &i, "--eb-stack");
                } else if (joined(x, "--eb-stack")) |v| {
                    overlay_eb_stack = v;
                } else if (overlay_action.len == 0 and x.len > 0 and x[0] != '-') {
                    overlay_action = x;
                } else if (overlay_action.len == 0 and x.len > 0 and x[0] == '-') {
                    die("overlay does not know '{s}'", .{x});
                } else if (std.mem.eql(u8, x, "materialize") or std.mem.eql(u8, x, "bump") or std.mem.eql(u8, x, "plan")) {
                    die("overlay action must come first: eb-local overlay materialize|bump|plan ...", .{});
                } else {
                    overlay_forward.append(a, x) catch oom();
                }
            },
            .submit => {
                if (rest.items.len == 0 and std.mem.eql(u8, x, "--on")) {
                    submit.on = value(args, &i, "--on");
                } else if (rest.items.len == 0 and joined(x, "--on") != null) {
                    submit.on = joined(x, "--on").?;
                } else if (rest.items.len == 0 and std.mem.eql(u8, x, "--print")) {
                    submit.print = true;
                } else if (rest.items.len == 0 and x.len > 0 and x[0] == '-') {
                    die("submit does not know '{s}'", .{x});
                } else rest.append(a, x) catch oom();
            },
            .list => {
                if (std.mem.eql(u8, x, "--missing")) {
                    list_missing = true;
                } else if (std.mem.eql(u8, x, "--size")) {
                    list_size = true;
                } else if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (x.len > 0 and x[0] == '-') {
                    die("list does not know '{s}'", .{x});
                } else {
                    if (!validListFilter(x)) die("'{s}' is not a module name", .{x});
                    rest.append(a, x) catch oom();
                }
            },
            .config => {
                if (std.mem.eql(u8, x, "--check")) {
                    check = true;
                } else if (std.mem.eql(u8, x, "--env")) {
                    as_env = true;
                } else if (std.mem.eql(u8, x, "--get")) {
                    if (config_get != null) die("config takes one --get", .{});
                    config_get = value(args, &i, "--get");
                } else if (joined(x, "--get")) |v| {
                    if (config_get != null) die("config takes one --get", .{});
                    config_get = v;
                } else if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else die("config does not know '{s}'", .{x});
                if (@as(usize, @intFromBool(check)) + @intFromBool(as_env) + @intFromBool(config_get != null) > 1)
                    die("config takes --check, --env or --get", .{});
            },
            .site => {
                if (std.mem.eql(u8, x, "--json")) {
                    site.json = true;
                } else if (std.mem.eql(u8, x, "--set") or joined(x, "--set") != null) {
                    var d: sites.Diagnostic = .{};
                    const raw = if (joined(x, "--set")) |v| v else value(args, &i, "--set");
                    const set = sites.parseSet(a, raw, &d) catch |e| switch (e) {
                        error.Invalid => die("{s}", .{d.message}),
                        error.OutOfMemory => oom(),
                    };
                    site.sets.append(a, set) catch oom();
                } else if (std.mem.eql(u8, x, "--to")) {
                    if (site.to != null) die("site takes one --to", .{});
                    site.to = value(args, &i, "--to");
                } else if (joined(x, "--to")) |v| {
                    if (site.to != null) die("site takes one --to", .{});
                    site.to = v;
                } else if (std.mem.eql(u8, x, "--force")) {
                    site.force = true;
                } else if (x.len > 0 and x[0] == '-') {
                    die("site does not know '{s}'", .{x});
                } else site.words.append(a, x) catch oom();
            },
            .dev => {
                if (std.mem.eql(u8, x, "--strict")) {
                    g.env_strict = true;
                } else if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (std.mem.eql(u8, x, "--envrc")) {
                    g.envrc = true;
                } else if (std.mem.eql(u8, x, "--pure")) {
                    g.pure = true;
                } else if (std.mem.eql(u8, x, "--replace")) {
                    g.replace = true;
                } else if (std.mem.eql(u8, x, "--lock")) {
                    if (g.locked) die("dev takes --lock or --locked, not both", .{});
                    g.lock = true;
                } else if (std.mem.eql(u8, x, "--locked")) {
                    if (g.lock) die("dev takes --lock or --locked, not both", .{});
                    g.locked = true;
                } else if (std.mem.eql(u8, x, "--buildenv")) {
                    g.buildenv = value(args, &i, "--buildenv");
                } else if (joined(x, "--buildenv")) |v| {
                    g.buildenv = v;
                } else if (std.mem.eql(u8, x, "--static")) {
                    if (g.static_mode != null) die("dev takes one --static", .{});
                    g.static_mode = "exec";
                } else if (joined(x, "--static")) |v| {
                    if (g.static_mode != null) die("dev takes one --static", .{});
                    if (staticlink.parseMode(v) == null or std.mem.eql(u8, v, "off")) die("--static takes exec, pie or musl", .{});
                    g.static_mode = v;
                } else if (x.len > 0 and x[0] == '-') {
                    die("dev does not know the option '{s}'", .{x});
                } else if (!config.validModule(x)) {
                    die("'{s}' is not a module name", .{x});
                } else rest.append(a, x) catch oom();
            },
            .clean => {
                if (std.mem.eql(u8, x, "--logs-older-than") or joined(x, "--logs-older-than") != null) {
                    if (clean.logs_days != null) die("clean takes one --logs-older-than", .{});
                    const v = if (joined(x, "--logs-older-than")) |got| got else value(args, &i, "--logs-older-than");
                    const n = std.fmt.parseInt(u32, v, 10) catch die("--logs-older-than needs a number of days", .{});
                    if (n > 99999) die("--logs-older-than needs a number of days", .{});
                    clean.logs_days = n;
                } else if (std.mem.eql(u8, x, "--no-logs")) {
                    clean.logs = false;
                } else if (std.mem.eql(u8, x, "--sources")) {
                    clean.sources = true;
                } else if (std.mem.eql(u8, x, "--workspaces")) {
                    clean.workspaces = true;
                } else if (std.mem.eql(u8, x, "--dry-run")) {
                    clean.dry_run = true;
                } else if (std.mem.eql(u8, x, "--delete")) {
                    clean.delete = true;
                } else if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else die("clean does not know '{s}'", .{x});
            },
            .adopt, .takeover, .giveback => {
                if (std.mem.eql(u8, x, "--dry-run")) {
                    fwd.dry_run = true;
                } else if (std.mem.eql(u8, x, "--explain")) {
                    fwd.explain = true;
                } else if (command != .takeover and std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (command != .takeover and (std.mem.eql(u8, x, "--reason") or joined(x, "--reason") != null)) {
                    if (fwd.reason != null) die("{s} takes one --reason", .{@tagName(command)});
                    fwd.reason = if (joined(x, "--reason")) |v| v else value(args, &i, "--reason");
                } else if (command != .giveback and (std.mem.eql(u8, x, "--end-condition") or joined(x, "--end-condition") != null)) {
                    if (fwd.end_condition != null) die("{s} takes one --end-condition", .{@tagName(command)});
                    fwd.end_condition = if (joined(x, "--end-condition")) |v| v else value(args, &i, "--end-condition");
                } else if (command == .takeover and (std.mem.eql(u8, x, "--run-id") or joined(x, "--run-id") != null)) {
                    if (fwd.run_id != null) die("takeover takes one --run-id", .{});
                    fwd.run_id = if (joined(x, "--run-id")) |v| v else value(args, &i, "--run-id");
                } else if (command != .takeover and (std.mem.eql(u8, x, "--target") or joined(x, "--target") != null)) {
                    if (fwd.target != null) die("{s} takes one --target", .{@tagName(command)});
                    fwd.target = if (joined(x, "--target")) |v| v else value(args, &i, "--target");
                } else if (command == .adopt and std.mem.eql(u8, x, "--all-listed")) {
                    fwd.all_listed = true;
                } else if (command == .giveback and std.mem.eql(u8, x, "--expect-lib-change")) {
                    fwd.expect_lib_change = true;
                } else if (command == .takeover and std.mem.eql(u8, x, "--")) {
                    fwd_passthrough = true;
                } else if (x.len > 0 and x[0] == '-') {
                    die("{s} does not know '{s}'", .{ @tagName(command), x });
                } else if (command == .takeover) {
                    if (fwd.easyconfig != null) die("takeover takes one EASYCONFIG.eb; got '{s}' after '{s}'", .{ x, fwd.easyconfig.? });
                    fwd.easyconfig = x;
                } else {
                    if (!validForwardModule(x)) die("{s} takes NAME/VERSION; got '{s}'", .{ @tagName(command), x });
                    if (fwd.module != null) die("{s} takes one NAME/VERSION", .{@tagName(command)});
                    fwd.module = x;
                }
            },
            .rebind => {
                if (std.mem.eql(u8, x, "--dry-run")) {
                    fwd.dry_run = true;
                } else if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (std.mem.eql(u8, x, "--target") or joined(x, "--target") != null) {
                    if (fwd.target != null) die("rebind takes one --target", .{});
                    fwd.target = if (joined(x, "--target")) |v| v else value(args, &i, "--target");
                } else if (std.mem.eql(u8, x, "--only") or joined(x, "--only") != null) {
                    const v = if (joined(x, "--only")) |j| j else value(args, &i, "--only");
                    if (!validForwardModule(v)) die("--only takes NAME/VERSION; got '{s}'", .{v});
                    rebind_only.append(a, v) catch oom();
                    fwd.only = rebind_only.items;
                } else if (x.len > 0 and x[0] == '-') {
                    die("rebind does not know '{s}'", .{x});
                } else {
                    if (!validForwardModule(x)) die("rebind takes NAME/VERSION; got '{s}'", .{x});
                    if (fwd.module != null) die("rebind takes one NAME/VERSION", .{});
                    fwd.module = x;
                }
            },
            .@"forward-map", .@"forward-exec" => {
                if (std.mem.eql(u8, x, "--explain")) {
                    fwd.explain = true;
                } else if (std.mem.eql(u8, x, "--target") or joined(x, "--target") != null) {
                    if (fwd.target != null) die("{s} takes one --target", .{@tagName(command)});
                    fwd.target = if (joined(x, "--target")) |v| v else value(args, &i, "--target");
                } else if (command == .@"forward-map" and std.mem.eql(u8, x, "--write")) {
                    fwd.write = true;
                } else if (command == .@"forward-map" and std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (command == .@"forward-exec" and std.mem.eql(u8, x, "--dry-run")) {
                    fwd.dry_run = true;
                } else if (command == .@"forward-exec" and (std.mem.eql(u8, x, "--share") or joined(x, "--share") != null)) {
                    if (fwd.share != null) die("forward-exec takes one --share", .{});
                    fwd.share = if (joined(x, "--share")) |v| v else value(args, &i, "--share");
                } else if (command == .@"forward-exec" and std.mem.eql(u8, x, "--no-share")) {
                    fwd.no_share = true;
                } else if (command == .@"forward-exec" and std.mem.eql(u8, x, "--")) {
                    fwd_passthrough = true;
                } else if (x.len > 0 and x[0] == '-') {
                    die("{s} does not know '{s}'", .{ @tagName(command), x });
                } else if (command == .@"forward-exec") {
                    // The first word that is not an option starts the command.
                    fwd_passthrough = true;
                    fwd_extra.append(a, x) catch oom();
                } else die("forward-map takes no argument; got '{s}'", .{x});
            },
            .providers, .consumers => {
                if (std.mem.eql(u8, x, "--json")) {
                    g.json_out = true;
                } else if (std.mem.eql(u8, x, "--target") or joined(x, "--target") != null) {
                    if (prov.target != null) die("{s} takes one --target", .{@tagName(command)});
                    prov.target = if (joined(x, "--target")) |v| v else value(args, &i, "--target");
                } else if (std.mem.eql(u8, x, "--prefix") or joined(x, "--prefix") != null) {
                    prov.prefixes.append(a, if (joined(x, "--prefix")) |v| v else value(args, &i, "--prefix")) catch oom();
                } else if (command == .consumers and (std.mem.eql(u8, x, "--provider") or joined(x, "--provider") != null)) {
                    if (prov.provider != null) die("consumers takes one --provider", .{});
                    prov.provider = if (joined(x, "--provider")) |v| v else value(args, &i, "--provider");
                } else if (command == .consumers and (std.mem.eql(u8, x, "--kind") or joined(x, "--kind") != null)) {
                    if (prov.kind != null) die("consumers takes one --kind", .{});
                    const k = if (joined(x, "--kind")) |v| v else value(args, &i, "--kind");
                    prov.kind = std.meta.stringToEnum(providers.Kind, k) orelse die("--kind takes rpath, needed, interp, module, declared, shebang or text", .{});
                } else if (x.len > 0 and x[0] == '-') {
                    die("{s} does not know '{s}'", .{ @tagName(command), x });
                } else if (command == .providers) {
                    if (!validListFilter(x) or std.mem.endsWith(u8, x, "/")) die("'{s}' is not a module name", .{x});
                    rest.append(a, x) catch oom();
                } else {
                    if (!config.validModule(x) or std.mem.indexOfScalar(u8, x, '/') == null) die("consumers takes NAME/VERSION; got '{s}'", .{x});
                    rest.append(a, x) catch oom();
                }
            },
            .uninstall, .restore => {
                if (std.mem.eql(u8, x, "--dry-run")) {
                    uninstall.dry_run = true;
                } else if (command == .uninstall and std.mem.eql(u8, x, "--force-with-consumers")) {
                    uninstall.force_with_consumers = true;
                } else if (command == .uninstall and (std.mem.eql(u8, x, "--prefix") or joined(x, "--prefix") != null)) {
                    prov.prefixes.append(a, if (joined(x, "--prefix")) |v| v else value(args, &i, "--prefix")) catch oom();
                } else if (command == .uninstall and std.mem.eql(u8, x, "--delete")) {
                    uninstall.delete = true;
                } else if (command == .uninstall and std.mem.eql(u8, x, "--usage-log")) {
                    if (uninstall.usage_log != null) die("uninstall takes one --usage-log", .{});
                    uninstall.usage_log = value(args, &i, "--usage-log");
                } else if (command == .uninstall and joined(x, "--usage-log") != null) {
                    if (uninstall.usage_log != null) die("uninstall takes one --usage-log", .{});
                    uninstall.usage_log = joined(x, "--usage-log").?;
                } else if (command == .uninstall and std.mem.eql(u8, x, "--target")) {
                    if (uninstall.target != null) die("uninstall takes one --target", .{});
                    uninstall.target = value(args, &i, "--target");
                } else if (command == .uninstall and joined(x, "--target") != null) {
                    if (uninstall.target != null) die("uninstall takes one --target", .{});
                    uninstall.target = joined(x, "--target").?;
                } else if (x.len > 0 and x[0] == '-') {
                    die("{s} does not know '{s}'", .{ @tagName(command), x });
                } else if (!config.validModule(x)) {
                    die("'{s}' is not a module name", .{x});
                } else rest.append(a, x) catch oom();
            },
        }
    }

    // --explain promises that nothing runs; a command it does not explain
    // would run as if it were not there.
    if (g.explain and command != .build and command != .eb)
        die("--explain goes with a recipe or with eb, not with {s}", .{@tagName(command)});
    // --variant changes the easyconfig a recipe build compiles, and submit
    // puts that option on the batch command. Another command would run as
    // if it were not there, and eb would install the optimised module.
    if (g.variant != null and command != .build and command != .submit)
        die("--variant goes with a recipe or with submit, not with {s}", .{@tagName(command)});
    // --cpu-target decides which CPU a recipe build sees. Another command
    // would run on this machine's own CPU as if it were not there.
    if (g.cpu_target != null and command != .build and command != .submit)
        die("--cpu-target goes with a recipe or with submit, not with {s}; doctor takes it after the word doctor", .{@tagName(command)});
    // The route, the archspec exception and the audit belong to a masked
    // build; without a target the build would be native and unaudited.
    if (g.cpu_target == null and (g.mask != .auto or g.mask_allow_archspec or g.no_audit or g.audit_allow != null))
        die("--mask, --mask-allow-archspec-mismatch, --no-audit and --audit-allow go with --cpu-target TARGET", .{});
    if (g.no_audit and g.audit_allow != null)
        die("--audit-allow names packages for the audit that --no-audit skips; give one of them", .{});
    // The cache is a pair of files. It does not read the site file.
    if (command == .@"lmod-cache") return lmodcache.run(init.io, a, c.env, cache);
    if (command == .overlay) {
        if (overlay_action.len == 0) die("overlay takes materialize, bump or plan", .{});
        if (std.mem.eql(u8, overlay_action, "materialize")) {
            if (overlay_forward.items.len > 0) die("overlay materialize does not know '{s}'", .{overlay_forward.items[0]});
            if (overlay_passthrough) die("overlay materialize does not take --", .{});
            if (overlay_eb_stack.len > 0) die("overlay materialize does not take --eb-stack", .{});
            return recipe_overlay.runMaterialize(init.io, a, overlay_materialize);
        }
        if (std.mem.eql(u8, overlay_action, "bump") or std.mem.eql(u8, overlay_action, "plan")) {
            if (overlay_materialize.overlay_path.len > 0 or overlay_materialize.base_path.len > 0 or
                overlay_materialize.out_dir.len > 0 or overlay_materialize.dry_run or overlay_materialize.check)
                die("overlay {s} does not take materialize options", .{overlay_action});
            return cmdOverlayEbStack(c, overlay_action, overlay_eb_stack, overlay_forward.items);
        }
        die("overlay takes materialize, bump or plan; got '{s}'", .{overlay_action});
    }
    // A module tree's control file does not depend on eb-local configuration.
    if (command == .modulerc) {
        if (modulerc_dry_run and modulerc_check) die("modulerc takes --dry-run or --check, not both", .{});
        return modulerc.run(init.io, a, .{
            .tree = module_tree,
            .defaults = module_defaults.items,
            .aliases = module_aliases.items,
            .hidden = module_hidden.items,
            .dry_run = modulerc_dry_run,
            .check = modulerc_check,
            .json = g.json_out,
        });
    }
    if (command == .profiles) return cmdProfiles(c, g);
    // A site file can be written while the configuration in force is broken.
    if (command == .site) {
        const action = if (site.words.items.len > 0) site.words.items[0] else "list";
        if (site.json and !std.mem.eql(u8, action, "list")) die("--json goes with site list, not site {s}", .{action});
        return cmdSite(c, site);
    }
    if (command == .@"rpath-wrappers") {
        if (only_unwrapped and family.len > 0) die("rpath-wrappers takes --for FAMILY or --unwrapped, not both", .{});
        return cmdRpathWrappers(c, family, only_unwrapped);
    }
    if (command == .@"audit-isa") {
        if (rest.items.len != 1) die("audit-isa takes one PATH, the installed prefix to audit", .{});
        const want = audit_target orelse die("audit-isa needs --target TARGET, an EESSI subdirectory such as x86_64/amd/zen3", .{});
        return isa_audit.run(a, .{
            .path = rest.items[0],
            .target = want,
            .json = g.json_out,
            .allow = audit_allow,
            .also_allow = audit_also_allow,
            .objdump = audit_objdump,
        }, c.env.get("PATH") orelse "", nonEmpty(c.env.get("TMPDIR")) orelse "/tmp", c.envp);
    }
    if (command == .check) {
        const modes: usize = @as(usize, @intFromBool(check_dev)) + @intFromBool(check_prefix != null) + @intFromBool(check_modules.items.len > 0);
        if (modes > 1 or (modes == 1 and rest.items.len > 0))
            die("check takes files, or one of --module, --dev and --prefix", .{});
        if (check_static and check_strict) die("check takes --static or --strict, not both", .{});
        if (modes == 0) return cmdCheck(c, g, rest.items, check_quiet, check_recursive, check_static, check_strict);
        if (check_prefix) |dir| return cmdCheckTree(c, g, null, .prefix, &.{}, dir, check_quiet, check_recursive, check_static, check_strict);
        const s = loadSettings(c, g);
        if (check_dev) return cmdCheckTree(c, g, s, .dev, &.{}, "", check_quiet, check_recursive, check_static, check_strict);
        return cmdCheckTree(c, g, s, .module, check_modules.items, "", check_quiet, check_recursive, check_static, check_strict);
    }
    // Explicit install variables select the mode; without one, configuration
    // selects the same user prefix or project as env.
    if (command == .eb) {
        const s = loadSettings(c, g);
        return if (g.explain) explainExtend(c, s, rest.items) else cmdExtend(c, s, rest.items);
    }
    if (command == .leave) return cmdLeave(c);
    if (hidden == .mask_preflight) return cmdMaskPreflight(c, rest.items);
    if (hidden == .mask_run) return cmdMaskRun(c, g, rest.items);
    const s = loadSettings(c, g);
    return switch (command) {
        .env => cmdEnv(c, s, g),
        .dev => cmdDev(c, s, g, rest.items),
        .config => blk: {
            if (as_env and g.json_out) die("config --json does not go with --env", .{});
            if (config_get != null and g.json_out) die("config --json does not go with --get", .{});
            if (config_get) |key| break :blk cmdConfigGet(c, s, key);
            break :blk if (as_env) cmdConfigEnv(c, s) else cmdConfig(c, s, check, g.json_out);
        },
        .clean => blk: {
            if (!clean.logs and clean.logs_days != null) die("clean takes --no-logs or --logs-older-than, not both", .{});
            break :blk cmdClean(c, s, g, clean, g.json_out);
        },
        .build => cmdBuild(c, s, g, rest.items),
        .uninstall => blk: {
            uninstall.prefixes = prov.prefixes.items;
            break :blk cmdUninstall(c, s, rest.items, uninstall);
        },
        .providers => cmdProviders(c, s, g, rest.items, prov),
        .consumers => blk: {
            if (rest.items.len != 1) die("consumers takes one NAME/VERSION", .{});
            break :blk cmdConsumers(c, s, g, rest.items[0], prov);
        },
        .adopt => cmdAdopt(c, s, g, fwd),
        .giveback => cmdGiveback(c, s, g, fwd),
        .rebind => cmdRebind(c, s, g, fwd),
        .takeover => blk: {
            fwd.extra = fwd_extra.items;
            break :blk cmdTakeover(c, s, g, fwd);
        },
        .@"forward-map" => cmdForwardMap(c, s, g, fwd),
        .@"forward-exec" => blk: {
            if (fwd.share != null and fwd.no_share) die("forward-exec takes --share KEY or --no-share, not both", .{});
            fwd.extra = fwd_extra.items;
            if (fwd.extra.len == 0) die("forward-exec takes a command: eb-local forward-exec [OPTION]... [--] COMMAND [ARGUMENT]...", .{});
            break :blk cmdForwardExec(c, s, fwd);
        },
        .restore => cmdRestore(c, s, rest.items, uninstall.dry_run),
        .list => blk: {
            if (list_missing and g.json_out) die("list takes --missing or --json, not both", .{});
            if (list_missing and list_size) die("list takes --missing or --size, not both", .{});
            break :blk cmdList(c, s, rest.items, g.json_out, list_missing, list_size);
        },
        .doctor => cmdDoctor(c, s, g, .{ .strict = doctor_strict, .cvmfs = doctor_cvmfs, .parallel = doctor_parallel, .mpi = doctor_mpi, .profiling = doctor_profiling, .cpu_target = doctor_cpu_target, .workspace = doctor_workspace }),
        .submit => cmdSubmit(c, s, g, rest.items, submit),
        .closure => blk: {
            const rc = closureCtx(c, s, cwd);
            if (rest.items.len > 0 and std.mem.eql(u8, rest.items[0], "publish"))
                break :blk cmdClosurePublish(c, s, rc, rest.items[1..]);
            break :blk closure.run(rc, rest.items);
        },
        .eb, .leave, .profiles, .site, .@"rpath-wrappers", .check, .@"audit-isa", .@"lmod-cache", .modulerc, .overlay => unreachable,
    };
}

fn cmdOverlayEbStack(c: Ctx, sub: []const u8, eb_stack: []const u8, forward: []const []const u8) u8 {
    const program = if (eb_stack.len > 0) eb_stack else (proc.which(c.a, "eb-stack", c.env.get("PATH") orelse "") catch null) orelse
        die("eb-stack is not on PATH; pass --eb-stack PATH for overlay {s}", .{sub});
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(c.a, program) catch oom();
    argv.append(c.a, "package") catch oom();
    argv.append(c.a, sub) catch oom();
    for (forward) |arg| argv.append(c.a, arg) catch oom();
    return stop(runAttached(c.a, argv.items, c.envp));
}

test "env and dev spell the same ASCII version class as the build replay" {
    const spelled = "[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]";
    try std.testing.expect(std.mem.indexOf(u8, lmod_init, "[!A-Za-z0-9._-]") == null);
    try std.testing.expect(std.mem.indexOf(u8, lmod_init, spelled) != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy_explain.build_head, spelled) != null);
}

test {
    _ = toml;
    _ = config;
    _ = secrets;
    _ = sites;
    _ = storage;
    _ = rpath;
    _ = elfcheck;
    _ = extend;
    _ = launcher;
    _ = legacy_explain;
    _ = plan_check;
    _ = forward_map;
    _ = hook_trust;
    _ = forward_exec;
    _ = rebind_origin;
    _ = lmodcache;
    _ = modulerc;
    _ = jsonout;
    _ = foreign;
    _ = cvmfs;
    _ = cvmfsexec;
    _ = staticlink;
    _ = envapply;
    _ = envundo;
    _ = mpi;
    _ = recipe_overlay;
    _ = vm;
    _ = site_shim;
    _ = @import("site_jobs.zig");
    _ = @import("site_dev.zig");
    _ = @import("site_replace.zig");
    _ = @import("site_tools.zig");
    _ = @import("site_fixtures.zig");
    _ = mirror;
    _ = readiness;
    _ = closure_tar;
    _ = closure_sig;
    _ = closure_ledger;
    _ = closure_plan;
    _ = closure;
    _ = isa_audit;
}

const extend_source_var = "EBLOCAL_EB_SOURCEPATH";
const extend_toolchains_var = "EBLOCAL_EB_SITE_TOOLCHAINS";

const ExtendEnv = struct {
    env: std.process.Environ.Map,
    exports: []const [2][]const u8,

    fn deinit(self: *ExtendEnv) void {
        self.env.deinit();
    }
};

/// Add the configuration that `env` would select to an `eb` launch, without
/// replacing choices the caller already exported.
fn extendEnvironment(c: Ctx, s: config.Settings) ExtendEnv {
    var env = c.env.clone(c.a) catch oom();
    var exports: std.ArrayList([2][]const u8) = .empty;
    const selected = extend.select(&env) catch return .{ .env = env, .exports = &.{} };
    const selected_name = extend.variable(selected.mode);
    if (env.get(selected_name) == null) {
        const install = configuredInstall(place(c, s));
        env.put(install.variable(), install.prefix) catch oom();
        exports.append(c.a, .{ install.variable(), install.prefix }) catch oom();
    }
    for (s.eessi.items) |v| if (env.get(v.name) == null) {
        env.put(v.name, v.value) catch oom();
        exports.append(c.a, .{ v.name, v.value }) catch oom();
    };
    if (s.site_toolchains.value.len > 0) {
        const json = config.toolchainsJson(c.a, s.site_toolchains.value) catch oom();
        env.put(extend_toolchains_var, json) catch oom();
        exports.append(c.a, .{ extend_toolchains_var, json }) catch oom();
    }

    const fwd_filter = forwarderFilter(c, place(c, s), nonEmpty(env.get("EESSI_SOFTWARE_SUBDIR")));
    if (fwd_filter.add.len > 0) {
        env.put("EB_LOCAL_RPATH_FILTER_ADD", fwd_filter.add) catch oom();
        exports.append(c.a, .{ "EB_LOCAL_RPATH_FILTER_ADD", fwd_filter.add }) catch oom();
    }
    for (forward_policy_vars) |name| _ = env.swapRemove(name);
    if (forwardPolicy(c, s, place(c, s))) |fp| for (fp.pairs()) |kv| {
        env.put(kv[0], kv[1]) catch oom();
        exports.append(c.a, kv) catch oom();
    };
    _ = env.swapRemove("EB_LOCAL_RUN_TOOL");
    _ = env.swapRemove(extend.staged_rebuild_var);
    _ = env.swapRemove("EB_LOCAL_PLAN_CHECK");
    if (planCheckPath(c.a)) |exe| {
        env.put("EB_LOCAL_PLAN_CHECK", exe) catch oom();
    }

    if (env.get("EASYBUILD_SOURCEPATH") == null) {
        const install_root = env.get("EESSI_USER_INSTALL") orelse env.get("EESSI_PROJECT_INSTALL");
        if (install_root) |root| {
            if (root.len > 0) {
                const prefix = storage.canonical(c.a, root, c.cwd) catch oom();
                const sources = std.fs.path.join(c.a, &.{ prefix, ".eb-local", "sources" }) catch oom();
                env.put(extend_source_var, sources) catch oom();
                exports.append(c.a, .{ extend_source_var, sources }) catch oom();
            }
        }
    }
    return .{ .env = env, .exports = exports.items };
}

fn closureCtx(c: Ctx, s: config.Settings, cwd: []const u8) closure.RunCtx {
    const p = place(c, s);
    return .{
        .a = c.a,
        .env = c.env,
        .envp = c.envp,
        .cwd = cwd,
        .settings = s,
        .prefix = p.prefix,
        .is_project = p.project,
        .tool_version = version,
    };
}

/// How `closure publish` puts a module into a project.
const PublishRoute = enum { promote, @"staged-rebuild" };

/// The tree of the prefix that holds MODULE's modulefile, for `target` when given.
fn publishSourceTree(a: Allocator, prefix: []const u8, module: []const u8, target: ?[]const u8) ?closure_plan.TreeRef {
    const trees = closure_plan.discoverTrees(a, prefix) catch return null;
    for (trees) |t| {
        if (target) |want| if (!std.mem.eql(u8, t.target, want)) continue;
        const mf = str(a, "{s}/modules/all/{s}.lua", .{ t.abs_root, module });
        if (fsx.statAt(fsx.cwd, mf, true)) |st| {
            if (st.isReg()) return t;
        } else |_| {}
    }
    return null;
}

/// `eb-local closure publish MODULE --to PROJECT [-- RECIPE [eb options]]`:
/// promote the verified build from the owned prefix when the project lacks
/// MODULE for its CPU target, otherwise rebuild RECIPE beside the project's
/// live tree with eb-staged-rebuild and exchange the trees.
fn cmdClosurePublish(c: Ctx, s: config.Settings, rc: closure.RunCtx, args: []const []const u8) u8 {
    const a = c.a;
    const split = for (args, 0..) |x, i| {
        if (std.mem.eql(u8, x, "--")) break i;
    } else args.len;
    const head = args[0..split];
    const recipe_args: []const []const u8 = if (split < args.len) args[split + 1 ..] else &.{};

    var module: ?[]const u8 = null;
    var to_dir: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var json_out = false;
    var promote_args: std.ArrayList([]const u8) = .empty;
    var staged: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < head.len) : (i += 1) {
        const x = head[i];
        const value = struct {
            fn get(list: []const []const u8, at: *usize, name: []const u8) ?[]const u8 {
                const y = list[at.*];
                if (std.mem.startsWith(u8, y, name) and y.len > name.len and y[name.len] == '=') return y[name.len + 1 ..];
                if (!std.mem.eql(u8, y, name)) return null;
                if (at.* + 1 >= list.len) die("closure publish: {s} needs a value", .{name});
                at.* += 1;
                return list[at.*];
            }
        }.get;
        if (value(head, &i, "--to") orelse value(head, &i, "--project")) |v| {
            to_dir = v;
        } else if (value(head, &i, "--target")) |v| {
            target = v;
            promote_args.appendSlice(a, &.{ "--target", v }) catch oom();
        } else if (value(head, &i, "--mode")) |v| {
            promote_args.appendSlice(a, &.{ "--mode", v }) catch oom();
        } else if (value(head, &i, "--staged")) |v| {
            staged.append(a, v) catch oom();
        } else if (std.mem.eql(u8, x, "--no-elfcheck")) {
            promote_args.append(a, x) catch oom();
        } else if (std.mem.eql(u8, x, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, x, "-h") or std.mem.eql(u8, x, "--help")) {
            return closure.printActionUsage("publish");
        } else if (x.len > 0 and x[0] == '-') {
            die("closure publish: unknown option '{s}'", .{x});
        } else if (module == null) {
            module = x;
        } else die("closure publish takes one MODULE; '{s}' is a second", .{x});
    }
    const mod = module orelse die("closure publish needs MODULE, such as eOn/3.7.1-foss-2026.1", .{});
    const dst_raw = to_dir orelse die("closure publish needs --project / --to PROJECT_DIR", .{});
    const dst = storage.canonical(a, dst_raw, c.cwd) catch oom();

    const tree = publishSourceTree(a, rc.prefix, mod, target) orelse
        die("closure publish: {s} is not installed under {s}{s}{s}; build it there first", .{ mod, rc.prefix, if (target != null) " for " else "", target orelse "" });
    const live_mf = str(a, "{s}/{s}/modules/all/{s}.lua", .{ dst, tree.rel_root, mod });
    const published = if (fsx.statAt(fsx.cwd, live_mf, true)) |st| st.isReg() else |_| false;

    if (!published) {
        var pargs: std.ArrayList([]const u8) = .empty;
        pargs.appendSlice(a, &.{ "promote", mod, "--to", dst }) catch oom();
        pargs.appendSlice(a, promote_args.items) catch oom();
        if (json_out) pargs.append(a, "--json") catch oom();
        return closure.run(rc, pargs.items);
    }
    if (recipe_args.len == 0)
        die("closure publish: {s} is already published in {s}; give the recipe after -- to rebuild it there", .{ mod, dst });

    // EESSI-extend's project install selects the tree; eb-local checks that
    // the install path it sets is inside it before eb-staged-rebuild runs.
    var env = c.env.clone(a) catch oom();
    for ([_][]const u8{ "EESSI_USER_INSTALL", "EESSI_SITE_INSTALL", "EESSI_CVMFS_INSTALL" }) |v| _ = env.swapRemove(v);
    env.put("EESSI_PROJECT_INSTALL", dst) catch oom();
    if (target) |t| env.put("EESSI_SOFTWARE_SUBDIR_OVERRIDE", t) catch oom();
    var pc = c;
    pc.env = &env;
    pc.envp = envpOf(a, &env);
    refuseOutsideCvmfs(pc, s);
    var ext = extendEnvironment(pc, s);
    defer ext.deinit();
    const sel = extend.select(&ext.env) catch |e| switch (e) {
        error.TooMany => {
            cli.err("{s}", .{extend.tooMany(a, &ext.env) catch oom()});
            return 3;
        },
    };
    extend.apply(&ext.env);
    for (shell_startup) |name| _ = ext.env.swapRemove(name);
    ext.env.put(extend.staged_rebuild_var, "1") catch oom();
    var rebuild: std.ArrayList([]const u8) = .empty;
    rebuild.appendSlice(a, staged.items) catch oom();
    rebuild.append(a, "--") catch oom();
    rebuild.appendSlice(a, recipe_args) catch oom();
    // The project install's own umask would give the rebuilt tree that
    // mode's access, whatever the published tree has; eb-staged-rebuild
    // refuses a stage that changes what group and others may do.
    if (!namesUmask(recipe_args) and !namesPrepare(staged.items)) {
        const live_install = str(a, "{s}/{s}/software/{s}", .{ dst, tree.rel_root, mod });
        if (fsx.statAt(fsx.cwd, live_install, true)) |st| {
            if (st.isDir()) {
                const digits = umaskLike(st.perm());
                rebuild.append(a, str(a, "--umask={s}", .{digits[0..]})) catch oom();
                cli.err("eb-local: closure publish: the rebuild uses --umask={s}, the access of {s}\n", .{ digits[0..], live_install });
            }
        } else |_| {}
    }
    const argv = extend.commandLine(a, sel, s.extend_module.value, rebuild.items) catch oom();
    const status = stop(runAttached(a, argv, envpOf(a, &ext.env)));
    if (status != 0) return status;
    const live_tree = str(a, "{s}/{s}", .{ dst, tree.rel_root });
    if (json_out) {
        const Doc = struct {
            schema_version: u32 = jsonout.schema_version,
            kind: []const u8 = "closure-publish",
            route: []const u8,
            module: []const u8,
            tree: []const u8,
        };
        jsonout.emit(a, Doc{ .route = @tagName(PublishRoute.@"staged-rebuild"), .module = mod, .tree = live_tree });
    } else cli.out("rebuilt {s} in {s} with eb-staged-rebuild\n", .{ mod, live_tree });
    return 0;
}

/// The umask under which a new directory gets the group and other access
/// `mode` has: its owner digit is 0, since the owner builds.
fn umaskLike(mode: u32) [3]u8 {
    const m = ~mode & 0o077;
    return .{ '0', '0' + @as(u8, @intCast((m >> 3) & 7)), '0' + @as(u8, @intCast(m & 7)) };
}

/// Whether the eb options already set EasyBuild's umask.
fn namesUmask(eb_args: []const []const u8) bool {
    for (eb_args) |word| if (std.mem.eql(u8, word, "--umask") or std.mem.startsWith(u8, word, "--umask=")) return true;
    return false;
}

/// Whether the eb-staged-rebuild options name a program that sets the stage's access.
fn namesPrepare(staged: []const []const u8) bool {
    for (staged) |word| if (std.mem.eql(u8, word, "--prepare") or std.mem.startsWith(u8, word, "--prepare=")) return true;
    return false;
}

test "a rebuild takes the umask that gives the published tree's access" {
    try std.testing.expectEqualStrings("027", &umaskLike(0o2550));
    try std.testing.expectEqualStrings("022", &umaskLike(0o2555));
    try std.testing.expectEqualStrings("022", &umaskLike(0o755));
    try std.testing.expectEqualStrings("002", &umaskLike(0o2775));
    try std.testing.expectEqualStrings("077", &umaskLike(0o700));
    try std.testing.expect(namesUmask(&.{ "x.eb", "--umask=002" }));
    try std.testing.expect(namesUmask(&.{ "x.eb", "--umask", "002" }));
    try std.testing.expect(!namesUmask(&.{ "x.eb", "--robot=/r" }));
    try std.testing.expect(namesPrepare(&.{ "--verify", "--prepare", "/p" }));
    try std.testing.expect(namesPrepare(&.{"--prepare=/p"}));
    try std.testing.expect(!namesPrepare(&.{ "--verify", "--build-dir", "/b" }));
}

test "closure publish finds the tree that holds the module, for the target asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-publish-test.");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    for ([_][]const u8{ "x86_64/amd/zen2", "x86_64/amd/zen4" }) |t| {
        const dir = str(a, "{s}/versions/2026.06/software/linux/{s}/modules/all/eOn", .{ root, t });
        try common.atomic.makedirs(dir);
        try common.atomic.makedirs(str(a, "{s}/versions/2026.06/software/linux/{s}/software", .{ root, t }));
        if (std.mem.endsWith(u8, t, "zen2")) {
            const fd = try sys.openat(fsx.cwd, str(a, "{s}/3.7.1-foss-2026.1.lua", .{dir}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
            sys.close(fd);
        }
    }
    const found = publishSourceTree(a, root, "eOn/3.7.1-foss-2026.1", null).?;
    try std.testing.expectEqualStrings("x86_64/amd/zen2", found.target);
    try std.testing.expectEqualStrings("versions/2026.06/software/linux/x86_64/amd/zen2", found.rel_root);
    try std.testing.expect(publishSourceTree(a, root, "eOn/3.7.1-foss-2026.1", "x86_64/amd/zen4") == null);
    try std.testing.expect(publishSourceTree(a, root, "eOn/9.9", null) == null);
}

fn cmdExtend(c: Ctx, s: config.Settings, args: []const []const u8) u8 {
    refuseOutsideCvmfs(c, s);
    const eb_args = if (args.len > 0 and std.mem.eql(u8, args[0], "--")) args[1..] else args;
    var ext = extendEnvironment(c, s);
    defer ext.deinit();
    const sel = extend.select(&ext.env) catch |err| switch (err) {
        error.TooMany => {
            cli.err("{s}", .{extend.tooMany(c.a, &ext.env) catch oom()});
            return 3;
        },
    };
    extend.apply(&ext.env);
    for (shell_startup) |name| _ = ext.env.swapRemove(name);
    const argv = extend.commandLine(c.a, sel, s.extend_module.value, eb_args) catch oom();
    return stop(runAttached(c.a, argv, envpOf(c.a, &ext.env)));
}

/// eb-local eb runs the Zig launcher. The printed text is a shell replay of
/// that launcher: the configured environment exports and the launcher's
/// steps after a `set --` line with the arguments it would get.
/// Nothing runs and nothing is created.
fn explainExtend(c: Ctx, s: config.Settings, args: []const []const u8) u8 {
    refuseOutsideCvmfs(c, s);
    const a = c.a;
    const eb_args = if (args.len > 0 and std.mem.eql(u8, args[0], "--")) args[1..] else args;
    var ext = extendEnvironment(c, s);
    defer ext.deinit();
    const sel = extend.select(&ext.env) catch |err| switch (err) {
        error.TooMany => {
            cli.err("{s}", .{extend.tooMany(a, &ext.env) catch oom()});
            return 3;
        },
    };
    const argv = extend.commandLine(a, sel, s.extend_module.value, eb_args) catch oom();
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "# eb-local --explain eb: eb-local eb runs the Zig launcher. The printed text is a shell replay of that launcher, with its arguments. Nothing was run.\n") catch oom();
    const name = extend.variable(sel.mode);
    const val = ext.env.get(name).?;
    out.print(a, "# {s}={s} selects a {s} install; the process umask is {s}.\n", .{ name, qSingleLine(a, val), @tagName(sel.mode), sel.umask }) catch oom();
    if (ext.exports.len > 0 or ext.env.get("EB_LOCAL_PLAN_CHECK") != null) {
        out.appendSlice(a, "# The Zig launcher gets these environment variables:\n") catch oom();
        for (ext.exports) |kv| out.print(a, "export {s}={s}\n", .{ kv[0], q(a, kv[1]) }) catch oom();
        if (ext.env.get("EB_LOCAL_PLAN_CHECK")) |exe| out.print(a, "export EB_LOCAL_PLAN_CHECK={s}\n", .{q(a, exe)}) catch oom();
    }
    out.appendSlice(a, "# eb-local eb itself runs this program's Zig launcher. The shell replay below takes the same steps.\n#  ") catch oom();
    for (argv) |x| out.print(a, " {s}", .{qSingleLine(a, x)}) catch oom();
    const bash = (proc.which(a, "bash", c.env.get("PATH") orelse "/usr/bin:/bin") catch null) orelse "/bin/bash";
    out.print(a, "\n# The shell replay runs in a clean bash (no profile, no rc file):\n#   {s} --noprofile --norc -c \"$REPLAY\"", .{bash}) catch oom();
    out.print(a, " {s}", .{qSingleLine(a, "eb-local")}) catch oom();
    for (argv[2..]) |x| out.print(a, " {s}", .{qSingleLine(a, x)}) catch oom();
    out.appendSlice(a, "\n# where REPLAY is the shell replay after the next line.\nset --") catch oom();
    for (argv[2..]) |x| out.print(a, " {s}", .{qSingleLine(a, x)}) catch oom();
    out.append(a, '\n') catch oom();
    out.appendSlice(a, legacy_explain.extend_script) catch oom();
    out.append(a, '\n') catch oom();
    return if (emit(out.items)) 0 else 1;
}

test "extendEnvironment always populates the selected install variable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // No install variable in caller env -> configured user prefix is added.
    {
        var map: std.process.Environ.Map = .init(a);
        try map.put("HOME", "/home/alice");
        const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(a, &map), .cwd = "/" };
        var s: config.Settings = .{};
        s.prefix = .{ .value = "/srv/user-prefix", .from = "test" };
        var ext = extendEnvironment(c, s);
        defer ext.deinit();
        const sel = try extend.select(&ext.env);
        try std.testing.expectEqual(extend.Mode.user, sel.mode);
        try std.testing.expectEqualStrings("/srv/user-prefix", ext.env.get(extend.variable(sel.mode)).?);
        try std.testing.expectEqual(@as(usize, 2), ext.exports.len);
        try std.testing.expectEqualStrings("EESSI_USER_INSTALL", ext.exports[0][0]);
        try std.testing.expectEqualStrings("/srv/user-prefix", ext.exports[0][1]);
        try std.testing.expectEqualStrings(extend_source_var, ext.exports[1][0]);
        try std.testing.expectEqualStrings("/srv/user-prefix/.eb-local/sources", ext.exports[1][1]);
    }

    // Configured project -> EESSI_PROJECT_INSTALL is added.
    {
        var cwd_buf: [sys.path_max]u8 = undefined;
        const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
        const proj = try testscratch.dir(a, "extend-env-project");
        defer storage.removeTree(a, proj) catch {};
        var zb: [sys.path_max:0]u8 = undefined;
        const zp = try sys.z(&zb, proj);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(linux.AT.FDCWD, zp.ptr, 0o2770)));

        var map: std.process.Environ.Map = .init(a);
        try map.put("HOME", "/home/alice");
        const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(a, &map), .cwd = cwd };
        var s: config.Settings = .{};
        s.project = .{ .value = proj, .from = "test" };
        var ext = extendEnvironment(c, s);
        defer ext.deinit();
        const sel = try extend.select(&ext.env);
        try std.testing.expectEqual(extend.Mode.project, sel.mode);
        try std.testing.expectEqualStrings(proj, ext.env.get(extend.variable(sel.mode)).?);
        try std.testing.expectEqual(@as(usize, 2), ext.exports.len);
        try std.testing.expectEqualStrings("EESSI_PROJECT_INSTALL", ext.exports[0][0]);
        try std.testing.expectEqualStrings(proj, ext.exports[0][1]);
        try std.testing.expectEqualStrings(extend_source_var, ext.exports[1][0]);
    }

    // Explicit install variable (even empty) -> preserved as the selected variable without re-exporting.
    {
        var map: std.process.Environ.Map = .init(a);
        try map.put("HOME", "/home/alice");
        try map.put("EESSI_SITE_INSTALL", "");
        const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(a, &map), .cwd = "/" };
        const s: config.Settings = .{};
        var ext = extendEnvironment(c, s);
        defer ext.deinit();
        const sel = try extend.select(&ext.env);
        try std.testing.expectEqual(extend.Mode.site, sel.mode);
        try std.testing.expectEqualStrings("", ext.env.get(extend.variable(sel.mode)).?);
        try std.testing.expectEqual(@as(usize, 0), ext.exports.len);
    }
}

test "a build has the process umask eb-local eb has for the same install" {
    for ([_]Place{ .{ .prefix = "/x", .project = false }, .{ .prefix = "/x", .project = true } }) |p| {
        var env = std.process.Environ.Map.init(std.testing.allocator);
        defer env.deinit();
        const install = configuredInstall(p);
        try env.put(install.variable(), install.prefix);
        const sel = try extend.select(&env);
        try std.testing.expectEqual(try std.fmt.parseInt(u32, sel.umask, 8), buildUmask(p));
    }
}

test "eb is the EESSI-extend command" {
    try std.testing.expectEqual(Command.eb, subcommand("eb").?);
    try std.testing.expect(subcommand("build") == null);
    try std.testing.expect(subcommand("env") != null);
}

test "the replay line repeats the options that selected this environment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: config.Settings = .{};
    s.profile = "gpu";
    s.project = .{ .value = "/proj/my group" };
    const g: Global = .{ .config_file = "/etc/x.toml", .buildenv = "buildenv/lfoss" };
    try std.testing.expectEqualStrings("--config /etc/x.toml --profile gpu --project '/proj/my group' dev --buildenv buildenv/lfoss FFTW/1", replay(a, "dev", s, g, "/proj/my group", &.{"FFTW/1"}));
    try std.testing.expectEqualStrings("env", replay(a, "env", .{}, .{}, "/home/u/.local/eessi", &.{}));
}

test "a signal that killed the child kills this process, and an ignored one does not" {
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.TestUnexpectedResult;
    if (pid == 0) {
        _ = stop(.{ .signal = .TERM });
        linux.exit_group(42);
    }
    var raw: i32 = 0;
    while (true) {
        const wr = linux.wait4(@intCast(pid), &raw, 0, null);
        switch (linux.errno(wr)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.TestUnexpectedResult,
        }
    }
    const status: u32 = @bitCast(raw);
    try std.testing.expect(linux.W.IFSIGNALED(status));
    try std.testing.expectEqual(linux.SIG.TERM, linux.W.TERMSIG(status));

    const pid2: isize = @bitCast(linux.fork());
    if (pid2 < 0) return error.TestUnexpectedResult;
    if (pid2 == 0) {
        const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
        _ = linux.sigaction(.HUP, &ign, null);
        const code = stop(.{ .signal = .HUP });
        linux.exit_group(code);
    }
    raw = 0;
    while (true) {
        const wr = linux.wait4(@intCast(pid2), &raw, 0, null);
        switch (linux.errno(wr)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.TestUnexpectedResult,
        }
    }
    const status2: u32 = @bitCast(raw);
    try std.testing.expect(linux.W.IFEXITED(status2));
    try std.testing.expectEqual(@as(u8, 129), linux.W.EXITSTATUS(status2));
}

test "Guard.run does not launch child when a guarded signal already arrived" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try testscratch.dir(a, "guard-prefork");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const marker = try std.fs.path.join(a, &.{ root, "ran" });

    for ([_]linux.SIG{ .TERM, .INT }) |sig| {
        const guard = Guard.hold();
        defer guard.release();
        _ = linux.kill(linux.getpid(), sig);
        const no_env: proc.Envp = &[_:null]?[*:0]const u8{};
        const cmd = try std.fmt.allocPrint(a, "echo ran > '{s}'", .{marker});
        const ran = guard.run(a, &.{ "/bin/sh", "-c", cmd }, no_env) catch return error.TestUnexpectedResult;
        switch (ran) {
            .signal => |got| try std.testing.expectEqual(sig, got),
            .exit, .unreaped => return error.TestUnexpectedResult,
        }
        try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, marker, false));
    }
}

test "settleGroup wakes on SIGCHLD without leaking descriptors" {
    const fds_before = try testSelfFdCount();
    var prev_subreaper: c_int = 0;
    try std.testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.prctl(@backingInt(linux.PR.GET_CHILD_SUBREAPER), @intFromPtr(&prev_subreaper), 0, 0, 0)),
    );
    if (prev_subreaper == 0) {
        try std.testing.expectEqual(
            linux.E.SUCCESS,
            linux.errno(linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0)),
        );
    }
    defer if (prev_subreaper == 0) {
        _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 0, 0, 0, 0);
    };

    var sync_fds: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&sync_fds, .{ .CLOEXEC = true })));
    var gate_fds: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&gate_fds, .{ .CLOEXEC = true })));
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.TestUnexpectedResult;
    if (pid == 0) {
        _ = linux.setpgid(0, 0);
        const grand: isize = @bitCast(linux.fork());
        if (grand == 0) {
            sys.close(sync_fds[0]);
            sys.close(sync_fds[1]);
            sys.close(gate_fds[1]);
            var pfd = [1]linux.pollfd{.{ .fd = gate_fds[0], .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&pfd, 1, 2000);
            sys.close(gate_fds[0]);
            linux.exit_group(0);
        }
        sys.close(gate_fds[0]);
        sys.close(gate_fds[1]);
        sys.close(sync_fds[0]);
        _ = linux.write(sync_fds[1], "1", 1);
        sys.close(sync_fds[1]);
        linux.exit_group(15);
    }
    _ = linux.setpgid(@intCast(pid), @intCast(pid));
    sys.close(gate_fds[0]);
    sys.close(sync_fds[1]);
    var one: [1]u8 = undefined;
    _ = linux.read(sync_fds[0], &one, 1);
    sys.close(sync_fds[0]);

    var raw: i32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid), &raw, 0, null)) == .INTR) {}

    var entered_fds: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&entered_fds, .{ .CLOEXEC = true })));
    settle_entered_fd = entered_fds[1];
    defer settle_entered_fd = -1;

    const ReleaseCtx = struct {
        entered_r: i32,
        gate_w: sys.fd_t,
        fn run(ctx: @This()) void {
            var pfd = [1]linux.pollfd{.{ .fd = ctx.entered_r, .events = linux.POLL.IN, .revents = 0 }};
            const prc = linux.poll(&pfd, 1, 2000);
            if (linux.errno(prc) == .SUCCESS and pfd[0].revents & linux.POLL.IN != 0) {
                var byte: [1]u8 = undefined;
                _ = linux.read(ctx.entered_r, &byte, 1);
            }
            sys.close(ctx.entered_r);
            sys.close(ctx.gate_w);
        }
    };
    const releaser = try std.Thread.spawn(.{}, ReleaseCtx.run, .{ReleaseCtx{
        .entered_r = entered_fds[0],
        .gate_w = gate_fds[1],
    }});

    const t0 = monotonicMs();
    try std.testing.expectEqual(GroupEnd.drained, settleGroup(@intCast(pid)));
    const elapsed = monotonicMs() - t0;
    releaser.join();
    sys.close(entered_fds[1]);
    try std.testing.expect(!proc.groupAlive(@intCast(pid)));
    try std.testing.expect(elapsed < 2000);
    try std.testing.expectEqual(fds_before, try testSelfFdCount());
}

test "settleGroup waits while wait4 reports a child the scan missed" {
    if (comptime !build_options.test_ops) return;

    var entered: [2]i32 = undefined;
    var wake: [2]i32 = undefined;
    var done: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&entered, .{ .CLOEXEC = true })));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&wake, .{ .CLOEXEC = true })));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&done, .{ .CLOEXEC = true })));
    defer {
        sys.close(entered[0]);
        sys.close(entered[1]);
        sys.close(wake[0]);
        sys.close(wake[1]);
        sys.close(done[0]);
        sys.close(done[1]);
    }

    var phase = std.atomic.Value(u8).init(0);
    var probe = SettleProbe{
        .phase = &phase,
        .entered = entered[1],
        .wake = wake[0],
    };
    settle_probe = &probe;
    defer settle_probe = null;

    const Runner = struct {
        done_fd: i32,
        fn run(ctx: @This()) void {
            const end = settleGroup(2147483646);
            _ = linux.write(ctx.done_fd, if (end == .drained) "d" else "x", 1);
        }
    };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{Runner{ .done_fd = done[1] }});
    defer {
        // A failed assertion must still release the wait, or join blocks.
        phase.store(1, .release);
        _ = linux.write(wake[1], "w", 1);
        thread.join();
    }

    var pfds = [2]linux.pollfd{
        .{ .fd = entered[0], .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = done[0], .events = linux.POLL.IN, .revents = 0 },
    };
    while (true) {
        const rc = linux.poll(&pfds, 2, -1);
        if (linux.errno(rc) == .INTR) continue;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        break;
    }
    const entered_ready = pfds[0].revents & linux.POLL.IN != 0;
    const done_ready = pfds[1].revents & linux.POLL.IN != 0;
    try std.testing.expect(entered_ready);
    try std.testing.expect(!done_ready);

    phase.store(1, .release);
    _ = linux.write(wake[1], "w", 1);
    var byte: [1]u8 = undefined;
    while (true) {
        const n = linux.read(done[0], &byte, 1);
        if (linux.errno(n) == .INTR) continue;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(n));
        try std.testing.expectEqual(@as(usize, 1), n);
        try std.testing.expectEqual(@as(u8, 'd'), byte[0]);
        break;
    }
}

fn waitErrno(e: linux.E) usize {
    return @bitCast(-@as(isize, @backingInt(e)));
}

test "only ECHILD means a process group has no child" {
    switch (readWait(waitErrno(.CHILD))) {
        .reap => |r| try std.testing.expect(r == .empty),
        .retry => return error.TestUnexpectedResult,
    }
    switch (readWait(waitErrno(.INTR))) {
        .retry => {},
        .reap => return error.TestUnexpectedResult,
    }
    switch (readWait(waitErrno(.IO))) {
        .reap => |r| switch (r) {
            .unknown => |err| try std.testing.expectEqual(linux.E.IO, err),
            else => return error.TestUnexpectedResult,
        },
        .retry => return error.TestUnexpectedResult,
    }
    switch (readWait(0)) {
        .reap => |r| try std.testing.expect(r == .live),
        .retry => return error.TestUnexpectedResult,
    }
    switch (readWait(42)) {
        .retry => {},
        .reap => return error.TestUnexpectedResult,
    }
}

const ScriptedEnd = struct {
    done_fd: i32,
    end: *std.atomic.Value(u8),
    fn run(ctx: @This()) void {
        const got = settleGroup(2147483646);
        ctx.end.store(if (got == .drained) 0 else 1, .release);
        _ = linux.write(ctx.done_fd, "d", 1);
    }
};

fn readReady(fd: i32, timeout_ms: i32) !usize {
    var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const rc = linux.poll(&pfd, 1, timeout_ms);
        if (linux.errno(rc) == .INTR) continue;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        return rc;
    }
}

test "settleGroup keeps killing until the scripted reap is empty" {
    if (comptime !build_options.test_ops) return;

    var entered: [2]i32 = undefined;
    var wake: [2]i32 = undefined;
    var done: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&entered, .{ .CLOEXEC = true })));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&wake, .{ .CLOEXEC = true })));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&done, .{ .CLOEXEC = true })));
    defer {
        sys.close(entered[0]);
        sys.close(entered[1]);
        sys.close(wake[0]);
        sys.close(wake[1]);
        sys.close(done[0]);
        sys.close(done[1]);
    }

    // Post-kill wait4 stays live twice, then ECHILD. The first live result
    // blocks in the probe so the test can see that settleGroup has not
    // returned and has not stopped signalling.
    const script = [_]ProbeStep{ .live, .live, .empty };
    var phase = std.atomic.Value(u8).init(0);
    var end = std.atomic.Value(u8).init(255);
    var probe = SettleProbe{
        .phase = &phase,
        .entered = entered[1],
        .wake = wake[0],
        .hold = false,
        .force_kill = true,
        .script = &script,
        .barrier_at = 1,
    };
    settle_probe = &probe;
    defer settle_probe = null;
    const thread = try std.Thread.spawn(.{}, ScriptedEnd.run, .{ScriptedEnd{ .done_fd = done[1], .end = &end }});
    defer {
        probe.release.store(1, .release);
        _ = linux.write(wake[1], "w", 1);
        thread.join();
    }

    try std.testing.expectEqual(@as(usize, 1), try readReady(entered[0], 5000));
    try std.testing.expectEqual(@as(usize, 0), try readReady(done[0], 0));
    try std.testing.expectEqual(@as(u32, 1), probe.kills.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), probe.script_i.load(.acquire));

    probe.release.store(1, .release);
    _ = linux.write(wake[1], "w", 1);
    try std.testing.expectEqual(@as(usize, 1), try readReady(done[0], 5000));
    try std.testing.expectEqual(@as(u8, 0), end.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), probe.kills.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), probe.script_i.load(.acquire));
}

test "settleGroup signals a member forked after SIGKILL" {
    if (comptime !build_options.test_ops) return;

    var entered: [2]i32 = undefined;
    var wake: [2]i32 = undefined;
    var done: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&entered, .{ .CLOEXEC = true })));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&wake, .{ .CLOEXEC = true })));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&done, .{ .CLOEXEC = true })));
    defer {
        sys.close(entered[0]);
        sys.close(entered[1]);
        sys.close(wake[0]);
        sys.close(wake[1]);
        sys.close(done[0]);
        sys.close(done[1]);
    }

    // The script would go live, then empty. At the barrier the test arms a
    // late fork, which turns that empty into one more live result. The group
    // must be signalled again after that result and only then reach ECHILD.
    const script = [_]ProbeStep{ .live, .empty };
    var phase = std.atomic.Value(u8).init(0);
    var end = std.atomic.Value(u8).init(255);
    var probe = SettleProbe{
        .phase = &phase,
        .entered = entered[1],
        .wake = wake[0],
        .hold = false,
        .force_kill = true,
        .script = &script,
        .barrier_at = 1,
    };
    settle_probe = &probe;
    defer settle_probe = null;
    const thread = try std.Thread.spawn(.{}, ScriptedEnd.run, .{ScriptedEnd{ .done_fd = done[1], .end = &end }});
    defer {
        probe.release.store(1, .release);
        _ = linux.write(wake[1], "w", 1);
        thread.join();
    }

    try std.testing.expectEqual(@as(usize, 1), try readReady(entered[0], 5000));
    try std.testing.expectEqual(@as(usize, 0), try readReady(done[0], 0));
    const kills_before = probe.kills.load(.acquire);
    try std.testing.expectEqual(@as(u32, 1), kills_before);
    probe.late.store(1, .release);

    probe.release.store(1, .release);
    _ = linux.write(wake[1], "w", 1);
    try std.testing.expectEqual(@as(usize, 1), try readReady(done[0], 5000));
    try std.testing.expectEqual(@as(u8, 0), end.load(.acquire));
    try std.testing.expectEqual(@as(u8, 2), probe.late.load(.acquire));
    const at_fork = probe.kills_at_fork.load(.acquire);
    const kills = probe.kills.load(.acquire);
    try std.testing.expect(at_fork > kills_before);
    try std.testing.expect(kills > at_fork);
    try std.testing.expectEqual(@as(u32, 3), kills);
}

test "settleGroup retries an unexpected reap error until ECHILD" {
    if (comptime !build_options.test_ops) return;

    const script = [_]ProbeStep{ .unknown, .unknown, .empty };
    var phase = std.atomic.Value(u8).init(0);
    var probe = SettleProbe{
        .phase = &phase,
        .entered = -1,
        .wake = -1,
        .hold = false,
        .force_kill = true,
        .script = &script,
    };
    settle_probe = &probe;
    defer settle_probe = null;

    try std.testing.expectEqual(GroupEnd.drained, settleGroup(2147483646));
    try std.testing.expectEqual(@as(u32, 3), probe.kills.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), probe.script_i.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), probe.reported.load(.acquire));
}

test "settleGroup returns at the kill deadline while a member stays unreaped" {
    if (comptime !build_options.test_ops) return;

    // phase stays 0, so wait4 keeps reporting a live member. SIGKILL
    // does not clear that answer. The call must return timed_out at the
    // deadline, which is not a drained group, and must not block in wait4.
    var phase = std.atomic.Value(u8).init(0);
    var probe = SettleProbe{
        .phase = &phase,
        .entered = -1,
        .wake = -1,
        .hold = false,
    };
    settle_probe = &probe;
    defer settle_probe = null;

    const fds_before = try testSelfFdCount();
    const t0 = monotonicMs();
    const end = settleGroup(2147483646);
    const elapsed = monotonicMs() - t0;

    const lower = group_settle_grace_ms + group_kill_reap_ms;
    try std.testing.expectEqual(GroupEnd.timed_out, end);
    try std.testing.expectEqual(@as(u32, 1), probe.timeouts.load(.acquire));
    try std.testing.expect(elapsed + 30 >= lower);
    try std.testing.expect(elapsed < lower + 2000);
    try std.testing.expectEqual(fds_before, try testSelfFdCount());
}

test "settleGroup bounds an EINTR storm and a reaped-pid storm" {
    if (comptime !build_options.test_ops) return;

    // Each step repeats. The injected clock stands still during a pass
    // and jumps forward in `pauseUntil`, so a pass runs to the cap and
    // the deadline is what ends the call.
    const steps = [_]ProbeStep{ .eintr, .reaped };
    for (steps) |step| {
        var clock = std.atomic.Value(i64).init(0);
        const script = [_]ProbeStep{step};
        var phase = std.atomic.Value(u8).init(0);
        var probe = SettleProbe{
            .phase = &phase,
            .entered = -1,
            .wake = -1,
            .hold = false,
            .grace_ms = 30,
            .kill_ms = 30,
            .script = &script,
            .script_from_start = true,
            .clock = &clock,
        };
        settle_probe = &probe;
        defer settle_probe = null;

        const end = settleGroup(2147483646);

        try std.testing.expectEqual(GroupEnd.timed_out, end);
        const waits = probe.wait_calls.load(.acquire);
        const passes = probe.passes.load(.acquire);
        const most = probe.max_pass_waits.load(.acquire);
        try std.testing.expect(passes > 1);
        try std.testing.expect(most <= reap_pass_cap);
        try std.testing.expectEqual(reap_pass_cap, most);
        // The deadline is already due on the last pass, so that pass
        // stops after one `EINTR` or reaped pid instead of filling the cap.
        try std.testing.expectEqual(@as(u32, 1), probe.last_pass_waits.load(.acquire));
        try std.testing.expect(waits <= passes * reap_pass_cap);
        try std.testing.expect(waits > reap_pass_cap);
        try std.testing.expect(clock.load(.acquire) >= probe.grace_ms + probe.kill_ms);
        try std.testing.expectEqual(@as(u32, 1), probe.timeouts.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), probe.reported.load(.acquire));
    }
}

test "graceDeadline keeps the full budget when the wait is armed" {
    const budget = group_settle_grace_ms;
    const armed: i64 = 400;
    try std.testing.expectEqual(armed + budget, graceDeadline(armed, budget));
    try std.testing.expect(armed < graceDeadline(armed, budget));
    try std.testing.expect(armed + budget - 1 < graceDeadline(armed, budget));
    try std.testing.expectEqual(false, armed + budget < graceDeadline(armed, budget));
}

test "classification time is outside the cooperative grace" {
    if (comptime !build_options.test_ops) return;

    var clock = std.atomic.Value(i64).init(0);
    const script = [_]ProbeStep{.eintr};
    var phase = std.atomic.Value(u8).init(0);
    var probe = SettleProbe{
        .phase = &phase,
        .entered = -1,
        .wake = -1,
        .hold = false,
        .grace_ms = 500,
        .kill_ms = 20,
        .script = &script,
        .script_from_start = true,
        .open_cost_ms = 400,
        .clock = &clock,
    };
    settle_probe = &probe;
    defer settle_probe = null;

    const end = settleGroup(2147483646);
    try std.testing.expectEqual(GroupEnd.timed_out, end);
    try std.testing.expectEqual(@as(i64, 920), clock.load(.acquire));
}

fn testZombieParent(pid: linux.pid_t) ?linux.pid_t {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
    const fd = sys.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0) catch return null;
    defer sys.close(fd);
    var buf: [512]u8 = undefined;
    const got = sys.read(fd, &buf) catch return null;
    const stat = buf[0..got];
    const close_paren = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close_paren + 1 ..], ' ');
    const state = fields.next() orelse return null;
    if (state[0] != 'Z' and state[0] != 'X') return null;
    return std.fmt.parseInt(linux.pid_t, fields.next() orelse return null, 10) catch null;
}

/// `wait4` on that grandchild returns `ECHILD`.
fn reapForeignZombieScenario() u8 {
    var prev_subreaper: c_int = 0;
    if (linux.errno(linux.prctl(@backingInt(linux.PR.GET_CHILD_SUBREAPER), @intFromPtr(&prev_subreaper), 0, 0, 0)) != .SUCCESS) return 11;
    if (prev_subreaper == 0) {
        if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0)) != .SUCCESS) return 12;
    }
    defer if (prev_subreaper == 0) {
        _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 0, 0, 0, 0);
    };

    var ready: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return 13;
    var hold: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&hold, .{ .CLOEXEC = true })) != .SUCCESS) return 14;

    const leader: isize = @bitCast(linux.fork());
    if (leader < 0) return 15;
    if (leader == 0) {
        _ = linux.setpgid(0, 0);
        const worker: isize = @bitCast(linux.fork());
        if (worker < 0) linux.exit_group(16);
        if (worker == 0) {
            sys.close(ready[0]);
            sys.close(hold[1]);
            const grand: isize = @bitCast(linux.fork());
            if (grand < 0) linux.exit_group(17);
            if (grand == 0) {
                sys.close(ready[1]);
                sys.close(hold[0]);
                linux.exit_group(0);
            }
            var info: linux.siginfo_t = undefined;
            var saw_grand = false;
            var spins: u32 = 0;
            while (spins < 2000) : (spins += 1) {
                const rc = linux.waitid(.PID, @intCast(grand), &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
                if (linux.errno(rc) == .INTR) continue;
                if (linux.errno(rc) == .SUCCESS and info.fields.common.first.piduid.pid != 0) {
                    saw_grand = true;
                    break;
                }
                var ts: linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                _ = linux.nanosleep(&ts, &ts);
            }
            if (!saw_grand) linux.exit_group(25);
            var pid_buf: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&pid_buf, "{d} {d}\n", .{ linux.getpid(), grand }) catch linux.exit_group(18);
            _ = linux.write(ready[1], text.ptr, text.len);
            sys.close(ready[1]);
            var pfd = [1]linux.pollfd{.{ .fd = hold[0], .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&pfd, 1, 20000);
            sys.close(hold[0]);
            linux.exit_group(0);
        }
        sys.close(ready[0]);
        sys.close(ready[1]);
        sys.close(hold[0]);
        sys.close(hold[1]);
        linux.exit_group(0);
    }

    const pgid: linux.pid_t = @intCast(leader);
    defer {
        _ = linux.kill(pgid, .KILL);
        _ = linux.kill(-pgid, .KILL);
        var status: i32 = 0;
        var quiet: u32 = 0;
        while (quiet < 50) {
            const rc = linux.wait4(-1, &status, linux.W.NOHANG, null);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) quiet += 1 else quiet = 0;
                },
                .INTR => {},
                else => quiet += 1,
            }
            if (quiet != 0) {
                var ts: linux.timespec = .{ .sec = 0, .nsec = 10_000_000 };
                _ = linux.nanosleep(&ts, &ts);
            }
        }
    }
    _ = linux.setpgid(pgid, pgid);
    sys.close(ready[1]);
    sys.close(hold[0]);
    defer sys.close(ready[0]);
    defer sys.close(hold[1]);

    var pfd = [1]linux.pollfd{.{ .fd = ready[0], .events = linux.POLL.IN, .revents = 0 }};
    const got = linux.poll(&pfd, 1, 2000);
    if (linux.errno(got) != .SUCCESS or got == 0) return 19;
    var msg: [64]u8 = undefined;
    const n = linux.read(ready[0], &msg, msg.len);
    if (linux.errno(n) != .SUCCESS or n == 0) return 20;
    const line = std.mem.sliceTo(msg[0..n], '\n');
    var ids = std.mem.tokenizeScalar(u8, line, ' ');
    const worker = std.fmt.parseInt(linux.pid_t, ids.next() orelse return 21, 10) catch return 21;
    const grand = std.fmt.parseInt(linux.pid_t, ids.next() orelse return 21, 10) catch return 21;
    if ((testZombieParent(grand) orelse return 26) != worker) return 26;

    var info: linux.siginfo_t = undefined;
    const wrc = linux.waitid(.PID, pgid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
    if (linux.errno(wrc) != .SUCCESS) return 23;

    held_leader = pgid;
    defer held_leader = 0;
    var raw: i32 = 0;
    const read = reapBesideLeader(pgid, &raw);
    return switch (read) {
        .reap => |r| if (r == .live) 0 else 24,
        .retry => 24,
    };
}

test "reapBesideLeader stays live while a grandchild is a zombie" {
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.TestUnexpectedResult;
    if (pid == 0) linux.exit_group(reapForeignZombieScenario());
    var raw: i32 = 0;
    while (true) {
        const rc = linux.wait4(@intCast(pid), &raw, 0, null);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.TestUnexpectedResult,
        }
    }
    const status: u32 = @bitCast(raw);
    try std.testing.expect(linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(status));
}

test "shell quoting reads back as the same word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shellQuote = common.pytext.shellQuote;
    try std.testing.expectEqualStrings("EESSI/2026.06", try shellQuote(a, "EESSI/2026.06"));
    try std.testing.expectEqualStrings("/home/u/eessi", try shellQuote(a, "/home/u/eessi"));
    try std.testing.expectEqualStrings("'owned space'", try shellQuote(a, "owned space"));
    try std.testing.expectEqualStrings("'a'\"'\"'b $(x)'", try shellQuote(a, "a'b $(x)"));
    try std.testing.expectEqualStrings("''", try shellQuote(a, ""));
}

test "siteConfigCandidates checks checkout root and symlink invoke dir" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = siteConfigCandidates(a, "/opt/eb-local/bin", null);
    try std.testing.expectEqual(@as(usize, 4), installed.len);
    try std.testing.expectEqualStrings("/opt/eb-local/bin/config.toml", installed[0]);
    try std.testing.expectEqualStrings("/etc/eb-local/config.toml", installed[1]);
    try std.testing.expectEqualStrings("/opt/eb-local/bin/eb-local.conf", installed[2]);
    try std.testing.expectEqualStrings("/etc/eb-local.conf", installed[3]);

    const symlinked = siteConfigCandidates(a, "/home/u/.local/opt/eb-local-3.6/bin", "/home/u/.local/bin");
    try std.testing.expectEqual(@as(usize, 6), symlinked.len);
    try std.testing.expectEqualStrings("/home/u/.local/opt/eb-local-3.6/bin/config.toml", symlinked[0]);
    try std.testing.expectEqualStrings("/home/u/.local/bin/config.toml", symlinked[1]);
    try std.testing.expectEqualStrings("/etc/eb-local/config.toml", symlinked[2]);
    try std.testing.expectEqualStrings("/home/u/.local/opt/eb-local-3.6/bin/eb-local.conf", symlinked[3]);
    try std.testing.expectEqualStrings("/home/u/.local/bin/eb-local.conf", symlinked[4]);
    try std.testing.expectEqualStrings("/etc/eb-local.conf", symlinked[5]);

    const same_dir = siteConfigCandidates(a, "/opt/eb-local/bin", "/opt/eb-local/bin");
    try std.testing.expectEqual(@as(usize, 4), same_dir.len);

    const checkout = siteConfigCandidates(a, "/work/eb-local/zig-out/bin", null);
    try std.testing.expectEqual(@as(usize, 6), checkout.len);
    try std.testing.expectEqualStrings("/work/eb-local/zig-out/bin/config.toml", checkout[0]);
    try std.testing.expectEqualStrings("/work/eb-local/config.toml", checkout[1]);
    try std.testing.expectEqualStrings("/etc/eb-local/config.toml", checkout[2]);
    try std.testing.expectEqualStrings("/work/eb-local/zig-out/bin/eb-local.conf", checkout[3]);
    try std.testing.expectEqualStrings("/work/eb-local/eb-local.conf", checkout[4]);
    try std.testing.expectEqualStrings("/etc/eb-local.conf", checkout[5]);
}

test "installedSince leaves an accelerator overlay unseen" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = try std.fmt.allocPrint(a, "/tmp/eb-local-since-{d}", .{linux.getpid()});
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, prefix) catch {};
    const cpu = try std.fs.path.join(a, &.{ prefix, "versions", "2026.06", "software", "linux", "x86_64", "amd", "zen4" });
    const accel = try std.fs.path.join(a, &.{ cpu, "accel", "nvidia", "cc90" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try std.fs.path.join(a, &.{ cpu, "software", "GSL", "2.8" }));
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try std.fs.path.join(a, &.{ cpu, "modules" }));
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try std.fs.path.join(a, &.{ accel, "software", "CUDA", "12.0" }));
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try std.fs.path.join(a, &.{ accel, "modules" }));
    var map: std.process.Environ.Map = .init(a);
    const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(a, &map), .cwd = prefix };
    const cpu_got = installedSince(c, prefix, "x86_64/amd/zen4", 0);
    try std.testing.expectEqual(@as(usize, 1), cpu_got.len);
    const accel_got = installedSince(c, prefix, "x86_64/amd/zen4/accel/nvidia/cc90", 0);
    try std.testing.expectEqual(@as(usize, 0), accel_got.len);
}

test "command directory walks borrow one buffer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-main-walk-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const writeFile = struct {
        fn go(path: []const u8, text: []const u8) !void {
            if (std.fs.path.dirname(path)) |dir| try common.atomic.makedirs(dir);
            const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
            defer sys.close(fd);
            try sys.writeAll(fd, text);
        }
    }.go;

    const target = "x86_64/amd/zen4";
    const zen = try std.fmt.allocPrint(setup, "{s}/versions/2026.06/software/linux/{s}", .{ root, target });
    try writeFile(try std.fmt.allocPrint(setup, "{s}/software/Foo/1.0/keep", .{zen}), "k");
    try writeFile(try std.fmt.allocPrint(setup, "{s}/software/Foo/2.0/keep", .{zen}), "k2");
    try writeFile(try std.fmt.allocPrint(setup, "{s}/software/Baz/3.0/keep", .{zen}), "b");
    try common.atomic.makedirs(try std.fmt.allocPrint(setup, "{s}/software/.hidden/1.0", .{zen}));
    try writeFile(try std.fmt.allocPrint(setup, "{s}/modules/all/Foo/1.0.lua", .{zen}), "-- foo\n");
    try writeFile(try std.fmt.allocPrint(setup, "{s}/modules/all/Foo/2.0.lua", .{zen}), "-- foo2\n");
    try writeFile(try std.fmt.allocPrint(setup, "{s}/modules/all/Bar/1.0.lua", .{zen}), "depends_on(\"Foo/1.0\")\n");
    try common.atomic.makedirs(try std.fmt.allocPrint(setup, "{s}/modules/compiler", .{zen}));
    const also = try std.fmt.allocPrint(setup, "{s}/versions/2026.06/also", .{root});
    try common.atomic.makedirs(try std.fmt.allocPrint(setup, "{s}/software", .{also}));
    try common.atomic.makedirs(try std.fmt.allocPrint(setup, "{s}/modules", .{also}));
    try writeFile(try std.fs.path.join(setup, &.{ root, "ld", "etc", "ld.so.conf" }), "include ld.so.conf.d/*.conf\n");
    try writeFile(try std.fs.path.join(setup, &.{ root, "ld", "etc", "ld.so.conf.d", "extra.conf" }), "/opt/custom-walk-lib\n");
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, "elfs", "sub" }));
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, "elfs", "other" }));
    try writeFile(try std.fs.path.join(setup, &.{ root, "clean", "file.txt" }), "c");
    try writeFile(try std.fs.path.join(setup, &.{ root, "clean", "other.txt" }), "o");
    try writeFile(try std.fs.path.join(setup, &.{ root, "clean", "sub", "file.txt" }), "s");
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, "empties", "sub" }));
    try writeFile(try std.fs.path.join(setup, &.{ root, "origin", "note.txt" }), "hello");
    try writeFile(try std.fs.path.join(setup, &.{ root, "origin", "nest", "more.txt" }), "m");
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, "modes", "child", "leaf" }));
    const ws = try std.fs.path.join(setup, &.{ root, "workspace" });
    try common.atomic.makedirs(ws);
    const uid = linux.getuid();
    const reg = try std.fmt.allocPrint(setup, "{s}/wsreg/.eb-local/workspace-roots-{d}", .{ root, uid });
    try common.atomic.makedirs(reg);
    const entry = try std.fs.path.join(setup, &.{ reg, "entry" });
    const efd = try sys.openat(fsx.cwd, entry, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    defer sys.close(efd);
    try sys.writeAll(efd, ws);

    var bufs = try closure_plan.IterBufs.init(setup);
    const a = bufs.allocator();
    var map: std.process.Environ.Map = .init(setup);
    const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(setup, &map), .cwd = root };

    const dirs = loaderDirs(a, try std.fs.path.join(setup, &.{ root, "ld" }));
    var saw_lib = false;
    for (dirs) |d| {
        if (std.mem.indexOf(u8, d, "custom-walk-lib") != null) saw_lib = true;
    }
    try std.testing.expect(saw_lib);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    var check: Check = .{};
    var unreadable = false;
    var elfs: usize = 0;
    walkElfs(c, try std.fs.path.join(setup, &.{ root, "elfs" }), true, &check, &unreadable, &elfs, 0);
    try std.testing.expect(!unreadable);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const clean = try std.fs.path.join(setup, &.{ root, "clean" });
    var col: Collect = .{ .c = c };
    col.files(clean);
    var saw_file = false;
    var saw_sub = false;
    var saw_other = false;
    for (col.out.items) |t| {
        if (std.mem.endsWith(u8, t.path, "/sub/file.txt")) saw_sub = true else if (std.mem.endsWith(u8, t.path, "/file.txt")) saw_file = true;
        if (std.mem.endsWith(u8, t.path, "/other.txt")) saw_other = true;
    }
    try std.testing.expect(saw_file and saw_sub and saw_other);
    try std.testing.expectEqual(@as(usize, 3), col.out.items.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
    col.aged(clean, std.math.maxInt(i64));
    try std.testing.expectEqual(@as(usize, 6), col.out.items.len);
    var saw_aged_sub = false;
    for (col.out.items[3..]) |t| {
        if (t.dir and std.mem.endsWith(u8, t.path, "/sub")) saw_aged_sub = true;
    }
    try std.testing.expect(saw_aged_sub);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
    const sub = try std.fs.path.join(setup, &.{ clean, "sub" });
    const sub_st = try fsx.statAt(fsx.cwd, sub, false);
    var newest: i64 = 0;
    try std.testing.expect(newestBelow(c, sub, sub_st.dev, &newest, 0));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    try std.testing.expect(!rootHasOwnWorkspace(c, clean));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const recorded = recordedWorkspaceRoots(c, try std.fs.path.join(setup, &.{ root, "wsreg" }));
    defer if (recorded.len > 0) if (recorded[0].dir_fd) |fd| sys.close(fd);
    try std.testing.expectEqual(@as(usize, 1), recorded.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const plan = cleanPlan(c, .{ .logs = false, .sources = false }, .{ .sources = "s", .logs = "l" }, &.{.{ .path = ws }}, 0);
    try std.testing.expectEqual(@as(usize, 0), plan.spaces.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const versions = try std.fs.path.join(setup, &.{ root, "versions" });
    var trees: std.ArrayList([]const u8) = .empty;
    findTrees(c, versions, &trees, 0, false);
    var saw_zen = false;
    var saw_also = false;
    for (trees.items) |tree| {
        if (std.mem.endsWith(u8, tree, "/software/linux/x86_64/amd/zen4")) saw_zen = true;
        if (std.mem.endsWith(u8, tree, "/versions/2026.06/also")) saw_also = true;
    }
    try std.testing.expect(saw_zen and saw_also);
    try std.testing.expectEqual(@as(usize, 2), trees.items.len);
    var saw_zen_tree = false;
    var saw_also_tree = false;
    const also_tree = try std.fmt.allocPrint(setup, "{s}/versions/2026.06/also", .{root});
    for (trees.items) |tree| {
        if (std.mem.eql(u8, tree, zen)) saw_zen_tree = true;
        if (std.mem.eql(u8, tree, also_tree)) saw_also_tree = true;
    }
    try std.testing.expect(saw_zen_tree and saw_also_tree);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const since = installedSince(c, root, target, 0);
    var saw_foo = false;
    var saw_foo2 = false;
    var saw_baz = false;
    var saw_hidden = false;
    for (since) |dir| {
        if (std.mem.endsWith(u8, dir, "/Foo/1.0")) saw_foo = true;
        if (std.mem.endsWith(u8, dir, "/Foo/2.0")) saw_foo2 = true;
        if (std.mem.endsWith(u8, dir, "/Baz/3.0")) saw_baz = true;
        if (std.mem.indexOf(u8, dir, "/.hidden/") != null) saw_hidden = true;
    }
    try std.testing.expect(saw_foo and saw_foo2 and saw_baz);
    try std.testing.expect(!saw_hidden);
    try std.testing.expectEqual(@as(usize, 3), since.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    var mods: std.ArrayList([]const u8) = .empty;
    treeModules(c, zen, &mods);
    var saw_foo_mod = false;
    var saw_foo2_mod = false;
    var saw_bar_mod = false;
    for (mods.items) |mod| {
        if (std.mem.eql(u8, mod, "Foo/1.0")) saw_foo_mod = true;
        if (std.mem.eql(u8, mod, "Foo/2.0")) saw_foo2_mod = true;
        if (std.mem.eql(u8, mod, "Bar/1.0")) saw_bar_mod = true;
    }
    try std.testing.expect(saw_foo_mod and saw_foo2_mod and saw_bar_mod);
    try std.testing.expectEqual(@as(usize, 3), mods.items.len);
    var saw_mod_foo = false;
    var saw_mod_foo2 = false;
    var saw_mod_bar = false;
    for (mods.items) |m| {
        if (std.mem.eql(u8, m, "Foo/1.0")) saw_mod_foo = true;
        if (std.mem.eql(u8, m, "Foo/2.0")) saw_mod_foo2 = true;
        if (std.mem.eql(u8, m, "Bar/1.0")) saw_mod_bar = true;
    }
    try std.testing.expect(saw_mod_foo and saw_mod_foo2 and saw_mod_bar);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    var why: []const u8 = "";
    const origin = originPlan(a, try std.fs.path.join(setup, &.{ root, "origin" }), "___no_such_base___", "link", &why) orelse {
        std.debug.print("origin plan: {s}\n", .{why});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(usize, 0), origin.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    var found: Found = .{};
    findInstalls(c, versions, "Foo", "1.0", null, &found, 0);
    try std.testing.expectEqual(@as(usize, 1), found.installs.items.len);
    try std.testing.expect(std.mem.endsWith(u8, found.installs.items[0], "/software/Foo/1.0"));
    try std.testing.expectEqual(@as(usize, 1), found.modules.items.len);
    try std.testing.expect(std.mem.endsWith(u8, found.modules.items[0], "/modules/all/Foo/1.0.lua"));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    var deps: std.ArrayList([]const u8) = .empty;
    findDependents(c, versions, &.{"Foo/1.0"}, &.{}, null, &deps, 0);
    try std.testing.expectEqual(@as(usize, 1), deps.items.len);
    try std.testing.expect(std.mem.endsWith(u8, deps.items[0], "/modules/all/Bar/1.0.lua"));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);

    const modes = try std.fs.path.join(setup, &.{ root, "modes" });
    makeWritable(c, modes, 0);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
    makeReadOnly(c, modes, 0);
    const leaf = try std.fs.path.join(setup, &.{ modes, "child", "leaf" });
    const leaf_st = try fsx.statAt(fsx.cwd, leaf, false);
    try std.testing.expect(leaf_st.mode & 0o222 == 0);
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
    makeWritable(c, modes, 0);

    const empty_sub = try std.fs.path.join(setup, &.{ root, "empties", "sub" });
    removeEmptyDirs(c, try std.fs.path.join(setup, &.{ root, "empties" }), (try fsx.statAt(fsx.cwd, try std.fs.path.join(setup, &.{ root, "empties" }), false)).dev, 0);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, empty_sub, false));
    try std.testing.expectEqual(@as(usize, 0), bufs.live);
    try std.testing.expectEqual(@as(usize, 0), bufs.peak);
}

test "a previously recorded directory name stays the name that was listed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-name-stay-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};

    var name_a: [80]u8 = undefined;
    var name_b: [80]u8 = undefined;
    @memset(&name_a, 'a');
    @memset(&name_b, 'b');
    var dent_buf: [160]u8 align(8) = undefined;
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, name_a[0..], "software" }));
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, name_a[0..], "modules" }));
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, name_b[0..], "software" }));
    try common.atomic.makedirs(try std.fs.path.join(setup, &.{ root, name_b[0..], "modules" }));

    var bufs = try closure_plan.IterBufs.init(setup);
    const a = bufs.allocator();
    var map: std.process.Environ.Map = .init(setup);
    const c: Ctx = .{ .a = a, .io = std.testing.io, .env = &map, .envp = envpOf(setup, &map), .cwd = root };
    var trees: std.ArrayList([]const u8) = .empty;
    findTreesOn(c, root, &trees, 0, false, &dent_buf);
    var saw_a = false;
    var saw_b = false;
    for (trees.items) |tree| {
        if (std.mem.endsWith(u8, tree, name_a[0..])) saw_a = true;
        if (std.mem.endsWith(u8, tree, name_b[0..])) saw_b = true;
    }
    try std.testing.expect(saw_a and saw_b);
    try std.testing.expectEqual(@as(usize, 2), trees.items.len);
    try std.testing.expectEqual(@as(usize, 0), bufs.peak);
}

test "originPlan drops file bytes that do not name the base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-origin-grow-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const n: usize = 8;
    const file_len: usize = 256 * 1024;
    var chunk: [64 * 1024]u8 = undefined;
    @memset(&chunk, 'x');
    for (0..n) |i| {
        const path = try std.fmt.allocPrint(a, "{s}/blob-{d}", .{ root, i });
        const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        defer sys.close(fd);
        var wrote: usize = 0;
        while (wrote < file_len) : (wrote += chunk.len) try sys.writeAll(fd, &chunk);
    }
    var why: []const u8 = "";
    const origin = originPlan(a, root, "___no_such_base___", "link", &why) orelse {
        std.debug.print("origin plan: {s}\n", .{why});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(usize, 0), origin.len);
    const cap = arena.queryCapacity();
    // The result holds no file contents.
    // The bound is 256 KiB, far below eight files of 256 KiB.
    const bound: usize = 256 * 1024;
    if (cap >= bound) std.debug.print("origin plan kept {d} bytes\n", .{cap});
    try std.testing.expect(cap < bound);
}

test "originPlan rewrites one run path and keeps those bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-origin-elf-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const elf_bytes = struct {
        fn go() [512]u8 {
            const dynstr = "\x00/home/alice/eessi/lib/libfoo.so\x00";
            var buf = std.mem.zeroes([512]u8);
            @memcpy(buf[0..4], "\x7fELF");
            buf[4] = 2;
            buf[5] = 1;
            std.mem.writeInt(u16, buf[16..18], 3, .little);
            std.mem.writeInt(u16, buf[18..20], 62, .little);
            std.mem.writeInt(u64, buf[32..40], 64, .little);
            std.mem.writeInt(u16, buf[54..56], 56, .little);
            std.mem.writeInt(u16, buf[56..58], 2, .little);
            std.mem.writeInt(u32, buf[64..68], 1, .little);
            std.mem.writeInt(u64, buf[64 + 8 ..][0..8], 0, .little);
            std.mem.writeInt(u64, buf[64 + 16 ..][0..8], 0, .little);
            std.mem.writeInt(u64, buf[64 + 32 ..][0..8], buf.len, .little);
            std.mem.writeInt(u32, buf[120..124], 2, .little);
            std.mem.writeInt(u64, buf[120 + 8 ..][0..8], 176, .little);
            std.mem.writeInt(u64, buf[120 + 32 ..][0..8], 64, .little);
            std.mem.writeInt(u64, buf[176..184], 5, .little);
            std.mem.writeInt(u64, buf[184..192], 256, .little);
            std.mem.writeInt(u64, buf[192..200], 10, .little);
            std.mem.writeInt(u64, buf[200..208], dynstr.len, .little);
            std.mem.writeInt(u64, buf[208..216], 15, .little);
            std.mem.writeInt(u64, buf[216..224], 1, .little);
            @memcpy(buf[256 .. 256 + dynstr.len], dynstr);
            return buf;
        }
    }.go();
    const path = try std.fs.path.join(a, &.{ root, "lib.so" });
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, &elf_bytes);
    const base = "/home/alice/eessi";
    var why: []const u8 = "";
    const origin = originPlan(a, root, base, root, &why) orelse {
        std.debug.print("origin plan: {s}\n", .{why});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(usize, 1), origin.len);
    try std.testing.expect(std.mem.endsWith(u8, origin[0].path, "/lib.so"));
    try std.testing.expectEqual(elf_bytes.len, origin[0].bytes.len);
    try std.testing.expect(std.mem.indexOf(u8, origin[0].bytes, "$ORIGIN") != null);
    try std.testing.expect(std.mem.indexOf(u8, origin[0].bytes, base) == null);
    var sum: usize = 0;
    for (origin[0].bytes) |c| sum +%= c;
    try std.testing.expect(sum != 0);
}

test "originPlan keeps a refusal after the file is released" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-origin-refuse-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const path = try std.fs.path.join(a, &.{ root, "outside.txt" });
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    const base = "/opt/base/val";
    try sys.writeAll(fd, "not an elf /opt/base/val/lib\x00");
    var why: []const u8 = "";
    try std.testing.expect(originPlan(a, root, base, "/live/val", &why) == null);
    var sum: usize = 0;
    for (why) |c| sum +%= c;
    try std.testing.expect(sum != 0);
    try std.testing.expect(std.mem.indexOf(u8, why, "outside.txt") != null);
    try std.testing.expect(std.mem.endsWith(u8, why, "it names the base directory and is not an ELF file this program reads"));
}

test "originPlan frees the scratch of a planned file" {
    const elf_bytes = struct {
        fn go() [512]u8 {
            const dynstr = "\x00/home/alice/eessi/lib/libfoo.so\x00";
            var buf = std.mem.zeroes([512]u8);
            @memcpy(buf[0..4], "\x7fELF");
            buf[4] = 2;
            buf[5] = 1;
            std.mem.writeInt(u16, buf[16..18], 3, .little);
            std.mem.writeInt(u16, buf[18..20], 62, .little);
            std.mem.writeInt(u64, buf[32..40], 64, .little);
            std.mem.writeInt(u16, buf[54..56], 56, .little);
            std.mem.writeInt(u16, buf[56..58], 2, .little);
            std.mem.writeInt(u32, buf[64..68], 1, .little);
            std.mem.writeInt(u64, buf[64 + 8 ..][0..8], 0, .little);
            std.mem.writeInt(u64, buf[64 + 16 ..][0..8], 0, .little);
            std.mem.writeInt(u64, buf[64 + 32 ..][0..8], buf.len, .little);
            std.mem.writeInt(u32, buf[120..124], 2, .little);
            std.mem.writeInt(u64, buf[120 + 8 ..][0..8], 176, .little);
            std.mem.writeInt(u64, buf[120 + 32 ..][0..8], 64, .little);
            std.mem.writeInt(u64, buf[176..184], 5, .little);
            std.mem.writeInt(u64, buf[184..192], 256, .little);
            std.mem.writeInt(u64, buf[192..200], 10, .little);
            std.mem.writeInt(u64, buf[200..208], dynstr.len, .little);
            std.mem.writeInt(u64, buf[208..216], 15, .little);
            std.mem.writeInt(u64, buf[216..224], 1, .little);
            @memcpy(buf[256 .. 256 + dynstr.len], dynstr);
            return buf;
        }
    }.go();
    const writeFile = struct {
        fn go(path: []const u8, text: []const u8) !void {
            if (std.fs.path.dirname(path)) |dir| try common.atomic.makedirs(dir);
            const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
            defer sys.close(fd);
            try sys.writeAll(fd, text);
        }
    }.go;
    var setup_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer setup_arena.deinit();
    const setup = setup_arena.allocator();
    const root = try fsx.mkdtemp(setup, "/tmp", "eb-local-origin-scratch-");
    defer fsx.deleteTree(setup, fsx.cwd, root) catch {};
    const base = "/home/alice/eessi";
    try writeFile(try std.fs.path.join(setup, &.{ root, "lib.so" }), &elf_bytes);
    try writeFile(try std.fs.path.join(setup, &.{ root, "a", "lib.so" }), &elf_bytes);
    try writeFile(try std.fs.path.join(setup, &.{ root, "b", "c", "lib.so" }), &elf_bytes);
    const pad_len: usize = 256 * 1024;
    // The rolling hash is only a prefilter. A window counts when its
    // HMAC-SHA256 matches the digest Count stores. The multiplier, the
    // mix word, the prefilter target and the key are wiped on every
    // return, including a failed expect.
    const PadDigest = struct {
        var mul: u64 = 0;
        var mix: u64 = 0;
        var key: u64 = 0;
        var gate: u64 = 0;
        var check_ns: u64 = 0;
        var check_len: usize = 0;
        var matches: usize = 0;
        fn arm(k: u64) void {
            key = k;
            mul = std.hash.Wyhash.hash(k, "dir-sweep-mul") | 1;
            mix = std.hash.Wyhash.hash(k, "dir-sweep-mix");
        }
        fn wipe() void {
            std.crypto.secureZero(u8, @volatileCast(std.mem.asBytes(&mul)));
            std.crypto.secureZero(u8, @volatileCast(std.mem.asBytes(&mix)));
            std.crypto.secureZero(u8, @volatileCast(std.mem.asBytes(&key)));
            std.crypto.secureZero(u8, @volatileCast(std.mem.asBytes(&gate)));
            mul = 0;
            mix = 0;
            key = 0;
            gate = 0;
        }
        fn polyOf(body: []const u8) u64 {
            var h: u64 = 0;
            for (body) |byte| h = h *% mul +% byte;
            return h ^ mix;
        }
        fn macOf(body: []const u8) [32]u8 {
            var out: [32]u8 = undefined;
            var key_bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &key_bytes, key, .little);
            std.crypto.auth.hmac.sha2.HmacSha256.create(&out, body, &key_bytes);
            std.crypto.secureZero(u8, &key_bytes);
            return out;
        }
        fn confirm(window: []const u8, want: [32]u8) bool {
            const got = macOf(window);
            return std.crypto.timing_safe.eql([32]u8, got, want);
        }
        fn pow(factor: u64, exp: usize) u64 {
            var result: u64 = 1;
            var b = factor;
            var e = exp;
            while (e != 0) {
                if (e & 1 == 1) result *%= b;
                b *%= b;
                e >>= 1;
            }
            return result;
        }
        fn now() i128 {
            var ts: linux.timespec = undefined;
            const rc = linux.clock_gettime(.MONOTONIC, &ts);
            if (linux.errno(rc) != .SUCCESS) return 0;
            return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
        }
        fn hit(file_len: usize, want: [32]u8, memory: []const u8) bool {
            if (file_len == 0 or memory.len <= file_len) return false;
            const started = now();
            const high = pow(mul, file_len - 1);
            var h: u64 = 0;
            for (memory[0..file_len]) |byte| h = h *% mul +% byte;
            var matched = false;
            if ((h ^ mix) == gate and confirm(memory[0..file_len], want)) matched = true;
            var i: usize = file_len;
            while (i < memory.len) : (i += 1) {
                const leave = memory[i - file_len];
                h = (h -% (leave *% high)) *% mul +% memory[i];
                if ((h ^ mix) == gate and confirm(memory[i - file_len + 1 .. i + 1], want)) matched = true;
            }
            const dt = now() - started;
            const elapsed: u64 = if (dt > 0) @intCast(dt) else 0;
            if (matched) {
                matches += 1;
                check_len = memory.len;
                check_ns = elapsed;
            }
            return matched;
        }
    };
    defer PadDigest.wipe();
    // The draw, both generators and the mask live in the noinline call
    // below. That call wipes those locals and returns only the HMAC.
    // The scrub is a second noinline function. It runs after the call,
    // so its buffer reoccupies the frame the call just left. A scrub
    // from inside the call sits below that frame. Both placements were
    // tried. The buffer is an ordinary array. The saved frame pointer
    // and the return address are not written.
    // A 128 KiB paint of 0xA5 measured the seal call on Zig 0.17.1.
    // Debug depths include 17125, 17136, 17143, 17144 and 17183.
    // ReleaseSafe depths include 13224, 13240 and 13247.
    // They also include 13263, 13264 and 13271.
    // The size is measured, not derived.
    // The reported figure is the paint depth.
    // A 16 KiB buffer leaves the HMAC inner pad on the Debug stack.
    // The deepest Debug depth in that set is 17183 bytes.
    // 32 KiB leaves 15585 bytes past that depth.
    // ReleaseSafe leaves the confirm HMAC outer pad on the stack.
    // A second scrub runs after the plan returns.
    // One runner measured that pad 67792 bytes down.
    // No panel seat reproduced that depth.
    // Other panel runners measured it much shallower.
    // That scrub is a separate 128 KiB function.
    // 131072 minus 67792 leaves 63280 bytes.
    const StackScrub = struct {
        noinline fn go() void {
            var buf: [32 * 1024]u8 = undefined;
            std.crypto.secureZero(u8, &buf);
        }
    };
    const PlanScrub = struct {
        noinline fn go() void {
            var buf: [128 * 1024]u8 = undefined;
            std.crypto.secureZero(u8, &buf);
        }
    };
    const Seal = struct {
        noinline fn go(elf: []const u8, path: []const u8) ![32]u8 {
            // Page allocator, not the setup arena, so the free unmaps the tail.
            const padded = try std.heap.page_allocator.alloc(u8, pad_len);
            defer {
                std.crypto.secureZero(u8, @volatileCast(padded));
                std.heap.page_allocator.free(padded);
            }
            @memcpy(padded[0..elf.len], elf);
            // Fixed-seed fill, then a mask drawn from getrandom.
            // The tail is not a function of constants in the test.
            var tail_prng = std.Random.DefaultPrng.init(0xD1A5EE12);
            tail_prng.random().bytes(padded[elf.len..]);
            var draw: [16]u8 = undefined;
            var filled: usize = 0;
            while (filled < draw.len) {
                const nrand = linux.getrandom(draw[filled..].ptr, draw.len - filled, 0);
                if (linux.errno(nrand) == .INTR) continue;
                if (linux.errno(nrand) != .SUCCESS or nrand == 0) {
                    std.crypto.secureZero(u8, &draw);
                    std.crypto.secureZero(u8, @volatileCast(std.mem.asBytes(&tail_prng)));
                    std.debug.print("tail mask getrandom failed\n", .{});
                    return error.TestUnexpectedResult;
                }
                filled += nrand;
            }
            var mask_seed = std.mem.readInt(u64, draw[0..8], .little);
            var hash_key = std.mem.readInt(u64, draw[8..16], .little);
            var mix_prng = std.Random.DefaultPrng.init(mask_seed);
            var mask: [8]u8 = undefined;
            var off: usize = elf.len;
            while (off < padded.len) {
                const n = @min(mask.len, padded.len - off);
                mix_prng.random().bytes(mask[0..n]);
                for (padded[off..][0..n], mask[0..n]) |*byte, m| byte.* ^= m;
                off += n;
            }
            PadDigest.arm(hash_key);
            errdefer PadDigest.wipe();
            PadDigest.gate = PadDigest.polyOf(padded);
            const mac = PadDigest.macOf(padded);
            std.crypto.secureZero(u8, &draw);
            std.crypto.secureZero(u8, @volatileCast(std.mem.asBytes(&mask_seed)));
            std.crypto.secureZero(u8, @volatileCast(std.mem.asBytes(&hash_key)));
            std.crypto.secureZero(u8, @volatileCast(std.mem.asBytes(&tail_prng)));
            std.crypto.secureZero(u8, @volatileCast(std.mem.asBytes(&mix_prng)));
            std.crypto.secureZero(u8, &mask);
            try writeFile(path, padded);
            return mac;
        }
    };
    const big_path = try std.fs.path.join(setup, &.{ root, "big", "lib.so" });
    const body_mac = try Seal.go(&elf_bytes, big_path);
    StackScrub.go();
    var miss: [4096]u8 = undefined;
    @memset(&miss, 'x');
    try writeFile(try std.fs.path.join(setup, &.{ root, "miss.dat" }), &miss);
    try writeFile(try std.fs.path.join(setup, &.{ root, "tiny" }), "ab");
    try writeFile(try std.fs.path.join(setup, &.{ root, "easybuild", "hidden.so" }), &elf_bytes);
    // Unkept names longer than the slack. A path joined onto the caller
    // then sits past the byte bound. The bodies do not name the base.
    var unkept_name: [200]u8 = undefined;
    @memset(&unkept_name, 'n');
    for (0..24) |i| {
        unkept_name[198] = 'a' + @as(u8, @intCast(i / 16));
        unkept_name[199] = 'a' + @as(u8, @intCast(i % 16));
        try writeFile(try std.fs.path.join(setup, &.{ root, &unkept_name }), "xxxx");
    }

    // Counts bytes the plan asks for. Arena node size depends on directory
    // order, so the byte bound is what the caller keeps, not queryCapacity.
    const Count = struct {
        child: Allocator,
        live: usize = 0,
        peak: usize = 0,
        file_len: usize = 0,
        digest: [32]u8 = std.mem.zeroes([32]u8),
        saw_file: bool = false,
        fn note(self: *@This(), delta: isize) void {
            if (delta >= 0) self.live += @intCast(delta) else self.live -= @intCast(-delta);
            self.peak = @max(self.peak, self.live);
        }
        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const p = self.child.rawAlloc(n, alignment, ret_addr) orelse return null;
            self.note(@intCast(n));
            return p;
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
            if (new_len >= memory.len) self.note(@intCast(new_len - memory.len)) else self.note(-@as(isize, @intCast(memory.len - new_len)));
            return true;
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const p = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            if (new_len >= memory.len) self.note(@intCast(new_len - memory.len)) else self.note(-@as(isize, @intCast(memory.len - new_len)));
            return p;
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // Two plants pass this check and are recorded limits. One reads
            // the random tail back from the file, which is equivalent to
            // holding the file. The other reads PadDigest.key by name.
            if (self.file_len != 0 and PadDigest.hit(self.file_len, self.digest, memory)) self.saw_file = true;
            self.child.rawFree(memory, alignment, ret_addr);
            self.note(-@as(isize, @intCast(memory.len)));
        }
    };
    comptime {
        if (@offsetOf(Count, "file_len") != 32) @compileError("file_len moved");
        if (@offsetOf(Count, "digest") != 40) @compileError("digest moved");
    }
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var count = Count{ .child = backing.allocator() };
    const a = count.allocator();
    var page_count = Count{ .child = std.testing.allocator, .file_len = pad_len, .digest = body_mac };
    var why: []const u8 = "";
    const origin = originPlanOn(a, page_count.allocator(), root, base, root, &why) orelse {
        std.debug.print("origin plan: {s}\n", .{why});
        return error.TestUnexpectedResult;
    };
    PlanScrub.go();
    if (page_count.live != 0) std.debug.print("origin plan pages kept {d}\n", .{page_count.live});
    try std.testing.expectEqual(@as(usize, 0), page_count.live);
    if (page_count.peak < pad_len) std.debug.print("origin plan pages peak {d}\n", .{page_count.peak});
    try std.testing.expect(page_count.peak >= pad_len);
    if (!page_count.saw_file) std.debug.print("origin plan pages did not free the file bytes\n", .{});
    try std.testing.expect(page_count.saw_file);
    var digest_hex: [64]u8 = undefined;
    const digest_digits = "0123456789abcdef";
    for (body_mac, 0..) |byte, i| {
        digest_hex[i * 2] = digest_digits[byte >> 4];
        digest_hex[i * 2 + 1] = digest_digits[byte & 0xf];
    }
    std.debug.print("origin plan tail digest {s}\n", .{&digest_hex});
    std.debug.print("origin plan file check {d} bytes in {d} us matches {d}\n", .{ PadDigest.check_len, PadDigest.check_ns / 1000, PadDigest.matches });
    try std.testing.expectEqual(@as(usize, 4), origin.len);
    var planned: usize = 0;
    var paths: usize = 0;
    for (origin) |file| {
        try std.testing.expect(std.mem.indexOf(u8, file.bytes, "$ORIGIN") != null);
        try std.testing.expect(std.mem.indexOf(u8, file.bytes, base) == null);
        try std.testing.expect(std.mem.startsWith(u8, file.path, root));
        planned += file.bytes.len;
        paths += file.path.len;
    }
    try std.testing.expectEqual(pad_len + 3 * elf_bytes.len, planned);
    // One copy of the planned bytes and their paths, plus the result list.
    // The list fits in 4 KiB. A second copy of the padded file does not.
    const bound = planned + paths + 4096;
    if (count.live < planned + paths or count.live >= bound) std.debug.print("origin plan kept {d} bytes\n", .{count.live});
    try std.testing.expect(count.live >= planned + paths);
    try std.testing.expect(count.live < bound);
    // `live` subtracts on free, even when the arena keeps the block.
    // Measured caller capacity is 399978.
    // The bound in the expect is 527360, two copies of 263680 planned bytes.
    const cap = backing.queryCapacity();
    if (cap >= planned * 2) std.debug.print("origin plan capacity {d}\n", .{cap});
    try std.testing.expect(cap < planned * 2);
    // The public entry uses the page allocator for those buffers.
    // Passing the caller there leaves the same kind of node.
    var public_backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer public_backing.deinit();
    var public_count = Count{ .child = public_backing.allocator() };
    var public_why: []const u8 = "";
    const via = originPlan(public_count.allocator(), root, base, root, &public_why) orelse {
        std.debug.print("origin plan: {s}\n", .{public_why});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(usize, 4), via.len);
    if (public_count.live >= bound) std.debug.print("origin plan public kept {d} bytes\n", .{public_count.live});
    try std.testing.expect(public_count.live < bound);
    const public_cap = public_backing.queryCapacity();
    if (public_cap >= planned * 2) std.debug.print("origin plan public capacity {d}\n", .{public_cap});
    try std.testing.expect(public_cap < planned * 2);
    std.debug.print("origin plan account peak {d} live {d} held {d} caller {d} public_live {d} public_cap {d} planned {d} paths {d}\n", .{
        page_count.peak, page_count.live, count.live, cap, public_count.live, public_cap, planned, paths,
    });
}
