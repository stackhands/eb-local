//! `eb-local check`: what a program built by hand on EESSI depends on, and
//! whether it can run here. The dynamic linking headers come from
//! `zig_common.elfinfo`: the loader, the needed libraries, the soname and
//! both run paths of ELF32 and ELF64 files in either byte order. The search
//! for a needed library follows ld.so(8) through `elfinfo.resolveNeeded`.
//! The static-notes inspection and the EESSI path helpers come from
//! `zig_common.elf`.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const impl = common.elf;
const elfinfo = common.elfinfo;
const Allocator = std.mem.Allocator;

/// Errors returned while parsing an ELF binary. `NotElf`: no ELF magic.
/// `Unsupported`: a class, byte order or `EI_VERSION` the reader does not
/// know. `Truncated`: a range lies outside the file. `Damaged`: a value is
/// inconsistent, an address is outside every `PT_LOAD` segment, or a count
/// passes a cap of the reader.
pub const ParseError = error{ NotElf, Unsupported, Truncated, Damaged } || sys.Error || Allocator.Error;

/// What an ELF file says about its dynamic linking.
pub const Elf = struct {
    bits: u8 = 64,
    endian: std.builtin.Endian = .little,
    /// The raw `e_type`.
    kind: u16 = 0,
    machine: u16,
    /// `PT_INTERP`; null without one or with one of size 0.
    interp: ?[]const u8 = null,
    /// `DT_NEEDED` in file order.
    needed: []const []const u8 = &.{},
    soname: ?[]const u8 = null,
    rpath: ?[]const u8 = null,
    runpath: ?[]const u8 = null,
};

/// Notes extracted from a statically linked ELF binary.
pub const StaticNotes = impl.StaticNotes;
/// Dynamic-lookup symbols flagged in static binaries.
pub const watched_symbols = impl.watched_symbols;
/// Hard-coded path markers flagged in static binaries.
pub const baked_markers = impl.baked_markers;

fn parseError(e: elfinfo.Error) ParseError {
    return switch (e) {
        error.NotElf => error.NotElf,
        error.UnsupportedClass, error.UnsupportedEncoding, error.UnsupportedVersion => error.Unsupported,
        error.Truncated => error.Truncated,
        error.Malformed, error.Unmapped, error.LimitExceeded => error.Damaged,
    };
}

/// Parse the regular file open on `fd`. The strings of the result are
/// copies owned by `a`.
pub fn parse(a: Allocator, fd: sys.fd_t) ParseError!Elf {
    const mapped = elfinfo.mapFile(a, fd, std.math.maxInt(usize)) catch |e| switch (e) {
        error.TooBig => return error.Damaged,
        else => |other| return other,
    };
    defer mapped.deinit();
    return parseBytes(a, mapped.bytes);
}

/// Parse an ELF file held in memory. The strings of the result are copies
/// owned by `a`.
pub fn parseBytes(a: Allocator, bytes: []const u8) ParseError!Elf {
    const img = elfinfo.Image.parse(bytes) catch |e| return parseError(e);
    var elf: Elf = .{
        .bits = if (img.class == .elf64) 64 else 32,
        .endian = img.endian,
        .kind = img.e_type,
        .machine = img.machine,
    };
    if (img.interpreter() catch |e| return parseError(e)) |s| elf.interp = try a.dupe(u8, s);
    const dyn = (img.dynamic() catch |e| return parseError(e)) orelse return elf;
    var needed: std.ArrayList([]const u8) = .empty;
    errdefer needed.deinit(a);
    var it = dyn.needed();
    while (it.next() catch |e| return parseError(e)) |name| try needed.append(a, try a.dupe(u8, name));
    elf.needed = try needed.toOwnedSlice(a);
    if (dyn.soname() catch |e| return parseError(e)) |s| elf.soname = try a.dupe(u8, s);
    if (dyn.rpath() catch |e| return parseError(e)) |s| elf.rpath = try a.dupe(u8, s);
    if (dyn.runpath() catch |e| return parseError(e)) |s| elf.runpath = try a.dupe(u8, s);
    return elf;
}

/// The values the loader gives the tokens of a run path that are its own.
/// A null value leaves the token as text.
pub const Tokens = struct {
    lib: ?[]const u8 = null,
    platform: ?[]const u8 = null,
};

/// The token values for a file of `bits` and `machine`, after ld.so(8):
/// `$LIB` is `lib64` for a 64-bit file and `lib` for a 32-bit one.
/// `$PLATFORM` is the platform string the kernel gives this process when
/// the file is for this machine, else the usual string of the machine, else
/// null.
pub fn tokensFor(bits: u8, machine: u16) Tokens {
    return .{ .lib = if (bits == 64) "lib64" else "lib", .platform = platformOf(machine) };
}

fn platformOf(machine: u16) ?[]const u8 {
    if (machine == hostMachine()) {
        const at_platform = 15;
        const p = linux.getauxval(at_platform);
        if (p != 0) {
            const text = std.mem.span(@as([*:0]const u8, @ptrFromInt(p)));
            if (text.len > 0) return text;
        }
    }
    return switch (machine) {
        elfinfo.em.x86_64 => "x86_64",
        elfinfo.em.aarch64 => "aarch64",
        elfinfo.em.x86 => "i686",
        else => null,
    };
}

fn identChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// `text` with `$NAME` and `${NAME}` replaced by `value`. `$NAME` followed
/// by a letter, a digit or `_` is another name and stays.
fn replaceToken(a: Allocator, text: []const u8, comptime name: []const u8, value: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        const rest = text[i..];
        if (std.mem.startsWith(u8, rest, "${" ++ name ++ "}")) {
            try out.appendSlice(a, value);
            i += name.len + 3;
        } else if (std.mem.startsWith(u8, rest, "$" ++ name) and
            (rest.len == name.len + 1 or !identChar(rest[name.len + 1])))
        {
            try out.appendSlice(a, value);
            i += name.len + 1;
        } else {
            try out.append(a, text[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

/// One run path entry with `$ORIGIN` replaced by `origin` and `$LIB` and
/// `$PLATFORM` by the values of `tokens`.
fn expandEntry(a: Allocator, e: elfinfo.RunPathEntry, origin: []const u8, tokens: Tokens) Allocator.Error![]const u8 {
    var text: []const u8 = e.text;
    if (e.origin) {
        const room = text.len + (text.len / "$ORIGIN".len + 1) * origin.len;
        const buf = try a.alloc(u8, room);
        text = elfinfo.expandOrigin(text, origin, buf) catch unreachable;
    }
    if (e.lib) if (tokens.lib) |v| {
        text = try replaceToken(a, text, "LIB", v);
    };
    if (e.platform) if (tokens.platform) |v| {
        text = try replaceToken(a, text, "PLATFORM", v);
    };
    if (text.ptr != e.text.ptr) return text;
    return a.dupe(u8, text);
}

/// The directories of a `DT_RPATH`, `DT_RUNPATH` or `LD_LIBRARY_PATH`
/// string in order, each with its tokens expanded; null for a null string.
/// An empty entry is left out. The result is owned by `a`, which should be
/// an arena.
pub fn runPathDirs(a: Allocator, list: ?[]const u8, origin: []const u8, tokens: Tokens) Allocator.Error!?[]const []const u8 {
    const text = list orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var it = elfinfo.runPathEntries(text);
    while (it.next()) |e| {
        if (e.text.len == 0) continue;
        try out.append(a, try expandEntry(a, e, origin, tokens));
    }
    return try out.toOwnedSlice(a);
}

/// Which list of `SearchPaths` gave a directory.
pub const Source = elfinfo.Source;
/// The directories the loader searches for the needed libraries of one
/// object. `rpath` is ignored when `runpath` is not null, as ld.so(8) says.
pub const SearchPaths = elfinfo.SearchPaths;
/// The directory that holds a needed library and the list it came from.
pub const Resolution = elfinfo.Resolution;

/// What counts as a library in a directory.
pub const Probe = enum {
    /// Anything the name resolves to.
    any,
    /// A regular file, through symbolic links.
    regular,
};

fn holds(probe: Probe, dir: []const u8, soname: []const u8) bool {
    var buf: [sys.path_max]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, soname }) catch return false;
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return probe == .any or st.isReg();
}

/// The first directory of `paths`, in the order of the loader, that holds
/// `soname` on this file system; null when none does. A name with a slash
/// is a path and gives null.
pub fn resolveNeeded(soname: []const u8, paths: SearchPaths, probe: Probe) ?Resolution {
    return elfinfo.resolveNeeded(soname, paths, probe, holds);
}

/// Bytes of an ELF file for a test: one `PT_LOAD` over the file, a
/// `PT_DYNAMIC`, and a `PT_INTERP` when asked.
pub const Fixture = struct {
    wide: bool = true,
    endian: std.builtin.Endian = .little,
    machine: u16 = elfinfo.em.x86_64,
    /// `EI_VERSION`.
    version: u8 = 1,
    interp: ?[]const u8 = null,
    /// A `PT_INTERP` of size 0, as a split debug file keeps.
    empty_interp: bool = false,
    needed: []const []const u8 = &.{},
    soname: ?[]const u8 = null,
    rpath: ?[]const u8 = null,
    runpath: ?[]const u8 = null,
    /// Leave `DT_STRTAB` and `DT_STRSZ` out.
    no_strtab: bool = false,
};

fn putInt(comptime T: type, out: []u8, off: usize, v: u64, endian: std.builtin.Endian) void {
    std.mem.writeInt(T, out[off..][0..@sizeOf(T)], @intCast(v), endian);
}

fn putWord(out: []u8, off: usize, v: u64, f: Fixture) void {
    if (f.wide) putInt(u64, out, off, v, f.endian) else putInt(u32, out, off, v, f.endian);
}

fn putPhdr(out: []u8, at: usize, kind: u32, off: u64, size: u64, f: Fixture) void {
    putInt(u32, out, at, kind, f.endian);
    if (f.wide) {
        putInt(u32, out, at + 4, 4, f.endian);
        for ([_]usize{ 8, 16, 24 }) |o| putInt(u64, out, at + o, off, f.endian);
        for ([_]usize{ 32, 40 }) |o| putInt(u64, out, at + o, size, f.endian);
        putInt(u64, out, at + 48, 8, f.endian);
    } else {
        for ([_]usize{ 4, 8, 12 }) |o| putInt(u32, out, at + o, off, f.endian);
        for ([_]usize{ 16, 20 }) |o| putInt(u32, out, at + o, size, f.endian);
        putInt(u32, out, at + 24, 4, f.endian);
        putInt(u32, out, at + 28, 4, f.endian);
    }
}

/// The bytes `f` describes, owned by `a`.
pub fn fixture(a: Allocator, f: Fixture) Allocator.Error![]u8 {
    const ws: usize = if (f.wide) 8 else 4;
    const ehsize: usize = if (f.wide) 64 else 52;
    const phsize: usize = if (f.wide) 56 else 32;
    const with_interp = f.interp != null or f.empty_interp;
    const phnum: usize = if (with_interp) 3 else 2;

    var strtab: std.ArrayList(u8) = .empty;
    defer strtab.deinit(a);
    try strtab.append(a, 0);
    var dyn: std.ArrayList([2]u64) = .empty;
    defer dyn.deinit(a);
    const Named = struct { tag: u64, text: ?[]const u8 };
    for (f.needed) |n| {
        try dyn.append(a, .{ elfinfo.dt.needed, strtab.items.len });
        try strtab.appendSlice(a, n);
        try strtab.append(a, 0);
    }
    for ([_]Named{
        .{ .tag = elfinfo.dt.soname, .text = f.soname },
        .{ .tag = elfinfo.dt.rpath, .text = f.rpath },
        .{ .tag = elfinfo.dt.runpath, .text = f.runpath },
    }) |n| {
        const text = n.text orelse continue;
        try dyn.append(a, .{ n.tag, strtab.items.len });
        try strtab.appendSlice(a, text);
        try strtab.append(a, 0);
    }
    const interp_len: usize = if (f.interp) |i| i.len + 1 else 0;
    const interp_off = ehsize + phsize * phnum;
    const dyn_off = interp_off + interp_len;
    const dyn_count = dyn.items.len + @as(usize, if (f.no_strtab) 1 else 3);
    const dyn_size = dyn_count * ws * 2;
    const str_off = dyn_off + dyn_size;
    if (!f.no_strtab) {
        try dyn.append(a, .{ elfinfo.dt.strtab, str_off });
        try dyn.append(a, .{ elfinfo.dt.strsz, strtab.items.len });
    }
    try dyn.append(a, .{ elfinfo.dt.end, 0 });
    const total = str_off + strtab.items.len;

    const out = try a.alloc(u8, total);
    @memset(out, 0);
    @memcpy(out[0..4], "\x7fELF");
    out[4] = if (f.wide) 2 else 1;
    out[5] = if (f.endian == .little) 1 else 2;
    out[6] = f.version;
    putInt(u16, out, 16, 3, f.endian);
    putInt(u16, out, 18, f.machine, f.endian);
    putInt(u32, out, 20, 1, f.endian);
    putWord(out, if (f.wide) 32 else 28, ehsize, f);
    putInt(u16, out, if (f.wide) 52 else 40, ehsize, f.endian);
    putInt(u16, out, if (f.wide) 54 else 42, phsize, f.endian);
    putInt(u16, out, if (f.wide) 56 else 44, phnum, f.endian);

    putPhdr(out, ehsize, elfinfo.pt.load, 0, total, f);
    putPhdr(out, ehsize + phsize, elfinfo.pt.dynamic, dyn_off, dyn_size, f);
    if (with_interp) putPhdr(out, ehsize + phsize * 2, elfinfo.pt.interp, interp_off, interp_len, f);
    if (f.interp) |i| @memcpy(out[interp_off..][0..i.len], i);
    for (dyn.items, 0..) |d, i| {
        putWord(out, dyn_off + i * ws * 2, d[0], f);
        putWord(out, dyn_off + i * ws * 2 + ws, d[1], f);
    }
    @memcpy(out[str_off..][0..strtab.items.len], strtab.items);
    return out;
}

/// Write the file `f` describes at `path`, making its directory.
pub fn writeFixture(a: Allocator, path: []const u8, f: Fixture) !void {
    const bytes = try fixture(a, f);
    defer a.free(bytes);
    if (std.fs.path.dirname(path)) |dir| try common.atomic.makedirs(dir);
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

/// ELF `e_machine` constant for the running host architecture.
pub const hostMachine = impl.hostMachine;
/// Human-readable name for an ELF `e_machine` value.
pub const machineName = impl.machineName;
/// Compatibility-layer prefix extracted from a dynamic loader path.
pub const loaderRoot = impl.loaderRoot;
/// `dir` with `$ORIGIN` and `${ORIGIN}` replaced by `origin`; the result is
/// owned by `a`.
pub fn expandOrigin(a: Allocator, dir: []const u8, origin: []const u8) Allocator.Error![]const u8 {
    const buf = try a.alloc(u8, dir.len + (dir.len / "$ORIGIN".len + 1) * origin.len);
    errdefer a.free(buf);
    const text = elfinfo.expandOrigin(dir, origin, buf) catch unreachable;
    if (text.len == buf.len) return text;
    return a.realloc(buf, text.len);
}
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

const full_needed = [_][]const u8{ "libm.so.6", "libc.so.6" };

test "parse reads the loader, the needs, the soname and both run paths in each class and byte order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ true, false }) |wide| for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        const elf = try parseBytes(a, try fixture(a, .{
            .wide = wide,
            .endian = endian,
            .machine = elfinfo.em.ppc64,
            .interp = "/lib64/ld-fix.so.2",
            .needed = &full_needed,
            .soname = "libfix.so.1",
            .rpath = "$ORIGIN/../lib:/opt/a",
            .runpath = "/opt/b",
        }));
        try std.testing.expectEqual(@as(u8, if (wide) 64 else 32), elf.bits);
        try std.testing.expectEqual(endian, elf.endian);
        try std.testing.expectEqual(@as(u16, 3), elf.kind);
        try std.testing.expectEqual(elfinfo.em.ppc64, elf.machine);
        try std.testing.expectEqualStrings("/lib64/ld-fix.so.2", elf.interp.?);
        try std.testing.expectEqual(@as(usize, 2), elf.needed.len);
        try std.testing.expectEqualStrings("libm.so.6", elf.needed[0]);
        try std.testing.expectEqualStrings("libc.so.6", elf.needed[1]);
        try std.testing.expectEqualStrings("libfix.so.1", elf.soname.?);
        try std.testing.expectEqualStrings("$ORIGIN/../lib:/opt/a", elf.rpath.?);
        try std.testing.expectEqualStrings("/opt/b", elf.runpath.?);
    };
    // Bytes that are not ELF, and a class no reader knows.
    try std.testing.expectError(error.NotElf, parseBytes(a, "#!/bin/sh\nexit 0\n"));
    const odd = try fixture(a, .{});
    odd[4] = 3;
    try std.testing.expectError(error.Unsupported, parseBytes(a, odd));
}

test "parse reads a file whose PT_INTERP has size 0 as one without a loader" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const elf = try parseBytes(a, try fixture(a, .{ .empty_interp = true, .needed = &full_needed }));
    try std.testing.expect(elf.interp == null);
    try std.testing.expectEqual(@as(usize, 2), elf.needed.len);
    // A loader path without its terminator is damage, not an absent loader.
    const loader = "/lib64/ld-fix.so.2";
    const bytes = try fixture(a, .{ .interp = loader });
    const at = std.mem.indexOf(u8, bytes, loader).?;
    bytes[at + loader.len] = 'x';
    try std.testing.expectError(error.Damaged, parseBytes(a, bytes));
}

test "parse refuses an EI_VERSION other than 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.Unsupported, parseBytes(a, try fixture(a, .{ .version = 2 })));
    try std.testing.expectError(error.Unsupported, parseBytes(a, try fixture(a, .{ .version = 0 })));
    _ = try parseBytes(a, try fixture(a, .{ .version = 1 }));
}

test "parse reports a needed library whose string table is absent as damage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.Damaged, parseBytes(a, try fixture(a, .{ .no_strtab = true, .needed = &full_needed })));
    try std.testing.expectError(error.Damaged, parseBytes(a, try fixture(a, .{ .no_strtab = true, .runpath = "/opt/b" })));
    // A dynamic section that names no string needs no string table.
    const elf = try parseBytes(a, try fixture(a, .{ .no_strtab = true }));
    try std.testing.expectEqual(@as(usize, 0), elf.needed.len);
    try std.testing.expect(elf.rpath == null and elf.runpath == null and elf.soname == null);
}

test "parse reads a file through its descriptor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "eb-local-elfcheck-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const path = try std.fs.path.join(a, &.{ dir, "lib", "libfix.so.1" });
    try writeFixture(a, path, .{ .wide = false, .endian = .big, .soname = "libfix.so.1", .needed = &full_needed });
    const opened = try fsx.openRegular(fsx.cwd, path, false);
    defer sys.close(opened.fd);
    const elf = try parse(a, opened.fd);
    try std.testing.expectEqual(@as(u8, 32), elf.bits);
    try std.testing.expectEqualStrings("libfix.so.1", elf.soname.?);
    try std.testing.expectEqualStrings("libc.so.6", elf.needed[1]);
    // An empty file is not ELF.
    const empty = try std.fs.path.join(a, &.{ dir, "empty" });
    const efd = try sys.openat(fsx.cwd, empty, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
    defer sys.close(efd);
    try std.testing.expectError(error.NotElf, parse(a, efd));
}

test "runPathDirs expands $ORIGIN, $LIB and $PLATFORM and leaves other names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tokens: Tokens = .{ .lib = "lib64", .platform = "x86_64" };
    const dirs = (try runPathDirs(a, "$ORIGIN/../$LIB:/opt/${PLATFORM}/lib::${ORIGIN}:/p/$LIBS:/q/$PLATFORMS:/r/$ORIGINAL", "/sw/bin", tokens)).?;
    const want = [_][]const u8{ "/sw/bin/../lib64", "/opt/x86_64/lib", "/sw/bin", "/p/$LIBS", "/q/$PLATFORMS", "/r/$ORIGINAL" };
    try std.testing.expectEqual(want.len, dirs.len);
    for (want, dirs) |w, d| try std.testing.expectEqualStrings(w, d);
    // A token without a value keeps its text, and no string gives no list.
    const kept = (try runPathDirs(a, "/a/$LIB:/b/$PLATFORM", "/o", .{})).?;
    try std.testing.expectEqualStrings("/a/$LIB", kept[0]);
    try std.testing.expectEqualStrings("/b/$PLATFORM", kept[1]);
    try std.testing.expect((try runPathDirs(a, null, "/o", tokens)) == null);
    try std.testing.expectEqual(@as(usize, 0), (try runPathDirs(a, "", "/o", tokens)).?.len);
}

test "tokensFor gives lib64 to a 64-bit file and lib to a 32-bit one" {
    try std.testing.expectEqualStrings("lib64", tokensFor(64, elfinfo.em.x86_64).lib.?);
    try std.testing.expectEqualStrings("lib", tokensFor(32, elfinfo.em.x86).lib.?);
    try std.testing.expect(tokensFor(64, hostMachine()).platform != null);
    const other: u16 = if (hostMachine() == elfinfo.em.aarch64) elfinfo.em.x86_64 else elfinfo.em.aarch64;
    try std.testing.expectEqualStrings(if (other == elfinfo.em.aarch64) "aarch64" else "x86_64", tokensFor(64, other).platform.?);
    try std.testing.expect(tokensFor(64, elfinfo.em.s390).platform == null);
}

test "resolveNeeded takes DT_RPATH only when DT_RUNPATH is absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "eb-local-resolve-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const old = try std.fs.path.join(a, &.{ dir, "old" });
    const new = try std.fs.path.join(a, &.{ dir, "new" });
    const sys_dir = try std.fs.path.join(a, &.{ dir, "sys" });
    try writeFixture(a, try std.fs.path.join(a, &.{ old, "libz.so.1" }), .{});
    try writeFixture(a, try std.fs.path.join(a, &.{ new, "libz.so.1" }), .{});
    try writeFixture(a, try std.fs.path.join(a, &.{ old, "libonly.so.1" }), .{});
    try common.atomic.makedirs(try std.fs.path.join(a, &.{ sys_dir, "libdir.so.1" }));
    const rpath = [_][]const u8{old};
    const runpath = [_][]const u8{new};
    const defaults = [_][]const u8{sys_dir};

    // DT_RPATH alone is searched first.
    const first = resolveNeeded("libz.so.1", .{ .rpath = &rpath, .defaults = &defaults }, .any).?;
    try std.testing.expectEqualStrings(old, first.dir);
    try std.testing.expectEqual(Source.rpath, first.source);
    // With DT_RUNPATH the loader ignores DT_RPATH: the name comes from the
    // DT_RUNPATH directory, and a name only DT_RPATH holds is not found.
    const both: SearchPaths = .{ .rpath = &rpath, .runpath = &runpath, .defaults = &defaults };
    const hit = resolveNeeded("libz.so.1", both, .any).?;
    try std.testing.expectEqualStrings(new, hit.dir);
    try std.testing.expectEqual(Source.runpath, hit.source);
    try std.testing.expect(resolveNeeded("libonly.so.1", both, .any) == null);
    // LD_LIBRARY_PATH comes before DT_RUNPATH and after DT_RPATH.
    const env = [_][]const u8{old};
    try std.testing.expectEqual(Source.ld_library_path, resolveNeeded("libz.so.1", .{ .runpath = &runpath, .ld_library_path = &env }, .any).?.source);
    try std.testing.expectEqual(Source.rpath, resolveNeeded("libz.so.1", .{ .rpath = &runpath, .ld_library_path = &env }, .any).?.source);
    // A directory is a library only to the probe that takes anything, and a
    // name with a slash is a path, never searched.
    try std.testing.expect(resolveNeeded("libdir.so.1", both, .any) != null);
    try std.testing.expect(resolveNeeded("libdir.so.1", both, .regular) == null);
    try std.testing.expect(resolveNeeded("old/libz.so.1", .{ .rpath = &[_][]const u8{dir} }, .any) == null);
}
