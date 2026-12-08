//! `eb-local check`: what a program built by hand on EESSI depends on, and
//! whether it can run here. ELF parsing and static-notes inspection are
//! delegated to `zig_common.elf`.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const impl = common.elf;
const Allocator = std.mem.Allocator;

/// Errors returned while parsing an ELF binary.
pub const ParseError = impl.ParseError;
/// Parsed dynamic-linking headers and `.dynstr` layout of an ELF file.
pub const Elf = impl.Elf;
/// Notes extracted from a statically linked ELF binary.
pub const StaticNotes = impl.StaticNotes;
/// Dynamic-lookup symbols flagged in static binaries.
pub const watched_symbols = impl.watched_symbols;
/// Hard-coded path markers flagged in static binaries.
pub const baked_markers = impl.baked_markers;

/// Parse an ELF32 or ELF64 file from open descriptor `fd`.
pub fn parse(a: Allocator, fd: sys.fd_t) ParseError!Elf {
    return impl.parseFd(a, fd);
}

/// ELF `e_machine` constant for the running host architecture.
pub const hostMachine = impl.hostMachine;
/// Human-readable name for an ELF `e_machine` value.
pub const machineName = impl.machineName;
/// Compatibility-layer prefix extracted from a dynamic loader path.
pub const loaderRoot = impl.loaderRoot;
/// Expand `$ORIGIN` / `${ORIGIN}` in an `RPATH` or `RUNPATH` entry.
pub const expandOrigin = impl.expandOrigin;
/// EESSI target subdirectory implied by an installation path, if any.
pub const targetOf = impl.targetOf;
/// True when `path` points into host system library directories.
pub const isHostPath = impl.isHostPath;
/// Parse `/etc/ld.so.conf` entries and `include` directives.
pub const parseLdSoConf = impl.parseLdSoConf;
/// Inspect a statically linked ELF binary for watched symbols and markers.
pub const staticNotes = impl.staticNotes;

test "parseLdSoConf" {
    const a = std.testing.allocator;
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(a);
    var inc: std.ArrayList([]const u8) = .empty;
    defer inc.deinit(a);
    try parseLdSoConf(a, "include /etc/ld.so.conf.d/*.conf\n# c\n/usr/local/lib  # x\n\nhwcap 1 nosegneg\n", &dirs, &inc);
    try std.testing.expectEqual(@as(usize, 1), dirs.items.len);
    try std.testing.expectEqualStrings("/usr/local/lib", dirs.items[0]);
    try std.testing.expectEqualStrings("/etc/ld.so.conf.d/*.conf", inc.items[0]);
}

test "targetOf reads EESSI and EESSI-extend trees" {
    try std.testing.expectEqualStrings("x86_64/amd/zen4", targetOf("/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/amd/zen4/software/FFTW/3.3.10-GCC-15.2.0/lib").?);
    try std.testing.expectEqualStrings("aarch64/neoverse_v1", targetOf("/home/u/.local/eessi/versions/2026.06/software/linux/aarch64/neoverse_v1/software/GSL/2.8/lib").?);
    try std.testing.expectEqualStrings("x86_64/amd/zen4", targetOf("/x/software/linux/x86_64/amd/zen4/accel/nvidia/cc90/software/CUDA/lib64").?);
    try std.testing.expect(targetOf("/usr/lib64") == null);
}

test "expandOrigin" {
    const a = std.testing.allocator;
    const x = try expandOrigin(a, "$ORIGIN/../lib:${ORIGIN}", "/opt/p/bin");
    defer a.free(x);
    try std.testing.expectEqualStrings("/opt/p/bin/../lib:/opt/p/bin", x);
}

test "loaderRoot extracts the parent of the interpreter's library directory" {
    try std.testing.expectEqualStrings(
        "/cvmfs/software.eessi.io/versions/2026.06/compat/linux/x86_64",
        loaderRoot("/cvmfs/software.eessi.io/versions/2026.06/compat/linux/x86_64/lib64/ld-linux-x86-64.so.2"),
    );
    try std.testing.expectEqualStrings("/", loaderRoot("/lib64/ld-linux-x86-64.so.2"));
}

test "host paths" {
    try std.testing.expect(isHostPath("/usr/lib64"));
    try std.testing.expect(isHostPath("/lib"));
    try std.testing.expect(!isHostPath("/library"));
}

test "parse reads this test binary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fd = try sys.openat(fsx.cwd, "/proc/self/exe", .{}, 0);
    defer sys.close(fd);
    const elf = try parse(arena.allocator(), fd);
    try std.testing.expectEqual(hostMachine(), elf.machine);
}
