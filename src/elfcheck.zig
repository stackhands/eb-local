//! `eb-local check`: what a program built by hand on EESSI depends on, and
//! whether it can run here. It reads the ELF file's loader (PT_INTERP), run
//! paths (DT_RPATH, DT_RUNPATH) and needed libraries (DT_NEEDED), finds each
//! library as the loader would, and reports what breaks the "no
//! LD_LIBRARY_PATH, one CPU target" rule: a foreign architecture, the host's
//! loader or libraries under an EESSI stack, RUNPATH, a library not found,
//! and run paths into another CPU target's software tree.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const Allocator = std.mem.Allocator;

const pt_load = 1;
const pt_dynamic = 2;
const pt_interp = 3;
const dt_null = 0;
const dt_needed = 1;
const dt_strtab = 5;
const dt_strsz = 10;
const dt_rpath = 15;
const dt_runpath = 29;

/// Header fields beyond these sizes mean a damaged or hostile file.
const max_phnum = 4096;
const max_dynamic = 64 * 1024;
const max_strtab = 16 * 1024 * 1024;

/// What an ELF file says about its dynamic linking: its machine, its
/// program interpreter (the loader), the libraries it names as `DT_NEEDED`,
/// and its `DT_RPATH` and `DT_RUNPATH`; null where it has none.
pub const Elf = struct {
    machine: u16,
    interp: ?[]const u8 = null,
    needed: []const []const u8 = &.{},
    rpath: ?[]const u8 = null,
    runpath: ?[]const u8 = null,
};

/// Why `parse` read nothing: `NotElf64` for a file too short for an ELF
/// header or without the ELF magic, `Unsupported` for a class or byte order
/// other than 32-bit or 64-bit, little- or big-endian, `Truncated` when the
/// file ends before a part its headers name, and `Damaged` for a header
/// field out of bounds, an offset that overflows, a string with no end, or
/// a read that fails.
pub const ParseError = error{ NotElf64, Unsupported, Truncated, Damaged } || sys.Error || Allocator.Error;

const Phdr = struct { type: u32, offset: u64, vaddr: u64, filesz: u64 };

fn readAt(fd: sys.fd_t, buf: []u8, off: u64) ParseError!void {
    // Offsets come from the file, so they are checked before use.
    if (off > std.math.maxInt(i64)) return error.Damaged;
    var done: usize = 0;
    while (done < buf.len) {
        const at = std.math.add(u64, off, done) catch return error.Damaged;
        if (at > std.math.maxInt(i64)) return error.Damaged;
        const rc = linux.pread(fd, buf[done..].ptr, buf.len - done, @intCast(at));
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Damaged,
        }
        if (rc == 0) return error.Truncated;
        done += rc;
    }
}

fn add(a: u64, b: u64) ParseError!u64 {
    return std.math.add(u64, a, b) catch error.Damaged;
}

fn mul(a: u64, b: u64) ParseError!u64 {
    return std.math.mul(u64, a, b) catch error.Damaged;
}

/// ELF32 or ELF64, little- or big-endian. Other classes and byte orders are
/// `Unsupported`.
const Class = struct {
    bits: u8,
    endian: std.builtin.Endian,

    fn identify(eh: []const u8) ParseError!Class {
        if (eh.len < 16 or !std.mem.eql(u8, eh[0..4], "\x7fELF")) return error.NotElf64;
        const bits: u8 = switch (eh[4]) {
            1 => 32,
            2 => 64,
            else => return error.Unsupported,
        };
        const endian: std.builtin.Endian = switch (eh[5]) {
            1 => .little,
            2 => .big,
            else => return error.Unsupported,
        };
        return .{ .bits = bits, .endian = endian };
    }

    fn word(self: Class) u64 {
        return if (self.bits == 64) 8 else 4;
    }
};

fn span(buf: []const u8, off: u64, len: u64) ParseError![]const u8 {
    const end = try add(off, len);
    if (end > buf.len) return error.Damaged;
    const at: usize = std.math.cast(usize, off) orelse return error.Damaged;
    const to: usize = std.math.cast(usize, end) orelse return error.Damaged;
    return buf[at..to];
}

fn readInt(comptime T: type, endian: std.builtin.Endian, buf: []const u8, off: u64) ParseError!T {
    const bytes = try span(buf, off, @sizeOf(T));
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], endian);
}

fn readAddr(class: Class, buf: []const u8, off: u64) ParseError!u64 {
    if (class.bits == 64) return readInt(u64, class.endian, buf, off);
    return @as(u64, try readInt(u32, class.endian, buf, off));
}

/// The dynamic-linking facts of the ELF file open as `fd`. ELF32 and ELF64,
/// little- and big-endian, are read. Every string is copied into `a`.
pub fn parse(a: Allocator, fd: sys.fd_t) ParseError!Elf {
    var eh: [64]u8 = undefined;
    readAt(fd, eh[0..16], 0) catch |e| return if (e == error.Truncated) error.NotElf64 else e;
    if (!std.mem.eql(u8, eh[0..4], "\x7fELF")) return error.NotElf64;
    const class = try Class.identify(eh[0..16]);
    const ehsize: usize = if (class.bits == 64) 64 else 52;
    if (ehsize > 16) {
        readAt(fd, eh[16..ehsize], 16) catch |e| return e;
    }
    var elf: Elf = .{ .machine = try readInt(u16, class.endian, eh[0..ehsize], 18) };
    const phoff = try readAddr(class, eh[0..ehsize], if (class.bits == 64) 32 else 28);
    const phentsize = try readInt(u16, class.endian, eh[0..ehsize], if (class.bits == 64) 54 else 42);
    const phnum = try readInt(u16, class.endian, eh[0..ehsize], if (class.bits == 64) 56 else 44);
    const ph_min: u16 = if (class.bits == 64) 56 else 32;
    if (phentsize < ph_min or phnum > max_phnum) return error.Damaged;

    var phdrs: std.ArrayList(Phdr) = .empty;
    defer phdrs.deinit(a);
    var ph: [56]u8 = undefined;
    const ph_read: usize = ph_min;
    for (0..phnum) |i| {
        const off = try add(phoff, try mul(@as(u64, @intCast(i)), phentsize));
        try readAt(fd, ph[0..ph_read], off);
        const ph_off: u64 = if (class.bits == 64) 8 else 4;
        const ph_vaddr: u64 = if (class.bits == 64) 16 else 8;
        const ph_filesz: u64 = if (class.bits == 64) 32 else 16;
        try phdrs.append(a, .{
            .type = try readInt(u32, class.endian, ph[0..ph_read], 0),
            .offset = try readAddr(class, ph[0..ph_read], ph_off),
            .vaddr = try readAddr(class, ph[0..ph_read], ph_vaddr),
            .filesz = try readAddr(class, ph[0..ph_read], ph_filesz),
        });
    }
    var dyn: ?Phdr = null;
    for (phdrs.items) |p| switch (p.type) {
        pt_interp => {
            if (p.filesz == 0 or p.filesz > 4096) return error.Damaged;
            const n: usize = std.math.cast(usize, p.filesz) orelse return error.Damaged;
            const buf = try a.alloc(u8, n);
            errdefer a.free(buf);
            try readAt(fd, buf, p.offset);
            const interp = std.mem.sliceTo(buf, 0);
            if (interp.len == buf.len) return error.Damaged;
            elf.interp = interp;
        },
        pt_dynamic => dyn = p,
        else => {},
    };
    const d = dyn orelse return elf; // a static program
    if (d.filesz > max_dynamic) return error.Damaged;
    const raw_len: usize = std.math.cast(usize, d.filesz) orelse return error.Damaged;
    const raw = try a.alloc(u8, raw_len);
    defer a.free(raw);
    try readAt(fd, raw, d.offset);

    var strtab_vaddr: ?u64 = null;
    var strsz: u64 = 0;
    var needed_offs: std.ArrayList(u64) = .empty;
    defer needed_offs.deinit(a);
    var rpath_off: ?u64 = null;
    var runpath_off: ?u64 = null;
    const step = class.word() * 2;
    var i: u64 = 0;
    while (true) {
        const next = add(i, step) catch return error.Damaged;
        if (next > @as(u64, raw.len)) break;
        const tag = try readAddr(class, raw, i);
        const val = try readAddr(class, raw, try add(i, class.word()));
        i = next;
        switch (tag) {
            dt_null => break,
            dt_needed => try needed_offs.append(a, val),
            dt_strtab => strtab_vaddr = val,
            dt_strsz => strsz = val,
            dt_rpath => rpath_off = val,
            dt_runpath => runpath_off = val,
            else => {},
        }
    }
    const sv = strtab_vaddr orelse return elf;
    if (strsz == 0 or strsz > max_strtab) return error.Damaged;
    // DT_STRTAB is an address; the PT_LOAD segment holding it gives the offset.
    const str_end = try add(sv, strsz);
    const file_off = for (phdrs.items) |p| {
        const load_end = std.math.add(u64, p.vaddr, p.filesz) catch continue;
        if (p.type == pt_load and sv >= p.vaddr and str_end <= load_end) {
            break try add(p.offset, sv - p.vaddr);
        }
    } else return error.Damaged;
    const str_len: usize = std.math.cast(usize, strsz) orelse return error.Damaged;
    const strtab = try a.alloc(u8, str_len);
    defer a.free(strtab);
    try readAt(fd, strtab, file_off);
    const str = struct {
        fn at(al: Allocator, t: []const u8, off: u64) ParseError![]const u8 {
            if (off >= @as(u64, t.len)) return error.Damaged;
            const start: usize = @intCast(off);
            const s = std.mem.sliceTo(t[start..], 0);
            if (s.len == t.len - start) return error.Damaged; // no terminating NUL
            return al.dupe(u8, s);
        }
    }.at;
    var needed: std.ArrayList([]const u8) = .empty;
    errdefer needed.deinit(a);
    for (needed_offs.items) |o| try needed.append(a, try str(a, strtab, o));
    elf.needed = try needed.toOwnedSlice(a);
    if (rpath_off) |o| elf.rpath = try str(a, strtab, o);
    if (runpath_off) |o| elf.runpath = try str(a, strtab, o);
    return elf;
}

/// The ELF machine of this build, which is the node's.
pub fn hostMachine() u16 {
    return switch (builtin.cpu.arch) {
        .x86_64 => 62,
        .aarch64 => 183,
        .riscv64 => 243,
        else => 0,
    };
}

/// The name `check` prints for the ELF machine `m`: `x86_64`, `aarch64`,
/// `riscv64`, `i386`, `arm`, or "another architecture".
pub fn machineName(m: u16) []const u8 {
    return switch (m) {
        62 => "x86_64",
        183 => "aarch64",
        243 => "riscv64",
        3 => "i386",
        40 => "arm",
        else => "another architecture",
    };
}

/// The loader's root directory from `PT_INTERP` (`dirname(dirname(interp))`),
/// or `"/"` when the interpreter path has fewer than two parent directories.
pub fn loaderRoot(interp: []const u8) []const u8 {
    const libdir = std.fs.path.dirname(interp) orelse return "/";
    return std.fs.path.dirname(libdir) orelse "/";
}

fn isOriginWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// `dir` with $ORIGIN and ${ORIGIN} replaced by `origin`.
pub fn expandOrigin(a: Allocator, dir: []const u8, origin: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < dir.len) {
        if (std.mem.startsWith(u8, dir[i..], "${ORIGIN}")) {
            try out.appendSlice(a, origin);
            i += "${ORIGIN}".len;
        } else if (std.mem.startsWith(u8, dir[i..], "$ORIGIN") and
            (i + "$ORIGIN".len == dir.len or !isOriginWordChar(dir[i + "$ORIGIN".len])))
        {
            try out.appendSlice(a, origin);
            i += "$ORIGIN".len;
        } else {
            try out.append(a, dir[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

/// The CPU target of an EESSI software tree a path lies in: the parts
/// after `/software/linux/` up to the next `software`, `modules` or `accel`,
/// as EESSI and EESSI-extend lay out their trees; null outside one.
pub fn targetOf(path: []const u8) ?[]const u8 {
    const key = "/software/linux/";
    const at = std.mem.indexOf(u8, path, key) orelse return null;
    const rest = path[at + key.len ..];
    var end: usize = 0;
    var it = std.mem.splitScalar(u8, rest, '/');
    var parts: usize = 0;
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "software") or std.mem.eql(u8, part, "modules") or std.mem.eql(u8, part, "accel")) break;
        if (part.len == 0) return null;
        end += part.len + @intFromBool(parts > 0);
        parts += 1;
        if (parts > 3) return null;
    } else return null;
    if (parts < 2) return null;
    return rest[0..end];
}

/// A host directory the EESSI compatibility layer replaces.
pub fn isHostPath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    var rest = path;
    while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const first = rest[0..end];
    return std.mem.eql(u8, first, "lib") or std.mem.eql(u8, first, "lib64") or std.mem.eql(u8, first, "usr");
}

/// One ld.so.conf file: the directories it names go to `dirs` and the
/// patterns of its `include` lines to `includes`, in file order.
pub fn parseLdSoConf(a: Allocator, text: []const u8, dirs: *std.ArrayList([]const u8), includes: *std.ArrayList([]const u8)) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "include") and line.len > 7 and (line[7] == ' ' or line[7] == '\t')) {
            var pats = std.mem.tokenizeAny(u8, line[7..], " \t");
            while (pats.next()) |pat| try includes.append(a, pat);
        } else if (line[0] == '/') {
            try dirs.append(a, line);
        }
    }
}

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

    inc.clearRetainingCapacity();
    try parseLdSoConf(a, "include /etc/ld.so.conf.d/*.conf\t /opt/ld/*.conf\n", &dirs, &inc);
    try std.testing.expectEqual(@as(usize, 2), inc.items.len);
    try std.testing.expectEqualStrings("/etc/ld.so.conf.d/*.conf", inc.items[0]);
    try std.testing.expectEqualStrings("/opt/ld/*.conf", inc.items[1]);
}

test "targetOf reads EESSI and EESSI-extend trees" {
    try std.testing.expectEqualStrings("x86_64/amd/zen4", targetOf("/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/amd/zen4/software/FFTW/3.3.10-GCC-15.2.0/lib").?);
    try std.testing.expectEqualStrings("aarch64/neoverse_v1", targetOf("/home/u/.local/eessi/versions/2026.06/software/linux/aarch64/neoverse_v1/software/GSL/2.8/lib").?);
    try std.testing.expectEqualStrings("x86_64/amd/zen4", targetOf("/x/software/linux/x86_64/amd/zen4/accel/nvidia/cc90/software/CUDA/lib64").?);
    try std.testing.expect(targetOf("/usr/lib64") == null);
    try std.testing.expect(targetOf("/x/software/linux/x86_64") == null);
    try std.testing.expect(targetOf("/x/software/linux/a/b/c/d/software/y") == null);
}

test "expandOrigin" {
    const a = std.testing.allocator;
    const x = try expandOrigin(a, "$ORIGIN/../lib:${ORIGIN}", "/opt/p/bin");
    defer a.free(x);
    try std.testing.expectEqualStrings("/opt/p/bin/../lib:/opt/p/bin", x);

    const suffix = try expandOrigin(a, "$ORIGIN_extra/lib:$ORIGIN2:$ORIGIN-extra/lib:${ORIGIN}_extra/lib", "/opt/p/bin");
    defer a.free(suffix);
    try std.testing.expectEqualStrings("$ORIGIN_extra/lib:$ORIGIN2:/opt/p/bin-extra/lib:/opt/p/bin_extra/lib", suffix);
}

test "loaderRoot extracts the parent of the interpreter's library directory" {
    try std.testing.expectEqualStrings(
        "/cvmfs/software.eessi.io/versions/2026.06/compat/linux/x86_64",
        loaderRoot("/cvmfs/software.eessi.io/versions/2026.06/compat/linux/x86_64/lib64/ld-linux-x86-64.so.2"),
    );
    try std.testing.expectEqualStrings("/", loaderRoot("/lib64/ld-linux-x86-64.so.2"));
    try std.testing.expectEqualStrings("/", loaderRoot("ld-linux-x86-64.so.2"));
}

test "host paths" {
    try std.testing.expect(isHostPath("/usr/lib64"));
    try std.testing.expect(isHostPath("/lib"));
    try std.testing.expect(isHostPath("//usr/lib64"));
    try std.testing.expect(isHostPath("///lib//x86_64-linux-gnu"));
    try std.testing.expect(!isHostPath("/library"));
    try std.testing.expect(!isHostPath("/cvmfs/software.eessi.io/versions/2026.06/compat/linux/x86_64/usr/lib64"));
}

test "parse reads this test binary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fd = try sys.openat(fsx.cwd, "/proc/self/exe", .{}, 0);
    defer sys.close(fd);
    const elf = try parse(arena.allocator(), fd);
    try std.testing.expectEqual(hostMachine(), elf.machine);
}

test "parse rejects wrapping DT_STRTAB bounds instead of saturating" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf = std.mem.zeroes([256]u8);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2; // ELFCLASS64
    buf[5] = 1; // ELFDATA2LSB
    std.mem.writeInt(u16, buf[18..20], 62, .little); // x86_64
    std.mem.writeInt(u64, buf[32..40], 64, .little); // phoff
    std.mem.writeInt(u16, buf[54..56], 56, .little); // phentsize
    std.mem.writeInt(u16, buf[56..58], 2, .little); // phnum

    // PHDR 0: PT_LOAD covering [max-8, max], file offset 0, filesz 8
    std.mem.writeInt(u32, buf[64..68], pt_load, .little);
    std.mem.writeInt(u64, buf[64 + 8 ..][0..8], 0, .little);
    std.mem.writeInt(u64, buf[64 + 16 ..][0..8], std.math.maxInt(u64) - 8, .little);
    std.mem.writeInt(u64, buf[64 + 32 ..][0..8], 8, .little);

    // PHDR 1: PT_DYNAMIC at offset 176, filesz 48
    std.mem.writeInt(u32, buf[120..124], pt_dynamic, .little);
    std.mem.writeInt(u64, buf[120 + 8 ..][0..8], 176, .little);
    std.mem.writeInt(u64, buf[120 + 32 ..][0..8], 48, .little);

    // Dynamic entries: DT_STRTAB = max-4, DT_STRSZ = 16 (overflows u64!), DT_NULL
    std.mem.writeInt(i64, buf[176..184], dt_strtab, .little);
    std.mem.writeInt(u64, buf[184..192], std.math.maxInt(u64) - 4, .little);
    std.mem.writeInt(i64, buf[192..200], dt_strsz, .little);
    std.mem.writeInt(u64, buf[200..208], 16, .little);
    std.mem.writeInt(i64, buf[208..216], dt_null, .little);

    const tmp_path = try std.fmt.allocPrint(a, ".zig-cache/elf-wrap-{d}.bin", .{linux.getpid()});
    {
        const wfd = try sys.openat(fsx.cwd, tmp_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        defer sys.close(wfd);
        try sys.writeAll(wfd, &buf);
    }
    var zb: [sys.path_max:0]u8 = undefined;
    const ztmp = try sys.z(&zb, tmp_path);
    defer _ = linux.unlinkat(linux.AT.FDCWD, ztmp.ptr, 0);
    const fd = try sys.openat(fsx.cwd, tmp_path, .{}, 0);
    defer sys.close(fd);
    try std.testing.expectError(error.Damaged, parse(a, fd));
}

test "parse rejects PT_INTERP without a terminating NUL byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf = std.mem.zeroes([160]u8);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2; // ELFCLASS64
    buf[5] = 1; // ELFDATA2LSB
    std.mem.writeInt(u16, buf[18..20], 62, .little); // x86_64
    std.mem.writeInt(u64, buf[32..40], 64, .little); // phoff
    std.mem.writeInt(u16, buf[54..56], 56, .little); // phentsize
    std.mem.writeInt(u16, buf[56..58], 1, .little); // phnum

    std.mem.writeInt(u32, buf[64..68], pt_interp, .little);
    std.mem.writeInt(u64, buf[64 + 8 ..][0..8], 128, .little); // offset
    std.mem.writeInt(u64, buf[64 + 32 ..][0..8], 6, .little); // filesz
    @memcpy(buf[128..134], "no-nul");

    const tmp_path = try std.fmt.allocPrint(a, ".zig-cache/elf-interp-{d}.bin", .{linux.getpid()});
    {
        const wfd = try sys.openat(fsx.cwd, tmp_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        defer sys.close(wfd);
        try sys.writeAll(wfd, &buf);
    }
    var zb: [sys.path_max:0]u8 = undefined;
    const ztmp = try sys.z(&zb, tmp_path);
    defer _ = linux.unlinkat(linux.AT.FDCWD, ztmp.ptr, 0);
    const fd = try sys.openat(fsx.cwd, tmp_path, .{}, 0);
    defer sys.close(fd);
    try std.testing.expectError(error.Damaged, parse(a, fd));
}

/// Symbols a static glibc still resolves through the compatibility prefix.
pub const watched_symbols = [_][]const u8{
    "getaddrinfo", "gethostbyname", "getpwnam",  "getpwuid", "getgrnam",
    "iconv_open",  "setlocale",     "newlocale", "dlopen",
};

/// Path fragments libc bakes in for those lookups. A stripped file has no
/// symbol table, so `check --static` looks for these instead.
pub const baked_markers = [_][]const u8{ "nsswitch.conf", "gconv-modules", "locale-archive" };

/// What a static check can say about one file, besides its program headers.
pub const StaticNotes = struct {
    /// True when a `.symtab` section was read.
    symtab: bool = false,
    /// Watched symbols present in `.symtab`.
    symbols: []const []const u8 = &.{},
    /// Baked path markers present in the file bytes.
    markers: []const []const u8 = &.{},
    /// How many times the bytes `/cvmfs` occur.
    cvmfs_count: usize = 0,
    /// Up to three distinct `/cvmfs` strings.
    cvmfs_first: []const []const u8 = &.{},
};

const max_static_file = 64 * 1024 * 1024;
const sht_symtab = 2;
const sht_strtab = 3;

fn pathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '/' or c == '.' or c == '_' or c == '-' or c == '+';
}

/// One pread, short at EOF. A failed read is `Damaged`.
fn preadSome(fd: sys.fd_t, buf: []u8, off: u64) ParseError!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const at = std.math.add(u64, off, done) catch return error.Damaged;
        if (at > std.math.maxInt(i64)) return error.Damaged;
        const rc = linux.pread(fd, buf[done..].ptr, buf.len - done, @intCast(at));
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Damaged,
        }
        if (rc == 0) return done;
        done += rc;
    }
    return done;
}

/// Read `/cvmfs` strings and baked markers from the whole file, in chunks,
/// and the symbol table from its own file offsets. A file with no section
/// headers yields the string notes, with `symtab` false.
pub fn staticNotes(a: Allocator, fd: sys.fd_t) ParseError!StaticNotes {
    var notes = try stringNotesFd(a, fd);
    errdefer {
        a.free(notes.symbols);
        a.free(notes.markers);
        for (notes.cvmfs_first) |s| a.free(s);
        a.free(notes.cvmfs_first);
    }
    const list = (try symtabNamesFd(a, fd)) orelse return notes;
    defer {
        for (list) |n| a.free(n);
        a.free(list);
    }
    const watched = try watchedSymbols(a, list);
    a.free(notes.symbols);
    notes.symbols = watched;
    notes.symtab = true;
    return notes;
}

/// Longer than a `/cvmfs` sample (80 bytes) and any baked marker, so a
/// string that crosses a chunk is whole in the next window.
const string_overlap = 128;
const string_chunk = 1 << 16;

fn stringNotesFd(a: Allocator, fd: sys.fd_t) ParseError!StaticNotes {
    var count: usize = 0;
    var markers: std.ArrayList([]const u8) = .empty;
    errdefer markers.deinit(a);
    var samples: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (samples.items) |s| a.free(s);
        samples.deinit(a);
    }
    var carry: [string_overlap]u8 = undefined;
    var carry_len: usize = 0;
    var off: u64 = 0;
    var window: [string_chunk + string_overlap]u8 = undefined;
    while (true) {
        if (carry_len > 0) @memcpy(window[0..carry_len], carry[0..carry_len]);
        const got = try preadSome(fd, window[carry_len..][0..string_chunk], off);
        const n = carry_len + got;
        const last = got < string_chunk;
        const record_end: usize = if (last) n else n - string_overlap;
        if (n > 0) try absorbStrings(a, &count, &markers, &samples, window[0..n], record_end);
        if (last) break;
        const tail = n - string_overlap;
        @memcpy(carry[0..string_overlap], window[tail..][0..string_overlap]);
        carry_len = string_overlap;
        off = std.math.add(u64, off, got) catch return error.Damaged;
    }
    return .{
        .cvmfs_count = count,
        .markers = try markers.toOwnedSlice(a),
        .cvmfs_first = try samples.toOwnedSlice(a),
    };
}

fn watchedSymbols(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    var symbols: std.ArrayList([]const u8) = .empty;
    errdefer symbols.deinit(a);
    for (list) |name| {
        const bare = if (std.mem.indexOfScalar(u8, name, '@')) |cut| name[0..cut] else name;
        for (watched_symbols) |want| if (std.mem.eql(u8, bare, want)) {
            var got = false;
            for (symbols.items) |old| if (std.mem.eql(u8, old, want)) {
                got = true;
                break;
            };
            if (!got) try symbols.append(a, want);
        };
    }
    return try symbols.toOwnedSlice(a);
}

fn absorbStrings(
    a: Allocator,
    count: *usize,
    markers: *std.ArrayList([]const u8),
    samples: *std.ArrayList([]const u8),
    buf: []const u8,
    limit: usize,
) ParseError!void {
    const end = @min(limit, buf.len);
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, buf, at, "/cvmfs")) |i| {
        if (i >= end) break;
        count.* += 1;
        var stop = i;
        while (stop < buf.len and stop - i < 80 and pathChar(buf[stop])) stop += 1;
        const sample = buf[i..stop];
        var seen = false;
        for (samples.items) |old| if (std.mem.eql(u8, old, sample)) {
            seen = true;
            break;
        };
        if (!seen and samples.items.len < 3) try samples.append(a, try a.dupe(u8, sample));
        at = i + "/cvmfs".len;
    }
    for (baked_markers) |mark| {
        var got = false;
        for (markers.items) |old| if (std.mem.eql(u8, old, mark)) {
            got = true;
            break;
        };
        if (got) continue;
        if (std.mem.indexOf(u8, buf, mark)) |i| {
            if (i < end) try markers.append(a, mark);
        }
    }
}

fn stringNotes(a: Allocator, buf: []const u8) ParseError!StaticNotes {
    var notes: StaticNotes = .{};
    var markers: std.ArrayList([]const u8) = .empty;
    errdefer markers.deinit(a);
    var samples: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (samples.items) |s| a.free(s);
        samples.deinit(a);
    }
    try absorbStrings(a, &notes.cvmfs_count, &markers, &samples, buf, buf.len);
    notes.markers = try markers.toOwnedSlice(a);
    notes.cvmfs_first = try samples.toOwnedSlice(a);
    return notes;
}

fn notesFrom(a: Allocator, buf: []const u8) ParseError!StaticNotes {
    var notes = try stringNotes(a, buf);
    errdefer {
        a.free(notes.markers);
        for (notes.cvmfs_first) |s| a.free(s);
        a.free(notes.cvmfs_first);
    }
    const list = (try symtabNames(a, buf)) orelse return notes;
    defer {
        for (list) |n| a.free(n);
        a.free(list);
    }
    notes.symtab = true;
    notes.symbols = try watchedSymbols(a, list);
    return notes;
}

fn fileLen(fd: sys.fd_t) ParseError!u64 {
    const st = fsx.fstat(fd) catch return error.Damaged;
    return st.size;
}

fn readSection(fd: sys.fd_t, buf: []u8, off: u64) ParseError!void {
    readAt(fd, buf, off) catch |e| return if (e == error.Truncated) error.Damaged else e;
}

/// Section count for a header table that fits in `file_len` and in 64 MiB.
/// `e_shnum` 0 takes `section0_size`, which is `sh_size` of section 0: the
/// ELF rule when the count does not fit in `e_shnum`. Null when the file has
/// no sections or the table runs past `file_len`.
fn sectionTable(e_shnum: u16, section0_size: ?u64, shentsize: u64, shoff: u64, file_len: u64) ParseError!?u64 {
    const shnum: u64 = if (e_shnum != 0) e_shnum else (section0_size orelse return error.Damaged);
    if (shnum == 0) return null;
    const table_bytes = try mul(shnum, shentsize);
    if (table_bytes > max_static_file) return error.Damaged;
    const table_end = try add(shoff, table_bytes);
    if (table_end > file_len) return null;
    return shnum;
}

/// `SHT_SYMTAB` names, read at the offsets in the section headers.
/// `e_shnum` 0 means the count is `sh_size` of section 0. The header table
/// is capped at 64 MiB. Headers that sit past the first 64 MiB are still
/// read. A size field that cannot be read, or a table bigger than 64 MiB,
/// is `Damaged`. A table that runs past the end of the file is absent.
fn symtabNamesFd(a: Allocator, fd: sys.fd_t) ParseError!?[]const []const u8 {
    const file_len = try fileLen(fd);
    var eh: [64]u8 = undefined;
    readAt(fd, eh[0..16], 0) catch |e| return if (e == error.Truncated) null else e;
    if (!std.mem.eql(u8, eh[0..4], "\x7fELF")) return null;
    const class = Class.identify(eh[0..16]) catch return null;
    const ehsize: usize = if (class.bits == 64) 64 else 52;
    if (ehsize > 16) readAt(fd, eh[16..ehsize], 16) catch |e| return if (e == error.Truncated) null else e;
    const hdr = eh[0..ehsize];
    const shoff = try readAddr(class, hdr, if (class.bits == 64) 40 else 32);
    const shentsize = try readInt(u16, class.endian, hdr, if (class.bits == 64) 58 else 46);
    const e_shnum = try readInt(u16, class.endian, hdr, if (class.bits == 64) 60 else 48);
    const sh_min: u64 = if (class.bits == 64) 64 else 40;
    if (shoff == 0 or shentsize < sh_min) return null;
    const section0: ?u64 = if (e_shnum != 0) null else blk: {
        const size_at: u64 = if (class.bits == 64) 32 else 20;
        const at = add(shoff, size_at) catch return error.Damaged;
        const need: u64 = if (class.bits == 64) 8 else 4;
        const end = add(at, need) catch return error.Damaged;
        if (end > file_len) return error.Damaged;
        var tmp: [8]u8 = undefined;
        try readSection(fd, tmp[0..@intCast(need)], at);
        break :blk if (class.bits == 64)
            std.mem.readInt(u64, tmp[0..8], class.endian)
        else
            @as(u64, std.mem.readInt(u32, tmp[0..4], class.endian));
    };
    const shnum = (try sectionTable(e_shnum, section0, shentsize, shoff, file_len)) orelse return null;
    const hdr_len: usize = if (class.bits == 64) 64 else 40;
    var sym_off: u64 = 0;
    var sym_size: u64 = 0;
    const sym_min: u64 = if (class.bits == 64) 24 else 16;
    var sym_entsize: u64 = sym_min;
    var str_index: u32 = 0;
    var found = false;
    var i: u64 = 0;
    while (i < shnum) : (i += 1) {
        const off = try add(shoff, try mul(i, shentsize));
        var sh: [64]u8 = undefined;
        try readSection(fd, sh[0..hdr_len], off);
        const kind = try readInt(u32, class.endian, sh[0..hdr_len], 4);
        if (kind != sht_symtab) continue;
        sym_off = try readAddr(class, sh[0..hdr_len], if (class.bits == 64) 24 else 16);
        sym_size = try readAddr(class, sh[0..hdr_len], if (class.bits == 64) 32 else 20);
        str_index = try readInt(u32, class.endian, sh[0..hdr_len], if (class.bits == 64) 40 else 24);
        const ent = try readAddr(class, sh[0..hdr_len], if (class.bits == 64) 56 else 36);
        if (ent != 0) sym_entsize = ent;
        found = true;
        break;
    }
    if (!found) return null;
    if (@as(u64, str_index) >= shnum) return error.Damaged;
    const soff = try add(shoff, try mul(str_index, shentsize));
    var strh: [64]u8 = undefined;
    try readSection(fd, strh[0..hdr_len], soff);
    const str_off = try readAddr(class, strh[0..hdr_len], if (class.bits == 64) 24 else 16);
    const str_size = try readAddr(class, strh[0..hdr_len], if (class.bits == 64) 32 else 20);
    const str_end = add(str_off, str_size) catch return error.Damaged;
    const sym_end = add(sym_off, sym_size) catch return error.Damaged;
    if (str_end > file_len or sym_end > file_len) return error.Damaged;
    if (sym_entsize < sym_min) return error.Damaged;
    if (str_size > max_static_file or sym_size > max_static_file) return error.Damaged;
    const str_n: usize = std.math.cast(usize, str_size) orelse return error.Damaged;
    const sym_n: usize = std.math.cast(usize, sym_size) orelse return error.Damaged;
    const strtab = try a.alloc(u8, str_n);
    defer a.free(strtab);
    const sym = try a.alloc(u8, sym_n);
    defer a.free(sym);
    try readSection(fd, strtab, str_off);
    try readSection(fd, sym, sym_off);
    const names = try symbolNames(a, class, sym, strtab, sym_entsize, sym_min);
    return names;
}

fn symbolNames(a: Allocator, class: Class, sym: []const u8, strtab: []const u8, entsize: u64, sym_min: u64) ParseError![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    var pos: u64 = 0;
    while (true) {
        const ent_end = add(pos, sym_min) catch return error.Damaged;
        if (ent_end > sym.len) break;
        const ent_at: usize = std.math.cast(usize, pos) orelse return error.Damaged;
        const name_off = try readInt(u32, class.endian, sym, ent_at);
        if (@as(u64, name_off) >= @as(u64, strtab.len)) return error.Damaged;
        const name = std.mem.sliceTo(strtab[name_off..], 0);
        if (name.len != 0) {
            if (name.len == strtab.len - name_off) return error.Damaged;
            try names.append(a, try a.dupe(u8, name));
        }
        pos = add(pos, entsize) catch return error.Damaged;
    }
    return try names.toOwnedSlice(a);
}

/// Names in `SHT_SYMTAB`, or null when the file has no such section.
/// ELF32 and ELF64, little- and big-endian, are read. An offset that
/// overflows is `Damaged`.
fn symtabNames(a: Allocator, buf: []const u8) ParseError!?[]const []const u8 {
    if (buf.len < 16 or !std.mem.eql(u8, buf[0..4], "\x7fELF")) return null;
    const class = Class.identify(buf) catch return null;
    const ehsize: usize = if (class.bits == 64) 64 else 52;
    if (buf.len < ehsize) return null;
    const shoff = try readAddr(class, buf, if (class.bits == 64) 40 else 32);
    const shentsize = try readInt(u16, class.endian, buf, if (class.bits == 64) 58 else 46);
    const e_shnum = try readInt(u16, class.endian, buf, if (class.bits == 64) 60 else 48);
    const sh_min: u64 = if (class.bits == 64) 64 else 40;
    if (shoff == 0 or shentsize < sh_min) return null;
    const section0: ?u64 = if (e_shnum != 0) null else blk: {
        const size_at: u64 = if (class.bits == 64) 32 else 20;
        break :blk readAddr(class, buf, add(shoff, size_at) catch return error.Damaged) catch return error.Damaged;
    };
    const shnum = (try sectionTable(e_shnum, section0, shentsize, shoff, buf.len)) orelse return null;
    var sym_off: u64 = 0;
    var sym_size: u64 = 0;
    const sym_min: u64 = if (class.bits == 64) 24 else 16;
    var sym_entsize: u64 = sym_min;
    var str_index: u32 = 0;
    var found = false;
    var i: u64 = 0;
    while (i < shnum) : (i += 1) {
        const off = try add(shoff, try mul(i, shentsize));
        const kind = try readInt(u32, class.endian, buf, try add(off, 4));
        if (kind != sht_symtab) continue;
        sym_off = try readAddr(class, buf, try add(off, if (class.bits == 64) 24 else 16));
        sym_size = try readAddr(class, buf, try add(off, if (class.bits == 64) 32 else 20));
        str_index = try readInt(u32, class.endian, buf, try add(off, if (class.bits == 64) 40 else 24));
        const ent = try readAddr(class, buf, try add(off, if (class.bits == 64) 56 else 36));
        if (ent != 0) sym_entsize = ent;
        found = true;
        break;
    }
    if (!found) return null;
    if (@as(u64, str_index) >= shnum) return error.Damaged;
    const soff = try add(shoff, try mul(str_index, shentsize));
    const str_off = try readAddr(class, buf, try add(soff, if (class.bits == 64) 24 else 16));
    const str_size = try readAddr(class, buf, try add(soff, if (class.bits == 64) 32 else 20));
    const str_end = add(str_off, str_size) catch return error.Damaged;
    const sym_end = add(sym_off, sym_size) catch return error.Damaged;
    if (str_end > buf.len or sym_end > buf.len) return error.Damaged;
    if (sym_entsize < sym_min) return error.Damaged;
    const strtab = try span(buf, str_off, str_size);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(a);
    var pos: u64 = 0;
    while (true) {
        const ent_end = add(pos, sym_min) catch return error.Damaged;
        if (ent_end > sym_size) break;
        const ent_at = try add(sym_off, pos);
        const name_off = try readInt(u32, class.endian, buf, ent_at);
        if (@as(u64, name_off) >= @as(u64, strtab.len)) return error.Damaged;
        const name = std.mem.sliceTo(strtab[name_off..], 0);
        if (name.len != 0) {
            if (name.len == strtab.len - name_off) return error.Damaged;
            try names.append(a, try a.dupe(u8, name));
        }
        pos = add(pos, sym_entsize) catch return error.Damaged;
    }
    return try names.toOwnedSlice(a);
}

test "static notes read a symbol table, baked paths and /cvmfs strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const buf = try syntheticStatic(a, true);
    const notes = try notesFrom(a, buf);
    try std.testing.expect(notes.symtab);
    try std.testing.expectEqual(@as(usize, 1), notes.symbols.len);
    try std.testing.expectEqualStrings("getaddrinfo", notes.symbols[0]);
    try std.testing.expect(notes.cvmfs_count >= 1);
    try std.testing.expect(std.mem.startsWith(u8, notes.cvmfs_first[0], "/cvmfs/"));
    try std.testing.expectEqualStrings("nsswitch.conf", notes.markers[0]);

    const stripped = try syntheticStatic(a, false);
    const bare = try notesFrom(a, stripped);
    try std.testing.expect(!bare.symtab);
    try std.testing.expectEqual(@as(usize, 0), bare.symbols.len);
    try std.testing.expectEqualStrings("nsswitch.conf", bare.markers[0]);
    try std.testing.expect(bare.cvmfs_count >= 1);

    const path = try std.fmt.allocPrint(a, ".zig-cache/elf-notes-{d}.bin", .{linux.getpid()});
    const wfd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try sys.writeAll(wfd, buf);
    sys.close(wfd);
    var zb: [sys.path_max:0]u8 = undefined;
    const zpath = try sys.z(&zb, path);
    defer _ = linux.unlinkat(linux.AT.FDCWD, zpath.ptr, 0);
    const fd = try sys.openat(fsx.cwd, path, .{}, 0);
    defer sys.close(fd);
    const from_fd = try staticNotes(a, fd);
    try std.testing.expect(from_fd.symtab);
    try std.testing.expectEqualStrings("getaddrinfo", from_fd.symbols[0]);
    try std.testing.expect(from_fd.cvmfs_count >= 1);
    try std.testing.expectEqualStrings("nsswitch.conf", from_fd.markers[0]);
}

test "section headers past 64MiB still yield the symbol table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, ".zig-cache/elf-wide-{d}.bin", .{linux.getpid()});
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600);
    defer sys.close(fd);
    var zb: [sys.path_max:0]u8 = undefined;
    const zpath = try sys.z(&zb, path);
    defer _ = linux.unlinkat(linux.AT.FDCWD, zpath.ptr, 0);
    const shoff: u64 = max_static_file + 64;
    const shnum: u16 = 4;
    const shentsize: u16 = 64;
    const shstr = "\x00.shstrtab\x00.strtab\x00.symtab\x00";
    const strs = "\x00getaddrinfo\x00";
    const shstr_at: u64 = shoff + @as(u64, shnum) * shentsize;
    const str_at = shstr_at + shstr.len;
    const sym_at = str_at + strs.len;
    const planted = "/cvmfs/software/past nsswitch.conf";
    const tail_len: usize = @as(usize, @intCast(sym_at - shoff + 48)) + planted.len;
    const total: i64 = @intCast(shoff + tail_len);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.ftruncate(fd, total)));
    var eh = std.mem.zeroes([64]u8);
    @memcpy(eh[0..4], "\x7fELF");
    eh[4] = 2;
    eh[5] = 1;
    eh[6] = 1;
    std.mem.writeInt(u16, eh[16..18], 2, .little);
    std.mem.writeInt(u16, eh[18..20], 62, .little);
    std.mem.writeInt(u32, eh[20..24], 1, .little);
    std.mem.writeInt(u64, eh[40..48], shoff, .little);
    std.mem.writeInt(u16, eh[52..54], 64, .little);
    std.mem.writeInt(u16, eh[54..56], 56, .little);
    std.mem.writeInt(u16, eh[58..60], shentsize, .little);
    std.mem.writeInt(u16, eh[60..62], shnum, .little);
    std.mem.writeInt(u16, eh[62..64], 1, .little);
    try pwriteAll(fd, &eh, 0);
    const tail = try a.alloc(u8, tail_len);
    @memset(tail, 0);
    @memcpy(tail[@intCast(shstr_at - shoff)..][0..shstr.len], shstr);
    @memcpy(tail[@intCast(str_at - shoff)..][0..strs.len], strs);
    const sym_rel: usize = @intCast(sym_at - shoff);
    std.mem.writeInt(u32, tail[sym_rel + 24 ..][0..4], 1, .little);
    const put = struct {
        fn sh(b: []u8, index: u16, name: u32, kind: u32, offset: u64, size: u64, link: u32, entsize: u64) void {
            const at: usize = @as(usize, index) * 64;
            std.mem.writeInt(u32, b[at..][0..4], name, .little);
            std.mem.writeInt(u32, b[at + 4 ..][0..4], kind, .little);
            std.mem.writeInt(u64, b[at + 24 ..][0..8], offset, .little);
            std.mem.writeInt(u64, b[at + 32 ..][0..8], size, .little);
            std.mem.writeInt(u32, b[at + 40 ..][0..4], link, .little);
            std.mem.writeInt(u64, b[at + 56 ..][0..8], entsize, .little);
        }
    }.sh;
    put(tail, 1, 1, sht_strtab, shstr_at, shstr.len, 0, 0);
    put(tail, 2, 11, sht_strtab, str_at, strs.len, 0, 0);
    put(tail, 3, 19, sht_symtab, sym_at, 48, 2, 24);
    @memcpy(tail[tail.len - planted.len ..], planted);
    try pwriteAll(fd, tail, @intCast(shoff));
    const notes = try staticNotes(a, fd);
    try std.testing.expect(notes.symtab);
    try std.testing.expectEqual(@as(usize, 1), notes.symbols.len);
    try std.testing.expectEqualStrings("getaddrinfo", notes.symbols[0]);
    try std.testing.expect(notes.cvmfs_count >= 1);
    try std.testing.expect(std.mem.startsWith(u8, notes.cvmfs_first[0], "/cvmfs/software/past"));
    try std.testing.expectEqualStrings("nsswitch.conf", notes.markers[0]);
}

fn pwriteAll(fd: sys.fd_t, bytes: []const u8, off: i64) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = linux.pwrite(fd, bytes[done..].ptr, bytes.len - done, off + @as(i64, @intCast(done)));
        if (linux.errno(rc) != .SUCCESS or rc == 0) return error.Damaged;
        done += rc;
    }
}

/// A small ELF. `with_symtab` adds `.symtab` naming `getaddrinfo`. Both
/// forms carry `/cvmfs` and `nsswitch.conf` in the file.
fn syntheticStatic(a: Allocator, with_symtab: bool) ![]u8 {
    const shstr = "\x00.shstrtab\x00.strtab\x00.symtab\x00";
    const strs = "\x00getaddrinfo\x00";
    const payload = "/cvmfs/software.eessi.io/usr/lib/locale/locale-archive nsswitch.conf";
    const shnum: u16 = if (with_symtab) 4 else 1;
    const shoff: u64 = 64 + payload.len;
    const shentsize: u16 = 64;
    const tables = shoff + @as(u64, shnum) * shentsize;
    var extra: usize = 0;
    if (with_symtab) extra = shstr.len + strs.len + 24 * 2;
    const buf = try a.alloc(u8, @as(usize, @intCast(tables)) + extra);
    @memset(buf, 0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    buf[6] = 1;
    std.mem.writeInt(u16, buf[16..18], 2, .little);
    std.mem.writeInt(u16, buf[18..20], 62, .little);
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u16, buf[52..54], 64, .little);
    @memcpy(buf[64..][0..payload.len], payload);
    std.mem.writeInt(u64, buf[40..48], shoff, .little);
    std.mem.writeInt(u16, buf[58..60], shentsize, .little);
    std.mem.writeInt(u16, buf[60..62], shnum, .little);
    if (!with_symtab) return buf;
    std.mem.writeInt(u16, buf[62..64], 1, .little);
    const shstr_off = tables;
    const str_off = shstr_off + shstr.len;
    const sym_off = str_off + strs.len;
    @memcpy(buf[@intCast(shstr_off)..][0..shstr.len], shstr);
    @memcpy(buf[@intCast(str_off)..][0..strs.len], strs);
    std.mem.writeInt(u32, buf[@intCast(sym_off + 24)..][0..4], 1, .little);

    const Sh = struct {
        fn put(b: []u8, base: u64, index: u16, name: u32, kind: u32, offset: u64, size: u64, link: u32, entsize: u64) void {
            const at: usize = @intCast(base + @as(u64, index) * 64);
            std.mem.writeInt(u32, b[at..][0..4], name, .little);
            std.mem.writeInt(u32, b[at + 4 ..][0..4], kind, .little);
            std.mem.writeInt(u64, b[at + 24 ..][0..8], offset, .little);
            std.mem.writeInt(u64, b[at + 32 ..][0..8], size, .little);
            std.mem.writeInt(u32, b[at + 40 ..][0..4], link, .little);
            std.mem.writeInt(u64, b[at + 56 ..][0..8], entsize, .little);
        }
    };
    Sh.put(buf, shoff, 1, 1, sht_strtab, shstr_off, shstr.len, 0, 0);
    Sh.put(buf, shoff, 2, 11, sht_strtab, str_off, strs.len, 0, 0);
    Sh.put(buf, shoff, 3, 19, sht_symtab, sym_off, 48, 2, 24);
    return buf;
}

/// An ELF64 whose section table has `count` headers. `count_in_section0`
/// stores that count in section 0's `sh_size` and leaves `e_shnum` 0.
/// Section 2 is a symbol table naming `getaddrinfo`.
fn symtabFile(a: Allocator, count: u64, count_in_section0: bool) ![]u8 {
    const shentsize: u64 = 64;
    const shoff: u64 = 64;
    const strs = "\x00getaddrinfo\x00";
    const table = shoff + count * shentsize;
    const str_off = table;
    const sym_off = str_off + strs.len;
    const buf = try a.alloc(u8, @intCast(sym_off + 48));
    @memset(buf, 0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    buf[6] = 1;
    std.mem.writeInt(u16, buf[16..18], 2, .little);
    std.mem.writeInt(u16, buf[18..20], 62, .little);
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u16, buf[52..54], 64, .little);
    std.mem.writeInt(u16, buf[54..56], 56, .little);
    std.mem.writeInt(u64, buf[40..48], shoff, .little);
    std.mem.writeInt(u16, buf[58..60], @intCast(shentsize), .little);
    std.mem.writeInt(u16, buf[60..62], if (count_in_section0) 0 else @intCast(count), .little);
    if (count_in_section0) std.mem.writeInt(u64, buf[@intCast(shoff + 32)..][0..8], count, .little);
    @memcpy(buf[@intCast(str_off)..][0..strs.len], strs);
    std.mem.writeInt(u32, buf[@intCast(sym_off + 24)..][0..4], 1, .little);
    const Sh = struct {
        fn put(b: []u8, base: u64, index: u64, kind: u32, offset: u64, size: u64, link: u32, entsize: u64) void {
            const at: usize = @intCast(base + index * 64);
            std.mem.writeInt(u32, b[at + 4 ..][0..4], kind, .little);
            std.mem.writeInt(u64, b[at + 24 ..][0..8], offset, .little);
            std.mem.writeInt(u64, b[at + 32 ..][0..8], size, .little);
            std.mem.writeInt(u32, b[at + 40 ..][0..4], link, .little);
            std.mem.writeInt(u64, b[at + 56 ..][0..8], entsize, .little);
        }
    };
    Sh.put(buf, shoff, 1, sht_strtab, str_off, strs.len, 0, 0);
    Sh.put(buf, shoff, 2, sht_symtab, sym_off, 48, 1, 24);
    return buf;
}

test "more than 4096 sections still yield the symbol table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const direct = try symtabFile(a, 5013, false);
    const notes = try notesFrom(a, direct);
    try std.testing.expect(notes.symtab);
    try std.testing.expectEqual(@as(usize, 1), notes.symbols.len);
    try std.testing.expectEqualStrings("getaddrinfo", notes.symbols[0]);

    const path = try std.fmt.allocPrint(a, ".zig-cache/elf-shnum-{d}.bin", .{linux.getpid()});
    const wfd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try sys.writeAll(wfd, direct);
    sys.close(wfd);
    var zb: [sys.path_max:0]u8 = undefined;
    const zpath = try sys.z(&zb, path);
    defer _ = linux.unlinkat(linux.AT.FDCWD, zpath.ptr, 0);
    const fd = try sys.openat(fsx.cwd, path, .{}, 0);
    defer sys.close(fd);
    const from_fd = try staticNotes(a, fd);
    try std.testing.expect(from_fd.symtab);
    try std.testing.expectEqualStrings("getaddrinfo", from_fd.symbols[0]);

    // e_shnum is 0 and the real count, past 65535, is section 0's sh_size.
    const wide = try symtabFile(a, 65536, true);
    const from_zero = try notesFrom(a, wide);
    try std.testing.expect(from_zero.symtab);
    try std.testing.expectEqualStrings("getaddrinfo", from_zero.symbols[0]);
}

test "a section table bigger than 64MiB is damaged" {
    var buf = std.mem.zeroes([128]u8);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    std.mem.writeInt(u64, buf[40..48], 64, .little);
    std.mem.writeInt(u16, buf[58..60], 64, .little);
    const too_many: u64 = (max_static_file / 64) + 1;
    std.mem.writeInt(u64, buf[64 + 32 ..][0..8], too_many, .little);
    try std.testing.expectError(error.Damaged, notesFrom(std.testing.allocator, &buf));
}

fn parseBytes(a: Allocator, bytes: []const u8) !Elf {
    const path = try std.fmt.allocPrint(a, ".zig-cache/elf-class-{d}-{x}.bin", .{ linux.getpid(), @intFromPtr(bytes.ptr) });
    {
        const wfd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        defer sys.close(wfd);
        try sys.writeAll(wfd, bytes);
    }
    var zb: [sys.path_max:0]u8 = undefined;
    const zpath = try sys.z(&zb, path);
    defer _ = linux.unlinkat(linux.AT.FDCWD, zpath.ptr, 0);
    const fd = try sys.openat(fsx.cwd, path, .{}, 0);
    defer sys.close(fd);
    return parse(a, fd);
}

fn putNum(comptime T: type, buf: []u8, off: usize, endian: std.builtin.Endian, value: T) void {
    std.mem.writeInt(T, buf[off..][0..@sizeOf(T)], value, endian);
}

/// A small ELF of `bits` and `endian` with the dynamic facts the caller names.
fn classFile(a: Allocator, bits: u8, endian: std.builtin.Endian, interp: ?[]const u8, needed: ?[]const u8, rpath: ?[]const u8, runpath: ?[]const u8) ![]u8 {
    const eh: usize = if (bits == 64) 64 else 52;
    const ph: usize = if (bits == 64) 56 else 32;
    var nph: usize = 0;
    if (interp != null) nph += 1;
    const dynamic = needed != null or rpath != null or runpath != null;
    if (dynamic) nph += 2;
    var strs: std.ArrayList(u8) = .empty;
    defer strs.deinit(a);
    try strs.append(a, 0);
    const need_at: u64 = if (needed) |n| blk: {
        const at: u64 = @intCast(strs.items.len);
        try strs.appendSlice(a, n);
        try strs.append(a, 0);
        break :blk at;
    } else 0;
    const rpath_at: u64 = if (rpath) |n| blk: {
        const at: u64 = @intCast(strs.items.len);
        try strs.appendSlice(a, n);
        try strs.append(a, 0);
        break :blk at;
    } else 0;
    const run_at: u64 = if (runpath) |n| blk: {
        const at: u64 = @intCast(strs.items.len);
        try strs.appendSlice(a, n);
        try strs.append(a, 0);
        break :blk at;
    } else 0;
    const interp_bytes = if (interp) |n| n.len + 1 else 0;
    const dyn_step: usize = if (bits == 64) 16 else 8;
    var ndyn: usize = 1;
    if (needed != null) ndyn += 1;
    if (rpath != null) ndyn += 1;
    if (runpath != null) ndyn += 1;
    if (dynamic) ndyn += 2;
    const phoff = eh;
    const dyn_off = phoff + nph * ph;
    const str_off = dyn_off + if (dynamic) ndyn * dyn_step else 0;
    const interp_off = str_off + if (dynamic) strs.items.len else 0;
    const total = interp_off + interp_bytes;
    const buf = try a.alloc(u8, total);
    @memset(buf, 0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = if (bits == 64) 2 else 1;
    buf[5] = if (endian == .little) 1 else 2;
    buf[6] = 1;
    putNum(u16, buf, 16, endian, 2);
    putNum(u16, buf, 18, endian, if (bits == 64) 62 else 3);
    putNum(u32, buf, 20, endian, 1);
    if (bits == 64) {
        putNum(u64, buf, 32, endian, @as(u64, @intCast(phoff)));
        putNum(u16, buf, 52, endian, 64);
        putNum(u16, buf, 54, endian, 56);
        putNum(u16, buf, 56, endian, @as(u16, @intCast(nph)));
    } else {
        putNum(u32, buf, 28, endian, @as(u32, @intCast(phoff)));
        putNum(u16, buf, 40, endian, 52);
        putNum(u16, buf, 42, endian, 32);
        putNum(u16, buf, 44, endian, @as(u16, @intCast(nph)));
    }
    var pi: usize = 0;
    const putPh = struct {
        fn f(b: []u8, wide: bool, end: std.builtin.Endian, index: usize, kind: u32, offset: u64, filesz: u64) void {
            const base: usize = if (wide) 64 else 52;
            const step: usize = if (wide) 56 else 32;
            const at = base + index * step;
            putNum(u32, b, at, end, kind);
            if (wide) {
                putNum(u64, b, at + 8, end, offset);
                putNum(u64, b, at + 16, end, offset);
                putNum(u64, b, at + 32, end, filesz);
            } else {
                putNum(u32, b, at + 4, end, @intCast(offset));
                putNum(u32, b, at + 8, end, @intCast(offset));
                putNum(u32, b, at + 16, end, @intCast(filesz));
            }
        }
    }.f;
    if (interp) |text| {
        putPh(buf, bits == 64, endian, pi, pt_interp, @intCast(interp_off), @intCast(text.len + 1));
        @memcpy(buf[interp_off..][0..text.len], text);
        pi += 1;
    }
    if (dynamic) {
        putPh(buf, bits == 64, endian, pi, pt_load, @intCast(str_off), @intCast(strs.items.len));
        pi += 1;
        putPh(buf, bits == 64, endian, pi, pt_dynamic, @intCast(dyn_off), @intCast(ndyn * dyn_step));
        @memcpy(buf[str_off..][0..strs.items.len], strs.items);
        var di: usize = 0;
        const putDyn = struct {
            fn f(b: []u8, wide: bool, end: std.builtin.Endian, at: usize, tag: u64, val: u64) void {
                if (wide) {
                    putNum(u64, b, at, end, tag);
                    putNum(u64, b, at + 8, end, val);
                } else {
                    putNum(u32, b, at, end, @intCast(tag));
                    putNum(u32, b, at + 4, end, @intCast(val));
                }
            }
        }.f;
        if (needed != null) {
            putDyn(buf, bits == 64, endian, dyn_off + di, dt_needed, need_at);
            di += dyn_step;
        }
        if (rpath != null) {
            putDyn(buf, bits == 64, endian, dyn_off + di, dt_rpath, rpath_at);
            di += dyn_step;
        }
        if (runpath != null) {
            putDyn(buf, bits == 64, endian, dyn_off + di, dt_runpath, run_at);
            di += dyn_step;
        }
        putDyn(buf, bits == 64, endian, dyn_off + di, dt_strtab, @intCast(str_off));
        di += dyn_step;
        putDyn(buf, bits == 64, endian, dyn_off + di, dt_strsz, @intCast(strs.items.len));
        di += dyn_step;
        putDyn(buf, bits == 64, endian, dyn_off + di, dt_null, 0);
    }
    return buf;
}

test "parse reads interp, needed, rpath and runpath for every class" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const classes = [_]struct { bits: u8, endian: std.builtin.Endian }{
        .{ .bits = 32, .endian = .little },
        .{ .bits = 32, .endian = .big },
        .{ .bits = 64, .endian = .little },
        .{ .bits = 64, .endian = .big },
    };
    for (classes) |class| {
        const clean = try classFile(a, class.bits, class.endian, null, null, null, null);
        const bare = try parseBytes(a, clean);
        try std.testing.expect(bare.interp == null);
        try std.testing.expectEqual(@as(usize, 0), bare.needed.len);
        try std.testing.expect(bare.rpath == null);
        try std.testing.expect(bare.runpath == null);

        const linked = try classFile(a, class.bits, class.endian, "/lib/ld-linux.so.2", "libc.so.6", "/tmp/rpath", "/tmp/runpath");
        const elf = try parseBytes(a, linked);
        try std.testing.expectEqualStrings("/lib/ld-linux.so.2", elf.interp.?);
        try std.testing.expectEqual(@as(usize, 1), elf.needed.len);
        try std.testing.expectEqualStrings("libc.so.6", elf.needed[0]);
        try std.testing.expectEqualStrings("/tmp/rpath", elf.rpath.?);
        try std.testing.expectEqualStrings("/tmp/runpath", elf.runpath.?);
    }
}

test "an unreadable section-0 size is damaged" {
    var buf = std.mem.zeroes([64]u8);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    std.mem.writeInt(u64, buf[40..48], 64, .little);
    std.mem.writeInt(u16, buf[58..60], 64, .little);
    std.mem.writeInt(u16, buf[60..62], 0, .little);
    try std.testing.expectError(error.Damaged, notesFrom(std.testing.allocator, &buf));
}

test "a huge section offset is damaged rather than an overflow" {
    var buf = std.mem.zeroes([64]u8);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    std.mem.writeInt(u64, buf[40..48], std.math.maxInt(u64), .little);
    std.mem.writeInt(u16, buf[58..60], 64, .little);
    std.mem.writeInt(u16, buf[60..62], 1, .little);
    try std.testing.expectError(error.Damaged, notesFrom(std.testing.allocator, &buf));

    @memset(&buf, 0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 2;
    std.mem.writeInt(u64, buf[40..48], std.math.maxInt(u64), .big);
    std.mem.writeInt(u16, buf[58..60], 64, .big);
    std.mem.writeInt(u16, buf[60..62], 1, .big);
    try std.testing.expectError(error.Damaged, notesFrom(std.testing.allocator, &buf));
}

test "a symbol table whose offset overflows is damaged" {
    var buf = std.mem.zeroes([192]u8);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    std.mem.writeInt(u64, buf[40..48], 64, .little);
    std.mem.writeInt(u16, buf[58..60], 64, .little);
    std.mem.writeInt(u16, buf[60..62], 2, .little);
    std.mem.writeInt(u32, buf[128 + 4 ..][0..4], sht_symtab, .little);
    std.mem.writeInt(u64, buf[128 + 24 ..][0..8], std.math.maxInt(u64) - 8, .little);
    std.mem.writeInt(u64, buf[128 + 32 ..][0..8], 32, .little);
    std.mem.writeInt(u64, buf[128 + 56 ..][0..8], 24, .little);
    try std.testing.expectError(error.Damaged, notesFrom(std.testing.allocator, &buf));
}
