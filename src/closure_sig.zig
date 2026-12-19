//! OpenSSH `SSHSIG` v1 Ed25519 signature verification and signing for
//! `eb-local closure` (namespace `"eb-local-closure-v1"`).
//!
//! Wire format reference: OpenSSH `PROTOCOL.sshsig` (version 1).
//! Verification is pure Zig (`std.crypto.sign.Ed25519` + `Sha512`/`Sha256`)
//! so `closure verify` and `closure import` need no external `ssh-keygen`.
const std = @import("std");
const common = @import("zig_common");
const proc = common.proc;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Allocator = std.mem.Allocator;

/// Default SSHSIG namespace for `eb-local closure` archive signatures.
pub const default_namespace = "eb-local-closure-v1";
/// SSHSIG namespace for signed restricted-package export grants.
pub const grant_namespace = "eb-local-closure-grant-v1";

/// Errors returned while parsing, signing, or verifying an SSHSIG signature.
pub const Error = error{
    InvalidArmor,
    InvalidBase64,
    InvalidFormat,
    UnsupportedVersion,
    UnsupportedKeyType,
    UnsupportedHash,
    NamespaceMismatch,
    BadSignature,
    UntrustedSigner,
    SignFailed,
} || Allocator.Error;

/// Decoded fields of an OpenSSH `SSHSIG` v1 Ed25519 signature blob.
pub const ParsedSig = struct {
    pubkey: [32]u8,
    namespace: []const u8,
    hash_alg: []const u8,
    sig_bytes: [64]u8,
};

/// One principal-to-Ed25519-key mapping from an `allowed_signers` file.
pub const AllowedSigner = struct {
    principal: []const u8,
    pubkey: [32]u8,
    namespaces: ?[]const u8 = null,
    /// Unix time. The key is not accepted before this instant.
    valid_after: ?i64 = null,
    /// Unix time. The key is not accepted at or after this instant.
    valid_before: ?i64 = null,
};

/// Principal and public-key hex confirmed by signature verification.
pub const VerifiedSigner = struct {
    principal: []const u8,
    pubkey_hex: [64]u8,
};

fn readU32Be(buf: []const u8, pos: *usize) Error!u32 {
    if (pos.* + 4 > buf.len) return error.InvalidFormat;
    const v = std.mem.readInt(u32, buf[pos.*..][0..4], .big);
    pos.* += 4;
    return v;
}

fn readSshString(buf: []const u8, pos: *usize) Error![]const u8 {
    const n = try readU32Be(buf, pos);
    if (pos.* + n > buf.len) return error.InvalidFormat;
    const s = buf[pos.* .. pos.* + n];
    pos.* += n;
    return s;
}

fn appendSshString(out: *std.ArrayList(u8), a: Allocator, s: []const u8) Allocator.Error!void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(s.len), .big);
    try out.appendSlice(a, &len_buf);
    try out.appendSlice(a, s);
}

fn decodeArmor(a: Allocator, armored: []const u8) Error![]u8 {
    const begin_marker = "-----BEGIN SSH SIGNATURE-----";
    const end_marker = "-----END SSH SIGNATURE-----";
    const b_idx = std.mem.indexOf(u8, armored, begin_marker) orelse return error.InvalidArmor;
    const after_begin = armored[b_idx + begin_marker.len ..];
    const e_idx = std.mem.indexOf(u8, after_begin, end_marker) orelse return error.InvalidArmor;
    const middle = after_begin[0..e_idx];

    var b64: std.ArrayList(u8) = .empty;
    defer b64.deinit(a);
    for (middle) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
        try b64.append(a, c);
    }
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64.items) catch return error.InvalidBase64;
    const out = try a.alloc(u8, dec_len);
    errdefer a.free(out);
    std.base64.standard.Decoder.decode(out, b64.items) catch return error.InvalidBase64;
    return out;
}

/// Parse an OpenSSH `ssh-ed25519` public key blob (`string "ssh-ed25519" || string key[32]`).
pub fn parseSshEd25519KeyBlob(blob: []const u8) Error![32]u8 {
    var pos: usize = 0;
    const ktype = try readSshString(blob, &pos);
    if (!std.mem.eql(u8, ktype, "ssh-ed25519")) return error.UnsupportedKeyType;
    const raw = try readSshString(blob, &pos);
    if (raw.len != 32 or pos != blob.len) return error.InvalidFormat;
    var out: [32]u8 = undefined;
    @memcpy(&out, raw);
    return out;
}

/// Parse a base64-encoded OpenSSH `ssh-ed25519` public key field.
pub fn parseSshEd25519Base64(a: Allocator, b64: []const u8) Error![32]u8 {
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidBase64;
    const blob = try a.alloc(u8, dec_len);
    defer a.free(blob);
    std.base64.standard.Decoder.decode(blob, b64) catch return error.InvalidBase64;
    return parseSshEd25519KeyBlob(blob);
}

/// Parse an armored OpenSSH `SSHSIG` v1 Ed25519 signature.
pub fn parseSshSig(a: Allocator, armored: []const u8) Error!ParsedSig {
    const blob = try decodeArmor(a, armored);
    // Keep blob owned by caller arena; namespace/hash_alg slice into it.
    if (blob.len < 10 or !std.mem.eql(u8, blob[0..6], "SSHSIG")) return error.InvalidFormat;
    var pos: usize = 6;
    const version = try readU32Be(blob, &pos);
    if (version != 1) return error.UnsupportedVersion;

    const pk_blob = try readSshString(blob, &pos);
    const pubkey = try parseSshEd25519KeyBlob(pk_blob);
    const namespace = try readSshString(blob, &pos);
    const reserved = try readSshString(blob, &pos);
    if (reserved.len != 0) return error.InvalidFormat;
    const hash_alg = try readSshString(blob, &pos);
    const sig_blob = try readSshString(blob, &pos);
    if (pos != blob.len) return error.InvalidFormat;

    var spos: usize = 0;
    const stype = try readSshString(sig_blob, &spos);
    if (!std.mem.eql(u8, stype, "ssh-ed25519")) return error.UnsupportedKeyType;
    const raw_sig = try readSshString(sig_blob, &spos);
    if (raw_sig.len != 64 or spos != sig_blob.len) return error.InvalidFormat;

    var sig_bytes: [64]u8 = undefined;
    @memcpy(&sig_bytes, raw_sig);
    return .{
        .pubkey = pubkey,
        .namespace = namespace,
        .hash_alg = hash_alg,
        .sig_bytes = sig_bytes,
    };
}

fn buildSignedPreimage(a: Allocator, namespace: []const u8, hash_alg: []const u8, message: []const u8) Error![]u8 {
    var digest_buf: [64]u8 = undefined;
    const digest: []const u8 = if (std.mem.eql(u8, hash_alg, "sha512")) blk: {
        Sha512.hash(message, digest_buf[0..64], .{});
        break :blk digest_buf[0..64];
    } else if (std.mem.eql(u8, hash_alg, "sha256")) blk: {
        Sha256.hash(message, digest_buf[0..32], .{});
        break :blk digest_buf[0..32];
    } else return error.UnsupportedHash;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "SSHSIG");
    try appendSshString(&out, a, namespace);
    try appendSshString(&out, a, ""); // reserved
    try appendSshString(&out, a, hash_alg);
    try appendSshString(&out, a, digest);
    return out.toOwnedSlice(a);
}

/// Verify an armored `SSHSIG` over `message` under `expected_namespace`.
/// Returns the verified signer's 32-byte Ed25519 public key.
pub fn verifySshSig(a: Allocator, armored: []const u8, message: []const u8, expected_namespace: []const u8) Error![32]u8 {
    const parsed = try parseSshSig(a, armored);
    if (!std.mem.eql(u8, parsed.namespace, expected_namespace)) return error.NamespaceMismatch;
    const preimage = try buildSignedPreimage(a, parsed.namespace, parsed.hash_alg, message);
    defer a.free(preimage);

    const pk = Ed25519.PublicKey.fromBytes(parsed.pubkey) catch return error.BadSignature;
    const sig = Ed25519.Signature.fromBytes(parsed.sig_bytes);
    sig.verifyStrict(preimage, pk) catch return error.BadSignature;
    return parsed.pubkey;
}

fn isKeyType(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "ssh-ed25519") or
        std.mem.startsWith(u8, tok, "ssh-") or
        std.mem.startsWith(u8, tok, "ecdsa-") or
        std.mem.startsWith(u8, tok, "sk-");
}

fn nextAllowedSignersField(line: []const u8, pos: *usize) ?[]const u8 {
    while (pos.* < line.len and (line[pos.*] == ' ' or line[pos.*] == '\t')) : (pos.* += 1) {}
    if (pos.* >= line.len) return null;
    const start = pos.*;
    var in_quotes = false;
    while (pos.* < line.len) : (pos.* += 1) {
        const c = line[pos.*];
        if (c == '"') {
            in_quotes = !in_quotes;
        } else if (!in_quotes and (c == ' ' or c == '\t')) {
            break;
        }
    }
    return line[start..pos.*];
}

fn optionValue(item: []const u8, name: []const u8) ?[]const u8 {
    const head = name.len + 1;
    if (item.len < head or !std.mem.startsWith(u8, item, name) or item[name.len] != '=') return null;
    var val = item[head..];
    if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') val = val[1 .. val.len - 1];
    return val;
}

/// OpenSSH `valid-before` / `valid-after`: `YYYYMMDD` or `YYYYMMDDHHMMSS`, UTC.
fn parseOpenSshTime(s: []const u8) ?i64 {
    if (s.len != 8 and s.len != 14) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const year = std.fmt.parseInt(i32, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i32, s[4..6], 10) catch return null;
    const day = std.fmt.parseInt(u32, s[6..8], 10) catch return null;
    var hour: u32 = 0;
    var minute: u32 = 0;
    var sec: u32 = 0;
    if (s.len == 14) {
        hour = std.fmt.parseInt(u32, s[8..10], 10) catch return null;
        minute = std.fmt.parseInt(u32, s[10..12], 10) catch return null;
        sec = std.fmt.parseInt(u32, s[12..14], 10) catch return null;
    }
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or sec > 60) return null;
    var y = year;
    const m: u32 = @intCast(month);
    if (m <= 2) y -= 1;
    const era: i32 = if (y >= 0) @divFloor(y, 400) else @divFloor(y - 399, 400);
    const yoe: u32 = @intCast(y - era * 400);
    const m_adj: u32 = if (m > 2) m - 3 else m + 9;
    const doy: u32 = (153 * m_adj + 2) / 5 + day - 1;
    const doe: u32 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    const days: i64 = @as(i64, era) * 146097 + @as(i64, doe) - 719468;
    return days * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + sec;
}

const SignerOptions = struct {
    namespaces: ?[]const u8 = null,
    valid_after: ?i64 = null,
    valid_before: ?i64 = null,
    cert_authority: bool = false,
    bad: bool = false,
};

fn parseSignerOptions(opts: []const u8) SignerOptions {
    var out: SignerOptions = .{};
    var i: usize = 0;
    while (i < opts.len) {
        while (i < opts.len and opts[i] == ',') : (i += 1) {}
        if (i >= opts.len) break;
        const start = i;
        var in_quotes = false;
        while (i < opts.len) : (i += 1) {
            if (opts[i] == '"') in_quotes = !in_quotes else if (!in_quotes and opts[i] == ',') break;
        }
        const item = opts[start..i];
        if (std.mem.eql(u8, item, "cert-authority")) {
            out.cert_authority = true;
        } else if (optionValue(item, "namespaces")) |val| {
            out.namespaces = val;
        } else if (optionValue(item, "valid-before")) |val| {
            out.valid_before = parseOpenSshTime(val) orelse {
                out.bad = true;
                return out;
            };
        } else if (optionValue(item, "valid-after")) |val| {
            out.valid_after = parseOpenSshTime(val) orelse {
                out.bad = true;
                return out;
            };
        }
    }
    return out;
}

fn namespaceMatchesList(ns_list: []const u8, target: []const u8) bool {
    var it = std.mem.splitScalar(u8, ns_list, ',');
    while (it.next()) |pat| {
        if (pat.len == 0) continue;
        if (std.mem.eql(u8, pat, "*") or std.mem.eql(u8, pat, target)) return true;
        if (pat[pat.len - 1] == '*' and std.mem.startsWith(u8, target, pat[0 .. pat.len - 1])) return true;
    }
    return false;
}

/// Parse an OpenSSH `allowed_signers` file (lines of
/// `<principal> [options] ssh-ed25519 <base64> [comment]`).
pub fn parseAllowedSigners(a: Allocator, text: []const u8) Error![]AllowedSigner {
    var out: std.ArrayList(AllowedSigner) = .empty;
    errdefer out.deinit(a);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var pos: usize = 0;
        const principal = nextAllowedSignersField(line, &pos) orelse continue;
        var ktype = nextAllowedSignersField(line, &pos) orelse continue;
        var opt: SignerOptions = .{};
        if (!isKeyType(ktype)) {
            opt = parseSignerOptions(ktype);
            if (opt.bad or opt.cert_authority) continue;
            ktype = nextAllowedSignersField(line, &pos) orelse continue;
        }
        if (!std.mem.eql(u8, ktype, "ssh-ed25519")) continue;
        const b64 = nextAllowedSignersField(line, &pos) orelse continue;
        const pk = parseSshEd25519Base64(a, b64) catch continue;
        try out.append(a, .{
            .principal = principal,
            .pubkey = pk,
            .namespaces = opt.namespaces,
            .valid_after = opt.valid_after,
            .valid_before = opt.valid_before,
        });
    }
    return out.toOwnedSlice(a);
}

/// Verify an armored `SSHSIG` against an `allowed_signers` list.
pub fn verifyAllowed(
    a: Allocator,
    armored: []const u8,
    message: []const u8,
    expected_namespace: []const u8,
    allowed: []const AllowedSigner,
) Error!VerifiedSigner {
    const pk = try verifySshSig(a, armored, message, expected_namespace);
    const now = common.time.realtimeSec();
    for (allowed) |entry| {
        if (std.mem.eql(u8, &entry.pubkey, &pk)) {
            if (entry.valid_after) |t| if (now < t) continue;
            if (entry.valid_before) |t| if (now >= t) continue;
            if (entry.namespaces) |ns_list| {
                if (!namespaceMatchesList(ns_list, expected_namespace)) continue;
            }
            return .{
                .principal = entry.principal,
                .pubkey_hex = std.fmt.bytesToHex(pk, .lower),
            };
        }
    }
    return error.UntrustedSigner;
}

/// Produce a standard OpenSSH `SSHSIG` v1 armored signature using an Ed25519
/// `KeyPair` directly in pure Zig (compatible with `ssh-keygen -Y verify`).
pub fn signRaw(a: Allocator, kp: Ed25519.KeyPair, message: []const u8, namespace: []const u8) Error![]u8 {
    const hash_alg = "sha512";
    const preimage = try buildSignedPreimage(a, namespace, hash_alg, message);
    defer a.free(preimage);
    const sig = kp.sign(preimage, null) catch return error.SignFailed;

    var pk_blob: std.ArrayList(u8) = .empty;
    defer pk_blob.deinit(a);
    try appendSshString(&pk_blob, a, "ssh-ed25519");
    try appendSshString(&pk_blob, a, &kp.public_key.bytes);

    var sig_blob: std.ArrayList(u8) = .empty;
    defer sig_blob.deinit(a);
    try appendSshString(&sig_blob, a, "ssh-ed25519");
    try appendSshString(&sig_blob, a, &sig.toBytes());

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(a);
    try wire.appendSlice(a, "SSHSIG");
    var ver_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &ver_buf, 1, .big);
    try wire.appendSlice(a, &ver_buf);
    try appendSshString(&wire, a, pk_blob.items);
    try appendSshString(&wire, a, namespace);
    try appendSshString(&wire, a, "");
    try appendSshString(&wire, a, hash_alg);
    try appendSshString(&wire, a, sig_blob.items);

    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(wire.items.len));
    defer a.free(b64);
    _ = enc.encode(b64, wire.items);

    var armored: std.ArrayList(u8) = .empty;
    errdefer armored.deinit(a);
    try armored.appendSlice(a, "-----BEGIN SSH SIGNATURE-----\n");
    var i: usize = 0;
    while (i < b64.len) : (i += 70) {
        const end = @min(i + 70, b64.len);
        try armored.appendSlice(a, b64[i..end]);
        try armored.append(a, '\n');
    }
    try armored.appendSlice(a, "-----END SSH SIGNATURE-----\n");
    return armored.toOwnedSlice(a);
}

/// A short token an `allowed_signers` principal may contain.
fn principalOk(p: []const u8) bool {
    if (p.len == 0 or p.len > 128) return false;
    for (p) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        switch (c) {
            '_', '-', '.', '@', '+', '/', '=' => {},
            else => return false,
        }
    }
    return true;
}

/// One OpenSSH `allowed_signers` line for `principal` and an Ed25519 `pubkey`.
pub fn formatAllowedSignerLine(a: Allocator, principal: []const u8, pubkey: [32]u8) (error{BadPrincipal} || Allocator.Error)![]u8 {
    if (!principalOk(principal)) return error.BadPrincipal;
    var pk_blob: std.ArrayList(u8) = .empty;
    defer pk_blob.deinit(a);
    try appendSshString(&pk_blob, a, "ssh-ed25519");
    try appendSshString(&pk_blob, a, &pubkey);
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(pk_blob.items.len));
    defer a.free(b64);
    _ = enc.encode(b64, pk_blob.items);
    return std.fmt.allocPrint(a, "{s} ssh-ed25519 {s}\n", .{ principal, b64 });
}

/// Sign `message` with an OpenSSH private key file via `ssh-keygen -Y sign`.
pub fn signWithSshKeygen(
    a: Allocator,
    key_path: []const u8,
    message: []const u8,
    namespace: []const u8,
    path_env: []const u8,
    envp: proc.Envp,
) Error![]u8 {
    const exe = (proc.which(a, "ssh-keygen", path_env) catch return error.SignFailed) orelse return error.SignFailed;
    const r = proc.run(a, exe, &.{ exe, "-Y", "sign", "-n", namespace, "-f", key_path }, envp, .{
        .stdin = message,
        .stdout_limit = 64 * 1024,
        .stderr_limit = 8192,
        .timeout_ms = 60_000,
    }) catch return error.SignFailed;
    if (r.term.code() != 0) return error.SignFailed;
    return r.stdout;
}

test "SSHSIG v1 Ed25519 pure-Zig sign, verify, allowed_signers, and tamper rejection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const seed: [32]u8 = @splat(0x42);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    const msg = "{\"schema_version\":1,\"closure_id\":\"abc\"}\n";
    const armored = try signRaw(a, kp, msg, default_namespace);

    const allowed_text = try formatAllowedSignerLine(a, "builder@site.example", kp.public_key.bytes);
    const allowed = try parseAllowedSigners(a, allowed_text);
    const v = try verifyAllowed(a, armored, msg, default_namespace, allowed);
    try std.testing.expectEqualStrings("builder@site.example", v.principal);

    // Wrong namespace rejected
    try std.testing.expectError(error.NamespaceMismatch, verifySshSig(a, armored, msg, "wrong-ns"));
    // Tampered payload rejected
    try std.testing.expectError(error.BadSignature, verifySshSig(a, armored, "tampered", default_namespace));
    // Untrusted key rejected
    const other = try Ed25519.KeyPair.generateDeterministic(@splat(0x99));
    const other_text = try formatAllowedSignerLine(a, "other@site.example", other.public_key.bytes);
    const other_allowed = try parseAllowedSigners(a, other_text);
    try std.testing.expectError(error.UntrustedSigner, verifyAllowed(a, armored, msg, default_namespace, other_allowed));

    // OpenSSH namespaces="..." option is enforced on allowed_signers entries
    const pub_tok = std.mem.trim(u8, allowed_text["builder@site.example ".len..], "\r\n");
    const ns_restricted = try std.fmt.allocPrint(a, "builder@site.example namespaces=\"other-ns\" {s}\n", .{pub_tok});
    const ns_allowed = try parseAllowedSigners(a, ns_restricted);
    try std.testing.expectError(error.UntrustedSigner, verifyAllowed(a, armored, msg, default_namespace, ns_allowed));
    const ns_matching = try std.fmt.allocPrint(a, "builder@site.example namespaces=\"eb-local-closure-*,file\" {s}\n", .{pub_tok});
    const ns_ok = try parseAllowedSigners(a, ns_matching);
    const v2 = try verifyAllowed(a, armored, msg, default_namespace, ns_ok);
    try std.testing.expectEqualStrings("builder@site.example", v2.principal);
}
