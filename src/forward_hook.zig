//! The loader hook: an rtld-audit library that sends a load from the base
//! directory of a forwarded module to the forwarder.
//!
//! The dynamic loader calls `la_objsearch` for every path it is about to try.
//! A path at or below a `BASE_DIR` of the table comes back as the same path
//! below its `FORWARDER_DIR`, so a library that a base-built library asks for
//! by its own run path is taken through the link, and follows it when the
//! link is retargeted. The library exports `la_version` and `la_objsearch`
//! and nothing else, so the loader binds no symbol through it.
//!
//! It is built without a C library, for Linux, and makes its own system
//! calls: the loader puts an audit library in a link-map namespace of its
//! own, and this one has to load under the host loader and under the loader
//! of a compatibility layer alike. It has no heap. The table is read once,
//! into a static buffer, from the file `EB_LOCAL_FORWARD_MAP` names or, when
//! that is unset, from `forward.map` in the directory of the library. A
//! table that is missing, too large or malformed is an empty table: the hook
//! then returns every path as it came, and no load fails because of it.
//!
//! A process the kernel marks secure (set-user-ID, set-group-ID, file
//! capabilities) gets an empty table: the variable and `/proc` are not to
//! decide what such a process loads.

const std = @import("std");
const linux = std.os.linux;
const fmap = @import("forward_map.zig");

/// A failed check stops nothing here; there is no handler to run.
pub const panic = std.debug.no_panic;

var text: [fmap.max_bytes + 1]u8 = undefined;
var table: fmap.Table = .{};
/// The path `la_objsearch` returns. The loader calls it under its load lock
/// and opens or copies the result before the next call.
var result: [fmap.max_path]u8 = undefined;
var map_path: [fmap.max_path]u8 = undefined;
var line: [fmap.max_path + 128]u8 = undefined;

const AT_SECURE = 23;

fn openRead(path: [*:0]const u8) ?linux.fd_t {
    const rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

/// Read into `buf` until it is full or the file ends. Null on an error.
fn readSome(fd: linux.fd_t, buf: []u8) ?usize {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.read(fd, buf[n..].ptr, buf.len - n);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return null,
        }
        if (rc == 0) break;
        n += rc;
    }
    return n;
}

/// The kernel started this process in secure mode, or the answer is unknown.
fn secure() bool {
    const fd = openRead("/proc/self/auxv") orelse return true;
    defer _ = linux.close(fd);
    var words: [128]usize = undefined;
    const got = readSome(fd, std.mem.sliceAsBytes(&words)) orelse return true;
    const n = got / @sizeOf(usize);
    var i: usize = 0;
    while (i + 1 < n) : (i += 2) {
        if (words[i] == 0) break;
        if (words[i] == AT_SECURE) return words[i + 1] != 0;
    }
    return true;
}

const EnvValue = enum { unset, set, unusable };

/// The value of `EB_LOCAL_FORWARD_MAP` in the environment this process was
/// started with, into `map_path` with a final NUL.
fn mapFromEnvironment() EnvValue {
    const key = fmap.env_name ++ "=";
    const fd = openRead("/proc/self/environ") orelse return .unusable;
    defer _ = linux.close(fd);
    var chunk: [1024]u8 = undefined;
    var matched: usize = 0;
    var len: usize = 0;
    var state: enum { matching, skipping, taking } = .matching;
    while (true) {
        const got = readSome(fd, &chunk) orelse return .unusable;
        if (got == 0) break;
        for (chunk[0..got]) |ch| switch (state) {
            .matching => if (ch == key[matched]) {
                matched += 1;
                if (matched == key.len) state = .taking;
            } else {
                matched = 0;
                if (ch != 0) state = .skipping;
            },
            .skipping => if (ch == 0) {
                state = .matching;
            },
            .taking => {
                if (ch == 0) return finishEnv(len);
                if (len + 1 >= map_path.len) return .unusable;
                map_path[len] = ch;
                len += 1;
            },
        };
    }
    return if (state == .taking) finishEnv(len) else .unset;
}

fn finishEnv(len: usize) EnvValue {
    if (len == 0) return .unset;
    map_path[len] = 0;
    return .set;
}

fn hexValue(ch: u8) ?usize {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        else => null,
    };
}

/// The path of the mapping that holds `addr`, from one line of
/// `/proc/self/maps`: `START-END PERMS OFFSET DEV INODE   PATH`.
fn mappedPath(l: []const u8, addr: usize) ?[]const u8 {
    var i: usize = 0;
    var start: usize = 0;
    while (i < l.len) : (i += 1) start = (start << 4) | (hexValue(l[i]) orelse break);
    if (i == 0 or i >= l.len or l[i] != '-') return null;
    i += 1;
    const end_at = i;
    var end: usize = 0;
    while (i < l.len) : (i += 1) end = (end << 4) | (hexValue(l[i]) orelse break);
    if (i == end_at) return null;
    if (addr < start or addr >= end) return null;
    var field: usize = 0;
    while (field < 5) : (field += 1) {
        while (i < l.len and l[i] != ' ') i += 1;
        while (i < l.len and l[i] == ' ') i += 1;
    }
    if (i >= l.len or l[i] != '/') return null;
    return l[i..];
}

/// `forward.map` beside this library, into `map_path` with a final NUL.
fn mapBesideSelf() bool {
    const addr = @intFromPtr(&la_objsearch);
    const fd = openRead("/proc/self/maps") orelse return false;
    defer _ = linux.close(fd);
    var chunk: [1024]u8 = undefined;
    var len: usize = 0;
    var too_long = false;
    while (true) {
        const got = readSome(fd, &chunk) orelse return false;
        if (got == 0) return false;
        for (chunk[0..got]) |ch| {
            if (ch != '\n') {
                if (len < line.len) {
                    line[len] = ch;
                    len += 1;
                } else too_long = true;
                continue;
            }
            const complete = !too_long;
            const l = line[0..len];
            len = 0;
            too_long = false;
            if (!complete) continue;
            const path = mappedPath(l, addr) orelse continue;
            const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return false;
            const n = slash + 1 + fmap.file_name.len;
            if (n + 1 > map_path.len) return false;
            @memcpy(map_path[0 .. slash + 1], path[0 .. slash + 1]);
            @memcpy(map_path[slash + 1 .. n], fmap.file_name);
            map_path[n] = 0;
            return true;
        }
    }
}

fn load() void {
    table.len = 0;
    if (secure()) return;
    switch (mapFromEnvironment()) {
        .set => {},
        .unusable => return,
        .unset => if (!mapBesideSelf()) return,
    }
    const fd = openRead(@ptrCast(&map_path)) orelse return;
    defer _ = linux.close(fd);
    const got = readSome(fd, &text) orelse return;
    fmap.parse(text[0..got], &table) catch {};
}

/// The audit interface version: the one the loader offers. `la_objsearch` is
/// the same in every version, and a loader accepts its own.
export fn la_version(version: c_uint) callconv(.c) c_uint {
    load();
    return version;
}

/// The path the loader is to try in place of `name`. `name` comes back
/// unchanged when no row covers it.
export fn la_objsearch(name: [*:0]const u8, cookie: *usize, flag: c_uint) callconv(.c) [*:0]const u8 {
    _ = cookie;
    _ = flag;
    if (table.len == 0) return name;
    var n: usize = 0;
    while (name[n] != 0) : (n += 1) if (n + 1 >= fmap.max_path) return name;
    const got = table.rewrite(name[0..n], &result) orelse return name;
    return got.ptr;
}
