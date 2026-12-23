//! Deterministic PAX tar writer, hardened reader/extractor, and container
//! compression (`.tar`, `.tar.gz`, `.tar.zst`) for `eb-local closure`.
//!
//! Determinism invariants:
//! - Entries are written in caller-supplied canonical order (`closure-manifest.json`
//!   first, followed by lexicographically sorted payload entries).
//! - Numeric metadata is normalized (`uid=0`, `gid=0`, `mtime=0`, `uname=""`,
//!   `gname=""`); setuid/setgid/sticky bits are stripped from stored modes.
//! - Paths or linknames longer than 100 bytes emit a PAX `x` extended header
//!   with exact `path=` / `linkpath=` records.
//!
//! Extraction invariants:
//! - Absolute paths, `..` components, NUL bytes, control characters, duplicate
//!   paths, device/FIFO entries, and symlinks/hardlinks escaping the extraction
//!   root are refused before touching disk.
//! - Extraction opens directories component-by-component with `O_NOFOLLOW`.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const Allocator = std.mem.Allocator;

/// Errors returned while writing, compressing, parsing, or extracting a closure archive.
pub const Error = error{
    InvalidArchive,
    UnsafePath,
    DuplicateEntry,
    UnsupportedEntryType,
    TooLarge,
    CompressionFailed,
    DecompressionFailed,
    /// The decompressed bytes do not match the checksum the container carries.
    ChecksumMismatch,
    IoFailed,
} || Allocator.Error;

/// Supported tar entry kinds in a closure archive.
pub const Kind = enum {
    file,
    dir,
    symlink,
    hardlink,
};

/// One normalized entry written to or parsed from a closure tar archive.
pub const Entry = struct {
    path: []const u8,
    kind: Kind,
    mode: u32,
    data: []const u8 = "",
    link_target: []const u8 = "",
};

/// Archive container compression format.
pub const Format = enum {
    tar,
    gz,
    zst,
};

/// Resource bounds enforced when parsing or decompressing a closure archive.
pub const Limits = struct {
    max_entries: usize = 250_000,
    max_total_bytes: u64 = 16 * 1024 * 1024 * 1024,
    max_single_file: u64 = 4 * 1024 * 1024 * 1024,
};

/// Detect container compression from the leading magic bytes.
pub fn detectFormat(bytes: []const u8) Format {
    if (bytes.len >= 4 and bytes[0] == 0x28 and bytes[1] == 0xb5 and bytes[2] == 0x2f and bytes[3] == 0xfd) {
        return .zst;
    }
    if (bytes.len >= 2 and bytes[0] == 0x1f and bytes[1] == 0x8b) {
        return .gz;
    }
    return .tar;
}

/// Validate a relative archive member path. Refuses absolute paths, `..`,
/// `.` segments, empty segments, NUL bytes, and ASCII control characters.
pub fn validateArchivePath(path: []const u8) Error!void {
    if (path.len == 0 or path[0] == '/') return error.UnsafePath;
    if (path[path.len - 1] == '/') return error.UnsafePath;
    for (path) |c| {
        if (c < 0x20 or c == 0x7f) return error.UnsafePath;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.UnsafePath;
        }
    }
}

/// Validate that a symlink at `entry_path` pointing to `target` does not
/// escape the extraction root. Relative symlinks are resolved lexically
/// against `dirname(entry_path)`; absolute symlinks are permitted only when
/// `allow_absolute_targets` is true (used inside `software/` trees where
/// absolute targets will be rewritten by `relocate` or point into `/cvmfs`).
pub fn validateSymlinkTarget(entry_path: []const u8, target: []const u8, allow_absolute: bool) Error!void {
    if (target.len == 0) return error.UnsafePath;
    for (target) |c| {
        if (c == 0 or c == '\n' or c == '\r') return error.UnsafePath;
    }
    if (target[0] == '/') {
        // Absolute targets are recorded only for a member under a software
        // tree, where import rewrites a prefix or refuses to materialise a
        // link that is not a directory entry it has already rejected. A
        // "/software/" substring in the middle of a component is not enough.
        // Dot segments stay refused. The member is not followed here.
        if (!allow_absolute or !archiveHasSoftwareComponent(entry_path)) return error.UnsafePath;
        var tit = std.mem.splitScalar(u8, target, '/');
        while (tit.next()) |seg| {
            if (seg.len == 0) continue;
            if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.UnsafePath;
        }
        return;
    }
    // Depth of parent directory of entry_path.
    var depth: isize = 0;
    if (std.mem.lastIndexOfScalar(u8, entry_path, '/')) |slash| {
        var pit = std.mem.splitScalar(u8, entry_path[0..slash], '/');
        while (pit.next()) |seg| {
            if (seg.len > 0) depth += 1;
        }
    }
    var tit = std.mem.splitScalar(u8, target, '/');
    while (tit.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            depth -= 1;
            if (depth < 0) return error.UnsafePath;
        } else {
            depth += 1;
        }
    }
}

fn archiveHasSoftwareComponent(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "software")) return true;
    }
    return false;
}

fn writeOctal(dst: []u8, value: u64) void {
    @memset(dst, '0');
    dst[dst.len - 1] = 0;
    var v = value;
    var i: usize = dst.len - 1;
    while (i > 0) {
        i -= 1;
        dst[i] = @as(u8, '0') + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
}

fn buildPaxRecord(a: Allocator, key: []const u8, val: []const u8) Allocator.Error![]u8 {
    // PAX record format: "<len> <key>=<val>\n" where <len> includes itself.
    const base_len = 1 + key.len + 1 + val.len + 1;
    var digits: usize = 1;
    var total = base_len + digits;
    while (true) {
        var tmp: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{total}) catch unreachable;
        if (s.len == digits) break;
        digits = s.len;
        total = base_len + digits;
    }
    return std.fmt.allocPrint(a, "{d} {s}={s}\n", .{ total, key, val });
}

fn finalizeHeader(hdr: *[512]u8) void {
    @memset(hdr[148..156], ' ');
    var sum: u64 = 0;
    for (hdr) |b| sum += b;
    writeOctal(hdr[148..155], sum);
    hdr[155] = ' ';
}

fn writeRawHeader(out: *std.ArrayList(u8), a: Allocator, name: []const u8, mode: u32, size: u64, typeflag: u8, linkname: []const u8) Allocator.Error!void {
    var hdr = std.mem.zeroes([512]u8);
    const nlen = @min(name.len, 100);
    @memcpy(hdr[0..nlen], name[0..nlen]);
    writeOctal(hdr[100..108], mode & 0o777);
    writeOctal(hdr[108..116], 0); // uid
    writeOctal(hdr[116..124], 0); // gid
    writeOctal(hdr[124..136], if (size <= 0o77777777777) size else 0);
    writeOctal(hdr[136..148], 0); // mtime = 0 (deterministic)
    hdr[156] = typeflag;
    const llen: usize = @min(linkname.len, 100);
    @memcpy(hdr[157 .. 157 + llen], linkname[0..llen]);
    @memcpy(hdr[257..263], "ustar\x00");
    @memcpy(hdr[263..265], "00");
    finalizeHeader(&hdr);
    try out.appendSlice(a, &hdr);
}

fn padTo512(out: *std.ArrayList(u8), a: Allocator) Allocator.Error!void {
    const rem = out.items.len % 512;
    if (rem != 0) {
        const pad = 512 - rem;
        const zeros = std.mem.zeroes([512]u8);
        try out.appendSlice(a, zeros[0..pad]);
    }
}

/// Serialize `entries` into a deterministic PAX tar byte slice.
pub fn writeDeterministicTar(a: Allocator, entries: []const Entry) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();

    for (entries) |e| {
        const trimmed = std.mem.trimEnd(u8, e.path, "/");
        try validateArchivePath(trimmed);
        if (seen.contains(trimmed)) return error.DuplicateEntry;
        try seen.put(trimmed, {});

        if (e.kind == .hardlink) {
            try validateArchivePath(e.link_target);
        } else if (e.kind == .symlink) {
            try validateSymlinkTarget(trimmed, e.link_target, true);
        }

        const size: u64 = if (e.kind == .file) e.data.len else 0;
        const need_pax = trimmed.len > 100 or e.link_target.len > 100 or size > 0o77777777777;
        if (need_pax) {
            var pax: std.ArrayList(u8) = .empty;
            defer pax.deinit(a);
            if (trimmed.len > 100) {
                const rec = try buildPaxRecord(a, "path", trimmed);
                defer a.free(rec);
                try pax.appendSlice(a, rec);
            }
            if (e.link_target.len > 100) {
                const rec = try buildPaxRecord(a, "linkpath", e.link_target);
                defer a.free(rec);
                try pax.appendSlice(a, rec);
            }
            if (size > 0o77777777777) {
                var sb: [32]u8 = undefined;
                const sv = std.fmt.bufPrint(&sb, "{d}", .{size}) catch unreachable;
                const rec = try buildPaxRecord(a, "size", sv);
                defer a.free(rec);
                try pax.appendSlice(a, rec);
            }
            var pbuf: [64]u8 = undefined;
            const pax_name = std.fmt.bufPrint(&pbuf, "PaxHeaders/{s}", .{trimmed[0..@min(trimmed.len, 40)]}) catch "PaxHeaders/entry";
            try writeRawHeader(&out, a, pax_name, 0o644, pax.items.len, 'x', "");
            try out.appendSlice(a, pax.items);
            try padTo512(&out, a);
        }

        const typeflag: u8 = switch (e.kind) {
            .file => '0',
            .dir => '5',
            .symlink => '2',
            .hardlink => '1',
        };
        const mode: u32 = switch (e.kind) {
            .dir => if ((e.mode & 0o777) == 0) 0o755 else (e.mode & 0o777),
            .symlink => 0o777,
            else => if ((e.mode & 0o777) == 0) 0o644 else (e.mode & 0o777),
        };
        try writeRawHeader(&out, a, trimmed, mode, size, typeflag, e.link_target);
        if (e.kind == .file and e.data.len > 0) {
            try out.appendSlice(a, e.data);
            try padTo512(&out, a);
        }
    }

    // Two 512-byte zero blocks terminate a tar stream.
    const eof = std.mem.zeroes([1024]u8);
    try out.appendSlice(a, &eof);
    return out.toOwnedSlice(a);
}

fn isZeroBlock(blk: *const [512]u8) bool {
    for (blk) |b| if (b != 0) return false;
    return true;
}

fn parseOctal(raw: []const u8) Error!u64 {
    const trimmed = std.mem.trim(u8, raw, " \x00");
    if (trimmed.len == 0) return 0;
    // GNU base-256 extension (high bit set); reject negative values and >64-bit overflow.
    if (raw[0] & 0x80 != 0) {
        if (raw[0] & 0x40 != 0) return error.InvalidArchive;
        if (raw[0] & 0x3f != 0) return error.InvalidArchive;
        var v: u64 = 0;
        for (raw[1..]) |b| {
            if (v > (std.math.maxInt(u64) >> 8)) return error.InvalidArchive;
            v = (v << 8) | b;
        }
        return v;
    }
    var val: u64 = 0;
    for (trimmed) |c| {
        if (c < '0' or c > '7') return error.InvalidArchive;
        val = std.math.mul(u64, val, 8) catch return error.InvalidArchive;
        val = std.math.add(u64, val, c - '0') catch return error.InvalidArchive;
    }
    return val;
}

fn verifyChecksum(hdr: *const [512]u8) Error!void {
    const expected = try parseOctal(hdr[148..156]);
    var unsigned_sum: u64 = 0;
    for (hdr, 0..) |b, i| {
        const v: u64 = if (i >= 148 and i < 156) ' ' else b;
        unsigned_sum += v;
    }
    if (unsigned_sum == expected) return;
    // Also check signed checksum for legacy writers.
    var signed_sum: i64 = 0;
    for (hdr, 0..) |b, i| {
        const v: i64 = if (i >= 148 and i < 156) ' ' else @as(i8, @bitCast(b));
        signed_sum += v;
    }
    if (signed_sum >= 0 and @as(u64, @intCast(signed_sum)) == expected) return;
    return error.InvalidArchive;
}

fn cstrField(raw: []const u8) []const u8 {
    return std.mem.sliceTo(raw, 0);
}

const PaxOverrides = struct {
    path: ?[]const u8 = null,
    linkpath: ?[]const u8 = null,
    size: ?u64 = null,
};

fn parsePaxPayload(payload: []const u8, out: *PaxOverrides) Error!void {
    var pos: usize = 0;
    while (pos < payload.len) {
        const sp = std.mem.indexOfScalarPos(u8, payload, pos, ' ') orelse return error.InvalidArchive;
        const rec_len = std.fmt.parseInt(usize, payload[pos..sp], 10) catch return error.InvalidArchive;
        if (rec_len == 0 or rec_len > payload.len - pos or (sp - pos) + 1 >= rec_len) return error.InvalidArchive;
        const rec = payload[sp + 1 .. pos + rec_len];
        if (rec[rec.len - 1] != '\n') return error.InvalidArchive;
        const body = rec[0 .. rec.len - 1];
        if (std.mem.indexOfScalar(u8, body, '=')) |eq| {
            const k = body[0..eq];
            const v = body[eq + 1 ..];
            if (std.mem.eql(u8, k, "path")) out.path = v else if (std.mem.eql(u8, k, "linkpath")) out.linkpath = v else if (std.mem.eql(u8, k, "size")) {
                out.size = std.fmt.parseInt(u64, v, 10) catch return error.InvalidArchive;
            }
        }
        pos += rec_len;
    }
}

/// Parse all entries from a raw tar byte buffer, enforcing all security and
/// size invariants. Returned slices borrow from `tar_bytes` or `a`.
pub fn parseTar(a: Allocator, tar_bytes: []const u8, limits: Limits) Error![]Entry {
    if (tar_bytes.len < 512 or tar_bytes.len % 512 != 0) return error.InvalidArchive;

    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(a);

    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();

    var global_pax: PaxOverrides = .{};
    var next_pax: PaxOverrides = .{};
    var gnu_longname: ?[]const u8 = null;
    var gnu_longlink: ?[]const u8 = null;
    var total_bytes: u64 = 0;
    var pos: usize = 0;
    var saw_zero = false;

    while (pos + 512 <= tar_bytes.len) {
        const hdr: *const [512]u8 = @ptrCast(tar_bytes[pos .. pos + 512].ptr);
        pos += 512;
        if (isZeroBlock(hdr)) {
            // Two zero blocks end the archive. A single zero block, or any
            // non-zero byte after the first one, is a truncated or smuggled stream.
            saw_zero = true;
            if (tar_bytes.len - pos < 512) return error.InvalidArchive;
            if (!std.mem.allEqual(u8, tar_bytes[pos..], 0)) return error.InvalidArchive;
            break;
        }
        try verifyChecksum(hdr);
        const typeflag = hdr[156];
        const raw_size = try parseOctal(hdr[124..136]);
        // PAX size applies to the next file, directory, or link. A size
        // record must not reframe the following x, g, L, or K header.
        const meta = typeflag == 'x' or typeflag == 'g' or typeflag == 'L' or typeflag == 'K';
        const size = if (meta) raw_size else (next_pax.size orelse global_pax.size orelse raw_size);
        if (size > limits.max_single_file) return error.TooLarge;
        const padded = std.mem.alignForward(u64, size, 512);
        if (pos + padded > tar_bytes.len) return error.InvalidArchive;
        const payload = tar_bytes[pos .. pos + @as(usize, @intCast(size))];
        pos += @as(usize, @intCast(padded));

        if (typeflag == 'x') {
            try parsePaxPayload(payload, &next_pax);
            continue;
        }
        if (typeflag == 'g') {
            try parsePaxPayload(payload, &global_pax);
            continue;
        }
        if (typeflag == 'L') {
            gnu_longname = std.mem.trimEnd(u8, payload, "\x00");
            continue;
        }
        if (typeflag == 'K') {
            gnu_longlink = std.mem.trimEnd(u8, payload, "\x00");
            continue;
        }

        const raw_name = cstrField(hdr[0..100]);
        const raw_prefix = cstrField(hdr[345..500]);
        const base_path: []const u8 = if (next_pax.path) |p|
            p
        else if (gnu_longname) |p|
            p
        else if (global_pax.path) |p|
            p
        else if (raw_prefix.len > 0)
            try std.fmt.allocPrint(a, "{s}/{s}", .{ raw_prefix, raw_name })
        else
            raw_name;

        const raw_link = cstrField(hdr[157..257]);
        const link_target: []const u8 = next_pax.linkpath orelse gnu_longlink orelse global_pax.linkpath orelse raw_link;

        // Reset per-entry overrides.
        next_pax = .{};
        gnu_longname = null;
        gnu_longlink = null;

        const kind: Kind = switch (typeflag) {
            '0', 0 => .file,
            '5' => .dir,
            '2' => .symlink,
            '1' => .hardlink,
            else => return error.UnsupportedEntryType,
        };

        const clean_path = if (kind == .dir) std.mem.trimEnd(u8, base_path, "/") else base_path;
        if (clean_path.len == 0 and kind == .dir) continue; // ignore bare "." dir entry
        const norm_path = if (std.mem.startsWith(u8, clean_path, "./")) clean_path[2..] else clean_path;
        try validateArchivePath(norm_path);

        if (seen.contains(norm_path)) return error.DuplicateEntry;
        try seen.put(norm_path, {});

        if (entries.items.len >= limits.max_entries) return error.TooLarge;
        total_bytes = std.math.add(u64, total_bytes, size) catch return error.TooLarge;
        if (total_bytes > limits.max_total_bytes) return error.TooLarge;

        const mode: u32 = @intCast((try parseOctal(hdr[100..108])) & 0o7777);
        if (mode & 0o7000 != 0) return error.UnsafePath;

        if (kind == .hardlink) {
            const norm_link = if (std.mem.startsWith(u8, link_target, "./")) link_target[2..] else link_target;
            try validateArchivePath(norm_link);
            try entries.append(a, .{
                .path = norm_path,
                .kind = .hardlink,
                .mode = mode,
                .link_target = norm_link,
            });
            continue;
        }
        if (kind == .symlink) {
            try validateSymlinkTarget(norm_path, link_target, true);
            try entries.append(a, .{
                .path = norm_path,
                .kind = .symlink,
                .mode = 0o777,
                .link_target = link_target,
            });
            continue;
        }

        try entries.append(a, .{
            .path = norm_path,
            .kind = kind,
            .mode = mode,
            .data = if (kind == .file) payload else "",
        });
    }

    if (!saw_zero) return error.InvalidArchive;
    return entries.toOwnedSlice(a);
}

/// Compress bytes into RFC 1952 gzip in pure Zig.
pub fn compressGzip(a: Allocator, raw: []const u8) Error![]u8 {
    var out = std.Io.Writer.Allocating.initCapacity(a, @max(raw.len / 2 + 128, 65536)) catch return error.OutOfMemory;
    errdefer out.deinit();
    const win = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(win);
    var comp = std.compress.flate.Compress.init(&out.writer, win, .gzip, .default) catch return error.CompressionFailed;
    comp.writer.writeAll(raw) catch return error.CompressionFailed;
    comp.finish() catch return error.CompressionFailed;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// Decompress RFC 1952 gzip in pure Zig with bounded output size. The CRC-32
/// and the length in the trailer are compared with the bytes that came out;
/// `std.compress.flate` reads them and leaves the comparison to its caller.
pub fn decompressGzip(a: Allocator, gz: []const u8, max_bytes: usize) Error![]u8 {
    var in = std.Io.Reader.fixed(gz);
    const win = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(win);
    var dec = std.compress.flate.Decompress.init(&in, .gzip, win);
    const out = readBounded(a, &dec.reader, max_bytes) catch |e| switch (e) {
        error.TooLarge => return error.TooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.DecompressionFailed,
    };
    errdefer a.free(out);
    switch (dec.container_metadata) {
        .gzip => |trailer| {
            if (trailer.crc != std.hash.Crc32.hash(out)) return error.ChecksumMismatch;
            if (trailer.count != @as(u32, @truncate(out.len))) return error.ChecksumMismatch;
        },
        else => return error.DecompressionFailed,
    }
    // One signed member. A trailing byte or a second gzip member is a different
    // byte string than the one the signature covered.
    if (in.seek != gz.len) return error.DecompressionFailed;
    return out;
}

/// One frame of a zstd stream: where it ends, and what it says of its content.
const ZstdFrame = struct {
    /// Offset in the stream of the byte after the frame.
    end: usize,
    /// A skippable frame, which holds no content.
    skippable: bool = false,
    /// The low 32 bits of XXH64 of the content, when the frame carries them.
    checksum: ?u32 = null,
};

/// The extent of the zstd frame that starts at `start` (RFC 8878, 3.1.1 and
/// 3.1.2), read from the frame header and the block headers without decoding
/// a block.
fn zstdFrame(zst: []const u8, start: usize) Error!ZstdFrame {
    const rest = zst[start..];
    if (rest.len < 8) return error.DecompressionFailed;
    const magic = std.mem.readInt(u32, rest[0..4], .little);
    if ((magic & 0xFFFFFFF0) == 0x184D2A50) {
        const size: usize = std.mem.readInt(u32, rest[4..8], .little);
        if (size > rest.len - 8) return error.DecompressionFailed;
        return .{ .end = start + 8 + size, .skippable = true };
    }
    if (magic != 0xFD2FB528) return error.DecompressionFailed;
    const descriptor = rest[4];
    const single_segment = (descriptor & 0x20) != 0;
    const has_checksum = (descriptor & 0x04) != 0;
    const window_len: usize = if (single_segment) 0 else 1;
    const dictionary_len: usize = switch (descriptor & 0x03) {
        0 => 0,
        1 => 1,
        2 => 2,
        else => 4,
    };
    const content_size_len: usize = switch (descriptor >> 6) {
        0 => if (single_segment) 1 else 0,
        1 => 2,
        2 => 4,
        else => 8,
    };
    var pos: usize = 5 + window_len + dictionary_len + content_size_len;
    while (true) {
        if (pos > rest.len or rest.len - pos < 3) return error.DecompressionFailed;
        const head: u32 = @as(u32, rest[pos]) | (@as(u32, rest[pos + 1]) << 8) | (@as(u32, rest[pos + 2]) << 16);
        pos += 3;
        const block_size: usize = head >> 3;
        // A raw or a compressed block holds `block_size` bytes; a run-length
        // block holds the one byte it repeats.
        const body: usize = switch ((head >> 1) & 3) {
            0, 2 => block_size,
            1 => 1,
            else => return error.DecompressionFailed,
        };
        if (body > rest.len - pos) return error.DecompressionFailed;
        pos += body;
        if ((head & 1) != 0) break;
    }
    if (!has_checksum) return .{ .end = start + pos };
    if (rest.len - pos < 4) return error.DecompressionFailed;
    const checksum = std.mem.readInt(u32, rest[pos..][0..4], .little);
    return .{ .end = start + pos + 4, .checksum = checksum };
}

/// Decompress zstd in pure Zig with bounded output size. Each frame is decoded
/// on its own and its content checksum, when it carries one, is compared with
/// XXH64 of the bytes that came out; `std.compress.zstd` reads that field and
/// does not check it. Bytes that are no frame fail.
pub fn decompressZstd(a: Allocator, zst: []const u8, max_bytes: usize) Error![]u8 {
    const win = try a.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
    defer a.free(win);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var pos: usize = 0;
    while (pos < zst.len) {
        const frame = try zstdFrame(zst, pos);
        const bytes = zst[pos..frame.end];
        pos = frame.end;
        if (frame.skippable) continue;
        const from = out.items.len;
        var in = std.Io.Reader.fixed(bytes);
        var dec = std.compress.zstd.Decompress.init(&in, win, .{});
        appendBounded(a, &out, &dec.reader, max_bytes) catch |e| switch (e) {
            error.TooLarge => return error.TooLarge,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DecompressionFailed,
        };
        if (frame.checksum) |want| {
            const got: u32 = @truncate(std.hash.XxHash64.hash(0, out.items[from..]));
            if (got != want) return error.ChecksumMismatch;
        }
    }
    return out.toOwnedSlice(a);
}

/// Append what `reader` yields to `out`, which never grows past `max_bytes`.
fn appendBounded(a: Allocator, out: *std.ArrayList(u8), reader: *std.Io.Reader, max_bytes: usize) !void {
    var chunk: [32 * 1024]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&chunk) catch return error.DecompressionFailed;
        if (n == 0) break;
        if (out.items.len + n > max_bytes) return error.TooLarge;
        try out.appendSlice(a, chunk[0..n]);
    }
}

fn readBounded(a: Allocator, reader: *std.Io.Reader, max_bytes: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try appendBounded(a, &out, reader, max_bytes);
    return out.toOwnedSlice(a);
}

/// Compress `raw` into `format`. `.tar` returns a copy, `.gz` runs pure-Zig
/// gzip, and `.zst` runs `zstd -3 --no-progress` via `proc.run`.
pub fn compressBytes(a: Allocator, raw: []const u8, format: Format, path_env: []const u8, envp: proc.Envp) Error![]u8 {
    return switch (format) {
        .tar => try a.dupe(u8, raw),
        .gz => compressGzip(a, raw),
        .zst => blk: {
            const zstd_exe = (proc.which(a, "zstd", path_env) catch return error.CompressionFailed) orelse return error.CompressionFailed;
            const r = proc.run(a, zstd_exe, &.{ zstd_exe, "-q", "-3", "-c" }, envp, .{
                .stdin = raw,
                .stdout_limit = @max(raw.len + 1024 * 1024, 4 * 1024 * 1024),
                .stderr_limit = 4096,
                .timeout_ms = 10 * 60_000,
            }) catch return error.CompressionFailed;
            if (r.term.code() != 0) return error.CompressionFailed;
            break :blk r.stdout;
        },
    };
}

/// Auto-detect and decompress `bytes` into raw tar bytes.
pub fn decompressBytes(a: Allocator, bytes: []const u8, max_bytes: usize) Error![]u8 {
    return switch (detectFormat(bytes)) {
        .tar => try a.dupe(u8, bytes),
        .gz => decompressGzip(a, bytes, max_bytes),
        .zst => decompressZstd(a, bytes, max_bytes),
    };
}

/// Open/create subdirectories under `root_fd` one component at a time with
/// `O_NOFOLLOW`, returning the final directory fd (caller closes if != root_fd).
fn ensureSubdir(root_fd: sys.fd_t, rel_dir: []const u8) Error!struct { fd: sys.fd_t, own: bool } {
    if (rel_dir.len == 0) return .{ .fd = root_fd, .own = false };
    var cur = root_fd;
    var owned = false;
    errdefer if (owned) sys.close(cur);

    var it = std.mem.splitScalar(u8, rel_dir, '/');
    var zb: [sys.path_max:0]u8 = undefined;
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.UnsafePath;
        const zseg = sys.z(&zb, seg) catch return error.UnsafePath;
        _ = linux.mkdirat(cur, zseg.ptr, 0o755);
        const next = fsx.openDir(cur, seg, false) catch return error.IoFailed;
        if (owned) sys.close(cur);
        cur = next;
        owned = true;
    }
    return .{ .fd = cur, .own = owned };
}

/// Extract validated `entries` into an already-created staging directory
/// `dest_dir`. Every directory hop uses `O_NOFOLLOW`, hardlinks are verified
/// to resolve to an already-extracted regular file inside `dest_dir`, and
/// permissions are applied after creation.
pub fn extractEntries(a: Allocator, dest_dir: []const u8, entries: []const Entry) Error!void {
    const root_fd = fsx.openDir(fsx.cwd, dest_dir, false) catch return error.IoFailed;
    defer sys.close(root_fd);
    return extractEntriesAt(a, root_fd, entries);
}

/// `extractEntries` into the directory open as `root_fd`, which the caller
/// keeps open: every entry is made relative to that descriptor, so the
/// tree lands in the directory the caller holds whatever its path names
/// by then.
pub fn extractEntriesAt(a: Allocator, root_fd: sys.fd_t, entries: []const Entry) Error!void {
    const DirMode = struct { path: []const u8, mode: u32 };
    var deferred_dir_modes: std.ArrayList(DirMode) = .empty;
    defer deferred_dir_modes.deinit(a);

    var zb1: [sys.path_max:0]u8 = undefined;
    var zb2: [sys.path_max:0]u8 = undefined;

    for (entries) |e| {
        try validateArchivePath(e.path);
        const slash = std.mem.lastIndexOfScalar(u8, e.path, '/');
        const parent_rel = if (slash) |k| e.path[0..k] else "";
        const base = if (slash) |k| e.path[k + 1 ..] else e.path;

        switch (e.kind) {
            .dir => {
                const opened = try ensureSubdir(root_fd, e.path);
                if (opened.own) sys.close(opened.fd);
                if (e.mode != 0) try deferred_dir_modes.append(a, .{ .path = e.path, .mode = e.mode });
            },
            .file => {
                const parent = try ensureSubdir(root_fd, parent_rel);
                defer if (parent.own) sys.close(parent.fd);
                const mode: linux.mode_t = @intCast(if (e.mode == 0) @as(u32, 0o644) else importedMode(e.mode));
                const fd = sys.openat(parent.fd, base, .{
                    .ACCMODE = .WRONLY,
                    .CREAT = true,
                    .EXCL = true,
                    .NOFOLLOW = true,
                }, mode | 0o200) catch return error.IoFailed;
                errdefer sys.close(fd);
                sys.writeAll(fd, e.data) catch return error.IoFailed;
                sys.fchmod(fd, mode) catch return error.IoFailed;
                sys.close(fd);
            },
            .symlink => {
                try validateSymlinkTarget(e.path, e.link_target, true);
                const parent = try ensureSubdir(root_fd, parent_rel);
                defer if (parent.own) sys.close(parent.fd);
                const zt = sys.z(&zb1, e.link_target) catch return error.UnsafePath;
                const zn = sys.z(&zb2, base) catch return error.UnsafePath;
                if (linux.errno(linux.symlinkat(zt.ptr, parent.fd, zn.ptr)) != .SUCCESS) {
                    return error.IoFailed;
                }
            },
            .hardlink => {
                try validateArchivePath(e.link_target);
                const t_slash = std.mem.lastIndexOfScalar(u8, e.link_target, '/');
                const t_parent_rel = if (t_slash) |k| e.link_target[0..k] else "";
                const t_base = if (t_slash) |k| e.link_target[k + 1 ..] else e.link_target;

                const t_parent = try ensureSubdir(root_fd, t_parent_rel);
                defer if (t_parent.own) sys.close(t_parent.fd);
                const t_stat = fsx.statAt(t_parent.fd, t_base, false) catch return error.UnsafePath;
                if (!t_stat.isReg()) return error.UnsafePath;

                const parent = try ensureSubdir(root_fd, parent_rel);
                defer if (parent.own) sys.close(parent.fd);
                const zsrc = sys.z(&zb1, t_base) catch return error.UnsafePath;
                const zdst = sys.z(&zb2, base) catch return error.UnsafePath;
                if (linux.errno(linux.linkat(t_parent.fd, zsrc.ptr, parent.fd, zdst.ptr, 0)) != .SUCCESS) {
                    return error.IoFailed;
                }
            },
        }
    }

    // Apply directory modes deepest-first (sorted by descending slash depth, then length)
    // so read-only parent dirs never block child fchmod regardless of archive order.
    std.mem.sort(DirMode, deferred_dir_modes.items, {}, struct {
        fn gt(_: void, x: DirMode, y: DirMode) bool {
            const dx = std.mem.count(u8, x.path, "/");
            const dy = std.mem.count(u8, y.path, "/");
            if (dx != dy) return dx > dy;
            return x.path.len > y.path.len;
        }
    }.gt);
    for (deferred_dir_modes.items) |dm| {
        const opened = ensureSubdir(root_fd, dm.path) catch continue;
        defer if (opened.own) sys.close(opened.fd);
        sys.fchmod(opened.fd, @intCast(importedMode(dm.mode))) catch {};
    }
}

/// The permission bits an extracted file or directory gets for the archive
/// mode `mode`: write for the group and for others is dropped, whatever the
/// archive records. An archive comes from another site or user, and a tree
/// extracted with its write bits is open to every member of a group that
/// can reach the destination. A caller that shares the tree with a group
/// grants that access itself after the import.
fn importedMode(mode: u32) u32 {
    return mode & 0o777 & ~@as(u32, 0o022);
}

test "an extracted tree is not writable by the group or by others" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqual(@as(u32, 0o755), importedMode(0o777));
    try std.testing.expectEqual(@as(u32, 0o644), importedMode(0o666));
    try std.testing.expectEqual(@as(u32, 0o750), importedMode(0o770));
    try std.testing.expectEqual(@as(u32, 0o444), importedMode(0o444));
    try std.testing.expectEqual(@as(u32, 0o500), importedMode(0o500));

    const root = try fsx.mkdtemp(a, "/tmp", "eb-local-closure-modes-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};

    const entries = [_]Entry{
        .{ .path = "open", .kind = .dir, .mode = 0o777 },
        .{ .path = "open/inner", .kind = .dir, .mode = 0o775 },
        .{ .path = "open/inner/tool", .kind = .file, .mode = 0o777, .data = "#!/bin/sh\n" },
        .{ .path = "open/data", .kind = .file, .mode = 0o666, .data = "x\n" },
        .{ .path = "open/shared", .kind = .file, .mode = 0o664, .data = "y\n" },
        .{ .path = "open/sealed", .kind = .file, .mode = 0o444, .data = "z\n" },
    };
    try extractEntries(a, root, &entries);

    const root_fd = try fsx.openDir(fsx.cwd, root, false);
    defer sys.close(root_fd);
    const want = [_]struct { path: []const u8, perm: u32 }{
        .{ .path = "open", .perm = 0o755 },
        .{ .path = "open/inner", .perm = 0o755 },
        .{ .path = "open/inner/tool", .perm = 0o755 },
        .{ .path = "open/data", .perm = 0o644 },
        .{ .path = "open/shared", .perm = 0o644 },
        .{ .path = "open/sealed", .perm = 0o444 },
    };
    for (want) |w| {
        const st = try fsx.statAt(root_fd, w.path, false);
        try std.testing.expectEqual(w.perm, st.perm());
    }
}

test "deterministic PAX tar round-trips long paths, symlinks, hardlinks, and gzip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long_path = "versions/2026.06/software/linux/x86_64/amd/zen4/software/VeryLongPackageNameForTestingPaxExtendedHeaders/1.2.3-foss-2026.1/lib/libdemo.txt";
    try std.testing.expect(long_path.len > 100);

    const entries = [_]Entry{
        .{ .path = "closure-manifest.json", .kind = .file, .mode = 0o644, .data = "{\"schema_version\":1}\n" },
        .{ .path = long_path, .kind = .file, .mode = 0o755, .data = "hello-closure\n" },
        .{ .path = "link-to-manifest", .kind = .symlink, .mode = 0o777, .link_target = "closure-manifest.json" },
        .{ .path = "hard-to-manifest", .kind = .hardlink, .mode = 0o644, .link_target = "closure-manifest.json" },
    };

    const tar1 = try writeDeterministicTar(a, &entries);
    const tar2 = try writeDeterministicTar(a, &entries);
    try std.testing.expectEqualStrings(tar1, tar2);

    const gz = try compressGzip(a, tar1);
    try std.testing.expectEqual(Format.gz, detectFormat(gz));
    const round = try decompressBytes(a, gz, 1024 * 1024);
    try std.testing.expectEqualStrings(tar1, round);

    const parsed = try parseTar(a, round, .{});
    try std.testing.expectEqual(@as(usize, 4), parsed.len);
    try std.testing.expectEqualStrings("closure-manifest.json", parsed[0].path);
    try std.testing.expectEqualStrings(long_path, parsed[1].path);
    try std.testing.expectEqualStrings("hello-closure\n", parsed[1].data);
    try std.testing.expectEqual(Kind.symlink, parsed[2].kind);
    try std.testing.expectEqualStrings("closure-manifest.json", parsed[2].link_target);
    try std.testing.expectEqual(Kind.hardlink, parsed[3].kind);
}

test "tar parser refuses Tar-Slip, symlink escape, and duplicate entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.UnsafePath, validateArchivePath("../escape"));
    try std.testing.expectError(error.UnsafePath, validateArchivePath("/etc/passwd"));
    try std.testing.expectError(error.UnsafePath, validateArchivePath("a/../b"));
    try std.testing.expectError(error.UnsafePath, validateSymlinkTarget("a/link", "../../outside", false));
    try validateSymlinkTarget("a/b/link", "../c", false);

    // Craft raw tar with "../evil" to ensure parseTar catches it even from external writers.
    var raw: std.ArrayList(u8) = .empty;
    try writeRawHeader(&raw, a, "../evil", 0o644, 3, '0', "");
    try raw.appendSlice(a, "bad");
    try padTo512(&raw, a);
    const eof = std.mem.zeroes([1024]u8);
    try raw.appendSlice(a, &eof);
    try std.testing.expectError(error.UnsafePath, parseTar(a, raw.items, .{}));

    // Absolute symlinks outside software/ trees are refused even with allow_absolute = true.
    try std.testing.expectError(error.UnsafePath, validateSymlinkTarget("modules/all/Foo/1.lua", "/etc/passwd", true));
    try validateSymlinkTarget("versions/2026.06/software/linux/x86_64/generic/software/Foo/1/lib/a.so", "/cvmfs/software.eessi.io/x", true);

    // PAX integer overflow in record length must be refused without arithmetic panic.
    var pax: PaxOverrides = .{};
    try std.testing.expectError(error.InvalidArchive, parsePaxPayload("18446744073709551615 path=x\n", &pax));

    // Negative / overflowing GNU base-256 sizes are refused.
    const neg_raw = [12]u8{ 0xff, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.InvalidArchive, parseOctal(&neg_raw));
}

/// A zstd frame of one raw block that holds `data`, with its content checksum.
fn rawZstdFrame(a: Allocator, data: *const [1024]u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    // Magic; descriptor: 2-byte content size, single segment, checksum; the
    // content size less 256; one last raw block of 1024 bytes.
    try out.appendSlice(a, &.{ 0x28, 0xb5, 0x2f, 0xfd, 0x64, 0x00, 0x03, 0x01, 0x20, 0x00 });
    try out.appendSlice(a, data);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, @truncate(std.hash.XxHash64.hash(0, data)), .little);
    try out.appendSlice(a, &sum);
    return out.toOwnedSlice(a);
}

test "a zstd frame is held to its content checksum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var data: [1024]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i * 7);
    const frame = try rawZstdFrame(a, &data);
    try std.testing.expectEqual(Format.zst, detectFormat(frame));
    try std.testing.expectEqualSlices(u8, &data, try decompressZstd(a, frame, 1 << 20));
    const whole = try zstdFrame(frame, 0);
    try std.testing.expectEqual(frame.len, whole.end);
    try std.testing.expect(whole.checksum != null);

    // A flipped byte of the checksum, and one of the content.
    for ([_]usize{ frame.len - 1, frame.len - 4, frame.len - 5, 10 }) |at| {
        const bad = try a.dupe(u8, frame);
        bad[at] ^= 0x01;
        try std.testing.expectError(error.ChecksumMismatch, decompressZstd(a, bad, 1 << 20));
    }
    // A cut frame, and bytes after the last frame.
    try std.testing.expectError(error.DecompressionFailed, decompressZstd(a, frame[0 .. frame.len - 1], 1 << 20));
    const trailing = try std.mem.concat(a, u8, &.{ frame, "x" });
    try std.testing.expectError(error.DecompressionFailed, decompressZstd(a, trailing, 1 << 20));
    // Two frames, after a skippable one, are their contents in order.
    const skippable = [_]u8{ 0x50, 0x2a, 0x4d, 0x18, 0x02, 0x00, 0x00, 0x00, 0xaa, 0xbb };
    const two = try std.mem.concat(a, u8, &.{ &skippable, frame, frame });
    const both = try decompressZstd(a, two, 1 << 20);
    try std.testing.expectEqual(@as(usize, 2048), both.len);
    try std.testing.expectEqualSlices(u8, &data, both[1024..]);
    try std.testing.expectError(error.TooLarge, decompressZstd(a, two, 2047));
}

test "gzip is held to the CRC-32 and the length in its trailer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var raw: [900]u8 = undefined;
    for (&raw, 0..) |*b, i| b.* = @truncate(i % 13);
    const gz = try compressGzip(a, &raw);
    try std.testing.expectEqualSlices(u8, &raw, try decompressGzip(a, gz, 1 << 20));
    for ([_]usize{ gz.len - 1, gz.len - 4, gz.len - 5, gz.len - 8 }) |at| {
        const bad = try a.dupe(u8, gz);
        bad[at] ^= 0x01;
        try std.testing.expectError(error.ChecksumMismatch, decompressGzip(a, bad, 1 << 20));
    }
}

test "bytes after the end-of-archive marker of a tar are zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]Entry{.{ .path = "closure-manifest.json", .kind = .file, .mode = 0o644, .data = "{}\n" }};
    const tar = try writeDeterministicTar(a, &entries);
    try std.testing.expectEqual(@as(usize, 1), (try parseTar(a, tar, .{})).len);
    const bad = try a.dupe(u8, tar);
    bad[bad.len - 1] ^= 0x01;
    try std.testing.expectError(error.InvalidArchive, parseTar(a, bad, .{}));
}

test "fuzz parseTar never panics on arbitrary bytes" {
    try std.testing.fuzz({}, struct {
        fn testOne(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [2048]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            _ = parseTar(arena.allocator(), buf[0..n], .{
                .max_entries = 64,
                .max_total_bytes = 256 * 1024,
            }) catch return;
        }
    }.testOne, .{});
}
