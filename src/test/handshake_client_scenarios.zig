//! Black-box client scenarios over the public record-engine API.

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;
const builtin = @import("builtin");

const Sha256 = @import("crypto").sha2.Sha256;
const fixtures = @import("fixtures");

const fuzz_compat = @import("../fuzz_compat.zig");
const memx = @import("../memx.zig");
const tls = @import("../root.zig");
const capabilities = tls.capabilities;
const CipherSuite = tls.CipherSuite;
const client_hello = tls.client_hello;
const ClientHandshake = tls.ClientHandshake;
const Config = ClientHandshake.Config;
const HandshakeReader = ClientHandshake.HandshakeReader;
const HybridPolicy = ClientHandshake.HybridPolicy;
const KeyPairs = ClientHandshake.KeyPairs;
const SessionTicket = ClientHandshake.SessionTicket;
const StartError = ClientHandshake.StartError;
const extension_type = tls.extension_type;
const frame = tls.frame;
const hkdf = tls.hkdf;
const NamedGroup = tls.kex.NamedGroup;
const p256 = tls.p256;
const server_hello = tls.server_hello;
const signature = tls.signature;
const SignatureScheme = tls.SignatureScheme;
const x25519 = tls.x25519;
const peer_layer = @import("peer_layer.zig");

var test_leaf_key_storage: [ClientHandshake.leaf_key_storage_len]u8 = undefined;

test "SessionTicket.secureZero erases identity, PSK, and metadata" {
    var ticket: SessionTicket = .init(0x11111111, 0x22222222, .aes_256_gcm_sha384, 0x33333333);
    ticket.identity.appendSliceAssumeCapacity(&(@as([256]u8, @splat(0xaa))));
    ticket.psk.appendSliceAssumeCapacity(&(@as([48]u8, @splat(0xbb))));
    ticket.secureZero();
    try testing.expect(mem.allEqual(u8, mem.asBytes(&ticket), 0));
}

const sample_ticket_identity_len = 92;

/// RFC 8446 §4.6.1 — representative ticket material: a 92-byte sealed
/// identity (the fixed `tls.ticket` size), a SHA-256 resumption PSK, ALPN,
/// and a server name.
fn sampleTicket(psk_fill: u8) SessionTicket {
    var ticket: SessionTicket = .init(0x12345678, 3600, .aes_128_gcm_sha256, 0x4000);
    const identity: [sample_ticket_identity_len]u8 = @splat(0xa5);
    const psk: [32]u8 = @splat(psk_fill);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.alpn_protocol.appendSliceAssumeCapacity("h2");
    ticket.server_name.appendSliceAssumeCapacity("example.com");
    return ticket;
}

// RFC 8446 §4.6.1 — the compact encoding packs only active bytes, is
// decodable zero-copy, and round-trips through `decode` and `toTicket`.
test "SessionTicket: compact encode/decode/decodeView round-trip" {
    var ticket = sampleTicket(0x42);
    defer ticket.secureZero();
    try testing.expectEqual(@as(usize, 1096), @sizeOf(SessionTicket));
    // 1 version + 2 suite + 4 age_add + 4 lifetime + 1 flag + 4 early_data
    // + 2+92 identity + 2+32 psk + 2+2 alpn + 2+11 server_name.
    const expected_len: usize = 161;
    try testing.expectEqual(expected_len, ticket.encodedLen());
    try testing.expect(ticket.encodedLen() <= 200);
    var buf: [SessionTicket.max_encoded_len]u8 = undefined;
    const encoded = try ticket.encode(&buf);
    try testing.expectEqual(expected_len, encoded.len);

    const view = try SessionTicket.decodeView(encoded);
    try testing.expectEqual(ticket.ticket_age_add, view.ticket_age_add);
    try testing.expectEqual(ticket.ticket_lifetime, view.ticket_lifetime);
    try testing.expectEqual(ticket.max_early_data_size, view.max_early_data_size);
    try testing.expectEqual(ticket.cipher_suite, view.cipher_suite);
    try testing.expectEqualSlices(u8, ticket.identity.constSlice(), view.identity);
    try testing.expectEqualSlices(u8, ticket.psk.constSlice(), view.psk);
    try testing.expectEqualSlices(u8, ticket.alpn_protocol.constSlice(), view.alpn_protocol);
    try testing.expectEqualSlices(u8, ticket.server_name.constSlice(), view.server_name);
    // The view borrows the encoded buffer rather than copying it.
    try testing.expectEqual(@intFromPtr(encoded.ptr) + 18, @intFromPtr(view.identity.ptr));
    try testing.expectEqual(@intFromPtr(encoded.ptr) + 150, @intFromPtr(view.server_name.ptr));

    var view_buf: [SessionTicket.max_encoded_len]u8 = undefined;
    try testing.expectEqualSlices(u8, encoded, try view.encode(&view_buf));

    var decoded: SessionTicket = try .decode(encoded);
    defer decoded.secureZero();
    var decoded_buf: [SessionTicket.max_encoded_len]u8 = undefined;
    try testing.expectEqualSlices(u8, encoded, try decoded.encode(&decoded_buf));

    var copy = try view.toTicket();
    defer copy.secureZero();
    var copy_buf: [SessionTicket.max_encoded_len]u8 = undefined;
    try testing.expectEqualSlices(u8, encoded, try copy.encode(&copy_buf));

    const own_view = ticket.view();
    try testing.expectEqualSlices(u8, view.identity, own_view.identity);
    try testing.expectEqualSlices(u8, view.server_name, own_view.server_name);
}

// RFC 8446 §4.6.1 — the capacity-sized ticket fits `max_encoded_len`, and
// omitting early_data saves its 4-byte value.
test "SessionTicket: compact encoding covers capacity and absent early_data" {
    var ticket: SessionTicket = .init(7, 3600, .aes_256_gcm_sha384, 0xffff_ffff);
    defer ticket.secureZero();
    const identity: [SessionTicket.max_identity_len]u8 = @splat(0x11);
    const psk: [48]u8 = @splat(0x22);
    const alpn: [SessionTicket.max_alpn_len]u8 = @splat('a');
    const server: [SessionTicket.max_server_name_len]u8 = @splat('b');
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.alpn_protocol.appendSliceAssumeCapacity(&alpn);
    ticket.server_name.appendSliceAssumeCapacity(&server);
    try testing.expectEqual(SessionTicket.max_encoded_len, ticket.encodedLen());

    var buf: [SessionTicket.max_encoded_len]u8 = undefined;
    const encoded = try ticket.encode(&buf);
    try testing.expectEqual(SessionTicket.max_encoded_len, encoded.len);
    const decoded: SessionTicket = try .decode(encoded);
    try testing.expectEqual(ticket.cipher_suite, decoded.cipher_suite);
    try testing.expectEqualSlices(u8, &identity, decoded.identity.constSlice());
    try testing.expectEqualSlices(u8, &psk, decoded.psk.constSlice());
    try testing.expectEqualSlices(u8, &alpn, decoded.alpn_protocol.constSlice());
    try testing.expectEqualSlices(u8, &server, decoded.server_name.constSlice());

    ticket.max_early_data_size = 0;
    const zero_early = try ticket.encode(&buf);
    try testing.expectEqual(SessionTicket.max_encoded_len, zero_early.len);
    const zero_view = try SessionTicket.decodeView(zero_early);
    try testing.expectEqual(@as(?u32, 0), zero_view.max_early_data_size);
    var zero_decoded: SessionTicket = try .decode(zero_early);
    defer zero_decoded.secureZero();
    try testing.expectEqual(@as(?u32, 0), zero_decoded.max_early_data_size);

    var short_buf: [SessionTicket.max_encoded_len]u8 = @splat(0xcc);
    try testing.expectError(
        error.BufferTooShort,
        ticket.encode(short_buf[0 .. ticket.encodedLen() - 1]),
    );
    for (short_buf) |byte| try testing.expectEqual(@as(u8, 0xcc), byte);

    ticket.max_early_data_size = null;
    const without_early = try ticket.encode(&buf);
    try testing.expectEqual(SessionTicket.max_encoded_len - 4, without_early.len);
    const view = try SessionTicket.decodeView(without_early);
    try testing.expectEqual(@as(?u32, null), view.max_early_data_size);

    try testing.expectError(
        error.BufferTooShort,
        view.encode(short_buf[0 .. view.encodedLen() - 1]),
    );
    for (short_buf) |byte| try testing.expectEqual(@as(u8, 0xcc), byte);
}

// RFC 8446 §4.6.1 — the view and the struct share expiry and server-name
// binding semantics.
test "SessionTicket.View: expiry and server-name matching" {
    var ticket = sampleTicket(0x42);
    defer ticket.secureZero();
    var buf: [SessionTicket.max_encoded_len]u8 = undefined;
    const encoded = try ticket.encode(&buf);
    const view = try SessionTicket.decodeView(encoded);
    try testing.expect(!view.isExpired(3_599_999));
    try testing.expect(view.isExpired(3_600_000));
    try testing.expect(view.matchesServerName("EXAMPLE.com"));
    try testing.expect(!view.matchesServerName("other.example"));
    try testing.expect(!view.matchesServerName(null));

    const empty_name_view: SessionTicket.View = .{
        .identity = view.identity,
        .psk = view.psk,
        .ticket_age_add = view.ticket_age_add,
        .ticket_lifetime = 0,
        .max_early_data_size = view.max_early_data_size,
        .cipher_suite = view.cipher_suite,
        .alpn_protocol = view.alpn_protocol,
        .server_name = "",
    };
    try testing.expect(empty_name_view.isExpired(0));
    try testing.expect(empty_name_view.matchesServerName(null));
    try testing.expect(empty_name_view.matchesServerName(""));
}

fn expectTicketPatchRejected(
    encoded: []const u8,
    offset: usize,
    patch: []const u8,
    expected: SessionTicket.DecodeError,
) !void {
    var work: [SessionTicket.max_encoded_len]u8 = undefined;
    @memcpy(work[0..encoded.len], encoded);
    @memcpy(work[offset..][0..patch.len], patch);
    const bytes = work[0..encoded.len];
    try testing.expectError(expected, SessionTicket.decodeView(bytes));
    try testing.expectError(expected, SessionTicket.decode(bytes));
}

// RFC 8446 §4.6.1 — every truncated prefix, trailing byte, and invalid field
// is rejected by both decoders before any copy.
test "SessionTicket.decode rejects malformed compact encodings" {
    var ticket = sampleTicket(0x42);
    defer ticket.secureZero();
    var buf: [SessionTicket.max_encoded_len]u8 = undefined;
    const encoded = try ticket.encode(&buf);
    try testing.expectEqual(@as(usize, 161), encoded.len);

    for (0..encoded.len) |cut| {
        try testing.expectError(
            error.UnexpectedEof,
            SessionTicket.decodeView(encoded[0..cut]),
        );
    }

    var with_trailing: [162]u8 = undefined;
    @memcpy(with_trailing[0..encoded.len], encoded);
    with_trailing[encoded.len] = 0;
    try testing.expectError(error.TrailingBytes, SessionTicket.decodeView(&with_trailing));
    try testing.expectError(error.TrailingBytes, SessionTicket.decode(&with_trailing));

    // Offsets for the 161-byte sample layout.
    try expectTicketPatchRejected(encoded, 0, &.{0x02}, error.UnsupportedVersion);
    try expectTicketPatchRejected(encoded, 1, &.{ 0x13, 0x04 }, error.InvalidCipherSuite);
    try expectTicketPatchRejected(encoded, 11, &.{0x02}, error.InvalidEarlyDataFlag);
    try expectTicketPatchRejected(encoded, 16, &.{ 0x00, 0x00 }, error.EmptyIdentity);
    try expectTicketPatchRejected(encoded, 16, &.{ 0x02, 0x01 }, error.IdentityTooLong);
    // Identity length within capacity but past the remaining bytes.
    try expectTicketPatchRejected(encoded, 16, &.{ 0x00, 200 }, error.UnexpectedEof);
    try expectTicketPatchRejected(encoded, 110, &.{ 0x00, 0x1f }, error.InvalidPskLength);
    try expectTicketPatchRejected(encoded, 110, &.{ 0x00, 0x21 }, error.InvalidPskLength);
    try expectTicketPatchRejected(encoded, 110, &.{ 0x00, 0x30 }, error.InvalidPskLength);
    // SHA-384 suite requires a 48-byte PSK; the sample carries 32.
    try expectTicketPatchRejected(encoded, 1, &.{ 0x13, 0x02 }, error.InvalidPskLength);
    try expectTicketPatchRejected(encoded, 144, &.{ 0x01, 0x00 }, error.AlpnTooLong);
    try expectTicketPatchRejected(encoded, 148, &.{ 0x01, 0x00 }, error.ServerNameTooLong);
    // Max-width u16 lengths must be rejected before any narrow arithmetic.
    try expectTicketPatchRejected(encoded, 16, &.{ 0xff, 0xff }, error.IdentityTooLong);
    try expectTicketPatchRejected(encoded, 110, &.{ 0xff, 0xff }, error.InvalidPskLength);
    try expectTicketPatchRejected(encoded, 144, &.{ 0xff, 0xff }, error.AlpnTooLong);
    try expectTicketPatchRejected(encoded, 148, &.{ 0xff, 0xff }, error.ServerNameTooLong);

    // A caller-built view is validated before copying into the struct.
    const base_view = try SessionTicket.decodeView(encoded);
    var bad_view = base_view;
    bad_view.identity = &.{};
    try testing.expectError(error.EmptyIdentity, bad_view.toTicket());
    const oversized_identity: [SessionTicket.max_identity_len + 1]u8 = @splat(0x11);
    bad_view = base_view;
    bad_view.identity = &oversized_identity;
    try testing.expectError(error.IdentityTooLong, bad_view.toTicket());
    bad_view = base_view;
    bad_view.psk = base_view.psk[0..31];
    try testing.expectError(error.InvalidPskLength, bad_view.toTicket());
    const oversized: [SessionTicket.max_alpn_len + 1]u8 = @splat('a');
    bad_view = base_view;
    bad_view.alpn_protocol = &oversized;
    try testing.expectError(error.AlpnTooLong, bad_view.toTicket());
    const oversized_name: [SessionTicket.max_server_name_len + 1]u8 = @splat('a');
    bad_view = base_view;
    bad_view.server_name = &oversized_name;
    try testing.expectError(error.ServerNameTooLong, bad_view.toTicket());
}

fn fuzzSessionTicketDecode(_: void, input: []const u8) anyerror!void {
    const view = SessionTicket.decodeView(input) catch return;
    var view_buf: [SessionTicket.max_encoded_len]u8 = undefined;
    const reencoded = try view.encode(&view_buf);
    try testing.expectEqualSlices(u8, input, reencoded);
    var ticket: SessionTicket = try .decode(input);
    defer ticket.secureZero();
    var ticket_buf: [SessionTicket.max_encoded_len]u8 = undefined;
    const reencoded_ticket = try ticket.encode(&ticket_buf);
    try testing.expectEqualSlices(u8, input, reencoded_ticket);
}

test "fuzz: SessionTicket compact decode handles arbitrary input" {
    var ticket = sampleTicket(0x42);
    defer ticket.secureZero();
    var buf: [SessionTicket.max_encoded_len]u8 = undefined;
    const encoded = try ticket.encode(&buf);
    try fuzz_compat.fuzzBytes(fuzzSessionTicketDecode, {}, .{ .corpus = &.{encoded} });
}

// RFC 8446 §4.2.11 — resuming from a compact-encoded ticket through
// `resumption_view` produces the same ClientHello bytes as the fixed-capacity
// ticket path, including early_data and the obfuscated ticket age.
test "startWithPsk: resumption_view resumes from compact ticket bytes" {
    var ticket = sampleTicket(0x42);
    defer ticket.secureZero();
    var encoded_buf: [SessionTicket.max_encoded_len]u8 = undefined;
    const encoded = try ticket.encode(&encoded_buf);
    try testing.expect(encoded.len <= 200);
    const view = try SessionTicket.decodeView(encoded);

    const keypairs: KeyPairs = .initWithP256(
        try x25519.KeyPair.generateDeterministic(.init(@splat(0x31))),
        try p256.KeyPair.generateDeterministic(.init(@splat(0x32))),
    );
    var full: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = keypairs,
        .host_name = "example.com",
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
    });
    defer full.deinit();
    var compact: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = keypairs,
        .host_name = "example.com",
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
    });
    defer compact.deinit();
    var full_out: [4096]u8 = undefined;
    var compact_out: [4096]u8 = undefined;
    const full_record = try full.startWithPsk(&full_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 1234,
        .early_data = .offer,
    } });
    const compact_record = try compact.startWithPsk(&compact_out, .{
        .resumption_view = .{
            .ticket = view,
            .age_ms = 1234,
            .early_data = .offer,
        },
    });
    try testing.expectEqualSlices(u8, full_record, compact_record);
    const parsed = try client_hello.parse(compact_record[frame.header_len..], .{});
    try testing.expect(parsed.offered_early_data);

    var other: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = keypairs,
        .host_name = "other.example",
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
    });
    defer other.deinit();
    var other_out: [4096]u8 = undefined;
    try testing.expectError(error.TicketServerNameMismatch, other.startWithPsk(
        &other_out,
        .{ .resumption_view = .{ .ticket = view, .age_ms = 0 } },
    ));
}

test "HybridPolicy.validate rejects an initial share outside its group list" {
    const policy: HybridPolicy = .{
        .supported_groups = &.{.x25519_mlkem768},
        .initial_key_share = .secp256r1_mlkem768,
    };
    try testing.expectError(error.InvalidHybridPolicy, policy.validate());
}

// RFC 8449 §4 — client policy accepts the complete TLS 1.3 range and rejects
// values the record adapter cannot install safely.
test "Config.validate checks record_size_limit bounds" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    for ([_]u16{ 0, 63 }) |limit| {
        const config: Config = .{
            .keypairs = keypairs,
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .record_size_limit = limit,
        };
        try testing.expectError(error.RecordSizeLimitTooSmall, config.validate());
    }
    for ([_]u16{ 16386, 65535 }) |limit| {
        const config: Config = .{
            .keypairs = keypairs,
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .record_size_limit = limit,
        };
        try testing.expectError(error.RecordSizeLimitTooLarge, config.validate());
    }
    for ([_]u16{ 64, 8165, 16385 }) |limit| {
        const config: Config = .{
            .keypairs = keypairs,
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .record_size_limit = limit,
        };
        try config.validate();
    }
}

test "Config.validate reports unavailable groups and missing P-384 material" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    const config: Config = .{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{
            .supported_groups = &.{.secp384r1_mlkem1024},
            .initial_key_share = null,
        },
    };
    if (capabilities.supportsHybridGroup(.client, .secp384r1_mlkem1024)) {
        try testing.expectError(error.MissingP384KeyPair, config.validate());
    } else {
        try testing.expectError(error.HybridGroupUnavailable, config.validate());
    }
}

// RFC 8446 §4.2.11.2 — startWithPsk encodes a ClientHello offering a PSK
// with the binder computed over the truncated prefix and patched in. Verify
// the binder matches an independent HMAC over the same prefix.
test "startWithPsk: binder matches an independent HMAC over the prefix" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    // Use the RFC 8448 §4 PSK (nonce 00 00 from the §3 resumption master) so
    // the binder key chain is the vector-tested one.
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var ticket: SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var out: [2048]u8 = undefined;
    const record = try hs.startWithPsk(&out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    const ch = record[frame.header_len..];

    // Re-derive the binder independently over the prefix (everything before
    // the binders list). The prefix length = ch.len - 2 (binders list len) - 2
    // (binder entry len) - 32 (binder).
    const prefix_len = ch.len - 2 - 1 - 32;
    const early = hkdf.HkdfSha256.pskEarlySecret(&psk.data);
    const binder_key = hkdf.HkdfSha256.resumptionBinderKey(early);
    const fin_key = hkdf.HkdfSha256.finishedKey(.{ .data = binder_key.data });
    var th: hkdf.HkdfSha256.TranscriptHash = undefined;
    Sha256.hash(ch[0..prefix_len], &th.data, .{});
    const expected = hkdf.HkdfSha256.binder(fin_key, &th);

    // The binder is at the end of the CH (last 32 bytes).
    try testing.expectEqualSlices(u8, &expected, ch[ch.len - 32 ..][0..32]);

    // The offered identity appears in the pre_shared_key extension.
    try testing.expect(mem.find(u8, ch, &identity) != null);
}

// RFC 8446 §4.2.11.1, §4.2.9, §7.1 — an external PSK has age zero and offers
// only psk_dhe_ke. Both entry points share every ClientHello byte through the
// binder prefix. Their binders differ because external and resumption PSKs use
// different labels.
test "startWithExternalPsk: shares the resumption ClientHello path" {
    const identity = "nvme0n1";
    const psk: [32]u8 = @splat(0x42);
    const keypairs: KeyPairs = .initWithP256(try .generate(), try .generate());
    // Two clients must produce the same prefix, and a default hybrid policy
    // draws an ML-KEM keypair from the RNG per client. This test is about the
    // PSK encoding path, so it pins the classical flight.
    var resumption: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
    });
    defer resumption.deinit();
    var external: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
    });
    defer external.deinit();

    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    var resumption_out: [2048]u8 = undefined;
    var external_out: [2048]u8 = undefined;
    const expected = try resumption.startWithPsk(&resumption_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    const record = try external.startWithPsk(&external_out, .{ .external = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    const prefix_len = frame.header_len + parsed.binders_offset;
    try testing.expectEqualSlices(u8, expected[0..prefix_len], record[0..prefix_len]);
    try testing.expect(!mem.eql(
        u8,
        expected[expected.len - 32 ..],
        record[record.len - 32 ..],
    ));
    try testing.expectEqualSlices(
        u8,
        &.{@backingInt(client_hello.PskKeyExchangeMode.psk_dhe_ke)},
        parsed.psk_key_exchange_modes.?,
    );
    try testing.expect(!parsed.offered_early_data);
    try testing.expectEqual(@as(usize, 0), parsed.alpn_protocols.len);
    var early_out: [64]u8 = undefined;
    try testing.expectError(error.BufferTooShort, external.sendEarlyData("x", &early_out));

    const psk_ext = parsed.psk_ext.?;
    const age_offset = 2 + 2 + identity.len;
    try testing.expectEqual(@as(u32, 0), memx.readInt(u32, psk_ext[age_offset..][0..4]));
    var offers: client_hello.PskOfferIter = try .init(psk_ext);
    const offer = (try offers.next()).?;
    try testing.expectEqualStrings(identity, offer.identity);
    try testing.expectEqual(@as(usize, 32), offer.binder.len);
    try testing.expect((try offers.next()) == null);

    const H = hkdf.HkdfSha256;
    const early = H.pskEarlySecret(&psk);
    const binder_key = H.externalBinderKey(early);
    const fin_key = H.finishedKey(.{ .data = binder_key.data });
    var th: H.TranscriptHash = undefined;
    Sha256.hash(record[frame.header_len..][0..parsed.binders_offset], &th.data, .{});
    const expected_binder = H.binder(fin_key, &th);
    try testing.expectEqualSlices(u8, &expected_binder, offer.binder);
}

// RFC 8446 §4.2.11 — an external identity borrows caller storage and can
// exceed the 256-byte fixed capacity of a resumption SessionTicket.
test "startWithExternalPsk: accepts an identity longer than ticket storage" {
    const identity: [512]u8 = @splat(0x61);
    const psk: [32]u8 = @splat(0x42);
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    const record = try hs.startWithPsk(&out, .{ .external = .{
        .identity = &identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    var offers: client_hello.PskOfferIter = try .init(parsed.psk_ext.?);
    try testing.expectEqualSlices(u8, &identity, (try offers.next()).?.identity);
}

// RFC 8446 §4.2.11 and RFC 9257 §6 — an external identity is non-empty and an
// external PSK carries at least 128 bits. Reject caller mistakes before encoding.
test "startWithExternalPsk: rejects an empty identity and a short key" {
    const psk: [32]u8 = @splat(0x42);
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    try testing.expectError(error.EmptyIdentity, hs.startWithPsk(&out, .{ .external = .{
        .identity = "",
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } }));
    try testing.expectError(error.PskTooShort, hs.startWithPsk(&out, .{ .external = .{
        .identity = "identity",
        .psk = psk[0..15],
        .cipher_suite = .aes_128_gcm_sha256,
    } }));
    try testing.expectEqual(.start, hs.state());
    _ = try hs.startWithPsk(&out, .{ .external = .{
        .identity = "identity",
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
}

fn startExternalForTest(identity: []const u8, psk: []const u8, out: []u8) StartError![]const u8 {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    return hs.startWithPsk(out, .{ .external = .{
        .identity = identity,
        .psk = psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
}

// RFC 8446 §5.1 — one ClientHello record carries at most 2^14 bytes. The
// extension vector also retains its u16 bound at larger caller input sizes.
test "startWithExternalPsk: bounds the encoded ClientHello" {
    const psk: [32]u8 = @splat(0x42);
    var probe_out: [2048]u8 = undefined;
    const probe = try startExternalForTest("x", &psk, &probe_out);
    const overhead = probe.len - 1;
    const exact_identity_len = frame.max_plaintext_len + frame.header_len - overhead;

    var identity: [std.math.maxInt(u16)]u8 = @splat(0x61);
    var out: [std.math.maxInt(u16) + 1024]u8 = undefined;
    const exact = try startExternalForTest(identity[0..exact_identity_len], &psk, &out);
    try testing.expectEqual(frame.max_plaintext_len + frame.header_len, exact.len);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    try testing.expectError(error.ClientHelloTooLarge, client.startWithPsk(&out, .{
        .external = .{
            .identity = identity[0 .. exact_identity_len + 1],
            .psk = &psk,
            .cipher_suite = .aes_128_gcm_sha256,
        },
    }));
    try testing.expectEqual(.start, client.state());
    const retry = try client.startWithPsk(&out, .{ .external = .{
        .identity = identity[0..exact_identity_len],
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    try testing.expectEqual(frame.max_plaintext_len + frame.header_len, retry.len);
    try testing.expectError(
        error.ExtensionTooLong,
        startExternalForTest(&identity, &psk, &out),
    );
}

// RFC 8446 §5.1, §4.2.11 — the low-level PSK encoder reports extension
// overflow instead of treating it as an invariant violation.
test "encodeWithPsk rejects an oversized extension vector" {
    const identity: [std.math.maxInt(u16)]u8 = @splat(0x61);
    var out: [std.math.maxInt(u16) + 1024]u8 = undefined;
    try testing.expectError(
        error.ExtensionTooLong,
        client_hello.encodeWithPsk(&out, .{
            .random = .zero,
            .public_key = (try x25519.KeyPair.generate()).public_key,
            .public_key_p256 = (try p256.KeyPair.generate()).public_key,
        }, .{
            .mode = .psk_dhe_ke,
            .identity = &identity,
            .obfuscated_ticket_age = 0,
            .binder_len = 32,
        }),
    );
}

// RFC 8446 §5.1, §4.2.11 — a large retained identity and an HRR cookie cannot
// overflow the ClientHello2 extension vector.
test "ClientHello2 encoder rejects oversized PSK extensions" {
    const identity: [std.math.maxInt(u16)]u8 = @splat(0x61);
    const offer: client_hello.RetryPsk = .{
        .identity = &identity,
        .obfuscated_ticket_age = 0,
        .binder_len = 32,
        .mode = .psk_dhe_ke,
    };
    const selected_group: NamedGroup = if (capabilities.supportsGroup(.client, .x25519))
        .x25519
    else
        .secp256r1;
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.ExtensionTooLong,
        client_hello.encodeRetry(&out, .{
            .random = .zero,
            .x25519_public_key = (try x25519.KeyPair.generate()).public_key,
            .p256_public_key = (try p256.KeyPair.generate()).public_key,
            .selected_group = selected_group,
            .cookie = "cookie",
            .psk = offer,
        }),
    );
}

// RFC 8446 §4.2.9, RFC 10024 §4.1 — psk_dhe_ke retains the configured
// hybrid supported-group and initial key-share policy.
test "startWithPsk: advertises configured RFC 10024 key share" {
    if (!capabilities.supportsHybridGroup(.client, .secp256r1_mlkem768))
        return error.SkipZigTest;

    const psk: [32]u8 = @splat(0x42);
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity("ticket");
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{
            .supported_groups = &.{.secp256r1_mlkem768},
            .initial_key_share = .secp256r1_mlkem768,
        },
    });
    defer hs.deinit();

    var out: [4096]u8 = undefined;
    const record = try hs.startWithPsk(&out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    const parsed = try client_hello.parse(record[frame.header_len..], .{});

    try testing.expect(parsed.groups.contains(.secp256r1_mlkem768));
    try testing.expectEqual(
        NamedGroup.secp256r1_mlkem768,
        parsed.hybrid_key_shares.get(0).group,
    );
    try testing.expect(parsed.psk_ext != null);
}

// RFC 8446 §4.2.10 — a client MUST NOT offer early_data unless the selected
// ticket permits sending early data.
test "startWithPsk: ticket without early-data permission omits early_data" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try x25519.KeyPair.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    const record = try hs.startWithPsk(&out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    const parsed = try client_hello.parse(record[frame.header_len..], .{});

    try testing.expect(!parsed.offered_early_data);
    var early_out: [64]u8 = undefined;
    try testing.expectError(error.BufferTooShort, hs.sendEarlyData("x", &early_out));
}

/// Whether the ClientHello record carries a server_name extension.
fn hasServerNameExtension(record: []const u8) bool {
    const readU16 = struct {
        fn read(bytes: []const u8) u16 {
            return mem.readInt(u16, bytes[0..2], .big);
        }
    }.read;
    // Record header, handshake header, legacy_version, random.
    var i: usize = frame.header_len + 4 + 2 + 32;
    i += 1 + record[i]; // legacy_session_id
    i += 2 + readU16(record[i..]); // cipher_suites
    i += 1 + record[i]; // legacy_compression_methods
    const end = i + 2 + readU16(record[i..]); // extensions
    i += 2;
    const sni_type: u16 = @backingInt(extension_type.ExtensionType.server_name);
    while (i < end) {
        const value_len = readU16(record[i + 2 ..]);
        if (readU16(record[i..]) == sni_type) return true;
        i += 4 + value_len;
    }
    return false;
}

// RFC 8446 §4.1.2, §4.4.2.2 — Config.host_name is the single source for SNI
// (server_name extension) and certificate SAN validation.
test "start: uses Config host_name for SNI and policy" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "example.com",
        .now_sec = 0,
        .random = .{ .data = @splat(0xaa) },
    });
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    const record = try hs.start(&out);
    try testing.expectEqualStrings("example.com", hs.core.policy.host_name.?);
    try testing.expect(hasServerNameExtension(record));
}

// RFC 6066 §3 — a literal IPv4 or IPv6 address is not a HostName. An
// address-literal host still verifies, against iPAddress SANs (RFC 9525
// §6.2.1), and puts nothing in the server_name extension.
test "start: an address-literal host sends no SNI" {
    const literals = [_][]const u8{
        "127.0.0.1",
        "::1",
        "2001:db8::1",
        "::ffff:127.0.0.1",
    };
    for (literals) |literal| {
        var hs: ClientHandshake = .init(.{
            .leaf_key_storage = &test_leaf_key_storage,
            .keypairs = try .init(try .generate()),
            .host_name = literal,
            .now_sec = 0,
            .random = .{ .data = @splat(0xaa) },
        });
        defer hs.deinit();
        var out: [2048]u8 = undefined;
        const record = try hs.start(&out);
        try testing.expect(!hasServerNameExtension(record));
        // Dropping SNI must not drop the check.
        try testing.expectEqualStrings(literal, hs.core.policy.host_name.?);
    }
}

// #81 — buffers lent to the engine belong to the caller, including the decision
// to clear them. `deinit` wipes the secrets it holds inline (see the KeyPairs
// and Suite secureZero tests; it cannot be asserted through `deinit` itself,
// which ends in `self.* = undefined`) and must not reach into lent memory.
// A future change that "helpfully" zeroes caller storage breaks this.
test "deinit leaves caller-owned buffers to the caller" {
    var reassembly: [ClientHandshake.recommended_handshake_storage]u8 = @splat(0xc7);
    var retained: [ClientHandshake.recommended_handshake_storage]u8 = @splat(0xd8);

    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    hs.bindStorage(.{ .reassembly = &reassembly });
    hs.bindStorage(.{ .peer_certificate = &retained });
    hs.deinit();

    try testing.expect(mem.allEqual(u8, &reassembly, 0xc7));
    try testing.expect(mem.allEqual(u8, &retained, 0xd8));
}

// RFC 8446 §6.1 — close_notify is the only alert that cleanly closes.
// RFC 8446 §6 — alerts before handshake protection are plaintext records.
test "sendAlert: plaintext fatal alert before ServerHello" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var out: [16]u8 = undefined;
    const rec = try hs.sendAlert(.decode_error, &out);
    try testing.expectEqualSlices(u8, &.{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x32 }, rec);
    try testing.expectError(error.PendingWrite, hs.sendAlert(.decode_error, &out));
}

// rx isn't installed until ServerHello; an encrypted record arriving in wait_sh
// must be rejected rather than decrypted with an undefined key.
test "handleRecord: application_data before ServerHello is rejected" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    _ = try hs.start(&out);
    hs.completeWrite();
    var rec = [_]u8{ 0x17, 0x03, 0x03, 0x00, 0x05 } ++ @as([5]u8, @splat(0));
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&rec, &out));
}

// Handshake-message iterator over a coalesced payload.
test "HandshakeReader: splits coalesced messages" {
    // Two messages: EncryptedExtensions (0x08, empty) then Finished (0x14, 4-byte body).
    const payload = [_]u8{
        0x08, 0x00, 0x00, 0x02, 0x00, 0x00,
        0x14, 0x00, 0x00, 0x04, 0xde, 0xad,
        0xbe, 0xef,
    };
    var hr: HandshakeReader = .init(&payload);

    const ee = (try hr.next()).?;
    try testing.expectEqual(.encrypted_extensions, ee.type);
    try testing.expectEqualSlices(u8, payload[0..6], ee.raw);

    const fin = (try hr.next()).?;
    try testing.expectEqual(.finished, fin.type);
    try testing.expectEqualSlices(u8, payload[6..14], fin.raw);

    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());
}

test "HandshakeReader: truncated body is UnexpectedEof" {
    const payload = [_]u8{ 0x14, 0x00, 0x00, 0x04, 0xde, 0xad }; // claims 4, has 2
    var hr: HandshakeReader = .init(&payload);
    try testing.expectError(error.UnexpectedEof, hr.next());
}

// Fuzz targets (run with `just fuzz 100K`): the inbound parsers must
// reject arbitrary bytes with an error, never crash.

fn fuzzHandshakeReader(_: void, input: []const u8) anyerror!void {
    var hr: HandshakeReader = .init(input);
    while (hr.next() catch return) |_| {}
}

test "fuzz: HandshakeReader handles arbitrary input" {
    try fuzz_compat.fuzzBytes(fuzzHandshakeReader, {}, .{});
}

// RFC 9881 §2 and draft-ietf-tls-mldsa-06 §3.1 — the client path over a chain
// whose root signs with ML-DSA-65 while the leaf key stays ECDSA. The chain
// signatures verify through the provider seam; CertificateVerify still runs the
// ordinary P-256 path.
test "handleRecord: ML-DSA-65 root authenticates an ECDSA server leaf" {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "localhost",
        .now_sec = 1_800_000_000,
        .insecure_no_chain_anchor = true,
        .random = .zero,
    });
    defer client.deinit();
    var signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.mldsa65_leaf_ec_scalar[0..32],
    );
    defer signer.deinit();
    var server: tls.ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{ &fixtures.mldsa65_leaf_ec_der, &fixtures.mldsa65_root_der }),
            signer.signer(),
        ) },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [16384]u8 = undefined;
    const hello = try client.start(&client_out);
    client.completeWrite();
    const sh = try server.acceptClientHello(hello, &server_out);
    try client.processServerHello(sh[frame.header_len..]);
    const flight = (try server.sendServerFlight(&server_out)).?;
    var in: [16384]u8 = undefined;
    @memcpy(in[0..flight.len], flight);
    const event = try client.handleRecord(in[0..flight.len], &client_out);
    try testing.expect(event == .write);
    try testing.expect(client.isConnected());
}

// RFC 9881 §2, draft-ietf-tls-mldsa-06 §3.2 — a server whose leaf key is
// ML-DSA-65 signs CertificateVerify through the provider seam, and the client
// verifies the chain and that signature. The 1,952-byte leaf key and the
// 3,309-byte signature exercise the grown retention and signing buffers.
test "handleRecord: ML-DSA-65 server credential completes the handshake" {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "localhost",
        .now_sec = 1_800_000_000,
        .insecure_no_chain_anchor = true,
        .random = .zero,
    });
    defer client.deinit();
    var signer: signature.PrivateKey = try .fromPem(
        .mldsa65,
        fixtures.mldsa65_leaf_key_pem,
    );
    defer signer.deinit();
    try signer.pairsWith(&fixtures.mldsa65_leaf_mldsa_der);
    var server: tls.ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{ &fixtures.mldsa65_leaf_mldsa_der, &fixtures.mldsa65_root_der }),
            signer.signer(),
        ) },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [32768]u8 = undefined;
    const hello = try client.start(&client_out);
    client.completeWrite();
    const sh = try server.acceptClientHello(hello, &server_out);
    try client.processServerHello(sh[frame.header_len..]);
    const flight = (try server.sendServerFlight(&server_out)).?;
    var in: [32768]u8 = undefined;
    @memcpy(in[0..flight.len], flight);
    const event = try client.handleRecord(in[0..flight.len], &client_out);
    const finished = switch (event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    // The server consumes the client Finished, so both endpoints complete and
    // the server's verification of the client's Finished covers the ML-DSA
    // server flight it just sent.
    var finished_copy: [4096]u8 = undefined;
    @memcpy(finished_copy[0..finished.len], finished);
    try server.processClientFinished(finished_copy[0..finished.len]);
    try testing.expect(server.isConnected());
}

// RFC 8446 §4.2.3, §4.4.3 — a server holding a P-521/SHA-512 credential signs
// CertificateVerify through the backend seam, and the client verifies the
// P-521 chain and signature, where the compiled fastp engine backs P-521
// (#237).
test "handleRecord: P-521/SHA-512 server credential completes the handshake" {
    if (comptime !capabilities.supportsCertificateVerifyScheme(.ecdsa_secp521r1_sha512))
        return error.SkipZigTest;
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "p521.test",
        .now_sec = 1_800_000_000,
        .insecure_no_chain_anchor = true,
        .random = .zero,
    });
    defer client.deinit();
    var signer: signature.PrivateKey = try .fromPemAuto(fixtures.ec_p521_key_pem);
    defer signer.deinit();
    try signer.pairsWith(&fixtures.p521_chain_leaf_der);
    var server: tls.ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{
                &fixtures.p521_chain_leaf_der,
                &fixtures.p521_chain_intermediate_der,
                &fixtures.p521_chain_root_der,
            }),
            signer.signer(),
        ) },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [8192]u8 = undefined;
    const hello = try client.start(&client_out);
    client.completeWrite();
    const sh = try server.acceptClientHello(hello, &server_out);
    try client.processServerHello(sh[frame.header_len..]);
    const flight = (try server.sendServerFlight(&server_out)).?;
    var in: [8192]u8 = undefined;
    @memcpy(in[0..flight.len], flight);
    const event = try client.handleRecord(in[0..flight.len], &client_out);
    const finished = switch (event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    var finished_copy: [4096]u8 = undefined;
    @memcpy(finished_copy[0..finished.len], finished);
    try server.processClientFinished(finished_copy[0..finished.len]);
    try testing.expect(server.isConnected());
}

// RFC 8446 §4.4.4, §5.2 — a record that verifies the server Finished but cannot
// emit the client Finished leaves every protocol and record-key input unchanged.
test "handleRecord: client Finished failure rolls back the whole server flight" {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    var signer: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer signer.deinit();
    var server: tls.ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            signer.signer(),
        ) },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    const hello = try client.start(&client_out);
    client.completeWrite();
    const sh = try server.acceptClientHello(hello, &server_out);
    try client.processServerHello(sh[frame.header_len..]);
    const flight = (try server.sendServerFlight(&server_out)).?;
    var first: [4096]u8 = undefined;
    var retry: [4096]u8 = undefined;
    @memcpy(first[0..flight.len], flight);
    @memcpy(retry[0..flight.len], flight);

    try testing.expectError(
        error.BufferTooShort,
        client.handleRecord(first[0..flight.len], &.{}),
    );
    try testing.expectEqual(.wait_ee, client.state());
    const event = try client.handleRecord(retry[0..flight.len], &client_out);
    try testing.expect(event == .write);
    try testing.expect(client.isConnected());
}

/// RFC 8446 §4.4.2-§4.4.4 — the encrypted server flight a peer sends after
/// `hello_msg`, authenticated over `server_hello_msg` and nothing else. Driving
/// the engine's own server core keeps the CertificateVerify and Finished real
/// signatures over the exact bytes a caller hands the client, which is what
/// makes a doctored ServerHello testable end to end.
fn peerFlight(
    hello_msg: []const u8,
    server_hello_msg: []const u8,
    suite: CipherSuite,
    peer_keypairs: KeyPairs,
    signer: signature.Signer,
    out: []u8,
) ![]u8 {
    // This helper derives SHA-256 keys only; a SHA-384 suite would silently
    // encrypt under the wrong schedule.
    assert(suite == .aes_128_gcm_sha256);
    var slots: [16]tls.level.Output = undefined;
    var peer: tls.handshake_core.Server = .init(&slots);
    defer peer.deinit();
    peer.useKeypairs(peer_keypairs);
    var peer_shares: [tls.handshake_core.peer_share_storage_len]u8 = undefined;
    peer.usePeerShareStorage(&peer_shares);

    try peer.provide(.plaintext, hello_msg, suite, server_hello_msg);
    // The caller hands the ServerHello to the client itself, so its forwarded
    // copy of that message is drained here rather than sent.
    while (peer.next()) |_| {}
    const secrets = peer.handshakeSecrets().?;
    var secret: hkdf.HkdfSha256.TrafficSecret =
        .init(secrets.server[0..hkdf.HkdfSha256.prk_len].*);
    defer secret.secureZero();
    var tx = try hkdf.HkdfSha256.makeRecordLayer(suite, secret);
    defer tx.deinit();

    const credentials: tls.handshake_core.Credentials = try .init(
        .init(&.{&fixtures.server_ecdsa_cert_der}),
        signer,
    );
    // The engine's own flight path serializes into the record buffer and
    // encrypts in place; mirroring it keeps this peer to one caller buffer.
    try peer.sendFlight(credentials, null, out[frame.header_len..]);
    var flight_len: usize = 0;
    while (peer.next()) |output| switch (output) {
        .message => |msg| flight_len += msg.bytes.len,
        else => {},
    };
    return tx.encryptPrepared(.handshake, flight_len, out);
}

const SplitPeerFlight = struct {
    first: []const u8,
    second: []const u8,
};

/// Same authenticated server flight as `peerFlight`, split across two records:
/// record 1 carries EncryptedExtensions + Certificate, record 2 carries
/// CertificateVerify + Finished. Returns slices into the caller's buffers.
fn peerFlightSplit(
    hello_msg: []const u8,
    server_hello_msg: []const u8,
    suite: CipherSuite,
    peer_keypairs: KeyPairs,
    signer: signature.Signer,
    out_first: []u8,
    out_second: []u8,
) !SplitPeerFlight {
    assert(suite == .aes_128_gcm_sha256);
    var slots: [16]tls.level.Output = undefined;
    var peer: tls.handshake_core.Server = .init(&slots);
    defer peer.deinit();
    peer.useKeypairs(peer_keypairs);
    var peer_shares: [tls.handshake_core.peer_share_storage_len]u8 = undefined;
    peer.usePeerShareStorage(&peer_shares);
    try peer.provide(.plaintext, hello_msg, suite, server_hello_msg);
    while (peer.next()) |_| {}
    const secrets = peer.handshakeSecrets().?;
    var secret: hkdf.HkdfSha256.TrafficSecret =
        .init(secrets.server[0..hkdf.HkdfSha256.prk_len].*);
    defer secret.secureZero();
    var tx = try hkdf.HkdfSha256.makeRecordLayer(suite, secret);
    defer tx.deinit();

    const credentials: tls.handshake_core.Credentials = try .init(
        .init(&.{&fixtures.server_ecdsa_cert_der}),
        signer,
    );
    var plain: [4096]u8 = undefined;
    try peer.sendFlight(credentials, null, &plain);
    var messages: [4][]const u8 = undefined;
    var count: usize = 0;
    while (peer.next()) |output| switch (output) {
        .message => |msg| {
            assert(count < messages.len);
            messages[count] = msg.bytes;
            count += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 4), count);

    var content: [4096]u8 = undefined;
    var first_len: usize = 0;
    for (messages[0..2]) |msg| {
        @memcpy(content[first_len..][0..msg.len], msg);
        first_len += msg.len;
    }
    const first = try tx.encrypt(.handshake, content[0..first_len], out_first);
    var second_len: usize = 0;
    for (messages[2..4]) |msg| {
        @memcpy(content[second_len..][0..msg.len], msg);
        second_len += msg.len;
    }
    const second = try tx.encrypt(.handshake, content[0..second_len], out_second);
    return .{ .first = first, .second = second };
}

/// Start `client`, answer with a hand-built ServerHello, and return the
/// authenticated server flight split at the CertificateVerify boundary.
fn startClientToCertificateFlight(
    client: *ClientHandshake,
    out_first: []u8,
    out_second: []u8,
) !SplitPeerFlight {
    const suite: CipherSuite = .aes_128_gcm_sha256;
    var client_out: [4096]u8 = undefined;
    const hello = try client.start(&client_out);
    client.completeWrite();
    const hello_msg = hello[frame.header_len..];
    const parsed_hello = try client_hello.parse(hello_msg, .{});
    var signer: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer signer.deinit();
    var peer_keypairs: KeyPairs = try .init(try .generate());
    defer peer_keypairs.secureZero();
    var sh_buf: [256]u8 = undefined;
    const key_share: server_hello.KeyShare = if (comptime capabilities.supportsGroup(
        .client,
        .x25519,
    ))
        .{ .x25519 = &peer_keypairs.x25519.public_key.data }
    else
        .{ .secp256r1 = &peer_keypairs.p256.public_key.data };
    const server_hello_msg = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x33),
        parsed_hello.legacy_session_id,
        suite,
        &key_share,
    );
    const split = try peerFlightSplit(
        hello_msg,
        server_hello_msg,
        suite,
        peer_keypairs,
        signer.signer(),
        out_first,
        out_second,
    );
    try client.processServerHello(server_hello_msg);
    return split;
}

fn expectMissingClientLeafStorage(storage: ?[]u8) !void {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    var out: [4096]u8 = undefined;
    var first_buf: [8192]u8 = undefined;
    var second_buf: [8192]u8 = undefined;
    const split = try startClientToCertificateFlight(&client, &first_buf, &second_buf);
    for (0..2) |_| {
        var attempt: [8192]u8 = undefined;
        @memcpy(attempt[0..split.first.len], split.first);
        try testing.expectError(
            error.CertificateKeyTooLarge,
            client.handleRecord(attempt[0..split.first.len], &out),
        );
        try testing.expectEqual(ClientHandshake.State.wait_ee, client.state());
        try testing.expectEqual(
            tls.handshake_core.Client.State.wait_encrypted_extensions,
            client.core.state(),
        );
    }
}

// RFC 8446 §4.1.3, §4.4.2 — the client retains the server leaf public key in
// caller-owned storage between Certificate and CertificateVerify; missing or
// undersized storage rejects the Certificate transaction cleanly.
test "handleRecord: missing leaf key storage rejects Certificate cleanly" {
    try expectMissingClientLeafStorage(null);
    var tiny = [_]u8{0xaa};
    try expectMissingClientLeafStorage(tiny[0..]);
}

// RFC 8446 §4.4.2-§4.4.4, §5.2 — Certificate commits into
// wait_certificate_verify; a later record coalescing CertificateVerify and
// Finished that fails with BufferTooShort rolls back without clearing the
// caller's lent leaf key storage, so retrying the record still verifies.
test "handleRecord: rolled-back CertificateVerify keeps caller leaf storage" {
    var storage: [ClientHandshake.leaf_key_storage_len]u8 = @splat(0xa5);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    var out: [4096]u8 = undefined;
    var first_buf: [8192]u8 = undefined;
    var second_buf: [8192]u8 = undefined;
    const split = try startClientToCertificateFlight(&client, &first_buf, &second_buf);

    var first: [8192]u8 = undefined;
    @memcpy(first[0..split.first.len], split.first);
    const first_event = try client.handleRecord(first[0..split.first.len], &out);
    try testing.expect(first_event == .none);
    try testing.expectEqual(ClientHandshake.State.wait_cv, client.state());
    const leaf_len = client.core.phase.wait_certificate_verify.leaf_len;
    try testing.expect(leaf_len != 0);
    const before = storage;
    try testing.expect(!mem.allEqual(u8, before[0..leaf_len], 0));

    var attempt: [8192]u8 = undefined;
    @memcpy(attempt[0..split.second.len], split.second);
    try testing.expectError(
        error.BufferTooShort,
        client.handleRecord(attempt[0..split.second.len], &.{}),
    );
    try testing.expectEqual(ClientHandshake.State.wait_cv, client.state());
    try testing.expectEqual(
        tls.handshake_core.Client.State.wait_certificate_verify,
        client.core.state(),
    );
    try testing.expectEqualSlices(u8, &before, &storage);

    var retry: [8192]u8 = undefined;
    @memcpy(retry[0..split.second.len], split.second);
    const event = try client.handleRecord(retry[0..split.second.len], &out);
    try testing.expect(event == .write);
    try testing.expect(client.isConnected());
}

// #81 — the leaf public key lives in caller-lent storage; deinit must leave
// every byte exactly as the caller left it.
test "deinit leaves the caller's leaf key storage to the caller" {
    var storage: [ClientHandshake.leaf_key_storage_len]u8 = @splat(0xa5);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    var out: [4096]u8 = undefined;
    var first_buf: [8192]u8 = undefined;
    var second_buf: [8192]u8 = undefined;
    const split = try startClientToCertificateFlight(&client, &first_buf, &second_buf);
    var first: [8192]u8 = undefined;
    @memcpy(first[0..split.first.len], split.first);
    const event = try client.handleRecord(first[0..split.first.len], &out);
    try testing.expect(event == .none);
    try testing.expectEqual(ClientHandshake.State.wait_cv, client.state());
    const expected = storage;
    client.deinit();
    try testing.expectEqualSlices(u8, &expected, &storage);
}

// RFC 8446 §4.2.1 — "If this extension is present, clients MUST ignore the
// ServerHello.legacy_version value and MUST use only the supported_versions
// extension to determine the selected version." The doctored field sits inside
// the authenticated transcript, so the peer's CertificateVerify and Finished
// verify only if the client hashed the same bytes it read. Completing the
// handshake is therefore evidence about version selection, not about a parser
// that swallowed a bad field.
test "handleRecord: ServerHello legacy_version 0x0301 still completes the handshake" {
    const suite: CipherSuite = .aes_128_gcm_sha256;
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    var signer: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer signer.deinit();
    var peer_keypairs: KeyPairs = try .init(try .generate());
    defer peer_keypairs.secureZero();

    var client_out: [4096]u8 = undefined;
    const hello = try client.start(&client_out);
    client.completeWrite();
    const hello_msg = hello[frame.header_len..];

    var hello_buf: [256]u8 = undefined;
    const parsed_hello = try client_hello.parse(hello_msg, .{});
    const key_share: server_hello.KeyShare = if (comptime capabilities.supportsGroup(
        .client,
        .x25519,
    ))
        .{ .x25519 = &peer_keypairs.x25519.public_key.data }
    else
        .{ .secp256r1 = &peer_keypairs.p256.public_key.data };
    const server_hello_msg = try server_hello.encodeWithKeyShare(
        &hello_buf,
        @splat(0x7d),
        parsed_hello.legacy_session_id,
        suite,
        &key_share,
    );
    // legacy_version is the field right after the 4-byte handshake header;
    // supported_versions keeps selecting 0x0304.
    try testing.expectEqual(@as(u8, 0x03), server_hello_msg[5]);
    hello_buf[5] = 0x01;
    const doctored_hello = hello_buf[0..server_hello_msg.len];

    var flight_buf: [4096]u8 = undefined;
    const flight = try peerFlight(
        hello_msg,
        doctored_hello,
        suite,
        peer_keypairs,
        signer.signer(),
        &flight_buf,
    );
    try client.processServerHello(doctored_hello);
    const event = try client.handleRecord(flight, &client_out);
    try testing.expect(event == .write);
    try testing.expect(client.isConnected());
    try testing.expectEqual(suite, client.cipherSuite());
}

// RFC 8446 §4.6.1 — "In TLS 1.3, a client receiving a CertificateRequest or
// NewSessionTicket MUST also ignore all unrecognized extensions." The ticket
// arrives midstream, after data has flowed both ways, and the connection keeps
// carrying application data afterwards.
test "handleRecord: unknown NewSessionTicket extension is ignored midstream" {
    var retained: tls.traffic_secrets.TrafficSecrets = .init();
    defer retained.secureZero();
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
        .traffic_secrets = &retained,
    });
    defer client.deinit();
    var signer: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer signer.deinit();
    var server: tls.ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            signer.signer(),
        ) },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    const hello = try client.start(&client_out);
    client.completeWrite();
    const sh = try server.acceptClientHello(hello, &server_out);
    try client.processServerHello(sh[frame.header_len..]);
    const flight = (try server.sendServerFlight(&server_out)).?;
    server.completeWrite();
    const finished = switch (try client.handleRecord(server_out[0..flight.len], &client_out)) {
        .write => |bytes| bytes,
        else => return error.UnexpectedClientEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..finished.len]);
    try testing.expectEqual(CipherSuite.aes_128_gcm_sha256, client.cipherSuite());

    // Data flows both ways through the engine first, so the injected ticket is
    // the peer's last record and the client's receive counter is exactly one
    // past the engine's transmit counter.
    const ping = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..ping.len]),
    );
    const pong = try server.sendApplicationData("pong", &server_out);
    const received = try client.handleRecord(server_out[0..pong.len], &client_out);
    try testing.expectEqualStrings("pong", received.application_data);

    // A well-formed NewSessionTicket carrying one unrecognized extension
    // (0x7f2a, one byte of payload).
    const ticket_msg = [_]u8{
        0x04, 0x00, 0x00, 0x14, // new_session_ticket, body length 20
        0x00, 0x00, 0x0e, 0x10, // ticket_lifetime
        0x12, 0x34, 0x56, 0x78, // ticket_age_add
        0x01, 0xaa, // ticket_nonce
        0x00, 0x01, 0xbb, // ticket
        0x00, 0x05, // extensions length
        0x7f, 0x2a, 0x00, 0x01, 0x00, // unknown type, length 1, payload
    };
    const app_secret = retained.server_application.?;
    var secret: hkdf.HkdfSha256.TrafficSecret =
        .init(app_secret.data[0..hkdf.HkdfSha256.prk_len].*);
    defer secret.secureZero();
    var peer_tx = try hkdf.HkdfSha256.makeRecordLayer(.aes_128_gcm_sha256, secret);
    defer peer_tx.deinit();
    // A RecordLayer counts from zero while the client expects the peer's second
    // application-key record, so spend sequence number zero on a record that
    // never reaches the wire.
    var discarded: [64]u8 = undefined;
    _ = try peer_tx.encrypt(.application_data, "", &discarded);
    var ticket_record: [256]u8 = undefined;
    const encrypted = try peer_tx.encrypt(.handshake, &ticket_msg, &ticket_record);
    const event = try client.handleRecord(ticket_record[0..encrypted.len], &client_out);
    try testing.expect(event == .new_session_ticket);
    try testing.expectEqual(@as(?u32, null), event.new_session_ticket.max_early_data_size);
    try testing.expectEqualSlices(u8, &.{0xbb}, event.new_session_ticket.ticket);

    // The ticket changed nothing about the connection.
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    const after = try client.sendApplicationData("after ticket", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "after ticket",
        try server.receiveApplicationData(client_out[0..after.len]),
    );
}

// RFC 8446 §4.2.11.1 — obfuscated_ticket_age is (age_ms + ticket_age_add) mod 2^32.
test "startWithPsk: encodes wrapping obfuscated_ticket_age" {
    const psk: [32]u8 = @splat(0x42);
    const age_add: u32 = 0xffff_ff00;
    const age_ms: u32 = 0x0000_0234;
    var ticket: SessionTicket = .init(age_add, 3600, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity("aged-ticket");
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try x25519.KeyPair.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    const record = try hs.startWithPsk(&out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = age_ms,
    } });
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    var offers: client_hello.PskOfferIter = try .init(parsed.psk_ext.?);
    const offer = (try offers.next()).?;
    try testing.expectEqual(age_add +% age_ms, offer.obfuscated_ticket_age);
}

// RFC 8446 §4.6.1 — a ticket bound to one server identity must be rejected if
// offered to a different host_name.
test "startWithPsk: rejects ticket whose server_name disagrees with host_name" {
    const psk: [32]u8 = @splat(0x42);
    var ticket: SessionTicket = .init(1, 3600, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity("host-bound");
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.server_name.appendSliceAssumeCapacity("a.example.test");

    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try x25519.KeyPair.generate()),
        .host_name = "b.example.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    try testing.expectError(error.TicketServerNameMismatch, hs.startWithPsk(&out, .{
        .resumption = .{ .ticket = &ticket, .age_ms = 10 },
    }));
}

// ---------------------------------------------------------------------------
// EstablishedClientSession extraction with configured ALPN/SNI and SHA-384 (#271)
// ---------------------------------------------------------------------------

const DeterministicPair = struct {
    client: ClientHandshake,
    server: tls.ServerHandshake,
};

/// Complete a fully deterministic client/server handshake: fixed keypairs,
/// fixed randoms, and deterministic ECDSA CertificateVerify bytes. Two calls
/// with the same arguments produce identical transcripts and traffic keys.
fn completeDeterministicPair(
    signer: *signature.PrivateKey,
    host_name: ?[]const u8,
    alpn: []const []const u8,
    suite: CipherSuite,
) !DeterministicPair {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = .initWithP256(
            try x25519.KeyPair.generateDeterministic(.init(@splat(0x31))),
            try p256.KeyPair.generateDeterministic(p256.SecretKey.init(@splat(0x32))),
        ),
        .host_name = host_name,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
        .alpn_protocols = alpn,
        .cipher_suites = &.{suite},
        // No hybrid share: a fresh ML-KEM keypair is random and would make two
        // otherwise identical handshakes differ in their transcript.
        .hybrid = .empty,
    });
    errdefer client.deinit();
    var server: tls.ServerHandshake = .init(.{
        .supported_suites = &.{suite},
        .alpn_protocols = alpn,
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            signer.signer(),
        ) },
    }, .{
        .keypairs = .initWithP256(
            try x25519.KeyPair.generateDeterministic(.init(@splat(0x72))),
            try p256.KeyPair.generateDeterministic(p256.SecretKey.init(@splat(0x73))),
        ),
        .random = .init(@splat(0x72)),
    });
    errdefer server.deinit();
    var client_out: [4096]u8 = undefined;
    var server_out: [16384]u8 = undefined;
    const hello = try client.start(&client_out);
    client.completeWrite();
    const sh = try server.acceptClientHello(hello, &server_out);
    try client.processServerHello(sh[frame.header_len..]);
    const flight = (try server.sendServerFlight(&server_out)).?;
    server.completeWrite();
    const finished = switch (try client.handleRecord(server_out[0..flight.len], &client_out)) {
        .write => |bytes| bytes,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    return .{ .client = client, .server = server };
}

// RFC 8446 §4.6.1, §4.6.3, §7.2, §7.5 — a SHA-384 extracted client session
// ratchets both directions, issues the KeyUpdate response under the old TX
// key, and derives a 48-byte ticket PSK from the retained resumption master.
test "extractEstablished: SHA-384 session ratchets and derives a 48-byte ticket PSK" {
    var signer: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer signer.deinit();
    signer.nonce_mode = .deterministic;

    var pair = try completeDeterministicPair(
        &signer,
        "ztls.server.test",
        &.{"h2"},
        .aes_256_gcm_sha384,
    );
    try testing.expectEqualStrings("h2", pair.client.selectedAlpnProtocol().?);
    const group = pair.client.negotiatedGroup().?;
    var expected_export: [32]u8 = undefined;
    var server_export: [32]u8 = undefined;
    try pair.client.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &expected_export);
    try pair.server.exportKeyingMaterial("EXPORTER-Channel-Binding", "", &server_export);
    try testing.expectEqualSlices(u8, &expected_export, &server_export);
    var session = pair.client.extractEstablished();
    defer session.deinit();
    pair.client.deinit();
    defer pair.server.deinit();

    try testing.expectEqual(CipherSuite.aes_256_gcm_sha384, session.cipherSuite());
    try testing.expectEqual(group, session.negotiatedGroup());
    try testing.expect(!session.isResumed());
    var session_export: [32]u8 = undefined;
    try session.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &session_export);
    try testing.expectEqualSlices(u8, &expected_export, &session_export);

    // The server issues a SHA-384 ticket; the extracted session derives a
    // 48-byte PSK from its retained resumption master secret.
    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    var server_out: [512]u8 = undefined;
    const ticket_record = try pair.server.sendNewSessionTicket(
        &prepared,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x0a0b0c0d,
            .ticket = "sha384-ticket",
        },
        &server_out,
    );
    pair.server.completeWrite();
    var rx_buf: [512]u8 = undefined;
    @memcpy(rx_buf[0..ticket_record.len], ticket_record);
    const ticket_ev = try session.receive(rx_buf[0..ticket_record.len]);
    try testing.expectEqualSlices(u8, "sha384-ticket", ticket_ev.new_session_ticket.ticket);
    var ticket = try session.deriveSessionTicket(
        ticket_ev.new_session_ticket,
        "ztls.server.test",
        "h2",
    );
    defer ticket.secureZero();
    try testing.expectEqual(@as(usize, 48), ticket.psk.len);
    try testing.expectEqual(CipherSuite.aes_256_gcm_sha384, ticket.cipher_suite);
    try testing.expectEqualStrings("ztls.server.test", ticket.server_name.constSlice());
    try testing.expectEqualStrings("h2", ticket.alpn_protocol.constSlice());

    // Both directions carry application data on the extracted SHA-384 session.
    var peer_tx = try peer_layer.fromClientSessionRx(&session);
    defer peer_tx.deinit();
    var wire_buf: [128]u8 = undefined;
    const inbound = try peer_tx.encrypt(.application_data, "sha384 in", &wire_buf);
    @memcpy(rx_buf[0..inbound.len], inbound);
    const inbound_ev = try session.receive(rx_buf[0..inbound.len]);
    try testing.expectEqualSlices(u8, "sha384 in", inbound_ev.application_data);

    var peer_rx = try peer_layer.fromClientSessionTx(&session);
    defer peer_rx.deinit();
    var out: [128]u8 = undefined;
    const outbound = try session.sendApplicationData("sha384 out", &out);
    session.completeWrite();
    @memcpy(rx_buf[0..outbound.len], outbound);
    const dec = try peer_rx.decrypt(rx_buf[0..outbound.len]);
    try testing.expectEqualSlices(u8, "sha384 out", dec.content);

    // A KeyUpdate response ratchets both SHA-384 epochs and encrypts under the
    // old TX key (§4.6.3).
    peer_tx.deinit();
    peer_tx = try peer_layer.fromClientSessionRx(&session);
    const ku = [_]u8{
        @backingInt(tls.handshake.Type.key_update),                   0x00, 0x00, 0x01,
        @backingInt(tls.handshake.KeyUpdateRequest.update_requested),
    };
    const ku_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const ku_ev = try session.handle(rx_buf[0..ku_wire.len], &out);
    try testing.expect(ku_ev.key_update.rx);
    try testing.expect(ku_ev.key_update.tx);
    const response = ku_ev.key_update.response.?;
    @memcpy(rx_buf[0..response.len], response);
    const dec_response = try peer_rx.decrypt(rx_buf[0..response.len]);
    try testing.expectEqual(.handshake, dec_response.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x18, 0x00, 0x00, 0x01, 0x00 }, dec_response.content);
    session.completeWrite();
}

// RFC 8446 §4.2.10, §4.6.1 — the extracted session writes the same SNI and
// ALPN into a derived SessionTicket as the non-extracted ClientHandshake:
// both complete identical deterministic handshakes and process the same
// server-issued NewSessionTicket.
test "extractEstablished: ticket matches the handshake engine with SNI and ALPN" {
    var signer: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer signer.deinit();
    signer.nonce_mode = .deterministic;

    var control = try completeDeterministicPair(
        &signer,
        "ztls.server.test",
        &.{"h2"},
        .aes_128_gcm_sha256,
    );
    defer control.client.deinit();
    defer control.server.deinit();
    var source = try completeDeterministicPair(
        &signer,
        "ztls.server.test",
        &.{"h2"},
        .aes_128_gcm_sha256,
    );
    defer source.client.deinit();
    defer source.server.deinit();
    try testing.expectEqualStrings("h2", source.client.selectedAlpnProtocol().?);
    var session = source.client.extractEstablished();
    defer session.deinit();

    try testing.expectEqualStrings("h2", control.client.selectedAlpnProtocol().?);

    // The server issues a ticket on the control pair; its bytes are identical
    // on the source pair because the handshakes are deterministic.
    var prepared = try control.server.deriveTicketPsk();
    defer prepared.secureZero();
    var server_out: [512]u8 = undefined;
    const ticket_record = try control.server.sendNewSessionTicket(
        &prepared,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x12345678,
            .ticket = "opaque-ticket",
        },
        &server_out,
    );
    control.server.completeWrite();
    var control_rx: [512]u8 = undefined;
    var session_rx: [512]u8 = undefined;
    var out: [128]u8 = undefined;
    @memcpy(control_rx[0..ticket_record.len], ticket_record);
    @memcpy(session_rx[0..ticket_record.len], ticket_record);
    const control_ev = try control.client.handleRecord(control_rx[0..ticket_record.len], &out);
    const session_ev = try session.handle(session_rx[0..ticket_record.len], &out);
    try testing.expect(control_ev == .new_session_ticket);
    try testing.expect(session_ev == .new_session_ticket);

    var expected = try control.client.deriveSessionTicket(control_ev.new_session_ticket);
    defer expected.secureZero();
    var actual = try session.deriveSessionTicket(
        session_ev.new_session_ticket,
        "ztls.server.test",
        "h2",
    );
    defer actual.secureZero();
    try testing.expectEqualSlices(u8, expected.identity.constSlice(), actual.identity.constSlice());
    try testing.expectEqualSlices(u8, expected.psk.constSlice(), actual.psk.constSlice());
    try testing.expectEqual(expected.ticket_age_add, actual.ticket_age_add);
    try testing.expectEqual(expected.ticket_lifetime, actual.ticket_lifetime);
    try testing.expectEqual(expected.max_early_data_size, actual.max_early_data_size);
    try testing.expectEqual(expected.cipher_suite, actual.cipher_suite);
    try testing.expectEqualSlices(
        u8,
        expected.alpn_protocol.constSlice(),
        actual.alpn_protocol.constSlice(),
    );
    try testing.expectEqualSlices(
        u8,
        expected.server_name.constSlice(),
        actual.server_name.constSlice(),
    );
    try testing.expectEqualStrings("ztls.server.test", actual.server_name.constSlice());
    try testing.expectEqualStrings("h2", actual.alpn_protocol.constSlice());
    try testing.expectEqualStrings("opaque-ticket", actual.identity.constSlice());
}

// #269 — the client phase union no longer embeds a 2,594-byte leaf public key
// and its ephemeral KEM keys live only in the pre-ServerHello phases. The
// ceilings are the aarch64-linux measurements at that change.
//   OpenSSL    Client 1,712 / Phase 216 / ClientHandshake 2,104
//   AWS-LC     Client 1,712 / Phase 216 / ClientHandshake 3,832
//   BoringSSL  Client 1,704 / Phase 216 / ClientHandshake 3,800
//   native     Client 1,904 / Phase 360 / ClientHandshake 3,696
// #274 replaced the offered-signature array and suite buffer with bitsets,
// folded SNI into the ClientHello offer, and removed the duplicate
// ClientHandshake policy copy:
//   OpenSSL    Client 1,432 / Phase 224 / ClientHandshake 1,768
//   AWS-LC     Client 1,432 / Phase 224 / ClientHandshake 3,496
//   BoringSSL  Client 1,424 / Phase 224 / ClientHandshake 3,464
//   native     Client 1,616 / Phase 360 / ClientHandshake 3,360 aarch64,
//              3,840 x86_64 (the directional record layers carry crypto's
//              576-byte 64-byte-aligned AES-GCM key cache)
// #281 retains the exporter secret (+48 B), peer-leaf retention (+8 B on
// libcrypto), and the caller leaf-policy pointer (+16 B with alignment):
// OpenSSL Client 1,496 / ClientHandshake 1,840, AWS-LC 1,496 / 3,568,
// BoringSSL 1,488 / 3,536, and native 1,680 / 3,520 aarch64. Review
// arithmetic derives ClientHandshake 3,904 on native x86_64.
test "client core and record engine stay within their measured sizes" {
    const Ceiling = struct {
        core_client: usize,
        client_phase: usize,
        client_handshake: usize,
    };
    const native_handshake_ceiling: usize = if (builtin.cpu.arch == .x86_64) 3912 else 3520;
    const ceiling: Ceiling = switch (capabilities.active_backend) {
        .openssl, .@"openssl-approved" => .{
            .core_client = 1504,
            .client_phase = 224,
            .client_handshake = 1848,
        },
        .@"aws-lc", .@"aws-lc-approved" => .{
            .core_client = 1504,
            .client_phase = 224,
            .client_handshake = 3576,
        },
        .boringssl => .{
            .core_client = 1496,
            .client_phase = 224,
            .client_handshake = 3544,
        },
        .native => .{
            .core_client = 1680,
            .client_phase = 360,
            .client_handshake = native_handshake_ceiling,
        },
    };
    comptime {
        assert(@sizeOf(tls.handshake_core.Client) <= ceiling.core_client);
        assert(@sizeOf(tls.handshake_core.Client.Phase) <= ceiling.client_phase);
        assert(@sizeOf(ClientHandshake) <= ceiling.client_handshake);
    }
}

// RFC 8446 §4.6.1 — ticket binding uses the full reference identity, so a
// ticket issued for an address literal is not accepted for another literal
// address even though neither sends SNI.
test "startWithPsk: address-literal ticket is bound to the full reference identity" {
    const psk: [32]u8 = @splat(0x42);
    var ticket: SessionTicket = .init(1, 3600, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity("literal-bound");
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.server_name.appendSliceAssumeCapacity("127.0.0.1");

    var same: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try x25519.KeyPair.generate()),
        .host_name = "127.0.0.1",
        .now_sec = 0,
        .random = .zero,
    });
    defer same.deinit();
    var out: [2048]u8 = undefined;
    _ = try same.startWithPsk(&out, .{ .resumption = .{ .ticket = &ticket, .age_ms = 1 } });

    var other: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try x25519.KeyPair.generate()),
        .host_name = "127.0.0.2",
        .now_sec = 0,
        .random = .zero,
    });
    defer other.deinit();
    try testing.expectError(
        error.TicketServerNameMismatch,
        other.startWithPsk(&out, .{ .resumption = .{ .ticket = &ticket, .age_ms = 1 } }),
    );
}
