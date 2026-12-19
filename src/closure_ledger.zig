//! Pure-Zig verifier for `eb-stack-ledger-v1` Ed25519 signed heads and
//! RFC 9162 §2.1.3.2 SHA-256 Merkle inclusion proofs.
//!
//! Wire compatibility with `eb-stack/src/ledger.rs`:
//! - Head domain: `"eb-stack-ledger-v1"`
//! - Signed material: `"eb-stack-ledger-v1\t<size>\t<root>\t<ts>"`
//! - Leaf hash: `SHA-256(0x00 || record_line)`
//! - Node hash: `SHA-256(0x01 || left[32] || right[32])`
const std = @import("std");
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const closure_sig = @import("closure_sig.zig");
const Allocator = std.mem.Allocator;

/// Domain separator prefix for `eb-stack` signed ledger heads.
pub const domain = "eb-stack-ledger-v1";

/// Errors returned while parsing or verifying an `eb-stack` ledger proof.
pub const Error = error{
    InvalidJson,
    InvalidHex,
    InvalidPublicKey,
    WrongDomain,
    SignerMismatch,
    BadHeadSignature,
    InvalidProof,
    BindingMismatch,
} || Allocator.Error;

/// Ed25519-signed Merkle tree head emitted by `eb-stack ledger`.
pub const SignedHead = struct {
    domain: []const u8,
    size: u64,
    root: []const u8,
    ts: []const u8,
    public_key: []const u8,
    signature: []const u8,
};

/// Standalone JSON inclusion proof packet verifying a ledger record against a signed head.
pub const ProofPacket = struct {
    schema_version: u32 = 1,
    kind: []const u8 = "eb-stack-ledger-proof",
    record_line: []const u8,
    index: u64,
    proof: []const []const u8,
    head: SignedHead,
};

/// Result of a verified ledger inclusion proof and signed head.
pub const VerifiedLedger = struct {
    head_size: u64,
    head_root: []const u8,
    head_ts: []const u8,
    record_index: u64,
    public_key_hex: [64]u8,
};

/// RFC 9162 leaf hash: `SHA256(0x00 || data)`.
pub fn leafHash(data: []const u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update(&.{0x00});
    h.update(data);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// RFC 9162 interior node hash: `SHA256(0x01 || left || right)`.
pub fn nodeHash(left: [32]u8, right: [32]u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update(&.{0x01});
    h.update(&left);
    h.update(&right);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

fn hexDecode(comptime N: usize, hex: []const u8) Error![N]u8 {
    if (hex.len != N * 2) return error.InvalidHex;
    var out: [N]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return error.InvalidHex;
    return out;
}

/// Parse a trusted Ed25519 public key from any of:
/// - 64 lower/upper hex characters (as written in `eb-stack` heads)
/// - SubjectPublicKeyInfo PEM (`-----BEGIN PUBLIC KEY-----`)
/// - OpenSSH `ssh-ed25519 <base64>` line
pub fn parsePublicKey(a: Allocator, text: []const u8) Error![32]u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 64) {
        if (hexDecode(32, trimmed)) |k| return k else |_| {}
    }
    if (std.mem.indexOf(u8, trimmed, "-----BEGIN PUBLIC KEY-----")) |b| {
        const after = trimmed[b + "-----BEGIN PUBLIC KEY-----".len ..];
        const e = std.mem.indexOf(u8, after, "-----END PUBLIC KEY-----") orelse return error.InvalidPublicKey;
        var b64: std.ArrayList(u8) = .empty;
        defer b64.deinit(a);
        for (after[0..e]) |c| {
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
            try b64.append(a, c);
        }
        const n = std.base64.standard.Decoder.calcSizeForSlice(b64.items) catch return error.InvalidPublicKey;
        const der = try a.alloc(u8, n);
        defer a.free(der);
        std.base64.standard.Decoder.decode(der, b64.items) catch return error.InvalidPublicKey;
        // RFC 8410 Ed25519 SPKI DER is always 44 bytes: 12-byte header + 32-byte key.
        const spki_prefix = [_]u8{ 0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00 };
        if (der.len != 44 or !std.mem.eql(u8, der[0..12], &spki_prefix)) return error.InvalidPublicKey;
        var out: [32]u8 = undefined;
        @memcpy(&out, der[12..44]);
        return out;
    }
    // OpenSSH public key line (`ssh-ed25519 <base64> [comment]`)
    var toks = std.mem.tokenizeAny(u8, trimmed, " \t");
    while (toks.next()) |tok| {
        if (std.mem.eql(u8, tok, "ssh-ed25519")) {
            const b64 = toks.next() orelse return error.InvalidPublicKey;
            return closure_sig.parseSshEd25519Base64(a, b64) catch return error.InvalidPublicKey;
        }
    }
    return error.InvalidPublicKey;
}

/// RFC 9162 §2.1.3.2 Merkle inclusion proof verification.
pub fn verifyInclusion(leaf: [32]u8, index: u64, tree_size: u64, proof: []const [32]u8, expected_root: [32]u8) bool {
    if (tree_size == 0 or index >= tree_size) return false;
    var fn_idx = index;
    var sn = tree_size - 1;
    var r = leaf;

    for (proof) |p| {
        if (sn == 0) return false;
        if ((fn_idx & 1) != 0 or fn_idx == sn) {
            r = nodeHash(p, r);
            while ((fn_idx & 1) == 0 and fn_idx != 0) {
                fn_idx >>= 1;
                sn >>= 1;
            }
        } else {
            r = nodeHash(r, p);
        }
        fn_idx >>= 1;
        sn >>= 1;
    }
    if (sn != 0) return false;
    return std.mem.eql(u8, &r, &expected_root);
}

/// Compute the RFC 9162 Merkle root over `leaves` (helper for tests and proof checks).
pub fn merkleRoot(leaves: []const [32]u8) [32]u8 {
    if (leaves.len == 0) {
        var out: [32]u8 = undefined;
        Sha256.hash("", &out, .{});
        return out;
    }
    if (leaves.len == 1) return leaves[0];
    const k = largestPowerOfTwoLessThan(leaves.len);
    return nodeHash(merkleRoot(leaves[0..k]), merkleRoot(leaves[k..]));
}

/// Compute an RFC 9162 inclusion proof for `index` in `leaves` (innermost first).
pub fn buildInclusionProof(a: Allocator, leaves: []const [32]u8, index: usize) Allocator.Error![][32]u8 {
    var out: std.ArrayList([32]u8) = .empty;
    errdefer out.deinit(a);
    try buildProofRec(a, leaves, index, &out);
    return out.toOwnedSlice(a);
}

fn buildProofRec(a: Allocator, leaves: []const [32]u8, index: usize, out: *std.ArrayList([32]u8)) Allocator.Error!void {
    if (leaves.len <= 1) return;
    const k = largestPowerOfTwoLessThan(leaves.len);
    if (index < k) {
        try buildProofRec(a, leaves[0..k], index, out);
        try out.append(a, merkleRoot(leaves[k..]));
    } else {
        try buildProofRec(a, leaves[k..], index - k, out);
        try out.append(a, merkleRoot(leaves[0..k]));
    }
}

fn largestPowerOfTwoLessThan(n: usize) usize {
    var k: usize = 1;
    while ((k << 1) < n) k <<= 1;
    return k;
}

/// Verify a `SignedHead` against `trusted_pubkey`.
pub fn verifySignedHead(a: Allocator, head: SignedHead, trusted_pubkey: [32]u8) Error![32]u8 {
    if (!std.mem.eql(u8, head.domain, domain)) return error.WrongDomain;
    const signer_pk = try hexDecode(32, head.public_key);
    if (!std.mem.eql(u8, &signer_pk, &trusted_pubkey)) return error.SignerMismatch;
    const sig_bytes = try hexDecode(64, head.signature);
    const root_bytes = try hexDecode(32, head.root);

    const material = try std.fmt.allocPrint(a, "{s}\t{d}\t{s}\t{s}", .{ domain, head.size, head.root, head.ts });
    defer a.free(material);

    const pk = Ed25519.PublicKey.fromBytes(trusted_pubkey) catch return error.InvalidPublicKey;
    const sig = Ed25519.Signature.fromBytes(sig_bytes);
    sig.verifyStrict(material, pk) catch return error.BadHeadSignature;
    return root_bytes;
}

/// Verify a standalone `ProofPacket` JSON against `trusted_pubkey`, and verify
/// that `record_line` binds to `expected_digest_hex` (manifest or bundle SHA-256)
/// when provided.
fn countJsonKey(text: []const u8, key: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i + key.len + 2 <= text.len) : (i += 1) {
        if (text[i] != '"') continue;
        if (std.mem.eql(u8, text[i + 1 ..][0..key.len], key) and text[i + 1 + key.len] == '"') {
            n += 1;
            i += key.len;
        }
    }
    return n;
}

/// Verify a standalone `ProofPacket` JSON against `trusted_pubkey`.
/// When `expected_digest_hex` is set, only `bind_field` inside `closure`
/// may satisfy it. `closure_id` is not a stand-in for an archive or
/// manifest digest, and a repeated key is rejected.
pub fn verifyProofPacketJson(
    a: Allocator,
    packet_json: []const u8,
    trusted_pubkey: [32]u8,
    expected_digest_hex: ?[]const u8,
    bind_field: []const u8,
) Error!VerifiedLedger {
    const parsed = std.json.parseFromSlice(ProofPacket, a, packet_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidJson;
    defer parsed.deinit();
    const pkt = parsed.value;
    const root = try verifySignedHead(a, pkt.head, trusted_pubkey);

    const proof_nodes = try a.alloc([32]u8, pkt.proof.len);
    defer a.free(proof_nodes);
    for (pkt.proof, 0..) |hex, i| {
        proof_nodes[i] = try hexDecode(32, hex);
    }

    const leaf = leafHash(pkt.record_line);
    if (!verifyInclusion(leaf, pkt.index, pkt.head.size, proof_nodes, root)) {
        return error.InvalidProof;
    }

    if (expected_digest_hex) |digest| {
        if (countJsonKey(pkt.record_line, bind_field) != 1) return error.BindingMismatch;
        const ClosureFields = struct {
            closure_id: ?[]const u8 = null,
            archive_sha256: ?[]const u8 = null,
            manifest_sha256: ?[]const u8 = null,
        };
        const RecordFields = struct {
            action: ?[]const u8 = null,
            closure: ?ClosureFields = null,
        };
        const rec_parsed = std.json.parseFromSlice(RecordFields, a, pkt.record_line, .{ .ignore_unknown_fields = true }) catch return error.BindingMismatch;
        defer rec_parsed.deinit();
        const rec = rec_parsed.value;
        if (rec.action == null or !std.mem.eql(u8, rec.action.?, "closure")) {
            return error.BindingMismatch;
        }
        const cl = rec.closure orelse return error.BindingMismatch;
        const field: ?[]const u8 = if (std.mem.eql(u8, bind_field, "archive_sha256"))
            cl.archive_sha256
        else if (std.mem.eql(u8, bind_field, "manifest_sha256"))
            cl.manifest_sha256
        else if (std.mem.eql(u8, bind_field, "closure_id"))
            cl.closure_id
        else
            null;
        if (field == null or !std.mem.eql(u8, field.?, digest)) return error.BindingMismatch;
    }

    return .{
        .head_size = pkt.head.size,
        .head_root = try a.dupe(u8, pkt.head.root),
        .head_ts = try a.dupe(u8, pkt.head.ts),
        .record_index = pkt.index,
        .public_key_hex = std.fmt.bytesToHex(trusted_pubkey, .lower),
    };
}

test "RFC 9162 inclusion proofs and eb-stack-ledger-v1 Ed25519 heads verify across tree sizes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x11));
    const records = [_][]const u8{
        "{\"action\":\"install\",\"index\":0,\"module\":\"a/1\"}",
        "{\"action\":\"install\",\"index\":1,\"module\":\"b/1\"}",
        "{\"action\":\"closure\",\"closure\":{\"manifest_sha256\":\"deadbeef\"},\"index\":2,\"module\":\"c/1\"}",
        "{\"action\":\"install\",\"index\":3,\"module\":\"d/1\"}",
        "{\"action\":\"install\",\"index\":4,\"module\":\"e/1\"}",
    };
    var leaves: [records.len][32]u8 = undefined;
    for (records, 0..) |r, i| leaves[i] = leafHash(r);
    const root = merkleRoot(&leaves);
    const root_hex = std.fmt.bytesToHex(root, .lower);
    const pk_hex = std.fmt.bytesToHex(kp.public_key.bytes, .lower);

    const ts = "2026-12-08T12:00:00Z";
    const material = try std.fmt.allocPrint(a, "{s}\t{d}\t{s}\t{s}", .{ domain, records.len, root_hex, ts });
    const sig = try kp.sign(material, null);
    const sig_hex = std.fmt.bytesToHex(sig.toBytes(), .lower);

    for (records, 0..) |rec, idx| {
        const proof = try buildInclusionProof(a, &leaves, idx);
        var proof_hex = try a.alloc([]const u8, proof.len);
        for (proof, 0..) |node, j| {
            const h = std.fmt.bytesToHex(node, .lower);
            proof_hex[j] = try a.dupe(u8, &h);
        }
        const pkt = ProofPacket{
            .record_line = rec,
            .index = idx,
            .proof = proof_hex,
            .head = .{
                .domain = domain,
                .size = records.len,
                .root = &root_hex,
                .ts = ts,
                .public_key = &pk_hex,
                .signature = &sig_hex,
            },
        };
        var out: std.Io.Writer.Allocating = .init(a);
        try std.json.Stringify.value(pkt, .{}, &out.writer);
        const json = try out.toOwnedSlice();

        const expected_digest: ?[]const u8 = if (idx == 2) "deadbeef" else null;
        const verified = try verifyProofPacketJson(a, json, kp.public_key.bytes, expected_digest, "manifest_sha256");
        try std.testing.expectEqual(@as(u64, idx), verified.record_index);
    }

    // Wrong digest binding rejected
    const proof2 = try buildInclusionProof(a, &leaves, 2);
    var phex2 = try a.alloc([]const u8, proof2.len);
    for (proof2, 0..) |node, j| {
        const h = std.fmt.bytesToHex(node, .lower);
        phex2[j] = try a.dupe(u8, &h);
    }
    var bad_out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(ProofPacket{
        .record_line = records[2],
        .index = 2,
        .proof = phex2,
        .head = .{
            .domain = domain,
            .size = records.len,
            .root = &root_hex,
            .ts = ts,
            .public_key = &pk_hex,
            .signature = &sig_hex,
        },
    }, .{}, &bad_out.writer);
    try std.testing.expectError(error.BindingMismatch, verifyProofPacketJson(a, try bad_out.toOwnedSlice(), kp.public_key.bytes, "cafebabe", "manifest_sha256"));

    // Non-closure record carrying the digest string must be rejected by structured JSON binding check.
    const non_closure_rec = "{\"action\":\"install\",\"index\":0,\"module\":\"deadbeef\"}";
    var leaves_nc = [_][32]u8{leafHash(non_closure_rec)};
    const root_nc = merkleRoot(&leaves_nc);
    const root_nc_hex = std.fmt.bytesToHex(root_nc, .lower);
    const mat_nc = try std.fmt.allocPrint(a, "{s}\t1\t{s}\t{s}", .{ domain, root_nc_hex, ts });
    const sig_nc = try kp.sign(mat_nc, null);
    const sig_nc_hex = std.fmt.bytesToHex(sig_nc.toBytes(), .lower);
    var nc_out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(ProofPacket{
        .record_line = non_closure_rec,
        .index = 0,
        .proof = &.{},
        .head = .{
            .domain = domain,
            .size = 1,
            .root = &root_nc_hex,
            .ts = ts,
            .public_key = &pk_hex,
            .signature = &sig_nc_hex,
        },
    }, .{}, &nc_out.writer);
    try std.testing.expectError(error.BindingMismatch, verifyProofPacketJson(a, try nc_out.toOwnedSlice(), kp.public_key.bytes, "deadbeef", "manifest_sha256"));

    // Public key parsing supports hex, SPKI PEM, and OpenSSH ssh-ed25519
    try std.testing.expectEqualSlices(u8, &kp.public_key.bytes, &(try parsePublicKey(a, &pk_hex)));
    const ssh_line = try closure_sig.formatAllowedSignerLine(a, "ledger", kp.public_key.bytes);
    try std.testing.expectEqualSlices(u8, &kp.public_key.bytes, &(try parsePublicKey(a, ssh_line)));
}
